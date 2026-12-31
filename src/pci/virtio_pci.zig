//! Virtio PCI Modern Transport.
//!
//! Implements virtio-pci modern transport per virtio 1.2 spec section 4.1.
//! This provides PCI-based device access for UEFI boot support.
//!
//! BAR layout (all in BAR0 for simplicity):
//! - 0x000-0x03F: Common configuration (64 bytes)
//! - 0x040-0x043: ISR status (4 bytes)
//! - 0x044-0x047: Notify region (4 bytes, multiplier=0)
//! - 0x048-0x0FF: Device-specific config (184 bytes)
//!
//! PCI capabilities point to these BAR regions.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const config_policy = @import("config.zig");
const virtio_config = @import("../virtio/config.zig");

const log = std.log.scoped(.virtio_pci);

/// PCI capability ID for vendor-specific.
pub const PCI_CAP_ID_VNDR: u8 = 0x09;

/// Virtio PCI capability types.
pub const CapType = enum(u8) {
    common_cfg = 1,
    notify_cfg = 2,
    isr_cfg = 3,
    device_cfg = 4,
    pci_cfg = 5,
    shared_memory_cfg = 8,
};

/// Virtio PCI capability structure (16 bytes).
pub const VirtioPciCap = extern struct {
    cap_vndr: u8 = PCI_CAP_ID_VNDR,
    cap_next: u8 = 0,
    cap_len: u8 = 16,
    cfg_type: u8,
    bar: u8 = 0,
    id: u8 = 0,
    padding: [2]u8 = .{ 0, 0 },
    offset: u32,
    length: u32,
};

/// Virtio PCI notify capability (20 bytes).
pub const VirtioPciNotifyCap = extern struct {
    cap: VirtioPciCap,
    notify_off_multiplier: u32 = 0,
};

/// Virtio PCI 64-bit capability structure for shared memory regions (24 bytes,
/// virtio 1.2 section 4.1.4.7).
pub const VirtioPciCap64 = extern struct {
    cap: VirtioPciCap,
    offset_hi: u32 = 0,
    length_hi: u32 = 0,
};

/// Common configuration structure offsets.
pub const CommonCfgReg = enum(u8) {
    device_feature_select = 0x00,
    device_feature = 0x04,
    driver_feature_select = 0x08,
    driver_feature = 0x0C,
    msix_config = 0x10,
    num_queues = 0x12,
    device_status = 0x14,
    config_generation = 0x15,
    queue_select = 0x16,
    queue_size = 0x18,
    queue_msix_vector = 0x1A,
    queue_enable = 0x1C,
    queue_notify_off = 0x1E,
    queue_desc_lo = 0x20,
    queue_desc_hi = 0x24,
    queue_driver_lo = 0x28,
    queue_driver_hi = 0x2C,
    queue_device_lo = 0x30,
    queue_device_hi = 0x34,
    queue_reset = 0x38,
    _,
};

/// BAR region offsets (all in BAR0).
pub const BAR_COMMON_CFG_OFFSET: u32 = 0x000;
pub const BAR_COMMON_CFG_SIZE: u32 = 0x40;
pub const BAR_ISR_OFFSET: u32 = 0x040;
pub const BAR_ISR_SIZE: u32 = 0x04;
pub const BAR_NOTIFY_OFFSET: u32 = 0x044;
pub const BAR_NOTIFY_SIZE: u32 = 0x04;
pub const BAR_DEVICE_CFG_OFFSET: u32 = 0x048;
pub const BAR_DEVICE_CFG_SIZE: u32 = 0x100; // 256 bytes for device config

/// Total BAR0 size (4KB minimum for PCI).
pub const BAR0_SIZE: u32 = 0x1000;
/// BAR index for the optional 64-bit shared-memory BAR (uses BAR4 + BAR5).
pub const SHM_BAR_INDEX: u8 = 4;
pub const BAR4_CONFIG_OFFSET: u8 = 0x20;
pub const BAR5_CONFIG_OFFSET: u8 = 0x24;
/// 64-bit prefetchable memory BAR flags: type=10b (64-bit) | prefetchable=1.
pub const BAR_TYPE_64BIT_PREFETCH: u32 = 0x0C;
const shm_bar_min_size: u64 = 0x4000;
const pci_vendor_id: u16 = 0x1AF4;
const pci_device_id_modern_base: u16 = 0x1040;
const pci_subsystem_id_modern_base: u16 = 0x0040;
const pci_device_type_max: u32 = 0x3F;
const queue_size_max: u16 = 256;

/// Queue configuration state.
pub const QueueConfig = struct {
    size_max: u16 = queue_size_max,
    size: u16 = 0,
    enable: bool = false,
    notify_off: u16 = 0,
    desc_addr: u64 = 0,
    driver_addr: u64 = 0,
    device_addr: u64 = 0,
};

/// ISR status bits.
pub const IsrStatus = packed struct(u8) {
    queue_interrupt: bool = false,
    config_change: bool = false,
    _padding: u6 = 0,
};

/// Device status bits (same as MMIO).
pub const DeviceStatus = packed struct(u8) {
    acknowledge: bool = false,
    driver: bool = false,
    driver_ok: bool = false,
    features_ok: bool = false,
    _padding: u2 = 0,
    device_needs_reset: bool = false,
    failed: bool = false,
};

/// Virtio PCI modern transport.
pub const VirtioPciTransport = struct {
    alloc: Allocator,

    /// Device type (block=2, etc).
    device_id: u32,

    /// Device features.
    device_features: u64,

    /// Driver-acknowledged features.
    driver_features: u64,

    /// Feature selection registers.
    device_feature_select: u32,
    driver_feature_select: u32,

    /// Device status.
    status: DeviceStatus,

    /// Configuration generation counter.
    config_generation: u8,

    /// Selected queue index.
    queue_select: u16,

    /// Number of queues.
    num_queues: u16,

    /// Queue configurations.
    queues: []QueueConfig,

    /// ISR status.
    isr_status: IsrStatus,

    /// Device-specific configuration (e.g., virtio-blk config).
    device_config: []u8,

    /// Notification callback.
    notify_callback: ?*const fn (queue_idx: u32, userdata: ?*anyopaque) void,
    notify_userdata: ?*anyopaque,

    /// IRQ callback.
    irq_callback: ?*const fn (userdata: ?*anyopaque) void,
    irq_userdata: ?*anyopaque,

    pub const MAX_QUEUES = virtio_config.device_queues_max;
    pub const MAX_QUEUE_SIZE: u16 = queue_size_max;

    const AllocationLayout = struct {
        queues_offset: usize,
        device_config_offset: usize,
        size: usize,
    };

    fn allocationLayout(num_queues: u16, device_config_size: usize) Allocator.Error!AllocationLayout {
        assert(num_queues > 0);
        assert(num_queues <= MAX_QUEUES);
        comptime assert(@alignOf(VirtioPciTransport) >= @alignOf(QueueConfig));
        const queues_offset = std.mem.alignForward(
            usize,
            @sizeOf(VirtioPciTransport),
            @alignOf(QueueConfig),
        );
        const queues_bytes = std.math.mul(usize, num_queues, @sizeOf(QueueConfig)) catch
            return error.OutOfMemory;
        const device_config_offset = std.math.add(usize, queues_offset, queues_bytes) catch
            return error.OutOfMemory;
        const size = std.math.add(usize, device_config_offset, device_config_size) catch
            return error.OutOfMemory;
        return .{
            .queues_offset = queues_offset,
            .device_config_offset = device_config_offset,
            .size = size,
        };
    }

    pub fn init(
        alloc: Allocator,
        device_id: u32,
        device_features: u64,
        num_queues: u16,
        device_config_size: usize,
    ) !*VirtioPciTransport {
        assert(num_queues > 0);
        assert(num_queues <= MAX_QUEUES);

        const layout = try allocationLayout(num_queues, device_config_size);
        const allocation = try alloc.alignedAlloc(u8, .of(VirtioPciTransport), layout.size);
        errdefer alloc.free(allocation);
        const transport: *VirtioPciTransport = @ptrCast(allocation.ptr);
        const queues_ptr: [*]QueueConfig = @ptrCast(@alignCast(
            allocation.ptr + layout.queues_offset,
        ));
        const queues = queues_ptr[0..num_queues];
        const device_config = allocation[layout.device_config_offset..];
        transport.initEmbedded(alloc, device_id, device_features, queues, device_config);

        assert(transport.queues.len == num_queues);
        return transport;
    }

    fn initEmbedded(
        self: *VirtioPciTransport,
        alloc: Allocator,
        device_id: u32,
        device_features: u64,
        queues: []QueueConfig,
        device_config: []u8,
    ) void {
        assert(queues.len > 0);
        assert(queues.len <= MAX_QUEUES);
        @memset(queues, QueueConfig{ .size = MAX_QUEUE_SIZE });
        @memset(device_config, 0);

        self.* = .{
            .alloc = alloc,
            .device_id = device_id,
            .device_features = device_features | (1 << 32), // VIRTIO_F_VERSION_1
            .driver_features = 0,
            .device_feature_select = 0,
            .driver_feature_select = 0,
            .status = .{},
            .config_generation = 0,
            .queue_select = 0,
            .num_queues = @intCast(queues.len),
            .queues = queues,
            .isr_status = .{},
            .device_config = device_config,
            .notify_callback = null,
            .notify_userdata = null,
            .irq_callback = null,
            .irq_userdata = null,
        };

        assert(self.queues.len == queues.len);
        assert(self.device_config.len == device_config.len);
    }

    pub fn deinit(self: *VirtioPciTransport) void {
        const layout = allocationLayout(self.num_queues, self.device_config.len) catch unreachable;
        self.queues = &.{};
        self.device_config = &.{};
        const allocation_ptr: [*]align(@alignOf(VirtioPciTransport)) u8 = @ptrCast(self);
        self.alloc.free(allocation_ptr[0..layout.size]);
    }

    pub fn setNotifyCallback(
        self: *VirtioPciTransport,
        callback: *const fn (u32, ?*anyopaque) void,
        userdata: ?*anyopaque,
    ) void {
        self.notify_callback = callback;
        self.notify_userdata = userdata;
    }

    pub fn setIrqCallback(
        self: *VirtioPciTransport,
        callback: *const fn (?*anyopaque) void,
        userdata: ?*anyopaque,
    ) void {
        self.irq_callback = callback;
        self.irq_userdata = userdata;
    }

    /// Limit a queue to the largest ring the backing device can service.
    pub fn setQueueSizeMax(self: *VirtioPciTransport, queue_index: u16, size_max: u16) void {
        assert(queue_index < self.queues.len);
        assert(size_max > 0);
        assert(size_max <= MAX_QUEUE_SIZE);

        const queue = &self.queues[queue_index];
        queue.size_max = size_max;
        queue.size = size_max;
    }

    /// Read from BAR0 region.
    pub fn readBar(self: *VirtioPciTransport, offset: u32, size: u8) u32 {
        assert(size == 1 or size == 2 or size == 4);

        if (offset < BAR_COMMON_CFG_OFFSET + BAR_COMMON_CFG_SIZE) {
            return self.readCommonCfg(@truncate(offset - BAR_COMMON_CFG_OFFSET), size);
        } else if (offset >= BAR_ISR_OFFSET and offset < BAR_ISR_OFFSET + BAR_ISR_SIZE) {
            return self.readIsr();
        } else if (offset >= BAR_NOTIFY_OFFSET and offset < BAR_NOTIFY_OFFSET + BAR_NOTIFY_SIZE) {
            return 0;
        } else if (offset >= BAR_DEVICE_CFG_OFFSET and offset < BAR_DEVICE_CFG_OFFSET + BAR_DEVICE_CFG_SIZE) {
            return self.readDeviceConfig(@truncate(offset - BAR_DEVICE_CFG_OFFSET), size);
        }
        return 0xFFFFFFFF;
    }

    /// Write to BAR0 region.
    pub fn writeBar(self: *VirtioPciTransport, offset: u32, size: u8, value: u32) void {
        assert(size == 1 or size == 2 or size == 4);

        if (offset < BAR_COMMON_CFG_OFFSET + BAR_COMMON_CFG_SIZE) {
            self.writeCommonCfg(@truncate(offset - BAR_COMMON_CFG_OFFSET), size, value);
        } else if (offset >= BAR_ISR_OFFSET and offset < BAR_ISR_OFFSET + BAR_ISR_SIZE) {
            self.isr_status = .{};
        } else if (offset >= BAR_NOTIFY_OFFSET and offset < BAR_NOTIFY_OFFSET + BAR_NOTIFY_SIZE) {
            self.handleNotify(value);
        } else if (offset >= BAR_DEVICE_CFG_OFFSET and offset < BAR_DEVICE_CFG_OFFSET + BAR_DEVICE_CFG_SIZE) {
            self.writeDeviceConfig(@truncate(offset - BAR_DEVICE_CFG_OFFSET), size, value);
        }
    }

    fn readCommonCfg(self: *VirtioPciTransport, offset: u8, size: u8) u32 {
        _ = size;
        return switch (@as(CommonCfgReg, @fromBackingInt(@intCast(offset)))) {
            .device_feature_select => self.device_feature_select,
            .device_feature => self.readDeviceFeatures(),
            .driver_feature_select => self.driver_feature_select,
            .driver_feature => self.readDriverFeatures(),
            .msix_config => 0xFFFF, // No MSI-X
            .num_queues => self.num_queues,
            .device_status => @intFromBool(self.status.acknowledge) |
                (@as(u32, @intFromBool(self.status.driver)) << 1) |
                (@as(u32, @intFromBool(self.status.driver_ok)) << 2) |
                (@as(u32, @intFromBool(self.status.features_ok)) << 3) |
                (@as(u32, @intFromBool(self.status.device_needs_reset)) << 6) |
                (@as(u32, @intFromBool(self.status.failed)) << 7),
            .config_generation => self.config_generation,
            .queue_select => self.queue_select,
            .queue_size => if (self.currentQueue()) |q| q.size else MAX_QUEUE_SIZE,
            .queue_msix_vector => 0xFFFF,
            .queue_enable => if (self.currentQueue()) |q| @intFromBool(q.enable) else 0,
            .queue_notify_off => if (self.currentQueue()) |q| q.notify_off else 0,
            .queue_desc_lo => if (self.currentQueue()) |q| @truncate(q.desc_addr) else 0,
            .queue_desc_hi => if (self.currentQueue()) |q| @truncate(q.desc_addr >> 32) else 0,
            .queue_driver_lo => if (self.currentQueue()) |q| @truncate(q.driver_addr) else 0,
            .queue_driver_hi => if (self.currentQueue()) |q| @truncate(q.driver_addr >> 32) else 0,
            .queue_device_lo => if (self.currentQueue()) |q| @truncate(q.device_addr) else 0,
            .queue_device_hi => if (self.currentQueue()) |q| @truncate(q.device_addr >> 32) else 0,
            .queue_reset => 0,
            else => 0,
        };
    }

    fn writeCommonCfg(self: *VirtioPciTransport, offset: u8, size: u8, value: u32) void {
        _ = size;
        switch (@as(CommonCfgReg, @fromBackingInt(@intCast(offset)))) {
            .device_feature_select => self.device_feature_select = value,
            .driver_feature_select => self.driver_feature_select = value,
            .driver_feature => self.writeDriverFeatures(value),
            .device_status => {
                self.handleStatusWrite(@truncate(value));
                log.debug("device {} status=0x{x}", .{ self.device_id, value & 0xff });
            },
            .queue_select => {
                if (value < self.num_queues) {
                    self.queue_select = @truncate(value);
                }
            },
            .queue_size => {
                if (self.currentQueue()) |q| {
                    if (value <= q.size_max) q.size = @truncate(value);
                }
            },
            .queue_enable => {
                if (self.currentQueue()) |q| {
                    q.enable = value != 0;
                    log.debug(
                        "device {} queue {} enabled={} size={} desc=0x{x} " ++
                            "driver=0x{x} device=0x{x}",
                        .{
                            self.device_id,
                            self.queue_select,
                            q.enable,
                            q.size,
                            q.desc_addr,
                            q.driver_addr,
                            q.device_addr,
                        },
                    );
                }
            },
            .queue_desc_lo => {
                if (self.currentQueue()) |q| {
                    q.desc_addr = (q.desc_addr & 0xFFFFFFFF00000000) | value;
                }
            },
            .queue_desc_hi => {
                if (self.currentQueue()) |q| {
                    q.desc_addr = (q.desc_addr & 0x00000000FFFFFFFF) | (@as(u64, value) << 32);
                }
            },
            .queue_driver_lo => {
                if (self.currentQueue()) |q| {
                    q.driver_addr = (q.driver_addr & 0xFFFFFFFF00000000) | value;
                }
            },
            .queue_driver_hi => {
                if (self.currentQueue()) |q| {
                    q.driver_addr = (q.driver_addr & 0x00000000FFFFFFFF) | (@as(u64, value) << 32);
                }
            },
            .queue_device_lo => {
                if (self.currentQueue()) |q| {
                    q.device_addr = (q.device_addr & 0xFFFFFFFF00000000) | value;
                }
            },
            .queue_device_hi => {
                if (self.currentQueue()) |q| {
                    q.device_addr = (q.device_addr & 0x00000000FFFFFFFF) | (@as(u64, value) << 32);
                }
            },
            .queue_reset => {
                if (value != 0) {
                    if (self.currentQueue()) |q| {
                        const size_max = q.size_max;
                        q.* = QueueConfig{ .size_max = size_max, .size = size_max };
                    }
                }
            },
            else => {},
        }
    }

    fn readIsr(self: *VirtioPciTransport) u32 {
        const status: u8 = @bitCast(self.isr_status);
        self.isr_status = .{};
        return status;
    }

    fn readDeviceConfig(self: *VirtioPciTransport, offset: u8, size: u8) u32 {
        if (@as(usize, offset) + size > self.device_config.len) return 0;

        return switch (size) {
            1 => self.device_config[offset],
            2 => @as(u32, self.device_config[offset]) |
                (@as(u32, self.device_config[offset + 1]) << 8),
            4 => @as(u32, self.device_config[offset]) |
                (@as(u32, self.device_config[offset + 1]) << 8) |
                (@as(u32, self.device_config[offset + 2]) << 16) |
                (@as(u32, self.device_config[offset + 3]) << 24),
            else => 0,
        };
    }

    fn writeDeviceConfig(self: *VirtioPciTransport, offset: u8, size: u8, value: u32) void {
        if (@as(usize, offset) + size > self.device_config.len) return;

        switch (size) {
            1 => self.device_config[offset] = @truncate(value),
            2 => {
                self.device_config[offset] = @truncate(value);
                self.device_config[offset + 1] = @truncate(value >> 8);
            },
            4 => {
                self.device_config[offset] = @truncate(value);
                self.device_config[offset + 1] = @truncate(value >> 8);
                self.device_config[offset + 2] = @truncate(value >> 16);
                self.device_config[offset + 3] = @truncate(value >> 24);
            },
            else => {},
        }
    }

    fn currentQueue(self: *VirtioPciTransport) ?*QueueConfig {
        if (self.queue_select < self.queues.len) {
            return &self.queues[self.queue_select];
        }
        return null;
    }

    fn readDeviceFeatures(self: *VirtioPciTransport) u32 {
        return switch (self.device_feature_select) {
            0 => @truncate(self.device_features),
            1 => @truncate(self.device_features >> 32),
            else => 0,
        };
    }

    fn readDriverFeatures(self: *VirtioPciTransport) u32 {
        return switch (self.driver_feature_select) {
            0 => @truncate(self.driver_features),
            1 => @truncate(self.driver_features >> 32),
            else => 0,
        };
    }

    fn writeDriverFeatures(self: *VirtioPciTransport, value: u32) void {
        switch (self.driver_feature_select) {
            0 => self.driver_features = (self.driver_features & 0xFFFFFFFF00000000) | value,
            1 => self.driver_features =
                (self.driver_features & 0x00000000FFFFFFFF) | (@as(u64, value) << 32),
            else => {},
        }
    }

    fn handleStatusWrite(self: *VirtioPciTransport, value: u8) void {
        if (value == 0) {
            self.reset();
            return;
        }
        self.status = @bitCast(value);
    }

    fn handleNotify(self: *VirtioPciTransport, queue_idx: u32) void {
        if (!self.isReady()) return;
        if (self.notify_callback) |cb| {
            cb(queue_idx, self.notify_userdata);
        }
    }

    pub fn reset(self: *VirtioPciTransport) void {
        self.status = .{};
        self.driver_features = 0;
        self.device_feature_select = 0;
        self.driver_feature_select = 0;
        self.queue_select = 0;
        self.isr_status = .{};

        for (self.queues) |*q| {
            const size_max = q.size_max;
            q.* = QueueConfig{ .size_max = size_max, .size = size_max };
        }
    }

    pub fn signalUsedBuffer(self: *VirtioPciTransport) void {
        self.isr_status.queue_interrupt = true;
        if (self.irq_callback) |cb| {
            cb(self.irq_userdata);
        }
    }

    pub fn signalConfigChange(self: *VirtioPciTransport) void {
        self.isr_status.config_change = true;
        self.config_generation +%= 1;
        if (self.irq_callback) |cb| {
            cb(self.irq_userdata);
        }
    }

    pub fn isReady(self: *VirtioPciTransport) bool {
        return self.status.driver_ok and self.status.features_ok;
    }

    /// Update device config (e.g., for virtio-blk capacity).
    pub fn setDeviceConfig(self: *VirtioPciTransport, data: []const u8) void {
        const len = @min(data.len, self.device_config.len);
        @memcpy(self.device_config[0..len], data[0..len]);
    }
};

/// Virtio PCI device with full PCI config space.
pub const VirtioPciDevice = struct {
    alloc: Allocator,
    transport: *VirtioPciTransport,

    /// PCI configuration space (4KB).
    config: [4096]u8,

    /// BAR0 address (assigned by OS/firmware).
    bar0_addr: u32,

    /// Optional shared-memory region exposed via VIRTIO_PCI_CAP_SHARED_MEMORY_CFG
    /// and a 64-bit prefetchable BAR at BAR4/BAR5.
    shm_id: u8 = 0,
    shm_size: u64 = 0,
    bar4_size: u64 = 0,
    bar4_addr: u64 = 0,
    bar4_callback: ?*const fn (addr: u64, userdata: ?*anyopaque) void = null,
    bar4_userdata: ?*anyopaque = null,

    const AllocationLayout = struct {
        transport_offset: usize,
        transport: VirtioPciTransport.AllocationLayout,
        size: usize,
    };

    fn allocationLayout(num_queues: u16, device_config_size: usize) Allocator.Error!AllocationLayout {
        comptime assert(@alignOf(VirtioPciDevice) >= @alignOf(VirtioPciTransport));
        const transport_offset = std.mem.alignForward(
            usize,
            @sizeOf(VirtioPciDevice),
            @alignOf(VirtioPciTransport),
        );
        const transport = try VirtioPciTransport.allocationLayout(
            num_queues,
            device_config_size,
        );
        const size = std.math.add(usize, transport_offset, transport.size) catch
            return error.OutOfMemory;
        assert(transport_offset >= @sizeOf(VirtioPciDevice));
        return .{ .transport_offset = transport_offset, .transport = transport, .size = size };
    }

    pub fn init(
        alloc: Allocator,
        virtio_device_id: u32,
        device_features: u64,
        num_queues: u16,
        device_config_size: usize,
    ) !*VirtioPciDevice {
        assert(virtio_device_id > 0);
        assert(virtio_device_id <= pci_device_type_max);
        const layout = try allocationLayout(num_queues, device_config_size);
        const allocation = try alloc.alignedAlloc(u8, .of(VirtioPciDevice), layout.size);
        errdefer alloc.free(allocation);
        const dev: *VirtioPciDevice = @ptrCast(allocation.ptr);
        const transport: *VirtioPciTransport = @ptrCast(@alignCast(
            allocation.ptr + layout.transport_offset,
        ));
        const queues_ptr: [*]QueueConfig = @ptrCast(@alignCast(
            allocation.ptr + layout.transport_offset + layout.transport.queues_offset,
        ));
        const queues = queues_ptr[0..num_queues];
        const device_config_offset = layout.transport_offset + layout.transport.device_config_offset;
        const device_config = allocation[device_config_offset..];
        transport.initEmbedded(alloc, virtio_device_id, device_features, queues, device_config);

        dev.* = .{
            .alloc = alloc,
            .transport = transport,
            .config = @as([4096]u8, @splat(0)),
            .bar0_addr = 0,
        };

        dev.initConfigSpace();

        assert(dev.transport.device_id == virtio_device_id);
        return dev;
    }

    pub fn deinit(self: *VirtioPciDevice) void {
        const layout = allocationLayout(
            self.transport.num_queues,
            self.transport.device_config.len,
        ) catch unreachable;
        self.transport.queues = &.{};
        self.transport.device_config = &.{};
        const allocation_ptr: [*]align(@alignOf(VirtioPciDevice)) u8 = @ptrCast(self);
        self.alloc.free(allocation_ptr[0..layout.size]);
    }

    fn initConfigSpace(self: *VirtioPciDevice) void {
        const virtio_device_id: u16 = @intCast(self.transport.device_id);
        const device_id = pci_device_id_modern_base + virtio_device_id;
        const subsystem_id = pci_subsystem_id_modern_base + virtio_device_id;

        self.setConfigU16(0x00, pci_vendor_id);
        self.setConfigU16(0x02, device_id);
        // Command: All disabled initially (UEFI enables after BAR assignment)
        self.setConfigU16(0x04, 0x0000);
        // Status: Capabilities list present
        self.setConfigU16(0x06, 0x0010);
        // Revision ID
        self.config[0x08] = 0x01;
        // PCI class code helps firmware and the guest choose the right driver.
        self.config[0x09] = 0x00; // Prog IF
        self.config[0x0A] = switch (self.transport.device_id) {
            16 => 0x80, // Other display controller, not virtio-vga
            else => 0x00,
        };
        self.config[0x0B] = switch (self.transport.device_id) {
            2 => 0x01, // Mass storage
            16 => 0x03, // Display controller
            else => 0x00,
        };
        // Header type
        self.config[0x0E] = 0x00;
        // BAR0: Memory, 32-bit, non-prefetchable (size set during BAR sizing)
        self.setConfigU32(0x10, 0x00000000);
        // Subsystem Vendor ID
        self.setConfigU16(0x2C, pci_vendor_id);
        // Values below 0x40 identify transitional devices to UEFI drivers.
        self.setConfigU16(0x2E, subsystem_id);
        // Capabilities pointer
        self.config[0x34] = 0x40;
        // Interrupt pin: INTA#
        self.config[0x3D] = 0x01;

        log.info("PCI config: vendor=0x{x} device=0x{x} subsystem=0x{x} " ++
            "class=0x{x:0>2}{x:0>2}{x:0>2}", .{
            pci_vendor_id,
            device_id,
            subsystem_id,
            self.config[0x0B],
            self.config[0x0A],
            self.config[0x09],
        });

        self.buildCapabilities();
    }

    fn buildCapabilities(self: *VirtioPciDevice) void {
        var cap_offset: u8 = 0x40;

        // Common configuration capability
        cap_offset = self.addCapability(cap_offset, .common_cfg, BAR_COMMON_CFG_OFFSET, BAR_COMMON_CFG_SIZE, false);

        // Notification capability (with multiplier)
        const notify_cap_offset = cap_offset;
        cap_offset = self.addCapability(cap_offset, .notify_cfg, BAR_NOTIFY_OFFSET, BAR_NOTIFY_SIZE, false);
        // Add notify_off_multiplier (0 = same address for all queues)
        self.setConfigU32(notify_cap_offset + 16, 0);

        // ISR status capability
        cap_offset = self.addCapability(cap_offset, .isr_cfg, BAR_ISR_OFFSET, BAR_ISR_SIZE, false);

        const has_shm = self.shm_size != 0;
        // Device-specific configuration capability
        cap_offset = self.addCapability(
            cap_offset,
            .device_cfg,
            BAR_DEVICE_CFG_OFFSET,
            @intCast(self.transport.device_config.len),
            !has_shm,
        );

        if (has_shm) {
            _ = self.addSharedMemoryCapability(cap_offset, self.shm_id, self.shm_size);
        }
    }

    fn addSharedMemoryCapability(self: *VirtioPciDevice, offset: u8, shm_id: u8, length: u64) u8 {
        const cap_len: u8 = @sizeOf(VirtioPciCap64);
        assert(cap_len == 24);
        self.config[offset + 0] = PCI_CAP_ID_VNDR;
        self.config[offset + 1] = 0; // end of capability chain
        self.config[offset + 2] = cap_len;
        self.config[offset + 3] = @backingInt(CapType.shared_memory_cfg);
        self.config[offset + 4] = SHM_BAR_INDEX;
        self.config[offset + 5] = shm_id;
        self.config[offset + 6] = 0;
        self.config[offset + 7] = 0;
        self.setConfigU32At(offset + 8, 0); // offset_lo
        self.setConfigU32At(offset + 12, @truncate(length)); // length_lo
        self.setConfigU32At(offset + 16, 0); // offset_hi
        self.setConfigU32At(offset + 20, @truncate(length >> 32)); // length_hi
        return offset + cap_len;
    }

    /// Expose a virtio shared memory region (e.g. VIRTIO_GPU_SHM_ID_HOST_VISIBLE = 1)
    /// via VIRTIO_PCI_CAP_SHARED_MEMORY_CFG backed by a 64-bit prefetchable BAR at BAR4/BAR5.
    pub fn setShmRegion(self: *VirtioPciDevice, shm_id: u8, size: u64, initial_bar_addr: u64) void {
        assert(size > 0);
        const min_size = @max(size, shm_bar_min_size);
        const bar_size = std.math.ceilPowerOfTwo(u64, min_size) catch unreachable;
        const mask64 = ~(bar_size - 1);
        const aligned_addr = initial_bar_addr & mask64;

        self.shm_id = shm_id;
        self.shm_size = size;
        self.bar4_size = bar_size;
        self.bar4_addr = aligned_addr;

        self.setConfigU32(
            BAR4_CONFIG_OFFSET,
            (@as(u32, @truncate(aligned_addr)) & ~@as(u32, 0xF)) | BAR_TYPE_64BIT_PREFETCH,
        );
        self.setConfigU32(BAR5_CONFIG_OFFSET, @truncate(aligned_addr >> 32));
        self.buildCapabilities();
    }

    /// Register a callback invoked whenever firmware/OS assigns or relocates BAR4/BAR5.
    pub fn setBar4Callback(
        self: *VirtioPciDevice,
        callback: *const fn (addr: u64, userdata: ?*anyopaque) void,
        userdata: ?*anyopaque,
    ) void {
        self.bar4_callback = callback;
        self.bar4_userdata = userdata;
    }

    /// Get the currently assigned 64-bit BAR4 address (0 if no SHM region).
    pub fn getBar4Addr(self: *const VirtioPciDevice) u64 {
        return self.bar4_addr;
    }

    fn addCapability(self: *VirtioPciDevice, offset: u8, cap_type: CapType, bar_offset: u32, length: u32, is_last: bool) u8 {
        const cap_len: u8 = if (cap_type == .notify_cfg) 20 else 16;
        const next_offset = offset + cap_len;

        self.config[offset + 0] = PCI_CAP_ID_VNDR;
        self.config[offset + 1] = if (is_last) 0 else next_offset; // next capability or 0 for end
        self.config[offset + 2] = cap_len;
        self.config[offset + 3] = @backingInt(cap_type);
        self.config[offset + 4] = 0; // BAR0
        self.config[offset + 5] = 0; // id
        self.config[offset + 6] = 0; // padding
        self.config[offset + 7] = 0; // padding
        self.setConfigU32At(offset + 8, bar_offset);
        self.setConfigU32At(offset + 12, length);

        return next_offset;
    }

    fn setConfigU16(self: *VirtioPciDevice, offset: u8, value: u16) void {
        self.config[offset] = @truncate(value);
        self.config[offset + 1] = @truncate(value >> 8);
    }

    fn setConfigU32(self: *VirtioPciDevice, offset: u8, value: u32) void {
        self.config[offset] = @truncate(value);
        self.config[offset + 1] = @truncate(value >> 8);
        self.config[offset + 2] = @truncate(value >> 16);
        self.config[offset + 3] = @truncate(value >> 24);
    }

    fn setConfigU32At(self: *VirtioPciDevice, offset: u8, value: u32) void {
        self.config[offset] = @truncate(value);
        self.config[offset + 1] = @truncate(value >> 8);
        self.config[offset + 2] = @truncate(value >> 16);
        self.config[offset + 3] = @truncate(value >> 24);
    }

    /// Read PCI configuration space.
    pub fn readConfig(self: *VirtioPciDevice, offset: u12, size: u8) u64 {
        assert(size == 1 or size == 2 or size == 4);
        if (@as(usize, offset) + size > self.config.len) return 0xFFFFFFFF;

        return switch (size) {
            1 => self.config[offset],
            2 => @as(u16, self.config[offset]) | (@as(u16, self.config[offset + 1]) << 8),
            4 => @as(u32, self.config[offset]) |
                (@as(u32, self.config[offset + 1]) << 8) |
                (@as(u32, self.config[offset + 2]) << 16) |
                (@as(u32, self.config[offset + 3]) << 24),
            else => 0xFFFFFFFF,
        };
    }

    /// Write PCI configuration space.
    pub fn writeConfig(self: *VirtioPciDevice, offset: u12, size: u8, value: u64) void {
        assert(size == 1 or size == 2 or size == 4);
        if (@as(usize, offset) + size > self.config.len) return;

        if (self.bar4_size != 0) {
            if (self.writeBar4Config(offset, size, value)) return;
        }

        switch (config_policy.writeType0(&self.config, offset, size, value)) {
            .none => {},
            .bar0_probe => log.debug("BAR0 sizing: returning 0xFFFFF000 (4KB)", .{}),
            .bar0_assigned => |address| {
                self.bar0_addr = address;
                log.debug(
                    "device {} BAR0 assigned to 0x{x}",
                    .{ self.transport.device_id, address },
                );
            },
        }
    }

    fn writeBar4Config(self: *VirtioPciDevice, offset: u12, size: u8, value: u64) bool {
        const start: usize = offset;
        const end: usize = start + size;
        if (end <= BAR4_CONFIG_OFFSET or start >= BAR5_CONFIG_OFFSET + 4) return false;

        const mask64 = ~(self.bar4_size - 1);
        const mask_lo: u32 = @truncate(mask64);
        const mask_hi: u32 = @truncate(mask64 >> 32);

        if (offset == BAR4_CONFIG_OFFSET and size == 4 and
            @as(u32, @truncate(value)) == std.math.maxInt(u32))
        {
            self.setConfigU32(
                BAR4_CONFIG_OFFSET,
                (mask_lo & ~@as(u32, 0xF)) | BAR_TYPE_64BIT_PREFETCH,
            );
            log.debug("device {} BAR4 low sizing: 0x{x}", .{ self.transport.device_id, mask_lo });
            return true;
        }
        if (offset == BAR5_CONFIG_OFFSET and size == 4 and
            @as(u32, @truncate(value)) == std.math.maxInt(u32))
        {
            self.setConfigU32(BAR5_CONFIG_OFFSET, mask_hi);
            log.debug("device {} BAR5 high sizing: 0x{x}", .{ self.transport.device_id, mask_hi });
            return true;
        }

        for (0..size) |index| {
            const byte_offset = start + index;
            if (byte_offset >= BAR4_CONFIG_OFFSET and byte_offset < BAR5_CONFIG_OFFSET + 4) {
                self.config[byte_offset] = @truncate(value >> @intCast(index * 8));
            }
        }
        const raw_lo: u32 = @truncate(self.readConfig(BAR4_CONFIG_OFFSET, 4));
        const raw_hi: u32 = @truncate(self.readConfig(BAR5_CONFIG_OFFSET, 4));
        const assigned_lo = (raw_lo & mask_lo) & ~@as(u32, 0xF);
        const assigned_hi = raw_hi & mask_hi;
        self.setConfigU32(BAR4_CONFIG_OFFSET, assigned_lo | BAR_TYPE_64BIT_PREFETCH);
        self.setConfigU32(BAR5_CONFIG_OFFSET, assigned_hi);
        self.bar4_addr = (@as(u64, assigned_hi) << 32) | assigned_lo;
        log.debug(
            "device {} BAR4/5 assigned to 0x{x}",
            .{ self.transport.device_id, self.bar4_addr },
        );
        if (self.bar4_callback) |cb| {
            cb(self.bar4_addr, self.bar4_userdata);
        }
        return start >= BAR4_CONFIG_OFFSET and end <= BAR5_CONFIG_OFFSET + 4;
    }

    /// Read from BAR0 MMIO region.
    pub fn readBar0(self: *VirtioPciDevice, offset: u32, size: u8) u32 {
        return self.transport.readBar(offset, size);
    }

    /// Write to BAR0 MMIO region.
    pub fn writeBar0(self: *VirtioPciDevice, offset: u32, size: u8, value: u32) void {
        self.transport.writeBar(offset, size, value);
    }

    /// Get the assigned BAR0 address.
    pub fn getBar0Addr(self: *VirtioPciDevice) u32 {
        return self.bar0_addr;
    }
};

// =============================================================================
// Tests
// =============================================================================

test "VirtioPciTransport init" {
    const transport = try VirtioPciTransport.init(std.testing.allocator, 2, 0, 1, 64);
    defer transport.deinit();

    try std.testing.expectEqual(@as(u32, 2), transport.device_id);
    try std.testing.expectEqual(@as(u16, 1), transport.num_queues);
}

test "VirtioPciDevice supports twelve console queues" {
    const queue_count: u16 = 12;
    const device = try VirtioPciDevice.init(
        std.testing.allocator,
        3,
        0,
        queue_count,
        12,
    );
    defer device.deinit();

    try std.testing.expectEqual(queue_count, device.transport.num_queues);
    try std.testing.expectEqual(@as(usize, queue_count), device.transport.queues.len);
    device.transport.setQueueSizeMax(queue_count - 1, 128);
    try std.testing.expectEqual(@as(u16, 128), device.transport.queues[11].size_max);
}

test "virtio GPU uses the modern device id and display class" {
    const device = try VirtioPciDevice.init(std.testing.allocator, 16, 0, 2, 16);
    defer device.deinit();

    try std.testing.expectEqual(@as(u64, 0x1050), device.readConfig(0x02, 2));
    try std.testing.expectEqual(@as(u64, 0x0050), device.readConfig(0x2E, 2));
    try std.testing.expectEqual(@as(u8, 0x03), device.config[0x0B]);
    try std.testing.expectEqual(@as(u8, 0x80), device.config[0x0A]);
}

test "VirtioPciTransport allocation profile" {
    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const num_queues: u16 = 2;
    const device_config_size: usize = 64;
    const transport = try VirtioPciTransport.init(
        counted.allocator(),
        2,
        0,
        num_queues,
        device_config_size,
    );
    defer transport.deinit();

    try std.testing.expectEqual(@as(usize, 1), counted.allocations);
    try std.testing.expectEqual(
        @sizeOf(VirtioPciTransport) + @as(usize, num_queues) * @sizeOf(QueueConfig) +
            device_config_size,
        counted.allocated_bytes,
    );
}

test "VirtioPciTransport common config read" {
    const transport = try VirtioPciTransport.init(std.testing.allocator, 2, 0x100, 2, 64);
    defer transport.deinit();

    // Read num_queues
    const num_queues = transport.readBar(BAR_COMMON_CFG_OFFSET + @backingInt(CommonCfgReg.num_queues), 2);
    try std.testing.expectEqual(@as(u32, 2), num_queues);

    // Read device_feature (low 32 bits)
    transport.device_feature_select = 0;
    const features_lo = transport.readBar(BAR_COMMON_CFG_OFFSET + @backingInt(CommonCfgReg.device_feature), 4);
    try std.testing.expectEqual(@as(u32, 0x100), features_lo);
}

test "VirtioPciTransport preserves device queue limits across resets" {
    const transport = try VirtioPciTransport.init(std.testing.allocator, 3, 0, 1, 0);
    defer transport.deinit();
    const size_offset = @backingInt(CommonCfgReg.queue_size);
    const reset_offset = @backingInt(CommonCfgReg.queue_reset);

    transport.setQueueSizeMax(0, 128);
    try std.testing.expectEqual(@as(u32, 128), transport.readBar(size_offset, 2));
    transport.writeBar(size_offset, 2, 256);
    try std.testing.expectEqual(@as(u32, 128), transport.readBar(size_offset, 2));
    transport.writeBar(size_offset, 2, 64);
    transport.writeBar(reset_offset, 2, 1);
    try std.testing.expectEqual(@as(u32, 128), transport.readBar(size_offset, 2));

    transport.writeBar(size_offset, 2, 64);
    transport.reset();
    try std.testing.expectEqual(@as(u32, 128), transport.readBar(size_offset, 2));
}

test "VirtioPciTransport rejects malformed BAR accesses" {
    const transport = try VirtioPciTransport.init(std.testing.allocator, 2, 0, 1, 64);
    defer transport.deinit();

    try std.testing.expectEqual(@as(u32, 0), transport.readBar(0x01, 1));
    transport.writeBar(0x01, 1, 0xAA);

    const config_edge = BAR_DEVICE_CFG_OFFSET + 255;
    try std.testing.expectEqual(@as(u32, 0), transport.readBar(config_edge, 4));
    transport.writeBar(config_edge, 4, 0xAABBCCDD);
    try std.testing.expectEqual(@as(u8, 0), transport.device_config[63]);
}

test "VirtioPciTransport preserves standard high device status bits" {
    const transport = try VirtioPciTransport.init(std.testing.allocator, 2, 0, 1, 64);
    defer transport.deinit();

    const status_offset = @backingInt(CommonCfgReg.device_status);
    transport.writeBar(status_offset, 1, 0xC3);

    try std.testing.expectEqual(@as(u32, 0xC3), transport.readBar(status_offset, 1));
}

test "VirtioPciTransport ignores feature selector pages above one" {
    const features: u64 = 0x1122_3344_5566_7788;
    const transport = try VirtioPciTransport.init(std.testing.allocator, 2, features, 1, 64);
    defer transport.deinit();

    transport.writeBar(@backingInt(CommonCfgReg.device_feature_select), 4, 2);
    try std.testing.expectEqual(
        @as(u32, 0),
        transport.readBar(@backingInt(CommonCfgReg.device_feature), 4),
    );

    transport.writeBar(@backingInt(CommonCfgReg.driver_feature_select), 4, 2);
    transport.writeBar(@backingInt(CommonCfgReg.driver_feature), 4, std.math.maxInt(u32));
    try std.testing.expectEqual(@as(u64, 0), transport.driver_features);
}

test "VirtioPciTransport notifications require a ready driver" {
    const State = struct {
        notifications: usize = 0,
        queue: u32 = 0,

        fn notify(queue: u32, userdata: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.notifications += 1;
            self.queue = queue;
        }
    };
    const transport = try VirtioPciTransport.init(std.testing.allocator, 2, 0, 1, 64);
    defer transport.deinit();
    var state = State{};
    transport.setNotifyCallback(State.notify, &state);

    transport.writeBar(BAR_NOTIFY_OFFSET, 4, 7);
    try std.testing.expectEqual(@as(usize, 0), state.notifications);

    transport.writeBar(@backingInt(CommonCfgReg.device_status), 1, 0x0C);
    transport.writeBar(BAR_NOTIFY_OFFSET, 4, 7);
    try std.testing.expectEqual(@as(usize, 1), state.notifications);
    try std.testing.expectEqual(@as(u32, 7), state.queue);
}

test "VirtioPciTransport config changes raise an interrupt" {
    const State = struct {
        irqs: usize = 0,

        fn irq(userdata: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.irqs += 1;
        }
    };
    const transport = try VirtioPciTransport.init(std.testing.allocator, 2, 0, 1, 64);
    defer transport.deinit();
    var state = State{};
    transport.setIrqCallback(State.irq, &state);

    transport.signalConfigChange();

    try std.testing.expectEqual(@as(usize, 1), state.irqs);
    try std.testing.expect(transport.isr_status.config_change);
    try std.testing.expectEqual(@as(u8, 1), transport.config_generation);
}

test "VirtioPciTransport ignores unnamed common configuration offsets" {
    const transport = try VirtioPciTransport.init(std.testing.allocator, 2, 0, 1, 64);
    defer transport.deinit();

    try std.testing.expectEqual(@as(u32, 0), transport.readBar(0x03, 1));
    transport.writeBar(0x03, 1, std.math.maxInt(u32));
    try std.testing.expectEqual(@as(u32, 0), transport.readBar(0x03, 1));
}

test "VirtioPciTransport rejects device config accesses crossing the BAR window" {
    const transport = try VirtioPciTransport.init(std.testing.allocator, 2, 0, 1, 256);
    defer transport.deinit();

    const last = BAR_DEVICE_CFG_OFFSET + BAR_DEVICE_CFG_SIZE - 1;
    transport.writeBar(last, 1, 0xA5);
    try std.testing.expectEqual(@as(u32, 0), transport.readBar(last, 4));
    transport.writeBar(last, 4, 0);
    try std.testing.expectEqual(@as(u32, 0xA5), transport.readBar(last, 1));
}

test "VirtioPciDevice exposes an EDK2-compatible modern identity" {
    const dev = try VirtioPciDevice.init(std.testing.allocator, 2, 0, 1, 64);
    defer dev.deinit();

    try std.testing.expectEqual(@as(u64, 0x1AF4), dev.readConfig(0x00, 2));
    try std.testing.expectEqual(@as(u64, 0x1042), dev.readConfig(0x02, 2));
    try std.testing.expectEqual(@as(u64, 0x01), dev.readConfig(0x08, 1));
    try std.testing.expectEqual(@as(u64, 0x0042), dev.readConfig(0x2E, 2));
    try std.testing.expectEqual(@as(u64, 0x10), dev.readConfig(0x06, 2));
    try std.testing.expectEqual(@as(u64, 0x40), dev.readConfig(0x34, 1));
}

test "VirtioPciDevice rejects config reads crossing its address space" {
    const dev = try VirtioPciDevice.init(std.testing.allocator, 2, 0, 1, 64);
    defer dev.deinit();

    try std.testing.expectEqual(
        @as(u64, 0xFFFF_FFFF),
        dev.readConfig(std.math.maxInt(u12), 4),
    );
}

test "VirtioPciDevice preserves read-only identity and partial BAR bytes" {
    const dev = try VirtioPciDevice.init(std.testing.allocator, 2, 0, 1, 64);
    defer dev.deinit();

    dev.writeConfig(0x00, 2, 0);
    dev.writeConfig(0x12, 1, 0xAB);
    dev.writeConfig(0x10, 1, 0x50);

    try std.testing.expectEqual(@as(u64, 0x1AF4), dev.readConfig(0x00, 2));
    try std.testing.expectEqual(@as(u64, 0x00AB_0000), dev.readConfig(0x10, 4));
    try std.testing.expectEqual(@as(u32, 0x00AB_0000), dev.getBar0Addr());
}

test "VirtioPciDevice allocation profile" {
    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const num_queues: u16 = 2;
    const device_config_size: usize = 64;
    const dev = try VirtioPciDevice.init(
        counted.allocator(),
        2,
        0,
        num_queues,
        device_config_size,
    );
    defer dev.deinit();

    try std.testing.expectEqual(@as(usize, 1), counted.allocations);
    try std.testing.expectEqual(
        @sizeOf(VirtioPciDevice) + @sizeOf(VirtioPciTransport) +
            @as(usize, num_queues) * @sizeOf(QueueConfig) + device_config_size,
        counted.allocated_bytes,
    );
}

test "VirtioPciDevice BAR sizing" {
    const dev = try VirtioPciDevice.init(std.testing.allocator, 2, 0, 1, 64);
    defer dev.deinit();

    // Write all 1s to BAR0
    dev.writeConfig(0x10, 4, 0xFFFFFFFF);

    // Read back should show size mask
    const bar0 = dev.readConfig(0x10, 4);
    try std.testing.expectEqual(@as(u64, 0xFFFFF000), bar0);
}

test "VirtioPciDevice SHM capability and 64-bit BAR4/5 sizing and relocation" {
    const State = struct {
        last_addr: u64 = 0,
        calls: usize = 0,

        fn onBar4(addr: u64, userdata: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.last_addr = addr;
            self.calls += 1;
        }
    };

    const dev = try VirtioPciDevice.init(std.testing.allocator, 16, 0, 2, 16);
    defer dev.deinit();

    const shm_size: u64 = 512 * 1024 * 1024; // 512 MiB
    const initial_base: u64 = 0x1_8000_0000;
    dev.setShmRegion(1, shm_size, initial_base);

    var state = State{};
    dev.setBar4Callback(State.onBar4, &state);

    // Walk PCI capability chain to find VIRTIO_PCI_CAP_SHARED_MEMORY_CFG (type 8).
    var ptr: u8 = @truncate(dev.readConfig(0x34, 1));
    var found_shm = false;
    while (ptr != 0) {
        const cap_vndr: u8 = @truncate(dev.readConfig(ptr, 1));
        const cap_next: u8 = @truncate(dev.readConfig(ptr + 1, 1));
        const cap_len: u8 = @truncate(dev.readConfig(ptr + 2, 1));
        const cfg_type: u8 = @truncate(dev.readConfig(ptr + 3, 1));
        try std.testing.expectEqual(PCI_CAP_ID_VNDR, cap_vndr);
        if (cfg_type == @backingInt(CapType.shared_memory_cfg)) {
            found_shm = true;
            try std.testing.expectEqual(@as(u8, 24), cap_len);
            try std.testing.expectEqual(SHM_BAR_INDEX, @as(u8, @truncate(dev.readConfig(ptr + 4, 1))));
            try std.testing.expectEqual(@as(u8, 1), @as(u8, @truncate(dev.readConfig(ptr + 5, 1))));
            const off_lo: u64 = dev.readConfig(ptr + 8, 4);
            const len_lo: u64 = dev.readConfig(ptr + 12, 4);
            const off_hi: u64 = dev.readConfig(ptr + 16, 4);
            const len_hi: u64 = dev.readConfig(ptr + 20, 4);
            try std.testing.expectEqual(@as(u64, 0), off_lo | (off_hi << 32));
            try std.testing.expectEqual(shm_size, len_lo | (len_hi << 32));
        }
        ptr = cap_next;
    }
    try std.testing.expect(found_shm);

    // Initial BAR4/BAR5 reads back 64-bit prefetchable type bits + initial address.
    try std.testing.expectEqual(@as(u64, 0x8000_000C), dev.readConfig(BAR4_CONFIG_OFFSET, 4));
    try std.testing.expectEqual(@as(u64, 0x0000_0001), dev.readConfig(BAR5_CONFIG_OFFSET, 4));
    try std.testing.expectEqual(initial_base, dev.getBar4Addr());

    // Size probe on BAR4/BAR5 must return 512 MiB mask without altering bar4_addr.
    dev.writeConfig(BAR4_CONFIG_OFFSET, 4, 0xFFFF_FFFF);
    dev.writeConfig(BAR5_CONFIG_OFFSET, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u64, 0xE000_000C), dev.readConfig(BAR4_CONFIG_OFFSET, 4));
    try std.testing.expectEqual(@as(u64, 0xFFFF_FFFF), dev.readConfig(BAR5_CONFIG_OFFSET, 4));
    try std.testing.expectEqual(initial_base, dev.getBar4Addr());
    try std.testing.expectEqual(@as(usize, 0), state.calls);

    // OS relocates BAR4/BAR5 to 0x2_4000_0000 (aligned to 512 MiB -> 0x2_4000_0000).
    dev.writeConfig(BAR4_CONFIG_OFFSET, 4, 0x4000_0000);
    dev.writeConfig(BAR5_CONFIG_OFFSET, 4, 0x0000_0002);
    try std.testing.expectEqual(@as(u64, 0x2_4000_0000), dev.getBar4Addr());
    try std.testing.expectEqual(@as(u64, 0x4000_000C), dev.readConfig(BAR4_CONFIG_OFFSET, 4));
    try std.testing.expectEqual(@as(u64, 0x0000_0002), dev.readConfig(BAR5_CONFIG_OFFSET, 4));
    try std.testing.expectEqual(@as(u64, 0x2_4000_0000), state.last_addr);
    try std.testing.expect(state.calls >= 1);
}
