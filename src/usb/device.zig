//! Closed set of USB class implementations, dispatched without a vtable.
//! Calls are serialized by the owning machine. Optical variants own their media.
const std = @import("std");
const Function = @import("function.zig").Function;
pub const Keyboard = @import("keyboard.zig");
pub const Tablet = @import("tablet.zig");
pub const Optical = @import("optical_device.zig");
pub const Setup = @import("protocol.zig").Setup;
pub const Error = @import("protocol.zig").Error;

pub const Device = union(enum) {
    keyboard: Function(Keyboard),
    tablet: Function(Tablet),
    optical: Function(Optical),

    pub fn reset(self: *Device) void {
        switch (self.*) {
            inline else => |*device| device.reset(),
        }
    }

    pub fn deinit(self: *Device) void {
        switch (self.*) {
            inline else => |*device| device.deinit(),
        }
    }

    pub fn speed(self: *Device) u32 {
        return switch (self.*) {
            inline else => |*device| device.speed(),
        };
    }

    pub fn control(self: *Device, setup: Setup, output: []u8) Error!usize {
        return switch (self.*) {
            inline else => |*device| device.control(setup, output),
        };
    }

    pub fn transfer(self: *Device, endpoint: u8, input: bool, data: []u8) Error!?usize {
        return switch (self.*) {
            inline else => |*device| device.transfer(endpoint, input, data),
        };
    }
};

test "USB HID preserves press and release reports while transfer is pending" {
    var keyboard: Device = .{ .keyboard = .{ .configuration = 1, .implementation = .{} } };
    var report: [8]u8 = undefined;
    try std.testing.expectEqual(null, try keyboard.transfer(1, true, &report));
    keyboard.keyboard.implementation.key(28, true);
    keyboard.keyboard.implementation.key(28, false);
    try std.testing.expectEqual(8, (try keyboard.transfer(1, true, &report)).?);
    try std.testing.expectEqual(0x28, report[2]);
    _ = try keyboard.transfer(1, true, &report);
    try std.testing.expectEqual(0, report[2]);
}

test "USB tablet preserves normalized coordinates and buttons" {
    var tablet: Device = .{ .tablet = .{ .configuration = 1, .implementation = .{} } };
    var report: [6]u8 = undefined;
    tablet.tablet.implementation.pointer(16383, 8191);
    tablet.tablet.implementation.button(272, true);
    try std.testing.expectEqual(6, (try tablet.transfer(1, true, &report)).?);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0xff, 0x3f, 0xff, 0x1f, 0 }, &report);
    _ = try tablet.transfer(1, true, &report);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0xff, 0x3f, 0xff, 0x1f, 0 }, &report);
    tablet.tablet.implementation.pointer(std.math.minInt(i32), std.math.maxInt(i32));
    _ = try tablet.transfer(1, true, &report);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0xff, 0x7f, 0 }, &report);
}

test {
    _ = Optical.Media;
}

test "USB class descriptors and configuration remain independent" {
    const testing = std.testing;
    var devices = [_]Device{
        .{ .keyboard = .{ .implementation = .{} } },
        .{ .tablet = .{ .implementation = .{} } },
        .{ .optical = .{ .implementation = .{ .media = .{} } } },
    };
    var bytes: [256]u8 = undefined;
    const descriptor = Setup{ .request_type = 0x80, .request = 6, .value = 0x100, .index = 0, .length = 256 };
    for (&devices, 0..) |*device, index| {
        try testing.expectEqual(18, try device.control(descriptor, &bytes));
        try testing.expectEqual(@as(u16, @intCast(0x1010 + index)), std.mem.readInt(u16, bytes[10..12], .little));
        var request = descriptor;
        request.value = 0x200;
        const length = try device.control(request, &bytes);
        try testing.expectEqual(length, std.mem.readInt(u16, bytes[2..4], .little));
        try testing.expectEqual(@as(u8, if (index == 2) 8 else 3), bytes[14]);
        request.value = 0x2200;
        if (index == 2) {
            try testing.expectError(error.Stall, device.control(request, &bytes));
        } else {
            try testing.expect((try device.control(request, &bytes)) > 0);
        }
    }
    const configure = Setup{ .request_type = 0, .request = 9, .value = 1, .index = 0, .length = 0 };
    _ = try devices[0].control(configure, &bytes);
    try testing.expectError(error.Stall, devices[1].transfer(1, true, &bytes));
    try testing.expectEqual(8, (try devices[0].transfer(1, true, &bytes)).?);
    devices[0].reset();
    try testing.expectError(error.Stall, devices[0].transfer(1, true, &bytes));
}
