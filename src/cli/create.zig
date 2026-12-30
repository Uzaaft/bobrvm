//! `bobrvm create` - Create a named VM configuration.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Config = @import("Config.zig");
const Inventory = @import("../inventory.zig");

const log = std.log.scoped(.cli);

pub const ParsedArgs = struct {
    name: []const u8,
    config: Config,
    json: bool,
};

pub const JsonOutput = struct {
    id: []const u8,
    raw_id: []const u8,
    name: []const u8,
    source: []const u8,
    os_type: []const u8,
    backend: []const u8,
    cpus: u8,
    memory_mb: u64,
    disk_path: ?[]const u8,
    config_path: []const u8,
    control_socket_path: []const u8,
};

pub fn parseArgs(alloc: Allocator, args: anytype) !?ParsedArgs {
    var json = false;
    var name: ?[]const u8 = null;
    var cfg_args: std.ArrayList([]const u8) = .empty;
    defer cfg_args.deinit(alloc);

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return null;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (Config.optionTakesValue(arg)) {
            try cfg_args.append(alloc, arg);
            const val = args.next() orelse {
                log.err("{s} requires a value", .{arg});
                return error.InvalidArgument;
            };
            try cfg_args.append(alloc, val);
        } else if (name == null and !std.mem.startsWith(u8, arg, "-")) {
            name = arg;
        } else {
            try cfg_args.append(alloc, arg);
        }
    }

    const vm_name = name orelse {
        log.warn("missing VM name", .{});
        return error.MissingName;
    };
    try Config.validateName(vm_name);

    var config = Config.parseArgsSlice(cfg_args.items) catch |err| {
        if (err == error.HelpRequested) return null;
        return err;
    };
    config.name = vm_name;

    return .{
        .name = vm_name,
        .config = config,
        .json = json,
    };
}

pub fn execute(alloc: Allocator, args: *std.process.Args.Iterator) !void {
    const parsed = (parseArgs(alloc, args) catch |err| {
        if (err == error.MissingName) printHelpTo(std.posix.STDERR_FILENO);
        return err;
    }) orelse {
        printHelpTo(std.posix.STDOUT_FILENO);
        return;
    };

    try parsed.config.save(alloc);

    if (parsed.json) {
        const config_path = try Config.getConfigPath(alloc, parsed.name);
        defer alloc.free(config_path);
        const run_dir = try Inventory.defaultRunDir(alloc);
        defer alloc.free(run_dir);
        const sock_path = try resolveControlSocketPath(
            alloc,
            run_dir,
            parsed.name,
            parsed.config.control_socket_path,
        );
        defer alloc.free(sock_path);
        const id = try std.fmt.allocPrint(alloc, "cli:{s}", .{parsed.name});
        defer alloc.free(id);

        const encoded = try formatJson(alloc, .{
            .id = id,
            .raw_id = parsed.name,
            .name = parsed.name,
            .source = "cli",
            .os_type = if (parsed.config.enable_nvme or parsed.config.enable_ramfb)
                "windows"
            else
                "linux",
            .backend = "hypervisor",
            .cpus = parsed.config.vcpu_count,
            .memory_mb = parsed.config.memory_mb,
            .disk_path = parsed.config.disk_path,
            .config_path = config_path,
            .control_socket_path = sock_path,
        });
        defer alloc.free(encoded);
        write(encoded);
        write("\n");
        return;
    }

    const msg = try formatCreatedMessage(alloc, parsed.name);
    defer alloc.free(msg);
    write(msg);
}

fn resolveControlSocketPath(
    alloc: Allocator,
    run_dir: []const u8,
    vm_name: []const u8,
    custom_socket: ?[]const u8,
) ![]u8 {
    if (custom_socket) |custom| {
        if (custom.len > 0) return alloc.dupe(u8, custom);
    }
    return Inventory.controlSocketPath(alloc, run_dir, .cli, vm_name);
}

pub fn formatCreatedMessage(alloc: Allocator, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "Created VM '{s}'\n", .{name});
}

pub fn formatJson(alloc: Allocator, output: JsonOutput) ![]u8 {
    return std.json.Stringify.valueAlloc(alloc, output, .{});
}

fn write(bytes: []const u8) void {
    writeTo(std.posix.STDOUT_FILENO, bytes);
}

fn writeTo(fd: std.posix.fd_t, bytes: []const u8) void {
    _ = std.c.write(fd, bytes.ptr, bytes.len);
}

fn printHelpTo(fd: std.posix.fd_t) void {
    const help =
        \\Usage: bobrvm create <name> [options] [--json]
        \\
        \\Create a named VM configuration that can be started later.
        \\
        \\Arguments:
        \\  <name>    Name for the VM configuration
        \\
        \\Output Options:
        \\  --json    Emit machine-readable JSON to stdout
        \\
    ;
    writeTo(fd, help);
    Config.printOptionsTo(fd);

    const examples =
        \\Examples:
        \\  bobrvm create myvm --memory 2048 --disk vm.raw
        \\  bobrvm create devbox --kernel vmlinuz --disk root.raw --json
        \\
    ;
    writeTo(fd, examples);
}

test "create: parseArgs accepts --json in any position and parses config options" {
    const alloc = std.testing.allocator;
    const SliceIter = struct {
        items: []const []const u8,
        idx: usize = 0,
        fn next(self: *@This()) ?[]const u8 {
            if (self.idx >= self.items.len) return null;
            defer self.idx += 1;
            return self.items[self.idx];
        }
    };

    var it1 = SliceIter{ .items = &.{ "--json", "devbox", "--memory", "2048", "--cpus", "4" } };
    const p1 = (try parseArgs(alloc, &it1)).?;
    try std.testing.expect(p1.json);
    try std.testing.expectEqualStrings("devbox", p1.name);
    try std.testing.expectEqual(@as(u64, 2048), p1.config.memory_mb);
    try std.testing.expectEqual(@as(u8, 4), p1.config.vcpu_count);

    var it2 = SliceIter{ .items = &.{ "box2", "--memory", "1024", "--json" } };
    const p2 = (try parseArgs(alloc, &it2)).?;
    try std.testing.expect(p2.json);
    try std.testing.expectEqualStrings("box2", p2.name);

    var it3 = SliceIter{ .items = &.{"--json"} };
    try std.testing.expectError(error.MissingName, parseArgs(alloc, &it3));
}

test "create: parseArgs does not steal leading option values or cmdline flags" {
    const alloc = std.testing.allocator;
    const SliceIter = struct {
        items: []const []const u8,
        idx: usize = 0,
        fn next(self: *@This()) ?[]const u8 {
            if (self.idx >= self.items.len) return null;
            defer self.idx += 1;
            return self.items[self.idx];
        }
    };

    var it1 = SliceIter{ .items = &.{ "--memory", "2048", "myvm" } };
    const p1 = (try parseArgs(alloc, &it1)).?;
    try std.testing.expect(!p1.json);
    try std.testing.expectEqualStrings("myvm", p1.name);
    try std.testing.expectEqual(@as(u64, 2048), p1.config.memory_mb);

    var it2 = SliceIter{ .items = &.{ "--disk", "root.raw", "myvm", "--json" } };
    const p2 = (try parseArgs(alloc, &it2)).?;
    try std.testing.expect(p2.json);
    try std.testing.expectEqualStrings("myvm", p2.name);
    try std.testing.expectEqualStrings("root.raw", p2.config.disk_path.?);

    var it3 = SliceIter{ .items = &.{ "myvm", "--cmdline", "--json" } };
    const p3 = (try parseArgs(alloc, &it3)).?;
    try std.testing.expect(!p3.json);
    try std.testing.expectEqualStrings("myvm", p3.name);
    try std.testing.expectEqualStrings("--json", p3.config.cmdline);

    var it4 = SliceIter{ .items = &.{ "myvm", "--cmdline", "--help" } };
    const p4 = (try parseArgs(alloc, &it4)).?;
    try std.testing.expectEqualStrings("--help", p4.config.cmdline);

    var it5 = SliceIter{ .items = &.{ "--memory", "2048", "--json" } };
    try std.testing.expectError(error.MissingName, parseArgs(alloc, &it5));

    var it6 = SliceIter{ .items = &.{ "..", "--memory", "512" } };
    try std.testing.expectError(error.InvalidName, parseArgs(alloc, &it6));

    var it7 = SliceIter{ .items = &.{ ".", "--memory", "512" } };
    try std.testing.expectError(error.InvalidName, parseArgs(alloc, &it7));
}

test "create: printHelpTo writes usage and Config options to target fd" {
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    printHelpTo(fds[1]);
    _ = std.c.close(fds[1]);

    var buf: [4096]u8 = undefined;
    const n = std.c.read(fds[0], &buf, buf.len);
    try std.testing.expect(n > 0);
    const out = buf[0..@intCast(n)];
    try std.testing.expect(std.mem.indexOf(u8, out, "Usage: bobrvm create") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "--control-socket") != null);
}

test "create: formatJson produces valid JSON" {
    const alloc = std.testing.allocator;
    const json = try formatJson(alloc, .{
        .id = "cli:devbox",
        .raw_id = "devbox",
        .name = "devbox",
        .source = "cli",
        .os_type = "linux",
        .backend = "hypervisor",
        .cpus = 4,
        .memory_mb = 2048,
        .disk_path = "/tmp/root.raw",
        .config_path = "/tmp/devbox.json",
        .control_socket_path = "/tmp/cli-devbox.sock",
    });
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(JsonOutput, alloc, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("cli:devbox", parsed.value.id);
    try std.testing.expectEqual(@as(u64, 2048), parsed.value.memory_mb);
}

test "create: max-length confirmation, strict name validation, and empty socket fallback" {
    const alloc = std.testing.allocator;
    const SliceIter = struct {
        items: []const []const u8,
        idx: usize = 0,
        fn next(self: *@This()) ?[]const u8 {
            if (self.idx >= self.items.len) return null;
            defer self.idx += 1;
            return self.items[self.idx];
        }
    };

    const max_name = &@as([Config.MAX_NAME_BYTES]u8, @splat('a'));
    var it_max = SliceIter{ .items = &.{max_name} };
    const p_max = (try parseArgs(alloc, &it_max)).?;
    try std.testing.expectEqualStrings(max_name, p_max.name);

    const msg = try formatCreatedMessage(alloc, max_name);
    defer alloc.free(msg);
    try std.testing.expectEqual(
        "Created VM ''\n".len + Config.MAX_NAME_BYTES,
        msg.len,
    );
    try std.testing.expect(std.mem.startsWith(u8, msg, "Created VM '" ++ max_name));
    try std.testing.expect(std.mem.endsWith(u8, msg, "'\n"));

    const bad_names = [_][]const u8{
        "my..vm",
        "a:b",
        ".dotvm",
        "bad\nname",
        "bad\tname",
        &@as([(Config.MAX_NAME_BYTES + 1)]u8, @splat('a')),
    };
    for (bad_names) |bad| {
        var it_bad = SliceIter{ .items = &.{bad} };
        try std.testing.expectError(error.InvalidName, parseArgs(alloc, &it_bad));
    }

    const default_sock = try Inventory.controlSocketPath(alloc, "/tmp/bobrvm-run", .cli, "devbox");
    defer alloc.free(default_sock);
    const from_empty = try resolveControlSocketPath(alloc, "/tmp/bobrvm-run", "devbox", "");
    defer alloc.free(from_empty);
    const from_null = try resolveControlSocketPath(alloc, "/tmp/bobrvm-run", "devbox", null);
    defer alloc.free(from_null);
    const from_custom = try resolveControlSocketPath(alloc, "/tmp/bobrvm-run", "devbox", "/tmp/c.sock");
    defer alloc.free(from_custom);
    try std.testing.expectEqualStrings(default_sock, from_empty);
    try std.testing.expectEqualStrings(default_sock, from_null);
    try std.testing.expectEqualStrings("/tmp/c.sock", from_custom);
}
