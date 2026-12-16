//! `bobrvm exec [options] -- <command>` - Run a command in a running VM
//! (via its control socket) or a disposable clone of the project's warm
//! state, preferring qemu-guest-agent with automatic fallback to chunked
//! console execution.

const std = @import("std");
const Allocator = std.mem.Allocator;

const console_exec = @import("console_exec.zig");
const ctl = @import("ctl.zig");
const fork = @import("fork.zig");
const global = @import("../global.zig");
const Inventory = @import("../inventory.zig");
const machine_config = @import("machine_config.zig");
const machine = @import("../machine/main.zig");
const shell = @import("shell.zig");
const project = @import("project.zig");

const log = std.log.scoped(.cli);

const EXEC_TIMEOUT_DEFAULT_MS: u32 = 120_000;

pub const ParsedArgs = struct {
    vm: ?[]const u8 = null,
    socket: ?[]const u8 = null,
    timeout_ms: u32 = EXEC_TIMEOUT_DEFAULT_MS,
    json: bool = false,
    help: bool = false,
    parts: [][]const u8 = &.{},
};

const ExecProfile = struct {
    enabled: bool,
    started_ns: u64,

    fn init() ExecProfile {
        return .{
            .enabled = std.c.getenv("BOBRVM_BENCHMARK_EXEC") != null,
            .started_ns = monotonicNs(),
        };
    }

    fn mark(self: ExecProfile, label: []const u8) void {
        if (!self.enabled) return;
        log.info("exec profile: {s} at {d} us", .{
            label,
            (monotonicNs() - self.started_ns) / std.time.ns_per_us,
        });
    }
};

fn monotonicNs() u64 {
    return @intCast(std.Io.Clock.awake.now(global.io()).nanoseconds);
}

pub fn execute(alloc: Allocator, args: *std.process.Args.Iterator) !void {
    const exit_code = try run(alloc, args);
    if (exit_code != 0) std.process.exit(exit_code);
}

pub fn parseArgs(arena: Allocator, args: *std.process.Args.Iterator) !ParsedArgs {
    var parsed: ParsedArgs = .{};
    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    var saw_separator = false;

    while (args.next()) |arg| {
        if (!saw_separator and parts.items.len == 0) {
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                parsed.help = true;
                return parsed;
            }
            if (std.mem.eql(u8, arg, "--")) {
                saw_separator = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--json")) {
                parsed.json = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--vm")) {
                const val = args.next() orelse return error.InvalidArgument;
                parsed.vm = try arena.dupe(u8, val);
                continue;
            }
            if (std.mem.eql(u8, arg, "--socket")) {
                const val = args.next() orelse return error.InvalidArgument;
                parsed.socket = try arena.dupe(u8, val);
                continue;
            }
            if (std.mem.eql(u8, arg, "--timeout")) {
                const val = args.next() orelse return error.InvalidArgument;
                const ms = std.fmt.parseInt(u32, val, 10) catch return error.InvalidArgument;
                if (ms == 0 or ms > ctl.MAX_EXEC_TIMEOUT_MS) return error.InvalidArgument;
                parsed.timeout_ms = ms;
                continue;
            }
        }
        try parts.append(arena, try arena.dupe(u8, arg));
    }
    parsed.parts = try parts.toOwnedSlice(arena);
    return parsed;
}

/// Return the guest status only after VM and clone cleanup have unwound.
fn run(alloc: Allocator, args: *std.process.Args.Iterator) !u8 {
    const profile = ExecProfile.init();
    defer profile.mark("complete");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const opts = try parseArgs(arena, args);
    if (opts.help) {
        printHelp();
        return 0;
    }
    if (opts.parts.len == 0) {
        log.err("exec requires a command (bobrvm exec [--vm <name>] [--json] -- <command>)", .{});
        return error.InvalidArgument;
    }

    // Shell-quote each argv element so multi-word arguments survive as
    // one word in the injected command line.
    const command = try shell.join(arena, opts.parts);
    profile.mark("arguments parsed");

    // Live VM mode via control socket (--socket or --vm).
    if (opts.socket != null or opts.vm != null) {
        const socket_path = try resolveSocketPath(arena, opts.socket, opts.vm);
        var resp = try ctl.execCommand(alloc, socket_path, .{
            .command = command,
            .timeout_ms = opts.timeout_ms,
        });
        defer resp.deinit(alloc);
        try emitOutput(arena, opts.json, resp.exit_code, resp.stdout, resp.stderr, resp.via);
        return clampExitCode(resp.exit_code);
    }

    // Disposable project warm-clone mode (backwards-compatible default).
    var cwd_buf: [1024]u8 = undefined;
    const cwd_ptr = std.c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.NoCwd;
    const cwd = std.mem.span(@as([*:0]u8, @ptrCast(cwd_ptr)));
    const root = (try project.findRoot(arena, cwd)) orelse {
        log.err("no {s} found in {s} or any parent directory", .{ project.FILE_NAME, cwd });
        return error.NoProjectFile;
    };
    const proj = try project.load(arena, root);
    profile.mark("project loaded");

    global.state.init();
    defer {
        global.state.deinit();
        profile.mark("global state released");
    }

    const clone = try fork.prepare(arena, &proj, null);
    defer {
        fork.deleteTree(clone.dir);
        profile.mark("clone deleted");
    }
    profile.mark("clone prepared");

    var hw = try machine.Machine.init(alloc, machine_config.base(&clone.config));
    defer {
        hw.deinit();
        profile.mark("machine deinitialized");
    }
    profile.mark("machine initialized");

    var session = console_exec.Session.init(alloc, hw);
    defer {
        session.deinit();
        profile.mark("session released");
    }
    hw.setConsoleOutput(console_exec.Session.sink, &session);

    const vm_thread = std.Thread.spawn(.{}, machineMain, .{hw}) catch return error.Unexpected;
    defer {
        hw.requestStop();
        vm_thread.join();
        profile.mark("vCPU joined");
    }
    profile.mark("vCPU spawned");

    if (!hw.waitUntilRunning(30 * std.time.ns_per_s)) {
        log.err("guest failed to reach running state", .{});
        return error.ExecTimeout;
    }

    // Prefer QGA guest-exec when already connected on the warm image.
    if (hw.guestManagementReady()) {
        if (hw.guestExec(&.{ "/bin/sh", "-c", command }, opts.timeout_ms)) |qga_res| {
            var res = qga_res;
            defer res.deinit(alloc);
            try emitOutput(arena, opts.json, res.exit_code, res.stdout, res.stderr, .qga);
            profile.mark("command complete (qga)");
            if (!opts.json and res.exit_code != 0) log.info("exit code {d}", .{res.exit_code});
            return clampExitCode(res.exit_code);
        } else |err| switch (err) {
            error.AgentUnavailable, error.AgentRejected => {},
            else => return err,
        }
    }

    if (!session.waitForPrompt(alloc, 30_000, .restored)) {
        log.err("guest did not reach a shell prompt", .{});
        return error.ExecTimeout;
    }
    profile.mark("shell ready");

    const result = try session.run(alloc, command, opts.timeout_ms);
    defer alloc.free(result.output);
    try emitOutput(arena, opts.json, result.exit_code, result.output, "", .console);
    profile.mark("command complete");
    if (!opts.json and result.exit_code != 0) log.info("exit code {d}", .{result.exit_code});
    return clampExitCode(result.exit_code);
}

fn resolveSocketPath(arena: Allocator, explicit_socket: ?[]const u8, vm_query: ?[]const u8) ![]const u8 {
    if (explicit_socket) |s| return s;
    const query = vm_query orelse return error.InvalidArgument;

    if (@hasDecl(Inventory, "resolve")) {
        if (Inventory.resolve(arena, query)) |resolved| {
            var owned = resolved;
            defer owned.deinit();
            return try arena.dupe(u8, owned.entry.control_socket_path);
        } else |_| {}
    }

    const direct = try ctl.defaultSocketPath(arena, query);
    if (ctl.isSocketAlive(direct)) return direct;

    const cli_prefixed = try std.fmt.allocPrint(arena, "cli-{s}", .{query});
    const cli_sock = try ctl.defaultSocketPath(arena, cli_prefixed);
    if (ctl.isSocketAlive(cli_sock)) return cli_sock;

    return direct;
}

pub fn formatJsonResult(
    alloc: Allocator,
    exit_code: i64,
    stdout: []const u8,
    stderr: []const u8,
    via: ctl.ExecVia,
) ![]u8 {
    const owned_stdout = if (std.unicode.utf8ValidateSlice(stdout))
        null
    else
        try ctl.sanitizeUtf8Lossy(alloc, stdout);
    defer if (owned_stdout) |s| alloc.free(s);

    const owned_stderr = if (std.unicode.utf8ValidateSlice(stderr))
        null
    else
        try ctl.sanitizeUtf8Lossy(alloc, stderr);
    defer if (owned_stderr) |s| alloc.free(s);

    const Payload = struct {
        exit_code: i64,
        stdout: []const u8,
        stderr: []const u8,
        via: []const u8,
    };
    const json = try std.json.Stringify.valueAlloc(alloc, Payload{
        .exit_code = exit_code,
        .stdout = owned_stdout orelse stdout,
        .stderr = owned_stderr orelse stderr,
        .via = @tagName(via),
    }, .{});
    defer alloc.free(json);
    return std.mem.concat(alloc, u8, &.{ json, "\n" });
}

fn writeAllFd(fd: std.posix.fd_t, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const n = std.c.write(fd, bytes[offset..].ptr, bytes.len - offset);
        if (n < 0) {
            if (std.c.errno(@as(c_int, -1)) == .INTR) continue;
            return error.WriteFailed;
        }
        if (n == 0) return error.WriteFailed;
        offset += @intCast(n);
    }
}

fn emitOutput(
    arena: Allocator,
    json_mode: bool,
    exit_code: i64,
    stdout: []const u8,
    stderr: []const u8,
    via: ctl.ExecVia,
) !void {
    if (json_mode) {
        const line = try formatJsonResult(arena, exit_code, stdout, stderr, via);
        try writeAllFd(std.posix.STDOUT_FILENO, line);
        return;
    }
    if (stdout.len > 0) try writeAllFd(std.posix.STDOUT_FILENO, stdout);
    if (stderr.len > 0) try writeAllFd(std.posix.STDERR_FILENO, stderr);
}

fn clampExitCode(code: i64) u8 {
    if (code == 0) return 0;
    if (code < 0 or code > 255) return 1;
    return @intCast(code);
}

fn machineMain(hw: *machine.Machine) void {
    hw.startSync() catch |err| log.err("machine failed: {}", .{err});
}

fn printHelp() void {
    const help =
        \\Usage: bobrvm exec [--vm <name-or-id>] [--socket <path>] [--timeout <ms>] [--json] -- <command>
        \\
        \\Run a command in a running VM (via its control socket) or a disposable
        \\clone of the project's warm state. Prefers qemu-guest-agent when connected
        \\and falls back automatically to chunked console execution (up to 64 KiB).
        \\
        \\Options:
        \\  --vm <name-or-id>   Target a running VM by name or UUID
        \\  --socket <path>     Target a specific control socket path
        \\  --timeout <ms>      Command timeout in milliseconds (default: 120000)
        \\  --json              Emit JSON: {"exit_code":..,"stdout":..,"stderr":..,"via":"qga"|"console"}
        \\
        \\Examples:
        \\  bobrvm exec -- ls -la /workspace
        \\  bobrvm exec --vm myvm --json -- uname -a
        \\  bobrvm exec -- sh -c 'make && ./run-tests'
        \\
    ;
    _ = std.c.write(std.posix.STDOUT_FILENO, help.ptr, help.len);
}

const testing = std.testing;

test "exec: parseArgs handles --vm, --socket, --timeout, --json and preserves command flags" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const argv = [_][*:0]const u8{
        "--vm",      "devbox",
        "--timeout", "45000",
        "--json",    "--",
        "ls",        "-la",
        "--json",
    };
    var iter = (std.process.Args{ .vector = &argv }).iterate();
    const parsed = try parseArgs(arena.allocator(), &iter);
    try testing.expectEqualStrings("devbox", parsed.vm.?);
    try testing.expectEqual(@as(u32, 45_000), parsed.timeout_ms);
    try testing.expect(parsed.json);
    try testing.expectEqual(@as(usize, 3), parsed.parts.len);
    try testing.expectEqualStrings("ls", parsed.parts[0]);
    try testing.expectEqualStrings("-la", parsed.parts[1]);
    try testing.expectEqualStrings("--json", parsed.parts[2]);
}

test "exec: formatJsonResult emits valid parseable JSON" {
    const line = try formatJsonResult(testing.allocator, 2, "out\n", "err\"quote", .qga);
    defer testing.allocator.free(line);

    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        std.mem.trimEnd(u8, line, "\n"),
        .{},
    );
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqual(@as(i64, 2), obj.get("exit_code").?.integer);
    try testing.expectEqualStrings("out\n", obj.get("stdout").?.string);
    try testing.expectEqualStrings("err\"quote", obj.get("stderr").?.string);
    try testing.expectEqualStrings("qga", obj.get("via").?.string);
}

test "exec: clampExitCode maps negative codes to 1 and parseArgs passes command -h through" {
    try testing.expectEqual(@as(u8, 0), clampExitCode(0));
    try testing.expectEqual(@as(u8, 1), clampExitCode(-1));
    try testing.expectEqual(@as(u8, 1), clampExitCode(-15));
    try testing.expectEqual(@as(u8, 42), clampExitCode(42));
    try testing.expectEqual(@as(u8, 1), clampExitCode(300));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const ls_argv = [_][*:0]const u8{ "ls", "-h" };
    var ls_iter = (std.process.Args{ .vector = &ls_argv }).iterate();
    const ls_parsed = try parseArgs(arena.allocator(), &ls_iter);
    try testing.expect(!ls_parsed.help);
    try testing.expectEqual(@as(usize, 2), ls_parsed.parts.len);
    try testing.expectEqualStrings("ls", ls_parsed.parts[0]);
    try testing.expectEqualStrings("-h", ls_parsed.parts[1]);

    const help_argv = [_][*:0]const u8{ "--vm", "dev", "--help" };
    var help_iter = (std.process.Args{ .vector = &help_argv }).iterate();
    const help_parsed = try parseArgs(arena.allocator(), &help_iter);
    try testing.expect(help_parsed.help);
}

test "exec: formatJsonResult sanitizes non-UTF-8 bytes into JSON strings" {
    const raw_out = "ok\xff\xfeend";
    const raw_err = "\x80bad\xc0\xaf";
    const line = try formatJsonResult(testing.allocator, 1, raw_out, raw_err, .qga);
    defer testing.allocator.free(line);

    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        std.mem.trimEnd(u8, line, "\n"),
        .{},
    );
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expect(obj.get("stdout").? == .string);
    try testing.expect(obj.get("stderr").? == .string);
    try testing.expectEqualStrings("ok\xef\xbf\xbd\xef\xbf\xbdend", obj.get("stdout").?.string);
    try testing.expectEqualStrings("\xef\xbf\xbd" ++ "bad\xef\xbf\xbd\xef\xbf\xbd", obj.get("stderr").?.string);
}
