//! Context-bound guest physical memory access.
//!
//! Device code receives this value instead of consulting process-global VM
//! state. The callback owns address translation; this wrapper rejects integer
//! overflow and provides bounded copy helpers for guest-controlled ranges.

const std = @import("std");

pub const GuestMemory = struct {
    userdata: *anyopaque,
    get_fn: *const fn (*anyopaque, u64, usize) ?[]u8,
    /// Optional inline contiguous RAM fast path (e.g., main guest RAM).
    /// When `fast_slice.len > 0` and `[address, address + length)` falls within
    /// `[fast_base, fast_base + fast_slice.len]`, `get()` resolves directly
    /// without an indirect function call.
    fast_base: u64 = 0,
    fast_slice: []u8 = &.{},

    pub const Error = error{OutOfBounds};

    fn nullGet(_: *anyopaque, _: u64, _: usize) ?[]u8 {
        return null;
    }

    var null_token: u8 = 0;

    pub fn bind(
        comptime Context: type,
        context: *Context,
        comptime get_fn: *const fn (*Context, u64, usize) ?[]u8,
    ) GuestMemory {
        const Adapter = struct {
            fn get(userdata: *anyopaque, address: u64, length: usize) ?[]u8 {
                const typed: *Context = @ptrCast(@alignCast(userdata));
                return get_fn(typed, address, length);
            }
        };
        return .{ .userdata = context, .get_fn = Adapter.get };
    }

    /// Bind a single contiguous guest physical RAM slice directly (zero indirect calls).
    pub fn bindSlice(base: u64, slice: []u8) GuestMemory {
        return .{
            .userdata = &null_token,
            .get_fn = nullGet,
            .fast_base = base,
            .fast_slice = slice,
        };
    }

    /// Bind an inline fast-path slice with a fallback callback for secondary regions
    /// (e.g., x86 high memory above 4 GiB).
    pub fn bindWithFastSlice(
        comptime Context: type,
        context: *Context,
        comptime get_fn: *const fn (*Context, u64, usize) ?[]u8,
        fast_base: u64,
        fast_slice: []u8,
    ) GuestMemory {
        var bound = bind(Context, context, get_fn);
        bound.fast_base = fast_base;
        bound.fast_slice = fast_slice;
        return bound;
    }

    pub fn bindGlobal(
        comptime get_fn: *const fn (u64, usize) ?[]u8,
    ) GuestMemory {
        const Adapter = struct {
            var token: u8 = 0;

            fn get(_: *anyopaque, address: u64, length: usize) ?[]u8 {
                return get_fn(address, length);
            }
        };
        return .{ .userdata = &Adapter.token, .get_fn = Adapter.get };
    }

    pub inline fn get(self: GuestMemory, address: u64, length: usize) ?[]u8 {
        if (self.fast_slice.len != 0 and address >= self.fast_base) {
            const offset_u64 = address - self.fast_base;
            if (offset_u64 <= self.fast_slice.len) {
                const offset: usize = @intCast(offset_u64);
                if (length <= self.fast_slice.len - offset) {
                    return self.fast_slice[offset..][0..length];
                }
            }
        }
        _ = std.math.add(u64, address, length) catch return null;
        return self.get_fn(self.userdata, address, length);
    }

    pub fn read(self: GuestMemory, address: u64, destination: []u8) Error!void {
        const source = self.get(address, destination.len) orelse return error.OutOfBounds;
        @memcpy(destination, source);
    }

    pub fn write(self: GuestMemory, address: u64, source: []const u8) Error!void {
        const destination = self.get(address, source.len) orelse return error.OutOfBounds;
        @memcpy(destination, source);
    }
};

const TestMemory = struct {
    base: u64,
    bytes: []u8,

    fn get(self: *TestMemory, address: u64, length: usize) ?[]u8 {
        if (address < self.base) return null;
        const offset_u64 = address - self.base;
        if (offset_u64 > self.bytes.len) return null;
        const offset: usize = @intCast(offset_u64);
        if (length > self.bytes.len - offset) return null;
        return self.bytes[offset..][0..length];
    }
};

test "guest memory bindings retain independent VM context" {
    var first_bytes = [_]u8{ 1, 2, 3, 4 };
    var second_bytes = [_]u8{ 5, 6, 7, 8 };
    var first_context = TestMemory{ .base = 0x1000, .bytes = &first_bytes };
    var second_context = TestMemory{ .base = 0x1000, .bytes = &second_bytes };
    const first = GuestMemory.bind(TestMemory, &first_context, TestMemory.get);
    const second = GuestMemory.bind(TestMemory, &second_context, TestMemory.get);

    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, first.get(0x1000, 2).?);
    try std.testing.expectEqualSlices(u8, &.{ 5, 6 }, second.get(0x1000, 2).?);
}

test "guest memory rejects overflow and out-of-range copies" {
    var bytes = @as([8]u8, @splat(0));
    var context = TestMemory{ .base = 0x2000, .bytes = &bytes };
    const memory = GuestMemory.bind(TestMemory, &context, TestMemory.get);

    try std.testing.expect(memory.get(std.math.maxInt(u64), 2) == null);
    try std.testing.expectError(error.OutOfBounds, memory.write(0x2007, &.{ 1, 2 }));
    try memory.write(0x2002, &.{ 9, 8, 7 });
    try std.testing.expectEqualSlices(u8, &.{ 9, 8, 7 }, bytes[2..5]);
}

test "guest memory inline slice fast path and fallback" {
    var low = [_]u8{ 10, 20, 30, 40 };
    var high = [_]u8{ 50, 60, 70, 80 };
    var high_ctx = TestMemory{ .base = 0x1_0000_0000, .bytes = &high };

    const direct = GuestMemory.bindSlice(0x4000_0000, &low);
    try std.testing.expectEqualSlices(u8, &.{ 20, 30 }, direct.get(0x4000_0001, 2).?);
    try std.testing.expect(direct.get(0x3FFF_FFFF, 1) == null);
    try std.testing.expect(direct.get(0x4000_0003, 2) == null);
    try std.testing.expect(direct.get(std.math.maxInt(u64), 4) == null);

    const hybrid = GuestMemory.bindWithFastSlice(
        TestMemory,
        &high_ctx,
        TestMemory.get,
        0x4000_0000,
        &low,
    );
    try std.testing.expectEqualSlices(u8, &.{ 10, 20 }, hybrid.get(0x4000_0000, 2).?);
    try std.testing.expectEqualSlices(u8, &.{ 60, 70 }, hybrid.get(0x1_0000_0001, 2).?);
    try std.testing.expect(hybrid.get(0x5000_0000, 1) == null);
}
