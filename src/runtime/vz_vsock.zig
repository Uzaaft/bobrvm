//! Forward a private host Unix socket through Virtualization.framework vsock.
//!
//! The accept thread only owns host file descriptors. VZ calls are dispatched
//! to the main queue used by the VM, and completed streams are multiplexed by
//! a single kqueue-based non-blocking relay thread without passing through
//! Ethernet, TCP, or MiniNat.

pub const Bridge = @This();

const std = @import("std");
const objc = @import("objc");

const global = @import("../global.zig");
const net_compat = @import("../compat/net.zig");
const vz_process_policy = @import("vz_process_policy.zig");

const Allocator = std.mem.Allocator;
const Object = objc.Object;
const id = objc.c.id;

const log = std.log.scoped(.vz_vsock);
const unix_path_bytes_max = @sizeOf(@FieldType(std.posix.sockaddr.un, "path"));
const docker_port: u32 = 62_375;
const ready_port: u32 = 62_376;
const connection_count_max: usize = 64;
const worker_stack_bytes: usize = 256 * 1024;
const stream_buffer_bytes: usize = 64 * 1024;
const relay_wake_ident: usize = 1;
const relay_events_batch: usize = 64;

const DispatchQueue = *anyopaque;
const DispatchWork = *const fn (?*anyopaque) callconv(.c) void;

extern "c" var _dispatch_main_q: anyopaque;
extern "c" fn dispatch_async_f(
    queue: DispatchQueue,
    context: ?*anyopaque,
    work: DispatchWork,
) void;
extern "c" fn close(fd: c_int) c_int;

alloc: Allocator,
path: []u8,
listener: std.posix.socket_t,
state: *State,
accept_thread: ?std.Thread = null,
relay_thread: ?std.Thread = null,
ready_pipe: net_compat.WakePipe,
ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
ready_listener: ?Object = null,
ready_delegate: ?Object = null,
ready_connection: ?Object = null,

const StreamBuffer = struct {
    data: [stream_buffer_bytes]u8 = undefined,
    head: usize = 0,
    len: usize = 0,

    comptime {
        std.debug.assert(std.math.isPowerOfTwo(stream_buffer_bytes));
    }

    fn isEmpty(self: *const StreamBuffer) bool {
        return self.len == 0;
    }

    fn isFull(self: *const StreamBuffer) bool {
        return self.len == stream_buffer_bytes;
    }

    fn writableSlice(self: *StreamBuffer) []u8 {
        const free = stream_buffer_bytes - self.len;
        if (free == 0) return self.data[0..0];
        const tail = (self.head + self.len) & (stream_buffer_bytes - 1);
        const contiguous = @min(free, stream_buffer_bytes - tail);
        return self.data[tail..][0..contiguous];
    }

    fn commitWrite(self: *StreamBuffer, count: usize) void {
        std.debug.assert(count <= stream_buffer_bytes - self.len);
        self.len += count;
    }

    fn readableSlice(self: *const StreamBuffer) []const u8 {
        if (self.len == 0) return self.data[0..0];
        const contiguous = @min(self.len, stream_buffer_bytes - self.head);
        return self.data[self.head..][0..contiguous];
    }

    fn commitRead(self: *StreamBuffer, count: usize) void {
        std.debug.assert(count <= self.len);
        self.head = (self.head + count) & (stream_buffer_bytes - 1);
        self.len -= count;
        if (self.len == 0) self.head = 0;
    }

    fn clear(self: *StreamBuffer) void {
        self.head = 0;
        self.len = 0;
    }
};

const State = struct {
    alloc: Allocator,
    references: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    connection_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    kq: c_int = -1,
    socket_device: ?Object = null,
    // VM-queue owned. A restore can resume before the guest proxy has started.
    guest_notified: bool = false,
    pending: [connection_count_max]?*Request = @splat(null),
    performance_policy: ?*vz_process_policy.Controller = null,
    incoming_mutex: std.Io.Mutex = .init,
    incoming: [connection_count_max]?*Proxy = @splat(null),
    incoming_count: usize = 0,

    fn retain(self: *State) void {
        const previous = self.references.fetchAdd(1, .monotonic);
        std.debug.assert(previous > 0);
    }

    fn release(self: *State) void {
        const previous = self.references.fetchSub(1, .acq_rel);
        std.debug.assert(previous > 0);
        if (previous != 1) return;
        if (self.kq >= 0) _ = close(self.kq);
        if (self.socket_device) |device| device.release();
        const alloc = self.alloc;
        self.* = undefined;
        alloc.destroy(self);
    }

    fn wakeRelay(self: *const State) void {
        if (self.kq < 0) return;
        const trigger = std.c.Kevent{
            .ident = relay_wake_ident,
            .filter = std.c.EVFILT.USER,
            .flags = 0,
            .fflags = std.c.NOTE.TRIGGER,
            .data = 0,
            .udata = 0,
        };
        _ = std.c.kevent(self.kq, @ptrCast(&trigger), 1, undefined, 0, null);
    }
};

const Request = struct {
    state: *State,
    client_fd: std.posix.socket_t,
    guest_notified: bool = false,
};

const Proxy = struct {
    client_fd: std.posix.socket_t,
    vsock_fd: std.posix.socket_t,
    /// Owned VZVirtioSocketConnection; closing it closes `vsock_fd`.
    /// Null only in unit tests that relay plain socket pairs directly.
    connection: ?Object,
    c2v: StreamBuffer = .{},
    v2c: StreamBuffer = .{},
    client_eof: bool = false,
    vsock_eof: bool = false,
    client_wr_shutdown: bool = false,
    vsock_wr_shutdown: bool = false,
    client_read_armed: bool = false,
    client_write_armed: bool = false,
    vsock_read_armed: bool = false,
    vsock_write_armed: bool = false,
};

const ConnectBlock = objc.Block(struct {
    request: *Request,
}, .{ id, id }, void);

pub fn create(
    alloc: Allocator,
    path: []const u8,
    performance_policy: ?*vz_process_policy.Controller,
) !*Bridge {
    if (path.len == 0 or path.len >= unix_path_bytes_max) return error.NameTooLong;
    const self = try alloc.create(Bridge);
    errdefer alloc.destroy(self);
    const owned_path = try alloc.dupe(u8, path);
    errdefer alloc.free(owned_path);
    const state = try alloc.create(State);
    errdefer alloc.destroy(state);
    const kq = try initKqueue();
    errdefer _ = close(kq);
    state.* = .{ .alloc = alloc, .kq = kq, .performance_policy = performance_policy };
    const listener = try createListener(owned_path);
    errdefer {
        net_compat.socketClose(listener);
        unlinkSocket(owned_path);
    }
    var ready_pipe = try net_compat.WakePipe.init();
    errdefer ready_pipe.deinit();
    self.* = .{
        .ready_pipe = ready_pipe,
        .alloc = alloc,
        .path = owned_path,
        .listener = listener,
        .state = state,
    };
    self.state.running.store(true, .release);
    errdefer {
        self.state.running.store(false, .release);
        self.state.wakeRelay();
    }
    self.relay_thread = try std.Thread.spawn(
        .{ .stack_size = worker_stack_bytes },
        relayLoop,
        .{self.state},
    );
    errdefer if (self.relay_thread) |thread| {
        self.state.running.store(false, .release);
        self.state.wakeRelay();
        thread.join();
    };
    self.accept_thread = try std.Thread.spawn(
        .{ .stack_size = worker_stack_bytes },
        acceptLoop,
        .{self},
    );
    return self;
}

fn initKqueue() !c_int {
    const kq = std.c.kqueue();
    if (kq < 0) return error.KqueueFailed;
    errdefer _ = close(kq);
    const wake_event = std.c.Kevent{
        .ident = relay_wake_ident,
        .filter = std.c.EVFILT.USER,
        .flags = std.c.EV.ADD | std.c.EV.CLEAR,
        .fflags = 0,
        .data = 0,
        .udata = 0,
    };
    if (std.c.kevent(kq, @ptrCast(&wake_event), 1, undefined, 0, null) < 0) {
        return error.KqueueFailed;
    }
    return kq;
}

pub fn setSocketDevice(self: *Bridge, device: Object) error{ReadyListenerFailed}!void {
    std.debug.assert(self.state.socket_device == null);
    std.debug.assert(device.value != null);
    const delegate = try createReadyDelegate(self);
    errdefer delegate.release();
    const listener = objc.getClass("VZVirtioSocketListener").?.msgSend(Object, "new", .{});
    if (listener.value == null) return error.ReadyListenerFailed;
    listener.msgSend(void, "setDelegate:", .{delegate.value});
    device.msgSend(void, "setSocketListener:forPort:", .{ listener.value, ready_port });
    self.ready_delegate = delegate;
    self.ready_listener = listener;
    self.state.socket_device = device.retain();
}

/// The guest listener survives a saved-state restore. Called on the VM queue
/// after resume completes; Docker's HTTP response still confirms daemon readiness.
pub fn resumeReady(self: *Bridge) void {
    self.ready.store(true, .release);
    self.ready_pipe.signal();
}

fn createReadyDelegate(self: *Bridge) error{ReadyListenerFailed}!Object {
    const name = "BobrvmDockerReadyDelegate";
    const class = objc.getClass(name) orelse blk: {
        const class = objc.allocateClassPair(objc.getClass("NSObject"), name) orelse
            return error.ReadyListenerFailed;
        errdefer objc.disposeClassPair(class);
        const alignment_log2 = @ctz(@as(usize, @alignOf(*Bridge)));
        const added_ivar = objc.c.class_addIvar(
            class.value,
            "bridge",
            @sizeOf(*Bridge),
            @intCast(alignment_log2),
            "^v",
        );
        if (added_ivar == 0 or
            !class.addMethod("listener:shouldAcceptNewConnection:fromSocketDevice:", readyNotification))
        {
            return error.ReadyListenerFailed;
        }
        objc.registerClassPair(class);
        break :blk class;
    };
    const delegate = class.msgSend(Object, "new", .{});
    if (delegate.value == null) return error.ReadyListenerFailed;
    _ = objc.c.object_setInstanceVariable(delegate.value, "bridge", self);
    return delegate;
}

fn readyNotification(
    delegate: id,
    _: objc.c.SEL,
    _: id,
    connection: id,
    _: id,
) callconv(.c) objc.c.BOOL {
    var pointer: ?*anyopaque = null;
    _ = objc.c.object_getInstanceVariable(delegate, "bridge", &pointer);
    const self: *Bridge = @ptrCast(@alignCast(pointer.?));
    if (!self.state.running.load(.acquire)) return 0;
    if (self.ready_connection) |previous| {
        previous.msgSend(void, "close", .{});
        previous.release();
    }
    self.ready_connection = Object.fromId(connection).retain();
    self.state.guest_notified = true;
    for (&self.state.pending) |*slot| {
        const request = slot.* orelse continue;
        slot.* = null;
        connectRequest(request);
    }
    self.resumeReady();
    return 1;
}

pub fn connectionCount(self: *const Bridge) u32 {
    return self.state.connection_count.load(.acquire);
}

pub fn destroy(self: *Bridge) void {
    self.state.running.store(false, .release);
    self.ready_pipe.signal();
    self.state.wakeRelay();
    for (&self.state.pending) |*slot| {
        if (slot.*) |request| failRequest(request);
        slot.* = null;
    }
    if (self.ready_listener) |listener| {
        self.state.socket_device.?.msgSend(void, "removeSocketListenerForPort:", .{ready_port});
        listener.msgSend(void, "setDelegate:", .{@as(id, null)});
        listener.release();
    }
    if (self.ready_delegate) |delegate| delegate.release();
    if (self.ready_connection) |connection| {
        connection.msgSend(void, "close", .{});
        connection.release();
    }
    wakeAccept(self.path);
    if (self.accept_thread) |thread| thread.join();
    if (self.relay_thread) |thread| thread.join();
    self.ready_pipe.deinit();
    net_compat.socketClose(self.listener);
    unlinkSocket(self.path);
    const alloc = self.alloc;
    alloc.free(self.path);
    self.state.release();
    self.* = undefined;
    alloc.destroy(self);
}

fn createListener(path: []const u8) !std.posix.socket_t {
    try net_compat.removeStaleUnixSocket(path);
    var pending_buffer: [unix_path_bytes_max]u8 = undefined;
    // A same-length sibling preserves the Unix socket path limit during
    // atomic publication, including paths that already fill sun_path.
    const pending = pending_buffer[0..path.len];
    @memcpy(pending, path);
    pending[pending.len - 1] = if (pending[pending.len - 1] == '~') '^' else '~';
    try net_compat.removeStaleUnixSocket(pending);
    const listener = try net_compat.socketCreate(
        std.posix.AF.UNIX,
        std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK,
        0,
    );
    errdefer net_compat.socketClose(listener);
    var address: std.posix.sockaddr.un = undefined;
    @memset(std.mem.asBytes(&address), 0);
    address.family = std.posix.AF.UNIX;
    @memcpy(address.path[0..pending.len], pending);
    const address_len = @offsetOf(std.posix.sockaddr.un, "path") + pending.len + 1;
    try net_compat.bind(listener, @ptrCast(&address), @intCast(address_len));
    errdefer unlinkSocket(pending);
    try chmodSocket(pending);
    try net_compat.listen(listener, 32);
    // Publish only after listen: a directory watcher must never observe a
    // socket which is bound but still refuses connections.
    try std.Io.Dir.renameAbsolute(pending, path, global.io());
    return listener;
}

fn acceptLoop(self: *Bridge) void {
    // Keep early clients in the Unix listen backlog until the guest proxy can
    // accept them. Readiness is a latched notification, never a retry timer.
    while (self.state.running.load(.acquire) and !self.ready.load(.acquire)) {
        self.ready_pipe.wait(null) catch return;
    }
    while (self.state.running.load(.acquire)) {
        const client_fd = std.c.accept(self.listener, null, null);
        if (client_fd < 0) {
            const socket_error = std.c.errno(@as(c_int, -1));
            if (socket_error == .INTR) continue;
            if (socket_error == .AGAIN) {
                waitForAccept(self.listener);
                continue;
            }
            if (self.state.running.load(.acquire)) log.warn("Docker socket accept failed", .{});
            return;
        }
        if (!self.state.running.load(.acquire)) {
            _ = close(client_fd);
            return;
        }
        if (!configureSocket(client_fd)) {
            _ = close(client_fd);
            continue;
        }
        if (self.state.performance_policy) |policy| policy.activity();
        const previous = self.state.connection_count.fetchAdd(1, .acq_rel);
        if (previous >= connection_count_max) {
            _ = self.state.connection_count.fetchSub(1, .acq_rel);
            _ = close(client_fd);
            continue;
        }
        const request = self.state.alloc.create(Request) catch {
            _ = self.state.connection_count.fetchSub(1, .acq_rel);
            _ = close(client_fd);
            continue;
        };
        self.state.retain();
        request.* = .{ .state = self.state, .client_fd = client_fd };
        dispatch_async_f(@ptrCast(&_dispatch_main_q), request, connectRequest);
    }
}

fn waitForAccept(listener: std.posix.socket_t) void {
    var poll_fds = [_]std.posix.pollfd{.{
        .fd = listener,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    _ = std.posix.poll(&poll_fds, -1) catch {};
}

/// Wake the blocking listener wait without racing file-descriptor reuse during
/// teardown. The accept loop discards this stream after observing shutdown.
fn wakeAccept(path: []const u8) void {
    const socket = net_compat.socketCreate(
        std.posix.AF.UNIX,
        std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK,
        0,
    ) catch return;
    defer net_compat.socketClose(socket);

    var address: std.posix.sockaddr.un = undefined;
    @memset(std.mem.asBytes(&address), 0);
    address.family = std.posix.AF.UNIX;
    @memcpy(address.path[0..path.len], path);
    const address_len = @offsetOf(std.posix.sockaddr.un, "path") + path.len + 1;
    net_compat.connect(socket, @ptrCast(&address), @intCast(address_len)) catch {};
}

fn configureSocket(fd: std.posix.socket_t) bool {
    const current = std.c.fcntl(fd, std.c.F.GETFL);
    if (current < 0) return false;
    var flags: std.c.O = @bitCast(@as(u32, @intCast(current)));
    flags.NONBLOCK = true;
    if (std.c.fcntl(fd, std.c.F.SETFL, @as(u32, @bitCast(flags))) < 0) return false;
    const one: c_int = 1;
    _ = std.c.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    return true;
}

fn connectRequest(context: ?*anyopaque) callconv(.c) void {
    const request: *Request = @ptrCast(@alignCast(context.?));
    const state = request.state;
    if (!state.running.load(.acquire)) return failRequest(request);
    const device = state.socket_device orelse return failRequest(request);
    request.guest_notified = state.guest_notified;
    var block = ConnectBlock.init(.{ .request = request }, connectCompletion);
    device.msgSend(void, "connectToPort:completionHandler:", .{ docker_port, &block });
}

fn connectCompletion(
    block: *const ConnectBlock.Context,
    connection_id: id,
    error_id: id,
) callconv(.c) void {
    const request = block.request;
    const state = request.state;
    if (!state.running.load(.acquire)) return failRequest(request);
    if (error_id != null or connection_id == null) {
        // Resume is an opportunity to connect, not proof that a snapshot was
        // taken after proxy startup. Park failures until its actual notification.
        if (!request.guest_notified and state.guest_notified) return connectRequest(request);
        if (!state.guest_notified) {
            for (&state.pending) |*slot| {
                if (slot.* != null) continue;
                slot.* = request;
                return;
            }
        }
        return failRequest(request);
    }
    const connection = Object.fromId(connection_id).retain();
    const vsock_fd = connection.msgSend(c_int, "fileDescriptor", .{});
    if (vsock_fd < 0) {
        connection.release();
        return failRequest(request);
    }
    startProxy(state, request.client_fd, connection, vsock_fd) catch {
        connection.msgSend(void, "close", .{});
        connection.release();
        return failRequest(request);
    };
    finishRequest(request, false);
}

fn startProxy(
    state: *State,
    client_fd: std.posix.socket_t,
    connection: ?Object,
    vsock_fd: std.posix.socket_t,
) !void {
    if (!configureSocket(vsock_fd)) return error.SocketSetupFailed;
    const proxy = try state.alloc.create(Proxy);
    errdefer state.alloc.destroy(proxy);
    proxy.client_fd = client_fd;
    proxy.vsock_fd = vsock_fd;
    proxy.connection = connection;
    proxy.c2v.head = 0;
    proxy.c2v.len = 0;
    proxy.v2c.head = 0;
    proxy.v2c.len = 0;
    proxy.client_eof = false;
    proxy.vsock_eof = false;
    proxy.client_wr_shutdown = false;
    proxy.vsock_wr_shutdown = false;
    proxy.client_read_armed = false;
    proxy.client_write_armed = false;
    proxy.vsock_read_armed = false;
    proxy.vsock_write_armed = false;

    const io = global.io();
    state.incoming_mutex.lockUncancelable(io);
    if (!state.running.load(.acquire) or state.incoming_count >= state.incoming.len) {
        state.incoming_mutex.unlock(io);
        return error.ConnectionLimit;
    }
    state.incoming[state.incoming_count] = proxy;
    state.incoming_count += 1;
    state.incoming_mutex.unlock(io);
    state.wakeRelay();
}

fn encodeUdata(slot: usize, is_vsock: bool) usize {
    return ((slot + 1) << 1) | @intFromBool(is_vsock);
}

fn relayLoop(state: *State) void {
    var active: [connection_count_max]?*Proxy = @splat(null);
    defer {
        drainIncomingAndClose(state);
        for (&active) |*slot| {
            if (slot.* != null) closeProxy(state, slot);
        }
    }

    var events: [relay_events_batch]std.c.Kevent = undefined;
    while (state.running.load(.acquire)) {
        drainIncoming(state, &active);
        const count = std.c.kevent(state.kq, undefined, 0, &events, events.len, null);
        if (count < 0) {
            if (std.c.errno(@as(c_int, -1)) == .INTR) continue;
            log.warn("vsock relay kevent failed", .{});
            return;
        }
        if (!state.running.load(.acquire)) return;

        for (events[0..@intCast(count)]) |ev| {
            if (ev.filter == std.c.EVFILT.USER) {
                // Incoming proxies are drained at the top of the outer loop once
                // all events in this kevent batch have been processed so a newly
                // accepted proxy cannot reuse a slot referenced later in the batch.
                continue;
            }
            if (ev.udata < 2) continue;
            const slot = (ev.udata >> 1) - 1;
            if (slot >= active.len) continue;
            const proxy = active[slot] orelse continue;

            if (ev.flags & std.c.EV.ERROR != 0) {
                closeProxy(state, &active[slot]);
                continue;
            }
            if (!pumpProxy(proxy)) {
                closeProxy(state, &active[slot]);
                continue;
            }
            if (!syncFilters(state.kq, proxy, slot)) {
                closeProxy(state, &active[slot]);
            }
        }
    }
}

fn drainIncoming(state: *State, active: *[connection_count_max]?*Proxy) void {
    var batch: [connection_count_max]?*Proxy = undefined;
    const io = global.io();
    state.incoming_mutex.lockUncancelable(io);
    const count = state.incoming_count;
    for (0..count) |index| {
        batch[index] = state.incoming[index];
        state.incoming[index] = null;
    }
    state.incoming_count = 0;
    state.incoming_mutex.unlock(io);

    for (batch[0..count]) |maybe_proxy| {
        const proxy = maybe_proxy orelse continue;
        const free_slot = findFreeSlot(active) orelse {
            var orphan: ?*Proxy = proxy;
            closeProxy(state, &orphan);
            continue;
        };
        active[free_slot] = proxy;
        if (!pumpProxy(proxy) or !syncFilters(state.kq, proxy, free_slot)) {
            closeProxy(state, &active[free_slot]);
        }
    }
}

fn drainIncomingAndClose(state: *State) void {
    var batch: [connection_count_max]?*Proxy = undefined;
    const io = global.io();
    state.incoming_mutex.lockUncancelable(io);
    const count = state.incoming_count;
    for (0..count) |index| {
        batch[index] = state.incoming[index];
        state.incoming[index] = null;
    }
    state.incoming_count = 0;
    state.incoming_mutex.unlock(io);

    for (batch[0..count]) |maybe_proxy| {
        var orphan: ?*Proxy = maybe_proxy orelse continue;
        closeProxy(state, &orphan);
    }
}

fn findFreeSlot(active: *const [connection_count_max]?*Proxy) ?usize {
    for (active, 0..) |slot, index| {
        if (slot == null) return index;
    }
    return null;
}

/// Drive both relay directions non-blockingly. Returns false when both
/// directions have completed half-close or terminated.
fn pumpProxy(proxy: *Proxy) bool {
    // Bound iterations per wakeup so one fast stream cannot starve peers.
    const max_rounds: usize = 8;
    for (0..max_rounds) |_| {
        var progressed = false;
        pumpDirection(
            proxy.client_fd,
            proxy.vsock_fd,
            &proxy.c2v,
            &proxy.client_eof,
            &proxy.vsock_wr_shutdown,
            &progressed,
        );

        pumpDirection(
            proxy.vsock_fd,
            proxy.client_fd,
            &proxy.v2c,
            &proxy.vsock_eof,
            &proxy.client_wr_shutdown,
            &progressed,
        );

        if (proxy.client_wr_shutdown and proxy.vsock_wr_shutdown) return false;
        if (!progressed) break;
    }
    return !(proxy.client_wr_shutdown and proxy.vsock_wr_shutdown);
}

fn abortDirection(
    source_fd: std.posix.socket_t,
    buffer: *StreamBuffer,
    source_eof: *bool,
    dest_wr_shutdown: *bool,
    progressed: *bool,
) void {
    buffer.clear();
    source_eof.* = true;
    dest_wr_shutdown.* = true;
    _ = std.c.shutdown(source_fd, std.posix.SHUT.RD);
    progressed.* = true;
}

fn pumpDirection(
    source_fd: std.posix.socket_t,
    dest_fd: std.posix.socket_t,
    buffer: *StreamBuffer,
    source_eof: *bool,
    dest_wr_shutdown: *bool,
    progressed: *bool,
) void {
    if (!source_eof.* and !buffer.isFull()) {
        const dst = buffer.writableSlice();
        const read_count = std.c.read(source_fd, dst.ptr, dst.len);
        if (read_count > 0) {
            buffer.commitWrite(@intCast(read_count));
            progressed.* = true;
        } else if (read_count == 0) {
            source_eof.* = true;
            progressed.* = true;
        } else {
            const err = std.c.errno(@as(c_int, -1));
            if (err != .AGAIN and err != .INTR) {
                // Treat read errors as source EOF so buffered bytes still flush
                // and the opposite direction continues draining cleanly.
                source_eof.* = true;
                progressed.* = true;
            }
        }
    }

    if (!buffer.isEmpty() and !dest_wr_shutdown.*) {
        const src = buffer.readableSlice();
        const sent = std.c.send(dest_fd, src.ptr, src.len, std.posix.MSG.NOSIGNAL);
        if (sent > 0) {
            buffer.commitRead(@intCast(sent));
            progressed.* = true;
        } else if (sent == 0) {
            abortDirection(source_fd, buffer, source_eof, dest_wr_shutdown, progressed);
        } else {
            const err = std.c.errno(@as(c_int, -1));
            if (err != .AGAIN and err != .INTR) {
                // Tear down only this direction so any response already queued
                // in the opposite direction (e.g. HTTP 413 before close) still
                // reaches the peer.
                abortDirection(source_fd, buffer, source_eof, dest_wr_shutdown, progressed);
            }
        }
    }

    if (source_eof.* and buffer.isEmpty() and !dest_wr_shutdown.*) {
        _ = std.c.shutdown(dest_fd, std.posix.SHUT.WR);
        dest_wr_shutdown.* = true;
        progressed.* = true;
    }
}

fn syncFilters(kq: c_int, proxy: *Proxy, slot: usize) bool {
    var changes: [4]std.c.Kevent = undefined;
    var count: usize = 0;

    const want_client_read = !proxy.client_eof and !proxy.c2v.isFull();
    const want_client_write = !proxy.v2c.isEmpty() and !proxy.client_wr_shutdown;
    const want_vsock_read = !proxy.vsock_eof and !proxy.v2c.isFull();
    const want_vsock_write = !proxy.c2v.isEmpty() and !proxy.vsock_wr_shutdown;

    appendFilterDelta(
        &changes,
        &count,
        proxy.client_fd,
        std.c.EVFILT.READ,
        encodeUdata(slot, false),
        &proxy.client_read_armed,
        want_client_read,
    );
    appendFilterDelta(
        &changes,
        &count,
        proxy.client_fd,
        std.c.EVFILT.WRITE,
        encodeUdata(slot, false),
        &proxy.client_write_armed,
        want_client_write,
    );
    appendFilterDelta(
        &changes,
        &count,
        proxy.vsock_fd,
        std.c.EVFILT.READ,
        encodeUdata(slot, true),
        &proxy.vsock_read_armed,
        want_vsock_read,
    );
    appendFilterDelta(
        &changes,
        &count,
        proxy.vsock_fd,
        std.c.EVFILT.WRITE,
        encodeUdata(slot, true),
        &proxy.vsock_write_armed,
        want_vsock_write,
    );

    if (count == 0) return true;
    return std.c.kevent(kq, &changes, @intCast(count), undefined, 0, null) >= 0;
}

fn appendFilterDelta(
    changes: *[4]std.c.Kevent,
    count: *usize,
    fd: std.posix.socket_t,
    filter: i16,
    udata: usize,
    armed: *bool,
    want: bool,
) void {
    if (armed.* == want) return;
    changes[count.*] = .{
        .ident = @intCast(fd),
        .filter = filter,
        .flags = if (want) std.c.EV.ADD else std.c.EV.DELETE,
        .fflags = 0,
        .data = 0,
        .udata = udata,
    };
    count.* += 1;
    armed.* = want;
}

fn disarmAllFilters(kq: c_int, proxy: *Proxy) void {
    var changes: [4]std.c.Kevent = undefined;
    var count: usize = 0;
    appendFilterDelta(
        &changes,
        &count,
        proxy.client_fd,
        std.c.EVFILT.READ,
        0,
        &proxy.client_read_armed,
        false,
    );
    appendFilterDelta(
        &changes,
        &count,
        proxy.client_fd,
        std.c.EVFILT.WRITE,
        0,
        &proxy.client_write_armed,
        false,
    );
    appendFilterDelta(
        &changes,
        &count,
        proxy.vsock_fd,
        std.c.EVFILT.READ,
        0,
        &proxy.vsock_read_armed,
        false,
    );
    appendFilterDelta(
        &changes,
        &count,
        proxy.vsock_fd,
        std.c.EVFILT.WRITE,
        0,
        &proxy.vsock_write_armed,
        false,
    );
    if (count > 0) {
        _ = std.c.kevent(kq, &changes, @intCast(count), undefined, 0, null);
    }
}

fn closeProxy(state: *State, slot: *?*Proxy) void {
    const proxy = slot.* orelse return;
    slot.* = null;
    // Disarm kqueue filters before closing descriptors so vsock_fd is removed
    // cleanly before VZVirtioSocketConnection closes it.
    disarmAllFilters(state.kq, proxy);
    _ = close(proxy.client_fd);
    if (proxy.connection) |connection| {
        connection.msgSend(void, "close", .{});
        connection.release();
    } else {
        _ = close(proxy.vsock_fd);
    }
    _ = state.connection_count.fetchSub(1, .acq_rel);
    state.alloc.destroy(proxy);
}

fn failRequest(request: *Request) void {
    _ = close(request.client_fd);
    finishRequest(request, true);
}

fn finishRequest(request: *Request, release_connection: bool) void {
    const state = request.state;
    const alloc = state.alloc;
    alloc.destroy(request);
    if (release_connection) _ = state.connection_count.fetchSub(1, .acq_rel);
    state.release();
}

fn unlinkSocket(path: []const u8) void {
    var buffer: [unix_path_bytes_max:0]u8 = undefined;
    if (path.len >= buffer.len) return;
    @memcpy(buffer[0..path.len], path);
    buffer[path.len] = 0;
    _ = std.c.unlink(buffer[0..path.len :0].ptr);
}

fn chmodSocket(path: []const u8) !void {
    var buffer: [unix_path_bytes_max:0]u8 = undefined;
    if (path.len >= buffer.len) return error.NameTooLong;
    @memcpy(buffer[0..path.len], path);
    buffer[path.len] = 0;
    if (std.c.chmod(buffer[0..path.len :0].ptr, 0o600) != 0) {
        return error.AccessDenied;
    }
}

test "VZ vsock bridge creates a private Unix listener" {
    if (@import("builtin").os.tag != .macos) return;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const io = global.io();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try temporary.dir.realPath(io, &path_buffer);
    const path = try std.fs.path.join(
        std.testing.allocator,
        &.{ path_buffer[0..root_len], "docker.sock" },
    );
    defer std.testing.allocator.free(path);
    const bridge = try Bridge.create(std.testing.allocator, path, null);
    bridge.destroy();
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(io, path, .{}),
    );
}

test "VZ vsock bridge refuses to unlink a live Unix listener" {
    if (@import("builtin").os.tag != .macos) return;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const io = global.io();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try temporary.dir.realPath(io, &path_buffer);
    const path = try std.fs.path.join(
        std.testing.allocator,
        &.{ path_buffer[0..root_len], "docker.sock" },
    );
    defer std.testing.allocator.free(path);
    const first = try createListener(path);
    defer {
        net_compat.socketClose(first);
        unlinkSocket(path);
    }

    try std.testing.expectError(
        error.AddressInUse,
        createListener(path),
    );
    try std.Io.Dir.accessAbsolute(io, path, .{});
}

test "VZ vsock bridge stops with early clients filling its backlog" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try temporary.dir.realPath(global.io(), &path_buffer);
    const path = try std.fs.path.join(
        std.testing.allocator,
        &.{ path_buffer[0..root_len], "docker.sock" },
    );
    defer std.testing.allocator.free(path);
    const bridge = try Bridge.create(std.testing.allocator, path, null);
    errdefer bridge.destroy();
    var clients: [64]?c_int = @splat(null);
    defer for (clients) |client| {
        if (client) |fd| net_compat.socketClose(fd);
    };
    var address = std.mem.zeroes(std.posix.sockaddr.un);
    address.family = std.posix.AF.UNIX;
    @memcpy(address.path[0..path.len], path);
    const address_len = @offsetOf(std.posix.sockaddr.un, "path") + path.len + 1;
    var connected: usize = 0;
    for (&clients) |*client| {
        const fd = try net_compat.socketCreate(
            std.posix.AF.UNIX,
            std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK,
            0,
        );
        client.* = fd;
        if (std.c.connect(fd, @ptrCast(&address), @intCast(address_len)) == 0) connected += 1;
    }
    try std.testing.expect(connected > 0);
    try std.testing.expectEqual(@as(u32, 0), bridge.connectionCount());
    // No guest notification was delivered. Teardown must not make a blocking
    // connection to a full backlog whose accept thread is still gated.
    bridge.destroy();
}

test "VZ vsock kqueue relay preserves half-close and large streams on one thread" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const state = try alloc.create(State);
    const kq = try initKqueue();
    state.* = .{ .alloc = alloc, .kq = kq };
    state.running.store(true, .release);
    const relay = try std.Thread.spawn(.{ .stack_size = worker_stack_bytes }, relayLoop, .{state});
    defer {
        state.running.store(false, .release);
        state.wakeRelay();
        relay.join();
        state.release();
    }

    var client_pair: [2]std.posix.socket_t = undefined;
    var server_pair: [2]std.posix.socket_t = undefined;
    try std.testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &client_pair),
    );
    defer _ = close(client_pair[0]);
    try std.testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &server_pair),
    );
    defer _ = close(server_pair[0]);

    try std.testing.expect(configureSocket(client_pair[1]));
    _ = state.connection_count.fetchAdd(1, .acq_rel);
    try startProxy(state, client_pair[1], null, server_pair[1]);

    // Send >64 KiB (exceeds ring buffer) then half-close client -> server.
    var payload: [96 * 1024]u8 = undefined;
    for (&payload, 0..) |*b, idx| b.* = @truncate(idx *% 31 +% 7);

    const writer = try std.Thread.spawn(.{}, struct {
        fn run(fd: std.posix.socket_t, bytes: []const u8) void {
            var offset: usize = 0;
            while (offset < bytes.len) {
                const n = std.c.send(fd, bytes[offset..].ptr, bytes.len - offset, 0);
                if (n <= 0) break;
                offset += @intCast(n);
            }
            _ = std.c.shutdown(fd, std.posix.SHUT.WR);
        }
    }.run, .{ client_pair[0], &payload });

    var received: [payload.len]u8 = undefined;
    var got: usize = 0;
    while (got < received.len) {
        const n = std.c.read(server_pair[0], received[got..].ptr, received.len - got);
        try std.testing.expect(n > 0);
        got += @intCast(n);
    }
    var eof_byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 0), std.c.read(server_pair[0], &eof_byte, 1));
    writer.join();
    try std.testing.expectEqualSlices(u8, &payload, &received);

    // Server replies AFTER client half-closed its write side.
    const reply = "response after half-close";
    try std.testing.expectEqual(
        @as(isize, reply.len),
        std.c.send(server_pair[0], reply.ptr, reply.len, 0),
    );
    _ = std.c.shutdown(server_pair[0], std.posix.SHUT.WR);

    var reply_buf: [64]u8 = undefined;
    var reply_got: usize = 0;
    while (reply_got < reply.len) {
        const n = std.c.read(client_pair[0], reply_buf[reply_got..].ptr, reply.len - reply_got);
        try std.testing.expect(n > 0);
        reply_got += @intCast(n);
    }
    try std.testing.expectEqualSlices(u8, reply, reply_buf[0..reply_got]);
    try std.testing.expectEqual(@as(isize, 0), std.c.read(client_pair[0], &eof_byte, 1));
}

test "VZ vsock kqueue relay preserves server response on early peer close" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const state = try alloc.create(State);
    const kq = try initKqueue();
    state.* = .{ .alloc = alloc, .kq = kq };
    state.running.store(true, .release);
    const relay = try std.Thread.spawn(.{ .stack_size = worker_stack_bytes }, relayLoop, .{state});
    defer {
        state.running.store(false, .release);
        state.wakeRelay();
        relay.join();
        state.release();
    }

    var client_pair: [2]std.posix.socket_t = undefined;
    var server_pair: [2]std.posix.socket_t = undefined;
    try std.testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &client_pair),
    );
    defer _ = close(client_pair[0]);
    try std.testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &server_pair),
    );

    const one: c_int = 1;
    _ = std.c.setsockopt(
        client_pair[0],
        std.posix.SOL.SOCKET,
        std.posix.SO.NOSIGPIPE,
        &one,
        @sizeOf(c_int),
    );
    try std.testing.expect(configureSocket(client_pair[1]));
    _ = state.connection_count.fetchAdd(1, .acq_rel);
    try startProxy(state, client_pair[1], null, server_pair[1]);

    // Client streams a large request body while the server rejects early.
    var payload: [256 * 1024]u8 = @splat('X');
    const writer = try std.Thread.spawn(.{}, struct {
        fn run(fd: std.posix.socket_t, bytes: []const u8) void {
            var offset: usize = 0;
            while (offset < bytes.len) {
                const n = std.c.send(fd, bytes[offset..].ptr, bytes.len - offset, 0);
                if (n <= 0) break;
                offset += @intCast(n);
            }
        }
    }.run, .{ client_pair[0], &payload });
    defer writer.join();

    // Server reads only the request header, writes HTTP 413, and closes early.
    var header: [16]u8 = undefined;
    var header_got: usize = 0;
    while (header_got < header.len) {
        const n = std.c.read(server_pair[0], header[header_got..].ptr, header.len - header_got);
        try std.testing.expect(n > 0);
        header_got += @intCast(n);
    }
    const response = "HTTP/1.1 413 Payload Too Large\r\nContent-Length: 0\r\n\r\n";
    try std.testing.expectEqual(
        @as(isize, response.len),
        std.c.send(server_pair[0], response.ptr, response.len, 0),
    );
    _ = close(server_pair[0]);

    var reply_buf: [128]u8 = undefined;
    var reply_got: usize = 0;
    while (reply_got < reply_buf.len) {
        const n = std.c.read(client_pair[0], reply_buf[reply_got..].ptr, reply_buf.len - reply_got);
        if (n == 0) break;
        try std.testing.expect(n > 0);
        reply_got += @intCast(n);
    }
    try std.testing.expectEqualStrings(response, reply_buf[0..reply_got]);
}
