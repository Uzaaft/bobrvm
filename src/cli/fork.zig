//! `bobrvm fork` - Run a disposable clone of the project's warm state.
//!
//! Forks are the sandbox primitive: each one resumes from a
//! copy-on-write clone of the warm image (and clones of the writable
//! disks), runs interactively, and is destroyed on exit. The warm
//! state and the project's disks are never touched, so any number of
//! sequential forks resume from exactly the same moment.

const std = @import("std");
const Allocator = std.mem.Allocator;

const machine = @import("../machine/main.zig");
const global = @import("../global.zig");
const project = @import("project.zig");
const runner = @import("runner.zig");

const log = std.log.scoped(.cli);

// zig 0.16's std.c lacks this on macOS; same workaround as virtio/rng.
extern "c" fn getentropy(buf: [*]u8, len: usize) c_int;

pub const Options = struct {
    ready_marker: ?[]const u8 = null,
    isolate_host: bool = false,
    fork_name: ?[]const u8 = null,
    json: bool = false,
};

pub const JsonOutput = struct {
    status: []const u8,
    name: []const u8,
    isolated: bool,
};

/// A prepared disposable clone: a private directory holding the cloned
/// warm image and disks, plus a config pointing at them. Delete `dir`
/// when the clone exits.
pub const Clone = struct {
    dir: []const u8,
    config: @import("Config.zig"),
};

/// Clone the project's warm state into a private fork directory and
/// derive the config that runs it: restore from the cloned image,
/// write to cloned disks, no suspend target, no host port forwards
/// (concurrent forks would collide on the ports).
pub fn prepare(arena: Allocator, proj: *const project.Project, name: ?[]const u8) !Clone {
    if (proj.engine != .native) {
        log.err("fork and mcp sandboxes need the native engine (this project sets engine = \"vz\")", .{});
        return error.UnsupportedEngine;
    }
    if (!project.fileExists(proj.warm_image)) {
        log.err(
            "no warm state for {s}: run bobrvm up, then quit with Ctrl-B z first",
            .{proj.config.name},
        );
        return error.NoWarmState;
    }

    var seed_bytes: [16]u8 = undefined;
    if (getentropy(&seed_bytes, seed_bytes.len) != 0) return error.Unexpected;
    const generated_name = std.fmt.bytesToHex(seed_bytes, .lower);
    const forks_dir = try std.fs.path.join(arena, &.{ proj.state_dir, "forks" });
    try std.Io.Dir.cwd().createDirPath(global.io(), forks_dir);
    const dir = try std.fs.path.join(arena, &.{ forks_dir, name orelse &generated_name });
    // MCP reserves its directory before spawning, so the parent can clean it
    // after a forced termination. Interactive forks own their own directory.
    if (name == null) try std.Io.Dir.cwd().createDir(global.io(), dir, .default_dir);
    errdefer deleteTree(dir);

    var config = proj.config;
    const warm_clone = try std.fs.path.join(arena, &.{ dir, "warm.img" });
    try machine.Machine.cloneFile(arena, proj.warm_image, warm_clone);
    config.restore_path = warm_clone;
    config.suspend_path = null;
    if (config.forward_count > 0) {
        log.info("fork: dropping {d} port forward(s); forks own no host ports", .{
            config.forward_count,
        });
        config.forward_count = 0;
    }

    // Writable disks: the warm image's device state references their
    // content, so each fork gets its own copy-on-write clone.
    if (config.disk_path) |disk| {
        if (!config.disk_read_only) {
            const clone = try std.fs.path.join(arena, &.{ dir, "disk0.raw" });
            try machine.Machine.cloneFile(arena, disk, clone);
            config.disk_path = clone;
        }
    }
    if (config.disk2_path) |disk| {
        if (!config.disk2_read_only) {
            const clone = try std.fs.path.join(arena, &.{ dir, "disk1.raw" });
            try machine.Machine.cloneFile(arena, disk, clone);
            config.disk2_path = clone;
        }
    }

    return .{ .dir = dir, .config = config };
}

/// Best-effort recursive delete of a fork directory.
pub fn deleteTree(path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(global.io(), path) catch |err| {
        log.warn("fork cleanup of {s} failed: {}", .{ path, err });
    };
}

pub fn parseArgs(args: anytype) !?Options {
    var opts = Options{};
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return null;
        } else if (std.mem.eql(u8, arg, "--fork-name")) {
            const name = args.next() orelse return error.InvalidArgument;
            if (name.len != 32) return error.InvalidArgument;
            for (name) |byte| if (!std.ascii.isHex(byte)) return error.InvalidArgument;
            opts.fork_name = name;
        } else if (std.mem.eql(u8, arg, "--isolate-host")) {
            opts.isolate_host = true;
        } else if (std.mem.eql(u8, arg, "--ready-marker")) {
            const marker = args.next() orelse return error.InvalidArgument;
            if (marker.len == 0 or marker.len > 128) return error.InvalidArgument;
            opts.ready_marker = marker;
        } else if (std.mem.eql(u8, arg, "--json")) {
            opts.json = true;
        } else {
            log.warn("unknown argument: {s}", .{arg});
            return error.InvalidArgument;
        }
    }
    return opts;
}

pub fn execute(alloc: Allocator, args: *std.process.Args.Iterator) !void {
    const opts = (try parseArgs(args)) orelse {
        printHelp();
        return;
    };

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cwd_buf: [1024]u8 = undefined;
    const cwd_ptr = std.c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.NoCwd;
    const cwd = std.mem.span(@as([*:0]u8, @ptrCast(cwd_ptr)));

    const root = (try project.findRoot(arena, cwd)) orelse {
        log.err("no {s} found in {s} or any parent directory", .{ project.FILE_NAME, cwd });
        return error.NoProjectFile;
    };
    const proj = try project.load(arena, root);

    var clone = try prepare(arena, &proj, opts.fork_name);
    clone.config.isolate_host = opts.isolate_host;
    if (opts.isolate_host) {
        clone.config.docker_enabled = false;
        clone.config.docker_socket_path = null;
    }
    defer deleteTree(clone.dir);

    log.info("fork: {s} — disposable clone of the warm state (Ctrl-] to quit)", .{
        clone.config.name,
    });
    try runner.runWithOptions(alloc, &clone.config, buildRunOptions(opts));

    if (opts.json) {
        const encoded = try formatJson(arena, .{
            .status = "exited",
            .name = clone.config.name,
            .isolated = opts.isolate_host,
        });
        _ = std.c.write(std.posix.STDOUT_FILENO, encoded.ptr, encoded.len);
        _ = std.c.write(std.posix.STDOUT_FILENO, "\n", 1);
    }
}

fn buildRunOptions(opts: Options) runner.RunOptions {
    return .{
        .ready_marker = opts.ready_marker,
        .console_to_stderr = opts.json,
    };
}

pub fn formatJson(alloc: Allocator, output: JsonOutput) ![]u8 {
    return std.json.Stringify.valueAlloc(alloc, output, .{});
}

fn printHelp() void {
    const help =
        \\Usage: bobrvm fork [--isolate-host] [--json]
        \\
        \\Run a disposable clone of the project's warm state. The clone
        \\resumes from a copy-on-write copy of the warm image and of any
        \\writable disks; the originals are never modified, and the
        \\clone's state is deleted when it exits. Requires warm state
        \\(run bobrvm up, then quit with Ctrl-B z).
        \\
        \\Options:
        \\  --isolate-host   Deny host network and 9p shared folder access
        \\  --json           Emit machine-readable JSON status on exit
        \\
        \\Host port forwards are dropped in forks so several can run
        \\concurrently.
        \\
    ;
    _ = std.c.write(std.posix.STDOUT_FILENO, help.ptr, help.len);
}

test "fork: parseArgs handles --json and --isolate-host" {
    const SliceIter = struct {
        items: []const []const u8,
        idx: usize = 0,
        fn next(self: *@This()) ?[]const u8 {
            if (self.idx >= self.items.len) return null;
            defer self.idx += 1;
            return self.items[self.idx];
        }
    };

    var it = SliceIter{ .items = &.{ "--isolate-host", "--json" } };
    const opts = (try parseArgs(&it)).?;
    try std.testing.expect(opts.isolate_host);
    try std.testing.expect(opts.json);
}

test "fork: formatJson emits valid JSON" {
    const alloc = std.testing.allocator;
    const json = try formatJson(alloc, .{
        .status = "exited",
        .name = "webapp",
        .isolated = true,
    });
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(JsonOutput, alloc, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("exited", parsed.value.status);
    try std.testing.expect(parsed.value.isolated);
}

test "fork: buildRunOptions routes console and ready marker to stderr under --json" {
    const json_opts = buildRunOptions(.{ .ready_marker = "READY\n", .json = true });
    try std.testing.expect(json_opts.console_to_stderr);
    try std.testing.expectEqualStrings("READY\n", json_opts.ready_marker.?);

    const plain_opts = buildRunOptions(.{ .ready_marker = "READY\n", .json = false });
    try std.testing.expect(!plain_opts.console_to_stderr);
    try std.testing.expectEqualStrings("READY\n", plain_opts.ready_marker.?);
}
