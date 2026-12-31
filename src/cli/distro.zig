//! Official ARM64 Linux distribution catalog, resumable HTTPS image downloads,
//! and SHA-256 / SHA-512 checksum verification for the CLI.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const global = @import("../global.zig");
const file_compat = @import("../compat/file.zig");
const boot_extract = @import("boot_extract.zig");

const log = std.log.scoped(.cli);

pub const ChecksumAlgo = enum {
    none,
    sha256,
    sha512,

    pub fn hexLen(self: ChecksumAlgo) usize {
        return switch (self) {
            .none => 0,
            .sha256 => 64,
            .sha512 => 128,
        };
    }
};

pub const ImageKind = enum {
    cloud_qcow2,
    installer_iso,
};

pub const ImageSpec = struct {
    kind: ImageKind,
    url: []const u8,
    filename: []const u8,
    checksum_url: ?[]const u8 = null,
    checksum_algo: ChecksumAlgo = .none,
    estimated_size_mb: u32,
};

pub const Mode = enum {
    cloud,
    iso,
};

pub const Distro = struct {
    id: []const u8,
    aliases: []const []const u8,
    display_name: []const u8,
    summary: []const u8,
    default_cpus: u8,
    default_memory_mb: u64,
    default_disk_gb: u32,
    mesa_opengl43_ready: bool,
    terminal_only_default: bool,
    default_shell: ?[]const u8 = "/bin/bash",
    use_eth0_network_config: bool = false,
    cloud: ?ImageSpec = null,
    iso: ?ImageSpec = null,

    pub fn defaultMode(self: *const Distro) Mode {
        return if (self.cloud != null) .cloud else .iso;
    }

    pub fn imageForMode(self: *const Distro, mode: Mode) ?ImageSpec {
        return switch (mode) {
            .cloud => self.cloud,
            .iso => self.iso,
        };
    }
};

pub const catalog = [_]Distro{
    .{
        .id = "ubuntu",
        .aliases = &.{ "ubuntu-24.04", "ubuntu-lts", "noble" },
        .display_name = "Ubuntu 24.04 LTS",
        .summary = "Long-term support ARM64 Linux (cloud image + desktop ISO)",
        .default_cpus = 4,
        .default_memory_mb = 4096,
        .default_disk_gb = 32,
        .mesa_opengl43_ready = false,
        .terminal_only_default = false,
        .cloud = .{
            .kind = .cloud_qcow2,
            .url = "https://cloud-images.ubuntu.com/releases/24.04/release/ubuntu-24.04-server-cloudimg-arm64.img",
            .filename = "ubuntu-24.04-server-cloudimg-arm64.img",
            .checksum_url = "https://cloud-images.ubuntu.com/releases/24.04/release/SHA256SUMS",
            .checksum_algo = .sha256,
            .estimated_size_mb = 620,
        },
        .iso = .{
            .kind = .installer_iso,
            .url = "https://cdimage.ubuntu.com/ubuntu/releases/24.04.5/release/ubuntu-24.04.5-desktop-arm64.iso",
            .filename = "ubuntu-24.04.5-desktop-arm64.iso",
            .checksum_url = "https://cdimage.ubuntu.com/ubuntu/releases/24.04.5/release/SHA256SUMS",
            .checksum_algo = .sha256,
            .estimated_size_mb = 3700,
        },
    },
    .{
        .id = "ubuntu-25.10",
        .aliases = &.{ "ubuntu-latest", "questing" },
        .display_name = "Ubuntu 25.10",
        .summary = "Latest Ubuntu ARM64 with Mesa >= 25.2 for OpenGL 4.3 / Venus",
        .default_cpus = 4,
        .default_memory_mb = 4096,
        .default_disk_gb = 32,
        .mesa_opengl43_ready = true,
        .terminal_only_default = false,
        .cloud = .{
            .kind = .cloud_qcow2,
            .url = "https://cloud-images.ubuntu.com/releases/25.10/release/ubuntu-25.10-server-cloudimg-arm64.img",
            .filename = "ubuntu-25.10-server-cloudimg-arm64.img",
            .checksum_url = "https://cloud-images.ubuntu.com/releases/25.10/release/SHA256SUMS",
            .checksum_algo = .sha256,
            .estimated_size_mb = 640,
        },
        .iso = .{
            .kind = .installer_iso,
            .url = "https://cdimage.ubuntu.com/releases/25.10/release/ubuntu-25.10-desktop-arm64.iso",
            .filename = "ubuntu-25.10-desktop-arm64.iso",
            .checksum_url = "https://cdimage.ubuntu.com/releases/25.10/release/SHA256SUMS",
            .checksum_algo = .sha256,
            .estimated_size_mb = 3800,
        },
    },
    .{
        .id = "fedora",
        .aliases = &.{ "fedora-42", "fedora-workstation", "fedora-cloud" },
        .display_name = "Fedora 42",
        .summary = "Modern Fedora ARM64 with Mesa >= 25.2 (Cloud + Workstation ISO)",
        .default_cpus = 4,
        .default_memory_mb = 4096,
        .default_disk_gb = 32,
        .mesa_opengl43_ready = true,
        .terminal_only_default = false,
        .cloud = .{
            .kind = .cloud_qcow2,
            .url = "https://download.fedoraproject.org/pub/fedora/linux/releases/42/Cloud/aarch64/images/Fedora-Cloud-Base-Generic-42-1.1.aarch64.qcow2",
            .filename = "Fedora-Cloud-Base-Generic-42-1.1.aarch64.qcow2",
            .checksum_url = "https://download.fedoraproject.org/pub/fedora/linux/releases/42/Cloud/aarch64/images/Fedora-Cloud-42-1.1-aarch64-CHECKSUM",
            .checksum_algo = .sha256,
            .estimated_size_mb = 460,
        },
        .iso = .{
            .kind = .installer_iso,
            .url = "https://download.fedoraproject.org/pub/fedora/linux/releases/42/Workstation/aarch64/iso/Fedora-Workstation-Live-42-1.1.aarch64.iso",
            .filename = "Fedora-Workstation-Live-42-1.1.aarch64.iso",
            .checksum_url = "https://download.fedoraproject.org/pub/fedora/linux/releases/42/Workstation/aarch64/iso/Fedora-Workstation-42-1.1-aarch64-CHECKSUM",
            .checksum_algo = .sha256,
            .estimated_size_mb = 2250,
        },
    },
    .{
        .id = "debian",
        .aliases = &.{ "debian-13", "trixie" },
        .display_name = "Debian 13 (Trixie)",
        .summary = "Debian 13 ARM64 (official cloud image + netinst ISO)",
        .default_cpus = 2,
        .default_memory_mb = 2048,
        .default_disk_gb = 32,
        .mesa_opengl43_ready = true,
        .terminal_only_default = false,
        .cloud = .{
            .kind = .cloud_qcow2,
            .url = "https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-arm64.qcow2",
            .filename = "debian-13-genericcloud-arm64.qcow2",
            .checksum_url = "https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS",
            .checksum_algo = .sha512,
            .estimated_size_mb = 350,
        },
        .iso = .{
            .kind = .installer_iso,
            .url = "https://cdimage.debian.org/debian-cd/current/arm64/iso-cd/debian-13.8.0-arm64-netinst.iso",
            .filename = "debian-13.8.0-arm64-netinst.iso",
            .checksum_url = "https://cdimage.debian.org/debian-cd/current/arm64/iso-cd/SHA256SUMS",
            .checksum_algo = .sha256,
            .estimated_size_mb = 620,
        },
    },
    .{
        .id = "debian-12",
        .aliases = &.{"bookworm"},
        .display_name = "Debian 12 (Bookworm)",
        .summary = "Debian 12 stable ARM64 (official cloud image + netinst ISO)",
        .default_cpus = 2,
        .default_memory_mb = 2048,
        .default_disk_gb = 32,
        .mesa_opengl43_ready = false,
        .terminal_only_default = false,
        .cloud = .{
            .kind = .cloud_qcow2,
            .url = "https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-arm64.qcow2",
            .filename = "debian-12-genericcloud-arm64.qcow2",
            .checksum_url = "https://cloud.debian.org/images/cloud/bookworm/latest/SHA512SUMS",
            .checksum_algo = .sha512,
            .estimated_size_mb = 310,
        },
        .iso = .{
            .kind = .installer_iso,
            .url = "https://cdimage.debian.org/cdimage/archive/12.13.0/arm64/iso-cd/debian-12.13.0-arm64-netinst.iso",
            .filename = "debian-12.13.0-arm64-netinst.iso",
            .checksum_url = "https://cdimage.debian.org/cdimage/archive/12.13.0/arm64/iso-cd/SHA256SUMS",
            .checksum_algo = .sha256,
            .estimated_size_mb = 530,
        },
    },
    .{
        .id = "arch",
        .aliases = &.{ "archlinux", "archlinuxarm" },
        .display_name = "Arch Linux ARM",
        .summary = "Rolling Arch Linux ARM64 UEFI installer (Archboot, Mesa >= 25.2)",
        .default_cpus = 4,
        .default_memory_mb = 4096,
        .default_disk_gb = 32,
        .mesa_opengl43_ready = true,
        .terminal_only_default = false,
        .cloud = null,
        .iso = .{
            .kind = .installer_iso,
            .url = "https://release.archboot.com/aarch64/latest/iso/",
            .filename = "archboot-aarch64-latest.iso",
            .checksum_url = null,
            .checksum_algo = .none,
            .estimated_size_mb = 980,
        },
    },
    .{
        .id = "nixos",
        .aliases = &.{ "nixos-25.05", "nix" },
        .display_name = "NixOS 25.05",
        .summary = "Declarative NixOS ARM64 installer ISO (minimal / graphical)",
        .default_cpus = 4,
        .default_memory_mb = 4096,
        .default_disk_gb = 40,
        .mesa_opengl43_ready = true,
        .terminal_only_default = false,
        .cloud = null,
        .iso = .{
            .kind = .installer_iso,
            .url = "https://channels.nixos.org/nixos-25.05/latest-nixos-minimal-aarch64-linux.iso",
            .filename = "latest-nixos-minimal-aarch64-linux.iso",
            .checksum_url = "https://channels.nixos.org/nixos-25.05/latest-nixos-minimal-aarch64-linux.iso.sha256",
            .checksum_algo = .sha256,
            .estimated_size_mb = 1100,
        },
    },
    .{
        .id = "alpine",
        .aliases = &.{ "alpine-linux", "alpine-3.21" },
        .display_name = "Alpine Linux 3.21",
        .summary = "Lightweight terminal-first ARM64 Linux (cloud image + virt ISO)",
        .default_cpus = 2,
        .default_memory_mb = 2048,
        .default_disk_gb = 16,
        .mesa_opengl43_ready = false,
        .terminal_only_default = true,
        .default_shell = "/bin/ash",
        .use_eth0_network_config = true,
        .cloud = .{
            .kind = .cloud_qcow2,
            .url = "https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/cloud/alpine-3.21.10-aarch64-uefi-cloudinit-r0.qcow2",
            .filename = "alpine-3.21.10-aarch64-uefi-cloudinit-r0.qcow2",
            .checksum_url = null,
            .checksum_algo = .none,
            .estimated_size_mb = 95,
        },
        .iso = .{
            .kind = .installer_iso,
            .url = "https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/aarch64/alpine-virt-3.21.3-aarch64.iso",
            .filename = "alpine-virt-3.21.3-aarch64.iso",
            .checksum_url = "https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/aarch64/alpine-virt-3.21.3-aarch64.iso.sha256",
            .checksum_algo = .sha256,
            .estimated_size_mb = 76,
        },
    },
    .{
        .id = "opensuse",
        .aliases = &.{ "tumbleweed", "opensuse-tumbleweed" },
        .display_name = "openSUSE Tumbleweed",
        .summary = "Rolling openSUSE Tumbleweed ARM64 with Mesa >= 25.2 (Cloud + DVD ISO)",
        .default_cpus = 4,
        .default_memory_mb = 4096,
        .default_disk_gb = 32,
        .mesa_opengl43_ready = true,
        .terminal_only_default = false,
        .cloud = .{
            .kind = .cloud_qcow2,
            .url = "https://download.opensuse.org/ports/aarch64/tumbleweed/appliances/openSUSE-Tumbleweed-Minimal-VM.aarch64-Cloud.qcow2",
            .filename = "openSUSE-Tumbleweed-Minimal-VM.aarch64-Cloud.qcow2",
            .checksum_url = "https://download.opensuse.org/ports/aarch64/tumbleweed/appliances/openSUSE-Tumbleweed-Minimal-VM.aarch64-Cloud.qcow2.sha256",
            .checksum_algo = .sha256,
            .estimated_size_mb = 380,
        },
        .iso = .{
            .kind = .installer_iso,
            .url = "https://download.opensuse.org/ports/aarch64/tumbleweed/iso/openSUSE-Tumbleweed-DVD-aarch64-Current.iso",
            .filename = "openSUSE-Tumbleweed-DVD-aarch64-Current.iso",
            .checksum_url = "https://download.opensuse.org/ports/aarch64/tumbleweed/iso/openSUSE-Tumbleweed-DVD-aarch64-Current.iso.sha256",
            .checksum_algo = .sha256,
            .estimated_size_mb = 4400,
        },
    },
};

pub const DownloadError = error{
    InsecureUrl,
    DownloadFailed,
    ChecksumMismatch,
    ChecksumNotFound,
    NoHomeDir,
    ImageNotAvailable,
    DirectoryResolveFailed,
} || Allocator.Error || std.Io.File.OpenError || std.Io.File.ReadStreamingError ||
    std.Io.Dir.CreateDirPathError;

/// Find a distro by canonical ID or alias (ASCII case-insensitive).
pub fn find(query: []const u8) ?*const Distro {
    for (&catalog) |*d| {
        if (std.ascii.eqlIgnoreCase(d.id, query)) return d;
        for (d.aliases) |alias| {
            if (std.ascii.eqlIgnoreCase(alias, query)) return d;
        }
    }
    return null;
}

/// Shared image cache directory (reuses Bobrvm.app BaseImages cache on macOS).
pub fn imageCacheDir(alloc: Allocator) ![]u8 {
    const home = std.mem.span(std.c.getenv("HOME") orelse return error.NoHomeDir);
    if (builtin.os.tag == .macos) {
        return std.fs.path.join(alloc, &.{
            home,
            "Library",
            "Application Support",
            "Bobrvm",
            "BaseImages",
        });
    }
    return std.fs.path.join(alloc, &.{ home, ".cache", "bobrvm", "images" });
}

/// Directory for CLI-provisioned VM disks and cloud-init seed ISOs.
pub fn cliImagesDir(alloc: Allocator) ![]u8 {
    const home = std.mem.span(std.c.getenv("HOME") orelse return error.NoHomeDir);
    return std.fs.path.join(alloc, &.{ home, ".config", "bobrvm", "disks" });
}

/// Cache directory for direct-boot artifacts extracted once per base cloud image.
pub fn bootCacheDir(alloc: Allocator, base_image_filename: []const u8) ![]u8 {
    const cache_dir = try imageCacheDir(alloc);
    defer alloc.free(cache_dir);
    const base = std.fs.path.basename(base_image_filename);
    const leaf = try std.fmt.allocPrint(alloc, "{s}.boot", .{base});
    defer alloc.free(leaf);
    return std.fs.path.join(alloc, &.{ cache_dir, "boot", leaf });
}

/// Per-VM directory holding its own copy of direct-boot kernel and initrd.
pub fn vmBootDir(alloc: Allocator, vm_name: []const u8) ![]u8 {
    const disks_dir = try cliImagesDir(alloc);
    defer alloc.free(disks_dir);
    const leaf = try std.fmt.allocPrint(alloc, "{s}.boot", .{vm_name});
    defer alloc.free(leaf);
    return std.fs.path.join(alloc, &.{ disks_dir, leaf });
}

/// Prepare direct-kernel boot artifacts (`Image`, `initrd`, tuned `cmdline`) for
/// a newly provisioned cloud VM. Uses a per-base-image cache so decompression
/// happens once per cloud image, then copies isolated artifacts into the VM's
/// own boot directory.
pub fn prepareDirectBootForVm(
    alloc: Allocator,
    vm_name: []const u8,
    base_image_path: []const u8,
    vm_disk_path: []const u8,
) !boot_extract.ExtractedBoot {
    const base_cache = try bootCacheDir(alloc, base_image_path);
    defer alloc.free(base_cache);
    const vm_dir = try vmBootDir(alloc, vm_name);
    defer alloc.free(vm_dir);
    return prepareDirectBootWithDirs(alloc, base_cache, vm_dir, base_image_path, vm_disk_path);
}

/// Testable implementation of cached direct-boot preparation with explicit dirs.
pub fn prepareDirectBootWithDirs(
    alloc: Allocator,
    base_cache_dir: []const u8,
    vm_boot_dir: []const u8,
    base_image_path: []const u8,
    vm_disk_path: []const u8,
) !boot_extract.ExtractedBoot {
    if (try loadCachedDirectBoot(alloc, base_cache_dir, vm_boot_dir, base_image_path)) |cached| {
        return cached;
    }

    var extracted = try boot_extract.extractFromRawImage(alloc, vm_disk_path, .{
        .output_dir = vm_boot_dir,
        .overwrite = true,
    });
    errdefer extracted.deinit(alloc);

    // Best-effort populate base image cache for zero-decompression reuse.
    populateBaseBootCache(alloc, base_cache_dir, &extracted) catch {};
    return extracted;
}

fn loadCachedDirectBoot(
    alloc: Allocator,
    base_cache_dir: []const u8,
    vm_boot_dir: []const u8,
    base_image_path: []const u8,
) !?boot_extract.ExtractedBoot {
    const cached_kernel = try std.fs.path.join(alloc, &.{ base_cache_dir, "Image" });
    defer alloc.free(cached_kernel);
    const cached_cmdline = try std.fs.path.join(alloc, &.{ base_cache_dir, "cmdline.txt" });
    defer alloc.free(cached_cmdline);
    const cached_initrd = try std.fs.path.join(alloc, &.{ base_cache_dir, "initrd" });
    defer alloc.free(cached_initrd);

    if (!fileExists(cached_kernel) or !fileExists(cached_cmdline)) return null;
    if (isFileNewer(base_image_path, cached_cmdline)) return null;

    const io = global.io();
    const cmd_file = std.Io.Dir.openFileAbsolute(io, cached_cmdline, .{ .mode = .read_only }) catch
        return null;
    defer cmd_file.close(io);
    const raw_cmd = file_compat.readToEndAlloc(cmd_file, alloc, 16 * 1024) catch return null;
    defer alloc.free(raw_cmd);
    const trimmed_cmd = std.mem.trim(u8, raw_cmd, " \t\r\n");
    if (trimmed_cmd.len == 0) return null;

    try std.Io.Dir.cwd().createDirPath(io, vm_boot_dir);

    const vm_kernel = try std.fs.path.join(alloc, &.{ vm_boot_dir, "Image" });
    errdefer alloc.free(vm_kernel);
    const kernel_size = copyFileOverwrite(cached_kernel, vm_kernel) catch return null;

    var vm_initrd: ?[]u8 = null;
    var initrd_size: u64 = 0;
    errdefer if (vm_initrd) |p| alloc.free(p);
    if (fileExists(cached_initrd)) {
        const dst_initrd = try std.fs.path.join(alloc, &.{ vm_boot_dir, "initrd" });
        errdefer alloc.free(dst_initrd);
        initrd_size = copyFileOverwrite(cached_initrd, dst_initrd) catch return null;
        vm_initrd = dst_initrd;
    }

    return .{
        .kernel_path = vm_kernel,
        .initrd_path = vm_initrd,
        .cmdline = try alloc.dupe(u8, trimmed_cmd),
        .kernel_format = .raw_arm64_image,
        .kernel_size_bytes = kernel_size,
        .initrd_size_bytes = initrd_size,
        .boot_partition_index = 0,
        .root_spec_kind = .ext4_uuid,
    };
}

fn populateBaseBootCache(
    alloc: Allocator,
    base_cache_dir: []const u8,
    extracted: *const boot_extract.ExtractedBoot,
) !void {
    const io = global.io();
    try std.Io.Dir.cwd().createDirPath(io, base_cache_dir);

    const dst_kernel = try std.fs.path.join(alloc, &.{ base_cache_dir, "Image" });
    defer alloc.free(dst_kernel);
    _ = try copyFileOverwrite(extracted.kernel_path, dst_kernel);

    const dst_initrd = try std.fs.path.join(alloc, &.{ base_cache_dir, "initrd" });
    defer alloc.free(dst_initrd);
    if (extracted.initrd_path) |src_initrd| {
        _ = try copyFileOverwrite(src_initrd, dst_initrd);
    } else if (fileExists(dst_initrd)) {
        std.Io.Dir.deleteFileAbsolute(io, dst_initrd) catch {};
    }

    const dst_cmd = try std.fs.path.join(alloc, &.{ base_cache_dir, "cmdline.txt" });
    defer alloc.free(dst_cmd);
    const f = try std.Io.Dir.createFileAbsolute(io, dst_cmd, .{ .truncate = true });
    defer f.close(io);
    try f.writePositionalAll(io, extracted.cmdline, 0);
    try f.writePositionalAll(io, "\n", extracted.cmdline.len);
    try f.sync(io);
}

fn copyFileOverwrite(src_path: []const u8, dst_path: []const u8) !u64 {
    const io = global.io();
    const src = try std.Io.Dir.openFileAbsolute(io, src_path, .{ .mode = .read_only });
    defer src.close(io);
    const dst = try std.Io.Dir.createFileAbsolute(io, dst_path, .{ .truncate = true });
    defer dst.close(io);

    const total_len = try src.length(io);
    var buf: [65536]u8 = undefined;
    var offset: u64 = 0;
    while (offset < total_len) {
        const chunk: usize = @intCast(@min(@as(u64, buf.len), total_len - offset));
        const n = try src.readPositionalAll(io, buf[0..chunk], offset);
        if (n == 0) break;
        try dst.writePositionalAll(io, buf[0..n], offset);
        offset += n;
    }
    try dst.sync(io);
    return offset;
}

fn isFileNewer(candidate_path: []const u8, reference_path: []const u8) bool {
    const io = global.io();
    const c_file = std.Io.Dir.openFileAbsolute(io, candidate_path, .{ .mode = .read_only }) catch
        return false;
    defer c_file.close(io);
    const r_file = std.Io.Dir.openFileAbsolute(io, reference_path, .{ .mode = .read_only }) catch
        return true;
    defer r_file.close(io);
    const c_stat = c_file.stat(io) catch return false;
    const r_stat = r_file.stat(io) catch return true;
    return c_stat.mtime.nanoseconds > r_stat.mtime.nanoseconds;
}

/// Parse a SHA-256 or SHA-512 hex digest for `filename` from standard checksum files:
/// - GNU format: `<hex>  <filename>` or `<hex> *<filename>`
/// - BSD/Fedora format: `SHA256 (<filename>) = <hex>`
/// - Single-digest `.sha256` file: `<hex>` (possibly followed by filename)
pub fn parseChecksumManifest(
    manifest: []const u8,
    filename: []const u8,
    algo: ChecksumAlgo,
) ?[]const u8 {
    const expected_len = algo.hexLen();
    if (expected_len == 0) return null;

    var lines = std.mem.splitScalar(u8, manifest, '\n');
    var sole_digest: ?[]const u8 = null;
    var non_comment_lines: usize = 0;

    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        non_comment_lines += 1;

        // BSD / Fedora format: "SHA256 (filename) = <hex>"
        if (std.mem.indexOf(u8, line, ") = ")) |eq_pos| {
            if (std.mem.indexOfScalar(u8, line, '(')) |open_pos| {
                if (open_pos < eq_pos) {
                    const entry_name = line[open_pos + 1 .. eq_pos];
                    const digest = std.mem.trim(u8, line[eq_pos + 4 ..], " \t");
                    if (isValidHex(digest, expected_len) and
                        (std.mem.eql(u8, entry_name, filename) or
                            std.mem.endsWith(u8, entry_name, filename)))
                    {
                        return digest;
                    }
                }
            }
            continue;
        }

        // GNU format: "<hex>  <filename>" or "<hex> *<filename>" or bare "<hex>"
        const ws = std.mem.indexOfAny(u8, line, " \t");
        const token = if (ws) |i| line[0..i] else line;
        if (!isValidHex(token, expected_len)) continue;

        if (ws) |i| {
            const rest = std.mem.trimStart(u8, line[i..], " \t*");
            const base = std.fs.path.basename(rest);
            if (std.mem.eql(u8, rest, filename) or std.mem.eql(u8, base, filename)) {
                return token;
            }
        }
        if (sole_digest == null) sole_digest = token;
    }

    if (non_comment_lines == 1) return sole_digest;
    return null;
}

/// Compute SHA-256 or SHA-512 of a file and compare against `expected_hex`.
pub fn verifyFileChecksum(
    path: []const u8,
    expected_hex: []const u8,
    algo: ChecksumAlgo,
) !void {
    if (algo == .none) return;
    if (!isValidHex(expected_hex, algo.hexLen())) return error.ChecksumMismatch;

    const io = global.io();
    const file = if (std.fs.path.isAbsolute(path))
        try std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_only })
    else
        try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
    defer file.close(io);

    var buf: [65536]u8 = undefined;
    switch (algo) {
        .none => return,
        .sha256 => {
            var hasher = std.crypto.hash.sha2.Sha256.init(.{});
            while (true) {
                const n = file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
                    error.EndOfStream => break,
                    else => |e| return e,
                };
                if (n == 0) break;
                hasher.update(buf[0..n]);
            }
            var digest: [32]u8 = undefined;
            hasher.final(&digest);
            const hex = std.fmt.bytesToHex(digest, .lower);
            if (!std.ascii.eqlIgnoreCase(&hex, expected_hex)) return error.ChecksumMismatch;
        },
        .sha512 => {
            var hasher = std.crypto.hash.sha2.Sha512.init(.{});
            while (true) {
                const n = file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
                    error.EndOfStream => break,
                    else => |e| return e,
                };
                if (n == 0) break;
                hasher.update(buf[0..n]);
            }
            var digest: [64]u8 = undefined;
            hasher.final(&digest);
            const hex = std.fmt.bytesToHex(digest, .lower);
            if (!std.ascii.eqlIgnoreCase(&hex, expected_hex)) return error.ChecksumMismatch;
        },
    }
}

/// Download (resumable over HTTPS) and verify a distro image into the local cache.
/// Returns an owned path to the cached file.
pub fn ensureCachedImage(
    alloc: Allocator,
    spec: ImageSpec,
    environ: std.process.Environ,
) ![]u8 {
    if (!std.mem.startsWith(u8, spec.url, "https://")) return error.InsecureUrl;

    const cache_dir = try imageCacheDir(alloc);
    defer alloc.free(cache_dir);
    try std.Io.Dir.cwd().createDirPath(global.io(), cache_dir);

    var resolved_url_owned: ?[]u8 = null;
    defer if (resolved_url_owned) |u| alloc.free(u);

    var effective_url = spec.url;
    var effective_filename = spec.filename;
    var resolved_filename_owned: ?[]u8 = null;
    defer if (resolved_filename_owned) |f| alloc.free(f);

    // Support directory-index distros like Archboot latest/iso/.
    if (std.mem.endsWith(u8, spec.url, "/")) {
        const listing = try fetchHttpsText(alloc, environ, spec.url);
        defer alloc.free(listing);
        const match = findLatestIsoHref(listing) orelse return error.DirectoryResolveFailed;
        const base = std.fs.path.basename(match);
        resolved_filename_owned = try alloc.dupe(u8, base);
        effective_filename = resolved_filename_owned.?;
        resolved_url_owned = try std.fmt.allocPrint(alloc, "{s}{s}", .{ spec.url, base });
        effective_url = resolved_url_owned.?;
    }

    const dest_path = try std.fs.path.join(alloc, &.{ cache_dir, effective_filename });
    errdefer alloc.free(dest_path);

    if (fileExists(dest_path)) {
        log.info("using cached image {s}", .{dest_path});
        return dest_path;
    }

    const part_path = try std.fmt.allocPrint(alloc, "{s}.part", .{dest_path});
    defer alloc.free(part_path);

    log.info("downloading {s} -> {s}", .{ effective_url, dest_path });
    try runCurlDownload(alloc, environ, effective_url, part_path);

    if (spec.checksum_url) |cs_url| {
        if (spec.checksum_algo != .none) {
            log.info("verifying {s} checksum...", .{@tagName(spec.checksum_algo)});
            const manifest = try fetchHttpsText(alloc, environ, cs_url);
            defer alloc.free(manifest);
            const expected = parseChecksumManifest(
                manifest,
                effective_filename,
                spec.checksum_algo,
            ) orelse return error.ChecksumNotFound;
            verifyFileChecksum(part_path, expected, spec.checksum_algo) catch |err| {
                std.Io.Dir.deleteFileAbsolute(global.io(), part_path) catch {};
                return err;
            };
        }
    }

    const cwd = std.Io.Dir.cwd();
    try cwd.renamePreserve(part_path, cwd, dest_path, global.io());
    return dest_path;
}

/// Discover host SSH public keys (~/.ssh/id_ed25519.pub, id_ecdsa.pub, id_rsa.pub).
pub fn discoverHostSshPublicKeys(alloc: Allocator) ![][]u8 {
    const home = std.mem.span(std.c.getenv("HOME") orelse return &.{});
    const candidates = [_][]const u8{
        "id_ed25519.pub",
        "id_ecdsa.pub",
        "id_rsa.pub",
    };

    var keys: std.ArrayList([]u8) = .empty;
    errdefer {
        for (keys.items) |k| alloc.free(k);
        keys.deinit(alloc);
    }

    for (candidates) |name| {
        const path = try std.fs.path.join(alloc, &.{ home, ".ssh", name });
        defer alloc.free(path);
        const file = std.Io.Dir.openFileAbsolute(global.io(), path, .{ .mode = .read_only }) catch
            continue;
        defer file.close(global.io());
        const content = file_compat.readToEndAlloc(file, alloc, 16 * 1024) catch continue;
        defer alloc.free(content);
        const trimmed = std.mem.trim(u8, content, " \t\r\n");
        if (trimmed.len > 0) {
            try keys.append(alloc, try alloc.dupe(u8, trimmed));
        }
    }
    return keys.toOwnedSlice(alloc);
}

/// Locate an ARM64 UEFI firmware image (`QEMU_EFI.fd`) on the host if present.
pub fn discoverUefiFirmware(alloc: Allocator) !?[]u8 {
    if (std.c.getenv("BOBRVM_FIRMWARE")) |env_ptr| {
        const env_path = std.mem.span(env_ptr);
        if (env_path.len > 0 and fileExists(env_path)) {
            return try alloc.dupe(u8, env_path);
        }
    }

    const candidates = [_][]const u8{
        "/Applications/Bobrvm.app/Contents/Resources/QEMU_EFI.fd",
        "QEMU_EFI.fd",
        "macos/Resources/QEMU_EFI.fd",
        "/opt/homebrew/share/qemu/edk2-aarch64-code.fd",
        "/usr/share/AAVMF/AAVMF_CODE.fd",
    };

    for (candidates) |path| {
        if (fileExists(path)) {
            if (std.fs.path.isAbsolute(path)) {
                return try alloc.dupe(u8, path);
            }
            var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
            const n = std.Io.Dir.cwd().realPathFile(global.io(), path, &abs_buf) catch
                return try alloc.dupe(u8, path);
            return try alloc.dupe(u8, abs_buf[0..n]);
        }
    }
    return null;
}

/// Extract the first matching `-aarch64.iso` href from an HTML directory index.
pub fn findLatestIsoHref(html: []const u8) ?[]const u8 {
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, html, cursor, "href=\"")) |start| {
        const val_start = start + 6;
        const val_end = std.mem.indexOfScalarPos(u8, html, val_start, '"') orelse break;
        const href = html[val_start..val_end];
        if (std.mem.endsWith(u8, href, "-aarch64.iso") and
            std.mem.indexOf(u8, href, "latest") == null and
            std.mem.indexOf(u8, href, "local") == null)
        {
            return href;
        }
        cursor = val_end + 1;
    }
    // Fallback: any aarch64.iso href
    cursor = 0;
    while (std.mem.indexOfPos(u8, html, cursor, "href=\"")) |start| {
        const val_start = start + 6;
        const val_end = std.mem.indexOfScalarPos(u8, html, val_start, '"') orelse break;
        const href = html[val_start..val_end];
        if (std.mem.endsWith(u8, href, "aarch64.iso")) return href;
        cursor = val_end + 1;
    }
    return null;
}

fn runCurlDownload(
    alloc: Allocator,
    environ: std.process.Environ,
    url: []const u8,
    output_path: []const u8,
) !void {
    var io_impl = std.Io.Threaded.init(alloc, .{ .environ = environ });
    defer io_impl.deinit();
    const io = io_impl.io();

    const argv = [_][]const u8{
        "curl",
        "--fail",
        "--location",
        "--proto",
        "=https",
        "--continue-at",
        "-",
        "--retry",
        "3",
        "--progress-bar",
        "--output",
        output_path,
        url,
    };
    var child = try std.process.spawn(io, .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| if (code != 0) return error.DownloadFailed,
        else => return error.DownloadFailed,
    }
}

fn fetchHttpsText(
    alloc: Allocator,
    environ: std.process.Environ,
    url: []const u8,
) ![]u8 {
    if (!std.mem.startsWith(u8, url, "https://")) return error.InsecureUrl;

    var io_impl = std.Io.Threaded.init(alloc, .{ .environ = environ });
    defer io_impl.deinit();
    const io = io_impl.io();

    const result = try std.process.run(alloc, io, .{
        .argv = &.{
            "curl",
            "--silent",
            "--show-error",
            "--fail",
            "--location",
            "--proto",
            "=https",
            "--max-time",
            "30",
            url,
        },
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(16 * 1024),
    });
    defer alloc.free(result.stderr);
    errdefer alloc.free(result.stdout);

    switch (result.term) {
        .exited => |code| if (code != 0) return error.DownloadFailed,
        else => return error.DownloadFailed,
    }
    return result.stdout;
}

fn isValidHex(text: []const u8, expected_len: usize) bool {
    if (text.len != expected_len) return false;
    for (text) |ch| {
        const ok = (ch >= '0' and ch <= '9') or
            (ch >= 'a' and ch <= 'f') or
            (ch >= 'A' and ch <= 'F');
        if (!ok) return false;
    }
    return true;
}

pub fn fileExists(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    if (path.len == 0 or path.len >= buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return std.c.access(buf[0..path.len :0].ptr, 0) == 0;
}

// ============================================================================
// Unit Tests
// ============================================================================

test "distro: catalog covers all major ARM64 distros and resolves aliases" {
    try std.testing.expect(catalog.len >= 9);

    const ubuntu = find("ubuntu").?;
    try std.testing.expectEqualStrings("ubuntu", ubuntu.id);
    try std.testing.expectEqual(ubuntu, find("UBUNTU-24.04").?);
    try std.testing.expectEqual(Mode.cloud, ubuntu.defaultMode());
    try std.testing.expect(ubuntu.cloud != null);
    try std.testing.expect(ubuntu.iso != null);

    const ubuntu_latest = find("ubuntu-25.10").?;
    try std.testing.expect(ubuntu_latest.mesa_opengl43_ready);
    try std.testing.expectEqual(ubuntu_latest, find("ubuntu-latest").?);

    const fedora = find("fedora").?;
    try std.testing.expect(fedora.mesa_opengl43_ready);
    try std.testing.expect(fedora.cloud != null);
    try std.testing.expect(fedora.iso != null);

    try std.testing.expectEqualStrings("debian", find("trixie").?.id);
    try std.testing.expectEqualStrings("debian-12", find("bookworm").?.id);
    try std.testing.expectEqualStrings("arch", find("archlinux").?.id);
    try std.testing.expectEqualStrings("nixos", find("nix").?.id);
    const alpine = find("alpine-linux").?;
    try std.testing.expectEqualStrings("alpine", alpine.id);
    try std.testing.expectEqualStrings("/bin/ash", alpine.default_shell.?);
    try std.testing.expectEqualStrings("/bin/bash", ubuntu.default_shell.?);
    try std.testing.expectEqualStrings("/bin/bash", fedora.default_shell.?);
    try std.testing.expectEqualStrings("opensuse", find("tumbleweed").?.id);
    try std.testing.expectEqual(@as(?*const Distro, null), find("nonexistent-os"));

    // All URLs must use HTTPS.
    for (catalog) |d| {
        if (d.cloud) |img| {
            try std.testing.expect(std.mem.startsWith(u8, img.url, "https://"));
            if (img.checksum_url) |cs| {
                try std.testing.expect(std.mem.startsWith(u8, cs, "https://"));
            }
        }
        if (d.iso) |img| {
            try std.testing.expect(std.mem.startsWith(u8, img.url, "https://"));
            if (img.checksum_url) |cs| {
                try std.testing.expect(std.mem.startsWith(u8, cs, "https://"));
            }
        }
    }
}

test "distro: parseChecksumManifest parses GNU, BSD/Fedora, and single-line formats" {
    const hash_a = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const hash_b = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";

    const gnu_manifest =
        "# comment\n" ++
        hash_a ++ " *ubuntu-24.04-server-cloudimg-arm64.img\n" ++
        hash_b ++ "  other-image.img\n";
    try std.testing.expectEqualStrings(
        hash_a,
        parseChecksumManifest(gnu_manifest, "ubuntu-24.04-server-cloudimg-arm64.img", .sha256).?,
    );

    const bsd_manifest =
        "SHA256 (Fedora-Cloud-Base-Generic-42-1.1.aarch64.qcow2) = " ++ hash_b ++ "\n";
    try std.testing.expectEqualStrings(
        hash_b,
        parseChecksumManifest(
            bsd_manifest,
            "Fedora-Cloud-Base-Generic-42-1.1.aarch64.qcow2",
            .sha256,
        ).?,
    );

    const single_manifest = hash_a ++ "  latest-nixos-minimal-aarch64-linux.iso\n";
    try std.testing.expectEqualStrings(
        hash_a,
        parseChecksumManifest(single_manifest, "other-name.iso", .sha256).?,
    );
}

test "distro: verifyFileChecksum validates SHA-256 and detects corruption" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        const f = try tmp.dir.createFile(io, "sample.bin", .{});
        defer f.close(io);
        try f.writePositionalAll(io, "hello bobrvm", 0);
    }

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const path = try std.fs.path.join(alloc, &.{ dir_buf[0..dir_len], "sample.bin" });
    defer alloc.free(path);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("hello bobrvm");
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);

    try verifyFileChecksum(path, &hex, .sha256);

    var bad_hex = hex;
    bad_hex[0] = if (bad_hex[0] == '0') '1' else '0';
    try std.testing.expectError(error.ChecksumMismatch, verifyFileChecksum(path, &bad_hex, .sha256));
}

test "distro: findLatestIsoHref extracts Archboot aarch64 ISO link" {
    const html =
        \\<a href="/aarch64/latest/iso/archboot-2026.12.31-02.31-7.4.0-4-aarch64-ARCH-aarch64.iso">iso</a>
        \\<a href="/aarch64/latest/iso/archboot-2026.12.31-02.31-7.4.0-4-aarch64-ARCH-latest-aarch64.iso">latest</a>
    ;
    try std.testing.expectEqualStrings(
        "/aarch64/latest/iso/archboot-2026.12.31-02.31-7.4.0-4-aarch64-ARCH-aarch64.iso",
        findLatestIsoHref(html).?,
    );
}

test "distro: prepareDirectBootWithDirs caches and reuses extracted boot artifacts" {
    const alloc = std.testing.allocator;
    const io = global.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const root = dir_buf[0..dir_len];

    const base_img = try std.fs.path.join(alloc, &.{ root, "base.img" });
    defer alloc.free(base_img);
    const base_cache = try std.fs.path.join(alloc, &.{ root, "cache.boot" });
    defer alloc.free(base_cache);
    const vm1_dir = try std.fs.path.join(alloc, &.{ root, "vm1.boot" });
    defer alloc.free(vm1_dir);
    const vm2_dir = try std.fs.path.join(alloc, &.{ root, "vm2.boot" });
    defer alloc.free(vm2_dir);

    {
        const f = try std.Io.Dir.createFileAbsolute(io, base_img, .{});
        defer f.close(io);
        try f.writePositionalAll(io, "placeholder-base", 0);
    }

    // Seed a valid base cache and verify cache hit copies isolated per-VM files
    // without touching the disk image (even when vm_disk_path is non-GPT).
    try std.Io.Dir.cwd().createDirPath(io, base_cache);
    const kpath = try std.fs.path.join(alloc, &.{ base_cache, "Image" });
    defer alloc.free(kpath);
    const ipath = try std.fs.path.join(alloc, &.{ base_cache, "initrd" });
    defer alloc.free(ipath);
    const cpath = try std.fs.path.join(alloc, &.{ base_cache, "cmdline.txt" });
    defer alloc.free(cpath);
    {
        const kf = try std.Io.Dir.createFileAbsolute(io, kpath, .{});
        defer kf.close(io);
        try kf.writePositionalAll(io, "cached-image-bytes", 0);
        const ifile = try std.Io.Dir.createFileAbsolute(io, ipath, .{});
        defer ifile.close(io);
        try ifile.writePositionalAll(io, "cached-initrd-bytes", 0);
        const cf = try std.Io.Dir.createFileAbsolute(io, cpath, .{});
        defer cf.close(io);
        try cf.writePositionalAll(io, "root=UUID=1111 rw console=ttyAMA0 ds=nocloud\n", 0);
    }

    var boot1 = try prepareDirectBootWithDirs(alloc, base_cache, vm1_dir, base_img, base_img);
    defer boot1.deinit(alloc);
    try std.testing.expect(std.mem.endsWith(u8, boot1.kernel_path, "vm1.boot/Image"));
    try std.testing.expect(std.mem.endsWith(u8, boot1.initrd_path.?, "vm1.boot/initrd"));
    try std.testing.expectEqualStrings(
        "root=UUID=1111 rw console=ttyAMA0 ds=nocloud",
        boot1.cmdline,
    );
    try std.testing.expect(fileExists(boot1.kernel_path));
    try std.testing.expect(fileExists(boot1.initrd_path.?));

    // Cache miss on an unsupported raw disk propagates error.UnsupportedLayout.
    const empty_cache = try std.fs.path.join(alloc, &.{ root, "empty.boot" });
    defer alloc.free(empty_cache);
    try std.testing.expectError(
        error.UnsupportedLayout,
        prepareDirectBootWithDirs(alloc, empty_cache, vm2_dir, base_img, base_img),
    );
}
