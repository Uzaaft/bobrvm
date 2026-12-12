//! `bobrvm mcp` - Model Context Protocol server exposing unified VMs and
//! disposable guest sandboxes over stdio (newline-delimited JSON-RPC 2.0).
//!
//! Full mode (`bobrvm mcp`) exposes the unified CLI + App VM library, guest
//! control/automation tools, and isolated project sandboxes. Scoped mode
//! (`bobrvm mcp --vm <name-or-id>`) restricts every operation to a single VM
//! and denies cross-VM and project-sandbox access.
//!
//! Tool calls dispatch across a bounded concurrent worker pool (up to 8
//! in-flight calls) with per-sandbox and per-VM locking plus a synchronized
//! JSON-RPC stdout writer. Project sandboxes enforce `--isolate-host` (no host
//! networking or shared folders) and destroy themselves on timeout or cancel.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Inventory = @import("../inventory.zig");
const console_exec = @import("console_exec.zig");
const ctl = @import("ctl.zig");
const fork = @import("fork.zig");
const global = @import("../global.zig");
const project = @import("project.zig");
const snapshot_directory = @import("../machine/snapshot_directory.zig");
const thread_compat = @import("../compat/thread.zig");

const log = std.log.scoped(.mcp);

/// Maximum JSON-RPC request line length (supports 1 MiB base64 file writes).
const LINE_MAX: usize = 2 * 1024 * 1024;
/// Per-sandbox console history cap; the oldest bytes fall off.
const OUTPUT_CAP: usize = 1024 * 1024;
const SANDBOX_OUTPUT_TAIL_MAX: usize = 64 * 1024;
const EXEC_TIMEOUT_DEFAULT_MS: u32 = 30_000;
const EXEC_TIMEOUT_MAX_MS: u32 = 600_000;
const SANDBOX_MAX: usize = 8;
const MAX_CONCURRENT_CALLS: usize = 8;
const VM_LOCK_STRIPES: usize = 16;
const VM_QUERY_BYTES_MAX: usize = 256;
const SNAPSHOT_NAME_BYTES_MAX: usize = 128;
const FILE_PATH_BYTES_MAX: usize = 4096;
const FILE_READ_DEFAULT_MAX_BYTES: usize = 1024 * 1024;
const FILE_READ_LIMIT_BYTES: usize = 4 * 1024 * 1024;
const FILE_WRITE_LIMIT_BYTES: usize = 1024 * 1024;
const EXEC_ARGS_MAX: usize = 128;
const EXEC_ARG_BYTES_MAX: usize = 8192;
const EXEC_ENV_MAX: usize = 64;
const EXEC_ENV_BYTES_MAX: usize = 4096;
const INPUT_TEXT_BYTES_MAX: usize = 4096;
const INPUT_KEY_BYTES_MAX: usize = 64;
const INPUT_COORD_MAX: i32 = @intCast(ctl.MAX_DISPLAY_DIM);
const INPUT_SCROLL_MAX: i32 = ctl.MAX_SCROLL_DELTA;
const INPUT_CLICK_COUNT_MAX: u8 = 3;
const SANDBOX_STOP_GRACE_MS: u32 = 200;
const WRITE_POLL_SLICE_MS: i32 = 50;
const DISPLAY_WIDTH_MIN: u32 = 320;
const DISPLAY_WIDTH_MAX: u32 = 7680;
const DISPLAY_HEIGHT_MIN: u32 = 240;
const DISPLAY_HEIGHT_MAX: u32 = 4320;
const DISPLAY_SCALE_MIN: u8 = 1;
const DISPLAY_SCALE_MAX: u8 = 2;
const SCREENSHOT_DIM_MAX: u32 = 7680;
const SCREENSHOT_GRID_STEP_MIN: u32 = 16;
const SCREENSHOT_GRID_STEP_MAX: u32 = 1024;
const VM_START_WAIT_MS: u32 = 5_000;
const VM_STOP_WAIT_MS: u32 = 10_000;
const READY_MARKER = "\x1eBOBRVM_READY\x1e";

const never_cancelled = std.atomic.Value(bool).init(false);

const SandboxSlot = union(enum) {
    empty,
    starting,
    active: *Sandbox,
};

const Sandbox = struct {
    id: u32,
    dir: []const u8 = "",
    alloc: Allocator,
    child: std.process.Child,
    reader_thread: std.Thread,
    ref_count: usize = 1,
    stopping: bool = false,
    exec_mutex: std.Io.Mutex = .init,
    stdin_mutex: std.Io.Mutex = .init,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    out_mutex: std.Io.Mutex = .init,
    out_cond: std.Io.Condition = .init,
    output: std.ArrayListUnmanaged(u8) = .empty,
    output_base: u64 = 0,
    ready: bool = false,
    reader_done: bool = false,

    fn appendOutput(self: *Sandbox, data: []const u8) void {
        const io = global.io();
        self.out_mutex.lockUncancelable(io);
        defer self.out_mutex.unlock(io);
        self.output.appendSlice(self.alloc, data) catch return;
        if (!self.ready) {
            if (std.mem.indexOf(u8, self.output.items, READY_MARKER)) |index| {
                const tail = index + READY_MARKER.len;
                std.mem.copyForwards(u8, self.output.items[index..], self.output.items[tail..]);
                self.output.shrinkRetainingCapacity(
                    self.output.items.len - READY_MARKER.len,
                );
                self.ready = true;
            }
        }
        if (self.output.items.len > OUTPUT_CAP) {
            const drop = self.output.items.len - OUTPUT_CAP;
            std.mem.copyForwards(
                u8,
                self.output.items[0 .. self.output.items.len - drop],
                self.output.items[drop..],
            );
            self.output.shrinkRetainingCapacity(self.output.items.len - drop);
            self.output_base +|= @intCast(drop);
        }
        self.out_cond.broadcast(io);
    }

    fn finishReader(self: *Sandbox) void {
        const io = global.io();
        self.out_mutex.lockUncancelable(io);
        self.reader_done = true;
        self.out_cond.broadcast(io);
        self.out_mutex.unlock(io);
    }

    fn requestCancel(self: *Sandbox) void {
        const io = global.io();
        self.cancel_requested.store(true, .release);
        self.out_mutex.lockUncancelable(io);
        self.out_cond.broadcast(io);
        self.out_mutex.unlock(io);
    }

    fn closeStdin(self: *Sandbox, io: std.Io) void {
        const g_io = global.io();
        self.stdin_mutex.lockUncancelable(g_io);
        defer self.stdin_mutex.unlock(g_io);
        if (self.child.stdin) |stdin| {
            stdin.close(io);
            self.child.stdin = null;
        }
    }

    fn isCancelled(
        self: *const Sandbox,
        call_cancelled: *const std.atomic.Value(bool),
        server_cancelled: *const std.atomic.Value(bool),
    ) bool {
        return self.cancel_requested.load(.acquire) or
            call_cancelled.load(.acquire) or
            server_cancelled.load(.acquire);
    }

    fn waitReady(
        self: *Sandbox,
        timeout_ns: u64,
        call_cancelled: *const std.atomic.Value(bool),
        server_cancelled: *const std.atomic.Value(bool),
    ) bool {
        const io = global.io();
        const deadline_ns = monotonicNs() +| timeout_ns;
        self.out_mutex.lockUncancelable(io);
        defer self.out_mutex.unlock(io);
        while (!self.ready) {
            if (self.isCancelled(call_cancelled, server_cancelled) or self.reader_done) return false;
            const now_ns = monotonicNs();
            if (now_ns >= deadline_ns) return false;
            thread_compat.waitTimeout(&self.out_cond, io, &self.out_mutex, .{
                .duration = .{
                    .raw = .{ .nanoseconds = @min(deadline_ns - now_ns, 20 * std.time.ns_per_ms) },
                    .clock = .awake,
                },
            }) catch |err| switch (err) {
                error.Timeout => continue,
                else => return false,
            };
        }
        return true;
    }

    fn waitReader(self: *Sandbox, timeout_ns: u64) bool {
        const io = global.io();
        const deadline_ns = monotonicNs() +| timeout_ns;
        self.out_mutex.lockUncancelable(io);
        defer self.out_mutex.unlock(io);
        while (!self.reader_done) {
            const now_ns = monotonicNs();
            if (now_ns >= deadline_ns) return false;
            thread_compat.waitTimeout(&self.out_cond, io, &self.out_mutex, .{
                .duration = .{ .raw = .{ .nanoseconds = deadline_ns - now_ns }, .clock = .awake },
            }) catch return false;
        }
        return true;
    }

    fn outputOffset(self: *const Sandbox) u64 {
        return self.output_base +| @as(u64, @intCast(self.output.items.len));
    }

    fn outputSince(self: *const Sandbox, offset: u64) []const u8 {
        if (offset <= self.output_base) return self.output.items;
        const relative = offset - self.output_base;
        if (relative >= @as(u64, @intCast(self.output.items.len))) return &.{};
        return self.output.items[@intCast(relative)..];
    }
};

/// Drain the child's console (stdout pipe) into the output buffer.
fn sandboxReader(sandbox: *Sandbox, stdout: std.Io.File) void {
    defer sandbox.finishReader();
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = std.posix.read(stdout.handle, &buf) catch break;
        if (n == 0) break;
        sandbox.appendOutput(buf[0..n]);
    }
}

fn monotonicNs() u64 {
    return @intCast(std.Io.Clock.awake.now(global.io()).nanoseconds);
}

fn sleepMs(ms: u32) void {
    std.Io.Clock.Duration.sleep(.{
        .raw = .{ .nanoseconds = @as(u64, ms) * std.time.ns_per_ms },
        .clock = .awake,
    }, global.io()) catch {};
}

fn reapChildThread(pid: std.c.pid_t) void {
    var status: c_int = 0;
    while (std.c.waitpid(pid, &status, 0) < 0) {
        if (std.c.errno(@as(c_int, -1)) != .INTR) break;
    }
}

pub const Server = struct {
    alloc: Allocator,
    /// Io used for child-process management. The global single-threaded
    /// Io cannot allocate, and std.process.spawn allocates the argv and
    /// environment blocks through its Io's allocator.
    proc_io: std.Io,
    /// Base environment (without BOBRVM_EXIT_ON_EOF) for persistent VMs.
    base_environ: ?*const std.process.Environ.Map = null,
    /// Sandbox environment (with BOBRVM_EXIT_ON_EOF=1) for disposable forks.
    child_environ: ?*const std.process.Environ.Map = null,
    /// Optional single-VM scope set by `bobrvm mcp --vm <name-or-id>`.
    scoped_vm: ?[]const u8 = null,
    /// Optional inventory override used by unit tests.
    inventory_roots: ?Inventory.Roots = null,
    sandboxes_mutex: std.Io.Mutex = .init,
    sandboxes_cond: std.Io.Condition = .init,
    sandboxes: [SANDBOX_MAX]SandboxSlot = @splat(.empty),
    next_id: u32 = 1,
    vm_locks: [VM_LOCK_STRIPES]std.Io.Mutex = @splat(.init),
    cancelled: std.atomic.Value(bool) = .init(false),

    pub const ExecOutcome = struct {
        exit_code: i64,
        output: []u8,
    };

    pub fn init(alloc: Allocator, proc_io: std.Io) Server {
        return .{
            .alloc = alloc,
            .proc_io = proc_io,
        };
    }

    pub fn deinit(self: *Server) void {
        self.cancelled.store(true, .release);
        for (&self.sandboxes) |*slot| {
            switch (slot.*) {
                .active => |sandbox| self.destroySandbox(sandbox),
                .empty, .starting => {},
            }
            slot.* = .empty;
        }
    }

    fn loadInventory(self: *const Server, alloc: Allocator) !Inventory {
        if (self.inventory_roots) |roots| return Inventory.load(alloc, roots);
        return Inventory.discover(alloc);
    }

    fn vmLock(self: *Server, canonical_vm_id: []const u8) *std.Io.Mutex {
        const stripe = std.hash.Wyhash.hash(0, canonical_vm_id) % VM_LOCK_STRIPES;
        return &self.vm_locks[stripe];
    }

    fn reserveSlot(self: *Server) ?usize {
        const io = global.io();
        self.sandboxes_mutex.lockUncancelable(io);
        defer self.sandboxes_mutex.unlock(io);
        for (&self.sandboxes, 0..) |*slot, idx| {
            if (slot.* == .empty) {
                slot.* = .starting;
                return idx;
            }
        }
        return null;
    }

    fn releaseStartingSlot(self: *Server, slot_idx: usize) void {
        const io = global.io();
        self.sandboxes_mutex.lockUncancelable(io);
        defer self.sandboxes_mutex.unlock(io);
        if (self.sandboxes[slot_idx] == .starting) self.sandboxes[slot_idx] = .empty;
    }

    fn activateSlot(self: *Server, slot_idx: usize, sandbox: *Sandbox) u32 {
        const io = global.io();
        self.sandboxes_mutex.lockUncancelable(io);
        defer self.sandboxes_mutex.unlock(io);
        const id = self.next_id;
        self.next_id += 1;
        sandbox.id = id;
        self.sandboxes[slot_idx] = .{ .active = sandbox };
        return id;
    }

    /// Reserve the cleanup path before spawning. Neither failed startup nor
    /// forced termination relies on child-side filesystem defers.
    fn reserveForkDir(self: *Server, name: []const u8) ![]const u8 {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var cwd_buf: [1024]u8 = undefined;
        const cwd_ptr = std.c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.NoCwd;
        const cwd = std.mem.span(@as([*:0]u8, @ptrCast(cwd_ptr)));
        const root = (try project.findRoot(arena.allocator(), cwd)) orelse
            return error.NoProjectFile;
        const proj = try project.load(arena.allocator(), root);
        if (proj.engine != .native) return error.UnsupportedEngine;
        if (!project.fileExists(proj.warm_image)) return error.NoWarmState;
        const forks_dir = try std.fs.path.join(arena.allocator(), &.{ proj.state_dir, "forks" });
        try std.Io.Dir.cwd().createDirPath(global.io(), forks_dir);
        const dir = try std.fs.path.join(self.alloc, &.{ forks_dir, name });
        errdefer self.alloc.free(dir);
        try std.Io.Dir.cwd().createDir(global.io(), dir, .default_dir);
        return dir;
    }

    fn startSandbox(self: *Server, call_cancelled: *const std.atomic.Value(bool)) !u32 {
        const slot_idx = self.reserveSlot() orelse return error.TooManySandboxes;
        errdefer self.releaseStartingSlot(slot_idx);

        var random: [16]u8 = undefined;
        self.proc_io.random(&random);
        const fork_name = std.fmt.bytesToHex(random, .lower);
        const dir = try self.reserveForkDir(&fork_name);
        errdefer {
            fork.deleteTree(dir);
            self.alloc.free(dir);
        }

        var exe_buf: [1024]u8 = undefined;
        const exe_len = std.process.executablePath(global.io(), &exe_buf) catch
            return error.Unexpected;
        const exe = exe_buf[0..exe_len];

        const sandbox = try self.alloc.create(Sandbox);
        errdefer self.alloc.destroy(sandbox);
        sandbox.* = .{
            .id = 0,
            .dir = dir,
            .alloc = self.alloc,
            .child = undefined,
            .reader_thread = undefined,
        };
        sandbox.child = std.process.spawn(self.proc_io, .{
            .argv = &.{
                exe,              "fork",       "--isolate-host", "--fork-name", &fork_name,
                "--ready-marker", READY_MARKER,
            },
            .environ_map = self.child_environ,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = if (std.c.getenv("BOBRVM_MCP_DEBUG") != null) .inherit else .ignore,
        }) catch |err| {
            log.err("sandbox spawn failed: {} ({s} fork)", .{ err, exe });
            return error.Unexpected;
        };
        if (sandbox.child.stdin) |stdin| setNonBlocking(stdin.handle);
        var reader_started = false;
        errdefer {
            if (sandbox.child.id) |pid| std.posix.kill(pid, .KILL) catch {};
            if (reader_started) sandbox.reader_thread.join();
            _ = sandbox.child.wait(self.proc_io) catch {};
            sandbox.output.deinit(self.alloc);
        }

        sandbox.reader_thread = std.Thread.spawn(.{}, sandboxReader, .{
            sandbox, sandbox.child.stdout.?,
        }) catch return error.Unexpected;
        reader_started = true;
        if (!sandbox.waitReady(30 * std.time.ns_per_s, call_cancelled, &self.cancelled)) {
            return error.SandboxNotReady;
        }
        return self.activateSlot(slot_idx, sandbox);
    }

    fn acquireSandbox(self: *Server, id: u32) ?*Sandbox {
        const io = global.io();
        self.sandboxes_mutex.lockUncancelable(io);
        defer self.sandboxes_mutex.unlock(io);
        for (self.sandboxes) |slot| {
            switch (slot) {
                .active => |sandbox| {
                    if (sandbox.id == id and !sandbox.stopping) {
                        sandbox.ref_count += 1;
                        return sandbox;
                    }
                },
                .empty, .starting => {},
            }
        }
        return null;
    }

    fn releaseSandbox(self: *Server, sandbox: *Sandbox) void {
        const io = global.io();
        self.sandboxes_mutex.lockUncancelable(io);
        std.debug.assert(sandbox.ref_count > 0);
        sandbox.ref_count -= 1;
        const should_destroy = sandbox.ref_count == 0;
        self.sandboxes_cond.broadcast(io);
        self.sandboxes_mutex.unlock(io);
        if (should_destroy) self.destroySandbox(sandbox);
    }

    fn listSandboxIds(self: *Server, alloc: Allocator) ![]u32 {
        const io = global.io();
        self.sandboxes_mutex.lockUncancelable(io);
        defer self.sandboxes_mutex.unlock(io);
        var ids: std.ArrayListUnmanaged(u32) = .empty;
        errdefer ids.deinit(alloc);
        for (self.sandboxes) |slot| {
            if (slot == .active and !slot.active.stopping) {
                try ids.append(alloc, slot.active.id);
            }
        }
        return ids.toOwnedSlice(alloc);
    }

    fn signalSandboxCancel(self: *Server, id: u32) void {
        const sandbox = self.acquireSandbox(id) orelse return;
        defer self.releaseSandbox(sandbox);
        sandbox.requestCancel();
    }

    fn cancelAllSandboxes(self: *Server) void {
        const io = global.io();
        var targets: [SANDBOX_MAX]?*Sandbox = @splat(null);
        var count: usize = 0;
        self.sandboxes_mutex.lockUncancelable(io);
        for (self.sandboxes) |slot| {
            if (slot == .active) {
                slot.active.ref_count += 1;
                targets[count] = slot.active;
                count += 1;
            }
        }
        self.sandboxes_mutex.unlock(io);
        for (targets[0..count]) |item| {
            const sandbox = item.?;
            sandbox.requestCancel();
            self.releaseSandbox(sandbox);
        }
    }

    fn destroySandbox(self: *Server, sandbox: *Sandbox) void {
        const io = self.proc_io;
        // MCP children treat stdin EOF as a graceful stop. That lets Zig
        // unwind through fork deletion; SIGTERM deliberately exits from its
        // signal handler and cannot run those filesystem defers.
        sandbox.closeStdin(io);
        if (!sandbox.waitReader(2 * std.time.ns_per_s)) {
            // Child.kill uses SIGTERM on POSIX, which a stopped process cannot
            // handle. SIGKILL makes this fallback independent of child progress.
            if (sandbox.child.id) |pid| std.posix.kill(pid, .KILL) catch {};
        }
        sandbox.reader_thread.join();
        if (sandbox.child.id != null) _ = sandbox.child.wait(io) catch {};
        fork.deleteTree(sandbox.dir);
        self.alloc.free(sandbox.dir);
        sandbox.output.deinit(self.alloc);
        self.alloc.destroy(sandbox);
    }

    /// Atomically detach a sandbox slot for stopping so concurrent callers
    /// (such as a cancelled `sandbox_exec`) cannot steal ownership of teardown.
    fn detachSandboxForStop(self: *Server, id: u32) ?*Sandbox {
        const io = global.io();
        self.sandboxes_mutex.lockUncancelable(io);
        defer self.sandboxes_mutex.unlock(io);
        for (&self.sandboxes) |*slot| {
            if (slot.* == .active and slot.active.id == id) {
                const sandbox = slot.active;
                sandbox.stopping = true;
                slot.* = .empty;
                return sandbox;
            }
        }
        return null;
    }

    /// Cancel any active exec on a detached sandbox, wait for in-flight
    /// callers to drop their references, and destroy it completely.
    fn finishStopSandbox(self: *Server, target: *Sandbox) void {
        const io = global.io();
        target.requestCancel();
        const grace_deadline_ns = monotonicNs() +|
            @as(u64, SANDBOX_STOP_GRACE_MS) * std.time.ns_per_ms;
        var forced = false;
        self.sandboxes_mutex.lockUncancelable(io);
        while (target.ref_count > 1) {
            if (!forced and monotonicNs() >= grace_deadline_ns) {
                forced = true;
                // Unlock sandboxes_mutex while forcing the child down so callers
                // finishing their releaseSandbox() never deadlock against us.
                self.sandboxes_mutex.unlock(io);
                if (target.child.id) |pid| std.posix.kill(pid, .KILL) catch {};
                target.closeStdin(self.proc_io);
                target.requestCancel();
                self.sandboxes_mutex.lockUncancelable(io);
                continue;
            }
            thread_compat.waitTimeout(&self.sandboxes_cond, io, &self.sandboxes_mutex, .{
                .duration = .{ .raw = .{ .nanoseconds = 20 * std.time.ns_per_ms }, .clock = .awake },
            }) catch {};
        }
        target.ref_count = 0;
        self.sandboxes_mutex.unlock(io);
        self.destroySandbox(target);
    }

    /// Remove a sandbox from the table, cancel any active exec on it, wait for
    /// in-flight callers to drop their references, and destroy it completely.
    fn stopSandbox(self: *Server, id: u32) bool {
        const target = self.detachSandboxForStop(id) orelse return false;
        self.finishStopSandbox(target);
        return true;
    }

    /// Run a shell script over the sandbox console (serialized per sandbox).
    /// Supports multi-KB scripts via `console_exec.commandPayload`. Callers
    /// destroy the sandbox if completion is uncertain.
    fn execInSandbox(
        self: *Server,
        alloc: Allocator,
        sandbox: *Sandbox,
        command: []const u8,
        timeout_ms: u32,
        call_cancelled: *const std.atomic.Value(bool),
    ) !ExecOutcome {
        const io = global.io();
        sandbox.exec_mutex.lockUncancelable(io);
        defer sandbox.exec_mutex.unlock(io);

        if (sandbox.isCancelled(call_cancelled, &self.cancelled)) return error.ExecCancelled;
        var random: [16]u8 = undefined;
        self.proc_io.random(&random);
        var marker_buf: [48]u8 = undefined;
        const marker_text = console_exec.markerText(&marker_buf, random);

        const payload = try console_exec.commandPayload(alloc, command, marker_text);
        defer alloc.free(payload);

        sandbox.out_mutex.lockUncancelable(io);
        const start_offset = sandbox.outputOffset();
        sandbox.out_mutex.unlock(io);

        const deadline_ns = monotonicNs() +| @as(u64, timeout_ms) * std.time.ns_per_ms;
        try writeSandboxStdin(sandbox, payload, deadline_ns, call_cancelled, &self.cancelled);

        sandbox.out_mutex.lockUncancelable(io);
        defer sandbox.out_mutex.unlock(io);
        while (true) {
            if (sandbox.isCancelled(call_cancelled, &self.cancelled)) return error.ExecCancelled;
            const window = sandbox.outputSince(start_offset);
            if (console_exec.findMarker(window, marker_text)) |result| {
                const captured = try alloc.dupe(
                    u8,
                    console_exec.stripCommandEcho(window[0..result.start], marker_text),
                );
                return .{ .exit_code = result.exit_code, .output = captured };
            }
            if (sandbox.reader_done) return error.SandboxGone;
            const now_ns = monotonicNs();
            if (now_ns >= deadline_ns) return error.ExecTimeout;
            thread_compat.waitTimeout(&sandbox.out_cond, io, &sandbox.out_mutex, .{
                .duration = .{
                    .raw = .{ .nanoseconds = @min(deadline_ns - now_ns, 20 * std.time.ns_per_ms) },
                    .clock = .awake,
                },
            }) catch |err| switch (err) {
                error.Timeout => continue,
                else => return err,
            };
        }
    }
};

fn setNonBlocking(fd: std.posix.fd_t) void {
    const cur = std.c.fcntl(fd, std.c.F.GETFL);
    if (cur == -1) return;
    var flags: std.c.O = @bitCast(@as(u32, @intCast(cur)));
    if (!flags.NONBLOCK) {
        flags.NONBLOCK = true;
        _ = std.c.fcntl(fd, std.c.F.SETFL, @as(u32, @bitCast(flags)));
    }
}

fn ignoreSigpipe() void {
    const ignore_handler = std.posix.Sigaction{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.PIPE, &ignore_handler, null);
}

fn writeSandboxStdin(
    sandbox: *Sandbox,
    data: []const u8,
    deadline_ns: u64,
    call_cancelled: *const std.atomic.Value(bool),
    server_cancelled: *const std.atomic.Value(bool),
) !void {
    ignoreSigpipe();
    const io = global.io();
    var written: usize = 0;
    while (written < data.len) {
        if (sandbox.isCancelled(call_cancelled, server_cancelled)) return error.ExecCancelled;
        const now_ns = monotonicNs();
        if (now_ns >= deadline_ns) return error.ExecTimeout;

        const remaining_ms = (deadline_ns - now_ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
        const slice_ms: c_int = @intCast(@min(remaining_ms, @as(u64, @intCast(WRITE_POLL_SLICE_MS))));

        sandbox.stdin_mutex.lockUncancelable(io);
        defer sandbox.stdin_mutex.unlock(io);
        if (sandbox.isCancelled(call_cancelled, server_cancelled)) return error.ExecCancelled;
        const stdin = sandbox.child.stdin orelse return error.SandboxGone;
        const fd = stdin.handle;
        setNonBlocking(fd);

        var pfd = [_]std.c.pollfd{.{
            .fd = fd,
            .events = std.c.POLL.OUT,
            .revents = 0,
        }};
        const poll_rc = std.c.poll(&pfd, 1, slice_ms);
        if (poll_rc < 0) {
            if (std.c.errno(@as(c_int, -1)) == .INTR) continue;
            return error.SandboxGone;
        }
        if (poll_rc == 0) continue;
        if ((pfd[0].revents & (std.c.POLL.ERR | std.c.POLL.HUP | std.c.POLL.NVAL)) != 0) {
            return error.SandboxGone;
        }
        if ((pfd[0].revents & std.c.POLL.OUT) == 0) continue;

        const rc = std.c.write(fd, data.ptr + written, data.len - written);
        if (rc < 0) {
            const err = std.c.errno(@as(c_int, -1));
            if (err == .INTR or err == .AGAIN) continue;
            return error.SandboxGone;
        }
        if (rc == 0) return error.SandboxGone;
        written += @intCast(rc);
    }
}

const SERVER_INFO =
    \\{"name":"bobrvm","version":"0.1.0"}
;

const VM_PROP_JSON =
    "\"vm\":{\"type\":\"string\",\"description\":\"VM name or ID (CLI name, cli:<name>, App UUID, or app:<UUID>). Optional when server runs with --vm.\"}";

fn vmReqList(comptime scoped: bool, comptime extra: []const u8) []const u8 {
    if (scoped) {
        if (extra.len == 0) return "[]";
        return "[" ++ extra ++ "]";
    }
    if (extra.len == 0) return "[\"vm\"]";
    return "[\"vm\"," ++ extra ++ "]";
}

/// Build the single-line JSON array of MCP tool definitions at comptime.
/// MCP's stdio transport is newline-delimited, so no literal newlines appear.
fn buildToolsJson(comptime scoped: bool) []const u8 {
    return "[" ++
        // 1-5: Disposable project sandboxes (100% backwards-compatible)
        "{\"name\":\"sandbox_start\",\"description\":\"Start a disposable VM sandbox forked from" ++
        " this project's warm state. Resumes an already-booted guest with private CoW disks and" ++
        " memory. Host networking and shared-folder access are disabled. Returns the sandbox id.\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{},\"additionalProperties\":false}}," ++
        "{\"name\":\"sandbox_exec\",\"description\":\"Run a shell command or multi-line script" ++
        " inside a sandbox (up to 64 KiB) and wait for it to finish. Returns console output and" ++
        " exit code. Timeout or cancellation destroys the sandbox.\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
        "\"id\":{\"type\":\"integer\",\"description\":\"sandbox id\"}," ++
        "\"command\":{\"type\":\"string\",\"description\":\"shell script (max 65536 bytes, no NUL)\"}," ++
        "\"timeout_ms\":{\"type\":\"integer\",\"description\":\"max wait in milliseconds (default 30000, max 600000)\"}" ++
        "},\"required\":[\"id\",\"command\"],\"additionalProperties\":false}}," ++
        "{\"name\":\"sandbox_output\",\"description\":\"Read the most recent console output of a" ++
        " sandbox (up to 64 KiB).\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
        "\"id\":{\"type\":\"integer\",\"description\":\"sandbox id\"}" ++
        "},\"required\":[\"id\"],\"additionalProperties\":false}}," ++
        "{\"name\":\"sandbox_list\",\"description\":\"List running project sandboxes.\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{},\"additionalProperties\":false}}," ++
        "{\"name\":\"sandbox_stop\",\"description\":\"Stop a sandbox, including any active" ++
        " command, and delete its private state.\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
        "\"id\":{\"type\":\"integer\",\"description\":\"sandbox id\"}" ++
        "},\"required\":[\"id\"],\"additionalProperties\":false}}," ++
        // 6-14: Unified VM library & lifecycle tools
        "{\"name\":\"vm_list\",\"description\":\"List unified CLI and macOS App VMs with running" ++
        " state, OS type, hardware resources, and control socket info. Filtered to the scoped VM" ++
        " when started with --vm.\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{},\"additionalProperties\":false}}," ++
        "{\"name\":\"vm_info\",\"description\":\"Return detailed metadata, live agent/display" ++
        " status, and named snapshots for a VM.\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++ VM_PROP_JSON ++
        "},\"required\":" ++ vmReqList(scoped, "") ++ ",\"additionalProperties\":false}}," ++
        "{\"name\":\"vm_start\",\"description\":\"Start a configured CLI or Hypervisor-backed" ++
        " App VM in the background and wait briefly for its control socket.\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++ VM_PROP_JSON ++
        "},\"required\":" ++ vmReqList(scoped, "") ++ ",\"additionalProperties\":false}}," ++
        "{\"name\":\"vm_stop\",\"description\":\"Stop a running VM via its control socket.\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++ VM_PROP_JSON ++
        ",\"force\":{\"type\":\"boolean\",\"description\":\"force immediate power-off (default false)\"}" ++
        "},\"required\":" ++ vmReqList(scoped, "") ++ ",\"additionalProperties\":false}}," ++
        "{\"name\":\"vm_suspend\",\"description\":\"Pause/suspend a running VM via its control" ++
        " socket.\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++ VM_PROP_JSON ++
        "},\"required\":" ++ vmReqList(scoped, "") ++ ",\"additionalProperties\":false}}," ++
        "{\"name\":\"vm_snapshot_list\",\"description\":\"List named snapshots for a VM.\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++ VM_PROP_JSON ++
        "},\"required\":" ++ vmReqList(scoped, "") ++ ",\"additionalProperties\":false}}," ++
        "{\"name\":\"vm_snapshot_create\",\"description\":\"Create a named live snapshot of a" ++
        " running VM (compatible with Bobrvm GUI snapshots).\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++ VM_PROP_JSON ++
        ",\"name\":{\"type\":\"string\",\"description\":\"snapshot name (1-128 bytes)\"}," ++
        "\"quiesced\":{\"type\":\"boolean\",\"description\":\"request guest filesystem freeze via QGA before snapshot (default false)\"}" ++
        "},\"required\":" ++ vmReqList(scoped, "\"name\"") ++ ",\"additionalProperties\":false}}," ++
        "{\"name\":\"vm_snapshot_restore\",\"description\":\"Restore a VM to a named snapshot" ++
        " (stops the VM first if running).\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++ VM_PROP_JSON ++
        ",\"name\":{\"type\":\"string\",\"description\":\"snapshot name or UUID\"}" ++
        "},\"required\":" ++ vmReqList(scoped, "\"name\"") ++ ",\"additionalProperties\":false}}," ++
        "{\"name\":\"vm_snapshot_delete\",\"description\":\"Delete a named snapshot from a VM.\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++ VM_PROP_JSON ++
        ",\"name\":{\"type\":\"string\",\"description\":\"snapshot name or UUID\"}" ++
        "},\"required\":" ++ vmReqList(scoped, "\"name\"") ++ ",\"additionalProperties\":false}}," ++
        // 15-17: Execution & bidirectional file transfer
        "{\"name\":\"vm_exec\",\"description\":\"Execute a command or script (up to 64 KiB) in" ++
        " a running VM using QGA first with automatic chunked console fallback. Returns JSON" ++
        " with exit_code, stdout, stderr, and via.\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++ VM_PROP_JSON ++
        ",\"command\":{\"type\":\"string\",\"description\":\"command or shell script (max 65536 bytes, no NUL)\"}," ++
        "\"args\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"optional argv entries (max 128)\"}," ++
        "\"env\":{\"type\":\"object\",\"additionalProperties\":{\"type\":\"string\"},\"description\":\"optional environment variables (max 64)\"}," ++
        "\"timeout_ms\":{\"type\":\"integer\",\"description\":\"max wait in milliseconds (default 30000, max 600000)\"}" ++
        "},\"required\":" ++ vmReqList(scoped, "\"command\"") ++ ",\"additionalProperties\":false}}," ++
        "{\"name\":\"vm_file_read\",\"description\":\"Read a file from inside a running guest VM" ++
        " via QGA (bounded size, UTF-8 or base64).\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++ VM_PROP_JSON ++
        ",\"path\":{\"type\":\"string\",\"description\":\"guest file path\"}," ++
        "\"encoding\":{\"type\":\"string\",\"enum\":[\"utf8\",\"base64\"],\"description\":\"output encoding (default utf8)\"}," ++
        "\"max_bytes\":{\"type\":\"integer\",\"description\":\"maximum bytes to read (default 1048576, max 4194304)\"}" ++
        "},\"required\":" ++ vmReqList(scoped, "\"path\"") ++ ",\"additionalProperties\":false}}," ++
        "{\"name\":\"vm_file_write\",\"description\":\"Write a file into a running guest VM" ++
        " via QGA (or native agent inbox fallback), up to 1 MiB.\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++ VM_PROP_JSON ++
        ",\"path\":{\"type\":\"string\",\"description\":\"destination path inside guest\"}," ++
        "\"content\":{\"type\":\"string\",\"description\":\"file content (UTF-8 or base64)\"}," ++
        "\"encoding\":{\"type\":\"string\",\"enum\":[\"utf8\",\"base64\"],\"description\":\"input encoding (default utf8)\"}" ++
        "},\"required\":" ++ vmReqList(scoped, "\"path\",\"content\"") ++ ",\"additionalProperties\":false}}," ++
        // 18-20: Visual & GUI automation
        "{\"name\":\"vm_screenshot\",\"description\":\"Capture the guest framebuffer as a PNG" ++
        " image block plus JSON metadata (width, height, generation, changed). Pass" ++
        " if_changed_since from a prior generation to skip PNG encoding when unchanged.\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++ VM_PROP_JSON ++
        ",\"region\":{\"type\":\"object\",\"properties\":{" ++
        "\"x\":{\"type\":\"integer\"},\"y\":{\"type\":\"integer\"}," ++
        "\"width\":{\"type\":\"integer\"},\"height\":{\"type\":\"integer\"}" ++
        "},\"required\":[\"x\",\"y\",\"width\",\"height\"],\"additionalProperties\":false," ++
        "\"description\":\"optional crop rectangle\"}," ++
        "\"grid\":{\"type\":\"boolean\",\"description\":\"draw labeled coordinate grid overlay\"}," ++
        "\"grid_step\":{\"type\":\"integer\",\"description\":\"grid line spacing in pixels (16-1024, default 100)\"}," ++
        "\"max_width\":{\"type\":\"integer\",\"description\":\"downscale maximum width in pixels (64-7680)\"}," ++
        "\"if_changed_since\":{\"type\":\"integer\",\"description\":\"skip PNG capture if scanout generation matches\"}" ++
        "},\"required\":" ++ vmReqList(scoped, "") ++ ",\"additionalProperties\":false}}," ++
        "{\"name\":\"vm_input\",\"description\":\"Inject keyboard or pointer input into a running" ++
        " GUI VM.\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++ VM_PROP_JSON ++
        ",\"action\":{\"type\":\"string\",\"enum\":[\"type\",\"key\",\"mouse_move\",\"click\",\"scroll\"],\"description\":\"input action\"}," ++
        "\"text\":{\"type\":\"string\",\"description\":\"UTF-8 text for action=type (max 4096 bytes)\"}," ++
        "\"key\":{\"type\":\"string\",\"description\":\"key or combo for action=key (e.g. Return, Tab, Escape, Ctrl+C)\"}," ++
        "\"x\":{\"type\":\"integer\",\"description\":\"pointer X coordinate (0-7680) for mouse_move/click\"}," ++
        "\"y\":{\"type\":\"integer\",\"description\":\"pointer Y coordinate (0-7680) for mouse_move/click\"}," ++
        "\"button\":{\"type\":\"string\",\"enum\":[\"left\",\"right\",\"middle\"],\"description\":\"mouse button for click (default left)\"}," ++
        "\"count\":{\"type\":\"integer\",\"description\":\"click count 1-3 (default 1)\"}," ++
        "\"dx\":{\"type\":\"integer\",\"description\":\"horizontal scroll delta (-120..120)\"}," ++
        "\"dy\":{\"type\":\"integer\",\"description\":\"vertical scroll delta (-120..120)\"}" ++
        "},\"required\":" ++ vmReqList(scoped, "\"action\"") ++ ",\"additionalProperties\":false}}," ++
        "{\"name\":\"vm_display_set\",\"description\":\"Set a deterministic fixed guest display" ++
        " resolution and scale for reliable visual automation coordinates.\"," ++
        "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++ VM_PROP_JSON ++
        ",\"width\":{\"type\":\"integer\",\"description\":\"display width in pixels (320-7680)\"}," ++
        "\"height\":{\"type\":\"integer\",\"description\":\"display height in pixels (240-4320)\"}," ++
        "\"scale\":{\"type\":\"integer\",\"description\":\"HiDPI scale factor 1-2 (default 1)\"}" ++
        "},\"required\":" ++ vmReqList(scoped, "\"width\",\"height\"") ++ ",\"additionalProperties\":false}}" ++
        "]";
}

const TOOLS_JSON_FULL = buildToolsJson(false);
const TOOLS_JSON_SCOPED = buildToolsJson(true);

const TextContent = struct {
    type: []const u8 = "text",
    text: []const u8,
};

const ImageContent = struct {
    type: []const u8 = "image",
    data: []const u8,
    mimeType: []const u8 = "image/png",
};

const CallResult = struct {
    content: []const TextContent,
    isError: bool = false,
};

fn envelope(alloc: Allocator, id_json: []const u8, result_json: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}\n", .{
        id_json, result_json,
    });
}

fn errorEnvelope(alloc: Allocator, id_json: []const u8, code: i32, message: []const u8) ![]u8 {
    const msg_json = try std.json.Stringify.valueAlloc(alloc, message, .{});
    defer alloc.free(msg_json);
    return std.fmt.allocPrint(
        alloc,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":{s}}}}}\n",
        .{ id_json, code, msg_json },
    );
}

fn textResult(alloc: Allocator, id_json: []const u8, text: []const u8, is_error: bool) ![]u8 {
    const safe_text = try ctl.sanitizeUtf8Lossy(alloc, text);
    defer alloc.free(safe_text);
    const result = try std.json.Stringify.valueAlloc(alloc, CallResult{
        .content = &.{.{ .text = safe_text }},
        .isError = is_error,
    }, .{});
    defer alloc.free(result);
    return envelope(alloc, id_json, result);
}

fn isCallCancelled(
    server: *const Server,
    call_cancelled: *const std.atomic.Value(bool),
) bool {
    return call_cancelled.load(.acquire) or server.cancelled.load(.acquire);
}

fn cancelledResult(alloc: Allocator, id_json: []const u8) ![]u8 {
    return textResult(alloc, id_json, "cancelled", true);
}

fn jsonTextResult(alloc: Allocator, id_json: []const u8, value: anytype, is_error: bool) ![]u8 {
    const payload = try std.json.Stringify.valueAlloc(alloc, value, .{});
    defer alloc.free(payload);
    return textResult(alloc, id_json, payload, is_error);
}

fn screenshotResult(
    alloc: Allocator,
    id_json: []const u8,
    png_b64: []const u8,
    meta_json: []const u8,
) ![]u8 {
    const img_json = try std.json.Stringify.valueAlloc(alloc, ImageContent{
        .data = png_b64,
        .mimeType = "image/png",
    }, .{});
    defer alloc.free(img_json);
    const txt_json = try std.json.Stringify.valueAlloc(alloc, TextContent{
        .text = meta_json,
    }, .{});
    defer alloc.free(txt_json);
    const result = try std.fmt.allocPrint(
        alloc,
        "{{\"content\":[{s},{s}],\"isError\":false}}",
        .{ img_json, txt_json },
    );
    defer alloc.free(result);
    return envelope(alloc, id_json, result);
}

fn initializeResult(server: *const Server, alloc: Allocator) ![]u8 {
    const instructions = if (server.scoped_vm) |target|
        try std.fmt.allocPrint(
            alloc,
            "Bobrvm MCP server scoped to VM '{s}'. All vm_* tools default to '{s}' when vm is" ++
                " omitted; cross-VM and project sandbox access is denied. For GUI automation," ++
                " set a fixed display with vm_display_set and pass if_changed_since to" ++
                " vm_screenshot to avoid redundant PNG encoding.",
            .{ target, target },
        )
    else
        try alloc.dupe(
            u8,
            "Bobrvm MCP server for unified CLI/App VMs and disposable project sandboxes." ++
                " Project sandboxes (sandbox_*) fork from warm state with strict host isolation" ++
                " (no host network or 9p shares) and auto-delete on timeout or cancellation." ++
                " For GUI automation, set a deterministic fixed display via vm_display_set and" ++
                " pass if_changed_since to vm_screenshot to avoid redundant PNG encoding." ++
                " Up to 8 tool calls may run concurrently across independent VMs and sandboxes.",
        );
    defer alloc.free(instructions);
    const inst_json = try std.json.Stringify.valueAlloc(alloc, instructions, .{});
    defer alloc.free(inst_json);
    return std.fmt.allocPrint(
        alloc,
        "{{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{{\"tools\":{{}}}}," ++
            "\"serverInfo\":{s},\"instructions\":{s}}}",
        .{ SERVER_INFO, inst_json },
    );
}

/// Handle one JSON-RPC message; returns the response line (owned by
/// the caller) or null for notifications. Never throws on malformed
/// input — protocol errors become JSON-RPC errors.
pub fn handleMessage(server: *Server, alloc: Allocator, line: []const u8) !?[]u8 {
    return handleMessageWithCancel(server, alloc, line, &never_cancelled);
}

fn handleMessageWithCancel(
    server: *Server,
    alloc: Allocator,
    line: []const u8,
    call_cancelled: *const std.atomic.Value(bool),
) !?[]u8 {
    var no_claimed_stop: ?*Sandbox = null;
    return handleMessageWithContext(server, alloc, line, call_cancelled, &no_claimed_stop);
}

fn handleMessageWithContext(
    server: *Server,
    alloc: Allocator,
    line: []const u8,
    call_cancelled: *const std.atomic.Value(bool),
    claimed_stop: *?*Sandbox,
) !?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch {
        return try errorEnvelope(alloc, "null", -32700, "parse error");
    };
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return try errorEnvelope(alloc, "null", -32600, "invalid request");

    const method_value = root.object.get("method") orelse
        return try errorEnvelope(alloc, "null", -32600, "invalid request");
    if (method_value != .string) return try errorEnvelope(alloc, "null", -32600, "invalid request");
    const method = method_value.string;

    const id_value = root.object.get("id") orelse return null;
    if (id_value != .integer and id_value != .string) {
        return try errorEnvelope(alloc, "null", -32600, "invalid request id");
    }
    const id_json = try std.json.Stringify.valueAlloc(alloc, id_value, .{});
    defer alloc.free(id_json);

    if (std.mem.eql(u8, method, "initialize")) {
        const result = try initializeResult(server, alloc);
        defer alloc.free(result);
        return try envelope(alloc, id_json, result);
    }
    if (std.mem.eql(u8, method, "ping")) {
        return try envelope(alloc, id_json, "{}");
    }
    if (std.mem.eql(u8, method, "tools/list")) {
        const tools = if (server.scoped_vm != null) TOOLS_JSON_SCOPED else TOOLS_JSON_FULL;
        const result = try std.fmt.allocPrint(alloc, "{{\"tools\":{s}}}", .{tools});
        defer alloc.free(result);
        return try envelope(alloc, id_json, result);
    }
    if (std.mem.eql(u8, method, "tools/call")) {
        return try handleToolCall(server, alloc, root, id_json, call_cancelled, claimed_stop);
    }
    return try errorEnvelope(alloc, id_json, -32601, "method not found");
}

const Tool = enum {
    sandbox_start,
    sandbox_exec,
    sandbox_output,
    sandbox_list,
    sandbox_stop,
    vm_list,
    vm_info,
    vm_start,
    vm_stop,
    vm_suspend,
    vm_snapshot_list,
    vm_snapshot_create,
    vm_snapshot_restore,
    vm_snapshot_delete,
    vm_exec,
    vm_file_read,
    vm_file_write,
    vm_screenshot,
    vm_input,
    vm_display_set,
};

const tool_map = std.StaticStringMap(Tool).initComptime(.{
    .{ "sandbox_start", .sandbox_start },
    .{ "sandbox_exec", .sandbox_exec },
    .{ "sandbox_output", .sandbox_output },
    .{ "sandbox_list", .sandbox_list },
    .{ "sandbox_stop", .sandbox_stop },
    .{ "vm_list", .vm_list },
    .{ "vm_info", .vm_info },
    .{ "vm_start", .vm_start },
    .{ "vm_stop", .vm_stop },
    .{ "vm_suspend", .vm_suspend },
    .{ "vm_snapshot_list", .vm_snapshot_list },
    .{ "vm_snapshot_create", .vm_snapshot_create },
    .{ "vm_snapshot_restore", .vm_snapshot_restore },
    .{ "vm_snapshot_delete", .vm_snapshot_delete },
    .{ "vm_exec", .vm_exec },
    .{ "vm_file_read", .vm_file_read },
    .{ "vm_file_write", .vm_file_write },
    .{ "vm_screenshot", .vm_screenshot },
    .{ "vm_input", .vm_input },
    .{ "vm_display_set", .vm_display_set },
});

fn handleToolCall(
    server: *Server,
    alloc: Allocator,
    root: std.json.Value,
    id_json: []const u8,
    call_cancelled: *const std.atomic.Value(bool),
    claimed_stop: *?*Sandbox,
) ![]u8 {
    const params = root.object.get("params") orelse
        return try errorEnvelope(alloc, id_json, -32602, "missing params");
    if (params != .object) return try errorEnvelope(alloc, id_json, -32602, "missing params");
    const name_value = params.object.get("name") orelse
        return try errorEnvelope(alloc, id_json, -32602, "missing tool name");
    if (name_value != .string) return try errorEnvelope(alloc, id_json, -32602, "missing tool name");

    const arguments: ?std.json.ObjectMap = blk: {
        const args = params.object.get("arguments") orelse break :blk null;
        switch (args) {
            .object => |obj| break :blk obj,
            .null => break :blk null,
            else => return try errorEnvelope(alloc, id_json, -32602, "invalid arguments"),
        }
    };
    const tool = tool_map.get(name_value.string) orelse
        return try textResult(alloc, id_json, "unknown tool", true);

    const cancel_flag: *const std.atomic.Value(bool) = if (call_cancelled == &never_cancelled)
        &server.cancelled
    else
        call_cancelled;
    const prev_cancel = ctl.setThreadCancelFlag(cancel_flag);
    defer _ = ctl.setThreadCancelFlag(prev_cancel);

    return switch (tool) {
        .sandbox_start => handleSandboxStart(server, alloc, id_json, call_cancelled),
        .sandbox_exec => handleSandboxExec(server, alloc, id_json, arguments, call_cancelled),
        .sandbox_output => handleSandboxOutput(server, alloc, id_json, arguments),
        .sandbox_list => handleSandboxList(server, alloc, id_json),
        .sandbox_stop => handleSandboxStop(server, alloc, id_json, arguments, claimed_stop),
        .vm_list => handleVmList(server, alloc, id_json, call_cancelled),
        .vm_info => handleVmInfo(server, alloc, id_json, arguments, call_cancelled),
        .vm_start => handleVmStart(server, alloc, id_json, arguments, call_cancelled),
        .vm_stop => handleVmStop(server, alloc, id_json, arguments, call_cancelled),
        .vm_suspend => handleVmSuspend(server, alloc, id_json, arguments, call_cancelled),
        .vm_snapshot_list => handleVmSnapshotList(server, alloc, id_json, arguments, call_cancelled),
        .vm_snapshot_create => handleVmSnapshotCreate(server, alloc, id_json, arguments, call_cancelled),
        .vm_snapshot_restore => handleVmSnapshotRestore(server, alloc, id_json, arguments, call_cancelled),
        .vm_snapshot_delete => handleVmSnapshotDelete(server, alloc, id_json, arguments, call_cancelled),
        .vm_exec => handleVmExec(server, alloc, id_json, arguments, call_cancelled),
        .vm_file_read => handleVmFileRead(server, alloc, id_json, arguments, call_cancelled),
        .vm_file_write => handleVmFileWrite(server, alloc, id_json, arguments, call_cancelled),
        .vm_screenshot => handleVmScreenshot(server, alloc, id_json, arguments, call_cancelled),
        .vm_input => handleVmInput(server, alloc, id_json, arguments, call_cancelled),
        .vm_display_set => handleVmDisplaySet(server, alloc, id_json, arguments, call_cancelled),
    };
}

fn sandboxScopeDenied(server: *const Server, alloc: Allocator, id_json: []const u8) !?[]u8 {
    const scoped = server.scoped_vm orelse return null;
    const text = try std.fmt.allocPrint(
        alloc,
        "access denied: project sandboxes are disabled when server is scoped to VM '{s}'",
        .{scoped},
    );
    defer alloc.free(text);
    return try textResult(alloc, id_json, text, true);
}

fn handleSandboxStart(
    server: *Server,
    alloc: Allocator,
    id_json: []const u8,
    call_cancelled: *const std.atomic.Value(bool),
) ![]u8 {
    if (try sandboxScopeDenied(server, alloc, id_json)) |resp| return resp;
    const sandbox_id = server.startSandbox(call_cancelled) catch |err| {
        const text = try std.fmt.allocPrint(alloc, "cannot start sandbox: {s}", .{@errorName(err)});
        defer alloc.free(text);
        return try textResult(alloc, id_json, text, true);
    };
    const text = try std.fmt.allocPrint(
        alloc,
        "sandbox {d} started (resumed from warm state)",
        .{sandbox_id},
    );
    defer alloc.free(text);
    return try textResult(alloc, id_json, text, false);
}

fn handleSandboxExec(
    server: *Server,
    alloc: Allocator,
    id_json: []const u8,
    arguments: ?std.json.ObjectMap,
    call_cancelled: *const std.atomic.Value(bool),
) ![]u8 {
    if (try sandboxScopeDenied(server, alloc, id_json)) |resp| return resp;
    const args = arguments orelse
        return try textResult(alloc, id_json, "missing arguments", true);
    const id = argInt(args, "id") orelse
        return try textResult(alloc, id_json, "invalid sandbox id", true);
    const command_value = args.get("command") orelse
        return try textResult(alloc, id_json, "missing command", true);
    if (command_value != .string) return try textResult(alloc, id_json, "missing command", true);
    if (command_value.string.len > console_exec.SCRIPT_BYTES_MAX) {
        return try textResult(alloc, id_json, "command exceeds 65536 bytes", true);
    }
    if (std.mem.indexOfScalar(u8, command_value.string, 0) != null) {
        return try textResult(alloc, id_json, "command contains NUL", true);
    }
    const timeout = if (args.contains("timeout_ms"))
        argInt(args, "timeout_ms") orelse
            return try textResult(alloc, id_json, "invalid timeout_ms", true)
    else
        EXEC_TIMEOUT_DEFAULT_MS;

    const sandbox = server.acquireSandbox(id) orelse
        return try textResult(alloc, id_json, "no such sandbox", true);
    const outcome_or_err = server.execInSandbox(
        alloc,
        sandbox,
        command_value.string,
        std.math.clamp(timeout, 1, EXEC_TIMEOUT_MAX_MS),
        call_cancelled,
    );
    // Release sandbox reference BEFORE stopSandbox so teardown never waits on self.
    server.releaseSandbox(sandbox);

    const outcome = outcome_or_err catch |err| {
        if (err == error.CommandTooLong or err == error.InvalidCommand) {
            return try textResult(alloc, id_json, "encoded command exceeds console limits", true);
        }
        _ = server.stopSandbox(id);
        const text = try std.fmt.allocPrint(
            alloc,
            "exec failed: {s}; sandbox stopped and deleted",
            .{@errorName(err)},
        );
        defer alloc.free(text);
        return try textResult(alloc, id_json, text, true);
    };
    defer alloc.free(outcome.output);
    const text = try std.fmt.allocPrint(alloc, "exit code {d}\n{s}", .{
        outcome.exit_code, outcome.output,
    });
    defer alloc.free(text);
    return try textResult(alloc, id_json, text, outcome.exit_code != 0);
}

fn handleSandboxOutput(
    server: *Server,
    alloc: Allocator,
    id_json: []const u8,
    arguments: ?std.json.ObjectMap,
) ![]u8 {
    if (try sandboxScopeDenied(server, alloc, id_json)) |resp| return resp;
    const args = arguments orelse
        return try textResult(alloc, id_json, "missing arguments", true);
    const id = argInt(args, "id") orelse
        return try textResult(alloc, id_json, "invalid sandbox id", true);
    const sandbox = server.acquireSandbox(id) orelse
        return try textResult(alloc, id_json, "no such sandbox", true);
    defer server.releaseSandbox(sandbox);
    const io = global.io();
    sandbox.out_mutex.lockUncancelable(io);
    const copy = blk: {
        defer sandbox.out_mutex.unlock(io);
        const items = sandbox.output.items;
        const tail = @min(items.len, SANDBOX_OUTPUT_TAIL_MAX);
        break :blk try alloc.dupe(u8, items[items.len - tail ..]);
    };
    defer alloc.free(copy);
    return try textResult(alloc, id_json, copy, false);
}

fn handleSandboxList(server: *Server, alloc: Allocator, id_json: []const u8) ![]u8 {
    if (try sandboxScopeDenied(server, alloc, id_json)) |resp| return resp;
    const ids = try server.listSandboxIds(alloc);
    defer alloc.free(ids);
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(alloc);
    for (ids) |id| {
        const entry = try std.fmt.allocPrint(alloc, "sandbox {d}\n", .{id});
        defer alloc.free(entry);
        try text.appendSlice(alloc, entry);
    }
    const body = if (text.items.len == 0) "no sandboxes running" else text.items;
    return try textResult(alloc, id_json, body, false);
}

fn handleSandboxStop(
    server: *Server,
    alloc: Allocator,
    id_json: []const u8,
    arguments: ?std.json.ObjectMap,
    claimed_stop: *?*Sandbox,
) ![]u8 {
    if (try sandboxScopeDenied(server, alloc, id_json)) |resp| return resp;
    const args = arguments orelse
        return try textResult(alloc, id_json, "missing arguments", true);
    const id = argInt(args, "id") orelse
        return try textResult(alloc, id_json, "invalid sandbox id", true);
    if (claimed_stop.*) |target| {
        claimed_stop.* = null;
        server.finishStopSandbox(target);
        return try textResult(alloc, id_json, "sandbox stopped and deleted", false);
    }
    if (server.stopSandbox(id)) {
        return try textResult(alloc, id_json, "sandbox stopped and deleted", false);
    }
    return try textResult(alloc, id_json, "no such sandbox", true);
}

// ---------------------------------------------------------------------------
// Unified VM lookup, strict --vm scoping, and VM JSON projections
// ---------------------------------------------------------------------------

const ResolvedVm = struct {
    inventory: Inventory,
    entry: Inventory.Entry,

    fn deinit(self: *ResolvedVm) void {
        self.inventory.deinit();
    }
};

const ResolveVmResult = union(enum) {
    ok: ResolvedVm,
    err_response: []u8,
};

fn isUuidLike(value: []const u8) bool {
    const raw = if (std.mem.startsWith(u8, value, "app:")) value[4..] else value;
    if (raw.len != 36) return false;
    for (raw, 0..) |b, i| {
        if (i == 8 or i == 13 or i == 18 or i == 23) {
            if (b != '-') return false;
        } else if (!std.ascii.isHex(b)) return false;
    }
    return true;
}

fn matchesScopeLiteral(scoped: []const u8, requested: []const u8) bool {
    if (std.mem.eql(u8, scoped, requested)) return true;
    if (isUuidLike(scoped) and isUuidLike(requested)) {
        const a = if (std.mem.startsWith(u8, scoped, "app:")) scoped[4..] else scoped;
        const b = if (std.mem.startsWith(u8, requested, "app:")) requested[4..] else requested;
        return std.ascii.eqlIgnoreCase(a, b);
    }
    return false;
}

fn scopeDeniedResponse(
    alloc: Allocator,
    id_json: []const u8,
    scoped: []const u8,
    requested: []const u8,
) ![]u8 {
    const msg = try std.fmt.allocPrint(
        alloc,
        "access denied: server is scoped to VM '{s}'; cannot access '{s}'",
        .{ scoped, requested },
    );
    defer alloc.free(msg);
    return textResult(alloc, id_json, msg, true);
}

fn resolveInScope(
    alloc: Allocator,
    id_json: []const u8,
    inv: *const Inventory,
    scoped: []const u8,
    requested_opt: ?[]const u8,
) !union(enum) { ok: Inventory.Entry, err_response: []u8 } {
    const scoped_entry = inv.find(scoped) catch |err| switch (err) {
        error.VmNotFound => {
            if (requested_opt) |req| {
                if (!matchesScopeLiteral(scoped, req)) {
                    return .{ .err_response = try scopeDeniedResponse(alloc, id_json, scoped, req) };
                }
            }
            const msg = try std.fmt.allocPrint(alloc, "VM not found: {s}", .{scoped});
            defer alloc.free(msg);
            return .{ .err_response = try textResult(alloc, id_json, msg, true) };
        },
        error.AmbiguousVmName => {
            const msg = try std.fmt.allocPrint(alloc, "ambiguous scoped VM name: {s}", .{scoped});
            defer alloc.free(msg);
            return .{ .err_response = try textResult(alloc, id_json, msg, true) };
        },
    };
    if (requested_opt) |req| {
        const req_entry = inv.find(req) catch {
            return .{ .err_response = try scopeDeniedResponse(alloc, id_json, scoped, req) };
        };
        if (!std.mem.eql(u8, req_entry.id, scoped_entry.id)) {
            return .{ .err_response = try scopeDeniedResponse(alloc, id_json, scoped, req) };
        }
    }
    return .{ .ok = scoped_entry };
}

fn resolveScopedVm(
    server: *const Server,
    alloc: Allocator,
    id_json: []const u8,
    arguments: ?std.json.ObjectMap,
) !ResolveVmResult {
    const requested_opt: ?[]const u8 = blk: {
        const args = arguments orelse break :blk null;
        if (!args.contains("vm")) break :blk null;
        const vm_str = argNonEmptyString(args, "vm", VM_QUERY_BYTES_MAX) orelse {
            return .{ .err_response = try textResult(alloc, id_json, "invalid vm argument", true) };
        };
        break :blk vm_str;
    };

    var inv = server.loadInventory(alloc) catch |err| {
        if (server.scoped_vm) |scoped| {
            if (requested_opt) |req| {
                if (!matchesScopeLiteral(scoped, req)) {
                    return .{ .err_response = try scopeDeniedResponse(alloc, id_json, scoped, req) };
                }
            }
        }
        const msg = try std.fmt.allocPrint(alloc, "cannot load VM inventory: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return .{ .err_response = try textResult(alloc, id_json, msg, true) };
    };
    var transferred = false;
    defer if (!transferred) inv.deinit();

    if (server.scoped_vm) |scoped| {
        switch (try resolveInScope(alloc, id_json, &inv, scoped, requested_opt)) {
            .ok => |entry| {
                transferred = true;
                return .{ .ok = .{ .inventory = inv, .entry = entry } };
            },
            .err_response => |resp| return .{ .err_response = resp },
        }
    }

    const query = requested_opt orelse {
        return .{ .err_response = try textResult(alloc, id_json, "missing vm argument", true) };
    };
    const entry = inv.find(query) catch |err| {
        const msg = switch (err) {
            error.VmNotFound => try std.fmt.allocPrint(alloc, "VM not found: {s}", .{query}),
            error.AmbiguousVmName => try std.fmt.allocPrint(
                alloc,
                "ambiguous VM name '{s}'; specify full id (cli:<name> or app:<UUID>)",
                .{query},
            ),
        };
        defer alloc.free(msg);
        return .{ .err_response = try textResult(alloc, id_json, msg, true) };
    };
    transferred = true;
    return .{ .ok = .{ .inventory = inv, .entry = entry } };
}

const VmLiveStatusJson = struct {
    running: bool,
    paused: bool,
    qga_connected: bool,
    native_agent_ready: bool,
    guest_ips: []const u8,
    display_width: u32,
    display_height: u32,
    scanout_generation: u64,
};

const VmSummaryJson = struct {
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
    running: bool,
    control_socket_path: []const u8,
    snapshots_dir: []const u8,
    status: ?VmLiveStatusJson = null,
};

const SnapshotJson = struct {
    id: []const u8,
    vm_id: []const u8,
    name: []const u8,
    created_at: []const u8,
    quiesced: bool,
    size_bytes: u64,
};

fn buildVmSummary(entry: Inventory.Entry, status: ?ctl.StatusResponse) VmSummaryJson {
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
        .running = entry.running,
        .control_socket_path = entry.control_socket_path,
        .snapshots_dir = entry.snapshots_dir,
        .status = if (status) |st| .{
            .running = st.running,
            .paused = st.paused,
            .qga_connected = st.qga_connected,
            .native_agent_ready = st.native_agent_ready,
            .guest_ips = st.guest_ips,
            .display_width = st.display_width,
            .display_height = st.display_height,
            .scanout_generation = st.scanout_generation,
        } else null,
    };
}

fn handleVmList(
    server: *Server,
    alloc: Allocator,
    id_json: []const u8,
    call_cancelled: *const std.atomic.Value(bool),
) ![]u8 {
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    var inv = server.loadInventory(alloc) catch |err| {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        const msg = try std.fmt.allocPrint(alloc, "cannot load VM inventory: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    defer inv.deinit();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var list: std.ArrayListUnmanaged(VmSummaryJson) = .empty;
    if (server.scoped_vm) |scoped| {
        if (inv.find(scoped)) |entry| {
            if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
            const status = if (entry.running) ctl.queryStatus(a, entry.control_socket_path) catch null else null;
            if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
            try list.append(a, buildVmSummary(entry, status));
        } else |_| {}
    } else {
        for (inv.entries) |entry| {
            if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
            const status = if (entry.running) ctl.queryStatus(a, entry.control_socket_path) catch null else null;
            if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
            try list.append(a, buildVmSummary(entry, status));
        }
    }
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    return try jsonTextResult(alloc, id_json, list.items, false);
}

fn handleVmInfo(
    server: *Server,
    alloc: Allocator,
    id_json: []const u8,
    arguments: ?std.json.ObjectMap,
    call_cancelled: *const std.atomic.Value(bool),
) ![]u8 {
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    var resolved = switch (try resolveScopedVm(server, alloc, id_json, arguments)) {
        .ok => |v| v,
        .err_response => |resp| return resp,
    };
    defer resolved.deinit();
    const entry = resolved.entry;
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const status = if (entry.running) ctl.queryStatus(a, entry.control_socket_path) catch null else null;
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    var snap_items: std.ArrayListUnmanaged(SnapshotJson) = .empty;
    var snaps_opt: ?Inventory.SnapshotList = Inventory.listSnapshots(alloc, entry.snapshots_dir, entry.raw_id) catch null;
    defer if (snaps_opt) |*s| s.deinit();
    if (snaps_opt) |snaps| {
        for (snaps.records) |rec| {
            try snap_items.append(a, .{
                .id = rec.id,
                .vm_id = rec.vm_id,
                .name = rec.name,
                .created_at = rec.created_at,
                .quiesced = rec.quiesced,
                .size_bytes = rec.size_bytes,
            });
        }
    }

    const payload = .{
        .vm = buildVmSummary(entry, status),
        .config_path = entry.config_path,
        .snapshots = snap_items.items,
    };
    return try jsonTextResult(alloc, id_json, payload, false);
}

fn spawnDetachedVm(
    server: *Server,
    entry_id: []const u8,
    socket_path: []const u8,
    call_cancelled: *const std.atomic.Value(bool),
) !bool {
    var exe_buf: [1024]u8 = undefined;
    const exe_len = std.process.executablePath(global.io(), &exe_buf) catch
        return error.NoExecutable;
    const exe = exe_buf[0..exe_len];

    const child = try std.process.spawn(server.proc_io, .{
        .argv = &.{ exe, "start", entry_id },
        .environ_map = server.base_environ,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    if (child.id) |pid| {
        if (std.Thread.spawn(.{}, reapChildThread, .{pid})) |t| t.detach() else |_| {}
    }

    var waited_ms: u32 = 0;
    while (waited_ms < VM_START_WAIT_MS) : (waited_ms += 50) {
        if (call_cancelled.load(.acquire) or server.cancelled.load(.acquire)) return false;
        if (ctl.isSocketAlive(socket_path)) return true;
        sleepMs(50);
    }
    return false;
}

fn isVmRunning(entry: Inventory.Entry) bool {
    return ctl.isSocketAlive(entry.control_socket_path);
}

fn handleVmStart(
    server: *Server,
    alloc: Allocator,
    id_json: []const u8,
    arguments: ?std.json.ObjectMap,
    call_cancelled: *const std.atomic.Value(bool),
) ![]u8 {
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    var resolved = switch (try resolveScopedVm(server, alloc, id_json, arguments)) {
        .ok => |v| v,
        .err_response => |resp| return resp,
    };
    defer resolved.deinit();
    const entry = resolved.entry;
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    const io = global.io();
    const lock = server.vmLock(entry.id);
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    if (isVmRunning(entry)) {
        return try jsonTextResult(alloc, id_json, .{
            .id = entry.id,
            .name = entry.name,
            .running = true,
            .already_running = true,
            .control_socket_path = entry.control_socket_path,
        }, false);
    }
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    var loaded = Inventory.loadConfig(alloc, entry) catch |err| {
        const msg = if (err == error.UnsupportedBackend)
            try std.fmt.allocPrint(
                alloc,
                "cannot start VM '{s}': backend '{s}' must be started in the Bobrvm app",
                .{ entry.name, entry.backend },
            )
        else
            try std.fmt.allocPrint(alloc, "cannot load VM config: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    loaded.deinit();
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    const ready = spawnDetachedVm(server, entry.id, entry.control_socket_path, call_cancelled) catch |err| {
        const msg = try std.fmt.allocPrint(alloc, "failed to launch VM: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    return try jsonTextResult(alloc, id_json, .{
        .id = entry.id,
        .name = entry.name,
        .started = true,
        .running = ready,
        .control_socket_path = entry.control_socket_path,
    }, false);
}

fn handleVmStop(
    server: *Server,
    alloc: Allocator,
    id_json: []const u8,
    arguments: ?std.json.ObjectMap,
    call_cancelled: *const std.atomic.Value(bool),
) ![]u8 {
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    const force = if (arguments) |args|
        if (args.contains("force"))
            argBool(args, "force") orelse
                return try textResult(alloc, id_json, "invalid force argument", true)
        else
            false
    else
        false;

    var resolved = switch (try resolveScopedVm(server, alloc, id_json, arguments)) {
        .ok => |v| v,
        .err_response => |resp| return resp,
    };
    defer resolved.deinit();
    const entry = resolved.entry;
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    const io = global.io();
    const lock = server.vmLock(entry.id);
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    if (!isVmRunning(entry)) {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        return try textResult(alloc, id_json, "VM is not running", true);
    }
    ctl.stopVm(alloc, entry.control_socket_path, force) catch |err| {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        const msg = try std.fmt.allocPrint(alloc, "cannot stop VM: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    return try jsonTextResult(alloc, id_json, .{
        .id = entry.id,
        .name = entry.name,
        .stopped = true,
        .force = force,
    }, false);
}

fn handleVmSuspend(
    server: *Server,
    alloc: Allocator,
    id_json: []const u8,
    arguments: ?std.json.ObjectMap,
    call_cancelled: *const std.atomic.Value(bool),
) ![]u8 {
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    var resolved = switch (try resolveScopedVm(server, alloc, id_json, arguments)) {
        .ok => |v| v,
        .err_response => |resp| return resp,
    };
    defer resolved.deinit();
    const entry = resolved.entry;
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    const io = global.io();
    const lock = server.vmLock(entry.id);
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    if (!isVmRunning(entry)) {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        return try textResult(alloc, id_json, "VM is not running", true);
    }
    ctl.pauseVm(alloc, entry.control_socket_path) catch |err| {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        const msg = try std.fmt.allocPrint(alloc, "cannot suspend VM: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    return try jsonTextResult(alloc, id_json, .{
        .id = entry.id,
        .name = entry.name,
        .suspended = true,
    }, false);
}

fn handleVmSnapshotList(
    server: *Server,
    alloc: Allocator,
    id_json: []const u8,
    arguments: ?std.json.ObjectMap,
    call_cancelled: *const std.atomic.Value(bool),
) ![]u8 {
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    var resolved = switch (try resolveScopedVm(server, alloc, id_json, arguments)) {
        .ok => |v| v,
        .err_response => |resp| return resp,
    };
    defer resolved.deinit();
    const entry = resolved.entry;
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    var list = Inventory.listSnapshots(alloc, entry.snapshots_dir, entry.raw_id) catch |err| {
        const msg = try std.fmt.allocPrint(alloc, "cannot list snapshots: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    defer list.deinit();

    var items: std.ArrayListUnmanaged(SnapshotJson) = .empty;
    defer items.deinit(alloc);
    for (list.records) |rec| {
        try items.append(alloc, .{
            .id = rec.id,
            .vm_id = rec.vm_id,
            .name = rec.name,
            .created_at = rec.created_at,
            .quiesced = rec.quiesced,
            .size_bytes = rec.size_bytes,
        });
    }
    return try jsonTextResult(alloc, id_json, items.items, false);
}

fn handleVmSnapshotCreate(
    server: *Server,
    alloc: Allocator,
    id_json: []const u8,
    arguments: ?std.json.ObjectMap,
    call_cancelled: *const std.atomic.Value(bool),
) ![]u8 {
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    const args = arguments orelse
        return try textResult(alloc, id_json, "missing arguments", true);
    const snap_name = argSnapshotName(args, "name") orelse
        return try textResult(alloc, id_json, "invalid snapshot name", true);
    const quiesced = if (args.contains("quiesced"))
        argBool(args, "quiesced") orelse
            return try textResult(alloc, id_json, "invalid quiesced argument", true)
    else
        false;

    var resolved = switch (try resolveScopedVm(server, alloc, id_json, arguments)) {
        .ok => |v| v,
        .err_response => |resp| return resp,
    };
    defer resolved.deinit();
    const entry = resolved.entry;
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    const io = global.io();
    const lock = server.vmLock(entry.id);
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    if (!isVmRunning(entry)) {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        return try textResult(alloc, id_json, "VM must be running to create a live snapshot", true);
    }

    var uuid_buf: [36]u8 = undefined;
    const snap_id = Inventory.generateUuidV4(&uuid_buf);
    const snap_dir = try std.fs.path.join(alloc, &.{ entry.snapshots_dir, snap_id });
    defer alloc.free(snap_dir);
    try std.Io.Dir.cwd().createDirPath(io, entry.snapshots_dir);

    var resp = ctl.snapshotCreate(alloc, entry.control_socket_path, .{
        .name = snap_name,
        .dir = snap_dir,
        .vm_id = entry.raw_id,
        .snapshot_id = snap_id,
        .quiesced = quiesced,
    }) catch |err| {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        const msg = try std.fmt.allocPrint(alloc, "snapshot create failed: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    defer resp.deinit(alloc);

    return try jsonTextResult(alloc, id_json, SnapshotJson{
        .id = resp.id,
        .vm_id = resp.vm_id,
        .name = resp.name,
        .created_at = resp.created_at,
        .quiesced = resp.quiesced,
        .size_bytes = resp.size_bytes,
    }, false);
}

fn stopVmBeforeRestore(
    server: *const Server,
    alloc: Allocator,
    socket_path: []const u8,
    call_cancelled: *const std.atomic.Value(bool),
) bool {
    if (isCallCancelled(server, call_cancelled)) return false;
    if (!ctl.isSocketAlive(socket_path)) return true;
    ctl.stopVm(alloc, socket_path, false) catch {};
    var waited_ms: u32 = 0;
    while (waited_ms < VM_STOP_WAIT_MS and ctl.isSocketAlive(socket_path)) : (waited_ms += 50) {
        if (isCallCancelled(server, call_cancelled)) return false;
        sleepMs(50);
    }
    return !ctl.isSocketAlive(socket_path);
}

fn handleVmSnapshotRestore(
    server: *Server,
    alloc: Allocator,
    id_json: []const u8,
    arguments: ?std.json.ObjectMap,
    call_cancelled: *const std.atomic.Value(bool),
) ![]u8 {
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    const args = arguments orelse
        return try textResult(alloc, id_json, "missing arguments", true);
    const query = argNonEmptyString(args, "name", SNAPSHOT_NAME_BYTES_MAX) orelse
        return try textResult(alloc, id_json, "invalid snapshot name", true);

    var resolved = switch (try resolveScopedVm(server, alloc, id_json, arguments)) {
        .ok => |v| v,
        .err_response => |resp| return resp,
    };
    defer resolved.deinit();
    const entry = resolved.entry;
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    const io = global.io();
    const lock = server.vmLock(entry.id);
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    var list = Inventory.listSnapshots(alloc, entry.snapshots_dir, entry.raw_id) catch |err| {
        const msg = try std.fmt.allocPrint(alloc, "cannot list snapshots: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    defer list.deinit();
    const snap = list.find(query) catch |err| {
        const msg = try std.fmt.allocPrint(alloc, "snapshot lookup failed: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    if (!stopVmBeforeRestore(server, alloc, entry.control_socket_path, call_cancelled)) {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        return try textResult(alloc, id_json, "VM did not stop before snapshot restore", true);
    }
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    var loaded = Inventory.loadConfig(alloc, entry) catch |err| {
        const msg = try std.fmt.allocPrint(alloc, "cannot load VM config: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    defer loaded.deinit();
    const cfg = &loaded.config;
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    const state_path = snapshot_directory.restore(alloc, snap.path, .{
        .disks = .{
            if (cfg.disk_read_only) null else cfg.disk_path,
            if (cfg.disk2_read_only) null else cfg.disk2_path,
        },
        .ram_bytes = cfg.memory_mb * 1024 * 1024,
        .vcpu_count = cfg.vcpu_count,
        .block_present = .{ cfg.disk_path != null, cfg.disk2_path != null },
        .gpu_present = cfg.enable_gpu,
    }) catch |err| {
        const msg = try std.fmt.allocPrint(alloc, "snapshot restore failed: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    defer alloc.free(state_path);

    return try jsonTextResult(alloc, id_json, .{
        .vm_id = entry.id,
        .snapshot_id = snap.id,
        .name = snap.name,
        .restored = true,
        .state_path = state_path,
    }, false);
}

fn handleVmSnapshotDelete(
    server: *Server,
    alloc: Allocator,
    id_json: []const u8,
    arguments: ?std.json.ObjectMap,
    call_cancelled: *const std.atomic.Value(bool),
) ![]u8 {
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    const args = arguments orelse
        return try textResult(alloc, id_json, "missing arguments", true);
    const query = argNonEmptyString(args, "name", SNAPSHOT_NAME_BYTES_MAX) orelse
        return try textResult(alloc, id_json, "invalid snapshot name", true);

    var resolved = switch (try resolveScopedVm(server, alloc, id_json, arguments)) {
        .ok => |v| v,
        .err_response => |resp| return resp,
    };
    defer resolved.deinit();
    const entry = resolved.entry;
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    const io = global.io();
    const lock = server.vmLock(entry.id);
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    var list = Inventory.listSnapshots(alloc, entry.snapshots_dir, entry.raw_id) catch |err| {
        const msg = try std.fmt.allocPrint(alloc, "cannot list snapshots: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    defer list.deinit();
    const snap = list.find(query) catch |err| {
        const msg = try std.fmt.allocPrint(alloc, "snapshot lookup failed: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    Inventory.deleteSnapshot(alloc, entry.snapshots_dir, snap.id) catch |err| {
        const msg = try std.fmt.allocPrint(alloc, "snapshot delete failed: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    return try jsonTextResult(alloc, id_json, .{
        .vm_id = entry.id,
        .snapshot_id = snap.id,
        .name = snap.name,
        .deleted = true,
    }, false);
}

fn handleVmExec(
    server: *Server,
    alloc: Allocator,
    id_json: []const u8,
    arguments: ?std.json.ObjectMap,
    call_cancelled: *const std.atomic.Value(bool),
) ![]u8 {
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    const args = arguments orelse
        return try textResult(alloc, id_json, "missing arguments", true);
    const command = argNonEmptyString(args, "command", console_exec.SCRIPT_BYTES_MAX) orelse
        return try textResult(alloc, id_json, "invalid or oversized command (max 65536 bytes)", true);
    const timeout_ms = if (args.contains("timeout_ms"))
        argInt(args, "timeout_ms") orelse
            return try textResult(alloc, id_json, "invalid timeout_ms", true)
    else
        EXEC_TIMEOUT_DEFAULT_MS;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const argv = buildExecArgv(a, command, args) catch |err| {
        return try textResult(alloc, id_json, if (err == error.OutOfMemory) "out of memory" else "invalid args array", true);
    };
    const env = parseExecEnv(a, args) catch |err| {
        return try textResult(alloc, id_json, if (err == error.OutOfMemory) "out of memory" else "invalid env object", true);
    };

    var resolved = switch (try resolveScopedVm(server, alloc, id_json, arguments)) {
        .ok => |v| v,
        .err_response => |resp| return resp,
    };
    defer resolved.deinit();
    const entry = resolved.entry;
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    const io = global.io();
    const lock = server.vmLock(entry.id);
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    if (!isVmRunning(entry)) {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        return try textResult(alloc, id_json, "VM is not running", true);
    }

    var resp = ctl.execCommand(alloc, entry.control_socket_path, .{
        .command = if (argv.len == 0) command else null,
        .argv = argv,
        .env = env,
        .timeout_ms = std.math.clamp(timeout_ms, 1, EXEC_TIMEOUT_MAX_MS),
    }) catch |err| {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        const msg = try std.fmt.allocPrint(alloc, "vm_exec failed: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    defer resp.deinit(alloc);

    const safe_stdout = try ctl.sanitizeUtf8Lossy(alloc, resp.stdout);
    defer alloc.free(safe_stdout);
    const safe_stderr = try ctl.sanitizeUtf8Lossy(alloc, resp.stderr);
    defer alloc.free(safe_stderr);

    return try jsonTextResult(alloc, id_json, .{
        .exit_code = resp.exit_code,
        .stdout = safe_stdout,
        .stderr = safe_stderr,
        .via = @tagName(resp.via),
        .out_truncated = resp.out_truncated,
        .err_truncated = resp.err_truncated,
    }, false);
}

const FileEncoding = enum { utf8, base64 };

fn parseEncoding(args: std.json.ObjectMap) ?FileEncoding {
    const val = args.get("encoding") orelse return .utf8;
    if (val != .string) return null;
    if (std.mem.eql(u8, val.string, "utf8")) return .utf8;
    if (std.mem.eql(u8, val.string, "base64")) return .base64;
    return null;
}

fn handleVmFileRead(
    server: *Server,
    alloc: Allocator,
    id_json: []const u8,
    arguments: ?std.json.ObjectMap,
    call_cancelled: *const std.atomic.Value(bool),
) ![]u8 {
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    const args = arguments orelse
        return try textResult(alloc, id_json, "missing arguments", true);
    const path = argNonEmptyString(args, "path", FILE_PATH_BYTES_MAX) orelse
        return try textResult(alloc, id_json, "invalid file path", true);
    const encoding = parseEncoding(args) orelse
        return try textResult(alloc, id_json, "invalid encoding (expected utf8 or base64)", true);
    const max_bytes: usize = if (args.contains("max_bytes")) blk: {
        const v = argInt(args, "max_bytes") orelse
            return try textResult(alloc, id_json, "invalid max_bytes", true);
        if (v == 0 or v > FILE_READ_LIMIT_BYTES) {
            return try textResult(alloc, id_json, "max_bytes out of range (1..4194304)", true);
        }
        break :blk v;
    } else FILE_READ_DEFAULT_MAX_BYTES;

    var resolved = switch (try resolveScopedVm(server, alloc, id_json, arguments)) {
        .ok => |v| v,
        .err_response => |resp| return resp,
    };
    defer resolved.deinit();
    const entry = resolved.entry;
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    if (!isVmRunning(entry)) {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        return try textResult(alloc, id_json, "VM is not running", true);
    }

    var resp = ctl.fileRead(alloc, entry.control_socket_path, .{
        .guest_path = path,
        .max_bytes = @min(max_bytes, ctl.MAX_FILE_BYTES),
    }) catch |err| {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        const msg = try std.fmt.allocPrint(alloc, "vm_file_read failed: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    defer resp.deinit(alloc);

    if (encoding == .base64) {
        const b64_len = std.base64.standard.Encoder.calcSize(resp.bytes.len);
        const encoded = try alloc.alloc(u8, b64_len);
        defer alloc.free(encoded);
        _ = std.base64.standard.Encoder.encode(encoded, resp.bytes);
        return try jsonTextResult(alloc, id_json, .{
            .path = path,
            .encoding = "base64",
            .size_bytes = resp.bytes.len,
            .truncated = resp.truncated,
            .content = encoded,
        }, false);
    }

    if (!std.unicode.utf8ValidateSlice(resp.bytes)) {
        return try textResult(
            alloc,
            id_json,
            "file contains non-UTF-8 binary data; retry with encoding='base64'",
            true,
        );
    }
    return try jsonTextResult(alloc, id_json, .{
        .path = path,
        .encoding = "utf8",
        .size_bytes = resp.bytes.len,
        .truncated = resp.truncated,
        .content = resp.bytes,
    }, false);
}

fn handleVmFileWrite(
    server: *Server,
    alloc: Allocator,
    id_json: []const u8,
    arguments: ?std.json.ObjectMap,
    call_cancelled: *const std.atomic.Value(bool),
) ![]u8 {
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    const args = arguments orelse
        return try textResult(alloc, id_json, "missing arguments", true);
    const path = argNonEmptyString(args, "path", FILE_PATH_BYTES_MAX) orelse
        return try textResult(alloc, id_json, "invalid file path", true);
    const encoding = parseEncoding(args) orelse
        return try textResult(alloc, id_json, "invalid encoding (expected utf8 or base64)", true);
    const content_val = args.get("content") orelse
        return try textResult(alloc, id_json, "missing content", true);
    if (content_val != .string) return try textResult(alloc, id_json, "invalid content", true);

    var decoded_buf: ?[]u8 = null;
    defer if (decoded_buf) |buf| alloc.free(buf);
    const payload: []const u8 = switch (encoding) {
        .utf8 => blk: {
            if (content_val.string.len > FILE_WRITE_LIMIT_BYTES) {
                return try textResult(alloc, id_json, "content exceeds 1048576 bytes", true);
            }
            break :blk content_val.string;
        },
        .base64 => blk: {
            const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(content_val.string) catch
                return try textResult(alloc, id_json, "invalid base64 content", true);
            if (decoded_len > FILE_WRITE_LIMIT_BYTES) {
                return try textResult(alloc, id_json, "decoded content exceeds 1048576 bytes", true);
            }
            const buf = try alloc.alloc(u8, decoded_len);
            errdefer alloc.free(buf);
            std.base64.standard.Decoder.decode(buf, content_val.string) catch {
                alloc.free(buf);
                return try textResult(alloc, id_json, "invalid base64 content", true);
            };
            decoded_buf = buf;
            break :blk buf;
        },
    };

    var resolved = switch (try resolveScopedVm(server, alloc, id_json, arguments)) {
        .ok => |v| v,
        .err_response => |resp| return resp,
    };
    defer resolved.deinit();
    const entry = resolved.entry;
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    const io = global.io();
    const lock = server.vmLock(entry.id);
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    if (!isVmRunning(entry)) {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        return try textResult(alloc, id_json, "VM is not running", true);
    }

    const resp = ctl.fileWrite(alloc, entry.control_socket_path, .{
        .guest_path = path,
        .bytes = payload,
    }) catch |err| {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        const msg = try std.fmt.allocPrint(alloc, "vm_file_write failed: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    return try jsonTextResult(alloc, id_json, .{
        .path = path,
        .bytes_written = resp.bytes_written,
        .via = @tagName(resp.via),
    }, false);
}

fn handleVmScreenshot(
    server: *Server,
    alloc: Allocator,
    id_json: []const u8,
    arguments: ?std.json.ObjectMap,
    call_cancelled: *const std.atomic.Value(bool),
) ![]u8 {
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    var req = ctl.ScreenshotRequest{};
    if (arguments) |args| {
        if (args.contains("region")) {
            req.region = parseRegion(args.get("region").?) orelse
                return try textResult(alloc, id_json, "invalid screenshot region", true);
        }
        if (args.contains("grid")) {
            req.grid = argBool(args, "grid") orelse
                return try textResult(alloc, id_json, "invalid grid argument", true);
        }
        if (args.contains("grid_step")) {
            const step = argInt(args, "grid_step") orelse
                return try textResult(alloc, id_json, "invalid grid_step", true);
            if (step < SCREENSHOT_GRID_STEP_MIN or step > SCREENSHOT_GRID_STEP_MAX) {
                return try textResult(alloc, id_json, "grid_step out of range (16..1024)", true);
            }
            req.grid_step = step;
        }
        if (args.contains("max_width")) {
            const mw = argInt(args, "max_width") orelse
                return try textResult(alloc, id_json, "invalid max_width", true);
            if (mw < 64 or mw > SCREENSHOT_DIM_MAX) {
                return try textResult(alloc, id_json, "max_width out of range (64..7680)", true);
            }
            req.max_width = mw;
        }
        if (args.contains("if_changed_since")) {
            req.if_changed_since = argU64(args, "if_changed_since") orelse
                return try textResult(alloc, id_json, "invalid if_changed_since", true);
        }
    }

    var resolved = switch (try resolveScopedVm(server, alloc, id_json, arguments)) {
        .ok => |v| v,
        .err_response => |resp| return resp,
    };
    defer resolved.deinit();
    const entry = resolved.entry;
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    if (!isVmRunning(entry)) {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        return try textResult(alloc, id_json, "VM is not running", true);
    }

    var resp = ctl.screenshot(alloc, entry.control_socket_path, req) catch |err| {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        const msg = try std.fmt.allocPrint(alloc, "vm_screenshot failed: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    defer resp.deinit(alloc);

    const meta_json = try std.json.Stringify.valueAlloc(alloc, .{
        .width = resp.width,
        .height = resp.height,
        .generation = resp.generation,
        .changed = resp.changed,
    }, .{});
    defer alloc.free(meta_json);

    if (!resp.changed or resp.png_bytes.len == 0) {
        return try textResult(alloc, id_json, meta_json, false);
    }
    const b64_len = std.base64.standard.Encoder.calcSize(resp.png_bytes.len);
    const png_b64 = try alloc.alloc(u8, b64_len);
    defer alloc.free(png_b64);
    _ = std.base64.standard.Encoder.encode(png_b64, resp.png_bytes);
    return try screenshotResult(alloc, id_json, png_b64, meta_json);
}

fn handleVmInput(
    server: *Server,
    alloc: Allocator,
    id_json: []const u8,
    arguments: ?std.json.ObjectMap,
    call_cancelled: *const std.atomic.Value(bool),
) ![]u8 {
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    const args = arguments orelse
        return try textResult(alloc, id_json, "missing arguments", true);
    const parsed_action = parseInputAction(args) orelse
        return try textResult(alloc, id_json, "invalid vm_input action or parameters", true);

    var resolved = switch (try resolveScopedVm(server, alloc, id_json, arguments)) {
        .ok => |v| v,
        .err_response => |resp| return resp,
    };
    defer resolved.deinit();
    const entry = resolved.entry;
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    const io = global.io();
    const lock = server.vmLock(entry.id);
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    if (!isVmRunning(entry)) {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        return try textResult(alloc, id_json, "VM is not running", true);
    }

    ctl.sendInput(alloc, entry.control_socket_path, parsed_action.action) catch |err| {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        const msg = try std.fmt.allocPrint(alloc, "vm_input failed: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    return try jsonTextResult(alloc, id_json, .{
        .ok = true,
        .action = parsed_action.name,
    }, false);
}

fn handleVmDisplaySet(
    server: *Server,
    alloc: Allocator,
    id_json: []const u8,
    arguments: ?std.json.ObjectMap,
    call_cancelled: *const std.atomic.Value(bool),
) ![]u8 {
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
    const args = arguments orelse
        return try textResult(alloc, id_json, "missing arguments", true);
    const width = argInt(args, "width") orelse
        return try textResult(alloc, id_json, "invalid display width", true);
    const height = argInt(args, "height") orelse
        return try textResult(alloc, id_json, "invalid display height", true);
    if (width < DISPLAY_WIDTH_MIN or width > DISPLAY_WIDTH_MAX) {
        return try textResult(alloc, id_json, "display width out of range (320..7680)", true);
    }
    if (height < DISPLAY_HEIGHT_MIN or height > DISPLAY_HEIGHT_MAX) {
        return try textResult(alloc, id_json, "display height out of range (240..4320)", true);
    }
    const scale: u8 = if (args.contains("scale")) blk: {
        const s = argInt(args, "scale") orelse
            return try textResult(alloc, id_json, "invalid display scale", true);
        if (s < DISPLAY_SCALE_MIN or s > DISPLAY_SCALE_MAX) {
            return try textResult(alloc, id_json, "display scale out of range (1..2)", true);
        }
        break :blk @intCast(s);
    } else 1;
    if (@as(u64, width) * scale > ctl.MAX_DISPLAY_DIM or
        @as(u64, height) * scale > ctl.MAX_DISPLAY_DIM)
    {
        return try textResult(
            alloc,
            id_json,
            "scaled display dimensions out of range (max 7680)",
            true,
        );
    }

    var resolved = switch (try resolveScopedVm(server, alloc, id_json, arguments)) {
        .ok => |v| v,
        .err_response => |resp| return resp,
    };
    defer resolved.deinit();
    const entry = resolved.entry;
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    const io = global.io();
    const lock = server.vmLock(entry.id);
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);

    if (!isVmRunning(entry)) {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        return try textResult(alloc, id_json, "VM is not running", true);
    }

    const resp = ctl.displaySet(alloc, entry.control_socket_path, .{
        .width = width,
        .height = height,
        .scale = scale,
    }) catch |err| {
        if (isCallCancelled(server, call_cancelled)) return try cancelledResult(alloc, id_json);
        const msg = try std.fmt.allocPrint(alloc, "vm_display_set failed: {s}", .{@errorName(err)});
        defer alloc.free(msg);
        return try textResult(alloc, id_json, msg, true);
    };
    return try jsonTextResult(alloc, id_json, .{
        .width = resp.width,
        .height = resp.height,
        .scale = resp.scale,
    }, false);
}

// ---------------------------------------------------------------------------
// Strict JSON argument validators
// ---------------------------------------------------------------------------

fn argInt(args: std.json.ObjectMap, key: []const u8) ?u32 {
    const value = args.get(key) orelse return null;
    if (value != .integer or value.integer < 0) return null;
    return std.math.cast(u32, value.integer);
}

fn argU64(args: std.json.ObjectMap, key: []const u8) ?u64 {
    const value = args.get(key) orelse return null;
    if (value != .integer or value.integer < 0) return null;
    return std.math.cast(u64, value.integer);
}

fn argI32(args: std.json.ObjectMap, key: []const u8) ?i32 {
    const value = args.get(key) orelse return null;
    if (value != .integer) return null;
    return std.math.cast(i32, value.integer);
}

fn argBool(args: std.json.ObjectMap, key: []const u8) ?bool {
    const value = args.get(key) orelse return null;
    if (value != .bool) return null;
    return value.bool;
}

fn argNonEmptyString(args: std.json.ObjectMap, key: []const u8, max_bytes: usize) ?[]const u8 {
    const value = args.get(key) orelse return null;
    if (value != .string) return null;
    if (value.string.len == 0 or value.string.len > max_bytes) return null;
    if (std.mem.indexOfScalar(u8, value.string, 0) != null) return null;
    return value.string;
}

fn argSnapshotName(args: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const name = argNonEmptyString(args, key, SNAPSHOT_NAME_BYTES_MAX) orelse return null;
    if (std.mem.indexOfAny(u8, name, "/\\") != null) return null;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return null;
    return name;
}

fn parseRegion(value: std.json.Value) ?ctl.Region {
    if (value != .object) return null;
    const obj = value.object;
    const x = argInt(obj, "x") orelse return null;
    const y = argInt(obj, "y") orelse return null;
    const w = argInt(obj, "width") orelse return null;
    const h = argInt(obj, "height") orelse return null;
    if (w == 0 or h == 0) return null;
    const right = std.math.add(u32, x, w) catch return null;
    const bottom = std.math.add(u32, y, h) catch return null;
    if (right > SCREENSHOT_DIM_MAX or bottom > SCREENSHOT_DIM_MAX) return null;
    return .{ .x = x, .y = y, .width = w, .height = h };
}

fn buildExecArgv(
    arena: Allocator,
    command: []const u8,
    args: std.json.ObjectMap,
) ![]const []const u8 {
    const val = args.get("args") orelse return &.{};
    if (val != .array) return error.InvalidArgument;
    if (val.array.items.len == 0) return &.{};
    if (val.array.items.len > EXEC_ARGS_MAX) return error.InvalidArgument;
    var out = try arena.alloc([]const u8, val.array.items.len + 1);
    out[0] = command;
    for (val.array.items, 0..) |item, i| {
        if (item != .string or item.string.len > EXEC_ARG_BYTES_MAX) return error.InvalidArgument;
        if (std.mem.indexOfScalar(u8, item.string, 0) != null) return error.InvalidArgument;
        out[i + 1] = item.string;
    }
    return out;
}

fn parseExecEnv(arena: Allocator, args: std.json.ObjectMap) ![]const []const u8 {
    const val = args.get("env") orelse return &.{};
    if (val != .object) return error.InvalidArgument;
    if (val.object.count() > EXEC_ENV_MAX) return error.InvalidArgument;
    var list: std.ArrayListUnmanaged([]const u8) = .empty;
    var iter = val.object.iterator();
    while (iter.next()) |kv| {
        const key = kv.key_ptr.*;
        const v = kv.value_ptr.*;
        if (key.len == 0 or v != .string) return error.InvalidArgument;
        if (std.mem.indexOfAny(u8, key, "=\x00") != null) return error.InvalidArgument;
        if (std.mem.indexOfScalar(u8, v.string, 0) != null) return error.InvalidArgument;
        if (key.len + 1 + v.string.len > EXEC_ENV_BYTES_MAX) return error.InvalidArgument;
        try list.append(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ key, v.string }));
    }
    return list.items;
}

const ParsedInput = struct {
    name: []const u8,
    action: ctl.InputAction,
};

fn parseInputAction(args: std.json.ObjectMap) ?ParsedInput {
    const action_val = args.get("action") orelse return null;
    if (action_val != .string) return null;
    const action = action_val.string;

    if (std.mem.eql(u8, action, "type")) {
        const text = argNonEmptyString(args, "text", INPUT_TEXT_BYTES_MAX) orelse return null;
        return .{ .name = "type", .action = .{ .type_text = text } };
    }
    if (std.mem.eql(u8, action, "key")) {
        const key = argNonEmptyString(args, "key", INPUT_KEY_BYTES_MAX) orelse return null;
        return .{ .name = "key", .action = .{ .key = key } };
    }
    if (std.mem.eql(u8, action, "mouse_move")) {
        const x = argI32(args, "x") orelse return null;
        const y = argI32(args, "y") orelse return null;
        if (x < 0 or x > INPUT_COORD_MAX or y < 0 or y > INPUT_COORD_MAX) return null;
        return .{ .name = "mouse_move", .action = .{ .mouse_move = .{ .x = x, .y = y } } };
    }
    if (std.mem.eql(u8, action, "click")) {
        const x = argI32(args, "x") orelse return null;
        const y = argI32(args, "y") orelse return null;
        if (x < 0 or x > INPUT_COORD_MAX or y < 0 or y > INPUT_COORD_MAX) return null;
        const button: ctl.MouseButton = if (args.get("button")) |b| blk: {
            if (b != .string) return null;
            if (std.mem.eql(u8, b.string, "left")) break :blk .left;
            if (std.mem.eql(u8, b.string, "right")) break :blk .right;
            if (std.mem.eql(u8, b.string, "middle")) break :blk .middle;
            return null;
        } else .left;
        const count: u8 = if (args.contains("count")) blk: {
            const c = argInt(args, "count") orelse return null;
            if (c < 1 or c > INPUT_CLICK_COUNT_MAX) return null;
            break :blk @intCast(c);
        } else 1;
        return .{
            .name = "click",
            .action = .{ .click = .{ .x = x, .y = y, .button = button, .count = count } },
        };
    }
    if (std.mem.eql(u8, action, "scroll")) {
        if (!args.contains("dx") and !args.contains("dy")) return null;
        const dx: i32 = if (args.contains("dx")) argI32(args, "dx") orelse return null else 0;
        const dy: i32 = if (args.contains("dy")) argI32(args, "dy") orelse return null else 0;
        if (dx < -INPUT_SCROLL_MAX or dx > INPUT_SCROLL_MAX) return null;
        if (dy < -INPUT_SCROLL_MAX or dy > INPUT_SCROLL_MAX) return null;
        return .{ .name = "scroll", .action = .{ .scroll = .{ .dx = dx, .dy = dy } } };
    }
    return null;
}

// ---------------------------------------------------------------------------
// CLI entrypoint and concurrent JSON-RPC stdio dispatcher
// ---------------------------------------------------------------------------

const CliOptions = struct {
    help: bool = false,
    scoped_vm: ?[]const u8 = null,
};

fn parseCliArgsSlice(argv: []const []const u8) error{InvalidArgument}!CliOptions {
    var opts = CliOptions{};
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            opts.help = true;
            return opts;
        }
        if (std.mem.eql(u8, arg, "--vm")) {
            i += 1;
            if (i >= argv.len) return error.InvalidArgument;
            if (!validScopeTarget(argv[i])) return error.InvalidArgument;
            opts.scoped_vm = argv[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--vm=")) {
            const target = arg["--vm=".len..];
            if (!validScopeTarget(target)) return error.InvalidArgument;
            opts.scoped_vm = target;
            continue;
        }
        return error.InvalidArgument;
    }
    return opts;
}

fn parseCliArgs(args: *std.process.Args.Iterator) error{InvalidArgument}!CliOptions {
    var opts = CliOptions{};
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            opts.help = true;
            return opts;
        }
        if (std.mem.eql(u8, arg, "--vm")) {
            const target = args.next() orelse return error.InvalidArgument;
            if (!validScopeTarget(target)) return error.InvalidArgument;
            opts.scoped_vm = target;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--vm=")) {
            const target = arg["--vm=".len..];
            if (!validScopeTarget(target)) return error.InvalidArgument;
            opts.scoped_vm = target;
            continue;
        }
        log.err("unknown argument: {s}", .{arg});
        return error.InvalidArgument;
    }
    return opts;
}

fn validScopeTarget(target: []const u8) bool {
    if (target.len == 0 or target.len > VM_QUERY_BYTES_MAX) return false;
    return std.mem.indexOfScalar(u8, target, 0) == null;
}

pub fn execute(
    alloc: Allocator,
    args: *std.process.Args.Iterator,
    environ: std.process.Environ,
) !void {
    const opts = try parseCliArgs(args);
    if (opts.help) {
        printHelp();
        return;
    }

    global.state.init();
    defer global.state.deinit();
    ignoreSigpipe();

    var base_environ = try std.process.Environ.createMap(environ, alloc);
    defer base_environ.deinit();
    // Sandbox children inherit the real environment, plus a private EOF
    // contract that stops their VM and lets fork cleanup unwind normally.
    var child_environ = try std.process.Environ.createMap(environ, alloc);
    defer child_environ.deinit();
    try child_environ.put("BOBRVM_EXIT_ON_EOF", "1");

    var io_impl = std.Io.Threaded.init(alloc, .{ .environ = environ });
    defer io_impl.deinit();
    var server = Server.init(alloc, io_impl.io());
    server.base_environ = &base_environ;
    server.child_environ = &child_environ;
    server.scoped_vm = opts.scoped_vm;
    defer server.deinit();

    const read_buf = try alloc.alloc(u8, LINE_MAX + 1);
    defer alloc.free(read_buf);
    var reader = std.Io.File.stdin().readerStreaming(io_impl.io(), read_buf);
    var write_buf: [8192]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(io_impl.io(), &write_buf);
    try serve(&server, alloc, &reader.interface, &writer.interface);
}

/// Synchronized JSON-RPC stdout writer; tool execution never holds this lock.
const Output = struct {
    writer: *std.Io.Writer,
    mutex: std.Io.Mutex = .init,

    fn send(self: *Output, line: []const u8) !void {
        const io = global.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.writer.writeAll(line);
        try self.writer.flush();
    }
};

const WorkerSlot = struct {
    server: *Server = undefined,
    alloc: Allocator = undefined,
    output: *Output = undefined,
    thread: ?std.Thread = null,
    request: []u8 = &.{},
    id_json: []u8 = &.{},
    sandbox_id: ?u32 = null,
    claimed_stop: ?*Sandbox = null,
    cancelled: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    suppress_response: std.atomic.Value(bool) = .init(false),

    fn start(
        self: *WorkerSlot,
        server: *Server,
        alloc: Allocator,
        output: *Output,
        line: []const u8,
        id: []const u8,
        sandbox_id: ?u32,
        claimed_stop: ?*Sandbox,
    ) !void {
        self.server = server;
        self.alloc = alloc;
        self.output = output;
        self.request = try alloc.dupe(u8, line);
        errdefer {
            alloc.free(self.request);
            self.request = &.{};
        }
        self.id_json = try alloc.dupe(u8, id);
        errdefer {
            alloc.free(self.id_json);
            self.id_json = &.{};
        }
        self.sandbox_id = sandbox_id;
        self.claimed_stop = claimed_stop;
        self.cancelled.store(false, .release);
        self.done.store(false, .release);
        self.suppress_response.store(false, .release);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn join(self: *WorkerSlot) void {
        const thread = self.thread orelse return;
        thread.join();
        self.alloc.free(self.request);
        self.alloc.free(self.id_json);
        self.request = &.{};
        self.id_json = &.{};
        self.sandbox_id = null;
        self.claimed_stop = null;
        self.thread = null;
    }

    fn run(self: *WorkerSlot) void {
        var pending_stop = self.claimed_stop;
        self.claimed_stop = null;
        defer if (pending_stop) |sb| self.server.finishStopSandbox(sb);

        const response = handleMessageWithContext(
            self.server,
            self.alloc,
            self.request,
            &self.cancelled,
            &pending_stop,
        ) catch |err| {
            log.err("MCP tool failed: {}", .{err});
            const failure = errorEnvelope(self.alloc, self.id_json, -32603, "internal error") catch {
                self.done.store(true, .release);
                return;
            };
            defer self.alloc.free(failure);
            if (!self.suppress_response.load(.acquire)) self.output.send(failure) catch {};
            self.done.store(true, .release);
            return;
        };
        if (response) |line| {
            defer self.alloc.free(line);
            if (!self.suppress_response.load(.acquire)) self.output.send(line) catch {};
        }
        self.done.store(true, .release);
    }
};

const WorkerPool = struct {
    server: *Server,
    alloc: Allocator,
    output: *Output,
    slots: [MAX_CONCURRENT_CALLS]WorkerSlot = @splat(.{}),

    fn reapFinished(self: *WorkerPool) void {
        for (&self.slots) |*slot| {
            if (slot.thread != null and slot.done.load(.acquire)) slot.join();
        }
    }

    const CANCEL_REAP_WAIT_MS: u32 = 250;

    fn hasCancelledSlot(self: *const WorkerPool) bool {
        for (&self.slots) |*slot| {
            if (slot.thread != null and slot.cancelled.load(.acquire)) return true;
        }
        return false;
    }

    fn acquireSlot(self: *WorkerPool) ?*WorkerSlot {
        var waited_ms: u32 = 0;
        while (true) {
            self.reapFinished();
            for (&self.slots) |*slot| {
                if (slot.thread == null) return slot;
            }
            if (!self.hasCancelledSlot() or waited_ms >= CANCEL_REAP_WAIT_MS) return null;
            sleepMs(5);
            waited_ms += 5;
        }
    }

    fn cancelRequest(self: *WorkerPool, id_json: []const u8) void {
        self.reapFinished();
        for (&self.slots) |*slot| {
            if (slot.thread != null and std.mem.eql(u8, slot.id_json, id_json)) {
                slot.suppress_response.store(true, .release);
                slot.cancelled.store(true, .release);
                if (slot.sandbox_id) |sid| self.server.signalSandboxCancel(sid);
            }
        }
    }

    fn cancelSandboxExecs(self: *WorkerPool, sandbox_id: u32) void {
        for (&self.slots) |*slot| {
            if (slot.thread != null and slot.sandbox_id == sandbox_id) {
                slot.cancelled.store(true, .release);
            }
        }
        self.server.signalSandboxCancel(sandbox_id);
    }

    fn waitAll(self: *WorkerPool) void {
        for (&self.slots) |*slot| {
            if (slot.thread != null) slot.join();
        }
    }

    fn cancelAll(self: *WorkerPool) void {
        self.server.cancelled.store(true, .release);
        for (&self.slots) |*slot| {
            if (slot.thread != null) {
                slot.suppress_response.store(true, .release);
                slot.cancelled.store(true, .release);
            }
        }
        self.server.cancelAllSandboxes();
        self.waitAll();
    }
};

/// Only integer and string IDs participate in request cancellation.
fn requestId(alloc: Allocator, value: ?std.json.Value) !?[]u8 {
    const id = value orelse return null;
    if (id != .integer and id != .string) return null;
    return try std.json.Stringify.valueAlloc(alloc, id, .{});
}

fn toolSandbox(root: std.json.ObjectMap, name: []const u8) ?u32 {
    const params = root.get("params") orelse return null;
    if (params != .object) return null;
    const tool = params.object.get("name") orelse return null;
    if (tool != .string or !std.mem.eql(u8, tool.string, name)) return null;
    const args = params.object.get("arguments") orelse return null;
    if (args != .object) return null;
    return argInt(args.object, "id");
}

/// Oversized messages terminate the stream: no suffix may become a new request.
fn serve(server: *Server, alloc: Allocator, reader: *std.Io.Reader, writer: *std.Io.Writer) !void {
    var output = Output{ .writer = writer };
    var pool = WorkerPool{ .server = server, .alloc = alloc, .output = &output };
    errdefer pool.cancelAll();

    while (try reader.takeDelimiter('\n')) |line| {
        if (line.len > LINE_MAX) return error.StreamTooLong;
        pool.reapFinished();
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch {
            try output.send("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"parse error\"}}\n");
            continue;
        };
        defer parsed.deinit();
        if (parsed.value == .object and
            try dispatchControl(&pool, parsed.value.object, line)) continue;
        if (try handleMessage(server, alloc, line)) |response| {
            defer alloc.free(response);
            try output.send(response);
        }
    }
    pool.waitAll();
}

/// Dispatch `notifications/cancelled` and concurrent `tools/call` workers.
fn dispatchControl(pool: *WorkerPool, root: std.json.ObjectMap, line: []const u8) !bool {
    const method = root.get("method") orelse return false;
    if (method != .string) return false;

    if (std.mem.eql(u8, method.string, "notifications/cancelled")) {
        if (root.contains("id")) return false;
        const params = root.get("params") orelse return true;
        if (params != .object) return true;
        const id = (try requestId(pool.alloc, params.object.get("requestId"))) orelse return true;
        defer pool.alloc.free(id);
        pool.cancelRequest(id);
        return true;
    }

    if (!std.mem.eql(u8, method.string, "tools/call")) return false;
    const id = (try requestId(pool.alloc, root.get("id"))) orelse return false;
    defer pool.alloc.free(id);

    const slot = pool.acquireSlot() orelse {
        const busy = try textResult(
            pool.alloc,
            id,
            "too many concurrent tool calls (max 8); cancel one or wait for a response",
            true,
        );
        defer pool.alloc.free(busy);
        try pool.output.send(busy);
        return true;
    };
    var claimed_stop: ?*Sandbox = null;
    if (pool.server.scoped_vm == null) {
        if (toolSandbox(root, "sandbox_stop")) |stop_id| {
            claimed_stop = pool.server.detachSandboxForStop(stop_id);
            pool.cancelSandboxExecs(stop_id);
            if (claimed_stop) |sb| sb.requestCancel();
        }
    }
    errdefer if (claimed_stop) |sb| pool.server.finishStopSandbox(sb);
    try slot.start(
        pool.server,
        pool.alloc,
        pool.output,
        line,
        id,
        toolSandbox(root, "sandbox_exec"),
        claimed_stop,
    );
    return true;
}

fn printHelp() void {
    const help =
        \\Usage: bobrvm mcp [--vm <name-or-id>]
        \\
        \\Serve the Model Context Protocol over stdio, exposing unified CLI/App
        \\VMs, guest execution/file/screenshot/input automation, and disposable
        \\project sandboxes forked from warm state.
        \\
        \\Options:
        \\  --vm <name-or-id>  Scope this MCP server to a single VM; blocks access
        \\                     to other VMs and project sandboxes.
        \\  -h, --help         Show this help message.
        \\
        \\Add to an agent's MCP config, e.g. .mcp.json:
        \\  {"mcpServers": {"bobrvm": {"command": "bobrvm", "args": ["mcp"]}}}
        \\
        \\Tools:
        \\  Sandboxes:  sandbox_start, sandbox_exec, sandbox_output, sandbox_list, sandbox_stop
        \\  Library:    vm_list, vm_info, vm_start, vm_stop, vm_suspend
        \\  Snapshots:  vm_snapshot_list, vm_snapshot_create, vm_snapshot_restore, vm_snapshot_delete
        \\  Guest/GUI:  vm_exec, vm_file_read, vm_file_write, vm_screenshot, vm_input, vm_display_set
        \\
    ;
    _ = std.c.write(std.posix.STDOUT_FILENO, help.ptr, help.len);
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectResponse(server: *Server, line: []const u8, needle: []const u8) !void {
    const response = (try handleMessage(server, testing.allocator, line)) orelse
        return error.TestUnexpectedResult;
    defer testing.allocator.free(response);
    try testing.expect(std.mem.indexOf(u8, response, needle) != null);
}

fn writeTestFile(dir: std.Io.Dir, path: []const u8, bytes: []const u8) !void {
    const file = try dir.createFile(global.io(), path, .{});
    defer file.close(global.io());
    try file.writeStreamingAll(global.io(), bytes);
}

test "mcp: protocol handshake, tool list, and errors" {
    var server = Server.init(testing.allocator, global.io());
    defer server.deinit();

    try expectResponse(&server, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"}", "\"protocolVersion\":\"2024-11-05\"");
    try expectResponse(&server, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"}", "\"instructions\":");
    try expectResponse(&server, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"}", "if_changed_since");
    try expectResponse(&server, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}", "sandbox_exec");
    try expectResponse(&server, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}", "vm_screenshot");
    try expectResponse(&server, "{\"jsonrpc\":\"2.0\",\"id\":\"s1\",\"method\":\"ping\"}", "\"id\":\"s1\"");
    try expectResponse(&server, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"nope\"}", "-32601");
    try expectResponse(&server, "not json", "-32700");

    // Notifications never get responses.
    const none = try handleMessage(&server, testing.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    try testing.expect(none == null);

    // Tool calls against unknown sandboxes fail as tool errors, not protocol errors.
    try expectResponse(
        &server,
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"sandbox_exec\",\"arguments\":{\"id\":9,\"command\":\"true\"}}}",
        "no such sandbox",
    );
    try expectResponse(
        &server,
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"sandbox_list\"}}",
        "no sandboxes",
    );
}

test "mcp: tools/list schemas parse as valid JSON for full and scoped modes" {
    const expected_tools = [_][]const u8{
        "sandbox_start",
        "sandbox_exec",
        "sandbox_output",
        "sandbox_list",
        "sandbox_stop",
        "vm_list",
        "vm_info",
        "vm_start",
        "vm_stop",
        "vm_suspend",
        "vm_snapshot_list",
        "vm_snapshot_create",
        "vm_snapshot_restore",
        "vm_snapshot_delete",
        "vm_exec",
        "vm_file_read",
        "vm_file_write",
        "vm_screenshot",
        "vm_input",
        "vm_display_set",
    };

    for ([_]?[]const u8{ null, "devbox" }) |scope| {
        var server = Server.init(testing.allocator, global.io());
        defer server.deinit();
        server.scoped_vm = scope;

        const resp = (try handleMessage(
            &server,
            testing.allocator,
            "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/list\"}",
        )).?;
        defer testing.allocator.free(resp);
        // Must be exactly one newline-delimited JSON line.
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, resp, "\n"));

        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, resp, .{});
        defer parsed.deinit();
        const tools = parsed.value.object.get("result").?.object.get("tools").?.array.items;
        try testing.expectEqual(expected_tools.len, tools.len);

        for (expected_tools, 0..) |name, i| {
            const obj = tools[i].object;
            try testing.expectEqualStrings(name, obj.get("name").?.string);
            try testing.expect(obj.get("description").?.string.len > 0);
            const schema = obj.get("inputSchema").?.object;
            try testing.expectEqualStrings("object", schema.get("type").?.string);
            if (std.mem.eql(u8, name, "vm_info")) {
                const req = schema.get("required").?.array.items;
                try testing.expectEqual(@as(usize, if (scope == null) 1 else 0), req.len);
            }
        }
    }
}

test "mcp: --vm scoping filters vm_list and blocks cross-VM and sandbox access" {
    const io = global.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cli");
    try tmp.dir.createDirPath(io, "app");
    try tmp.dir.createDirPath(io, "snaps-cli");
    try tmp.dir.createDirPath(io, "snaps-app");
    try tmp.dir.createDirPath(io, "run");

    const uuid = "01234567-89AB-CDEF-0123-456789ABCDEF";
    try writeTestFile(tmp.dir, "cli/alpha.json", "{\"name\":\"alpha\",\"memory_mb\":1024,\"vcpu_count\":2}");
    try writeTestFile(tmp.dir, "cli/beta.json", "{\"name\":\"beta\",\"memory_mb\":2048,\"vcpu_count\":4}");
    try writeTestFile(
        tmp.dir,
        "app/" ++ uuid ++ ".json",
        "{\"id\":\"" ++ uuid ++ "\",\"name\":\"gui-vm\",\"memoryBytes\":2147483648,\"vcpuCount\":4}",
    );

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const cli_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "cli" });
    defer testing.allocator.free(cli_root);
    const app_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "app" });
    defer testing.allocator.free(app_root);
    const snaps_cli = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "snaps-cli" });
    defer testing.allocator.free(snaps_cli);
    const snaps_app = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "snaps-app" });
    defer testing.allocator.free(snaps_app);
    const run_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "run" });
    defer testing.allocator.free(run_root);

    var server = Server.init(testing.allocator, io);
    defer server.deinit();
    server.inventory_roots = .{
        .cli = cli_root,
        .app = app_root,
        .cli_snapshots = snaps_cli,
        .app_snapshots = snaps_app,
        .run_dir = run_root,
    };
    server.scoped_vm = "alpha";

    // Scoped initialize mentions the target VM.
    try expectResponse(&server, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"}", "scoped to VM 'alpha'");

    // vm_list only returns alpha, never beta or gui-vm.
    const list_resp = (try handleMessage(
        &server,
        testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_list\",\"arguments\":{}}}",
    )).?;
    defer testing.allocator.free(list_resp);
    try testing.expect(std.mem.indexOf(u8, list_resp, "cli:alpha") != null);
    try testing.expect(std.mem.indexOf(u8, list_resp, "cli:beta") == null);
    try testing.expect(std.mem.indexOf(u8, list_resp, "gui-vm") == null);

    // vm_info succeeds when vm is omitted or matches alpha / cli:alpha.
    try expectResponse(
        &server,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_info\",\"arguments\":{}}}",
        "cli:alpha",
    );
    try expectResponse(
        &server,
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_info\",\"arguments\":{\"vm\":\"cli:alpha\"}}}",
        "cli:alpha",
    );

    // Cross-VM access is strictly denied.
    try expectResponse(
        &server,
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_info\",\"arguments\":{\"vm\":\"beta\"}}}",
        "access denied",
    );
    try expectResponse(
        &server,
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_exec\",\"arguments\":{\"vm\":\"gui-vm\",\"command\":\"id\"}}}",
        "access denied",
    );
    try expectResponse(
        &server,
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_screenshot\",\"arguments\":{\"vm\":\"nonexistent\"}}}",
        "access denied",
    );

    // Project sandboxes are denied in single-VM scoped mode.
    try expectResponse(
        &server,
        "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"sandbox_start\"}}",
        "access denied",
    );
    try expectResponse(
        &server,
        "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"sandbox_list\"}}",
        "access denied",
    );

    // Unresolved scoped VM still blocks cross-VM access cleanly.
    server.scoped_vm = "test-scope";
    try expectResponse(
        &server,
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_info\",\"arguments\":{\"vm\":\"alpha\"}}}",
        "access denied",
    );
    try expectResponse(
        &server,
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_info\",\"arguments\":{\"vm\":\"test-scope\"}}}",
        "VM not found",
    );
}

test "mcp: split readiness marker is removed from guest output" {
    var sandbox = Sandbox{
        .id = 7,
        .alloc = testing.allocator,
        .child = undefined,
        .reader_thread = undefined,
    };
    defer sandbox.output.deinit(testing.allocator);

    sandbox.appendOutput("guest prefix\x1eBOBRVM_");
    try testing.expect(!sandbox.ready);
    sandbox.appendOutput("READY\x1eguest suffix");

    try testing.expect(sandbox.ready);
    try testing.expectEqualStrings("guest prefixguest suffix", sandbox.output.items);
}

test "mcp: rejects out-of-range ids and console control input" {
    var server = Server.init(testing.allocator, global.io());
    defer server.deinit();
    for ([_][]const u8{ "sandbox_exec", "sandbox_output", "sandbox_stop" }) |tool| {
        const request = try std.fmt.allocPrint(testing.allocator,
            \\{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"{s}",
            \\"arguments":{{"id":4294967296,"command":"true"}}}}}}
        , .{tool});
        defer testing.allocator.free(request);
        try expectResponse(&server, request, "invalid sandbox id");
    }
    try expectResponse(&server,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"sandbox_exec",
        \\"arguments":{"id":1,"command":"true\u0000exit"}}}
    , "command contains NUL");
    try expectResponse(&server,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"sandbox_exec",
        \\"arguments":{"id":1,"command":"true","timeout_ms":"fast"}}}
    , "invalid timeout_ms");
}

test "mcp: sandbox_exec accepts >768 byte commands up to 64 KiB and rejects oversized" {
    var server = Server.init(testing.allocator, global.io());
    defer server.deinit();

    const medium = try testing.allocator.alloc(u8, 2048);
    defer testing.allocator.free(medium);
    @memset(medium, 'a');
    const medium_req = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"sandbox_exec\",\"arguments\":{{\"id\":1,\"command\":\"{s}\"}}}}}}",
        .{medium},
    );
    defer testing.allocator.free(medium_req);
    // Passes length validation (>768 B allowed) and reaches sandbox lookup.
    try expectResponse(&server, medium_req, "no such sandbox");

    const huge = try testing.allocator.alloc(u8, console_exec.SCRIPT_BYTES_MAX + 1);
    defer testing.allocator.free(huge);
    @memset(huge, 'b');
    const huge_req = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{{\"name\":\"sandbox_exec\",\"arguments\":{{\"id\":1,\"command\":\"{s}\"}}}}}}",
        .{huge},
    );
    defer testing.allocator.free(huge_req);
    try expectResponse(&server, huge_req, "command exceeds 65536 bytes");
}

test "mcp: validates vm_exec, file, screenshot, input, display, and snapshot arguments" {
    var server = Server.init(testing.allocator, global.io());
    defer server.deinit();
    server.inventory_roots = .{};

    // vm_file_read invalid encoding & max_bytes
    try expectResponse(&server,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"vm_file_read","arguments":{"vm":"a","path":"/etc/hosts","encoding":"hex"}}}
    , "invalid encoding");
    try expectResponse(&server,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"vm_file_read","arguments":{"vm":"a","path":"/etc/hosts","max_bytes":99999999}}}
    , "max_bytes out of range");

    // vm_file_write invalid base64
    try expectResponse(&server,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"vm_file_write","arguments":{"vm":"a","path":"/tmp/x","encoding":"base64","content":"***not-base64***"}}}
    , "invalid base64");

    // vm_screenshot region bounds overflow / invalid max_width / grid_step
    try expectResponse(&server,
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"vm_screenshot","arguments":{"vm":"a","region":{"x":7000,"y":0,"width":2000,"height":100}}}}
    , "invalid screenshot region");
    try expectResponse(&server,
        \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"vm_screenshot","arguments":{"vm":"a","max_width":10}}}
    , "max_width out of range");
    try expectResponse(&server,
        \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"vm_screenshot","arguments":{"vm":"a","grid_step":5}}}
    , "grid_step out of range");

    // vm_input bounds validation
    try expectResponse(&server,
        \\{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"vm_input","arguments":{"vm":"a","action":"click","x":-1,"y":10}}}
    , "invalid vm_input");
    try expectResponse(&server,
        \\{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"vm_input","arguments":{"vm":"a","action":"click","x":10,"y":10,"count":9}}}
    , "invalid vm_input");
    try expectResponse(&server,
        \\{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"vm_input","arguments":{"vm":"a","action":"scroll","dx":99999}}}
    , "invalid vm_input");

    // vm_display_set bounds
    try expectResponse(&server,
        \\{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"vm_display_set","arguments":{"vm":"a","width":100,"height":800}}}
    , "display width out of range");
    try expectResponse(&server,
        \\{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"vm_display_set","arguments":{"vm":"a","width":1280,"height":800,"scale":8}}}
    , "display scale out of range");

    // vm_snapshot_create path traversal rejected
    try expectResponse(&server,
        \\{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"vm_snapshot_create","arguments":{"vm":"a","name":"../escape"}}}
    , "invalid snapshot name");

    // vm_exec bad env key containing '='
    try expectResponse(&server,
        \\{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{"name":"vm_exec","arguments":{"vm":"a","command":"ls","env":{"A=B":"1"}}}}
    , "invalid env object");
}

test "mcp: screenshotResult emits native MCP image and metadata text blocks" {
    const resp = try screenshotResult(
        testing.allocator,
        "42",
        "iVBORw0KGgo=",
        "{\"width\":1280,\"height\":800,\"generation\":7,\"changed\":true}",
    );
    defer testing.allocator.free(resp);

    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, resp, .{});
    defer parsed.deinit();
    const content = parsed.value.object.get("result").?.object.get("content").?.array.items;
    try testing.expectEqual(@as(usize, 2), content.len);
    try testing.expectEqualStrings("image", content[0].object.get("type").?.string);
    try testing.expectEqualStrings("image/png", content[0].object.get("mimeType").?.string);
    try testing.expectEqualStrings("iVBORw0KGgo=", content[0].object.get("data").?.string);
    try testing.expectEqualStrings("text", content[1].object.get("type").?.string);
    try testing.expect(std.mem.indexOf(u8, content[1].object.get("text").?.string, "\"generation\":7") != null);
}

test "mcp: concurrent dispatch executes multiple tool calls with serialized stdout" {
    var server = Server.init(testing.allocator, global.io());
    defer server.deinit();
    server.inventory_roots = .{};

    var input: std.ArrayListUnmanaged(u8) = .empty;
    defer input.deinit(testing.allocator);
    const total_calls: usize = 6;
    for (1..total_calls + 1) |i| {
        const line = try std.fmt.allocPrint(
            testing.allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":\"vm_list\",\"arguments\":{{}}}}}}\n",
            .{i},
        );
        defer testing.allocator.free(line);
        try input.appendSlice(testing.allocator, line);
    }

    var reader = std.Io.Reader.fixed(input.items);
    var writer = std.Io.Writer.Allocating.init(testing.allocator);
    defer writer.deinit();
    try serve(&server, testing.allocator, &reader, &writer.writer);

    var seen: [total_calls]bool = @splat(false);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, writer.written(), "\n"), '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
        defer parsed.deinit();
        const id: usize = @intCast(parsed.value.object.get("id").?.integer);
        try testing.expect(id >= 1 and id <= total_calls);
        try testing.expect(!seen[id - 1]);
        seen[id - 1] = true;
        count += 1;
    }
    try testing.expectEqual(total_calls, count);
}

test "mcp: stream emits complete responses and stops on oversized requests" {
    var server = Server.init(testing.allocator, global.io());
    defer server.deinit();
    const ping = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"ping\"}\n";
    var reader = std.Io.Reader.fixed(ping ++ ping);
    var writer = std.Io.Writer.Allocating.init(testing.allocator);
    defer writer.deinit();
    try serve(&server, testing.allocator, &reader, &writer.writer);
    const response = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{}}\n";
    try testing.expectEqualStrings(response ++ response, writer.written());

    const oversized = try testing.allocator.alloc(u8, LINE_MAX + 1 + ping.len);
    defer testing.allocator.free(oversized);
    @memset(oversized[0 .. LINE_MAX + 1], ' ');
    @memcpy(oversized[LINE_MAX + 1 ..], ping);
    reader = std.Io.Reader.fixed(oversized);
    try testing.expectError(
        error.StreamTooLong,
        serve(&server, testing.allocator, &reader, &writer.writer),
    );
    try testing.expectEqualStrings(response ++ response, writer.written());
}

test "mcp: CLI arg parsing handles --vm and rejects invalid flags" {
    const empty = try parseCliArgsSlice(&.{});
    try testing.expect(!empty.help);
    try testing.expect(empty.scoped_vm == null);

    const help = try parseCliArgsSlice(&.{"--help"});
    try testing.expect(help.help);

    const separate = try parseCliArgsSlice(&.{ "--vm", "devbox" });
    try testing.expectEqualStrings("devbox", separate.scoped_vm.?);

    const equals = try parseCliArgsSlice(&.{"--vm=01234567-89AB-CDEF-0123-456789ABCDEF"});
    try testing.expectEqualStrings("01234567-89AB-CDEF-0123-456789ABCDEF", equals.scoped_vm.?);

    try testing.expectError(error.InvalidArgument, parseCliArgsSlice(&.{"--vm"}));
    try testing.expectError(error.InvalidArgument, parseCliArgsSlice(&.{"--vm="}));
    try testing.expectError(error.InvalidArgument, parseCliArgsSlice(&.{ "--vm", "a\x00b" }));
    try testing.expectError(error.InvalidArgument, parseCliArgsSlice(&.{"--unknown"}));
}

test "mcp: enforces SANDBOX_MAX slot cap and releases failed startups" {
    var server = Server.init(testing.allocator, global.io());
    defer server.deinit();

    var reserved: [SANDBOX_MAX]usize = undefined;
    for (&reserved) |*slot| {
        slot.* = server.reserveSlot() orelse return error.TestUnexpectedResult;
    }
    try testing.expect(server.reserveSlot() == null);

    server.releaseStartingSlot(reserved[0]);
    const reused = server.reserveSlot() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(reserved[0], reused);

    for (reserved) |slot| server.releaseStartingSlot(slot);
}

test "mcp: vm_snapshot_list and vm_snapshot_delete manage real snapshot metadata" {
    const io = global.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cli");
    try tmp.dir.createDirPath(io, "snapshots");
    try tmp.dir.createDirPath(io, "run");
    try writeTestFile(tmp.dir, "cli/snapbox.json", "{\"name\":\"snapbox\",\"memory_mb\":1024,\"vcpu_count\":2}");

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const cli_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "cli" });
    defer testing.allocator.free(cli_root);
    const snaps_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "snapshots" });
    defer testing.allocator.free(snaps_root);
    const run_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "run" });
    defer testing.allocator.free(run_root);

    var server = Server.init(testing.allocator, io);
    defer server.deinit();
    server.inventory_roots = .{
        .cli = cli_root,
        .cli_snapshots = snaps_root,
        .run_dir = run_root,
    };

    // Resolve entry to find its snapshots_dir, then create a test snapshot inside a temp subdir.
    var inv = try server.loadInventory(testing.allocator);
    defer inv.deinit();
    const entry = try inv.find("snapbox");
    const snap_id = "11111111-2222-4333-8444-555555555555";
    const snap_dir = try std.fs.path.join(testing.allocator, &.{ entry.snapshots_dir, snap_id });
    defer testing.allocator.free(snap_dir);
    try std.Io.Dir.cwd().createDirPath(io, snap_dir);
    defer Inventory.deleteSnapshot(testing.allocator, entry.snapshots_dir, snap_id) catch {};

    try Inventory.writeSnapshotMetadata(testing.allocator, snap_dir, .{
        .id = snap_id,
        .vm_id = entry.raw_id,
        .name = "before-upgrade",
        .created_at = "2026-12-11T12:00:00Z",
        .quiesced = true,
        .size_bytes = 4096,
        .path = snap_dir,
    });

    try expectResponse(
        &server,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_snapshot_list\",\"arguments\":{\"vm\":\"snapbox\"}}}",
        "before-upgrade",
    );
    const del_resp = (try handleMessage(
        &server,
        testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_snapshot_delete\",\"arguments\":{\"vm\":\"snapbox\",\"name\":\"before-upgrade\"}}}",
    )).?;
    defer testing.allocator.free(del_resp);
    var del_outer = try std.json.parseFromSlice(std.json.Value, testing.allocator, del_resp, .{});
    defer del_outer.deinit();
    const del_text = del_outer.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
    var del_inner = try std.json.parseFromSlice(std.json.Value, testing.allocator, del_text, .{});
    defer del_inner.deinit();
    try testing.expect(del_inner.value.object.get("deleted").?.bool);
    const after = (try handleMessage(
        &server,
        testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_snapshot_list\",\"arguments\":{\"vm\":\"snapbox\"}}}",
    )).?;
    defer testing.allocator.free(after);
    try testing.expect(std.mem.indexOf(u8, after, "before-upgrade") == null);
}

test "mcp: buildExecArgv prepends command when args are present" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Omitted args -> empty argv (runs via shell with command).
    const p_none = try std.json.parseFromSlice(std.json.Value, a, "{}", .{});
    const none_argv = try buildExecArgv(a, "echo hi", p_none.value.object);
    try testing.expectEqual(@as(usize, 0), none_argv.len);

    // Empty args array -> empty argv.
    const p_empty = try std.json.parseFromSlice(std.json.Value, a, "{\"args\":[]}", .{});
    const empty_argv = try buildExecArgv(a, "echo hi", p_empty.value.object);
    try testing.expectEqual(@as(usize, 0), empty_argv.len);

    // Non-empty args -> [command, args...].
    const p_args = try std.json.parseFromSlice(
        std.json.Value,
        a,
        "{\"args\":[\"-la\",\"/tmp\"]}",
        .{},
    );
    const argv = try buildExecArgv(a, "/bin/ls", p_args.value.object);
    try testing.expectEqual(@as(usize, 3), argv.len);
    try testing.expectEqualStrings("/bin/ls", argv[0]);
    try testing.expectEqualStrings("-la", argv[1]);
    try testing.expectEqualStrings("/tmp", argv[2]);

    // Non-string element or NUL rejected.
    const p_bad = try std.json.parseFromSlice(std.json.Value, a, "{\"args\":[123]}", .{});
    try testing.expectError(error.InvalidArgument, buildExecArgv(a, "/bin/ls", p_bad.value.object));
    const p_nul = try std.json.parseFromSlice(std.json.Value, a, "{\"args\":[\"a\\u0000b\"]}", .{});
    try testing.expectError(error.InvalidArgument, buildExecArgv(a, "/bin/ls", p_nul.value.object));
}

test "mcp: stopSandbox unblocks execInSandbox writing >64 KiB to hung child" {
    var io_state = std.Io.Threaded.init(testing.allocator, .{});
    defer io_state.deinit();
    var server = Server.init(testing.allocator, io_state.io());
    defer server.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(global.io(), "sb-hung");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(global.io(), &root_buf);
    const sb_dir = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "sb-hung" });

    const slot_idx = server.reserveSlot() orelse return error.TestUnexpectedResult;
    const sandbox = try testing.allocator.create(Sandbox);
    sandbox.* = .{
        .id = 0,
        .dir = sb_dir,
        .alloc = testing.allocator,
        .child = undefined,
        .reader_thread = undefined,
    };
    sandbox.child = try std.process.spawn(io_state.io(), .{
        .argv = &.{ "/bin/sleep", "30" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    if (sandbox.child.stdin) |stdin| setNonBlocking(stdin.handle);
    sandbox.reader_thread = try std.Thread.spawn(.{}, sandboxReader, .{
        sandbox, sandbox.child.stdout.?,
    });
    const id = server.activateSlot(slot_idx, sandbox);

    const big_cmd = try testing.allocator.alloc(u8, console_exec.SCRIPT_BYTES_MAX);
    defer testing.allocator.free(big_cmd);
    @memset(big_cmd, 'x');

    const WorkerCtx = struct {
        server: *Server,
        id: u32,
        cmd: []const u8,
        acquired: std.atomic.Value(bool) = .init(false),
        done_ns: std.atomic.Value(u64) = .init(0),
        failed_with_cancel_or_gone: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This()) void {
            const sb = ctx.server.acquireSandbox(ctx.id) orelse return;
            ctx.acquired.store(true, .release);
            const res = ctx.server.execInSandbox(
                testing.allocator,
                sb,
                ctx.cmd,
                30_000,
                &never_cancelled,
            );
            ctx.server.releaseSandbox(sb);
            ctx.done_ns.store(monotonicNs(), .release);
            if (res) |outcome| {
                testing.allocator.free(outcome.output);
            } else |err| {
                if (err == error.ExecCancelled or err == error.SandboxGone) {
                    ctx.failed_with_cancel_or_gone.store(true, .release);
                }
            }
        }
    };

    var ctx = WorkerCtx{ .server = &server, .id = id, .cmd = big_cmd };
    const worker = try std.Thread.spawn(.{}, WorkerCtx.run, .{&ctx});
    while (!ctx.acquired.load(.acquire)) sleepMs(5);
    sleepMs(50);

    const start_ns = monotonicNs();
    try testing.expect(server.stopSandbox(id));
    const elapsed_ms = (monotonicNs() - start_ns) / std.time.ns_per_ms;
    worker.join();
    const worker_unblock_ms = (ctx.done_ns.load(.acquire) -| start_ns) / std.time.ns_per_ms;

    // execInSandbox must unblock from writeSandboxStdin within the poll slice,
    // and stopSandbox must finish promptly (2s graceful EOF + SIGKILL, never 30s).
    try testing.expect(worker_unblock_ms < 500);
    try testing.expect(elapsed_ms < 4_000);
    try testing.expect(ctx.failed_with_cancel_or_gone.load(.acquire));
}

test "mcp: notifications/cancelled does not block ping while vm_exec is in flight" {
    const io = global.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cli");
    try tmp.dir.createDirPath(io, "snaps");
    try tmp.dir.createDirPath(io, "run");

    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    var sock_buf: [64]u8 = undefined;
    const sock_path = try std.fmt.bufPrint(&sock_buf, "/tmp/brvm-mcp-c-{s}.sock", .{hex});

    const cfg_json = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"name\":\"slowvm\",\"memory_mb\":1024,\"vcpu_count\":2,\"control_socket_path\":\"{s}\"}}",
        .{sock_path},
    );
    defer testing.allocator.free(cfg_json);
    try writeTestFile(tmp.dir, "cli/slowvm.json", cfg_json);

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const cli_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "cli" });
    defer testing.allocator.free(cli_root);
    const snaps_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "snaps" });
    defer testing.allocator.free(snaps_root);
    const run_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "run" });
    defer testing.allocator.free(run_root);

    const listen_fd = try ctl.bindUnixListener(sock_path);
    defer {
        _ = std.c.close(listen_fd);
        ctl.unlinkUnixSocket(sock_path);
    }

    const MockCtl = struct {
        fd: std.posix.socket_t,
        accepted: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            var attempts: usize = 0;
            while (attempts < 8 and !self.accepted.load(.acquire)) : (attempts += 1) {
                var pfd = [_]std.c.pollfd{.{ .fd = self.fd, .events = std.c.POLL.IN, .revents = 0 }};
                if (std.c.poll(&pfd, 1, 2_000) <= 0) return;
                const cfd = std.c.accept(self.fd, null, null);
                if (cfd < 0) continue;
                defer _ = std.c.close(cfd);
                const line = ctl.readSocketLine(std.heap.c_allocator, cfd, ctl.MAX_IPC_LINE_BYTES, 500) catch continue;
                defer std.heap.c_allocator.free(line);
                if (line.len == 0) continue;
                self.accepted.store(true, .release);
                var waited: u32 = 0;
                while (!self.release.load(.acquire) and waited < 3_000) : (waited += 10) {
                    sleepMs(10);
                }
                ctl.writeSocketAll(
                    cfd,
                    "{\"ok\":true,\"exit_code\":0,\"stdout_b64\":\"\",\"stderr_b64\":\"\",\"via\":\"qga\",\"out_truncated\":false,\"err_truncated\":false}\n",
                ) catch {};
                return;
            }
        }
    };
    var mock = MockCtl{ .fd = listen_fd };
    const mock_thread = try std.Thread.spawn(.{}, MockCtl.run, .{&mock});

    var server = Server.init(testing.allocator, io);
    defer server.deinit();
    server.inventory_roots = .{
        .cli = cli_root,
        .cli_snapshots = snaps_root,
        .run_dir = run_root,
    };

    var in_fds: [2]std.posix.fd_t = undefined;
    var out_fds: [2]std.posix.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&in_fds));
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&out_fds));
    defer _ = std.c.close(out_fds[0]);

    const ServeCtx = struct {
        server: *Server,
        in_fd: std.posix.fd_t,
        out_fd: std.posix.fd_t,
        fn run(ctx: *@This()) void {
            var io_state = std.Io.Threaded.init(testing.allocator, .{});
            defer io_state.deinit();
            var rbuf: [4096]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            const in_file = std.Io.File{ .handle = ctx.in_fd, .flags = .{ .nonblocking = false } };
            const out_file = std.Io.File{ .handle = ctx.out_fd, .flags = .{ .nonblocking = false } };
            var reader = in_file.readerStreaming(io_state.io(), &rbuf);
            var writer = out_file.writerStreaming(io_state.io(), &wbuf);
            serve(ctx.server, testing.allocator, &reader.interface, &writer.interface) catch {};
            _ = std.c.close(ctx.in_fd);
            _ = std.c.close(ctx.out_fd);
        }
    };
    var serve_ctx = ServeCtx{ .server = &server, .in_fd = in_fds[0], .out_fd = out_fds[1] };
    const serve_thread = try std.Thread.spawn(.{}, ServeCtx.run, .{&serve_ctx});

    const req_exec =
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_exec\",\"arguments\":{\"vm\":\"slowvm\",\"command\":\"sleep 10\"}}}\n";
    try testing.expectEqual(@as(isize, @intCast(req_exec.len)), std.c.write(in_fds[1], req_exec.ptr, req_exec.len));
    var wait_accept_ms: u32 = 0;
    while (!mock.accepted.load(.acquire) and wait_accept_ms < 2_000) : (wait_accept_ms += 5) {
        sleepMs(5);
    }
    try testing.expect(mock.accepted.load(.acquire));

    const cancel_and_ping =
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n";
    const t0 = monotonicNs();
    try testing.expectEqual(
        @as(isize, @intCast(cancel_and_ping.len)),
        std.c.write(in_fds[1], cancel_and_ping.ptr, cancel_and_ping.len),
    );

    // Ping must arrive immediately while mock vm_exec is still blocked!
    var pfd = [_]std.c.pollfd{.{ .fd = out_fds[0], .events = std.c.POLL.IN, .revents = 0 }};
    try testing.expect(std.c.poll(&pfd, 1, 500) > 0);
    var resp_buf: [256]u8 = undefined;
    const n = std.c.read(out_fds[0], &resp_buf, resp_buf.len);
    const elapsed_ms = (monotonicNs() - t0) / std.time.ns_per_ms;
    try testing.expect(n > 0);
    try testing.expect(elapsed_ms < 250);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}\n", resp_buf[0..@intCast(n)]);

    // Release slow mock and shut down serve; cancelled id 1 must emit nothing.
    mock.release.store(true, .release);
    _ = std.c.close(in_fds[1]);
    serve_thread.join();
    mock_thread.join();

    var trailing: [64]u8 = undefined;
    try testing.expectEqual(@as(isize, 0), std.c.read(out_fds[0], &trailing, trailing.len));
}

test "mcp: vm_exec rechecks live socket under vmLock after stale inventory snapshot" {
    const io = global.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cli");
    try tmp.dir.createDirPath(io, "snaps");
    try tmp.dir.createDirPath(io, "run");

    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    var sock_buf: [64]u8 = undefined;
    const sock_path = try std.fmt.bufPrint(&sock_buf, "/tmp/brvm-mcp-s-{s}.sock", .{hex});

    const cfg_json = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"name\":\"bootbox\",\"memory_mb\":1024,\"vcpu_count\":2,\"control_socket_path\":\"{s}\"}}",
        .{sock_path},
    );
    defer testing.allocator.free(cfg_json);
    try writeTestFile(tmp.dir, "cli/bootbox.json", cfg_json);

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const cli_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "cli" });
    defer testing.allocator.free(cli_root);
    const snaps_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "snaps" });
    defer testing.allocator.free(snaps_root);
    const run_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "run" });
    defer testing.allocator.free(run_root);

    var server = Server.init(testing.allocator, io);
    defer server.deinit();
    server.inventory_roots = .{
        .cli = cli_root,
        .cli_snapshots = snaps_root,
        .run_dir = run_root,
    };

    // Hold vmLock so concurrent vm_exec resolves inventory BEFORE socket exists (entry.running == false).
    const lock = server.vmLock("cli:bootbox");
    lock.lockUncancelable(io);

    const ExecCtx = struct {
        server: *Server,
        response: ?[]u8 = null,
        fn run(ctx: *@This()) void {
            ctx.response = handleMessage(
                ctx.server,
                testing.allocator,
                "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_exec\",\"arguments\":{\"vm\":\"bootbox\",\"command\":\"echo ok\"}}}",
            ) catch null;
        }
    };
    var exec_ctx = ExecCtx{ .server = &server };
    const exec_thread = try std.Thread.spawn(.{}, ExecCtx.run, .{&exec_ctx});
    // Give exec_thread time to load inventory (seeing running=false) and park on vmLock.
    sleepMs(40);

    // Now start mock control socket (simulating vm_start finishing before releasing vmLock).
    const listen_fd = try ctl.bindUnixListener(sock_path);
    defer {
        _ = std.c.close(listen_fd);
        ctl.unlinkUnixSocket(sock_path);
    }
    const MockOne = struct {
        fd: std.posix.socket_t,
        fn run(fd: std.posix.socket_t) void {
            // First connect may be isSocketAlive probe, second is ctl.execCommand.
            var handled: usize = 0;
            while (handled < 8) : (handled += 1) {
                var pfd = [_]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 }};
                if (std.c.poll(&pfd, 1, 1_000) <= 0) break;
                const cfd = std.c.accept(fd, null, null);
                if (cfd < 0) continue;
                defer _ = std.c.close(cfd);
                const line = ctl.readSocketLine(std.heap.c_allocator, cfd, ctl.MAX_IPC_LINE_BYTES, 500) catch continue;
                defer std.heap.c_allocator.free(line);
                if (line.len == 0) continue;
                ctl.writeSocketAll(
                    cfd,
                    "{\"ok\":true,\"exit_code\":0,\"stdout_b64\":\"b2sK\",\"stderr_b64\":\"\",\"via\":\"qga\",\"out_truncated\":false,\"err_truncated\":false}\n",
                ) catch {};
                break;
            }
        }
    };
    const mock_thread = try std.Thread.spawn(.{}, MockOne.run, .{listen_fd});
    lock.unlock(io);

    exec_thread.join();
    mock_thread.join();

    const resp = exec_ctx.response orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(resp);
    try testing.expect(std.mem.indexOf(u8, resp, "\"isError\":false") != null);
    try testing.expect(std.mem.indexOf(u8, resp, "VM is not running") == null);
}

test "mcp: vm_input bounds and schema match ctl.parseRequestLine limits" {
    try testing.expectEqual(@as(i32, @intCast(ctl.MAX_DISPLAY_DIM)), INPUT_COORD_MAX);
    try testing.expectEqual(ctl.MAX_SCROLL_DELTA, INPUT_SCROLL_MAX);

    var server = Server.init(testing.allocator, global.io());
    defer server.deinit();
    const list_resp = (try handleMessage(
        &server,
        testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}",
    )).?;
    defer testing.allocator.free(list_resp);
    try testing.expect(std.mem.indexOf(u8, list_resp, "(0-7680)") != null);
    try testing.expect(std.mem.indexOf(u8, list_resp, "(-120..120)") != null);
    try testing.expect(std.mem.indexOf(u8, list_resp, "0-16384") == null);
    try testing.expect(std.mem.indexOf(u8, list_resp, "-10000..10000") == null);

    // Boundary valid values pass both parseInputAction and ctl.parseRequestLine.
    var p_click = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        "{\"action\":\"click\",\"x\":7680,\"y\":7680,\"button\":\"left\",\"count\":1}",
        .{},
    );
    defer p_click.deinit();
    const click_parsed = parseInputAction(p_click.value.object) orelse return error.TestUnexpectedResult;
    const click_wire = try ctl.serializeRequest(testing.allocator, .{ .input = click_parsed.action });
    defer testing.allocator.free(click_wire);
    var ctl_click = try ctl.parseRequestLine(testing.allocator, std.mem.trimEnd(u8, click_wire, "\n"));
    defer ctl_click.deinit();

    var p_scroll = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        "{\"action\":\"scroll\",\"dx\":120,\"dy\":-120}",
        .{},
    );
    defer p_scroll.deinit();
    const scroll_parsed = parseInputAction(p_scroll.value.object) orelse return error.TestUnexpectedResult;
    const scroll_wire = try ctl.serializeRequest(testing.allocator, .{ .input = scroll_parsed.action });
    defer testing.allocator.free(scroll_wire);
    var ctl_scroll = try ctl.parseRequestLine(testing.allocator, std.mem.trimEnd(u8, scroll_wire, "\n"));
    defer ctl_scroll.deinit();

    // Out-of-bounds values rejected by both parseInputAction and ctl.parseRequestLine.
    var p_bad_coord = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        "{\"action\":\"mouse_move\",\"x\":7681,\"y\":0}",
        .{},
    );
    defer p_bad_coord.deinit();
    try testing.expect(parseInputAction(p_bad_coord.value.object) == null);
    try testing.expectError(
        error.InvalidArgument,
        ctl.parseRequestLine(testing.allocator, "{\"op\":\"input\",\"action\":\"mouse_move\",\"x\":7681,\"y\":0}"),
    );

    var p_bad_scroll = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        "{\"action\":\"scroll\",\"dx\":121,\"dy\":0}",
        .{},
    );
    defer p_bad_scroll.deinit();
    try testing.expect(parseInputAction(p_bad_scroll.value.object) == null);
    try testing.expectError(
        error.InvalidArgument,
        ctl.parseRequestLine(testing.allocator, "{\"op\":\"input\",\"action\":\"scroll\",\"dx\":121,\"dy\":0}"),
    );
}

test "mcp: non-object arguments return JSON-RPC -32602 invalid arguments" {
    var server = Server.init(testing.allocator, global.io());
    defer server.deinit();
    server.inventory_roots = .{};

    for ([_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_list\",\"arguments\":\"bad\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_list\",\"arguments\":123}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_list\",\"arguments\":[]}}",
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_list\",\"arguments\":true}}",
    }) |req| {
        const resp = (try handleMessage(&server, testing.allocator, req)).?;
        defer testing.allocator.free(resp);
        try testing.expect(std.mem.indexOf(u8, resp, "-32602") != null);
        try testing.expect(std.mem.indexOf(u8, resp, "invalid arguments") != null);
    }

    // null or omitted arguments remain valid.
    try expectResponse(
        &server,
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_list\",\"arguments\":null}}",
        "\"isError\":false",
    );
}

test "mcp: notifications/cancelled with id emits JSON-RPC -32601 method not found" {
    var server = Server.init(testing.allocator, global.io());
    defer server.deinit();

    const input =
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1}}\n";
    var reader = std.Io.Reader.fixed(input);
    var writer = std.Io.Writer.Allocating.init(testing.allocator);
    defer writer.deinit();
    try serve(&server, testing.allocator, &reader, &writer.writer);

    const out = writer.written();
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "\n"));
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out, "\n"), '\n');
    const first = lines.next().?;
    try testing.expect(std.mem.indexOf(u8, first, "\"id\":99") != null);
    try testing.expect(std.mem.indexOf(u8, first, "-32601") != null);
    const second = lines.next().?;
    try testing.expect(std.mem.indexOf(u8, second, "\"id\":null") != null);
    try testing.expect(std.mem.indexOf(u8, second, "-32600") != null);
}

test "mcp: queued cancelled vm_exec never executes in guest after vmLock releases" {
    const io = global.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cli");
    try tmp.dir.createDirPath(io, "snaps");
    try tmp.dir.createDirPath(io, "run");

    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    var sock_buf: [64]u8 = undefined;
    const sock_path = try std.fmt.bufPrint(&sock_buf, "/tmp/brvm-mcp-q-{s}.sock", .{hex});

    const listen_fd = try ctl.bindUnixListener(sock_path);
    defer {
        _ = std.c.close(listen_fd);
        ctl.unlinkUnixSocket(sock_path);
    }

    const cfg_json = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"name\":\"qbox\",\"memory_mb\":1024,\"vcpu_count\":2,\"control_socket_path\":\"{s}\"}}",
        .{sock_path},
    );
    defer testing.allocator.free(cfg_json);
    try writeTestFile(tmp.dir, "cli/qbox.json", cfg_json);

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const cli_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "cli" });
    defer testing.allocator.free(cli_root);
    const snaps_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "snaps" });
    defer testing.allocator.free(snaps_root);
    const run_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "run" });
    defer testing.allocator.free(run_root);

    var server = Server.init(testing.allocator, io);
    defer server.deinit();
    server.inventory_roots = .{
        .cli = cli_root,
        .cli_snapshots = snaps_root,
        .run_dir = run_root,
    };

    const MockState = struct {
        fd: std.posix.socket_t,
        stop: std.atomic.Value(bool) = .init(false),
        executed_cancelled: std.atomic.Value(bool) = .init(false),
        fn run(st: *@This()) void {
            while (!st.stop.load(.acquire)) {
                var pfd = [_]std.c.pollfd{.{ .fd = st.fd, .events = std.c.POLL.IN, .revents = 0 }};
                if (std.c.poll(&pfd, 1, 50) <= 0) continue;
                const cfd = std.c.accept(st.fd, null, null);
                if (cfd < 0) continue;
                defer _ = std.c.close(cfd);
                const line = ctl.readSocketLine(std.heap.c_allocator, cfd, ctl.MAX_IPC_LINE_BYTES, 200) catch continue;
                defer std.heap.c_allocator.free(line);
                if (std.mem.indexOf(u8, line, "DANGEROUS_CANCELLED_CMD") != null) {
                    st.executed_cancelled.store(true, .release);
                }
                ctl.writeSocketAll(
                    cfd,
                    "{\"ok\":true,\"exit_code\":0,\"stdout_b64\":\"b2s=\",\"stderr_b64\":\"\",\"via\":\"qga\",\"out_truncated\":false,\"err_truncated\":false}\n",
                ) catch {};
            }
        }
    };
    var mock = MockState{ .fd = listen_fd };
    const mock_thread = try std.Thread.spawn(.{}, MockState.run, .{&mock});
    defer {
        mock.stop.store(true, .release);
        mock_thread.join();
    }

    // Park vm_exec on vmLock, cancel it before vmLock is released, and verify it never executes.
    const lock = server.vmLock("cli:qbox");
    lock.lockUncancelable(io);

    const ExecCtx = struct {
        server: *Server,
        cancel: std.atomic.Value(bool) = .init(false),
        response: ?[]u8 = null,
        fn run(ctx: *@This()) void {
            ctx.response = handleMessageWithCancel(
                ctx.server,
                testing.allocator,
                "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_exec\",\"arguments\":{\"vm\":\"qbox\",\"command\":\"DANGEROUS_CANCELLED_CMD\"}}}",
                &ctx.cancel,
            ) catch null;
        }
    };
    var ctx = ExecCtx{ .server = &server };
    const worker = try std.Thread.spawn(.{}, ExecCtx.run, .{&ctx});
    sleepMs(40);
    ctx.cancel.store(true, .release);
    lock.unlock(io);
    worker.join();

    const resp = ctx.response orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(resp);
    try testing.expect(!mock.executed_cancelled.load(.acquire));
    try testing.expect(std.mem.indexOf(u8, resp, "cancelled") != null);
}

test "mcp: 8 cancelled vm_exec calls release WorkerPool slots promptly" {
    const io = global.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cli");
    try tmp.dir.createDirPath(io, "snaps");
    try tmp.dir.createDirPath(io, "run");

    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    var sock_buf: [64]u8 = undefined;
    const sock_path = try std.fmt.bufPrint(&sock_buf, "/tmp/brvm-mcp-p-{s}.sock", .{hex});

    const listen_fd = try ctl.bindUnixListener(sock_path);
    defer {
        _ = std.c.close(listen_fd);
        ctl.unlinkUnixSocket(sock_path);
    }

    const cfg_json = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"name\":\"poolbox\",\"memory_mb\":1024,\"vcpu_count\":2,\"control_socket_path\":\"{s}\"}}",
        .{sock_path},
    );
    defer testing.allocator.free(cfg_json);
    try writeTestFile(tmp.dir, "cli/poolbox.json", cfg_json);

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const cli_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "cli" });
    defer testing.allocator.free(cli_root);
    const snaps_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "snaps" });
    defer testing.allocator.free(snaps_root);
    const run_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "run" });
    defer testing.allocator.free(run_root);

    var server = Server.init(testing.allocator, io);
    defer server.deinit();
    server.inventory_roots = .{
        .cli = cli_root,
        .cli_snapshots = snaps_root,
        .run_dir = run_root,
    };

    const SlowMock = struct {
        fd: std.posix.socket_t,
        got_exec: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),
        fn run(st: *@This()) void {
            while (!st.release.load(.acquire)) {
                var pfd = [_]std.c.pollfd{.{ .fd = st.fd, .events = std.c.POLL.IN, .revents = 0 }};
                if (std.c.poll(&pfd, 1, 50) <= 0) continue;
                const cfd = std.c.accept(st.fd, null, null);
                if (cfd < 0) continue;
                defer _ = std.c.close(cfd);
                const line = ctl.readSocketLine(std.heap.c_allocator, cfd, ctl.MAX_IPC_LINE_BYTES, 200) catch continue;
                defer std.heap.c_allocator.free(line);
                if (line.len == 0) continue;
                if (std.mem.indexOf(u8, line, "\"status\"") != null) {
                    ctl.writeSocketAll(
                        cfd,
                        "{\"ok\":true,\"running\":true,\"paused\":false,\"qga_connected\":true,\"native_agent_ready\":false,\"guest_ips\":\"\",\"display_width\":1280,\"display_height\":720,\"scanout_generation\":1}\n",
                    ) catch {};
                    continue;
                }
                st.got_exec.store(true, .release);
                // Block until the cancelled client closes its socket (or test releases mock).
                while (!st.release.load(.acquire)) {
                    var cpfd = [_]std.c.pollfd{.{ .fd = cfd, .events = std.c.POLL.IN, .revents = 0 }};
                    if (std.c.poll(&cpfd, 1, 20) > 0) {
                        var tmp_buf: [16]u8 = undefined;
                        if (std.c.read(cfd, &tmp_buf, tmp_buf.len) <= 0) break;
                    }
                }
            }
        }
    };
    var mock = SlowMock{ .fd = listen_fd };
    const mock_thread = try std.Thread.spawn(.{}, SlowMock.run, .{&mock});
    defer {
        mock.release.store(true, .release);
        mock_thread.join();
    }

    var in_fds: [2]std.posix.fd_t = undefined;
    var out_fds: [2]std.posix.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&in_fds));
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&out_fds));
    var in_write_open = true;
    defer {
        if (in_write_open) _ = std.c.close(in_fds[1]);
        _ = std.c.close(in_fds[0]);
        _ = std.c.close(out_fds[0]);
    }

    const ServeCtx = struct {
        server: *Server,
        in_fd: std.posix.fd_t,
        out_fd: std.posix.fd_t,
        fn run(ctx: *@This()) void {
            var io_impl = std.Io.Threaded.init(testing.allocator, .{ .environ = .empty });
            defer io_impl.deinit();
            var rbuf: [4096]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            const in_file: std.Io.File = .{ .handle = ctx.in_fd, .flags = .{ .nonblocking = false } };
            const out_file: std.Io.File = .{ .handle = ctx.out_fd, .flags = .{ .nonblocking = false } };
            var reader = in_file.readerStreaming(io_impl.io(), &rbuf);
            var writer = out_file.writerStreaming(io_impl.io(), &wbuf);
            serve(ctx.server, testing.allocator, &reader.interface, &writer.interface) catch {};
            _ = std.c.close(ctx.out_fd);
        }
    };
    var serve_ctx = ServeCtx{ .server = &server, .in_fd = in_fds[0], .out_fd = out_fds[1] };
    const serve_thread = try std.Thread.spawn(.{}, ServeCtx.run, .{&serve_ctx});
    var serve_joined = false;
    defer if (!serve_joined) {
        if (in_write_open) {
            _ = std.c.close(in_fds[1]);
            in_write_open = false;
        }
        mock.release.store(true, .release);
        serve_thread.join();
    };

    var i: usize = 1;
    while (i <= MAX_CONCURRENT_CALLS) : (i += 1) {
        const req = try std.fmt.allocPrint(
            testing.allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":\"vm_exec\",\"arguments\":{{\"vm\":\"poolbox\",\"command\":\"sleep 5\",\"timeout_ms\":5000}}}}}}\n",
            .{i},
        );
        defer testing.allocator.free(req);
        try testing.expectEqual(@as(isize, @intCast(req.len)), std.c.write(in_fds[1], req.ptr, req.len));
    }

    var waited: u32 = 0;
    while (!mock.got_exec.load(.acquire) and waited < 1000) : (waited += 10) sleepMs(10);
    try testing.expect(mock.got_exec.load(.acquire));

    // Cancel all 8 vm_exec calls, then immediately issue vm_list (id 9).
    i = 1;
    while (i <= MAX_CONCURRENT_CALLS) : (i += 1) {
        const cancel_msg = try std.fmt.allocPrint(
            testing.allocator,
            "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{\"requestId\":{d}}}}}\n",
            .{i},
        );
        defer testing.allocator.free(cancel_msg);
        try testing.expectEqual(
            @as(isize, @intCast(cancel_msg.len)),
            std.c.write(in_fds[1], cancel_msg.ptr, cancel_msg.len),
        );
    }

    const list_req = "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_list\"}}\n";
    try testing.expectEqual(
        @as(isize, @intCast(list_req.len)),
        std.c.write(in_fds[1], list_req.ptr, list_req.len),
    );

    var pfd = [_]std.c.pollfd{.{ .fd = out_fds[0], .events = std.c.POLL.IN, .revents = 0 }};
    try testing.expect(std.c.poll(&pfd, 1, 1000) > 0);
    var resp_buf: [2048]u8 = undefined;
    const n = std.c.read(out_fds[0], &resp_buf, resp_buf.len);
    try testing.expect(n > 0);
    const resp_slice = resp_buf[0..@intCast(n)];
    try testing.expect(std.mem.indexOf(u8, resp_slice, "\"id\":9") != null);
    try testing.expect(std.mem.indexOf(u8, resp_slice, "\"isError\":false") != null);
    try testing.expect(std.mem.indexOf(u8, resp_slice, "too many concurrent") == null);

    _ = std.c.close(in_fds[1]);
    in_write_open = false;
    serve_thread.join();
    serve_joined = true;
}

test "mcp: isVmRunning detects VM stopped while waiting on vmLock" {
    const io = global.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "app");
    try tmp.dir.createDirPath(io, "snaps-app");
    try tmp.dir.createDirPath(io, "run");

    const uuid = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE";
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const app_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "app" });
    defer testing.allocator.free(app_root);
    const snaps_app = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "snaps-app" });
    defer testing.allocator.free(snaps_app);
    const run_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "run" });
    defer testing.allocator.free(run_root);

    try writeTestFile(
        tmp.dir,
        "app/" ++ uuid ++ ".json",
        "{\"id\":\"" ++ uuid ++ "\",\"name\":\"macvm\",\"memoryBytes\":4294967296,\"vcpuCount\":4,\"guestSystem\":\"macOS\"}",
    );

    const sock_path = try ctl.socketPathInDir(testing.allocator, run_root, "app:" ++ uuid);
    defer testing.allocator.free(sock_path);

    var server = Server.init(testing.allocator, io);
    defer server.deinit();
    server.inventory_roots = .{
        .app = app_root,
        .app_snapshots = snaps_app,
        .run_dir = run_root,
    };

    // Bind socket so inventory snapshot sees entry.running == true, park both vm_start and vm_stop
    // on vmLock, then close & unlink the socket before unlocking.
    const listen_fd = try ctl.bindUnixListener(sock_path);
    const lock = server.vmLock("app:" ++ uuid);
    lock.lockUncancelable(io);

    const CallCtx = struct {
        server: *Server,
        req: []const u8,
        response: ?[]u8 = null,
        fn run(ctx: *@This()) void {
            ctx.response = handleMessage(ctx.server, testing.allocator, ctx.req) catch null;
        }
    };
    var start_ctx = CallCtx{
        .server = &server,
        .req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_start\",\"arguments\":{\"vm\":\"macvm\"}}}",
    };
    var stop_ctx = CallCtx{
        .server = &server,
        .req = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_stop\",\"arguments\":{\"vm\":\"macvm\"}}}",
    };
    defer if (start_ctx.response) |r| testing.allocator.free(r);
    defer if (stop_ctx.response) |r| testing.allocator.free(r);
    const t_start = try std.Thread.spawn(.{}, CallCtx.run, .{&start_ctx});
    const t_stop = try std.Thread.spawn(.{}, CallCtx.run, .{&stop_ctx});
    sleepMs(50);

    _ = std.c.close(listen_fd);
    ctl.unlinkUnixSocket(sock_path);
    try testing.expect(!ctl.isSocketAlive(sock_path));

    lock.unlock(io);
    t_start.join();
    t_stop.join();

    const start_resp = start_ctx.response orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, start_resp, "already_running") == null);
    try testing.expect(std.mem.indexOf(u8, start_resp, "must be started in the Bobrvm app") != null);

    const stop_resp = stop_ctx.response orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, stop_resp, "VM is not running") != null);
    try testing.expect(std.mem.indexOf(u8, stop_resp, "ConnectionFailed") == null);
}

test "mcp: non-UTF-8 textResult and vm_exec output serialize as JSON strings" {
    const raw_resp = try textResult(testing.allocator, "2", "ok\xff\xfe\x80!", false);
    defer testing.allocator.free(raw_resp);

    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, raw_resp, .{});
    defer parsed.deinit();
    const content0 = parsed.value.object.get("result").?.object.get("content").?.array.items[0].object;
    const text_val = content0.get("text").?;
    try testing.expect(text_val == .string);
    try testing.expect(std.unicode.utf8ValidateSlice(text_val.string));
    try testing.expect(std.mem.startsWith(u8, text_val.string, "ok"));
    try testing.expect(std.mem.endsWith(u8, text_val.string, "!"));

    // Also verify vm_exec stdout/stderr containing raw non-UTF-8 bytes serialize as strings.
    const io = global.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cli");
    try tmp.dir.createDirPath(io, "snaps");
    try tmp.dir.createDirPath(io, "run");

    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    var sock_buf: [64]u8 = undefined;
    const sock_path = try std.fmt.bufPrint(&sock_buf, "/tmp/brvm-mcp-u-{s}.sock", .{hex});

    const listen_fd = try ctl.bindUnixListener(sock_path);
    defer {
        _ = std.c.close(listen_fd);
        ctl.unlinkUnixSocket(sock_path);
    }
    const cfg_json = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"name\":\"binbox\",\"memory_mb\":1024,\"vcpu_count\":2,\"control_socket_path\":\"{s}\"}}",
        .{sock_path},
    );
    defer testing.allocator.free(cfg_json);
    try writeTestFile(tmp.dir, "cli/binbox.json", cfg_json);

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const cli_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "cli" });
    defer testing.allocator.free(cli_root);
    const snaps_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "snaps" });
    defer testing.allocator.free(snaps_root);
    const run_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "run" });
    defer testing.allocator.free(run_root);

    var server = Server.init(testing.allocator, io);
    defer server.deinit();
    server.inventory_roots = .{
        .cli = cli_root,
        .cli_snapshots = snaps_root,
        .run_dir = run_root,
    };

    const BinMock = struct {
        fn run(fd: std.posix.socket_t) void {
            var handled: usize = 0;
            while (handled < 8) : (handled += 1) {
                var pfd = [_]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 }};
                if (std.c.poll(&pfd, 1, 1_000) <= 0) break;
                const cfd = std.c.accept(fd, null, null);
                if (cfd < 0) continue;
                defer _ = std.c.close(cfd);
                const line = ctl.readSocketLine(std.heap.c_allocator, cfd, ctl.MAX_IPC_LINE_BYTES, 500) catch continue;
                defer std.heap.c_allocator.free(line);
                if (line.len == 0) continue;
                // stdout_b64 "//6A" decodes to 0xFF, 0xFE, 0x80; stderr_b64 "YWJj/w==" decodes to "abc\xff".
                ctl.writeSocketAll(
                    cfd,
                    "{\"ok\":true,\"exit_code\":0,\"stdout_b64\":\"//6A\",\"stderr_b64\":\"YWJj/w==\",\"via\":\"qga\",\"out_truncated\":false,\"err_truncated\":false}\n",
                ) catch {};
                break;
            }
        }
    };
    const mock_thread = try std.Thread.spawn(.{}, BinMock.run, .{listen_fd});
    defer mock_thread.join();

    const exec_resp = (try handleMessage(
        &server,
        testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_exec\",\"arguments\":{\"vm\":\"binbox\",\"command\":\"printf bin\"}}}",
    )).?;
    defer testing.allocator.free(exec_resp);

    var outer = try std.json.parseFromSlice(std.json.Value, testing.allocator, exec_resp, .{});
    defer outer.deinit();
    const text_json = outer.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
    var inner = try std.json.parseFromSlice(std.json.Value, testing.allocator, text_json, .{});
    defer inner.deinit();
    try testing.expect(inner.value.object.get("stdout").? == .string);
    try testing.expect(inner.value.object.get("stderr").? == .string);
    try testing.expect(std.unicode.utf8ValidateSlice(inner.value.object.get("stdout").?.string));
    try testing.expect(std.unicode.utf8ValidateSlice(inner.value.object.get("stderr").?.string));
}

test "mcp: full WorkerPool rejects sandbox_stop without cancelling in-flight sandbox_exec" {
    var server = Server.init(testing.allocator, global.io());
    defer server.deinit();
    var writer = std.Io.Writer.Allocating.init(testing.allocator);
    defer writer.deinit();
    var output = Output{ .writer = &writer.writer };
    var pool = WorkerPool{ .server = &server, .alloc = testing.allocator, .output = &output };

    const Blocker = struct {
        release: std.atomic.Value(bool) = .init(false),
        fn run(st: *@This()) void {
            while (!st.release.load(.acquire)) sleepMs(5);
        }
    };
    var blocker = Blocker{};
    defer {
        blocker.release.store(true, .release);
        for (&pool.slots) |*slot| {
            if (slot.thread) |t| {
                t.join();
                slot.thread = null;
            }
        }
    }

    for (&pool.slots, 0..) |*slot, idx| {
        slot.sandbox_id = if (idx == 0) 42 else null;
        slot.cancelled.store(false, .release);
        slot.done.store(false, .release);
        slot.thread = try std.Thread.spawn(.{}, Blocker.run, .{&blocker});
    }

    const line = "{\"jsonrpc\":\"2.0\",\"id\":77,\"method\":\"tools/call\",\"params\":{\"name\":\"sandbox_stop\",\"arguments\":{\"id\":42}}}";
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
    defer parsed.deinit();

    try testing.expect(try dispatchControl(&pool, parsed.value.object, line));
    try testing.expect(!pool.slots[0].cancelled.load(.acquire));
    try testing.expect(std.mem.indexOf(u8, writer.written(), "too many concurrent") != null);
}

test "mcp: vm_display_set rejects scaled dimensions exceeding MAX_DISPLAY_DIM before VM lookup" {
    var server = Server.init(testing.allocator, global.io());
    defer server.deinit();

    // 5000x4000@2 -> 10000x8000 exceeds MAX_DISPLAY_DIM (7680); must fail validation
    // before resolving VM inventory (no VM named "nonexistent" exists).
    const resp = (try handleMessage(
        &server,
        testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"id\":88,\"method\":\"tools/call\",\"params\":{\"name\":\"vm_display_set\",\"arguments\":{\"vm\":\"nonexistent\",\"width\":5000,\"height\":4000,\"scale\":2}}}",
    )).?;
    defer testing.allocator.free(resp);

    try testing.expect(std.mem.indexOf(u8, resp, "\"isError\":true") != null);
    try testing.expect(std.mem.indexOf(u8, resp, "out of range") != null);
}

test "mcp: handleVmList returns cancelled if cancelled during ctl.queryStatus" {
    const io = global.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cli");
    try tmp.dir.createDirPath(io, "snaps");
    try tmp.dir.createDirPath(io, "run");

    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    var sock_buf: [64]u8 = undefined;
    const sock_path = try std.fmt.bufPrint(&sock_buf, "/tmp/brvm-mcp-c-{s}.sock", .{hex});

    const listen_fd = try ctl.bindUnixListener(sock_path);
    defer {
        _ = std.c.close(listen_fd);
        ctl.unlinkUnixSocket(sock_path);
    }

    const cfg_json = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"name\":\"cancelbox\",\"memory_mb\":1024,\"vcpu_count\":2,\"control_socket_path\":\"{s}\"}}",
        .{sock_path},
    );
    defer testing.allocator.free(cfg_json);
    try tmp.dir.writeFile(io, .{ .sub_path = "cli/cancelbox.json", .data = cfg_json });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const cli_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "cli" });
    defer testing.allocator.free(cli_root);
    const snaps_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "snaps" });
    defer testing.allocator.free(snaps_root);
    const run_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "run" });
    defer testing.allocator.free(run_root);

    var server = Server.init(testing.allocator, io);
    defer server.deinit();
    server.inventory_roots = .{
        .cli = cli_root,
        .cli_snapshots = snaps_root,
        .run_dir = run_root,
    };

    var cancelled = std.atomic.Value(bool).init(false);
    const CancelMock = struct {
        fd: std.posix.socket_t,
        cancelled: *std.atomic.Value(bool),

        fn run(st: *@This()) void {
            var handled: usize = 0;
            while (handled < 8) : (handled += 1) {
                var pfd = [_]std.c.pollfd{.{ .fd = st.fd, .events = std.c.POLL.IN, .revents = 0 }};
                if (std.c.poll(&pfd, 1, 2_000) <= 0) break;
                const cfd = std.c.accept(st.fd, null, null);
                if (cfd < 0) continue;
                defer _ = std.c.close(cfd);
                const line = ctl.readSocketLine(std.heap.c_allocator, cfd, ctl.MAX_IPC_LINE_BYTES, 500) catch continue;
                defer std.heap.c_allocator.free(line);
                if (line.len == 0) continue;
                // Trigger cancellation while ctl.queryStatus is in flight, then reply.
                st.cancelled.store(true, .release);
                ctl.writeSocketAll(cfd, "{\"ok\":true,\"state\":\"running\"}\n") catch {};
                break;
            }
        }
    };
    var mock = CancelMock{ .fd = listen_fd, .cancelled = &cancelled };
    const mock_thread = try std.Thread.spawn(.{}, CancelMock.run, .{&mock});
    defer mock_thread.join();

    const resp = try handleVmList(&server, testing.allocator, "89", &cancelled);
    defer testing.allocator.free(resp);

    try testing.expect(std.mem.indexOf(u8, resp, "\"isError\":true") != null);
    try testing.expect(std.mem.indexOf(u8, resp, "cancelled") != null);
}

test "mcp: tools/call with id null rejects immediately with -32600 without blocking serve" {
    const io = global.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cli");
    try tmp.dir.createDirPath(io, "snaps");
    try tmp.dir.createDirPath(io, "run");

    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    var sock_buf: [64]u8 = undefined;
    const sock_path = try std.fmt.bufPrint(&sock_buf, "/tmp/brvm-mcp-n-{s}.sock", .{hex});

    const listen_fd = try ctl.bindUnixListener(sock_path);
    defer {
        _ = std.c.close(listen_fd);
        ctl.unlinkUnixSocket(sock_path);
    }

    const cfg_json = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"name\":\"hangvm\",\"memory_mb\":1024,\"vcpu_count\":2,\"control_socket_path\":\"{s}\"}}",
        .{sock_path},
    );
    defer testing.allocator.free(cfg_json);
    try tmp.dir.writeFile(io, .{ .sub_path = "cli/hangvm.json", .data = cfg_json });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const cli_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "cli" });
    defer testing.allocator.free(cli_root);
    const snaps_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "snaps" });
    defer testing.allocator.free(snaps_root);
    const run_root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "run" });
    defer testing.allocator.free(run_root);

    var server = Server.init(testing.allocator, io);
    defer server.deinit();
    server.inventory_roots = .{
        .cli = cli_root,
        .cli_snapshots = snaps_root,
        .run_dir = run_root,
    };

    // Sending tools/call with "id": null followed by ping must NEVER connect to the
    // unaccepted mock socket; it must immediately emit -32600 and answer ping.
    const input =
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"tools/call\"," ++
        "\"params\":{\"name\":\"vm_exec\",\"arguments\":{\"vm\":\"hangvm\",\"command\":\"sleep 30\"}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n";
    var reader = std.Io.Reader.fixed(input);
    var writer = std.Io.Writer.Allocating.init(testing.allocator);
    defer writer.deinit();

    const start_ns = monotonicNs();
    try serve(&server, testing.allocator, &reader, &writer.writer);
    const elapsed_ms = (monotonicNs() - start_ns) / std.time.ns_per_ms;

    try testing.expect(elapsed_ms < 500);
    const out = writer.written();
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out, "\n"), '\n');
    const first = lines.next().?;
    try testing.expect(std.mem.indexOf(u8, first, "\"id\":null") != null);
    try testing.expect(std.mem.indexOf(u8, first, "-32600") != null);
    const second = lines.next().?;
    try testing.expect(std.mem.indexOf(u8, second, "\"id\":2") != null);
    try testing.expect(std.mem.indexOf(u8, second, "\"result\":{}") != null);
}

test "mcp: sandbox_stop racing active sandbox_exec returns isError false" {
    var io_state: std.Io.Threaded = .init(testing.allocator, .{});
    defer io_state.deinit();

    var server = Server.init(testing.allocator, io_state.io());
    defer server.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(global.io(), "sb-race");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(global.io(), &root_buf);
    const sb_dir = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "sb-race" });

    const slot_idx = server.reserveSlot() orelse return error.TestUnexpectedResult;
    const sandbox = try testing.allocator.create(Sandbox);
    sandbox.* = .{
        .id = 0,
        .dir = sb_dir,
        .alloc = testing.allocator,
        .child = undefined,
        .reader_thread = undefined,
    };
    sandbox.child = try std.process.spawn(io_state.io(), .{
        .argv = &.{ "/bin/sleep", "30" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    if (sandbox.child.stdin) |stdin| setNonBlocking(stdin.handle);
    sandbox.reader_thread = try std.Thread.spawn(.{}, sandboxReader, .{
        sandbox, sandbox.child.stdout.?,
    });
    const id = server.activateSlot(slot_idx, sandbox);

    const exec_line = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\"," ++
            "\"params\":{{\"name\":\"sandbox_exec\",\"arguments\":{{\"id\":{d},\"command\":\"sleep 30\",\"timeout_ms\":30000}}}}}}\n",
        .{id},
    );
    defer testing.allocator.free(exec_line);
    const stop_line = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\"," ++
            "\"params\":{{\"name\":\"sandbox_stop\",\"arguments\":{{\"id\":{d}}}}}}}\n",
        .{id},
    );
    defer testing.allocator.free(stop_line);

    var writer = std.Io.Writer.Allocating.init(testing.allocator);
    defer writer.deinit();
    var output = Output{ .writer = &writer.writer };
    var pool = WorkerPool{ .server = &server, .alloc = testing.allocator, .output = &output };
    errdefer pool.cancelAll();

    // Dispatch sandbox_exec first and wait until it acquires the sandbox.
    var parsed_exec = try std.json.parseFromSlice(std.json.Value, testing.allocator, std.mem.trimEnd(u8, exec_line, "\n"), .{});
    defer parsed_exec.deinit();
    try testing.expect(try dispatchControl(&pool, parsed_exec.value.object, std.mem.trimEnd(u8, exec_line, "\n")));

    const wait_deadline = monotonicNs() + 2 * std.time.ns_per_s;
    while (monotonicNs() < wait_deadline) {
        server.sandboxes_mutex.lockUncancelable(global.io());
        const refs = sandbox.ref_count;
        server.sandboxes_mutex.unlock(global.io());
        if (refs > 1) break;
        sleepMs(5);
    }

    // Now dispatch sandbox_stop while sandbox_exec is actively running.
    var parsed_stop = try std.json.parseFromSlice(std.json.Value, testing.allocator, std.mem.trimEnd(u8, stop_line, "\n"), .{});
    defer parsed_stop.deinit();
    try testing.expect(try dispatchControl(&pool, parsed_stop.value.object, std.mem.trimEnd(u8, stop_line, "\n")));

    pool.waitAll();

    const out = writer.written();
    var found_stop_ok = false;
    var found_exec_err = false;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out, "\n"), '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"id\":2") != null) {
            try testing.expect(std.mem.indexOf(u8, line, "\"isError\":false") != null);
            try testing.expect(std.mem.indexOf(u8, line, "sandbox stopped and deleted") != null);
            found_stop_ok = true;
        } else if (std.mem.indexOf(u8, line, "\"id\":1") != null) {
            try testing.expect(std.mem.indexOf(u8, line, "\"isError\":true") != null);
            found_exec_err = true;
        }
    }
    try testing.expect(found_stop_ok);
    try testing.expect(found_exec_err);
}
