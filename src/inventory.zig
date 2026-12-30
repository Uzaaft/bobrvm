//! Unified discovery and management of CLI and native-app VM records, plus
//! managed named snapshot metadata shared with the macOS app.
const Inventory = @This();

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Config = @import("cli/Config.zig");
const ctl = @import("cli/ctl.zig");
const global = @import("global.zig");
const file_compat = @import("compat/file.zig");

arena: std.heap.ArenaAllocator,
entries: []const Entry,

pub const Source = enum { cli, app };
pub const DiskStatus = enum { none, available, missing, inaccessible };

pub const ResolveError = error{
    VmNotFound,
    AmbiguousVmName,
};

pub const SnapshotError = error{
    SnapshotNotFound,
    AmbiguousSnapshotName,
    InvalidSnapshotId,
};

pub const Entry = struct {
    id: []const u8,
    raw_id: []const u8,
    name: []const u8,
    source: Source,
    os_type: []const u8,
    backend: []const u8,
    memory_bytes: u64,
    memory_mb: u64,
    cpus: u8,
    disk_path: ?[]const u8,
    disk_status: DiskStatus,
    config_path: []const u8,
    control_socket_path: []const u8,
    running: bool,
    snapshots_dir: []const u8,
};

pub const ResolvedEntry = struct {
    entry: Entry,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *ResolvedEntry) void {
        self.arena.deinit();
    }
};

pub const SnapshotRecord = struct {
    id: []const u8,
    vm_id: []const u8,
    name: []const u8,
    created_at: []const u8,
    quiesced: bool,
    size_bytes: u64,
    path: []const u8,
};

pub const SnapshotList = struct {
    arena: std.heap.ArenaAllocator,
    records: []const SnapshotRecord,

    pub fn deinit(self: *SnapshotList) void {
        self.arena.deinit();
    }

    /// Resolve a snapshot by exact UUID (case-insensitive) or unique name.
    pub fn find(self: *const SnapshotList, query: []const u8) SnapshotError!SnapshotRecord {
        if (query.len == 0) return error.SnapshotNotFound;
        for (self.records) |rec| {
            if (std.ascii.eqlIgnoreCase(rec.id, query)) return rec;
        }
        var matched: ?SnapshotRecord = null;
        for (self.records) |rec| {
            if (std.mem.eql(u8, rec.name, query)) {
                if (matched != null) return error.AmbiguousSnapshotName;
                matched = rec;
            }
        }
        if (matched) |rec| return rec;
        for (self.records) |rec| {
            if (std.ascii.eqlIgnoreCase(rec.name, query)) {
                if (matched != null) return error.AmbiguousSnapshotName;
                matched = rec;
            }
        }
        return matched orelse error.SnapshotNotFound;
    }
};

/// Optional roots make discovery usable without either store existing.
pub const Roots = struct {
    cli: ?[]const u8 = null,
    app: ?[]const u8 = null,
    cli_snapshots: ?[]const u8 = null,
    app_snapshots: ?[]const u8 = null,
    run_dir: ?[]const u8 = null,
};

/// C projection; every pointer remains valid only during visit's callback.
pub const CEntry = extern struct {
    id: [*:0]const u8,
    name: [*:0]const u8,
    backend: [*:0]const u8,
    config_path: [*:0]const u8,
    disk_path: ?[*:0]const u8,
    memory_bytes: u64,
    cpus: u8,
    source: u8,
    disk_status: u8,
};

pub fn visit(
    roots: Roots,
    callback: *const fn (?*anyopaque, *const CEntry) callconv(.c) void,
    userdata: ?*anyopaque,
) !void {
    var inventory = if (roots.cli == null and roots.app == null)
        try discover(std.heap.c_allocator)
    else
        try load(std.heap.c_allocator, roots);
    defer inventory.deinit();
    const alloc = inventory.arena.allocator();
    for (inventory.entries) |entry| {
        const projection = CEntry{
            .id = try alloc.dupeSentinel(u8, entry.id, 0),
            .name = try alloc.dupeSentinel(u8, entry.name, 0),
            .backend = try alloc.dupeSentinel(u8, entry.backend, 0),
            .config_path = try alloc.dupeSentinel(u8, entry.config_path, 0),
            .disk_path = if (entry.disk_path) |p| try alloc.dupeSentinel(u8, p, 0) else null,
            .memory_bytes = entry.memory_bytes,
            .cpus = entry.cpus,
            .source = @backingInt(entry.source),
            .disk_status = @backingInt(entry.disk_status),
        };
        callback(userdata, &projection);
    }
}

const AppForward = struct {
    hostPort: u16 = 0,
    guestPort: u16 = 0,
};

const AppRecord = struct {
    id: []const u8,
    name: []const u8,
    memoryBytes: u64,
    vcpuCount: u8,
    firmwarePath: ?[]const u8 = null,
    varsPath: ?[]const u8 = null,
    kernelPath: ?[]const u8 = null,
    initrdPath: ?[]const u8 = null,
    cmdline: ?[]const u8 = null,
    diskPath: ?[]const u8 = null,
    diskReadOnly: bool = false,
    isoPath: ?[]const u8 = null,
    vramMB: u64 = 512,
    gpu3DEnabled: ?bool = null,
    soundEnabled: ?bool = null,
    sharedFolderReadOnly: ?bool = null,
    displayWidth: ?u32 = null,
    displayHeight: ?u32 = null,
    networkEnabled: ?bool = null,
    sharedNetworking: ?bool = null,
    networkMAC: ?[]const u8 = null,
    portForwards: ?[]const AppForward = null,
    sharedFolderPath: ?[]const u8 = null,
    backend: ?[]const u8 = null,
    guestSystem: ?[]const u8 = null,
};

const SnapshotJsonRecord = struct {
    id: []const u8,
    vmID: ?[]const u8 = null,
    name: []const u8,
    createdAt: []const u8,
    quiesced: bool = false,
    sizeBytes: u64 = 0,
};

pub fn deinit(self: *Inventory) void {
    self.arena.deinit();
}

pub fn defaultRunDir(alloc: Allocator) ![]u8 {
    const home = std.mem.span(std.c.getenv("HOME") orelse return error.NoHomeDir);
    return std.fs.path.join(alloc, &.{ home, ".config", "bobrvm", "run" });
}

fn defaultCliSnapshotsRoot(alloc: Allocator) ![]u8 {
    const home = std.mem.span(std.c.getenv("HOME") orelse return error.NoHomeDir);
    return std.fs.path.join(alloc, &.{ home, ".config", "bobrvm", "snapshots" });
}

fn defaultAppSupportRoot(alloc: Allocator) !?[]u8 {
    if (builtin.os.tag != .macos) return null;
    const home = std.mem.span(std.c.getenv("HOME") orelse return error.NoHomeDir);
    return try std.fs.path.join(alloc, &.{
        home, "Library", "Application Support", "Bobrvm",
    });
}

pub fn discover(alloc: Allocator) !Inventory {
    const cli_root = try Config.getConfigDir(alloc);
    defer alloc.free(cli_root);
    const cli_snaps = try defaultCliSnapshotsRoot(alloc);
    defer alloc.free(cli_snaps);
    const run_dir = try defaultRunDir(alloc);
    defer alloc.free(run_dir);
    const app_support = try defaultAppSupportRoot(alloc);
    defer if (app_support) |p| alloc.free(p);
    const app_root: ?[]const u8 = if (app_support) |base|
        try std.fs.path.join(alloc, &.{ base, "configs" })
    else
        null;
    defer if (app_root) |p| alloc.free(p);
    const app_snaps: ?[]const u8 = if (app_support) |base|
        try std.fs.path.join(alloc, &.{ base, "snapshots" })
    else
        null;
    defer if (app_snaps) |p| alloc.free(p);
    return load(alloc, .{
        .cli = cli_root,
        .app = app_root,
        .cli_snapshots = cli_snaps,
        .app_snapshots = app_snaps,
        .run_dir = run_dir,
    });
}

/// All returned strings belong to the inventory and survive until deinit.
pub fn load(alloc: Allocator, roots: Roots) !Inventory {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();
    const run_dir = if (roots.run_dir) |d|
        try a.dupe(u8, d)
    else
        defaultRunDir(a) catch try a.dupe(u8, "/tmp/bobrvm-run");
    const cli_snaps = if (roots.cli_snapshots) |d|
        d
    else if (roots.cli) |c|
        try siblingSnapshotsDir(a, c)
    else
        "";
    const app_snaps = if (roots.app_snapshots) |d|
        d
    else if (roots.app) |p|
        try siblingSnapshotsDir(a, p)
    else
        "";

    var entries: std.ArrayList(Entry) = .empty;
    if (roots.cli) |path| try readDirectory(a, &entries, path, .cli, cli_snaps, run_dir);
    if (roots.app) |path| try readDirectory(a, &entries, path, .app, app_snaps, run_dir);
    std.mem.sort(Entry, entries.items, {}, lessThan);
    return .{ .arena = arena, .entries = try entries.toOwnedSlice(a) };
}

fn siblingSnapshotsDir(alloc: Allocator, store_dir: []const u8) ![]const u8 {
    const parent = std.fs.path.dirname(store_dir) orelse store_dir;
    return std.fs.path.join(alloc, &.{ parent, "snapshots" });
}

/// Resolve a VM by full ID (`cli:<name>` / `app:<UUID>`), raw UUID, or name.
pub fn find(self: *const Inventory, query: []const u8) ResolveError!Entry {
    if (query.len == 0) return error.VmNotFound;

    for (self.entries) |entry| {
        const matches = switch (entry.source) {
            .app => std.ascii.eqlIgnoreCase(entry.id, query),
            .cli => std.ascii.startsWithIgnoreCase(query, "cli:") and
                std.mem.eql(u8, entry.raw_id, query[4..]),
        };
        if (matches) return entry;
    }

    if (validUUID(query)) {
        for (self.entries) |entry| {
            if (entry.source == .app and std.ascii.eqlIgnoreCase(entry.raw_id, query)) {
                return entry;
            }
        }
    }

    var exact: ?Entry = null;
    for (self.entries) |entry| {
        if (std.mem.eql(u8, entry.name, query)) {
            if (exact != null) return error.AmbiguousVmName;
            exact = entry;
        }
    }
    if (exact) |entry| return entry;

    var ci: ?Entry = null;
    for (self.entries) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, query)) {
            if (ci != null) return error.AmbiguousVmName;
            ci = entry;
        }
    }
    return ci orelse error.VmNotFound;
}

pub fn resolve(alloc: Allocator, query: []const u8) !ResolvedEntry {
    var inv = try discover(alloc);
    errdefer inv.deinit();
    const entry = try inv.find(query);
    return .{ .entry = entry, .arena = inv.arena };
}

pub fn resolveWithRoots(alloc: Allocator, roots: Roots, query: []const u8) !ResolvedEntry {
    var inv = try load(alloc, roots);
    errdefer inv.deinit();
    const entry = try inv.find(query);
    return .{ .entry = entry, .arena = inv.arena };
}

/// Compute a safe Unix domain socket path strictly under `sun_path` capacity,
/// delegating to `ctl.socketPathInDir` so CLI, runner, and inventory agree byte-for-byte.
pub fn controlSocketPath(
    alloc: Allocator,
    run_dir: []const u8,
    source: Source,
    raw_id: []const u8,
) ![]u8 {
    const prefixed = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ @tagName(source), raw_id });
    defer alloc.free(prefixed);
    return ctl.socketPathInDir(alloc, run_dir, prefixed);
}

/// Probe whether a live control socket server is listening at `path`.
pub fn probeControlSocket(path: []const u8) bool {
    return ctl.isSocketAlive(path);
}

/// Load a runnable CLI `Config` from either a CLI VM or a Hypervisor App VM.
/// Never modifies the on-disk record.
pub fn loadConfig(alloc: Allocator, entry: Entry) !Config.LoadedConfig {
    if (entry.source == .app and
        (!std.mem.eql(u8, entry.backend, "hypervisor") or
            std.ascii.eqlIgnoreCase(entry.os_type, "macOS")))
    {
        return error.UnsupportedBackend;
    }

    const file = try std.Io.Dir.cwd().openFile(global.io(), entry.config_path, .{});
    defer file.close(global.io());
    const bytes = try file_compat.readToEndAlloc(file, alloc, 1024 * 1024);
    defer alloc.free(bytes);

    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();

    const options: std.json.ParseOptions = .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    };

    if (entry.source == .cli) {
        const parsed = try std.json.parseFromSlice(Config, a, bytes, options);
        var cfg = parsed.value;
        cfg.name = try a.dupe(u8, entry.raw_id);
        if (cfg.control_socket_path) |custom| {
            if (custom.len == 0) cfg.control_socket_path = null;
        }
        if (cfg.control_socket_path == null and entry.control_socket_path.len > 0) {
            cfg.control_socket_path = try a.dupe(u8, entry.control_socket_path);
        }
        try cfg.validate();
        return .{ .config = cfg, .arena = arena };
    }

    const parsed = try std.json.parseFromSlice(AppRecord, a, bytes, options);
    const cfg = try mapAppRecordToConfig(a, parsed.value, entry);
    try cfg.validate();
    return .{ .config = cfg, .arena = arena };
}

fn mapAppRecordToConfig(alloc: Allocator, rec: AppRecord, entry: Entry) !Config {
    var cfg = Config{
        .name = rec.name,
        .memory_mb = rec.memoryBytes / (1024 * 1024),
        .vcpu_count = rec.vcpuCount,
        .firmware_path = if (rec.kernelPath == null) rec.firmwarePath else null,
        .vars_path = rec.varsPath,
        .disk_path = rec.diskPath,
        .disk_read_only = rec.diskReadOnly,
        .disk2_path = rec.isoPath,
        .disk2_read_only = true,
        .kernel_path = rec.kernelPath,
        .initrd_path = rec.initrdPath,
        .enable_gpu = true,
        .enable_virgl = rec.gpu3DEnabled orelse false,
        .enable_snd = rec.soundEnabled orelse false,
        .enable_net = rec.networkEnabled orelse true,
        .network_shared = rec.sharedNetworking orelse false,
        .display_width = rec.displayWidth orelse 1280,
        .display_height = rec.displayHeight orelse 800,
        .gpu_memory_mb = if (rec.vramMB > 0) rec.vramMB else 512,
        .shared_dir = rec.sharedFolderPath,
        .share_read_only = rec.sharedFolderReadOnly orelse false,
        .control_socket_path = if (entry.control_socket_path.len > 0)
            try alloc.dupe(u8, entry.control_socket_path)
        else
            null,
    };
    if (rec.cmdline) |cmd| cfg.cmdline = cmd;
    if (rec.networkMAC) |mac| {
        if (mac.len == 6) @memcpy(&cfg.network_mac, mac[0..6]);
    }
    if (std.ascii.eqlIgnoreCase(entry.os_type, "windows")) {
        cfg.enable_ramfb = true;
        cfg.enable_nvme = true;
        if (cfg.firmware_path != null and cfg.kernel_path == null) {
            cfg.enable_usb = true;
            cfg.disk2_optical = cfg.disk2_path != null;
        }
    }
    if (rec.portForwards) |fwds| {
        for (fwds) |f| {
            if (cfg.forward_count >= Config.MAX_FORWARDS) break;
            if (f.hostPort == 0 or f.guestPort == 0) continue;
            cfg.forwards[cfg.forward_count] = .{
                .host_port = f.hostPort,
                .guest_port = f.guestPort,
            };
            cfg.forward_count += 1;
        }
    }
    return cfg;
}

/// Delete a CLI or App VM configuration record (leaves disk images intact).
pub fn deleteVm(entry: Entry) !void {
    if (entry.running or probeControlSocket(entry.control_socket_path)) {
        return error.VmRunning;
    }
    try std.Io.Dir.cwd().deleteFile(global.io(), entry.config_path);
}

/// List managed snapshots under `snapshots_dir`, sorted newest-first.
pub fn listSnapshots(
    alloc: Allocator,
    snapshots_dir: []const u8,
    vm_id: []const u8,
) !SnapshotList {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();

    var records: std.ArrayList(SnapshotRecord) = .empty;
    var dir = std.Io.Dir.cwd().openDir(global.io(), snapshots_dir, .{ .iterate = true }) catch |e| {
        if (e == error.FileNotFound) {
            return .{ .arena = arena, .records = try records.toOwnedSlice(a) };
        }
        return e;
    };
    defer dir.close(global.io());

    var iter = dir.iterate();
    while (try iter.next(global.io())) |sub| {
        if (sub.kind != .directory) continue;
        if (std.mem.startsWith(u8, sub.name, ".")) continue;
        if (!isSafeSnapshotId(sub.name)) continue;
        const snap_dir = try std.fs.path.join(a, &.{ snapshots_dir, sub.name });
        const rec = readSnapshotMetadata(a, snap_dir, sub.name, vm_id) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            continue;
        };
        try records.append(a, rec);
    }

    std.mem.sort(SnapshotRecord, records.items, {}, snapshotNewerThan);
    return .{ .arena = arena, .records = try records.toOwnedSlice(a) };
}

fn snapshotNewerThan(_: void, a: SnapshotRecord, b: SnapshotRecord) bool {
    const order = std.mem.order(u8, a.created_at, b.created_at);
    if (order != .eq) return order == .gt;
    return std.mem.lessThan(u8, a.id, b.id);
}

fn readSnapshotMetadata(
    alloc: Allocator,
    snap_dir: []const u8,
    expected_dir_name: []const u8,
    fallback_vm_id: []const u8,
) !SnapshotRecord {
    if (!isSafeSnapshotId(expected_dir_name)) return error.InvalidSnapshotMetadata;
    const meta_path = try std.fs.path.join(alloc, &.{ snap_dir, "snapshot.json" });
    const file = try std.Io.Dir.cwd().openFile(global.io(), meta_path, .{});
    defer file.close(global.io());
    const bytes = try file_compat.readToEndAlloc(file, alloc, 256 * 1024);
    defer alloc.free(bytes);

    const parsed = try std.json.parseFromSlice(SnapshotJsonRecord, alloc, bytes, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
    const raw = parsed.value;
    if (raw.id.len == 0 or raw.name.len == 0) return error.InvalidSnapshotMetadata;
    if (!isSafeSnapshotId(raw.id) or !std.mem.eql(u8, raw.id, expected_dir_name)) {
        return error.InvalidSnapshotMetadata;
    }
    return .{
        .id = raw.id,
        .vm_id = raw.vmID orelse try alloc.dupe(u8, fallback_vm_id),
        .name = raw.name,
        .created_at = raw.createdAt,
        .quiesced = raw.quiesced,
        .size_bytes = raw.sizeBytes,
        .path = snap_dir,
    };
}

/// Atomically write GUI-compatible `snapshot.json` (`VMSnapshotRecord` schema).
pub fn writeSnapshotMetadata(
    alloc: Allocator,
    snapshot_dir: []const u8,
    record: SnapshotRecord,
) !void {
    try std.Io.Dir.cwd().createDirPath(global.io(), snapshot_dir);
    try ctl.writeSnapshotJson(alloc, snapshot_dir, .{
        .id = record.id,
        .vm_id = record.vm_id,
        .name = record.name,
        .created_at = record.created_at,
        .quiesced = record.quiesced,
        .size_bytes = record.size_bytes,
    });
}

/// Validate `snapshot_id` against path traversal and delete `<snapshots_dir>/<snapshot_id>`.
pub fn deleteSnapshot(alloc: Allocator, snapshots_dir: []const u8, snapshot_id: []const u8) !void {
    if (!isSafeSnapshotId(snapshot_id)) return error.InvalidSnapshotId;
    const snap_dir = try std.fs.path.join(alloc, &.{ snapshots_dir, snapshot_id });
    defer alloc.free(snap_dir);
    try std.Io.Dir.cwd().deleteTree(global.io(), snap_dir);
}

fn isSafeSnapshotId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128) return false;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    for (id) |ch| {
        if (ch == '/' or ch == '\\' or ch == 0) return false;
    }
    return true;
}

/// Generate an uppercase RFC 4122 UUID v4 string compatible with Swift `UUID`.
pub fn generateUuidV4(buf: *[36]u8) []const u8 {
    return ctl.generateUuidV4(buf);
}

/// Format current UTC wall-clock time as ISO-8601 (`YYYY-MM-DDTHH:MM:SSZ`).
pub fn formatIso8601Now(buf: *[20]u8) []const u8 {
    return ctl.formatIso8601Now(buf);
}

/// Compute total regular-file bytes inside `dir_path`.
pub fn directorySizeBytes(alloc: Allocator, dir_path: []const u8) u64 {
    return ctl.directorySizeBytes(alloc, dir_path);
}

fn lessThan(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.id, b.id);
}

fn readDirectory(
    alloc: Allocator,
    entries: *std.ArrayList(Entry),
    path: []const u8,
    source: Source,
    snapshots_root: []const u8,
    run_dir: []const u8,
) !void {
    var dir = std.Io.Dir.cwd().openDir(global.io(), path, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound) return;
        return err;
    };
    defer dir.close(global.io());
    var iter = dir.iterate();
    while (try iter.next(global.io())) |file| {
        if (file.kind != .file or !std.mem.endsWith(u8, file.name, ".json")) continue;
        const config_path = try std.fs.path.join(alloc, &.{ path, file.name });
        const entry = readRecord(
            alloc,
            config_path,
            file.name,
            source,
            snapshots_root,
            run_dir,
        ) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            std.log.scoped(.cli).warn("cannot read VM record '{s}': {}", .{ config_path, err });
            continue;
        };
        try entries.append(alloc, entry);
    }
}

fn readRecord(
    alloc: Allocator,
    path: []const u8,
    filename: []const u8,
    source: Source,
    snapshots_root: []const u8,
    run_dir: []const u8,
) !Entry {
    const file = try std.Io.Dir.cwd().openFile(global.io(), path, .{});
    defer file.close(global.io());
    const bytes = try file_compat.readToEndAlloc(file, alloc, 1024 * 1024);
    defer alloc.free(bytes);
    const key = filename[0 .. filename.len - ".json".len];
    if (key.len == 0) return error.InvalidRecord;
    const options: std.json.ParseOptions = .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    };
    if (source == .cli) {
        Config.validateName(key) catch return error.InvalidRecord;
        const parsed = try std.json.parseFromSlice(Config, alloc, bytes, options);
        var config = parsed.value;
        if (config.control_socket_path) |custom| {
            if (custom.len == 0) config.control_socket_path = null;
        }
        try config.validate();
        const raw_id = try alloc.dupe(u8, key);
        const sock = if (config.control_socket_path) |custom|
            if (custom.len > 0)
                try alloc.dupe(u8, custom)
            else
                try controlSocketPath(alloc, run_dir, .cli, raw_id)
        else
            try controlSocketPath(alloc, run_dir, .cli, raw_id);
        const snaps_dir = if (snapshots_root.len > 0)
            try std.fs.path.join(alloc, &.{ snapshots_root, raw_id })
        else
            "";
        return .{
            .id = try std.fmt.allocPrint(alloc, "cli:{s}", .{key}),
            .raw_id = raw_id,
            .name = try alloc.dupe(u8, key),
            .source = .cli,
            .os_type = if (config.enable_nvme or config.enable_ramfb) "windows" else "linux",
            .backend = "hypervisor",
            .memory_bytes = config.memory_mb * 1024 * 1024,
            .memory_mb = config.memory_mb,
            .cpus = config.vcpu_count,
            .disk_path = config.disk_path,
            .disk_status = diskStatus(config.disk_path),
            .config_path = path,
            .control_socket_path = sock,
            .running = probeControlSocket(sock),
            .snapshots_dir = snaps_dir,
        };
    }
    const parsed = try std.json.parseFromSlice(AppRecord, alloc, bytes, options);
    const config = parsed.value;
    if (!validUUID(key) or !std.ascii.eqlIgnoreCase(key, config.id)) return error.InvalidRecord;
    const id = try std.fmt.allocPrint(alloc, "app:{s}", .{key});
    _ = std.ascii.upperString(id[4..], key);
    const raw_id = id[4..];
    const os_type = config.guestSystem orelse "linux";
    const sock = try controlSocketPath(alloc, run_dir, .app, raw_id);
    const snaps_dir = if (snapshots_root.len > 0)
        try std.fs.path.join(alloc, &.{ snapshots_root, raw_id })
    else
        "";
    return .{
        .id = id,
        .raw_id = raw_id,
        .name = config.name,
        .source = .app,
        .os_type = os_type,
        .backend = config.backend orelse if (std.mem.eql(u8, os_type, "macOS"))
            "virtualization"
        else
            "hypervisor",
        .memory_bytes = config.memoryBytes,
        .memory_mb = config.memoryBytes / (1024 * 1024),
        .cpus = config.vcpuCount,
        .disk_path = config.diskPath,
        .disk_status = diskStatus(config.diskPath),
        .config_path = path,
        .control_socket_path = sock,
        .running = probeControlSocket(sock),
        .snapshots_dir = snaps_dir,
    };
}

pub fn validUUID(value: []const u8) bool {
    if (value.len != 36) return false;
    for (value, 0..) |byte, i| {
        if (i == 8 or i == 13 or i == 18 or i == 23) {
            if (byte != '-') return false;
        } else if (!std.ascii.isHex(byte)) return false;
    }
    return true;
}

fn diskStatus(path: ?[]const u8) DiskStatus {
    const disk_path = path orelse return .none;
    const file = std.Io.Dir.cwd().openFile(global.io(), disk_path, .{}) catch |err| {
        return if (err == error.FileNotFound) .missing else .inaccessible;
    };
    file.close(global.io());
    return .available;
}

fn writeFixture(dir: std.Io.Dir, path: []const u8, bytes: []const u8) !void {
    const file = try dir.createFile(global.io(), path, .{});
    defer file.close(global.io());
    try file.writeStreamingAll(global.io(), bytes);
}

test "inventory discovers both stores without translating or changing records" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cli");
    try tmp.dir.createDirPath(io, "app");
    const uuid = "01234567-89ab-cdef-0123-456789abcdef";
    const cli_json = "{\"name\":\"ignored\",\"memory_mb\":1024,\"vcpu_count\":2}";
    const app_json = "{\"id\":\"" ++ uuid ++ "\",\"name\":\"same\"," ++
        "\"memoryBytes\":2147483648,\"vcpuCount\":4,\"backend\":\"future-backend\"," ++
        "\"diskPath\":\"/nonexistent-bobrvm-inventory-test.raw\",\"extra\":true}";
    try writeFixture(tmp.dir, "cli/same.json", cli_json);
    try writeFixture(tmp.dir, "app/" ++ uuid ++ ".json", app_json);
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const cli_root = try std.fs.path.join(alloc, &.{ root_buffer[0..root_len], "cli" });
    defer alloc.free(cli_root);
    const app_root = try std.fs.path.join(alloc, &.{ root_buffer[0..root_len], "app" });
    defer alloc.free(app_root);
    var inventory = try load(alloc, .{ .cli = cli_root, .app = app_root });
    defer inventory.deinit();
    try std.testing.expectEqual(2, inventory.entries.len);
    const app = inventory.entries[0];
    const cli = inventory.entries[1];
    try std.testing.expectEqualStrings("app:01234567-89AB-CDEF-0123-456789ABCDEF", app.id);
    try std.testing.expectEqualStrings("01234567-89AB-CDEF-0123-456789ABCDEF", app.raw_id);
    try std.testing.expectEqualStrings("future-backend", app.backend);
    try std.testing.expectEqualStrings("linux", app.os_type);
    try std.testing.expectEqual(@as(u64, 2048), app.memory_mb);
    try std.testing.expect(!app.running);
    try std.testing.expectEqual(DiskStatus.missing, app.disk_status);
    try std.testing.expectEqualStrings("cli:same", cli.id);
    try std.testing.expectEqualStrings("same", cli.raw_id);
    try std.testing.expectEqualStrings(app.name, cli.name);
    try std.testing.expectEqual(@as(u64, 1024 * 1024 * 1024), cli.memory_bytes);
    try std.testing.expectEqual(@as(u64, 1024), cli.memory_mb);
    try std.testing.expectEqual(DiskStatus.none, cli.disk_status);
    const saved = try tmp.dir.openFile(io, "app/" ++ uuid ++ ".json", .{});
    defer saved.close(io);
    const unchanged = try file_compat.readToEndAlloc(saved, alloc, 4096);
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings(app_json, unchanged);
    var refreshed = try load(alloc, .{ .cli = cli_root, .app = app_root });
    defer refreshed.deinit();
    try std.testing.expectEqualStrings(app.id, refreshed.entries[0].id);
}

test "inventory handles absent roots and disk availability" {
    var inventory = try load(std.testing.allocator, .{});
    defer inventory.deinit();
    try std.testing.expectEqual(0, inventory.entries.len);
    try std.testing.expect(!validUUID("not-a-uuid"));
    try std.testing.expect(!validUUID("01234567-89ab-cdef-0123-456789abcdeg"));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFixture(tmp.dir, "disk.raw", "disk");
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(global.io(), &root_buffer);
    const path = try std.fs.path.join(std.testing.allocator, &.{
        root_buffer[0..root_len], "disk.raw",
    });
    defer std.testing.allocator.free(path);
    try std.testing.expectEqual(DiskStatus.available, diskStatus(path));
}

test "inventory skips malformed records and retains valid neighbours" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const uuid = "01234567-89AB-CDEF-0123-456789ABCDEF";
    const app_json = "{\"id\":\"" ++ uuid ++ "\",\"name\":\"mac\"," ++
        "\"memoryBytes\":2147483648,\"vcpuCount\":4,\"guestSystem\":\"macOS\"}";
    try writeFixture(tmp.dir, uuid ++ ".json", app_json);
    try writeFixture(tmp.dir, "broken.json", "{");
    try writeFixture(tmp.dir, "not-a-uuid.json", app_json);
    try writeFixture(tmp.dir, "11234567-89AB-CDEF-0123-456789ABCDEF.json", app_json);
    try writeFixture(tmp.dir, "ignored.part", "{");
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    var inventory = try load(alloc, .{ .app = root_buffer[0..root_len] });
    defer inventory.deinit();
    try std.testing.expectEqual(1, inventory.entries.len);
    try std.testing.expectEqualStrings("virtualization", inventory.entries[0].backend);
    try std.testing.expectEqualStrings("macOS", inventory.entries[0].os_type);
    const missing = try std.fs.path.join(alloc, &.{ root_buffer[0..root_len], "absent" });
    defer alloc.free(missing);
    var empty = try load(alloc, .{ .cli = missing, .app = missing });
    defer empty.deinit();
    try std.testing.expectEqual(0, empty.entries.len);
}

test "inventory unified lookup resolves CLI and App VMs by name, UUID, and prefixed ID" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cli");
    try tmp.dir.createDirPath(io, "app");
    const uuid1 = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE";
    const uuid2 = "11111111-2222-4333-8444-555555555555";
    try writeFixture(tmp.dir, "cli/devbox.json", "{\"memory_mb\":1024,\"vcpu_count\":2}");
    try writeFixture(tmp.dir, "cli/shared.json", "{\"memory_mb\":1024,\"vcpu_count\":2}");
    try writeFixture(
        tmp.dir,
        "app/" ++ uuid1 ++ ".json",
        "{\"id\":\"" ++ uuid1 ++ "\",\"name\":\"Ubuntu Desktop\"," ++
            "\"memoryBytes\":4294967296,\"vcpuCount\":4,\"guestSystem\":\"linux\"," ++
            "\"backend\":\"hypervisor\",\"firmwarePath\":\"/QEMU_EFI.fd\"}",
    );
    try writeFixture(
        tmp.dir,
        "app/" ++ uuid2 ++ ".json",
        "{\"id\":\"" ++ uuid2 ++ "\",\"name\":\"shared\"," ++
            "\"memoryBytes\":2147483648,\"vcpuCount\":2,\"guestSystem\":\"windows\"}",
    );

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const cli_root = try std.fs.path.join(alloc, &.{ root_buf[0..root_len], "cli" });
    defer alloc.free(cli_root);
    const app_root = try std.fs.path.join(alloc, &.{ root_buf[0..root_len], "app" });
    defer alloc.free(app_root);

    var inv = try load(alloc, .{ .cli = cli_root, .app = app_root });
    defer inv.deinit();

    // Unique name resolution across both stores
    const by_cli_name = try inv.find("devbox");
    try std.testing.expectEqual(Source.cli, by_cli_name.source);
    const by_app_name = try inv.find("Ubuntu Desktop");
    try std.testing.expectEqual(Source.app, by_app_name.source);
    try std.testing.expectEqualStrings(uuid1, by_app_name.raw_id);

    // Case-insensitive UUID lookup
    const by_uuid = try inv.find("aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee");
    try std.testing.expectEqualStrings(by_app_name.id, by_uuid.id);

    // Ambiguous name detected and disambiguated by prefixed ID
    try std.testing.expectError(error.AmbiguousVmName, inv.find("shared"));
    const disambig_cli = try inv.find("cli:shared");
    try std.testing.expectEqual(Source.cli, disambig_cli.source);
    const disambig_app = try inv.find("app:" ++ uuid2);
    try std.testing.expectEqual(Source.app, disambig_app.source);
    try std.testing.expectEqualStrings("windows", disambig_app.os_type);

    // App VM config loading works cleanly without modifying disk
    var loaded = try loadConfig(alloc, by_app_name);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(u64, 4096), loaded.config.memory_mb);
    try std.testing.expectEqual(@as(u8, 4), loaded.config.vcpu_count);
    try std.testing.expect(loaded.config.enable_gpu);
    try std.testing.expectEqualStrings("/QEMU_EFI.fd", loaded.config.firmware_path.?);

    try std.testing.expectError(error.VmNotFound, inv.find("does-not-exist"));
}

test "inventory managed snapshot metadata matches GUI VMSnapshotRecord schema" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const vm_id = "01234567-89AB-4DEF-8123-456789ABCDEF";
    const snaps_dir = try std.fs.path.join(alloc, &.{ root_buf[0..root_len], "snapshots", vm_id });
    defer alloc.free(snaps_dir);

    var uuid_buf: [36]u8 = undefined;
    const snap1_id = generateUuidV4(&uuid_buf);
    try std.testing.expect(validUUID(snap1_id));
    const snap1_dir = try std.fs.path.join(alloc, &.{ snaps_dir, snap1_id });
    defer alloc.free(snap1_dir);

    try writeSnapshotMetadata(alloc, snap1_dir, .{
        .id = snap1_id,
        .vm_id = vm_id,
        .name = "before-upgrade",
        .created_at = "2026-12-11T10:00:00Z",
        .quiesced = true,
        .size_bytes = 4096,
        .path = snap1_dir,
    });

    // Verify exact Swift VMSnapshotRecord camelCase JSON keys
    const meta_path = try std.fs.path.join(alloc, &.{ snap1_dir, "snapshot.json" });
    defer alloc.free(meta_path);
    const meta_file = try std.Io.Dir.cwd().openFile(io, meta_path, .{});
    defer meta_file.close(io);
    const raw_json = try file_compat.readToEndAlloc(meta_file, alloc, 4096);
    defer alloc.free(raw_json);
    const parsed_meta = try std.json.parseFromSlice(SnapshotJsonRecord, alloc, raw_json, .{});
    defer parsed_meta.deinit();
    try std.testing.expectEqualStrings(snap1_id, parsed_meta.value.id);
    try std.testing.expectEqualStrings(vm_id, parsed_meta.value.vmID.?);
    try std.testing.expectEqualStrings("before-upgrade", parsed_meta.value.name);
    try std.testing.expectEqualStrings("2026-12-11T10:00:00Z", parsed_meta.value.createdAt);
    try std.testing.expect(parsed_meta.value.quiesced);
    try std.testing.expectEqual(@as(u64, 4096), parsed_meta.value.sizeBytes);

    // Add a newer snapshot and check newest-first ordering + lookup + delete
    var uuid2_buf: [36]u8 = undefined;
    const snap2_id = generateUuidV4(&uuid2_buf);
    const snap2_dir = try std.fs.path.join(alloc, &.{ snaps_dir, snap2_id });
    defer alloc.free(snap2_dir);
    try writeSnapshotMetadata(alloc, snap2_dir, .{
        .id = snap2_id,
        .vm_id = vm_id,
        .name = "after-upgrade",
        .created_at = "2026-12-11T12:30:00Z",
        .quiesced = false,
        .size_bytes = 8192,
        .path = snap2_dir,
    });

    var list = try listSnapshots(alloc, snaps_dir, vm_id);
    defer list.deinit();
    try std.testing.expectEqual(@as(usize, 2), list.records.len);
    try std.testing.expectEqualStrings("after-upgrade", list.records[0].name);
    try std.testing.expectEqualStrings("before-upgrade", list.records[1].name);

    const found = try list.find("before-upgrade");
    try std.testing.expectEqualStrings(snap1_id, found.id);

    // Reject path traversal on deleteSnapshot
    try std.testing.expectError(error.InvalidSnapshotId, deleteSnapshot(alloc, snaps_dir, "../bad"));
    try deleteSnapshot(alloc, snaps_dir, snap1_id);

    var after_delete = try listSnapshots(alloc, snaps_dir, vm_id);
    defer after_delete.deinit();
    try std.testing.expectEqual(@as(usize, 1), after_delete.records.len);
    try std.testing.expectEqualStrings(snap2_id, after_delete.records[0].id);

    // Verify ISO-8601 formatting helper delegates cleanly to ctl
    var ts_buf: [20]u8 = undefined;
    const now_ts = formatIso8601Now(&ts_buf);
    try std.testing.expectEqual(@as(usize, 20), now_ts.len);
    try std.testing.expectEqual(@as(u8, 'T'), now_ts[10]);
    try std.testing.expectEqual(@as(u8, 'Z'), now_ts[19]);
}

test "inventory rejects dot-segment and unsafe CLI record filenames" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cli");
    try tmp.dir.createDirPath(io, "snapshots");
    try tmp.dir.createDirPath(io, "victim");
    try writeFixture(tmp.dir, "cli/..json", "{\"memory_mb\":512,\"vcpu_count\":2}");
    try writeFixture(tmp.dir, "cli/...json", "{\"memory_mb\":512,\"vcpu_count\":2}");
    try writeFixture(tmp.dir, "cli/bad\\name.json", "{\"memory_mb\":512,\"vcpu_count\":2}");
    try writeFixture(tmp.dir, "cli/good.json", "{\"memory_mb\":512,\"vcpu_count\":2}");
    try writeFixture(
        tmp.dir,
        "victim/snapshot.json",
        "{\"id\":\"victim\",\"name\":\"trap\",\"createdAt\":\"2026-12-12T00:00:00Z\"}",
    );

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const cli_root = try std.fs.path.join(alloc, &.{ root_buf[0..root_len], "cli" });
    defer alloc.free(cli_root);
    const snaps_root = try std.fs.path.join(alloc, &.{ root_buf[0..root_len], "snapshots" });
    defer alloc.free(snaps_root);

    var inv = try load(alloc, .{ .cli = cli_root, .cli_snapshots = snaps_root });
    defer inv.deinit();
    try std.testing.expectEqual(@as(usize, 1), inv.entries.len);
    try std.testing.expectEqualStrings("cli:good", inv.entries[0].id);
    try std.testing.expectError(error.VmNotFound, inv.find(".."));
    try std.testing.expectError(error.VmNotFound, inv.find("."));
}

test "inventory controlSocketPath delegates directly to ctl.socketPathInDir" {
    const alloc = std.testing.allocator;
    const from_inv = try controlSocketPath(alloc, "/tmp/bobrvm-test-run", .cli, "devbox");
    defer alloc.free(from_inv);
    const from_ctl = try ctl.socketPathInDir(alloc, "/tmp/bobrvm-test-run", "cli:devbox");
    defer alloc.free(from_ctl);
    try std.testing.expectEqualStrings(from_ctl, from_inv);

    const uuid = "01234567-89AB-4DEF-8123-456789ABCDEF";
    const app_inv = try controlSocketPath(alloc, "/tmp/bobrvm-test-run", .app, uuid);
    defer alloc.free(app_inv);
    const app_ctl = try ctl.socketPathInDir(alloc, "/tmp/bobrvm-test-run", "app:" ++ uuid);
    defer alloc.free(app_ctl);
    try std.testing.expectEqualStrings(app_ctl, app_inv);
}

test "inventory controlSocketPath avoids collisions across sanitized ids and long run_dirs" {
    const alloc = std.testing.allocator;

    const space_id = try controlSocketPath(alloc, "/tmp/bobrvm-test-run", .cli, "my vm");
    defer alloc.free(space_id);
    const under_id = try controlSocketPath(alloc, "/tmp/bobrvm-test-run", .cli, "my_vm");
    defer alloc.free(under_id);
    try std.testing.expect(!std.mem.eql(u8, space_id, under_id));

    const colon_id = try controlSocketPath(alloc, "/tmp/bobrvm-test-run", .cli, "a:b");
    defer alloc.free(colon_id);
    const dash_id = try controlSocketPath(alloc, "/tmp/bobrvm-test-run", .cli, "a-b");
    defer alloc.free(dash_id);
    try std.testing.expect(!std.mem.eql(u8, colon_id, dash_id));

    const long_dir_a = "/tmp/" ++ (&@as([105]u8, @splat('a'))) ++ "/run";
    const long_dir_b = "/tmp/" ++ (&@as([105]u8, @splat('b'))) ++ "/run";
    const long_a = try controlSocketPath(alloc, long_dir_a, .cli, "devbox");
    defer alloc.free(long_a);
    const long_b = try controlSocketPath(alloc, long_dir_b, .cli, "devbox");
    defer alloc.free(long_b);
    const expected_prefix = try std.fmt.allocPrint(alloc, "/tmp/bobrvm-{d}/", .{std.c.geteuid()});
    defer alloc.free(expected_prefix);
    try std.testing.expect(std.mem.startsWith(u8, long_a, expected_prefix));
    try std.testing.expect(std.mem.startsWith(u8, long_b, expected_prefix));
    try std.testing.expect(!std.mem.eql(u8, long_a, long_b));
}

test "inventory listSnapshots rejects mismatched or unsafe snapshot.json ids" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const vm_id = "devbox";
    try tmp.dir.createDirPath(io, "snaps/snap-good");
    try tmp.dir.createDirPath(io, "snaps/snap-mismatch");
    try tmp.dir.createDirPath(io, "snaps/snap-traversal");

    try writeFixture(
        tmp.dir,
        "snaps/snap-good/snapshot.json",
        "{\"id\":\"snap-good\",\"vmID\":\"devbox\",\"name\":\"good\"," ++
            "\"createdAt\":\"2026-12-12T00:00:00Z\",\"quiesced\":false,\"sizeBytes\":12}",
    );
    try writeFixture(
        tmp.dir,
        "snaps/snap-mismatch/snapshot.json",
        "{\"id\":\"other-snap\",\"vmID\":\"devbox\",\"name\":\"spoofed\"," ++
            "\"createdAt\":\"2026-12-12T01:00:00Z\",\"quiesced\":false,\"sizeBytes\":12}",
    );
    try writeFixture(
        tmp.dir,
        "snaps/snap-traversal/snapshot.json",
        "{\"id\":\"../victim\",\"vmID\":\"devbox\",\"name\":\"evil\"," ++
            "\"createdAt\":\"2026-12-12T02:00:00Z\",\"quiesced\":false,\"sizeBytes\":12}",
    );

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const snaps_dir = try std.fs.path.join(alloc, &.{ root_buf[0..root_len], "snaps" });
    defer alloc.free(snaps_dir);

    var list = try listSnapshots(alloc, snaps_dir, vm_id);
    defer list.deinit();
    try std.testing.expectEqual(@as(usize, 1), list.records.len);
    try std.testing.expectEqualStrings("snap-good", list.records[0].id);
    try std.testing.expectError(error.SnapshotNotFound, list.find("spoofed"));
    try std.testing.expectError(error.SnapshotNotFound, list.find("evil"));
}

test "inventory treats empty control_socket_path as default and rejects invalid CLI names" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cli");
    try tmp.dir.createDirPath(io, "run");

    // Empty control_socket_path falls back to default derived socket.
    try writeFixture(
        tmp.dir,
        "cli/emptysock.json",
        "{\"memory_mb\":512,\"vcpu_count\":2,\"control_socket_path\":\"\"}",
    );
    // Invalid non-empty control_socket_path (>= 104 bytes) is rejected/skipped.
    try writeFixture(
        tmp.dir,
        "cli/oversizedsock.json",
        "{\"memory_mb\":512,\"vcpu_count\":2,\"control_socket_path\":\"" ++ (&@as([104]u8, @splat('x'))) ++ "\"}",
    );
    // Unsafe CLI record filenames rejected by unified Config.validateName.
    try writeFixture(tmp.dir, "cli/my..vm.json", "{\"memory_mb\":512,\"vcpu_count\":2}");
    try writeFixture(tmp.dir, "cli/.dotvm.json", "{\"memory_mb\":512,\"vcpu_count\":2}");
    try writeFixture(tmp.dir, "cli/-bad.json", "{\"memory_mb\":512,\"vcpu_count\":2}");
    try writeFixture(
        tmp.dir,
        "cli/" ++ (&@as([129]u8, @splat('c'))) ++ ".json",
        "{\"memory_mb\":512,\"vcpu_count\":2}",
    );
    try writeFixture(
        tmp.dir,
        "cli/" ++ (&@as([128]u8, @splat('m'))) ++ ".json",
        "{\"memory_mb\":512,\"vcpu_count\":2}",
    );

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const cli_root = try std.fs.path.join(alloc, &.{ root_buf[0..root_len], "cli" });
    defer alloc.free(cli_root);
    const run_dir = try std.fs.path.join(alloc, &.{ root_buf[0..root_len], "run" });
    defer alloc.free(run_dir);

    var inv = try load(alloc, .{ .cli = cli_root, .run_dir = run_dir });
    defer inv.deinit();
    try std.testing.expectEqual(@as(usize, 2), inv.entries.len);

    const empty_entry = try inv.find("emptysock");
    const expected_sock = try controlSocketPath(alloc, run_dir, .cli, "emptysock");
    defer alloc.free(expected_sock);
    try std.testing.expectEqualStrings(expected_sock, empty_entry.control_socket_path);

    var loaded = try loadConfig(alloc, empty_entry);
    defer loaded.deinit();
    try std.testing.expectEqualStrings(expected_sock, loaded.config.control_socket_path.?);

    _ = try inv.find(&@as([128]u8, @splat('m')));
    try std.testing.expectError(error.VmNotFound, inv.find("my..vm"));
    try std.testing.expectError(error.VmNotFound, inv.find(".dotvm"));
    try std.testing.expectError(error.VmNotFound, inv.find("-bad"));
    try std.testing.expectError(error.VmNotFound, inv.find("oversizedsock"));
}
