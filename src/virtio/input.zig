//! Virtio input device using the evdev wire format (virtio 1.2 section 5.8).
//!
//! Queues:
//!   0: eventq (host → guest, input events)
//!   1: statusq (guest → host, LED status feedback)

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const global = @import("../global.zig");
const GuestMemory = @import("../guest_memory.zig").GuestMemory;
const mmio = @import("mmio.zig");
const ring = @import("ring.zig");

/// Input device subtype.
pub const Subtype = enum(u8) {
    keyboard = 1,
    mouse = 2,
    tablet = 3,
};

/// Input config select values.
pub const ConfigSelect = enum(u8) {
    unset = 0x00,
    id_name = 0x01,
    id_serial = 0x02,
    id_devids = 0x03,
    prop_bits = 0x10,
    ev_bits = 0x11,
    abs_info = 0x12,
};

/// Evdev event types.
pub const EventType = enum(u16) {
    syn = 0x00,
    key = 0x01,
    rel = 0x02,
    abs = 0x03,
    msc = 0x04,
    led = 0x11,
    rep = 0x14,
    _,
};

/// Evdev relative axis codes.
pub const RelCode = enum(u16) {
    x = 0x00,
    y = 0x01,
    hwheel = 0x06,
    wheel = 0x08,
    wheel_hi_res = 0x0B,
    hwheel_hi_res = 0x0C,
    _,
};

/// Standard Linux evdev high-resolution scroll units per legacy wheel detent.
pub const HI_RES_UNITS_PER_DETENT: i32 = 120;

/// Evdev absolute axis codes.
pub const AbsCode = enum(u16) {
    x = 0x00,
    y = 0x01,
    pressure = 0x18,
    _,
};

/// Evdev key codes (subset).
pub const KeyCode = enum(u16) {
    reserved = 0,
    esc = 1,
    @"1" = 2,
    @"2" = 3,
    @"3" = 4,
    @"4" = 5,
    @"5" = 6,
    @"6" = 7,
    @"7" = 8,
    @"8" = 9,
    @"9" = 10,
    @"0" = 11,
    minus = 12,
    equal = 13,
    backspace = 14,
    tab = 15,
    q = 16,
    w = 17,
    e = 18,
    r = 19,
    t = 20,
    y = 21,
    u = 22,
    i = 23,
    o = 24,
    p = 25,
    leftbrace = 26,
    rightbrace = 27,
    enter = 28,
    leftctrl = 29,
    a = 30,
    s = 31,
    d = 32,
    f = 33,
    g = 34,
    h = 35,
    j = 36,
    k = 37,
    l = 38,
    semicolon = 39,
    apostrophe = 40,
    grave = 41,
    leftshift = 42,
    backslash = 43,
    z = 44,
    x = 45,
    c = 46,
    v = 47,
    b = 48,
    n = 49,
    m = 50,
    comma = 51,
    dot = 52,
    slash = 53,
    rightshift = 54,
    leftalt = 56,
    space = 57,
    capslock = 58,
    f1 = 59,
    f2 = 60,
    f3 = 61,
    f4 = 62,
    f5 = 63,
    f6 = 64,
    f7 = 65,
    f8 = 66,
    f9 = 67,
    f10 = 68,
    f11 = 87,
    f12 = 88,
    rightctrl = 97,
    rightalt = 100,
    home = 102,
    up = 103,
    pageup = 104,
    left = 105,
    right = 106,
    end = 107,
    down = 108,
    pagedown = 109,
    insert = 110,
    delete = 111,
    leftmeta = 125,
    rightmeta = 126,

    // Mouse buttons
    btn_left = 0x110,
    btn_right = 0x111,
    btn_middle = 0x112,
    btn_side = 0x113,
    btn_extra = 0x114,
    _,
};

pub const KeyAction = enum(i32) {
    release = 0,
    press = 1,
    repeat = 2,
};

/// Input event (evdev format, 8 bytes for virtio).
pub const InputEvent = extern struct {
    type: u16,
    code: u16,
    value: i32,
};

/// Device IDs (for config).
pub const DeviceIds = extern struct {
    bustype: u16,
    vendor: u16,
    product: u16,
    version: u16,
};

/// Absolute axis info.
pub const AbsInfo = extern struct {
    min: i32,
    max: i32,
    fuzz: i32,
    flat: i32,
    res: i32,
};

/// Input config space.
pub const Config = extern struct {
    select: u8 = 0,
    subsel: u8 = 0,
    size: u8 = 0,
    _reserved: [5]u8 = @splat(0),
    data: [128]u8 = @splat(0),
};

/// Input device.
pub const Input = struct {
    alloc: Allocator,
    transport: mmio.Transport,
    transport_queues: [2]mmio.QueueConfig,
    config: Config,
    subtype: Subtype,

    /// Pending events to deliver. Guarded by events_mutex: the host
    /// UI thread appends, the vCPU thread drains via pollEvents.
    pending_events: [PENDING_EVENTS_MAX]InputEvent,
    pending_head: usize,
    pending_count: usize,
    pending_flag: std.atomic.Value(bool),
    events_mutex: std.Io.Mutex,

    /// Shadow avail-ring cursors.
    event_last_avail: u16,
    status_last_avail: u16,

    /// Device name.
    name: []const u8,

    /// Guest memory accessor.
    guest_memory: ?GuestMemory,

    /// Interrupt callback.
    interrupt_callback: ?*const fn (userdata: ?*anyopaque) void,
    interrupt_userdata: ?*anyopaque,

    // Tablet absolute position state
    abs_x: i32 = 0,
    abs_y: i32 = 0,
    abs_max_x: i32 = 32767,
    abs_max_y: i32 = 32767,

    // Sub-detent accumulators for legacy REL_WHEEL / REL_HWHEEL emission
    // alongside REL_WHEEL_HI_RES / REL_HWHEEL_HI_RES (120 units per detent).
    wheel_accum_x: i32 = 0,
    wheel_accum_y: i32 = 0,

    pub const Error = Allocator.Error;
    pub const QUEUE_SIZE: u16 = 64;

    pub fn init(alloc: Allocator, subtype: Subtype) Error!*Input {
        // VIRTIO_F_VERSION_1 (bit 32) is required for modern virtio-mmio
        const virtio_version_1: u64 = 1 << 32;
        const features = virtio_version_1 | ring.Features.RING_COMMON;
        const input = try alloc.create(Input);
        errdefer alloc.destroy(input);
        input.* = .{
            .alloc = alloc,
            .transport = undefined,
            .transport_queues = undefined,
            .config = .{},
            .subtype = subtype,
            .pending_events = undefined,
            .pending_head = 0,
            .pending_count = 0,
            .pending_flag = .init(false),
            .events_mutex = .init,
            .event_last_avail = 0,
            .status_last_avail = 0,
            .name = switch (subtype) {
                .keyboard => "bobrvm-keyboard",
                .mouse => "bobrvm-mouse",
                .tablet => "bobrvm-tablet",
            },
            .guest_memory = null,
            .interrupt_callback = null,
            .interrupt_userdata = null,
        };

        input.transport.initEmbedded(18, features, &input.transport_queues);
        input.transport.setNotifyCallback(mmio.bindNotify(Input, input, handleNotify));

        assert(input.transport.device_id == 18);

        return input;
    }

    pub fn deinit(self: *Input) void {
        self.alloc.destroy(self);
    }

    /// Reset device state, ring cursors, pending host events, and scroll accumulators.
    pub fn reset(self: *Input) void {
        self.events_mutex.lockUncancelable(global.io());
        self.pending_head = 0;
        self.pending_count = 0;
        self.pending_flag.store(false, .release);
        self.wheel_accum_x = 0;
        self.wheel_accum_y = 0;
        self.events_mutex.unlock(global.io());

        self.event_last_avail = 0;
        self.status_last_avail = 0;
        self.abs_x = 0;
        self.abs_y = 0;
        self.config = .{};
        self.transport.reset();
    }

    /// Set guest memory accessor.
    pub fn setGuestMemory(self: *Input, accessor: anytype) void {
        self.guest_memory = switch (@typeInfo(@TypeOf(accessor))) {
            .@"fn", .pointer => GuestMemory.bindGlobal(accessor),
            .@"struct" => accessor,
            else => @compileError("unsupported guest-memory accessor"),
        };
    }

    pub fn setIrqCallback(self: *Input, irq: mmio.Irq) void {
        self.transport.setIrqCallback(irq);
    }

    /// Set interrupt callback.
    pub fn setInterruptCallback(
        self: *Input,
        callback: *const fn (?*anyopaque) void,
        userdata: ?*anyopaque,
    ) void {
        self.interrupt_callback = callback;
        self.interrupt_userdata = userdata;
    }

    // =========================================================================
    // Event Injection (from Swift/host)
    // =========================================================================

    /// Inject a key event.
    pub fn injectKey(self: *Input, keycode: u16, pressed: bool) !void {
        try self.injectKeyAction(keycode, if (pressed) .press else .release);
    }

    /// Inject a key event while preserving the evdev repeat value.
    pub fn injectKeyAction(self: *Input, keycode: u16, action: KeyAction) !void {
        try self.queueEvent(.{
            .type = @backingInt(EventType.key),
            .code = keycode,
            .value = @backingInt(action),
        });
        try self.queueSyn();
    }

    /// Inject a relative mouse movement.
    pub fn injectRelative(self: *Input, dx: i32, dy: i32) !void {
        if (dx != 0) {
            try self.queueEvent(.{
                .type = @backingInt(EventType.rel),
                .code = @backingInt(RelCode.x),
                .value = dx,
            });
        }
        if (dy != 0) {
            try self.queueEvent(.{
                .type = @backingInt(EventType.rel),
                .code = @backingInt(RelCode.y),
                .value = dy,
            });
        }
        if (dx != 0 or dy != 0) {
            try self.queueSyn();
        }
    }

    /// Inject absolute tablet position.
    pub fn injectAbsolute(self: *Input, x: i32, y: i32) !void {
        if (x != self.abs_x) {
            self.abs_x = x;
            try self.queueEvent(.{
                .type = @backingInt(EventType.abs),
                .code = @backingInt(AbsCode.x),
                .value = x,
            });
        }
        if (y != self.abs_y) {
            self.abs_y = y;
            try self.queueEvent(.{
                .type = @backingInt(EventType.abs),
                .code = @backingInt(AbsCode.y),
                .value = y,
            });
        }
        try self.queueSyn();
    }

    /// Inject mouse button event.
    pub fn injectButton(self: *Input, button: u16, pressed: bool) !void {
        try self.queueEvent(.{
            .type = @backingInt(EventType.key),
            .code = button,
            .value = if (pressed) 1 else 0,
        });
        try self.queueSyn();
    }

    /// Inject discrete scroll wheel event (legacy detents, also emits hi-res units).
    pub fn injectScroll(self: *Input, dx: i32, dy: i32) !void {
        if (dx == 0 and dy == 0) return;
        const hi_x: i32 = dx *| HI_RES_UNITS_PER_DETENT;
        const hi_y: i32 = dy *| HI_RES_UNITS_PER_DETENT;
        if (dy != 0) {
            try self.queueEvent(.{
                .type = @backingInt(EventType.rel),
                .code = @backingInt(RelCode.wheel),
                .value = dy,
            });
            try self.queueEvent(.{
                .type = @backingInt(EventType.rel),
                .code = @backingInt(RelCode.wheel_hi_res),
                .value = hi_y,
            });
        }
        if (dx != 0) {
            try self.queueEvent(.{
                .type = @backingInt(EventType.rel),
                .code = @backingInt(RelCode.hwheel),
                .value = dx,
            });
            try self.queueEvent(.{
                .type = @backingInt(EventType.rel),
                .code = @backingInt(RelCode.hwheel_hi_res),
                .value = hi_x,
            });
        }
        try self.queueSyn();
    }

    /// Inject high-resolution scroll motion (120 units per legacy detent).
    /// Emits REL_WHEEL_HI_RES / REL_HWHEEL_HI_RES on every motion and pairs
    /// legacy REL_WHEEL / REL_HWHEEL detents whenever accumulated motion
    /// crosses a 120-unit boundary.
    pub fn injectScrollHiRes(self: *Input, dx_hi_res: i32, dy_hi_res: i32) !void {
        if (dx_hi_res == 0 and dy_hi_res == 0) return;

        self.events_mutex.lockUncancelable(global.io());
        defer self.events_mutex.unlock(global.io());

        if (dy_hi_res != 0) {
            self.wheel_accum_y +|= dy_hi_res;
            const detents_y = @divTrunc(self.wheel_accum_y, HI_RES_UNITS_PER_DETENT);
            self.wheel_accum_y = @rem(self.wheel_accum_y, HI_RES_UNITS_PER_DETENT);
            if (detents_y != 0) {
                self.queueEventLocked(.{
                    .type = @backingInt(EventType.rel),
                    .code = @backingInt(RelCode.wheel),
                    .value = detents_y,
                });
            }
            self.queueEventLocked(.{
                .type = @backingInt(EventType.rel),
                .code = @backingInt(RelCode.wheel_hi_res),
                .value = dy_hi_res,
            });
        }
        if (dx_hi_res != 0) {
            self.wheel_accum_x +|= dx_hi_res;
            const detents_x = @divTrunc(self.wheel_accum_x, HI_RES_UNITS_PER_DETENT);
            self.wheel_accum_x = @rem(self.wheel_accum_x, HI_RES_UNITS_PER_DETENT);
            if (detents_x != 0) {
                self.queueEventLocked(.{
                    .type = @backingInt(EventType.rel),
                    .code = @backingInt(RelCode.hwheel),
                    .value = detents_x,
                });
            }
            self.queueEventLocked(.{
                .type = @backingInt(EventType.rel),
                .code = @backingInt(RelCode.hwheel_hi_res),
                .value = dx_hi_res,
            });
        }
        self.queueEventLocked(.{
            .type = @backingInt(EventType.syn),
            .code = 0,
            .value = 0,
        });
    }

    pub const PENDING_EVENTS_MAX: usize = 1024;

    fn queueEventLocked(self: *Input, event: InputEvent) void {
        // Bound the queue so a wedged guest can't grow it forever.
        if (self.pending_count >= self.pending_events.len) return;
        const tail = (self.pending_head + self.pending_count) % self.pending_events.len;
        self.pending_events[tail] = event;
        self.pending_count += 1;
        self.pending_flag.store(true, .release);
    }

    fn queueEvent(self: *Input, event: InputEvent) !void {
        self.events_mutex.lockUncancelable(global.io());
        defer self.events_mutex.unlock(global.io());
        self.queueEventLocked(event);
    }

    fn queueSyn(self: *Input) !void {
        try self.queueEvent(.{
            .type = @backingInt(EventType.syn),
            .code = 0,
            .value = 0,
        });
    }

    // =========================================================================
    // MMIO Interface
    // =========================================================================

    pub fn read(self: *Input, offset: u12) u32 {
        if (offset >= @backingInt(mmio.Reg.config)) {
            return self.readConfig(offset - @backingInt(mmio.Reg.config));
        }
        return self.transport.read(offset);
    }

    pub fn write(self: *Input, offset: u12, value: u32) void {
        if (offset >= @backingInt(mmio.Reg.config)) {
            self.writeConfig(offset - @backingInt(mmio.Reg.config), value);
            return;
        }
        if (offset == @backingInt(mmio.Reg.status) and value == 0) {
            self.reset();
            return;
        }
        self.transport.write(offset, value);
    }

    fn readConfig(self: *Input, offset: u12) u32 {
        // Update config data based on select
        self.updateConfigData();

        const config_bytes = std.mem.asBytes(&self.config);
        if (offset + 4 <= config_bytes.len) {
            return std.mem.readInt(u32, config_bytes[offset..][0..4], .little);
        }
        return 0;
    }

    fn writeConfig(self: *Input, offset: u12, value: u32) void {
        if (offset == 0) {
            self.config.select = @truncate(value);
        } else if (offset == 1) {
            self.config.subsel = @truncate(value);
        }
    }

    fn updateConfigData(self: *Input) void {
        @memset(&self.config.data, 0);
        self.config.size = 0;
        const select = std.enums.fromInt(ConfigSelect, self.config.select) orelse return;

        switch (select) {
            .id_name => {
                const len = @min(self.name.len, self.config.data.len);
                @memcpy(self.config.data[0..len], self.name[0..len]);
                self.config.size = @intCast(len);
            },
            .id_devids => {
                const ids = DeviceIds{
                    .bustype = 0x06, // BUS_VIRTUAL
                    .vendor = 0x1234,
                    .product = @backingInt(self.subtype),
                    .version = 1,
                };
                const bytes = std.mem.asBytes(&ids);
                @memcpy(self.config.data[0..bytes.len], bytes);
                self.config.size = @intCast(bytes.len);
            },
            .ev_bits => {
                // Report supported event types
                self.config.size = self.getEvBits();
            },
            .abs_info => {
                if (self.subtype == .tablet) {
                    const info = AbsInfo{
                        .min = 0,
                        .max = self.abs_max_x,
                        .fuzz = 0,
                        .flat = 0,
                        .res = 0,
                    };
                    const bytes = std.mem.asBytes(&info);
                    @memcpy(self.config.data[0..bytes.len], bytes);
                    self.config.size = @intCast(bytes.len);
                }
            },
            else => {},
        }
    }

    /// Fill config.data with the code bitmap for the queried event type
    /// (select=EV_BITS, subsel=<EV_*>); returns the bitmap size in bytes.
    /// A size of 0 means the event type is unsupported.
    fn getEvBits(self: *Input) u8 {
        const subsel: EventType = @fromBackingInt(@intCast(self.config.subsel));
        switch (self.subtype) {
            .keyboard => switch (subsel) {
                .key => {
                    // Keys 1..127 (standard keyboard range incl. modifiers)
                    var code: u16 = 1;
                    while (code < 128) : (code += 1) {
                        self.config.data[code / 8] |= @as(u8, 1) << @intCast(code % 8);
                    }
                    return 16;
                },
                .rep => return 1, // autorepeat handled by the guest
                else => return 0,
            },
            .mouse => switch (subsel) {
                .key => {
                    // BTN_LEFT (0x110), BTN_RIGHT (0x111), BTN_MIDDLE (0x112)
                    inline for ([_]u16{ 0x110, 0x111, 0x112 }) |code| {
                        self.config.data[code / 8] |= @as(u8, 1) << @intCast(code % 8);
                    }
                    return 0x113 / 8 + 1;
                },
                .rel => {
                    // REL_X, REL_Y, REL_HWHEEL, REL_WHEEL, REL_WHEEL_HI_RES, REL_HWHEEL_HI_RES
                    inline for ([_]u16{ 0x00, 0x01, 0x06, 0x08, 0x0B, 0x0C }) |code| {
                        self.config.data[code / 8] |= @as(u8, 1) << @intCast(code % 8);
                    }
                    return 2;
                },
                else => return 0,
            },
            .tablet => switch (subsel) {
                .key => {
                    inline for ([_]u16{ 0x110, 0x111, 0x112 }) |code| {
                        self.config.data[code / 8] |= @as(u8, 1) << @intCast(code % 8);
                    }
                    return 0x113 / 8 + 1;
                },
                .abs => {
                    // ABS_X, ABS_Y
                    self.config.data[0] = 0x3;
                    return 1;
                },
                .rel => {
                    // REL_HWHEEL, REL_WHEEL, REL_WHEEL_HI_RES, REL_HWHEEL_HI_RES
                    inline for ([_]u16{ 0x06, 0x08, 0x0B, 0x0C }) |code| {
                        self.config.data[code / 8] |= @as(u8, 1) << @intCast(code % 8);
                    }
                    return 2;
                },
                else => return 0,
            },
        }
    }

    // =========================================================================
    // Event Delivery
    // =========================================================================

    fn handleNotify(self: *Input, queue_idx: u32) void {
        switch (queue_idx) {
            0 => self.deliverEvents(),
            1 => self.processStatusQueue(),
            else => {},
        }
    }

    /// Poll for deliverable events. Called from the vCPU loop so all
    /// guest-memory access stays on one thread.
    pub fn pollEvents(self: *Input) void {
        self.deliverEvents();
        self.processStatusQueue();
    }

    fn deliverEvents(self: *Input) void {
        if (!self.pending_flag.load(.acquire)) return;
        const qc = self.transport.queues[0];
        const memory = self.guest_memory orelse return;
        var view = ring.QueueView.init(qc, self.transport.negotiatedFeatures(), memory) orelse return;

        self.events_mutex.lockUncancelable(global.io());
        defer self.events_mutex.unlock(global.io());
        if (self.pending_count == 0) {
            self.pending_flag.store(false, .release);
            return;
        }

        var descs: [ring.Chain.MAX_CHAIN]ring.Desc = undefined;
        var last_avail = self.event_last_avail;
        var delivered: usize = 0;
        var total_processed: u32 = 0;

        outer: while (delivered < self.pending_count) {
            const avail_pending = view.validPending(last_avail) orelse break;
            if (avail_pending == 0) {
                if (!view.event_idx) break;
                view.setAvailEvent(last_avail);
                if (total_processed >= qc.num) break;
                if (view.refreshAvailIdx() == last_avail) break;
                continue;
            }
            var step: u16 = 0;
            while (step < avail_pending and delivered < self.pending_count and
                total_processed < qc.num) : ({
                step += 1;
                total_processed += 1;
            }) {
                const head = view.availHead(last_avail) orelse break :outer;
                const count = view.collectChain(head, &descs);
                const mem = ring.firstWritable(descs[0..count], memory) orelse {
                    // Unusable buffer: consume it with zero length.
                    view.pushUsed(head, 0);
                    last_avail +%= 1;
                    continue;
                };
                if (mem.len < @sizeOf(InputEvent)) {
                    // Unusable buffer: consume it with zero length.
                    view.pushUsed(head, 0);
                    last_avail +%= 1;
                    continue;
                }

                const event_index = (self.pending_head + delivered) % self.pending_events.len;
                const event = self.pending_events[event_index];
                @memcpy(mem[0..@sizeOf(InputEvent)], std.mem.asBytes(&event));
                view.pushUsed(head, @sizeOf(InputEvent));

                delivered += 1;
                last_avail +%= 1;
            }
            if (delivered >= self.pending_count) break;
            if (!view.event_idx) break;
            view.setAvailEvent(last_avail);
            if (total_processed >= qc.num) break;
            if (view.refreshAvailIdx() == last_avail) break;
        }

        self.event_last_avail = last_avail;
        if (delivered > 0) {
            self.pending_head = (self.pending_head + delivered) % self.pending_events.len;
            self.pending_count -= delivered;
            if (self.pending_count == 0) {
                self.pending_head = 0;
                self.pending_flag.store(false, .release);
            }
        }
        view.setAvailEvent(last_avail);
        if (view.commitUsed()) {
            self.transport.signalUsedBuffer();
        }
    }

    fn processStatusQueue(self: *Input) void {
        const qc = self.transport.queues[1];
        const memory = self.guest_memory orelse return;
        var view = ring.QueueView.init(qc, self.transport.negotiatedFeatures(), memory) orelse return;

        var last_avail = self.status_last_avail;
        var processed: u32 = 0;

        // LED/status updates: consume and ignore.
        outer: while (true) {
            while (last_avail != view.avail_idx and processed < qc.num) : (processed += 1) {
                const head = view.availHead(last_avail) orelse break :outer;
                view.pushUsed(head, 0);
                last_avail +%= 1;
            }
            if (!view.event_idx) break;
            view.setAvailEvent(last_avail);
            if (processed >= qc.num) break;
            if (view.refreshAvailIdx() == last_avail) break;
        }

        self.status_last_avail = last_avail;
        if (view.commitUsed()) {
            self.transport.signalUsedBuffer();
        }
    }

    pub fn mmioSize() usize {
        return mmio.REGION_SIZE;
    }
};

// =============================================================================
// Tests
// =============================================================================

test "Input init keyboard" {
    const input = try Input.init(std.testing.allocator, .keyboard);
    defer input.deinit();

    const magic = input.read(@backingInt(mmio.Reg.magic));
    try std.testing.expectEqual(mmio.MAGIC, magic);

    const device_id = input.read(@backingInt(mmio.Reg.device_id));
    try std.testing.expectEqual(@as(u32, 18), device_id);
}

test "Input init mouse" {
    const input = try Input.init(std.testing.allocator, .mouse);
    defer input.deinit();

    try std.testing.expectEqual(Subtype.mouse, input.subtype);
}

test "Input unknown config selector reports no data" {
    const input = try Input.init(std.testing.allocator, .keyboard);
    defer input.deinit();

    const config_offset = @backingInt(mmio.Reg.config);
    input.write(config_offset, std.math.maxInt(u8));

    const config = input.read(config_offset);
    try std.testing.expectEqual(@as(u8, std.math.maxInt(u8)), @as(u8, @truncate(config)));
    try std.testing.expectEqual(@as(u8, 0), @as(u8, @truncate(config >> 16)));
}

test "Input tablet advertises absolute axes, buttons, and wheels" {
    const input = try Input.init(std.testing.allocator, .tablet);
    defer input.deinit();

    input.config.subsel = @backingInt(EventType.abs);
    try std.testing.expectEqual(@as(u8, 1), input.getEvBits());
    try std.testing.expectEqual(@as(u8, 0x03), input.config.data[0]);

    input.config.subsel = @backingInt(EventType.key);
    _ = input.getEvBits();
    inline for ([_]u16{ 0x110, 0x111, 0x112 }) |code| {
        try std.testing.expect(input.config.data[code / 8] &
            (@as(u8, 1) << @intCast(code % 8)) != 0);
    }

    input.config.subsel = @backingInt(EventType.rel);
    _ = input.getEvBits();
    inline for ([_]u16{ 0x06, 0x08 }) |code| {
        try std.testing.expect(input.config.data[code / 8] &
            (@as(u8, 1) << @intCast(code % 8)) != 0);
    }
}

test "InputEvent size" {
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(InputEvent));
}

test "Input inject key" {
    const input = try Input.init(std.testing.allocator, .keyboard);
    defer input.deinit();

    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    input.alloc = counted.allocator();
    try input.injectKey(@backingInt(KeyCode.a), true);
    input.alloc = std.testing.allocator;

    // Should have key event + syn event
    try std.testing.expectEqual(@as(usize, 0), counted.allocations);
    try std.testing.expectEqual(@as(usize, 0), counted.allocated_bytes);
    try std.testing.expectEqual(@as(usize, 2), input.pending_count);
}

test "Input preserves key repeat events" {
    const input = try Input.init(std.testing.allocator, .keyboard);
    defer input.deinit();

    try input.injectKeyAction(@backingInt(KeyCode.a), .repeat);

    try std.testing.expectEqual(@as(usize, 2), input.pending_count);
    try std.testing.expectEqual(@as(i32, 2), input.pending_events[0].value);
}

test "Input inject absolute position without allocation" {
    const input = try Input.init(std.testing.allocator, .tablet);
    defer input.deinit();

    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    input.alloc = counted.allocator();
    try input.injectAbsolute(123, 456);
    input.alloc = std.testing.allocator;

    try std.testing.expectEqual(@as(usize, 0), counted.allocations);
    try std.testing.expectEqual(@as(usize, 0), counted.allocated_bytes);
    try std.testing.expectEqual(@as(usize, 3), input.pending_count);
    try std.testing.expectEqual(@as(u16, @backingInt(EventType.abs)), input.pending_events[0].type);
    try std.testing.expectEqual(@as(u16, @backingInt(AbsCode.x)), input.pending_events[0].code);
    try std.testing.expectEqual(@as(i32, 123), input.pending_events[0].value);
    try std.testing.expectEqual(@as(u16, @backingInt(AbsCode.y)), input.pending_events[1].code);
    try std.testing.expectEqual(@as(i32, 456), input.pending_events[1].value);
    try std.testing.expectEqual(@as(u16, @backingInt(EventType.syn)), input.pending_events[2].type);
}

test "Input pending event ring wraps without allocation" {
    const input = try Input.init(std.testing.allocator, .keyboard);
    defer input.deinit();

    input.pending_head = input.pending_events.len - 1;
    const first = InputEvent{ .type = 1, .code = 30, .value = 1 };
    const second = InputEvent{ .type = 0, .code = 0, .value = 0 };
    try input.queueEvent(first);
    try input.queueEvent(second);

    try std.testing.expectEqual(@as(usize, 2), input.pending_count);
    const last = input.pending_events[input.pending_events.len - 1];
    try std.testing.expectEqual(first.code, last.code);
    try std.testing.expectEqual(second.type, input.pending_events[0].type);
}

test "KeyCode values" {
    try std.testing.expectEqual(@as(u16, 30), @backingInt(KeyCode.a));
    try std.testing.expectEqual(@as(u16, 0x110), @backingInt(KeyCode.btn_left));
}

var test_guest_mem: [8192]u8 = undefined;

fn testGetMem(addr: u64, len: usize) ?[]u8 {
    if (addr < 0x1000) return null;
    const off = addr - 0x1000;
    if (off + len > test_guest_mem.len) return null;
    return test_guest_mem[off..][0..len];
}

test "Input delivers events into a guest ring" {
    const input = try Input.init(std.testing.allocator, .keyboard);
    defer input.deinit();

    @memset(&test_guest_mem, 0);
    input.setGuestMemory(testGetMem);

    // Layout in fake guest memory (base 0x1000):
    //   desc table @0x1000, avail @0x1400, used @0x1600, buffers @0x1800
    // One writable 8-byte buffer in desc 0, avail_idx = 1.
    std.mem.writeInt(u64, test_guest_mem[0..8], 0x1800, .little); // desc0.addr
    std.mem.writeInt(u32, test_guest_mem[8..12], 8, .little); // desc0.len
    std.mem.writeInt(u16, test_guest_mem[12..14], 2, .little); // desc0.flags = WRITE
    std.mem.writeInt(u16, test_guest_mem[0x402..0x404], 1, .little); // avail.idx = 1
    std.mem.writeInt(u16, test_guest_mem[0x404..0x406], 0, .little); // avail.ring[0] = 0

    // Configure the transport's queue 0 via MMIO like a driver would.
    input.write(@backingInt(mmio.Reg.queue_sel), 0);
    input.write(@backingInt(mmio.Reg.queue_num), 64);
    input.write(@backingInt(mmio.Reg.queue_desc_low), 0x1000);
    input.write(@backingInt(mmio.Reg.queue_driver_low), 0x1400);
    input.write(@backingInt(mmio.Reg.queue_device_low), 0x1600);
    input.write(@backingInt(mmio.Reg.queue_ready), 1);

    try input.injectKey(30, true); // KEY_A press (+ SYN)
    input.pollEvents();

    // used.idx must have advanced and the buffer must hold the event.
    const used_idx = std.mem.readInt(u16, test_guest_mem[0x602..0x604], .little);
    try std.testing.expectEqual(@as(u16, 1), used_idx);
    const ev_type = std.mem.readInt(u16, test_guest_mem[0x800..0x802], .little);
    const ev_code = std.mem.readInt(u16, test_guest_mem[0x802..0x804], .little);
    const ev_value = std.mem.readInt(u32, test_guest_mem[0x804..0x808], .little);
    try std.testing.expectEqual(@as(u16, 1), ev_type); // EV_KEY
    try std.testing.expectEqual(@as(u16, 30), ev_code); // KEY_A
    try std.testing.expectEqual(@as(u32, 1), ev_value); // pressed
}

test "Input delivers events through indirect descriptors when INDIRECT_DESC is negotiated" {
    const input = try Input.init(std.testing.allocator, .keyboard);
    defer input.deinit();

    @memset(&test_guest_mem, 0);
    input.setGuestMemory(testGetMem);

    // Negotiate VIRTIO_F_RING_INDIRECT_DESC.
    input.write(@backingInt(mmio.Reg.driver_features_sel), 0);
    input.write(@backingInt(mmio.Reg.driver_features), @truncate(ring.Features.INDIRECT_DESC));

    // Layout (base 0x1000):
    //   desc table @0x1000, avail @0x1400, used @0x1600,
    //   indirect table @0x1800, event buf @0x1900.
    // Desc 0: indirect descriptor pointing at 1-entry table @0x1800 (len=16).
    std.mem.writeInt(u64, test_guest_mem[0..8], 0x1800, .little);
    std.mem.writeInt(u32, test_guest_mem[8..12], 16, .little);
    std.mem.writeInt(u16, test_guest_mem[12..14], ring.Desc.F_INDIRECT, .little);
    // Indirect entry 0: writable 8-byte event buffer @0x1900.
    std.mem.writeInt(u64, test_guest_mem[0x800..0x808], 0x1900, .little);
    std.mem.writeInt(u32, test_guest_mem[0x808..0x80C], 8, .little);
    std.mem.writeInt(u16, test_guest_mem[0x80C..0x80E], ring.Desc.F_WRITE, .little);

    // Desc 1: malformed F_INDIRECT | F_WRITE pointing to a 1-entry table @0x1880;
    // must NOT overwrite the indirect table itself.
    std.mem.writeInt(u64, test_guest_mem[16..24], 0x1880, .little);
    std.mem.writeInt(u32, test_guest_mem[24..28], 16, .little);
    std.mem.writeInt(
        u16,
        test_guest_mem[28..30],
        ring.Desc.F_INDIRECT | ring.Desc.F_WRITE,
        .little,
    );
    // Indirect entry 0 at 0x1880: writable 8-byte buffer @0x1920.
    std.mem.writeInt(u64, test_guest_mem[0x880..0x888], 0x1920, .little);
    std.mem.writeInt(u32, test_guest_mem[0x888..0x88C], 8, .little);
    std.mem.writeInt(u16, test_guest_mem[0x88C..0x88E], ring.Desc.F_WRITE, .little);

    std.mem.writeInt(u16, test_guest_mem[0x402..0x404], 2, .little); // avail.idx = 2
    std.mem.writeInt(u16, test_guest_mem[0x404..0x406], 0, .little); // avail.ring[0] = 0
    std.mem.writeInt(u16, test_guest_mem[0x406..0x408], 1, .little); // avail.ring[1] = 1

    input.write(@backingInt(mmio.Reg.queue_sel), 0);
    input.write(@backingInt(mmio.Reg.queue_num), 64);
    input.write(@backingInt(mmio.Reg.queue_desc_low), 0x1000);
    input.write(@backingInt(mmio.Reg.queue_driver_low), 0x1400);
    input.write(@backingInt(mmio.Reg.queue_device_low), 0x1600);
    input.write(@backingInt(mmio.Reg.queue_ready), 1);

    try input.injectKey(30, true); // KEY_A press + SYN
    input.pollEvents();

    const used_idx = std.mem.readInt(u16, test_guest_mem[0x602..0x604], .little);
    try std.testing.expectEqual(@as(u16, 2), used_idx);
    // Used entry 0: id=0, len=8.
    const used0_id = std.mem.readInt(u32, test_guest_mem[0x604..0x608], .little);
    const used0_len = std.mem.readInt(u32, test_guest_mem[0x608..0x60C], .little);
    try std.testing.expectEqual(@as(u32, 0), used0_id);
    try std.testing.expectEqual(@as(u32, 8), used0_len);
    const ev0_type = std.mem.readInt(u16, test_guest_mem[0x900..0x902], .little);
    const ev0_code = std.mem.readInt(u16, test_guest_mem[0x902..0x904], .little);
    const ev0_val = std.mem.readInt(u32, test_guest_mem[0x904..0x908], .little);
    try std.testing.expectEqual(@as(u16, 1), ev0_type);
    try std.testing.expectEqual(@as(u16, 30), ev0_code);
    try std.testing.expectEqual(@as(u32, 1), ev0_val);
    // Used entry 1: id=1, len=8, and indirect table at 0x1880 is intact (addr == 0x1920).
    const used1_id = std.mem.readInt(u32, test_guest_mem[0x60C..0x610], .little);
    const used1_len = std.mem.readInt(u32, test_guest_mem[0x610..0x614], .little);
    const ind1_addr = std.mem.readInt(u64, test_guest_mem[0x880..0x888], .little);
    try std.testing.expectEqual(@as(u32, 1), used1_id);
    try std.testing.expectEqual(@as(u32, 8), used1_len);
    try std.testing.expectEqual(@as(u64, 0x1920), ind1_addr);
}

test "Input EVENT_IDX re-checks avail.idx after setAvailEvent on concurrent buffer post" {
    const RaceMem = struct {
        mem: [8192]u8 = @splat(0),
        posted_concurrent: bool = false,
        guest_kicked: bool = false,

        fn get(self: *@This(), addr: u64, len: usize) ?[]u8 {
            if (addr < 0x1000) return null;
            const off = addr - 0x1000;
            if (off + len > self.mem.len) return null;

            // Simulate guest posting buffer 1 concurrently while host processes
            // buffer 0 (before host writes avail_event=1). Guest sees stale
            // avail_event=0 and suppresses the kick.
            if (addr == 0x1800 and !self.posted_concurrent) {
                self.posted_concurrent = true;
                std.mem.writeInt(u64, self.mem[16..24], 0x1810, .little);
                std.mem.writeInt(u32, self.mem[24..28], 8, .little);
                std.mem.writeInt(u16, self.mem[28..30], ring.Desc.F_WRITE, .little);
                std.mem.writeInt(u16, self.mem[0x406..0x408], 1, .little); // avail.ring[1] = 1
                std.mem.writeInt(u16, self.mem[0x402..0x404], 2, .little); // avail.idx: 1 -> 2
                // avail_event lives at used_ring + 4 + num * 8 = 0x600 + 4 + 8 * 8 = 0x644.
                const avail_event = std.mem.readInt(u16, self.mem[0x644..0x646], .little);
                self.guest_kicked = ring.needEvent(avail_event, 2, 1);
            }
            return self.mem[off..][0..len];
        }
    };

    const input = try Input.init(std.testing.allocator, .keyboard);
    defer input.deinit();

    var race = RaceMem{};
    input.setGuestMemory(GuestMemory.bind(RaceMem, &race, RaceMem.get));

    // Negotiate EVENT_IDX.
    input.write(@backingInt(mmio.Reg.driver_features_sel), 0);
    input.write(@backingInt(mmio.Reg.driver_features), @truncate(ring.Features.EVENT_IDX));

    // Queue size 8: desc @0x1000, avail @0x1400, used @0x1600, buf0 @0x1800.
    std.mem.writeInt(u64, race.mem[0..8], 0x1800, .little);
    std.mem.writeInt(u32, race.mem[8..12], 8, .little);
    std.mem.writeInt(u16, race.mem[12..14], ring.Desc.F_WRITE, .little);
    std.mem.writeInt(u16, race.mem[0x402..0x404], 1, .little); // avail.idx = 1
    std.mem.writeInt(u16, race.mem[0x404..0x406], 0, .little); // avail.ring[0] = 0

    input.write(@backingInt(mmio.Reg.queue_sel), 0);
    input.write(@backingInt(mmio.Reg.queue_num), 8);
    input.write(@backingInt(mmio.Reg.queue_desc_low), 0x1000);
    input.write(@backingInt(mmio.Reg.queue_driver_low), 0x1400);
    input.write(@backingInt(mmio.Reg.queue_device_low), 0x1600);
    input.write(@backingInt(mmio.Reg.queue_ready), 1);

    try input.injectKey(30, true); // 2 events: EV_KEY + EV_SYN
    input.pollEvents();

    // Guest suppressed the kick because avail_event was still 0, yet the
    // VirtIO 1.2 §2.7.9 refreshAvailIdx re-check must drain both events.
    try std.testing.expect(race.posted_concurrent);
    try std.testing.expect(!race.guest_kicked);
    try std.testing.expectEqual(@as(usize, 0), input.pending_count);
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, race.mem[0x602..0x604], .little));
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, race.mem[0x644..0x646], .little));
    // Buffer 0 got EV_KEY, buffer 1 got EV_SYN.
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, race.mem[0x800..0x802], .little));
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, race.mem[0x810..0x812], .little));
}

test "Input hi-res scroll advertises evbits and accumulates legacy detents" {
    const input = try Input.init(std.testing.allocator, .tablet);
    defer input.deinit();

    input.config.subsel = @backingInt(EventType.rel);
    try std.testing.expectEqual(@as(u8, 2), input.getEvBits());
    inline for ([_]u16{ 0x06, 0x08, 0x0B, 0x0C }) |code| {
        try std.testing.expect(input.config.data[code / 8] &
            (@as(u8, 1) << @intCast(code % 8)) != 0);
    }

    // Two +50 hi-res scrolls emit REL_WHEEL_HI_RES without a legacy detent yet.
    try input.injectScrollHiRes(0, 50);
    try std.testing.expectEqual(@as(usize, 2), input.pending_count);
    try std.testing.expectEqual(@as(u16, @backingInt(RelCode.wheel_hi_res)), input.pending_events[0].code);
    try std.testing.expectEqual(@as(i32, 50), input.pending_events[0].value);
    try std.testing.expectEqual(@as(u16, @backingInt(EventType.syn)), input.pending_events[1].type);

    try input.injectScrollHiRes(0, 50);
    try std.testing.expectEqual(@as(usize, 4), input.pending_count);
    try std.testing.expectEqual(@as(i32, 100), input.wheel_accum_y);

    // Third +50 crosses 120: emits REL_WHEEL (+1) + REL_WHEEL_HI_RES (+50) + SYN, leaves +30.
    try input.injectScrollHiRes(0, 50);
    try std.testing.expectEqual(@as(usize, 7), input.pending_count);
    try std.testing.expectEqual(@as(u16, @backingInt(RelCode.wheel)), input.pending_events[4].code);
    try std.testing.expectEqual(@as(i32, 1), input.pending_events[4].value);
    try std.testing.expectEqual(@as(u16, @backingInt(RelCode.wheel_hi_res)), input.pending_events[5].code);
    try std.testing.expectEqual(@as(i32, 50), input.pending_events[5].value);
    try std.testing.expectEqual(@as(i32, 30), input.wheel_accum_y);
}

test "Input reset clears pending events, cursors, and scroll accumulators" {
    const input = try Input.init(std.testing.allocator, .tablet);
    defer input.deinit();

    try input.injectAbsolute(500, 700);
    try input.injectScrollHiRes(40, -60);
    input.event_last_avail = 9;
    input.status_last_avail = 3;
    input.config.select = 1;

    input.reset();
    try std.testing.expectEqual(@as(usize, 0), input.pending_count);
    try std.testing.expect(!input.pending_flag.load(.acquire));
    try std.testing.expectEqual(@as(u16, 0), input.event_last_avail);
    try std.testing.expectEqual(@as(u16, 0), input.status_last_avail);
    try std.testing.expectEqual(@as(i32, 0), input.abs_x);
    try std.testing.expectEqual(@as(i32, 0), input.abs_y);
    try std.testing.expectEqual(@as(i32, 0), input.wheel_accum_x);
    try std.testing.expectEqual(@as(i32, 0), input.wheel_accum_y);
    try std.testing.expectEqual(@as(u8, 0), input.config.select);
}
