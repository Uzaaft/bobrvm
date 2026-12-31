//! Pure-Zig QCOW2 (v2/v3) to raw sparse disk image converter.
//!
//! Supports official ARM64 Linux cloud images (Ubuntu, Fedora, Debian, Alpine,
//! openSUSE) with zero external dependencies:
//! - QCOW2 v2 and v3 headers
//! - Uncompressed, raw-deflate (zlib), and zstd compressed clusters
//! - Sparse hole preservation for unallocated and explicit zero clusters
//! - Optional target disk expansion (grow raw output to a larger virtual size)
//!
//! All header fields, table offsets, and compressed spans are bounds-checked
//! before I/O.

const std = @import("std");
const Allocator = std.mem.Allocator;

const global = @import("../global.zig");

pub const MAGIC = [4]u8{ 'Q', 'F', 'I', 0xfb };
pub const HEADER_V2_BYTES: usize = 72;
pub const HEADER_V3_MIN_BYTES: usize = 104;
pub const CLUSTER_BITS_MIN: u32 = 9;
pub const CLUSTER_BITS_MAX: u32 = 21; // 2 MiB max cluster size

// QCOW2 v3 incompatible feature bits.
const INCOMPAT_DIRTY: u64 = 1 << 0;
const INCOMPAT_CORRUPT: u64 = 1 << 1;
const INCOMPAT_EXTERNAL_DATA: u64 = 1 << 2;
const INCOMPAT_COMPRESSION_TYPE: u64 = 1 << 3;
const INCOMPAT_EXTENDED_L2: u64 = 1 << 4;
const INCOMPAT_SUPPORTED_MASK: u64 = INCOMPAT_DIRTY | INCOMPAT_COMPRESSION_TYPE;

// L2 entry flags.
const L2E_COMPRESSED_FLAG: u64 = 1 << 62;
const L2E_ZERO_FLAG: u64 = 1 << 0;
const L2E_OFFSET_MASK: u64 = 0x00ff_ffff_ffff_fe00;

pub const CompressionType = enum(u8) {
    zlib = 0,
    zstd = 1,
};

pub const Header = struct {
    version: u32,
    cluster_bits: u5,
    virtual_size_bytes: u64,
    l1_size: u32,
    l1_table_offset: u64,
    compression_type: CompressionType,

    pub fn clusterSizeBytes(self: Header) usize {
        return @as(usize, 1) << self.cluster_bits;
    }

    pub fn l2EntriesPerTable(self: Header) usize {
        return self.clusterSizeBytes() / @sizeOf(u64);
    }
};

pub const ConvertOptions = struct {
    /// Optional minimum logical size for the output raw disk (bytes).
    /// When larger than the QCOW2 virtual size, the output is extended sparsely.
    min_size_bytes: u64 = 0,
    /// Overwrite an existing destination file when true.
    overwrite: bool = false,
    progress_cb: ?*const fn (done_clusters: u64, total_clusters: u64, userdata: ?*anyopaque) void =
        null,
    progress_userdata: ?*anyopaque = null,
};

pub const ConvertStats = struct {
    virtual_size_bytes: u64,
    output_size_bytes: u64,
    cluster_size_bytes: usize,
    written_clusters: u64,
    compressed_clusters: u64,
    sparse_clusters: u64,
};

pub const Error = error{
    InvalidMagic,
    UnsupportedVersion,
    BackingFileUnsupported,
    EncryptedImageUnsupported,
    InvalidClusterBits,
    CorruptImage,
    UnsupportedFeature,
    UnsupportedCompression,
    InvalidHeader,
    OutOfBoundsOffset,
    DecompressionFailed,
    TargetSmallerThanVirtualSize,
} || Allocator.Error || std.Io.File.OpenError || std.Io.File.LengthError ||
    std.Io.File.SetLengthError || std.Io.File.ReadPositionalError ||
    std.Io.File.WritePositionalError || std.Io.File.SyncError;

/// Returns true if `bytes` begins with the 4-byte QCOW2 magic (`QFI\xfb`).
pub fn hasQcow2Magic(bytes: []const u8) bool {
    return bytes.len >= MAGIC.len and std.mem.eql(u8, bytes[0..MAGIC.len], &MAGIC);
}

/// Inspect a file on disk to determine whether it is a QCOW2 image.
pub fn isQcow2File(path: []const u8) bool {
    const io = global.io();
    const file = openFileReadOnly(io, path) catch return false;
    defer file.close(io);
    var magic: [4]u8 = undefined;
    const n = file.readPositionalAll(io, &magic, 0) catch return false;
    return n == 4 and hasQcow2Magic(&magic);
}

/// Parse and validate a QCOW2 v2/v3 header from the first bytes of an image.
pub fn parseHeader(header_bytes: []const u8, file_size_bytes: u64) Error!Header {
    if (header_bytes.len < HEADER_V2_BYTES or file_size_bytes < HEADER_V2_BYTES) {
        return error.InvalidHeader;
    }
    if (!hasQcow2Magic(header_bytes)) return error.InvalidMagic;

    const version = readBe(u32, header_bytes[4..8]);
    if (version != 2 and version != 3) return error.UnsupportedVersion;

    const backing_offset = readBe(u64, header_bytes[8..16]);
    const backing_size = readBe(u32, header_bytes[16..20]);
    if (backing_offset != 0 or backing_size != 0) return error.BackingFileUnsupported;

    const cluster_bits_raw = readBe(u32, header_bytes[20..24]);
    if (cluster_bits_raw < CLUSTER_BITS_MIN or cluster_bits_raw > CLUSTER_BITS_MAX) {
        return error.InvalidClusterBits;
    }
    const cluster_bits: u5 = @intCast(cluster_bits_raw);
    const cluster_size_bytes: u64 = @as(u64, 1) << cluster_bits;

    const virtual_size_bytes = readBe(u64, header_bytes[24..32]);
    const crypt_method = readBe(u32, header_bytes[32..36]);
    if (crypt_method != 0) return error.EncryptedImageUnsupported;

    const l1_size = readBe(u32, header_bytes[36..40]);
    const l1_table_offset = readBe(u64, header_bytes[40..48]);

    if (l1_size > 0) {
        if (l1_table_offset == 0 or (l1_table_offset & (cluster_size_bytes - 1)) != 0) {
            return error.OutOfBoundsOffset;
        }
        const l1_bytes = std.math.mul(u64, l1_size, @sizeOf(u64)) catch
            return error.OutOfBoundsOffset;
        const l1_end = std.math.add(u64, l1_table_offset, l1_bytes) catch
            return error.OutOfBoundsOffset;
        if (l1_end > file_size_bytes) return error.OutOfBoundsOffset;
    }

    var compression_type: CompressionType = .zlib;
    if (version == 3) {
        if (header_bytes.len < HEADER_V3_MIN_BYTES or file_size_bytes < HEADER_V3_MIN_BYTES) {
            return error.InvalidHeader;
        }
        const incompat = readBe(u64, header_bytes[72..80]);
        if ((incompat & INCOMPAT_CORRUPT) != 0) return error.CorruptImage;
        if ((incompat & INCOMPAT_EXTERNAL_DATA) != 0) return error.UnsupportedFeature;
        if ((incompat & INCOMPAT_EXTENDED_L2) != 0) return error.UnsupportedFeature;
        if ((incompat & ~INCOMPAT_SUPPORTED_MASK) != 0) return error.UnsupportedFeature;

        const header_length = readBe(u32, header_bytes[100..104]);
        if (header_length < HEADER_V3_MIN_BYTES or header_length > file_size_bytes) {
            return error.InvalidHeader;
        }
        if ((incompat & INCOMPAT_COMPRESSION_TYPE) != 0) {
            if (header_length < 105 or header_bytes.len < 105) return error.InvalidHeader;
            compression_type = switch (header_bytes[104]) {
                0 => .zlib,
                1 => .zstd,
                else => return error.UnsupportedCompression,
            };
        }
    }

    return .{
        .version = version,
        .cluster_bits = cluster_bits,
        .virtual_size_bytes = virtual_size_bytes,
        .l1_size = l1_size,
        .l1_table_offset = l1_table_offset,
        .compression_type = compression_type,
    };
}

/// Convert a QCOW2 file at `input_path` to a sparse raw disk image at `output_path`.
pub fn convertToRaw(
    alloc: Allocator,
    input_path: []const u8,
    output_path: []const u8,
    options: ConvertOptions,
) Error!ConvertStats {
    const io = global.io();
    const input = try openFileReadOnly(io, input_path);
    defer input.close(io);

    const output = try createOutputFile(io, output_path, options.overwrite);
    errdefer deleteFilePath(io, output_path);
    defer output.close(io);

    return convertFiles(alloc, input, output, options);
}

/// Convert an already-opened QCOW2 file into an already-opened writable raw file.
pub fn convertFiles(
    alloc: Allocator,
    input: std.Io.File,
    output: std.Io.File,
    options: ConvertOptions,
) Error!ConvertStats {
    const io = global.io();
    const input_size_bytes = try input.length(io);

    var header_buf: [128]u8 = @splat(0);
    const header_read_len = @min(header_buf.len, input_size_bytes);
    const header_n = try input.readPositionalAll(io, header_buf[0..header_read_len], 0);
    const header = try parseHeader(header_buf[0..header_n], input_size_bytes);

    const output_size_bytes = @max(header.virtual_size_bytes, options.min_size_bytes);
    try output.setLength(io, output_size_bytes);

    const cluster_size_bytes = header.clusterSizeBytes();
    const total_clusters = if (header.virtual_size_bytes == 0)
        0
    else
        (header.virtual_size_bytes - 1) / cluster_size_bytes + 1;

    var stats = ConvertStats{
        .virtual_size_bytes = header.virtual_size_bytes,
        .output_size_bytes = output_size_bytes,
        .cluster_size_bytes = cluster_size_bytes,
        .written_clusters = 0,
        .compressed_clusters = 0,
        .sparse_clusters = 0,
    };

    if (total_clusters == 0 or header.l1_size == 0) {
        stats.sparse_clusters = total_clusters;
        try output.sync(io);
        return stats;
    }

    const l2_entries_per_table = header.l2EntriesPerTable();
    const max_l1_needed: usize = @intCast((total_clusters - 1) / l2_entries_per_table + 1);
    const l1_count: usize = @min(@as(usize, header.l1_size), max_l1_needed);

    const l1_raw = try alloc.alloc(u8, l1_count * @sizeOf(u64));
    defer alloc.free(l1_raw);
    const l1_n = try input.readPositionalAll(io, l1_raw, header.l1_table_offset);
    if (l1_n != l1_raw.len) return error.OutOfBoundsOffset;

    var scratch = try ScratchBuffers.init(alloc, cluster_size_bytes);
    defer scratch.deinit(alloc);

    var done_clusters: u64 = 0;
    for (0..l1_count) |l1_idx| {
        const l1_entry = readBe(u64, l1_raw[l1_idx * 8 ..][0..8]);
        const l2_offset = l1_entry & L2E_OFFSET_MASK;
        const base_cluster: u64 = @as(u64, l1_idx) * @as(u64, l2_entries_per_table);
        const remaining_clusters = total_clusters - base_cluster;
        const table_clusters: usize = @intCast(@min(remaining_clusters, l2_entries_per_table));

        if (l2_offset == 0) {
            stats.sparse_clusters += table_clusters;
            done_clusters += table_clusters;
            notifyProgress(options, done_clusters, total_clusters);
            continue;
        }

        try convertL2Table(
            io,
            input,
            output,
            input_size_bytes,
            header,
            l2_offset,
            base_cluster,
            table_clusters,
            &scratch,
            &stats,
        );
        done_clusters += table_clusters;
        notifyProgress(options, done_clusters, total_clusters);
    }

    if (done_clusters < total_clusters) {
        stats.sparse_clusters += total_clusters - done_clusters;
    }

    try output.sync(io);
    return stats;
}

const ScratchBuffers = struct {
    l2_raw: []u8,
    cluster: []u8,
    compressed: []u8,
    window: []u8,

    fn init(alloc: Allocator, cluster_size_bytes: usize) Allocator.Error!ScratchBuffers {
        const l2_raw = try alloc.alloc(u8, cluster_size_bytes);
        errdefer alloc.free(l2_raw);
        const cluster = try alloc.alloc(u8, cluster_size_bytes);
        errdefer alloc.free(cluster);
        const compressed_cap = cluster_size_bytes + 4096;
        const compressed = try alloc.alloc(u8, compressed_cap);
        errdefer alloc.free(compressed);
        const window_len = @max(
            std.compress.flate.max_window_len,
            std.compress.zstd.default_window_len,
        );
        const window = try alloc.alloc(u8, window_len);
        return .{
            .l2_raw = l2_raw,
            .cluster = cluster,
            .compressed = compressed,
            .window = window,
        };
    }

    fn deinit(self: *ScratchBuffers, alloc: Allocator) void {
        alloc.free(self.window);
        alloc.free(self.compressed);
        alloc.free(self.cluster);
        alloc.free(self.l2_raw);
    }
};

fn convertL2Table(
    io: std.Io,
    input: std.Io.File,
    output: std.Io.File,
    input_size_bytes: u64,
    header: Header,
    l2_offset: u64,
    base_cluster: u64,
    table_clusters: usize,
    scratch: *ScratchBuffers,
    stats: *ConvertStats,
) Error!void {
    const cluster_size_bytes = header.clusterSizeBytes();
    if ((l2_offset & (cluster_size_bytes - 1)) != 0) return error.OutOfBoundsOffset;
    const l2_end = std.math.add(u64, l2_offset, cluster_size_bytes) catch
        return error.OutOfBoundsOffset;
    if (l2_end > input_size_bytes) return error.OutOfBoundsOffset;

    const l2_n = try input.readPositionalAll(io, scratch.l2_raw, l2_offset);
    if (l2_n != cluster_size_bytes) return error.OutOfBoundsOffset;

    for (0..table_clusters) |l2_idx| {
        const entry = readBe(u64, scratch.l2_raw[l2_idx * 8 ..][0..8]);
        const virt_offset = (base_cluster + @as(u64, l2_idx)) * @as(u64, cluster_size_bytes);
        const valid_bytes: usize = @intCast(@min(
            @as(u64, cluster_size_bytes),
            header.virtual_size_bytes - virt_offset,
        ));

        if ((entry & L2E_COMPRESSED_FLAG) != 0) {
            try decompressCluster(io, input, input_size_bytes, header, entry, scratch);
            stats.compressed_clusters += 1;
            if (isAllZero(scratch.cluster[0..valid_bytes])) {
                stats.sparse_clusters += 1;
            } else {
                try output.writePositionalAll(io, scratch.cluster[0..valid_bytes], virt_offset);
                stats.written_clusters += 1;
            }
            continue;
        }

        if ((entry & L2E_ZERO_FLAG) != 0) {
            stats.sparse_clusters += 1;
            continue;
        }

        const host_offset = entry & L2E_OFFSET_MASK;
        if (host_offset == 0) {
            stats.sparse_clusters += 1;
            continue;
        }
        if ((host_offset & (cluster_size_bytes - 1)) != 0 or host_offset >= input_size_bytes) {
            return error.OutOfBoundsOffset;
        }

        const avail: usize = @intCast(@min(@as(u64, valid_bytes), input_size_bytes - host_offset));
        const read_n = try input.readPositionalAll(io, scratch.cluster[0..avail], host_offset);
        if (read_n != avail) return error.OutOfBoundsOffset;
        if (avail < valid_bytes) @memset(scratch.cluster[avail..valid_bytes], 0);

        if (isAllZero(scratch.cluster[0..valid_bytes])) {
            stats.sparse_clusters += 1;
        } else {
            try output.writePositionalAll(io, scratch.cluster[0..valid_bytes], virt_offset);
            stats.written_clusters += 1;
        }
    }
}

fn decompressCluster(
    io: std.Io,
    input: std.Io.File,
    input_size_bytes: u64,
    header: Header,
    entry: u64,
    scratch: *ScratchBuffers,
) Error!void {
    const csize_shift: u6 = @intCast(62 - (@as(u32, header.cluster_bits) - 8));
    const offset_mask: u64 = (@as(u64, 1) << csize_shift) - 1;
    const csize_bits: u6 = @intCast(62 - @as(u32, csize_shift));
    const csize_mask: u64 = (@as(u64, 1) << csize_bits) - 1;

    const host_offset = entry & offset_mask;
    const nb_csectors = ((entry >> csize_shift) & csize_mask) + 1;
    if (host_offset >= input_size_bytes) return error.OutOfBoundsOffset;

    const raw_span = nb_csectors * 512;
    const sector_offset = host_offset & 511;
    if (raw_span <= sector_offset) return error.OutOfBoundsOffset;
    const max_compressed_bytes = raw_span - sector_offset;
    const read_len: usize = @intCast(@min(
        @min(max_compressed_bytes, input_size_bytes - host_offset),
        scratch.compressed.len,
    ));
    if (read_len == 0) return error.DecompressionFailed;

    const n = try input.readPositionalAll(io, scratch.compressed[0..read_len], host_offset);
    if (n == 0) return error.DecompressionFailed;

    var in_reader = std.Io.Reader.fixed(scratch.compressed[0..n]);
    const cluster_size_bytes = header.clusterSizeBytes();
    @memset(scratch.cluster[0..cluster_size_bytes], 0);

    switch (header.compression_type) {
        .zlib => {
            var decomp = std.compress.flate.Decompress.init(
                &in_reader,
                .raw,
                scratch.window[0..std.compress.flate.max_window_len],
            );
            try readExactDecompressed(&decomp.reader, scratch.cluster[0..cluster_size_bytes]);
        },
        .zstd => {
            var decomp = std.compress.zstd.Decompress.init(
                &in_reader,
                scratch.window[0..std.compress.zstd.default_window_len],
                .{},
            );
            try readExactDecompressed(&decomp.reader, scratch.cluster[0..cluster_size_bytes]);
        },
    }
}

fn readExactDecompressed(reader: *std.Io.Reader, dst: []u8) Error!void {
    var written: usize = 0;
    while (written < dst.len) {
        const n = reader.readSliceShort(dst[written..]) catch return error.DecompressionFailed;
        if (n == 0) break;
        written += n;
    }
    if (written != dst.len) return error.DecompressionFailed;
}

fn notifyProgress(options: ConvertOptions, done_clusters: u64, total_clusters: u64) void {
    if (options.progress_cb) |cb| {
        cb(done_clusters, total_clusters, options.progress_userdata);
    }
}

fn isAllZero(bytes: []const u8) bool {
    for (bytes) |b| {
        if (b != 0) return false;
    }
    return true;
}

fn readBe(comptime T: type, bytes: *const [@sizeOf(T)]u8) T {
    return std.mem.readInt(T, bytes, .big);
}

fn writeBe(comptime T: type, dst: *[@sizeOf(T)]u8, value: T) void {
    std.mem.writeInt(T, dst, value, .big);
}

fn openFileReadOnly(io: std.Io, path: []const u8) std.Io.File.OpenError!std.Io.File {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_only });
    }
    return std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
}

fn createOutputFile(
    io: std.Io,
    path: []const u8,
    overwrite: bool,
) std.Io.File.OpenError!std.Io.File {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.createFileAbsolute(io, path, .{
            .read = true,
            .truncate = overwrite,
            .exclusive = !overwrite,
        });
    }
    return std.Io.Dir.cwd().createFile(io, path, .{
        .read = true,
        .truncate = overwrite,
        .exclusive = !overwrite,
    });
}

fn deleteFilePath(io: std.Io, path: []const u8) void {
    if (std.fs.path.isAbsolute(path)) {
        std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    } else {
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
    }
}

// ============================================================================
// Unit Tests
// ============================================================================

fn compressRawDeflateForTest(alloc: Allocator, data: []const u8) ![]u8 {
    var out = try std.Io.Writer.Allocating.initCapacity(alloc, 8192);
    defer out.deinit();
    var comp_buf: [std.compress.flate.max_window_len]u8 = undefined;
    var comp = try std.compress.flate.Compress.init(
        &out.writer,
        &comp_buf,
        .raw,
        .default,
    );
    try comp.writer.writeAll(data);
    try comp.finish();
    return try out.toOwnedSlice();
}

test "qcow2: parseHeader validates v2 and v3 headers and rejects invalid images" {
    var v2: [HEADER_V2_BYTES]u8 = @splat(0);
    @memcpy(v2[0..4], &MAGIC);
    writeBe(u32, v2[4..8], 2);
    writeBe(u32, v2[20..24], 16); // 64 KiB clusters
    writeBe(u64, v2[24..32], 1024 * 1024);
    writeBe(u32, v2[36..40], 1);
    writeBe(u64, v2[40..48], 65536);

    const parsed_v2 = try parseHeader(&v2, 131072);
    try std.testing.expectEqual(@as(u32, 2), parsed_v2.version);
    try std.testing.expectEqual(@as(usize, 65536), parsed_v2.clusterSizeBytes());
    try std.testing.expectEqual(CompressionType.zlib, parsed_v2.compression_type);

    // Bad magic.
    var bad_magic = v2;
    bad_magic[0] = 'X';
    try std.testing.expectError(error.InvalidMagic, parseHeader(&bad_magic, 131072));

    // Unsupported version.
    var bad_ver = v2;
    writeBe(u32, bad_ver[4..8], 4);
    try std.testing.expectError(error.UnsupportedVersion, parseHeader(&bad_ver, 131072));

    // Backing file rejected.
    var backing = v2;
    writeBe(u64, backing[8..16], 4096);
    try std.testing.expectError(error.BackingFileUnsupported, parseHeader(&backing, 131072));

    // Encrypted image rejected.
    var enc = v2;
    writeBe(u32, enc[32..36], 1);
    try std.testing.expectError(error.EncryptedImageUnsupported, parseHeader(&enc, 131072));

    // Out-of-bounds L1 table rejected.
    try std.testing.expectError(error.OutOfBoundsOffset, parseHeader(&v2, 65536));

    // V3 with zstd compression type.
    var v3: [112]u8 = @splat(0);
    @memcpy(v3[0..HEADER_V2_BYTES], &v2);
    writeBe(u32, v3[4..8], 3);
    writeBe(u64, v3[72..80], INCOMPAT_COMPRESSION_TYPE);
    writeBe(u32, v3[100..104], 105);
    v3[104] = 1; // zstd
    const parsed_v3 = try parseHeader(&v3, 131072);
    try std.testing.expectEqual(CompressionType.zstd, parsed_v3.compression_type);

    // V3 corrupt bit rejected.
    var corrupt = v3;
    writeBe(u64, corrupt[72..80], INCOMPAT_CORRUPT);
    try std.testing.expectError(error.CorruptImage, parseHeader(&corrupt, 131072));
}

test "qcow2: convertToRaw handles uncompressed, sparse, zero-flag, and zlib-compressed clusters" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Build a synthetic 4-cluster (4 * 4096 = 16 KiB) QCOW2 v3 image:
    //   cluster 0: uncompressed pattern A
    //   cluster 1: unallocated (sparse hole)
    //   cluster 2: explicit zero flag (v3 bit 0)
    //   cluster 3: raw-deflate compressed pattern B
    const cluster_bits: u5 = 12; // 4096 bytes
    const cluster_size: usize = 4096;
    const virtual_size: u64 = 4 * cluster_size;

    var pattern_a: [cluster_size]u8 = undefined;
    var pattern_b: [cluster_size]u8 = undefined;
    for (0..cluster_size) |i| {
        pattern_a[i] = @truncate((i * 7 + 13) & 0xff);
        pattern_b[i] = @truncate((i / 32) ^ 0x5a);
    }
    const deflated_b = try compressRawDeflateForTest(alloc, &pattern_b);
    defer alloc.free(deflated_b);

    // File layout (4096-byte clusters):
    //   0x0000: header (v3, 104 bytes)
    //   0x1000: L1 table (1 entry -> L2 at 0x2000)
    //   0x2000: L2 table (4 entries)
    //   0x3000: cluster 0 data (uncompressed)
    //   0x4000 + 123: cluster 3 compressed data (deliberately unaligned offset!)
    const compressed_offset: u64 = 0x4000 + 123;
    const total_file_len: usize = @intCast(((compressed_offset + deflated_b.len + 511) / 512) * 512);
    const img = try alloc.alloc(u8, total_file_len);
    defer alloc.free(img);
    @memset(img, 0);

    // Header
    @memcpy(img[0..4], &MAGIC);
    writeBe(u32, img[4..8], 3);
    writeBe(u32, img[20..24], cluster_bits);
    writeBe(u64, img[24..32], virtual_size);
    writeBe(u32, img[36..40], 1); // l1_size
    writeBe(u64, img[40..48], 0x1000); // l1_table_offset
    writeBe(u32, img[96..100], 4); // refcount_order
    writeBe(u32, img[100..104], HEADER_V3_MIN_BYTES);

    // L1[0] -> L2 at 0x2000
    writeBe(u64, img[0x1000..0x1008], 0x2000 | (1 << 63));

    // L2[0]: uncompressed at 0x3000
    writeBe(u64, img[0x2000..0x2008], 0x3000 | (1 << 63));
    // L2[1]: 0 (unallocated)
    writeBe(u64, img[0x2008..0x2010], 0);
    // L2[2]: explicit zero cluster flag
    writeBe(u64, img[0x2010..0x2018], L2E_ZERO_FLAG);
    // L2[3]: compressed at compressed_offset
    const csize_shift: u6 = 62 - (@as(u6, cluster_bits) - 8);
    const additional_sectors: u64 =
        ((compressed_offset + deflated_b.len - 1) >> 9) - (compressed_offset >> 9);
    const l2_compressed = L2E_COMPRESSED_FLAG | (additional_sectors << csize_shift) | compressed_offset;
    writeBe(u64, img[0x2018..0x2020], l2_compressed);

    // Payloads
    @memcpy(img[0x3000..][0..cluster_size], &pattern_a);
    @memcpy(img[@intCast(compressed_offset)..][0..deflated_b.len], deflated_b);

    // Write synthetic QCOW2 file
    {
        const f = try tmp.dir.createFile(io, "test.qcow2", .{});
        defer f.close(io);
        try f.writePositionalAll(io, img, 0);
    }

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const in_path = try std.fs.path.join(alloc, &.{ dir_buf[0..dir_len], "test.qcow2" });
    defer alloc.free(in_path);
    const out_path = try std.fs.path.join(alloc, &.{ dir_buf[0..dir_len], "out.raw" });
    defer alloc.free(out_path);

    try std.testing.expect(isQcow2File(in_path));

    const ProgressCtx = struct {
        calls: usize = 0,
        last_done: u64 = 0,
        fn cb(done: u64, total: u64, ud: ?*anyopaque) void {
            _ = total;
            const ctx: *@This() = @ptrCast(@alignCast(ud.?));
            ctx.calls += 1;
            ctx.last_done = done;
        }
    };
    var progress_ctx = ProgressCtx{};

    // Also test min_size_bytes growth (32 KiB > 16 KiB virtual size).
    const stats = try convertToRaw(alloc, in_path, out_path, .{
        .min_size_bytes = 32768,
        .progress_cb = ProgressCtx.cb,
        .progress_userdata = &progress_ctx,
    });

    try std.testing.expectEqual(@as(u64, virtual_size), stats.virtual_size_bytes);
    try std.testing.expectEqual(@as(u64, 32768), stats.output_size_bytes);
    try std.testing.expectEqual(@as(u64, 2), stats.written_clusters);
    try std.testing.expectEqual(@as(u64, 1), stats.compressed_clusters);
    try std.testing.expectEqual(@as(u64, 2), stats.sparse_clusters);
    try std.testing.expectEqual(@as(usize, 1), progress_ctx.calls);
    try std.testing.expectEqual(@as(u64, 4), progress_ctx.last_done);
    try std.testing.expect(!isQcow2File(out_path));

    // Verify exact raw output contents.
    const raw_file = try std.Io.Dir.openFileAbsolute(io, out_path, .{});
    defer raw_file.close(io);
    try std.testing.expectEqual(@as(u64, 32768), try raw_file.length(io));

    const out_bytes = try alloc.alloc(u8, 32768);
    defer alloc.free(out_bytes);
    try std.testing.expectEqual(@as(usize, 32768), try raw_file.readPositionalAll(io, out_bytes, 0));

    try std.testing.expectEqualSlices(u8, &pattern_a, out_bytes[0..cluster_size]);
    try std.testing.expect(isAllZero(out_bytes[cluster_size .. 3 * cluster_size]));
    try std.testing.expectEqualSlices(u8, &pattern_b, out_bytes[3 * cluster_size .. 4 * cluster_size]);
    try std.testing.expect(isAllZero(out_bytes[4 * cluster_size ..]));
}

test "qcow2: rejects corrupt compressed cluster stream" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cluster_bits: u5 = 12;
    const img = try alloc.alloc(u8, 0x5000);
    defer alloc.free(img);
    @memset(img, 0);

    @memcpy(img[0..4], &MAGIC);
    writeBe(u32, img[4..8], 2);
    writeBe(u32, img[20..24], cluster_bits);
    writeBe(u64, img[24..32], 4096);
    writeBe(u32, img[36..40], 1);
    writeBe(u64, img[40..48], 0x1000);
    writeBe(u64, img[0x1000..0x1008], 0x2000);

    const csize_shift: u6 = 62 - (@as(u6, cluster_bits) - 8);
    writeBe(u64, img[0x2000..0x2008], L2E_COMPRESSED_FLAG | (0 << csize_shift) | 0x3000);
    // Invalid deflate block type (0b11 in bits 1..2).
    img[0x3000] = 0b0000_0111;

    {
        const f = try tmp.dir.createFile(io, "corrupt.qcow2", .{});
        defer f.close(io);
        try f.writePositionalAll(io, img, 0);
    }

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const in_path = try std.fs.path.join(alloc, &.{ dir_buf[0..dir_len], "corrupt.qcow2" });
    defer alloc.free(in_path);
    const out_path = try std.fs.path.join(alloc, &.{ dir_buf[0..dir_len], "corrupt.raw" });
    defer alloc.free(out_path);

    try std.testing.expectError(
        error.DecompressionFailed,
        convertToRaw(alloc, in_path, out_path, .{}),
    );
}
