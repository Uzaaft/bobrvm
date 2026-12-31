//! macOS CoreAudio PCM playback for virtio-snd.
//!
//! The vCPU copies guest PCM periods into a lock-free single-producer,
//! single-consumer ring buffer and never waits for the host audio subsystem.
//! An AudioToolbox `AudioQueue` invokes `outputCallback` on its real-time
//! thread to drain frames from the ring and zero-fill any underruns.

const CoreAudio = @This();

const std = @import("std");
const builtin = @import("builtin");

const snd = @import("../virtio/snd.zig");

const log = std.log.scoped(.coreaudio);

pub const ring_bytes: usize = 512 * 1024;
pub const queue_buffer_count: usize = 3;
pub const queue_buffer_frames: u32 = 1024;
pub const queue_buffer_bytes: u32 = queue_buffer_frames * snd.FRAME_BYTES;

allocator: std.mem.Allocator,
ring: RingBuffer,
queue: ?*anyopaque = null,
stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

pub const CreateError = std.mem.Allocator.Error || error{
    UnsupportedPlatform,
    QueueCreateFailed,
    BufferAllocateFailed,
    QueueStartFailed,
};

/// Lock-free single-producer, single-consumer PCM ring buffer.
///
/// The producer (`push`) runs on the vCPU thread and maintains frame-alignment
/// for unaligned descriptor slices. The consumer (`pop`) runs on the real-time
/// CoreAudio render thread without locks or heap allocations.
pub const RingBuffer = struct {
    storage: []u8,
    mask: usize,
    read_pos: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    write_pos: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    partial: [snd.FRAME_BYTES]u8 = @splat(0),
    partial_len: u8 = 0,
    dropped_bytes: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn init(allocator: std.mem.Allocator, capacity_bytes: usize) std.mem.Allocator.Error!RingBuffer {
        std.debug.assert(capacity_bytes >= snd.FRAME_BYTES);
        std.debug.assert(std.math.isPowerOfTwo(capacity_bytes));
        std.debug.assert(capacity_bytes % snd.FRAME_BYTES == 0);
        const storage = try allocator.alloc(u8, capacity_bytes);
        return .{
            .storage = storage,
            .mask = capacity_bytes - 1,
        };
    }

    pub fn deinit(self: *RingBuffer, allocator: std.mem.Allocator) void {
        allocator.free(self.storage);
        self.* = undefined;
    }

    pub fn capacityBytes(self: *const RingBuffer) usize {
        return self.storage.len;
    }

    pub fn bufferedBytes(self: *const RingBuffer) usize {
        const write = self.write_pos.load(.acquire);
        const read = self.read_pos.load(.acquire);
        return @min(write -% read, self.storage.len);
    }

    pub fn droppedBytes(self: *const RingBuffer) u64 {
        return self.dropped_bytes.load(.acquire);
    }

    /// Producer: enqueue arbitrary guest PCM bytes, preserving whole-frame boundaries.
    pub fn push(self: *RingBuffer, data_unaligned: []const u8) void {
        const frame_bytes: usize = snd.FRAME_BYTES;
        var data = data_unaligned;
        if (data.len == 0) return;

        if (self.partial_len > 0) {
            const needed = frame_bytes - self.partial_len;
            const take = @min(needed, data.len);
            @memcpy(self.partial[self.partial_len..][0..take], data[0..take]);
            self.partial_len += @intCast(take);
            data = data[take..];
            if (self.partial_len < frame_bytes) return;
            self.pushAligned(&self.partial);
            self.partial_len = 0;
        }

        const aligned_len = (data.len / frame_bytes) * frame_bytes;
        if (aligned_len > 0) {
            self.pushAligned(data[0..aligned_len]);
        }
        const remainder = data[aligned_len..];
        if (remainder.len > 0) {
            @memcpy(self.partial[0..remainder.len], remainder);
            self.partial_len = @intCast(remainder.len);
        }
    }

    fn pushAligned(self: *RingBuffer, data: []const u8) void {
        std.debug.assert(data.len % snd.FRAME_BYTES == 0);
        if (data.len == 0) return;

        const write = self.write_pos.load(.monotonic);
        const read = self.read_pos.load(.acquire);
        const used = write -% read;
        const free = self.storage.len - used;
        const to_write = @min(data.len, free);

        if (to_write < data.len) {
            _ = self.dropped_bytes.fetchAdd(data.len - to_write, .monotonic);
        }
        if (to_write == 0) return;

        const offset = write & self.mask;
        const first = @min(to_write, self.storage.len - offset);
        @memcpy(self.storage[offset..][0..first], data[0..first]);
        @memcpy(self.storage[0 .. to_write - first], data[first..to_write]);
        self.write_pos.store(write +% to_write, .release);
    }

    /// Consumer: pop whole frames into `destination` without blocking.
    /// Returns the number of PCM bytes copied (always a multiple of `snd.FRAME_BYTES`).
    pub fn pop(self: *RingBuffer, destination: []u8) usize {
        const frame_bytes: usize = snd.FRAME_BYTES;
        const aligned_cap = (destination.len / frame_bytes) * frame_bytes;
        if (aligned_cap == 0) return 0;

        const read = self.read_pos.load(.monotonic);
        const write = self.write_pos.load(.acquire);
        const available = write -% read;
        const to_read = @min(available, aligned_cap);
        if (to_read == 0) return 0;

        const offset = read & self.mask;
        const first = @min(to_read, self.storage.len - offset);
        @memcpy(destination[0..first], self.storage[offset..][0..first]);
        @memcpy(destination[first..to_read], self.storage[0 .. to_read - first]);
        self.read_pos.store(read +% to_read, .release);
        return to_read;
    }

    /// Consumer helper: pop into `destination` and zero-fill any underrun tail.
    pub fn popOrSilence(self: *RingBuffer, destination: []u8) usize {
        const read_bytes = self.pop(destination);
        if (read_bytes < destination.len) {
            @memset(destination[read_bytes..], 0);
        }
        return read_bytes;
    }
};

// AudioToolbox / CoreAudioTypes C ABI declarations (macOS only).
const OSStatus = i32;
const AudioQueueRef = *anyopaque;
const AudioQueueBufferRef = *AudioQueueBuffer;

const kAudioFormatLinearPCM: u32 = 0x6C70636D; // 'lpcm'
const kLinearPCMFormatFlagIsSignedInteger: u32 = 1 << 0;
const kLinearPCMFormatFlagIsPacked: u32 = 1 << 3;

const AudioStreamBasicDescription = extern struct {
    mSampleRate: f64,
    mFormatID: u32,
    mFormatFlags: u32,
    mBytesPerPacket: u32,
    mFramesPerPacket: u32,
    mBytesPerFrame: u32,
    mChannelsPerFrame: u32,
    mBitsPerChannel: u32,
    mReserved: u32,
};

const AudioQueueBuffer = extern struct {
    mAudioDataBytesCapacity: u32,
    mAudioData: *anyopaque,
    mAudioDataByteSize: u32,
    mUserData: ?*anyopaque,
    mPacketDescriptionCapacity: u32,
    mPacketDescriptions: ?*anyopaque,
    mPacketDescriptionCount: u32,
};

const AudioQueueOutputCallback = *const fn (
    inUserData: ?*anyopaque,
    inAQ: AudioQueueRef,
    inBuffer: AudioQueueBufferRef,
) callconv(.c) void;

const MacOSAudioQueue = struct {
    extern "c" fn AudioQueueNewOutput(
        inFormat: *const AudioStreamBasicDescription,
        inCallbackProc: AudioQueueOutputCallback,
        inUserData: ?*anyopaque,
        inCallbackRunLoop: ?*anyopaque,
        inCallbackRunLoopMode: ?*anyopaque,
        inFlags: u32,
        outAQ: *?AudioQueueRef,
    ) callconv(.c) OSStatus;

    extern "c" fn AudioQueueAllocateBuffer(
        inAQ: AudioQueueRef,
        inBufferByteSize: u32,
        outBuffer: *?AudioQueueBufferRef,
    ) callconv(.c) OSStatus;

    extern "c" fn AudioQueueEnqueueBuffer(
        inAQ: AudioQueueRef,
        inBuffer: AudioQueueBufferRef,
        inNumPacketDescs: u32,
        inPacketDescs: ?*const anyopaque,
    ) callconv(.c) OSStatus;

    extern "c" fn AudioQueueStart(
        inAQ: AudioQueueRef,
        inStartTime: ?*const anyopaque,
    ) callconv(.c) OSStatus;

    extern "c" fn AudioQueueStop(
        inAQ: AudioQueueRef,
        inImmediate: u8,
    ) callconv(.c) OSStatus;

    extern "c" fn AudioQueueDispose(
        inAQ: AudioQueueRef,
        inImmediate: u8,
    ) callconv(.c) OSStatus;
};

pub fn create(allocator: std.mem.Allocator) CreateError!*CoreAudio {
    if (comptime builtin.os.tag != .macos) {
        return error.UnsupportedPlatform;
    }

    const self = try allocator.create(CoreAudio);
    errdefer allocator.destroy(self);

    var ring = try RingBuffer.init(allocator, ring_bytes);
    errdefer ring.deinit(allocator);

    self.* = .{
        .allocator = allocator,
        .ring = ring,
        .queue = null,
    };

    const format = pcmFormatDescription();
    var queue_opt: ?AudioQueueRef = null;
    const new_status = MacOSAudioQueue.AudioQueueNewOutput(
        &format,
        outputCallback,
        self,
        null,
        null,
        0,
        &queue_opt,
    );
    if (new_status != 0 or queue_opt == null) {
        log.warn("AudioQueueNewOutput failed with OSStatus {}", .{new_status});
        return error.QueueCreateFailed;
    }
    const queue = queue_opt.?;
    self.queue = queue;
    errdefer {
        self.stopping.store(true, .release);
        _ = MacOSAudioQueue.AudioQueueStop(queue, 1);
        _ = MacOSAudioQueue.AudioQueueDispose(queue, 1);
    }

    for (0..queue_buffer_count) |_| {
        var buffer_opt: ?AudioQueueBufferRef = null;
        const alloc_status = MacOSAudioQueue.AudioQueueAllocateBuffer(
            queue,
            queue_buffer_bytes,
            &buffer_opt,
        );
        if (alloc_status != 0 or buffer_opt == null) {
            log.warn("AudioQueueAllocateBuffer failed with OSStatus {}", .{alloc_status});
            return error.BufferAllocateFailed;
        }
        const buffer = buffer_opt.?;
        const bytes: [*]u8 = @ptrCast(buffer.mAudioData);
        @memset(bytes[0..queue_buffer_bytes], 0);
        buffer.mAudioDataByteSize = queue_buffer_bytes;
        const enq_status = MacOSAudioQueue.AudioQueueEnqueueBuffer(queue, buffer, 0, null);
        if (enq_status != 0) {
            log.warn("AudioQueueEnqueueBuffer failed with OSStatus {}", .{enq_status});
            return error.BufferAllocateFailed;
        }
    }

    const start_status = MacOSAudioQueue.AudioQueueStart(queue, null);
    if (start_status != 0) {
        log.warn("AudioQueueStart failed with OSStatus {}", .{start_status});
        return error.QueueStartFailed;
    }

    return self;
}

pub fn destroy(self: *CoreAudio) void {
    self.stopping.store(true, .release);
    if (comptime builtin.os.tag == .macos) {
        if (self.queue) |queue| {
            _ = MacOSAudioQueue.AudioQueueStop(queue, 1);
            _ = MacOSAudioQueue.AudioQueueDispose(queue, 1);
            self.queue = null;
        }
    }
    self.ring.deinit(self.allocator);
    self.allocator.destroy(self);
}

pub fn playbackSink(self: *CoreAudio) snd.PlaybackSink {
    return .{
        .on_period = onPeriod,
        .latency_bytes = latencyBytes,
        .userdata = self,
    };
}

pub fn droppedBytes(self: *const CoreAudio) u64 {
    return self.ring.droppedBytes();
}

fn pcmFormatDescription() AudioStreamBasicDescription {
    return .{
        .mSampleRate = @floatFromInt(snd.SAMPLE_RATE_HZ),
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
        .mBytesPerPacket = snd.FRAME_BYTES,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = snd.FRAME_BYTES,
        .mChannelsPerFrame = snd.CHANNELS,
        .mBitsPerChannel = @bitSizeOf(i16),
        .mReserved = 0,
    };
}

fn onPeriod(data: []const u8, userdata: ?*anyopaque) void {
    const self: *CoreAudio = @ptrCast(@alignCast(userdata orelse return));
    if (self.stopping.load(.acquire)) return;
    self.ring.push(data);
}

fn latencyBytes(userdata: ?*anyopaque) u32 {
    const self: *CoreAudio = @ptrCast(@alignCast(userdata orelse return 0));
    return @intCast(@min(self.ring.bufferedBytes(), std.math.maxInt(u32)));
}

fn outputCallback(
    userdata: ?*anyopaque,
    queue: AudioQueueRef,
    buffer: AudioQueueBufferRef,
) callconv(.c) void {
    const self: *CoreAudio = @ptrCast(@alignCast(userdata orelse return));
    if (self.stopping.load(.acquire)) return;

    const capacity = @min(buffer.mAudioDataBytesCapacity, queue_buffer_bytes);
    const dst: [*]u8 = @ptrCast(buffer.mAudioData);
    _ = self.ring.popOrSilence(dst[0..capacity]);
    buffer.mAudioDataByteSize = capacity;

    if (comptime builtin.os.tag == .macos) {
        _ = MacOSAudioQueue.AudioQueueEnqueueBuffer(queue, buffer, 0, null);
    }
}

comptime {
    std.debug.assert(std.math.isPowerOfTwo(ring_bytes));
    std.debug.assert(ring_bytes % snd.FRAME_BYTES == 0);
    std.debug.assert(queue_buffer_bytes % snd.FRAME_BYTES == 0);
    std.debug.assert(@sizeOf(AudioStreamBasicDescription) == 40);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "CoreAudio RingBuffer push and pop preserves order across wraparound" {
    var ring = try RingBuffer.init(testing.allocator, 64);
    defer ring.deinit(testing.allocator);

    var in_a: [40]u8 = undefined;
    for (&in_a, 0..) |*b, i| b.* = @intCast(i + 1);
    ring.push(&in_a);
    try testing.expectEqual(@as(usize, 40), ring.bufferedBytes());

    var out_a: [24]u8 = undefined;
    try testing.expectEqual(@as(usize, 24), ring.pop(&out_a));
    try testing.expectEqualSlices(u8, in_a[0..24], &out_a);
    try testing.expectEqual(@as(usize, 16), ring.bufferedBytes());

    // Push 40 more bytes to force wraparound past capacity 64.
    var in_b: [40]u8 = undefined;
    for (&in_b, 0..) |*b, i| b.* = @intCast(100 + i);
    ring.push(&in_b);
    try testing.expectEqual(@as(usize, 56), ring.bufferedBytes());

    var out_b: [56]u8 = undefined;
    try testing.expectEqual(@as(usize, 56), ring.pop(&out_b));
    try testing.expectEqualSlices(u8, in_a[24..40], out_b[0..16]);
    try testing.expectEqualSlices(u8, &in_b, out_b[16..56]);
    try testing.expectEqual(@as(usize, 0), ring.bufferedBytes());
    try testing.expectEqual(@as(u64, 0), ring.droppedBytes());
}

test "CoreAudio RingBuffer maintains frame alignment across unaligned slices" {
    var ring = try RingBuffer.init(testing.allocator, 32);
    defer ring.deinit(testing.allocator);

    // Push 2 bytes (half a 4-byte stereo S16 frame): not yet visible to consumer.
    ring.push(&.{ 0x11, 0x22 });
    try testing.expectEqual(@as(usize, 0), ring.bufferedBytes());

    // Push 5 bytes: completes frame 1 (0x11..0x44) and leaves 3 bytes buffered.
    ring.push(&.{ 0x33, 0x44, 0x55, 0x66, 0x77 });
    try testing.expectEqual(@as(usize, 4), ring.bufferedBytes());

    // Push 1 byte: completes frame 2 (0x55..0x88).
    ring.push(&.{0x88});
    try testing.expectEqual(@as(usize, 8), ring.bufferedBytes());

    var out: [8]u8 = undefined;
    try testing.expectEqual(@as(usize, 8), ring.pop(&out));
    try testing.expectEqualSlices(u8, &.{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88 }, &out);
}

test "CoreAudio RingBuffer counts overflow drops and zero-fills underrun silence" {
    var ring = try RingBuffer.init(testing.allocator, 16);
    defer ring.deinit(testing.allocator);

    var payload: [24]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @intCast(i + 1);
    ring.push(&payload);

    try testing.expectEqual(@as(usize, 16), ring.bufferedBytes());
    try testing.expectEqual(@as(u64, 8), ring.droppedBytes());

    var out: [24]u8 = @splat(0xAA);
    const popped = ring.popOrSilence(&out);
    try testing.expectEqual(@as(usize, 16), popped);
    try testing.expectEqualSlices(u8, payload[0..16], out[0..16]);
    const zeros: [8]u8 = @splat(0);
    try testing.expectEqualSlices(u8, &zeros, out[16..24]);
}

test "CoreAudio format matches virtio-snd S16 stereo 48kHz" {
    const desc = pcmFormatDescription();
    try testing.expectEqual(@as(f64, 48_000.0), desc.mSampleRate);
    try testing.expectEqual(@as(u32, 2), desc.mChannelsPerFrame);
    try testing.expectEqual(@as(u32, 16), desc.mBitsPerChannel);
    try testing.expectEqual(@as(u32, 4), desc.mBytesPerFrame);
    try testing.expectEqual(@as(u32, 1), desc.mFramesPerPacket);
}
