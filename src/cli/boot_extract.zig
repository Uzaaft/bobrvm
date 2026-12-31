//! Pure-Zig read-only Linux cloud image direct-boot extractor.
//!
//! Inspects raw ARM64 Linux disk images (GPT + ext2/3/4 + FAT12/16/32 + BLS
//! `/loader/entries/*.conf` + GRUB `grub.cfg` hints), extracts and unpacks the
//! kernel to a raw uncompressed ARM64 `Image` (handling raw `Image`, gzip, and
//! Linux EFI `zboot` wrapping gzip or zstd), extracts the matching initrd, and
//! builds a tuned fast-boot kernel command line.
//!
//! All untrusted disk structures are bounds-checked and loop-bounded without
//! assertions or recursion. Unsupported layouts (ISOs, Windows, Btrfs-only
//! `/boot`, unpartitioned media) return `error.UnsupportedLayout` so callers
//! can fall back to UEFI cleanly.

const std = @import("std");
const Allocator = std.mem.Allocator;

const global = @import("../global.zig");

pub const SECTOR_SIZE_BYTES: u64 = 512;
pub const ARM64_IMAGE_MAGIC_OFFSET: usize = 0x38;
pub const ARM64_IMAGE_MAGIC = [4]u8{ 'A', 'R', 'M', 0x64 };

const GPT_SIGNATURE = [8]u8{ 'E', 'F', 'I', ' ', 'P', 'A', 'R', 'T' };
const GPT_HEADER_MIN_BYTES: usize = 92;
const GPT_HEADER_MAX_BYTES: usize = 512;
const GPT_ENTRY_MIN_BYTES: usize = 128;
const GPT_ENTRY_MAX_BYTES: usize = 512;
const GPT_ENTRIES_MAX: usize = 1024;

// GPT partition type GUIDs in on-disk mixed-endian representation.
// EFI System Partition: c12a7328-f81f-11d2-ba4b-00a0c93ec93b
const GUID_ESP = [16]u8{
    0x28, 0x73, 0x2a, 0xc1, 0x1f, 0xf8, 0xd2, 0x11,
    0xba, 0x4b, 0x00, 0xa0, 0xc9, 0x3e, 0xc9, 0x3b,
};
// Linux Extended Boot (XBOOTLDR): bc13c2ff-59e6-4262-a352-b275fd6f7172
const GUID_XBOOTLDR = [16]u8{
    0xff, 0xc2, 0x13, 0xbc, 0xe6, 0x59, 0x62, 0x42,
    0xa3, 0x52, 0xb2, 0x75, 0xfd, 0x6f, 0x71, 0x72,
};
// Linux ARM64 Root: b921b045-1df0-41c3-af44-4c6f280d3fae
const GUID_LINUX_ARM64_ROOT = [16]u8{
    0x45, 0xb0, 0x21, 0xb9, 0xf0, 0x1d, 0xc3, 0x41,
    0xaf, 0x44, 0x4c, 0x6f, 0x28, 0x0d, 0x3f, 0xae,
};
// Linux Filesystem Data: 0fc63daf-8483-4772-8e79-3d69d8477de4
const GUID_LINUX_FS = [16]u8{
    0xaf, 0x3d, 0xc6, 0x0f, 0x83, 0x84, 0x72, 0x47,
    0x8e, 0x79, 0x3d, 0x69, 0xd8, 0x47, 0x7d, 0xe4,
};

// Ext4 constants.
const EXT4_SUPER_MAGIC: u16 = 0xEF53;
const EXT4_ROOT_INO: u32 = 2;
const EXT4_INCOMPAT_COMPRESSION: u32 = 0x0001;
const EXT4_INCOMPAT_META_BG: u32 = 0x0010;
const EXT4_INCOMPAT_64BIT: u32 = 0x0080;
const EXT4_INCOMPAT_ENCRYPT: u32 = 0x10000;
const EXT4_EXTENTS_FL: u32 = 0x0008_0000;
const EXT4_INLINE_DATA_FL: u32 = 0x1000_0000;
const EXT4_EXTENT_MAGIC: u16 = 0xF30A;
const EXT4_EXTENT_DEPTH_MAX: u16 = 5;
const EXT4_MODE_TYPE_MASK: u16 = 0xF000;
const EXT4_MODE_DIR: u16 = 0x4000;
const EXT4_MODE_REG: u16 = 0x8000;
const EXT4_MODE_LNK: u16 = 0xA000;

// Safety limits for untrusted images.
const MAX_KERNEL_INPUT_BYTES: usize = 128 * 1024 * 1024;
const MAX_KERNEL_OUTPUT_BYTES: usize = 192 * 1024 * 1024;
const MAX_INITRD_BYTES: usize = 256 * 1024 * 1024;
const MAX_DIR_BYTES: usize = 4 * 1024 * 1024;
const MAX_TEXT_FILE_BYTES: usize = 512 * 1024;
const MAX_SYMLINK_HOPS: usize = 16;
const MAX_EXTENT_NODES: usize = 65536;
const MAX_FAT_CLUSTERS_WALK: usize = 262144;
const MAX_DIR_ENTRIES: usize = 8192;

pub const KernelFormat = enum(u8) {
    raw_arm64_image = 0,
    gzip = 1,
    zboot_gzip = 2,
    zboot_zstd = 3,
};

pub const RootSpecKind = enum(u8) {
    bls_options = 0,
    ext4_uuid = 1,
    gpt_partuuid = 2,
};

pub const ExtractOptions = struct {
    /// Directory where extracted `Image` and `initrd` are written.
    output_dir: []const u8,
    /// Optional filename prefix (e.g. VM name). Empty writes `Image` / `initrd`.
    file_prefix: []const u8 = "",
    /// Overwrite existing extracted files when true.
    overwrite: bool = true,
    /// Optional extra kernel command-line tokens appended at the end.
    extra_cmdline: []const u8 = "",
};

pub const ExtractedBoot = struct {
    kernel_path: []u8,
    initrd_path: ?[]u8,
    cmdline: []u8,
    kernel_format: KernelFormat,
    kernel_size_bytes: u64,
    initrd_size_bytes: u64,
    boot_partition_index: u32,
    root_spec_kind: RootSpecKind,

    pub fn deinit(self: *ExtractedBoot, alloc: Allocator) void {
        alloc.free(self.kernel_path);
        if (self.initrd_path) |p| alloc.free(p);
        alloc.free(self.cmdline);
    }
};

pub const Error = error{
    UnsupportedLayout,
    InvalidKernelImage,
    DecompressionFailed,
    FileTooLarge,
    InvalidPath,
} || Allocator.Error || std.Io.File.OpenError || std.Io.File.LengthError ||
    std.Io.File.ReadPositionalError || std.Io.File.WritePositionalError ||
    std.Io.File.SyncError || std.Io.Dir.CreateDirPathError;

pub const GptPartition = struct {
    index: u32,
    type_guid: [16]u8,
    part_guid: [16]u8,
    start_offset_bytes: u64,
    size_bytes: u64,
    name_buf: [36]u8,
    name_len: u8,

    pub fn name(self: *const GptPartition) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

pub const BlsEntry = struct {
    linux_path: ?[]const u8 = null,
    initrd_path: ?[]const u8 = null,
    options: ?[]const u8 = null,
    version: ?[]const u8 = null,
    title: ?[]const u8 = null,
};

pub const CmdlineParams = struct {
    root_arg: []const u8,
    root_fstype: ?[]const u8 = null,
    root_flags: ?[]const u8 = null,
    modules: ?[]const u8 = null,
    systemd_firstboot_off: bool = false,
    extra: []const u8 = "",
};

pub const UnpackResult = struct {
    format: KernelFormat,
    size_bytes: u64,
};

/// C ABI layout matching `bobrvm_linux_boot_info_s` in `include/bobrvm.h`.
pub const CLinuxBootInfo = extern struct {
    kernel_path: [1024]u8 = @splat(0),
    initrd_path: [1024]u8 = @splat(0),
    cmdline: [1024]u8 = @splat(0),
    kernel_size_bytes: u64 = 0,
    initrd_size_bytes: u64 = 0,
    boot_partition_index: u32 = 0,
    has_initrd: bool = false,
};

/// Inspect a raw disk image path and extract direct-boot artifacts into `options.output_dir`.
pub fn extractFromRawImage(
    alloc: Allocator,
    raw_disk_path: []const u8,
    options: ExtractOptions,
) Error!ExtractedBoot {
    if (raw_disk_path.len == 0 or options.output_dir.len == 0) return error.InvalidPath;
    const io = global.io();
    const file = try openFileReadOnly(io, raw_disk_path);
    defer file.close(io);
    return extractFromFile(alloc, file, options);
}

/// Inspect an already-opened raw disk image file and extract direct-boot artifacts.
pub fn extractFromFile(
    alloc: Allocator,
    file: std.Io.File,
    options: ExtractOptions,
) Error!ExtractedBoot {
    if (options.output_dir.len == 0) return error.InvalidPath;
    const io = global.io();
    const file_size_bytes = try file.length(io);

    const partitions = try parseGptPartitions(alloc, io, file, file_size_bytes);
    defer alloc.free(partitions);
    if (partitions.len == 0) return error.UnsupportedLayout;

    var candidate = (try discoverBootArtifacts(alloc, io, file, partitions)) orelse
        return error.UnsupportedLayout;
    defer candidate.deinit(alloc);

    try ensureDirPath(io, options.output_dir);

    const kernel_path = try joinPrefixedPath(
        alloc,
        options.output_dir,
        options.file_prefix,
        "Image",
    );
    errdefer alloc.free(kernel_path);

    const unpack = blk: {
        const kfile = try createOutputFile(io, kernel_path, options.overwrite);
        errdefer deleteFilePath(io, kernel_path);
        defer kfile.close(io);
        const res = try unpackKernelBytes(alloc, candidate.kernel_bytes, kfile);
        try kfile.sync(io);
        break :blk res;
    };
    errdefer deleteFilePath(io, kernel_path);

    var initrd_path: ?[]u8 = null;
    var initrd_size_bytes: u64 = 0;
    errdefer if (initrd_path) |p| {
        deleteFilePath(io, p);
        alloc.free(p);
    };
    if (candidate.initrd_bytes) |ibytes| {
        const ipath = try joinPrefixedPath(
            alloc,
            options.output_dir,
            options.file_prefix,
            "initrd",
        );
        errdefer alloc.free(ipath);
        const ifile = try createOutputFile(io, ipath, options.overwrite);
        errdefer deleteFilePath(io, ipath);
        defer ifile.close(io);
        try ifile.writePositionalAll(io, ibytes, 0);
        try ifile.sync(io);
        initrd_path = ipath;
        initrd_size_bytes = ibytes.len;
    }

    var cmd_params = candidate.cmdline_params;
    cmd_params.extra = options.extra_cmdline;
    const cmdline = try buildFastBootCmdline(alloc, cmd_params);

    return .{
        .kernel_path = kernel_path,
        .initrd_path = initrd_path,
        .cmdline = cmdline,
        .kernel_format = unpack.format,
        .kernel_size_bytes = unpack.size_bytes,
        .initrd_size_bytes = initrd_size_bytes,
        .boot_partition_index = candidate.boot_partition_index,
        .root_spec_kind = candidate.root_spec_kind,
    };
}

// ============================================================================
// GPT Partition Table Parser
// ============================================================================

/// Parse and CRC-validate primary GPT partitions from `file`.
pub fn parseGptPartitions(
    alloc: Allocator,
    io: std.Io,
    file: std.Io.File,
    file_size_bytes: u64,
) Error![]GptPartition {
    if (file_size_bytes < 34 * SECTOR_SIZE_BYTES) return error.UnsupportedLayout;

    var hdr: [GPT_HEADER_MAX_BYTES]u8 = @splat(0);
    const hdr_read = try file.readPositionalAll(io, &hdr, SECTOR_SIZE_BYTES);
    if (hdr_read < GPT_HEADER_MIN_BYTES) return error.UnsupportedLayout;
    if (!std.mem.eql(u8, hdr[0..8], &GPT_SIGNATURE)) return error.UnsupportedLayout;

    const header_size = readLe(u32, hdr[12..16]);
    if (header_size < GPT_HEADER_MIN_BYTES or header_size > GPT_HEADER_MAX_BYTES) {
        return error.UnsupportedLayout;
    }
    const stored_hdr_crc = readLe(u32, hdr[16..20]);
    var crc_buf: [GPT_HEADER_MAX_BYTES]u8 = hdr;
    @memset(crc_buf[16..20], 0);
    if (std.hash.Crc32.hash(crc_buf[0..header_size]) != stored_hdr_crc) {
        return error.UnsupportedLayout;
    }

    const entries_lba = readLe(u64, hdr[72..80]);
    const num_entries = readLe(u32, hdr[80..84]);
    const entry_size = readLe(u32, hdr[84..88]);
    const stored_entries_crc = readLe(u32, hdr[88..92]);

    if (num_entries == 0 or num_entries > GPT_ENTRIES_MAX) return error.UnsupportedLayout;
    if (entry_size < GPT_ENTRY_MIN_BYTES or entry_size > GPT_ENTRY_MAX_BYTES or
        (entry_size & 7) != 0)
    {
        return error.UnsupportedLayout;
    }

    const entries_offset = std.math.mul(u64, entries_lba, SECTOR_SIZE_BYTES) catch
        return error.UnsupportedLayout;
    const entries_bytes = std.math.mul(u64, num_entries, entry_size) catch
        return error.UnsupportedLayout;
    const entries_end = std.math.add(u64, entries_offset, entries_bytes) catch
        return error.UnsupportedLayout;
    if (entries_end > file_size_bytes) return error.UnsupportedLayout;

    const raw_entries = try alloc.alloc(u8, @intCast(entries_bytes));
    defer alloc.free(raw_entries);
    if (try file.readPositionalAll(io, raw_entries, entries_offset) != raw_entries.len) {
        return error.UnsupportedLayout;
    }
    if (std.hash.Crc32.hash(raw_entries) != stored_entries_crc) {
        return error.UnsupportedLayout;
    }

    return collectGptEntries(alloc, raw_entries, num_entries, entry_size, file_size_bytes);
}

fn collectGptEntries(
    alloc: Allocator,
    raw_entries: []const u8,
    num_entries: u32,
    entry_size: u32,
    file_size_bytes: u64,
) Error![]GptPartition {
    var parts: std.ArrayList(GptPartition) = .empty;
    errdefer parts.deinit(alloc);

    const total_sectors = file_size_bytes / SECTOR_SIZE_BYTES;
    for (0..num_entries) |i| {
        const ent = raw_entries[i * entry_size ..][0..entry_size];
        if (isAllZero(ent[0..16])) continue;

        const first_lba = readLe(u64, ent[32..40]);
        const last_lba = readLe(u64, ent[40..48]);
        if (first_lba == 0 or last_lba < first_lba or last_lba >= total_sectors) {
            return error.UnsupportedLayout;
        }
        const sectors = (last_lba - first_lba) + 1;
        const start_offset = std.math.mul(u64, first_lba, SECTOR_SIZE_BYTES) catch
            return error.UnsupportedLayout;
        const size_bytes = std.math.mul(u64, sectors, SECTOR_SIZE_BYTES) catch
            return error.UnsupportedLayout;
        const end_offset = std.math.add(u64, start_offset, size_bytes) catch
            return error.UnsupportedLayout;
        if (end_offset > file_size_bytes) return error.UnsupportedLayout;

        var p = GptPartition{
            .index = @intCast(i + 1),
            .type_guid = ent[0..16].*,
            .part_guid = ent[16..32].*,
            .start_offset_bytes = start_offset,
            .size_bytes = size_bytes,
            .name_buf = @splat(0),
            .name_len = 0,
        };
        p.name_len = decodeUtf16LeAscii(ent[56..128], &p.name_buf);
        try parts.append(alloc, p);
    }

    return parts.toOwnedSlice(alloc);
}

// ============================================================================
// Boot Artifact Discovery
// ============================================================================

const BootCandidate = struct {
    kernel_bytes: []u8,
    initrd_bytes: ?[]u8,
    cmdline_params: CmdlineParams,
    owned_root_arg: []u8,
    owned_root_flags: ?[]u8 = null,
    owned_root_fstype: ?[]u8 = null,
    owned_modules: ?[]u8 = null,
    boot_partition_index: u32,
    root_spec_kind: RootSpecKind,

    fn deinit(self: *BootCandidate, alloc: Allocator) void {
        alloc.free(self.kernel_bytes);
        if (self.initrd_bytes) |b| alloc.free(b);
        alloc.free(self.owned_root_arg);
        if (self.owned_root_flags) |s| alloc.free(s);
        if (self.owned_root_fstype) |s| alloc.free(s);
        if (self.owned_modules) |s| alloc.free(s);
    }
};

const RootFallback = struct {
    root_arg: []u8,
    root_fstype: ?[]u8,
    kind: RootSpecKind,
};

fn discoverBootArtifacts(
    alloc: Allocator,
    io: std.Io,
    file: std.Io.File,
    partitions: []const GptPartition,
) Error!?BootCandidate {
    // Pass 1: dedicated XBOOTLDR ext4 partitions (e.g. Fedora separate /boot).
    for (partitions) |part| {
        if (!std.mem.eql(u8, &part.type_guid, &GUID_XBOOTLDR)) continue;
        if (try probeExt4Partition(alloc, io, file, part, partitions)) |cand| return cand;
    }
    // Pass 2: all remaining ext4 partitions (Debian, Ubuntu, Alpine, generic).
    for (partitions) |part| {
        if (std.mem.eql(u8, &part.type_guid, &GUID_XBOOTLDR)) continue;
        if (try probeExt4Partition(alloc, io, file, part, partitions)) |cand| return cand;
    }
    // Pass 3: FAT12/16/32 ESP or boot partitions containing kernels or BLS entries.
    for (partitions) |part| {
        if (try probeFatPartition(alloc, io, file, part, partitions)) |cand| return cand;
    }
    return null;
}

fn probeExt4Partition(
    alloc: Allocator,
    io: std.Io,
    file: std.Io.File,
    part: GptPartition,
    all_parts: []const GptPartition,
) Error!?BootCandidate {
    var vol = (Ext4Volume.open(io, file, part.start_offset_bytes, part.size_bytes) catch
        return null) orelse return null;

    // Strategy 1: BLS entries under `/loader/entries` or `/boot/loader/entries`.
    const bls_dirs = [_][]const u8{ "/loader/entries", "/boot/loader/entries" };
    for (bls_dirs) |bls_dir| {
        if (try tryExtractFromExt4Bls(alloc, &vol, part, all_parts, bls_dir)) |cand| {
            return cand;
        }
    }

    // Strategy 2: `/boot` directory or `/` kernel/initrd files & symlinks.
    return try tryExtractFromExt4Direct(alloc, &vol, part, all_parts);
}

fn tryExtractFromExt4Bls(
    alloc: Allocator,
    vol: *Ext4Volume,
    part: GptPartition,
    all_parts: []const GptPartition,
    bls_dir: []const u8,
) Error!?BootCandidate {
    const dir_ino = (vol.resolvePath(alloc, bls_dir) catch return null) orelse return null;
    const entries = vol.listDir(alloc, dir_ino) catch return null;
    defer freeDirEntries(alloc, entries);

    const best_name = selectBestBlsFilename(entries) orelse return null;
    const full_bls_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ bls_dir, best_name });
    defer alloc.free(full_bls_path);

    const bls_ino = (vol.resolvePath(alloc, full_bls_path) catch return null) orelse return null;
    const bls_bytes = vol.readRegularFile(alloc, bls_ino, MAX_TEXT_FILE_BYTES) catch return null;
    defer alloc.free(bls_bytes);

    const bls = parseBlsEntry(bls_bytes);
    const linux_rel = bls.linux_path orelse return null;

    const k_ino = (try resolveBootRelativeExt4(alloc, vol, linux_rel)) orelse return null;
    const kernel_bytes = vol.readRegularFile(alloc, k_ino, MAX_KERNEL_INPUT_BYTES) catch
        return null;
    errdefer alloc.free(kernel_bytes);

    var initrd_bytes: ?[]u8 = null;
    errdefer if (initrd_bytes) |b| alloc.free(b);
    if (bls.initrd_path) |ird_rel| {
        if (try resolveBootRelativeExt4(alloc, vol, ird_rel)) |i_ino| {
            initrd_bytes = vol.readRegularFile(alloc, i_ino, MAX_INITRD_BYTES) catch null;
        }
    }

    return try buildCandidateFromOptions(
        alloc,
        vol.io,
        vol.file,
        part,
        all_parts,
        vol.uuid,
        kernel_bytes,
        initrd_bytes,
        bls.options,
        true,
    );
}

fn tryExtractFromExt4Direct(
    alloc: Allocator,
    vol: *Ext4Volume,
    part: GptPartition,
    all_parts: []const GptPartition,
) Error!?BootCandidate {
    const boot_dirs = [_][]const u8{ "/boot", "/" };
    for (boot_dirs) |dir_path| {
        const dir_ino = (vol.resolvePath(alloc, dir_path) catch continue) orelse continue;
        const entries = vol.listDir(alloc, dir_ino) catch continue;
        defer freeDirEntries(alloc, entries);

        const kname = selectBestKernelName(entries) orelse continue;
        const kpath = try joinFsPath(alloc, dir_path, kname);
        defer alloc.free(kpath);

        const k_ino = (vol.resolvePath(alloc, kpath) catch continue) orelse continue;
        const kernel_bytes = vol.readRegularFile(alloc, k_ino, MAX_KERNEL_INPUT_BYTES) catch
            continue;
        errdefer alloc.free(kernel_bytes);

        const resolved_kname = (vol.resolveBasename(alloc, kpath) catch null) orelse kname;
        defer if (resolved_kname.ptr != kname.ptr) alloc.free(resolved_kname);

        var initrd_bytes: ?[]u8 = null;
        errdefer if (initrd_bytes) |b| alloc.free(b);
        if (selectMatchingInitrdName(entries, resolved_kname) orelse
            selectMatchingInitrdName(entries, kname)) |iname|
        {
            const ipath = try joinFsPath(alloc, dir_path, iname);
            defer alloc.free(ipath);
            if (vol.resolvePath(alloc, ipath) catch null) |i_ino| {
                initrd_bytes = vol.readRegularFile(alloc, i_ino, MAX_INITRD_BYTES) catch null;
            }
        }

        // Optional hint from `/boot/grub/grub.cfg` (e.g. Alpine `modules=...`).
        const grub_hint = readGrubModulesHint(alloc, vol);
        defer if (grub_hint) |h| alloc.free(h);

        const is_root_fs = std.mem.eql(u8, dir_path, "/boot") or
            ((vol.resolvePath(alloc, "/etc") catch null) != null);
        return try buildCandidateFromDirect(
            alloc,
            vol.io,
            vol.file,
            part,
            all_parts,
            vol.uuid,
            is_root_fs,
            kernel_bytes,
            initrd_bytes,
            grub_hint,
        );
    }
    return null;
}

fn probeFatPartition(
    alloc: Allocator,
    io: std.Io,
    file: std.Io.File,
    part: GptPartition,
    all_parts: []const GptPartition,
) Error!?BootCandidate {
    var vol = (FatVolume.open(io, file, part.start_offset_bytes, part.size_bytes) catch
        return null) orelse return null;

    // Strategy 1: BLS entries on ESP (`/loader/entries`).
    if (try tryExtractFromFatBls(alloc, &vol, part, all_parts)) |cand| return cand;

    // Strategy 2: kernel/initrd placed directly on ESP (`/`, `/boot`).
    const dirs = [_][]const u8{ "/boot", "/" };
    for (dirs) |dir_path| {
        const entries = vol.listDir(alloc, dir_path) catch continue;
        defer freeFatEntries(alloc, entries);

        const kname = selectBestFatKernelName(entries) orelse continue;
        const kpath = try joinFsPath(alloc, dir_path, kname);
        defer alloc.free(kpath);

        const kernel_bytes = (vol.readFilePath(alloc, kpath, MAX_KERNEL_INPUT_BYTES) catch
            continue) orelse continue;
        errdefer alloc.free(kernel_bytes);

        var initrd_bytes: ?[]u8 = null;
        errdefer if (initrd_bytes) |b| alloc.free(b);
        if (selectMatchingFatInitrdName(entries, kname)) |iname| {
            const ipath = try joinFsPath(alloc, dir_path, iname);
            defer alloc.free(ipath);
            initrd_bytes = vol.readFilePath(alloc, ipath, MAX_INITRD_BYTES) catch null;
        }

        const root = (try findRootFallback(alloc, io, file, part, all_parts, null, false)) orelse {
            alloc.free(kernel_bytes);
            if (initrd_bytes) |b| alloc.free(b);
            return null;
        };
        errdefer {
            alloc.free(root.root_arg);
            if (root.root_fstype) |t| alloc.free(t);
        }

        return BootCandidate{
            .kernel_bytes = kernel_bytes,
            .initrd_bytes = initrd_bytes,
            .cmdline_params = .{
                .root_arg = root.root_arg,
                .root_fstype = root.root_fstype,
            },
            .owned_root_arg = root.root_arg,
            .owned_root_fstype = root.root_fstype,
            .boot_partition_index = part.index,
            .root_spec_kind = root.kind,
        };
    }
    return null;
}

fn tryExtractFromFatBls(
    alloc: Allocator,
    vol: *FatVolume,
    part: GptPartition,
    all_parts: []const GptPartition,
) Error!?BootCandidate {
    const entries = vol.listDir(alloc, "/loader/entries") catch return null;
    defer freeFatEntries(alloc, entries);

    const best_name = selectBestFatBlsFilename(entries) orelse return null;
    const full_path = try std.fmt.allocPrint(alloc, "/loader/entries/{s}", .{best_name});
    defer alloc.free(full_path);

    const bls_bytes = (vol.readFilePath(alloc, full_path, MAX_TEXT_FILE_BYTES) catch
        return null) orelse return null;
    defer alloc.free(bls_bytes);

    const bls = parseBlsEntry(bls_bytes);
    const linux_rel = bls.linux_path orelse return null;
    const kernel_bytes = (vol.readFilePath(alloc, linux_rel, MAX_KERNEL_INPUT_BYTES) catch
        return null) orelse return null;
    errdefer alloc.free(kernel_bytes);

    var initrd_bytes: ?[]u8 = null;
    errdefer if (initrd_bytes) |b| alloc.free(b);
    if (bls.initrd_path) |ird_rel| {
        initrd_bytes = vol.readFilePath(alloc, ird_rel, MAX_INITRD_BYTES) catch null;
    }

    return try buildCandidateFromOptions(
        alloc,
        vol.io,
        vol.file,
        part,
        all_parts,
        null,
        kernel_bytes,
        initrd_bytes,
        bls.options,
        true,
    );
}

fn buildCandidateFromOptions(
    alloc: Allocator,
    io: std.Io,
    file: std.Io.File,
    boot_part: GptPartition,
    all_parts: []const GptPartition,
    boot_ext4_uuid: ?[16]u8,
    kernel_bytes: []u8,
    initrd_bytes: ?[]u8,
    bls_options: ?[]const u8,
    from_bls: bool,
) Error!?BootCandidate {
    const parsed = parseKernelOptionsTokens(bls_options orelse "");

    var owned_root_arg: []u8 = undefined;
    var owned_root_fstype: ?[]u8 = null;
    var root_kind: RootSpecKind = .bls_options;

    if (parsed.root_arg) |r| {
        owned_root_arg = try alloc.dupe(u8, r);
        if (parsed.root_fstype) |ft| {
            owned_root_fstype = try alloc.dupe(u8, ft);
        }
        root_kind = if (from_bls) .bls_options else .ext4_uuid;
    } else {
        const fb = (try findRootFallback(
            alloc,
            io,
            file,
            boot_part,
            all_parts,
            boot_ext4_uuid,
            false,
        )) orelse {
            alloc.free(kernel_bytes);
            if (initrd_bytes) |b| alloc.free(b);
            return null;
        };
        owned_root_arg = fb.root_arg;
        owned_root_fstype = fb.root_fstype;
        root_kind = fb.kind;
    }
    errdefer {
        alloc.free(owned_root_arg);
        if (owned_root_fstype) |s| alloc.free(s);
    }

    const owned_root_flags = if (parsed.root_flags) |rf| try alloc.dupe(u8, rf) else null;
    errdefer if (owned_root_flags) |s| alloc.free(s);

    const owned_modules = if (parsed.modules) |m| try alloc.dupe(u8, m) else null;
    errdefer if (owned_modules) |s| alloc.free(s);

    return BootCandidate{
        .kernel_bytes = kernel_bytes,
        .initrd_bytes = initrd_bytes,
        .cmdline_params = .{
            .root_arg = owned_root_arg,
            .root_fstype = owned_root_fstype,
            .root_flags = owned_root_flags,
            .modules = owned_modules,
            .systemd_firstboot_off = parsed.systemd_firstboot_off,
        },
        .owned_root_arg = owned_root_arg,
        .owned_root_flags = owned_root_flags,
        .owned_root_fstype = owned_root_fstype,
        .owned_modules = owned_modules,
        .boot_partition_index = boot_part.index,
        .root_spec_kind = root_kind,
    };
}

fn buildCandidateFromDirect(
    alloc: Allocator,
    io: std.Io,
    file: std.Io.File,
    boot_part: GptPartition,
    all_parts: []const GptPartition,
    boot_ext4_uuid: [16]u8,
    is_root_fs: bool,
    kernel_bytes: []u8,
    initrd_bytes: ?[]u8,
    grub_modules: ?[]const u8,
) Error!?BootCandidate {
    const fb = (try findRootFallback(
        alloc,
        io,
        file,
        boot_part,
        all_parts,
        boot_ext4_uuid,
        is_root_fs,
    )) orelse {
        alloc.free(kernel_bytes);
        if (initrd_bytes) |b| alloc.free(b);
        return null;
    };
    errdefer {
        alloc.free(fb.root_arg);
        if (fb.root_fstype) |s| alloc.free(s);
    }

    const owned_modules = if (grub_modules) |m| try alloc.dupe(u8, m) else null;
    errdefer if (owned_modules) |s| alloc.free(s);

    return BootCandidate{
        .kernel_bytes = kernel_bytes,
        .initrd_bytes = initrd_bytes,
        .cmdline_params = .{
            .root_arg = fb.root_arg,
            .root_fstype = fb.root_fstype,
            .modules = owned_modules,
        },
        .owned_root_arg = fb.root_arg,
        .owned_root_fstype = fb.root_fstype,
        .owned_modules = owned_modules,
        .boot_partition_index = boot_part.index,
        .root_spec_kind = fb.kind,
    };
}

fn findRootFallback(
    alloc: Allocator,
    io: std.Io,
    file: std.Io.File,
    boot_part: GptPartition,
    all_parts: []const GptPartition,
    boot_ext4_uuid: ?[16]u8,
    boot_is_root: bool,
) Error!?RootFallback {
    if (boot_is_root) {
        if (boot_ext4_uuid) |uuid| {
            if (!isAllZero(&uuid)) {
                const uuid_str = formatExt4Uuid(uuid);
                return .{
                    .root_arg = try std.fmt.allocPrint(alloc, "root=UUID={s}", .{uuid_str}),
                    .root_fstype = try alloc.dupe(u8, "ext4"),
                    .kind = .ext4_uuid,
                };
            }
        }
        const part_str = formatGptGuid(boot_part.part_guid);
        return .{
            .root_arg = try std.fmt.allocPrint(alloc, "root=PARTUUID={s}", .{part_str}),
            .root_fstype = try alloc.dupe(u8, "ext4"),
            .kind = .gpt_partuuid,
        };
    }

    // Look for a separate Linux root partition (prefer ARM64 root GUID, then largest Linux FS).
    var best_part: ?GptPartition = null;
    for (all_parts) |p| {
        if (p.index == boot_part.index) continue;
        if (std.mem.eql(u8, &p.type_guid, &GUID_ESP) or
            std.mem.eql(u8, &p.type_guid, &GUID_XBOOTLDR)) continue;
        const is_arm64_root = std.mem.eql(u8, &p.type_guid, &GUID_LINUX_ARM64_ROOT);
        const is_linux_fs = std.mem.eql(u8, &p.type_guid, &GUID_LINUX_FS);
        if (!is_arm64_root and !is_linux_fs) continue;
        if (best_part) |cur| {
            const cur_arm64 = std.mem.eql(u8, &cur.type_guid, &GUID_LINUX_ARM64_ROOT);
            if ((is_arm64_root and !cur_arm64) or
                (is_arm64_root == cur_arm64 and p.size_bytes > cur.size_bytes))
            {
                best_part = p;
            }
        } else {
            best_part = p;
        }
    }

    const root_part = best_part orelse return null;
    const maybe_ext4 = Ext4Volume.open(
        io,
        file,
        root_part.start_offset_bytes,
        root_part.size_bytes,
    ) catch null;
    if (maybe_ext4) |v| {
        if (!isAllZero(&v.uuid)) {
            const uuid_str = formatExt4Uuid(v.uuid);
            return .{
                .root_arg = try std.fmt.allocPrint(alloc, "root=UUID={s}", .{uuid_str}),
                .root_fstype = try alloc.dupe(u8, "ext4"),
                .kind = .ext4_uuid,
            };
        }
    }
    const part_str = formatGptGuid(root_part.part_guid);
    return .{
        .root_arg = try std.fmt.allocPrint(alloc, "root=PARTUUID={s}", .{part_str}),
        .root_fstype = null,
        .kind = .gpt_partuuid,
    };
}

// ============================================================================
// BLS & Command-Line Parsing / Formatting
// ============================================================================

/// Parse a Boot Loader Specification Type #1 `.conf` file.
pub fn parseBlsEntry(text: []const u8) BlsEntry {
    var entry = BlsEntry{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const sep = std.mem.indexOfAny(u8, line, " \t") orelse continue;
        const key = line[0..sep];
        const val = std.mem.trim(u8, line[sep..], " \t");
        if (val.len == 0) continue;

        if (std.mem.eql(u8, key, "linux")) {
            entry.linux_path = val;
        } else if (std.mem.eql(u8, key, "initrd")) {
            entry.initrd_path = val;
        } else if (std.mem.eql(u8, key, "options")) {
            entry.options = val;
        } else if (std.mem.eql(u8, key, "version")) {
            entry.version = val;
        } else if (std.mem.eql(u8, key, "title")) {
            entry.title = val;
        }
    }
    return entry;
}

const ParsedOptionsTokens = struct {
    root_arg: ?[]const u8 = null,
    root_flags: ?[]const u8 = null,
    root_fstype: ?[]const u8 = null,
    modules: ?[]const u8 = null,
    systemd_firstboot_off: bool = false,
};

fn parseKernelOptionsTokens(options: []const u8) ParsedOptionsTokens {
    var out = ParsedOptionsTokens{};
    var it = std.mem.tokenizeAny(u8, options, " \t\r\n");
    while (it.next()) |tok| {
        if (std.mem.startsWith(u8, tok, "root=")) {
            out.root_arg = tok;
        } else if (std.mem.startsWith(u8, tok, "rootflags=")) {
            out.root_flags = tok["rootflags=".len..];
        } else if (std.mem.startsWith(u8, tok, "rootfstype=")) {
            out.root_fstype = tok["rootfstype=".len..];
        } else if (std.mem.startsWith(u8, tok, "modules=")) {
            out.modules = tok["modules=".len..];
        } else if (std.mem.eql(u8, tok, "systemd.firstboot=off")) {
            out.systemd_firstboot_off = true;
        }
    }
    return out;
}

/// Build a tuned fast-boot ARM64 kernel command line.
pub fn buildFastBootCmdline(alloc: Allocator, params: CmdlineParams) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    try out.appendSlice(alloc, params.root_arg);
    if (params.root_fstype) |fstype| {
        if (fstype.len > 0) {
            try out.appendSlice(alloc, " rootfstype=");
            try out.appendSlice(alloc, fstype);
        }
    }
    if (params.root_flags) |rflags| {
        if (rflags.len > 0) {
            try out.appendSlice(alloc, " rootflags=");
            try out.appendSlice(alloc, rflags);
        }
    }
    if (params.modules) |mods| {
        if (mods.len > 0) {
            try out.appendSlice(alloc, " modules=");
            try out.appendSlice(alloc, mods);
        }
    }
    if (params.systemd_firstboot_off) {
        try out.appendSlice(alloc, " systemd.firstboot=off");
    }
    // Omit bare `ds=nocloud` (without `;s=...`): it forces cloud-init into
    // `[dsmode=local]` and stalls Debian 13 `cloud-init` in `init-local`.
    // Cloud-init's `ds-identify` discovers the NoCloud `cidata` ISO directly.
    try out.appendSlice(
        alloc,
        " rw console=ttyAMA0 quiet loglevel=1 systemd.show_status=0",
    );
    const trimmed_extra = std.mem.trim(u8, params.extra, " \t\r\n");
    if (trimmed_extra.len > 0) {
        try out.append(alloc, ' ');
        try out.appendSlice(alloc, trimmed_extra);
    }
    return out.toOwnedSlice(alloc);
}

fn readGrubModulesHint(alloc: Allocator, vol: *Ext4Volume) ?[]u8 {
    const ino = (vol.resolvePath(alloc, "/boot/grub/grub.cfg") catch return null) orelse
        return null;
    const bytes = vol.readRegularFile(alloc, ino, MAX_TEXT_FILE_BYTES) catch return null;
    defer alloc.free(bytes);

    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, line, "linux") or line.len <= 5) continue;
        if (line[5] != ' ' and line[5] != '\t') continue;
        const parsed = parseKernelOptionsTokens(line[5..]);
        if (parsed.modules) |mods| {
            return alloc.dupe(u8, mods) catch null;
        }
    }
    return null;
}

// ============================================================================
// Kernel Unpacker (Raw ARM64 Image, gzip, Linux EFI zboot)
// ============================================================================

/// Detect kernel container format, unpack (if compressed) to raw ARM64 `Image`,
/// verify `"ARM\x64"` at offset `0x38`, and write the uncompressed Image to `out_file`.
pub fn unpackKernelBytes(
    alloc: Allocator,
    raw_bytes: []const u8,
    out_file: std.Io.File,
) Error!UnpackResult {
    if (raw_bytes.len < 64) return error.InvalidKernelImage;

    // 1. Raw uncompressed ARM64 Image (`"ARM\x64"` at offset 0x38).
    if (hasArm64ImageMagic(raw_bytes)) {
        if (raw_bytes.len > MAX_KERNEL_OUTPUT_BYTES) return error.FileTooLarge;
        try out_file.writePositionalAll(global.io(), raw_bytes, 0);
        return .{ .format = .raw_arm64_image, .size_bytes = raw_bytes.len };
    }

    // 2. Direct gzip stream (`1f 8b`).
    if (raw_bytes[0] == 0x1f and raw_bytes[1] == 0x8b) {
        const written = try decompressGzipToImage(alloc, raw_bytes, out_file);
        return .{ .format = .gzip, .size_bytes = written };
    }

    // 3. Linux EFI zboot (`MZ` + `"zimg"` at offset 4).
    if (raw_bytes[0] == 'M' and raw_bytes[1] == 'Z' and
        std.mem.eql(u8, raw_bytes[4..8], "zimg"))
    {
        return unpackZboot(alloc, raw_bytes, out_file);
    }

    return error.InvalidKernelImage;
}

fn unpackZboot(
    alloc: Allocator,
    raw_bytes: []const u8,
    out_file: std.Io.File,
) Error!UnpackResult {
    const payload_offset = readLe(u32, raw_bytes[8..12]);
    const payload_size = readLe(u32, raw_bytes[12..16]);
    if (payload_offset < 0x28 or payload_size == 0) return error.InvalidKernelImage;

    const payload_end = std.math.add(u64, payload_offset, payload_size) catch
        return error.InvalidKernelImage;
    if (payload_end > raw_bytes.len) return error.InvalidKernelImage;

    const comp_field = raw_bytes[0x18..0x28];
    const comp_len = std.mem.indexOfScalar(u8, comp_field, 0) orelse comp_field.len;
    const comp_name = comp_field[0..comp_len];
    const payload = raw_bytes[payload_offset..@intCast(payload_end)];

    if (std.mem.eql(u8, comp_name, "gzip")) {
        const written = try decompressGzipToImage(alloc, payload, out_file);
        return .{ .format = .zboot_gzip, .size_bytes = written };
    }
    if (std.mem.eql(u8, comp_name, "zstd")) {
        const written = try decompressZstdToImage(alloc, payload, out_file);
        return .{ .format = .zboot_zstd, .size_bytes = written };
    }
    return error.UnsupportedLayout;
}

fn decompressGzipToImage(
    alloc: Allocator,
    compressed: []const u8,
    out_file: std.Io.File,
) Error!u64 {
    const window = try alloc.alloc(u8, std.compress.flate.max_window_len);
    defer alloc.free(window);
    var in_reader = std.Io.Reader.fixed(compressed);
    var decomp = std.compress.flate.Decompress.init(&in_reader, .gzip, window);
    return streamVerifyArm64Image(&decomp.reader, &in_reader, false, out_file);
}

fn decompressZstdToImage(
    alloc: Allocator,
    compressed: []const u8,
    out_file: std.Io.File,
) Error!u64 {
    const window_buf_len = std.compress.zstd.default_window_len + std.compress.zstd.block_size_max;
    const window = try alloc.alloc(u8, window_buf_len);
    defer alloc.free(window);
    var in_reader = std.Io.Reader.fixed(compressed);
    var decomp = std.compress.zstd.Decompress.init(&in_reader, window, .{});
    return streamVerifyArm64Image(&decomp.reader, &in_reader, true, out_file);
}

fn streamVerifyArm64Image(
    reader: *std.Io.Reader,
    source_reader: *const std.Io.Reader,
    allow_zboot_size_trailer: bool,
    out_file: std.Io.File,
) Error!u64 {
    const io = global.io();

    var header_probe: [64]u8 = @splat(0);
    var header_filled: usize = 0;
    var total_written: u64 = 0;

    while (true) {
        if (reader.bufferedLen() == 0) {
            reader.fillMore() catch |err| switch (err) {
                error.EndOfStream => break,
                else => {
                    // Linux EFI zboot appends a 4-byte LE uncompressed size trailer after
                    // a zstd frame. Accept trailing error only when <= 4 source bytes
                    // remain and a valid ARM64 Image header was already decompressed.
                    const remaining = source_reader.end - source_reader.seek;
                    if (allow_zboot_size_trailer and remaining <= 4 and
                        header_filled == header_probe.len and hasArm64ImageMagic(&header_probe))
                    {
                        break;
                    }
                    return error.DecompressionFailed;
                },
            };
        }
        const chunk = reader.buffered();
        if (chunk.len == 0) break;

        if (header_filled < header_probe.len) {
            const take = @min(chunk.len, header_probe.len - header_filled);
            @memcpy(header_probe[header_filled..][0..take], chunk[0..take]);
            header_filled += take;
        }
        if (total_written + chunk.len > MAX_KERNEL_OUTPUT_BYTES) return error.FileTooLarge;
        try out_file.writePositionalAll(io, chunk, total_written);
        total_written += chunk.len;
        reader.toss(chunk.len);
    }

    if (header_filled < header_probe.len or !hasArm64ImageMagic(&header_probe)) {
        return error.InvalidKernelImage;
    }
    return total_written;
}

pub fn hasArm64ImageMagic(bytes: []const u8) bool {
    return bytes.len >= ARM64_IMAGE_MAGIC_OFFSET + ARM64_IMAGE_MAGIC.len and
        std.mem.eql(
            u8,
            bytes[ARM64_IMAGE_MAGIC_OFFSET..][0..ARM64_IMAGE_MAGIC.len],
            &ARM64_IMAGE_MAGIC,
        );
}

// ============================================================================
// Read-Only Ext4 Volume Reader (No Recursion)
// ============================================================================

const Ext4DirEntry = struct {
    name: []u8,
    inode: u32,
    file_type: u8,
};

const Ext4Inode = struct {
    mode: u16,
    size_bytes: u64,
    flags: u32,
    blocks_lo: u32,
    file_acl_lo: u32,
    block_area: [60]u8,

    fn isDir(self: Ext4Inode) bool {
        return (self.mode & EXT4_MODE_TYPE_MASK) == EXT4_MODE_DIR;
    }
    fn isRegular(self: Ext4Inode) bool {
        return (self.mode & EXT4_MODE_TYPE_MASK) == EXT4_MODE_REG;
    }
    fn isSymlink(self: Ext4Inode) bool {
        return (self.mode & EXT4_MODE_TYPE_MASK) == EXT4_MODE_LNK;
    }
};

const Ext4Volume = struct {
    io: std.Io,
    file: std.Io.File,
    part_offset_bytes: u64,
    part_size_bytes: u64,
    block_size_bytes: u32,
    inodes_count: u32,
    blocks_count: u64,
    inodes_per_group: u32,
    blocks_per_group: u32,
    num_groups: u32,
    inode_size_bytes: u16,
    desc_size_bytes: u16,
    bgdt_offset_bytes: u64,
    is_64bit: bool,
    has_meta_bg: bool,
    first_meta_bg: u32,
    uuid: [16]u8,

    fn open(
        io: std.Io,
        file: std.Io.File,
        part_offset_bytes: u64,
        part_size_bytes: u64,
    ) Error!?Ext4Volume {
        if (part_size_bytes < 2048) return null;
        var sb: [1024]u8 = @splat(0);
        if (try file.readPositionalAll(io, &sb, part_offset_bytes + 1024) != sb.len) return null;
        if (readLe(u16, sb[56..58]) != EXT4_SUPER_MAGIC) return null;

        const inodes_count = readLe(u32, sb[0..4]);
        const blocks_lo = readLe(u32, sb[4..8]);
        const log_block_size = readLe(u32, sb[24..28]);
        const blocks_per_group = readLe(u32, sb[32..36]);
        const inodes_per_group = readLe(u32, sb[40..44]);
        const rev_level = readLe(u32, sb[76..80]);
        const raw_inode_size = readLe(u16, sb[88..90]);
        const incompat = readLe(u32, sb[96..100]);
        const raw_desc_size = readLe(u16, sb[254..256]);
        const first_meta_bg = readLe(u32, sb[260..264]);
        const blocks_hi = readLe(u32, sb[336..340]);

        if (log_block_size > 6) return null;
        if ((incompat & (EXT4_INCOMPAT_COMPRESSION | EXT4_INCOMPAT_ENCRYPT)) != 0) return null;
        if (inodes_count == 0 or inodes_per_group == 0 or blocks_per_group == 0) return null;

        const block_size_bytes: u32 = @as(u32, 1024) << @intCast(log_block_size);
        const inode_size_bytes: u16 = if (rev_level == 0) 128 else raw_inode_size;
        if (inode_size_bytes < 128 or inode_size_bytes > block_size_bytes) return null;

        const is_64bit = (incompat & EXT4_INCOMPAT_64BIT) != 0;
        const desc_size_bytes: u16 = if (is_64bit and raw_desc_size >= 64) raw_desc_size else 32;
        if (desc_size_bytes > 1024) return null;

        const blocks_count: u64 = @as(u64, blocks_lo) |
            (if (is_64bit) (@as(u64, blocks_hi) << 32) else 0);
        if (blocks_count == 0) return null;

        const num_groups_u64 = (blocks_count + blocks_per_group - 1) / blocks_per_group;
        if (num_groups_u64 == 0 or num_groups_u64 > std.math.maxInt(u32)) return null;

        return .{
            .io = io,
            .file = file,
            .part_offset_bytes = part_offset_bytes,
            .part_size_bytes = part_size_bytes,
            .block_size_bytes = block_size_bytes,
            .inodes_count = inodes_count,
            .blocks_count = blocks_count,
            .inodes_per_group = inodes_per_group,
            .blocks_per_group = blocks_per_group,
            .num_groups = @intCast(num_groups_u64),
            .inode_size_bytes = inode_size_bytes,
            .desc_size_bytes = desc_size_bytes,
            .bgdt_offset_bytes = if (block_size_bytes == 1024) 2048 else block_size_bytes,
            .is_64bit = is_64bit,
            .has_meta_bg = (incompat & EXT4_INCOMPAT_META_BG) != 0,
            .first_meta_bg = first_meta_bg,
            .uuid = sb[104..120].*,
        };
    }

    fn readPartBytes(self: *const Ext4Volume, rel_offset: u64, dst: []u8) Error!void {
        const end = std.math.add(u64, rel_offset, dst.len) catch return error.UnsupportedLayout;
        if (end > self.part_size_bytes) return error.UnsupportedLayout;
        const abs_off = std.math.add(u64, self.part_offset_bytes, rel_offset) catch
            return error.UnsupportedLayout;
        if (try self.file.readPositionalAll(self.io, dst, abs_off) != dst.len) {
            return error.UnsupportedLayout;
        }
    }

    fn readBlock(self: *const Ext4Volume, block_idx: u64, dst: []u8) Error!void {
        if (block_idx >= self.blocks_count) return error.UnsupportedLayout;
        const off = std.math.mul(u64, block_idx, self.block_size_bytes) catch
            return error.UnsupportedLayout;
        return self.readPartBytes(off, dst[0..self.block_size_bytes]);
    }

    fn readInode(self: *const Ext4Volume, ino: u32) Error!Ext4Inode {
        if (ino == 0 or ino > self.inodes_count) return error.UnsupportedLayout;
        const group = (ino - 1) / self.inodes_per_group;
        const index = (ino - 1) % self.inodes_per_group;
        if (group >= self.num_groups) return error.UnsupportedLayout;
        if (self.has_meta_bg and group >= self.first_meta_bg) return error.UnsupportedLayout;

        const gd_off = std.math.add(
            u64,
            self.bgdt_offset_bytes,
            @as(u64, group) * @as(u64, self.desc_size_bytes),
        ) catch return error.UnsupportedLayout;
        var gd: [64]u8 = @splat(0);
        const gd_len: usize = @min(gd.len, self.desc_size_bytes);
        try self.readPartBytes(gd_off, gd[0..gd_len]);

        var itab_block: u64 = readLe(u32, gd[8..12]);
        if (self.is_64bit and self.desc_size_bytes >= 64) {
            itab_block |= @as(u64, readLe(u32, gd[40..44])) << 32;
        }
        const itab_off = std.math.mul(u64, itab_block, self.block_size_bytes) catch
            return error.UnsupportedLayout;
        const inode_off = std.math.add(
            u64,
            itab_off,
            @as(u64, index) * @as(u64, self.inode_size_bytes),
        ) catch return error.UnsupportedLayout;

        var raw: [128]u8 = @splat(0);
        try self.readPartBytes(inode_off, &raw);
        const mode = readLe(u16, raw[0..2]);
        const size_lo = readLe(u32, raw[4..8]);
        const blocks_lo = readLe(u32, raw[28..32]);
        const flags = readLe(u32, raw[32..36]);
        const file_acl_lo = readLe(u32, raw[104..108]);
        const size_hi = readLe(u32, raw[108..112]);

        const is_reg = (mode & EXT4_MODE_TYPE_MASK) == EXT4_MODE_REG;
        const size_bytes: u64 = @as(u64, size_lo) | (if (is_reg) (@as(u64, size_hi) << 32) else 0);
        return .{
            .mode = mode,
            .size_bytes = size_bytes,
            .flags = flags,
            .blocks_lo = blocks_lo,
            .file_acl_lo = file_acl_lo,
            .block_area = raw[40..100].*,
        };
    }

    fn readInodeData(
        self: *const Ext4Volume,
        alloc: Allocator,
        inode: Ext4Inode,
        max_bytes: usize,
    ) Error![]u8 {
        if ((inode.flags & EXT4_INLINE_DATA_FL) != 0) return error.UnsupportedLayout;
        if (inode.size_bytes > max_bytes) return error.FileTooLarge;
        const size: usize = @intCast(inode.size_bytes);

        // Fast inline symlink stored directly in i_block[0..60].
        if (inode.isSymlink() and size <= 60 and (inode.flags & EXT4_EXTENTS_FL) == 0) {
            const xattr_sectors: u32 = self.block_size_bytes / 512;
            const is_fast = inode.blocks_lo == 0 or
                (inode.file_acl_lo != 0 and inode.blocks_lo == xattr_sectors);
            if (is_fast) {
                return alloc.dupe(u8, inode.block_area[0..size]);
            }
        }

        const out = try alloc.alloc(u8, size);
        errdefer alloc.free(out);
        @memset(out, 0);
        if (size == 0) return out;

        if ((inode.flags & EXT4_EXTENTS_FL) != 0) {
            try self.readExtentsIterative(alloc, &inode.block_area, out);
        } else {
            try self.readIndirectBlocks(alloc, &inode.block_area, out);
        }
        return out;
    }

    fn readExtentsIterative(
        self: *const Ext4Volume,
        alloc: Allocator,
        root_node: *const [60]u8,
        out: []u8,
    ) Error!void {
        const bs: usize = self.block_size_bytes;
        const blk_buf = try alloc.alloc(u8, bs);
        defer alloc.free(blk_buf);

        const StackEntry = struct {
            buf: []u8,
            entries: u16,
            depth: u16,
            idx: u16,
            owned: bool,
        };
        var stack: [EXT4_EXTENT_DEPTH_MAX + 1]StackEntry = undefined;
        var sp: usize = 0;
        defer {
            for (stack[0..sp]) |item| {
                if (item.owned) alloc.free(item.buf);
            }
        }

        const root_hdr = try parseExtentHeader(root_node, root_node.len);
        stack[sp] = .{
            .buf = @constCast(root_node[0..]),
            .entries = root_hdr.entries,
            .depth = root_hdr.depth,
            .idx = 0,
            .owned = false,
        };
        sp += 1;

        var visited_nodes: usize = 0;
        while (sp > 0) {
            var top = &stack[sp - 1];
            if (top.idx >= top.entries) {
                if (top.owned) alloc.free(top.buf);
                sp -= 1;
                continue;
            }
            const entry_off = 12 + @as(usize, top.idx) * 12;
            top.idx += 1;
            if (entry_off + 12 > top.buf.len) return error.UnsupportedLayout;
            const ent = top.buf[entry_off..][0..12];

            if (top.depth == 0) {
                try self.copyLeafExtent(ent, blk_buf, out);
            } else {
                visited_nodes += 1;
                if (visited_nodes > MAX_EXTENT_NODES or sp >= stack.len) {
                    return error.UnsupportedLayout;
                }
                const child_blk: u64 = @as(u64, readLe(u32, ent[4..8])) |
                    (@as(u64, readLe(u16, ent[8..10])) << 32);
                const child_buf = try alloc.alloc(u8, bs);
                errdefer alloc.free(child_buf);
                try self.readBlock(child_blk, child_buf);
                const chdr = try parseExtentHeader(child_buf, bs);
                if (chdr.depth >= top.depth) return error.UnsupportedLayout;
                stack[sp] = .{
                    .buf = child_buf,
                    .entries = chdr.entries,
                    .depth = chdr.depth,
                    .idx = 0,
                    .owned = true,
                };
                sp += 1;
            }
        }
    }

    fn copyLeafExtent(
        self: *const Ext4Volume,
        ent: *const [12]u8,
        blk_buf: []u8,
        out: []u8,
    ) Error!void {
        const ee_block = readLe(u32, ent[0..4]);
        const ee_len_raw = readLe(u16, ent[4..6]);
        if (ee_len_raw == 0 or ee_len_raw > 32768) return; // Unwritten or empty -> zeros.
        const ee_start: u64 = @as(u64, readLe(u32, ent[8..12])) |
            (@as(u64, readLe(u16, ent[6..8])) << 32);
        const bs: usize = self.block_size_bytes;

        for (0..ee_len_raw) |b| {
            const logical_off = std.math.mul(u64, @as(u64, ee_block) + b, bs) catch break;
            if (logical_off >= out.len) break;
            try self.readBlock(ee_start + b, blk_buf);
            const lo: usize = @intCast(logical_off);
            const take = @min(bs, out.len - lo);
            @memcpy(out[lo..][0..take], blk_buf[0..take]);
        }
    }

    fn readIndirectBlocks(
        self: *const Ext4Volume,
        alloc: Allocator,
        block_area: *const [60]u8,
        out: []u8,
    ) Error!void {
        const bs: usize = self.block_size_bytes;
        const ptrs_per_blk: usize = bs / 4;
        const total_blocks = (out.len + bs - 1) / bs;

        const data_buf = try alloc.alloc(u8, bs);
        defer alloc.free(data_buf);
        const ind1 = try alloc.alloc(u8, bs);
        defer alloc.free(ind1);
        const ind2 = try alloc.alloc(u8, bs);
        defer alloc.free(ind2);
        const ind3 = try alloc.alloc(u8, bs);
        defer alloc.free(ind3);

        var loaded_ind1: ?u32 = null;
        var loaded_ind2: ?u32 = null;
        var loaded_ind3: ?u32 = null;

        for (0..total_blocks) |lblk| {
            const pblk = try self.resolveIndirectBlockNum(
                block_area,
                lblk,
                ptrs_per_blk,
                ind1,
                ind2,
                ind3,
                &loaded_ind1,
                &loaded_ind2,
                &loaded_ind3,
            );
            if (pblk == 0) continue;
            try self.readBlock(pblk, data_buf);
            const lo = lblk * bs;
            const take = @min(bs, out.len - lo);
            @memcpy(out[lo..][0..take], data_buf[0..take]);
        }
    }

    fn resolveIndirectBlockNum(
        self: *const Ext4Volume,
        block_area: *const [60]u8,
        lblk: usize,
        ppb: usize,
        ind1: []u8,
        ind2: []u8,
        ind3: []u8,
        loaded1: *?u32,
        loaded2: *?u32,
        loaded3: *?u32,
    ) Error!u32 {
        if (lblk < 12) return readLe(u32, block_area[lblk * 4 ..][0..4]);
        var rem = lblk - 12;

        if (rem < ppb) {
            const b1 = readLe(u32, block_area[48..52]);
            if (b1 == 0) return 0;
            try self.loadCachedBlock(b1, ind1, loaded1);
            return readLe(u32, ind1[rem * 4 ..][0..4]);
        }
        rem -= ppb;

        const sq = std.math.mul(usize, ppb, ppb) catch return error.UnsupportedLayout;
        if (rem < sq) {
            const b2 = readLe(u32, block_area[52..56]);
            if (b2 == 0) return 0;
            try self.loadCachedBlock(b2, ind2, loaded2);
            const b1 = readLe(u32, ind2[(rem / ppb) * 4 ..][0..4]);
            if (b1 == 0) return 0;
            try self.loadCachedBlock(b1, ind1, loaded1);
            return readLe(u32, ind1[(rem % ppb) * 4 ..][0..4]);
        }
        rem -= sq;

        const b3 = readLe(u32, block_area[56..60]);
        if (b3 == 0) return 0;
        try self.loadCachedBlock(b3, ind3, loaded3);
        const idx2 = rem / sq;
        if (idx2 >= ppb) return error.UnsupportedLayout;
        const b2 = readLe(u32, ind3[idx2 * 4 ..][0..4]);
        if (b2 == 0) return 0;
        try self.loadCachedBlock(b2, ind2, loaded2);
        const rem2 = rem % sq;
        const b1 = readLe(u32, ind2[(rem2 / ppb) * 4 ..][0..4]);
        if (b1 == 0) return 0;
        try self.loadCachedBlock(b1, ind1, loaded1);
        return readLe(u32, ind1[(rem2 % ppb) * 4 ..][0..4]);
    }

    fn loadCachedBlock(self: *const Ext4Volume, blk: u32, buf: []u8, cur: *?u32) Error!void {
        if (cur.* != null and cur.*.? == blk) return;
        try self.readBlock(blk, buf);
        cur.* = blk;
    }

    fn readRegularFile(
        self: *const Ext4Volume,
        alloc: Allocator,
        ino: u32,
        max_bytes: usize,
    ) Error![]u8 {
        const inode = try self.readInode(ino);
        if (!inode.isRegular()) return error.UnsupportedLayout;
        return self.readInodeData(alloc, inode, max_bytes);
    }

    fn listDir(self: *const Ext4Volume, alloc: Allocator, dir_ino: u32) Error![]Ext4DirEntry {
        const inode = try self.readInode(dir_ino);
        if (!inode.isDir()) return error.UnsupportedLayout;
        const data = try self.readInodeData(alloc, inode, MAX_DIR_BYTES);
        defer alloc.free(data);

        var out: std.ArrayList(Ext4DirEntry) = .empty;
        errdefer {
            for (out.items) |e| alloc.free(e.name);
            out.deinit(alloc);
        }

        var pos: usize = 0;
        while (pos + 8 <= data.len and out.items.len < MAX_DIR_ENTRIES) {
            const e_ino = readLe(u32, data[pos..][0..4]);
            const rec_len = readLe(u16, data[pos + 4 ..][0..2]);
            const name_len = data[pos + 6];
            const ftype = data[pos + 7];
            if (rec_len < 8 or (rec_len & 3) != 0 or pos + rec_len > data.len) break;
            if (e_ino != 0 and 8 + @as(usize, name_len) <= rec_len) {
                const ename = data[pos + 8 ..][0..name_len];
                if (!std.mem.eql(u8, ename, ".") and !std.mem.eql(u8, ename, "..")) {
                    try out.append(alloc, .{
                        .name = try alloc.dupe(u8, ename),
                        .inode = e_ino,
                        .file_type = ftype,
                    });
                }
            }
            pos += rec_len;
        }
        return out.toOwnedSlice(alloc);
    }

    fn lookupChild(
        self: *const Ext4Volume,
        alloc: Allocator,
        dir_ino: u32,
        name: []const u8,
    ) Error!?u32 {
        const entries = try self.listDir(alloc, dir_ino);
        defer freeDirEntries(alloc, entries);
        for (entries) |e| {
            if (std.mem.eql(u8, e.name, name)) return e.inode;
        }
        return null;
    }

    fn resolvePath(self: *const Ext4Volume, alloc: Allocator, path: []const u8) Error!?u32 {
        const resolved = (try self.resolvePathDetail(alloc, path)) orelse return null;
        alloc.free(resolved.final_path);
        return resolved.inode;
    }

    fn resolveBasename(self: *const Ext4Volume, alloc: Allocator, path: []const u8) Error!?[]u8 {
        const resolved = (try self.resolvePathDetail(alloc, path)) orelse return null;
        defer alloc.free(resolved.final_path);
        return try alloc.dupe(u8, std.fs.path.basename(resolved.final_path));
    }

    fn resolvePathDetail(
        self: *const Ext4Volume,
        alloc: Allocator,
        start_path: []const u8,
    ) Error!?struct { inode: u32, final_path: []u8 } {
        var cur_path = try alloc.dupe(u8, start_path);
        defer alloc.free(cur_path);

        var hops: usize = 0;
        while (hops <= MAX_SYMLINK_HOPS) : (hops += 1) {
            var components: std.ArrayList([]const u8) = .empty;
            defer components.deinit(alloc);
            try normalizePathComponents(alloc, cur_path, &components);

            var cur_ino: u32 = EXT4_ROOT_INO;
            var redirected: ?[]u8 = null;
            for (components.items, 0..) |seg, idx| {
                const next_ino = (try self.lookupChild(alloc, cur_ino, seg)) orelse return null;
                const inode = try self.readInode(next_ino);
                if (inode.isSymlink()) {
                    const target = try self.readInodeData(alloc, inode, 4096);
                    defer alloc.free(target);
                    redirected = try spliceSymlinkPath(
                        alloc,
                        components.items[0..idx],
                        target,
                        components.items[idx + 1 ..],
                    );
                    break;
                }
                cur_ino = next_ino;
            }

            if (redirected) |new_path| {
                alloc.free(cur_path);
                cur_path = new_path;
                continue;
            }
            const out_path = try joinComponentsPath(alloc, components.items);
            return .{ .inode = cur_ino, .final_path = out_path };
        }
        return null;
    }
};

fn parseExtentHeader(node: []const u8, max_len: usize) Error!struct { entries: u16, depth: u16 } {
    if (node.len < 12) return error.UnsupportedLayout;
    const magic = readLe(u16, node[0..2]);
    const entries = readLe(u16, node[2..4]);
    const max_entries = readLe(u16, node[4..6]);
    const depth = readLe(u16, node[6..8]);
    if (magic != EXT4_EXTENT_MAGIC or depth > EXT4_EXTENT_DEPTH_MAX or entries > max_entries) {
        return error.UnsupportedLayout;
    }
    if (12 + @as(usize, entries) * 12 > max_len) return error.UnsupportedLayout;
    return .{ .entries = entries, .depth = depth };
}

fn resolveBootRelativeExt4(alloc: Allocator, vol: *Ext4Volume, rel_path: []const u8) Error!?u32 {
    if (vol.resolvePath(alloc, rel_path) catch null) |ino| return ino;
    const stripped = std.mem.trimStart(u8, rel_path, "/");
    const with_boot = try std.fmt.allocPrint(alloc, "/boot/{s}", .{stripped});
    defer alloc.free(with_boot);
    return vol.resolvePath(alloc, with_boot) catch null;
}

// ============================================================================
// Read-Only FAT12 / FAT16 / FAT32 Volume Reader
// ============================================================================

const FatKind = enum { fat12, fat16, fat32 };

const FatEntry = struct {
    name: []u8,
    first_cluster: u32,
    size_bytes: u32,
    is_dir: bool,
};

const FatVolume = struct {
    io: std.Io,
    file: std.Io.File,
    part_offset_bytes: u64,
    part_size_bytes: u64,
    kind: FatKind,
    bytes_per_sector: u32,
    sectors_per_cluster: u32,
    cluster_size_bytes: u32,
    fat_offset_bytes: u64,
    fat_size_bytes: u64,
    root_dir_offset_bytes: u64,
    root_dir_size_bytes: u32,
    data_offset_bytes: u64,
    root_cluster: u32,
    cluster_count: u32,

    fn open(
        io: std.Io,
        file: std.Io.File,
        part_offset_bytes: u64,
        part_size_bytes: u64,
    ) Error!?FatVolume {
        if (part_size_bytes < 512) return null;
        var bpb: [512]u8 = @splat(0);
        if (try file.readPositionalAll(io, &bpb, part_offset_bytes) != 512) return null;
        if (bpb[510] != 0x55 or bpb[511] != 0xAA) return null;

        const bps = readLe(u16, bpb[11..13]);
        const spc = bpb[13];
        const reserved = readLe(u16, bpb[14..16]);
        const num_fats = bpb[16];
        const root_entries = readLe(u16, bpb[17..19]);
        const tot16 = readLe(u16, bpb[19..21]);
        const fatsz16 = readLe(u16, bpb[22..24]);
        const tot32 = readLe(u32, bpb[32..36]);
        const fatsz32 = readLe(u32, bpb[36..40]);
        const root_cluster = readLe(u32, bpb[44..48]);

        if (bps != 512 and bps != 1024 and bps != 2048 and bps != 4096) return null;
        if (spc == 0 or (spc & (spc - 1)) != 0 or spc > 128) return null;
        if (reserved == 0 or num_fats == 0 or num_fats > 4) return null;

        const total_sectors: u64 = if (tot16 != 0) tot16 else tot32;
        const fat_sectors: u64 = if (fatsz16 != 0) fatsz16 else fatsz32;
        if (total_sectors == 0 or fat_sectors == 0) return null;

        const root_dir_sectors: u64 = ((@as(u64, root_entries) * 32) + (bps - 1)) / bps;
        const first_data_sector = @as(u64, reserved) + @as(u64, num_fats) * fat_sectors +
            root_dir_sectors;
        if (first_data_sector >= total_sectors) return null;
        const data_sectors = total_sectors - first_data_sector;
        const cluster_count_u64 = data_sectors / spc;
        if (cluster_count_u64 == 0 or cluster_count_u64 > 0x0FFF_FFF0) return null;

        const kind: FatKind = if (cluster_count_u64 < 4085)
            .fat12
        else if (cluster_count_u64 < 65525)
            .fat16
        else
            .fat32;
        if (kind == .fat32 and root_cluster < 2) return null;

        const total_bytes = std.math.mul(u64, total_sectors, bps) catch return null;
        if (total_bytes > part_size_bytes) return null;

        return .{
            .io = io,
            .file = file,
            .part_offset_bytes = part_offset_bytes,
            .part_size_bytes = part_size_bytes,
            .kind = kind,
            .bytes_per_sector = bps,
            .sectors_per_cluster = spc,
            .cluster_size_bytes = @as(u32, bps) * @as(u32, spc),
            .fat_offset_bytes = @as(u64, reserved) * @as(u64, bps),
            .fat_size_bytes = fat_sectors * @as(u64, bps),
            .root_dir_offset_bytes = (@as(u64, reserved) + @as(u64, num_fats) * fat_sectors) *
                @as(u64, bps),
            .root_dir_size_bytes = @intCast(root_dir_sectors * @as(u64, bps)),
            .data_offset_bytes = first_data_sector * @as(u64, bps),
            .root_cluster = root_cluster,
            .cluster_count = @intCast(cluster_count_u64),
        };
    }

    fn readPartBytes(self: *const FatVolume, rel_offset: u64, dst: []u8) Error!void {
        const end = std.math.add(u64, rel_offset, dst.len) catch return error.UnsupportedLayout;
        if (end > self.part_size_bytes) return error.UnsupportedLayout;
        const abs = std.math.add(u64, self.part_offset_bytes, rel_offset) catch
            return error.UnsupportedLayout;
        if (try self.file.readPositionalAll(self.io, dst, abs) != dst.len) {
            return error.UnsupportedLayout;
        }
    }

    fn nextCluster(self: *const FatVolume, cluster: u32) Error!?u32 {
        if (cluster < 2 or cluster >= self.cluster_count + 2) return null;
        switch (self.kind) {
            .fat12 => {
                const byte_off: u64 = (@as(u64, cluster) * 3) / 2;
                if (byte_off + 2 > self.fat_size_bytes) return null;
                var pair: [2]u8 = undefined;
                try self.readPartBytes(self.fat_offset_bytes + byte_off, &pair);
                const raw = readLe(u16, &pair);
                const val: u32 = if ((cluster & 1) == 0) (raw & 0x0FFF) else (raw >> 4);
                return if (val >= 0x0FF8 or val < 2) null else val;
            },
            .fat16 => {
                const byte_off: u64 = @as(u64, cluster) * 2;
                if (byte_off + 2 > self.fat_size_bytes) return null;
                var pair: [2]u8 = undefined;
                try self.readPartBytes(self.fat_offset_bytes + byte_off, &pair);
                const val: u32 = readLe(u16, &pair);
                return if (val >= 0xFFF8 or val < 2) null else val;
            },
            .fat32 => {
                const byte_off: u64 = @as(u64, cluster) * 4;
                if (byte_off + 4 > self.fat_size_bytes) return null;
                var quad: [4]u8 = undefined;
                try self.readPartBytes(self.fat_offset_bytes + byte_off, &quad);
                const val: u32 = readLe(u32, &quad) & 0x0FFF_FFFF;
                return if (val >= 0x0FFF_FFF8 or val < 2) null else val;
            },
        }
    }

    fn readClusterChain(
        self: *const FatVolume,
        alloc: Allocator,
        start_cluster: u32,
        expected_len: ?usize,
        max_bytes: usize,
    ) Error![]u8 {
        if (expected_len) |len| {
            if (len > max_bytes) return error.FileTooLarge;
            if (len == 0) return alloc.alloc(u8, 0);
        }
        const csz: usize = self.cluster_size_bytes;
        const limit = if (expected_len) |len| len else max_bytes;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);

        const cbuf = try alloc.alloc(u8, csz);
        defer alloc.free(cbuf);

        var cur: ?u32 = start_cluster;
        var steps: usize = 0;
        const max_steps = @min(MAX_FAT_CLUSTERS_WALK, (limit + csz - 1) / csz + 1);
        while (cur) |c| {
            if (c < 2 or c >= self.cluster_count + 2) break;
            steps += 1;
            if (steps > max_steps) return error.UnsupportedLayout;

            const off = self.data_offset_bytes + @as(u64, c - 2) * @as(u64, csz);
            try self.readPartBytes(off, cbuf);
            const remaining = limit - out.items.len;
            const take = @min(csz, remaining);
            try out.appendSlice(alloc, cbuf[0..take]);
            if (out.items.len >= limit) break;
            cur = try self.nextCluster(c);
        }
        return out.toOwnedSlice(alloc);
    }

    fn readDirBytes(self: *const FatVolume, alloc: Allocator, cluster: ?u32) Error![]u8 {
        if (cluster == null and self.kind != .fat32) {
            if (self.root_dir_size_bytes > MAX_DIR_BYTES) return error.FileTooLarge;
            const out = try alloc.alloc(u8, self.root_dir_size_bytes);
            errdefer alloc.free(out);
            try self.readPartBytes(self.root_dir_offset_bytes, out);
            return out;
        }
        const start = cluster orelse self.root_cluster;
        return self.readClusterChain(alloc, start, null, MAX_DIR_BYTES);
    }

    fn parseDirEntries(alloc: Allocator, raw: []const u8) Error![]FatEntry {
        var entries: std.ArrayList(FatEntry) = .empty;
        errdefer {
            for (entries.items) |e| alloc.free(e.name);
            entries.deinit(alloc);
        }

        var lfn_buf: [260]u8 = @splat(0);
        var has_lfn = false;

        var pos: usize = 0;
        while (pos + 32 <= raw.len and entries.items.len < MAX_DIR_ENTRIES) : (pos += 32) {
            const rec = raw[pos..][0..32];
            if (rec[0] == 0x00) break;
            if (rec[0] == 0xE5) {
                has_lfn = false;
                continue;
            }
            const attr = rec[11];
            if (attr == 0x0F) {
                applyFatLfnSegment(rec, &lfn_buf);
                has_lfn = true;
                continue;
            }
            if ((attr & 0x08) != 0) { // Volume label.
                has_lfn = false;
                continue;
            }

            const name_slice = if (has_lfn) blk: {
                const n = std.mem.indexOfScalar(u8, &lfn_buf, 0) orelse lfn_buf.len;
                break :blk try alloc.dupe(u8, lfn_buf[0..n]);
            } else try formatFatShortName(alloc, rec[0..11]);
            has_lfn = false;
            @memset(&lfn_buf, 0);

            if (std.mem.eql(u8, name_slice, ".") or std.mem.eql(u8, name_slice, "..")) {
                alloc.free(name_slice);
                continue;
            }
            const clus_hi: u32 = readLe(u16, rec[20..22]);
            const clus_lo: u32 = readLe(u16, rec[26..28]);
            const first_cluster = (clus_hi << 16) | clus_lo;
            const size_bytes = readLe(u32, rec[28..32]);
            try entries.append(alloc, .{
                .name = name_slice,
                .first_cluster = first_cluster,
                .size_bytes = size_bytes,
                .is_dir = (attr & 0x10) != 0,
            });
        }
        return entries.toOwnedSlice(alloc);
    }

    fn resolveEntry(self: *const FatVolume, alloc: Allocator, path: []const u8) Error!?FatEntry {
        var cur_cluster: ?u32 = null;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        var last_found: ?FatEntry = null;
        errdefer if (last_found) |e| alloc.free(e.name);

        while (it.next()) |seg| {
            if (last_found) |e| {
                alloc.free(e.name);
                last_found = null;
            }
            const raw = try self.readDirBytes(alloc, cur_cluster);
            defer alloc.free(raw);
            const entries = try parseDirEntries(alloc, raw);
            defer freeFatEntries(alloc, entries);

            var matched: ?FatEntry = null;
            for (entries) |e| {
                if (std.ascii.eqlIgnoreCase(e.name, seg)) {
                    matched = .{
                        .name = try alloc.dupe(u8, e.name),
                        .first_cluster = e.first_cluster,
                        .size_bytes = e.size_bytes,
                        .is_dir = e.is_dir,
                    };
                    break;
                }
            }
            const found = matched orelse return null;
            last_found = found;
            if (found.is_dir) {
                cur_cluster = found.first_cluster;
            } else if (it.peek() != null) {
                alloc.free(found.name);
                return null;
            }
        }
        return last_found;
    }

    fn listDir(self: *const FatVolume, alloc: Allocator, path: []const u8) Error![]FatEntry {
        const trimmed = std.mem.trim(u8, path, "/");
        if (trimmed.len == 0) {
            const raw = try self.readDirBytes(alloc, null);
            defer alloc.free(raw);
            return parseDirEntries(alloc, raw);
        }
        const entry = (try self.resolveEntry(alloc, path)) orelse return error.UnsupportedLayout;
        defer alloc.free(entry.name);
        if (!entry.is_dir) return error.UnsupportedLayout;
        const raw = try self.readDirBytes(alloc, entry.first_cluster);
        defer alloc.free(raw);
        return parseDirEntries(alloc, raw);
    }

    fn readFilePath(
        self: *const FatVolume,
        alloc: Allocator,
        path: []const u8,
        max_bytes: usize,
    ) Error!?[]u8 {
        const entry = (try self.resolveEntry(alloc, path)) orelse return null;
        defer alloc.free(entry.name);
        if (entry.is_dir) return null;
        return try self.readClusterChain(alloc, entry.first_cluster, entry.size_bytes, max_bytes);
    }
};

fn applyFatLfnSegment(rec: *const [32]u8, lfn_buf: *[260]u8) void {
    const seq = rec[0] & 0x1F;
    if (seq == 0 or seq > 20) return;
    const base_idx: usize = @as(usize, seq - 1) * 13;
    const offsets = [_]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
    for (offsets, 0..) |off, i| {
        if (base_idx + i >= lfn_buf.len) break;
        const code = readLe(u16, rec[off..][0..2]);
        if (code == 0x0000 or code == 0xFFFF) {
            lfn_buf[base_idx + i] = 0;
            break;
        }
        lfn_buf[base_idx + i] = if (code < 0x80) @intCast(code) else '?';
    }
}

fn formatFatShortName(alloc: Allocator, raw: *const [11]u8) Allocator.Error![]u8 {
    const stem = std.mem.trimEnd(u8, raw[0..8], " ");
    const ext = std.mem.trimEnd(u8, raw[8..11], " ");
    if (ext.len == 0) return alloc.dupe(u8, stem);
    return std.fmt.allocPrint(alloc, "{s}.{s}", .{ stem, ext });
}

// ============================================================================
// Candidate Selection Heuristics
// ============================================================================

fn selectBestBlsFilename(entries: []const Ext4DirEntry) ?[]const u8 {
    var best: ?[]const u8 = null;
    for (entries) |e| {
        if (!std.mem.endsWith(u8, e.name, ".conf")) continue;
        if (std.mem.indexOf(u8, e.name, "rescue") != null) continue;
        if (best == null or compareVersionOrder(e.name, best.?) == .gt) {
            best = e.name;
        }
    }
    return best;
}

fn selectBestFatBlsFilename(entries: []const FatEntry) ?[]const u8 {
    var best: ?[]const u8 = null;
    for (entries) |e| {
        if (e.is_dir or !std.ascii.endsWithIgnoreCase(e.name, ".conf")) continue;
        if (std.mem.indexOf(u8, e.name, "rescue") != null) continue;
        if (best == null or compareVersionOrder(e.name, best.?) == .gt) {
            best = e.name;
        }
    }
    return best;
}

fn selectBestKernelName(entries: []const Ext4DirEntry) ?[]const u8 {
    const exact = [_][]const u8{ "vmlinuz", "Image", "vmlinuz-virt", "vmlinuz-lts" };
    for (exact) |target| {
        for (entries) |e| {
            if (std.mem.eql(u8, e.name, target)) return e.name;
        }
    }
    var best: ?[]const u8 = null;
    for (entries) |e| {
        if (!isKernelFilename(e.name)) continue;
        if (best == null or compareVersionOrder(e.name, best.?) == .gt) best = e.name;
    }
    return best;
}

fn selectBestFatKernelName(entries: []const FatEntry) ?[]const u8 {
    const exact = [_][]const u8{ "vmlinuz", "Image", "vmlinuz-virt", "vmlinuz-lts" };
    for (exact) |target| {
        for (entries) |e| {
            if (!e.is_dir and std.ascii.eqlIgnoreCase(e.name, target)) return e.name;
        }
    }
    var best: ?[]const u8 = null;
    for (entries) |e| {
        if (e.is_dir or !isKernelFilename(e.name)) continue;
        if (best == null or compareVersionOrder(e.name, best.?) == .gt) best = e.name;
    }
    return best;
}

fn isKernelFilename(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return false;
    if (std.mem.indexOf(u8, name, "rescue") != null) return false;
    if (std.mem.endsWith(u8, name, ".old") or std.mem.endsWith(u8, name, ".hmac")) return false;
    return std.mem.startsWith(u8, name, "vmlinuz") or
        std.mem.eql(u8, name, "Image") or
        std.mem.startsWith(u8, name, "Image-");
}

fn selectMatchingInitrdName(entries: []const Ext4DirEntry, kernel_name: []const u8) ?[]const u8 {
    if (kernelVersionSuffix(kernel_name)) |suffix| {
        for (entries) |e| {
            if (initrdMatchesSuffix(e.name, suffix)) return e.name;
        }
    }
    const exact = [_][]const u8{ "initrd.img", "initramfs-virt", "initramfs-lts", "initrd" };
    for (exact) |target| {
        for (entries) |e| {
            if (std.mem.eql(u8, e.name, target)) return e.name;
        }
    }
    var best: ?[]const u8 = null;
    for (entries) |e| {
        if (!isInitrdFilename(e.name)) continue;
        if (best == null or compareVersionOrder(e.name, best.?) == .gt) best = e.name;
    }
    return best;
}

fn selectMatchingFatInitrdName(entries: []const FatEntry, kernel_name: []const u8) ?[]const u8 {
    if (kernelVersionSuffix(kernel_name)) |suffix| {
        for (entries) |e| {
            if (!e.is_dir and initrdMatchesSuffix(e.name, suffix)) return e.name;
        }
    }
    const exact = [_][]const u8{ "initrd.img", "initramfs-virt", "initramfs-lts", "initrd" };
    for (exact) |target| {
        for (entries) |e| {
            if (!e.is_dir and std.ascii.eqlIgnoreCase(e.name, target)) return e.name;
        }
    }
    var best: ?[]const u8 = null;
    for (entries) |e| {
        if (e.is_dir or !isInitrdFilename(e.name)) continue;
        if (best == null or compareVersionOrder(e.name, best.?) == .gt) best = e.name;
    }
    return best;
}

fn kernelVersionSuffix(name: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, name, "vmlinuz-")) return name["vmlinuz-".len..];
    if (std.mem.startsWith(u8, name, "Image-")) return name["Image-".len..];
    return null;
}

fn initrdMatchesSuffix(name: []const u8, suffix: []const u8) bool {
    if (!isInitrdFilename(name)) return false;
    const prefixes = [_][]const u8{ "initrd.img-", "initramfs-", "initrd-" };
    for (prefixes) |pref| {
        if (!std.mem.startsWith(u8, name, pref)) continue;
        const rest = name[pref.len..];
        if (std.mem.eql(u8, rest, suffix)) return true;
        if (std.mem.startsWith(u8, rest, suffix) and
            std.mem.eql(u8, rest[suffix.len..], ".img"))
        {
            return true;
        }
    }
    return false;
}

fn isInitrdFilename(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return false;
    if (std.mem.indexOf(u8, name, "rescue") != null) return false;
    if (std.mem.endsWith(u8, name, ".old")) return false;
    return std.mem.startsWith(u8, name, "initrd") or std.mem.startsWith(u8, name, "initramfs");
}

/// Natural numeric-aware version comparison (`6.14` > `6.8`).
fn compareVersionOrder(a: []const u8, b: []const u8) std.math.Order {
    var ia: usize = 0;
    var ib: usize = 0;
    while (ia < a.len and ib < b.len) {
        if (std.ascii.isDigit(a[ia]) and std.ascii.isDigit(b[ib])) {
            var ea = ia;
            while (ea < a.len and std.ascii.isDigit(a[ea])) ea += 1;
            var eb = ib;
            while (eb < b.len and std.ascii.isDigit(b[eb])) eb += 1;
            const sa = std.mem.trimStart(u8, a[ia..ea], "0");
            const sb = std.mem.trimStart(u8, b[ib..eb], "0");
            if (sa.len != sb.len) return std.math.order(sa.len, sb.len);
            const ord = std.mem.order(u8, sa, sb);
            if (ord != .eq) return ord;
            ia = ea;
            ib = eb;
        } else {
            if (a[ia] != b[ib]) return std.math.order(a[ia], b[ib]);
            ia += 1;
            ib += 1;
        }
    }
    return std.math.order(a.len, b.len);
}

// ============================================================================
// Formatting, Path & I/O Utilities
// ============================================================================

pub fn formatExt4Uuid(uuid: [16]u8) [36]u8 {
    var out: [36]u8 = undefined;
    _ = std.fmt.bufPrint(
        &out,
        "{x:0>8}-{x:0>4}-{x:0>4}-{x:0>4}-{x:0>12}",
        .{
            std.mem.readInt(u32, uuid[0..4], .big),
            std.mem.readInt(u16, uuid[4..6], .big),
            std.mem.readInt(u16, uuid[6..8], .big),
            std.mem.readInt(u16, uuid[8..10], .big),
            std.mem.readInt(u48, uuid[10..16], .big),
        },
    ) catch unreachable;
    return out;
}

pub fn formatGptGuid(guid: [16]u8) [36]u8 {
    var out: [36]u8 = undefined;
    _ = std.fmt.bufPrint(
        &out,
        "{x:0>8}-{x:0>4}-{x:0>4}-{x:0>4}-{x:0>12}",
        .{
            std.mem.readInt(u32, guid[0..4], .little),
            std.mem.readInt(u16, guid[4..6], .little),
            std.mem.readInt(u16, guid[6..8], .little),
            std.mem.readInt(u16, guid[8..10], .big),
            std.mem.readInt(u48, guid[10..16], .big),
        },
    ) catch unreachable;
    return out;
}

fn decodeUtf16LeAscii(raw: []const u8, dst: *[36]u8) u8 {
    var len: u8 = 0;
    var i: usize = 0;
    while (i + 2 <= raw.len and len < dst.len) : (i += 2) {
        const ch = readLe(u16, raw[i..][0..2]);
        if (ch == 0) break;
        dst[len] = if (ch < 0x80) @intCast(ch) else '?';
        len += 1;
    }
    return len;
}

fn normalizePathComponents(
    alloc: Allocator,
    path: []const u8,
    out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (out.items.len > 0) _ = out.pop();
            continue;
        }
        try out.append(alloc, seg);
    }
}

fn spliceSymlinkPath(
    alloc: Allocator,
    prefix: []const []const u8,
    target: []const u8,
    suffix: []const []const u8,
) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);

    if (target.len > 0 and target[0] == '/') {
        try buf.appendSlice(alloc, target);
    } else {
        for (prefix) |seg| {
            try buf.append(alloc, '/');
            try buf.appendSlice(alloc, seg);
        }
        try buf.append(alloc, '/');
        try buf.appendSlice(alloc, target);
    }
    for (suffix) |seg| {
        try buf.append(alloc, '/');
        try buf.appendSlice(alloc, seg);
    }
    return buf.toOwnedSlice(alloc);
}

fn joinComponentsPath(alloc: Allocator, components: []const []const u8) Allocator.Error![]u8 {
    if (components.len == 0) return alloc.dupe(u8, "/");
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    for (components) |seg| {
        try buf.append(alloc, '/');
        try buf.appendSlice(alloc, seg);
    }
    return buf.toOwnedSlice(alloc);
}

fn joinFsPath(alloc: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]u8 {
    if (std.mem.eql(u8, dir, "/")) return std.fmt.allocPrint(alloc, "/{s}", .{name});
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, name });
}

fn joinPrefixedPath(
    alloc: Allocator,
    dir: []const u8,
    prefix: []const u8,
    suffix: []const u8,
) Allocator.Error![]u8 {
    if (prefix.len == 0) return std.fs.path.join(alloc, &.{ dir, suffix });
    const filename = try std.fmt.allocPrint(alloc, "{s}-{s}", .{ prefix, suffix });
    defer alloc.free(filename);
    return std.fs.path.join(alloc, &.{ dir, filename });
}

fn freeDirEntries(alloc: Allocator, entries: []Ext4DirEntry) void {
    for (entries) |e| alloc.free(e.name);
    alloc.free(entries);
}

fn freeFatEntries(alloc: Allocator, entries: []FatEntry) void {
    for (entries) |e| alloc.free(e.name);
    alloc.free(entries);
}

fn isAllZero(bytes: []const u8) bool {
    for (bytes) |b| {
        if (b != 0) return false;
    }
    return true;
}

fn readLe(comptime T: type, bytes: *const [@sizeOf(T)]u8) T {
    return std.mem.readInt(T, bytes, .little);
}

fn writeLe(comptime T: type, dst: *[@sizeOf(T)]u8, value: T) void {
    std.mem.writeInt(T, dst, value, .little);
}

fn openFileReadOnly(io: std.Io, path: []const u8) std.Io.File.OpenError!std.Io.File {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_only });
    }
    return std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
}

fn ensureDirPath(io: std.Io, dir_path: []const u8) std.Io.Dir.CreateDirPathError!void {
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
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

fn makeSyntheticArm64Image(alloc: Allocator, size: usize) ![]u8 {
    const img = try alloc.alloc(u8, size);
    @memset(img, 0);
    img[0] = 'M';
    img[1] = 'Z';
    @memcpy(img[ARM64_IMAGE_MAGIC_OFFSET..][0..4], &ARM64_IMAGE_MAGIC);
    for (64..size) |i| {
        img[i] = @truncate((i * 13 + 7) & 0xff);
    }
    return img;
}

fn gzipCompressForTest(alloc: Allocator, data: []const u8) ![]u8 {
    var out = try std.Io.Writer.Allocating.initCapacity(alloc, 4096);
    defer out.deinit();
    var comp_buf: [std.compress.flate.max_window_len]u8 = undefined;
    var comp = try std.compress.flate.Compress.init(&out.writer, &comp_buf, .gzip, .default);
    try comp.writer.writeAll(data);
    try comp.finish();
    return try out.toOwnedSlice();
}

fn wrapZbootForTest(
    alloc: Allocator,
    comp_name: []const u8,
    payload: []const u8,
    append_size_trailer: ?u32,
) ![]u8 {
    const header_len: usize = 0x40;
    const extra: usize = if (append_size_trailer != null) 4 else 0;
    const out = try alloc.alloc(u8, header_len + payload.len + extra);
    @memset(out, 0);
    out[0] = 'M';
    out[1] = 'Z';
    @memcpy(out[4..8], "zimg");
    writeLe(u32, out[8..12], header_len);
    writeLe(u32, out[12..16], @intCast(payload.len + extra));
    @memcpy(out[0x18..][0..comp_name.len], comp_name);
    @memcpy(out[header_len..][0..payload.len], payload);
    if (append_size_trailer) |sz| {
        writeLe(u32, out[header_len + payload.len ..][0..4], sz);
    }
    return out;
}

fn makeRawZstdFrameForTest(alloc: Allocator, payload: []const u8) ![]u8 {
    // Valid RFC 8878 single-segment raw (uncompressed) zstd frame.
    const out = try alloc.alloc(u8, 4 + 1 + 2 + 3 + payload.len);
    // Magic 0xFD2FB528 LE
    out[0] = 0x28;
    out[1] = 0xb5;
    out[2] = 0x2f;
    out[3] = 0xfd;
    // FHD: Single_Segment_Flag=1 (0x20), FCS_Field_Size=1 (0x40 => 2-byte FCS - 256)
    out[4] = 0x60;
    writeLe(u16, out[5..7], @intCast(payload.len - 256));
    // Block header: last=1, type=0 (raw), size=payload.len
    const bh: u24 = 1 | (@as(u24, @intCast(payload.len)) << 3);
    out[7] = @truncate(bh);
    out[8] = @truncate(bh >> 8);
    out[9] = @truncate(bh >> 16);
    @memcpy(out[10..], payload);
    return out;
}

const SyntheticGptPartSpec = struct {
    type_guid: [16]u8,
    part_guid: [16]u8,
    first_lba: u64,
    last_lba: u64,
    name: []const u8,
};

fn writeSyntheticGpt(disk: []u8, parts: []const SyntheticGptPartSpec) void {
    const entries_lba: u64 = 2;
    const num_entries: u32 = 128;
    const entry_size: u32 = 128;
    const entries_off: usize = @intCast(entries_lba * SECTOR_SIZE_BYTES);
    const entries_len: usize = num_entries * entry_size;
    @memset(disk[entries_off..][0..entries_len], 0);

    for (parts, 0..) |p, idx| {
        const ent = disk[entries_off + idx * entry_size ..][0..entry_size];
        @memcpy(ent[0..16], &p.type_guid);
        @memcpy(ent[16..32], &p.part_guid);
        writeLe(u64, ent[32..40], p.first_lba);
        writeLe(u64, ent[40..48], p.last_lba);
        for (p.name, 0..) |ch, ci| {
            if (ci >= 36) break;
            writeLe(u16, ent[56 + ci * 2 ..][0..2], ch);
        }
    }

    const entries_crc = std.hash.Crc32.hash(disk[entries_off..][0..entries_len]);
    const hdr = disk[SECTOR_SIZE_BYTES..][0..GPT_HEADER_MIN_BYTES];
    @memset(hdr, 0);
    @memcpy(hdr[0..8], &GPT_SIGNATURE);
    writeLe(u32, hdr[8..12], 0x0001_0000);
    writeLe(u32, hdr[12..16], GPT_HEADER_MIN_BYTES);
    writeLe(u64, hdr[24..32], 1);
    writeLe(u64, hdr[32..40], disk.len / SECTOR_SIZE_BYTES - 1);
    writeLe(u64, hdr[40..48], 34);
    writeLe(u64, hdr[48..56], disk.len / SECTOR_SIZE_BYTES - 34);
    writeLe(u64, hdr[72..80], entries_lba);
    writeLe(u32, hdr[80..84], num_entries);
    writeLe(u32, hdr[84..88], entry_size);
    writeLe(u32, hdr[88..92], entries_crc);
    const hdr_crc = std.hash.Crc32.hash(hdr);
    writeLe(u32, hdr[16..20], hdr_crc);
}

const Ext4TestBuilder = struct {
    buf: []u8,
    bs: usize,
    is_64bit: bool,
    desc_size: usize,
    inode_size: usize = 256,
    itable_block: u32,
    next_free_block: u32,

    fn init(buf: []u8, bs: usize, is_64bit: bool, uuid: [16]u8) Ext4TestBuilder {
        @memset(buf, 0);
        const desc_size: usize = if (is_64bit) 64 else 32;
        const bgdt_off: usize = if (bs == 1024) 2048 else bs;
        const itable_block: u32 = if (bs == 1024) 4 else 2;
        const next_free_block: u32 = itable_block + 4;
        const total_blocks: u32 = @intCast(buf.len / bs);

        // Superblock at offset 1024.
        const sb = buf[1024..2048];
        writeLe(u32, sb[0..4], 64); // s_inodes_count
        writeLe(u32, sb[4..8], total_blocks);
        writeLe(u32, sb[20..24], if (bs == 1024) 1 else 0);
        const log_bs: u32 = if (bs == 1024) 0 else 2;
        writeLe(u32, sb[24..28], log_bs);
        writeLe(u32, sb[32..36], total_blocks);
        writeLe(u32, sb[40..44], 64);
        writeLe(u16, sb[56..58], EXT4_SUPER_MAGIC);
        writeLe(u32, sb[76..80], 1); // rev_level
        writeLe(u16, sb[88..90], 256); // inode_size
        const incompat: u32 = 0x02 | 0x40 | (if (is_64bit) EXT4_INCOMPAT_64BIT else 0);
        writeLe(u32, sb[96..100], incompat);
        @memcpy(sb[104..120], &uuid);
        if (is_64bit) writeLe(u16, sb[254..256], 64);

        // Block group 0 descriptor.
        const gd = buf[bgdt_off..][0..desc_size];
        writeLe(u32, gd[8..12], itable_block);

        return .{
            .buf = buf,
            .bs = bs,
            .is_64bit = is_64bit,
            .desc_size = desc_size,
            .itable_block = itable_block,
            .next_free_block = next_free_block,
        };
    }

    fn allocBlocks(self: *Ext4TestBuilder, count: u32) u32 {
        const start = self.next_free_block;
        self.next_free_block += count;
        return start;
    }

    fn inodeSlice(self: *Ext4TestBuilder, ino: u32) []u8 {
        const off = @as(usize, self.itable_block) * self.bs +
            @as(usize, ino - 1) * self.inode_size;
        return self.buf[off..][0..128];
    }

    fn writeExtentFile(self: *Ext4TestBuilder, ino: u32, mode: u16, data: []const u8) void {
        const blocks_needed: u32 = @intCast(
            @max(@as(usize, 1), (data.len + self.bs - 1) / self.bs),
        );
        const start_blk = self.allocBlocks(blocks_needed);
        @memcpy(self.buf[@as(usize, start_blk) * self.bs ..][0..data.len], data);

        const raw = self.inodeSlice(ino);
        @memset(raw, 0);
        writeLe(u16, raw[0..2], mode);
        writeLe(u32, raw[4..8], @intCast(data.len));
        writeLe(u32, raw[32..36], EXT4_EXTENTS_FL);
        // Extent header (depth 0, 1 entry).
        writeLe(u16, raw[40..42], EXT4_EXTENT_MAGIC);
        writeLe(u16, raw[42..44], 1);
        writeLe(u16, raw[44..46], 4);
        writeLe(u16, raw[46..48], 0);
        // Leaf extent.
        writeLe(u32, raw[52..56], 0);
        writeLe(u16, raw[56..58], @intCast(blocks_needed));
        writeLe(u16, raw[58..60], 0);
        writeLe(u32, raw[60..64], start_blk);
    }

    fn writeDirectBlockFile(self: *Ext4TestBuilder, ino: u32, mode: u16, data: []const u8) void {
        const blocks_needed: u32 = @intCast(
            @max(@as(usize, 1), (data.len + self.bs - 1) / self.bs),
        );
        const start_blk = self.allocBlocks(blocks_needed);
        @memcpy(self.buf[@as(usize, start_blk) * self.bs ..][0..data.len], data);

        const raw = self.inodeSlice(ino);
        @memset(raw, 0);
        writeLe(u16, raw[0..2], mode);
        writeLe(u32, raw[4..8], @intCast(data.len));
        writeLe(u32, raw[32..36], 0); // No extents flag: direct blocks.
        for (0..blocks_needed) |i| {
            writeLe(u32, raw[40 + i * 4 ..][0..4], start_blk + @as(u32, @intCast(i)));
        }
    }

    fn writeFastSymlink(self: *Ext4TestBuilder, ino: u32, target: []const u8) void {
        const raw = self.inodeSlice(ino);
        @memset(raw, 0);
        writeLe(u16, raw[0..2], EXT4_MODE_LNK | 0o777);
        writeLe(u32, raw[4..8], @intCast(target.len));
        @memcpy(raw[40..][0..target.len], target);
    }

    fn writeDir(
        self: *Ext4TestBuilder,
        ino: u32,
        entries: []const struct { name: []const u8, ino: u32, ftype: u8 },
    ) void {
        var block: [4096]u8 = @splat(0);
        var pos: usize = 0;
        for (entries, 0..) |e, idx| {
            const is_last = (idx + 1 == entries.len);
            const min_rec = ((8 + e.name.len + 3) / 4) * 4;
            const rec_len = if (is_last) self.bs - pos else min_rec;
            writeLe(u32, block[pos..][0..4], e.ino);
            writeLe(u16, block[pos + 4 ..][0..2], @intCast(rec_len));
            block[pos + 6] = @intCast(e.name.len);
            block[pos + 7] = e.ftype;
            @memcpy(block[pos + 8 ..][0..e.name.len], e.name);
            pos += rec_len;
        }
        self.writeExtentFile(ino, EXT4_MODE_DIR | 0o755, block[0..self.bs]);
    }
};

fn buildSyntheticFat32Part(
    part: []u8,
    kernel_data: []const u8,
    initrd_data: []const u8,
) void {
    @memset(part, 0);
    const bps: u16 = 512;
    const spc: u8 = 1;
    const reserved: u16 = 32;
    const num_fats: u8 = 1;
    // Compact FAT16 synthetic ESP (FAT32 with VFAT LFN is tested separately below).
    const total_sectors: u32 = @intCast(part.len / bps);
    const fat_sectors: u16 = 4;
    const root_entries: u16 = 64; // 4 sectors
    writeLe(u16, part[11..13], bps);
    part[13] = spc;
    writeLe(u16, part[14..16], reserved);
    part[16] = num_fats;
    writeLe(u16, part[17..19], root_entries);
    writeLe(u16, part[19..21], @intCast(total_sectors));
    writeLe(u16, part[22..24], fat_sectors);
    part[510] = 0x55;
    part[511] = 0xAA;

    const fat_off: usize = @as(usize, reserved) * bps;
    const root_off: usize = (@as(usize, reserved) + fat_sectors) * bps;
    const root_sectors: usize = (root_entries * 32) / bps;
    const data_off: usize = root_off + root_sectors * bps;

    // FAT16 header entries.
    writeLe(u16, part[fat_off..][0..2], 0xFFF8);
    writeLe(u16, part[fat_off + 2 ..][0..2], 0xFFFF);

    // Place kernel starting at cluster 2.
    const k_clusters: u16 = @intCast((kernel_data.len + bps - 1) / bps);
    for (0..k_clusters) |i| {
        const c: u16 = @intCast(2 + i);
        const next: u16 = if (i + 1 == k_clusters) 0xFFFF else c + 1;
        writeLe(u16, part[fat_off + c * 2 ..][0..2], next);
    }
    @memcpy(part[data_off..][0..kernel_data.len], kernel_data);

    // Place initrd right after kernel.
    const i_start: u16 = 2 + k_clusters;
    const i_clusters: u16 = @intCast((initrd_data.len + bps - 1) / bps);
    for (0..i_clusters) |i| {
        const c: u16 = @intCast(i_start + i);
        const next: u16 = if (i + 1 == i_clusters) 0xFFFF else c + 1;
        writeLe(u16, part[fat_off + c * 2 ..][0..2], next);
    }
    @memcpy(part[data_off + @as(usize, i_start - 2) * bps ..][0..initrd_data.len], initrd_data);

    // Root dir entry 0: VMLINUZ
    const e0 = part[root_off..][0..32];
    @memcpy(e0[0..11], "VMLINUZ    ");
    e0[11] = 0x20;
    writeLe(u16, e0[26..28], 2);
    writeLe(u32, e0[28..32], @intCast(kernel_data.len));

    // Root dir entry 1: INITRD.IMG
    const e1 = part[root_off + 32 ..][0..32];
    @memcpy(e1[0..11], "INITRD  IMG");
    e1[11] = 0x20;
    writeLe(u16, e1[26..28], i_start);
    writeLe(u32, e1[28..32], @intCast(initrd_data.len));
}

test "boot_extract: unpacks raw ARM64 Image, gzip, zboot-gzip, and zboot-zstd" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const raw_img = try makeSyntheticArm64Image(alloc, 4096);
    defer alloc.free(raw_img);

    const gz_img = try gzipCompressForTest(alloc, raw_img);
    defer alloc.free(gz_img);

    const zboot_gz = try wrapZbootForTest(alloc, "gzip", gz_img, null);
    defer alloc.free(zboot_gz);

    const zstd_frame = try makeRawZstdFrameForTest(alloc, raw_img);
    defer alloc.free(zstd_frame);
    const zboot_zstd = try wrapZbootForTest(alloc, "zstd", zstd_frame, @intCast(raw_img.len));
    defer alloc.free(zboot_zstd);

    const cases = [_]struct { name: []const u8, input: []const u8, expected: KernelFormat }{
        .{ .name = "raw.img", .input = raw_img, .expected = .raw_arm64_image },
        .{ .name = "gz.img", .input = gz_img, .expected = .gzip },
        .{ .name = "zboot_gz.img", .input = zboot_gz, .expected = .zboot_gzip },
        .{ .name = "zboot_zstd.img", .input = zboot_zstd, .expected = .zboot_zstd },
    };

    for (cases) |tc| {
        const out_f = try tmp.dir.createFile(io, tc.name, .{ .read = true });
        defer out_f.close(io);
        const res = try unpackKernelBytes(alloc, tc.input, out_f);
        try std.testing.expectEqual(tc.expected, res.format);
        try std.testing.expectEqual(@as(u64, raw_img.len), res.size_bytes);

        const actual = try alloc.alloc(u8, raw_img.len);
        defer alloc.free(actual);
        try std.testing.expectEqual(raw_img.len, try out_f.readPositionalAll(io, actual, 0));
        try std.testing.expectEqualSlices(u8, raw_img, actual);
    }

    // Invalid payload without ARM64 magic must fail cleanly.
    const bad_f = try tmp.dir.createFile(io, "bad.img", .{ .read = true });
    defer bad_f.close(io);
    const garbage = "not a linux kernel image at all -- just random bytes padding to 80 bytes!!";
    try std.testing.expectError(
        error.InvalidKernelImage,
        unpackKernelBytes(alloc, garbage, bad_f),
    );
}

test "boot_extract: extracts GPT + ext4 (bs=4096, 64bit) with symlinks and gzip kernel" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const raw_img = try makeSyntheticArm64Image(alloc, 4096);
    defer alloc.free(raw_img);
    const gz_img = try gzipCompressForTest(alloc, raw_img);
    defer alloc.free(gz_img);
    const initrd_payload = "synthetic-initrd-cpio-payload";

    const disk_bytes: usize = 512 * 1024;
    const disk = try alloc.alloc(u8, disk_bytes);
    defer alloc.free(disk);
    @memset(disk, 0);

    const part_first_lba: u64 = 64;
    const part_last_lba: u64 = 900;
    const part_off: usize = @intCast(part_first_lba * SECTOR_SIZE_BYTES);
    const part_len: usize = @intCast((part_last_lba - part_first_lba + 1) * SECTOR_SIZE_BYTES);
    const part_guid = [16]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    const ext4_uuid = [16]u8{
        0x64, 0x1a, 0xa5, 0xac, 0xb6, 0x3a, 0x4a, 0x7a,
        0xae, 0x54, 0x07, 0xd7, 0xca, 0xb4, 0xf4, 0x9e,
    };

    writeSyntheticGpt(disk, &.{.{
        .type_guid = GUID_LINUX_ARM64_ROOT,
        .part_guid = part_guid,
        .first_lba = part_first_lba,
        .last_lba = part_last_lba,
        .name = "root",
    }});

    var fs = Ext4TestBuilder.init(disk[part_off..][0..part_len], 4096, true, ext4_uuid);
    fs.writeDir(EXT4_ROOT_INO, &.{
        .{ .name = "boot", .ino = 10, .ftype = 2 },
        .{ .name = "etc", .ino = 11, .ftype = 2 },
    });
    fs.writeDir(11, &.{});
    fs.writeDir(10, &.{
        .{ .name = "vmlinuz", .ino = 12, .ftype = 7 },
        .{ .name = "vmlinuz-6.12.0-arm64", .ino = 13, .ftype = 1 },
        .{ .name = "initrd.img", .ino = 14, .ftype = 7 },
        .{ .name = "initrd.img-6.12.0-arm64", .ino = 15, .ftype = 1 },
    });
    fs.writeFastSymlink(12, "vmlinuz-6.12.0-arm64");
    fs.writeExtentFile(13, EXT4_MODE_REG | 0o644, gz_img);
    fs.writeFastSymlink(14, "initrd.img-6.12.0-arm64");
    fs.writeDirectBlockFile(15, EXT4_MODE_REG | 0o644, initrd_payload);

    {
        const f = try tmp.dir.createFile(io, "ubuntu.raw", .{});
        defer f.close(io);
        try f.writePositionalAll(io, disk, 0);
    }

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const raw_path = try std.fs.path.join(alloc, &.{ dir_buf[0..dir_len], "ubuntu.raw" });
    defer alloc.free(raw_path);
    const out_dir = try std.fs.path.join(alloc, &.{ dir_buf[0..dir_len], "out" });
    defer alloc.free(out_dir);

    var extracted = try extractFromRawImage(alloc, raw_path, .{ .output_dir = out_dir });
    defer extracted.deinit(alloc);

    try std.testing.expectEqual(KernelFormat.gzip, extracted.kernel_format);
    try std.testing.expectEqual(@as(u64, raw_img.len), extracted.kernel_size_bytes);
    try std.testing.expectEqual(@as(u64, initrd_payload.len), extracted.initrd_size_bytes);
    try std.testing.expectEqual(RootSpecKind.ext4_uuid, extracted.root_spec_kind);
    try std.testing.expect(std.mem.indexOf(
        u8,
        extracted.cmdline,
        "root=UUID=641aa5ac-b63a-4a7a-ae54-07d7cab4f49e rootfstype=ext4",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, extracted.cmdline, "console=ttyAMA0") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, extracted.cmdline, "systemd.show_status=0") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, extracted.cmdline, "ds=nocloud") == null);
}

test "boot_extract: extracts Fedora-style XBOOTLDR ext4 + BLS + Btrfs subvol + zboot" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const raw_img = try makeSyntheticArm64Image(alloc, 4096);
    defer alloc.free(raw_img);
    const gz_img = try gzipCompressForTest(alloc, raw_img);
    defer alloc.free(gz_img);
    const zboot_img = try wrapZbootForTest(alloc, "gzip", gz_img, null);
    defer alloc.free(zboot_img);
    const initrd_payload = "fedora-dracut-initramfs";

    const bls_conf =
        "title Fedora Linux (6.14.0-63.fc42.aarch64) 42 (Cloud Edition)\n" ++
        "version 6.14.0-63.fc42.aarch64\n" ++
        "linux /vmlinuz-6.14.0-63.fc42.aarch64\n" ++
        "initrd /initramfs-6.14.0-63.fc42.aarch64.img\n" ++
        "options no_timer_check console=ttyS0 systemd.firstboot=off " ++
        "root=UUID=6c7b9058-d040-4047-a892-d2f1c7dee687 rootflags=subvol=root\n";

    const disk_bytes: usize = 512 * 1024;
    const disk = try alloc.alloc(u8, disk_bytes);
    defer alloc.free(disk);
    @memset(disk, 0);

    const boot_first_lba: u64 = 64;
    const boot_last_lba: u64 = 600;
    const boot_off: usize = @intCast(boot_first_lba * SECTOR_SIZE_BYTES);
    const boot_len: usize = @intCast((boot_last_lba - boot_first_lba + 1) * SECTOR_SIZE_BYTES);

    writeSyntheticGpt(disk, &.{
        .{
            .type_guid = GUID_XBOOTLDR,
            .part_guid = @splat(0xaa),
            .first_lba = boot_first_lba,
            .last_lba = boot_last_lba,
            .name = "p.lxboot",
        },
        .{
            .type_guid = GUID_LINUX_ARM64_ROOT,
            .part_guid = @splat(0xbb),
            .first_lba = 608,
            .last_lba = 900,
            .name = "p.lxroot",
        },
    });

    // Use 1024-byte block size (32-bit group descriptors) to also exercise bs=1024!
    var fs = Ext4TestBuilder.init(disk[boot_off..][0..boot_len], 1024, false, @splat(0x11));
    fs.writeDir(EXT4_ROOT_INO, &.{
        .{ .name = "loader", .ino = 10, .ftype = 2 },
        .{ .name = "vmlinuz-6.14.0-63.fc42.aarch64", .ino = 13, .ftype = 1 },
        .{ .name = "initramfs-6.14.0-63.fc42.aarch64.img", .ino = 14, .ftype = 1 },
    });
    fs.writeDir(10, &.{.{ .name = "entries", .ino = 11, .ftype = 2 }});
    fs.writeDir(11, &.{.{ .name = "fed-6.14.0.conf", .ino = 12, .ftype = 1 }});
    fs.writeExtentFile(12, EXT4_MODE_REG | 0o644, bls_conf);
    fs.writeExtentFile(13, EXT4_MODE_REG | 0o644, zboot_img);
    fs.writeExtentFile(14, EXT4_MODE_REG | 0o644, initrd_payload);

    {
        const f = try tmp.dir.createFile(io, "fedora.raw", .{});
        defer f.close(io);
        try f.writePositionalAll(io, disk, 0);
    }

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const raw_path = try std.fs.path.join(alloc, &.{ dir_buf[0..dir_len], "fedora.raw" });
    defer alloc.free(raw_path);
    const out_dir = try std.fs.path.join(alloc, &.{ dir_buf[0..dir_len], "out_fed" });
    defer alloc.free(out_dir);

    var extracted = try extractFromRawImage(alloc, raw_path, .{
        .output_dir = out_dir,
        .file_prefix = "fed42",
    });
    defer extracted.deinit(alloc);

    try std.testing.expectEqual(KernelFormat.zboot_gzip, extracted.kernel_format);
    try std.testing.expectEqual(RootSpecKind.bls_options, extracted.root_spec_kind);
    try std.testing.expect(std.mem.endsWith(u8, extracted.kernel_path, "fed42-Image"));
    try std.testing.expect(std.mem.endsWith(u8, extracted.initrd_path.?, "fed42-initrd"));
    try std.testing.expect(std.mem.indexOf(
        u8,
        extracted.cmdline,
        "root=UUID=6c7b9058-d040-4047-a892-d2f1c7dee687 rootflags=subvol=root",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        extracted.cmdline,
        "systemd.firstboot=off rw console=ttyAMA0",
    ) != null);
}

test "boot_extract: extracts FAT ESP kernel + initrd and rejects unsupported layouts" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const raw_img = try makeSyntheticArm64Image(alloc, 2048);
    defer alloc.free(raw_img);
    const initrd_payload = "fat-esp-initrd";

    const disk_bytes: usize = 3 * 1024 * 1024;
    const disk = try alloc.alloc(u8, disk_bytes);
    defer alloc.free(disk);
    @memset(disk, 0);

    // Part 1: FAT16 ESP (4400 sectors -> >4085 clusters = FAT16).
    const esp_first: u64 = 64;
    const esp_last: u64 = 4500;
    const root_first: u64 = 4600;
    const root_last: u64 = 5500;
    const root_part_guid = [16]u8{
        0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
        0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x00,
    };

    writeSyntheticGpt(disk, &.{
        .{
            .type_guid = GUID_ESP,
            .part_guid = @splat(0x22),
            .first_lba = esp_first,
            .last_lba = esp_last,
            .name = "ESP",
        },
        .{
            .type_guid = GUID_LINUX_ARM64_ROOT,
            .part_guid = root_part_guid,
            .first_lba = root_first,
            .last_lba = root_last,
            .name = "root",
        },
    });

    const esp_off: usize = @intCast(esp_first * SECTOR_SIZE_BYTES);
    const esp_len: usize = @intCast((esp_last - esp_first + 1) * SECTOR_SIZE_BYTES);
    buildSyntheticFat32Part(disk[esp_off..][0..esp_len], raw_img, initrd_payload);

    {
        const f = try tmp.dir.createFile(io, "esp.raw", .{});
        defer f.close(io);
        try f.writePositionalAll(io, disk, 0);
    }

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const raw_path = try std.fs.path.join(alloc, &.{ dir_buf[0..dir_len], "esp.raw" });
    defer alloc.free(raw_path);
    const out_dir = try std.fs.path.join(alloc, &.{ dir_buf[0..dir_len], "out_esp" });
    defer alloc.free(out_dir);

    var extracted = try extractFromRawImage(alloc, raw_path, .{ .output_dir = out_dir });
    defer extracted.deinit(alloc);
    try std.testing.expectEqual(KernelFormat.raw_arm64_image, extracted.kernel_format);
    try std.testing.expectEqual(RootSpecKind.gpt_partuuid, extracted.root_spec_kind);
    try std.testing.expect(std.mem.indexOf(
        u8,
        extracted.cmdline,
        "root=PARTUUID=44332211-6655-8877-99aa-bbccddeeff00",
    ) != null);

    // Non-GPT (e.g. ISO / blank) image returns error.UnsupportedLayout cleanly.
    const iso_path = try std.fs.path.join(alloc, &.{ dir_buf[0..dir_len], "blank.iso" });
    defer alloc.free(iso_path);
    {
        const f = try tmp.dir.createFile(io, "blank.iso", .{});
        defer f.close(io);
        var blank: [32768]u8 = @splat(0);
        try f.writePositionalAll(io, &blank, 0);
    }
    try std.testing.expectError(
        error.UnsupportedLayout,
        extractFromRawImage(alloc, iso_path, .{ .output_dir = out_dir }),
    );
}

test "boot_extract: preserves Alpine grub.cfg modules and safely bounds symlink loops" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const raw_img = try makeSyntheticArm64Image(alloc, 2048);
    defer alloc.free(raw_img);
    const gz_img = try gzipCompressForTest(alloc, raw_img);
    defer alloc.free(gz_img);
    const zboot_img = try wrapZbootForTest(alloc, "gzip", gz_img, null);
    defer alloc.free(zboot_img);
    const grub_cfg =
        "menuentry 'Alpine Linux' {\n" ++
        "  linux /boot/vmlinuz-virt root=UUID=537ac9d8-4d4e-4372-83b6-57ceb1037f4d " ++
        "ro modules=sd-mod,ext4 console=ttyAMA0\n" ++
        "  initrd /boot/initramfs-virt\n" ++
        "}\n";

    const disk_bytes: usize = 512 * 1024;
    const disk = try alloc.alloc(u8, disk_bytes);
    defer alloc.free(disk);
    @memset(disk, 0);

    const part_first: u64 = 64;
    const part_last: u64 = 700;
    const part_off: usize = @intCast(part_first * SECTOR_SIZE_BYTES);
    const part_len: usize = @intCast((part_last - part_first + 1) * SECTOR_SIZE_BYTES);
    const ext4_uuid = [16]u8{
        0x53, 0x7a, 0xc9, 0xd8, 0x4d, 0x4e, 0x43, 0x72,
        0x83, 0xb6, 0x57, 0xce, 0xb1, 0x03, 0x7f, 0x4d,
    };

    writeSyntheticGpt(disk, &.{.{
        .type_guid = GUID_LINUX_FS,
        .part_guid = @splat(0x33),
        .first_lba = part_first,
        .last_lba = part_last,
        .name = "/",
    }});

    var fs = Ext4TestBuilder.init(disk[part_off..][0..part_len], 1024, false, ext4_uuid);
    fs.writeDir(EXT4_ROOT_INO, &.{
        .{ .name = "boot", .ino = 10, .ftype = 2 },
        .{ .name = "loop", .ino = 16, .ftype = 7 },
    });
    fs.writeFastSymlink(16, "/loop");
    fs.writeDir(10, &.{
        .{ .name = "vmlinuz-virt", .ino = 11, .ftype = 1 },
        .{ .name = "initramfs-virt", .ino = 12, .ftype = 1 },
        .{ .name = "grub", .ino = 13, .ftype = 2 },
    });
    fs.writeExtentFile(11, EXT4_MODE_REG | 0o755, zboot_img);
    fs.writeExtentFile(12, EXT4_MODE_REG | 0o600, "alpine-initramfs");
    fs.writeDir(13, &.{.{ .name = "grub.cfg", .ino = 14, .ftype = 1 }});
    fs.writeExtentFile(14, EXT4_MODE_REG | 0o644, grub_cfg);

    {
        const f = try tmp.dir.createFile(io, "alpine.raw", .{});
        defer f.close(io);
        try f.writePositionalAll(io, disk, 0);
    }

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const raw_path = try std.fs.path.join(alloc, &.{ dir_buf[0..dir_len], "alpine.raw" });
    defer alloc.free(raw_path);
    const out_dir = try std.fs.path.join(alloc, &.{ dir_buf[0..dir_len], "out_alpine" });
    defer alloc.free(out_dir);

    // Verify circular symlink returns null instead of hanging.
    const f_ro = try openFileReadOnly(io, raw_path);
    defer f_ro.close(io);
    var vol = (try Ext4Volume.open(io, f_ro, part_off, part_len)).?;
    try std.testing.expectEqual(@as(?u32, null), try vol.resolvePath(alloc, "/loop"));

    var extracted = try extractFromRawImage(alloc, raw_path, .{ .output_dir = out_dir });
    defer extracted.deinit(alloc);
    try std.testing.expectEqual(KernelFormat.zboot_gzip, extracted.kernel_format);
    try std.testing.expect(std.mem.indexOf(u8, extracted.cmdline, "modules=sd-mod,ext4") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        extracted.cmdline,
        "root=UUID=537ac9d8-4d4e-4372-83b6-57ceb1037f4d rootfstype=ext4",
    ) != null);
}

test "boot_extract: FAT32 reader parses VFAT LFN entries and cluster chains" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const raw_img = try makeSyntheticArm64Image(alloc, 1024);
    defer alloc.free(raw_img);
    const initrd_payload = "fat32-lfn-initrd";

    // Build a sparse file with a valid FAT32 partition (>= 65525 clusters -> 34 MiB logical).
    const bps: u64 = 512;
    const spc: u64 = 1;
    const reserved: u64 = 32;
    const fat_sectors: u64 = 520; // Covers > 66560 FAT32 entries.
    const total_sectors: u64 = reserved + fat_sectors + 65600;
    const part_first_lba: u64 = 64;
    const part_last_lba: u64 = part_first_lba + total_sectors - 1;
    const disk_size_bytes: u64 = (part_last_lba + 64) * bps;

    const f = try tmp.dir.createFile(io, "fat32.raw", .{ .read = true });
    defer f.close(io);
    try f.setLength(io, disk_size_bytes);

    // Write GPT header + entries (first 34 sectors).
    var gpt_head: [34 * 512]u8 = @splat(0);
    const entries_off: usize = 2 * 512;
    const entries_len: usize = 128 * 128;
    const ent = gpt_head[entries_off..][0..128];
    @memcpy(ent[0..16], &GUID_ESP);
    @memcpy(ent[16..32], &@as([16]u8, @splat(0x55)));
    writeLe(u64, ent[32..40], part_first_lba);
    writeLe(u64, ent[40..48], part_last_lba);
    const ent2 = gpt_head[entries_off + 128 ..][0..128];
    @memcpy(ent2[0..16], &GUID_LINUX_ARM64_ROOT);
    @memcpy(ent2[16..32], &@as([16]u8, @splat(0x66)));
    writeLe(u64, ent2[32..40], part_last_lba + 1);
    writeLe(u64, ent2[40..48], part_last_lba + 32);
    const ecrc = std.hash.Crc32.hash(gpt_head[entries_off..][0..entries_len]);
    const hdr = gpt_head[512..][0..92];
    @memcpy(hdr[0..8], &GPT_SIGNATURE);
    writeLe(u32, hdr[8..12], 0x0001_0000);
    writeLe(u32, hdr[12..16], 92);
    writeLe(u64, hdr[24..32], 1);
    writeLe(u64, hdr[72..80], 2);
    writeLe(u32, hdr[80..84], 128);
    writeLe(u32, hdr[84..88], 128);
    writeLe(u32, hdr[88..92], ecrc);
    writeLe(u32, hdr[16..20], std.hash.Crc32.hash(hdr));
    try f.writePositionalAll(io, &gpt_head, 0);

    // Write FAT32 BPB.
    const part_off = part_first_lba * bps;
    var bpb: [512]u8 = @splat(0);
    writeLe(u16, bpb[11..13], @intCast(bps));
    bpb[13] = @intCast(spc);
    writeLe(u16, bpb[14..16], @intCast(reserved));
    bpb[16] = 1; // num_fats
    writeLe(u32, bpb[32..36], @intCast(total_sectors));
    writeLe(u32, bpb[36..40], @intCast(fat_sectors));
    writeLe(u32, bpb[44..48], 2); // root_cluster = 2
    bpb[510] = 0x55;
    bpb[511] = 0xAA;
    try f.writePositionalAll(io, &bpb, part_off);

    // FAT32 table entries: clus 2 (root dir EOC), clus 3->4 (kernel), clus 5 (initrd EOC).
    var fat_sec: [512]u8 = @splat(0);
    writeLe(u32, fat_sec[0..4], 0x0FFF_FFF8);
    writeLe(u32, fat_sec[4..8], 0x0FFF_FFFF);
    writeLe(u32, fat_sec[8..12], 0x0FFF_FFFF); // cluster 2 (root dir)
    writeLe(u32, fat_sec[12..16], 4); // cluster 3 -> 4 (kernel)
    writeLe(u32, fat_sec[16..20], 0x0FFF_FFFF); // cluster 4 EOC
    writeLe(u32, fat_sec[20..24], 0x0FFF_FFFF); // cluster 5 (initrd)
    try f.writePositionalAll(io, &fat_sec, part_off + reserved * bps);

    // Root dir in cluster 2: VFAT LFN "vmlinuz-6.14" + short entry, and "INITRD.IMG".
    var root_dir: [512]u8 = @splat(0);
    const lfn = root_dir[0..32];
    lfn[0] = 0x41; // seq 1, last LFN entry
    lfn[11] = 0x0F;
    const lfn_name = "vmlinuz-6.14";
    const lfn_offs = [_]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
    for (lfn_offs, 0..) |o, idx| {
        const ch: u16 = if (idx < lfn_name.len)
            lfn_name[idx]
        else if (idx == lfn_name.len)
            0
        else
            0xFFFF;
        writeLe(u16, lfn[o..][0..2], ch);
    }
    const sfn = root_dir[32..64];
    @memcpy(sfn[0..11], "VMLINU~1   ");
    sfn[11] = 0x20;
    writeLe(u16, sfn[26..28], 3);
    writeLe(u32, sfn[28..32], @intCast(raw_img.len));

    const ird = root_dir[64..96];
    @memcpy(ird[0..11], "INITRD  IMG");
    ird[11] = 0x20;
    writeLe(u16, ird[26..28], 5);
    writeLe(u32, ird[28..32], @intCast(initrd_payload.len));

    const data_off = part_off + (reserved + fat_sectors) * bps;
    try f.writePositionalAll(io, &root_dir, data_off); // cluster 2
    try f.writePositionalAll(io, raw_img, data_off + bps); // clusters 3..4
    try f.writePositionalAll(io, initrd_payload, data_off + 3 * bps); // cluster 5

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const out_dir = try std.fs.path.join(alloc, &.{ dir_buf[0..dir_len], "out_fat32" });
    defer alloc.free(out_dir);

    var extracted = try extractFromFile(alloc, f, .{ .output_dir = out_dir });
    defer extracted.deinit(alloc);
    try std.testing.expectEqual(KernelFormat.raw_arm64_image, extracted.kernel_format);
    try std.testing.expectEqual(@as(u64, raw_img.len), extracted.kernel_size_bytes);
    try std.testing.expectEqual(@as(u64, initrd_payload.len), extracted.initrd_size_bytes);
}
