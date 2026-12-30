//! Project lifecycle verbs (`status`, `halt`, `suspend`) and live VM
//! Unix-domain control-socket protocol, client helpers, keymap parser,
//! and pure-Zig PNG screenshot encoder.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const global = @import("../global.zig");
const net_compat = @import("../compat/net.zig");
const KittyInput = @import("kitty_input.zig");
const project = @import("project.zig");

const log = std.log.scoped(.cli);

// Raw kill: probing liveness needs signal 0, which the typed
// std.c.kill wrapper's SIG enum cannot express.
extern "c" fn kill(pid: std.c.pid_t, sig: c_int) c_int;
const SIGTERM: c_int = 15;
const SIGUSR1: c_int = 30; // Darwin numbering

pub const Verb = enum { status, halt, @"suspend" };

pub const MAX_FILE_BYTES: usize = 16 * 1024 * 1024;
pub const MAX_SCREENSHOT_PNG_BYTES: usize = 32 * 1024 * 1024;
pub const MAX_IPC_LINE_BYTES: usize = 48 * 1024 * 1024;
pub const MAX_TEXT_INPUT_BYTES: usize = 4096;
pub const MAX_EXEC_TIMEOUT_MS: u32 = 600_000;
pub const MAX_DISPLAY_DIM: u32 = 7680;
pub const MIN_DISPLAY_WIDTH: u32 = 320;
pub const MIN_DISPLAY_HEIGHT: u32 = 240;
pub const MAX_SCREENSHOT_PIXELS: u64 = 4096 * 2160;
pub const MAX_CLICK_COUNT: u8 = 3;
pub const MAX_SCROLL_DELTA: i32 = 120;
const UNIX_PATH_MAX: usize = @sizeOf(@FieldType(std.posix.sockaddr.un, "path"));
const DEFAULT_SOCKET_TIMEOUT_MS: i32 = 30_000;
const CANCEL_POLL_SLICE_MS: i32 = 50;

pub const ControlError = error{
    InvalidArgument,
    InvalidRegion,
    InvalidKey,
    PayloadTooLarge,
    ConnectionFailed,
    ProtocolError,
    RemoteError,
    Timeout,
    Canceled,
    NotRunning,
    NoHomeDir,
    NameTooLong,
    ScanoutUnavailable,
    AgentUnavailable,
};

pub const StatusResponse = struct {
    running: bool,
    paused: bool,
    qga_connected: bool,
    native_agent_ready: bool,
    guest_ips: []u8,
    display_width: u32,
    display_height: u32,
    scanout_generation: u64,

    pub fn deinit(self: *StatusResponse, alloc: Allocator) void {
        alloc.free(self.guest_ips);
    }
};

pub const ExecVia = enum { qga, console };

pub const ExecRequest = struct {
    command: ?[]const u8 = null,
    argv: []const []const u8 = &.{},
    env: []const []const u8 = &.{},
    timeout_ms: u32 = 30_000,
};

pub const ExecResponse = struct {
    exit_code: i64,
    stdout: []u8,
    stderr: []u8,
    via: ExecVia,
    out_truncated: bool = false,
    err_truncated: bool = false,

    pub fn deinit(self: *ExecResponse, alloc: Allocator) void {
        alloc.free(self.stdout);
        alloc.free(self.stderr);
    }
};

pub const FileReadRequest = struct {
    guest_path: []const u8,
    max_bytes: usize = MAX_FILE_BYTES,
};

pub const FileReadResponse = struct {
    bytes: []u8,
    truncated: bool = false,

    pub fn deinit(self: *FileReadResponse, alloc: Allocator) void {
        alloc.free(self.bytes);
    }
};

pub const FileWriteVia = enum { qga, native_inbox };

pub const FileWriteRequest = struct {
    guest_path: []const u8,
    bytes: []const u8,
    host_source_path: ?[]const u8 = null,
};

pub const FileWriteResponse = struct {
    bytes_written: usize,
    via: FileWriteVia,
};

pub const Region = struct {
    x: u32,
    y: u32,
    width: u32,
    height: u32,
};

pub const ScreenshotRequest = struct {
    region: ?Region = null,
    grid: bool = false,
    grid_step: u32 = 100,
    max_width: ?u32 = null,
    if_changed_since: ?u64 = null,
    output_path: ?[]const u8 = null,
};

pub const ScreenshotResponse = struct {
    changed: bool,
    generation: u64,
    width: u32,
    height: u32,
    png_bytes: []u8,
    bytes: usize = 0,
    output_path: ?[]u8 = null,

    pub fn deinit(self: *ScreenshotResponse, alloc: Allocator) void {
        alloc.free(self.png_bytes);
        if (self.output_path) |p| alloc.free(p);
    }
};

pub const MouseButton = enum { left, right, middle };

pub const InputAction = union(enum) {
    type_text: []const u8,
    key: []const u8,
    mouse_move: struct { x: i32, y: i32 },
    click: struct { x: i32, y: i32, button: MouseButton = .left, count: u8 = 1 },
    scroll: struct { dx: i32, dy: i32 },
};

pub const DisplaySetRequest = struct {
    width: u32,
    height: u32,
    scale: u8 = 1,
};

pub const DisplaySetResponse = struct {
    width: u32,
    height: u32,
    scale: u8,
};

pub const SnapshotCreateRequest = struct {
    name: []const u8,
    dir: ?[]const u8 = null,
    vm_id: ?[]const u8 = null,
    snapshot_id: ?[]const u8 = null,
    quiesced: bool = false,
};

pub const SnapshotCreateResponse = struct {
    id: []u8,
    vm_id: []u8,
    name: []u8,
    created_at: []u8,
    quiesced: bool,
    size_bytes: u64,
    dir: []u8,

    pub fn deinit(self: *SnapshotCreateResponse, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.vm_id);
        alloc.free(self.name);
        alloc.free(self.created_at);
        alloc.free(self.dir);
    }
};

pub const SnapshotMeta = struct {
    id: []const u8,
    vm_id: []const u8,
    name: []const u8,
    created_at: []const u8,
    quiesced: bool,
    size_bytes: u64,
};

// ---------------------------------------------------------------------------
// Project lifecycle verbs (backwards-compatible + --json support)
// ---------------------------------------------------------------------------

pub fn execute(alloc: Allocator, verb: Verb) !void {
    return executeWithOptions(alloc, verb, false);
}

pub fn executeWithOptions(alloc: Allocator, verb: Verb, json_output: bool) !void {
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

    return executeProjectWithOptions(arena, &proj, verb, json_output);
}

pub fn executeProject(arena: Allocator, proj: *const project.Project, verb: Verb) !void {
    return executeProjectWithOptions(arena, proj, verb, false);
}

pub fn executeProjectWithOptions(
    arena: Allocator,
    proj: *const project.Project,
    verb: Verb,
    json_output: bool,
) !void {
    const pid_path = try std.fs.path.join(arena, &.{ proj.state_dir, "runner.pid" });
    const pid = runningPid(arena, proj);
    const alive = pid != null;

    switch (verb) {
        .status => {
            const has_warm = project.fileExists(proj.warm_image);
            if (json_output) {
                const Payload = struct {
                    name: []const u8,
                    running: bool,
                    pid: ?i64,
                    warm_state: bool,
                };
                try writeJsonLine(arena, Payload{
                    .name = proj.config.name,
                    .running = alive,
                    .pid = if (pid) |p| @intCast(p) else null,
                    .warm_state = has_warm,
                });
                return;
            }
            if (alive) {
                print(arena, "{s}: running (pid {d})\n", .{ proj.config.name, pid.? });
            } else {
                print(arena, "{s}: not running\n", .{proj.config.name});
            }
            if (has_warm) {
                print(arena, "warm state present: next `bobrvm up` resumes it\n", .{});
            } else {
                print(arena, "no warm state: next `bobrvm up` boots cold\n", .{});
            }
        },
        .halt => {
            const target = pid orelse return notRunning(proj.config.name);
            if (!alive) return notRunning(proj.config.name);
            if (kill(target, SIGTERM) != 0) return error.SignalFailed;
            try deleteWarmState(proj.warm_image);
            try waitForExit(target, 15_000);
            deleteFile(pid_path);
            if (json_output) {
                try writeJsonLine(arena, .{
                    .name = proj.config.name,
                    .status = "halted",
                });
            } else {
                print(arena, "{s}: halted\n", .{proj.config.name});
            }
        },
        .@"suspend" => {
            const target = pid orelse return notRunning(proj.config.name);
            if (!alive) return notRunning(proj.config.name);
            const previous_inode = fileInode(proj.warm_image);
            if (kill(target, SIGUSR1) != 0) return error.SignalFailed;
            try waitForExit(target, 60_000);
            deleteFile(pid_path);
            const saved_inode = fileInode(proj.warm_image);
            if (saved_inode == null or saved_inode == previous_inode) {
                log.err("runner exited without replacing the warm image", .{});
                return error.SuspendFailed;
            }
            if (json_output) {
                try writeJsonLine(arena, .{
                    .name = proj.config.name,
                    .status = "suspended",
                });
            } else {
                print(arena, "{s}: suspended; next `bobrvm up` resumes it\n", .{proj.config.name});
            }
        },
    }
}

pub fn runningPid(arena: Allocator, proj: *const project.Project) ?std.c.pid_t {
    const pid_path = std.fs.path.join(arena, &.{ proj.state_dir, "runner.pid" }) catch return null;
    const pid = readPid(arena, pid_path) orelse return null;
    return if (processExists(pid)) pid else null;
}

// ---------------------------------------------------------------------------
// Control socket path derivation, probing, and low-level Unix socket I/O
// ---------------------------------------------------------------------------

/// Derive a deterministic Unix control-socket path under
/// `~/.config/bobrvm/run/<sanitized>.sock`, guaranteed shorter than macOS's
/// 104-byte sockaddr_un limit. Appends a raw-ID Wyhash suffix whenever
/// sanitization alters any byte or the path exceeds length limits, and falls
/// back to a per-UID directory in `/tmp/bobrvm-<euid>/` hashing both `run_dir`
/// and raw `vm_id` when `run_dir` is too long.
pub fn defaultSocketPath(alloc: Allocator, vm_id: []const u8) ![]u8 {
    if (vm_id.len == 0) return error.InvalidArgument;
    const home = std.mem.span(std.c.getenv("HOME") orelse return error.NoHomeDir);
    const run_dir = try std.fs.path.join(alloc, &.{ home, ".config", "bobrvm", "run" });
    defer alloc.free(run_dir);
    return socketPathInDir(alloc, run_dir, vm_id);
}

pub fn socketPathInDir(alloc: Allocator, run_dir: []const u8, vm_id: []const u8) ![]u8 {
    if (vm_id.len == 0) return error.InvalidArgument;
    const sanitized = try alloc.alloc(u8, vm_id.len);
    defer alloc.free(sanitized);
    var modified = false;
    for (vm_id, 0..) |ch, i| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.') {
            sanitized[i] = ch;
        } else {
            sanitized[i] = if (ch == ':') '-' else '_';
            modified = true;
        }
    }

    const raw_hash = std.hash.Wyhash.hash(0, vm_id);
    if (run_dir.len < 100) {
        if (!modified) {
            const candidate = try std.fmt.allocPrint(alloc, "{s}/{s}.sock", .{ run_dir, sanitized });
            if (candidate.len < 100 and candidate.len < UNIX_PATH_MAX) return candidate;
            alloc.free(candidate);
        } else {
            const tagged = try std.fmt.allocPrint(
                alloc,
                "{s}/{s}~{x:0>16}.sock",
                .{ run_dir, sanitized, raw_hash },
            );
            if (tagged.len < 100 and tagged.len < UNIX_PATH_MAX) return tagged;
            alloc.free(tagged);
        }

        const hashed = try std.fmt.allocPrint(alloc, "{s}/h~{x:0>16}.sock", .{ run_dir, raw_hash });
        if (hashed.len < 100 and hashed.len < UNIX_PATH_MAX) return hashed;
        alloc.free(hashed);
    }

    var hasher = std.hash.Wyhash.init(0);
    hasher.update(run_dir);
    hasher.update(&.{0});
    hasher.update(vm_id);
    const fallback_hash = hasher.final();
    const euid = std.c.geteuid();
    return std.fmt.allocPrint(
        alloc,
        "/tmp/bobrvm-{d}/bobrvm-{x:0>16}.sock",
        .{ euid, fallback_hash },
    );
}

/// Ensure `/tmp/bobrvm-<euid>` exists as a real directory owned by the
/// effective UID with mode `0o700` (never following symlinks).
pub fn ensurePrivateTmpDir(alloc: Allocator) ![]u8 {
    const dir = try std.fmt.allocPrint(alloc, "/tmp/bobrvm-{d}", .{std.c.geteuid()});
    errdefer alloc.free(dir);
    try ensurePrivateOwnedDir(dir);
    return dir;
}

const PathStat = struct {
    mode: std.c.mode_t,
    uid: std.c.uid_t,
};

fn lstatPath(path_z: [*:0]const u8) !PathStat {
    if (comptime builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        if (std.c.statx(
            std.c.AT.FDCWD,
            path_z,
            std.c.AT.SYMLINK_NOFOLLOW,
            .{ .TYPE = true, .MODE = true, .UID = true },
            &stx,
        ) != 0) {
            return error.ConnectionFailed;
        }
        return .{ .mode = stx.mode, .uid = stx.uid };
    } else {
        var st: std.c.Stat = undefined;
        if (std.c.fstatat(
            std.c.AT.FDCWD,
            path_z,
            &st,
            std.c.AT.SYMLINK_NOFOLLOW,
        ) != 0) {
            return error.ConnectionFailed;
        }
        return .{ .mode = st.mode, .uid = st.uid };
    }
}

/// Create `dir_path` if needed, verify via `lstat` that it is a real directory
/// owned by `geteuid()` (not a symlink or attacker-owned dir), and force `0o700`.
pub fn ensurePrivateOwnedDir(dir_path: []const u8) !void {
    if (dir_path.len == 0 or dir_path.len >= std.fs.max_path_bytes or
        std.mem.indexOfScalar(u8, dir_path, 0) != null)
    {
        return error.InvalidArgument;
    }
    const trimmed = std.mem.trimEnd(u8, dir_path, "/");
    const effective = if (trimmed.len == 0) "/" else trimmed;

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    @memcpy(buf[0..effective.len], effective);
    buf[effective.len] = 0;
    const path_z: [*:0]const u8 = buf[0..effective.len :0];

    if (std.c.mkdir(path_z, 0o700) != 0) {
        const err = std.c.errno(@as(c_int, -1));
        if (err != .EXIST) return error.ConnectionFailed;
    }

    const st = try lstatPath(path_z);
    if (!std.c.S.ISDIR(st.mode) or st.uid != std.c.geteuid()) {
        return error.ConnectionFailed;
    }
    if (std.c.chmod(path_z, 0o700) != 0) {
        return error.ConnectionFailed;
    }
}

fn chmodPath(path: []const u8, mode: std.c.mode_t) !void {
    if (path.len == 0 or path.len >= std.fs.max_path_bytes or
        std.mem.indexOfScalar(u8, path, 0) != null)
    {
        return error.InvalidArgument;
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const path_z: [*:0]const u8 = buf[0..path.len :0];
    if (std.c.chmod(path_z, mode) != 0) return error.ConnectionFailed;
}

fn isSharedSystemTmpDir(dir: []const u8) bool {
    const shared = [_][]const u8{ "/", "/tmp", "/private/tmp", "/var/tmp", "/private/var/tmp" };
    for (shared) |s| {
        if (std.mem.eql(u8, dir, s)) return true;
    }
    return false;
}

/// Verify that an accepted Unix-domain client socket belongs to the same
/// effective UID as this process.
pub fn verifyPeerUid(fd: std.posix.socket_t) bool {
    const expected_uid = std.c.geteuid();
    if (comptime builtin.os.tag == .linux) {
        const UCred = extern struct {
            pid: std.c.pid_t,
            uid: std.c.uid_t,
            gid: std.c.gid_t,
        };
        var cred: UCred = undefined;
        var cred_len: std.posix.socklen_t = @sizeOf(UCred);
        const so_peercred: c_int = @intCast(std.os.linux.SO.PEERCRED);
        if (std.c.getsockopt(
            fd,
            std.posix.SOL.SOCKET,
            so_peercred,
            @ptrCast(&cred),
            &cred_len,
        ) != 0) {
            return false;
        }
        return cred_len == @sizeOf(UCred) and cred.uid == expected_uid;
    } else {
        const Darwin = struct {
            extern "c" fn getpeereid(
                fd: std.posix.socket_t,
                euid: *std.c.uid_t,
                egid: *std.c.gid_t,
            ) c_int;
        };
        var peer_euid: std.c.uid_t = 0;
        var peer_egid: std.c.gid_t = 0;
        if (Darwin.getpeereid(fd, &peer_euid, &peer_egid) != 0) return false;
        return peer_euid == expected_uid;
    }
}

threadlocal var thread_cancel_flag: ?*const std.atomic.Value(bool) = null;

/// Install (or clear with `null`) a per-thread cancellation flag polled every
/// 50ms inside `connectUnixSocket`, `writeSocketAll`, and `readSocketLine`.
/// Returns the previously installed flag so callers can restore it with `defer`.
pub fn setThreadCancelFlag(
    flag: ?*const std.atomic.Value(bool),
) ?*const std.atomic.Value(bool) {
    const prev = thread_cancel_flag;
    thread_cancel_flag = flag;
    return prev;
}

fn isThreadCanceled() bool {
    if (thread_cancel_flag) |flag| {
        return flag.load(.acquire);
    }
    return false;
}

/// Replace any invalid UTF-8 byte sequences with U+FFFD so JSON string
/// serialization always emits a string rather than a byte array.
pub fn sanitizeUtf8Lossy(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, input.len);

    var i: usize = 0;
    while (i < input.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(input[i]) catch 0;
        if (seq_len > 0 and i + seq_len <= input.len) {
            if (std.unicode.utf8Decode(input[i .. i + seq_len])) |_| {
                try out.appendSlice(alloc, input[i .. i + seq_len]);
                i += seq_len;
                continue;
            } else |_| {}
        }
        try out.appendSlice(alloc, "\xef\xbf\xbd");
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

/// Probe whether a control socket currently accepts connections.
pub fn isSocketAlive(socket_path: []const u8) bool {
    const fd = connectUnixSocket(socket_path) catch return false;
    net_compat.socketClose(fd);
    return true;
}

pub fn connectUnixSocket(path: []const u8) !std.posix.socket_t {
    if (isThreadCanceled()) return error.Canceled;
    if (path.len == 0 or path.len >= UNIX_PATH_MAX) return error.NameTooLong;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidArgument;

    const use_nonblock = thread_cancel_flag != null;
    const sock_type: u32 = if (use_nonblock)
        std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK
    else
        std.posix.SOCK.STREAM;
    const fd = net_compat.socketCreate(std.posix.AF.UNIX, sock_type, 0) catch
        return error.ConnectionFailed;
    errdefer net_compat.socketClose(fd);

    var address: std.posix.sockaddr.un = undefined;
    const address_len = fillUnixAddr(&address, path);
    const deadline_ns = monotonicNs() +|
        (@as(u64, @intCast(DEFAULT_SOCKET_TIMEOUT_MS)) * std.time.ns_per_ms);
    while (true) {
        if (isThreadCanceled()) return error.Canceled;
        net_compat.connect(fd, @ptrCast(&address), address_len) catch |err| switch (err) {
            error.WouldBlock, error.ConnectionPending => {
                const now_ns = monotonicNs();
                if (now_ns >= deadline_ns) return error.Timeout;
                const rem_ns = deadline_ns - now_ns;
                const rem_ms = @divTrunc(rem_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
                const slice_ms: i32 = @intCast(@min(rem_ms, @as(u64, CANCEL_POLL_SLICE_MS)));
                var pfd = [_]std.posix.pollfd{.{
                    .fd = fd,
                    .events = std.posix.POLL.OUT,
                    .revents = 0,
                }};
                const ready = std.posix.poll(&pfd, slice_ms) catch return error.ConnectionFailed;
                if (ready == 0) continue;
                var so_err: c_int = 0;
                var so_len: std.posix.socklen_t = @sizeOf(c_int);
                if (std.c.getsockopt(
                    fd,
                    std.posix.SOL.SOCKET,
                    std.posix.SO.ERROR,
                    @ptrCast(&so_err),
                    &so_len,
                ) != 0 or so_err != 0) {
                    return error.ConnectionFailed;
                }
                return fd;
            },
            else => return error.ConnectionFailed,
        };
        return fd;
    }
}

pub fn bindUnixListener(path: []const u8) !std.posix.socket_t {
    if (path.len == 0 or path.len >= UNIX_PATH_MAX) return error.NameTooLong;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidArgument;

    if (std.fs.path.dirname(path)) |parent| {
        var uid_dir_buf: [64]u8 = undefined;
        const uid_dir = std.fmt.bufPrint(&uid_dir_buf, "/tmp/bobrvm-{d}", .{std.c.geteuid()}) catch
            return error.NameTooLong;
        const in_uid_tmp = std.mem.eql(u8, parent, uid_dir) or
            (parent.len > uid_dir.len and
                std.mem.startsWith(u8, parent, uid_dir) and
                parent[uid_dir.len] == '/');
        if (in_uid_tmp) {
            try ensurePrivateOwnedDir(uid_dir);
            if (!std.mem.eql(u8, parent, uid_dir)) {
                try std.Io.Dir.cwd().createDirPath(global.io(), parent);
                try ensurePrivateOwnedDir(parent);
            }
        } else if (!isSharedSystemTmpDir(parent)) {
            try std.Io.Dir.cwd().createDirPath(global.io(), parent);
            try ensurePrivateOwnedDir(parent);
        }
    }
    try net_compat.removeStaleUnixSocket(path);

    const fd = try net_compat.socketCreate(
        std.posix.AF.UNIX,
        std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK,
        0,
    );
    errdefer net_compat.socketClose(fd);

    var address: std.posix.sockaddr.un = undefined;
    const address_len = fillUnixAddr(&address, path);
    try net_compat.bind(fd, @ptrCast(&address), address_len);
    errdefer unlinkUnixSocket(path);
    // Restrict socket permissions immediately (thread-safe alternative to
    // mutating process-global umask; parent directory is already 0o700).
    try chmodPath(path, 0o600);
    try net_compat.listen(fd, 16);
    return fd;
}

pub fn unlinkUnixSocket(path: []const u8) void {
    if (path.len == 0 or path.len >= UNIX_PATH_MAX) return;
    var buf: [UNIX_PATH_MAX]u8 = undefined;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    _ = std.c.unlink(buf[0..path.len :0].ptr);
}

fn fillUnixAddr(address: *std.posix.sockaddr.un, path: []const u8) std.posix.socklen_t {
    @memset(std.mem.asBytes(address), 0);
    address.family = std.posix.AF.UNIX;
    @memcpy(address.path[0..path.len], path);
    const len = @offsetOf(std.posix.sockaddr.un, "path") + path.len + 1;
    if (@hasField(std.posix.sockaddr.un, "len")) address.len = @intCast(len);
    return @intCast(len);
}

pub fn writeSocketAll(fd: std.posix.socket_t, bytes: []const u8) !void {
    const deadline_ns = monotonicNs() +|
        (@as(u64, @intCast(DEFAULT_SOCKET_TIMEOUT_MS)) * std.time.ns_per_ms);
    var offset: usize = 0;
    while (offset < bytes.len) {
        if (isThreadCanceled()) return error.Canceled;
        if (thread_cancel_flag != null) {
            while (true) {
                if (isThreadCanceled()) return error.Canceled;
                const now_ns = monotonicNs();
                if (now_ns >= deadline_ns) return error.Timeout;
                const rem_ns = deadline_ns - now_ns;
                const rem_ms = @divTrunc(rem_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
                const slice_ms: i32 = @intCast(@min(rem_ms, @as(u64, CANCEL_POLL_SLICE_MS)));
                var pfd = [_]std.posix.pollfd{.{
                    .fd = fd,
                    .events = std.posix.POLL.OUT,
                    .revents = 0,
                }};
                const ready = std.posix.poll(&pfd, slice_ms) catch return error.ConnectionFailed;
                if (ready > 0) break;
            }
        }
        const flags: u32 = if (thread_cancel_flag != null)
            std.posix.MSG.NOSIGNAL | std.posix.MSG.DONTWAIT
        else
            std.posix.MSG.NOSIGNAL;
        const count = std.c.send(
            fd,
            bytes[offset..].ptr,
            bytes.len - offset,
            flags,
        );
        if (count < 0) {
            const err = std.c.errno(@as(c_int, -1));
            if (err == .INTR) continue;
            if (err == .AGAIN) {
                if (thread_cancel_flag != null) continue;
                const now_ns = monotonicNs();
                if (now_ns >= deadline_ns) return error.Timeout;
                const rem_ns = deadline_ns - now_ns;
                const rem_ms = @divTrunc(rem_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
                const poll_ms: i32 = @intCast(@min(rem_ms, @as(u64, std.math.maxInt(i32))));
                var pfd = [_]std.posix.pollfd{.{
                    .fd = fd,
                    .events = std.posix.POLL.OUT,
                    .revents = 0,
                }};
                const ready = std.posix.poll(&pfd, poll_ms) catch return error.ConnectionFailed;
                if (ready <= 0) return error.Timeout;
                continue;
            }
            return error.ConnectionFailed;
        }
        if (count == 0) return error.ConnectionFailed;
        offset += @intCast(count);
    }
}

fn monotonicNs() u64 {
    return @intCast(std.Io.Clock.awake.now(global.io()).nanoseconds);
}

pub fn readSocketLine(
    alloc: Allocator,
    fd: std.posix.socket_t,
    max_bytes: usize,
    timeout_ms: i32,
) ![]u8 {
    var line: std.ArrayListUnmanaged(u8) = .empty;
    errdefer line.deinit(alloc);

    const has_deadline = timeout_ms >= 0;
    const deadline_ns: u64 = if (timeout_ms > 0)
        monotonicNs() +| (@as(u64, @intCast(timeout_ms)) * std.time.ns_per_ms)
    else
        0;

    var chunk: [4096]u8 = undefined;
    while (true) {
        if (isThreadCanceled()) return error.Canceled;
        const poll_ms: i32 = if (timeout_ms == 0)
            0
        else if (has_deadline) blk: {
            const now_ns = monotonicNs();
            if (now_ns >= deadline_ns) return error.Timeout;
            const rem_ns = deadline_ns - now_ns;
            const rem_ms = @divTrunc(rem_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
            const capped: i32 = @intCast(@min(rem_ms, @as(u64, std.math.maxInt(i32))));
            break :blk if (thread_cancel_flag != null)
                @min(capped, CANCEL_POLL_SLICE_MS)
            else
                capped;
        } else if (thread_cancel_flag != null)
            CANCEL_POLL_SLICE_MS
        else
            -1;

        var pfd = [_]std.posix.pollfd{.{
            .fd = fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&pfd, poll_ms) catch return error.ConnectionFailed;
        if (ready == 0) {
            if (isThreadCanceled()) return error.Canceled;
            if (timeout_ms == 0) return error.Timeout;
            if (!has_deadline or monotonicNs() < deadline_ns) continue;
            return error.Timeout;
        }

        const n = std.c.read(fd, &chunk, chunk.len);
        if (n < 0) {
            const err = std.c.errno(@as(c_int, -1));
            if (err == .INTR) continue;
            if (err == .AGAIN) {
                if (timeout_ms == 0) return error.Timeout;
                continue;
            }
            return error.ConnectionFailed;
        }
        if (n == 0) {
            if (line.items.len == 0) return error.ProtocolError;
            return line.toOwnedSlice(alloc);
        }
        const got = chunk[0..@intCast(n)];
        if (std.mem.indexOfScalar(u8, got, '\n')) |nl| {
            if (line.items.len + nl > max_bytes) return error.PayloadTooLarge;
            try line.appendSlice(alloc, got[0..nl]);
            return line.toOwnedSlice(alloc);
        }
        if (line.items.len + got.len > max_bytes) return error.PayloadTooLarge;
        try line.appendSlice(alloc, got);
    }
}

// ---------------------------------------------------------------------------
// Wire Protocol: Request / Response Serialization & Parsing
// ---------------------------------------------------------------------------

pub const ServerRequest = union(enum) {
    status,
    exec: ExecRequest,
    file_read: FileReadRequest,
    file_write: struct {
        guest_path: []const u8,
        bytes: []u8,
        host_source_path: ?[]const u8 = null,
    },
    screenshot: ScreenshotRequest,
    input: InputAction,
    display_set: DisplaySetRequest,
    snapshot_create: SnapshotCreateRequest,
    stop: struct { force: bool = false },
    pause,
    @"resume",
};

pub const ParsedRequest = struct {
    arena: std.heap.ArenaAllocator,
    request: ServerRequest,

    pub fn deinit(self: *ParsedRequest) void {
        self.arena.deinit();
    }
};

fn validateUtf8(s: []const u8) error{InvalidArgument}!void {
    if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidArgument;
}

fn validatePathField(path: []const u8) error{InvalidArgument}!void {
    if (path.len == 0 or path.len > 4096 or
        std.mem.indexOfScalar(u8, path, 0) != null or
        !std.unicode.utf8ValidateSlice(path))
    {
        return error.InvalidArgument;
    }
}

pub fn serializeRequest(alloc: Allocator, req: ServerRequest) ![]u8 {
    const json = switch (req) {
        .status => try alloc.dupe(u8, "{\"op\":\"status\"}"),
        .pause => try alloc.dupe(u8, "{\"op\":\"pause\"}"),
        .@"resume" => try alloc.dupe(u8, "{\"op\":\"resume\"}"),
        .stop => |s| try std.json.Stringify.valueAlloc(alloc, .{
            .op = "stop",
            .force = s.force,
        }, .{}),
        .exec => |e| blk: {
            if (e.command) |c| try validateUtf8(c);
            for (e.argv) |a| try validateUtf8(a);
            for (e.env) |ev| try validateUtf8(ev);
            break :blk try std.json.Stringify.valueAlloc(alloc, .{
                .op = "exec",
                .command = e.command,
                .argv = e.argv,
                .env = e.env,
                .timeout_ms = e.timeout_ms,
            }, .{ .emit_null_optional_fields = false });
        },
        .file_read => |r| blk: {
            try validatePathField(r.guest_path);
            break :blk try std.json.Stringify.valueAlloc(alloc, .{
                .op = "file_read",
                .guest_path = r.guest_path,
                .max_bytes = r.max_bytes,
            }, .{});
        },
        .file_write => |w| blk: {
            try validatePathField(w.guest_path);
            if (w.host_source_path) |src| try validatePathField(src);
            const b64 = try encodeBase64Alloc(alloc, w.bytes);
            defer alloc.free(b64);
            break :blk try std.json.Stringify.valueAlloc(alloc, .{
                .op = "file_write",
                .guest_path = w.guest_path,
                .data_b64 = b64,
                .host_source_path = w.host_source_path,
            }, .{ .emit_null_optional_fields = false });
        },
        .screenshot => |s| blk: {
            if (s.output_path) |p| try validatePathField(p);
            break :blk try std.json.Stringify.valueAlloc(alloc, .{
                .op = "screenshot",
                .region = s.region,
                .grid = s.grid,
                .grid_step = s.grid_step,
                .max_width = s.max_width,
                .if_changed_since = s.if_changed_since,
                .output_path = s.output_path,
            }, .{ .emit_null_optional_fields = false });
        },
        .input => |in| try serializeInputRequest(alloc, in),
        .display_set => |d| try std.json.Stringify.valueAlloc(alloc, .{
            .op = "display_set",
            .width = d.width,
            .height = d.height,
            .scale = d.scale,
        }, .{}),
        .snapshot_create => |sn| blk: {
            try validateUtf8(sn.name);
            if (sn.dir) |d| try validateUtf8(d);
            if (sn.vm_id) |id| try validateUtf8(id);
            if (sn.snapshot_id) |id| try validateUtf8(id);
            break :blk try std.json.Stringify.valueAlloc(alloc, .{
                .op = "snapshot_create",
                .name = sn.name,
                .dir = sn.dir,
                .vm_id = sn.vm_id,
                .snapshot_id = sn.snapshot_id,
                .quiesced = sn.quiesced,
            }, .{ .emit_null_optional_fields = false });
        },
    };
    defer alloc.free(json);
    return std.mem.concat(alloc, u8, &.{ json, "\n" });
}

fn serializeInputRequest(alloc: Allocator, action: InputAction) ![]u8 {
    return switch (action) {
        .type_text => |text| blk: {
            try validateUtf8(text);
            break :blk std.json.Stringify.valueAlloc(alloc, .{
                .op = "input",
                .action = "type",
                .text = text,
            }, .{});
        },
        .key => |spec| blk: {
            try validateUtf8(spec);
            break :blk std.json.Stringify.valueAlloc(alloc, .{
                .op = "input",
                .action = "key",
                .key = spec,
            }, .{});
        },
        .mouse_move => |m| std.json.Stringify.valueAlloc(alloc, .{
            .op = "input",
            .action = "mouse_move",
            .x = m.x,
            .y = m.y,
        }, .{}),
        .click => |c| std.json.Stringify.valueAlloc(alloc, .{
            .op = "input",
            .action = "click",
            .x = c.x,
            .y = c.y,
            .button = @tagName(c.button),
            .count = c.count,
        }, .{}),
        .scroll => |s| std.json.Stringify.valueAlloc(alloc, .{
            .op = "input",
            .action = "scroll",
            .dx = s.dx,
            .dy = s.dy,
        }, .{}),
    };
}

pub fn parseRequestLine(alloc: Allocator, line: []const u8) !ParsedRequest {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, arena, line, .{
        .allocate = .alloc_always,
    }) catch return error.ProtocolError;
    if (parsed.value != .object) return error.ProtocolError;
    const obj = parsed.value.object;
    const op = getString(obj, "op") orelse return error.ProtocolError;

    const req: ServerRequest = if (std.mem.eql(u8, op, "status"))
        .status
    else if (std.mem.eql(u8, op, "pause"))
        .pause
    else if (std.mem.eql(u8, op, "resume"))
        .@"resume"
    else if (std.mem.eql(u8, op, "stop"))
        .{ .stop = .{ .force = getBool(obj, "force") orelse false } }
    else if (std.mem.eql(u8, op, "exec"))
        .{ .exec = try parseExecFields(arena, obj) }
    else if (std.mem.eql(u8, op, "file_read"))
        .{ .file_read = try parseFileReadFields(obj) }
    else if (std.mem.eql(u8, op, "file_write"))
        try parseFileWriteFields(arena, obj)
    else if (std.mem.eql(u8, op, "screenshot"))
        .{ .screenshot = try parseScreenshotFields(obj) }
    else if (std.mem.eql(u8, op, "input"))
        .{ .input = try parseInputFields(obj) }
    else if (std.mem.eql(u8, op, "display_set"))
        .{ .display_set = try parseDisplaySetFields(obj) }
    else if (std.mem.eql(u8, op, "snapshot_create"))
        .{ .snapshot_create = try parseSnapshotCreateFields(obj) }
    else
        return error.ProtocolError;

    return .{ .arena = arena_state, .request = req };
}

fn parseExecFields(arena: Allocator, obj: std.json.ObjectMap) !ExecRequest {
    const command = getString(obj, "command");
    const argv = try getStringSlice(arena, obj, "argv");
    const env = try getStringSlice(arena, obj, "env");
    if (command == null and argv.len == 0) return error.InvalidArgument;
    const raw_timeout = (try getOptionalU64(obj, "timeout_ms")) orelse 30_000;
    if (raw_timeout == 0 or raw_timeout > MAX_EXEC_TIMEOUT_MS) return error.InvalidArgument;
    return .{
        .command = command,
        .argv = argv,
        .env = env,
        .timeout_ms = @intCast(raw_timeout),
    };
}

fn parseFileReadFields(obj: std.json.ObjectMap) !FileReadRequest {
    const path = getString(obj, "guest_path") orelse return error.InvalidArgument;
    if (path.len == 0 or path.len > 4096 or std.mem.indexOfScalar(u8, path, 0) != null) {
        return error.InvalidArgument;
    }
    const max_bytes = (try getOptionalU64(obj, "max_bytes")) orelse MAX_FILE_BYTES;
    if (max_bytes == 0 or max_bytes > MAX_FILE_BYTES) return error.InvalidArgument;
    return .{ .guest_path = path, .max_bytes = @intCast(max_bytes) };
}

fn parseFileWriteFields(arena: Allocator, obj: std.json.ObjectMap) !ServerRequest {
    const path = getString(obj, "guest_path") orelse return error.InvalidArgument;
    try validatePathField(path);
    const host_src = getString(obj, "host_source_path");
    if (host_src) |src| try validatePathField(src);
    const b64 = getString(obj, "data_b64") orelse return error.InvalidArgument;
    const decoded = try decodeBase64Bounded(arena, b64, MAX_FILE_BYTES);
    return .{
        .file_write = .{
            .guest_path = path,
            .bytes = decoded,
            .host_source_path = host_src,
        },
    };
}

fn parseScreenshotFields(obj: std.json.ObjectMap) !ScreenshotRequest {
    var region: ?Region = null;
    if (obj.get("region")) |val| {
        if (val != .null) {
            if (val != .object) return error.InvalidRegion;
            const r = val.object;
            const x = getU32(r, "x") orelse return error.InvalidRegion;
            const y = getU32(r, "y") orelse return error.InvalidRegion;
            const w = getU32(r, "width") orelse return error.InvalidRegion;
            const h = getU32(r, "height") orelse return error.InvalidRegion;
            if (w == 0 or h == 0 or w > MAX_DISPLAY_DIM or h > MAX_DISPLAY_DIM) {
                return error.InvalidRegion;
            }
            region = .{ .x = x, .y = y, .width = w, .height = h };
        }
    }
    const grid = getBool(obj, "grid") orelse false;
    const raw_step = (try getOptionalU32(obj, "grid_step")) orelse 100;
    const grid_step = std.math.clamp(raw_step, 20, 500);
    var max_width: ?u32 = null;
    if (obj.get("max_width")) |val| {
        if (val != .null) {
            if (val != .integer or val.integer < 16 or val.integer > MAX_DISPLAY_DIM) {
                return error.InvalidArgument;
            }
            max_width = @intCast(val.integer);
        }
    }
    const output_path = getString(obj, "output_path");
    if (output_path) |p| try validatePathField(p);
    return .{
        .region = region,
        .grid = grid,
        .grid_step = grid_step,
        .max_width = max_width,
        .if_changed_since = try getOptionalU64(obj, "if_changed_since"),
        .output_path = output_path,
    };
}

fn parseInputFields(obj: std.json.ObjectMap) !InputAction {
    const action = getString(obj, "action") orelse return error.InvalidArgument;
    if (std.mem.eql(u8, action, "type")) {
        const text = getString(obj, "text") orelse return error.InvalidArgument;
        if (text.len == 0 or text.len > MAX_TEXT_INPUT_BYTES) return error.InvalidArgument;
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidArgument;
        return .{ .type_text = text };
    }
    if (std.mem.eql(u8, action, "key")) {
        const key = getString(obj, "key") orelse return error.InvalidArgument;
        _ = try parseKeyCombo(key);
        return .{ .key = key };
    }
    if (std.mem.eql(u8, action, "mouse_move")) {
        const x = getI32(obj, "x") orelse return error.InvalidArgument;
        const y = getI32(obj, "y") orelse return error.InvalidArgument;
        if (x < 0 or y < 0 or x > MAX_DISPLAY_DIM or y > MAX_DISPLAY_DIM) {
            return error.InvalidArgument;
        }
        return .{ .mouse_move = .{ .x = x, .y = y } };
    }
    if (std.mem.eql(u8, action, "click")) {
        const x = getI32(obj, "x") orelse return error.InvalidArgument;
        const y = getI32(obj, "y") orelse return error.InvalidArgument;
        if (x < 0 or y < 0 or x > MAX_DISPLAY_DIM or y > MAX_DISPLAY_DIM) {
            return error.InvalidArgument;
        }
        const btn_str = getString(obj, "button") orelse "left";
        const button: MouseButton = if (std.mem.eql(u8, btn_str, "left"))
            .left
        else if (std.mem.eql(u8, btn_str, "right"))
            .right
        else if (std.mem.eql(u8, btn_str, "middle"))
            .middle
        else
            return error.InvalidArgument;
        const count_u64 = (try getOptionalU64(obj, "count")) orelse 1;
        if (count_u64 == 0 or count_u64 > MAX_CLICK_COUNT) return error.InvalidArgument;
        return .{ .click = .{
            .x = x,
            .y = y,
            .button = button,
            .count = @intCast(count_u64),
        } };
    }
    if (std.mem.eql(u8, action, "scroll")) {
        const dx = (try getOptionalI32(obj, "dx")) orelse 0;
        const dy = (try getOptionalI32(obj, "dy")) orelse 0;
        if (dx < -MAX_SCROLL_DELTA or dx > MAX_SCROLL_DELTA or
            dy < -MAX_SCROLL_DELTA or dy > MAX_SCROLL_DELTA)
        {
            return error.InvalidArgument;
        }
        return .{ .scroll = .{ .dx = dx, .dy = dy } };
    }
    return error.InvalidArgument;
}

fn parseDisplaySetFields(obj: std.json.ObjectMap) !DisplaySetRequest {
    const width = getU32(obj, "width") orelse return error.InvalidArgument;
    const height = getU32(obj, "height") orelse return error.InvalidArgument;
    const scale_u64: u64 = if (obj.get("scale")) |val| switch (val) {
        .integer => |n| if (n == 1 or n == 2) @intCast(n) else return error.InvalidArgument,
        else => return error.InvalidArgument,
    } else 1;
    if (width < MIN_DISPLAY_WIDTH or width > MAX_DISPLAY_DIM) return error.InvalidArgument;
    if (height < MIN_DISPLAY_HEIGHT or height > MAX_DISPLAY_DIM) return error.InvalidArgument;
    if (@as(u64, width) * scale_u64 > MAX_DISPLAY_DIM) return error.InvalidArgument;
    if (@as(u64, height) * scale_u64 > MAX_DISPLAY_DIM) return error.InvalidArgument;
    return .{ .width = width, .height = height, .scale = @intCast(scale_u64) };
}

fn isSafePathComponent(value: []const u8) bool {
    if (value.len == 0 or value.len > 128) return false;
    if (std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, "..")) return false;
    if (std.mem.indexOfAny(u8, value, "/\\\x00") != null) return false;
    if (std.mem.indexOf(u8, value, "..") != null) return false;
    return true;
}

fn isSafeDirPath(path: []const u8) bool {
    if (path.len == 0 or path.len > 4096) return false;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
    var iter = std.mem.splitAny(u8, path, "/\\");
    while (iter.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

fn parseSnapshotCreateFields(obj: std.json.ObjectMap) !SnapshotCreateRequest {
    const name = getString(obj, "name") orelse return error.InvalidArgument;
    if (name.len == 0 or name.len > 255 or std.mem.indexOfScalar(u8, name, 0) != null) {
        return error.InvalidArgument;
    }
    const dir = getString(obj, "dir");
    if (dir) |d| {
        if (!isSafeDirPath(d)) return error.InvalidArgument;
    }
    const vm_id = getString(obj, "vm_id");
    if (vm_id) |id| {
        if (!isSafePathComponent(id)) return error.InvalidArgument;
    }
    const snapshot_id = getString(obj, "snapshot_id");
    if (snapshot_id) |id| {
        if (!isSafePathComponent(id)) return error.InvalidArgument;
    }
    return .{
        .name = name,
        .dir = dir,
        .vm_id = vm_id,
        .snapshot_id = snapshot_id,
        .quiesced = getBool(obj, "quiesced") orelse false,
    };
}

pub fn formatErrorResponse(alloc: Allocator, message: []const u8) ![]u8 {
    const json = try std.json.Stringify.valueAlloc(alloc, .{
        .ok = false,
        .@"error" = message,
    }, .{});
    defer alloc.free(json);
    return std.mem.concat(alloc, u8, &.{ json, "\n" });
}

// ---------------------------------------------------------------------------
// Control Socket Client Helpers
// ---------------------------------------------------------------------------

fn roundTripJson(
    alloc: Allocator,
    socket_path: []const u8,
    req: ServerRequest,
    timeout_ms: i32,
) ![]u8 {
    const line = try serializeRequest(alloc, req);
    defer alloc.free(line);

    const fd = try connectUnixSocket(socket_path);
    defer net_compat.socketClose(fd);

    try writeSocketAll(fd, line);
    return readSocketLine(alloc, fd, MAX_IPC_LINE_BYTES, timeout_ms);
}

fn parseResponseRoot(arena: Allocator, response_line: []const u8) !std.json.ObjectMap {
    const parsed = std.json.parseFromSlice(std.json.Value, arena, response_line, .{
        .allocate = .alloc_always,
    }) catch return error.ProtocolError;
    if (parsed.value != .object) return error.ProtocolError;
    const obj = parsed.value.object;
    const ok = getBool(obj, "ok") orelse return error.ProtocolError;
    if (!ok) {
        if (getString(obj, "error")) |msg| log.err("control socket error: {s}", .{msg});
        return error.RemoteError;
    }
    return obj;
}

pub fn queryStatus(alloc: Allocator, socket_path: []const u8) !StatusResponse {
    const raw = try roundTripJson(alloc, socket_path, .status, DEFAULT_SOCKET_TIMEOUT_MS);
    defer alloc.free(raw);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const obj = try parseResponseRoot(arena_state.allocator(), raw);

    return .{
        .running = getBool(obj, "running") orelse false,
        .paused = getBool(obj, "paused") orelse false,
        .qga_connected = getBool(obj, "qga_connected") orelse false,
        .native_agent_ready = getBool(obj, "native_agent_ready") orelse false,
        .guest_ips = try alloc.dupe(u8, getString(obj, "guest_ips") orelse ""),
        .display_width = getU32(obj, "display_width") orelse 0,
        .display_height = getU32(obj, "display_height") orelse 0,
        .scanout_generation = getU64(obj, "scanout_generation") orelse 0,
    };
}

pub fn execCommand(alloc: Allocator, socket_path: []const u8, req: ExecRequest) !ExecResponse {
    if (req.command == null and req.argv.len == 0) return error.InvalidArgument;
    if (req.timeout_ms == 0 or req.timeout_ms > MAX_EXEC_TIMEOUT_MS) return error.InvalidArgument;

    const sock_timeout: i32 = @intCast(@min(
        @as(u64, req.timeout_ms) + 5_000,
        @as(u64, std.math.maxInt(i32)),
    ));
    const raw = try roundTripJson(alloc, socket_path, .{ .exec = req }, sock_timeout);
    defer alloc.free(raw);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const obj = try parseResponseRoot(arena_state.allocator(), raw);

    const exit_code = getI64(obj, "exit_code") orelse return error.ProtocolError;
    const out_b64 = getString(obj, "stdout_b64") orelse "";
    const err_b64 = getString(obj, "stderr_b64") orelse "";
    const via_str = getString(obj, "via") orelse "console";
    const via: ExecVia = if (std.mem.eql(u8, via_str, "qga")) .qga else .console;

    const stdout = try decodeBase64Bounded(alloc, out_b64, MAX_FILE_BYTES);
    errdefer alloc.free(stdout);
    const stderr = try decodeBase64Bounded(alloc, err_b64, MAX_FILE_BYTES);

    return .{
        .exit_code = exit_code,
        .stdout = stdout,
        .stderr = stderr,
        .via = via,
        .out_truncated = getBool(obj, "out_truncated") orelse false,
        .err_truncated = getBool(obj, "err_truncated") orelse false,
    };
}

pub fn fileRead(alloc: Allocator, socket_path: []const u8, req: FileReadRequest) !FileReadResponse {
    try validatePathField(req.guest_path);
    if (req.max_bytes == 0 or req.max_bytes > MAX_FILE_BYTES) return error.InvalidArgument;

    const raw = try roundTripJson(
        alloc,
        socket_path,
        .{ .file_read = req },
        DEFAULT_SOCKET_TIMEOUT_MS,
    );
    defer alloc.free(raw);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const obj = try parseResponseRoot(arena_state.allocator(), raw);

    const data_b64 = getString(obj, "data_b64") orelse "";
    const bytes = try decodeBase64Bounded(alloc, data_b64, MAX_FILE_BYTES);
    return .{
        .bytes = bytes,
        .truncated = getBool(obj, "truncated") orelse false,
    };
}

pub fn fileWrite(
    alloc: Allocator,
    socket_path: []const u8,
    req: FileWriteRequest,
) !FileWriteResponse {
    try validatePathField(req.guest_path);
    if (req.host_source_path) |src| try validatePathField(src);
    if (req.bytes.len > MAX_FILE_BYTES) return error.PayloadTooLarge;

    const mutable_copy = try alloc.dupe(u8, req.bytes);
    defer alloc.free(mutable_copy);
    const raw = try roundTripJson(alloc, socket_path, .{
        .file_write = .{
            .guest_path = req.guest_path,
            .bytes = mutable_copy,
            .host_source_path = req.host_source_path,
        },
    }, DEFAULT_SOCKET_TIMEOUT_MS);
    defer alloc.free(raw);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const obj = try parseResponseRoot(arena_state.allocator(), raw);

    const via_str = getString(obj, "via") orelse "qga";
    return .{
        .bytes_written = @intCast(getU64(obj, "bytes_written") orelse 0),
        .via = if (std.mem.eql(u8, via_str, "native_inbox")) .native_inbox else .qga,
    };
}

pub fn screenshot(
    alloc: Allocator,
    socket_path: []const u8,
    req: ScreenshotRequest,
) !ScreenshotResponse {
    if (req.region) |r| {
        if (r.width == 0 or r.height == 0 or r.width > MAX_DISPLAY_DIM or r.height > MAX_DISPLAY_DIM) {
            return error.InvalidRegion;
        }
    }
    if (req.max_width) |mw| {
        if (mw < 16 or mw > MAX_DISPLAY_DIM) return error.InvalidArgument;
    }
    if (req.output_path) |p| try validatePathField(p);

    const raw = try roundTripJson(
        alloc,
        socket_path,
        .{ .screenshot = req },
        DEFAULT_SOCKET_TIMEOUT_MS,
    );
    defer alloc.free(raw);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const obj = try parseResponseRoot(arena_state.allocator(), raw);

    const changed = getBool(obj, "changed") orelse true;
    const generation = getU64(obj, "generation") orelse 0;
    const width = getU32(obj, "width") orelse 0;
    const height = getU32(obj, "height") orelse 0;
    const png_b64 = getString(obj, "png_b64") orelse "";
    const png_bytes = if (changed and png_b64.len > 0)
        try decodeBase64Bounded(alloc, png_b64, MAX_SCREENSHOT_PNG_BYTES)
    else
        try alloc.alloc(u8, 0);
    errdefer alloc.free(png_bytes);
    if (changed and req.output_path == null and png_bytes.len == 0) {
        return error.ProtocolError;
    }
    const resp_bytes: usize = if (getU64(obj, "bytes")) |b|
        @intCast(@min(b, std.math.maxInt(usize)))
    else
        png_bytes.len;

    const out_path: ?[]u8 = if (getString(obj, "output_path")) |p|
        try alloc.dupe(u8, p)
    else
        null;

    return .{
        .changed = changed,
        .generation = generation,
        .width = width,
        .height = height,
        .png_bytes = png_bytes,
        .bytes = resp_bytes,
        .output_path = out_path,
    };
}

pub fn inputTimeoutMs(action: InputAction) i32 {
    return switch (action) {
        .type_text => |text| blk: {
            // Scale above worst-case key dwell (4ms/char) plus scheduler margin so
            // max-length (4096B) typing never spuriously times out.
            const scaled: u64 = @as(u64, DEFAULT_SOCKET_TIMEOUT_MS) + @as(u64, text.len) * 10;
            break :blk @intCast(@min(scaled, @as(u64, std.math.maxInt(i32))));
        },
        else => DEFAULT_SOCKET_TIMEOUT_MS,
    };
}

pub fn sendInput(alloc: Allocator, socket_path: []const u8, action: InputAction) !void {
    switch (action) {
        .type_text => |text| {
            if (text.len == 0 or text.len > MAX_TEXT_INPUT_BYTES) return error.InvalidArgument;
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidArgument;
        },
        .key => |k| _ = try parseKeyCombo(k),
        .mouse_move => |m| {
            if (m.x < 0 or m.y < 0 or m.x > MAX_DISPLAY_DIM or m.y > MAX_DISPLAY_DIM) {
                return error.InvalidArgument;
            }
        },
        .click => |c| {
            if (c.x < 0 or c.y < 0 or c.x > MAX_DISPLAY_DIM or c.y > MAX_DISPLAY_DIM) {
                return error.InvalidArgument;
            }
            if (c.count == 0 or c.count > MAX_CLICK_COUNT) return error.InvalidArgument;
        },
        .scroll => |s| {
            if (s.dx < -MAX_SCROLL_DELTA or s.dx > MAX_SCROLL_DELTA or
                s.dy < -MAX_SCROLL_DELTA or s.dy > MAX_SCROLL_DELTA)
            {
                return error.InvalidArgument;
            }
        },
    }

    const raw = try roundTripJson(alloc, socket_path, .{ .input = action }, inputTimeoutMs(action));
    defer alloc.free(raw);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    _ = try parseResponseRoot(arena_state.allocator(), raw);
}

pub fn displaySet(
    alloc: Allocator,
    socket_path: []const u8,
    req: DisplaySetRequest,
) !DisplaySetResponse {
    if (req.width < MIN_DISPLAY_WIDTH or req.width > MAX_DISPLAY_DIM) return error.InvalidArgument;
    if (req.height < MIN_DISPLAY_HEIGHT or req.height > MAX_DISPLAY_DIM) return error.InvalidArgument;
    if (req.scale != 1 and req.scale != 2) return error.InvalidArgument;
    if (@as(u64, req.width) * req.scale > MAX_DISPLAY_DIM) return error.InvalidArgument;
    if (@as(u64, req.height) * req.scale > MAX_DISPLAY_DIM) return error.InvalidArgument;

    const raw = try roundTripJson(
        alloc,
        socket_path,
        .{ .display_set = req },
        DEFAULT_SOCKET_TIMEOUT_MS,
    );
    defer alloc.free(raw);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const obj = try parseResponseRoot(arena_state.allocator(), raw);

    const resp_scale: u8 = if (obj.get("scale")) |val| switch (val) {
        .integer => |n| blk: {
            const s = std.math.cast(u8, n) orelse return error.ProtocolError;
            if (s != 1 and s != 2) return error.ProtocolError;
            break :blk s;
        },
        else => return error.ProtocolError,
    } else req.scale;

    return .{
        .width = getU32(obj, "width") orelse req.width,
        .height = getU32(obj, "height") orelse req.height,
        .scale = resp_scale,
    };
}

pub fn snapshotCreate(
    alloc: Allocator,
    socket_path: []const u8,
    req: SnapshotCreateRequest,
) !SnapshotCreateResponse {
    if (req.name.len == 0 or req.name.len > 255 or std.mem.indexOfScalar(u8, req.name, 0) != null) {
        return error.InvalidArgument;
    }
    if (req.dir) |d| {
        if (!isSafeDirPath(d)) return error.InvalidArgument;
    }
    if (req.vm_id) |id| {
        if (!isSafePathComponent(id)) return error.InvalidArgument;
    }
    if (req.snapshot_id) |id| {
        if (!isSafePathComponent(id)) return error.InvalidArgument;
    }

    const raw = try roundTripJson(alloc, socket_path, .{ .snapshot_create = req }, 120_000);
    defer alloc.free(raw);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const obj = try parseResponseRoot(arena_state.allocator(), raw);

    const id = try alloc.dupe(u8, getString(obj, "id") orelse return error.ProtocolError);
    errdefer alloc.free(id);
    const vm_id = try alloc.dupe(u8, getString(obj, "vm_id") orelse "");
    errdefer alloc.free(vm_id);
    const name = try alloc.dupe(u8, getString(obj, "name") orelse req.name);
    errdefer alloc.free(name);
    const created_at = try alloc.dupe(u8, getString(obj, "created_at") orelse "");
    errdefer alloc.free(created_at);
    const dir = try alloc.dupe(u8, getString(obj, "dir") orelse "");

    return .{
        .id = id,
        .vm_id = vm_id,
        .name = name,
        .created_at = created_at,
        .quiesced = getBool(obj, "quiesced") orelse req.quiesced,
        .size_bytes = getU64(obj, "size_bytes") orelse 0,
        .dir = dir,
    };
}

pub fn stopVm(alloc: Allocator, socket_path: []const u8, force: bool) !void {
    const raw = try roundTripJson(
        alloc,
        socket_path,
        .{ .stop = .{ .force = force } },
        DEFAULT_SOCKET_TIMEOUT_MS,
    );
    defer alloc.free(raw);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    _ = try parseResponseRoot(arena_state.allocator(), raw);
}

pub fn pauseVm(alloc: Allocator, socket_path: []const u8) !void {
    const raw = try roundTripJson(alloc, socket_path, .pause, DEFAULT_SOCKET_TIMEOUT_MS);
    defer alloc.free(raw);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    _ = try parseResponseRoot(arena_state.allocator(), raw);
}

pub fn resumeVm(alloc: Allocator, socket_path: []const u8) !void {
    const raw = try roundTripJson(alloc, socket_path, .@"resume", DEFAULT_SOCKET_TIMEOUT_MS);
    defer alloc.free(raw);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    _ = try parseResponseRoot(arena_state.allocator(), raw);
}

// ---------------------------------------------------------------------------
// Keymap & Key Combo Parsing (evdev Linux keycodes)
// ---------------------------------------------------------------------------

pub const KeyCombo = struct {
    modifiers: [4]u16 = .{ 0, 0, 0, 0 },
    modifier_count: u8 = 0,
    key: u16,

    pub fn modifierSlice(self: *const KeyCombo) []const u16 {
        return self.modifiers[0..self.modifier_count];
    }
};

/// Parse a key or chord such as "Return", "Tab", "Escape", "Ctrl+C",
/// "Cmd+Shift+V", or "Alt+F4" into evdev keycodes.
pub fn parseKeyCombo(spec: []const u8) error{InvalidKey}!KeyCombo {
    if (spec.len == 0 or spec.len > 64) return error.InvalidKey;
    var mods: [4]u16 = .{ 0, 0, 0, 0 };
    var mod_count: u8 = 0;

    // Handle literal '+' as the key (e.g. "Ctrl++" or "+").
    var remaining = spec;
    var final_token: []const u8 = spec;
    while (std.mem.indexOfScalar(u8, remaining, '+')) |plus| {
        if (plus == 0 and remaining.len == 1) {
            final_token = "+";
            break;
        }
        const prefix = remaining[0..plus];
        const rest = remaining[plus + 1 ..];
        if (rest.len == 0) return error.InvalidKey;
        const mod_code = modifierEvdev(prefix) orelse return error.InvalidKey;
        if (mod_count >= mods.len) return error.InvalidKey;
        mods[mod_count] = mod_code;
        mod_count += 1;
        remaining = rest;
        final_token = rest;
        if (std.mem.eql(u8, rest, "+")) break;
    }

    const key = namedKeyEvdev(final_token) orelse blk: {
        if (final_token.len == 1) {
            const ch = final_token[0];
            if (std.ascii.isUpper(ch)) {
                break :blk KittyInput.evdevForCodepoint(std.ascii.toLower(ch));
            }
            if (shiftedBaseChar(ch)) |base| {
                if (mod_count < mods.len and !containsCode(mods[0..mod_count], 42)) {
                    mods[mod_count] = 42; // KEY_LEFTSHIFT
                    mod_count += 1;
                }
                break :blk KittyInput.evdevForCodepoint(base);
            }
            break :blk KittyInput.evdevForCodepoint(ch);
        }
        break :blk 0;
    };
    if (key == 0) return error.InvalidKey;
    return .{ .modifiers = mods, .modifier_count = mod_count, .key = key };
}

fn containsCode(slice: []const u16, code: u16) bool {
    for (slice) |c| {
        if (c == code) return true;
    }
    return false;
}

pub fn shiftedBaseChar(ch: u8) ?u8 {
    if (std.mem.indexOfScalar(u8, "!@#$%^&*()", ch)) |idx| return "1234567890"[idx];
    if (std.mem.indexOfScalar(u8, "_+:\"<>?{}|~", ch)) |idx| return "-=;',./[]\\`"[idx];
    return null;
}

fn modifierEvdev(name: []const u8) ?u16 {
    if (std.ascii.eqlIgnoreCase(name, "ctrl") or std.ascii.eqlIgnoreCase(name, "control")) return 29;
    if (std.ascii.eqlIgnoreCase(name, "shift")) return 42;
    if (std.ascii.eqlIgnoreCase(name, "alt") or std.ascii.eqlIgnoreCase(name, "option")) return 56;
    if (std.ascii.eqlIgnoreCase(name, "cmd") or std.ascii.eqlIgnoreCase(name, "command") or
        std.ascii.eqlIgnoreCase(name, "super") or std.ascii.eqlIgnoreCase(name, "meta") or
        std.ascii.eqlIgnoreCase(name, "win")) return 125;
    return null;
}

fn namedKeyEvdev(name: []const u8) ?u16 {
    const Entry = struct { []const u8, u16 };
    const table = [_]Entry{
        .{ "escape", 1 },  .{ "esc", 1 },          .{ "backspace", 14 },
        .{ "tab", 15 },    .{ "return", 28 },      .{ "enter", 28 },
        .{ "space", 57 },  .{ "capslock", 58 },    .{ "f1", 59 },
        .{ "f2", 60 },     .{ "f3", 61 },          .{ "f4", 62 },
        .{ "f5", 63 },     .{ "f6", 64 },          .{ "f7", 65 },
        .{ "f8", 66 },     .{ "f9", 67 },          .{ "f10", 68 },
        .{ "f11", 87 },    .{ "f12", 88 },         .{ "home", 102 },
        .{ "up", 103 },    .{ "arrowup", 103 },    .{ "pageup", 104 },
        .{ "pgup", 104 },  .{ "left", 105 },       .{ "arrowleft", 105 },
        .{ "right", 106 }, .{ "arrowright", 106 }, .{ "end", 107 },
        .{ "down", 108 },  .{ "arrowdown", 108 },  .{ "pagedown", 109 },
        .{ "pgdn", 109 },  .{ "insert", 110 },     .{ "delete", 111 },
        .{ "del", 111 },   .{ "ctrl", 29 },        .{ "shift", 42 },
        .{ "alt", 56 },    .{ "cmd", 125 },        .{ "super", 125 },
        .{ "meta", 125 },
    };
    for (table) |entry| {
        if (std.ascii.eqlIgnoreCase(name, entry[0])) return entry[1];
    }
    return null;
}

// ---------------------------------------------------------------------------
// Pure-Zig PNG Encoder, Scanout Cropping, Downscaling & Coordinate Grid
// ---------------------------------------------------------------------------

pub const ScanoutInput = struct {
    /// BGRA8888 pixel buffer.
    data: []const u8,
    width: u32,
    height: u32,
    src_x: u32 = 0,
    src_y: u32 = 0,
    full_width: u32,
    full_height: u32,
    generation: u64,
};

pub const EncodedPng = struct {
    width: u32,
    height: u32,
    generation: u64,
    bytes: []u8,
};

/// Convert a BGRA scanout (with optional crop, downscale, and labeled
/// coordinate grid overlay) into a valid zlib-compressed RGB PNG.
pub fn captureScanoutPng(
    alloc: Allocator,
    scan: ScanoutInput,
    req: ScreenshotRequest,
) !EncodedPng {
    if (scan.width == 0 or scan.height == 0 or scan.full_width == 0 or scan.full_height == 0) {
        return error.ScanoutUnavailable;
    }
    if (scan.width > MAX_DISPLAY_DIM or scan.height > MAX_DISPLAY_DIM or
        scan.full_width > MAX_DISPLAY_DIM or scan.full_height > MAX_DISPLAY_DIM)
    {
        return error.InvalidRegion;
    }
    const full_pixels = std.math.mul(u64, scan.full_width, scan.full_height) catch
        return error.InvalidRegion;
    const req_bytes = std.math.mul(u64, full_pixels, 4) catch return error.InvalidRegion;
    if (scan.data.len < req_bytes) return error.ScanoutUnavailable;
    if (@as(u64, scan.src_x) + @as(u64, scan.width) > scan.full_width or
        @as(u64, scan.src_y) + @as(u64, scan.height) > scan.full_height)
    {
        return error.InvalidRegion;
    }

    const crop: Region = if (req.region) |r| blk: {
        if (r.width == 0 or r.height == 0) return error.InvalidRegion;
        if (@as(u64, r.x) + @as(u64, r.width) > scan.width or
            @as(u64, r.y) + @as(u64, r.height) > scan.height)
        {
            return error.InvalidRegion;
        }
        break :blk r;
    } else .{ .x = 0, .y = 0, .width = scan.width, .height = scan.height };

    var dst_w: u32 = crop.width;
    var dst_h: u32 = crop.height;
    if (req.max_width) |mw| {
        if (mw < 16 or mw > MAX_DISPLAY_DIM) return error.InvalidArgument;
        if (dst_w > mw) {
            dst_h = @max(@as(u32, 1), @as(u32, @intCast(
                (@as(u64, crop.height) * @as(u64, mw) + @as(u64, crop.width) / 2) /
                    @as(u64, crop.width),
            )));
            dst_w = mw;
        }
    }
    if (@as(u64, dst_w) * @as(u64, dst_h) > MAX_SCREENSHOT_PIXELS) {
        return error.InvalidRegion;
    }

    const rgb = try alloc.alloc(u8, @as(usize, dst_w) * @as(usize, dst_h) * 3);
    defer alloc.free(rgb);
    extractAndScaleRgb(scan, crop, rgb, dst_w, dst_h);

    if (req.grid) {
        const step = std.math.clamp(req.grid_step, 20, 500);
        drawCoordinateGrid(rgb, dst_w, dst_h, crop, step);
    }

    const png = try encodeRgbPng(alloc, rgb, dst_w, dst_h);
    return .{
        .width = dst_w,
        .height = dst_h,
        .generation = scan.generation,
        .bytes = png,
    };
}

fn extractAndScaleRgb(
    scan: ScanoutInput,
    crop: Region,
    dst: []u8,
    dst_w: u32,
    dst_h: u32,
) void {
    const stride = @as(usize, scan.full_width) * 4;
    for (0..dst_h) |dy| {
        const sy_rel: usize = if (dst_h == crop.height)
            dy
        else
            @intCast((@as(u64, dy) * @as(u64, crop.height)) / @as(u64, dst_h));
        const src_row = (@as(usize, scan.src_y) + @as(usize, crop.y) + sy_rel) * stride;
        const dst_row = dy * @as(usize, dst_w) * 3;
        for (0..dst_w) |dx| {
            const sx_rel: usize = if (dst_w == crop.width)
                dx
            else
                @intCast((@as(u64, dx) * @as(u64, crop.width)) / @as(u64, dst_w));
            const src_off = src_row + (@as(usize, scan.src_x) + @as(usize, crop.x) + sx_rel) * 4;
            const dst_off = dst_row + dx * 3;
            // BGRA -> RGB
            dst[dst_off + 0] = scan.data[src_off + 2];
            dst[dst_off + 1] = scan.data[src_off + 1];
            dst[dst_off + 2] = scan.data[src_off + 0];
        }
    }
}

/// Draw crisp translucent grid lines and numeric coordinate labels (in guest
/// display coordinates) onto an RGB image buffer.
fn drawCoordinateGrid(
    rgb: []u8,
    width: u32,
    height: u32,
    crop: Region,
    step: u32,
) void {
    // Vertical grid lines aligned to guest coordinates.
    const first_gx = ((crop.x + step - 1) / step) * step;
    var gx: u32 = first_gx;
    while (gx < crop.x + crop.width) : (gx += step) {
        const ix: u32 = @intCast((@as(u64, gx - crop.x) * @as(u64, width)) / @as(u64, crop.width));
        if (ix >= width) break;
        for (0..height) |iy| {
            blendPixel(rgb, width, ix, @intCast(iy), 0, 210, 255, 110);
        }
        var label_buf: [12]u8 = undefined;
        const label = std.fmt.bufPrint(&label_buf, "{d}", .{gx}) catch continue;
        drawLabel(rgb, width, height, ix + 2, 2, label);
    }

    // Horizontal grid lines aligned to guest coordinates.
    const first_gy = ((crop.y + step - 1) / step) * step;
    var gy: u32 = first_gy;
    while (gy < crop.y + crop.height) : (gy += step) {
        const iy: u32 = @intCast((@as(u64, gy - crop.y) * @as(u64, height)) / @as(u64, crop.height));
        if (iy >= height) break;
        for (0..width) |ix| {
            blendPixel(rgb, width, @intCast(ix), iy, 0, 210, 255, 110);
        }
        var label_buf: [12]u8 = undefined;
        const label = std.fmt.bufPrint(&label_buf, "{d}", .{gy}) catch continue;
        drawLabel(rgb, width, height, 2, iy + 2, label);
    }
}

fn blendPixel(rgb: []u8, width: u32, x: u32, y: u32, r: u8, g: u8, b: u8, alpha: u8) void {
    const off = (@as(usize, y) * @as(usize, width) + @as(usize, x)) * 3;
    const inv: u16 = 255 - alpha;
    rgb[off + 0] = @intCast((@as(u16, r) * alpha + @as(u16, rgb[off + 0]) * inv) / 255);
    rgb[off + 1] = @intCast((@as(u16, g) * alpha + @as(u16, rgb[off + 1]) * inv) / 255);
    rgb[off + 2] = @intCast((@as(u16, b) * alpha + @as(u16, rgb[off + 2]) * inv) / 255);
}

/// 3x5 bitmap font for digits '0'..'9'. Each digit is 5 rows of 3-bit masks.
const digit_glyphs = [10][5]u3{
    .{ 0b111, 0b101, 0b101, 0b101, 0b111 }, // 0
    .{ 0b010, 0b110, 0b010, 0b010, 0b111 }, // 1
    .{ 0b111, 0b001, 0b111, 0b100, 0b111 }, // 2
    .{ 0b111, 0b001, 0b111, 0b001, 0b111 }, // 3
    .{ 0b101, 0b101, 0b111, 0b001, 0b001 }, // 4
    .{ 0b111, 0b100, 0b111, 0b001, 0b111 }, // 5
    .{ 0b111, 0b100, 0b111, 0b101, 0b111 }, // 6
    .{ 0b111, 0b001, 0b001, 0b010, 0b010 }, // 7
    .{ 0b111, 0b101, 0b111, 0b101, 0b111 }, // 8
    .{ 0b111, 0b101, 0b111, 0b001, 0b111 }, // 9
};

fn drawLabel(rgb: []u8, width: u32, height: u32, x0: u32, y0: u32, text: []const u8) void {
    const box_w: u32 = @intCast(text.len * 4 + 1);
    const box_h: u32 = 7;
    if (x0 >= width or y0 >= height) return;

    const bx_end = @min(x0 + box_w, width);
    const by_end = @min(y0 + box_h, height);
    for (y0..by_end) |py| {
        for (x0..bx_end) |px| {
            blendPixel(rgb, width, @intCast(px), @intCast(py), 12, 16, 24, 195);
        }
    }

    var cursor_x = x0 + 1;
    for (text) |ch| {
        if (ch >= '0' and ch <= '9') {
            const glyph = digit_glyphs[ch - '0'];
            for (0..5) |row| {
                const py = y0 + 1 + @as(u32, @intCast(row));
                if (py >= height) break;
                for (0..3) |col| {
                    const px = cursor_x + @as(u32, @intCast(col));
                    if (px >= width) break;
                    const bit: u3 = @as(u3, 1) << @intCast(2 - col);
                    if ((glyph[row] & bit) != 0) {
                        const off = (@as(usize, py) * @as(usize, width) + @as(usize, px)) * 3;
                        rgb[off + 0] = 255;
                        rgb[off + 1] = 255;
                        rgb[off + 2] = 255;
                    }
                }
            }
        }
        cursor_x += 4;
    }
}

/// Encode a packed RGB888 buffer into a valid PNG (signature, IHDR, zlib IDAT, IEND).
pub fn encodeRgbPng(alloc: Allocator, rgb: []const u8, width: u32, height: u32) ![]u8 {
    if (width == 0 or height == 0) return error.InvalidRegion;
    const row_bytes = @as(usize, width) * 3;
    if (rgb.len != row_bytes * @as(usize, height)) return error.InvalidRegion;

    // Compress scanlines (filter byte 0 + RGB row) into a zlib stream.
    var compressed: std.Io.Writer.Allocating = .init(alloc);
    defer compressed.deinit();
    try compressed.ensureUnusedCapacity(4096);

    const flate_buffer = try alloc.alloc(u8, std.compress.flate.max_window_len * 2);
    defer alloc.free(flate_buffer);

    var compressor = try std.compress.flate.Compress.init(
        &compressed.writer,
        flate_buffer,
        .zlib,
        .fastest,
    );
    const filter_none = [_]u8{0};
    for (0..height) |y| {
        try compressor.writer.writeAll(&filter_none);
        try compressor.writer.writeAll(rgb[y * row_bytes ..][0..row_bytes]);
    }
    try compressor.finish();
    const idat_payload = compressed.written();

    var png: std.ArrayListUnmanaged(u8) = .empty;
    errdefer png.deinit(alloc);
    try png.ensureTotalCapacity(alloc, 8 + 25 + idat_payload.len + 12 + 12);

    // 8-byte PNG signature
    try png.appendSlice(alloc, &.{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' });

    // IHDR: 13 bytes (width, height, bit_depth=8, color_type=2 RGB, comp=0, filter=0, interlace=0)
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8;
    ihdr[9] = 2;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try appendPngChunk(alloc, &png, "IHDR", &ihdr);
    try appendPngChunk(alloc, &png, "IDAT", idat_payload);
    try appendPngChunk(alloc, &png, "IEND", &.{});

    return png.toOwnedSlice(alloc);
}

fn appendPngChunk(
    alloc: Allocator,
    out: *std.ArrayListUnmanaged(u8),
    chunk_type: *const [4]u8,
    payload: []const u8,
) !void {
    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, @intCast(payload.len), .big);
    try out.appendSlice(alloc, &len_be);
    try out.appendSlice(alloc, chunk_type);
    try out.appendSlice(alloc, payload);

    var crc = std.hash.Crc32.init();
    crc.update(chunk_type);
    crc.update(payload);
    var crc_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_be, crc.final(), .big);
    try out.appendSlice(alloc, &crc_be);
}

// ---------------------------------------------------------------------------
// Managed Snapshot Metadata Helpers (GUI VMSnapshotRecord Compatible)
// ---------------------------------------------------------------------------

/// Write `snapshot.json` compatible with macOS GUI's `VMSnapshotRecord`.
pub fn writeSnapshotJson(alloc: Allocator, snapshot_dir: []const u8, meta: SnapshotMeta) !void {
    // Strip "app:" / "cli:" prefixes if present so Swift UUID decoding works cleanly.
    const clean_vm_id = if (std.mem.startsWith(u8, meta.vm_id, "app:"))
        meta.vm_id[4..]
    else if (std.mem.startsWith(u8, meta.vm_id, "cli:"))
        meta.vm_id[4..]
    else
        meta.vm_id;

    const Record = struct {
        id: []const u8,
        vmID: []const u8,
        name: []const u8,
        createdAt: []const u8,
        quiesced: bool,
        sizeBytes: i64,
    };
    const json = try std.json.Stringify.valueAlloc(alloc, Record{
        .id = meta.id,
        .vmID = clean_vm_id,
        .name = meta.name,
        .createdAt = meta.created_at,
        .quiesced = meta.quiesced,
        .sizeBytes = @intCast(@min(meta.size_bytes, @as(u64, std.math.maxInt(i64)))),
    }, .{ .whitespace = .indent_2 });
    defer alloc.free(json);

    const tmp_path = try std.fs.path.join(alloc, &.{ snapshot_dir, "snapshot.json.tmp" });
    defer alloc.free(tmp_path);
    const final_path = try std.fs.path.join(alloc, &.{ snapshot_dir, "snapshot.json" });
    defer alloc.free(final_path);

    const io = global.io();
    const file = try std.Io.Dir.cwd().createFile(io, tmp_path, .{});
    errdefer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
    {
        defer file.close(io);
        try file.writePositionalAll(io, json, 0);
        try file.writePositionalAll(io, "\n", json.len);
        try file.sync(io);
    }
    const cwd = std.Io.Dir.cwd();
    try cwd.rename(tmp_path, cwd, final_path, io);
}

pub fn generateUuidV4(buf: *[36]u8) []const u8 {
    var bytes: [16]u8 = undefined;
    global.io().random(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = "0123456789ABCDEF";
    var out_idx: usize = 0;
    for (bytes, 0..) |b, i| {
        if (i == 4 or i == 6 or i == 8 or i == 10) {
            buf[out_idx] = '-';
            out_idx += 1;
        }
        buf[out_idx] = hex[b >> 4];
        buf[out_idx + 1] = hex[b & 0x0f];
        out_idx += 2;
    }
    return buf[0..36];
}

pub fn formatIso8601Now(buf: *[20]u8) []const u8 {
    const ns = std.Io.Clock.real.now(global.io()).nanoseconds;
    const secs_i64: i64 = @intCast(@divFloor(ns, std.time.ns_per_s));
    const epoch_secs: u64 = if (secs_i64 < 0) 0 else @intCast(secs_i64);
    const es = std.time.epoch.EpochSeconds{ .secs = epoch_secs };
    const day_secs = es.getDaySeconds();
    const year_day = es.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
    }) catch unreachable;
}

pub fn directorySizeBytes(alloc: Allocator, dir_path: []const u8) u64 {
    const io = global.io();
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var total: u64 = 0;
    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        const child = std.fs.path.join(alloc, &.{ dir_path, entry.name }) catch continue;
        defer alloc.free(child);
        if (entry.kind == .file) {
            const st = std.Io.Dir.cwd().statFile(io, child, .{}) catch continue;
            total +|= st.size;
        }
    }
    return total;
}

// ---------------------------------------------------------------------------
// Internal JSON / Base64 / Process Helpers
// ---------------------------------------------------------------------------

pub fn encodeBase64Alloc(alloc: Allocator, data: []const u8) ![]u8 {
    const len = std.base64.standard.Encoder.calcSize(data.len);
    const out = try alloc.alloc(u8, len);
    _ = std.base64.standard.Encoder.encode(out, data);
    return out;
}

pub fn decodeBase64Bounded(alloc: Allocator, encoded: []const u8, max_bytes: usize) ![]u8 {
    if (encoded.len == 0) return alloc.alloc(u8, 0);
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(encoded) catch return error.ProtocolError;
    if (size > max_bytes) return error.PayloadTooLarge;
    const out = try alloc.alloc(u8, size);
    errdefer alloc.free(out);
    decoder.decode(out, encoded) catch return error.ProtocolError;
    return out;
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return if (val == .string) val.string else null;
}

fn getBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const val = obj.get(key) orelse return null;
    return if (val == .bool) val.bool else null;
}

fn getU64(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const val = obj.get(key) orelse return null;
    if (val != .integer or val.integer < 0) return null;
    return @intCast(val.integer);
}

fn getU32(obj: std.json.ObjectMap, key: []const u8) ?u32 {
    const v = getU64(obj, key) orelse return null;
    if (v > std.math.maxInt(u32)) return null;
    return @intCast(v);
}

fn getOptionalU64(obj: std.json.ObjectMap, key: []const u8) error{InvalidArgument}!?u64 {
    const val = obj.get(key) orelse return null;
    if (val == .null) return null;
    if (val != .integer or val.integer < 0) return error.InvalidArgument;
    return @intCast(val.integer);
}

fn getOptionalU32(obj: std.json.ObjectMap, key: []const u8) error{InvalidArgument}!?u32 {
    const v = (try getOptionalU64(obj, key)) orelse return null;
    if (v > std.math.maxInt(u32)) return error.InvalidArgument;
    return @intCast(v);
}

fn getI64(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const val = obj.get(key) orelse return null;
    return if (val == .integer) val.integer else null;
}

fn getI32(obj: std.json.ObjectMap, key: []const u8) ?i32 {
    const v = getI64(obj, key) orelse return null;
    if (v < std.math.minInt(i32) or v > std.math.maxInt(i32)) return null;
    return @intCast(v);
}

fn getOptionalI32(obj: std.json.ObjectMap, key: []const u8) error{InvalidArgument}!?i32 {
    const val = obj.get(key) orelse return null;
    if (val == .null) return null;
    if (val != .integer) return error.InvalidArgument;
    if (val.integer < std.math.minInt(i32) or val.integer > std.math.maxInt(i32)) {
        return error.InvalidArgument;
    }
    return @intCast(val.integer);
}

fn getStringSlice(arena: Allocator, obj: std.json.ObjectMap, key: []const u8) ![]const []const u8 {
    const val = obj.get(key) orelse return &.{};
    if (val == .null) return &.{};
    if (val != .array) return error.InvalidArgument;
    if (val.array.items.len > 256) return error.InvalidArgument;
    const out = try arena.alloc([]const u8, val.array.items.len);
    for (val.array.items, 0..) |item, i| {
        if (item != .string) return error.InvalidArgument;
        out[i] = item.string;
    }
    return out;
}

fn writeJsonLine(arena: Allocator, value: anytype) !void {
    const text = try std.json.Stringify.valueAlloc(arena, value, .{});
    const line = try std.mem.concat(arena, u8, &.{ text, "\n" });
    _ = std.c.write(std.posix.STDOUT_FILENO, line.ptr, line.len);
}

/// Permission to signal is separate from process existence. Treat EPERM as a
/// live runner so a restricted client cannot start a second VM over its socket.
fn processExists(pid: std.c.pid_t) bool {
    return probeMeansAlive(kill(pid, 0), std.c.errno(@as(c_int, -1)));
}

fn probeMeansAlive(result: c_int, err: std.c.E) bool {
    return result == 0 or err == .PERM;
}

fn notRunning(name: []const u8) error{NotRunning} {
    log.err("{s}: no detached runner (start one with bobrvm up --detach)", .{name});
    return error.NotRunning;
}

fn readPid(arena: Allocator, path: []const u8) ?std.c.pid_t {
    const io = global.io();
    const file = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only }) catch return null;
    defer file.close(io);
    var buf: [32]u8 = undefined;
    const n = file.readPositionalAll(io, &buf, 0) catch return null;
    _ = arena;
    const text = std.mem.trim(u8, buf[0..n], " \n\t");
    return std.fmt.parseInt(std.c.pid_t, text, 10) catch null;
}

fn waitForExit(pid: std.c.pid_t, timeout_ms: u32) !void {
    var waited_ms: u32 = 0;
    while (processExists(pid)) {
        if (waited_ms >= timeout_ms) return error.Timeout;
        std.Io.Clock.Duration.sleep(.{
            .raw = .{ .nanoseconds = 50 * std.time.ns_per_ms },
            .clock = .awake,
        }, global.io()) catch {};
        waited_ms += 50;
    }
}

fn deleteFile(path: []const u8) void {
    std.Io.Dir.deleteFileAbsolute(global.io(), path) catch {};
}

fn deleteWarmState(path: []const u8) !void {
    std.Io.Dir.deleteFileAbsolute(global.io(), path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn fileInode(path: []const u8) ?std.Io.File.INode {
    const stat = std.Io.Dir.cwd().statFile(global.io(), path, .{}) catch return null;
    return stat.inode;
}

fn print(arena: Allocator, comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(arena, fmt, args) catch return;
    _ = std.c.write(std.posix.STDOUT_FILENO, text.ptr, text.len);
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "process probe treats permission denial as alive" {
    try testing.expect(probeMeansAlive(0, .SUCCESS));
    try testing.expect(probeMeansAlive(-1, .PERM));
    try testing.expect(!probeMeansAlive(-1, .SRCH));
}

test "ctl: socketPathInDir is injective across unsanitized ids and per-UID fallback" {
    const a = try socketPathInDir(testing.allocator, "/tmp/run", "cli:myvm");
    defer testing.allocator.free(a);
    const b = try socketPathInDir(testing.allocator, "/tmp/run", "cli-myvm");
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("/tmp/run/cli-myvm.sock", b);
    try testing.expect(!std.mem.eql(u8, a, b));
    try testing.expect(std.mem.startsWith(u8, a, "/tmp/run/cli-myvm~"));
    try testing.expect(std.mem.endsWith(u8, a, ".sock"));

    const sp = try socketPathInDir(testing.allocator, "/tmp/run", "my vm");
    defer testing.allocator.free(sp);
    const us = try socketPathInDir(testing.allocator, "/tmp/run", "my_vm");
    defer testing.allocator.free(us);
    try testing.expect(!std.mem.eql(u8, sp, us));

    const long_id: [120]u8 = @splat('x');
    const hashed = try socketPathInDir(testing.allocator, "/tmp/run", &long_id);
    defer testing.allocator.free(hashed);
    try testing.expect(hashed.len < 100);
    try testing.expect(std.mem.endsWith(u8, hashed, ".sock"));

    // Long run_dir (>= 100 bytes) falls back to per-UID dir and hashes run_dir + id.
    const long_dir_a = "/Users/" ++ (&@as([100]u8, @splat('a'))) ++ "/.config/bobrvm/run";
    const long_dir_b = "/Users/" ++ (&@as([100]u8, @splat('b'))) ++ "/.config/bobrvm/run";
    const fb_a = try socketPathInDir(testing.allocator, long_dir_a, "dev");
    defer testing.allocator.free(fb_a);
    const fb_b = try socketPathInDir(testing.allocator, long_dir_b, "dev");
    defer testing.allocator.free(fb_b);
    var prefix_buf: [64]u8 = undefined;
    const expected_prefix = try std.fmt.bufPrint(&prefix_buf, "/tmp/bobrvm-{d}/bobrvm-", .{
        std.c.geteuid(),
    });
    try testing.expect(std.mem.startsWith(u8, fb_a, expected_prefix));
    try testing.expect(std.mem.startsWith(u8, fb_b, expected_prefix));
    try testing.expect(!std.mem.eql(u8, fb_a, fb_b));
    try testing.expect(fb_a.len < 100);
}

test "ctl: bindUnixListener enforces 0o700 dir, 0o600 socket under umask(0o002), and rejects symlinks" {
    const Um = struct {
        extern "c" fn umask(mask: std.c.mode_t) std.c.mode_t;
    };
    const old_umask = Um.umask(0o002);
    defer _ = Um.umask(old_umask);

    var rand_bytes: [8]u8 = undefined;
    global.io().random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const parent = try std.fmt.allocPrint(testing.allocator, "/tmp/brvm-perm-{s}", .{hex});
    defer testing.allocator.free(parent);
    defer std.Io.Dir.cwd().deleteDir(global.io(), parent) catch {};

    const sock_path = try std.fmt.allocPrint(testing.allocator, "{s}/ctl.sock", .{parent});
    defer testing.allocator.free(sock_path);

    const fd = try bindUnixListener(sock_path);
    defer {
        net_compat.socketClose(fd);
        unlinkUnixSocket(sock_path);
    }

    const parent_z = try testing.allocator.dupeSentinel(u8, parent, 0);
    defer testing.allocator.free(parent_z);
    const dir_st = try lstatPath(parent_z);
    try testing.expectEqual(@as(std.c.mode_t, 0o700), dir_st.mode & 0o777);

    const sock_z = try testing.allocator.dupeSentinel(u8, sock_path, 0);
    defer testing.allocator.free(sock_z);
    const sock_st = try lstatPath(sock_z);
    try testing.expectEqual(@as(std.c.mode_t, 0o600), sock_st.mode & 0o777);

    // Peer UID verification accepts our own local connection.
    const cfd = try connectUnixSocket(sock_path);
    defer net_compat.socketClose(cfd);
    const afd = try net_compat.accept(fd);
    defer net_compat.socketClose(afd);
    try testing.expect(verifyPeerUid(afd));

    // ensurePrivateOwnedDir rejects a symlink masquerading as a directory.
    const sym_path = try std.fmt.allocPrint(testing.allocator, "/tmp/brvm-sym-{s}", .{hex});
    defer testing.allocator.free(sym_path);
    const sym_z = try testing.allocator.dupeSentinel(u8, sym_path, 0);
    defer testing.allocator.free(sym_z);
    defer _ = std.c.unlink(sym_z);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(parent_z, sym_z));
    try testing.expectError(error.ConnectionFailed, ensurePrivateOwnedDir(sym_path));
}

test "ctl: readSocketLine enforces total monotonic deadline against slowloris trickle" {
    var fds: [2]std.posix.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    const Trickle = struct {
        wfd: std.posix.fd_t,
        stop: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            const b = [_]u8{'a'};
            while (!self.stop.load(.acquire)) {
                _ = std.c.write(self.wfd, &b, 1);
                std.Io.Clock.Duration.sleep(.{
                    .raw = .{ .nanoseconds = 20 * std.time.ns_per_ms },
                    .clock = .awake,
                }, global.io()) catch {};
            }
        }
    };

    var trickle: Trickle = .{ .wfd = fds[1] };
    const t = try std.Thread.spawn(.{}, Trickle.run, .{&trickle});
    defer {
        trickle.stop.store(true, .release);
        t.join();
    }

    const start_ns = monotonicNs();
    try testing.expectError(
        error.Timeout,
        readSocketLine(testing.allocator, fds[0], 4096, 80),
    );
    const elapsed_ms = (monotonicNs() - start_ns) / std.time.ns_per_ms;
    try testing.expect(elapsed_ms >= 60 and elapsed_ms < 1000);
}

test "ctl: rejects NUL bytes and invalid UTF-8 in paths and exec args" {
    try testing.expectError(
        error.InvalidArgument,
        parseRequestLine(testing.allocator, "{\"op\":\"screenshot\",\"output_path\":\"/tmp/a\\u0000b.png\"}"),
    );
    try testing.expectError(
        error.InvalidArgument,
        parseRequestLine(
            testing.allocator,
            "{\"op\":\"file_write\",\"guest_path\":\"/tmp/x\",\"data_b64\":\"\",\"host_source_path\":\"/tmp/a\\u0000b\"}",
        ),
    );
    try testing.expectError(
        error.InvalidArgument,
        serializeRequest(testing.allocator, .{ .screenshot = .{ .output_path = "/tmp/a\x00b" } }),
    );
    try testing.expectError(
        error.InvalidArgument,
        serializeRequest(testing.allocator, .{ .file_read = .{ .guest_path = "/tmp/\xff\xfe" } }),
    );
    try testing.expectError(
        error.InvalidArgument,
        serializeRequest(testing.allocator, .{ .exec = .{ .argv = &.{"/bin/\xff"} } }),
    );
    try testing.expectError(
        error.InvalidArgument,
        serializeRequest(testing.allocator, .{
            .exec = .{ .command = "true", .env = &.{"BAD=\xfe"} },
        }),
    );

    const max_text: [MAX_TEXT_INPUT_BYTES]u8 = @splat('a');
    try testing.expect(inputTimeoutMs(.{ .type_text = &max_text }) >= 60_000);
}

test "ctl: PNG encoder produces valid magic, IHDR, zlib IDAT, and IEND CRCs" {
    const width: u32 = 16;
    const height: u32 = 12;
    var bgra: [width * height * 4]u8 = undefined;
    for (0..height) |y| {
        for (0..width) |x| {
            const off = (y * width + x) * 4;
            bgra[off + 0] = @intCast(x * 16); // B
            bgra[off + 1] = @intCast(y * 20); // G
            bgra[off + 2] = 0x80; // R
            bgra[off + 3] = 0xff; // A
        }
    }

    const encoded = try captureScanoutPng(testing.allocator, .{
        .data = &bgra,
        .width = width,
        .height = height,
        .full_width = width,
        .full_height = height,
        .generation = 42,
    }, .{});
    defer testing.allocator.free(encoded.bytes);

    try testing.expectEqual(@as(u32, width), encoded.width);
    try testing.expectEqual(@as(u32, height), encoded.height);
    try testing.expectEqual(@as(u64, 42), encoded.generation);

    // Check PNG magic header.
    const png = encoded.bytes;
    try testing.expect(png.len > 33);
    try testing.expectEqualSlices(u8, &.{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' }, png[0..8]);

    // Walk every chunk and verify CRC32 + chunk order (IHDR -> IDAT -> IEND).
    var pos: usize = 8;
    var saw_ihdr = false;
    var saw_idat = false;
    var saw_iend = false;
    while (pos < png.len) {
        const chunk_len = std.mem.readInt(u32, png[pos..][0..4], .big);
        const chunk_type = png[pos + 4 ..][0..4];
        const payload = png[pos + 8 ..][0..chunk_len];
        const expected_crc = std.mem.readInt(u32, png[pos + 8 + chunk_len ..][0..4], .big);
        var crc = std.hash.Crc32.init();
        crc.update(chunk_type);
        crc.update(payload);
        try testing.expectEqual(expected_crc, crc.final());

        if (std.mem.eql(u8, chunk_type, "IHDR")) {
            saw_ihdr = true;
            try testing.expectEqual(@as(u32, 13), chunk_len);
            try testing.expectEqual(width, std.mem.readInt(u32, payload[0..4], .big));
            try testing.expectEqual(height, std.mem.readInt(u32, payload[4..8], .big));
            try testing.expectEqual(@as(u8, 8), payload[8]); // bit depth
            try testing.expectEqual(@as(u8, 2), payload[9]); // RGB
        } else if (std.mem.eql(u8, chunk_type, "IDAT")) {
            saw_idat = true;
            try testing.expect(chunk_len >= 6);
            // Valid zlib header checksum: (CMF*256 + FLG) % 31 == 0
            const zlib_hdr = (@as(u16, payload[0]) << 8) | payload[1];
            try testing.expectEqual(@as(u16, 0), zlib_hdr % 31);
        } else if (std.mem.eql(u8, chunk_type, "IEND")) {
            saw_iend = true;
            try testing.expectEqual(@as(u32, 0), chunk_len);
        }
        pos += 12 + chunk_len;
    }
    try testing.expect(saw_ihdr and saw_idat and saw_iend);
    try testing.expectEqual(png.len, pos);
}

test "ctl: PNG crop, downscale, grid overlay, and region bounds validation" {
    const w: u32 = 240;
    const h: u32 = 160;
    const bgra = try testing.allocator.alloc(u8, w * h * 4);
    defer testing.allocator.free(bgra);
    @memset(bgra, 0x20);

    const scan: ScanoutInput = .{
        .data = bgra,
        .width = w,
        .height = h,
        .full_width = w,
        .full_height = h,
        .generation = 9,
    };

    // Valid crop + grid overlay + downscale.
    const cropped = try captureScanoutPng(testing.allocator, scan, .{
        .region = .{ .x = 20, .y = 10, .width = 200, .height = 100 },
        .grid = true,
        .grid_step = 50,
        .max_width = 100,
    });
    defer testing.allocator.free(cropped.bytes);
    try testing.expectEqual(@as(u32, 100), cropped.width);
    try testing.expectEqual(@as(u32, 50), cropped.height);

    // Out-of-bounds crop must fail cleanly.
    try testing.expectError(error.InvalidRegion, captureScanoutPng(testing.allocator, scan, .{
        .region = .{ .x = 200, .y = 0, .width = 50, .height = 50 },
    }));
    try testing.expectError(error.InvalidRegion, captureScanoutPng(testing.allocator, scan, .{
        .region = .{ .x = 0, .y = 0, .width = 0, .height = 50 },
    }));
}

test "ctl: key combo parser maps named keys, modifiers, and rejects invalid specs" {
    const enter = try parseKeyCombo("Return");
    try testing.expectEqual(@as(u8, 0), enter.modifier_count);
    try testing.expectEqual(@as(u16, 28), enter.key);

    const ctrl_c = try parseKeyCombo("Ctrl+C");
    try testing.expectEqual(@as(u8, 1), ctrl_c.modifier_count);
    try testing.expectEqual(@as(u16, 29), ctrl_c.modifiers[0]);
    try testing.expectEqual(@as(u16, 46), ctrl_c.key);

    const cmd_v = try parseKeyCombo("Cmd+V");
    try testing.expectEqual(@as(u8, 1), cmd_v.modifier_count);
    try testing.expectEqual(@as(u16, 125), cmd_v.modifiers[0]);
    try testing.expectEqual(@as(u16, 47), cmd_v.key);

    const alt_f4 = try parseKeyCombo("Alt+F4");
    try testing.expectEqual(@as(u16, 56), alt_f4.modifiers[0]);
    try testing.expectEqual(@as(u16, 62), alt_f4.key);

    try testing.expectError(error.InvalidKey, parseKeyCombo(""));
    try testing.expectError(error.InvalidKey, parseKeyCombo("NotAMod+A"));
    try testing.expectError(error.InvalidKey, parseKeyCombo("Ctrl+NonexistentKey"));
}

test "ctl: protocol serialization and parsing for all control commands" {
    // screenshot
    {
        const line = try serializeRequest(testing.allocator, .{
            .screenshot = .{
                .region = .{ .x = 10, .y = 20, .width = 300, .height = 200 },
                .grid = true,
                .grid_step = 50,
                .max_width = 150,
                .if_changed_since = 7,
            },
        });
        defer testing.allocator.free(line);
        var parsed = try parseRequestLine(testing.allocator, std.mem.trimEnd(u8, line, "\n"));
        defer parsed.deinit();
        const s = parsed.request.screenshot;
        try testing.expectEqual(@as(u32, 10), s.region.?.x);
        try testing.expectEqual(@as(u32, 300), s.region.?.width);
        try testing.expect(s.grid);
        try testing.expectEqual(@as(u32, 50), s.grid_step);
        try testing.expectEqual(@as(?u32, 150), s.max_width);
        try testing.expectEqual(@as(?u64, 7), s.if_changed_since);
    }

    // input (click, key, type, scroll)
    {
        const line = try serializeRequest(testing.allocator, .{
            .input = .{ .click = .{ .x = 120, .y = 340, .button = .right, .count = 2 } },
        });
        defer testing.allocator.free(line);
        var parsed = try parseRequestLine(testing.allocator, std.mem.trimEnd(u8, line, "\n"));
        defer parsed.deinit();
        const click = parsed.request.input.click;
        try testing.expectEqual(@as(i32, 120), click.x);
        try testing.expectEqual(@as(i32, 340), click.y);
        try testing.expectEqual(MouseButton.right, click.button);
        try testing.expectEqual(@as(u8, 2), click.count);
    }

    // display_set
    {
        const line = try serializeRequest(testing.allocator, .{
            .display_set = .{ .width = 1440, .height = 900, .scale = 2 },
        });
        defer testing.allocator.free(line);
        var parsed = try parseRequestLine(testing.allocator, std.mem.trimEnd(u8, line, "\n"));
        defer parsed.deinit();
        try testing.expectEqual(@as(u32, 1440), parsed.request.display_set.width);
        try testing.expectEqual(@as(u32, 900), parsed.request.display_set.height);
        try testing.expectEqual(@as(u8, 2), parsed.request.display_set.scale);
    }

    // file_read & file_write
    {
        const rline = try serializeRequest(testing.allocator, .{
            .file_read = .{ .guest_path = "/etc/hostname", .max_bytes = 4096 },
        });
        defer testing.allocator.free(rline);
        var rparsed = try parseRequestLine(testing.allocator, std.mem.trimEnd(u8, rline, "\n"));
        defer rparsed.deinit();
        try testing.expectEqualStrings("/etc/hostname", rparsed.request.file_read.guest_path);
        try testing.expectEqual(@as(usize, 4096), rparsed.request.file_read.max_bytes);

        const payload = try testing.allocator.dupe(u8, "hello-guest");
        defer testing.allocator.free(payload);
        const wline = try serializeRequest(testing.allocator, .{
            .file_write = .{ .guest_path = "/tmp/test.txt", .bytes = payload },
        });
        defer testing.allocator.free(wline);
        var wparsed = try parseRequestLine(testing.allocator, std.mem.trimEnd(u8, wline, "\n"));
        defer wparsed.deinit();
        try testing.expectEqualStrings("/tmp/test.txt", wparsed.request.file_write.guest_path);
        try testing.expectEqualStrings("hello-guest", wparsed.request.file_write.bytes);
    }

    // snapshot_create
    {
        const sline = try serializeRequest(testing.allocator, .{
            .snapshot_create = .{ .name = "clean-boot", .quiesced = true },
        });
        defer testing.allocator.free(sline);
        var sparsed = try parseRequestLine(testing.allocator, std.mem.trimEnd(u8, sline, "\n"));
        defer sparsed.deinit();
        try testing.expectEqualStrings("clean-boot", sparsed.request.snapshot_create.name);
        try testing.expect(sparsed.request.snapshot_create.quiesced);
    }

    // Reject out-of-bounds coordinates / dimensions.
    try testing.expectError(
        error.InvalidArgument,
        parseRequestLine(testing.allocator, "{\"op\":\"display_set\",\"width\":99999,\"height\":800,\"scale\":1}"),
    );
    try testing.expectError(
        error.InvalidArgument,
        parseRequestLine(testing.allocator, "{\"op\":\"input\",\"action\":\"click\",\"x\":-5,\"y\":10,\"button\":\"left\",\"count\":1}"),
    );
    try testing.expectError(
        error.InvalidArgument,
        parseRequestLine(testing.allocator, "{\"op\":\"file_read\",\"guest_path\":\"/etc/hosts\",\"max_bytes\":999999999}"),
    );
    // Reject path traversal in snapshot_create snapshot_id / vm_id / dir.
    try testing.expectError(
        error.InvalidArgument,
        parseRequestLine(testing.allocator, "{\"op\":\"snapshot_create\",\"name\":\"s\",\"snapshot_id\":\"../escape\"}"),
    );
    try testing.expectError(
        error.InvalidArgument,
        parseRequestLine(testing.allocator, "{\"op\":\"snapshot_create\",\"name\":\"s\",\"vm_id\":\"foo/bar\"}"),
    );
    try testing.expectError(
        error.InvalidArgument,
        parseRequestLine(testing.allocator, "{\"op\":\"snapshot_create\",\"name\":\"s\",\"snapshot_id\":\"a\\\\b\"}"),
    );
    try testing.expectError(
        error.InvalidArgument,
        parseRequestLine(testing.allocator, "{\"op\":\"snapshot_create\",\"name\":\"s\",\"dir\":\"/tmp/../etc\"}"),
    );
}

test "ctl: writeSnapshotJson emits GUI VMSnapshotRecord compatible metadata" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(global.io(), &path_buf);
    const dir_path = path_buf[0..dir_len];

    var uuid_buf: [36]u8 = undefined;
    const snap_id = generateUuidV4(&uuid_buf);
    var ts_buf: [20]u8 = undefined;
    const ts = formatIso8601Now(&ts_buf);

    try writeSnapshotJson(testing.allocator, dir_path, .{
        .id = snap_id,
        .vm_id = "app:01234567-89AB-CDEF-0123-456789ABCDEF",
        .name = "before-upgrade",
        .created_at = ts,
        .quiesced = true,
        .size_bytes = 123456,
    });

    const file = try tmp.dir.openFile(global.io(), "snapshot.json", .{});
    defer file.close(global.io());
    var content_buf: [1024]u8 = undefined;
    const n = try file.readPositionalAll(global.io(), &content_buf, 0);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, content_buf[0..n], .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings(snap_id, obj.get("id").?.string);
    try testing.expectEqualStrings("01234567-89AB-CDEF-0123-456789ABCDEF", obj.get("vmID").?.string);
    try testing.expectEqualStrings("before-upgrade", obj.get("name").?.string);
    try testing.expectEqualStrings(ts, obj.get("createdAt").?.string);
    try testing.expect(obj.get("quiesced").?.bool);
    try testing.expectEqual(@as(i64, 123456), obj.get("sizeBytes").?.integer);

    // Overwriting an existing snapshot.json must succeed atomically.
    try writeSnapshotJson(testing.allocator, dir_path, .{
        .id = snap_id,
        .vm_id = "cli:01234567-89AB-CDEF-0123-456789ABCDEF",
        .name = "after-upgrade",
        .created_at = ts,
        .quiesced = false,
        .size_bytes = 654321,
    });
    const file2 = try tmp.dir.openFile(global.io(), "snapshot.json", .{});
    defer file2.close(global.io());
    const n2 = try file2.readPositionalAll(global.io(), &content_buf, 0);
    const parsed2 = try std.json.parseFromSlice(std.json.Value, testing.allocator, content_buf[0..n2], .{});
    defer parsed2.deinit();
    try testing.expectEqualStrings("after-upgrade", parsed2.value.object.get("name").?.string);
    try testing.expectEqual(@as(i64, 654321), parsed2.value.object.get("sizeBytes").?.integer);
}

test "ctl: end-to-end Unix socket client round-trip for all operations" {
    var rand_bytes: [8]u8 = undefined;
    global.io().random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    var sock_buf: [64]u8 = undefined;
    const sock_path = try std.fmt.bufPrint(&sock_buf, "/tmp/brvm-ctl-{s}.sock", .{hex});

    const listen_fd = try bindUnixListener(sock_path);
    defer {
        net_compat.socketClose(listen_fd);
        unlinkUnixSocket(sock_path);
    }
    try testing.expect(isSocketAlive(sock_path));

    const MockServer = struct {
        fd: std.posix.socket_t,
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            const alloc = std.heap.c_allocator;
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.fd,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                if ((std.posix.poll(&pfd, 20) catch 0) <= 0) continue;
                const cfd = net_compat.accept(self.fd) catch continue;
                defer net_compat.socketClose(cfd);
                const line = readSocketLine(alloc, cfd, MAX_IPC_LINE_BYTES, 2000) catch continue;
                defer alloc.free(line);
                var parsed = parseRequestLine(alloc, line) catch {
                    writeSocketAll(cfd, "{\"ok\":false,\"error\":\"bad\"}\n") catch {};
                    continue;
                };
                defer parsed.deinit();
                const resp: []const u8 = switch (parsed.request) {
                    .status => "{\"ok\":true,\"running\":true,\"paused\":false,\"qga_connected\":true," ++
                        "\"native_agent_ready\":true,\"guest_ips\":\"10.0.2.15\"," ++
                        "\"display_width\":1280,\"display_height\":800,\"scanout_generation\":5}\n",
                    .exec => "{\"ok\":true,\"exit_code\":0,\"stdout_b64\":\"aGkK\"," ++
                        "\"stderr_b64\":\"\",\"via\":\"qga\",\"out_truncated\":false,\"err_truncated\":false}\n",
                    .file_read => "{\"ok\":true,\"data_b64\":\"ZGF0YQ==\",\"truncated\":false}\n",
                    .file_write => "{\"ok\":true,\"bytes_written\":4,\"via\":\"qga\"}\n",
                    .screenshot => |s| if (s.if_changed_since != null and s.if_changed_since.? == 5)
                        "{\"ok\":true,\"changed\":false,\"generation\":5,\"width\":16,\"height\":12}\n"
                    else
                        "{\"ok\":true,\"changed\":true,\"generation\":6,\"width\":16,\"height\":12,\"png_b64\":\"iVBORw0KGgo=\"}\n",
                    .input => "{\"ok\":true}\n",
                    .display_set => "{\"ok\":true,\"width\":1440,\"height\":900,\"scale\":2}\n",
                    .snapshot_create => "{\"ok\":true,\"id\":\"S1\",\"vm_id\":\"V1\",\"name\":\"snap1\"," ++
                        "\"created_at\":\"2026-12-11T00:00:00Z\",\"quiesced\":true,\"size_bytes\":512,\"dir\":\"/tmp/s1\"}\n",
                    .pause, .@"resume", .stop => "{\"ok\":true}\n",
                };
                writeSocketAll(cfd, resp) catch {};
            }
        }
    };

    var mock: MockServer = .{ .fd = listen_fd };
    const thread = try std.Thread.spawn(.{}, MockServer.run, .{&mock});
    defer {
        mock.stop.store(true, .release);
        thread.join();
    }

    var st = try queryStatus(testing.allocator, sock_path);
    defer st.deinit(testing.allocator);
    try testing.expect(st.running and st.qga_connected and st.native_agent_ready);
    try testing.expectEqualStrings("10.0.2.15", st.guest_ips);
    try testing.expectEqual(@as(u64, 5), st.scanout_generation);

    var ex = try execCommand(testing.allocator, sock_path, .{ .command = "echo hi" });
    defer ex.deinit(testing.allocator);
    try testing.expectEqual(@as(i64, 0), ex.exit_code);
    try testing.expectEqualStrings("hi\n", ex.stdout);
    try testing.expectEqual(ExecVia.qga, ex.via);

    var fr = try fileRead(testing.allocator, sock_path, .{ .guest_path = "/etc/test" });
    defer fr.deinit(testing.allocator);
    try testing.expectEqualStrings("data", fr.bytes);

    const fw = try fileWrite(testing.allocator, sock_path, .{
        .guest_path = "/tmp/out",
        .bytes = "abcd",
    });
    try testing.expectEqual(@as(usize, 4), fw.bytes_written);
    try testing.expectEqual(FileWriteVia.qga, fw.via);

    var ss_unchanged = try screenshot(testing.allocator, sock_path, .{ .if_changed_since = 5 });
    defer ss_unchanged.deinit(testing.allocator);
    try testing.expect(!ss_unchanged.changed);
    try testing.expectEqual(@as(usize, 0), ss_unchanged.png_bytes.len);

    var ss_changed = try screenshot(testing.allocator, sock_path, .{ .if_changed_since = 4 });
    defer ss_changed.deinit(testing.allocator);
    try testing.expect(ss_changed.changed);
    try testing.expectEqual(@as(u64, 6), ss_changed.generation);
    try testing.expectEqualSlices(u8, &.{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' }, ss_changed.png_bytes);

    try sendInput(testing.allocator, sock_path, .{ .type_text = "hello" });
    try sendInput(testing.allocator, sock_path, .{ .key = "Ctrl+C" });
    try sendInput(testing.allocator, sock_path, .{ .mouse_move = .{ .x = 10, .y = 20 } });
    try sendInput(testing.allocator, sock_path, .{ .click = .{ .x = 10, .y = 20, .button = .left, .count = 1 } });
    try sendInput(testing.allocator, sock_path, .{ .scroll = .{ .dx = 0, .dy = -3 } });

    const disp = try displaySet(testing.allocator, sock_path, .{ .width = 1440, .height = 900, .scale = 2 });
    try testing.expectEqual(@as(u32, 1440), disp.width);
    try testing.expectEqual(@as(u8, 2), disp.scale);

    var snap = try snapshotCreate(testing.allocator, sock_path, .{ .name = "snap1", .quiesced = true });
    defer snap.deinit(testing.allocator);
    try testing.expectEqualStrings("S1", snap.id);
    try testing.expect(snap.quiesced);

    try pauseVm(testing.allocator, sock_path);
    try resumeVm(testing.allocator, sock_path);
    try stopVm(testing.allocator, sock_path, false);
}

test "ctl: socketPathInDir tilde delimiter makes unmodified and hashed namespaces disjoint" {
    const raw_id = "cli:myvm";
    const colon_path = try socketPathInDir(testing.allocator, "/tmp/run", raw_id);
    defer testing.allocator.free(colon_path);

    const hash_val = std.hash.Wyhash.hash(0, raw_id);
    const forged_dash = try std.fmt.allocPrint(testing.allocator, "cli-myvm-{x:0>16}", .{hash_val});
    defer testing.allocator.free(forged_dash);
    const forged_dash_path = try socketPathInDir(testing.allocator, "/tmp/run", forged_dash);
    defer testing.allocator.free(forged_dash_path);

    const forged_tilde = try std.fmt.allocPrint(testing.allocator, "cli-myvm~{x:0>16}", .{hash_val});
    defer testing.allocator.free(forged_tilde);
    const forged_tilde_path = try socketPathInDir(testing.allocator, "/tmp/run", forged_tilde);
    defer testing.allocator.free(forged_tilde_path);

    try testing.expect(!std.mem.eql(u8, colon_path, forged_dash_path));
    try testing.expect(!std.mem.eql(u8, colon_path, forged_tilde_path));
    try testing.expect(!std.mem.eql(u8, forged_dash_path, forged_tilde_path));

    // Long unmodified ID uses h~<hash>.sock, disjoint from unmodified IDs and modified IDs.
    const long_id: [120]u8 = @splat('z');
    const long_path = try socketPathInDir(testing.allocator, "/tmp/run", &long_id);
    defer testing.allocator.free(long_path);
    try testing.expect(std.mem.startsWith(u8, long_path, "/tmp/run/h~"));

    const long_hash = std.hash.Wyhash.hash(0, &long_id);
    const forged_h = try std.fmt.allocPrint(testing.allocator, "h~{x:0>16}", .{long_hash});
    defer testing.allocator.free(forged_h);
    const forged_h_path = try socketPathInDir(testing.allocator, "/tmp/run", forged_h);
    defer testing.allocator.free(forged_h_path);
    try testing.expect(!std.mem.eql(u8, long_path, forged_h_path));
}

test "ctl: ensurePrivateOwnedDir rejects trailing-slash symlink bypass" {
    var rand_bytes: [8]u8 = undefined;
    global.io().random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);

    const real_dir = try std.fmt.allocPrint(testing.allocator, "/tmp/brvm-real-{s}", .{hex});
    defer testing.allocator.free(real_dir);
    try ensurePrivateOwnedDir(real_dir);
    defer std.Io.Dir.cwd().deleteDir(global.io(), real_dir) catch {};

    const real_z = try testing.allocator.dupeSentinel(u8, real_dir, 0);
    defer testing.allocator.free(real_z);

    const sym_path = try std.fmt.allocPrint(testing.allocator, "/tmp/brvm-symdir-{s}", .{hex});
    defer testing.allocator.free(sym_path);
    const sym_z = try testing.allocator.dupeSentinel(u8, sym_path, 0);
    defer testing.allocator.free(sym_z);
    defer _ = std.c.unlink(sym_z);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(real_z, sym_z));

    const sym_slash = try std.fmt.allocPrint(testing.allocator, "{s}/", .{sym_path});
    defer testing.allocator.free(sym_slash);
    const sym_slashes = try std.fmt.allocPrint(testing.allocator, "{s}///", .{sym_path});
    defer testing.allocator.free(sym_slashes);
    try testing.expectError(error.ConnectionFailed, ensurePrivateOwnedDir(sym_slash));
    try testing.expectError(error.ConnectionFailed, ensurePrivateOwnedDir(sym_slashes));

    // Real directory with trailing slash still succeeds.
    const real_slash = try std.fmt.allocPrint(testing.allocator, "{s}/", .{real_dir});
    defer testing.allocator.free(real_slash);
    try ensurePrivateOwnedDir(real_slash);
}

test "ctl: captureScanoutPng rejects oversized full_width*full_height without u64 overflow" {
    const dummy: [64]u8 = @splat(0);
    try testing.expectError(error.InvalidRegion, captureScanoutPng(testing.allocator, .{
        .data = &dummy,
        .width = 16,
        .height = 16,
        .full_width = 0x8000_0000,
        .full_height = 0x8000_0000,
        .generation = 1,
    }, .{}));
}

test "ctl: readSocketLine with timeout_ms=0 reads buffered line and times out when empty" {
    var fds: [2]std.posix.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    // Empty pipe with timeout_ms=0 returns Timeout immediately.
    try testing.expectError(error.Timeout, readSocketLine(testing.allocator, fds[0], 1024, 0));

    // Buffered line with timeout_ms=0 succeeds immediately.
    const msg = "hello-zero-timeout\n";
    try testing.expectEqual(@as(isize, msg.len), std.c.write(fds[1], msg.ptr, msg.len));
    const line = try readSocketLine(testing.allocator, fds[0], 1024, 0);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings("hello-zero-timeout", line);
}

test "ctl: setThreadCancelFlag aborts blocked readSocketLine promptly" {
    var fds: [2]std.posix.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    var cancel = std.atomic.Value(bool).init(false);
    const Trigger = struct {
        flag: *std.atomic.Value(bool),
        fn run(self: *@This()) void {
            std.Io.Clock.Duration.sleep(.{
                .raw = .{ .nanoseconds = 40 * std.time.ns_per_ms },
                .clock = .awake,
            }, global.io()) catch {};
            self.flag.store(true, .release);
        }
    };
    var trig: Trigger = .{ .flag = &cancel };
    const t = try std.Thread.spawn(.{}, Trigger.run, .{&trig});
    defer t.join();

    const prev = setThreadCancelFlag(&cancel);
    defer _ = setThreadCancelFlag(prev);

    const t0 = monotonicNs();
    try testing.expectError(error.Canceled, readSocketLine(testing.allocator, fds[0], 1024, 30_000));
    const elapsed_ms = (monotonicNs() - t0) / std.time.ns_per_ms;
    try testing.expect(elapsed_ms < 250);
}

test "ctl: 4K high-entropy PRNG screenshot succeeds both with and without output_path" {
    const w: u32 = 3840;
    const h: u32 = 2160;
    const bgra = try testing.allocator.alloc(u8, @as(usize, w) * @as(usize, h) * 4);
    defer testing.allocator.free(bgra);
    var prng = std.Random.DefaultPrng.init(0x5eed_cafe_1234_5678);
    prng.fill(bgra);

    const encoded = try captureScanoutPng(testing.allocator, .{
        .data = bgra,
        .width = w,
        .height = h,
        .full_width = w,
        .full_height = h,
        .generation = 77,
    }, .{});
    defer testing.allocator.free(encoded.bytes);
    try testing.expect(encoded.bytes.len > MAX_FILE_BYTES);
    try testing.expect(encoded.bytes.len <= MAX_SCREENSHOT_PNG_BYTES);

    var rand_bytes: [8]u8 = undefined;
    global.io().random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    var sock_buf: [64]u8 = undefined;
    const sock_path = try std.fmt.bufPrint(&sock_buf, "/tmp/brvm-4k-{s}.sock", .{hex});

    const listen_fd = try bindUnixListener(sock_path);
    defer {
        net_compat.socketClose(listen_fd);
        unlinkUnixSocket(sock_path);
    }

    const ShotServer = struct {
        fd: std.posix.socket_t,
        png: []const u8,
        stop: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            const alloc = std.heap.c_allocator;
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.fd,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                if ((std.posix.poll(&pfd, 20) catch 0) <= 0) continue;
                const cfd = net_compat.accept(self.fd) catch continue;
                defer net_compat.socketClose(cfd);
                const line = readSocketLine(alloc, cfd, MAX_IPC_LINE_BYTES, 5000) catch continue;
                defer alloc.free(line);
                var parsed = parseRequestLine(alloc, line) catch continue;
                defer parsed.deinit();
                const s = parsed.request.screenshot;
                if (s.output_path) |out_path| {
                    const resp = std.json.Stringify.valueAlloc(alloc, .{
                        .ok = true,
                        .changed = true,
                        .generation = @as(u64, 77),
                        .width = @as(u32, 3840),
                        .height = @as(u32, 2160),
                        .bytes = self.png.len,
                        .output_path = out_path,
                    }, .{}) catch continue;
                    defer alloc.free(resp);
                    const out_line = std.mem.concat(alloc, u8, &.{ resp, "\n" }) catch continue;
                    defer alloc.free(out_line);
                    writeSocketAll(cfd, out_line) catch {};
                } else {
                    const b64 = encodeBase64Alloc(alloc, self.png) catch continue;
                    defer alloc.free(b64);
                    const resp = std.json.Stringify.valueAlloc(alloc, .{
                        .ok = true,
                        .changed = true,
                        .generation = @as(u64, 77),
                        .width = @as(u32, 3840),
                        .height = @as(u32, 2160),
                        .bytes = self.png.len,
                        .png_b64 = b64,
                    }, .{}) catch continue;
                    defer alloc.free(resp);
                    const out_line = std.mem.concat(alloc, u8, &.{ resp, "\n" }) catch continue;
                    defer alloc.free(out_line);
                    writeSocketAll(cfd, out_line) catch {};
                }
            }
        }
    };

    var srv: ShotServer = .{ .fd = listen_fd, .png = encoded.bytes };
    const thread = try std.Thread.spawn(.{}, ShotServer.run, .{&srv});
    defer {
        srv.stop.store(true, .release);
        thread.join();
    }

    // 1) With output_path: response omits png_b64, returns empty png_bytes and full byte count.
    var with_path = try screenshot(testing.allocator, sock_path, .{
        .output_path = "/tmp/brvm-4k-out.png",
    });
    defer with_path.deinit(testing.allocator);
    try testing.expect(with_path.changed);
    try testing.expectEqual(@as(usize, 0), with_path.png_bytes.len);
    try testing.expectEqual(encoded.bytes.len, with_path.bytes);
    try testing.expectEqualStrings("/tmp/brvm-4k-out.png", with_path.output_path.?);

    // 2) Without output_path: full >24 MiB PNG base64 round-trips cleanly over Unix socket.
    var inline_resp = try screenshot(testing.allocator, sock_path, .{});
    defer inline_resp.deinit(testing.allocator);
    try testing.expect(inline_resp.changed);
    try testing.expectEqual(encoded.bytes.len, inline_resp.bytes);
    try testing.expectEqualSlices(u8, encoded.bytes, inline_resp.png_bytes);
}

test "ctl: display_set rejects invalid scale types/ranges in requests and responses" {
    // Missing scale defaults to 1.
    {
        var parsed = try parseRequestLine(
            testing.allocator,
            "{\"op\":\"display_set\",\"width\":1280,\"height\":800}",
        );
        defer parsed.deinit();
        try testing.expectEqual(@as(u32, 1280), parsed.request.display_set.width);
        try testing.expectEqual(@as(u32, 800), parsed.request.display_set.height);
        try testing.expectEqual(@as(u8, 1), parsed.request.display_set.scale);
    }

    // Invalid scale values (negative, wrong type, out-of-range, > i64::MAX) return InvalidArgument.
    const invalid_requests = [_][]const u8{
        "{\"op\":\"display_set\",\"width\":1280,\"height\":800,\"scale\":-1}",
        "{\"op\":\"display_set\",\"width\":1280,\"height\":800,\"scale\":\"2\"}",
        "{\"op\":\"display_set\",\"width\":1280,\"height\":800,\"scale\":null}",
        "{\"op\":\"display_set\",\"width\":1280,\"height\":800,\"scale\":true}",
        "{\"op\":\"display_set\",\"width\":1280,\"height\":800,\"scale\":0}",
        "{\"op\":\"display_set\",\"width\":1280,\"height\":800,\"scale\":3}",
        "{\"op\":\"display_set\",\"width\":1280,\"height\":800,\"scale\":99999999999999999999}",
    };
    for (invalid_requests) |line| {
        try testing.expectError(
            error.InvalidArgument,
            parseRequestLine(testing.allocator, line),
        );
    }

    // Malformed server response scale (e.g. 300) returns ProtocolError instead of trapping.
    var rand_bytes: [8]u8 = undefined;
    global.io().random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    var sock_buf: [64]u8 = undefined;
    const sock_path = try std.fmt.bufPrint(&sock_buf, "/tmp/brvm-dscale-{s}.sock", .{hex});

    const listen_fd = try bindUnixListener(sock_path);
    defer {
        net_compat.socketClose(listen_fd);
        unlinkUnixSocket(sock_path);
    }

    const BadScaleServer = struct {
        fd: std.posix.socket_t,
        responses: []const []const u8,
        stop: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            const alloc = std.heap.c_allocator;
            var idx: usize = 0;
            while (!self.stop.load(.acquire) and idx < self.responses.len) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.fd,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                if ((std.posix.poll(&pfd, 20) catch 0) <= 0) continue;
                const cfd = net_compat.accept(self.fd) catch continue;
                defer net_compat.socketClose(cfd);
                const req_line = readSocketLine(alloc, cfd, MAX_IPC_LINE_BYTES, 5000) catch continue;
                alloc.free(req_line);
                writeSocketAll(cfd, self.responses[idx]) catch {};
                idx += 1;
            }
        }
    };

    const bad_responses = [_][]const u8{
        "{\"ok\":true,\"width\":1280,\"height\":800,\"scale\":300}\n",
        "{\"ok\":true,\"width\":1280,\"height\":800,\"scale\":-1}\n",
        "{\"ok\":true,\"width\":1280,\"height\":800,\"scale\":\"2\"}\n",
        "{\"ok\":true,\"width\":1280,\"height\":800,\"scale\":0}\n",
        "{\"ok\":true,\"width\":1280,\"height\":800,\"scale\":3}\n",
    };
    var srv: BadScaleServer = .{ .fd = listen_fd, .responses = &bad_responses };
    const thread = try std.Thread.spawn(.{}, BadScaleServer.run, .{&srv});
    defer {
        srv.stop.store(true, .release);
        thread.join();
    }

    for (bad_responses) |_| {
        try testing.expectError(
            error.ProtocolError,
            displaySet(testing.allocator, sock_path, .{
                .width = 1280,
                .height = 800,
                .scale = 1,
            }),
        );
    }
}

test "ctl: parseRequestLine rejects negative or wrong-type optional numeric fields" {
    // Absent or explicit null uses defaults.
    {
        var p1 = try parseRequestLine(
            testing.allocator,
            "{\"op\":\"exec\",\"command\":\"true\",\"timeout_ms\":null}",
        );
        defer p1.deinit();
        try testing.expectEqual(@as(u32, 30_000), p1.request.exec.timeout_ms);

        var p2 = try parseRequestLine(
            testing.allocator,
            "{\"op\":\"file_read\",\"guest_path\":\"/etc/hosts\",\"max_bytes\":null}",
        );
        defer p2.deinit();
        try testing.expectEqual(@as(usize, MAX_FILE_BYTES), p2.request.file_read.max_bytes);

        var p3 = try parseRequestLine(
            testing.allocator,
            "{\"op\":\"screenshot\",\"grid_step\":null,\"if_changed_since\":null}",
        );
        defer p3.deinit();
        try testing.expectEqual(@as(u32, 100), p3.request.screenshot.grid_step);
        try testing.expectEqual(@as(?u64, null), p3.request.screenshot.if_changed_since);

        var p4 = try parseRequestLine(
            testing.allocator,
            "{\"op\":\"input\",\"action\":\"click\",\"x\":10,\"y\":20,\"count\":null}",
        );
        defer p4.deinit();
        try testing.expectEqual(@as(u8, 1), p4.request.input.click.count);

        var p5 = try parseRequestLine(
            testing.allocator,
            "{\"op\":\"input\",\"action\":\"scroll\",\"dx\":null,\"dy\":null}",
        );
        defer p5.deinit();
        try testing.expectEqual(@as(i32, 0), p5.request.input.scroll.dx);
        try testing.expectEqual(@as(i32, 0), p5.request.input.scroll.dy);
    }

    const invalid = [_][]const u8{
        "{\"op\":\"exec\",\"command\":\"true\",\"timeout_ms\":-1}",
        "{\"op\":\"exec\",\"command\":\"true\",\"timeout_ms\":\"500\"}",
        "{\"op\":\"exec\",\"command\":\"true\",\"timeout_ms\":true}",
        "{\"op\":\"file_read\",\"guest_path\":\"/etc/hosts\",\"max_bytes\":-1}",
        "{\"op\":\"file_read\",\"guest_path\":\"/etc/hosts\",\"max_bytes\":\"1024\"}",
        "{\"op\":\"screenshot\",\"grid_step\":-5}",
        "{\"op\":\"screenshot\",\"grid_step\":\"100\"}",
        "{\"op\":\"screenshot\",\"grid_step\":5000000000}",
        "{\"op\":\"screenshot\",\"if_changed_since\":-1}",
        "{\"op\":\"screenshot\",\"if_changed_since\":\"42\"}",
        "{\"op\":\"input\",\"action\":\"click\",\"x\":10,\"y\":20,\"count\":-1}",
        "{\"op\":\"input\",\"action\":\"click\",\"x\":10,\"y\":20,\"count\":\"2\"}",
        "{\"op\":\"input\",\"action\":\"scroll\",\"dx\":999999999999}",
        "{\"op\":\"input\",\"action\":\"scroll\",\"dy\":-999999999999}",
        "{\"op\":\"input\",\"action\":\"scroll\",\"dx\":\"5\"}",
        "{\"op\":\"input\",\"action\":\"scroll\",\"dy\":true}",
        "{\"op\":\"input\",\"action\":\"scroll\",\"dx\":1.5}",
    };
    for (invalid) |line| {
        try testing.expectError(
            error.InvalidArgument,
            parseRequestLine(testing.allocator, line),
        );
    }
}
