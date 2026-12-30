//! Shared VM execution logic for run and start commands.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const Config = @import("Config.zig");
const checkpoint = @import("checkpoint.zig");
const console_exec = @import("console_exec.zig");
const ctl = @import("ctl.zig");
const global = @import("../global.zig");
const KittyDisplay = @import("kitty_display.zig");
const KittyInput = @import("kitty_input.zig");
const config_mapping = @import("machine_config.zig");
const machine = @import("../machine/main.zig");
const net_compat = @import("../compat/net.zig");
const qga_mod = @import("../agent/qga.zig");
const shell = @import("shell.zig");
const virtio_gpu_scanout = @import("../virtio/gpu.zig");
const mininat = @import("../net/mininat.zig");
const os = @import("../os/main.zig");

const log = std.log.scoped(.cli);
const input_stack_size_bytes: usize = 1024 * 1024;
const kitty_sequence_timeout_ms: i32 = 25;

/// zig 0.16 removed std.Thread.sleep in favor of the Io.Clock
/// abstraction; thin wrapper for these debug-hook sleeps.
fn sleepNs(ns: u64) void {
    std.Io.Clock.Duration.sleep(.{
        .raw = .{ .nanoseconds = @intCast(ns) },
        .clock = .awake,
    }, global.io()) catch {};
}

pub fn run(alloc: Allocator, config: *const Config) !void {
    // A guest reboot (PSCI SYSTEM_RESET) tears the machine down and starts a
    // fresh one from the same configuration, like power-cycling hardware.
    var current = config.*;
    while (true) {
        try runWithReadyMarker(alloc, &current, null);
        if (!last_run_requested_reset) return;
        if (current.restore_path != null) return;
        // Debug: BOBRVM_EJECT_DISK2_ON_RESET=1 drops the second disk at the
        // first reboot, like pulling the install media out.
        if (current.disk2_path != null and std.c.getenv("BOBRVM_EJECT_DISK2_ON_RESET") != null) {
            log.info("ejecting --disk2 after reset", .{});
            current.disk2_path = null;
        }
        log.info("guest requested a reset: rebooting", .{});
    }
}

/// Whether the most recent `runWithReadyMarker` ended with a guest reset.
var last_run_requested_reset: bool = false;

pub fn lastRunRequestedReset() bool {
    return last_run_requested_reset;
}

pub const RunOptions = struct {
    ready_marker: ?[]const u8 = null,
    control_socket_path: ?[]const u8 = null,
    vm_id: ?[]const u8 = null,
    snapshots_dir: ?[]const u8 = null,
    console_to_stderr: bool = false,
};

/// Run a VM and optionally publish a host-only marker after restore. MCP uses
/// the marker to keep commands out of the guest console until restore is done.
pub fn runWithReadyMarker(
    alloc: Allocator,
    config: *const Config,
    ready_marker: ?[]const u8,
) !void {
    return runWithOptions(alloc, config, .{ .ready_marker = ready_marker });
}

/// Run a VM with optional host readiness marker and Unix control socket.
pub fn runWithOptions(
    alloc: Allocator,
    config: *const Config,
    options: RunOptions,
) !void {
    last_run_requested_reset = false;
    const ready_marker = options.ready_marker;
    global.state.init();
    defer global.state.deinit();

    const allocation_benchmark = std.c.getenv("BOBRVM_BENCHMARK_ALLOCATIONS") != null;
    const startup_benchmark = allocation_benchmark or
        std.c.getenv("BOBRVM_BENCHMARK_STARTUP") != null;
    var allocation_counter = AllocationCounter.init(alloc);
    const machine_alloc = if (allocation_benchmark) allocation_counter.allocator() else alloc;

    var directory_state: ?[]u8 = null;
    defer if (directory_state) |path| alloc.free(path);
    if (config.restore_path) |path| {
        if (isDirectory(path)) {
            directory_state = try @import("../machine/snapshot_directory.zig").restore(
                alloc,
                path,
                .{
                    .disks = .{
                        if (config.disk_read_only) null else config.disk_path,
                        if (config.disk2_read_only) null else config.disk2_path,
                    },
                    .ram_bytes = config.memory_mb * 1024 * 1024,
                    .vcpu_count = config.vcpu_count,
                    .block_present = .{ config.disk_path != null, config.disk2_path != null },
                    .gpu_present = config.enable_gpu,
                },
            );
        }
    }

    // Must outlive the machine: MachineConfig.forwards borrows this array.
    var forwards_buf: [Config.MAX_FORWARDS]mininat.Forward = undefined;
    for (config.forwards[0..config.forward_count], 0..) |f, i| {
        forwards_buf[i] = .{ .host_port = f.host_port, .guest_port = f.guest_port };
    }

    var machine_config = config_mapping.base(config);
    machine_config.enable_gpu = config.enable_gpu;
    machine_config.enable_virgl = config.enable_virgl;
    machine_config.enable_ramfb = config.enable_ramfb;
    machine_config.storage_nvme = config.enable_nvme;
    machine_config.enable_usb = config.enable_usb;
    machine_config.disk2_optical = config.disk2_optical;
    machine_config.isolate_host = config.isolate_host;
    machine_config.enable_snd = config.enable_snd;
    machine_config.forwards = forwards_buf[0..config.forward_count];
    machine_config.docker_socket_path = config.docker_socket_path;
    machine_config.restore_path = directory_state orelse config.restore_path;
    machine_config.display_width = config.display_width;
    machine_config.display_height = config.display_height;
    machine_config.gpu_memory_bytes = config.gpu_memory_mb * 1024 * 1024;

    log.info("creating VM: {}MB RAM, {} vCPUs", .{
        config.memory_mb,
        config.vcpu_count,
    });

    if (config.firmware_path) |p| log.info("firmware: {s}", .{p});
    if (config.disk_path) |p| {
        log.info("disk: {s}{s}", .{ p, if (config.disk_read_only) " (read-only)" else "" });
    }
    if (config.disk2_path) |p| {
        log.info("disk2: {s}{s}", .{ p, if (config.disk2_read_only) " (read-only)" else "" });
    }
    if (config.kernel_path) |p| log.info("kernel: {s}", .{p});

    const hw = machine.Machine.init(machine_alloc, machine_config) catch |err| {
        log.err("failed to create machine: {}", .{err});
        return err;
    };
    defer hw.deinit();
    defer frame_machine = null;

    const stderr_logging_saved = global.state.logging.stderr;
    defer global.state.logging.stderr = stderr_logging_saved;
    if (config.kitty_display) global.state.logging.stderr = false;

    registerMachineForCleanup(hw);
    defer unregisterMachineForCleanup();
    suspend_target = config.suspend_path;
    defer suspend_target = null;

    // Detached runners have no console for Ctrl-B z; SIGUSR1 requests
    // the same suspend-and-quit. The handler only sets a flag — this
    // watcher does the heavy lifting and is joined before hw dies.
    var suspend_watcher_stop = std.atomic.Value(bool).init(false);
    var suspend_watcher: ?std.Thread = null;
    defer if (suspend_watcher) |thread| {
        suspend_watcher_stop.store(true, .release);
        thread.join();
    };
    if (config.suspend_path) |path| {
        os.signal.registerSuspendRequest();
        suspend_watcher = std.Thread.spawn(
            .{},
            suspendWatcher,
            .{ hw, path, &suspend_watcher_stop },
        ) catch null;
    }

    var console_output_target: ConsoleOutputTarget = .{
        .show = !config.kitty_display,
        .fd = if (options.console_to_stderr) std.posix.STDERR_FILENO else std.posix.STDOUT_FILENO,
    };
    hw.setConsoleOutput(consoleOutput, &console_output_target);

    var kitty_display: ?KittyDisplay = null;
    var kitty_signal_cleanup = false;
    defer if (kitty_signal_cleanup) kitty_terminal_active.store(false, .release);
    defer if (kitty_display) |*display| display.deinit();
    if (config.kitty_display) {
        kitty_display = KittyDisplay.init(alloc, hw);
        hw.setFrameReadbackRequired(true);
        try kitty_display.?.start();
        kitty_terminal_active.store(true, .release);
        kitty_signal_cleanup = true;
        hw.setFrameCallback(KittyDisplay.frameReady, &kitty_display.?);
        log.info("Ghostty display attached (Ctrl-] to quit)", .{});
    }

    // Debug: dump scanout frames when BOBRVM_DUMP_FRAMES=<dir> is set.
    if (config.enable_gpu and !config.kitty_display) {
        if (std.c.getenv("BOBRVM_DUMP_FRAMES")) |dir| {
            frame_dump_dir = std.mem.span(dir);
            frame_machine = hw;
            hw.setFrameReadbackRequired(true);
            hw.setFrameCallback(frameDump, null);
            // Also snapshot the latest scanout every two seconds so a
            // screen that stops updating is still captured once.
            if (!frame_dump_thread_spawned) {
                const t = std.Thread.spawn(.{}, frameDumpLoop, .{}) catch null;
                if (t) |thread| thread.detach();
                frame_dump_thread_spawned = true;
            }
        }

        // Debug: scripted key presses, "delay_s:keycode,..." with evdev
        // codes (28 = Enter), each delay relative to the previous key. Lets
        // a headless run drive a guest UI such as Windows Setup.
        if (std.c.getenv("BOBRVM_KEY_SCRIPT")) |script| {
            const t = std.Thread.spawn(.{}, keyScriptLoop, .{ hw, std.mem.span(script) }) catch null;
            if (t) |thread| thread.detach();
        }

        // Debug: interactive input injection from a named pipe. Each line is
        // a list of tokens: "28" taps Enter, "d56 15 u56" holds Alt around
        // Tab, "w500" waits 500 ms, "m400:300 b272" clicks at (400,300),
        // "g" dumps GIC state, "D<path>" dumps RAM. Survives guest reboots
        // via input_target.
        if (std.c.getenv("BOBRVM_KEY_FIFO")) |path| {
            if (!key_fifo_thread_spawned) {
                key_fifo_thread_spawned = true;
                const t = std.Thread.spawn(.{}, keyFifoLoop, .{std.mem.span(path)}) catch null;
                if (t) |thread| thread.detach();
            }
        }

        // Debug: periodically inject synthetic key presses so guest-side
        // virtio-input delivery can be verified headlessly.
        if (std.c.getenv("BOBRVM_TEST_KEYS") != null) {
            const t = std.Thread.spawn(.{}, testKeyLoop, .{hw}) catch null;
            if (t) |thread| thread.detach();
        }

        // Debug: request a live guest display resize after a delay
        // (BOBRVM_TEST_RESIZE=WxH:delay_s), for verifying the resolution
        // hotplug path headlessly (combine with BOBRVM_DUMP_FRAMES — the
        // dumped frame filenames carry the scanout dimensions).
        if (std.c.getenv("BOBRVM_TEST_RESIZE")) |spec_ptr| {
            if (parseResizeSpec(std.mem.span(spec_ptr))) |spec| {
                const t = std.Thread.spawn(.{}, testResizeLoop, .{ hw, spec }) catch null;
                if (t) |thread| thread.detach();
            } else {
                log.warn("BOBRVM_TEST_RESIZE: expected WxH:delay_s, got '{s}'", .{std.mem.span(spec_ptr)});
            }
        }

        // Debug: type BOBRVM_TEST_TYPE on the virtio keyboard after
        // BOBRVM_TEST_TYPE_DELAY seconds (default 120), for verifying
        // the GUI shell path (VT keyboard -> tty1 getty) headlessly.
        if (std.c.getenv("BOBRVM_TEST_TYPE")) |text_ptr| {
            const text = std.mem.span(text_ptr);
            const delay_s: u64 = if (std.c.getenv("BOBRVM_TEST_TYPE_DELAY")) |d|
                std.fmt.parseInt(u64, std.mem.span(d), 10) catch 120
            else
                120;
            const t = std.Thread.spawn(.{}, testTypeLoop, .{ hw, text, delay_s }) catch null;
            if (t) |thread| thread.detach();
        }
    }

    if (startup_benchmark) {
        log.info("benchmarking VM startup through vCPU setup", .{});
        try hw.benchmarkStartupSync();
        if (allocation_benchmark) {
            log.info("startup allocations: {} calls, {} bytes", .{
                allocation_counter.allocations,
                allocation_counter.allocated_bytes,
            });
        }
        return;
    }

    // Debug: exercise the qemu-guest-agent channel after a delay
    // (BOBRVM_TEST_QGA=delay_s): sync + ping + interface query; parsed
    // responses appear in the qga log scope.
    if (std.c.getenv("BOBRVM_TEST_QGA")) |delay_ptr| {
        if (std.fmt.parseInt(u64, std.mem.span(delay_ptr), 10)) |delay_s| {
            const t = std.Thread.spawn(.{}, testQgaLoop, .{ hw, delay_s }) catch null;
            if (t) |thread| thread.detach();
        } else |_| {}
    }

    // Debug: take a live snapshot after a delay, VM keeps running
    // (BOBRVM_TEST_SNAPSHOT=delay_s:dir). Revert with --restore <dir>.
    if (std.c.getenv("BOBRVM_TEST_SNAPSHOT")) |spec_ptr| {
        const spec = std.mem.span(spec_ptr);
        if (std.mem.indexOfScalar(u8, spec, ':')) |colon| blk: {
            const delay_s = std.fmt.parseInt(u64, spec[0..colon], 10) catch break :blk;
            const t = std.Thread.spawn(.{}, testSnapshotLoop, .{ hw, delay_s, spec[colon + 1 ..] }) catch null;
            if (t) |thread| thread.detach();
        }
    }

    // Debug: suspend to disk after a delay and shut down
    // (BOBRVM_TEST_SUSPEND=delay_s:path). Restore with --restore <path>.
    if (std.c.getenv("BOBRVM_TEST_SUSPEND")) |spec_ptr| {
        const spec = std.mem.span(spec_ptr);
        if (std.mem.indexOfScalar(u8, spec, ':')) |colon| blk: {
            const delay_s = std.fmt.parseInt(u64, spec[0..colon], 10) catch break :blk;
            const t = std.Thread.spawn(.{}, testSuspendLoop, .{ hw, delay_s, spec[colon + 1 ..] }) catch null;
            if (t) |thread| thread.detach();
        }
    }

    // Debug: pause the machine after a delay, resume after a duration
    // (BOBRVM_TEST_PAUSE=delay_s:duration_s) — verifies real pause/resume
    // headlessly (guest execution provably freezes, then continues).
    if (std.c.getenv("BOBRVM_TEST_PAUSE")) |spec_ptr| {
        const spec = std.mem.span(spec_ptr);
        if (std.mem.indexOfScalar(u8, spec, ':')) |colon| blk: {
            const delay_s = std.fmt.parseInt(u64, spec[0..colon], 10) catch break :blk;
            const duration_s = std.fmt.parseInt(u64, spec[colon + 1 ..], 10) catch break :blk;
            const t = std.Thread.spawn(.{}, testPauseLoop, .{ hw, delay_s, duration_s }) catch null;
            if (t) |thread| thread.detach();
        }
    }

    // Interactive console: raw mode so keystrokes (including Ctrl-C) go to
    // the guest. Ctrl-] detaches; Ctrl-B prefixes host management commands.
    const stdin_fd = std.posix.STDIN_FILENO;
    const stdin_is_tty = std.c.isatty(stdin_fd) != 0;
    if (stdin_is_tty) {
        if (std.posix.tcgetattr(stdin_fd)) |t| {
            saved_termios = t;
            var raw = t;
            raw.lflag.ICANON = false;
            raw.lflag.ECHO = false;
            raw.lflag.ISIG = false;
            raw.lflag.IEXTEN = false;
            raw.iflag.ICRNL = false;
            raw.iflag.IXON = false;
            std.posix.tcsetattr(stdin_fd, .NOW, raw) catch {};
            log.info("console attached (Ctrl-] to quit, Ctrl-B ? for host commands)", .{});
        } else |_| {}
    }
    defer restoreTermios();

    // One stdin reader per process: a guest reboot re-creates the machine,
    // and the reader picks the current one up through `input_target`.
    input_target.store(hw, .release);
    defer input_target.store(null, .release);
    if (!input_thread_spawned) {
        const input_thread = std.Thread.spawn(
            .{ .stack_size = input_stack_size_bytes },
            inputLoop,
            .{ stdin_is_tty, config.kitty_display },
        ) catch |err| blk: {
            log.warn("failed to start console input thread: {}", .{err});
            break :blk null;
        };
        if (input_thread) |t| {
            t.detach();
            input_thread_spawned = true;
        }
    }

    const ready_fd: std.posix.fd_t = if (options.console_to_stderr)
        std.posix.STDERR_FILENO
    else
        std.posix.STDOUT_FILENO;
    const ready_thread: ?std.Thread = if (ready_marker) |marker|
        try std.Thread.spawn(.{}, readyNotifier, .{ hw, marker, ready_fd })
    else
        null;
    defer if (ready_thread) |thread| thread.join();

    // First-boot provisioning: run the project's provision steps over
    // the console once, on a cold boot only (a warm restore already
    // carries the provisioned state). Runs on a side thread because
    // startSync blocks; consoleOutput tees the guest console into the
    // session so marker detection works alongside the live console.
    var provision_session: console_exec.Session = undefined;
    var provision_thread: ?std.Thread = null;
    defer if (provision_thread) |thread| {
        thread.join();
        provision_active.store(false, .release);
        provision_session.deinit();
    };
    if (config.restore_path == null and config.provision_steps.len > 0) {
        provision_session = console_exec.Session.init(alloc, hw);
        active_provision_session = &provision_session;
        provision_active.store(true, .release);
        provision_thread = std.Thread.spawn(
            .{ .stack_size = input_stack_size_bytes },
            console_exec.provision,
            .{ &provision_session, config.provision_steps },
        ) catch null;
    }

    var control_server: ?*ControlServer = null;
    defer if (control_server) |srv| srv.deinit();
    if (resolveControlSocketPath(alloc, config, options)) |sock_path| {
        defer alloc.free(sock_path);
        hw.setFrameReadbackRequired(true);
        control_server = ControlServer.start(alloc, hw, config, options, sock_path) catch |err| blk: {
            log.warn("control socket {s} unavailable: {}", .{ sock_path, err });
            break :blk null;
        };
    }

    log.info("starting VM...", .{});
    hw.startSync() catch |err| {
        log.err("failed to start VM: {}", .{err});
        return err;
    };

    last_run_requested_reset = hw.resetRequested();
    log.info("VM stopped", .{});
}

fn readyNotifier(hw: *machine.Machine, marker: []const u8, fd: std.posix.fd_t) void {
    if (!hw.waitUntilRunning(30 * std.time.ns_per_s)) return;
    _ = std.c.write(fd, marker.ptr, marker.len);
}

/// Console tee target for provisioning (see provisionLoop). Guarded by
/// provision_active so consoleOutput only touches it while live.
var active_provision_session: ?*console_exec.Session = null;
var provision_active = std.atomic.Value(bool).init(false);
/// Console tee target for live control-socket console_exec fallback.
/// ctl_console_lock serializes attach/detach with consoleOutput so a
/// stack-local Session cannot be destroyed while vCPU consoleOutput is
/// inside Session.sink().
var ctl_console_lock: std.Io.Mutex = .init;
var active_ctl_console_session: ?*console_exec.Session = null;
var ctl_console_active = std.atomic.Value(bool).init(false);

var saved_termios: ?std.posix.termios = null;
var frame_dump_dir: ?[]const u8 = null;
var frame_machine: ?*machine.Machine = null;
var frame_count: u32 = 0;

const AllocationCounter = struct {
    backing: Allocator,
    allocations: usize = 0,
    allocated_bytes: usize = 0,

    fn init(backing: Allocator) AllocationCounter {
        return .{ .backing = backing };
    }

    fn allocator(self: *AllocationCounter) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *AllocationCounter = @ptrCast(@alignCast(ctx));
        const memory = self.backing.rawAlloc(len, alignment, ra) orelse return null;
        self.allocations += 1;
        self.allocated_bytes += len;
        return memory;
    }

    fn resize(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ra: usize,
    ) bool {
        const self: *AllocationCounter = @ptrCast(@alignCast(ctx));
        if (!self.backing.rawResize(memory, alignment, new_len, ra)) return false;
        if (new_len > memory.len) self.allocated_bytes += new_len - memory.len;
        return true;
    }

    fn remap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ra: usize,
    ) ?[*]u8 {
        const self: *AllocationCounter = @ptrCast(@alignCast(ctx));
        const result = self.backing.rawRemap(memory, alignment, new_len, ra) orelse return null;
        if (new_len > memory.len) self.allocated_bytes += new_len - memory.len;
        return result;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *AllocationCounter = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ra);
    }
};

/// Inject 'a' key presses every second (BOBRVM_TEST_KEYS debug hook).
fn keyScriptLoop(hw: *machine.Machine, script: []const u8) void {
    var entries = std.mem.splitScalar(u8, script, ',');
    while (entries.next()) |entry| {
        const sep = std.mem.indexOfScalar(u8, entry, ':') orelse continue;
        const delay_s = std.fmt.parseInt(u64, entry[0..sep], 10) catch continue;
        const keycode = std.fmt.parseInt(u16, entry[sep + 1 ..], 10) catch continue;
        sleepNs(delay_s * std.time.ns_per_s);
        log.info("key script: pressing keycode {}", .{keycode});
        hw.injectKey(keycode, true);
        sleepNs(60 * std.time.ns_per_ms);
        hw.injectKey(keycode, false);
    }
}

var key_fifo_thread_spawned: bool = false;

/// Read key commands from the BOBRVM_KEY_FIFO pipe, reopening it whenever
/// the writer closes.
fn keyFifoLoop(path: []const u8) void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= path_buf.len) return;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const path_z: [*:0]const u8 = path_buf[0..path.len :0];

    var line: [512]u8 = undefined;
    while (true) {
        const fd = std.c.open(path_z, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
        if (fd < 0) {
            sleepNs(std.time.ns_per_s);
            continue;
        }
        defer _ = std.c.close(fd);
        var len: usize = 0;
        while (true) {
            var byte: [1]u8 = undefined;
            const n = std.c.read(fd, &byte, 1);
            if (n <= 0) break;
            if (byte[0] == '\n') {
                runKeyLine(line[0..len]);
                len = 0;
                continue;
            }
            if (len < line.len) {
                line[len] = byte[0];
                len += 1;
            }
        }
        if (len > 0) runKeyLine(line[0..len]);
    }
}

fn runKeyLine(text: []const u8) void {
    // "t <text>" types the rest of the line (US layout).
    if (std.mem.startsWith(u8, text, "t ")) {
        const hw = input_target.load(.acquire) orelse return;
        typeText(hw, text[2..]);
        return;
    }
    var tokens = std.mem.tokenizeAny(u8, text, " ,\t\r");
    while (tokens.next()) |tok| {
        const hw = input_target.load(.acquire) orelse return;
        switch (tok[0]) {
            'g' => hw.dumpGicState(),
            'D' => hw.dumpRam(tok[1..]),
            'm' => {
                // m<x>:<y> moves the absolute pointer.
                const sep = std.mem.indexOfScalar(u8, tok, ':') orelse continue;
                const x = std.fmt.parseInt(i32, tok[1..sep], 10) catch continue;
                const y = std.fmt.parseInt(i32, tok[sep + 1 ..], 10) catch continue;
                hw.injectMousePosition(x, y);
                sleepNs(60 * std.time.ns_per_ms);
            },
            'b' => {
                // b<n> clicks evdev button n (272 = BTN_LEFT).
                const button = std.fmt.parseInt(u16, tok[1..], 10) catch continue;
                hw.injectMouseButton(button, true);
                sleepNs(60 * std.time.ns_per_ms);
                hw.injectMouseButton(button, false);
                sleepNs(60 * std.time.ns_per_ms);
            },
            'w' => {
                const ms = std.fmt.parseInt(u64, tok[1..], 10) catch continue;
                sleepNs(ms * std.time.ns_per_ms);
            },
            'd', 'u' => {
                const keycode = std.fmt.parseInt(u16, tok[1..], 10) catch continue;
                log.info("key fifo: {s} keycode {}", .{ if (tok[0] == 'd') "press" else "release", keycode });
                hw.injectKey(keycode, tok[0] == 'd');
                sleepNs(60 * std.time.ns_per_ms);
            },
            else => {
                const keycode = std.fmt.parseInt(u16, tok, 10) catch continue;
                log.info("key fifo: tap keycode {}", .{keycode});
                hw.injectKey(keycode, true);
                sleepNs(60 * std.time.ns_per_ms);
                hw.injectKey(keycode, false);
                sleepNs(60 * std.time.ns_per_ms);
            },
        }
    }
}

/// Type ASCII text with the US layout, holding Shift for capitals and
/// shifted punctuation.
fn typeText(hw: *machine.Machine, text: []const u8) void {
    const shift: u16 = 42;
    for (text) |char| {
        var shifted = false;
        var lower = char;
        if (std.ascii.isUpper(char)) {
            shifted = true;
            lower = std.ascii.toLower(char);
        } else if (std.mem.indexOfScalar(u8, "!@#$%^&*()", char)) |index| {
            shifted = true;
            lower = "1234567890"[index];
        } else if (std.mem.indexOfScalar(u8, "_+:\"<>?{}|~", char)) |index| {
            shifted = true;
            lower = "-=;',./[]\\`"[index];
        }
        const keycode = asciiToEvdev(lower);
        if (keycode == 0) continue;
        if (shifted) hw.injectKey(shift, true);
        hw.injectKey(keycode, true);
        sleepNs(40 * std.time.ns_per_ms);
        hw.injectKey(keycode, false);
        if (shifted) hw.injectKey(shift, false);
        sleepNs(40 * std.time.ns_per_ms);
    }
}

fn testKeyLoop(hw: *machine.Machine) void {
    sleepNs(15 * std.time.ns_per_s);
    var i: u32 = 0;
    while (i < 600) : (i += 1) {
        hw.injectKey(30, true); // KEY_A
        sleepNs(50 * std.time.ns_per_ms);
        hw.injectKey(30, false);
        sleepNs(1 * std.time.ns_per_s);
    }
}

/// Map an ASCII character to an evdev keycode (unshifted keys only).
fn asciiToEvdev(char: u8) u16 {
    return KittyInput.evdevForCodepoint(char);
}

/// Exercise the guest-agent channel (BOBRVM_TEST_QGA debug hook).
fn testQgaLoop(hw: *machine.Machine, delay_s: u64) void {
    sleepNs(delay_s * std.time.ns_per_s);
    log.info("probing guest agent (sync+ping+interfaces)", .{});
    hw.pingGuestAgent();
    hw.queryGuestIps();
}

fn isDirectory(path: []const u8) bool {
    const directory = std.Io.Dir.cwd().openDir(global.io(), path, .{}) catch return false;
    directory.close(global.io());
    return true;
}

/// Take a live snapshot; VM keeps running (BOBRVM_TEST_SNAPSHOT hook).
fn testSnapshotLoop(hw: *machine.Machine, delay_s: u64, dir: []const u8) void {
    sleepNs(delay_s * std.time.ns_per_s);
    log.info("taking snapshot into {s}", .{dir});
    hw.snapshotTo(dir) catch |err| {
        log.err("snapshot failed: {}", .{err});
    };
}

/// Suspend to disk then shut down (BOBRVM_TEST_SUSPEND debug hook).
fn testSuspendLoop(hw: *machine.Machine, delay_s: u64, path: []const u8) void {
    sleepNs(delay_s * std.time.ns_per_s);
    log.info("suspending machine to {s}", .{path});
    saveCheckpoint(hw, path) catch |err| {
        log.err("suspend failed: {}", .{err});
        return;
    };
    hw.requestStop();
}

/// Pause then resume the machine (BOBRVM_TEST_PAUSE debug hook).
fn testPauseLoop(hw: *machine.Machine, delay_s: u64, duration_s: u64) void {
    sleepNs(delay_s * std.time.ns_per_s);
    log.info("pausing machine for {}s", .{duration_s});
    hw.pause();
    sleepNs(duration_s * std.time.ns_per_s);
    log.info("resuming machine", .{});
    hw.unpause();
}

const ResizeSpec = struct {
    width: u32,
    height: u32,
    delay_s: u64,
};

/// Parse "WxH:delay_s" (BOBRVM_TEST_RESIZE debug hook).
fn parseResizeSpec(spec: []const u8) ?ResizeSpec {
    const colon = std.mem.indexOfScalar(u8, spec, ':') orelse return null;
    const x = std.mem.indexOfScalar(u8, spec[0..colon], 'x') orelse return null;
    return .{
        .width = std.fmt.parseInt(u32, spec[0..x], 10) catch return null,
        .height = std.fmt.parseInt(u32, spec[x + 1 .. colon], 10) catch return null,
        .delay_s = std.fmt.parseInt(u64, spec[colon + 1 ..], 10) catch return null,
    };
}

/// Request a guest display resize after a delay (BOBRVM_TEST_RESIZE hook).
fn testResizeLoop(hw: *machine.Machine, spec: ResizeSpec) void {
    sleepNs(spec.delay_s * std.time.ns_per_s);
    log.info("requesting guest display resize to {}x{}", .{ spec.width, spec.height });
    hw.requestDisplayResize(spec.width, spec.height);
    // Storm mode (BOBRVM_TEST_RESIZE_STORM=n:ms): follow with n rapid
    // alternating resizes, mimicking a live window drag, to chase modeset
    // races that a single hotplug never hits.
    const storm = std.c.getenv("BOBRVM_TEST_RESIZE_STORM") orelse return;
    const s = std.mem.span(storm);
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return;
    const n = std.fmt.parseInt(u32, s[0..colon], 10) catch return;
    const gap_ms = std.fmt.parseInt(u64, s[colon + 1 ..], 10) catch return;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        sleepNs(gap_ms * std.time.ns_per_ms);
        // Sweep through varied sizes (grow and shrink, odd heights).
        const w = spec.width -| (i % 5) * 137;
        const h = spec.height -| (i % 7) * 61;
        log.info("storm resize {}/{}: {}x{}", .{ i + 1, n, w, h });
        hw.requestDisplayResize(@max(w, 320), @max(h, 240));
    }
}

/// Type a string on the virtio keyboard (BOBRVM_TEST_TYPE debug hook).
fn testTypeLoop(hw: *machine.Machine, text: []const u8, delay_s: u64) void {
    sleepNs(delay_s * std.time.ns_per_s);
    log.info("typing test string on virtio keyboard", .{});
    for (text) |char| {
        const code = asciiToEvdev(char);
        if (code == 0) continue;
        hw.injectKey(code, true);
        sleepNs(40 * std.time.ns_per_ms);
        hw.injectKey(code, false);
        sleepNs(80 * std.time.ns_per_ms);
    }
}

/// Dump selected scanout frames as raw BGRA for debugging.
var frame_dump_generation: u64 = 0;
var frame_dump_thread_spawned: bool = false;

fn frameDumpLoop() void {
    while (true) {
        std.Io.Clock.Duration.sleep(.{
            .raw = .{ .nanoseconds = 2 * std.time.ns_per_s },
            .clock = .awake,
        }, global.io()) catch {};
        const hw = frame_machine orelse continue;
        const gpu = hw.gpu orelse continue;
        const scan = gpu.lockScanout() orelse continue;
        defer gpu.unlockScanout();
        if (scan.generation == frame_dump_generation) continue;
        frame_dump_generation = scan.generation;
        frame_count += 1;
        writeFrameDump(scan);
    }
}

fn frameDump(_: ?*anyopaque) void {
    const hw = frame_machine orelse return;
    const gpu = hw.gpu orelse return;
    const scan = gpu.scanout() orelse return;

    frame_count += 1;
    // First frames only; the periodic loop captures later changes.
    if (frame_count > 3) return;
    writeFrameDump(scan);
}

fn writeFrameDump(scan: virtio_gpu_scanout.Gpu.ScanoutView) void {
    const dir = frame_dump_dir orelse return;
    var buf: [512]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/frame-{d}-{d}x{d}.bgra", .{
        dir, frame_count, scan.width, scan.height,
    }) catch return;
    const file = std.Io.Dir.cwd().createFile(global.io(), path, .{}) catch return;
    defer file.close(global.io());
    if (scan.width == scan.full_width and scan.height == scan.full_height) {
        file.writePositionalAll(global.io(), scan.data, 0) catch {};
    } else {
        // Sub-rect scanout: extract the visible rows from the full-stride
        // resource so the dump matches the WxH in the filename.
        const stride: usize = @as(usize, scan.full_width) * 4;
        const row_bytes: usize = @as(usize, scan.width) * 4;
        var row: usize = 0;
        while (row < scan.height) : (row += 1) {
            const src_off = (@as(usize, scan.src_y) + row) * stride + @as(usize, scan.src_x) * 4;
            if (src_off + row_bytes > scan.data.len) break;
            file.writePositionalAll(global.io(), scan.data[src_off..][0..row_bytes], row * row_bytes) catch break;
        }
    }
    log.info("dumped frame {} ({}x{})", .{ frame_count, scan.width, scan.height });
}

fn restoreTermios() void {
    if (saved_termios) |t| {
        std.posix.tcsetattr(std.posix.STDIN_FILENO, .NOW, t) catch {};
        saved_termios = null;
    }
}

/// Reads host stdin and forwards it to the guest console. Runs detached;
/// the process exits (and reaps it) when the VM stops.
/// Machine currently receiving console input; null between reboots.
var input_target = std.atomic.Value(?*machine.Machine).init(null);
var input_thread_spawned: bool = false;

fn inputLoop(is_tty: bool, kitty_mouse: bool) void {
    var buf: [1024]u8 = undefined;
    var decoder: KittyInput = .{};
    var host_input: HostInputState = .{};
    while (true) {
        // Bound incomplete CSI input so a truncated mouse or key report does
        // not remain buffered until another event happens to arrive.
        if (kitty_mouse and decoder.hasPending() and
            !stdinReady(kitty_sequence_timeout_ms))
        {
            if (decoder.flushPending()) |bytes| {
                const hw = input_target.load(.acquire) orelse continue;
                if (!routeHostInput(hw, bytes, &host_input)) return;
            }
            continue;
        }

        const n = std.posix.read(std.posix.STDIN_FILENO, &buf) catch break;
        const hw = input_target.load(.acquire) orelse {
            if (n == 0) break;
            continue;
        };
        if (n == 0) {
            if (kitty_mouse) {
                if (decoder.flushPending()) |bytes| {
                    _ = routeHostInput(hw, bytes, &host_input);
                }
            }
            // EOF. Interactive runs keep the VM alive (stdin may just be
            // closed); scripted harnesses set BOBRVM_EXIT_ON_EOF=1 to shut
            // the VM down when the feeder finishes — Ctrl-] can't serve
            // that role on a pipe (it needs the raw-mode tty path), which
            // is exactly how sleep-based feeders used to leave VMs running
            // forever.
            if (std.c.getenv("BOBRVM_EXIT_ON_EOF") != null) {
                log.info("stdin EOF: shutting down (BOBRVM_EXIT_ON_EOF)", .{});
                hw.requestStop();
            }
            break;
        }

        if (!is_tty) {
            hw.injectConsoleInput(buf[0..n]);
            continue;
        }

        if (kitty_mouse) {
            if (!routeKittyInput(hw, &decoder, buf[0..n], &host_input)) return;
            continue;
        }

        if (!routeHostInput(hw, buf[0..n], &host_input)) return;
    }
}

fn stdinReady(timeout_ms: i32) bool {
    var poll_fds = [_]std.posix.pollfd{.{
        .fd = std.posix.STDIN_FILENO,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    return (std.posix.poll(&poll_fds, timeout_ms) catch return true) != 0;
}

fn routeKittyInput(
    hw: *machine.Machine,
    decoder: *KittyInput,
    bytes: []const u8,
    host_input: *HostInputState,
) bool {
    var offset: usize = 0;
    while (offset < bytes.len) {
        if (!decoder.hasPending()) {
            const relative = std.mem.indexOfScalar(u8, bytes[offset..], '\x1b') orelse {
                return routeHostInput(hw, bytes[offset..], host_input);
            };
            if (relative > 0) {
                if (!routeHostInput(
                    hw,
                    bytes[offset..][0..relative],
                    host_input,
                )) return false;
                offset += relative;
                continue;
            }
        }

        switch (decoder.feed(bytes[offset])) {
            .pending => {},
            .forward => |forwarded| {
                if (!routeHostInput(hw, forwarded, host_input)) return false;
            },
            .key => |event| if (!routeKittyKey(hw, event, host_input)) return false,
            .mouse => |event| injectKittyMouse(hw, event),
        }
        offset += 1;
    }
    return true;
}

const HostInputState = struct {
    command_pending: bool = false,
    suppressed_release: u16 = 0,
};

fn routeKittyKey(
    hw: *machine.Machine,
    event: KittyInput.KeyEvent,
    host_input: *HostInputState,
) bool {
    if (event.evdev_code == host_input.suppressed_release) {
        if (event.action == .release) {
            host_input.suppressed_release = 0;
            return true;
        }
        if (event.action == .repeat) return true;
    }

    if (event.action == .press and isKittyControlKey(event, 'b')) {
        host_input.suppressed_release = event.evdev_code;
        if (host_input.command_pending) {
            host_input.command_pending = false;
            hw.injectKeyAction(event.evdev_code, .press);
            hw.injectKeyAction(event.evdev_code, .release);
        } else {
            host_input.command_pending = true;
        }
        return true;
    }

    if (host_input.command_pending and event.action == .press and !isKittyModifier(event)) {
        host_input.command_pending = false;
        host_input.suppressed_release = event.evdev_code;
        if (classifyKittyHostCommand(event)) |command| {
            executeHostCommand(hw, command);
        } else {
            log.warn("unknown host command key U+{x}; Ctrl-B ? lists commands", .{
                event.codepoint,
            });
        }
        return true;
    }

    if (event.action == .press and isKittyControlKey(event, ']')) {
        restoreTermios();
        std.posix.raise(std.posix.SIG.TERM) catch {};
        return false;
    }

    injectKittyKey(hw, event);
    return true;
}

fn injectKittyKey(hw: *machine.Machine, event: KittyInput.KeyEvent) void {
    if (event.evdev_code == 0) return;
    const action: machine.KeyAction = switch (event.action) {
        .press => .press,
        .repeat => .repeat,
        .release => .release,
    };
    hw.injectKeyAction(event.evdev_code, action);
}

fn isKittyControlKey(event: KittyInput.KeyEvent, key: u8) bool {
    if (event.modifiers & KittyInput.KeyEvent.Modifier.control == 0) return false;
    if (event.codepoint > std.math.maxInt(u8)) return false;
    return std.ascii.toLower(@as(u8, @intCast(event.codepoint))) == std.ascii.toLower(key);
}

fn isKittyModifier(event: KittyInput.KeyEvent) bool {
    return switch (event.evdev_code) {
        29, 42, 54, 56, 97, 100, 125, 126 => true,
        else => event.codepoint >= 57441 and event.codepoint <= 57454,
    };
}

fn classifyKittyHostCommand(event: KittyInput.KeyEvent) ?HostCommand {
    return classifyHostCommand(event.commandByte() orelse return null);
}

fn routeHostInput(
    hw: *machine.Machine,
    bytes: []const u8,
    host_input: *HostInputState,
) bool {
    var guest_start: usize = 0;
    for (bytes, 0..) |byte, i| {
        if (host_input.command_pending) {
            if (guest_start < i) hw.injectConsoleInput(bytes[guest_start..i]);
            host_input.command_pending = false;
            if (classifyHostCommand(byte)) |command| {
                executeHostCommand(hw, command);
            } else {
                log.warn("unknown host command 0x{x}; Ctrl-B ? lists commands", .{byte});
            }
            guest_start = i + 1;
            continue;
        }

        if (byte == host_command_prefix) {
            if (guest_start < i) hw.injectConsoleInput(bytes[guest_start..i]);
            host_input.command_pending = true;
            guest_start = i + 1;
            continue;
        }

        // Ctrl-] detaches: forward everything before it, then shut down.
        if (byte == 0x1d) {
            if (guest_start < i) hw.injectConsoleInput(bytes[guest_start..i]);
            restoreTermios();
            std.posix.raise(std.posix.SIG.TERM) catch {};
            return false;
        }
    }
    if (guest_start < bytes.len) hw.injectConsoleInput(bytes[guest_start..]);
    return true;
}

fn injectKittyMouse(hw: *machine.Machine, event: KittyInput.MouseEvent) void {
    const size = KittyInput.terminalPixelSize(std.posix.STDOUT_FILENO) orelse return;
    const guest = KittyInput.translate(event, size);
    hw.injectMousePosition(guest.x, guest.y);
    switch (guest.action) {
        .none => {},
        .button => |button| hw.injectMouseButton(button.code, button.pressed),
        .scroll => |scroll| hw.injectScroll(scroll.dx, scroll.dy),
    }
}

/// Service SIGUSR1 suspend requests (the flag is all the handler may
/// touch); ends after a successful suspend or when the run finishes.
fn suspendWatcher(
    hw: *machine.Machine,
    path: []const u8,
    stop: *std.atomic.Value(bool),
) void {
    while (!stop.load(.acquire)) {
        if (os.signal.takeSuspendRequest()) {
            log.info("suspending machine to {s} (SIGUSR1)", .{path});
            saveCheckpoint(hw, path) catch |err| {
                log.err("suspend failed: {}; resuming", .{err});
                hw.unpause();
                continue;
            };
            hw.requestStop();
            return;
        }
        sleepNs(100 * std.time.ns_per_ms);
    }
}

const host_command_prefix: u8 = 0x02;

/// Target for the suspend-and-quit console command; set from the
/// config before the input thread starts (same lifetime pattern as
/// cleanup_machine).
var suspend_target: ?[]const u8 = null;

const HostCommand = enum {
    literal_prefix,
    help,
    ctrl_alt_delete,
    status,
    shutdown,
    reboot,
    sync_time,
    trim,
    suspend_quit,
};

fn classifyHostCommand(byte: u8) ?HostCommand {
    return switch (byte) {
        host_command_prefix => .literal_prefix,
        '?' => .help,
        'd' => .ctrl_alt_delete,
        'p' => .status,
        's' => .shutdown,
        'r' => .reboot,
        't' => .sync_time,
        'f' => .trim,
        'z' => .suspend_quit,
        else => null,
    };
}

fn executeHostCommand(hw: *machine.Machine, command: HostCommand) void {
    switch (command) {
        .literal_prefix => hw.injectConsoleInput(&.{host_command_prefix}),
        .help => log.info(
            "host commands: d=ctrl-alt-delete p=status s=shutdown r=reboot " ++
                "t=sync-time f=trim z=suspend+quit Ctrl-B=literal",
            .{},
        ),
        .ctrl_alt_delete => injectCtrlAltDelete(hw),
        .status => log.info("guest tools: {s}, capabilities=0x{x}", .{
            @tagName(hw.guestToolsStatus()),
            hw.guestToolsCapabilities(),
        }),
        .shutdown => hw.requestGuestShutdown(),
        .reboot => hw.requestGuestReboot(),
        .sync_time => hw.syncGuestTime(),
        .trim => hw.trimGuestFilesystems(),
        .suspend_quit => {
            const path = suspend_target orelse {
                log.warn("no suspend target configured (--suspend-to <path>)", .{});
                return;
            };
            log.info("suspending machine to {s}", .{path});
            saveCheckpoint(hw, path) catch |err| {
                log.err("suspend failed: {}; resuming", .{err});
                hw.unpause();
                return;
            };
            hw.requestStop();
        },
    }
}

fn saveCheckpoint(hw: *machine.Machine, path: []const u8) !void {
    try checkpoint.replace(std.heap.c_allocator, path, hw, saveMachineCheckpoint);
}

fn saveMachineCheckpoint(hw: *machine.Machine, path: [:0]const u8) !void {
    try hw.suspendToDisk(path);
}

const ctrl_alt_delete = [_]struct {
    keycode: u16,
    action: machine.KeyAction,
}{
    .{ .keycode = 29, .action = .press }, // KEY_LEFTCTRL
    .{ .keycode = 56, .action = .press }, // KEY_LEFTALT
    .{ .keycode = 111, .action = .press }, // KEY_DELETE
    .{ .keycode = 111, .action = .release },
    .{ .keycode = 56, .action = .release },
    .{ .keycode = 29, .action = .release },
};

fn injectCtrlAltDelete(hw: *machine.Machine) void {
    for (ctrl_alt_delete) |event| {
        hw.injectKeyAction(event.keycode, event.action);
    }
}

test "host console command decoder" {
    try std.testing.expectEqual(HostCommand.help, classifyHostCommand('?').?);
    try std.testing.expectEqual(HostCommand.ctrl_alt_delete, classifyHostCommand('d').?);
    try std.testing.expectEqual(HostCommand.status, classifyHostCommand('p').?);
    try std.testing.expectEqual(HostCommand.shutdown, classifyHostCommand('s').?);
    try std.testing.expectEqual(HostCommand.reboot, classifyHostCommand('r').?);
    try std.testing.expectEqual(HostCommand.sync_time, classifyHostCommand('t').?);
    try std.testing.expectEqual(HostCommand.trim, classifyHostCommand('f').?);
    try std.testing.expectEqual(HostCommand.suspend_quit, classifyHostCommand('z').?);
    try std.testing.expectEqual(HostCommand.literal_prefix, classifyHostCommand(0x02).?);
    try std.testing.expect(classifyHostCommand('x') == null);
}

test "Ctrl-Alt-Delete presses modifiers before releasing them" {
    const keycodes = [_]u16{ 29, 56, 111, 111, 56, 29 };
    const actions = [_]machine.KeyAction{
        .press,
        .press,
        .press,
        .release,
        .release,
        .release,
    };
    for (ctrl_alt_delete, keycodes, actions) |event, keycode, action| {
        try std.testing.expectEqual(keycode, event.keycode);
        try std.testing.expectEqual(action, event.action);
    }
}

test "Kitty host shortcuts use physical and shifted key codes" {
    const prefix: KittyInput.KeyEvent = .{
        .evdev_code = 48,
        .codepoint = 'b',
        .shifted_codepoint = null,
        .modifiers = KittyInput.KeyEvent.Modifier.control,
        .action = .press,
    };
    try std.testing.expect(isKittyControlKey(prefix, 'b'));

    const help: KittyInput.KeyEvent = .{
        .evdev_code = 53,
        .codepoint = '/',
        .shifted_codepoint = '?',
        .modifiers = KittyInput.KeyEvent.Modifier.shift,
        .action = .press,
    };
    try std.testing.expectEqual(HostCommand.help, classifyKittyHostCommand(help).?);

    const modifier: KittyInput.KeyEvent = .{
        .evdev_code = 42,
        .codepoint = 57441,
        .shifted_codepoint = null,
        .modifiers = KittyInput.KeyEvent.Modifier.shift,
        .action = .press,
    };
    try std.testing.expect(isKittyModifier(modifier));
}

const ConsoleOutputTarget = struct {
    show: bool,
    fd: std.posix.fd_t,
};

fn consoleOutput(data: []const u8, userdata: ?*anyopaque) void {
    const target: *const ConsoleOutputTarget = @ptrCast(@alignCast(userdata orelse return));
    if (target.show) {
        _ = std.c.write(target.fd, data.ptr, data.len);
    }
    // Tee to the provisioning session while it is running, so its
    // marker detection sees the same console stream the user does.
    if (provision_active.load(.acquire)) {
        if (active_provision_session) |session| {
            console_exec.Session.sink(data, session);
        }
    }
    if (ctl_console_active.load(.acquire)) {
        const io = global.io();
        ctl_console_lock.lockUncancelable(io);
        defer ctl_console_lock.unlock(io);
        if (active_ctl_console_session) |session| {
            console_exec.Session.sink(data, session);
        }
    }
}

var cleanup_machine: ?*machine.Machine = null;
var kitty_terminal_active = std.atomic.Value(bool).init(false);

fn registerMachineForCleanup(hw: *machine.Machine) void {
    cleanup_machine = hw;
    os.signal.registerCleanup(machineCleanup);
}

fn unregisterMachineForCleanup() void {
    cleanup_machine = null;
    os.signal.unregisterCleanup();
}

/// Signal-handler cleanup. Runs in async-signal context while the vCPU
/// and NAT threads are still live, so it must NOT free anything or take
/// locks (the old hw.deinit() here use-after-freed device state out from
/// under running threads → segfault under load). The process exits right
/// after; the kernel reclaims memory and releases the HVF VM. We only
/// request the vCPUs to stop and restore the terminal.
fn machineCleanup() void {
    restoreTermios();
    if (kitty_terminal_active.load(.acquire)) {
        KittyDisplay.restoreTerminalSignalSafe();
    }
    if (cleanup_machine) |hw| {
        hw.requestStop();
    }
}

fn resolveControlSocketPath(
    alloc: Allocator,
    config: *const Config,
    options: RunOptions,
) ?[]u8 {
    if (options.control_socket_path) |p| {
        if (p.len > 0) return alloc.dupe(u8, p) catch null;
    }
    if (@hasField(Config, "control_socket_path")) {
        if (config.control_socket_path) |p| {
            if (p.len > 0) return alloc.dupe(u8, p) catch null;
        }
    }
    if (std.c.getenv("BOBRVM_CTL_SOCKET")) |env_p| {
        const span = std.mem.span(env_p);
        if (span.len > 0) return alloc.dupe(u8, span) catch null;
    }
    if (config.isolate_host) return null;
    if (options.vm_id) |id| {
        if (id.len > 0) return ctl.defaultSocketPath(alloc, id) catch null;
    }
    if (config.name.len > 0) {
        const prefixed = std.fmt.allocPrint(alloc, "cli-{s}", .{config.name}) catch return null;
        defer alloc.free(prefixed);
        return ctl.defaultSocketPath(alloc, prefixed) catch null;
    }
    return null;
}

fn cancelActiveCtlConsoleSession() void {
    const io = global.io();
    ctl_console_lock.lockUncancelable(io);
    defer ctl_console_lock.unlock(io);
    if (active_ctl_console_session) |session| {
        session.cancel();
    }
}

const IOSurfaceApi = if (builtin.os.tag == .macos) struct {
    extern "c" fn IOSurfaceLock(buffer: *anyopaque, options: u32, seed: ?*u32) callconv(.c) i32;
    extern "c" fn IOSurfaceUnlock(buffer: *anyopaque, options: u32, seed: ?*u32) callconv(.c) i32;
    extern "c" fn IOSurfaceGetBaseAddress(buffer: *anyopaque) callconv(.c) ?[*]const u8;
    extern "c" fn IOSurfaceGetBytesPerRow(buffer: *anyopaque) callconv(.c) usize;
    extern "c" fn IOSurfaceGetAllocSize(buffer: *anyopaque) callconv(.c) usize;
    const lock_read_only: u32 = 1;
} else struct {};

fn copyBgraFromIOSurface(
    alloc: Allocator,
    surf: *anyopaque,
    src_x: u32,
    src_y: u32,
    width: u32,
    height: u32,
) ?[]u8 {
    if (comptime builtin.os.tag != .macos) return null;
    if (width == 0 or height == 0) return null;
    if (IOSurfaceApi.IOSurfaceLock(surf, IOSurfaceApi.lock_read_only, null) != 0) return null;
    defer _ = IOSurfaceApi.IOSurfaceUnlock(surf, IOSurfaceApi.lock_read_only, null);
    const base = IOSurfaceApi.IOSurfaceGetBaseAddress(surf) orelse return null;
    const bpr = IOSurfaceApi.IOSurfaceGetBytesPerRow(surf);
    const alloc_size = IOSurfaceApi.IOSurfaceGetAllocSize(surf);

    const row_bytes = std.math.mul(usize, @as(usize, width), 4) catch return null;
    const x_off = std.math.mul(usize, @as(usize, src_x), 4) catch return null;
    const row_end = std.math.add(usize, x_off, row_bytes) catch return null;
    if (row_end > bpr) return null;
    const last_row_off = std.math.mul(
        usize,
        @as(usize, src_y) + @as(usize, height) - 1,
        bpr,
    ) catch return null;
    const max_end = std.math.add(usize, last_row_off, row_end) catch return null;
    if (max_end > alloc_size) return null;

    const total_bytes = std.math.mul(usize, row_bytes, @as(usize, height)) catch return null;
    const dst = alloc.alloc(u8, total_bytes) catch return null;
    for (0..height) |row| {
        const src_off = (@as(usize, src_y) + row) * bpr + x_off;
        @memcpy(dst[row * row_bytes ..][0..row_bytes], base[src_off..][0..row_bytes]);
    }
    return dst;
}

/// Copy the visible BGRA rect out of `scan` so the caller can release
/// `gpu.lockScanout()` before PNG compression and I/O. Checks macOS
/// IOSurface backing first for zero-copy 3D scanouts.
fn copyScanoutBgra(
    alloc: Allocator,
    scan: virtio_gpu_scanout.Gpu.ScanoutView,
) ![]u8 {
    if (scan.width == 0 or scan.height == 0) return error.ScanoutUnavailable;
    if (scan.width > ctl.MAX_DISPLAY_DIM or scan.height > ctl.MAX_DISPLAY_DIM) {
        return error.InvalidRegion;
    }
    if (comptime builtin.os.tag == .macos) {
        if (scan.surface) |surf| {
            if (copyBgraFromIOSurface(
                alloc,
                surf,
                scan.src_x,
                scan.src_y,
                scan.width,
                scan.height,
            )) |buf| {
                return buf;
            }
        }
    }
    const full_w = if (scan.full_width != 0) scan.full_width else scan.width;
    const full_h = if (scan.full_height != 0) scan.full_height else scan.height;
    if (full_w > ctl.MAX_DISPLAY_DIM or full_h > ctl.MAX_DISPLAY_DIM) {
        return error.InvalidRegion;
    }
    if (@as(u64, scan.src_x) + @as(u64, scan.width) > full_w or
        @as(u64, scan.src_y) + @as(u64, scan.height) > full_h)
    {
        return error.InvalidRegion;
    }
    const full_pixels = std.math.mul(u64, full_w, full_h) catch return error.InvalidRegion;
    const req_bytes = std.math.mul(u64, full_pixels, 4) catch return error.InvalidRegion;
    if (scan.data.len < req_bytes) return error.ScanoutUnavailable;

    const row_bytes = @as(usize, scan.width) * 4;
    const stride = @as(usize, full_w) * 4;
    const dst = try alloc.alloc(u8, row_bytes * @as(usize, scan.height));
    for (0..scan.height) |row| {
        const src_off = (@as(usize, scan.src_y) + row) * stride + @as(usize, scan.src_x) * 4;
        @memcpy(dst[row * row_bytes ..][0..row_bytes], scan.data[src_off..][0..row_bytes]);
    }
    return dst;
}

fn isSafeInboxBasename(base: []const u8) bool {
    if (base.len == 0 or base.len > 255) return false;
    if (std.mem.eql(u8, base, "/") or
        std.mem.eql(u8, base, ".") or
        std.mem.eql(u8, base, ".."))
    {
        return false;
    }
    for (base) |ch| {
        if (ch < 0x20 or ch == 0x7f or ch == '/' or ch == '\\') return false;
    }
    return true;
}

fn lstatModeNoFollow(path_z: [*:0]const u8) error{ FileNotFound, AccessDenied }!std.c.mode_t {
    if (comptime builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        if (std.c.statx(
            std.c.AT.FDCWD,
            path_z,
            std.c.AT.SYMLINK_NOFOLLOW,
            .{ .TYPE = true, .MODE = true },
            &stx,
        ) != 0) {
            return if (std.c.errno(@as(c_int, -1)) == .NOENT)
                error.FileNotFound
            else
                error.AccessDenied;
        }
        return stx.mode;
    } else {
        var st: std.c.Stat = undefined;
        if (std.c.fstatat(
            std.c.AT.FDCWD,
            path_z,
            &st,
            std.c.AT.SYMLINK_NOFOLLOW,
        ) != 0) {
            return if (std.c.errno(@as(c_int, -1)) == .NOENT)
                error.FileNotFound
            else
                error.AccessDenied;
        }
        return st.mode;
    }
}

fn rejectSymlinkOrDirPath(path_z: [*:0]const u8) !void {
    const mode = lstatModeNoFollow(path_z) catch |err| switch (err) {
        error.FileNotFound => return,
        error.AccessDenied => return error.InvalidArgument,
    };
    if (std.c.S.ISLNK(mode) or std.c.S.ISDIR(mode)) {
        return error.InvalidArgument;
    }
}

/// Write `bytes` atomically to `raw_path` with `0o600` permissions via a
/// sibling `O_CREAT|O_EXCL` temp file + `rename`, refusing symlinks and
/// directories both before creation and right before rename.
fn writeFileAtomicPrivate(alloc: Allocator, raw_path: []const u8, bytes: []const u8) !void {
    if (raw_path.len == 0 or raw_path.len >= std.fs.max_path_bytes or
        std.mem.indexOfScalar(u8, raw_path, 0) != null)
    {
        return error.InvalidArgument;
    }
    const stripped = std.mem.trimEnd(u8, raw_path, "/");
    if (stripped.len == 0) return error.InvalidArgument;

    var dst_buf: [std.fs.max_path_bytes]u8 = undefined;
    @memcpy(dst_buf[0..stripped.len], stripped);
    dst_buf[stripped.len] = 0;
    const dst_z: [*:0]const u8 = dst_buf[0..stripped.len :0];
    try rejectSymlinkOrDirPath(dst_z);
    if (stripped.len != raw_path.len) return error.InvalidArgument;

    const dir = std.fs.path.dirname(stripped) orelse ".";
    var rand_bytes: [8]u8 = undefined;
    global.io().random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_path = try std.fmt.allocPrint(alloc, "{s}/.bobrvm-shot-{s}.tmp", .{ dir, hex });
    defer alloc.free(tmp_path);
    if (tmp_path.len >= std.fs.max_path_bytes) return error.InvalidArgument;

    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    @memcpy(tmp_buf[0..tmp_path.len], tmp_path);
    tmp_buf[tmp_path.len] = 0;
    const tmp_z: [*:0]const u8 = tmp_buf[0..tmp_path.len :0];

    const fd = std.c.open(
        tmp_z,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true },
        @as(std.c.mode_t, 0o600),
    );
    if (fd < 0) return error.ConnectionFailed;
    errdefer _ = std.c.unlink(tmp_z);
    {
        defer _ = std.c.close(fd);
        if (std.c.fchmod(fd, 0o600) != 0) return error.ConnectionFailed;
        var offset: usize = 0;
        while (offset < bytes.len) {
            const n = std.c.write(fd, bytes[offset..].ptr, bytes.len - offset);
            if (n < 0) {
                if (std.c.errno(@as(c_int, -1)) == .INTR) continue;
                return error.ConnectionFailed;
            }
            if (n == 0) return error.ConnectionFailed;
            offset += @intCast(n);
        }
    }

    try rejectSymlinkOrDirPath(dst_z);
    if (std.c.rename(tmp_z, dst_z) != 0) return error.ConnectionFailed;
}

const OpenedRegularFile = struct {
    fd: std.c.fd_t,
    size: u64,
};

/// Open a host file non-blockingly with `O_CLOEXEC` and verify via `fstat`
/// that the opened descriptor refers to a regular file (rejecting FIFOs,
/// sockets, devices, and directories without blocking).
fn openRegularHostFile(path: []const u8) !OpenedRegularFile {
    if (path.len == 0 or path.len >= std.fs.max_path_bytes or
        std.mem.indexOfScalar(u8, path, 0) != null)
    {
        return error.InvalidArgument;
    }
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const path_z: [*:0]const u8 = path_buf[0..path.len :0];

    const fd = std.c.open(
        path_z,
        .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true },
        @as(std.c.mode_t, 0),
    );
    if (fd < 0) {
        return switch (std.c.errno(@as(c_int, -1))) {
            .NOENT => error.FileNotFound,
            .ACCES, .PERM => error.AccessDenied,
            else => error.InvalidArgument,
        };
    }
    errdefer _ = std.c.close(fd);

    if (comptime builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        if (std.c.statx(
            fd,
            "",
            std.c.AT.EMPTY_PATH,
            .{ .TYPE = true, .MODE = true, .SIZE = true },
            &stx,
        ) != 0) {
            return error.InvalidArgument;
        }
        if (!std.c.S.ISREG(stx.mode)) return error.InvalidArgument;
        return .{ .fd = fd, .size = stx.size };
    } else {
        var st: std.c.Stat = undefined;
        if (std.c.fstat(fd, &st) != 0) return error.InvalidArgument;
        if (!std.c.S.ISREG(st.mode)) return error.InvalidArgument;
        return .{
            .fd = fd,
            .size = if (st.size < 0) 0 else @intCast(st.size),
        };
    }
}

/// Read up to `max_bytes` from a host regular file, returning
/// `error.PayloadTooLarge` if the file exceeds `max_bytes` and
/// `error.InvalidArgument` for non-regular files (FIFOs, devices, directories).
fn readHostFileBounded(alloc: Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    const opened = try openRegularHostFile(path);
    defer _ = std.c.close(opened.fd);
    if (opened.size > max_bytes) return error.PayloadTooLarge;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        const remaining_plus_one = (max_bytes - out.items.len) + 1;
        const want = @min(chunk.len, remaining_plus_one);
        const n = std.c.read(opened.fd, &chunk, want);
        if (n < 0) {
            if (std.c.errno(@as(c_int, -1)) == .INTR) continue;
            return error.ConnectionFailed;
        }
        if (n == 0) break;
        const got: usize = @intCast(n);
        if (out.items.len + got > max_bytes) return error.PayloadTooLarge;
        try out.appendSlice(alloc, chunk[0..got]);
    }
    return out.toOwnedSlice(alloc);
}

/// Write `bytes` to a `0o600` file inside a `0o700` per-UID staging directory,
/// pass its path to `send_fn`, and unlink the staged file + directory via
/// `defer` (both on error and after `send_fn` opens its fd).
fn stageAndSendInboxFile(
    alloc: Allocator,
    guest_path: []const u8,
    bytes: []const u8,
    ctx: anytype,
    comptime send_fn: fn (@TypeOf(ctx), []const u8) anyerror!void,
) !void {
    const base_dir = try ctl.ensurePrivateTmpDir(alloc);
    defer alloc.free(base_dir);

    var rand_bytes: [8]u8 = undefined;
    global.io().random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_dir = try std.fmt.allocPrint(alloc, "{s}/inbox-{s}", .{ base_dir, hex });
    defer alloc.free(tmp_dir);

    try ctl.ensurePrivateOwnedDir(tmp_dir);
    defer {
        std.Io.Dir.cwd().deleteDir(global.io(), tmp_dir) catch {};
    }

    const base = std.fs.path.basename(guest_path);
    const fname = if (isSafeInboxBasename(base)) base else "upload.bin";
    const tmp_path = try std.fs.path.join(alloc, &.{ tmp_dir, fname });
    defer alloc.free(tmp_path);

    if (tmp_path.len >= std.fs.max_path_bytes or std.mem.indexOfScalar(u8, tmp_path, 0) != null) {
        return error.InvalidArgument;
    }
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    @memcpy(path_buf[0..tmp_path.len], tmp_path);
    path_buf[tmp_path.len] = 0;
    const path_z: [*:0]const u8 = path_buf[0..tmp_path.len :0];

    const fd = std.c.open(
        path_z,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true },
        @as(std.c.mode_t, 0o600),
    );
    if (fd < 0) return error.ConnectionFailed;
    defer _ = std.c.unlink(path_z);
    {
        defer _ = std.c.close(fd);
        if (std.c.fchmod(fd, 0o600) != 0) return error.ConnectionFailed;
        var offset: usize = 0;
        while (offset < bytes.len) {
            const n = std.c.write(fd, bytes[offset..].ptr, bytes.len - offset);
            if (n < 0) {
                if (std.c.errno(@as(c_int, -1)) == .INTR) continue;
                return error.ConnectionFailed;
            }
            if (n == 0) return error.ConnectionFailed;
            offset += @intCast(n);
        }
    }

    try send_fn(ctx, tmp_path);
}

const QgaReadResult = struct {
    bytes: []u8,
    truncated: bool,
};

fn readQgaFileCapped(
    alloc: Allocator,
    q: *qga_mod.Qga,
    handle: i64,
    cap: usize,
    wait_ctx: anytype,
    comptime wait_fn: fn (@TypeOf(wait_ctx), *qga_mod.Qga, qga_mod.Qga.WatchedRequest, u32) anyerror!void,
) !QgaReadResult {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(alloc);
    var truncated = false;
    var hit_eof = false;

    while (buf.items.len < cap) {
        const want = @min(qga_mod.Qga.FILE_CHUNK_BYTES_MAX, cap - buf.items.len);
        const read_req = try q.fileRead(handle, want);
        try wait_fn(wait_ctx, q, read_req, 15_000);
        var res = try q.copyFileReadResult(alloc);
        defer res.deinit(alloc);
        const chunk = res.data[0..@min(res.count, res.data.len)];
        if (chunk.len > 0) {
            const take = @min(chunk.len, cap - buf.items.len);
            try buf.appendSlice(alloc, chunk[0..take]);
            if (chunk.len > take) {
                truncated = true;
                break;
            }
        }
        if (res.eof or chunk.len == 0) {
            hit_eof = true;
            break;
        }
    }

    if (!truncated and !hit_eof and buf.items.len == cap) {
        // Probe 1 byte past `cap` so an exact-cap file reports truncated = false.
        const probe_req = try q.fileRead(handle, 1);
        try wait_fn(wait_ctx, q, probe_req, 15_000);
        var probe = try q.copyFileReadResult(alloc);
        defer probe.deinit(alloc);
        const probe_chunk = probe.data[0..@min(probe.count, probe.data.len)];
        if (probe_chunk.len > 0) truncated = true;
    }

    return .{
        .bytes = try buf.toOwnedSlice(alloc),
        .truncated = truncated,
    };
}

fn writeQgaFileFromRequest(
    alloc: Allocator,
    q: *qga_mod.Qga,
    guest_path: []const u8,
    bytes: []const u8,
    host_source_path: ?[]const u8,
    wait_ctx: anytype,
    comptime wait_fn: fn (@TypeOf(wait_ctx), *qga_mod.Qga, qga_mod.Qga.WatchedRequest, u32) anyerror!void,
) !usize {
    var owned_source: ?[]u8 = null;
    defer if (owned_source) |buf| alloc.free(buf);
    const payload: []const u8 = if (bytes.len == 0 and host_source_path != null) blk: {
        owned_source = try readHostFileBounded(alloc, host_source_path.?, ctl.MAX_FILE_BYTES);
        break :blk owned_source.?;
    } else bytes;

    const open_req = try q.fileOpen(guest_path, "wb");
    try wait_fn(wait_ctx, q, open_req, 10_000);
    const handle = q.fileHandle() orelse return error.AgentRejected;
    defer {
        if (q.fileClose(handle)) |close_req| {
            wait_fn(wait_ctx, q, close_req, 5_000) catch {};
        } else |_| {}
    }

    return writeQgaFileBytes(q, handle, payload, wait_ctx, wait_fn);
}

fn writeQgaFileBytes(
    q: *qga_mod.Qga,
    handle: i64,
    bytes: []const u8,
    wait_ctx: anytype,
    comptime wait_fn: fn (@TypeOf(wait_ctx), *qga_mod.Qga, qga_mod.Qga.WatchedRequest, u32) anyerror!void,
) !usize {
    var written: usize = 0;
    while (written < bytes.len) {
        const chunk_end = @min(written + qga_mod.Qga.FILE_CHUNK_BYTES_MAX, bytes.len);
        const chunk_len = chunk_end - written;
        const write_req = try q.fileWrite(handle, bytes[written..chunk_end]);
        try wait_fn(wait_ctx, q, write_req, 15_000);
        const res = q.fileWriteResult();
        if (res.count == 0 or res.count > chunk_len) return error.ProtocolError;
        written += res.count;
    }
    return written;
}

fn typeTextInterruptible(
    text: []const u8,
    stop: *const std.atomic.Value(bool),
    dwell_ns: u64,
    key_ctx: anytype,
    comptime inject_key: fn (@TypeOf(key_ctx), u16, bool) void,
) !void {
    const shift: u16 = 42;
    var view = try std.unicode.Utf8View.init(text);
    var iter = view.iterator();
    while (iter.nextCodepoint()) |cp| {
        if (stop.load(.acquire)) return error.NotRunning;
        if (cp > 0x7f) continue;
        const ch: u8 = @intCast(cp);
        var shifted = false;
        var lower = ch;
        if (std.ascii.isUpper(ch)) {
            shifted = true;
            lower = std.ascii.toLower(ch);
        } else if (ctl.shiftedBaseChar(ch)) |base| {
            shifted = true;
            lower = base;
        }
        const keycode = KittyInput.evdevForCodepoint(lower);
        if (keycode == 0) continue;
        if (shifted) inject_key(key_ctx, shift, true);
        inject_key(key_ctx, keycode, true);
        if (dwell_ns > 0) sleepNs(dwell_ns);
        inject_key(key_ctx, keycode, false);
        if (shifted) inject_key(key_ctx, shift, false);
        if (dwell_ns > 0) sleepNs(dwell_ns);
    }
}

const ControlServer = struct {
    alloc: Allocator,
    hw: *machine.Machine,
    socket_path: []u8,
    vm_id: []u8,
    snapshots_dir: ?[]u8,
    listen_fd: std.posix.socket_t,
    display_width: std.atomic.Value(u32),
    display_height: std.atomic.Value(u32),
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    qga_mutex: std.Io.Mutex = .init,
    console_mutex: std.Io.Mutex = .init,
    thread: std.Thread = undefined,

    fn start(
        alloc: Allocator,
        hw: *machine.Machine,
        config: *const Config,
        options: RunOptions,
        socket_path: []const u8,
    ) !*ControlServer {
        const fd = try ctl.bindUnixListener(socket_path);
        errdefer {
            net_compat.socketClose(fd);
            ctl.unlinkUnixSocket(socket_path);
        }

        const self = try alloc.create(ControlServer);
        errdefer alloc.destroy(self);

        const owned_path = try alloc.dupe(u8, socket_path);
        errdefer alloc.free(owned_path);

        const id_src = options.vm_id orelse if (config.name.len > 0) config.name else "default";
        const owned_vm_id = try alloc.dupe(u8, id_src);
        errdefer alloc.free(owned_vm_id);

        const owned_snaps: ?[]u8 = if (options.snapshots_dir) |d|
            try alloc.dupe(u8, d)
        else
            null;
        errdefer if (owned_snaps) |d| alloc.free(d);

        self.* = .{
            .alloc = alloc,
            .hw = hw,
            .socket_path = owned_path,
            .vm_id = owned_vm_id,
            .snapshots_dir = owned_snaps,
            .listen_fd = fd,
            .display_width = std.atomic.Value(u32).init(config.display_width),
            .display_height = std.atomic.Value(u32).init(config.display_height),
        };
        self.thread = try std.Thread.spawn(
            .{ .stack_size = input_stack_size_bytes },
            serveLoop,
            .{self},
        );
        log.info("control socket listening at {s}", .{self.socket_path});
        return self;
    }

    fn deinit(self: *ControlServer) void {
        self.stop.store(true, .release);
        cancelActiveCtlConsoleSession();
        self.thread.join();
        net_compat.socketClose(self.listen_fd);
        ctl.unlinkUnixSocket(self.socket_path);
        self.alloc.free(self.socket_path);
        self.alloc.free(self.vm_id);
        if (self.snapshots_dir) |d| self.alloc.free(d);
        self.alloc.destroy(self);
    }

    fn serveLoop(self: *ControlServer) void {
        while (!self.stop.load(.acquire)) {
            var pfd = [_]std.posix.pollfd{.{
                .fd = self.listen_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const ready = std.posix.poll(&pfd, 50) catch continue;
            if (ready <= 0) continue;
            const client_fd = net_compat.accept(self.listen_fd) catch continue;
            if (!ctl.verifyPeerUid(client_fd)) {
                log.warn("control socket rejected connection from non-owner UID", .{});
                net_compat.socketClose(client_fd);
                continue;
            }
            self.handleClient(client_fd);
            net_compat.socketClose(client_fd);
        }
    }

    fn handleClient(self: *ControlServer, fd: std.posix.socket_t) void {
        const prev_cancel = ctl.setThreadCancelFlag(&self.stop);
        defer _ = ctl.setThreadCancelFlag(prev_cancel);

        const line = ctl.readSocketLine(self.alloc, fd, ctl.MAX_IPC_LINE_BYTES, 30_000) catch |err| {
            if (err == error.Canceled) return;
            const resp = ctl.formatErrorResponse(self.alloc, @errorName(err)) catch return;
            defer self.alloc.free(resp);
            ctl.writeSocketAll(fd, resp) catch {};
            return;
        };
        defer self.alloc.free(line);

        var parsed = ctl.parseRequestLine(self.alloc, line) catch |err| {
            const resp = ctl.formatErrorResponse(self.alloc, @errorName(err)) catch return;
            defer self.alloc.free(resp);
            ctl.writeSocketAll(fd, resp) catch {};
            return;
        };
        defer parsed.deinit();

        const response = self.dispatch(parsed.request) catch |err|
            ctl.formatErrorResponse(self.alloc, @errorName(err)) catch return;
        defer self.alloc.free(response);
        ctl.writeSocketAll(fd, response) catch {};
    }

    fn dispatch(self: *ControlServer, req: ctl.ServerRequest) ![]u8 {
        return switch (req) {
            .status => self.handleStatus(),
            .exec => |e| self.handleExec(e),
            .file_read => |r| self.handleFileRead(r),
            .file_write => |w| self.handleFileWrite(w.guest_path, w.bytes, w.host_source_path),
            .screenshot => |s| self.handleScreenshot(s),
            .input => |in| self.handleInput(in),
            .display_set => |d| self.handleDisplaySet(d),
            .snapshot_create => |sn| self.handleSnapshotCreate(sn),
            .stop => |s| self.handleStop(s.force),
            .pause => blk: {
                self.hw.pause();
                break :blk self.okSimple();
            },
            .@"resume" => blk: {
                self.hw.unpause();
                break :blk self.okSimple();
            },
        };
    }

    fn okSimple(self: *ControlServer) ![]u8 {
        return self.alloc.dupe(u8, "{\"ok\":true}\n");
    }

    fn handleStatus(self: *ControlServer) ![]u8 {
        var width = self.display_width.load(.acquire);
        var height = self.display_height.load(.acquire);
        var gen: u64 = 0;
        if (self.hw.gpu) |gpu| {
            if (gpu.lockScanout()) |scan| {
                defer gpu.unlockScanout();
                width = scan.width;
                height = scan.height;
                gen = scan.generation;
            }
        }
        const ips = if (self.hw.qga) |q|
            try q.copyGuestIps(self.alloc)
        else
            try self.alloc.alloc(u8, 0);
        defer self.alloc.free(ips);
        const json = try std.json.Stringify.valueAlloc(self.alloc, .{
            .ok = true,
            .running = self.hw.isRunning(),
            .paused = self.hw.paused.load(.acquire),
            .qga_connected = self.hw.guestManagementReady(),
            .native_agent_ready = self.hw.guestToolsStatus() == .ready,
            .guest_ips = ips,
            .display_width = width,
            .display_height = height,
            .scanout_generation = gen,
        }, .{});
        defer self.alloc.free(json);
        return std.mem.concat(self.alloc, u8, &.{ json, "\n" });
    }

    fn handleExec(self: *ControlServer, req: ctl.ExecRequest) ![]u8 {
        // Prefer QGA guest-exec whenever connected (no serial length limits,
        // exact exit code, separated stdout/stderr, env support).
        if (self.hw.qga) |q| {
            if (q.isConnected()) {
                if (self.execViaQga(q, req)) |resp| {
                    return resp;
                } else |err| switch (err) {
                    error.AgentUnavailable, error.AgentRejected => {
                        log.info("QGA exec unavailable ({}); falling back to console", .{err});
                    },
                    else => return err,
                }
            }
        }
        return self.execViaConsole(req);
    }

    fn execViaQga(self: *ControlServer, q: *qga_mod.Qga, req: ctl.ExecRequest) ![]u8 {
        const io = global.io();
        self.qga_mutex.lockUncancelable(io);
        defer self.qga_mutex.unlock(io);

        if (!q.isConnected()) return error.AgentUnavailable;

        var default_argv: [3][]const u8 = undefined;
        const argv: []const []const u8 = if (req.argv.len > 0)
            req.argv
        else blk: {
            default_argv = .{ "/bin/sh", "-c", req.command orelse return error.InvalidArgument };
            break :blk &default_argv;
        };

        const spawn = try q.execWithOptions(argv, .{
            .env = req.env,
            .capture_output = true,
        });
        try self.waitForQga(q, spawn, 10_000);
        const pid = q.execPid() orelse return error.AgentRejected;

        var waited_ms: u32 = 0;
        while (true) {
            const poll = q.execStatusRequest(pid);
            try self.waitForQga(q, poll, 10_000);
            var result = try q.copyExecResult(self.alloc);
            defer result.deinit(self.alloc);
            if (result.status.exited) {
                const out_b64 = try ctl.encodeBase64Alloc(self.alloc, result.out);
                defer self.alloc.free(out_b64);
                const err_b64 = try ctl.encodeBase64Alloc(self.alloc, result.err);
                defer self.alloc.free(err_b64);
                const json = try std.json.Stringify.valueAlloc(self.alloc, .{
                    .ok = true,
                    .exit_code = result.status.exit_code orelse -1,
                    .stdout_b64 = out_b64,
                    .stderr_b64 = err_b64,
                    .via = "qga",
                    .out_truncated = result.status.out_truncated,
                    .err_truncated = result.status.err_truncated,
                }, .{});
                defer self.alloc.free(json);
                return std.mem.concat(self.alloc, u8, &.{ json, "\n" });
            }
            if (waited_ms >= req.timeout_ms or self.stop.load(.acquire)) {
                return error.Timeout;
            }
            sleepNs(20 * std.time.ns_per_ms);
            waited_ms += 20;
        }
    }

    fn execViaConsole(self: *ControlServer, req: ctl.ExecRequest) ![]u8 {
        const io = global.io();
        self.console_mutex.lockUncancelable(io);
        defer self.console_mutex.unlock(io);

        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const base_cmd = if (req.command) |c|
            c
        else
            try shell.join(arena, req.argv);

        const full_cmd = if (req.env.len == 0) base_cmd else blk: {
            var buf: std.ArrayListUnmanaged(u8) = .empty;
            for (req.env) |entry| {
                const quoted = try shell.quote(arena, entry);
                try buf.appendSlice(arena, "export ");
                try buf.appendSlice(arena, quoted);
                try buf.appendSlice(arena, "; ");
            }
            try buf.appendSlice(arena, base_cmd);
            break :blk buf.items;
        };

        var session = console_exec.Session.init(self.alloc, self.hw);
        defer session.deinit();
        {
            ctl_console_lock.lockUncancelable(io);
            defer ctl_console_lock.unlock(io);
            if (self.stop.load(.acquire)) return error.NotRunning;
            active_ctl_console_session = &session;
            ctl_console_active.store(true, .release);
        }
        defer {
            ctl_console_lock.lockUncancelable(io);
            ctl_console_active.store(false, .release);
            active_ctl_console_session = null;
            ctl_console_lock.unlock(io);
        }

        const result = try session.run(self.alloc, full_cmd, req.timeout_ms);
        defer self.alloc.free(result.output);

        const out_b64 = try ctl.encodeBase64Alloc(self.alloc, result.output);
        defer self.alloc.free(out_b64);
        const json = try std.json.Stringify.valueAlloc(self.alloc, .{
            .ok = true,
            .exit_code = result.exit_code,
            .stdout_b64 = out_b64,
            .stderr_b64 = "",
            .via = "console",
            .out_truncated = false,
            .err_truncated = false,
        }, .{});
        defer self.alloc.free(json);
        return std.mem.concat(self.alloc, u8, &.{ json, "\n" });
    }

    fn handleFileRead(self: *ControlServer, req: ctl.FileReadRequest) ![]u8 {
        const q = self.hw.qga orelse return error.AgentUnavailable;
        const io = global.io();
        self.qga_mutex.lockUncancelable(io);
        defer self.qga_mutex.unlock(io);
        if (!q.isConnected()) return error.AgentUnavailable;

        const open_req = try q.fileOpen(req.guest_path, "rb");
        try self.waitForQga(q, open_req, 10_000);
        const handle = q.fileHandle() orelse return error.AgentRejected;
        defer {
            if (q.fileClose(handle)) |close_req| {
                self.waitForQga(q, close_req, 5_000) catch {};
            } else |_| {}
        }

        const cap = @min(req.max_bytes, ctl.MAX_FILE_BYTES);
        const read_out = try readQgaFileCapped(
            self.alloc,
            q,
            handle,
            cap,
            self,
            waitForQgaAdapter,
        );
        defer self.alloc.free(read_out.bytes);

        const data_b64 = try ctl.encodeBase64Alloc(self.alloc, read_out.bytes);
        defer self.alloc.free(data_b64);
        const json = try std.json.Stringify.valueAlloc(self.alloc, .{
            .ok = true,
            .data_b64 = data_b64,
            .truncated = read_out.truncated,
        }, .{});
        defer self.alloc.free(json);
        return std.mem.concat(self.alloc, u8, &.{ json, "\n" });
    }

    fn handleFileWrite(
        self: *ControlServer,
        guest_path: []const u8,
        bytes: []const u8,
        host_source_path: ?[]const u8,
    ) ![]u8 {
        if (bytes.len > ctl.MAX_FILE_BYTES) return error.PayloadTooLarge;
        if (host_source_path) |src| {
            if (src.len == 0 or src.len > 4096 or std.mem.indexOfScalar(u8, src, 0) != null) {
                return error.InvalidArgument;
            }
        }

        if (self.hw.qga) |q| {
            if (q.isConnected()) {
                const io = global.io();
                self.qga_mutex.lockUncancelable(io);
                defer self.qga_mutex.unlock(io);
                if (q.isConnected()) {
                    const written = try writeQgaFileFromRequest(
                        self.alloc,
                        q,
                        guest_path,
                        bytes,
                        host_source_path,
                        self,
                        waitForQgaAdapter,
                    );
                    const json = try std.json.Stringify.valueAlloc(self.alloc, .{
                        .ok = true,
                        .bytes_written = written,
                        .via = "qga",
                    }, .{});
                    defer self.alloc.free(json);
                    return std.mem.concat(self.alloc, u8, &.{ json, "\n" });
                }
            }
        }

        // Fallback to native guest agent inbox file offer.
        var bytes_written: usize = bytes.len;
        if (host_source_path) |src| {
            const opened = try openRegularHostFile(src);
            defer _ = std.c.close(opened.fd);
            bytes_written = @intCast(@min(opened.size, std.math.maxInt(usize)));
            try self.hw.sendFileToGuest(src);
        } else {
            try stageAndSendInboxFile(self.alloc, guest_path, bytes, self.hw, sendFileAdapter);
        }
        const json = try std.json.Stringify.valueAlloc(self.alloc, .{
            .ok = true,
            .bytes_written = bytes_written,
            .via = "native_inbox",
        }, .{});
        defer self.alloc.free(json);
        return std.mem.concat(self.alloc, u8, &.{ json, "\n" });
    }

    fn handleScreenshot(self: *ControlServer, req: ctl.ScreenshotRequest) ![]u8 {
        if (req.output_path) |out_path| {
            if (out_path.len == 0 or out_path.len > 4096 or
                std.mem.indexOfScalar(u8, out_path, 0) != null)
            {
                return error.InvalidArgument;
            }
        }

        const gpu = self.hw.gpu orelse return error.ScanoutUnavailable;
        self.hw.setFrameReadbackRequired(true);

        var scan_width: u32 = 0;
        var scan_height: u32 = 0;
        var scan_generation: u64 = 0;
        var unchanged = false;
        var bgra_copy: ?[]u8 = null;
        defer if (bgra_copy) |buf| self.alloc.free(buf);

        {
            const scan = gpu.lockScanout() orelse return error.ScanoutUnavailable;
            defer gpu.unlockScanout();

            scan_width = scan.width;
            scan_height = scan.height;
            scan_generation = scan.generation;
            self.display_width.store(scan.width, .release);
            self.display_height.store(scan.height, .release);

            if (req.if_changed_since) |since| {
                if (since == scan.generation) {
                    unchanged = true;
                }
            }
            if (!unchanged) {
                bgra_copy = try copyScanoutBgra(self.alloc, scan);
            }
        }

        if (unchanged) {
            const json = try std.json.Stringify.valueAlloc(self.alloc, .{
                .ok = true,
                .changed = false,
                .generation = scan_generation,
                .width = scan_width,
                .height = scan_height,
                .bytes = @as(usize, 0),
            }, .{});
            defer self.alloc.free(json);
            return std.mem.concat(self.alloc, u8, &.{ json, "\n" });
        }

        const encoded = try ctl.captureScanoutPng(self.alloc, .{
            .data = bgra_copy.?,
            .width = scan_width,
            .height = scan_height,
            .src_x = 0,
            .src_y = 0,
            .full_width = scan_width,
            .full_height = scan_height,
            .generation = scan_generation,
        }, req);
        defer self.alloc.free(encoded.bytes);

        if (req.output_path) |out_path| {
            try writeFileAtomicPrivate(self.alloc, out_path, encoded.bytes);
            const json = try std.json.Stringify.valueAlloc(self.alloc, .{
                .ok = true,
                .changed = true,
                .generation = encoded.generation,
                .width = encoded.width,
                .height = encoded.height,
                .bytes = encoded.bytes.len,
                .output_path = out_path,
            }, .{ .emit_null_optional_fields = false });
            defer self.alloc.free(json);
            return std.mem.concat(self.alloc, u8, &.{ json, "\n" });
        }

        if (encoded.bytes.len > ctl.MAX_SCREENSHOT_PNG_BYTES) {
            return error.PayloadTooLarge;
        }
        const png_b64 = try ctl.encodeBase64Alloc(self.alloc, encoded.bytes);
        defer self.alloc.free(png_b64);
        const json = try std.json.Stringify.valueAlloc(self.alloc, .{
            .ok = true,
            .changed = true,
            .generation = encoded.generation,
            .width = encoded.width,
            .height = encoded.height,
            .bytes = encoded.bytes.len,
            .png_b64 = png_b64,
        }, .{ .emit_null_optional_fields = false });
        defer self.alloc.free(json);
        return std.mem.concat(self.alloc, u8, &.{ json, "\n" });
    }

    fn handleInput(self: *ControlServer, action: ctl.InputAction) ![]u8 {
        switch (action) {
            .type_text => |text| {
                try typeTextInterruptible(
                    text,
                    &self.stop,
                    2 * std.time.ns_per_ms,
                    self.hw,
                    injectKeyAdapter,
                );
            },
            .key => |spec| {
                const combo = try ctl.parseKeyCombo(spec);
                const mods = combo.modifierSlice();
                for (mods) |m| self.hw.injectKey(m, true);
                self.hw.injectKey(combo.key, true);
                sleepNs(25 * std.time.ns_per_ms);
                self.hw.injectKey(combo.key, false);
                var idx = mods.len;
                while (idx > 0) {
                    idx -= 1;
                    self.hw.injectKey(mods[idx], false);
                }
            },
            .mouse_move => |m| {
                const abs = self.pixelToTablet(m.x, m.y);
                self.hw.injectMousePosition(abs.x, abs.y);
            },
            .click => |c| {
                const abs = self.pixelToTablet(c.x, c.y);
                const button_code: u16 = switch (c.button) {
                    .left => 0x110,
                    .right => 0x111,
                    .middle => 0x112,
                };
                self.hw.injectMousePosition(abs.x, abs.y);
                sleepNs(15 * std.time.ns_per_ms);
                var i: u8 = 0;
                while (i < c.count) : (i += 1) {
                    if (self.stop.load(.acquire)) return error.NotRunning;
                    self.hw.injectMouseButton(button_code, true);
                    sleepNs(35 * std.time.ns_per_ms);
                    self.hw.injectMouseButton(button_code, false);
                    sleepNs(45 * std.time.ns_per_ms);
                }
            },
            .scroll => |s| {
                self.hw.injectScroll(s.dx, s.dy);
            },
        }
        return self.okSimple();
    }

    fn pixelToTablet(self: *ControlServer, x: i32, y: i32) struct { x: i32, y: i32 } {
        var disp_w = self.display_width.load(.acquire);
        var disp_h = self.display_height.load(.acquire);
        if (self.hw.gpu) |gpu| {
            if (gpu.lockScanout()) |scan| {
                defer gpu.unlockScanout();
                if (scan.width > 0 and scan.height > 0) {
                    disp_w = scan.width;
                    disp_h = scan.height;
                }
            }
        }
        if (disp_w == 0) disp_w = 1280;
        if (disp_h == 0) disp_h = 800;
        const cx = std.math.clamp(x, 0, @as(i32, @intCast(disp_w)));
        const cy = std.math.clamp(y, 0, @as(i32, @intCast(disp_h)));
        return .{
            .x = @intCast(@divTrunc(@as(i64, cx) * 32767, @as(i64, disp_w))),
            .y = @intCast(@divTrunc(@as(i64, cy) * 32767, @as(i64, disp_h))),
        };
    }

    fn handleDisplaySet(self: *ControlServer, req: ctl.DisplaySetRequest) ![]u8 {
        const pix_w = @as(u64, req.width) * @as(u64, req.scale);
        const pix_h = @as(u64, req.height) * @as(u64, req.scale);
        if (pix_w > ctl.MAX_DISPLAY_DIM or pix_h > ctl.MAX_DISPLAY_DIM) {
            return error.InvalidArgument;
        }
        const target_w: u32 = @intCast(pix_w);
        const target_h: u32 = @intCast(pix_h);
        self.display_width.store(target_w, .release);
        self.display_height.store(target_h, .release);
        self.hw.requestDisplayResize(target_w, target_h);

        const json = try std.json.Stringify.valueAlloc(self.alloc, .{
            .ok = true,
            .width = req.width,
            .height = req.height,
            .scale = req.scale,
        }, .{});
        defer self.alloc.free(json);
        return std.mem.concat(self.alloc, u8, &.{ json, "\n" });
    }

    fn handleSnapshotCreate(self: *ControlServer, req: ctl.SnapshotCreateRequest) ![]u8 {
        var uuid_buf: [36]u8 = undefined;
        const snap_id = req.snapshot_id orelse ctl.generateUuidV4(&uuid_buf);
        const vm_id = req.vm_id orelse self.vm_id;

        const target_dir = if (req.dir) |d|
            try self.alloc.dupe(u8, d)
        else if (self.snapshots_dir) |base|
            try std.fs.path.join(self.alloc, &.{ base, snap_id })
        else blk: {
            const home = std.mem.span(std.c.getenv("HOME") orelse return error.NoHomeDir);
            break :blk try std.fs.path.join(self.alloc, &.{
                home, ".config", "bobrvm", "snapshots", vm_id, snap_id,
            });
        };
        defer self.alloc.free(target_dir);

        try std.Io.Dir.cwd().createDirPath(global.io(), target_dir);
        if (req.quiesced) {
            const io = global.io();
            self.qga_mutex.lockUncancelable(io);
            defer self.qga_mutex.unlock(io);
            try self.hw.snapshotToQuiesced(target_dir);
        } else {
            try self.hw.snapshotTo(target_dir);
        }

        var ts_buf: [20]u8 = undefined;
        const created_at = ctl.formatIso8601Now(&ts_buf);
        const size_bytes = ctl.directorySizeBytes(self.alloc, target_dir);
        try ctl.writeSnapshotJson(self.alloc, target_dir, .{
            .id = snap_id,
            .vm_id = vm_id,
            .name = req.name,
            .created_at = created_at,
            .quiesced = req.quiesced,
            .size_bytes = size_bytes,
        });

        const json = try std.json.Stringify.valueAlloc(self.alloc, .{
            .ok = true,
            .id = snap_id,
            .vm_id = vm_id,
            .name = req.name,
            .created_at = created_at,
            .quiesced = req.quiesced,
            .size_bytes = size_bytes,
            .dir = target_dir,
        }, .{});
        defer self.alloc.free(json);
        return std.mem.concat(self.alloc, u8, &.{ json, "\n" });
    }

    fn handleStop(self: *ControlServer, force: bool) ![]u8 {
        if (force or !self.hw.guestManagementReady()) {
            self.hw.requestStop();
        } else {
            self.hw.requestGuestShutdown();
        }
        return self.okSimple();
    }

    fn waitForQgaAdapter(
        self: *ControlServer,
        q: *qga_mod.Qga,
        req: qga_mod.Qga.WatchedRequest,
        timeout_ms: u32,
    ) !void {
        return self.waitForQga(q, req, timeout_ms);
    }

    fn sendFileAdapter(hw: *machine.Machine, path: []const u8) !void {
        return hw.sendFileToGuest(path);
    }

    fn injectKeyAdapter(hw: *machine.Machine, keycode: u16, pressed: bool) void {
        hw.injectKey(keycode, pressed);
    }

    fn waitForQga(
        self: *ControlServer,
        q: *qga_mod.Qga,
        req: qga_mod.Qga.WatchedRequest,
        timeout_ms: u32,
    ) !void {
        var waited_ms: u32 = 0;
        while (!q.watchedResponseReady(req)) {
            if (!self.hw.isRunning() or self.stop.load(.acquire)) return error.AgentUnavailable;
            if (waited_ms >= timeout_ms) return error.Timeout;
            sleepNs(10 * std.time.ns_per_ms);
            waited_ms += 10;
        }
        if (q.watchedResponseFailed(req)) return error.AgentRejected;
    }
};

test "runner: stageAndSendInboxFile enforces 0o700 dir, 0o600 file, cleans up on error and streams after unlink" {
    const agent_native = @import("../agent/native.zig");
    const callback = @import("../callback.zig");
    const testing = std.testing;

    // 1) Error path: send_fn fails (e.g. native_agent == null) -> file & dir are cleaned up.
    const FailCtx = struct {
        seen_path: ?[]u8 = null,
        seen_dir: ?[]u8 = null,
        dir_mode: std.c.mode_t = 0,
        file_mode: std.c.mode_t = 0,

        fn send(self: *@This(), path: []const u8) anyerror!void {
            self.seen_path = try testing.allocator.dupe(u8, path);
            if (std.fs.path.dirname(path)) |d| {
                self.seen_dir = try testing.allocator.dupe(u8, d);
                const d_z = try testing.allocator.dupeSentinel(u8, d, 0);
                defer testing.allocator.free(d_z);
                var dst: std.c.Stat = undefined;
                if (std.c.fstatat(std.c.AT.FDCWD, d_z, &dst, std.c.AT.SYMLINK_NOFOLLOW) == 0) {
                    self.dir_mode = dst.mode & 0o777;
                }
            }
            const p_z = try testing.allocator.dupeSentinel(u8, path, 0);
            defer testing.allocator.free(p_z);
            var fst: std.c.Stat = undefined;
            if (std.c.fstatat(std.c.AT.FDCWD, p_z, &fst, std.c.AT.SYMLINK_NOFOLLOW) == 0) {
                self.file_mode = fst.mode & 0o777;
            }
            return error.AgentUnavailable;
        }
    };
    var fail_ctx: FailCtx = .{};
    defer {
        if (fail_ctx.seen_path) |p| testing.allocator.free(p);
        if (fail_ctx.seen_dir) |d| testing.allocator.free(d);
    }
    try testing.expectError(
        error.AgentUnavailable,
        stageAndSendInboxFile(testing.allocator, "/tmp/secret.bin", "topsecret", &fail_ctx, FailCtx.send),
    );
    try testing.expectEqual(@as(std.c.mode_t, 0o700), fail_ctx.dir_mode);
    try testing.expectEqual(@as(std.c.mode_t, 0o600), fail_ctx.file_mode);
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openFileAbsolute(global.io(), fail_ctx.seen_path.?, .{}),
    );
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openDirAbsolute(global.io(), fail_ctx.seen_dir.?, .{}),
    );

    // 2) Success path with real agent.Native: staged file is unlinked on return,
    //    yet Native still streams all bytes from its open fd when guest accepts!
    const Sink = struct {
        frames: std.ArrayListUnmanaged(u8) = .empty,
        fn send(data: []const u8, ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.frames.appendSlice(testing.allocator, data) catch {};
        }
    };
    var sink: Sink = .{};
    defer sink.frames.deinit(testing.allocator);

    var native = agent_native.Native.init(
        testing.allocator,
        callback.Binding1([]const u8, void).initRaw(Sink.send, &sink),
        .{ .capabilities = agent_native.HostCapability.file_transfer },
    );
    defer native.deinit();

    // Negotiate file_transfer capability with a guest hello.
    var hello_payload: [8]u8 = undefined;
    std.mem.writeInt(u64, &hello_payload, agent_native.HostCapability.file_transfer, .little);
    var hello_buf: [64]u8 = undefined;
    const hello_frame = try agent_native.encode(&hello_buf, .{
        .kind = .hello,
        .request_id = 1,
        .payload = &hello_payload,
    });
    native.feed(hello_frame);
    sink.frames.clearRetainingCapacity();

    const OfferCtx = struct {
        native: *agent_native.Native,
        seen_path: ?[]u8 = null,
        seen_dir: ?[]u8 = null,
        fn offer(self: *@This(), path: []const u8) anyerror!void {
            self.seen_path = try testing.allocator.dupe(u8, path);
            if (std.fs.path.dirname(path)) |d| self.seen_dir = try testing.allocator.dupe(u8, d);
            try self.native.offerFile(path);
        }
    };
    var offer_ctx: OfferCtx = .{ .native = &native };
    defer {
        if (offer_ctx.seen_path) |p| testing.allocator.free(p);
        if (offer_ctx.seen_dir) |d| testing.allocator.free(d);
    }

    const payload_data = "inbox-payload-after-unlink";
    try stageAndSendInboxFile(testing.allocator, "/guest/note.txt", payload_data, &offer_ctx, OfferCtx.offer);

    // Path and directory must already be removed from disk.
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openFileAbsolute(global.io(), offer_ctx.seen_path.?, .{}),
    );
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openDirAbsolute(global.io(), offer_ctx.seen_dir.?, .{}),
    );

    // Decode the offer frame to get request_id, then send file_accept(0) and verify chunk arrives.
    var dec = agent_native.Decoder.init(testing.allocator);
    defer dec.deinit();
    const offer_frame = (try dec.feed(sink.frames.items)).?;
    try testing.expectEqual(agent_native.MessageKind.file_offer, offer_frame.kind);
    const req_id = offer_frame.request_id;
    sink.frames.clearRetainingCapacity();

    var ack_payload: [8]u8 = undefined;
    std.mem.writeInt(u64, &ack_payload, 0, .little);
    var ack_buf: [64]u8 = undefined;
    const ack_frame = try agent_native.encode(&ack_buf, .{
        .kind = .file_accept,
        .request_id = req_id,
        .payload = &ack_payload,
    });
    native.feed(ack_frame);

    const chunk_frame = (try dec.feed(sink.frames.items)).?;
    try testing.expectEqual(agent_native.MessageKind.file_chunk, chunk_frame.kind);
    const decoded_chunk = try agent_native.FileChunk.decode(chunk_frame.payload);
    try testing.expectEqualStrings(payload_data, decoded_chunk.data);
}

test "runner: writeQgaFileBytes handles short writes and rejects zero or oversized counts" {
    const callback = @import("../callback.zig");
    const testing = std.testing;

    const MockQga = struct {
        q: *qga_mod.Qga = undefined,
        counts: []const usize,
        idx: usize = 0,
        captured: std.ArrayListUnmanaged(u8) = .empty,

        fn send(data: []const u8, ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const trimmed = std.mem.trimEnd(u8, data, "\n");
            const parsed = std.json.parseFromSlice(std.json.Value, testing.allocator, trimmed, .{}) catch return;
            defer parsed.deinit();
            const id = parsed.value.object.get("id").?.integer;
            const args = parsed.value.object.get("arguments").?.object;
            const b64 = args.get("buf-b64").?.string;
            const raw = ctl.decodeBase64Bounded(testing.allocator, b64, 1024) catch return;
            defer testing.allocator.free(raw);

            const reported = self.counts[self.idx];
            self.idx += 1;
            const take = @min(reported, raw.len);
            self.captured.appendSlice(testing.allocator, raw[0..take]) catch {};

            var resp_buf: [128]u8 = undefined;
            const resp = std.fmt.bufPrint(
                &resp_buf,
                "{{\"return\":{{\"count\":{d},\"eof\":false}},\"id\":{d}}}\n",
                .{ reported, id },
            ) catch return;
            self.q.feed(resp);
        }

        fn wait(_: *@This(), q: *qga_mod.Qga, req: qga_mod.Qga.WatchedRequest, _: u32) anyerror!void {
            if (!q.watchedResponseReady(req)) return error.Timeout;
            if (q.watchedResponseFailed(req)) return error.AgentRejected;
        }
    };

    // Short write: 10 bytes written across two QGA calls (count=4, then count=6).
    {
        var mock: MockQga = .{ .counts = &.{ 4, 6 } };
        defer mock.captured.deinit(testing.allocator);
        var q = qga_mod.Qga.init(
            testing.allocator,
            callback.Binding1([]const u8, void).initRaw(MockQga.send, &mock),
        );
        defer q.deinit();
        mock.q = &q;

        const written = try writeQgaFileBytes(&q, 1, "0123456789", &mock, MockQga.wait);
        try testing.expectEqual(@as(usize, 10), written);
        try testing.expectEqual(@as(usize, 2), mock.idx);
        try testing.expectEqualStrings("0123456789", mock.captured.items);
    }

    // Zero count must fail cleanly instead of looping forever.
    {
        var mock: MockQga = .{ .counts = &.{0} };
        defer mock.captured.deinit(testing.allocator);
        var q = qga_mod.Qga.init(
            testing.allocator,
            callback.Binding1([]const u8, void).initRaw(MockQga.send, &mock),
        );
        defer q.deinit();
        mock.q = &q;
        try testing.expectError(
            error.ProtocolError,
            writeQgaFileBytes(&q, 1, "abc", &mock, MockQga.wait),
        );
    }

    // Oversized count (> chunk_len) must fail cleanly.
    {
        var mock: MockQga = .{ .counts = &.{99} };
        defer mock.captured.deinit(testing.allocator);
        var q = qga_mod.Qga.init(
            testing.allocator,
            callback.Binding1([]const u8, void).initRaw(MockQga.send, &mock),
        );
        defer q.deinit();
        mock.q = &q;
        try testing.expectError(
            error.ProtocolError,
            writeQgaFileBytes(&q, 1, "abc", &mock, MockQga.wait),
        );
    }
}

test "runner: readQgaFileCapped distinguishes exact-cap EOF from truncation" {
    const callback = @import("../callback.zig");
    const testing = std.testing;

    const MockReader = struct {
        q: *qga_mod.Qga = undefined,
        file_bytes: []const u8,
        offset: usize = 0,
        eager_eof: bool = false,

        fn send(data: []const u8, ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const trimmed = std.mem.trimEnd(u8, data, "\n");
            const parsed = std.json.parseFromSlice(std.json.Value, testing.allocator, trimmed, .{}) catch return;
            defer parsed.deinit();
            const id = parsed.value.object.get("id").?.integer;
            const count: usize = @intCast(parsed.value.object.get("arguments").?.object.get("count").?.integer);

            const rem = self.file_bytes.len - self.offset;
            const take = @min(count, rem);
            const slice = self.file_bytes[self.offset .. self.offset + take];
            self.offset += take;
            // Simulate POSIX fread: eof is only true once a read hits 0 remaining bytes.
            const eof = if (self.eager_eof) self.offset >= self.file_bytes.len else take == 0;
            const b64 = ctl.encodeBase64Alloc(testing.allocator, slice) catch return;
            defer testing.allocator.free(b64);
            const resp = std.fmt.allocPrint(
                testing.allocator,
                "{{\"return\":{{\"count\":{d},\"buf-b64\":\"{s}\",\"eof\":{s}}},\"id\":{d}}}\n",
                .{ take, b64, if (eof) "true" else "false", id },
            ) catch return;
            defer testing.allocator.free(resp);
            self.q.feed(resp);
        }

        fn wait(_: *@This(), q: *qga_mod.Qga, req: qga_mod.Qga.WatchedRequest, _: u32) anyerror!void {
            if (!q.watchedResponseReady(req)) return error.Timeout;
            if (q.watchedResponseFailed(req)) return error.AgentRejected;
        }
    };

    // File size == cap (10 bytes), first read reports eof=false -> 1-byte probe returns 0 -> truncated=false!
    {
        var mock: MockReader = .{ .file_bytes = "0123456789" };
        var q = qga_mod.Qga.init(
            testing.allocator,
            callback.Binding1([]const u8, void).initRaw(MockReader.send, &mock),
        );
        defer q.deinit();
        mock.q = &q;

        const out = try readQgaFileCapped(testing.allocator, &q, 1, 10, &mock, MockReader.wait);
        defer testing.allocator.free(out.bytes);
        try testing.expectEqualStrings("0123456789", out.bytes);
        try testing.expect(!out.truncated);
    }

    // File size == cap + 1 (11 bytes) -> 1-byte probe returns 1 byte -> truncated=true!
    {
        var mock: MockReader = .{ .file_bytes = "0123456789X" };
        var q = qga_mod.Qga.init(
            testing.allocator,
            callback.Binding1([]const u8, void).initRaw(MockReader.send, &mock),
        );
        defer q.deinit();
        mock.q = &q;

        const out = try readQgaFileCapped(testing.allocator, &q, 1, 10, &mock, MockReader.wait);
        defer testing.allocator.free(out.bytes);
        try testing.expectEqualStrings("0123456789", out.bytes);
        try testing.expect(out.truncated);
    }
}

test "runner: copyScanoutBgra reads directly from macOS IOSurface when scan.data is empty" {
    if (comptime builtin.os.tag != .macos) return;
    const iosurface = @import("../gpu/iosurface.zig");
    const testing = std.testing;

    // Odd width exercises padded bytes-per-row stride handling.
    const w: u32 = 17;
    const h: u32 = 4;
    const surf = iosurface.IOSurface.createBGRAPadded(w, h) orelse return error.SkipZigTest;
    defer surf.release();

    const base = IOSurfaceApi.IOSurfaceGetBaseAddress(surf.ref) orelse return error.SkipZigTest;
    const bpr = IOSurfaceApi.IOSurfaceGetBytesPerRow(surf.ref);
    const mutable_base: [*]u8 = @constCast(base);
    for (0..h) |y| {
        for (0..w) |x| {
            const off = y * bpr + x * 4;
            mutable_base[off + 0] = @intCast(x);
            mutable_base[off + 1] = @intCast(y);
            mutable_base[off + 2] = 0xAA;
            mutable_base[off + 3] = 0xFF;
        }
    }

    const copied = try copyScanoutBgra(testing.allocator, .{
        .data = &.{},
        .width = w,
        .height = h,
        .full_width = w,
        .full_height = h,
        .generation = 1,
        .surface = surf.ref,
    });
    defer testing.allocator.free(copied);
    try testing.expectEqual(@as(usize, w * h * 4), copied.len);
    for (0..h) |y| {
        for (0..w) |x| {
            const off = (y * w + x) * 4;
            try testing.expectEqual(@as(u8, @intCast(x)), copied[off + 0]);
            try testing.expectEqual(@as(u8, @intCast(y)), copied[off + 1]);
            try testing.expectEqual(@as(u8, 0xAA), copied[off + 2]);
            try testing.expectEqual(@as(u8, 0xFF), copied[off + 3]);
        }
    }
}

test "runner: cancelActiveCtlConsoleSession unblocks execViaConsole during ControlServer.deinit" {
    const testing = std.testing;

    const NoopTransport = struct {
        fn write(_: *anyopaque, _: []const u8) void {}
        fn waitReady(_: *anyopaque, _: u64) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    var session = console_exec.Session.initTransport(testing.allocator, .{
        .context = &dummy,
        .write = NoopTransport.write,
        .wait_ready = NoopTransport.waitReady,
    });
    defer session.deinit();

    const Worker = struct {
        session: *console_exec.Session,
        started: std.atomic.Value(bool) = .init(false),
        got_cancelled: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            const io = global.io();
            {
                ctl_console_lock.lockUncancelable(io);
                active_ctl_console_session = self.session;
                ctl_console_active.store(true, .release);
                ctl_console_lock.unlock(io);
            }
            defer {
                ctl_console_lock.lockUncancelable(io);
                ctl_console_active.store(false, .release);
                active_ctl_console_session = null;
                ctl_console_lock.unlock(io);
            }
            self.started.store(true, .release);
            if (self.session.run(testing.allocator, "sleep 30", 30_000)) |res| {
                testing.allocator.free(res.output);
            } else |err| {
                if (err == error.ExecCancelled) self.got_cancelled.store(true, .release);
            }
        }
    };

    var worker: Worker = .{ .session = &session };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    while (!worker.started.load(.acquire)) sleepNs(1 * std.time.ns_per_ms);
    sleepNs(10 * std.time.ns_per_ms);

    const t0: u64 = @intCast(std.Io.Clock.awake.now(global.io()).nanoseconds);
    cancelActiveCtlConsoleSession();
    thread.join();
    const elapsed_ms = (@as(u64, @intCast(std.Io.Clock.awake.now(global.io()).nanoseconds)) - t0) / std.time.ns_per_ms;

    try testing.expect(worker.got_cancelled.load(.acquire));
    try testing.expect(elapsed_ms < 1000);
}

test "runner: typeTextInterruptible honors stop flag mid-string" {
    const testing = std.testing;

    const Recorder = struct {
        stop: *std.atomic.Value(bool),
        presses: usize = 0,

        fn inject(self: *@This(), _: u16, pressed: bool) void {
            if (pressed) {
                self.presses += 1;
                if (self.presses == 3) self.stop.store(true, .release);
            }
        }
    };

    var stop = std.atomic.Value(bool).init(false);
    var rec: Recorder = .{ .stop = &stop };
    try testing.expectError(
        error.NotRunning,
        typeTextInterruptible("abcdefghij", &stop, 0, &rec, Recorder.inject),
    );
    try testing.expectEqual(@as(usize, 3), rec.presses);
}

test "runner: writeFileAtomicPrivate enforces 0o600 mode and rejects symlinks" {
    const testing = std.testing;
    const Um = struct {
        extern "c" fn umask(mask: std.c.mode_t) std.c.mode_t;
    };
    const old_umask = Um.umask(0o002);
    defer _ = Um.umask(old_umask);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(global.io(), &dir_buf);
    const dir = dir_buf[0..dir_len];

    const out_path = try std.fs.path.join(testing.allocator, &.{ dir, "shot.png" });
    defer testing.allocator.free(out_path);
    try writeFileAtomicPrivate(testing.allocator, out_path, "PNG-DATA-1");

    const out_z = try testing.allocator.dupeSentinel(u8, out_path, 0);
    defer testing.allocator.free(out_z);
    const mode = try lstatModeNoFollow(out_z);
    try testing.expectEqual(@as(std.c.mode_t, 0o600), mode & 0o777);

    // Overwriting existing file atomically replaces contents and preserves 0o600.
    try writeFileAtomicPrivate(testing.allocator, out_path, "PNG-DATA-2");
    const content = try readHostFileBounded(testing.allocator, out_path, 1024);
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("PNG-DATA-2", content);
    try testing.expectEqual(@as(std.c.mode_t, 0o600), (try lstatModeNoFollow(out_z)) & 0o777);

    // Symlink (with or without trailing slash) must be rejected without touching target.
    const target_path = try std.fs.path.join(testing.allocator, &.{ dir, "victim.txt" });
    defer testing.allocator.free(target_path);
    try writeFileAtomicPrivate(testing.allocator, target_path, "ORIGINAL");
    const target_z = try testing.allocator.dupeSentinel(u8, target_path, 0);
    defer testing.allocator.free(target_z);

    const sym_path = try std.fs.path.join(testing.allocator, &.{ dir, "link.png" });
    defer testing.allocator.free(sym_path);
    const sym_z = try testing.allocator.dupeSentinel(u8, sym_path, 0);
    defer testing.allocator.free(sym_z);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(target_z, sym_z));

    try testing.expectError(
        error.InvalidArgument,
        writeFileAtomicPrivate(testing.allocator, sym_path, "CLOBBER"),
    );
    const sym_slash = try std.fmt.allocPrint(testing.allocator, "{s}/", .{sym_path});
    defer testing.allocator.free(sym_slash);
    try testing.expectError(
        error.InvalidArgument,
        writeFileAtomicPrivate(testing.allocator, sym_slash, "CLOBBER"),
    );

    const victim_after = try readHostFileBounded(testing.allocator, target_path, 1024);
    defer testing.allocator.free(victim_after);
    try testing.expectEqualStrings("ORIGINAL", victim_after);
}

test "runner: writeQgaFileFromRequest reads host_source_path and rejects oversized files before open" {
    const callback = @import("../callback.zig");
    const testing = std.testing;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(global.io(), &dir_buf);
    const dir = dir_buf[0..dir_len];

    const src_path = try std.fs.path.join(testing.allocator, &.{ dir, "payload.bin" });
    defer testing.allocator.free(src_path);
    try writeFileAtomicPrivate(testing.allocator, src_path, "from-host-source-file");

    const MockQgaFile = struct {
        q: *qga_mod.Qga = undefined,
        opens: usize = 0,
        closes: usize = 0,
        captured: std.ArrayListUnmanaged(u8) = .empty,

        fn send(data: []const u8, ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const trimmed = std.mem.trimEnd(u8, data, "\n");
            const parsed = std.json.parseFromSlice(std.json.Value, testing.allocator, trimmed, .{}) catch return;
            defer parsed.deinit();
            const obj = parsed.value.object;
            const exec_name = obj.get("execute").?.string;
            const id = obj.get("id").?.integer;
            var resp_buf: [128]u8 = undefined;
            if (std.mem.eql(u8, exec_name, "guest-file-open")) {
                self.opens += 1;
                const resp = std.fmt.bufPrint(&resp_buf, "{{\"return\":77,\"id\":{d}}}\n", .{id}) catch return;
                self.q.feed(resp);
            } else if (std.mem.eql(u8, exec_name, "guest-file-write")) {
                const b64 = obj.get("arguments").?.object.get("buf-b64").?.string;
                const raw = ctl.decodeBase64Bounded(testing.allocator, b64, ctl.MAX_FILE_BYTES) catch return;
                defer testing.allocator.free(raw);
                self.captured.appendSlice(testing.allocator, raw) catch {};
                const resp = std.fmt.bufPrint(
                    &resp_buf,
                    "{{\"return\":{{\"count\":{d},\"eof\":false}},\"id\":{d}}}\n",
                    .{ raw.len, id },
                ) catch return;
                self.q.feed(resp);
            } else if (std.mem.eql(u8, exec_name, "guest-file-close")) {
                self.closes += 1;
                const resp = std.fmt.bufPrint(&resp_buf, "{{\"return\":{{}},\"id\":{d}}}\n", .{id}) catch return;
                self.q.feed(resp);
            }
        }

        fn wait(_: *@This(), q: *qga_mod.Qga, req: qga_mod.Qga.WatchedRequest, _: u32) anyerror!void {
            if (!q.watchedResponseReady(req)) return error.Timeout;
            if (q.watchedResponseFailed(req)) return error.AgentRejected;
        }
    };

    var mock: MockQgaFile = .{};
    defer mock.captured.deinit(testing.allocator);
    var q = qga_mod.Qga.init(
        testing.allocator,
        callback.Binding1([]const u8, void).initRaw(MockQgaFile.send, &mock),
    );
    defer q.deinit();
    mock.q = &q;

    const written = try writeQgaFileFromRequest(
        testing.allocator,
        &q,
        "/guest/dest.bin",
        &.{},
        src_path,
        &mock,
        MockQgaFile.wait,
    );
    try testing.expectEqual(@as(usize, "from-host-source-file".len), written);
    try testing.expectEqual(@as(usize, 1), mock.opens);
    try testing.expectEqual(@as(usize, 1), mock.closes);
    try testing.expectEqualStrings("from-host-source-file", mock.captured.items);

    // Oversized host_source_path (> MAX_FILE_BYTES) must fail before opening guest file.
    const big_path = try std.fs.path.join(testing.allocator, &.{ dir, "oversized.bin" });
    defer testing.allocator.free(big_path);
    const big_z = try testing.allocator.dupeSentinel(u8, big_path, 0);
    defer testing.allocator.free(big_z);
    const big_fd = std.c.open(
        big_z,
        .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true },
        @as(std.c.mode_t, 0o600),
    );
    try testing.expect(big_fd >= 0);
    defer _ = std.c.close(big_fd);
    try testing.expectEqual(@as(c_int, 0), std.c.ftruncate(big_fd, @intCast(ctl.MAX_FILE_BYTES + 1)));

    const opens_before = mock.opens;
    try testing.expectError(
        error.PayloadTooLarge,
        writeQgaFileFromRequest(
            testing.allocator,
            &q,
            "/guest/never.bin",
            &.{},
            big_path,
            &mock,
            MockQgaFile.wait,
        ),
    );
    try testing.expectEqual(opens_before, mock.opens);
}

test "runner: copyScanoutBgra rejects oversized full_width*full_height without u64 overflow" {
    const testing = std.testing;
    const dummy: [64]u8 = @splat(0);
    try testing.expectError(error.InvalidRegion, copyScanoutBgra(testing.allocator, .{
        .data = &dummy,
        .width = 16,
        .height = 16,
        .full_width = 0x8000_0000,
        .full_height = 0x8000_0000,
        .generation = 1,
    }));
}

test "runner: ControlServer.deinit exits in under 250ms with an idle client connected" {
    const testing = std.testing;
    var rand_bytes: [8]u8 = undefined;
    global.io().random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    var sock_buf: [64]u8 = undefined;
    const sock_path = try std.fmt.bufPrint(&sock_buf, "/tmp/brvm-idle-{s}.sock", .{hex});

    const listen_fd = try ctl.bindUnixListener(sock_path);
    const srv = try testing.allocator.create(ControlServer);
    srv.* = .{
        .alloc = testing.allocator,
        .hw = undefined,
        .socket_path = try testing.allocator.dupe(u8, sock_path),
        .vm_id = try testing.allocator.dupe(u8, "idle-test"),
        .snapshots_dir = null,
        .listen_fd = listen_fd,
        .display_width = std.atomic.Value(u32).init(1280),
        .display_height = std.atomic.Value(u32).init(800),
    };
    srv.thread = try std.Thread.spawn(
        .{ .stack_size = input_stack_size_bytes },
        ControlServer.serveLoop,
        .{srv},
    );

    // Connect an idle client that never sends a request line.
    const client_fd = try ctl.connectUnixSocket(sock_path);
    defer net_compat.socketClose(client_fd);
    // Allow serveLoop to accept and enter handleClient -> readSocketLine.
    sleepNs(80 * std.time.ns_per_ms);

    const t0: u64 = @intCast(std.Io.Clock.awake.now(global.io()).nanoseconds);
    srv.deinit();
    const elapsed_ms = (@as(u64, @intCast(std.Io.Clock.awake.now(global.io()).nanoseconds)) - t0) / std.time.ns_per_ms;
    try testing.expect(elapsed_ms < 250);
}

test "runner: isSafeInboxBasename rejects control chars and oversized names" {
    const testing = std.testing;
    try testing.expect(isSafeInboxBasename("report.txt"));
    try testing.expect(!isSafeInboxBasename(""));
    try testing.expect(!isSafeInboxBasename("."));
    try testing.expect(!isSafeInboxBasename(".."));
    try testing.expect(!isSafeInboxBasename("bad\nname"));
    try testing.expect(!isSafeInboxBasename("bad\x1bname"));
    try testing.expect(!isSafeInboxBasename("bad\x7fname"));
    const long_name: [256]u8 = @splat('a');
    try testing.expect(!isSafeInboxBasename(&long_name));
    const ok_name: [255]u8 = @splat('a');
    try testing.expect(isSafeInboxBasename(&ok_name));
}

test "runner: readHostFileBounded rejects FIFO without blocking and rejects directories" {
    const testing = std.testing;
    const fifo_ext = struct {
        extern "c" fn mkfifo([*:0]const u8, std.c.mode_t) c_int;
    };

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(global.io(), ".", testing.allocator);
    defer testing.allocator.free(dir);

    const fifo_path = try std.fs.path.join(testing.allocator, &.{ dir, "pipe.fifo" });
    defer testing.allocator.free(fifo_path);
    const fifo_z = try testing.allocator.dupeSentinel(u8, fifo_path, 0);
    defer testing.allocator.free(fifo_z);
    try testing.expectEqual(@as(c_int, 0), fifo_ext.mkfifo(fifo_z, 0o600));

    try testing.expectError(
        error.InvalidArgument,
        readHostFileBounded(testing.allocator, fifo_path, 1024),
    );
    try testing.expectError(
        error.InvalidArgument,
        readHostFileBounded(testing.allocator, dir, 1024),
    );
}

test "runner: readQgaFileCapped honors QGA count smaller than decoded buf-b64" {
    const testing = std.testing;
    const MockWait = struct {
        responses: []const []const u8,
        idx: usize = 0,

        fn wait(self: *@This(), q: *qga_mod.Qga, req: qga_mod.Qga.WatchedRequest, _: u32) !void {
            if (self.idx >= self.responses.len) return error.Unexpected;
            const raw = self.responses[self.idx];
            self.idx += 1;
            var line_buf: [256]u8 = undefined;
            const line = try std.fmt.bufPrint(&line_buf, "{{\"return\":{s},\"id\":{d}}}\n", .{ raw, req.id });
            q.feed(line);
        }
    };
    const noopSend = struct {
        fn send(_: []const u8, _: ?*anyopaque) void {}
    }.send;

    // 1) count < decoded buf-b64 length ("aGVsbG8=" decodes to "hello", count = 3 -> "hel").
    {
        var q = qga_mod.Qga.init(testing.allocator, qga_mod.Send.initRaw(noopSend, null));
        defer q.deinit();
        var mock: MockWait = .{
            .responses = &.{
                "{\"count\":3,\"buf-b64\":\"aGVsbG8=\",\"eof\":true}",
            },
        };
        const res = try readQgaFileCapped(testing.allocator, &q, 1, 64, &mock, MockWait.wait);
        defer testing.allocator.free(res.bytes);
        try testing.expectEqualStrings("hel", res.bytes);
        try testing.expect(!res.truncated);
    }

    // 2) count == 0 with non-empty buf-b64 padding yields empty slice and truncated == false.
    {
        var q = qga_mod.Qga.init(testing.allocator, qga_mod.Send.initRaw(noopSend, null));
        defer q.deinit();
        var mock: MockWait = .{
            .responses = &.{
                "{\"count\":0,\"buf-b64\":\"aGVsbG8=\",\"eof\":true}",
            },
        };
        const res = try readQgaFileCapped(testing.allocator, &q, 1, 64, &mock, MockWait.wait);
        defer testing.allocator.free(res.bytes);
        try testing.expectEqualStrings("", res.bytes);
        try testing.expect(!res.truncated);
    }

    // 3) Exact-cap read followed by count == 0 probe with padding bytes reports truncated == false.
    {
        var q = qga_mod.Qga.init(testing.allocator, qga_mod.Send.initRaw(noopSend, null));
        defer q.deinit();
        var mock: MockWait = .{
            .responses = &.{
                "{\"count\":3,\"buf-b64\":\"aGVsbG8=\",\"eof\":false}",
                "{\"count\":0,\"buf-b64\":\"eA==\",\"eof\":true}",
            },
        };
        const res = try readQgaFileCapped(testing.allocator, &q, 1, 3, &mock, MockWait.wait);
        defer testing.allocator.free(res.bytes);
        try testing.expectEqualStrings("hel", res.bytes);
        try testing.expect(!res.truncated);
    }
}
