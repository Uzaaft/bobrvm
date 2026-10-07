//! Shared HID class requests and bounded input report queue.
const std = @import("std");
const protocol = @import("protocol.zig");

pub fn Hid(comptime length: usize) type {
    return struct {
        protocol: u8 = 1,
        idle: u8 = 0,
        report: [length]u8 = @splat(0),
        reports: [128][length]u8 = @splat(@splat(0)),
        head: usize = 0,
        count: usize = 0,

        pub fn configured(self: *@This()) void {
            self.head = 0;
            self.count = 0;
            self.enqueue();
        }

        pub fn control(self: *@This(), setup: protocol.Setup, out: *[256]u8) protocol.Error!usize {
            switch (setup.request) {
                1 => {
                    @memcpy(out[0..length], &self.report);
                    return length;
                },
                2 => {
                    out[0] = self.idle;
                    return 1;
                },
                3 => {
                    out[0] = self.protocol;
                    return 1;
                },
                9 => return 0, // SET_REPORT (keyboard LEDs)
                10 => {
                    self.idle = @truncate(setup.value >> 8);
                    return 0;
                },
                11 => {
                    self.protocol = @truncate(setup.value);
                    return 0;
                },
                else => return error.Stall,
            }
        }

        /// null is a NAK: the controller keeps the transfer pending.
        pub fn transfer(self: *@This(), endpoint: u8, input: bool, data: []u8) protocol.Error!?usize {
            if (endpoint != 1 or !input) return error.Stall;
            if (self.count == 0) return null;
            const count = @min(length, data.len);
            @memcpy(data[0..count], self.reports[self.head][0..count]);
            self.head = (self.head + 1) % self.reports.len;
            self.count -= 1;
            return count;
        }

        pub fn enqueue(self: *@This()) void {
            // Preserve the latest complete state on overflow, including releases.
            if (self.count == self.reports.len) {
                self.head = 0;
                self.count = 0;
            }
            self.reports[(self.head + self.count) % self.reports.len] = self.report;
            self.count += 1;
        }
    };
}

pub fn descriptor(kind: u8, out: *[256]u8, report: []const u8, boot_keyboard: bool) protocol.Error!usize {
    const hid = [_]u8{ 9, 0x21, 0x11, 1, 0, 1, 0x22, @intCast(report.len), 0 };
    switch (kind) {
        0x21 => {
            @memcpy(out[0..9], &hid);
            return 9;
        },
        0x22 => {
            @memcpy(out[0..report.len], report);
            return report.len;
        },
        2 => {
            const bytes = [_]u8{
                9, 2,    34,   0, 1, 1, 0,    0x80, 50,
                9, 4,    0,    0, 1, 3, 0,    0,    0,
                9, 0x21, 0x11, 1, 0, 1, 0x22, 0,    0,
                7, 5,    0x81, 3, 8, 0, 10,
            };
            @memcpy(out[0..bytes.len], &bytes);
            if (boot_keyboard) {
                out[15] = 1;
                out[16] = 1;
            }
            @memcpy(out[18..27], &hid);
            return bytes.len;
        },
        else => return error.Stall,
    }
}
