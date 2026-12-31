//! Unified VM lifecycle & live control subcommands:
//! `start`, `info`, `stop`, `screenshot`, `input`, `display`, and `cp`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Config = @import("Config.zig");
const Inventory = @import("../inventory.zig");
const global = @import("../global.zig");
const file_compat = @import("../compat/file.zig");
const ctl = @import("ctl.zig");
const boot_extract = @import("boot_extract.zig");
const distro = @import("distro.zig");
const runner = @import("runner.zig");

const log = std.log.scoped(.cli);

extern "c" fn flock(fd: c_int, operation: c_int) c_int;
const LOCK_EX: c_int = 2;
const LOCK_NB: c_int = 4;

const VmStartLock = struct {
    fd: std.posix.fd_t,

    fn deinit(self: *VmStartLock) void {
        _ = std.c.close(self.fd);
    }
};

pub const StartOptions = struct {
    target: []const u8,
    snapshot: ?[]const u8 = null,
    restore_path: ?[]const u8 = null,
    uefi: bool = false,
    refresh_boot: bool = false,
};

pub const InfoOptions = struct {
    target: []const u8,
    json: bool = false,
};

pub const StopOptions = struct {
    target: []const u8,
    force: bool = false,
    json: bool = false,
};

pub const ScreenshotOptions = struct {
    target: []const u8,
    output_path: ?[]const u8 = null,
    region: ?ctl.Region = null,
    grid: bool = false,
    grid_step: u32 = 100,
    max_width: ?u32 = null,
    if_changed_since: ?u64 = null,
    json: bool = false,
};

pub const InputOptions = struct {
    target: []const u8,
    action: ctl.InputAction,
    action_name: []const u8,
    json: bool = false,
};

pub const DisplayOptions = struct {
    target: []const u8,
    width: u32,
    height: u32,
    scale: u8 = 1,
    json: bool = false,
};

pub const CpDirection = enum { download, upload };

pub const CpOptions = struct {
    target: []const u8,
    guest_path: []const u8,
    local_path: []const u8,
    direction: CpDirection,
    json: bool = false,
};

pub const LiveInfoJson = struct {
    paused: bool,
    qga_connected: bool,
    native_agent_ready: bool,
    guest_ips: []const u8,
    display_width: u32,
    display_height: u32,
    scanout_generation: u64,
};

pub const InfoJson = struct {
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
    live: ?LiveInfoJson = null,
    snapshots: []const Inventory.SnapshotRecord,
};

pub fn execute(alloc: Allocator, args: *std.process.Args.Iterator) !void {
    const opts = (parseStartArgs(args) catch |err| {
        if (err == error.MissingName) printStartHelpTo(std.posix.STDERR_FILENO);
        return err;
    }) orelse {
        printStartHelpTo(std.posix.STDOUT_FILENO);
        return;
    };

    var resolved = try resolveVm(alloc, opts.target);
    defer resolved.deinit();
    const entry = resolved.entry;

    var vm_lock = acquireVmStartLock(alloc, entry) catch |err| {
        if (err == error.VmRunning) {
            log.err(
                "VM '{s}' is already running; stop it with 'bobrvm stop {s}' first",
                .{ entry.name, entry.id },
            );
        }
        return err;
    };
    defer vm_lock.deinit();

    var loaded = Inventory.loadConfig(alloc, entry) catch |err| {
        if (err == error.UnsupportedBackend) {
            log.err(
                "VM '{s}' uses backend '{s}' ({s}); start it from Bobrvm.app",
                .{ entry.name, entry.backend, entry.os_type },
            );
        }
        return err;
    };
    defer loaded.deinit();

    var boot_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer boot_arena_state.deinit();
    try applyStartBootOptions(boot_arena_state.allocator(), entry.raw_id, opts, &loaded.config);

    var snap_list: ?Inventory.SnapshotList = null;
    defer if (snap_list) |*sl| sl.deinit();
    if (opts.snapshot) |snap_query| {
        snap_list = try Inventory.listSnapshots(alloc, entry.snapshots_dir, entry.raw_id);
        const snap = try snap_list.?.find(snap_query);
        loaded.config.restore_path = snap.path;
    } else if (opts.restore_path) |p| {
        loaded.config.restore_path = p;
    }

    log.info("starting {s} VM '{s}' ({s})", .{ @tagName(entry.source), entry.name, entry.id });
    try runStartLoop(
        alloc,
        &loaded.config,
        .{
            .control_socket_path = entry.control_socket_path,
            .vm_id = entry.id,
            .snapshots_dir = entry.snapshots_dir,
        },
        runner.runWithOptions,
        runner.lastRunRequestedReset,
    );
}

fn ensureVmNotRunning(entry: Inventory.Entry) !void {
    if (entry.running or Inventory.probeControlSocket(entry.control_socket_path)) {
        return error.VmRunning;
    }
}

fn applyStartBootOptions(
    arena: Allocator,
    raw_id: []const u8,
    opts: StartOptions,
    config: *Config,
) !void {
    if (opts.uefi) {
        config.kernel_path = null;
        config.initrd_path = null;
        if (config.firmware_path == null) {
            config.firmware_path = (try distro.discoverUefiFirmware(arena)) orelse {
                log.err("--uefi requested but no ARM64 UEFI firmware (QEMU_EFI.fd) was found", .{});
                return error.FirmwareNotFound;
            };
        }
        if (config.vars_path == null) {
            config.vars_path = try Config.getVarsPath(arena, raw_id);
        }
        return;
    }

    const kpath = config.kernel_path orelse return;
    const disk_path = config.disk_path orelse return;
    if (!opts.refresh_boot and distro.fileExists(kpath)) return;

    const out_dir = std.fs.path.dirname(kpath) orelse return;
    log.info("extracting direct-boot kernel/initrd from {s} -> {s}", .{ disk_path, out_dir });
    const extracted = try boot_extract.extractFromRawImage(arena, disk_path, .{
        .output_dir = out_dir,
        .overwrite = true,
    });
    config.kernel_path = extracted.kernel_path;
    config.initrd_path = extracted.initrd_path;
    if (opts.refresh_boot) {
        config.cmdline = extracted.cmdline;
    }
}

fn isSharedSystemTmpDir(dir: []const u8) bool {
    const shared = [_][]const u8{ "/", "/tmp", "/private/tmp", "/var/tmp", "/private/var/tmp" };
    for (shared) |s| {
        if (std.mem.eql(u8, dir, s)) return true;
    }
    return false;
}

fn ensureLockParentDir(sock_path: []const u8) !void {
    const parent = std.fs.path.dirname(sock_path) orelse return;
    var uid_dir_buf: [64]u8 = undefined;
    const uid_dir = std.fmt.bufPrint(&uid_dir_buf, "/tmp/bobrvm-{d}", .{std.c.geteuid()}) catch
        return error.NameTooLong;
    const in_uid_tmp = std.mem.eql(u8, parent, uid_dir) or
        (parent.len > uid_dir.len and
            std.mem.startsWith(u8, parent, uid_dir) and
            parent[uid_dir.len] == '/');
    if (in_uid_tmp) {
        try ctl.ensurePrivateOwnedDir(uid_dir);
        if (!std.mem.eql(u8, parent, uid_dir)) {
            try std.Io.Dir.cwd().createDirPath(global.io(), parent);
            try ctl.ensurePrivateOwnedDir(parent);
        }
    } else if (!isSharedSystemTmpDir(parent)) {
        try std.Io.Dir.cwd().createDirPath(global.io(), parent);
        try ctl.ensurePrivateOwnedDir(parent);
    }
}

fn acquireVmStartLock(alloc: Allocator, entry: Inventory.Entry) !VmStartLock {
    if (entry.running) return error.VmRunning;
    if (entry.control_socket_path.len == 0 or
        entry.control_socket_path.len + ".lock".len >= std.fs.max_path_bytes or
        std.mem.indexOfScalar(u8, entry.control_socket_path, 0) != null)
    {
        return error.InvalidArgument;
    }

    try ensureLockParentDir(entry.control_socket_path);

    const lock_path = try std.fmt.allocPrintSentinel(
        alloc,
        "{s}.lock",
        .{entry.control_socket_path},
        0,
    );
    defer alloc.free(lock_path);

    const fd = std.c.open(
        lock_path.ptr,
        .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true, .NOFOLLOW = true },
        @as(std.c.mode_t, 0o600),
    );
    if (fd < 0) return error.LockFailed;
    errdefer _ = std.c.close(fd);

    _ = std.c.fchmod(fd, 0o600);

    while (true) {
        if (flock(fd, LOCK_EX | LOCK_NB) == 0) break;
        const err = std.c.errno(@as(c_int, -1));
        if (err == .INTR) continue;
        if (err == .AGAIN) return error.VmRunning;
        return error.LockFailed;
    }

    if (Inventory.probeControlSocket(entry.control_socket_path)) {
        return error.VmRunning;
    }
    return .{ .fd = fd };
}

fn runStartLoop(
    alloc: Allocator,
    config: *const Config,
    options: runner.RunOptions,
    run_once: anytype,
    requested_reset: anytype,
) !void {
    // A guest reboot (PSCI SYSTEM_RESET) tears the machine down and starts a
    // fresh one from the same configuration, like power-cycling hardware.
    var current = config.*;
    while (true) {
        try run_once(alloc, &current, options);
        if (!requested_reset()) return;
        // Apply --snapshot/--restore only on the initial boot; subsequent guest
        // reboots cold-boot from the current disk state instead of re-reverting.
        current.restore_path = null;
        if (current.disk2_path != null and std.c.getenv("BOBRVM_EJECT_DISK2_ON_RESET") != null) {
            log.info("ejecting --disk2 after reset", .{});
            current.disk2_path = null;
        }
        log.info("guest requested a reset: rebooting", .{});
    }
}

pub fn executeInfo(alloc: Allocator, args: *std.process.Args.Iterator) !void {
    const opts = (parseInfoArgs(args) catch |err| {
        if (err == error.MissingName) printInfoHelpTo(std.posix.STDERR_FILENO);
        return err;
    }) orelse {
        printInfoHelpTo(std.posix.STDOUT_FILENO);
        return;
    };

    var resolved = try resolveVm(alloc, opts.target);
    defer resolved.deinit();
    const entry = resolved.entry;

    var snaps = try Inventory.listSnapshots(alloc, entry.snapshots_dir, entry.raw_id);
    defer snaps.deinit();

    var live_status: ?ctl.StatusResponse = if (entry.running)
        ctl.queryStatus(alloc, entry.control_socket_path) catch null
    else
        null;
    defer if (live_status) |*s| s.deinit(alloc);

    if (opts.json) {
        const live_json: ?LiveInfoJson = if (live_status) |s| .{
            .paused = s.paused,
            .qga_connected = s.qga_connected,
            .native_agent_ready = s.native_agent_ready,
            .guest_ips = s.guest_ips,
            .display_width = s.display_width,
            .display_height = s.display_height,
            .scanout_generation = s.scanout_generation,
        } else null;
        const encoded = try formatInfoJson(alloc, entry, live_json, snaps.records);
        defer alloc.free(encoded);
        writeStdout(encoded);
        writeStdout("\n");
        return;
    }

    try printInfoHuman(alloc, entry, live_status, snaps.records);
}

pub fn executeStop(alloc: Allocator, args: *std.process.Args.Iterator) !void {
    const opts = (parseStopArgs(args) catch |err| {
        if (err == error.MissingName) printStopHelpTo(std.posix.STDERR_FILENO);
        return err;
    }) orelse {
        printStopHelpTo(std.posix.STDOUT_FILENO);
        return;
    };

    var resolved = try resolveVm(alloc, opts.target);
    defer resolved.deinit();
    const entry = resolved.entry;

    try ctl.stopVm(alloc, entry.control_socket_path, opts.force);

    if (opts.json) {
        const encoded = try std.json.Stringify.valueAlloc(alloc, .{
            .stopped = true,
            .id = entry.id,
            .name = entry.name,
            .force = opts.force,
        }, .{});
        defer alloc.free(encoded);
        writeStdout(encoded);
        writeStdout("\n");
        return;
    }

    const msg = try std.fmt.allocPrint(alloc, "Stopped VM '{s}' ({s})\n", .{ entry.name, entry.id });
    defer alloc.free(msg);
    writeStdout(msg);
}

pub fn executeScreenshot(alloc: Allocator, args: *std.process.Args.Iterator) !void {
    const opts = (parseScreenshotArgs(args) catch |err| {
        if (err == error.MissingName) printScreenshotHelpTo(std.posix.STDERR_FILENO);
        return err;
    }) orelse {
        printScreenshotHelpTo(std.posix.STDOUT_FILENO);
        return;
    };

    var resolved = try resolveVm(alloc, opts.target);
    defer resolved.deinit();
    const entry = resolved.entry;

    var resp = try ctl.screenshot(alloc, entry.control_socket_path, .{
        .region = opts.region,
        .grid = opts.grid,
        .grid_step = opts.grid_step,
        .max_width = opts.max_width,
        .if_changed_since = opts.if_changed_since,
        .output_path = null,
    });
    defer resp.deinit(alloc);

    var saved_path: ?[]const u8 = null;
    if (resp.changed) {
        if (opts.output_path) |out_path| {
            try writeFileBytes(out_path, resp.png_bytes);
            saved_path = out_path;
        }
    }

    if (opts.json) {
        const encoded = try std.json.Stringify.valueAlloc(alloc, .{
            .id = entry.id,
            .changed = resp.changed,
            .generation = resp.generation,
            .width = resp.width,
            .height = resp.height,
            .bytes = resp.png_bytes.len,
            .output_path = saved_path,
        }, .{});
        defer alloc.free(encoded);
        writeStdout(encoded);
        writeStdout("\n");
        return;
    }

    if (saved_path) |path| {
        const msg = if (resp.changed)
            try std.fmt.allocPrint(alloc, "Saved {d}x{d} screenshot (gen {d}) to {s}\n", .{
                resp.width, resp.height, resp.generation, path,
            })
        else
            try std.fmt.allocPrint(alloc, "Unchanged (gen {d})\n", .{resp.generation});
        defer alloc.free(msg);
        writeStdout(msg);
    } else if (resp.changed and resp.png_bytes.len > 0) {
        writeStdout(resp.png_bytes);
    } else {
        const msg = try std.fmt.allocPrint(alloc, "Unchanged (gen {d})\n", .{resp.generation});
        defer alloc.free(msg);
        writeStdout(msg);
    }
}

pub fn executeInput(alloc: Allocator, args: *std.process.Args.Iterator) !void {
    const opts = (parseInputArgs(alloc, args) catch |err| {
        if (err == error.MissingName) printInputHelpTo(std.posix.STDERR_FILENO);
        return err;
    }) orelse {
        printInputHelpTo(std.posix.STDOUT_FILENO);
        return;
    };

    var resolved = try resolveVm(alloc, opts.target);
    defer resolved.deinit();
    const entry = resolved.entry;

    try ctl.sendInput(alloc, entry.control_socket_path, opts.action);

    if (opts.json) {
        const encoded = try std.json.Stringify.valueAlloc(alloc, .{
            .ok = true,
            .id = entry.id,
            .action = opts.action_name,
        }, .{});
        defer alloc.free(encoded);
        writeStdout(encoded);
        writeStdout("\n");
    }
}

pub fn executeDisplay(alloc: Allocator, args: *std.process.Args.Iterator) !void {
    const opts = (parseDisplayArgs(args) catch |err| {
        if (err == error.MissingName) printDisplayHelpTo(std.posix.STDERR_FILENO);
        return err;
    }) orelse {
        printDisplayHelpTo(std.posix.STDOUT_FILENO);
        return;
    };

    var resolved = try resolveVm(alloc, opts.target);
    defer resolved.deinit();
    const entry = resolved.entry;

    const resp = try ctl.displaySet(alloc, entry.control_socket_path, .{
        .width = opts.width,
        .height = opts.height,
        .scale = opts.scale,
    });

    if (opts.json) {
        const encoded = try std.json.Stringify.valueAlloc(alloc, .{
            .ok = true,
            .id = entry.id,
            .width = resp.width,
            .height = resp.height,
            .scale = resp.scale,
        }, .{});
        defer alloc.free(encoded);
        writeStdout(encoded);
        writeStdout("\n");
        return;
    }

    const msg = try std.fmt.allocPrint(alloc, "Display set to {d}x{d}@{d}\n", .{
        resp.width, resp.height, resp.scale,
    });
    defer alloc.free(msg);
    writeStdout(msg);
}

pub fn executeCp(alloc: Allocator, args: *std.process.Args.Iterator) !void {
    const opts = (parseCpArgs(args) catch |err| {
        if (err == error.MissingName) printCpHelpTo(std.posix.STDERR_FILENO);
        return err;
    }) orelse {
        printCpHelpTo(std.posix.STDOUT_FILENO);
        return;
    };

    var resolved = try resolveVm(alloc, opts.target);
    defer resolved.deinit();
    const entry = resolved.entry;

    var bytes_transferred: usize = 0;
    var via_label: []const u8 = "qga";
    switch (opts.direction) {
        .download => {
            var resp = try ctl.fileRead(alloc, entry.control_socket_path, .{
                .guest_path = opts.guest_path,
                .max_bytes = ctl.MAX_FILE_BYTES,
            });
            defer resp.deinit(alloc);
            writeDownloadedFile(opts.local_path, resp) catch |err| {
                if (err == error.PayloadTooLarge) {
                    log.err(
                        "guest file exceeds {d}-byte transfer limit; refusing to write truncated file '{s}'",
                        .{ ctl.MAX_FILE_BYTES, opts.local_path },
                    );
                }
                return err;
            };
            bytes_transferred = resp.bytes.len;
        },
        .upload => {
            const file = try std.Io.Dir.cwd().openFile(global.io(), opts.local_path, .{});
            defer file.close(global.io());
            const bytes = try file_compat.readToEndAlloc(file, alloc, ctl.MAX_FILE_BYTES);
            defer alloc.free(bytes);
            const abs_source = resolveAbsolutePath(alloc, opts.local_path);
            defer if (abs_source) |p| alloc.free(p);
            const resp = try ctl.fileWrite(alloc, entry.control_socket_path, .{
                .guest_path = opts.guest_path,
                .bytes = bytes,
                .host_source_path = abs_source,
            });
            bytes_transferred = resp.bytes_written;
            via_label = @tagName(resp.via);
        },
    }

    if (opts.json) {
        const encoded = try std.json.Stringify.valueAlloc(alloc, .{
            .ok = true,
            .id = entry.id,
            .direction = @tagName(opts.direction),
            .local_path = opts.local_path,
            .guest_path = opts.guest_path,
            .bytes = bytes_transferred,
            .via = via_label,
        }, .{});
        defer alloc.free(encoded);
        writeStdout(encoded);
        writeStdout("\n");
        return;
    }

    const msg = try std.fmt.allocPrint(alloc, "Copied {d} byte(s) ({s})\n", .{
        bytes_transferred, @tagName(opts.direction),
    });
    defer alloc.free(msg);
    writeStdout(msg);
}

pub fn formatInfoJson(
    alloc: Allocator,
    entry: Inventory.Entry,
    live: ?LiveInfoJson,
    snapshots: []const Inventory.SnapshotRecord,
) ![]u8 {
    return std.json.Stringify.valueAlloc(alloc, InfoJson{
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
        .live = live,
        .snapshots = snapshots,
    }, .{});
}

fn printInfoHuman(
    alloc: Allocator,
    entry: Inventory.Entry,
    live: ?ctl.StatusResponse,
    snapshots: []const Inventory.SnapshotRecord,
) !void {
    const header = try std.fmt.allocPrint(alloc,
        \\ID:             {s}
        \\Name:           {s}
        \\Source:         {s}
        \\OS:             {s}
        \\Backend:        {s}
        \\State:          {s}
        \\CPUs:           {d}
        \\Memory:         {d} MiB
        \\Disk:           {s} ({s})
        \\Config:         {s}
        \\Control Socket: {s}
        \\Snapshots Dir:  {s}
        \\
    , .{
        entry.id,
        entry.name,
        @tagName(entry.source),
        entry.os_type,
        entry.backend,
        if (entry.running) "running" else "stopped",
        entry.cpus,
        entry.memory_mb,
        entry.disk_path orelse "-",
        @tagName(entry.disk_status),
        entry.config_path,
        entry.control_socket_path,
        entry.snapshots_dir,
    });
    defer alloc.free(header);
    writeStdout(header);

    if (live) |s| {
        const live_text = try std.fmt.allocPrint(alloc,
            \\Paused:         {}
            \\QGA Connected:  {}
            \\Native Agent:   {}
            \\Guest IPs:      {s}
            \\Display:        {d}x{d} (gen {d})
            \\
        , .{
            s.paused,
            s.qga_connected,
            s.native_agent_ready,
            if (s.guest_ips.len > 0) s.guest_ips else "-",
            s.display_width,
            s.display_height,
            s.scanout_generation,
        });
        defer alloc.free(live_text);
        writeStdout(live_text);
    }

    if (snapshots.len > 0) {
        writeStdout("\nSnapshots:\n");
        for (snapshots) |snap| {
            const line = try std.fmt.allocPrint(alloc, "  {s}\t{s}\t{s}\t{d} B\n", .{
                snap.id, snap.name, snap.created_at, snap.size_bytes,
            });
            defer alloc.free(line);
            writeStdout(line);
        }
    }
}

pub fn parseStartArgs(args: anytype) !?StartOptions {
    var target: ?[]const u8 = null;
    var snapshot: ?[]const u8 = null;
    var restore_path: ?[]const u8 = null;
    var uefi = false;
    var refresh_boot = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return null;
        } else if (std.mem.eql(u8, arg, "--snapshot")) {
            snapshot = args.next() orelse return error.InvalidArgument;
        } else if (std.mem.eql(u8, arg, "--restore")) {
            restore_path = args.next() orelse return error.InvalidArgument;
        } else if (std.mem.eql(u8, arg, "--uefi")) {
            uefi = true;
        } else if (std.mem.eql(u8, arg, "--refresh-boot")) {
            refresh_boot = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            log.warn("unknown argument: {s}", .{arg});
            return error.InvalidArgument;
        } else if (target == null) {
            target = arg;
        } else {
            return error.InvalidArgument;
        }
    }
    if (snapshot != null and restore_path != null) return error.InvalidArgument;
    if (uefi and refresh_boot) return error.InvalidArgument;
    return .{
        .target = target orelse return error.MissingName,
        .snapshot = snapshot,
        .restore_path = restore_path,
        .uefi = uefi,
        .refresh_boot = refresh_boot,
    };
}

pub fn parseInfoArgs(args: anytype) !?InfoOptions {
    var target: ?[]const u8 = null;
    var json = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return null;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.InvalidArgument;
        } else if (target == null) {
            target = arg;
        } else {
            return error.InvalidArgument;
        }
    }
    return .{ .target = target orelse return error.MissingName, .json = json };
}

pub fn parseStopArgs(args: anytype) !?StopOptions {
    var target: ?[]const u8 = null;
    var force = false;
    var json = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return null;
        } else if (std.mem.eql(u8, arg, "--force") or std.mem.eql(u8, arg, "-f")) {
            force = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.InvalidArgument;
        } else if (target == null) {
            target = arg;
        } else {
            return error.InvalidArgument;
        }
    }
    return .{ .target = target orelse return error.MissingName, .force = force, .json = json };
}

pub fn parseScreenshotArgs(args: anytype) !?ScreenshotOptions {
    var opts = ScreenshotOptions{ .target = "" };
    var target: ?[]const u8 = null;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return null;
        } else if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            opts.output_path = args.next() orelse return error.InvalidArgument;
        } else if (std.mem.eql(u8, arg, "--region")) {
            const val = args.next() orelse return error.InvalidArgument;
            opts.region = try parseRegion(val);
        } else if (std.mem.eql(u8, arg, "--grid")) {
            opts.grid = true;
        } else if (std.mem.eql(u8, arg, "--grid-step")) {
            const val = args.next() orelse return error.InvalidArgument;
            const step = std.fmt.parseInt(u32, val, 10) catch return error.InvalidArgument;
            if (step == 0) return error.InvalidArgument;
            opts.grid_step = step;
        } else if (std.mem.eql(u8, arg, "--max-width")) {
            const val = args.next() orelse return error.InvalidArgument;
            const mw = std.fmt.parseInt(u32, val, 10) catch return error.InvalidArgument;
            if (mw < 16 or mw > ctl.MAX_DISPLAY_DIM) return error.InvalidArgument;
            opts.max_width = mw;
        } else if (std.mem.eql(u8, arg, "--if-changed-since")) {
            const val = args.next() orelse return error.InvalidArgument;
            opts.if_changed_since = std.fmt.parseInt(u64, val, 10) catch return error.InvalidArgument;
        } else if (std.mem.eql(u8, arg, "--json")) {
            opts.json = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.InvalidArgument;
        } else if (target == null) {
            target = arg;
        } else {
            return error.InvalidArgument;
        }
    }
    opts.target = target orelse return error.MissingName;
    return opts;
}

fn parseRegion(text: []const u8) !ctl.Region {
    var it = std.mem.splitScalar(u8, text, ',');
    const xs = it.next() orelse return error.InvalidArgument;
    const ys = it.next() orelse return error.InvalidArgument;
    const ws = it.next() orelse return error.InvalidArgument;
    const hs = it.next() orelse return error.InvalidArgument;
    if (it.next() != null) return error.InvalidArgument;
    const region = ctl.Region{
        .x = std.fmt.parseInt(u32, xs, 10) catch return error.InvalidArgument,
        .y = std.fmt.parseInt(u32, ys, 10) catch return error.InvalidArgument,
        .width = std.fmt.parseInt(u32, ws, 10) catch return error.InvalidArgument,
        .height = std.fmt.parseInt(u32, hs, 10) catch return error.InvalidArgument,
    };
    if (region.width == 0 or region.height == 0 or
        region.width > ctl.MAX_DISPLAY_DIM or region.height > ctl.MAX_DISPLAY_DIM)
    {
        return error.InvalidArgument;
    }
    return region;
}

fn isSignedIntToken(arg: []const u8) bool {
    _ = std.fmt.parseInt(i32, arg, 10) catch return false;
    return true;
}

pub fn parseInputArgs(alloc: Allocator, args: anytype) !?InputOptions {
    var positional: std.ArrayList([]const u8) = .empty;
    defer positional.deinit(alloc);
    var json = false;
    var button: ctl.MouseButton = .left;
    var count: u8 = 1;
    var end_of_options = false;

    while (args.next()) |arg| {
        const expecting_type_text = positional.items.len == 2 and
            std.mem.eql(u8, positional.items[1], "type");
        if (end_of_options or expecting_type_text) {
            if (!end_of_options and std.mem.eql(u8, arg, "--")) {
                end_of_options = true;
                continue;
            }
            try positional.append(alloc, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            end_of_options = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return null;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, arg, "--button")) {
            const val = args.next() orelse return error.InvalidArgument;
            button = std.meta.stringToEnum(ctl.MouseButton, val) orelse
                return error.InvalidArgument;
        } else if (std.mem.eql(u8, arg, "--count")) {
            const val = args.next() orelse return error.InvalidArgument;
            count = std.fmt.parseInt(u8, val, 10) catch return error.InvalidArgument;
            if (count == 0 or count > ctl.MAX_CLICK_COUNT) return error.InvalidArgument;
        } else if (std.mem.startsWith(u8, arg, "-") and positional.items.len < 2) {
            return error.InvalidArgument;
        } else if (std.mem.startsWith(u8, arg, "-") and
            !(std.mem.eql(u8, positional.items[1], "scroll") and isSignedIntToken(arg)) and
            !(positional.items.len == 2 and
                std.mem.eql(u8, positional.items[1], "key") and
                std.mem.eql(u8, arg, "-")))
        {
            return error.InvalidArgument;
        } else {
            try positional.append(alloc, arg);
        }
    }

    if (positional.items.len < 2) return error.MissingName;
    return try buildInputOptions(
        positional.items[0],
        positional.items[1],
        positional.items[2..],
        button,
        count,
        json,
    );
}

fn buildInputOptions(
    target: []const u8,
    kind: []const u8,
    rest: []const []const u8,
    button: ctl.MouseButton,
    count: u8,
    json: bool,
) !InputOptions {
    if (std.mem.eql(u8, kind, "type")) {
        if (rest.len != 1) return error.InvalidArgument;
        if (rest[0].len == 0 or rest[0].len > ctl.MAX_TEXT_INPUT_BYTES) {
            return error.InvalidArgument;
        }
        if (!std.unicode.utf8ValidateSlice(rest[0])) return error.InvalidArgument;
        return .{
            .target = target,
            .action = .{ .type_text = rest[0] },
            .action_name = "type",
            .json = json,
        };
    } else if (std.mem.eql(u8, kind, "key")) {
        if (rest.len != 1 or rest[0].len == 0) return error.InvalidArgument;
        _ = ctl.parseKeyCombo(rest[0]) catch return error.InvalidArgument;
        return .{
            .target = target,
            .action = .{ .key = rest[0] },
            .action_name = "key",
            .json = json,
        };
    } else if (std.mem.eql(u8, kind, "move") or std.mem.eql(u8, kind, "mouse_move")) {
        if (rest.len != 2) return error.InvalidArgument;
        const x = std.fmt.parseInt(i32, rest[0], 10) catch return error.InvalidArgument;
        const y = std.fmt.parseInt(i32, rest[1], 10) catch return error.InvalidArgument;
        if (x < 0 or y < 0 or x > ctl.MAX_DISPLAY_DIM or y > ctl.MAX_DISPLAY_DIM) {
            return error.InvalidArgument;
        }
        return .{
            .target = target,
            .action = .{ .mouse_move = .{ .x = x, .y = y } },
            .action_name = "move",
            .json = json,
        };
    } else if (std.mem.eql(u8, kind, "click")) {
        if (rest.len != 2) return error.InvalidArgument;
        const x = std.fmt.parseInt(i32, rest[0], 10) catch return error.InvalidArgument;
        const y = std.fmt.parseInt(i32, rest[1], 10) catch return error.InvalidArgument;
        if (x < 0 or y < 0 or x > ctl.MAX_DISPLAY_DIM or y > ctl.MAX_DISPLAY_DIM) {
            return error.InvalidArgument;
        }
        return .{
            .target = target,
            .action = .{ .click = .{ .x = x, .y = y, .button = button, .count = count } },
            .action_name = "click",
            .json = json,
        };
    } else if (std.mem.eql(u8, kind, "scroll")) {
        if (rest.len != 2) return error.InvalidArgument;
        const dx = std.fmt.parseInt(i32, rest[0], 10) catch return error.InvalidArgument;
        const dy = std.fmt.parseInt(i32, rest[1], 10) catch return error.InvalidArgument;
        if (dx < -ctl.MAX_SCROLL_DELTA or dx > ctl.MAX_SCROLL_DELTA or
            dy < -ctl.MAX_SCROLL_DELTA or dy > ctl.MAX_SCROLL_DELTA)
        {
            return error.InvalidArgument;
        }
        return .{
            .target = target,
            .action = .{ .scroll = .{ .dx = dx, .dy = dy } },
            .action_name = "scroll",
            .json = json,
        };
    }
    return error.InvalidArgument;
}

pub fn parseDisplayArgs(args: anytype) !?DisplayOptions {
    var target: ?[]const u8 = null;
    var spec: ?[]const u8 = null;
    var json = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return null;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.InvalidArgument;
        } else if (target == null) {
            target = arg;
        } else if (spec == null) {
            spec = arg;
        } else {
            return error.InvalidArgument;
        }
    }
    const vm = target orelse return error.MissingName;
    const mode = spec orelse return error.InvalidArgument;
    const parsed_mode = try parseDisplaySpec(mode);
    return .{
        .target = vm,
        .width = parsed_mode.width,
        .height = parsed_mode.height,
        .scale = parsed_mode.scale,
        .json = json,
    };
}

fn parseDisplaySpec(mode: []const u8) !struct { width: u32, height: u32, scale: u8 } {
    var scale: u8 = 1;
    var dims = mode;
    if (std.mem.indexOfScalar(u8, mode, '@')) |at| {
        dims = mode[0..at];
        const scale_str = mode[at + 1 ..];
        scale = std.fmt.parseInt(u8, scale_str, 10) catch return error.InvalidArgument;
        if (scale != 1 and scale != 2) return error.InvalidArgument;
    }
    const sep = std.mem.indexOfScalar(u8, dims, 'x') orelse return error.InvalidArgument;
    const width = std.fmt.parseInt(u32, dims[0..sep], 10) catch return error.InvalidArgument;
    const height = std.fmt.parseInt(u32, dims[sep + 1 ..], 10) catch return error.InvalidArgument;
    const scaled_width = std.math.mul(u64, width, scale) catch return error.InvalidArgument;
    const scaled_height = std.math.mul(u64, height, scale) catch return error.InvalidArgument;
    if (width < ctl.MIN_DISPLAY_WIDTH or scaled_width > ctl.MAX_DISPLAY_DIM) {
        return error.InvalidArgument;
    }
    if (height < ctl.MIN_DISPLAY_HEIGHT or scaled_height > ctl.MAX_DISPLAY_DIM) {
        return error.InvalidArgument;
    }
    return .{ .width = width, .height = height, .scale = scale };
}

pub fn parseCpArgs(args: anytype) !?CpOptions {
    var src: ?[]const u8 = null;
    var dst: ?[]const u8 = null;
    var json = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return null;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.InvalidArgument;
        } else if (src == null) {
            src = arg;
        } else if (dst == null) {
            dst = arg;
        } else {
            return error.InvalidArgument;
        }
    }
    const s = src orelse return error.MissingName;
    const d = dst orelse return error.InvalidArgument;
    const s_remote = splitRemoteEndpoint(s);
    const d_remote = splitRemoteEndpoint(d);
    if (s_remote != null and d_remote != null) return error.InvalidArgument;
    if (s_remote == null and d_remote == null) return error.InvalidArgument;

    if (s_remote) |rem| {
        return .{
            .target = rem.vm,
            .guest_path = rem.path,
            .local_path = d,
            .direction = .download,
            .json = json,
        };
    }
    const rem = d_remote.?;
    return .{
        .target = rem.vm,
        .guest_path = rem.path,
        .local_path = s,
        .direction = .upload,
        .json = json,
    };
}

fn splitRemoteEndpoint(spec: []const u8) ?struct { vm: []const u8, path: []const u8 } {
    if (spec.len == 0 or std.mem.startsWith(u8, spec, "/") or std.mem.startsWith(u8, spec, ".")) {
        return null;
    }
    var search_start: usize = 0;
    if (std.ascii.startsWithIgnoreCase(spec, "cli:") or
        std.ascii.startsWithIgnoreCase(spec, "app:"))
    {
        search_start = 4;
    }
    const colon = std.mem.indexOfScalarPos(u8, spec, search_start, ':') orelse return null;
    const vm = spec[0..colon];
    if (std.mem.indexOfScalar(u8, vm, '/') != null) return null;
    const path = spec[colon + 1 ..];
    if (vm.len == 0 or path.len == 0) return null;
    if (search_start > 0 and vm.len == search_start) return null;
    return .{ .vm = vm, .path = path };
}

fn resolveVm(alloc: Allocator, query: []const u8) !Inventory.ResolvedEntry {
    return Inventory.resolve(alloc, query) catch |err| {
        switch (err) {
            error.VmNotFound => log.err("VM '{s}' not found", .{query}),
            error.AmbiguousVmName => log.err(
                "VM name '{s}' is ambiguous; pass its full ID (from 'bobrvm list')",
                .{query},
            ),
            else => {},
        }
        return err;
    };
}

fn resolveAbsolutePath(alloc: Allocator, path: []const u8) ?[]u8 {
    if (std.fs.path.isAbsolute(path)) {
        return std.fs.path.resolve(alloc, &.{path}) catch null;
    }
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_ptr = std.c.getcwd(&cwd_buf, cwd_buf.len) orelse return null;
    const cwd = std.mem.span(@as([*:0]u8, @ptrCast(cwd_ptr)));
    return std.fs.path.resolve(alloc, &.{ cwd, path }) catch null;
}

fn writeDownloadedFile(local_path: []const u8, resp: ctl.FileReadResponse) !void {
    if (resp.truncated) return error.PayloadTooLarge;
    try writeFileBytes(local_path, resp.bytes);
}

fn writeFileBytes(path: []const u8, bytes: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(global.io(), path, .{});
    defer file.close(global.io());
    try file.writePositionalAll(global.io(), bytes, 0);
}

fn writeStdout(bytes: []const u8) void {
    writeTo(std.posix.STDOUT_FILENO, bytes);
}

fn writeTo(fd: std.posix.fd_t, bytes: []const u8) void {
    _ = std.c.write(fd, bytes.ptr, bytes.len);
}

fn printStartHelpTo(fd: std.posix.fd_t) void {
    writeTo(fd,
        \\Usage: bobrvm start <name-or-id> [--uefi | --refresh-boot]
        \\                    [--snapshot <name-or-id> | --restore <path>]
        \\
        \\Start a saved CLI or Bobrvm App VM (Hypervisor backend) by name, UUID, or full ID.
        \\
        \\Options:
        \\  --uefi               Override direct-kernel fast boot and boot via UEFI firmware
        \\  --refresh-boot       Re-extract direct-boot kernel/initrd from disk before boot
        \\  --snapshot <query>   Restore a named snapshot before starting
        \\  --restore <path>     Restore from a suspend image or snapshot directory
        \\
        \\Examples:
        \\  bobrvm start myvm
        \\  bobrvm start myvm --uefi
        \\  bobrvm start "Ubuntu Desktop"
        \\  bobrvm start 01234567-89AB-4DEF-8123-456789ABCDEF --snapshot clean
        \\
    );
}

fn printInfoHelpTo(fd: std.posix.fd_t) void {
    writeTo(fd,
        \\Usage: bobrvm info <name-or-id> [--json]
        \\
        \\Show detailed metadata, live control status, and managed snapshots for a VM.
        \\
    );
}

fn printStopHelpTo(fd: std.posix.fd_t) void {
    writeTo(fd,
        \\Usage: bobrvm stop <name-or-id> [--force] [--json]
        \\
        \\Stop a running VM over its control socket (graceful by default; --force stops immediately).
        \\
    );
}

fn printScreenshotHelpTo(fd: std.posix.fd_t) void {
    writeTo(fd,
        \\Usage: bobrvm screenshot <vm> [-o out.png] [--region x,y,w,h] [--grid]
        \\                         [--grid-step N] [--max-width N]
        \\                         [--if-changed-since G] [--json]
        \\
        \\Capture a live PNG screenshot from a running VM's framebuffer.
        \\
    );
}

fn printInputHelpTo(fd: std.posix.fd_t) void {
    writeTo(fd,
        \\Usage: bobrvm input <vm> <action> [args...] [--json]
        \\
        \\Actions:
        \\  type <text>                              Type UTF-8 text into the guest
        \\  key <key-or-combo>                       Press a key (e.g. Return, Escape, Ctrl+C)
        \\  move <x> <y>                             Move pointer to coordinates
        \\  click <x> <y> [--button left|right|middle] [--count N]
        \\  scroll <dx> <dy>                         Send scroll wheel delta
        \\
    );
}

fn printDisplayHelpTo(fd: std.posix.fd_t) void {
    writeTo(fd,
        \\Usage: bobrvm display <vm> <WIDTHxHEIGHT[@SCALE]> [--json]
        \\
        \\Set fixed display resolution and scale (e.g. 1280x800 or 1920x1080@2).
        \\
    );
}

fn printCpHelpTo(fd: std.posix.fd_t) void {
    writeTo(fd,
        \\Usage: bobrvm cp <vm>:<remote-path> <local-path> [--json]
        \\       bobrvm cp <local-path> <vm>:<remote-path> [--json]
        \\
        \\Copy files between the host and a running guest VM over the control socket.
        \\
    );
}

test "start: arg parsers handle info, stop, screenshot, input, display, cp" {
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

    var it_info = SliceIter{ .items = &.{ "myvm", "--json" } };
    const info_opts = (try parseInfoArgs(&it_info)).?;
    try std.testing.expect(info_opts.json);
    try std.testing.expectEqualStrings("myvm", info_opts.target);

    var it_stop = SliceIter{ .items = &.{ "myvm", "--force", "--json" } };
    const stop_opts = (try parseStopArgs(&it_stop)).?;
    try std.testing.expect(stop_opts.force);
    try std.testing.expect(stop_opts.json);

    var it_ss = SliceIter{ .items = &.{
        "myvm",        "-o",  "shot.png",           "--region", "10,20,300,200", "--grid",
        "--max-width", "800", "--if-changed-since", "42",       "--json",
    } };
    const ss_opts = (try parseScreenshotArgs(&it_ss)).?;
    try std.testing.expectEqualStrings("shot.png", ss_opts.output_path.?);
    try std.testing.expectEqual(@as(u32, 10), ss_opts.region.?.x);
    try std.testing.expectEqual(@as(u32, 300), ss_opts.region.?.width);
    try std.testing.expect(ss_opts.grid);
    try std.testing.expectEqual(@as(?u32, 800), ss_opts.max_width);
    try std.testing.expectEqual(@as(?u64, 42), ss_opts.if_changed_since);
    try std.testing.expect(ss_opts.json);

    var it_bad_region = SliceIter{ .items = &.{ "myvm", "--region", "0,0,0,100" } };
    try std.testing.expectError(error.InvalidArgument, parseScreenshotArgs(&it_bad_region));

    var it_click = SliceIter{ .items = &.{
        "myvm", "click", "120", "240", "--button", "right", "--count", "2", "--json",
    } };
    const click_opts = (try parseInputArgs(alloc, &it_click)).?;
    try std.testing.expect(click_opts.json);
    try std.testing.expectEqual(@as(i32, 120), click_opts.action.click.x);
    try std.testing.expectEqual(ctl.MouseButton.right, click_opts.action.click.button);
    try std.testing.expectEqual(@as(u8, 2), click_opts.action.click.count);

    var it_disp = SliceIter{ .items = &.{ "myvm", "1920x1080@2", "--json" } };
    const disp_opts = (try parseDisplayArgs(&it_disp)).?;
    try std.testing.expectEqual(@as(u32, 1920), disp_opts.width);
    try std.testing.expectEqual(@as(u32, 1080), disp_opts.height);
    try std.testing.expectEqual(@as(u8, 2), disp_opts.scale);

    var it_cp_dl = SliceIter{ .items = &.{ "cli:myvm:/etc/hosts", "./hosts", "--json" } };
    const cp_dl = (try parseCpArgs(&it_cp_dl)).?;
    try std.testing.expectEqual(CpDirection.download, cp_dl.direction);
    try std.testing.expectEqualStrings("cli:myvm", cp_dl.target);
    try std.testing.expectEqualStrings("/etc/hosts", cp_dl.guest_path);
    try std.testing.expectEqualStrings("./hosts", cp_dl.local_path);

    var it_cp_ul = SliceIter{ .items = &.{ "./script.sh", "myvm:/tmp/script.sh" } };
    const cp_ul = (try parseCpArgs(&it_cp_ul)).?;
    try std.testing.expectEqual(CpDirection.upload, cp_ul.direction);
    try std.testing.expectEqualStrings("myvm", cp_ul.target);
    try std.testing.expectEqualStrings("/tmp/script.sh", cp_ul.guest_path);

    var it_cp_bad = SliceIter{ .items = &.{ "./a", "./b" } };
    try std.testing.expectError(error.InvalidArgument, parseCpArgs(&it_cp_bad));

    const resolved_rel = resolveAbsolutePath(alloc, "./relative/file.txt").?;
    defer alloc.free(resolved_rel);
    try std.testing.expect(std.fs.path.isAbsolute(resolved_rel));
    try std.testing.expect(std.mem.endsWith(u8, resolved_rel, "/relative/file.txt"));

    const resolved_abs = resolveAbsolutePath(alloc, "/tmp/../tmp/a.txt").?;
    defer alloc.free(resolved_abs);
    try std.testing.expectEqualStrings("/tmp/a.txt", resolved_abs);
}

test "start: formatInfoJson produces valid JSON with live status and snapshots" {
    const alloc = std.testing.allocator;
    const entry = Inventory.Entry{
        .id = "app:01234567-89AB-4DEF-8123-456789ABCDEF",
        .raw_id = "01234567-89AB-4DEF-8123-456789ABCDEF",
        .name = "Ubuntu",
        .source = .app,
        .os_type = "linux",
        .backend = "hypervisor",
        .memory_bytes = 4096 * 1024 * 1024,
        .memory_mb = 4096,
        .cpus = 4,
        .disk_path = "/tmp/ubuntu.raw",
        .disk_status = .available,
        .config_path = "/tmp/ubuntu.json",
        .control_socket_path = "/tmp/app-0123.sock",
        .running = true,
        .snapshots_dir = "/tmp/snapshots/0123",
    };
    const snaps = [_]Inventory.SnapshotRecord{.{
        .id = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE",
        .vm_id = entry.raw_id,
        .name = "clean",
        .created_at = "2026-12-11T12:00:00Z",
        .quiesced = true,
        .size_bytes = 12345,
        .path = "/tmp/snapshots/0123/AAAA",
    }};
    const json = try formatInfoJson(alloc, entry, .{
        .paused = false,
        .qga_connected = true,
        .native_agent_ready = true,
        .guest_ips = "10.0.2.15",
        .display_width = 1280,
        .display_height = 800,
        .scanout_generation = 7,
    }, &snaps);
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(InfoJson, alloc, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("Ubuntu", parsed.value.name);
    try std.testing.expect(parsed.value.running);
    try std.testing.expect(parsed.value.live != null);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.snapshots.len);
    try std.testing.expectEqualStrings("clean", parsed.value.snapshots[0].name);
}

test "start: ensureVmNotRunning rejects running entries and live control sockets" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const sock_path = try std.fs.path.join(alloc, &.{ root_buf[0..root_len], "live.sock" });
    defer alloc.free(sock_path);

    const base_entry = Inventory.Entry{
        .id = "cli:livevm",
        .raw_id = "livevm",
        .name = "livevm",
        .source = .cli,
        .os_type = "linux",
        .backend = "hypervisor",
        .memory_bytes = 512 * 1024 * 1024,
        .memory_mb = 512,
        .cpus = 2,
        .disk_path = null,
        .disk_status = .none,
        .config_path = "/tmp/livevm.json",
        .control_socket_path = sock_path,
        .running = false,
        .snapshots_dir = "/tmp/snaps",
    };

    try ensureVmNotRunning(base_entry);

    var marked_running = base_entry;
    marked_running.running = true;
    try std.testing.expectError(error.VmRunning, ensureVmNotRunning(marked_running));

    const net_compat = @import("../compat/net.zig");
    const listener = try ctl.bindUnixListener(sock_path);
    defer {
        net_compat.socketClose(listener);
        ctl.unlinkUnixSocket(sock_path);
    }
    try std.testing.expectError(error.VmRunning, ensureVmNotRunning(base_entry));
}

test "start: runStartLoop reboots on PSCI reset without re-applying restore_path" {
    const Mock = struct {
        var calls: usize = 0;
        var seen_restore: [2]?[]const u8 = .{ null, null };

        fn runOnce(_: Allocator, cfg: *const Config, opts: runner.RunOptions) !void {
            _ = opts;
            if (calls < seen_restore.len) seen_restore[calls] = cfg.restore_path;
            calls += 1;
        }

        fn requestedReset() bool {
            return calls == 1;
        }
    };
    Mock.calls = 0;
    Mock.seen_restore = .{ null, null };

    const cfg = Config{ .restore_path = "/tmp/snap-clean" };
    try runStartLoop(std.testing.allocator, &cfg, .{}, Mock.runOnce, Mock.requestedReset);

    try std.testing.expectEqual(@as(usize, 2), Mock.calls);
    try std.testing.expectEqualStrings("/tmp/snap-clean", Mock.seen_restore[0].?);
    try std.testing.expectEqual(@as(?[]const u8, null), Mock.seen_restore[1]);
}

test "start: cp rejects slash before colon, accepts case-insensitive prefixes, rejects truncated" {
    const SliceIter = struct {
        items: []const []const u8,
        idx: usize = 0,
        fn next(self: *@This()) ?[]const u8 {
            if (self.idx >= self.items.len) return null;
            defer self.idx += 1;
            return self.items[self.idx];
        }
    };

    // Slash before colon is treated as a local path, not a remote VM spec.
    var it_local_colon = SliceIter{ .items = &.{ "dir/file:1.txt", "myvm:/tmp/out.txt" } };
    const ul = (try parseCpArgs(&it_local_colon)).?;
    try std.testing.expectEqual(CpDirection.upload, ul.direction);
    try std.testing.expectEqualStrings("dir/file:1.txt", ul.local_path);
    try std.testing.expectEqualStrings("myvm", ul.target);
    try std.testing.expectEqualStrings("/tmp/out.txt", ul.guest_path);

    // Case-insensitive APP: and CLI: prefixes.
    var it_app_ci = SliceIter{
        .items = &.{ "APP:01234567-89AB-4DEF-8123-456789ABCDEF:/etc/hosts", "./hosts" },
    };
    const dl_app = (try parseCpArgs(&it_app_ci)).?;
    try std.testing.expectEqual(CpDirection.download, dl_app.direction);
    try std.testing.expectEqualStrings(
        "APP:01234567-89AB-4DEF-8123-456789ABCDEF",
        dl_app.target,
    );
    try std.testing.expectEqualStrings("/etc/hosts", dl_app.guest_path);

    var it_cli_ci = SliceIter{ .items = &.{ "./in.txt", "CLI:devbox:/tmp/in.txt" } };
    const ul_cli = (try parseCpArgs(&it_cli_ci)).?;
    try std.testing.expectEqual(CpDirection.upload, ul_cli.direction);
    try std.testing.expectEqualStrings("CLI:devbox", ul_cli.target);

    // Truncated download returns error.PayloadTooLarge and does not create a local file.
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const out_path = try std.fs.path.join(alloc, &.{ root_buf[0..root_len], "trunc.bin" });
    defer alloc.free(out_path);

    const partial = try alloc.dupe(u8, "partial");
    defer alloc.free(partial);
    try std.testing.expectError(
        error.PayloadTooLarge,
        writeDownloadedFile(out_path, .{ .bytes = partial, .truncated = true }),
    );
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().openFile(io, out_path, .{}),
    );
}

test "start: input type preserves flag-like text and supports -- end-of-options" {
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

    const flag_texts = [_][]const u8{ "--json", "-h", "--help", "--button", "--count" };
    for (flag_texts) |txt| {
        var it = SliceIter{ .items = &.{ "myvm", "type", txt } };
        const opts = (try parseInputArgs(alloc, &it)).?;
        try std.testing.expect(!opts.json);
        try std.testing.expectEqualStrings(txt, opts.action.type_text);
    }

    var it_with_json = SliceIter{ .items = &.{ "myvm", "type", "--json", "--json" } };
    const opts_json = (try parseInputArgs(alloc, &it_with_json)).?;
    try std.testing.expect(opts_json.json);
    try std.testing.expectEqualStrings("--json", opts_json.action.type_text);

    var it_dashdash = SliceIter{ .items = &.{ "myvm", "type", "--", "--" } };
    const opts_dd = (try parseInputArgs(alloc, &it_dashdash)).?;
    try std.testing.expectEqualStrings("--", opts_dd.action.type_text);

    var it_scroll_neg = SliceIter{ .items = &.{ "myvm", "scroll", "-5", "-10", "--json" } };
    const opts_scroll = (try parseInputArgs(alloc, &it_scroll_neg)).?;
    try std.testing.expect(opts_scroll.json);
    try std.testing.expectEqual(@as(i32, -5), opts_scroll.action.scroll.dx);
    try std.testing.expectEqual(@as(i32, -10), opts_scroll.action.scroll.dy);
}

test "start: display, screenshot, and input parsers enforce ctl bounds" {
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

    // Display bounds: MIN_DISPLAY_WIDTH..MAX_DISPLAY_DIM, MIN_DISPLAY_HEIGHT..MAX_DISPLAY_DIM, scale 1..2
    const bad_displays = [_][]const u8{
        "64x64",
        "319x240",
        "320x239",
        "7681x1080",
        "1920x7681",
        "1280x800@0",
        "1280x800@3",
    };
    for (bad_displays) |spec| {
        var it = SliceIter{ .items = &.{ "myvm", spec } };
        try std.testing.expectError(error.InvalidArgument, parseDisplayArgs(&it));
    }
    var it_disp_min = SliceIter{ .items = &.{ "myvm", "320x240@1" } };
    const disp_min = (try parseDisplayArgs(&it_disp_min)).?;
    try std.testing.expectEqual(ctl.MIN_DISPLAY_WIDTH, disp_min.width);
    try std.testing.expectEqual(ctl.MIN_DISPLAY_HEIGHT, disp_min.height);

    // Screenshot --max-width in 16..ctl.MAX_DISPLAY_DIM
    var it_mw_small = SliceIter{ .items = &.{ "myvm", "--max-width", "15" } };
    try std.testing.expectError(error.InvalidArgument, parseScreenshotArgs(&it_mw_small));
    var it_mw_big = SliceIter{ .items = &.{ "myvm", "--max-width", "7681" } };
    try std.testing.expectError(error.InvalidArgument, parseScreenshotArgs(&it_mw_big));
    var it_mw_ok = SliceIter{ .items = &.{ "myvm", "--max-width", "16" } };
    const mw_ok = (try parseScreenshotArgs(&it_mw_ok)).?;
    try std.testing.expectEqual(@as(?u32, 16), mw_ok.max_width);

    // Click count > ctl.MAX_CLICK_COUNT and negative move/click coords rejected
    var it_bad_count = SliceIter{ .items = &.{ "myvm", "click", "10", "20", "--count", "4" } };
    try std.testing.expectError(error.InvalidArgument, parseInputArgs(alloc, &it_bad_count));
    var it_neg_move = SliceIter{ .items = &.{ "myvm", "move", "--", "-1", "20" } };
    try std.testing.expectError(error.InvalidArgument, parseInputArgs(alloc, &it_neg_move));
    var it_neg_click = SliceIter{ .items = &.{ "myvm", "click", "--", "10", "-5" } };
    try std.testing.expectError(error.InvalidArgument, parseInputArgs(alloc, &it_neg_click));
}

test "start: missing-arg --json errors and help writers target provided fd" {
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

    var it_info = SliceIter{ .items = &.{"--json"} };
    try std.testing.expectError(error.MissingName, parseInfoArgs(&it_info));
    var it_stop = SliceIter{ .items = &.{"--json"} };
    try std.testing.expectError(error.MissingName, parseStopArgs(&it_stop));
    var it_ss = SliceIter{ .items = &.{"--json"} };
    try std.testing.expectError(error.MissingName, parseScreenshotArgs(&it_ss));
    var it_in = SliceIter{ .items = &.{"--json"} };
    try std.testing.expectError(error.MissingName, parseInputArgs(alloc, &it_in));
    var it_disp = SliceIter{ .items = &.{"--json"} };
    try std.testing.expectError(error.MissingName, parseDisplayArgs(&it_disp));
    var it_cp = SliceIter{ .items = &.{"--json"} };
    try std.testing.expectError(error.MissingName, parseCpArgs(&it_cp));

    const printers = [_]*const fn (std.posix.fd_t) void{
        printStartHelpTo,
        printInfoHelpTo,
        printStopHelpTo,
        printScreenshotHelpTo,
        printInputHelpTo,
        printDisplayHelpTo,
        printCpHelpTo,
    };
    for (printers) |printer| {
        var fds: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
        defer _ = std.c.close(fds[0]);
        printer(fds[1]);
        _ = std.c.close(fds[1]);
        var buf: [1024]u8 = undefined;
        const n = std.c.read(fds[0], &buf, buf.len);
        try std.testing.expect(n > 0);
        try std.testing.expect(std.mem.indexOf(u8, buf[0..@intCast(n)], "Usage: bobrvm ") != null);
    }
}

test "start: acquireVmStartLock prevents concurrent double-start and releases on deinit" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const sock_path = try std.fs.path.join(alloc, &.{ root_buf[0..root_len], "run", "race.sock" });
    defer alloc.free(sock_path);

    const entry = Inventory.Entry{
        .id = "cli:racevm",
        .raw_id = "racevm",
        .name = "racevm",
        .source = .cli,
        .os_type = "linux",
        .backend = "hypervisor",
        .memory_bytes = 512 * 1024 * 1024,
        .memory_mb = 512,
        .cpus = 2,
        .disk_path = null,
        .disk_status = .none,
        .config_path = "/tmp/racevm.json",
        .control_socket_path = sock_path,
        .running = false,
        .snapshots_dir = "/tmp/snaps",
    };

    var lock1 = try acquireVmStartLock(alloc, entry);
    // Second concurrent acquire on the same VM must immediately fail with VmRunning.
    try std.testing.expectError(error.VmRunning, acquireVmStartLock(alloc, entry));

    // Releasing the first lock allows a subsequent start to acquire it.
    lock1.deinit();
    var lock2 = try acquireVmStartLock(alloc, entry);
    lock2.deinit();

    // Live control socket held by an external process is still rejected after acquiring flock.
    const net_compat = @import("../compat/net.zig");
    const listener = try ctl.bindUnixListener(sock_path);
    defer {
        net_compat.socketClose(listener);
        ctl.unlinkUnixSocket(sock_path);
    }
    try std.testing.expectError(error.VmRunning, acquireVmStartLock(alloc, entry));
}

test "start: input key accepts literal '-' without -- and display enforces scaled bounds" {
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

    var it_minus = SliceIter{ .items = &.{ "ctrlvm", "key", "-" } };
    const minus_opts = (try parseInputArgs(alloc, &it_minus)).?;
    try std.testing.expect(!minus_opts.json);
    try std.testing.expectEqualStrings("-", minus_opts.action.key);

    var it_minus_json = SliceIter{ .items = &.{ "ctrlvm", "key", "-", "--json" } };
    const minus_json = (try parseInputArgs(alloc, &it_minus_json)).?;
    try std.testing.expect(minus_json.json);
    try std.testing.expectEqualStrings("-", minus_json.action.key);

    var it_extra_minus = SliceIter{ .items = &.{ "ctrlvm", "key", "-", "-" } };
    try std.testing.expectError(error.InvalidArgument, parseInputArgs(alloc, &it_extra_minus));

    var it_bogus_key = SliceIter{ .items = &.{ "ctrlvm", "key", "--bogus" } };
    try std.testing.expectError(error.InvalidArgument, parseInputArgs(alloc, &it_bogus_key));

    // Display spec must enforce width * scale <= MAX_DISPLAY_DIM and height * scale <= MAX_DISPLAY_DIM.
    var it_scaled_w = SliceIter{ .items = &.{ "myvm", "4000x3000@2" } };
    try std.testing.expectError(error.InvalidArgument, parseDisplayArgs(&it_scaled_w));

    var it_scaled_h = SliceIter{ .items = &.{ "myvm", "3840x3841@2" } };
    try std.testing.expectError(error.InvalidArgument, parseDisplayArgs(&it_scaled_h));

    var it_scaled_ok = SliceIter{ .items = &.{ "myvm", "3840x2160@2" } };
    const scaled_ok = (try parseDisplayArgs(&it_scaled_ok)).?;
    try std.testing.expectEqual(@as(u32, 3840), scaled_ok.width);
    try std.testing.expectEqual(@as(u32, 2160), scaled_ok.height);
    try std.testing.expectEqual(@as(u8, 2), scaled_ok.scale);
}

test "start: parseStartArgs handles --uefi, --refresh-boot, and conflict rejection" {
    const SliceIter = struct {
        items: []const []const u8,
        idx: usize = 0,
        fn next(self: *@This()) ?[]const u8 {
            if (self.idx >= self.items.len) return null;
            defer self.idx += 1;
            return self.items[self.idx];
        }
    };

    var it_uefi = SliceIter{ .items = &.{ "fastvm", "--uefi" } };
    const uefi_opts = (try parseStartArgs(&it_uefi)).?;
    try std.testing.expectEqualStrings("fastvm", uefi_opts.target);
    try std.testing.expect(uefi_opts.uefi);
    try std.testing.expect(!uefi_opts.refresh_boot);

    var it_refresh = SliceIter{ .items = &.{ "fastvm", "--refresh-boot" } };
    const ref_opts = (try parseStartArgs(&it_refresh)).?;
    try std.testing.expect(!ref_opts.uefi);
    try std.testing.expect(ref_opts.refresh_boot);

    var it_conflict = SliceIter{ .items = &.{ "fastvm", "--uefi", "--refresh-boot" } };
    try std.testing.expectError(error.InvalidArgument, parseStartArgs(&it_conflict));

    // applyStartBootOptions with --uefi clears kernel_path/initrd_path when firmware is present.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var cfg = Config{
        .firmware_path = "/tmp/QEMU_EFI.fd",
        .vars_path = "/tmp/fastvm.vars.fd",
        .kernel_path = "/tmp/fastvm.boot/Image",
        .initrd_path = "/tmp/fastvm.boot/initrd",
    };
    try applyStartBootOptions(arena_state.allocator(), "fastvm", uefi_opts, &cfg);
    try std.testing.expectEqual(@as(?[]const u8, null), cfg.kernel_path);
    try std.testing.expectEqual(@as(?[]const u8, null), cfg.initrd_path);
    try std.testing.expectEqualStrings("/tmp/QEMU_EFI.fd", cfg.firmware_path.?);
}
