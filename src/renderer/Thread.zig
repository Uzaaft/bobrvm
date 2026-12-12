//! Metal render loop and its main-thread mailbox.

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("../quirks.zig").inlineAssert;
const metal = @import("../gpu/metal.zig");
const iosurface = @import("../gpu/iosurface.zig");
const global = @import("../global.zig");

const log = std.log.scoped(.renderer);

fn monotonicNs() u64 {
    return @intCast(std.Io.Clock.awake.now(global.io()).nanoseconds);
}

/// Power of two so wrapping compiles to a mask.
const MAILBOX_CAPACITY = 64;
/// Render work is iterative and keeps its large state in RenderThread.
const stack_size_bytes: usize = 1024 * 1024;

pub const Message = union(enum) {
    resize: Size,
    shutdown: void,
};

pub const Size = struct {
    width: u32,
    height: u32,
};

/// A guest framebuffer view (BGRA, 4 bytes per pixel).
pub const Scanout = struct {
    data: []const u8,
    /// Visible (scanned-out) dimensions — the scanout rect.
    width: u32,
    height: u32,
    /// Origin of the visible rect within the resource, whose rows are
    /// full_width*4 bytes (fbdev re-modeset scans a sub-rect of its fb).
    src_x: u32 = 0,
    src_y: u32 = 0,
    /// Full resource dimensions; 0 = same as width/height.
    full_width: u32 = 0,
    full_height: u32 = 0,
    /// Content generation; unchanged since last present means skip.
    generation: u64 = 0,
    /// IOSurfaceRef backing `data` for the zero-copy present path, if any.
    surface: ?*anyopaque = null,
    cursor: ?Cursor = null,
};

/// Hardware cursor sprite (BGRA), positioned via the virtio-gpu cursor queue.
pub const Cursor = struct {
    data: []const u8,
    width: u32,
    height: u32,
    hot_x: u32,
    hot_y: u32,
    x: i32,
    y: i32,
    generation: u64 = 0,
};

/// Mutex-protected SPSC circular buffer between the main and render threads.
pub const Mailbox = struct {
    data: [MAILBOX_CAPACITY]Message = undefined,
    write: u32 = 0,
    read: u32 = 0,
    len: u32 = 0,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,

    pub fn init() Mailbox {
        return .{};
    }

    /// Push a message to the mailbox.
    /// Blocks if mailbox is full (backpressure).
    pub fn push(self: *Mailbox, msg: Message) void {
        const io = global.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        while (self.len >= MAILBOX_CAPACITY) {
            self.cond.waitUncancelable(io, &self.mutex);
        }

        self.data[self.write % MAILBOX_CAPACITY] = msg;
        self.write +%= 1;
        self.len += 1;
    }

    /// Pop a message from the mailbox.
    /// Returns null if empty.
    pub fn pop(self: *Mailbox) ?Message {
        const io = global.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (self.len == 0) {
            return null;
        }

        const msg = self.data[self.read % MAILBOX_CAPACITY];
        self.read +%= 1;
        self.len -= 1;

        self.cond.signal(io);
        return msg;
    }
};

/// Wakeup mechanism for renderer thread.
/// Uses futex on Linux, Mach semaphore on macOS.
pub const Wakeup = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    const IDLE: u32 = 0;
    const NOTIFIED: u32 = 1;
    const WAITING: u32 = 2;

    /// Notify the waiting thread.
    pub fn notify(self: *Wakeup) void {
        const prev = self.state.swap(NOTIFIED, .release);
        if (prev == WAITING) {
            global.io().futexWake(u32, &self.state.raw, 1);
        }
    }

    /// Wait for notification.
    pub fn wait(self: *Wakeup) void {
        var s = self.state.load(.acquire);
        while (true) {
            if (s == NOTIFIED) {
                if (self.state.cmpxchgWeak(NOTIFIED, IDLE, .acquire, .acquire)) |v| {
                    s = v;
                    continue;
                }
                return;
            }

            if (self.state.cmpxchgWeak(s, WAITING, .acquire, .acquire)) |v| {
                s = v;
                continue;
            }

            global.io().futexWaitUncancelable(u32, &self.state.raw, WAITING);
            s = self.state.load(.acquire);
        }
    }

    /// Wait for notification or until `timeout_ns` elapses.
    /// Returns true when woken by notify(), false when the timeout expires.
    pub fn waitTimeout(self: *Wakeup, timeout_ns: u64) bool {
        if (timeout_ns == 0) {
            return self.state.cmpxchgStrong(NOTIFIED, IDLE, .acquire, .acquire) == null;
        }
        const io = global.io();
        const clamped_ns: i64 = @intCast(@min(timeout_ns, std.math.maxInt(i64)));
        const deadline = (std.Io.Timeout{
            .duration = .{
                .raw = .{ .nanoseconds = clamped_ns },
                .clock = .awake,
            },
        }).toDeadline(io);

        var s = self.state.load(.acquire);
        while (true) {
            if (s == NOTIFIED) {
                if (self.state.cmpxchgWeak(NOTIFIED, IDLE, .acquire, .acquire)) |v| {
                    s = v;
                    continue;
                }
                return true;
            }

            if (self.state.cmpxchgWeak(s, WAITING, .acquire, .acquire)) |v| {
                s = v;
                continue;
            }

            _ = io.futexWaitTimeout(u32, &self.state.raw, WAITING, deadline) catch {};
            s = self.state.load(.acquire);
            if (s == NOTIFIED) continue;

            switch (deadline) {
                .deadline => |d| if (d.untilNow(io).raw.nanoseconds >= 0) {
                    if (self.state.cmpxchgStrong(WAITING, IDLE, .acquire, .acquire)) |v| {
                        s = v;
                        if (s == NOTIFIED) continue;
                    }
                    return false;
                },
                else => return false,
            }
        }
    }
};

/// Rolling 1-second presentation rate and smoothed presentation-duration tracker.
pub const FpsTracker = struct {
    timestamps_ns: [max_samples]u64 = @splat(0),
    head: usize = 0,
    count: usize = 0,
    last_present_ns: u64 = 0,
    smoothed_frame_time_us: u32 = 0,

    pub const idle_decay_ns: u64 = 1_500 * std.time.ns_per_ms;
    const window_ns: u64 = std.time.ns_per_s;
    const rate_min_span_ns: u64 = 100 * std.time.ns_per_ms;
    const max_samples: usize = 512;

    pub const Sample = struct {
        fps: u32,
        frame_time_us: u32,
    };

    pub fn reset(self: *FpsTracker) void {
        self.head = 0;
        self.count = 0;
        self.last_present_ns = 0;
        self.smoothed_frame_time_us = 0;
    }

    pub fn recordFrame(self: *FpsTracker, now_ns: u64, duration_ns: u64) Sample {
        if (self.last_present_ns != 0 and now_ns -| self.last_present_ns > idle_decay_ns) {
            self.head = 0;
            self.count = 0;
            self.smoothed_frame_time_us = 0;
        }

        while (self.count > 0) {
            const oldest_ns = self.timestamps_ns[self.head];
            if (now_ns -| oldest_ns <= window_ns) break;
            self.head = (self.head + 1) % max_samples;
            self.count -= 1;
        }

        if (self.count == max_samples) {
            self.head = (self.head + 1) % max_samples;
            self.count -= 1;
        }

        const tail = (self.head + self.count) % max_samples;
        self.timestamps_ns[tail] = now_ns;
        self.count += 1;
        self.last_present_ns = now_ns;

        const duration_us: u32 = @intCast(
            @min(duration_ns / std.time.ns_per_us, std.math.maxInt(u32)),
        );
        if (self.smoothed_frame_time_us == 0) {
            self.smoothed_frame_time_us = duration_us;
        } else {
            const weighted: u64 = @as(u64, self.smoothed_frame_time_us) * 3 + duration_us;
            self.smoothed_frame_time_us = @intCast(weighted / 4);
        }

        return .{
            .fps = self.computeFps(now_ns),
            .frame_time_us = self.smoothed_frame_time_us,
        };
    }

    fn computeFps(self: *const FpsTracker, now_ns: u64) u32 {
        if (self.count == 0) return 0;
        if (self.count == 1) return 1;
        const span_ns = now_ns -| self.timestamps_ns[self.head];
        if (span_ns < rate_min_span_ns) return @intCast(self.count);
        const intervals: u128 = @as(u128, self.count - 1);
        const numerator: u128 = intervals * std.time.ns_per_s + (span_ns / 2);
        const rate: u128 = numerator / span_ns;
        return @intCast(@min(rate, std.math.maxInt(u32)));
    }
};

/// Renderer thread state.
pub const RenderThread = struct {
    thread: ?std.Thread = null,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    // Communication
    mailbox: Mailbox = Mailbox.init(),
    wakeup: Wakeup = .{},

    // Metal frame renderer
    frame_renderer: metal.FrameRenderer,

    // Surface state
    size: Size = .{ .width = 0, .height = 0 },

    frame_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    // Dynamic FPS cap (0 = uncapped) and live presentation telemetry.
    fps_limit: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    current_fps: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    frame_time_us: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    last_present_ns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// Monotonic start timestamp of the last presented frame (renderer thread only),
    /// kept separate from `fps_tracker.last_present_ns` so pacing targets
    /// `max(min_interval_ns, draw_duration_ns)` instead of their sum.
    last_draw_start_ns: u64 = 0,
    fps_tracker: FpsTracker = .{},

    clear_presented: bool = false,

    // maxInt guarantees the first frame draws.
    last_generation: u64 = std.math.maxInt(u64),
    last_cursor_generation: u64 = std.math.maxInt(u64),

    // Scanout source (guest framebuffer). lock returns a view valid
    // until unlock is called; null when no scanout exists yet.
    scanout_lock: ?*const fn (?*anyopaque) ?Scanout = null,
    scanout_unlock: ?*const fn (?*anyopaque) void = null,
    scanout_userdata: ?*anyopaque = null,

    // Test-only present hook to exercise pacing and telemetry without Metal.
    test_present_fn: if (builtin.is_test) ?*const fn (?*anyopaque) bool else void =
        if (builtin.is_test) null else {},
    test_present_userdata: if (builtin.is_test) ?*anyopaque else void =
        if (builtin.is_test) null else {},

    pub fn init(
        mtl_device: *anyopaque,
        mtl_layer: *anyopaque,
        mtl_queue: *anyopaque,
    ) RenderThread {
        return .{
            .frame_renderer = metal.FrameRenderer.init(mtl_device, mtl_layer, mtl_queue),
        };
    }

    /// Set the guest scanout source. Must be set before start().
    pub fn setScanoutSource(
        self: *RenderThread,
        lock_fn: *const fn (?*anyopaque) ?Scanout,
        unlock_fn: *const fn (?*anyopaque) void,
        userdata: ?*anyopaque,
    ) void {
        self.scanout_lock = lock_fn;
        self.scanout_unlock = unlock_fn;
        self.scanout_userdata = userdata;
    }

    pub fn deinit(self: *RenderThread) void {
        self.stop();
        self.frame_renderer.deinit();
    }

    pub fn resize(self: *RenderThread, width: u32, height: u32) void {
        self.send(.{ .resize = .{ .width = width, .height = height } });
    }

    pub fn start(self: *RenderThread) !void {
        assert(!self.running.load(.acquire));
        assert(self.thread == null);

        log.info("starting renderer thread", .{});

        self.resetStoppedState(true);
        self.running.store(true, .release);
        errdefer self.running.store(false, .release);
        self.thread = try std.Thread.spawn(.{ .stack_size = stack_size_bytes }, threadMain, .{self});
    }

    pub fn stop(self: *RenderThread) void {
        if (!self.running.load(.acquire) and self.thread == null) return;

        log.info("stopping renderer thread", .{});

        self.running.store(false, .release);
        self.mailbox.push(.shutdown);
        self.wakeup.notify();

        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }

        self.resetStoppedState(false);

        self.fps_tracker.reset();
        self.last_draw_start_ns = 0;
        self.current_fps.store(0, .release);
        self.frame_time_us.store(0, .release);
        self.last_present_ns.store(0, .release);

        log.debug("renderer thread stopped", .{});
    }

    /// Clear stale shutdown messages and generation state while the thread is
    /// stopped, preserving any pending resize dimensions.
    fn resetStoppedState(self: *RenderThread, request_frame_on_resize: bool) void {
        self.clear_presented = false;
        self.last_generation = std.math.maxInt(u64);
        self.last_cursor_generation = std.math.maxInt(u64);
        self.frame_requested.store(false, .release);

        while (self.mailbox.pop()) |msg| {
            switch (msg) {
                .resize => |size| {
                    self.size = size;
                    if (request_frame_on_resize) {
                        self.frame_requested.store(true, .release);
                    }
                },
                .shutdown => {},
            }
        }
    }

    pub fn send(self: *RenderThread, msg: Message) void {
        self.mailbox.push(msg);
        self.wakeup.notify();
    }

    /// Cap presentation rate in frames per second (0 = uncapped).
    pub fn setFpsLimit(self: *RenderThread, max_fps: u32) void {
        self.fps_limit.store(max_fps, .release);
        self.wakeup.notify();
    }

    pub fn fpsLimit(self: *const RenderThread) u32 {
        return self.fps_limit.load(.acquire);
    }

    pub fn currentFps(self: *const RenderThread) u32 {
        return self.currentFpsAt(monotonicNs());
    }

    pub fn currentFpsAt(self: *const RenderThread, now_ns: u64) u32 {
        const last_ns = self.last_present_ns.load(.acquire);
        if (last_ns == 0 or now_ns -| last_ns > FpsTracker.idle_decay_ns) return 0;
        return self.current_fps.load(.acquire);
    }

    pub fn frameTimeUs(self: *const RenderThread) u32 {
        return self.frameTimeUsAt(monotonicNs());
    }

    pub fn frameTimeUsAt(self: *const RenderThread, now_ns: u64) u32 {
        const last_ns = self.last_present_ns.load(.acquire);
        if (last_ns == 0 or now_ns -| last_ns > FpsTracker.idle_decay_ns) return 0;
        return self.frame_time_us.load(.acquire);
    }

    pub fn pacingDelayNs(now_ns: u64, last_present_ns: u64, max_fps: u32) u64 {
        if (max_fps == 0 or last_present_ns == 0) return 0;
        const min_interval_ns: u64 = std.time.ns_per_s / @as(u64, max_fps);
        const elapsed_ns = now_ns -| last_present_ns;
        if (elapsed_ns >= min_interval_ns) return 0;
        return min_interval_ns - elapsed_ns;
    }

    /// Request immediate frame draw (called from CVDisplayLink or frame callback).
    pub fn requestFrame(self: *RenderThread) void {
        self.frame_requested.store(true, .release);
        self.wakeup.notify();
    }

    fn recordPresentedFrame(self: *RenderThread, now_ns: u64, duration_ns: u64) void {
        self.last_draw_start_ns = now_ns -| duration_ns;
        const sample = self.fps_tracker.recordFrame(now_ns, duration_ns);
        self.current_fps.store(sample.fps, .release);
        self.frame_time_us.store(sample.frame_time_us, .release);
        self.last_present_ns.store(now_ns, .release);
    }

    fn threadMain(self: *RenderThread) void {
        log.debug("renderer thread started", .{});

        self.runLoop();

        log.debug("renderer thread exiting", .{});
    }

    fn runLoop(self: *RenderThread) void {
        while (self.running.load(.acquire)) {
            self.drainMailbox();
            if (!self.running.load(.acquire)) return;

            if (!self.frame_requested.load(.acquire)) {
                self.wakeup.wait();
                continue;
            }

            const limit = self.fps_limit.load(.acquire);
            const delay_ns = pacingDelayNs(
                monotonicNs(),
                self.last_draw_start_ns,
                limit,
            );
            if (delay_ns > 0) {
                // Keep frame_requested armed so the latest dirty frame is
                // presented once the pacing interval elapses.
                _ = self.wakeup.waitTimeout(delay_ns);
                continue;
            }

            if (self.frame_requested.swap(false, .acquire)) {
                self.drawFrame();
            }
        }
    }

    fn drainMailbox(self: *RenderThread) void {
        while (self.mailbox.pop()) |msg| {
            switch (msg) {
                .resize => |size| {
                    self.size = size;
                    self.clear_presented = false;
                    self.frame_requested.store(true, .release);
                },
                .shutdown => {
                    self.running.store(false, .release);
                    return;
                },
            }
        }
    }

    fn drawFrame(self: *RenderThread) void {
        if (self.size.width == 0 or self.size.height == 0) return;

        if (comptime builtin.is_test) {
            if (self.test_present_fn) |present_fn| {
                const start_ns = monotonicNs();
                if (present_fn(self.test_present_userdata)) {
                    const end_ns = monotonicNs();
                    self.recordPresentedFrame(end_ns, end_ns -| start_ns);
                }
                return;
            }
        }

        if (self.scanout_lock) |lock_fn| {
            if (lock_fn(self.scanout_userdata)) |scan| {
                const cursor_gen = if (scan.cursor) |c| c.generation else 0;
                // Cursor movement must redraw even when the framebuffer is unchanged.
                if (scan.generation == self.last_generation and cursor_gen == self.last_cursor_generation) {
                    if (self.scanout_unlock) |unlock_fn| unlock_fn(self.scanout_userdata);
                    return;
                }

                const draw_start_ns = monotonicNs();
                const width = scan.width;
                const height = scan.height;
                const src_rect = metal.FrameRenderer.SrcRect{
                    .x = scan.src_x,
                    .y = scan.src_y,
                    .full_width = if (scan.full_width != 0) scan.full_width else scan.width,
                    .full_height = if (scan.full_height != 0) scan.full_height else scan.height,
                };
                const generation = scan.generation;
                const retained_surface = scan.surface;

                var fb_ready = true;
                if (retained_surface) |surf| {
                    // Retain the IOSurface so it stays alive after we release
                    // scanout_mutex — even if the guest unrefs it concurrently.
                    iosurface.retainRef(surf);
                } else {
                    fb_ready = self.frame_renderer.prepareFallbackFramebuffer(
                        scan.data,
                        src_rect.full_width,
                        src_rect.full_height,
                        generation,
                    );
                }

                const cursor_placement: ?metal.CursorPlacement = if (fb_ready) blk: {
                    const cur = scan.cursor orelse break :blk null;
                    break :blk self.frame_renderer.prepareCursorTexture(.{
                        .data = cur.data,
                        .width = cur.width,
                        .height = cur.height,
                        .hot_x = cur.hot_x,
                        .hot_y = cur.hot_y,
                        .x = cur.x,
                        .y = cur.y,
                        .generation = cur.generation,
                    });
                } else null;

                // Release scanout_mutex BEFORE nextDrawable() / cursor shader
                // compilation / Metal encoding so CoreAnimation vsync waits
                // never block guest virtio-gpu commands on the vCPU thread.
                if (self.scanout_unlock) |unlock_fn| unlock_fn(self.scanout_userdata);
                defer if (retained_surface) |surf| iosurface.releaseRef(surf);

                if (!fb_ready or width == 0 or height == 0) return;

                const ok = self.frame_renderer.presentPrepared(
                    width,
                    height,
                    src_rect,
                    retained_surface,
                    cursor_placement,
                );
                if (ok) {
                    const draw_end_ns = monotonicNs();
                    self.clear_presented = false;
                    self.last_generation = generation;
                    self.last_cursor_generation = cursor_gen;
                    self.recordPresentedFrame(draw_end_ns, draw_end_ns -| draw_start_ns);
                }
                return;
            }
        }

        // Present a background once while the guest has no scanout.
        if (self.clear_presented) return;
        const success = self.frame_renderer.renderFrame(.{
            .red = 0.0,
            .green = 0.0,
            .blue = 0.1,
            .alpha = 1.0,
        });
        if (success) {
            self.clear_presented = true;
        }
    }
};

test "Mailbox push and pop" {
    var mailbox = Mailbox.init();

    mailbox.push(.{ .resize = .{ .width = 800, .height = 600 } });
    mailbox.push(.{ .resize = .{ .width = 1024, .height = 768 } });
    mailbox.push(.shutdown);

    const msg1 = mailbox.pop();
    try std.testing.expect(msg1 != null);
    try std.testing.expectEqual(@as(u32, 800), msg1.?.resize.width);

    const msg2 = mailbox.pop();
    try std.testing.expect(msg2 != null);
    try std.testing.expectEqual(@as(u32, 1024), msg2.?.resize.width);

    const msg3 = mailbox.pop();
    try std.testing.expect(msg3 != null);
    try std.testing.expect(msg3.? == .shutdown);

    const msg4 = mailbox.pop();
    try std.testing.expect(msg4 == null);
}

test "Mailbox preserves order across backpressure and ring wraparound" {
    const message_count = MAILBOX_CAPACITY * 4;
    const Producer = struct {
        fn run(mailbox: *Mailbox) void {
            for (0..message_count) |i| {
                mailbox.push(.{ .resize = .{ .width = @intCast(i), .height = 1 } });
            }
        }
    };

    var mailbox = Mailbox.init();
    // Start full so the producer must wait for the consumer to release space.
    for (0..MAILBOX_CAPACITY) |_| mailbox.push(.shutdown);
    const producer = try std.Thread.spawn(.{}, Producer.run, .{&mailbox});
    defer producer.join();

    for (0..MAILBOX_CAPACITY + message_count) |i| {
        const message = while (true) {
            if (mailbox.pop()) |message| break message;
            std.atomic.spinLoopHint();
        };
        if (i < MAILBOX_CAPACITY) {
            try std.testing.expect(message == .shutdown);
        } else {
            try std.testing.expectEqual(@as(u32, @intCast(i - MAILBOX_CAPACITY)), message.resize.width);
        }
    }
    try std.testing.expect(mailbox.pop() == null);
}

test "Wakeup notify and wait" {
    var wakeup = Wakeup{};

    wakeup.notify();
    wakeup.wait();
}

test "RenderThread init" {
    var dummy: u32 = 0;
    const ptr: *anyopaque = @ptrCast(&dummy);

    var rt = RenderThread.init(ptr, ptr, ptr);

    try std.testing.expect(!rt.running.load(.acquire));
}

test "RenderThread state messages request a frame" {
    var dummy: u32 = 0;
    const ptr: *anyopaque = @ptrCast(&dummy);
    var rt = RenderThread.init(ptr, ptr, ptr);

    rt.mailbox.push(.{ .resize = .{ .width = 800, .height = 600 } });
    rt.drainMailbox();

    try std.testing.expectEqual(Size{ .width = 800, .height = 600 }, rt.size);
    try std.testing.expect(rt.frame_requested.load(.acquire));
}

test "RenderThread restart after stop during drawFrame stays alive" {
    const Context = struct {
        rt: *RenderThread,
        calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        entered_first_draw: Wakeup = .{},
        release_first_draw: Wakeup = .{},
        second_draw_done: Wakeup = .{},

        fn lock(userdata: ?*anyopaque) ?Scanout {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            const call = self.calls.fetchAdd(1, .acq_rel) + 1;
            var gen: u64 = std.math.maxInt(u64);
            var cursor_gen: u64 = std.math.maxInt(u64);
            if (call == 1) {
                self.rt.last_generation = 42;
                self.rt.last_cursor_generation = 7;
                gen = 42;
                cursor_gen = 7;
                self.entered_first_draw.notify();
                self.release_first_draw.wait();
            } else if (call == 2) {
                self.second_draw_done.notify();
            }
            // Matching generations short-circuit drawFrame before touching Metal.
            return .{
                .data = &.{},
                .width = 64,
                .height = 64,
                .generation = gen,
                .cursor = .{
                    .data = &.{},
                    .width = 0,
                    .height = 0,
                    .hot_x = 0,
                    .hot_y = 0,
                    .x = 0,
                    .y = 0,
                    .generation = cursor_gen,
                },
            };
        }

        fn unlock(_: ?*anyopaque) void {}
    };

    var dummy: u32 = 0;
    const ptr: *anyopaque = @ptrCast(&dummy);
    var rt = RenderThread.init(ptr, ptr, ptr);
    var ctx = Context{ .rt = &rt };
    rt.setScanoutSource(Context.lock, Context.unlock, &ctx);

    // Resize before start() must survive resetStoppedState and trigger draw 1.
    rt.resize(64, 64);
    try rt.start();
    ctx.entered_first_draw.wait();

    // Stop while the render thread is blocked inside drawFrame(), so runLoop()
    // exits on running == false without popping .shutdown from the mailbox.
    const stopper = try std.Thread.spawn(.{}, RenderThread.stop, .{&rt});
    while (true) {
        if (!rt.running.load(.acquire)) {
            rt.mailbox.mutex.lockUncancelable(global.io());
            const queued = rt.mailbox.len;
            rt.mailbox.mutex.unlock(global.io());
            if (queued > 0) break;
        }
        std.atomic.spinLoopHint();
    }
    ctx.release_first_draw.notify();
    stopper.join();

    // stop() must have drained the stale .shutdown and reset generation state.
    try std.testing.expect(rt.mailbox.pop() == null);
    try std.testing.expect(!rt.frame_requested.load(.acquire));
    try std.testing.expectEqual(std.math.maxInt(u64), rt.last_generation);
    try std.testing.expectEqual(std.math.maxInt(u64), rt.last_cursor_generation);

    // start() must also tolerate any stale .shutdown left before restart.
    rt.mailbox.push(.shutdown);
    try rt.start();
    rt.requestFrame();
    ctx.second_draw_done.wait();

    try std.testing.expect(rt.running.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), ctx.calls.load(.acquire));
    rt.stop();
}

test "Wakeup waitTimeout returns false on expiry and true on notify" {
    var wakeup = Wakeup{};

    try std.testing.expect(!wakeup.waitTimeout(2 * std.time.ns_per_ms));

    wakeup.notify();
    try std.testing.expect(wakeup.waitTimeout(100 * std.time.ns_per_ms));
}

test "FpsTracker tracks rolling 1s FPS, smoothed frame time, and idle reset" {
    var tracker = FpsTracker{};
    const step_ns: u64 = std.time.ns_per_s / 60;
    var now_ns: u64 = 1_000_000_000;

    var last = FpsTracker.Sample{ .fps = 0, .frame_time_us = 0 };
    for (0..65) |_| {
        last = tracker.recordFrame(now_ns, 2_000 * std.time.ns_per_us);
        now_ns += step_ns;
    }

    try std.testing.expect(last.fps >= 59 and last.fps <= 61);
    try std.testing.expectEqual(@as(u32, 2_000), last.frame_time_us);

    // EMA smoothing moves 25% toward a new frame duration.
    const next = tracker.recordFrame(now_ns, 1_000 * std.time.ns_per_us);
    try std.testing.expectEqual(@as(u32, 1_750), next.frame_time_us);

    // After >1.5s idle, the next frame resets the rolling window cleanly.
    const after_idle_ns = now_ns + FpsTracker.idle_decay_ns + 1;
    const resumed = tracker.recordFrame(after_idle_ns, 500 * std.time.ns_per_us);
    try std.testing.expectEqual(@as(u32, 1), resumed.fps);
    try std.testing.expectEqual(@as(u32, 500), resumed.frame_time_us);
}

test "RenderThread pacingDelayNs and idle decay" {
    try std.testing.expectEqual(@as(u64, 0), RenderThread.pacingDelayNs(100, 50, 0));
    try std.testing.expectEqual(@as(u64, 0), RenderThread.pacingDelayNs(100, 0, 60));

    const min_interval_30 = std.time.ns_per_s / 30;
    try std.testing.expectEqual(
        min_interval_30 - 10_000_000,
        RenderThread.pacingDelayNs(1_010_000_000, 1_000_000_000, 30),
    );
    try std.testing.expectEqual(
        @as(u64, 0),
        RenderThread.pacingDelayNs(1_000_000_000 + min_interval_30, 1_000_000_000, 30),
    );

    var dummy: u32 = 0;
    const ptr: *anyopaque = @ptrCast(&dummy);
    var rt = RenderThread.init(ptr, ptr, ptr);

    const t0: u64 = 10 * std.time.ns_per_s;
    for (0..32) |i| {
        const ts = t0 + i * (std.time.ns_per_s / 30);
        rt.recordPresentedFrame(ts, 1_200 * std.time.ns_per_us);
    }
    const last_ts = t0 + 31 * (std.time.ns_per_s / 30);
    try std.testing.expect(rt.currentFpsAt(last_ts + 50 * std.time.ns_per_ms) >= 29);
    try std.testing.expectEqual(@as(u32, 1_200), rt.frameTimeUsAt(last_ts + 50 * std.time.ns_per_ms));

    // Decays to 0 after >1.5s without a presented frame.
    const expired_ts = last_ts + FpsTracker.idle_decay_ns + 1;
    try std.testing.expectEqual(@as(u32, 0), rt.currentFpsAt(expired_ts));
    try std.testing.expectEqual(@as(u32, 0), rt.frameTimeUsAt(expired_ts));
}

test "RenderThread paces frames under fps_limit without dropping final dirty frame" {
    const State = struct {
        target_generation: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        presented_generation: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        presents: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

        fn present(userdata: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            const target = self.target_generation.load(.acquire);
            if (target == self.presented_generation.load(.acquire)) return false;
            self.presented_generation.store(target, .release);
            _ = self.presents.fetchAdd(1, .acq_rel);
            return true;
        }
    };

    var dummy: u32 = 0;
    const ptr: *anyopaque = @ptrCast(&dummy);
    var rt = RenderThread.init(ptr, ptr, ptr);
    var state = State{};
    rt.test_present_fn = State.present;
    rt.test_present_userdata = &state;
    rt.size = .{ .width = 640, .height = 480 };
    rt.setFpsLimit(20); // 50ms minimum interval

    try rt.start();
    defer rt.stop();

    const min_interval_ns: u64 = std.time.ns_per_s / 20;
    const burst_start_ns = monotonicNs();

    // Ensure the first frame lands before the burst so at least two paced
    // presents occur even if the scheduler briefly delays thread startup.
    state.target_generation.store(1, .release);
    rt.requestFrame();
    const first_deadline_ns = monotonicNs() + 500 * std.time.ns_per_ms;
    while (state.presented_generation.load(.acquire) < 1 and monotonicNs() < first_deadline_ns) {
        std.Io.Clock.Duration.sleep(.{
            .raw = .{ .nanoseconds = 1 * std.time.ns_per_ms },
            .clock = .awake,
        }, global.io()) catch {};
    }

    // Burst 49 more dirty frame generations rapidly; pacing should coalesce
    // intermediate generations while guaranteeing the final generation (50) lands.
    for (2..51) |gen| {
        state.target_generation.store(@intCast(gen), .release);
        rt.requestFrame();
        std.Io.Clock.Duration.sleep(.{
            .raw = .{ .nanoseconds = 1 * std.time.ns_per_ms },
            .clock = .awake,
        }, global.io()) catch {};
    }

    // Wait up to 500ms for the trailing paced frame to land.
    const deadline_ns = monotonicNs() + 500 * std.time.ns_per_ms;
    while (state.presented_generation.load(.acquire) < 50 and monotonicNs() < deadline_ns) {
        std.Io.Clock.Duration.sleep(.{
            .raw = .{ .nanoseconds = 5 * std.time.ns_per_ms },
            .clock = .awake,
        }, global.io()) catch {};
    }
    const total_span_ns = monotonicNs() -| burst_start_ns;

    try std.testing.expectEqual(@as(u32, 50), state.presented_generation.load(.acquire));
    const presents = state.presents.load(.acquire);
    const max_expected: u32 = @max(
        @as(u32, 10),
        @as(u32, @intCast(total_span_ns / min_interval_ns)) + 3,
    );
    try std.testing.expect(presents >= 2);
    try std.testing.expect(presents <= max_expected);
    try std.testing.expect(presents < 40);
    try std.testing.expect(rt.currentFps() > 0);
}

test "RenderThread paces from draw start so cadence is max(min_interval, draw_duration)" {
    // Unit check: a 50%-budget draw leaves 50% of the frame interval to sleep, not 100%.
    {
        var dummy: u32 = 0;
        const ptr: *anyopaque = @ptrCast(&dummy);
        var rt = RenderThread.init(ptr, ptr, ptr);
        const min_interval_ns: u64 = std.time.ns_per_s / 25; // 40ms
        const draw_duration_ns: u64 = min_interval_ns / 2; // 20ms
        const draw_start_ns: u64 = 10 * std.time.ns_per_s;
        const draw_end_ns: u64 = draw_start_ns + draw_duration_ns;

        rt.recordPresentedFrame(draw_end_ns, draw_duration_ns);
        try std.testing.expectEqual(draw_start_ns, rt.last_draw_start_ns);
        try std.testing.expectEqual(draw_end_ns, rt.fps_tracker.last_present_ns);
        try std.testing.expectEqual(
            min_interval_ns - draw_duration_ns,
            RenderThread.pacingDelayNs(draw_end_ns, rt.last_draw_start_ns, 25),
        );

        // Over-budget draw (125% of interval) yields zero extra pacing delay.
        const slow_start_ns = draw_end_ns + min_interval_ns;
        const slow_duration_ns = min_interval_ns + min_interval_ns / 4;
        const slow_end_ns = slow_start_ns + slow_duration_ns;
        rt.recordPresentedFrame(slow_end_ns, slow_duration_ns);
        try std.testing.expectEqual(
            @as(u64, 0),
            RenderThread.pacingDelayNs(slow_end_ns, rt.last_draw_start_ns, 25),
        );
    }

    // Live render-thread check: 10 FPS cap (100ms interval) with 60ms draw.
    // 4 presents span 3 intervals (~300ms); pacing from draw_end would take
    // >= 300ms + total_draw_ns (~480ms nominal) regardless of VM timer jitter.
    const State = struct {
        rt: *RenderThread,
        presents: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        starts_ns: [4]u64 = @splat(0),
        draw_durations_ns: [4]u64 = @splat(0),

        fn present(userdata: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            const idx = self.presents.load(.acquire);
            if (idx >= self.starts_ns.len) return false;
            const start_ns = monotonicNs();
            self.starts_ns[idx] = start_ns;
            std.Io.Clock.Duration.sleep(.{
                .raw = .{ .nanoseconds = 60 * std.time.ns_per_ms },
                .clock = .awake,
            }, global.io()) catch {};
            const end_ns = monotonicNs();
            self.draw_durations_ns[idx] = end_ns -| start_ns;
            const next = idx + 1;
            self.presents.store(next, .release);
            if (next < self.starts_ns.len) {
                self.rt.requestFrame();
            }
            return true;
        }
    };

    var dummy: u32 = 0;
    const ptr: *anyopaque = @ptrCast(&dummy);
    var rt = RenderThread.init(ptr, ptr, ptr);
    var state = State{ .rt = &rt };
    rt.test_present_fn = State.present;
    rt.test_present_userdata = &state;
    rt.size = .{ .width = 640, .height = 480 };
    rt.setFpsLimit(10); // 100ms minimum interval

    try rt.start();
    defer rt.stop();
    rt.requestFrame();

    const deadline_ns = monotonicNs() + 2_000 * std.time.ns_per_ms;
    while (state.presents.load(.acquire) < 4 and monotonicNs() < deadline_ns) {
        std.Io.Clock.Duration.sleep(.{
            .raw = .{ .nanoseconds = 5 * std.time.ns_per_ms },
            .clock = .awake,
        }, global.io()) catch {};
    }

    try std.testing.expectEqual(@as(u32, 4), state.presents.load(.acquire));
    const span_ns = state.starts_ns[3] -| state.starts_ns[0];
    var total_draw_ns: u64 = 0;
    for (state.draw_durations_ns[0..3]) |dur| {
        total_draw_ns += dur;
    }
    // 3 intervals * 100ms = 300ms. Must still be paced (>=270ms) and must NOT
    // drift to 3 * 100ms + total_draw_ns (which pacing from draw_end produces).
    const max_span_ns = (3 * 100 * std.time.ns_per_ms) + total_draw_ns - 60 * std.time.ns_per_ms;
    try std.testing.expect(span_ns >= 270 * std.time.ns_per_ms);
    try std.testing.expect(span_ns < max_span_ns);
}
