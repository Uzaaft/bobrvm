//! Virtio Filesystem Device (virtio-fs, VirtIO 1.2 section 5.11).
//!
//! Exposes a host directory over FUSE 7.x (`device_id = 26`).
//! Guest mount: `mount -t virtiofs <tag> /mnt`
//!
//! Queues:
//!   0: hiprio (FUSE_FORGET / FUSE_BATCH_FORGET / FUSE_INTERRUPT)
//!   1: requestq (general FUSE requests)
//!
//! `FUSE_READ` and `FUSE_WRITE` bypass control bounce buffers using zero-copy
//! `preadv` / `pwritev` directly against scattered guest memory descriptors.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const GuestMemory = @import("../guest_memory.zig").GuestMemory;
const mmio = @import("mmio.zig");
const ring = @import("ring.zig");
const vfs = @import("../fs/virtio_fs.zig");

const log = std.log.scoped(.virtio_fs);

/// VirtIO 1.2 §5.11.4 virtio_fs_config (40 bytes).
pub const Config = extern struct {
    tag: [36]u8,
    num_request_queues: u32,
};

const CONTROL_BUF_SIZE: usize = 64 * 1024;
pub const QUEUE_SIZE: u16 = 512;
const MAX_CHAIN: usize = QUEUE_SIZE;
const NUM_REQUEST_QUEUES: u32 = 1;
const TOTAL_QUEUES: usize = 1 + NUM_REQUEST_QUEUES; // hiprio (0) + requestq (1)

pub const Fs = struct {
    alloc: Allocator,
    transport: mmio.Transport,
    transport_queues: [TOTAL_QUEUES]mmio.QueueConfig,
    server: vfs.VirtioFsServer,
    config: Config,
    last_avail: [TOTAL_QUEUES]u16 = @splat(0),
    req_buf: []u8,
    resp_buf: []u8,
    guest_memory: ?GuestMemory = null,

    pub fn init(alloc: Allocator, tag: []const u8, root_path: []const u8, read_only: bool) Allocator.Error!*Fs {
        assert(tag.len > 0 and tag.len <= 36);
        const dev = try alloc.create(Fs);
        errdefer alloc.destroy(dev);

        const req_buf = try alloc.alloc(u8, CONTROL_BUF_SIZE);
        errdefer alloc.free(req_buf);
        const resp_buf = try alloc.alloc(u8, CONTROL_BUF_SIZE);
        errdefer alloc.free(resp_buf);
        const owned_root = try alloc.dupe(u8, root_path);
        errdefer alloc.free(owned_root);

        var cfg = Config{
            .tag = @splat(0),
            .num_request_queues = NUM_REQUEST_QUEUES,
        };
        @memcpy(cfg.tag[0..tag.len], tag);

        const virtio_version_1: u64 = 1 << 32;
        dev.* = .{
            .alloc = alloc,
            .transport = undefined,
            .transport_queues = undefined,
            .server = vfs.VirtioFsServer.initEmbedded(alloc, owned_root),
            .config = cfg,
            .req_buf = req_buf,
            .resp_buf = resp_buf,
        };
        dev.server.read_only = read_only;
        dev.transport.initEmbedded(
            26,
            virtio_version_1 | ring.Features.RING_COMMON,
            &dev.transport_queues,
        );
        dev.transport.queue_num_max = QUEUE_SIZE;
        dev.transport.setNotifyCallback(mmio.bindNotify(Fs, dev, handleNotify));

        assert(dev.transport.device_id == 26);
        assert(@sizeOf(Config) == 40);
        return dev;
    }

    pub fn deinit(self: *Fs) void {
        const owned_root = self.server.root;
        self.server.deinitEmbedded();
        if (owned_root.len > 0) self.alloc.free(owned_root);
        self.alloc.free(self.req_buf);
        self.alloc.free(self.resp_buf);
        self.alloc.destroy(self);
    }

    pub fn setGuestMemory(self: *Fs, accessor: anytype) void {
        self.guest_memory = switch (@typeInfo(@TypeOf(accessor))) {
            .@"fn", .pointer => GuestMemory.bindGlobal(accessor),
            .@"struct" => accessor,
            else => @compileError("unsupported guest-memory accessor"),
        };
    }

    pub fn setIrqCallback(self: *Fs, irq: mmio.Irq) void {
        self.transport.setIrqCallback(irq);
    }

    pub fn reset(self: *Fs) void {
        self.transport.reset();
        self.last_avail = @splat(0);
        self.server.resetState();
    }

    pub fn read(self: *Fs, offset: u12) u32 {
        if (offset >= @backingInt(mmio.Reg.config)) {
            return self.readConfig(offset - @backingInt(mmio.Reg.config));
        }
        return self.transport.read(offset);
    }

    pub fn write(self: *Fs, offset: u12, value: u32) void {
        if (offset >= @backingInt(mmio.Reg.config)) return;
        if (offset == @backingInt(mmio.Reg.status) and value == 0) {
            self.reset();
            return;
        }
        self.transport.write(offset, value);
    }

    fn readConfig(self: *Fs, offset: u12) u32 {
        const cfg_bytes = std.mem.asBytes(&self.config);
        var out: [4]u8 = .{ 0, 0, 0, 0 };
        for (&out, 0..) |*byte, i| {
            const pos = @as(usize, offset) + i;
            if (pos < cfg_bytes.len) byte.* = cfg_bytes[pos];
        }
        return std.mem.readInt(u32, &out, .little);
    }

    fn handleNotify(self: *Fs, queue_idx: u32) void {
        if (queue_idx < TOTAL_QUEUES) self.processQueue(queue_idx);
    }

    pub fn processQueue(self: *Fs, queue_idx: u32) void {
        const qc = self.transport.queues[queue_idx];
        const memory = self.guest_memory orelse return;
        var view = ring.QueueView.init(qc, self.transport.negotiatedFeatures(), memory) orelse return;

        var descs: [MAX_CHAIN]ring.Desc = undefined;
        var last_avail = self.last_avail[queue_idx];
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

        self.last_avail[queue_idx] = last_avail;
        if (view.commitUsed()) {
            self.transport.signalUsedBuffer();
        }
    }

    fn processChain(self: *Fs, descs: []const ring.Desc, memory: GuestMemory) u32 {
        // Peek the first 80 bytes (FuseInHeader 40B + FuseReadIn/FuseWriteIn 40B)
        // to detect FUSE_READ / FUSE_WRITE without copying megabyte payloads.
        var peek: [80]u8 = undefined;
        var peek_len: usize = 0;
        for (descs) |desc| {
            if (desc.isWrite()) continue;
            const data = memory.get(desc.addr, desc.len) orelse return 0;
            const take = @min(data.len, peek.len - peek_len);
            @memcpy(peek[peek_len..][0..take], data[0..take]);
            peek_len += take;
            if (peek_len == peek.len) break;
        }
        if (peek_len < @sizeOf(vfs.FuseInHeader)) return 0;

        const in_hdr = std.mem.bytesToValue(vfs.FuseInHeader, peek[0..@sizeOf(vfs.FuseInHeader)]);
        if (in_hdr.opcode == vfs.FUSE_READ and peek_len == 80) {
            const read_in = std.mem.bytesToValue(vfs.FuseReadIn, peek[40..80]);
            return self.processZeroCopyRead(in_hdr, read_in, descs, memory);
        }
        if (in_hdr.opcode == vfs.FUSE_WRITE and peek_len == 80) {
            const write_in = std.mem.bytesToValue(vfs.FuseWriteIn, peek[40..80]);
            return self.processZeroCopyWrite(in_hdr, write_in, descs, memory);
        }

        var req_len: usize = 0;
        for (descs) |desc| {
            if (desc.isWrite()) continue;
            const data = memory.get(desc.addr, desc.len) orelse continue;
            const n = @min(data.len, self.req_buf.len - req_len);
            @memcpy(self.req_buf[req_len..][0..n], data[0..n]);
            req_len += n;
        }
        if (req_len < @sizeOf(vfs.FuseInHeader)) return 0;

        const resp_len = self.server.handle(self.req_buf[0..req_len], self.resp_buf);
        if (resp_len == 0) return 0;
        return scatterBytes(descs, self.resp_buf[0..resp_len], memory);
    }

    fn processZeroCopyRead(
        self: *Fs,
        in_hdr: vfs.FuseInHeader,
        read_in: vfs.FuseReadIn,
        descs: []const ring.Desc,
        memory: GuestMemory,
    ) u32 {
        var iovs: [MAX_CHAIN]std.posix.iovec = undefined;
        var iov_count: usize = 0;
        var skip: usize = @sizeOf(vfs.FuseOutHeader);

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

        var resp_hdr: [16]u8 = undefined;
        const total = self.server.handleReadVectored(in_hdr, read_in, &resp_hdr, iovs[0..iov_count]);
        const hdr_written = scatterBytes(descs, &resp_hdr, memory);
        if (hdr_written < resp_hdr.len) return hdr_written;
        return @intCast(total);
    }

    fn processZeroCopyWrite(
        self: *Fs,
        in_hdr: vfs.FuseInHeader,
        write_in: vfs.FuseWriteIn,
        descs: []const ring.Desc,
        memory: GuestMemory,
    ) u32 {
        var iovs: [MAX_CHAIN]std.posix.iovec_const = undefined;
        var iov_count: usize = 0;
        var skip: usize = 80;
        var payload_bytes: usize = 0;

        for (descs) |desc| {
            if (desc.isWrite()) continue;
            const data = memory.get(desc.addr, desc.len) orelse return 0;
            if (skip >= data.len) {
                skip -= data.len;
                continue;
            }
            var slice: []const u8 = data[skip..];
            skip = 0;
            if (payload_bytes < write_in.size) {
                const take = @min(slice.len, write_in.size - payload_bytes);
                slice = slice[0..take];
                if (slice.len > 0) {
                    payload_bytes += slice.len;
                    if (iov_count > 0) {
                        const prev = &iovs[iov_count - 1];
                        if (@intFromPtr(prev.base) + prev.len == @intFromPtr(slice.ptr)) {
                            prev.len += slice.len;
                            continue;
                        }
                    }
                    if (iov_count >= iovs.len) return 0;
                    iovs[iov_count] = .{ .base = slice.ptr, .len = slice.len };
                    iov_count += 1;
                }
            }
        }

        var resp_buf: [24]u8 = undefined;
        const resp_len = self.server.handleWriteVectored(
            in_hdr,
            write_in,
            iovs[0..iov_count],
            payload_bytes,
            &resp_buf,
        );
        return scatterBytes(descs, resp_buf[0..resp_len], memory);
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

    pub fn mmioSize() usize {
        return mmio.REGION_SIZE;
    }
};

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "Fs device: identity, config space, FUSE_INIT, and zero-copy vectored READ/WRITE" {
    const io = @import("../global.zig").io();
    const root = ".zig-cache/virtio-fs-dev-test";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDir(io, root, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const dev = try Fs.init(testing.allocator, "host", root, false);
    defer dev.deinit();

    // Device ID = 26 (virtio-fs), config space = "host" + num_request_queues=1.
    try testing.expectEqual(@as(u32, 26), dev.read(@backingInt(mmio.Reg.device_id)));
    const w0 = dev.read(@backingInt(mmio.Reg.config));
    try testing.expectEqual(@as(u8, 'h'), @as(u8, @truncate(w0)));
    try testing.expectEqual(@as(u8, 'o'), @as(u8, @truncate(w0 >> 8)));
    try testing.expectEqual(@as(u8, 's'), @as(u8, @truncate(w0 >> 16)));
    try testing.expectEqual(@as(u8, 't'), @as(u8, @truncate(w0 >> 24)));
    try testing.expectEqual(@as(u32, 1), dev.read(@backingInt(mmio.Reg.config) + 36));

    // Synthetic guest memory for requestq (queue 1).
    const mem = try testing.allocator.alloc(u8, 256 * 1024);
    defer testing.allocator.free(mem);
    @memset(mem, 0);
    dev.setGuestMemory(GuestMemory.bindSlice(0, mem));

    const desc_addr: u64 = 0x1000;
    const avail_addr: u64 = 0x2000;
    const used_addr: u64 = 0x3000;
    dev.transport.queues[1] = .{
        .num = 16,
        .ready = true,
        .desc_addr = desc_addr,
        .driver_addr = avail_addr,
        .device_addr = used_addr,
    };
    dev.write(@backingInt(mmio.Reg.status), 0x0C);

    const putDesc = struct {
        fn f(buf: []u8, base: u64, idx: usize, addr: u64, len: u32, flags: u16, next: u16) void {
            const d = buf[@intCast(base + idx * 16)..][0..16];
            std.mem.writeInt(u64, d[0..8], addr, .little);
            std.mem.writeInt(u32, d[8..12], len, .little);
            std.mem.writeInt(u16, d[12..14], flags, .little);
            std.mem.writeInt(u16, d[14..16], next, .little);
        }
    }.f;

    var avail_idx: u16 = 0;

    // 1. Send FUSE_INIT over queue 1.
    {
        const req_addr: u64 = 0x4000;
        const resp_addr: u64 = 0x4200;
        const hdr = vfs.FuseInHeader{
            .len = 40 + 16,
            .opcode = vfs.FUSE_INIT,
            .unique = 1,
            .nodeid = 0,
            .uid = 0,
            .gid = 0,
            .pid = 1,
            .padding = 0,
        };
        const init_in = vfs.FuseInitIn{
            .major = 7,
            .minor = 31,
            .max_readahead = 128 * 1024,
            .flags = vfs.FUSE_BIG_WRITES | vfs.FUSE_MAX_PAGES,
        };
        @memcpy(mem[@intCast(req_addr)..][0..40], std.mem.asBytes(&hdr));
        @memcpy(mem[@intCast(req_addr + 40)..][0..16], std.mem.asBytes(&init_in));

        putDesc(mem, desc_addr, 0, req_addr, 56, ring.Desc.F_NEXT, 1);
        putDesc(mem, desc_addr, 1, resp_addr, 128, ring.Desc.F_WRITE, 0);
        std.mem.writeInt(u16, mem[@intCast(avail_addr + 4 + avail_idx * 2)..][0..2], 0, .little);
        avail_idx += 1;
        std.mem.writeInt(u16, mem[@intCast(avail_addr + 2)..][0..2], avail_idx, .little);
        dev.write(@backingInt(mmio.Reg.queue_notify), 1);

        const ohdr = std.mem.bytesToValue(vfs.FuseOutHeader, mem[@intCast(resp_addr)..][0..16]);
        try testing.expectEqual(@as(i32, 0), ohdr.err);
        try testing.expectEqual(@as(u32, 80), ohdr.len);
    }

    // 2. Create a file via server directly, then exercise 80 KiB zero-copy WRITE + READ via queue 1.
    var fh: u64 = 0;
    var nodeid: u64 = 0;
    {
        var req: [128]u8 = undefined;
        var resp: [256]u8 = undefined;
        const cin = vfs.FuseCreateIn{
            .flags = 0o102,
            .mode = 0o644,
            .umask = 0,
            .open_flags = 0,
        };
        const name = "zc.bin\x00";
        const hdr = vfs.FuseInHeader{
            .len = @intCast(40 + 16 + name.len),
            .opcode = vfs.FUSE_CREATE,
            .unique = 2,
            .nodeid = vfs.FUSE_ROOT_ID,
            .uid = 0,
            .gid = 0,
            .pid = 1,
            .padding = 0,
        };
        @memcpy(req[0..40], std.mem.asBytes(&hdr));
        @memcpy(req[40..56], std.mem.asBytes(&cin));
        @memcpy(req[56 .. 56 + name.len], name);
        _ = dev.server.handle(req[0 .. 56 + name.len], &resp);
        nodeid = std.mem.bytesToValue(vfs.FuseEntryOut, resp[16..144]).nodeid;
        fh = std.mem.bytesToValue(vfs.FuseOpenOut, resp[144..160]).fh;
    }

    // Zero-copy 80 KiB FUSE_WRITE across two scattered guest buffers (> 64 KiB control bounce).
    const write_len: u32 = 80 * 1024;
    const whdr_addr: u64 = 0x5000;
    const wbuf1: u64 = 0x8000;
    const wbuf2: u64 = 0x16000;
    const wresp: u64 = 0x24000;
    @memset(mem[@intCast(wbuf1)..][0 .. 40 * 1024], 0x5A);
    @memset(mem[@intCast(wbuf2)..][0 .. 40 * 1024], 0xA5);
    {
        const hdr = vfs.FuseInHeader{
            .len = 80 + write_len,
            .opcode = vfs.FUSE_WRITE,
            .unique = 3,
            .nodeid = nodeid,
            .uid = 0,
            .gid = 0,
            .pid = 1,
            .padding = 0,
        };
        const win = vfs.FuseWriteIn{
            .fh = fh,
            .offset = 0,
            .size = write_len,
            .write_flags = 0,
            .lock_owner = 0,
            .flags = 0,
            .padding = 0,
        };
        @memcpy(mem[@intCast(whdr_addr)..][0..40], std.mem.asBytes(&hdr));
        @memcpy(mem[@intCast(whdr_addr + 40)..][0..40], std.mem.asBytes(&win));

        putDesc(mem, desc_addr, 2, whdr_addr, 80, ring.Desc.F_NEXT, 3);
        putDesc(mem, desc_addr, 3, wbuf1, 40 * 1024, ring.Desc.F_NEXT, 4);
        putDesc(mem, desc_addr, 4, wbuf2, 40 * 1024, ring.Desc.F_NEXT, 5);
        putDesc(mem, desc_addr, 5, wresp, 64, ring.Desc.F_WRITE, 0);
        std.mem.writeInt(u16, mem[@intCast(avail_addr + 4 + avail_idx * 2)..][0..2], 2, .little);
        avail_idx += 1;
        std.mem.writeInt(u16, mem[@intCast(avail_addr + 2)..][0..2], avail_idx, .little);
        dev.write(@backingInt(mmio.Reg.queue_notify), 1);

        const ohdr = std.mem.bytesToValue(vfs.FuseOutHeader, mem[@intCast(wresp)..][0..16]);
        try testing.expectEqual(@as(i32, 0), ohdr.err);
        const wout = std.mem.bytesToValue(vfs.FuseWriteOut, mem[@intCast(wresp + 16)..][0..8]);
        try testing.expectEqual(write_len, wout.size);
    }

    // Zero-copy 80 KiB FUSE_READ back into scattered writable descriptors.
    const rhdr_addr: u64 = 0x5100;
    const rresp_hdr: u64 = 0x24100;
    const rbuf1: u64 = 0x26000;
    const rbuf2: u64 = 0x32000;
    {
        const hdr = vfs.FuseInHeader{
            .len = 80,
            .opcode = vfs.FUSE_READ,
            .unique = 4,
            .nodeid = nodeid,
            .uid = 0,
            .gid = 0,
            .pid = 1,
            .padding = 0,
        };
        const rin = vfs.FuseReadIn{
            .fh = fh,
            .offset = 0,
            .size = write_len,
            .read_flags = 0,
            .lock_owner = 0,
            .flags = 0,
            .padding = 0,
        };
        @memcpy(mem[@intCast(rhdr_addr)..][0..40], std.mem.asBytes(&hdr));
        @memcpy(mem[@intCast(rhdr_addr + 40)..][0..40], std.mem.asBytes(&rin));

        putDesc(mem, desc_addr, 6, rhdr_addr, 80, ring.Desc.F_NEXT, 7);
        putDesc(mem, desc_addr, 7, rresp_hdr, 16, ring.Desc.F_NEXT | ring.Desc.F_WRITE, 8);
        putDesc(mem, desc_addr, 8, rbuf1, 40 * 1024, ring.Desc.F_NEXT | ring.Desc.F_WRITE, 9);
        putDesc(mem, desc_addr, 9, rbuf2, 40 * 1024, ring.Desc.F_WRITE, 0);
        std.mem.writeInt(u16, mem[@intCast(avail_addr + 4 + avail_idx * 2)..][0..2], 6, .little);
        avail_idx += 1;
        std.mem.writeInt(u16, mem[@intCast(avail_addr + 2)..][0..2], avail_idx, .little);
        dev.write(@backingInt(mmio.Reg.queue_notify), 1);

        const ohdr = std.mem.bytesToValue(vfs.FuseOutHeader, mem[@intCast(rresp_hdr)..][0..16]);
        try testing.expectEqual(@as(i32, 0), ohdr.err);
        try testing.expectEqual(@as(u32, 16 + write_len), ohdr.len);
        try testing.expect(std.mem.allEqual(u8, mem[@intCast(rbuf1)..][0 .. 40 * 1024], 0x5A));
        try testing.expect(std.mem.allEqual(u8, mem[@intCast(rbuf2)..][0 .. 40 * 1024], 0xA5));
    }

    // 3. MMIO status=0 reset clears ring cursors and FUSE server session state.
    dev.write(@backingInt(mmio.Reg.status), 0);
    try testing.expectEqual(@as(u16, 0), dev.last_avail[0]);
    try testing.expectEqual(@as(u16, 0), dev.last_avail[1]);
    try testing.expect(!dev.server.initialized);
}
