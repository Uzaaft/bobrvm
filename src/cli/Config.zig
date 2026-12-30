//! VM configuration with JSON serialization.
//!
//! Stored at ~/.config/bobrvm/vms/<name>.json

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const global = @import("../global.zig");
const file_compat = @import("../compat/file.zig");
const config_policy = @import("../config.zig");

const Config = @This();

const log = std.log.scoped(.cli);

name: []const u8 = "",
memory_mb: u64 = config_policy.memory_bytes_default / (1024 * 1024),
vcpu_count: u8 = config_policy.vcpu_count_default,
firmware_path: ?[]const u8 = null,
vars_path: ?[]const u8 = null,
disk_path: ?[]const u8 = null,
disk_read_only: bool = false,
disk2_path: ?[]const u8 = null,
disk2_read_only: bool = true,
kernel_path: ?[]const u8 = null,
initrd_path: ?[]const u8 = null,
cmdline: []const u8 = "console=hvc0 earlycon=pl011,0x09000000",
enable_gpu: bool = false,
enable_virgl: bool = false,
enable_ramfb: bool = false,
enable_nvme: bool = false,
enable_usb: bool = false,
disk2_optical: bool = false,
kitty_display: bool = false,
enable_net: bool = false,
network_shared: bool = false,
network_mac: [6]u8 = .{ 2, 0, 0, 0, 0, 1 },
/// Internal MCP policy: preserve device topology but deny host network and 9p access.
isolate_host: bool = false,
/// Expose the guest Docker API through a private host Unix socket.
docker_enabled: bool = false,
/// Use Virtualization.framework virtio-vsock instead of MiniNat TCP.
docker_vsock: bool = false,
/// Derived project socket path. This is never accepted from bobrvm.toml.
docker_socket_path: ?[]const u8 = null,
/// Control socket path for live VM management (screenshots, input, QGA, snapshots).
control_socket_path: ?[]const u8 = null,
/// Suspend an empty shared Docker host. Set only by `docker-host`.
docker_idle_sleep: bool = false,
enable_snd: bool = false,
display_width: u32 = config_policy.display_width_default,
display_height: u32 = config_policy.display_height_default,
gpu_memory_mb: u64 = config_policy.gpu_memory_bytes_default / (1024 * 1024),
/// Host→guest TCP port forwards (--forward host:guest, repeatable).
forwards: [MAX_FORWARDS]PortForward = @splat(.{}),
forward_count: u8 = 0,
/// Host directory shared with the guest via 9p (--share).
shared_dir: ?[]const u8 = null,
/// SSH login user for `bobrvm ssh` (ssh-user in bobrvm.toml).
ssh_user: []const u8 = "root",
/// Enforce the 9p share read-only on the HOST side, so the guest
/// cannot write through it regardless of its mount options.
share_read_only: bool = false,
/// Suspend image to restore instead of booting (--restore).
restore_path: ?[]const u8 = null,
/// Where the console's suspend-and-quit command (Ctrl-B z) writes the
/// machine state (--suspend-to). `bobrvm up` points this at the
/// project's warm image so the next `up` resumes instead of booting.
suspend_path: ?[]const u8 = null,
/// Shell commands run once, over the guest console, on the first cold
/// boot (not on a warm restore). Set from `provision` in bobrvm.toml;
/// `bobrvm up` saves the provisioned state as the warm image.
provision_steps: []const []const u8 = &.{},

pub const MAX_FORWARDS = 8;
pub const MAX_NAME_BYTES: usize = 128;
pub const MAX_CONTROL_SOCKET_PATH_BYTES: usize = @min(
    104,
    @sizeOf(@FieldType(std.posix.sockaddr.un, "path")),
);

pub const PortForward = struct {
    host_port: u16 = 0,
    guest_port: u16 = 0,
};

pub const ParseError = error{
    InvalidArgument,
    InvalidName,
    HelpRequested,
    MissingName,
};

pub fn parseArgs(args: *std.process.Args.Iterator) (Allocator.Error || ParseError)!Config {
    return parseArgsGeneric(args);
}

/// Return whether `arg` is a Config CLI option that consumes the following token as its value.
pub fn optionTakesValue(arg: []const u8) bool {
    const value_flags = std.StaticStringMap(void).initComptime(.{
        .{ "--memory", {} },
        .{ "-m", {} },
        .{ "--cpus", {} },
        .{ "-c", {} },
        .{ "--firmware", {} },
        .{ "--vars", {} },
        .{ "--disk", {} },
        .{ "-d", {} },
        .{ "--disk2", {} },
        .{ "--kernel", {} },
        .{ "-k", {} },
        .{ "--initrd", {} },
        .{ "-i", {} },
        .{ "--cmdline", {} },
        .{ "--network", {} },
        .{ "--share", {} },
        .{ "--restore", {} },
        .{ "--suspend-to", {} },
        .{ "--forward", {} },
        .{ "--display", {} },
        .{ "--gpu-memory", {} },
        .{ "--control-socket", {} },
    });
    return value_flags.has(arg);
}

pub fn parseArgsSlice(argv: []const []const u8) (Allocator.Error || ParseError)!Config {
    const SliceIter = struct {
        items: []const []const u8,
        index: usize = 0,
        fn next(self: *@This()) ?[]const u8 {
            if (self.index >= self.items.len) return null;
            const item = self.items[self.index];
            self.index += 1;
            return item;
        }
    };
    var iter = SliceIter{ .items = argv };
    return parseArgsGeneric(&iter);
}

fn parseArgsGeneric(args: anytype) (Allocator.Error || ParseError)!Config {
    var config = Config{};

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return ParseError.HelpRequested;
        } else if (std.mem.eql(u8, arg, "--memory") or std.mem.eql(u8, arg, "-m")) {
            const val = args.next() orelse {
                log.err("--memory requires a value", .{});
                return ParseError.InvalidArgument;
            };
            config.memory_mb = std.fmt.parseInt(u64, val, 10) catch {
                log.err("invalid memory value: {s}", .{val});
                return ParseError.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--cpus") or std.mem.eql(u8, arg, "-c")) {
            const val = args.next() orelse {
                log.err("--cpus requires a value", .{});
                return ParseError.InvalidArgument;
            };
            config.vcpu_count = std.fmt.parseInt(u8, val, 10) catch {
                log.err("invalid cpus value: {s}", .{val});
                return ParseError.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--firmware")) {
            config.firmware_path = args.next() orelse {
                log.err("--firmware requires a value", .{});
                return ParseError.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--vars")) {
            config.vars_path = args.next() orelse {
                log.err("--vars requires a value", .{});
                return ParseError.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--disk") or std.mem.eql(u8, arg, "-d")) {
            config.disk_path = args.next() orelse {
                log.err("--disk requires a value", .{});
                return ParseError.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--disk-readonly")) {
            config.disk_read_only = true;
        } else if (std.mem.eql(u8, arg, "--disk2")) {
            config.disk2_path = args.next() orelse {
                log.err("--disk2 requires a value", .{});
                return ParseError.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--disk2-readonly")) {
            config.disk2_read_only = true;
        } else if (std.mem.eql(u8, arg, "--disk2-writable")) {
            config.disk2_read_only = false;
        } else if (std.mem.eql(u8, arg, "--kernel") or std.mem.eql(u8, arg, "-k")) {
            config.kernel_path = args.next() orelse {
                log.err("--kernel requires a value", .{});
                return ParseError.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--initrd") or std.mem.eql(u8, arg, "-i")) {
            config.initrd_path = args.next() orelse {
                log.err("--initrd requires a value", .{});
                return ParseError.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--cmdline")) {
            config.cmdline = args.next() orelse {
                log.err("--cmdline requires a value", .{});
                return ParseError.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--gpu")) {
            config.enable_gpu = true;
        } else if (std.mem.eql(u8, arg, "--virgl")) {
            config.enable_gpu = true;
            config.enable_virgl = true;
        } else if (std.mem.eql(u8, arg, "--ramfb")) {
            config.enable_gpu = true;
            config.enable_ramfb = true;
        } else if (std.mem.eql(u8, arg, "--usb")) {
            config.enable_usb = true;
        } else if (std.mem.eql(u8, arg, "--optical")) {
            config.enable_usb = true;
            config.disk2_optical = true;
        } else if (std.mem.eql(u8, arg, "--nvme")) {
            config.enable_nvme = true;
        } else if (std.mem.eql(u8, arg, "--kitty-display")) {
            config.enable_gpu = true;
            config.kitty_display = true;
        } else if (std.mem.eql(u8, arg, "--sound")) {
            config.enable_snd = true;
        } else if (std.mem.eql(u8, arg, "--network")) {
            const mode = args.next() orelse return ParseError.InvalidArgument;
            if (std.mem.eql(u8, mode, "shared")) {
                config.network_shared = true;
            } else if (std.mem.eql(u8, mode, "user")) {
                config.network_shared = false;
            } else return ParseError.InvalidArgument;
            config.enable_net = true;
        } else if (std.mem.eql(u8, arg, "--net")) {
            config.enable_net = true;
        } else if (std.mem.eql(u8, arg, "--share")) {
            config.shared_dir = args.next() orelse {
                log.err("--share requires a directory path", .{});
                return ParseError.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--restore")) {
            config.restore_path = args.next() orelse {
                log.err("--restore requires a suspend image path", .{});
                return ParseError.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--suspend-to")) {
            config.suspend_path = args.next() orelse {
                log.err("--suspend-to requires a path", .{});
                return ParseError.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--forward")) {
            const val = args.next() orelse {
                log.err("--forward requires a value (host_port:guest_port)", .{});
                return ParseError.InvalidArgument;
            };
            if (config.forward_count >= MAX_FORWARDS) {
                log.err("too many --forward rules (max {})", .{MAX_FORWARDS});
                return ParseError.InvalidArgument;
            }
            const sep = std.mem.indexOfScalar(u8, val, ':') orelse {
                log.err("--forward format is host_port:guest_port", .{});
                return ParseError.InvalidArgument;
            };
            const hp = std.fmt.parseInt(u16, val[0..sep], 10) catch 0;
            const gp = std.fmt.parseInt(u16, val[sep + 1 ..], 10) catch 0;
            if (hp == 0 or gp == 0) {
                log.err("invalid --forward ports: {s}", .{val});
                return ParseError.InvalidArgument;
            }
            config.forwards[config.forward_count] = .{ .host_port = hp, .guest_port = gp };
            config.forward_count += 1;
            // Forwarding implies networking.
            config.enable_net = true;
        } else if (std.mem.eql(u8, arg, "--display")) {
            const val = args.next() orelse {
                log.err("--display requires a value (e.g. 1280x800)", .{});
                return ParseError.InvalidArgument;
            };
            const sep = std.mem.indexOfScalar(u8, val, 'x') orelse {
                log.err("--display format is WIDTHxHEIGHT", .{});
                return ParseError.InvalidArgument;
            };
            config.display_width = std.fmt.parseInt(u32, val[0..sep], 10) catch {
                log.err("invalid display width", .{});
                return ParseError.InvalidArgument;
            };
            config.display_height = std.fmt.parseInt(u32, val[sep + 1 ..], 10) catch {
                log.err("invalid display height", .{});
                return ParseError.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--gpu-memory")) {
            const val = args.next() orelse {
                log.err("--gpu-memory requires a value in MB", .{});
                return ParseError.InvalidArgument;
            };
            config.gpu_memory_mb = std.fmt.parseInt(u64, val, 10) catch {
                log.err("invalid GPU memory value: {s}", .{val});
                return ParseError.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--control-socket")) {
            const val = args.next() orelse {
                log.err("--control-socket requires a path", .{});
                return ParseError.InvalidArgument;
            };
            if (val.len == 0 or
                val.len >= MAX_CONTROL_SOCKET_PATH_BYTES or
                std.mem.indexOfScalar(u8, val, 0) != null)
            {
                log.err("invalid --control-socket path length: {d}", .{val.len});
                return ParseError.InvalidArgument;
            }
            config.control_socket_path = val;
        } else {
            log.warn("unknown argument: {s}", .{arg});
            return ParseError.InvalidArgument;
        }
    }

    config.network_mac = @import("../net/shared.zig").macForIdentity(
        config.disk_path orelse config.vars_path orelse config.kernel_path orelse "bobrvm-cli",
    );
    try config.validate();
    return config;
}

pub fn validate(self: *const Config) ParseError!void {
    if (self.disk2_optical and !self.enable_usb) return ParseError.InvalidArgument;
    if (self.enable_usb and (self.firmware_path == null or self.kernel_path != null))
        return ParseError.InvalidArgument;
    if (self.network_shared and (self.forward_count != 0 or self.docker_enabled or
        self.network_mac[0] & 3 != 2 or @import("builtin").os.tag != .macos))
    {
        log.warn("shared networking requires macOS and cannot be combined with " ++
            "port forwards or Docker sockets", .{});
        return ParseError.InvalidArgument;
    }
    if (self.kitty_display and !self.enable_gpu) return ParseError.InvalidArgument;
    if (self.control_socket_path) |sock_path| {
        if (sock_path.len == 0 or
            sock_path.len >= MAX_CONTROL_SOCKET_PATH_BYTES or
            std.mem.indexOfScalar(u8, sock_path, 0) != null)
        {
            log.warn("invalid control_socket_path (len={d})", .{sock_path.len});
            return ParseError.InvalidArgument;
        }
    }
    const memory_bytes = std.math.mul(u64, self.memory_mb, 1024 * 1024) catch {
        return ParseError.InvalidArgument;
    };
    config_policy.validate(.{
        .memory_bytes = memory_bytes,
        .vcpu_count = self.vcpu_count,
        .display_width = self.display_width,
        .display_height = self.display_height,
        .gpu_memory_bytes = std.math.mul(u64, self.gpu_memory_mb, 1024 * 1024) catch {
            return ParseError.InvalidArgument;
        },
        .disk_path = self.disk_path,
        .disk_read_only = self.disk_read_only,
        .disk2_path = self.disk2_path,
        .disk2_read_only = self.disk2_read_only,
    }) catch {
        return ParseError.InvalidArgument;
    };
}

pub fn getConfigDir(alloc: Allocator) ![]const u8 {
    const home = std.mem.span(std.c.getenv("HOME") orelse return error.NoHomeDir);
    return std.fs.path.join(alloc, &.{ home, ".config", "bobrvm", "vms" });
}

pub fn ensureConfigDir(alloc: Allocator) ![]const u8 {
    const dir_path = try getConfigDir(alloc);
    errdefer alloc.free(dir_path);
    try std.Io.Dir.cwd().createDirPath(global.io(), dir_path);
    return dir_path;
}

pub fn getConfigPath(alloc: Allocator, name: []const u8) ![]const u8 {
    try validateName(name);

    const dir = try getConfigDir(alloc);
    defer alloc.free(dir);
    const filename = try std.fmt.allocPrint(alloc, "{s}.json", .{name});
    defer alloc.free(filename);
    return std.fs.path.join(alloc, &.{ dir, filename });
}

pub fn getVarsPath(alloc: Allocator, name: []const u8) ![]const u8 {
    try validateName(name);
    const dir = try getConfigDir(alloc);
    defer alloc.free(dir);
    const filename = try std.fmt.allocPrint(alloc, "{s}.vars.fd", .{name});
    defer alloc.free(filename);
    return std.fs.path.join(alloc, &.{ dir, filename });
}

/// Create a private writable UEFI variable store once and return its owned path.
pub fn ensureVars(alloc: Allocator, name: []const u8, template_path: []const u8) ![]const u8 {
    const dir = try ensureConfigDir(alloc);
    defer alloc.free(dir);
    const vars_path = try getVarsPath(alloc, name);
    errdefer alloc.free(vars_path);
    const existing = std.Io.Dir.openFileAbsolute(global.io(), vars_path, .{}) catch |err| {
        if (err != error.FileNotFound) return err;
        const template = try std.Io.Dir.cwd().openFile(global.io(), template_path, .{
            .mode = .read_only,
        });
        defer template.close(global.io());
        const bytes = try file_compat.readToEndAlloc(template, alloc, 16 * 1024 * 1024);
        defer alloc.free(bytes);
        if (bytes.len == 0 or bytes.len % std.heap.page_size_min != 0) {
            return error.InvalidFirmwareVariables;
        }
        const output = try std.Io.Dir.createFileAbsolute(global.io(), vars_path, .{});
        defer output.close(global.io());
        try output.writePositionalAll(global.io(), bytes, 0);
        return vars_path;
    };
    existing.close(global.io());
    return vars_path;
}

fn getTemporaryConfigPath(alloc: Allocator, dir_path: []const u8) ![]const u8 {
    const random_len = 12;
    var random: [random_len]u8 = undefined;
    global.io().random(&random);
    var encoded: [std.base64.url_safe.Encoder.calcSize(random_len)]u8 = undefined;
    _ = std.base64.url_safe.Encoder.encode(&encoded, &random);
    var filename_buffer: [encoded.len + ".part".len]u8 = undefined;
    const filename = try std.fmt.bufPrint(&filename_buffer, "{s}.part", .{encoded});
    return std.fs.path.join(alloc, &.{ dir_path, filename });
}

pub fn save(self: *const Config, alloc: Allocator) !void {
    try validateName(self.name);

    const dir_path = try ensureConfigDir(alloc);
    defer alloc.free(dir_path);

    const config_path = try getConfigPath(alloc, self.name);
    defer alloc.free(config_path);

    const json_bytes = try std.json.Stringify.valueAlloc(
        alloc,
        self.*,
        .{ .whitespace = .indent_2 },
    );
    defer alloc.free(json_bytes);

    const temporary_path = try getTemporaryConfigPath(alloc, dir_path);
    defer alloc.free(temporary_path);
    var temporary_exists = false;
    defer if (temporary_exists) {
        std.Io.Dir.deleteFileAbsolute(global.io(), temporary_path) catch {};
    };

    const file = try std.Io.Dir.createFileAbsolute(global.io(), temporary_path, .{
        .exclusive = true,
    });
    temporary_exists = true;
    defer file.close(global.io());

    try file.writePositionalAll(global.io(), json_bytes, 0);
    try file.writePositionalAll(global.io(), "\n", json_bytes.len);
    try file.sync(global.io());

    const cwd = std.Io.Dir.cwd();
    try cwd.renamePreserve(temporary_path, cwd, config_path, global.io());
    temporary_exists = false;
}

pub fn validateName(name: []const u8) ParseError!void {
    if (name.len == 0) return error.MissingName;
    if (name.len > MAX_NAME_BYTES) return error.InvalidName;
    if (!std.unicode.utf8ValidateSlice(name)) return error.InvalidName;
    if (name[0] == '-' or name[0] == '.') return error.InvalidName;
    if (std.mem.indexOf(u8, name, "..") != null) return error.InvalidName;
    for (name) |ch| {
        if (ch < 0x20 or ch == 0x7f or ch == '/' or ch == '\\' or ch == ':') {
            return error.InvalidName;
        }
    }
}

pub const LoadedConfig = struct {
    config: Config,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *LoadedConfig) void {
        self.arena.deinit();
    }
};

pub fn load(alloc: Allocator, name: []const u8) !LoadedConfig {
    const config_path = try getConfigPath(alloc, name);
    defer alloc.free(config_path);

    const file = std.Io.Dir.openFileAbsolute(global.io(), config_path, .{}) catch |err| {
        if (err == error.FileNotFound) {
            log.err("VM '{s}' not found", .{name});
        }
        return err;
    };
    defer file.close(global.io());

    const content = try file_compat.readToEndAlloc(file, alloc, 1024 * 1024);
    defer alloc.free(content);

    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();

    const parsed = try std.json.parseFromSlice(Config, arena.allocator(), content, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });

    var config = parsed.value;
    config.name = try arena.allocator().dupe(u8, name);
    try config.validate();

    return .{
        .config = config,
        .arena = arena,
    };
}

pub fn delete(alloc: Allocator, name: []const u8) !void {
    const config_path = try getConfigPath(alloc, name);
    defer alloc.free(config_path);

    std.Io.Dir.deleteFileAbsolute(global.io(), config_path) catch |err| {
        if (err == error.FileNotFound) {
            log.err("VM '{s}' not found", .{name});
        }
        return err;
    };
}

pub fn listAll(alloc: Allocator) ![][]const u8 {
    const dir_path = try getConfigDir(alloc);
    defer alloc.free(dir_path);

    var dir = std.Io.Dir.openDirAbsolute(global.io(), dir_path, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound) {
            return &.{};
        }
        return err;
    };
    defer dir.close(global.io());

    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (names.items) |n| alloc.free(n);
        names.deinit(alloc);
    }

    var iter = dir.iterate();
    while (try iter.next(global.io())) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".json")) continue;

        const name = entry.name[0 .. entry.name.len - 5];
        validateName(name) catch continue;
        try names.append(alloc, try alloc.dupe(u8, name));
    }

    return names.toOwnedSlice(alloc);
}

pub fn printOptions() void {
    printOptionsTo(std.posix.STDOUT_FILENO);
}

pub fn printOptionsTo(fd: std.posix.fd_t) void {
    const help =
        \\VM Configuration Options:
        \\  -m, --memory <MB>     RAM size in MB (default: 512)
        \\  -c, --cpus <N>        Number of vCPUs (default: 2)
        \\  --firmware <path>     UEFI firmware (e.g., QEMU_EFI.fd)
        \\  --vars <path>         UEFI variables file
        \\  -d, --disk <path>     Primary disk image
        \\  --disk-readonly       Open primary disk read-only
        \\  --disk2 <path>        Secondary disk (e.g., ISO)
        \\  --disk2-readonly      Open secondary disk read-only
        \\  --disk2-writable      Open secondary disk read-write
        \\  -k, --kernel <path>   Kernel image (direct boot)
        \\  -i, --initrd <path>   Initrd image
        \\  --cmdline <str>       Kernel command line
        \\  --gpu                 Attach a virtio-gpu display device
        \\  --virgl               Accelerated 3D graphics (implies --gpu)
        \\  --ramfb               UEFI linear framebuffer for Windows guests (implies --gpu)
        \\  --usb                 PCI xHCI with USB keyboard and tablet
        \\  --optical             Expose disk2 as read-only USB optical media (implies --usb)
        \\  --nvme                Expose disks as NVMe controllers (Windows guests)
        \\  --kitty-display       Stream GPU frames to Ghostty (implies --gpu)
        \\  --sound               Attach a virtio-snd playback device
        \\  --net                 Attach a virtio-net adapter (user-mode NAT)
        \\  --network <mode>      shared (installed helper) or user (port forwards)
        \\  --share <dir>         Export a host directory over virtio-9p (tag "host")
        \\  --forward <h:g>       Forward host TCP port h to guest port g
        \\                        (repeatable, max 8, implies --net)
        \\  --restore <path>      Resume from a suspend image, or restore a
        \\                        snapshot directory (reverts its disks!)
        \\  --suspend-to <path>   Target for the console's suspend-and-quit
        \\                        command (Ctrl-B z)
        \\  --display <WxH>       Initial display resolution (default: 1280x800)
        \\  --gpu-memory <MB>    Graphics memory budget (default: 512)
        \\  --control-socket <p>  Unix control socket path for live VM control
        \\
    ;
    _ = std.c.write(fd, help.ptr, help.len);
}

test "persisted config uses shared GPU memory validation" {
    const too_small = Config{ .gpu_memory_mb = 32 };
    try std.testing.expectError(error.InvalidArgument, too_small.validate());

    const valid = Config{ .gpu_memory_mb = 2048 };
    try valid.validate();
}

test "config paths reject names outside the VM directory" {
    const invalid_names = [_][]const u8{
        ".",
        "..",
        "../escape",
        "nested/vm",
        "nested\\vm",
        "/absolute",
    };

    for (invalid_names) |name| {
        const result = getConfigPath(std.testing.allocator, name);
        if (result) |path| {
            std.testing.allocator.free(path);
            return error.TestExpectedError;
        } else |err| {
            try std.testing.expectEqual(error.InvalidName, err);
        }
    }
}

test "config paths enforce filename boundaries" {
    try std.testing.expectError(
        error.MissingName,
        getConfigPath(std.testing.allocator, ""),
    );
    try std.testing.expectError(
        error.InvalidName,
        getConfigPath(std.testing.allocator, "nul\x00name"),
    );

    const name_bytes_max = MAX_NAME_BYTES;
    var name: [name_bytes_max + 1]u8 = @splat('a');
    const path = try getConfigPath(std.testing.allocator, name[0..name_bytes_max]);
    defer std.testing.allocator.free(path);
    try std.testing.expect(std.mem.endsWith(u8, path, ".json"));
    try std.testing.expectError(
        error.InvalidName,
        getConfigPath(std.testing.allocator, &name),
    );
}

test "CLI arguments project into VM configuration" {
    // zig fmt: off
    const argv = [_][*:0]const u8{
        "--memory", "2048",
        "--cpus", "4",
        "--firmware", "/firmware.fd",
        "--vars", "/vars.fd",
        "--disk", "/disk.raw",
        "--disk-readonly",
        "--disk2", "/secondary.raw",
        "--disk2-writable",
        "--kernel", "/kernel",
        "--initrd", "/initrd",
        "--cmdline", "console=hvc0",
        "--virgl",
        "--kitty-display",
        "--sound",
        "--share", "/shared",
        "--restore", "/snapshot",
        "--forward", "2222:22",
        "--display", "1600x900",
        "--gpu-memory", "1024",
    };
    // zig fmt: on
    var args = (std.process.Args{ .vector = &argv }).iterate();

    const parsed = try parseArgs(&args);

    try std.testing.expectEqual(2048, parsed.memory_mb);
    try std.testing.expectEqual(4, parsed.vcpu_count);
    try std.testing.expectEqualStrings("/firmware.fd", parsed.firmware_path.?);
    try std.testing.expectEqualStrings("/vars.fd", parsed.vars_path.?);
    try std.testing.expectEqualStrings("/disk.raw", parsed.disk_path.?);
    try std.testing.expect(parsed.disk_read_only);
    try std.testing.expectEqualStrings("/secondary.raw", parsed.disk2_path.?);
    try std.testing.expect(!parsed.disk2_read_only);
    try std.testing.expectEqualStrings("/kernel", parsed.kernel_path.?);
    try std.testing.expectEqualStrings("/initrd", parsed.initrd_path.?);
    try std.testing.expectEqualStrings("console=hvc0", parsed.cmdline);
    try std.testing.expect(parsed.enable_gpu);
    try std.testing.expect(parsed.enable_virgl);
    try std.testing.expect(parsed.kitty_display);
    try std.testing.expect(parsed.enable_net);
    try std.testing.expect(parsed.enable_snd);
    try std.testing.expectEqualStrings("/shared", parsed.shared_dir.?);
    try std.testing.expectEqualStrings("/snapshot", parsed.restore_path.?);
    try std.testing.expectEqual(1, parsed.forward_count);
    try std.testing.expectEqual(2222, parsed.forwards[0].host_port);
    try std.testing.expectEqual(22, parsed.forwards[0].guest_port);
    try std.testing.expectEqual(1600, parsed.display_width);
    try std.testing.expectEqual(900, parsed.display_height);
    try std.testing.expectEqual(1024, parsed.gpu_memory_mb);
}

test "CLI rejects unknown arguments" {
    const argv = [_][*:0]const u8{"--memroy"};
    var args = (std.process.Args{ .vector = &argv }).iterate();

    try std.testing.expectError(error.InvalidArgument, parseArgs(&args));
}

test "validateName enforces strict unified rules across CLI and ctl" {
    try std.testing.expectEqual(@as(usize, 128), MAX_NAME_BYTES);
    try std.testing.expectError(error.MissingName, validateName(""));

    const invalid = [_][]const u8{
        "my..vm",
        "...",
        "a:b",
        ".dotvm",
        "-bad",
        "bad\nname",
        "bad\tname",
        "bad\x7fname",
        "nul\x00name",
        "a/b",
        "a\\b",
        "vm\xff",
        &@as([129]u8, @splat('a')),
    };
    for (invalid) |name| {
        try std.testing.expectError(error.InvalidName, validateName(name));
    }

    const valid = [_][]const u8{
        "devbox",
        "my-vm",
        "my_vm",
        "my.vm",
        "Ubuntu 24.04",
        &@as([128]u8, @splat('a')),
    };
    for (valid) |name| {
        try validateName(name);
    }
}

test "validate rejects empty, oversized, and NUL control_socket_path" {
    const empty_sock = Config{ .control_socket_path = "" };
    try std.testing.expectError(error.InvalidArgument, empty_sock.validate());

    const too_long = Config{ .control_socket_path = &@as([104]u8, @splat('a')) };
    try std.testing.expectError(error.InvalidArgument, too_long.validate());

    const nul_sock = Config{ .control_socket_path = "/tmp/bad\x00.sock" };
    try std.testing.expectError(error.InvalidArgument, nul_sock.validate());

    const valid_sock = Config{ .control_socket_path = "/tmp/ok.sock" };
    try valid_sock.validate();

    const null_sock = Config{ .control_socket_path = null };
    try null_sock.validate();
}
