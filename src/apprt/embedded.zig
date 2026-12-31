//! Embedded Runtime for macOS/Swift integration.
//!
//! Platform-agnostic wrapper that:
//! - Exports C API functions for Swift FFI
//! - Accepts callback struct from Swift for platform actions
//! - Manages VM instances and surfaces

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const callback_binding = @import("../callback.zig");
const agent = @import("../agent/main.zig");
const config_policy = @import("../config.zig");
const console = @import("../console/main.zig");
const global = @import("../global.zig");
const machine = @import("../machine/main.zig");
const keymap = @import("keymap.zig");
const renderer = @import("../renderer/main.zig");

const log = std.log.scoped(.apprt);
const clipboard_scratch_bytes = 4 * 1024;
const iosurface_lock_read_only: u32 = 0x00000001;

extern "c" fn IOSurfaceLock(buffer: *anyopaque, options: u32, seed: ?*u32) callconv(.c) i32;
extern "c" fn IOSurfaceUnlock(buffer: *anyopaque, options: u32, seed: ?*u32) callconv(.c) i32;
extern "c" fn IOSurfaceGetBaseAddress(buffer: *anyopaque) callconv(.c) ?[*]u8;
extern "c" fn IOSurfaceGetBytesPerRow(buffer: *anyopaque) callconv(.c) usize;
extern "c" fn IOSurfaceGetAllocSize(buffer: *anyopaque) callconv(.c) usize;

/// Runtime configuration with platform callbacks.
/// Passed from Swift to Zig at app creation.
/// All function pointers use C calling convention for FFI.
pub const RuntimeConfig = extern struct {
    /// Opaque pointer passed back to all callbacks.
    userdata: ?*anyopaque = null,

    /// Wake the main thread to process pending work.
    /// Called when Zig has work that needs main thread attention.
    wakeup: ?*const fn (?*anyopaque) callconv(.c) void = null,

    /// Request window title change.
    set_title: ?*const fn (?*anyopaque, [*:0]const u8) callconv(.c) void = null,

    /// Request window close.
    request_close: ?*const fn (?*anyopaque) callconv(.c) void = null,

    /// Read from system clipboard.
    /// Returns true if text was successfully read into out_text.
    /// Caller must free via free_clipboard.
    read_clipboard: ?*const fn (?*anyopaque, *?[*:0]u8) callconv(.c) bool = null,

    /// Write to system clipboard.
    write_clipboard: ?*const fn (?*anyopaque, [*:0]const u8) callconv(.c) void = null,

    /// Free clipboard text allocated by read_clipboard.
    free_clipboard: ?*const fn (?*anyopaque, [*:0]u8) callconv(.c) void = null,

    /// Notify Swift that a GPU frame is ready.
    /// Swift should call bobrvm_surface_draw on next CVDisplayLink.
    gpu_frame_ready: ?*const fn (?*anyopaque) callconv(.c) void = null,

    /// Console output from VM.
    /// Called on vCPU thread - Swift should dispatch to main if needed.
    console_output: ?*const fn (
        ?*anyopaque,
        *anyopaque,
        [*]const u8,
        usize,
    ) callconv(.c) void = null,

    /// Ask the frontend to present its native authentication UI.
    request_authentication: ?*const fn (
        ?*anyopaque,
        *anyopaque,
        u64,
        c_int,
        [*:0]const u8,
    ) callconv(.c) void = null,

    /// Cancel a pending native authentication request.
    cancel_authentication: ?*const fn (?*anyopaque, *anyopaque, u64) callconv(.c) void = null,

    /// Asynchronous VM state transition or runtime failure notification.
    /// `error_message` is borrowed for the duration of the callback.
    vm_state_changed: ?*const fn (
        ?*anyopaque,
        *anyopaque,
        c_int,
        ?[*:0]const u8,
    ) callconv(.c) void = null,
};

/// C ABI VM state codes matching `bobrvm_vm_state_e`.
pub const VMStateCode = enum(c_int) {
    stopped = 0,
    starting = 1,
    running = 2,
    pausing = 3,
    paused = 4,
    stopping = 5,
    failed = 6,
};

/// GPU capability bit flags matching `bobrvm_gpu_capability_e`.
pub const GpuCapability = struct {
    pub const two_d: u32 = 1 << 0;
    pub const virgl: u32 = 1 << 1;
    pub const venus: u32 = 1 << 2;
};

/// GPU capabilities struct matching `bobrvm_gpu_capabilities_s`.
pub const GpuCapabilities = extern struct {
    capabilities: u32,
    venus_available: bool,

    pub fn query() GpuCapabilities {
        var caps: u32 = GpuCapability.two_d | GpuCapability.virgl;
        if (comptime build_options.gpu_venus) {
            caps |= GpuCapability.venus;
        }
        return .{
            .capabilities = caps,
            .venus_available = venusHostAvailable(),
        };
    }

    fn venusHostAvailable() bool {
        if (comptime !build_options.gpu_venus) return false;
        if (std.c.getenv("RENDER_SERVER_EXEC_PATH")) |env_path| {
            return std.c.access(env_path, 1) == 0;
        }
        var buf: [512]u8 = undefined;
        const path = std.mem.printSentinel(
            &buf,
            "{s}/libexec/virgl_render_server",
            .{build_options.virgl_prefix},
            0,
        ) catch return false;
        return std.c.access(path.ptr, 1) == 0;
    }
};

/// VM configuration (C API struct - pointers are temporary).
pub const VMConfig = extern struct {
    memory_bytes: u64 = config_policy.memory_bytes_default,
    vcpu_count: u8 = config_policy.vcpu_count_default,
    /// UEFI firmware path (e.g., QEMU_EFI.fd). If set, boots via firmware.
    firmware_path: ?[*:0]const u8 = null,
    /// UEFI variables file path. Created if doesn't exist.
    vars_path: ?[*:0]const u8 = null,
    kernel_path: ?[*:0]const u8 = null,
    initrd_path: ?[*:0]const u8 = null,
    cmdline: ?[*:0]const u8 = null,
    disk_path: ?[*:0]const u8 = null,
    disk_read_only: bool = false,
    /// Secondary disk path (typically ISO for installation).
    disk2_path: ?[*:0]const u8 = null,
    /// Whether secondary disk is read-only (default: true for ISO).
    disk2_read_only: bool = true,
    /// Enable virtio-net with host-side NAT (DHCP/DNS/TCP/UDP).
    enable_net: bool = false,
    network_shared: bool = false,
    network_mac: [6]u8 = .{ 2, 0, 0, 0, 0, 1 },
    /// Attach the host-backed macOS Touch ID authentication device.
    enable_touch_id: bool = false,
    /// Host directory exported through virtio-9p with mount tag "host".
    shared_dir: ?[*:0]const u8 = null,
    /// Initial guest display size in pixels (0 = machine default).
    display_width: u32 = config_policy.display_width_default,
    display_height: u32 = config_policy.display_height_default,
    /// Host graphics-memory budget for 2D resources and the Venus window.
    gpu_memory_bytes: u64 = config_policy.gpu_memory_bytes_default,
    /// Enable 3D acceleration on the GUI's virtio-gpu (virgl capset, and the
    /// venus capset when built with -Dgpu-venus). Off by default: a 2D-only
    /// scanout is the safe path, and 3D needs the venus host stack present.
    enable_gpu3d: bool = false,
    port_forwards: [8]@import("../net/mininat.zig").Forward = @splat(.{
        .host_port = 0,
        .guest_port = 0,
    }),
    port_forward_count: u8 = 0,
    enable_snd: bool = false,
    share_read_only: bool = false,
    /// UEFI linear framebuffer instead of a PCI virtio-gpu (Windows guests).
    enable_ramfb: bool = false,
    /// Disks as NVMe controllers instead of virtio-blk (Windows guests).
    storage_nvme: bool = false,
    enable_usb: bool = false,
    disk2_optical: bool = false,
    /// Additional read-only USB optical media (port 4); requires enable_usb.
    disk3_optical_path: ?[*:0]const u8 = null,
    /// Additional read-only USB optical media (port 5); requires enable_usb.
    disk4_optical_path: ?[*:0]const u8 = null,

    /// Validate configuration for sanity.
    pub fn validate(self: VMConfig) bool {
        if ((self.disk2_optical or
            optionalString(self.disk3_optical_path) != null or
            optionalString(self.disk4_optical_path) != null) and !self.enable_usb) return false;
        if (self.enable_usb and (optionalString(self.firmware_path) == null or
            optionalString(self.kernel_path) != null)) return false;
        assert(config_policy.memory_bytes_default > 0);
        assert(config_policy.vcpu_count_default > 0);
        config_policy.validate(.{
            .memory_bytes = self.memory_bytes,
            .vcpu_count = self.vcpu_count,
            .display_width = self.display_width,
            .display_height = self.display_height,
            .gpu_memory_bytes = self.gpu_memory_bytes,
            .disk_path = optionalString(self.disk_path),
            .disk_read_only = self.disk_read_only,
            .disk2_path = optionalString(self.disk2_path),
            .disk2_read_only = self.disk2_read_only,
        }) catch return false;
        if (self.network_shared and
            (self.network_mac[0] & 3 != 2 or self.port_forward_count != 0)) return false;
        if (self.port_forward_count > self.port_forwards.len) return false;
        if (self.port_forward_count != 0 and !self.enable_net) return false;
        const forwards = self.port_forwards[0..self.port_forward_count];
        for (forwards, 0..) |forward, index| {
            if (forward.guest_port == 0) return false;
            if (forward.host_port < 1024 and
                !(forward.automatic and forward.host_port == 0)) return false;
            if (forward.automatic) continue;
            for (forwards[0..index]) |previous| {
                if (!previous.automatic and previous.host_port == forward.host_port) return false;
            }
        }
        if (optionalString(self.shared_dir)) |path| {
            if (!std.fs.path.isAbsolute(path)) return false;
        }
        return true;
    }

    fn optionalString(ptr: ?[*:0]const u8) ?[]const u8 {
        assert(@sizeOf(?[*:0]const u8) == @sizeOf(?*const anyopaque));
        assert(@sizeOf(u8) == 1);
        const value = ptr orelse return null;
        const slice = std.mem.span(value);
        return if (slice.len == 0) null else slice;
    }

    /// Create owned copy of all string fields.
    pub fn dupe(self: VMConfig, alloc: Allocator) Allocator.Error!OwnedVMConfig {
        const total = try self.stringStorageBytes();
        const storage: []u8 = if (total > 0) try alloc.alloc(u8, total) else @constCast(&.{});
        return self.copyOwned(storage);
    }

    fn ownedStrings(self: VMConfig) [10]?[]const u8 {
        assert(@sizeOf(@TypeOf(self.firmware_path)) == @sizeOf(?*const anyopaque));
        assert(@sizeOf(@TypeOf(self.disk2_path)) == @sizeOf(?*const anyopaque));
        return .{
            optionalString(self.firmware_path),
            optionalString(self.vars_path),
            optionalString(self.kernel_path),
            optionalString(self.initrd_path),
            optionalString(self.cmdline),
            optionalString(self.disk_path),
            optionalString(self.disk2_path),
            optionalString(self.shared_dir),
            optionalString(self.disk3_optical_path),
            optionalString(self.disk4_optical_path),
        };
    }

    fn stringStorageBytes(self: VMConfig) Allocator.Error!usize {
        const strings = self.ownedStrings();
        var total: usize = 0;
        var string_count: usize = 0;
        for (strings) |string| {
            if (string) |value| {
                total = std.math.add(usize, total, value.len) catch return error.OutOfMemory;
                string_count += 1;
            }
        }
        assert(string_count <= strings.len);
        assert((total == 0) == (string_count == 0));
        return total;
    }

    fn copyOwned(self: VMConfig, storage: []u8) OwnedVMConfig {
        const strings = self.ownedStrings();
        var expected: usize = 0;
        for (strings) |string| {
            if (string) |value| {
                expected += value.len;
            }
        }
        assert(storage.len == expected);
        assert(strings.len == 10);

        var owned_strings: [strings.len]?[]const u8 = @splat(null);
        var offset: usize = 0;
        for (strings, 0..) |string, index| {
            const value = string orelse continue;
            @memcpy(storage[offset..][0..value.len], value);
            owned_strings[index] = storage[offset..][0..value.len];
            offset += value.len;
        }
        assert(offset == storage.len);

        return OwnedVMConfig{
            .memory_bytes = self.memory_bytes,
            .vcpu_count = self.vcpu_count,
            .string_storage = storage,
            .firmware_path = owned_strings[0],
            .vars_path = owned_strings[1],
            .kernel_path = owned_strings[2],
            .initrd_path = owned_strings[3],
            .cmdline = owned_strings[4],
            .disk_path = owned_strings[5],
            .disk_read_only = self.disk_read_only,
            .disk2_path = owned_strings[6],
            .disk2_read_only = self.disk2_read_only,
            .enable_net = self.enable_net,
            .network_shared = self.network_shared,
            .network_mac = self.network_mac,
            .enable_touch_id = self.enable_touch_id,
            .shared_dir = owned_strings[7],
            .display_width = self.display_width,
            .display_height = self.display_height,
            .gpu_memory_bytes = self.gpu_memory_bytes,
            .enable_gpu3d = self.enable_gpu3d,
            .port_forwards = self.port_forwards,
            .port_forward_count = self.port_forward_count,
            .enable_snd = self.enable_snd,
            .share_read_only = self.share_read_only,
            .enable_ramfb = self.enable_ramfb,
            .storage_nvme = self.storage_nvme,
            .enable_usb = self.enable_usb,
            .disk2_optical = self.disk2_optical,
            .disk3_optical_path = owned_strings[8],
            .disk4_optical_path = owned_strings[9],
        };
    }
};

/// Owned VM configuration (strings are allocated, must be freed).
pub const OwnedVMConfig = struct {
    memory_bytes: u64,
    vcpu_count: u8,
    string_storage: []u8 = &.{},
    firmware_path: ?[]const u8 = null,
    vars_path: ?[]const u8 = null,
    kernel_path: ?[]const u8 = null,
    initrd_path: ?[]const u8 = null,
    cmdline: ?[]const u8 = null,
    disk_path: ?[]const u8 = null,
    disk_read_only: bool = false,
    disk2_path: ?[]const u8 = null,
    disk2_read_only: bool = true,
    enable_net: bool = false,
    network_shared: bool = false,
    network_mac: [6]u8 = .{ 2, 0, 0, 0, 0, 1 },
    enable_touch_id: bool = false,
    shared_dir: ?[]const u8 = null,
    display_width: u32 = 0,
    display_height: u32 = 0,
    gpu_memory_bytes: u64 = config_policy.gpu_memory_bytes_default,
    enable_gpu3d: bool = false,
    port_forwards: [8]@import("../net/mininat.zig").Forward = @splat(.{
        .host_port = 0,
        .guest_port = 0,
    }),
    port_forward_count: u8 = 0,
    enable_snd: bool = false,
    share_read_only: bool = false,
    enable_ramfb: bool = false,
    storage_nvme: bool = false,
    enable_usb: bool = false,
    disk2_optical: bool = false,
    disk3_optical_path: ?[]const u8 = null,
    disk4_optical_path: ?[]const u8 = null,

    pub fn deinit(self: *OwnedVMConfig, alloc: Allocator) void {
        if (self.string_storage.len > 0) alloc.free(self.string_storage);
        self.* = .{ .memory_bytes = 0, .vcpu_count = 0 };
    }
};

/// Keyboard event from Swift.
pub const KeyEvent = extern struct {
    keycode: u32,
    modifiers: u32,
    pressed: bool,
};

/// Mouse button enumeration.
pub const MouseButton = enum(c_int) {
    left = 0,
    right = 1,
    middle = 2,

    /// Decode an untrusted C enum value without trapping.
    pub fn fromInt(value: c_int) ?MouseButton {
        return std.enums.fromInt(MouseButton, value);
    }
};

/// Content scale for HiDPI displays.
pub const ContentScale = extern struct {
    x: f64 = 1.0,
    y: f64 = 1.0,
};

/// Return whether a C-provided scale is safe for coordinate conversion.
pub fn contentScaleValid(x: f64, y: f64) bool {
    return std.math.isFinite(x) and std.math.isFinite(y) and x > 0.0 and y > 0.0;
}

/// Application instance.
/// Manages VMs and coordinates with Swift runtime via callbacks.
pub const App = struct {
    alloc: Allocator,
    runtime: RuntimeConfig,
    vms_head: ?*VM,
    vm_count: usize,
    debug_allocator: if (builtin.mode == .debug) std.heap.DebugAllocator(.{}) else void,

    pub const CreateError = Allocator.Error;

    pub fn create(runtime: *const RuntimeConfig) CreateError!*App {
        // Pre-condition: runtime must be valid pointer (guaranteed by caller)
        const app_alloc = std.heap.c_allocator;

        log.debug("creating app instance", .{});

        const app = try app_alloc.create(App);
        errdefer app_alloc.destroy(app);

        app.* = .{
            .alloc = undefined,
            .runtime = runtime.*,
            .vms_head = null,
            .vm_count = 0,
            .debug_allocator = if (builtin.mode == .debug) .init else {},
        };
        app.alloc = if (builtin.mode == .debug)
            app.debug_allocator.allocator()
        else
            std.heap.c_allocator;

        // Post-condition: app is initialized
        assert(app.vms_head == null);
        assert(app.vm_count == 0);

        log.info("app created successfully", .{});
        return app;
    }

    pub fn destroy(self: *App) void {
        // Pre-condition: self is valid
        assert(self.vm_count <= 1024); // Sanity bound

        log.debug("destroying app with {} VMs", .{self.vm_count});

        // Disable platform callbacks before tearing down VMs so console flushes
        // or stop notifications never re-enter a deallocating host object.
        self.runtime = .{};

        while (self.vms_head) |vm| vm.destroy();
        assert(self.vm_count == 0);
        if (builtin.mode == .debug) _ = self.debug_allocator.deinit();
        std.heap.c_allocator.destroy(self);

        log.info("app destroyed", .{});
    }

    /// Process pending events from all VMs.
    /// Called from Swift main thread periodically.
    pub fn tick(self: *App) void {
        var vm = self.vms_head;
        while (vm) |current| {
            const next = current.app_next;
            current.tick();
            vm = next;
        }
    }

    pub fn createVM(self: *App, cfg: *const VMConfig) !*VM {
        // Pre-condition: config is valid
        assert(cfg.validate());

        log.debug("creating VM: {}MB RAM, {} vCPUs", .{
            cfg.memory_bytes / (1024 * 1024),
            cfg.vcpu_count,
        });

        const vm = try VM.create(self, cfg);

        vm.app_next = self.vms_head;
        if (self.vms_head) |head| head.app_prev = vm;
        self.vms_head = vm;
        self.vm_count += 1;

        // Post-condition: VM added to list
        assert(self.vms_head == vm);
        assert(self.vm_count > 0);

        log.info("VM created (total: {})", .{self.vm_count});
        return vm;
    }

    /// Remove VM from app's list (called by VM.destroy).
    fn removeVM(self: *App, vm: *VM) void {
        assert(vm.app == self);
        assert(self.vm_count > 0);
        if (vm.app_prev) |previous| {
            previous.app_next = vm.app_next;
        } else {
            assert(self.vms_head == vm);
            self.vms_head = vm.app_next;
        }
        if (vm.app_next) |next| next.app_prev = vm.app_prev;
        vm.app_prev = null;
        vm.app_next = null;
        self.vm_count -= 1;
    }

    // -------------------------------------------------------------------------
    // Swift Callbacks
    // -------------------------------------------------------------------------

    /// Wake Swift main thread.
    pub fn wakeup(self: *App) void {
        if (self.runtime.wakeup) |cb| {
            cb(self.runtime.userdata);
        }
    }

    /// Request window title change.
    pub fn setTitle(self: *App, title: [*:0]const u8) void {
        if (self.runtime.set_title) |cb| {
            cb(self.runtime.userdata, title);
        }
    }

    /// Request window close.
    pub fn requestClose(self: *App) void {
        if (self.runtime.request_close) |cb| {
            cb(self.runtime.userdata);
        }
    }

    /// Notify Swift that a GPU frame is ready.
    pub fn notifyFrameReady(self: *App) void {
        if (self.runtime.gpu_frame_ready) |cb| {
            cb(self.runtime.userdata);
        }
    }

    /// Send console output to Swift.
    pub fn sendConsoleOutput(self: *App, vm: *VM, data: []const u8) void {
        if (self.runtime.console_output) |cb| {
            cb(self.runtime.userdata, vm, data.ptr, data.len);
        }
    }

    /// Notify Swift when a VM changes state or fails asynchronously.
    pub fn notifyVMStateChanged(
        self: *App,
        vm: *VM,
        state: VMStateCode,
        error_message: ?[*:0]const u8,
    ) void {
        if (self.runtime.vm_state_changed) |cb| {
            cb(self.runtime.userdata, vm, @backingInt(state), error_message);
        }
    }

    /// Return true when another Hypervisor VM in this process is already active.
    pub fn hasActiveHypervisorVM(self: *const App, excluding: ?*const VM) bool {
        var current = self.vms_head;
        while (current) |vm| {
            if (vm != excluding and vm.state != .stopped) {
                return true;
            }
            current = vm.app_next;
        }
        return false;
    }
};

/// Bounded ring buffer coalescing guest console output bytes (e.g. 1-byte
/// PL011 UART writes) before crossing the C ABI boundary. Never blocks the
/// vCPU thread: if full, the oldest unread bytes are dropped.
pub const ConsoleOutputBuffer = struct {
    pub const capacity: usize = 64 * 1024;
    const drain_chunk_bytes: usize = 8 * 1024;

    storage: [capacity]u8 = undefined,
    head: usize = 0,
    count: usize = 0,
    mutex: std.Io.Mutex = .init,
    flush_scheduled: bool = false,

    comptime {
        assert(std.math.isPowerOfTwo(capacity));
    }

    pub fn reset(self: *ConsoleOutputBuffer) void {
        self.head = 0;
        self.count = 0;
        self.mutex = .init;
        self.flush_scheduled = false;
    }

    pub const PushAction = enum {
        none,
        schedule_wakeup,
        flush_now,
    };

    /// Append guest console bytes without blocking. Returns whether the caller
    /// should trigger a coalesced wakeup or flush immediately.
    pub fn push(
        self: *ConsoleOutputBuffer,
        data: []const u8,
        has_wakeup: bool,
    ) PushAction {
        if (data.len == 0) return .none;
        const io = global.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const slice = if (data.len >= capacity)
            data[data.len - capacity ..]
        else
            data;
        if (slice.len == capacity) {
            @memcpy(self.storage[0..capacity], slice);
            self.head = 0;
            self.count = capacity;
        } else {
            const free_space = capacity - self.count;
            if (slice.len > free_space) {
                const drop = slice.len - free_space;
                self.head = (self.head + drop) & (capacity - 1);
                self.count -= drop;
            }
            const tail = (self.head + self.count) & (capacity - 1);
            const first_len = @min(slice.len, capacity - tail);
            @memcpy(self.storage[tail..][0..first_len], slice[0..first_len]);
            @memcpy(self.storage[0 .. slice.len - first_len], slice[first_len..]);
            self.count += slice.len;
        }

        if (has_wakeup) {
            if (!self.flush_scheduled) {
                self.flush_scheduled = true;
                return .schedule_wakeup;
            }
            return .none;
        }

        // Without a host wakeup callback, no timer or tick loop exists to drain
        // buffered bytes later, so flush immediately to avoid stranding prompts.
        return .flush_now;
    }

    /// Pop up to `dst.len` bytes from the ring buffer. Callers own clearing or
    /// rescheduling `flush_scheduled` under `mutex` once draining completes.
    pub fn popChunk(self: *ConsoleOutputBuffer, dst: []u8) []const u8 {
        const io = global.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (self.count == 0) return dst[0..0];
        const n = @min(dst.len, self.count);
        const first_len = @min(n, capacity - self.head);
        @memcpy(dst[0..first_len], self.storage[self.head..][0..first_len]);
        @memcpy(dst[first_len..n], self.storage[0 .. n - first_len]);
        self.head = (self.head + n) & (capacity - 1);
        self.count -= n;
        if (self.count == 0) self.head = 0;
        return dst[0..n];
    }
};

/// Virtual machine instance.
pub const VM = struct {
    alloc: Allocator,
    app: *App,
    app_prev: ?*VM,
    app_next: ?*VM,
    config: OwnedVMConfig,
    state: State,
    surfaces_head: ?*Surface,
    surface_count: usize,
    surfaces_mutex: std.Io.Mutex = .init,
    console_session: console.Session,
    console_flush_mutex: std.Io.Mutex = .init,
    console_out: ConsoleOutputBuffer = undefined,

    /// The actual machine (hypervisor + devices).
    hw_machine: ?*machine.Machine = null,
    restore_path: ?[]u8 = null,

    /// Thread running the synchronous vCPU loop.
    vcpu_thread: ?std.Thread = null,

    /// Stop spans the UI thread (request) and a worker thread (join/deinit).
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    stop_mutex: std.Io.Mutex = .init,
    last_error_buf: [256]u8 = @splat(0),

    pub const State = enum {
        stopped,
        running,
        paused,
        stopping,
    };

    pub fn stateCode(self: *const VM) VMStateCode {
        return switch (self.state) {
            .stopped => .stopped,
            .running => .running,
            .paused => .paused,
            .stopping => .stopping,
        };
    }

    pub const CreateError = Allocator.Error;

    pub fn create(app: *App, cfg: *const VMConfig) CreateError!*VM {
        // Pre-condition: app is valid
        assert(cfg.validate());

        const string_storage_bytes = try cfg.stringStorageBytes();
        const allocation_bytes = std.math.add(usize, @sizeOf(VM), string_storage_bytes) catch
            return error.OutOfMemory;
        const allocation = try app.alloc.alignedAlloc(u8, .of(VM), allocation_bytes);
        errdefer app.alloc.free(allocation);
        const vm: *VM = @ptrCast(allocation.ptr);
        const string_storage = allocation[@sizeOf(VM)..];
        const owned_config = cfg.copyOwned(string_storage);

        vm.* = .{
            .alloc = app.alloc,
            .app = app,
            .app_prev = null,
            .app_next = null,
            .config = owned_config,
            .state = .stopped,
            .surfaces_head = null,
            .surface_count = 0,
            .surfaces_mutex = .init,
            .console_session = .init(),
            .console_flush_mutex = .init,
            .console_out = undefined,
        };
        vm.console_out.reset();
        vm.console_session.setOutput(callback_binding.Handler1(
            VM,
            []const u8,
            void,
            forwardConsoleOutput,
        ).bind(vm));

        // Post-condition: VM starts stopped with no surfaces
        assert(vm.state == .stopped);
        assert(vm.surfaces_head == null);
        assert(vm.surface_count == 0);

        return vm;
    }

    pub fn destroy(self: *VM) void {
        // Pre-condition: reasonable surface count
        assert(self.surface_count <= 16);

        // Destroy surfaces first: their renderer threads read the GPU
        // scanout owned by the machine.
        while (self.popFirstSurface()) |surface| surface.destroy();
        assert(self.surface_count == 0);

        // Then stop and destroy the machine (joins the vCPU thread)
        self.stop();
        self.flushConsoleOutput();

        const allocation_bytes = @sizeOf(VM) + self.config.string_storage.len;

        // Reset the config: its string storage is the VM allocation tail.
        self.config = .{ .memory_bytes = 0, .vcpu_count = 0 };

        // Remove from app's VM list
        self.app.removeVM(self);

        const allocation_ptr: [*]align(@alignOf(VM)) u8 = @ptrCast(self);
        self.alloc.free(allocation_ptr[0..allocation_bytes]);
    }

    pub fn tick(self: *VM) void {
        self.flushConsoleOutput();
    }

    /// Drain buffered console output bytes and forward them in chunks across
    /// the C ABI. Serialized by `console_flush_mutex` to guarantee strict FIFO
    /// byte ordering while never holding `console_out.mutex` across callbacks.
    pub fn flushConsoleOutput(self: *VM) void {
        const io = global.io();
        self.console_flush_mutex.lockUncancelable(io);
        defer self.console_flush_mutex.unlock(io);

        var scratch: [ConsoleOutputBuffer.drain_chunk_bytes]u8 = undefined;
        var chunks: usize = 0;
        const max_chunks = ConsoleOutputBuffer.capacity / scratch.len + 1;
        while (chunks < max_chunks) : (chunks += 1) {
            const chunk = self.console_out.popChunk(&scratch);
            if (chunk.len == 0) break;
            self.app.sendConsoleOutput(self, chunk);
        }

        // If continuous guest output left bytes buffered past `max_chunks`,
        // schedule a follow-up wakeup so draining never stalls permanently.
        var need_follow_up = false;
        self.console_out.mutex.lockUncancelable(io);
        if (self.console_out.count > 0) {
            if (self.app.runtime.wakeup != null) {
                self.console_out.flush_scheduled = true;
                need_follow_up = true;
            }
        } else {
            self.console_out.flush_scheduled = false;
        }
        self.console_out.mutex.unlock(io);
        if (need_follow_up) self.app.wakeup();
    }

    fn popFirstSurface(self: *VM) ?*Surface {
        const io = global.io();
        self.surfaces_mutex.lockUncancelable(io);
        defer self.surfaces_mutex.unlock(io);
        return self.surfaces_head;
    }

    fn snapshotSurfaces(self: *VM, buffer: *[16]*Surface) []*Surface {
        const io = global.io();
        self.surfaces_mutex.lockUncancelable(io);
        defer self.surfaces_mutex.unlock(io);
        var count: usize = 0;
        var current = self.surfaces_head;
        while (current) |surface| {
            if (count == buffer.len) break;
            buffer[count] = surface;
            count += 1;
            current = surface.vm_next;
        }
        return buffer[0..count];
    }

    pub fn start(self: *VM) !void {
        // Pre-condition: must be stopped or paused to start
        if (self.state != .stopped and self.state != .paused) {
            return error.InvalidState;
        }
        // macOS Hypervisor.framework permits only one active VM per process.
        if (comptime builtin.os.tag == .macos) {
            if (self.app.hasActiveHypervisorVM(self)) {
                return error.HypervisorBusy;
            }
        }

        // Create and start the machine
        if (self.hw_machine == null) {
            log.info("creating hardware machine", .{});

            // Convert OwnedVMConfig to MachineConfig (owned slices are used directly)
            if (self.config.firmware_path) |fw| {
                log.info("firmware_path from config: {s}", .{fw});
            } else {
                log.info("firmware_path is null", .{});
            }

            const machine_config = machine.MachineConfig{
                .restore_path = self.restore_path,
                .ram_size = self.config.memory_bytes,
                .vcpu_count = self.config.vcpu_count,
                .firmware_path = self.config.firmware_path,
                .vars_path = self.config.vars_path,
                .kernel_path = self.config.kernel_path,
                .initrd_path = self.config.initrd_path,
                .disk_path = self.config.disk_path,
                .disk_read_only = self.config.disk_read_only,
                .disk2_path = self.config.disk2_path,
                .disk2_read_only = self.config.disk2_read_only,
                .cmdline = self.config.cmdline orelse "console=hvc0 earlycon=pl011,0x09000000",
                // GUI VMs always get a display device; 3D (virgl/venus) is
                // opt-in via the config so a plain 2D scanout stays the default.
                .enable_gpu = true,
                .enable_virgl = self.config.enable_gpu3d,
                .enable_net = self.config.enable_net,
                .network_shared = self.config.network_shared,
                .network_mac = self.config.network_mac,
                .forwards = self.config.port_forwards[0..self.config.port_forward_count],
                .enable_touch_id = self.config.enable_touch_id,
                .shared_dir = self.config.shared_dir,
                .enable_snd = self.config.enable_snd,
                .share_read_only = self.config.share_read_only,
                .enable_ramfb = self.config.enable_ramfb,
                .storage_nvme = self.config.storage_nvme,
                .enable_usb = self.config.enable_usb,
                .disk2_optical = self.config.disk2_optical,
                .disk3_optical_path = self.config.disk3_optical_path,
                .disk4_optical_path = self.config.disk4_optical_path,
                .display_width = if (self.config.display_width != 0)
                    self.config.display_width
                else
                    1280,
                .display_height = if (self.config.display_height != 0)
                    self.config.display_height
                else
                    800,
                .gpu_memory_bytes = if (self.config.gpu_memory_bytes != 0)
                    self.config.gpu_memory_bytes
                else
                    config_policy.gpu_memory_bytes_default,
            };

            self.hw_machine = machine.Machine.init(self.alloc, machine_config) catch |err| {
                log.err("failed to create machine: {}", .{err});
                return error.MachineCreationFailed;
            };

            const hw = self.hw_machine.?;
            hw.setConsoleOutput(consoleOutputCallback, self);
            hw.setFrameCallback(frameReadyCallback, self);
            self.console_session.attach(.{
                .write = callback_binding.Handler1(
                    machine.Machine,
                    []const u8,
                    void,
                    machine.Machine.injectConsoleInput,
                ).bind(hw),
                .resize = callback_binding.Handler1(
                    machine.Machine,
                    console.Size,
                    void,
                    machine.Machine.resizeConsole,
                ).bind(hw),
            });

            // Bridge the X11 and Wayland guest channels to the app's system
            // clipboard callbacks (NSPasteboard on the Swift side).
            self.hw_machine.?.setClipboardHandlers(
                guestClipboardCallback,
                requestHostClipboardCallback,
                self,
            );
            if (self.config.enable_touch_id) {
                self.hw_machine.?.setAuthenticationHandlers(
                    authenticationRequestCallback,
                    authenticationCancelCallback,
                    self,
                );
            }
        }

        // Run the same vCPU loop as the CLI on a dedicated thread.
        self.hw_machine.?.prepareStart();
        self.vcpu_thread = std.Thread.spawn(.{}, vcpuThreadMain, .{self}) catch |err| {
            log.warn("failed to spawn vCPU thread: {}", .{err});
            self.console_session.detach();
            self.hw_machine.?.deinit();
            self.hw_machine = null;
            return error.MachineStartFailed;
        };

        self.state = .running;

        // Restart any surfaces that remained attached across a VM stop/start.
        var attached: [16]*Surface = undefined;
        for (self.snapshotSurfaces(&attached)) |surface| {
            surface.draw();
        }

        // Post-condition: now running
        assert(self.state == .running);
        log.info("VM started", .{});
    }

    fn vcpuThreadMain(self: *VM) void {
        const hw = self.hw_machine orelse return;
        assert(hw.config.vcpu_count > 0);
        assert(hw.cpu_states.len == hw.config.vcpu_count);
        if (hw.startSyncPrepared()) |_| {
            if (!self.stopping.load(.acquire)) {
                self.flushConsoleOutput();
                self.app.notifyVMStateChanged(self, .stopped, null);
            }
        } else |err| {
            if (err == error.StartCancelled or self.stopping.load(.acquire)) {
                log.debug("VM startup cancelled", .{});
                return;
            }
            log.warn("vCPU loop failed: {}", .{err});
            self.flushConsoleOutput();
            const message = formatMachineError(err, &self.last_error_buf);
            self.app.notifyVMStateChanged(self, .failed, message.ptr);
        }
    }

    pub fn stop(self: *VM) void {
        self.requestStop();
        self.finishStop();
    }

    /// Synchronously quiesce renderers and signal the machine to stop, but
    /// leave the potentially blocking vCPU join to finishStop.
    pub fn requestStop(self: *VM) void {
        assert(self.surface_count <= 16);
        assert(self.vcpu_thread != null or self.hw_machine == null);
        if (self.stopping.swap(true, .acq_rel)) return;
        log.info("stopping VM", .{});

        // Snapshot surfaces without holding surfaces_mutex while joining
        // RenderThread so vCPU frame callbacks holding gpu.scanout_mutex can
        // never invert lock order with RenderThread.
        var attached: [16]*Surface = undefined;
        for (self.snapshotSurfaces(&attached)) |surface| {
            surface.stopRenderer();
        }

        if (self.hw_machine) |hw| {
            hw.stop();
        }
        self.flushConsoleOutput();
        self.state = .stopping;
    }

    /// Join and destroy the stopped machine. Safe to run off the UI thread
    /// after requestStop has quiesced every surface.
    pub fn finishStop(self: *VM) void {
        self.stop_mutex.lockUncancelable(global.io());
        defer self.stop_mutex.unlock(global.io());
        if (!self.stopping.load(.acquire)) return;
        assert(self.state == .stopping);
        assert(self.hw_machine != null or self.vcpu_thread == null);
        if (self.vcpu_thread) |thread| {
            thread.join();
            self.vcpu_thread = null;
        }
        if (self.app.runtime.wakeup != null) {
            const io = global.io();
            self.console_out.mutex.lockUncancelable(io);
            const need_wake = self.console_out.count > 0 and !self.console_out.flush_scheduled;
            if (need_wake) self.console_out.flush_scheduled = true;
            self.console_out.mutex.unlock(io);
            if (need_wake) self.app.wakeup();
        } else {
            self.flushConsoleOutput();
        }
        if (self.hw_machine) |hw| {
            self.console_session.detach();
            for (&self.config.port_forwards, 0..) |*forward, index| {
                const port = hw.forwarded_ports[index].load(.acquire);
                if (forward.automatic and port != 0) forward.host_port = port;
            }
            // Must fully deinit to release hypervisor (only one VM per process).
            hw.deinit();
            self.hw_machine = null;
        }

        if (self.restore_path) |path| self.alloc.free(path);
        self.restore_path = null;
        self.state = .stopped;
        self.stopping.store(false, .release);

        // Post-condition: now stopped
        assert(self.state == .stopped);
    }

    /// Ask the guest to shut down cleanly via qemu-guest-agent. The VM
    /// stops through the normal guest-initiated poweroff path; callers
    /// keep stop() as the force fallback.
    pub fn requestGracefulShutdown(self: *VM) void {
        if (self.hw_machine) |hw| hw.requestGuestShutdown();
    }

    pub fn requestGuestReboot(self: *VM) void {
        if (self.hw_machine) |hw| hw.requestGuestReboot();
    }

    pub fn trimGuestFilesystems(self: *VM) void {
        if (self.hw_machine) |hw| hw.trimGuestFilesystems();
    }

    pub fn syncGuestTime(self: *VM) void {
        if (self.hw_machine) |hw| hw.syncGuestTime();
    }

    pub fn guestManagementReady(self: *const VM) bool {
        if (self.hw_machine) |hw| return hw.guestManagementReady();
        return false;
    }

    /// Revert matching writable disks and launch the captured machine state.
    pub fn restoreSnapshot(self: *VM, directory: []const u8) !void {
        if (self.state != .stopped or self.hw_machine != null) return error.InvalidState;
        if (self.config.enable_usb) return error.Unsupported;
        const snapshot_directory = @import("../machine/snapshot_directory.zig");
        self.restore_path = try snapshot_directory.restore(self.alloc, directory, .{
            .disks = .{
                if (self.config.disk_read_only) null else self.config.disk_path,
                if (self.config.disk2_read_only) null else self.config.disk2_path,
            },
            .block_present = .{ self.config.disk_path != null, self.config.disk2_path != null },
            .ram_bytes = self.config.memory_bytes,
            .vcpu_count = self.config.vcpu_count,
        });
        errdefer {
            self.alloc.free(self.restore_path.?);
            self.restore_path = null;
        }
        try self.start();
    }

    pub fn snapshot(self: *VM, directory: []const u8) !void {
        const hw = self.hw_machine orelse return error.InvalidState;
        try hw.snapshotTo(directory);
    }

    pub fn snapshotQuiesced(self: *VM, dir: []const u8) !void {
        const hw = self.hw_machine orelse return error.InvalidState;
        try hw.snapshotToQuiesced(dir);
    }

    pub fn guestToolsStatus(self: *const VM) machine.GuestToolsStatus {
        if (self.hw_machine) |hw| return hw.guestToolsStatus();
        return .disconnected;
    }

    pub fn guestToolsCapabilities(self: *const VM) u64 {
        if (self.hw_machine) |hw| return hw.guestToolsCapabilities();
        return 0;
    }

    pub fn sendFileToGuest(self: *VM, path: []const u8) !void {
        const hw = self.hw_machine orelse return error.InvalidState;
        try hw.sendFileToGuest(path);
    }

    /// Host clipboard changed: announce to every connected guest backend.
    /// The requesting backend then pulls data through read_clipboard.
    pub fn hostClipboardChanged(self: *VM) void {
        if (self.hw_machine) |hw| hw.hostClipboardGrab();
    }

    /// Guest copied text (vCPU thread): push to the system clipboard.
    fn guestClipboardCallback(text: []const u8, userdata: ?*anyopaque) void {
        const self: *VM = @ptrCast(@alignCast(userdata));
        const cb = self.app.runtime.write_clipboard orelse return;
        assert(clipboard_scratch_bytes > 0);
        assert(text.len < std.math.maxInt(usize));
        var stack_allocator_buffer: [clipboard_scratch_bytes]u8 = undefined;
        var stack_allocator: std.heap.BufferFirstAllocator = .init(&stack_allocator_buffer, self.alloc);
        const temp_alloc = stack_allocator.allocator();
        const c = temp_alloc.dupeSentinel(u8, text, 0) catch return;
        defer temp_alloc.free(c);
        cb(self.app.runtime.userdata, c.ptr);
    }

    /// Guest wants to paste (vCPU thread): pull the system clipboard and
    /// answer through the machine.
    fn requestHostClipboardCallback(userdata: ?*anyopaque) void {
        const self: *VM = @ptrCast(@alignCast(userdata));
        const read_cb = self.app.runtime.read_clipboard orelse return;
        var text: ?[*:0]u8 = null;
        if (!read_cb(self.app.runtime.userdata, &text)) return;
        const t = text orelse return;
        if (self.hw_machine) |hw| hw.sendHostClipboard(std.mem.span(t));
        if (self.app.runtime.free_clipboard) |free_cb| {
            free_cb(self.app.runtime.userdata, t);
        }
    }

    fn authenticationRequestCallback(
        request_id: u64,
        request: agent.native.AuthenticationRequest,
        userdata: ?*anyopaque,
    ) void {
        const self: *VM = @ptrCast(@alignCast(userdata));
        const callback = self.app.runtime.request_authentication orelse {
            self.completeAuthentication(request_id, .unavailable);
            return;
        };
        var principal: [agent.native.authentication_principal_bytes_max + 1]u8 = @splat(0);
        @memcpy(principal[0..request.principal.len], request.principal);
        const terminated = principal[0..request.principal.len :0];
        callback(
            self.app.runtime.userdata,
            self,
            request_id,
            @backingInt(request.operation),
            terminated.ptr,
        );
    }

    fn authenticationCancelCallback(request_id: u64, userdata: ?*anyopaque) void {
        const self: *VM = @ptrCast(@alignCast(userdata));
        const callback = self.app.runtime.cancel_authentication orelse return;
        callback(self.app.runtime.userdata, self, request_id);
    }

    pub fn completeAuthentication(
        self: *VM,
        request_id: u64,
        result: agent.native.AuthenticationResult,
    ) void {
        const hw = self.hw_machine orelse return;
        hw.completeAuthentication(request_id, result);
    }

    pub fn pause(self: *VM) void {
        if (self.state == .running) {
            // Real pause: vCPUs park, all guest state stays intact.
            // (This used to stop() the machine — "resume" was a cold boot.)
            if (self.hw_machine) |hw| hw.pause();
            self.flushConsoleOutput();
            self.state = .paused;
        }
    }

    pub fn unpause(self: *VM) void {
        if (self.state == .paused) {
            if (self.hw_machine) |hw| hw.unpause();
            self.state = .running;
        }
    }

    pub fn writeConsole(self: *VM, data: []const u8) console.Session.WriteError!void {
        try self.console_session.write(data);
    }

    pub fn resizeConsole(self: *VM, size: console.Size) void {
        self.console_session.resize(size);
    }

    fn consoleOutputCallback(data: []const u8, userdata: ?*anyopaque) void {
        const vm: *VM = @ptrCast(@alignCast(userdata orelse return));
        vm.console_session.receive(data);
    }

    fn forwardConsoleOutput(self: *VM, data: []const u8) void {
        if (self.app.runtime.console_output == null) return;
        const has_wakeup = self.app.runtime.wakeup != null;
        switch (self.console_out.push(data, has_wakeup)) {
            .none => {},
            .schedule_wakeup => self.app.wakeup(),
            .flush_now => self.flushConsoleOutput(),
        }
    }

    /// Invoked on the vCPU or ramfb thread whenever virtio-gpu produces a new
    /// frame or cursor update. Directly wakes attached renderer threads on the
    /// Zig side without round-tripping through CVDisplayLink or the main queue.
    fn frameReadyCallback(userdata: ?*anyopaque) void {
        const self: *VM = @ptrCast(@alignCast(userdata orelse return));
        if (self.stopping.load(.acquire)) return;

        const io = global.io();
        self.surfaces_mutex.lockUncancelable(io);
        defer self.surfaces_mutex.unlock(io);

        var current = self.surfaces_head;
        while (current) |surface| {
            if (surface.render.running.load(.acquire)) {
                surface.render.requestFrame();
            }
            current = surface.vm_next;
        }
    }

    pub fn createSurface(
        self: *VM,
        mtl_device: *anyopaque,
        mtl_layer: *anyopaque,
        mtl_queue: *anyopaque,
    ) !*Surface {
        const surface = try Surface.create(self, mtl_device, mtl_layer, mtl_queue);

        const io = global.io();
        self.surfaces_mutex.lockUncancelable(io);
        defer self.surfaces_mutex.unlock(io);

        surface.vm_next = self.surfaces_head;
        if (self.surfaces_head) |head| head.vm_prev = surface;
        self.surfaces_head = surface;
        self.surface_count += 1;

        // Post-condition: surface added
        assert(self.surfaces_head == surface);
        assert(self.surface_count > 0);

        return surface;
    }

    /// Remove surface from VM's list (called by Surface.destroy).
    fn removeSurface(self: *VM, surface: *Surface) void {
        const io = global.io();
        self.surfaces_mutex.lockUncancelable(io);
        defer self.surfaces_mutex.unlock(io);

        assert(surface.vm == self);
        assert(self.surface_count > 0);
        if (surface.vm_prev) |previous| {
            previous.vm_next = surface.vm_next;
        } else {
            assert(self.surfaces_head == surface);
            self.surfaces_head = surface.vm_next;
        }
        if (surface.vm_next) |next| next.vm_prev = surface.vm_prev;
        surface.vm_prev = null;
        surface.vm_next = null;
        self.surface_count -= 1;
    }
};

/// Display surface.
/// Swift owns the NSView + CAMetalLayer. Zig owns all Metal rendering.
pub const Surface = struct {
    alloc: Allocator,
    vm: *VM,
    vm_prev: ?*Surface,
    vm_next: ?*Surface,
    width: u32,
    height: u32,
    content_scale: ContentScale,
    focused: bool,
    render: renderer.Renderer,
    render_started: bool,
    presentation_generation_seen: u64,
    last_mouse_x: i32,
    last_mouse_y: i32,

    pub const CreateError = Allocator.Error || std.Thread.SpawnError;

    pub fn create(
        vm: *VM,
        mtl_device: *anyopaque,
        mtl_layer: *anyopaque,
        mtl_queue: *anyopaque,
    ) CreateError!*Surface {
        const surface = try vm.alloc.create(Surface);
        errdefer vm.alloc.destroy(surface);

        surface.* = .{
            .alloc = vm.alloc,
            .vm = vm,
            .vm_prev = null,
            .vm_next = null,
            .width = 0,
            .height = 0,
            .content_scale = .{},
            .focused = false,
            .render = renderer.Renderer.init(mtl_device, mtl_layer, mtl_queue),
            .render_started = false,
            .presentation_generation_seen = std.math.maxInt(u64),
            .last_mouse_x = -1,
            .last_mouse_y = -1,
        };

        // Feed the renderer from the VM's virtio-gpu scanout.
        surface.render.setScanoutSource(scanoutLock, scanoutUnlock, vm);

        return surface;
    }

    fn scanoutLock(userdata: ?*anyopaque) ?renderer.Thread.Scanout {
        const vm: *VM = @ptrCast(@alignCast(userdata orelse return null));
        const hw = vm.hw_machine orelse return null;
        const gpu = hw.gpu orelse return null;
        const view = gpu.lockScanout() orelse return null;
        return .{
            .data = view.data,
            .width = view.width,
            .height = view.height,
            .src_x = view.src_x,
            .src_y = view.src_y,
            .full_width = view.full_width,
            .full_height = view.full_height,
            .generation = view.generation,
            .surface = view.surface,
            .cursor = if (view.cursor) |c| .{
                .data = c.data,
                .width = c.width,
                .height = c.height,
                .hot_x = c.hot_x,
                .hot_y = c.hot_y,
                .x = c.x,
                .y = c.y,
                .generation = c.generation,
            } else null,
        };
    }

    fn scanoutUnlock(userdata: ?*anyopaque) void {
        const vm: *VM = @ptrCast(@alignCast(userdata orelse return));
        const hw = vm.hw_machine orelse return;
        const gpu = hw.gpu orelse return;
        gpu.unlockScanout();
    }

    pub fn destroy(self: *Surface) void {
        // Unlink from the VM's surface list first so no concurrent frameReadyCallback
        // can observe this surface while its renderer thread is stopping.
        self.vm.removeSurface(self);

        // Stop renderer thread after unlinking (no surfaces_mutex held).
        self.render.deinit();
        self.alloc.destroy(self);
    }

    fn stopRenderer(self: *Surface) void {
        self.render.stop();
        self.render_started = false;
        self.presentation_generation_seen = std.math.maxInt(u64);
        self.last_mouse_x = -1;
        self.last_mouse_y = -1;
    }

    pub fn setSize(self: *Surface, width: u32, height: u32) void {
        // Pre-condition: valid dimensions
        assert(width > 0);
        assert(height > 0);

        self.width = width;
        self.height = height;
        self.last_mouse_x = -1;
        self.last_mouse_y = -1;

        // Notify renderer of size change
        self.render.resize(width, height);

        // Post-condition: size updated
        assert(self.width == width);
        assert(self.height == height);
    }

    /// Request a live guest display resolution change (virtio-gpu display
    /// hotplug). Unlike setSize, this reaches into the guest; the drawable
    /// follows once the guest modesets. Safe to call from any thread.
    pub fn requestDisplaySize(self: *Surface, width: u32, height: u32) void {
        const hw = self.vm.hw_machine orelse return;
        hw.requestDisplayResize(width, height);
    }

    pub fn setContentScale(self: *Surface, x: f64, y: f64) void {
        // Pre-condition: positive scales
        assert(x > 0.0);
        assert(y > 0.0);

        self.content_scale = .{ .x = x, .y = y };
    }

    pub fn setFocus(self: *Surface, focused: bool) void {
        self.focused = focused;
    }

    /// Start the renderer thread.
    /// Called after surface is configured with size.
    pub fn startRenderer(self: *Surface) !void {
        if (self.render_started) return;
        try self.render.start();
        self.render_started = true;
    }

    pub fn draw(self: *Surface) void {
        // Pre-condition: must have valid size to draw
        if (self.width == 0 or self.height == 0) return;
        if (self.vm.stopping.load(.acquire)) return;
        const hw = self.vm.hw_machine orelse return;

        // Start RenderThread before checking hw.gpu: Machine creates hw.gpu
        // asynchronously on vcpu_thread, and frameReadyCallback only wakes
        // already-running renderers. scanoutLock returns null cleanly until
        // hw.gpu exists, so the renderer presents the clear background first.
        const just_started = !self.render_started;
        if (just_started) {
            self.startRenderer() catch return;
        }

        const gpu = hw.gpu orelse {
            if (just_started) self.render.requestFrame();
            return;
        };
        const generation = gpu.presentationGeneration();
        if (generation == self.presentation_generation_seen and !just_started) return;

        // Request frame from renderer thread
        self.presentation_generation_seen = generation;
        self.render.requestFrame();
    }

    pub fn setFpsLimit(self: *Surface, max_fps: u32) void {
        self.render.setFpsLimit(max_fps);
    }

    pub fn currentFps(self: *const Surface) u32 {
        return self.render.currentFps();
    }

    pub fn frameTimeUs(self: *const Surface) u32 {
        return self.render.frameTimeUs();
    }

    /// Copy the active guest scanout into caller-owned tightly-packed RGBA
    /// bytes under `scanout_mutex`. Passing `out_rgba == null` queries the
    /// dimensions without copying pixels.
    pub fn copyScanoutRgba(
        self: *Surface,
        out_rgba: ?[*]u8,
        out_len: usize,
        out_width: *u32,
        out_height: *u32,
    ) bool {
        if (self.vm.stopping.load(.acquire)) return false;
        const hw = self.vm.hw_machine orelse return false;
        const gpu = hw.gpu orelse return false;
        const view = gpu.lockScanout() orelse return false;
        defer gpu.unlockScanout();

        return copyScanoutViewRgba(view, out_rgba, out_len, out_width, out_height);
    }

    fn copyScanoutViewRgba(
        view: anytype,
        out_rgba: ?[*]u8,
        out_len: usize,
        out_width: *u32,
        out_height: *u32,
    ) bool {
        if (view.width == 0 or view.height == 0) return false;
        out_width.* = view.width;
        out_height.* = view.height;
        const dst_ptr = out_rgba orelse return true;

        if (comptime builtin.os.tag == .macos) {
            if (view.surface) |surf| {
                if (IOSurfaceLock(surf, iosurface_lock_read_only, null) != 0) return false;
                defer _ = IOSurfaceUnlock(surf, iosurface_lock_read_only, null);
                const base = IOSurfaceGetBaseAddress(surf) orelse return false;
                const bpr = IOSurfaceGetBytesPerRow(surf);
                const alloc_size = IOSurfaceGetAllocSize(surf);
                return copyBgraRectToRgba(
                    base[0..alloc_size],
                    bpr,
                    view.src_x,
                    view.src_y,
                    view.width,
                    view.height,
                    dst_ptr[0..out_len],
                );
            }
        }

        if (view.data.len > 0) {
            const full_w = if (view.full_width != 0) view.full_width else view.width;
            const src_stride = std.math.mul(usize, @as(usize, full_w), 4) catch return false;
            return copyBgraRectToRgba(
                view.data,
                src_stride,
                view.src_x,
                view.src_y,
                view.width,
                view.height,
                dst_ptr[0..out_len],
            );
        }

        return false;
    }

    // -------------------------------------------------------------------------
    // Input Handling
    // -------------------------------------------------------------------------

    pub fn handleKey(self: *Surface, event: KeyEvent) void {
        const hw = self.vm.hw_machine orelse return;
        const evdev_code = keymap.macosToEvdev(event.keycode);
        if (evdev_code == keymap.UNMAPPED) return;
        hw.injectKey(evdev_code, event.pressed);
    }

    pub fn handleMouseButton(self: *Surface, button: MouseButton, pressed: bool) void {
        const hw = self.vm.hw_machine orelse return;
        const evdev_button: u16 = switch (button) {
            .left => 0x110, // BTN_LEFT
            .right => 0x111, // BTN_RIGHT
            .middle => 0x112, // BTN_MIDDLE
        };
        hw.injectMouseButton(evdev_button, pressed);
    }

    pub fn handleMousePos(self: *Surface, x: f64, y: f64) void {
        const hw = self.vm.hw_machine orelse return;
        if (self.width == 0 or self.height == 0) return;
        if (!std.math.isFinite(x) or !std.math.isFinite(y)) return;

        const abs_x = pointerAxis(x, self.content_scale.x, self.width);
        const abs_y = pointerAxis(y, self.content_scale.y, self.height);
        if (abs_x == self.last_mouse_x and abs_y == self.last_mouse_y) return;
        self.last_mouse_x = abs_x;
        self.last_mouse_y = abs_y;
        hw.injectMousePosition(abs_x, abs_y);
    }

    pub fn handleMouseScroll(self: *Surface, dx: f64, dy: f64) void {
        const delta_x = scrollDelta(dx) orelse return;
        const delta_y = scrollDelta(dy) orelse return;
        if (delta_x == 0 and delta_y == 0) return;
        const hw = self.vm.hw_machine orelse return;
        hw.injectScroll(delta_x, delta_y);
    }

    pub fn handleMouseScrollHiRes(self: *Surface, dx_hi_res: i32, dy_hi_res: i32) void {
        if (dx_hi_res == 0 and dy_hi_res == 0) return;
        const hw = self.vm.hw_machine orelse return;
        hw.injectScrollHiRes(dx_hi_res, dy_hi_res);
    }
};

fn copyBgraRectToRgba(
    src: []const u8,
    src_stride: usize,
    src_x: u32,
    src_y: u32,
    width: u32,
    height: u32,
    dst: []u8,
) bool {
    if (width == 0 or height == 0) return false;
    const row_bytes = std.math.mul(usize, @as(usize, width), 4) catch return false;
    const total_bytes = std.math.mul(usize, row_bytes, @as(usize, height)) catch return false;
    if (dst.len < total_bytes) return false;

    const x_offset = std.math.mul(usize, @as(usize, src_x), 4) catch return false;
    const row_end = std.math.add(usize, x_offset, row_bytes) catch return false;
    if (row_end > src_stride) return false;

    const last_row = std.math.add(usize, @as(usize, src_y), @as(usize, height) - 1) catch
        return false;
    const last_row_off = std.math.mul(usize, last_row, src_stride) catch return false;
    const max_read = std.math.add(usize, last_row_off, row_end) catch return false;
    if (max_read > src.len) return false;

    for (0..height) |row| {
        const src_row_off = (@as(usize, src_y) + row) * src_stride + x_offset;
        const dst_row_off = row * row_bytes;
        const src_row = src[src_row_off..][0..row_bytes];
        const dst_row = dst[dst_row_off..][0..row_bytes];
        var px: usize = 0;
        while (px < row_bytes) : (px += 4) {
            dst_row[px + 0] = src_row[px + 2];
            dst_row[px + 1] = src_row[px + 1];
            dst_row[px + 2] = src_row[px + 0];
            dst_row[px + 3] = 0xFF;
        }
    }
    return true;
}

fn pointerAxis(value: f64, content_scale: f64, surface_pixels: u32) i32 {
    assert(content_scale > 0.0);
    assert(surface_pixels > 0);

    const extent_points = @as(f64, @floatFromInt(surface_pixels)) / content_scale;
    const clamped = @max(0.0, @min(value, extent_points));
    const axis_max = 32767.0;
    return @intFromFloat(clamped * axis_max / extent_points);
}

fn scrollDelta(value: f64) ?i32 {
    if (!std.math.isFinite(value)) return null;
    const min: f64 = @floatFromInt(std.math.minInt(i32));
    const max: f64 = @floatFromInt(std.math.maxInt(i32));
    return @intFromFloat(std.math.clamp(value, min, max));
}

/// Format a machine startup or runtime error into an actionable null-terminated
/// message without heap allocation.
pub fn formatMachineError(err: anyerror, buffer: *[256]u8) [:0]const u8 {
    const text: []const u8 = switch (err) {
        error.Busy => "Only one Bobrvm Hypervisor virtual machine can run at a time on macOS. " ++
            "Stop the other running virtual machine first.",
        error.HelperUnavailable => "Shared networking requires the Bobrvm network helper, " ++
            "which is not installed or running. Install it in Settings or switch to User NAT.",
        error.FileNotFound => "A required virtual disk, ISO, firmware, or kernel file could not be found.",
        error.AccessDenied => "Permission denied while opening a VM disk, firmware, or network resource.",
        error.NoEntitled, error.Denied => "macOS Hypervisor.framework entitlement is missing or denied.",
        error.OutOfMemory, error.NoMemory => "Not enough host memory to start the virtual machine.",
        error.RestoreFailed => "Failed to restore the virtual machine snapshot.",
        error.Unsupported => "The requested virtual machine configuration is not supported on this Mac.",
        else => return std.mem.printSentinel(
            buffer,
            "Virtual machine stopped with error: {s}.",
            .{@errorName(err)},
            0,
        ) catch "Virtual machine stopped unexpectedly.",
    };
    return std.mem.printSentinel(buffer, "{s}", .{text}, 0) catch
        "Virtual machine stopped unexpectedly.";
}

// =============================================================================
// Tests
// =============================================================================

test "App lifecycle" {
    var runtime = RuntimeConfig{};

    const app = try App.create(&runtime);
    defer app.destroy();

    app.tick();
}

test "pointer axis maps view points through backing scale" {
    try std.testing.expectEqual(@as(i32, 0), pointerAxis(-20, 2, 2000));
    try std.testing.expectEqual(@as(i32, 16383), pointerAxis(500, 2, 2000));
    try std.testing.expectEqual(@as(i32, 32767), pointerAxis(1000, 2, 2000));
    try std.testing.expectEqual(@as(i32, 32767), pointerAxis(1200, 2, 2000));
}

test "C input values are decoded without traps" {
    try std.testing.expectEqual(MouseButton.left, MouseButton.fromInt(0).?);
    try std.testing.expectEqual(MouseButton.right, MouseButton.fromInt(1).?);
    try std.testing.expectEqual(MouseButton.middle, MouseButton.fromInt(2).?);
    try std.testing.expectEqual(null, MouseButton.fromInt(-1));
    try std.testing.expectEqual(null, MouseButton.fromInt(3));

    try std.testing.expect(contentScaleValid(1.0, 2.0));
    try std.testing.expect(!contentScaleValid(0.0, 1.0));
    try std.testing.expect(!contentScaleValid(std.math.nan(f64), 1.0));
    try std.testing.expect(!contentScaleValid(1.0, std.math.inf(f64)));

    try std.testing.expectEqual(@as(i32, 1), scrollDelta(1.9).?);
    try std.testing.expectEqual(@as(i32, -1), scrollDelta(-1.9).?);
    try std.testing.expectEqual(std.math.maxInt(i32), scrollDelta(std.math.floatMax(f64)).?);
    try std.testing.expectEqual(std.math.minInt(i32), scrollDelta(-std.math.floatMax(f64)).?);
    try std.testing.expectEqual(null, scrollDelta(std.math.nan(f64)));
}

test "VM lifecycle" {
    // NOTE: This test requires hypervisor entitlements to run.
    // When run without entitlements, VM.start() returns error.Denied.
    // Skip the start/pause/resume/stop tests in CI.
    var runtime = RuntimeConfig{};
    const app = try App.create(&runtime);
    defer app.destroy();

    var cfg = VMConfig{
        .memory_bytes = 1024 * 1024 * 512, // 512MB
        .vcpu_count = 2,
    };

    const vm = try app.createVM(&cfg);
    defer vm.destroy();

    // Try to start - may fail without entitlements
    vm.start() catch |err| {
        if (err == error.MachineStartFailed) {
            // Expected without com.apple.security.hypervisor entitlement
            return;
        }
        return err;
    };

    assert(vm.state == .running);

    vm.pause();
    assert(vm.state == .paused);

    vm.unpause();
    assert(vm.state == .running);

    vm.stop();
    assert(vm.state == .stopped);
}

test "VMConfig validation" {
    const valid = VMConfig{ .memory_bytes = 1024, .vcpu_count = 1 };
    assert(valid.validate());

    const invalid_mem = VMConfig{ .memory_bytes = 0, .vcpu_count = 1 };
    assert(!invalid_mem.validate());

    const invalid_cpu = VMConfig{ .memory_bytes = 1024, .vcpu_count = 0 };
    assert(!invalid_cpu.validate());

    const invalid_share = VMConfig{
        .memory_bytes = 1024,
        .vcpu_count = 1,
        .shared_dir = "relative/path",
    };
    assert(!invalid_share.validate());
}

test "guest clipboard callback forwards text" {
    const Clipboard = struct {
        var calls: usize = 0;
        var length: usize = 0;

        fn write(_: ?*anyopaque, text: [*:0]const u8) callconv(.c) void {
            calls += 1;
            length = std.mem.len(text);
        }
    };
    Clipboard.calls = 0;
    Clipboard.length = 0;

    var runtime = RuntimeConfig{ .write_clipboard = Clipboard.write };
    const app = try App.create(&runtime);
    defer app.destroy();
    const cfg = VMConfig{ .memory_bytes = 1024, .vcpu_count = 1 };
    const vm = try app.createVM(&cfg);
    defer vm.destroy();

    const base_alloc = vm.alloc;
    defer vm.alloc = base_alloc;
    var counted = std.testing.FailingAllocator.init(base_alloc, .{});
    vm.alloc = counted.allocator();
    VM.guestClipboardCallback("clipboard text", vm);

    try std.testing.expectEqual(@as(usize, 0), counted.allocations);
    try std.testing.expectEqual(@as(usize, 0), counted.allocated_bytes);
    try std.testing.expectEqual(@as(usize, 1), Clipboard.calls);
    try std.testing.expectEqual("clipboard text".len, Clipboard.length);

    const large: [clipboard_scratch_bytes]u8 = @splat('x');
    VM.guestClipboardCallback(&large, vm);
    try std.testing.expectEqual(@as(usize, 1), counted.allocations);
    try std.testing.expectEqual(@as(usize, clipboard_scratch_bytes + 1), counted.allocated_bytes);
    try std.testing.expectEqual(@as(usize, 2), Clipboard.calls);
    try std.testing.expectEqual(large.len, Clipboard.length);
}

test "VMConfig owns strings in one allocation" {
    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const alloc = counted.allocator();
    const cfg = VMConfig{
        .memory_bytes = 1024,
        .vcpu_count = 1,
        .firmware_path = "firmware.fd",
        .vars_path = "vars.fd",
        .kernel_path = "kernel",
        .initrd_path = "initrd",
        .cmdline = "console=hvc0",
        .disk_path = "disk.raw",
        .disk2_path = "install.iso",
        .shared_dir = "/Users/example/Shared",
        .enable_snd = true,
        .share_read_only = true,
    };

    var owned = try cfg.dupe(alloc);
    defer owned.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), counted.allocations);
    try std.testing.expectEqualStrings("firmware.fd", owned.firmware_path.?);
    try std.testing.expectEqualStrings("console=hvc0", owned.cmdline.?);
    try std.testing.expectEqualStrings("install.iso", owned.disk2_path.?);
    try std.testing.expectEqualStrings("/Users/example/Shared", owned.shared_dir.?);
    try std.testing.expect(owned.enable_snd);
    try std.testing.expect(owned.share_read_only);
}

test "App VM registry does not allocate" {
    var runtime = RuntimeConfig{};
    const app = try App.create(&runtime);
    defer app.destroy();

    const base_alloc = app.alloc;
    var counted = std.testing.FailingAllocator.init(base_alloc, .{});
    app.alloc = counted.allocator();
    const cfg = VMConfig{ .memory_bytes = 1024, .vcpu_count = 1 };
    const vm = try app.createVM(&cfg);

    try std.testing.expectEqual(@as(usize, 1), counted.allocations);
    vm.destroy();
    app.alloc = base_alloc;
}

test "forwarding validation rejects invalid rules before creating a VM" {
    var config = VMConfig{ .enable_net = true, .port_forward_count = 1 };
    const forward = &config.port_forwards[0];
    forward.* = .{ .host_port = 8080, .guest_port = 0 };
    try std.testing.expect(!config.validate());
    forward.guest_port = 22;
    forward.host_port = 1023;
    try std.testing.expect(!config.validate());
    forward.host_port = 0;
    try std.testing.expect(!config.validate());
    forward.automatic = true;
    try std.testing.expect(config.validate());
    forward.host_port = 22;
    try std.testing.expect(!config.validate());
    forward.host_port = 8080;
    config.port_forward_count = 2;
    config.port_forwards[1] = .{ .host_port = 8080, .guest_port = 80 };
    // An automatic rule can fall back when a manual rule reserves its port.
    try std.testing.expect(config.validate());
    forward.automatic = false;
    try std.testing.expect(!config.validate());
    config.port_forwards[1].host_port = 8081;
    try std.testing.expect(config.validate());
    config.port_forward_count = 9;
    try std.testing.expect(!config.validate());
    config.port_forward_count = 0;
    config.enable_net = false;
    try std.testing.expect(config.validate());
}

test "forwarding configuration is owned and requires networking" {
    var config = VMConfig{};
    config.port_forward_count = 1;
    config.port_forwards[0] = .{ .host_port = 2222, .guest_port = 22, .automatic = true };
    try std.testing.expect(!config.validate());
    config.enable_net = true;
    try std.testing.expect(config.validate());
    var owned = try config.dupe(std.testing.allocator);
    defer owned.deinit(std.testing.allocator);
    config.port_forwards[0].host_port = 9999;
    try std.testing.expectEqual(@as(u8, 1), owned.port_forward_count);
    try std.testing.expectEqual(@as(u16, 2222), owned.port_forwards[0].host_port);
    try std.testing.expect(owned.port_forwards[0].automatic);
    try std.testing.expectEqual(@as(u16, 0), owned.port_forwards[7].guest_port);
}

test "VM object and configuration storage share one allocation" {
    var runtime = RuntimeConfig{};
    const app = try App.create(&runtime);
    defer app.destroy();

    const base_alloc = app.alloc;
    var counted = std.testing.FailingAllocator.init(base_alloc, .{});
    app.alloc = counted.allocator();
    const cfg = VMConfig{
        .memory_bytes = 1024,
        .vcpu_count = 1,
        .firmware_path = "firmware.fd",
        .vars_path = "vars.fd",
        .kernel_path = "kernel",
        .initrd_path = "initrd",
        .cmdline = "console=hvc0",
        .disk_path = "disk.raw",
        .disk2_path = "install.iso",
        .shared_dir = "/Users/example/Shared",
    };
    const string_bytes = "firmware.fd".len + "vars.fd".len + "kernel".len +
        "initrd".len + "console=hvc0".len + "disk.raw".len + "install.iso".len +
        "/Users/example/Shared".len;
    const vm = try app.createVM(&cfg);

    try std.testing.expectEqual(@as(usize, 1), counted.allocations);
    try std.testing.expectEqual(@sizeOf(VM) + string_bytes, counted.allocated_bytes);
    try std.testing.expectEqualStrings("firmware.fd", vm.config.firmware_path.?);
    try std.testing.expectEqualStrings("console=hvc0", vm.config.cmdline.?);
    try std.testing.expectEqualStrings("install.iso", vm.config.disk2_path.?);
    try std.testing.expectEqualStrings("/Users/example/Shared", vm.config.shared_dir.?);
    vm.destroy();
    app.alloc = base_alloc;
}

test "App VM registry unlinks arbitrary entries" {
    var runtime = RuntimeConfig{};
    const app = try App.create(&runtime);
    defer app.destroy();
    const cfg = VMConfig{ .memory_bytes = 1024, .vcpu_count = 1 };

    const first = try app.createVM(&cfg);
    const middle = try app.createVM(&cfg);
    const last = try app.createVM(&cfg);
    try std.testing.expectEqual(@as(usize, 3), app.vm_count);

    middle.destroy();
    try std.testing.expectEqual(@as(usize, 2), app.vm_count);
    try std.testing.expect(last.app_next == first);
    try std.testing.expect(first.app_prev == last);

    first.destroy();
    last.destroy();
    try std.testing.expectEqual(@as(usize, 0), app.vm_count);
    try std.testing.expect(app.vms_head == null);
}

test "VM surface registry does not allocate" {
    var runtime = RuntimeConfig{};
    const app = try App.create(&runtime);
    defer app.destroy();
    const cfg = VMConfig{ .memory_bytes = 1024, .vcpu_count = 1 };
    const vm = try app.createVM(&cfg);

    const base_alloc = vm.alloc;
    var counted = std.testing.FailingAllocator.init(base_alloc, .{});
    vm.alloc = counted.allocator();
    const dummy: *anyopaque = @ptrFromInt(1);
    const surface = try vm.createSurface(dummy, dummy, dummy);

    try std.testing.expectEqual(@as(usize, 1), counted.allocations);
    surface.destroy();
    vm.alloc = base_alloc;
}

test "VM surface registry unlinks arbitrary entries" {
    var runtime = RuntimeConfig{};
    const app = try App.create(&runtime);
    defer app.destroy();
    const cfg = VMConfig{ .memory_bytes = 1024, .vcpu_count = 1 };
    const vm = try app.createVM(&cfg);
    const dummy: *anyopaque = @ptrFromInt(1);

    const first = try vm.createSurface(dummy, dummy, dummy);
    const middle = try vm.createSurface(dummy, dummy, dummy);
    const last = try vm.createSurface(dummy, dummy, dummy);
    try std.testing.expectEqual(@as(usize, 3), vm.surface_count);

    middle.destroy();
    try std.testing.expectEqual(@as(usize, 2), vm.surface_count);
    try std.testing.expect(last.vm_next == first);
    try std.testing.expect(first.vm_prev == last);

    first.destroy();
    last.destroy();
    try std.testing.expectEqual(@as(usize, 0), vm.surface_count);
    try std.testing.expect(vm.surfaces_head == null);
}

test {
    _ = @import("../machine/snapshot_directory.zig");
}

test "USB configuration validates firmware and survives ownership transfer" {
    const testing = std.testing;
    var config: VMConfig = .{ .disk2_optical = true };
    try testing.expect(!config.validate());
    config.enable_usb = true;
    try testing.expect(!config.validate());
    config.firmware_path = "/tmp/firmware.fd";
    try testing.expect(config.validate());

    // Extra USB optical media slots also require enable_usb and survive single-allocation dupe.
    var extra_no_usb: VMConfig = .{
        .firmware_path = "/tmp/firmware.fd",
        .disk3_optical_path = "/tmp/unattended.iso",
    };
    try testing.expect(!extra_no_usb.validate());
    extra_no_usb.disk3_optical_path = null;
    extra_no_usb.disk4_optical_path = "/tmp/virtio-drivers.iso";
    try testing.expect(!extra_no_usb.validate());

    config.disk3_optical_path = "/tmp/unattended.iso";
    config.disk4_optical_path = "/tmp/virtio-drivers.iso";
    try testing.expect(config.validate());
    var owned = try config.dupe(testing.allocator);
    defer owned.deinit(testing.allocator);
    try testing.expect(owned.enable_usb);
    try testing.expect(owned.disk2_optical);
    try testing.expectEqualStrings("/tmp/unattended.iso", owned.disk3_optical_path.?);
    try testing.expectEqualStrings("/tmp/virtio-drivers.iso", owned.disk4_optical_path.?);
}

test "console output coalesces per-byte writes into one wakeup and chunked drain" {
    const Sink = struct {
        var wakeups: usize = 0;
        var callbacks: usize = 0;
        var bytes: [256]u8 = undefined;
        var len: usize = 0;

        fn onWakeup(_: ?*anyopaque) callconv(.c) void {
            wakeups += 1;
        }

        fn onOutput(
            _: ?*anyopaque,
            _: *anyopaque,
            data: [*]const u8,
            count: usize,
        ) callconv(.c) void {
            callbacks += 1;
            const copy_len = @min(count, bytes.len - len);
            @memcpy(bytes[len..][0..copy_len], data[0..copy_len]);
            len += copy_len;
        }
    };
    Sink.wakeups = 0;
    Sink.callbacks = 0;
    Sink.len = 0;

    var runtime = RuntimeConfig{
        .wakeup = Sink.onWakeup,
        .console_output = Sink.onOutput,
    };
    const app = try App.create(&runtime);
    defer app.destroy();
    const cfg = VMConfig{ .memory_bytes = 1024, .vcpu_count = 1 };
    const vm = try app.createVM(&cfg);
    defer vm.destroy();

    const msg = "earlycon pl011 byte-by-byte boot log\n";
    for (msg) |byte| {
        VM.consoleOutputCallback(&[_]u8{byte}, vm);
    }
    try std.testing.expectEqual(@as(usize, 1), Sink.wakeups);
    try std.testing.expectEqual(@as(usize, 0), Sink.callbacks);

    app.tick();
    try std.testing.expectEqual(@as(usize, 1), Sink.callbacks);
    try std.testing.expectEqualStrings(msg, Sink.bytes[0..Sink.len]);

    // After draining, the next write schedules a fresh wakeup.
    VM.consoleOutputCallback("ok", vm);
    try std.testing.expectEqual(@as(usize, 2), Sink.wakeups);
    app.tick();
    try std.testing.expectEqual(@as(usize, 2), Sink.callbacks);
    try std.testing.expectEqualStrings(msg ++ "ok", Sink.bytes[0..Sink.len]);
}

test "console output ring buffer drops oldest bytes without blocking on overflow" {
    var ring: ConsoleOutputBuffer = undefined;
    ring.reset();
    var block: [1024]u8 = undefined;
    for (0..80) |index| {
        @memset(&block, @truncate(index));
        _ = ring.push(&block, true);
    }
    try std.testing.expectEqual(ConsoleOutputBuffer.capacity, ring.count);

    var out: [1024]u8 = undefined;
    const first = ring.popChunk(&out);
    try std.testing.expectEqual(@as(usize, 1024), first.len);
    // 80 KiB pushed into 64 KiB ring -> oldest 16 KiB (blocks 0..15) dropped.
    try std.testing.expectEqual(@as(u8, 16), first[0]);
}

test "console output flushes non-newline prompt immediately when wakeup is null" {
    const Sink = struct {
        var callbacks: usize = 0;
        var bytes: [256]u8 = undefined;
        var len: usize = 0;

        fn onOutput(
            _: ?*anyopaque,
            _: *anyopaque,
            data: [*]const u8,
            count: usize,
        ) callconv(.c) void {
            callbacks += 1;
            const copy_len = @min(count, bytes.len - len);
            @memcpy(bytes[len..][0..copy_len], data[0..copy_len]);
            len += copy_len;
        }
    };
    Sink.callbacks = 0;
    Sink.len = 0;

    var runtime = RuntimeConfig{
        .wakeup = null,
        .console_output = Sink.onOutput,
    };
    const app = try App.create(&runtime);
    defer app.destroy();
    const cfg = VMConfig{ .memory_bytes = 1024, .vcpu_count = 1 };
    const vm = try app.createVM(&cfg);
    defer vm.destroy();

    VM.consoleOutputCallback("boot\n", vm);
    try std.testing.expectEqualStrings("boot\n", Sink.bytes[0..Sink.len]);

    // A non-newline prompt immediately following a newline must not be stranded.
    VM.consoleOutputCallback("login: ", vm);
    try std.testing.expectEqualStrings("boot\nlogin: ", Sink.bytes[0..Sink.len]);
    try std.testing.expectEqual(@as(usize, 2), Sink.callbacks);
}

test "console output drain reschedules wakeup when guest produces >72 KiB continuously" {
    const Sink = struct {
        var wakeups: usize = 0;
        var total_bytes: usize = 0;
        var extra_writes_remaining: usize = 0;

        fn onWakeup(_: ?*anyopaque) callconv(.c) void {
            wakeups += 1;
        }

        fn onOutput(
            _: ?*anyopaque,
            vm_ptr: *anyopaque,
            _: [*]const u8,
            count: usize,
        ) callconv(.c) void {
            total_bytes += count;
            if (extra_writes_remaining > 0) {
                extra_writes_remaining -= 1;
                const vm: *VM = @ptrCast(@alignCast(vm_ptr));
                var more: [8192]u8 = @splat('B');
                VM.consoleOutputCallback(&more, vm);
            }
        }
    };
    Sink.wakeups = 0;
    Sink.total_bytes = 0;
    // Push 10 extra 8 KiB chunks while draining (total 80 KiB + initial 8 KiB = 88 KiB > 72 KiB).
    Sink.extra_writes_remaining = 10;

    var runtime = RuntimeConfig{
        .wakeup = Sink.onWakeup,
        .console_output = Sink.onOutput,
    };
    const app = try App.create(&runtime);
    defer app.destroy();
    const cfg = VMConfig{ .memory_bytes = 1024, .vcpu_count = 1 };
    const vm = try app.createVM(&cfg);
    defer vm.destroy();

    var initial: [8192]u8 = @splat('A');
    VM.consoleOutputCallback(&initial, vm);
    try std.testing.expectEqual(@as(usize, 1), Sink.wakeups);

    // First tick drains max_chunks (9 * 8 KiB = 72 KiB) and must schedule a follow-up wakeup.
    app.tick();
    try std.testing.expectEqual(@as(usize, 72 * 1024), Sink.total_bytes);
    try std.testing.expectEqual(@as(usize, 2), Sink.wakeups);

    // Second tick drains the remaining 16 KiB and clears flush_scheduled.
    app.tick();
    try std.testing.expectEqual(@as(usize, 88 * 1024), Sink.total_bytes);
    try std.testing.expectEqual(@as(usize, 2), Sink.wakeups);

    // Subsequent writes still wake up normally (no deadlock).
    VM.consoleOutputCallback("tail", vm);
    try std.testing.expectEqual(@as(usize, 3), Sink.wakeups);
    app.tick();
    try std.testing.expectEqual(@as(usize, 88 * 1024 + 4), Sink.total_bytes);
}

test "App.destroy fires no callbacks with buffered console output" {
    const Sink = struct {
        var wakeups: usize = 0;
        var callbacks: usize = 0;

        fn onWakeup(_: ?*anyopaque) callconv(.c) void {
            wakeups += 1;
        }

        fn onOutput(
            _: ?*anyopaque,
            _: *anyopaque,
            _: [*]const u8,
            _: usize,
        ) callconv(.c) void {
            callbacks += 1;
        }
    };
    Sink.wakeups = 0;
    Sink.callbacks = 0;

    var runtime = RuntimeConfig{
        .wakeup = Sink.onWakeup,
        .console_output = Sink.onOutput,
    };
    const app = try App.create(&runtime);
    const cfg = VMConfig{ .memory_bytes = 1024, .vcpu_count = 1 };
    const vm = try app.createVM(&cfg);

    VM.consoleOutputCallback("buffered-before-destroy", vm);
    try std.testing.expectEqual(@as(usize, 1), Sink.wakeups);
    try std.testing.expectEqual(@as(usize, 0), Sink.callbacks);

    // Tearing down the App must never re-enter host callbacks on a dying App.
    app.destroy();
    try std.testing.expectEqual(@as(usize, 1), Sink.wakeups);
    try std.testing.expectEqual(@as(usize, 0), Sink.callbacks);
}

test "VM.restoreSnapshot rejects enable_usb without clobbering writable disk" {
    const alloc = std.testing.allocator;
    const io = global.io();
    const snapshot = @import("../machine/snapshot.zig");
    const file_compat = @import("../compat/file.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    const disk_path = try std.fmt.allocPrintSentinel(alloc, "{s}/live.raw", .{root}, 0);
    defer alloc.free(disk_path);
    const firmware_path = try std.fmt.allocPrintSentinel(alloc, "{s}/firmware.fd", .{root}, 0);
    defer alloc.free(firmware_path);

    const live_contents = "CURRENT_LIVE_USER_DATA_MUST_SURVIVE";
    const snap_contents = "OLD_SNAPSHOT_BYTES_CLOBBERED_DISK!!";
    inline for (.{
        .{ "live.raw", live_contents },
        .{ "disk0.raw", snap_contents },
        .{ "firmware.fd", "fw" },
    }) |entry| {
        const f = try tmp.dir.createFile(io, entry[0], .{});
        defer f.close(io);
        try f.writePositionalAll(io, entry[1], 0);
    }

    const meta = try std.fmt.allocPrint(
        alloc,
        "{{\"disks\":[{{\"orig\":\"{s}\",\"copy\":\"disk0.raw\"}}]}}",
        .{disk_path},
    );
    defer alloc.free(meta);
    {
        const f = try tmp.dir.createFile(io, "meta.json", .{});
        defer f.close(io);
        try f.writePositionalAll(io, meta, 0);
    }

    var builder = try snapshot.Builder.init(alloc);
    defer builder.deinit();
    const cpu = snapshot.VcpuState{};
    try builder.section("vcpu0", std.mem.asBytes(&cpu));
    try builder.section("blk1", "");
    try builder.section("gpu", "");
    const state_bytes = try builder.finish();
    defer alloc.free(state_bytes);
    {
        const f = try tmp.dir.createFile(io, "state.img", .{});
        defer f.close(io);
        var header: [28]u8 = undefined;
        @memcpy(header[0..8], "BBRVSUSP");
        std.mem.writeInt(u32, header[8..12], 1, .little);
        std.mem.writeInt(u64, header[12..20], state_bytes.len, .little);
        std.mem.writeInt(u64, header[20..28], 4096, .little);
        try f.writePositionalAll(io, &header, 0);
        try f.writePositionalAll(io, state_bytes, 28);
        try std.testing.expectEqual(
            @as(c_int, 0),
            std.c.ftruncate(f.handle, @intCast(28 + state_bytes.len + 4096)),
        );
    }

    var runtime = RuntimeConfig{};
    const app = try App.create(&runtime);
    defer app.destroy();
    const cfg = VMConfig{
        .memory_bytes = 4096,
        .vcpu_count = 1,
        .firmware_path = firmware_path.ptr,
        .disk_path = disk_path.ptr,
        .enable_usb = true,
    };
    const vm = try app.createVM(&cfg);

    try std.testing.expectError(error.Unsupported, vm.restoreSnapshot(root));
    try std.testing.expect(vm.restore_path == null);

    const disk_file = try tmp.dir.openFile(io, "live.raw", .{});
    defer disk_file.close(io);
    const actual = try file_compat.readToEndAlloc(disk_file, alloc, 128);
    defer alloc.free(actual);
    try std.testing.expectEqualStrings(live_contents, actual);
}

test "copyBgraRectToRgba swizzles sub-rect BGRA pixels to opaque RGBA" {
    // 4x3 BGRA source; extract 2x2 sub-rect at (1, 1).
    var src: [4 * 3 * 4]u8 = @splat(0);
    // Pixel (1, 1): B=0x11, G=0x22, R=0x33, A=0x00 (BGRX)
    const p11 = (1 * 4 + 1) * 4;
    src[p11 + 0] = 0x11;
    src[p11 + 1] = 0x22;
    src[p11 + 2] = 0x33;
    src[p11 + 3] = 0x00;
    // Pixel (2, 2): B=0xAA, G=0xBB, R=0xCC, A=0x44
    const p22 = (2 * 4 + 2) * 4;
    src[p22 + 0] = 0xAA;
    src[p22 + 1] = 0xBB;
    src[p22 + 2] = 0xCC;
    src[p22 + 3] = 0x44;

    var dst: [2 * 2 * 4]u8 = @splat(0);
    try std.testing.expect(copyBgraRectToRgba(&src, 4 * 4, 1, 1, 2, 2, &dst));
    try std.testing.expectEqualSlices(u8, &.{ 0x33, 0x22, 0x11, 0xFF }, dst[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0xCC, 0xBB, 0xAA, 0xFF }, dst[12..16]);

    // Reject undersized destination or out-of-bounds rect.
    try std.testing.expect(!copyBgraRectToRgba(&src, 4 * 4, 1, 1, 2, 2, dst[0..15]));
    try std.testing.expect(!copyBgraRectToRgba(&src, 4 * 4, 3, 1, 2, 2, &dst));
}

test "Surface FPS limit, telemetry, and screenshot C ABI smoke" {
    const main_c = @import("../main_c.zig");

    // Null handle safety.
    main_c.bobrvm_surface_set_fps_limit(null, 60);
    try std.testing.expectEqual(@as(u32, 0), main_c.bobrvm_surface_fps(null));
    try std.testing.expectEqual(@as(u32, 0), main_c.bobrvm_surface_frame_time_us(null));
    var w: u32 = 0;
    var h: u32 = 0;
    try std.testing.expect(!main_c.bobrvm_surface_copy_rgba(null, null, 0, &w, &h));

    var runtime = RuntimeConfig{};
    const app = try App.create(&runtime);
    defer app.destroy();
    const cfg = VMConfig{ .memory_bytes = 1024, .vcpu_count = 1 };
    const vm = try app.createVM(&cfg);
    defer vm.destroy();
    const dummy: *anyopaque = @ptrFromInt(1);
    const surface = try vm.createSurface(dummy, dummy, dummy);
    defer surface.destroy();

    main_c.bobrvm_surface_set_fps_limit(surface, 48);
    try std.testing.expectEqual(@as(u32, 48), surface.render.fpsLimit());
    main_c.bobrvm_surface_set_fps_limit(surface, 0);
    try std.testing.expectEqual(@as(u32, 0), surface.render.fpsLimit());
    try std.testing.expectEqual(@as(u32, 0), main_c.bobrvm_surface_fps(surface));
    try std.testing.expectEqual(@as(u32, 0), main_c.bobrvm_surface_frame_time_us(surface));
    try std.testing.expect(!main_c.bobrvm_surface_copy_rgba(surface, null, 0, &w, &h));
}

test "copyScanoutRgba prefers direct IOSurface over stale scanout3d_data" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const iosurface = @import("../gpu/iosurface.zig");

    // Create a padded 6x2 BGRA IOSurface (row stride >= 24, 16-byte aligned to 32).
    const width: u32 = 6;
    const height: u32 = 2;
    const surf = iosurface.IOSurface.createBGRAPadded(width, height) orelse return error.SkipZigTest;
    defer surf.release();

    // Write live 3D pixels into the IOSurface: pixel (0,0) = BGRX(0x10, 0x20, 0x30, 0x00),
    // pixel (5,1) = BGRX(0x40, 0x50, 0x60, 0x00).
    @memset(surf.base[0 .. surf.bytes_per_row * height], 0);
    surf.base[0] = 0x10;
    surf.base[1] = 0x20;
    surf.base[2] = 0x30;
    surf.base[3] = 0x00;
    const last_off = surf.bytes_per_row + 5 * 4;
    surf.base[last_off + 0] = 0x40;
    surf.base[last_off + 1] = 0x50;
    surf.base[last_off + 2] = 0x60;
    surf.base[last_off + 3] = 0x00;

    // Populate a stale CPU scanout3d_data buffer with sentinel bytes (0xEE).
    var stale_data: [width * height * 4]u8 = @splat(0xEE);

    const View = struct {
        data: []const u8,
        width: u32,
        height: u32,
        src_x: u32 = 0,
        src_y: u32 = 0,
        full_width: u32 = 0,
        full_height: u32 = 0,
        surface: ?*anyopaque = null,
    };

    var out_w: u32 = 0;
    var out_h: u32 = 0;
    var dst: [width * height * 4]u8 = @splat(0);

    // Direct IOSurface active alongside stale scanout3d_data -> must read live IOSurface!
    const direct_view = View{
        .data = &stale_data,
        .width = width,
        .height = height,
        .full_width = width,
        .full_height = height,
        .surface = surf.ref,
    };
    try std.testing.expect(Surface.copyScanoutViewRgba(direct_view, &dst, dst.len, &out_w, &out_h));
    try std.testing.expectEqual(width, out_w);
    try std.testing.expectEqual(height, out_h);
    try std.testing.expectEqualSlices(u8, &.{ 0x30, 0x20, 0x10, 0xFF }, dst[0..4]);
    const dst_last = (1 * width + 5) * 4;
    try std.testing.expectEqualSlices(u8, &.{ 0x60, 0x50, 0x40, 0xFF }, dst[dst_last..][0..4]);

    // When surface is null, must fall back to CPU data slice.
    const fallback_view = View{
        .data = &stale_data,
        .width = width,
        .height = height,
        .full_width = width,
        .full_height = height,
        .surface = null,
    };
    try std.testing.expect(Surface.copyScanoutViewRgba(fallback_view, &dst, dst.len, &out_w, &out_h));
    try std.testing.expectEqualSlices(u8, &.{ 0xEE, 0xEE, 0xEE, 0xFF }, dst[0..4]);
}

test "VM state callback and HV_BUSY single-VM guard" {
    const CallbackState = struct {
        calls: usize = 0,
        last_vm: ?*anyopaque = null,
        last_state: c_int = -1,
        last_msg_len: usize = 0,
        last_msg_buf: [256]u8 = @splat(0),

        fn onStateChanged(
            userdata: ?*anyopaque,
            vm_ptr: *anyopaque,
            state: c_int,
            err_msg: ?[*:0]const u8,
        ) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(userdata orelse return));
            self.calls += 1;
            self.last_vm = vm_ptr;
            self.last_state = state;
            if (err_msg) |ptr| {
                const slice = std.mem.span(ptr);
                const len = @min(slice.len, self.last_msg_buf.len);
                @memcpy(self.last_msg_buf[0..len], slice[0..len]);
                self.last_msg_len = len;
            } else {
                self.last_msg_len = 0;
            }
        }
    };

    var cb_state = CallbackState{};
    var runtime = RuntimeConfig{
        .userdata = &cb_state,
        .vm_state_changed = CallbackState.onStateChanged,
    };
    const app = try App.create(&runtime);
    defer app.destroy();

    const cfg = VMConfig{ .memory_bytes = 1024, .vcpu_count = 1 };
    const vm1 = try app.createVM(&cfg);
    const vm2 = try app.createVM(&cfg);

    // Simulate vm1 running; vm2 must be rejected with HypervisorBusy on macOS.
    vm1.state = .running;
    try std.testing.expect(app.hasActiveHypervisorVM(vm2));
    try std.testing.expect(!app.hasActiveHypervisorVM(vm1));
    if (comptime builtin.os.tag == .macos) {
        try std.testing.expectError(error.HypervisorBusy, vm2.start());
    }
    vm1.state = .stopped;

    // Clean stop notification passes null error message.
    app.notifyVMStateChanged(vm1, .stopped, null);
    try std.testing.expectEqual(@as(usize, 1), cb_state.calls);
    try std.testing.expectEqual(@as(?*anyopaque, vm1), cb_state.last_vm);
    try std.testing.expectEqual(@as(c_int, @backingInt(VMStateCode.stopped)), cb_state.last_state);
    try std.testing.expectEqual(@as(usize, 0), cb_state.last_msg_len);

    // Failure notification delivers actionable message.
    var err_buf: [256]u8 = @splat(0);
    const msg = formatMachineError(error.Busy, &err_buf);
    app.notifyVMStateChanged(vm2, .failed, msg.ptr);
    try std.testing.expectEqual(@as(usize, 2), cb_state.calls);
    try std.testing.expectEqual(@as(c_int, @backingInt(VMStateCode.failed)), cb_state.last_state);
    try std.testing.expect(std.mem.indexOf(
        u8,
        cb_state.last_msg_buf[0..cb_state.last_msg_len],
        "Hypervisor",
    ) != null);

    // Helper unavailable message points users to Settings or User NAT.
    const helper_msg = formatMachineError(error.HelperUnavailable, &err_buf);
    try std.testing.expect(std.mem.indexOf(u8, helper_msg, "network helper") != null);

    // GPU capabilities always include 2D and virgl.
    const caps = GpuCapabilities.query();
    try std.testing.expect((caps.capabilities & GpuCapability.two_d) != 0);
    try std.testing.expect((caps.capabilities & GpuCapability.virgl) != 0);
    try std.testing.expectEqual(
        build_options.gpu_venus,
        (caps.capabilities & GpuCapability.venus) != 0,
    );
}
