//! Virtio Memory Balloon Device (virtio-balloon).
//!
//! Implements virtio-balloon per virtio 1.2 section 5.5: the guest hands
//! the host pages it isn't using (inflate) and reclaims them later
//! (deflate). On macOS the host "frees" an inflated guest page with
//! madvise(ptr, len, MADV_FREE), so the physical page is released back to
//! the OS while the mapping stays valid and the page faults back in on the
//! guest's next access.
//!
//! Two queues, no stats: inflateq = 0, deflateq = 1. Each buffer is an
//! array of little-endian u32 PFNs; guest_phys = pfn << PFN_SHIFT.

const std = @import("std");
const Allocator = std.mem.Allocator;
const GuestMemory = @import("../guest_memory.zig").GuestMemory;
const assert = @import("../quirks.zig").inlineAssert;
const mmio = @import("mmio.zig");
const ring = @import("ring.zig");

const log = std.log.scoped(.virtio_balloon);

// Darwin libc (zig 0.16's std.c doesn't expose madvise cleanly for macOS).
// MADV_FREE = 5 on Darwin: mark the pages reclaimable without unmapping.
const MADV_FREE: c_int = 5;
extern "c" fn madvise(addr: *anyopaque, len: usize, advice: c_int) c_int;

/// Balloon page shift: pages are always 4 KiB regardless of host page size.
pub const PFN_SHIFT: u6 = 12;
pub const BALLOON_PAGE_SIZE: usize = 1 << PFN_SHIFT;
const PFN_BATCH_MAX: usize = 256;

const AdviseFn = *const fn (ptr: [*]u8, len: usize, ctx: ?*anyopaque) void;

fn osMadviseFree(ptr: [*]u8, len: usize, _: ?*anyopaque) void {
    const page_size = std.heap.pageSize();
    if ((@intFromPtr(ptr) & (page_size - 1)) != 0) return;
    if ((len & (page_size - 1)) != 0 or len == 0) return;
    _ = madvise(@ptrCast(ptr), len, MADV_FREE);
}

pub const Balloon = struct {
    alloc: Allocator,
    transport: mmio.Transport,
    transport_queues: [2]mmio.QueueConfig,
    /// Per-queue avail cursor: [inflateq, deflateq].
    last_avail: [2]u16,
    config: Config,

    /// Host page size (16 KiB on Apple Silicon, 4 KiB on x86_64/4K Linux).
    host_page_size: usize,
    /// When `host_page_size > BALLOON_PAGE_SIZE`, tracks which 4 KiB guest
    /// sub-pages within each host page are inflated (1 bit per 4 KiB sub-page).
    /// A host page is passed to `madvise(MADV_FREE)` ONLY once all bits are set.
    host_page_occupancy: std.AutoHashMap(u32, u16),

    /// Pluggable advise hook (defaults to OS `madvise(MADV_FREE)`).
    advise_fn: AdviseFn = osMadviseFree,
    advise_ctx: ?*anyopaque = null,

    /// Guest memory accessor.
    guest_memory: ?GuestMemory,

    /// Device configuration space (virtio 1.2 section 5.5.4). Both fields
    /// little-endian; on arm64 macOS native layout already matches.
    pub const Config = extern struct {
        /// Target balloon size in 4 KiB pages (pages the host wants).
        num_pages: u32 = 0,
        /// Pages currently in the balloon.
        actual: u32 = 0,
    };

    pub const Error = Allocator.Error;

    pub fn init(alloc: Allocator) Error!*Balloon {
        return initWithHostPageSize(alloc, std.heap.pageSize());
    }

    pub fn initWithHostPageSize(alloc: Allocator, host_page_size: usize) Error!*Balloon {
        assert(host_page_size >= BALLOON_PAGE_SIZE);
        assert(std.math.isPowerOfTwo(host_page_size));
        assert(host_page_size / BALLOON_PAGE_SIZE <= 16);

        // VIRTIO_F_VERSION_1 (bit 32) + RING_COMMON (EVENT_IDX | INDIRECT_DESC).
        const virtio_version_1: u64 = 1 << 32;
        const features = virtio_version_1 | ring.Features.RING_COMMON;
        const balloon = try alloc.create(Balloon);
        errdefer alloc.destroy(balloon);
        balloon.* = .{
            .alloc = alloc,
            .transport = undefined,
            .transport_queues = undefined,
            .last_avail = .{ 0, 0 },
            .config = .{},
            .host_page_size = host_page_size,
            .host_page_occupancy = std.AutoHashMap(u32, u16).init(alloc),
            .guest_memory = null,
        };

        balloon.transport.initEmbedded(5, features, &balloon.transport_queues);
        balloon.transport.setNotifyCallback(mmio.bindNotify(Balloon, balloon, handleNotify));

        assert(balloon.transport.device_id == 5);
        return balloon;
    }

    pub fn deinit(self: *Balloon) void {
        self.host_page_occupancy.deinit();
        self.alloc.destroy(self);
    }

    /// Reset device state (clears sub-page occupancy so stale pre-reset inflate
    /// bits cannot cause `madvise(MADV_FREE)` on live post-reset guest pages).
    pub fn reset(self: *Balloon) void {
        self.host_page_occupancy.clearRetainingCapacity();
        self.last_avail = .{ 0, 0 };
        self.config.actual = 0;
        self.transport.reset();
    }

    /// Set guest memory accessor.
    pub fn setGuestMemory(self: *Balloon, accessor: GuestMemory) void {
        self.guest_memory = accessor;
    }

    pub fn setIrqCallback(self: *Balloon, irq: mmio.Irq) void {
        self.transport.setIrqCallback(irq);
    }

    /// Set the target balloon size (in 4 KiB pages) and notify the guest via
    /// a config-change interrupt. The guest driver reacts by inflating or
    /// deflating until config.actual reaches config.num_pages.
    pub fn setTarget(self: *Balloon, pages: u32) void {
        self.config.num_pages = pages;
        self.transport.signalConfigChange();
    }

    /// Handle MMIO read.
    pub fn read(self: *Balloon, offset: u12) u32 {
        if (offset >= @intFromEnum(mmio.Reg.config)) {
            return self.readConfig(offset - @intFromEnum(mmio.Reg.config));
        }
        return self.transport.read(offset);
    }

    /// Handle MMIO write.
    pub fn write(self: *Balloon, offset: u12, value: u32) void {
        if (offset >= @intFromEnum(mmio.Reg.config)) {
            // Config space is host-managed here (we maintain `actual`
            // ourselves as buffers are processed), so guest config writes
            // are ignored.
            return;
        }
        if (offset == @intFromEnum(mmio.Reg.status) and @as(u8, @truncate(value)) == 0) {
            self.reset();
            return;
        }
        self.transport.write(offset, value);
    }

    fn readConfig(self: *Balloon, offset: u12) u32 {
        const config_bytes = std.mem.asBytes(&self.config);
        if (offset + 4 <= config_bytes.len) {
            return std.mem.readInt(u32, config_bytes[offset..][0..4], .little);
        }
        return 0;
    }

    fn handleNotify(self: *Balloon, queue_idx: u32) void {
        switch (queue_idx) {
            0 => self.processQueue(0, true), // inflateq
            1 => self.processQueue(1, false), // deflateq
            else => {},
        }
    }

    /// Process one balloon queue. `inflate` selects whether posted PFNs are
    /// handed to the host (coalesced `madvise(MADV_FREE)`, `actual++`) or
    /// reclaimed by the guest (`actual--`). Purely notify-driven, on the vCPU thread.
    fn processQueue(self: *Balloon, queue_idx: u8, inflate: bool) void {
        const qc = self.transport.queues[queue_idx];
        const memory = self.guest_memory orelse return;
        var view = ring.QueueView.init(qc, self.transport.negotiatedFeatures(), memory) orelse return;

        var descs: [ring.Chain.MAX_CHAIN]ring.Desc = undefined;
        var last_avail = self.last_avail[queue_idx];
        var processed: u32 = 0;

        outer: while (true) {
            while (last_avail != view.avail_idx and processed < qc.num) : (processed += 1) {
                const head = view.availHead(last_avail) orelse break :outer;
                const count = view.collectChain(head, &descs);
                for (descs[0..count]) |desc| {
                    // PFN arrays are device-readable buffers.
                    if (desc.isWrite()) continue;
                    const buf = memory.get(desc.addr, desc.len) orelse continue;
                    self.processPfns(buf, inflate, memory);
                }
                // Balloon used entries carry no written length.
                view.pushUsed(head, 0);
                last_avail +%= 1;
            }
            if (!view.event_idx) break;
            view.setAvailEvent(last_avail);
            if (processed >= qc.num) break;
            if (view.refreshAvailIdx() == last_avail) break;
        }

        self.last_avail[queue_idx] = last_avail;
        if (view.commitUsed()) {
            self.transport.signalUsedBuffer();
        }
    }

    /// Walk a buffer of little-endian u32 PFNs, tracking sub-page occupancy
    /// when host pages exceed 4 KiB and coalescing reclaimable host pages into
    /// minimal contiguous `madvise(MADV_FREE)` calls.
    fn processPfns(self: *Balloon, buf: []const u8, inflate: bool, memory: GuestMemory) void {
        const subpages_per_host: u32 = @intCast(self.host_page_size / BALLOON_PAGE_SIZE);
        const shift: u5 = @intCast(@ctz(subpages_per_host));
        const subpage_mask: u32 = subpages_per_host - 1;
        const full_mask: u16 = @intCast((@as(u32, 1) << @intCast(subpages_per_host)) - 1);

        const total_pfns = buf.len / 4;
        var ready_host_pfns: [PFN_BATCH_MAX]u32 = undefined;
        var ready_count: usize = 0;

        var i: usize = 0;
        while (i < total_pfns) : (i += 1) {
            const pfn = std.mem.readInt(u32, buf[i * 4 ..][0..4], .little);
            const guest_phys = std.math.mul(u64, pfn, BALLOON_PAGE_SIZE) catch continue;
            if (memory.get(guest_phys, BALLOON_PAGE_SIZE) == null) continue;
            if (inflate) {
                if (subpages_per_host == 1) {
                    self.config.actual +%= 1;
                    ready_host_pfns[ready_count] = pfn;
                    ready_count += 1;
                } else {
                    const host_pfn = pfn >> shift;
                    const bit: u16 = @as(u16, 1) << @intCast(pfn & subpage_mask);
                    const gop = self.host_page_occupancy.getOrPut(host_pfn) catch continue;
                    const prev: u16 = if (gop.found_existing) gop.value_ptr.* else 0;
                    const next: u16 = prev | bit;
                    gop.value_ptr.* = next;
                    if ((prev & bit) == 0) {
                        self.config.actual +%= 1;
                    }
                    if (prev != full_mask and next == full_mask) {
                        ready_host_pfns[ready_count] = host_pfn;
                        ready_count += 1;
                    }
                }
                if (ready_count == ready_host_pfns.len) {
                    self.adviseCoalescedHostPages(ready_host_pfns[0..ready_count], memory);
                    ready_count = 0;
                }
            } else {
                if (subpages_per_host == 1) {
                    if (self.config.actual > 0) self.config.actual -= 1;
                } else {
                    const host_pfn = pfn >> shift;
                    const bit: u16 = @as(u16, 1) << @intCast(pfn & subpage_mask);
                    if (self.host_page_occupancy.getPtr(host_pfn)) |mask_ptr| {
                        if ((mask_ptr.* & bit) != 0) {
                            mask_ptr.* &= ~bit;
                            if (self.config.actual > 0) self.config.actual -= 1;
                            if (mask_ptr.* == 0) _ = self.host_page_occupancy.remove(host_pfn);
                        }
                    }
                }
            }
        }

        if (ready_count > 0) {
            self.adviseCoalescedHostPages(ready_host_pfns[0..ready_count], memory);
        }
    }

    fn adviseCoalescedHostPages(
        self: *const Balloon,
        host_pfns: []u32,
        memory: GuestMemory,
    ) void {
        if (host_pfns.len == 0) return;
        if (host_pfns.len > 1) {
            std.mem.sort(u32, host_pfns, {}, std.sort.asc(u32));
        }

        const page_bytes: usize = self.host_page_size;
        var run_ptr: ?[*]u8 = null;
        var run_len: usize = 0;
        var last_pfn: u32 = 0;
        var has_last = false;

        for (host_pfns) |hpfn| {
            if (has_last and hpfn == last_pfn) continue; // deduplicate
            last_pfn = hpfn;
            has_last = true;

            const guest_phys = std.math.mul(u64, hpfn, page_bytes) catch continue;
            const page = memory.get(guest_phys, page_bytes) orelse continue;

            if (run_ptr) |base| {
                if (@intFromPtr(base) + run_len == @intFromPtr(page.ptr)) {
                    run_len += page_bytes;
                    continue;
                }
                self.advise_fn(base, run_len, self.advise_ctx);
            }
            run_ptr = page.ptr;
            run_len = page_bytes;
        }
        if (run_ptr) |base| {
            self.advise_fn(base, run_len, self.advise_ctx);
        }
    }

    /// Get MMIO region size.
    pub fn mmioSize() usize {
        return mmio.REGION_SIZE;
    }
};

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "Balloon init and identity" {
    const balloon = try Balloon.init(testing.allocator);
    defer balloon.deinit();

    try testing.expectEqual(mmio.MAGIC, balloon.read(@intFromEnum(mmio.Reg.magic)));
    try testing.expectEqual(@as(u32, 5), balloon.read(@intFromEnum(mmio.Reg.device_id)));

    // VIRTIO_F_VERSION_1 (bit 32) + RING_COMMON (INDIRECT_DESC | EVENT_IDX).
    balloon.write(@intFromEnum(mmio.Reg.device_features_sel), 1);
    try testing.expectEqual(@as(u32, 1), balloon.read(@intFromEnum(mmio.Reg.device_features)));
    balloon.write(@intFromEnum(mmio.Reg.device_features_sel), 0);
    try testing.expectEqual(
        @as(u32, @truncate(ring.Features.RING_COMMON)),
        balloon.read(@intFromEnum(mmio.Reg.device_features)),
    );
}

test "Balloon config round-trip and setTarget raises config-change" {
    const balloon = try Balloon.init(testing.allocator);
    defer balloon.deinit();

    const cfg = @intFromEnum(mmio.Reg.config);
    // num_pages at offset 0, actual at offset 4.
    balloon.config.num_pages = 0x1234;
    balloon.config.actual = 0x5678;
    try testing.expectEqual(@as(u32, 0x1234), balloon.read(cfg + 0));
    try testing.expectEqual(@as(u32, 0x5678), balloon.read(cfg + 4));

    const gen_before = balloon.transport.config_generation;
    balloon.setTarget(0x40);
    try testing.expectEqual(@as(u32, 0x40), balloon.read(cfg + 0));
    try testing.expect(balloon.transport.interrupt_status.config_change);
    try testing.expectEqual(gen_before +% 1, balloon.transport.config_generation);
}

// Aligned fake guest RAM for the inflate/deflate tests: madvise needs a
// page-aligned address, so back guest memory with a page-aligned mmap. The
// virtqueue structures live in the first page; the balloon page(s) follow.
const FakeRam = struct {
    var region: []align(std.heap.page_size_min) u8 = &.{};

    fn get(addr: u64, len: usize) ?[]u8 {
        if (addr + len > region.len) return null;
        return region[@intCast(addr)..][0..len];
    }
};

test "Balloon inflate advances actual, used ring, and keeps pages readable" {
    const balloon = try Balloon.init(testing.allocator);
    defer balloon.deinit();

    // 4 pages of aligned guest RAM.
    FakeRam.region = try std.posix.mmap(
        null,
        4 * BALLOON_PAGE_SIZE,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    defer std.posix.munmap(FakeRam.region);
    @memset(FakeRam.region, 0); // zero the virtqueue structures
    // Pattern the pages we'll inflate (guest pages 2 and 3).
    @memset(FakeRam.region[0x2000..0x4000], 0xAB);
    balloon.setGuestMemory(GuestMemory.bindGlobal(FakeRam.get));

    // Virtqueue layout in page 0: desc table @0x100, avail @0x200,
    // used @0x300, PFN buffer @0x400.
    // PFN buffer holds two PFNs pointing at guest pages 2 and 3.
    const pfn_buf = FakeRam.region[0x400..][0..8];
    std.mem.writeInt(u32, pfn_buf[0..4], 2, .little); // guest_phys 0x2000
    std.mem.writeInt(u32, pfn_buf[4..8], 3, .little); // guest_phys 0x3000

    // One device-readable descriptor covering the PFN buffer.
    const desc = FakeRam.region[0x100..][0..16];
    std.mem.writeInt(u64, desc[0..8], 0x400, .little); // addr
    std.mem.writeInt(u32, desc[8..12], 8, .little); // len (2 PFNs)
    std.mem.writeInt(u16, desc[12..14], 0, .little); // flags: readable
    // Avail ring: idx=1, ring[0]=0.
    std.mem.writeInt(u16, FakeRam.region[0x200..][2..4], 1, .little);
    std.mem.writeInt(u16, FakeRam.region[0x200..][4..6], 0, .little);

    balloon.transport.queues[0] = .{
        .num = 4,
        .ready = true,
        .desc_addr = 0x100,
        .driver_addr = 0x200,
        .device_addr = 0x300,
    };
    balloon.write(@intFromEnum(mmio.Reg.status), 0x0C);

    balloon.write(@intFromEnum(mmio.Reg.queue_notify), 0);

    // Accounting advanced by two pages.
    try testing.expectEqual(@as(u32, 2), balloon.config.actual);
    // Used ring advanced.
    const used_idx = std.mem.readInt(u16, FakeRam.region[0x300..][2..4], .little);
    try testing.expectEqual(@as(u16, 1), used_idx);
    try testing.expect(balloon.transport.interrupt_status.used_buffer);

    // MADV_FREE does not unmap: the pages remain readable. (The kernel may
    // have zeroed them, so we only assert the read is valid, not its value.)
    const page2 = FakeRam.region[0x2000..][0..BALLOON_PAGE_SIZE];
    var sink: usize = 0;
    for (page2) |b| sink +%= b;
    try testing.expect(sink == sink);
}

test "Balloon deflate decrements actual" {
    const balloon = try Balloon.init(testing.allocator);
    defer balloon.deinit();

    FakeRam.region = try std.posix.mmap(
        null,
        4 * BALLOON_PAGE_SIZE,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    defer std.posix.munmap(FakeRam.region);
    @memset(FakeRam.region, 0);
    balloon.setGuestMemory(GuestMemory.bindGlobal(FakeRam.get));

    // Start with three pages already in the balloon (PFNs 1, 2, 3).
    var init_pfns: [12]u8 = undefined;
    for ([_]u32{ 1, 2, 3 }, 0..) |pfn, i| {
        std.mem.writeInt(u32, init_pfns[i * 4 ..][0..4], pfn, .little);
    }
    balloon.processPfns(&init_pfns, true, GuestMemory.bindGlobal(FakeRam.get));
    try testing.expectEqual(@as(u32, 3), balloon.config.actual);

    // Two PFNs on the deflate queue.
    const pfn_buf = FakeRam.region[0x400..][0..8];
    std.mem.writeInt(u32, pfn_buf[0..4], 2, .little);
    std.mem.writeInt(u32, pfn_buf[4..8], 3, .little);

    const desc = FakeRam.region[0x100..][0..16];
    std.mem.writeInt(u64, desc[0..8], 0x400, .little);
    std.mem.writeInt(u32, desc[8..12], 8, .little);
    std.mem.writeInt(u16, desc[12..14], 0, .little);
    std.mem.writeInt(u16, FakeRam.region[0x200..][2..4], 1, .little);
    std.mem.writeInt(u16, FakeRam.region[0x200..][4..6], 0, .little);

    balloon.transport.queues[1] = .{
        .num = 4,
        .ready = true,
        .desc_addr = 0x100,
        .driver_addr = 0x200,
        .device_addr = 0x300,
    };
    balloon.write(@intFromEnum(mmio.Reg.status), 0x0C);

    balloon.write(@intFromEnum(mmio.Reg.queue_notify), 1);

    // Two pages reclaimed: 3 - 2 = 1.
    try testing.expectEqual(@as(u32, 1), balloon.config.actual);
    const used_idx = std.mem.readInt(u16, FakeRam.region[0x300..][2..4], .little);
    try testing.expectEqual(@as(u16, 1), used_idx);
}

test "Balloon 16 KiB host pages advise only when all 4 sub-pages are inflated and coalesce ranges" {
    const AdviseRecord = struct {
        ptr: usize,
        len: usize,
    };
    const Recorder = struct {
        calls: [16]AdviseRecord = undefined,
        count: usize = 0,

        fn advise(ptr: [*]u8, len: usize, ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls[self.count] = .{ .ptr = @intFromPtr(ptr), .len = len };
            self.count += 1;
        }
    };

    const balloon = try Balloon.initWithHostPageSize(testing.allocator, 16 * 1024);
    defer balloon.deinit();

    var rec = Recorder{};
    balloon.advise_fn = Recorder.advise;
    balloon.advise_ctx = &rec;

    // 128 KiB synthetic guest RAM (8 host 16 KiB pages = 32 guest 4 KiB pages).
    const Ram = struct {
        var bytes: [128 * 1024]u8 = undefined;
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr + len > bytes.len) return null;
            return bytes[@intCast(addr)..][0..len];
        }
    };
    const memory = GuestMemory.bindGlobal(Ram.get);

    // Inflating only 3 of 4 sub-pages in host page 1 (PFNs 4, 5, 6) must NOT advise.
    var pfn_buf: [64]u8 = undefined;
    for ([_]u32{ 4, 5, 6 }, 0..) |pfn, i| {
        std.mem.writeInt(u32, pfn_buf[i * 4 ..][0..4], pfn, .little);
    }
    balloon.processPfns(pfn_buf[0..12], true, memory);
    try testing.expectEqual(@as(usize, 0), rec.count);
    try testing.expectEqual(@as(u32, 3), balloon.config.actual);

    // Completing the 4th sub-page (PFN 7) advises the full 16 KiB host page 1.
    std.mem.writeInt(u32, pfn_buf[0..4], 7, .little);
    balloon.processPfns(pfn_buf[0..4], true, memory);
    try testing.expectEqual(@as(usize, 1), rec.count);
    try testing.expectEqual(@intFromPtr(&Ram.bytes[16 * 1024]), rec.calls[0].ptr);
    try testing.expectEqual(@as(usize, 16 * 1024), rec.calls[0].len);

    // Deflate PFN 5 -> removes bit; re-inflating PFN 5 advises host page 1 again.
    std.mem.writeInt(u32, pfn_buf[0..4], 5, .little);
    balloon.processPfns(pfn_buf[0..4], false, memory);
    try testing.expectEqual(@as(u32, 3), balloon.config.actual);
    balloon.processPfns(pfn_buf[0..4], true, memory);
    try testing.expectEqual(@as(usize, 2), rec.count);

    // Out-of-order PFNs covering 3 contiguous 16 KiB host pages (host pages 2, 3, 4 = PFNs 8..19)
    // must coalesce into ONE single 48 KiB advise call!
    rec.count = 0;
    const scrambled = [_]u32{ 19, 12, 8, 15, 11, 16, 9, 14, 18, 10, 13, 17 };
    for (scrambled, 0..) |pfn, i| {
        std.mem.writeInt(u32, pfn_buf[i * 4 ..][0..4], pfn, .little);
    }
    balloon.processPfns(pfn_buf[0 .. scrambled.len * 4], true, memory);
    try testing.expectEqual(@as(usize, 1), rec.count);
    try testing.expectEqual(@intFromPtr(&Ram.bytes[32 * 1024]), rec.calls[0].ptr);
    try testing.expectEqual(@as(usize, 48 * 1024), rec.calls[0].len);
}

test "Balloon reset clears 16 KiB sub-page occupancy so post-reset single inflate does not advise" {
    const Recorder = struct {
        count: usize = 0,
        fn advise(_: [*]u8, _: usize, ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count += 1;
        }
    };

    const balloon = try Balloon.initWithHostPageSize(testing.allocator, 16 * 1024);
    defer balloon.deinit();

    var rec = Recorder{};
    balloon.advise_fn = Recorder.advise;
    balloon.advise_ctx = &rec;

    const Ram = struct {
        var bytes: [64 * 1024]u8 = undefined;
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr + len > bytes.len) return null;
            return bytes[@intCast(addr)..][0..len];
        }
    };
    const memory = GuestMemory.bindGlobal(Ram.get);

    // Inflate 3 of 4 sub-pages in host page 1 (PFNs 4, 5, 6).
    var pfn_buf: [16]u8 = undefined;
    for ([_]u32{ 4, 5, 6 }, 0..) |pfn, i| {
        std.mem.writeInt(u32, pfn_buf[i * 4 ..][0..4], pfn, .little);
    }
    balloon.processPfns(pfn_buf[0..12], true, memory);
    try testing.expectEqual(@as(usize, 0), rec.count);
    try testing.expectEqual(@as(u32, 3), balloon.config.actual);

    // Guest resets device via MMIO status = 0 (reboot / driver reload).
    balloon.write(@intFromEnum(mmio.Reg.status), 0);
    try testing.expectEqual(@as(u32, 0), balloon.config.actual);
    try testing.expectEqual(@as(usize, 0), balloon.host_page_occupancy.count());
    try testing.expectEqual(@as(u16, 0), balloon.last_avail[0]);

    // Post-reset: inflating PFN 7 alone must NOT trigger madvise on host page 1.
    std.mem.writeInt(u32, pfn_buf[0..4], 7, .little);
    balloon.processPfns(pfn_buf[0..4], true, memory);
    try testing.expectEqual(@as(usize, 0), rec.count);
    try testing.expectEqual(@as(u32, 1), balloon.config.actual);
}

test "Balloon ignores out-of-range PFNs without growing host_page_occupancy or actual" {
    const Recorder = struct {
        count: usize = 0,
        fn advise(_: [*]u8, _: usize, ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count += 1;
        }
    };

    const balloon = try Balloon.initWithHostPageSize(testing.allocator, 16 * 1024);
    defer balloon.deinit();

    var rec = Recorder{};
    balloon.advise_fn = Recorder.advise;
    balloon.advise_ctx = &rec;

    // 64 KiB guest RAM: valid 4 KiB PFNs are 0..15.
    const Ram = struct {
        var bytes: [64 * 1024]u8 = undefined;
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr + len > bytes.len) return null;
            return bytes[@intCast(addr)..][0..len];
        }
    };
    const memory = GuestMemory.bindGlobal(Ram.get);

    // Send 1,000 distinct out-of-range PFNs (including maxInt(u32)).
    var pfn_buf: [1000 * 4]u8 = undefined;
    for (0..999) |i| {
        const pfn: u32 = @intCast(1000 + i * 4);
        std.mem.writeInt(u32, pfn_buf[i * 4 ..][0..4], pfn, .little);
    }
    std.mem.writeInt(u32, pfn_buf[999 * 4 ..][0..4], std.math.maxInt(u32), .little);

    balloon.processPfns(&pfn_buf, true, memory);
    try testing.expectEqual(@as(usize, 0), balloon.host_page_occupancy.count());
    try testing.expectEqual(@as(u32, 0), balloon.config.actual);
    try testing.expectEqual(@as(usize, 0), rec.count);

    // Valid PFN still works, and deflating out-of-range PFNs does not decrement actual.
    var valid_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &valid_buf, 4, .little);
    balloon.processPfns(&valid_buf, true, memory);
    try testing.expectEqual(@as(usize, 1), balloon.host_page_occupancy.count());
    try testing.expectEqual(@as(u32, 1), balloon.config.actual);

    balloon.processPfns(&pfn_buf, false, memory);
    try testing.expectEqual(@as(usize, 1), balloon.host_page_occupancy.count());
    try testing.expectEqual(@as(u32, 1), balloon.config.actual);
}

test "Balloon 16 KiB duplicate inflate and spurious deflate keep config.actual in sync" {
    const Recorder = struct {
        count: usize = 0,
        fn advise(_: [*]u8, _: usize, ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count += 1;
        }
    };

    const balloon = try Balloon.initWithHostPageSize(testing.allocator, 16 * 1024);
    defer balloon.deinit();

    var rec = Recorder{};
    balloon.advise_fn = Recorder.advise;
    balloon.advise_ctx = &rec;

    const Ram = struct {
        var bytes: [64 * 1024]u8 = undefined;
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr + len > bytes.len) return null;
            return bytes[@intCast(addr)..][0..len];
        }
    };
    const memory = GuestMemory.bindGlobal(Ram.get);

    // Duplicate inflate of the same PFN must not increment config.actual twice.
    var pfn_buf: [16]u8 = undefined;
    std.mem.writeInt(u32, pfn_buf[0..4], 4, .little);
    std.mem.writeInt(u32, pfn_buf[4..8], 4, .little);
    balloon.processPfns(pfn_buf[0..8], true, memory);
    try testing.expectEqual(@as(u32, 1), balloon.config.actual);
    try testing.expectEqual(@as(usize, 0), rec.count);

    // Re-inflating PFN 4 in a separate call also leaves actual unchanged.
    balloon.processPfns(pfn_buf[0..4], true, memory);
    try testing.expectEqual(@as(u32, 1), balloon.config.actual);

    // Inflate PFNs 5 and 6 -> actual == 3 (host page 1 has bits 0,1,2 set).
    std.mem.writeInt(u32, pfn_buf[0..4], 5, .little);
    std.mem.writeInt(u32, pfn_buf[4..8], 6, .little);
    balloon.processPfns(pfn_buf[0..8], true, memory);
    try testing.expectEqual(@as(u32, 3), balloon.config.actual);

    // Spurious deflate of un-inflated PFN 7 (same host page) and PFN 8 (absent host page)
    // must leave config.actual == 3.
    std.mem.writeInt(u32, pfn_buf[0..4], 7, .little);
    std.mem.writeInt(u32, pfn_buf[4..8], 8, .little);
    balloon.processPfns(pfn_buf[0..8], false, memory);
    try testing.expectEqual(@as(u32, 3), balloon.config.actual);

    // Genuine deflate of PFN 5 decrements actual once; duplicate deflate of PFN 5 is a no-op.
    std.mem.writeInt(u32, pfn_buf[0..4], 5, .little);
    std.mem.writeInt(u32, pfn_buf[4..8], 5, .little);
    balloon.processPfns(pfn_buf[0..8], false, memory);
    try testing.expectEqual(@as(u32, 2), balloon.config.actual);

    // Deflating the remaining inflated PFNs (4, 6) drains actual and occupancy to 0.
    std.mem.writeInt(u32, pfn_buf[0..4], 4, .little);
    std.mem.writeInt(u32, pfn_buf[4..8], 6, .little);
    balloon.processPfns(pfn_buf[0..8], false, memory);
    try testing.expectEqual(@as(u32, 0), balloon.config.actual);
    try testing.expectEqual(@as(usize, 0), balloon.host_page_occupancy.count());
}

test "Balloon status write with zero low byte (0x100) resets occupancy and transport in sync" {
    const Recorder = struct {
        count: usize = 0,
        fn advise(_: [*]u8, _: usize, ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count += 1;
        }
    };

    const balloon = try Balloon.initWithHostPageSize(testing.allocator, 16 * 1024);
    defer balloon.deinit();

    var rec = Recorder{};
    balloon.advise_fn = Recorder.advise;
    balloon.advise_ctx = &rec;

    const Ram = struct {
        var bytes: [64 * 1024]u8 = undefined;
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr + len > bytes.len) return null;
            return bytes[@intCast(addr)..][0..len];
        }
    };
    const memory = GuestMemory.bindGlobal(Ram.get);

    // Inflate 3 of 4 sub-pages in host page 1 (PFNs 4, 5, 6).
    var pfn_buf: [16]u8 = undefined;
    for ([_]u32{ 4, 5, 6 }, 0..) |pfn, i| {
        std.mem.writeInt(u32, pfn_buf[i * 4 ..][0..4], pfn, .little);
    }
    balloon.processPfns(pfn_buf[0..12], true, memory);
    balloon.last_avail[0] = 3;
    try testing.expectEqual(@as(usize, 1), balloon.host_page_occupancy.count());
    try testing.expectEqual(@as(u32, 3), balloon.config.actual);

    // mmio.Transport truncates status to u8, so 0x100 resets transport and must also reset Balloon.
    balloon.write(@intFromEnum(mmio.Reg.status), 0x100);
    try testing.expectEqual(@as(u32, 0), balloon.read(@intFromEnum(mmio.Reg.status)));
    try testing.expectEqual(@as(usize, 0), balloon.host_page_occupancy.count());
    try testing.expectEqual(@as(u32, 0), balloon.config.actual);
    try testing.expectEqual(@as(u16, 0), balloon.last_avail[0]);

    // Post-reset single sub-page inflate (PFN 7) must not advise live guest pages 4-6.
    std.mem.writeInt(u32, pfn_buf[0..4], 7, .little);
    balloon.processPfns(pfn_buf[0..4], true, memory);
    try testing.expectEqual(@as(usize, 0), rec.count);
    try testing.expectEqual(@as(u32, 1), balloon.config.actual);
}
