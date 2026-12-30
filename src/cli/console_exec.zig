//! Run a command in a guest over its interactive console, with no
//! guest agent required.
//!
//! Scripts are encoded for a separate shell with stdin disconnected. The outer
//! console shell emits the exit marker, so script syntax cannot swallow it.
//! Both in-process sessions and MCP child pipes share encoding and matching.

const std = @import("std");
const Allocator = std.mem.Allocator;

const global = @import("../global.zig");
const machine = @import("../machine/main.zig");
const thread_compat = @import("../compat/thread.zig");

const log = std.log.scoped(.cli);

pub const MARKER_PREFIX = "__BRVM_";

pub const MarkerHit = struct {
    /// Offset in the window where the marker line begins (captured
    /// output ends here).
    start: usize,
    exit_code: i64,
};

pub const RxSnapshot = machine.Machine.ConsoleRxSnapshot;
pub const RxPacer = machine.Machine.ConsoleRxPacer;

pub const Transport = struct {
    context: *anyopaque,
    write: *const fn (context: *anyopaque, data: []const u8) void,
    wait_ready: *const fn (context: *anyopaque, timeout_ns: u64) bool,
    /// Optional probe returning free bytes in the guest console RX buffer.
    /// When set, Session.run bounds every write to available space and waits
    /// for the guest to drain before sending the next chunk.
    rx_available: ?*const fn (context: *anyopaque) usize = null,
    /// Optional machine-owned drain-aware pacing hook so a probed-but-idle
    /// secondary console (e.g. PL011 touched at boot while hvc0 runs the shell)
    /// cannot stall writes, while persisting stall state across Session instances.
    rx_available_paced: ?*const fn (context: *anyopaque, initial: bool) usize = null,
};

/// A random nonce avoids collisions with script text and output from older calls.
pub fn markerText(buf: []u8, nonce: [16]u8) []const u8 {
    return std.fmt.bufPrint(buf, MARKER_PREFIX ++ "{s}_RC_", .{
        std.fmt.bytesToHex(nonce, .lower),
    }) catch unreachable;
}

/// Bound both source bytes and the encoded line for single-line interactive shells.
pub const COMMAND_BYTES_MAX: usize = 768;
const COMMAND_LINE_BYTES_MAX: usize = 1023;
/// Maximum script size delivered via chunked base64 heredoc over console.
pub const SCRIPT_BYTES_MAX: usize = 64 * 1024;
/// Base64 line length (multiple of 4, kept well below POSIX MAX_CANON=255).
const BASE64_CHUNK_CHARS: usize = 192;

/// Encode a command or script up to SCRIPT_BYTES_MAX for console delivery.
/// Uses the compact single-line form when it fits within COMMAND_LINE_BYTES_MAX,
/// and upgrades seamlessly to chunked base64 heredoc lines for larger scripts.
pub fn commandPayload(
    alloc: Allocator,
    command: []const u8,
    marker: []const u8,
) error{ CommandTooLong, InvalidCommand, OutOfMemory }![]u8 {
    if (command.len > SCRIPT_BYTES_MAX) return error.CommandTooLong;
    if (std.mem.indexOfScalar(u8, command, 0) != null) return error.InvalidCommand;
    if (marker.len == 0 or std.mem.indexOfAny(u8, marker, "\r\n'\x00") != null) {
        return error.InvalidCommand;
    }

    if (command.len <= COMMAND_BYTES_MAX) {
        if (commandLine(alloc, command, marker)) |single| {
            return single;
        } else |err| switch (err) {
            error.CommandTooLong => {},
            else => return err,
        }
    }

    const encoded_len = std.base64.standard.Encoder.calcSize(command.len);
    const encoded = try alloc.alloc(u8, encoded_len);
    defer alloc.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, command);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    const header = try std.fmt.allocPrint(alloc, "_s=$(base64 -d <<'__B64_{s}__'\n", .{marker});
    defer alloc.free(header);
    try out.appendSlice(alloc, header);

    var offset: usize = 0;
    while (offset < encoded.len) {
        const end = @min(offset + BASE64_CHUNK_CHARS, encoded.len);
        try out.appendSlice(alloc, encoded[offset..end]);
        try out.append(alloc, '\n');
        offset = end;
    }

    const trailer = try std.fmt.allocPrint(
        alloc,
        "__B64_{s}__\n); printf '\\036{s}BEGIN\\037'; sh -c \"$_s\" </dev/null; " ++
            "_r=$?; unset _s; echo {s}$_r\n",
        .{ marker, marker, marker },
    );
    defer alloc.free(trailer);
    try out.appendSlice(alloc, trailer);
    return out.toOwnedSlice(alloc);
}

/// The outer shell owns both output fences. Quote printable script bytes as
/// data, and encode control bytes so tty editing cannot interpret them.
pub fn commandLine(
    alloc: Allocator,
    command: []const u8,
    marker: []const u8,
) error{ CommandTooLong, InvalidCommand, OutOfMemory }![]u8 {
    if (command.len > COMMAND_BYTES_MAX) return error.CommandTooLong;
    if (std.mem.indexOfScalar(u8, command, 0) != null) return error.InvalidCommand;
    var encoded: [COMMAND_BYTES_MAX * 5]u8 = undefined;
    var length: usize = 0;
    for (command) |byte| {
        if (byte == '\\' or byte == '\'') {
            const escaped = if (byte == '\\') "\\\\" else "'\\''";
            @memcpy(encoded[length..][0..escaped.len], escaped);
            length += escaped.len;
        } else if (byte >= 0x20 and byte <= 0x7e) {
            encoded[length] = byte;
            length += 1;
        } else {
            encoded[length..][0..5].* = .{
                '\\', '0', '0' + (byte >> 6), '0' + ((byte >> 3) & 7), '0' + (byte & 7),
            };
            length += 5;
        }
    }
    const format = "printf '\\036{s}BEGIN\\037'; " ++
        "sh -c \"$(printf '%b' '{s}')\" </dev/null; echo {s}$?\n";
    const line = try std.fmt.allocPrint(alloc, format, .{ marker, encoded[0..length], marker });
    if (line.len > COMMAND_LINE_BYTES_MAX) {
        alloc.free(line);
        return error.CommandTooLong;
    }
    return line;
}

/// Find a complete marker and shell exit status terminated by CR or LF. The command echo
/// carries the marker with a literal "$?" and so does not match.
pub fn findMarker(window: []const u8, marker_text: []const u8) ?MarkerHit {
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, window, search, marker_text)) |idx| {
        const tail = window[idx + marker_text.len ..];
        var digits: usize = 0;
        while (digits < tail.len and std.ascii.isDigit(tail[digits])) digits += 1;
        if (digits > 0 and digits < tail.len and
            (tail[digits] == '\r' or tail[digits] == '\n'))
        {
            const exit_code = std.fmt.parseInt(u8, tail[0..digits], 10) catch {
                search = idx + marker_text.len + digits;
                continue;
            };
            return .{ .start = idx, .exit_code = exit_code };
        }
        search = idx + 1;
    }
    return null;
}

/// Drop everything through the emitted begin fence, including wrapped tty
/// echoes and restored prompts. The injected line contains escaped controls,
/// so only the executed printf can produce this fence.
pub fn stripCommandEcho(output: []const u8, marker_text: []const u8) []const u8 {
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, output, search, marker_text)) |marker| {
        const end = marker + marker_text.len;
        if (marker > 0 and output[marker - 1] == '\x1e' and
            std.mem.startsWith(u8, output[end..], "BEGIN\x1f"))
            return output[end + "BEGIN\x1f".len ..];
        search = end;
    }
    return output;
}

/// An in-process console-exec session over one Machine: buffers the
/// guest console and runs marker-delimited commands against it. The
/// Machine must already be running with its console output routed here
/// via bind().
pub const Session = struct {
    alloc: Allocator,
    transport: Transport,
    mutex: std.Io.Mutex = .init,
    output_cond: std.Io.Condition = .init,
    cancel_cond: std.Io.Condition = .init,
    output: std.ArrayListUnmanaged(u8) = .empty,
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn init(alloc: Allocator, hw: *machine.Machine) Session {
        return initTransport(alloc, .{
            .context = hw,
            .write = machineWrite,
            .wait_ready = machineWaitReady,
            .rx_available = machineRxAvailable,
            .rx_available_paced = machineRxAvailablePaced,
        });
    }

    pub fn initTransport(alloc: Allocator, transport: Transport) Session {
        return .{ .alloc = alloc, .transport = transport };
    }

    pub fn deinit(self: *Session) void {
        self.output.deinit(self.alloc);
    }

    pub fn cancel(self: *Session) void {
        self.cancelled.store(true, .release);
        const io = global.io();
        self.mutex.lockUncancelable(io);
        self.output_cond.broadcast(io);
        self.cancel_cond.broadcast(io);
        self.mutex.unlock(io);
    }

    /// Route a Machine's console output into this session. Pass the
    /// session pointer as the Machine's console userdata.
    pub fn sink(data: []const u8, userdata: ?*anyopaque) void {
        const self: *Session = @ptrCast(@alignCast(userdata orelse return));
        const io = global.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.output.appendSlice(self.alloc, data) catch return;
        self.output_cond.signal(io);
    }

    pub const Result = struct {
        exit_code: i64,
        /// Captured output; owned by the caller.
        output: []u8,
    };

    /// Run one command and wait for completion. The returned output is
    /// allocated from `alloc` and owned by the caller.
    pub fn run(
        self: *Session,
        alloc: Allocator,
        command: []const u8,
        timeout_ms: u32,
    ) !Result {
        const io = global.io();
        var marker_buf: [48]u8 = undefined;
        var nonce: [16]u8 = undefined;
        io.random(&nonce);
        const marker = markerText(&marker_buf, nonce);

        const payload = try commandPayload(alloc, command, marker);
        defer alloc.free(payload);

        if (self.cancelled.load(.acquire)) return error.ExecCancelled;

        self.mutex.lockUncancelable(io);
        const start_pos = self.output.items.len;
        self.mutex.unlock(io);

        const timeout_ns = @as(u64, timeout_ms) * std.time.ns_per_ms;
        const deadline_ns = monotonicNs() +| timeout_ns;

        // Write in small <=256B line-aligned chunks paced against RX capacity
        // so large chunked scripts do not overflow PL011 (4 KiB) or
        // virtio-console (64 KiB) RX buffers.
        const max_write_chunk: usize = 256;
        const has_rx_probe = self.transport.rx_available_paced != null or
            self.transport.rx_available != null;
        var pos: usize = 0;
        while (pos < payload.len) {
            if (self.cancelled.load(.acquire)) return error.ExecCancelled;
            const next_nl = std.mem.indexOfScalarPos(u8, payload, pos, '\n');
            const line_end = if (next_nl) |nl| nl + 1 else payload.len;
            var chunk_len = @min(line_end - pos, max_write_chunk);

            if (self.transport.rx_available_paced) |rx_paced_fn| {
                const is_initial = pos == 0;
                var avail = rx_paced_fn(self.transport.context, is_initial);
                while (avail == 0) {
                    try self.waitDrainStep(deadline_ns);
                    avail = rx_paced_fn(self.transport.context, is_initial);
                }
                chunk_len = @min(chunk_len, avail);
            } else if (self.transport.rx_available) |rx_avail_fn| {
                var avail = rx_avail_fn(self.transport.context);
                while (avail == 0) {
                    try self.waitDrainStep(deadline_ns);
                    avail = rx_avail_fn(self.transport.context);
                }
                chunk_len = @min(chunk_len, avail);
            }

            self.transport.write(self.transport.context, payload[pos .. pos + chunk_len]);
            pos += chunk_len;

            if (!has_rx_probe and pos < payload.len and payload.len > max_write_chunk) {
                try self.waitDrainStep(deadline_ns);
            }
        }

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (true) {
            if (self.cancelled.load(.acquire)) return error.ExecCancelled;
            const window = self.output.items[@min(start_pos, self.output.items.len)..];
            const hit = findMarker(window, marker);
            if (hit) |result| {
                const captured = try alloc.dupe(
                    u8,
                    stripCommandEcho(window[0..result.start], marker),
                );
                return .{ .exit_code = result.exit_code, .output = captured };
            }
            const now_ns = monotonicNs();
            if (now_ns >= deadline_ns) return error.ExecTimeout;
            thread_compat.waitTimeout(&self.output_cond, io, &self.mutex, .{
                .duration = .{
                    .raw = .{ .nanoseconds = deadline_ns - now_ns },
                    .clock = .awake,
                },
            }) catch |err| switch (err) {
                error.Timeout => return error.ExecTimeout,
                else => return err,
            };
        }
    }

    /// Wait until startup and restore are complete, then round-trip a shell
    /// command. The durable machine notification prevents the probe from
    /// being overwritten by restore. Returns false on timeout or startup
    /// failure.
    pub fn waitForPrompt(
        self: *Session,
        alloc: Allocator,
        timeout_ms: u32,
        mode: enum { boot, restored },
    ) bool {
        if (self.cancelled.load(.acquire)) return false;
        const timeout_ns = @as(u64, timeout_ms) * std.time.ns_per_ms;
        const deadline_ns = monotonicNs() +| timeout_ns;
        if (!self.transport.wait_ready(self.transport.context, timeout_ns)) return false;
        // A restored idle shell may emit nothing until it receives input.
        if (mode == .boot and !self.waitForShellHint(deadline_ns)) return false;

        const now_ns = monotonicNs();
        if (now_ns >= deadline_ns) return false;
        const remaining_ms: u32 = @intCast(@min(
            @divTrunc(deadline_ns - now_ns, std.time.ns_per_ms) + 1,
            std.math.maxInt(u32),
        ));
        const probe = self.run(alloc, "true", remaining_ms) catch return false;
        alloc.free(probe.output);
        return true;
    }

    fn waitForShellHint(self: *Session, deadline_ns: u64) bool {
        const io = global.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (true) {
            if (self.cancelled.load(.acquire)) return false;
            if (hasShellHint(self.output.items)) return true;
            const now_ns = monotonicNs();
            if (now_ns >= deadline_ns) return false;
            thread_compat.waitTimeout(&self.output_cond, io, &self.mutex, .{
                .duration = .{
                    .raw = .{ .nanoseconds = deadline_ns - now_ns },
                    .clock = .awake,
                },
            }) catch |err| switch (err) {
                error.Timeout => return false,
                else => return false,
            };
        }
    }

    fn waitDrainStep(self: *Session, deadline_ns: u64) !void {
        const io = global.io();
        const now_ns = monotonicNs();
        if (now_ns >= deadline_ns) return error.ExecTimeout;
        const step_ns = @min(2 * std.time.ns_per_ms, deadline_ns - now_ns);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.cancelled.load(.acquire)) return error.ExecCancelled;
        thread_compat.waitTimeout(&self.cancel_cond, io, &self.mutex, .{
            .duration = .{
                .raw = .{ .nanoseconds = step_ns },
                .clock = .awake,
            },
        }) catch |err| switch (err) {
            error.Timeout => {},
            else => return err,
        };
        if (self.cancelled.load(.acquire)) return error.ExecCancelled;
    }

    fn machineWrite(context: *anyopaque, data: []const u8) void {
        const hw: *machine.Machine = @ptrCast(@alignCast(context));
        hw.injectConsoleInput(data);
    }

    fn machineWaitReady(context: *anyopaque, timeout_ns: u64) bool {
        const hw: *machine.Machine = @ptrCast(@alignCast(context));
        return hw.waitUntilRunning(timeout_ns);
    }

    fn machineRxAvailable(context: *anyopaque) usize {
        const hw: *machine.Machine = @ptrCast(@alignCast(context));
        return hw.consoleRxAvailable();
    }

    fn machineRxAvailablePaced(context: *anyopaque, initial: bool) usize {
        const hw: *machine.Machine = @ptrCast(@alignCast(context));
        return hw.consoleRxAvailableForSession(initial);
    }
};

/// Run first-boot provisioning commands in order over a console session.
pub fn provision(session: *Session, steps: []const []const u8) void {
    if (!session.waitForPrompt(session.alloc, 60_000, .boot)) {
        log.err("provisioning: guest did not reach a shell prompt", .{});
        return;
    }
    for (steps, 0..) |step, index| {
        const result = session.run(session.alloc, step, 300_000) catch |err| {
            log.err("provision step {d} ({s}) failed: {}", .{ index + 1, step, err });
            return;
        };
        defer session.alloc.free(result.output);
        if (result.exit_code != 0) {
            log.err("provision step {d}/{d} exit {d}: {s}", .{
                index + 1,
                steps.len,
                result.exit_code,
                step,
            });
            return;
        }
        log.info("provision step {d}/{d} ok: {s}", .{ index + 1, steps.len, step });
    }
    log.info("provisioning complete ({d} steps)", .{steps.len});
}

fn monotonicNs() u64 {
    return @intCast(std.Io.Clock.awake.now(global.io()).nanoseconds);
}

fn hasShellHint(output: []const u8) bool {
    const hints = [_][]const u8{ "\x1b[6n", "\n~ # ", "\n# ", "\n$ " };
    for (hints) |hint| {
        if (std.mem.indexOf(u8, output, hint) != null) return true;
    }
    return false;
}

const testing = std.testing;

test "console_exec: marker matches digits but not the command echo" {
    var buf: [48]u8 = undefined;
    const generated = markerText(&buf, @splat(7));
    try testing.expectEqualStrings("__BRVM_07070707070707070707070707070707_RC_", generated);
    const marker = "__BRVM_7_RC_";

    // The echoed command carries the marker with a literal $?.
    const echo_only = "run me ; echo __BRVM_7_RC_$?\r\n";
    try testing.expect(findMarker(echo_only, marker) == null);

    const done = "run me ; echo __BRVM_7_RC_$?\r\n" ++
        "\x1e__BRVM_7_RC_BEGIN\x1fhello\r\n__BRVM_7_RC_2\r\n";
    const hit = findMarker(done, marker).?;
    try testing.expectEqual(@as(i64, 2), hit.exit_code);
    try testing.expectEqualStrings("hello\r\n", stripCommandEcho(done[0..hit.start], marker));

    const prompted = "\r\n~ # " ++ done;
    const prompted_hit = findMarker(prompted, marker).?;
    try testing.expectEqualStrings(
        "hello\r\n",
        stripCommandEcho(prompted[0..prompted_hit.start], marker),
    );

    const duplicate_echo = "run me ; echo __BRVM_7_RC_$?\r\n~ # " ++ done;
    const duplicate_hit = findMarker(duplicate_echo, marker).?;
    try testing.expectEqualStrings(
        "hello\r\n",
        stripCommandEcho(duplicate_echo[0..duplicate_hit.start], marker),
    );
}

test "console_exec: shell hints require a prompt or cursor query" {
    try testing.expect(!hasShellHint("booting\nStarting Docker"));
    try testing.expect(hasShellHint("\r\n~ # \x1b[6n"));
    try testing.expect(hasShellHint("\n# "));
}

test "console_exec: completion waits for the entire exit status" {
    const marker = "__BRVM_7_RC_";
    const complete = marker ++ "127\r\n";
    for (0..complete.len - 1) |length| {
        try testing.expect(findMarker(complete[0..length], marker) == null);
    }
    try testing.expectEqual(@as(i64, 127), findMarker(complete, marker).?.exit_code);
    try testing.expect(findMarker(marker ++ "999999999999999999999999\n", marker) == null);
    try testing.expect(findMarker(marker ++ "2garbage\n", marker) == null);
    try testing.expectEqual(@as(i64, 0), findMarker(marker ++ "999\n" ++ marker ++ "0\n", marker).?.exit_code);
}

test "console_exec: scripts are data and console lines are bounded" {
    const script = "echo 'quoted'\nexit 7 # trailing comment\t\\";
    const line = try commandLine(testing.allocator, script, "__BRVM_1_RC_");
    defer testing.allocator.free(line);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\n"));
    try testing.expect(std.mem.indexOf(u8, line, script) == null);
    try testing.expect(std.mem.endsWith(u8, line, "</dev/null; echo __BRVM_1_RC_$?\n"));
    const longest = try commandLine(
        testing.allocator,
        &(@as([COMMAND_BYTES_MAX]u8, @splat('x'))),
        "__BRVM_4294967295_RC_",
    );
    defer testing.allocator.free(longest);
    try testing.expect(longest.len <= COMMAND_LINE_BYTES_MAX);
    try testing.expectError(error.InvalidCommand, commandLine(testing.allocator, "a\x00b", "m"));
    try testing.expectError(error.CommandTooLong, commandLine(
        testing.allocator,
        &(@as([COMMAND_BYTES_MAX + 1]u8, @splat('x'))),
        "m",
    ));
}

test "console_exec: large scripts (>2 KiB) chunk via base64 heredoc and decode verbatim" {
    const marker = "__BRVM_deadbeef_RC_";

    // Build a 4 KiB script with quotes, newlines, variables, and comments.
    var script_list: std.ArrayListUnmanaged(u8) = .empty;
    defer script_list.deinit(testing.allocator);
    for (0..120) |i| {
        const line = try std.fmt.allocPrint(
            testing.allocator,
            "echo 'line {d}' \"$HOME\" # comment \\ backslash\n",
            .{i},
        );
        defer testing.allocator.free(line);
        try script_list.appendSlice(testing.allocator, line);
    }
    try testing.expect(script_list.items.len > 4096);

    const payload = try commandPayload(testing.allocator, script_list.items, marker);
    defer testing.allocator.free(payload);

    // Every line in the chunked payload must stay within canonical tty bounds.
    var lines = std.mem.splitScalar(u8, payload, '\n');
    const first = lines.next().?;
    try testing.expectEqualStrings("_s=$(base64 -d <<'__B64___BRVM_deadbeef_RC___'", first);

    var b64_joined: std.ArrayListUnmanaged(u8) = .empty;
    defer b64_joined.deinit(testing.allocator);
    var saw_delim = false;
    var trailer: []const u8 = "";
    while (lines.next()) |line| {
        try testing.expect(line.len <= 255);
        if (!saw_delim) {
            if (std.mem.eql(u8, line, "__B64___BRVM_deadbeef_RC___")) {
                saw_delim = true;
            } else {
                try testing.expect(line.len <= BASE64_CHUNK_CHARS);
                try b64_joined.appendSlice(testing.allocator, line);
            }
        } else if (line.len > 0) {
            trailer = line;
        }
    }
    try testing.expect(saw_delim);
    try testing.expect(std.mem.indexOf(u8, trailer, "printf '\\036__BRVM_deadbeef_RC_BEGIN\\037'") != null);
    try testing.expect(std.mem.endsWith(u8, trailer, "echo __BRVM_deadbeef_RC_$_r"));

    // Verify base64 chunks decode back byte-for-byte to the original script.
    const dec_len = try std.base64.standard.Decoder.calcSizeForSlice(b64_joined.items);
    const decoded = try testing.allocator.alloc(u8, dec_len);
    defer testing.allocator.free(decoded);
    try std.base64.standard.Decoder.decode(decoded, b64_joined.items);
    try testing.expectEqualStrings(script_list.items, decoded);

    // Verify 64 KiB boundary succeeds and 64 KiB + 1 fails.
    const max_script = try testing.allocator.alloc(u8, SCRIPT_BYTES_MAX);
    defer testing.allocator.free(max_script);
    @memset(max_script, 'a');
    const max_payload = try commandPayload(testing.allocator, max_script, marker);
    testing.allocator.free(max_payload);

    const too_big = try testing.allocator.alloc(u8, SCRIPT_BYTES_MAX + 1);
    defer testing.allocator.free(too_big);
    @memset(too_big, 'a');
    try testing.expectError(error.CommandTooLong, commandPayload(testing.allocator, too_big, marker));
    try testing.expectError(error.InvalidCommand, commandPayload(testing.allocator, "ok\x00bad", marker));
}

fn extractScriptFromChunkedPayload(alloc: Allocator, received: []const u8) ![]u8 {
    var lines = std.mem.splitScalar(u8, received, '\n');
    const first = lines.next() orelse return error.InvalidCommand;
    const delim_prefix = "_s=$(base64 -d <<'";
    if (!std.mem.startsWith(u8, first, delim_prefix)) return error.InvalidCommand;
    const delim = std.mem.trimEnd(u8, first[delim_prefix.len..], "'");

    var b64: std.ArrayListUnmanaged(u8) = .empty;
    defer b64.deinit(alloc);
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, delim)) break;
        try b64.appendSlice(alloc, line);
    }
    const dec_len = try std.base64.standard.Decoder.calcSizeForSlice(b64.items);
    const decoded = try alloc.alloc(u8, dec_len);
    errdefer alloc.free(decoded);
    try std.base64.standard.Decoder.decode(decoded, b64.items);
    return decoded;
}

fn extractMarkerFromPayload(received: []const u8) ?[]const u8 {
    const needle = "echo " ++ MARKER_PREFIX;
    const start = std.mem.indexOf(u8, received, needle) orelse return null;
    const marker_start = start + "echo ".len;
    const end = std.mem.indexOfPos(u8, received, marker_start, "$_r") orelse
        std.mem.indexOfPos(u8, received, marker_start, "$?") orelse
        return null;
    return received[marker_start..end];
}

test "console_exec: Session.run paces 4 KiB script into Uart RX FIFO with zero dropped bytes" {
    const virtio_uart = @import("../virtio/uart.zig");

    var script: [4096]u8 = undefined;
    for (&script, 0..) |*b, i| {
        b.* = 'a' + @as(u8, @intCast(i % 26));
    }

    const Harness = struct {
        uart: virtio_uart.Uart = virtio_uart.Uart.init(),
        session: *Session = undefined,
        received: std.ArrayListUnmanaged(u8) = .empty,
        done: std.atomic.Value(bool) = .init(false),

        fn writeFn(ctx: *anyopaque, data: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.uart.queueInput(data);
        }

        fn waitReadyFn(_: *anyopaque, _: u64) bool {
            return true;
        }

        fn rxAvailFn(ctx: *anyopaque) usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.uart.rxAvailable();
        }

        fn consumer(self: *@This()) void {
            const alloc = std.heap.c_allocator;
            while (!self.done.load(.acquire)) {
                var drained: usize = 0;
                while (drained < 128) : (drained += 1) {
                    const fr = self.uart.read(virtio_uart.Reg.UARTFR);
                    if ((fr & virtio_uart.FR.RXFE) != 0) break;
                    const byte: u8 = @truncate(self.uart.read(virtio_uart.Reg.UARTDR));
                    self.received.append(alloc, byte) catch return;
                }
                if (extractMarkerFromPayload(self.received.items)) |marker| {
                    if (std.mem.endsWith(u8, self.received.items, "\n")) {
                        var reply_buf: [128]u8 = undefined;
                        const reply = std.fmt.bufPrint(
                            &reply_buf,
                            "\x1e{s}BEGIN\x1fok\n{s}0\n",
                            .{ marker, marker },
                        ) catch return;
                        Session.sink(reply, self.session);
                        return;
                    }
                }
                std.Io.Clock.Duration.sleep(.{
                    .raw = .{ .nanoseconds = 1 * std.time.ns_per_ms },
                    .clock = .awake,
                }, global.io()) catch {};
            }
        }
    };

    var harness: Harness = .{};
    defer harness.received.deinit(std.heap.c_allocator);

    var session = Session.initTransport(testing.allocator, .{
        .context = &harness,
        .write = Harness.writeFn,
        .wait_ready = Harness.waitReadyFn,
        .rx_available = Harness.rxAvailFn,
    });
    defer session.deinit();
    harness.session = &session;

    const consumer_thread = try std.Thread.spawn(.{}, Harness.consumer, .{&harness});
    defer {
        harness.done.store(true, .release);
        consumer_thread.join();
    }

    const res = try session.run(testing.allocator, &script, 10_000);
    defer testing.allocator.free(res.output);
    try testing.expectEqual(@as(i64, 0), res.exit_code);
    try testing.expectEqualStrings("ok\n", res.output);

    const decoded = try extractScriptFromChunkedPayload(testing.allocator, harness.received.items);
    defer testing.allocator.free(decoded);
    try testing.expectEqualSlices(u8, &script, decoded);
}

test "console_exec: Session.run paces 64 KiB script into Console input buffer with zero dropped bytes" {
    const virtio_console = @import("../virtio/console.zig");

    const script = try testing.allocator.alloc(u8, SCRIPT_BYTES_MAX);
    defer testing.allocator.free(script);
    for (script, 0..) |*b, i| {
        b.* = 'A' + @as(u8, @intCast(i % 26));
    }

    const con = try virtio_console.Console.init(testing.allocator, &.{});
    defer con.deinit();

    const Harness = struct {
        con: *virtio_console.Console,
        session: *Session = undefined,
        received: std.ArrayListUnmanaged(u8) = .empty,
        done: std.atomic.Value(bool) = .init(false),

        fn writeFn(ctx: *anyopaque, data: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.con.queueInput(data) catch {};
        }

        fn waitReadyFn(_: *anyopaque, _: u64) bool {
            return true;
        }

        fn rxAvailFn(ctx: *anyopaque) usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.con.inputAvailable();
        }

        fn consumer(self: *@This()) void {
            const alloc = std.heap.c_allocator;
            var chunk: [2048]u8 = undefined;
            while (!self.done.load(.acquire)) {
                var n: usize = 0;
                {
                    self.con.input_mutex.lockUncancelable(global.io());
                    defer self.con.input_mutex.unlock(global.io());
                    if (self.con.input_buffer.count > 0) {
                        const slice = self.con.input_buffer.firstSlice();
                        n = @min(slice.len, chunk.len);
                        @memcpy(chunk[0..n], slice[0..n]);
                        self.con.input_buffer.consume(n);
                    }
                }
                if (n > 0) {
                    self.received.appendSlice(alloc, chunk[0..n]) catch return;
                }
                if (extractMarkerFromPayload(self.received.items)) |marker| {
                    if (std.mem.endsWith(u8, self.received.items, "\n")) {
                        var reply_buf: [128]u8 = undefined;
                        const reply = std.fmt.bufPrint(
                            &reply_buf,
                            "\x1e{s}BEGIN\x1fok64k\n{s}0\n",
                            .{ marker, marker },
                        ) catch return;
                        Session.sink(reply, self.session);
                        return;
                    }
                }
                std.Io.Clock.Duration.sleep(.{
                    .raw = .{ .nanoseconds = 1 * std.time.ns_per_ms },
                    .clock = .awake,
                }, global.io()) catch {};
            }
        }
    };

    var harness: Harness = .{ .con = con };
    defer harness.received.deinit(std.heap.c_allocator);

    var session = Session.initTransport(testing.allocator, .{
        .context = &harness,
        .write = Harness.writeFn,
        .wait_ready = Harness.waitReadyFn,
        .rx_available = Harness.rxAvailFn,
    });
    defer session.deinit();
    harness.session = &session;

    const consumer_thread = try std.Thread.spawn(.{}, Harness.consumer, .{&harness});
    defer {
        harness.done.store(true, .release);
        consumer_thread.join();
    }

    const res = try session.run(testing.allocator, script, 15_000);
    defer testing.allocator.free(res.output);
    try testing.expectEqual(@as(i64, 0), res.exit_code);
    try testing.expectEqualStrings("ok64k\n", res.output);

    const decoded = try extractScriptFromChunkedPayload(testing.allocator, harness.received.items);
    defer testing.allocator.free(decoded);
    try testing.expectEqualSlices(u8, script, decoded);
}

test "console_exec: inactive UART with boot read does not stall hvc0 for 5 KiB and 64 KiB scripts" {
    const virtio_uart = @import("../virtio/uart.zig");
    const virtio_console = @import("../virtio/console.zig");

    const con = try virtio_console.Console.init(testing.allocator, &.{});
    defer con.deinit();

    const DualHarness = struct {
        uart: virtio_uart.Uart = virtio_uart.Uart.init(),
        con: *virtio_console.Console,
        pacer: RxPacer = .{},
        session: *Session = undefined,
        received: std.ArrayListUnmanaged(u8) = .empty,
        done: std.atomic.Value(bool) = .init(false),
        expected_replies: std.atomic.Value(usize) = .init(0),
        replies_sent: std.atomic.Value(usize) = .init(0),
        last_marker_end: usize = 0,

        fn writeFn(ctx: *anyopaque, data: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.uart.queueInput(data);
            self.con.queueInput(data) catch {};
        }

        fn waitReadyFn(_: *anyopaque, _: u64) bool {
            return true;
        }

        fn rxAvailablePacedFn(ctx: *anyopaque, initial: bool) usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.pacer.pace(
                self.uart.rxDrainCount(),
                self.con.rxDrainCount(),
                true,
                self.uart.rxAvailable(),
                self.con.inputAvailable(),
                initial,
                monotonicNs(),
            );
        }

        fn hvcConsumer(self: *@This()) void {
            const alloc = std.heap.c_allocator;
            var chunk: [2048]u8 = undefined;
            while (!self.done.load(.acquire)) {
                var n: usize = 0;
                {
                    self.con.input_mutex.lockUncancelable(global.io());
                    defer self.con.input_mutex.unlock(global.io());
                    if (self.con.input_buffer.count > 0) {
                        const slice = self.con.input_buffer.firstSlice();
                        n = @min(slice.len, chunk.len);
                        @memcpy(chunk[0..n], slice[0..n]);
                        self.con.input_buffer.consume(n);
                    }
                }
                if (n > 0) {
                    self.received.appendSlice(alloc, chunk[0..n]) catch return;
                }
                const tail = self.received.items[self.last_marker_end..];
                if (extractMarkerFromPayload(tail)) |marker| {
                    if (std.mem.endsWith(u8, tail, "\n")) {
                        var reply_buf: [128]u8 = undefined;
                        const reply = std.fmt.bufPrint(
                            &reply_buf,
                            "\x1e{s}BEGIN\x1fok\n{s}0\n",
                            .{ marker, marker },
                        ) catch return;
                        self.last_marker_end = self.received.items.len;
                        Session.sink(reply, self.session);
                        const sent = self.replies_sent.fetchAdd(1, .acq_rel) + 1;
                        if (sent >= self.expected_replies.load(.acquire)) return;
                    }
                }
                std.Io.Clock.Duration.sleep(.{
                    .raw = .{ .nanoseconds = 1 * std.time.ns_per_ms },
                    .clock = .awake,
                }, global.io()) catch {};
            }
        }
    };

    var harness: DualHarness = .{ .con = con };
    defer harness.received.deinit(std.heap.c_allocator);
    harness.expected_replies.store(2, .release);

    // Simulate Linux probing PL011 during boot (unmask RX IRQ + 1 boot read),
    // leaving UART permanently inactive thereafter while hvc0 runs the shell.
    harness.uart.write(virtio_uart.Reg.UARTIMSC, virtio_uart.INT.RX | virtio_uart.INT.RT);
    harness.uart.queueInput("x");
    try testing.expectEqual(@as(u32, 'x'), harness.uart.read(virtio_uart.Reg.UARTDR));
    try testing.expect(harness.uart.rxActive());
    try testing.expectEqual(@as(u64, 1), harness.uart.rxDrainCount());

    var session = Session.initTransport(testing.allocator, .{
        .context = &harness,
        .write = DualHarness.writeFn,
        .wait_ready = DualHarness.waitReadyFn,
        .rx_available_paced = DualHarness.rxAvailablePacedFn,
    });
    defer session.deinit();
    harness.session = &session;

    const consumer_thread = try std.Thread.spawn(.{}, DualHarness.hvcConsumer, .{&harness});
    defer {
        harness.done.store(true, .release);
        consumer_thread.join();
    }

    // 1) 5 KiB script (> PL011 4 KiB FIFO) fills inactive UART to 0 yet completes via hvc0.
    const script_5k = try testing.allocator.alloc(u8, 5 * 1024);
    defer testing.allocator.free(script_5k);
    for (script_5k, 0..) |*b, i| b.* = 'a' + @as(u8, @intCast(i % 26));

    const res1 = try session.run(testing.allocator, script_5k, 10_000);
    defer testing.allocator.free(res1.output);
    try testing.expectEqual(@as(i64, 0), res1.exit_code);
    try testing.expectEqual(@as(usize, 0), harness.uart.rxAvailable());
    const first_end = harness.last_marker_end;
    const dec1 = try extractScriptFromChunkedPayload(testing.allocator, harness.received.items[0..first_end]);
    defer testing.allocator.free(dec1);
    try testing.expectEqualSlices(u8, script_5k, dec1);

    // 2) Subsequent 64 KiB script starts with UART already full (avail==0) and still succeeds with 0 drops.
    const script_64k = try testing.allocator.alloc(u8, SCRIPT_BYTES_MAX);
    defer testing.allocator.free(script_64k);
    for (script_64k, 0..) |*b, i| b.* = 'A' + @as(u8, @intCast(i % 26));

    const res2 = try session.run(testing.allocator, script_64k, 15_000);
    defer testing.allocator.free(res2.output);
    try testing.expectEqual(@as(i64, 0), res2.exit_code);
    const dec2 = try extractScriptFromChunkedPayload(testing.allocator, harness.received.items[first_end..]);
    defer testing.allocator.free(dec2);
    try testing.expectEqualSlices(u8, script_64k, dec2);
}

test "console_exec: UART draining with probed inactive hvc0 paces 5 KiB script with zero UART drops" {
    const virtio_uart = @import("../virtio/uart.zig");
    const virtio_console = @import("../virtio/console.zig");
    const mmio = @import("../virtio/mmio.zig");

    const con = try virtio_console.Console.init(testing.allocator, &.{});
    defer con.deinit();
    // Probe port-0 receive queue ready via MMIO (driver attached, but no shell draining hvc0).
    con.write(@backingInt(mmio.Reg.queue_sel), 0);
    con.write(@backingInt(mmio.Reg.queue_ready), 1);
    try testing.expect(con.rxActive());

    const UartActiveHarness = struct {
        uart: virtio_uart.Uart = virtio_uart.Uart.init(),
        con: *virtio_console.Console,
        pacer: RxPacer = .{},
        session: *Session = undefined,
        received: std.ArrayListUnmanaged(u8) = .empty,
        done: std.atomic.Value(bool) = .init(false),

        fn writeFn(ctx: *anyopaque, data: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.uart.queueInput(data);
            self.con.queueInput(data) catch {};
        }

        fn waitReadyFn(_: *anyopaque, _: u64) bool {
            return true;
        }

        fn rxAvailablePacedFn(ctx: *anyopaque, initial: bool) usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.pacer.pace(
                self.uart.rxDrainCount(),
                self.con.rxDrainCount(),
                true,
                self.uart.rxAvailable(),
                self.con.inputAvailable(),
                initial,
                monotonicNs(),
            );
        }

        fn uartConsumer(self: *@This()) void {
            const alloc = std.heap.c_allocator;
            while (!self.done.load(.acquire)) {
                var drained: usize = 0;
                while (drained < 128) : (drained += 1) {
                    const fr = self.uart.read(virtio_uart.Reg.UARTFR);
                    if ((fr & virtio_uart.FR.RXFE) != 0) break;
                    const byte: u8 = @truncate(self.uart.read(virtio_uart.Reg.UARTDR));
                    self.received.append(alloc, byte) catch return;
                }
                if (extractMarkerFromPayload(self.received.items)) |marker| {
                    if (std.mem.endsWith(u8, self.received.items, "\n")) {
                        var reply_buf: [128]u8 = undefined;
                        const reply = std.fmt.bufPrint(
                            &reply_buf,
                            "\x1e{s}BEGIN\x1fuartok\n{s}0\n",
                            .{ marker, marker },
                        ) catch return;
                        Session.sink(reply, self.session);
                        return;
                    }
                }
                std.Io.Clock.Duration.sleep(.{
                    .raw = .{ .nanoseconds = 1 * std.time.ns_per_ms },
                    .clock = .awake,
                }, global.io()) catch {};
            }
        }
    };

    var harness: UartActiveHarness = .{ .con = con };
    defer harness.received.deinit(std.heap.c_allocator);

    var session = Session.initTransport(testing.allocator, .{
        .context = &harness,
        .write = UartActiveHarness.writeFn,
        .wait_ready = UartActiveHarness.waitReadyFn,
        .rx_available_paced = UartActiveHarness.rxAvailablePacedFn,
    });
    defer session.deinit();
    harness.session = &session;

    const consumer_thread = try std.Thread.spawn(.{}, UartActiveHarness.uartConsumer, .{&harness});
    defer {
        harness.done.store(true, .release);
        consumer_thread.join();
    }

    const script_5k = try testing.allocator.alloc(u8, 5 * 1024);
    defer testing.allocator.free(script_5k);
    for (script_5k, 0..) |*b, i| b.* = 'a' + @as(u8, @intCast(i % 26));

    const res = try session.run(testing.allocator, script_5k, 10_000);
    defer testing.allocator.free(res.output);
    try testing.expectEqual(@as(i64, 0), res.exit_code);
    try testing.expectEqualStrings("uartok\n", res.output);

    const decoded = try extractScriptFromChunkedPayload(testing.allocator, harness.received.items);
    defer testing.allocator.free(decoded);
    try testing.expectEqualSlices(u8, script_5k, decoded);
}

test "console_exec: UART active with secondary hvc0 draining 1 KiB then stalling completes 64 KiB script" {
    const virtio_uart = @import("../virtio/uart.zig");
    const virtio_console = @import("../virtio/console.zig");
    const mmio = @import("../virtio/mmio.zig");

    const con = try virtio_console.Console.init(testing.allocator, &.{});
    defer con.deinit();
    con.write(@backingInt(mmio.Reg.queue_sel), 0);
    con.write(@backingInt(mmio.Reg.queue_ready), 1);

    const StalledSecondaryHarness = struct {
        uart: virtio_uart.Uart = virtio_uart.Uart.init(),
        con: *virtio_console.Console,
        pacer: RxPacer = .{},
        session: *Session = undefined,
        received: std.ArrayListUnmanaged(u8) = .empty,
        hvc_budget: usize = 1024,
        done: std.atomic.Value(bool) = .init(false),

        fn writeFn(ctx: *anyopaque, data: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.uart.queueInput(data);
            self.con.queueInput(data) catch {};
        }

        fn waitReadyFn(_: *anyopaque, _: u64) bool {
            return true;
        }

        fn rxAvailablePacedFn(ctx: *anyopaque, initial: bool) usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.pacer.pace(
                self.uart.rxDrainCount(),
                self.con.rxDrainCount(),
                true,
                self.uart.rxAvailable(),
                self.con.inputAvailable(),
                initial,
                monotonicNs(),
            );
        }

        fn consumer(self: *@This()) void {
            const alloc = std.heap.c_allocator;
            while (!self.done.load(.acquire)) {
                // Secondary hvc0 drains its initial 1 KiB pre-posted batch then stalls forever.
                if (self.hvc_budget > 0) {
                    self.con.input_mutex.lockUncancelable(global.io());
                    if (self.con.input_buffer.count > 0) {
                        const n = @min(self.con.input_buffer.count, self.hvc_budget);
                        self.con.input_buffer.consume(n);
                        self.hvc_budget -= n;
                    }
                    self.con.input_mutex.unlock(global.io());
                }

                // Active UART shell continuously drains RX FIFO.
                var drained: usize = 0;
                while (drained < 512) : (drained += 1) {
                    const fr = self.uart.read(virtio_uart.Reg.UARTFR);
                    if ((fr & virtio_uart.FR.RXFE) != 0) break;
                    const byte: u8 = @truncate(self.uart.read(virtio_uart.Reg.UARTDR));
                    self.received.append(alloc, byte) catch return;
                }
                if (extractMarkerFromPayload(self.received.items)) |marker| {
                    if (std.mem.endsWith(u8, self.received.items, "\n")) {
                        var reply_buf: [128]u8 = undefined;
                        const reply = std.fmt.bufPrint(
                            &reply_buf,
                            "\x1e{s}BEGIN\x1fstallok\n{s}0\n",
                            .{ marker, marker },
                        ) catch return;
                        Session.sink(reply, self.session);
                        return;
                    }
                }
                std.Io.Clock.Duration.sleep(.{
                    .raw = .{ .nanoseconds = 1 * std.time.ns_per_ms },
                    .clock = .awake,
                }, global.io()) catch {};
            }
        }
    };

    var harness: StalledSecondaryHarness = .{ .con = con };
    defer harness.received.deinit(std.heap.c_allocator);

    var session = Session.initTransport(testing.allocator, .{
        .context = &harness,
        .write = StalledSecondaryHarness.writeFn,
        .wait_ready = StalledSecondaryHarness.waitReadyFn,
        .rx_available_paced = StalledSecondaryHarness.rxAvailablePacedFn,
    });
    defer session.deinit();
    harness.session = &session;

    const consumer_thread = try std.Thread.spawn(.{}, StalledSecondaryHarness.consumer, .{&harness});
    defer {
        harness.done.store(true, .release);
        consumer_thread.join();
    }

    const script_64k = try testing.allocator.alloc(u8, SCRIPT_BYTES_MAX);
    defer testing.allocator.free(script_64k);
    for (script_64k, 0..) |*b, i| b.* = 'a' + @as(u8, @intCast(i % 26));

    const res = try session.run(testing.allocator, script_64k, 15_000);
    defer testing.allocator.free(res.output);
    try testing.expectEqual(@as(i64, 0), res.exit_code);
    try testing.expectEqualStrings("stallok\n", res.output);
    try testing.expectEqual(@as(u64, 1024), harness.con.rxDrainCount());
    try testing.expectEqual(@as(usize, 0), harness.con.inputAvailable());

    const decoded = try extractScriptFromChunkedPayload(testing.allocator, harness.received.items);
    defer testing.allocator.free(decoded);
    try testing.expectEqualSlices(u8, script_64k, decoded);
}

test "console_exec: delayed UART with synchronous hvc0 pre-posted drain completes 8 KiB script with zero drops" {
    const virtio_uart = @import("../virtio/uart.zig");
    const virtio_console = @import("../virtio/console.zig");
    const mmio = @import("../virtio/mmio.zig");

    const con = try virtio_console.Console.init(testing.allocator, &.{});
    defer con.deinit();
    con.write(@backingInt(mmio.Reg.queue_sel), 0);
    con.write(@backingInt(mmio.Reg.queue_ready), 1);

    const DelayedUartHarness = struct {
        uart: virtio_uart.Uart = virtio_uart.Uart.init(),
        con: *virtio_console.Console,
        pacer: RxPacer = .{},
        session: *Session = undefined,
        received: std.ArrayListUnmanaged(u8) = .empty,
        hvc_budget: usize = 1024,
        done: std.atomic.Value(bool) = .init(false),

        fn writeFn(ctx: *anyopaque, data: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.uart.queueInput(data);
            self.con.queueInput(data) catch {};
            // Match pollHostDevices draining pre-posted receiveq descriptors
            // synchronously on write before guest PL011 ISR drains UARTDR.
            if (self.hvc_budget > 0) {
                self.con.input_mutex.lockUncancelable(global.io());
                if (self.con.input_buffer.count > 0) {
                    const n = @min(self.con.input_buffer.count, self.hvc_budget);
                    self.con.input_buffer.consume(n);
                    self.hvc_budget -= n;
                }
                self.con.input_mutex.unlock(global.io());
            }
        }

        fn waitReadyFn(_: *anyopaque, _: u64) bool {
            return true;
        }

        fn rxAvailablePacedFn(ctx: *anyopaque, initial: bool) usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.pacer.pace(
                self.uart.rxDrainCount(),
                self.con.rxDrainCount(),
                true,
                self.uart.rxAvailable(),
                self.con.inputAvailable(),
                initial,
                monotonicNs(),
            );
        }

        fn uartConsumer(self: *@This()) void {
            const alloc = std.heap.c_allocator;
            // Wait until hvc0 drains its 1024-byte pre-posted budget
            // synchronously before starting the UART drain loop.
            const wait_deadline = monotonicNs() + 2000 * std.time.ns_per_ms;
            while (!self.done.load(.acquire) and
                self.con.rxDrainCount() < 1024 and
                monotonicNs() < wait_deadline)
            {
                std.Thread.yield() catch {};
            }

            while (!self.done.load(.acquire)) {
                var drained: usize = 0;
                while (drained < 256) : (drained += 1) {
                    const fr = self.uart.read(virtio_uart.Reg.UARTFR);
                    if ((fr & virtio_uart.FR.RXFE) != 0) break;
                    const byte: u8 = @truncate(self.uart.read(virtio_uart.Reg.UARTDR));
                    self.received.append(alloc, byte) catch return;
                }
                if (extractMarkerFromPayload(self.received.items)) |marker| {
                    if (std.mem.endsWith(u8, self.received.items, "\n")) {
                        var reply_buf: [128]u8 = undefined;
                        const reply = std.fmt.bufPrint(
                            &reply_buf,
                            "\x1e{s}BEGIN\x1fdelayedok\n{s}0\n",
                            .{ marker, marker },
                        ) catch return;
                        Session.sink(reply, self.session);
                        return;
                    }
                }
                std.Io.Clock.Duration.sleep(.{
                    .raw = .{ .nanoseconds = 1 * std.time.ns_per_ms },
                    .clock = .awake,
                }, global.io()) catch {};
            }
        }
    };

    var harness: DelayedUartHarness = .{ .con = con };
    defer harness.received.deinit(std.heap.c_allocator);

    var session = Session.initTransport(testing.allocator, .{
        .context = &harness,
        .write = DelayedUartHarness.writeFn,
        .wait_ready = DelayedUartHarness.waitReadyFn,
        .rx_available_paced = DelayedUartHarness.rxAvailablePacedFn,
    });
    defer session.deinit();
    harness.session = &session;

    const consumer_thread = try std.Thread.spawn(
        .{},
        DelayedUartHarness.uartConsumer,
        .{&harness},
    );
    defer {
        harness.done.store(true, .release);
        consumer_thread.join();
    }

    const script_8k = try testing.allocator.alloc(u8, 8 * 1024);
    defer testing.allocator.free(script_8k);
    for (script_8k, 0..) |*b, i| b.* = 'a' + @as(u8, @intCast(i % 26));

    const res = try session.run(testing.allocator, script_8k, 10_000);
    defer testing.allocator.free(res.output);
    try testing.expectEqual(@as(i64, 0), res.exit_code);
    try testing.expectEqualStrings("delayedok\n", res.output);
    try testing.expectEqual(@as(u64, 1024), harness.con.rxDrainCount());

    const decoded = try extractScriptFromChunkedPayload(testing.allocator, harness.received.items);
    defer testing.allocator.free(decoded);
    try testing.expectEqualSlices(u8, script_8k, decoded);
}

test "console_exec: Mode A with concurrent PL011 TX echo burst completes 8 KiB script with zero drops" {
    const virtio_uart = @import("../virtio/uart.zig");
    const virtio_console = @import("../virtio/console.zig");
    const mmio = @import("../virtio/mmio.zig");

    const con = try virtio_console.Console.init(testing.allocator, &.{});
    defer con.deinit();
    con.write(@backingInt(mmio.Reg.queue_sel), 0);
    con.write(@backingInt(mmio.Reg.queue_ready), 1);

    const EchoBurstHarness = struct {
        uart: virtio_uart.Uart = virtio_uart.Uart.init(),
        con: *virtio_console.Console,
        pacer: RxPacer = .{},
        session: *Session = undefined,
        received: std.ArrayListUnmanaged(u8) = .empty,
        hvc_budget: usize = 1024,
        uart_dropped: std.atomic.Value(usize) = .init(0),
        tx_bursts_sent: std.atomic.Value(usize) = .init(0),
        zero_avail_polls: std.atomic.Value(usize) = .init(0),
        burst_polls_observed: std.atomic.Value(usize) = .init(0),
        burst_elapsed_ns: std.atomic.Value(u64) = .init(0),
        burst_done: std.atomic.Value(bool) = .init(false),
        burst_done_ns: std.atomic.Value(u64) = .init(0),
        done: std.atomic.Value(bool) = .init(false),

        fn writeFn(ctx: *anyopaque, data: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const avail = self.uart.rxAvailable();
            if (data.len > avail) {
                _ = self.uart_dropped.fetchAdd(data.len - avail, .acq_rel);
            }
            self.uart.queueInput(data);
            self.con.queueInput(data) catch {};
            if (self.hvc_budget > 0) {
                self.con.input_mutex.lockUncancelable(global.io());
                if (self.con.input_buffer.count > 0) {
                    const n = @min(self.con.input_buffer.count, self.hvc_budget);
                    self.con.input_buffer.consume(n);
                    self.hvc_budget -= n;
                }
                self.con.input_mutex.unlock(global.io());
            }
        }

        fn waitReadyFn(_: *anyopaque, _: u64) bool {
            return true;
        }

        fn rxAvailablePacedFn(ctx: *anyopaque, initial: bool) usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const pace_now_ns: u64 = if (self.burst_done.load(.acquire))
                1_000_000_000 +| (monotonicNs() -| self.burst_done_ns.load(.acquire))
            else
                1_000_000_000;
            const avail = self.pacer.pace(
                self.uart.rxDrainCount(),
                self.con.rxDrainCount(),
                true,
                self.uart.rxAvailable(),
                self.con.inputAvailable(),
                initial,
                pace_now_ns,
            );
            if (avail == 0) {
                _ = self.zero_avail_polls.fetchAdd(1, .acq_rel);
            }
            return avail;
        }

        fn uartConsumer(self: *@This()) void {
            const alloc = std.heap.c_allocator;
            // Wait until the writer fills the 4 KiB UART RX FIFO and observes
            // avail == 0, then fire 64 rapid 31-byte PL011 TX echo lines with
            // yield (no sleep) so we verify concurrent TX bursts never wake
            // waitDrainStep or trigger premature RX bypass.
            const wait_deadline = monotonicNs() + 2000 * std.time.ns_per_ms;
            while (!self.done.load(.acquire) and
                (self.uart.rxAvailable() > 0 or self.zero_avail_polls.load(.acquire) == 0) and
                monotonicNs() < wait_deadline)
            {
                std.Thread.yield() catch {};
            }

            const echo_line = "echo: pl011 tx burst line 0000\n";
            comptime std.debug.assert(echo_line.len == 31);
            const burst_start_ns = monotonicNs();
            const polls_before = self.zero_avail_polls.load(.acquire);
            for (0..64) |_| {
                if (self.done.load(.acquire)) return;
                Session.sink(echo_line, self.session);
                _ = self.tx_bursts_sent.fetchAdd(1, .acq_rel);
                std.Thread.yield() catch {};
            }
            const polls_after = self.zero_avail_polls.load(.acquire);
            self.burst_elapsed_ns.store(monotonicNs() -| burst_start_ns, .release);
            self.burst_polls_observed.store(polls_after -| polls_before, .release);
            self.burst_done_ns.store(monotonicNs(), .release);
            self.burst_done.store(true, .release);

            while (!self.done.load(.acquire)) {
                var drained: usize = 0;
                while (drained < 256) : (drained += 1) {
                    const fr = self.uart.read(virtio_uart.Reg.UARTFR);
                    if ((fr & virtio_uart.FR.RXFE) != 0) break;
                    const byte: u8 = @truncate(self.uart.read(virtio_uart.Reg.UARTDR));
                    self.received.append(alloc, byte) catch return;
                }
                if (extractMarkerFromPayload(self.received.items)) |marker| {
                    if (std.mem.endsWith(u8, self.received.items, "\n")) {
                        var reply_buf: [128]u8 = undefined;
                        const reply = std.fmt.bufPrint(
                            &reply_buf,
                            "\x1e{s}BEGIN\x1fechook\n{s}0\n",
                            .{ marker, marker },
                        ) catch return;
                        Session.sink(reply, self.session);
                        return;
                    }
                }
                std.Io.Clock.Duration.sleep(.{
                    .raw = .{ .nanoseconds = 1 * std.time.ns_per_ms },
                    .clock = .awake,
                }, global.io()) catch {};
            }
        }
    };

    var harness: EchoBurstHarness = .{ .con = con };
    defer harness.received.deinit(std.heap.c_allocator);

    var session = Session.initTransport(testing.allocator, .{
        .context = &harness,
        .write = EchoBurstHarness.writeFn,
        .wait_ready = EchoBurstHarness.waitReadyFn,
        .rx_available_paced = EchoBurstHarness.rxAvailablePacedFn,
    });
    defer session.deinit();
    harness.session = &session;

    const consumer_thread = try std.Thread.spawn(
        .{},
        EchoBurstHarness.uartConsumer,
        .{&harness},
    );
    defer {
        harness.done.store(true, .release);
        consumer_thread.join();
    }

    const script_8k = try testing.allocator.alloc(u8, 8 * 1024);
    defer testing.allocator.free(script_8k);
    for (script_8k, 0..) |*b, i| b.* = 'a' + @as(u8, @intCast(i % 26));

    const res = try session.run(testing.allocator, script_8k, 10_000);
    defer testing.allocator.free(res.output);
    try testing.expectEqual(@as(i64, 0), res.exit_code);
    try testing.expectEqualStrings("echook\n", res.output);
    try testing.expectEqual(@as(usize, 0), harness.uart_dropped.load(.acquire));
    try testing.expect(harness.tx_bursts_sent.load(.acquire) >= 64);
    try testing.expectEqual(@as(u64, 1024), harness.con.rxDrainCount());
    const max_expected_polls = @divTrunc(
        harness.burst_elapsed_ns.load(.acquire),
        2 * std.time.ns_per_ms,
    ) + 3;
    try testing.expect(harness.burst_polls_observed.load(.acquire) <= max_expected_polls);

    const decoded = try extractScriptFromChunkedPayload(testing.allocator, harness.received.items);
    defer testing.allocator.free(decoded);
    try testing.expectEqualSlices(u8, script_8k, decoded);
}

test "console_exec: short-timeout hvc0 commands succeed after inactive UART fills" {
    const virtio_uart = @import("../virtio/uart.zig");
    const virtio_console = @import("../virtio/console.zig");
    const mmio = @import("../virtio/mmio.zig");

    const con = try virtio_console.Console.init(testing.allocator, &.{});
    defer con.deinit();
    con.write(@backingInt(mmio.Reg.queue_sel), 0);
    con.write(@backingInt(mmio.Reg.queue_ready), 1);

    const ShortTimeoutHarness = struct {
        uart: virtio_uart.Uart = virtio_uart.Uart.init(),
        con: *virtio_console.Console,
        pacer: RxPacer = .{},
        session: *Session = undefined,
        received: std.ArrayListUnmanaged(u8) = .empty,
        last_marker_end: usize = 0,
        replies_sent: std.atomic.Value(usize) = .init(0),
        expected_replies: std.atomic.Value(usize) = .init(0),
        done: std.atomic.Value(bool) = .init(false),

        fn writeFn(ctx: *anyopaque, data: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.uart.queueInput(data);
            self.con.queueInput(data) catch {};
        }

        fn waitReadyFn(_: *anyopaque, _: u64) bool {
            return true;
        }

        fn rxAvailablePacedFn(ctx: *anyopaque, initial: bool) usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.pacer.pace(
                self.uart.rxDrainCount(),
                self.con.rxDrainCount(),
                true,
                self.uart.rxAvailable(),
                self.con.inputAvailable(),
                initial,
                monotonicNs(),
            );
        }

        fn hvcConsumer(self: *@This()) void {
            const alloc = std.heap.c_allocator;
            var chunk: [256]u8 = undefined;
            while (!self.done.load(.acquire)) {
                var n: usize = 0;
                {
                    self.con.input_mutex.lockUncancelable(global.io());
                    defer self.con.input_mutex.unlock(global.io());
                    if (self.con.input_buffer.count > 0) {
                        const slice = self.con.input_buffer.firstSlice();
                        n = @min(slice.len, chunk.len);
                        @memcpy(chunk[0..n], slice[0..n]);
                        self.con.input_buffer.consume(n);
                    }
                }
                if (n > 0) {
                    self.received.appendSlice(alloc, chunk[0..n]) catch return;
                }
                const tail = self.received.items[self.last_marker_end..];
                if (extractMarkerFromPayload(tail)) |marker| {
                    if (std.mem.endsWith(u8, tail, "\n")) {
                        var reply_buf: [128]u8 = undefined;
                        const reply = std.fmt.bufPrint(
                            &reply_buf,
                            "\x1e{s}BEGIN\x1fok\n{s}0\n",
                            .{ marker, marker },
                        ) catch return;
                        self.last_marker_end = self.received.items.len;
                        Session.sink(reply, self.session);
                        const sent = self.replies_sent.fetchAdd(1, .acq_rel) + 1;
                        if (sent >= self.expected_replies.load(.acquire)) return;
                    }
                }
                std.Io.Clock.Duration.sleep(.{
                    .raw = .{ .nanoseconds = 1 * std.time.ns_per_ms },
                    .clock = .awake,
                }, global.io()) catch {};
            }
        }
    };

    var harness: ShortTimeoutHarness = .{ .con = con };
    defer harness.received.deinit(std.heap.c_allocator);
    harness.expected_replies.store(3, .release);

    // Probe UART at boot, then leave it inactive while hvc0 handles commands.
    harness.uart.write(virtio_uart.Reg.UARTIMSC, virtio_uart.INT.RX | virtio_uart.INT.RT);
    harness.uart.queueInput("x");
    try testing.expectEqual(@as(u32, 'x'), harness.uart.read(virtio_uart.Reg.UARTDR));

    var session = Session.initTransport(testing.allocator, .{
        .context = &harness,
        .write = ShortTimeoutHarness.writeFn,
        .wait_ready = ShortTimeoutHarness.waitReadyFn,
        .rx_available_paced = ShortTimeoutHarness.rxAvailablePacedFn,
    });
    defer session.deinit();
    harness.session = &session;

    const consumer_thread = try std.Thread.spawn(
        .{},
        ShortTimeoutHarness.hvcConsumer,
        .{&harness},
    );
    defer {
        harness.done.store(true, .release);
        consumer_thread.join();
    }

    // 1) Fill inactive PL011 UART RX FIFO via a 5 KiB script over hvc0.
    const script_5k = try testing.allocator.alloc(u8, 5 * 1024);
    defer testing.allocator.free(script_5k);
    @memset(script_5k, 'a');
    const res1 = try session.run(testing.allocator, script_5k, 10_000);
    defer testing.allocator.free(res1.output);
    try testing.expectEqual(@as(i64, 0), res1.exit_code);
    try testing.expectEqual(@as(usize, 0), harness.uart.rxAvailable());

    // 2) Reusing the same Session: persisted stall state lets a 130ms call succeed immediately.
    const res2 = try session.run(testing.allocator, "echo ok", 130);
    defer testing.allocator.free(res2.output);
    try testing.expectEqual(@as(i64, 0), res2.exit_code);
    try testing.expectEqualStrings("ok\n", res2.output);

    // 3) Brand-new Session on already-stalled UART (as in ControlServer.handleExecConsole):
    // machine-persisted stall state lets a multi-chunk (>256B) 130ms command succeed immediately.
    var fresh_session = Session.initTransport(testing.allocator, .{
        .context = &harness,
        .write = ShortTimeoutHarness.writeFn,
        .wait_ready = ShortTimeoutHarness.waitReadyFn,
        .rx_available_paced = ShortTimeoutHarness.rxAvailablePacedFn,
    });
    defer fresh_session.deinit();
    harness.session = &fresh_session;

    const multi_chunk_cmd = "echo " ++ (&@as([255]u8, @splat('a')));
    const res3 = try fresh_session.run(testing.allocator, multi_chunk_cmd, 130);
    defer testing.allocator.free(res3.output);
    try testing.expectEqual(@as(i64, 0), res3.exit_code);
    try testing.expectEqualStrings("ok\n", res3.output);
}

test "console_exec: active PL011 UART with brief 140ms pause does not drop bytes on 500ms timeout" {
    const virtio_uart = @import("../virtio/uart.zig");
    const virtio_console = @import("../virtio/console.zig");
    const mmio = @import("../virtio/mmio.zig");

    const con = try virtio_console.Console.init(testing.allocator, &.{});
    defer con.deinit();
    con.write(@backingInt(mmio.Reg.queue_sel), 0);
    con.write(@backingInt(mmio.Reg.queue_ready), 1);

    const BriefPauseHarness = struct {
        uart: virtio_uart.Uart = virtio_uart.Uart.init(),
        con: *virtio_console.Console,
        pacer: RxPacer = .{},
        session: *Session = undefined,
        received: std.ArrayListUnmanaged(u8) = .empty,
        fake_now_ns: u64 = 1_000_000_000,
        pause_ticks: u32 = 0,
        uart_dropped: std.atomic.Value(usize) = .init(0),
        pause_done: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),

        fn writeFn(ctx: *anyopaque, data: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const avail = self.uart.rxAvailable();
            if (data.len > avail) {
                _ = self.uart_dropped.fetchAdd(data.len - avail, .acq_rel);
            }
            self.uart.queueInput(data);
            self.con.queueInput(data) catch {};
        }

        fn waitReadyFn(_: *anyopaque, _: u64) bool {
            return true;
        }

        fn rxAvailablePacedFn(ctx: *anyopaque, initial: bool) usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const uart_avail = self.uart.rxAvailable();
            const avail = self.pacer.pace(
                self.uart.rxDrainCount(),
                self.con.rxDrainCount(),
                true,
                uart_avail,
                self.con.inputAvailable(),
                initial,
                self.fake_now_ns,
            );
            if (uart_avail == 0) {
                // Step synthetic elapsed time 0..140ms (> timeout_ms / 4 = 125ms
                // and < STALL_DURATION_NS = 150ms), then clamp at 140ms until
                // uartConsumer drains so host scheduling jitter cannot cross 150ms.
                if (self.pause_ticks < 7) {
                    self.pause_ticks += 1;
                    self.fake_now_ns += 20 * std.time.ns_per_ms;
                } else {
                    self.pause_done.store(true, .release);
                }
            }
            return avail;
        }

        fn uartConsumer(self: *@This()) void {
            const alloc = std.heap.c_allocator;
            // Wait until Session.run has observed the full synthetic 140ms pause
            // before draining the temporarily full UART FIFO.
            while (!self.done.load(.acquire) and !self.pause_done.load(.acquire)) {
                std.Thread.yield() catch {};
            }

            while (!self.done.load(.acquire)) {
                var drained: usize = 0;
                while (drained < 4096) : (drained += 1) {
                    const fr = self.uart.read(virtio_uart.Reg.UARTFR);
                    if ((fr & virtio_uart.FR.RXFE) != 0) break;
                    const byte: u8 = @truncate(self.uart.read(virtio_uart.Reg.UARTDR));
                    self.received.append(alloc, byte) catch return;
                }
                if (extractMarkerFromPayload(self.received.items)) |marker| {
                    if (std.mem.endsWith(u8, self.received.items, "\n")) {
                        var reply_buf: [128]u8 = undefined;
                        const reply = std.fmt.bufPrint(
                            &reply_buf,
                            "\x1e{s}BEGIN\x1fok\n{s}0\n",
                            .{ marker, marker },
                        ) catch return;
                        Session.sink(reply, self.session);
                        return;
                    }
                }
                std.Io.Clock.Duration.sleep(.{
                    .raw = .{ .nanoseconds = 1 * std.time.ns_per_ms },
                    .clock = .awake,
                }, global.io()) catch {};
            }
        }
    };

    var harness: BriefPauseHarness = .{ .con = con };
    defer harness.received.deinit(std.heap.c_allocator);

    // Prime UART as active (1 drained byte) and fill the 4 KiB RX FIFO so the
    // initial write of a 500ms command encounters a synthetic 140ms full-FIFO pause.
    harness.uart.write(virtio_uart.Reg.UARTIMSC, virtio_uart.INT.RX | virtio_uart.INT.RT);
    harness.uart.queueInput("p");
    try testing.expectEqual(@as(u32, 'p'), harness.uart.read(virtio_uart.Reg.UARTDR));
    var fill_buf: [4096]u8 = @splat(' ');
    harness.uart.queueInput(&fill_buf);
    try testing.expectEqual(@as(usize, 0), harness.uart.rxAvailable());

    var session = Session.initTransport(testing.allocator, .{
        .context = &harness,
        .write = BriefPauseHarness.writeFn,
        .wait_ready = BriefPauseHarness.waitReadyFn,
        .rx_available_paced = BriefPauseHarness.rxAvailablePacedFn,
    });
    defer session.deinit();
    harness.session = &session;

    const consumer_thread = try std.Thread.spawn(
        .{},
        BriefPauseHarness.uartConsumer,
        .{&harness},
    );
    defer {
        harness.done.store(true, .release);
        consumer_thread.join();
    }

    const res = try session.run(testing.allocator, "echo ok", 500);
    defer testing.allocator.free(res.output);
    try testing.expect(harness.pause_done.load(.acquire));
    try testing.expectEqual(@as(usize, 0), harness.uart_dropped.load(.acquire));
    try testing.expectEqual(@as(i64, 0), res.exit_code);
    try testing.expectEqualStrings("ok\n", res.output);
}
