//! Atomic replacement of project warm-state checkpoints, plus managed named
//! snapshot CLI subcommands (`bobrvm snapshot list|create|restore|delete`).

const std = @import("std");
const Allocator = std.mem.Allocator;

const Inventory = @import("../inventory.zig");
const global = @import("../global.zig");
const snapshot_directory = @import("../machine/snapshot_directory.zig");
const ctl = @import("ctl.zig");

const log = std.log.scoped(.cli);

pub const SnapshotAction = enum { list, create, restore, delete };

pub const SnapshotOptions = struct {
    action: SnapshotAction,
    target: []const u8,
    name: ?[]const u8 = null,
    quiesced: bool = false,
    json: bool = false,
};

pub fn replace(
    alloc: Allocator,
    final_path: []const u8,
    context: anytype,
    save: anytype,
) !void {
    const temporary_path = try std.fmt.allocPrintSentinel(
        alloc,
        "{s}.tmp",
        .{final_path},
        0,
    );
    defer alloc.free(temporary_path);

    const io = global.io();
    const cwd = std.Io.Dir.cwd();
    cwd.deleteFile(io, temporary_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    errdefer cwd.deleteFile(io, temporary_path) catch {};
    try save(context, temporary_path);
    try cwd.rename(temporary_path, cwd, final_path, io);
}

pub fn parseSnapshotArgs(args: anytype) !?SnapshotOptions {
    var action_str: ?[]const u8 = null;
    var target: ?[]const u8 = null;
    var name: ?[]const u8 = null;
    var quiesced = false;
    var json = false;

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return null;
        } else if (std.mem.eql(u8, arg, "--quiesced")) {
            quiesced = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            log.warn("unknown argument: {s}", .{arg});
            return error.InvalidArgument;
        } else if (action_str == null) {
            action_str = arg;
        } else if (target == null) {
            target = arg;
        } else if (name == null) {
            name = arg;
        } else {
            return error.InvalidArgument;
        }
    }

    const act_raw = action_str orelse return error.MissingName;
    const action = parseAction(act_raw) orelse return error.InvalidArgument;
    const vm = target orelse return error.MissingName;
    if ((action == .restore or action == .delete) and name == null) {
        return error.InvalidArgument;
    }
    if (action == .list and name != null) {
        return error.InvalidArgument;
    }
    return .{
        .action = action,
        .target = vm,
        .name = name,
        .quiesced = quiesced,
        .json = json,
    };
}

fn parseAction(str: []const u8) ?SnapshotAction {
    if (std.mem.eql(u8, str, "list") or std.mem.eql(u8, str, "ls")) return .list;
    if (std.mem.eql(u8, str, "create") or std.mem.eql(u8, str, "new")) return .create;
    if (std.mem.eql(u8, str, "restore")) return .restore;
    if (std.mem.eql(u8, str, "delete") or std.mem.eql(u8, str, "rm")) return .delete;
    return null;
}

pub fn executeSnapshot(alloc: Allocator, args: *std.process.Args.Iterator) !void {
    const opts = (parseSnapshotArgs(args) catch |err| {
        if (err == error.MissingName) printSnapshotHelpTo(std.posix.STDERR_FILENO);
        return err;
    }) orelse {
        printSnapshotHelpTo(std.posix.STDOUT_FILENO);
        return;
    };

    var resolved = Inventory.resolve(alloc, opts.target) catch |err| {
        switch (err) {
            error.VmNotFound => log.err("VM '{s}' not found", .{opts.target}),
            error.AmbiguousVmName => log.err(
                "VM name '{s}' is ambiguous; pass its full ID",
                .{opts.target},
            ),
            else => {},
        }
        return err;
    };
    defer resolved.deinit();
    const entry = resolved.entry;

    switch (opts.action) {
        .list => try runList(alloc, entry, opts.json),
        .create => try runCreate(alloc, entry, opts.name, opts.quiesced, opts.json),
        .restore => try runRestore(alloc, entry, opts.name.?, opts.json),
        .delete => try runDelete(alloc, entry, opts.name.?, opts.json),
    }
}

fn runList(alloc: Allocator, entry: Inventory.Entry, json: bool) !void {
    var snaps = try Inventory.listSnapshots(alloc, entry.snapshots_dir, entry.raw_id);
    defer snaps.deinit();

    if (json) {
        const encoded = try std.json.Stringify.valueAlloc(alloc, snaps.records, .{});
        defer alloc.free(encoded);
        writeStdout(encoded);
        writeStdout("\n");
        return;
    }

    if (snaps.records.len == 0) {
        writeStdout("No snapshots found.\n");
        return;
    }
    writeStdout("ID\tNAME\tCREATED\tQUIESCED\tSIZE\n");
    for (snaps.records) |rec| {
        const line = try std.fmt.allocPrint(alloc, "{s}\t{s}\t{s}\t{}\t{d}\n", .{
            rec.id, rec.name, rec.created_at, rec.quiesced, rec.size_bytes,
        });
        defer alloc.free(line);
        writeStdout(line);
    }
}

fn runCreate(
    alloc: Allocator,
    entry: Inventory.Entry,
    name_opt: ?[]const u8,
    quiesced: bool,
    json: bool,
) !void {
    var snap_uuid_buf: [36]u8 = undefined;
    const snap_id = Inventory.generateUuidV4(&snap_uuid_buf);
    var ts_buf: [20]u8 = undefined;
    const now_iso = Inventory.formatIso8601Now(&ts_buf);
    const default_name = try std.fmt.allocPrint(alloc, "Snapshot {s} {s}", .{
        now_iso[0..10], now_iso[11..16],
    });
    defer alloc.free(default_name);
    const effective_name = if (name_opt) |n|
        (if (n.len > 0) n else default_name)
    else
        default_name;

    const snap_dir = try std.fs.path.join(alloc, &.{ entry.snapshots_dir, snap_id });
    defer alloc.free(snap_dir);

    var resp = try ctl.snapshotCreate(alloc, entry.control_socket_path, .{
        .name = effective_name,
        .dir = snap_dir,
        .vm_id = entry.raw_id,
        .snapshot_id = snap_id,
        .quiesced = quiesced,
    });
    defer resp.deinit(alloc);

    const record = try buildSnapshotRecord(
        alloc,
        resp,
        snap_id,
        entry.raw_id,
        effective_name,
        now_iso,
        snap_dir,
    );
    try Inventory.writeSnapshotMetadata(alloc, record.path, record);

    if (json) {
        const encoded = try std.json.Stringify.valueAlloc(alloc, record, .{});
        defer alloc.free(encoded);
        writeStdout(encoded);
        writeStdout("\n");
        return;
    }

    const msg = try std.fmt.allocPrint(alloc, "Created snapshot '{s}' ({s})\n", .{
        record.name, record.id,
    });
    defer alloc.free(msg);
    writeStdout(msg);
}

fn buildSnapshotRecord(
    alloc: Allocator,
    resp: ctl.SnapshotCreateResponse,
    fallback_id: []const u8,
    fallback_vm_id: []const u8,
    fallback_name: []const u8,
    fallback_created_at: []const u8,
    fallback_dir: []const u8,
) !Inventory.SnapshotRecord {
    if (resp.id.len > 0 and !std.mem.eql(u8, resp.id, fallback_id)) {
        return error.ProtocolError;
    }
    if (resp.dir.len > 0 and !std.mem.eql(u8, std.fs.path.basename(resp.dir), fallback_id)) {
        return error.ProtocolError;
    }
    const effective_dir = if (resp.dir.len > 0) resp.dir else fallback_dir;
    return .{
        .id = fallback_id,
        .vm_id = if (resp.vm_id.len > 0) resp.vm_id else fallback_vm_id,
        .name = if (resp.name.len > 0) resp.name else fallback_name,
        .created_at = if (resp.created_at.len > 0) resp.created_at else fallback_created_at,
        .quiesced = resp.quiesced,
        .size_bytes = if (resp.size_bytes > 0)
            resp.size_bytes
        else
            Inventory.directorySizeBytes(alloc, effective_dir),
        .path = effective_dir,
    };
}

fn runRestore(alloc: Allocator, entry: Inventory.Entry, query: []const u8, json: bool) !void {
    if (entry.running or Inventory.probeControlSocket(entry.control_socket_path)) {
        log.err("stop VM '{s}' before restoring a snapshot", .{entry.name});
        return error.VmRunning;
    }
    var snaps = try Inventory.listSnapshots(alloc, entry.snapshots_dir, entry.raw_id);
    defer snaps.deinit();
    const snap = try snaps.find(query);

    var loaded = try Inventory.loadConfig(alloc, entry);
    defer loaded.deinit();
    const cfg = loaded.config;

    const state_path = try snapshot_directory.restore(alloc, snap.path, .{
        .disks = .{
            if (cfg.disk_read_only) null else cfg.disk_path,
            if (cfg.disk2_read_only) null else cfg.disk2_path,
        },
        .ram_bytes = cfg.memory_mb * 1024 * 1024,
        .vcpu_count = cfg.vcpu_count,
        .block_present = .{ cfg.disk_path != null, cfg.disk2_path != null },
        .gpu_present = cfg.enable_gpu,
    });
    defer alloc.free(state_path);

    if (json) {
        const encoded = try std.json.Stringify.valueAlloc(alloc, .{
            .restored = true,
            .vm_id = entry.id,
            .snapshot_id = snap.id,
            .name = snap.name,
            .path = snap.path,
            .state_path = state_path,
        }, .{});
        defer alloc.free(encoded);
        writeStdout(encoded);
        writeStdout("\n");
        return;
    }

    const msg = try std.fmt.allocPrint(
        alloc,
        "Restored snapshot '{s}' ({s}); resume with 'bobrvm start {s} --snapshot {s}'\n",
        .{ snap.name, snap.id, entry.name, snap.id },
    );
    defer alloc.free(msg);
    writeStdout(msg);
}

fn runDelete(alloc: Allocator, entry: Inventory.Entry, query: []const u8, json: bool) !void {
    var snaps = try Inventory.listSnapshots(alloc, entry.snapshots_dir, entry.raw_id);
    defer snaps.deinit();
    const snap = try snaps.find(query);
    try Inventory.deleteSnapshot(alloc, entry.snapshots_dir, snap.id);

    if (json) {
        const encoded = try std.json.Stringify.valueAlloc(alloc, .{
            .deleted = true,
            .vm_id = entry.id,
            .id = snap.id,
            .name = snap.name,
        }, .{});
        defer alloc.free(encoded);
        writeStdout(encoded);
        writeStdout("\n");
        return;
    }

    const msg = try std.fmt.allocPrint(alloc, "Deleted snapshot '{s}' ({s})\n", .{
        snap.name, snap.id,
    });
    defer alloc.free(msg);
    writeStdout(msg);
}

fn writeStdout(bytes: []const u8) void {
    writeTo(std.posix.STDOUT_FILENO, bytes);
}

fn writeTo(fd: std.posix.fd_t, bytes: []const u8) void {
    _ = std.c.write(fd, bytes.ptr, bytes.len);
}

fn printSnapshotHelpTo(fd: std.posix.fd_t) void {
    writeTo(fd,
        \\Usage: bobrvm snapshot <list|create|restore|delete> <vm> [name] [--quiesced] [--json]
        \\
        \\Manage named VM snapshots shared with Bobrvm.app.
        \\
        \\Subcommands:
        \\  list <vm> [--json]                       List snapshots for a VM
        \\  create <vm> [name] [--quiesced] [--json] Snapshot a running VM
        \\  restore <vm> <name-or-id> [--json]       Restore a stopped VM's disks from snapshot
        \\  delete <vm> <name-or-id> [--json]        Delete a named snapshot
        \\
    );
}

const TestSaver = struct {
    content: []const u8,
    fail_after_write: bool,

    fn save(self: *const TestSaver, path: [:0]const u8) !void {
        const io = global.io();
        const file = try std.Io.Dir.createFileAbsolute(io, path, .{});
        defer file.close(io);
        try file.writePositionalAll(io, self.content, 0);
        if (self.fail_after_write) return error.SaveFailed;
    }
};

test "checkpoint: failed save preserves the previous checkpoint" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = global.io();
    var path_buffer: [1024]u8 = undefined;
    const directory_len = try tmp.dir.realPath(io, &path_buffer);
    const final_path = try std.fmt.bufPrint(
        path_buffer[directory_len..],
        "/warm.img",
        .{},
    );
    const path = path_buffer[0 .. directory_len + final_path.len];

    const previous = try std.Io.Dir.createFileAbsolute(io, path, .{});
    try previous.writePositionalAll(io, "previous", 0);
    previous.close(io);

    const saver = TestSaver{ .content = "partial", .fail_after_write = true };
    try std.testing.expectError(
        error.SaveFailed,
        replace(std.testing.allocator, path, &saver, TestSaver.save),
    );

    const checkpoint = try std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_only });
    defer checkpoint.close(io);
    var content: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, content.len), try checkpoint.readPositionalAll(
        io,
        &content,
        0,
    ));
    try std.testing.expectEqualStrings("previous", &content);

    const temporary_path = try std.fmt.allocPrint(std.testing.allocator, "{s}.tmp", .{path});
    defer std.testing.allocator.free(temporary_path);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openFileAbsolute(io, temporary_path, .{ .mode = .read_only }),
    );
}

test "checkpoint: successful save atomically replaces the checkpoint" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = global.io();
    var path_buffer: [1024]u8 = undefined;
    const directory_len = try tmp.dir.realPath(io, &path_buffer);
    const final_path = try std.fmt.bufPrint(
        path_buffer[directory_len..],
        "/warm.img",
        .{},
    );
    const path = path_buffer[0 .. directory_len + final_path.len];

    const previous = try std.Io.Dir.createFileAbsolute(io, path, .{});
    try previous.writePositionalAll(io, "old", 0);
    previous.close(io);
    const previous_inode = (try std.Io.Dir.cwd().statFile(io, path, .{})).inode;

    const saver = TestSaver{ .content = "new", .fail_after_write = false };
    try replace(std.testing.allocator, path, &saver, TestSaver.save);

    const saved_inode = (try std.Io.Dir.cwd().statFile(io, path, .{})).inode;
    try std.testing.expect(saved_inode != previous_inode);
    const checkpoint = try std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_only });
    defer checkpoint.close(io);
    var content: [3]u8 = undefined;
    try std.testing.expectEqual(@as(usize, content.len), try checkpoint.readPositionalAll(
        io,
        &content,
        0,
    ));
    try std.testing.expectEqualStrings("new", &content);
}

test "checkpoint: parseSnapshotArgs handles list, create, restore, delete" {
    const SliceIter = struct {
        items: []const []const u8,
        idx: usize = 0,
        fn next(self: *@This()) ?[]const u8 {
            if (self.idx >= self.items.len) return null;
            defer self.idx += 1;
            return self.items[self.idx];
        }
    };

    var it1 = SliceIter{ .items = &.{ "create", "myvm", "clean-install", "--quiesced", "--json" } };
    const o1 = (try parseSnapshotArgs(&it1)).?;
    try std.testing.expectEqual(SnapshotAction.create, o1.action);
    try std.testing.expectEqualStrings("myvm", o1.target);
    try std.testing.expectEqualStrings("clean-install", o1.name.?);
    try std.testing.expect(o1.quiesced);
    try std.testing.expect(o1.json);

    var it2 = SliceIter{ .items = &.{ "list", "myvm", "--json" } };
    const o2 = (try parseSnapshotArgs(&it2)).?;
    try std.testing.expectEqual(SnapshotAction.list, o2.action);
    try std.testing.expect(o2.json);

    var it3 = SliceIter{ .items = &.{ "delete", "myvm" } };
    try std.testing.expectError(error.InvalidArgument, parseSnapshotArgs(&it3));

    var it4 = SliceIter{ .items = &.{"--json"} };
    try std.testing.expectError(error.MissingName, parseSnapshotArgs(&it4));
}

test "checkpoint: buildSnapshotRecord falls back to snap_dir when resp.dir is empty" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = "snapshot-disk-bytes";
    {
        const f = try tmp.dir.createFile(io, "state.bin", .{});
        defer f.close(io);
        try f.writePositionalAll(io, payload, 0);
    }

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const snap_dir = root_buf[0..root_len];

    const resp = ctl.SnapshotCreateResponse{
        .id = &.{},
        .vm_id = &.{},
        .name = &.{},
        .created_at = &.{},
        .quiesced = true,
        .size_bytes = 0,
        .dir = &.{},
    };
    const rec = try buildSnapshotRecord(
        alloc,
        resp,
        "SNAP-UUID",
        "VM-UUID",
        "clean",
        "2026-12-12T00:00:00Z",
        snap_dir,
    );
    try std.testing.expectEqualStrings(snap_dir, rec.path);
    try std.testing.expectEqual(@as(u64, payload.len), rec.size_bytes);
}

test "checkpoint: buildSnapshotRecord rejects mismatched response id or directory" {
    const alloc = std.testing.allocator;
    var snap_id = "SNAP-UUID".*;
    var other_id = "OTHER-UUID".*;
    var vm_id = "VM-UUID".*;
    var name = "clean".*;
    var created = "2026-12-12T00:00:00Z".*;
    var dir_ok = "/tmp/snaps/SNAP-UUID".*;
    var dir_bad = "/tmp/snaps/OTHER-UUID".*;

    const base_resp = ctl.SnapshotCreateResponse{
        .id = &snap_id,
        .vm_id = &vm_id,
        .name = &name,
        .created_at = &created,
        .quiesced = false,
        .size_bytes = 64,
        .dir = &dir_ok,
    };

    const ok = try buildSnapshotRecord(
        alloc,
        base_resp,
        "SNAP-UUID",
        "VM-UUID",
        "clean",
        "2026-12-12T00:00:00Z",
        "/tmp/snaps/SNAP-UUID",
    );
    try std.testing.expectEqualStrings("SNAP-UUID", ok.id);

    var bad_id = base_resp;
    bad_id.id = &other_id;
    try std.testing.expectError(
        error.ProtocolError,
        buildSnapshotRecord(
            alloc,
            bad_id,
            "SNAP-UUID",
            "VM-UUID",
            "clean",
            "2026-12-12T00:00:00Z",
            "/tmp/snaps/SNAP-UUID",
        ),
    );

    var bad_dir = base_resp;
    bad_dir.dir = &dir_bad;
    try std.testing.expectError(
        error.ProtocolError,
        buildSnapshotRecord(
            alloc,
            bad_dir,
            "SNAP-UUID",
            "VM-UUID",
            "clean",
            "2026-12-12T00:00:00Z",
            "/tmp/snaps/SNAP-UUID",
        ),
    );
}

test "checkpoint: printSnapshotHelpTo writes usage to target fd" {
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    printSnapshotHelpTo(fds[1]);
    _ = std.c.close(fds[1]);

    var buf: [1024]u8 = undefined;
    const n = std.c.read(fds[0], &buf, buf.len);
    try std.testing.expect(n > 0);
    try std.testing.expect(
        std.mem.indexOf(u8, buf[0..@intCast(n)], "Usage: bobrvm snapshot") != null,
    );
}

test {
    _ = @import("main.zig");
    _ = @import("list.zig");
    _ = @import("create.zig");
    _ = @import("start.zig");
    _ = @import("delete.zig");
    _ = @import("up.zig");
    _ = @import("fork.zig");
}
