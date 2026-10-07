//! Closed PCI function dispatch. Virtio supplies a transport/backend binding;
//! native controllers implement the same register contract directly.
const config = @import("config.zig");
const Nvme = @import("nvme.zig");
const Xhci = @import("xhci.zig");

pub fn Function(comptime Virtio: type) type {
    return union(enum) {
        virtio: Virtio,
        nvme: *Nvme,
        xhci: *Xhci,

        pub fn readConfig(self: @This(), offset: u12, size: u8) u64 {
            return switch (self) {
                inline else => |device| device.readConfig(offset, size),
            };
        }

        pub fn writeConfig(self: @This(), offset: u12, size: u8, value: u64) void {
            switch (self) {
                inline else => |device| device.writeConfig(offset, size, value),
            }
        }

        pub fn barOffset(self: @This(), address: u64) ?u32 {
            return switch (self) {
                inline else => |device| device.barOffset(address),
            };
        }

        pub fn readBar(self: @This(), offset: u32, size: u8) u64 {
            return switch (self) {
                inline else => |device| device.readBar(offset, size),
            };
        }

        pub fn writeBar(self: @This(), offset: u32, size: u8, value: u64) void {
            switch (self) {
                inline else => |device| device.writeBar(offset, size, value),
            }
        }

        pub fn configBytes(self: @This()) *const [config.space_size]u8 {
            return switch (self) {
                .virtio => |device| device.configBytes(),
                inline else => |device| &device.config,
            };
        }
    };
}
