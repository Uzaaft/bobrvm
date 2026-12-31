//! Translates guest virgl and Venus command streams to Metal.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const global = @import("../global.zig");
const TestCommandBuilder = @import("virgl/TestCommandBuilder.zig");

const log = std.log.scoped(.gpu);

// GL pipeline statistics (opt in with BOBRVM_GL_STATS=1). Diagnostics for the
// "guest renders but the pixels are wrong" case: they show whether guest
// textures actually reach us, and whether draws have a texture bound at all —
// an unbound sampler is the classic cause of solid-white output.
pub const stats = struct {
    var enabled_checked: bool = false;
    var enabled: bool = false;
    pub var draws: u64 = 0;
    pub var draws_with_tex: u64 = 0;
    pub var sampler_binds: u64 = 0;
    pub var tex_uploads_ok: u64 = 0;
    pub var tex_uploads_fail: u64 = 0;
    pub var shaders_created: u64 = 0;
    /// Shaders we refuse: stream-out present, or a multi-part (continued)
    /// upload we can't assemble. A dropped shader means the draw runs with a
    /// stale/missing program — a prime suspect for blank output.
    pub var shaders_dropped_so: u64 = 0;
    pub var shaders_multipart: u64 = 0;
    pub var ve_creates: u64 = 0;
    pub var ve_binds: u64 = 0;

    pub fn on() bool {
        if (!enabled_checked) {
            enabled_checked = true;
            enabled = std.c.getenv("BOBRVM_GL_STATS") != null;
        }
        return enabled;
    }

    pub fn noteDraw(has_tex: bool) void {
        if (!on()) return;
        draws += 1;
        if (has_tex) draws_with_tex += 1;
        if (draws % 200 == 0) dump();
    }

    var dump_seq: u32 = 0;
    var no_pipeline_logged: u32 = 0;
    var object_logged: u32 = 0;
    /// Per-opcode counts, and which opcodes we skipped without handling.
    /// A command carrying state we need (e.g. the vertex layout) shows up
    /// here as "unhandled" instead of vanishing silently.
    pub var opcodes: [256]u32 = @as([256]u32, @splat(0));
    pub var opcodes_unhandled: [256]u32 = @as([256]u32, @splat(0));

    pub fn noteOpcode(op: virgl.protocol.Command, unhandled: bool) void {
        if (!on()) return;
        const i: usize = @backingInt(op);
        if (i >= 256) return;
        if (unhandled) opcodes_unhandled[i] += 1 else opcodes[i] += 1;
    }

    pub fn dumpOpcodes() void {
        if (!on()) return;
        for (opcodes, 0..) |n, i| {
            const u = opcodes_unhandled[i];
            if (n == 0 and u == 0) continue;
            const op: virgl.protocol.Command = @fromBackingInt(@intCast(@as(u8, @intCast(i))));
            log.info("opcode {d} ({s}): seen={} unhandled={}", .{ i, @tagName(op), n, u });
        }
    }

    /// Log the first handful of create/bind object commands so a missing
    /// binding (e.g. vertex_elements) can be traced to the wire.
    /// Handle of the object in the create/bind currently being noted.
    pub var last_handle: u32 = 0;
    pub var creates_by_type: [16]u32 = @as([16]u32, @splat(0));
    pub var binds_by_type: [16]u32 = @as([16]u32, @splat(0));

    pub fn noteObject(kind: []const u8, obj: virgl.protocol.ObjectType, length: u16) void {
        if (!on()) return;
        const t: usize = @backingInt(obj);
        if (t < 16) {
            if (kind[0] == 'c') creates_by_type[t] += 1 else binds_by_type[t] += 1;
        }
        if (object_logged < 120) {
            object_logged += 1;
            log.info("{s}_object type={s}({d}) len={} handle={}", .{
                kind, @tagName(obj), @backingInt(obj), length, last_handle,
            });
        }
    }

    pub var submit_aborts: u64 = 0;
    var consts_logged: u32 = 0;
    var draws_traced: u32 = 0;
    var trace_checked: bool = false;
    var trace_enabled: bool = false;
    var dump_checked: bool = false;
    var dump_dir: ?[*:0]const u8 = null;

    fn traceOn() bool {
        if (!trace_checked) {
            trace_checked = true;
            trace_enabled = std.c.getenv("BOBRVM_GL_TRACE") != null;
        }
        return trace_enabled;
    }

    fn dumpDir() ?[*:0]const u8 {
        if (!dump_checked) {
            dump_checked = true;
            dump_dir = std.c.getenv("BOBRVM_DUMP_SHADERS");
        }
        return dump_dir;
    }

    /// Per-draw geometry trace (BOBRVM_GL_TRACE=1): everything needed to
    /// hand-check where a draw's vertices land. This is how wedge-shaped
    /// artifacts get attributed to a specific draw instead of guessed at.
    pub fn traceDraw(cmd: anytype, stride0: u32, offset0: u32, sc: anytype) void {
        if (!traceOn() or draws_traced >= 60) return;
        draws_traced += 1;
        log.info("draw[{d}] mode={s} indexed={} start={} count={} inst={} bias={} restart={}/{x} stride0={} off0={} scissor={},{}..{},{}", .{
            draws_traced,      @tagName(cmd.mode),
            cmd.indexed,       cmd.start,
            cmd.count,         cmd.instance_count,
            cmd.index_bias,    cmd.primitive_restart,
            cmd.restart_index, stride0,
            offset0,           sc.minx,
            sc.miny,           sc.maxx,
            sc.maxy,
        });
    }
    var draw_consts_logged: u32 = 0;

    pub fn noteConsts(stage: u32, index: u32, nwords: u16) void {
        if (!on() or consts_logged >= 8) return;
        consts_logged += 1;
        log.info("set_constant_buffer stage={} index={} words={}", .{ stage, index, nwords });
    }

    /// The uniform bytes a draw actually hands the vertex/fragment stage. An
    /// empty vs block means the shader reads garbage for CONST[] — geometry
    /// then lands at arbitrary positions (sparse single-pixel dots).
    pub fn noteDrawConsts(vs_len: usize, fs_len: usize) void {
        if (!on() or draw_consts_logged >= 6) return;
        draw_consts_logged += 1;
        log.info("draw consts: vs={} bytes fs={} bytes", .{ vs_len, fs_len });
    }

    /// A command batch that stopped decoding early. Logged loudly the first
    /// few times: everything after the failure point never happened.
    pub fn noteSubmitAbort(err: anyerror, ctx_id: u32, bytes: usize) void {
        submit_aborts += 1;
        if (submit_aborts <= 10) {
            log.warn("submit ABORTED after {} (ctx={} {} bytes) — remaining commands in this batch were DROPPED", .{ err, ctx_id, bytes });
        }
    }

    pub fn dumpObjectTypes() void {
        if (!on()) return;
        for (creates_by_type, 0..) |n, t| {
            const b = binds_by_type[t];
            if (n == 0 and b == 0) continue;
            const ot: virgl.protocol.ObjectType = @fromBackingInt(@intCast(@as(u8, @intCast(t))));
            log.info("object type {d} ({s}): created={} bound={}", .{ t, @tagName(ot), n, b });
        }
    }

    /// Record (and, for the first few, log) why a draw could not use the
    /// guest's own shaders. Falling back paints solid white, so a silent
    /// null here looks exactly like "the guest rendered nothing".
    pub fn noPipeline(reason: []const u8) ?metal.RenderPipelineState {
        if (on() and no_pipeline_logged < 8) {
            no_pipeline_logged += 1;
            log.warn("draw fell back to passthrough (paints WHITE): {s}", .{reason});
        }
        return null;
    }

    /// Write a translated shader pair to BOBRVM_DUMP_SHADERS=<dir>, capped so
    /// a long session doesn't fill the disk.
    pub fn dumpShaderPair(vs_tgsi: []const u8, vs_msl: []const u8, fs_tgsi: []const u8, fs_msl: []const u8) void {
        const dir = dumpDir() orelse return;
        if (dump_seq >= 12) return;
        const seq = dump_seq;
        dump_seq += 1;
        const io = global.io();
        var buf: [512]u8 = undefined;
        const parts = [_]struct { suffix: []const u8, body: []const u8 }{
            .{ .suffix = "vs.tgsi", .body = vs_tgsi },
            .{ .suffix = "vs.metal", .body = vs_msl },
            .{ .suffix = "fs.tgsi", .body = fs_tgsi },
            .{ .suffix = "fs.metal", .body = fs_msl },
        };
        for (parts) |part| {
            const path = std.fmt.bufPrint(&buf, "{s}/shader-{d}-{s}", .{ std.mem.span(dir), seq, part.suffix }) catch continue;
            const f = std.Io.Dir.cwd().createFile(io, path, .{}) catch continue;
            defer f.close(io);
            f.writePositionalAll(io, part.body, 0) catch {};
        }
        log.info("dumped translated shader pair {} to {s}", .{ seq, std.mem.span(dir) });
    }

    pub fn dump() void {
        log.info("gl-stats: draws={} with_tex={} sampler_binds={} tex_upload ok={} fail={} shaders ok={} drop_so={} multipart={}", .{
            draws,              draws_with_tex,
            sampler_binds,      tex_uploads_ok,
            tex_uploads_fail,   shaders_created,
            shaders_dropped_so, shaders_multipart,
        });
        log.info("gl-stats: vertex_elements created={} bound={}", .{ ve_creates, ve_binds });
        log.info("gl-stats: submit aborts={}", .{submit_aborts});
        dumpOpcodes();
        dumpObjectTypes();
    }
};

pub const virgl = @import("virgl/main.zig");
pub const metal = @import("metal.zig");
// pub const venus = @import("venus/main.zig"); // Future

// Re-export virgl types for convenience
pub const Command = virgl.Command;
pub const Decoder = virgl.Decoder;
pub const Context = virgl.Context;

/// GPU context ID.
pub const ContextId = u32;

/// Resource handle.
pub const ResourceHandle = u32;

/// Virtio-GPU command types.
pub const VirtioGpuCmd = enum(u32) {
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

    // 3D commands (virgl/venus)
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

    _,
};

/// Capset types.
pub const CapsetType = enum(u32) {
    virgl = 1,
    virgl2 = 2,
    venus = 4,
    drm = 5,
    _,
};

/// GPU resource (texture, buffer, etc.).
pub const Resource = struct {
    handle: ResourceHandle,
    target: virgl.context.ResourceTarget,
    format: virgl.protocol.Format,
    width: u32,
    height: u32,
    depth: u32,
    array_size: u32,
    last_level: u32,
    nr_samples: u32,
    flags: u32,
    bind: u32,
    // TODO: IOSurface/MTLTexture backing
};

/// GPU device managing contexts and resources.
/// Gallium PIPE_BIND_* flags relevant to resource classification (subset).
pub const PipeBind = struct {
    pub const depth_stencil: u32 = 1 << 0;
    pub const render_target: u32 = 1 << 1;
    pub const sampler_view: u32 = 1 << 3;
    pub const vertex_buffer: u32 = 1 << 4;
    pub const index_buffer: u32 = 1 << 5;
    pub const constant_buffer: u32 = 1 << 6;
};

/// Bounded cache caps to prevent guest object spam from exhausting host memory.
pub const MAX_COMPILED_SHADERS: usize = 512;
pub const MAX_CACHED_PIPELINES: usize = 1024;

/// Cached compiled Metal shader (or negative cache entry when translation or
/// Metal compilation failed).
const ShaderCacheEntry = struct {
    compiled: ?virgl.renderer.CompiledShader = null,
    stage: ?virgl.tgsi.Stage = null,
    failed: bool = false,
};

/// Identifies a translated-shader pipeline for caching. Uses per-object
/// monotonic generations so destroyed/recreated handles never collide, and
/// includes context ID, active VBO strides, and MRT attachment formats.
pub const PipelineKey = struct {
    ctx_id: u32,
    subcontext_id: u32,
    vs_gen: u64,
    fs_gen: u64,
    ve_gen: u64,
    blend_gen: u64,
    fmt: u32,
    extra_fmts_hash: u64,
    vbo_strides_hash: u64,
    has_depth: bool,
    nr_cbufs: u8,
};

const SubcontextKey = struct {
    context_id: ContextId,
    subcontext_id: u32,
};

pub const GpuDevice = struct {
    alloc: Allocator,
    contexts: std.AutoHashMap(ContextId, *Context),
    subcontexts: std.AutoHashMap(SubcontextKey, *Context),
    active_subcontexts: std.AutoHashMap(ContextId, u32),
    resources: std.AutoHashMap(ResourceHandle, Resource),
    next_ctx_id: ContextId,
    next_resource_id: ResourceHandle,
    /// Metal execution backend. Created lazily on the first 3D resource so
    /// GpuDevice construction never depends on a Metal device being present
    /// (headless CI without a GPU falls back to decode-only, as before).
    renderer: ?virgl.Renderer = null,
    /// Set once we've tried (and possibly failed) to create the renderer,
    /// so we don't retry device creation on every resource.
    renderer_tried: bool = false,
    /// True while inside `submit()`, so a lazily-created renderer joins the
    /// active command batch immediately.
    in_submit: bool = false,
    /// Device-wide cache of compiled Metal shader functions keyed by exact
    /// TGSI text (bounded by `MAX_COMPILED_SHADERS`), including negative
    /// entries for shaders that failed TGSI translation or Metal compilation.
    shader_cache: std.StringHashMap(ShaderCacheEntry) = undefined,
    /// Cache of pipelines built from translated guest shaders (bounded by
    /// `MAX_CACHED_PIPELINES`). A `null` value is a negative cache entry so
    /// failing shader/state combinations never recompile on subsequent draws.
    pipelines: std.AutoHashMap(PipelineKey, ?metal.RenderPipelineState) = undefined,
    /// 1-entry MRU pipeline cache to skip map hashing on consecutive draws
    /// sharing identical state.
    last_pipeline_key: ?PipelineKey = null,
    last_pipeline: ?metal.RenderPipelineState = null,
    /// Diagnostic counters for unit tests.
    shader_compile_attempts: u64 = 0,
    pipeline_build_attempts: u64 = 0,

    pub const Error = Allocator.Error || virgl.decoder.DecodeError;

    pub fn init(alloc: Allocator) GpuDevice {
        return .{
            .alloc = alloc,
            .contexts = std.AutoHashMap(ContextId, *Context).init(alloc),
            .subcontexts = std.AutoHashMap(SubcontextKey, *Context).init(alloc),
            .active_subcontexts = std.AutoHashMap(ContextId, u32).init(alloc),
            .resources = std.AutoHashMap(ResourceHandle, Resource).init(alloc),
            .next_ctx_id = 1,
            .next_resource_id = 1,
            .renderer = null,
            .renderer_tried = false,
            .in_submit = false,
            .shader_cache = std.StringHashMap(ShaderCacheEntry).init(alloc),
            .pipelines = std.AutoHashMap(PipelineKey, ?metal.RenderPipelineState).init(alloc),
            .last_pipeline_key = null,
            .last_pipeline = null,
        };
    }

    pub fn deinit(self: *GpuDevice) void {
        if (self.renderer) |*r| r.waitIdle();
        var ctx_iter = self.contexts.valueIterator();
        while (ctx_iter.next()) |ctx| {
            ctx.*.deinit();
        }
        self.contexts.deinit();
        var sub_iter = self.subcontexts.valueIterator();
        while (sub_iter.next()) |ctx| {
            ctx.*.deinit();
        }
        self.subcontexts.deinit();
        self.active_subcontexts.deinit();
        self.resources.deinit();
        self.clearPipelines();
        self.pipelines.deinit();
        self.clearShaderCache();
        self.shader_cache.deinit();
        if (self.renderer) |*r| r.deinit();
    }

    fn clearPipelines(self: *GpuDevice) void {
        var pit = self.pipelines.valueIterator();
        while (pit.next()) |maybe_pso| {
            if (maybe_pso.*) |p| p.release();
        }
        self.pipelines.clearRetainingCapacity();
        self.last_pipeline_key = null;
        self.last_pipeline = null;
    }

    fn clearShaderCache(self: *GpuDevice) void {
        var it = self.shader_cache.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.compiled) |c| c.release();
            self.alloc.free(entry.key_ptr.*);
        }
        self.shader_cache.clearRetainingCapacity();
    }

    fn evictContextPipelines(self: *GpuDevice, ctx_id: ContextId) void {
        if (self.pipelines.count() == 0) return;
        var to_remove: [64]PipelineKey = undefined;
        while (true) {
            var n: usize = 0;
            var it = self.pipelines.keyIterator();
            while (it.next()) |k| {
                if (k.ctx_id == ctx_id) {
                    to_remove[n] = k.*;
                    n += 1;
                    if (n == to_remove.len) break;
                }
            }
            if (n == 0) break;
            if (self.renderer) |*r| r.waitIdle();
            for (to_remove[0..n]) |k| {
                if (self.pipelines.fetchRemove(k)) |removed| {
                    if (removed.value) |pso| pso.release();
                }
            }
        }
        if (self.last_pipeline_key) |lk| {
            if (lk.ctx_id == ctx_id) {
                self.last_pipeline_key = null;
                self.last_pipeline = null;
            }
        }
    }

    fn evictShaderPipelines(self: *GpuDevice, ctx_id: ContextId, shader_gen: u64) void {
        if (shader_gen == 0 or self.pipelines.count() == 0) return;
        var to_remove: [32]PipelineKey = undefined;
        while (true) {
            var n: usize = 0;
            var it = self.pipelines.keyIterator();
            while (it.next()) |k| {
                if (k.ctx_id == ctx_id and (k.vs_gen == shader_gen or k.fs_gen == shader_gen)) {
                    to_remove[n] = k.*;
                    n += 1;
                    if (n == to_remove.len) break;
                }
            }
            if (n == 0) break;
            if (self.renderer) |*r| r.waitIdle();
            for (to_remove[0..n]) |k| {
                if (self.pipelines.fetchRemove(k)) |removed| {
                    if (removed.value) |pso| pso.release();
                }
            }
        }
        if (self.last_pipeline_key) |lk| {
            if (lk.ctx_id == ctx_id and (lk.vs_gen == shader_gen or lk.fs_gen == shader_gen)) {
                self.last_pipeline_key = null;
                self.last_pipeline = null;
            }
        }
    }

    pub fn supportsAcceleration(_: *const GpuDevice) bool {
        return true;
    }

    /// Lazily create the Metal renderer. Returns null if no Metal device is
    /// available; callers then behave as decode-only (no execution).
    fn ensureRenderer(self: *GpuDevice) ?*virgl.Renderer {
        if (self.renderer) |*r| return r;
        if (self.renderer_tried) return null;
        self.renderer_tried = true;
        self.renderer = virgl.Renderer.init(self.alloc) catch return null;
        if (self.renderer) |*r| {
            if (self.in_submit) r.beginBatch();
            return r;
        }
        return null;
    }

    /// Process a virtio-gpu control command.
    pub fn processCommand(self: *GpuDevice, cmd: VirtioGpuCmd, data: []const u8) Error!void {
        switch (cmd) {
            .ctx_create => try self.createContext(),
            .ctx_destroy => try self.destroyContext(data),
            .resource_create_3d => try self.createResource3D(data),
            .resource_unref => try self.destroyResource(data),
            .submit_3d => try self.submit3D(data),
            else => {}, // TODO: Handle other commands
        }
    }

    fn createContext(self: *GpuDevice) Error!void {
        const id = self.next_ctx_id;
        self.next_ctx_id += 1;
        try self.createContextId(id);
    }

    /// Create a context with a guest-chosen id (virtio-gpu ctx_id).
    pub fn createContextId(self: *GpuDevice, id: ContextId) Error!void {
        if (self.contexts.contains(id)) return;
        const ctx = try Context.init(self.alloc, id);
        errdefer ctx.deinit();
        try self.contexts.put(id, ctx);
        errdefer _ = self.contexts.remove(id);
        try self.active_subcontexts.put(id, 0);
    }

    /// Destroy a context by guest id.
    pub fn destroyContextId(self: *GpuDevice, id: ContextId) void {
        if (self.contexts.fetchRemove(id)) |entry| {
            self.evictContextPipelines(id);
            entry.value.deinit();
        }
        _ = self.active_subcontexts.remove(id);
        while (self.removeOneSubcontext(id)) {}
    }

    pub fn hasContext(self: *const GpuDevice, id: ContextId) bool {
        return self.contexts.contains(id);
    }

    /// Record a 3D resource created by the guest, and back it on the GPU.
    /// This is the path the virtio-gpu device actually uses.
    pub fn createResourceRecord(self: *GpuDevice, res: Resource) Error!void {
        try self.resources.put(res.handle, res);
        self.backResource(res);
    }

    pub fn removeResource(self: *GpuDevice, handle: ResourceHandle) void {
        _ = self.resources.remove(handle);
        if (self.renderer) |*r| r.destroyResource(handle);
    }

    pub fn attachResource(_: *GpuDevice, _: ContextId, _: ResourceHandle) void {}

    pub fn detachResource(_: *GpuDevice, _: ContextId, _: ResourceHandle) void {}

    /// Give a recorded resource its GPU backing: buffers → MTLBuffer (sized
    /// by width, which holds the byte size for buffer resources), render
    /// targets → MTLTexture. No-op when there is no Metal device.
    fn backResource(self: *GpuDevice, res: Resource) void {
        const r = self.ensureRenderer() orelse return;
        if (res.target == .buffer) {
            r.createBuffer(res.handle, res.width) catch {};
        } else if (res.bind & PipeBind.render_target != 0) {
            r.createRenderTarget(res.handle, res.format, res.width, if (res.height == 0) 1 else res.height) catch {};
        } else if (res.bind & PipeBind.depth_stencil != 0) {
            r.createDepthTarget(res.handle, res.width, if (res.height == 0) 1 else res.height) catch {};
        } else if (res.bind & PipeBind.sampler_view != 0) {
            r.createSamplerTexture(res.handle, res.format, res.width, if (res.height == 0) 1 else res.height) catch {};
        }
    }

    /// Upload pixel data into a texture resource (sampler textures).
    pub fn uploadToTexture(self: *GpuDevice, handle: ResourceHandle, data: []const u8, bytes_per_row: u32) bool {
        const r = self.ensureRenderer() orelse return false;
        return r.uploadTexture(handle, data, bytes_per_row);
    }

    /// Upload a sub-rect into a texture resource (transfer_to_host_3d).
    pub fn uploadToTextureRegion(
        self: *GpuDevice,
        handle: ResourceHandle,
        x: u32,
        y: u32,
        w: u32,
        h: u32,
        data: []const u8,
        bytes_per_row: u32,
    ) bool {
        const r = self.ensureRenderer() orelse return false;
        return r.uploadTextureRegion(handle, x, y, w, h, data, bytes_per_row);
    }

    /// Upload guest data into a buffer resource's MTLBuffer at `offset`.
    /// Returns false if there is no GPU-backed buffer for the handle.
    pub fn uploadToBuffer(self: *GpuDevice, handle: ResourceHandle, offset: u32, data: []const u8) bool {
        const r = if (self.renderer) |*rr| rr else return false;
        r.uploadBuffer(handle, offset, data) catch return false;
        return true;
    }

    /// The CPU-visible contents of a buffer resource's MTLBuffer, for
    /// zero-copy fills (e.g. transfer_to_host_3d copying guest backing pages
    /// straight into GPU-visible memory). Synchronizes if the buffer is still
    /// referenced by in-flight GPU work. Null if not buffer-backed.
    pub fn bufferContents(self: *GpuDevice, handle: ResourceHandle) ?[]u8 {
        const r = if (self.renderer) |*rr| rr else return null;
        return r.bufferContentsForWrite(handle);
    }

    /// Execute a virgl command buffer for a context, batching all clears and
    /// draws into a single Metal command buffer and minimal render passes.
    pub fn submit(self: *GpuDevice, ctx_id: ContextId, cmd_data: []const u8) Error!void {
        if (!self.contexts.contains(ctx_id)) return;
        const pool = metal.autoreleasePoolPush();
        defer metal.autoreleasePoolPop(pool);

        self.in_submit = true;
        if (self.renderer) |*r| r.beginBatch();
        defer {
            if (self.renderer) |*r| r.endBatch();
            self.in_submit = false;
        }

        // A decode error abandons the REST of the batch, so one unsupported
        // command silently swallows every command behind it (that is how ~60
        // object creations — blend/rasterizer/dsa/vertex_elements — went
        // missing while the draws that needed them kept coming). Surface it.
        self.processCommandBuffer(ctx_id, cmd_data) catch |err| {
            stats.noteSubmitAbort(err, ctx_id, cmd_data.len);
            return err;
        };
    }

    fn destroyContext(self: *GpuDevice, data: []const u8) Error!void {
        if (data.len < 4) return;
        const ctx_id = std.mem.readInt(u32, data[0..4], .little);
        self.destroyContextId(ctx_id);
    }

    fn createResource3D(self: *GpuDevice, data: []const u8) Error!void {
        if (data.len < 44) return;

        const handle = std.mem.readInt(u32, data[0..4], .little);
        const target = @as(virgl.context.ResourceTarget, @fromBackingInt(@intCast(data[4])));
        const format = @as(virgl.protocol.Format, @fromBackingInt(@intCast(std.mem.readInt(u32, data[8..12], .little))));
        const bind = std.mem.readInt(u32, data[12..16], .little);
        const width = std.mem.readInt(u32, data[16..20], .little);
        const height = std.mem.readInt(u32, data[20..24], .little);
        const depth = std.mem.readInt(u32, data[24..28], .little);
        const array_size = std.mem.readInt(u32, data[28..32], .little);
        const last_level = std.mem.readInt(u32, data[32..36], .little);
        const nr_samples = std.mem.readInt(u32, data[36..40], .little);
        const flags = std.mem.readInt(u32, data[40..44], .little);

        try self.resources.put(handle, .{
            .handle = handle,
            .target = target,
            .format = format,
            .width = width,
            .height = height,
            .depth = depth,
            .array_size = array_size,
            .last_level = last_level,
            .nr_samples = nr_samples,
            .flags = flags,
            .bind = bind,
        });

        // Back the resource on the GPU (buffer → MTLBuffer, RT → MTLTexture).
        self.backResource(self.resources.get(handle).?);
    }

    /// Read a rendered resource's pixels back to host memory (for scanout
    /// or verification). Returns false if there is no GPU-backed texture.
    pub fn readbackResource(self: *GpuDevice, handle: ResourceHandle, out: []u8) bool {
        const r = if (self.renderer) |*rr| rr else return false;
        r.readback(handle, out) catch return false;
        return true;
    }

    /// The IOSurfaceRef the given rendered resource presents from, if it is a
    /// presentable target backed by an IOSurface. Non-null means the scanout
    /// can be shown with no readback (the display renderer wraps this surface).
    pub fn scanoutSurfaceRef(self: *GpuDevice, handle: ResourceHandle) ?*anyopaque {
        const r = if (self.renderer) |*rr| rr else return null;
        return r.targetSurfaceRef(handle);
    }

    fn destroyResource(self: *GpuDevice, data: []const u8) Error!void {
        if (data.len < 4) return;
        const handle = std.mem.readInt(u32, data[0..4], .little);
        self.removeResource(handle);
    }

    fn submit3D(self: *GpuDevice, data: []const u8) Error!void {
        if (data.len < 8) return;

        const ctx_id = std.mem.readInt(u32, data[0..4], .little);
        // const size = std.mem.readInt(u32, data[4..8], .little);
        const cmd_data = data[8..];

        try self.submit(ctx_id, cmd_data);
    }

    /// Process a virgl command buffer.
    fn processCommandBuffer(self: *GpuDevice, context_id: ContextId, data: []const u8) Error!void {
        var ctx = self.activeContext(context_id) orelse return error.InvalidCommand;
        var dec = Decoder.init(data);

        while (dec.hasMore()) {
            const header = try dec.nextHeader();

            stats.noteOpcode(header.opcode, false);
            switch (header.opcode) {
                .nop => {},

                .create_object => {
                    const handle = try dec.decodeObjectHandle();
                    const payload = try dec.payload(header.length - 1);

                    stats.last_handle = handle;
                    stats.noteObject("create", header.object_type, header.length);
                    switch (header.object_type) {
                        .blend => try ctx.createBlendState(handle, payload),
                        .rasterizer => try ctx.createRasterizerState(handle, payload),
                        .dsa => try ctx.createDsaState(handle, payload),
                        .sampler_state => try ctx.createSamplerState(handle, payload),
                        .vertex_elements => {
                            if (stats.on()) {
                                stats.ve_creates += 1;
                                log.info("create_object vertex_elements handle={} len={}", .{ handle, header.length });
                            }
                            try ctx.createVertexElements(handle, payload);
                        },
                        .shader => {
                            // SHADER payload: [type, offset, num_tokens,
                            // so_num_outputs, <packed TGSI text words...>].
                            // Single-part shaders without stream-out only.
                            if (payload.len > 4) {
                                // virgl marks a continued upload by setting the
                                // top bit of `offset`; a non-zero offset also
                                // means "these tokens start mid-shader".
                                const offset = payload[1];
                                const so_outputs = payload[3];
                                const continued = (offset & 0x8000_0000) != 0 or (offset & 0x7fff_ffff) != 0;
                                if (stats.on()) {
                                    if (so_outputs != 0) stats.shaders_dropped_so += 1;
                                    if (continued) stats.shaders_multipart += 1;
                                    if (stats.shaders_created + stats.shaders_multipart + stats.shaders_dropped_so < 12) {
                                        log.info("shader create: handle={} type={} offset=0x{x} num_tokens={} so={} words={}", .{
                                            handle, payload[0], offset, payload[2], so_outputs, payload.len - 4,
                                        });
                                    }
                                }
                                if (so_outputs == 0) {
                                    try ctx.createShader(handle, payload[4..]);
                                    if (stats.on()) stats.shaders_created += 1;
                                }
                            }
                        },
                        .surface => {
                            // Surface create payload: [res_handle, format, ...].
                            if (payload.len >= 2) {
                                const res_handle = payload[0];
                                const fmt: virgl.protocol.Format = @fromBackingInt(@intCast(payload[1]));
                                try ctx.createSurface(handle, res_handle, fmt);
                            }
                        },
                        .sampler_view => {
                            // [res_handle, format, first/last elem, swizzle].
                            if (payload.len >= 2) {
                                const res_handle = payload[0];
                                const fmt: virgl.protocol.Format = @fromBackingInt(@intCast(payload[1]));
                                try ctx.createSamplerView(handle, res_handle, fmt);
                            }
                        },
                        else => dec.skip(header.length - 1),
                    }
                },

                .bind_object => {
                    const handle = try dec.readU32();
                    stats.last_handle = handle;
                    stats.noteObject("bind", header.object_type, header.length);
                    switch (header.object_type) {
                        .blend => ctx.bindBlendState(handle),
                        .rasterizer => ctx.bindRasterizerState(handle),
                        .dsa => ctx.bindDsaState(handle),
                        .vertex_elements => {
                            if (stats.on()) {
                                stats.ve_binds += 1;
                                log.info("bind_object vertex_elements handle={}", .{handle});
                            }
                            ctx.bindVertexElements(handle);
                        },
                        else => {},
                    }
                },

                .bind_shader => {
                    // Payload: [handle, type]. Route by the shader's captured
                    // stage rather than trusting the wire type encoding.
                    const shandle = try dec.readU32();
                    if (header.length >= 2) _ = try dec.readU32();
                    if (ctx.shaders.get(shandle)) |sh| {
                        ctx.bindShader(sh.shader_type, shandle);
                    }
                },

                .destroy_object => {
                    const handle = try dec.readU32();
                    if (header.object_type == .shader) {
                        if (ctx.shaders.get(handle)) |sh| {
                            self.evictShaderPipelines(ctx.id, sh.gen);
                        }
                    }
                    ctx.destroyObject(header.object_type, handle);
                },

                .set_viewport_state => {
                    const viewport = try virgl.decoder.Viewport.decode(&dec, header.length);
                    ctx.setViewport(0, .{
                        .scale = viewport.scale,
                        .translate = viewport.translate,
                    });
                },

                .set_framebuffer_state => {
                    const fb = try virgl.decoder.Framebuffer.decode(&dec, header.length);
                    ctx.setFramebuffer(fb);
                },

                .clear => {
                    const clear_cmd = try virgl.decoder.Clear.decode(&dec, header.length);
                    if (self.ensureRenderer()) |r| {
                        // Honor per-attachment PIPE_CLEAR_COLOR* flags so
                        // depth-only clears do not overwrite color targets.
                        const raw_flags: u32 = @bitCast(clear_cmd.flags);
                        const color_mask: u8 = @truncate((raw_flags >> 2) & 0xff);
                        const ncb: usize = @min(@max(ctx.framebuffer.nr_cbufs, 1), 8);
                        if (color_mask != 0) {
                            var cbi: usize = 0;
                            while (cbi < ncb) : (cbi += 1) {
                                if ((color_mask & (@as(u8, 1) << @intCast(cbi))) == 0) continue;
                                if (self.resolveColorTarget(ctx, cbi)) |res_handle| {
                                    r.clearTarget(res_handle, clear_cmd.color) catch {};
                                }
                            }
                        }
                        if (clear_cmd.flags.depth) {
                            if (self.resolveDepthTarget(ctx)) |dh| {
                                r.clearDepthTarget(dh, clear_cmd.depth) catch {};
                            }
                        }
                    }
                },

                .set_sampler_views => {
                    // [shader_type, start_slot, view handles...].
                    if (header.length >= 2) {
                        const shader_type = try dec.readU32();
                        const start_slot = try dec.readU32();
                        const n: u16 = header.length - 2;
                        var k: u16 = 0;
                        while (k < n) : (k += 1) {
                            const vh = try dec.readU32();
                            const slot = start_slot + k;
                            if (shader_type < 6 and slot < 16) {
                                ctx.sampler_views_bound[shader_type][slot] =
                                    if (vh == 0) null else vh;
                                if (vh != 0 and stats.on()) stats.sampler_binds += 1;
                            }
                        }
                    } else dec.skip(header.length);
                },

                .set_constant_buffer => {
                    // [shader_type, index, data words...] — a stage's inline
                    // default uniform block.
                    if (header.length >= 2) {
                        const shader_type = try dec.readU32();
                        const index = try dec.readU32();
                        const nwords: u16 = header.length - 2;
                        if (index == 0 and shader_type < 6) {
                            const words_max = virgl.Context.INLINE_CONSTANT_BYTES_MAX / 4;
                            const words_len: u16 = @intCast(@min(nwords, words_max));
                            const words = try dec.payload(words_len);
                            ctx.setConstants(shader_type, std.mem.sliceAsBytes(words));
                            // Words beyond our 4KB inline cap are dropped.
                            if (nwords > words_len) dec.skip(nwords - words_len);
                            stats.noteConsts(shader_type, index, nwords);
                        } else {
                            dec.skip(nwords);
                        }
                    } else dec.skip(header.length);
                },

                .set_uniform_buffer => {
                    // [shader_type, index, offset, length, resource_handle]
                    // — binds a buffer resource as a named UBO (GL 3.1 UBO).
                    if (header.length >= 5) {
                        const shader_type = try dec.readU32();
                        const index = try dec.readU32();
                        const offset = try dec.readU32();
                        const length = try dec.readU32();
                        const res_handle = try dec.readU32();
                        ctx.setUniformBuffer(shader_type, index, res_handle, offset, length);
                        if (header.length > 5) dec.skip(header.length - 5);
                    } else dec.skip(header.length);
                },

                .create_sub_ctx => {
                    if (header.length != 1) return error.InvalidLength;
                    const subcontext_id = try dec.readU32();
                    try self.createSubcontext(context_id, subcontext_id);
                },

                .set_sub_ctx => {
                    if (header.length != 1) return error.InvalidLength;
                    const subcontext_id = try dec.readU32();
                    ctx = self.setSubcontext(context_id, subcontext_id) orelse
                        return error.InvalidCommand;
                },

                .destroy_sub_ctx => {
                    if (header.length != 1) return error.InvalidLength;
                    const subcontext_id = try dec.readU32();
                    self.destroySubcontext(context_id, subcontext_id);
                    ctx = self.activeContext(context_id) orelse return error.InvalidCommand;
                },

                .set_index_buffer => {
                    // [handle] or [handle, index_size, offset].
                    const ihandle = try dec.readU32();
                    var idx_size: u32 = 4;
                    var idx_offset: u32 = 0;
                    if (header.length >= 3) {
                        idx_size = try dec.readU32();
                        idx_offset = try dec.readU32();
                        if (header.length > 3) dec.skip(header.length - 3);
                    }
                    ctx.setIndexBuffer(ihandle, @intCast(@min(idx_size, 4)), idx_offset);
                },

                .set_scissor_state => {
                    // [start_slot, (minx | miny<<16), (maxx | maxy<<16)] per rect.
                    if (header.length >= 3) {
                        const start_slot = try dec.readU32();
                        var i: u16 = 1;
                        var slot: u32 = start_slot;
                        while (i + 1 < header.length) : (i += 2) {
                            const lo = try dec.readU32();
                            const hi = try dec.readU32();
                            if (slot < 16) {
                                ctx.setScissor(@intCast(slot), .{
                                    .minx = @truncate(lo),
                                    .miny = @truncate(lo >> 16),
                                    .maxx = @truncate(hi),
                                    .maxy = @truncate(hi >> 16),
                                });
                            }
                            slot += 1;
                        }
                        if (header.length > i) dec.skip(header.length - i);
                    } else dec.skip(header.length);
                },

                .set_vertex_buffers => {
                    // N triples of [stride, offset, handle].
                    const n: u16 = header.length / 3;
                    var idx: u8 = 0;
                    while (idx < n) : (idx += 1) {
                        const stride = try dec.readU32();
                        const offset = try dec.readU32();
                        const vhandle = try dec.readU32();
                        ctx.setVertexBuffer(idx, vhandle, stride, offset);
                    }
                    const consumed: u16 = n * 3;
                    if (header.length > consumed) dec.skip(header.length - consumed);
                },

                .draw_vbo => {
                    const draw_cmd = try virgl.decoder.DrawVbo.decode(&dec, header.length);
                    // Route the draw: rasterize the bound vertex buffer into the
                    // bound framebuffer color target. Shading is the passthrough
                    // stand-in (solid white) until TGSI→MSL lands.
                    if (self.ensureRenderer()) |r| {
                        if (self.resolveColorTarget(ctx, 0)) |target| {
                            const vbo_handle = ctx.vbo_handles[0];
                            if (vbo_handle != 0 and draw_cmd.count > 0) {
                                const prim = virgl.Renderer.mapPrimitive(draw_cmd.mode);
                                // Per-draw state first: the pipeline needs
                                // to know whether a depth attachment exists.
                                var opts = virgl.renderer.DrawOpts{
                                    .vs_consts = ctx.constants(0),
                                    .fs_consts = ctx.constants(1),
                                };
                                // Fragment texture: bound sampler view 0
                                // (stage 1 = fragment) -> resource.
                                if (ctx.sampler_views_bound[1][0]) |view_h| {
                                    if (ctx.sampler_views.get(view_h)) |view| {
                                        opts.frag_tex = view.resource_handle;
                                    }
                                }
                                stats.noteDraw(opts.frag_tex != null);
                                stats.traceDraw(draw_cmd, ctx.vbo_strides[0], ctx.vbo_offsets[0], ctx.scissors[0]);
                                stats.noteDrawConsts(opts.vs_consts.len, opts.fs_consts.len);
                                // Depth: bound zsurf + bound DSA state.
                                opts.depth = self.resolveDepthTarget(ctx);
                                if (opts.depth != null) {
                                    if (ctx.bound.dsa) |dsa_h| {
                                        if (ctx.dsa_states.get(dsa_h)) |dsa| {
                                            if (dsa.depth_enabled) {
                                                opts.dss = r.ensureDss(
                                                    mapCompareFunc(dsa.depth_func),
                                                    dsa.depth_writemask,
                                                );
                                            }
                                        }
                                    }
                                    // No depth test wanted: drop the
                                    // attachment (PSO has no depth fmt).
                                    if (opts.dss == null) opts.depth = null;
                                }
                                // MRT: extra color targets (cbufs 1..N-1).
                                var extra_ct: [7]u32 = undefined;
                                var n_ct: usize = 0;
                                var cti: usize = 1;
                                while (cti < ctx.framebuffer.nr_cbufs and n_ct < extra_ct.len) : (cti += 1) {
                                    const eh = self.resolveColorTarget(ctx, cti) orelse break;
                                    extra_ct[n_ct] = eh;
                                    n_ct += 1;
                                }
                                opts.extra_color = extra_ct[0..n_ct];
                                opts.instance_count = @max(draw_cmd.instance_count, 1);
                                opts.vertex_start = draw_cmd.start;
                                opts.vertex_stride = ctx.vbo_strides[0];
                                // Named UBO bindings (vertex stage 0 + fragment
                                // stage 1, dims 1..15) → buffer(1+dim), using
                                // active bitmasks to skip scanning 30 slots.
                                var ubo_binds: [30]virgl.renderer.UboBind = undefined;
                                var n_ubo: usize = 0;
                                inline for (.{ 0, 1 }) |stage| {
                                    var mask: u16 = ctx.ubo_mask[stage] & 0xFFFE;
                                    while (mask != 0 and n_ubo < ubo_binds.len) {
                                        const d: u4 = @intCast(@ctz(mask));
                                        mask &= mask - 1;
                                        ubo_binds[n_ubo] = .{
                                            .stage = stage,
                                            .index = d,
                                            .handle = ctx.ubo_handles[stage][d],
                                            .offset = ctx.ubo_offsets[stage][d],
                                        };
                                        n_ubo += 1;
                                    }
                                }
                                opts.ubos = ubo_binds[0..n_ubo];
                                // Active vertex-buffer slots via vbo_mask.
                                // Metal hard-caps vertex buffer indices at 30
                                // (VERTEX_BUFFER_BASE = 17 => guest slots 0..13).
                                var vb_binds: [virgl.renderer.MAX_VERTEX_BUFFER_SLOTS]virgl.renderer.VertexBufferBind = undefined;
                                var n_vb: usize = 0;
                                {
                                    var vmask: u16 = ctx.vbo_mask & 0x3FFF;
                                    while (vmask != 0 and n_vb < vb_binds.len) {
                                        const slot: u4 = @intCast(@ctz(vmask));
                                        vmask &= vmask - 1;
                                        vb_binds[n_vb] = .{
                                            .slot = slot,
                                            .handle = ctx.vbo_handles[slot],
                                            .offset = ctx.vbo_offsets[slot],
                                            .stride = ctx.vbo_strides[slot],
                                        };
                                        n_vb += 1;
                                    }
                                }
                                opts.vertex_buffers = vb_binds[0..n_vb];
                                // Scissor rectangles remain live Gallium state
                                // even while rasterizer scissoring is disabled.
                                // Only apply when the bound rasterizer enables
                                // scissoring, preventing stale scissor clipping.
                                const scissor_enabled = if (ctx.bound.rasterizer) |rast_handle|
                                    if (ctx.rasterizer_states.get(rast_handle)) |rast|
                                        rast.scissor
                                    else
                                        false
                                else
                                    false;
                                if (scissor_enabled) {
                                    if (r.getTarget(target)) |tgt| {
                                        const sc = ctx.scissors[0];
                                        const th: u32 = tgt.height;
                                        const tw: u32 = tgt.width;
                                        if (sc.maxx > sc.minx and sc.maxy > sc.miny and
                                            !(sc.minx == 0 and sc.miny == 0 and sc.maxx >= tw and sc.maxy >= th))
                                        {
                                            // Y IS flipped: virgl scissors are GL
                                            // window coords (origin bottom-left) and
                                            // the target is top-left.
                                            const x = @min(@as(u32, sc.minx), tw);
                                            const w = @min(@as(u32, sc.maxx), tw) - x;
                                            const top = if (th > sc.maxy) th - @as(u32, sc.maxy) else 0;
                                            const h = @min(@as(u32, sc.maxy) - @as(u32, sc.miny), th - top);
                                            if (w > 0 and h > 0) opts.scissor = .{
                                                .x = x,
                                                .y = top,
                                                .width = w,
                                                .height = h,
                                            };
                                        }
                                    }
                                }
                                if (self.getOrBuildPipeline(context_id, ctx, r, target, opts.depth != null)) |pso| {
                                    if (!draw_cmd.indexed and virgl.Renderer.needsFanExpansion(draw_cmd.mode)) {
                                        // GL fans/polygons need index expansion
                                        // (Metal has no fan primitive).
                                        r.drawFanWithPipeline(
                                            target,
                                            pso,
                                            vbo_handle,
                                            ctx.vbo_offsets[0],
                                            draw_cmd.count,
                                            opts,
                                        ) catch {};
                                    } else if (draw_cmd.indexed and ctx.index_buffer != 0) {
                                        if (std.math.mul(u32, draw_cmd.start, ctx.index_size)) |start_bytes| {
                                            if (std.math.add(u32, ctx.index_offset, start_bytes)) |idx_offset| {
                                                r.drawIndexedWithPipeline(
                                                    target,
                                                    pso,
                                                    vbo_handle,
                                                    ctx.vbo_offsets[0],
                                                    ctx.index_buffer,
                                                    idx_offset,
                                                    ctx.index_size,
                                                    draw_cmd.count,
                                                    prim,
                                                    opts,
                                                ) catch {};
                                            } else |_| {}
                                        } else |_| {}
                                    } else {
                                        r.drawWithPipeline(target, pso, vbo_handle, ctx.vbo_offsets[0], draw_cmd.count, prim, opts) catch {};
                                    }
                                } else {
                                    // Passthrough fallback (no bound shaders yet).
                                    r.drawTargetFromBuffer(
                                        target,
                                        vbo_handle,
                                        ctx.vbo_offsets[0],
                                        draw_cmd.count,
                                        prim,
                                        .{ 1.0, 1.0, 1.0, 1.0 },
                                    ) catch {};
                                }
                            }
                        }
                    }
                },

                else => {
                    stats.noteOpcode(header.opcode, true);
                    dec.skip(header.length);
                },
            }
        }
    }

    fn activeContext(self: *GpuDevice, context_id: ContextId) ?*Context {
        const subcontext_id = self.active_subcontexts.get(context_id) orelse return null;
        if (subcontext_id == 0) return self.contexts.get(context_id);
        return self.subcontexts.get(.{
            .context_id = context_id,
            .subcontext_id = subcontext_id,
        });
    }

    fn createSubcontext(
        self: *GpuDevice,
        context_id: ContextId,
        subcontext_id: u32,
    ) Error!void {
        if (subcontext_id == 0) return;
        const key = SubcontextKey{
            .context_id = context_id,
            .subcontext_id = subcontext_id,
        };
        if (self.subcontexts.contains(key)) return;

        const ctx = try Context.init(self.alloc, subcontext_id);
        errdefer ctx.deinit();
        try self.subcontexts.put(key, ctx);
    }

    fn setSubcontext(
        self: *GpuDevice,
        context_id: ContextId,
        subcontext_id: u32,
    ) ?*Context {
        const ctx = if (subcontext_id == 0)
            self.contexts.get(context_id)
        else
            self.subcontexts.get(.{
                .context_id = context_id,
                .subcontext_id = subcontext_id,
            });
        if (ctx == null) return null;
        const active = self.active_subcontexts.getPtr(context_id) orelse return null;
        active.* = subcontext_id;
        return ctx;
    }

    fn destroySubcontext(
        self: *GpuDevice,
        context_id: ContextId,
        subcontext_id: u32,
    ) void {
        if (subcontext_id == 0) return;
        const key = SubcontextKey{
            .context_id = context_id,
            .subcontext_id = subcontext_id,
        };
        const removed = self.subcontexts.fetchRemove(key) orelse return;
        self.evictContextPipelines(context_id);
        removed.value.deinit();
        const active = self.active_subcontexts.getPtr(context_id) orelse return;
        if (active.* == subcontext_id) active.* = 0;
    }

    fn removeOneSubcontext(self: *GpuDevice, context_id: ContextId) bool {
        var iterator = self.subcontexts.iterator();
        while (iterator.next()) |entry| {
            if (entry.key_ptr.context_id != context_id) continue;
            const key = entry.key_ptr.*;
            const removed = self.subcontexts.fetchRemove(key) orelse unreachable;
            removed.value.deinit();
            return true;
        }
        return false;
    }

    /// Resolve color attachment `index` of the context's bound framebuffer
    /// to the underlying resource handle: framebuffer cbuf → surface object →
    /// surface.resource_handle. Returns null if unbound.
    fn resolveColorTarget(self: *GpuDevice, ctx: *Context, index: usize) ?ResourceHandle {
        _ = self;
        if (index >= ctx.framebuffer.cbufs.len) return null;
        const surf_handle = ctx.framebuffer.cbufs[index] orelse return null;
        const surface = ctx.surfaces.get(surf_handle) orelse return null;
        return surface.resource_handle;
    }

    /// Resolve the bound framebuffer's depth surface to its resource, if
    /// the resource has a Metal depth texture.
    fn resolveDepthTarget(self: *GpuDevice, ctx: *Context) ?ResourceHandle {
        const zsurf = ctx.framebuffer.zsurf orelse return null;
        const surface = ctx.surfaces.get(zsurf) orelse return null;
        const r = if (self.renderer) |*rr| rr else return null;
        if (!r.depth_targets.contains(surface.resource_handle)) return null;
        return surface.resource_handle;
    }

    /// Gallium PIPE_FUNC_* -> Metal compare function.
    fn mapCompareFunc(f: virgl.protocol.CompareFunc) metal.MTLCompareFunction {
        return switch (f) {
            .never => .never,
            .less => .less,
            .equal => .equal,
            .lequal => .lessEqual,
            .greater => .greater,
            .notequal => .notEqual,
            .gequal => .greaterEqual,
            .always => .always,
        };
    }

    /// Gallium PIPE_BLENDFACTOR_* -> MTLBlendFactor integer.
    fn mapBlendFactor(f: virgl.protocol.BlendFactor) metal.NSUInteger {
        return switch (f) {
            .zero => 0,
            .one => 1,
            .src_color => 2,
            .inv_src_color => 3,
            .src_alpha => 4,
            .inv_src_alpha => 5,
            .dst_color => 6,
            .inv_dst_color => 7,
            .dst_alpha => 8,
            .inv_dst_alpha => 9,
            .src_alpha_saturate => 10,
            .const_color => 11,
            .inv_const_color => 12,
            .const_alpha => 13,
            .inv_const_alpha => 14,
            .src1_color => 15,
            .inv_src1_color => 16,
            .src1_alpha => 17,
            .inv_src1_alpha => 18,
            else => 1, // unknown -> one
        };
    }

    /// Gallium PIPE_BLEND_* -> MTLBlendOperation integer.
    fn mapBlendOp(f: virgl.protocol.BlendFunc) metal.NSUInteger {
        return switch (f) {
            .add => 0,
            .subtract => 1,
            .reverse_subtract => 2,
            .min => 3,
            .max => 4,
            else => 0,
        };
    }

    /// Resolve the context's bound blend state (RT0) to a BlendDesc.
    fn resolveBlend(ctx: *Context) ?virgl.renderer.BlendDesc {
        const bh = ctx.bound.blend orelse return null;
        const bs = ctx.blend_states.get(bh) orelse return null;
        const rt = bs.rt[0];
        return .{
            .enabled = rt.blend_enable,
            .rgb_op = mapBlendOp(rt.rgb_func),
            .alpha_op = mapBlendOp(rt.alpha_func),
            .src_rgb = mapBlendFactor(rt.rgb_src_factor),
            .dst_rgb = mapBlendFactor(rt.rgb_dst_factor),
            .src_alpha = mapBlendFactor(rt.alpha_src_factor),
            .dst_alpha = mapBlendFactor(rt.alpha_dst_factor),
            .write_mask = rt.color_mask,
        };
    }

    fn hashActiveVboStrides(ctx: *const Context) u64 {
        var h = std.hash.Wyhash.init(0);
        var mask: u16 = ctx.vbo_mask & 0x3FFF;
        while (mask != 0) {
            const slot: u4 = @intCast(@ctz(mask));
            mask &= mask - 1;
            const entry = [2]u32{ slot, ctx.vbo_strides[slot] };
            h.update(std.mem.asBytes(&entry));
        }
        return h.final();
    }

    fn hashExtraFormats(extra: []const metal.MTLPixelFormat) u64 {
        if (extra.len == 0) return 0;
        var h = std.hash.Wyhash.init(0);
        for (extra) |f| {
            const v: u32 = @intCast(@backingInt(f));
            h.update(std.mem.asBytes(&v));
        }
        return h.final();
    }

    /// Look up or compile a TGSI shader into a cached Metal library/function.
    /// Negative-caches failed compilations so broken or unsupported shaders
    /// never re-invoke TGSI translation or Metal's compiler on later draws.
    /// Rejects shaders whose TGSI stage does not match `expected_stage`.
    fn getOrCompileShader(
        self: *GpuDevice,
        r: *virgl.Renderer,
        tgsi_text: []const u8,
        expected_stage: virgl.tgsi.Stage,
    ) ?metal.Function {
        if (self.shader_cache.get(tgsi_text)) |entry| {
            if (entry.failed or entry.stage != expected_stage) return null;
            return if (entry.compiled) |c| c.func else null;
        }

        // Bound cache size against malicious guest shader spam.
        if (self.shader_cache.count() >= MAX_COMPILED_SHADERS) {
            r.waitIdle();
            self.clearPipelines();
            self.clearShaderCache();
        }

        self.shader_compile_attempts += 1;
        const owned_key = self.alloc.dupe(u8, tgsi_text) catch return null;
        errdefer self.alloc.free(owned_key);

        var msl = self.translateShader(tgsi_text) catch |err| {
            log.warn("shader TGSI translation FAILED: {}", .{err});
            self.shader_cache.put(owned_key, .{ .failed = true }) catch {
                self.alloc.free(owned_key);
            };
            return null;
        };
        defer msl.deinit(self.alloc);

        if (msl.stage != expected_stage) {
            self.alloc.free(owned_key);
            return null;
        }

        const entry_name: [*:0]const u8 = if (msl.stage == .vertex) "vs_main" else "fs_main";
        const compiled = r.compileShaderFunction(msl.source, entry_name) catch |err| {
            log.warn("shader Metal compile FAILED: {}", .{err});
            self.shader_cache.put(owned_key, .{ .failed = true }) catch {
                self.alloc.free(owned_key);
            };
            return null;
        };

        self.shader_cache.put(owned_key, .{
            .compiled = compiled,
            .stage = msl.stage,
            .failed = false,
        }) catch {
            compiled.release();
            self.alloc.free(owned_key);
            return null;
        };
        return compiled.func;
    }

    /// Build (or fetch from cache) a real Metal pipeline from the context's
    /// currently bound vertex/fragment shaders and vertex_elements, targeting
    /// `target_handle`'s format. Returns null if anything needed is missing or
    /// translation fails, in which case the caller uses the passthrough.
    fn getOrBuildPipeline(
        self: *GpuDevice,
        context_id: ContextId,
        ctx: *Context,
        r: *virgl.Renderer,
        target_handle: ResourceHandle,
        has_depth: bool,
    ) ?metal.RenderPipelineState {
        const vs_h = ctx.bound.vs orelse return stats.noPipeline("no bound vs");
        const fs_h = ctx.bound.fs orelse return stats.noPipeline("no bound fs");
        // NOTE: niri's vertex shaders DO declare attributes (IN[0]/IN[1] ->
        // [[attribute(0/1)]]), so a pipeline without a vertex descriptor is
        // rejected by Metal. Building one anyway just fails ~145x per frame,
        // so keep requiring the vertex_elements object and report its absence.
        const ve_h = ctx.bound.vertex_elements orelse
            return stats.noPipeline("no bound vertex_elements (VS uses attributes)");
        const target = r.getTarget(target_handle) orelse return stats.noPipeline("no metal target");

        // Extra MRT color-attachment formats (cbufs 1..nr_cbufs-1).
        var extra_fmt: [7]metal.MTLPixelFormat = undefined;
        var n_extra: usize = 0;
        var ci: usize = 1;
        while (ci < ctx.framebuffer.nr_cbufs and n_extra < extra_fmt.len) : (ci += 1) {
            const eh = self.resolveColorTarget(ctx, ci) orelse break;
            const et = r.getTarget(eh) orelse break;
            extra_fmt[n_extra] = et.format;
            n_extra += 1;
        }

        const key = PipelineKey{
            .ctx_id = context_id,
            .subcontext_id = ctx.id,
            .vs_gen = ctx.bound_vs_gen,
            .fs_gen = ctx.bound_fs_gen,
            .ve_gen = ctx.bound_ve_gen,
            .blend_gen = ctx.bound_blend_gen,
            .fmt = @intCast(@backingInt(target.format)),
            .extra_fmts_hash = hashExtraFormats(extra_fmt[0..n_extra]),
            .vbo_strides_hash = hashActiveVboStrides(ctx),
            .has_depth = has_depth,
            .nr_cbufs = @intCast(1 + n_extra),
        };

        // 1-entry MRU fast path for consecutive draws with identical state.
        if (self.last_pipeline_key) |lk| {
            if (std.meta.eql(lk, key)) return self.last_pipeline;
        }

        if (self.pipelines.get(key)) |maybe_pso| {
            self.last_pipeline_key = key;
            self.last_pipeline = maybe_pso;
            return maybe_pso;
        }

        // Bound cache size against guest permutation spam.
        if (self.pipelines.count() >= MAX_CACHED_PIPELINES) {
            r.waitIdle();
            self.clearPipelines();
        }

        const vs = ctx.shaders.get(vs_h) orelse return stats.noPipeline("vs handle not in shader table");
        const fs = ctx.shaders.get(fs_h) orelse return stats.noPipeline("fs handle not in shader table");
        const vs_text = vs.tgsi_text orelse return stats.noPipeline("vs has no tgsi text");
        const fs_text = fs.tgsi_text orelse return stats.noPipeline("fs has no tgsi text");
        const ve = ctx.vertex_elements.get(ve_h) orelse return stats.noPipeline("ve handle not in table");

        self.pipeline_build_attempts += 1;
        const pso_opt: ?metal.RenderPipelineState = self.buildTranslatedPipeline(
            r,
            vs_text,
            fs_text,
            ve,
            ctx,
            target.format,
            has_depth,
            extra_fmt[0..n_extra],
        ) catch |err| blk: {
            log.warn("translated pipeline build FAILED: {}", .{err});
            _ = stats.noPipeline("pipeline build error");
            break :blk null;
        };

        // Cache both successes AND failures (null = negative cache entry) so a
        // failing shader/layout combination never recompiles on every draw.
        self.pipelines.put(key, pso_opt) catch {
            if (pso_opt) |p| p.release();
            return null;
        };
        self.last_pipeline_key = key;
        self.last_pipeline = pso_opt;
        return pso_opt;
    }

    fn buildTranslatedPipeline(
        self: *GpuDevice,
        r: *virgl.Renderer,
        vs_text: []const u8,
        fs_text: []const u8,
        ve: virgl.state.VertexElementsState,
        ctx: *Context,
        format: metal.MTLPixelFormat,
        has_depth: bool,
        extra_formats: []const metal.MTLPixelFormat,
    ) !metal.RenderPipelineState {
        // Optional shader pair dump (only when BOBRVM_DUMP_SHADERS is set).
        if (stats.dumpDir() != null) {
            if (self.translateShader(vs_text)) |vmsl_tmp| {
                var vmsl = vmsl_tmp;
                defer vmsl.deinit(self.alloc);
                if (self.translateShader(fs_text)) |fmsl_tmp| {
                    var fmsl = fmsl_tmp;
                    defer fmsl.deinit(self.alloc);
                    stats.dumpShaderPair(vs_text, vmsl.source, fs_text, fmsl.source);
                } else |_| {}
            } else |_| {}
        }

        const vfn = self.getOrCompileShader(r, vs_text, .vertex) orelse return error.ShaderCompileFailed;
        // Retain `vfn` locally across the `fs_text` lookup so a shader_cache
        // eviction during FS compilation cannot free `vfn` before PSO creation.
        metal.retainObj(vfn.ptr);
        defer vfn.release();
        const ffn = self.getOrCompileShader(r, fs_text, .fragment) orelse return error.ShaderCompileFailed;
        metal.retainObj(ffn.ptr);
        defer ffn.release();

        // Vertex layout from vertex_elements. Each element names the
        // vertex-buffer SLOT it reads from and may advance per-instance.
        var attrs: [16]virgl.Renderer.VertexAttr = undefined;
        var layouts: [16]virgl.Renderer.VertexLayout = undefined;
        var n_layouts: usize = 0;
        const n = @min(ve.count, 16);
        for (0..n) |i| {
            const el = ve.elements[i];
            const slot: u32 = el.vertex_buffer_index;
            // Metal hard-caps buffer indices at 30 and ABORTS the process on
            // violation; with our base of 17 that allows guest slots 0..13.
            // Fail the pipeline (visible fallback) instead of crashing.
            if (slot >= virgl.renderer.MAX_VERTEX_BUFFER_SLOTS or
                virgl.renderer.vertexBufferIndex(slot) > virgl.renderer.MAX_METAL_BUFFER_INDEX)
            {
                return error.PipelineCreateFailed;
            }
            attrs[i] = .{
                .format = virgl.Renderer.mapVertexFormat(el.src_format),
                .offset = el.src_offset,
                .buffer_index = slot,
            };
            // One layout entry per distinct slot.
            var seen = false;
            for (layouts[0..n_layouts]) |l| {
                if (l.slot == slot) {
                    seen = true;
                    break;
                }
            }
            if (!seen and n_layouts < layouts.len and slot < ctx.vbo_strides.len) {
                layouts[n_layouts] = .{
                    .slot = slot,
                    .stride = ctx.vbo_strides[slot],
                    .instance_divisor = el.instance_divisor,
                };
                n_layouts += 1;
            }
        }
        return r.buildPipelineFromFunctions(
            vfn,
            ffn,
            attrs[0..n],
            layouts[0..n_layouts],
            format,
            has_depth,
            resolveBlend(ctx),
            extra_formats,
        );
    }

    noinline fn translateShader(self: *GpuDevice, text: []const u8) !virgl.tgsi.Msl {
        var program: virgl.tgsi.Program = undefined;
        try virgl.tgsi.parseInto(&program, text);
        return virgl.tgsi.emit(self.alloc, &program);
    }

    /// Get a context by ID.
    pub fn getContext(self: *GpuDevice, id: ContextId) ?*Context {
        return self.contexts.get(id);
    }

    /// Get a resource by handle.
    pub fn getResource(self: *GpuDevice, handle: ResourceHandle) ?*Resource {
        return self.resources.getPtr(handle);
    }
};

// =============================================================================
// Tests
// =============================================================================

test "GpuDevice init and context creation" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    var gpu = GpuDevice.init(std.testing.allocator);
    defer gpu.deinit();

    try gpu.processCommand(.ctx_create, &.{});
    try std.testing.expectEqual(@as(usize, 1), gpu.contexts.count());
}

test "createResourceRecord backs a buffer on the GPU and round-trips upload" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    // The real virtio path: cmdResourceCreate3D → createResourceRecord.
    try gpu.createResourceRecord(.{
        .handle = 5,
        .target = .buffer,
        .format = .none,
        .width = 256, // buffers encode byte size in width
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.vertex_buffer,
    });

    if (gpu.renderer == null) return error.SkipZigTest;

    // Upload guest bytes and read them straight back out of GPU memory.
    const data = [_]u8{ 0xde, 0xad, 0xbe, 0xef, 0x01, 0x02, 0x03, 0x04 };
    try std.testing.expect(gpu.uploadToBuffer(5, 16, &data));

    const contents = gpu.bufferContents(5) orelse return error.TestUnexpectedResult;
    try std.testing.expect(contents.len >= 256);
    try std.testing.expectEqualSlices(u8, &data, contents[16 .. 16 + data.len]);
}

test "GpuDevice renders with translated guest shaders end to end" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    const rt: u32 = 10;
    const buf: u32 = 30;

    try gpu.createResourceRecord(.{
        .handle = rt,
        .target = .texture_2d,
        .format = .b8g8r8a8_unorm,
        .width = 64,
        .height = 64,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.render_target,
    });
    try gpu.createResourceRecord(.{
        .handle = buf,
        .target = .buffer,
        .format = .none,
        .width = 24,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.vertex_buffer,
    });
    if (gpu.renderer == null) return error.SkipZigTest;

    const verts = [_][2]f32{ .{ -0.9, -0.9 }, .{ 0.9, -0.9 }, .{ 0.0, 0.9 } };
    const vb: [*]const u8 = @ptrCast(&verts);
    try std.testing.expect(gpu.uploadToBuffer(buf, 0, vb[0..@sizeOf(@TypeOf(verts))]));
    try gpu.createContextId(1);

    const vs_text = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\n0: MOV OUT[0], IN[0]\n1: END\n";
    // Fragment shader outputs solid RED — distinguishes real shading from the
    // passthrough (which is white).
    const fs_text = "FRAG\nDCL OUT[0], COLOR\nIMM[0] FLT32 { 1.0000, 0.0000, 0.0000, 1.0000}\n0: MOV OUT[0], IMM[0]\n1: END\n";

    var storage: [512]u32 = undefined;
    var b = TestCommandBuilder{ .buf = &storage };
    b.shader(50, vs_text);
    b.shader(51, fs_text);
    // vertex_elements: 1 element {src_offset 0, buffer 0, format r32g32_float}
    b.cmd(1, 5, 5);
    b.w(52);
    b.w(0);
    b.w(0);
    b.w(0); // buffer index 0 (real wire order: offset, divisor, buffer, format)
    b.w(@backingInt(virgl.protocol.Format.r32g32_float));
    // bind_shader vs, fs
    b.cmd(31, 0, 2);
    b.w(50);
    b.w(0);
    b.cmd(31, 0, 2);
    b.w(51);
    b.w(0);
    // bind_object vertex_elements
    b.cmd(2, 5, 1);
    b.w(52);
    // create surface
    b.cmd(1, 8, 3);
    b.w(60);
    b.w(rt);
    b.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    // set_framebuffer
    b.cmd(5, 0, 3);
    b.w(1);
    b.w(0);
    b.w(60);
    // set_vertex_buffers [stride, offset, handle]
    b.cmd(6, 0, 3);
    b.w(8);
    b.w(0);
    b.w(buf);
    // clear black
    b.cmd(7, 0, 8);
    b.w(4);
    b.f(0.0);
    b.f(0.0);
    b.f(0.0);
    b.f(1.0);
    b.w(0);
    b.w(0);
    b.w(0);
    // draw_vbo triangles,3
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);

    try gpu.submit(1, std.mem.sliceAsBytes(storage[0..b.i]));

    var px: [64 * 64 * 4]u8 = undefined;
    try std.testing.expect(gpu.readbackResource(rt, &px));
    const center = ((32 * 64) + 32) * 4;
    // RED (BGRA): B<40, G<40, R>200 — passthrough would be white (all >200).
    try std.testing.expect(px[center + 2] > 200); // R
    try std.testing.expect(px[center + 1] < 40); // G
    try std.testing.expect(px[center + 0] < 40); // B
    try std.testing.expect(px[0] < 40 and px[1] < 40 and px[2] < 40); // corner black
}

test "GpuDevice draws indexed with uniform constants (buffer(1) binding)" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    const rt: u32 = 10;
    const vbuf: u32 = 30;
    const ibuf: u32 = 31;

    try gpu.createResourceRecord(.{
        .handle = rt,
        .target = .texture_2d,
        .format = .b8g8r8a8_unorm,
        .width = 64,
        .height = 64,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.render_target,
    });
    try gpu.createResourceRecord(.{
        .handle = vbuf,
        .target = .buffer,
        .format = .none,
        .width = 32,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.vertex_buffer,
    });
    try gpu.createResourceRecord(.{
        .handle = ibuf,
        .target = .buffer,
        .format = .none,
        .width = 12,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.index_buffer,
    });
    if (gpu.renderer == null) return error.SkipZigTest;

    // Vertex 0 is a decoy: a non-indexed draw of the first 3 vertices
    // would use it and produce a sliver, not a center-covering triangle.
    const verts = [_][2]f32{ .{ 10.0, 10.0 }, .{ -0.9, -0.9 }, .{ 0.9, -0.9 }, .{ 0.0, 0.9 } };
    const vb: [*]const u8 = @ptrCast(&verts);
    try std.testing.expect(gpu.uploadToBuffer(vbuf, 0, vb[0..@sizeOf(@TypeOf(verts))]));
    // Indices select vertices 1,2,3 (u32).
    const indices = [_]u32{ 1, 2, 3 };
    const ib: [*]const u8 = @ptrCast(&indices);
    try std.testing.expect(gpu.uploadToBuffer(ibuf, 0, ib[0..@sizeOf(@TypeOf(indices))]));
    try gpu.createContextId(1);

    const vs_text = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\n0: MOV OUT[0], IN[0]\n1: END\n";
    // Fragment color comes from CONST[0] — proves the inline constant
    // block reaches the shader via buffer(1).
    const fs_text = "FRAG\nDCL OUT[0], COLOR\nDCL CONST[0]\n0: MOV OUT[0], CONST[0]\n1: END\n";

    var storage: [512]u32 = undefined;
    var b = TestCommandBuilder{ .buf = &storage };
    b.shader(50, vs_text);
    b.shader(51, fs_text);
    b.cmd(1, 5, 5); // vertex_elements
    b.w(52);
    b.w(0);
    b.w(0);
    b.w(0); // buffer index 0 (real wire order: offset, divisor, buffer, format)
    b.w(@backingInt(virgl.protocol.Format.r32g32_float));
    b.cmd(31, 0, 2); // bind vs
    b.w(50);
    b.w(0);
    b.cmd(31, 0, 2); // bind fs
    b.w(51);
    b.w(0);
    b.cmd(2, 5, 1); // bind vertex_elements
    b.w(52);
    b.cmd(1, 8, 3); // surface
    b.w(60);
    b.w(rt);
    b.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    b.cmd(5, 0, 3); // set_framebuffer
    b.w(1);
    b.w(0);
    b.w(60);
    b.cmd(6, 0, 3); // set_vertex_buffers
    b.w(8);
    b.w(0);
    b.w(vbuf);
    // set_constant_buffer: FRAGMENT stage (1), index 0, GREEN
    b.cmd(12, 0, 6);
    b.w(1);
    b.w(0);
    b.f(0.0);
    b.f(1.0);
    b.f(0.0);
    b.f(1.0);
    // set_index_buffer: [handle, index_size, offset]
    b.cmd(11, 0, 3);
    b.w(ibuf);
    b.w(4);
    b.w(0);
    // clear black
    b.cmd(7, 0, 8);
    b.w(4);
    b.f(0.0);
    b.f(0.0);
    b.f(0.0);
    b.f(1.0);
    b.w(0);
    b.w(0);
    b.w(0);
    // draw_vbo indexed: start=0, count=3, triangles, indexed=1
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    b.w(1); // indexed
    for (0..8) |_| b.w(0);

    try gpu.submit(1, std.mem.sliceAsBytes(storage[0..b.i]));

    var px: [64 * 64 * 4]u8 = undefined;
    try std.testing.expect(gpu.readbackResource(rt, &px));
    const center = ((32 * 64) + 32) * 4;
    // GREEN (BGRA): the uniform's color, via the indexed triangle 1-2-3.
    try std.testing.expect(px[center + 1] > 200); // G
    try std.testing.expect(px[center + 2] < 40); // R
    try std.testing.expect(px[center + 0] < 40); // B
    try std.testing.expect(px[0] < 40 and px[1] < 40 and px[2] < 40); // corner black
}

test "GpuDevice samples a guest texture through TEX (fragment texturing)" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    const rt: u32 = 10;
    const vbuf: u32 = 30;
    const tex: u32 = 40;

    try gpu.createResourceRecord(.{
        .handle = rt,
        .target = .texture_2d,
        .format = .b8g8r8a8_unorm,
        .width = 64,
        .height = 64,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.render_target,
    });
    try gpu.createResourceRecord(.{
        .handle = vbuf,
        .target = .buffer,
        .format = .none,
        .width = 24,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.vertex_buffer,
    });
    // A 1x1 sampled texture: every sample returns its single texel.
    try gpu.createResourceRecord(.{
        .handle = tex,
        .target = .texture_2d,
        .format = .b8g8r8a8_unorm,
        .width = 1,
        .height = 1,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.sampler_view,
    });
    if (gpu.renderer == null) return error.SkipZigTest;

    // Orange texel (BGRA).
    const orange = [_]u8{ 0, 165, 255, 255 };
    try std.testing.expect(gpu.uploadToTexture(tex, &orange, 4));

    const verts = [_][2]f32{ .{ -0.9, -0.9 }, .{ 0.9, -0.9 }, .{ 0.0, 0.9 } };
    const vb: [*]const u8 = @ptrCast(&verts);
    try std.testing.expect(gpu.uploadToBuffer(vbuf, 0, vb[0..@sizeOf(@TypeOf(verts))]));
    try gpu.createContextId(1);

    const vs_text = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\nDCL OUT[1], GENERIC[0]\n0: MOV OUT[0], IN[0]\n1: MOV OUT[1], IN[0]\n2: END\n";
    const fs_text = "FRAG\nDCL IN[0], GENERIC[0]\nDCL OUT[0], COLOR\nDCL SAMP[0]\n0: TEX OUT[0], IN[0], SAMP[0], 2D\n1: END\n";

    var storage: [512]u32 = undefined;
    var b = TestCommandBuilder{ .buf = &storage };
    b.shader(50, vs_text);
    b.shader(51, fs_text);
    b.cmd(1, 5, 5); // vertex_elements: one r32g32_float element
    b.w(52);
    b.w(0);
    b.w(0);
    b.w(0); // buffer index 0 (real wire order: offset, divisor, buffer, format)
    b.w(@backingInt(virgl.protocol.Format.r32g32_float));
    b.cmd(31, 0, 2); // bind vs
    b.w(50);
    b.w(0);
    b.cmd(31, 0, 2); // bind fs
    b.w(51);
    b.w(0);
    b.cmd(2, 5, 1); // bind vertex_elements
    b.w(52);
    // create sampler_view (object type 6): [handle, res, format, ...]
    b.cmd(1, 6, 6);
    b.w(70);
    b.w(tex);
    b.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    b.w(0);
    b.w(0);
    b.w(0);
    // set_sampler_views: fragment stage, slot 0 -> view 70
    b.cmd(10, 0, 3);
    b.w(1);
    b.w(0);
    b.w(70);
    b.cmd(1, 8, 3); // surface
    b.w(60);
    b.w(rt);
    b.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    b.cmd(5, 0, 3); // set_framebuffer
    b.w(1);
    b.w(0);
    b.w(60);
    b.cmd(6, 0, 3); // set_vertex_buffers
    b.w(8);
    b.w(0);
    b.w(vbuf);
    b.cmd(7, 0, 8); // clear black
    b.w(4);
    b.f(0.0);
    b.f(0.0);
    b.f(0.0);
    b.f(1.0);
    b.w(0);
    b.w(0);
    b.w(0);
    b.cmd(8, 0, 12); // draw
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);

    try gpu.submit(1, std.mem.sliceAsBytes(storage[0..b.i]));

    var px: [64 * 64 * 4]u8 = undefined;
    try std.testing.expect(gpu.readbackResource(rt, &px));
    const center = ((32 * 64) + 32) * 4;
    // Orange from the sampled texel (BGRA).
    try std.testing.expect(px[center + 2] > 200); // R
    try std.testing.expect(px[center + 1] > 120 and px[center + 1] < 210); // G ~165
    try std.testing.expect(px[center + 0] < 40); // B
    try std.testing.expect(px[0] < 40 and px[1] < 40 and px[2] < 40); // corner black
}

test "GpuDevice depth-tests draws (far fragment loses to near)" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    const rt: u32 = 10;
    const zres: u32 = 11;
    const vbuf: u32 = 30;

    try gpu.createResourceRecord(.{
        .handle = rt,
        .target = .texture_2d,
        .format = .b8g8r8a8_unorm,
        .width = 64,
        .height = 64,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.render_target,
    });
    try gpu.createResourceRecord(.{
        .handle = zres,
        .target = .texture_2d,
        .format = .none,
        .width = 64,
        .height = 64,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.depth_stencil,
    });
    try gpu.createResourceRecord(.{
        .handle = vbuf,
        .target = .buffer,
        .format = .none,
        .width = 72,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.vertex_buffer,
    });
    if (gpu.renderer == null) return error.SkipZigTest;

    // Two overlapping triangles as float3 (x, y, z):
    // verts 0-2: NEAR (z=0.2) — drawn FIRST;
    // verts 3-5: FAR (z=0.8) — drawn SECOND, must lose the depth test.
    const verts = [_][3]f32{
        .{ -0.9, -0.9, 0.2 }, .{ 0.9, -0.9, 0.2 }, .{ 0.0, 0.9, 0.2 },
        .{ -0.9, -0.9, 0.8 }, .{ 0.9, -0.9, 0.8 }, .{ 0.0, 0.9, 0.8 },
    };
    const vb: [*]const u8 = @ptrCast(&verts);
    try std.testing.expect(gpu.uploadToBuffer(vbuf, 0, vb[0..@sizeOf(@TypeOf(verts))]));
    try gpu.createContextId(1);

    const vs_text = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\n0: MOV OUT[0], IN[0]\n1: END\n";
    // Color from CONST[0] so the two draws can differ (green near, red far).
    const fs_text = "FRAG\nDCL OUT[0], COLOR\nDCL CONST[0]\n0: MOV OUT[0], CONST[0]\n1: END\n";

    var storage: [512]u32 = undefined;
    const Commands = struct {
        fn consts(self: *TestCommandBuilder, r: f32, g: f32) void {
            self.cmd(12, 0, 6);
            self.w(1); // fragment stage
            self.w(0);
            self.f(r);
            self.f(g);
            self.f(0.0);
            self.f(1.0);
        }
        fn draw(self: *TestCommandBuilder, start: u32) void {
            self.cmd(8, 0, 12);
            self.w(start);
            self.w(3);
            self.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
            for (0..9) |_| self.w(0);
        }
    };
    var b = TestCommandBuilder{ .buf = &storage };
    b.shader(50, vs_text);
    b.shader(51, fs_text);
    b.cmd(1, 5, 5); // vertex_elements: one r32g32b32_float element
    b.w(52);
    b.w(0);
    b.w(0);
    b.w(0); // buffer index 0 (real wire order: offset, divisor, buffer, format)
    b.w(@backingInt(virgl.protocol.Format.r32g32b32_float));
    // DSA: depth enabled, write enabled, func LESS (bits: 1|2|(1<<2)).
    b.cmd(1, 3, 5);
    b.w(53);
    b.w(1 | 2 | (1 << 2));
    b.w(0);
    b.w(0);
    b.w(0);
    b.cmd(31, 0, 2); // bind vs
    b.w(50);
    b.w(0);
    b.cmd(31, 0, 2); // bind fs
    b.w(51);
    b.w(0);
    b.cmd(2, 5, 1); // bind vertex_elements
    b.w(52);
    b.cmd(2, 3, 1); // bind dsa
    b.w(53);
    b.cmd(1, 8, 3); // color surface
    b.w(60);
    b.w(rt);
    b.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    b.cmd(1, 8, 3); // depth surface
    b.w(61);
    b.w(zres);
    b.w(0);
    // set_framebuffer: nr_cbufs=1, zsurf=61, cbuf0=60
    b.cmd(5, 0, 3);
    b.w(1);
    b.w(61);
    b.w(60);
    // set_vertex_buffers: stride 12 (float3)
    b.cmd(6, 0, 3);
    b.w(12);
    b.w(0);
    b.w(vbuf);
    // clear color black + depth 1.0 (flags = depth|color0)
    b.cmd(7, 0, 8);
    b.w(1 | 4);
    b.f(0.0);
    b.f(0.0);
    b.f(0.0);
    b.f(1.0);
    b.w(0); // depth f64 low
    b.w(0x3FF00000); // depth f64 high = 1.0
    b.w(0);
    // NEAR green first, FAR red second.
    Commands.consts(&b, 0.0, 1.0);
    Commands.draw(&b, 0);
    Commands.consts(&b, 1.0, 0.0);
    Commands.draw(&b, 3);

    try gpu.submit(1, std.mem.sliceAsBytes(storage[0..b.i]));

    var px: [64 * 64 * 4]u8 = undefined;
    try std.testing.expect(gpu.readbackResource(rt, &px));
    const center = ((32 * 64) + 32) * 4;
    // Depth test must keep the NEAR green fragment (BGRA).
    try std.testing.expect(px[center + 1] > 200); // G
    try std.testing.expect(px[center + 2] < 40); // R (red lost)
    try std.testing.expect(px[0] < 40 and px[1] < 40 and px[2] < 40); // corner black
}

test "GpuDevice executes TGSI control flow (IF on a uniform)" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    const rt: u32 = 10;
    const vbuf: u32 = 30;
    try gpu.createResourceRecord(.{
        .handle = rt,
        .target = .texture_2d,
        .format = .b8g8r8a8_unorm,
        .width = 64,
        .height = 64,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.render_target,
    });
    try gpu.createResourceRecord(.{
        .handle = vbuf,
        .target = .buffer,
        .format = .none,
        .width = 24,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.vertex_buffer,
    });
    if (gpu.renderer == null) return error.SkipZigTest;

    const verts = [_][2]f32{ .{ -0.9, -0.9 }, .{ 0.9, -0.9 }, .{ 0.0, 0.9 } };
    const vb: [*]const u8 = @ptrCast(&verts);
    try std.testing.expect(gpu.uploadToBuffer(vbuf, 0, vb[0..@sizeOf(@TypeOf(verts))]));
    try gpu.createContextId(1);

    const vs_text = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\n0: MOV OUT[0], IN[0]\n1: END\n";
    // Branch on CONST[0].x: non-zero -> green, zero -> red.
    const fs_text = "FRAG\nDCL OUT[0], COLOR\nDCL CONST[0]\nDCL TEMP[0]\nIMM[0] FLT32 { 1.0000, 0.0000, 0.0000, 1.0000}\nIMM[1] FLT32 { 0.0000, 1.0000, 0.0000, 1.0000}\n0: IF CONST[0].xxxx :3\n1: MOV TEMP[0], IMM[1]\n2: ELSE :4\n3: MOV TEMP[0], IMM[0]\n4: ENDIF\n5: MOV OUT[0], TEMP[0]\n6: END\n";

    var storage: [512]u32 = undefined;
    var b = TestCommandBuilder{ .buf = &storage };
    b.shader(50, vs_text);
    b.shader(51, fs_text);
    b.cmd(1, 5, 5);
    b.w(52);
    b.w(0);
    b.w(0);
    b.w(0); // buffer index 0 (real wire order: offset, divisor, buffer, format)
    b.w(@backingInt(virgl.protocol.Format.r32g32_float));
    b.cmd(31, 0, 2);
    b.w(50);
    b.w(0);
    b.cmd(31, 0, 2);
    b.w(51);
    b.w(0);
    b.cmd(2, 5, 1);
    b.w(52);
    b.cmd(1, 8, 3);
    b.w(60);
    b.w(rt);
    b.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    b.cmd(5, 0, 3);
    b.w(1);
    b.w(0);
    b.w(60);
    b.cmd(6, 0, 3);
    b.w(8);
    b.w(0);
    b.w(vbuf);
    // CONST[0] = (1, 0, 0, 0): the IF takes the green branch.
    b.cmd(12, 0, 6);
    b.w(1);
    b.w(0);
    b.f(1.0);
    b.f(0.0);
    b.f(0.0);
    b.f(0.0);
    b.cmd(7, 0, 8);
    b.w(4);
    b.f(0.0);
    b.f(0.0);
    b.f(0.0);
    b.f(1.0);
    b.w(0);
    b.w(0);
    b.w(0);
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);

    try gpu.submit(1, std.mem.sliceAsBytes(storage[0..b.i]));

    var px: [64 * 64 * 4]u8 = undefined;
    try std.testing.expect(gpu.readbackResource(rt, &px));
    const center = ((32 * 64) + 32) * 4;
    // Green branch taken (BGRA).
    try std.testing.expect(px[center + 1] > 200); // G
    try std.testing.expect(px[center + 2] < 40); // R
}

test "GpuDevice applies guest blend state (additive over)" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    const rt: u32 = 10;
    const vbuf: u32 = 30;
    try gpu.createResourceRecord(.{
        .handle = rt,
        .target = .texture_2d,
        .format = .b8g8r8a8_unorm,
        .width = 64,
        .height = 64,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.render_target,
    });
    try gpu.createResourceRecord(.{
        .handle = vbuf,
        .target = .buffer,
        .format = .none,
        .width = 24,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.vertex_buffer,
    });
    if (gpu.renderer == null) return error.SkipZigTest;

    const verts = [_][2]f32{ .{ -0.9, -0.9 }, .{ 0.9, -0.9 }, .{ 0.0, 0.9 } };
    const vb: [*]const u8 = @ptrCast(&verts);
    try std.testing.expect(gpu.uploadToBuffer(vbuf, 0, vb[0..@sizeOf(@TypeOf(verts))]));
    try gpu.createContextId(1);

    const vs_text = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\n0: MOV OUT[0], IN[0]\n1: END\n";
    const fs_text = "FRAG\nDCL OUT[0], COLOR\nDCL CONST[0]\n0: MOV OUT[0], CONST[0]\n1: END\n";

    var storage: [512]u32 = undefined;
    const Commands = struct {
        fn consts(self: *TestCommandBuilder, r: f32, g: f32, bl: f32) void {
            self.cmd(12, 0, 6);
            self.w(1);
            self.w(0);
            self.f(r);
            self.f(g);
            self.f(bl);
            self.f(1.0);
        }
        fn draw(self: *TestCommandBuilder) void {
            self.cmd(8, 0, 12);
            self.w(0);
            self.w(3);
            self.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
            for (0..9) |_| self.w(0);
        }
    };
    var b = TestCommandBuilder{ .buf = &storage };
    b.shader(50, vs_text);
    b.shader(51, fs_text);
    b.cmd(1, 5, 5);
    b.w(52);
    b.w(0);
    b.w(0);
    b.w(0);
    b.w(@backingInt(virgl.protocol.Format.r32g32_float)); // offset, divisor, buffer, format
    // Blend state: RT0 blend_enable, ADD, src=ONE, dst=ONE (additive).
    // Word layout (state.zig BlendState.parse): s0 flags at [0]; RT states
    // begin at data[1], one u32 each. RtBlendState bit layout (protocol
    // BlendState helpers): bit0 blend_enable, then rgb_func<<1,
    // rgb_src<<4, rgb_dst<<9, alpha_func<<14, alpha_src<<17, alpha_dst<<22,
    // color_mask<<27.
    const one_factor: u32 = 0x01; // BlendFactor.one
    const add_func: u32 = 0; // BlendFunc.add
    const rt0: u32 = 1 | (add_func << 1) | (one_factor << 4) | (one_factor << 9) |
        (add_func << 14) | (one_factor << 17) | (one_factor << 22) | (0xf << 27);
    // create_object BLEND (type 1): handle + [s0, logicop, rt0]; the
    // parser reads rt[i] from data[2+i], so RT0 is the 3rd payload word.
    b.cmd(1, 1, 4);
    b.w(70);
    b.w(0); // s0 flags
    b.w(0); // logicop func
    b.w(rt0);
    b.cmd(2, 1, 1); // bind_object BLEND
    b.w(70);
    b.cmd(31, 0, 2);
    b.w(50);
    b.w(0);
    b.cmd(31, 0, 2);
    b.w(51);
    b.w(0);
    b.cmd(2, 5, 1);
    b.w(52);
    b.cmd(1, 8, 3);
    b.w(60);
    b.w(rt);
    b.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    b.cmd(5, 0, 3);
    b.w(1);
    b.w(0);
    b.w(60);
    b.cmd(6, 0, 3);
    b.w(8);
    b.w(0);
    b.w(vbuf);
    b.cmd(7, 0, 8);
    b.w(4);
    b.f(0.0);
    b.f(0.0);
    b.f(0.0);
    b.f(1.0);
    b.w(0);
    b.w(0);
    b.w(0);
    // Two additive draws: red then green -> yellow.
    Commands.consts(&b, 1.0, 0.0, 0.0);
    Commands.draw(&b);
    Commands.consts(&b, 0.0, 1.0, 0.0);
    Commands.draw(&b);

    try gpu.submit(1, std.mem.sliceAsBytes(storage[0..b.i]));

    var px: [64 * 64 * 4]u8 = undefined;
    try std.testing.expect(gpu.readbackResource(rt, &px));
    const center = ((32 * 64) + 32) * 4;
    // Additive: R and G both ~full (yellow), not just the last (green).
    try std.testing.expect(px[center + 2] > 200); // R survived the 2nd draw
    try std.testing.expect(px[center + 1] > 200); // G
    try std.testing.expect(px[center + 0] < 40); // B
}

test "GpuDevice renders to two color attachments (MRT)" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    const rt0: u32 = 10;
    const rt1: u32 = 11;
    const vbuf: u32 = 30;
    for ([_]u32{ rt0, rt1 }) |h| {
        try gpu.createResourceRecord(.{
            .handle = h,
            .target = .texture_2d,
            .format = .b8g8r8a8_unorm,
            .width = 64,
            .height = 64,
            .depth = 1,
            .array_size = 1,
            .last_level = 0,
            .nr_samples = 0,
            .flags = 0,
            .bind = PipeBind.render_target,
        });
    }
    try gpu.createResourceRecord(.{
        .handle = vbuf,
        .target = .buffer,
        .format = .none,
        .width = 24,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.vertex_buffer,
    });
    if (gpu.renderer == null) return error.SkipZigTest;

    const verts = [_][2]f32{ .{ -0.9, -0.9 }, .{ 0.9, -0.9 }, .{ 0.0, 0.9 } };
    const vb: [*]const u8 = @ptrCast(&verts);
    try std.testing.expect(gpu.uploadToBuffer(vbuf, 0, vb[0..@sizeOf(@TypeOf(verts))]));
    try gpu.createContextId(1);

    const vs_text = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\n0: MOV OUT[0], IN[0]\n1: END\n";
    // Two color outputs: OUT[0]=green, OUT[1]=red.
    const fs_text = "FRAG\nDCL OUT[0], COLOR\nDCL OUT[1], COLOR\nIMM[0] FLT32 { 0.0000, 1.0000, 0.0000, 1.0000}\nIMM[1] FLT32 { 1.0000, 0.0000, 0.0000, 1.0000}\n0: MOV OUT[0], IMM[0]\n1: MOV OUT[1], IMM[1]\n2: END\n";

    var storage: [512]u32 = undefined;
    var b = TestCommandBuilder{ .buf = &storage };
    b.shader(50, vs_text);
    b.shader(51, fs_text);
    b.cmd(1, 5, 5);
    b.w(52);
    b.w(0);
    b.w(0);
    b.w(0);
    b.w(@backingInt(virgl.protocol.Format.r32g32_float)); // offset, divisor, buffer, format
    b.cmd(31, 0, 2);
    b.w(50);
    b.w(0);
    b.cmd(31, 0, 2);
    b.w(51);
    b.w(0);
    b.cmd(2, 5, 1);
    b.w(52);
    b.cmd(1, 8, 3);
    b.w(60);
    b.w(rt0);
    b.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    b.cmd(1, 8, 3);
    b.w(61);
    b.w(rt1);
    b.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    // set_framebuffer: nr_cbufs=2, zsurf=0, cbuf0=60, cbuf1=61
    b.cmd(5, 0, 4);
    b.w(2);
    b.w(0);
    b.w(60);
    b.w(61);
    b.cmd(6, 0, 3);
    b.w(8);
    b.w(0);
    b.w(vbuf);
    b.cmd(7, 0, 8);
    b.w(4 | 8);
    b.f(0.0);
    b.f(0.0);
    b.f(0.0);
    b.f(1.0);
    b.w(0);
    b.w(0);
    b.w(0);
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);

    try gpu.submit(1, std.mem.sliceAsBytes(storage[0..b.i]));

    var px0: [64 * 64 * 4]u8 = undefined;
    var px1: [64 * 64 * 4]u8 = undefined;
    try std.testing.expect(gpu.readbackResource(rt0, &px0));
    try std.testing.expect(gpu.readbackResource(rt1, &px1));
    const c = ((32 * 64) + 32) * 4;
    // rt0 green.
    try std.testing.expect(px0[c + 1] > 200 and px0[c + 2] < 40);
    // rt1 red.
    try std.testing.expect(px1[c + 2] > 200 and px1[c + 1] < 40);
}

test "GpuDevice instanced draw uses gl_InstanceID (SV/INSTANCEID)" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    const rt: u32 = 10;
    const vbuf: u32 = 30;
    try gpu.createResourceRecord(.{
        .handle = rt,
        .target = .texture_2d,
        .format = .b8g8r8a8_unorm,
        .width = 64,
        .height = 64,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.render_target,
    });
    try gpu.createResourceRecord(.{
        .handle = vbuf,
        .target = .buffer,
        .format = .none,
        .width = 24,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.vertex_buffer,
    });
    if (gpu.renderer == null) return error.SkipZigTest;

    // A small triangle in the LEFT half; instance 1 is shifted +1.0 in x
    // (via gl_InstanceID) into the RIGHT half. Both instances must appear.
    const verts = [_][2]f32{ .{ -0.9, -0.5 }, .{ -0.1, -0.5 }, .{ -0.5, 0.5 } };
    const vb: [*]const u8 = @ptrCast(&verts);
    try std.testing.expect(gpu.uploadToBuffer(vbuf, 0, vb[0..@sizeOf(@TypeOf(verts))]));
    try gpu.createContextId(1);

    // VS: out.pos = in + (instanceID * 1.0, 0, 0, 0). IMM[0].x = 1.0.
    const vs_text = "VERT\nDCL IN[0]\nDCL SV[0], INSTANCEID\nDCL OUT[0], POSITION\nDCL TEMP[0]\nIMM[0] FLT32 { 1.0000, 0.0000, 0.0000, 0.0000}\n0: MAD TEMP[0], SV[0], IMM[0], IN[0]\n1: MOV OUT[0], TEMP[0]\n2: END\n";
    const fs_text = "FRAG\nDCL OUT[0], COLOR\nIMM[0] FLT32 { 0.0000, 1.0000, 0.0000, 1.0000}\n0: MOV OUT[0], IMM[0]\n1: END\n";

    var storage: [512]u32 = undefined;
    var b = TestCommandBuilder{ .buf = &storage };
    b.shader(50, vs_text);
    b.shader(51, fs_text);
    b.cmd(1, 5, 5);
    b.w(52);
    b.w(0);
    b.w(0);
    b.w(0);
    b.w(@backingInt(virgl.protocol.Format.r32g32_float)); // offset, divisor, buffer, format
    b.cmd(31, 0, 2);
    b.w(50);
    b.w(0);
    b.cmd(31, 0, 2);
    b.w(51);
    b.w(0);
    b.cmd(2, 5, 1);
    b.w(52);
    b.cmd(1, 8, 3);
    b.w(60);
    b.w(rt);
    b.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    b.cmd(5, 0, 3);
    b.w(1);
    b.w(0);
    b.w(60);
    b.cmd(6, 0, 3);
    b.w(8);
    b.w(0);
    b.w(vbuf);
    b.cmd(7, 0, 8);
    b.w(4);
    b.f(0.0);
    b.f(0.0);
    b.f(0.0);
    b.f(1.0);
    b.w(0);
    b.w(0);
    b.w(0);
    // draw_vbo: count=3, triangles, instance_count=2.
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    b.w(0); // indexed
    b.w(2); // instance_count
    for (0..7) |_| b.w(0);

    try gpu.submit(1, std.mem.sliceAsBytes(storage[0..b.i]));

    var px: [64 * 64 * 4]u8 = undefined;
    try std.testing.expect(gpu.readbackResource(rt, &px));
    // Left half (instance 0) and right half (instance 1) both green.
    const left = ((32 * 64) + 16) * 4;
    const right = ((32 * 64) + 48) * 4;
    try std.testing.expect(px[left + 1] > 200); // instance 0 present
    try std.testing.expect(px[right + 1] > 200); // instance 1 present (shifted by gl_InstanceID)
}

test "GpuDevice honors primitive restart in indexed triangle strips" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    const rt: u32 = 10;
    const vbuf: u32 = 30;
    const ibuf: u32 = 31;
    try gpu.createResourceRecord(.{
        .handle = rt,
        .target = .texture_2d,
        .format = .b8g8r8a8_unorm,
        .width = 64,
        .height = 64,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.render_target,
    });
    try gpu.createResourceRecord(.{
        .handle = vbuf,
        .target = .buffer,
        .format = .none,
        .width = 48,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.vertex_buffer,
    });
    try gpu.createResourceRecord(.{
        .handle = ibuf,
        .target = .buffer,
        .format = .none,
        .width = 16,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.index_buffer,
    });
    if (gpu.renderer == null) return error.SkipZigTest;

    // Triangle A (left half) and triangle B (right half), a clear gap in
    // the middle. As a triangle strip [0,1,2,RESTART,3,4,5] the restart
    // breaks the strip so no bridging triangles fill the center; without
    // restart the strip would connect them across the middle.
    const verts = [_][2]f32{
        .{ -0.9, -0.6 }, .{ -0.5, -0.6 }, .{ -0.7, 0.6 }, // A (left)
        .{ 0.5, -0.6 }, .{ 0.9, -0.6 }, .{ 0.7, 0.6 }, // B (right)
    };
    const vb: [*]const u8 = @ptrCast(&verts);
    try std.testing.expect(gpu.uploadToBuffer(vbuf, 0, vb[0..@sizeOf(@TypeOf(verts))]));
    const idx = [_]u16{ 0, 1, 2, 0xFFFF, 3, 4, 5 };
    const ib: [*]const u8 = @ptrCast(&idx);
    try std.testing.expect(gpu.uploadToBuffer(ibuf, 0, ib[0..@sizeOf(@TypeOf(idx))]));
    try gpu.createContextId(1);

    const vs_text = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\n0: MOV OUT[0], IN[0]\n1: END\n";
    const fs_text = "FRAG\nDCL OUT[0], COLOR\nIMM[0] FLT32 { 0.0000, 1.0000, 0.0000, 1.0000}\n0: MOV OUT[0], IMM[0]\n1: END\n";

    var storage: [512]u32 = undefined;
    var b = TestCommandBuilder{ .buf = &storage };
    b.shader(50, vs_text);
    b.shader(51, fs_text);
    b.cmd(1, 5, 5);
    b.w(52);
    b.w(0);
    b.w(0);
    b.w(0);
    b.w(@backingInt(virgl.protocol.Format.r32g32_float)); // offset, divisor, buffer, format
    b.cmd(31, 0, 2);
    b.w(50);
    b.w(0);
    b.cmd(31, 0, 2);
    b.w(51);
    b.w(0);
    b.cmd(2, 5, 1);
    b.w(52);
    b.cmd(1, 8, 3);
    b.w(60);
    b.w(rt);
    b.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    b.cmd(5, 0, 3);
    b.w(1);
    b.w(0);
    b.w(60);
    b.cmd(6, 0, 3);
    b.w(8);
    b.w(0);
    b.w(vbuf);
    // set_index_buffer: handle, index_size=2, offset=0
    b.cmd(11, 0, 3);
    b.w(ibuf);
    b.w(2);
    b.w(0);
    b.cmd(7, 0, 8);
    b.w(4);
    b.f(0.0);
    b.f(0.0);
    b.f(0.0);
    b.f(1.0);
    b.w(0);
    b.w(0);
    b.w(0);
    // draw_vbo indexed triangle_strip, count=7, restart on.
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(7);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangle_strip));
    b.w(1); // indexed
    b.w(1); // instance_count
    b.w(0); // index_bias
    b.w(0); // start_instance
    b.w(1); // primitive_restart
    b.w(0xFFFF); // restart_index
    for (0..3) |_| b.w(0); // min_index, max_index, cso

    try gpu.submit(1, std.mem.sliceAsBytes(storage[0..b.i]));

    var px: [64 * 64 * 4]u8 = undefined;
    try std.testing.expect(gpu.readbackResource(rt, &px));
    const left = ((32 * 64) + 12) * 4;
    const center = ((32 * 64) + 32) * 4;
    const right = ((32 * 64) + 52) * 4;
    try std.testing.expect(px[left + 1] > 200); // triangle A
    try std.testing.expect(px[right + 1] > 200); // triangle B
    // Restart prevented a bridging triangle across the middle gap.
    try std.testing.expect(px[center + 1] < 40);
}

test "GpuDevice binds a named UBO (set_uniform_buffer, CONST[1][0])" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    const rt: u32 = 10;
    const vbuf: u32 = 30;
    const ubo: u32 = 40;
    try gpu.createResourceRecord(.{
        .handle = rt,
        .target = .texture_2d,
        .format = .b8g8r8a8_unorm,
        .width = 64,
        .height = 64,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.render_target,
    });
    try gpu.createResourceRecord(.{
        .handle = vbuf,
        .target = .buffer,
        .format = .none,
        .width = 24,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.vertex_buffer,
    });
    try gpu.createResourceRecord(.{
        .handle = ubo,
        .target = .buffer,
        .format = .none,
        .width = 16,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.constant_buffer,
    });
    if (gpu.renderer == null) return error.SkipZigTest;

    const verts = [_][2]f32{ .{ -0.9, -0.9 }, .{ 0.9, -0.9 }, .{ 0.0, 0.9 } };
    const vb: [*]const u8 = @ptrCast(&verts);
    try std.testing.expect(gpu.uploadToBuffer(vbuf, 0, vb[0..@sizeOf(@TypeOf(verts))]));
    // UBO block 1, element 0 = green (0,1,0,1).
    const ubo_data = [_]f32{ 0.0, 1.0, 0.0, 1.0 };
    const ubp: [*]const u8 = @ptrCast(&ubo_data);
    try std.testing.expect(gpu.uploadToBuffer(ubo, 0, ubp[0..16]));
    try gpu.createContextId(1);

    const vs_text = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\n0: MOV OUT[0], IN[0]\n1: END\n";
    // Fragment reads a NAMED UBO: CONST[1][0].
    const fs_text = "FRAG\nDCL OUT[0], COLOR\nDCL CONST[1][0]\n0: MOV OUT[0], CONST[1][0]\n1: END\n";

    var storage: [512]u32 = undefined;
    var b = TestCommandBuilder{ .buf = &storage };
    b.shader(50, vs_text);
    b.shader(51, fs_text);
    b.cmd(1, 5, 5);
    b.w(52);
    b.w(0);
    b.w(0);
    b.w(0);
    b.w(@backingInt(virgl.protocol.Format.r32g32_float)); // offset, divisor, buffer, format
    b.cmd(31, 0, 2);
    b.w(50);
    b.w(0);
    b.cmd(31, 0, 2);
    b.w(51);
    b.w(0);
    b.cmd(2, 5, 1);
    b.w(52);
    b.cmd(1, 8, 3);
    b.w(60);
    b.w(rt);
    b.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    b.cmd(5, 0, 3);
    b.w(1);
    b.w(0);
    b.w(60);
    b.cmd(6, 0, 3);
    b.w(8);
    b.w(0);
    b.w(vbuf);
    // set_uniform_buffer: fragment stage(1), index 1, offset 0, len 16, res ubo.
    b.cmd(27, 0, 5);
    b.w(1);
    b.w(1);
    b.w(0);
    b.w(16);
    b.w(ubo);
    b.cmd(7, 0, 8);
    b.w(4);
    b.f(0.0);
    b.f(0.0);
    b.f(0.0);
    b.f(1.0);
    b.w(0);
    b.w(0);
    b.w(0);
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);

    try gpu.submit(1, std.mem.sliceAsBytes(storage[0..b.i]));

    var px: [64 * 64 * 4]u8 = undefined;
    try std.testing.expect(gpu.readbackResource(rt, &px));
    const c = ((32 * 64) + 32) * 4;
    // Green, sourced from the named UBO.
    try std.testing.expect(px[c + 1] > 200 and px[c + 2] < 40 and px[c + 0] < 40);
}

test "GpuDevice captures shader TGSI text and binds by stage" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();
    try gpu.createContextId(1);

    const vs_text = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\n0: MOV OUT[0], IN[0]\n1: END\n";
    // Pack the text (nul-terminated) into TGSI words (4 chars/word, little).
    const nwords: usize = (vs_text.len + 1 + 3) / 4;
    var words: [64]u32 = @splat(0);
    for (vs_text, 0..) |ch, i| {
        words[i / 4] |= @as(u32, ch) << @intCast((i % 4) * 8);
    }

    const shader_handle: u32 = 50;
    var stream: [128]u32 = undefined;
    var i: usize = 0;
    // create_object(1), object_type shader(4), length = handle + 4 hdr + text
    stream[i] = 1 | (4 << 8) | (@as(u32, @intCast(1 + 4 + nwords)) << 16);
    i += 1;
    stream[i] = shader_handle;
    i += 1;
    stream[i] = 0; // type (ignored; stage from text)
    i += 1;
    stream[i] = 0; // offset
    i += 1;
    stream[i] = 0; // num_tokens
    i += 1;
    stream[i] = 0; // so_num_outputs
    i += 1;
    for (0..nwords) |k| {
        stream[i] = words[k];
        i += 1;
    }
    // bind_shader(31), length 2 [handle, type]
    stream[i] = 31 | (2 << 16);
    i += 1;
    stream[i] = shader_handle;
    i += 1;
    stream[i] = 0;
    i += 1;

    try gpu.submit(1, std.mem.sliceAsBytes(stream[0..i]));

    const ctx = gpu.getContext(1).?;
    const sh = ctx.shaders.get(shader_handle) orelse return error.TestUnexpectedResult;
    try std.testing.expect(sh.tgsi_text != null);
    try std.testing.expect(std.mem.indexOf(u8, sh.tgsi_text.?, "MOV OUT[0], IN[0]") != null);
    try std.testing.expectEqual(virgl.protocol.ShaderType.vertex, sh.shader_type);
    // bind_shader routed to the vertex slot.
    try std.testing.expectEqual(@as(?u32, shader_handle), ctx.bound.vs);
}

test "GpuDevice routes a guest draw_vbo command stream to Metal" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    const rt_handle: u32 = 10;
    const surf_handle: u32 = 20;
    const buf_handle: u32 = 30;

    // Render target + vertex buffer via the real record path.
    try gpu.createResourceRecord(.{
        .handle = rt_handle,
        .target = .texture_2d,
        .format = .b8g8r8a8_unorm,
        .width = 64,
        .height = 64,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.render_target,
    });
    try gpu.createResourceRecord(.{
        .handle = buf_handle,
        .target = .buffer,
        .format = .none,
        .width = 24,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.vertex_buffer,
    });

    if (gpu.renderer == null) return error.SkipZigTest;

    // Upload triangle vertices (clip-space float2) into the buffer.
    const verts = [_][2]f32{ .{ -0.9, -0.9 }, .{ 0.9, -0.9 }, .{ 0.0, 0.9 } };
    const vbytes: [*]const u8 = @ptrCast(&verts);
    try std.testing.expect(gpu.uploadToBuffer(buf_handle, 0, vbytes[0..@sizeOf(@TypeOf(verts))]));

    try gpu.createContextId(1);

    var w: [34]u32 = undefined;
    var i: usize = 0;
    // create SURFACE
    w[i] = 1 | (8 << 8) | (3 << 16);
    i += 1;
    w[i] = surf_handle;
    i += 1;
    w[i] = rt_handle;
    i += 1;
    w[i] = @backingInt(virgl.protocol.Format.b8g8r8a8_unorm);
    i += 1;
    // set_framebuffer_state
    w[i] = 5 | (3 << 16);
    i += 1;
    w[i] = 1;
    i += 1; // nr_cbufs
    w[i] = 0;
    i += 1; // zsurf
    w[i] = surf_handle;
    i += 1;
    // clear to black
    w[i] = 7 | (8 << 16);
    i += 1;
    w[i] = 0x4;
    i += 1;
    w[i] = @bitCast(@as(f32, 0.0));
    i += 1;
    w[i] = @bitCast(@as(f32, 0.0));
    i += 1;
    w[i] = @bitCast(@as(f32, 0.0));
    i += 1;
    w[i] = @bitCast(@as(f32, 1.0));
    i += 1;
    w[i] = 0;
    i += 1;
    w[i] = 0;
    i += 1;
    w[i] = 0;
    i += 1;
    // set_vertex_buffers: 1 triple [stride, offset, handle]
    w[i] = 6 | (3 << 16);
    i += 1;
    w[i] = 8; // stride (float2)
    i += 1;
    w[i] = 0; // offset
    i += 1;
    w[i] = buf_handle;
    i += 1;
    // draw_vbo (length 12): start,count,mode,indexed,inst,bias,start_inst,prim_restart,restart,min,max,cso
    w[i] = 8 | (12 << 16);
    i += 1;
    w[i] = 0; // start
    i += 1;
    w[i] = 3; // count
    i += 1;
    w[i] = @backingInt(virgl.protocol.PrimitiveType.triangles);
    i += 1;
    // remaining draw_vbo payload words: indexed, instance_count, index_bias,
    // start_instance, primitive_restart, restart_index, min_index, max_index, cso
    for (0..9) |_| {
        w[i] = 0;
        i += 1;
    }
    try std.testing.expectEqual(@as(usize, 34), i);

    try gpu.submit(1, std.mem.sliceAsBytes(w[0..]));

    var buf: [64 * 64 * 4]u8 = undefined;
    try std.testing.expect(gpu.readbackResource(rt_handle, &buf));

    // Center: covered by the (white) triangle. Corner: cleared black.
    const center = ((32 * 64) + 32) * 4;
    try std.testing.expect(buf[center + 0] > 200); // B
    try std.testing.expect(buf[center + 1] > 200); // G
    try std.testing.expect(buf[center + 2] > 200); // R
    try std.testing.expect(buf[0] < 40 and buf[1] < 40 and buf[2] < 40); // corner black
}

test "GpuDevice routes a guest clear command stream to Metal" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    const rt_handle: u32 = 10;
    const surf_handle: u32 = 20;

    // resource_create_3d for a 32x32 BGRA render target (44-byte payload).
    var res: [44]u8 = @splat(0);
    std.mem.writeInt(u32, res[0..4], rt_handle, .little);
    res[4] = @backingInt(virgl.context.ResourceTarget.texture_2d);
    std.mem.writeInt(u32, res[8..12], @backingInt(virgl.protocol.Format.b8g8r8a8_unorm), .little);
    std.mem.writeInt(u32, res[12..16], PipeBind.render_target, .little);
    std.mem.writeInt(u32, res[16..20], 32, .little); // width
    std.mem.writeInt(u32, res[20..24], 32, .little); // height
    std.mem.writeInt(u32, res[24..28], 1, .little); // depth
    std.mem.writeInt(u32, res[28..32], 1, .little); // array_size
    try gpu.processCommand(.resource_create_3d, &res);

    // No Metal device available (headless CI) → nothing to execute.
    if (gpu.renderer == null) return error.SkipZigTest;

    try gpu.createContextId(1);

    // Build a virgl command buffer: create SURFACE → set_framebuffer → clear.
    var w: [17]u32 = undefined;
    var i: usize = 0;
    // create_object(1), object_type surface(8), length 3 (handle + 2 payload)
    w[i] = 1 | (8 << 8) | (3 << 16);
    i += 1;
    w[i] = surf_handle;
    i += 1;
    w[i] = rt_handle;
    i += 1;
    w[i] = @backingInt(virgl.protocol.Format.b8g8r8a8_unorm);
    i += 1;
    // set_framebuffer_state(5), length 3
    w[i] = 5 | (3 << 16);
    i += 1;
    w[i] = 1; // nr_cbufs
    i += 1;
    w[i] = 0; // zsurf
    i += 1;
    w[i] = surf_handle; // cbuf[0]
    i += 1;
    // clear(7), length 8
    w[i] = 7 | (8 << 16);
    i += 1;
    w[i] = 0x4; // flags (ignored by executor)
    i += 1;
    w[i] = @bitCast(@as(f32, 1.0)); // r
    i += 1;
    w[i] = @bitCast(@as(f32, 0.5)); // g
    i += 1;
    w[i] = @bitCast(@as(f32, 0.25)); // b
    i += 1;
    w[i] = @bitCast(@as(f32, 1.0)); // a
    i += 1;
    w[i] = 0; // depth lo
    i += 1;
    w[i] = 0; // depth hi
    i += 1;
    w[i] = 0; // stencil
    i += 1;
    try std.testing.expectEqual(@as(usize, 17), i);

    try gpu.submit(1, std.mem.sliceAsBytes(w[0..]));

    // Read the render target back and confirm the guest clear landed.
    var buf: [32 * 32 * 4]u8 = undefined;
    try std.testing.expect(gpu.readbackResource(rt_handle, &buf));

    const center = ((16 * 32) + 16) * 4;
    try std.testing.expect(buf[center + 2] > 250); // R ~255
    try std.testing.expectApproxEqAbs(@as(f32, 128), @as(f32, @floatFromInt(buf[center + 1])), 2.0); // G ~0.5
    try std.testing.expectApproxEqAbs(@as(f32, 64), @as(f32, @floatFromInt(buf[center + 0])), 2.0); // B ~0.25
    try std.testing.expectEqual(@as(u8, 255), buf[center + 3]); // A
}

test "GpuDevice caches compiled shaders across blend permutations and negative-caches failures" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    const rt: u32 = 10;
    const vbuf: u32 = 30;
    try gpu.createResourceRecord(.{
        .handle = rt,
        .target = .texture_2d,
        .format = .b8g8r8a8_unorm,
        .width = 32,
        .height = 32,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.render_target,
    });
    try gpu.createResourceRecord(.{
        .handle = vbuf,
        .target = .buffer,
        .format = .none,
        .width = 24,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.vertex_buffer,
    });
    if (gpu.renderer == null) return error.SkipZigTest;

    const verts = [_][2]f32{ .{ -0.9, -0.9 }, .{ 0.9, -0.9 }, .{ 0.0, 0.9 } };
    try std.testing.expect(gpu.uploadToBuffer(vbuf, 0, std.mem.sliceAsBytes(&verts)));
    try gpu.createContextId(1);

    const vs_ok = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\n0: MOV OUT[0], IN[0]\n1: END\n";
    const fs_ok = "FRAG\nDCL OUT[0], COLOR\nIMM[0] FLT32 { 1.0, 0.0, 0.0, 1.0 }\n0: MOV OUT[0], IMM[0]\n1: END\n";
    // Malformed shader (missing operand) triggers translation failure -> negative cache.
    const fs_bad = "FRAG\nDCL OUT[0], COLOR\n0: MOV OUT[0]\n1: END\n";

    var storage: [1024]u32 = undefined;
    var b = TestCommandBuilder{ .buf = &storage };
    b.shader(50, vs_ok);
    b.shader(51, fs_ok);
    b.shader(52, fs_bad);
    b.cmd(1, 5, 5); // vertex_elements
    b.w(53);
    b.w(0);
    b.w(0);
    b.w(0);
    b.w(@backingInt(virgl.protocol.Format.r32g32_float));
    b.cmd(1, 1, 4); // blend state 70 (disabled)
    b.w(70);
    b.w(0);
    b.w(0);
    b.w(0xf << 27);
    b.cmd(1, 1, 4); // blend state 71 (enabled)
    b.w(71);
    b.w(0);
    b.w(0);
    b.w(1 | (0x01 << 4) | (0x01 << 9) | (0x01 << 17) | (0x01 << 22) | (0xf << 27));
    b.cmd(1, 8, 3); // surface 60
    b.w(60);
    b.w(rt);
    b.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    b.cmd(5, 0, 3); // set_framebuffer
    b.w(1);
    b.w(0);
    b.w(60);
    b.cmd(6, 0, 3); // set_vertex_buffers
    b.w(8);
    b.w(0);
    b.w(vbuf);
    b.cmd(2, 5, 1); // bind ve
    b.w(53);
    b.cmd(31, 0, 2); // bind vs_ok
    b.w(50);
    b.w(0);
    b.cmd(31, 0, 2); // bind fs_ok
    b.w(51);
    b.w(0);

    // Draw with blend 70, then blend 71: builds 2 PSOs but compiles VS+FS only ONCE (2 shader compiles).
    b.cmd(2, 1, 1);
    b.w(70);
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);

    b.cmd(2, 1, 1);
    b.w(71);
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);

    // Switch to malformed fs_bad and draw 10 times: must attempt compile/build only ONCE!
    b.cmd(31, 0, 2);
    b.w(52);
    b.w(0);
    for (0..10) |_| {
        b.cmd(8, 0, 12);
        b.w(0);
        b.w(3);
        b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
        for (0..9) |_| b.w(0);
    }

    try gpu.submit(1, std.mem.sliceAsBytes(storage[0..b.i]));

    // 3 unique shaders compiled/attempted (vs_ok, fs_ok, fs_bad), NOT 4 or 22.
    try std.testing.expectEqual(@as(u64, 3), gpu.shader_compile_attempts);
    // 3 unique pipeline keys built/attempted (blend70, blend71, bad), NOT 12.
    try std.testing.expectEqual(@as(u64, 3), gpu.pipeline_build_attempts);

    // Context destruction evicts its pipelines; removeResource releases GPU backing.
    gpu.destroyContextId(1);
    try std.testing.expectEqual(@as(usize, 0), gpu.pipelines.count());
    gpu.removeResource(rt);
    gpu.removeResource(vbuf);
    try std.testing.expect(gpu.renderer.?.getTarget(rt) == null);
    try std.testing.expect(gpu.renderer.?.getBuffer(vbuf) == null);
}

test "GpuDevice depth-only clear preserves color attachment" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    const rt: u32 = 10;
    const zres: u32 = 11;
    try gpu.createResourceRecord(.{
        .handle = rt,
        .target = .texture_2d,
        .format = .b8g8r8a8_unorm,
        .width = 16,
        .height = 16,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.render_target,
    });
    try gpu.createResourceRecord(.{
        .handle = zres,
        .target = .texture_2d,
        .format = .none,
        .width = 16,
        .height = 16,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.depth_stencil,
    });
    if (gpu.renderer == null) return error.SkipZigTest;
    try gpu.createContextId(1);

    var storage: [128]u32 = undefined;
    var b = TestCommandBuilder{ .buf = &storage };
    b.cmd(1, 8, 3); // color surface 60
    b.w(60);
    b.w(rt);
    b.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    b.cmd(1, 8, 3); // depth surface 61
    b.w(61);
    b.w(zres);
    b.w(0);
    b.cmd(5, 0, 3); // set_framebuffer
    b.w(1);
    b.w(61);
    b.w(60);
    // First: clear color0 to solid RED (flags = color0 = 4).
    b.cmd(7, 0, 8);
    b.w(4);
    b.f(1.0);
    b.f(0.0);
    b.f(0.0);
    b.f(1.0);
    b.w(0);
    b.w(0x3FF00000);
    b.w(0);
    // Second: clear DEPTH ONLY (flags = depth = 1) with green color payload.
    // Must NOT overwrite color0 with green!
    b.cmd(7, 0, 8);
    b.w(1);
    b.f(0.0);
    b.f(1.0);
    b.f(0.0);
    b.f(1.0);
    b.w(0);
    b.w(0x3FF00000);
    b.w(0);

    try gpu.submit(1, std.mem.sliceAsBytes(storage[0..b.i]));

    var px: [16 * 16 * 4]u8 = undefined;
    try std.testing.expect(gpu.readbackResource(rt, &px));
    // Must remain RED (BGRA: B<40, G<40, R>200).
    try std.testing.expect(px[2] > 200 and px[1] < 40 and px[0] < 40);
}

test "GpuDevice resource_create_3d with stride-overflowing width does not panic" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    var res: [44]u8 = @splat(0);
    std.mem.writeInt(u32, res[0..4], 99, .little);
    res[4] = @backingInt(virgl.context.ResourceTarget.texture_2d);
    std.mem.writeInt(u32, res[8..12], @backingInt(virgl.protocol.Format.b8g8r8a8_unorm), .little);
    std.mem.writeInt(u32, res[12..16], PipeBind.render_target, .little);
    std.mem.writeInt(u32, res[16..20], 0x3fff_fffd, .little);
    std.mem.writeInt(u32, res[20..24], 1, .little);
    std.mem.writeInt(u32, res[24..28], 1, .little);
    std.mem.writeInt(u32, res[28..32], 1, .little);
    try gpu.processCommand(.resource_create_3d, &res);

    if (gpu.renderer) |*r| {
        try std.testing.expect(r.getTarget(99) == null);
    }
}

test "GpuDevice rejects wrong-stage shader overwrite and cached stage mismatches" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    const rt: u32 = 10;
    const vbuf: u32 = 30;
    try gpu.createResourceRecord(.{
        .handle = rt,
        .target = .texture_2d,
        .format = .b8g8r8a8_unorm,
        .width = 32,
        .height = 32,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.render_target,
    });
    try gpu.createResourceRecord(.{
        .handle = vbuf,
        .target = .buffer,
        .format = .none,
        .width = 24,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.vertex_buffer,
    });
    if (gpu.renderer == null) return error.SkipZigTest;

    const verts = [_][2]f32{ .{ -0.9, -0.9 }, .{ 0.9, -0.9 }, .{ 0.0, 0.9 } };
    try std.testing.expect(gpu.uploadToBuffer(vbuf, 0, std.mem.sliceAsBytes(&verts)));
    try gpu.createContextId(1);

    const vs_ok = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\n0: MOV OUT[0], IN[0]\n1: END\n";
    const fs_ok = "FRAG\nDCL OUT[0], COLOR\nIMM[0] FLT32 { 1.0, 0.0, 0.0, 1.0 }\n0: MOV OUT[0], IMM[0]\n1: END\n";
    const fs_other = "FRAG\nDCL OUT[0], COLOR\nIMM[0] FLT32 { 0.0, 1.0, 0.0, 1.0 }\n0: MOV OUT[0], IMM[0]\n1: END\n";

    var storage: [1024]u32 = undefined;
    var b = TestCommandBuilder{ .buf = &storage };
    b.shader(50, vs_ok);
    b.shader(51, fs_ok);
    b.cmd(1, 5, 5); // vertex_elements
    b.w(53);
    b.w(0);
    b.w(0);
    b.w(0);
    b.w(@backingInt(virgl.protocol.Format.r32g32_float));
    b.cmd(1, 8, 3); // surface 60
    b.w(60);
    b.w(rt);
    b.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    b.cmd(5, 0, 3); // set_framebuffer
    b.w(1);
    b.w(0);
    b.w(60);
    b.cmd(6, 0, 3); // set_vertex_buffers
    b.w(8);
    b.w(0);
    b.w(vbuf);
    b.cmd(2, 5, 1); // bind ve
    b.w(53);
    b.cmd(31, 0, 2); // bind vs
    b.w(50);
    b.w(0);
    b.cmd(31, 0, 2); // bind fs
    b.w(51);
    b.w(0);
    // First draw populates shader_cache with vs_ok (.vertex) and fs_ok (.fragment).
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);
    // Overwrite bound VS handle 50 with a FRAG shader, then draw.
    b.shader(50, fs_ok);
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);

    try gpu.submit(1, std.mem.sliceAsBytes(storage[0..b.i]));

    const ctx = gpu.getContext(1).?;
    try std.testing.expectEqual(@as(?virgl.context.ObjectHandle, null), ctx.bound.vs);
    try std.testing.expectEqual(@as(u64, 0), ctx.bound_vs_gen);

    // Direct cache-hit and cache-miss stage mismatch checks.
    const r = &gpu.renderer.?;
    try std.testing.expect(gpu.getOrCompileShader(r, fs_ok, .vertex) == null);
    try std.testing.expect(gpu.getOrCompileShader(r, vs_ok, .fragment) == null);
    try std.testing.expect(gpu.getOrCompileShader(r, fs_other, .vertex) == null);
    try std.testing.expect(gpu.getOrCompileShader(r, fs_other, .fragment) != null);
}

test "GpuDevice ignores guest VBO slots 14 and 15 above Metal buffer index 30" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    const rt: u32 = 10;
    const vbuf: u32 = 30;
    try gpu.createResourceRecord(.{
        .handle = rt,
        .target = .texture_2d,
        .format = .b8g8r8a8_unorm,
        .width = 32,
        .height = 32,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.render_target,
    });
    try gpu.createResourceRecord(.{
        .handle = vbuf,
        .target = .buffer,
        .format = .none,
        .width = 24,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.vertex_buffer,
    });
    if (gpu.renderer == null) return error.SkipZigTest;

    const verts = [_][2]f32{ .{ -1.0, -1.0 }, .{ 1.0, -1.0 }, .{ 0.0, 1.0 } };
    try std.testing.expect(gpu.uploadToBuffer(vbuf, 0, std.mem.sliceAsBytes(&verts)));
    try gpu.createContextId(1);

    const vs_ok = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\n0: MOV OUT[0], IN[0]\n1: END\n";
    const fs_ok = "FRAG\nDCL OUT[0], COLOR\nIMM[0] FLT32 { 0.0, 1.0, 0.0, 1.0 }\n0: MOV OUT[0], IMM[0]\n1: END\n";

    var storage: [1024]u32 = undefined;
    var b = TestCommandBuilder{ .buf = &storage };
    b.shader(50, vs_ok);
    b.shader(51, fs_ok);
    b.cmd(1, 5, 5); // vertex_elements reading slot 0
    b.w(53);
    b.w(0);
    b.w(0);
    b.w(0);
    b.w(@backingInt(virgl.protocol.Format.r32g32_float));
    b.cmd(1, 8, 3); // surface 60
    b.w(60);
    b.w(rt);
    b.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    b.cmd(5, 0, 3); // set_framebuffer
    b.w(1);
    b.w(0);
    b.w(60);
    // Bind 16 VBO slots (slots 0, 13, 14, and 15 active). Slots 14/15 would map
    // to Metal vertex buffer indices 31/32 and abort if not masked/guarded.
    b.cmd(6, 0, 16 * 3);
    for (0..16) |slot| {
        const active = (slot == 0 or slot == 13 or slot == 14 or slot == 15);
        b.w(if (active) 8 else 0);
        b.w(0);
        b.w(if (active) vbuf else 0);
    }
    b.cmd(2, 5, 1); // bind ve
    b.w(53);
    b.cmd(31, 0, 2); // bind vs
    b.w(50);
    b.w(0);
    b.cmd(31, 0, 2); // bind fs
    b.w(51);
    b.w(0);
    b.cmd(8, 0, 12); // draw_vbo
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);

    try gpu.submit(1, std.mem.sliceAsBytes(storage[0..b.i]));

    var px: [32 * 32 * 4]u8 = undefined;
    try std.testing.expect(gpu.readbackResource(rt, &px));
    const center = (16 * 32 + 16) * 4;
    try std.testing.expect(px[center + 1] > 200 and px[center + 2] < 40);
}

test "GpuDevice clamps scissor rect to smaller depth attachment render pass bounds" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    const rt: u32 = 10;
    const zres: u32 = 11;
    const vbuf: u32 = 30;
    try gpu.createResourceRecord(.{
        .handle = rt,
        .target = .texture_2d,
        .format = .b8g8r8a8_unorm,
        .width = 64,
        .height = 64,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.render_target,
    });
    try gpu.createResourceRecord(.{
        .handle = zres,
        .target = .texture_2d,
        .format = .none,
        .width = 32,
        .height = 24,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.depth_stencil,
    });
    try gpu.createResourceRecord(.{
        .handle = vbuf,
        .target = .buffer,
        .format = .none,
        .width = 36,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.vertex_buffer,
    });
    if (gpu.renderer == null) return error.SkipZigTest;

    const verts = [_][3]f32{ .{ -1.0, -1.0, 0.5 }, .{ 1.0, -1.0, 0.5 }, .{ 0.0, 1.0, 0.5 } };
    try std.testing.expect(gpu.uploadToBuffer(vbuf, 0, std.mem.sliceAsBytes(&verts)));
    try gpu.createContextId(1);

    const vs_ok = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\n0: MOV OUT[0], IN[0]\n1: END\n";
    const fs_ok = "FRAG\nDCL OUT[0], COLOR\nIMM[0] FLT32 { 0.0, 0.0, 1.0, 1.0 }\n0: MOV OUT[0], IMM[0]\n1: END\n";

    var storage: [1024]u32 = undefined;
    var b = TestCommandBuilder{ .buf = &storage };
    b.shader(50, vs_ok);
    b.shader(51, fs_ok);
    b.cmd(1, 5, 5); // vertex_elements
    b.w(52);
    b.w(0);
    b.w(0);
    b.w(0);
    b.w(@backingInt(virgl.protocol.Format.r32g32b32_float));
    b.cmd(1, 3, 5); // DSA: depth enabled, write enabled, func LESS
    b.w(53);
    b.w(1 | 2 | (1 << 2));
    b.w(0);
    b.w(0);
    b.w(0);
    b.cmd(1, 2, 2); // rasterizer 54 with scissor enabled (bit 14)
    b.w(54);
    b.w(1 << 14);
    b.cmd(1, 8, 3); // color surface 60 (64x64)
    b.w(60);
    b.w(rt);
    b.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    b.cmd(1, 8, 3); // depth surface 61 (32x24)
    b.w(61);
    b.w(zres);
    b.w(0);
    b.cmd(5, 0, 3); // set_framebuffer
    b.w(1);
    b.w(61);
    b.w(60);
    b.cmd(6, 0, 3); // set_vertex_buffers
    b.w(12);
    b.w(0);
    b.w(vbuf);
    b.cmd(2, 5, 1); // bind ve
    b.w(52);
    b.cmd(2, 3, 1); // bind dsa
    b.w(53);
    b.cmd(2, 2, 1); // bind rasterizer (scissor enabled)
    b.w(54);
    b.cmd(31, 0, 2); // bind vs
    b.w(50);
    b.w(0);
    b.cmd(31, 0, 2); // bind fs
    b.w(51);
    b.w(0);
    // Scissor (0,0)..(48,48) exceeds smaller 32x24 depth attachment.
    b.cmd(15, 0, 3); // set_scissor_state
    b.w(0);
    b.w(0 | (0 << 16));
    b.w(48 | (48 << 16));
    b.cmd(8, 0, 12); // draw_vbo
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);
    // Scissor (40,0)..(60,20) lies completely beyond pass_w=32 (x >= active_pass_w).
    b.cmd(15, 0, 3); // set_scissor_state
    b.w(0);
    b.w(40 | (0 << 16));
    b.w(60 | (20 << 16));
    b.cmd(8, 0, 12); // draw_vbo
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);

    try gpu.submit(1, std.mem.sliceAsBytes(storage[0..b.i]));
}

test "GpuDevice drawFanWithPipeline and indexed draw reject overflowing guest start/stride" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    const rt: u32 = 10;
    const vbuf: u32 = 30;
    const ibuf: u32 = 31;
    try gpu.createResourceRecord(.{
        .handle = rt,
        .target = .texture_2d,
        .format = .b8g8r8a8_unorm,
        .width = 16,
        .height = 16,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.render_target,
    });
    try gpu.createResourceRecord(.{
        .handle = vbuf,
        .target = .buffer,
        .format = .none,
        .width = 36,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.vertex_buffer,
    });
    try gpu.createResourceRecord(.{
        .handle = ibuf,
        .target = .buffer,
        .format = .none,
        .width = 16,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.index_buffer,
    });
    if (gpu.renderer == null) return error.SkipZigTest;

    const verts = [_][3]f32{ .{ -1.0, -1.0, 0.0 }, .{ 1.0, -1.0, 0.0 }, .{ 0.0, 1.0, 0.0 } };
    const indices = [_]u32{ 0, 1, 2 };
    try std.testing.expect(gpu.uploadToBuffer(vbuf, 0, std.mem.sliceAsBytes(&verts)));
    try std.testing.expect(gpu.uploadToBuffer(ibuf, 0, std.mem.sliceAsBytes(&indices)));
    try gpu.createContextId(1);

    const vs_ok = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\n0: MOV OUT[0], IN[0]\n1: END\n";
    const fs_ok = "FRAG\nDCL OUT[0], COLOR\nIMM[0] FLT32 { 1.0, 0.0, 0.0, 1.0 }\n0: MOV OUT[0], IMM[0]\n1: END\n";

    var storage: [1024]u32 = undefined;
    var b = TestCommandBuilder{ .buf = &storage };
    b.shader(50, vs_ok);
    b.shader(51, fs_ok);
    b.cmd(1, 5, 5); // vertex_elements
    b.w(52);
    b.w(0);
    b.w(0);
    b.w(0);
    b.w(@backingInt(virgl.protocol.Format.r32g32b32_float));
    b.cmd(1, 8, 3); // surface 60
    b.w(60);
    b.w(rt);
    b.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    b.cmd(5, 0, 3); // set_framebuffer
    b.w(1);
    b.w(0);
    b.w(60);
    b.cmd(6, 0, 3); // set_vertex_buffers: stride = 12
    b.w(12);
    b.w(0);
    b.w(vbuf);
    b.cmd(11, 0, 3); // set_index_buffer: handle, index_size=4, offset=0
    b.w(ibuf);
    b.w(4);
    b.w(0);
    b.cmd(2, 5, 1); // bind ve
    b.w(52);
    b.cmd(31, 0, 2); // bind vs
    b.w(50);
    b.w(0);
    b.cmd(31, 0, 2); // bind fs
    b.w(51);
    b.w(0);
    // 0) Valid indexed draw control (verifies pipeline + index buffer actually execute).
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    b.w(1); // indexed = true
    for (0..8) |_| b.w(0);
    // 1) triangle_fan with start=0x2000_0000, stride=12 (start * stride overflows u32).
    b.cmd(8, 0, 12);
    b.w(0x2000_0000);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangle_fan));
    for (0..9) |_| b.w(0);
    // 2) triangle_fan with count=0x5555_5558 ((count - 2) * 3 overflows u32).
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(0x5555_5558);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangle_fan));
    for (0..9) |_| b.w(0);
    // 3) indexed draw with start=0x4000_0000, index_size=4 (start * index_size overflows u32).
    b.cmd(8, 0, 12);
    b.w(0x4000_0000);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    b.w(1); // indexed = true
    for (0..8) |_| b.w(0);
    // 4) indexed draw OOB count=100 on 16-byte index buffer.
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(100);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    b.w(1); // indexed = true
    for (0..8) |_| b.w(0);
    // 5) indexed draw with unaligned ibuf_offset=2, index_size=4.
    b.cmd(11, 0, 3); // set_index_buffer: handle, index_size=4, offset=2
    b.w(ibuf);
    b.w(4);
    b.w(2);
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(1);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    b.w(1); // indexed = true
    for (0..8) |_| b.w(0);
    // 6) VBO offset=4096 on 36-byte vertex buffer (non-indexed and indexed).
    b.cmd(11, 0, 3); // restore aligned index buffer
    b.w(ibuf);
    b.w(4);
    b.w(0);
    b.cmd(6, 0, 3); // set_vertex_buffers: stride = 12, offset = 4096
    b.w(12);
    b.w(4096);
    b.w(vbuf);
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    b.w(1); // indexed = true
    for (0..8) |_| b.w(0);

    try gpu.submit(1, std.mem.sliceAsBytes(storage[0..b.i]));
    try std.testing.expect(gpu.last_pipeline != null);
}

test "GpuDevice validates secondary VBO, UBO alignment/bounds, and VBO stride tail" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gpu = GpuDevice.init(alloc);
    defer gpu.deinit();

    const rt: u32 = 10;
    const vbuf0: u32 = 30;
    const vbuf1: u32 = 31;
    const ibuf: u32 = 32;
    const ubo: u32 = 33;
    try gpu.createResourceRecord(.{
        .handle = rt,
        .target = .texture_2d,
        .format = .b8g8r8a8_unorm,
        .width = 32,
        .height = 32,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.render_target,
    });
    try gpu.createResourceRecord(.{
        .handle = vbuf0,
        .target = .buffer,
        .format = .none,
        .width = 24,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.vertex_buffer,
    });
    try gpu.createResourceRecord(.{
        .handle = vbuf1,
        .target = .buffer,
        .format = .none,
        .width = 48,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.vertex_buffer,
    });
    try gpu.createResourceRecord(.{
        .handle = ibuf,
        .target = .buffer,
        .format = .none,
        .width = 12,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.index_buffer,
    });
    try gpu.createResourceRecord(.{
        .handle = ubo,
        .target = .buffer,
        .format = .none,
        .width = 32,
        .height = 0,
        .depth = 1,
        .array_size = 1,
        .last_level = 0,
        .nr_samples = 0,
        .flags = 0,
        .bind = PipeBind.constant_buffer,
    });
    if (gpu.renderer == null) return error.SkipZigTest;

    const verts = [_][2]f32{ .{ -1.0, -1.0 }, .{ 3.0, -1.0 }, .{ -1.0, 3.0 } };
    const colors = [_][4]f32{
        .{ 1.0, 1.0, 1.0, 1.0 },
        .{ 1.0, 1.0, 1.0, 1.0 },
        .{ 1.0, 1.0, 1.0, 1.0 },
    };
    const indices = [_]u32{ 0, 1, 2 };
    // Element 0 = red, element 1 (offset 16) = green.
    const ubo_data = [_][4]f32{
        .{ 1.0, 0.0, 0.0, 1.0 },
        .{ 0.0, 1.0, 0.0, 1.0 },
    };
    try std.testing.expect(gpu.uploadToBuffer(vbuf0, 0, std.mem.sliceAsBytes(&verts)));
    try std.testing.expect(gpu.uploadToBuffer(vbuf1, 0, std.mem.sliceAsBytes(&colors)));
    try std.testing.expect(gpu.uploadToBuffer(ibuf, 0, std.mem.sliceAsBytes(&indices)));
    try std.testing.expect(gpu.uploadToBuffer(ubo, 0, std.mem.sliceAsBytes(&ubo_data)));
    try gpu.createContextId(1);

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

    var storage: [2048]u32 = undefined;
    var b = TestCommandBuilder{ .buf = &storage };
    b.shader(50, vs_src);
    b.shader(51, fs_src);
    // vertex_elements: attr 0 (float2, slot 0) + attr 1 (float4, slot 1).
    b.cmd(1, 5, 9);
    b.w(52);
    b.w(0);
    b.w(0);
    b.w(0);
    b.w(@backingInt(virgl.protocol.Format.r32g32_float));
    b.w(0);
    b.w(0);
    b.w(1);
    b.w(@backingInt(virgl.protocol.Format.r32g32b32a32_float));
    b.cmd(1, 8, 3); // surface 60
    b.w(60);
    b.w(rt);
    b.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    b.cmd(5, 0, 3); // set_framebuffer
    b.w(1);
    b.w(0);
    b.w(60);
    b.cmd(2, 5, 1); // bind ve
    b.w(52);
    b.cmd(31, 0, 2); // bind vs
    b.w(50);
    b.w(0);
    b.cmd(31, 0, 2); // bind fs
    b.w(51);
    b.w(0);
    b.cmd(11, 0, 3); // set_index_buffer
    b.w(ibuf);
    b.w(4);
    b.w(0);

    // 1) Passing control: slot 0 offset=0 stride=8, slot 1 offset=0 stride=16, UBO offset=0.
    b.cmd(6, 0, 6);
    b.w(8);
    b.w(0);
    b.w(vbuf0);
    b.w(16);
    b.w(0);
    b.w(vbuf1);
    b.cmd(27, 0, 5); // set_uniform_buffer: stage=1, index=1, offset=0, len=32, res=ubo
    b.w(1);
    b.w(1);
    b.w(0);
    b.w(32);
    b.w(ubo);
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);

    // 2) OOB slot-1 VBO (offset=4096 on 48B VBO) -> rejected cleanly.
    b.cmd(6, 0, 6);
    b.w(8);
    b.w(0);
    b.w(vbuf0);
    b.w(16);
    b.w(4096);
    b.w(vbuf1);
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);

    // 3) In-bounds slot-1 VBO tail overflow (offset=40, stride=16 on 48B VBO) -> rejected cleanly.
    b.cmd(6, 0, 6);
    b.w(8);
    b.w(0);
    b.w(vbuf0);
    b.w(16);
    b.w(40);
    b.w(vbuf1);
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);

    // 4) Restore valid VBOs, test OOB UBO (offset=4096 on 32B UBO) -> rejected cleanly.
    b.cmd(6, 0, 6);
    b.w(8);
    b.w(0);
    b.w(vbuf0);
    b.w(16);
    b.w(0);
    b.w(vbuf1);
    b.cmd(27, 0, 5);
    b.w(1);
    b.w(1);
    b.w(4096);
    b.w(16);
    b.w(ubo);
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);

    // 5) Unaligned UBO (offset=2 on 32B UBO) -> rejected cleanly.
    b.cmd(27, 0, 5);
    b.w(1);
    b.w(1);
    b.w(2);
    b.w(16);
    b.w(ubo);
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);

    // 6) In-bounds primary VBO offset=20, stride=8 on 24B VBO (non-indexed, indexed, fan).
    b.cmd(27, 0, 5); // restore valid UBO offset=0
    b.w(1);
    b.w(1);
    b.w(0);
    b.w(32);
    b.w(ubo);
    b.cmd(6, 0, 6);
    b.w(8);
    b.w(20);
    b.w(vbuf0);
    b.w(16);
    b.w(0);
    b.w(vbuf1);
    b.cmd(8, 0, 12); // non-indexed
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);
    b.cmd(8, 0, 12); // indexed
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    b.w(1);
    for (0..8) |_| b.w(0);
    b.cmd(8, 0, 12); // fan
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangle_fan));
    for (0..9) |_| b.w(0);

    // 7) Passing control: valid VBOs + aligned UBO offset=16 (green element 1).
    b.cmd(6, 0, 6);
    b.w(8);
    b.w(0);
    b.w(vbuf0);
    b.w(16);
    b.w(0);
    b.w(vbuf1);
    b.cmd(27, 0, 5);
    b.w(1);
    b.w(1);
    b.w(16);
    b.w(16);
    b.w(ubo);
    b.cmd(8, 0, 12);
    b.w(0);
    b.w(3);
    b.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
    for (0..9) |_| b.w(0);

    try gpu.submit(1, std.mem.sliceAsBytes(storage[0..b.i]));
    try std.testing.expect(gpu.last_pipeline != null);

    var px: [32 * 32 * 4]u8 = undefined;
    try std.testing.expect(gpu.readbackResource(rt, &px));
    const center = (16 * 32 + 16) * 4;
    // BGRA8: green from UBO offset=16 (B < 40, G > 200, R < 40).
    try std.testing.expect(px[center + 0] < 40 and px[center + 1] > 200 and px[center + 2] < 40);
}

test "virgl subcontexts keep independently selected object state" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    var gpu = GpuDevice.init(std.testing.allocator);
    defer gpu.deinit();
    try gpu.createContextId(7);

    var words: [12]u32 = undefined;
    var commands = TestCommandBuilder{ .buf = &words };
    commands.cmd(@backingInt(virgl.protocol.Command.create_sub_ctx), 0, 1);
    commands.w(11);
    commands.cmd(@backingInt(virgl.protocol.Command.set_sub_ctx), 0, 1);
    commands.w(11);
    commands.cmd(
        @backingInt(virgl.protocol.Command.create_object),
        @backingInt(virgl.protocol.ObjectType.surface),
        3,
    );
    commands.w(41);
    commands.w(101);
    commands.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
    commands.cmd(@backingInt(virgl.protocol.Command.set_sub_ctx), 0, 1);
    commands.w(0);
    try gpu.submit(7, std.mem.sliceAsBytes(words[0..commands.i]));

    const root = gpu.getContext(7) orelse return error.TestUnexpectedResult;
    const child = gpu.subcontexts.get(.{
        .context_id = 7,
        .subcontext_id = 11,
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), root.surfaces.count());
    const surface = child.surfaces.get(41) orelse return error.TestUnexpectedResult;
    const active_subcontext = gpu.active_subcontexts.get(7) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 101), surface.resource_handle);
    try std.testing.expectEqual(@as(u32, 0), active_subcontext);
}

test "mapBlendFactor matches Metal MTLBlendFactor values for dst color and alpha" {
    try std.testing.expectEqual(@as(metal.NSUInteger, 6), GpuDevice.mapBlendFactor(.dst_color));
    try std.testing.expectEqual(@as(metal.NSUInteger, 7), GpuDevice.mapBlendFactor(.inv_dst_color));
    try std.testing.expectEqual(@as(metal.NSUInteger, 8), GpuDevice.mapBlendFactor(.dst_alpha));
    try std.testing.expectEqual(@as(metal.NSUInteger, 9), GpuDevice.mapBlendFactor(.inv_dst_alpha));
}

test {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    _ = virgl;
    _ = metal;
    _ = @import("iosurface.zig");
    _ = @import("venus.zig");
}
