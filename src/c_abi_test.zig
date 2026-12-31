const std = @import("std");
const apprt = @import("apprt/main.zig");
const authentication = @import("auth/main.zig");
const macos_runtime = @import("runtime/macos.zig");
const c = @import("bobrvm_c");

fn expectStructLayout(comptime Zig: type, comptime C: type) !void {
    try std.testing.expectEqual(@sizeOf(C), @sizeOf(Zig));
    try std.testing.expectEqual(@alignOf(C), @alignOf(Zig));
    const zig_info = @typeInfo(Zig).@"struct";
    const c_info = @typeInfo(C).@"struct";
    try std.testing.expectEqual(zig_info.field_names.len, c_info.field_names.len);
    inline for (zig_info.field_names, zig_info.field_types) |name, Field| {
        if (!@hasField(C, name)) {
            @compileError("C ABI struct is missing field '" ++ name ++ "'");
        }
        try std.testing.expectEqual(@offsetOf(C, name), @offsetOf(Zig, name));
        try std.testing.expectEqual(@sizeOf(@FieldType(C, name)), @sizeOf(Field));
    }
}

test "C ABI shared struct layouts match Zig" {
    try expectStructLayout(@import("inventory.zig").CEntry, c.bobrvm_inventory_entry_s);
    try expectStructLayout(
        @import("cli/boot_extract.zig").CLinuxBootInfo,
        c.bobrvm_linux_boot_info_s,
    );
    try expectStructLayout(@import("net/mininat.zig").Forward, c.bobrvm_port_forward_s);
    try expectStructLayout(apprt.RuntimeConfig, c.bobrvm_runtime_config_s);
    try expectStructLayout(apprt.VMConfig, c.bobrvm_vm_config_s);
    try expectStructLayout(apprt.KeyEvent, c.bobrvm_key_event_s);
    try expectStructLayout(apprt.ContentScale, c.bobrvm_point_s);
    try expectStructLayout(apprt.GpuCapabilities, c.bobrvm_gpu_capabilities_s);
    try expectStructLayout(macos_runtime.MacOSConfig, c.bobrvm_macos_vm_config_s);
}

test "C ABI enum values match Zig" {
    try std.testing.expectEqual(
        @as(c_int, @backingInt(apprt.MouseButton.left)),
        c.BOBRVM_MOUSE_LEFT,
    );
    try std.testing.expectEqual(
        @as(c_int, @backingInt(apprt.MouseButton.right)),
        c.BOBRVM_MOUSE_RIGHT,
    );
    try std.testing.expectEqual(
        @as(c_int, @backingInt(apprt.MouseButton.middle)),
        c.BOBRVM_MOUSE_MIDDLE,
    );
    try std.testing.expectEqual(@as(c_int, 0), c.BOBRVM_BUILD_MODE_DEBUG);
    try std.testing.expectEqual(@as(c_int, 3), c.BOBRVM_BUILD_MODE_RELEASE_SMALL);
    try std.testing.expectEqual(@as(c_int, 0), c.BOBRVM_OK);
    try std.testing.expectEqual(@as(c_int, 13), c.BOBRVM_ERROR_INVALID_STATE);
    try std.testing.expectEqual(@as(c_int, 14), c.BOBRVM_ERROR_HYPERVISOR_BUSY);
    try std.testing.expectEqual(@as(c_uint, apprt.GpuCapability.two_d), c.BOBRVM_GPU_CAP_2D);
    try std.testing.expectEqual(@as(c_uint, apprt.GpuCapability.virgl), c.BOBRVM_GPU_CAP_VIRGL);
    try std.testing.expectEqual(@as(c_uint, apprt.GpuCapability.venus), c.BOBRVM_GPU_CAP_VENUS);
    try std.testing.expectEqual(@as(c_int, 0), c.BOBRVM_VM_STATE_STOPPED);
    try std.testing.expectEqual(@as(c_int, 6), c.BOBRVM_VM_STATE_FAILED);
    try std.testing.expectEqual(
        @as(c_int, @backingInt(authentication.Operation.bind)),
        c.BOBRVM_AUTHENTICATION_BIND,
    );
    try std.testing.expectEqual(
        @as(c_int, @backingInt(authentication.Operation.authenticate)),
        c.BOBRVM_AUTHENTICATION_AUTHENTICATE,
    );
    try std.testing.expectEqual(
        @as(c_int, @backingInt(authentication.Result.locked)),
        c.BOBRVM_AUTHENTICATION_LOCKED,
    );
    try std.testing.expectEqual(c.BOBRVM_AUTHENTICATION_BIND, c.BOBRVM_TOUCH_ID_ENROLL);
    try std.testing.expectEqual(c.BOBRVM_AUTHENTICATION_SUCCESS, c.BOBRVM_TOUCH_ID_SUCCESS);
}
