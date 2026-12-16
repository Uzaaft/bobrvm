//! `bobrvm list` discovers saved CLI and native-app VMs without importing them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Inventory = @import("../inventory.zig");

const log = std.log.scoped(.cli);

pub const Options = struct {
    json: bool = false,
};

pub const JsonEntry = struct {
    id: []const u8,
    raw_id: []const u8,
    name: []const u8,
    source: []const u8,
    os_type: []const u8,
    backend: []const u8,
    cpus: u8,
    memory_mb: u64,
    memory_bytes: u64,
    disk_path: ?[]const u8,
    disk_status: []const u8,
    config_path: []const u8,
    control_socket_path: []const u8,
    running: bool,
    snapshots_dir: []const u8,
};

pub fn parseArgs(args: anytype) !?Options {
    var opts = Options{};
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return null;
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

    var inventory = try Inventory.discover(alloc);
    defer inventory.deinit();

    if (opts.json) {
        const encoded = try formatJson(alloc, inventory.entries);
        defer alloc.free(encoded);
        write(encoded);
        write("\n");
        return;
    }

    if (inventory.entries.len == 0) {
        write("No VMs configured.\nUse 'bobrvm create <name> [options]' to create one.\n");
        return;
    }
    write("ID\tNAME\tSOURCE\tOS\tBACKEND\tMEMORY (MiB)\tCPUS\tSTATE\tDISK\tDISK STATUS\n");
    for (inventory.entries) |entry| {
        const line = try std.fmt.allocPrint(
            alloc,
            "{s}\t{s}\t{s}\t{s}\t{s}\t{d}\t{d}\t{s}\t{s}\t{s}\n",
            .{
                entry.id,
                entry.name,
                @tagName(entry.source),
                entry.os_type,
                entry.backend,
                entry.memory_mb,
                entry.cpus,
                if (entry.running) "running" else "stopped",
                if (entry.disk_path) |path| std.fs.path.basename(path) else "-",
                @tagName(entry.disk_status),
            },
        );
        defer alloc.free(line);
        write(line);
    }
    write("\nStart any Hypervisor VM with 'bobrvm start <name-or-id>'.\n");
    write("Inspect details with 'bobrvm info <name-or-id> [--json]'.\n");
}

pub fn formatJson(alloc: Allocator, entries: []const Inventory.Entry) ![]u8 {
    var rows = try alloc.alloc(JsonEntry, entries.len);
    defer alloc.free(rows);
    for (entries, 0..) |entry, i| {
        rows[i] = toJsonEntry(entry);
    }
    return std.json.Stringify.valueAlloc(alloc, rows, .{});
}

pub fn toJsonEntry(entry: Inventory.Entry) JsonEntry {
    return .{
        .id = entry.id,
        .raw_id = entry.raw_id,
        .name = entry.name,
        .source = @tagName(entry.source),
        .os_type = entry.os_type,
        .backend = entry.backend,
        .cpus = entry.cpus,
        .memory_mb = entry.memory_mb,
        .memory_bytes = entry.memory_bytes,
        .disk_path = entry.disk_path,
        .disk_status = @tagName(entry.disk_status),
        .config_path = entry.config_path,
        .control_socket_path = entry.control_socket_path,
        .running = entry.running,
        .snapshots_dir = entry.snapshots_dir,
    };
}

fn printHelp() void {
    const help =
        \\Usage: bobrvm list [--json]
        \\
        \\List saved CLI and Bobrvm App virtual machines with live status.
        \\
        \\Options:
        \\  --json    Emit machine-readable JSON array to stdout
        \\
    ;
    write(help);
}

fn write(bytes: []const u8) void {
    _ = std.c.write(std.posix.STDOUT_FILENO, bytes.ptr, bytes.len);
}

test "list: parseArgs handles --json, --help, and rejects unknown flags" {
    const SliceIter = struct {
        items: []const []const u8,
        idx: usize = 0,
        fn next(self: *@This()) ?[]const u8 {
            if (self.idx >= self.items.len) return null;
            defer self.idx += 1;
            return self.items[self.idx];
        }
    };

    var it1 = SliceIter{ .items = &.{"--json"} };
    const o1 = (try parseArgs(&it1)).?;
    try std.testing.expect(o1.json);

    var it2 = SliceIter{ .items = &.{"--help"} };
    try std.testing.expectEqual(@as(?Options, null), try parseArgs(&it2));

    var it3 = SliceIter{ .items = &.{"--bogus"} };
    try std.testing.expectError(error.InvalidArgument, parseArgs(&it3));
}

test "list: formatJson emits valid parseable JSON for empty and mixed inventories" {
    const alloc = std.testing.allocator;

    const empty_json = try formatJson(alloc, &.{});
    defer alloc.free(empty_json);
    const parsed_empty = try std.json.parseFromSlice([]JsonEntry, alloc, empty_json, .{});
    defer parsed_empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), parsed_empty.value.len);

    const sample = [_]Inventory.Entry{
        .{
            .id = "cli:dev",
            .raw_id = "dev",
            .name = "dev",
            .source = .cli,
            .os_type = "linux",
            .backend = "hypervisor",
            .memory_bytes = 2048 * 1024 * 1024,
            .memory_mb = 2048,
            .cpus = 4,
            .disk_path = "/tmp/dev.raw",
            .disk_status = .missing,
            .config_path = "/tmp/dev.json",
            .control_socket_path = "/tmp/cli-dev.sock",
            .running = false,
            .snapshots_dir = "/tmp/snapshots/dev",
        },
        .{
            .id = "app:01234567-89AB-4DEF-8123-456789ABCDEF",
            .raw_id = "01234567-89AB-4DEF-8123-456789ABCDEF",
            .name = "Ubuntu",
            .source = .app,
            .os_type = "linux",
            .backend = "hypervisor",
            .memory_bytes = 4096 * 1024 * 1024,
            .memory_mb = 4096,
            .cpus = 6,
            .disk_path = null,
            .disk_status = .none,
            .config_path = "/tmp/app.json",
            .control_socket_path = "/tmp/app-0123.sock",
            .running = true,
            .snapshots_dir = "/tmp/app-snaps",
        },
    };
    const json = try formatJson(alloc, &sample);
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice([]JsonEntry, alloc, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.len);
    try std.testing.expectEqualStrings("cli", parsed.value[0].source);
    try std.testing.expectEqualStrings("app", parsed.value[1].source);
    try std.testing.expect(parsed.value[1].running);
    try std.testing.expectEqual(@as(u64, 4096), parsed.value[1].memory_mb);
}
