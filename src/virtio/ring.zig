//! Guest-memory virtqueue (split ring) processing helpers.
//!
//! Devices process descriptor chains directly out of guest memory:
//! read the avail ring, walk descriptor chains, write the used ring.
//! All calls must happen on the vCPU thread.

const std = @import("std");
const assert = @import("../quirks.zig").inlineAssert;
const GuestMemory = @import("../guest_memory.zig").GuestMemory;
const mmio = @import("mmio.zig");

pub const GetMemFn = *const fn (addr: u64, len: usize) ?[]u8;

fn guestAddress(base: u64, offset: u64, len: usize) ?u64 {
    const addr = std.math.add(u64, base, offset) catch return null;
    const len_u64 = std.math.cast(u64, len) orelse return null;
    _ = std.math.add(u64, addr, len_u64) catch return null;
    return addr;
}

fn indexedGuestAddress(
    base: u64,
    header_size: u64,
    index: u16,
    entry_size: u64,
    len: usize,
) ?u64 {
    const entry_offset = std.math.mul(u64, index, entry_size) catch return null;
    const offset = std.math.add(u64, header_size, entry_offset) catch return null;
    return guestAddress(base, offset, len);
}

pub fn get(accessor: anytype, address: u64, length: usize) ?[]u8 {
    return switch (@typeInfo(@TypeOf(accessor))) {
        .@"fn", .pointer => accessor(address, length),
        .@"struct" => accessor.get(address, length),
        else => @compileError("unsupported guest-memory accessor"),
    };
}

pub const AVAIL_F_NO_INTERRUPT: u16 = 1;
pub const USED_F_NO_NOTIFY: u16 = 1;

/// Split virtqueue transport feature bits (virtio 1.2 section 6).
pub const Features = struct {
    pub const INDIRECT_DESC: u64 = 1 << 28;
    pub const EVENT_IDX: u64 = 1 << 29;
    pub const RING_COMMON: u64 = INDIRECT_DESC | EVENT_IDX;
};

/// Virtio 1.2 section 2.7.7.2 event index comparison (wrapping u16).
/// Returns true iff `event_idx` falls in `[old_idx, new_idx)`.
pub inline fn needEvent(event_idx: u16, new_idx: u16, old_idx: u16) bool {
    return (new_idx -% event_idx -% 1) < (new_idx -% old_idx);
}

inline fn ringIndex(pos: u16, num: u16) usize {
    assert(num > 0);
    if ((num & (num - 1)) == 0) {
        return @as(usize, pos & (num - 1));
    }
    return @as(usize, pos % num);
}

inline fn memoryBarrier() void {
    switch (@import("builtin").cpu.arch) {
        .aarch64 => asm volatile ("dmb ish" ::: .{ .memory = true }),
        .x86_64 => asm volatile ("mfence" ::: .{ .memory = true }),
        else => {
            var dummy: u32 = 0;
            _ = @atomicRmw(u32, &dummy, .Xchg, 0, .seq_cst);
        },
    }
}

inline fn loadU16Acquire(bytes: *const [2]u8) u16 {
    if ((@intFromPtr(bytes) & 1) == 0) {
        const ptr: *const u16 = @ptrCast(@alignCast(bytes));
        return std.mem.littleToNative(u16, @atomicLoad(u16, ptr, .acquire));
    }
    const val = std.mem.readInt(u16, bytes, .little);
    memoryBarrier();
    return val;
}

inline fn storeU16Release(bytes: *[2]u8, value: u16) void {
    if ((@intFromPtr(bytes) & 1) == 0) {
        const ptr: *u16 = @ptrCast(@alignCast(bytes));
        @atomicStore(u16, ptr, std.mem.nativeToLittle(u16, value), .release);
        return;
    }
    memoryBarrier();
    std.mem.writeInt(u16, bytes, value, .little);
}

/// A descriptor read out of guest memory.
pub const Desc = struct {
    addr: u64,
    len: u32,
    flags: u16,
    next: u16,

    pub const F_NEXT: u16 = 1;
    pub const F_WRITE: u16 = 2;
    pub const F_INDIRECT: u16 = 4;

    pub fn isWrite(self: Desc) bool {
        return (self.flags & F_WRITE) != 0;
    }

    pub fn hasNext(self: Desc) bool {
        return (self.flags & F_NEXT) != 0;
    }

    pub fn isIndirect(self: Desc) bool {
        return (self.flags & F_INDIRECT) != 0;
    }
};

/// Return the first device-readable descriptor's guest slice from `descs`.
pub fn firstReadable(descs: []const Desc, memory: GuestMemory) ?[]u8 {
    for (descs) |d| {
        if (!d.isWrite() and guestAddress(d.addr, 0, d.len) != null) {
            if (memory.get(d.addr, d.len)) |mem| return mem;
        }
    }
    return null;
}

/// Return the first device-writable descriptor's guest slice from `descs`.
pub fn firstWritable(descs: []const Desc, memory: GuestMemory) ?[]u8 {
    for (descs) |d| {
        if (d.isWrite() and guestAddress(d.addr, 0, d.len) != null) {
            if (memory.get(d.addr, d.len)) |mem| return mem;
        }
    }
    return null;
}

/// Pre-validated, pre-sliced view over a split virtqueue in guest memory.
///
/// Slices descriptor table, avail ring, and used ring once per drain, batches
/// used-ring index publication with release ordering, supports `EVENT_IDX`
/// (`avail_event` / `used_event`), `AVAIL_F_NO_INTERRUPT`, and bounded
/// `INDIRECT_DESC` tables without 1 KiB by-value chain copies.
pub const QueueView = struct {
    num: u16,
    mask: u16,
    desc_table: []const u8,
    avail_ring: []const u8,
    used_ring: []u8,
    avail_idx: u16,
    used_idx_start: u16,
    used_idx: u16,
    event_idx: bool,
    indirect_desc: bool,
    memory: GuestMemory,

    pub fn init(qc: mmio.QueueConfig, driver_features: u64, memory: GuestMemory) ?QueueView {
        if (!qc.ready or qc.num == 0) return null;
        const num_usize: usize = qc.num;
        const desc_bytes = std.math.mul(usize, num_usize, 16) catch return null;
        const event_idx = (driver_features & Features.EVENT_IDX) != 0;
        const event_tail: usize = if (event_idx) 2 else 0;
        const avail_bytes = 4 + num_usize * 2 + event_tail;
        const used_bytes = 4 + num_usize * 8 + event_tail;

        const desc_addr = guestAddress(qc.desc_addr, 0, desc_bytes) orelse return null;
        const avail_addr = guestAddress(qc.driver_addr, 0, avail_bytes) orelse return null;
        const used_addr = guestAddress(qc.device_addr, 0, used_bytes) orelse return null;

        const desc_table = memory.get(desc_addr, desc_bytes) orelse return null;
        const avail_ring = memory.get(avail_addr, avail_bytes) orelse return null;
        const used_ring = memory.get(used_addr, used_bytes) orelse return null;

        const avail_idx = loadU16Acquire(avail_ring[2..4]);
        const used_idx = std.mem.readInt(u16, used_ring[2..4], .little);
        const mask: u16 = if ((qc.num & (qc.num - 1)) == 0) qc.num - 1 else 0;

        return .{
            .num = qc.num,
            .mask = mask,
            .desc_table = desc_table,
            .avail_ring = avail_ring,
            .used_ring = used_ring,
            .avail_idx = avail_idx,
            .used_idx_start = used_idx,
            .used_idx = used_idx,
            .event_idx = event_idx,
            .indirect_desc = (driver_features & Features.INDIRECT_DESC) != 0,
            .memory = memory,
        };
    }

    inline fn slot(self: *const QueueView, pos: u16) usize {
        if (self.mask != 0) return @as(usize, pos & self.mask);
        return @as(usize, pos % self.num);
    }

    /// Pending entries clamped to `self.num`.
    pub inline fn boundedPending(self: *const QueueView, last_avail: u16) u16 {
        return @min(self.avail_idx -% last_avail, self.num);
    }

    /// Pending entries, or null if the guest jumped past `self.num`.
    pub inline fn validPending(self: *const QueueView, last_avail: u16) ?u16 {
        const count = self.avail_idx -% last_avail;
        if (count > self.num) return null;
        return count;
    }

    /// Read and bounds-check the descriptor head index at `pos` in the avail ring.
    pub inline fn availHead(self: *const QueueView, pos: u16) ?u16 {
        const off = 4 + self.slot(pos) * 2;
        const head = std.mem.readInt(u16, self.avail_ring[off..][0..2], .little);
        if (head >= self.num) return null;
        return head;
    }

    /// Read one descriptor directly out of the pre-sliced descriptor table.
    pub inline fn readDesc(self: *const QueueView, idx: u16) ?Desc {
        if (idx >= self.num) return null;
        const off = @as(usize, idx) * 16;
        return decodeDesc(self.desc_table[off..][0..16]);
    }

    /// Collect a descriptor chain starting at `head` into `out` without
    /// returning a large by-value struct. Supports indirect descriptor tables
    /// bounded by `self.num` and `out.len`.
    pub fn collectChain(self: *const QueueView, head: u16, out: []Desc) usize {
        if (head >= self.num or out.len == 0) return 0;
        const first = self.readDesc(head) orelse return 0;
        if (first.isIndirect()) {
            // Virtio 1.2 section 2.7.5.3: indirect descriptor requires
            // VIRTIO_F_RING_INDIRECT_DESC, must not chain with NEXT, length
            // must be a non-zero multiple of 16, and table size is strictly
            // bounded by queue size.
            if (!self.indirect_desc or first.hasNext() or first.len == 0 or (first.len & 15) != 0) {
                return 0;
            }
            const table_entries: usize = first.len / 16;
            if (table_entries > self.num) return 0;
            const table_addr = guestAddress(first.addr, 0, first.len) orelse return 0;
            const table = self.memory.get(table_addr, first.len) orelse return 0;

            var count: usize = 0;
            var idx: u16 = 0;
            const limit = @min(table_entries, out.len);
            while (count < limit) {
                if (idx >= table_entries) return 0;
                const off = @as(usize, idx) * 16;
                const desc = decodeDesc(table[off..][0..16]);
                if (desc.isIndirect()) return 0;
                out[count] = desc;
                count += 1;
                if (!desc.hasNext()) return count;
                idx = desc.next;
            }
            return 0;
        }

        var count: usize = 0;
        var idx = head;
        const limit = @min(@as(usize, self.num), out.len);
        while (count < limit) {
            const desc = self.readDesc(idx) orelse return 0;
            if (desc.isIndirect()) return 0;
            out[count] = desc;
            count += 1;
            if (!desc.hasNext()) return count;
            idx = desc.next;
        }
        return 0;
    }

    /// Write one used-ring element into guest memory and advance the shadow
    /// used index. Call `commitUsed()` after the batch to publish `used.idx`.
    pub inline fn pushUsed(self: *QueueView, head: u16, len: u32) void {
        if (head >= self.num) return;
        const off = 4 + self.slot(self.used_idx) * 8;
        std.mem.writeInt(u32, self.used_ring[off..][0..4], head, .little);
        std.mem.writeInt(u32, self.used_ring[off + 4 ..][0..4], len, .little);
        self.used_idx +%= 1;
    }

    /// Reload shadow `used_idx` / `used_idx_start` from guest memory after an
    /// out-of-band `pollCompletions()` advanced the used ring.
    pub inline fn syncUsedIdx(self: *QueueView) void {
        const used_idx = std.mem.readInt(u16, self.used_ring[2..4], .little);
        self.used_idx = used_idx;
        self.used_idx_start = used_idx;
    }

    /// Update `used_ring.avail_event` (when `EVENT_IDX` is negotiated) so the
    /// driver suppresses kicks until `avail.idx` passes `next_avail`.
    pub inline fn setAvailEvent(self: *QueueView, next_avail: u16) void {
        if (!self.event_idx) return;
        const off = 4 + @as(usize, self.num) * 8;
        storeU16Release(self.used_ring[off..][0..2], next_avail);
    }

    /// Full barrier followed by reloading `avail.idx` (virtio 1.2 section
    /// 2.7.9 re-check after writing `avail_event`).
    pub inline fn refreshAvailIdx(self: *QueueView) u16 {
        memoryBarrier();
        self.avail_idx = loadU16Acquire(self.avail_ring[2..4]);
        return self.avail_idx;
    }

    /// Publish batched `used.idx` with release ordering and determine whether
    /// an interrupt should be raised (`EVENT_IDX` `used_event` or
    /// `AVAIL_F_NO_INTERRUPT` fallback).
    pub fn commitUsed(self: *QueueView) bool {
        if (self.used_idx == self.used_idx_start) return false;
        const old_used = self.used_idx_start;
        const new_used = self.used_idx;
        storeU16Release(self.used_ring[2..4], new_used);
        self.used_idx_start = new_used;

        // Virtio 1.2 section 2.7.7.2: order our write to used.idx before
        // reading used_event / avail.flags.
        memoryBarrier();
        if (self.event_idx) {
            const off = 4 + @as(usize, self.num) * 2;
            const used_event = loadU16Acquire(self.avail_ring[off..][0..2]);
            return needEvent(used_event, new_used, old_used);
        }
        const avail_flags = loadU16Acquire(self.avail_ring[0..2]);
        return (avail_flags & AVAIL_F_NO_INTERRUPT) == 0;
    }
};

/// Read one descriptor from the descriptor table.
pub fn readDesc(qc: mmio.QueueConfig, idx: u16, get_mem: anytype) ?Desc {
    if (idx >= qc.num) return null;
    const addr = indexedGuestAddress(qc.desc_addr, 0, idx, 16, 16) orelse return null;
    const mem = get(get_mem, addr, 16) orelse return null;
    return decodeDesc(mem);
}

pub inline fn readDescMemory(qc: mmio.QueueConfig, idx: u16, memory: GuestMemory) ?Desc {
    if (idx >= qc.num) return null;
    const addr = indexedGuestAddress(qc.desc_addr, 0, idx, 16, 16) orelse return null;
    const mem = memory.get(addr, 16) orelse return null;
    return decodeDesc(mem);
}

inline fn decodeDesc(mem: []const u8) Desc {
    assert(mem.len == 16);
    return .{
        .addr = std.mem.readInt(u64, mem[0..8], .little),
        .len = std.mem.readInt(u32, mem[8..12], .little),
        .flags = std.mem.readInt(u16, mem[12..14], .little),
        .next = std.mem.readInt(u16, mem[14..16], .little),
    };
}

/// Read the avail ring index.
pub fn availIdx(qc: mmio.QueueConfig, get_mem: anytype) ?u16 {
    if (qc.num == 0) return null;
    const addr = guestAddress(qc.driver_addr, 0, 6) orelse return null;
    const mem = get(get_mem, addr, 6) orelse return null;
    return std.mem.readInt(u16, mem[2..4], .little);
}

pub inline fn availIdxMemory(qc: mmio.QueueConfig, memory: GuestMemory) ?u16 {
    if (qc.num == 0) return null;
    const addr = guestAddress(qc.driver_addr, 0, 6) orelse return null;
    const mem = memory.get(addr, 6) orelse return null;
    return std.mem.readInt(u16, mem[2..4], .little);
}

/// Read the descriptor index at an avail ring position.
pub fn availEntry(qc: mmio.QueueConfig, pos: u16, get_mem: anytype) ?u16 {
    if (qc.num == 0) return null;
    const ring_idx = pos % qc.num;
    const addr = indexedGuestAddress(qc.driver_addr, 4, ring_idx, 2, 2) orelse return null;
    const mem = get(get_mem, addr, 2) orelse return null;
    return std.mem.readInt(u16, mem[0..2], .little);
}

pub inline fn availEntryMemory(qc: mmio.QueueConfig, pos: u16, memory: GuestMemory) ?u16 {
    if (qc.num == 0) return null;
    const ring_idx: u16 = @intCast(ringIndex(pos, qc.num));
    const addr = indexedGuestAddress(qc.driver_addr, 4, ring_idx, 2, 2) orelse return null;
    const mem = memory.get(addr, 2) orelse return null;
    return std.mem.readInt(u16, mem[0..2], .little);
}

/// Append an entry to the used ring and bump its index.
pub fn pushUsed(qc: mmio.QueueConfig, desc_idx: u16, len: u32, get_mem: anytype) void {
    if (qc.num == 0 or desc_idx >= qc.num) return;
    const ring_addr = guestAddress(qc.device_addr, 0, 6) orelse return;
    const used_ring = get(get_mem, ring_addr, 6) orelse return;
    const used_idx = std.mem.readInt(u16, used_ring[2..4], .little);
    const pos = used_idx % qc.num;
    const entry_addr = indexedGuestAddress(qc.device_addr, 4, pos, 8, 8) orelse return;
    const entry = get(get_mem, entry_addr, 8) orelse return;
    writeUsedEntry(used_ring, entry, desc_idx, len, used_idx);
}

pub inline fn pushUsedMemory(qc: mmio.QueueConfig, desc_idx: u16, len: u32, memory: GuestMemory) void {
    if (qc.num == 0 or desc_idx >= qc.num) return;
    const used_bytes = 4 + @as(usize, qc.num) * 8;
    if (guestAddress(qc.device_addr, 0, used_bytes)) |base| {
        if (memory.get(base, used_bytes)) |used_ring| {
            const used_idx = std.mem.readInt(u16, used_ring[2..4], .little);
            const off = 4 + ringIndex(used_idx, qc.num) * 8;
            std.mem.writeInt(u32, used_ring[off..][0..4], desc_idx, .little);
            std.mem.writeInt(u32, used_ring[off + 4 ..][0..4], len, .little);
            std.mem.writeInt(u16, used_ring[2..4], used_idx +% 1, .little);
            return;
        }
    }
    const ring_addr = guestAddress(qc.device_addr, 0, 6) orelse return;
    const used_ring = memory.get(ring_addr, 6) orelse return;
    const used_idx = std.mem.readInt(u16, used_ring[2..4], .little);
    const pos: u16 = @intCast(ringIndex(used_idx, qc.num));
    const entry_addr = indexedGuestAddress(qc.device_addr, 4, pos, 8, 8) orelse return;
    const entry = memory.get(entry_addr, 8) orelse return;
    writeUsedEntry(used_ring, entry, desc_idx, len, used_idx);
}

fn writeUsedEntry(
    used_ring: []u8,
    entry: []u8,
    desc_idx: u16,
    len: u32,
    used_idx: u16,
) void {
    std.mem.writeInt(u32, entry[0..4], desc_idx, .little);
    std.mem.writeInt(u32, entry[4..8], len, .little);
    std.mem.writeInt(u16, @ptrCast(used_ring[2..4]), used_idx +% 1, .little);
}

/// A descriptor chain collected from guest memory.
pub const Chain = struct {
    descs: [MAX_CHAIN]Desc = undefined,
    count: usize = 0,

    pub const MAX_CHAIN: usize = 64;

    /// Collect the chain starting at head. Bounded by MAX_CHAIN.
    pub fn collect(qc: mmio.QueueConfig, head: u16, get_mem: anytype) Chain {
        var chain: Chain = .{};
        var idx = head;
        const limit = @min(@as(usize, qc.num), MAX_CHAIN);
        while (chain.count < limit) {
            const desc = readDesc(qc, idx, get_mem) orelse break;
            chain.descs[chain.count] = desc;
            chain.count += 1;
            if (!desc.hasNext()) break;
            idx = desc.next;
        }
        return chain;
    }

    pub inline fn collectMemory(qc: mmio.QueueConfig, head: u16, memory: GuestMemory) Chain {
        var chain: Chain = .{};
        var idx = head;
        const limit = @min(@as(usize, qc.num), MAX_CHAIN);
        while (chain.count < limit) {
            const desc = readDescMemory(qc, idx, memory) orelse break;
            chain.descs[chain.count] = desc;
            chain.count += 1;
            if (!desc.hasNext()) break;
            idx = desc.next;
        }
        return chain;
    }

    pub fn slice(self: *const Chain) []const Desc {
        return self.descs[0..self.count];
    }

    /// First device-readable descriptor's guest memory (the request).
    pub fn request(self: *const Chain, get_mem: anytype) ?[]u8 {
        for (self.slice()) |d| {
            if (!d.isWrite() and guestAddress(d.addr, 0, d.len) != null) {
                if (get(get_mem, d.addr, d.len)) |mem| return mem;
            }
        }
        return null;
    }

    /// First device-writable descriptor's guest memory (the response).
    pub fn response(self: *const Chain, get_mem: anytype) ?[]u8 {
        for (self.slice()) |d| {
            if (d.isWrite() and guestAddress(d.addr, 0, d.len) != null) {
                if (get(get_mem, d.addr, d.len)) |mem| return mem;
            }
        }
        return null;
    }
};

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

/// Test guest memory: a flat buffer starting at address 0x1000.
var test_mem: [8192]u8 = undefined;

fn testGetMem(addr: u64, len: usize) ?[]u8 {
    if (addr < 0x1000) return null;
    const off = std.math.cast(usize, addr - 0x1000) orelse return null;
    if (off > test_mem.len or len > test_mem.len - off) return null;
    return test_mem[off..][0..len];
}

test "ring: desc read and chain collection" {
    @memset(&test_mem, 0);

    // Descriptor table at 0x1000: desc0 -> desc1 (write)
    // desc0: addr=0x1800 len=16 flags=NEXT next=1
    std.mem.writeInt(u64, test_mem[0..8], 0x1800, .little);
    std.mem.writeInt(u32, test_mem[8..12], 16, .little);
    std.mem.writeInt(u16, test_mem[12..14], Desc.F_NEXT, .little);
    std.mem.writeInt(u16, test_mem[14..16], 1, .little);
    // desc1: addr=0x1900 len=8 flags=WRITE
    std.mem.writeInt(u64, test_mem[16..24], 0x1900, .little);
    std.mem.writeInt(u32, test_mem[24..28], 8, .little);
    std.mem.writeInt(u16, test_mem[28..30], Desc.F_WRITE, .little);

    const qc = mmio.QueueConfig{
        .num = 8,
        .ready = true,
        .desc_addr = 0x1000,
        .driver_addr = 0x1400,
        .device_addr = 0x1600,
    };

    const chain = Chain.collect(qc, 0, testGetMem);
    try testing.expectEqual(@as(usize, 2), chain.count);
    try testing.expect(!chain.descs[0].isWrite());
    try testing.expect(chain.descs[1].isWrite());

    const req = chain.request(testGetMem).?;
    try testing.expectEqual(@as(usize, 16), req.len);
    const resp = chain.response(testGetMem).?;
    try testing.expectEqual(@as(usize, 8), resp.len);
}

test "ring: used ring push" {
    @memset(&test_mem, 0);
    const qc = mmio.QueueConfig{
        .num = 8,
        .ready = true,
        .desc_addr = 0x1000,
        .driver_addr = 0x1400,
        .device_addr = 0x1600,
    };

    pushUsed(qc, 3, 24, testGetMem);
    // used idx at 0x1600+2
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, test_mem[0x602..0x604], .little));
    // entry 0: id at 0x1604, len at 0x1608
    try testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, test_mem[0x604..0x608], .little));
    try testing.expectEqual(@as(u32, 24), std.mem.readInt(u32, test_mem[0x608..0x60c], .little));
}

test "ring: needEvent handles wraparound per virtio 1.2 section 2.7.7.2" {
    try testing.expect(needEvent(0, 1, 0));
    try testing.expect(!needEvent(1, 1, 0));
    try testing.expect(needEvent(1, 2, 1));
    try testing.expect(needEvent(1, 3, 0));
    try testing.expect(!needEvent(3, 3, 0));
    // u16 wraparound: old=65534, new=2 crosses 65534, 65535, 0, 1.
    try testing.expect(needEvent(65534, 2, 65534));
    try testing.expect(needEvent(65535, 2, 65534));
    try testing.expect(needEvent(0, 2, 65534));
    try testing.expect(needEvent(1, 2, 65534));
    try testing.expect(!needEvent(2, 2, 65534));
    try testing.expect(!needEvent(65533, 2, 65534));
}

test "ring: QueueView batches used updates and honors AVAIL_F_NO_INTERRUPT and EVENT_IDX" {
    @memset(&test_mem, 0);
    const qc = mmio.QueueConfig{
        .num = 8,
        .ready = true,
        .desc_addr = 0x1000,
        .driver_addr = 0x1400,
        .device_addr = 0x1600,
    };
    const memory = GuestMemory.bindGlobal(testGetMem);

    // Non-EVENT_IDX: AVAIL_F_NO_INTERRUPT suppresses notification.
    std.mem.writeInt(u16, test_mem[0x400..0x402], AVAIL_F_NO_INTERRUPT, .little);
    std.mem.writeInt(u16, test_mem[0x402..0x404], 2, .little);
    std.mem.writeInt(u16, test_mem[0x404..0x406], 0, .little);
    std.mem.writeInt(u16, test_mem[0x406..0x408], 1, .little);

    var view = QueueView.init(qc, 0, memory).?;
    try testing.expectEqual(@as(u16, 2), view.validPending(0).?);
    view.pushUsed(view.availHead(0).?, 10);
    view.pushUsed(view.availHead(1).?, 20);
    // used.idx not yet published until commitUsed().
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, test_mem[0x602..0x604], .little));
    try testing.expect(!view.commitUsed());
    try testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, test_mem[0x602..0x604], .little));

    // Clear AVAIL_F_NO_INTERRUPT: next commit notifies.
    std.mem.writeInt(u16, test_mem[0x400..0x402], 0, .little);
    view.pushUsed(2, 30);
    try testing.expect(view.commitUsed());
    try testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, test_mem[0x602..0x604], .little));

    // EVENT_IDX: used_event at avail_ring + 4 + 8*2 = 0x414; avail_event at used_ring + 4 + 8*8 = 0x644.
    std.mem.writeInt(u16, test_mem[0x414..0x416], 4, .little);
    var ev = QueueView.init(qc, Features.EVENT_IDX, memory).?;
    ev.setAvailEvent(5);
    try testing.expectEqual(@as(u16, 5), std.mem.readInt(u16, test_mem[0x644..0x646], .little));
    // Advancing used_idx 3 -> 4 does not cross used_event=4.
    ev.pushUsed(3, 40);
    try testing.expect(!ev.commitUsed());
    // Advancing used_idx 4 -> 5 crosses used_event=4.
    ev.pushUsed(4, 50);
    try testing.expect(ev.commitUsed());
}

test "ring: QueueView collects bounded indirect descriptor tables and rejects malformed ones" {
    @memset(&test_mem, 0);
    const qc = mmio.QueueConfig{
        .num = 8,
        .ready = true,
        .desc_addr = 0x1000,
        .driver_addr = 0x1400,
        .device_addr = 0x1600,
    };
    const memory = GuestMemory.bindGlobal(testGetMem);

    // Indirect table at 0x1800 with 3 chained descriptors.
    for (0..3) |i| {
        const off = 0x800 + i * 16;
        std.mem.writeInt(u64, test_mem[off..][0..8], 0x2000 + i * 64, .little);
        std.mem.writeInt(u32, test_mem[off + 8 ..][0..4], 64, .little);
        const flags: u16 = (if (i < 2) Desc.F_NEXT else 0) | (if (i == 2) Desc.F_WRITE else 0);
        std.mem.writeInt(u16, test_mem[off + 12 ..][0..2], flags, .little);
        std.mem.writeInt(u16, test_mem[off + 14 ..][0..2], @intCast(i + 1), .little);
    }
    // Primary desc 0 points to indirect table.
    std.mem.writeInt(u64, test_mem[0..8], 0x1800, .little);
    std.mem.writeInt(u32, test_mem[8..12], 3 * 16, .little);
    std.mem.writeInt(u16, test_mem[12..14], Desc.F_INDIRECT, .little);

    const view = QueueView.init(qc, Features.INDIRECT_DESC, memory).?;
    var descs: [8]Desc = undefined;
    const count = view.collectChain(0, &descs);
    try testing.expectEqual(@as(usize, 3), count);
    try testing.expectEqual(@as(u64, 0x2000), descs[0].addr);
    try testing.expectEqual(@as(u64, 0x2040), descs[1].addr);
    try testing.expect(descs[2].isWrite());

    // Reject nested indirect table.
    std.mem.writeInt(u16, test_mem[0x800 + 16 + 12 ..][0..2], Desc.F_INDIRECT, .little);
    try testing.expectEqual(@as(usize, 0), view.collectChain(0, &descs));

    // Reject indirect table larger than queue size (9 > 8).
    std.mem.writeInt(u32, test_mem[8..12], 9 * 16, .little);
    try testing.expectEqual(@as(usize, 0), view.collectChain(0, &descs));

    // Reject indirect descriptor with F_NEXT set.
    std.mem.writeInt(u32, test_mem[8..12], 3 * 16, .little);
    std.mem.writeInt(u16, test_mem[12..14], Desc.F_INDIRECT | Desc.F_NEXT, .little);
    try testing.expectEqual(@as(usize, 0), view.collectChain(0, &descs));
}

test "ring: QueueView.collectChain rejects oversized, cyclic, OOB, and mid-indirect chains" {
    @memset(&test_mem, 0);
    const qc = mmio.QueueConfig{
        .num = 8,
        .ready = true,
        .desc_addr = 0x1000,
        .driver_addr = 0x1400,
        .device_addr = 0x1600,
    };
    const memory = GuestMemory.bindGlobal(testGetMem);
    const view = QueueView.init(qc, Features.INDIRECT_DESC, memory).?;

    const putDesc = struct {
        fn write(base_off: usize, idx: usize, addr: u64, len: u32, flags: u16, next: u16) void {
            const off = base_off + idx * 16;
            std.mem.writeInt(u64, test_mem[off..][0..8], addr, .little);
            std.mem.writeInt(u32, test_mem[off + 8 ..][0..4], len, .little);
            std.mem.writeInt(u16, test_mem[off + 12 ..][0..2], flags, .little);
            std.mem.writeInt(u16, test_mem[off + 14 ..][0..2], next, .little);
        }
    }.write;

    // Exact-fit 3-descriptor chain into [3]Desc succeeds.
    putDesc(0, 0, 0x1800, 16, Desc.F_NEXT, 1);
    putDesc(0, 1, 0x1810, 16, Desc.F_NEXT, 2);
    putDesc(0, 2, 0x1820, 16, Desc.F_WRITE, 0);
    var small: [3]Desc = undefined;
    try testing.expectEqual(@as(usize, 3), view.collectChain(0, &small));

    // Oversized 4-descriptor chain into [3]Desc must return 0 (never truncate).
    putDesc(0, 2, 0x1820, 16, Desc.F_NEXT, 3);
    putDesc(0, 3, 0x1830, 16, Desc.F_WRITE, 0);
    try testing.expectEqual(@as(usize, 0), view.collectChain(0, &small));

    // Direct self-loop and 2-descriptor cycle must return 0.
    var full: [8]Desc = undefined;
    putDesc(0, 0, 0x1800, 16, Desc.F_NEXT, 0);
    try testing.expectEqual(@as(usize, 0), view.collectChain(0, &full));
    putDesc(0, 0, 0x1800, 16, Desc.F_NEXT, 1);
    putDesc(0, 1, 0x1810, 16, Desc.F_NEXT, 0);
    try testing.expectEqual(@as(usize, 0), view.collectChain(0, &full));

    // Direct OOB next index must return 0.
    putDesc(0, 0, 0x1800, 16, Desc.F_NEXT, 99);
    try testing.expectEqual(@as(usize, 0), view.collectChain(0, &full));

    // Direct mid-chain F_INDIRECT must return 0.
    putDesc(0, 0, 0x1800, 16, Desc.F_NEXT, 1);
    putDesc(0, 1, 0x1810, 16, Desc.F_INDIRECT, 0);
    try testing.expectEqual(@as(usize, 0), view.collectChain(0, &full));

    // Indirect table: oversized, cyclic, and OOB next must all return 0.
    putDesc(0, 0, 0x1800, 4 * 16, Desc.F_INDIRECT, 0);
    putDesc(0x800, 0, 0x1900, 16, Desc.F_NEXT, 1);
    putDesc(0x800, 1, 0x1910, 16, Desc.F_NEXT, 2);
    putDesc(0x800, 2, 0x1920, 16, Desc.F_NEXT, 3);
    putDesc(0x800, 3, 0x1930, 16, Desc.F_WRITE, 0);
    try testing.expectEqual(@as(usize, 4), view.collectChain(0, &full));
    try testing.expectEqual(@as(usize, 0), view.collectChain(0, &small));

    putDesc(0x800, 1, 0x1910, 16, Desc.F_NEXT, 0);
    try testing.expectEqual(@as(usize, 0), view.collectChain(0, &full));

    putDesc(0x800, 1, 0x1910, 16, Desc.F_NEXT, 99);
    try testing.expectEqual(@as(usize, 0), view.collectChain(0, &full));
}
