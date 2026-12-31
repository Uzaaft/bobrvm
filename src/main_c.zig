//! C API implementation for `include/bobrvm.h`.

const std = @import("std");
const builtin = @import("builtin");
const lib = @import("lib.zig");
const global = @import("global.zig");
const logging = @import("logging.zig");
const apprt = lib.apprt;
const config = lib.config;
const disk = lib.disk;
const macos_runtime = lib.runtime.macos;
const linux_gui_vz = lib.runtime.linux_gui_vz;
const Inventory = @import("inventory.zig");
const boot_extract = @import("cli/boot_extract.zig");

const log = std.log.scoped(.main);

/// The C library and CLI share the same logging implementation.
pub const std_options = logging.std_options;

/// Called automatically when library is loaded (or call manually).
pub export fn bobrvm_init() void {
    global.state.init();
    log.info("bobrvm initialized (version {s})", .{lib.version});
}

/// Called when library is unloaded.
pub export fn bobrvm_deinit() void {
    log.debug("bobrvm deinitializing", .{});
    global.state.deinit();
}

pub export fn bobrvm_network_helper_status() c_int {
    return @backingInt(@import("net/shared.zig").helperStatus());
}

pub export fn bobrvm_gpu_capabilities() apprt.GpuCapabilities {
    return apprt.GpuCapabilities.query();
}

pub export fn bobrvm_version() [*:0]const u8 {
    return lib.version;
}

pub export fn bobrvm_inventory_read(
    cli_root: ?[*:0]const u8,
    app_root: ?[*:0]const u8,
    callback: ?*const fn (?*anyopaque, *const Inventory.CEntry) callconv(.c) void,
    userdata: ?*anyopaque,
) c_int {
    const visit = callback orelse return 1;
    Inventory.visit(.{
        .cli = if (cli_root) |p| std.mem.span(p) else null,
        .app = if (app_root) |p| std.mem.span(p) else null,
    }, visit, userdata) catch |err| return if (err == error.OutOfMemory) 2 else 9;
    return 0;
}

/// Build mode enum matching bobrvm_build_mode_e in C header.
pub const BuildMode = enum(c_int) {
    debug = 0,
    release_safe = 1,
    release_fast = 2,
    release_small = 3,
};

pub export fn bobrvm_build_mode() BuildMode {
    return switch (builtin.mode) {
        .debug => .debug,
        .safe => .release_safe,
        .fast => .release_fast,
        .small => .release_small,
    };
}

pub export fn bobrvm_is_debug() bool {
    return switch (builtin.mode) {
        .debug, .safe => true,
        .fast, .small => false,
    };
}

pub const LogLevel = enum(c_int) {
    err = 0,
    warn = 1,
    info = 2,
    debug = 3,
};

pub export fn bobrvm_log_level() LogLevel {
    return @fromBackingInt(@intCast(@backingInt(logging.compiled_level)));
}

pub export fn bobrvm_log_enabled(level_raw: c_int) bool {
    if (level_raw < @backingInt(LogLevel.err) or
        level_raw > @backingInt(LogLevel.debug)) return false;
    const level: LogLevel = @fromBackingInt(@intCast(level_raw));
    return logging.enabled(@fromBackingInt(@intCast(@backingInt(level))));
}

// --------------------------------------------------------------------------
// App Lifecycle
// --------------------------------------------------------------------------

pub export fn bobrvm_app_new(runtime_cfg: ?*const apprt.RuntimeConfig) ?*apprt.App {
    const cfg = runtime_cfg orelse return null;
    return apprt.App.create(cfg) catch null;
}

pub export fn bobrvm_app_destroy(app: ?*apprt.App) void {
    const a = app orelse return;
    a.destroy();
}

pub export fn bobrvm_app_tick(app: ?*apprt.App) void {
    const a = app orelse return;
    a.tick();
}

// --------------------------------------------------------------------------
// VM Lifecycle
// --------------------------------------------------------------------------

pub export fn bobrvm_vm_config_defaults() apprt.VMConfig {
    return .{};
}

pub export fn bobrvm_vm_config_validate(cfg: ?*const apprt.VMConfig) c_int {
    const value = cfg orelse return 1;
    return if (value.validate()) 0 else 1;
}

pub export fn bobrvm_disk_create_sparse(path: ?[*:0]const u8, size_bytes: u64) c_int {
    const path_ptr = path orelse return 1;
    disk.createSparse(std.mem.span(path_ptr), size_bytes) catch |err| return diskErrorCode(err);
    return 0;
}

pub export fn bobrvm_disk_grow_raw(path: ?[*:0]const u8, size_bytes: u64) c_int {
    const path_ptr = path orelse return 1;
    disk.growRaw(std.mem.span(path_ptr), size_bytes) catch |err| return diskErrorCode(err);
    return 0;
}

pub export fn bobrvm_disk_logical_size(
    path: ?[*:0]const u8,
    out_size_bytes: ?*u64,
) c_int {
    const path_ptr = path orelse return 1;
    const out = out_size_bytes orelse return 1;
    out.* = disk.logicalSize(std.mem.span(path_ptr)) catch |err| return diskErrorCode(err);
    return 0;
}

pub export fn bobrvm_extract_linux_boot(
    raw_disk_path: ?[*:0]const u8,
    output_dir: ?[*:0]const u8,
    file_prefix: ?[*:0]const u8,
    out_info: ?*boot_extract.CLinuxBootInfo,
) c_int {
    const disk_ptr = raw_disk_path orelse return 1;
    const out_dir_ptr = output_dir orelse return 1;
    const info = out_info orelse return 1;

    const disk_slice = std.mem.span(disk_ptr);
    const out_dir_slice = std.mem.span(out_dir_ptr);
    const prefix_slice = if (file_prefix) |p| std.mem.span(p) else "";
    if (disk_slice.len == 0 or out_dir_slice.len == 0) return 1;

    var extracted = boot_extract.extractFromRawImage(std.heap.c_allocator, disk_slice, .{
        .output_dir = out_dir_slice,
        .file_prefix = prefix_slice,
        .overwrite = true,
    }) catch |err| return switch (err) {
        error.InvalidPath => 1,
        error.OutOfMemory => 2,
        error.UnsupportedLayout, error.InvalidKernelImage, error.DecompressionFailed => 12,
        else => 9,
    };
    defer extracted.deinit(std.heap.c_allocator);

    info.* = .{};
    if (!copyCString(&info.kernel_path, extracted.kernel_path)) return 1;
    if (extracted.initrd_path) |ip| {
        if (!copyCString(&info.initrd_path, ip)) return 1;
        info.has_initrd = true;
    }
    if (!copyCString(&info.cmdline, extracted.cmdline)) return 1;
    info.kernel_size_bytes = extracted.kernel_size_bytes;
    info.initrd_size_bytes = extracted.initrd_size_bytes;
    info.boot_partition_index = extracted.boot_partition_index;
    return 0;
}

fn copyCString(dst: []u8, src: []const u8) bool {
    if (src.len + 1 > dst.len) return false;
    @memcpy(dst[0..src.len], src);
    dst[src.len] = 0;
    return true;
}

pub export fn bobrvm_filename_sanitize(
    input: ?[*:0]const u8,
    output: ?[*]u8,
    output_capacity: usize,
    out_length: ?*usize,
) c_int {
    const input_ptr = input orelse return 1;
    const output_ptr = output orelse return 1;
    const length_ptr = out_length orelse return 1;
    const input_slice = std.mem.span(input_ptr);
    const result = config.sanitizeFilename(
        input_slice,
        output_ptr[0..output_capacity],
    ) catch return 1;
    length_ptr.* = result.len;
    return 0;
}

fn diskErrorCode(err: anyerror) c_int {
    return switch (err) {
        error.InvalidPath, error.InvalidSize => 1,
        error.PathAlreadyExists => 10,
        error.CannotShrink => 11,
        error.UnsupportedFormat => 12,
        else => 9,
    };
}

pub export fn bobrvm_vm_new(app: ?*apprt.App, cfg: ?*const apprt.VMConfig) ?*apprt.VM {
    const a = app orelse return null;
    const c = cfg orelse return null;
    if (!c.validate()) return null;
    return a.createVM(c) catch null;
}

pub export fn bobrvm_vm_destroy(vm: ?*apprt.VM) void {
    const v = vm orelse return;
    v.destroy();
}

pub export fn bobrvm_vm_start(vm: ?*apprt.VM) c_int {
    const v = vm orelse return 1;
    v.start() catch |err| return switch (err) {
        error.InvalidState => 13,
        error.HypervisorBusy => 14,
        else => 3,
    };
    return 0;
}

pub export fn bobrvm_vm_state(vm: ?*apprt.VM) VMState {
    const v = vm orelse return .stopped;
    return @fromBackingInt(@intCast(@backingInt(v.stateCode())));
}

pub export fn bobrvm_vm_stop(vm: ?*apprt.VM) void {
    const v = vm orelse return;
    v.stop();
}

pub export fn bobrvm_vm_request_stop(vm: ?*apprt.VM) void {
    const v = vm orelse return;
    v.requestStop();
}

pub export fn bobrvm_vm_finish_stop(vm: ?*apprt.VM) void {
    const v = vm orelse return;
    v.finishStop();
}

pub export fn bobrvm_vm_pause(vm: ?*apprt.VM) void {
    const v = vm orelse return;
    v.pause();
}

pub export fn bobrvm_vm_shutdown_graceful(vm: ?*apprt.VM) void {
    const v = vm orelse return;
    v.requestGracefulShutdown();
}

pub const GuestToolsStatus = extern struct {
    connection: c_int,
    capabilities: u64,
};

pub export fn bobrvm_vm_guest_tools_status(vm: ?*apprt.VM) GuestToolsStatus {
    const v = vm orelse return .{ .connection = 0, .capabilities = 0 };
    return .{
        .connection = @backingInt(v.guestToolsStatus()),
        .capabilities = v.guestToolsCapabilities(),
    };
}

pub export fn bobrvm_vm_guest_management_ready(vm: ?*apprt.VM) bool {
    const v = vm orelse return false;
    return v.guestManagementReady();
}

pub export fn bobrvm_vm_guest_reboot(vm: ?*apprt.VM) void {
    const v = vm orelse return;
    v.requestGuestReboot();
}

pub export fn bobrvm_vm_guest_trim(vm: ?*apprt.VM) void {
    const v = vm orelse return;
    v.trimGuestFilesystems();
}

pub export fn bobrvm_vm_guest_sync_time(vm: ?*apprt.VM) void {
    const v = vm orelse return;
    v.syncGuestTime();
}

pub export fn bobrvm_vm_snapshot(vm: ?*apprt.VM, dir: ?[*:0]const u8) c_int {
    const v = vm orelse return 1;
    const path = dir orelse return 1;
    if (path[0] == 0) return 1;
    v.snapshot(std.mem.span(path)) catch return 9;
    return 0;
}

pub export fn bobrvm_vm_snapshot_quiesced(
    vm: ?*apprt.VM,
    dir: ?[*:0]const u8,
) c_int {
    const v = vm orelse return 1;
    const path = dir orelse return 1;
    v.snapshotQuiesced(std.mem.span(path)) catch return 9;
    return 0;
}

pub export fn bobrvm_vm_restore_snapshot(
    vm: ?*apprt.VM,
    dir: ?[*:0]const u8,
) c_int {
    const v = vm orelse return 1;
    const path = dir orelse return 1;
    if (path[0] == 0) return 1;
    v.restoreSnapshot(std.mem.span(path)) catch return 9;
    return 0;
}

pub export fn bobrvm_vm_send_file(vm: ?*apprt.VM, path: ?[*:0]const u8) c_int {
    const v = vm orelse return 1;
    const file_path = path orelse return 1;
    v.sendFileToGuest(std.mem.span(file_path)) catch return 9;
    return 0;
}

pub export fn bobrvm_vm_guest_ipv4(vm: ?*apprt.VM) u32 {
    const instance = vm orelse return 0;
    const hw = instance.hw_machine orelse return 0;
    if (!hw.isRunning()) return 0;
    const shared = hw.shared_network orelse return 0;
    if (!shared.running.load(.acquire)) return 0;
    return shared.ipv4.load(.acquire);
}

pub export fn bobrvm_vm_forwarded_port(vm: ?*apprt.VM, slot: u8) u16 {
    const v = vm orelse return 0;
    const hw = v.hw_machine orelse return 0;
    if (!hw.isRunning()) return 0;
    if (slot >= hw.forwarded_ports.len) return 0;
    return hw.forwarded_ports[slot].load(.acquire);
}

pub export fn bobrvm_vm_host_clipboard_changed(vm: ?*apprt.VM) void {
    const v = vm orelse return;
    v.hostClipboardChanged();
}

pub export fn bobrvm_vm_authentication_complete(
    vm: ?*apprt.VM,
    request_id: u64,
    result_raw: c_int,
) void {
    const v = vm orelse return;
    const result: lib.agent.native.AuthenticationResult = switch (result_raw) {
        1 => .success,
        2 => .no_match,
        3 => .cancelled,
        4 => .unavailable,
        5 => .locked,
        6 => .failed,
        else => return,
    };
    v.completeAuthentication(request_id, result);
}

pub export fn bobrvm_vm_touch_id_complete(
    vm: ?*apprt.VM,
    request_id: u64,
    result_raw: c_int,
) void {
    bobrvm_vm_authentication_complete(vm, request_id, result_raw);
}

pub export fn bobrvm_vm_resume(vm: ?*apprt.VM) void {
    const v = vm orelse return;
    v.unpause();
}

pub export fn bobrvm_vm_console_write(
    vm: ?*apprt.VM,
    data: ?[*]const u8,
    length: usize,
) c_int {
    const v = vm orelse return 1;
    if (length == 0) return 0;
    const bytes = data orelse return 1;
    v.writeConsole(bytes[0..length]) catch return 13;
    return 0;
}

pub export fn bobrvm_vm_console_resize(
    vm: ?*apprt.VM,
    columns: u16,
    rows: u16,
) c_int {
    const v = vm orelse return 1;
    const size = lib.console.Size.init(columns, rows) catch return 1;
    v.resizeConsole(size);
    return 0;
}

pub const VMState = enum(c_int) {
    stopped = 0,
    starting = 1,
    running = 2,
    pausing = 3,
    paused = 4,
    stopping = 5,
    failed = 6,
};

pub export fn bobrvm_macos_vm_new(
    cfg: ?*const macos_runtime.MacOSConfig,
) ?*macos_runtime.MacRuntime {
    if (builtin.os.tag != .macos) return null;
    const config_value = cfg orelse return null;
    const handle = std.heap.c_allocator.create(macos_runtime.MacRuntime) catch return null;
    handle.* = macos_runtime.MacRuntime.init(config_value) catch {
        std.heap.c_allocator.destroy(handle);
        return null;
    };
    return handle;
}

pub export fn bobrvm_macos_vm_destroy(vm: ?*macos_runtime.MacRuntime) void {
    const handle = vm orelse return;
    handle.backend.deinit();
    std.heap.c_allocator.destroy(handle);
}

pub export fn bobrvm_macos_vm_start(vm: ?*macos_runtime.MacRuntime) c_int {
    const handle = vm orelse return 1;
    handle.start() catch return 3;
    return 0;
}

pub export fn bobrvm_macos_vm_stop(vm: ?*macos_runtime.MacRuntime) void {
    const handle = vm orelse return;
    handle.requestStop();
}

pub export fn bobrvm_macos_vm_pause(vm: ?*macos_runtime.MacRuntime) void {
    const handle = vm orelse return;
    handle.pause();
}

pub export fn bobrvm_macos_vm_resume(vm: ?*macos_runtime.MacRuntime) void {
    const handle = vm orelse return;
    handle.resumeVM();
}

pub export fn bobrvm_macos_vm_state(vm: ?*macos_runtime.MacRuntime) VMState {
    const handle = vm orelse return .failed;
    handle.tick();
    return @fromBackingInt(@intCast(@backingInt(handle.state)));
}

pub export fn bobrvm_macos_vm_display_view(vm: ?*macos_runtime.MacRuntime) ?*anyopaque {
    const handle = vm orelse return null;
    return handle.displayView();
}

pub export fn bobrvm_macos_vm_install(
    vm: ?*macos_runtime.MacRuntime,
    restore_path: ?[*:0]const u8,
    userdata: ?*anyopaque,
    callback: ?macos_runtime.Backend.InstallCallback,
) c_int {
    const handle = vm orelse return 1;
    const path = restore_path orelse return 1;
    const completion = callback orelse return 1;
    handle.backend.install(path, userdata, completion) catch return 3;
    return 0;
}

pub export fn bobrvm_macos_vm_install_progress(vm: ?*macos_runtime.MacRuntime) f64 {
    const handle = vm orelse return 0;
    return handle.backend.installProgress();
}

pub export fn bobrvm_vz_vm_new(
    cfg: ?*const linux_gui_vz.Config,
) ?*linux_gui_vz.LinuxGUIRuntime {
    if (builtin.os.tag != .macos) return null;
    const config_value = cfg orelse return null;
    const handle = std.heap.c_allocator.create(linux_gui_vz.LinuxGUIRuntime) catch return null;
    handle.* = linux_gui_vz.LinuxGUIRuntime.init(config_value) catch {
        std.heap.c_allocator.destroy(handle);
        return null;
    };
    return handle;
}

pub export fn bobrvm_vz_vm_destroy(vm: ?*linux_gui_vz.LinuxGUIRuntime) void {
    const handle = vm orelse return;
    handle.backend.deinit();
    std.heap.c_allocator.destroy(handle);
}

pub export fn bobrvm_vz_vm_start(vm: ?*linux_gui_vz.LinuxGUIRuntime) c_int {
    const handle = vm orelse return 1;
    handle.start() catch return 3;
    return 0;
}

pub export fn bobrvm_vz_vm_stop(vm: ?*linux_gui_vz.LinuxGUIRuntime) void {
    const handle = vm orelse return;
    handle.requestStop();
}

pub export fn bobrvm_vz_vm_pause(vm: ?*linux_gui_vz.LinuxGUIRuntime) void {
    const handle = vm orelse return;
    handle.pause();
}

pub export fn bobrvm_vz_vm_resume(vm: ?*linux_gui_vz.LinuxGUIRuntime) void {
    const handle = vm orelse return;
    handle.resumeVM();
}

pub export fn bobrvm_vz_vm_state(vm: ?*linux_gui_vz.LinuxGUIRuntime) VMState {
    const handle = vm orelse return .failed;
    handle.tick();
    return @fromBackingInt(@intCast(@backingInt(handle.state)));
}

pub export fn bobrvm_vz_vm_display_view(
    vm: ?*linux_gui_vz.LinuxGUIRuntime,
) ?*anyopaque {
    const handle = vm orelse return null;
    return handle.displayView();
}

// --------------------------------------------------------------------------
// Surface
// --------------------------------------------------------------------------

pub export fn bobrvm_surface_new(
    vm: ?*apprt.VM,
    mtl_device: ?*anyopaque,
    mtl_layer: ?*anyopaque,
    mtl_queue: ?*anyopaque,
) ?*apprt.Surface {
    const v = vm orelse return null;
    const device = mtl_device orelse return null;
    const layer = mtl_layer orelse return null;
    const queue = mtl_queue orelse return null;
    return v.createSurface(device, layer, queue) catch null;
}

pub export fn bobrvm_surface_destroy(surface: ?*apprt.Surface) void {
    const s = surface orelse return;
    s.destroy();
}

pub export fn bobrvm_surface_set_size(surface: ?*apprt.Surface, width: u32, height: u32) void {
    const s = surface orelse return;
    if (width == 0 or height == 0) return;
    s.setSize(width, height);
}

pub export fn bobrvm_surface_request_display_size(
    surface: ?*apprt.Surface,
    width: u32,
    height: u32,
) void {
    const s = surface orelse return;
    if (width == 0 or height == 0) return;
    s.requestDisplaySize(width, height);
}

pub export fn bobrvm_surface_set_content_scale(surface: ?*apprt.Surface, x: f64, y: f64) void {
    const s = surface orelse return;
    if (!apprt.contentScaleValid(x, y)) return;
    s.setContentScale(x, y);
}

pub export fn bobrvm_surface_set_focus(surface: ?*apprt.Surface, focused: bool) void {
    const s = surface orelse return;
    s.setFocus(focused);
}

pub export fn bobrvm_surface_draw(surface: ?*apprt.Surface) void {
    const s = surface orelse return;
    s.draw();
}

pub export fn bobrvm_surface_set_fps_limit(surface: ?*apprt.Surface, max_fps: u32) void {
    const s = surface orelse return;
    s.setFpsLimit(max_fps);
}

pub export fn bobrvm_surface_fps(surface: ?*apprt.Surface) u32 {
    const s = surface orelse return 0;
    return s.currentFps();
}

pub export fn bobrvm_surface_frame_time_us(surface: ?*apprt.Surface) u32 {
    const s = surface orelse return 0;
    return s.frameTimeUs();
}

pub export fn bobrvm_surface_copy_rgba(
    surface: ?*apprt.Surface,
    out_rgba: ?[*]u8,
    out_len: usize,
    out_width: ?*u32,
    out_height: ?*u32,
) bool {
    const s = surface orelse return false;
    const width_ptr = out_width orelse return false;
    const height_ptr = out_height orelse return false;
    return s.copyScanoutRgba(out_rgba, out_len, width_ptr, height_ptr);
}

pub export fn bobrvm_surface_start_renderer(surface: ?*apprt.Surface) c_int {
    const s = surface orelse return 1;
    s.startRenderer() catch return 2;
    return 0;
}

// --------------------------------------------------------------------------
// Input
// --------------------------------------------------------------------------

pub export fn bobrvm_surface_key(surface: ?*apprt.Surface, event: apprt.KeyEvent) void {
    const s = surface orelse return;
    s.handleKey(event);
}

pub export fn bobrvm_surface_mouse_button(
    surface: ?*apprt.Surface,
    button: c_int,
    pressed: bool,
) void {
    const s = surface orelse return;
    const decoded = apprt.MouseButton.fromInt(button) orelse return;
    s.handleMouseButton(decoded, pressed);
}

pub export fn bobrvm_surface_mouse_pos(surface: ?*apprt.Surface, x: f64, y: f64) void {
    const s = surface orelse return;
    s.handleMousePos(x, y);
}

pub export fn bobrvm_surface_mouse_scroll(surface: ?*apprt.Surface, dx: f64, dy: f64) void {
    const s = surface orelse return;
    s.handleMouseScroll(dx, dy);
}

pub export fn bobrvm_surface_mouse_scroll_hi_res(
    surface: ?*apprt.Surface,
    dx_hi_res: i32,
    dy_hi_res: i32,
) void {
    const s = surface orelse return;
    s.handleMouseScrollHiRes(dx_hi_res, dy_hi_res);
}
