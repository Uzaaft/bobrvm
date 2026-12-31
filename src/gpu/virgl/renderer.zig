//! Virgl → Metal execution backend.
//!
//! The decoder/context layer parses the guest Gallium command stream and
//! tracks state; this module is where those commands actually hit the GPU.
//! It owns the MTLDevice/queue and the Metal-side backing for each guest
//! render-target resource, and executes the terminal operations (clear,
//! and later draw) by encoding real Metal command buffers.
//!
//! Milestone 1 (this file): resource-backed render targets + `clear`,
//! validated end-to-end against a real Metal device by reading the pixels
//! back. No guest required — the translator is driven directly by tests.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const metal = @import("../metal.zig");
const proto = @import("protocol.zig");
const tgsi = @import("tgsi.zig");
const iosurface = @import("../iosurface.zig");

const NSUInteger = metal.NSUInteger;

pub const ResourceHandle = u32;

/// A guest render-target resource backed by an MTLTexture.
pub const Target = struct {
    tex: metal.Texture,
    /// Optional swizzled texture view for sampling formats (A8/L8/L8A8/BGRX8)
    /// that differ from the underlying Metal storage format.
    sample_view: ?metal.Texture = null,
    width: u32,
    height: u32,
    format: metal.MTLPixelFormat,
    /// IOSurface the texture is rendered into, when this target is presentable
    /// (BGRA8). Lets the display renderer wrap its own texture over the same
    /// pixels and blit them straight to screen — no readback, no re-upload.
    surface: ?iosurface.IOSurface = null,
    /// Highest command-buffer generation that read or wrote this target.
    last_use_gen: u64 = 0,
    /// Highest command-buffer generation that rendered/cleared into this target.
    last_write_gen: u64 = 0,
};

/// A guest buffer resource backed by a shared-storage MTLBuffer plus its
/// highest in-flight command-buffer generation for CPU/GPU hazard tracking.
pub const BufferEntry = struct {
    buf: metal.Buffer,
    last_use_gen: u64 = 0,
};

/// Compiled Metal shader library + entry function cached across pipeline builds.
pub const CompiledShader = struct {
    lib: metal.Library,
    func: metal.Function,

    pub fn release(self: CompiledShader) void {
        self.func.release();
        self.lib.release();
    }
};

/// Optional per-draw state for the pipeline draw paths.
/// Metal buffer index for virgl vertex-buffer slot `slot`.
///
/// The translated MSL reserves buffer(1) for the default uniform block and
/// buffer(1+dim) for named UBOs (dim < 16), so vertex data lives above that
/// range. Both pipeline creation and the draw-time bind go through here so
/// they can never disagree.
pub const VERTEX_BUFFER_BASE: u32 = 17;
pub const MAX_METAL_BUFFER_INDEX: u32 = 30;
pub const MAX_VERTEX_BUFFER_SLOTS: u32 = MAX_METAL_BUFFER_INDEX - VERTEX_BUFFER_BASE + 1;

pub fn vertexBufferIndex(slot: u32) u32 {
    return VERTEX_BUFFER_BASE + slot;
}

pub const DrawOpts = struct {
    vs_consts: []const u8 = &.{},
    fs_consts: []const u8 = &.{},
    frag_tex: ?ResourceHandle = null,
    /// Depth resource to attach (loadAction=load) with this draw.
    depth: ?ResourceHandle = null,
    /// Depth test/write state; null = no depth testing.
    dss: ?metal.DepthStencilState = null,
    /// Additional color render targets (MRT) beyond the primary at slot 0;
    /// bound at color attachments 1..N. Empty for the common single-target
    /// case (in which the pass is byte-identical to before MRT).
    extra_color: []const ResourceHandle = &.{},
    /// Instance count (instanced draw); 1 = ordinary draw.
    instance_count: u32 = 1,
    /// Named UBO bindings (GL 3.1). Each binds a guest buffer resource at
    /// Metal buffer(1+index) for its stage, matching the translator's
    /// `constant float4* cN [[buffer(1+N)]]`.
    ubos: []const UboBind = &.{},
    /// First vertex of the draw (virgl draw_vbo `start`). A compositor packs
    /// many quads into one vertex buffer and draws ranges out of it, so
    /// dropping this renders the wrong vertices — stray wedges.
    vertex_start: u32 = 0,
    /// Stride of vertex-buffer slot 0, used to bias the buffer when a draw
    /// starts partway in (the fan path indexes from the biased base).
    vertex_stride: u32 = 0,
    /// Scissor rect in Metal (top-left origin) pixels. Compositors clip each
    /// draw to the damaged region this way; ignoring it lets a full-surface
    /// quad smear across the whole screen.
    scissor: ?metal.MTLScissorRect = null,
    /// Every vertex-buffer slot the pipeline's attributes read from. The
    /// primary slot is bound by the draw call itself; these cover the rest
    /// (a compositor's per-quad data lives in a second slot).
    vertex_buffers: []const VertexBufferBind = &.{},
};

/// A guest vertex buffer bound to a virgl vertex-buffer slot for a draw.
pub const VertexBufferBind = struct {
    slot: u32,
    handle: ResourceHandle,
    offset: u32,
    stride: u32 = 0,
};

/// A single named-UBO binding for a draw.
pub const UboBind = struct {
    /// 0 = vertex stage, 1 = fragment stage (Gallium PIPE_SHADER order).
    stage: u8,
    /// UBO dim N (>=1); bound at Metal buffer(1+N).
    index: u8,
    handle: ResourceHandle,
    offset: u32,
};

/// Resolved Metal blend state for a pipeline's color attachment (raw
/// MTLBlendFactor/MTLBlendOperation/write-mask integers).
pub const BlendDesc = struct {
    enabled: bool,
    rgb_op: metal.NSUInteger,
    alpha_op: metal.NSUInteger,
    src_rgb: metal.NSUInteger,
    dst_rgb: metal.NSUInteger,
    src_alpha: metal.NSUInteger,
    dst_alpha: metal.NSUInteger,
    write_mask: metal.NSUInteger,
};

pub const Error = error{
    NoMetalDevice,
    NoCommandQueue,
    TextureCreateFailed,
    CommandBufferFailed,
    EncoderFailed,
    UnknownTarget,
    ShaderCompileFailed,
    PipelineCreateFailed,
} || Allocator.Error;

/// Passthrough shader: positions come from buffer(0) as clip-space float2,
/// fragments are a solid color from buffer(0). This is the fixed-function
/// stand-in used until the TGSI→MSL compiler lands — it proves the full
/// pipeline (library → functions → PSO → draw → attachment) end to end.
const passthrough_msl: [*:0]const u8 =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\struct VOut { float4 pos [[position]]; };
    \\vertex VOut v_passthrough(uint vid [[vertex_id]],
    \\                          const device float2* verts [[buffer(0)]]) {
    \\    VOut o;
    \\    o.pos = float4(verts[vid], 0.0, 1.0);
    \\    return o;
    \\}
    \\fragment float4 f_solid(constant float4& color [[buffer(0)]]) {
    \\    return color;
    \\}
;

/// Map a virgl/Gallium pixel format to the closest Metal pixel format.
/// Covers the formats a render target realistically uses; unknown formats
/// fall back to BGRA8 so we still produce a usable attachment.
pub fn mapFormat(fmt: proto.Format) metal.MTLPixelFormat {
    return switch (fmt) {
        .b8g8r8a8_unorm, .b8g8r8x8_unorm => .bgra8Unorm,
        .r8g8b8a8_unorm => .rgba8Unorm,
        .r32g32b32a32_float => .rgba16Float, // narrowing; adequate for scanout
        .l8_unorm, .a8_unorm, .r8_unorm => .r8Unorm,
        .l8a8_unorm, .r8g8_unorm => .rg8Unorm,
        else => .bgra8Unorm,
    };
}

fn swizzleForFormat(fmt: proto.Format) ?metal.MTLTextureSwizzleChannels {
    return switch (fmt) {
        .a8_unorm => .{ .red = .zero, .green = .zero, .blue = .zero, .alpha = .red },
        .l8_unorm => .{ .red = .red, .green = .red, .blue = .red, .alpha = .one },
        .l8a8_unorm => .{ .red = .red, .green = .red, .blue = .red, .alpha = .green },
        .b8g8r8x8_unorm => .{ .red = .red, .green = .green, .blue = .blue, .alpha = .one },
        else => null,
    };
}

/// Bytes per pixel for a Metal pixel format we produce here.
fn bytesPerPixel(fmt: metal.MTLPixelFormat) u32 {
    return switch (fmt) {
        .bgra8Unorm, .bgra8Unorm_sRGB, .rgba8Unorm, .rgba8Unorm_sRGB => 4,
        .rgba16Float => 8,
        .r8Unorm => 1,
        .rg8Unorm => 2,
        else => 4,
    };
}

const ActivePassKey = struct {
    cbufs: [8]ResourceHandle = @splat(0),
    nr_cbufs: u8 = 0,
    depth: ?ResourceHandle = null,

    fn init(primary: ResourceHandle, depth: ?ResourceHandle, extra_color: []const ResourceHandle) ActivePassKey {
        var key = ActivePassKey{ .depth = depth };
        key.cbufs[0] = primary;
        const extra_n: usize = @min(extra_color.len, 7);
        for (extra_color[0..extra_n], 0..) |eh, i| {
            key.cbufs[1 + i] = eh;
        }
        key.nr_cbufs = @intCast(1 + extra_n);
        return key;
    }

    fn eql(self: ActivePassKey, other: ActivePassKey) bool {
        if (self.nr_cbufs != other.nr_cbufs or self.depth != other.depth) return false;
        for (0..self.nr_cbufs) |i| {
            if (self.cbufs[i] != other.cbufs[i]) return false;
        }
        return true;
    }

    fn containsColor(self: ActivePassKey, handle: ResourceHandle) bool {
        for (0..self.nr_cbufs) |i| {
            if (self.cbufs[i] == handle) return true;
        }
        return false;
    }
};

const PendingColorClear = struct {
    handle: ResourceHandle,
    color: [4]f32,
};

const PendingDepthClear = struct {
    handle: ResourceHandle,
    depth: f64,
};

/// Cached encoder bindings within the currently open MTLRenderCommandEncoder
/// to skip redundant Metal state changes across consecutive batched draws.
const EncoderState = struct {
    pso: ?metal.id = null,
    dss: ?metal.id = null,
    scissor: ?metal.MTLScissorRect = null,
    frag_tex: ?metal.id = null,
    sampler_bound: bool = false,
    vbuf_ptr: [16]?metal.id = @splat(null),
    vbuf_off: [16]u32 = @splat(0),
    vs_ubo_ptr: [16]?metal.id = @splat(null),
    vs_ubo_off: [16]u32 = @splat(0),
    fs_ubo_ptr: [16]?metal.id = @splat(null),
    fs_ubo_off: [16]u32 = @splat(0),
};

pub const Renderer = struct {
    alloc: Allocator,
    device: metal.Device,
    queue: metal.CommandQueue,
    /// Whether we own the device (created it) vs. borrowing it from Swift.
    owns_device: bool,
    targets: std.AutoHashMap(ResourceHandle, Target),
    /// Cached passthrough pipeline per color-attachment pixel format (the
    /// PSO's color format must match the render target it draws into).
    passthrough: std.AutoHashMap(NSUInteger, metal.RenderPipelineState),
    passthrough_lib: ?metal.Library,
    /// Lazily-created linear-filtering sampler shared by all sampled draws
    /// (per-guest sampler-state translation lands with GL3).
    default_sampler: ?metal.SamplerState = null,
    /// Index buffer that expands a GL triangle FAN into plain triangles.
    /// Metal has no fan primitive, and drawing a fan's vertex list as
    /// `.triangle` groups them (0,1,2)(3,4,5)… instead of (0,1,2)(0,2,3)…,
    /// which turns every rounded rect / focus ring into stray triangles.
    fan_indices: ?metal.Buffer = null,
    /// Number of source fan vertices `fan_indices` can serve.
    fan_index_capacity: u32 = 0,
    /// Guest depth-stencil resources backed by depth32Float textures.
    depth_targets: std.AutoHashMap(ResourceHandle, Target),
    /// Cached MTLDepthStencilStates keyed by (compare func, write mask).
    dss_cache: std.AutoHashMap(u32, metal.DepthStencilState),
    /// Guest buffer resources (vertex/index/constant) backed by MTLBuffers
    /// in shared storage, so guest uploads are a plain memcpy (no copy on
    /// the GPU side — the buffer is read in place by the vertex stage).
    buffers: std.AutoHashMap(ResourceHandle, BufferEntry),

    // -------------------------------------------------------------------------
    // Command-buffer & render-pass batching state
    // -------------------------------------------------------------------------
    /// Monotonic generation of the most recently committed command buffer.
    submitted_gen: u64 = 0,
    /// Highest command-buffer generation known completed on the GPU.
    completed_gen: u64 = 0,
    /// Retained handle to the latest committed command buffer when
    /// `completed_gen < submitted_gen`, waited on lazily upon CPU hazard.
    last_committed_cmd: ?metal.CommandBuffer = null,
    /// Currently recording (uncommitted) command buffer (retained).
    active_cmd: ?metal.CommandBuffer = null,
    /// Currently open render command encoder inside `active_cmd` (retained).
    active_enc: ?metal.RenderCommandEncoder = null,
    /// Attachment signature of `active_enc`.
    active_pass: ActivePassKey = .{},
    /// Minimum width/height across all attachments of `active_pass` for scissor resets.
    active_pass_w: u32 = 0,
    active_pass_h: u32 = 0,
    /// Cached state bound on `active_enc`.
    enc_state: EncoderState = .{},
    /// Coalesced clears waiting to fold into the next render pass's loadAction.
    pending_color_clears: [8]?PendingColorClear = @splat(null),
    pending_depth_clear: ?PendingDepthClear = null,
    /// True while inside `beginBatch()` .. `endBatch()`.
    in_batch: bool = false,
    /// Diagnostics for unit tests & profiling.
    batch_commits: u64 = 0,
    render_passes_opened: u64 = 0,

    /// Create a renderer with the system default Metal device. Works
    /// headlessly (no window), which is exactly what tests and the
    /// WSL-like path need.
    pub fn init(alloc: Allocator) Error!Renderer {
        const device = metal.Device.createSystemDefault() orelse return Error.NoMetalDevice;
        const queue = device.newCommandQueue() orelse return Error.NoCommandQueue;
        return .{
            .alloc = alloc,
            .device = device,
            .queue = queue,
            .owns_device = true,
            .targets = std.AutoHashMap(ResourceHandle, Target).init(alloc),
            .passthrough = std.AutoHashMap(NSUInteger, metal.RenderPipelineState).init(alloc),
            .passthrough_lib = null,
            .buffers = std.AutoHashMap(ResourceHandle, BufferEntry).init(alloc),
            .depth_targets = std.AutoHashMap(ResourceHandle, Target).init(alloc),
            .dss_cache = std.AutoHashMap(u32, metal.DepthStencilState).init(alloc),
        };
    }

    /// Create a renderer borrowing an existing device/queue (e.g. the one
    /// backing the CAMetalLayer handed over by Swift), so on-screen and
    /// off-screen rendering share resources with zero copies.
    pub fn initWithDevice(alloc: Allocator, device: metal.Device, queue: metal.CommandQueue) Renderer {
        return .{
            .alloc = alloc,
            .device = device,
            .queue = queue,
            .owns_device = false,
            .targets = std.AutoHashMap(ResourceHandle, Target).init(alloc),
            .passthrough = std.AutoHashMap(NSUInteger, metal.RenderPipelineState).init(alloc),
            .passthrough_lib = null,
            .buffers = std.AutoHashMap(ResourceHandle, BufferEntry).init(alloc),
            .depth_targets = std.AutoHashMap(ResourceHandle, Target).init(alloc),
            .dss_cache = std.AutoHashMap(u32, metal.DepthStencilState).init(alloc),
        };
    }

    pub fn deinit(self: *Renderer) void {
        self.waitIdle();
        if (self.fan_indices) |b| b.release();
        if (self.default_sampler) |s| s.release();
        var it = self.targets.valueIterator();
        while (it.next()) |t| {
            if (t.sample_view) |view| view.release();
            t.tex.release();
            if (t.surface) |s| s.release();
        }
        self.targets.deinit();
        var pit = self.passthrough.valueIterator();
        while (pit.next()) |p| p.release();
        self.passthrough.deinit();
        if (self.passthrough_lib) |lib| lib.release();
        var bit = self.buffers.valueIterator();
        while (bit.next()) |b| b.buf.release();
        self.buffers.deinit();
        var dit = self.depth_targets.valueIterator();
        while (dit.next()) |t| t.tex.release();
        self.depth_targets.deinit();
        var sit = self.dss_cache.valueIterator();
        while (sit.next()) |s| s.release();
        self.dss_cache.deinit();
    }

    // =========================================================================
    // Batching & synchronization
    // =========================================================================

    /// Generation assigned to operations encoded into the current (uncommitted)
    /// command buffer.
    inline fn currentBatchGen(self: *const Renderer) u64 {
        return self.submitted_gen + 1;
    }

    /// Begin a batched command submission (e.g. one virgl `submit_3d`).
    /// Clears and draws are coalesced into a single command buffer and minimal
    /// render passes, committed asynchronously on `endBatch()`.
    pub fn beginBatch(self: *Renderer) void {
        self.in_batch = true;
    }

    /// Finish a batched submission: materialize any remaining unconsumed
    /// clears, close the active render pass, and commit asynchronously without
    /// blocking the vCPU in `waitUntilCompleted()`.
    pub fn endBatch(self: *Renderer) void {
        self.flush();
        self.in_batch = false;
    }

    /// Flush all pending clears and active encoder into the command queue
    /// asynchronously (no CPU wait).
    pub fn flush(self: *Renderer) void {
        self.flushPendingClears() catch {};
        self.endActivePass();
        self.commitActive();
    }

    /// Ensure all GPU work up through `gen` has completed on the GPU.
    pub fn waitForGen(self: *Renderer, gen: u64) void {
        if (gen == 0 or gen <= self.completed_gen) return;
        if (self.active_cmd != null or self.hasAnyPendingClear()) {
            self.flush();
        }
        if (self.last_committed_cmd) |cmd| {
            cmd.waitUntilCompleted();
            cmd.release();
            self.last_committed_cmd = null;
            self.completed_gen = self.submitted_gen;
        } else {
            self.completed_gen = self.submitted_gen;
        }
    }

    /// Flush all queued work and wait until the GPU is completely idle.
    pub fn waitIdle(self: *Renderer) void {
        self.flush();
        if (self.last_committed_cmd) |cmd| {
            cmd.waitUntilCompleted();
            cmd.release();
            self.last_committed_cmd = null;
        }
        self.completed_gen = self.submitted_gen;
    }

    fn ensureActiveCmd(self: *Renderer) Error!metal.CommandBuffer {
        if (self.active_cmd) |cmd| return cmd;
        const cmd = self.queue.commandBuffer() orelse return Error.CommandBufferFailed;
        cmd.retain();
        self.active_cmd = cmd;
        return cmd;
    }

    fn endActivePass(self: *Renderer) void {
        if (self.active_enc) |enc| {
            enc.endEncoding();
            enc.release();
            self.active_enc = null;
            self.active_pass = .{};
            self.active_pass_w = 0;
            self.active_pass_h = 0;
            self.enc_state = .{};
        }
    }

    fn commitActive(self: *Renderer) void {
        const cmd = self.active_cmd orelse return;
        self.active_cmd = null;
        if (self.last_committed_cmd) |prev| prev.release();
        cmd.commit();
        self.submitted_gen += 1;
        self.batch_commits += 1;
        self.last_committed_cmd = cmd;
    }

    fn commitAndWait(self: *Renderer) void {
        self.flush();
        self.waitIdle();
    }

    fn hasAnyPendingClear(self: *const Renderer) bool {
        if (self.pending_depth_clear != null) return true;
        for (self.pending_color_clears) |slot| {
            if (slot != null) return true;
        }
        return false;
    }

    fn hasPendingColorClear(self: *const Renderer, handle: ResourceHandle) bool {
        for (self.pending_color_clears) |slot| {
            if (slot) |c| if (c.handle == handle) return true;
        }
        return false;
    }

    fn hasPendingClearForPass(self: *const Renderer, key: ActivePassKey) bool {
        for (self.pending_color_clears) |slot| {
            if (slot) |c| if (key.containsColor(c.handle)) return true;
        }
        if (self.pending_depth_clear) |dc| {
            if (key.depth != null and key.depth.? == dc.handle) return true;
        }
        return false;
    }

    fn peekPendingColorClear(self: *const Renderer, handle: ResourceHandle) ?[4]f32 {
        for (self.pending_color_clears) |slot| {
            if (slot) |c| {
                if (c.handle == handle) return c.color;
            }
        }
        return null;
    }

    fn takePendingColorClear(self: *Renderer, handle: ResourceHandle) ?[4]f32 {
        for (&self.pending_color_clears) |*slot| {
            if (slot.*) |c| {
                if (c.handle == handle) {
                    slot.* = null;
                    return c.color;
                }
            }
        }
        return null;
    }

    fn peekPendingDepthClear(self: *const Renderer, handle: ResourceHandle) ?f64 {
        if (self.pending_depth_clear) |dc| {
            if (dc.handle == handle) return dc.depth;
        }
        return null;
    }

    fn takePendingDepthClear(self: *Renderer, handle: ResourceHandle) ?f64 {
        if (self.pending_depth_clear) |dc| {
            if (dc.handle == handle) {
                self.pending_depth_clear = null;
                return dc.depth;
            }
        }
        return null;
    }

    fn dropPendingClearsForHandle(self: *Renderer, handle: ResourceHandle) void {
        for (&self.pending_color_clears) |*slot| {
            if (slot.*) |c| if (c.handle == handle) {
                slot.* = null;
            };
        }
        if (self.pending_depth_clear) |dc| {
            if (dc.handle == handle) self.pending_depth_clear = null;
        }
    }

    /// Encode any unconsumed pending clears into the active command buffer.
    fn flushPendingClears(self: *Renderer) Error!void {
        if (!self.hasAnyPendingClear()) return;
        self.endActivePass();

        const pool = metal.autoreleasePoolPush();
        defer metal.autoreleasePoolPop(pool);

        const cmd = try self.ensureActiveCmd();
        const gen = self.currentBatchGen();

        // Collect all pending color clears into one pass when dimensions match
        // (or individual passes if mismatched).
        var primary_w: u32 = 0;
        var primary_h: u32 = 0;
        var color_count: usize = 0;
        var pass_desc: ?metal.RenderPassDescriptor = null;

        for (&self.pending_color_clears) |*slot| {
            const c = slot.* orelse continue;
            const target = self.targets.getPtr(c.handle) orelse {
                slot.* = null;
                continue;
            };
            // Metal requires all attachments in one render pass to have the
            // same dimensions; flush accumulated pass if dimensions differ.
            if (pass_desc != null and (target.width != primary_w or target.height != primary_h)) {
                const enc = cmd.renderCommandEncoderWithDescriptor(pass_desc.?) orelse return Error.EncoderFailed;
                enc.endEncoding();
                self.render_passes_opened += 1;
                pass_desc = null;
                color_count = 0;
            }
            if (pass_desc == null) {
                pass_desc = metal.RenderPassDescriptor.create() orelse return Error.EncoderFailed;
                primary_w = target.width;
                primary_h = target.height;
                color_count = 0;
            }
            const attachments = pass_desc.?.colorAttachments() orelse return Error.EncoderFailed;
            const att = attachments.objectAtIndex(color_count) orelse return Error.EncoderFailed;
            att.setTexture(target.tex.ptr);
            att.setLoadAction(.clear);
            att.setStoreAction(.store);
            att.setClearColor(.{
                .red = c.color[0],
                .green = c.color[1],
                .blue = c.color[2],
                .alpha = c.color[3],
            });
            target.last_use_gen = gen;
            target.last_write_gen = gen;
            color_count += 1;
            slot.* = null;
        }

        if (self.pending_depth_clear) |dc| {
            self.pending_depth_clear = null;
            if (self.depth_targets.getPtr(dc.handle)) |dt| {
                // Attach to the open color clear pass if dimensions match.
                if (pass_desc != null and (dt.width != primary_w or dt.height != primary_h)) {
                    const enc = cmd.renderCommandEncoderWithDescriptor(pass_desc.?) orelse return Error.EncoderFailed;
                    enc.endEncoding();
                    self.render_passes_opened += 1;
                    pass_desc = null;
                }
                if (pass_desc == null) {
                    pass_desc = metal.RenderPassDescriptor.create() orelse return Error.EncoderFailed;
                }
                const datt = pass_desc.?.depthAttachment() orelse return Error.EncoderFailed;
                datt.setTexture(dt.tex.ptr);
                datt.setLoadAction(.clear);
                datt.setStoreAction(.store);
                datt.setClearDepth(dc.depth);
                dt.last_use_gen = gen;
                dt.last_write_gen = gen;
            }
        }

        if (pass_desc) |pd| {
            const enc = cmd.renderCommandEncoderWithDescriptor(pd) orelse return Error.EncoderFailed;
            enc.endEncoding();
            self.render_passes_opened += 1;
        }
    }

    /// Flush only pending clears whose handle is NOT part of `key` so clears
    /// targeting other attachments execute in command order before `key` opens.
    fn flushUnrelatedClears(self: *Renderer, key: ActivePassKey) Error!void {
        var has_unrelated = false;
        for (self.pending_color_clears) |slot| {
            if (slot) |c| {
                if (!key.containsColor(c.handle)) {
                    has_unrelated = true;
                    break;
                }
            }
        }
        if (!has_unrelated) {
            if (self.pending_depth_clear) |dc| {
                if (key.depth == null or key.depth.? != dc.handle) has_unrelated = true;
            }
        }
        if (!has_unrelated) return;

        // Save the clears belonging to `key`, flush the rest, then restore.
        var saved_colors: [8]?PendingColorClear = @splat(null);
        for (&self.pending_color_clears, 0..) |*slot, i| {
            if (slot.*) |c| {
                if (key.containsColor(c.handle)) {
                    saved_colors[i] = c;
                    slot.* = null;
                }
            }
        }
        var saved_depth: ?PendingDepthClear = null;
        if (self.pending_depth_clear) |dc| {
            if (key.depth != null and key.depth.? == dc.handle) {
                saved_depth = dc;
                self.pending_depth_clear = null;
            }
        }

        errdefer {
            for (saved_colors, 0..) |sc, i| {
                if (sc != null and self.pending_color_clears[i] == null) {
                    self.pending_color_clears[i] = sc;
                }
            }
            if (saved_depth != null and self.pending_depth_clear == null) {
                self.pending_depth_clear = saved_depth;
            }
        }

        try self.flushPendingClears();
        self.pending_color_clears = saved_colors;
        self.pending_depth_clear = saved_depth;
    }

    /// Release GPU backing (textures, IOSurfaces, depth targets, buffers) for a
    /// destroyed guest resource, waiting first if referenced by in-flight work.
    pub fn destroyResource(self: *Renderer, handle: ResourceHandle) void {
        self.dropPendingClearsForHandle(handle);

        if (self.active_enc != null) {
            const pass_uses_rt = self.active_pass.containsColor(handle) or
                (self.active_pass.depth != null and self.active_pass.depth.? == handle);
            const pass_uses_tex = if (self.targets.get(handle)) |t|
                self.enc_state.frag_tex == t.tex.ptr
            else
                false;
            if (pass_uses_rt or pass_uses_tex) self.endActivePass();
        }

        if (self.targets.fetchRemove(handle)) |old| {
            if (old.value.last_use_gen > self.completed_gen) {
                self.waitForGen(old.value.last_use_gen);
            }
            if (old.value.sample_view) |view| view.release();
            old.value.tex.release();
            if (old.value.surface) |s| s.release();
        }
        if (self.depth_targets.fetchRemove(handle)) |old| {
            if (old.value.last_use_gen > self.completed_gen) {
                self.waitForGen(old.value.last_use_gen);
            }
            old.value.tex.release();
        }
        if (self.buffers.fetchRemove(handle)) |old| {
            if (old.value.last_use_gen > self.completed_gen) {
                self.waitForGen(old.value.last_use_gen);
            }
            old.value.buf.release();
        }
    }

    /// Back a guest render-target resource with an MTLTexture. Idempotent
    /// per handle: re-creating replaces (and releases) the old texture.
    pub fn createRenderTarget(
        self: *Renderer,
        handle: ResourceHandle,
        format: proto.Format,
        width: u32,
        height: u32,
    ) Error!void {
        if (width == 0 or height == 0) return Error.TextureCreateFailed;
        const pool = metal.autoreleasePoolPush();
        defer metal.autoreleasePoolPop(pool);

        const mtl_fmt = mapFormat(format);
        const usage = metal.MTLTextureUsage.render_target |
            metal.MTLTextureUsage.shader_read |
            metal.MTLTextureUsage.pixel_format_view;

        // For a presentable (BGRA8) target, render into a 16-byte-aligned
        // IOSurface (works for arbitrary widths including width % 4 != 0) so
        // the display renderer can wrap it and present without a readback.
        var surface: ?iosurface.IOSurface = null;
        var tex: ?metal.Texture = null;
        if (mtl_fmt == .bgra8Unorm) {
            if (iosurface.IOSurface.createBGRAPadded(width, height)) |surf| {
                if (self.device.newTextureFromIOSurface(mtl_fmt, width, height, surf.ref, usage)) |t| {
                    surface = surf;
                    tex = t;
                } else {
                    surf.release();
                }
            }
        }
        const final_tex = tex orelse (self.device.newTexture2D(mtl_fmt, width, height, usage, .shared) orelse
            return Error.TextureCreateFailed);
        const sample_view = if (swizzleForFormat(format)) |swizzle|
            final_tex.newSwizzledView(mtl_fmt, swizzle)
        else
            null;
        errdefer {
            if (sample_view) |view| view.release();
            final_tex.release();
            if (surface) |s| s.release();
        }

        self.destroyResource(handle);
        try self.targets.put(handle, .{
            .tex = final_tex,
            .sample_view = sample_view,
            .width = width,
            .height = height,
            .format = mtl_fmt,
            .surface = surface,
        });
    }

    /// The IOSurfaceRef a target renders into, if it is presentable (BGRA8) and
    /// IOSurface-backed. Waits once if GPU rendering into this target is still
    /// in flight so `FrameRenderer` (on Swift's separate queue) sees completed
    /// pixels.
    pub fn targetSurfaceRef(self: *Renderer, handle: ResourceHandle) ?*anyopaque {
        const target = self.targets.get(handle) orelse return null;
        const surf = target.surface orelse return null;
        if (target.last_write_gen > self.completed_gen or self.hasPendingColorClear(handle)) {
            self.waitForGen(@max(target.last_write_gen, self.currentBatchGen()));
        }
        return surf.ref;
    }

    pub fn getTarget(self: *Renderer, handle: ResourceHandle) ?Target {
        return self.targets.get(handle);
    }

    /// Execute a clear against a render-target resource. Inside a batch, the
    /// clear is coalesced into the next render pass's `loadAction = .clear`
    /// (avoiding a standalone pass and TBDR tile reload). Outside a batch,
    /// commits and waits immediately for standalone callers.
    pub fn clearTarget(self: *Renderer, handle: ResourceHandle, color: [4]f32) Error!void {
        const target = self.targets.getPtr(handle) orelse return Error.UnknownTarget;

        if (!self.in_batch) {
            const pool = metal.autoreleasePoolPush();
            defer metal.autoreleasePoolPop(pool);
            self.waitIdle();

            const pass = metal.RenderPassDescriptor.create() orelse return Error.EncoderFailed;
            const attachments = pass.colorAttachments() orelse return Error.EncoderFailed;
            const att = attachments.objectAtIndex(0) orelse return Error.EncoderFailed;
            att.setTexture(target.tex.ptr);
            att.setLoadAction(.clear);
            att.setStoreAction(.store);
            att.setClearColor(.{
                .red = color[0],
                .green = color[1],
                .blue = color[2],
                .alpha = color[3],
            });

            const cmd = self.queue.commandBuffer() orelse return Error.CommandBufferFailed;
            const enc = cmd.renderCommandEncoderWithDescriptor(pass) orelse return Error.EncoderFailed;
            enc.endEncoding();
            cmd.commit();
            cmd.waitUntilCompleted();
            self.submitted_gen += 1;
            self.completed_gen = self.submitted_gen;
            self.batch_commits += 1;
            self.render_passes_opened += 1;
            target.last_use_gen = self.completed_gen;
            target.last_write_gen = self.completed_gen;
            return;
        }

        if (self.active_enc != null and self.active_pass.containsColor(handle)) {
            self.endActivePass();
        }
        const gen = self.currentBatchGen();
        target.last_use_gen = gen;
        target.last_write_gen = gen;

        // Overwrite an existing pending clear for the same handle, or claim an
        // empty slot; flush if all 8 slots hold other handles.
        var empty_idx: ?usize = null;
        for (&self.pending_color_clears, 0..) |*slot, i| {
            if (slot.*) |*existing| {
                if (existing.handle == handle) {
                    existing.color = color;
                    return;
                }
            } else if (empty_idx == null) {
                empty_idx = i;
            }
        }
        if (empty_idx) |idx| {
            self.pending_color_clears[idx] = .{ .handle = handle, .color = color };
            return;
        }
        try self.flushPendingClears();
        self.pending_color_clears[0] = .{ .handle = handle, .color = color };
    }

    /// Get (compiling+caching on first use) the passthrough pipeline whose
    /// color attachment matches `format`.
    fn passthroughPipeline(self: *Renderer, format: metal.MTLPixelFormat) Error!metal.RenderPipelineState {
        const key: NSUInteger = @backingInt(format);
        if (self.passthrough.get(key)) |pso| return pso;

        const pool = metal.autoreleasePoolPush();
        defer metal.autoreleasePoolPop(pool);

        if (self.passthrough_lib == null) {
            self.passthrough_lib = self.device.newLibraryWithSource(passthrough_msl) orelse
                return Error.ShaderCompileFailed;
        }
        const lib = self.passthrough_lib.?;
        const vfn = lib.newFunction("v_passthrough") orelse return Error.ShaderCompileFailed;
        defer vfn.release();
        const ffn = lib.newFunction("f_solid") orelse return Error.ShaderCompileFailed;
        defer ffn.release();

        const desc = metal.RenderPipelineDescriptor.create() orelse return Error.PipelineCreateFailed;
        defer desc.release();
        desc.setVertexFunction(vfn);
        desc.setFragmentFunction(ffn);
        desc.setColorFormat0(format);

        const pso = self.device.newRenderPipelineState(desc) orelse return Error.PipelineCreateFailed;
        errdefer pso.release();
        try self.passthrough.put(key, pso);
        return pso;
    }

    /// Clear a target and draw solid-colored triangles from clip-space
    /// vertices in one render pass.
    pub fn clearAndDraw(
        self: *Renderer,
        handle: ResourceHandle,
        clear_color: [4]f32,
        verts: []const [2]f32,
        tri_color: [4]f32,
    ) Error!void {
        const pool = metal.autoreleasePoolPush();
        defer metal.autoreleasePoolPop(pool);
        self.waitIdle();

        const target = self.targets.getPtr(handle) orelse return Error.UnknownTarget;
        const pso = try self.passthroughPipeline(target.format);

        const pass = metal.RenderPassDescriptor.create() orelse return Error.EncoderFailed;
        const attachments = pass.colorAttachments() orelse return Error.EncoderFailed;
        const att = attachments.objectAtIndex(0) orelse return Error.EncoderFailed;
        att.setTexture(target.tex.ptr);
        att.setLoadAction(.clear);
        att.setStoreAction(.store);
        att.setClearColor(.{
            .red = clear_color[0],
            .green = clear_color[1],
            .blue = clear_color[2],
            .alpha = clear_color[3],
        });

        const cmd = self.queue.commandBuffer() orelse return Error.CommandBufferFailed;
        const enc = cmd.renderCommandEncoderWithDescriptor(pass) orelse return Error.EncoderFailed;
        enc.setRenderPipelineState(pso.ptr);

        const vbytes: [*]const u8 = @ptrCast(verts.ptr);
        enc.setVertexBytes(vbytes, verts.len * @sizeOf([2]f32), 0);
        var color = tri_color;
        enc.setFragmentBytes(@ptrCast(&color), @sizeOf([4]f32), 0);
        enc.drawPrimitives(.triangle, 0, verts.len);

        enc.endEncoding();
        cmd.commit();
        cmd.waitUntilCompleted();
        self.submitted_gen += 1;
        self.completed_gen = self.submitted_gen;
        target.last_use_gen = self.completed_gen;
        target.last_write_gen = self.completed_gen;
    }

    // =========================================================================
    // Buffer & depth resources (vertex / index / constant / depth)
    // =========================================================================

    /// Back a guest depth-stencil resource with a depth32Float texture.
    pub fn createDepthTarget(self: *Renderer, handle: ResourceHandle, width: u32, height: u32) Error!void {
        if (width == 0 or height == 0) return Error.TextureCreateFailed;
        const pool = metal.autoreleasePoolPush();
        defer metal.autoreleasePoolPop(pool);
        const tex = self.device.newTexture2D(.depth32Float, width, height, metal.MTLTextureUsage.render_target, .private) orelse
            return Error.TextureCreateFailed;
        errdefer tex.release();
        self.destroyResource(handle);
        try self.depth_targets.put(handle, .{ .tex = tex, .width = width, .height = height, .format = .depth32Float });
    }

    /// Clear a depth target to `depth`. Coalesced inside a batch.
    pub fn clearDepthTarget(self: *Renderer, handle: ResourceHandle, depth: f64) Error!void {
        const target = self.depth_targets.getPtr(handle) orelse return Error.UnknownTarget;

        if (!self.in_batch) {
            const pool = metal.autoreleasePoolPush();
            defer metal.autoreleasePoolPop(pool);
            self.waitIdle();

            const pass = metal.RenderPassDescriptor.create() orelse return Error.EncoderFailed;
            const att = pass.depthAttachment() orelse return Error.EncoderFailed;
            att.setTexture(target.tex.ptr);
            att.setLoadAction(.clear);
            att.setStoreAction(.store);
            att.setClearDepth(depth);
            const cmd = self.queue.commandBuffer() orelse return Error.CommandBufferFailed;
            const enc = cmd.renderCommandEncoderWithDescriptor(pass) orelse return Error.EncoderFailed;
            enc.endEncoding();
            cmd.commit();
            cmd.waitUntilCompleted();
            self.submitted_gen += 1;
            self.completed_gen = self.submitted_gen;
            self.batch_commits += 1;
            self.render_passes_opened += 1;
            target.last_use_gen = self.completed_gen;
            target.last_write_gen = self.completed_gen;
            return;
        }

        if (self.active_enc != null and self.active_pass.depth != null and self.active_pass.depth.? == handle) {
            self.endActivePass();
        }
        if (self.pending_depth_clear) |dc| {
            if (dc.handle != handle) try self.flushPendingClears();
        }
        const gen = self.currentBatchGen();
        target.last_use_gen = gen;
        target.last_write_gen = gen;
        self.pending_depth_clear = .{ .handle = handle, .depth = depth };
    }

    /// Cached depth-stencil state for (compare func, write enable).
    pub fn ensureDss(self: *Renderer, func: metal.MTLCompareFunction, write: bool) ?metal.DepthStencilState {
        const key: u32 = (@as(u32, @intCast(@backingInt(func))) << 1) | @intFromBool(write);
        if (self.dss_cache.get(key)) |s| return s;
        const desc = metal.DepthStencilDescriptor.create() orelse return null;
        defer desc.release();
        desc.setDepthCompareFunction(func);
        desc.setDepthWriteEnabled(write);
        const dss = self.device.newDepthStencilState(desc) orelse return null;
        self.dss_cache.put(key, dss) catch {
            dss.release();
            return null;
        };
        return self.dss_cache.get(key);
    }

    /// Create a texture a fragment shader can sample (guest texture
    /// resources with the sampler_view bind). Shared storage so uploads
    /// are plain replaceRegion copies.
    pub fn createSamplerTexture(
        self: *Renderer,
        handle: ResourceHandle,
        format: proto.Format,
        width: u32,
        height: u32,
    ) Error!void {
        if (width == 0 or height == 0) return Error.TextureCreateFailed;
        const pool = metal.autoreleasePoolPush();
        defer metal.autoreleasePoolPop(pool);
        const px = mapFormat(format);
        const tex = self.device.newTexture2DWithSwizzle(
            px,
            width,
            height,
            metal.MTLTextureUsage.shader_read,
            .shared,
            swizzleForFormat(format),
        ) orelse
            return Error.TextureCreateFailed;
        errdefer tex.release();
        self.destroyResource(handle);
        try self.targets.put(handle, .{ .tex = tex, .width = width, .height = height, .format = px });
    }

    /// Upload pixel data into a sampler texture (bytes are the full
    /// mip-0 rect at the given stride).
    pub fn uploadTexture(self: *Renderer, handle: ResourceHandle, data: []const u8, bytes_per_row: u32) bool {
        const target = self.targets.get(handle) orelse return false;
        return self.uploadTextureRegion(handle, 0, 0, target.width, target.height, data, bytes_per_row);
    }

    /// Upload a sub-rect of a sampler texture (guest transfer_to_host_3d).
    /// Synchronizes only if this texture is referenced by in-flight GPU work.
    pub fn uploadTextureRegion(
        self: *Renderer,
        handle: ResourceHandle,
        x: u32,
        y: u32,
        w: u32,
        h: u32,
        data: []const u8,
        bytes_per_row: u32,
    ) bool {
        const target = self.targets.get(handle) orelse return false;
        if (w == 0 or h == 0) return false;
        if (@as(u64, x) + w > target.width or @as(u64, y) + h > target.height) return false;
        if (data.len < @as(usize, bytes_per_row) * h) return false;
        if (target.last_use_gen > self.completed_gen or self.hasPendingColorClear(handle)) {
            self.waitForGen(@max(target.last_use_gen, self.currentBatchGen()));
        }
        target.tex.replaceRegion(
            .{
                .origin = .{ .x = x, .y = y },
                .size = .{ .width = w, .height = h },
            },
            0,
            data.ptr,
            bytes_per_row,
        );
        return true;
    }

    fn ensureSampler(self: *Renderer) ?metal.SamplerState {
        if (self.default_sampler) |s| return s;
        const desc = metal.SamplerDescriptor.create() orelse return null;
        defer desc.release();
        // Metal defaults to NEAREST; GL's default for these sampled quads is
        // linear, and nearest makes scaled window content and text crunchy.
        desc.setMinMagFilter(.linear);
        self.default_sampler = self.device.newSamplerState(desc);
        return self.default_sampler;
    }

    pub fn createBuffer(self: *Renderer, handle: ResourceHandle, size: u32) Error!void {
        if (size == 0) return Error.TextureCreateFailed;
        const buf = self.device.newBufferWithLength(size) orelse return Error.TextureCreateFailed;
        errdefer buf.release();
        self.destroyResource(handle);
        try self.buffers.put(handle, .{ .buf = buf });
    }

    pub fn getBuffer(self: *Renderer, handle: ResourceHandle) ?metal.Buffer {
        const entry = self.buffers.get(handle) orelse return null;
        return entry.buf;
    }

    /// Return a buffer's CPU-writable `.shared` slice, waiting first if any
    /// in-flight GPU command buffer still reads from this buffer.
    pub fn bufferContentsForWrite(self: *Renderer, handle: ResourceHandle) ?[]u8 {
        const entry = self.buffers.get(handle) orelse return null;
        if (entry.last_use_gen > self.completed_gen) {
            self.waitForGen(entry.last_use_gen);
        }
        const ptr = entry.buf.contents() orelse return null;
        return ptr[0..entry.buf.length()];
    }

    /// Upload guest data into a buffer resource at `offset`. Shared storage
    /// means a direct memcpy; waits only if this buffer is in-flight on GPU.
    pub fn uploadBuffer(self: *Renderer, handle: ResourceHandle, offset: u32, data: []const u8) Error!void {
        const entry = self.buffers.get(handle) orelse return Error.UnknownTarget;
        const cap = entry.buf.length();
        if (@as(usize, offset) + data.len > cap) return Error.TextureCreateFailed;
        if (entry.last_use_gen > self.completed_gen) {
            self.waitForGen(entry.last_use_gen);
        }
        const dst = entry.buf.contents() orelse return Error.TextureCreateFailed;
        @memcpy(dst[offset .. offset + data.len], data);
    }

    /// Clear a target and draw solid-colored triangles whose clip-space
    /// float2 vertices come from a buffer resource (bound at vertex
    /// buffer index 0, starting at `vbuf_offset`).
    pub fn clearAndDrawBuffer(
        self: *Renderer,
        handle: ResourceHandle,
        clear_color: [4]f32,
        vbuf_handle: ResourceHandle,
        vbuf_offset: u32,
        vertex_count: u32,
        tri_color: [4]f32,
    ) Error!void {
        const pool = metal.autoreleasePoolPush();
        defer metal.autoreleasePoolPop(pool);
        self.waitIdle();

        const target = self.targets.getPtr(handle) orelse return Error.UnknownTarget;
        const vbuf = self.buffers.get(vbuf_handle) orelse return Error.UnknownTarget;
        if (vbuf_offset >= vbuf.buf.length()) return Error.UnknownTarget;
        const pso = try self.passthroughPipeline(target.format);

        const pass = metal.RenderPassDescriptor.create() orelse return Error.EncoderFailed;
        const attachments = pass.colorAttachments() orelse return Error.EncoderFailed;
        const att = attachments.objectAtIndex(0) orelse return Error.EncoderFailed;
        att.setTexture(target.tex.ptr);
        att.setLoadAction(.clear);
        att.setStoreAction(.store);
        att.setClearColor(.{
            .red = clear_color[0],
            .green = clear_color[1],
            .blue = clear_color[2],
            .alpha = clear_color[3],
        });

        const cmd = self.queue.commandBuffer() orelse return Error.CommandBufferFailed;
        const enc = cmd.renderCommandEncoderWithDescriptor(pass) orelse return Error.EncoderFailed;
        enc.setRenderPipelineState(pso.ptr);
        enc.setVertexBuffer(vbuf.buf, vbuf_offset, 0);
        var color = tri_color;
        enc.setFragmentBytes(@ptrCast(&color), @sizeOf([4]f32), 0);
        enc.drawPrimitives(.triangle, 0, vertex_count);
        enc.endEncoding();
        cmd.commit();
        cmd.waitUntilCompleted();
        self.submitted_gen += 1;
        self.completed_gen = self.submitted_gen;
        target.last_use_gen = self.completed_gen;
        target.last_write_gen = self.completed_gen;
    }

    /// One vertex attribute pulled from a bound vertex buffer (built from
    /// the guest's vertex_elements).
    pub const VertexAttr = struct {
        format: metal.MTLVertexFormat,
        offset: u32,
        /// virgl vertex-buffer slot this attribute reads from (a compositor
        /// feeds per-vertex and per-quad data from different slots).
        buffer_index: u32 = 0,
    };

    /// One virgl vertex-buffer slot's layout.
    pub const VertexLayout = struct {
        slot: u32,
        stride: u32,
        /// virgl instance_divisor: 0 = per-vertex, N = advance every N instances.
        instance_divisor: u32 = 0,
    };

    /// Compile an MSL shader source into a cached `CompiledShader` (library +
    /// entry function). Caller owns the returned object and must `release()`.
    pub fn compileShaderFunction(
        self: *Renderer,
        msl_src: [:0]const u8,
        entry: [*:0]const u8,
    ) Error!CompiledShader {
        const pool = metal.autoreleasePoolPush();
        defer metal.autoreleasePoolPop(pool);

        const lib = self.device.newLibraryWithSource(msl_src) orelse return Error.ShaderCompileFailed;
        errdefer lib.release();
        const func = lib.newFunction(entry) orelse return Error.ShaderCompileFailed;
        return .{ .lib = lib, .func = func };
    }

    /// Build a render pipeline from already-compiled vertex/fragment
    /// `MTLFunction`s (skipping MSL compilation). Caller owns the returned PSO.
    pub fn buildPipelineFromFunctions(
        self: *Renderer,
        vfn: metal.Function,
        ffn: metal.Function,
        attrs: []const VertexAttr,
        layouts: []const VertexLayout,
        format: metal.MTLPixelFormat,
        has_depth: bool,
        blend: ?BlendDesc,
        extra_formats: []const metal.MTLPixelFormat,
    ) Error!metal.RenderPipelineState {
        const pool = metal.autoreleasePoolPush();
        defer metal.autoreleasePoolPop(pool);

        const desc = metal.RenderPipelineDescriptor.create() orelse return Error.PipelineCreateFailed;
        defer desc.release();
        desc.setVertexFunction(vfn);
        desc.setFragmentFunction(ffn);
        desc.setColorFormat0(format);
        for (extra_formats, 0..) |ef, i| desc.setColorFormatN(i + 1, ef);
        if (has_depth) desc.setDepthFormat(.depth32Float);
        if (blend) |b| desc.setColorBlend(
            b.enabled,
            b.rgb_op,
            b.alpha_op,
            b.src_rgb,
            b.dst_rgb,
            b.src_alpha,
            b.dst_alpha,
            b.write_mask,
        );

        if (attrs.len > 0) {
            const vd = metal.VertexDescriptor.create() orelse return Error.PipelineCreateFailed;
            for (attrs, 0..) |a, i| {
                vd.setAttribute(i, a.format, a.offset, vertexBufferIndex(a.buffer_index));
            }
            for (layouts) |l| {
                const mi = vertexBufferIndex(l.slot);
                if (l.stride == 0) {
                    // Gallium uses a zero stride for a constant vertex attribute.
                    // Metal requires stepFunction=.constant with non-zero stride;
                    // leaving per_vertex with stride=0 aborts PSO creation.
                    vd.setLayoutStride(mi, 1);
                    vd.setLayoutStep(mi, .constant, 0);
                } else {
                    vd.setLayoutStride(mi, l.stride);
                    if (l.instance_divisor > 0) {
                        vd.setLayoutStep(mi, .per_instance, l.instance_divisor);
                    }
                }
            }
            desc.setVertexDescriptor(vd);
        }

        return self.device.newRenderPipelineState(desc) orelse return Error.PipelineCreateFailed;
    }

    /// Build a real render pipeline from TGSI-translated MSL sources and a
    /// vertex layout. The returned PSO is owned by the caller (release()).
    pub fn buildPipeline(
        self: *Renderer,
        vs_msl: [:0]const u8,
        vs_entry: [*:0]const u8,
        fs_msl: [:0]const u8,
        fs_entry: [*:0]const u8,
        attrs: []const VertexAttr,
        layouts: []const VertexLayout,
        format: metal.MTLPixelFormat,
        has_depth: bool,
        blend: ?BlendDesc,
        extra_formats: []const metal.MTLPixelFormat,
    ) Error!metal.RenderPipelineState {
        const vs = try self.compileShaderFunction(vs_msl, vs_entry);
        defer vs.release();
        const fs = try self.compileShaderFunction(fs_msl, fs_entry);
        defer fs.release();
        return self.buildPipelineFromFunctions(
            vs.func,
            fs.func,
            attrs,
            layouts,
            format,
            has_depth,
            blend,
            extra_formats,
        );
    }

    /// Clear a target then draw from a vertex buffer using a caller-supplied
    /// pipeline (e.g. one built from translated guest shaders).
    pub fn clearDrawPipeline(
        self: *Renderer,
        target_handle: ResourceHandle,
        clear_color: [4]f32,
        pso: metal.RenderPipelineState,
        vbuf_handle: ResourceHandle,
        vbuf_offset: u32,
        vertex_count: u32,
        prim: metal.MTLPrimitiveType,
    ) Error!void {
        const pool = metal.autoreleasePoolPush();
        defer metal.autoreleasePoolPop(pool);
        self.waitIdle();

        const target = self.targets.getPtr(target_handle) orelse return Error.UnknownTarget;
        const vbuf = self.buffers.get(vbuf_handle) orelse return Error.UnknownTarget;
        if (vbuf_offset >= vbuf.buf.length()) return Error.UnknownTarget;

        const pass = metal.RenderPassDescriptor.create() orelse return Error.EncoderFailed;
        const attachments = pass.colorAttachments() orelse return Error.EncoderFailed;
        const att = attachments.objectAtIndex(0) orelse return Error.EncoderFailed;
        att.setTexture(target.tex.ptr);
        att.setLoadAction(.clear);
        att.setStoreAction(.store);
        att.setClearColor(.{ .red = clear_color[0], .green = clear_color[1], .blue = clear_color[2], .alpha = clear_color[3] });

        const cmd = self.queue.commandBuffer() orelse return Error.CommandBufferFailed;
        const enc = cmd.renderCommandEncoderWithDescriptor(pass) orelse return Error.EncoderFailed;
        enc.setRenderPipelineState(pso.ptr);
        // `pso` comes from buildPipeline, whose vertex descriptor places
        // vertex data at vertexBufferIndex(slot) — bind to match.
        enc.setVertexBuffer(vbuf.buf, vbuf_offset, vertexBufferIndex(0));
        enc.drawPrimitives(prim, 0, vertex_count);
        enc.endEncoding();
        cmd.commit();
        cmd.waitUntilCompleted();
        self.submitted_gen += 1;
        self.completed_gen = self.submitted_gen;
        target.last_use_gen = self.completed_gen;
        target.last_write_gen = self.completed_gen;
    }

    /// Map a Gallium vertex attribute format to Metal's vertex format.
    pub fn mapVertexFormat(fmt: proto.Format) metal.MTLVertexFormat {
        return switch (fmt) {
            .r16g16_sscaled => .short2,
            .r32_float => .float,
            .r32g32_float => .float2,
            .r32g32b32_float => .float3,
            .r32g32b32a32_float => .float4,
            .r8g8b8a8_unorm => .uchar4_normalized,
            else => .float4,
        };
    }

    fn configureColorAttachment(
        attachments: metal.ColorAttachmentArray,
        index: usize,
        tex: metal.Texture,
        clear_color: ?[4]f32,
    ) Error!void {
        const att = attachments.objectAtIndex(index) orelse return Error.EncoderFailed;
        att.setTexture(tex.ptr);
        if (clear_color) |cc| {
            att.setLoadAction(.clear);
            att.setClearColor(.{ .red = cc[0], .green = cc[1], .blue = cc[2], .alpha = cc[3] });
        } else {
            att.setLoadAction(.load);
        }
        att.setStoreAction(.store);
    }

    /// Reuse the open render encoder if its attachments match and no hazard or
    /// pending clear splits the pass; otherwise open a new render pass inside
    /// `active_cmd`, folding any pending clears into `loadAction = .clear`.
    fn openOrReusePass(
        self: *Renderer,
        target_handle: ResourceHandle,
        depth: ?ResourceHandle,
        extra_color: []const ResourceHandle,
        frag_tex: ?ResourceHandle,
    ) Error!metal.RenderCommandEncoder {
        // Validate primary and MRT targets before ending passes or consuming
        // pending clears so an unknown handle leaves renderer state intact.
        const extra_slice = extra_color[0..@min(extra_color.len, 7)];
        const target = self.targets.getPtr(target_handle) orelse return Error.UnknownTarget;
        var extra_targets: [7]*Target = undefined;
        for (extra_slice, 0..) |eh, i| {
            extra_targets[i] = self.targets.getPtr(eh) orelse return Error.UnknownTarget;
        }
        const depth_target: ?*Target = if (depth) |dh| self.depth_targets.getPtr(dh) else null;

        const want = ActivePassKey.init(target_handle, depth, extra_slice);

        // RT-as-sampled-texture hazard: if the fragment shader samples a target
        // with pending clear or currently open as a color attachment, flush/end
        // that pass first so Metal inserts a render-pass barrier.
        if (frag_tex) |ft| {
            if (self.hasPendingColorClear(ft)) try self.flushPendingClears();
            if (self.active_enc != null and self.active_pass.containsColor(ft)) {
                self.endActivePass();
            }
        }

        if (self.active_enc) |enc| {
            if (self.active_pass.eql(want) and !self.hasPendingClearForPass(want)) {
                return enc;
            }
            self.endActivePass();
        }

        // Flush clears targeting other attachments first to preserve order.
        try self.flushUnrelatedClears(want);

        const pass = metal.RenderPassDescriptor.create() orelse return Error.EncoderFailed;
        const attachments = pass.colorAttachments() orelse return Error.EncoderFailed;

        try configureColorAttachment(attachments, 0, target.tex, self.peekPendingColorClear(target_handle));
        var pass_w = target.width;
        var pass_h = target.height;
        for (extra_slice, 0..) |eh, i| {
            const et = extra_targets[i];
            pass_w = @min(pass_w, et.width);
            pass_h = @min(pass_h, et.height);
            try configureColorAttachment(attachments, i + 1, et.tex, self.peekPendingColorClear(eh));
        }
        if (depth_target) |dt| {
            pass_w = @min(pass_w, dt.width);
            pass_h = @min(pass_h, dt.height);
            const datt = pass.depthAttachment() orelse return Error.EncoderFailed;
            datt.setTexture(dt.tex.ptr);
            if (self.peekPendingDepthClear(depth.?)) |dval| {
                datt.setLoadAction(.clear);
                datt.setClearDepth(dval);
            } else {
                datt.setLoadAction(.load);
            }
            datt.setStoreAction(.store);
        }

        const cmd = try self.ensureActiveCmd();
        const enc = cmd.renderCommandEncoderWithDescriptor(pass) orelse return Error.EncoderFailed;
        const gen = self.currentBatchGen();
        _ = self.takePendingColorClear(target_handle);
        target.last_use_gen = gen;
        target.last_write_gen = gen;
        for (extra_slice, 0..) |eh, i| {
            _ = self.takePendingColorClear(eh);
            extra_targets[i].last_use_gen = gen;
            extra_targets[i].last_write_gen = gen;
        }
        if (depth_target) |dt| {
            _ = self.takePendingDepthClear(depth.?);
            dt.last_use_gen = gen;
            dt.last_write_gen = gen;
        }

        enc.retain();
        self.active_enc = enc;
        self.active_pass = want;
        self.active_pass_w = pass_w;
        self.active_pass_h = pass_h;
        self.enc_state = .{};
        self.render_passes_opened += 1;
        return enc;
    }

    fn bindVertexBufferSlot(
        self: *Renderer,
        enc: metal.RenderCommandEncoder,
        slot: u32,
        buf: metal.Buffer,
        offset: u32,
    ) void {
        if (slot >= MAX_VERTEX_BUFFER_SLOTS) return;
        if (offset >= buf.length()) return;
        const mtl_index = vertexBufferIndex(slot);
        if (mtl_index > MAX_METAL_BUFFER_INDEX) return;
        if (slot < self.enc_state.vbuf_ptr.len) {
            if (self.enc_state.vbuf_ptr[slot] == buf.ptr and self.enc_state.vbuf_off[slot] == offset) {
                return;
            }
            self.enc_state.vbuf_ptr[slot] = buf.ptr;
            self.enc_state.vbuf_off[slot] = offset;
        }
        enc.setVertexBuffer(buf, offset, mtl_index);
    }

    fn bindScissor(self: *Renderer, enc: metal.RenderCommandEncoder, scissor: ?metal.MTLScissorRect) void {
        if (scissor) |sr| {
            const pass_w: NSUInteger = self.active_pass_w;
            const pass_h: NSUInteger = self.active_pass_h;
            const clamped: metal.MTLScissorRect = if (sr.x >= pass_w or sr.y >= pass_h) .{
                .x = 0,
                .y = 0,
                .width = 0,
                .height = 0,
            } else .{
                .x = sr.x,
                .y = sr.y,
                .width = @min(sr.width, pass_w - sr.x),
                .height = @min(sr.height, pass_h - sr.y),
            };
            if (self.enc_state.scissor) |prev| {
                if (prev.x == clamped.x and prev.y == clamped.y and
                    prev.width == clamped.width and prev.height == clamped.height)
                {
                    return;
                }
            }
            enc.setScissorRect(clamped);
            self.enc_state.scissor = clamped;
        } else if (self.enc_state.scissor != null) {
            // Reset scissor to the full render target when a prior draw in the
            // same open render pass had clipped it.
            enc.setScissorRect(.{
                .x = 0,
                .y = 0,
                .width = self.active_pass_w,
                .height = self.active_pass_h,
            });
            self.enc_state.scissor = null;
        }
    }

    fn bindPipelineAndBuffers(
        self: *Renderer,
        enc: metal.RenderCommandEncoder,
        pso: metal.RenderPipelineState,
        vbuf0: metal.Buffer,
        vbuf0_offset: u32,
        opts: DrawOpts,
    ) void {
        const gen = self.currentBatchGen();
        if (self.enc_state.pso != pso.ptr) {
            enc.setRenderPipelineState(pso.ptr);
            self.enc_state.pso = pso.ptr;
        }
        self.bindVertexBufferSlot(enc, 0, vbuf0, vbuf0_offset);
        for (opts.vertex_buffers) |vb| {
            if (vb.slot == 0) continue;
            if (self.buffers.getPtr(vb.handle)) |b| {
                b.last_use_gen = gen;
                self.bindVertexBufferSlot(enc, vb.slot, b.buf, vb.offset);
            }
        }
        self.bindScissor(enc, opts.scissor);
        self.applyOpts(enc, opts);
    }

    /// Validate primary VBO, secondary VBOs, and named UBOs before opening a
    /// render pass so Metal never executes a draw with a missing buffer
    /// binding, stale batched binding, OOB slice, or unaligned UBO offset.
    fn validateDrawBuffers(
        self: *const Renderer,
        vbuf_offset: u32,
        vbuf_len: usize,
        opts: DrawOpts,
    ) Error!void {
        if (vbuf_offset >= vbuf_len) return Error.UnknownTarget;
        if (opts.vertex_stride > 0) {
            const end = std.math.add(usize, vbuf_offset, opts.vertex_stride) catch return Error.UnknownTarget;
            if (end > vbuf_len) return Error.UnknownTarget;
        }
        for (opts.vertex_buffers) |vb| {
            if (vb.slot == 0 or vb.slot >= MAX_VERTEX_BUFFER_SLOTS) continue;
            if (vb.handle == 0) continue;
            const b = self.buffers.getPtr(vb.handle) orelse return Error.UnknownTarget;
            const blen = b.buf.length();
            if (vb.offset >= blen) return Error.UnknownTarget;
            if (vb.stride > 0) {
                const end = std.math.add(usize, vb.offset, vb.stride) catch return Error.UnknownTarget;
                if (end > blen) return Error.UnknownTarget;
            }
        }
        for (opts.ubos) |u| {
            if (u.handle == 0 or u.stage > 1) continue;
            if (u.index >= 16) return Error.UnknownTarget;
            const entry = self.buffers.getPtr(u.handle) orelse return Error.UnknownTarget;
            // Translated MSL declares named UBOs as `constant float4* cN`,
            // which Metal requires to be 16-byte aligned with at least one
            // float4 (16 bytes) remaining in the buffer.
            if ((u.offset % 16) != 0) return Error.UnknownTarget;
            const end = std.math.add(usize, u.offset, 16) catch return Error.UnknownTarget;
            if (end > entry.buf.length()) return Error.UnknownTarget;
        }
    }

    /// Draw a vertex buffer with a caller-supplied pipeline into a target
    /// WITHOUT clearing it (unless a coalesced clear is pending). Inside a
    /// batch, stays in the open render pass and commits asynchronously on
    /// `endBatch()`.
    pub fn drawWithPipeline(
        self: *Renderer,
        target_handle: ResourceHandle,
        pso: metal.RenderPipelineState,
        vbuf_handle: ResourceHandle,
        vbuf_offset: u32,
        vertex_count: u32,
        prim: metal.MTLPrimitiveType,
        opts: DrawOpts,
    ) Error!void {
        const standalone = !self.in_batch;
        const pool = if (standalone) metal.autoreleasePoolPush() else null;
        defer if (standalone) metal.autoreleasePoolPop(pool);

        const vbuf = self.buffers.getPtr(vbuf_handle) orelse return Error.UnknownTarget;
        try self.validateDrawBuffers(vbuf_offset, vbuf.buf.length(), opts);
        const enc = try self.openOrReusePass(target_handle, opts.depth, opts.extra_color, opts.frag_tex);
        vbuf.last_use_gen = self.currentBatchGen();
        self.bindPipelineAndBuffers(enc, pso, vbuf.buf, vbuf_offset, opts);
        if (opts.instance_count > 1) {
            enc.drawPrimitivesInstanced(prim, opts.vertex_start, vertex_count, opts.instance_count);
        } else {
            enc.drawPrimitives(prim, opts.vertex_start, vertex_count);
        }
        if (standalone) self.commitAndWait();
    }

    /// Indexed variant of drawWithPipeline: indices come from a
    /// guest-uploaded MTLBuffer (set_index_buffer).
    pub fn drawIndexedWithPipeline(
        self: *Renderer,
        target_handle: ResourceHandle,
        pso: metal.RenderPipelineState,
        vbuf_handle: ResourceHandle,
        vbuf_offset: u32,
        ibuf_handle: ResourceHandle,
        ibuf_offset: u32,
        index_size: u8,
        index_count: u32,
        prim: metal.MTLPrimitiveType,
        opts: DrawOpts,
    ) Error!void {
        const standalone = !self.in_batch;
        const pool = if (standalone) metal.autoreleasePoolPush() else null;
        defer if (standalone) metal.autoreleasePoolPop(pool);

        // Metal has no 8-bit indices; those need index-widening (deferred).
        const index_type: metal.MTLIndexType = switch (index_size) {
            2 => .uint16,
            4 => .uint32,
            else => return Error.UnknownTarget,
        };
        const vbuf = self.buffers.getPtr(vbuf_handle) orelse return Error.UnknownTarget;
        const ibuf = self.buffers.getPtr(ibuf_handle) orelse return Error.UnknownTarget;
        try self.validateDrawBuffers(vbuf_offset, vbuf.buf.length(), opts);
        if (index_count == 0) return;
        if ((ibuf_offset % index_size) != 0) return Error.UnknownTarget;
        const index_bytes = std.math.mul(usize, index_count, index_size) catch return Error.UnknownTarget;
        const ibuf_end = std.math.add(usize, ibuf_offset, index_bytes) catch return Error.UnknownTarget;
        if (ibuf_end > ibuf.buf.length()) return Error.UnknownTarget;
        const enc = try self.openOrReusePass(target_handle, opts.depth, opts.extra_color, opts.frag_tex);
        const gen = self.currentBatchGen();
        vbuf.last_use_gen = gen;
        ibuf.last_use_gen = gen;
        self.bindPipelineAndBuffers(enc, pso, vbuf.buf, vbuf_offset, opts);
        if (opts.instance_count > 1) {
            enc.drawIndexedPrimitivesInstanced(prim, index_count, index_type, ibuf.buf, ibuf_offset, opts.instance_count);
        } else {
            enc.drawIndexedPrimitives(prim, index_count, index_type, ibuf.buf, ibuf_offset);
        }
        if (standalone) self.commitAndWait();
    }

    /// Draw a GL triangle FAN (or polygon) with the guest's own pipeline, by
    /// expanding it through the shared fan index buffer.
    pub fn drawFanWithPipeline(
        self: *Renderer,
        target_handle: ResourceHandle,
        pso: metal.RenderPipelineState,
        vbuf_handle: ResourceHandle,
        vbuf_offset: u32,
        vertex_count: u32,
        opts: DrawOpts,
    ) Error!void {
        if (vertex_count < 3) return;
        const index_count = std.math.mul(u32, vertex_count - 2, 3) catch return Error.UnknownTarget;
        const start_bytes = std.math.mul(u32, opts.vertex_start, opts.vertex_stride) catch return Error.UnknownTarget;
        const biased_offset = std.math.add(u32, vbuf_offset, start_bytes) catch return Error.UnknownTarget;

        const standalone = !self.in_batch;
        const pool = if (standalone) metal.autoreleasePoolPush() else null;
        defer if (standalone) metal.autoreleasePoolPop(pool);

        const vbuf = self.buffers.getPtr(vbuf_handle) orelse return Error.UnknownTarget;
        try self.validateDrawBuffers(biased_offset, vbuf.buf.length(), opts);
        const ibuf = self.ensureFanIndices(vertex_count) orelse return Error.UnknownTarget;

        const enc = try self.openOrReusePass(target_handle, opts.depth, opts.extra_color, opts.frag_tex);
        vbuf.last_use_gen = self.currentBatchGen();
        // The generated fan indices are relative to the draw's first vertex,
        // so bias the vertex buffer by `vertex_start`.
        self.bindPipelineAndBuffers(enc, pso, vbuf.buf, biased_offset, opts);
        if (opts.instance_count > 1) {
            enc.drawIndexedPrimitivesInstanced(.triangle, index_count, .uint32, ibuf, 0, opts.instance_count);
        } else {
            enc.drawIndexedPrimitives(.triangle, index_count, .uint32, ibuf, 0);
        }
        if (standalone) self.commitAndWait();
    }

    /// Bind DrawOpts state on an open encoder, skipping redundant binds.
    fn applyOpts(self: *Renderer, enc: metal.RenderCommandEncoder, opts: DrawOpts) void {
        const gen = self.currentBatchGen();
        bindConsts(enc, opts.vs_consts, opts.fs_consts);
        self.bindFragTexture(enc, opts.frag_tex);
        if (opts.dss) |dss| {
            if (self.enc_state.dss != dss.ptr) {
                enc.setDepthStencilState(dss);
                self.enc_state.dss = dss.ptr;
            }
        } else if (self.enc_state.dss != null) {
            if (self.ensureDss(.always, false)) |default_dss| {
                if (self.enc_state.dss != default_dss.ptr) {
                    enc.setDepthStencilState(default_dss);
                    self.enc_state.dss = default_dss.ptr;
                }
            }
        }
        for (opts.ubos) |u| {
            if (u.handle == 0 or u.stage > 1 or u.index >= 16) continue;
            const entry = self.buffers.getPtr(u.handle) orelse continue;
            if ((u.offset % 16) != 0) continue;
            const ubo_end = std.math.add(usize, u.offset, 16) catch continue;
            if (ubo_end > entry.buf.length()) continue;
            entry.last_use_gen = gen;
            const mtl_index: metal.NSUInteger = @as(metal.NSUInteger, u.index) + 1;
            if (u.stage == 0) {
                if (u.index < self.enc_state.vs_ubo_ptr.len) {
                    if (self.enc_state.vs_ubo_ptr[u.index] == entry.buf.ptr and
                        self.enc_state.vs_ubo_off[u.index] == u.offset) continue;
                    self.enc_state.vs_ubo_ptr[u.index] = entry.buf.ptr;
                    self.enc_state.vs_ubo_off[u.index] = u.offset;
                }
                enc.setVertexBuffer(entry.buf, u.offset, mtl_index);
            } else if (u.stage == 1) {
                if (u.index < self.enc_state.fs_ubo_ptr.len) {
                    if (self.enc_state.fs_ubo_ptr[u.index] == entry.buf.ptr and
                        self.enc_state.fs_ubo_off[u.index] == u.offset) continue;
                    self.enc_state.fs_ubo_ptr[u.index] = entry.buf.ptr;
                    self.enc_state.fs_ubo_off[u.index] = u.offset;
                }
                enc.setFragmentBuffer(entry.buf, u.offset, mtl_index);
            }
        }
    }

    /// Bind inline constant blocks at buffer(1) (both stages; Metal's
    /// setBytes path handles blocks up to 4 KB — plenty for GL2-era
    /// default uniform blocks).
    fn bindConsts(enc: metal.RenderCommandEncoder, vs: []const u8, fs: []const u8) void {
        if (vs.len > 0) enc.setVertexBytes(vs.ptr, vs.len, 1);
        if (fs.len > 0) enc.setFragmentBytes(fs.ptr, fs.len, 1);
    }

    /// Bind the fragment stage's sampled texture + default sampler at
    /// index 0 (single texture unit so far). Unbinds texture 0 when `frag_tex`
    /// is null or unknown so a prior draw's texture does not leak across draws
    /// in the same batched render pass.
    fn bindFragTexture(self: *Renderer, enc: metal.RenderCommandEncoder, frag_tex: ?ResourceHandle) void {
        const target = if (frag_tex) |handle| self.targets.getPtr(handle) else null;
        if (target == null) {
            if (self.enc_state.frag_tex != null) {
                enc.setFragmentTexture(null, 0);
                self.enc_state.frag_tex = null;
            }
            return;
        }
        const t = target.?;
        t.last_use_gen = self.currentBatchGen();
        const sampled = t.sample_view orelse t.tex;
        if (self.enc_state.frag_tex != sampled.ptr) {
            enc.setFragmentTexture(sampled.ptr, 0);
            self.enc_state.frag_tex = sampled.ptr;
        }
        if (!self.enc_state.sampler_bound) {
            enc.setFragmentSamplerState(self.ensureSampler(), 0);
            self.enc_state.sampler_bound = true;
        }
    }

    /// True when the GL primitive has to be expanded into indexed triangles
    /// because Metal cannot express it directly.
    pub fn needsFanExpansion(mode: proto.PrimitiveType) bool {
        return mode == .triangle_fan or mode == .polygon;
    }

    /// (Re)build the shared fan index buffer so it covers `vertex_count`
    /// source vertices: [0,1,2, 0,2,3, 0,3,4, …].
    fn ensureFanIndices(self: *Renderer, vertex_count: u32) ?metal.Buffer {
        if (vertex_count < 3) return null;
        if (self.fan_indices != null and self.fan_index_capacity >= vertex_count) {
            return self.fan_indices;
        }
        // Wait if an open or in-flight command buffer could still read the old
        // fan index buffer before releasing it.
        if (self.fan_indices != null and (self.active_cmd != null or self.completed_gen < self.submitted_gen)) {
            self.waitIdle();
        }
        const tris: u32 = vertex_count - 2;
        const index_count = std.math.mul(usize, @as(usize, tris), 3) catch return null;
        const byte_len = std.math.mul(usize, index_count, @sizeOf(u32)) catch return null;
        const buf = self.device.newBufferWithLength(byte_len) orelse return null;
        const bytes = buf.contents() orelse {
            buf.release();
            return null;
        };
        const idx: [*]u32 = @ptrCast(@alignCast(bytes));
        var t: u32 = 0;
        while (t < tris) : (t += 1) {
            const base = @as(usize, t) * 3;
            idx[base + 0] = 0;
            idx[base + 1] = t + 1;
            idx[base + 2] = t + 2;
        }
        if (self.fan_indices) |old_buf| old_buf.release();
        self.fan_indices = buf;
        self.fan_index_capacity = vertex_count;
        return buf;
    }

    pub fn mapPrimitive(mode: proto.PrimitiveType) metal.MTLPrimitiveType {
        return switch (mode) {
            .points => .point,
            .lines, .line_loop => .line,
            .line_strip => .lineStrip,
            // Fans and polygons only rasterize correctly via the index
            // expansion above; the primitive itself is plain triangles.
            .triangles, .quads, .polygon, .triangle_fan => .triangle,
            .triangle_strip, .quad_strip => .triangleStrip,
            else => .triangle,
        };
    }

    /// Draw into an already-established render target WITHOUT clearing it
    /// (unless a coalesced clear is pending), using the passthrough pipeline.
    pub fn drawTargetFromBuffer(
        self: *Renderer,
        target_handle: ResourceHandle,
        vbuf_handle: ResourceHandle,
        vbuf_offset: u32,
        vertex_count: u32,
        prim: metal.MTLPrimitiveType,
        color: [4]f32,
    ) Error!void {
        const standalone = !self.in_batch;
        const pool = if (standalone) metal.autoreleasePoolPush() else null;
        defer if (standalone) metal.autoreleasePoolPop(pool);

        const target = self.targets.get(target_handle) orelse return Error.UnknownTarget;
        const vbuf = self.buffers.getPtr(vbuf_handle) orelse return Error.UnknownTarget;
        if (vbuf_offset >= vbuf.buf.length()) return Error.UnknownTarget;
        const pso = try self.passthroughPipeline(target.format);

        const enc = try self.openOrReusePass(target_handle, null, &.{}, null);
        vbuf.last_use_gen = self.currentBatchGen();
        if (self.enc_state.pso != pso.ptr) {
            enc.setRenderPipelineState(pso.ptr);
            self.enc_state.pso = pso.ptr;
        }
        self.bindScissor(enc, null);
        enc.setVertexBuffer(vbuf.buf, vbuf_offset, 0);
        var c = color;
        enc.setFragmentBytes(@ptrCast(&c), @sizeOf([4]f32), 0);
        enc.drawPrimitives(prim, 0, vertex_count);
        if (standalone) self.commitAndWait();
    }

    /// Read a render target's pixels back into a host buffer (tight rows).
    /// Waits once if GPU rendering into `handle` is still in flight.
    /// `out` must be at least width*height*bytesPerPixel.
    pub fn readback(self: *Renderer, handle: ResourceHandle, out: []u8) Error!void {
        const target = self.targets.get(handle) orelse return Error.UnknownTarget;
        const bpp = bytesPerPixel(target.format);
        const bpr: usize = @as(usize, target.width) * bpp;
        std.debug.assert(out.len >= bpr * target.height);
        if (target.last_write_gen > self.completed_gen or self.hasPendingColorClear(handle)) {
            self.waitForGen(@max(target.last_write_gen, self.currentBatchGen()));
        }
        target.tex.getBytes(
            out.ptr,
            bpr,
            .{ .size = .{ .width = target.width, .height = target.height } },
            0,
        );
    }
};

// =============================================================================
// Tests
// =============================================================================

test "fan index growth does not allocate CPU staging memory" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var r = Renderer.init(alloc) catch |err| {
        if (err == Error.NoMetalDevice) return error.SkipZigTest;
        return err;
    };
    defer r.deinit();

    var counted = std.testing.FailingAllocator.init(alloc, .{});
    r.alloc = counted.allocator();
    const fan_indices = r.ensureFanIndices(6);
    r.alloc = alloc;

    try std.testing.expect(fan_indices != null);
    try std.testing.expectEqual(@as(usize, 0), counted.allocations);
    const bytes = fan_indices.?.contents() orelse return error.SkipZigTest;
    const actual: [*]const u32 = @ptrCast(@alignCast(bytes));
    const expected = [_]u32{ 0, 1, 2, 0, 2, 3, 0, 3, 4, 0, 4, 5 };
    try std.testing.expectEqualSlices(u32, &expected, actual[0..expected.len]);
}

test "clear render target produces exact pixels" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var r = Renderer.init(alloc) catch |err| {
        // On a machine without a usable Metal device (unlikely on macOS),
        // skip rather than fail the whole suite.
        if (err == Error.NoMetalDevice) return error.SkipZigTest;
        return err;
    };
    defer r.deinit();

    const w: u32 = 16;
    const h: u32 = 8;
    try r.createRenderTarget(1, .b8g8r8a8_unorm, w, h);

    // Clear to a known color. Metal bgra8Unorm stores as B,G,R,A in memory.
    // color = (r=0.25, g=0.5, b=0.75, a=1.0)
    try r.clearTarget(1, .{ 0.25, 0.5, 0.75, 1.0 });

    var buf: [16 * 8 * 4]u8 = undefined;
    try r.readback(1, &buf);

    const expect_b: u8 = @intFromFloat(@round(0.75 * 255.0));
    const expect_g: u8 = @intFromFloat(@round(0.5 * 255.0));
    const expect_r: u8 = @intFromFloat(@round(0.25 * 255.0));
    const expect_a: u8 = 255;

    // Check a few sample pixels (allow ±1 for rounding/format conversion).
    const samples = [_]usize{ 0, (w * h / 2), (w * h - 1) };
    for (samples) |px| {
        const o = px * 4;
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(expect_b)), @as(f32, @floatFromInt(buf[o + 0])), 1.5);
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(expect_g)), @as(f32, @floatFromInt(buf[o + 1])), 1.5);
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(expect_r)), @as(f32, @floatFromInt(buf[o + 2])), 1.5);
        try std.testing.expectEqual(expect_a, buf[o + 3]);
    }
}

test "BGRA render target is IOSurface-backed and presents without readback" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var r = Renderer.init(alloc) catch |err| {
        if (err == Error.NoMetalDevice) return error.SkipZigTest;
        return err;
    };
    defer r.deinit();

    const w: u32 = 16;
    const h: u32 = 8;
    try r.createRenderTarget(1, .b8g8r8a8_unorm, w, h);

    // A presentable BGRA target must expose an IOSurface for zero-copy present.
    const ref = r.targetSurfaceRef(1) orelse return error.SkipZigTest;

    // Clear on the GPU (clearTarget commits + waits), then read the pixels
    // straight from the IOSurface's shared memory — no getBytes readback. This
    // is exactly what the display renderer relies on for 3D direct-present.
    try r.clearTarget(1, .{ 0.25, 0.5, 0.75, 1.0 });

    const base = iosurface.baseAddressOf(ref) orelse return error.SkipZigTest;
    const px = base[0 .. @as(usize, w) * h * 4];

    const expect_b: u8 = @intFromFloat(@round(0.75 * 255.0));
    const expect_g: u8 = @intFromFloat(@round(0.5 * 255.0));
    const expect_r: u8 = @intFromFloat(@round(0.25 * 255.0));
    const samples = [_]usize{ 0, (w * h / 2), (w * h - 1) };
    for (samples) |p| {
        const o = p * 4;
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(expect_b)), @as(f32, @floatFromInt(px[o + 0])), 1.5);
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(expect_g)), @as(f32, @floatFromInt(px[o + 1])), 1.5);
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(expect_r)), @as(f32, @floatFromInt(px[o + 2])), 1.5);
        try std.testing.expectEqual(@as(u8, 255), px[o + 3]);
    }
}

test "draw triangle renders geometry through a Metal pipeline" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var r = Renderer.init(alloc) catch |err| {
        if (err == Error.NoMetalDevice) return error.SkipZigTest;
        return err;
    };
    defer r.deinit();

    const w: u32 = 64;
    const h: u32 = 64;
    try r.createRenderTarget(1, .b8g8r8a8_unorm, w, h);

    // A large triangle that covers the center of the target. Clip space:
    // x,y ∈ [-1,1]; this triangle contains (0,0).
    const verts = [_][2]f32{
        .{ -0.9, -0.9 },
        .{ 0.9, -0.9 },
        .{ 0.0, 0.9 },
    };
    // Clear to opaque black; draw a red triangle (RGBA).
    try r.clearAndDraw(1, .{ 0.0, 0.0, 0.0, 1.0 }, &verts, .{ 1.0, 0.0, 0.0, 1.0 });

    var buf: [64 * 64 * 4]u8 = undefined;
    try r.readback(1, &buf);

    // Center pixel should be red (BGRA memory: B=0,G=0,R=255).
    const center = ((h / 2) * w + (w / 2)) * 4;
    try std.testing.expect(buf[center + 2] > 200); // R
    try std.testing.expect(buf[center + 1] < 40); // G
    try std.testing.expect(buf[center + 0] < 40); // B

    // Top-left corner (0,0) is outside the triangle → still black.
    try std.testing.expect(buf[2] < 40); // R at pixel 0
    try std.testing.expect(buf[1] < 40); // G
    try std.testing.expect(buf[0] < 40); // B
}

test "draw triangle from an uploaded vertex buffer" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var r = Renderer.init(alloc) catch |err| {
        if (err == Error.NoMetalDevice) return error.SkipZigTest;
        return err;
    };
    defer r.deinit();

    const w: u32 = 64;
    const h: u32 = 64;
    try r.createRenderTarget(1, .b8g8r8a8_unorm, w, h);

    // Guest uploads triangle vertices into a buffer resource (handle 2),
    // exactly the transfer_to_host_3d → draw_vbo data path.
    const verts = [_][2]f32{
        .{ -0.9, -0.9 },
        .{ 0.9, -0.9 },
        .{ 0.0, 0.9 },
    };
    try r.createBuffer(2, @sizeOf(@TypeOf(verts)));
    const bytes: [*]const u8 = @ptrCast(&verts);
    try r.uploadBuffer(2, 0, bytes[0..@sizeOf(@TypeOf(verts))]);

    // Green triangle this time (RGBA (0,1,0,1)).
    try r.clearAndDrawBuffer(1, .{ 0.0, 0.0, 0.0, 1.0 }, 2, 0, 3, .{ 0.0, 1.0, 0.0, 1.0 });

    var buf: [64 * 64 * 4]u8 = undefined;
    try r.readback(1, &buf);

    const center = ((h / 2) * w + (w / 2)) * 4;
    try std.testing.expect(buf[center + 1] > 200); // G
    try std.testing.expect(buf[center + 2] < 40); // R
    try std.testing.expect(buf[center + 0] < 40); // B

    // Corner still black.
    try std.testing.expect(buf[1] < 40);
}

test "TGSI texture sampling variants (TXB/TXL/TXF) compile on Metal" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var r = Renderer.init(alloc) catch return error.SkipZigTest;
    defer r.deinit();

    const fs_text =
        \\FRAG
        \\DCL IN[0], GENERIC[0]
        \\DCL OUT[0], COLOR
        \\DCL SAMP[0]
        \\DCL TEMP[0]
        \\  0: TXB TEMP[0], IN[0], SAMP[0], 2D
        \\  1: TXL OUT[0], IN[0], SAMP[0], 2D
        \\  2: TXF TEMP[0], IN[0], SAMP[0], 2D
        \\  3: ADD OUT[0], OUT[0], TEMP[0]
        \\  4: END
    ;
    const prog = try tgsi.parse(fs_text);
    var msl = try tgsi.emit(alloc, &prog);
    defer msl.deinit(alloc);
    const z = try alloc.dupeSentinel(u8, msl.source, 0);
    defer alloc.free(z);
    const lib = r.device.newLibraryWithSource(z) orelse {
        std.debug.print("MSL failed to compile:\n{s}\n", .{msl.source});
        return error.TestUnexpectedResult;
    };
    lib.release();
}

test "TGSI integer/bitwise opcodes compile on Metal" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var r = Renderer.init(alloc) catch return error.SkipZigTest;
    defer r.deinit();

    const vs_text =
        \\VERT
        \\DCL IN[0]
        \\DCL OUT[0], POSITION
        \\DCL TEMP[0]
        \\DCL TEMP[1]
        \\  0: F2I TEMP[0], IN[0]
        \\  1: UADD TEMP[1], TEMP[0], TEMP[0]
        \\  2: UMAD TEMP[1], TEMP[0], TEMP[0], TEMP[1]
        \\  3: SHL TEMP[0], TEMP[1], TEMP[1]
        \\  4: AND TEMP[0], TEMP[0], TEMP[1]
        \\  5: XOR TEMP[0], TEMP[0], TEMP[1]
        \\  6: NOT TEMP[0], TEMP[0]
        \\  7: INEG TEMP[0], TEMP[0]
        \\  8: ISLT TEMP[1], TEMP[0], TEMP[1]
        \\  9: USGE TEMP[1], TEMP[0], TEMP[1]
        \\ 10: IMAX TEMP[0], TEMP[0], TEMP[1]
        \\ 11: I2F TEMP[0], TEMP[0]
        \\ 12: MOV OUT[0], TEMP[0]
        \\ 13: END
    ;
    const prog = try tgsi.parse(vs_text);
    var msl = try tgsi.emit(alloc, &prog);
    defer msl.deinit(alloc);
    const z = try alloc.dupeSentinel(u8, msl.source, 0);
    defer alloc.free(z);
    const lib = r.device.newLibraryWithSource(z) orelse {
        std.debug.print("MSL failed to compile:\n{s}\n", .{msl.source});
        return error.TestUnexpectedResult;
    };
    lib.release();
}

test "TGSI ALU opcodes (XPD/NRM/DST/LIT/CEIL) compile on Metal" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var r = Renderer.init(alloc) catch return error.SkipZigTest;
    defer r.deinit();

    const vs_text =
        \\VERT
        \\DCL IN[0]
        \\DCL OUT[0], POSITION
        \\DCL TEMP[0]
        \\DCL TEMP[1]
        \\  0: XPD TEMP[0], IN[0], IN[0]
        \\  1: NRM TEMP[1], TEMP[0]
        \\  2: DST TEMP[0], TEMP[1], IN[0]
        \\  3: LIT TEMP[1], TEMP[0]
        \\  4: CEIL TEMP[0], TEMP[1]
        \\  5: MOV OUT[0], TEMP[0]
        \\  6: END
    ;
    const prog = try tgsi.parse(vs_text);
    var msl = try tgsi.emit(alloc, &prog);
    defer msl.deinit(alloc);
    const z = try alloc.dupeSentinel(u8, msl.source, 0);
    defer alloc.free(z);
    const lib = r.device.newLibraryWithSource(z) orelse {
        std.debug.print("MSL failed to compile:\n{s}\n", .{msl.source});
        return error.TestUnexpectedResult;
    };
    lib.release();
}

test "TGSI control flow and extended opcodes compile on Metal" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var r = Renderer.init(alloc) catch return error.SkipZigTest;
    defer r.deinit();

    const fs_text =
        \\FRAG
        \\DCL IN[0], GENERIC[0]
        \\DCL OUT[0], COLOR
        \\DCL CONST[0]
        \\DCL TEMP[0]
        \\DCL TEMP[1]
        \\IMM[0] FLT32 { 1.0000, 0.0000, 0.0000, 1.0000}
        \\IMM[1] FLT32 { 0.0000, 1.0000, 0.0000, 1.0000}
        \\  0: IF CONST[0].xxxx :4
        \\  1:   MOV TEMP[0], IMM[1]
        \\  2: ELSE :5
        \\  3:   MOV TEMP[0], IMM[0]
        \\  4: ENDIF
        \\  5: CMP TEMP[1], IN[0], TEMP[0], IMM[0]
        \\  6: LRP TEMP[1], CONST[0], TEMP[1], TEMP[0]
        \\  7: POW TEMP[1].x, TEMP[1].xxxx, IMM[0].xxxx
        \\  8: SLT TEMP[1].y, IN[0], TEMP[0]
        \\  9: MOV_SAT OUT[0], TEMP[1]
        \\ 10: KILL_IF -IN[0].wwww
        \\ 11: END
    ;
    const prog = try tgsi.parse(fs_text);
    var msl = try tgsi.emit(alloc, &prog);
    defer msl.deinit(alloc);

    const z = try alloc.dupeSentinel(u8, msl.source, 0);
    defer alloc.free(z);
    const lib = r.device.newLibraryWithSource(z) orelse {
        std.debug.print("MSL failed to compile:\n{s}\n", .{msl.source});
        return error.TestUnexpectedResult;
    };
    lib.release();
}

test "TGSI→MSL output compiles on a real Metal device" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var r = Renderer.init(alloc) catch |err| {
        if (err == Error.NoMetalDevice) return error.SkipZigTest;
        return err;
    };
    defer r.deinit();

    // Passthrough VS and FS in TGSI text, as mesa's virgl driver would dump.
    const vs_src =
        \\VERT
        \\DCL IN[0]
        \\DCL IN[1]
        \\DCL OUT[0], POSITION
        \\DCL OUT[1], GENERIC[0]
        \\  0: MOV OUT[0], IN[0]
        \\  1: MOV OUT[1], IN[1]
        \\  2: END
    ;
    const fs_src =
        \\FRAG
        \\DCL IN[0], GENERIC[0]
        \\DCL OUT[0], COLOR
        \\  0: MOV OUT[0], IN[0]
        \\  1: END
    ;

    const vprog = try tgsi.parse(vs_src);
    var vmsl = try tgsi.emit(alloc, &vprog);
    defer vmsl.deinit(alloc);
    const fprog = try tgsi.parse(fs_src);
    var fmsl = try tgsi.emit(alloc, &fprog);
    defer fmsl.deinit(alloc);

    // Both translated shaders must compile as MSL on the GPU.
    const vsrcz = try alloc.dupeSentinel(u8, vmsl.source, 0);
    defer alloc.free(vsrcz);
    const fsrcz = try alloc.dupeSentinel(u8, fmsl.source, 0);
    defer alloc.free(fsrcz);

    const vlib = r.device.newLibraryWithSource(vsrcz) orelse return error.TestUnexpectedResult;
    defer vlib.release();
    const flib = r.device.newLibraryWithSource(fsrcz) orelse return error.TestUnexpectedResult;
    defer flib.release();

    const vfn = vlib.newFunction("vs_main") orelse return error.TestUnexpectedResult;
    defer vfn.release();
    const ffn = flib.newFunction("fs_main") orelse return error.TestUnexpectedResult;
    defer ffn.release();

    // An arithmetic VS (MAD/DP4/swizzle/IMM/TEMP) must also compile.
    const arith_vs =
        \\VERT
        \\DCL IN[0]
        \\DCL OUT[0], POSITION
        \\DCL TEMP[0]
        \\IMM[0] FLT32 { 0.5000, 0.5000, 0.0000, 1.0000}
        \\  0: MAD TEMP[0], IN[0], IMM[0].xxxx, IMM[0]
        \\  1: MOV OUT[0], TEMP[0]
        \\  2: END
    ;
    const aprog = try tgsi.parse(arith_vs);
    var amsl = try tgsi.emit(alloc, &aprog);
    defer amsl.deinit(alloc);
    const asrcz = try alloc.dupeSentinel(u8, amsl.source, 0);
    defer alloc.free(asrcz);
    const alib = r.device.newLibraryWithSource(asrcz) orelse return error.TestUnexpectedResult;
    defer alib.release();
    const afn = alib.newFunction("vs_main") orelse return error.TestUnexpectedResult;
    defer afn.release();
}

test "translated shaders build a real pipeline and draw a triangle" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var r = Renderer.init(alloc) catch |err| {
        if (err == Error.NoMetalDevice) return error.SkipZigTest;
        return err;
    };
    defer r.deinit();

    // VS: position passthrough (attribute 0). FS: solid white via IMM.
    const vs_src =
        \\VERT
        \\DCL IN[0]
        \\DCL OUT[0], POSITION
        \\  0: MOV OUT[0], IN[0]
        \\  1: END
    ;
    const fs_src =
        \\FRAG
        \\DCL OUT[0], COLOR
        \\IMM[0] FLT32 { 1.0000, 1.0000, 1.0000, 1.0000}
        \\  0: MOV OUT[0], IMM[0]
        \\  1: END
    ;
    const vprog = try tgsi.parse(vs_src);
    var vmsl = try tgsi.emit(alloc, &vprog);
    defer vmsl.deinit(alloc);
    const fprog = try tgsi.parse(fs_src);
    var fmsl = try tgsi.emit(alloc, &fprog);
    defer fmsl.deinit(alloc);

    const vz = try alloc.dupeSentinel(u8, vmsl.source, 0);
    defer alloc.free(vz);
    const fz = try alloc.dupeSentinel(u8, fmsl.source, 0);
    defer alloc.free(fz);

    // Vertex layout: attribute 0 = float2 at offset 0, stride 8. Metal
    // expands the float2 to (x,y,0,1) for the float4 shader input.
    const attrs = [_]Renderer.VertexAttr{.{ .format = .float2, .offset = 0, .buffer_index = 0 }};
    const layouts = [_]Renderer.VertexLayout{.{ .slot = 0, .stride = 8 }};
    const pso = try r.buildPipeline(vz, "vs_main", fz, "fs_main", &attrs, &layouts, .bgra8Unorm, false, null, &.{});
    defer pso.release();

    const w: u32 = 64;
    const h: u32 = 64;
    try r.createRenderTarget(1, .b8g8r8a8_unorm, w, h);
    const verts = [_][2]f32{ .{ -0.9, -0.9 }, .{ 0.9, -0.9 }, .{ 0.0, 0.9 } };
    try r.createBuffer(2, @sizeOf(@TypeOf(verts)));
    const vb: [*]const u8 = @ptrCast(&verts);
    try r.uploadBuffer(2, 0, vb[0..@sizeOf(@TypeOf(verts))]);

    try r.clearDrawPipeline(1, .{ 0.0, 0.0, 0.0, 1.0 }, pso, 2, 0, 3, .triangle);

    var buf: [64 * 64 * 4]u8 = undefined;
    try r.readback(1, &buf);
    const center = ((h / 2) * w + (w / 2)) * 4;
    try std.testing.expect(buf[center + 0] > 200 and buf[center + 1] > 200 and buf[center + 2] > 200);
    try std.testing.expect(buf[0] < 40 and buf[1] < 40 and buf[2] < 40);
}

test "batching coalesces clear and consecutive draws into one render pass and one commit" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var r = Renderer.init(alloc) catch |err| {
        if (err == Error.NoMetalDevice) return error.SkipZigTest;
        return err;
    };
    defer r.deinit();

    const w: u32 = 64;
    const h: u32 = 64;
    try r.createRenderTarget(1, .b8g8r8a8_unorm, w, h);
    const verts = [_][2]f32{ .{ -0.9, -0.9 }, .{ 0.9, -0.9 }, .{ 0.0, 0.9 } };
    try r.createBuffer(2, @sizeOf(@TypeOf(verts)));
    try r.uploadBuffer(2, 0, std.mem.sliceAsBytes(&verts));

    const vs_src = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\n0: MOV OUT[0], IN[0]\n1: END\n";
    const fs_src = "FRAG\nDCL OUT[0], COLOR\nDCL CONST[0]\n0: MOV OUT[0], CONST[0]\n1: END\n";
    const vprog = try tgsi.parse(vs_src);
    var vmsl = try tgsi.emit(alloc, &vprog);
    defer vmsl.deinit(alloc);
    const fprog = try tgsi.parse(fs_src);
    var fmsl = try tgsi.emit(alloc, &fprog);
    defer fmsl.deinit(alloc);
    const attrs = [_]Renderer.VertexAttr{.{ .format = .float2, .offset = 0, .buffer_index = 0 }};
    const layouts = [_]Renderer.VertexLayout{.{ .slot = 0, .stride = 8 }};
    const pso = try r.buildPipeline(vmsl.source, "vs_main", fmsl.source, "fs_main", &attrs, &layouts, .bgra8Unorm, false, null, &.{});
    defer pso.release();

    const passes_before = r.render_passes_opened;
    const commits_before = r.batch_commits;

    r.beginBatch();
    try r.clearTarget(1, .{ 0.0, 0.0, 0.0, 1.0 });
    for (0..10) |i| {
        const col = [4]f32{ if (i == 9) 0.0 else 1.0, if (i == 9) 1.0 else 0.0, 0.0, 1.0 };
        try r.drawWithPipeline(1, pso, 2, 0, 3, .triangle, .{
            .fs_consts = std.mem.asBytes(&col),
        });
    }
    r.endBatch();

    // All 10 draws + initial clear coalesced into 1 render pass and 1 commit.
    try std.testing.expectEqual(@as(u64, 1), r.render_passes_opened - passes_before);
    try std.testing.expectEqual(@as(u64, 1), r.batch_commits - commits_before);

    var buf: [64 * 64 * 4]u8 = undefined;
    try r.readback(1, &buf);
    const center = ((h / 2) * w + (w / 2)) * 4;
    // Last draw painted green; corner stayed cleared black.
    try std.testing.expect(buf[center + 1] > 200 and buf[center + 2] < 40);
    try std.testing.expect(buf[0] < 40 and buf[1] < 40 and buf[2] < 40);
}

test "batching splits render pass on RT-as-sampled-texture hazard and destroys resources cleanly" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var r = Renderer.init(alloc) catch |err| {
        if (err == Error.NoMetalDevice) return error.SkipZigTest;
        return err;
    };
    defer r.deinit();

    const w: u32 = 32;
    const h: u32 = 32;
    try r.createRenderTarget(1, .b8g8r8a8_unorm, w, h);
    try r.createRenderTarget(2, .b8g8r8a8_unorm, w, h);
    const verts = [_][2]f32{ .{ -1.0, -1.0 }, .{ 3.0, -1.0 }, .{ -1.0, 3.0 } };
    try r.createBuffer(3, @sizeOf(@TypeOf(verts)));
    try r.uploadBuffer(3, 0, std.mem.sliceAsBytes(&verts));

    const vs_src = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\nDCL OUT[1], GENERIC[0]\n0: MOV OUT[0], IN[0]\n1: MOV OUT[1], IN[0]\n2: END\n";
    const fs_solid = "FRAG\nDCL OUT[0], COLOR\nIMM[0] FLT32 { 0.0, 0.0, 1.0, 1.0 }\n0: MOV OUT[0], IMM[0]\n1: END\n";
    const fs_tex = "FRAG\nDCL IN[0], GENERIC[0]\nDCL OUT[0], COLOR\nDCL SAMP[0]\n0: TEX OUT[0], IN[0], SAMP[0], 2D\n1: END\n";

    const vp = try tgsi.parse(vs_src);
    var vmsl = try tgsi.emit(alloc, &vp);
    defer vmsl.deinit(alloc);
    const fp1 = try tgsi.parse(fs_solid);
    var fmsl1 = try tgsi.emit(alloc, &fp1);
    defer fmsl1.deinit(alloc);
    const fp2 = try tgsi.parse(fs_tex);
    var fmsl2 = try tgsi.emit(alloc, &fp2);
    defer fmsl2.deinit(alloc);

    const attrs = [_]Renderer.VertexAttr{.{ .format = .float2, .offset = 0, .buffer_index = 0 }};
    const layouts = [_]Renderer.VertexLayout{.{ .slot = 0, .stride = 8 }};
    const pso_solid = try r.buildPipeline(vmsl.source, "vs_main", fmsl1.source, "fs_main", &attrs, &layouts, .bgra8Unorm, false, null, &.{});
    defer pso_solid.release();
    const pso_tex = try r.buildPipeline(vmsl.source, "vs_main", fmsl2.source, "fs_main", &attrs, &layouts, .bgra8Unorm, false, null, &.{});
    defer pso_tex.release();

    const passes_before = r.render_passes_opened;
    const commits_before = r.batch_commits;

    r.beginBatch();
    // Pass 1: paint target 1 solid blue.
    try r.clearTarget(1, .{ 0.0, 0.0, 0.0, 1.0 });
    try r.drawWithPipeline(1, pso_solid, 3, 0, 3, .triangle, .{});
    // Pass 2: sample target 1 into target 2 inside the SAME command buffer.
    try r.clearTarget(2, .{ 0.0, 0.0, 0.0, 1.0 });
    try r.drawWithPipeline(2, pso_tex, 3, 0, 3, .triangle, .{ .frag_tex = 1 });
    r.endBatch();

    try std.testing.expectEqual(@as(u64, 2), r.render_passes_opened - passes_before);
    try std.testing.expectEqual(@as(u64, 1), r.batch_commits - commits_before);

    var buf: [32 * 32 * 4]u8 = undefined;
    try r.readback(2, &buf);
    const center = ((h / 2) * w + (w / 2)) * 4;
    // Blue channel high in BGRA (index 0).
    try std.testing.expect(buf[center + 0] > 200 and buf[center + 2] < 40);

    // destroyResource must synchronize and remove targets/buffers cleanly.
    r.destroyResource(1);
    r.destroyResource(2);
    r.destroyResource(3);
    try std.testing.expect(r.getTarget(1) == null);
    try std.testing.expect(r.getTarget(2) == null);
    try std.testing.expect(r.getBuffer(3) == null);
}

test "batching resets depth-stencil state when a dss=null draw follows a depth-tested draw" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var r = Renderer.init(alloc) catch |err| {
        if (err == Error.NoMetalDevice) return error.SkipZigTest;
        return err;
    };
    defer r.deinit();

    const w: u32 = 32;
    const h: u32 = 32;
    try r.createRenderTarget(1, .b8g8r8a8_unorm, w, h);
    try r.createDepthTarget(2, w, h);
    // Triangle 0 (verts 0..3): NEAR (z=0.2); Triangle 1 (verts 3..6): FAR (z=0.8).
    const verts = [_][3]f32{
        .{ -0.9, -0.9, 0.2 }, .{ 0.9, -0.9, 0.2 }, .{ 0.0, 0.9, 0.2 },
        .{ -0.9, -0.9, 0.8 }, .{ 0.9, -0.9, 0.8 }, .{ 0.0, 0.9, 0.8 },
    };
    try r.createBuffer(3, @sizeOf(@TypeOf(verts)));
    try r.uploadBuffer(3, 0, std.mem.sliceAsBytes(&verts));

    const vs_src = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\n0: MOV OUT[0], IN[0]\n1: END\n";
    const fs_src = "FRAG\nDCL OUT[0], COLOR\nDCL CONST[0]\n0: MOV OUT[0], CONST[0]\n1: END\n";
    const vp = try tgsi.parse(vs_src);
    var vmsl = try tgsi.emit(alloc, &vp);
    defer vmsl.deinit(alloc);
    const fp = try tgsi.parse(fs_src);
    var fmsl = try tgsi.emit(alloc, &fp);
    defer fmsl.deinit(alloc);

    const attrs = [_]Renderer.VertexAttr{.{ .format = .float3, .offset = 0, .buffer_index = 0 }};
    const layouts = [_]Renderer.VertexLayout{.{ .slot = 0, .stride = 12 }};
    const pso = try r.buildPipeline(vmsl.source, "vs_main", fmsl.source, "fs_main", &attrs, &layouts, .bgra8Unorm, true, null, &.{});
    defer pso.release();
    const dss_less = r.ensureDss(.less, true) orelse return error.TestUnexpectedResult;

    const passes_before = r.render_passes_opened;
    const green = [4]f32{ 0.0, 1.0, 0.0, 1.0 };
    const red = [4]f32{ 1.0, 0.0, 0.0, 1.0 };

    r.beginBatch();
    try r.clearTarget(1, .{ 0.0, 0.0, 0.0, 1.0 });
    try r.clearDepthTarget(2, 1.0);
    // Draw 1: NEAR green with depth test LESS + depth write.
    try r.drawWithPipeline(1, pso, 3, 0, 3, .triangle, .{
        .fs_consts = std.mem.asBytes(&green),
        .depth = 2,
        .dss = dss_less,
        .vertex_start = 0,
    });
    // Draw 2: FAR red in the SAME render pass with dss = null (depth test OFF).
    // Must overwrite green with red rather than inheriting Draw 1's LESS state.
    try r.drawWithPipeline(1, pso, 3, 0, 3, .triangle, .{
        .fs_consts = std.mem.asBytes(&red),
        .depth = 2,
        .dss = null,
        .vertex_start = 3,
    });
    r.endBatch();

    try std.testing.expectEqual(@as(u64, 1), r.render_passes_opened - passes_before);

    var buf: [32 * 32 * 4]u8 = undefined;
    try r.readback(1, &buf);
    const center = ((h / 2) * w + (w / 2)) * 4;
    // Red (BGRA index 2) must win because dss=null disabled depth testing.
    try std.testing.expect(buf[center + 2] > 200 and buf[center + 1] < 40);
}

test "batching unbinds fragment texture when a frag_tex=null draw follows a textured draw" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var r = Renderer.init(alloc) catch |err| {
        if (err == Error.NoMetalDevice) return error.SkipZigTest;
        return err;
    };
    defer r.deinit();

    const w: u32 = 32;
    const h: u32 = 32;
    try r.createRenderTarget(1, .b8g8r8a8_unorm, w, h);
    try r.createSamplerTexture(2, .b8g8r8a8_unorm, 4, 4);
    var red_tex: [4 * 4 * 4]u8 = undefined;
    for (0..16) |i| {
        red_tex[i * 4 + 0] = 0; // B
        red_tex[i * 4 + 1] = 0; // G
        red_tex[i * 4 + 2] = 255; // R
        red_tex[i * 4 + 3] = 255; // A
    }
    try std.testing.expect(r.uploadTexture(2, &red_tex, 4 * 4));

    const verts = [_][2]f32{ .{ -1.0, -1.0 }, .{ 3.0, -1.0 }, .{ -1.0, 3.0 } };
    try r.createBuffer(3, @sizeOf(@TypeOf(verts)));
    try r.uploadBuffer(3, 0, std.mem.sliceAsBytes(&verts));

    const vs_src =
        \\VERT
        \\DCL IN[0]
        \\DCL OUT[0], POSITION
        \\DCL OUT[1], GENERIC[0]
        \\0: MOV OUT[0], IN[0]
        \\1: MOV OUT[1], IN[0]
        \\2: END
    ;
    const fs_tex =
        \\FRAG
        \\DCL IN[0], GENERIC[0]
        \\DCL OUT[0], COLOR
        \\DCL SAMP[0]
        \\0: TEX OUT[0], IN[0], SAMP[0], 2D
        \\1: END
    ;
    const vp = try tgsi.parse(vs_src);
    var vmsl = try tgsi.emit(alloc, &vp);
    defer vmsl.deinit(alloc);
    const fp = try tgsi.parse(fs_tex);
    var fmsl = try tgsi.emit(alloc, &fp);
    defer fmsl.deinit(alloc);

    const attrs = [_]Renderer.VertexAttr{.{ .format = .float2, .offset = 0, .buffer_index = 0 }};
    const layouts = [_]Renderer.VertexLayout{.{ .slot = 0, .stride = 8 }};
    const pso_tex = try r.buildPipeline(vmsl.source, "vs_main", fmsl.source, "fs_main", &attrs, &layouts, .bgra8Unorm, false, null, &.{});
    defer pso_tex.release();

    // Case 1: Draw 1 textured red -> Draw 2 frag_tex = null in the SAME batch/pass.
    const passes_before = r.render_passes_opened;
    r.beginBatch();
    try r.clearTarget(1, .{ 0.0, 0.0, 0.0, 1.0 });
    try r.drawWithPipeline(1, pso_tex, 3, 0, 3, .triangle, .{ .frag_tex = 2 });
    try r.drawWithPipeline(1, pso_tex, 3, 0, 3, .triangle, .{ .frag_tex = null });
    r.endBatch();

    try std.testing.expectEqual(@as(u64, 1), r.render_passes_opened - passes_before);

    var buf: [32 * 32 * 4]u8 = undefined;
    try r.readback(1, &buf);
    const center = ((h / 2) * w + (w / 2)) * 4;
    // Sampling an unbound (nil) texture in Metal produces black (0,0,0,0), not stale red.
    try std.testing.expect(buf[center + 2] < 40 and buf[center + 1] < 40 and buf[center + 0] < 40);

    // Case 2: Draw 1 textured red -> Draw 2 unknown frag_tex handle in same batch/pass.
    const passes_before2 = r.render_passes_opened;
    r.beginBatch();
    try r.clearTarget(1, .{ 0.0, 0.0, 0.0, 1.0 });
    try r.drawWithPipeline(1, pso_tex, 3, 0, 3, .triangle, .{ .frag_tex = 2 });
    try r.drawWithPipeline(1, pso_tex, 3, 0, 3, .triangle, .{ .frag_tex = 9999 });
    r.endBatch();

    try std.testing.expectEqual(@as(u64, 1), r.render_passes_opened - passes_before2);
    try r.readback(1, &buf);
    try std.testing.expect(buf[center + 2] < 40 and buf[center + 1] < 40 and buf[center + 0] < 40);
}

test "openOrReusePass preserves pending clears when an extra_color target is unknown" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var r = Renderer.init(alloc) catch |err| {
        if (err == Error.NoMetalDevice) return error.SkipZigTest;
        return err;
    };
    defer r.deinit();

    const w: u32 = 16;
    const h: u32 = 16;
    try r.createRenderTarget(1, .b8g8r8a8_unorm, w, h);
    const verts = [_][2]f32{ .{ -1.0, -1.0 }, .{ 3.0, -1.0 }, .{ -1.0, 3.0 } };
    try r.createBuffer(2, @sizeOf(@TypeOf(verts)));
    try r.uploadBuffer(2, 0, std.mem.sliceAsBytes(&verts));

    const vs_src = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\n0: MOV OUT[0], IN[0]\n1: END\n";
    const fs_src = "FRAG\nDCL OUT[0], COLOR\nIMM[0] FLT32 { 1.0, 0.0, 0.0, 1.0 }\n0: MOV OUT[0], IMM[0]\n1: END\n";
    const vp = try tgsi.parse(vs_src);
    var vmsl = try tgsi.emit(alloc, &vp);
    defer vmsl.deinit(alloc);
    const fp = try tgsi.parse(fs_src);
    var fmsl = try tgsi.emit(alloc, &fp);
    defer fmsl.deinit(alloc);
    const attrs = [_]Renderer.VertexAttr{.{ .format = .float2, .offset = 0, .buffer_index = 0 }};
    const layouts = [_]Renderer.VertexLayout{.{ .slot = 0, .stride = 8 }};
    const pso = try r.buildPipeline(vmsl.source, "vs_main", fmsl.source, "fs_main", &attrs, &layouts, .bgra8Unorm, false, null, &.{});
    defer pso.release();

    // Prime target 1 with black.
    try r.clearTarget(1, .{ 0.0, 0.0, 0.0, 1.0 });

    r.beginBatch();
    try r.clearTarget(1, .{ 0.0, 1.0, 0.0, 1.0 });
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawWithPipeline(1, pso, 2, 0, 3, .triangle, .{ .extra_color = &.{9999} }),
    );
    try std.testing.expect(r.hasPendingColorClear(1));
    r.endBatch();

    var buf: [16 * 16 * 4]u8 = undefined;
    try r.readback(1, &buf);
    // The green pending clear must survive the failed MRT draw and flush on endBatch.
    try std.testing.expect(buf[1] > 200 and buf[2] < 40 and buf[0] < 40);
}

test "openOrReusePass clamps active_pass dimensions to minimum across MRT and depth" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var r = Renderer.init(alloc) catch |err| {
        if (err == Error.NoMetalDevice) return error.SkipZigTest;
        return err;
    };
    defer r.deinit();

    try r.createRenderTarget(1, .b8g8r8a8_unorm, 64, 64);
    try r.createRenderTarget(2, .b8g8r8a8_unorm, 32, 48);
    try r.createDepthTarget(3, 48, 24);
    const verts = [_][2]f32{ .{ -1.0, -1.0 }, .{ 3.0, -1.0 }, .{ -1.0, 3.0 } };
    try r.createBuffer(4, @sizeOf(@TypeOf(verts)));
    try r.uploadBuffer(4, 0, std.mem.sliceAsBytes(&verts));

    const vs_src = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\n0: MOV OUT[0], IN[0]\n1: END\n";
    const fs_src =
        \\FRAG
        \\DCL OUT[0], COLOR[0]
        \\DCL OUT[1], COLOR[1]
        \\IMM[0] FLT32 { 0.0, 1.0, 0.0, 1.0 }
        \\0: MOV OUT[0], IMM[0]
        \\1: MOV OUT[1], IMM[0]
        \\2: END
    ;
    const vp = try tgsi.parse(vs_src);
    var vmsl = try tgsi.emit(alloc, &vp);
    defer vmsl.deinit(alloc);
    const fp = try tgsi.parse(fs_src);
    var fmsl = try tgsi.emit(alloc, &fp);
    defer fmsl.deinit(alloc);
    const attrs = [_]Renderer.VertexAttr{.{ .format = .float2, .offset = 0, .buffer_index = 0 }};
    const layouts = [_]Renderer.VertexLayout{.{ .slot = 0, .stride = 8 }};
    const extra_fmts = [_]metal.MTLPixelFormat{.bgra8Unorm};
    const pso = try r.buildPipeline(
        vmsl.source,
        "vs_main",
        fmsl.source,
        "fs_main",
        &attrs,
        &layouts,
        .bgra8Unorm,
        true,
        null,
        &extra_fmts,
    );
    defer pso.release();

    r.beginBatch();
    try r.drawWithPipeline(1, pso, 4, 0, 3, .triangle, .{
        .extra_color = &.{2},
        .depth = 3,
        .scissor = .{ .x = 0, .y = 0, .width = 16, .height = 16 },
    });
    try std.testing.expectEqual(@as(u32, 32), r.active_pass_w);
    try std.testing.expectEqual(@as(u32, 24), r.active_pass_h);
    // Resetting scissor to null in the same pass uses the clamped (32x24) bounds.
    try r.drawWithPipeline(1, pso, 4, 0, 3, .triangle, .{
        .extra_color = &.{2},
        .depth = 3,
        .scissor = null,
    });
    // Non-null scissor exceeding (32x24) or starting past pass bounds must clamp cleanly.
    try r.drawWithPipeline(1, pso, 4, 0, 3, .triangle, .{
        .extra_color = &.{2},
        .depth = 3,
        .scissor = .{ .x = 0, .y = 0, .width = 48, .height = 48 },
        .vertex_buffers = &.{
            .{ .slot = 14, .handle = 4, .offset = 0 },
            .{ .slot = 15, .handle = 4, .offset = 0 },
            .{ .slot = std.math.maxInt(u32), .handle = 4, .offset = 0 },
        },
    });
    try std.testing.expectEqual(@as(NSUInteger, 32), r.enc_state.scissor.?.width);
    try std.testing.expectEqual(@as(NSUInteger, 24), r.enc_state.scissor.?.height);
    try r.drawWithPipeline(1, pso, 4, 0, 3, .triangle, .{
        .extra_color = &.{2},
        .depth = 3,
        .scissor = .{ .x = 40, .y = 0, .width = 16, .height = 16 },
    });
    try std.testing.expectEqual(@as(NSUInteger, 0), r.enc_state.scissor.?.width);
    try std.testing.expectEqual(@as(NSUInteger, 0), r.enc_state.scissor.?.height);
    r.endBatch();

    // drawFanWithPipeline rejects overflowing guest vertex_start * vertex_stride and count.
    try std.testing.expectError(Error.UnknownTarget, r.drawFanWithPipeline(1, pso, 4, 0, 3, .{
        .extra_color = &.{2},
        .depth = 3,
        .vertex_start = 0x2000_0000,
        .vertex_stride = 12,
    }));
    try std.testing.expectError(Error.UnknownTarget, r.drawFanWithPipeline(1, pso, 4, 0, 0x5555_5558, .{
        .extra_color = &.{2},
        .depth = 3,
    }));
}

test "drawWithPipeline and drawIndexedWithPipeline validate index and buffer bounds" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var r = Renderer.init(alloc) catch |err| {
        if (err == Error.NoMetalDevice) return error.SkipZigTest;
        return err;
    };
    defer r.deinit();

    try r.createRenderTarget(1, .b8g8r8a8_unorm, 16, 16);
    const verts = [_][2]f32{ .{ -1.0, -1.0 }, .{ 1.0, -1.0 }, .{ 0.0, 1.0 } };
    const indices = [_]u32{ 0, 1, 2 };
    const colors = [_][4]f32{
        .{ 1.0, 0.0, 0.0, 1.0 },
        .{ 0.0, 1.0, 0.0, 1.0 },
        .{ 0.0, 0.0, 1.0, 1.0 },
    };
    const ubo_data = [_][4]f32{
        .{ 1.0, 1.0, 1.0, 1.0 },
        .{ 0.5, 0.5, 0.5, 1.0 },
    };
    try r.createBuffer(2, @sizeOf(@TypeOf(verts))); // 24 bytes
    try r.uploadBuffer(2, 0, std.mem.sliceAsBytes(&verts));
    try r.createBuffer(3, @sizeOf(@TypeOf(indices))); // 12 bytes
    try r.uploadBuffer(3, 0, std.mem.sliceAsBytes(&indices));
    try r.createBuffer(4, @sizeOf(@TypeOf(colors))); // 48 bytes
    try r.uploadBuffer(4, 0, std.mem.sliceAsBytes(&colors));
    try r.createBuffer(5, @sizeOf(@TypeOf(ubo_data))); // 32 bytes
    try r.uploadBuffer(5, 0, std.mem.sliceAsBytes(&ubo_data));

    const vs_src =
        \\VERT
        \\DCL IN[0]
        \\DCL IN[1]
        \\DCL OUT[0], POSITION
        \\DCL OUT[1], GENERIC[0]
        \\0: MOV OUT[0], IN[0]
        \\1: MOV OUT[1], IN[1]
        \\2: END
    ;
    const fs_src =
        \\FRAG
        \\DCL IN[0], GENERIC[0]
        \\DCL OUT[0], COLOR
        \\DCL CONST[1][0]
        \\0: MUL OUT[0], IN[0], CONST[1][0]
        \\1: END
    ;
    const vp = try tgsi.parse(vs_src);
    var vmsl = try tgsi.emit(alloc, &vp);
    defer vmsl.deinit(alloc);
    const fp = try tgsi.parse(fs_src);
    var fmsl = try tgsi.emit(alloc, &fp);
    defer fmsl.deinit(alloc);
    const attrs = [_]Renderer.VertexAttr{
        .{ .format = .float2, .offset = 0, .buffer_index = 0 },
        .{ .format = .float4, .offset = 0, .buffer_index = 1 },
    };
    const layouts = [_]Renderer.VertexLayout{
        .{ .slot = 0, .stride = 8 },
        .{ .slot = 1, .stride = 16 },
    };
    const pso = try r.buildPipeline(
        vmsl.source,
        "vs_main",
        fmsl.source,
        "fs_main",
        &attrs,
        &layouts,
        .bgra8Unorm,
        false,
        null,
        &.{},
    );
    defer pso.release();

    const valid_opts = DrawOpts{
        .vertex_stride = 8,
        .vertex_buffers = &.{.{ .slot = 1, .handle = 4, .offset = 0, .stride = 16 }},
        .ubos = &.{.{ .stage = 1, .index = 1, .handle = 5, .offset = 0 }},
    };

    // Passing controls: draw, indexed draw, fan draw, and 16-byte aligned UBO offset=16.
    try r.drawWithPipeline(1, pso, 2, 0, 3, .triangle, valid_opts);
    try r.drawWithPipeline(1, pso, 2, 0, 3, .triangle, .{
        .vertex_stride = 8,
        .vertex_buffers = &.{.{ .slot = 1, .handle = 4, .offset = 0, .stride = 16 }},
        .ubos = &.{.{ .stage = 1, .index = 1, .handle = 5, .offset = 16 }},
    });
    try r.drawIndexedWithPipeline(1, pso, 2, 0, 3, 0, 4, 3, .triangle, valid_opts);
    try r.drawFanWithPipeline(1, pso, 2, 0, 3, valid_opts);

    // OOB indexed draw: count=100 * 4 bytes > 12-byte buffer.
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawIndexedWithPipeline(1, pso, 2, 0, 3, 0, 4, 100, .triangle, valid_opts),
    );
    // Unaligned index buffer offset: offset=2 not a multiple of index_size=4.
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawIndexedWithPipeline(1, pso, 2, 0, 3, 2, 4, 1, .triangle, valid_opts),
    );
    // Primary VBO offset >= 24-byte buffer length rejected before opening pass.
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawWithPipeline(1, pso, 2, 4096, 3, .triangle, valid_opts),
    );
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawIndexedWithPipeline(1, pso, 2, 4096, 3, 0, 4, 3, .triangle, valid_opts),
    );
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawFanWithPipeline(1, pso, 2, 4096, 3, valid_opts),
    );
    // Primary VBO in-bounds offset=20 with stride=8 exceeds 24-byte VBO length.
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawWithPipeline(1, pso, 2, 20, 3, .triangle, valid_opts),
    );
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawIndexedWithPipeline(1, pso, 2, 20, 3, 0, 4, 3, .triangle, valid_opts),
    );
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawFanWithPipeline(1, pso, 2, 20, 3, valid_opts),
    );
    // Secondary VBO slot 1 OOB offset=4096, short tail offset=40+stride=16, and unknown handle.
    const oob_vb_opts = DrawOpts{
        .vertex_stride = 8,
        .vertex_buffers = &.{.{ .slot = 1, .handle = 4, .offset = 4096, .stride = 16 }},
        .ubos = &.{.{ .stage = 1, .index = 1, .handle = 5, .offset = 0 }},
    };
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawWithPipeline(1, pso, 2, 0, 3, .triangle, oob_vb_opts),
    );
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawIndexedWithPipeline(1, pso, 2, 0, 3, 0, 4, 3, .triangle, oob_vb_opts),
    );
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawFanWithPipeline(1, pso, 2, 0, 3, oob_vb_opts),
    );
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawWithPipeline(1, pso, 2, 0, 3, .triangle, .{
            .vertex_stride = 8,
            .vertex_buffers = &.{.{ .slot = 1, .handle = 4, .offset = 40, .stride = 16 }},
            .ubos = &.{.{ .stage = 1, .index = 1, .handle = 5, .offset = 0 }},
        }),
    );
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawWithPipeline(1, pso, 2, 0, 3, .triangle, .{
            .vertex_stride = 8,
            .vertex_buffers = &.{.{ .slot = 1, .handle = 9999, .offset = 0, .stride = 16 }},
            .ubos = &.{.{ .stage = 1, .index = 1, .handle = 5, .offset = 0 }},
        }),
    );
    // UBO OOB offset=4096, unaligned offset=2, aligned short tail (16+16 > 24), unknown handle.
    const oob_ubo_opts = DrawOpts{
        .vertex_stride = 8,
        .vertex_buffers = &.{.{ .slot = 1, .handle = 4, .offset = 0, .stride = 16 }},
        .ubos = &.{.{ .stage = 1, .index = 1, .handle = 5, .offset = 4096 }},
    };
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawWithPipeline(1, pso, 2, 0, 3, .triangle, oob_ubo_opts),
    );
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawIndexedWithPipeline(1, pso, 2, 0, 3, 0, 4, 3, .triangle, oob_ubo_opts),
    );
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawFanWithPipeline(1, pso, 2, 0, 3, oob_ubo_opts),
    );
    const unaligned_ubo_opts = DrawOpts{
        .vertex_stride = 8,
        .vertex_buffers = &.{.{ .slot = 1, .handle = 4, .offset = 0, .stride = 16 }},
        .ubos = &.{.{ .stage = 1, .index = 1, .handle = 5, .offset = 2 }},
    };
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawWithPipeline(1, pso, 2, 0, 3, .triangle, unaligned_ubo_opts),
    );
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawIndexedWithPipeline(1, pso, 2, 0, 3, 0, 4, 3, .triangle, unaligned_ubo_opts),
    );
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawFanWithPipeline(1, pso, 2, 0, 3, unaligned_ubo_opts),
    );
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawWithPipeline(1, pso, 2, 0, 3, .triangle, .{
            .vertex_stride = 8,
            .vertex_buffers = &.{.{ .slot = 1, .handle = 4, .offset = 0, .stride = 16 }},
            .ubos = &.{.{ .stage = 1, .index = 1, .handle = 2, .offset = 16 }},
        }),
    );
    try std.testing.expectError(
        Error.UnknownTarget,
        r.drawWithPipeline(1, pso, 2, 0, 3, .triangle, .{
            .vertex_stride = 8,
            .vertex_buffers = &.{.{ .slot = 1, .handle = 4, .offset = 0, .stride = 16 }},
            .ubos = &.{.{ .stage = 1, .index = 1, .handle = 9999, .offset = 0 }},
        }),
    );
}

test "vertex formats preserve packed colors and scaled coordinates" {
    try std.testing.expectEqual(@as(NSUInteger, 9), @backingInt(metal.MTLVertexFormat.uchar4_normalized));
    try std.testing.expectEqual(@as(NSUInteger, 16), @backingInt(metal.MTLVertexFormat.short2));
    try std.testing.expectEqual(
        metal.MTLVertexFormat.uchar4_normalized,
        Renderer.mapVertexFormat(.r8g8b8a8_unorm),
    );
    try std.testing.expectEqual(
        metal.MTLVertexFormat.short2,
        Renderer.mapVertexFormat(.r16g16_sscaled),
    );
}

test "legacy alpha and luminance textures sample through swizzle channels" {
    try std.testing.expectEqual(metal.MTLPixelFormat.r8Unorm, mapFormat(.a8_unorm));
    try std.testing.expectEqual(metal.MTLPixelFormat.r8Unorm, mapFormat(.l8_unorm));
    try std.testing.expectEqual(metal.MTLPixelFormat.rg8Unorm, mapFormat(.l8a8_unorm));
    const swizzle = swizzleForFormat(.a8_unorm) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(metal.MTLTextureSwizzle.zero, swizzle.red);
    try std.testing.expectEqual(metal.MTLTextureSwizzle.red, swizzle.alpha);
}
