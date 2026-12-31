//! `bobrvm create` - Create a named VM configuration, optionally provisioned
//! from the built-in multi-distro ARM64 catalog (cloud image + cloud-init seed
//! ISO, or installer ISO).

const std = @import("std");
const Allocator = std.mem.Allocator;

const Config = @import("Config.zig");
const Inventory = @import("../inventory.zig");
const disk = @import("../disk.zig");
const file_compat = @import("../compat/file.zig");
const global = @import("../global.zig");
const runner = @import("runner.zig");
pub const boot_extract = @import("boot_extract.zig");
pub const cloud_init = @import("cloud_init.zig");
pub const distro = @import("distro.zig");
pub const qcow2 = @import("qcow2.zig");

const log = std.log.scoped(.cli);

pub const ParsedArgs = struct {
    name: ?[]const u8 = null,
    config: Config = .{},
    json: bool = false,
    list_distros: bool = false,
    distro_name: ?[]const u8 = null,
    distro_mode: ?distro.Mode = null,
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    ssh_key_path: ?[]const u8 = null,
    disk_size_gb: ?u32 = null,
    start_after_create: bool = false,
    uefi: bool = false,
    explicit_memory: bool = false,
    explicit_cpus: bool = false,
    explicit_network: bool = false,
    explicit_cmdline: bool = false,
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
    seed_iso_path: ?[]const u8 = null,
    kernel_path: ?[]const u8 = null,
    initrd_path: ?[]const u8 = null,
    boot_mode: ?[]const u8 = null,
    distro: ?[]const u8 = null,
    mode: ?[]const u8 = null,
    username: ?[]const u8 = null,
    config_path: []const u8,
    control_socket_path: []const u8,
};

pub const DistroListEntry = struct {
    id: []const u8,
    display_name: []const u8,
    summary: []const u8,
    default_mode: []const u8,
    supports_cloud: bool,
    supports_iso: bool,
    default_cpus: u8,
    default_memory_mb: u64,
    default_disk_gb: u32,
    mesa_opengl43_ready: bool,
};

pub fn parseArgs(alloc: Allocator, args: anytype) !?ParsedArgs {
    var parsed = ParsedArgs{};
    var cfg_args: std.ArrayList([]const u8) = .empty;
    defer cfg_args.deinit(alloc);

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return null;
        } else if (std.mem.eql(u8, arg, "--json")) {
            parsed.json = true;
        } else if (std.mem.eql(u8, arg, "--list-distros")) {
            parsed.list_distros = true;
        } else if (std.mem.eql(u8, arg, "--distro")) {
            parsed.distro_name = args.next() orelse {
                log.warn("--distro requires a distribution name", .{});
                return error.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--cloud")) {
            if (parsed.distro_mode == .iso) {
                log.warn("--cloud and --iso cannot be combined", .{});
                return error.InvalidArgument;
            }
            parsed.distro_mode = .cloud;
        } else if (std.mem.eql(u8, arg, "--iso")) {
            if (parsed.distro_mode == .cloud) {
                log.warn("--cloud and --iso cannot be combined", .{});
                return error.InvalidArgument;
            }
            parsed.distro_mode = .iso;
        } else if (std.mem.eql(u8, arg, "--user")) {
            parsed.username = args.next() orelse {
                log.warn("--user requires a username", .{});
                return error.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--password")) {
            parsed.password = args.next() orelse {
                log.warn("--password requires a value", .{});
                return error.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--ssh-key")) {
            parsed.ssh_key_path = args.next() orelse {
                log.warn("--ssh-key requires a path to a public key file", .{});
                return error.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--disk-size")) {
            const val = args.next() orelse {
                log.warn("--disk-size requires a size in GB (e.g. 32 or 32G)", .{});
                return error.InvalidArgument;
            };
            parsed.disk_size_gb = parseDiskSizeGb(val) orelse {
                log.warn("invalid --disk-size value: {s}", .{val});
                return error.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--start")) {
            parsed.start_after_create = true;
        } else if (std.mem.eql(u8, arg, "--uefi")) {
            parsed.uefi = true;
        } else if (std.mem.eql(u8, arg, "--disk") or std.mem.eql(u8, arg, "-d")) {
            const val = args.next() orelse {
                log.warn("{s} requires a value", .{arg});
                return error.InvalidArgument;
            };
            if (parseDiskSizeTokenWithUnit(val)) |gb| {
                parsed.disk_size_gb = gb;
            } else {
                try cfg_args.append(alloc, arg);
                try cfg_args.append(alloc, val);
            }
        } else if (Config.optionTakesValue(arg)) {
            if (std.mem.eql(u8, arg, "--memory") or std.mem.eql(u8, arg, "-m")) {
                parsed.explicit_memory = true;
            } else if (std.mem.eql(u8, arg, "--cpus") or std.mem.eql(u8, arg, "-c")) {
                parsed.explicit_cpus = true;
            } else if (std.mem.eql(u8, arg, "--network")) {
                parsed.explicit_network = true;
            } else if (std.mem.eql(u8, arg, "--cmdline")) {
                parsed.explicit_cmdline = true;
            }
            try cfg_args.append(alloc, arg);
            const val = args.next() orelse {
                log.err("{s} requires a value", .{arg});
                return error.InvalidArgument;
            };
            try cfg_args.append(alloc, val);
        } else if (parsed.name == null and !std.mem.startsWith(u8, arg, "-")) {
            parsed.name = arg;
        } else {
            if (std.mem.eql(u8, arg, "--net")) parsed.explicit_network = true;
            try cfg_args.append(alloc, arg);
        }
    }

    if (parsed.list_distros) return parsed;

    const vm_name = parsed.name orelse {
        log.warn("missing VM name", .{});
        return error.MissingName;
    };
    try Config.validateName(vm_name);

    if (parsed.distro_name) |dname| {
        const d = distro.find(dname) orelse {
            log.warn("unknown distro '{s}' (run 'bobrvm create --list-distros')", .{dname});
            return error.UnknownDistro;
        };
        const mode = parsed.distro_mode orelse d.defaultMode();
        if (d.imageForMode(mode) == null) {
            log.warn("distro '{s}' does not provide a --{s} image", .{ d.id, @tagName(mode) });
            return error.UnsupportedDistroMode;
        }
    }

    var config = Config.parseArgsSlice(cfg_args.items) catch |err| {
        if (err == error.HelpRequested) return null;
        return err;
    };
    config.name = vm_name;
    parsed.config = config;
    return parsed;
}

pub fn execute(
    alloc: Allocator,
    args: *std.process.Args.Iterator,
    environ: std.process.Environ,
) !void {
    const parsed = (parseArgs(alloc, args) catch |err| {
        if (err == error.MissingName) printHelpTo(std.posix.STDERR_FILENO);
        return err;
    }) orelse {
        printHelpTo(std.posix.STDOUT_FILENO);
        return;
    };

    if (parsed.list_distros) {
        try printDistroList(alloc, parsed.json);
        return;
    }

    const vm_name = parsed.name.?;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var config = parsed.config;
    var provisioned_mode: ?distro.Mode = null;
    var provisioned_distro_id: ?[]const u8 = null;
    var provisioned_user: ?[]const u8 = null;
    var generated_password: ?[]const u8 = null;
    var seed_iso_path: ?[]const u8 = null;
    var boot_mode: ?[]const u8 = null;

    if (parsed.distro_name) |dname| {
        const d = distro.find(dname) orelse return error.UnknownDistro;
        const mode = parsed.distro_mode orelse d.defaultMode();
        const result = try provisionDistro(arena, vm_name, d, mode, parsed, environ, &config);
        provisioned_mode = mode;
        provisioned_distro_id = d.id;
        provisioned_user = result.username;
        generated_password = result.generated_password;
        seed_iso_path = result.seed_iso_path;
        boot_mode = result.boot_mode;
    }

    try config.save(alloc);

    if (parsed.json) {
        const config_path = try Config.getConfigPath(alloc, vm_name);
        defer alloc.free(config_path);
        const run_dir = try Inventory.defaultRunDir(alloc);
        defer alloc.free(run_dir);
        const sock_path = try resolveControlSocketPath(
            alloc,
            run_dir,
            vm_name,
            config.control_socket_path,
        );
        defer alloc.free(sock_path);
        const id = try std.fmt.allocPrint(alloc, "cli:{s}", .{vm_name});
        defer alloc.free(id);

        const encoded = try formatJson(alloc, .{
            .id = id,
            .raw_id = vm_name,
            .name = vm_name,
            .source = "cli",
            .os_type = if (config.enable_nvme or config.enable_ramfb)
                "windows"
            else
                "linux",
            .backend = "hypervisor",
            .cpus = config.vcpu_count,
            .memory_mb = config.memory_mb,
            .disk_path = config.disk_path,
            .seed_iso_path = seed_iso_path,
            .kernel_path = config.kernel_path,
            .initrd_path = config.initrd_path,
            .boot_mode = boot_mode,
            .distro = provisioned_distro_id,
            .mode = if (provisioned_mode) |m| @tagName(m) else null,
            .username = provisioned_user,
            .config_path = config_path,
            .control_socket_path = sock_path,
        });
        defer alloc.free(encoded);
        write(encoded);
        write("\n");
    } else if (provisioned_distro_id) |did| {
        const mode_str = @tagName(provisioned_mode.?);
        const msg = try std.fmt.allocPrint(
            alloc,
            "Created VM '{s}' ({s}, {s} mode)\n  Disk: {s}\n",
            .{ vm_name, did, mode_str, config.disk_path orelse "none" },
        );
        defer alloc.free(msg);
        write(msg);
        if (boot_mode) |bm| {
            const label = if (std.mem.eql(u8, bm, "direct"))
                "direct-kernel (fast boot)"
            else
                "uefi";
            const line = try std.fmt.allocPrint(alloc, "  Boot: {s}\n", .{label});
            defer alloc.free(line);
            write(line);
        }
        if (seed_iso_path) |seed| {
            const line = try std.fmt.allocPrint(alloc, "  Seed ISO: {s}\n", .{seed});
            defer alloc.free(line);
            write(line);
        }
        if (provisioned_user) |user| {
            const line = try std.fmt.allocPrint(alloc, "  User: {s}\n", .{user});
            defer alloc.free(line);
            write(line);
        }
        if (generated_password) |pwd| {
            const line = try std.fmt.allocPrint(
                alloc,
                "  Generated password: {s}\n",
                .{pwd},
            );
            defer alloc.free(line);
            write(line);
        }
        if (!parsed.start_after_create) {
            const hint = try std.fmt.allocPrint(alloc, "Start with: bobrvm start {s}\n", .{vm_name});
            defer alloc.free(hint);
            write(hint);
        }
    } else {
        const msg = try formatCreatedMessage(alloc, vm_name);
        defer alloc.free(msg);
        write(msg);
    }

    if (parsed.start_after_create) {
        try runner.run(alloc, &config);
    }
}

const ProvisionResult = struct {
    username: ?[]const u8 = null,
    generated_password: ?[]const u8 = null,
    seed_iso_path: ?[]const u8 = null,
    boot_mode: ?[]const u8 = null,
};

fn provisionDistro(
    arena: Allocator,
    vm_name: []const u8,
    d: *const distro.Distro,
    mode: distro.Mode,
    parsed: ParsedArgs,
    environ: std.process.Environ,
    config: *Config,
) !ProvisionResult {
    const spec = d.imageForMode(mode) orelse return error.UnsupportedDistroMode;

    if (!parsed.explicit_memory) config.memory_mb = d.default_memory_mb;
    if (!parsed.explicit_cpus) config.vcpu_count = d.default_cpus;
    if (!parsed.explicit_network) {
        config.enable_net = true;
        config.network_shared = false;
    }

    const disks_dir = try distro.cliImagesDir(arena);
    try std.Io.Dir.cwd().createDirPath(global.io(), disks_dir);

    const disk_size_gb: u64 = parsed.disk_size_gb orelse d.default_disk_gb;
    const disk_size_bytes: u64 = disk_size_gb * 1024 * 1024 * 1024;
    const disk_path = if (config.disk_path) |existing|
        existing
    else
        try std.fmt.allocPrint(arena, "{s}/{s}.raw", .{ disks_dir, vm_name });

    const cached_image = try distro.ensureCachedImage(arena, spec, environ);

    var result = ProvisionResult{};
    switch (mode) {
        .cloud => {
            if (qcow2.isQcow2File(cached_image)) {
                log.info("converting cloud image to sparse raw disk ({d} GB)...", .{disk_size_gb});
                _ = try qcow2.convertToRaw(arena, cached_image, disk_path, .{
                    .min_size_bytes = disk_size_bytes,
                    .overwrite = false,
                });
            } else {
                try copyAndGrowRawImage(cached_image, disk_path, disk_size_bytes);
            }

            const username = try resolveGuestUsername(arena, parsed.username);
            const ssh_keys = try loadSshKeys(arena, parsed.ssh_key_path);
            const password: ?[]const u8 = if (parsed.password) |p|
                p
            else if (ssh_keys.len == 0)
                try generateReadablePassword(arena)
            else
                null;
            if (parsed.password == null and password != null) {
                result.generated_password = password;
            }

            const hostname = try sanitizeHostname(arena, vm_name);
            const instance_id = try std.fmt.allocPrint(arena, "bobrvm-{s}", .{hostname});
            const seed_path = try std.fmt.allocPrint(arena, "{s}/{s}-cidata.iso", .{
                disks_dir,
                vm_name,
            });
            try cloud_init.writeSeedIso(arena, seed_path, .{
                .instance_id = instance_id,
                .hostname = hostname,
                .username = username,
                .shell = d.default_shell,
                .password = password,
                .ssh_authorized_keys = ssh_keys,
                .enable_shared_folder = config.shared_dir != null,
                .install_guest_tools = true,
                .enable_venus_shim = d.mesa_opengl43_ready,
                .use_eth0_network_config = d.use_eth0_network_config,
            });

            config.disk_path = disk_path;
            config.disk_read_only = false;
            config.disk2_path = seed_path;
            config.disk2_read_only = true;
            config.ssh_user = username;
            result.username = username;
            result.seed_iso_path = seed_path;

            result.boot_mode = try configureCloudBootMode(
                arena,
                vm_name,
                d.id,
                cached_image,
                disk_path,
                parsed,
                config,
            );
        },
        .iso => {
            try disk.createSparse(disk_path, disk_size_bytes);
            config.disk_path = disk_path;
            config.disk_read_only = false;
            config.disk2_path = cached_image;
            config.disk2_read_only = true;
            if (!d.terminal_only_default) config.enable_gpu = true;
            try assignDefaultUefiFirmware(arena, vm_name, config);
            result.boot_mode = "uefi";
        },
    }

    try config.validate();
    return result;
}

fn canUseDirectKernelBoot(parsed: ParsedArgs, config: *const Config) bool {
    return !parsed.uefi and
        config.firmware_path == null and
        config.kernel_path == null and
        !config.enable_usb and
        !config.enable_ramfb and
        !config.enable_nvme;
}

fn configureCloudBootMode(
    arena: Allocator,
    vm_name: []const u8,
    distro_id: []const u8,
    cached_image_path: []const u8,
    vm_disk_path: []const u8,
    parsed: ParsedArgs,
    config: *Config,
) ![]const u8 {
    if (canUseDirectKernelBoot(parsed, config)) {
        if (distro.prepareDirectBootForVm(arena, vm_name, cached_image_path, vm_disk_path)) |boot| {
            applyExtractedBootToConfig(boot, parsed.explicit_cmdline, config);
            log.info(
                "configured direct-kernel fast boot for '{s}' ({s}, {d} KiB Image)",
                .{ vm_name, @tagName(boot.kernel_format), boot.kernel_size_bytes / 1024 },
            );
            return "direct";
        } else |err| switch (err) {
            error.UnsupportedLayout,
            error.InvalidKernelImage,
            error.DecompressionFailed,
            => {
                log.info(
                    "direct-kernel extraction not supported for '{s}' ({s}); falling back to UEFI",
                    .{ distro_id, @errorName(err) },
                );
            },
            else => return err,
        }
    }

    if (config.kernel_path != null) return "direct";
    try assignDefaultUefiFirmware(arena, vm_name, config);
    return "uefi";
}

/// Apply an extracted direct-kernel boot bundle to `config`, preserving an
/// explicit user `--cmdline` override when set.
pub fn applyExtractedBootToConfig(
    boot: boot_extract.ExtractedBoot,
    explicit_cmdline: bool,
    config: *Config,
) void {
    config.firmware_path = null;
    config.vars_path = null;
    config.kernel_path = boot.kernel_path;
    config.initrd_path = boot.initrd_path;
    if (!explicit_cmdline) {
        config.cmdline = boot.cmdline;
    }
}

fn assignDefaultUefiFirmware(arena: Allocator, vm_name: []const u8, config: *Config) !void {
    if (config.firmware_path == null and config.kernel_path == null) {
        if (try distro.discoverUefiFirmware(arena)) |fw| {
            config.firmware_path = fw;
        }
    }
    if (config.vars_path == null and config.firmware_path != null) {
        config.vars_path = try Config.getVarsPath(arena, vm_name);
    }
}

fn copyAndGrowRawImage(src_path: []const u8, dst_path: []const u8, min_size_bytes: u64) !void {
    const io = global.io();
    const src = try std.Io.Dir.openFileAbsolute(io, src_path, .{ .mode = .read_only });
    defer src.close(io);
    const dst = try std.Io.Dir.createFileAbsolute(io, dst_path, .{ .exclusive = true });
    errdefer std.Io.Dir.deleteFileAbsolute(io, dst_path) catch {};
    defer dst.close(io);

    const src_len = try src.length(io);
    const final_len = @max(src_len, min_size_bytes);
    try dst.setLength(io, final_len);

    var buf: [65536]u8 = undefined;
    var offset: u64 = 0;
    while (offset < src_len) {
        const chunk: usize = @intCast(@min(@as(u64, buf.len), src_len - offset));
        const n = try src.readPositionalAll(io, buf[0..chunk], offset);
        if (n == 0) break;
        try dst.writePositionalAll(io, buf[0..n], offset);
        offset += n;
    }
    try dst.sync(io);
}

fn loadSshKeys(arena: Allocator, explicit_path: ?[]const u8) ![]const []const u8 {
    if (explicit_path) |path| {
        const io = global.io();
        const file = if (std.fs.path.isAbsolute(path))
            try std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_only })
        else
            try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
        defer file.close(io);
        const raw = try file_compat.readToEndAlloc(file, arena, 16 * 1024);
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return &.{};
        const slice = try arena.alloc([]const u8, 1);
        slice[0] = trimmed;
        return slice;
    }
    return try distro.discoverHostSshPublicKeys(arena);
}

fn resolveGuestUsername(arena: Allocator, explicit: ?[]const u8) ![]const u8 {
    const raw = explicit orelse blk: {
        if (std.c.getenv("USER")) |ptr| {
            const s = std.mem.span(ptr);
            if (s.len > 0) break :blk s;
        }
        break :blk "bobrvm";
    };
    var buf = try arena.alloc(u8, @min(raw.len, 32));
    var len: usize = 0;
    for (raw) |ch| {
        if (len >= buf.len) break;
        if ((ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or ch == '_' or ch == '-') {
            buf[len] = ch;
            len += 1;
        } else if (ch >= 'A' and ch <= 'Z') {
            buf[len] = ch + 32;
            len += 1;
        }
    }
    if (len == 0 or buf[0] == '-') return "bobrvm";
    return buf[0..len];
}

fn sanitizeHostname(arena: Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name) |ch| {
        if (out.items.len >= 48) break;
        if ((ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9')) {
            try out.append(arena, ch);
        } else if (ch >= 'A' and ch <= 'Z') {
            try out.append(arena, ch + 32);
        } else if (out.items.len > 0 and out.items[out.items.len - 1] != '-') {
            try out.append(arena, '-');
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') {
        _ = out.pop();
    }
    if (out.items.len == 0) return "bobrvm-vm";
    return out.toOwnedSlice(arena);
}

fn generateReadablePassword(arena: Allocator) ![]const u8 {
    const alphabet = "abcdefghjkmnpqrstuvwxyz23456789";
    var rnd: [16]u8 = undefined;
    global.io().random(&rnd);
    const out = try arena.alloc(u8, 19);
    var pos: usize = 0;
    for (0..16) |i| {
        if (i > 0 and i % 4 == 0) {
            out[pos] = '-';
            pos += 1;
        }
        out[pos] = alphabet[rnd[i] % alphabet.len];
        pos += 1;
    }
    return out;
}

/// Parse plain integer GB (`32`) or suffixed (`32G`, `32GB`, `32g`).
pub fn parseDiskSizeGb(text: []const u8) ?u32 {
    if (text.len == 0) return null;
    if (parseDiskSizeTokenWithUnit(text)) |gb| return gb;
    const gb = std.fmt.parseInt(u32, text, 10) catch return null;
    return if (gb >= 1 and gb <= 4096) gb else null;
}

/// Parse size token only when it explicitly carries a `G`/`GB` suffix so
/// `--disk vm.raw` is never confused with a disk size.
fn parseDiskSizeTokenWithUnit(text: []const u8) ?u32 {
    if (text.len < 2) return null;
    var num_slice = text;
    if (std.ascii.endsWithIgnoreCase(text, "gb")) {
        num_slice = text[0 .. text.len - 2];
    } else if (std.ascii.endsWithIgnoreCase(text, "g")) {
        num_slice = text[0 .. text.len - 1];
    } else {
        return null;
    }
    const gb = std.fmt.parseInt(u32, num_slice, 10) catch return null;
    return if (gb >= 1 and gb <= 4096) gb else null;
}

fn printDistroList(alloc: Allocator, json: bool) !void {
    if (json) {
        var entries: [distro.catalog.len]DistroListEntry = undefined;
        for (distro.catalog, 0..) |d, i| {
            entries[i] = .{
                .id = d.id,
                .display_name = d.display_name,
                .summary = d.summary,
                .default_mode = @tagName(d.defaultMode()),
                .supports_cloud = d.cloud != null,
                .supports_iso = d.iso != null,
                .default_cpus = d.default_cpus,
                .default_memory_mb = d.default_memory_mb,
                .default_disk_gb = d.default_disk_gb,
                .mesa_opengl43_ready = d.mesa_opengl43_ready,
            };
        }
        const encoded = try std.json.Stringify.valueAlloc(alloc, entries, .{});
        defer alloc.free(encoded);
        write(encoded);
        write("\n");
        return;
    }

    write("Available ARM64 Linux distributions:\n");
    for (distro.catalog) |d| {
        const modes: []const u8 = if (d.cloud != null and d.iso != null)
            "cloud, iso"
        else if (d.cloud != null)
            "cloud"
        else
            "iso";
        const gl_note: []const u8 = if (d.mesa_opengl43_ready) " [Mesa >= 25.2]" else "";
        const line = try std.fmt.allocPrint(
            alloc,
            "  {s:<14} {s:<22} ({s}){s}\n",
            .{ d.id, d.display_name, modes, gl_note },
        );
        defer alloc.free(line);
        write(line);
    }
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
        \\       bobrvm create --list-distros [--json]
        \\
        \\Create a named VM configuration or provision one from an official ARM64 distro.
        \\
        \\Arguments:
        \\  <name>               Name for the VM configuration
        \\
        \\Distro Provisioning Options:
        \\  --list-distros       List supported official ARM64 Linux distributions
        \\  --distro <name>      Provision from catalog (ubuntu, ubuntu-25.10, fedora,
        \\                       debian, debian-12, arch, nixos, alpine, opensuse)
        \\  --cloud              Use express cloud image + NoCloud cloud-init seed ISO
        \\  --iso                Use official installer ISO with a fresh sparse disk
        \\  --user <name>        Guest account username for cloud-init (default: $USER)
        \\  --password <pass>    Guest account password for cloud-init
        \\  --ssh-key <path>     SSH public key file to inject (default: ~/.ssh/id_*.pub)
        \\  --disk-size <GB>     Disk capacity in GB (also accepts --disk 32G)
        \\  --uefi               Force UEFI firmware boot instead of direct-kernel fast boot
        \\  --start              Boot the VM immediately after creation
        \\
        \\Output Options:
        \\  --json               Emit machine-readable JSON to stdout
        \\
    ;
    writeTo(fd, help);
    Config.printOptionsTo(fd);

    const examples =
        \\Examples:
        \\  bobrvm create --list-distros
        \\  bobrvm create my-ubuntu --distro ubuntu --cpus 4 --memory 4096 --disk 32G
        \\  bobrvm create dev-fedora --distro fedora --cloud --user dev --start
        \\  bobrvm create myvm --memory 2048 --disk vm.raw
        \\  bobrvm create devbox --kernel vmlinuz --disk root.raw --json
        \\
    ;
    writeTo(fd, examples);
}

// ============================================================================
// Unit Tests
// ============================================================================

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
    try std.testing.expectEqualStrings("devbox", p1.name.?);
    try std.testing.expectEqual(@as(u64, 2048), p1.config.memory_mb);
    try std.testing.expectEqual(@as(u8, 4), p1.config.vcpu_count);

    var it2 = SliceIter{ .items = &.{ "box2", "--memory", "1024", "--json" } };
    const p2 = (try parseArgs(alloc, &it2)).?;
    try std.testing.expect(p2.json);
    try std.testing.expectEqualStrings("box2", p2.name.?);

    var it3 = SliceIter{ .items = &.{"--json"} };
    try std.testing.expectError(error.MissingName, parseArgs(alloc, &it3));
}

test "create: parseArgs supports --list-distros and --distro provisioning flags" {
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

    var it_list = SliceIter{ .items = &.{ "--list-distros", "--json" } };
    const p_list = (try parseArgs(alloc, &it_list)).?;
    try std.testing.expect(p_list.list_distros);
    try std.testing.expect(p_list.json);

    var it_distro = SliceIter{
        .items = &.{
            "my-ubuntu",
            "--distro",
            "ubuntu-25.10",
            "--cloud",
            "--user",
            "alice",
            "--ssh-key",
            "/tmp/id_ed25519.pub",
            "--disk",
            "40G",
            "--memory",
            "4096",
            "--cpus",
            "4",
            "--start",
        },
    };
    const p_distro = (try parseArgs(alloc, &it_distro)).?;
    try std.testing.expectEqualStrings("my-ubuntu", p_distro.name.?);
    try std.testing.expectEqualStrings("ubuntu-25.10", p_distro.distro_name.?);
    try std.testing.expectEqual(distro.Mode.cloud, p_distro.distro_mode.?);
    try std.testing.expectEqualStrings("alice", p_distro.username.?);
    try std.testing.expectEqualStrings("/tmp/id_ed25519.pub", p_distro.ssh_key_path.?);
    try std.testing.expectEqual(@as(u32, 40), p_distro.disk_size_gb.?);
    try std.testing.expect(p_distro.start_after_create);
    try std.testing.expect(p_distro.explicit_memory);
    try std.testing.expect(p_distro.explicit_cpus);

    var it_bad_distro = SliceIter{ .items = &.{ "box", "--distro", "unknown-os" } };
    try std.testing.expectError(error.UnknownDistro, parseArgs(alloc, &it_bad_distro));

    var it_bad_mode = SliceIter{ .items = &.{ "nixbox", "--distro", "nixos", "--cloud" } };
    try std.testing.expectError(error.UnsupportedDistroMode, parseArgs(alloc, &it_bad_mode));

    var it_conflict = SliceIter{ .items = &.{ "box", "--distro", "ubuntu", "--cloud", "--iso" } };
    try std.testing.expectError(error.InvalidArgument, parseArgs(alloc, &it_conflict));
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
    try std.testing.expectEqualStrings("myvm", p1.name.?);
    try std.testing.expectEqual(@as(u64, 2048), p1.config.memory_mb);

    var it2 = SliceIter{ .items = &.{ "--disk", "root.raw", "myvm", "--json" } };
    const p2 = (try parseArgs(alloc, &it2)).?;
    try std.testing.expect(p2.json);
    try std.testing.expectEqualStrings("myvm", p2.name.?);
    try std.testing.expectEqualStrings("root.raw", p2.config.disk_path.?);

    var it3 = SliceIter{ .items = &.{ "myvm", "--cmdline", "--json" } };
    const p3 = (try parseArgs(alloc, &it3)).?;
    try std.testing.expect(!p3.json);
    try std.testing.expectEqualStrings("myvm", p3.name.?);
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

test "create: printHelpTo writes usage, distro options, and Config options to target fd" {
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    printHelpTo(fds[1]);
    _ = std.c.close(fds[1]);

    var buf: [8192]u8 = undefined;
    const n = std.c.read(fds[0], &buf, buf.len);
    try std.testing.expect(n > 0);
    const out = buf[0..@intCast(n)];
    try std.testing.expect(std.mem.indexOf(u8, out, "Usage: bobrvm create") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "--list-distros") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "--distro") != null);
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
        .seed_iso_path = "/tmp/devbox-cidata.iso",
        .distro = "ubuntu",
        .mode = "cloud",
        .username = "dev",
        .config_path = "/tmp/devbox.json",
        .control_socket_path = "/tmp/cli-devbox.sock",
    });
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(JsonOutput, alloc, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("cli:devbox", parsed.value.id);
    try std.testing.expectEqualStrings("ubuntu", parsed.value.distro.?);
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
    try std.testing.expectEqualStrings(max_name, p_max.name.?);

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

test "create: --uefi flag, explicit cmdline tracking, and direct-boot config projection" {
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

    var it_uefi = SliceIter{ .items = &.{
        "deb-uefi",
        "--distro",
        "debian",
        "--cloud",
        "--uefi",
        "--cmdline",
        "console=ttyAMA0 debug",
    } };
    const p_uefi = (try parseArgs(alloc, &it_uefi)).?;
    try std.testing.expect(p_uefi.uefi);
    try std.testing.expect(p_uefi.explicit_cmdline);
    try std.testing.expect(!canUseDirectKernelBoot(p_uefi, &p_uefi.config));

    var it_fast = SliceIter{ .items = &.{ "deb-fast", "--distro", "debian", "--cloud" } };
    const p_fast = (try parseArgs(alloc, &it_fast)).?;
    try std.testing.expect(!p_fast.uefi);
    try std.testing.expect(!p_fast.explicit_cmdline);
    try std.testing.expect(canUseDirectKernelBoot(p_fast, &p_fast.config));

    // Direct-boot projection populates kernel/initrd/cmdline and clears UEFI firmware.
    var cfg = Config{
        .firmware_path = "/opt/QEMU_EFI.fd",
        .vars_path = "/tmp/vars.fd",
        .cmdline = "custom=1",
    };
    const boot = boot_extract.ExtractedBoot{
        .kernel_path = @constCast("/tmp/vm.boot/Image"),
        .initrd_path = @constCast("/tmp/vm.boot/initrd"),
        .cmdline = @constCast("root=UUID=1234 rw console=ttyAMA0 quiet ds=nocloud"),
        .kernel_format = .gzip,
        .kernel_size_bytes = 1024,
        .initrd_size_bytes = 512,
        .boot_partition_index = 1,
        .root_spec_kind = .ext4_uuid,
    };
    applyExtractedBootToConfig(boot, true, &cfg);
    try std.testing.expectEqual(@as(?[]const u8, null), cfg.firmware_path);
    try std.testing.expectEqual(@as(?[]const u8, null), cfg.vars_path);
    try std.testing.expectEqualStrings("/tmp/vm.boot/Image", cfg.kernel_path.?);
    try std.testing.expectEqualStrings("/tmp/vm.boot/initrd", cfg.initrd_path.?);
    try std.testing.expectEqualStrings("custom=1", cfg.cmdline);

    applyExtractedBootToConfig(boot, false, &cfg);
    try std.testing.expectEqualStrings(boot.cmdline, cfg.cmdline);
}

test {
    _ = boot_extract;
    _ = qcow2;
    _ = cloud_init;
    _ = distro;
}
