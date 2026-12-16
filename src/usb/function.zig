//! Standard USB requests shared by the statically checked class implementations.
const std = @import("std");
const protocol = @import("protocol.zig");

pub fn Function(comptime Implementation: type) type {
    return struct {
        configuration: u8 = 0,
        implementation: Implementation,

        pub fn reset(self: *@This()) void {
            self.configuration = 0;
            self.implementation.reset();
        }

        pub fn deinit(self: *@This()) void {
            self.implementation.deinit();
        }
        pub fn speed(_: *const @This()) u32 {
            return Implementation.speed;
        }

        pub fn control(self: *@This(), setup: protocol.Setup, output: []u8) protocol.Error!usize {
            var reply: [256]u8 = @splat(0);
            const length = try self.controlReply(setup, &reply);
            const count = @min(output.len, @min(length, setup.length));
            @memcpy(output[0..count], reply[0..count]);
            return count;
        }

        fn controlReply(self: *@This(), s: protocol.Setup, reply: *[256]u8) protocol.Error!usize {
            if (s.request_type & 0x60 == 0) switch (s.request) {
                0 => return 2,
                1, 3, 5, 11 => return 0,
                6 => return self.descriptor(s.value, reply),
                8 => {
                    reply[0] = self.configuration;
                    return 1;
                },
                9 => {
                    if (s.value > 1) return error.Stall;
                    self.configuration = @intCast(s.value);
                    self.implementation.configured();
                    return 0;
                },
                10 => return 1,
                else => return error.Stall,
            };
            if (s.request_type & 0x60 != 0x20 or s.index != 0) return error.Stall;
            return self.implementation.control(s, reply);
        }

        fn descriptor(self: *const @This(), value: u16, out: *[256]u8) protocol.Error!usize {
            const kind: u8 = @truncate(value >> 8);
            switch (kind) {
                1 => {
                    out[0..18].* = .{ 18, 1, 0, 2, 0, 0, 0, 64, 0xf4, 0x1a, 0, 0, 0, 1, 1, 2, 3, 1 };
                    std.mem.writeInt(u16, out[10..12], Implementation.product_id, .little);
                    return 18;
                },
                3 => return self.stringDescriptor(@truncate(value), out),
                else => return self.implementation.descriptor(kind, out),
            }
        }

        fn stringDescriptor(self: *const @This(), index: u8, out: *[256]u8) protocol.Error!usize {
            if (index == 0) {
                out[0..4].* = .{ 4, 3, 9, 4 };
                return 4;
            }
            const value: []const u8 = switch (index) {
                1 => "bobrvm",
                2 => Implementation.product,
                3 => if (@hasField(Implementation, "serial"))
                    self.implementation.serial
                else
                    Implementation.serial,
                else => return error.Stall,
            };
            std.debug.assert(2 + 2 * value.len <= std.math.maxInt(u8));
            out[0] = @intCast(2 + 2 * value.len);
            out[1] = 3;
            for (value, 0..) |byte, i| out[2 + i * 2] = byte;
            return out[0];
        }

        pub fn transfer(self: *@This(), endpoint: u8, input: bool, data: []u8) protocol.Error!?usize {
            if (self.configuration != 1) return error.Stall;
            return self.implementation.transfer(endpoint, input, data);
        }
    };
}
