//! Unprivileged vmnet client. Packet sockets never block the vCPU thread.
pub const Client = @This();
const std = @import("std");
const protocol = @import("shared_protocol.zig");
const net = @import("../compat/net.zig");
const callback = @import("../callback.zig");

control: c_int,
packets: c_int,
mac: [6]u8,
sink: ReceiveSink,
thread: ?std.Thread = null,
running: std.atomic.Value(bool) = .init(true),
ipv4: std.atomic.Value(u32) = .init(0),

/// Maximum datagrams drained per `poll()` wakeup before returning to the loop.
pub const rx_batch_max: usize = 64;

/// Each reservation must be committed once or cancelled once before shutdown.
pub const ReceiveLease = struct { frame: []u8, token: usize };
/// Callbacks run on the receiver thread; reserve returns the requested capacity.
pub const ReceiveSink = struct {
    reserve: callback.Binding1(usize, ?ReceiveLease),
    commit: callback.Binding1(ReceiveLease, void),
    cancel: callback.Binding1(ReceiveLease, void),
    /// Optional batched callbacks for single-lock reserve/commit/cancel and a
    /// single guest kick per drained burst.
    reserve_batch: ?callback.Binding2(usize, []ReceiveLease, usize) = null,
    commit_batch: ?callback.Binding1([]const ReceiveLease, void) = null,
    cancel_batch: ?callback.Binding1([]const ReceiveLease, void) = null,
};

pub const Error = protocol.Error || std.mem.Allocator.Error || std.Thread.SpawnError;

/// Stable local MAC for CLI project/disk identities. GUI persists random MACs.
pub fn macForIdentity(identity: []const u8) [6]u8 {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, std.hash.Wyhash.hash(0x626f6272766d, identity), .big);
    var mac: [6]u8 = bytes[0..6].*;
    mac[0] = (mac[0] & 0xfc) | 2;
    return mac;
}

/// Queries the helper's active session without opening a second interface.
pub fn lookup(mac: [6]u8) protocol.Error!u32 {
    if (@import("builtin").os.tag != .macos) return error.HelperUnavailable;
    const control = net.socketCreate(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0) catch
        return error.HelperUnavailable;
    defer net.socketClose(control);
    try protocol.configure(control);
    var address = protocol.address();
    if (std.c.connect(control, @ptrCast(&address), @sizeOf(@TypeOf(address))) != 0 or
        protocol.peerUid(control) != 0) return error.HelperUnavailable;
    const hello = protocol.Hello{ .mac = mac, .version = "BOBRIP01".* };
    if (std.c.send(control, &hello, @sizeOf(@TypeOf(hello)), 0) != @sizeOf(@TypeOf(hello)))
        return error.ProtocolError;
    var bytes: [4]u8 = undefined;
    try protocol.readExact(control, &bytes);
    return std.mem.readInt(u32, &bytes, .big);
}

/// A failed version exchange is distinct from an absent daemon. In particular,
/// helpers predating the query close the socket without replying.
pub const HelperStatus = enum(c_int) { current = 0, mismatch = 1, unavailable = 2, unverified = 3 };

pub fn helperStatus() HelperStatus {
    const version = queryVersion() catch |err| return switch (err) {
        error.HelperUnavailable => .unavailable,
        else => .unverified,
    };
    return classifyVersion(version);
}

fn classifyVersion(version: [64]u8) HelperStatus {
    for (version) |byte| {
        if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return .unverified;
    }
    return if (std.mem.eql(u8, &version, &protocol.helper_version)) .current else .mismatch;
}

fn queryVersion() protocol.Error![64]u8 {
    if (@import("builtin").os.tag != .macos) return error.HelperUnavailable;
    const control = net.socketCreate(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0) catch
        return error.HelperUnavailable;
    defer net.socketClose(control);
    try protocol.configure(control);
    var address = protocol.address();
    if (std.c.connect(control, @ptrCast(&address), @sizeOf(@TypeOf(address))) != 0 or
        protocol.peerUid(control) != 0) return error.HelperUnavailable;
    return exchangeVersion(control);
}

fn exchangeVersion(control: c_int) protocol.Error![64]u8 {
    const hello = protocol.Hello{ .mac = @splat(0), .version = protocol.version_query.* };
    if (std.c.send(control, &hello, @sizeOf(@TypeOf(hello)), 0) != @sizeOf(@TypeOf(hello)))
        return error.ProtocolError;
    var version: [64]u8 = undefined;
    try protocol.readExact(control, &version);
    return version;
}

pub const Connection = struct { control: c_int, packets: c_int };

/// Returns two owned descriptors. The caller must retain control until the
/// guest-facing packet attachment has stopped using packets.
pub fn connect(mac: [6]u8) protocol.Error!Connection {
    if (@import("builtin").os.tag != .macos) return error.HelperUnavailable;
    switch (helperStatus()) {
        .current, .unavailable => {},
        .mismatch => std.log.warn(
            "network helper version differs from this build; update networking",
            .{},
        ),
        .unverified => std.log.warn(
            "network helper version could not be verified; update networking",
            .{},
        ),
    }
    const hello = protocol.Hello{ .mac = mac };
    if (!hello.valid()) return error.ProtocolError;
    const control = net.socketCreate(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0) catch
        return error.HelperUnavailable;
    errdefer net.socketClose(control);
    try protocol.configure(control);
    var address = protocol.address();
    if (std.c.connect(control, @ptrCast(&address), @sizeOf(@TypeOf(address))) != 0 or
        protocol.peerUid(control) != 0) return error.HelperUnavailable;
    if (std.c.send(control, &hello, @sizeOf(@TypeOf(hello)), 0) != @sizeOf(@TypeOf(hello)))
        return error.ProtocolError;
    const packets = try protocol.receiveDescriptor(control);
    errdefer net.socketClose(packets);
    return .{ .control = control, .packets = packets };
}

pub fn create(
    alloc: std.mem.Allocator,
    mac: [6]u8,
    sink: ReceiveSink,
) Error!*Client {
    const connection = try connect(mac);
    const control = connection.control;
    const packets = connection.packets;
    errdefer net.socketClose(control);
    errdefer net.socketClose(packets);
    const self = try alloc.create(Client);
    errdefer alloc.destroy(self);
    self.* = .{ .control = control, .packets = packets, .mac = mac, .sink = sink };
    self.thread = try std.Thread.spawn(.{}, receive, .{self});
    return self;
}

pub fn destroy(self: *Client, alloc: std.mem.Allocator) void {
    self.running.store(false, .release);
    _ = std.c.shutdown(self.control, 2);
    if (self.thread) |thread| thread.join();
    net.socketClose(self.packets);
    net.socketClose(self.control);
    alloc.destroy(self);
}

const L2Header = struct {
    eth_type: u16,
    l2_len: usize,
};

/// Parse Ethernet II plus optional 802.1Q (0x8100) / 802.1ad (0x88A8) tags.
fn parseEthernetL2(frame: []const u8) ?L2Header {
    if (frame.len < 14) return null;
    var offset: usize = 12;
    var eth_type = std.mem.readInt(u16, frame[offset..][0..2], .big);
    offset += 2;
    var tags: usize = 0;
    while ((eth_type == 0x8100 or eth_type == 0x88A8) and tags < 4) : (tags += 1) {
        if (offset + 4 > frame.len) return null;
        eth_type = std.mem.readInt(u16, frame[offset + 2 ..][0..2], .big);
        offset += 4;
    }
    return .{ .eth_type = eth_type, .l2_len = offset };
}

pub fn send(self: *Client, frame: []const u8) void {
    if (!self.running.load(.acquire) or frame.len < 14) return;
    const l2 = parseEthernetL2(frame) orelse return;
    const wire_max = @min(l2.l2_len + 1500, protocol.frame_bytes_max);
    if (frame.len > protocol.frame_bytes_max or (l2.eth_type == 0x0800 and frame.len > wire_max)) {
        self.sendSegmentedTcpV4(frame);
        return;
    }
    if (sourceAddress(frame, self.mac)) |ip| {
        if (self.ipv4.load(.monotonic) != ip) self.ipv4.store(ip, .release);
    }
    _ = std.c.send(self.packets, frame.ptr, frame.len, std.posix.MSG.DONTWAIT);
}

/// Segment an oversized guest IPv4/TCP TSO frame (`HOST_TSO4`) into standard
/// wire-sized Ethernet frames (`<= min(l2_len + 1500, frame_bytes_max)`) with
/// fresh IPv4 and TCP checksums so vmnet never receives or drops >MTU frames.
fn sendSegmentedTcpV4(self: *Client, frame: []const u8) void {
    const l2 = parseEthernetL2(frame) orelse return;
    if (l2.eth_type != 0x0800) return;
    const max_tso_frame = 65535 + l2.l2_len + 60;
    if (frame.len < l2.l2_len + 40 or frame.len > max_tso_frame) return;

    const ip = frame[l2.l2_len..];
    if ((ip[0] >> 4) != 4) return;
    const ihl: usize = @as(usize, ip[0] & 0x0F) * 4;
    if (ihl < 20 or ip[9] != 6) return;
    const tcp_off = l2.l2_len + ihl;
    if (tcp_off + 20 > frame.len) return;

    const tcp_hdr_len: usize = @as(usize, frame[tcp_off + 12] >> 4) * 4;
    const hdr_len = tcp_off + tcp_hdr_len;
    const wire_max = @min(l2.l2_len + 1500, protocol.frame_bytes_max);
    if (tcp_hdr_len < 20 or hdr_len > frame.len or hdr_len >= wire_max) return;

    const ip_total = std.mem.readInt(u16, ip[2..4], .big);
    const l3_len: usize = if (ip_total >= ihl + tcp_hdr_len and ip_total <= frame.len - l2.l2_len)
        ip_total
    else
        frame.len - l2.l2_len;
    if (l3_len <= ihl + tcp_hdr_len) return;
    const payload = frame[hdr_len .. l2.l2_len + l3_len];

    if (std.mem.eql(u8, frame[6..12], &self.mac)) {
        const src = ip[12..16];
        if (src[0] != 0 and src[0] != 127 and src[0] < 224 and
            !(src[0] == 169 and src[1] == 254))
        {
            const ip_addr = std.mem.readInt(u32, src, .big);
            if (self.ipv4.load(.monotonic) != ip_addr) self.ipv4.store(ip_addr, .release);
        }
    }

    const max_seg_payload = wire_max - hdr_len;
    const base_ip_id = std.mem.readInt(u16, ip[4..6], .big);
    const base_seq = std.mem.readInt(u32, frame[tcp_off + 4 ..][0..4], .big);
    const base_flags = frame[tcp_off + 13];

    var seg_buf: [protocol.frame_bytes_max]u8 = undefined;
    @memcpy(seg_buf[0..hdr_len], frame[0..hdr_len]);

    var offset: usize = 0;
    var seg_idx: u16 = 0;
    const max_segments: u16 = 64;
    while (offset < payload.len and seg_idx < max_segments) : (seg_idx += 1) {
        const chunk = @min(payload.len - offset, max_seg_payload);
        const is_last = offset + chunk == payload.len;
        const seg_len = hdr_len + chunk;

        // Update IPv4 total length, identification, and header checksum.
        const seg_ip = seg_buf[l2.l2_len .. l2.l2_len + ihl];
        std.mem.writeInt(u16, seg_ip[2..4], @intCast(ihl + tcp_hdr_len + chunk), .big);
        std.mem.writeInt(u16, seg_ip[4..6], base_ip_id +% seg_idx, .big);
        seg_ip[10] = 0;
        seg_ip[11] = 0;
        std.mem.writeInt(u16, seg_ip[10..12], checksumOnesComplement(seg_ip, 0), .big);

        // Update TCP sequence, flags (PSH/FIN only on last; CWR only on first), and checksum.
        const seg_tcp = seg_buf[tcp_off..seg_len];
        std.mem.writeInt(u32, seg_tcp[4..8], base_seq +% @as(u32, @intCast(offset)), .big);
        var seg_flags = base_flags;
        if (!is_last) seg_flags &= ~@as(u8, 0x09); // clear FIN (0x01) and PSH (0x08)
        if (seg_idx > 0) seg_flags &= ~@as(u8, 0x80); // clear CWR (0x80)
        seg_tcp[13] = seg_flags;
        seg_tcp[16] = 0;
        seg_tcp[17] = 0;
        @memcpy(seg_buf[hdr_len..seg_len], payload[offset..][0..chunk]);

        const tcp_sum = tcpV4Checksum(seg_ip[12..16].*, seg_ip[16..20].*, seg_tcp);
        std.mem.writeInt(u16, seg_tcp[16..18], tcp_sum, .big);

        const sent = std.c.send(self.packets, &seg_buf, seg_len, std.posix.MSG.DONTWAIT);
        if (sent < 0) {
            const err = std.c.errno(@as(c_int, -1));
            if (err == .AGAIN or err == .NOBUFS) break;
        }
        offset += chunk;
    }
}

fn checksumOnesComplement(data: []const u8, initial: u32) u16 {
    var sum: u32 = initial;
    var i: usize = 0;
    while (i + 1 < data.len) : (i += 2) {
        sum += (@as(u32, data[i]) << 8) | data[i + 1];
    }
    if (i < data.len) sum += @as(u32, data[i]) << 8;
    while (sum >> 16 != 0) sum = (sum & 0xFFFF) + (sum >> 16);
    return @truncate(~sum);
}

fn tcpV4Checksum(src_ip: [4]u8, dst_ip: [4]u8, tcp_segment: []const u8) u16 {
    var pseudo: u32 = 0;
    pseudo += (@as(u32, src_ip[0]) << 8) | src_ip[1];
    pseudo += (@as(u32, src_ip[2]) << 8) | src_ip[3];
    pseudo += (@as(u32, dst_ip[0]) << 8) | dst_ip[1];
    pseudo += (@as(u32, dst_ip[2]) << 8) | dst_ip[3];
    pseudo += 6; // IPPROTO_TCP
    pseudo += @intCast(tcp_segment.len);
    return checksumOnesComplement(tcp_segment, pseudo);
}

fn receive(self: *Client) void {
    defer {
        self.running.store(false, .release);
        self.ipv4.store(0, .release);
    }
    while (self.running.load(.acquire)) {
        var fds = [_]std.c.pollfd{
            .{ .fd = self.control, .events = std.c.POLL.IN, .revents = 0 },
            .{ .fd = self.packets, .events = std.c.POLL.IN, .revents = 0 },
        };
        if (std.c.poll(&fds, fds.len, -1) < 0) {
            if (std.c.errno(@as(c_int, -1)) == .INTR) continue;
            return;
        }
        if (fds[0].revents != 0) return;
        if (fds[1].revents & std.c.POLL.IN == 0) return;
        _ = self.receiveBatch();
    }
}

/// Drain up to `rx_batch_max` datagrams per poll wakeup until `EAGAIN`.
/// Uses batched reserve/commit/cancel when wired so the entire burst takes a
/// single lock acquisition and a single guest kick.
pub fn receiveBatch(self: *Client) usize {
    if (self.sink.reserve_batch != null and
        self.sink.commit_batch != null and
        self.sink.cancel_batch != null)
    {
        return self.receiveBatchPooled();
    }
    var committed: usize = 0;
    for (0..rx_batch_max) |_| {
        switch (self.receivePacketStatus()) {
            .delivered => committed += 1,
            .invalid, .pool_full => {},
            .empty => break,
        }
    }
    return committed;
}

fn receiveBatchPooled(self: *Client) usize {
    var leases: [rx_batch_max]ReceiveLease = undefined;
    const reserved = self.sink.reserve_batch.?.call(protocol.frame_bytes_max + 1, &leases);
    if (reserved == 0) {
        var discard: [1]u8 = undefined;
        for (0..rx_batch_max) |_| {
            if (std.c.recv(self.packets, &discard, discard.len, std.posix.MSG.DONTWAIT) < 0) {
                if (std.c.errno(@as(c_int, -1)) == .INTR) continue;
                break;
            }
        }
        return 0;
    }

    var committed: [rx_batch_max]ReceiveLease = undefined;
    var committed_len: usize = 0;
    var cancelled: [rx_batch_max]ReceiveLease = undefined;
    var cancelled_len: usize = 0;

    var idx: usize = 0;
    while (idx < reserved) : (idx += 1) {
        var lease = leases[idx];
        std.debug.assert(lease.frame.len == protocol.frame_bytes_max + 1);
        const count = recvNoIntr(self.packets, lease.frame);
        if (count < 0) {
            for (leases[idx..reserved]) |unused| {
                cancelled[cancelled_len] = unused;
                cancelled_len += 1;
            }
            break;
        }
        if (count < 14 or count > protocol.frame_bytes_max) {
            cancelled[cancelled_len] = lease;
            cancelled_len += 1;
            continue;
        }
        lease.frame = lease.frame[0..@intCast(count)];
        committed[committed_len] = lease;
        committed_len += 1;
    }

    if (cancelled_len > 0) self.sink.cancel_batch.?.call(cancelled[0..cancelled_len]);
    if (committed_len > 0) self.sink.commit_batch.?.call(committed[0..committed_len]);
    return committed_len;
}

fn recvNoIntr(fd: c_int, buf: []u8) isize {
    var tries: usize = 0;
    while (tries < 4) : (tries += 1) {
        const count = std.c.recv(fd, buf.ptr, buf.len, std.posix.MSG.DONTWAIT);
        if (count < 0 and std.c.errno(@as(c_int, -1)) == .INTR) continue;
        return count;
    }
    return -1;
}

const ReceiveStatus = enum { delivered, invalid, empty, pool_full };

/// Receive directly into producer-owned storage, including one byte for oversize detection.
fn receivePacket(self: *Client) void {
    _ = self.receivePacketStatus();
}

fn receivePacketStatus(self: *Client) ReceiveStatus {
    var lease = self.sink.reserve.call(protocol.frame_bytes_max + 1) orelse {
        var discard: [1]u8 = undefined;
        const n = std.c.recv(self.packets, &discard, discard.len, std.posix.MSG.DONTWAIT);
        return if (n < 0) .empty else .pool_full;
    };
    std.debug.assert(lease.frame.len == protocol.frame_bytes_max + 1);
    const count = recvNoIntr(self.packets, lease.frame);
    if (count < 0) {
        self.sink.cancel.call(lease);
        return .empty;
    }
    if (count < 14 or count > protocol.frame_bytes_max) {
        self.sink.cancel.call(lease);
        return .invalid;
    }
    lease.frame = lease.frame[0..@intCast(count)];
    self.sink.commit.call(lease);
    return .delivered;
}

/// Observe only this NIC's unicast IPv4/ARP source; never trust lengths from a guest.
pub fn sourceAddress(frame: []const u8, mac: [6]u8) ?u32 {
    if (frame.len < 14 or !std.mem.eql(u8, frame[6..12], &mac)) return null;
    const kind = std.mem.readInt(u16, frame[12..14], .big);
    const bytes = switch (kind) {
        0x0800 => blk: {
            if (frame.len < 34 or frame[14] >> 4 != 4 or frame[14] & 15 < 5) return null;
            const header_bytes = @as(usize, frame[14] & 15) * 4;
            const packet_bytes = std.mem.readInt(u16, frame[16..18], .big);
            if (packet_bytes < header_bytes or packet_bytes > frame.len - 14) return null;
            break :blk frame[26..30];
        },
        0x0806 => blk: {
            if (frame.len < 42 or !std.mem.eql(u8, frame[14..20], &.{ 0, 1, 8, 0, 6, 4 }) or
                !std.mem.eql(u8, frame[22..28], &mac)) return null;
            break :blk frame[28..32];
        },
        else => return null,
    };
    if (bytes[0] == 0 or bytes[0] == 127 or bytes[0] >= 224 or
        (bytes[0] == 169 and bytes[1] == 254)) return null;
    return std.mem.readInt(u32, bytes, .big);
}

test "shared address discovery bounds frames and matches the guest MAC" {
    const mac = [6]u8{ 2, 1, 2, 3, 4, 5 };
    var frame = @as([42]u8, @splat(0));
    @memcpy(frame[6..12], &mac);
    @memcpy(frame[12..20], &[_]u8{ 8, 6, 0, 1, 8, 0, 6, 4 });
    @memcpy(frame[22..28], &mac);
    @memcpy(frame[28..32], &[_]u8{ 192, 168, 64, 2 });
    try std.testing.expectEqual(@as(?u32, 0xc0a84002), sourceAddress(&frame, mac));
    for (0..42) |length| {
        try std.testing.expectEqual(@as(?u32, null), sourceAddress(frame[0..length], mac));
    }
    frame[6] = 4;
    try std.testing.expectEqual(@as(?u32, null), sourceAddress(&frame, mac));
}

test "shared identities are stable, local, and distinct" {
    const first = macForIdentity("/projects/first");
    try std.testing.expectEqual(first, macForIdentity("/projects/first"));
    try std.testing.expectEqual(@as(u8, 2), first[0] & 3);
    try std.testing.expect(!std.mem.eql(u8, &first, &macForIdentity("/projects/second")));
}

test "shared IPv4 discovery rejects unspecified and truncated datagrams" {
    const mac = [6]u8{ 2, 1, 2, 3, 4, 5 };
    var frame = @as([34]u8, @splat(0));
    @memcpy(frame[6..12], &mac);
    frame[12] = 8;
    frame[14] = 0x45;
    std.mem.writeInt(u16, frame[16..18], 20, .big);
    try std.testing.expectEqual(@as(?u32, null), sourceAddress(&frame, mac));
    @memcpy(frame[26..30], &[_]u8{ 192, 168, 64, 2 });
    try std.testing.expectEqual(@as(?u32, 0xc0a84002), sourceAddress(&frame, mac));
    frame[14] = 0x46;
    try std.testing.expectEqual(@as(?u32, null), sourceAddress(&frame, mac));
    frame[14] = 0x45;
    std.mem.writeInt(u16, frame[16..18], 21, .big);
    try std.testing.expectEqual(@as(?u32, null), sourceAddress(&frame, mac));
}

test "shared receive fills RX pool and recycles rejected datagrams without allocations" {
    const Net = @import("../virtio/net.zig").Net;
    const Harness = struct {
        device: *Net,
        published: usize = 0,

        fn reserve(self: *@This(), length: usize) ?ReceiveLease {
            const r = self.device.reserveRxFrame(length) orelse return null;
            return .{ .frame = r.bytes, .token = r.storage_index };
        }
        fn commit(self: *@This(), lease: ReceiveLease) void {
            self.device.commitRxFrame(.{ .bytes = lease.frame, .storage_index = @intCast(lease.token) });
            self.published += 1;
        }
        fn cancel(self: *@This(), lease: ReceiveLease) void {
            self.device.cancelRxFrame(.{ .bytes = lease.frame, .storage_index = @intCast(lease.token) });
        }
    };
    const device = try Net.init(std.testing.allocator);
    defer device.deinit();
    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    device.alloc = counted.allocator();
    var harness = Harness{ .device = device };
    var sockets: [2]c_int = undefined;
    try std.testing.expect(std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.DGRAM, 0, &sockets) == 0);
    defer for (sockets) |fd| net.socketClose(fd);
    var client = Client{
        .control = -1,
        .packets = sockets[0],
        .mac = .{ 2, 0, 0, 0, 0, 1 },
        .sink = .{
            .reserve = callback.Handler1(Harness, usize, ?ReceiveLease, Harness.reserve).bind(&harness),
            .commit = callback.Handler1(Harness, ReceiveLease, void, Harness.commit).bind(&harness),
            .cancel = callback.Handler1(Harness, ReceiveLease, void, Harness.cancel).bind(&harness),
        },
    };
    var frame = @as([(protocol.frame_bytes_max + 2)]u8, @splat(0xA5));
    for ([_]usize{ 0, 13, protocol.frame_bytes_max + 1, frame.len }) |length| {
        const sent = std.c.send(sockets[1], &frame, length, 0);
        try std.testing.expectEqual(@as(isize, @intCast(length)), sent);
        client.receivePacket();
        try std.testing.expectEqual(0, device.rx_reserved_count);
        try std.testing.expectEqual(0, device.rx_count);
    }
    client.receivePacket(); // EAGAIN must also return its reservation.
    try std.testing.expectEqual(0, device.rx_reserved_count);
    for (0..device.rx_frames.len) |_| {
        try std.testing.expectEqual(42, std.c.send(sockets[1], &frame, 42, 0));
        client.receivePacket();
    }
    try std.testing.expectEqual(device.rx_frames.len, harness.published);
    try std.testing.expectEqual(42, std.c.send(sockets[1], &frame, 42, 0));
    client.receivePacket(); // Full pool consumes and drops the datagram.
    try std.testing.expectEqual(device.rx_frames.len, harness.published);
    try std.testing.expect(std.c.recv(sockets[0], &frame, frame.len, std.posix.MSG.DONTWAIT) < 0);
    try std.testing.expectEqual(0, counted.allocations);
    try std.testing.expect(!counted.has_induced_failure);
}

test "helper version distinguishes matching, different and malformed replies" {
    try std.testing.expectEqual(HelperStatus.current, classifyVersion(protocol.helper_version));
    var different = protocol.helper_version;
    different[0] = if (different[0] == '0') '1' else '0';
    try std.testing.expectEqual(HelperStatus.mismatch, classifyVersion(different));
    different[0] = 0;
    try std.testing.expectEqual(HelperStatus.unverified, classifyVersion(different));
}

test "helper version exchange uses a query without creating an interface" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var sockets: [2]c_int = undefined;
    try std.testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets),
    );
    defer net.socketClose(sockets[0]);
    defer net.socketClose(sockets[1]);
    try protocol.configure(sockets[0]);
    try protocol.configure(sockets[1]);
    try std.testing.expectEqual(@as(isize, 64), std.c.send(sockets[1], &protocol.helper_version, 64, 0));
    try std.testing.expectEqualSlices(u8, &protocol.helper_version, &try exchangeVersion(sockets[0]));
    var hello: protocol.Hello = undefined;
    try protocol.readExact(sockets[1], std.mem.asBytes(&hello));
    try std.testing.expectEqualSlices(u8, protocol.version_query, &hello.version);
    try std.testing.expect(std.mem.allEqual(u8, &hello.mac, 0));
    try std.testing.expect(std.mem.allEqual(u8, &hello.reserved, 0));
}

test "helper version exchange rejects legacy and truncated replies" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    for ([_]usize{ 0, 12 }) |length| {
        var sockets: [2]c_int = undefined;
        try std.testing.expectEqual(
            @as(c_int, 0),
            std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets),
        );
        defer net.socketClose(sockets[0]);
        defer net.socketClose(sockets[1]);
        try protocol.configure(sockets[0]);
        try std.testing.expectEqual(
            @as(isize, @intCast(length)),
            std.c.send(sockets[1], &protocol.helper_version, length, 0),
        );
        try std.testing.expectEqual(@as(c_int, 0), std.c.shutdown(sockets[1], std.posix.SHUT.WR));
        try std.testing.expectError(error.ProtocolError, exchangeVersion(sockets[0]));
    }
}

test "shared receiveBatch drains multiple datagrams with single batch commit and zero allocations" {
    const virtio_net = @import("../virtio/net.zig");
    const Net = virtio_net.Net;
    const RxReservation = virtio_net.RxReservation;
    const Harness = struct {
        device: *Net,
        reserve_calls: usize = 0,
        commit_calls: usize = 0,
        cancel_calls: usize = 0,
        published: usize = 0,

        fn reserve(self: *@This(), length: usize) ?ReceiveLease {
            const r = self.device.reserveRxFrame(length) orelse return null;
            return .{ .frame = r.bytes, .token = r.storage_index };
        }
        fn commit(self: *@This(), lease: ReceiveLease) void {
            self.device.commitRxFrame(.{ .bytes = lease.frame, .storage_index = @intCast(lease.token) });
            self.published += 1;
        }
        fn cancel(self: *@This(), lease: ReceiveLease) void {
            self.device.cancelRxFrame(.{ .bytes = lease.frame, .storage_index = @intCast(lease.token) });
        }
        fn reserveBatch(self: *@This(), length: usize, out: []ReceiveLease) usize {
            self.reserve_calls += 1;
            var res: [rx_batch_max]RxReservation = undefined;
            const n = self.device.reserveRxBatch(length, res[0..@min(out.len, res.len)]);
            for (0..n) |i| {
                out[i] = .{ .frame = res[i].bytes, .token = res[i].storage_index };
            }
            return n;
        }
        fn commitBatch(self: *@This(), leases: []const ReceiveLease) void {
            self.commit_calls += 1;
            var res: [rx_batch_max]RxReservation = undefined;
            for (leases, 0..) |l, i| {
                res[i] = .{ .bytes = l.frame, .storage_index = @intCast(l.token) };
            }
            _ = self.device.commitRxBatch(res[0..leases.len]);
            self.published += leases.len;
        }
        fn cancelBatch(self: *@This(), leases: []const ReceiveLease) void {
            self.cancel_calls += 1;
            var res: [rx_batch_max]RxReservation = undefined;
            for (leases, 0..) |l, i| {
                res[i] = .{ .bytes = l.frame, .storage_index = @intCast(l.token) };
            }
            self.device.cancelRxBatch(res[0..leases.len]);
        }
    };

    const device = try Net.init(std.testing.allocator);
    defer device.deinit();
    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    device.alloc = counted.allocator();

    var sockets: [2]c_int = undefined;
    try std.testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.DGRAM, 0, &sockets),
    );
    defer for (sockets) |fd| net.socketClose(fd);
    const buffer_bytes: c_int = 256 * 1024;
    try std.testing.expectEqual(
        @as(c_int, 0),
        std.c.setsockopt(
            sockets[1],
            std.posix.SOL.SOCKET,
            std.posix.SO.RCVBUF,
            &buffer_bytes,
            @sizeOf(c_int),
        ),
    );
    try std.testing.expectEqual(
        @as(c_int, 0),
        std.c.setsockopt(
            sockets[0],
            std.posix.SOL.SOCKET,
            std.posix.SO.SNDBUF,
            &buffer_bytes,
            @sizeOf(c_int),
        ),
    );

    var harness = Harness{ .device = device };
    var client = Client{
        .control = -1,
        .packets = sockets[0],
        .mac = .{ 2, 0, 0, 0, 0, 1 },
        .sink = .{
            .reserve = callback.Handler1(Harness, usize, ?ReceiveLease, Harness.reserve).bind(&harness),
            .commit = callback.Handler1(Harness, ReceiveLease, void, Harness.commit).bind(&harness),
            .cancel = callback.Handler1(Harness, ReceiveLease, void, Harness.cancel).bind(&harness),
            .reserve_batch = callback.Handler2(Harness, usize, []ReceiveLease, usize, Harness.reserveBatch).bind(&harness),
            .commit_batch = callback.Handler1(Harness, []const ReceiveLease, void, Harness.commitBatch).bind(&harness),
            .cancel_batch = callback.Handler1(Harness, []const ReceiveLease, void, Harness.cancelBatch).bind(&harness),
        },
    };

    // Enqueue 12 valid frames interleaved with 2 invalid frames (too short & too long).
    var buf = @as([(protocol.frame_bytes_max + 2)]u8, @splat(0));
    for (0..12) |i| {
        if (i == 3) {
            try std.testing.expectEqual(@as(isize, 13), std.c.send(sockets[1], &buf, 13, 0));
        }
        if (i == 7) {
            try std.testing.expectEqual(
                @as(isize, @intCast(buf.len)),
                std.c.send(sockets[1], &buf, buf.len, 0),
            );
        }
        buf[0] = @intCast(i + 1);
        try std.testing.expectEqual(@as(isize, 64), std.c.send(sockets[1], &buf, 64, 0));
    }

    const drained = client.receiveBatch();
    try std.testing.expectEqual(@as(usize, 12), drained);
    try std.testing.expectEqual(@as(usize, 1), harness.reserve_calls);
    try std.testing.expectEqual(@as(usize, 1), harness.commit_calls);
    try std.testing.expectEqual(@as(usize, 1), harness.cancel_calls);
    try std.testing.expectEqual(@as(usize, 12), device.rx_count);
    try std.testing.expectEqual(@as(usize, 0), device.rx_reserved_count);
    for (0..12) |i| {
        try std.testing.expectEqual(@as(u8, @intCast(i + 1)), device.queuedFrame(i)[0]);
    }
    try std.testing.expectEqual(@as(usize, 0), counted.allocations);
}

test "shared send segments oversized HOST_TSO4 IPv4/TCP frames into valid wire MTU frames" {
    var sockets: [2]c_int = undefined;
    try std.testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.DGRAM, 0, &sockets),
    );
    defer for (sockets) |fd| net.socketClose(fd);
    const buffer_bytes: c_int = 256 * 1024;
    try std.testing.expectEqual(
        @as(c_int, 0),
        std.c.setsockopt(
            sockets[1],
            std.posix.SOL.SOCKET,
            std.posix.SO.RCVBUF,
            &buffer_bytes,
            @sizeOf(c_int),
        ),
    );
    try std.testing.expectEqual(
        @as(c_int, 0),
        std.c.setsockopt(
            sockets[0],
            std.posix.SOL.SOCKET,
            std.posix.SO.SNDBUF,
            &buffer_bytes,
            @sizeOf(c_int),
        ),
    );

    const Dummy = struct {
        fn reserve(_: *@This(), _: usize) ?ReceiveLease {
            return null;
        }
        fn commit(_: *@This(), _: ReceiveLease) void {}
        fn cancel(_: *@This(), _: ReceiveLease) void {}
    };
    var dummy = Dummy{};
    const mac = [6]u8{ 2, 1, 2, 3, 4, 5 };
    var client = Client{
        .control = -1,
        .packets = sockets[0],
        .mac = mac,
        .sink = .{
            .reserve = callback.Handler1(Dummy, usize, ?ReceiveLease, Dummy.reserve).bind(&dummy),
            .commit = callback.Handler1(Dummy, ReceiveLease, void, Dummy.commit).bind(&dummy),
            .cancel = callback.Handler1(Dummy, ReceiveLease, void, Dummy.cancel).bind(&dummy),
        },
    };

    // Build a 4000-byte payload IPv4/TCP TSO frame (total 4054 bytes > 1518).
    var tso: [54 + 4000]u8 = @splat(0);
    @memcpy(tso[6..12], &mac);
    std.mem.writeInt(u16, tso[12..14], 0x0800, .big);
    tso[14] = 0x45;
    std.mem.writeInt(u16, tso[16..18], 40 + 4000, .big);
    std.mem.writeInt(u16, tso[18..20], 0x1000, .big); // base IP ID
    tso[22] = 64;
    tso[23] = 6; // TCP
    @memcpy(tso[26..30], &[_]u8{ 192, 168, 64, 9 });
    @memcpy(tso[30..34], &[_]u8{ 93, 184, 216, 34 });
    std.mem.writeInt(u16, tso[34..36], 50000, .big);
    std.mem.writeInt(u16, tso[36..38], 443, .big);
    std.mem.writeInt(u32, tso[38..42], 100_000, .big); // base seq
    tso[46] = 5 << 4;
    tso[47] = 0x99; // CWR | ACK | PSH | FIN
    for (tso[54..], 0..) |*b, i| b.* = @truncate(i *% 13 +% 7);

    client.send(&tso);

    // Source IP must have been observed.
    try std.testing.expectEqual(@as(u32, 0xc0a84009), client.ipv4.load(.acquire));

    // Expect 3 segments: 1460 + 1460 + 1080 = 4000 bytes.
    const expected_payloads = [_]usize{ 1460, 1460, 1080 };
    var rx_buf: [protocol.frame_bytes_max]u8 = undefined;
    var reassembled: [4000]u8 = undefined;
    var off: usize = 0;

    for (expected_payloads, 0..) |exp_len, idx| {
        const n = std.c.recv(sockets[1], &rx_buf, rx_buf.len, std.posix.MSG.DONTWAIT);
        try std.testing.expectEqual(@as(isize, @intCast(54 + exp_len)), n);
        const seg = rx_buf[0..@intCast(n)];
        try std.testing.expectEqual(@as(u16, 0), checksumOnesComplement(seg[14..34], 0));
        try std.testing.expectEqual(
            @as(u16, 0),
            tcpV4Checksum(seg[26..30].*, seg[30..34].*, seg[34..]),
        );
        try std.testing.expectEqual(
            @as(u16, 0x1000) +% @as(u16, @intCast(idx)),
            std.mem.readInt(u16, seg[18..20], .big),
        );
        try std.testing.expectEqual(
            @as(u32, 100_000) +% @as(u32, @intCast(off)),
            std.mem.readInt(u32, seg[38..42], .big),
        );
        const flags = seg[47];
        // CWR only on first segment; PSH|FIN only on final segment.
        try std.testing.expectEqual(idx == 0, (flags & 0x80) != 0);
        try std.testing.expectEqual(idx == 2, (flags & 0x09) == 0x09);
        @memcpy(reassembled[off..][0..exp_len], seg[54..]);
        off += exp_len;
    }
    try std.testing.expectEqualSlices(u8, tso[54..], &reassembled);
    // No extra datagrams left on socket.
    try std.testing.expect(std.c.recv(sockets[1], &rx_buf, rx_buf.len, std.posix.MSG.DONTWAIT) < 0);
}

test "shared send segments 1515..1518B non-VLAN IPv4/TCP frames into wire MTU frames" {
    var sockets: [2]c_int = undefined;
    try std.testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.DGRAM, 0, &sockets),
    );
    defer for (sockets) |fd| net.socketClose(fd);

    const Dummy = struct {
        fn reserve(_: *@This(), _: usize) ?ReceiveLease {
            return null;
        }
        fn commit(_: *@This(), _: ReceiveLease) void {}
        fn cancel(_: *@This(), _: ReceiveLease) void {}
    };
    var dummy = Dummy{};
    const mac = [6]u8{ 2, 1, 2, 3, 4, 5 };
    var client = Client{
        .control = -1,
        .packets = sockets[0],
        .mac = mac,
        .sink = .{
            .reserve = callback.Handler1(Dummy, usize, ?ReceiveLease, Dummy.reserve).bind(&dummy),
            .commit = callback.Handler1(Dummy, ReceiveLease, void, Dummy.commit).bind(&dummy),
            .cancel = callback.Handler1(Dummy, ReceiveLease, void, Dummy.cancel).bind(&dummy),
        },
    };

    // Build a 1516-byte untagged IPv4/TCP frame (54B headers + 1462B payload).
    var tso: [54 + 1462]u8 = @splat(0);
    @memcpy(tso[6..12], &mac);
    std.mem.writeInt(u16, tso[12..14], 0x0800, .big);
    tso[14] = 0x45;
    std.mem.writeInt(u16, tso[16..18], 40 + 1462, .big);
    std.mem.writeInt(u16, tso[18..20], 0x2000, .big);
    tso[22] = 64;
    tso[23] = 6;
    @memcpy(tso[26..30], &[_]u8{ 192, 168, 64, 11 });
    @memcpy(tso[30..34], &[_]u8{ 93, 184, 216, 34 });
    std.mem.writeInt(u16, tso[34..36], 51000, .big);
    std.mem.writeInt(u16, tso[36..38], 443, .big);
    std.mem.writeInt(u32, tso[38..42], 50_000, .big);
    tso[46] = 5 << 4;
    tso[47] = 0x18; // PSH | ACK
    for (tso[54..], 0..) |*b, i| b.* = @truncate(i *% 29 +% 3);

    client.send(&tso);

    var rx_buf: [protocol.frame_bytes_max]u8 = undefined;
    var reassembled: [1462]u8 = undefined;
    var off: usize = 0;
    for ([_]usize{ 1460, 2 }) |exp_len| {
        const n = std.c.recv(sockets[1], &rx_buf, rx_buf.len, std.posix.MSG.DONTWAIT);
        try std.testing.expectEqual(@as(isize, @intCast(54 + exp_len)), n);
        const seg = rx_buf[0..@intCast(n)];
        try std.testing.expect(seg.len <= 1514);
        try std.testing.expectEqual(@as(u16, 0), checksumOnesComplement(seg[14..34], 0));
        try std.testing.expectEqual(
            @as(u16, 0),
            tcpV4Checksum(seg[26..30].*, seg[30..34].*, seg[34..]),
        );
        @memcpy(reassembled[off..][0..exp_len], seg[54..]);
        off += exp_len;
    }
    try std.testing.expectEqualSlices(u8, tso[54..], &reassembled);
    try std.testing.expect(std.c.recv(sockets[1], &rx_buf, rx_buf.len, std.posix.MSG.DONTWAIT) < 0);
}

test "shared send segments 802.1Q VLAN GSO_TCPV4 frames into <=1518B wire frames" {
    var sockets: [2]c_int = undefined;
    try std.testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.DGRAM, 0, &sockets),
    );
    defer for (sockets) |fd| net.socketClose(fd);

    const Dummy = struct {
        fn reserve(_: *@This(), _: usize) ?ReceiveLease {
            return null;
        }
        fn commit(_: *@This(), _: ReceiveLease) void {}
        fn cancel(_: *@This(), _: ReceiveLease) void {}
    };
    var dummy = Dummy{};
    const mac = [6]u8{ 2, 1, 2, 3, 4, 5 };
    var client = Client{
        .control = -1,
        .packets = sockets[0],
        .mac = mac,
        .sink = .{
            .reserve = callback.Handler1(Dummy, usize, ?ReceiveLease, Dummy.reserve).bind(&dummy),
            .commit = callback.Handler1(Dummy, ReceiveLease, void, Dummy.commit).bind(&dummy),
            .cancel = callback.Handler1(Dummy, ReceiveLease, void, Dummy.cancel).bind(&dummy),
        },
    };

    // 2058B 802.1Q VLAN IPv4/TCP TSO frame (18B VLAN L2 + 40B IPv4/TCP + 2000B payload).
    var tso: [58 + 2000]u8 = @splat(0);
    @memcpy(tso[6..12], &mac);
    std.mem.writeInt(u16, tso[12..14], 0x8100, .big);
    std.mem.writeInt(u16, tso[14..16], 77, .big); // VLAN ID 77
    std.mem.writeInt(u16, tso[16..18], 0x0800, .big);
    tso[18] = 0x45;
    std.mem.writeInt(u16, tso[20..22], 40 + 2000, .big);
    std.mem.writeInt(u16, tso[22..24], 0x5000, .big);
    tso[26] = 64;
    tso[27] = 6;
    @memcpy(tso[30..34], &[_]u8{ 192, 168, 64, 15 });
    @memcpy(tso[34..38], &[_]u8{ 93, 184, 216, 34 });
    std.mem.writeInt(u16, tso[38..40], 52000, .big);
    std.mem.writeInt(u16, tso[40..42], 443, .big);
    std.mem.writeInt(u32, tso[42..46], 70_000, .big);
    tso[50] = 5 << 4;
    tso[51] = 0x18; // PSH | ACK
    for (tso[58..], 0..) |*b, i| b.* = @truncate(i *% 31 +% 5);

    client.send(&tso);
    try std.testing.expectEqual(@as(u32, 0xc0a8400f), client.ipv4.load(.acquire));

    var rx_buf: [protocol.frame_bytes_max]u8 = undefined;
    var reassembled: [2000]u8 = undefined;
    var off: usize = 0;
    for ([_]usize{ 1460, 540 }, 0..) |exp_len, idx| {
        const n = std.c.recv(sockets[1], &rx_buf, rx_buf.len, std.posix.MSG.DONTWAIT);
        try std.testing.expectEqual(@as(isize, @intCast(58 + exp_len)), n);
        const seg = rx_buf[0..@intCast(n)];
        try std.testing.expectEqual(@as(u16, 0x8100), std.mem.readInt(u16, seg[12..14], .big));
        try std.testing.expectEqual(@as(u16, 77), std.mem.readInt(u16, seg[14..16], .big));
        try std.testing.expectEqual(@as(u16, 0x0800), std.mem.readInt(u16, seg[16..18], .big));
        try std.testing.expectEqual(@as(u16, 0), checksumOnesComplement(seg[18..38], 0));
        try std.testing.expectEqual(
            @as(u16, 0),
            tcpV4Checksum(seg[30..34].*, seg[34..38].*, seg[38..]),
        );
        try std.testing.expectEqual(
            @as(u16, 0x5000) +% @as(u16, @intCast(idx)),
            std.mem.readInt(u16, seg[22..24], .big),
        );
        @memcpy(reassembled[off..][0..exp_len], seg[58..]);
        off += exp_len;
    }
    try std.testing.expectEqualSlices(u8, tso[58..], &reassembled);
    try std.testing.expect(std.c.recv(sockets[1], &rx_buf, rx_buf.len, std.posix.MSG.DONTWAIT) < 0);
}
