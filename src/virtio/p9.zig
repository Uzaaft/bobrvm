//! Virtio 9P Transport Device.
//!
//! Exposes one shared host directory via 9P2000.L (virtio device id 9,
//! per virtio 1.2 section 5.9). One request queue: each descriptor chain
//! carries a readable T-message followed by writable space for the
//! R-message; both sides may scatter across descriptors, so requests are
//! gathered into (and responses scattered from) msize-sized bounce
//! buffers. Protocol logic lives in src/fs/p9.zig.
//!
//! Guest mount: mount -t 9p -o trans=virtio,version=9p2000.L <tag> /mnt

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const GuestMemory = @import("../guest_memory.zig").GuestMemory;
const mmio = @import("mmio.zig");
const ring = @import("ring.zig");
const p9 = @import("../fs/p9.zig");

const log = std.log.scoped(.virtio_p9);

/// VIRTIO_9P_MOUNT_TAG: the config space carries the mount tag.
const FEATURE_MOUNT_TAG: u64 = 1 << 0;

/// Bounce buffer size for non-RW control messages (Twalk, Treaddir, etc.).
/// Tread and Twrite bypass bounce buffers via zero-copy preadv/pwritev directly
/// against guest memory descriptors up to `p9.MSIZE_MAX`.
const CONTROL_BUF_SIZE: usize = 64 * 1024;
/// Maximum descriptors per 9P chain (allows 1 MiB scattered 4 KiB pages + hdr).
const MAX_CHAIN: usize = 260;

pub const P9 = struct {
    alloc: Allocator,
    transport: *mmio.Transport,
    server: p9.P9Server,
    /// Mount tag the guest uses to identify the export.
    tag: []u8,
    last_avail: u16 = 0,

    /// Control bounce buffers (Tread/Twrite use zero-copy vectored I/O).
    req_buf: []u8,
    resp_buf: []u8,

    /// Guest memory accessor.
    guest_memory: ?GuestMemory = null,

    const AllocationLayout = struct {
        transport_offset: usize,
        queue_offset: usize,
        tag_offset: usize,
        root_offset: usize,
        req_buf_offset: usize,
        resp_buf_offset: usize,
        size: usize,
    };

    fn allocationLayout(tag_len: usize, root_len: usize) Allocator.Error!AllocationLayout {
        comptime assert(@alignOf(P9) >= @max(@alignOf(mmio.Transport), @alignOf(mmio.QueueConfig)));
        const transport_offset = std.mem.alignForward(
            usize,
            @sizeOf(P9),
            @alignOf(mmio.Transport),
        );
        const queue_offset = std.mem.alignForward(
            usize,
            transport_offset + @sizeOf(mmio.Transport),
            @alignOf(mmio.QueueConfig),
        );
        const tag_offset = std.math.add(usize, queue_offset, @sizeOf(mmio.QueueConfig)) catch
            return error.OutOfMemory;
        const root_offset = std.math.add(usize, tag_offset, tag_len) catch
            return error.OutOfMemory;
        const req_buf_offset = std.math.add(usize, root_offset, root_len) catch
            return error.OutOfMemory;
        const resp_buf_offset = std.math.add(usize, req_buf_offset, CONTROL_BUF_SIZE) catch
            return error.OutOfMemory;
        const size = std.math.add(usize, resp_buf_offset, CONTROL_BUF_SIZE) catch
            return error.OutOfMemory;
        assert(tag_offset <= root_offset);
        assert(root_offset <= req_buf_offset);
        assert(resp_buf_offset <= size);
        return .{
            .transport_offset = transport_offset,
            .queue_offset = queue_offset,
            .tag_offset = tag_offset,
            .root_offset = root_offset,
            .req_buf_offset = req_buf_offset,
            .resp_buf_offset = resp_buf_offset,
            .size = size,
        };
    }

    pub fn init(alloc: Allocator, tag: []const u8, root_path: []const u8, read_only: bool) !*P9 {
        // VIRTIO_F_VERSION_1 (bit 32) is required for modern virtio-mmio
        const virtio_version_1: u64 = 1 << 32;
        const layout = try allocationLayout(tag.len, root_path.len);
        const allocation = try alloc.alignedAlloc(u8, .of(P9), layout.size);
        errdefer alloc.free(allocation);
        const dev: *P9 = @ptrCast(allocation.ptr);
        const transport: *mmio.Transport = @ptrCast(@alignCast(
            allocation.ptr + layout.transport_offset,
        ));
        const queue: *mmio.QueueConfig = @ptrCast(@alignCast(
            allocation.ptr + layout.queue_offset,
        ));
        transport.initEmbedded(
            9,
            virtio_version_1 | FEATURE_MOUNT_TAG | ring.Features.RING_COMMON,
            queue[0..1],
        );
        const owned_tag = allocation[layout.tag_offset..layout.root_offset];
        const owned_root = allocation[layout.root_offset..layout.req_buf_offset];
        const req_buf = allocation[layout.req_buf_offset..layout.resp_buf_offset];
        const resp_buf = allocation[layout.resp_buf_offset..];
        @memcpy(owned_tag, tag);
        @memcpy(owned_root, root_path);
        dev.* = .{
            .alloc = alloc,
            .transport = transport,
            .server = p9.P9Server.initEmbedded(alloc, owned_root),
            .tag = owned_tag,
            .req_buf = req_buf,
            .resp_buf = resp_buf,
        };
        dev.server.read_only = read_only;
        transport.setNotifyCallback(mmio.bindNotify(P9, dev, handleNotify));

        assert(dev.transport.device_id == 9);
        return dev;
    }

    pub fn deinit(self: *P9) void {
        const root_len = self.server.root.len;
        self.server.deinitEmbedded();
        const layout = allocationLayout(self.tag.len, root_len) catch unreachable;
        self.transport.queues = &.{};
        self.tag = &.{};
        self.req_buf = &.{};
        self.resp_buf = &.{};
        const allocation_ptr: [*]align(@alignOf(P9)) u8 = @ptrCast(self);
        self.alloc.free(allocation_ptr[0..layout.size]);
    }

    /// Set guest memory accessor.
    pub fn setGuestMemory(self: *P9, accessor: anytype) void {
        self.guest_memory = switch (@typeInfo(@TypeOf(accessor))) {
            .@"fn", .pointer => GuestMemory.bindGlobal(accessor),
            .@"struct" => accessor,
            else => @compileError("unsupported guest-memory accessor"),
        };
    }

    pub fn setIrqCallback(self: *P9, irq: mmio.Irq) void {
        self.transport.setIrqCallback(irq);
    }

    /// Handle MMIO read.
    pub fn read(self: *P9, offset: u12) u32 {
        if (offset >= @intFromEnum(mmio.Reg.config)) {
            return self.readConfig(offset - @intFromEnum(mmio.Reg.config));
        }
        return self.transport.read(offset);
    }

    /// Handle MMIO write.
    pub fn write(self: *P9, offset: u12, value: u32) void {
        if (offset >= @intFromEnum(mmio.Reg.config)) return;
        self.transport.write(offset, value);
    }

    /// Config space: tag_len (u16) followed by the tag bytes.
    fn readConfig(self: *P9, offset: u12) u32 {
        var out: [4]u8 = .{ 0, 0, 0, 0 };
        for (&out, 0..) |*byte, i| {
            const pos = offset + i;
            if (pos < 2) {
                const len: u16 = @intCast(self.tag.len);
                byte.* = if (pos == 0) @truncate(len) else @truncate(len >> 8);
            } else if (pos - 2 < self.tag.len) {
                byte.* = self.tag[pos - 2];
            }
        }
        return std.mem.readInt(u32, &out, .little);
    }

    fn handleNotify(self: *P9, queue_idx: u32) void {
        if (queue_idx == 0) self.processQueue();
    }

    fn processQueue(self: *P9) void {
        const qc = self.transport.queues[0];
        const memory = self.guest_memory orelse return;
        var view = ring.QueueView.init(qc, self.transport.negotiatedFeatures(), memory) orelse return;

        var descs: [MAX_CHAIN]ring.Desc = undefined;
        var last_avail = self.last_avail;
        var processed: u32 = 0;

        outer: while (true) {
            while (last_avail != view.avail_idx and processed < qc.num) : (processed += 1) {
                const head = view.availHead(last_avail) orelse break :outer;
                const count = view.collectChain(head, &descs);
                const written = self.processChain(descs[0..count], memory);
                view.pushUsed(head, written);
                last_avail +%= 1;
            }
            if (!view.event_idx) break;
            view.setAvailEvent(last_avail);
            if (processed >= qc.num) break;
            if (view.refreshAvailIdx() == last_avail) break;
        }

        self.last_avail = last_avail;
        if (view.commitUsed()) {
            self.transport.signalUsedBuffer();
        }
    }

    fn processChain(self: *P9, descs: []const ring.Desc, memory: GuestMemory) u32 {
        // Peek the first 23 bytes of readable descriptors to identify Tread/Twrite
        // without copying potentially megabyte payloads into req_buf.
        var hdr: [23]u8 = undefined;
        var hdr_len: usize = 0;
        for (descs) |desc| {
            if (desc.isWrite()) continue;
            const data = memory.get(desc.addr, desc.len) orelse return 0;
            const take = @min(data.len, hdr.len - hdr_len);
            @memcpy(hdr[hdr_len..][0..take], data[0..take]);
            hdr_len += take;
            if (hdr_len == hdr.len) break;
        }

        if (hdr_len >= 7) {
            const msg_type = hdr[4];
            if (msg_type == p9.Tread and hdr_len == 23) {
                return self.processZeroCopyRead(hdr[0..23], descs, memory);
            }
            if (msg_type == p9.Twrite and hdr_len == 23) {
                return self.processZeroCopyWrite(hdr[0..23], descs, memory);
            }
        }

        // Control / metadata message: gather into req_buf and scatter resp_buf.
        var req_len: usize = 0;
        for (descs) |desc| {
            if (desc.isWrite()) continue;
            const data = memory.get(desc.addr, desc.len) orelse continue;
            const n = @min(data.len, self.req_buf.len - req_len);
            @memcpy(self.req_buf[req_len..][0..n], data[0..n]);
            req_len += n;
        }

        if (req_len < 7) return 0;
        const resp_len = self.server.handle(self.req_buf[0..req_len], self.resp_buf);
        return scatterBytes(descs, self.resp_buf[0..resp_len], memory);
    }

    fn processZeroCopyRead(
        self: *P9,
        req_hdr: []const u8,
        descs: []const ring.Desc,
        memory: GuestMemory,
    ) u32 {
        // Collect coalesced iovecs starting at byte offset 11 of the writable
        // chain (leaving room for the 11-byte Rread header).
        var iovs: [MAX_CHAIN]std.posix.iovec = undefined;
        var iov_count: usize = 0;
        var skip: usize = 11;

        for (descs) |desc| {
            if (!desc.isWrite()) continue;
            const data = memory.get(desc.addr, desc.len) orelse break;
            if (skip >= data.len) {
                skip -= data.len;
                continue;
            }
            const slice = data[skip..];
            skip = 0;
            if (slice.len == 0) continue;
            if (iov_count > 0) {
                const prev = &iovs[iov_count - 1];
                if (@intFromPtr(prev.base) + prev.len == @intFromPtr(slice.ptr)) {
                    prev.len += slice.len;
                    continue;
                }
            }
            if (iov_count >= iovs.len) break;
            iovs[iov_count] = .{ .base = slice.ptr, .len = slice.len };
            iov_count += 1;
        }

        var resp_hdr: [11]u8 = undefined;
        const total = self.server.handleReadVectored(req_hdr, &resp_hdr, iovs[0..iov_count]);
        const hdr_written = scatterBytes(descs, &resp_hdr, memory);
        if (hdr_written < resp_hdr.len) return hdr_written;
        return @intCast(total);
    }

    fn processZeroCopyWrite(
        self: *P9,
        req_hdr: []const u8,
        descs: []const ring.Desc,
        memory: GuestMemory,
    ) u32 {
        const requested = std.mem.readInt(u32, req_hdr[19..23], .little);
        var iovs: [MAX_CHAIN]std.posix.iovec_const = undefined;
        var iov_count: usize = 0;
        var skip: usize = 23;
        var payload_bytes: usize = 0;

        for (descs) |desc| {
            if (desc.isWrite()) continue;
            const data = memory.get(desc.addr, desc.len) orelse break;
            if (skip >= data.len) {
                skip -= data.len;
                continue;
            }
            var slice: []const u8 = data[skip..];
            skip = 0;
            if (payload_bytes >= requested) break;
            const take = @min(slice.len, requested - payload_bytes);
            slice = slice[0..take];
            if (slice.len == 0) continue;
            payload_bytes += slice.len;
            if (iov_count > 0) {
                const prev = &iovs[iov_count - 1];
                if (@intFromPtr(prev.base) + prev.len == @intFromPtr(slice.ptr)) {
                    prev.len += slice.len;
                    continue;
                }
            }
            if (iov_count >= iovs.len) break;
            iovs[iov_count] = .{ .base = slice.ptr, .len = slice.len };
            iov_count += 1;
        }

        var resp_hdr: [11]u8 = undefined;
        const resp_len = self.server.handleWriteVectored(
            req_hdr,
            iovs[0..iov_count],
            payload_bytes,
            &resp_hdr,
        );
        return scatterBytes(descs, resp_hdr[0..resp_len], memory);
    }

    fn scatterBytes(descs: []const ring.Desc, src: []const u8, memory: GuestMemory) u32 {
        var off: usize = 0;
        for (descs) |desc| {
            if (!desc.isWrite()) continue;
            if (off >= src.len) break;
            const data = memory.get(desc.addr, desc.len) orelse break;
            const n = @min(data.len, src.len - off);
            @memcpy(data[0..n], src[off..][0..n]);
            off += n;
        }
        return @intCast(off);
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

test "P9 startup allocation profile" {
    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    const tag = "host";
    const root = ".";
    const dev = try P9.init(counted.allocator(), tag, root, false);
    defer dev.deinit();

    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(
        @sizeOf(P9) + tag.len + 2 * CONTROL_BUF_SIZE + root.len +
            @sizeOf(mmio.Transport) + @sizeOf(mmio.QueueConfig),
        counted.allocated_bytes,
    );
}

test "P9 device: identity, mount tag config, and a version exchange" {
    const io = @import("../global.zig").io();
    const root = ".zig-cache/p9-dev-test";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDir(io, root, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const dev = try P9.init(testing.allocator, "host", root, false);
    defer dev.deinit();

    try testing.expectEqual(@as(u32, 9), dev.read(@intFromEnum(mmio.Reg.device_id)));
    try testing.expect(dev.transport.device_features & FEATURE_MOUNT_TAG != 0);
    // Config: tag_len=4 then "host".
    const w0 = dev.read(@intFromEnum(mmio.Reg.config));
    try testing.expectEqual(@as(u32, 4), w0 & 0xFFFF); // tag_len
    try testing.expectEqual(@as(u8, 'h'), @as(u8, @truncate(w0 >> 16)));
    try testing.expectEqual(@as(u8, 'o'), @as(u8, @truncate(w0 >> 24)));
    const w1 = dev.read(@intFromEnum(mmio.Reg.config) + 4);
    try testing.expectEqual(@as(u8, 's'), @as(u8, @truncate(w1)));
    try testing.expectEqual(@as(u8, 't'), @as(u8, @truncate(w1 >> 8)));

    // Drive a TVERSION through the queue with synthetic guest memory.
    const Ctx = struct {
        var mem: [8192]u8 = undefined;
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr + len > mem.len) return null;
            return mem[@intCast(addr)..][0..len];
        }
    };
    @memset(&Ctx.mem, 0);
    dev.setGuestMemory(Ctx.get);

    // T-message at 0x800: TVERSION msize=8192 "9P2000.L"
    const tv = Ctx.mem[0x800..];
    std.mem.writeInt(u32, tv[0..4], 7 + 4 + 2 + 8, .little);
    tv[4] = p9.Tversion;
    std.mem.writeInt(u16, tv[5..7], 0xFFFF, .little);
    std.mem.writeInt(u32, tv[7..11], 8192, .little);
    std.mem.writeInt(u16, tv[11..13], 8, .little);
    @memcpy(tv[13..21], "9P2000.L");

    // Descriptors: 0 = readable T at 0x800 (21 bytes), 1 = writable R at 0xA00.
    const d0 = Ctx.mem[0x100..][0..16];
    std.mem.writeInt(u64, d0[0..8], 0x800, .little);
    std.mem.writeInt(u32, d0[8..12], 21, .little);
    std.mem.writeInt(u16, d0[12..14], ring.Desc.F_NEXT, .little);
    std.mem.writeInt(u16, d0[14..16], 1, .little);
    const d1 = Ctx.mem[0x110..][0..16];
    std.mem.writeInt(u64, d1[0..8], 0xA00, .little);
    std.mem.writeInt(u32, d1[8..12], 256, .little);
    std.mem.writeInt(u16, d1[12..14], ring.Desc.F_WRITE, .little);

    // Avail ring at 0x200: idx=1, ring[0]=0. Used at 0x300.
    std.mem.writeInt(u16, Ctx.mem[0x200..][2..4], 1, .little);
    std.mem.writeInt(u16, Ctx.mem[0x200..][4..6], 0, .little);
    dev.transport.queues[0] = .{
        .num = 8,
        .ready = true,
        .desc_addr = 0x100,
        .driver_addr = 0x200,
        .device_addr = 0x300,
    };
    dev.write(@intFromEnum(mmio.Reg.status), 0x0C);

    dev.write(@intFromEnum(mmio.Reg.queue_notify), 0);

    // RVERSION landed in the writable buffer.
    const resp = Ctx.mem[0xA00..];
    try testing.expectEqual(p9.Tversion + 1, resp[4]);
    try testing.expectEqualStrings("9P2000.L", resp[13..21]);
    try testing.expect(dev.transport.interrupt_status.used_buffer);
}

test "P9 device: zero-copy Tread and Twrite bypass bounce buffers across scattered descriptors" {
    const io = @import("../global.zig").io();
    const root = ".zig-cache/p9-dev-zerocopy-test";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDir(io, root, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const dev = try P9.init(testing.allocator, "host", root, false);
    defer dev.deinit();

    // Open a file fid directly via server.handle (Tattach + Tlcreate).
    var ctrl_resp: [256]u8 = undefined;
    {
        var attach: [32]u8 = undefined;
        std.mem.writeInt(u32, attach[0..4], 23, .little);
        attach[4] = p9.Tattach;
        std.mem.writeInt(u16, attach[5..7], 1, .little);
        std.mem.writeInt(u32, attach[7..11], 1, .little);
        std.mem.writeInt(u32, attach[11..15], 0xFFFF_FFFF, .little);
        std.mem.writeInt(u16, attach[15..17], 0, .little);
        std.mem.writeInt(u16, attach[17..19], 0, .little);
        std.mem.writeInt(u32, attach[19..23], 0, .little);
        _ = dev.server.handle(attach[0..23], &ctrl_resp);

        var create: [64]u8 = undefined;
        const name = "zc.bin";
        const total = 7 + 4 + 2 + name.len + 12;
        std.mem.writeInt(u32, create[0..4], @intCast(total), .little);
        create[4] = p9.Tlcreate;
        std.mem.writeInt(u16, create[5..7], 2, .little);
        std.mem.writeInt(u32, create[7..11], 1, .little);
        std.mem.writeInt(u16, create[11..13], name.len, .little);
        @memcpy(create[13..][0..name.len], name);
        const tail = 13 + name.len;
        std.mem.writeInt(u32, create[tail..][0..4], 0o102, .little); // O_RDWR | O_CREAT
        std.mem.writeInt(u32, create[tail + 4 ..][0..4], 0o644, .little);
        std.mem.writeInt(u32, create[tail + 8 ..][0..4], 0, .little);
        _ = dev.server.handle(create[0..total], &ctrl_resp);
    }

    const Ctx = struct {
        var mem: [256 * 1024]u8 = undefined;
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr + len > mem.len) return null;
            return mem[@intCast(addr)..][0..len];
        }
        fn putDesc(idx: usize, addr: u64, len: u32, flags: u16, next: u16) void {
            const d = mem[0x100 + idx * 16 ..][0..16];
            std.mem.writeInt(u64, d[0..8], addr, .little);
            std.mem.writeInt(u32, d[8..12], len, .little);
            std.mem.writeInt(u16, d[12..14], flags, .little);
            std.mem.writeInt(u16, d[14..16], next, .little);
        }
    };
    @memset(&Ctx.mem, 0);
    dev.setGuestMemory(Ctx.get);
    dev.transport.queues[0] = .{
        .num = 16,
        .ready = true,
        .desc_addr = 0x100,
        .driver_addr = 0x300,
        .device_addr = 0x400,
    };
    dev.write(@intFromEnum(mmio.Reg.status), 0x0C);

    // Twrite 80 KiB (> CONTROL_BUF_SIZE = 64 KiB!) across two scattered guest buffers.
    const write_len: u32 = 80 * 1024;
    const hdr_addr: u64 = 0x1000;
    const wbuf1: u64 = 0x2000; // 40 KiB
    const wbuf2: u64 = 0x10000; // 40 KiB
    const wresp: u64 = 0x1E000;
    @memset(Ctx.mem[@intCast(wbuf1)..][0 .. 40 * 1024], 0x3C);
    @memset(Ctx.mem[@intCast(wbuf2)..][0 .. 40 * 1024], 0xC3);

    const th = Ctx.mem[@intCast(hdr_addr)..];
    std.mem.writeInt(u32, th[0..4], 23 + write_len, .little);
    th[4] = p9.Twrite;
    std.mem.writeInt(u16, th[5..7], 7, .little);
    std.mem.writeInt(u32, th[7..11], 1, .little);
    std.mem.writeInt(u64, th[11..19], 0, .little);
    std.mem.writeInt(u32, th[19..23], write_len, .little);

    Ctx.putDesc(0, hdr_addr, 23, ring.Desc.F_NEXT, 1);
    Ctx.putDesc(1, wbuf1, 40 * 1024, ring.Desc.F_NEXT, 2);
    Ctx.putDesc(2, wbuf2, 40 * 1024, ring.Desc.F_NEXT, 3);
    Ctx.putDesc(3, wresp, 64, ring.Desc.F_WRITE, 0);

    std.mem.writeInt(u16, Ctx.mem[0x304..0x306], 0, .little);
    std.mem.writeInt(u16, Ctx.mem[0x302..0x304], 1, .little);
    dev.write(@intFromEnum(mmio.Reg.queue_notify), 0);

    try testing.expectEqual(@as(u8, p9.Twrite + 1), Ctx.mem[@intCast(wresp + 4)]);
    try testing.expectEqual(write_len, std.mem.readInt(u32, Ctx.mem[@intCast(wresp + 7)..][0..4], .little));

    // Tread 80 KiB back into two scattered writable descriptors (header + data split).
    const rhdr_addr: u64 = 0x1100;
    const rresp_hdr: u64 = 0x1E100;
    const rbuf1: u64 = 0x20000;
    const rbuf2: u64 = 0x2C000;
    const rh = Ctx.mem[@intCast(rhdr_addr)..];
    std.mem.writeInt(u32, rh[0..4], 23, .little);
    rh[4] = p9.Tread;
    std.mem.writeInt(u16, rh[5..7], 8, .little);
    std.mem.writeInt(u32, rh[7..11], 1, .little);
    std.mem.writeInt(u64, rh[11..19], 0, .little);
    std.mem.writeInt(u32, rh[19..23], write_len, .little);

    Ctx.putDesc(4, rhdr_addr, 23, ring.Desc.F_NEXT, 5);
    Ctx.putDesc(5, rresp_hdr, 11, ring.Desc.F_NEXT | ring.Desc.F_WRITE, 6);
    Ctx.putDesc(6, rbuf1, 40 * 1024, ring.Desc.F_NEXT | ring.Desc.F_WRITE, 7);
    Ctx.putDesc(7, rbuf2, 40 * 1024, ring.Desc.F_WRITE, 0);

    std.mem.writeInt(u16, Ctx.mem[0x306..0x308], 4, .little);
    std.mem.writeInt(u16, Ctx.mem[0x302..0x304], 2, .little);
    dev.write(@intFromEnum(mmio.Reg.queue_notify), 0);

    try testing.expectEqual(@as(u8, p9.Tread + 1), Ctx.mem[@intCast(rresp_hdr + 4)]);
    try testing.expectEqual(write_len, std.mem.readInt(u32, Ctx.mem[@intCast(rresp_hdr + 7)..][0..4], .little));
    try testing.expect(std.mem.allEqual(u8, Ctx.mem[@intCast(rbuf1)..][0 .. 40 * 1024], 0x3C));
    try testing.expect(std.mem.allEqual(u8, Ctx.mem[@intCast(rbuf2)..][0 .. 40 * 1024], 0xC3));
}
