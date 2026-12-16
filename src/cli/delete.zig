//! `bobrvm delete` - Delete a saved CLI or Bobrvm App VM configuration.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Inventory = @import("../inventory.zig");
const global = @import("../global.zig");

const log = std.log.scoped(.cli);

pub const Options = struct {
    target: []const u8,
    json: bool = false,
};

pub const JsonOutput = struct {
    deleted: bool,
    id: []const u8,
    raw_id: []const u8,
    name: []const u8,
    source: []const u8,
    config_path: []const u8,
};

pub fn parseArgs(args: anytype) !?Options {
    var target: ?[]const u8 = null;
    var json = false;

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return null;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            log.warn("unknown argument: {s}", .{arg});
            return error.InvalidArgument;
        } else if (target == null) {
            target = arg;
        } else {
            log.warn("unexpected argument: {s}", .{arg});
            return error.InvalidArgument;
        }
    }

    return .{
        .target = target orelse return error.MissingName,
        .json = json,
    };
}

pub fn execute(alloc: Allocator, args: *std.process.Args.Iterator) !void {
    const opts = (parseArgs(args) catch |err| {
        if (err == error.MissingName) {
            log.err("missing VM name or ID", .{});
            printHelpTo(std.posix.STDERR_FILENO);
        }
        return err;
    }) orelse {
        printHelpTo(std.posix.STDOUT_FILENO);
        return;
    };

    var resolved = Inventory.resolve(alloc, opts.target) catch |err| {
        switch (err) {
            error.VmNotFound => log.err("VM '{s}' not found", .{opts.target}),
            error.AmbiguousVmName => log.err(
                "VM name '{s}' is ambiguous; pass its full ID (from 'bobrvm list')",
                .{opts.target},
            ),
            else => {},
        }
        return err;
    };
    defer resolved.deinit();

    const entry = resolved.entry;
    try Inventory.deleteVm(entry);

    if (opts.json) {
        const encoded = try formatJson(alloc, entry);
        defer alloc.free(encoded);
        write(encoded);
        write("\n");
        return;
    }

    const msg = try std.fmt.allocPrint(alloc, "Deleted VM '{s}'\n", .{entry.name});
    defer alloc.free(msg);
    write(msg);
}

pub fn formatJson(alloc: Allocator, entry: Inventory.Entry) ![]u8 {
    return std.json.Stringify.valueAlloc(alloc, JsonOutput{
        .deleted = true,
        .id = entry.id,
        .raw_id = entry.raw_id,
        .name = entry.name,
        .source = @tagName(entry.source),
        .config_path = entry.config_path,
    }, .{});
}

fn write(bytes: []const u8) void {
    writeTo(std.posix.STDOUT_FILENO, bytes);
}

fn writeTo(fd: std.posix.fd_t, bytes: []const u8) void {
    _ = std.c.write(fd, bytes.ptr, bytes.len);
}

fn printHelpTo(fd: std.posix.fd_t) void {
    const help =
        \\Usage: bobrvm delete <name-or-id> [--json]
        \\
        \\Delete a saved CLI or Bobrvm App VM configuration by name, UUID, or full ID.
        \\
        \\Arguments:
        \\  <name-or-id>    VM name, UUID, cli:<name>, or app:<UUID>
        \\
        \\Options:
        \\  --json          Emit machine-readable JSON to stdout
        \\
        \\Examples:
        \\  bobrvm delete myvm
        \\  bobrvm rm 01234567-89AB-4DEF-8123-456789ABCDEF --json
        \\
        \\Note: This removes the VM configuration file, leaving disk images intact.
        \\
    ;
    writeTo(fd, help);
}

test "delete: parseArgs supports --json in any position and rejects invalid flags" {
    const SliceIter = struct {
        items: []const []const u8,
        idx: usize = 0,
        fn next(self: *@This()) ?[]const u8 {
            if (self.idx >= self.items.len) return null;
            defer self.idx += 1;
            return self.items[self.idx];
        }
    };

    var it1 = SliceIter{ .items = &.{ "--json", "myvm" } };
    const o1 = (try parseArgs(&it1)).?;
    try std.testing.expect(o1.json);
    try std.testing.expectEqualStrings("myvm", o1.target);

    var it2 = SliceIter{ .items = &.{ "app:1234", "--json" } };
    const o2 = (try parseArgs(&it2)).?;
    try std.testing.expect(o2.json);
    try std.testing.expectEqualStrings("app:1234", o2.target);

    var it3 = SliceIter{ .items = &.{} };
    try std.testing.expectError(error.MissingName, parseArgs(&it3));

    var it4 = SliceIter{ .items = &.{"--json"} };
    try std.testing.expectError(error.MissingName, parseArgs(&it4));
}

test "delete: printHelpTo writes usage to target fd" {
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    printHelpTo(fds[1]);
    _ = std.c.close(fds[1]);

    var buf: [1024]u8 = undefined;
    const n = std.c.read(fds[0], &buf, buf.len);
    try std.testing.expect(n > 0);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..@intCast(n)], "Usage: bobrvm delete") != null);
}

test "delete: deletes both CLI and App VM configs and formats valid JSON" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cli");
    try tmp.dir.createDirPath(io, "app");

    const uuid = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE";
    {
        const f1 = try tmp.dir.createFile(io, "cli/box.json", .{});
        defer f1.close(io);
        try f1.writeStreamingAll(io, "{\"memory_mb\":1024,\"vcpu_count\":2}");
        const f2 = try tmp.dir.createFile(io, "app/" ++ uuid ++ ".json", .{});
        defer f2.close(io);
        try f2.writeStreamingAll(
            io,
            "{\"id\":\"" ++ uuid ++ "\",\"name\":\"AppBox\",\"memoryBytes\":2147483648,\"vcpuCount\":2}",
        );
    }

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const cli_root = try std.fs.path.join(alloc, &.{ root_buf[0..root_len], "cli" });
    defer alloc.free(cli_root);
    const app_root = try std.fs.path.join(alloc, &.{ root_buf[0..root_len], "app" });
    defer alloc.free(app_root);
    const roots = Inventory.Roots{ .cli = cli_root, .app = app_root };

    var cli_res = try Inventory.resolveWithRoots(alloc, roots, "box");
    defer cli_res.deinit();
    try Inventory.deleteVm(cli_res.entry);

    var app_res = try Inventory.resolveWithRoots(alloc, roots, "AppBox");
    defer app_res.deinit();
    const json = try formatJson(alloc, app_res.entry);
    defer alloc.free(json);
    try Inventory.deleteVm(app_res.entry);

    const parsed = try std.json.parseFromSlice(JsonOutput, alloc, json, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.deleted);
    try std.testing.expectEqualStrings("app", parsed.value.source);
    try std.testing.expectEqualStrings("AppBox", parsed.value.name);

    var remaining = try Inventory.load(alloc, roots);
    defer remaining.deinit();
    try std.testing.expectEqual(@as(usize, 0), remaining.entries.len);
}
