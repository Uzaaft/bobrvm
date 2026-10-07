const Tablet = @This();
const std = @import("std");
const protocol = @import("protocol.zig");
const Hid = @import("hid.zig").Hid;

hid: Hid(6) = .{},

pub const product_id = 0x1011;
pub const product = "USB Tablet";
pub const serial = "BOBRVM-HID-2";
pub const speed = 1;
pub const report_descriptor = [_]u8{
    0x05, 0x01, 0x09, 0x02, 0xa1, 0x01, 0x09, 0x01, 0xa1, 0x00,
    0x05, 0x09, 0x19, 0x01, 0x29, 0x03, 0x15, 0x00, 0x25, 0x01,
    0x95, 0x03, 0x75, 0x01, 0x81, 0x02, 0x95, 0x01, 0x75, 0x05,
    0x81, 0x01, 0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x15, 0x00,
    0x26, 0xff, 0x7f, 0x75, 0x10, 0x95, 0x02, 0x81, 0x02, 0x09,
    0x38, 0x15, 0x81, 0x25, 0x7f, 0x75, 0x08, 0x95, 0x01, 0x81,
    0x06, 0xc0, 0xc0,
};

pub fn reset(self: *Tablet) void {
    self.hid = .{};
}
pub fn deinit(_: *Tablet) void {}
pub fn configured(self: *Tablet) void {
    self.hid.configured();
}
pub fn control(self: *Tablet, setup: protocol.Setup, out: *[256]u8) protocol.Error!usize {
    return self.hid.control(setup, out);
}
pub fn descriptor(_: *const Tablet, kind: u8, out: *[256]u8) protocol.Error!usize {
    return @import("hid.zig").descriptor(kind, out, &report_descriptor, false);
}
pub fn transfer(self: *Tablet, endpoint: u8, input: bool, data: []u8) protocol.Error!?usize {
    return self.hid.transfer(endpoint, input, data);
}

pub fn pointer(self: *Tablet, x: i32, y: i32) void {
    std.mem.writeInt(u16, self.hid.report[1..3], @intCast(std.math.clamp(x, 0, 32767)), .little);
    std.mem.writeInt(u16, self.hid.report[3..5], @intCast(std.math.clamp(y, 0, 32767)), .little);
    self.hid.enqueue();
}

pub fn button(self: *Tablet, code: u16, pressed: bool) void {
    if (code < 272 or code > 274) return;
    const mask = @as(u8, 1) << @intCast(code - 272);
    if (pressed) self.hid.report[0] |= mask else self.hid.report[0] &= ~mask;
    self.hid.enqueue();
}

pub fn scroll(self: *Tablet, delta: i32) void {
    self.hid.report[5] = @bitCast(@as(i8, @intCast(std.math.clamp(delta, -127, 127))));
    self.hid.enqueue();
    self.hid.report[5] = 0;
}
