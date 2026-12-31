//! Thin bindings for virglrenderer's Venus host backend.
//!
//! Guest Vulkan travels through virtio-gpu and virglrenderer to a host Vulkan
//! driver backed by Metal. See `docs/gpu-venus-moltenvk.md`.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const log = std.log.scoped(.venus);

pub const RENDERER_USE_EGL: c_int = 1;
pub const RENDERER_THREAD_SYNC: c_int = 2;
pub const RENDERER_VENUS: c_int = 1 << 6;
pub const RENDERER_NO_VIRGL: c_int = 1 << 7;
pub const RENDERER_RENDER_SERVER: c_int = 1 << 9;

/// Enable Venus and its render server without the EGL-dependent virgl winsys,
/// with threaded sync enabled so per-context Venus fences retire asynchronously
/// and expose poll fds.
pub const INIT_FLAGS: c_int = RENDERER_VENUS | RENDERER_NO_VIRGL | RENDERER_RENDER_SERVER | RENDERER_THREAD_SYNC;

/// Point virglrenderer at the `virgl_render_server` binary. Must be called
/// before init(); virglrenderer reads RENDER_SERVER_EXEC_PATH from the env when
/// it forks the Venus render server. Requires the macOS-patched virglrenderer
/// (SOCK_STREAM proxy + kqueue fix; see `third_party/build.sh`).
pub fn setRenderServerPath(path: [:0]const u8) void {
    _ = setenv("RENDER_SERVER_EXEC_PATH", path.ptr, 1);
}
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) callconv(.c) c_int;
extern "c" fn getenv(name: [*:0]const u8) callconv(.c) ?[*:0]const u8;
extern "c" fn access(path: [*:0]const u8, mode: c_int) callconv(.c) c_int;
extern "c" fn realpath(file_name: [*:0]const u8, resolved_name: [*]u8) callconv(.c) ?[*:0]u8;
const F_OK: c_int = 0;

const dyld = if (builtin.os.tag == .macos) struct {
    extern "c" fn _NSGetExecutablePath(buf: [*]u8, bufsize: *u32) callconv(.c) c_int;
} else struct {};

/// Venus capset ID from virglrenderer.
pub const CAPSET_VIRGL: u32 = 1;
pub const CAPSET_VIRGL2: u32 = 2;
pub const CAPSET_VENUS: u32 = 4;

/// The low byte of a context's flags selects its capset (which host renderer
/// decodes its command stream). Venus contexts carry CAPSET_VENUS here.
pub const CONTEXT_FLAG_CAPSET_ID_MASK: u32 = 0xff;

/// blob_mem values for resource_create_blob.
pub const BLOB_MEM_GUEST: u32 = 0x0001;
pub const BLOB_MEM_HOST3D: u32 = 0x0002;
pub const BLOB_MEM_HOST3D_GUEST: u32 = 0x0003;
/// blob_flags.
pub const BLOB_FLAG_USE_MAPPABLE: u32 = 0x0001;
pub const BLOB_FLAG_USE_SHAREABLE: u32 = 0x0002;
/// virgl_renderer_resource_export_blob fd_type values.
pub const BLOB_FD_TYPE_DMABUF: u32 = 0x0001;
pub const BLOB_FD_TYPE_OPAQUE: u32 = 0x0002;
pub const BLOB_FD_TYPE_SHM: u32 = 0x0003;

/// POSIX iovec, as virglrenderer's transfer/blob APIs expect it.
pub const iovec = extern struct {
    base: ?[*]u8,
    len: usize,
};

/// struct virgl_renderer_resource_create_blob_args.
pub const BlobArgs = extern struct {
    res_handle: u32,
    ctx_id: u32,
    blob_mem: u32,
    blob_flags: u32,
    blob_id: u64,
    size: u64,
    iovecs: ?[*]const iovec,
    num_iovs: u32,
};

/// virgl_renderer_callbacks. Declared through the v4 layout so the struct is
/// ABI-sized correctly. We pass version = 3: Venus contexts use per-context
/// fences and require the v3 `write_context_fence` callback (v1 with only
/// `write_fence` makes context_create_with_flags fail). v4 is avoided because it
/// demands a working EGL display (`get_egl_display`), which macOS lacks.
pub const Callbacks = extern struct {
    version: c_int,
    write_fence: ?*const fn (cookie: ?*anyopaque, fence: u32) callconv(.c) void = null,
    create_gl_context: ?*anyopaque = null,
    destroy_gl_context: ?*anyopaque = null,
    make_current: ?*anyopaque = null,
    get_drm_fd: ?*anyopaque = null,
    write_context_fence: ?*const fn (cookie: ?*anyopaque, ctx_id: u32, ring_idx: u32, fence_id: u64) callconv(.c) void = null,
    get_server_fd: ?*anyopaque = null,
    get_egl_display: ?*anyopaque = null,
};

pub const CALLBACKS_VERSION: c_int = 3;

extern "c" fn virgl_renderer_init(cookie: ?*anyopaque, flags: c_int, cb: *Callbacks) callconv(.c) c_int;
extern "c" fn virgl_renderer_cleanup(cookie: ?*anyopaque) callconv(.c) void;
extern "c" fn virgl_renderer_get_cap_set(set: u32, max_ver: *u32, max_size: *u32) callconv(.c) void;
extern "c" fn virgl_renderer_fill_caps(set: u32, version: u32, caps: *anyopaque) callconv(.c) void;
extern "c" fn virgl_renderer_context_create_with_flags(ctx_id: u32, ctx_flags: u32, nlen: u32, name: [*]const u8) callconv(.c) c_int;
extern "c" fn virgl_renderer_context_destroy(handle: u32) callconv(.c) void;
extern "c" fn virgl_renderer_submit_cmd(buffer: *anyopaque, ctx_id: c_int, ndw: c_int) callconv(.c) c_int;
extern "c" fn virgl_renderer_create_fence(client_fence_id: c_int, ctx_id: u32) callconv(.c) c_int;
extern "c" fn virgl_renderer_context_create_fence(ctx_id: u32, flags: u32, ring_idx: u32, fence_id: u64) callconv(.c) c_int;
extern "c" fn virgl_renderer_context_poll(ctx_id: u32) callconv(.c) void;
extern "c" fn virgl_renderer_context_get_poll_fd(ctx_id: u32) callconv(.c) c_int;
extern "c" fn virgl_renderer_get_poll_fd() callconv(.c) c_int;
extern "c" fn virgl_renderer_reset() callconv(.c) void;
extern "c" fn virgl_renderer_ctx_attach_resource(ctx_id: c_int, res_handle: c_int) callconv(.c) void;
extern "c" fn virgl_renderer_ctx_detach_resource(ctx_id: c_int, res_handle: c_int) callconv(.c) void;
extern "c" fn virgl_renderer_resource_create_blob(args: *const BlobArgs) callconv(.c) c_int;
extern "c" fn virgl_renderer_resource_map(res_handle: u32, map: *?*anyopaque, out_size: *u64) callconv(.c) c_int;
extern "c" fn virgl_renderer_resource_unmap(res_handle: u32) callconv(.c) c_int;
extern "c" fn virgl_renderer_resource_export_blob(res_id: u32, fd_type: *u32, fd: *c_int) callconv(.c) c_int;
extern "c" fn virgl_renderer_resource_unref(res_handle: u32) callconv(.c) void;
extern "c" fn virgl_renderer_poll() callconv(.c) void;
extern "c" fn virgl_set_log_callback(cb: *const fn (level: u32, msg: [*:0]const u8, user_data: ?*anyopaque) callconv(.c) void, user_data: ?*anyopaque, free_cb: ?*anyopaque) callconv(.c) void;

pub const Capset = struct {
    max_ver: u32,
    max_size: u32,
    pub fn present(self: Capset) bool {
        return self.max_size != 0;
    }
};

/// Retired fence notification emitted from virglrenderer's write_fence or
/// write_context_fence callbacks.
pub const FenceEvent = struct {
    ctx_id: u32,
    ring_idx: u32,
    fence_id: u64,
    per_context: bool,
};

pub const FenceCallback = *const fn (userdata: ?*anyopaque, event: FenceEvent) void;

const FenceListener = struct {
    cb: ?FenceCallback = null,
    userdata: ?*anyopaque = null,
};

const SpinLock = struct {
    locked: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    fn lock(self: *SpinLock) void {
        while (self.locked.swap(1, .acquire) != 0) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *SpinLock) void {
        self.locked.store(0, .release);
    }
};

const max_fence_listeners = 8;
var fence_lock: SpinLock = .{};
var fence_listeners: [max_fence_listeners]FenceListener = @splat(.{});

/// Register a listener to receive retired fence callbacks from virglrenderer.
/// Returns the listener slot index for later `unregisterFenceListener`.
pub fn registerFenceListener(cb: FenceCallback, userdata: ?*anyopaque) ?usize {
    fence_lock.lock();
    defer fence_lock.unlock();
    for (&fence_listeners, 0..) |*slot, i| {
        if (slot.cb == null) {
            slot.* = .{ .cb = cb, .userdata = userdata };
            return i;
        }
    }
    return null;
}

/// Remove a previously registered fence listener.
pub fn unregisterFenceListener(slot_idx: usize) void {
    if (slot_idx >= max_fence_listeners) return;
    fence_lock.lock();
    defer fence_lock.unlock();
    fence_listeners[slot_idx] = .{};
}

fn dispatchFenceEvent(event: FenceEvent) void {
    var snapshot: [max_fence_listeners]FenceListener = undefined;
    var count: usize = 0;
    fence_lock.lock();
    for (fence_listeners) |slot| {
        if (slot.cb != null) {
            snapshot[count] = slot;
            count += 1;
        }
    }
    fence_lock.unlock();
    for (snapshot[0..count]) |slot| {
        if (slot.cb) |cb| cb(slot.userdata, event);
    }
}

/// A live virglrenderer instance. virglrenderer keeps global state, so at most
/// one Host should exist per process.
pub const Host = struct {
    initialized: bool = false,

    // virglrenderer stores the callbacks pointer; keep it alive for the
    // process. write_context_fence is required for Venus (per-context fences).
    var callbacks: Callbacks = .{
        .version = CALLBACKS_VERSION,
        .write_fence = writeFence,
        .write_context_fence = writeContextFence,
    };

    fn writeFence(cookie: ?*anyopaque, fence: u32) callconv(.c) void {
        _ = cookie;
        dispatchFenceEvent(.{
            .ctx_id = 0,
            .ring_idx = 0,
            .fence_id = fence,
            .per_context = false,
        });
    }

    fn writeContextFence(cookie: ?*anyopaque, ctx_id: u32, ring_idx: u32, fence_id: u64) callconv(.c) void {
        _ = cookie;
        dispatchFenceEvent(.{
            .ctx_id = ctx_id,
            .ring_idx = ring_idx,
            .fence_id = fence_id,
            .per_context = true,
        });
    }

    fn logCallback(level: u32, msg: [*:0]const u8, user_data: ?*anyopaque) callconv(.c) void {
        _ = user_data;
        switch (level) {
            0 => log.debug("[virgl] {s}", .{msg}),
            1 => log.info("[virgl] {s}", .{msg}),
            2 => log.warn("[virgl] {s}", .{msg}),
            else => log.err("[virgl] {s}", .{msg}),
        }
    }

    pub fn init() error{VirglInitFailed}!Host {
        // Route virglrenderer/vkr logs through our logger — with in-process
        // venus, this surfaces host-side Vulkan errors that were invisible in
        // the render-server model.
        virgl_set_log_callback(logCallback, null, null);
        callbacks = .{
            .version = CALLBACKS_VERSION,
            .write_fence = writeFence,
            .write_context_fence = writeContextFence,
        };
        const rc = virgl_renderer_init(null, INIT_FLAGS, &callbacks);
        if (rc != 0) return error.VirglInitFailed;
        return .{ .initialized = true };
    }

    pub fn deinit(self: *Host) void {
        if (self.initialized) {
            virgl_renderer_cleanup(null);
            self.initialized = false;
        }
    }

    pub fn getCapset(self: *const Host, id: u32) Capset {
        std.debug.assert(self.initialized);
        var ver: u32 = 0;
        var size: u32 = 0;
        virgl_renderer_get_cap_set(id, &ver, &size);
        return .{ .max_ver = ver, .max_size = size };
    }

    /// Write the capset blob for (set, version) into `buf` — this is what the
    /// guest's Mesa driver reads to configure itself. `buf.len` must be at least
    /// the max_size reported by getCapset.
    pub fn fillCaps(self: *const Host, set: u32, version: u32, buf: []u8) void {
        std.debug.assert(self.initialized);
        virgl_renderer_fill_caps(set, version, buf.ptr);
    }

    /// Create a Venus context: the capset id lives in the low byte of the flags,
    /// which tells virglrenderer to decode this context's command stream as
    /// Venus (Vulkan) rather than virgl (GL).
    pub fn createVenusContext(self: *const Host, ctx_id: u32) error{VirglContextFailed}!void {
        std.debug.assert(self.initialized);
        const name = "bobrvm";
        const rc = virgl_renderer_context_create_with_flags(
            ctx_id,
            CAPSET_VENUS & CONTEXT_FLAG_CAPSET_ID_MASK,
            name.len,
            name,
        );
        if (rc != 0) {
            // rc=22 (EINVAL) here means the host Vulkan driver can't back Venus
            // — typically the wrong ICD (MoltenVK lacks VK_EXT_external_memory_metal;
            // this venus build needs Mesa's KosmicKrisp). See docs/gpu-venus-moltenvk.md.
            log.warn("context_create_with_flags(ctx={d}, capset=VENUS) failed rc={d}", .{ ctx_id, rc });
            return error.VirglContextFailed;
        }
    }

    pub fn destroyContext(self: *const Host, ctx_id: u32) void {
        std.debug.assert(self.initialized);
        virgl_renderer_context_destroy(ctx_id);
    }

    /// Submit a guest command stream to a context. virglrenderer takes a dword
    /// count and promises never to mutate the buffer (so a const slice is safe
    /// to @constCast here).
    pub fn submit(self: *const Host, ctx_id: u32, data: []const u8) error{VirglSubmitFailed}!void {
        std.debug.assert(self.initialized);
        const ndw: c_int = @intCast(data.len / 4);
        const rc = virgl_renderer_submit_cmd(@constCast(data.ptr), @intCast(ctx_id), ndw);
        if (rc != 0) return error.VirglSubmitFailed;
    }

    pub fn attachResource(self: *const Host, ctx_id: u32, res_handle: u32) void {
        std.debug.assert(self.initialized);
        virgl_renderer_ctx_attach_resource(@intCast(ctx_id), @intCast(res_handle));
    }

    pub fn detachResource(self: *const Host, ctx_id: u32, res_handle: u32) void {
        std.debug.assert(self.initialized);
        virgl_renderer_ctx_detach_resource(@intCast(ctx_id), @intCast(res_handle));
    }

    pub fn createBlob(self: *const Host, args: *const BlobArgs) error{VirglBlobFailed}!void {
        std.debug.assert(self.initialized);
        if (virgl_renderer_resource_create_blob(args) != 0) return error.VirglBlobFailed;
    }

    pub const Mapping = struct { ptr: [*]u8, size: u64 };
    pub const ExportedBlob = struct { fd_type: u32, fd: std.posix.fd_t };

    pub fn mapResource(self: *const Host, res_handle: u32) error{VirglMapFailed}!Mapping {
        std.debug.assert(self.initialized);
        var map: ?*anyopaque = null;
        var size: u64 = 0;
        if (virgl_renderer_resource_map(res_handle, &map, &size) != 0) return error.VirglMapFailed;
        return .{ .ptr = @ptrCast(map orelse return error.VirglMapFailed), .size = size };
    }

    pub fn unmapResource(self: *const Host, res_handle: u32) void {
        std.debug.assert(self.initialized);
        _ = virgl_renderer_resource_unmap(res_handle);
    }

    pub fn exportBlob(self: *const Host, res_handle: u32) ?ExportedBlob {
        std.debug.assert(self.initialized);
        var fd_type: u32 = 0;
        var fd: c_int = -1;
        if (virgl_renderer_resource_export_blob(res_handle, &fd_type, &fd) != 0 or fd < 0) {
            return null;
        }
        return .{ .fd_type = fd_type, .fd = @intCast(fd) };
    }

    pub fn unrefResource(self: *const Host, res_handle: u32) void {
        std.debug.assert(self.initialized);
        virgl_renderer_resource_unref(res_handle);
    }

    /// Create a global host fence tagged with client_fence_id; completion is
    /// reported through the write_fence callback.
    pub fn createFence(self: *const Host, client_fence_id: c_int, ctx_id: u32) error{VirglFenceFailed}!void {
        std.debug.assert(self.initialized);
        if (virgl_renderer_create_fence(client_fence_id, ctx_id) != 0) return error.VirglFenceFailed;
    }

    /// Create a per-context ring fence; completion is reported through the
    /// write_context_fence callback.
    pub fn createContextFence(
        self: *const Host,
        ctx_id: u32,
        flags: u32,
        ring_idx: u32,
        fence_id: u64,
    ) error{VirglFenceFailed}!void {
        std.debug.assert(self.initialized);
        if (virgl_renderer_context_create_fence(ctx_id, flags, ring_idx, fence_id) != 0) {
            return error.VirglFenceFailed;
        }
    }

    /// Poll a specific context to retire completed per-context fences.
    pub fn contextPoll(self: *const Host, ctx_id: u32) void {
        std.debug.assert(self.initialized);
        virgl_renderer_context_poll(ctx_id);
    }

    /// Return the per-context poll fd for event-driven fence wakeup, if supported.
    pub fn contextPollFd(self: *const Host, ctx_id: u32) ?std.posix.fd_t {
        std.debug.assert(self.initialized);
        const fd = virgl_renderer_context_get_poll_fd(ctx_id);
        return if (fd >= 0) @intCast(fd) else null;
    }

    /// Force retirement of pending fences (drives write_fence / write_context_fence).
    pub fn poll(self: *const Host) void {
        std.debug.assert(self.initialized);
        virgl_renderer_poll();
    }

    /// Return the virglrenderer poll fd if available for event-driven wakeup.
    pub fn pollFd(self: *const Host) ?std.posix.fd_t {
        std.debug.assert(self.initialized);
        const fd = virgl_renderer_get_poll_fd();
        return if (fd >= 0) @intCast(fd) else null;
    }

    /// Destroy all virglrenderer contexts and resources without tearing down
    /// the host instance.
    pub fn reset(self: *const Host) void {
        std.debug.assert(self.initialized);
        virgl_renderer_reset();
    }
};

// virglrenderer keeps process-global state. Reference-count active VM clients
// under a lock so concurrent VMs share the singleton safely and stopping the
// last VM cleanly resets and shuts down the render server for later restarts.
var host_lock: SpinLock = .{};
var global_host: ?Host = null;
var active_clients: usize = 0;

pub const ExistsFn = *const fn (path: [:0]const u8) bool;

fn pathExists(path: [:0]const u8) bool {
    return access(path.ptr, F_OK) == 0;
}

fn currentExePath(buf: []u8) ?[]const u8 {
    if (comptime builtin.os.tag != .macos) return null;
    var raw: [std.fs.max_path_bytes:0]u8 = @splat(0);
    var size: u32 = @intCast(raw.len);
    if (dyld._NSGetExecutablePath(&raw, &size) != 0) return null;
    const raw_z = std.mem.sliceTo(&raw, 0);
    if (buf.len >= std.fs.max_path_bytes) {
        if (realpath(raw_z.ptr, buf.ptr)) |resolved| {
            return std.mem.sliceTo(resolved, 0);
        }
    }
    if (raw_z.len > buf.len) return null;
    @memcpy(buf[0..raw_z.len], raw_z);
    return buf[0..raw_z.len];
}

/// Extract `<App>.app/Contents` when `exe_path` points to
/// `<App>.app/Contents/MacOS/<executable>`.
pub fn appContentsDirFromExePath(exe_path: []const u8) ?[]const u8 {
    const exe_dir = std.fs.path.dirname(exe_path) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(exe_dir), "MacOS")) return null;
    const contents_dir = std.fs.path.dirname(exe_dir) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(contents_dir), "Contents")) return null;
    return contents_dir;
}

fn binPrefixFromExePath(exe_path: []const u8) ?[]const u8 {
    const exe_dir = std.fs.path.dirname(exe_path) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(exe_dir), "bin")) return null;
    return std.fs.path.dirname(exe_dir);
}

fn checkCandidate(
    buf: []u8,
    comptime fmt: []const u8,
    args: anytype,
    exists: ExistsFn,
) ?[:0]const u8 {
    const p = std.mem.printSentinel(buf, fmt, args, 0) catch return null;
    return if (exists(p)) p else null;
}

/// Resolve `virgl_render_server` checking app bundle (`Contents/Helpers`),
/// sibling CLI prefix (`<prefix>/libexec`), configured `virgl_prefix`, and
/// `/opt/homebrew`.
pub fn resolveRenderServerPathWith(
    buf: []u8,
    exe_path: ?[]const u8,
    prefix: []const u8,
    exists: ExistsFn,
) ?[:0]const u8 {
    if (exe_path) |exe| {
        if (appContentsDirFromExePath(exe)) |contents| {
            if (checkCandidate(buf, "{s}/Helpers/virgl_render_server", .{contents}, exists)) |p| {
                return p;
            }
        }
        if (binPrefixFromExePath(exe)) |bin_prefix| {
            if (checkCandidate(buf, "{s}/libexec/virgl_render_server", .{bin_prefix}, exists)) |p| {
                return p;
            }
        }
    }
    if (prefix.len != 0) {
        if (checkCandidate(buf, "{s}/libexec/virgl_render_server", .{prefix}, exists)) |p| {
            return p;
        }
    }
    return checkCandidate(buf, "/opt/homebrew/libexec/virgl_render_server", .{}, exists);
}

/// Resolve the KosmicKrisp Vulkan ICD manifest checking app bundle
/// (`Contents/Resources/vulkan/icd.d`), sibling CLI prefix, configured
/// `virgl_prefix`, and `/opt/homebrew`.
pub fn resolveIcdPathWith(
    buf: []u8,
    exe_path: ?[]const u8,
    prefix: []const u8,
    exists: ExistsFn,
) ?[:0]const u8 {
    const rel = "vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json";
    if (exe_path) |exe| {
        if (appContentsDirFromExePath(exe)) |contents| {
            if (checkCandidate(buf, "{s}/Resources/{s}", .{ contents, rel }, exists)) |p| {
                return p;
            }
        }
        if (binPrefixFromExePath(exe)) |bin_prefix| {
            if (checkCandidate(buf, "{s}/share/{s}", .{ bin_prefix, rel }, exists)) |p| {
                return p;
            }
        }
    }
    if (prefix.len != 0) {
        if (checkCandidate(buf, "{s}/share/{s}", .{ prefix, rel }, exists)) |p| {
            return p;
        }
    }
    return checkCandidate(buf, "/opt/homebrew/share/{s}", .{rel}, exists);
}

/// Resolve `libvirglrenderer.1.dylib` checking app bundle (`Contents/Frameworks`),
/// sibling CLI prefix (`<prefix>/lib`), configured `virgl_prefix`, and
/// `/opt/homebrew`.
pub fn resolveVirglLibraryPathWith(
    buf: []u8,
    exe_path: ?[]const u8,
    prefix: []const u8,
    exists: ExistsFn,
) ?[:0]const u8 {
    if (exe_path) |exe| {
        if (appContentsDirFromExePath(exe)) |contents| {
            if (checkCandidate(buf, "{s}/Frameworks/libvirglrenderer.1.dylib", .{contents}, exists)) |p| {
                return p;
            }
        }
        if (binPrefixFromExePath(exe)) |bin_prefix| {
            if (checkCandidate(buf, "{s}/lib/libvirglrenderer.1.dylib", .{bin_prefix}, exists)) |p| {
                return p;
            }
        }
    }
    if (prefix.len != 0) {
        if (checkCandidate(buf, "{s}/lib/libvirglrenderer.1.dylib", .{prefix}, exists)) |p| {
            return p;
        }
    }
    return checkCandidate(buf, "/opt/homebrew/lib/libvirglrenderer.1.dylib", .{}, exists);
}

/// Resolve `<App>.app/Contents/Frameworks` when a bundled Vulkan loader is
/// shipped inside the app bundle.
pub fn resolveFrameworksDirWith(
    buf: []u8,
    exe_path: ?[]const u8,
    exists: ExistsFn,
) ?[:0]const u8 {
    const exe = exe_path orelse return null;
    const contents = appContentsDirFromExePath(exe) orelse return null;
    var probe_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (checkCandidate(&probe_buf, "{s}/Frameworks/libvulkan.1.dylib", .{contents}, exists) == null) {
        return null;
    }
    return std.mem.printSentinel(buf, "{s}/Frameworks", .{contents}, 0) catch null;
}

pub fn resolveRenderServerPath(buf: []u8) ?[:0]const u8 {
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    return resolveRenderServerPathWith(buf, currentExePath(&exe_buf), build_options.virgl_prefix, pathExists);
}

pub fn resolveIcdPath(buf: []u8) ?[:0]const u8 {
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    return resolveIcdPathWith(buf, currentExePath(&exe_buf), build_options.virgl_prefix, pathExists);
}

pub fn resolveVirglLibraryPath(buf: []u8) ?[:0]const u8 {
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    return resolveVirglLibraryPathWith(buf, currentExePath(&exe_buf), build_options.virgl_prefix, pathExists);
}

pub fn resolveFrameworksDir(buf: []u8) ?[:0]const u8 {
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    return resolveFrameworksDirWith(buf, currentExePath(&exe_buf), pathExists);
}

/// Report whether the host Venus runtime (render server + Vulkan ICD) is
/// present via explicit environment override, app bundle, or local prefix.
pub fn isHostStackPresent() bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const has_server = blk: {
        if (getenv("RENDER_SERVER_EXEC_PATH")) |env_p| {
            break :blk access(env_p, F_OK) == 0;
        }
        break :blk resolveRenderServerPath(&buf) != null;
    };
    if (!has_server) return false;
    if (getenv("VK_DRIVER_FILES")) |env_p| return access(env_p, F_OK) == 0;
    if (getenv("VK_ICD_FILENAMES")) |env_p| return access(env_p, F_OK) == 0;
    return resolveIcdPath(&buf) != null;
}

/// Configure the render-server binary, KosmicKrisp ICD manifest, and child
/// library fallback search path from the app bundle or local virgl prefix,
/// without clobbering values the user set in the environment.
fn configureEnv() void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (getenv("RENDER_SERVER_EXEC_PATH") == null) {
        if (resolveRenderServerPath(&buf)) |p| {
            _ = setenv("RENDER_SERVER_EXEC_PATH", p.ptr, 1);
        }
    }
    if (getenv("VK_ICD_FILENAMES") == null and getenv("VK_DRIVER_FILES") == null) {
        // KosmicKrisp is the Vulkan-on-Metal driver exposing the extensions
        // guest Zink/OpenGL 4.3 requires (e.g. robustness2 nullDescriptor).
        if (resolveIcdPath(&buf)) |p| {
            _ = setenv("VK_ICD_FILENAMES", p.ptr, 1);
        }
    }
    // `virgl_render_server` is spawned by `virgl_renderer_init` and dlopens
    // `libvulkan.1.dylib`. Point child dynamic loading at bundled Frameworks
    // first, falling back to local prefix + Homebrew libraries for CLI runs.
    if (getenv("DYLD_FALLBACK_LIBRARY_PATH") == null and getenv("DYLD_LIBRARY_PATH") == null) {
        if (resolveFrameworksDir(&buf)) |fw_dir| {
            _ = setenv("DYLD_FALLBACK_LIBRARY_PATH", fw_dir.ptr, 1);
        } else if (pathExists("/opt/homebrew/opt/vulkan-loader/lib/libvulkan.1.dylib")) {
            if (std.mem.printSentinel(
                &buf,
                "{s}/lib:/opt/homebrew/opt/vulkan-loader/lib:/opt/homebrew/opt/spirv-tools/lib:/opt/homebrew/lib",
                .{build_options.virgl_prefix},
                0,
            )) |fallback| {
                _ = setenv("DYLD_FALLBACK_LIBRARY_PATH", fallback.ptr, 1);
            } else |_| {}
        }
    }
}

/// Acquire a reference to the process-global Venus host, initializing it on
/// the first active client. Safe across repeated VM start/stop cycles and
/// concurrent VMs inside a long-lived host app.
pub fn acquireHost() ?*Host {
    host_lock.lock();
    defer host_lock.unlock();
    if (global_host == null) {
        configureEnv();
        global_host = Host.init() catch {
            log.warn("venus host init failed — venus GPU path unavailable", .{});
            return null;
        };
    }
    active_clients += 1;
    return &global_host.?;
}

/// Release a reference acquired via `acquireHost()`. Tears down virglrenderer
/// cleanly only once the last active client disconnects.
pub fn releaseHost() void {
    host_lock.lock();
    defer host_lock.unlock();
    if (active_clients == 0) return;
    active_clients -= 1;
    if (active_clients == 0) {
        if (global_host) |*h| {
            h.reset();
            h.deinit();
            global_host = null;
        }
    }
}

/// Compatibility alias for `acquireHost()`.
pub fn ensureHost() ?*Host {
    return acquireHost();
}

/// Compatibility alias for `deinitHost()`.
pub fn deinitHost() void {
    releaseHost();
}

test "appContentsDirFromExePath parses macOS app bundle executable paths" {
    try std.testing.expectEqualStrings(
        "/Applications/Bobrvm.app/Contents",
        appContentsDirFromExePath("/Applications/Bobrvm.app/Contents/MacOS/Bobrvm").?,
    );
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        appContentsDirFromExePath("/usr/local/bin/bobrvm"),
    );
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        appContentsDirFromExePath("/tmp/MacOS/Bobrvm"),
    );
}

test "bundle-relative Venus runtime discovery prefers app bundle over local prefix" {
    const Mock = struct {
        fn bundleOnly(p: [:0]const u8) bool {
            return std.mem.eql(u8, p, "/Applications/Bobrvm.app/Contents/Helpers/virgl_render_server") or
                std.mem.eql(u8, p, "/Applications/Bobrvm.app/Contents/Resources/vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json") or
                std.mem.eql(u8, p, "/Applications/Bobrvm.app/Contents/Frameworks/libvirglrenderer.1.dylib") or
                std.mem.eql(u8, p, "/Applications/Bobrvm.app/Contents/Frameworks/libvulkan.1.dylib") or
                std.mem.eql(u8, p, "/prefix/libexec/virgl_render_server") or
                std.mem.eql(u8, p, "/prefix/share/vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json") or
                std.mem.eql(u8, p, "/prefix/lib/libvirglrenderer.1.dylib");
        }
    };
    var buf: [256]u8 = undefined;
    const exe = "/Applications/Bobrvm.app/Contents/MacOS/Bobrvm";

    try std.testing.expectEqualStrings(
        "/Applications/Bobrvm.app/Contents/Helpers/virgl_render_server",
        resolveRenderServerPathWith(&buf, exe, "/prefix", Mock.bundleOnly).?,
    );
    try std.testing.expectEqualStrings(
        "/Applications/Bobrvm.app/Contents/Resources/vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json",
        resolveIcdPathWith(&buf, exe, "/prefix", Mock.bundleOnly).?,
    );
    try std.testing.expectEqualStrings(
        "/Applications/Bobrvm.app/Contents/Frameworks/libvirglrenderer.1.dylib",
        resolveVirglLibraryPathWith(&buf, exe, "/prefix", Mock.bundleOnly).?,
    );
    try std.testing.expectEqualStrings(
        "/Applications/Bobrvm.app/Contents/Frameworks",
        resolveFrameworksDirWith(&buf, exe, Mock.bundleOnly).?,
    );
}

test "Venus runtime discovery falls back to CLI prefix then configured virgl_prefix" {
    const Mock = struct {
        fn prefixOnly(p: [:0]const u8) bool {
            return std.mem.eql(u8, p, "/custom/prefix/libexec/virgl_render_server") or
                std.mem.eql(u8, p, "/custom/prefix/share/vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json") or
                std.mem.eql(u8, p, "/custom/prefix/lib/libvirglrenderer.1.dylib");
        }
        fn cliSibling(p: [:0]const u8) bool {
            return std.mem.eql(u8, p, "/opt/bobrvm/libexec/virgl_render_server") or
                std.mem.eql(u8, p, "/opt/bobrvm/share/vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json") or
                std.mem.eql(u8, p, "/opt/bobrvm/lib/libvirglrenderer.1.dylib");
        }
        fn none(_: [:0]const u8) bool {
            return false;
        }
    };
    var buf: [256]u8 = undefined;

    try std.testing.expectEqualStrings(
        "/custom/prefix/libexec/virgl_render_server",
        resolveRenderServerPathWith(&buf, "/Applications/Bobrvm.app/Contents/MacOS/Bobrvm", "/custom/prefix", Mock.prefixOnly).?,
    );
    try std.testing.expectEqualStrings(
        "/custom/prefix/share/vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json",
        resolveIcdPathWith(&buf, "/Applications/Bobrvm.app/Contents/MacOS/Bobrvm", "/custom/prefix", Mock.prefixOnly).?,
    );
    try std.testing.expectEqualStrings(
        "/custom/prefix/lib/libvirglrenderer.1.dylib",
        resolveVirglLibraryPathWith(&buf, "/Applications/Bobrvm.app/Contents/MacOS/Bobrvm", "/custom/prefix", Mock.prefixOnly).?,
    );
    try std.testing.expectEqual(
        @as(?[:0]const u8, null),
        resolveFrameworksDirWith(&buf, "/Applications/Bobrvm.app/Contents/MacOS/Bobrvm", Mock.prefixOnly),
    );

    try std.testing.expectEqualStrings(
        "/opt/bobrvm/libexec/virgl_render_server",
        resolveRenderServerPathWith(&buf, "/opt/bobrvm/bin/bobrvm", "/custom/prefix", Mock.cliSibling).?,
    );
    try std.testing.expectEqualStrings(
        "/opt/bobrvm/share/vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json",
        resolveIcdPathWith(&buf, "/opt/bobrvm/bin/bobrvm", "/custom/prefix", Mock.cliSibling).?,
    );
    try std.testing.expectEqualStrings(
        "/opt/bobrvm/lib/libvirglrenderer.1.dylib",
        resolveVirglLibraryPathWith(&buf, "/opt/bobrvm/bin/bobrvm", "/custom/prefix", Mock.cliSibling).?,
    );

    try std.testing.expectEqual(
        @as(?[:0]const u8, null),
        resolveRenderServerPathWith(&buf, null, "/missing", Mock.none),
    );
    try std.testing.expectEqual(
        @as(?[:0]const u8, null),
        resolveIcdPathWith(&buf, null, "/missing", Mock.none),
    );
}
