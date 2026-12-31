//! Pure-Zig ISO9660 + Joliet + Rock Ridge NoCloud (`cidata`) seed ISO generator.
//!
//! Produces a standards-compliant ECMA-119 ISO9660 image with volume label
//! `cidata` (plus a Joliet Level 3 Supplementary Volume Descriptor and Rock
//! Ridge `SP`/`NM` System Use entries so lowercase hyphenated filenames such as
//! `meta-data`, `user-data`, and `network-config` mount identically on Linux
//! and macOS with zero external dependencies).

const std = @import("std");
const Allocator = std.mem.Allocator;

const global = @import("../global.zig");

pub const SECTOR_SIZE: usize = 2048;
pub const DEFAULT_VOLUME_LABEL: []const u8 = "cidata";
pub const GUEST_TOOLS_SCRIPT: []const u8 = @embedFile("../guest_tools/install-guest-tools.sh");

const MAX_FILES: usize = 32;
const MAX_VOLUME_LABEL_BYTES: usize = 32;
const MAX_FILENAME_BYTES: usize = 64;

const PVD_LBA: u32 = 16;
const SVD_LBA: u32 = 17;
const TERM_LBA: u32 = 18;
const PRIMARY_L_PATH_LBA: u32 = 19;
const PRIMARY_M_PATH_LBA: u32 = 20;
const PRIMARY_ROOT_LBA: u32 = 21;
const JOLIET_L_PATH_LBA: u32 = 22;
const JOLIET_M_PATH_LBA: u32 = 23;
const JOLIET_ROOT_LBA: u32 = 24;
const FIRST_DATA_LBA: u32 = 25;

pub const IsoFile = struct {
    name: []const u8,
    contents: []const u8,
};

pub const CloudInitConfig = struct {
    instance_id: []const u8,
    hostname: []const u8,
    username: []const u8,
    /// Login shell path (e.g. "/bin/bash", "/bin/ash"). When null, cloud-init uses distro default.
    shell: ?[]const u8 = null,
    /// Plaintext password for initial login; omit for SSH-key-only login.
    password: ?[]const u8 = null,
    ssh_authorized_keys: []const []const u8 = &.{},
    enable_shared_folder: bool = true,
    shared_mount_point: []const u8 = "/mnt/shared",
    install_guest_tools: bool = true,
    enable_venus_shim: bool = false,
    /// Skip desktop-only guest tools (such as spice-vdagent) on headless/terminal-only VMs.
    headless: bool = true,
    /// Emit ENI-compatible `eth0` DHCP config without wildcard `id0`/`id1` keys (Alpine Linux).
    use_eth0_network_config: bool = false,
};

pub const Error = error{
    InvalidVolumeLabel,
    InvalidFilename,
    TooManyFiles,
    DirectoryOverflow,
    FileTooLarge,
    InvalidUsername,
    InvalidHostname,
    InvalidMountPoint,
} || Allocator.Error || std.Io.File.OpenError || std.Io.File.WritePositionalError ||
    std.Io.File.SyncError;

/// Generate NoCloud `meta-data` YAML. Caller owns returned slice.
pub fn generateMetaData(alloc: Allocator, cfg: CloudInitConfig) Error![]u8 {
    try validateHostname(cfg.hostname);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    try out.appendSlice(alloc, "instance-id: ");
    try appendYamlSingleQuoted(&out, alloc, cfg.instance_id);
    try out.appendSlice(alloc, "\nlocal-hostname: ");
    try appendYamlSingleQuoted(&out, alloc, cfg.hostname);
    try out.append(alloc, '\n');

    return out.toOwnedSlice(alloc);
}

/// Generate NoCloud `network-config` (version 2 IPv4-only DHCP across virtio NIC names,
/// or ENI-compatible `eth0` DHCP when `cfg.use_eth0_network_config` is set).
pub fn generateNetworkConfig(alloc: Allocator, cfg: CloudInitConfig) Allocator.Error![]u8 {
    if (cfg.use_eth0_network_config) {
        const alpine_content =
            \\version: 2
            \\ethernets:
            \\  eth0:
            \\    dhcp4: true
            \\    dhcp6: false
            \\    accept-ra: false
            \\
        ;
        return alloc.dupe(u8, alpine_content);
    }
    const content =
        \\version: 2
        \\ethernets:
        \\  id0:
        \\    match:
        \\      name: "en*"
        \\    dhcp4: true
        \\    dhcp6: false
        \\    accept-ra: false
        \\    optional: true
        \\  eth0:
        \\    match:
        \\      name: "eth*"
        \\    dhcp4: true
        \\    dhcp6: false
        \\    accept-ra: false
        \\    optional: true
        \\
    ;
    return alloc.dupe(u8, content);
}

const FASTBOOT_SCRIPT_YAML =
    \\      #!/bin/sh
    \\      set -eu
    \\      if [ -f /etc/default/grub ]; then
    \\        for kv in GRUB_TIMEOUT=0 GRUB_TIMEOUT_STYLE=hidden GRUB_RECORDFAIL_TIMEOUT=0; do
    \\          k="${kv%%=*}"
    \\          if grep -q "^[[:space:]]*#*${k}=" /etc/default/grub 2>/dev/null; then
    \\            sed -i "s/^[[:space:]]*#*${k}=.*/${kv}/" /etc/default/grub 2>/dev/null || true
    \\          else
    \\            printf '%s\n' "$kv" >>/etc/default/grub
    \\          fi
    \\        done
    \\      fi
    \\      if [ -d /etc/default/grub.d ]; then
    \\        printf 'GRUB_TIMEOUT=0\nGRUB_TIMEOUT_STYLE=hidden\nGRUB_RECORDFAIL_TIMEOUT=0\n' \
    \\          >/etc/default/grub.d/99-bobrvm-fastboot.cfg
    \\      fi
    \\      for cfg in /boot/grub/grub.cfg /boot/grub2/grub.cfg /boot/efi/EFI/*/grub.cfg; do
    \\        if [ -f "$cfg" ]; then
    \\          sed -i \
    \\            -e 's/^\([[:space:]]*set[[:space:]][[:space:]]*timeout=\).*/\10/' \
    \\            -e 's/^\([[:space:]]*timeout=\).*/\10/' \
    \\            -e 's/^\([[:space:]]*set[[:space:]][[:space:]]*timeout_style=\).*/\1hidden/' \
    \\            -e 's/^\([[:space:]]*timeout_style=\).*/\1hidden/' \
    \\            "$cfg" 2>/dev/null || true
    \\        fi
    \\      done
    \\      for cfg in /boot/extlinux.conf /boot/syslinux/syslinux.cfg /boot/syslinux.cfg; do
    \\        if [ -f "$cfg" ]; then
    \\          sed -i \
    \\            -e 's/^[[:space:]]*[Tt][Ii][Mm][Ee][Oo][Uu][Tt][[:space:]].*/TIMEOUT 1/' \
    \\            -e 's/^[[:space:]]*[Pp][Rr][Oo][Mm][Pp][Tt][[:space:]].*/PROMPT 0/' \
    \\            "$cfg" 2>/dev/null || true
    \\        fi
    \\      done
    \\      for cfg in /boot/efi/loader/loader.conf /boot/loader/loader.conf; do
    \\        if [ -f "$cfg" ]; then
    \\          sed -i 's/^[[:space:]]*timeout[[:space:]].*/timeout 0/' "$cfg" 2>/dev/null || true
    \\        fi
    \\      done
    \\      if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    \\        for u in systemd-networkd-wait-online.service NetworkManager-wait-online.service; do
    \\          if [ -e "/usr/lib/systemd/system/$u" ] || [ -e "/lib/systemd/system/$u" ] ||
    \\            [ -e "/etc/systemd/system/$u" ]; then
    \\            systemctl mask "$u" >/dev/null 2>&1 || systemctl disable "$u" >/dev/null 2>&1 || true
    \\          fi
    \\        done
    \\      fi
    \\      if command -v doas >/dev/null 2>&1 || [ -d /etc/doas.d ]; then
    \\        mkdir -p /etc/doas.d
    \\        printf 'permit nopass :wheel\n' >/etc/doas.d/bobrvm.conf
    \\        chmod 0640 /etc/doas.d/bobrvm.conf || true
    \\      fi
    \\      if [ -f /etc/dhcpcd.conf ] || [ -f /etc/alpine-release ]; then
    \\        touch /etc/dhcpcd.conf 2>/dev/null || true
    \\        for opt in noarp ipv4only noipv6rs noipv4ll nodelay background; do
    \\          grep -q "^${opt}$" /etc/dhcpcd.conf 2>/dev/null || printf '%s\n' "$opt" >>/etc/dhcpcd.conf
    \\        done
    \\      fi
    \\      if [ -f /etc/rc.conf ] && command -v rc-update >/dev/null 2>&1; then
    \\        if grep -q '^[[:space:]]*#*rc_parallel=' /etc/rc.conf 2>/dev/null; then
    \\          sed -i 's/^[[:space:]]*#*rc_parallel=.*/rc_parallel="YES"/' /etc/rc.conf 2>/dev/null || true
    \\        else
    \\          printf 'rc_parallel="YES"\n' >>/etc/rc.conf
    \\        fi
    \\      fi
    \\
;

const DISABLE_CLOUD_INIT_CMD =
    "  - [sh, -c, 'mkdir -p /etc/cloud && touch /etc/cloud/cloud-init.disabled; " ++
    "if command -v rc-update >/dev/null 2>&1; then " ++
    "for s in cloud-init-local cloud-init cloud-config cloud-final; do " ++
    "rc-update del \"$s\" boot >/dev/null 2>&1 || true; " ++
    "rc-update del \"$s\" default >/dev/null 2>&1 || true; " ++
    "done; fi']\n";

/// Generate NoCloud `#cloud-config` `user-data` YAML. Caller owns returned slice.
pub fn generateUserData(alloc: Allocator, cfg: CloudInitConfig) Error![]u8 {
    try validateUsername(cfg.username);
    try validateHostname(cfg.hostname);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    try out.appendSlice(alloc, "#cloud-config\nhostname: ");
    try appendYamlSingleQuoted(&out, alloc, cfg.hostname);
    try out.appendSlice(alloc, "\nmanage_etc_hosts: true\n");
    try out.appendSlice(alloc, "growpart:\n  mode: auto\n  devices: ['/']\n");
    try out.appendSlice(alloc, "resize_rootfs: true\n");
    try out.appendSlice(alloc, "ssh_genkeytypes: [ed25519]\n");
    try out.appendSlice(alloc, "ssh_pwauth: ");
    try out.appendSlice(alloc, if (cfg.password != null) "true\n" else "false\n");

    try appendUserSection(&out, alloc, cfg);
    try appendWriteFilesSection(&out, alloc, cfg);
    try appendRuncmdSection(&out, alloc, cfg);

    return out.toOwnedSlice(alloc);
}

fn appendUserSection(out: *std.ArrayList(u8), alloc: Allocator, cfg: CloudInitConfig) Error!void {
    try out.appendSlice(alloc, "users:\n  - default\n  - name: ");
    try appendYamlSingleQuoted(out, alloc, cfg.username);
    try out.appendSlice(alloc, "\n    groups: [sudo, wheel, adm, video, render]\n");
    try out.appendSlice(alloc, "    sudo: ALL=(ALL) NOPASSWD:ALL\n");
    if (cfg.shell) |shell_path| {
        try validateMountPoint(shell_path);
        try out.appendSlice(alloc, "    shell: ");
        try appendYamlSingleQuoted(out, alloc, shell_path);
        try out.append(alloc, '\n');
    }
    try out.appendSlice(alloc, "    lock_passwd: ");
    try out.appendSlice(alloc, if (cfg.password != null) "false\n" else "true\n");

    if (cfg.ssh_authorized_keys.len > 0) {
        try out.appendSlice(alloc, "    ssh_authorized_keys:\n");
        for (cfg.ssh_authorized_keys) |raw_key| {
            const key = std.mem.trim(u8, raw_key, " \t\r\n");
            if (key.len == 0) continue;
            try out.appendSlice(alloc, "      - ");
            try appendYamlSingleQuoted(out, alloc, key);
            try out.append(alloc, '\n');
        }
    }

    if (cfg.password) |pwd| {
        const pair = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ cfg.username, pwd });
        defer alloc.free(pair);
        try out.appendSlice(alloc, "chpasswd:\n  expire: false\n  list:\n    - ");
        try appendYamlSingleQuoted(out, alloc, pair);
        try out.append(alloc, '\n');
    }
}

fn appendWriteFilesSection(
    out: *std.ArrayList(u8),
    alloc: Allocator,
    cfg: CloudInitConfig,
) Allocator.Error!void {
    try out.appendSlice(alloc, "write_files:\n");
    try out.appendSlice(alloc, "  - path: /etc/cloud/cloud.cfg.d/99-bobrvm-fastboot.cfg\n");
    try out.appendSlice(alloc, "    permissions: '0644'\n");
    try out.appendSlice(alloc, "    content: |\n");
    try out.appendSlice(alloc, "      datasource_list: [NoCloud, None]\n");
    try out.appendSlice(alloc, "  - path: /usr/local/bin/bobrvm-fastboot.sh\n");
    try out.appendSlice(alloc, "    permissions: '0755'\n");
    try out.appendSlice(alloc, "    content: |\n");
    try out.appendSlice(alloc, FASTBOOT_SCRIPT_YAML);

    if (cfg.install_guest_tools) {
        const b64_len = std.base64.standard.Encoder.calcSize(GUEST_TOOLS_SCRIPT.len);
        const encoded = try alloc.alloc(u8, b64_len);
        defer alloc.free(encoded);
        _ = std.base64.standard.Encoder.encode(encoded, GUEST_TOOLS_SCRIPT);

        try out.appendSlice(alloc, "  - path: /usr/local/bin/bobrvm-setup-guest-tools.sh\n");
        try out.appendSlice(alloc, "    permissions: '0755'\n");
        try out.appendSlice(alloc, "    encoding: b64\n");
        try out.appendSlice(alloc, "    content: |\n");
        var pos: usize = 0;
        while (pos < encoded.len) {
            const end = @min(pos + 76, encoded.len);
            try out.appendSlice(alloc, "      ");
            try out.appendSlice(alloc, encoded[pos..end]);
            try out.append(alloc, '\n');
            pos = end;
        }
    }
}

fn appendRuncmdSection(
    out: *std.ArrayList(u8),
    alloc: Allocator,
    cfg: CloudInitConfig,
) Error!void {
    if (cfg.enable_shared_folder and cfg.shared_mount_point.len > 0) {
        try validateMountPoint(cfg.shared_mount_point);
    }

    try out.appendSlice(alloc, "runcmd:\n");
    try out.appendSlice(alloc, "  - [sh, /usr/local/bin/bobrvm-fastboot.sh]\n");
    // Alpine musl/OpenSSH rejects pubkey login for `!`-locked shadow entries; switch to `*`
    // (password login still disabled, SSH public-key auth allowed) when no password is set.
    if (cfg.password == null) {
        try out.appendSlice(
            alloc,
            "  - [sh, -c, '[ -f /etc/alpine-release ] && [ -f /etc/shadow ] && " ++
                "sed -i \"s/^$1:!!*:/$1:*:/\" /etc/shadow || true', _, ",
        );
        try appendYamlSingleQuoted(out, alloc, cfg.username);
        try out.appendSlice(alloc, "]\n");
    }
    if (cfg.install_guest_tools) {
        try out.appendSlice(alloc, "  - [sh, /usr/local/bin/bobrvm-setup-guest-tools.sh, --background");
        if (cfg.headless) {
            try out.appendSlice(alloc, ", --headless");
        }
        if (cfg.enable_venus_shim) {
            try out.appendSlice(alloc, ", --venus-shim");
        }
        if (cfg.enable_shared_folder and cfg.shared_mount_point.len > 0) {
            try out.appendSlice(alloc, ", --shared-mount, ");
            try appendYamlSingleQuoted(out, alloc, cfg.shared_mount_point);
        }
        try out.appendSlice(alloc, "]\n");
    } else if (cfg.enable_shared_folder and cfg.shared_mount_point.len > 0) {
        try out.appendSlice(alloc, "  - [mkdir, -p, ");
        try appendYamlSingleQuoted(out, alloc, cfg.shared_mount_point);
        try out.appendSlice(alloc, "]\n");
        try out.appendSlice(
            alloc,
            "  - [sh, -c, 'mount -t virtiofs host \"$1\" 2>/dev/null || " ++
                "mount -t 9p -o trans=virtio,version=9p2000.L,msize=1048576 host \"$1\" || true', _, ",
        );
        try appendYamlSingleQuoted(out, alloc, cfg.shared_mount_point);
        try out.appendSlice(alloc, "]\n");
    }
    try out.appendSlice(alloc, DISABLE_CLOUD_INIT_CMD);
}

/// Generate a complete NoCloud `cidata` ISO9660 image in memory.
pub fn buildCloudInitIsoBytes(alloc: Allocator, cfg: CloudInitConfig) Error![]u8 {
    const meta_data = try generateMetaData(alloc, cfg);
    defer alloc.free(meta_data);
    const user_data = try generateUserData(alloc, cfg);
    defer alloc.free(user_data);
    const network_config = try generateNetworkConfig(alloc, cfg);
    defer alloc.free(network_config);

    const files = [_]IsoFile{
        .{ .name = "install-guest-tools.sh", .contents = GUEST_TOOLS_SCRIPT },
        .{ .name = "meta-data", .contents = meta_data },
        .{ .name = "network-config", .contents = network_config },
        .{ .name = "user-data", .contents = user_data },
    };
    return buildIsoBytes(alloc, DEFAULT_VOLUME_LABEL, &files);
}

/// Write a complete NoCloud `cidata` seed ISO to `output_path`.
pub fn writeSeedIso(
    alloc: Allocator,
    output_path: []const u8,
    cfg: CloudInitConfig,
) Error!void {
    const iso_bytes = try buildCloudInitIsoBytes(alloc, cfg);
    defer alloc.free(iso_bytes);

    const io = global.io();
    const file = if (std.fs.path.isAbsolute(output_path))
        try std.Io.Dir.createFileAbsolute(io, output_path, .{ .truncate = true })
    else
        try std.Io.Dir.cwd().createFile(io, output_path, .{ .truncate = true });
    defer file.close(io);

    try file.writePositionalAll(io, iso_bytes, 0);
    try file.sync(io);
}

/// Build an ISO9660 + Joliet + Rock Ridge image containing `files` in its root directory.
pub fn buildIsoBytes(
    alloc: Allocator,
    volume_label: []const u8,
    files: []const IsoFile,
) Error![]u8 {
    if (volume_label.len == 0 or volume_label.len > MAX_VOLUME_LABEL_BYTES) {
        return error.InvalidVolumeLabel;
    }
    if (files.len > MAX_FILES) return error.TooManyFiles;

    var file_lbas: [MAX_FILES]u32 = undefined;
    var next_lba: u32 = FIRST_DATA_LBA;
    for (files, 0..) |file, idx| {
        try validateIsoFilename(file.name);
        if (file.contents.len > std.math.maxInt(u32)) return error.FileTooLarge;
        file_lbas[idx] = next_lba;
        const sectors_usize = sectorsForLen(file.contents.len);
        if (sectors_usize > std.math.maxInt(u32)) return error.FileTooLarge;
        next_lba = std.math.add(u32, next_lba, @intCast(sectors_usize)) catch
            return error.FileTooLarge;
    }

    const total_sectors: u32 = next_lba;
    const total_bytes = std.math.mul(usize, @as(usize, total_sectors), SECTOR_SIZE) catch
        return error.FileTooLarge;
    const image = try alloc.alloc(u8, total_bytes);
    errdefer alloc.free(image);
    @memset(image, 0);

    // Primary Volume Descriptor (sector 16)
    writePrimaryVolumeDescriptor(sectorSlice(image, PVD_LBA), volume_label, total_sectors);
    // Joliet Supplementary Volume Descriptor (sector 17)
    writeJolietVolumeDescriptor(sectorSlice(image, SVD_LBA), volume_label, total_sectors);
    // Volume Descriptor Set Terminator (sector 18)
    const term = sectorSlice(image, TERM_LBA);
    term[0] = 0xff;
    @memcpy(term[1..6], "CD001");
    term[6] = 0x01;

    // Path tables (root entry only)
    writePathTable(sectorSlice(image, PRIMARY_L_PATH_LBA), PRIMARY_ROOT_LBA, .little);
    writePathTable(sectorSlice(image, PRIMARY_M_PATH_LBA), PRIMARY_ROOT_LBA, .big);
    writePathTable(sectorSlice(image, JOLIET_L_PATH_LBA), JOLIET_ROOT_LBA, .little);
    writePathTable(sectorSlice(image, JOLIET_M_PATH_LBA), JOLIET_ROOT_LBA, .big);

    // Root directories
    try writePrimaryRootDirectory(sectorSlice(image, PRIMARY_ROOT_LBA), files, file_lbas[0..files.len]);
    try writeJolietRootDirectory(sectorSlice(image, JOLIET_ROOT_LBA), files, file_lbas[0..files.len]);

    // File data extents
    for (files, 0..) |file, idx| {
        if (file.contents.len == 0) continue;
        const start = @as(usize, file_lbas[idx]) * SECTOR_SIZE;
        @memcpy(image[start .. start + file.contents.len], file.contents);
    }

    return image;
}

fn writePrimaryVolumeDescriptor(sector: *[SECTOR_SIZE]u8, label: []const u8, total_sectors: u32) void {
    sector[0] = 0x01;
    @memcpy(sector[1..6], "CD001");
    sector[6] = 0x01;
    writeSpacePadded(sector[8..40], "LINUX");
    writeSpacePadded(sector[40..72], label);
    writeBothEndian32(sector[80..88], total_sectors);
    writeBothEndian16(sector[120..124], 1);
    writeBothEndian16(sector[124..128], 1);
    writeBothEndian16(sector[128..132], SECTOR_SIZE);
    writeBothEndian32(sector[132..140], 10);
    std.mem.writeInt(u32, sector[140..144], PRIMARY_L_PATH_LBA, .little);
    std.mem.writeInt(u32, sector[148..152], PRIMARY_M_PATH_LBA, .big);
    writeRootDirRecord(sector[156..190], PRIMARY_ROOT_LBA);
    writeSpacePadded(sector[190..318], label);
    writeSpacePadded(sector[318..446], "BOBRVM");
    writeSpacePadded(sector[446..574], "BOBRVM");
    writeSpacePadded(sector[574..702], "BOBRVM CLOUD-INIT");
    writeSpacePadded(sector[702..739], "");
    writeSpacePadded(sector[739..776], "");
    writeSpacePadded(sector[776..813], "");
    writeVolumeTimestamp(sector[813..830]);
    writeVolumeTimestamp(sector[830..847]);
    @memset(sector[847..864], '0');
    sector[863] = 0;
    @memset(sector[864..881], '0');
    sector[880] = 0;
    sector[881] = 0x01;
}

fn writeJolietVolumeDescriptor(sector: *[SECTOR_SIZE]u8, label: []const u8, total_sectors: u32) void {
    sector[0] = 0x02;
    @memcpy(sector[1..6], "CD001");
    sector[6] = 0x01;
    writeUcs2SpacePadded(sector[8..40], "LINUX");
    writeUcs2SpacePadded(sector[40..72], label);
    writeBothEndian32(sector[80..88], total_sectors);
    // Joliet Level 3 UCS-2BE escape sequence: "%/E"
    sector[88] = 0x25;
    sector[89] = 0x2f;
    sector[90] = 0x45;
    writeBothEndian16(sector[120..124], 1);
    writeBothEndian16(sector[124..128], 1);
    writeBothEndian16(sector[128..132], SECTOR_SIZE);
    writeBothEndian32(sector[132..140], 10);
    std.mem.writeInt(u32, sector[140..144], JOLIET_L_PATH_LBA, .little);
    std.mem.writeInt(u32, sector[148..152], JOLIET_M_PATH_LBA, .big);
    writeRootDirRecord(sector[156..190], JOLIET_ROOT_LBA);
    writeUcs2SpacePadded(sector[190..318], label);
    writeUcs2SpacePadded(sector[318..446], "BOBRVM");
    writeUcs2SpacePadded(sector[446..574], "BOBRVM");
    writeUcs2SpacePadded(sector[574..702], "BOBRVM CLOUD-INIT");
    writeVolumeTimestamp(sector[813..830]);
    writeVolumeTimestamp(sector[830..847]);
    @memset(sector[847..864], '0');
    sector[863] = 0;
    @memset(sector[864..881], '0');
    sector[880] = 0;
    sector[881] = 0x01;
}

fn writePathTable(sector: *[SECTOR_SIZE]u8, root_lba: u32, endian: std.builtin.Endian) void {
    sector[0] = 1; // directory identifier length
    sector[1] = 0; // extended attribute record length
    std.mem.writeInt(u32, sector[2..6], root_lba, endian);
    std.mem.writeInt(u16, sector[6..8], 1, endian);
    sector[8] = 0x00; // root identifier
    sector[9] = 0x00; // padding
}

fn writePrimaryRootDirectory(
    sector: *[SECTOR_SIZE]u8,
    files: []const IsoFile,
    lbas: []const u32,
) Error!void {
    var cursor: usize = 0;
    // "." entry with SUSP SP indicator so Linux enables Rock Ridge NM parsing.
    const susp_sp = [_]u8{ 'S', 'P', 7, 1, 0xbe, 0xef, 0 };
    cursor += try writeDirEntry(
        sector[cursor..],
        &.{0x00},
        PRIMARY_ROOT_LBA,
        SECTOR_SIZE,
        0x02,
        &susp_sp,
    );
    // ".." entry
    cursor += try writeDirEntry(sector[cursor..], &.{0x01}, PRIMARY_ROOT_LBA, SECTOR_SIZE, 0x02, &.{});

    for (files, 0..) |file, idx| {
        var short_buf: [32]u8 = undefined;
        const short_id = makeIsoShortName(&short_buf, file.name, idx);

        // Rock Ridge NM (Alternate Name) entry: 'N', 'M', len, version=1, flags=0, name...
        var rr_buf: [MAX_FILENAME_BYTES + 8]u8 = undefined;
        const nm_len: usize = 5 + file.name.len;
        rr_buf[0] = 'N';
        rr_buf[1] = 'M';
        rr_buf[2] = @intCast(nm_len);
        rr_buf[3] = 1;
        rr_buf[4] = 0;
        @memcpy(rr_buf[5 .. 5 + file.name.len], file.name);

        cursor += try writeDirEntry(
            sector[cursor..],
            short_id,
            lbas[idx],
            @intCast(file.contents.len),
            0x00,
            rr_buf[0..nm_len],
        );
    }
}

fn writeJolietRootDirectory(
    sector: *[SECTOR_SIZE]u8,
    files: []const IsoFile,
    lbas: []const u32,
) Error!void {
    var cursor: usize = 0;
    cursor += try writeDirEntry(sector[cursor..], &.{0x00}, JOLIET_ROOT_LBA, SECTOR_SIZE, 0x02, &.{});
    cursor += try writeDirEntry(sector[cursor..], &.{0x01}, JOLIET_ROOT_LBA, SECTOR_SIZE, 0x02, &.{});

    for (files, 0..) |file, idx| {
        var ucs2_buf: [(MAX_FILENAME_BYTES + 2) * 2]u8 = undefined;
        const name_bytes = encodeJolietFilename(&ucs2_buf, file.name);
        cursor += try writeDirEntry(
            sector[cursor..],
            name_bytes,
            lbas[idx],
            @intCast(file.contents.len),
            0x00,
            &.{},
        );
    }
}

fn writeRootDirRecord(dst: *[34]u8, root_lba: u32) void {
    @memset(dst, 0);
    dst[0] = 34;
    writeBothEndian32(dst[2..10], root_lba);
    writeBothEndian32(dst[10..18], SECTOR_SIZE);
    writeDirTimestamp(dst[18..25]);
    dst[25] = 0x02;
    writeBothEndian16(dst[28..32], 1);
    dst[32] = 1;
    dst[33] = 0x00;
}

fn writeDirEntry(
    dst: []u8,
    file_id: []const u8,
    lba: u32,
    size_bytes: u32,
    flags: u8,
    system_use: []const u8,
) Error!usize {
    const pad_after_id: usize = if ((file_id.len & 1) == 0) 1 else 0;
    var total_len: usize = 33 + file_id.len + pad_after_id + system_use.len;
    if ((total_len & 1) != 0) total_len += 1;
    if (total_len > 254 or total_len > dst.len) return error.DirectoryOverflow;

    @memset(dst[0..total_len], 0);
    dst[0] = @intCast(total_len);
    dst[1] = 0;
    writeBothEndian32(dst[2..10], lba);
    writeBothEndian32(dst[10..18], size_bytes);
    writeDirTimestamp(dst[18..25]);
    dst[25] = flags;
    writeBothEndian16(dst[28..32], 1);
    dst[32] = @intCast(file_id.len);
    @memcpy(dst[33 .. 33 + file_id.len], file_id);
    if (system_use.len > 0) {
        const su_off = 33 + file_id.len + pad_after_id;
        @memcpy(dst[su_off .. su_off + system_use.len], system_use);
    }
    return total_len;
}

fn makeIsoShortName(buf: *[32]u8, name: []const u8, index: usize) []const u8 {
    var pos: usize = 0;
    for (name) |ch| {
        if (pos >= 8) break;
        if (ch == '.') break;
        if (ch >= 'a' and ch <= 'z') {
            buf[pos] = ch - 32;
        } else if ((ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9')) {
            buf[pos] = ch;
        } else {
            buf[pos] = '_';
        }
        pos += 1;
    }
    if (pos == 0) {
        buf[0] = 'F';
        pos = 1;
    }
    // Append index digit if needed to avoid collisions across long names.
    if (name.len > 8 and pos >= 7) {
        const digit: u8 = @intCast('0' + (index % 10));
        buf[6] = '~';
        buf[7] = digit;
        pos = 8;
    }
    buf[pos] = ';';
    buf[pos + 1] = '1';
    return buf[0 .. pos + 2];
}

fn encodeJolietFilename(buf: *[(MAX_FILENAME_BYTES + 2) * 2]u8, name: []const u8) []const u8 {
    var pos: usize = 0;
    for (name) |ch| {
        buf[pos] = 0;
        buf[pos + 1] = ch;
        pos += 2;
    }
    buf[pos] = 0;
    buf[pos + 1] = ';';
    buf[pos + 2] = 0;
    buf[pos + 3] = '1';
    return buf[0 .. pos + 4];
}

fn sectorsForLen(len: usize) usize {
    if (len == 0) return 0;
    return (len + SECTOR_SIZE - 1) / SECTOR_SIZE;
}

fn sectorSlice(image: []u8, lba: u32) *[SECTOR_SIZE]u8 {
    const start = @as(usize, lba) * SECTOR_SIZE;
    return image[start..][0..SECTOR_SIZE];
}

fn writeBothEndian16(dst: *[4]u8, value: u16) void {
    std.mem.writeInt(u16, dst[0..2], value, .little);
    std.mem.writeInt(u16, dst[2..4], value, .big);
}

fn writeBothEndian32(dst: *[8]u8, value: u32) void {
    std.mem.writeInt(u32, dst[0..4], value, .little);
    std.mem.writeInt(u32, dst[4..8], value, .big);
}

fn writeSpacePadded(dst: []u8, text: []const u8) void {
    @memset(dst, ' ');
    const n = @min(dst.len, text.len);
    @memcpy(dst[0..n], text[0..n]);
}

fn writeUcs2SpacePadded(dst: []u8, text: []const u8) void {
    var i: usize = 0;
    while (i + 1 < dst.len) : (i += 2) {
        dst[i] = 0x00;
        dst[i + 1] = ' ';
    }
    const max_chars = dst.len / 2;
    const n = @min(max_chars, text.len);
    for (0..n) |idx| {
        dst[idx * 2] = 0x00;
        dst[idx * 2 + 1] = text[idx];
    }
}

fn writeVolumeTimestamp(dst: *[17]u8) void {
    @memcpy(dst[0..16], "2026010100000000");
    dst[16] = 0;
}

fn writeDirTimestamp(dst: *[7]u8) void {
    dst[0] = 126; // years since 1900 -> 2026
    dst[1] = 1;
    dst[2] = 1;
    dst[3] = 0;
    dst[4] = 0;
    dst[5] = 0;
    dst[6] = 0;
}

fn validateIsoFilename(name: []const u8) Error!void {
    if (name.len == 0 or name.len > MAX_FILENAME_BYTES) return error.InvalidFilename;
    for (name) |ch| {
        if (ch < 0x20 or ch >= 0x7f or ch == '/' or ch == '\\' or ch == ';') {
            return error.InvalidFilename;
        }
    }
}

fn validateUsername(username: []const u8) Error!void {
    if (username.len == 0 or username.len > 64) return error.InvalidUsername;
    if (username[0] == '-') return error.InvalidUsername;
    for (username) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or
            ch == '_' or ch == '-';
        if (!ok) return error.InvalidUsername;
    }
}

fn validateHostname(hostname: []const u8) Error!void {
    if (hostname.len == 0 or hostname.len > 63) return error.InvalidHostname;
    if (hostname[0] == '-' or hostname[hostname.len - 1] == '-') return error.InvalidHostname;
    for (hostname) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or
            ch == '-';
        if (!ok) return error.InvalidHostname;
    }
}

fn validateMountPoint(path: []const u8) Error!void {
    if (path.len == 0 or path.len > 255 or path[0] != '/') return error.InvalidMountPoint;
    if (std.mem.indexOf(u8, path, "..") != null) return error.InvalidMountPoint;
    for (path) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or
            ch == '/' or ch == '_' or ch == '-' or ch == '.';
        if (!ok) return error.InvalidMountPoint;
    }
}

fn appendYamlSingleQuoted(out: *std.ArrayList(u8), alloc: Allocator, raw: []const u8) Allocator.Error!void {
    try out.append(alloc, '\'');
    for (raw) |ch| {
        if (ch == '\r' or ch == '\n' or ch == 0) continue;
        if (ch == '\'') {
            try out.appendSlice(alloc, "''");
        } else {
            try out.append(alloc, ch);
        }
    }
    try out.append(alloc, '\'');
}

// ============================================================================
// Unit Tests
// ============================================================================

test "cloud_init: generates valid meta-data, user-data, and network-config with YAML escaping" {
    const alloc = std.testing.allocator;
    const cfg = CloudInitConfig{
        .instance_id = "bobrvm-1234",
        .hostname = "dev-ubuntu",
        .username = "alice",
        .password = "p'ass\nword",
        .ssh_authorized_keys = &.{"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest alice@mac"},
        .enable_shared_folder = true,
        .install_guest_tools = true,
        .enable_venus_shim = true,
    };

    const meta = try generateMetaData(alloc, cfg);
    defer alloc.free(meta);
    try std.testing.expect(std.mem.indexOf(u8, meta, "instance-id: 'bobrvm-1234'") != null);
    try std.testing.expect(std.mem.indexOf(u8, meta, "local-hostname: 'dev-ubuntu'") != null);

    const user = try generateUserData(alloc, cfg);
    defer alloc.free(user);
    try std.testing.expect(std.mem.startsWith(u8, user, "#cloud-config\n"));
    try std.testing.expect(std.mem.indexOf(u8, user, "name: 'alice'") != null);
    // Single quote escaped as '' and newline stripped from password.
    try std.testing.expect(std.mem.indexOf(u8, user, "'alice:p''assword'") != null);
    try std.testing.expect(std.mem.indexOf(u8, user, "ssh_pwauth: true") != null);
    try std.testing.expect(std.mem.indexOf(u8, user, "ssh-ed25519 AAAAC3Nza") != null);
    try std.testing.expect(std.mem.indexOf(u8, user, "/usr/local/bin/bobrvm-setup-guest-tools.sh") != null);
    try std.testing.expect(std.mem.indexOf(u8, user, "--venus-shim") != null);

    const net = try generateNetworkConfig(alloc, cfg);
    defer alloc.free(net);
    try std.testing.expect(std.mem.indexOf(u8, net, "dhcp4: true") != null);
    try std.testing.expect(std.mem.indexOf(u8, net, "name: \"en*\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, net, "name: \"eth*\"") != null);
}

test "cloud_init: rejects invalid usernames and hostnames" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(
        error.InvalidUsername,
        generateUserData(alloc, .{ .instance_id = "id", .hostname = "box", .username = "-bad" }),
    );
    try std.testing.expectError(
        error.InvalidUsername,
        generateUserData(alloc, .{ .instance_id = "id", .hostname = "box", .username = "a b" }),
    );
    try std.testing.expectError(
        error.InvalidHostname,
        generateMetaData(alloc, .{ .instance_id = "id", .hostname = "bad.host!", .username = "bob" }),
    );
    // Reject shell metacharacters / traversal in shared_mount_point.
    const bad_mounts = [_][]const u8{
        "relative/path",
        "/mnt/$(id)",
        "/mnt/`id`",
        "/mnt/a;rm",
        "/mnt/a b",
        "/mnt/../etc",
    };
    for (bad_mounts) |mp| {
        try std.testing.expectError(
            error.InvalidMountPoint,
            generateUserData(alloc, .{
                .instance_id = "id",
                .hostname = "box",
                .username = "bob",
                .enable_shared_folder = true,
                .shared_mount_point = mp,
                .install_guest_tools = false,
            }),
        );
    }
    // Safe custom mount point passes via positional $1 (not interpolated into shell string).
    const safe_user = try generateUserData(alloc, .{
        .instance_id = "id",
        .hostname = "box",
        .username = "bob",
        .enable_shared_folder = true,
        .shared_mount_point = "/mnt/host-share",
        .install_guest_tools = false,
    });
    defer alloc.free(safe_user);
    try std.testing.expect(std.mem.indexOf(u8, safe_user, "\"$1\" || true', _, '/mnt/host-share'") != null);
}

test "cloud_init: selects distro-appropriate shell for Alpine vs bash distros" {
    const alloc = std.testing.allocator;

    const alpine_user = try generateUserData(alloc, .{
        .instance_id = "alpine-1",
        .hostname = "qa-alpine",
        .username = "qatest",
        .shell = "/bin/ash",
    });
    defer alloc.free(alpine_user);
    try std.testing.expect(std.mem.indexOf(u8, alpine_user, "shell: '/bin/ash'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, alpine_user, "/bin/bash") == null);

    const ubuntu_user = try generateUserData(alloc, .{
        .instance_id = "ubuntu-1",
        .hostname = "qa-ubuntu",
        .username = "dev",
        .shell = "/bin/bash",
    });
    defer alloc.free(ubuntu_user);
    try std.testing.expect(std.mem.indexOf(u8, ubuntu_user, "shell: '/bin/bash'\n") != null);

    const default_user = try generateUserData(alloc, .{
        .instance_id = "default-1",
        .hostname = "qa-default",
        .username = "dev",
        .shell = null,
    });
    defer alloc.free(default_user);
    try std.testing.expect(std.mem.indexOf(u8, default_user, "    shell:") == null);
}

test "cloud_init: emits ENI-compatible eth0 DHCP network-config for Alpine and wildcard for others" {
    const alloc = std.testing.allocator;

    const alpine_net = try generateNetworkConfig(alloc, .{
        .instance_id = "alpine-1",
        .hostname = "qa-alpine",
        .username = "qatest",
        .use_eth0_network_config = true,
    });
    defer alloc.free(alpine_net);
    try std.testing.expect(std.mem.indexOf(u8, alpine_net, "  eth0:\n    dhcp4: true\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, alpine_net, "    dhcp6: false\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, alpine_net, "    accept-ra: false\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, alpine_net, "id0") == null);
    try std.testing.expect(std.mem.indexOf(u8, alpine_net, "id1") == null);
    try std.testing.expect(std.mem.indexOf(u8, alpine_net, "match:") == null);

    const std_net = try generateNetworkConfig(alloc, .{
        .instance_id = "fedora-1",
        .hostname = "qa-fedora",
        .username = "dev",
        .use_eth0_network_config = false,
    });
    defer alloc.free(std_net);
    try std.testing.expect(std.mem.indexOf(u8, std_net, "name: \"en*\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, std_net, "name: \"eth*\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, std_net, "dhcp6: false") != null);
    try std.testing.expect(std.mem.indexOf(u8, std_net, "accept-ra: false") != null);
}

test "cloud_init: emits fast-boot directives, detached guest tools, and disables warm-boot rerun" {
    const alloc = std.testing.allocator;

    const headless_user = try generateUserData(alloc, .{
        .instance_id = "fast-1",
        .hostname = "fast-debian",
        .username = "dev",
        .install_guest_tools = true,
        .headless = true,
    });
    defer alloc.free(headless_user);

    // Fast-boot datasource restriction & single Ed25519 SSH host key.
    try std.testing.expect(std.mem.indexOf(u8, headless_user, "ssh_genkeytypes: [ed25519]\n") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, headless_user, "/etc/cloud/cloud.cfg.d/99-bobrvm-fastboot.cfg") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, headless_user, "datasource_list: [NoCloud, None]") != null,
    );

    // Bootloader timeout=0 patching and wait-online masking.
    try std.testing.expect(std.mem.indexOf(u8, headless_user, "GRUB_TIMEOUT=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, headless_user, "GRUB_TIMEOUT_STYLE=hidden") != null);
    try std.testing.expect(std.mem.indexOf(u8, headless_user, "GRUB_RECORDFAIL_TIMEOUT=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, headless_user, "/boot/grub/grub.cfg") != null);
    try std.testing.expect(std.mem.indexOf(u8, headless_user, "/boot/grub2/grub.cfg") != null);
    try std.testing.expect(std.mem.indexOf(u8, headless_user, "/boot/extlinux.conf") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, headless_user, "systemd-networkd-wait-online.service") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, headless_user, "NetworkManager-wait-online.service") != null,
    );

    // Guest tools run detached (--background) and headless skips spice-vdagent.
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            headless_user,
            "[sh, /usr/local/bin/bobrvm-setup-guest-tools.sh, --background, --headless",
        ) != null,
    );

    // Cloud-init disabled at end of first boot so warm boots skip it.
    try std.testing.expect(
        std.mem.indexOf(u8, headless_user, "/etc/cloud/cloud-init.disabled") != null,
    );

    // Desktop VM omits --headless so desktop tools can be installed.
    const desktop_user = try generateUserData(alloc, .{
        .instance_id = "fast-2",
        .hostname = "fast-desktop",
        .username = "dev",
        .install_guest_tools = true,
        .headless = false,
    });
    defer alloc.free(desktop_user);
    try std.testing.expect(
        std.mem.indexOf(u8, desktop_user, "bobrvm-setup-guest-tools.sh, --background") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, desktop_user, "--headless") == null);

    // Fast-boot script and cloud-init.disabled still run when install_guest_tools is false.
    const no_tools_user = try generateUserData(alloc, .{
        .instance_id = "fast-3",
        .hostname = "fast-min",
        .username = "dev",
        .install_guest_tools = false,
    });
    defer alloc.free(no_tools_user);
    try std.testing.expect(
        std.mem.indexOf(u8, no_tools_user, "/usr/local/bin/bobrvm-fastboot.sh") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, no_tools_user, "/etc/cloud/cloud-init.disabled") != null,
    );

    // Alpine fast-boot: dhcpcd zero-delay IPv4-only config, OpenRC parallel boot, and
    // SSH-key-only shadow unlock (`!` -> `*`) when no password is set.
    try std.testing.expect(std.mem.indexOf(u8, headless_user, "/etc/dhcpcd.conf") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, headless_user, "noarp ipv4only noipv6rs noipv4ll nodelay background") !=
            null,
    );
    try std.testing.expect(std.mem.indexOf(u8, headless_user, "rc_parallel=\"YES\"") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, headless_user, "s/^$1:!!*:/$1:*:/\" /etc/shadow || true', _, 'dev'") != null,
    );

    // Password-authenticated VMs do not rewrite /etc/shadow.
    const pwd_user = try generateUserData(alloc, .{
        .instance_id = "fast-pwd",
        .hostname = "fast-pwd",
        .username = "dev",
        .password = "secret",
    });
    defer alloc.free(pwd_user);
    try std.testing.expect(std.mem.indexOf(u8, pwd_user, "/etc/shadow") == null);

    // Embedded guest tools script avoids synchronous systemctl start deadlocks and skips
    // package-manager invocations when qemu-ga is already installed.
    try std.testing.expect(std.mem.indexOf(u8, GUEST_TOOLS_SCRIPT, "enable --now") == null);
    try std.testing.expect(std.mem.indexOf(u8, GUEST_TOOLS_SCRIPT, "start --no-block") != null);
    try std.testing.expect(std.mem.indexOf(u8, GUEST_TOOLS_SCRIPT, "systemd-run --no-block") != null);
    try std.testing.expect(std.mem.indexOf(u8, GUEST_TOOLS_SCRIPT, "has_cmd qemu-ga") != null);
}

test "cloud_init: buildCloudInitIsoBytes produces valid ISO9660 + Joliet + Rock Ridge cidata image" {
    const alloc = std.testing.allocator;
    const cfg = CloudInitConfig{
        .instance_id = "test-001",
        .hostname = "ubuntu-box",
        .username = "dev",
        .password = "secret123",
        .ssh_authorized_keys = &.{"ssh-ed25519 AAAATEST dev@host"},
    };

    const iso = try buildCloudInitIsoBytes(alloc, cfg);
    defer alloc.free(iso);

    try std.testing.expectEqual(@as(usize, 0), iso.len % SECTOR_SIZE);
    try std.testing.expect(iso.len >= (FIRST_DATA_LBA + 4) * SECTOR_SIZE);

    // Check PVD magic and cidata volume label at sector 16.
    const pvd = iso[PVD_LBA * SECTOR_SIZE ..][0..SECTOR_SIZE];
    try std.testing.expectEqual(@as(u8, 0x01), pvd[0]);
    try std.testing.expectEqualStrings("CD001", pvd[1..6]);
    try std.testing.expectEqualStrings("cidata", std.mem.trimEnd(u8, pvd[40..72], " "));

    // Check Joliet SVD magic and escape sequence at sector 17.
    const svd = iso[SVD_LBA * SECTOR_SIZE ..][0..SECTOR_SIZE];
    try std.testing.expectEqual(@as(u8, 0x02), svd[0]);
    try std.testing.expectEqualStrings("CD001", svd[1..6]);
    try std.testing.expectEqualSlices(u8, &.{ 0x25, 0x2f, 0x45 }, svd[88..91]);

    // Check Volume Descriptor Set Terminator at sector 18.
    const term = iso[TERM_LBA * SECTOR_SIZE ..][0..SECTOR_SIZE];
    try std.testing.expectEqual(@as(u8, 0xff), term[0]);
    try std.testing.expectEqualStrings("CD001", term[1..6]);

    // Walk Primary Root Directory (sector 21) and verify Rock Ridge NM entries + payload match!
    const root = iso[PRIMARY_ROOT_LBA * SECTOR_SIZE ..][0..SECTOR_SIZE];
    var cursor: usize = 0;
    var found_meta = false;
    var found_user = false;
    var found_net = false;
    var found_script = false;

    while (cursor < SECTOR_SIZE) {
        const rec_len = root[cursor];
        if (rec_len == 0) break;
        const rec = root[cursor .. cursor + rec_len];
        const extent_lba = std.mem.readInt(u32, rec[2..6], .little);
        const data_len = std.mem.readInt(u32, rec[10..14], .little);
        const id_len = rec[32];
        const su_off = 33 + id_len + (if ((id_len & 1) == 0) @as(usize, 1) else 0);

        if (su_off + 5 <= rec.len and rec[su_off] == 'N' and rec[su_off + 1] == 'M') {
            const nm_len = rec[su_off + 2];
            const nm_name = rec[su_off + 5 .. su_off + nm_len];
            const payload = iso[@as(usize, extent_lba) * SECTOR_SIZE ..][0..data_len];

            if (std.mem.eql(u8, nm_name, "meta-data")) {
                found_meta = true;
                try std.testing.expect(std.mem.indexOf(u8, payload, "instance-id: 'test-001'") != null);
            } else if (std.mem.eql(u8, nm_name, "user-data")) {
                found_user = true;
                try std.testing.expect(std.mem.startsWith(u8, payload, "#cloud-config\n"));
            } else if (std.mem.eql(u8, nm_name, "network-config")) {
                found_net = true;
                try std.testing.expect(std.mem.indexOf(u8, payload, "version: 2") != null);
            } else if (std.mem.eql(u8, nm_name, "install-guest-tools.sh")) {
                found_script = true;
                try std.testing.expect(std.mem.startsWith(u8, payload, "#!/bin/sh\n"));
            }
        }
        cursor += rec_len;
    }

    try std.testing.expect(found_meta);
    try std.testing.expect(found_user);
    try std.testing.expect(found_net);
    try std.testing.expect(found_script);
}
