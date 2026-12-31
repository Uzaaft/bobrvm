//! Virtio GPU 2D scanout from virtio 1.2 section 5.7.
//!
//! The device processes descriptor chains directly from guest memory. The
//! guest DRM driver renders into resources backed by guest pages,
//! transfers them to a host copy, and flushes; the host presents the scanout.
//!
//! Queues:
//!   0: controlq (commands and responses)
//!   1: cursorq (cursor updates)

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const callback_binding = @import("../callback.zig");
const config_policy = @import("../config.zig");
const global = @import("../global.zig");
const GuestMemory = @import("../guest_memory.zig").GuestMemory;
const scatter_gather = @import("../backing.zig");
const mmio = @import("mmio.zig");
const ring = @import("ring.zig");
const virgl = @import("../gpu/virgl/main.zig");
const gpu_virglrenderer = @import("build_options").gpu_virglrenderer;
const gpu_module = if (builtin.os.tag == .macos)
    @import("../gpu/main.zig")
else if (gpu_virglrenderer)
    @import("../gpu/virglrenderer.zig")
else
    @import("../gpu/stub.zig");
const iosurface = @import("../gpu/iosurface.zig");

pub const FrameReady = callback_binding.Binding0(void);
pub const FenceWake = callback_binding.Binding0(void);

/// Set by BOBRVM_TRACE_GPU=1 (0 = unchecked, 1 = on, 2 = off).
var trace_commands = std.atomic.Value(u8).init(0);

/// Venus (KosmicKrisp) GPU backend, opt-in via `-Dgpu-venus`. When disabled the
/// import resolves to a stub so nothing links virglrenderer and the default
/// build is unchanged; all venus code below sits behind `if (comptime gpu_venus)`.
const gpu_venus = @import("build_options").gpu_venus;
const venus = if (gpu_venus) @import("../gpu/venus.zig") else struct {
    pub const Host = struct { initialized: bool = false };
    pub const FenceEvent = struct {
        ctx_id: u32,
        ring_idx: u32,
        fence_id: u64,
        per_context: bool,
    };
    pub const CAPSET_VENUS: u32 = 4;
    pub const iovec = extern struct { base: ?[*]u8, len: usize };
    pub const BLOB_MEM_GUEST: u32 = 1;
    pub const BLOB_MEM_HOST3D: u32 = 2;
    pub const BLOB_MEM_HOST3D_GUEST: u32 = 3;
    pub const BLOB_FD_TYPE_SHM: u32 = 3;
};

const log = std.log.scoped(.virtio_gpu);

/// GPU feature bits.
pub const Features = struct {
    pub const VIRGL: u64 = 1 << 0;
    pub const EDID: u64 = 1 << 1;
    pub const RESOURCE_UUID: u64 = 1 << 2;
    pub const RESOURCE_BLOB: u64 = 1 << 3;
    pub const CONTEXT_INIT: u64 = 1 << 4;
};

/// GPU command types.
pub const CmdType = enum(u32) {
    // 2D commands
    get_display_info = 0x0100,
    resource_create_2d = 0x0101,
    resource_unref = 0x0102,
    set_scanout = 0x0103,
    resource_flush = 0x0104,
    transfer_to_host_2d = 0x0105,
    resource_attach_backing = 0x0106,
    resource_detach_backing = 0x0107,
    get_capset_info = 0x0108,
    get_capset = 0x0109,
    get_edid = 0x010a,
    resource_assign_uuid = 0x010b,
    // Blob resources (VIRTIO_GPU_F_RESOURCE_BLOB) — required by Venus. Note the
    // create/set-scanout blob commands live in the 2D opcode range.
    resource_create_blob = 0x010c,
    set_scanout_blob = 0x010d,

    // 3D commands
    ctx_create = 0x0200,
    ctx_destroy = 0x0201,
    ctx_attach_resource = 0x0202,
    ctx_detach_resource = 0x0203,
    resource_create_3d = 0x0204,
    transfer_to_host_3d = 0x0205,
    transfer_from_host_3d = 0x0206,
    submit_3d = 0x0207,
    resource_map_blob = 0x0208,
    resource_unmap_blob = 0x0209,

    // Cursor commands
    update_cursor = 0x0300,
    move_cursor = 0x0301,

    // Response types (success)
    resp_ok_nodata = 0x1100,
    resp_ok_display_info = 0x1101,
    resp_ok_capset_info = 0x1102,
    resp_ok_capset = 0x1103,
    resp_ok_edid = 0x1104,
    resp_ok_resource_uuid = 0x1105,
    // MUST be 0x1106: the spec inserts OK_RESOURCE_UUID at 0x1105 between EDID
    // and MAP_INFO. Getting this wrong makes the guest's RESOURCE_MAP_BLOB
    // callback set map_state=STATE_ERR → virtio_gpu_vram_mmap returns -EINVAL →
    // Venus "failed to allocate/map ring shmem". (The long-hunted mmap bug.)
    resp_ok_map_info = 0x1106,

    // Response types (error)
    resp_err_unspec = 0x1200,
    resp_err_out_of_memory = 0x1201,
    resp_err_invalid_scanout_id = 0x1202,
    resp_err_invalid_resource_id = 0x1203,
    resp_err_invalid_context_id = 0x1204,
    resp_err_invalid_parameter = 0x1205,

    _,
};

/// Control header (common to all commands).
pub const CtrlHeader = extern struct {
    type: u32,
    flags: u32 = 0,
    fence_id: u64 = 0,
    ctx_id: u32 = 0,
    ring_idx: u8 = 0,
    _padding: [3]u8 = .{ 0, 0, 0 },
};

/// FLAG_FENCE: the driver requests a fence; the response must carry
/// the fence_id back with FLAG_FENCE set.
pub const FLAG_FENCE: u32 = 1 << 0;
/// FLAG_INFO_RING_IDX: per-context timeline fence identified by (ctx_id, ring_idx).
pub const FLAG_INFO_RING_IDX: u32 = 1 << 1;

const PendingFence = struct {
    head: u16,
    written: u32,
    fence_id: u64,
    ctx_id: u32,
    ring_idx: u32,
    per_context: bool,
};

const FenceRequest = struct {
    fence_id: u64,
    ctx_id: u32,
    ring_idx: u32,
    per_context: bool,
};

const CommandOutcome = struct {
    written: u32,
    venus_fence: ?FenceRequest = null,
};

/// Rectangle.
pub const Rect = extern struct {
    x: u32 = 0,
    y: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
};

/// Display info (per scanout).
pub const DisplayOne = extern struct {
    r: Rect = .{},
    enabled: u32 = 0,
    flags: u32 = 0,
};

/// Display info response.
pub const DisplayInfoResp = extern struct {
    header: CtrlHeader,
    pmodes: [16]DisplayOne = @as([16]DisplayOne, @splat(.{})),
};

pub const ResourceCreate2D = extern struct {
    header: CtrlHeader,
    resource_id: u32,
    format: u32,
    width: u32,
    height: u32,
};

pub const ResourceUnref = extern struct {
    header: CtrlHeader,
    resource_id: u32,
    _padding: u32 = 0,
};

pub const SetScanout = extern struct {
    header: CtrlHeader,
    r: Rect,
    scanout_id: u32,
    resource_id: u32,
};

pub const CursorPos = extern struct {
    scanout_id: u32,
    x: u32,
    y: u32,
    _padding: u32 = 0,
};

/// Shared layout for both UPDATE_CURSOR and MOVE_CURSOR (arrives on the
/// cursor virtqueue, not the control queue). MOVE_CURSOR sends resource_id=0
/// to mean "keep the current cursor image, just reposition it".
pub const UpdateCursor = extern struct {
    header: CtrlHeader,
    pos: CursorPos,
    resource_id: u32,
    hot_x: u32,
    hot_y: u32,
    _padding: u32 = 0,
};

pub const ResourceFlush = extern struct {
    header: CtrlHeader,
    r: Rect,
    resource_id: u32,
    _padding: u32 = 0,
};

pub const TransferToHost2D = extern struct {
    header: CtrlHeader,
    r: Rect,
    offset: u64,
    resource_id: u32,
    _padding: u32 = 0,
};

/// Memory entry for attach backing.
pub const MemEntry = extern struct {
    addr: u64,
    length: u32,
    _padding: u32 = 0,
};

const BackingReader = scatter_gather.Reader(MemEntry);

const BackingEntries = union(enum) {
    empty,
    single: MemEntry,
    pair: [2]MemEntry,
    multiple: std.ArrayListUnmanaged(MemEntry),

    fn deinit(self: *BackingEntries, alloc: Allocator) void {
        assert(@sizeOf(MemEntry) == 16);
        assert(@alignOf(MemEntry) >= @alignOf(u64));
        if (self.* == .multiple) self.multiple.deinit(alloc);
        self.* = .empty;
    }

    fn items(self: *const BackingEntries) []const MemEntry {
        assert(@sizeOf(MemEntry) == 16);
        assert(@alignOf(MemEntry) >= @alignOf(u64));
        return switch (self.*) {
            .empty => &.{},
            .single => |*entry| @as(*const [1]MemEntry, @ptrCast(entry))[0..],
            .pair => |*entries| entries,
            .multiple => |*list| list.items,
        };
    }

    fn replace(
        self: *BackingEntries,
        alloc: Allocator,
        bytes: []const u8,
        count: u32,
    ) Allocator.Error!void {
        assert(count > 0);
        assert(bytes.len >= @as(usize, count) * @sizeOf(MemEntry));

        // Coalesce physically contiguous runs of guest backing pages into large
        // extents so 1080p/4K 2D transfers copy in bulk instead of per-4KiB page.
        var inline_runs: [2]MemEntry = undefined;
        var inline_len: usize = 0;
        var spill: ?std.ArrayListUnmanaged(MemEntry) = null;
        errdefer if (spill) |*list| list.deinit(alloc);

        // Reuse existing heap buffer if already `.multiple`.
        const had_multiple = self.* == .multiple;
        if (had_multiple) {
            self.multiple.clearRetainingCapacity();
        }

        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const offset = @as(usize, i) * @sizeOf(MemEntry);
            const entry = std.mem.bytesToValue(
                MemEntry,
                bytes[offset..][0..@sizeOf(MemEntry)],
            );
            if (entry.length == 0) continue;

            if (had_multiple) {
                if (self.multiple.items.len > 0) {
                    const last = &self.multiple.items[self.multiple.items.len - 1];
                    if (canMergeEntries(last.*, entry)) {
                        last.length += entry.length;
                        continue;
                    }
                }
                try self.multiple.append(alloc, entry);
            } else if (spill) |*list| {
                if (list.items.len > 0) {
                    const last = &list.items[list.items.len - 1];
                    if (canMergeEntries(last.*, entry)) {
                        last.length += entry.length;
                        continue;
                    }
                }
                try list.append(alloc, entry);
            } else {
                if (inline_len > 0 and canMergeEntries(inline_runs[inline_len - 1], entry)) {
                    inline_runs[inline_len - 1].length += entry.length;
                    continue;
                }
                if (inline_len < inline_runs.len) {
                    inline_runs[inline_len] = entry;
                    inline_len += 1;
                } else {
                    var list: std.ArrayListUnmanaged(MemEntry) = .empty;
                    errdefer list.deinit(alloc);
                    try list.ensureTotalCapacity(alloc, @min(count, 64));
                    list.appendAssumeCapacity(inline_runs[0]);
                    list.appendAssumeCapacity(inline_runs[1]);
                    try list.append(alloc, entry);
                    spill = list;
                }
            }
        }

        if (had_multiple) {
            if (self.multiple.items.len == 0) {
                self.deinit(alloc);
            }
            return;
        }
        if (spill) |list| {
            self.deinit(alloc);
            self.* = .{ .multiple = list };
            return;
        }
        self.deinit(alloc);
        switch (inline_len) {
            0 => self.* = .empty,
            1 => self.* = .{ .single = inline_runs[0] },
            2 => self.* = .{ .pair = inline_runs },
            else => unreachable,
        }
    }

    fn canMergeEntries(prev: MemEntry, next: MemEntry) bool {
        const end = std.math.add(u64, prev.addr, prev.length) catch return false;
        if (end != next.addr) return false;
        _ = std.math.add(u32, prev.length, next.length) catch return false;
        return true;
    }
};

pub const ResourceAttachBacking = extern struct {
    header: CtrlHeader,
    resource_id: u32,
    nr_entries: u32,
};

/// virtio_gpu_resource_create_blob (followed by nr_entries × MemEntry).
pub const ResourceCreateBlob = extern struct {
    header: CtrlHeader,
    resource_id: u32,
    blob_mem: u32,
    blob_flags: u32,
    nr_entries: u32,
    blob_id: u64,
    size: u64,
};

/// virtio_gpu_set_scanout_blob: a compositor page-flipping a blob resource
/// (what niri/wlroots do once GBM allocates scanout buffers as blobs).
pub const SetScanoutBlob = extern struct {
    header: CtrlHeader,
    r: Rect,
    scanout_id: u32,
    resource_id: u32,
    width: u32,
    height: u32,
    format: u32,
    _padding: u32 = 0,
    strides: [4]u32,
    offsets: [4]u32,
};

/// What we know about a live blob resource, recorded at create time so the
/// scanout path can tell where its pixels actually live.
pub const BlobMeta = struct {
    /// VIRTIO_GPU_BLOB_MEM_*: 1 = guest RAM (presentable by gathering the
    /// backing iovecs), 2 = host3d (pixels inside the host Vulkan driver),
    /// 3 = host3d with guest backing.
    blob_mem: u32,
    blob_flags: u32,
    size: u64,
};

/// virtio_gpu_resource_map_blob.
pub const ResourceMapBlob = extern struct {
    header: CtrlHeader,
    resource_id: u32,
    _padding: u32 = 0,
    offset: u64,
};

/// virtio_gpu_resp_map_info.
pub const MapInfoResp = extern struct {
    header: CtrlHeader,
    map_info: u32,
    _padding: u32 = 0,
};

/// A live blob→guest-PA mapping in the host-visible window, retaining the host
/// virtual pointer so SET_SCANOUT_BLOB can read pixels without remapping.
pub const MapRecord = struct {
    pa: u64,
    size: usize,
    host_ptr: [*]u8 = undefined,
    host_size: u64 = 0,
};

/// Host-only mapping opened for a HOST3D scanout blob not mapped into guest PA.
pub const HostBlobMap = struct {
    ptr: [*]u8,
    size: u64,
};

/// One slot of the double-buffered presentation surface for SET_SCANOUT_BLOB.
const BlobScanoutBuffer = struct {
    data: []u8 = &.{},
    surface: ?iosurface.IOSurface = null,
    width: u32 = 0,
    height: u32 = 0,

    fn deinit(self: *BlobScanoutBuffer, alloc: Allocator) void {
        if (self.surface) |surf| {
            surf.release();
        } else if (self.data.len > 0) {
            alloc.free(self.data);
        }
        self.* = .{};
    }

    fn ensure(self: *BlobScanoutBuffer, alloc: Allocator, width: u32, height: u32) bool {
        if (width == 0 or height == 0) return false;
        if (self.width == width and self.height == height and self.data.len > 0) return true;
        self.deinit(alloc);
        const row_bytes = std.math.mul(usize, @as(usize, width), Resource2D.BYTES_PER_PIXEL) catch
            return false;
        const size = std.math.mul(usize, row_bytes, @as(usize, height)) catch return false;
        if (iosurface.IOSurface.createBGRA(width, height)) |surf| {
            self.surface = surf;
            self.data = surf.pixels(size);
            self.width = width;
            self.height = height;
            return true;
        }
        const buf = alloc.alloc(u8, size) catch return false;
        self.data = buf;
        self.width = width;
        self.height = height;
        return true;
    }
};

/// Count of traced partial transfer_to_host_3d commands (see cmdTransferToHost3D).
var transfer_traces: u32 = 0;

pub const ResourceDetachBacking = extern struct {
    header: CtrlHeader,
    resource_id: u32,
    _padding: u32 = 0,
};

pub const CtxCreate = extern struct {
    header: CtrlHeader,
    nlen: u32,
    context_init: u32,
    debug_name: [64]u8 = @as([64]u8, @splat(0)),
};

pub const CtxResource = extern struct {
    header: CtrlHeader,
    resource_id: u32,
    _padding: u32 = 0,
};

pub const ResourceCreate3D = extern struct {
    header: CtrlHeader,
    resource_id: u32,
    target: u32,
    format: u32,
    bind: u32,
    width: u32,
    height: u32,
    depth: u32,
    array_size: u32,
    last_level: u32,
    nr_samples: u32,
    flags: u32,
    _padding: u32 = 0,
};

pub const Submit3D = extern struct {
    header: CtrlHeader,
    size: u32,
    _padding: u32 = 0,
};

/// virtio_gpu_box: a 3D region (for buffers, x/w are the byte offset/length).
pub const Box = extern struct {
    x: u32,
    y: u32,
    z: u32,
    w: u32,
    h: u32,
    d: u32,
};

/// virtio_gpu_transfer_host_3d.
pub const TransferHost3D = extern struct {
    header: CtrlHeader,
    box: Box,
    offset: u64,
    resource_id: u32,
    level: u32,
    stride: u32,
    layer_stride: u32,
};

pub const GetCapsetInfo = extern struct {
    header: CtrlHeader,
    capset_index: u32,
    _padding: u32 = 0,
};

pub const CapsetInfoResp = extern struct {
    header: CtrlHeader,
    capset_id: u32,
    capset_max_version: u32,
    capset_max_size: u32,
    _padding: u32 = 0,
};

pub const GetCapset = extern struct {
    header: CtrlHeader,
    capset_id: u32,
    capset_version: u32,
};

pub const GetEdid = extern struct {
    header: CtrlHeader,
    scanout: u32,
    _padding: u32 = 0,
};

pub const RespEdid = extern struct {
    header: CtrlHeader,
    size: u32,
    _padding: u32 = 0,
    edid: [1024]u8 = @as([1024]u8, @splat(0)),
};

/// Synthesize a minimal EDID 1.4 base block whose preferred (detailed)
/// timing is `width`x`height` @ 60 Hz with CVT-reduced-blanking-style
/// intervals. The DTD's active-pixel fields are 12-bit and its pixel clock
/// is a u16 in 10 kHz units, so oversized modes are clamped there — the
/// guest still learns the true size from GET_DISPLAY_INFO, which the Linux
/// driver prefers for its added mode.
pub fn buildEdid(width: u32, height: u32, out: *[128]u8) void {
    @memset(out, 0);

    // Header + vendor/product. Manufacturer id "BBR" (5 bits/letter, A=1).
    out[0..8].* = .{ 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00 };
    const mfg: u16 = (2 << 10) | (2 << 5) | 18; // B, B, R
    out[8] = @truncate(mfg >> 8);
    out[9] = @truncate(mfg);
    out[10] = 0x01; // product code 1 (LE)
    out[17] = 34; // model year 2024 (deterministic; year = 1990 + n)
    out[18] = 1; // EDID version
    out[19] = 4; // EDID revision
    out[20] = 0xA5; // digital input, 8 bits per color
    // Physical size in cm assuming ~96 DPI (px * 25.4 / 96 / 10).
    const w_mm: u32 = width * 254 / 960;
    const h_mm: u32 = height * 254 / 960;
    out[21] = @truncate(@min(w_mm / 10, 255));
    out[22] = @truncate(@min(h_mm / 10, 255));
    out[23] = 120; // gamma 2.2 (x100 - 100)
    out[24] = 0x06; // features: preferred timing is native, sRGB default
    // sRGB chromaticity coordinates (same block QEMU emits).
    out[25..35].* = .{ 0xEE, 0x91, 0xA3, 0x54, 0x4C, 0x99, 0x26, 0x0F, 0x50, 0x54 };
    // Standard timings: all unused.
    @memset(out[38..54], 0x01);

    // Detailed timing descriptor (bytes 54-71): the preferred mode.
    const ha: u32 = @min(width, 4095);
    const va: u32 = @min(height, 4095);
    const hblank: u32 = 160; // CVT-RB horizontal blanking
    const vblank: u32 = 30;
    const clock_10khz: u32 = @min(
        (ha + hblank) * (va + vblank) * 60 / 10_000,
        std.math.maxInt(u16),
    );
    const dtd = out[54..72];
    dtd[0] = @truncate(clock_10khz);
    dtd[1] = @truncate(clock_10khz >> 8);
    dtd[2] = @truncate(ha);
    dtd[3] = @truncate(hblank);
    dtd[4] = @truncate(((ha >> 8) << 4) | (hblank >> 8));
    dtd[5] = @truncate(va);
    dtd[6] = @truncate(vblank);
    dtd[7] = @truncate(((va >> 8) << 4) | (vblank >> 8));
    dtd[8] = 48; // hsync offset
    dtd[9] = 32; // hsync width
    dtd[10] = (3 << 4) | 5; // vsync offset 3, width 5
    dtd[11] = 0; // no high bits for the sync values above
    dtd[12] = @truncate(@min(w_mm, 4095));
    dtd[13] = @truncate(@min(h_mm, 4095));
    dtd[14] = @truncate(((@min(w_mm, 4095) >> 8) << 4) | (@min(h_mm, 4095) >> 8));
    dtd[17] = 0x1E; // digital separate sync, +hsync +vsync

    // Descriptor 2 (bytes 72-89): display name. 3 + 4: dummy descriptors.
    out[72..77].* = .{ 0x00, 0x00, 0x00, 0xFC, 0x00 };
    out[77..90].* = "bobrvm\n      ".*;
    out[90..94].* = .{ 0x00, 0x00, 0x00, 0x10 };
    out[108..112].* = .{ 0x00, 0x00, 0x00, 0x10 };

    // No extension blocks; checksum makes the block sum to 0 mod 256.
    var sum: u8 = 0;
    for (out[0..127]) |b| sum +%= b;
    out[127] = 0 -% sum;
}

/// Capset ids (VIRTIO_GPU_CAPSET_*).
pub const CAPSET_VIRGL: u32 = 1;
pub const CAPSET_VENUS: u32 = 4;
pub const CAPSET_VIRGL2: u32 = 2;

/// Capset blob sizes (virgl_caps_v1/v2 from virglrenderer). The kernel
/// transports these opaquely to mesa; sizes must be honest, contents
/// grow as the translator does.
pub const CAPS_V1_SIZE: u32 = 308;
pub const CAPS_V2_SIZE: u32 = 1408;

/// Display-changed event bit for config.events_read
/// (VIRTIO_GPU_EVENT_DISPLAY): tells the guest to re-query display info.
pub const EVENT_DISPLAY: u32 = 1 << 0;

/// GPU config space.
pub const Config = extern struct {
    events_read: u32 = 0,
    events_clear: u32 = 0,
    num_scanouts: u32 = 1,
    num_capsets: u32 = 0,
};

/// A 2D resource: host pixel copy + guest backing pages.
pub const Resource2D = struct {
    id: u32,
    format: u32,
    width: u32,
    height: u32,
    /// Host copy of the pixels (width * height * 4). When `surface` is set this
    /// slice aliases the IOSurface's memory rather than a heap allocation.
    host_data: []u8,
    /// IOSurface backing `host_data`, if the zero-copy scanout path is active.
    /// Present means the render thread can wrap an MTLTexture over these pixels
    /// directly, skipping the per-frame CPU->GPU upload.
    surface: ?iosurface.IOSurface = null,
    /// Guest backing pages (scatter-gather).
    entries: BackingEntries,

    pub const BYTES_PER_PIXEL: u32 = 4;

    pub fn stride(self: *const Resource2D) u32 {
        return self.width * BYTES_PER_PIXEL;
    }

    /// Release the pixel storage — either the IOSurface or the heap buffer.
    pub fn freePixels(self: *const Resource2D, alloc: Allocator) void {
        if (self.surface) |surf| surf.release() else alloc.free(self.host_data);
    }
};

/// GPU device.
pub const Gpu = struct {
    alloc: Allocator,
    transport: *mmio.Transport,
    config: Config,

    /// Shadow avail-ring cursors for the two queues.
    ctrl_last_avail: u16,
    cursor_last_avail: u16,
    control_commands: std.atomic.Value(u64),

    /// 2D resources.
    resources: std.AutoHashMap(u32, Resource2D),
    memory_bytes_limit: u64,
    memory_bytes_used: u64,

    /// Guards resource host_data lifetime + scanout id: the vCPU thread
    /// mutates while the renderer thread reads via lockScanout.
    scanout_mutex: std.Io.Mutex,

    /// Current scanout.
    scanout_resource_id: u32,

    /// Scanout sub-rectangle within the scanout resource. Linux fbdev
    /// re-modesets to a smaller mode by scanning a sub-rect of the SAME
    /// framebuffer resource (the fb buffer can never grow), so honoring
    /// r is what makes resize-to-fit real for console guests. Zero
    /// width/height = present the whole resource.
    scanout_rect: Rect = .{},

    /// Bumped each time the scanout content changes (flush of the scanout
    /// resource). The renderer compares this to skip re-presenting an
    /// unchanged frame — no upload, no blit, no drawable for idle vsyncs.
    frame_generation: u64,
    /// Combined framebuffer/cursor generation for the display-link producer.
    /// Reading this atomic lets an idle display tick avoid waking the renderer.
    presentation_generation: std.atomic.Value(u64),

    /// Display dimensions.
    display_width: u32,
    display_height: u32,

    /// Boot-time display dimensions = the guest fbdev framebuffer's size,
    /// which can never grow. Hotplug resizes are clamped to this so the
    /// advertised mode always fits (see setDisplaySize/resizeDisplay).
    boot_display_width: u32 = 1280,
    boot_display_height: u32 = 800,

    /// Guest memory accessor.
    guest_memory: ?GuestMemory,
    /// Linear framebuffer in guest RAM configured through fw_cfg "etc/ramfb";
    /// when set it replaces the virtio scanout as the presented image.
    ramfb: ?Ramfb,

    /// Frame ready callback (scanout resource was flushed).
    frame_ready: ?FrameReady,

    /// 3D (virgl) support: guest contexts + resources + command decode.
    virgl_enabled: bool,
    gpu_device: gpu_module.GpuDevice,
    /// Guest backing pages for 3D resources (buffers/textures), keyed by
    /// resource id. 3D resources live in gpu_device, not self.resources, so
    /// their backing is tracked here rather than on a Resource2D.
    backing3d: std.AutoHashMap(u32, BackingEntries),
    /// Conservative allocation charge for each guest-created 3D resource.
    resource3d_bytes: std.AutoHashMap(u32, u64),
    /// Readback of a host-rendered 3D scanout, so the present path can display
    /// GPU output as BGRA pixels when direct sharing is unavailable.
    scanout3d_data: []u8 = &.{},
    /// Grow-only scratch storage used to gather scattered guest texture data
    /// before a synchronous host-GPU upload.
    transfer3d_staging: []u8 = &.{},
    scanout3d_w: u32 = 0,
    scanout3d_h: u32 = 0,
    /// True once a flush found the 3D scanout target IOSurface-backed, so the
    /// readback into scanout3d_data is skipped. The surface ref itself is NOT
    /// cached — scanout() re-derives it live from the (mutex-guarded) target so
    /// a destroyed/recreated target can never leave a dangling ref behind.
    scanout3d_direct: bool = false,
    /// Preserve a readback alongside direct-present for non-Metal consumers.
    cpu_scanout_required: std.atomic.Value(bool) = .init(false),
    /// Count of submit_3d commands seen (used to log the first few for
    /// bring-up diagnostics without flooding the log).
    submit3d_seen: u32 = 0,

    /// Venus backend (opt-in, `-Dgpu-venus`). `venus_host` is the process
    /// virglrenderer(venus) instance (null if unavailable); `venus_contexts`
    /// tracks which guest ctx_ids were created as Venus contexts so their
    /// submit_3d streams route to venus rather than the legacy translator.
    venus_host: ?venus.Host = null,
    venus_contexts: std.AutoHashMap(u32, void),
    /// Guest-backing iovec arrays for Venus blob resources, keyed by resource
    /// id. virglrenderer holds the pointer for the resource's lifetime, so the
    /// array must outlive create_blob and is freed on unref.
    venus_blobs: std.AutoHashMap(u32, []venus.iovec),
    /// Per-blob metadata (blob_mem etc.), recorded at create time so the
    /// scanout-blob path knows where a flipped buffer's pixels live.
    blob_meta: std.AutoHashMap(u32, BlobMeta),
    /// Guest scatter-gather backing entries for BLOB_MEM_GUEST / HOST3D_GUEST
    /// resources, used to gather pixels on SET_SCANOUT_BLOB / RESOURCE_FLUSH.
    blob_backing: std.AutoHashMap(u32, BackingEntries),
    /// Most recent SET_SCANOUT_BLOB, for the venus present path.
    scanout_blob: ?SetScanoutBlob = null,
    /// Double-buffered BGRA presentation surface for SET_SCANOUT_BLOB so guest
    /// updates write into the back slot while the renderer blits the front slot.
    scanout_blob_buffers: [2]BlobScanoutBuffer = .{ .{}, .{} },
    scanout_blob_front: u1 = 0,
    scanout_blob_valid: bool = false,
    /// Reusable single-row scratch buffer for guest-blob row gathering.
    scanout_blob_row_scratch: []u8 = &.{},

    /// Host-visible memory window (VIRTIO_GPU_SHM_ID_HOST_VISIBLE). Guest maps
    /// host blob memory into [base, base+size) at driver-chosen offsets via
    /// RESOURCE_MAP_BLOB; the machine wires map_fn/unmap_fn to HVF hv_vm_map.
    host_visible_base: u64 = 0,
    host_visible_size: u64 = 0,
    host_visible_map: ?*const fn (userdata: ?*anyopaque, host_ptr: [*]u8, guest_pa: u64, size: usize) bool = null,
    host_visible_unmap: ?*const fn (userdata: ?*anyopaque, guest_pa: u64, size: usize) void = null,
    host_visible_userdata: ?*anyopaque = null,
    /// Active blob→guest-PA mappings (for unmap), keyed by resource id.
    venus_mappings: std.AutoHashMap(u32, MapRecord),
    /// Host-only virglrenderer mappings opened on demand for HOST3D scanout blobs.
    venus_scanout_maps: std.AutoHashMap(u32, HostBlobMap),

    /// Async Venus fence retirement: commands with FLAG_FENCE on a Venus
    /// context defer their used-ring completion until virglrenderer retires
    /// the fence via write_context_fence / write_fence.
    venus_fence_slot: ?usize = null,
    pending_fences: std.ArrayListUnmanaged(PendingFence) = .empty,
    retired_events_mutex: std.Io.Mutex = .init,
    retired_events: std.ArrayListUnmanaged(venus.FenceEvent) = .empty,
    pending_fence_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    fence_wake: ?FenceWake = null,
    fence_thread: ?std.Thread = null,
    fence_stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    fence_poll_mutex: std.Io.Mutex = .init,
    fence_poll_cond: std.Io.Condition = .init,

    /// Hardware cursor state, set via the cursor virtqueue (UPDATE_CURSOR/
    /// MOVE_CURSOR) — separate from the main scanout entirely. The guest
    /// compositor draws the mouse pointer as a cursor plane, not into the
    /// framebuffer, so without this the pointer never appears even though
    /// input events (motion/clicks) are delivered and processed correctly.
    cursor_resource_id: u32 = 0,
    cursor_hot_x: u32 = 0,
    cursor_hot_y: u32 = 0,
    cursor_x: i32 = 0,
    cursor_y: i32 = 0,
    cursor_visible: bool = false,
    /// Bumped on every cursor command so the renderer can redraw on
    /// cursor-only movement even when frame_generation is unchanged.
    cursor_generation: u64 = 0,

    pub const Error = Allocator.Error;
    pub const QUEUE_SIZE: u16 = 256;
    pub const MAX_RESOURCE_DIM: u32 = config_policy.display_dimension_max;
    pub const MAX_BACKING_ENTRIES: u32 = 16384;

    pub fn init(alloc: Allocator, enable_virgl: bool) Error!*Gpu {
        assert(config_policy.gpu_memory_bytes_default >= config_policy.gpu_memory_bytes_min);
        assert(config_policy.gpu_memory_bytes_default <= config_policy.gpu_memory_bytes_max);
        return initWithMemoryLimit(
            alloc,
            enable_virgl,
            config_policy.gpu_memory_bytes_default,
        );
    }

    pub fn initWithMemoryLimit(
        alloc: Allocator,
        enable_virgl: bool,
        memory_bytes_limit: u64,
    ) Error!*Gpu {
        if (trace_commands.load(.acquire) == 0) {
            trace_commands.store(if (std.c.getenv("BOBRVM_TRACE_GPU") != null) 1 else 2, .release);
        }
        assert(memory_bytes_limit >= config_policy.gpu_memory_bytes_min);
        assert(memory_bytes_limit <= config_policy.gpu_memory_bytes_max);
        var gpu_device = if (comptime builtin.os.tag == .linux and gpu_virglrenderer)
            gpu_module.GpuDevice.initWithAcceleration(alloc, enable_virgl)
        else
            gpu_module.GpuDevice.init(alloc);
        errdefer gpu_device.deinit();
        const virgl_active = enable_virgl and gpu_device.supportsAcceleration();

        // VIRTIO_F_VERSION_1 (bit 32) is required for modern virtio-mmio
        const virtio_version_1: u64 = 1 << 32;
        var features = virtio_version_1 | Features.EDID | ring.Features.RING_COMMON;
        if (virgl_active) features |= Features.VIRGL;
        // Venus contexts are selected via the context_init capset id, which
        // needs VIRTIO_GPU_F_CONTEXT_INIT; venus also *requires* blob resources
        // (guest kernel VIRTGPU_PARAM_RESOURCE_BLOB — "kernel param 3").
        if (gpu_venus and virgl_active) features |= Features.CONTEXT_INIT | Features.RESOURCE_BLOB;
        const transport = try mmio.Transport.init(alloc, 16, features, 2); // 16 = GPU device ID
        errdefer transport.deinit(alloc);

        const gpu = try alloc.create(Gpu);
        errdefer alloc.destroy(gpu);

        // Advertise the Venus capset (index 2, id 4) in addition to VIRGL/VIRGL2
        // when the venus host is available.
        const num_capsets: u32 = if (!virgl_active) 0 else if (gpu_venus) 3 else 2;

        gpu.* = .{
            .alloc = alloc,
            .transport = transport,
            .config = .{ .num_capsets = num_capsets },
            .ctrl_last_avail = 0,
            .cursor_last_avail = 0,
            .control_commands = std.atomic.Value(u64).init(0),
            .resources = std.AutoHashMap(u32, Resource2D).init(alloc),
            .memory_bytes_limit = memory_bytes_limit,
            .memory_bytes_used = 0,
            .scanout_mutex = .init,
            .scanout_resource_id = 0,
            .frame_generation = 0,
            .presentation_generation = std.atomic.Value(u64).init(0),
            .display_width = 1280,
            .display_height = 800,
            .guest_memory = null,
            .ramfb = null,
            .frame_ready = null,
            .virgl_enabled = virgl_active,
            .gpu_device = gpu_device,
            .backing3d = std.AutoHashMap(u32, BackingEntries).init(alloc),
            .resource3d_bytes = std.AutoHashMap(u32, u64).init(alloc),
            .scanout3d_data = &.{},
            .transfer3d_staging = &.{},
            .scanout3d_w = 0,
            .scanout3d_h = 0,
            .submit3d_seen = 0,
            .venus_host = null,
            .venus_contexts = std.AutoHashMap(u32, void).init(alloc),
            .venus_blobs = std.AutoHashMap(u32, []venus.iovec).init(alloc),
            .blob_meta = std.AutoHashMap(u32, BlobMeta).init(alloc),
            .blob_backing = std.AutoHashMap(u32, BackingEntries).init(alloc),
            .venus_mappings = std.AutoHashMap(u32, MapRecord).init(alloc),
            .venus_scanout_maps = std.AutoHashMap(u32, HostBlobMap).init(alloc),
        };

        transport.setNotifyCallback(mmio.bindNotify(Gpu, gpu, handleNotify));

        assert(gpu.transport.device_id == 16);

        // Bring up the Venus host (refcounted) if the backend is compiled in. On
        // failure we simply don't advertise a usable venus capset — the guest
        // falls back to the legacy virgl path.
        if (comptime gpu_venus) {
            if (virgl_active) {
                if (venus.acquireHost()) |h| {
                    gpu.venus_host = h.*;
                    gpu.venus_fence_slot = venus.registerFenceListener(onVenusFenceEvent, gpu);
                    log.info("venus GPU backend active (capset {d})", .{CAPSET_VENUS});
                } else {
                    gpu.config.num_capsets = 2; // venus unavailable; VIRGL/VIRGL2 only
                    log.warn("venus backend compiled in but host unavailable; using legacy virgl", .{});
                }
            }
        }

        return gpu;
    }

    pub fn deinit(self: *Gpu) void {
        self.stopFencePoller();
        if (comptime gpu_venus) {
            if (self.venus_fence_slot) |slot| {
                venus.unregisterFenceListener(slot);
                self.venus_fence_slot = null;
            }
        }
        var iter = self.resources.valueIterator();
        while (iter.next()) |res| {
            res.freePixels(self.alloc);
            res.entries.deinit(self.alloc);
        }
        self.memory_bytes_used = 0;
        self.resources.deinit();
        var b3d = self.backing3d.valueIterator();
        while (b3d.next()) |list| list.deinit(self.alloc);
        self.backing3d.deinit();
        self.resource3d_bytes.deinit();
        if (self.scanout3d_data.len > 0) self.alloc.free(self.scanout3d_data);
        if (self.transfer3d_staging.len > 0) self.alloc.free(self.transfer3d_staging);
        if (comptime gpu_venus) {
            if (self.venus_host) |*h| {
                var sm_it = self.venus_scanout_maps.keyIterator();
                while (sm_it.next()) |res_id| {
                    if (!self.venus_mappings.contains(res_id.*)) {
                        h.unmapResource(res_id.*);
                    }
                }
                var map_it = self.venus_mappings.iterator();
                while (map_it.next()) |entry| {
                    if (self.host_visible_unmap) |unmap_fn| {
                        unmap_fn(self.host_visible_userdata, entry.value_ptr.pa, entry.value_ptr.size);
                    }
                    h.unmapResource(entry.key_ptr.*);
                }
                var blob_it = self.venus_blobs.keyIterator();
                while (blob_it.next()) |res_id| {
                    h.unrefResource(res_id.*);
                }
                var ctx_it = self.venus_contexts.keyIterator();
                while (ctx_it.next()) |ctx_id| {
                    h.destroyContext(ctx_id.*);
                }
            }
        }
        self.venus_contexts.deinit();
        {
            var it = self.venus_blobs.valueIterator();
            while (it.next()) |iov| self.alloc.free(iov.*);
            self.venus_blobs.deinit();
            self.blob_meta.deinit();
        }
        {
            var bit = self.blob_backing.valueIterator();
            while (bit.next()) |list| list.deinit(self.alloc);
            self.blob_backing.deinit();
        }
        self.venus_scanout_maps.deinit();
        self.venus_mappings.deinit();
        self.pending_fences.deinit(self.alloc);
        self.retired_events.deinit(self.alloc);
        for (&self.scanout_blob_buffers) |*buf| buf.deinit(self.alloc);
        if (self.scanout_blob_row_scratch.len > 0) self.alloc.free(self.scanout_blob_row_scratch);
        if (comptime gpu_venus) {
            if (self.venus_host != null) {
                self.venus_host = null;
                venus.releaseHost();
            }
        }
        self.gpu_device.deinit();
        self.transport.deinit(self.alloc);
        self.alloc.destroy(self);
    }

    /// Set display dimensions (before guest probes). Also records the boot
    /// ceiling: the guest's fbdev framebuffer is allocated at this size and
    /// can never grow, so later hotplug resizes are clamped to it — a mode
    /// that can't fit the fb leaves the fbdev client with NO usable mode
    /// and it turns the display off (black screen) until a fitting hotplug
    /// arrives.
    pub fn setDisplaySize(self: *Gpu, width: u32, height: u32) void {
        assert(width > 0 and height > 0);
        assert(width <= MAX_RESOURCE_DIM and height <= MAX_RESOURCE_DIM);
        self.display_width = width;
        self.display_height = height;
        self.boot_display_width = width;
        self.boot_display_height = height;
    }

    /// Recreate a 2D resource from snapshot state: a heap-backed pixel copy
    /// (no IOSurface — the renderer re-wraps on the next present) with no
    /// guest backing entries (the guest re-attaches after restore). Replaces
    /// any existing resource with the same id. Used by snapshot restore.
    pub fn restore2dResource(
        self: *Gpu,
        id: u32,
        format: u32,
        width: u32,
        height: u32,
        pixels: []const u8,
    ) Error!void {
        const memory_bytes_without_old = self.memoryBytesWithoutResource(id);
        const memory_bytes_after = std.math.add(
            u64,
            memory_bytes_without_old,
            @intCast(pixels.len),
        ) catch return error.OutOfMemory;
        if (memory_bytes_after > self.memory_bytes_limit) return error.OutOfMemory;
        const host = try self.alloc.alloc(u8, pixels.len);
        errdefer self.alloc.free(host);
        @memcpy(host, pixels);
        if (self.resources.fetchRemove(id)) |old| {
            old.value.freePixels(self.alloc);
            var entries = old.value.entries;
            entries.deinit(self.alloc);
        }
        self.memory_bytes_used = memory_bytes_without_old;
        self.resources.put(id, .{
            .id = id,
            .format = format,
            .width = width,
            .height = height,
            .host_data = host,
            .surface = null,
            .entries = .empty,
        }) catch |err| {
            self.alloc.free(host);
            return err;
        };
        self.memory_bytes_used = memory_bytes_after;
    }

    /// Minimum live-resize dimension: below this guests produce unusable
    /// modes and some fbcon setups wedge.
    pub const MIN_DISPLAY_DIM: u32 = config_policy.display_dimension_min;

    /// Live guest resolution change (host window resized). Updates the
    /// advertised display info, flags VIRTIO_GPU_EVENT_DISPLAY, and raises
    /// the config-change interrupt; the guest re-queries display info and
    /// modesets via DRM hotplug. Caller must hold the machine lock — that
    /// serializes this against the vCPU thread's MMIO/queue processing.
    pub fn resizeDisplay(self: *Gpu, width: u32, height: u32) void {
        // Host-UI input: clamp rather than assert. The upper bound is the
        // BOOT display size — the guest fbdev fb is allocated once at that
        // size and a mode that can't fit it makes the fbdev client disable
        // the display entirely (black screen), so never advertise one.
        const w = std.math.clamp(width, MIN_DISPLAY_DIM, self.boot_display_width);
        const h = std.math.clamp(height, MIN_DISPLAY_DIM, self.boot_display_height);
        if (w != width or h != height) {
            log.info("display resize {}x{} clamped to {}x{} (boot fb ceiling)", .{ width, height, w, h });
        }
        if (w == self.display_width and h == self.display_height) return;

        // Serialize against the renderer thread reading display state.
        self.scanout_mutex.lockUncancelable(global.io());
        self.display_width = w;
        self.display_height = h;
        self.scanout_mutex.unlock(global.io());

        self.config.events_read |= EVENT_DISPLAY;
        self.transport.signalConfigChange();
    }

    /// Set guest memory accessor.
    pub fn setGuestMemory(self: *Gpu, accessor: anytype) void {
        self.guest_memory = switch (@typeInfo(@TypeOf(accessor))) {
            .@"fn", .pointer => GuestMemory.bindGlobal(accessor),
            .@"struct" => accessor,
            else => @compileError("unsupported guest-memory accessor"),
        };
    }

    pub fn setIrqCallback(self: *Gpu, irq: mmio.Irq) void {
        self.transport.setIrqCallback(irq);
    }

    /// Reset transport and relinquish the previous driver's queue rings.
    pub fn reset(self: *Gpu) void {
        self.transport.reset();
        self.ctrl_last_avail = 0;
        self.cursor_last_avail = 0;
        self.pending_fences.clearRetainingCapacity();
        self.pending_fence_count.store(0, .release);
        self.retired_events_mutex.lockUncancelable(global.io());
        self.retired_events.clearRetainingCapacity();
        self.retired_events_mutex.unlock(global.io());
    }

    /// Wire the host-visible memory window (Venus). `map`/`unmap` bridge host
    /// blob memory into the guest window via HVF; this also advertises the
    /// virtio shm region so the guest kernel sets VIRTGPU_PARAM_HOST_VISIBLE.
    pub fn setHostVisible(
        self: *Gpu,
        base: u64,
        size: u64,
        map_fn: *const fn (userdata: ?*anyopaque, host_ptr: [*]u8, guest_pa: u64, size: usize) bool,
        unmap_fn: *const fn (userdata: ?*anyopaque, guest_pa: u64, size: usize) void,
        userdata: ?*anyopaque,
    ) void {
        self.host_visible_base = base;
        self.host_visible_size = size;
        self.host_visible_map = map_fn;
        self.host_visible_unmap = unmap_fn;
        self.host_visible_userdata = userdata;
        // VIRTIO_GPU_SHM_ID_HOST_VISIBLE = 1 (shmid 0 is "undefined").
        self.transport.setShmRegion(1, base, size);
    }

    /// Update the guest physical base of the host-visible SHM window when
    /// firmware or the guest OS relocates the virtio-pci 64-bit SHM BAR.
    pub fn updateHostVisibleBase(self: *Gpu, base: u64) void {
        if (self.host_visible_size == 0) return;
        self.host_visible_base = base;
        self.transport.setShmRegion(1, base, self.host_visible_size);
    }

    /// Set frame ready callback.
    pub fn setFrameCallback(self: *Gpu, frame_ready: FrameReady) void {
        self.frame_ready = frame_ready;
    }

    /// Set wakeup callback fired when async Venus fences need polling on the
    /// vCPU thread (under machine_lock) to retire descriptors into the used ring.
    pub fn setFenceWakeCallback(self: *Gpu, wake: FenceWake) void {
        self.fence_wake = wake;
    }

    /// Retain host-readable pixels even when an IOSurface is available.
    pub fn setCpuScanoutRequired(self: *Gpu, required: bool) void {
        self.cpu_scanout_required.store(required, .release);
    }

    pub fn isCpuScanoutRequired(self: *const Gpu) bool {
        return self.cpu_scanout_required.load(.acquire);
    }

    pub fn presentationGeneration(self: *const Gpu) u64 {
        return self.presentation_generation.load(.acquire);
    }

    pub fn controlCommandCount(self: *const Gpu) u64 {
        return self.control_commands.load(.acquire);
    }

    pub const CursorView = struct {
        /// Cursor sprite pixels (BGRA, same layout as the framebuffer).
        data: []const u8,
        width: u32,
        height: u32,
        hot_x: u32,
        hot_y: u32,
        /// Top-left position in screen coordinates (already includes the
        /// guest's own placement — the renderer just subtracts the hotspot).
        x: i32,
        y: i32,
        /// Bumped on every cursor command; lets the renderer redraw on
        /// cursor-only movement even when the framebuffer hasn't changed.
        generation: u64,
    };

    pub const ScanoutView = struct {
        data: []const u8,
        /// Visible (scanned-out) dimensions — the scanout rect, not
        /// necessarily the full resource.
        width: u32,
        height: u32,
        /// Origin of the scanout rect within the resource.
        src_x: u32 = 0,
        src_y: u32 = 0,
        /// Full resource dimensions (`data`/`surface` layout). Rows are
        /// full_width*4 bytes; the visible rect starts at (src_x, src_y).
        full_width: u32,
        full_height: u32,
        /// Content generation; unchanged means the renderer can skip.
        generation: u64,
        /// IOSurfaceRef backing `data` when the zero-copy path is active; the
        /// renderer wraps a texture over it instead of uploading `data`.
        surface: ?*anyopaque = null,
        cursor: ?CursorView = null,
    };

    fn cursorView(self: *Gpu) ?CursorView {
        if (!self.cursor_visible or self.cursor_resource_id == 0) return null;
        const res = self.resources.get(self.cursor_resource_id) orelse return null;
        return .{
            .data = res.host_data,
            .width = res.width,
            .height = res.height,
            .hot_x = self.cursor_hot_x,
            .hot_y = self.cursor_hot_y,
            .x = self.cursor_x,
            .y = self.cursor_y,
            .generation = self.cursor_generation,
        };
    }

    /// QEMU ramfb geometry: XRGB8888 rows of `stride` bytes at guest
    /// physical `addr`. Bounds are validated by the owner against RAM.
    pub const Ramfb = struct {
        addr: u64,
        width: u32,
        height: u32,
        stride: u32,
    };

    /// Switch presentation to (or away from) a guest-RAM framebuffer.
    pub fn setRamfb(self: *Gpu, config: ?Ramfb) void {
        self.scanout_mutex.lockUncancelable(global.io());
        self.ramfb = config;
        self.frame_generation +%= 1;
        self.scanout_mutex.unlock(global.io());
        _ = self.presentation_generation.fetchAdd(1, .release);
        if (self.frame_ready) |frame_ready| frame_ready.call();
    }

    /// A guest drawing into ramfb produces no events; the owner ticks this
    /// at display rate so presenters re-read the framebuffer.
    pub fn ramfbTick(self: *Gpu) void {
        self.scanout_mutex.lockUncancelable(global.io());
        const active = self.ramfb != null;
        if (active) self.frame_generation +%= 1;
        self.scanout_mutex.unlock(global.io());
        if (!active) return;
        _ = self.presentation_generation.fetchAdd(1, .release);
        if (self.frame_ready) |frame_ready| frame_ready.call();
    }

    fn ramfbView(self: *Gpu, fb: Ramfb) ?ScanoutView {
        const memory = self.guest_memory orelse return null;
        const length = @as(usize, fb.stride) * fb.height;
        const data = memory.get(fb.addr, length) orelse return null;
        return .{
            .data = data,
            .width = fb.width,
            .height = fb.height,
            .full_width = fb.stride / 4,
            .full_height = fb.height,
            .generation = self.frame_generation,
            .cursor = self.cursorView(),
        };
    }

    /// Current scanout pixels (BGRA/XRGB 4 bytes per pixel), or null.
    /// Caller must be on the vCPU thread (unsynchronized).
    pub fn scanout(self: *Gpu) ?ScanoutView {
        if (self.ramfb) |fb| return self.ramfbView(fb);
        if (self.scanout_resource_id == 0) return null;
        // Blob scanout (SET_SCANOUT_BLOB): served from the front slot of the
        // double-buffered BGRA surface populated on flip/flush.
        if (self.scanout_blob) |blob| {
            if (self.scanout_resource_id == blob.resource_id and self.scanout_blob_valid) {
                const front = &self.scanout_blob_buffers[self.scanout_blob_front];
                if (front.width > 0 and front.height > 0 and front.data.len > 0) {
                    var r = self.scanout_rect;
                    if (r.width == 0 or r.height == 0 or
                        r.x +| r.width > front.width or r.y +| r.height > front.height)
                    {
                        r = .{ .x = 0, .y = 0, .width = front.width, .height = front.height };
                    }
                    return .{
                        .data = front.data,
                        .width = r.width,
                        .height = r.height,
                        .src_x = r.x,
                        .src_y = r.y,
                        .full_width = front.width,
                        .full_height = front.height,
                        .generation = self.frame_generation,
                        .surface = if (front.surface) |surf| surf.ref else null,
                        .cursor = self.cursorView(),
                    };
                }
            }
        }
        // 2D scanout: served directly from the resource's host pixels,
        // honoring the scanout rect (fbdev re-modesets to a smaller mode by
        // scanning a sub-rect of the same resource). A zero-sized or
        // out-of-bounds rect falls back to the full resource.
        if (self.resources.get(self.scanout_resource_id)) |res| {
            var r = self.scanout_rect;
            if (r.width == 0 or r.height == 0 or
                r.x +| r.width > res.width or r.y +| r.height > res.height)
            {
                r = .{ .x = 0, .y = 0, .width = res.width, .height = res.height };
            }
            return .{
                .data = res.host_data,
                .width = r.width,
                .height = r.height,
                .src_x = r.x,
                .src_y = r.y,
                .full_width = res.width,
                .full_height = res.height,
                .generation = self.frame_generation,
                .surface = if (res.surface) |surf| surf.ref else null,
                .cursor = self.cursorView(),
            };
        }
        // 3D scanout: present the render target's IOSurface directly when the
        // target is still live and IOSurface-backed, otherwise the readback
        // buffer. Re-derive the ref live (guarded by scanout_mutex) so a
        // destroyed/recreated target yields null here instead of a dangling ref.
        const surf = if (self.scanout3d_direct)
            self.gpu_device.scanoutSurfaceRef(self.scanout_resource_id)
        else
            null;
        if (self.scanout3d_w > 0 and (surf != null or self.scanout3d_data.len > 0)) {
            // 3D scanouts present the full render target (desktop stacks
            // allocate a correctly-sized fb per mode, so rect == full).
            return .{
                .data = self.scanout3d_data,
                .width = self.scanout3d_w,
                .height = self.scanout3d_h,
                .full_width = self.scanout3d_w,
                .full_height = self.scanout3d_h,
                .generation = self.frame_generation,
                .surface = surf,
                .cursor = self.cursorView(),
            };
        }
        return null;
    }

    /// Acquire the scanout for reading from another thread (renderer).
    /// Must be paired with unlockScanout; the view is only valid while
    /// the lock is held.
    pub fn lockScanout(self: *Gpu) ?ScanoutView {
        self.scanout_mutex.lockUncancelable(global.io());
        const view = self.scanout() orelse {
            self.scanout_mutex.unlock(global.io());
            return null;
        };
        return view;
    }

    pub fn unlockScanout(self: *Gpu) void {
        self.scanout_mutex.unlock(global.io());
    }

    // =========================================================================
    // MMIO Interface
    // =========================================================================

    pub fn read(self: *Gpu, offset: u12) u32 {
        if (offset >= @backingInt(mmio.Reg.config)) {
            return self.readConfig(offset - @backingInt(mmio.Reg.config));
        }
        return self.transport.read(offset);
    }

    pub fn write(self: *Gpu, offset: u12, value: u32) void {
        if (offset >= @backingInt(mmio.Reg.config)) {
            self.writeConfig(offset - @backingInt(mmio.Reg.config), value);
            return;
        }
        self.transport.write(offset, value);
    }

    fn readConfig(self: *Gpu, offset: u12) u32 {
        const config_bytes = std.mem.asBytes(&self.config);
        if (offset + 4 <= config_bytes.len) {
            return std.mem.readInt(u32, config_bytes[offset..][0..4], .little);
        }
        return 0;
    }

    fn writeConfig(self: *Gpu, offset: u12, value: u32) void {
        // events_clear is the only writable field
        if (offset == @offsetOf(Config, "events_clear")) {
            self.config.events_read &= ~value;
        }
    }

    fn handleNotify(self: *Gpu, queue_idx: u32) void {
        switch (queue_idx) {
            0 => self.processControlQueue(),
            1 => self.processCursorQueue(),
            else => {},
        }
    }

    /// Poll both queues. Called from the vCPU loop.
    pub fn poll(self: *Gpu) void {
        self.processControlQueue();
        self.processCursorQueue();
    }

    /// Poll virglrenderer for retired Venus fences and complete their deferred
    /// virtio-gpu controlq descriptors (raising the used-buffer IRQ). Called on
    /// the vCPU thread under machine_lock via HostPoll.gpu.
    pub fn pollFences(self: *Gpu) void {
        if (self.pending_fences.items.len == 0) return;
        const qc = self.transport.queues[0];
        const memory = self.guest_memory orelse return;
        var view = ring.QueueView.init(qc, self.transport.negotiatedFeatures(), memory) orelse return;

        self.pollVenusHost();
        self.retirePendingFences(&view);

        if (view.commitUsed()) {
            self.transport.signalUsedBuffer();
        }
        self.syncPendingFenceCount();
    }

    fn onVenusFenceEvent(userdata: ?*anyopaque, event: venus.FenceEvent) void {
        const self: *Gpu = @ptrCast(@alignCast(userdata orelse return));
        self.retired_events_mutex.lockUncancelable(global.io());
        self.retired_events.append(self.alloc, event) catch {};
        self.retired_events_mutex.unlock(global.io());
    }

    fn pollVenusHost(self: *Gpu) void {
        if (comptime gpu_venus) {
            if (self.venus_host) |*h| {
                h.poll();
                var polled_ctxs: [16]u32 = undefined;
                var polled_n: usize = 0;
                for (self.pending_fences.items) |pf| {
                    if (!pf.per_context) continue;
                    var seen = false;
                    for (polled_ctxs[0..polled_n]) |c| {
                        if (c == pf.ctx_id) {
                            seen = true;
                            break;
                        }
                    }
                    if (!seen and polled_n < polled_ctxs.len) {
                        polled_ctxs[polled_n] = pf.ctx_id;
                        polled_n += 1;
                        h.contextPoll(pf.ctx_id);
                    }
                }
            }
        }
    }

    fn retirePendingFences(self: *Gpu, view: *ring.QueueView) void {
        self.retired_events_mutex.lockUncancelable(global.io());
        if (self.retired_events.items.len == 0) {
            self.retired_events_mutex.unlock(global.io());
            return;
        }
        var local_buf: [64]venus.FenceEvent = undefined;
        while (true) {
            const take = @min(self.retired_events.items.len, local_buf.len);
            if (take == 0) break;
            @memcpy(local_buf[0..take], self.retired_events.items[0..take]);
            const remaining = self.retired_events.items.len - take;
            if (remaining > 0) {
                std.mem.copyForwards(
                    venus.FenceEvent,
                    self.retired_events.items[0..remaining],
                    self.retired_events.items[take..],
                );
            }
            self.retired_events.items.len = remaining;
            self.retired_events_mutex.unlock(global.io());

            for (local_buf[0..take]) |ev| {
                self.retireMatchingFences(ev, view);
            }

            self.retired_events_mutex.lockUncancelable(global.io());
        }
        self.retired_events_mutex.unlock(global.io());
    }

    fn retireMatchingFences(self: *Gpu, ev: venus.FenceEvent, view: *ring.QueueView) void {
        var i: usize = 0;
        while (i < self.pending_fences.items.len) {
            const pf = self.pending_fences.items[i];
            const matches = if (ev.per_context)
                pf.per_context and pf.ctx_id == ev.ctx_id and pf.ring_idx == ev.ring_idx and pf.fence_id <= ev.fence_id
            else
                !pf.per_context and pf.fence_id <= ev.fence_id;
            if (matches) {
                view.pushUsed(pf.head, pf.written);
                _ = self.pending_fences.orderedRemove(i);
            } else {
                i += 1;
            }
        }
    }

    fn flushContextFences(self: *Gpu, ctx_id: u32, view: ?*ring.QueueView) void {
        var i: usize = 0;
        while (i < self.pending_fences.items.len) {
            const pf = self.pending_fences.items[i];
            if (pf.ctx_id == ctx_id) {
                if (view) |v| v.pushUsed(pf.head, pf.written);
                _ = self.pending_fences.orderedRemove(i);
            } else {
                i += 1;
            }
        }
    }

    fn syncPendingFenceCount(self: *Gpu) void {
        const count: u32 = @intCast(@min(self.pending_fences.items.len, std.math.maxInt(u32)));
        self.pending_fence_count.store(count, .release);
        if (count > 0) {
            self.ensureFencePollerRunning();
        }
    }

    fn ensureFencePollerRunning(self: *Gpu) void {
        if (self.fence_wake == null) return;
        if (self.fence_thread == null and !self.fence_stop.load(.acquire)) {
            self.fence_thread = std.Thread.spawn(.{}, fencePollerMain, .{self}) catch null;
        }
        self.fence_poll_mutex.lockUncancelable(global.io());
        self.fence_poll_cond.signal(global.io());
        self.fence_poll_mutex.unlock(global.io());
    }

    fn stopFencePoller(self: *Gpu) void {
        self.fence_stop.store(true, .release);
        self.fence_poll_mutex.lockUncancelable(global.io());
        self.fence_poll_cond.broadcast(global.io());
        self.fence_poll_mutex.unlock(global.io());
        if (self.fence_thread) |t| {
            t.join();
            self.fence_thread = null;
        }
    }

    fn fencePollerMain(self: *Gpu) void {
        const io = global.io();
        while (!self.fence_stop.load(.acquire)) {
            if (self.pending_fence_count.load(.acquire) == 0) {
                self.fence_poll_mutex.lockUncancelable(io);
                while (self.pending_fence_count.load(.acquire) == 0 and !self.fence_stop.load(.acquire)) {
                    self.fence_poll_cond.waitUncancelable(io, &self.fence_poll_mutex);
                }
                self.fence_poll_mutex.unlock(io);
                continue;
            }

            if (comptime gpu_venus) {
                if (self.venus_host) |*h| {
                    if (h.pollFd()) |fd| {
                        var pfd = [_]std.posix.pollfd{.{
                            .fd = fd,
                            .events = std.posix.POLL.IN,
                            .revents = 0,
                        }};
                        _ = std.posix.poll(&pfd, 2) catch {};
                    } else {
                        std.Io.Clock.Duration.sleep(.{
                            .raw = .{ .nanoseconds = std.time.ns_per_ms },
                            .clock = .awake,
                        }, io) catch {};
                    }
                } else {
                    std.Io.Clock.Duration.sleep(.{
                        .raw = .{ .nanoseconds = std.time.ns_per_ms },
                        .clock = .awake,
                    }, io) catch {};
                }
            } else {
                std.Io.Clock.Duration.sleep(.{
                    .raw = .{ .nanoseconds = std.time.ns_per_ms },
                    .clock = .awake,
                }, io) catch {};
            }

            if (self.fence_stop.load(.acquire)) break;
            if (self.pending_fence_count.load(.acquire) > 0) {
                if (self.fence_wake) |wake| wake.call();
            }
        }
    }

    // =========================================================================
    // Command Processing
    // =========================================================================

    fn processControlQueue(self: *Gpu) void {
        const qc = self.transport.queues[0];
        const memory = self.guest_memory orelse return;
        var view = ring.QueueView.init(qc, self.transport.negotiatedFeatures(), memory) orelse return;

        if (self.pending_fences.items.len > 0) {
            self.pollVenusHost();
            self.retirePendingFences(&view);
        }

        var chain: ring.Chain = .{};
        var last_avail = self.ctrl_last_avail;
        var processed: u32 = 0;

        outer: while (true) {
            while (last_avail != view.avail_idx and processed < qc.num) : (processed += 1) {
                const head = view.availHead(last_avail) orelse break :outer;
                chain.count = view.collectChain(head, &chain.descs);
                const outcome = self.processCommand(&chain, memory, &view);
                if (outcome.venus_fence) |freq| {
                    if (!self.deferVenusFence(head, outcome.written, freq, &view)) {
                        view.pushUsed(head, outcome.written);
                    }
                } else {
                    view.pushUsed(head, outcome.written);
                }
                last_avail +%= 1;
            }
            if (!view.event_idx) break;
            view.setAvailEvent(last_avail);
            if (processed >= qc.num) break;
            if (view.refreshAvailIdx() == last_avail) break;
        }

        if (self.pending_fences.items.len > 0) {
            self.pollVenusHost();
            self.retirePendingFences(&view);
        }

        self.ctrl_last_avail = last_avail;
        if (view.commitUsed()) {
            self.transport.signalUsedBuffer();
        }
        self.syncPendingFenceCount();
    }

    /// Submit an async fence to virglrenderer for a Venus command. Returns true
    /// if the descriptor has been queued (or already retired into `view`), or
    /// false if fence creation failed and the caller must complete synchronously.
    fn deferVenusFence(
        self: *Gpu,
        head: u16,
        written: u32,
        freq: FenceRequest,
        view: *ring.QueueView,
    ) bool {
        if (comptime gpu_venus) {
            const vh = if (self.venus_host) |*h| h else return false;
            self.pending_fences.append(self.alloc, .{
                .head = head,
                .written = written,
                .fence_id = freq.fence_id,
                .ctx_id = freq.ctx_id,
                .ring_idx = freq.ring_idx,
                .per_context = freq.per_context,
            }) catch return false;

            const created = if (freq.per_context)
                vh.createContextFence(freq.ctx_id, 0, freq.ring_idx, freq.fence_id)
            else
                vh.createFence(@intCast(@as(u32, @truncate(freq.fence_id))), freq.ctx_id);

            created catch {
                _ = self.pending_fences.pop();
                return false;
            };
            self.pollVenusHost();
            self.retirePendingFences(view);
            return true;
        }
        return false;
    }

    fn processCursorQueue(self: *Gpu) void {
        const qc = self.transport.queues[1];
        const memory = self.guest_memory orelse return;
        var view = ring.QueueView.init(qc, self.transport.negotiatedFeatures(), memory) orelse return;

        var descs: [ring.Chain.MAX_CHAIN]ring.Desc = undefined;
        var last_avail = self.cursor_last_avail;
        var processed: u32 = 0;

        // Cursor commands have no response; just consume them.
        outer: while (true) {
            while (last_avail != view.avail_idx and processed < qc.num) : (processed += 1) {
                const head = view.availHead(last_avail) orelse break :outer;
                const count = view.collectChain(head, &descs);
                if (ring.firstReadable(descs[0..count], memory)) |req| {
                    self.handleCursorCommand(req);
                }
                view.pushUsed(head, 0);
                last_avail +%= 1;
            }
            if (!view.event_idx) break;
            view.setAvailEvent(last_avail);
            if (processed >= qc.num) break;
            if (view.refreshAvailIdx() == last_avail) break;
        }

        self.cursor_last_avail = last_avail;
        if (view.commitUsed()) {
            self.transport.signalUsedBuffer();
        }
    }

    /// Apply one cursor command and notify presentation consumers only after
    /// releasing the scanout lock; callbacks can immediately capture a frame.
    fn handleCursorCommand(self: *Gpu, req: []const u8) void {
        if (req.len < @sizeOf(UpdateCursor)) return;
        const cmd = std.mem.bytesToValue(UpdateCursor, req[0..@sizeOf(UpdateCursor)]);
        const cmd_type: CmdType = @fromBackingInt(@intCast(cmd.header.type));

        self.scanout_mutex.lockUncancelable(global.io());
        var changed = false;

        switch (cmd_type) {
            .update_cursor => {
                self.cursor_resource_id = cmd.resource_id;
                self.cursor_hot_x = cmd.hot_x;
                self.cursor_hot_y = cmd.hot_y;
                // Untrusted guest input: a plain @intCast would panic (and
                // take the whole VM down) if the driver ever sends a
                // position that doesn't fit i32 — clamp instead.
                self.cursor_x = std.math.cast(i32, cmd.pos.x) orelse std.math.maxInt(i32);
                self.cursor_y = std.math.cast(i32, cmd.pos.y) orelse std.math.maxInt(i32);
                self.cursor_visible = cmd.resource_id != 0;
                self.cursor_generation +%= 1;
                _ = self.presentation_generation.fetchAdd(1, .release);
                changed = true;
            },
            .move_cursor => {
                self.cursor_x = std.math.cast(i32, cmd.pos.x) orelse std.math.maxInt(i32);
                self.cursor_y = std.math.cast(i32, cmd.pos.y) orelse std.math.maxInt(i32);
                self.cursor_generation +%= 1;
                _ = self.presentation_generation.fetchAdd(1, .release);
                changed = true;
            },
            else => {},
        }
        self.scanout_mutex.unlock(global.io());
        if (changed) {
            if (self.frame_ready) |frame_ready| frame_ready.call();
        }
    }

    /// Execute one command chain; returns bytes written and optional Venus
    /// fence metadata when completion should be deferred until host retirement.
    fn processCommand(
        self: *Gpu,
        chain: *const ring.Chain,
        get_mem: GuestMemory,
        view: ?*ring.QueueView,
    ) CommandOutcome {
        const req = chain.request(get_mem) orelse return .{ .written = 0 };
        const resp = chain.response(get_mem) orelse return .{ .written = 0 };
        if (req.len < @sizeOf(CtrlHeader) or resp.len < @sizeOf(CtrlHeader)) return .{ .written = 0 };

        const header = std.mem.bytesToValue(CtrlHeader, req[0..@sizeOf(CtrlHeader)]);
        const cmd_type: CmdType = @fromBackingInt(@intCast(header.type));
        const commands = self.control_commands.fetchAdd(1, .release);
        if (commands == 0) {
            log.info("first control command: opcode=0x{x}", .{header.type});
        }

        var resp_type: CmdType = .resp_ok_nodata;
        var resp_len: u32 = @sizeOf(CtrlHeader);

        // Serialize against the renderer thread reading the scanout.
        self.scanout_mutex.lockUncancelable(global.io());
        defer self.scanout_mutex.unlock(global.io());

        switch (cmd_type) {
            .get_display_info => {
                resp_type = self.cmdGetDisplayInfo(resp, &resp_len);
            },
            .resource_create_2d => {
                resp_type = self.cmdResourceCreate2D(req);
            },
            .resource_unref => {
                resp_type = self.cmdResourceUnref(req);
            },
            .set_scanout => {
                resp_type = self.cmdSetScanout(req);
            },
            .set_scanout_blob => {
                resp_type = self.cmdSetScanoutBlob(req, get_mem);
            },
            .resource_flush => {
                resp_type = self.cmdResourceFlush(req, get_mem);
            },
            .transfer_to_host_2d => {
                resp_type = self.cmdTransferToHost2D(req, get_mem);
            },
            .resource_attach_backing => {
                resp_type = self.cmdResourceAttachBacking(req, chain, get_mem);
            },
            .resource_detach_backing => {
                resp_type = self.cmdResourceDetachBacking(req);
            },
            .get_capset_info => {
                resp_type = self.cmdGetCapsetInfo(req, resp, &resp_len);
            },
            .get_capset => {
                resp_type = self.cmdGetCapset(req, resp, &resp_len);
            },
            .get_edid => {
                resp_type = self.cmdGetEdid(req, resp, &resp_len);
            },
            .ctx_create => {
                resp_type = self.cmdCtxCreate(header, req);
            },
            .ctx_destroy => {
                if (self.virgl_enabled) {
                    var handled = false;
                    if (comptime gpu_venus) {
                        if (self.venus_contexts.remove(header.ctx_id)) {
                            if (self.venus_host) |*h| {
                                h.contextPoll(header.ctx_id);
                                h.poll();
                                h.destroyContext(header.ctx_id);
                            }
                            if (view) |v| self.retirePendingFences(v);
                            self.flushContextFences(header.ctx_id, view);
                            handled = true;
                        }
                    }
                    if (!handled) self.gpu_device.destroyContextId(header.ctx_id);
                    resp_type = .resp_ok_nodata;
                } else {
                    resp_type = .resp_err_unspec;
                }
            },
            .ctx_attach_resource => {
                resp_type = self.cmdContextResource(header, req, true);
            },
            .ctx_detach_resource => {
                resp_type = self.cmdContextResource(header, req, false);
            },
            .resource_create_3d => {
                resp_type = self.cmdResourceCreate3D(req);
            },
            .transfer_to_host_3d => {
                resp_type = self.cmdTransferToHost3D(req, get_mem);
            },
            .transfer_from_host_3d => {
                // Host→guest readback lands with the present/readback path.
                resp_type = if (self.virgl_enabled) .resp_ok_nodata else .resp_err_unspec;
            },
            .submit_3d => {
                resp_type = self.cmdSubmit3D(header, req, chain, get_mem);
            },
            .resource_create_blob => {
                resp_type = self.cmdResourceCreateBlob(header, req, chain, get_mem);
            },
            .resource_map_blob => {
                resp_type = self.cmdResourceMapBlob(req, resp, &resp_len);
            },
            .resource_unmap_blob => {
                resp_type = self.cmdResourceUnmapBlob(req);
            },
            else => {
                log.warn("unhandled GPU command: 0x{x}", .{header.type});
                resp_type = .resp_err_unspec;
            },
        }
        if (trace_commands.load(.acquire) == 1) {
            log.debug("gpu cmd 0x{x} -> 0x{x}", .{ header.type, @backingInt(resp_type) });
        }

        // Write the response header (payload responses already wrote
        // theirs and set resp_len).
        var resp_header = CtrlHeader{ .type = @backingInt(resp_type) };
        if ((header.flags & FLAG_FENCE) != 0) {
            resp_header.flags = header.flags & (FLAG_FENCE | FLAG_INFO_RING_IDX);
            resp_header.fence_id = header.fence_id;
            if ((header.flags & FLAG_INFO_RING_IDX) != 0) {
                resp_header.ctx_id = header.ctx_id;
                resp_header.ring_idx = header.ring_idx;
            }
        }
        @memcpy(resp[0..@sizeOf(CtrlHeader)], std.mem.asBytes(&resp_header));

        var venus_fence: ?FenceRequest = null;
        if (comptime gpu_venus) {
            const is_ok = @backingInt(resp_type) < 0x1200;
            const has_ring_idx = (header.flags & FLAG_INFO_RING_IDX) != 0;
            if (is_ok and (header.flags & FLAG_FENCE) != 0 and
                self.venus_host != null and self.venus_contexts.contains(header.ctx_id) and
                (has_ring_idx or cmd_type == .submit_3d))
            {
                venus_fence = .{
                    .fence_id = header.fence_id,
                    .ctx_id = header.ctx_id,
                    .ring_idx = if (has_ring_idx) header.ring_idx else 0,
                    .per_context = true,
                };
            }
        }

        return .{
            .written = @min(resp_len, @as(u32, @intCast(resp.len))),
            .venus_fence = venus_fence,
        };
    }

    fn cmdGetDisplayInfo(self: *Gpu, resp: []u8, resp_len: *u32) CmdType {
        if (resp.len < @sizeOf(DisplayInfoResp)) return .resp_err_unspec;

        var info = DisplayInfoResp{
            .header = .{ .type = @backingInt(CmdType.resp_ok_display_info) },
        };
        info.pmodes[0] = .{
            .r = .{ .width = self.display_width, .height = self.display_height },
            .enabled = 1,
        };
        @memcpy(resp[0..@sizeOf(DisplayInfoResp)], std.mem.asBytes(&info));
        resp_len.* = @sizeOf(DisplayInfoResp);
        return .resp_ok_display_info;
    }

    fn cmdGetEdid(self: *Gpu, req: []const u8, resp: []u8, resp_len: *u32) CmdType {
        if (req.len < @sizeOf(GetEdid)) return .resp_err_invalid_parameter;
        if (resp.len < @sizeOf(RespEdid)) return .resp_err_unspec;
        const cmd = std.mem.bytesToValue(GetEdid, req[0..@sizeOf(GetEdid)]);
        if (cmd.scanout != 0) return .resp_err_invalid_scanout_id;

        var edid_resp = RespEdid{
            .header = .{ .type = @backingInt(CmdType.resp_ok_edid) },
            .size = 128,
        };
        buildEdid(self.display_width, self.display_height, edid_resp.edid[0..128]);
        @memcpy(resp[0..@sizeOf(RespEdid)], std.mem.asBytes(&edid_resp));
        resp_len.* = @sizeOf(RespEdid);
        return .resp_ok_edid;
    }

    fn cmdResourceCreate2D(self: *Gpu, req: []const u8) CmdType {
        if (req.len < @sizeOf(ResourceCreate2D)) return .resp_err_invalid_parameter;
        const cmd = std.mem.bytesToValue(ResourceCreate2D, req[0..@sizeOf(ResourceCreate2D)]);

        if (cmd.resource_id == 0) return .resp_err_invalid_resource_id;
        if (self.gpu_device.getResource(cmd.resource_id) != null) {
            return .resp_err_invalid_resource_id;
        }
        if (cmd.width == 0 or cmd.height == 0) return .resp_err_invalid_parameter;
        if (cmd.width > MAX_RESOURCE_DIM or cmd.height > MAX_RESOURCE_DIM) {
            return .resp_err_invalid_parameter;
        }

        const size = @as(usize, cmd.width) * cmd.height * Resource2D.BYTES_PER_PIXEL;
        const memory_bytes_without_old = self.memoryBytesWithoutResource(cmd.resource_id);
        const memory_bytes_after = std.math.add(
            u64,
            memory_bytes_without_old,
            @intCast(size),
        ) catch return .resp_err_out_of_memory;
        if (memory_bytes_after > self.memory_bytes_limit) return .resp_err_out_of_memory;

        // Prefer an IOSurface so the render thread can present these pixels with
        // no upload (zero-copy). Fall back to a heap buffer when IOSurface is
        // unavailable or would pad the row stride (e.g. headless CI, odd width).
        const surface = iosurface.IOSurface.createBGRA(cmd.width, cmd.height);
        const host_data = if (surface) |surf|
            surf.pixels(size)
        else
            self.alloc.alloc(u8, size) catch return .resp_err_out_of_memory;
        @memset(host_data, 0);

        // Replace any existing resource with this id.
        if (self.resources.fetchRemove(cmd.resource_id)) |old| {
            old.value.freePixels(self.alloc);
            var entries = old.value.entries;
            entries.deinit(self.alloc);
        }
        self.memory_bytes_used = memory_bytes_without_old;

        log.info("resource_create_2d id={} {}x{}", .{ cmd.resource_id, cmd.width, cmd.height });
        self.resources.put(cmd.resource_id, .{
            .id = cmd.resource_id,
            .format = cmd.format,
            .width = cmd.width,
            .height = cmd.height,
            .host_data = host_data,
            .surface = surface,
            .entries = .empty,
        }) catch {
            if (surface) |surf| surf.release() else self.alloc.free(host_data);
            return .resp_err_out_of_memory;
        };
        self.memory_bytes_used = memory_bytes_after;

        return .resp_ok_nodata;
    }

    fn cmdResourceUnref(self: *Gpu, req: []const u8) CmdType {
        if (req.len < @sizeOf(ResourceUnref)) return .resp_err_invalid_parameter;
        const cmd = std.mem.bytesToValue(ResourceUnref, req[0..@sizeOf(ResourceUnref)]);

        if (self.resources.fetchRemove(cmd.resource_id)) |entry| {
            assert(self.memory_bytes_used >= entry.value.host_data.len);
            self.memory_bytes_used -= entry.value.host_data.len;
            entry.value.freePixels(self.alloc);
            var entries = entry.value.entries;
            entries.deinit(self.alloc);
            if (self.scanout_resource_id == cmd.resource_id) {
                self.scanout_resource_id = 0;
            }
            log.info("resource_unref id={}", .{cmd.resource_id});
            return .resp_ok_nodata;
        }

        // Blob resources live outside the 2D table (in blob_meta / blob_backing
        // and, for Venus, virglrenderer). Clean up any scanout/host mappings
        // before unreffing on the Venus host.
        const removed_blob_meta = self.blob_meta.remove(cmd.resource_id);
        var removed_blob_backing = false;
        if (self.blob_backing.fetchRemove(cmd.resource_id)) |kv| {
            var entries = kv.value;
            entries.deinit(self.alloc);
            removed_blob_backing = true;
        }
        if (self.scanout_blob) |blob| {
            if (blob.resource_id == cmd.resource_id) {
                self.scanout_blob = null;
                self.scanout_blob_valid = false;
                if (self.scanout_resource_id == cmd.resource_id) {
                    self.scanout_resource_id = 0;
                }
            }
        }
        if (comptime gpu_venus) {
            if (self.venus_host) |*h| {
                const had_scanout_map = self.venus_scanout_maps.remove(cmd.resource_id);
                if (self.venus_blobs.fetchRemove(cmd.resource_id)) |kv| {
                    var unmapped = false;
                    if (self.venus_mappings.fetchRemove(cmd.resource_id)) |m| {
                        if (self.host_visible_unmap) |unmap_fn|
                            unmap_fn(self.host_visible_userdata, m.value.pa, m.value.size);
                        h.unmapResource(cmd.resource_id);
                        unmapped = true;
                    }
                    if (had_scanout_map and !unmapped) {
                        h.unmapResource(cmd.resource_id);
                    }
                    if (kv.value.len > 0) self.alloc.free(kv.value);
                    h.unrefResource(cmd.resource_id);
                    return .resp_ok_nodata;
                }
            }
        } else {
            _ = self.venus_scanout_maps.remove(cmd.resource_id);
        }
        if (removed_blob_meta or removed_blob_backing) {
            return .resp_ok_nodata;
        }

        if (self.gpu_device.getResource(cmd.resource_id) != null) {
            self.gpu_device.removeResource(cmd.resource_id);
            if (self.resource3d_bytes.fetchRemove(cmd.resource_id)) |charged| {
                assert(self.memory_bytes_used >= charged.value);
                self.memory_bytes_used -= charged.value;
            }
            if (self.backing3d.fetchRemove(cmd.resource_id)) |backing| {
                var entries = backing.value;
                entries.deinit(self.alloc);
            }
            if (self.scanout_resource_id == cmd.resource_id) {
                self.scanout_resource_id = 0;
            }
            return .resp_ok_nodata;
        }

        return .resp_err_invalid_resource_id;
    }

    fn memoryBytesWithoutResource(self: *const Gpu, resource_id: u32) u64 {
        assert(resource_id > 0);
        assert(self.memory_bytes_used <= self.memory_bytes_limit);
        const old_size = if (self.resources.get(resource_id)) |resource|
            resource.host_data.len
        else
            0;
        assert(self.memory_bytes_used >= old_size);
        return self.memory_bytes_used - old_size;
    }

    fn cmdSetScanout(self: *Gpu, req: []const u8) CmdType {
        if (req.len < @sizeOf(SetScanout)) return .resp_err_invalid_parameter;
        const cmd = std.mem.bytesToValue(SetScanout, req[0..@sizeOf(SetScanout)]);

        if (cmd.scanout_id != 0) {
            log.warn("set_scanout REJECTED: bad scanout_id={}", .{cmd.scanout_id});
            return .resp_err_invalid_scanout_id;
        }
        // resource_id 0 disables the scanout. Accept both a 2D resource and a
        // 3D (virgl-rendered) resource.
        if (cmd.resource_id != 0 and
            !self.resources.contains(cmd.resource_id) and
            self.gpu_device.getResource(cmd.resource_id) == null)
        {
            log.warn("set_scanout REJECTED: unknown resource id={} rect={}x{}", .{
                cmd.resource_id, cmd.r.width, cmd.r.height,
            });
            return .resp_err_invalid_resource_id;
        }
        if (cmd.resource_id != 0) {
            const dimensions = if (self.resources.get(cmd.resource_id)) |resource|
                .{ resource.width, resource.height }
            else if (self.gpu_device.getResource(cmd.resource_id)) |resource|
                .{ resource.width, resource.height }
            else
                unreachable;
            const right = std.math.add(u32, cmd.r.x, cmd.r.width) catch
                return .resp_err_invalid_parameter;
            const bottom = std.math.add(u32, cmd.r.y, cmd.r.height) catch
                return .resp_err_invalid_parameter;
            if (cmd.r.width == 0 or cmd.r.height == 0 or
                right > dimensions[0] or bottom > dimensions[1])
            {
                return .resp_err_invalid_parameter;
            }
        }
        const previous_resource_id = self.scanout_resource_id;
        self.scanout_blob = null;
        self.scanout_blob_valid = false;
        self.scanout_resource_id = cmd.resource_id;
        self.scanout_rect = cmd.r;
        if (previous_resource_id == 0 and cmd.resource_id != 0) {
            log.info("scanout active: resource={} rect={}x{}+{}+{}", .{
                cmd.resource_id,
                cmd.r.width,
                cmd.r.height,
                cmd.r.x,
                cmd.r.y,
            });
        }
        if (cmd.resource_id != 0 and !self.resources.contains(cmd.resource_id)) {
            self.refresh3dScanout();
        }
        self.frame_generation +%= 1; // new scanout target: force a present
        _ = self.presentation_generation.fetchAdd(1, .release);
        // A page flip (or scanout disable via resource_id == 0) changes what
        // should be presented. Without a continuous display link, every
        // scanout transition must wake the renderer thread directly.
        if (self.frame_ready) |frame_ready| frame_ready.call();
        return .resp_ok_nodata;
    }

    /// SET_SCANOUT_BLOB: a compositor page-flipping a blob-backed buffer.
    /// Validates geometry and refreshes the double-buffered BGRA scanout
    /// presentation surface from host3d (virglrenderer map/export) or guest
    /// scatter-gather backing so RenderThread presents real pixels.
    fn cmdSetScanoutBlob(self: *Gpu, req: []const u8, get_mem: ?GuestMemory) CmdType {
        if (req.len < @sizeOf(SetScanoutBlob)) return .resp_err_invalid_parameter;
        const cmd = std.mem.bytesToValue(SetScanoutBlob, req[0..@sizeOf(SetScanoutBlob)]);

        if (cmd.scanout_id != 0) {
            log.warn("set_scanout_blob REJECTED: bad scanout_id={}", .{cmd.scanout_id});
            return .resp_err_invalid_scanout_id;
        }
        // resource_id 0 disables the scanout.
        if (cmd.resource_id == 0) {
            self.scanout_blob = null;
            self.scanout_blob_valid = false;
            self.scanout_resource_id = 0;
            self.frame_generation +%= 1;
            _ = self.presentation_generation.fetchAdd(1, .release);
            log.info("set_scanout_blob: disable", .{});
            if (self.frame_ready) |frame_ready| frame_ready.call();
            return .resp_ok_nodata;
        }
        if (cmd.width == 0 or cmd.height == 0 or
            cmd.width > MAX_RESOURCE_DIM or cmd.height > MAX_RESOURCE_DIM)
        {
            return .resp_err_invalid_parameter;
        }
        const min_stride = std.math.mul(u32, cmd.width, Resource2D.BYTES_PER_PIXEL) catch
            return .resp_err_invalid_parameter;
        if (cmd.strides[0] != 0 and cmd.strides[0] < min_stride) {
            return .resp_err_invalid_parameter;
        }
        const meta = self.blob_meta.get(cmd.resource_id) orelse {
            log.warn("set_scanout_blob REJECTED: unknown blob resource id={}", .{cmd.resource_id});
            return .resp_err_invalid_resource_id;
        };
        const backing_iovs: usize = if (self.venus_blobs.get(cmd.resource_id)) |v| v.len else 0;
        const is_new_target = if (self.scanout_blob) |prev|
            prev.resource_id != cmd.resource_id or prev.width != cmd.width or prev.height != cmd.height
        else
            true;
        if (is_new_target) {
            log.info(
                "set_scanout_blob res={} {}x{} rect={}x{}+{}+{} fmt=0x{x} stride0={} offset0={} blob_mem={} flags=0x{x} size={} iovs={}",
                .{
                    cmd.resource_id, cmd.width,
                    cmd.height,      cmd.r.width,
                    cmd.r.height,    cmd.r.x,
                    cmd.r.y,         cmd.format,
                    cmd.strides[0],  cmd.offsets[0],
                    meta.blob_mem,   meta.blob_flags,
                    meta.size,       backing_iovs,
                },
            );
        }

        self.scanout_blob = cmd;
        self.scanout_resource_id = cmd.resource_id;
        self.scanout_rect = .{ .x = cmd.r.x, .y = cmd.r.y, .width = cmd.r.width, .height = cmd.r.height };
        self.refreshScanoutBlob(get_mem);
        self.frame_generation +%= 1;
        _ = self.presentation_generation.fetchAdd(1, .release);
        if (self.frame_ready) |frame_ready| frame_ready.call();
        return .resp_ok_nodata;
    }

    fn cmdResourceFlush(self: *Gpu, req: []const u8, get_mem: ?GuestMemory) CmdType {
        if (req.len < @sizeOf(ResourceFlush)) return .resp_err_invalid_parameter;
        const cmd = std.mem.bytesToValue(ResourceFlush, req[0..@sizeOf(ResourceFlush)]);

        if (cmd.resource_id == self.scanout_resource_id and self.scanout_resource_id != 0) {
            if (self.scanout_blob != null) {
                self.refreshScanoutBlob(get_mem);
            } else {
                // If the scanout is a 3D-rendered resource, pull its pixels out of
                // the GPU texture into the host present buffer.
                self.refresh3dScanout();
            }
            self.frame_generation +%= 1; // content changed: renderer should present
            _ = self.presentation_generation.fetchAdd(1, .release);
            if (self.frame_ready) |frame_ready| {
                frame_ready.call();
            }
        }
        return .resp_ok_nodata;
    }

    /// Populate the back slot of `scanout_blob_buffers` from the active blob
    /// scanout (either host3d mapping/export or guest backing iovecs) and flip
    /// it to the front slot atomically under `scanout_mutex`.
    fn refreshScanoutBlob(self: *Gpu, get_mem: ?GuestMemory) void {
        const blob = self.scanout_blob orelse return;
        const meta = self.blob_meta.get(blob.resource_id) orelse return;
        const w = blob.width;
        const h = blob.height;
        const row_bytes = std.math.mul(usize, @as(usize, w), Resource2D.BYTES_PER_PIXEL) catch return;
        const stride: usize = if (blob.strides[0] != 0) blob.strides[0] else row_bytes;
        if (stride < row_bytes) return;
        const offset0: u64 = blob.offsets[0];

        const back_idx: u1 = 1 - self.scanout_blob_front;
        const back_buf = &self.scanout_blob_buffers[back_idx];
        if (!back_buf.ensure(self.alloc, w, h)) return;

        var copied = false;
        if (meta.blob_mem == venus.BLOB_MEM_HOST3D or meta.blob_mem == venus.BLOB_MEM_HOST3D_GUEST) {
            copied = self.copyHostBlobToScanout(blob.resource_id, back_buf.data, w, h, stride, offset0, blob.format);
        }
        if (!copied and (meta.blob_mem == venus.BLOB_MEM_GUEST or meta.blob_mem == venus.BLOB_MEM_HOST3D_GUEST)) {
            copied = self.copyGuestBlobToScanout(blob.resource_id, back_buf.data, w, h, stride, offset0, blob.format, get_mem);
        }
        if (copied) {
            self.scanout_blob_front = back_idx;
            self.scanout_blob_valid = true;
        }
    }

    fn copyHostBlobToScanout(
        self: *Gpu,
        res_id: u32,
        dst: []u8,
        width: u32,
        height: u32,
        stride: usize,
        offset0: u64,
        format: u32,
    ) bool {
        const row_bytes: usize = @as(usize, width) * Resource2D.BYTES_PER_PIXEL;
        const last_row_off = std.math.mul(u64, @as(u64, height - 1), @as(u64, stride)) catch return false;
        const required_end = std.math.add(u64, offset0, std.math.add(u64, last_row_off, row_bytes) catch return false) catch return false;

        if (comptime gpu_venus) {
            if (self.venus_host) |*h| h.poll();
        }

        // Fast path 1: already mapped via RESOURCE_MAP_BLOB or cached scanout map.
        if (self.resolveHostBlobSlice(res_id)) |src| {
            if (required_end > src.len) return false;
            copyBlobRowsToBgra(dst, src, width, height, stride, @intCast(offset0), format);
            return true;
        }

        // Fallback path: export SHM fd from virglrenderer and transiently mmap.
        if (comptime gpu_venus) {
            if (self.venus_host) |*h| {
                if (h.exportBlob(res_id)) |exp| {
                    defer std.Io.Threaded.closeFd(exp.fd);
                    if (exp.fd_type == venus.BLOB_FD_TYPE_SHM and required_end <= std.math.maxInt(usize)) {
                        const map_len: usize = @intCast(required_end);
                        const mapped = std.posix.mmap(
                            null,
                            map_len,
                            .{ .READ = true },
                            .{ .TYPE = .SHARED },
                            exp.fd,
                            0,
                        ) catch return false;
                        defer std.posix.munmap(mapped);
                        copyBlobRowsToBgra(dst, mapped, width, height, stride, @intCast(offset0), format);
                        return true;
                    }
                }
            }
        }
        return false;
    }

    fn resolveHostBlobSlice(self: *Gpu, res_id: u32) ?[]const u8 {
        if (self.venus_mappings.get(res_id)) |m| {
            if (m.host_size > 0) return m.host_ptr[0..@intCast(m.host_size)];
        }
        if (self.venus_scanout_maps.get(res_id)) |m| {
            if (m.size > 0) return m.ptr[0..@intCast(m.size)];
        }
        if (comptime gpu_venus) {
            if (self.venus_host) |*h| {
                const mapping = h.mapResource(res_id) catch return null;
                if (mapping.size == 0) {
                    h.unmapResource(res_id);
                    return null;
                }
                self.venus_scanout_maps.put(res_id, .{
                    .ptr = mapping.ptr,
                    .size = mapping.size,
                }) catch {
                    h.unmapResource(res_id);
                    return null;
                };
                return mapping.ptr[0..@intCast(mapping.size)];
            }
        }
        return null;
    }

    fn copyGuestBlobToScanout(
        self: *Gpu,
        res_id: u32,
        dst: []u8,
        width: u32,
        height: u32,
        stride: usize,
        offset0: u64,
        format: u32,
        get_mem: ?GuestMemory,
    ) bool {
        const mem = get_mem orelse self.guest_memory orelse return false;
        const backing_ptr = self.blob_backing.getPtr(res_id) orelse return false;
        const entries = backing_ptr.items();
        if (entries.len == 0) return false;

        const row_bytes: usize = @as(usize, width) * Resource2D.BYTES_PER_PIXEL;
        const row_advance: u64 = @intCast(stride - row_bytes);

        if (format == 1) {
            // B8G8R8A8_UNORM: gather directly into destination rows.
            var reader = BackingReader.init(entries, offset0) orelse return false;
            var y: u32 = 0;
            while (y < height) : (y += 1) {
                const dst_row = dst[@as(usize, y) * row_bytes ..][0..row_bytes];
                if (!reader.read(dst_row, mem)) return false;
                if (y + 1 < height and row_advance > 0 and !reader.skip(row_advance)) return false;
            }
            return true;
        }

        if (self.scanout_blob_row_scratch.len < row_bytes) {
            self.scanout_blob_row_scratch = if (self.scanout_blob_row_scratch.len == 0)
                self.alloc.alloc(u8, row_bytes) catch return false
            else
                self.alloc.realloc(self.scanout_blob_row_scratch, row_bytes) catch return false;
        }
        const row_tmp = self.scanout_blob_row_scratch[0..row_bytes];
        var reader = BackingReader.init(entries, offset0) orelse return false;
        var y: u32 = 0;
        while (y < height) : (y += 1) {
            if (!reader.read(row_tmp, mem)) return false;
            const dst_row = dst[@as(usize, y) * row_bytes ..][0..row_bytes];
            copyScanoutRowToBgra(dst_row, row_tmp, width, format);
            if (y + 1 < height and row_advance > 0 and !reader.skip(row_advance)) return false;
        }
        return true;
    }

    fn copyBlobRowsToBgra(
        dst: []u8,
        src: []const u8,
        width: u32,
        height: u32,
        stride: usize,
        offset0: usize,
        format: u32,
    ) void {
        const row_bytes: usize = @as(usize, width) * Resource2D.BYTES_PER_PIXEL;
        if (format == 1 and stride == row_bytes) {
            const total = row_bytes * @as(usize, height);
            @memcpy(dst[0..total], src[offset0..][0..total]);
            return;
        }
        var y: u32 = 0;
        while (y < height) : (y += 1) {
            const src_row = src[offset0 + @as(usize, y) * stride ..][0..row_bytes];
            const dst_row = dst[@as(usize, y) * row_bytes ..][0..row_bytes];
            copyScanoutRowToBgra(dst_row, src_row, width, format);
        }
    }

    /// Convert one scanout row from a VIRTIO_GPU_FORMAT_* layout into tightly
    /// packed BGRA8 (`MTLPixelFormat.bgra8Unorm`).
    fn copyScanoutRowToBgra(dst: []u8, src: []const u8, width: u32, format: u32) void {
        const row_bytes: usize = @as(usize, width) * Resource2D.BYTES_PER_PIXEL;
        switch (format) {
            1 => @memcpy(dst[0..row_bytes], src[0..row_bytes]), // B8G8R8A8_UNORM
            2 => {
                // B8G8R8X8_UNORM: preserve BGR, force opaque alpha.
                @memcpy(dst[0..row_bytes], src[0..row_bytes]);
                var i: usize = 3;
                while (i < row_bytes) : (i += 4) dst[i] = 0xFF;
            },
            67 => {
                // R8G8B8A8_UNORM -> BGRA8.
                var i: usize = 0;
                while (i < row_bytes) : (i += 4) {
                    dst[i + 0] = src[i + 2];
                    dst[i + 1] = src[i + 1];
                    dst[i + 2] = src[i + 0];
                    dst[i + 3] = src[i + 3];
                }
            },
            134 => {
                // R8G8B8X8_UNORM -> BGRA8 (opaque).
                var i: usize = 0;
                while (i < row_bytes) : (i += 4) {
                    dst[i + 0] = src[i + 2];
                    dst[i + 1] = src[i + 1];
                    dst[i + 2] = src[i + 0];
                    dst[i + 3] = 0xFF;
                }
            },
            3, 4 => {
                // A8R8G8B8_UNORM / X8R8G8B8_UNORM (bytes: A/X, R, G, B -> B, G, R, A).
                const force_alpha = format == 4;
                var i: usize = 0;
                while (i < row_bytes) : (i += 4) {
                    dst[i + 0] = src[i + 3];
                    dst[i + 1] = src[i + 2];
                    dst[i + 2] = src[i + 1];
                    dst[i + 3] = if (force_alpha) 0xFF else src[i + 0];
                }
            },
            68, 121 => {
                // X8B8G8R8_UNORM / A8B8G8R8_UNORM (bytes: A/X, B, G, R -> B, G, R, A).
                const force_alpha = format == 68;
                var i: usize = 0;
                while (i < row_bytes) : (i += 4) {
                    dst[i + 0] = src[i + 1];
                    dst[i + 1] = src[i + 2];
                    dst[i + 2] = src[i + 3];
                    dst[i + 3] = if (force_alpha) 0xFF else src[i + 0];
                }
            },
            else => @memcpy(dst[0..row_bytes], src[0..row_bytes]),
        }
    }

    /// Read the current 3D scanout into the host present buffer. No-op for 2D
    /// scanouts or when there is no GPU-backed texture.
    fn refresh3dScanout(self: *Gpu) void {
        const id = self.scanout_resource_id;
        if (id == 0) return;
        if (self.resources.contains(id)) return; // 2D path
        const res = self.gpu_device.getResource(id) orelse return;
        if (res.width == 0 or res.height == 0) return;

        // Direct-present users only need the IOSurface. Terminal and dump
        // consumers explicitly request a CPU copy alongside it.
        self.scanout3d_direct = self.gpu_device.scanoutSurfaceRef(id) != null;
        self.scanout3d_w = res.width;
        self.scanout3d_h = res.height;
        if (self.scanout3d_direct and !self.cpu_scanout_required.load(.acquire)) return;

        // Fallback: read the rendered pixels back into a host buffer.
        const needed = @as(usize, res.width) * res.height * 4;
        if (!self.ensureScanout3dCapacity(needed)) return;
        if (!self.gpu_device.readbackResource(id, self.scanout3d_data)) return;
    }

    fn ensureScanout3dCapacity(self: *Gpu, needed: usize) bool {
        assert(needed > 0);
        assert(needed <= @as(usize, MAX_RESOURCE_DIM) * MAX_RESOURCE_DIM * 4);
        if (self.scanout3d_data.len >= needed) return true;

        const growth = self.scanout3d_data.len + self.scanout3d_data.len / 2;
        const capacity = @max(needed, growth);
        const buffer = if (self.scanout3d_data.len == 0)
            self.alloc.alloc(u8, capacity) catch return false
        else
            self.alloc.realloc(self.scanout3d_data, capacity) catch return false;
        self.scanout3d_data = buffer;
        return true;
    }

    fn cmdTransferToHost2D(self: *Gpu, req: []const u8, get_mem: anytype) CmdType {
        if (req.len < @sizeOf(TransferToHost2D)) return .resp_err_invalid_parameter;
        const cmd = std.mem.bytesToValue(TransferToHost2D, req[0..@sizeOf(TransferToHost2D)]);

        const res = self.resources.getPtr(cmd.resource_id) orelse
            return .resp_err_invalid_resource_id;
        const entries = res.entries.items();
        if (entries.len == 0) return .resp_err_unspec;

        const r = cmd.r;
        if (r.x + r.width > res.width or r.y + r.height > res.height) {
            return .resp_err_invalid_parameter;
        }

        const stride = res.stride();
        if (r.width == 0 or r.height == 0) return .resp_ok_nodata;

        // Fast path: a full-width rect is contiguous in both the guest
        // backing and host_data, so the whole region is one copy instead
        // of a per-row scatter walk (the common fbcon/scanout case).
        if (r.x == 0 and r.width == res.width) {
            const block_off = @as(u64, r.y) * stride;
            const block_len = @as(usize, r.height) * stride;
            const dst = res.host_data[@intCast(block_off)..][0..block_len];
            if (entries.len == 1) {
                const entry = entries[0];
                const end_off = std.math.add(u64, cmd.offset, block_len) catch
                    return .resp_err_unspec;
                if (end_off > entry.length) return .resp_err_unspec;
                const addr = std.math.add(u64, entry.addr, cmd.offset) catch
                    return .resp_err_unspec;
                const src = ring.get(get_mem, addr, block_len) orelse return .resp_err_unspec;
                @memcpy(dst, src);
                return .resp_ok_nodata;
            }
            if (!copyFromBacking(entries, cmd.offset, dst, get_mem)) {
                return .resp_err_unspec;
            }
            return .resp_ok_nodata;
        }

        // General case: partial-width rect, copy row by row.
        const row_bytes = @as(usize, r.width) * Resource2D.BYTES_PER_PIXEL;
        // Single-extent fast path: resolve the guest RAM span once instead of
        // per-row getHostMemory lookups.
        if (entries.len == 1) {
            const entry = entries[0];
            const span_u64 = @as(u64, r.height - 1) * stride + row_bytes;
            const end_off = std.math.add(u64, cmd.offset, span_u64) catch return .resp_err_unspec;
            if (end_off <= entry.length and span_u64 <= std.math.maxInt(usize)) {
                const addr = std.math.add(u64, entry.addr, cmd.offset) catch
                    return .resp_err_unspec;
                const src = ring.get(get_mem, addr, @intCast(span_u64)) orelse
                    return .resp_err_unspec;
                var row: u32 = 0;
                while (row < r.height) : (row += 1) {
                    const line_off = @as(usize, r.y + row) * stride +
                        @as(usize, r.x) * Resource2D.BYTES_PER_PIXEL;
                    const src_off = @as(usize, row) * stride;
                    @memcpy(res.host_data[line_off..][0..row_bytes], src[src_off..][0..row_bytes]);
                }
                return .resp_ok_nodata;
            }
        }
        const row_advance = @as(u64, stride) - row_bytes;
        var backing = BackingReader.init(entries, cmd.offset) orelse
            return .resp_err_unspec;
        var row: u32 = 0;
        while (row < r.height) : (row += 1) {
            const line_off = @as(u64, r.y + row) * stride +
                @as(u64, r.x) * Resource2D.BYTES_PER_PIXEL;
            const dst = res.host_data[@intCast(line_off)..][0..row_bytes];
            if (!backing.read(dst, get_mem)) {
                return .resp_err_unspec;
            }
            if (row + 1 < r.height and !backing.skip(row_advance)) {
                return .resp_err_unspec;
            }
        }

        return .resp_ok_nodata;
    }

    /// Transfer guest data into a 3D (virgl) resource. Only buffer resources
    /// are handled here — vertex/index/constant uploads — which is what
    /// draw_vbo needs. The scattered guest backing is copied straight into
    /// the host renderer's persistently attached buffer.
    fn cmdTransferToHost3D(self: *Gpu, req: []const u8, get_mem: anytype) CmdType {
        if (!self.virgl_enabled) return .resp_err_unspec;
        if (req.len < @sizeOf(TransferHost3D)) return .resp_err_invalid_parameter;
        const cmd = std.mem.bytesToValue(TransferHost3D, req[0..@sizeOf(TransferHost3D)]);

        const res = self.gpu_device.getResource(cmd.resource_id) orelse
            return .resp_err_invalid_resource_id;
        if (comptime builtin.os.tag == .linux and gpu_virglrenderer) {
            return if (self.gpu_device.transferToHost(
                cmd.resource_id,
                cmd.header.ctx_id,
                cmd.level,
                cmd.stride,
                cmd.layer_stride,
                cmd.box,
                cmd.offset,
            )) .resp_ok_nodata else .resp_err_unspec;
        }
        if (res.target != .buffer) {
            // Texture upload: gather the box rect from the scattered guest
            // backing into staging, then a region replaceRegion. 32-bit
            // formats only so far (everything mesa uses for scanout/simple
            // texturing); stride 0 means tightly packed.
            const list = self.backing3d.getPtr(cmd.resource_id) orelse return .resp_err_unspec;
            const entries = list.items();
            if (entries.len == 0) return .resp_err_unspec;
            // Partial-upload trace (BOBRVM_GL_STATS=1): sub-rect texture
            // updates are how damage-tracked clients (terminals) push typed
            // glyphs; log the box/offset/stride so a wrong source-offset
            // convention shows up as a violated offset invariant.
            if (gpu_module.stats.on() and transfer_traces < 24 and (cmd.box.x != 0 or cmd.box.y != 0)) {
                transfer_traces += 1;
                const expect: u64 = @as(u64, cmd.box.y) * cmd.stride + @as(u64, cmd.box.x) * 4;
                log.info("xfer3d res={} lvl={} box={},{} {}x{} stride={} layer_stride={} offset={} expect_if_folded={} delta={}", .{
                    cmd.resource_id,                                             cmd.level,
                    cmd.box.x,                                                   cmd.box.y,
                    cmd.box.w,                                                   cmd.box.h,
                    cmd.stride,                                                  cmd.layer_stride,
                    cmd.offset,                                                  expect,
                    @as(i64, @intCast(cmd.offset)) - @as(i64, @intCast(expect)),
                });
            }
            const bpp: u64 = 4;
            const row_bytes: u64 = @as(u64, cmd.box.w) * bpp;
            if (row_bytes == 0 or cmd.box.h == 0) return .resp_ok_nodata;
            // stride 0 means "the resource's own row pitch", NOT the box
            // width: the guest folds the box origin into `offset` as
            // y*pitch + x*4 (verified against live traffic — a 6x13 box at
            // (132,13) on a 612-wide texture arrives with offset 32352 =
            // 13*2448 + 132*4). Defaulting to the box width made every
            // partial upload read a box-narrow column of the wrong bytes,
            // so damage-tracked clients (terminals) rendered typed glyphs
            // as fragments while full-width uploads happened to work.
            const res_pitch: u64 = @as(u64, res.width) * bpp;
            const stride: u64 = if (cmd.stride != 0) cmd.stride else res_pitch;
            const total_u64 = row_bytes * cmd.box.h;
            if (total_u64 > 512 * 1024 * 1024) return .resp_err_invalid_parameter;
            const upload = self.textureUploadData(
                entries,
                cmd.offset,
                stride,
                row_bytes,
                cmd.box.h,
                @intCast(total_u64),
                get_mem,
            ) catch |err| switch (err) {
                error.OutOfMemory => return .resp_err_out_of_memory,
                error.InvalidBacking => return .resp_err_unspec,
            };
            // No host-renderer backing (decode-only CI) is not an error, but the
            // outcome is worth counting: a texture that never lands is why a
            // guest's textured draws come out blank.
            const up_ok = self.gpu_device.uploadToTextureRegion(
                cmd.resource_id,
                cmd.box.x,
                cmd.box.y,
                cmd.box.w,
                cmd.box.h,
                upload.data,
                upload.bytes_per_row,
            );
            if (gpu_module.stats.on()) {
                if (up_ok) gpu_module.stats.tex_uploads_ok += 1 else gpu_module.stats.tex_uploads_fail += 1;
            }
            return .resp_ok_nodata;
        }

        const list = self.backing3d.getPtr(cmd.resource_id) orelse return .resp_err_unspec;
        const entries = list.items();
        if (entries.len == 0) return .resp_err_unspec;

        const dst_all = self.gpu_device.bufferContents(cmd.resource_id) orelse
            return .resp_err_unspec;

        // For buffers the box is 1D: x = byte offset into the resource,
        // w = byte length.
        const start: usize = cmd.box.x;
        const len: usize = cmd.box.w;
        if (start + len > dst_all.len) return .resp_err_invalid_parameter;

        if (!copyFromBacking(entries, cmd.offset, dst_all[start .. start + len], get_mem)) {
            return .resp_err_unspec;
        }
        return .resp_ok_nodata;
    }

    const TextureUpload = struct {
        data: []const u8,
        bytes_per_row: u32,
    };

    const TextureUploadError = error{ OutOfMemory, InvalidBacking };

    fn textureUploadData(
        self: *Gpu,
        entries: []const MemEntry,
        offset: u64,
        stride: u64,
        row_bytes: u64,
        height: u32,
        total: usize,
        get_mem: anytype,
    ) TextureUploadError!TextureUpload {
        assert(entries.len > 0);
        assert(row_bytes > 0 and height > 0);
        if (stride < row_bytes) return error.InvalidBacking;
        const source_len_u64 = std.math.mul(u64, stride, height) catch
            return error.InvalidBacking;
        if (stride <= std.math.maxInt(u32) and source_len_u64 <= std.math.maxInt(usize)) {
            if (sliceFromBacking(entries, offset, @intCast(source_len_u64), get_mem)) |direct| {
                return .{ .data = direct, .bytes_per_row = @intCast(stride) };
            }
        }
        if (self.transfer3d_staging.len < total) {
            const growth = std.math.add(
                usize,
                self.transfer3d_staging.len,
                self.transfer3d_staging.len / 2,
            ) catch total;
            const capacity = @max(total, growth);
            self.transfer3d_staging = if (self.transfer3d_staging.len == 0)
                self.alloc.alloc(u8, capacity) catch return error.OutOfMemory
            else
                self.alloc.realloc(self.transfer3d_staging, capacity) catch
                    return error.OutOfMemory;
        }
        const staging = self.transfer3d_staging[0..total];
        var backing = BackingReader.init(entries, offset) orelse return error.InvalidBacking;
        var y: u32 = 0;
        while (y < height) : (y += 1) {
            const dst_offset: usize = @intCast(@as(u64, y) * row_bytes);
            const dst_row = staging[dst_offset..][0..@intCast(row_bytes)];
            if (!backing.read(dst_row, get_mem)) return error.InvalidBacking;
            if (y + 1 < height and !backing.skip(stride - row_bytes)) {
                return error.InvalidBacking;
            }
        }
        return .{ .data = staging, .bytes_per_row = @intCast(row_bytes) };
    }

    fn sliceFromBacking(
        entries: []const MemEntry,
        offset: u64,
        len: usize,
        get_mem: anytype,
    ) ?[]u8 {
        assert(entries.len > 0);
        assert(len > 0);
        var skip = offset;
        for (entries) |entry| {
            if (skip >= entry.length) {
                skip -= entry.length;
                continue;
            }
            const available = @as(u64, entry.length) - skip;
            if (len > available) return null;
            const address = std.math.add(u64, entry.addr, skip) catch return null;
            return ring.get(get_mem, address, len);
        }
        return null;
    }

    /// Copy `dst.len` bytes starting at linear `offset` out of the
    /// scattered guest backing into `dst`.
    fn copyFromBacking(
        entries: []const MemEntry,
        offset: u64,
        dst: []u8,
        get_mem: anytype,
    ) bool {
        var reader = BackingReader.init(entries, offset) orelse return false;
        return reader.read(dst, get_mem);
    }

    fn cmdResourceAttachBacking(
        self: *Gpu,
        req: []const u8,
        chain: *const ring.Chain,
        get_mem: anytype,
    ) CmdType {
        if (req.len < @sizeOf(ResourceAttachBacking)) return .resp_err_invalid_parameter;
        const cmd = std.mem.bytesToValue(
            ResourceAttachBacking,
            req[0..@sizeOf(ResourceAttachBacking)],
        );

        if (cmd.nr_entries == 0 or cmd.nr_entries > MAX_BACKING_ENTRIES) {
            return .resp_err_invalid_parameter;
        }

        // Resolve where the backing entries belong: a 2D resource keeps them
        // on its Resource2D; a 3D (virgl) resource lives in gpu_device, so its
        // backing is tracked in backing3d.
        const dest: *BackingEntries = blk: {
            if (self.resources.getPtr(cmd.resource_id)) |res| break :blk &res.entries;
            if (self.virgl_enabled and self.gpu_device.getResource(cmd.resource_id) != null) {
                const gop = self.backing3d.getOrPut(cmd.resource_id) catch
                    return .resp_err_out_of_memory;
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                break :blk gop.value_ptr;
            }
            return .resp_err_invalid_resource_id;
        };

        // The entry array either follows the command in the same buffer
        // or arrives as a second device-readable descriptor (Linux).
        const entries_bytes = @as(usize, cmd.nr_entries) * @sizeOf(MemEntry);
        const inline_entries = req[@sizeOf(ResourceAttachBacking)..];
        const entries_mem: []const u8 = if (inline_entries.len >= entries_bytes)
            inline_entries
        else blk: {
            var readable_idx: u32 = 0;
            for (chain.slice()) |d| {
                if (d.isWrite()) continue;
                readable_idx += 1;
                if (readable_idx == 2) {
                    const mem = ring.get(get_mem, d.addr, d.len) orelse
                        return .resp_err_invalid_parameter;
                    break :blk mem;
                }
            }
            return .resp_err_invalid_parameter;
        };
        if (entries_mem.len < entries_bytes) return .resp_err_invalid_parameter;

        dest.replace(self.alloc, entries_mem, cmd.nr_entries) catch
            return .resp_err_out_of_memory;

        if (comptime builtin.os.tag == .linux and gpu_virglrenderer) {
            if (self.gpu_device.getResource(cmd.resource_id) != null) {
                self.gpu_device.attachBacking(cmd.resource_id, dest.items(), get_mem) catch
                    return .resp_err_unspec;
            }
        }

        return .resp_ok_nodata;
    }

    fn cmdGetCapsetInfo(self: *Gpu, req: []const u8, resp: []u8, resp_len: *u32) CmdType {
        if (!self.virgl_enabled) return .resp_err_unspec;
        if (req.len < @sizeOf(GetCapsetInfo)) return .resp_err_invalid_parameter;
        if (resp.len < @sizeOf(CapsetInfoResp)) return .resp_err_unspec;
        const cmd = std.mem.bytesToValue(GetCapsetInfo, req[0..@sizeOf(GetCapsetInfo)]);

        var info = CapsetInfoResp{
            .header = .{ .type = @backingInt(CmdType.resp_ok_capset_info) },
            .capset_id = 0,
            .capset_max_version = 0,
            .capset_max_size = 0,
        };
        switch (cmd.capset_index) {
            0 => {
                info.capset_id = CAPSET_VIRGL;
                if (comptime builtin.os.tag == .linux and gpu_virglrenderer) {
                    const capset = self.gpu_device.getCapset(CAPSET_VIRGL);
                    info.capset_max_version = capset.max_version;
                    info.capset_max_size = capset.max_size;
                } else {
                    info.capset_max_version = 1;
                    info.capset_max_size = CAPS_V1_SIZE;
                }
            },
            1 => {
                info.capset_id = CAPSET_VIRGL2;
                if (comptime builtin.os.tag == .linux and gpu_virglrenderer) {
                    const capset = self.gpu_device.getCapset(CAPSET_VIRGL2);
                    info.capset_max_version = capset.max_version;
                    info.capset_max_size = capset.max_size;
                } else {
                    info.capset_max_version = 2;
                    info.capset_max_size = CAPS_V2_SIZE;
                }
            },
            2 => {
                // Venus capset — advertised only when compiled in and the host is up.
                if (comptime gpu_venus) {
                    if (self.venus_host) |*h| {
                        const cs = h.getCapset(CAPSET_VENUS);
                        info.capset_id = CAPSET_VENUS;
                        info.capset_max_version = cs.max_ver;
                        info.capset_max_size = cs.max_size;
                    } else return .resp_err_invalid_parameter;
                } else return .resp_err_invalid_parameter;
            },
            else => return .resp_err_invalid_parameter,
        }
        @memcpy(resp[0..@sizeOf(CapsetInfoResp)], std.mem.asBytes(&info));
        resp_len.* = @sizeOf(CapsetInfoResp);
        return .resp_ok_capset_info;
    }

    fn cmdGetCapset(self: *Gpu, req: []const u8, resp: []u8, resp_len: *u32) CmdType {
        if (!self.virgl_enabled) return .resp_err_unspec;
        if (req.len < @sizeOf(GetCapset)) return .resp_err_invalid_parameter;
        const cmd = std.mem.bytesToValue(GetCapset, req[0..@sizeOf(GetCapset)]);

        if (comptime builtin.os.tag == .linux and gpu_virglrenderer) {
            if (cmd.capset_id != CAPSET_VIRGL and cmd.capset_id != CAPSET_VIRGL2) {
                return .resp_err_invalid_parameter;
            }
            const capset = self.gpu_device.getCapset(cmd.capset_id);
            if (capset.max_size == 0 or cmd.capset_version > capset.max_version) {
                return .resp_err_invalid_parameter;
            }
            if (resp.len < @sizeOf(CtrlHeader) + capset.max_size) {
                return .resp_err_unspec;
            }
            const blob = resp[@sizeOf(CtrlHeader)..][0..capset.max_size];
            self.gpu_device.fillCaps(cmd.capset_id, cmd.capset_version, blob);
            resp_len.* = @sizeOf(CtrlHeader) + capset.max_size;
            return .resp_ok_capset;
        }

        // Venus caps come from virglrenderer itself (its size is host-defined).
        var venus_ver: u32 = 0;
        const size: u32 = switch (cmd.capset_id) {
            CAPSET_VIRGL => CAPS_V1_SIZE,
            CAPSET_VIRGL2 => CAPS_V2_SIZE,
            CAPSET_VENUS => blk: {
                if (comptime gpu_venus) {
                    if (self.venus_host) |*h| {
                        const cs = h.getCapset(CAPSET_VENUS);
                        venus_ver = cmd.capset_version;
                        break :blk cs.max_size;
                    }
                }
                return .resp_err_invalid_parameter;
            },
            else => return .resp_err_invalid_parameter,
        };
        if (resp.len < @sizeOf(CtrlHeader) + size) return .resp_err_unspec;

        // virgl2 gets a real GL 4.3 caps blob (glsl_level 430 + limits); v1 stays
        // zeroed; venus is filled by virglrenderer. Format masks await the translator.
        const blob = resp[@sizeOf(CtrlHeader)..][0..size];
        if (cmd.capset_id == CAPSET_VIRGL2) {
            virgl.caps.writeV2(blob);
        } else if (comptime gpu_venus) {
            if (cmd.capset_id == CAPSET_VENUS) {
                if (self.venus_host) |*h| h.fillCaps(CAPSET_VENUS, venus_ver, blob);
            } else @memset(blob, 0);
        } else {
            @memset(blob, 0);
        }
        resp_len.* = @sizeOf(CtrlHeader) + size;
        log.info("virgl get_capset id={} size={}", .{ cmd.capset_id, size });
        return .resp_ok_capset;
    }

    fn cmdResourceCreateBlob(
        self: *Gpu,
        header: CtrlHeader,
        req: []const u8,
        chain: *const ring.Chain,
        get_mem: anytype,
    ) CmdType {
        if (req.len < @sizeOf(ResourceCreateBlob)) return .resp_err_invalid_parameter;
        const cmd = std.mem.bytesToValue(ResourceCreateBlob, req[0..@sizeOf(ResourceCreateBlob)]);
        if (cmd.resource_id == 0) return .resp_err_invalid_resource_id;
        if (cmd.nr_entries > MAX_BACKING_ENTRIES) return .resp_err_invalid_parameter;

        // Locate guest backing entry bytes when nr_entries > 0.
        var entries_mem: []const u8 = &.{};
        if (cmd.nr_entries > 0) {
            const entries_bytes = @as(usize, cmd.nr_entries) * @sizeOf(MemEntry);
            const inline_entries = req[@sizeOf(ResourceCreateBlob)..];
            entries_mem = if (inline_entries.len >= entries_bytes)
                inline_entries
            else blk: {
                var readable_idx: u32 = 0;
                for (chain.slice()) |d| {
                    if (d.isWrite()) continue;
                    readable_idx += 1;
                    if (readable_idx == 2) break :blk ring.get(get_mem, d.addr, d.len) orelse
                        return .resp_err_invalid_parameter;
                }
                return .resp_err_invalid_parameter;
            };
            if (entries_mem.len < entries_bytes) return .resp_err_invalid_parameter;
        }

        if (comptime gpu_venus) {
            if (self.venus_host) |*vh| {
                // Gather guest backing pages into iovecs (host pointers into guest
                // RAM). Host-only blobs (nr_entries == 0) carry no guest backing.
                var iovs: []venus.iovec = &.{};
                if (cmd.nr_entries > 0) {
                    iovs = self.alloc.alloc(venus.iovec, cmd.nr_entries) catch return .resp_err_out_of_memory;
                    var i: u32 = 0;
                    while (i < cmd.nr_entries) : (i += 1) {
                        const e = std.mem.bytesToValue(MemEntry, entries_mem[i * @sizeOf(MemEntry) ..][0..@sizeOf(MemEntry)]);
                        const host = ring.get(get_mem, e.addr, e.length) orelse {
                            self.alloc.free(iovs);
                            return .resp_err_invalid_parameter;
                        };
                        iovs[i] = .{ .base = host.ptr, .len = e.length };
                    }
                }

                var args = venus.BlobArgs{
                    .res_handle = cmd.resource_id,
                    .ctx_id = header.ctx_id,
                    .blob_mem = cmd.blob_mem,
                    .blob_flags = cmd.blob_flags,
                    .blob_id = cmd.blob_id,
                    .size = cmd.size,
                    .iovecs = if (iovs.len > 0) iovs.ptr else null,
                    .num_iovs = cmd.nr_entries,
                };
                log.info("create_blob res={} ctx={} mem={} flags=0x{x} id={} size={} nr_ent={}", .{ cmd.resource_id, header.ctx_id, cmd.blob_mem, cmd.blob_flags, cmd.blob_id, cmd.size, cmd.nr_entries });
                vh.createBlob(&args) catch {
                    log.warn("create_blob FAILED res={} mem={} size={}", .{ cmd.resource_id, cmd.blob_mem, cmd.size });
                    if (iovs.len > 0) self.alloc.free(iovs);
                    return .resp_err_unspec;
                };
                self.venus_blobs.put(cmd.resource_id, iovs) catch {};
            } else if (cmd.blob_mem != venus.BLOB_MEM_GUEST) {
                return .resp_err_unspec;
            }
        } else if (cmd.blob_mem != venus.BLOB_MEM_GUEST) {
            return .resp_err_unspec;
        }

        if (cmd.nr_entries > 0) {
            const gop = self.blob_backing.getOrPut(cmd.resource_id) catch
                return .resp_err_out_of_memory;
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            gop.value_ptr.replace(self.alloc, entries_mem, cmd.nr_entries) catch
                return .resp_err_out_of_memory;
        }
        self.blob_meta.put(cmd.resource_id, .{
            .blob_mem = cmd.blob_mem,
            .blob_flags = cmd.blob_flags,
            .size = cmd.size,
        }) catch return .resp_err_out_of_memory;
        return .resp_ok_nodata;
    }

    fn cmdResourceMapBlob(self: *Gpu, req: []const u8, resp: []u8, resp_len: *u32) CmdType {
        if (comptime gpu_venus) {
            const vh = if (self.venus_host) |*h| h else return .resp_err_unspec;
            if (req.len < @sizeOf(ResourceMapBlob)) return .resp_err_invalid_parameter;
            if (resp.len < @sizeOf(MapInfoResp)) return .resp_err_unspec;
            const map_fn = self.host_visible_map orelse return .resp_err_unspec;
            const cmd = std.mem.bytesToValue(ResourceMapBlob, req[0..@sizeOf(ResourceMapBlob)]);

            // Ask virglrenderer for the host pointer + size of the resource's
            // (device) memory, then map it into the guest host-visible window at
            // the driver-chosen offset.
            const mapping = vh.mapResource(cmd.resource_id) catch {
                log.warn("map_blob res={} mapResource FAILED (offset=0x{x})", .{ cmd.resource_id, cmd.offset });
                return .resp_err_unspec;
            };
            log.info("map_blob res={} ptr=0x{x} size={} -> guest_pa offset=0x{x}", .{ cmd.resource_id, @intFromPtr(mapping.ptr), mapping.size, cmd.offset });
            const guest_pa = self.host_visible_base +% cmd.offset;
            // hv_vm_map needs a host-page (16 KiB on Apple Silicon) multiple;
            // blob sizes are only 4 KiB-aligned. Round up — virgl backs blobs
            // with mmap'd (host-page) memory, so the rounded tail is in-bounds.
            const HOST_PAGE: usize = 0x4000;
            const map_size = std.mem.alignForward(usize, @intCast(mapping.size), HOST_PAGE);
            if (cmd.offset +% map_size > self.host_visible_size) return .resp_err_invalid_parameter;
            if (!map_fn(self.host_visible_userdata, mapping.ptr, guest_pa, map_size)) {
                vh.unmapResource(cmd.resource_id);
                return .resp_err_unspec;
            }
            _ = self.venus_scanout_maps.remove(cmd.resource_id);
            self.venus_mappings.put(cmd.resource_id, .{
                .pa = guest_pa,
                .size = map_size,
                .host_ptr = mapping.ptr,
                .host_size = mapping.size,
            }) catch {};

            var info = MapInfoResp{ .header = .{ .type = @backingInt(CmdType.resp_ok_map_info) }, .map_info = 1 }; // 1 = VIRTIO_GPU_MAP_CACHE_CACHED
            @memcpy(resp[0..@sizeOf(MapInfoResp)], std.mem.asBytes(&info));
            resp_len.* = @sizeOf(MapInfoResp);
            return .resp_ok_map_info;
        }
        return .resp_err_unspec;
    }

    fn cmdResourceUnmapBlob(self: *Gpu, req: []const u8) CmdType {
        if (comptime gpu_venus) {
            const vh = if (self.venus_host) |*h| h else return .resp_err_unspec;
            // virtio_gpu_resource_unmap_blob = { header, resource_id, padding }.
            if (req.len < @sizeOf(ResourceUnref)) return .resp_err_invalid_parameter;
            const cmd = std.mem.bytesToValue(ResourceUnref, req[0..@sizeOf(ResourceUnref)]);
            if (self.venus_mappings.fetchRemove(cmd.resource_id)) |kv| {
                if (self.host_visible_unmap) |unmap_fn| {
                    unmap_fn(self.host_visible_userdata, kv.value.pa, kv.value.size);
                }
                _ = self.venus_scanout_maps.remove(cmd.resource_id);
                vh.unmapResource(cmd.resource_id);
            }
            return .resp_ok_nodata;
        }
        return .resp_err_unspec;
    }

    fn cmdCtxCreate(self: *Gpu, header: CtrlHeader, req: []const u8) CmdType {
        if (!self.virgl_enabled) return .resp_err_unspec;
        if (header.ctx_id == 0) return .resp_err_invalid_context_id;

        // The capset id lives in the low byte of context_init (when the guest
        // negotiated VIRTIO_GPU_F_CONTEXT_INIT). A Venus context routes to the
        // venus host; everything else uses the legacy virgl translator.
        if (comptime gpu_venus) {
            if (self.venus_host) |*h| {
                if (req.len >= @sizeOf(CtxCreate)) {
                    const cc = std.mem.bytesToValue(CtxCreate, req[0..@sizeOf(CtxCreate)]);
                    const capset: u32 = cc.context_init & 0xff;
                    if (capset == CAPSET_VENUS) {
                        h.createVenusContext(header.ctx_id) catch return .resp_err_unspec;
                        self.venus_contexts.put(header.ctx_id, {}) catch return .resp_err_out_of_memory;
                        log.info("venus ctx_create ctx_id={}", .{header.ctx_id});
                        return .resp_ok_nodata;
                    }
                }
            }
        }

        self.gpu_device.createContextId(header.ctx_id) catch return .resp_err_out_of_memory;
        log.info("virgl ctx_create ctx_id={}", .{header.ctx_id});
        return .resp_ok_nodata;
    }

    fn cmdContextResource(
        self: *Gpu,
        header: CtrlHeader,
        req: []const u8,
        attach: bool,
    ) CmdType {
        if (!self.virgl_enabled) return .resp_err_unspec;
        if (req.len < @sizeOf(CtxResource)) return .resp_err_invalid_parameter;
        const cmd = std.mem.bytesToValue(CtxResource, req[0..@sizeOf(CtxResource)]);

        if (comptime gpu_venus) {
            if (self.venus_contexts.contains(header.ctx_id)) {
                const host = if (self.venus_host) |*value| value else return .resp_err_unspec;
                if (attach) {
                    host.attachResource(header.ctx_id, cmd.resource_id);
                } else {
                    host.detachResource(header.ctx_id, cmd.resource_id);
                }
                return .resp_ok_nodata;
            }
        }

        if (!self.gpu_device.hasContext(header.ctx_id)) {
            return .resp_err_invalid_context_id;
        }
        // Linux associates every GEM object with the rendering context, including
        // scanout-only 2D resources. Those live in bobrvm's software scanout map,
        // not virglrenderer, so their context association needs no host call.
        if (self.resources.contains(cmd.resource_id)) return .resp_ok_nodata;
        if (self.gpu_device.getResource(cmd.resource_id) == null) {
            return .resp_err_invalid_resource_id;
        }
        if (attach) {
            self.gpu_device.attachResource(header.ctx_id, cmd.resource_id);
        } else {
            self.gpu_device.detachResource(header.ctx_id, cmd.resource_id);
        }
        return .resp_ok_nodata;
    }

    fn cmdResourceCreate3D(self: *Gpu, req: []const u8) CmdType {
        if (!self.virgl_enabled) return .resp_err_unspec;
        if (req.len < @sizeOf(ResourceCreate3D)) return .resp_err_invalid_parameter;
        const cmd = std.mem.bytesToValue(ResourceCreate3D, req[0..@sizeOf(ResourceCreate3D)]);
        if (cmd.resource_id == 0) return .resp_err_invalid_resource_id;
        if (self.resources.contains(cmd.resource_id) or
            self.gpu_device.getResource(cmd.resource_id) != null)
        {
            return .resp_err_invalid_resource_id;
        }
        if (cmd.width == 0 or cmd.target > @backingInt(virgl.context.ResourceTarget.texture_cube_array) or
            cmd.last_level > 15 or !validSampleCount(cmd.nr_samples))
        {
            return .resp_err_invalid_parameter;
        }
        const target: virgl.context.ResourceTarget = @fromBackingInt(@intCast(
            @as(u8, @truncate(cmd.target)),
        ));
        if (target != .buffer and
            (cmd.width > MAX_RESOURCE_DIM or cmd.height == 0 or
                cmd.height > MAX_RESOURCE_DIM or cmd.depth == 0 or
                cmd.depth > MAX_RESOURCE_DIM or cmd.array_size == 0 or
                cmd.array_size > MAX_RESOURCE_DIM))
        {
            return .resp_err_invalid_parameter;
        }
        const charged_bytes = resource3dCharge(cmd, target) orelse
            return .resp_err_out_of_memory;
        const memory_after = std.math.add(u64, self.memory_bytes_used, charged_bytes) catch
            return .resp_err_out_of_memory;
        if (memory_after > self.memory_bytes_limit) return .resp_err_out_of_memory;
        self.resource3d_bytes.ensureUnusedCapacity(1) catch
            return .resp_err_out_of_memory;

        self.gpu_device.createResourceRecord(.{
            .handle = cmd.resource_id,
            .target = target,
            .format = @fromBackingInt(@intCast(cmd.format)),
            .width = cmd.width,
            .height = cmd.height,
            .depth = cmd.depth,
            .array_size = cmd.array_size,
            .last_level = cmd.last_level,
            .nr_samples = cmd.nr_samples,
            .flags = cmd.flags,
            .bind = cmd.bind,
        }) catch return .resp_err_out_of_memory;
        self.resource3d_bytes.putAssumeCapacity(cmd.resource_id, charged_bytes);
        self.memory_bytes_used = memory_after;
        return .resp_ok_nodata;
    }

    fn resource3dCharge(
        cmd: ResourceCreate3D,
        target: virgl.context.ResourceTarget,
    ) ?u64 {
        if (target == .buffer) return cmd.width;
        var bytes = std.math.mul(u64, cmd.width, cmd.height) catch return null;
        bytes = std.math.mul(u64, bytes, cmd.depth) catch return null;
        bytes = std.math.mul(u64, bytes, cmd.array_size) catch return null;
        bytes = std.math.mul(u64, bytes, @max(cmd.nr_samples, 1)) catch return null;
        bytes = std.math.mul(u64, bytes, 16) catch return null;
        // A full mip chain consumes less than twice the base level.
        return std.math.mul(u64, bytes, if (cmd.last_level == 0) 1 else 2) catch null;
    }

    fn validSampleCount(samples: u32) bool {
        return switch (samples) {
            0, 1, 2, 4, 8, 16 => true,
            else => false,
        };
    }

    fn cmdSubmit3D(
        self: *Gpu,
        header: CtrlHeader,
        req: []const u8,
        chain: *const ring.Chain,
        get_mem: anytype,
    ) CmdType {
        if (!self.virgl_enabled) return .resp_err_unspec;
        if (req.len < @sizeOf(Submit3D)) return .resp_err_invalid_parameter;
        const cmd = std.mem.bytesToValue(Submit3D, req[0..@sizeOf(Submit3D)]);

        // The command stream either follows the header in the same buffer
        // or arrives as a second device-readable descriptor (Linux).
        const inline_data = req[@sizeOf(Submit3D)..];
        const cmd_data: []const u8 = if (inline_data.len >= cmd.size)
            inline_data[0..cmd.size]
        else blk: {
            var readable_idx: u32 = 0;
            for (chain.slice()) |d| {
                if (d.isWrite()) continue;
                readable_idx += 1;
                if (readable_idx == 2) {
                    const mem = ring.get(get_mem, d.addr, d.len) orelse
                        return .resp_err_invalid_parameter;
                    if (mem.len < cmd.size) return .resp_err_invalid_parameter;
                    break :blk mem[0..cmd.size];
                }
            }
            return .resp_err_invalid_parameter;
        };

        // Bring-up diagnostic: log the first few submits' leading opcode so we
        // can see whether the guest reaches real 3D command submission.
        if (self.submit3d_seen < 12) {
            self.submit3d_seen += 1;
            const op0: u8 = if (cmd_data.len >= 4) @truncate(std.mem.readInt(u32, cmd_data[0..4], .little)) else 0xff;
            log.info("virgl submit_3d #{} ctx={} bytes={} first_op={}", .{ self.submit3d_seen, header.ctx_id, cmd_data.len, op0 });
        }

        // Route Venus contexts' command streams to virglrenderer(venus); all
        // others go to the legacy translator.
        if (comptime gpu_venus) {
            if (self.venus_contexts.contains(header.ctx_id)) {
                if (self.venus_host) |*h| {
                    h.submit(header.ctx_id, cmd_data) catch return .resp_err_unspec;
                    return .resp_ok_nodata;
                }
            }
        }

        self.gpu_device.submit(header.ctx_id, cmd_data) catch {
            return .resp_err_unspec;
        };
        return .resp_ok_nodata;
    }

    fn cmdResourceDetachBacking(self: *Gpu, req: []const u8) CmdType {
        if (req.len < @sizeOf(ResourceDetachBacking)) return .resp_err_invalid_parameter;
        const cmd = std.mem.bytesToValue(
            ResourceDetachBacking,
            req[0..@sizeOf(ResourceDetachBacking)],
        );

        if (self.resources.getPtr(cmd.resource_id)) |resource| {
            resource.entries.deinit(self.alloc);
            return .resp_ok_nodata;
        }
        if (self.backing3d.fetchRemove(cmd.resource_id)) |backing| {
            var entries = backing.value;
            entries.deinit(self.alloc);
            if (comptime builtin.os.tag == .linux and gpu_virglrenderer) {
                self.gpu_device.detachBacking(cmd.resource_id);
            }
            return .resp_ok_nodata;
        }
        return .resp_err_invalid_resource_id;
    }

    pub fn mmioSize() usize {
        return mmio.REGION_SIZE;
    }
};

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "Gpu init" {
    const gpu = try Gpu.init(testing.allocator, false);
    defer gpu.deinit();

    const magic = gpu.read(@backingInt(mmio.Reg.magic));
    try testing.expectEqual(mmio.MAGIC, magic);

    const device_id = gpu.read(@backingInt(mmio.Reg.device_id));
    try testing.expectEqual(@as(u32, 16), device_id);
}

test "Gpu config read" {
    const gpu = try Gpu.init(testing.allocator, false);
    defer gpu.deinit();

    const num_scanouts = gpu.read(@backingInt(mmio.Reg.config) + 8);
    try testing.expectEqual(@as(u32, 1), num_scanouts);
}

test "CtrlHeader size" {
    try testing.expectEqual(@as(usize, 24), @sizeOf(CtrlHeader));
}

test "ResourceCreate2D size" {
    try testing.expectEqual(@as(usize, 40), @sizeOf(ResourceCreate2D));
}

test "BackingEntries stores one or two entries inline and preserves scatter gather" {
    var backing: BackingEntries = .empty;
    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    defer backing.deinit(counted.allocator());

    const entries = [_]MemEntry{
        .{ .addr = 0x1000, .length = 4096 },
        .{ .addr = 0x3000, .length = 8192 },
    };
    try backing.replace(counted.allocator(), std.mem.asBytes(&entries), entries.len);
    try testing.expectEqual(@as(usize, 0), counted.allocations);
    try testing.expectEqual(@as(usize, 0), counted.allocated_bytes);
    try testing.expectEqualSlices(MemEntry, &entries, backing.items());

    try backing.replace(counted.allocator(), std.mem.asBytes(&entries[1]), 1);
    try testing.expectEqual(@as(usize, 1), backing.items().len);
    try testing.expectEqual(entries[1].addr, backing.items()[0].addr);
    try testing.expectEqual(entries[1].length, backing.items()[0].length);
}

test "Gpu resource lifecycle via direct command calls" {
    const gpu = try Gpu.init(testing.allocator, false);
    defer gpu.deinit();

    // Create a 4x2 resource
    const create = ResourceCreate2D{
        .header = .{ .type = @backingInt(CmdType.resource_create_2d) },
        .resource_id = 1,
        .format = 2, // XRGB8888
        .width = 4,
        .height = 2,
    };
    var resp = gpu.cmdResourceCreate2D(std.mem.asBytes(&create));
    try testing.expectEqual(CmdType.resp_ok_nodata, resp);
    try testing.expect(gpu.resources.contains(1));
    try testing.expectEqual(@as(usize, 32), gpu.resources.get(1).?.host_data.len);
    try testing.expectEqual(@as(u64, 32), gpu.memory_bytes_used);

    // Scanout it
    const scan = SetScanout{
        .header = .{ .type = @backingInt(CmdType.set_scanout) },
        .r = .{ .width = 4, .height = 2 },
        .scanout_id = 0,
        .resource_id = 1,
    };
    resp = gpu.cmdSetScanout(std.mem.asBytes(&scan));
    try testing.expectEqual(CmdType.resp_ok_nodata, resp);
    try testing.expect(gpu.scanout() != null);

    // Unref clears scanout
    const unref = ResourceUnref{
        .header = .{ .type = @backingInt(CmdType.resource_unref) },
        .resource_id = 1,
    };
    resp = gpu.cmdResourceUnref(std.mem.asBytes(&unref));
    try testing.expectEqual(CmdType.resp_ok_nodata, resp);
    try testing.expect(gpu.scanout() == null);
    try testing.expectEqual(@as(u64, 0), gpu.memory_bytes_used);
}

test "Gpu rejects 2D resources above configured memory" {
    const gpu = try Gpu.initWithMemoryLimit(
        testing.allocator,
        false,
        config_policy.gpu_memory_bytes_min,
    );
    defer gpu.deinit();

    const create = ResourceCreate2D{
        .header = .{ .type = @backingInt(CmdType.resource_create_2d) },
        .resource_id = 1,
        .format = 2,
        .width = Gpu.MAX_RESOURCE_DIM,
        .height = Gpu.MAX_RESOURCE_DIM,
    };
    const response = gpu.cmdResourceCreate2D(std.mem.asBytes(&create));
    try testing.expectEqual(CmdType.resp_err_out_of_memory, response);
    try testing.expectEqual(@as(u64, 0), gpu.memory_bytes_used);
}

test "virgl capset info and submit decode" {
    const gpu = try Gpu.init(testing.allocator, true);
    defer gpu.deinit();
    if (!gpu.virgl_enabled) return error.SkipZigTest;

    // Capset info for index 1 (virgl2)
    const info_req = GetCapsetInfo{
        .header = .{ .type = @backingInt(CmdType.get_capset_info) },
        .capset_index = 1,
    };
    var resp_buf: [64]u8 = undefined;
    var resp_len: u32 = 0;
    const rt = gpu.cmdGetCapsetInfo(std.mem.asBytes(&info_req), &resp_buf, &resp_len);
    try testing.expectEqual(CmdType.resp_ok_capset_info, rt);
    const info = std.mem.bytesToValue(CapsetInfoResp, resp_buf[0..@sizeOf(CapsetInfoResp)]);
    try testing.expectEqual(CAPSET_VIRGL2, info.capset_id);
    try testing.expectEqual(CAPS_V2_SIZE, info.capset_max_size);

    // Context create via header ctx_id (no request body = legacy virgl path)
    const hdr = CtrlHeader{ .type = @backingInt(CmdType.ctx_create), .ctx_id = 7 };
    try testing.expectEqual(CmdType.resp_ok_nodata, gpu.cmdCtxCreate(hdr, &.{}));
    try testing.expect(gpu.gpu_device.contexts.contains(7));

    const create_2d = ResourceCreate2D{
        .header = .{ .type = @backingInt(CmdType.resource_create_2d) },
        .resource_id = 9,
        .format = 2,
        .width = 4,
        .height = 4,
    };
    try testing.expectEqual(
        CmdType.resp_ok_nodata,
        gpu.cmdResourceCreate2D(std.mem.asBytes(&create_2d)),
    );
    const context_resource = CtxResource{
        .header = .{ .type = @backingInt(CmdType.ctx_attach_resource), .ctx_id = 7 },
        .resource_id = 9,
    };
    try testing.expectEqual(
        CmdType.resp_ok_nodata,
        gpu.cmdContextResource(hdr, std.mem.asBytes(&context_resource), true),
    );
    try testing.expectEqual(
        CmdType.resp_ok_nodata,
        gpu.cmdContextResource(hdr, std.mem.asBytes(&context_resource), false),
    );

    // Synthetic virgl stream: NOP + SET_SCISSOR (skipped) decoded without error
    var stream: [5]u32 = undefined;
    stream[0] = (virgl.CommandHeader{ .opcode = .nop, .object_type = .null, .length = 0 }).encode();
    stream[1] = (virgl.CommandHeader{ .opcode = .set_stencil_ref, .object_type = .null, .length = 1 }).encode();
    stream[2] = 0x00010001;
    stream[3] = (virgl.CommandHeader{ .opcode = .set_blend_color, .object_type = .null, .length = 4 }).encode();
    stream[4] = 0; // truncated on purpose? no — keep well-formed: pad below
    // Rebuild well-formed: nop + stencil_ref(1)
    const bytes = std.mem.sliceAsBytes(stream[0..3]);
    try gpu.gpu_device.submit(7, bytes);

    // Destroy
    gpu.gpu_device.destroyContextId(7);
    try testing.expect(!gpu.gpu_device.contexts.contains(7));
}

test "3D resources are bounded, charged, and released" {
    const gpu = try Gpu.initWithMemoryLimit(
        testing.allocator,
        true,
        config_policy.gpu_memory_bytes_min,
    );
    defer gpu.deinit();
    if (!gpu.virgl_enabled) return error.SkipZigTest;

    var create = ResourceCreate3D{
        .header = .{ .type = @backingInt(CmdType.resource_create_3d) },
        .resource_id = 41,
        .target = @backingInt(virgl.context.ResourceTarget.buffer),
        .format = @backingInt(virgl.protocol.Format.r8_unorm),
        .bind = 1 << 4,
        .width = 4096,
        .height = 1,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
    };
    try testing.expectEqual(
        CmdType.resp_ok_nodata,
        gpu.cmdResourceCreate3D(std.mem.asBytes(&create)),
    );
    try testing.expectEqual(@as(u64, 4096), gpu.memory_bytes_used);
    try testing.expectEqual(@as(u64, 4096), gpu.resource3d_bytes.get(41).?);

    const unref = ResourceUnref{
        .header = .{ .type = @backingInt(CmdType.resource_unref) },
        .resource_id = 41,
    };
    try testing.expectEqual(
        CmdType.resp_ok_nodata,
        gpu.cmdResourceUnref(std.mem.asBytes(&unref)),
    );
    try testing.expectEqual(@as(u64, 0), gpu.memory_bytes_used);

    create.resource_id = 42;
    create.width = @intCast(config_policy.gpu_memory_bytes_min + 1);
    try testing.expectEqual(
        CmdType.resp_err_out_of_memory,
        gpu.cmdResourceCreate3D(std.mem.asBytes(&create)),
    );
    create.width = 4096;
    create.nr_samples = 3;
    try testing.expectEqual(
        CmdType.resp_err_invalid_parameter,
        gpu.cmdResourceCreate3D(std.mem.asBytes(&create)),
    );
}

test "transfer_to_host_2d full and partial paths match guest backing" {
    const gpu = try Gpu.init(testing.allocator, false);
    defer gpu.deinit();

    // A 64x8 XRGB resource backed by a single contiguous region in our
    // fake guest memory at 0x1000.
    const w: u32 = 64;
    const h: u32 = 8;
    const bytes = @as(usize, w) * h * 4;

    const guest = try testing.allocator.alloc(u8, bytes);
    defer testing.allocator.free(guest);
    for (guest, 0..) |*b, i| b.* = @truncate(i * 7 + 3);

    const Ctx = struct {
        var mem: []u8 = undefined;
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr < 0x1000) return null;
            const off = addr - 0x1000;
            if (off + len > mem.len) return null;
            return mem[off..][0..len];
        }
    };
    Ctx.mem = guest;
    gpu.setGuestMemory(Ctx.get);

    // create_2d
    const create = ResourceCreate2D{
        .header = .{ .type = @backingInt(CmdType.resource_create_2d) },
        .resource_id = 1,
        .format = 2,
        .width = w,
        .height = h,
    };
    try testing.expectEqual(CmdType.resp_ok_nodata, gpu.cmdResourceCreate2D(std.mem.asBytes(&create)));

    // attach a single contiguous backing entry
    const AttachMsg = extern struct { hdr: ResourceAttachBacking, entry: MemEntry };
    const attach = AttachMsg{
        .hdr = .{
            .header = .{ .type = @backingInt(CmdType.resource_attach_backing) },
            .resource_id = 1,
            .nr_entries = 1,
        },
        .entry = .{ .addr = 0x1000, .length = @intCast(bytes) },
    };
    var empty_chain = ring.Chain{};
    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    gpu.alloc = counted.allocator();
    try testing.expectEqual(
        CmdType.resp_ok_nodata,
        gpu.cmdResourceAttachBacking(std.mem.asBytes(&attach), &empty_chain, Ctx.get),
    );
    gpu.alloc = testing.allocator;
    try testing.expectEqual(@as(usize, 0), counted.allocations);
    try testing.expectEqual(@as(usize, 0), counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 1), gpu.resources.get(1).?.entries.items().len);

    // full-surface transfer (hits the fast path)
    const xfer = TransferToHost2D{
        .header = .{ .type = @backingInt(CmdType.transfer_to_host_2d) },
        .r = .{ .width = w, .height = h },
        .offset = 0,
        .resource_id = 1,
    };
    try testing.expectEqual(CmdType.resp_ok_nodata, gpu.cmdTransferToHost2D(std.mem.asBytes(&xfer), Ctx.get));

    // host copy must match the guest backing byte-for-byte
    const res = gpu.resources.getPtr(1).?;
    try testing.expect(std.mem.eql(u8, res.host_data, guest));

    @memset(res.host_data, 0);
    const partial = TransferToHost2D{
        .header = .{ .type = @backingInt(CmdType.transfer_to_host_2d) },
        .r = .{ .x = 7, .y = 2, .width = 11, .height = 4 },
        .offset = (2 * w + 7) * Resource2D.BYTES_PER_PIXEL,
        .resource_id = 1,
    };
    try testing.expectEqual(
        CmdType.resp_ok_nodata,
        gpu.cmdTransferToHost2D(std.mem.asBytes(&partial), Ctx.get),
    );
    for (0..h) |row| {
        const row_offset = row * w * Resource2D.BYTES_PER_PIXEL;
        const copied_offset = row_offset + 7 * Resource2D.BYTES_PER_PIXEL;
        const copied_len = 11 * Resource2D.BYTES_PER_PIXEL;
        if (row >= 2 and row < 6) {
            try testing.expect(std.mem.allEqual(
                u8,
                res.host_data[row_offset..copied_offset],
                0,
            ));
            try testing.expectEqualSlices(
                u8,
                guest[copied_offset..][0..copied_len],
                res.host_data[copied_offset..][0..copied_len],
            );
            const row_end = row_offset + w * Resource2D.BYTES_PER_PIXEL;
            try testing.expect(std.mem.allEqual(
                u8,
                res.host_data[copied_offset + copied_len .. row_end],
                0,
            ));
        } else {
            try testing.expect(std.mem.allEqual(
                u8,
                res.host_data[row_offset..][0 .. w * 4],
                0,
            ));
        }
    }
}

test "transfer_to_host_3d uploads guest TEXTURE data via replaceRegion" {
    const gpu = try Gpu.init(testing.allocator, true);
    defer gpu.deinit();
    if (!gpu.virgl_enabled) return error.SkipZigTest;

    // A 2x2 BGRA texture: 4 distinct pixels.
    const nbytes: u32 = 2 * 2 * 4;
    const guest = try testing.allocator.alloc(u8, nbytes);
    defer testing.allocator.free(guest);
    for (guest, 0..) |*b, i| b.* = @truncate(i * 11 + 5);

    const Ctx = struct {
        var mem: []u8 = undefined;
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr < 0x1000) return null;
            const off = addr - 0x1000;
            if (off + len > mem.len) return null;
            return mem[off..][0..len];
        }
    };
    Ctx.mem = guest;
    gpu.setGuestMemory(Ctx.get);

    // texture_2d (2) with sampler_view bind (1<<3).
    const create = ResourceCreate3D{
        .header = .{ .type = @backingInt(CmdType.resource_create_3d) },
        .resource_id = 1,
        .target = 2,
        .format = @backingInt(@import("../gpu/virgl/protocol.zig").Format.b8g8r8a8_unorm),
        .bind = 1 << 3,
        .width = 2,
        .height = 2,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
    };
    try testing.expectEqual(CmdType.resp_ok_nodata, gpu.cmdResourceCreate3D(std.mem.asBytes(&create)));
    if (gpu.gpu_device.renderer == null) return error.SkipZigTest;

    const AttachMsg = extern struct { hdr: ResourceAttachBacking, entry: MemEntry };
    const attach = AttachMsg{
        .hdr = .{
            .header = .{ .type = @backingInt(CmdType.resource_attach_backing) },
            .resource_id = 1,
            .nr_entries = 1,
        },
        .entry = .{ .addr = 0x1000, .length = nbytes },
    };
    var empty_chain = ring.Chain{};
    try testing.expectEqual(
        CmdType.resp_ok_nodata,
        gpu.cmdResourceAttachBacking(std.mem.asBytes(&attach), &empty_chain, Ctx.get),
    );

    // Full-rect transfer (tight stride via stride=0).
    const xfer = TransferHost3D{
        .header = .{ .type = @backingInt(CmdType.transfer_to_host_3d) },
        .box = .{ .x = 0, .y = 0, .z = 0, .w = 2, .h = 2, .d = 1 },
        .offset = 0,
        .resource_id = 1,
        .level = 0,
        .stride = 0,
        .layer_stride = 0,
    };
    var counted = std.testing.FailingAllocator.init(testing.allocator, .{});
    gpu.alloc = counted.allocator();
    try testing.expectEqual(
        CmdType.resp_ok_nodata,
        gpu.cmdTransferToHost3D(std.mem.asBytes(&xfer), Ctx.get),
    );
    gpu.alloc = testing.allocator;
    try testing.expectEqual(@as(usize, 0), counted.allocations);
    try testing.expectEqual(@as(usize, 0), counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 0), gpu.transfer3d_staging.len);

    // Read the texture back from the GPU: must match the guest bytes.
    var out: [nbytes]u8 = undefined;
    try testing.expect(gpu.gpu_device.readbackResource(1, &out));
    try testing.expectEqualSlices(u8, guest, &out);
}

test "strided contiguous texture upload borrows guest backing" {
    const gpu = try Gpu.init(testing.allocator, false);
    defer gpu.deinit();

    var guest: [64]u8 = undefined;
    for (&guest, 0..) |*byte, index| byte.* = @truncate(index * 7 + 3);
    const Ctx = struct {
        var mem: []u8 = undefined;
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr < 0x1000) return null;
            const offset: usize = @intCast(addr - 0x1000);
            if (offset + len > mem.len) return null;
            return mem[offset..][0..len];
        }
    };
    Ctx.mem = &guest;
    const entries = [_]MemEntry{.{ .addr = 0x1000, .length = guest.len }};

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    gpu.alloc = counted.allocator();
    const upload = try gpu.textureUploadData(&entries, 0, 16, 8, 4, 32, Ctx.get);
    gpu.alloc = testing.allocator;

    try testing.expectEqual(@as(usize, 0), counted.allocations);
    try testing.expectEqual(@as(usize, 0), counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 64), upload.data.len);
    try testing.expectEqual(@as(u32, 16), upload.bytes_per_row);
    try testing.expectEqual(guest[0..].ptr, upload.data.ptr);
    for (0..4) |row| {
        try testing.expectEqualSlices(
            u8,
            guest[row * 16 ..][0..8],
            upload.data[row * upload.bytes_per_row ..][0..8],
        );
    }
}

test "strided fragmented texture upload retains compact staging" {
    const gpu = try Gpu.init(testing.allocator, false);
    defer gpu.deinit();

    var guest: [64]u8 = undefined;
    for (&guest, 0..) |*byte, index| byte.* = @truncate(index * 5 + 1);
    const Ctx = struct {
        var mem: []u8 = undefined;
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr < 0x1000) return null;
            const offset: usize = @intCast(addr - 0x1000);
            if (offset + len > mem.len) return null;
            return mem[offset..][0..len];
        }
    };
    Ctx.mem = &guest;
    const entries = [_]MemEntry{
        .{ .addr = 0x1000, .length = 32 },
        .{ .addr = 0x1020, .length = 32 },
    };

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    gpu.alloc = counted.allocator();
    const upload = try gpu.textureUploadData(&entries, 0, 16, 8, 4, 32, Ctx.get);
    try testing.expectEqual(@as(usize, 32), upload.data.len);
    try testing.expectEqual(@as(u32, 8), upload.bytes_per_row);
    for (0..4) |row| {
        try testing.expectEqualSlices(
            u8,
            guest[row * 16 ..][0..8],
            upload.data[row * 8 ..][0..8],
        );
    }

    _ = try gpu.textureUploadData(&entries, 0, 16, 10, 4, 40, Ctx.get);
    _ = try gpu.textureUploadData(&entries, 0, 16, 12, 4, 48, Ctx.get);
    gpu.alloc = testing.allocator;

    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(@as(usize, 1), counted.resize_index);
    try testing.expectEqual(@as(usize, 48), counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 48), gpu.transfer3d_staging.len);
}

test "transfer_to_host_3d uploads guest vertex data into the resource's MTLBuffer" {
    const gpu = try Gpu.init(testing.allocator, true);
    defer gpu.deinit();
    if (!gpu.virgl_enabled) return error.SkipZigTest;

    const nbytes: u32 = 24; // 3 vertices * float2

    const guest = try testing.allocator.alloc(u8, nbytes);
    defer testing.allocator.free(guest);
    for (guest, 0..) |*b, i| b.* = @truncate(i + 1);

    const Ctx = struct {
        var mem: []u8 = undefined;
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr < 0x1000) return null;
            const off = addr - 0x1000;
            if (off + len > mem.len) return null;
            return mem[off..][0..len];
        }
    };
    Ctx.mem = guest;
    gpu.setGuestMemory(Ctx.get);

    // Create a 3D buffer resource (target=buffer(0), bind=vertex_buffer).
    const create = ResourceCreate3D{
        .header = .{ .type = @backingInt(CmdType.resource_create_3d) },
        .resource_id = 1,
        .target = 0,
        .format = 0,
        .bind = 1 << 4, // PIPE_BIND_VERTEX_BUFFER
        .width = nbytes, // buffers encode byte size in width
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
    };
    try testing.expectEqual(CmdType.resp_ok_nodata, gpu.cmdResourceCreate3D(std.mem.asBytes(&create)));

    if (gpu.gpu_device.renderer == null) return error.SkipZigTest;

    // Attach a single contiguous backing region.
    const AttachMsg = extern struct { hdr: ResourceAttachBacking, entry: MemEntry };
    const attach = AttachMsg{
        .hdr = .{
            .header = .{ .type = @backingInt(CmdType.resource_attach_backing) },
            .resource_id = 1,
            .nr_entries = 1,
        },
        .entry = .{ .addr = 0x1000, .length = nbytes },
    };
    var empty_chain = ring.Chain{};
    try testing.expectEqual(
        CmdType.resp_ok_nodata,
        gpu.cmdResourceAttachBacking(std.mem.asBytes(&attach), &empty_chain, Ctx.get),
    );

    // Transfer the whole buffer to the host.
    const xfer = TransferHost3D{
        .header = .{ .type = @backingInt(CmdType.transfer_to_host_3d) },
        .box = .{ .x = 0, .y = 0, .z = 0, .w = nbytes, .h = 1, .d = 1 },
        .offset = 0,
        .resource_id = 1,
        .level = 0,
        .stride = 0,
        .layer_stride = 0,
    };
    try testing.expectEqual(CmdType.resp_ok_nodata, gpu.cmdTransferToHost3D(std.mem.asBytes(&xfer), Ctx.get));

    // The MTLBuffer must now hold the guest vertex bytes exactly.
    const contents = gpu.gpu_device.bufferContents(1).?;
    try testing.expect(std.mem.eql(u8, contents[0..nbytes], guest));
}

test "3D scanout presents rendered GPU pixels" {
    const gpu = try Gpu.init(testing.allocator, true);
    defer gpu.deinit();

    // A 3D render-target resource that will also be the scanout.
    try gpu.gpu_device.createResourceRecord(.{
        .handle = 10,
        .target = .texture_2d,
        .format = .b8g8r8a8_unorm,
        .width = 32,
        .height = 32,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = 1 << 1, // PIPE_BIND_RENDER_TARGET
    });
    if (gpu.gpu_device.renderer == null) return error.SkipZigTest;

    const scan = SetScanout{
        .header = .{ .type = @backingInt(CmdType.set_scanout) },
        .r = .{ .width = 32, .height = 32 },
        .scanout_id = 0,
        .resource_id = 10,
    };
    try testing.expectEqual(CmdType.resp_ok_nodata, gpu.cmdSetScanout(std.mem.asBytes(&scan)));

    // Render RED into it via a clear command stream.
    try gpu.gpu_device.createContextId(1);
    var w: [17]u32 = undefined;
    var i: usize = 0;
    w[i] = 1 | (8 << 8) | (3 << 16); // create SURFACE
    i += 1;
    w[i] = 60;
    i += 1;
    w[i] = 10;
    i += 1;
    w[i] = 1; // format bgra8
    i += 1;
    w[i] = 5 | (3 << 16); // set_framebuffer
    i += 1;
    w[i] = 1;
    i += 1;
    w[i] = 0;
    i += 1;
    w[i] = 60;
    i += 1;
    w[i] = 7 | (8 << 16); // clear
    i += 1;
    w[i] = 4;
    i += 1;
    w[i] = @bitCast(@as(f32, 1.0)); // r
    i += 1;
    w[i] = @bitCast(@as(f32, 0.0)); // g
    i += 1;
    w[i] = @bitCast(@as(f32, 0.0)); // b
    i += 1;
    w[i] = @bitCast(@as(f32, 1.0)); // a
    i += 1;
    w[i] = 0;
    i += 1;
    w[i] = 0;
    i += 1;
    w[i] = 0;
    i += 1;
    try gpu.gpu_device.submit(1, std.mem.sliceAsBytes(w[0..i]));

    const flush = ResourceFlush{
        .header = .{ .type = @backingInt(CmdType.resource_flush) },
        .r = .{ .width = 32, .height = 32 },
        .resource_id = 10,
    };
    try testing.expectEqual(CmdType.resp_ok_nodata, gpu.cmdResourceFlush(std.mem.asBytes(&flush), null));

    const view = gpu.scanout() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 32), view.width);
    // Pixels come from the render target's IOSurface directly (zero-copy 3D
    // present) when available, otherwise from the readback buffer.
    const pixels = if (view.surface) |surf|
        (iosurface.baseAddressOf(surf) orelse return error.TestUnexpectedResult)[0 .. @as(usize, view.width) * view.height * 4]
    else
        view.data;
    const c = ((16 * 32) + 16) * 4;
    // Red in BGRA host memory: B<40, G<40, R>200.
    try testing.expect(pixels[c + 2] > 200 and pixels[c + 1] < 40 and pixels[c + 0] < 40);
}

test "scanout frame generation advances only on flush of the scanout" {
    const gpu = try Gpu.init(testing.allocator, false);
    defer gpu.deinit();

    const Ctx = struct {
        var mem: [4096]u8 = undefined;
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr < 0x1000) return null;
            const off = addr - 0x1000;
            if (off + len > mem.len) return null;
            return mem[off..][0..len];
        }
    };
    gpu.setGuestMemory(Ctx.get);

    // 8x8 resource, scanned out.
    const create = ResourceCreate2D{
        .header = .{ .type = @backingInt(CmdType.resource_create_2d) },
        .resource_id = 1,
        .format = 2,
        .width = 8,
        .height = 8,
    };
    _ = gpu.cmdResourceCreate2D(std.mem.asBytes(&create));

    const gen0 = gpu.scanout(); // no scanout yet
    try testing.expect(gen0 == null);

    const scan = SetScanout{
        .header = .{ .type = @backingInt(CmdType.set_scanout) },
        .r = .{ .width = 8, .height = 8 },
        .scanout_id = 0,
        .resource_id = 1,
    };
    _ = gpu.cmdSetScanout(std.mem.asBytes(&scan));
    const g_after_scanout = gpu.scanout().?.generation;
    const present_after_scanout = gpu.presentationGeneration();
    try testing.expect(present_after_scanout > 0);

    // Flushing the scanout resource advances the generation.
    const flush = ResourceFlush{
        .header = .{ .type = @backingInt(CmdType.resource_flush) },
        .r = .{ .width = 8, .height = 8 },
        .resource_id = 1,
    };
    _ = gpu.cmdResourceFlush(std.mem.asBytes(&flush), null);
    try testing.expectEqual(g_after_scanout + 1, gpu.scanout().?.generation);
    try testing.expectEqual(present_after_scanout + 1, gpu.presentationGeneration());

    // Flushing a non-scanout resource does not.
    const g = gpu.scanout().?.generation;
    const flush_other = ResourceFlush{
        .header = .{ .type = @backingInt(CmdType.resource_flush) },
        .r = .{ .width = 8, .height = 8 },
        .resource_id = 999,
    };
    _ = gpu.cmdResourceFlush(std.mem.asBytes(&flush_other), null);
    try testing.expectEqual(g, gpu.scanout().?.generation);
    try testing.expectEqual(present_after_scanout + 1, gpu.presentationGeneration());
}

test "GPU reset clears queue cursors" {
    const gpu = try Gpu.init(testing.allocator, false);
    defer gpu.deinit();

    gpu.ctrl_last_avail = 17;
    gpu.cursor_last_avail = 9;
    gpu.transport.status = .{ .driver_ok = true };

    gpu.reset();

    try testing.expectEqual(@as(u16, 0), gpu.ctrl_last_avail);
    try testing.expectEqual(@as(u16, 0), gpu.cursor_last_avail);
    try testing.expectEqual(mmio.Status{}, gpu.transport.status);
}

test "hardware cursor: update_cursor sets image+position, move_cursor repositions only" {
    const gpu = try Gpu.init(testing.allocator, false);
    defer gpu.deinit();

    const Ready = struct {
        var count: u32 = 0;
        fn call(_: ?*anyopaque) void {
            count += 1;
        }
    };
    Ready.count = 0;
    gpu.setFrameCallback(FrameReady.initRaw(Ready.call, null));

    const Ctx = struct {
        var mem: [4096]u8 = undefined;
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr < 0x1000) return null;
            const off = addr - 0x1000;
            if (off + len > mem.len) return null;
            return mem[off..][0..len];
        }
    };
    gpu.setGuestMemory(Ctx.get);

    // No cursor yet.
    try testing.expect(gpu.cursorView() == null);

    // Create the 4x4 cursor sprite resource the guest would've uploaded.
    const create = ResourceCreate2D{
        .header = .{ .type = @backingInt(CmdType.resource_create_2d) },
        .resource_id = 7,
        .format = 2,
        .width = 4,
        .height = 4,
    };
    _ = gpu.cmdResourceCreate2D(std.mem.asBytes(&create));

    const update = UpdateCursor{
        .header = .{ .type = @backingInt(CmdType.update_cursor) },
        .pos = .{ .scanout_id = 0, .x = 100, .y = 50 },
        .resource_id = 7,
        .hot_x = 1,
        .hot_y = 2,
    };
    gpu.handleCursorCommand(std.mem.asBytes(&update));
    const present_after_update = gpu.presentationGeneration();

    const view1 = gpu.cursorView() orelse return error.TestExpectedCursor;
    try testing.expectEqual(@as(u32, 4), view1.width);
    try testing.expectEqual(@as(u32, 4), view1.height);
    try testing.expectEqual(@as(u32, 1), view1.hot_x);
    try testing.expectEqual(@as(u32, 2), view1.hot_y);
    try testing.expectEqual(@as(i32, 100), view1.x);
    try testing.expectEqual(@as(i32, 50), view1.y);
    const gen1 = view1.generation;

    // MOVE_CURSOR (resource_id=0): repositions only, keeps the same image
    // and hotspot, and still bumps the generation (redraw on motion alone).
    const move = UpdateCursor{
        .header = .{ .type = @backingInt(CmdType.move_cursor) },
        .pos = .{ .scanout_id = 0, .x = 200, .y = 150 },
        .resource_id = 0,
        .hot_x = 0,
        .hot_y = 0,
    };
    gpu.handleCursorCommand(std.mem.asBytes(&move));
    try testing.expectEqual(present_after_update + 1, gpu.presentationGeneration());

    const view2 = gpu.cursorView() orelse return error.TestExpectedCursor;
    try testing.expectEqual(@as(i32, 200), view2.x);
    try testing.expectEqual(@as(i32, 150), view2.y);
    try testing.expectEqual(@as(u32, 1), view2.hot_x); // unchanged by move_cursor
    try testing.expectEqual(@as(u32, 2), view2.hot_y);
    try testing.expect(view2.generation != gen1);

    // resource_id=0 on UPDATE_CURSOR hides the cursor.
    const hide = UpdateCursor{
        .header = .{ .type = @backingInt(CmdType.update_cursor) },
        .pos = .{ .scanout_id = 0, .x = 200, .y = 150 },
        .resource_id = 0,
        .hot_x = 0,
        .hot_y = 0,
    };
    gpu.handleCursorCommand(std.mem.asBytes(&hide));
    try testing.expect(gpu.cursorView() == null);
    try testing.expectEqual(present_after_update + 2, gpu.presentationGeneration());
    try testing.expectEqual(@as(u32, 3), Ready.count);
}

test "EDID feature advertised" {
    const gpu = try Gpu.init(testing.allocator, false);
    defer gpu.deinit();

    try testing.expect(gpu.transport.device_features & Features.EDID != 0);
    // Low 32 bits via the MMIO register path (sel defaults to 0).
    const low = gpu.read(@backingInt(mmio.Reg.device_features));
    try testing.expect(low & @as(u32, @truncate(Features.EDID)) != 0);
}

test "get_edid returns a valid preferred-mode EDID" {
    const gpu = try Gpu.init(testing.allocator, false);
    defer gpu.deinit();
    gpu.setDisplaySize(1440, 900);

    const req = GetEdid{
        .header = .{ .type = @backingInt(CmdType.get_edid) },
        .scanout = 0,
    };
    var resp_buf: [@sizeOf(RespEdid)]u8 = undefined;
    var resp_len: u32 = 0;
    const rt = gpu.cmdGetEdid(std.mem.asBytes(&req), &resp_buf, &resp_len);
    try testing.expectEqual(CmdType.resp_ok_edid, rt);
    try testing.expectEqual(@as(u32, @sizeOf(RespEdid)), resp_len);

    const resp = std.mem.bytesToValue(RespEdid, resp_buf[0..@sizeOf(RespEdid)]);
    try testing.expectEqual(@as(u32, 128), resp.size);
    const edid = resp.edid[0..128];
    // Magic header
    try testing.expectEqualSlices(u8, &.{ 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00 }, edid[0..8]);
    // Block checksums to 0 mod 256
    var sum: u8 = 0;
    for (edid) |b| sum +%= b;
    try testing.expectEqual(@as(u8, 0), sum);
    // DTD carries the preferred mode's active pixels
    const ha = @as(u32, edid[56]) | (@as(u32, edid[58] >> 4) << 8);
    const va = @as(u32, edid[59]) | (@as(u32, edid[61] >> 4) << 8);
    try testing.expectEqual(@as(u32, 1440), ha);
    try testing.expectEqual(@as(u32, 900), va);

    // Non-zero scanout is rejected.
    const bad = GetEdid{
        .header = .{ .type = @backingInt(CmdType.get_edid) },
        .scanout = 1,
    };
    try testing.expectEqual(
        CmdType.resp_err_invalid_scanout_id,
        gpu.cmdGetEdid(std.mem.asBytes(&bad), &resp_buf, &resp_len),
    );
}

test "buildEdid clamps oversized modes to DTD field limits" {
    var edid: [128]u8 = undefined;
    buildEdid(7680, 4320, &edid);

    var sum: u8 = 0;
    for (edid) |b| sum +%= b;
    try testing.expectEqual(@as(u8, 0), sum);

    const ha = @as(u32, edid[56]) | (@as(u32, edid[58] >> 4) << 8);
    const va = @as(u32, edid[59]) | (@as(u32, edid[61] >> 4) << 8);
    try testing.expectEqual(@as(u32, 4095), ha);
    try testing.expectEqual(@as(u32, 4095), va);
    // Pixel clock clamped to u16
    const clock = @as(u32, edid[54]) | (@as(u32, edid[55]) << 8);
    try testing.expect(clock <= std.math.maxInt(u16));
}

test "resizeDisplay flags the display event and raises config-change" {
    const gpu = try Gpu.init(testing.allocator, false);
    defer gpu.deinit();

    const Line = struct {
        var level: bool = false;
        fn cb(l: bool, _: ?*anyopaque) void {
            level = l;
        }
    };
    Line.level = false;
    gpu.transport.setIrqCallback(mmio.Irq.initRaw(Line.cb, null));

    // Boot size = fbdev framebuffer allocation = the resize ceiling.
    gpu.setDisplaySize(2560, 1440);

    const gen_before = gpu.transport.config_generation;
    gpu.resizeDisplay(1920, 1080);

    // Event bit visible through the config-space read path.
    try testing.expectEqual(EVENT_DISPLAY, gpu.read(@backingInt(mmio.Reg.config)));
    try testing.expect(gpu.transport.interrupt_status.config_change);
    try testing.expect(Line.level);
    try testing.expectEqual(gen_before +% 1, gpu.transport.config_generation);

    // Display info reflects the new size immediately.
    var resp_buf: [@sizeOf(DisplayInfoResp)]u8 = undefined;
    var resp_len: u32 = 0;
    try testing.expectEqual(CmdType.resp_ok_display_info, gpu.cmdGetDisplayInfo(&resp_buf, &resp_len));
    const info = std.mem.bytesToValue(DisplayInfoResp, resp_buf[0..@sizeOf(DisplayInfoResp)]);
    try testing.expectEqual(@as(u32, 1920), info.pmodes[0].r.width);
    try testing.expectEqual(@as(u32, 1080), info.pmodes[0].r.height);

    // Guest clears the event via events_clear.
    gpu.write(@backingInt(mmio.Reg.config) + @offsetOf(Config, "events_clear"), EVENT_DISPLAY);
    try testing.expectEqual(@as(u32, 0), gpu.read(@backingInt(mmio.Reg.config)));

    // Unchanged size is a no-op (no spurious generation bump).
    const gen_after = gpu.transport.config_generation;
    gpu.resizeDisplay(1920, 1080);
    try testing.expectEqual(gen_after, gpu.transport.config_generation);

    // Tiny sizes clamp to the minimum instead of wedging the guest.
    gpu.resizeDisplay(1, 1);
    try testing.expectEqual(Gpu.MIN_DISPLAY_DIM, gpu.display_width);
    try testing.expectEqual(Gpu.MIN_DISPLAY_DIM, gpu.display_height);

    // Oversized requests clamp to the BOOT size: the guest fbdev fb can
    // never grow, and advertising a mode that can't fit it makes the fbdev
    // client disable the display (black screen).
    gpu.resizeDisplay(4000, 3000);
    try testing.expectEqual(@as(u32, 2560), gpu.display_width);
    try testing.expectEqual(@as(u32, 1440), gpu.display_height);
}

test "guest modeset at new size after resizeDisplay" {
    const gpu = try Gpu.init(testing.allocator, false);
    defer gpu.deinit();

    gpu.resizeDisplay(640, 480);

    // Guest responds to the hotplug by creating a new resource at the new
    // size and scanning it out.
    const create = ResourceCreate2D{
        .header = .{ .type = @backingInt(CmdType.resource_create_2d) },
        .resource_id = 2,
        .format = 2,
        .width = 640,
        .height = 480,
    };
    try testing.expectEqual(CmdType.resp_ok_nodata, gpu.cmdResourceCreate2D(std.mem.asBytes(&create)));
    const scan = SetScanout{
        .header = .{ .type = @backingInt(CmdType.set_scanout) },
        .r = .{ .width = 640, .height = 480 },
        .scanout_id = 0,
        .resource_id = 2,
    };
    try testing.expectEqual(CmdType.resp_ok_nodata, gpu.cmdSetScanout(std.mem.asBytes(&scan)));

    const view = gpu.scanout().?;
    try testing.expectEqual(@as(u32, 640), view.width);
    try testing.expectEqual(@as(u32, 480), view.height);
}

test "3D scanout capacity amortizes incremental growth" {
    const gpu = try Gpu.init(testing.allocator, false);
    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    gpu.alloc = counted.allocator();
    defer gpu.deinit();

    for (0..64) |step| {
        try testing.expect(gpu.ensureScanout3dCapacity(4096 + step * 4));
    }
    try testing.expect(gpu.ensureScanout3dCapacity(4096));

    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(@as(usize, 6144), counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 1), counted.resize_index);
    try testing.expectEqual(@as(usize, 6144), gpu.scanout3d_data.len);
}

test "cmdSetScanout invokes frame_ready on both enable and disable" {
    const gpu = try Gpu.init(testing.allocator, false);
    defer gpu.deinit();

    const Ready = struct {
        var calls: usize = 0;
        fn call(_: ?*anyopaque) void {
            calls += 1;
        }
    };
    Ready.calls = 0;
    gpu.setFrameCallback(FrameReady.initRaw(Ready.call, null));

    const create = ResourceCreate2D{
        .header = .{ .type = @backingInt(CmdType.resource_create_2d) },
        .resource_id = 1,
        .format = 2,
        .width = 640,
        .height = 480,
    };
    try testing.expectEqual(CmdType.resp_ok_nodata, gpu.cmdResourceCreate2D(std.mem.asBytes(&create)));

    const enable = SetScanout{
        .header = .{ .type = @backingInt(CmdType.set_scanout) },
        .r = .{ .width = 640, .height = 480 },
        .scanout_id = 0,
        .resource_id = 1,
    };
    try testing.expectEqual(CmdType.resp_ok_nodata, gpu.cmdSetScanout(std.mem.asBytes(&enable)));
    try testing.expectEqual(@as(usize, 1), Ready.calls);

    const disable = SetScanout{
        .header = .{ .type = @backingInt(CmdType.set_scanout) },
        .r = .{},
        .scanout_id = 0,
        .resource_id = 0,
    };
    try testing.expectEqual(CmdType.resp_ok_nodata, gpu.cmdSetScanout(std.mem.asBytes(&disable)));
    try testing.expectEqual(@as(usize, 2), Ready.calls);
    try testing.expect(gpu.scanout() == null);
}

test "cmdSetScanoutBlob invokes frame_ready on both enable and disable" {
    const gpu = try Gpu.init(testing.allocator, false);
    defer gpu.deinit();

    const Ready = struct {
        var calls: usize = 0;
        fn call(_: ?*anyopaque) void {
            calls += 1;
        }
    };
    Ready.calls = 0;
    gpu.setFrameCallback(FrameReady.initRaw(Ready.call, null));

    try gpu.blob_meta.put(7, .{ .blob_mem = venus.BLOB_MEM_HOST3D, .blob_flags = 1, .size = 640 * 480 * 4 });

    const enable = SetScanoutBlob{
        .header = .{ .type = @backingInt(CmdType.set_scanout_blob) },
        .r = .{ .width = 640, .height = 480 },
        .scanout_id = 0,
        .resource_id = 7,
        .width = 640,
        .height = 480,
        .format = 1,
        .strides = .{ 640 * 4, 0, 0, 0 },
        .offsets = .{ 0, 0, 0, 0 },
    };
    try testing.expectEqual(CmdType.resp_ok_nodata, gpu.cmdSetScanoutBlob(std.mem.asBytes(&enable), null));
    try testing.expectEqual(@as(usize, 1), Ready.calls);

    const disable = SetScanoutBlob{
        .header = .{ .type = @backingInt(CmdType.set_scanout_blob) },
        .r = .{},
        .scanout_id = 0,
        .resource_id = 0,
        .width = 0,
        .height = 0,
        .format = 0,
        .strides = .{ 0, 0, 0, 0 },
        .offsets = .{ 0, 0, 0, 0 },
    };
    try testing.expectEqual(CmdType.resp_ok_nodata, gpu.cmdSetScanoutBlob(std.mem.asBytes(&disable), null));
    try testing.expectEqual(@as(usize, 2), Ready.calls);
}

test "SET_SCANOUT_BLOB presents HOST3D mapped pixels with RGBA->BGRA swizzle and double-buffering" {
    const gpu = try Gpu.init(testing.allocator, false);
    defer gpu.deinit();

    // 4x2 RGBA8 (format 67) framebuffer with 32-byte stride and 16-byte offset.
    var host_backing: [16 + 32 * 2]u8 = @splat(0);
    // Row 0, pixel 0: R=0xAA, G=0xBB, B=0xCC, A=0xDD -> BGRA: CC BB AA DD.
    host_backing[16 + 0] = 0xAA;
    host_backing[16 + 1] = 0xBB;
    host_backing[16 + 2] = 0xCC;
    host_backing[16 + 3] = 0xDD;
    // Row 1, pixel 3: R=0x11, G=0x22, B=0x33, A=0x44 -> BGRA: 33 22 11 44.
    host_backing[16 + 32 + 12 + 0] = 0x11;
    host_backing[16 + 32 + 12 + 1] = 0x22;
    host_backing[16 + 32 + 12 + 2] = 0x33;
    host_backing[16 + 32 + 12 + 3] = 0x44;

    try gpu.blob_meta.put(42, .{
        .blob_mem = venus.BLOB_MEM_HOST3D,
        .blob_flags = 1,
        .size = host_backing.len,
    });
    try gpu.venus_mappings.put(42, .{
        .pa = 0x2_0000_0000,
        .size = 0x4000,
        .host_ptr = &host_backing,
        .host_size = host_backing.len,
    });

    const scan = SetScanoutBlob{
        .header = .{ .type = @backingInt(CmdType.set_scanout_blob) },
        .r = .{ .x = 0, .y = 0, .width = 4, .height = 2 },
        .scanout_id = 0,
        .resource_id = 42,
        .width = 4,
        .height = 2,
        .format = 67, // R8G8B8A8_UNORM
        .strides = .{ 32, 0, 0, 0 },
        .offsets = .{ 16, 0, 0, 0 },
    };
    try testing.expectEqual(CmdType.resp_ok_nodata, gpu.cmdSetScanoutBlob(std.mem.asBytes(&scan), null));

    const view1 = gpu.scanout() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 4), view1.width);
    try testing.expectEqual(@as(u32, 2), view1.height);
    try testing.expectEqualSlices(u8, &.{ 0xCC, 0xBB, 0xAA, 0xDD }, view1.data[0..4]);
    try testing.expectEqualSlices(u8, &.{ 0x33, 0x22, 0x11, 0x44 }, view1.data[28..32]);
    const front1 = gpu.scanout_blob_front;

    // Update pixel and flush: must flip to the alternate double-buffer slot.
    host_backing[16 + 0] = 0xFE;
    const flush = ResourceFlush{
        .header = .{ .type = @backingInt(CmdType.resource_flush) },
        .r = .{ .width = 4, .height = 2 },
        .resource_id = 42,
    };
    try testing.expectEqual(CmdType.resp_ok_nodata, gpu.cmdResourceFlush(std.mem.asBytes(&flush), null));
    try testing.expect(gpu.scanout_blob_front != front1);
    const view2 = gpu.scanout() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u8, 0xFE), view2.data[2]);

    // Unreffing the blob clears the active scanout cleanly.
    const unref = ResourceUnref{
        .header = .{ .type = @backingInt(CmdType.resource_unref) },
        .resource_id = 42,
    };
    try testing.expectEqual(CmdType.resp_ok_nodata, gpu.cmdResourceUnref(std.mem.asBytes(&unref)));
    try testing.expect(gpu.scanout() == null);
}

test "SET_SCANOUT_BLOB gathers BLOB_MEM_GUEST pixels across scattered iovecs" {
    const gpu = try Gpu.init(testing.allocator, false);
    defer gpu.deinit();

    const Mem = struct {
        var ram: [256]u8 = @splat(0);
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr < 0x1000) return null;
            const off: usize = @intCast(addr - 0x1000);
            if (off + len > ram.len) return null;
            return ram[off..][0..len];
        }
    };
    @memset(&Mem.ram, 0);
    // Split 4x2 BGRA (32 bytes) across two scattered 16-byte chunks.
    Mem.ram[0..4].* = .{ 0x10, 0x20, 0x30, 0xFF };
    Mem.ram[64 + 12 .. 64 + 16].* = .{ 0x70, 0x80, 0x90, 0xFF };
    gpu.setGuestMemory(Mem.get);

    const create = ResourceCreateBlob{
        .header = .{ .type = @backingInt(CmdType.resource_create_blob) },
        .resource_id = 55,
        .blob_mem = venus.BLOB_MEM_GUEST,
        .blob_flags = 0,
        .nr_entries = 2,
        .blob_id = 0,
        .size = 32,
    };
    const entries = [_]MemEntry{
        .{ .addr = 0x1000, .length = 16 },
        .{ .addr = 0x1040, .length = 16 },
    };
    var req_buf: [@sizeOf(ResourceCreateBlob) + 2 * @sizeOf(MemEntry)]u8 = undefined;
    @memcpy(req_buf[0..@sizeOf(ResourceCreateBlob)], std.mem.asBytes(&create));
    @memcpy(req_buf[@sizeOf(ResourceCreateBlob)..], std.mem.asBytes(&entries));
    const empty_chain = ring.Chain{};
    try testing.expectEqual(
        CmdType.resp_ok_nodata,
        gpu.cmdResourceCreateBlob(create.header, &req_buf, &empty_chain, gpu.guest_memory.?),
    );

    const scan = SetScanoutBlob{
        .header = .{ .type = @backingInt(CmdType.set_scanout_blob) },
        .r = .{ .x = 0, .y = 0, .width = 4, .height = 2 },
        .scanout_id = 0,
        .resource_id = 55,
        .width = 4,
        .height = 2,
        .format = 1, // B8G8R8A8_UNORM
        .strides = .{ 16, 0, 0, 0 },
        .offsets = .{ 0, 0, 0, 0 },
    };
    try testing.expectEqual(CmdType.resp_ok_nodata, gpu.cmdSetScanoutBlob(std.mem.asBytes(&scan), gpu.guest_memory));

    const view = gpu.scanout() orelse return error.TestUnexpectedResult;
    try testing.expectEqualSlices(u8, &.{ 0x10, 0x20, 0x30, 0xFF }, view.data[0..4]);
    try testing.expectEqualSlices(u8, &.{ 0x70, 0x80, 0x90, 0xFF }, view.data[28..32]);
}

test "async Venus fence retirement completes used ring entries and signals IRQ" {
    const gpu = try Gpu.init(testing.allocator, false);
    defer gpu.deinit();

    const Harness = struct {
        var mem: [4096]u8 = @splat(0);
        var irq_count: usize = 0;

        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr < 0x1000) return null;
            const off: usize = @intCast(addr - 0x1000);
            if (off + len > mem.len) return null;
            return mem[off..][0..len];
        }

        fn onIrq(level: bool, _: ?*anyopaque) void {
            if (level) irq_count += 1;
        }
    };
    @memset(&Harness.mem, 0);
    Harness.irq_count = 0;
    gpu.setGuestMemory(Harness.get);
    gpu.setIrqCallback(mmio.Irq.initRaw(Harness.onIrq, null));

    // Configure controlq ring in guest RAM: desc@0x1000, avail@0x1400, used@0x1800.
    gpu.transport.queues[0] = .{
        .num = 8,
        .ready = true,
        .desc_addr = 0x1000,
        .driver_addr = 0x1400,
        .device_addr = 0x1800,
    };

    // Enqueue two per-context fences on (ctx=3, ring=1) and one on (ctx=3, ring=2).
    try gpu.pending_fences.append(gpu.alloc, .{
        .head = 0,
        .written = 24,
        .fence_id = 10,
        .ctx_id = 3,
        .ring_idx = 1,
        .per_context = true,
    });
    try gpu.pending_fences.append(gpu.alloc, .{
        .head = 1,
        .written = 24,
        .fence_id = 11,
        .ctx_id = 3,
        .ring_idx = 1,
        .per_context = true,
    });
    try gpu.pending_fences.append(gpu.alloc, .{
        .head = 2,
        .written = 24,
        .fence_id = 1,
        .ctx_id = 3,
        .ring_idx = 2,
        .per_context = true,
    });

    // Retiring fence 11 on (ctx=3, ring=1) must retire both 10 and 11 in order
    // while leaving ring=2 pending, and must assert the used-buffer IRQ.
    Gpu.onVenusFenceEvent(gpu, .{
        .ctx_id = 3,
        .ring_idx = 1,
        .fence_id = 11,
        .per_context = true,
    });
    gpu.pollFences();

    try testing.expectEqual(@as(usize, 1), gpu.pending_fences.items.len);
    try testing.expectEqual(@as(u32, 2), gpu.pending_fences.items[0].ring_idx);
    try testing.expectEqual(@as(usize, 1), Harness.irq_count);

    // Check used ring idx == 2 and heads 0, 1 written.
    const used_idx = std.mem.readInt(u16, Harness.mem[0x802..0x804], .little);
    try testing.expectEqual(@as(u16, 2), used_idx);
    const id0 = std.mem.readInt(u32, Harness.mem[0x804..0x808], .little);
    const id1 = std.mem.readInt(u32, Harness.mem[0x80C..0x810], .little);
    try testing.expectEqual(@as(u32, 0), id0);
    try testing.expectEqual(@as(u32, 1), id1);
}

test "BackingEntries coalesces physically contiguous pages inline without heap allocation" {
    var backing: BackingEntries = .empty;
    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    defer backing.deinit(counted.allocator());

    // Four contiguous 4 KiB pages should collapse into a single inline extent.
    const contiguous = [_]MemEntry{
        .{ .addr = 0x10000, .length = 4096 },
        .{ .addr = 0x11000, .length = 4096 },
        .{ .addr = 0x12000, .length = 4096 },
        .{ .addr = 0x13000, .length = 4096 },
    };
    try backing.replace(counted.allocator(), std.mem.asBytes(&contiguous), contiguous.len);
    try testing.expectEqual(@as(usize, 0), counted.allocations);
    try testing.expectEqual(@as(usize, 1), backing.items().len);
    try testing.expectEqual(@as(u64, 0x10000), backing.items()[0].addr);
    try testing.expectEqual(@as(u32, 16384), backing.items()[0].length);
}
