//! USB mass-storage class binding for the read-only optical transport.
const OpticalDevice = @This();
const protocol = @import("protocol.zig");
pub const Media = @import("optical.zig");

media: Media,
/// USB Mass Storage BOT §4.1.1 requires 12+ uppercase hex digits (`[0-9A-F]`),
/// distinct per simultaneously attached optical drive.
serial: []const u8 = "B0B200000001",

pub const product_id = 0x1012;
pub const product = "USB DVD-ROM";
pub const speed = 3;

pub fn reset(self: *OpticalDevice) void {
    self.media.reset();
}
pub fn deinit(self: *OpticalDevice) void {
    self.media.deinit();
}
pub fn configured(_: *OpticalDevice) void {}

pub fn control(self: *OpticalDevice, setup: protocol.Setup, _: *[256]u8) protocol.Error!usize {
    switch (setup.request) {
        0xfe => return 1, // GET_MAX_LUN, LUN 0
        0xff => {
            self.media.reset();
            return 0;
        },
        else => return error.Stall,
    }
}

pub fn descriptor(_: *const OpticalDevice, kind: u8, out: *[256]u8) protocol.Error!usize {
    if (kind != 2) return error.Stall;
    const bytes = [_]u8{
        9,    2, 32,   0, 1, 1, 0, 0x80, 50,
        9,    4, 0,    0, 2, 8, 6, 0x50, 0,
        7,    5, 0x81, 2, 0, 2, 0, 7,    5,
        0x02, 2, 0,    2, 0,
    };
    @memcpy(out[0..bytes.len], &bytes);
    return bytes.len;
}

pub fn transfer(self: *OpticalDevice, endpoint: u8, input: bool, data: []u8) protocol.Error!?usize {
    if ((input and endpoint != 1) or (!input and endpoint != 2)) return error.Stall;
    return try self.media.transfer(input, data);
}
