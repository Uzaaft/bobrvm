//! Virtio console device from virtio 1.2 section 5.3.
//!
//! Queues:
//!   0: receiveq (host → guest, input to guest)
//!   1: transmitq (guest → host, output from guest)
//!   2: control receiveq (optional, multiport)
//!   3: control transmitq (optional, multiport)

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const callback_binding = @import("../callback.zig");
const global = @import("../global.zig");
const GuestMemory = @import("../guest_memory.zig").GuestMemory;
const mmio = @import("mmio.zig");
const ring = @import("ring.zig");

const log = std.log.scoped(.virtio_console);

pub const Output = callback_binding.Binding1([]const u8, void);

/// Console feature bits.
pub const Features = struct {
    pub const SIZE: u64 = 1 << 0; // Console size in config
    pub const MULTIPORT: u64 = 1 << 1; // Multiple ports
    pub const EMERG_WRITE: u64 = 1 << 2; // Emergency write
};

/// Console config space.
pub const Config = extern struct {
    cols: u16 = 80,
    rows: u16 = 25,
    max_nr_ports: u32 = 1,
    emerg_wr: u32 = 0,
};

/// Console queue indices.
pub const QueueIdx = enum(u32) {
    receive = 0,
    transmit = 1,
    control_receive = 2,
    control_transmit = 3,
};

/// Multiport control events (virtio 1.2 section 5.3.6.2).
pub const ControlEvent = enum(u16) {
    device_ready = 0,
    device_add = 1,
    device_remove = 2,
    port_ready = 3,
    console_port = 4,
    resize = 5,
    port_open = 6,
    port_name = 7,
    _,
};

/// Control message header (payload follows for e.g. port_name).
pub const ControlMsg = extern struct {
    id: u32,
    event: u16,
    value: u16,
};

/// One queued host→guest control message.
const PendingCtrl = struct {
    msg: ControlMsg,
    payload: [48]u8 = undefined,
    payload_len: u8 = 0,
};

const input_buffer_max: usize = 64 * 1024;

const InputBuffer = struct {
    storage: [input_buffer_max]u8 = undefined,
    head: usize = 0,
    count: usize = 0,
    has_data: std.atomic.Value(bool) = .init(false),
    drained_bytes: std.atomic.Value(u64) = .init(0),

    fn hasPending(self: *const InputBuffer) bool {
        return self.has_data.load(.acquire);
    }

    fn append(self: *InputBuffer, data: []const u8) bool {
        assert(self.head < self.storage.len);
        assert(self.count <= self.storage.len);
        if (data.len > self.storage.len - self.count) return false;

        const tail = (self.head + self.count) % self.storage.len;
        const first_len = @min(data.len, self.storage.len - tail);
        @memcpy(self.storage[tail..][0..first_len], data[0..first_len]);
        @memcpy(self.storage[0 .. data.len - first_len], data[first_len..]);
        self.count += data.len;
        if (self.count > 0) self.has_data.store(true, .release);

        assert(self.count <= self.storage.len);
        return true;
    }

    fn copyAt(self: *const InputBuffer, offset: usize, dst: []u8) usize {
        assert(self.head < self.storage.len);
        assert(self.count <= self.storage.len);
        if (offset >= self.count) return 0;

        const copy_len = @min(dst.len, self.count - offset);
        const start = (self.head + offset) % self.storage.len;
        const first_len = @min(copy_len, self.storage.len - start);
        @memcpy(dst[0..first_len], self.storage[start..][0..first_len]);
        @memcpy(dst[first_len..copy_len], self.storage[0 .. copy_len - first_len]);
        return copy_len;
    }

    pub fn consume(self: *InputBuffer, count: usize) void {
        assert(count <= self.count);
        assert(self.count <= self.storage.len);
        self.head = (self.head + count) % self.storage.len;
        self.count -= count;
        if (count > 0) _ = self.drained_bytes.fetchAdd(count, .release);
        if (self.count == 0) {
            self.head = 0;
            self.has_data.store(false, .release);
        }
    }

    pub fn firstSlice(self: *const InputBuffer) []const u8 {
        assert(self.head < self.storage.len);
        assert(self.count <= self.storage.len);
        const len = @min(self.count, self.storage.len - self.head);
        return self.storage[self.head..][0..len];
    }

    pub fn secondSlice(self: *const InputBuffer) []const u8 {
        assert(self.head < self.storage.len);
        assert(self.count <= self.storage.len);
        return self.storage[0 .. self.count - self.firstSlice().len];
    }

    pub fn replace(self: *InputBuffer, data: []const u8) bool {
        assert(self.head < self.storage.len);
        assert(self.count <= self.storage.len);
        if (data.len > self.storage.len) return false;
        self.head = 0;
        self.count = 0;
        self.has_data.store(false, .release);
        return self.append(data);
    }
};

/// A multiport serial port (ports 1..N; port 0 is the console itself).
const Port = struct {
    /// Static name announced via PORT_NAME (e.g. "org.qemu.guest_agent.0");
    /// shows up in the guest at /sys/class/virtio-ports/vportXpY/name.
    name: []const u8,
    /// Guest→host data sink; unset means data is dropped.
    output: ?Output = null,
    /// Host→guest bytes awaiting rx buffers. Guarded by the console's
    /// input_mutex (same append-on-host-thread/drain-on-vCPU pattern).
    input_buffer: InputBuffer = .{},
    /// Guest-side open state (PORT_OPEN from the guest).
    guest_open: bool = false,
};

/// Console device.
pub const Console = struct {
    alloc: Allocator,
    transport: mmio.Transport,
    config: Config,

    /// Shadow cursors for the guest-owned receive and transmit queues.
    receive_last_avail: u16,
    transmit_last_avail: u16,

    /// Output buffer (guest → host).
    output_buffer: std.ArrayListUnmanaged(u8),

    /// Coalesce buffer for byte-at-a-time EMERG_WRITE config writes.
    emerg_buf: [EMERG_BUF_SIZE]u8 = undefined,
    emerg_len: usize = 0,
    emerg_pending: std.atomic.Value(bool) = .init(false),

    /// Input buffer (host → guest). Guarded by input_mutex: the host
    /// input thread appends, the vCPU thread drains.
    input_buffer: InputBuffer,
    input_mutex: std.Io.Mutex,
    /// Atomic mirror of port-0 receive queue readiness so host threads can
    /// query rxActive() without holding machine_lock.
    rx_ready: std.atomic.Value(bool) = .init(false),

    /// Callback for output data.
    output: ?Output,

    /// Guest memory accessor.
    guest_memory: ?GuestMemory,

    /// Multiport: named ports 1..N (empty = plain single-port console).
    ports: []Port,
    /// Host→guest control messages awaiting control-rx buffers.
    ctrl_pending: std.ArrayListUnmanaged(PendingCtrl) = .empty,
    /// last_avail cursors for the multiport queues (control + per-port),
    /// indexed by queue index. Port 0 uses the dedicated cursors above.
    mp_last_avail: [mmio.Transport.MAX_QUEUES]u16 = @splat(0),

    pub const Error = Allocator.Error;
    pub const QUEUE_SIZE: u16 = 128;
    pub const INPUT_BUFFER_MAX: usize = input_buffer_max;
    pub const EMERG_BUF_SIZE: usize = 4096;

    const AllocationLayout = struct {
        ports_offset: usize,
        queues_offset: usize,
        queue_count: usize,
        size: usize,
    };

    fn allocationLayout(port_count: usize) AllocationLayout {
        assert(port_count <= (mmio.Transport.MAX_QUEUES - 4) / 2);
        assert(@alignOf(Console) >= @max(@alignOf(Port), @alignOf(mmio.QueueConfig)));

        const ports_offset = std.mem.alignForward(
            usize,
            @sizeOf(Console),
            @alignOf(Port),
        );
        const ports_end = ports_offset + @sizeOf(Port) * port_count;
        const queues_offset = std.mem.alignForward(usize, ports_end, @alignOf(mmio.QueueConfig));
        const queue_count = if (port_count > 0) 4 + 2 * port_count else 2;
        return .{
            .ports_offset = ports_offset,
            .queues_offset = queues_offset,
            .queue_count = queue_count,
            .size = queues_offset + @sizeOf(mmio.QueueConfig) * queue_count,
        };
    }

    /// Queue indices for multiport port p (p >= 1).
    fn portRxQueue(port: u32) u32 {
        return 2 * (port + 1);
    }
    fn portTxQueue(port: u32) u32 {
        return 2 * (port + 1) + 1;
    }

    fn pendingEntries(qc: mmio.QueueConfig, last_avail: u16, avail_idx: u16) ?u16 {
        if (qc.num == 0 or qc.num > QUEUE_SIZE) return null;
        const pending = avail_idx -% last_avail;
        if (pending > qc.num) {
            log.debug("rejecting avail jump {} larger than queue {}", .{ pending, qc.num });
            return null;
        }
        return pending;
    }

    /// `port_names`: names for extra ports 1..N (port 0 stays the hvc0
    /// console). Empty keeps the device in plain single-port mode with
    /// the exact pre-multiport behavior.
    pub fn init(alloc: Allocator, port_names: []const []const u8) Error!*Console {
        // VIRTIO_F_VERSION_1 (bit 32) is required for modern virtio-mmio
        const virtio_version_1: u64 = 1 << 32;
        var features = Features.SIZE | Features.EMERG_WRITE |
            ring.Features.RING_COMMON | virtio_version_1;
        const multiport = port_names.len > 0;
        if (multiport) features |= Features.MULTIPORT;
        const layout = allocationLayout(port_names.len);

        const allocation = try alloc.alignedAlloc(
            u8,
            .of(Console),
            layout.size,
        );
        errdefer alloc.free(allocation);

        const console: *Console = @ptrCast(allocation.ptr);
        const ports_ptr: [*]Port = @ptrCast(@alignCast(allocation.ptr + layout.ports_offset));
        const ports = ports_ptr[0..port_names.len];
        const queues_ptr: [*]mmio.QueueConfig = @ptrCast(@alignCast(
            allocation.ptr + layout.queues_offset,
        ));
        const queues = queues_ptr[0..layout.queue_count];
        console.* = .{
            .alloc = alloc,
            .transport = undefined,
            .config = .{ .max_nr_ports = @intCast(1 + port_names.len) },
            .receive_last_avail = 0,
            .transmit_last_avail = 0,
            .output_buffer = .empty,
            .input_buffer = .{},
            .input_mutex = .init,
            .output = null,
            .guest_memory = null,
            .ports = ports,
        };
        for (console.ports, port_names) |*port, name| {
            port.* = .{ .name = name };
        }

        // Set up notification callback
        console.transport.initEmbedded(3, features, queues);
        // pendingEntries refuses rings larger than QUEUE_SIZE, so never
        // advertise more than that or every queue deadlocks the driver.
        console.transport.queue_num_max = QUEUE_SIZE;
        console.transport.setNotifyCallback(mmio.bindNotify(Console, console, handleNotify));

        // Post-condition
        assert(console.transport.device_id == 3); // console device ID

        return console;
    }

    pub fn deinit(self: *Console) void {
        self.flushTx();
        self.ctrl_pending.deinit(self.alloc);
        self.output_buffer.deinit(self.alloc);

        const alloc = self.alloc;
        const allocation_len = allocationLayout(self.ports.len).size;
        const allocation_ptr: [*]align(@alignOf(Console)) u8 = @ptrCast(self);
        alloc.free(allocation_ptr[0..allocation_len]);
    }

    /// Lock-free check for whether buffered `emerg_wr` bytes need flushing before WFI.
    pub fn hasBufferedTx(self: *const Console) bool {
        return self.emerg_pending.load(.acquire);
    }

    /// Flush any buffered `emerg_wr` bytes to the host output callback.
    pub fn flushTx(self: *Console) void {
        if (self.emerg_len == 0) return;
        const len = self.emerg_len;
        self.emerg_len = 0;
        self.emerg_pending.store(false, .release);
        if (self.output) |output| {
            output.call(self.emerg_buf[0..len]);
        }
    }

    /// Attach a guest→host data sink for multiport port `id` (1-based).
    pub fn setPortOutput(
        self: *Console,
        id: u32,
        output: Output,
    ) void {
        assert(id >= 1 and id <= self.ports.len);
        self.ports[id - 1].output = output;
    }

    /// Queue host→guest data for multiport port `id` (1-based). Same
    /// threading contract as queueInput.
    pub fn queuePortInput(self: *Console, id: u32, data: []const u8) Error!void {
        assert(id >= 1 and id <= self.ports.len);
        self.input_mutex.lockUncancelable(global.io());
        defer self.input_mutex.unlock(global.io());
        const port = &self.ports[id - 1];
        _ = port.input_buffer.append(data);
    }

    /// Whether the guest has opened multiport port `id` (1-based).
    pub fn portGuestOpen(self: *Console, id: u32) bool {
        assert(id >= 1 and id <= self.ports.len);
        return self.ports[id - 1].guest_open;
    }

    /// Set output callback (called when guest writes to console).
    pub fn setOutputCallback(self: *Console, output: Output) void {
        self.flushTx();
        self.output = output;
    }

    /// Set guest memory accessor.
    pub fn setGuestMemory(self: *Console, accessor: anytype) void {
        self.guest_memory = switch (@typeInfo(@TypeOf(accessor))) {
            .@"fn", .pointer => GuestMemory.bindGlobal(accessor),
            .@"struct" => accessor,
            else => @compileError("unsupported guest-memory accessor"),
        };
    }

    pub fn setIrqCallback(self: *Console, irq: mmio.Irq) void {
        self.transport.setIrqCallback(irq);
    }

    /// Reset transport and queue-owned state before another driver takes ownership.
    pub fn reset(self: *Console) void {
        self.flushTx();
        self.transport.reset();
        self.rx_ready.store(false, .release);
        self.receive_last_avail = 0;
        self.transmit_last_avail = 0;
        @memset(&self.mp_last_avail, 0);
        self.ctrl_pending.clearRetainingCapacity();
        for (self.ports) |*port| port.guest_open = false;
    }

    /// Set dimensions before the device is exposed to the guest.
    pub fn setInitialSize(self: *Console, columns: u16, rows: u16) void {
        assert(columns > 0);
        assert(rows > 0);
        self.config.cols = columns;
        self.config.rows = rows;
    }

    /// Notify the guest that the character-cell dimensions changed.
    /// The caller serializes this against guest MMIO and queue processing.
    pub fn resize(self: *Console, columns: u16, rows: u16) void {
        assert(columns > 0);
        assert(rows > 0);
        if (self.config.cols == columns and self.config.rows == rows) return;
        self.config.cols = columns;
        self.config.rows = rows;
        self.transport.signalConfigChange();
    }

    /// Queue input data to send to guest. Called from the host input
    /// thread; delivery happens on the vCPU thread via pollReceive.
    pub fn queueInput(self: *Console, data: []const u8) Error!void {
        self.input_mutex.lockUncancelable(global.io());
        defer self.input_mutex.unlock(global.io());
        // Bound the buffer so a wedged guest can't grow it forever.
        _ = self.input_buffer.append(data);
    }

    /// Free bytes remaining in the port-0 input buffer before queueInput drops data.
    pub fn inputAvailable(self: *Console) usize {
        self.input_mutex.lockUncancelable(global.io());
        defer self.input_mutex.unlock(global.io());
        return INPUT_BUFFER_MAX -| self.input_buffer.count;
    }

    /// True once the guest driver has initialized the port-0 receive queue.
    pub fn rxActive(self: *const Console) bool {
        return self.rx_ready.load(.acquire);
    }

    /// Monotonic count of bytes drained from the port-0 RX buffer by the guest.
    pub fn rxDrainCount(self: *const Console) u64 {
        return self.input_buffer.drained_bytes.load(.acquire);
    }

    /// Handle MMIO read.
    pub fn read(self: *Console, offset: u12) u32 {
        // Config space starts at 0x100
        if (offset >= @backingInt(mmio.Reg.config)) {
            return self.readConfig(offset - @backingInt(mmio.Reg.config));
        }
        return self.transport.read(offset);
    }

    /// Handle MMIO write.
    pub fn write(self: *Console, offset: u12, value: u32) void {
        // Config space starts at 0x100
        if (offset >= @backingInt(mmio.Reg.config)) {
            self.writeConfig(offset - @backingInt(mmio.Reg.config), value);
            return;
        }
        self.transport.write(offset, value);
        self.rx_ready.store(self.transport.queues[@backingInt(QueueIdx.receive)].ready, .release);
    }

    fn readConfig(self: *Console, offset: u12) u32 {
        const config_bytes = std.mem.asBytes(&self.config);
        if (offset + 4 <= config_bytes.len) {
            return std.mem.readInt(u32, config_bytes[offset..][0..4], .little);
        }
        return 0;
    }

    fn writeConfig(self: *Console, offset: u12, value: u32) void {
        // Emergency write (single character output, buffered to avoid 1 callback/byte).
        if (offset == @offsetOf(Config, "emerg_wr")) {
            const char: u8 = @truncate(value);
            self.emerg_buf[self.emerg_len] = char;
            self.emerg_len += 1;
            if (char == '\n' or self.emerg_len == EMERG_BUF_SIZE) {
                self.flushTx();
            } else if (!self.emerg_pending.load(.monotonic)) {
                self.emerg_pending.store(true, .release);
            }
        }
    }

    fn handleNotify(self: *Console, queue_idx: u32) void {
        switch (queue_idx) {
            0 => {
                self.processReceiveQueue();
                // Also check TX queue on any notification (some drivers don't notify TX)
                self.processTransmitQueue();
            },
            1 => self.processTransmitQueue(),
            2 => self.processControlRx(),
            3 => {
                self.processControlTx();
                // The guest may have posted control-rx buffers before the
                // handshake message; flush anything we just queued.
                self.processControlRx();
            },
            else => {
                const port_base = 4;
                if (queue_idx < port_base) return;
                const p: u32 = (queue_idx - port_base) / 2 + 1;
                if (p > self.ports.len) return;
                if ((queue_idx - port_base) % 2 == 0) {
                    self.processPortRx(p);
                } else {
                    self.processPortTx(p);
                }
            },
        }
    }

    /// Queue a host→guest control message (delivered via control-rx).
    fn queueCtrl(self: *Console, id: u32, event: ControlEvent, value: u16, payload: []const u8) void {
        var pending = PendingCtrl{
            .msg = .{ .id = id, .event = @backingInt(event), .value = value },
        };
        const n = @min(payload.len, pending.payload.len);
        @memcpy(pending.payload[0..n], payload[0..n]);
        pending.payload_len = @intCast(n);
        self.ctrl_pending.append(self.alloc, pending) catch {};
    }

    /// Guest→host control messages (queue 3): the multiport handshake.
    fn processControlTx(self: *Console) void {
        const qidx = @backingInt(QueueIdx.control_transmit);
        const qc = self.transport.queues[qidx];
        if (qc.num > QUEUE_SIZE) return;
        const memory = self.guest_memory orelse return;
        var view = ring.QueueView.init(qc, self.transport.negotiatedFeatures(), memory) orelse return;

        var descs: [ring.Chain.MAX_CHAIN]ring.Desc = undefined;
        var last_avail = self.mp_last_avail[qidx];
        var total_processed: u32 = 0;

        outer: while (true) {
            const pending = view.validPending(last_avail) orelse break;
            if (pending == 0) {
                if (!view.event_idx) break;
                view.setAvailEvent(last_avail);
                if (total_processed >= qc.num) break;
                if (view.refreshAvailIdx() == last_avail) break;
                continue;
            }
            var step: u16 = 0;
            while (step < pending and total_processed < qc.num) : ({
                step += 1;
                total_processed += 1;
            }) {
                const head = view.availHead(last_avail) orelse break :outer;
                const count = view.collectChain(head, &descs);
                if (ring.firstReadable(descs[0..count], memory)) |req| {
                    if (req.len >= @sizeOf(ControlMsg)) {
                        const msg = std.mem.bytesToValue(ControlMsg, req[0..@sizeOf(ControlMsg)]);
                        self.handleControlMsg(msg);
                    }
                }
                view.pushUsed(head, 0);
                last_avail +%= 1;
            }
            if (!view.event_idx) break;
            view.setAvailEvent(last_avail);
            if (total_processed >= qc.num) break;
            if (view.refreshAvailIdx() == last_avail) break;
        }
        self.mp_last_avail[qidx] = last_avail;
        if (view.commitUsed()) self.transport.signalUsedBuffer();
    }

    fn handleControlMsg(self: *Console, msg: ControlMsg) void {
        switch (@as(ControlEvent, @fromBackingInt(@intCast(msg.event)))) {
            .device_ready => {
                if (msg.value != 1) return;
                // Announce every port (0 = the console, 1..N = named).
                var p: u32 = 0;
                while (p <= self.ports.len) : (p += 1) {
                    self.queueCtrl(p, .device_add, 0, &.{});
                }
            },
            .port_ready => {
                if (msg.value != 1) return;
                if (msg.id == 0) {
                    // Port 0 is the console (hvc0).
                    self.queueCtrl(0, .console_port, 1, &.{});
                    self.queueCtrl(0, .port_open, 1, &.{});
                } else if (msg.id <= self.ports.len) {
                    const port = &self.ports[msg.id - 1];
                    self.queueCtrl(msg.id, .port_name, 1, port.name);
                    // Host side is considered always-open: guest agents may
                    // write immediately; data is dropped until a host
                    // handler attaches via setPortOutput.
                    self.queueCtrl(msg.id, .port_open, 1, &.{});
                }
            },
            .port_open => {
                if (msg.id >= 1 and msg.id <= self.ports.len) {
                    self.ports[msg.id - 1].guest_open = msg.value == 1;
                }
            },
            else => {},
        }
    }

    /// Host→guest control messages (queue 2): one message per buffer.
    fn processControlRx(self: *Console) void {
        if (self.ctrl_pending.items.len == 0) return;
        const qidx = @backingInt(QueueIdx.control_receive);
        const qc = self.transport.queues[qidx];
        if (qc.num > QUEUE_SIZE) return;
        const memory = self.guest_memory orelse return;
        var view = ring.QueueView.init(qc, self.transport.negotiatedFeatures(), memory) orelse return;

        var descs: [ring.Chain.MAX_CHAIN]ring.Desc = undefined;
        var last_avail = self.mp_last_avail[qidx];
        var sent: usize = 0;
        var total_processed: u32 = 0;

        outer: while (sent < self.ctrl_pending.items.len) {
            const pending = view.validPending(last_avail) orelse break;
            if (pending == 0) {
                if (!view.event_idx) break;
                view.setAvailEvent(last_avail);
                if (total_processed >= qc.num) break;
                if (view.refreshAvailIdx() == last_avail) break;
                continue;
            }
            var step: u16 = 0;
            while (step < pending and sent < self.ctrl_pending.items.len and
                total_processed < qc.num) : ({
                step += 1;
                total_processed += 1;
            }) {
                const head = view.availHead(last_avail) orelse break :outer;
                const count = view.collectChain(head, &descs);
                const resp = ring.firstWritable(descs[0..count], memory) orelse {
                    view.pushUsed(head, 0);
                    last_avail +%= 1;
                    continue;
                };
                const ctrl = self.ctrl_pending.items[sent];
                const total = @sizeOf(ControlMsg) + @as(usize, ctrl.payload_len);
                if (resp.len < total) break :outer;
                @memcpy(resp[0..@sizeOf(ControlMsg)], std.mem.asBytes(&ctrl.msg));
                @memcpy(
                    resp[@sizeOf(ControlMsg)..][0..ctrl.payload_len],
                    ctrl.payload[0..ctrl.payload_len],
                );
                view.pushUsed(head, @intCast(total));
                last_avail +%= 1;
                sent += 1;
            }
            if (sent >= self.ctrl_pending.items.len) break;
            if (!view.event_idx) break;
            view.setAvailEvent(last_avail);
            if (total_processed >= qc.num) break;
            if (view.refreshAvailIdx() == last_avail) break;
        }
        self.mp_last_avail[qidx] = last_avail;
        if (sent > 0) {
            self.ctrl_pending.replaceRangeAssumeCapacity(0, sent, &.{});
        }
        view.setAvailEvent(last_avail);
        if (view.commitUsed()) self.transport.signalUsedBuffer();
    }

    const TxCoalescer = struct {
        buf: [4096]u8 = undefined,
        len: usize = 0,
        sink: ?Output,

        fn write(self: *TxCoalescer, data: []const u8) void {
            if (data.len == 0) return;
            const sink = self.sink orelse return;
            if (data.len >= self.buf.len) {
                self.flush();
                sink.call(data);
                return;
            }
            if (self.len + data.len > self.buf.len) {
                self.flush();
            }
            @memcpy(self.buf[self.len..][0..data.len], data);
            self.len += data.len;
        }

        fn flush(self: *TxCoalescer) void {
            if (self.len == 0) return;
            const len = self.len;
            self.len = 0;
            if (self.sink) |sink| sink.call(self.buf[0..len]);
        }
    };

    /// Guest→host data on multiport port p (1-based).
    fn processPortTx(self: *Console, p: u32) void {
        const qidx = portTxQueue(p);
        if (qidx >= self.transport.queues.len) return;
        const qc = self.transport.queues[qidx];
        if (qc.num > QUEUE_SIZE) return;
        const memory = self.guest_memory orelse return;
        var view = ring.QueueView.init(qc, self.transport.negotiatedFeatures(), memory) orelse return;
        const port = &self.ports[p - 1];

        var descs: [ring.Chain.MAX_CHAIN]ring.Desc = undefined;
        var coalescer = TxCoalescer{ .sink = port.output };
        var last_avail = self.mp_last_avail[qidx];
        var total_processed: u32 = 0;

        outer: while (true) {
            const pending = view.validPending(last_avail) orelse break;
            if (pending == 0) {
                if (!view.event_idx) break;
                view.setAvailEvent(last_avail);
                if (total_processed >= qc.num) break;
                if (view.refreshAvailIdx() == last_avail) break;
                continue;
            }
            var step: u16 = 0;
            while (step < pending and total_processed < qc.num) : ({
                step += 1;
                total_processed += 1;
            }) {
                const head = view.availHead(last_avail) orelse break :outer;
                const count = view.collectChain(head, &descs);
                for (descs[0..count]) |desc| {
                    if (desc.isWrite()) continue;
                    const data = memory.get(desc.addr, desc.len) orelse continue;
                    coalescer.write(data);
                }
                view.pushUsed(head, 0);
                last_avail +%= 1;
            }
            if (!view.event_idx) break;
            view.setAvailEvent(last_avail);
            if (total_processed >= qc.num) break;
            if (view.refreshAvailIdx() == last_avail) break;
        }
        coalescer.flush();
        self.mp_last_avail[qidx] = last_avail;
        if (view.commitUsed()) self.transport.signalUsedBuffer();
    }

    /// Host→guest data on multiport port p (1-based).
    fn processPortRx(self: *Console, p: u32) void {
        const qidx = portRxQueue(p);
        if (qidx >= self.transport.queues.len) return;
        const port = &self.ports[p - 1];
        // Flow control: the guest driver discards rx data on ports it
        // hasn't opened. Hold data in the host buffer until PORT_OPEN so
        // nothing sent early is silently lost.
        if (!port.guest_open or !port.input_buffer.hasPending()) return;
        const qc = self.transport.queues[qidx];
        if (qc.num > QUEUE_SIZE) return;
        const memory = self.guest_memory orelse return;
        var view = ring.QueueView.init(qc, self.transport.negotiatedFeatures(), memory) orelse return;

        self.input_mutex.lockUncancelable(global.io());
        defer self.input_mutex.unlock(global.io());
        if (port.input_buffer.count == 0) return;

        var descs: [ring.Chain.MAX_CHAIN]ring.Desc = undefined;
        var last_avail = self.mp_last_avail[qidx];
        var consumed: usize = 0;
        var delivered: u32 = 0;
        var total_processed: u32 = 0;

        outer: while (consumed < port.input_buffer.count) {
            const pending = view.validPending(last_avail) orelse break;
            if (pending == 0) {
                if (!view.event_idx) break;
                view.setAvailEvent(last_avail);
                if (total_processed >= qc.num) break;
                if (view.refreshAvailIdx() == last_avail) break;
                continue;
            }
            var step: u16 = 0;
            while (step < pending and consumed < port.input_buffer.count and
                total_processed < qc.num) : ({
                step += 1;
                total_processed += 1;
            }) {
                const head = view.availHead(last_avail) orelse break :outer;
                const count = view.collectChain(head, &descs);
                var written: u32 = 0;
                for (descs[0..count]) |desc| {
                    if (!desc.isWrite()) continue;
                    const buf = memory.get(desc.addr, desc.len) orelse continue;
                    const n = port.input_buffer.copyAt(consumed, buf);
                    if (n == 0) break;
                    consumed += n;
                    written += @intCast(n);
                }
                view.pushUsed(head, written);
                last_avail +%= 1;
                delivered += written;
            }
            if (consumed >= port.input_buffer.count) break;
            if (!view.event_idx) break;
            view.setAvailEvent(last_avail);
            if (total_processed >= qc.num) break;
            if (view.refreshAvailIdx() == last_avail) break;
        }
        self.mp_last_avail[qidx] = last_avail;
        if (consumed > 0) port.input_buffer.consume(consumed);
        view.setAvailEvent(last_avail);
        if (delivered > 0 and view.commitUsed()) {
            self.transport.signalUsedBuffer();
        } else if (delivered == 0) {
            _ = view.commitUsed();
        }
    }

    fn processReceiveQueue(self: *Console) void {
        if (!self.input_buffer.hasPending()) return;
        const qc = self.transport.queues[@backingInt(QueueIdx.receive)];
        if (qc.num > QUEUE_SIZE) return;
        const memory = self.guest_memory orelse return;
        var view = ring.QueueView.init(qc, self.transport.negotiatedFeatures(), memory) orelse return;

        self.input_mutex.lockUncancelable(global.io());
        defer self.input_mutex.unlock(global.io());
        if (self.input_buffer.count == 0) return;

        var descs: [QUEUE_SIZE]ring.Desc = undefined;
        var last_avail_idx = self.receive_last_avail;
        var consumed: usize = 0;
        var delivered: u32 = 0;
        var total_processed: u32 = 0;

        outer: while (consumed < self.input_buffer.count) {
            const pending = view.validPending(last_avail_idx) orelse break;
            if (pending == 0) {
                if (!view.event_idx) break;
                view.setAvailEvent(last_avail_idx);
                if (total_processed >= qc.num) break;
                if (view.refreshAvailIdx() == last_avail_idx) break;
                continue;
            }
            var step: u16 = 0;
            while (step < pending and consumed < self.input_buffer.count and
                total_processed < qc.num) : ({
                step += 1;
                total_processed += 1;
            }) {
                const desc_idx = view.availHead(last_avail_idx) orelse break :outer;
                const count = view.collectChain(desc_idx, &descs);

                // Fill this (device-writable) descriptor chain with input.
                var written: u32 = 0;
                for (descs[0..count]) |desc| {
                    if (consumed >= self.input_buffer.count) break;
                    if (!desc.isWrite()) continue;
                    if (memory.get(desc.addr, desc.len)) |buf| {
                        const n = self.input_buffer.copyAt(consumed, buf);
                        consumed += n;
                        written += @intCast(n);
                    }
                }

                // Report the buffer used, even if written == 0, to keep the
                // ring consistent with the driver's expectations.
                view.pushUsed(desc_idx, written);
                delivered += written;
                last_avail_idx +%= 1;
            }
            if (consumed >= self.input_buffer.count) break;
            if (!view.event_idx) break;
            view.setAvailEvent(last_avail_idx);
            if (total_processed >= qc.num) break;
            if (view.refreshAvailIdx() == last_avail_idx) break;
        }

        self.receive_last_avail = last_avail_idx;

        if (consumed > 0) {
            self.input_buffer.consume(consumed);
        }
        view.setAvailEvent(last_avail_idx);
        if (delivered > 0 and view.commitUsed()) {
            self.transport.signalUsedBuffer();
        } else if (delivered == 0) {
            _ = view.commitUsed();
        }
    }

    /// Poll the transmit queues. Can be called from vCPU loop.
    pub fn pollTransmit(self: *Console) void {
        self.processTransmitQueue();
        if (self.ports.len > 0) {
            self.processControlTx();
            for (1..self.ports.len + 1) |p| self.processPortTx(@intCast(p));
        }
    }

    /// Poll the receive queues for pending host input/control messages.
    /// Called from the vCPU loop so all guest-memory access stays on one
    /// thread.
    pub fn pollReceive(self: *Console) void {
        self.rx_ready.store(self.transport.queues[@backingInt(QueueIdx.receive)].ready, .release);
        self.processReceiveQueue();
        if (self.ports.len > 0) {
            self.processControlRx();
            for (1..self.ports.len + 1) |p| self.processPortRx(@intCast(p));
        }
    }

    /// Debug: dump queue state for diagnostics.
    pub fn debugState(self: *Console) void {
        const get_mem = self.guest_memory orelse return;
        for ([_]QueueIdx{ .receive, .transmit }) |qi| {
            const qc = self.transport.queues[@backingInt(qi)];
            var avail_idx: u16 = 0;
            var used_idx: u16 = 0;
            if (qc.ready) {
                if (get_mem.get(qc.driver_addr, 6)) |a| {
                    avail_idx = std.mem.readInt(u16, a[2..4], .little);
                }
                if (get_mem.get(qc.device_addr, 6)) |u| {
                    used_idx = std.mem.readInt(u16, u[2..4], .little);
                }
            }
            log.debug("q{}: ready={} num={} avail_idx={} used_idx={} last_avail={} desc=0x{x}", .{
                @backingInt(qi),                                                            qc.ready,     qc.num, avail_idx, used_idx,
                if (qi == .transmit) self.transmit_last_avail else self.receive_last_avail, qc.desc_addr,
            });
        }
    }

    /// Debug: check if TX queue has pending data.
    pub fn hasPendingTx(self: *Console) bool {
        const qc = self.transport.queues[@backingInt(QueueIdx.transmit)];
        if (!qc.ready or qc.num == 0) return false;
        const get_mem = self.guest_memory orelse return false;
        const avail_ring = get_mem.get(qc.driver_addr, 6) orelse return false;
        const avail_idx = std.mem.readInt(u16, avail_ring[2..4], .little);
        return (pendingEntries(qc, self.transmit_last_avail, avail_idx) orelse 0) > 0;
    }

    fn processTransmitQueue(self: *Console) void {
        self.flushTx();
        // Get queue config from transport
        const qc = self.transport.queues[@backingInt(QueueIdx.transmit)];
        if (qc.num > QUEUE_SIZE) return;
        const memory = self.guest_memory orelse return;
        var view = ring.QueueView.init(qc, self.transport.negotiatedFeatures(), memory) orelse return;

        var descs: [QUEUE_SIZE]ring.Desc = undefined;
        var coalescer = TxCoalescer{ .sink = self.output };
        var last_avail_idx = self.transmit_last_avail;
        var total_processed: u32 = 0;

        outer: while (true) {
            const pending = view.validPending(last_avail_idx) orelse break;
            if (pending == 0) {
                if (!view.event_idx) break;
                view.setAvailEvent(last_avail_idx);
                if (total_processed >= qc.num) break;
                if (view.refreshAvailIdx() == last_avail_idx) break;
                continue;
            }
            var step: u16 = 0;
            while (step < pending and total_processed < qc.num) : ({
                step += 1;
                total_processed += 1;
            }) {
                const desc_idx = view.availHead(last_avail_idx) orelse break :outer;
                const count = view.collectChain(desc_idx, &descs);
                for (descs[0..count]) |desc| {
                    if (desc.isWrite()) continue;
                    const data = memory.get(desc.addr, desc.len) orelse continue;
                    coalescer.write(data);
                }
                view.pushUsed(desc_idx, 0);
                last_avail_idx +%= 1;
            }
            if (!view.event_idx) break;
            view.setAvailEvent(last_avail_idx);
            if (total_processed >= qc.num) break;
            if (view.refreshAvailIdx() == last_avail_idx) break;
        }

        coalescer.flush();
        self.transmit_last_avail = last_avail_idx;
        if (view.commitUsed()) {
            self.transport.signalUsedBuffer();
        }
    }

    /// Get MMIO base address requirement.
    pub fn mmioSize() usize {
        return mmio.REGION_SIZE;
    }
};

/// Device ID for console.
const DeviceId = enum(u32) {
    console = 3,
};

// Ensure mmio module has the DeviceId
const mmioDeviceId = struct {
    pub const console: u32 = 3;
};

test "Console init" {
    const console = try Console.init(std.testing.allocator, &.{});
    defer console.deinit();

    // Check magic value
    const magic = console.read(@backingInt(mmio.Reg.magic));
    try std.testing.expectEqual(mmio.MAGIC, magic);

    // Check device ID
    const device_id = console.read(@backingInt(mmio.Reg.device_id));
    try std.testing.expectEqual(@as(u32, 3), device_id);

    // No ports: plain 2-queue console without MULTIPORT.
    try std.testing.expectEqual(@as(usize, 2), console.transport.queues.len);
    try std.testing.expect(console.transport.device_features & Features.MULTIPORT == 0);
}

test "Console config read" {
    const console = try Console.init(std.testing.allocator, &.{});
    defer console.deinit();

    // Read cols (offset 0x100)
    const cols = console.read(@backingInt(mmio.Reg.config));
    // cols=80, rows=25 → 0x00190050 in little-endian as u32
    try std.testing.expectEqual(@as(u32, 80 | (25 << 16)), cols);
}

test "Console resize updates dimensions and signals config change" {
    const console = try Console.init(std.testing.allocator, &.{});
    defer console.deinit();

    console.setInitialSize(100, 30);
    const config = console.read(@backingInt(mmio.Reg.config));
    try std.testing.expectEqual(@as(u32, 100 | (30 << 16)), config);
    try std.testing.expectEqual(@as(u32, 0), console.transport.config_generation);

    console.resize(132, 43);
    try std.testing.expect(console.transport.interrupt_status.config_change);
    try std.testing.expectEqual(@as(u32, 1), console.transport.config_generation);
    try std.testing.expectEqual(@as(u16, 132), console.config.cols);
    try std.testing.expectEqual(@as(u16, 43), console.config.rows);

    console.resize(132, 43);
    try std.testing.expectEqual(@as(u32, 1), console.transport.config_generation);
}

test "Console queue input" {
    const console = try Console.init(std.testing.allocator, &.{});
    defer console.deinit();

    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    console.alloc = counted.allocator();
    try console.queueInput("Hello, guest!");
    console.alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 0), counted.allocations);
    try std.testing.expectEqual(@as(usize, 0), counted.allocated_bytes);
    try std.testing.expectEqual(@as(usize, 13), console.input_buffer.count);
}

test "Console input ring preserves wrapped byte order" {
    var input: InputBuffer = .{};
    input.head = input.storage.len - 2;
    try std.testing.expect(input.append("abcd"));

    try std.testing.expectEqualStrings("ab", input.firstSlice());
    try std.testing.expectEqualStrings("cd", input.secondSlice());
    var copied: [4]u8 = undefined;
    try std.testing.expectEqual(copied.len, input.copyAt(0, &copied));
    try std.testing.expectEqualStrings("abcd", &copied);

    input.consume(3);
    try std.testing.expectEqual(@as(usize, 1), input.count);
    try std.testing.expectEqualStrings("d", input.firstSlice());
}

// -----------------------------------------------------------------------------
// Multiport tests: synthetic guest memory + rings
// -----------------------------------------------------------------------------

const TestMem = struct {
    var mem: [64 * 1024]u8 = undefined;
    fn get(addr: u64, len: usize) ?[]u8 {
        if (addr + len > mem.len) return null;
        return mem[@intCast(addr)..][0..len];
    }
};

/// Lay out one queue at `base`: descriptors at +0, avail at +0x400,
/// used at +0x800.
fn setupTestQueue(console: *Console, qidx: u32, base: u64) void {
    console.transport.queues[qidx] = .{
        .num = 8,
        .ready = true,
        .desc_addr = base,
        .driver_addr = base + 0x400,
        .device_addr = base + 0x800,
    };
}

fn writeTestDesc(base: u64, idx: u16, addr: u64, len: u32, flags: u16) void {
    const d = TestMem.get(base + @as(u64, idx) * 16, 16).?;
    std.mem.writeInt(u64, d[0..8], addr, .little);
    std.mem.writeInt(u32, d[8..12], len, .little);
    std.mem.writeInt(u16, d[12..14], flags, .little);
    std.mem.writeInt(u16, d[14..16], 0, .little);
}

fn pushTestAvail(base: u64, desc_idx: u16) void {
    const avail = TestMem.get(base + 0x400, 64).?;
    const idx = std.mem.readInt(u16, avail[2..4], .little);
    std.mem.writeInt(u16, avail[4 + @as(usize, idx % 8) * 2 ..][0..2], desc_idx, .little);
    std.mem.writeInt(u16, avail[2..4], idx +% 1, .little);
}

fn testUsedIdx(base: u64) u16 {
    const used = TestMem.get(base + 0x800, 6).?;
    return std.mem.readInt(u16, used[2..4], .little);
}

test "Console advertises a queue maximum its ring processing accepts" {
    const console = try Console.init(std.testing.allocator, &.{"org.qemu.guest_agent.0"});
    defer console.deinit();

    var qidx: u32 = 0;
    while (qidx < console.transport.queues.len) : (qidx += 1) {
        console.transport.write(@backingInt(mmio.Reg.queue_sel), qidx);
        const max = console.transport.read(@backingInt(mmio.Reg.queue_num_max));
        try std.testing.expectEqual(@as(u32, Console.QUEUE_SIZE), max);
    }
}

test "Console rejects guest avail jumps larger than the queue" {
    const console = try Console.init(std.testing.allocator, &.{});
    defer console.deinit();
    @memset(&TestMem.mem, 0);
    console.setGuestMemory(TestMem.get);

    const tx_base: u64 = 0x1000;
    setupTestQueue(console, @backingInt(QueueIdx.transmit), tx_base);
    const avail = TestMem.get(tx_base + 0x400, 6).?;
    std.mem.writeInt(u16, avail[2..4], 9, .little);

    try std.testing.expect(!console.hasPendingTx());
    try std.testing.expectEqual(@as(u16, 0), console.transmit_last_avail);
}

test "Console reset clears multiport queue ownership" {
    const console = try Console.init(std.testing.allocator, &.{"org.qemu.guest_agent.0"});
    defer console.deinit();

    console.receive_last_avail = 7;
    console.transmit_last_avail = 9;
    @memset(&console.mp_last_avail, 11);
    console.queueCtrl(1, .port_open, 1, &.{});
    console.ports[0].guest_open = true;
    console.transport.queues[3].ready = true;
    console.transport.interrupt_status.used_buffer = true;

    console.reset();

    try std.testing.expectEqual(@as(u16, 0), console.receive_last_avail);
    try std.testing.expectEqual(@as(u16, 0), console.transmit_last_avail);
    for (console.mp_last_avail) |cursor| try std.testing.expectEqual(@as(u16, 0), cursor);
    try std.testing.expectEqual(@as(usize, 0), console.ctrl_pending.items.len);
    try std.testing.expect(!console.ports[0].guest_open);
    try std.testing.expect(!console.transport.queues[3].ready);
    try std.testing.expect(!console.transport.interrupt_status.used_buffer);
}

var test_port_out: std.ArrayListUnmanaged(u8) = .empty;
fn testPortSink(data: []const u8, _: ?*anyopaque) void {
    test_port_out.appendSlice(std.testing.allocator, data) catch {};
}

test "Console multiport: handshake announces and names ports" {
    const console = try Console.init(std.testing.allocator, &.{"org.qemu.guest_agent.0"});
    defer console.deinit();
    @memset(&TestMem.mem, 0);
    console.setGuestMemory(TestMem.get);

    // Multiport advertised, 6 queues (rx/tx, ctrl rx/tx, port1 rx/tx).
    try std.testing.expect(console.transport.device_features & Features.MULTIPORT != 0);
    try std.testing.expectEqual(@as(usize, 6), console.transport.queues.len);
    try std.testing.expectEqual(@as(u32, 2), console.config.max_nr_ports);

    const CTRL_RX: u64 = 0x1000;
    const CTRL_TX: u64 = 0x3000;
    setupTestQueue(console, 2, CTRL_RX);
    setupTestQueue(console, 3, CTRL_TX);

    // Guest posts 8 writable 64-byte control-rx buffers at 0x8000.
    for (0..8) |i| {
        writeTestDesc(CTRL_RX, @intCast(i), 0x8000 + @as(u64, i) * 64, 64, ring.Desc.F_WRITE);
        pushTestAvail(CTRL_RX, @intCast(i));
    }

    // Guest sends DEVICE_READY(value=1) on control-tx.
    const ready = ControlMsg{ .id = 0, .event = @backingInt(ControlEvent.device_ready), .value = 1 };
    @memcpy(TestMem.get(0x7000, 8).?, std.mem.asBytes(&ready));
    writeTestDesc(CTRL_TX, 0, 0x7000, 8, 0);
    pushTestAvail(CTRL_TX, 0);
    console.pollTransmit();
    console.pollReceive();

    // DEVICE_ADD for ports 0 and 1 must have landed in control-rx.
    try std.testing.expectEqual(@as(u16, 2), testUsedIdx(CTRL_RX));
    const add0 = std.mem.bytesToValue(ControlMsg, TestMem.get(0x8000, 8).?[0..8]);
    const add1 = std.mem.bytesToValue(ControlMsg, TestMem.get(0x8040, 8).?[0..8]);
    try std.testing.expectEqual(@backingInt(ControlEvent.device_add), add0.event);
    try std.testing.expectEqual(@as(u32, 0), add0.id);
    try std.testing.expectEqual(@as(u32, 1), add1.id);

    // Guest reports PORT_READY for port 1: expect PORT_NAME (with the
    // name as payload) then PORT_OPEN.
    const port_ready = ControlMsg{ .id = 1, .event = @backingInt(ControlEvent.port_ready), .value = 1 };
    @memcpy(TestMem.get(0x7100, 8).?, std.mem.asBytes(&port_ready));
    writeTestDesc(CTRL_TX, 1, 0x7100, 8, 0);
    pushTestAvail(CTRL_TX, 1);
    console.pollTransmit();
    console.pollReceive();

    try std.testing.expectEqual(@as(u16, 4), testUsedIdx(CTRL_RX));
    const name_msg = std.mem.bytesToValue(ControlMsg, TestMem.get(0x8080, 8).?[0..8]);
    try std.testing.expectEqual(@backingInt(ControlEvent.port_name), name_msg.event);
    const name = TestMem.get(0x8080 + 8, 22).?;
    try std.testing.expectEqualStrings("org.qemu.guest_agent.0", name);
    const open_msg = std.mem.bytesToValue(ControlMsg, TestMem.get(0x80C0, 8).?[0..8]);
    try std.testing.expectEqual(@backingInt(ControlEvent.port_open), open_msg.event);
    try std.testing.expectEqual(@as(u16, 1), open_msg.value);

    // Guest opens the port; both data directions flow.
    const opened = ControlMsg{ .id = 1, .event = @backingInt(ControlEvent.port_open), .value = 1 };
    @memcpy(TestMem.get(0x7200, 8).?, std.mem.asBytes(&opened));
    writeTestDesc(CTRL_TX, 2, 0x7200, 8, 0);
    pushTestAvail(CTRL_TX, 2);
    console.pollTransmit();
    try std.testing.expect(console.portGuestOpen(1));

    // Host→guest: queuePortInput lands in the port-1 rx queue (idx 4).
    const P1_RX: u64 = 0x9000;
    setupTestQueue(console, 4, P1_RX);
    writeTestDesc(P1_RX, 0, 0xA000, 64, ring.Desc.F_WRITE);
    pushTestAvail(P1_RX, 0);
    try console.queuePortInput(1, "ping");
    console.pollReceive();
    try std.testing.expectEqualStrings("ping", TestMem.get(0xA000, 4).?);

    // Guest→host: port-1 tx (idx 5) reaches the port sink.
    defer test_port_out.deinit(std.testing.allocator);
    console.setPortOutput(
        1,
        Output.initRaw(testPortSink, null),
    );
    const P1_TX: u64 = 0xB000;
    setupTestQueue(console, 5, P1_TX);
    @memcpy(TestMem.get(0xC000, 4).?, "pong");
    writeTestDesc(P1_TX, 0, 0xC000, 4, 0);
    pushTestAvail(P1_TX, 0);
    console.pollTransmit();
    try std.testing.expectEqualStrings("pong", test_port_out.items);
}

test "Console buffers emerg_wr and coalesces TX descriptors into one callback" {
    const Capture = struct {
        callbacks: usize = 0,
        len: usize = 0,
        buf: [512]u8 = undefined,

        fn onOut(bytes: []const u8, userdata: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.callbacks += 1;
            @memcpy(self.buf[self.len..][0..bytes.len], bytes);
            self.len += bytes.len;
        }
    };

    const console = try Console.init(std.testing.allocator, &.{});
    defer console.deinit();
    var cap = Capture{};
    console.setOutputCallback(Output.initRaw(Capture.onOut, &cap));

    // EMERG_WRITE buffers until '\n' or flushTx().
    const emerg_off = @backingInt(mmio.Reg.config) + @offsetOf(Config, "emerg_wr");
    for ("boot\n") |ch| console.write(emerg_off, ch);
    try std.testing.expectEqual(@as(usize, 1), cap.callbacks);
    try std.testing.expectEqualStrings("boot\n", cap.buf[0..cap.len]);
    for ("prompt>") |ch| console.write(emerg_off, ch);
    try std.testing.expectEqual(@as(usize, 1), cap.callbacks);
    console.flushTx();
    try std.testing.expectEqual(@as(usize, 2), cap.callbacks);
    try std.testing.expectEqualStrings("boot\nprompt>", cap.buf[0..cap.len]);

    // Four separate TX descriptors in one kick coalesce into 1 callback.
    cap.callbacks = 0;
    cap.len = 0;
    @memset(&TestMem.mem, 0);
    console.setGuestMemory(TestMem.get);
    setupTestQueue(console, @backingInt(QueueIdx.transmit), 0x1000);
    const chunks = [_][]const u8{ "one ", "two ", "three ", "four" };
    for (chunks, 0..) |chunk, i| {
        const addr: u64 = 0x4000 + @as(u64, i) * 64;
        @memcpy(TestMem.get(addr, chunk.len).?, chunk);
        writeTestDesc(0x1000, @intCast(i), addr, @intCast(chunk.len), 0);
        pushTestAvail(0x1000, @intCast(i));
    }
    console.pollTransmit();
    try std.testing.expectEqual(@as(usize, 1), cap.callbacks);
    try std.testing.expectEqualStrings("one two three four", cap.buf[0..cap.len]);
}

test "Console flushes buffered emerg_wr before draining virtio TX queue" {
    const Capture = struct {
        len: usize = 0,
        buf: [128]u8 = undefined,

        fn onOut(bytes: []const u8, userdata: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            @memcpy(self.buf[self.len..][0..bytes.len], bytes);
            self.len += bytes.len;
        }
    };

    const console = try Console.init(std.testing.allocator, &.{});
    defer console.deinit();
    var cap = Capture{};
    console.setOutputCallback(Output.initRaw(Capture.onOut, &cap));
    @memset(&TestMem.mem, 0);
    console.setGuestMemory(TestMem.get);
    setupTestQueue(console, @backingInt(QueueIdx.transmit), 0x1000);

    // Partial prompt written via emerg_wr without '\n'.
    const emerg_off = @backingInt(mmio.Reg.config) + @offsetOf(Config, "emerg_wr");
    for ("early> ") |ch| console.write(emerg_off, ch);
    try std.testing.expectEqual(@as(usize, 0), cap.len);

    // Virtio TX queue drain must flush emerg_wr first so order is preserved.
    @memcpy(TestMem.get(0x4000, 6).?, "ready\n");
    writeTestDesc(0x1000, 0, 0x4000, 6, 0);
    pushTestAvail(0x1000, 0);
    console.pollTransmit();

    try std.testing.expectEqualStrings("early> ready\n", cap.buf[0..cap.len]);
}

test "Console EVENT_IDX RX queues re-check avail.idx after setAvailEvent on concurrent post" {
    const RaceMem = struct {
        mem: [64 * 1024]u8 = @splat(0),
        trigger_addr: u64 = 0,
        ring_base: u64 = 0,
        next_buf_addr: u64 = 0,
        next_buf_len: u32 = 0,
        posted_concurrent: bool = false,
        guest_kicked: bool = false,

        fn get(self: *@This(), addr: u64, len: usize) ?[]u8 {
            if (addr + len > self.mem.len) return null;
            if (addr == self.trigger_addr and !self.posted_concurrent) {
                self.posted_concurrent = true;
                const desc_off: usize = @intCast(self.ring_base + 16);
                std.mem.writeInt(u64, self.mem[desc_off..][0..8], self.next_buf_addr, .little);
                std.mem.writeInt(u32, self.mem[desc_off + 8 ..][0..4], self.next_buf_len, .little);
                std.mem.writeInt(u16, self.mem[desc_off + 12 ..][0..2], ring.Desc.F_WRITE, .little);
                const avail_off: usize = @intCast(self.ring_base + 0x400);
                std.mem.writeInt(u16, self.mem[avail_off + 6 ..][0..2], 1, .little); // ring[1] = 1
                std.mem.writeInt(u16, self.mem[avail_off + 2 ..][0..2], 2, .little); // idx: 1 -> 2
                // avail_event at used_ring + 4 + num(8) * 8 = ring_base + 0x844.
                const ae_off: usize = @intCast(self.ring_base + 0x844);
                const avail_event = std.mem.readInt(u16, self.mem[ae_off..][0..2], .little);
                self.guest_kicked = ring.needEvent(avail_event, 2, 1);
            }
            return self.mem[@intCast(addr)..][0..len];
        }

        fn initFirstDesc(self: *@This(), base: u64, buf_addr: u64, buf_len: u32) void {
            const desc_off: usize = @intCast(base);
            std.mem.writeInt(u64, self.mem[desc_off..][0..8], buf_addr, .little);
            std.mem.writeInt(u32, self.mem[desc_off + 8 ..][0..4], buf_len, .little);
            std.mem.writeInt(u16, self.mem[desc_off + 12 ..][0..2], ring.Desc.F_WRITE, .little);
            const avail_off: usize = @intCast(base + 0x400);
            std.mem.writeInt(u16, self.mem[avail_off + 4 ..][0..2], 0, .little);
            std.mem.writeInt(u16, self.mem[avail_off + 2 ..][0..2], 1, .little);
        }

        fn usedIdx(self: *const @This(), base: u64) u16 {
            return std.mem.readInt(u16, self.mem[@intCast(base + 0x802)..][0..2], .little);
        }
    };

    const console = try Console.init(std.testing.allocator, &.{"port.0"});
    defer console.deinit();

    // Negotiate EVENT_IDX.
    console.write(@backingInt(mmio.Reg.driver_features_sel), 0);
    console.write(@backingInt(mmio.Reg.driver_features), @truncate(ring.Features.EVENT_IDX));

    var race = RaceMem{};
    console.setGuestMemory(GuestMemory.bind(RaceMem, &race, RaceMem.get));

    // 1. Primary receiveq (queue 0): 8 bytes queued across two 4-byte buffers.
    const RX0: u64 = 0x1000;
    setupTestQueue(console, @backingInt(QueueIdx.receive), RX0);
    race.initFirstDesc(RX0, 0x4000, 4);
    race.trigger_addr = 0x4000;
    race.ring_base = RX0;
    race.next_buf_addr = 0x4010;
    race.next_buf_len = 4;
    try console.queueInput("abcdefgh");
    console.pollReceive();
    try std.testing.expect(race.posted_concurrent);
    try std.testing.expect(!race.guest_kicked);
    try std.testing.expectEqual(@as(usize, 0), console.input_buffer.count);
    try std.testing.expectEqual(@as(u16, 2), race.usedIdx(RX0));
    try std.testing.expectEqualStrings("abcd", race.mem[0x4000..0x4004]);
    try std.testing.expectEqualStrings("efgh", race.mem[0x4010..0x4014]);

    // 2. Control RX (queue 2): 2 control messages across two 64-byte buffers.
    const CTRL_RX: u64 = 0x2000;
    setupTestQueue(console, @backingInt(QueueIdx.control_receive), CTRL_RX);
    race.posted_concurrent = false;
    race.guest_kicked = false;
    race.initFirstDesc(CTRL_RX, 0x5000, 64);
    race.trigger_addr = 0x5000;
    race.ring_base = CTRL_RX;
    race.next_buf_addr = 0x5040;
    race.next_buf_len = 64;
    console.queueCtrl(0, .device_add, 0, &.{});
    console.queueCtrl(1, .device_add, 0, &.{});
    console.pollReceive();
    try std.testing.expect(race.posted_concurrent);
    try std.testing.expect(!race.guest_kicked);
    try std.testing.expectEqual(@as(usize, 0), console.ctrl_pending.items.len);
    try std.testing.expectEqual(@as(u16, 2), race.usedIdx(CTRL_RX));

    // 3. Multiport RX (queue 4): 8 bytes queued across two 4-byte buffers.
    const PORT_RX: u64 = 0x3000;
    setupTestQueue(console, 4, PORT_RX);
    console.ports[0].guest_open = true;
    race.posted_concurrent = false;
    race.guest_kicked = false;
    race.initFirstDesc(PORT_RX, 0x6000, 4);
    race.trigger_addr = 0x6000;
    race.ring_base = PORT_RX;
    race.next_buf_addr = 0x6010;
    race.next_buf_len = 4;
    try console.queuePortInput(1, "12345678");
    console.pollReceive();
    try std.testing.expect(race.posted_concurrent);
    try std.testing.expect(!race.guest_kicked);
    try std.testing.expectEqual(@as(usize, 0), console.ports[0].input_buffer.count);
    try std.testing.expectEqual(@as(u16, 2), race.usedIdx(PORT_RX));
    try std.testing.expectEqualStrings("1234", race.mem[0x6000..0x6004]);
    try std.testing.expectEqualStrings("5678", race.mem[0x6010..0x6014]);
}

test "Console TX rejects cyclic 34 MiB chain without overflow, skips writable descs, and reports used len 0" {
    const Sink = struct {
        buf: [64]u8 = undefined,
        len: usize = 0,
        fn write(data: []const u8, userdata: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            const take = @min(data.len, self.buf.len - self.len);
            @memcpy(self.buf[self.len..][0..take], data[0..take]);
            self.len += take;
        }
    };
    const LargeMem = struct {
        ring_mem: [16 * 1024]u8 = @splat(0),
        payload_buf: [64]u8 = @splat(0),
        huge_slice: []u8 = &.{},

        fn get(self: *@This(), addr: u64, len: usize) ?[]u8 {
            if (addr < self.ring_mem.len and addr + len <= self.ring_mem.len) {
                return self.ring_mem[@intCast(addr)..][0..len];
            }
            if (addr >= 0x10000 and addr < 0x10000 + self.payload_buf.len and
                addr + len <= 0x10000 + self.payload_buf.len)
            {
                return self.payload_buf[@intCast(addr - 0x10000)..][0..len];
            }
            if (addr == 0x100000 and len <= self.huge_slice.len) {
                return self.huge_slice[0..len];
            }
            return null;
        }
    };

    const console = try Console.init(std.testing.allocator, &.{});
    defer console.deinit();

    var sink = Sink{};
    console.setOutputCallback(Output.initRaw(Sink.write, &sink));

    // Anonymous 34 MiB mapping stays demand-paged (zero faulted bytes on rejected cyclic chain).
    const huge_len: usize = 34 * 1024 * 1024;
    const huge = try std.posix.mmap(
        null,
        huge_len,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    defer std.posix.munmap(huge);

    var mem = LargeMem{ .huge_slice = huge };
    console.setGuestMemory(GuestMemory.bind(LargeMem, &mem, LargeMem.get));

    const desc_addr: u64 = 0x0000;
    const avail_addr: u64 = 0x1000;
    const used_addr: u64 = 0x2000;
    console.transport.queues[@backingInt(QueueIdx.transmit)] = .{
        .num = Console.QUEUE_SIZE,
        .ready = true,
        .desc_addr = desc_addr,
        .driver_addr = avail_addr,
        .device_addr = used_addr,
    };

    // Cyclic 34 MiB self-loop descriptor: 128 * 34 MiB would overflow u32 if accepted.
    std.mem.writeInt(u64, mem.ring_mem[0..8], 0x100000, .little);
    std.mem.writeInt(u32, mem.ring_mem[8..12], huge_len, .little);
    std.mem.writeInt(u16, mem.ring_mem[12..14], ring.Desc.F_NEXT, .little);
    std.mem.writeInt(u16, mem.ring_mem[14..16], 0, .little);
    std.mem.writeInt(u16, mem.ring_mem[@intCast(avail_addr + 4)..][0..2], 0, .little);
    std.mem.writeInt(u16, mem.ring_mem[@intCast(avail_addr + 2)..][0..2], 1, .little);

    console.pollTransmit();
    try std.testing.expectEqual(@as(usize, 0), sink.len);
    try std.testing.expectEqual(@as(u16, 1), console.transmit_last_avail);
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, mem.ring_mem[@intCast(used_addr + 2)..][0..2], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, mem.ring_mem[@intCast(used_addr + 8)..][0..4], .little));

    // Normal chain: readable "ok" chained with writable "NO" skips writable and reports used.len = 0.
    @memcpy(mem.payload_buf[0..2], "ok");
    @memcpy(mem.payload_buf[2..4], "NO");
    std.mem.writeInt(u64, mem.ring_mem[16..24], 0x10000, .little);
    std.mem.writeInt(u32, mem.ring_mem[24..28], 2, .little);
    std.mem.writeInt(u16, mem.ring_mem[28..30], ring.Desc.F_NEXT, .little);
    std.mem.writeInt(u16, mem.ring_mem[30..32], 2, .little);
    std.mem.writeInt(u64, mem.ring_mem[32..40], 0x10002, .little);
    std.mem.writeInt(u32, mem.ring_mem[40..44], 2, .little);
    std.mem.writeInt(u16, mem.ring_mem[44..46], ring.Desc.F_WRITE, .little);
    std.mem.writeInt(u16, mem.ring_mem[@intCast(avail_addr + 6)..][0..2], 1, .little);
    std.mem.writeInt(u16, mem.ring_mem[@intCast(avail_addr + 2)..][0..2], 2, .little);

    console.pollTransmit();
    try std.testing.expectEqualStrings("ok", sink.buf[0..sink.len]);
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, mem.ring_mem[@intCast(used_addr + 2)..][0..2], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, mem.ring_mem[@intCast(used_addr + 16)..][0..4], .little));
}
