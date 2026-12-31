//! Virtual Machine wrapper for Apple Hypervisor.framework.
//!
//! Manages the VM lifecycle and guest physical memory mappings.
//! Note: Only one VM can exist per process.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const c = @import("c.zig");
const global = @import("../global.zig");
const Vcpu = @import("vcpu.zig").Vcpu;

/// Memory permission flags for guest mappings.
pub const MemoryFlags = packed struct(u64) {
    read: bool = false,
    write: bool = false,
    exec: bool = false,
    _padding: u61 = 0,

    pub fn toRaw(self: MemoryFlags) c.hv_memory_flags_t {
        var flags: c.hv_memory_flags_t = 0;
        if (self.read) flags |= c.HV_MEMORY_READ;
        if (self.write) flags |= c.HV_MEMORY_WRITE;
        if (self.exec) flags |= c.HV_MEMORY_EXEC;
        return flags;
    }
};

/// Common memory permission presets.
pub const MEM_READ = MemoryFlags{ .read = true };
pub const MEM_READ_WRITE = MemoryFlags{ .read = true, .write = true };
pub const MEM_READ_EXEC = MemoryFlags{ .read = true, .exec = true };
pub const MEM_READ_WRITE_EXEC = MemoryFlags{ .read = true, .write = true, .exec = true };

const PAGE_SIZE = 4096;
const MMAP_ALIGNMENT = std.heap.page_size_min;

/// Memory region tracking.
pub const MemoryRegion = struct {
    host_addr: [*]u8,
    guest_addr: u64,
    size: usize,
    flags: MemoryFlags,
    /// True if this VM mapped host_addr (via map) and must unmap it on teardown.
    /// False for mapExisting regions where the host memory is caller-owned
    /// (e.g. Venus blob memory owned by virglrenderer).
    owned: bool = true,
};

pub const FileOverlay = struct {
    /// Open, read-only file mapped privately over an anonymous guest range.
    fd: std.posix.fd_t,
    memory_offset: usize,
    size: usize,
    /// Byte offset into `fd` (must be host page-aligned).
    file_offset: u64 = 0,
};

/// Virtual Machine instance.
///
/// Wraps Apple's Hypervisor.framework VM APIs.
/// Only one VM can exist per process.
pub const VM = struct {
    alloc: Allocator,
    created: bool,
    /// Fast-path cached largest mapped region (main guest RAM).
    ram_region: ?MemoryRegion = null,
    /// Mapped guest physical memory regions, kept sorted by `guest_addr` for
    /// O(log N) lookup and removal even with thousands of Venus blob mappings.
    regions: std.ArrayListUnmanaged(MemoryRegion),
    vcpus: std.ArrayListUnmanaged(*Vcpu),
    vcpu_lock: std.Io.Mutex = .init,

    pub const Error = c.Error || Allocator.Error || std.posix.MMapError;

    /// Query the maximum number of vCPUs supported by Apple Hypervisor.framework
    /// on this host.
    pub fn maxVcpuCount() c.Error!u32 {
        var count: u32 = 0;
        const ret = c.hv_vm_get_max_vcpu_count(&count);
        try c.check(ret);
        return count;
    }

    /// Create a new VM.
    ///
    /// Only one VM can exist per process. Creating a second VM will fail.
    /// Requires `com.apple.security.hypervisor` entitlement.
    pub fn create(alloc: Allocator) Error!*VM {
        // Pre-condition: allocator is valid (implicit)

        const ret = c.hv_vm_create(null);
        try c.check(ret);

        const vm = try alloc.create(VM);
        errdefer alloc.destroy(vm);

        vm.* = .{
            .alloc = alloc,
            .created = true,
            .regions = .empty,
            .vcpus = .empty,
        };

        // Post-condition: VM is created
        assert(vm.created);

        return vm;
    }

    /// Destroy the VM and release all resources.
    pub fn destroy(self: *VM) void {
        // Pre-condition: VM was created
        assert(self.created);

        // Destroy all vCPUs first
        for (self.vcpus.items) |vcpu| {
            vcpu.destroy();
        }
        self.vcpus.deinit(self.alloc);

        // Unmap all memory regions
        for (self.regions.items) |region| {
            _ = c.hv_vm_unmap(region.guest_addr, region.size);
            if (region.owned) std.posix.munmap(@alignCast(region.host_addr[0..region.size]));
        }
        self.regions.deinit(self.alloc);

        // Destroy the VM
        _ = c.hv_vm_destroy();

        self.created = false;
        self.alloc.destroy(self);
    }

    /// Map host memory into guest physical address space.
    ///
    /// The memory is allocated by this function and must be page-aligned.
    /// It will be freed when the VM is destroyed or when unmap is called.
    pub fn map(
        self: *VM,
        guest_addr: u64,
        size: usize,
        flags: MemoryFlags,
    ) Error![]align(PAGE_SIZE) u8 {
        return self.mapWithFileOverlays(guest_addr, size, flags, &.{});
    }

    pub fn mapWithFileOverlays(
        self: *VM,
        guest_addr: u64,
        size: usize,
        flags: MemoryFlags,
        overlays: []const FileOverlay,
    ) Error![]align(PAGE_SIZE) u8 {
        // Pre-conditions
        assert(self.created);
        assert(size > 0);
        assert(guest_addr % PAGE_SIZE == 0);
        assert(size % PAGE_SIZE == 0);

        // Anonymous pages are securely zero-filled by the kernel and committed
        // lazily, avoiding a full write across multi-gigabyte guest RAM at boot.
        const host_mem = try std.posix.mmap(
            null,
            size,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        );
        errdefer std.posix.munmap(host_mem);

        // MAP_PRIVATE makes immutable boot files directly guest-readable while
        // preserving guest writes as copy-on-write pages. This removes the
        // eager host copy without adding an allocator or changing RAM layout.
        const page_size = std.heap.pageSize();
        for (overlays) |overlay| {
            assert(overlay.size > 0);
            assert(overlay.memory_offset % page_size == 0);
            assert(overlay.file_offset % page_size == 0);
            assert(overlay.memory_offset <= size);
            assert(overlay.size <= size - overlay.memory_offset);

            const target: [*]align(MMAP_ALIGNMENT) u8 = @ptrCast(@alignCast(
                host_mem.ptr + overlay.memory_offset,
            ));
            const mapped = try std.posix.mmap(
                target,
                overlay.size,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .PRIVATE, .FIXED = true },
                overlay.fd,
                @intCast(overlay.file_offset),
            );
            assert(mapped.ptr == target);
        }

        // Map into guest
        const ret = c.hv_vm_map(
            @ptrCast(host_mem.ptr),
            guest_addr,
            size,
            flags.toRaw(),
        );
        try c.check(ret);
        errdefer _ = c.hv_vm_unmap(guest_addr, size);

        // Track the region in sorted order
        try self.insertRegion(.{
            .host_addr = host_mem.ptr,
            .guest_addr = guest_addr,
            .size = size,
            .flags = flags,
        });

        // Post-condition: region is tracked
        assert(self.regions.items.len > 0);

        return host_mem;
    }

    /// Map existing host memory into guest physical address space.
    ///
    /// The caller retains ownership of the memory.
    /// The memory must remain valid for the lifetime of the mapping.
    pub fn mapExisting(
        self: *VM,
        host_addr: []align(PAGE_SIZE) u8,
        guest_addr: u64,
        flags: MemoryFlags,
    ) Error!void {
        // Pre-conditions
        assert(self.created);
        assert(host_addr.len > 0);
        assert(guest_addr % PAGE_SIZE == 0);
        assert(host_addr.len % PAGE_SIZE == 0);

        const ret = c.hv_vm_map(
            @ptrCast(host_addr.ptr),
            guest_addr,
            host_addr.len,
            flags.toRaw(),
        );
        try c.check(ret);
        errdefer _ = c.hv_vm_unmap(guest_addr, host_addr.len);

        // Track but don't free (host_addr ownership stays with caller)
        // We track it to ensure proper cleanup order
        try self.insertRegion(.{
            .host_addr = host_addr.ptr,
            .guest_addr = guest_addr,
            .size = host_addr.len,
            .flags = flags,
            .owned = false,
        });
    }

    /// Insert a region keeping `self.regions` sorted ascending by `guest_addr`.
    fn insertRegion(self: *VM, region: MemoryRegion) Allocator.Error!void {
        const items = self.regions.items;
        // Fast path: monotonic append (common for RAM + bump-allocated Venus blobs).
        if (items.len == 0 or items[items.len - 1].guest_addr <= region.guest_addr) {
            try self.regions.append(self.alloc, region);
        } else {
            const idx = lowerBoundRegion(items, region.guest_addr);
            try self.regions.insert(self.alloc, idx, region);
        }
        if (self.ram_region == null or region.size > self.ram_region.?.size) {
            self.ram_region = region;
        }
    }

    fn lowerBoundRegion(items: []const MemoryRegion, guest_addr: u64) usize {
        var lo: usize = 0;
        var hi: usize = items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (items[mid].guest_addr < guest_addr) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return lo;
    }

    fn findRegionContaining(self: *const VM, guest_addr: u64) ?MemoryRegion {
        if (self.ram_region) |ram| {
            if (guest_addr >= ram.guest_addr and guest_addr - ram.guest_addr < ram.size) {
                return ram;
            }
        }
        const items = self.regions.items;
        if (items.len == 0) return null;
        var lo: usize = 0;
        var hi: usize = items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (items[mid].guest_addr <= guest_addr) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo == 0) return null;
        const candidate = items[lo - 1];
        if (guest_addr - candidate.guest_addr < candidate.size) {
            return candidate;
        }
        return null;
    }

    /// Unmap memory from guest.
    /// Change the guest access permissions of a mapped region. An empty
    /// flag set makes every guest access trap while the host mapping stays.
    pub fn protect(self: *VM, guest_addr: u64, size: usize, flags: MemoryFlags) Error!void {
        assert(self.created);
        assert(size > 0);
        assert(guest_addr % PAGE_SIZE == 0);
        assert(size % PAGE_SIZE == 0);

        const ret = c.hv_vm_protect(guest_addr, size, flags.toRaw());
        try c.check(ret);
    }

    pub fn unmap(self: *VM, guest_addr: u64, size: usize) Error!void {
        // Pre-conditions
        assert(self.created);
        assert(size > 0);

        const ret = c.hv_vm_unmap(guest_addr, size);
        try c.check(ret);

        // Remove from sorted tracking via binary search.
        const idx = lowerBoundRegion(self.regions.items, guest_addr);
        var removed_ram = false;
        while (idx < self.regions.items.len and self.regions.items[idx].guest_addr == guest_addr) {
            const region = self.regions.orderedRemove(idx);
            if (self.ram_region) |ram| {
                if (ram.guest_addr == region.guest_addr and ram.size == region.size) {
                    removed_ram = true;
                }
            }
            // Only unmap memory this VM owns; mapExisting regions are
            // caller-owned.
            if (region.owned) std.posix.munmap(@alignCast(region.host_addr[0..region.size]));
        }
        if (removed_ram) {
            self.ram_region = null;
            for (self.regions.items) |region| {
                if (self.ram_region == null or region.size > self.ram_region.?.size) {
                    self.ram_region = region;
                }
            }
        }
    }

    /// Translate guest physical address to host pointer.
    /// Returns null if address is not in any mapped region.
    pub fn guestToHost(self: *const VM, guest_addr: u64) ?*u8 {
        const region = self.findRegionContaining(guest_addr) orelse return null;
        const offset: usize = @intCast(guest_addr - region.guest_addr);
        return @ptrCast(&region.host_addr[offset]);
    }

    /// Create a vCPU for this VM.
    pub fn createVcpu(self: *VM) Error!*Vcpu {
        // Pre-condition: VM is created
        assert(self.created);

        const vcpu = try Vcpu.create(self.alloc);
        errdefer vcpu.destroy();

        // CPU_ON requests can create secondary vCPUs concurrently.
        self.vcpu_lock.lockUncancelable(global.io());
        defer self.vcpu_lock.unlock(global.io());
        try self.vcpus.append(self.alloc, vcpu);

        // Post-condition: vCPU is tracked
        assert(self.vcpus.items.len > 0);

        return vcpu;
    }

    /// Get host memory for a guest physical address.
    pub fn getHostMemory(self: *VM, guest_addr: u64, size: usize) ?[]u8 {
        _ = std.math.add(u64, guest_addr, size) catch return null;
        const region = self.findRegionContaining(guest_addr) orelse return null;
        const offset: usize = @intCast(guest_addr - region.guest_addr);
        if (size > region.size - offset) return null;
        return region.host_addr[offset .. offset + size];
    }
};

// =============================================================================
// Tests
// =============================================================================

test "MemoryFlags to raw conversion" {
    const rw = MEM_READ_WRITE;
    const raw = rw.toRaw();
    try std.testing.expect(raw & c.HV_MEMORY_READ != 0);
    try std.testing.expect(raw & c.HV_MEMORY_WRITE != 0);
    try std.testing.expect(raw & c.HV_MEMORY_EXEC == 0);
}

test "MemoryFlags presets" {
    try std.testing.expect(MEM_READ.read);
    try std.testing.expect(!MEM_READ.write);

    try std.testing.expect(MEM_READ_WRITE.read);
    try std.testing.expect(MEM_READ_WRITE.write);
    try std.testing.expect(!MEM_READ_WRITE.exec);

    try std.testing.expect(MEM_READ_WRITE_EXEC.read);
    try std.testing.expect(MEM_READ_WRITE_EXEC.write);
    try std.testing.expect(MEM_READ_WRITE_EXEC.exec);
}

test "VM sorted regions lookup handles RAM fast path, 1000 blobs, and overflow" {
    var ram_buf = @as([4096]u8, @splat(0xAA));
    var blob_buf = @as([4096]u8, @splat(0xBB));

    var vm = VM{
        .alloc = std.testing.allocator,
        .created = false,
        .regions = .empty,
        .vcpus = .empty,
    };
    defer vm.regions.deinit(std.testing.allocator);

    // Insert RAM + 1000 out-of-order regions to exercise sorted insertion & binary search.
    try vm.insertRegion(.{
        .host_addr = &ram_buf,
        .guest_addr = 0x4000_0000,
        .size = ram_buf.len,
        .flags = MEM_READ_WRITE,
        .owned = false,
    });
    for (0..1000) |i| {
        const rev = 999 - i;
        try vm.insertRegion(.{
            .host_addr = &blob_buf,
            .guest_addr = 0x1_0000_0000 + @as(u64, rev) * 0x4000,
            .size = 4096,
            .flags = MEM_READ_WRITE,
            .owned = false,
        });
    }

    // Verify RAM fast-path hit and bounds check.
    try std.testing.expectEqual(@as(usize, 64), vm.getHostMemory(0x4000_0100, 64).?.len);
    try std.testing.expect(vm.getHostMemory(0x4000_0FF0, 64) == null);
    try std.testing.expect(vm.getHostMemory(std.math.maxInt(u64), 16) == null);

    // Verify first, middle, and tail blob regions + gap returns null.
    try std.testing.expect(vm.guestToHost(0x1_0000_0000) == &blob_buf[0]);
    try std.testing.expect(vm.guestToHost(0x1_0000_0000 + 500 * 0x4000 + 16) == &blob_buf[16]);
    try std.testing.expect(vm.guestToHost(0x1_0000_0000 + 999 * 0x4000 + 4095) == &blob_buf[4095]);
    try std.testing.expect(vm.guestToHost(0x1_0000_0000 + 500 * 0x4000 + 4096) == null);
    try std.testing.expect(vm.getHostMemory(0x1_0000_0000 + 999 * 0x4000, 4096) != null);
    try std.testing.expect(vm.getHostMemory(0x1_0000_0000 + 999 * 0x4000 + 4000, 200) == null);
}

test "VM.maxVcpuCount returns a positive limit or Denied without entitlement" {
    if (VM.maxVcpuCount()) |count| {
        try std.testing.expect(count >= 1);
    } else |err| {
        try std.testing.expect(err == error.Denied or err == error.Unsupported);
    }
}
