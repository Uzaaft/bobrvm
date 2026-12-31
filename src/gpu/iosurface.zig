//! IOSurface bindings for zero-copy scanout.
//!
//! The vCPU writes guest transfers into device-independent shared memory. The
//! render thread can later wrap that memory in a texture, even though its Metal
//! device is unavailable when the resource is created.

const std = @import("std");
const builtin = @import("builtin");

/// Opaque `IOSurfaceRef`.
pub const Ref = *anyopaque;

extern "c" fn IOSurfaceCreate(properties: ?*anyopaque) callconv(.c) ?Ref;
extern "c" fn IOSurfaceGetBaseAddress(buffer: Ref) callconv(.c) ?[*]u8;
extern "c" fn IOSurfaceGetBytesPerRow(buffer: Ref) callconv(.c) usize;
extern "c" fn IOSurfaceGetAllocSize(buffer: Ref) callconv(.c) usize;
extern "c" fn IOSurfaceGetID(buffer: Ref) callconv(.c) u32;

extern "c" fn CFRetain(cf: *anyopaque) callconv(.c) *anyopaque;
extern "c" fn CFRelease(cf: *anyopaque) callconv(.c) void;
extern "c" fn CFDictionaryCreate(
    allocator: ?*anyopaque,
    keys: [*]const ?*const anyopaque,
    values: [*]const ?*const anyopaque,
    num_values: isize,
    key_callbacks: ?*const anyopaque,
    value_callbacks: ?*const anyopaque,
) callconv(.c) ?*anyopaque;
extern "c" fn CFNumberCreate(
    allocator: ?*anyopaque,
    the_type: c_int,
    value_ptr: *const anyopaque,
) callconv(.c) ?*anyopaque;

// CoreFoundation callback tables — we only need their addresses.
extern "c" const kCFTypeDictionaryKeyCallBacks: anyopaque;
extern "c" const kCFTypeDictionaryValueCallBacks: anyopaque;

// IOSurface property keys (CFStringRef globals).
extern "c" const kIOSurfaceWidth: ?*const anyopaque;
extern "c" const kIOSurfaceHeight: ?*const anyopaque;
extern "c" const kIOSurfaceBytesPerElement: ?*const anyopaque;
extern "c" const kIOSurfaceBytesPerRow: ?*const anyopaque;
extern "c" const kIOSurfacePixelFormat: ?*const anyopaque;

const kCFNumberSInt32Type: c_int = 3;
/// 'BGRA' four-char code — matches Metal `bgra8Unorm` / `kCVPixelFormatType_32BGRA`.
const pixel_format_bgra: i32 = 0x42475241;

pub const BYTES_PER_PIXEL: u32 = 4;

const DarwinIOSurface = struct {
    ref: Ref,
    base: [*]u8,
    /// Row stride in bytes; equals `width * 4` for `createBGRA`, or a 16-byte
    /// aligned stride `>= width * 4` for `createBGRAPadded`.
    bytes_per_row: usize,

    fn createWithStride(width: u32, height: u32, want_bpr_u32: u32, require_exact: bool) ?IOSurface {
        if (width == 0 or height == 0) return null;
        const w: i32 = std.math.cast(i32, width) orelse return null;
        const h: i32 = std.math.cast(i32, height) orelse return null;
        const bpe: i32 = @intCast(BYTES_PER_PIXEL);
        const want_bpr: i32 = std.math.cast(i32, want_bpr_u32) orelse return null;
        const fmt: i32 = pixel_format_bgra;

        const n_w = CFNumberCreate(null, kCFNumberSInt32Type, &w) orelse return null;
        defer CFRelease(n_w);
        const n_h = CFNumberCreate(null, kCFNumberSInt32Type, &h) orelse return null;
        defer CFRelease(n_h);
        const n_bpe = CFNumberCreate(null, kCFNumberSInt32Type, &bpe) orelse return null;
        defer CFRelease(n_bpe);
        const n_bpr = CFNumberCreate(null, kCFNumberSInt32Type, &want_bpr) orelse return null;
        defer CFRelease(n_bpr);
        const n_fmt = CFNumberCreate(null, kCFNumberSInt32Type, &fmt) orelse return null;
        defer CFRelease(n_fmt);

        const keys = [_]?*const anyopaque{
            kIOSurfaceWidth,           kIOSurfaceHeight,
            kIOSurfaceBytesPerElement, kIOSurfaceBytesPerRow,
            kIOSurfacePixelFormat,
        };
        const values = [_]?*const anyopaque{ n_w, n_h, n_bpe, n_bpr, n_fmt };

        const dict = CFDictionaryCreate(
            null,
            &keys,
            &values,
            keys.len,
            &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks,
        ) orelse return null;
        defer CFRelease(dict);

        const ref = IOSurfaceCreate(dict) orelse return null;
        const actual_bpr = IOSurfaceGetBytesPerRow(ref);
        const min_bpr = @as(usize, width) * BYTES_PER_PIXEL;
        if (actual_bpr % 16 != 0 or actual_bpr < min_bpr or
            (require_exact and actual_bpr != min_bpr))
        {
            CFRelease(ref);
            return null;
        }
        const base = IOSurfaceGetBaseAddress(ref) orelse {
            CFRelease(ref);
            return null;
        };
        return .{ .ref = ref, .base = base, .bytes_per_row = actual_bpr };
    }

    /// Create a BGRA8 surface for a tightly-packed `width`x`height` image.
    ///
    /// Returns null if IOSurface is unavailable or padded the row stride past
    /// `width*4`. Callers then fall back to a plain heap buffer, because the
    /// guest transfers tightly-packed rows and the rest of the pipeline assumes
    /// `stride == width*4`; a padded surface would misalign every row.
    pub fn createBGRA(width: u32, height: u32) ?IOSurface {
        // Metal aborts when wrapping an IOSurface whose row stride is not
        // 16-byte aligned. A tight BGRA stride is aligned iff width % 4 == 0.
        if (width % 4 != 0) return null;
        const tight_bpr = std.math.mul(u32, width, BYTES_PER_PIXEL) catch return null;
        return createWithStride(width, height, tight_bpr, true);
    }

    /// Create a BGRA8 surface with a 16-byte-aligned row stride (`>= width*4`),
    /// suitable for GPU render targets of arbitrary width (Metal handles padded
    /// IOSurface strides natively without aborting).
    pub fn createBGRAPadded(width: u32, height: u32) ?IOSurface {
        const tight_bpr = std.math.mul(u32, width, BYTES_PER_PIXEL) catch return null;
        const aligned_bpr = std.math.cast(u32, std.mem.alignForward(u64, tight_bpr, 16)) orelse return null;
        return createWithStride(width, height, aligned_bpr, false);
    }

    /// The pixel bytes as a slice. `size` must be `<= IOSurfaceGetAllocSize`;
    /// callers pass `width*height*4`, which the tight stride guarantees fits.
    pub fn pixels(self: IOSurface, size: usize) []u8 {
        return self.base[0..size];
    }

    pub fn release(self: IOSurface) void {
        CFRelease(self.ref);
    }
};

const UnsupportedIOSurface = struct {
    ref: Ref,
    base: [*]u8,
    bytes_per_row: usize,

    pub fn createBGRA(width: u32, height: u32) ?UnsupportedIOSurface {
        _ = width;
        _ = height;
        return null;
    }

    pub fn createBGRAPadded(width: u32, height: u32) ?UnsupportedIOSurface {
        _ = width;
        _ = height;
        return null;
    }

    pub fn pixels(self: UnsupportedIOSurface, size: usize) []u8 {
        return self.base[0..size];
    }

    pub fn release(self: UnsupportedIOSurface) void {
        _ = self;
    }
};

pub const IOSurface = if (builtin.os.tag == .macos) DarwinIOSurface else UnsupportedIOSurface;

/// Base address of a surface identified only by its ref (e.g. one obtained
/// from another module). Returns null if the ref has no mapping.
pub fn baseAddressOf(ref: Ref) ?[*]u8 {
    if (builtin.os.tag != .macos) return null;
    return IOSurfaceGetBaseAddress(ref);
}

/// Row stride in bytes of a surface identified by its ref.
pub fn bytesPerRowOf(ref: Ref) usize {
    if (builtin.os.tag != .macos) return 0;
    return IOSurfaceGetBytesPerRow(ref);
}

/// Total allocated byte size of a surface identified by its ref.
pub fn allocSizeOf(ref: Ref) usize {
    if (builtin.os.tag != .macos) return 0;
    return IOSurfaceGetAllocSize(ref);
}

/// Retain an `IOSurfaceRef` so it stays alive after releasing a shared lock.
pub fn retainRef(ref: Ref) void {
    if (builtin.os.tag != .macos) return;
    _ = CFRetain(ref);
}

/// Release a previously retained `IOSurfaceRef`.
pub fn releaseRef(ref: Ref) void {
    if (builtin.os.tag != .macos) return;
    CFRelease(ref);
}

/// Stable kernel-assigned identifier for an `IOSurfaceRef`. Keying caches on
/// this ID prevents stale aliasing if an IOSurface is freed and its pointer
/// address is reused by a subsequent allocation.
pub fn surfaceId(ref: Ref) u32 {
    if (builtin.os.tag != .macos) return 0;
    return IOSurfaceGetID(ref);
}

test "iosurface: widths with a non-16-byte-aligned stride are refused" {
    // 431*4 == 1724, tight but not a multiple of 16: Metal ABORTS on such an
    // IOSurface-backed texture, so creation must fail here and let the caller
    // fall back to the upload path. (Regression: a compositor allocating a
    // 431px-wide target crashed the VM.)
    try std.testing.expect(IOSurface.createBGRA(431, 100) == null);
    try std.testing.expect(IOSurface.createBGRA(1, 1) == null);
    // Multiples of 4 stay on the zero-copy path.
    if (IOSurface.createBGRA(432, 100)) |surf| {
        defer surf.release();
        try std.testing.expectEqual(@as(usize, 432 * 4), surf.bytes_per_row);
        try std.testing.expectEqual(@as(usize, 0), surf.bytes_per_row % 16);
    }
}

test "iosurface: tight-stride BGRA surface is CPU-writable" {
    const surf = IOSurface.createBGRA(64, 32) orelse return error.SkipZigTest;
    defer surf.release();
    try std.testing.expectEqual(@as(usize, 64 * 4), surf.bytes_per_row);

    const px = surf.pixels(64 * 32 * 4);
    @memset(px, 0);
    px[0] = 0xAA;
    px[px.len - 1] = 0xBB;
    try std.testing.expectEqual(@as(u8, 0xAA), surf.base[0]);
    try std.testing.expectEqual(@as(u8, 0xBB), surf.base[64 * 32 * 4 - 1]);
}

test "iosurface: createBGRAPadded supports odd widths with 16-byte aligned stride" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const surf = IOSurface.createBGRAPadded(431, 100) orelse return error.SkipZigTest;
    defer surf.release();
    try std.testing.expect(surf.bytes_per_row >= 431 * 4);
    try std.testing.expectEqual(@as(usize, 0), surf.bytes_per_row % 16);
    // Retain/release balance and stable kernel ID check.
    retainRef(surf.ref);
    defer releaseRef(surf.ref);
    const id1 = surfaceId(surf.ref);
    const id2 = surfaceId(surf.ref);
    try std.testing.expectEqual(id1, id2);
}

test "iosurface: createBGRAPadded rejects overflowing strides cleanly" {
    // Widths where width*4 fits in u32 but 16-byte alignment exceeds u32::MAX,
    // or where aligned stride exceeds i32::MAX, must return null instead of
    // panicking on integer overflow.
    try std.testing.expect(IOSurface.createBGRAPadded(0x3fff_fffd, 1) == null);
    try std.testing.expect(IOSurface.createBGRAPadded(0x3fff_fffe, 1) == null);
    try std.testing.expect(IOSurface.createBGRAPadded(0x3fff_ffff, 1) == null);
    try std.testing.expect(IOSurface.createBGRAPadded(0x4000_0000, 1) == null);
    try std.testing.expect(IOSurface.createBGRAPadded(0x1fff_ffff, 1) == null);
}
