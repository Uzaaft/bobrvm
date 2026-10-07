const std = @import("std");
pub const Error = error{ Stall, Io };
pub const Setup = struct {
    request_type: u8,
    request: u8,
    value: u16,
    index: u16,
    length: u16,

    pub fn parse(bytes: *const [8]u8) Setup {
        return .{
            .request_type = bytes[0],
            .request = bytes[1],
            .value = std.mem.readInt(u16, bytes[2..4], .little),
            .index = std.mem.readInt(u16, bytes[4..6], .little),
            .length = std.mem.readInt(u16, bytes[6..8], .little),
        };
    }
};
