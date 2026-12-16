//! `bobrvm up` - Boot the project described by the nearest bobrvm.toml.
//!
//! The first `up` cold-boots the VM. Quitting with the console's
//! suspend command (Ctrl-B z) writes the machine state to the
//! project's warm image, so every later `up` resumes it in place of
//! booting. `up --fresh` discards the warm image and boots cold.

const std = @import("std");
const Allocator = std.mem.Allocator;

const global = @import("../global.zig");
const project = @import("project.zig");
const runner = @import("runner.zig");
const vz = @import("vz.zig");

const log = std.log.scoped(.cli);

extern "c" fn setsid() std.c.pid_t;
extern "c" fn getsid(pid: std.c.pid_t) std.c.pid_t;
extern "c" fn kill(pid: std.c.pid_t, signal: c_int) c_int;

const SIGTERM: c_int = 15;

pub const Options = struct {
    fresh: bool = false,
    detach: bool = false,
    detached_child: bool = false,
    json: bool = false,
};

pub const JsonOutput = struct {
    status: []const u8,
    name: []const u8,
    detached: bool,
    pid: ?std.c.pid_t = null,
    state_dir: []const u8,
    console_log: ?[]const u8 = null,
    warm_state: bool = false,
};

pub fn parseArgs(args: anytype) !?Options {
    var opts = Options{};
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return null;
        } else if (std.mem.eql(u8, arg, "--fresh")) {
            opts.fresh = true;
        } else if (std.mem.eql(u8, arg, "--detach") or std.mem.eql(u8, arg, "-d")) {
            opts.detach = true;
        } else if (std.mem.eql(u8, arg, "--detached-child")) {
            opts.detached_child = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            opts.json = true;
        } else {
            log.warn("unknown argument: {s}", .{arg});
            return error.InvalidArgument;
        }
    }
    return opts;
}

pub fn execute(
    alloc: Allocator,
    args: *std.process.Args.Iterator,
    environ: std.process.Environ,
) !void {
    const opts = (try parseArgs(args)) orelse {
        printHelp();
        return;
    };
    if (opts.detached_child) try detachSession();

    // Everything project-related (paths, config strings) lives in one
    // arena that outlives the whole run; runner.run only borrows.
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cwd_buf: [1024]u8 = undefined;
    const cwd_ptr = std.c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.NoCwd;
    const cwd = std.mem.span(@as([*:0]u8, @ptrCast(cwd_ptr)));

    const root = (try project.findRoot(arena, cwd)) orelse {
        log.err("no {s} found in {s} or any parent directory", .{ project.FILE_NAME, cwd });
        if (!opts.json) printHelp();
        return error.NoProjectFile;
    };

    var proj = try project.load(arena, root);
    return startProjectWithOptions(
        alloc,
        arena,
        &proj,
        opts.fresh,
        opts.detach,
        opts.json,
        environ,
        &.{ "up", "--detached-child" },
    );
}

pub fn detachSession() !void {
    if (setsid() < 0) return error.DetachFailed;
}

/// Start an already loaded project. `detached_args` are passed to the
/// background copy after the parent records its pid and returns.
pub fn startProject(
    alloc: Allocator,
    arena: Allocator,
    proj: *project.Project,
    fresh: bool,
    detach: bool,
    environ: std.process.Environ,
    detached_args: []const []const u8,
) !void {
    return startProjectWithOptions(
        alloc,
        arena,
        proj,
        fresh,
        detach,
        false,
        environ,
        detached_args,
    );
}

fn validateStartOptions(engine: project.Engine, detach: bool, json_output: bool) !void {
    if (engine == .vz and !detach and json_output) {
        return error.InvalidArgument;
    }
}

fn buildNativeRunOptions(json_output: bool) runner.RunOptions {
    return .{ .console_to_stderr = json_output };
}

fn runNativeLoop(
    alloc: Allocator,
    config: *const @import("Config.zig"),
    json_output: bool,
    run_once: anytype,
    requested_reset: anytype,
) !void {
    // Mirror runner.run's PSCI SYSTEM_RESET reboot loop while routing guest
    // console output to stderr whenever --json owns stdout.
    const options = buildNativeRunOptions(json_output);
    var current = config.*;
    while (true) {
        try run_once(alloc, &current, options);
        if (!requested_reset()) return;
        if (current.restore_path != null) return;
        if (current.disk2_path != null and std.c.getenv("BOBRVM_EJECT_DISK2_ON_RESET") != null) {
            log.info("ejecting --disk2 after reset", .{});
            current.disk2_path = null;
        }
        log.info("guest requested a reset: rebooting", .{});
    }
}

fn startProjectWithOptions(
    alloc: Allocator,
    arena: Allocator,
    proj: *project.Project,
    fresh: bool,
    detach: bool,
    json_output: bool,
    environ: std.process.Environ,
    detached_args: []const []const u8,
) !void {
    validateStartOptions(proj.engine, detach, json_output) catch |err| {
        log.err("bobrvm up --json with engine = \"vz\" requires --detach", .{});
        return err;
    };
    try project.ensureStateDir(proj);
    log.info("project {s} ({s}); state in {s}", .{
        proj.config.name, proj.file_path, proj.state_dir,
    });

    if (fresh) {
        var path_buf: [1024:0]u8 = undefined;
        if (proj.warm_image.len < path_buf.len) {
            @memcpy(path_buf[0..proj.warm_image.len], proj.warm_image);
            path_buf[proj.warm_image.len] = 0;
            _ = std.c.unlink(path_buf[0..proj.warm_image.len :0].ptr);
        }
    }

    if (detach) {
        return detachedUp(alloc, arena, proj, json_output, environ, detached_args);
    }

    const warm_present = project.fileExists(proj.warm_image);
    if (proj.engine == .vz) {
        global.state.init();
        defer global.state.deinit();
        try vz.upProject(arena, proj);
        return;
    }

    if (warm_present) {
        proj.config.restore_path = proj.warm_image;
        log.info("up: {s} — resuming warm state (Ctrl-B z saves it again on quit)", .{
            proj.config.name,
        });
    } else {
        log.info("up: {s} — cold boot (Ctrl-B z suspends to the warm image and quits)", .{
            proj.config.name,
        });
    }

    try runNativeLoop(
        alloc,
        &proj.config,
        json_output,
        runner.runWithOptions,
        runner.lastRunRequestedReset,
    );
    if (json_output) {
        try writeJson(arena, .{
            .status = "exited",
            .name = proj.config.name,
            .detached = false,
            .state_dir = proj.state_dir,
            .warm_state = project.fileExists(proj.warm_image),
        });
    }
}

/// Start a detached runner: a copy of this binary running plain `up`
/// with the console captured in the state directory, its pid recorded
/// for `bobrvm status` / `halt` / `suspend`.
fn detachedUp(
    alloc: Allocator,
    arena: Allocator,
    proj: *const project.Project,
    json_output: bool,
    environ: std.process.Environ,
    detached_args: []const []const u8,
) !void {
    const io_alloc = alloc;
    var io_impl = std.Io.Threaded.init(io_alloc, .{ .environ = environ });
    defer io_impl.deinit();
    const io = io_impl.io();

    var exe_buf: [1024]u8 = undefined;
    const exe_len = std.process.executablePath(global.io(), &exe_buf) catch
        return error.Unexpected;
    const exe = exe_buf[0..exe_len];

    const log_path = try std.fs.path.join(arena, &.{ proj.state_dir, "console.log" });
    const console_log = try std.Io.Dir.cwd().createFile(io, log_path, .{});
    defer console_log.close(io);

    var child_argv = try arena.alloc([]const u8, detached_args.len + 1);
    child_argv[0] = exe;
    @memcpy(child_argv[1..], detached_args);
    const child = std.process.spawn(io, .{
        .argv = child_argv,
        .stdin = .ignore,
        .stdout = .{ .file = console_log },
        .stderr = .{ .file = console_log },
    }) catch |err| {
        log.err("cannot start detached runner: {}", .{err});
        return error.Unexpected;
    };
    waitForDetached(io, child.id.?) catch |err| {
        _ = kill(child.id.?, SIGTERM);
        return err;
    };
    // Deliberately not waited or reaped: the runner outlives this
    // command and is reparented to init when we exit.

    const pid_path = try std.fs.path.join(arena, &.{ proj.state_dir, "runner.pid" });
    const pid_file = try std.Io.Dir.cwd().createFile(io, pid_path, .{});
    defer pid_file.close(io);
    const pid_text = try std.fmt.allocPrint(arena, "{d}\n", .{child.id.?});
    try pid_file.writePositionalAll(io, pid_text, 0);

    if (json_output) {
        try writeJson(arena, .{
            .status = "started",
            .name = proj.config.name,
            .detached = true,
            .pid = child.id.?,
            .state_dir = proj.state_dir,
            .console_log = log_path,
            .warm_state = project.fileExists(proj.warm_image),
        });
        return;
    }

    log.info("up: {s} — detached (pid {d}); console in {s}", .{
        proj.config.name, child.id.?, log_path,
    });
    log.info("manage it with: bobrvm status | bobrvm suspend | bobrvm halt", .{});
}

pub fn formatJson(alloc: Allocator, output: JsonOutput) ![]u8 {
    return std.json.Stringify.valueAlloc(alloc, output, .{});
}

fn writeJson(alloc: Allocator, output: JsonOutput) !void {
    const encoded = try formatJson(alloc, output);
    defer alloc.free(encoded);
    _ = std.c.write(std.posix.STDOUT_FILENO, encoded.ptr, encoded.len);
    _ = std.c.write(std.posix.STDOUT_FILENO, "\n", 1);
}

fn waitForDetached(io: std.Io, pid: std.c.pid_t) !void {
    var attempts: u8 = 0;
    while (attempts < 100) : (attempts += 1) {
        if (getsid(pid) == pid) return;
        std.Io.Clock.Duration.sleep(.{
            .raw = .{ .nanoseconds = 10 * std.time.ns_per_ms },
            .clock = .awake,
        }, io) catch {};
    }
    return error.DetachFailed;
}

fn printHelp() void {
    const help =
        \\Usage: bobrvm up [--fresh] [--detach] [--json]
        \\
        \\Boot the project described by the nearest bobrvm.toml (searched
        \\from the current directory upward). Quit with Ctrl-B z to save
        \\the machine state; the next `up` resumes it instead of booting.
        \\
        \\Options:
        \\  --fresh        Discard the saved warm state and boot cold
        \\  -d, --detach   Run in the background; manage with bobrvm
        \\                 status / suspend / halt
        \\  --json         Emit machine-readable JSON to stdout
        \\
        \\bobrvm.toml keys:
        \\  name = "webapp"            memory = 2048         cpus = 1
        \\  kernel = "boot/Image"      initrd = "initrd"     cmdline = "..."
        \\  firmware = "..."           vars = "..."
        \\  disk = "root.raw"          disk-readonly = false
        \\  disk2 = "extra.iso"        disk2-writable = false
        \\  gpu = true                 virgl = true          sound = true
        \\  net = true                 forwards = ["2222:22"]
        \\  docker = true              private Docker API socket
        \\  docker-vsock = true        VZ virtio-vsock Docker transport
        \\  ssh-user = "root"          login user for bobrvm ssh
        \\  share = "dir" | false      (default: the project directory)
        \\  share-readonly = true      enforce the share read-only on the host
        \\  engine = "native" | "vz"   (vz = Virtualization.framework, lite)
        \\  provision = ["cmd", ...]   run once on first cold boot
        \\  display = "1280x800"       gpu-memory = 512
        \\
        \\Relative paths resolve against the project root. Warm state is
        \\kept under ~/.config/bobrvm/projects/, not in the repository.
        \\
    ;
    _ = std.c.write(std.posix.STDOUT_FILENO, help.ptr, help.len);
}

test "up: parseArgs supports --fresh, --detach, --json" {
    const SliceIter = struct {
        items: []const []const u8,
        idx: usize = 0,
        fn next(self: *@This()) ?[]const u8 {
            if (self.idx >= self.items.len) return null;
            defer self.idx += 1;
            return self.items[self.idx];
        }
    };

    var it = SliceIter{ .items = &.{ "--fresh", "-d", "--json" } };
    const opts = (try parseArgs(&it)).?;
    try std.testing.expect(opts.fresh);
    try std.testing.expect(opts.detach);
    try std.testing.expect(opts.json);
}

test "up: formatJson produces valid JSON" {
    const alloc = std.testing.allocator;
    const json = try formatJson(alloc, .{
        .status = "started",
        .name = "webapp",
        .detached = true,
        .pid = 4242,
        .state_dir = "/tmp/state",
        .console_log = "/tmp/state/console.log",
        .warm_state = true,
    });
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(JsonOutput, alloc, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("started", parsed.value.status);
    try std.testing.expectEqual(@as(?std.c.pid_t, 4242), parsed.value.pid);
    try std.testing.expect(parsed.value.warm_state);
}

test "up: foreground --json routes native console to stderr and rejects foreground vz" {
    try std.testing.expectError(error.InvalidArgument, validateStartOptions(.vz, false, true));
    try validateStartOptions(.vz, true, true);
    try validateStartOptions(.vz, false, false);
    try validateStartOptions(.native, false, true);

    try std.testing.expect(buildNativeRunOptions(true).console_to_stderr);
    try std.testing.expect(!buildNativeRunOptions(false).console_to_stderr);

    const Mock = struct {
        var calls: usize = 0;
        var seen_stderr: [2]bool = .{ false, false };

        fn runOnce(_: Allocator, _: *const @import("Config.zig"), opts: runner.RunOptions) !void {
            if (calls < seen_stderr.len) seen_stderr[calls] = opts.console_to_stderr;
            calls += 1;
        }

        fn requestedReset() bool {
            return calls == 1;
        }
    };
    Mock.calls = 0;
    Mock.seen_stderr = .{ false, false };
    const cfg = @import("Config.zig"){};
    try runNativeLoop(std.testing.allocator, &cfg, true, Mock.runOnce, Mock.requestedReset);
    try std.testing.expectEqual(@as(usize, 2), Mock.calls);
    try std.testing.expect(Mock.seen_stderr[0]);
    try std.testing.expect(Mock.seen_stderr[1]);
}
