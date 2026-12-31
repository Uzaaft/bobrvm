//! Dependency-free Metal bindings using direct Objective-C message dispatch.

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("../quirks.zig").inlineAssert;
const iosurface = @import("iosurface.zig");

pub const id = *anyopaque;
pub const SEL = *anyopaque;
pub const Class = *anyopaque;
pub const BOOL = bool;
pub const NSUInteger = usize;
pub const NSInteger = isize;

extern "objc" fn objc_msgSend() callconv(.c) void;
extern "objc" fn objc_getClass(name: [*:0]const u8) callconv(.c) ?Class;
extern "objc" fn sel_registerName(name: [*:0]const u8) callconv(.c) SEL;
extern "objc" fn objc_autoreleasePoolPush() callconv(.c) ?*anyopaque;
extern "objc" fn objc_autoreleasePoolPop(pool: ?*anyopaque) callconv(.c) void;

/// Create the system default Metal device (C function in the Metal framework).
/// Works headlessly — no window/display required.
extern "c" fn MTLCreateSystemDefaultDevice() callconv(.c) ?id;

pub fn msgSendVoid(target: id, selector: SEL) void {
    const func: *const fn (id, SEL) callconv(.c) void = @ptrCast(&objc_msgSend);
    func(target, selector);
}

pub fn msgSendId(target: id, selector: SEL) ?id {
    const func: *const fn (id, SEL) callconv(.c) ?id = @ptrCast(&objc_msgSend);
    return func(target, selector);
}

pub fn msgSendId1(target: id, selector: SEL, arg: anytype) ?id {
    const ArgType = @TypeOf(arg);
    const func: *const fn (id, SEL, ArgType) callconv(.c) ?id = @ptrCast(&objc_msgSend);
    return func(target, selector, arg);
}

pub fn autoreleasePoolPush() ?*anyopaque {
    return objc_autoreleasePoolPush();
}

pub fn autoreleasePoolPop(pool: ?*anyopaque) void {
    objc_autoreleasePoolPop(pool);
}

pub fn retainObj(obj: id) void {
    _ = msgSendId(obj, sel("retain"));
}

pub fn releaseObj(obj: id) void {
    msgSendVoid(obj, sel("release"));
}

fn SelSlot(comptime name: [:0]const u8) type {
    return struct {
        const selector_name: [:0]const u8 = name;
        var cached: std.atomic.Value(?SEL) = std.atomic.Value(?SEL).init(null);

        inline fn get() SEL {
            if (cached.load(.acquire)) |s| return s;
            const s = sel_registerName(selector_name.ptr);
            cached.store(s, .release);
            return s;
        }
    };
}

fn ClsSlot(comptime name: [:0]const u8) type {
    return struct {
        const class_name: [:0]const u8 = name;
        // 0 = uninitialized, 1 = absent (null), otherwise @intFromPtr(Class).
        var state: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);

        inline fn get() ?Class {
            const raw = state.load(.acquire);
            if (raw != 0) return if (raw == 1) null else @ptrFromInt(raw);
            const c = objc_getClass(class_name.ptr);
            state.store(if (c) |p| @intFromPtr(p) else 1, .release);
            return c;
        }
    };
}

/// Comptime-cached Objective-C selector lookup. Resolves `sel_registerName`
/// once per distinct selector literal and reuses the immutable `SEL` pointer
/// via a lock-free atomic load on all subsequent calls.
pub fn sel(comptime name: [:0]const u8) SEL {
    return SelSlot(name).get();
}

/// Create an NSString from a null-terminated UTF-8 C string (autoreleased).
pub fn nsString(c_str: [*:0]const u8) ?id {
    const nsstring = cls("NSString") orelse return null;
    const s = sel("stringWithUTF8String:");
    const func: *const fn (Class, SEL, [*:0]const u8) callconv(.c) ?id = @ptrCast(&objc_msgSend);
    return func(nsstring, s, c_str);
}

/// Comptime-cached Objective-C class lookup.
pub fn cls(comptime name: [:0]const u8) ?Class {
    return ClsSlot(name).get();
}

/// Metal pixel format.
pub const MTLPixelFormat = enum(NSUInteger) {
    invalid = 0,
    bgra8Unorm = 80,
    bgra8Unorm_sRGB = 81,
    rgba8Unorm = 70,
    rgba8Unorm_sRGB = 71,
    rgba16Float = 115,
    r8Unorm = 10,
    rg8Unorm = 30,
    depth32Float = 252,
    _,
};

/// MTLCompareFunction.
pub const MTLCompareFunction = enum(NSUInteger) {
    never = 0,
    less = 1,
    equal = 2,
    lessEqual = 3,
    greater = 4,
    notEqual = 5,
    greaterEqual = 6,
    always = 7,
};

/// Metal texture usage flags (bitmask).
pub const MTLTextureUsage = struct {
    pub const unknown: NSUInteger = 0;
    pub const shader_read: NSUInteger = 1;
    pub const shader_write: NSUInteger = 2;
    pub const render_target: NSUInteger = 4;
    pub const pixel_format_view: NSUInteger = 16;
};

/// Metal texture swizzle component.
pub const MTLTextureSwizzle = enum(u8) {
    zero = 0,
    one = 1,
    red = 2,
    green = 3,
    blue = 4,
    alpha = 5,
};

/// Metal 4-channel texture swizzle descriptor.
pub const MTLTextureSwizzleChannels = extern struct {
    red: MTLTextureSwizzle,
    green: MTLTextureSwizzle,
    blue: MTLTextureSwizzle,
    alpha: MTLTextureSwizzle,
};

/// Foundation NSRange (used by MTLTexture view creation).
pub const NSRange = extern struct {
    location: NSUInteger,
    length: NSUInteger,
};

/// Metal storage mode.
pub const MTLStorageMode = enum(NSUInteger) {
    shared = 0,
    managed = 1,
    private = 2,
    memoryless = 3,
};

/// Metal load action.
pub const MTLLoadAction = enum(NSUInteger) {
    dontCare = 0,
    load = 1,
    clear = 2,
};

/// Metal store action.
pub const MTLStoreAction = enum(NSUInteger) {
    dontCare = 0,
    store = 1,
    multisampleResolve = 2,
    storeAndMultisampleResolve = 3,
};

/// Metal primitive type.
pub const MTLPrimitiveType = enum(NSUInteger) {
    point = 0,
    line = 1,
    lineStrip = 2,
    triangle = 3,
    triangleStrip = 4,
};

/// Metal index type.
pub const MTLIndexType = enum(NSUInteger) {
    uint16 = 0,
    uint32 = 1,
};

/// Metal command buffer status.
pub const MTLCommandBufferStatus = enum(NSUInteger) {
    notEnqueued = 0,
    enqueued = 1,
    committed = 2,
    scheduled = 3,
    completed = 4,
    @"error" = 5,
};

/// Clear color.
pub const MTLClearColor = extern struct {
    red: f64 = 0.0,
    green: f64 = 0.0,
    blue: f64 = 0.0,
    alpha: f64 = 1.0,
};

/// Viewport.
pub const MTLViewport = extern struct {
    originX: f64 = 0.0,
    originY: f64 = 0.0,
    width: f64,
    height: f64,
    znear: f64 = 0.0,
    zfar: f64 = 1.0,
};

/// Scissor rect.
pub const MTLScissorRect = extern struct {
    x: NSUInteger = 0,
    y: NSUInteger = 0,
    width: NSUInteger,
    height: NSUInteger,
};

// =============================================================================
// Metal Wrapper Types
// =============================================================================

/// Maximum 2D texture dimension supported by Metal (Apple Silicon / macOS GPUs).
/// Metal aborts with a validation assertion if a texture descriptor exceeds this.
pub const MAX_TEXTURE_DIM: u32 = 16384;

/// MTLDevice wrapper.
pub const Device = struct {
    ptr: id,

    /// Create a command queue.
    pub fn newCommandQueue(self: Device) ?CommandQueue {
        const result = msgSendId(self.ptr, sel("newCommandQueue"));
        return if (result) |p| CommandQueue{ .ptr = p } else null;
    }

    /// Create a buffer.
    pub fn newBufferWithLength(self: Device, length: NSUInteger) ?Buffer {
        const s = sel("newBufferWithLength:options:");
        const func: *const fn (id, SEL, NSUInteger, NSUInteger) callconv(.c) ?id = @ptrCast(&objc_msgSend);
        const result = func(self.ptr, s, length, 0); // MTLResourceStorageModeShared = 0
        return if (result) |p| Buffer{ .ptr = p } else null;
    }

    /// Create from opaque pointer.
    pub fn fromPtr(ptr: *anyopaque) Device {
        return .{ .ptr = ptr };
    }

    /// Create the system default device (headless-capable).
    pub fn createSystemDefault() ?Device {
        const p = MTLCreateSystemDefaultDevice() orelse return null;
        return .{ .ptr = p };
    }

    /// Create a buffer initialized with the given bytes (shared storage).
    pub fn newBufferWithBytes(self: Device, bytes: []const u8) ?Buffer {
        const s = sel("newBufferWithBytes:length:options:");
        const func: *const fn (id, SEL, [*]const u8, NSUInteger, NSUInteger) callconv(.c) ?id = @ptrCast(&objc_msgSend);
        const result = func(self.ptr, s, bytes.ptr, bytes.len, 0);
        return if (result) |p| Buffer{ .ptr = p } else null;
    }

    /// Create a 2D texture with explicit usage and storage mode.
    /// Used for render targets that are also read back / sampled.
    pub fn newTexture2D(
        self: Device,
        format: MTLPixelFormat,
        width: u32,
        height: u32,
        usage: NSUInteger,
        storage: MTLStorageMode,
    ) ?Texture {
        return self.newTexture2DWithSwizzle(format, width, height, usage, storage, null);
    }

    /// Create a 2D texture with optional channel swizzle (e.g. A8/L8/L8A8 glyph
    /// and alpha textures).
    pub fn newTexture2DWithSwizzle(
        self: Device,
        format: MTLPixelFormat,
        width: u32,
        height: u32,
        usage: NSUInteger,
        storage: MTLStorageMode,
        swizzle: ?MTLTextureSwizzleChannels,
    ) ?Texture {
        if (width == 0 or height == 0 or width > MAX_TEXTURE_DIM or height > MAX_TEXTURE_DIM) {
            return null;
        }
        const desc_class = cls("MTLTextureDescriptor") orelse return null;
        const s = sel("texture2DDescriptorWithPixelFormat:width:height:mipmapped:");
        const func: *const fn (Class, SEL, NSUInteger, NSUInteger, NSUInteger, BOOL) callconv(.c) ?id =
            @ptrCast(&objc_msgSend);
        const desc = func(desc_class, s, @backingInt(format), width, height, false) orelse return null;

        // desc.setUsage(usage)
        const set_usage: *const fn (id, SEL, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        set_usage(desc, sel("setUsage:"), usage);
        // desc.setStorageMode(storage)
        const set_storage: *const fn (id, SEL, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        set_storage(desc, sel("setStorageMode:"), @backingInt(storage));
        if (swizzle) |channels| {
            const set_swizzle: *const fn (id, SEL, MTLTextureSwizzleChannels) callconv(.c) void =
                @ptrCast(&objc_msgSend);
            set_swizzle(desc, sel("setSwizzle:"), channels);
        }

        const tex = msgSendId1(self.ptr, sel("newTextureWithDescriptor:"), desc) orelse return null;
        return .{ .ptr = tex };
    }

    /// Wrap an MTLTexture around an existing IOSurface — the texture aliases
    /// the surface's memory, so writes to the surface (e.g. a guest scanout
    /// transfer) are visible to the GPU with no upload. Used to eliminate the
    /// per-frame replaceRegion copy on the 2D present path.
    pub fn newTextureFromIOSurface(
        self: Device,
        format: MTLPixelFormat,
        width: u32,
        height: u32,
        surface: *anyopaque,
        usage: NSUInteger,
    ) ?Texture {
        if (width == 0 or height == 0 or width > MAX_TEXTURE_DIM or height > MAX_TEXTURE_DIM) {
            return null;
        }
        const desc_class = cls("MTLTextureDescriptor") orelse return null;
        const s = sel("texture2DDescriptorWithPixelFormat:width:height:mipmapped:");
        const dfunc: *const fn (Class, SEL, NSUInteger, NSUInteger, NSUInteger, BOOL) callconv(.c) ?id =
            @ptrCast(&objc_msgSend);
        const desc = dfunc(desc_class, s, @backingInt(format), width, height, false) orelse return null;

        const set_usage: *const fn (id, SEL, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        set_usage(desc, sel("setUsage:"), usage);
        const set_storage: *const fn (id, SEL, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        set_storage(desc, sel("setStorageMode:"), @backingInt(MTLStorageMode.shared));

        const func: *const fn (id, SEL, id, *anyopaque, NSUInteger) callconv(.c) ?id =
            @ptrCast(&objc_msgSend);
        const tex = func(self.ptr, sel("newTextureWithDescriptor:iosurface:plane:"), desc, surface, 0) orelse
            return null;
        return .{ .ptr = tex };
    }

    /// Compile a Metal shader library from MSL source text. Returns null on
    /// compile failure (the NSError is discarded — callers treat null as
    /// "shader did not compile").
    pub fn newLibraryWithSource(self: Device, source: [*:0]const u8) ?Library {
        const src = nsString(source) orelse return null;
        const s = sel("newLibraryWithSource:options:error:");
        var err: ?id = null;
        const func: *const fn (id, SEL, id, ?id, *?id) callconv(.c) ?id = @ptrCast(&objc_msgSend);
        const lib = func(self.ptr, s, src, null, &err) orelse return null;
        return .{ .ptr = lib };
    }

    /// Create a render pipeline state from a descriptor. Returns null on
    /// failure.
    pub fn newRenderPipelineState(self: Device, desc: RenderPipelineDescriptor) ?RenderPipelineState {
        const s = sel("newRenderPipelineStateWithDescriptor:error:");
        var err: ?id = null;
        const func: *const fn (id, SEL, id, *?id) callconv(.c) ?id = @ptrCast(&objc_msgSend);
        const pso = func(self.ptr, s, desc.ptr, &err) orelse return null;
        return .{ .ptr = pso };
    }

    /// Create a sampler state from a descriptor. Returns null on failure.
    pub fn newSamplerState(self: Device, desc: SamplerDescriptor) ?SamplerState {
        const result = msgSendId1(self.ptr, sel("newSamplerStateWithDescriptor:"), desc.ptr) orelse return null;
        return .{ .ptr = result };
    }

    pub fn newDepthStencilState(self: Device, desc: DepthStencilDescriptor) ?DepthStencilState {
        const result = msgSendId1(self.ptr, sel("newDepthStencilStateWithDescriptor:"), desc.ptr) orelse return null;
        return .{ .ptr = result };
    }
};

/// MTLDepthStencilDescriptor wrapper.
pub const DepthStencilDescriptor = struct {
    ptr: id,

    pub fn create() ?DepthStencilDescriptor {
        const class = cls("MTLDepthStencilDescriptor") orelse return null;
        const inst = msgSendId(msgSendId(@ptrCast(class), sel("alloc")) orelse return null, sel("init")) orelse return null;
        return .{ .ptr = inst };
    }

    pub fn setDepthCompareFunction(self: DepthStencilDescriptor, func: MTLCompareFunction) void {
        const f: *const fn (id, SEL, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        f(self.ptr, sel("setDepthCompareFunction:"), @backingInt(func));
    }

    pub fn setDepthWriteEnabled(self: DepthStencilDescriptor, enabled: bool) void {
        const f: *const fn (id, SEL, bool) callconv(.c) void = @ptrCast(&objc_msgSend);
        f(self.ptr, sel("setDepthWriteEnabled:"), enabled);
    }

    pub fn release(self: DepthStencilDescriptor) void {
        msgSendVoid(self.ptr, sel("release"));
    }
};

/// MTLDepthStencilState wrapper.
pub const DepthStencilState = struct {
    ptr: id,

    pub fn release(self: DepthStencilState) void {
        msgSendVoid(self.ptr, sel("release"));
    }
};

pub const MTLSamplerMinMagFilter = enum(NSUInteger) {
    nearest = 0,
    linear = 1,
};

/// MTLSamplerDescriptor wrapper.
pub const SamplerDescriptor = struct {
    ptr: id,

    pub fn create() ?SamplerDescriptor {
        const class = cls("MTLSamplerDescriptor") orelse return null;
        const obj = msgSendId(class, sel("alloc")) orelse return null;
        const inited = msgSendId(obj, sel("init")) orelse return null;
        return .{ .ptr = inited };
    }

    pub fn setMinMagFilter(self: SamplerDescriptor, filter: MTLSamplerMinMagFilter) void {
        const func: *const fn (id, SEL, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, sel("setMinFilter:"), @backingInt(filter));
        func(self.ptr, sel("setMagFilter:"), @backingInt(filter));
    }

    pub fn release(self: SamplerDescriptor) void {
        msgSendVoid(self.ptr, sel("release"));
    }
};

/// MTLSamplerState wrapper.
pub const SamplerState = struct {
    ptr: id,

    pub fn release(self: SamplerState) void {
        msgSendVoid(self.ptr, sel("release"));
    }
};

/// MTLVertexFormat (subset used for guest vertex attributes).
pub const MTLVertexFormat = enum(NSUInteger) {
    invalid = 0,
    uchar4_normalized = 9,
    short2 = 16,
    float = 28,
    float2 = 29,
    float3 = 30,
    float4 = 31,
    _,
};

/// MTLVertexDescriptor wrapper: describes how vertex attributes are pulled
/// from bound vertex buffers (built from the guest's vertex_elements).
pub const VertexDescriptor = struct {
    ptr: id,

    pub fn create() ?VertexDescriptor {
        const class = cls("MTLVertexDescriptor") orelse return null;
        const p = msgSendId(class, sel("vertexDescriptor")) orelse return null;
        return .{ .ptr = p };
    }

    pub fn setAttribute(
        self: VertexDescriptor,
        index: NSUInteger,
        format: MTLVertexFormat,
        offset: NSUInteger,
        buffer_index: NSUInteger,
    ) void {
        const attrs = msgSendId(self.ptr, sel("attributes")) orelse return;
        const idx_func: *const fn (id, SEL, NSUInteger) callconv(.c) ?id = @ptrCast(&objc_msgSend);
        const att = idx_func(attrs, sel("objectAtIndexedSubscript:"), index) orelse return;
        const set_n: *const fn (id, SEL, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        set_n(att, sel("setFormat:"), @backingInt(format));
        set_n(att, sel("setOffset:"), offset);
        set_n(att, sel("setBufferIndex:"), buffer_index);
    }

    pub fn setLayoutStride(self: VertexDescriptor, index: NSUInteger, stride: NSUInteger) void {
        const layouts = msgSendId(self.ptr, sel("layouts")) orelse return;
        const idx_func: *const fn (id, SEL, NSUInteger) callconv(.c) ?id = @ptrCast(&objc_msgSend);
        const layout = idx_func(layouts, sel("objectAtIndexedSubscript:"), index) orelse return;
        const set_n: *const fn (id, SEL, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        set_n(layout, sel("setStride:"), stride);
    }

    /// Per-buffer step function + rate. A virgl vertex element with a nonzero
    /// instance_divisor advances once per N instances rather than per vertex —
    /// which is how a compositor feeds per-quad data (rects, colours) from a
    /// second vertex buffer.
    pub fn setLayoutStep(
        self: VertexDescriptor,
        index: NSUInteger,
        step: MTLVertexStepFunction,
        rate: NSUInteger,
    ) void {
        const layouts = msgSendId(self.ptr, sel("layouts")) orelse return;
        const idx_func: *const fn (id, SEL, NSUInteger) callconv(.c) ?id = @ptrCast(&objc_msgSend);
        const layout = idx_func(layouts, sel("objectAtIndexedSubscript:"), index) orelse return;
        const set_n: *const fn (id, SEL, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        set_n(layout, sel("setStepFunction:"), @backingInt(step));
        set_n(layout, sel("setStepRate:"), rate);
    }
};

/// MTLVertexStepFunction
pub const MTLVertexStepFunction = enum(NSUInteger) {
    constant = 0,
    per_vertex = 1,
    per_instance = 2,
};

/// MTLLibrary wrapper.
pub const Library = struct {
    ptr: id,

    /// Look up a function by name.
    pub fn newFunction(self: Library, name: [*:0]const u8) ?Function {
        const ns = nsString(name) orelse return null;
        const f = msgSendId1(self.ptr, sel("newFunctionWithName:"), ns) orelse return null;
        return .{ .ptr = f };
    }

    pub fn release(self: Library) void {
        msgSendVoid(self.ptr, sel("release"));
    }
};

/// MTLFunction wrapper.
pub const Function = struct {
    ptr: id,

    pub fn release(self: Function) void {
        msgSendVoid(self.ptr, sel("release"));
    }
};

/// MTLRenderPipelineState wrapper (opaque; bound on an encoder).
pub const RenderPipelineState = struct {
    ptr: id,

    pub fn release(self: RenderPipelineState) void {
        msgSendVoid(self.ptr, sel("release"));
    }
};

/// MTLRenderPassDepthAttachmentDescriptor wrapper.
pub const DepthAttachmentDescriptor = struct {
    ptr: id,

    pub fn setTexture(self: DepthAttachmentDescriptor, texture: id) void {
        const f: *const fn (id, SEL, id) callconv(.c) void = @ptrCast(&objc_msgSend);
        f(self.ptr, sel("setTexture:"), texture);
    }

    pub fn setLoadAction(self: DepthAttachmentDescriptor, action: MTLLoadAction) void {
        const f: *const fn (id, SEL, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        f(self.ptr, sel("setLoadAction:"), @backingInt(action));
    }

    pub fn setStoreAction(self: DepthAttachmentDescriptor, action: MTLStoreAction) void {
        const f: *const fn (id, SEL, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        f(self.ptr, sel("setStoreAction:"), @backingInt(action));
    }

    pub fn setClearDepth(self: DepthAttachmentDescriptor, depth: f64) void {
        const f: *const fn (id, SEL, f64) callconv(.c) void = @ptrCast(&objc_msgSend);
        f(self.ptr, sel("setClearDepth:"), depth);
    }
};

/// MTLRenderPipelineDescriptor wrapper.
pub const RenderPipelineDescriptor = struct {
    ptr: id,

    pub fn create() ?RenderPipelineDescriptor {
        const class = cls("MTLRenderPipelineDescriptor") orelse return null;
        const obj = msgSendId(class, sel("alloc")) orelse return null;
        const inited = msgSendId(obj, sel("init")) orelse return null;
        return .{ .ptr = inited };
    }

    pub fn setVertexFunction(self: RenderPipelineDescriptor, func: Function) void {
        const s = sel("setVertexFunction:");
        const f: *const fn (id, SEL, id) callconv(.c) void = @ptrCast(&objc_msgSend);
        f(self.ptr, s, func.ptr);
    }

    pub fn setFragmentFunction(self: RenderPipelineDescriptor, func: Function) void {
        const s = sel("setFragmentFunction:");
        const f: *const fn (id, SEL, id) callconv(.c) void = @ptrCast(&objc_msgSend);
        f(self.ptr, s, func.ptr);
    }

    pub fn setVertexDescriptor(self: RenderPipelineDescriptor, vd: VertexDescriptor) void {
        const f: *const fn (id, SEL, id) callconv(.c) void = @ptrCast(&objc_msgSend);
        f(self.ptr, sel("setVertexDescriptor:"), vd.ptr);
    }

    /// Set the pixel format of color attachment 0.
    pub fn setColorFormat0(self: RenderPipelineDescriptor, format: MTLPixelFormat) void {
        self.setColorFormatN(0, format);
    }

    /// Set the pixel format of color attachment `idx` (MRT).
    pub fn setColorFormatN(self: RenderPipelineDescriptor, idx: NSUInteger, format: MTLPixelFormat) void {
        const arr = msgSendId(self.ptr, sel("colorAttachments")) orelse return;
        const idx_func: *const fn (id, SEL, NSUInteger) callconv(.c) ?id = @ptrCast(&objc_msgSend);
        const att = idx_func(arr, sel("objectAtIndexedSubscript:"), idx) orelse return;
        const fmt_func: *const fn (id, SEL, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        fmt_func(att, sel("setPixelFormat:"), @backingInt(format));
    }

    pub fn setDepthFormat(self: RenderPipelineDescriptor, format: MTLPixelFormat) void {
        const f: *const fn (id, SEL, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        f(self.ptr, sel("setDepthAttachmentPixelFormat:"), @backingInt(format));
    }

    /// Standard "over" alpha blending on color attachment 0 (source-alpha,
    /// one-minus-source-alpha) — for the cursor sprite drawn on top of the
    /// already-blitted framebuffer, which needs blending unlike the base
    /// present path (a pure blit, no shaders, no compositing at all).
    pub fn enableStandardAlphaBlending(self: RenderPipelineDescriptor) void {
        const arr = msgSendId(self.ptr, sel("colorAttachments")) orelse return;
        const idx_func: *const fn (id, SEL, NSUInteger) callconv(.c) ?id = @ptrCast(&objc_msgSend);
        const att = idx_func(arr, sel("objectAtIndexedSubscript:"), 0) orelse return;
        const set_bool: *const fn (id, SEL, BOOL) callconv(.c) void = @ptrCast(&objc_msgSend);
        set_bool(att, sel("setBlendingEnabled:"), true);
        const set_n: *const fn (id, SEL, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        set_n(att, sel("setRgbBlendOperation:"), 0); // MTLBlendOperationAdd
        set_n(att, sel("setAlphaBlendOperation:"), 0);
        set_n(att, sel("setSourceRGBBlendFactor:"), 4); // MTLBlendFactorSourceAlpha
        set_n(att, sel("setSourceAlphaBlendFactor:"), 4);
        set_n(att, sel("setDestinationRGBBlendFactor:"), 5); // MTLBlendFactorOneMinusSourceAlpha
        set_n(att, sel("setDestinationAlphaBlendFactor:"), 5);
    }

    /// Configure color-attachment-0 blending with explicit Metal factors
    /// and operations (translated from the guest's Gallium blend state).
    /// Values are raw MTLBlendFactor / MTLBlendOperation / color-write-mask
    /// enum integers.
    pub fn setColorBlend(
        self: RenderPipelineDescriptor,
        enabled: bool,
        rgb_op: NSUInteger,
        alpha_op: NSUInteger,
        src_rgb: NSUInteger,
        dst_rgb: NSUInteger,
        src_alpha: NSUInteger,
        dst_alpha: NSUInteger,
        write_mask: NSUInteger,
    ) void {
        const arr = msgSendId(self.ptr, sel("colorAttachments")) orelse return;
        const idx_func: *const fn (id, SEL, NSUInteger) callconv(.c) ?id = @ptrCast(&objc_msgSend);
        const att = idx_func(arr, sel("objectAtIndexedSubscript:"), 0) orelse return;
        const set_bool: *const fn (id, SEL, BOOL) callconv(.c) void = @ptrCast(&objc_msgSend);
        const set_n: *const fn (id, SEL, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        set_n(att, sel("setWriteMask:"), write_mask);
        set_bool(att, sel("setBlendingEnabled:"), enabled);
        if (!enabled) return;
        set_n(att, sel("setRgbBlendOperation:"), rgb_op);
        set_n(att, sel("setAlphaBlendOperation:"), alpha_op);
        set_n(att, sel("setSourceRGBBlendFactor:"), src_rgb);
        set_n(att, sel("setSourceAlphaBlendFactor:"), src_alpha);
        set_n(att, sel("setDestinationRGBBlendFactor:"), dst_rgb);
        set_n(att, sel("setDestinationAlphaBlendFactor:"), dst_alpha);
    }

    pub fn release(self: RenderPipelineDescriptor) void {
        msgSendVoid(self.ptr, sel("release"));
    }
};

/// MTLColorWriteMask.all (R|G|B|A).
pub const MTLColorWriteMaskAll: NSUInteger = 0xf;

/// MTLCommandQueue wrapper.
pub const CommandQueue = struct {
    ptr: id,

    /// Create a command buffer.
    pub fn commandBuffer(self: CommandQueue) ?CommandBuffer {
        const result = msgSendId(self.ptr, sel("commandBuffer"));
        return if (result) |p| CommandBuffer{ .ptr = p } else null;
    }

    pub fn fromPtr(ptr: *anyopaque) CommandQueue {
        return .{ .ptr = ptr };
    }
};

/// MTLCommandBuffer wrapper.
pub const CommandBuffer = struct {
    ptr: id,

    /// Create a render command encoder.
    pub fn renderCommandEncoderWithDescriptor(self: CommandBuffer, desc: RenderPassDescriptor) ?RenderCommandEncoder {
        const result = msgSendId1(self.ptr, sel("renderCommandEncoderWithDescriptor:"), desc.ptr);
        return if (result) |p| RenderCommandEncoder{ .ptr = p } else null;
    }

    /// Create a blit command encoder.
    pub fn blitCommandEncoder(self: CommandBuffer) ?BlitCommandEncoder {
        const result = msgSendId(self.ptr, sel("blitCommandEncoder"));
        return if (result) |p| BlitCommandEncoder{ .ptr = p } else null;
    }

    /// Present a drawable.
    pub fn presentDrawable(self: CommandBuffer, drawable: Drawable) void {
        const s = sel("presentDrawable:");
        const func: *const fn (id, SEL, id) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, drawable.ptr);
    }

    /// Commit the command buffer.
    pub fn commit(self: CommandBuffer) void {
        msgSendVoid(self.ptr, sel("commit"));
    }

    /// Wait until completed.
    pub fn waitUntilCompleted(self: CommandBuffer) void {
        msgSendVoid(self.ptr, sel("waitUntilCompleted"));
    }

    /// Get status.
    pub fn status(self: CommandBuffer) MTLCommandBufferStatus {
        const s = sel("status");
        const func: *const fn (id, SEL) callconv(.c) NSUInteger = @ptrCast(&objc_msgSend);
        return @fromBackingInt(@intCast(func(self.ptr, s)));
    }

    pub fn retain(self: CommandBuffer) void {
        retainObj(self.ptr);
    }

    pub fn release(self: CommandBuffer) void {
        releaseObj(self.ptr);
    }
};

/// MTLRenderPassDescriptor wrapper.
pub const RenderPassDescriptor = struct {
    ptr: id,

    /// Create a new render pass descriptor.
    pub fn create() ?RenderPassDescriptor {
        const class = cls("MTLRenderPassDescriptor") orelse return null;
        const result = msgSendId(class, sel("renderPassDescriptor"));
        return if (result) |p| RenderPassDescriptor{ .ptr = p } else null;
    }

    /// Get color attachments.
    /// The pass's depth attachment descriptor.
    pub fn depthAttachment(self: RenderPassDescriptor) ?DepthAttachmentDescriptor {
        const result = msgSendId(self.ptr, sel("depthAttachment")) orelse return null;
        return .{ .ptr = result };
    }

    pub fn colorAttachments(self: RenderPassDescriptor) ?ColorAttachmentArray {
        const result = msgSendId(self.ptr, sel("colorAttachments"));
        return if (result) |p| ColorAttachmentArray{ .ptr = p } else null;
    }
};

/// Color attachment array.
pub const ColorAttachmentArray = struct {
    ptr: id,

    /// Get attachment at index.
    pub fn objectAtIndex(self: ColorAttachmentArray, index: NSUInteger) ?ColorAttachment {
        const s = sel("objectAtIndexedSubscript:");
        const func: *const fn (id, SEL, NSUInteger) callconv(.c) ?id = @ptrCast(&objc_msgSend);
        const result = func(self.ptr, s, index);
        return if (result) |p| ColorAttachment{ .ptr = p } else null;
    }
};

/// Color attachment.
pub const ColorAttachment = struct {
    ptr: id,

    /// Set texture.
    pub fn setTexture(self: ColorAttachment, texture: ?id) void {
        const s = sel("setTexture:");
        const func: *const fn (id, SEL, ?id) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, texture);
    }

    /// Set load action.
    pub fn setLoadAction(self: ColorAttachment, action: MTLLoadAction) void {
        const s = sel("setLoadAction:");
        const func: *const fn (id, SEL, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, @backingInt(action));
    }

    /// Set store action.
    pub fn setStoreAction(self: ColorAttachment, action: MTLStoreAction) void {
        const s = sel("setStoreAction:");
        const func: *const fn (id, SEL, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, @backingInt(action));
    }

    /// Set clear color.
    pub fn setClearColor(self: ColorAttachment, color: MTLClearColor) void {
        const s = sel("setClearColor:");
        const func: *const fn (id, SEL, MTLClearColor) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, color);
    }
};

/// MTLRenderCommandEncoder wrapper.
pub const RenderCommandEncoder = struct {
    ptr: id,

    /// Set viewport.
    pub fn setViewport(self: RenderCommandEncoder, viewport: MTLViewport) void {
        const s = sel("setViewport:");
        const func: *const fn (id, SEL, MTLViewport) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, viewport);
    }

    /// Set scissor rect.
    pub fn setScissorRect(self: RenderCommandEncoder, rect: MTLScissorRect) void {
        const s = sel("setScissorRect:");
        const func: *const fn (id, SEL, MTLScissorRect) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, rect);
    }

    /// Set render pipeline state.
    pub fn setRenderPipelineState(self: RenderCommandEncoder, pipeline: id) void {
        const s = sel("setRenderPipelineState:");
        const func: *const fn (id, SEL, id) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, pipeline);
    }

    /// Set inline vertex bytes (small data, ≤4KB, no separate MTLBuffer).
    pub fn setVertexBytes(self: RenderCommandEncoder, bytes: [*]const u8, len: NSUInteger, index: NSUInteger) void {
        const s = sel("setVertexBytes:length:atIndex:");
        const func: *const fn (id, SEL, [*]const u8, NSUInteger, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, bytes, len, index);
    }

    /// Set inline fragment bytes (small uniforms, ≤4KB).
    pub fn setFragmentBytes(self: RenderCommandEncoder, bytes: [*]const u8, len: NSUInteger, index: NSUInteger) void {
        const s = sel("setFragmentBytes:length:atIndex:");
        const func: *const fn (id, SEL, [*]const u8, NSUInteger, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, bytes, len, index);
    }

    /// Set vertex buffer.
    pub fn setVertexBuffer(self: RenderCommandEncoder, buffer: ?Buffer, offset: NSUInteger, index: NSUInteger) void {
        const s = sel("setVertexBuffer:offset:atIndex:");
        const func: *const fn (id, SEL, ?id, NSUInteger, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, if (buffer) |b| b.ptr else null, offset, index);
    }

    /// Set fragment buffer.
    pub fn setFragmentBuffer(self: RenderCommandEncoder, buffer: ?Buffer, offset: NSUInteger, index: NSUInteger) void {
        const s = sel("setFragmentBuffer:offset:atIndex:");
        const func: *const fn (id, SEL, ?id, NSUInteger, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, if (buffer) |b| b.ptr else null, offset, index);
    }

    /// Set fragment texture.
    pub fn setFragmentTexture(self: RenderCommandEncoder, texture: ?id, index: NSUInteger) void {
        const s = sel("setFragmentTexture:atIndex:");
        const func: *const fn (id, SEL, ?id, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, texture, index);
    }

    /// Set fragment sampler state.
    pub fn setDepthStencilState(self: RenderCommandEncoder, dss: DepthStencilState) void {
        const f: *const fn (id, SEL, id) callconv(.c) void = @ptrCast(&objc_msgSend);
        f(self.ptr, sel("setDepthStencilState:"), dss.ptr);
    }

    pub fn setFragmentSamplerState(self: RenderCommandEncoder, sampler: ?SamplerState, index: NSUInteger) void {
        const s = sel("setFragmentSamplerState:atIndex:");
        const func: *const fn (id, SEL, ?id, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, if (sampler) |smp| smp.ptr else null, index);
    }

    /// Draw primitives.
    pub fn drawPrimitivesInstanced(self: RenderCommandEncoder, ptype: MTLPrimitiveType, start: NSUInteger, count: NSUInteger, instances: NSUInteger) void {
        const s = sel("drawPrimitives:vertexStart:vertexCount:instanceCount:");
        const func: *const fn (id, SEL, NSUInteger, NSUInteger, NSUInteger, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, @backingInt(ptype), start, count, instances);
    }

    pub fn drawIndexedPrimitivesInstanced(self: RenderCommandEncoder, ptype: MTLPrimitiveType, count: NSUInteger, indexType: MTLIndexType, indexBuffer: Buffer, indexOffset: NSUInteger, instances: NSUInteger) void {
        const s = sel("drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:");
        const func: *const fn (id, SEL, NSUInteger, NSUInteger, NSUInteger, id, NSUInteger, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, @backingInt(ptype), count, @backingInt(indexType), indexBuffer.ptr, indexOffset, instances);
    }

    pub fn drawPrimitives(self: RenderCommandEncoder, ptype: MTLPrimitiveType, start: NSUInteger, count: NSUInteger) void {
        const s = sel("drawPrimitives:vertexStart:vertexCount:");
        const func: *const fn (id, SEL, NSUInteger, NSUInteger, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, @backingInt(ptype), start, count);
    }

    /// Draw indexed primitives.
    pub fn drawIndexedPrimitives(
        self: RenderCommandEncoder,
        ptype: MTLPrimitiveType,
        count: NSUInteger,
        indexType: MTLIndexType,
        indexBuffer: Buffer,
        indexOffset: NSUInteger,
    ) void {
        const s = sel("drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:");
        const func: *const fn (id, SEL, NSUInteger, NSUInteger, NSUInteger, id, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, @backingInt(ptype), count, @backingInt(indexType), indexBuffer.ptr, indexOffset);
    }

    /// End encoding.
    pub fn endEncoding(self: RenderCommandEncoder) void {
        msgSendVoid(self.ptr, sel("endEncoding"));
    }

    pub fn retain(self: RenderCommandEncoder) void {
        retainObj(self.ptr);
    }

    pub fn release(self: RenderCommandEncoder) void {
        releaseObj(self.ptr);
    }
};

/// MTLBuffer wrapper.
pub const Buffer = struct {
    ptr: id,

    /// Get buffer contents.
    pub fn contents(self: Buffer) ?[*]u8 {
        const result = msgSendId(self.ptr, sel("contents"));
        return @ptrCast(result);
    }

    /// Get buffer length.
    pub fn length(self: Buffer) NSUInteger {
        const s = sel("length");
        const func: *const fn (id, SEL) callconv(.c) NSUInteger = @ptrCast(&objc_msgSend);
        return func(self.ptr, s);
    }

    pub fn release(self: Buffer) void {
        msgSendVoid(self.ptr, sel("release"));
    }
};

/// CAMetalDrawable wrapper.
pub const Drawable = struct {
    ptr: id,

    /// Get the texture.
    pub fn texture(self: Drawable) ?id {
        return msgSendId(self.ptr, sel("texture"));
    }
};

/// CAMetalLayer wrapper.
pub const MetalLayer = struct {
    ptr: id,

    /// Get next drawable.
    pub fn nextDrawable(self: MetalLayer) ?Drawable {
        const result = msgSendId(self.ptr, sel("nextDrawable"));
        return if (result) |p| Drawable{ .ptr = p } else null;
    }

    /// Set device.
    pub fn setDevice(self: MetalLayer, device: Device) void {
        const s = sel("setDevice:");
        const func: *const fn (id, SEL, id) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, device.ptr);
    }

    /// Set pixel format.
    pub fn setPixelFormat(self: MetalLayer, format: MTLPixelFormat) void {
        const s = sel("setPixelFormat:");
        const func: *const fn (id, SEL, NSUInteger) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, @backingInt(format));
    }

    /// Set drawable size.
    pub fn setDrawableSize(self: MetalLayer, width: f64, height: f64) void {
        const Size = extern struct { width: f64, height: f64 };
        const s = sel("setDrawableSize:");
        const func: *const fn (id, SEL, Size) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, .{ .width = width, .height = height });
    }

    /// Current drawable size in pixels. CGSize is a two-double HFA, so on
    /// arm64 it comes back in registers via plain objc_msgSend.
    pub fn drawableSize(self: MetalLayer) struct { width: f64, height: f64 } {
        const Size = extern struct { width: f64, height: f64 };
        const s = sel("drawableSize");
        const func: *const fn (id, SEL) callconv(.c) Size = @ptrCast(&objc_msgSend);
        const size = func(self.ptr, s);
        return .{ .width = size.width, .height = size.height };
    }

    pub fn fromPtr(ptr: *anyopaque) MetalLayer {
        return .{ .ptr = ptr };
    }
};

// =============================================================================
// Textures & Blit
// =============================================================================

pub const MTLOrigin = extern struct {
    x: NSUInteger = 0,
    y: NSUInteger = 0,
    z: NSUInteger = 0,
};

pub const MTLSize = extern struct {
    width: NSUInteger,
    height: NSUInteger,
    depth: NSUInteger = 1,
};

pub const MTLRegion = extern struct {
    origin: MTLOrigin = .{},
    size: MTLSize,
};

/// MTLTexture wrapper.
pub const Texture = struct {
    ptr: id,

    /// Create a 2D texture view with explicit pixel format and channel swizzle.
    pub fn newSwizzledView(
        self: Texture,
        format: MTLPixelFormat,
        swizzle: MTLTextureSwizzleChannels,
    ) ?Texture {
        const s = sel("newTextureViewWithPixelFormat:textureType:levels:slices:swizzle:");
        const func: *const fn (
            id,
            SEL,
            NSUInteger,
            NSUInteger,
            NSRange,
            NSRange,
            MTLTextureSwizzleChannels,
        ) callconv(.c) ?id = @ptrCast(&objc_msgSend);
        const view = func(
            self.ptr,
            s,
            @backingInt(format),
            2, // MTLTextureType2D
            .{ .location = 0, .length = 1 },
            .{ .location = 0, .length = 1 },
            swizzle,
        ) orelse return null;
        return .{ .ptr = view };
    }

    /// Upload pixel data into the texture.
    pub fn replaceRegion(
        self: Texture,
        region: MTLRegion,
        mipmap_level: NSUInteger,
        bytes: [*]const u8,
        bytes_per_row: NSUInteger,
    ) void {
        const s = sel("replaceRegion:mipmapLevel:withBytes:bytesPerRow:");
        const func: *const fn (
            id,
            SEL,
            MTLRegion,
            NSUInteger,
            [*]const u8,
            NSUInteger,
        ) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, region, mipmap_level, bytes, bytes_per_row);
    }

    /// Read pixel data out of the texture into a host buffer.
    pub fn getBytes(
        self: Texture,
        out: [*]u8,
        bytes_per_row: NSUInteger,
        region: MTLRegion,
        mipmap_level: NSUInteger,
    ) void {
        const s = sel("getBytes:bytesPerRow:fromRegion:mipmapLevel:");
        const func: *const fn (id, SEL, [*]u8, NSUInteger, MTLRegion, NSUInteger) callconv(.c) void =
            @ptrCast(&objc_msgSend);
        func(self.ptr, s, out, bytes_per_row, region, mipmap_level);
    }

    pub fn release(self: Texture) void {
        msgSendVoid(self.ptr, sel("release"));
    }
};

/// Create a 2D texture on the device.
pub fn createTexture2D(device: Device, format: MTLPixelFormat, width: u32, height: u32) ?Texture {
    if (width == 0 or height == 0 or width > MAX_TEXTURE_DIM or height > MAX_TEXTURE_DIM) {
        return null;
    }
    const desc_class = cls("MTLTextureDescriptor") orelse return null;
    const s = sel("texture2DDescriptorWithPixelFormat:width:height:mipmapped:");
    const func: *const fn (
        Class,
        SEL,
        NSUInteger,
        NSUInteger,
        NSUInteger,
        BOOL,
    ) callconv(.c) ?id = @ptrCast(&objc_msgSend);
    const desc = func(desc_class, s, @backingInt(format), width, height, false) orelse
        return null;

    const tex = msgSendId1(device.ptr, sel("newTextureWithDescriptor:"), desc) orelse
        return null;
    return .{ .ptr = tex };
}

/// MTLBlitCommandEncoder wrapper.
pub const BlitCommandEncoder = struct {
    ptr: id,

    pub fn copyTexture(
        self: BlitCommandEncoder,
        src: id,
        src_origin: MTLOrigin,
        src_size: MTLSize,
        dst: id,
        dst_origin: MTLOrigin,
    ) void {
        const s = sel("copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:" ++
            "toTexture:destinationSlice:destinationLevel:destinationOrigin:");
        const func: *const fn (
            id,
            SEL,
            id,
            NSUInteger,
            NSUInteger,
            MTLOrigin,
            MTLSize,
            id,
            NSUInteger,
            NSUInteger,
            MTLOrigin,
        ) callconv(.c) void = @ptrCast(&objc_msgSend);
        func(self.ptr, s, src, 0, 0, src_origin, src_size, dst, 0, 0, dst_origin);
    }

    pub fn endEncoding(self: BlitCommandEncoder) void {
        msgSendVoid(self.ptr, sel("endEncoding"));
    }
};

// =============================================================================
// Frame Renderer
// =============================================================================

/// Hardware cursor sprite to composite on top of the framebuffer, in the
/// scanout's own pixel coordinate space (same units as `width`/`height`
/// passed to `renderFramebuffer`).
pub const CursorInfo = struct {
    data: []const u8,
    width: u32,
    height: u32,
    hot_x: u32,
    hot_y: u32,
    x: i32,
    y: i32,
    generation: u64,
};

/// Snapshot of cursor geometry for lock-free drawing after the sprite texture
/// has been uploaded.
pub const CursorPlacement = struct {
    width: u32,
    height: u32,
    hot_x: u32,
    hot_y: u32,
    x: i32,
    y: i32,
};

/// Vertex layout matching `cursor_shader_source` below: `float2 position`
/// (NDC) + `float2 texcoord`.
const CursorVertex = extern struct {
    pos: [2]f32,
    uv: [2]f32,
};

/// Textured, alpha-blended quad — the cursor sprite is drawn on top of the
/// already-blitted framebuffer, which itself is a pure (non-blending) blit.
const cursor_shader_source =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\
    \\struct CursorVertexIn {
    \\    float2 position;
    \\    float2 texcoord;
    \\};
    \\
    \\struct CursorVertexOut {
    \\    float4 position [[position]];
    \\    float2 texcoord;
    \\};
    \\
    \\vertex CursorVertexOut bobrvm_cursor_vertex(
    \\    const device CursorVertexIn* verts [[buffer(0)]],
    \\    uint vid [[vertex_id]]
    \\) {
    \\    CursorVertexOut out;
    \\    out.position = float4(verts[vid].position, 0.0, 1.0);
    \\    out.texcoord = verts[vid].texcoord;
    \\    return out;
    \\}
    \\
    \\fragment float4 bobrvm_cursor_fragment(
    \\    CursorVertexOut in [[stage_in]],
    \\    texture2d<float> tex [[texture(0)]],
    \\    sampler samp [[sampler(0)]]
    \\) {
    \\    return tex.sample(samp, in.texcoord);
    \\}
;

/// Double-buffered IOSurface / MTLTexture present slot owned by FrameRenderer.
/// Snapshotting the visible scanout rect into the back slot while holding
/// `scanout_mutex` decouples guest writes from the in-flight Metal blit so
/// frames never tear, without calling waitUntilCompleted() on the current frame.
const SwapSlot = struct {
    surface: ?iosurface.IOSurface = null,
    texture: ?Texture = null,
    width: u32 = 0,
    height: u32 = 0,
    in_flight_cmd: ?CommandBuffer = null,

    fn isComplete(self: *const SwapSlot) bool {
        const cmd = self.in_flight_cmd orelse return true;
        const st = cmd.status();
        return st == .completed or st == .@"error";
    }

    fn waitReady(self: *SwapSlot) void {
        if (self.in_flight_cmd) |cmd| {
            const st = cmd.status();
            if (st != .completed and st != .@"error") {
                cmd.waitUntilCompleted();
            }
            cmd.release();
            self.in_flight_cmd = null;
        }
    }

    fn ensure(self: *SwapSlot, device: Device, width: u32, height: u32) bool {
        if (width == 0 or height == 0 or width > MAX_TEXTURE_DIM or height > MAX_TEXTURE_DIM) {
            return false;
        }
        if (self.texture != null and self.width == width and self.height == height) return true;
        self.deinit();

        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);

        if (iosurface.IOSurface.createBGRA(width, height)) |surf| {
            if (device.newTextureFromIOSurface(
                .bgra8Unorm,
                width,
                height,
                surf.ref,
                MTLTextureUsage.shader_read,
            )) |tex| {
                self.surface = surf;
                self.texture = tex;
                self.width = width;
                self.height = height;
                return true;
            }
            surf.release();
        }

        const tex = createTexture2D(device, .bgra8Unorm, width, height) orelse return false;
        self.texture = tex;
        self.width = width;
        self.height = height;
        return true;
    }

    fn deinit(self: *SwapSlot) void {
        self.waitReady();
        if (self.texture) |tex| {
            tex.release();
            self.texture = null;
        }
        if (self.surface) |surf| {
            surf.release();
            self.surface = null;
        }
        self.width = 0;
        self.height = 0;
    }
};

/// Frame renderer for encoding Metal commands.
pub const FrameRenderer = struct {
    pub const SWAPCHAIN_LEN: usize = 2;

    device: Device,
    queue: CommandQueue,
    layer: MetalLayer,

    /// Double-buffered present swapchain eliminating the single-buffered
    /// IOSurface race between guest writes and in-flight Metal blits.
    swap_slots: [SWAPCHAIN_LEN]SwapSlot = .{ .{}, .{} },
    swap_index: usize = 0,
    swap_valid: bool = false,
    swap_last_gen: ?u64 = null,
    swap_last_w: u32 = 0,
    swap_last_h: u32 = 0,
    swap_last_src_x: u32 = 0,
    swap_last_src_y: u32 = 0,

    /// Cached staging texture for the fallback (copying) framebuffer path.
    fb_texture: ?Texture = null,
    fb_width: u32 = 0,
    fb_height: u32 = 0,
    fb_last_gen: ?u64 = null,

    /// Cached texture aliasing the current scanout IOSurface (zero-copy path).
    /// Keyed on kernel IOSurfaceID (falling back to pointer when ID == 0) so a
    /// freed-and-reused address never aliases a stale texture.
    surface_texture: ?Texture = null,
    surface_ref: ?*anyopaque = null,
    surface_id: u32 = 0,
    surface_width: u32 = 0,
    surface_height: u32 = 0,

    /// Hardware cursor rendering: lazily-built pipeline + sampler, plus a
    /// texture cache for the sprite (re-uploaded only when its content hash
    /// or size changes, not on cursor-only moves).
    cursor_pipeline: ?RenderPipelineState = null,
    cursor_sampler: ?SamplerState = null,
    cursor_texture: ?Texture = null,
    cursor_tex_width: u32 = 0,
    cursor_tex_height: u32 = 0,
    cursor_last_gen: ?u64 = null,
    cursor_data_hash: u64 = 0,
    cursor_data_valid: bool = false,

    /// Initialize with opaque pointers from Swift.
    pub fn init(
        mtl_device: *anyopaque,
        mtl_layer: *anyopaque,
        mtl_queue: *anyopaque,
    ) FrameRenderer {
        return .{
            .device = Device.fromPtr(mtl_device),
            .queue = CommandQueue.fromPtr(mtl_queue),
            .layer = MetalLayer.fromPtr(mtl_layer),
        };
    }

    pub fn deinit(self: *FrameRenderer) void {
        for (&self.swap_slots) |*slot| slot.deinit();
        self.swap_valid = false;
        self.swap_last_gen = null;
        if (self.fb_texture) |tex| tex.release();
        self.fb_texture = null;
        self.fb_last_gen = null;
        if (self.surface_texture) |tex| tex.release();
        self.surface_texture = null;
        self.surface_ref = null;
        self.surface_id = 0;
        if (self.cursor_pipeline) |p| p.release();
        self.cursor_pipeline = null;
        if (self.cursor_sampler) |s| s.release();
        self.cursor_sampler = null;
        if (self.cursor_texture) |t| t.release();
        self.cursor_texture = null;
        self.cursor_last_gen = null;
        self.cursor_data_valid = false;
    }

    /// Build the cursor pipeline + sampler on first use. Returns false if
    /// shader compilation or pipeline creation failed (caller just skips
    /// drawing the cursor for this frame — the base framebuffer still
    /// presents fine either way).
    fn ensureCursorPipeline(self: *FrameRenderer) bool {
        if (self.cursor_pipeline != null and self.cursor_sampler != null) return true;

        if (self.cursor_pipeline == null) {
            const lib = self.device.newLibraryWithSource(cursor_shader_source) orelse return false;
            defer lib.release();
            const vs = lib.newFunction("bobrvm_cursor_vertex") orelse return false;
            defer vs.release();
            const fs = lib.newFunction("bobrvm_cursor_fragment") orelse return false;
            defer fs.release();

            const desc = RenderPipelineDescriptor.create() orelse return false;
            defer desc.release();
            desc.setVertexFunction(vs);
            desc.setFragmentFunction(fs);
            desc.setColorFormat0(.bgra8Unorm);
            desc.enableStandardAlphaBlending();

            self.cursor_pipeline = self.device.newRenderPipelineState(desc) orelse return false;
        }

        if (self.cursor_sampler == null) {
            const sdesc = SamplerDescriptor.create() orelse return false;
            defer sdesc.release();
            sdesc.setMinMagFilter(.nearest);
            self.cursor_sampler = self.device.newSamplerState(sdesc) orelse return false;
        }

        return true;
    }

    /// Render a frame with the given clear color.
    /// Returns true if frame was successfully rendered.
    pub fn renderFrame(self: *FrameRenderer, clear_color: MTLClearColor) bool {
        // Autorelease pool to prevent Metal object leaks
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);

        // Get next drawable
        const drawable = self.layer.nextDrawable() orelse return false;
        const texture = drawable.texture() orelse return false;

        // Create command buffer
        const cmd_buffer = self.queue.commandBuffer() orelse return false;

        // Create render pass descriptor
        const pass_desc = RenderPassDescriptor.create() orelse return false;
        const color_attachments = pass_desc.colorAttachments() orelse return false;
        const attachment = color_attachments.objectAtIndex(0) orelse return false;

        attachment.setTexture(texture);
        attachment.setLoadAction(.clear);
        attachment.setStoreAction(.store);
        attachment.setClearColor(clear_color);

        // Create render encoder
        const encoder = cmd_buffer.renderCommandEncoderWithDescriptor(pass_desc) orelse return false;

        // TODO: Encode actual draw commands from GPU context
        // For now, just clear the screen

        encoder.endEncoding();

        // Present and commit
        cmd_buffer.presentDrawable(drawable);
        cmd_buffer.commit();

        return true;
    }

    /// Render a frame with framebuffer data (2D scanout).
    ///
    /// When `surface` is non-null the pixels already live in that IOSurface, so
    /// we blit a texture that aliases it directly — no CPU->GPU upload. When it
    /// is null we fall back to uploading `data` into a staging texture via
    /// replaceRegion. Either way the source is blitted to the drawable; the
    /// layer's drawable size is pinned to the framebuffer size and
    /// CoreAnimation scales it to the view.
    /// Source placement of the visible scanout within the backing resource.
    /// fbdev re-modesets to a smaller mode by scanning a sub-rect of the
    /// same (never-shrinking) framebuffer, so the resource can be larger
    /// than what is displayed.
    pub const SrcRect = struct {
        x: u32 = 0,
        y: u32 = 0,
        full_width: u32,
        full_height: u32,
    };

    /// Upload fallback CPU framebuffer pixels into the staging texture while
    /// the caller holds the scanout lock. Skips `replaceRegion` completely when
    /// `fb_generation` matches `fb_last_gen` (e.g. cursor-only redraws).
    pub fn prepareFallbackFramebuffer(
        self: *FrameRenderer,
        data: []const u8,
        full_width: u32,
        full_height: u32,
        fb_generation: u64,
    ) bool {
        if (full_width == 0 or full_height == 0) return false;
        const row_bytes = std.math.mul(usize, @as(usize, full_width), 4) catch return false;
        const needed = std.math.mul(usize, row_bytes, @as(usize, full_height)) catch return false;
        if (data.len < needed) return false;

        if (self.fb_texture == null or self.fb_width != full_width or
            self.fb_height != full_height)
        {
            const pool = objc_autoreleasePoolPush();
            defer objc_autoreleasePoolPop(pool);
            if (self.fb_texture) |tex| {
                tex.release();
                self.fb_texture = null;
            }
            self.fb_texture = createTexture2D(self.device, .bgra8Unorm, full_width, full_height) orelse
                return false;
            self.fb_width = full_width;
            self.fb_height = full_height;
            self.fb_last_gen = null;
        }

        if (self.fb_last_gen != fb_generation) {
            self.fb_texture.?.replaceRegion(
                .{ .size = .{ .width = full_width, .height = full_height } },
                0,
                data.ptr,
                @as(NSUInteger, full_width) * 4,
            );
            self.fb_last_gen = fb_generation;
        }
        return true;
    }

    /// Upload cursor sprite pixels while the caller holds the scanout lock,
    /// returning a lock-free placement snapshot. Skips `replaceRegion` when the
    /// cursor pixels did not change (e.g. `move_cursor` only updated x/y).
    pub fn prepareCursorTexture(self: *FrameRenderer, cur: CursorInfo) ?CursorPlacement {
        if (cur.width == 0 or cur.height == 0) return null;
        const needed = std.math.mul(usize, @as(usize, cur.width) * 4, cur.height) catch return null;
        if (cur.data.len < needed) return null;

        if (self.cursor_texture == null or self.cursor_tex_width != cur.width or
            self.cursor_tex_height != cur.height)
        {
            const pool = objc_autoreleasePoolPush();
            defer objc_autoreleasePoolPop(pool);
            if (self.cursor_texture) |tex| {
                tex.release();
                self.cursor_texture = null;
            }
            self.cursor_texture = createTexture2D(self.device, .bgra8Unorm, cur.width, cur.height) orelse return null;
            self.cursor_tex_width = cur.width;
            self.cursor_tex_height = cur.height;
            self.cursor_last_gen = null;
            self.cursor_data_valid = false;
        }

        if (self.cursor_last_gen != cur.generation) {
            const hash = std.hash.Wyhash.hash(0, cur.data[0..needed]);
            if (!self.cursor_data_valid or hash != self.cursor_data_hash) {
                self.cursor_texture.?.replaceRegion(
                    .{ .size = .{ .width = cur.width, .height = cur.height } },
                    0,
                    cur.data.ptr,
                    @as(NSUInteger, cur.width) * 4,
                );
                self.cursor_data_hash = hash;
                self.cursor_data_valid = true;
            }
            self.cursor_last_gen = cur.generation;
        }

        return .{
            .width = cur.width,
            .height = cur.height,
            .hot_x = cur.hot_x,
            .hot_y = cur.hot_y,
            .x = cur.x,
            .y = cur.y,
        };
    }

    /// Snapshot the visible scanout rectangle into a free slot of the
    /// double-buffered swapchain while the caller holds `scanout_mutex`.
    /// Returns the slot index to pass to `presentSwapSlot()` outside the lock.
    /// Reuses the current slot with zero copy on cursor-only redraws when
    /// `fb_generation` and geometry are unchanged.
    pub fn prepareScanoutSnapshot(
        self: *FrameRenderer,
        width: u32,
        height: u32,
        src_rect: SrcRect,
        data: []const u8,
        surface: ?*anyopaque,
        fb_generation: u64,
    ) ?usize {
        if (width == 0 or height == 0) return null;
        const right = std.math.add(u32, src_rect.x, width) catch return null;
        const bottom = std.math.add(u32, src_rect.y, height) catch return null;
        if (right > src_rect.full_width or bottom > src_rect.full_height) return null;

        // Cursor-only redraw: reuse the already-snapshotted slot with zero copy.
        if (self.swap_valid and
            self.swap_last_gen == fb_generation and
            self.swap_last_w == width and
            self.swap_last_h == height and
            self.swap_last_src_x == src_rect.x and
            self.swap_last_src_y == src_rect.y and
            self.swap_slots[self.swap_index].texture != null)
        {
            return self.swap_index;
        }

        // Resolve source memory slice + row stride.
        var src_ptr: [*]const u8 = undefined;
        var src_bpr: usize = 0;
        var src_len: usize = 0;
        if (surface) |surf| {
            const base = iosurface.baseAddressOf(surf) orelse return null;
            const bpr = iosurface.bytesPerRowOf(surf);
            const alloc_sz = iosurface.allocSizeOf(surf);
            if (bpr < @as(usize, src_rect.full_width) * 4 or alloc_sz == 0) return null;
            src_ptr = base;
            src_bpr = bpr;
            src_len = alloc_sz;
        } else {
            const bpr = std.math.mul(usize, @as(usize, src_rect.full_width), 4) catch return null;
            const needed = std.math.mul(usize, bpr, @as(usize, src_rect.full_height)) catch return null;
            if (data.len < needed) return null;
            src_ptr = data.ptr;
            src_bpr = bpr;
            src_len = data.len;
        }

        const dst_bpr = std.math.mul(usize, @as(usize, width), 4) catch return null;
        const src_start_y = std.math.mul(usize, @as(usize, src_rect.y), src_bpr) catch return null;
        const src_start_x = std.math.mul(usize, @as(usize, src_rect.x), 4) catch return null;
        const src_origin_off = std.math.add(usize, src_start_y, src_start_x) catch return null;
        const span_rows = std.math.mul(usize, @as(usize, height - 1), src_bpr) catch return null;
        const src_end_off = std.math.add(
            usize,
            src_origin_off,
            std.math.add(usize, span_rows, dst_bpr) catch return null,
        ) catch return null;
        if (src_end_off > src_len) return null;

        // Pick the alternate slot; if it is still busy on GPU, prefer an idle
        // slot or wait ONLY on the older slot (never on the just-submitted one).
        var next_idx = (self.swap_index + 1) % SWAPCHAIN_LEN;
        if (!self.swap_slots[next_idx].isComplete() and self.swap_slots[self.swap_index].isComplete()) {
            next_idx = self.swap_index;
        }
        const slot = &self.swap_slots[next_idx];
        slot.waitReady();

        if (!slot.ensure(self.device, width, height)) return null;

        if (slot.surface) |dst_surf| {
            const dst_total = std.math.mul(usize, dst_bpr, @as(usize, height)) catch return null;
            const dst = dst_surf.pixels(dst_total);
            if (src_bpr == dst_bpr and src_rect.x == 0) {
                @memcpy(dst, src_ptr[src_origin_off..][0..dst_total]);
            } else {
                var row: usize = 0;
                while (row < height) : (row += 1) {
                    const s_off = src_origin_off + row * src_bpr;
                    const d_off = row * dst_bpr;
                    @memcpy(dst[d_off..][0..dst_bpr], src_ptr[s_off..][0..dst_bpr]);
                }
            }
        } else {
            slot.texture.?.replaceRegion(
                .{ .size = .{ .width = width, .height = height } },
                0,
                src_ptr + src_origin_off,
                src_bpr,
            );
        }

        self.swap_index = next_idx;
        self.swap_valid = true;
        self.swap_last_gen = fb_generation;
        self.swap_last_w = width;
        self.swap_last_h = height;
        self.swap_last_src_x = src_rect.x;
        self.swap_last_src_y = src_rect.y;
        return next_idx;
    }

    /// Present a snapshotted double-buffered swapchain slot completely OUTSIDE
    /// `scanout_mutex`. Retains the committed command buffer on the slot so
    /// the slot cannot be overwritten until the GPU blit completes, without
    /// blocking the current frame with waitUntilCompleted().
    pub fn presentSwapSlot(
        self: *FrameRenderer,
        slot_idx: usize,
        width: u32,
        height: u32,
        cursor: ?CursorPlacement,
    ) bool {
        assert(slot_idx < SWAPCHAIN_LEN);
        assert(width > 0 and height > 0);

        const slot = &self.swap_slots[slot_idx];
        const src_texture = slot.texture orelse return false;
        if (slot.width < width or slot.height < height) return false;

        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);

        const ds = self.layer.drawableSize();
        if (ds.width != @as(f64, @floatFromInt(width)) or ds.height != @as(f64, @floatFromInt(height))) {
            self.layer.setDrawableSize(@floatFromInt(width), @floatFromInt(height));
        }

        const drawable = self.layer.nextDrawable() orelse return false;
        const dst_texture = drawable.texture() orelse return false;
        const cmd_buffer = self.queue.commandBuffer() orelse return false;
        const blit = cmd_buffer.blitCommandEncoder() orelse return false;

        blit.copyTexture(
            src_texture.ptr,
            .{ .x = 0, .y = 0 },
            .{ .width = width, .height = height },
            dst_texture,
            .{},
        );
        blit.endEncoding();

        if (cursor) |cur| {
            self.drawPreparedCursor(cmd_buffer, dst_texture, cur, width, height);
        }

        cmd_buffer.presentDrawable(drawable);
        cmd_buffer.retain();
        cmd_buffer.commit();

        if (slot.in_flight_cmd) |prev| prev.release();
        slot.in_flight_cmd = cmd_buffer;
        return true;
    }

    /// Present a previously prepared framebuffer (either a caller-retained
    /// `surface` IOSurfaceRef or the already-uploaded `fb_texture`) and
    /// optional prepared cursor. Designed to run completely OUTSIDE
    /// `scanout_mutex` so `nextDrawable()` vsync waits and cursor shader
    /// compilation never stall the vCPU thread.
    pub fn presentPrepared(
        self: *FrameRenderer,
        width: u32,
        height: u32,
        src_rect: SrcRect,
        surface: ?*anyopaque,
        cursor: ?CursorPlacement,
    ) bool {
        assert(width > 0 and height > 0);
        assert(src_rect.x + width <= src_rect.full_width);
        assert(src_rect.y + height <= src_rect.full_height);

        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);

        const src_texture: Texture = if (surface) |surf| src: {
            const sid = iosurface.surfaceId(surf);
            const same_surface = if (sid != 0) self.surface_id == sid else self.surface_ref == surf;
            if (self.surface_texture == null or !same_surface or
                self.surface_width != src_rect.full_width or self.surface_height != src_rect.full_height)
            {
                if (self.surface_texture) |tex| {
                    tex.release();
                    self.surface_texture = null;
                    self.surface_ref = null;
                    self.surface_id = 0;
                }
                self.surface_texture = self.device.newTextureFromIOSurface(
                    .bgra8Unorm,
                    src_rect.full_width,
                    src_rect.full_height,
                    surf,
                    MTLTextureUsage.shader_read,
                ) orelse return false;
                self.surface_ref = surf;
                self.surface_id = sid;
                self.surface_width = src_rect.full_width;
                self.surface_height = src_rect.full_height;
            }
            break :src self.surface_texture.?;
        } else (self.fb_texture orelse return false);

        // Keep the drawable pinned to the VISIBLE scanout size. CAMetalLayer
        // recomputes drawableSize from bounds x contentsScale whenever the
        // window (layer bounds) resizes, silently clobbering any custom
        // value — the blit below would then land in the corner of a larger
        // drawable, or go out of bounds of a smaller one and the frame
        // never presents (the "display freezes on resize" bug). CA scales
        // the guest-sized drawable into the window per contentsGravity.
        const ds = self.layer.drawableSize();
        if (ds.width != @as(f64, @floatFromInt(width)) or ds.height != @as(f64, @floatFromInt(height))) {
            self.layer.setDrawableSize(@floatFromInt(width), @floatFromInt(height));
        }

        // Blit the visible rect to the drawable.
        const drawable = self.layer.nextDrawable() orelse return false;
        const dst_texture = drawable.texture() orelse return false;
        const cmd_buffer = self.queue.commandBuffer() orelse return false;
        const blit = cmd_buffer.blitCommandEncoder() orelse return false;

        blit.copyTexture(
            src_texture.ptr,
            .{ .x = src_rect.x, .y = src_rect.y },
            .{ .width = width, .height = height },
            dst_texture,
            .{},
        );
        blit.endEncoding();

        if (cursor) |cur| {
            self.drawPreparedCursor(cmd_buffer, dst_texture, cur, width, height);
        }

        cmd_buffer.presentDrawable(drawable);
        cmd_buffer.commit();

        return true;
    }

    pub fn renderFramebuffer(
        self: *FrameRenderer,
        data: []const u8,
        width: u32,
        height: u32,
        src_rect: SrcRect,
        surface: ?*anyopaque,
        cursor: ?CursorInfo,
    ) bool {
        assert(width > 0 and height > 0);
        assert(src_rect.x + width <= src_rect.full_width);
        assert(src_rect.y + height <= src_rect.full_height);
        assert(surface != null or data.len >= @as(usize, src_rect.full_width) * src_rect.full_height * 4);

        if (surface == null) {
            // Direct callers do not supply a framebuffer generation, so force
            // an upload by advancing past the cached generation.
            const next_gen = if (self.fb_last_gen) |g| g +% 1 else 0;
            if (!self.prepareFallbackFramebuffer(data, src_rect.full_width, src_rect.full_height, next_gen)) {
                return false;
            }
        }
        const placement: ?CursorPlacement = if (cursor) |cur| self.prepareCursorTexture(cur) else null;
        return self.presentPrepared(width, height, src_rect, surface, placement);
    }

    /// Composite the hardware cursor on top of the just-blitted drawable, in
    /// a separate render pass (loadAction=.load preserves the blit) since
    /// blit encoders have no compositing/blending capability at all. Any
    /// failure here just skips drawing the cursor for this frame — the base
    /// framebuffer still presents fine either way.
    fn drawPreparedCursor(
        self: *FrameRenderer,
        cmd_buffer: CommandBuffer,
        dst_texture: id,
        cur: CursorPlacement,
        fb_width: u32,
        fb_height: u32,
    ) void {
        if (cur.width == 0 or cur.height == 0) return;
        if (self.cursor_texture == null) return;
        if (!self.ensureCursorPipeline()) return;

        // Position in screen pixels, top-left origin (guest convention) ->
        // NDC (center origin, y-up).
        const left: f32 = @floatFromInt(cur.x - @as(i32, @intCast(cur.hot_x)));
        const top: f32 = @floatFromInt(cur.y - @as(i32, @intCast(cur.hot_y)));
        const right = left + @as(f32, @floatFromInt(cur.width));
        const bottom = top + @as(f32, @floatFromInt(cur.height));
        const fw: f32 = @floatFromInt(fb_width);
        const fh: f32 = @floatFromInt(fb_height);

        const ndc_l = (left / fw) * 2.0 - 1.0;
        const ndc_r = (right / fw) * 2.0 - 1.0;
        const ndc_t = 1.0 - (top / fh) * 2.0;
        const ndc_b = 1.0 - (bottom / fh) * 2.0;

        // Triangle strip: TL, BL, TR, BR.
        const verts = [4]CursorVertex{
            .{ .pos = .{ ndc_l, ndc_t }, .uv = .{ 0, 0 } },
            .{ .pos = .{ ndc_l, ndc_b }, .uv = .{ 0, 1 } },
            .{ .pos = .{ ndc_r, ndc_t }, .uv = .{ 1, 0 } },
            .{ .pos = .{ ndc_r, ndc_b }, .uv = .{ 1, 1 } },
        };

        const pass_desc = RenderPassDescriptor.create() orelse return;
        const color_attachments = pass_desc.colorAttachments() orelse return;
        const attachment = color_attachments.objectAtIndex(0) orelse return;
        attachment.setTexture(dst_texture);
        attachment.setLoadAction(.load);
        attachment.setStoreAction(.store);

        const encoder = cmd_buffer.renderCommandEncoderWithDescriptor(pass_desc) orelse return;
        encoder.setRenderPipelineState(self.cursor_pipeline.?.ptr);
        encoder.setVertexBytes(@ptrCast(&verts), @sizeOf([4]CursorVertex), 0);
        encoder.setFragmentTexture(self.cursor_texture.?.ptr, 0);
        encoder.setFragmentSamplerState(self.cursor_sampler, 0);
        encoder.drawPrimitives(.triangleStrip, 0, 4);
        encoder.endEncoding();
    }
};

// =============================================================================
// Tests
// =============================================================================

test "MTLClearColor default" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const color = MTLClearColor{};
    try std.testing.expectEqual(@as(f64, 0.0), color.red);
    try std.testing.expectEqual(@as(f64, 1.0), color.alpha);
}

test "MTLViewport size" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(MTLViewport));
}

test "MTLPixelFormat values" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    try std.testing.expectEqual(@as(NSUInteger, 80), @backingInt(MTLPixelFormat.bgra8Unorm));
}

test "IOSurface-backed texture aliases CPU writes (zero-copy scanout)" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const device = Device.createSystemDefault() orelse return error.SkipZigTest;

    const w: u32 = 8;
    const h: u32 = 4;
    const surf = iosurface.IOSurface.createBGRA(w, h) orelse return error.SkipZigTest;
    defer surf.release();

    // Write a known BGRA pattern straight into the shared surface memory —
    // this stands in for the guest's transfer_to_host_2d.
    const px = surf.pixels(w * h * 4);
    for (0..w * h) |i| {
        px[i * 4 + 0] = @truncate(i * 4 + 1); // B
        px[i * 4 + 1] = @truncate(i * 4 + 2); // G
        px[i * 4 + 2] = @truncate(i * 4 + 3); // R
        px[i * 4 + 3] = 0xFF; // A
    }

    // Wrap a texture over the SAME memory (no replaceRegion) and read it back
    // through Metal: the GPU must see exactly what the CPU wrote.
    const tex = device.newTextureFromIOSurface(.bgra8Unorm, w, h, surf.ref, MTLTextureUsage.shader_read) orelse
        return error.SkipZigTest;
    defer tex.release();

    var out: [w * h * 4]u8 = undefined;
    tex.getBytes(&out, w * 4, .{ .size = .{ .width = w, .height = h } }, 0);
    try std.testing.expectEqualSlices(u8, px, &out);
}

test "cached sel and cls return distinct, stable pointers across calls" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const s1 = sel("commandBuffer");
    const s2 = sel("commandBuffer");
    const s3 = sel("commit");
    try std.testing.expectEqual(s1, s2);
    try std.testing.expect(s1 != s3);
    const c1 = cls("MTLRenderPassDescriptor");
    const c2 = cls("MTLRenderPassDescriptor");
    const c3 = cls("NSString");
    try std.testing.expect(c1 != null and c3 != null);
    try std.testing.expectEqual(c1, c2);
    try std.testing.expect(c1.? != c3.?);
}

test "FrameRenderer.prepareFallbackFramebuffer uploads when generation is maxInt(u64)" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const device = Device.createSystemDefault() orelse return error.SkipZigTest;
    defer releaseObj(device.ptr);
    const queue = device.newCommandQueue() orelse return error.SkipZigTest;
    defer releaseObj(queue.ptr);

    var fr = FrameRenderer.init(device.ptr, device.ptr, queue.ptr);
    defer fr.deinit();

    const w: u32 = 8;
    const h: u32 = 4;
    var src: [w * h * 4]u8 = undefined;
    for (0..w * h) |i| {
        src[i * 4 + 0] = 0x11;
        src[i * 4 + 1] = 0x22;
        src[i * 4 + 2] = 0x33;
        src[i * 4 + 3] = 0xFF;
    }

    try std.testing.expect(fr.prepareFallbackFramebuffer(&src, w, h, std.math.maxInt(u64)));
    var out: [w * h * 4]u8 = @splat(0);
    fr.fb_texture.?.getBytes(&out, w * 4, .{ .size = .{ .width = w, .height = h } }, 0);
    try std.testing.expectEqualSlices(u8, &src, &out);

    // Resizing must reset fb_last_gen to null so maxInt(u64) uploads again.
    const w2: u32 = 12;
    var src2: [w2 * h * 4]u8 = undefined;
    @memset(&src2, 0xA5);
    try std.testing.expect(fr.prepareFallbackFramebuffer(&src2, w2, h, std.math.maxInt(u64)));
    var out2: [w2 * h * 4]u8 = @splat(0);
    fr.fb_texture.?.getBytes(&out2, w2 * 4, .{ .size = .{ .width = w2, .height = h } }, 0);
    try std.testing.expectEqualSlices(u8, &src2, &out2);
}

test "FrameRenderer.prepareCursorTexture uploads when generation is maxInt(u64)" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const device = Device.createSystemDefault() orelse return error.SkipZigTest;
    defer releaseObj(device.ptr);
    const queue = device.newCommandQueue() orelse return error.SkipZigTest;
    defer releaseObj(queue.ptr);

    var fr = FrameRenderer.init(device.ptr, device.ptr, queue.ptr);
    defer fr.deinit();

    const w: u32 = 8;
    const h: u32 = 8;
    var pixels: [w * h * 4]u8 = undefined;
    for (0..w * h) |i| {
        pixels[i * 4 + 0] = 0x44;
        pixels[i * 4 + 1] = 0x55;
        pixels[i * 4 + 2] = 0x66;
        pixels[i * 4 + 3] = 0xFF;
    }

    const placement = fr.prepareCursorTexture(.{
        .data = &pixels,
        .width = w,
        .height = h,
        .hot_x = 1,
        .hot_y = 2,
        .x = 10,
        .y = 20,
        .generation = std.math.maxInt(u64),
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(w, placement.width);
    var out: [w * h * 4]u8 = @splat(0);
    fr.cursor_texture.?.getBytes(&out, w * 4, .{ .size = .{ .width = w, .height = h } }, 0);
    try std.testing.expectEqualSlices(u8, &pixels, &out);

    // Resizing cursor must reset cursor_last_gen to null so maxInt(u64) uploads again.
    const w2: u32 = 16;
    const h2: u32 = 16;
    var pixels2: [w2 * h2 * 4]u8 = undefined;
    @memset(&pixels2, 0x7E);
    const placement2 = fr.prepareCursorTexture(.{
        .data = &pixels2,
        .width = w2,
        .height = h2,
        .hot_x = 0,
        .hot_y = 0,
        .x = 5,
        .y = 6,
        .generation = std.math.maxInt(u64),
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(w2, placement2.width);
    var out2: [w2 * h2 * 4]u8 = @splat(0);
    fr.cursor_texture.?.getBytes(&out2, w2 * 4, .{ .size = .{ .width = w2, .height = h2 } }, 0);
    try std.testing.expectEqualSlices(u8, &pixels2, &out2);
}

test "FrameRenderer.prepareFallbackFramebuffer rejects overflowing dimensions" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const device = Device.createSystemDefault() orelse return error.SkipZigTest;
    defer releaseObj(device.ptr);
    const queue = device.newCommandQueue() orelse return error.SkipZigTest;
    defer releaseObj(queue.ptr);

    var fr = FrameRenderer.init(device.ptr, device.ptr, queue.ptr);
    defer fr.deinit();

    const dummy = @as([16]u8, @splat(0));
    try std.testing.expect(!fr.prepareFallbackFramebuffer(&dummy, 0x8000_0000, 0x8000_0000, 1));
    try std.testing.expect(!fr.prepareFallbackFramebuffer(&dummy, 0xFFFF_FFFF, 0xFFFF_FFFF, 2));
    try std.testing.expect(fr.fb_texture == null);
}

test "FrameRenderer double-buffered swapchain isolates consecutive frames and reuses cursor-only gen" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const device = Device.createSystemDefault() orelse return error.SkipZigTest;
    defer releaseObj(device.ptr);
    const queue = device.newCommandQueue() orelse return error.SkipZigTest;
    defer releaseObj(queue.ptr);

    var fr = FrameRenderer.init(device.ptr, device.ptr, queue.ptr);
    defer fr.deinit();

    const w: u32 = 8;
    const h: u32 = 4;
    const surf = iosurface.IOSurface.createBGRA(w, h) orelse return error.SkipZigTest;
    defer surf.release();

    const live = surf.pixels(w * h * 4);
    @memset(live, 0x22);

    const rect = FrameRenderer.SrcRect{ .x = 0, .y = 0, .full_width = w, .full_height = h };
    const slot0 = fr.prepareScanoutSnapshot(w, h, rect, &.{}, surf.ref, 1) orelse
        return error.TestUnexpectedResult;

    // Guest immediately overwrites the live IOSurface for frame 2; slot0 must
    // still contain frame 1 untouched (zero tearing).
    @memset(live, 0x99);
    var out0: [w * h * 4]u8 = @splat(0);
    fr.swap_slots[slot0].texture.?.getBytes(&out0, w * 4, .{ .size = .{ .width = w, .height = h } }, 0);
    try std.testing.expectEqual(@as(u8, 0x22), out0[0]);

    // Cursor-only redraw (same generation 1) reuses slot0 without copying live (0x99).
    const same_slot = fr.prepareScanoutSnapshot(w, h, rect, &.{}, surf.ref, 1) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(slot0, same_slot);

    // Next generation 2 snapshots into the alternate slot (slot1 != slot0).
    const slot1 = fr.prepareScanoutSnapshot(w, h, rect, &.{}, surf.ref, 2) orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(slot1 != slot0);
    var out1: [w * h * 4]u8 = @splat(0);
    fr.swap_slots[slot1].texture.?.getBytes(&out1, w * 4, .{ .size = .{ .width = w, .height = h } }, 0);
    try std.testing.expectEqual(@as(u8, 0x99), out1[0]);
}
