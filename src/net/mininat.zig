//! Built-in NAT responder (slirp-style addressing, no root required).
//!
//! Answers ARP, DHCP, and ICMP echo locally, and forwards UDP/TCP through
//! unprivileged host sockets.
//!
//!   guest:   10.0.2.15
//!   gateway: 10.0.2.2 (this responder)
//!   dns:     1.1.1.1 (advertised; UDP forwarded to the real resolver)
//!
//! TCP is a minimal user-mode proxy: guest SYN opens a host socket, we
//! track sequence numbers and relay bytes both ways with proper ACKs.

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("../quirks.zig").inlineAssert;
const callback_binding = @import("../callback.zig");
const net_compat = @import("../compat/net.zig");
const global = @import("../global.zig");

const log = std.log.scoped(.mininat);
const file_descriptor_limit_min: std.c.rlim_t = 4096;
const listener_backlog: c_uint = 128;
const unix_path_bytes_max = @sizeOf(@FieldType(std.posix.sockaddr.un, "path"));

/// Wall-clock seconds since epoch, for flow idle-timeout bookkeeping.
/// zig 0.16 removed std.time.timestamp() in favor of the Io.Clock
/// abstraction; this is a thin wrapper since we just need coarse,
/// relative "how long has this flow been idle" comparisons.
fn nowSeconds() i64 {
    const ns = std.Io.Clock.real.now(global.io()).nanoseconds;
    return @intCast(@divTrunc(ns, std.time.ns_per_s));
}

/// Monotonic-ish nanoseconds for retransmit-timer bookkeeping. Only used
/// for relative deadline comparisons within a single flow.
fn nowNanos() i64 {
    return @intCast(std.Io.Clock.real.now(global.io()).nanoseconds);
}

pub const GUEST_IP = [4]u8{ 10, 0, 2, 15 };
pub const GATEWAY_IP = [4]u8{ 10, 0, 2, 2 };
pub const DNS_IP = [4]u8{ 1, 1, 1, 1 };
pub const NETMASK = [4]u8{ 255, 255, 255, 0 };
pub const GUEST_MAC = [6]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 };
pub const GATEWAY_MAC = [6]u8{ 0x52, 0x55, 0x0a, 0x00, 0x02, 0x02 };

/// Host-forwarded connections need synthetic source tuples from a range the
/// guest cannot reach on the public Internet. Cycling the source port on one
/// address exhausts the 16,384-port ephemeral range in under a second and
/// collides with Linux TIME_WAIT under HTTP load. RFC 2544 reserves this /15
/// for benchmarking, giving the proxy over two billion distinct tuples.
const INBOUND_IP_FIRST: u32 = 0xC6120001; // 198.18.0.1
const INBOUND_IP_LAST: u32 = 0xC613FFFE; // 198.19.255.254

const ETH_HDR = 14;
const ETHERTYPE_IP: u16 = 0x0800;
const ETHERTYPE_ARP: u16 = 0x0806;

/// Exclusive frame storage borrowed from a reply sink until commit.
pub const ReplyLease = struct {
    frame: []u8,
    token: usize,
};

/// Reply sink: frames the responder wants delivered to the guest.
pub const Reply = callback_binding.Binding1([]const u8, void);
pub const ReplyReserve = callback_binding.Binding1(usize, ?ReplyLease);
pub const ReplyCommit = callback_binding.Binding1(ReplyLease, void);
pub const RxReady = callback_binding.Binding0(bool);
pub const GsoReady = callback_binding.Binding0(bool);

const UdpKey = struct {
    guest_port: u16,
    remote_ip: [4]u8,
    remote_port: u16,
};

const slot_none: u16 = std.math.maxInt(u16);

const UdpFlow = struct {
    socket: std.posix.socket_t,
    slot: u16 = slot_none,
    last_used: i64,
};

const IcmpKey = struct {
    remote_ip: [4]u8,
    /// Guest-chosen ICMP echo identifier (ping's pid-derived id).
    id: u16,
};

/// A forwarded ICMP echo "flow": one unprivileged DGRAM ICMP socket per
/// (remote host, guest id). last_seq lets us stamp the guest's sequence
/// number back onto whatever the kernel/remote host actually returns.
const IcmpFlow = struct {
    socket: std.posix.socket_t,
    last_seq: u16 = 0,
    slot: u16 = slot_none,
    last_used: i64,
};

const TcpKey = struct {
    guest_port: u16,
    remote_ip: [4]u8,
    remote_port: u16,
};

const TcpState = enum {
    /// Outbound: host connect() in flight; SYN-ACK goes to the guest when
    /// it completes.
    connecting,
    /// Inbound (port forward): our synthetic SYN was sent to the guest;
    /// waiting for its SYN-ACK.
    syn_to_guest,
    established,
    fin_wait,
    closed,
};

/// A host→guest port forward rule.
pub const Forward = extern struct {
    host_port: u16,
    guest_port: u16,
    allow_lan: bool = false,
    /// Reuse a previously allocated port when possible, otherwise bind port zero.
    automatic: bool = false,
};

/// A listening host socket for one forward rule.
const Listener = struct {
    socket: std.posix.socket_t,
    guest_port: u16,
    host_port: u16,
    unix_path: ?[]const u8 = null,
};

/// Max host→guest bytes buffered unacked per flow — caps the sliding send
/// window. With RFC 7323 TCP Window Scaling negotiated, guests can advertise
/// windows well beyond 64 KiB; 256 KiB sustains high-throughput bulk flows
/// without stalling on every 64 KiB RTT.
const SND_BUF_MAX: usize = 256 * 1024;
/// Guest window assumed before its first ACK arrives (unscaled 16-bit cap).
const DEFAULT_SND_WND: u32 = 65535;
/// Our advertised TCP Window Scale shift (0xFFFF << 4 ≈ 1 MiB receive window).
const OUR_WSCALE: u4 = 4;
/// Initial host→guest retransmit timeout and its exponential-backoff ceiling.
const INITIAL_RTO_NS: i64 = 250 * std.time.ns_per_ms;
const MAX_RTO_NS: i64 = 4 * std.time.ns_per_s;
/// A host request normally follows a guest HTTP response immediately, so its
/// ACK can ride on that request. Bound the delay for quiet and one-way flows.
const DELAYED_ACK_NS: i64 = 10 * std.time.ns_per_ms;
/// Max bytes read from one host TCP socket per poll iteration.
const TCP_RECV_BATCH_MAX: usize = 64 * 1024;
/// Max frames drained per UDP/ICMP ready event before yielding to other flows.
const DGRAM_DRAIN_MAX: usize = 32;
/// Poll work is iterative; reserve stack space for the 64 KiB recv batch.
const stack_size_bytes: usize = 1024 * 1024;

const PollKind = enum(u4) {
    wake = 0,
    ingress = 1,
    listener = 2,
    udp = 3,
    icmp = 4,
    tcp = 5,
};

const PollTag = packed struct(u64) {
    kind: PollKind,
    slot: u12,
    gen: u32,
    _unused: u16 = 0,
};

const ReadyEvent = struct {
    tag: PollTag,
    readable: bool = false,
    writable: bool = false,
    eof: bool = false,
    err: bool = false,
};

fn SlotTable(comptime Key: type, comptime cap: usize) type {
    return struct {
        const Self = @This();
        const Entry = struct {
            key: Key = undefined,
            generation: u32 = 0,
            occupied: bool = false,
        };
        entries: [cap]Entry = @splat(.{}),
        free_stack: [cap]u16 = initFree(),
        free_count: u16 = cap,
        next_gen: u32 = 1,

        fn initFree() [cap]u16 {
            var stack: [cap]u16 = undefined;
            for (&stack, 0..) |*slot, i| slot.* = @intCast(cap - 1 - i);
            return stack;
        }

        fn allocSlot(self: *Self, key: Key) ?struct { slot: u16, gen: u32 } {
            if (self.free_count == 0) return null;
            self.free_count -= 1;
            const slot = self.free_stack[self.free_count];
            const gen = self.next_gen;
            self.next_gen +%= 1;
            if (self.next_gen == 0) self.next_gen = 1;
            self.entries[slot] = .{ .key = key, .generation = gen, .occupied = true };
            return .{ .slot = slot, .gen = gen };
        }

        fn releaseSlot(self: *Self, slot: u16) void {
            if (slot >= cap or !self.entries[slot].occupied) return;
            self.entries[slot].occupied = false;
            self.entries[slot].generation +%= 1;
            self.free_stack[self.free_count] = slot;
            self.free_count += 1;
        }

        fn genAt(self: *const Self, slot: u16) u32 {
            if (slot >= cap or !self.entries[slot].occupied) return 0;
            return self.entries[slot].generation;
        }

        fn lookup(self: *const Self, slot: u16, gen: u32) ?Key {
            if (slot >= cap) return null;
            const entry = self.entries[slot];
            if (!entry.occupied or entry.generation != gen) return null;
            return entry.key;
        }

        fn reset(self: *Self) void {
            self.* = .{};
        }
    };
}

/// Fixed-capacity indexed binary min-heap for active TCP retransmit / delayed-ACK
/// deadlines. Enables O(1) earliest-deadline queries in `computeWaitTimeoutMs()`
/// and O(log T) timer arm/update/cancel with zero heap allocations.
fn TcpTimerHeap(comptime cap: usize) type {
    comptime assert(cap <= 256);
    return struct {
        const Self = @This();

        deadlines: [cap]i64 = @splat(0),
        keys: [cap]TcpKey = undefined,
        heap: [cap]u8 = undefined,
        pos: [cap]u8 = @splat(0),
        free_stack: [cap]u8 = initFree(),
        len: u16 = 0,
        free_count: u16 = cap,

        fn initFree() [cap]u8 {
            var stack: [cap]u8 = undefined;
            for (&stack, 0..) |*slot, i| slot.* = @intCast(cap - 1 - i);
            return stack;
        }

        fn reset(self: *Self) void {
            self.* = .{};
        }

        fn peekMinNs(self: *const Self) i64 {
            if (self.len == 0) return 0;
            return self.deadlines[self.heap[0]];
        }

        fn peekMinKey(self: *const Self) ?TcpKey {
            if (self.len == 0) return null;
            return self.keys[self.heap[0]];
        }

        fn upsert(self: *Self, timer_id: *u16, key: TcpKey, deadline_ns: i64) void {
            if (deadline_ns <= 0) {
                self.remove(timer_id);
                return;
            }
            if (timer_id.* == slot_none) {
                if (self.free_count == 0 or self.len >= cap) return;
                self.free_count -= 1;
                const id: u8 = self.free_stack[self.free_count];
                timer_id.* = id;
                self.keys[id] = key;
                self.deadlines[id] = deadline_ns;
                const idx = self.len;
                self.len += 1;
                self.heap[idx] = id;
                self.pos[id] = @intCast(idx);
                self.siftUp(idx);
                return;
            }
            const id: u8 = @intCast(timer_id.*);
            if (id >= cap) return;
            const idx: u16 = self.pos[id];
            if (idx >= self.len or self.heap[idx] != id) return;
            self.keys[id] = key;
            const old = self.deadlines[id];
            self.deadlines[id] = deadline_ns;
            if (deadline_ns < old) {
                self.siftUp(idx);
            } else if (deadline_ns > old) {
                self.siftDown(idx);
            }
        }

        fn remove(self: *Self, timer_id: *u16) void {
            const raw_id = timer_id.*;
            if (raw_id == slot_none or raw_id >= cap) return;
            const id: u8 = @intCast(raw_id);
            timer_id.* = slot_none;
            const idx: u16 = self.pos[id];
            if (idx >= self.len or self.heap[idx] != id) return;
            self.deadlines[id] = 0;
            self.free_stack[self.free_count] = id;
            self.free_count += 1;

            self.len -= 1;
            if (idx == self.len) return;
            const moved_id = self.heap[self.len];
            self.heap[idx] = moved_id;
            self.pos[moved_id] = @intCast(idx);
            self.siftUp(idx);
            self.siftDown(self.pos[moved_id]);
        }

        fn siftUp(self: *Self, start: u16) void {
            var idx = start;
            while (idx > 0) {
                const parent = (idx - 1) / 2;
                if (self.deadlines[self.heap[idx]] >= self.deadlines[self.heap[parent]]) break;
                self.swap(idx, parent);
                idx = parent;
            }
        }

        fn siftDown(self: *Self, start: u16) void {
            var idx = start;
            while (true) {
                const left = idx * 2 + 1;
                if (left >= self.len) break;
                const right = left + 1;
                var smallest = left;
                if (right < self.len and
                    self.deadlines[self.heap[right]] < self.deadlines[self.heap[left]])
                {
                    smallest = right;
                }
                if (self.deadlines[self.heap[idx]] <= self.deadlines[self.heap[smallest]]) break;
                self.swap(idx, smallest);
                idx = smallest;
            }
        }

        fn swap(self: *Self, a: u16, b: u16) void {
            const tmp = self.heap[a];
            self.heap[a] = self.heap[b];
            self.heap[b] = tmp;
            self.pos[self.heap[a]] = @intCast(a);
            self.pos[self.heap[b]] = @intCast(b);
        }
    };
}

/// O(ready) socket reactor backed by kqueue (Darwin) or epoll (Linux).
const EventPoller = struct {
    fd: std.posix.fd_t = -1,

    fn isOpen(self: *const EventPoller) bool {
        return self.fd >= 0;
    }

    fn init() error{Unexpected}!EventPoller {
        if (comptime builtin.os.tag == .macos) {
            const fd = std.c.kqueue();
            if (fd < 0) return error.Unexpected;
            _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
            return .{ .fd = fd };
        } else if (comptime builtin.os.tag == .linux) {
            const rc = std.os.linux.epoll_create1(std.os.linux.EPOLL.CLOEXEC);
            const signed: isize = @bitCast(rc);
            if (signed < 0) return error.Unexpected;
            return .{ .fd = @intCast(signed) };
        } else {
            return .{ .fd = -1 };
        }
    }

    fn deinit(self: *EventPoller) void {
        if (self.fd >= 0) {
            net_compat.socketClose(self.fd);
            self.fd = -1;
        }
    }

    fn set(
        self: *const EventPoller,
        target_fd: std.posix.fd_t,
        tag: PollTag,
        want_read: bool,
        want_write: bool,
        prev_read: bool,
        prev_write: bool,
    ) void {
        if (self.fd < 0 or target_fd < 0) return;
        if (want_read == prev_read and want_write == prev_write) return;
        const udata: u64 = @bitCast(tag);
        if (comptime builtin.os.tag == .macos) {
            var changes: [2]std.c.Kevent = undefined;
            var count: usize = 0;
            if (want_read != prev_read) {
                changes[count] = .{
                    .ident = @intCast(target_fd),
                    .filter = std.c.EVFILT.READ,
                    .flags = if (want_read) std.c.EV.ADD | std.c.EV.ENABLE else std.c.EV.DELETE,
                    .fflags = 0,
                    .data = 0,
                    .udata = @intCast(udata),
                };
                count += 1;
            }
            if (want_write != prev_write) {
                changes[count] = .{
                    .ident = @intCast(target_fd),
                    .filter = std.c.EVFILT.WRITE,
                    .flags = if (want_write) std.c.EV.ADD | std.c.EV.ENABLE else std.c.EV.DELETE,
                    .fflags = 0,
                    .data = 0,
                    .udata = @intCast(udata),
                };
                count += 1;
            }
            if (count == 0) return;
            var empty: [1]std.c.Kevent = undefined;
            _ = std.c.kevent(self.fd, &changes, @intCast(count), &empty, 0, null);
        } else if (comptime builtin.os.tag == .linux) {
            const prev_any = prev_read or prev_write;
            const want_any = want_read or want_write;
            if (!want_any) {
                if (prev_any) {
                    _ = std.os.linux.epoll_ctl(self.fd, std.os.linux.EPOLL.CTL_DEL, target_fd, null);
                }
                return;
            }
            var ev = std.os.linux.epoll_event{
                .events = (if (want_read) @as(u32, std.os.linux.EPOLL.IN) else 0) |
                    (if (want_write) @as(u32, std.os.linux.EPOLL.OUT) else 0),
                .data = .{ .u64 = udata },
            };
            const op: u32 = if (prev_any) std.os.linux.EPOLL.CTL_MOD else std.os.linux.EPOLL.CTL_ADD;
            _ = std.os.linux.epoll_ctl(self.fd, op, target_fd, &ev);
        }
    }

    fn wait(self: *const EventPoller, out: []ReadyEvent, timeout_ms: i32) usize {
        if (self.fd < 0 or out.len == 0) return 0;
        if (comptime builtin.os.tag == .macos) {
            var raw: [64]std.c.Kevent = undefined;
            const cap = @min(out.len, raw.len);
            var ts: std.c.timespec = undefined;
            const ts_ptr: ?*const std.c.timespec = if (timeout_ms < 0) null else blk: {
                ts = .{
                    .sec = @divTrunc(timeout_ms, 1000),
                    .nsec = @as(isize, @rem(timeout_ms, 1000)) * 1_000_000,
                };
                break :blk &ts;
            };
            var empty: [1]std.c.Kevent = undefined;
            const rc = std.c.kevent(self.fd, &empty, 0, &raw, @intCast(cap), ts_ptr);
            if (rc <= 0) return 0;
            const n: usize = @intCast(rc);
            for (raw[0..n], out[0..n]) |ev, *dst| {
                dst.* = .{
                    .tag = @bitCast(@as(u64, ev.udata)),
                    .readable = ev.filter == std.c.EVFILT.READ,
                    .writable = ev.filter == std.c.EVFILT.WRITE,
                    .eof = (ev.flags & std.c.EV.EOF) != 0,
                    .err = (ev.flags & std.c.EV.ERROR) != 0,
                };
            }
            return n;
        } else if (comptime builtin.os.tag == .linux) {
            var raw: [64]std.os.linux.epoll_event = undefined;
            const cap = @min(out.len, raw.len);
            const rc = std.os.linux.epoll_wait(self.fd, &raw, @intCast(cap), timeout_ms);
            const signed: isize = @bitCast(rc);
            if (signed <= 0) return 0;
            const n: usize = @intCast(signed);
            for (raw[0..n], out[0..n]) |ev, *dst| {
                const hup_or_err = (ev.events & (std.os.linux.EPOLL.HUP | std.os.linux.EPOLL.ERR)) != 0;
                dst.* = .{
                    .tag = @bitCast(ev.data.u64),
                    .readable = (ev.events & std.os.linux.EPOLL.IN) != 0 or hup_or_err,
                    .writable = (ev.events & std.os.linux.EPOLL.OUT) != 0 or hup_or_err,
                    .eof = (ev.events & std.os.linux.EPOLL.HUP) != 0,
                    .err = (ev.events & std.os.linux.EPOLL.ERR) != 0,
                };
            }
            return n;
        } else {
            return 0;
        }
    }
};

const TcpSendBuffer = struct {
    storage: []u8 = &.{},
    head: u32 = 0,
    len: usize = 0,
    pool_index: ?u16 = null,

    const Prefix = struct {
        first: []const u8,
        second: []const u8,
    };

    fn init(alloc: std.mem.Allocator) std.mem.Allocator.Error!TcpSendBuffer {
        const storage = try alloc.alloc(u8, SND_BUF_MAX);
        assert(storage.len == SND_BUF_MAX);
        assert(storage.len > 0);
        return .{ .storage = storage };
    }

    fn deinit(self: *TcpSendBuffer, alloc: std.mem.Allocator) void {
        assert(self.head < self.storage.len or self.storage.len == 0);
        assert(self.len <= self.storage.len);
        assert(self.pool_index == null);
        if (self.storage.len > 0) alloc.free(self.storage);
        self.* = .{};
    }

    fn initPooled(storage: []u8, pool_index: u16) TcpSendBuffer {
        assert(storage.len == SND_BUF_MAX);
        assert(pool_index < MiniNat.TCP_FLOW_MAX);
        return .{ .storage = storage, .pool_index = pool_index };
    }

    fn append(self: *TcpSendBuffer, data: []const u8) bool {
        assert(self.storage.len == SND_BUF_MAX);
        assert(self.len <= self.storage.len);
        if (data.len > self.storage.len - self.len) return false;
        const tail = (@as(usize, self.head) + self.len) % self.storage.len;
        const first_len = @min(data.len, self.storage.len - tail);
        @memcpy(self.storage[tail..][0..first_len], data[0..first_len]);
        @memcpy(self.storage[0 .. data.len - first_len], data[first_len..]);
        self.len += data.len;
        return true;
    }

    fn consume(self: *TcpSendBuffer, count: usize) void {
        assert(count <= self.len);
        assert(self.storage.len == SND_BUF_MAX);
        self.len -= count;
        if (self.len == 0) {
            self.head = 0;
        } else {
            self.head = @intCast((@as(usize, self.head) + count) % self.storage.len);
        }
    }

    fn prefixParts(self: *const TcpSendBuffer, max_len: usize) Prefix {
        assert(max_len > 0);
        assert(self.len <= self.storage.len);
        const head: usize = self.head;
        const prefix_len = @min(self.len, max_len);
        const first_len = @min(prefix_len, self.storage.len - head);
        return .{
            .first = self.storage[head..][0..first_len],
            .second = self.storage[0 .. prefix_len - first_len],
        };
    }
};

const TcpFlowFlags = packed struct(u8) {
    /// The host socket hit EOF; drain snd_buf, then FIN.
    host_eof: bool = false,
    /// The guest sent its own FIN after finishing any response data.
    guest_eof: bool = false,
    /// A host EOF has been translated into a guest-facing FIN.
    fin_sent: bool = false,
    /// One guest payload segment is waiting for a piggybacked ACK.
    ack_pending: bool = false,
    /// RFC 7323 window scaling negotiated on this connection.
    wscale_negotiated: bool = false,
    /// Socket currently registered for read events in the kernel reactor.
    poll_read: bool = false,
    /// Socket currently registered for write events in the kernel reactor.
    poll_write: bool = false,
    _padding: u1 = 0,
};

/// A forwarded TCP connection (guest ↔ host socket).
const TcpFlow = struct {
    socket: std.posix.socket_t,
    state: TcpState,
    /// Guest's RFC 7323 window scale shift (0..14).
    snd_wscale: u4 = 0,
    /// Reactor slot index (slot_none until registered).
    slot: u16 = slot_none,
    /// Timer heap slot index (slot_none when neither rt nor ack timer is armed).
    timer_id: u16 = slot_none,
    /// Our (gateway-side) next sequence to send to the guest.
    snd_nxt: u32,
    /// Oldest unacknowledged byte we've sent to the guest. Bytes in
    /// [snd_una, snd_nxt) live in snd_buf awaiting the guest's ACK; this
    /// is what makes host→guest delivery reliable (retransmittable).
    snd_una: u32 = 0,
    /// Guest's advertised receive window (bytes, scaled by snd_wscale).
    snd_wnd: u32 = DEFAULT_SND_WND,
    /// Unacked host→guest payload = the bytes [snd_una, snd_nxt). Kept so
    /// a lost segment can be retransmitted (the source bytes are already
    /// gone from the host socket by the time we send them).
    snd_buf: TcpSendBuffer = .{},
    /// Absolute nanosecond deadline for retransmitting the oldest unacked
    /// segment; 0 = no data outstanding / timer disarmed.
    rt_deadline_ns: i64 = 0,
    /// Current retransmit timeout (ns), doubled on each timeout, reset on
    /// forward progress.
    rto_ns: i64 = INITIAL_RTO_NS,
    /// Duplicate-ACK counter for fast retransmit.
    dup_acks: u8 = 0,
    /// Fallback deadline for a delayed guest-payload ACK.
    ack_deadline_ns: i64 = 0,
    /// Deferring FIN until buffered data is acknowledged prevents tail
    /// loss while preserving HTTP-upgrade half-close semantics.
    flags: TcpFlowFlags = .{},
    /// Next sequence we expect from the guest = bytes acked to it.
    rcv_nxt: u32,
    last_used: i64,

    fn deinit(self: *TcpFlow, alloc: std.mem.Allocator) void {
        self.snd_buf.deinit(alloc);
    }
};

pub const MiniNat = struct {
    reply: Reply,
    reply_reserve: ?ReplyReserve = null,
    reply_commit: ?ReplyCommit = null,
    /// Optional once-per-batch notification callback invoked after a poll
    /// pass finishes emitting frames. When set alongside a non-kicking
    /// commit callback, reduces guest vCPU exits to one per poll batch.
    batch_notify: ?callback_binding.Binding0(void) = null,
    inbound_activity: ?callback_binding.Binding0(void) = null,
    ingress_socket: ?std.posix.socket_t = null,

    alloc: std.mem.Allocator,
    udp_flows: std.AutoHashMap(UdpKey, UdpFlow),
    tcp_flows: std.AutoHashMap(TcpKey, TcpFlow),
    icmp_flows: std.AutoHashMap(IcmpKey, IcmpFlow),
    flows_mutex: std.Io.Mutex = .init,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    poll_thread: ?std.Thread = null,
    wake_pipe: net_compat.WakePipe = .{},
    reactor: EventPoller = .{},
    poll_fds: []std.posix.pollfd = &.{},

    /// O(1) slot tables mapping reactor tags back to active flow keys.
    udp_slots: SlotTable(UdpKey, UDP_FLOW_MAX) = .{},
    tcp_slots: SlotTable(TcpKey, TCP_FLOW_MAX) = .{},
    icmp_slots: SlotTable(IcmpKey, ICMP_FLOW_MAX) = .{},

    /// True while TCP socket reads are disarmed due to guest RX backpressure.
    rx_paused: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Absolute deadline (ns) the poll thread is currently sleeping until
    /// (0 = indefinite wait without timer).
    poll_deadline_ns: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    /// Earliest known TCP retransmit or delayed-ACK timer (0 = none).
    earliest_tcp_timer_ns: i64 = 0,
    /// Conservative earliest idle expiry across active UDP, ICMP, and non-exempt
    /// TCP flows (epoch seconds, 0 = none). Maintained in O(1) on flow insert
    /// and tightened on idle sweeps so `computeWaitTimeoutMs()` never scans maps.
    next_idle_deadline_s: i64 = 0,
    /// Indexed min-heap of active TCP retransmit / delayed-ACK deadlines.
    tcp_timers: TcpTimerHeap(TCP_FLOW_MAX) = .{},
    /// Emit multi-MSS TCP GSO super-segments (up to 64 KiB) when enabled and
    /// permitted by `gso_ready` (when wired).
    gso_enabled: bool = false,
    gso_ready: ?GsoReady = null,

    /// Back-pressure: returns true while the guest RX side has headroom.
    /// The pump stops pulling from host sockets when this is false, so a
    /// bulk download can't overrun the guest queue and drop segments
    /// (which, with no retransmit, would stall the connection). Data
    /// waits in the host socket buffer; the host kernel's TCP window then
    /// throttles the real sender.
    rx_ready: ?RxReady = null,

    /// Host→guest port-forward listeners. Populated by addForward()
    /// BEFORE start(); immutable afterwards (pollLoop reads unlocked).
    listeners: std.ArrayListUnmanaged(Listener) = .empty,
    /// One startup allocation divided into fixed per-flow retransmit buffers.
    tcp_send_pool: []u8 = &.{},
    tcp_send_free: [TCP_FLOW_MAX]u16 = undefined,
    tcp_send_free_count: u16 = 0,
    /// Synthetic source-tuple allocator for inbound flows.
    next_inbound_ip: u32 = INBOUND_IP_FIRST,
    next_inbound_port: u16 = 49152,

    pub const UDP_FLOW_MAX: usize = 256;
    pub const UDP_IDLE_TIMEOUT_S: i64 = 60;
    pub const TCP_FLOW_MAX: usize = 256;
    pub const TCP_IDLE_TIMEOUT_S: i64 = 300;
    pub const ICMP_FLOW_MAX: usize = 256;
    pub const ICMP_IDLE_TIMEOUT_S: i64 = 60;
    /// Standard segment payload size (MSS).
    pub const TCP_MSS: usize = 1400;
    /// Maximum GSO TCP payload emitted in one super-segment when GSO is enabled.
    pub const TCP_GSO_MAX_PAYLOAD: usize = 65535 - 40;

    pub fn init(alloc: std.mem.Allocator, reply: Reply) MiniNat {
        return .{
            .reply = reply,
            .alloc = alloc,
            .udp_flows = std.AutoHashMap(UdpKey, UdpFlow).init(alloc),
            .tcp_flows = std.AutoHashMap(TcpKey, TcpFlow).init(alloc),
            .icmp_flows = std.AutoHashMap(IcmpKey, IcmpFlow).init(alloc),
        };
    }

    pub fn setReplyLease(
        self: *MiniNat,
        reserve: ReplyReserve,
        commit: ReplyCommit,
    ) void {
        assert(self.reply_reserve == null);
        assert(self.reply_commit == null);
        self.reply_reserve = reserve;
        self.reply_commit = commit;
    }

    pub fn setBatchNotify(self: *MiniNat, notify: callback_binding.Binding0(void)) void {
        self.batch_notify = notify;
    }

    pub fn setGsoEnabled(self: *MiniNat, enabled: bool) void {
        self.gso_enabled = enabled;
    }

    /// Gate GSO super-segment emission on guest feature negotiation (e.g.
    /// `virtio.Net.rxGsoReady`). When unset, `gso_enabled` alone controls GSO.
    pub fn setGsoReady(self: *MiniNat, gso_ready: GsoReady) void {
        self.gso_ready = gso_ready;
    }

    fn gsoActive(self: *const MiniNat) bool {
        if (!self.gso_enabled) return false;
        if (self.gso_ready) |check| return check.call();
        return true;
    }

    /// Wake the poll thread when guest RX headroom opens after backpressure.
    pub fn wakeRxReady(self: *MiniNat) void {
        if (self.rx_paused.load(.seq_cst)) self.wakePoll();
    }

    pub fn setInboundActivity(self: *MiniNat, activity: callback_binding.Binding0(void)) void {
        assert(self.inbound_activity == null);
        self.inbound_activity = activity;
    }

    /// Let the poll thread consume complete Ethernet frames from a datagram
    /// socket. VZ uses this to keep guest ingress and host socket work on one
    /// thread instead of contending on the flow-table lock for every packet.
    pub fn setIngressSocket(self: *MiniNat, socket: std.posix.socket_t) void {
        assert(self.ingress_socket == null);
        assert(self.poll_thread == null);
        self.ingress_socket = socket;
    }

    const ReplyBuffer = struct {
        frame: []u8,
        token: ?usize,
    };

    fn acquireReply(self: *MiniNat, fallback: []u8, frame_len: usize) ?ReplyBuffer {
        assert(frame_len > 0);
        assert(fallback.len >= frame_len);
        if (self.reply_reserve) |reserve| {
            const lease = reserve.call(frame_len) orelse return null;
            assert(lease.frame.len == frame_len);
            return .{ .frame = lease.frame, .token = lease.token };
        }
        assert(self.reply_commit == null);
        return .{ .frame = fallback[0..frame_len], .token = null };
    }

    fn commitReply(self: *MiniNat, buffer: ReplyBuffer) void {
        assert(buffer.frame.len > 0);
        assert((buffer.token == null) == (self.reply_commit == null));
        if (buffer.token) |token| {
            self.reply_commit.?.call(.{ .frame = buffer.frame, .token = token });
            return;
        }
        self.reply.call(buffer.frame);
    }

    fn initTcpSendPool(self: *MiniNat) std.mem.Allocator.Error!void {
        assert(self.tcp_send_pool.len == 0);
        assert(self.tcp_send_free_count == 0);
        self.tcp_send_pool = try self.alloc.alloc(u8, TCP_FLOW_MAX * SND_BUF_MAX);
        errdefer self.tcp_send_pool = &.{};
        for (&self.tcp_send_free, 0..) |*slot, index| slot.* = @intCast(index);
        self.tcp_send_free_count = TCP_FLOW_MAX;
    }

    fn deinitTcpSendPool(self: *MiniNat) void {
        assert(self.tcp_send_free_count <= TCP_FLOW_MAX);
        assert(self.tcp_send_pool.len == 0 or
            self.tcp_send_pool.len == TCP_FLOW_MAX * SND_BUF_MAX);
        if (self.tcp_send_pool.len > 0) {
            assert(self.tcp_send_free_count == TCP_FLOW_MAX);
            self.alloc.free(self.tcp_send_pool);
        }
        self.tcp_send_pool = &.{};
        self.tcp_send_free_count = 0;
    }

    fn createTcpSendBuffer(self: *MiniNat) std.mem.Allocator.Error!TcpSendBuffer {
        assert(self.tcp_send_free_count <= TCP_FLOW_MAX);
        assert(self.tcp_send_pool.len == 0 or
            self.tcp_send_pool.len == TCP_FLOW_MAX * SND_BUF_MAX);
        if (self.tcp_send_pool.len == 0) return TcpSendBuffer.init(self.alloc);
        if (self.tcp_send_free_count == 0) return error.OutOfMemory;
        self.tcp_send_free_count -= 1;
        const index = self.tcp_send_free[self.tcp_send_free_count];
        const offset = @as(usize, index) * SND_BUF_MAX;
        return TcpSendBuffer.initPooled(
            self.tcp_send_pool[offset..][0..SND_BUF_MAX],
            index,
        );
    }

    fn releaseTcpSendBuffer(self: *MiniNat, buffer: *TcpSendBuffer) void {
        assert(self.tcp_send_free_count <= TCP_FLOW_MAX);
        assert(buffer.storage.len == SND_BUF_MAX);
        if (buffer.pool_index) |index| {
            assert(index < TCP_FLOW_MAX);
            const offset = @as(usize, index) * SND_BUF_MAX;
            assert(buffer.storage.ptr == self.tcp_send_pool[offset..].ptr);
            assert(self.tcp_send_free_count < TCP_FLOW_MAX);
            self.tcp_send_free[self.tcp_send_free_count] = index;
            self.tcp_send_free_count += 1;
            buffer.* = .{};
            return;
        }
        buffer.deinit(self.alloc);
    }

    fn reserveFlowTables(self: *MiniNat) std.mem.Allocator.Error!void {
        assert(self.udp_flows.count() == 0);
        assert(self.tcp_flows.count() == 0);
        assert(self.icmp_flows.count() == 0);
        try self.udp_flows.ensureTotalCapacity(UDP_FLOW_MAX);
        try self.tcp_flows.ensureTotalCapacity(TCP_FLOW_MAX);
        try self.icmp_flows.ensureTotalCapacity(ICMP_FLOW_MAX);
    }

    /// Set the RX back-pressure predicate (see rx_ready).
    pub fn setRxReady(self: *MiniNat, rx_ready: RxReady) void {
        self.rx_ready = rx_ready;
    }

    /// Add a host→guest port forward: connections accepted on the host's
    /// TCP host_port are proxied to the guest's guest_port. Must be called
    /// before start(). Returns the actual listening port.
    pub fn addForward(self: *MiniNat, fwd: Forward) !u16 {
        const sock = try net_compat.socketCreate(
            std.posix.AF.INET,
            std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK,
            0,
        );
        errdefer net_compat.socketClose(sock);
        net_compat.setReuseAddr(sock);
        var addr = std.posix.sockaddr.in{
            .port = std.mem.nativeToBig(u16, fwd.host_port),
            .addr = if (fwd.allow_lan) 0 else std.mem.nativeToBig(u32, 0x7f000001),
        };
        net_compat.bind(sock, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.in)) catch |err| {
            if (!fwd.automatic or fwd.host_port == 0 or
                std.c.errno(@as(c_int, -1)) != .ADDRINUSE) return err;
            addr.port = 0;
            try net_compat.bind(sock, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.in));
        };
        try net_compat.listen(sock, listener_backlog);
        var address_len: std.posix.socklen_t = @sizeOf(@TypeOf(addr));
        if (std.c.getsockname(sock, @ptrCast(&addr), &address_len) != 0) return error.Unexpected;
        const port = std.mem.bigToNative(u16, addr.port);
        try self.listeners.append(self.alloc, .{
            .socket = sock,
            .guest_port = fwd.guest_port,
            .host_port = port,
        });
        log.info("forwarding host tcp/{} -> guest tcp/{}", .{ port, fwd.guest_port });
        return port;
    }

    /// Add a private Unix-socket listener that enters the guest as TCP.
    /// Docker uses this so its unauthenticated API never listens on a host
    /// TCP port. The caller owns `path` until stop().
    pub fn addUnixForward(self: *MiniNat, path: []const u8, guest_port: u16) !void {
        if (path.len == 0 or path.len >= unix_path_bytes_max) {
            return error.NameTooLong;
        }
        try net_compat.removeStaleUnixSocket(path);

        const sock = try net_compat.socketCreate(
            std.posix.AF.UNIX,
            std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK,
            0,
        );
        errdefer net_compat.socketClose(sock);

        var addr: std.posix.sockaddr.un = undefined;
        @memset(std.mem.asBytes(&addr), 0);
        addr.family = std.posix.AF.UNIX;
        @memcpy(addr.path[0..path.len], path);
        const addr_len = @offsetOf(std.posix.sockaddr.un, "path") + path.len + 1;
        if (@hasField(std.posix.sockaddr.un, "len")) addr.len = @intCast(addr_len);
        net_compat.bind(sock, @ptrCast(&addr), @intCast(addr_len)) catch |err| {
            log.err("cannot bind Unix socket {s}: {} ({})", .{
                path,
                err,
                std.c.errno(@as(c_int, -1)),
            });
            return err;
        };
        errdefer unlinkUnixSocket(path);
        try chmodUnixSocket(path);
        try net_compat.listen(sock, 32);
        try self.listeners.append(self.alloc, .{
            .socket = sock,
            .guest_port = guest_port,
            .host_port = 0,
            .unix_path = path,
        });
        log.info("forwarding host unix {s} -> guest tcp/{}", .{ path, guest_port });
    }

    /// Start the reply-poll thread (forwards socket replies to the guest).
    pub fn start(self: *MiniNat) !void {
        raiseFileDescriptorLimit();
        try self.initTcpSendPool();
        errdefer self.deinitTcpSendPool();
        try self.reserveFlowTables();
        try self.initPoll();
        errdefer self.deinitPoll();
        self.running.store(true, .release);
        errdefer self.running.store(false, .release);
        self.poll_thread = try std.Thread.spawn(
            .{ .stack_size = stack_size_bytes },
            pollLoop,
            .{self},
        );
    }

    fn raiseFileDescriptorLimit() void {
        var limits = std.posix.getrlimit(.NOFILE) catch |err| {
            log.warn("cannot read file-descriptor limit: {}", .{err});
            return;
        };
        const desired = @min(limits.max, file_descriptor_limit_min);
        if (limits.cur >= desired) return;
        limits.cur = desired;
        std.posix.setrlimit(.NOFILE, limits) catch |err| {
            log.warn("cannot raise file-descriptor limit to {d}: {}", .{ desired, err });
        };
    }

    pub fn stop(self: *MiniNat) void {
        self.running.store(false, .release);
        self.wakePoll();
        if (self.poll_thread) |thread| {
            thread.join();
            self.poll_thread = null;
        }
        self.deinitPoll();
        var iter = self.udp_flows.valueIterator();
        while (iter.next()) |flow| net_compat.socketClose(flow.socket);
        self.udp_flows.deinit();
        var titer = self.tcp_flows.valueIterator();
        while (titer.next()) |flow| {
            net_compat.socketClose(flow.socket);
            self.releaseTcpSendBuffer(&flow.snd_buf);
        }
        self.tcp_flows.deinit();
        var iiter = self.icmp_flows.valueIterator();
        while (iiter.next()) |flow| net_compat.socketClose(flow.socket);
        self.icmp_flows.deinit();
        for (self.listeners.items) |listener| {
            net_compat.socketClose(listener.socket);
            if (listener.unix_path) |path| unlinkUnixSocket(path);
        }
        self.listeners.deinit(self.alloc);
        self.deinitTcpSendPool();
    }

    fn unlinkUnixSocket(path: []const u8) void {
        var path_buffer: [unix_path_bytes_max:0]u8 = undefined;
        if (path.len >= path_buffer.len) return;
        @memcpy(path_buffer[0..path.len], path);
        path_buffer[path.len] = 0;
        _ = std.c.unlink(path_buffer[0..path.len :0].ptr);
    }

    fn chmodUnixSocket(path: []const u8) !void {
        var path_buffer: [unix_path_bytes_max:0]u8 = undefined;
        if (path.len >= path_buffer.len) return error.NameTooLong;
        @memcpy(path_buffer[0..path.len], path);
        path_buffer[path.len] = 0;
        if (std.c.chmod(path_buffer[0..path.len :0].ptr, 0o600) != 0) {
            return error.AccessDenied;
        }
    }

    fn initPoll(self: *MiniNat) !void {
        assert(self.poll_fds.len == 0);
        self.wake_pipe = try net_compat.WakePipe.init();
        errdefer self.wake_pipe.deinit();
        self.reactor = try EventPoller.init();
        errdefer self.reactor.deinit();
        const capacity: usize = 1 + @as(usize, @intFromBool(self.ingress_socket != null)) +
            self.listeners.items.len +
            UDP_FLOW_MAX + TCP_FLOW_MAX + ICMP_FLOW_MAX;
        self.poll_fds = try self.alloc.alloc(std.posix.pollfd, capacity);
        self.registerStaticReactorFds();
        self.registerExistingFlows();
    }

    fn deinitPoll(self: *MiniNat) void {
        self.reactor.deinit();
        self.wake_pipe.deinit();
        if (self.poll_fds.len > 0) self.alloc.free(self.poll_fds);
        self.poll_fds = &.{};
        self.udp_slots.reset();
        self.tcp_slots.reset();
        self.icmp_slots.reset();
        self.rx_paused.store(false, .release);
        self.poll_deadline_ns.store(0, .release);
        self.earliest_tcp_timer_ns = 0;
        self.next_idle_deadline_s = 0;
        self.tcp_timers.reset();
    }

    fn flowTimerDeadlineNs(flow: *const TcpFlow) i64 {
        if (flow.rt_deadline_ns != 0 and flow.ack_deadline_ns != 0) {
            return @min(flow.rt_deadline_ns, flow.ack_deadline_ns);
        }
        return if (flow.rt_deadline_ns != 0) flow.rt_deadline_ns else flow.ack_deadline_ns;
    }

    fn syncTcpTimer(self: *MiniNat, key: TcpKey, flow: *TcpFlow) void {
        self.tcp_timers.upsert(&flow.timer_id, key, flowTimerDeadlineNs(flow));
    }

    fn noteIdleDeadline(self: *MiniNat, deadline_s: i64) void {
        if (deadline_s <= 0) return;
        if (self.next_idle_deadline_s == 0 or deadline_s < self.next_idle_deadline_s) {
            self.next_idle_deadline_s = deadline_s;
        }
    }

    fn recomputeIdleDeadline(self: *MiniNat) void {
        var earliest: i64 = 0;
        var udp = self.udp_flows.valueIterator();
        while (udp.next()) |flow| {
            const d = flow.last_used + UDP_IDLE_TIMEOUT_S + 1;
            if (earliest == 0 or d < earliest) earliest = d;
        }
        var icmp = self.icmp_flows.valueIterator();
        while (icmp.next()) |flow| {
            const d = flow.last_used + ICMP_IDLE_TIMEOUT_S + 1;
            if (earliest == 0 or d < earliest) earliest = d;
        }
        var tcp = self.tcp_flows.iterator();
        while (tcp.next()) |entry| {
            const key = entry.key_ptr.*;
            const flow = entry.value_ptr;
            const idle_exempt = flow.state == .established and isInbound(key);
            if (!idle_exempt) {
                const d = flow.last_used + TCP_IDLE_TIMEOUT_S + 1;
                if (earliest == 0 or d < earliest) earliest = d;
            }
        }
        self.next_idle_deadline_s = earliest;
    }

    fn registerStaticReactorFds(self: *MiniNat) void {
        if (!self.reactor.isOpen()) return;
        self.reactor.set(
            self.wake_pipe.read_fd,
            .{ .kind = .wake, .slot = 0, .gen = 0 },
            true,
            false,
            false,
            false,
        );
        if (self.ingress_socket) |socket| {
            self.reactor.set(
                socket,
                .{ .kind = .ingress, .slot = 0, .gen = 0 },
                true,
                false,
                false,
                false,
            );
        }
        for (self.listeners.items, 0..) |listener, i| {
            self.reactor.set(
                listener.socket,
                .{ .kind = .listener, .slot = @intCast(i), .gen = 0 },
                true,
                false,
                false,
                false,
            );
        }
    }

    fn registerExistingFlows(self: *MiniNat) void {
        var uiter = self.udp_flows.iterator();
        while (uiter.next()) |entry| {
            self.registerUdpFlow(entry.key_ptr.*, entry.value_ptr);
            self.noteIdleDeadline(entry.value_ptr.last_used + UDP_IDLE_TIMEOUT_S + 1);
        }
        var iiter = self.icmp_flows.iterator();
        while (iiter.next()) |entry| {
            self.registerIcmpFlow(entry.key_ptr.*, entry.value_ptr);
            self.noteIdleDeadline(entry.value_ptr.last_used + ICMP_IDLE_TIMEOUT_S + 1);
        }
        const rx_ok = !self.rx_paused.load(.acquire);
        var titer = self.tcp_flows.iterator();
        while (titer.next()) |entry| {
            const key = entry.key_ptr.*;
            const flow = entry.value_ptr;
            self.registerTcpFlow(key, flow, rx_ok);
            self.syncTcpTimer(key, flow);
            if (!(flow.state == .established and isInbound(key))) {
                self.noteIdleDeadline(flow.last_used + TCP_IDLE_TIMEOUT_S + 1);
            }
        }
    }

    fn registerUdpFlow(self: *MiniNat, key: UdpKey, flow: *UdpFlow) void {
        if (!self.reactor.isOpen() or flow.slot != slot_none) return;
        const allocated = self.udp_slots.allocSlot(key) orelse return;
        flow.slot = allocated.slot;
        self.reactor.set(
            flow.socket,
            .{ .kind = .udp, .slot = @intCast(allocated.slot), .gen = allocated.gen },
            true,
            false,
            false,
            false,
        );
    }

    fn removeUdpFlow(self: *MiniNat, key: UdpKey) void {
        if (self.udp_flows.fetchRemove(key)) |entry| {
            if (entry.value.slot != slot_none) {
                self.reactor.set(
                    entry.value.socket,
                    .{ .kind = .udp, .slot = @intCast(entry.value.slot), .gen = 0 },
                    false,
                    false,
                    true,
                    false,
                );
                self.udp_slots.releaseSlot(entry.value.slot);
            }
            net_compat.socketClose(entry.value.socket);
        }
    }

    fn registerIcmpFlow(self: *MiniNat, key: IcmpKey, flow: *IcmpFlow) void {
        if (!self.reactor.isOpen() or flow.slot != slot_none) return;
        const allocated = self.icmp_slots.allocSlot(key) orelse return;
        flow.slot = allocated.slot;
        self.reactor.set(
            flow.socket,
            .{ .kind = .icmp, .slot = @intCast(allocated.slot), .gen = allocated.gen },
            true,
            false,
            false,
            false,
        );
    }

    fn removeIcmpFlow(self: *MiniNat, key: IcmpKey) void {
        if (self.icmp_flows.fetchRemove(key)) |entry| {
            if (entry.value.slot != slot_none) {
                self.reactor.set(
                    entry.value.socket,
                    .{ .kind = .icmp, .slot = @intCast(entry.value.slot), .gen = 0 },
                    false,
                    false,
                    true,
                    false,
                );
                self.icmp_slots.releaseSlot(entry.value.slot);
            }
            net_compat.socketClose(entry.value.socket);
        }
    }

    fn registerTcpFlow(self: *MiniNat, key: TcpKey, flow: *TcpFlow, rx_ok: bool) void {
        if (!self.reactor.isOpen()) return;
        if (flow.slot == slot_none) {
            const allocated = self.tcp_slots.allocSlot(key) orelse return;
            flow.slot = allocated.slot;
        }
        self.updateTcpReactor(flow, rx_ok);
    }

    fn updateTcpReactor(self: *MiniNat, flow: *TcpFlow, rx_ok: bool) void {
        if (!self.reactor.isOpen() or flow.slot == slot_none) return;
        const events = tcpPollEvents(flow, rx_ok);
        const want_read = (events & std.posix.POLL.IN) != 0;
        const want_write = (events & std.posix.POLL.OUT) != 0;
        if (want_read == flow.flags.poll_read and want_write == flow.flags.poll_write) return;
        const tag = PollTag{
            .kind = .tcp,
            .slot = @intCast(flow.slot),
            .gen = self.tcp_slots.genAt(flow.slot),
        };
        self.reactor.set(
            flow.socket,
            tag,
            want_read,
            want_write,
            flow.flags.poll_read,
            flow.flags.poll_write,
        );
        flow.flags.poll_read = want_read;
        flow.flags.poll_write = want_write;
    }

    fn removeTcpFlow(self: *MiniNat, key: TcpKey) bool {
        const entry = self.tcp_flows.fetchRemove(key) orelse return false;
        var v = entry.value;
        self.tcp_timers.remove(&v.timer_id);
        if (v.slot != slot_none) {
            self.reactor.set(
                v.socket,
                .{ .kind = .tcp, .slot = @intCast(v.slot), .gen = 0 },
                false,
                false,
                v.flags.poll_read,
                v.flags.poll_write,
            );
            self.tcp_slots.releaseSlot(v.slot);
        }
        net_compat.socketClose(v.socket);
        self.releaseTcpSendBuffer(&v.snd_buf);
        return true;
    }

    fn wakePoll(self: *MiniNat) void {
        self.wake_pipe.signal();
    }

    /// Handle one guest → host Ethernet frame.
    pub fn handleFrame(self: *MiniNat, frame: []const u8) void {
        if (self.handleFrameInner(frame)) {
            if (self.batch_notify) |notify| notify.call();
        }
    }

    fn handleFrameInner(self: *MiniNat, frame: []const u8) bool {
        if (frame.len < ETH_HDR) return false;
        const ethertype = std.mem.readInt(u16, frame[12..14], .big);

        return switch (ethertype) {
            ETHERTYPE_ARP => self.handleArp(frame),
            ETHERTYPE_IP => self.handleIp(frame),
            else => false,
        };
    }

    // =========================================================================
    // ARP
    // =========================================================================

    fn handleArp(self: *MiniNat, frame: []const u8) bool {
        // Ethernet + ARP for IPv4 over Ethernet = 14 + 28
        if (frame.len < ETH_HDR + 28) return false;
        const arp = frame[ETH_HDR..];
        const oper = std.mem.readInt(u16, arp[6..8], .big);
        if (oper != 1) return false; // requests only

        const target_ip = arp[24..28];
        const ours = std.mem.eql(u8, target_ip, &GATEWAY_IP) or
            std.mem.eql(u8, target_ip, &DNS_IP);
        if (!ours) return false;

        var fallback: [ETH_HDR + 28]u8 = undefined;
        const reply_buffer = self.acquireReply(&fallback, fallback.len) orelse return false;
        const out = reply_buffer.frame;
        // Ethernet: dst = requester, src = us
        @memcpy(out[0..6], frame[6..12]);
        @memcpy(out[6..12], &GATEWAY_MAC);
        std.mem.writeInt(u16, out[12..14], ETHERTYPE_ARP, .big);
        // ARP reply
        const rep = out[ETH_HDR..];
        std.mem.writeInt(u16, rep[0..2], 1, .big); // htype ethernet
        std.mem.writeInt(u16, rep[2..4], ETHERTYPE_IP, .big); // ptype ipv4
        rep[4] = 6; // hlen
        rep[5] = 4; // plen
        std.mem.writeInt(u16, rep[6..8], 2, .big); // oper reply
        @memcpy(rep[8..14], &GATEWAY_MAC); // sender hw
        @memcpy(rep[14..18], target_ip); // sender ip (the asked-for one)
        @memcpy(rep[18..24], arp[8..14]); // target hw = requester
        @memcpy(rep[24..28], arp[14..18]); // target ip = requester

        self.commitReply(reply_buffer);
        return true;
    }

    // =========================================================================
    // IPv4
    // =========================================================================

    fn handleIp(self: *MiniNat, frame: []const u8) bool {
        if (frame.len < ETH_HDR + 20) return false;
        const ip = frame[ETH_HDR..];
        const ihl: usize = @as(usize, ip[0] & 0xF) * 4;
        if (ihl < 20 or frame.len < ETH_HDR + ihl) return false;
        const proto = ip[9];

        return switch (proto) {
            17 => self.handleUdp(frame, ihl),
            6 => self.handleTcp(frame, ihl),
            1 => self.handleIcmp(frame, ihl),
            else => false,
        };
    }

    fn handleUdp(self: *MiniNat, frame: []const u8, ihl: usize) bool {
        const udp_off = ETH_HDR + ihl;
        if (frame.len < udp_off + 8) return false;
        const udp = frame[udp_off..];
        const dst_port = std.mem.readInt(u16, udp[2..4], .big);

        // DHCP client → server
        if (dst_port == 67) {
            return self.handleDhcp(frame, frame[udp_off + 8 ..]);
        }

        // Forward datagrams for non-local destinations via host sockets.
        const ip = frame[ETH_HDR..];
        const dst_ip = ip[16..20];
        if (std.mem.eql(u8, dst_ip[0..3], GATEWAY_IP[0..3])) return false; // local net
        if (dst_ip[0] == 255) return false; // broadcast

        const src_port = std.mem.readInt(u16, udp[0..2], .big);
        const udp_len = std.mem.readInt(u16, udp[4..6], .big);
        if (udp_len < 8 or udp_off + udp_len > frame.len) return false;
        const payload = frame[udp_off + 8 .. udp_off + udp_len];

        self.forwardUdp(src_port, dst_ip[0..4].*, dst_port, payload);
        return false;
    }

    fn forwardUdp(
        self: *MiniNat,
        guest_port: u16,
        remote_ip: [4]u8,
        remote_port: u16,
        payload: []const u8,
    ) void {
        const key = UdpKey{
            .guest_port = guest_port,
            .remote_ip = remote_ip,
            .remote_port = remote_port,
        };

        var poll_set_changed = false;
        self.flows_mutex.lockUncancelable(global.io());
        defer {
            self.flows_mutex.unlock(global.io());
            if (poll_set_changed and self.ingress_socket == null) self.wakePoll();
        }

        if (self.udp_flows.count() >= UDP_FLOW_MAX and !self.udp_flows.contains(key)) return;
        const gop = self.udp_flows.getOrPut(key) catch return;
        if (!gop.found_existing) {
            poll_set_changed = true;
            const sock = net_compat.socketCreate(
                std.posix.AF.INET,
                std.posix.SOCK.DGRAM | std.posix.SOCK.NONBLOCK,
                0,
            ) catch {
                _ = self.udp_flows.remove(key);
                return;
            };
            const now_s = nowSeconds();
            gop.value_ptr.* = .{ .socket = sock, .last_used = now_s };
            self.registerUdpFlow(key, gop.value_ptr);
            self.noteIdleDeadline(now_s + UDP_IDLE_TIMEOUT_S + 1);
        }
        gop.value_ptr.last_used = nowSeconds();

        var addr = std.posix.sockaddr.in{
            .port = std.mem.nativeToBig(u16, remote_port),
            .addr = @bitCast(remote_ip),
        };
        _ = net_compat.sendto(
            gop.value_ptr.socket,
            payload,
            0,
            @ptrCast(&addr),
            @sizeOf(std.posix.sockaddr.in),
        ) catch {};
    }

    /// Forward a guest ICMP echo request to a real remote host via an
    /// unprivileged DGRAM ICMP socket (no root required on macOS/Linux).
    fn forwardIcmp(
        self: *MiniNat,
        remote_ip: [4]u8,
        id: u16,
        seq: u16,
        payload: []const u8,
    ) void {
        const key = IcmpKey{ .remote_ip = remote_ip, .id = id };

        var poll_set_changed = false;
        self.flows_mutex.lockUncancelable(global.io());
        defer {
            self.flows_mutex.unlock(global.io());
            if (poll_set_changed and self.ingress_socket == null) self.wakePoll();
        }

        if (self.icmp_flows.count() >= ICMP_FLOW_MAX and !self.icmp_flows.contains(key)) return;
        const gop = self.icmp_flows.getOrPut(key) catch return;
        if (!gop.found_existing) {
            poll_set_changed = true;
            const sock = net_compat.socketCreate(
                std.posix.AF.INET,
                std.posix.SOCK.DGRAM | std.posix.SOCK.NONBLOCK,
                std.posix.IPPROTO.ICMP,
            ) catch {
                _ = self.icmp_flows.remove(key);
                return;
            };
            const now_s = nowSeconds();
            gop.value_ptr.* = .{ .socket = sock, .last_used = now_s };
            self.registerIcmpFlow(key, gop.value_ptr);
            self.noteIdleDeadline(now_s + ICMP_IDLE_TIMEOUT_S + 1);
        }
        gop.value_ptr.last_used = nowSeconds();
        gop.value_ptr.last_seq = seq;

        var req: [1500]u8 = undefined;
        const total = 8 + payload.len;
        if (total > req.len) return;
        req[0] = 8; // echo request
        req[1] = 0; // code
        std.mem.writeInt(u16, req[2..4], 0, .big);
        std.mem.writeInt(u16, req[4..6], id, .big);
        std.mem.writeInt(u16, req[6..8], seq, .big);
        @memcpy(req[8..total], payload);
        const icmp_csum = checksum(req[0..total]);
        std.mem.writeInt(u16, req[2..4], icmp_csum, .big);

        var addr = std.posix.sockaddr.in{
            .port = 0,
            .addr = @bitCast(remote_ip),
        };
        _ = net_compat.sendto(
            gop.value_ptr.socket,
            req[0..total],
            0,
            @ptrCast(&addr),
            @sizeOf(std.posix.sockaddr.in),
        ) catch {};
    }

    const PollWait = struct {
        fd_count: usize,
        timeout_ms: i32,
    };

    fn earlierTimeout(current: i32, candidate: i32) i32 {
        if (current < 0 or candidate < current) return candidate;
        return current;
    }

    fn timeoutUntilNs(current: i32, deadline_ns: i64, now_ns: i64) i32 {
        if (deadline_ns <= now_ns) return 0;
        const remaining_ns = deadline_ns - now_ns;
        const remaining_ms = @divTrunc(
            remaining_ns + std.time.ns_per_ms - 1,
            std.time.ns_per_ms,
        );
        return earlierTimeout(current, @intCast(@min(remaining_ms, std.math.maxInt(i32))));
    }

    fn timeoutUntilSeconds(current: i32, deadline_s: i64, now_s: i64) i32 {
        if (deadline_s <= now_s) return 0;
        const remaining_ms = (deadline_s - now_s) * std.time.ms_per_s;
        return earlierTimeout(current, @intCast(@min(remaining_ms, std.math.maxInt(i32))));
    }

    fn addPollFd(self: *MiniNat, count: *usize, fd: std.posix.fd_t, events: i16) void {
        assert(count.* < self.poll_fds.len);
        self.poll_fds[count.*] = .{ .fd = fd, .events = events, .revents = 0 };
        count.* += 1;
    }

    fn tcpCanReceiveFromHost(flow: *const TcpFlow) bool {
        if (flow.flags.host_eof) return false;
        const in_flight = flow.snd_nxt -% flow.snd_una;
        const eff_wnd: u32 = @min(@max(flow.snd_wnd, @as(u32, 1)), @as(u32, SND_BUF_MAX));
        return in_flight < eff_wnd and flow.snd_buf.len < SND_BUF_MAX;
    }

    fn tcpPollEvents(flow: *const TcpFlow, rx_ok: bool) i16 {
        return switch (flow.state) {
            .connecting => std.posix.POLL.OUT,
            .established, .fin_wait => if (rx_ok and tcpCanReceiveFromHost(flow))
                std.posix.POLL.IN
            else
                0,
            .syn_to_guest, .closed => 0,
        };
    }

    /// Build the kernel wait set while flows_mutex keeps socket lifetimes
    /// stable. Retained for unit-test inspection of poll readiness/timeout
    /// policy; pollLoop uses the O(ready) kqueue/epoll reactor directly.
    fn buildPollWait(self: *MiniNat) PollWait {
        var count: usize = 0;
        self.addPollFd(&count, self.wake_pipe.read_fd, std.posix.POLL.IN);
        if (self.ingress_socket) |socket| {
            self.addPollFd(&count, socket, std.posix.POLL.IN);
        }
        for (self.listeners.items) |listener| {
            self.addPollFd(&count, listener.socket, std.posix.POLL.IN);
        }
        var udp = self.udp_flows.valueIterator();
        while (udp.next()) |flow| self.addPollFd(&count, flow.socket, std.posix.POLL.IN);
        var icmp = self.icmp_flows.valueIterator();
        while (icmp.next()) |flow| self.addPollFd(&count, flow.socket, std.posix.POLL.IN);

        const rx_ok = if (self.rx_ready) |rx_ready| rx_ready.call() else true;
        var tcp = self.tcp_flows.iterator();
        while (tcp.next()) |entry| {
            const events = tcpPollEvents(entry.value_ptr, rx_ok);
            if (events != 0) self.addPollFd(&count, entry.value_ptr.socket, events);
        }
        const timeout_ms = self.computeWaitTimeoutMs(rx_ok);
        return .{ .fd_count = count, .timeout_ms = timeout_ms };
    }

    /// Compute the next reactor sleep timeout in O(1) without scanning flow maps.
    /// Uses `tcp_timers` (indexed min-heap) for active TCP retransmit/delayed-ACK
    /// timers and `next_idle_deadline_s` for idle flow reaping. Backpressure
    /// (`!rx_ok`) wakes event-driven via `wakeRxReady()` with no 1ms polling.
    pub fn computeWaitTimeoutMs(self: *MiniNat, rx_ok: bool) i32 {
        _ = rx_ok;
        if (self.udp_flows.count() == 0 and
            self.icmp_flows.count() == 0 and
            self.tcp_flows.count() == 0)
        {
            self.earliest_tcp_timer_ns = 0;
            self.next_idle_deadline_s = 0;
            self.poll_deadline_ns.store(0, .release);
            return -1;
        }

        var timeout_ms: i32 = -1;
        const now_s = nowSeconds();
        const now_ns = nowNanos();

        if (self.next_idle_deadline_s != 0) {
            timeout_ms = timeoutUntilSeconds(timeout_ms, self.next_idle_deadline_s, now_s);
        }

        const earliest_tcp_ns = self.tcp_timers.peekMinNs();
        if (earliest_tcp_ns != 0) {
            timeout_ms = timeoutUntilNs(timeout_ms, earliest_tcp_ns, now_ns);
        }
        self.earliest_tcp_timer_ns = earliest_tcp_ns;

        const deadline_ns: i64 = if (timeout_ms < 0)
            0
        else
            now_ns + @as(i64, timeout_ms) * std.time.ns_per_ms;
        self.poll_deadline_ns.store(deadline_ns, .release);
        return timeout_ms;
    }

    fn disarmAllTcpRead(self: *MiniNat) void {
        var iter = self.tcp_flows.valueIterator();
        while (iter.next()) |flow| self.updateTcpReactor(flow, false);
    }

    fn rearmPausedTcpFlows(self: *MiniNat) void {
        var iter = self.tcp_flows.valueIterator();
        while (iter.next()) |flow| self.updateTcpReactor(flow, true);
    }

    fn pumpIngress(self: *MiniNat) bool {
        const socket = self.ingress_socket orelse return false;
        var frame: [65_535]u8 = undefined;
        var received_count: usize = 0;
        var emitted = false;
        while (received_count < 256) : (received_count += 1) {
            const received = net_compat.recv(
                socket,
                &frame,
                std.posix.MSG.DONTWAIT,
            ) catch |err| {
                if (err != error.WouldBlock) log.warn("network ingress failed: {}", .{err});
                return emitted;
            };
            if (received == 0) return emitted;
            if (self.handleFrameInner(frame[0..received])) emitted = true;
        }
        return emitted;
    }

    /// Event-driven host socket pump using kqueue (macOS) / epoll (Linux).
    /// Only ready sockets are touched per iteration (O(ready) instead of O(F));
    /// TCP reads batch up to 64 KiB per ready flow and notify once per pass.
    fn pollLoop(self: *MiniNat) void {
        var recv_buf: [TCP_RECV_BATCH_MAX]u8 = undefined;
        var ready_events: [64]ReadyEvent = undefined;
        while (self.running.load(.acquire)) {
            self.flows_mutex.lockUncancelable(global.io());
            var rx_ok = if (self.rx_ready) |rx_ready| rx_ready.call() else true;
            if (rx_ok and self.rx_paused.load(.acquire)) {
                self.rx_paused.store(false, .release);
                self.rearmPausedTcpFlows();
            } else if (!rx_ok and !self.rx_paused.load(.acquire)) {
                self.rx_paused.store(true, .seq_cst);
                self.disarmAllTcpRead();
                // Re-check after publishing rx_paused (Dekker ordering with
                // virtio.Net's rx_drain_notify -> wakeRxReady) so a drain
                // racing with pause never misses a wakeup.
                if (self.rx_ready) |rx_ready| {
                    if (rx_ready.call()) {
                        rx_ok = true;
                        self.rx_paused.store(false, .release);
                        self.rearmPausedTcpFlows();
                    }
                }
            }
            const timeout_ms = self.computeWaitTimeoutMs(rx_ok);
            self.flows_mutex.unlock(global.io());

            const ready_count = self.reactor.wait(&ready_events, timeout_ms);
            self.poll_deadline_ns.store(0, .release);
            if (!self.running.load(.acquire)) break;

            var ingress_ready = false;
            for (ready_events[0..ready_count]) |ev| {
                if (ev.tag.kind == .wake) {
                    self.wake_pipe.drain();
                } else if (ev.tag.kind == .ingress) {
                    ingress_ready = true;
                }
            }
            var emitted = false;
            if (ingress_ready) {
                if (self.pumpIngress()) emitted = true;
            }

            self.flows_mutex.lockUncancelable(global.io());
            const now_s = nowSeconds();
            const now_ns = nowNanos();
            if (self.serviceReadyEvents(
                ready_events[0..ready_count],
                &recv_buf,
                now_s,
                now_ns,
            )) {
                emitted = true;
            }
            const tcp_timer_due = self.earliest_tcp_timer_ns != 0 and
                now_ns >= self.earliest_tcp_timer_ns;
            if (tcp_timer_due) {
                if (self.serviceDueTcpTimers(now_s, now_ns)) emitted = true;
            }
            const idle_due = self.next_idle_deadline_s != 0 and
                now_s >= self.next_idle_deadline_s;
            if (idle_due) {
                if (self.serviceTimersAndIdle(now_s, now_ns, true)) emitted = true;
                self.recomputeIdleDeadline();
            }
            self.flows_mutex.unlock(global.io());

            if (emitted) {
                if (self.batch_notify) |notify| notify.call();
            }
        }
    }

    fn serviceDueTcpTimers(self: *MiniNat, now_s: i64, now_ns: i64) bool {
        var emitted = false;
        var steps: usize = 0;
        while (steps < TCP_FLOW_MAX) : (steps += 1) {
            const min_ns = self.tcp_timers.peekMinNs();
            if (min_ns == 0 or min_ns > now_ns) break;
            const key = self.tcp_timers.peekMinKey() orelse break;
            const flow = self.tcp_flows.getPtr(key) orelse break;
            const before = min_ns;
            if (self.serviceTcpTimers(key, flow, now_s, now_ns)) emitted = true;
            if (self.advanceTcpClose(key, flow, now_s)) |res| {
                if (res.emitted) emitted = true;
                if (res.remove) {
                    _ = self.removeTcpFlow(key);
                    continue;
                }
            }
            // Guarantee progress if a flow's timer was not advanced/cleared.
            if (self.tcp_timers.peekMinNs() == before and
                self.tcp_timers.peekMinKey() != null and
                std.meta.eql(self.tcp_timers.peekMinKey().?, key))
            {
                self.syncTcpTimer(key, flow);
                break;
            }
        }
        return emitted;
    }

    fn serviceReadyEvents(
        self: *MiniNat,
        events: []const ReadyEvent,
        recv_buf: []u8,
        now_s: i64,
        now_ns: i64,
    ) bool {
        var emitted = false;
        const dgram_buf = recv_buf[0..@min(recv_buf.len, 2048)];
        for (events) |ev| {
            switch (ev.tag.kind) {
                .wake, .ingress => {},
                .listener => {
                    if (ev.tag.slot < self.listeners.items.len) {
                        if (self.pumpAcceptListener(self.listeners.items[ev.tag.slot])) {
                            emitted = true;
                        }
                    }
                },
                .udp => {
                    const key = self.udp_slots.lookup(ev.tag.slot, ev.tag.gen) orelse continue;
                    if (self.pumpUdpFlow(key, dgram_buf, now_s)) emitted = true;
                },
                .icmp => {
                    const key = self.icmp_slots.lookup(ev.tag.slot, ev.tag.gen) orelse continue;
                    if (self.pumpIcmpFlow(key, dgram_buf, now_s)) emitted = true;
                },
                .tcp => {
                    const key = self.tcp_slots.lookup(ev.tag.slot, ev.tag.gen) orelse continue;
                    if (self.serviceReadyTcpFlow(key, ev, recv_buf, now_s, now_ns)) {
                        emitted = true;
                    }
                },
            }
        }
        return emitted;
    }

    fn serviceReadyTcpFlow(
        self: *MiniNat,
        key: TcpKey,
        ev: ReadyEvent,
        recv_buf: []u8,
        now_s: i64,
        now_ns: i64,
    ) bool {
        const flow = self.tcp_flows.getPtr(key) orelse return false;
        if (flow.state == .connecting) {
            if (!ev.writable and !ev.err and !ev.eof) return false;
            return self.completeTcpConnect(key, flow, now_s);
        }
        if (flow.state != .established and flow.state != .fin_wait) return false;

        var rx_ok = if (self.rx_ready) |rx_ready| rx_ready.call() else true;
        var emitted = false;
        if (rx_ok and tcpCanReceiveFromHost(flow)) {
            const res = self.drainTcpSocket(key, flow, recv_buf, now_s, now_ns, &rx_ok);
            emitted = res.emitted;
            if (res.remove) {
                _ = self.removeTcpFlow(key);
                return true;
            }
        }
        if (self.advanceTcpClose(key, flow, now_s)) |res| {
            if (res.emitted) emitted = true;
            if (res.remove) {
                _ = self.removeTcpFlow(key);
                return emitted;
            }
        }
        if (!rx_ok and !self.rx_paused.load(.acquire)) {
            self.rx_paused.store(true, .release);
            self.disarmAllTcpRead();
        } else {
            self.updateTcpReactor(flow, rx_ok);
        }
        return emitted;
    }

    fn serviceTimersAndIdle(self: *MiniNat, now_s: i64, now_ns: i64, sweep_idle: bool) bool {
        var emitted = false;
        if (sweep_idle) {
            self.reapIdleUdp(now_s);
            self.reapIdleIcmp(now_s);
        }
        var remove_keys: [TCP_FLOW_MAX]TcpKey = undefined;
        var remove_count: usize = 0;
        var iter = self.tcp_flows.iterator();
        while (iter.next()) |entry| {
            const key = entry.key_ptr.*;
            const flow = entry.value_ptr;
            const idle = sweep_idle and (now_s - flow.last_used > TCP_IDLE_TIMEOUT_S);
            const idle_exempt = flow.state == .established and isInbound(key);
            if (flow.state == .closed or (idle and !idle_exempt)) {
                if (flow.state != .closed) {
                    if (self.tcpSendRst(key, flow.rcv_nxt)) emitted = true;
                }
                remove_keys[remove_count] = key;
                remove_count += 1;
                continue;
            }
            if (self.serviceTcpTimers(key, flow, now_s, now_ns)) emitted = true;
            if (self.advanceTcpClose(key, flow, now_s)) |res| {
                if (res.emitted) emitted = true;
                if (res.remove) {
                    remove_keys[remove_count] = key;
                    remove_count += 1;
                }
            }
        }
        for (remove_keys[0..remove_count]) |key| _ = self.removeTcpFlow(key);
        return emitted;
    }

    fn reapIdleUdp(self: *MiniNat, now_s: i64) void {
        var expired: [UDP_FLOW_MAX]UdpKey = undefined;
        var count: usize = 0;
        var iter = self.udp_flows.iterator();
        while (iter.next()) |entry| {
            if (now_s - entry.value_ptr.last_used > UDP_IDLE_TIMEOUT_S) {
                expired[count] = entry.key_ptr.*;
                count += 1;
            }
        }
        for (expired[0..count]) |key| self.removeUdpFlow(key);
    }

    fn reapIdleIcmp(self: *MiniNat, now_s: i64) void {
        var expired: [ICMP_FLOW_MAX]IcmpKey = undefined;
        var count: usize = 0;
        var iter = self.icmp_flows.iterator();
        while (iter.next()) |entry| {
            if (now_s - entry.value_ptr.last_used > ICMP_IDLE_TIMEOUT_S) {
                expired[count] = entry.key_ptr.*;
                count += 1;
            }
        }
        for (expired[0..count]) |key| self.removeIcmpFlow(key);
    }

    fn pumpUdpFlow(self: *MiniNat, key: UdpKey, buf: []u8, now_s: i64) bool {
        const flow = self.udp_flows.getPtr(key) orelse return false;
        var emitted = false;
        var drained: usize = 0;
        while (drained < DGRAM_DRAIN_MAX) : (drained += 1) {
            const n = net_compat.recvfrom(flow.socket, buf, 0, null, null) catch |err| {
                if (err != error.WouldBlock) self.removeUdpFlow(key);
                return emitted;
            };
            if (n == 0) break;
            flow.last_used = now_s;
            self.replyUdp(key, buf[0..n]);
            emitted = true;
        }
        return emitted;
    }

    fn pumpIcmpFlow(self: *MiniNat, key: IcmpKey, buf: []u8, now_s: i64) bool {
        const flow = self.icmp_flows.getPtr(key) orelse return false;
        var emitted = false;
        var drained: usize = 0;
        while (drained < DGRAM_DRAIN_MAX) : (drained += 1) {
            const n = net_compat.recvfrom(flow.socket, buf, 0, null, null) catch |err| {
                if (err != error.WouldBlock) self.removeIcmpFlow(key);
                return emitted;
            };
            if (n == 0) break;
            flow.last_used = now_s;
            self.handleIcmpSocketReply(key, flow.last_seq, buf[0..n]);
            emitted = true;
        }
        return emitted;
    }

    fn completeTcpConnect(self: *MiniNat, key: TcpKey, flow: *TcpFlow, now_s: i64) bool {
        net_compat.getsockoptError(flow.socket) catch {
            const emitted = self.tcpSendRst(key, flow.rcv_nxt);
            _ = self.removeTcpFlow(key);
            return emitted;
        };
        const emitted = self.tcpSendSynAck(key, flow, flow.snd_nxt);
        flow.snd_nxt +%= 1;
        flow.snd_una = flow.snd_nxt;
        flow.state = .established;
        flow.last_used = now_s;
        const rx_ok = !self.rx_paused.load(.acquire);
        self.updateTcpReactor(flow, rx_ok);
        return emitted;
    }

    const TcpStepResult = struct {
        emitted: bool = false,
        remove: bool = false,
    };

    /// Batch-drain up to min(window_room, buf_room, recv_buf.len) bytes from
    /// a ready host TCP socket in one recv() syscall and emit all resulting
    /// MSS segments (or one GSO super-segment when gso_enabled).
    fn drainTcpSocket(
        self: *MiniNat,
        key: TcpKey,
        flow: *TcpFlow,
        recv_buf: []u8,
        now_s: i64,
        now_ns: i64,
        rx_ok: *bool,
    ) TcpStepResult {
        var result = TcpStepResult{};
        const in_flight = flow.snd_nxt -% flow.snd_una;
        const eff_wnd: u32 = @min(@max(flow.snd_wnd, @as(u32, 1)), @as(u32, SND_BUF_MAX));
        if (!rx_ok.* or flow.flags.host_eof or in_flight >= eff_wnd or
            flow.snd_buf.len >= SND_BUF_MAX) return result;

        const window_room: usize = @intCast(eff_wnd - in_flight);
        const buf_room: usize = SND_BUF_MAX - flow.snd_buf.len;
        const use_gso = self.gsoActive();
        const cap_limit: usize = if (use_gso)
            @min(recv_buf.len, TCP_GSO_MAX_PAYLOAD)
        else
            @min(recv_buf.len, TCP_RECV_BATCH_MAX);
        const want = @min(@min(window_room, buf_room), cap_limit);
        if (want == 0) return result;

        const n = net_compat.recv(flow.socket, recv_buf[0..want], 0) catch |e| {
            if (e != error.WouldBlock) {
                result.emitted = self.tcpSend(key, flow.snd_nxt, flow.rcv_nxt, TCP_RST | TCP_ACK, &.{});
                result.remove = true;
            }
            return result;
        };
        if (n == 0) {
            flow.flags.host_eof = true;
            return result;
        }
        const data = recv_buf[0..n];
        if (!flow.snd_buf.append(data)) return result;

        // Only emit GSO super-frames when the full Ethernet frame exceeds 1514 bytes
        // (data.len > 1460), matching virtio-net's F_NEEDS_CSUM | GSO_TCPV4 threshold.
        if (use_gso and ETH_HDR + 20 + 20 + data.len > 1514) {
            self.tcpSendGso(key, flow.snd_nxt, flow.rcv_nxt, TCP_PSH | TCP_ACK, data);
            flow.snd_nxt +%= @intCast(data.len);
        } else {
            var offset: usize = 0;
            while (offset < data.len) {
                const seg_len = @min(data.len - offset, TCP_MSS);
                const is_last = (offset + seg_len) == data.len;
                const seg_flags: u8 = if (is_last) TCP_PSH | TCP_ACK else TCP_ACK;
                _ = self.tcpSend(key, flow.snd_nxt, flow.rcv_nxt, seg_flags, data[offset..][0..seg_len]);
                flow.snd_nxt +%= @intCast(seg_len);
                offset += seg_len;
            }
        }
        clearPendingAck(flow);
        if (flow.rt_deadline_ns == 0) flow.rt_deadline_ns = now_ns + flow.rto_ns;
        self.syncTcpTimer(key, flow);
        flow.last_used = now_s;
        result.emitted = true;
        if (self.rx_ready) |check| rx_ok.* = check.call();
        return result;
    }

    fn serviceTcpTimers(
        self: *MiniNat,
        key: TcpKey,
        flow: *TcpFlow,
        now_s: i64,
        now_ns: i64,
    ) bool {
        var emitted = false;
        if (flow.state == .syn_to_guest) {
            if (flow.rt_deadline_ns != 0 and now_ns >= flow.rt_deadline_ns) {
                if (self.tcpSendSynWithWscale(key, flow.snd_una, 0, TCP_SYN)) emitted = true;
                flow.rto_ns = @min(flow.rto_ns * 2, MAX_RTO_NS);
                flow.rt_deadline_ns = now_ns + flow.rto_ns;
                self.syncTcpTimer(key, flow);
            }
            return emitted;
        }
        if (flow.snd_buf.len > 0 and flow.rt_deadline_ns != 0 and now_ns >= flow.rt_deadline_ns) {
            const payload = flow.snd_buf.prefixParts(TCP_MSS);
            if (self.tcpSendParts(
                key,
                flow.snd_una,
                flow.rcv_nxt,
                TCP_PSH | TCP_ACK,
                payload.first,
                payload.second,
            )) emitted = true;
            clearPendingAck(flow);
            flow.rto_ns = @min(flow.rto_ns * 2, MAX_RTO_NS);
            flow.rt_deadline_ns = now_ns + flow.rto_ns;
            flow.last_used = now_s;
            self.syncTcpTimer(key, flow);
        }
        if (flow.flags.ack_pending and now_ns >= flow.ack_deadline_ns) {
            if (self.tcpSendAck(key, flow)) emitted = true;
            clearPendingAck(flow);
            self.syncTcpTimer(key, flow);
        }
        return emitted;
    }

    fn advanceTcpClose(self: *MiniNat, key: TcpKey, flow: *TcpFlow, now_s: i64) ?TcpStepResult {
        if (flow.flags.host_eof and flow.flags.guest_eof and
            !flow.flags.fin_sent and flow.snd_buf.len == 0 and
            flow.snd_una == flow.snd_nxt)
        {
            const emitted = self.tcpSendRst(key, flow.rcv_nxt);
            return .{ .emitted = emitted, .remove = true };
        }
        if (flow.flags.host_eof and !flow.flags.fin_sent and
            flow.snd_buf.len == 0 and flow.snd_una == flow.snd_nxt)
        {
            const emitted = self.tcpSend(key, flow.snd_nxt, flow.rcv_nxt, TCP_FIN | TCP_ACK, &.{});
            clearPendingAck(flow);
            self.syncTcpTimer(key, flow);
            flow.snd_nxt +%= 1;
            flow.flags.fin_sent = true;
            flow.last_used = now_s;
            return .{ .emitted = emitted, .remove = false };
        }
        if (flow.flags.host_eof and flow.flags.guest_eof and
            flow.flags.fin_sent and flow.snd_una == flow.snd_nxt)
        {
            return .{ .emitted = false, .remove = true };
        }
        return null;
    }

    fn pumpUdp(self: *MiniNat, buf: []u8) void {
        const now = nowSeconds();
        self.reapIdleUdp(now);
        var keys: [UDP_FLOW_MAX]UdpKey = undefined;
        var count: usize = 0;
        var iter = self.udp_flows.keyIterator();
        while (iter.next()) |key_ptr| {
            keys[count] = key_ptr.*;
            count += 1;
        }
        for (keys[0..count]) |key| _ = self.pumpUdpFlow(key, buf, now);
    }

    fn pumpIcmp(self: *MiniNat, buf: []u8) void {
        const now = nowSeconds();
        self.reapIdleIcmp(now);
        var keys: [ICMP_FLOW_MAX]IcmpKey = undefined;
        var count: usize = 0;
        var iter = self.icmp_flows.keyIterator();
        while (iter.next()) |key_ptr| {
            keys[count] = key_ptr.*;
            count += 1;
        }
        for (keys[0..count]) |key| _ = self.pumpIcmpFlow(key, buf, now);
    }

    /// Service all TCP flows directly (used by unit tests without pollLoop).
    /// Caller holds flows_mutex. Returns true if any work happened.
    fn pumpTcp(self: *MiniNat, buf: []u8) bool {
        var work = false;
        const now = nowSeconds();
        const now_ns = nowNanos();
        var remove_keys: [TCP_FLOW_MAX]TcpKey = undefined;
        var remove_count: usize = 0;

        var rx_ok = if (self.rx_ready) |rx_ready| rx_ready.call() else true;
        var iter = self.tcp_flows.iterator();
        while (iter.next()) |entry| {
            const key = entry.key_ptr.*;
            const flow = entry.value_ptr;

            const idle = now - flow.last_used > TCP_IDLE_TIMEOUT_S;
            const idle_exempt = flow.state == .established and isInbound(key);
            if (flow.state == .closed or (idle and !idle_exempt)) {
                if (flow.state != .closed) _ = self.tcpSendRst(key, flow.rcv_nxt);
                remove_keys[remove_count] = key;
                remove_count += 1;
                continue;
            }
            if (flow.state == .connecting) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = flow.socket,
                    .events = std.posix.POLL.OUT,
                    .revents = 0,
                }};
                const ready = std.posix.poll(&pfd, 0) catch 0;
                if (ready == 0 or (pfd[0].revents & std.posix.POLL.OUT) == 0) continue;
                net_compat.getsockoptError(flow.socket) catch {
                    _ = self.tcpSendRst(key, flow.rcv_nxt);
                    remove_keys[remove_count] = key;
                    remove_count += 1;
                    continue;
                };
                _ = self.tcpSendSynAck(key, flow, flow.snd_nxt);
                flow.snd_nxt +%= 1;
                flow.snd_una = flow.snd_nxt;
                flow.state = .established;
                flow.last_used = now;
                work = true;
                continue;
            }
            if (flow.state == .syn_to_guest) {
                if (self.serviceTcpTimers(key, flow, now, now_ns)) work = true;
                continue;
            }

            if (flow.snd_buf.len > 0 and flow.rt_deadline_ns != 0 and now_ns >= flow.rt_deadline_ns) {
                const payload = flow.snd_buf.prefixParts(TCP_MSS);
                _ = self.tcpSendParts(
                    key,
                    flow.snd_una,
                    flow.rcv_nxt,
                    TCP_PSH | TCP_ACK,
                    payload.first,
                    payload.second,
                );
                clearPendingAck(flow);
                flow.rto_ns = @min(flow.rto_ns * 2, MAX_RTO_NS);
                flow.rt_deadline_ns = now_ns + flow.rto_ns;
                flow.last_used = now;
                work = true;
            }

            const drained = self.drainTcpSocket(key, flow, buf, now, now_ns, &rx_ok);
            if (drained.emitted) work = true;
            if (drained.remove) {
                remove_keys[remove_count] = key;
                remove_count += 1;
                continue;
            }

            if (flow.flags.ack_pending and now_ns >= flow.ack_deadline_ns) {
                _ = self.tcpSendAck(key, flow);
                clearPendingAck(flow);
                work = true;
            }
            if (self.advanceTcpClose(key, flow, now)) |res| {
                if (res.emitted) work = true;
                if (res.remove) {
                    remove_keys[remove_count] = key;
                    remove_count += 1;
                }
            }
        }

        for (remove_keys[0..remove_count]) |key| {
            if (self.removeTcpFlow(key)) work = true;
        }
        return work;
    }

    /// Accept pending connections on forward listeners and open the
    /// guest-side handshake: the guest sees a SYN from GATEWAY_IP with an
    /// ephemeral source port. Caller holds flows_mutex.
    fn pumpAccept(self: *MiniNat) bool {
        var work = false;
        for (self.listeners.items) |l| {
            if (self.pumpAcceptListener(l)) work = true;
        }
        return work;
    }

    fn pumpAcceptListener(self: *MiniNat, l: Listener) bool {
        var work = false;
        while (true) {
            const sock = net_compat.accept(l.socket) catch break;
            if (self.inbound_activity) |activity| activity.call();
            if (self.tcp_flows.count() >= TCP_FLOW_MAX) {
                net_compat.socketClose(sock);
                break;
            }
            // Inbound flows never idle-reap once established (see
            // pumpTcp); kernel keepalive is what eventually detects a
            // peer that vanished without closing.
            net_compat.setKeepAlive(sock);
            const key = self.allocInboundKey(l.guest_port) orelse {
                net_compat.socketClose(sock);
                break;
            };
            var flow = TcpFlow{
                .socket = sock,
                .state = .syn_to_guest,
                .snd_nxt = 0x2000,
                .snd_una = 0x2000,
                .rt_deadline_ns = nowNanos() + INITIAL_RTO_NS,
                .rcv_nxt = 0, // learned from the guest's SYN-ACK
                .last_used = nowSeconds(),
            };
            flow.snd_buf = self.createTcpSendBuffer() catch {
                net_compat.socketClose(sock);
                break;
            };
            self.tcp_flows.put(key, flow) catch {
                self.releaseTcpSendBuffer(&flow.snd_buf);
                net_compat.socketClose(sock);
                break;
            };
            const stored = self.tcp_flows.getPtr(key).?;
            self.registerTcpFlow(key, stored, false);
            self.syncTcpTimer(key, stored);
            self.noteIdleDeadline(stored.last_used + TCP_IDLE_TIMEOUT_S + 1);
            _ = self.tcpSendSynWithWscale(key, 0x2000, 0, TCP_SYN);
            stored.snd_nxt +%= 1; // SYN consumes a seq
            work = true;
        }
        return work;
    }

    /// Inbound flows use RFC 2544 benchmark addresses as synthetic peers.
    /// The range is reserved from public routing, so it cannot alias a real
    /// Internet destination reached by a guest application.
    fn isInbound(key: TcpKey) bool {
        const ip = ipToInt(key.remote_ip);
        return ip >= INBOUND_IP_FIRST and ip <= INBOUND_IP_LAST;
    }

    /// Pick an unused synthetic peer tuple for an inbound flow.
    /// Caller holds flows_mutex.
    fn allocInboundKey(self: *MiniNat, guest_port: u16) ?TcpKey {
        var attempts: u32 = 0;
        while (attempts < 16384) : (attempts += 1) {
            const ip = self.next_inbound_ip;
            const port = self.next_inbound_port;
            if (port == 65535) {
                self.next_inbound_port = 49152;
                self.next_inbound_ip = if (self.next_inbound_ip == INBOUND_IP_LAST)
                    INBOUND_IP_FIRST
                else
                    self.next_inbound_ip + 1;
            } else {
                self.next_inbound_port = port + 1;
            }
            const key = TcpKey{
                .guest_port = guest_port,
                .remote_ip = intToIp(ip),
                .remote_port = port,
            };
            if (!self.tcp_flows.contains(key)) return key;
        }
        return null;
    }

    fn ipToInt(ip: [4]u8) u32 {
        return @as(u32, ip[0]) << 24 |
            @as(u32, ip[1]) << 16 |
            @as(u32, ip[2]) << 8 |
            ip[3];
    }

    fn intToIp(ip: u32) [4]u8 {
        return .{
            @truncate(ip >> 24),
            @truncate(ip >> 16),
            @truncate(ip >> 8),
            @truncate(ip),
        };
    }

    /// Build remote → guest UDP frame.
    fn replyUdp(self: *MiniNat, key: UdpKey, payload: []const u8) void {
        const total = ETH_HDR + 20 + 8 + payload.len;
        var fallback: [2048 + 42]u8 = undefined;
        if (total > fallback.len) return;
        const reply_buffer = self.acquireReply(&fallback, total) orelse return;
        const out = reply_buffer.frame;

        // Ethernet: to guest
        @memcpy(out[0..6], &GUEST_MAC);
        @memcpy(out[6..12], &GATEWAY_MAC);
        std.mem.writeInt(u16, out[12..14], ETHERTYPE_IP, .big);

        const ip = out[ETH_HDR..];
        @memset(ip[0..20], 0);
        ip[0] = 0x45;
        std.mem.writeInt(u16, ip[2..4], @intCast(20 + 8 + payload.len), .big);
        ip[8] = 64;
        ip[9] = 17;
        @memcpy(ip[12..16], &key.remote_ip);
        @memcpy(ip[16..20], &GUEST_IP);
        const ip_csum = checksum(ip[0..20]);
        std.mem.writeInt(u16, ip[10..12], ip_csum, .big);

        const udp = out[ETH_HDR + 20 ..];
        std.mem.writeInt(u16, udp[0..2], key.remote_port, .big);
        std.mem.writeInt(u16, udp[2..4], key.guest_port, .big);
        std.mem.writeInt(u16, udp[4..6], @intCast(8 + payload.len), .big);
        std.mem.writeInt(u16, udp[6..8], 0, .big); // checksum disabled

        @memcpy(out[ETH_HDR + 28 ..][0..payload.len], payload);

        self.commitReply(reply_buffer);
    }

    /// Build remote → guest ICMP echo reply frame. `icmp_msg` is whatever
    /// the host's DGRAM ICMP socket handed back; the id/seq are stamped
    /// with the guest's original values since the kernel may have
    /// rewritten the id on the way out for its own demuxing.
    /// Handle bytes read from a DGRAM ICMP flow socket. macOS/BSD hand
    /// back the full IP packet (header + ICMP message) on recvfrom, not
    /// just the ICMP part like UDP recvfrom does — skip the IP header
    /// before reframing for the guest.
    fn handleIcmpSocketReply(self: *MiniNat, key: IcmpKey, seq: u16, raw: []const u8) void {
        if (raw.len < 20 or raw[0] >> 4 != 4) return;
        const rihl: usize = @as(usize, raw[0] & 0x0F) * 4;
        if (raw.len <= rihl) return;
        self.replyIcmp(key, seq, raw[rihl..]);
    }

    fn replyIcmp(self: *MiniNat, key: IcmpKey, seq: u16, icmp_msg: []const u8) void {
        if (icmp_msg.len < 8) return;
        if (icmp_msg[0] != 0) return; // only relay echo replies

        const total = ETH_HDR + 20 + icmp_msg.len;
        var fallback: [2048 + 42]u8 = undefined;
        if (total > fallback.len) return;
        const reply_buffer = self.acquireReply(&fallback, total) orelse return;
        const out = reply_buffer.frame;

        @memcpy(out[0..6], &GUEST_MAC);
        @memcpy(out[6..12], &GATEWAY_MAC);
        std.mem.writeInt(u16, out[12..14], ETHERTYPE_IP, .big);

        const ip = out[ETH_HDR..];
        @memset(ip[0..20], 0);
        ip[0] = 0x45;
        std.mem.writeInt(u16, ip[2..4], @intCast(20 + icmp_msg.len), .big);
        ip[8] = 64;
        ip[9] = 1; // icmp
        @memcpy(ip[12..16], &key.remote_ip);
        @memcpy(ip[16..20], &GUEST_IP);
        const ip_csum = checksum(ip[0..20]);
        std.mem.writeInt(u16, ip[10..12], ip_csum, .big);

        const icmp = out[ETH_HDR + 20 ..][0..icmp_msg.len];
        @memcpy(icmp, icmp_msg);
        std.mem.writeInt(u16, icmp[4..6], key.id, .big);
        std.mem.writeInt(u16, icmp[6..8], seq, .big);
        std.mem.writeInt(u16, icmp[2..4], 0, .big);
        const icmp_csum = checksum(icmp);
        std.mem.writeInt(u16, icmp[2..4], icmp_csum, .big);

        self.commitReply(reply_buffer);
    }

    // =========================================================================
    // TCP (user-mode proxy)
    // =========================================================================

    const TCP_FIN: u8 = 0x01;
    const TCP_SYN: u8 = 0x02;
    const TCP_RST: u8 = 0x04;
    const TCP_PSH: u8 = 0x08;
    const TCP_ACK: u8 = 0x10;

    /// Parse RFC 7323 TCP Window Scale option (Kind=3, Length=3) from TCP options.
    fn parseTcpWindowScale(options: []const u8) ?u4 {
        var i: usize = 0;
        while (i < options.len) {
            const kind = options[i];
            if (kind == 0) break; // EOL
            if (kind == 1) {
                i += 1; // NOP
                continue;
            }
            if (i + 1 >= options.len) break;
            const len = options[i + 1];
            if (len < 2 or i + len > options.len) break;
            if (kind == 3 and len == 3) {
                return @intCast(@min(options[i + 2], 14));
            }
            i += len;
        }
        return null;
    }

    fn handleTcp(self: *MiniNat, frame: []const u8, ihl: usize) bool {
        const tcp_off = ETH_HDR + ihl;
        if (frame.len < tcp_off + 20) return false;
        const ip = frame[ETH_HDR..];
        const dst_ip = ip[16..20];
        // On-net destinations are never proxied outbound — but replies on
        // inbound (port-forwarded) flows are addressed to GATEWAY_IP, so
        // they must still reach the flow lookup below.
        const on_net = std.mem.eql(u8, dst_ip[0..3], GATEWAY_IP[0..3]);

        const tcp = frame[tcp_off..];
        const src_port = std.mem.readInt(u16, tcp[0..2], .big);
        const dst_port = std.mem.readInt(u16, tcp[2..4], .big);
        const seq = std.mem.readInt(u32, tcp[4..8], .big);
        const ack = std.mem.readInt(u32, tcp[8..12], .big);
        const data_off: usize = @as(usize, (tcp[12] >> 4)) * 4;
        const flags = tcp[13];
        const wnd: u32 = std.mem.readInt(u16, tcp[14..16], .big);
        if (data_off < 20 or tcp_off + data_off > frame.len) return false;

        const ip_total: usize = std.mem.readInt(u16, ip[2..4], .big);
        const frame_end: usize = if (ip_total >= ihl + data_off and ETH_HDR + ip_total <= frame.len)
            ETH_HDR + ip_total
        else
            frame.len;
        const payload = frame[tcp_off + data_off .. frame_end];
        const options = tcp[20..data_off];

        const key = TcpKey{
            .guest_port = src_port,
            .remote_ip = dst_ip[0..4].*,
            .remote_port = dst_port,
        };

        var poll_set_changed = false;
        self.flows_mutex.lockUncancelable(global.io());
        defer {
            self.flows_mutex.unlock(global.io());
            if (poll_set_changed and self.ingress_socket == null) self.wakePoll();
        }

        if (flags & TCP_SYN != 0 and flags & TCP_ACK == 0) {
            if (!on_net) {
                const guest_ws = parseTcpWindowScale(options);
                const open_res = self.tcpOpen(key, seq, wnd, guest_ws);
                poll_set_changed = open_res.poll_set_changed;
                return open_res.emitted;
            }
            return false;
        }

        const flow = self.tcp_flows.getPtr(key) orelse {
            // Unknown connection: RST it so the guest gives up quickly.
            // (Not for on-net packets — the gateway itself runs no
            // services; silence matches the old drop behavior.)
            if (!on_net and flags & TCP_RST == 0) {
                return self.tcpSendRst(key, seq +% @as(u32, @intCast(payload.len)));
            }
            return false;
        };
        flow.last_used = nowSeconds();

        if (flags & TCP_RST != 0) {
            if (self.removeTcpFlow(key)) poll_set_changed = true;
            return false;
        }

        // Inbound flow: the guest's SYN-ACK completes the handshake.
        if (flow.state == .syn_to_guest) {
            if (flags & TCP_SYN != 0 and flags & TCP_ACK != 0) {
                flow.rcv_nxt = seq +% 1; // guest SYN consumes a seq
                if (parseTcpWindowScale(options)) |ws| {
                    flow.snd_wscale = ws;
                    flow.flags.wscale_negotiated = true;
                }
                flow.snd_wnd = @max(wnd, 1); // SYN-ACK window is unscaled (RFC 7323)
                flow.snd_una = flow.snd_nxt;
                flow.rt_deadline_ns = 0;
                flow.rto_ns = INITIAL_RTO_NS;
                flow.state = .established;
                self.syncTcpTimer(key, flow);
                const emitted = self.tcpSendAck(key, flow);
                self.updateTcpReactor(flow, !self.rx_paused.load(.acquire));
                poll_set_changed = true;
                return emitted;
            }
            return false;
        }

        // Retransmitted guest SYN-ACK on an established inbound flow (e.g. when
        // our final handshake ACK was lost): SYN windows are never scaled
        // (RFC 7323 §2.2), so update snd_wnd unscaled and re-emit our ACK.
        if (flow.state == .established and
            (flags & (TCP_SYN | TCP_ACK)) == (TCP_SYN | TCP_ACK) and
            seq +% 1 == flow.rcv_nxt)
        {
            flow.snd_wnd = @max(wnd, 1);
            const emitted = self.tcpSendAck(key, flow);
            if (!flow.flags.poll_read and !self.rx_paused.load(.acquire) and
                tcpCanReceiveFromHost(flow))
            {
                self.updateTcpReactor(flow, true);
            }
            return emitted;
        }

        var emitted = false;

        // Process the guest's acknowledgement of host→guest data: free
        // acked bytes from the retransmit buffer and track the guest's
        // advertised receive window (the flow control we must honor).
        if (flags & TCP_ACK != 0) {
            const was_poll_read = flow.flags.poll_read;
            if (self.processGuestAck(key, flow, ack, wnd)) emitted = true;
            if (flow.rt_deadline_ns != 0) {
                const current_poll = self.poll_deadline_ns.load(.acquire);
                if (current_poll == 0 or flow.rt_deadline_ns < current_poll) {
                    poll_set_changed = true;
                }
            }
            const rx_paused = self.rx_paused.load(.acquire);
            if (rx_paused) {
                poll_set_changed = true;
            } else if (!was_poll_read and tcpCanReceiveFromHost(flow)) {
                self.updateTcpReactor(flow, true);
            }
        }

        // Relay any guest payload to the host socket (only new bytes, and
        // only once the host side is connected). One non-blocking send;
        // ACK only what actually went through and let the guest retransmit
        // the rest. Never spin here — this runs on the vCPU thread under
        // the machine lock, so a blocking send would freeze the guest.
        if (payload.len > 0 and seq == flow.rcv_nxt and flow.state == .established) {
            const sent = trySend(flow.socket, payload);
            if (sent > 0) {
                const ack_was_pending = flow.flags.ack_pending;
                flow.rcv_nxt +%= @intCast(sent);
                if (ack_was_pending) {
                    if (self.tcpSendAck(key, flow)) emitted = true;
                    clearPendingAck(flow);
                    self.syncTcpTimer(key, flow);
                } else {
                    const deadline = nowNanos() + DELAYED_ACK_NS;
                    flow.flags.ack_pending = true;
                    flow.ack_deadline_ns = deadline;
                    self.syncTcpTimer(key, flow);
                    const current_poll = self.poll_deadline_ns.load(.acquire);
                    if (current_poll == 0 or deadline < current_poll) {
                        poll_set_changed = true;
                    }
                }
            }
            // If sent < payload.len, we simply don't ACK the tail; the
            // guest's retransmit timer resends it.
        }

        // A FIN is only valid (and consumes its sequence number) once we
        // have acked all preceding data — i.e. the guest didn't retransmit
        // past our rcv_nxt.
        if (!flow.flags.guest_eof and flags & TCP_FIN != 0 and
            seq +% @as(u32, @intCast(payload.len)) == flow.rcv_nxt)
        {
            flow.rcv_nxt +%= 1; // FIN consumes a sequence number
            net_compat.shutdown(flow.socket, .send) catch {};
            if (self.tcpSendAck(key, flow)) emitted = true;
            clearPendingAck(flow);
            self.syncTcpTimer(key, flow);
            flow.flags.guest_eof = true;
            flow.state = .fin_wait;
            self.noteIdleDeadline(flow.last_used + TCP_IDLE_TIMEOUT_S + 1);
            poll_set_changed = true;
        }

        // Advance host-EOF FIN emission or final teardown immediately when a
        // guest ACK drains snd_buf or a guest FIN completes a mutual close, so
        // flows never stall waiting for an armed reactor event or idle timeout.
        if (self.advanceTcpClose(key, flow, nowSeconds())) |res| {
            if (res.emitted) emitted = true;
            if (res.remove) {
                _ = self.removeTcpFlow(key);
                return emitted;
            }
        }
        return emitted;
    }

    /// Apply a guest ACK to a flow's host→guest send state: retire acked
    /// bytes from the retransmit buffer, track the advertised window, and
    /// fast-retransmit on the third duplicate ACK. Caller holds flows_mutex.
    fn processGuestAck(self: *MiniNat, key: TcpKey, flow: *TcpFlow, ack: u32, wnd: u32) bool {
        const scaled_wnd = @as(u32, wnd) << flow.snd_wscale;
        flow.snd_wnd = @max(scaled_wnd, 1);
        const outstanding = flow.snd_nxt -% flow.snd_una;
        const acked = ack -% flow.snd_una;

        if (acked == 0) {
            // Duplicate ACK: three in a row ⇒ retransmit immediately rather
            // than waiting for the RTO (fast retransmit).
            if (outstanding > 0) {
                flow.dup_acks +%= 1;
                if (flow.dup_acks >= 3 and flow.snd_buf.len > 0) {
                    const payload = flow.snd_buf.prefixParts(TCP_MSS);
                    const emitted = self.tcpSendParts(
                        key,
                        flow.snd_una,
                        flow.rcv_nxt,
                        TCP_PSH | TCP_ACK,
                        payload.first,
                        payload.second,
                    );
                    clearPendingAck(flow);
                    flow.rt_deadline_ns = nowNanos() + flow.rto_ns;
                    self.syncTcpTimer(key, flow);
                    flow.dup_acks = 0;
                    return emitted;
                }
            }
            return false;
        }
        // Ignore acks for data we never sent (stale or wrapped).
        if (acked > outstanding) return false;

        // New data acknowledged — drop it from the front of the buffer.
        const drop = @min(@as(usize, acked), flow.snd_buf.len);
        if (drop > 0) flow.snd_buf.consume(drop);
        flow.snd_una = ack;
        flow.dup_acks = 0;
        flow.rto_ns = INITIAL_RTO_NS; // forward progress resets the backoff
        flow.rt_deadline_ns = if (flow.snd_una == flow.snd_nxt) 0 else nowNanos() + flow.rto_ns;
        self.syncTcpTimer(key, flow);
        return false;
    }

    /// One non-blocking send; returns bytes accepted by the socket (0 on
    /// EAGAIN or a dead peer). Uses the raw syscall because std.posix.send
    /// maps ENOTCONN/EPIPE to unreachable, which a NAT proxy must tolerate
    /// (races with connect completion and peer close). Must never block:
    /// the caller runs on the vCPU thread under the machine lock, and the
    /// TCP proxy relies on the guest to retransmit anything not acked.
    fn trySend(socket: std.posix.socket_t, data: []const u8) usize {
        const rc = std.posix.system.send(
            socket,
            data.ptr,
            data.len,
            std.posix.MSG.NOSIGNAL,
        );
        const signed: isize = @bitCast(rc);
        if (signed >= 0) return @intCast(signed);
        return 0; // EAGAIN / ENOTCONN / EPIPE / ECONNRESET
    }

    const TcpOpenResult = struct {
        poll_set_changed: bool = false,
        emitted: bool = false,
    };

    fn tcpOpen(
        self: *MiniNat,
        key: TcpKey,
        guest_seq: u32,
        guest_wnd: u32,
        guest_wscale: ?u4,
    ) TcpOpenResult {
        var removed = false;
        if (self.tcp_flows.getPtr(key)) |existing| {
            // Preserve the flow on a retransmitted initial SYN (same ISN, no
            // guest payload/FIN yet): ignore cleanly while .connecting, and
            // re-emit SYN-ACK when .established with no data sent yet.
            // Otherwise tear down the stale flow before opening a fresh one so
            // sockets, tcp_slots, and pooled send buffers never leak.
            if (existing.rcv_nxt == guest_seq +% 1 and !existing.flags.guest_eof) {
                if (existing.state == .connecting) {
                    existing.last_used = nowSeconds();
                    return .{};
                }
                if (existing.state == .established) {
                    existing.last_used = nowSeconds();
                    if (existing.snd_buf.len == 0 and !existing.flags.fin_sent and
                        existing.snd_una == existing.snd_nxt)
                    {
                        const syn_seq = existing.snd_nxt -% 1;
                        return .{ .emitted = self.tcpSendSynAck(key, existing, syn_seq) };
                    }
                    return .{};
                }
            }
            removed = self.removeTcpFlow(key);
        }
        if (self.tcp_flows.count() >= TCP_FLOW_MAX) return .{ .poll_set_changed = removed };

        const sock = net_compat.socketCreate(
            std.posix.AF.INET,
            std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK,
            0,
        ) catch return .{ .poll_set_changed = removed };

        var addr = std.posix.sockaddr.in{
            .port = std.mem.nativeToBig(u16, key.remote_port),
            .addr = @bitCast(key.remote_ip),
        };
        net_compat.connect(sock, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.in)) catch |err| {
            // EINPROGRESS is expected for a nonblocking connect.
            if (err != error.WouldBlock and err != error.ConnectionPending) {
                net_compat.socketClose(sock);
                return .{ .poll_set_changed = removed };
            }
        };

        // Our ISN is arbitrary; use a fixed base plus the guest seq for
        // variety (determinism is fine for a single-host proxy).
        var flow = TcpFlow{
            .socket = sock,
            .state = .connecting,
            .snd_wscale = guest_wscale orelse 0,
            .snd_nxt = 0x1000,
            .snd_una = 0x1000,
            .snd_wnd = @max(guest_wnd, 1),
            .rcv_nxt = guest_seq +% 1, // SYN consumes a sequence number
            .last_used = nowSeconds(),
            .flags = .{ .wscale_negotiated = guest_wscale != null },
        };
        flow.snd_buf = self.createTcpSendBuffer() catch {
            net_compat.socketClose(sock);
            return .{ .poll_set_changed = removed };
        };
        self.tcp_flows.put(key, flow) catch {
            self.releaseTcpSendBuffer(&flow.snd_buf);
            net_compat.socketClose(sock);
            return .{ .poll_set_changed = removed };
        };
        const stored = self.tcp_flows.getPtr(key).?;
        self.registerTcpFlow(key, stored, !self.rx_paused.load(.acquire));
        self.noteIdleDeadline(stored.last_used + TCP_IDLE_TIMEOUT_S + 1);
        // SYN-ACK is sent once the host connect completes (pollLoop).
        return .{ .poll_set_changed = true };
    }

    fn tcpSendSynAck(self: *MiniNat, key: TcpKey, flow: *const TcpFlow, seq: u32) bool {
        if (flow.flags.wscale_negotiated) {
            return self.tcpSendSynWithWscale(key, seq, flow.rcv_nxt, TCP_SYN | TCP_ACK);
        }
        return self.tcpSend(key, seq, flow.rcv_nxt, TCP_SYN | TCP_ACK, &.{});
    }

    /// Send a bare ACK for the current rcv_nxt/snd_nxt.
    fn tcpSendAck(self: *MiniNat, key: TcpKey, flow: *TcpFlow) bool {
        return self.tcpSend(key, flow.snd_nxt, flow.rcv_nxt, TCP_ACK, &.{});
    }

    fn clearPendingAck(flow: *TcpFlow) void {
        flow.flags.ack_pending = false;
        flow.ack_deadline_ns = 0;
    }

    fn tcpSendRst(self: *MiniNat, key: TcpKey, ack: u32) bool {
        return self.tcpSend(key, 0, ack, TCP_RST | TCP_ACK, &.{});
    }

    /// Emit a SYN or SYN-ACK carrying the 4-byte RFC 7323 Window Scale option.
    fn tcpSendSynWithWscale(
        self: *MiniNat,
        key: TcpKey,
        seq: u32,
        ack: u32,
        flags: u8,
    ) bool {
        const total = ETH_HDR + 20 + 24;
        var fallback: [ETH_HDR + 20 + 24]u8 = undefined;
        const reply_buffer = self.acquireReply(&fallback, total) orelse return false;
        const out = reply_buffer.frame;

        @memcpy(out[0..6], &GUEST_MAC);
        @memcpy(out[6..12], &GATEWAY_MAC);
        std.mem.writeInt(u16, out[12..14], ETHERTYPE_IP, .big);

        const ip = out[ETH_HDR..];
        @memset(ip[0..20], 0);
        ip[0] = 0x45;
        std.mem.writeInt(u16, ip[2..4], @intCast(20 + 24), .big);
        ip[8] = 64;
        ip[9] = 6; // TCP
        @memcpy(ip[12..16], &key.remote_ip);
        @memcpy(ip[16..20], &GUEST_IP);
        std.mem.writeInt(u16, ip[10..12], checksum(ip[0..20]), .big);

        const tcp = out[ETH_HDR + 20 ..];
        @memset(tcp[0..24], 0);
        std.mem.writeInt(u16, tcp[0..2], key.remote_port, .big);
        std.mem.writeInt(u16, tcp[2..4], key.guest_port, .big);
        std.mem.writeInt(u32, tcp[4..8], seq, .big);
        std.mem.writeInt(u32, tcp[8..12], ack, .big);
        tcp[12] = 6 << 4; // data offset = 6 words (24 bytes)
        tcp[13] = flags;
        std.mem.writeInt(u16, tcp[14..16], 0xFFFF, .big);
        tcp[20] = 3; // Kind = Window Scale
        tcp[21] = 3; // Length = 3
        tcp[22] = OUR_WSCALE;
        tcp[23] = 1; // NOP padding to 4-byte boundary
        std.mem.writeInt(
            u16,
            tcp[16..18],
            tcpChecksum(key.remote_ip, GUEST_IP, tcp[0..24]),
            .big,
        );

        self.commitReply(reply_buffer);
        return true;
    }

    /// Emit one multi-MSS GSO TCPv4 super-segment (up to 65,495 B payload).
    /// Leaves the un-inverted IPv4 TCP pseudo-header sum (including tcp_len) in
    /// tcp[16..18] per VirtIO 1.2 §5.1.6.3 / Linux tcp_gso_segment so
    /// virtio-net can deliver it with VIRTIO_NET_HDR_F_NEEDS_CSUM + GSO_TCPV4
    /// without touching payload bytes for checksums.
    fn tcpSendGso(
        self: *MiniNat,
        key: TcpKey,
        seq: u32,
        ack: u32,
        flags: u8,
        payload: []const u8,
    ) void {
        assert(payload.len <= TCP_GSO_MAX_PAYLOAD);
        const total = ETH_HDR + 20 + 20 + payload.len;
        assert(total > 1514);
        if (self.reply_reserve == null) {
            // Fallback without lease storage: segment into MSS frames.
            var offset: usize = 0;
            while (offset < payload.len) {
                const seg_len = @min(payload.len - offset, TCP_MSS);
                const seg_flags: u8 = if (offset + seg_len == payload.len) flags else TCP_ACK;
                _ = self.tcpSend(key, seq +% @as(u32, @intCast(offset)), ack, seg_flags, payload[offset..][0..seg_len]);
                offset += seg_len;
            }
            return;
        }
        const lease = self.reply_reserve.?.call(total) orelse return;
        assert(lease.frame.len == total);
        const out = lease.frame;

        @memcpy(out[0..6], &GUEST_MAC);
        @memcpy(out[6..12], &GATEWAY_MAC);
        std.mem.writeInt(u16, out[12..14], ETHERTYPE_IP, .big);

        const ip = out[ETH_HDR..];
        @memset(ip[0..20], 0);
        ip[0] = 0x45;
        std.mem.writeInt(u16, ip[2..4], @intCast(20 + 20 + payload.len), .big);
        ip[8] = 64;
        ip[9] = 6; // TCP
        @memcpy(ip[12..16], &key.remote_ip);
        @memcpy(ip[16..20], &GUEST_IP);
        std.mem.writeInt(u16, ip[10..12], checksum(ip[0..20]), .big);

        const tcp = out[ETH_HDR + 20 ..];
        @memset(tcp[0..20], 0);
        std.mem.writeInt(u16, tcp[0..2], key.remote_port, .big);
        std.mem.writeInt(u16, tcp[2..4], key.guest_port, .big);
        std.mem.writeInt(u32, tcp[4..8], seq, .big);
        std.mem.writeInt(u32, tcp[8..12], ack, .big);
        tcp[12] = 5 << 4;
        tcp[13] = flags;
        std.mem.writeInt(u16, tcp[14..16], 0xFFFF, .big);
        const tcp_len: u16 = @intCast(20 + payload.len);
        std.mem.writeInt(
            u16,
            tcp[16..18],
            tcpPseudoHeaderGsoCsum(key.remote_ip, GUEST_IP, tcp_len),
            .big,
        );
        @memcpy(tcp[20..][0..payload.len], payload);

        self.reply_commit.?.call(lease);
    }

    fn tcpPseudoHeaderGsoCsum(src_ip: [4]u8, dst_ip: [4]u8, tcp_len: u16) u16 {
        var sum: u32 = 0;
        sum += (@as(u32, src_ip[0]) << 8) | src_ip[1];
        sum += (@as(u32, src_ip[2]) << 8) | src_ip[3];
        sum += (@as(u32, dst_ip[0]) << 8) | dst_ip[1];
        sum += (@as(u32, dst_ip[2]) << 8) | dst_ip[3];
        sum += 6; // IPPROTO_TCP
        sum += tcp_len;
        while (sum >> 16 != 0) sum = (sum & 0xFFFF) + (sum >> 16);
        return @truncate(sum);
    }

    /// Build and deliver one remote → guest TCP segment.
    fn tcpSend(
        self: *MiniNat,
        key: TcpKey,
        seq: u32,
        ack: u32,
        flags: u8,
        payload: []const u8,
    ) bool {
        assert(payload.len <= TCP_MSS);
        assert(payload.len <= std.math.maxInt(u16));
        return self.tcpSendParts(key, seq, ack, flags, payload, &.{});
    }

    fn tcpSendParts(
        self: *MiniNat,
        key: TcpKey,
        seq: u32,
        ack: u32,
        flags: u8,
        payload_first: []const u8,
        payload_second: []const u8,
    ) bool {
        assert(payload_first.len <= TCP_MSS);
        assert(payload_second.len <= TCP_MSS - payload_first.len);
        const payload_len = payload_first.len + payload_second.len;
        const total = ETH_HDR + 20 + 20 + payload_len;
        var fallback: [ETH_HDR + 20 + 20 + TCP_MSS]u8 = undefined;
        const reply_buffer = self.acquireReply(&fallback, total) orelse return false;
        const out = reply_buffer.frame;

        @memcpy(out[0..6], &GUEST_MAC);
        @memcpy(out[6..12], &GATEWAY_MAC);
        std.mem.writeInt(u16, out[12..14], ETHERTYPE_IP, .big);

        const ip = out[ETH_HDR..];
        @memset(ip[0..20], 0);
        ip[0] = 0x45;
        std.mem.writeInt(u16, ip[2..4], @intCast(20 + 20 + payload_len), .big);
        ip[8] = 64;
        ip[9] = 6; // TCP
        @memcpy(ip[12..16], &key.remote_ip);
        @memcpy(ip[16..20], &GUEST_IP);
        std.mem.writeInt(u16, ip[10..12], checksum(ip[0..20]), .big);

        const tcp = out[ETH_HDR + 20 ..];
        @memset(tcp[0..20], 0);
        std.mem.writeInt(u16, tcp[0..2], key.remote_port, .big);
        std.mem.writeInt(u16, tcp[2..4], key.guest_port, .big);
        std.mem.writeInt(u32, tcp[4..8], seq, .big);
        std.mem.writeInt(u32, tcp[8..12], ack, .big);
        tcp[12] = 5 << 4; // data offset = 5 words
        tcp[13] = flags;
        std.mem.writeInt(u16, tcp[14..16], 0xFFFF, .big); // window
        @memcpy(tcp[20..][0..payload_first.len], payload_first);
        @memcpy(tcp[20 + payload_first.len ..][0..payload_second.len], payload_second);
        std.mem.writeInt(
            u16,
            tcp[16..18],
            tcpChecksum(key.remote_ip, GUEST_IP, tcp[0 .. 20 + payload_len]),
            .big,
        );

        self.commitReply(reply_buffer);
        return true;
    }

    /// TCP checksum over the pseudo-header + segment.
    fn tcpChecksum(src_ip: [4]u8, dst_ip: [4]u8, segment: []const u8) u16 {
        var sum: u32 = 0;
        sum += (@as(u32, src_ip[0]) << 8) | src_ip[1];
        sum += (@as(u32, src_ip[2]) << 8) | src_ip[3];
        sum += (@as(u32, dst_ip[0]) << 8) | dst_ip[1];
        sum += (@as(u32, dst_ip[2]) << 8) | dst_ip[3];
        sum += 6; // protocol
        sum += @intCast(segment.len);
        sum += sumBE(segment);
        return fold(sum);
    }

    fn handleIcmp(self: *MiniNat, frame: []const u8, ihl: usize) bool {
        const ip = frame[ETH_HDR..];
        const dst_ip = ip[16..20];

        const icmp_off = ETH_HDR + ihl;
        if (frame.len < icmp_off + 8) return false;
        if (frame[icmp_off] != 8) return false; // echo request only

        // Arbitrary remote host: forward the echo request via a real
        // (unprivileged) ICMP socket instead of faking a local reply.
        if (!std.mem.eql(u8, dst_ip, &GATEWAY_IP) and !std.mem.eql(u8, dst_ip, &DNS_IP)) {
            if (dst_ip[0] == 255) return false; // broadcast
            const icmp = frame[icmp_off..];
            const id = std.mem.readInt(u16, icmp[4..6], .big);
            const seq = std.mem.readInt(u16, icmp[6..8], .big);
            self.forwardIcmp(dst_ip[0..4].*, id, seq, icmp[8..]);
            return false;
        }

        // Echo reply: swap MACs and IPs, flip type, fix checksums.
        var fallback: [1600]u8 = undefined;
        if (frame.len > fallback.len) return false;
        const reply_buffer = self.acquireReply(&fallback, frame.len) orelse return false;
        const out = reply_buffer.frame;
        @memcpy(out[0..frame.len], frame);

        @memcpy(out[0..6], frame[6..12]);
        @memcpy(out[6..12], &GATEWAY_MAC);
        const oip = out[ETH_HDR..frame.len];
        @memcpy(oip[12..16], dst_ip); // src = who was pinged
        @memcpy(oip[16..20], ip[12..16]); // dst = guest
        oip[8] = 64; // ttl
        std.mem.writeInt(u16, oip[10..12], 0, .big);
        const ip_csum = checksum(oip[0..ihl]);
        std.mem.writeInt(u16, oip[10..12], ip_csum, .big);

        const oicmp = out[icmp_off..frame.len];
        oicmp[0] = 0; // echo reply
        std.mem.writeInt(u16, oicmp[2..4], 0, .big);
        const icmp_csum = checksum(oicmp);
        std.mem.writeInt(u16, oicmp[2..4], icmp_csum, .big);

        self.commitReply(reply_buffer);
        return true;
    }

    // =========================================================================
    // DHCP
    // =========================================================================

    fn handleDhcp(self: *MiniNat, frame: []const u8, bootp: []const u8) bool {
        if (bootp.len < 240) return false;
        if (bootp[0] != 1) return false; // BOOTREQUEST
        if (!std.mem.eql(u8, bootp[236..240], &[_]u8{ 0x63, 0x82, 0x53, 0x63 })) return false;

        // Find DHCP message type option (53)
        var msg_type: u8 = 0;
        var i: usize = 240;
        while (i + 2 <= bootp.len) {
            const opt = bootp[i];
            if (opt == 0xFF) break;
            if (opt == 0) {
                i += 1;
                continue;
            }
            const olen = bootp[i + 1];
            if (i + 2 + olen > bootp.len) break;
            if (opt == 53 and olen >= 1) msg_type = bootp[i + 2];
            i += 2 + olen;
        }

        const reply_type: u8 = switch (msg_type) {
            1 => 2, // DISCOVER -> OFFER
            3 => 5, // REQUEST -> ACK
            else => return false,
        };

        const bootp_len: usize = 300;
        const total = ETH_HDR + 20 + 8 + bootp_len;
        assert(bootp_len >= 240);
        assert(total <= 590);
        var fallback: [590]u8 = undefined;
        const reply_buffer = self.acquireReply(&fallback, total) orelse return false;
        const out = reply_buffer.frame;
        @memset(out, 0);

        const xid = bootp[4..8];
        const chaddr = bootp[28..44];

        // BOOTP reply
        const b = out[ETH_HDR + 28 .. total];
        b[0] = 2; // BOOTREPLY
        b[1] = 1; // ethernet
        b[2] = 6; // hlen
        @memcpy(b[4..8], xid);
        @memcpy(b[16..20], &GUEST_IP); // yiaddr
        @memcpy(b[20..24], &GATEWAY_IP); // siaddr
        @memcpy(b[28..44], chaddr);
        @memcpy(b[236..240], &[_]u8{ 0x63, 0x82, 0x53, 0x63 });
        var o: usize = 240;
        o = putOpt(b, o, 53, &.{reply_type});
        o = putOpt(b, o, 54, &GATEWAY_IP); // server id
        o = putOpt(b, o, 51, &.{ 0, 1, 0x51, 0x80 }); // lease 86400s
        o = putOpt(b, o, 1, &NETMASK);
        o = putOpt(b, o, 3, &GATEWAY_IP); // router
        o = putOpt(b, o, 6, &DNS_IP); // dns
        b[o] = 0xFF;
        o += 1;
        assert(o <= bootp_len);

        // Ethernet: broadcast reply (guest may not have its IP yet)
        @memcpy(out[0..6], frame[6..12]);
        @memcpy(out[6..12], &GATEWAY_MAC);
        std.mem.writeInt(u16, out[12..14], ETHERTYPE_IP, .big);

        // IPv4
        const ip = out[ETH_HDR..];
        ip[0] = 0x45;
        std.mem.writeInt(u16, ip[2..4], @intCast(20 + 8 + bootp_len), .big);
        ip[8] = 64; // ttl
        ip[9] = 17; // udp
        @memcpy(ip[12..16], &GATEWAY_IP);
        @memcpy(ip[16..20], &[_]u8{ 255, 255, 255, 255 });
        const ip_csum = checksum(ip[0..20]);
        std.mem.writeInt(u16, ip[10..12], ip_csum, .big);

        // UDP (checksum 0 = disabled)
        const udp = out[ETH_HDR + 20 ..];
        std.mem.writeInt(u16, udp[0..2], 67, .big);
        std.mem.writeInt(u16, udp[2..4], 68, .big);
        std.mem.writeInt(u16, udp[4..6], @intCast(8 + bootp_len), .big);

        self.commitReply(reply_buffer);
        return true;
    }

    fn putOpt(buf: []u8, offset: usize, opt: u8, data: []const u8) usize {
        buf[offset] = opt;
        buf[offset + 1] = @intCast(data.len);
        @memcpy(buf[offset + 2 ..][0..data.len], data);
        return offset + 2 + data.len;
    }

    /// RFC 1071 Internet checksum.
    fn checksum(data: []const u8) u16 {
        return fold(sumBE(data));
    }

    /// Ones-complement fold of an unfolded accumulator into the final 16-bit
    /// Internet checksum: wrap the carries back in, then invert.
    fn fold(acc: u32) u16 {
        var sum = acc;
        while (sum >> 16 != 0) sum = (sum & 0xFFFF) + (sum >> 16);
        return @truncate(~sum);
    }

    /// Sum of the big-endian 16-bit words in `data` (RFC 1071), returned
    /// *unfolded* so callers can add pseudo-header terms before folding.
    ///
    /// A big-endian word at an even offset weights its high byte by 256 and
    /// its low byte by 1, so the whole word sum is
    /// `256*Σ(even-offset bytes) + Σ(odd-offset bytes)`. That decomposition
    /// lets us widen and add a full vector of bytes each iteration, then split
    /// the even/odd lanes once at the end — the classic SIMD shape (broadcast,
    /// wide loop, reduce, scalar remainder). Bytes are ≤255 and real frames are
    /// ≤64 KiB, so the u32 lanes never overflow.
    fn sumBE(data: []const u8) u32 {
        // Accumulate into u16 lanes for up to 255 chunks (255*255 = 65025 <= 65535)
        // before widening once to u32, halving vector widening work on NEON/SSE.
        const lanes = comptime std.simd.suggestVectorLength(u8) orelse 16;
        comptime if (lanes % 2 != 0) @compileError("sumBE requires an even vector width");
        const Bytes = @Vector(lanes, u8);
        const Mid = @Vector(lanes, u16);
        const Wide = @Vector(lanes, u32);
        const even_mask: Wide = comptime blk: {
            var m: [lanes]u32 = undefined;
            for (&m, 0..) |*x, k| x.* = if (k % 2 == 0) 1 else 0;
            break :blk m;
        };

        var acc: Wide = @splat(0);
        var i: usize = 0;
        while (i + lanes <= data.len) {
            var block_acc: Mid = @splat(0);
            const block_end = @min(data.len, i + 255 * lanes);
            while (i + lanes <= block_end) : (i += lanes) {
                const chunk: Bytes = data[i..][0..lanes].*;
                block_acc += @as(Mid, chunk);
            }
            acc += @as(Wide, block_acc);
        }

        // Reduce: total = Σ all bytes, even = Σ even-offset bytes.
        // 256*Σeven + Σodd == total + 255*Σeven.
        const total: u32 = @reduce(.Add, acc);
        const even: u32 = @reduce(.Add, acc * even_mask);
        var sum: u32 = total + 255 * even;

        // Scalar remainder. `i` is a multiple of `lanes` (even), so the tail
        // offsets keep the same even/odd parity as the whole buffer.
        while (i + 1 < data.len) : (i += 2) {
            sum += (@as(u32, data[i]) << 8) | data[i + 1];
        }
        if (i < data.len) sum += @as(u32, data[i]) << 8;
        return sum;
    }
};

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

var test_replies: std.ArrayListUnmanaged([]u8) = .empty;
var test_alloc: std.mem.Allocator = undefined;
var test_reply_lease: [2048 + 42]u8 = undefined;
var test_reply_lease_len: usize = 0;
var test_reply_lease_committed: bool = false;
var async_udp_reply_seen = std.atomic.Value(bool).init(false);

fn testReply(frame: []const u8, _: ?*anyopaque) void {
    const copy = test_alloc.dupe(u8, frame) catch return;
    test_replies.append(test_alloc, copy) catch {};
}

fn testReplyReserve(frame_len: usize, userdata: ?*anyopaque) ?ReplyLease {
    assert(userdata == null);
    assert(frame_len > 0);
    if (frame_len > test_reply_lease.len) return null;
    return .{ .frame = test_reply_lease[0..frame_len], .token = 42 };
}

fn testReplyCommit(lease: ReplyLease, userdata: ?*anyopaque) void {
    assert(userdata == null);
    assert(lease.token == 42);
    assert(lease.frame.ptr == test_reply_lease[0..].ptr);
    test_reply_lease_len = lease.frame.len;
    test_reply_lease_committed = true;
}

fn clearReplies() void {
    for (test_replies.items) |r| test_alloc.free(r);
    test_replies.deinit(test_alloc);
    test_replies = .empty;
}

fn asyncUdpReply(frame: []const u8, userdata: ?*anyopaque) void {
    assert(userdata == null);
    const payload_offset = ETH_HDR + 20 + 8;
    if (frame.len >= payload_offset and std.mem.eql(u8, frame[payload_offset..], "pong")) {
        async_udp_reply_seen.store(true, .release);
    }
}

fn testSleepMs(duration_ms: u64) void {
    std.Io.Clock.Duration.sleep(.{
        .raw = .{ .nanoseconds = duration_ms * std.time.ns_per_ms },
        .clock = .awake,
    }, global.io()) catch {};
}

test "mininat: idle poll has no periodic timer deadline" {
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer {
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
    }
    try nat.initPoll();
    defer nat.deinitPoll();

    const wait = nat.buildPollWait();
    try testing.expectEqual(@as(usize, 1), wait.fd_count);
    try testing.expectEqual(@as(i32, -1), wait.timeout_ms);
}

test "mininat: socket readiness wakes the event-driven UDP relay" {
    const server = try net_compat.socketCreate(
        std.posix.AF.INET,
        std.posix.SOCK.DGRAM | std.posix.SOCK.NONBLOCK,
        0,
    );
    defer net_compat.socketClose(server);
    var server_addr = std.posix.sockaddr.in{
        .port = 0,
        .addr = std.mem.nativeToBig(u32, 0x7F000001),
    };
    try net_compat.bind(server, @ptrCast(&server_addr), @sizeOf(std.posix.sockaddr.in));
    var server_addr_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.in);
    try testing.expect(std.c.getsockname(
        server,
        @ptrCast(&server_addr),
        &server_addr_len,
    ) == 0);

    var nat = MiniNat.init(testing.allocator, Reply.initRaw(asyncUdpReply, null));
    try nat.start();
    defer nat.stop();
    async_udp_reply_seen.store(false, .release);
    nat.forwardUdp(
        49_152,
        .{ 127, 0, 0, 1 },
        std.mem.bigToNative(u16, server_addr.port),
        "ping",
    );

    var source_addr: std.posix.sockaddr.in = undefined;
    var source_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.in);
    var request: [16]u8 = undefined;
    var received = false;
    for (0..200) |_| {
        const len = net_compat.recvfrom(
            server,
            &request,
            0,
            @ptrCast(&source_addr),
            &source_len,
        ) catch 0;
        if (len > 0) {
            try testing.expectEqualStrings("ping", request[0..len]);
            _ = try net_compat.sendto(
                server,
                "pong",
                0,
                @ptrCast(&source_addr),
                source_len,
            );
            received = true;
            break;
        }
        testSleepMs(1);
    }
    try testing.expect(received);
    for (0..200) |_| {
        if (async_udp_reply_seen.load(.acquire)) break;
        testSleepMs(1);
    }
    try testing.expect(async_udp_reply_seen.load(.acquire));
}

test "mininat: ARP request for gateway gets a reply" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    nat.setReplyLease(ReplyReserve.initRaw(testReplyReserve, null), ReplyCommit.initRaw(testReplyCommit, null));
    test_reply_lease_len = 0;
    test_reply_lease_committed = false;
    defer {
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
    }

    var req: [42]u8 = undefined;
    @memset(&req, 0);
    @memset(req[0..6], 0xFF); // broadcast
    @memcpy(req[6..12], &[_]u8{ 0x52, 0x54, 0, 0x12, 0x34, 0x56 });
    std.mem.writeInt(u16, req[12..14], ETHERTYPE_ARP, .big);
    const arp = req[14..];
    std.mem.writeInt(u16, arp[0..2], 1, .big);
    std.mem.writeInt(u16, arp[2..4], ETHERTYPE_IP, .big);
    arp[4] = 6;
    arp[5] = 4;
    std.mem.writeInt(u16, arp[6..8], 1, .big); // request
    @memcpy(arp[8..14], req[6..12]);
    @memcpy(arp[14..18], &GUEST_IP);
    @memcpy(arp[24..28], &GATEWAY_IP);

    nat.handleFrame(&req);
    try testing.expectEqual(@as(usize, 0), test_replies.items.len);
    try testing.expect(test_reply_lease_committed);
    try testing.expectEqual(@as(usize, ETH_HDR + 28), test_reply_lease_len);
    const rep = test_reply_lease[0..test_reply_lease_len];
    try testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, rep[20..22], .big)); // ARP reply
    try testing.expect(std.mem.eql(u8, rep[22..28], &GATEWAY_MAC)); // sender hw
}

test "mininat: UDP reply is built directly in leased RX storage" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    nat.setReplyLease(ReplyReserve.initRaw(testReplyReserve, null), ReplyCommit.initRaw(testReplyCommit, null));
    test_reply_lease_len = 0;
    test_reply_lease_committed = false;
    defer {
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
    }

    var payload: [1400]u8 = undefined;
    for (&payload, 0..) |*byte, index| byte.* = @truncate(index);
    const key = UdpKey{
        .guest_port = 49152,
        .remote_ip = .{ 1, 1, 1, 1 },
        .remote_port = 53,
    };
    nat.replyUdp(key, &payload);

    const total = ETH_HDR + 20 + 8 + payload.len;
    try testing.expect(test_reply_lease_committed);
    try testing.expectEqual(total, test_reply_lease_len);
    try testing.expectEqual(@as(usize, 0), test_replies.items.len);
    try testing.expectEqualSlices(u8, &payload, test_reply_lease[ETH_HDR + 28 .. total]);
}

test "mininat: DHCP DISCOVER gets an OFFER with our lease" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    nat.setReplyLease(ReplyReserve.initRaw(testReplyReserve, null), ReplyCommit.initRaw(testReplyCommit, null));
    test_reply_lease_len = 0;
    test_reply_lease_committed = false;
    defer {
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
    }

    var req: [ETH_HDR + 20 + 8 + 244]u8 = undefined;
    @memset(&req, 0);
    @memset(req[0..6], 0xFF);
    @memcpy(req[6..12], &[_]u8{ 0x52, 0x54, 0, 0x12, 0x34, 0x56 });
    std.mem.writeInt(u16, req[12..14], ETHERTYPE_IP, .big);
    const ip = req[ETH_HDR..];
    ip[0] = 0x45;
    ip[9] = 17;
    const udp = req[ETH_HDR + 20 ..];
    std.mem.writeInt(u16, udp[0..2], 68, .big);
    std.mem.writeInt(u16, udp[2..4], 67, .big);
    const bootp = req[ETH_HDR + 28 ..];
    bootp[0] = 1; // BOOTREQUEST
    @memcpy(bootp[236..240], &[_]u8{ 0x63, 0x82, 0x53, 0x63 });
    bootp[240] = 53;
    bootp[241] = 1;
    bootp[242] = 1; // DISCOVER
    bootp[243] = 0xFF;

    nat.handleFrame(&req);
    try testing.expectEqual(@as(usize, 0), test_replies.items.len);
    try testing.expect(test_reply_lease_committed);
    try testing.expectEqual(@as(usize, ETH_HDR + 20 + 8 + 300), test_reply_lease_len);
    const rep = test_reply_lease[0..test_reply_lease_len];
    const rbootp = rep[ETH_HDR + 28 ..];
    try testing.expectEqual(@as(u8, 2), rbootp[0]); // BOOTREPLY
    try testing.expect(std.mem.eql(u8, rbootp[16..20], &GUEST_IP)); // yiaddr
    try testing.expectEqual(@as(u8, 2), rbootp[242]); // OFFER
    try testing.expectEqual(@as(u16, 0), MiniNat.checksum(rep[ETH_HDR .. ETH_HDR + 20]));
}

test "mininat: ICMP echo to gateway gets a reply" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    nat.setReplyLease(ReplyReserve.initRaw(testReplyReserve, null), ReplyCommit.initRaw(testReplyCommit, null));
    test_reply_lease_len = 0;
    test_reply_lease_committed = false;
    defer {
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
    }

    var req: [ETH_HDR + 20 + 12]u8 = undefined;
    @memset(&req, 0);
    @memcpy(req[0..6], &GATEWAY_MAC);
    @memcpy(req[6..12], &[_]u8{ 0x52, 0x54, 0, 0x12, 0x34, 0x56 });
    std.mem.writeInt(u16, req[12..14], ETHERTYPE_IP, .big);
    const ip = req[ETH_HDR..];
    ip[0] = 0x45;
    std.mem.writeInt(u16, ip[2..4], 20 + 12, .big);
    ip[9] = 1; // icmp
    @memcpy(ip[12..16], &GUEST_IP);
    @memcpy(ip[16..20], &GATEWAY_IP);
    const icmp = req[ETH_HDR + 20 ..];
    icmp[0] = 8; // echo request

    nat.handleFrame(&req);
    try testing.expectEqual(@as(usize, 0), test_replies.items.len);
    try testing.expect(test_reply_lease_committed);
    try testing.expectEqual(req.len, test_reply_lease_len);
    const rep = test_reply_lease[0..test_reply_lease_len];
    try testing.expectEqual(@as(u8, 0), rep[ETH_HDR + 20]); // echo reply
    try testing.expect(std.mem.eql(u8, rep[ETH_HDR + 12 ..][0..4], &GATEWAY_IP));
    try testing.expect(std.mem.eql(u8, rep[ETH_HDR + 16 ..][0..4], &GUEST_IP));
    try testing.expectEqual(@as(u16, 0), MiniNat.checksum(rep[ETH_HDR .. ETH_HDR + 20]));
    try testing.expectEqual(@as(u16, 0), MiniNat.checksum(rep[ETH_HDR + 20 ..]));
}

test "mininat: ICMP echo to a remote host is reframed for the guest" {
    // Regression test: macOS/BSD DGRAM ICMP sockets hand recvfrom() the
    // full IP packet (header + ICMP message), not just the ICMP message
    // like UDP recvfrom does. handleIcmpSocketReply must skip that IP
    // header — otherwise every remote ping reply is silently dropped
    // (the IP header's first byte, 0x45, fails the "is this an echo
    // reply" type==0 check).
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    nat.setReplyLease(ReplyReserve.initRaw(testReplyReserve, null), ReplyCommit.initRaw(testReplyCommit, null));
    test_reply_lease_len = 0;
    test_reply_lease_committed = false;
    defer {
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
    }

    const remote_ip = [4]u8{ 8, 8, 8, 8 };
    const key = IcmpKey{ .remote_ip = remote_ip, .id = 0x1234 };

    // Simulate exactly what recvfrom() on the DGRAM ICMP socket returns:
    // a 20-byte IPv4 header followed by an ICMP echo reply.
    var raw: [20 + 8 + 5]u8 = undefined;
    @memset(&raw, 0);
    raw[0] = 0x45; // version 4, IHL 5 (20-byte header)
    @memcpy(raw[12..16], &remote_ip);
    const icmp = raw[20..];
    icmp[0] = 0; // echo reply
    icmp[1] = 0; // code
    std.mem.writeInt(u16, icmp[4..6], 0x9999, .big); // kernel-rewritten id
    std.mem.writeInt(u16, icmp[6..8], 7, .big); // kernel/remote seq
    @memcpy(icmp[8..13], "hello");

    nat.handleIcmpSocketReply(key, 42, &raw);

    try testing.expectEqual(@as(usize, 0), test_replies.items.len);
    try testing.expect(test_reply_lease_committed);
    try testing.expectEqual(@as(usize, ETH_HDR + 20 + 13), test_reply_lease_len);
    const rep = test_reply_lease[0..test_reply_lease_len];
    try testing.expect(std.mem.eql(u8, rep[ETH_HDR + 12 ..][0..4], &remote_ip));
    try testing.expect(std.mem.eql(u8, rep[ETH_HDR + 16 ..][0..4], &GUEST_IP));
    const rep_icmp = rep[ETH_HDR + 20 ..];
    try testing.expectEqual(@as(u8, 0), rep_icmp[0]); // echo reply
    // id/seq are stamped with the guest's originals, not the kernel's.
    try testing.expectEqual(@as(u16, 0x1234), std.mem.readInt(u16, rep_icmp[4..6], .big));
    try testing.expectEqual(@as(u16, 42), std.mem.readInt(u16, rep_icmp[6..8], .big));
    try testing.expect(std.mem.eql(u8, rep_icmp[8..13], "hello"));
}

test "mininat: SIMD checksum matches a scalar reference at every length/parity" {
    // Straight, unvectorized RFC 1071 sum — the oracle the SIMD path must equal.
    const ref = struct {
        fn sum(data: []const u8) u16 {
            var s: u32 = 0;
            var i: usize = 0;
            while (i + 1 < data.len) : (i += 2) {
                s += (@as(u32, data[i]) << 8) | data[i + 1];
            }
            if (i < data.len) s += @as(u32, data[i]) << 8;
            while (s >> 16 != 0) s = (s & 0xFFFF) + (s >> 16);
            return @truncate(~s);
        }
    }.sum;

    var buf: [600]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = @truncate(i * 131 + 7); // varied, non-trivial

    // Sweep lengths across the vector boundary and both parities, and vary the
    // start offset so lane alignment differs run to run.
    for (0..buf.len) |len| {
        for ([_]usize{ 0, 1, 3 }) |off| {
            if (off + len > buf.len) continue;
            const slice = buf[off .. off + len];
            try testing.expectEqual(ref(slice), MiniNat.checksum(slice));
        }
    }
}

test "mininat: checksum of a known IPv4 header is correct" {
    // Canonical RFC-1071 worked example (checksum field zeroed).
    var hdr = [_]u8{
        0x45, 0x00, 0x00, 0x73, 0x00, 0x00, 0x40, 0x00,
        0x40, 0x11, 0x00, 0x00, 0xc0, 0xa8, 0x00, 0x01,
        0xc0, 0xa8, 0x00, 0xc7,
    };
    try testing.expectEqual(@as(u16, 0xb861), MiniNat.checksum(&hdr));
    // Writing the checksum back in makes the header sum to zero (checks to 0xffff).
    std.mem.writeInt(u16, hdr[10..12], 0xb861, .big);
    try testing.expectEqual(@as(u16, 0), MiniNat.checksum(&hdr));
}

fn buildGuestTcpFrame(
    buf: *[54 + 64]u8,
    guest_port: u16,
    dst_port: u16,
    seq: u32,
    ack: u32,
    flags: u8,
    payload: []const u8,
) []const u8 {
    const total = 54 + payload.len;
    @memset(buf[0..total], 0);
    @memcpy(buf[0..6], &GATEWAY_MAC);
    @memcpy(buf[6..12], &[_]u8{ 0x52, 0x54, 0, 0x12, 0x34, 0x56 });
    std.mem.writeInt(u16, buf[12..14], ETHERTYPE_IP, .big);
    const ip = buf[14..];
    ip[0] = 0x45;
    std.mem.writeInt(u16, ip[2..4], @intCast(40 + payload.len), .big);
    ip[9] = 6; // TCP
    @memcpy(ip[12..16], &GUEST_IP);
    const inbound_ip = MiniNat.intToIp(INBOUND_IP_FIRST);
    @memcpy(ip[16..20], &inbound_ip);
    const tcp = buf[34..];
    std.mem.writeInt(u16, tcp[0..2], guest_port, .big);
    std.mem.writeInt(u16, tcp[2..4], dst_port, .big);
    std.mem.writeInt(u32, tcp[4..8], seq, .big);
    std.mem.writeInt(u32, tcp[8..12], ack, .big);
    tcp[12] = 5 << 4;
    tcp[13] = flags;
    @memcpy(tcp[20..][0..payload.len], payload);
    return buf[0..total];
}

test "mininat: Unix listener forwards only to its configured guest port" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var path_buffer: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "/tmp/bobrvm-mininat-{x}.sock", .{
        @intFromPtr(&path_buffer),
    });

    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer {
        var flows = nat.tcp_flows.valueIterator();
        while (flows.next()) |flow| {
            net_compat.socketClose(flow.socket);
            flow.deinit(testing.allocator);
        }
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
        for (nat.listeners.items) |listener| net_compat.socketClose(listener.socket);
        nat.listeners.deinit(testing.allocator);
        MiniNat.unlinkUnixSocket(path);
    }
    try nat.addUnixForward(path, 2375);

    const client = try net_compat.socketCreate(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    defer net_compat.socketClose(client);
    var address: std.posix.sockaddr.un = undefined;
    @memset(std.mem.asBytes(&address), 0);
    address.family = std.posix.AF.UNIX;
    @memcpy(address.path[0..path.len], path);
    const address_len = @offsetOf(std.posix.sockaddr.un, "path") + path.len + 1;
    if (@hasField(std.posix.sockaddr.un, "len")) address.len = @intCast(address_len);
    try net_compat.connect(client, @ptrCast(&address), @intCast(address_len));

    var accepted = false;
    var tries: u32 = 0;
    while (!accepted and tries < 200) : (tries += 1) {
        nat.flows_mutex.lockUncancelable(global.io());
        accepted = nat.pumpAccept();
        nat.flows_mutex.unlock(global.io());
        if (!accepted) {
            std.Io.Clock.Duration.sleep(.{
                .raw = .{ .nanoseconds = 5 * std.time.ns_per_ms },
                .clock = .awake,
            }, global.io()) catch {};
        }
    }
    try testing.expect(accepted);
    try testing.expectEqual(@as(usize, 1), test_replies.items.len);
    try testing.expectEqual(
        @as(u16, 2375),
        std.mem.readInt(u16, test_replies.items[0][36..38], .big),
    );
}

test "mininat: automatic forwards use loopback and recover from occupied ports" {
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer nat.stop();
    const first_port = try nat.addForward(.{
        .host_port = 0,
        .guest_port = 22,
        .automatic = true,
    });
    try testing.expect(first_port != 0);
    var address: std.posix.sockaddr.in = undefined;
    var length: std.posix.socklen_t = @sizeOf(@TypeOf(address));
    try testing.expectEqual(@as(c_int, 0), std.c.getsockname(
        nat.listeners.items[0].socket,
        @ptrCast(&address),
        &length,
    ));
    try testing.expectEqual(std.mem.nativeToBig(u32, 0x7f000001), address.addr);
    try testing.expectEqual(first_port, std.mem.bigToNative(u16, address.port));
    try testing.expectError(error.Unexpected, nat.addForward(.{
        .host_port = first_port,
        .guest_port = 22,
    }));
    const fallback_port = try nat.addForward(.{
        .host_port = first_port,
        .guest_port = 22,
        .automatic = true,
    });
    try testing.expect(fallback_port != first_port);
    try testing.expect(fallback_port != 0);
    _ = try nat.addForward(.{ .host_port = 0, .guest_port = 80, .allow_lan = true });
    try testing.expectEqual(@as(c_int, 0), std.c.getsockname(
        nat.listeners.items[2].socket,
        @ptrCast(&address),
        &length,
    ));
    try testing.expectEqual(@as(u32, 0), address.addr);
}

test "mininat: port forward — accept, handshake, and guest->host relay" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer {
        var titer = nat.tcp_flows.valueIterator();
        while (titer.next()) |flow| {
            net_compat.socketClose(flow.socket);
            flow.deinit(testing.allocator);
        }
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
        for (nat.listeners.items) |l| net_compat.socketClose(l.socket);
        nat.listeners.deinit(testing.allocator);
    }

    // Listener on an ephemeral host port (0 = kernel-assigned).
    _ = try nat.addForward(.{ .host_port = 0, .guest_port = 22 });
    var sa: std.posix.sockaddr.in = undefined;
    var sa_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.in);
    try testing.expect(std.c.getsockname(nat.listeners.items[0].socket, @ptrCast(&sa), &sa_len) == 0);

    // A blocking loopback client connects (lands in the backlog).
    const client = try net_compat.socketCreate(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer net_compat.socketClose(client);
    var dst = std.posix.sockaddr.in{
        .port = sa.port,
        .addr = std.mem.nativeToBig(u32, 0x7F000001), // 127.0.0.1
    };
    try net_compat.connect(client, @ptrCast(&dst), @sizeOf(std.posix.sockaddr.in));

    // Accept: a SYN to the guest's port 22 from the gateway must go out.
    // Retry briefly — on Darwin the client's connect() can return a moment
    // before the connection lands in the listener's accept queue.
    var accepted = false;
    var tries: u32 = 0;
    while (!accepted and tries < 200) : (tries += 1) {
        nat.flows_mutex.lockUncancelable(global.io());
        accepted = nat.pumpAccept();
        nat.flows_mutex.unlock(global.io());
        if (!accepted) {
            std.Io.Clock.Duration.sleep(.{
                .raw = .{ .nanoseconds = 5 * std.time.ns_per_ms },
                .clock = .awake,
            }, global.io()) catch {};
        }
    }
    try testing.expect(accepted);
    try testing.expectEqual(@as(usize, 1), nat.tcp_flows.count());
    try testing.expectEqual(@as(usize, 1), test_replies.items.len);
    const syn = test_replies.items[0];
    try testing.expectEqual(@as(u16, 22), std.mem.readInt(u16, syn[36..38], .big)); // dst = guest port
    try testing.expectEqual(MiniNat.TCP_SYN, syn[47]); // flags: SYN only
    const eph_port = std.mem.readInt(u16, syn[34..36], .big);

    // Guest answers SYN-ACK: flow must establish and we must ACK.
    var fbuf: [54 + 64]u8 = undefined;
    const synack = buildGuestTcpFrame(&fbuf, 22, eph_port, 777, 0x2001, MiniNat.TCP_SYN | MiniNat.TCP_ACK, &.{});
    nat.handleFrame(synack);
    const key = TcpKey{
        .guest_port = 22,
        .remote_ip = MiniNat.intToIp(INBOUND_IP_FIRST),
        .remote_port = eph_port,
    };
    const flow = nat.tcp_flows.getPtr(key).?;
    try testing.expectEqual(TcpState.established, flow.state);
    try testing.expectEqual(@as(u32, 778), flow.rcv_nxt);
    try testing.expectEqual(@as(usize, 2), test_replies.items.len);
    const ackf = test_replies.items[1];
    try testing.expectEqual(MiniNat.TCP_ACK, ackf[47]);
    try testing.expectEqual(@as(u32, 778), std.mem.readInt(u32, ackf[42..46], .big));

    // Guest payload is relayed to the host client socket.
    const data = buildGuestTcpFrame(&fbuf, 22, eph_port, 778, 0x2001, MiniNat.TCP_PSH | MiniNat.TCP_ACK, "hello");
    nat.handleFrame(data);
    var rx: [16]u8 = undefined;
    const n = try net_compat.recv(client, &rx, 0);
    try testing.expectEqualStrings("hello", rx[0..n]);
}

test "mininat: host half-close preserves the guest response" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer {
        var flows = nat.tcp_flows.valueIterator();
        while (flows.next()) |flow| {
            net_compat.socketClose(flow.socket);
            flow.deinit(testing.allocator);
        }
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
        nat.listeners.deinit(testing.allocator);
    }

    var sockets: [2]std.posix.socket_t = undefined;
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets),
    );
    const client = sockets[1];
    defer net_compat.socketClose(client);

    const key = TcpKey{
        .guest_port = 2375,
        .remote_ip = MiniNat.intToIp(INBOUND_IP_FIRST),
        .remote_port = 49152,
    };
    var flow = TcpFlow{
        .socket = sockets[0],
        .state = .established,
        .snd_nxt = 0x2001,
        .snd_una = 0x2001,
        .rcv_nxt = 100,
        .last_used = nowSeconds(),
    };
    flow.snd_buf = try TcpSendBuffer.init(testing.allocator);
    try nat.tcp_flows.put(key, flow);

    // Go's HTTP hijack path closes its request half before reading the
    // upgraded response. Forward a FIN, but retain the TCP flow.
    try net_compat.shutdown(client, .send);
    var scratch: [2048]u8 = undefined;
    nat.flows_mutex.lockUncancelable(global.io());
    _ = nat.pumpTcp(&scratch);
    nat.flows_mutex.unlock(global.io());
    try testing.expectEqual(@as(usize, 1), nat.tcp_flows.count());
    try testing.expect(nat.tcp_flows.getPtr(key).?.flags.fin_sent);
    try testing.expectEqual(MiniNat.TCP_FIN | MiniNat.TCP_ACK, test_replies.items[0][47]);

    // The guest may send its complete response after that FIN. Its ACK also
    // acknowledges the translated host FIN (snd_nxt advanced to 0x2002).
    var frame: [54 + 64]u8 = undefined;
    const data = buildGuestTcpFrame(
        &frame,
        2375,
        49152,
        100,
        0x2002,
        MiniNat.TCP_PSH | MiniNat.TCP_ACK,
        "after-fin",
    );
    nat.handleFrame(data);
    var response: [32]u8 = undefined;
    const response_len = try net_compat.recv(client, &response, 0);
    try testing.expectEqualStrings("after-fin", response[0..response_len]);

    const guest_fin = buildGuestTcpFrame(
        &frame,
        2375,
        49152,
        109,
        0x2002,
        MiniNat.TCP_FIN | MiniNat.TCP_ACK,
        &.{},
    );
    nat.handleFrame(guest_fin);
    try testing.expectEqual(@as(usize, 0), try net_compat.recv(client, &response, 0));

    nat.flows_mutex.lockUncancelable(global.io());
    _ = nat.pumpTcp(&scratch);
    nat.flows_mutex.unlock(global.io());
    try testing.expectEqual(@as(usize, 0), nat.tcp_flows.count());
}

test "mininat: guest payload ACK piggybacks on host data and has a deadline" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer {
        var flows = nat.tcp_flows.valueIterator();
        while (flows.next()) |flow| {
            net_compat.socketClose(flow.socket);
            flow.deinit(testing.allocator);
        }
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
        nat.listeners.deinit(testing.allocator);
    }

    var sockets: [2]std.posix.socket_t = undefined;
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets),
    );
    const client = sockets[1];
    defer net_compat.socketClose(client);
    const current = std.c.fcntl(sockets[0], std.c.F.GETFL);
    try testing.expect(current >= 0);
    var socket_flags: std.c.O = @bitCast(@as(u32, @intCast(current)));
    socket_flags.NONBLOCK = true;
    try testing.expect(std.c.fcntl(
        sockets[0],
        std.c.F.SETFL,
        @as(u32, @bitCast(socket_flags)),
    ) >= 0);

    const key = TcpKey{
        .guest_port = 80,
        .remote_ip = MiniNat.intToIp(INBOUND_IP_FIRST),
        .remote_port = 49152,
    };
    var flow = TcpFlow{
        .socket = sockets[0],
        .state = .established,
        .snd_nxt = 0x2001,
        .snd_una = 0x2001,
        .rcv_nxt = 100,
        .last_used = nowSeconds(),
    };
    flow.snd_buf = try TcpSendBuffer.init(testing.allocator);
    try nat.tcp_flows.put(key, flow);

    var frame: [54 + 64]u8 = undefined;
    const response = buildGuestTcpFrame(
        &frame,
        80,
        49152,
        100,
        0x2001,
        MiniNat.TCP_PSH | MiniNat.TCP_ACK,
        "response",
    );
    nat.handleFrame(response);
    var received: [64]u8 = undefined;
    const received_len = try net_compat.recv(client, &received, 0);
    try testing.expectEqualStrings("response", received[0..received_len]);
    try testing.expectEqual(@as(usize, 0), test_replies.items.len);
    try testing.expect(nat.tcp_flows.getPtr(key).?.flags.ack_pending);

    const request = "request";
    try testing.expectEqual(
        @as(isize, request.len),
        std.c.send(client, request.ptr, request.len, std.posix.MSG.NOSIGNAL),
    );
    var scratch: [2048]u8 = undefined;
    try testing.expect(nat.pumpTcp(&scratch));
    try testing.expectEqual(@as(usize, 1), test_replies.items.len);
    try testing.expectEqual(
        MiniNat.TCP_PSH | MiniNat.TCP_ACK,
        test_replies.items[0][47],
    );
    try testing.expect(test_replies.items[0].len > 54);
    try testing.expectEqual(request[0], test_replies.items[0][54]);
    try testing.expect(!nat.tcp_flows.getPtr(key).?.flags.ack_pending);

    // A stream recv may return less than the write. Drain any tail before
    // testing the no-host-data timer path.
    for (0..request.len) |_| _ = nat.pumpTcp(&scratch);
    clearReplies();
    const pending = nat.tcp_flows.getPtr(key).?;
    pending.flags.ack_pending = true;
    pending.ack_deadline_ns = 1;
    try testing.expect(nat.pumpTcp(&scratch));
    try testing.expectEqual(@as(usize, 1), test_replies.items.len);
    try testing.expectEqual(MiniNat.TCP_ACK, test_replies.items[0][47]);
    try testing.expect(!pending.flags.ack_pending);
    try testing.expectEqual(@as(i64, 0), pending.ack_deadline_ns);
}

test "mininat: fully drained inbound close resets guest state" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer {
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
        nat.listeners.deinit(testing.allocator);
    }

    const key = TcpKey{
        .guest_port = 80,
        .remote_ip = MiniNat.intToIp(INBOUND_IP_FIRST),
        .remote_port = 49152,
    };
    var flow = TcpFlow{
        .socket = -1,
        .state = .fin_wait,
        .snd_nxt = 0x2001,
        .snd_una = 0x2001,
        .rcv_nxt = 100,
        .last_used = nowSeconds(),
        .flags = .{ .host_eof = true, .guest_eof = true },
    };
    flow.snd_buf = try TcpSendBuffer.init(testing.allocator);
    try nat.tcp_flows.put(key, flow);

    var scratch: [2048]u8 = undefined;
    try testing.expect(nat.pumpTcp(&scratch));
    try testing.expectEqual(@as(usize, 0), nat.tcp_flows.count());
    try testing.expectEqual(@as(usize, 1), test_replies.items.len);
    try testing.expectEqual(MiniNat.TCP_RST | MiniNat.TCP_ACK, test_replies.items[0][47]);
}

test "mininat: inbound tuple allocator advances its synthetic address" {
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer {
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
    }
    nat.next_inbound_port = 65535;

    const last = nat.allocInboundKey(80).?;
    const next = nat.allocInboundKey(80).?;
    try testing.expectEqual(@as(u16, 65535), last.remote_port);
    try testing.expectEqual(MiniNat.intToIp(INBOUND_IP_FIRST), last.remote_ip);
    try testing.expectEqual(@as(u16, 49152), next.remote_port);
    try testing.expectEqual(MiniNat.intToIp(INBOUND_IP_FIRST + 1), next.remote_ip);
}

test "mininat: idle outbound flow is reaped with an RST to the guest" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer {
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
        nat.listeners.deinit(testing.allocator);
    }

    const key = TcpKey{ .guest_port = 1234, .remote_ip = .{ 93, 184, 216, 34 }, .remote_port = 80 };
    var flow = TcpFlow{
        .socket = @as(std.posix.socket_t, -1), // reap closes it; EBADF is ignored
        .state = .established,
        .snd_nxt = 1000,
        .snd_una = 1000,
        .rcv_nxt = 5000,
        .last_used = 0, // long past TCP_IDLE_TIMEOUT_S
    };
    flow.snd_buf = try TcpSendBuffer.init(testing.allocator);
    try nat.tcp_flows.put(key, flow);

    var scratch: [2048]u8 = undefined;
    nat.flows_mutex.lockUncancelable(global.io());
    _ = nat.pumpTcp(&scratch);
    nat.flows_mutex.unlock(global.io());

    // Flow gone, and the guest was told: the reap used to be silent,
    // leaving the guest with a wedged half-dead connection.
    try testing.expectEqual(@as(usize, 0), nat.tcp_flows.count());
    try testing.expectEqual(@as(usize, 1), test_replies.items.len);
    const rst = test_replies.items[0];
    try testing.expectEqual(MiniNat.TCP_RST | MiniNat.TCP_ACK, rst[47]);
    try testing.expectEqual(@as(u32, 5000), std.mem.readInt(u32, rst[42..46], .big));
}

test "mininat: established inbound flow is exempt from idle reaping" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer {
        var titer = nat.tcp_flows.valueIterator();
        while (titer.next()) |f| f.deinit(testing.allocator);
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
        nat.listeners.deinit(testing.allocator);
    }

    // Inbound = keyed to the synthetic RFC 2544 range.
    // The send window is exactly full so the pump's relay stage doesn't
    // touch the placeholder socket; only the reap logic is under test.
    const key = TcpKey{
        .guest_port = 22,
        .remote_ip = MiniNat.intToIp(INBOUND_IP_FIRST),
        .remote_port = 49200,
    };
    var flow = TcpFlow{
        .socket = @as(std.posix.socket_t, -1),
        .state = .established,
        .snd_nxt = 0x2000 +% 65535,
        .snd_una = 0x2000,
        .rcv_nxt = 900,
        .last_used = 0, // long past TCP_IDLE_TIMEOUT_S
    };
    flow.snd_buf = try TcpSendBuffer.init(testing.allocator);
    try nat.tcp_flows.put(key, flow);

    var scratch: [2048]u8 = undefined;
    nat.flows_mutex.lockUncancelable(global.io());
    _ = nat.pumpTcp(&scratch);
    nat.flows_mutex.unlock(global.io());

    // Still alive, nothing sent: an idle forwarded SSH session survives.
    try testing.expectEqual(@as(usize, 1), nat.tcp_flows.count());
    try testing.expectEqual(@as(usize, 0), test_replies.items.len);
}

test "mininat: one pump removes every closed TCP flow" {
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer {
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
        nat.listeners.deinit(testing.allocator);
    }

    for (0..3) |index| {
        const port: u16 = @intCast(49_152 + index);
        var flow = TcpFlow{
            .socket = -1,
            .state = .closed,
            .snd_nxt = 1,
            .snd_una = 1,
            .rcv_nxt = 1,
            .last_used = nowSeconds(),
        };
        flow.snd_buf = try TcpSendBuffer.init(testing.allocator);
        try nat.tcp_flows.put(.{
            .guest_port = 80,
            .remote_ip = MiniNat.intToIp(INBOUND_IP_FIRST),
            .remote_port = port,
        }, flow);
    }

    var scratch: [2048]u8 = undefined;
    try testing.expect(nat.pumpTcp(&scratch));
    try testing.expectEqual(@as(usize, 0), nat.tcp_flows.count());
}

test "mininat: host EOF is not polled while the guest closes" {
    const flow = TcpFlow{
        .socket = -1,
        .state = .established,
        .snd_nxt = 1,
        .snd_una = 1,
        .rcv_nxt = 1,
        .last_used = 1,
        .flags = .{ .host_eof = true, .fin_sent = true },
    };

    try testing.expectEqual(@as(i16, 0), MiniNat.tcpPollEvents(&flow, true));
}

test "mininat: inbound flow stuck in handshake still idle-reaps" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer {
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
        nat.listeners.deinit(testing.allocator);
    }

    // A guest that never answers the synthetic SYN must not leak flows;
    // only *established* inbound flows are exempt.
    const key = TcpKey{
        .guest_port = 22,
        .remote_ip = MiniNat.intToIp(INBOUND_IP_FIRST),
        .remote_port = 49201,
    };
    var flow = TcpFlow{
        .socket = @as(std.posix.socket_t, -1),
        .state = .syn_to_guest,
        .snd_nxt = 0x2001,
        .snd_una = 0x2000,
        .rcv_nxt = 0,
        .last_used = 0, // long past TCP_IDLE_TIMEOUT_S
    };
    flow.snd_buf = try TcpSendBuffer.init(testing.allocator);
    try nat.tcp_flows.put(key, flow);

    var scratch: [2048]u8 = undefined;
    nat.flows_mutex.lockUncancelable(global.io());
    _ = nat.pumpTcp(&scratch);
    nat.flows_mutex.unlock(global.io());

    try testing.expectEqual(@as(usize, 0), nat.tcp_flows.count());
    try testing.expectEqual(@as(usize, 1), test_replies.items.len);
    try testing.expectEqual(MiniNat.TCP_RST | MiniNat.TCP_ACK, test_replies.items[0][47]);
}

test "mininat: inbound handshake retransmits its synthetic SYN" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer {
        var flows = nat.tcp_flows.valueIterator();
        while (flows.next()) |flow| flow.deinit(testing.allocator);
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
        nat.listeners.deinit(testing.allocator);
    }

    const key = TcpKey{
        .guest_port = 80,
        .remote_ip = MiniNat.intToIp(INBOUND_IP_FIRST),
        .remote_port = 49202,
    };
    var flow = TcpFlow{
        .socket = -1,
        .state = .syn_to_guest,
        .snd_nxt = 0x2001,
        .snd_una = 0x2000,
        .rt_deadline_ns = 1,
        .rcv_nxt = 0,
        .last_used = nowSeconds(),
    };
    flow.snd_buf = try TcpSendBuffer.init(testing.allocator);
    try nat.tcp_flows.put(key, flow);

    var scratch: [2048]u8 = undefined;
    try testing.expect(nat.pumpTcp(&scratch));
    try testing.expectEqual(@as(usize, 1), nat.tcp_flows.count());
    try testing.expectEqual(@as(usize, 1), test_replies.items.len);
    try testing.expectEqual(MiniNat.TCP_SYN, test_replies.items[0][47]);
    try testing.expect(nat.tcp_flows.getPtr(key).?.rt_deadline_ns > 1);
}

test "mininat: guest ACK retires the send buffer, tracks window, fast-retransmits" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    nat.setReplyLease(ReplyReserve.initRaw(testReplyReserve, null), ReplyCommit.initRaw(testReplyCommit, null));
    defer {
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
        nat.listeners.deinit(testing.allocator);
    }

    const key = TcpKey{ .guest_port = 1234, .remote_ip = .{ 93, 184, 216, 34 }, .remote_port = 80 };
    var flow = TcpFlow{
        .socket = @as(std.posix.socket_t, -1), // never touched: we don't recv here
        .state = .established,
        .snd_nxt = 1000,
        .snd_una = 1000,
        .rcv_nxt = 5000,
        .last_used = 0,
    };
    flow.snd_buf = try TcpSendBuffer.init(testing.allocator);
    defer flow.deinit(testing.allocator);

    // Pretend we've sent 3000 unacked bytes to the guest.
    var initial_payload: [3000]u8 = @splat(0xAB);
    try testing.expect(flow.snd_buf.append(&initial_payload));
    flow.snd_nxt = 1000 + 3000;
    flow.rt_deadline_ns = 1;

    // Partial ACK of 1000 bytes: buffer trims, snd_una advances, window tracked,
    // timer stays armed (data still outstanding).
    _ = nat.processGuestAck(key, &flow, 2000, 32768);
    try testing.expectEqual(@as(u32, 2000), flow.snd_una);
    try testing.expectEqual(@as(usize, 2000), flow.snd_buf.len);
    try testing.expectEqual(@as(u32, 32768), flow.snd_wnd);
    try testing.expect(flow.rt_deadline_ns != 0);

    // Full ACK: buffer empties and the retransmit timer disarms.
    _ = nat.processGuestAck(key, &flow, 4000, 65535);
    try testing.expectEqual(@as(u32, 4000), flow.snd_una);
    try testing.expectEqual(@as(usize, 0), flow.snd_buf.len);
    try testing.expectEqual(@as(i64, 0), flow.rt_deadline_ns);

    // Send a fresh segment, then three duplicate ACKs ⇒ one fast retransmit
    // of the oldest unacked byte (seq == snd_una), without waiting for the RTO.
    var fresh_payload: [1400]u8 = @splat(0xCD);
    try testing.expect(flow.snd_buf.append(&fresh_payload));
    flow.snd_nxt = 4000 + 1400;
    flow.rt_deadline_ns = std.math.maxInt(i64); // far future: only a dup-ack can trigger
    clearReplies();
    test_reply_lease_len = 0;
    test_reply_lease_committed = false;
    _ = nat.processGuestAck(key, &flow, 4000, 65535); // dup 1
    _ = nat.processGuestAck(key, &flow, 4000, 65535); // dup 2
    try testing.expectEqual(@as(usize, 0), test_replies.items.len); // not yet
    try testing.expect(nat.processGuestAck(key, &flow, 4000, 65535)); // dup 3 ⇒ retransmit
    try testing.expectEqual(@as(usize, 0), test_replies.items.len);
    try testing.expect(test_reply_lease_committed);
    try testing.expectEqual(@as(usize, 54 + fresh_payload.len), test_reply_lease_len);
    const seg = test_reply_lease[0..test_reply_lease_len];
    try testing.expectEqual(@as(u32, 4000), std.mem.readInt(u32, seg[38..42], .big)); // seq
    try testing.expectEqual(MiniNat.TCP_PSH | MiniNat.TCP_ACK, seg[47]); // flags
    try testing.expectEqualSlices(u8, &fresh_payload, seg[54..]);
    try testing.expectEqual(@as(u16, 0), MiniNat.checksum(seg[14..34]));
    try testing.expectEqual(@as(u16, 0), MiniNat.tcpChecksum(key.remote_ip, GUEST_IP, seg[34..]));
    try testing.expectEqual(@as(u8, 0), flow.dup_acks); // counter reset after retransmit
}

test "TcpSendBuffer sends wrapped retransmit without scratch copy" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    nat.setReplyLease(ReplyReserve.initRaw(testReplyReserve, null), ReplyCommit.initRaw(testReplyCommit, null));
    defer {
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
    }

    var buffer = try TcpSendBuffer.init(testing.allocator);
    defer buffer.deinit(testing.allocator);

    const initial = try testing.allocator.alloc(u8, SND_BUF_MAX);
    defer testing.allocator.free(initial);
    for (initial, 0..) |*byte, i| byte.* = @truncate(i);
    try testing.expect(buffer.append(initial));
    const consumed = SND_BUF_MAX - 535;
    buffer.consume(consumed);

    var appended: [1000]u8 = undefined;
    for (&appended, 0..) |*byte, i| byte.* = @truncate(i + 17);
    try testing.expect(buffer.append(&appended));

    const prefix = buffer.prefixParts(MiniNat.TCP_MSS);
    try testing.expectEqual(@as(usize, 1535), buffer.len);
    try testing.expectEqual(@as(usize, 535), prefix.first.len);
    try testing.expectEqual(@as(usize, 865), prefix.second.len);
    try testing.expectEqual(buffer.storage[consumed..].ptr, prefix.first.ptr);
    try testing.expectEqual(buffer.storage.ptr, prefix.second.ptr);

    test_reply_lease_len = 0;
    test_reply_lease_committed = false;
    const key = TcpKey{
        .guest_port = 1234,
        .remote_ip = .{ 93, 184, 216, 34 },
        .remote_port = 80,
    };
    try testing.expect(nat.tcpSendParts(
        key,
        4000,
        5000,
        MiniNat.TCP_PSH | MiniNat.TCP_ACK,
        prefix.first,
        prefix.second,
    ));

    try testing.expectEqual(@as(usize, 0), test_replies.items.len);
    try testing.expect(test_reply_lease_committed);
    try testing.expectEqual(@as(usize, 54 + MiniNat.TCP_MSS), test_reply_lease_len);
    const payload = test_reply_lease[54..test_reply_lease_len];
    try testing.expectEqualSlices(u8, initial[consumed..], payload[0..535]);
    try testing.expectEqualSlices(u8, appended[0..865], payload[535..]);
    try testing.expectEqual(
        @as(u16, 0),
        MiniNat.tcpChecksum(key.remote_ip, GUEST_IP, test_reply_lease[34..test_reply_lease_len]),
    );
}

test "TcpSendBuffer allocation profile" {
    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    var buffer = try TcpSendBuffer.init(counted.allocator());
    defer buffer.deinit(counted.allocator());

    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(SND_BUF_MAX, counted.allocated_bytes);
}

test "MiniNat TCP send slab checks out and recycles without allocation" {
    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    var nat = MiniNat.init(counted.allocator(), Reply.initRaw(testReply, null));
    defer {
        nat.deinitTcpSendPool();
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
    }
    try nat.initTcpSendPool();

    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(MiniNat.TCP_FLOW_MAX * SND_BUF_MAX, counted.allocated_bytes);
    var first = try nat.createTcpSendBuffer();
    var second = try nat.createTcpSendBuffer();
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expect(first.pool_index != second.pool_index);

    const recycled_index = first.pool_index.?;
    nat.releaseTcpSendBuffer(&first);
    var recycled = try nat.createTcpSendBuffer();
    try testing.expectEqual(recycled_index, recycled.pool_index.?);
    nat.releaseTcpSendBuffer(&recycled);
    nat.releaseTcpSendBuffer(&second);
    try testing.expectEqual(@as(u16, MiniNat.TCP_FLOW_MAX), nat.tcp_send_free_count);

    var all: [MiniNat.TCP_FLOW_MAX]TcpSendBuffer = undefined;
    for (&all) |*buffer| buffer.* = try nat.createTcpSendBuffer();
    try testing.expectEqual(@as(u16, 0), nat.tcp_send_free_count);
    try testing.expectError(error.OutOfMemory, nat.createTcpSendBuffer());
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    for (&all) |*buffer| nat.releaseTcpSendBuffer(buffer);
    try testing.expectEqual(@as(u16, MiniNat.TCP_FLOW_MAX), nat.tcp_send_free_count);
}

test "MiniNat first flow-table inserts allocation profile" {
    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    var nat = MiniNat.init(counted.allocator(), Reply.initRaw(testReply, null));
    defer {
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
    }

    try nat.udp_flows.put(.{ .guest_port = 1, .remote_ip = .{ 1, 1, 1, 1 }, .remote_port = 2 }, .{
        .socket = -1,
        .last_used = 0,
    });
    try nat.tcp_flows.put(.{ .guest_port = 3, .remote_ip = .{ 2, 2, 2, 2 }, .remote_port = 4 }, .{
        .socket = -1,
        .state = .established,
        .snd_nxt = 0,
        .rcv_nxt = 0,
        .last_used = 0,
    });
    try nat.icmp_flows.put(.{ .remote_ip = .{ 3, 3, 3, 3 }, .id = 5 }, .{
        .socket = -1,
        .last_used = 0,
    });

    try testing.expectEqual(@as(usize, 3), counted.allocations);
    try testing.expectEqual(@as(usize, 1296), counted.allocated_bytes);
}

test "MiniNat reserved flow tables fill without allocation" {
    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    var nat = MiniNat.init(counted.allocator(), Reply.initRaw(testReply, null));
    defer {
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
    }
    try nat.reserveFlowTables();
    const allocations = counted.allocations;
    const allocated_bytes = counted.allocated_bytes;

    for (0..MiniNat.UDP_FLOW_MAX) |index| {
        const port: u16 = @intCast(index);
        const udp_key = UdpKey{
            .guest_port = port,
            .remote_ip = .{ 1, 1, 1, 1 },
            .remote_port = 1,
        };
        try nat.udp_flows.put(udp_key, .{
            .socket = -1,
            .last_used = 0,
        });
        const tcp_key = TcpKey{
            .guest_port = port,
            .remote_ip = .{ 2, 2, 2, 2 },
            .remote_port = 2,
        };
        try nat.tcp_flows.put(tcp_key, .{
            .socket = -1,
            .state = .established,
            .snd_nxt = 0,
            .rcv_nxt = 0,
            .last_used = 0,
        });
        try nat.icmp_flows.put(.{ .remote_ip = .{ 3, 3, 3, 3 }, .id = port }, .{
            .socket = -1,
            .last_used = 0,
        });
    }

    try testing.expectEqual(@as(usize, 3), allocations);
    try testing.expectEqual(@as(usize, 78_408), allocated_bytes);
    try testing.expectEqual(allocations, counted.allocations);
    try testing.expectEqual(allocated_bytes, counted.allocated_bytes);
    try testing.expectEqual(MiniNat.UDP_FLOW_MAX, nat.udp_flows.count());
    try testing.expectEqual(MiniNat.TCP_FLOW_MAX, nat.tcp_flows.count());
    try testing.expectEqual(MiniNat.ICMP_FLOW_MAX, nat.icmp_flows.count());

    nat.forwardUdp(60_000, .{ 4, 4, 4, 4 }, 53, "full");
    nat.forwardIcmp(.{ 5, 5, 5, 5 }, 60_000, 1, "full");
    try testing.expectEqual(allocations, counted.allocations);
    try testing.expectEqual(MiniNat.UDP_FLOW_MAX, nat.udp_flows.count());
    try testing.expectEqual(MiniNat.ICMP_FLOW_MAX, nat.icmp_flows.count());
}

fn testSetNonBlocking(fd: c_int) !void {
    const current = std.c.fcntl(fd, std.c.F.GETFL);
    try testing.expect(current >= 0);
    var socket_flags: std.c.O = @bitCast(@as(u32, @intCast(current)));
    socket_flags.NONBLOCK = true;
    try testing.expect(std.c.fcntl(fd, std.c.F.SETFL, @as(u32, @bitCast(socket_flags))) >= 0);
}

test "mininat: batched pumpTcp drains multi-MSS burst and optional GSO super-frame" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer nat.stop();

    var sockets: [2]c_int = undefined;
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets),
    );
    defer net_compat.socketClose(sockets[1]);
    const buf_bytes: c_int = 64 * 1024;
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.setsockopt(sockets[0], std.posix.SOL.SOCKET, std.posix.SO.RCVBUF, &buf_bytes, @sizeOf(c_int)),
    );
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.setsockopt(sockets[1], std.posix.SOL.SOCKET, std.posix.SO.SNDBUF, &buf_bytes, @sizeOf(c_int)),
    );
    try testSetNonBlocking(sockets[0]);

    const key = TcpKey{ .guest_port = 40001, .remote_ip = .{ 93, 184, 216, 34 }, .remote_port = 443 };
    try nat.tcp_flows.put(key, .{
        .socket = sockets[0],
        .state = .established,
        .snd_nxt = 10_000,
        .snd_una = 10_000,
        .snd_wnd = 65_535,
        .snd_buf = try TcpSendBuffer.init(testing.allocator),
        .rcv_nxt = 2000,
        .last_used = nowSeconds(),
    });

    // Write 10 KiB (>7 MSS) into host socket; a single pumpTcp must drain the full burst.
    var payload: [10 * 1024]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @truncate(i *% 37 +% 11);
    const wrote = std.c.send(sockets[1], &payload, payload.len, 0);
    try testing.expectEqual(@as(isize, payload.len), wrote);

    const pump_buf = try testing.allocator.alloc(u8, MiniNat.TCP_GSO_MAX_PAYLOAD);
    defer testing.allocator.free(pump_buf);
    try testing.expect(nat.pumpTcp(pump_buf));

    // Expect ceil(10240 / 1400) = 8 MSS segments, all valid checksums, contiguous seqs.
    try testing.expectEqual(@as(usize, 8), test_replies.items.len);

    var reassembled: [10 * 1024]u8 = undefined;
    var off: usize = 0;
    for (test_replies.items) |seg| {
        try testing.expect(seg.len > 54 and seg.len <= 54 + MiniNat.TCP_MSS);
        try testing.expectEqual(@as(u16, 0), MiniNat.checksum(seg[14..34]));
        try testing.expectEqual(@as(u16, 0), MiniNat.tcpChecksum(key.remote_ip, GUEST_IP, seg[34..]));
        const seq = std.mem.readInt(u32, seg[38..42], .big);
        try testing.expectEqual(@as(u32, 10_000) +% @as(u32, @intCast(off)), seq);
        const body = seg[54..];
        @memcpy(reassembled[off..][0..body.len], body);
        off += body.len;
    }
    try testing.expectEqual(payload.len, off);
    try testing.expectEqualSlices(u8, &payload, &reassembled);

    // Now test GSO mode: a 10 KiB burst emits ONE super-frame with partial pseudo-header checksum.
    clearReplies();
    const LeaseBox = struct {
        buf: [65600]u8 = undefined,
        frames: usize = 0,
        last_len: usize = 0,
        fn reserve(len: usize, ud: ?*anyopaque) ?ReplyLease {
            const box: *@This() = @ptrCast(@alignCast(ud.?));
            if (len > box.buf.len) return null;
            return .{ .frame = box.buf[0..len], .token = 1 };
        }
        fn commit(lease: ReplyLease, ud: ?*anyopaque) void {
            const box: *@This() = @ptrCast(@alignCast(ud.?));
            box.frames += 1;
            box.last_len = lease.frame.len;
        }
    };
    const box = try testing.allocator.create(LeaseBox);
    defer testing.allocator.destroy(box);
    box.* = .{};
    nat.setReplyLease(ReplyReserve.initRaw(LeaseBox.reserve, box), ReplyCommit.initRaw(LeaseBox.commit, box));
    nat.setGsoEnabled(true);

    const flow = nat.tcp_flows.getPtr(key).?;
    _ = nat.processGuestAck(key, flow, 10_000 + @as(u32, @intCast(payload.len)), 65_535);
    const wrote2 = std.c.send(sockets[1], &payload, payload.len, 0);
    try testing.expectEqual(@as(isize, payload.len), wrote2);

    try testing.expect(nat.pumpTcp(pump_buf));
    try testing.expectEqual(@as(usize, 1), box.frames);
    try testing.expectEqual(@as(usize, 54 + payload.len), box.last_len);
    const gso = box.buf[0..box.last_len];
    try testing.expectEqual(@as(u16, 0), MiniNat.checksum(gso[14..34]));
    try testing.expectEqual(
        MiniNat.tcpPseudoHeaderGsoCsum(key.remote_ip, GUEST_IP, @intCast(20 + payload.len)),
        std.mem.readInt(u16, gso[50..52], .big),
    );
    try testing.expectEqualSlices(u8, &payload, gso[54..]);
}

test "mininat: reactor pollLoop dispatches ready TCP flow and invokes batch_notify once per burst" {
    const State = struct {
        frames: std.atomic.Value(usize) = .init(0),
        payload_bytes: std.atomic.Value(usize) = .init(0),
        notifies: std.atomic.Value(usize) = .init(0),

        fn onReply(frame: []const u8, ud: ?*anyopaque) void {
            const s: *@This() = @ptrCast(@alignCast(ud.?));
            _ = s.frames.fetchAdd(1, .acq_rel);
            if (frame.len > 54) _ = s.payload_bytes.fetchAdd(frame.len - 54, .acq_rel);
        }
        fn onBatch(ud: ?*anyopaque) void {
            const s: *@This() = @ptrCast(@alignCast(ud.?));
            _ = s.notifies.fetchAdd(1, .acq_rel);
        }
    };
    var state = State{};
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(State.onReply, &state));
    defer nat.stop();
    nat.setBatchNotify(callback_binding.Binding0(void).initRaw(State.onBatch, &state));

    var sockets: [2]c_int = undefined;
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets),
    );
    defer net_compat.socketClose(sockets[1]);
    const buf_bytes: c_int = 64 * 1024;
    _ = std.c.setsockopt(sockets[0], std.posix.SOL.SOCKET, std.posix.SO.RCVBUF, &buf_bytes, @sizeOf(c_int));
    _ = std.c.setsockopt(sockets[1], std.posix.SOL.SOCKET, std.posix.SO.SNDBUF, &buf_bytes, @sizeOf(c_int));
    try testSetNonBlocking(sockets[0]);

    try nat.start();

    const key = TcpKey{ .guest_port = 40009, .remote_ip = .{ 93, 184, 216, 34 }, .remote_port = 443 };
    {
        nat.flows_mutex.lockUncancelable(global.io());
        defer nat.flows_mutex.unlock(global.io());
        try nat.tcp_flows.put(key, .{
            .socket = sockets[0],
            .state = .established,
            .snd_nxt = 1000,
            .snd_una = 1000,
            .snd_wnd = 65_535,
            .snd_buf = try nat.createTcpSendBuffer(),
            .rcv_nxt = 2000,
            .last_used = nowSeconds(),
        });
        nat.registerTcpFlow(key, nat.tcp_flows.getPtr(key).?, true);
    }
    nat.wakePoll();

    var payload: [8 * 1024]u8 = @splat(0x7A);
    try testing.expectEqual(@as(isize, payload.len), std.c.send(sockets[1], &payload, payload.len, 0));

    var waited: usize = 0;
    while (state.payload_bytes.load(.acquire) < payload.len and waited < 200) : (waited += 1) {
        testSleepMs(5);
    }
    try testing.expectEqual(payload.len, state.payload_bytes.load(.acquire));
    // 8 KiB emits 6 MSS segments, but reactor coalesces them into <=2 (ideally 1) batch notifies.
    try testing.expectEqual(@as(usize, 6), state.frames.load(.acquire));
    const notifies = state.notifies.load(.acquire);
    try testing.expect(notifies >= 1 and notifies <= 2);
}

test "mininat: full window disarms host socket read interest and guest ACK re-arms it" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer nat.stop();
    try nat.initPoll();

    var sockets: [2]c_int = undefined;
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets),
    );
    defer net_compat.socketClose(sockets[1]);
    try testSetNonBlocking(sockets[0]);

    const key = TcpKey{ .guest_port = 40002, .remote_ip = .{ 93, 184, 216, 34 }, .remote_port = 80 };
    var flow = TcpFlow{
        .socket = sockets[0],
        .state = .established,
        .snd_nxt = 1000,
        .snd_una = 1000,
        .snd_wnd = 2048,
        .rcv_nxt = 500,
        .last_used = nowSeconds(),
    };
    flow.snd_buf = try TcpSendBuffer.init(testing.allocator);

    // Room available -> READ is armed.
    try testing.expectEqual(@as(i16, std.c.POLL.IN), MiniNat.tcpPollEvents(&flow, true));

    // Fill guest window (in_flight == eff_wnd) -> READ must be disarmed (0) to prevent spin.
    var data: [2048]u8 = @splat(0x55);
    try testing.expect(flow.snd_buf.append(&data));
    flow.snd_nxt = 1000 + 2048;
    try testing.expectEqual(@as(i16, 0), MiniNat.tcpPollEvents(&flow, true));

    // Insert into table & reactor; sync should leave poll_read == false.
    try nat.tcp_flows.put(key, flow);
    const stored = nat.tcp_flows.getPtr(key).?;
    nat.registerTcpFlow(key, stored, true);
    try testing.expect(!stored.flags.poll_read);

    // Guest sends an ACK advancing snd_una and keeping window open -> handleTcp re-arms READ.
    var ack_frame: [54]u8 = @splat(0);
    @memcpy(ack_frame[0..6], &GATEWAY_MAC);
    @memcpy(ack_frame[6..12], &GUEST_MAC);
    std.mem.writeInt(u16, ack_frame[12..14], ETHERTYPE_IP, .big);
    ack_frame[14] = 0x45;
    std.mem.writeInt(u16, ack_frame[16..18], 40, .big);
    ack_frame[23] = 6;
    @memcpy(ack_frame[26..30], &GUEST_IP);
    @memcpy(ack_frame[30..34], &key.remote_ip);
    std.mem.writeInt(u16, ack_frame[34..36], key.guest_port, .big);
    std.mem.writeInt(u16, ack_frame[36..38], key.remote_port, .big);
    std.mem.writeInt(u32, ack_frame[38..42], 500, .big);
    std.mem.writeInt(u32, ack_frame[42..46], 3048, .big); // ACK all 2048 bytes
    ack_frame[46] = 5 << 4;
    ack_frame[47] = MiniNat.TCP_ACK;
    std.mem.writeInt(u16, ack_frame[48..50], 4096, .big);

    nat.handleFrame(&ack_frame);
    try testing.expectEqual(@as(i16, std.c.POLL.IN), MiniNat.tcpPollEvents(stored, true));
    try testing.expect(stored.flags.poll_read);
}

test "mininat: delayed ACK arms deadline and wakes an indefinitely sleeping poll loop" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer nat.stop();
    try nat.initPoll();

    var sockets: [2]c_int = undefined;
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets),
    );
    defer net_compat.socketClose(sockets[1]);
    try testSetNonBlocking(sockets[0]);

    const key = TcpKey{ .guest_port = 40003, .remote_ip = .{ 93, 184, 216, 34 }, .remote_port = 80 };
    try nat.tcp_flows.put(key, .{
        .socket = sockets[0],
        .state = .established,
        .snd_nxt = 7000,
        .snd_una = 7000,
        .snd_wnd = 65_535,
        .snd_buf = try TcpSendBuffer.init(testing.allocator),
        .rcv_nxt = 1000,
        .last_used = nowSeconds(),
    });

    // Simulate pollLoop sleeping with no timer deadline (0 == indefinite wait).
    nat.poll_deadline_ns.store(0, .release);
    nat.wake_pipe.drain();

    // Deliver 1 guest TCP data segment -> delayed ACK armed + wake_pipe signaled!
    var frame: [64]u8 = @splat(0);
    @memcpy(frame[0..6], &GATEWAY_MAC);
    @memcpy(frame[6..12], &GUEST_MAC);
    std.mem.writeInt(u16, frame[12..14], ETHERTYPE_IP, .big);
    frame[14] = 0x45;
    std.mem.writeInt(u16, frame[16..18], 50, .big);
    frame[23] = 6;
    @memcpy(frame[26..30], &GUEST_IP);
    @memcpy(frame[30..34], &key.remote_ip);
    std.mem.writeInt(u16, frame[34..36], key.guest_port, .big);
    std.mem.writeInt(u16, frame[36..38], key.remote_port, .big);
    std.mem.writeInt(u32, frame[38..42], 1000, .big);
    std.mem.writeInt(u32, frame[42..46], 7000, .big);
    frame[46] = 5 << 4;
    frame[47] = MiniNat.TCP_ACK | MiniNat.TCP_PSH;
    std.mem.writeInt(u16, frame[48..50], 65_535, .big);
    @memcpy(frame[54..64], "0123456789");

    nat.handleFrame(&frame);
    const flow = nat.tcp_flows.getPtr(key).?;
    try testing.expect(flow.flags.ack_pending);
    try testing.expect(flow.ack_deadline_ns > 0);
    // wake_pipe must be readable immediately so pollLoop re-computes its timeout.
    var pfd = [_]std.c.pollfd{.{ .fd = nat.wake_pipe.read_fd, .events = std.c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(c_int, 1), std.c.poll(&pfd, 1, 0));
    try testing.expect((pfd[0].revents & std.c.POLL.IN) != 0);
}

test "mininat: TCP Window Scaling negotiates shift and scales window above 64 KiB" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer nat.stop();

    // Option parser unit checks.
    const opts_wscale = [_]u8{ 2, 4, 0x05, 0xb4, 1, 3, 3, 7 }; // MSS + NOP + WSCALE(7)
    try testing.expectEqual(@as(?u4, 7), MiniNat.parseTcpWindowScale(&opts_wscale));
    const opts_clamped = [_]u8{ 3, 3, 20 }; // RFC 7323 clamps shift > 14 to 14
    try testing.expectEqual(@as(?u4, 14), MiniNat.parseTcpWindowScale(&opts_clamped));
    const opts_none = [_]u8{ 2, 4, 0x05, 0xb4, 0 }; // MSS + EOL only
    try testing.expectEqual(@as(?u4, null), MiniNat.parseTcpWindowScale(&opts_none));

    const key = TcpKey{ .guest_port = 40004, .remote_ip = .{ 93, 184, 216, 34 }, .remote_port = 443 };
    var flow = TcpFlow{
        .socket = -1,
        .state = .established,
        .snd_nxt = 1000,
        .snd_una = 1000,
        .snd_wnd = 65_535,
        .rcv_nxt = 2000,
        .snd_wscale = 4,
        .flags = .{ .wscale_negotiated = true },
        .last_used = 0,
    };
    flow.snd_buf = try TcpSendBuffer.init(testing.allocator);
    defer flow.deinit(testing.allocator);

    // Raw 16-bit window 16384 with shift 4 -> 262144 bytes (256 KiB == SND_BUF_MAX).
    _ = nat.processGuestAck(key, &flow, 1000, 16_384);
    try testing.expectEqual(@as(u32, 262_144), flow.snd_wnd);
    try testing.expectEqual(@as(usize, 262_144), SND_BUF_MAX);

    // Verify synthetic SYN with WSCALE carries option kind=3, len=3, shift=OUR_WSCALE.
    clearReplies();
    try testing.expect(nat.tcpSendSynWithWscale(key, 5000, 0, MiniNat.TCP_SYN));
    try testing.expectEqual(@as(usize, 1), test_replies.items.len);
    const syn = test_replies.items[0];
    try testing.expectEqual(@as(usize, 58), syn.len);
    try testing.expectEqual(@as(u8, 6 << 4), syn[46]); // 24-byte TCP header
    try testing.expectEqual(@as(u16, 0), MiniNat.checksum(syn[14..34]));
    try testing.expectEqual(@as(u16, 0), MiniNat.tcpChecksum(key.remote_ip, GUEST_IP, syn[34..]));
    try testing.expectEqual(@as(?u4, OUR_WSCALE), MiniNat.parseTcpWindowScale(syn[54..58]));
}

test "mininat: host EOF with buffered data emits FIN immediately on guest ACK and reaps on final FIN-ACK" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer nat.stop();
    try nat.initPoll();

    var sockets: [2]c_int = undefined;
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets),
    );
    defer net_compat.socketClose(sockets[1]);
    try testSetNonBlocking(sockets[0]);

    const key = TcpKey{
        .guest_port = 80,
        .remote_ip = MiniNat.intToIp(INBOUND_IP_FIRST),
        .remote_port = 49200,
    };
    var flow = TcpFlow{
        .socket = sockets[0],
        .state = .established,
        .snd_nxt = 1000,
        .snd_una = 1000,
        .snd_wnd = 65_535,
        .snd_buf = try TcpSendBuffer.init(testing.allocator),
        .rcv_nxt = 500,
        .last_used = nowSeconds(),
    };
    // Simulate host sent 100 bytes and then closed (host_eof = true, FIN deferred while unacked).
    var body: [100]u8 = @splat(0x42);
    try testing.expect(flow.snd_buf.append(&body));
    flow.snd_nxt = 1100;
    flow.flags.host_eof = true;
    try nat.tcp_flows.put(key, flow);
    nat.registerTcpFlow(key, nat.tcp_flows.getPtr(key).?, true);
    try testing.expect(!nat.tcp_flows.getPtr(key).?.flags.poll_read);

    // 1. Guest sends ACK retiring the 100 buffered bytes -> FIN must be emitted immediately!
    var pkt: [54]u8 = @splat(0);
    @memcpy(pkt[0..6], &GATEWAY_MAC);
    @memcpy(pkt[6..12], &GUEST_MAC);
    std.mem.writeInt(u16, pkt[12..14], ETHERTYPE_IP, .big);
    pkt[14] = 0x45;
    std.mem.writeInt(u16, pkt[16..18], 40, .big);
    pkt[23] = 6;
    @memcpy(pkt[26..30], &GUEST_IP);
    @memcpy(pkt[30..34], &key.remote_ip);
    std.mem.writeInt(u16, pkt[34..36], key.guest_port, .big);
    std.mem.writeInt(u16, pkt[36..38], key.remote_port, .big);
    std.mem.writeInt(u32, pkt[38..42], 500, .big);
    std.mem.writeInt(u32, pkt[42..46], 1100, .big);
    pkt[46] = 5 << 4;
    pkt[47] = MiniNat.TCP_ACK;
    std.mem.writeInt(u16, pkt[48..50], 65_535, .big);

    nat.handleFrame(&pkt);
    try testing.expectEqual(@as(usize, 1), test_replies.items.len);
    try testing.expectEqual(MiniNat.TCP_FIN | MiniNat.TCP_ACK, test_replies.items[0][47]);
    try testing.expectEqual(@as(u32, 1100), std.mem.readInt(u32, test_replies.items[0][38..42], .big));
    try testing.expectEqual(@as(usize, 1), nat.tcp_flows.count());
    try testing.expect(nat.tcp_flows.getPtr(key).?.flags.fin_sent);

    // 2. Guest replies with FIN|ACK acknowledging our FIN (ack == 1101) -> flow reaped immediately!
    clearReplies();
    std.mem.writeInt(u32, pkt[42..46], 1101, .big);
    pkt[47] = MiniNat.TCP_FIN | MiniNat.TCP_ACK;
    nat.handleFrame(&pkt);
    try testing.expectEqual(@as(usize, 0), nat.tcp_flows.count());
    // ACK for guest's FIN was emitted before teardown.
    try testing.expectEqual(@as(usize, 1), test_replies.items.len);
    try testing.expectEqual(MiniNat.TCP_ACK, test_replies.items[0][47]);
}

test "mininat: 1401..1460B burst with GSO enabled emits valid checksummed frames through virtio.Net" {
    const virtio_net = @import("../virtio/net.zig");
    const GuestMemory = @import("../guest_memory.zig").GuestMemory;
    const ring = @import("../virtio/ring.zig");

    const net_dev = try virtio_net.Net.init(testing.allocator);
    defer net_dev.deinit();

    const ram = try testing.allocator.alloc(u8, 64 * 1024);
    defer testing.allocator.free(ram);
    @memset(ram, 0);
    net_dev.setGuestMemory(GuestMemory.bindSlice(0, ram));

    const qnum: u16 = 8;
    const desc_addr: u64 = 0x0000;
    const avail_addr: u64 = 0x1000;
    const used_addr: u64 = 0x2000;
    const buf_base: u64 = 0x4000;
    const buf_size: u32 = 2048;

    net_dev.transport.driver_features = virtio_net.Features.MRG_RXBUF |
        virtio_net.Features.GUEST_TSO4 | virtio_net.Features.GUEST_CSUM;
    net_dev.transport.queues[0] = .{
        .num = qnum,
        .ready = true,
        .desc_addr = desc_addr,
        .driver_addr = avail_addr,
        .device_addr = used_addr,
    };
    for (0..qnum) |idx| {
        const d_off = @as(usize, @intCast(desc_addr)) + idx * 16;
        std.mem.writeInt(u64, ram[d_off..][0..8], buf_base + idx * buf_size, .little);
        std.mem.writeInt(u32, ram[d_off + 8 ..][0..4], buf_size, .little);
        std.mem.writeInt(u16, ram[d_off + 12 ..][0..2], ring.Desc.F_WRITE, .little);
        std.mem.writeInt(u16, ram[avail_addr + 4 + idx * 2 ..][0..2], @intCast(idx), .little);
    }
    std.mem.writeInt(u16, ram[avail_addr + 2 ..][0..2], qnum, .little);

    const Bridge = struct {
        net_dev: *virtio_net.Net,
        fn onReply(frame: []const u8, ud: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.net_dev.queueRxFrame(frame);
        }
        fn onReserve(len: usize, ud: ?*anyopaque) ?ReplyLease {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            const res = self.net_dev.reserveRxFrame(len) orelse return null;
            return .{ .frame = res.bytes, .token = res.storage_index };
        }
        fn onCommit(lease: ReplyLease, ud: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.net_dev.commitRxFrame(.{
                .bytes = lease.frame,
                .storage_index = @intCast(lease.token),
            });
        }
    };
    var bridge = Bridge{ .net_dev = net_dev };
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(Bridge.onReply, &bridge));
    defer nat.stop();
    nat.setReplyLease(
        ReplyReserve.initRaw(Bridge.onReserve, &bridge),
        ReplyCommit.initRaw(Bridge.onCommit, &bridge),
    );
    nat.setGsoEnabled(true);

    var sockets: [2]c_int = undefined;
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets),
    );
    defer net_compat.socketClose(sockets[1]);
    try testSetNonBlocking(sockets[0]);

    const key = TcpKey{ .guest_port = 41001, .remote_ip = .{ 93, 184, 216, 34 }, .remote_port = 443 };
    try nat.tcp_flows.put(key, .{
        .socket = sockets[0],
        .state = .established,
        .snd_nxt = 10_000,
        .snd_una = 10_000,
        .snd_wnd = 65_535,
        .snd_buf = try TcpSendBuffer.init(testing.allocator),
        .rcv_nxt = 2000,
        .last_used = nowSeconds(),
    });

    // 1448B burst (standard Internet MSS, 54 + 1448 = 1502B <= 1514B): must NOT emit partial
    // GSO checksum; every delivered frame must carry a valid RFC 1071 TCP checksum.
    var payload_1448: [1448]u8 = undefined;
    for (&payload_1448, 0..) |*b, i| b.* = @truncate(i *% 17 +% 5);
    try testing.expectEqual(
        @as(isize, payload_1448.len),
        std.c.send(sockets[1], &payload_1448, payload_1448.len, 0),
    );
    const pump_buf = try testing.allocator.alloc(u8, MiniNat.TCP_GSO_MAX_PAYLOAD);
    defer testing.allocator.free(pump_buf);
    try testing.expect(nat.pumpTcp(pump_buf));
    net_dev.poll();

    // Expect 2 MSS segments (1400B + 48B), both with flags == 0 and valid TCP checksum == 0.
    const used_idx_1 = std.mem.readInt(u16, ram[used_addr + 2 ..][0..2], .little);
    try testing.expectEqual(@as(u16, 2), used_idx_1);
    var total_payload: usize = 0;
    for (0..2) |u_i| {
        const u_off = @as(usize, @intCast(used_addr)) + 4 + u_i * 8;
        const head = std.mem.readInt(u32, ram[u_off..][0..4], .little);
        const written = std.mem.readInt(u32, ram[u_off + 4 ..][0..4], .little);
        const buf = ram[@as(usize, @intCast(buf_base)) + head * buf_size ..][0..written];
        const hdr = std.mem.bytesToValue(virtio_net.NetHeader, buf[0..12]);
        const frame = buf[12..];
        try testing.expectEqual(@as(u8, 0), hdr.flags);
        try testing.expectEqual(virtio_net.NetHeader.GSO_NONE, hdr.gso_type);
        try testing.expectEqual(@as(u16, 0), MiniNat.checksum(frame[14..34]));
        try testing.expectEqual(@as(u16, 0), MiniNat.tcpChecksum(key.remote_ip, GUEST_IP, frame[34..]));
        total_payload += frame.len - 54;
    }
    try testing.expectEqual(@as(usize, 1448), total_payload);

    // 1461B burst (54 + 1461 = 1515B > 1514B): must emit one GSO_TCPV4 super-frame with F_NEEDS_CSUM.
    var payload_1461: [1461]u8 = @splat(0x5C);
    try testing.expectEqual(
        @as(isize, payload_1461.len),
        std.c.send(sockets[1], &payload_1461, payload_1461.len, 0),
    );
    try testing.expect(nat.pumpTcp(pump_buf));
    net_dev.poll();
    const used_idx_2 = std.mem.readInt(u16, ram[used_addr + 2 ..][0..2], .little);
    try testing.expectEqual(@as(u16, 3), used_idx_2);
    const gso_buf = ram[@as(usize, @intCast(buf_base)) + 2 * buf_size ..][0 .. 12 + 54 + 1461];
    const gso_hdr = std.mem.bytesToValue(virtio_net.NetHeader, gso_buf[0..12]);
    try testing.expectEqual(virtio_net.NetHeader.F_NEEDS_CSUM, gso_hdr.flags);
    try testing.expectEqual(virtio_net.NetHeader.GSO_TCPV4, gso_hdr.gso_type);
}

test "mininat: duplicate and replaced SYNs never leak tcp_slots, sockets, or pooled send buffers" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer nat.stop();
    try nat.initTcpSendPool();
    try nat.reserveFlowTables();
    try nat.initPoll();

    const key = TcpKey{ .guest_port = 42001, .remote_ip = .{ 127, 0, 0, 1 }, .remote_port = 1 };
    const buildSyn = struct {
        fn frame(buf: *[54]u8, k: TcpKey, seq: u32) void {
            @memset(buf, 0);
            @memcpy(buf[0..6], &GATEWAY_MAC);
            @memcpy(buf[6..12], &GUEST_MAC);
            std.mem.writeInt(u16, buf[12..14], ETHERTYPE_IP, .big);
            buf[14] = 0x45;
            std.mem.writeInt(u16, buf[16..18], 40, .big);
            buf[23] = 6;
            @memcpy(buf[26..30], &GUEST_IP);
            @memcpy(buf[30..34], &k.remote_ip);
            std.mem.writeInt(u16, buf[34..36], k.guest_port, .big);
            std.mem.writeInt(u16, buf[36..38], k.remote_port, .big);
            std.mem.writeInt(u32, buf[38..42], seq, .big);
            buf[46] = 5 << 4;
            buf[47] = MiniNat.TCP_SYN;
            std.mem.writeInt(u16, buf[48..50], 65_535, .big);
        }
    }.frame;

    var syn: [54]u8 = undefined;
    buildSyn(&syn, key, 1000);
    nat.handleFrame(&syn);
    try testing.expectEqual(@as(usize, 1), nat.tcp_flows.count());
    try testing.expectEqual(@as(u16, MiniNat.TCP_FLOW_MAX - 1), nat.tcp_send_free_count);
    const first_slot = nat.tcp_flows.getPtr(key).?.slot;
    const first_gen = nat.tcp_slots.genAt(first_slot);

    // Retransmitted SYN with identical ISN while .connecting must be ignored without leaking.
    nat.handleFrame(&syn);
    try testing.expectEqual(@as(usize, 1), nat.tcp_flows.count());
    try testing.expectEqual(@as(u16, MiniNat.TCP_FLOW_MAX - 1), nat.tcp_send_free_count);
    try testing.expectEqual(first_slot, nat.tcp_flows.getPtr(key).?.slot);
    try testing.expectEqual(first_gen, nat.tcp_slots.genAt(first_slot));

    // Fresh SYN with different ISN must cleanly remove old flow (bumping slot gen, no leak).
    buildSyn(&syn, key, 9000);
    nat.handleFrame(&syn);
    try testing.expectEqual(@as(usize, 1), nat.tcp_flows.count());
    try testing.expectEqual(@as(u16, MiniNat.TCP_FLOW_MAX - 1), nat.tcp_send_free_count);
    try testing.expectEqual(@as(?TcpKey, null), nat.tcp_slots.lookup(first_slot, first_gen));
    try testing.expectEqual(@as(u32, 9001), nat.tcp_flows.getPtr(key).?.rcv_nxt);
}

test "mininat: batch_notify fires for direct handleFrame ARP replies and pumpIngress" {
    const State = struct {
        replies: std.atomic.Value(usize) = .init(0),
        notifies: std.atomic.Value(usize) = .init(0),
        fn onReply(_: []const u8, ud: ?*anyopaque) void {
            const s: *@This() = @ptrCast(@alignCast(ud.?));
            _ = s.replies.fetchAdd(1, .acq_rel);
        }
        fn onBatch(ud: ?*anyopaque) void {
            const s: *@This() = @ptrCast(@alignCast(ud.?));
            _ = s.notifies.fetchAdd(1, .acq_rel);
        }
    };

    var arp_req: [42]u8 = @splat(0);
    @memset(arp_req[0..6], 0xFF);
    @memcpy(arp_req[6..12], &GUEST_MAC);
    std.mem.writeInt(u16, arp_req[12..14], ETHERTYPE_ARP, .big);
    std.mem.writeInt(u16, arp_req[14..16], 1, .big);
    std.mem.writeInt(u16, arp_req[16..18], ETHERTYPE_IP, .big);
    arp_req[18] = 6;
    arp_req[19] = 4;
    std.mem.writeInt(u16, arp_req[20..22], 1, .big);
    @memcpy(arp_req[22..28], &GUEST_MAC);
    @memcpy(arp_req[28..32], &GUEST_IP);
    @memcpy(arp_req[38..42], &GATEWAY_IP);

    // 1. Direct handleFrame() ARP reply must invoke batch_notify.
    var direct_state = State{};
    var direct_nat = MiniNat.init(testing.allocator, Reply.initRaw(State.onReply, &direct_state));
    defer direct_nat.stop();
    direct_nat.setBatchNotify(callback_binding.Binding0(void).initRaw(State.onBatch, &direct_state));
    direct_nat.handleFrame(&arp_req);
    try testing.expectEqual(@as(usize, 1), direct_state.replies.load(.acquire));
    try testing.expectEqual(@as(usize, 1), direct_state.notifies.load(.acquire));

    // 2. Ingress socket (VZ mode) initPoll() must not overflow u1, and pollLoop pumpIngress()
    //    must invoke batch_notify for replies emitted from ingress frames.
    var ingress_pair: [2]c_int = undefined;
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.DGRAM, 0, &ingress_pair),
    );
    defer for (ingress_pair) |fd| net_compat.socketClose(fd);
    try testSetNonBlocking(ingress_pair[0]);

    var ingress_state = State{};
    var ingress_nat = MiniNat.init(testing.allocator, Reply.initRaw(State.onReply, &ingress_state));
    defer ingress_nat.stop();
    ingress_nat.setBatchNotify(callback_binding.Binding0(void).initRaw(State.onBatch, &ingress_state));
    ingress_nat.setIngressSocket(ingress_pair[0]);
    try ingress_nat.start();

    try testing.expectEqual(
        @as(isize, arp_req.len),
        std.c.send(ingress_pair[1], &arp_req, arp_req.len, 0),
    );
    var waited: usize = 0;
    while (ingress_state.notifies.load(.acquire) == 0 and waited < 200) : (waited += 1) {
        testSleepMs(5);
    }
    try testing.expectEqual(@as(usize, 1), ingress_state.replies.load(.acquire));
    try testing.expectEqual(@as(usize, 1), ingress_state.notifies.load(.acquire));
}

test "mininat: initPoll with ingress_socket allocates without u1 overflow" {
    var ingress_pair: [2]c_int = undefined;
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.DGRAM, 0, &ingress_pair),
    );
    defer for (ingress_pair) |fd| net_compat.socketClose(fd);

    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer nat.stop();
    nat.setIngressSocket(ingress_pair[0]);
    try nat.initPoll();
    const wait = nat.buildPollWait();
    try testing.expectEqual(@as(usize, 2), wait.fd_count);
}

test "mininat: syn_to_guest SYN-ACK advances snd_una to snd_nxt so first ACK keeps byte 0" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer nat.stop();

    var sockets: [2]c_int = undefined;
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets),
    );
    defer net_compat.socketClose(sockets[1]);
    try testSetNonBlocking(sockets[0]);

    const key = TcpKey{
        .guest_port = 8080,
        .remote_ip = MiniNat.intToIp(INBOUND_IP_FIRST),
        .remote_port = 49300,
    };
    try nat.tcp_flows.put(key, .{
        .socket = sockets[0],
        .state = .syn_to_guest,
        .snd_nxt = 0x2001, // SYN at 0x2000 consumed 1 seq
        .snd_una = 0x2000,
        .rcv_nxt = 0,
        .snd_buf = try TcpSendBuffer.init(testing.allocator),
        .last_used = nowSeconds(),
    });

    var fbuf: [54 + 64]u8 = undefined;
    const synack = buildGuestTcpFrame(
        &fbuf,
        key.guest_port,
        key.remote_port,
        500,
        0x2001,
        MiniNat.TCP_SYN | MiniNat.TCP_ACK,
        &.{},
    );
    nat.handleFrame(synack);

    const flow = nat.tcp_flows.getPtr(key).?;
    try testing.expectEqual(TcpState.established, flow.state);
    try testing.expectEqual(@as(u32, 0x2001), flow.snd_una);
    try testing.expectEqual(@as(u32, 0x2001), flow.snd_nxt);

    // Host sends 10 bytes, then guest sends a zero-data ACK at 0x2001: byte 0 must NOT be dropped.
    try testing.expect(flow.snd_buf.append("0123456789"));
    flow.snd_nxt +%= 10;
    const zero_ack = buildGuestTcpFrame(
        &fbuf,
        key.guest_port,
        key.remote_port,
        501,
        0x2001,
        MiniNat.TCP_ACK,
        &.{},
    );
    nat.handleFrame(zero_ack);
    try testing.expectEqual(@as(usize, 10), flow.snd_buf.len);
    const prefix = flow.snd_buf.prefixParts(10);
    try testing.expectEqualStrings("0123456789", prefix.first);
}

test "mininat: unknown TCP flow RST wraps u32 seq + payload.len without overflow" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer nat.stop();

    var frame: [54 + 8]u8 = @splat(0);
    @memcpy(frame[0..6], &GATEWAY_MAC);
    @memcpy(frame[6..12], &GUEST_MAC);
    std.mem.writeInt(u16, frame[12..14], ETHERTYPE_IP, .big);
    frame[14] = 0x45;
    std.mem.writeInt(u16, frame[16..18], 40 + 8, .big);
    frame[23] = 6;
    @memcpy(frame[26..30], &GUEST_IP);
    @memcpy(frame[30..34], &[_]u8{ 93, 184, 216, 34 });
    std.mem.writeInt(u16, frame[34..36], 43000, .big);
    std.mem.writeInt(u16, frame[36..38], 80, .big);
    std.mem.writeInt(u32, frame[38..42], 0xFFFF_FFFC, .big);
    frame[46] = 5 << 4;
    frame[47] = MiniNat.TCP_ACK | MiniNat.TCP_PSH;
    @memcpy(frame[54..62], "12345678");

    nat.handleFrame(&frame);
    try testing.expectEqual(@as(usize, 1), test_replies.items.len);
    const rst = test_replies.items[0];
    try testing.expectEqual(MiniNat.TCP_RST | MiniNat.TCP_ACK, rst[47]);
    try testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, rst[42..46], .big));
}

test "mininat: tcpSendGso partial pseudo-header checksum includes tcp_len" {
    const Sink = struct {
        buf: [4096]u8 = @splat(0),
        len: usize = 0,
        committed: bool = false,
        fn reserve(len: usize, ud: ?*anyopaque) ?ReplyLease {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            if (len > self.buf.len) return null;
            return .{ .frame = self.buf[0..len], .token = 1 };
        }
        fn commit(lease: ReplyLease, ud: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.len = lease.frame.len;
            self.committed = true;
        }
        fn noop(_: []const u8, _: ?*anyopaque) void {}
    };

    var sink = Sink{};
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(Sink.noop, null));
    defer nat.stop();
    nat.setReplyLease(
        ReplyReserve.initRaw(Sink.reserve, &sink),
        ReplyCommit.initRaw(Sink.commit, &sink),
    );

    const key = TcpKey{
        .guest_port = 50000,
        .remote_ip = .{ 93, 184, 216, 34 },
        .remote_port = 443,
    };
    var payload: [2800]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @truncate(i *% 31 +% 17);

    nat.tcpSendGso(key, 0x1001, 500, MiniNat.TCP_PSH | MiniNat.TCP_ACK, &payload);
    try testing.expect(sink.committed);
    try testing.expectEqual(@as(usize, ETH_HDR + 20 + 20 + 2800), sink.len);

    // Complete VirtIO 1.2 partial checksum (csum_start = 34, csum_offset = 16).
    const frame = sink.buf[0..sink.len];
    const completed = MiniNat.checksum(frame[34..]);
    std.mem.writeInt(u16, frame[50..52], completed, .big);

    try testing.expectEqual(@as(u16, 0), MiniNat.checksum(frame[14..34]));
    try testing.expectEqual(@as(u16, 0), MiniNat.tcpChecksum(key.remote_ip, GUEST_IP, frame[34..]));
}

test "mininat: outbound completeTcpConnect and pumpTcp advance snd_una past SYN so handshake ACK preserves byte 0" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer nat.stop();
    try nat.initTcpSendPool();
    try nat.reserveFlowTables();
    try nat.initPoll();

    // Case 1: completeTcpConnect (reactor path)
    var sockets1: [2]c_int = undefined;
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets1),
    );
    defer net_compat.socketClose(sockets1[1]);
    try testSetNonBlocking(sockets1[0]);

    const key1 = TcpKey{
        .guest_port = 45001,
        .remote_ip = .{ 93, 184, 216, 34 },
        .remote_port = 80,
    };
    try nat.tcp_flows.put(key1, .{
        .socket = sockets1[0],
        .state = .connecting,
        .snd_nxt = 0x1000,
        .snd_una = 0x1000,
        .rcv_nxt = 1001,
        .snd_buf = try nat.createTcpSendBuffer(),
        .last_used = nowSeconds(),
    });
    const flow1 = nat.tcp_flows.getPtr(key1).?;
    nat.registerTcpFlow(key1, flow1, true);
    try testing.expect(nat.completeTcpConnect(key1, flow1, nowSeconds()));
    try testing.expectEqual(TcpState.established, flow1.state);
    try testing.expectEqual(@as(u32, 0x1001), flow1.snd_nxt);
    try testing.expectEqual(@as(u32, 0x1001), flow1.snd_una);

    // Server speaks first (10 bytes), then guest sends handshake ACK at 0x1001.
    try testing.expect(flow1.snd_buf.append("0123456789"));
    flow1.snd_nxt +%= 10;
    var fbuf: [54]u8 = @splat(0);
    @memcpy(fbuf[0..6], &GATEWAY_MAC);
    @memcpy(fbuf[6..12], &GUEST_MAC);
    std.mem.writeInt(u16, fbuf[12..14], ETHERTYPE_IP, .big);
    fbuf[14] = 0x45;
    std.mem.writeInt(u16, fbuf[16..18], 40, .big);
    fbuf[23] = 6;
    @memcpy(fbuf[26..30], &GUEST_IP);
    @memcpy(fbuf[30..34], &key1.remote_ip);
    std.mem.writeInt(u16, fbuf[34..36], key1.guest_port, .big);
    std.mem.writeInt(u16, fbuf[36..38], key1.remote_port, .big);
    std.mem.writeInt(u32, fbuf[38..42], 1001, .big);
    std.mem.writeInt(u32, fbuf[42..46], 0x1001, .big);
    fbuf[46] = 5 << 4;
    fbuf[47] = MiniNat.TCP_ACK;
    std.mem.writeInt(u16, fbuf[48..50], 65_535, .big);
    nat.handleFrame(&fbuf);
    try testing.expectEqual(@as(usize, 10), flow1.snd_buf.len);
    try testing.expectEqualStrings("0123456789", flow1.snd_buf.prefixParts(10).first);

    // Case 2: pumpTcp (direct poll path)
    var sockets2: [2]c_int = undefined;
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets2),
    );
    defer net_compat.socketClose(sockets2[1]);
    try testSetNonBlocking(sockets2[0]);

    const key2 = TcpKey{
        .guest_port = 45002,
        .remote_ip = .{ 93, 184, 216, 34 },
        .remote_port = 443,
    };
    try nat.tcp_flows.put(key2, .{
        .socket = sockets2[0],
        .state = .connecting,
        .snd_nxt = 0x1000,
        .snd_una = 0x1000,
        .rcv_nxt = 2001,
        .snd_buf = try nat.createTcpSendBuffer(),
        .last_used = nowSeconds(),
    });
    var scratch: [2048]u8 = undefined;
    nat.flows_mutex.lockUncancelable(global.io());
    try testing.expect(nat.pumpTcp(&scratch));
    nat.flows_mutex.unlock(global.io());
    const flow2 = nat.tcp_flows.getPtr(key2).?;
    try testing.expectEqual(TcpState.established, flow2.state);
    try testing.expectEqual(@as(u32, 0x1001), flow2.snd_nxt);
    try testing.expectEqual(@as(u32, 0x1001), flow2.snd_una);

    try testing.expect(flow2.snd_buf.append("abcdefghij"));
    flow2.snd_nxt +%= 10;
    std.mem.writeInt(u16, fbuf[34..36], key2.guest_port, .big);
    std.mem.writeInt(u16, fbuf[36..38], key2.remote_port, .big);
    std.mem.writeInt(u32, fbuf[38..42], 2001, .big);
    std.mem.writeInt(u32, fbuf[42..46], 0x1001, .big);
    nat.handleFrame(&fbuf);
    try testing.expectEqual(@as(usize, 10), flow2.snd_buf.len);
    try testing.expectEqualStrings("abcdefghij", flow2.snd_buf.prefixParts(10).first);
}

test "mininat: retransmitted SYN-ACK on established inbound flow keeps window unscaled and re-emits ACK" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer nat.stop();

    var sockets: [2]c_int = undefined;
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets),
    );
    defer net_compat.socketClose(sockets[1]);
    try testSetNonBlocking(sockets[0]);

    const key = TcpKey{
        .guest_port = 8080,
        .remote_ip = MiniNat.intToIp(INBOUND_IP_FIRST),
        .remote_port = 49310,
    };
    try nat.tcp_flows.put(key, .{
        .socket = sockets[0],
        .state = .syn_to_guest,
        .snd_nxt = 0x2001,
        .snd_una = 0x2000,
        .rcv_nxt = 0,
        .snd_buf = try TcpSendBuffer.init(testing.allocator),
        .last_used = nowSeconds(),
    });

    // Build guest SYN-ACK with WSCALE=7 and unscaled window=1024 (RFC 7323 §2.2).
    var synack: [58]u8 = @splat(0);
    @memcpy(synack[0..6], &GATEWAY_MAC);
    @memcpy(synack[6..12], &GUEST_MAC);
    std.mem.writeInt(u16, synack[12..14], ETHERTYPE_IP, .big);
    synack[14] = 0x45;
    std.mem.writeInt(u16, synack[16..18], 20 + 24, .big);
    synack[23] = 6;
    @memcpy(synack[26..30], &GUEST_IP);
    @memcpy(synack[30..34], &key.remote_ip);
    std.mem.writeInt(u16, synack[34..36], key.guest_port, .big);
    std.mem.writeInt(u16, synack[36..38], key.remote_port, .big);
    std.mem.writeInt(u32, synack[38..42], 700, .big);
    std.mem.writeInt(u32, synack[42..46], 0x2001, .big);
    synack[46] = 6 << 4;
    synack[47] = MiniNat.TCP_SYN | MiniNat.TCP_ACK;
    std.mem.writeInt(u16, synack[48..50], 1024, .big);
    synack[54] = 3; // Kind = Window Scale
    synack[55] = 3; // Length = 3
    synack[56] = 7; // Shift = 7
    synack[57] = 1; // NOP

    nat.handleFrame(&synack);
    const flow = nat.tcp_flows.getPtr(key).?;
    try testing.expectEqual(TcpState.established, flow.state);
    try testing.expectEqual(@as(u4, 7), flow.snd_wscale);
    try testing.expectEqual(@as(u32, 1024), flow.snd_wnd);
    try testing.expectEqual(@as(usize, 1), test_replies.items.len);

    // Retransmitted SYN-ACK (dropped ACK): must NOT scale 1024 -> 131072 and must re-emit ACK.
    clearReplies();
    nat.handleFrame(&synack);
    try testing.expectEqual(@as(u32, 1024), flow.snd_wnd);
    try testing.expectEqual(@as(usize, 1), test_replies.items.len);
    const ack_frame = test_replies.items[0];
    try testing.expectEqual(MiniNat.TCP_ACK, ack_frame[47]);
    try testing.expectEqual(@as(u32, 701), std.mem.readInt(u32, ack_frame[42..46], .big));
}

test "mininat: retransmitted same-ISN guest SYN after completeTcpConnect preserves flow and re-emits SYN-ACK" {
    test_alloc = testing.allocator;
    defer clearReplies();

    const Notify = struct {
        count: usize = 0,
        fn onBatch(ud: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.count += 1;
        }
    };
    var notify = Notify{};

    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer nat.stop();
    nat.setBatchNotify(callback_binding.Binding0(void).initRaw(Notify.onBatch, &notify));
    try nat.initTcpSendPool();
    try nat.reserveFlowTables();
    try nat.initPoll();

    var sockets: [2]c_int = undefined;
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets),
    );
    defer net_compat.socketClose(sockets[1]);
    try testSetNonBlocking(sockets[0]);

    const key = TcpKey{
        .guest_port = 42050,
        .remote_ip = .{ 93, 184, 216, 34 },
        .remote_port = 443,
    };

    // Build guest SYN with WSCALE=4 and ISN=5000.
    var syn: [58]u8 = @splat(0);
    @memcpy(syn[0..6], &GATEWAY_MAC);
    @memcpy(syn[6..12], &GUEST_MAC);
    std.mem.writeInt(u16, syn[12..14], ETHERTYPE_IP, .big);
    syn[14] = 0x45;
    std.mem.writeInt(u16, syn[16..18], 20 + 24, .big);
    syn[23] = 6;
    @memcpy(syn[26..30], &GUEST_IP);
    @memcpy(syn[30..34], &key.remote_ip);
    std.mem.writeInt(u16, syn[34..36], key.guest_port, .big);
    std.mem.writeInt(u16, syn[36..38], key.remote_port, .big);
    std.mem.writeInt(u32, syn[38..42], 5000, .big);
    syn[46] = 6 << 4;
    syn[47] = MiniNat.TCP_SYN;
    std.mem.writeInt(u16, syn[48..50], 65_535, .big);
    syn[54] = 3; // Kind = Window Scale
    syn[55] = 3; // Length = 3
    syn[56] = 4; // Shift = 4
    syn[57] = 1; // NOP

    // Register outbound flow in .connecting state, then complete connect into .established.
    try nat.tcp_flows.put(key, .{
        .socket = sockets[0],
        .state = .connecting,
        .snd_wscale = 4,
        .snd_nxt = 0x1000,
        .snd_una = 0x1000,
        .rcv_nxt = 5001,
        .snd_buf = try nat.createTcpSendBuffer(),
        .last_used = nowSeconds(),
        .flags = .{ .wscale_negotiated = true },
    });
    const flow = nat.tcp_flows.getPtr(key).?;
    nat.registerTcpFlow(key, flow, true);
    const first_slot = flow.slot;
    const first_gen = nat.tcp_slots.genAt(first_slot);

    try testing.expect(nat.completeTcpConnect(key, flow, nowSeconds()));
    try testing.expectEqual(TcpState.established, flow.state);
    try testing.expectEqual(@as(usize, 1), test_replies.items.len);

    // Dropped SYN-ACK: guest retransmits identical SYN (same ISN).
    // Must preserve the flow (same slot & gen) and re-emit SYN-ACK with seq=0x1000, ack=5001.
    clearReplies();
    notify.count = 0;
    nat.handleFrame(&syn);

    try testing.expectEqual(@as(usize, 1), nat.tcp_flows.count());
    const preserved = nat.tcp_flows.getPtr(key).?;
    try testing.expectEqual(first_slot, preserved.slot);
    try testing.expectEqual(first_gen, nat.tcp_slots.genAt(first_slot));
    try testing.expectEqual(@as(usize, 1), test_replies.items.len);
    try testing.expectEqual(@as(usize, 1), notify.count);
    const synack = test_replies.items[0];
    try testing.expectEqual(MiniNat.TCP_SYN | MiniNat.TCP_ACK, synack[47]);
    try testing.expectEqual(@as(u32, 0x1000), std.mem.readInt(u32, synack[38..42], .big));
    try testing.expectEqual(@as(u32, 5001), std.mem.readInt(u32, synack[42..46], .big));
    try testing.expectEqual(@as(u16, 0), MiniNat.checksum(synack[14..34]));
    try testing.expectEqual(
        @as(u16, 0),
        MiniNat.tcpChecksum(key.remote_ip, GUEST_IP, synack[34..]),
    );
    try testing.expectEqual(@as(?u4, OUR_WSCALE), MiniNat.parseTcpWindowScale(synack[54..58]));
}

test "mininat: setGsoEnabled(true) delivers valid checksummed frames without deadlock for MRG_RXBUF-only and feature-0 guests" {
    const virtio_net = @import("../virtio/net.zig");
    const GuestMemory = @import("../guest_memory.zig").GuestMemory;
    const ring = @import("../virtio/ring.zig");

    const Bridge = struct {
        net_dev: *virtio_net.Net,
        fn onReply(frame: []const u8, ud: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.net_dev.queueRxFrame(frame);
        }
        fn onReserve(len: usize, ud: ?*anyopaque) ?ReplyLease {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            const res = self.net_dev.reserveRxFrame(len) orelse return null;
            return .{ .frame = res.bytes, .token = res.storage_index };
        }
        fn onCommit(lease: ReplyLease, ud: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.net_dev.commitRxFrame(.{
                .bytes = lease.frame,
                .storage_index = @intCast(lease.token),
            });
        }
        fn onGsoReady(ud: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            return self.net_dev.rxGsoReady();
        }
    };

    const pump_buf = try testing.allocator.alloc(u8, MiniNat.TCP_GSO_MAX_PAYLOAD);
    defer testing.allocator.free(pump_buf);

    var payload: [2000]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @truncate(i *% 23 +% 11);

    // Part A: driver_features = MRG_RXBUF only (no GUEST_TSO4/GUEST_CSUM), setGsoEnabled(true)
    // without setGsoReady -> virtio.Net must segment into valid RFC 1071 checksummed frames.
    {
        const net_dev = try virtio_net.Net.init(testing.allocator);
        defer net_dev.deinit();

        const qnum: u16 = 8;
        const buf_size: u32 = 1526;
        const desc_addr: u64 = 0x0000;
        const avail_addr: u64 = 0x1000;
        const used_addr: u64 = 0x2000;
        const buf_base: u64 = 0x4000;
        const ram = try testing.allocator.alloc(u8, 64 * 1024);
        defer testing.allocator.free(ram);
        @memset(ram, 0);
        net_dev.setGuestMemory(GuestMemory.bindSlice(0, ram));
        net_dev.transport.driver_features = virtio_net.Features.MRG_RXBUF;
        net_dev.transport.queues[0] = .{
            .num = qnum,
            .ready = true,
            .desc_addr = desc_addr,
            .driver_addr = avail_addr,
            .device_addr = used_addr,
        };
        for (0..qnum) |idx| {
            const d_off = @as(usize, @intCast(desc_addr)) + idx * 16;
            std.mem.writeInt(u64, ram[d_off..][0..8], buf_base + idx * buf_size, .little);
            std.mem.writeInt(u32, ram[d_off + 8 ..][0..4], buf_size, .little);
            std.mem.writeInt(u16, ram[d_off + 12 ..][0..2], ring.Desc.F_WRITE, .little);
            std.mem.writeInt(u16, ram[avail_addr + 4 + idx * 2 ..][0..2], @intCast(idx), .little);
        }
        std.mem.writeInt(u16, ram[avail_addr + 2 ..][0..2], qnum, .little);

        var bridge = Bridge{ .net_dev = net_dev };
        var nat = MiniNat.init(testing.allocator, Reply.initRaw(Bridge.onReply, &bridge));
        defer nat.stop();
        nat.setReplyLease(
            ReplyReserve.initRaw(Bridge.onReserve, &bridge),
            ReplyCommit.initRaw(Bridge.onCommit, &bridge),
        );
        nat.setGsoEnabled(true);

        var sockets: [2]c_int = undefined;
        try testing.expectEqual(
            @as(c_int, 0),
            std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets),
        );
        defer net_compat.socketClose(sockets[1]);
        try testSetNonBlocking(sockets[0]);

        const key = TcpKey{ .guest_port = 41101, .remote_ip = .{ 93, 184, 216, 34 }, .remote_port = 443 };
        try nat.tcp_flows.put(key, .{
            .socket = sockets[0],
            .state = .established,
            .snd_nxt = 20_000,
            .snd_una = 20_000,
            .snd_wnd = 65_535,
            .snd_buf = try TcpSendBuffer.init(testing.allocator),
            .rcv_nxt = 3000,
            .last_used = nowSeconds(),
        });

        try testing.expectEqual(@as(isize, payload.len), std.c.send(sockets[1], &payload, payload.len, 0));
        try testing.expect(nat.pumpTcp(pump_buf));
        net_dev.poll();

        try testing.expectEqual(@as(usize, 0), net_dev.rx_count);
        const used_idx = std.mem.readInt(u16, ram[used_addr + 2 ..][0..2], .little);
        try testing.expectEqual(@as(u16, 2), used_idx);

        var reassembled: [2000]u8 = undefined;
        var off: usize = 0;
        for (0..used_idx) |idx| {
            const u_off = @as(usize, @intCast(used_addr)) + 4 + idx * 8;
            const head = std.mem.readInt(u32, ram[u_off..][0..4], .little);
            const written = std.mem.readInt(u32, ram[u_off + 4 ..][0..4], .little);
            const b_off = @as(usize, @intCast(buf_base)) + @as(usize, head) * buf_size;
            const hdr = std.mem.bytesToValue(virtio_net.NetHeader, ram[b_off..][0..12]);
            try testing.expectEqual(@as(u8, 0), hdr.flags);
            try testing.expectEqual(virtio_net.NetHeader.GSO_NONE, hdr.gso_type);
            try testing.expectEqual(@as(u16, 1), hdr.num_buffers);
            const frame = ram[b_off + 12 ..][0 .. written - 12];
            try testing.expect(frame.len <= 1514);
            try testing.expectEqual(@as(u16, 0), MiniNat.checksum(frame[14..34]));
            try testing.expectEqual(
                @as(u16, 0),
                MiniNat.tcpChecksum(frame[26..30].*, frame[30..34].*, frame[34..]),
            );
            @memcpy(reassembled[off..][0 .. frame.len - 54], frame[54..]);
            off += frame.len - 54;
        }
        try testing.expectEqual(@as(usize, payload.len), off);
        try testing.expectEqualSlices(u8, &payload, &reassembled);
    }

    // Part B: driver_features = 0 (non-MRG_RXBUF, 1526B single buffers), setGsoEnabled(true)
    // + trailing 60B frame -> no RX deadlock, all TCP bytes + trailing frame delivered cleanly.
    {
        const net_dev = try virtio_net.Net.init(testing.allocator);
        defer net_dev.deinit();

        const qnum: u16 = 8;
        const buf_size: u32 = 1526;
        const desc_addr: u64 = 0x0000;
        const avail_addr: u64 = 0x1000;
        const used_addr: u64 = 0x2000;
        const buf_base: u64 = 0x4000;
        const ram = try testing.allocator.alloc(u8, 64 * 1024);
        defer testing.allocator.free(ram);
        @memset(ram, 0);
        net_dev.setGuestMemory(GuestMemory.bindSlice(0, ram));
        net_dev.transport.driver_features = 0;
        net_dev.transport.queues[0] = .{
            .num = qnum,
            .ready = true,
            .desc_addr = desc_addr,
            .driver_addr = avail_addr,
            .device_addr = used_addr,
        };
        for (0..qnum) |idx| {
            const d_off = @as(usize, @intCast(desc_addr)) + idx * 16;
            std.mem.writeInt(u64, ram[d_off..][0..8], buf_base + idx * buf_size, .little);
            std.mem.writeInt(u32, ram[d_off + 8 ..][0..4], buf_size, .little);
            std.mem.writeInt(u16, ram[d_off + 12 ..][0..2], ring.Desc.F_WRITE, .little);
            std.mem.writeInt(u16, ram[avail_addr + 4 + idx * 2 ..][0..2], @intCast(idx), .little);
        }
        std.mem.writeInt(u16, ram[avail_addr + 2 ..][0..2], qnum, .little);

        var bridge = Bridge{ .net_dev = net_dev };
        var nat = MiniNat.init(testing.allocator, Reply.initRaw(Bridge.onReply, &bridge));
        defer nat.stop();
        nat.setReplyLease(
            ReplyReserve.initRaw(Bridge.onReserve, &bridge),
            ReplyCommit.initRaw(Bridge.onCommit, &bridge),
        );
        nat.setGsoEnabled(true);

        var sockets: [2]c_int = undefined;
        try testing.expectEqual(
            @as(c_int, 0),
            std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets),
        );
        defer net_compat.socketClose(sockets[1]);
        try testSetNonBlocking(sockets[0]);

        const key = TcpKey{ .guest_port = 41102, .remote_ip = .{ 93, 184, 216, 34 }, .remote_port = 443 };
        try nat.tcp_flows.put(key, .{
            .socket = sockets[0],
            .state = .established,
            .snd_nxt = 30_000,
            .snd_una = 30_000,
            .snd_wnd = 65_535,
            .snd_buf = try TcpSendBuffer.init(testing.allocator),
            .rcv_nxt = 4000,
            .last_used = nowSeconds(),
        });

        try testing.expectEqual(@as(isize, payload.len), std.c.send(sockets[1], &payload, payload.len, 0));
        try testing.expect(nat.pumpTcp(pump_buf));
        var trailing: [60]u8 = @splat(0x9E);
        net_dev.queueRxFrame(&trailing);
        net_dev.poll();

        try testing.expectEqual(@as(usize, 0), net_dev.rx_count);
        const used_idx = std.mem.readInt(u16, ram[used_addr + 2 ..][0..2], .little);
        try testing.expectEqual(@as(u16, 3), used_idx);
        const b2_off = @as(usize, @intCast(buf_base)) + 2 * buf_size;
        try testing.expectEqualSlices(u8, &trailing, ram[b2_off + 12 ..][0..60]);
    }

    // Part C: setGsoReady bound to virtio.Net.rxGsoReady gates MiniNat GSO emission directly.
    {
        const net_dev = try virtio_net.Net.init(testing.allocator);
        defer net_dev.deinit();
        var bridge = Bridge{ .net_dev = net_dev };
        var nat = MiniNat.init(testing.allocator, Reply.initRaw(Bridge.onReply, &bridge));
        defer nat.stop();
        nat.setReplyLease(
            ReplyReserve.initRaw(Bridge.onReserve, &bridge),
            ReplyCommit.initRaw(Bridge.onCommit, &bridge),
        );
        nat.setGsoEnabled(true);
        nat.setGsoReady(GsoReady.initRaw(Bridge.onGsoReady, &bridge));

        net_dev.transport.driver_features = virtio_net.Features.MRG_RXBUF;
        try testing.expect(!nat.gsoActive());
        net_dev.transport.driver_features = virtio_net.Features.MRG_RXBUF |
            virtio_net.Features.GUEST_TSO4 | virtio_net.Features.GUEST_CSUM;
        try testing.expect(nat.gsoActive());
    }
}

test "mininat: partial guest ACK shrinking backed-off RTO wakes sleeping pollLoop" {
    test_alloc = testing.allocator;
    defer clearReplies();
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer nat.stop();
    try nat.initPoll();

    var sockets: [2]c_int = undefined;
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets),
    );
    defer net_compat.socketClose(sockets[1]);
    try testSetNonBlocking(sockets[0]);

    const key = TcpKey{ .guest_port = 40015, .remote_ip = .{ 93, 184, 216, 34 }, .remote_port = 443 };
    var snd_buf = try TcpSendBuffer.init(testing.allocator);
    var unacked: [2800]u8 = @splat(0x41);
    try testing.expect(snd_buf.append(&unacked));

    const now_ns = nowNanos();
    const backed_off_deadline = now_ns + MAX_RTO_NS;
    try nat.tcp_flows.put(key, .{
        .socket = sockets[0],
        .state = .established,
        .snd_nxt = 1000 + 2800,
        .snd_una = 1000,
        .snd_wnd = 65_535,
        .snd_buf = snd_buf,
        .rcv_nxt = 500,
        .rto_ns = MAX_RTO_NS,
        .rt_deadline_ns = backed_off_deadline,
        .last_used = nowSeconds(),
    });
    const stored = nat.tcp_flows.getPtr(key).?;
    nat.registerTcpFlow(key, stored, true);

    // Simulate pollLoop sleeping until the backed-off 4s RTO deadline.
    nat.poll_deadline_ns.store(backed_off_deadline, .release);
    nat.wake_pipe.drain();

    // Guest sends a partial ACK retiring 1400 of 2800 unacked bytes.
    var ack_frame: [54]u8 = @splat(0);
    @memcpy(ack_frame[0..6], &GATEWAY_MAC);
    @memcpy(ack_frame[6..12], &GUEST_MAC);
    std.mem.writeInt(u16, ack_frame[12..14], ETHERTYPE_IP, .big);
    ack_frame[14] = 0x45;
    std.mem.writeInt(u16, ack_frame[16..18], 40, .big);
    ack_frame[23] = 6;
    @memcpy(ack_frame[26..30], &GUEST_IP);
    @memcpy(ack_frame[30..34], &key.remote_ip);
    std.mem.writeInt(u16, ack_frame[34..36], key.guest_port, .big);
    std.mem.writeInt(u16, ack_frame[36..38], key.remote_port, .big);
    std.mem.writeInt(u32, ack_frame[38..42], 500, .big);
    std.mem.writeInt(u32, ack_frame[42..46], 1000 + 1400, .big);
    ack_frame[46] = 5 << 4;
    ack_frame[47] = MiniNat.TCP_ACK;
    std.mem.writeInt(u16, ack_frame[48..50], 65_535, .big);

    nat.handleFrame(&ack_frame);

    try testing.expectEqual(INITIAL_RTO_NS, stored.rto_ns);
    try testing.expect(stored.rt_deadline_ns > 0);
    try testing.expect(stored.rt_deadline_ns < backed_off_deadline);

    var pfd = [_]std.c.pollfd{.{ .fd = nat.wake_pipe.read_fd, .events = std.c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(c_int, 1), std.c.poll(&pfd, 1, 0));
    try testing.expect((pfd[0].revents & std.c.POLL.IN) != 0);
}

test "mininat: O(1) computeWaitTimeoutMs tracks earliest TCP timer and avoids 1ms poll on !rx_ok" {
    var nat = MiniNat.init(testing.allocator, Reply.initRaw(testReply, null));
    defer {
        nat.udp_flows.deinit();
        nat.tcp_flows.deinit();
        nat.icmp_flows.deinit();
        nat.listeners.deinit(testing.allocator);
    }
    try nat.initPoll();
    defer nat.deinitPoll();

    // No flows and !rx_ok: must wait indefinitely (-1), no 1ms polling fallback.
    try testing.expectEqual(@as(i32, -1), nat.computeWaitTimeoutMs(false));

    // Populate 256 UDP + 256 established inbound TCP flows (idle-exempt) with a single
    // armed TCP timer; O(1) computeWaitTimeoutMs must find that exact deadline.
    const now_s = nowSeconds();
    const now_ns = nowNanos();
    for (0..MiniNat.UDP_FLOW_MAX) |i| {
        const key = UdpKey{
            .guest_port = @intCast(20000 + i),
            .remote_ip = .{ 8, 8, 8, 8 },
            .remote_port = 53,
        };
        try nat.udp_flows.put(key, .{ .socket = -1, .last_used = now_s });
        nat.noteIdleDeadline(now_s + MiniNat.UDP_IDLE_TIMEOUT_S + 1);
    }
    for (0..MiniNat.TCP_FLOW_MAX) |i| {
        const key = TcpKey{
            .guest_port = 8080,
            .remote_ip = MiniNat.intToIp(INBOUND_IP_FIRST + @as(u32, @intCast(i))),
            .remote_port = @intCast(30000 + i),
        };
        const rt_ns: i64 = if (i == 137) now_ns + 50 * std.time.ns_per_ms else 0;
        try nat.tcp_flows.put(key, .{
            .socket = -1,
            .state = .established,
            .snd_nxt = 1,
            .snd_una = 1,
            .rcv_nxt = 1,
            .rt_deadline_ns = rt_ns,
            .last_used = now_s,
        });
        if (rt_ns != 0) nat.syncTcpTimer(key, nat.tcp_flows.getPtr(key).?);
    }

    const timeout_ms = nat.computeWaitTimeoutMs(false);
    try testing.expect(timeout_ms >= 1 and timeout_ms <= 60);
    try testing.expectEqual(nat.tcp_timers.peekMinNs(), nat.earliest_tcp_timer_ns);

    // Clear that timer: next deadline must fall back to the ~61s UDP idle timeout, NOT 1ms.
    const armed_key = TcpKey{
        .guest_port = 8080,
        .remote_ip = MiniNat.intToIp(INBOUND_IP_FIRST + 137),
        .remote_port = 30000 + 137,
    };
    const armed_flow = nat.tcp_flows.getPtr(armed_key).?;
    armed_flow.rt_deadline_ns = 0;
    nat.syncTcpTimer(armed_key, armed_flow);

    const idle_ms = nat.computeWaitTimeoutMs(false);
    try testing.expect(idle_ms > 1000);
    try testing.expectEqual(@as(i64, 0), nat.earliest_tcp_timer_ns);
}
