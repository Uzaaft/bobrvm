//! qemu-guest-agent host-side channel.
//!
//! Speaks the qemu-ga JSON protocol (newline-delimited JSON-RPC-ish:
//! `{"execute": "...", "arguments": {...}}` → `{"return": ...}`) over a
//! virtio-console multiport port named "org.qemu.guest_agent.0". Stock
//! qemu-guest-agent — packaged in every distro — attaches in the guest,
//! so bobrvm ships zero custom guest software.
//!
//! Transport-agnostic: the owner provides a send function (host→guest
//! bytes) and feeds guest→host bytes into feed(). feed() runs on the
//! vCPU thread (console output callback); send may be called from any
//! thread the transport tolerates.

const std = @import("std");
const Allocator = std.mem.Allocator;
const callback = @import("../callback.zig");

const log = std.log.scoped(.qga);

pub const Send = callback.Binding1([]const u8, void);

pub const Qga = struct {
    alloc: Allocator,
    sender: Send,

    /// Partial-line assembly for guest→host responses.
    line_buf: std.ArrayListUnmanaged(u8) = .empty,
    /// Latest response outcomes (observability + tests).
    responses_seen: u64 = 0,
    connected: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    next_request_id: std.atomic.Value(u64) = std.atomic.Value(u64).init(1),
    watched_request_id: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    watched_response_id: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    watched_response_error: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    last_sync_id: ?i64 = null,
    /// Guest IPv4 addresses reported by guest-network-get-interfaces
    /// (comma-separated, lo excluded). Guarded by guest_ips_mutex because
    /// feed() updates it on the vCPU thread while host callers read it.
    guest_ips_mutex: std.Io.Mutex = .init,
    guest_ips: std.ArrayListUnmanaged(u8) = .empty,
    /// Guards watched request/response payload fields (exec_pid, exec_status,
    /// exec_out, exec_err, file_handle, file_read_*, file_write_*) so a late
    /// vCPU feed() after a timeout cannot race host reads or request resets.
    state_mutex: std.Io.Mutex = .init,
    /// pid returned by the last guest-exec spawn; -1 = none yet.
    exec_pid: std.atomic.Value(i64) = std.atomic.Value(i64).init(-1),
    /// Last guest-exec-status payload plus its decoded output streams.
    exec_status: ExecStatus = .{},
    exec_out: std.ArrayListUnmanaged(u8) = .empty,
    exec_err: std.ArrayListUnmanaged(u8) = .empty,
    /// Kind of the in-flight watched request so integer/object returns
    /// (e.g. guest-file-open vs guest-sync, file-read vs file-write) are
    /// dispatched unambiguously.
    watched_kind: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(WatchedKind.none)),
    /// File handle returned by guest-file-open; -1 = none yet.
    file_handle: std.atomic.Value(i64) = std.atomic.Value(i64).init(-1),
    file_read_eof: bool = false,
    file_read_count: usize = 0,
    file_read_buf: std.ArrayListUnmanaged(u8) = .empty,
    file_write_count: usize = 0,
    file_write_eof: bool = false,

    /// Line-buffer bound. Sized so a full guest-exec-status response
    /// fits: qemu-ga caps each captured stream at 16 MiB by default,
    /// which is ~21.4 MiB once base64-encoded. Grown on demand, never
    /// preallocated, so ordinary responses cost nothing extra.
    pub const LINE_MAX: usize = 24 * 1024 * 1024;
    /// Maximum raw bytes allowed in a single guest-file transfer or exec stdin.
    pub const FILE_BYTES_MAX: usize = 16 * 1024 * 1024;
    /// Recommended chunk size per guest-file-read / guest-file-write call.
    pub const FILE_CHUNK_BYTES_MAX: usize = 1024 * 1024;
    pub const PATH_BYTES_MAX: usize = 4096;
    const parse_scratch_bytes = 8 * 1024;

    const WatchedKind = enum(u8) {
        none = 0,
        generic = 1,
        exec = 2,
        exec_status = 3,
        file_open = 4,
        file_read = 5,
        file_write = 6,
        file_close = 7,
    };

    pub const WatchedRequest = struct {
        id: u64,
    };

    pub const ExecOptions = struct {
        env: []const []const u8 = &.{},
        input_data: ?[]const u8 = null,
        capture_output: bool = true,
    };

    pub const ExecStatus = struct {
        exited: bool = false,
        exit_code: ?i64 = null,
        signal: ?i64 = null,
        out_truncated: bool = false,
        err_truncated: bool = false,
    };

    pub const ExecResult = struct {
        status: ExecStatus,
        out: []const u8,
        err: []const u8,
    };

    pub const OwnedExecResult = struct {
        status: ExecStatus,
        out: []u8,
        err: []u8,

        pub fn deinit(self: *OwnedExecResult, alloc: Allocator) void {
            alloc.free(self.out);
            alloc.free(self.err);
        }
    };

    pub const FileReadResult = struct {
        count: usize = 0,
        eof: bool = false,
        data: []const u8 = &.{},
    };

    pub const OwnedFileReadResult = struct {
        count: usize = 0,
        eof: bool = false,
        data: []u8,

        pub fn deinit(self: *OwnedFileReadResult, alloc: Allocator) void {
            alloc.free(self.data);
        }
    };

    pub const FileWriteResult = struct {
        count: usize = 0,
        eof: bool = false,
    };

    pub fn init(alloc: Allocator, sender: Send) Qga {
        return .{ .alloc = alloc, .sender = sender };
    }

    pub fn deinit(self: *Qga) void {
        self.line_buf.deinit(self.alloc);
        self.guest_ips.deinit(self.alloc);
        self.exec_out.deinit(self.alloc);
        self.exec_err.deinit(self.alloc);
        self.file_read_buf.deinit(self.alloc);
    }

    fn send(self: *Qga, json: []const u8) void {
        self.sender.call(json);
    }

    /// guest-sync: flushes the guest's parser state; the response echoes
    /// the id, confirming a live agent.
    pub fn sync(self: *Qga, id: i64) void {
        var buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(
            &buf,
            "{{\"execute\":\"guest-sync\",\"arguments\":{{\"id\":{d}}}}}\n",
            .{id},
        ) catch return;
        self.send(msg);
    }

    /// guest-ping: liveness probe (empty return on success).
    pub fn ping(self: *Qga) void {
        self.send("{\"execute\":\"guest-ping\"}\n");
    }

    pub fn isConnected(self: *const Qga) bool {
        return self.connected.load(.acquire);
    }

    pub fn watchedResponseReady(self: *const Qga, request: WatchedRequest) bool {
        return self.watched_response_id.load(.acquire) == request.id;
    }

    pub fn watchedResponseFailed(self: *const Qga, request: WatchedRequest) bool {
        if (!self.watchedResponseReady(request)) return false;
        return self.watched_response_error.load(.acquire);
    }

    /// Graceful guest shutdown ("powerdown"), reboot ("reboot") or
    /// halt ("halt"). The agent acks and then systemd powers off — the
    /// machine stops via the existing PSCI SYSTEM_OFF path.
    pub fn shutdown(self: *Qga, mode: []const u8) void {
        var buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(
            &buf,
            "{{\"execute\":\"guest-shutdown\",\"arguments\":{{\"mode\":\"{s}\"}}}}\n",
            .{mode},
        ) catch return;
        self.send(msg);
    }

    /// Set the guest's wall clock to `epoch_ns` (host time). Needed after
    /// restore-from-disk; an in-memory pause keeps time correct by itself
    /// (CNTVCT is host-based).
    pub fn setTime(self: *Qga, epoch_ns: i64) void {
        var buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(
            &buf,
            "{{\"execute\":\"guest-set-time\",\"arguments\":{{\"time\":{d}}}}}\n",
            .{epoch_ns},
        ) catch return;
        self.send(msg);
    }

    /// Ask for the guest's interfaces; the parsed IPv4 list lands in
    /// guest_ips via feed().
    pub fn queryNetworkInterfaces(self: *Qga) void {
        self.send("{\"execute\":\"guest-network-get-interfaces\"}\n");
    }

    pub fn trimFilesystems(self: *Qga) void {
        self.send("{\"execute\":\"guest-fstrim\"}\n");
    }

    pub fn freezeFilesystems(self: *Qga) WatchedRequest {
        return self.sendWatched("guest-fsfreeze-freeze");
    }

    pub fn thawFilesystems(self: *Qga) WatchedRequest {
        return self.sendWatched("guest-fsfreeze-thaw");
    }

    /// Spawn a program in the guest via guest-exec with output capture.
    /// argv[0] is the program path. The pid arrives in execPid() once
    /// the watched response is ready; poll completion through
    /// execStatusRequest(). The guest must allow the RPC
    /// (automation.enable in the guest module).
    pub fn exec(self: *Qga, argv: []const []const u8) !WatchedRequest {
        return self.execWithOptions(argv, .{});
    }

    /// Spawn a program in the guest via guest-exec with optional env
    /// variables (`"KEY=VALUE"`) and stdin bytes.
    pub fn execWithOptions(
        self: *Qga,
        argv: []const []const u8,
        options: ExecOptions,
    ) !WatchedRequest {
        if (argv.len == 0) return error.InvalidArgument;
        for (argv) |arg| {
            if (!std.unicode.utf8ValidateSlice(arg)) return error.InvalidArgument;
        }
        for (options.env) |entry| {
            if (!std.unicode.utf8ValidateSlice(entry)) return error.InvalidArgument;
        }
        if (options.input_data) |input| {
            if (input.len > FILE_BYTES_MAX) return error.PayloadTooLarge;
        }
        var input_b64: ?[]u8 = null;
        defer if (input_b64) |buf| self.alloc.free(buf);
        if (options.input_data) |input| {
            const enc_len = std.base64.standard.Encoder.calcSize(input.len);
            const buf = try self.alloc.alloc(u8, enc_len);
            _ = std.base64.standard.Encoder.encode(buf, input);
            input_b64 = buf;
        }

        const request_id = self.next_request_id.fetchAdd(1, .monotonic);

        // Serialized through std.json so arbitrary argv/env bytes (quotes,
        // backslashes, control characters) are escaped correctly. Omit
        // optional fields when empty to stay minimal and backwards-compatible.
        const json = if (options.env.len == 0 and input_b64 == null) blk: {
            const Payload = struct {
                execute: []const u8,
                arguments: struct {
                    path: []const u8,
                    arg: []const []const u8,
                    @"capture-output": bool,
                },
                id: u64,
            };
            break :blk try std.json.Stringify.valueAlloc(self.alloc, Payload{
                .execute = "guest-exec",
                .arguments = .{
                    .path = argv[0],
                    .arg = argv[1..],
                    .@"capture-output" = options.capture_output,
                },
                .id = request_id,
            }, .{});
        } else blk: {
            const Payload = struct {
                execute: []const u8,
                arguments: struct {
                    path: []const u8,
                    arg: []const []const u8,
                    env: ?[]const []const u8 = null,
                    @"input-data": ?[]const u8 = null,
                    @"capture-output": bool,
                },
                id: u64,
            };
            break :blk try std.json.Stringify.valueAlloc(self.alloc, Payload{
                .execute = "guest-exec",
                .arguments = .{
                    .path = argv[0],
                    .arg = argv[1..],
                    .env = if (options.env.len > 0) options.env else null,
                    .@"input-data" = input_b64,
                    .@"capture-output" = options.capture_output,
                },
                .id = request_id,
            }, .{ .emit_null_optional_fields = false });
        };
        defer self.alloc.free(json);
        const line = try std.mem.concat(self.alloc, u8, &.{ json, "\n" });
        defer self.alloc.free(line);

        {
            self.state_mutex.lockUncancelable(io());
            defer self.state_mutex.unlock(io());
            self.exec_pid.store(-1, .release);
            self.watched_kind.store(@backingInt(WatchedKind.exec), .release);
            self.watched_request_id.store(request_id, .release);
        }
        self.send(line);
        return .{ .id = request_id };
    }

    /// Poll a spawned process; the payload lands in execResult() once
    /// the watched response is ready.
    pub fn execStatusRequest(self: *Qga, pid: i64) WatchedRequest {
        const request_id = self.next_request_id.fetchAdd(1, .monotonic);
        {
            self.state_mutex.lockUncancelable(io());
            defer self.state_mutex.unlock(io());
            self.exec_status = .{};
            self.exec_out.clearRetainingCapacity();
            self.exec_err.clearRetainingCapacity();
            self.watched_kind.store(@backingInt(WatchedKind.exec_status), .release);
            self.watched_request_id.store(request_id, .release);
        }
        var buffer: [128]u8 = undefined;
        const message = std.fmt.bufPrint(
            &buffer,
            "{{\"execute\":\"guest-exec-status\",\"arguments\":{{\"pid\":{d}}},\"id\":{d}}}\n",
            .{ pid, request_id },
        ) catch unreachable;
        self.send(message);
        return .{ .id = request_id };
    }

    pub fn execPid(self: *Qga) ?i64 {
        self.state_mutex.lockUncancelable(io());
        defer self.state_mutex.unlock(io());
        const pid = self.exec_pid.load(.acquire);
        return if (pid < 0) null else pid;
    }

    /// Valid only after the corresponding execStatusRequest's watched
    /// response is ready; the slices alias buffers reused by the next
    /// poll — copy before issuing another request.
    pub fn execResult(self: *Qga) ExecResult {
        self.state_mutex.lockUncancelable(io());
        defer self.state_mutex.unlock(io());
        return .{
            .status = self.exec_status,
            .out = self.exec_out.items,
            .err = self.exec_err.items,
        };
    }

    /// Thread-safe owned copy of the latest guest-exec-status result.
    pub fn copyExecResult(self: *Qga, alloc: Allocator) !OwnedExecResult {
        self.state_mutex.lockUncancelable(io());
        defer self.state_mutex.unlock(io());
        const out_copy = try alloc.dupe(u8, self.exec_out.items);
        errdefer alloc.free(out_copy);
        const err_copy = try alloc.dupe(u8, self.exec_err.items);
        return .{
            .status = self.exec_status,
            .out = out_copy,
            .err = err_copy,
        };
    }

    /// Open a file inside the guest via guest-file-open. The handle lands
    /// in fileHandle() once the watched response is ready.
    pub fn fileOpen(self: *Qga, path: []const u8, mode: []const u8) !WatchedRequest {
        if (path.len == 0 or path.len > PATH_BYTES_MAX) return error.InvalidArgument;
        if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidArgument;
        if (!std.unicode.utf8ValidateSlice(path)) return error.InvalidArgument;
        if (!isValidFileMode(mode)) return error.InvalidArgument;

        const request_id = self.next_request_id.fetchAdd(1, .monotonic);

        const Payload = struct {
            execute: []const u8,
            arguments: struct {
                path: []const u8,
                mode: []const u8,
            },
            id: u64,
        };
        const json = try std.json.Stringify.valueAlloc(self.alloc, Payload{
            .execute = "guest-file-open",
            .arguments = .{ .path = path, .mode = mode },
            .id = request_id,
        }, .{});
        defer self.alloc.free(json);
        const line = try std.mem.concat(self.alloc, u8, &.{ json, "\n" });
        defer self.alloc.free(line);

        {
            self.state_mutex.lockUncancelable(io());
            defer self.state_mutex.unlock(io());
            self.file_handle.store(-1, .release);
            self.watched_kind.store(@backingInt(WatchedKind.file_open), .release);
            self.watched_request_id.store(request_id, .release);
        }
        self.send(line);
        return .{ .id = request_id };
    }

    /// Read up to `count` bytes from an open guest file handle (capped at
    /// FILE_BYTES_MAX). Decoded bytes land in fileReadResult().
    pub fn fileRead(self: *Qga, handle: i64, count: usize) !WatchedRequest {
        if (handle < 0 or count == 0 or count > FILE_BYTES_MAX) return error.InvalidArgument;
        const request_id = self.next_request_id.fetchAdd(1, .monotonic);
        {
            self.state_mutex.lockUncancelable(io());
            defer self.state_mutex.unlock(io());
            self.file_read_eof = false;
            self.file_read_count = 0;
            self.file_read_buf.clearRetainingCapacity();
            self.watched_kind.store(@backingInt(WatchedKind.file_read), .release);
            self.watched_request_id.store(request_id, .release);
        }

        var buffer: [160]u8 = undefined;
        const message = std.fmt.bufPrint(
            &buffer,
            "{{\"execute\":\"guest-file-read\",\"arguments\":{{\"handle\":{d},\"count\":{d}}},\"id\":{d}}}\n",
            .{ handle, count, request_id },
        ) catch unreachable;
        self.send(message);
        return .{ .id = request_id };
    }

    /// Write raw bytes (base64-encoded on the wire) to an open guest file
    /// handle (capped at FILE_BYTES_MAX). Byte count lands in fileWriteResult().
    pub fn fileWrite(self: *Qga, handle: i64, data: []const u8) !WatchedRequest {
        if (handle < 0) return error.InvalidArgument;
        if (data.len > FILE_BYTES_MAX) return error.PayloadTooLarge;

        const enc_len = std.base64.standard.Encoder.calcSize(data.len);
        const encoded = try self.alloc.alloc(u8, enc_len);
        defer self.alloc.free(encoded);
        _ = std.base64.standard.Encoder.encode(encoded, data);

        const request_id = self.next_request_id.fetchAdd(1, .monotonic);

        const Payload = struct {
            execute: []const u8,
            arguments: struct {
                handle: i64,
                @"buf-b64": []const u8,
            },
            id: u64,
        };
        const json = try std.json.Stringify.valueAlloc(self.alloc, Payload{
            .execute = "guest-file-write",
            .arguments = .{ .handle = handle, .@"buf-b64" = encoded },
            .id = request_id,
        }, .{});
        defer self.alloc.free(json);
        const line = try std.mem.concat(self.alloc, u8, &.{ json, "\n" });
        defer self.alloc.free(line);

        {
            self.state_mutex.lockUncancelable(io());
            defer self.state_mutex.unlock(io());
            self.file_write_count = 0;
            self.file_write_eof = false;
            self.watched_kind.store(@backingInt(WatchedKind.file_write), .release);
            self.watched_request_id.store(request_id, .release);
        }
        self.send(line);
        return .{ .id = request_id };
    }

    /// Close an open guest file handle via guest-file-close.
    pub fn fileClose(self: *Qga, handle: i64) !WatchedRequest {
        if (handle < 0) return error.InvalidArgument;
        const request_id = self.next_request_id.fetchAdd(1, .monotonic);
        {
            self.state_mutex.lockUncancelable(io());
            defer self.state_mutex.unlock(io());
            self.watched_kind.store(@backingInt(WatchedKind.file_close), .release);
            self.watched_request_id.store(request_id, .release);
        }

        var buffer: [128]u8 = undefined;
        const message = std.fmt.bufPrint(
            &buffer,
            "{{\"execute\":\"guest-file-close\",\"arguments\":{{\"handle\":{d}}},\"id\":{d}}}\n",
            .{ handle, request_id },
        ) catch unreachable;
        self.send(message);
        return .{ .id = request_id };
    }

    pub fn fileHandle(self: *Qga) ?i64 {
        self.state_mutex.lockUncancelable(io());
        defer self.state_mutex.unlock(io());
        const handle = self.file_handle.load(.acquire);
        return if (handle < 0) null else handle;
    }

    /// Valid only after the corresponding fileRead watched response is ready.
    pub fn fileReadResult(self: *Qga) FileReadResult {
        self.state_mutex.lockUncancelable(io());
        defer self.state_mutex.unlock(io());
        return .{
            .count = self.file_read_count,
            .eof = self.file_read_eof,
            .data = self.file_read_buf.items,
        };
    }

    /// Thread-safe owned copy of the latest guest-file-read result.
    pub fn copyFileReadResult(self: *Qga, alloc: Allocator) !OwnedFileReadResult {
        self.state_mutex.lockUncancelable(io());
        defer self.state_mutex.unlock(io());
        return .{
            .count = self.file_read_count,
            .eof = self.file_read_eof,
            .data = try alloc.dupe(u8, self.file_read_buf.items),
        };
    }

    /// Valid only after the corresponding fileWrite watched response is ready.
    pub fn fileWriteResult(self: *Qga) FileWriteResult {
        self.state_mutex.lockUncancelable(io());
        defer self.state_mutex.unlock(io());
        return .{
            .count = self.file_write_count,
            .eof = self.file_write_eof,
        };
    }

    fn isValidFileMode(mode: []const u8) bool {
        const allowed = [_][]const u8{ "r", "rb", "w", "wb", "a", "ab", "r+", "rb+", "w+", "wb+" };
        for (allowed) |m| {
            if (std.mem.eql(u8, mode, m)) return true;
        }
        return false;
    }

    /// Feed guest→host bytes (console port output). Called on the vCPU
    /// thread; parses complete newline-terminated JSON responses.
    pub fn feed(self: *Qga, data: []const u8) void {
        var remaining = data;
        while (remaining.len > 0) {
            if (std.mem.indexOfScalar(u8, remaining, '\n')) |newline| {
                if (!self.appendLineSegment(remaining[0..newline])) return;
                self.handleLine(self.line_buf.items);
                self.line_buf.clearRetainingCapacity();
                remaining = remaining[newline + 1 ..];
                continue;
            }
            if (!self.appendLineSegment(remaining)) return;
            return;
        }
    }

    fn appendLineSegment(self: *Qga, data: []const u8) bool {
        std.debug.assert(self.line_buf.items.len <= LINE_MAX);
        const available = LINE_MAX - self.line_buf.items.len;
        if (data.len <= available) {
            self.line_buf.appendSlice(self.alloc, data) catch return false;
            return true;
        }
        for (data) |byte| {
            if (self.line_buf.items.len >= LINE_MAX) {
                // Hostile/corrupt stream: drop the line.
                self.line_buf.clearRetainingCapacity();
            }
            self.line_buf.append(self.alloc, byte) catch return false;
        }
        return true;
    }

    fn handleLine(self: *Qga, line: []const u8) void {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len == 0) return;

        var stack_allocator_buffer: [parse_scratch_bytes]u8 = undefined;

        var stack_allocator: std.heap.BufferFirstAllocator = .init(&stack_allocator_buffer, self.alloc);
        var parsed = std.json.parseFromSlice(
            std.json.Value,
            stack_allocator.allocator(),
            trimmed,
            .{},
        ) catch {
            log.debug("unparseable agent line ({} bytes)", .{trimmed.len});
            return;
        };
        defer parsed.deinit();

        const root = parsed.value;
        if (root != .object) return;
        self.connected.store(true, .release);

        if (root.object.get("error")) |err| {
            self.responses_seen += 1;
            if (err == .object) {
                if (err.object.get("desc")) |desc| {
                    if (desc == .string) log.warn("guest agent error: {s}", .{desc.string});
                }
            }
            self.state_mutex.lockUncancelable(io());
            defer self.state_mutex.unlock(io());
            if (self.matchesWatchedRequestIdLocked(root)) |request_id| {
                // Ignore duplicate late frames for an already-completed watched request.
                if (self.watched_response_id.load(.acquire) != request_id) {
                    self.recordWatchedResponseLocked(request_id, true);
                }
            }
            return;
        }

        const ret_opt = root.object.get("return");
        if (ret_opt != null) self.responses_seen += 1;

        const handled_watched = blk: {
            self.state_mutex.lockUncancelable(io());
            defer self.state_mutex.unlock(io());
            const request_id = self.matchesWatchedRequestIdLocked(root) orelse break :blk false;
            // Ignore duplicate late frames for an already-completed watched request.
            if (self.watched_response_id.load(.acquire) == request_id) break :blk true;

            const kind: WatchedKind = @fromBackingInt(@intCast(self.watched_kind.load(.acquire)));
            var parse_failed = false;
            if (ret_opt) |ret| {
                switch (kind) {
                    .none, .generic => {},
                    .file_open => {
                        if (ret == .integer and ret.integer >= 0) {
                            self.file_handle.store(ret.integer, .release);
                        } else {
                            parse_failed = true;
                        }
                    },
                    .file_read => {
                        if (ret != .object or !self.parseFileReadObject(ret.object)) {
                            parse_failed = true;
                        }
                    },
                    .file_write => {
                        if (ret != .object or !self.parseFileWriteObject(ret.object)) {
                            parse_failed = true;
                        }
                    },
                    .file_close => {
                        if (ret != .object) parse_failed = true;
                    },
                    .exec => {
                        if (ret != .object or !self.parseExecSpawnObject(ret.object)) {
                            parse_failed = true;
                        }
                    },
                    .exec_status => {
                        if (ret != .object or !self.parseExecStatusObject(ret.object)) {
                            parse_failed = true;
                        }
                    },
                }
            } else {
                // Matched watched response carrying neither "error" nor "return".
                parse_failed = true;
            }

            // Signal readiness only after the payload above is stored, so a
            // waiter that observes the watched id also sees the parsed data.
            self.recordWatchedResponseLocked(request_id, parse_failed);
            break :blk true;
        };

        if (!handled_watched) {
            if (ret_opt) |ret| {
                switch (ret) {
                    .integer => |val| {
                        self.last_sync_id = val;
                        log.info("guest agent sync id={d}", .{val});
                    },
                    .array => |ifaces| self.parseInterfaces(ifaces),
                    else => log.debug("guest agent response ok", .{}),
                }
            }
        }
    }

    fn matchesWatchedRequestIdLocked(self: *const Qga, root: std.json.Value) ?u64 {
        const id_value = root.object.get("id") orelse return null;
        if (id_value != .integer or id_value.integer < 0) return null;
        const request_id: u64 = @intCast(id_value.integer);
        if (self.watched_request_id.load(.acquire) != request_id) return null;
        return request_id;
    }

    fn parseFileReadObject(self: *Qga, obj: std.json.ObjectMap) bool {
        self.file_read_eof = false;
        self.file_read_count = 0;
        self.file_read_buf.clearRetainingCapacity();

        const count_val = obj.get("count") orelse return false;
        if (count_val != .integer or count_val.integer < 0) return false;
        const count_u64: u64 = @intCast(count_val.integer);
        if (count_u64 > FILE_BYTES_MAX) return false;

        const eof_val = obj.get("eof") orelse return false;
        if (eof_val != .bool) return false;

        if (count_u64 > 0) {
            const b64_val = obj.get("buf-b64") orelse return false;
            if (b64_val != .string) return false;
        }
        if (!self.decodeBase64Field(obj, "buf-b64", &self.file_read_buf)) {
            self.file_read_eof = false;
            self.file_read_count = 0;
            self.file_read_buf.clearRetainingCapacity();
            return false;
        }
        if (count_u64 > 0 and self.file_read_buf.items.len == 0) {
            return false;
        }

        self.file_read_eof = eof_val.bool;
        self.file_read_count = @min(@as(usize, @intCast(count_u64)), self.file_read_buf.items.len);
        self.file_read_buf.items.len = self.file_read_count;
        return true;
    }

    fn parseFileWriteObject(self: *Qga, obj: std.json.ObjectMap) bool {
        self.file_write_count = 0;
        self.file_write_eof = false;

        const count_val = obj.get("count") orelse return false;
        if (count_val != .integer or count_val.integer < 0) return false;
        const count_u64: u64 = @intCast(count_val.integer);
        if (count_u64 > FILE_BYTES_MAX) return false;

        if (obj.get("eof")) |value| {
            if (value != .bool) return false;
            self.file_write_eof = value.bool;
        }
        self.file_write_count = @intCast(count_u64);
        return true;
    }

    /// guest-exec returns {"pid": N}.
    fn parseExecSpawnObject(self: *Qga, obj: std.json.ObjectMap) bool {
        const pid = obj.get("pid") orelse return false;
        if (pid != .integer or pid.integer < 0) return false;
        self.exec_pid.store(pid.integer, .release);
        return true;
    }

    /// guest-exec-status returns {"exited": bool, ...} with optional base64 output streams.
    fn parseExecStatusObject(self: *Qga, obj: std.json.ObjectMap) bool {
        const exited = obj.get("exited") orelse return false;
        if (exited != .bool) return false;

        var status: ExecStatus = .{ .exited = exited.bool };
        if (obj.get("exitcode")) |value| {
            if (value != .integer) return false;
            status.exit_code = value.integer;
        }
        if (obj.get("signal")) |value| {
            if (value != .integer) return false;
            status.signal = value.integer;
        }
        if (obj.get("out-truncated")) |value| {
            if (value != .bool) return false;
            status.out_truncated = value.bool;
        }
        if (obj.get("err-truncated")) |value| {
            if (value != .bool) return false;
            status.err_truncated = value.bool;
        }
        self.exec_status = status;
        const out_ok = self.decodeBase64Field(obj, "out-data", &self.exec_out);
        const err_ok = self.decodeBase64Field(obj, "err-data", &self.exec_err);
        return out_ok and err_ok;
    }

    fn decodeBase64Field(
        self: *Qga,
        obj: std.json.ObjectMap,
        field: []const u8,
        dst: *std.ArrayListUnmanaged(u8),
    ) bool {
        dst.clearRetainingCapacity();
        const value = obj.get(field) orelse return true;
        if (value != .string) return false;
        if (value.string.len == 0) return true;
        const decoder = std.base64.standard.Decoder;
        const size = decoder.calcSizeForSlice(value.string) catch return false;
        if (size > FILE_BYTES_MAX) return false;
        dst.resize(self.alloc, size) catch return false;
        decoder.decode(dst.items, value.string) catch {
            dst.clearRetainingCapacity();
            return false;
        };
        return true;
    }

    fn sendWatched(self: *Qga, command: []const u8) WatchedRequest {
        const request_id = self.next_request_id.fetchAdd(1, .monotonic);
        {
            self.state_mutex.lockUncancelable(io());
            defer self.state_mutex.unlock(io());
            self.watched_kind.store(@backingInt(WatchedKind.generic), .release);
            self.watched_request_id.store(request_id, .release);
        }
        var buffer: [128]u8 = undefined;
        const message = std.fmt.bufPrint(
            &buffer,
            "{{\"execute\":\"{s}\",\"id\":{}}}\n",
            .{ command, request_id },
        ) catch unreachable;
        self.send(message);
        return .{ .id = request_id };
    }

    fn recordWatchedResponseLocked(self: *Qga, request_id: u64, failed: bool) void {
        self.watched_response_error.store(failed, .release);
        self.watched_response_id.store(request_id, .release);
    }

    /// Thread-safe copy of the latest guest IPv4 list (caller owns returned slice).
    pub fn copyGuestIps(self: *Qga, alloc: Allocator) ![]u8 {
        self.guest_ips_mutex.lockUncancelable(io());
        defer self.guest_ips_mutex.unlock(io());
        return alloc.dupe(u8, self.guest_ips.items);
    }

    fn io() std.Io {
        return std.Io.Threaded.global_single_threaded.io();
    }

    fn parseInterfaces(self: *Qga, ifaces: std.json.Array) void {
        self.guest_ips_mutex.lockUncancelable(io());
        defer self.guest_ips_mutex.unlock(io());
        self.guest_ips.clearRetainingCapacity();
        for (ifaces.items) |iface| {
            if (iface != .object) continue;
            if (iface.object.get("name")) |name| {
                if (name == .string and std.mem.eql(u8, name.string, "lo")) continue;
            }
            const addrs = iface.object.get("ip-addresses") orelse continue;
            if (addrs != .array) continue;
            for (addrs.array.items) |addr| {
                if (addr != .object) continue;
                const kind = addr.object.get("ip-address-type") orelse continue;
                if (kind != .string or !std.mem.eql(u8, kind.string, "ipv4")) continue;
                const ip = addr.object.get("ip-address") orelse continue;
                if (ip != .string) continue;
                if (self.guest_ips.items.len > 0) {
                    self.guest_ips.append(self.alloc, ',') catch return;
                }
                self.guest_ips.appendSlice(self.alloc, ip.string) catch return;
            }
        }
        if (self.guest_ips.items.len > 0) {
            log.info("guest ips: {s}", .{self.guest_ips.items});
        }
    }
};

const testing = std.testing;

var test_sent: std.ArrayListUnmanaged(u8) = .empty;
var test_send_calls: usize = 0;
fn testSend(data: []const u8, _: ?*anyopaque) void {
    test_send_calls += 1;
    test_sent.appendSlice(testing.allocator, data) catch {};
}

test "qga: commands serialize as newline-delimited JSON" {
    defer {
        test_sent.deinit(testing.allocator);
        test_sent = .empty;
        test_send_calls = 0;
    }
    var qga = Qga.init(testing.allocator, Send.initRaw(testSend, null));
    defer qga.deinit();

    qga.sync(42);
    qga.shutdown("powerdown");
    qga.setTime(1_700_000_000_000_000_000);
    qga.trimFilesystems();
    _ = qga.freezeFilesystems();
    _ = qga.thawFilesystems();

    const expected =
        "{\"execute\":\"guest-sync\",\"arguments\":{\"id\":42}}\n" ++
        "{\"execute\":\"guest-shutdown\",\"arguments\":{\"mode\":\"powerdown\"}}\n" ++
        "{\"execute\":\"guest-set-time\",\"arguments\":{\"time\":1700000000000000000}}\n" ++
        "{\"execute\":\"guest-fstrim\"}\n" ++
        "{\"execute\":\"guest-fsfreeze-freeze\",\"id\":1}\n" ++
        "{\"execute\":\"guest-fsfreeze-thaw\",\"id\":2}\n";
    try testing.expectEqualStrings(expected, test_sent.items);
    try testing.expectEqual(@as(usize, 6), test_send_calls);
}

test "qga: watched requests ignore unrelated responses" {
    defer {
        test_sent.deinit(testing.allocator);
        test_sent = .empty;
        test_send_calls = 0;
    }
    var qga = Qga.init(testing.allocator, Send.initRaw(testSend, null));
    defer qga.deinit();
    test_sent.clearRetainingCapacity();
    const request = qga.freezeFilesystems();

    qga.feed("{\"return\":{},\"id\":99}\n");
    try testing.expect(!qga.watchedResponseReady(request));
    qga.feed("{\"return\":{},\"id\":1}\n");
    try testing.expect(qga.watchedResponseReady(request));
    try testing.expect(!qga.watchedResponseFailed(request));
}

test "qga: feed parses split responses and sync ids" {
    var qga = Qga.init(testing.allocator, Send.initRaw(testSend, null));
    defer qga.deinit();

    // Response arrives split across feeds, plus a trailing partial line.
    qga.feed("{\"return\"");
    qga.feed(": 42}\n{\"return\": {}}\n{\"ret");
    try testing.expectEqual(@as(u64, 2), qga.responses_seen);
    try testing.expectEqual(@as(i64, 42), qga.last_sync_id.?);
    qga.feed("urn\": 7}\n");
    try testing.expectEqual(@as(u64, 3), qga.responses_seen);
    try testing.expectEqual(@as(i64, 7), qga.last_sync_id.?);
    try testing.expect(qga.isConnected());

    // Garbage lines don't count or crash.
    qga.feed("not json at all\n");
    try testing.expectEqual(@as(u64, 3), qga.responses_seen);
}

test "qga: partial line assembly allocation profile" {
    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    var qga = Qga.init(counted.allocator(), Send.initRaw(testSend, null));
    defer qga.deinit();
    var input: [1024]u8 = @splat('x');

    qga.feed(&input);
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(@as(usize, 1664), counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 0), counted.resize_index);
    try testing.expectEqual(input.len, qga.line_buf.items.len);
}

test "qga: sync response JSON parse allocation profile" {
    var qga = Qga.init(testing.allocator, Send.initRaw(testSend, null));
    defer qga.deinit();
    try qga.line_buf.ensureTotalCapacity(testing.allocator, 64);
    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    qga.alloc = counted.allocator();

    qga.feed("{\"return\":42}\n");
    qga.alloc = testing.allocator;
    try testing.expectEqual(@as(usize, 0), counted.allocations);
    try testing.expectEqual(@as(usize, 0), counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 0), counted.resize_index);
    try testing.expectEqual(@as(i64, 42), qga.last_sync_id.?);
}

test "qga: guest-exec serializes argv with JSON escaping" {
    defer {
        test_sent.deinit(testing.allocator);
        test_sent = .empty;
        test_send_calls = 0;
    }
    var qga = Qga.init(testing.allocator, Send.initRaw(testSend, null));
    defer qga.deinit();

    _ = try qga.exec(&.{ "/bin/sh", "-c", "echo \"hi\"" });
    const expected =
        "{\"execute\":\"guest-exec\",\"arguments\":{\"path\":\"/bin/sh\"," ++
        "\"arg\":[\"-c\",\"echo \\\"hi\\\"\"],\"capture-output\":true},\"id\":1}\n";
    try testing.expectEqualStrings(expected, test_sent.items);
}

test "qga: guest-exec pid and status round-trip" {
    defer {
        test_sent.deinit(testing.allocator);
        test_sent = .empty;
        test_send_calls = 0;
    }
    var qga = Qga.init(testing.allocator, Send.initRaw(testSend, null));
    defer qga.deinit();

    const spawn = try qga.exec(&.{"/bin/true"});
    try testing.expectEqual(@as(?i64, null), qga.execPid());
    qga.feed("{\"return\":{\"pid\":123},\"id\":1}\n");
    try testing.expect(qga.watchedResponseReady(spawn));
    try testing.expect(!qga.watchedResponseFailed(spawn));
    try testing.expectEqual(@as(i64, 123), qga.execPid().?);

    // Still-running poll: exited=false, no output.
    const running = qga.execStatusRequest(123);
    qga.feed("{\"return\":{\"exited\":false},\"id\":2}\n");
    try testing.expect(qga.watchedResponseReady(running));
    try testing.expect(!qga.execResult().status.exited);

    // Completed poll: exit code plus base64 stdout/stderr and a
    // truncation flag ("hello\n" / "boom").
    const done = qga.execStatusRequest(123);
    qga.feed("{\"return\":{\"exited\":true,\"exitcode\":2," ++
        "\"out-data\":\"aGVsbG8K\",\"err-data\":\"Ym9vbQ==\"," ++
        "\"out-truncated\":true},\"id\":3}\n");
    try testing.expect(qga.watchedResponseReady(done));
    const result = qga.execResult();
    try testing.expect(result.status.exited);
    try testing.expectEqual(@as(i64, 2), result.status.exit_code.?);
    try testing.expectEqual(@as(?i64, null), result.status.signal);
    try testing.expect(result.status.out_truncated);
    try testing.expect(!result.status.err_truncated);
    try testing.expectEqualStrings("hello\n", result.out);
    try testing.expectEqualStrings("boom", result.err);
}

test "qga: guest-exec rejects an empty argv and bad base64" {
    defer {
        test_sent.deinit(testing.allocator);
        test_sent = .empty;
        test_send_calls = 0;
    }
    var qga = Qga.init(testing.allocator, Send.initRaw(testSend, null));
    defer qga.deinit();

    try testing.expectError(error.InvalidArgument, qga.exec(&.{}));

    _ = qga.execStatusRequest(5);
    qga.feed("{\"return\":{\"exited\":true,\"exitcode\":0," ++
        "\"out-data\":\"@@not base64@@\"},\"id\":1}\n");
    // Undecodable output is dropped rather than half-written.
    try testing.expect(qga.execResult().status.exited);
    try testing.expectEqualStrings("", qga.execResult().out);
}

test "qga: guest-network-get-interfaces parses ipv4 addresses" {
    var qga = Qga.init(testing.allocator, Send.initRaw(testSend, null));
    defer qga.deinit();

    qga.feed("{\"return\": [" ++
        "{\"name\": \"lo\", \"ip-addresses\": [{\"ip-address-type\": \"ipv4\", \"ip-address\": \"127.0.0.1\"}]}," ++
        "{\"name\": \"eth0\", \"ip-addresses\": [" ++
        "{\"ip-address-type\": \"ipv6\", \"ip-address\": \"fe80::1\"}," ++
        "{\"ip-address-type\": \"ipv4\", \"ip-address\": \"10.0.2.15\"}]}" ++
        "]}\n");
    try testing.expectEqualStrings("10.0.2.15", qga.guest_ips.items);
    const copied = try qga.copyGuestIps(testing.allocator);
    defer testing.allocator.free(copied);
    try testing.expectEqualStrings("10.0.2.15", copied);
}

test "qga: guest-exec with env and stdin serializes safely" {
    defer {
        test_sent.deinit(testing.allocator);
        test_sent = .empty;
        test_send_calls = 0;
    }
    var qga = Qga.init(testing.allocator, Send.initRaw(testSend, null));
    defer qga.deinit();

    _ = try qga.execWithOptions(&.{ "/bin/sh", "-c", "cat" }, .{
        .env = &.{"FOO=bar\"baz"},
        .input_data = "hi\n",
    });
    const expected =
        "{\"execute\":\"guest-exec\",\"arguments\":{\"path\":\"/bin/sh\"," ++
        "\"arg\":[\"-c\",\"cat\"],\"env\":[\"FOO=bar\\\"baz\"]," ++
        "\"input-data\":\"aGkK\",\"capture-output\":true},\"id\":1}\n";
    try testing.expectEqualStrings(expected, test_sent.items);
}

test "qga: guest-file open/read/write/close round-trip and JSON escaping" {
    defer {
        test_sent.deinit(testing.allocator);
        test_sent = .empty;
        test_send_calls = 0;
    }
    var qga = Qga.init(testing.allocator, Send.initRaw(testSend, null));
    defer qga.deinit();

    const open_req = try qga.fileOpen("/tmp/\"quoted\"\\file.txt", "rb");
    try testing.expectEqualStrings(
        "{\"execute\":\"guest-file-open\",\"arguments\":" ++
            "{\"path\":\"/tmp/\\\"quoted\\\"\\\\file.txt\",\"mode\":\"rb\"},\"id\":1}\n",
        test_sent.items,
    );
    qga.feed("{\"return\":1001,\"id\":1}\n");
    try testing.expect(qga.watchedResponseReady(open_req));
    try testing.expectEqual(@as(?i64, 1001), qga.fileHandle());
    // Must not clobber last_sync_id when receiving a watched file handle.
    try testing.expectEqual(@as(?i64, null), qga.last_sync_id);

    test_sent.clearRetainingCapacity();
    const read_req = try qga.fileRead(1001, 4096);
    try testing.expectEqualStrings(
        "{\"execute\":\"guest-file-read\",\"arguments\":{\"handle\":1001,\"count\":4096},\"id\":2}\n",
        test_sent.items,
    );
    qga.feed("{\"return\":{\"count\":5,\"buf-b64\":\"aGVsbG8=\",\"eof\":true},\"id\":2}\n");
    try testing.expect(qga.watchedResponseReady(read_req));
    const read_res = qga.fileReadResult();
    try testing.expectEqual(@as(usize, 5), read_res.count);
    try testing.expect(read_res.eof);
    try testing.expectEqualStrings("hello", read_res.data);

    test_sent.clearRetainingCapacity();
    const write_req = try qga.fileWrite(1001, "world!");
    try testing.expectEqualStrings(
        "{\"execute\":\"guest-file-write\",\"arguments\":{\"handle\":1001,\"buf-b64\":\"d29ybGQh\"},\"id\":3}\n",
        test_sent.items,
    );
    qga.feed("{\"return\":{\"count\":6,\"eof\":false},\"id\":3}\n");
    try testing.expect(qga.watchedResponseReady(write_req));
    const write_res = qga.fileWriteResult();
    try testing.expectEqual(@as(usize, 6), write_res.count);
    try testing.expect(!write_res.eof);

    test_sent.clearRetainingCapacity();
    const close_req = try qga.fileClose(1001);
    try testing.expectEqualStrings(
        "{\"execute\":\"guest-file-close\",\"arguments\":{\"handle\":1001},\"id\":4}\n",
        test_sent.items,
    );
    qga.feed("{\"return\":{},\"id\":4}\n");
    try testing.expect(qga.watchedResponseReady(close_req));
}

test "qga: guest-file bounds and input validation" {
    var qga = Qga.init(testing.allocator, Send.initRaw(testSend, null));
    defer qga.deinit();

    try testing.expectError(error.InvalidArgument, qga.fileOpen("", "rb"));
    try testing.expectError(error.InvalidArgument, qga.fileOpen("/tmp/a\x00b", "rb"));
    try testing.expectError(error.InvalidArgument, qga.fileOpen("/tmp/ok", "invalid"));
    try testing.expectError(error.InvalidArgument, qga.fileRead(-1, 64));
    try testing.expectError(error.InvalidArgument, qga.fileRead(1, 0));
    try testing.expectError(error.InvalidArgument, qga.fileRead(1, Qga.FILE_BYTES_MAX + 1));
    try testing.expectError(error.InvalidArgument, qga.fileWrite(-1, "x"));
    try testing.expectError(error.InvalidArgument, qga.fileClose(-1));
    // Reject non-UTF-8 paths, argv, and env rather than emitting JSON integer arrays.
    try testing.expectError(error.InvalidArgument, qga.fileOpen("/tmp/\xff\xfe", "rb"));
    try testing.expectError(error.InvalidArgument, qga.exec(&.{"/bin/\xff"}));
    try testing.expectError(
        error.InvalidArgument,
        qga.execWithOptions(&.{"/bin/true"}, .{ .env = &.{"K=\xfe"} }),
    );
}

test "qga: unmatched object responses do not clobber exec state and bad file-read base64 fails" {
    defer {
        test_sent.deinit(testing.allocator);
        test_sent = .empty;
        test_send_calls = 0;
    }
    var qga = Qga.init(testing.allocator, Send.initRaw(testSend, null));
    defer qga.deinit();

    const spawn = try qga.exec(&.{"/bin/true"});
    qga.feed("{\"return\":{\"pid\":42},\"id\":1}\n");
    try testing.expect(qga.watchedResponseReady(spawn));
    try testing.expectEqual(@as(i64, 42), qga.execPid().?);

    // An unmatched response with a different id must NOT overwrite exec_pid or exec_status.
    qga.feed("{\"return\":{\"pid\":999},\"id\":999}\n");
    qga.feed("{\"return\":{\"exited\":true,\"exitcode\":77},\"id\":998}\n");
    try testing.expectEqual(@as(i64, 42), qga.execPid().?);
    try testing.expect(!qga.execResult().status.exited);

    // Corrupted buf-b64 on guest-file-read must record a watched error, not empty EOF ok.
    const read_req = try qga.fileRead(10, 64);
    qga.feed("{\"return\":{\"count\":5,\"buf-b64\":\"@@@bad-b64@@@\",\"eof\":true},\"id\":2}\n");
    try testing.expect(qga.watchedResponseReady(read_req));
    try testing.expect(qga.watchedResponseFailed(read_req));
    try testing.expectEqual(@as(usize, 0), qga.fileReadResult().data.len);
}

test "qga: malformed and wrong-shape matched-ID responses fail and never expose stale state" {
    defer {
        test_sent.deinit(testing.allocator);
        test_sent = .empty;
        test_send_calls = 0;
    }
    var qga = Qga.init(testing.allocator, Send.initRaw(testSend, null));
    defer qga.deinit();

    // Seed valid exec_status output first.
    const ok_status = qga.execStatusRequest(7);
    qga.feed("{\"return\":{\"exited\":true,\"exitcode\":0,\"out-data\":\"aGk=\",\"err-data\":\"ZXI=\"},\"id\":1}\n");
    try testing.expect(qga.watchedResponseReady(ok_status));
    try testing.expect(!qga.watchedResponseFailed(ok_status));
    try testing.expectEqualStrings("hi", qga.execResult().out);

    // Next execStatusRequest must clear stale state before response arrives.
    const bad_status_empty = qga.execStatusRequest(7);
    try testing.expect(!qga.execResult().status.exited);
    try testing.expectEqualStrings("", qga.execResult().out);
    try testing.expectEqualStrings("", qga.execResult().err);
    qga.feed("{\"return\":{},\"id\":2}\n");
    try testing.expect(qga.watchedResponseReady(bad_status_empty));
    try testing.expect(qga.watchedResponseFailed(bad_status_empty));
    try testing.expect(!qga.execResult().status.exited);

    // Wrong JSON type (integer) for exec_status must fail, not silently succeed as sync.
    const bad_status_int = qga.execStatusRequest(7);
    qga.feed("{\"return\":123,\"id\":3}\n");
    try testing.expect(qga.watchedResponseReady(bad_status_int));
    try testing.expect(qga.watchedResponseFailed(bad_status_int));

    // Matched-ID exec missing "pid" must fail.
    const bad_exec = try qga.exec(&.{"/bin/true"});
    qga.feed("{\"return\":{},\"id\":4}\n");
    try testing.expect(qga.watchedResponseReady(bad_exec));
    try testing.expect(qga.watchedResponseFailed(bad_exec));
    try testing.expectEqual(@as(?i64, null), qga.execPid());

    // Matched-ID file_open returning object instead of non-negative int must fail.
    const bad_open = try qga.fileOpen("/tmp/x", "rb");
    qga.feed("{\"return\":{},\"id\":5}\n");
    try testing.expect(qga.watchedResponseReady(bad_open));
    try testing.expect(qga.watchedResponseFailed(bad_open));
    try testing.expectEqual(@as(?i64, null), qga.fileHandle());

    // Seed valid fileRead then verify next fileRead clears stale buffer and rejects missing buf-b64/eof.
    const ok_read = try qga.fileRead(10, 64);
    qga.feed("{\"return\":{\"count\":2,\"buf-b64\":\"b2s=\",\"eof\":false},\"id\":6}\n");
    try testing.expect(!qga.watchedResponseFailed(ok_read));
    try testing.expectEqualStrings("ok", qga.fileReadResult().data);

    const bad_read_no_b64 = try qga.fileRead(10, 64);
    try testing.expectEqual(@as(usize, 0), qga.fileReadResult().data.len);
    qga.feed("{\"return\":{\"count\":5,\"eof\":false},\"id\":7}\n");
    try testing.expect(qga.watchedResponseReady(bad_read_no_b64));
    try testing.expect(qga.watchedResponseFailed(bad_read_no_b64));

    const bad_read_no_eof = try qga.fileRead(10, 64);
    qga.feed("{\"return\":{\"count\":2,\"buf-b64\":\"b2s=\"},\"id\":8}\n");
    try testing.expect(qga.watchedResponseReady(bad_read_no_eof));
    try testing.expect(qga.watchedResponseFailed(bad_read_no_eof));

    // Matched-ID file_write missing "count" must fail.
    const bad_write = try qga.fileWrite(10, "abc");
    qga.feed("{\"return\":{},\"id\":9}\n");
    try testing.expect(qga.watchedResponseReady(bad_write));
    try testing.expect(qga.watchedResponseFailed(bad_write));

    // Matched-ID frame with neither "return" nor "error" must fail.
    const missing_ret = try qga.fileClose(10);
    qga.feed("{\"id\":10}\n");
    try testing.expect(qga.watchedResponseReady(missing_ret));
    try testing.expect(qga.watchedResponseFailed(missing_ret));

    // Duplicate response for an already-completed watched ID must not overwrite result.
    const dup_read = try qga.fileRead(10, 64);
    qga.feed("{\"return\":{\"count\":2,\"buf-b64\":\"b2s=\",\"eof\":true},\"id\":11}\n");
    qga.feed("{\"return\":{\"count\":3,\"buf-b64\":\"YmFk\",\"eof\":false},\"id\":11}\n");
    try testing.expect(qga.watchedResponseReady(dup_read));
    try testing.expect(!qga.watchedResponseFailed(dup_read));
    var owned = try qga.copyFileReadResult(testing.allocator);
    defer owned.deinit(testing.allocator);
    try testing.expectEqualStrings("ok", owned.data);
    try testing.expect(owned.eof);
}

test "qga: late duplicate error frame does not flip watchedResponseFailed" {
    defer {
        test_sent.deinit(testing.allocator);
        test_sent = .empty;
        test_send_calls = 0;
    }
    var qga = Qga.init(testing.allocator, Send.initRaw(testSend, null));
    defer qga.deinit();

    const req = try qga.fileRead(10, 64);
    qga.feed("{\"return\":{\"count\":2,\"buf-b64\":\"b2s=\",\"eof\":true},\"id\":1}\n");
    try testing.expect(qga.watchedResponseReady(req));
    try testing.expect(!qga.watchedResponseFailed(req));

    // Late duplicate "error" frame for the same already-completed request ID must be ignored.
    qga.feed("{\"error\":{\"class\":\"GenericError\",\"desc\":\"late duplicate\"},\"id\":1}\n");
    try testing.expect(qga.watchedResponseReady(req));
    try testing.expect(!qga.watchedResponseFailed(req));
    try testing.expectEqualStrings("ok", qga.fileReadResult().data);
}
