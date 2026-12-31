//! Virtual Machine abstraction.
//!
//! Ties together:
//! - Hypervisor VM and vCPUs
//! - Memory layout
//! - Virtio devices
//! - Boot loader
//!
//! This is the core "machine" that runs guest code.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const callback_binding = @import("../callback.zig");
const config_policy = @import("../config.zig");
const console_session = @import("../console/Session.zig");
const global = @import("../global.zig");
const GuestMemory = @import("../guest_memory.zig").GuestMemory;
const net_compat = @import("../compat/net.zig");
const thread_compat = @import("../compat/thread.zig");

const hypervisor = @import("../hypervisor/main.zig");
const Pflash = @import("pflash.zig");
const FwCfg = @import("fw_cfg.zig");
const acpi = @import("acpi.zig");
const Pmu = @import("pmu.zig");
const virtio = @import("../virtio/main.zig");
const gic = @import("../gic/main.zig");
const icc = @import("../gic/icc.zig");
const mininat = @import("../net/mininat.zig");
const SharedNetwork = @import("../net/shared.zig");
const pci = @import("../pci/main.zig");
const dtb = @import("dtb.zig");
const agent = @import("../agent/main.zig");
const CoreAudio = @import("../audio/coreaudio.zig");
pub const snapshot = @import("snapshot.zig");
const snapshot_directory = @import("snapshot_directory.zig");
pub const GuestToolsStatus = agent.native.Status;
pub const KeyAction = virtio.input.KeyAction;

const log = std.log.scoped(.machine);

/// BOBRVM_TRACE_INPUT state: 0 unchecked, 1 on, 2 off.
var trace_input = std.atomic.Value(u8).init(0);
const ID_AA64PFR0_GIC_SHIFT: u6 = 24;
const ID_AA64PFR0_GIC_MASK: u64 = 0xF << ID_AA64PFR0_GIC_SHIFT;
const CNTV_CTL_ENABLE: u64 = 1 << 0;
const CNTV_CTL_IMASK: u64 = 1 << 1;
const WFI_WAIT_ERROR_BACKSTOP_NS: u64 = 100 * std.time.ns_per_ms;

// Darwin copy-on-write file clone (instant on APFS; snapshot substrate).
extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: u32) c_int;
extern "c" fn mincore(addr: *const anyopaque, length: usize, vec: [*]u8) c_int;
const enable_debug_logs = builtin.mode == .debug;

const VcpuExecState = enum(u8) {
    in_userspace = 0,
    in_guest = 1,
    in_wfi = 2,
    kicked_guest = 3,
    kicked_wfi = 4,
};

const HostPoll = struct {
    const console: u8 = 1 << 0;
    const keyboard: u8 = 1 << 1;
    const mouse: u8 = 1 << 2;
    const xhci: u8 = 1 << 3;
    const net: u8 = 1 << 4;
    const blk: u8 = 1 << 5;
    const nvme: u8 = 1 << 6;
    const gpu: u8 = 1 << 7;
    const all: u8 = console | keyboard | mouse | xhci | net | blk | nvme | gpu;
};

threadlocal var current_vcpu_machine: ?*const Machine = null;
threadlocal var current_vcpu_id: ?u8 = null;

const StartupProfile = struct {
    hypervisor_ns: u64 = 0,
    firmware_ns: u64 = 0,
    ram_ns: u64 = 0,
    dtb_ns: u64 = 0,
    gic_ns: u64 = 0,
    devices_ns: u64 = 0,
    vcpu_create_ns: u64 = 0,
    vcpu_setup_ns: u64 = 0,
    restore_ns: u64 = 0,
    total_ns: u64 = 0,
};

const PflashEraseJob = struct {
    code: []u8,
    vars: []u8,
    start: usize,
    end: usize,

    fn run(self: *const PflashEraseJob) void {
        if (self.start >= self.end) return;
        if (self.start < self.code.len) {
            @memset(self.code[self.start..@min(self.end, self.code.len)], 0xFF);
        }
        if (self.end > self.code.len) {
            const vars_start = self.start -| self.code.len;
            @memset(self.vars[vars_start .. self.end - self.code.len], 0xFF);
        }
    }
};

fn monotonicNs() u64 {
    return @intCast(std.Io.Clock.awake.now(global.io()).nanoseconds);
}

fn finishStartupStep(field: *u64, step_started_ns: *u64) void {
    const now_ns = monotonicNs();
    field.* = now_ns - step_started_ns.*;
    step_started_ns.* = now_ns;
}

fn withGicSystemRegisters(pfr0: u64) u64 {
    return (pfr0 & ~ID_AA64PFR0_GIC_MASK) | (@as(u64, 1) << ID_AA64PFR0_GIC_SHIFT);
}

/// Memory layout for ARM64 Linux VM.
/// Based on QEMU virt machine layout for UEFI compatibility.
pub const MemoryLayout = struct {
    /// Pflash CODE region (UEFI firmware, read-only)
    /// QEMU virt uses 0x0000_0000 for first pflash
    pub const PFLASH_CODE_BASE: u64 = 0x0000_0000;
    pub const PFLASH_CODE_SIZE: u64 = 64 * 1024 * 1024; // 64MB

    /// Pflash VARS region (UEFI variables, read-write)
    /// QEMU virt uses 0x0400_0000 for second pflash
    pub const PFLASH_VARS_BASE: u64 = 0x0400_0000;
    pub const PFLASH_VARS_SIZE: u64 = 64 * 1024 * 1024; // 64MB

    /// Legacy alias for compatibility
    pub const FLASH_BASE: u64 = PFLASH_CODE_BASE;
    pub const FLASH_SIZE: u64 = PFLASH_CODE_SIZE;

    /// GIC (interrupt controller) - not used directly but reserved
    pub const GIC_DIST_BASE: u64 = 0x0800_0000;
    pub const GIC_REDIST_BASE: u64 = 0x080A_0000;

    /// UART (PL011 compatible)
    pub const UART_BASE: u64 = 0x0900_0000;
    pub const UART_SIZE: u64 = 0x1000;

    /// RTC
    pub const RTC_BASE: u64 = 0x0901_0000;
    pub const RTC_SIZE: u64 = 0x1000;

    /// QEMU fw_cfg (firmware configuration) registers.
    pub const FW_CFG_BASE: u64 = 0x0902_0000;
    pub const FW_CFG_SIZE: u64 = 0x1000;

    /// Virtio MMIO devices (16 slots)
    pub const VIRTIO_BASE: u64 = 0x0A00_0000;
    pub const VIRTIO_SIZE: u64 = 0x200; // Per device
    pub const VIRTIO_COUNT: u64 = 16;

    /// PCIe ECAM base (QEMU virt compatible)
    pub const ECAM_BASE: u64 = 0x3c00_0000;
    pub const ECAM_SIZE: u64 = 64 * 1024 * 1024; // 64MB

    /// PCIe MMIO region (32-bit BAR window)
    pub const PCI_MMIO_BASE: u64 = 0x1000_0000;
    pub const PCI_MMIO_SIZE: u64 = 0x2bff_0000; // 768MB - 64KB

    /// PCI I/O port window, mapped just below ECAM like QEMU virt. No
    /// device uses port I/O; the firmware's host bridge driver requires
    /// the range to exist.
    pub const PCI_IO_BASE: u64 = PCI_MMIO_BASE + PCI_MMIO_SIZE;
    pub const PCI_IO_SIZE: u64 = 0x1_0000;

    /// PCIe 64-bit prefetchable MMIO aperture size (for large SHM BARs such as
    /// virtio-gpu host-visible memory).
    pub const PCI_MMIO64_SIZE: u64 = 4 * 1024 * 1024 * 1024; // 4GB

    /// 64-bit PCI MMIO base above guest RAM, aligned to 2 GiB so even a max-sized
    /// 2 GiB GPU SHM BAR aligns cleanly at the start of the window.
    pub fn pciMmio64Base(ram_size: u64) u64 {
        const gb: u64 = 1 << 30;
        const align_bytes: u64 = 2 * gb;
        return std.mem.alignForward(u64, RAM_BASE + ram_size + gb, align_bytes);
    }

    /// RAM starts at 1GB
    pub const RAM_BASE: u64 = 0x4000_0000;

    /// Kernel load address (RAM + 2MB, must be 2MB aligned for ARM64)
    pub const KERNEL_BASE: u64 = RAM_BASE + 0x0020_0000;

    /// Initrd load address (after kernel, aligned to 1MB)
    pub const INITRD_BASE: u64 = RAM_BASE + 0x0800_0000; // RAM + 128MB

    /// DTB load address (end of the low 1GB boot window - 2MB).
    pub fn dtbBase(ram_size: u64) u64 {
        const dtb_reserve_bytes: u64 = 2 * 1024 * 1024;
        const boot_window_bytes: u64 = @min(ram_size, 1024 * 1024 * 1024);
        assert(ram_size >= dtb_reserve_bytes);
        assert(boot_window_bytes >= dtb_reserve_bytes);
        return RAM_BASE + boot_window_bytes - dtb_reserve_bytes;
    }

    /// Get virtio device MMIO base for a given slot.
    pub fn virtioBase(slot: u32) u64 {
        assert(slot < VIRTIO_COUNT);
        return VIRTIO_BASE + @as(u64, slot) * VIRTIO_SIZE;
    }
};

/// Machine configuration.
pub const MachineConfig = struct {
    /// RAM size in bytes.
    ram_size: u64 = 512 * 1024 * 1024, // 512MB default

    /// Number of vCPUs.
    vcpu_count: u8 = 1,

    /// Initial guest-visible terminal dimensions in character cells.
    console_size: console_session.Size = .{},

    /// Path to UEFI firmware (e.g., QEMU_EFI.fd). If set, boots via firmware.
    firmware_path: ?[]const u8 = null,

    /// Path to UEFI variables file. Created if doesn't exist.
    vars_path: ?[]const u8 = null,

    /// Path to kernel (Image file). Used for direct boot (no firmware).
    kernel_path: ?[]const u8 = null,

    /// Path to initrd.
    initrd_path: ?[]const u8 = null,

    /// Kernel command line.
    cmdline: []const u8 = "console=hvc0 earlycon=pl011,0x09000000",

    /// Path to primary disk image (virtio slot 1).
    disk_path: ?[]const u8 = null,

    /// Whether the primary disk image is read-only.
    disk_read_only: bool = false,

    /// Expose the disks as NVMe controllers on PCI instead of virtio-blk.
    /// Windows and EDK2 carry NVMe drivers; neither has virtio-blk for Arm.
    storage_nvme: bool = false,
    /// PCI xHCI with USB HID keyboard/tablet for firmware guests.
    enable_usb: bool = false,
    /// Expose disk2 as read-only USB optical media with 2048-byte sectors.
    disk2_optical: bool = false,
    /// Additional read-only USB optical media on xHCI port 4; requires enable_usb.
    disk3_optical_path: ?[]const u8 = null,
    /// Additional read-only USB optical media on xHCI port 5; requires enable_usb.
    disk4_optical_path: ?[]const u8 = null,

    /// Present a QEMU ramfb (linear framebuffer in guest RAM) through fw_cfg
    /// instead of a virtio-gpu PCI device. Windows' boot manager draws into
    /// the UEFI GOP framebuffer directly, which virtio-gpu cannot offer.
    enable_ramfb: bool = false,

    /// Allow EDK2 network/PXE/shell drivers during UEFI boot. Local disk boots
    /// disable them via fw_cfg to skip DXE network binding and PXE timeouts.
    firmware_netboot: bool = false,

    /// Path to secondary disk image (virtio slot 2, typically ISO).
    disk2_path: ?[]const u8 = null,

    /// Whether the secondary disk is read-only (typically true for ISO).
    disk2_read_only: bool = true,

    /// Enable the virtio-gpu display device.
    enable_gpu: bool = false,

    /// Advertise virgl 3D acceleration (experimental translator).
    enable_virgl: bool = false,

    /// Enable the virtio-net device with shared or user networking.
    enable_net: bool = false,
    network_shared: bool = false,
    network_mac: [6]u8 = .{ 2, 0, 0, 0, 0, 1 },

    /// Deny host networking and shared filesystem access without changing slots.
    isolate_host: bool = false,

    /// Expose host-backed local authentication on the native agent port.
    enable_touch_id: bool = false,

    /// Enable the virtio-snd (sound) device. Opt-in: audio is not always
    /// present, so both the DTB virtio count and the slot assignment gate
    /// on this flag.
    enable_snd: bool = false,

    /// Host→guest TCP port forwards (implies enable_net). The slice must
    /// stay valid until startSync() has initialized the devices.
    forwards: []const mininat.Forward = &.{},

    /// Private host Docker socket forwarded to guest TCP port 2375.
    /// The path must stay valid until the machine is deinitialized.
    docker_socket_path: ?[]const u8 = null,

    /// Host directory exported to the guest via 9p (mount tag "host").
    /// The slice must stay valid until startSync() has initialized devices.
    shared_dir: ?[]const u8 = null,
    share_read_only: bool = false,

    /// Restore machine state from this suspend image instead of booting.
    /// The rest of the config (RAM size, devices) must match the config
    /// the image was taken with.
    restore_path: ?[]const u8 = null,

    /// Display size for the virtio-gpu scanout.
    display_width: u32 = 1280,
    display_height: u32 = 800,

    /// Host graphics-memory budget for 2D resources and the Venus window.
    gpu_memory_bytes: u64 = config_policy.gpu_memory_bytes_default,

    /// Virtio-mmio slots reserved for block devices. Disk 2 always sits at
    /// slot 2, so it reserves slot 1 too when there is no primary disk.
    pub fn blockDeviceCount(self: MachineConfig) u8 {
        if (self.disk2_path != null) return 2;
        if (self.disk_path != null) return 1;
        return 0;
    }

    /// Check if firmware boot mode is enabled.
    pub fn isFirmwareBoot(self: MachineConfig) bool {
        if (self.firmware_path) |path| {
            return path.len > 0;
        }
        return false;
    }
};

/// Virtual Machine instance.
/// Number of addressable virtio-mmio slots (console, 2 disks, gpu, spare).
// Routable virtio-mmio slots. Matches MemoryLayout.VIRTIO_COUNT (the
// reserved address space + DTB node count): a maximal device set
// (2 disks + gpu/kbd/mouse + net + rng + p9 + balloon + snd) needs more
// than 8, so the dispatch bound must cover the full reservation.
const VIRTIO_SLOT_COUNT: u64 = 16;

/// Closed set of devices routable through the virtio-mmio aperture. The
/// `inline else` calls are monomorphized and make the shared device contract a
/// compile-time requirement without introducing a vtable.
const VirtioMmioDevice = union(enum) {
    console: *virtio.Console,
    block: *virtio.Block,
    gpu: *virtio.Gpu,
    input: *virtio.Input,
    net: *virtio.Net,
    rng: *virtio.Rng,
    balloon: *virtio.Balloon,
    snd: *virtio.Snd,
    p9: *virtio.P9,
    fs: *virtio.Fs,

    fn setGuestMemory(self: VirtioMmioDevice, memory: GuestMemory) void {
        switch (self) {
            inline else => |device| device.setGuestMemory(memory),
        }
    }

    fn setIrqCallback(self: VirtioMmioDevice, irq: virtio.mmio.Irq) void {
        switch (self) {
            inline else => |device| device.setIrqCallback(irq),
        }
    }

    fn read(self: VirtioMmioDevice, offset: u12) u32 {
        return switch (self) {
            inline else => |device| device.read(offset),
        };
    }

    fn write(self: VirtioMmioDevice, offset: u12, value: u32) void {
        switch (self) {
            inline else => |device| device.write(offset, value),
        }
    }
};

fn SnapshotSection(
    comptime section_name: []const u8,
    comptime field_name: []const u8,
    comptime Codec: type,
) type {
    return struct {
        fn capture(machine: anytype, alloc: Allocator, builder: *snapshot.Builder) !void {
            const device: *const Codec.Device = @field(machine, field_name) orelse return;
            try Codec.append(builder, alloc, section_name, device);
        }

        fn restore(machine: anytype, alloc: Allocator, reader: *const snapshot.Reader) !void {
            const data = reader.section(section_name) orelse return;
            const device: *Codec.Device = @field(machine, field_name) orelse return;
            try Codec.decode(alloc, device, data);
        }
    };
}

/// The single source of truth for machine components persisted in snapshots.
/// Balloon state intentionally resets on restore and therefore has no
/// descriptor here.
const snapshot_sections = .{
    SnapshotSection("gic", "gic_device", snapshot.GicCodec),
    SnapshotSection("icc", "icc_handler", snapshot.IccCodec),
    SnapshotSection("console", "console", snapshot.ConsoleCodec),
    SnapshotSection("blk1", "block", snapshot.BlockCodec),
    SnapshotSection("blk2", "block2", snapshot.BlockCodec),
    SnapshotSection("rng", "rng", snapshot.RngCodec),
    SnapshotSection("net", "net", snapshot.NetCodec),
    SnapshotSection("kbd", "keyboard", snapshot.InputCodec),
    SnapshotSection("mouse", "mouse", snapshot.InputCodec),
    SnapshotSection("p9", "p9", snapshot.P9Codec),
    SnapshotSection("fs", "fs", snapshot.FsCodec),
    SnapshotSection("snd", "snd", snapshot.SndCodec),
    SnapshotSection("gpu", "gpu", snapshot.GpuCodec),
    SnapshotSection("ecam_host", "ecam_host", snapshot.EcamHostCodec),
    SnapshotSection("pci_blk1", "pci_block", snapshot.PciDeviceCodec),
    SnapshotSection("pci_blk2", "pci_block2", snapshot.PciDeviceCodec),
    SnapshotSection("pci_gpu", "pci_gpu", snapshot.PciDeviceCodec),
    SnapshotSection("pci_kbd", "pci_keyboard", snapshot.PciDeviceCodec),
    SnapshotSection("pci_mouse", "pci_mouse", snapshot.PciDeviceCodec),
    SnapshotSection("pci_net", "pci_net", snapshot.PciDeviceCodec),
    SnapshotSection("pci_fs", "pci_fs", snapshot.PciDeviceCodec),
};

/// Console multiport ids for the agent ports (order matches the names
/// passed to Console.init in initVirtioDevices).
const SPICE_PORT: u32 = 1; // com.redhat.spice.0
const QGA_PORT: u32 = 2; // org.qemu.guest_agent.0
const BOBRVM_AGENT_PORT: u32 = 3; // org.bobrvm.agent.0
const BOBRVM_CLIPBOARD_PORT: u32 = 4; // org.bobrvm.clipboard.0

/// A register capture/restore request executed ON the vCPU's owning
/// thread (HVF rejects cross-thread register access). The requester
/// parks the machine, posts the request, kicks the vCPU, and polls
/// `done`; the pause gate in runVcpuLoop performs the operation.
const VcpuSnapRequest = struct {
    kind: enum { capture, restore },
    state: *snapshot.VcpuState,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

const MachTimebase = struct {
    numer: u32 = 1,
    denom: u32 = 1,
};

/// Per-vCPU run state for the synchronous multi-threaded loop, cache-line
/// aligned to prevent false sharing across vCPU threads.
const VcpuRunState = struct {
    pending_irq: std.atomic.Value(bool) align(std.atomic.cache_line) = std.atomic.Value(bool).init(false),
    exec_state: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(VcpuExecState.in_userspace)),
    vtimer_unmask: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Set by a restored secondary once its vCPU exists and its
    /// registers are applied before the restore path proceeds.
    restore_ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    entry_point: u64 = 0,
    context_id: u64 = 0,
    thread: ?std.Thread = null,
    vcpu: ?*hypervisor.Vcpu = null,
    /// Trapped PMU registers; only touched by the owning vCPU thread.
    pmu: Pmu = .{},
    /// BOBRVM_TRACE_EXITS: decode trapped system registers and PSCI calls.
    trace_exits: bool = false,
    /// Pending snapshot register operation (see VcpuSnapRequest).
    snap_request: std.atomic.Value(?*VcpuSnapRequest) = std.atomic.Value(?*VcpuSnapRequest).init(null),

    /// Pause and snapshot coordination. WFI uses wake_pipe because pipe
    /// signals survive the signal-before-wait race and are async-signal-safe.
    wake_mutex: std.Io.Mutex = .init,
    wake_cond: std.Io.Condition = .init,
    wake_pipe: net_compat.WakePipe = .{},
};

const RamOverlayRange = struct {
    start: usize,
    end: usize,
};

pub const Machine = struct {
    alloc: Allocator align(std.atomic.cache_line),
    config: MachineConfig,

    /// Hypervisor VM.
    hv_vm: ?*hypervisor.VM = null,

    /// Guest RAM (host-mapped).
    ram: ?[]align(4096) u8 = null,

    /// Byte ranges in `ram` backed by private file overlays (kernel/initrd or
    /// demand-paged snapshot RAM). Clean non-resident overlay pages report zero
    /// in `mincore(2)` and must not be skipped when writing sparse suspend images.
    ram_overlay_ranges: [2]RamOverlayRange = undefined,
    ram_overlay_count: u8 = 0,
    /// True when guest RAM was demand-paged directly from `restore_path` via
    /// MAP_PRIVATE FileOverlay, allowing `restoreFromFileInner` to skip pread.
    ram_restored_via_overlay: bool = false,

    /// Pflash CODE region (UEFI firmware, host-mapped active prefix).
    pflash_code: ?[]align(4096) u8 = null,
    pflash_code_mapped_len: usize = 0,

    /// Pflash VARS backing store (64 MiB host VA; only `[0..pflash_vars_mapped_len)`
    /// is faulted and mapped into HVF so untouched tail pages stay zero-cost).
    pflash_vars: ?[]align(std.heap.page_size_min) u8 = null,
    pflash_vars_mapped_len: usize = 0,
    /// CFI command interface over `pflash_vars`; the firmware's variable
    /// driver programs the store through it.
    vars_flash: ?Pflash = null,
    /// fw_cfg items served to the firmware (ACPI tables, ramfb, ...).
    fw_cfg: FwCfg = .{},
    /// ACPI payloads referenced by `fw_cfg`; live as long as the machine.
    acpi_blobs: ?acpi.Blobs = null,
    /// Guest-writable fw_cfg "etc/ramfb" configuration (QEMU RAMFBCfg).
    ramfb_config: [RAMFB_CONFIG_SIZE]u8 = @splat(0),
    ramfb_ticker: ?std.Thread = null,
    ramfb_ticker_stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// CNTVOFF applied to every vCPU (guest CNTVCT_EL0 =
    /// mach_absolute_time() - vtimer_offset). Zero on a fresh boot;
    /// set by restore so the guest's monotonic clock continues from
    /// the capture point instead of jumping by the suspend gap.
    vtimer_offset: u64 = 0,

    /// Conversion from mach_absolute_time/CNTVCT ticks to nanoseconds.
    mach_timebase: MachTimebase = .{},

    /// Virtio console device.
    console: ?*virtio.Console = null,
    /// Persisted RX pacer shared across console-exec sessions on this machine.
    console_rx_pacer_lock: std.Io.Mutex = .init,
    console_rx_pacer: ConsoleRxPacer = .{},

    /// Typed bus registration for every active virtio-mmio slot.
    mmio_devices: [VIRTIO_SLOT_COUNT]?VirtioMmioDevice =
        @splat(null),

    /// Virtio block device (primary, slot 1).
    block: ?*virtio.Block = null,

    /// Virtio block device (secondary, slot 2, typically ISO).
    block2: ?*virtio.Block = null,

    /// Virtio GPU device (assigned the slot after the block devices).
    gpu: ?*virtio.Gpu = null,
    gpu_slot: u8 = 0,

    /// Virtio input devices (slots after the GPU, present with it).
    keyboard: ?*virtio.Input = null,
    keyboard_slot: u8 = 0,
    mouse: ?*virtio.Input = null,
    mouse_slot: u8 = 0,

    /// Virtio network device + built-in NAT backend.
    net: ?*virtio.Net = null,
    net_slot: u8 = 0,
    nat: mininat.MiniNat = undefined,
    shared_network: ?*SharedNetwork = null,
    /// Published by device setup and read by the application thread.
    forwarded_ports: [8]std.atomic.Value(u16) = @splat(std.atomic.Value(u16).init(0)),

    /// Virtio entropy device (always present; instant guest RNG seeding).
    rng: ?*virtio.Rng = null,
    rng_slot: u8 = 0,

    /// Virtio memory balloon device (always present; reclaim via MADV_FREE).
    balloon: ?*virtio.Balloon = null,
    balloon_slot: u8 = 0,

    /// Virtio sound device (opt-in, in the slot after the balloon).
    snd: ?*virtio.Snd = null,
    snd_slot: u8 = 0,
    audio: ?*CoreAudio = null,
    usb_scroll_accum_y: i32 = 0,

    /// Virtio 9p shared folder (present with config.shared_dir).
    p9: ?*virtio.P9 = null,
    p9_slot: u8 = 0,

    /// Virtio-fs (FUSE 7.x) shared folder (present with config.shared_dir).
    fs: ?*virtio.Fs = null,
    fs_slot: u8 = 0,

    /// qemu-guest-agent channel on console port QGA_PORT
    /// ("org.qemu.guest_agent.0"). Talks to the stock distro agent.
    qga: ?*agent.Qga = null,

    /// spice-vdagent clipboard channel on console port SPICE_PORT
    /// ("com.redhat.spice.0"). Talks to the stock spice-vdagent daemon.
    vdagent: ?agent.Vdagent = null,

    /// bobrvm-native desktop integration channel on BOBRVM_AGENT_PORT.
    native_agent: ?*agent.Native = null,

    /// Per-user Wayland clipboard integration on BOBRVM_CLIPBOARD_PORT.
    wayland_agent: ?*agent.Native = null,

    /// UART device (PL011 for earlycon).
    uart: virtio.Uart = .{},

    /// Wall clock (PL031 for UEFI and Linux).
    rtc: virtio.Rtc = .{},

    /// GIC (interrupt controller).
    gic_device: ?*gic.Gic = null,

    /// ICC (CPU interface) handler.
    icc_handler: ?*icc.IccHandler = null,

    /// PCIe ECAM host bridge (for UEFI boot).
    ecam_host: ?*pci.EcamHost = null,

    /// Virtio PCI block device (for UEFI boot).
    pci_block: ?*pci.VirtioPciDevice = null,

    /// Secondary virtio PCI block device (typically the installer ISO).
    pci_block2: ?*pci.VirtioPciDevice = null,

    /// Virtio PCI GPU device (UEFI does not discover virtio-mmio displays).
    pci_gpu: ?*pci.VirtioPciDevice = null,
    /// USB HID input and optional installation media at PCI 00:06.0.
    xhci: ?*pci.Xhci = null,
    /// NVMe controllers for disk 1 and disk 2 at PCI 00:00.0 / 00:01.0.
    nvme: [2]?*pci.Nvme = .{ null, null },
    /// virtio-input over PCI for guests without virtio-mmio drivers
    /// (Windows): keyboard at 00:03.0, tablet at 00:04.0.
    pci_keyboard: ?*pci.VirtioPciDevice = null,
    /// virtio-net mirrored onto PCI for firmware boots (Windows has no
    /// virtio-mmio driver; NetKVM binds virtio-net-pci).
    pci_net: ?*pci.VirtioPciDevice = null,
    pci_mouse: ?*pci.VirtioPciDevice = null,
    /// virtio-fs mirrored onto PCI for firmware (UEFI) boots so guests without
    /// DTB virtio-mmio discovery can mount shared folders over virtio-fs-pci.
    pci_fs: ?*pci.VirtioPciDevice = null,
    /// Devices currently asserting each shared INTx line (bit = slot / 4).
    pci_intx_asserted: [4]u8 = .{ 0, 0, 0, 0 },

    /// Console output callback.
    console_output: ?*const fn ([]const u8, ?*anyopaque) void = null,
    console_userdata: ?*anyopaque = null,

    /// Frame ready callback (applied to the GPU at device init).
    frame_callback: ?*const fn (?*anyopaque) void = null,
    frame_userdata: ?*anyopaque = null,
    frame_readback_required: bool = false,

    /// Initrd tracking (for DTB generation).
    initrd_start: u64 = 0,
    initrd_end: u64 = 0,

    /// Running state.
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Durable notification for callers waiting through startup and restore.
    /// The pipe preserves a transition that races with the wait itself.
    start_pipe: net_compat.WakePipe = .{},

    /// Set before or during startup to prevent the vCPU loop from beginning.
    /// Embedded runtimes prepare this token before spawning the owning thread,
    /// so an immediate Stop cannot be lost before startSyncPrepared enters.
    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Set when the guest asked for a reboot (PSCI SYSTEM_RESET); the
    /// embedder decides whether to start a fresh machine.
    reset_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Paused: vCPU threads park on their wake condvars instead of
    /// entering hv_vcpu_run. All guest state (RAM, registers, devices)
    /// is preserved, unlike stop.
    paused: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Pending IRQ flag (set by GIC when interrupt should be injected).
    /// Per-CPU run state (allocated for vcpu_count at init).
    cpu_states: []VcpuRunState = &.{},

    /// Event-driven wakeup bitmask for host-producer queues polled by vCPU 0
    /// (see HostPoll). Avoids unconditional device polling on every VM exit.
    host_poll_mask: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    /// Machine-wide lock ("big machine lock"): serializes device and GIC
    /// state across vCPU threads and host input threads.
    machine_lock: std.Io.Mutex = .init,

    const alloc_align = std.mem.Alignment.fromByteUnits(
        @max(@alignOf(Machine), @alignOf(VcpuRunState)),
    );
    const cpu_states_offset = std.mem.alignForward(
        usize,
        @sizeOf(Machine),
        @alignOf(VcpuRunState),
    );

    pub const Error = hypervisor.Error ||
        Allocator.Error ||
        std.posix.MMapError ||
        std.Io.File.OpenError ||
        std.Io.File.ReadPositionalError ||
        std.Io.File.StatError ||
        std.Thread.SpawnError ||
        error{
            InvalidVcpuCount,
            InvalidVcpuIdentity,
            InvalidOpticalImage,
            InvalidUsbConfiguration,
            KernelTooLarge,
            InitrdTooLarge,
            FirmwareTooLarge,
            EmptyBootImage,
            RestoreFailed,
            StartCancelled,
            WakePipeFailed,
        };

    pub fn init(alloc: Allocator, config: MachineConfig) Error!*Machine {
        if ((config.disk3_optical_path != null or config.disk4_optical_path != null) and
            !config.enable_usb) return error.Unsupported;
        if ((config.disk2_optical and !config.enable_usb) or
            (config.enable_usb and !config.isFirmwareBoot())) return error.InvalidUsbConfiguration;
        if (config.enable_usb and config.restore_path != null) return error.Unsupported;
        if (config.vcpu_count == 0 or config.vcpu_count > config_policy.vcpu_count_max)
            return error.InvalidVcpuCount;
        log.info("initializing machine: {}MB RAM, {} vCPUs", .{
            config.ram_size / (1024 * 1024),
            config.vcpu_count,
        });

        const cpu_states_bytes = std.math.mul(
            usize,
            config.vcpu_count,
            @sizeOf(VcpuRunState),
        ) catch return error.OutOfMemory;
        const allocation_bytes = std.math.add(usize, cpu_states_offset, cpu_states_bytes) catch
            return error.OutOfMemory;
        const allocation = try alloc.alignedAlloc(u8, alloc_align, allocation_bytes);
        errdefer alloc.free(allocation);
        const machine: *Machine = @ptrCast(@alignCast(allocation.ptr));
        const cpu_states_ptr: [*]VcpuRunState = @ptrCast(@alignCast(
            allocation.ptr + cpu_states_offset,
        ));
        const cpu_states = cpu_states_ptr[0..config.vcpu_count];

        machine.* = .{
            .alloc = alloc,
            .config = config,
            .cpu_states = cpu_states,
            .mach_timebase = hostMachTimebase(),
        };
        machine.start_pipe = net_compat.WakePipe.init() catch
            return error.WakePipeFailed;
        errdefer machine.start_pipe.deinit();
        var wake_pipes_initialized: usize = 0;
        errdefer for (machine.cpu_states[0..wake_pipes_initialized]) |*state| {
            state.wake_pipe.deinit();
        };
        for (machine.cpu_states) |*state| {
            state.* = .{};
            state.wake_pipe = net_compat.WakePipe.init() catch
                return error.WakePipeFailed;
            wake_pipes_initialized += 1;
        }

        return machine;
    }

    pub fn deinit(self: *Machine) void {
        self.stop();
        self.uart.flushTx();
        if (self.console) |console| console.flushTx();
        self.mmio_devices = @splat(null);
        if (self.acpi_blobs) |*blobs| blobs.deinit(self.alloc);
        self.acpi_blobs = null;
        if (self.ramfb_ticker) |thread| {
            self.ramfb_ticker_stop.store(true, .release);
            thread.join();
            self.ramfb_ticker = null;
        }

        if (self.console) |console| {
            console.deinit();
        }

        if (self.block) |block| {
            block.deinit();
        }

        if (self.block2) |block2| {
            block2.deinit();
        }

        if (self.gpu) |gpu_dev| {
            gpu_dev.deinit();
            self.gpu = null;
        }

        if (self.keyboard) |kbd| {
            kbd.deinit();
            self.keyboard = null;
        }

        if (self.mouse) |mouse| {
            mouse.deinit();
            self.mouse = null;
        }

        if (self.net) |net| {
            if (self.shared_network) |shared| {
                shared.destroy(self.alloc);
                self.shared_network = null;
            }
            self.nat.stop();
            net.deinit();
            self.net = null;
        }

        if (self.rng) |rng_dev| {
            rng_dev.deinit();
            self.rng = null;
        }

        if (self.p9) |p9_dev| {
            p9_dev.deinit();
            self.p9 = null;
        }

        if (self.fs) |fs_dev| {
            fs_dev.deinit();
            self.fs = null;
        }

        if (self.balloon) |balloon_dev| {
            balloon_dev.deinit();
            self.balloon = null;
        }

        if (self.audio) |audio_dev| {
            if (self.snd) |snd_dev| snd_dev.setSink(.{});
            audio_dev.destroy();
            self.audio = null;
        }

        if (self.snd) |snd_dev| {
            snd_dev.deinit();
            self.snd = null;
        }

        if (self.qga) |q| {
            q.deinit();
            self.alloc.destroy(q);
            self.qga = null;
        }

        if (self.vdagent) |*v| {
            v.deinit();
            self.vdagent = null;
        }

        if (self.native_agent) |native| {
            native.deinit();
            self.alloc.destroy(native);
            self.native_agent = null;
        }

        if (self.wayland_agent) |native| {
            native.deinit();
            self.alloc.destroy(native);
            self.wayland_agent = null;
        }

        if (self.icc_handler) |handler| {
            handler.deinit(self.alloc);
            self.icc_handler = null;
        }

        if (self.gic_device) |gic_dev| {
            gic_dev.deinit();
            self.gic_device = null;
        }

        if (self.pci_block) |pci_blk| {
            pci_blk.deinit();
            self.pci_block = null;
        }

        if (self.pci_block2) |pci_blk| {
            pci_blk.deinit();
            self.pci_block2 = null;
        }

        if (self.pci_gpu) |pci_gpu| {
            pci_gpu.deinit();
            self.pci_gpu = null;
        }
        if (self.xhci) |device| {
            device.deinit();
            self.xhci = null;
        }
        for (&self.nvme) |*slot| {
            if (slot.*) |device| device.deinit();
            slot.* = null;
        }
        if (self.pci_keyboard) |device| {
            device.deinit();
            self.pci_keyboard = null;
        }
        if (self.pci_mouse) |device| {
            device.deinit();
            self.pci_mouse = null;
        }
        if (self.pci_net) |device| {
            device.deinit();
            self.pci_net = null;
        }
        if (self.pci_fs) |device| {
            device.deinit();
            self.pci_fs = null;
        }

        if (self.ecam_host) |ecam| {
            ecam.deinit();
            self.ecam_host = null;
        }

        // Clean up hypervisor (vCPUs then VM)
        self.cleanupHypervisor();
        for (self.cpu_states) |*state| state.wake_pipe.deinit();
        self.start_pipe.deinit();
        const allocation_bytes = cpu_states_offset + self.cpu_states.len * @sizeOf(VcpuRunState);
        self.cpu_states = &.{};

        const allocation_ptr: [*]align(alloc_align.toByteUnits()) u8 = @ptrCast(@alignCast(self));
        self.alloc.free(allocation_ptr[0..allocation_bytes]);
    }

    /// Set frame ready callback (must be called before start).
    pub fn setFrameCallback(
        self: *Machine,
        callback: *const fn (?*anyopaque) void,
        userdata: ?*anyopaque,
    ) void {
        self.frame_callback = callback;
        self.frame_userdata = userdata;
    }

    /// Keep CPU pixels for a 3D scanout even when IOSurface direct-present is
    /// available. Forwards immediately if the GPU is already initialized.
    pub fn setFrameReadbackRequired(self: *Machine, required: bool) void {
        self.frame_readback_required = required;
        if (self.gpu) |gpu| gpu.setCpuScanoutRequired(required);
    }

    /// Inject host input into the guest consoles. Thread-safe: buffers
    /// are drained on the vCPU thread.
    pub fn injectConsoleInput(self: *Machine, data: []const u8) void {
        self.machine_lock.lockUncancelable(global.io());
        self.uart.queueInput(data);
        self.machine_lock.unlock(global.io());
        if (self.console) |console| console.queueInput(data) catch {};
        self.signalHostPoll(HostPoll.console);
    }

    pub const ConsoleRxSnapshot = struct {
        uart_drains: u64 = 0,
        console_drains: u64 = 0,
    };

    /// Stateful RX pacer tracking per-device drain progression and sustained
    /// full-buffer duration across calls so an inactive secondary console that
    /// drains an initial pre-posted batch and then stalls at `avail == 0`
    /// cannot deadlock writes to the active console, while a fast secondary
    /// console can never bypass or overflow an active PL011 UART.
    pub const ConsoleRxPacer = struct {
        /// Monotonic elapsed duration with `avail == 0` and zero drain progress
        /// on a device before treating it as stalled and bypassing it in favor
        /// of the other active device.
        pub const STALL_DURATION_NS: u64 = 150 * std.time.ns_per_ms;

        base: ConsoleRxSnapshot = .{},
        initialized: bool = false,
        last_uart_drains: u64 = 0,
        last_console_drains: u64 = 0,
        uart_drains_at_last_console_drain: u64 = 0,
        console_drains_at_last_uart_drain: u64 = 0,
        uart_full_since_ns: ?u64 = null,
        console_full_since_ns: ?u64 = null,

        pub fn init(base: ConsoleRxSnapshot) ConsoleRxPacer {
            return .{
                .base = base,
                .initialized = true,
                .last_uart_drains = base.uart_drains,
                .last_console_drains = base.console_drains,
                .uart_drains_at_last_console_drain = base.uart_drains,
                .console_drains_at_last_uart_drain = base.console_drains,
            };
        }

        pub fn pace(
            self: *ConsoleRxPacer,
            uart_drains: u64,
            console_drains: u64,
            has_console: bool,
            uart_avail: usize,
            console_avail: usize,
            is_initial_write: bool,
            now_ns: u64,
        ) usize {
            if (!self.initialized) {
                self.* = ConsoleRxPacer.init(.{
                    .uart_drains = uart_drains,
                    .console_drains = console_drains,
                });
            }

            const uart_advanced = uart_drains > self.last_uart_drains;
            if (uart_advanced) {
                self.last_uart_drains = uart_drains;
                self.console_drains_at_last_uart_drain = console_drains;
            }
            const console_advanced = has_console and console_drains > self.last_console_drains;
            if (console_advanced) {
                self.last_console_drains = console_drains;
                self.uart_drains_at_last_console_drain = uart_drains;
            }

            if (!has_console) {
                self.uart_full_since_ns = null;
                self.console_full_since_ns = null;
                return uart_avail;
            }

            if (uart_avail > 0 or uart_advanced) {
                self.uart_full_since_ns = null;
            } else if (console_avail > 0) {
                self.uart_full_since_ns = self.uart_full_since_ns orelse now_ns;
            }

            if (console_avail > 0 or console_advanced) {
                self.console_full_since_ns = null;
            } else if (uart_avail > 0) {
                self.console_full_since_ns = self.console_full_since_ns orelse now_ns;
            }

            const uart_stalled = if (self.uart_full_since_ns) |since_ns|
                (now_ns -| since_ns) >= STALL_DURATION_NS
            else
                false;
            const console_stalled = if (self.console_full_since_ns) |since_ns|
                (now_ns -| since_ns) >= STALL_DURATION_NS
            else
                false;

            const uart_outpaced_console =
                uart_drains > self.base.uart_drains and
                uart_drains > self.uart_drains_at_last_console_drain;
            const console_outpaced_uart =
                console_drains > self.base.console_drains and
                console_drains > self.console_drains_at_last_uart_drain;

            return paceConsoleRxAvailable(
                uart_outpaced_console,
                console_outpaced_uart,
                uart_stalled,
                console_stalled,
                has_console,
                uart_avail,
                console_avail,
                is_initial_write,
            );
        }
    };

    /// Snapshot cumulative RX drain counters for UART and virtio-console so a
    /// session can detect which device is actively draining during writes.
    pub fn consoleRxSnapshot(self: *const Machine) ConsoleRxSnapshot {
        return .{
            .uart_drains = self.uart.rxDrainCount(),
            .console_drains = if (self.console) |c| c.rxDrainCount() else 0,
        };
    }

    /// Compute effective free RX bytes given per-device drain activity and
    /// sustained stall state. When both devices have free space, always paces
    /// to `@min(uart_avail, console_avail)` so a secondary console cannot
    /// overflow an active PL011 UART. A full device (`avail == 0`) is bypassed
    /// only after remaining full without draining across the stall threshold
    /// while the other device has space and is draining (or on the first chunk).
    pub fn paceConsoleRxAvailable(
        uart_draining: bool,
        console_draining: bool,
        uart_stalled: bool,
        console_stalled: bool,
        has_console: bool,
        uart_avail: usize,
        console_avail: usize,
        is_initial_write: bool,
    ) usize {
        if (!has_console) return uart_avail;
        if (uart_avail > 0 and console_avail > 0) return @min(uart_avail, console_avail);
        if (uart_avail == 0 and console_avail > 0) {
            if (uart_stalled and (console_draining or is_initial_write)) return console_avail;
            return 0;
        }
        if (console_avail == 0 and uart_avail > 0) {
            if (console_stalled and (uart_draining or is_initial_write)) return uart_avail;
            return 0;
        }
        return 0;
    }

    /// Free bytes available for the next write in a session tracked by `pacer`.
    pub fn consoleRxAvailableSince(
        self: *Machine,
        pacer: *ConsoleRxPacer,
        is_initial_write: bool,
    ) usize {
        const uart_drains = self.uart.rxDrainCount();
        const uart_avail = self.uart.rxAvailable();

        var has_console = false;
        var console_drains: u64 = 0;
        var console_avail: usize = 0;
        if (self.console) |console| {
            has_console = true;
            console_drains = console.rxDrainCount();
            console_avail = console.inputAvailable();
        }

        return pacer.pace(
            uart_drains,
            console_drains,
            has_console,
            uart_avail,
            console_avail,
            is_initial_write,
            monotonicNs(),
        );
    }

    /// Free bytes available for the next write using the machine's persisted
    /// RX pacer so stall tracking carries across both reused and fresh sessions.
    pub fn consoleRxAvailableForSession(self: *Machine, is_initial_write: bool) usize {
        const io = global.io();
        self.console_rx_pacer_lock.lockUncancelable(io);
        defer self.console_rx_pacer_lock.unlock(io);
        return self.consoleRxAvailableSince(&self.console_rx_pacer, is_initial_write);
    }

    /// Free bytes available across active guest console RX buffers so chunked
    /// writers can pace output without overflowing UART (4 KiB) or virtio-console
    /// (64 KiB). Uses the machine's persisted RX pacer.
    pub fn consoleRxAvailable(self: *Machine) usize {
        return self.consoleRxAvailableForSession(false);
    }

    /// Update the guest-visible character-cell dimensions. PL011 has no size
    /// protocol; virtio-console reports this through its configuration space.
    pub fn resizeConsole(self: *Machine, size: console_session.Size) void {
        assert(size.columns > 0);
        assert(size.rows > 0);
        self.machine_lock.lockUncancelable(global.io());
        self.config.console_size = size;
        if (self.console) |console| console.resize(size.columns, size.rows);
        self.machine_lock.unlock(global.io());
        self.signalHostPoll(HostPoll.console);
    }

    /// Log the GIC's SPI state (BOBRVM_KEY_FIFO "g" command).
    pub fn dumpGicState(self: *Machine) void {
        const gic_dev = self.gic_device orelse return;
        self.machine_lock.lockUncancelable(global.io());
        defer self.machine_lock.unlock(global.io());
        gic_dev.dumpState();
        log.info("pci intx asserted: {any}", .{self.pci_intx_asserted});
    }

    /// Inject a keyboard event (evdev keycode). Thread-safe.
    pub fn injectKey(self: *Machine, keycode: u16, pressed: bool) void {
        self.injectKeyAction(keycode, if (pressed) .press else .release);
    }

    /// Inject a keyboard event with an explicit evdev action. Thread-safe.
    pub fn injectKeyAction(self: *Machine, keycode: u16, action: KeyAction) void {
        if (self.xhci) |usb| {
            self.machine_lock.lockUncancelable(global.io());
            if (action != .repeat) usb.devices[0].?.keyboard.implementation.key(keycode, action == .press);
            self.machine_lock.unlock(global.io());
            self.signalHostPoll(HostPoll.xhci);
            return;
        }
        const kbd = self.keyboard orelse return;
        kbd.injectKeyAction(keycode, action) catch {};
        self.signalHostPoll(HostPoll.keyboard);
    }

    /// Inject a mouse button event (evdev BTN_*). Thread-safe.
    pub fn injectMouseButton(self: *Machine, button: u16, pressed: bool) void {
        if (self.xhci) |usb| {
            self.machine_lock.lockUncancelable(global.io());
            usb.devices[1].?.tablet.implementation.button(button, pressed);
            self.machine_lock.unlock(global.io());
            self.signalHostPoll(HostPoll.xhci);
            return;
        }
        const mouse = self.mouse orelse return;
        mouse.injectButton(button, pressed) catch {};
        self.signalHostPoll(HostPoll.mouse);
    }

    /// Inject an absolute pointer position in the range 0..32767. Thread-safe.
    pub fn injectMousePosition(self: *Machine, x: i32, y: i32) void {
        if (self.xhci) |usb| {
            self.machine_lock.lockUncancelable(global.io());
            usb.devices[1].?.tablet.implementation.pointer(x, y);
            self.machine_lock.unlock(global.io());
            self.signalHostPoll(HostPoll.xhci);
            return;
        }
        const mouse = self.mouse orelse return;
        mouse.injectAbsolute(x, y) catch {};
        self.signalHostPoll(HostPoll.mouse);
    }

    /// Inject scroll wheel motion. Thread-safe.
    pub fn injectScroll(self: *Machine, dx: i32, dy: i32) void {
        if (self.xhci) |usb| {
            self.machine_lock.lockUncancelable(global.io());
            usb.devices[1].?.tablet.implementation.scroll(dy);
            self.machine_lock.unlock(global.io());
            self.signalHostPoll(HostPoll.xhci);
            return;
        }
        const mouse = self.mouse orelse return;
        mouse.injectScroll(dx, dy) catch {};
        self.signalHostPoll(HostPoll.mouse);
    }

    /// Inject high-resolution scroll motion (120 units per legacy detent). Thread-safe.
    pub fn injectScrollHiRes(self: *Machine, dx_hi_res: i32, dy_hi_res: i32) void {
        if (self.xhci) |usb| {
            self.machine_lock.lockUncancelable(global.io());
            self.usb_scroll_accum_y +|= dy_hi_res;
            const detents = @divTrunc(self.usb_scroll_accum_y, virtio.input.HI_RES_UNITS_PER_DETENT);
            self.usb_scroll_accum_y = @rem(
                self.usb_scroll_accum_y,
                virtio.input.HI_RES_UNITS_PER_DETENT,
            );
            if (detents != 0) {
                usb.devices[1].?.tablet.implementation.scroll(detents);
            }
            self.machine_lock.unlock(global.io());
            if (detents != 0) self.signalHostPoll(HostPoll.xhci);
            return;
        }
        const mouse = self.mouse orelse return;
        mouse.injectScrollHiRes(dx_hi_res, dy_hi_res) catch {};
        self.signalHostPoll(HostPoll.mouse);
    }

    fn vdagentSend(self: *Machine, data: []const u8) void {
        const console = self.console orelse return;
        console.queuePortInput(SPICE_PORT, data) catch {};
        self.signalHostPoll(HostPoll.console);
    }

    fn vdagentFeed(self: *Machine, data: []const u8) void {
        if (self.vdagent) |*v| v.feed(data);
    }

    /// Wire host-clipboard integration: `on_guest_clipboard` fires (on the
    /// vCPU thread) when the guest copies text; `request_host_clipboard`
    /// fires when the guest wants to paste — answer with
    /// sendHostClipboard().
    pub fn setClipboardHandlers(
        self: *Machine,
        on_guest_clipboard: *const fn ([]const u8, ?*anyopaque) void,
        request_host_clipboard: *const fn (?*anyopaque) void,
        userdata: ?*anyopaque,
    ) void {
        if (self.vdagent) |*v| {
            v.setClipboardHandlers(
                agent.vdagent.GuestClipboard.initRaw(on_guest_clipboard, userdata),
                agent.vdagent.HostClipboardRequest.initRaw(request_host_clipboard, userdata),
            );
        }
        if (self.wayland_agent) |native| {
            native.setClipboardHandlers(
                agent.native.GuestClipboard.initRaw(on_guest_clipboard, userdata),
                agent.native.HostClipboardRequest.initRaw(request_host_clipboard, userdata),
            );
        }
    }

    /// Announce a host clipboard change to the guest. Thread-safe.
    pub fn hostClipboardGrab(self: *Machine) void {
        if (self.vdagent) |*v| v.hostClipboardGrab();
        if (self.wayland_agent) |native| native.hostClipboardGrab();
    }

    /// Deliver host clipboard text (answers the guest's request).
    pub fn sendHostClipboard(self: *Machine, text: []const u8) void {
        if (self.vdagent) |*v| v.sendClipboard(text);
        if (self.wayland_agent) |native| native.sendClipboard(text);
    }

    pub fn setAuthenticationHandlers(
        self: *Machine,
        request: *const fn (u64, agent.native.AuthenticationRequest, ?*anyopaque) void,
        cancel: *const fn (u64, ?*anyopaque) void,
        userdata: ?*anyopaque,
    ) void {
        const native = self.native_agent orelse return;
        native.setAuthenticationHandlers(
            agent.native.HostAuthenticationRequest.initRaw(request, userdata),
            agent.native.HostAuthenticationCancel.initRaw(cancel, userdata),
        );
    }

    pub fn completeAuthentication(
        self: *Machine,
        request_id: u64,
        result: agent.native.AuthenticationResult,
    ) void {
        const native = self.native_agent orelse return;
        native.completeAuthentication(request_id, result);
    }

    /// Send bytes to the guest agent port (host→guest). Thread-safe.
    fn qgaSend(self: *Machine, data: []const u8) void {
        const console = self.console orelse return;
        console.queuePortInput(QGA_PORT, data) catch {};
        self.signalHostPoll(HostPoll.console);
    }

    /// Guest agent port output (guest→host); runs on the vCPU thread.
    fn qgaFeed(self: *Machine, data: []const u8) void {
        if (self.qga) |q| q.feed(data);
    }

    fn nativeAgentSend(self: *Machine, data: []const u8) void {
        const console = self.console orelse return;
        console.queuePortInput(BOBRVM_AGENT_PORT, data) catch {};
        self.signalHostPoll(HostPoll.console);
    }

    fn nativeAgentFeed(self: *Machine, data: []const u8) void {
        if (self.native_agent) |native| native.feed(data);
    }

    fn waylandAgentSend(self: *Machine, data: []const u8) void {
        const console = self.console orelse return;
        console.queuePortInput(BOBRVM_CLIPBOARD_PORT, data) catch {};
        self.signalHostPoll(HostPoll.console);
    }

    fn waylandAgentFeed(self: *Machine, data: []const u8) void {
        if (self.wayland_agent) |native| native.feed(data);
    }

    fn initializeForwards(self: *Machine) Error!void {
        // Reserve manual ports before automatic SSH can reuse a remembered port.
        for ([_]bool{ false, true }) |automatic| {
            for (self.config.forwards, 0..) |forward, index| {
                if (forward.guest_port == 0 or forward.automatic != automatic) continue;
                const port = self.nat.addForward(forward) catch |err| {
                    log.err("port forward {}->{} failed: {} (port in use?)", .{
                        forward.host_port, forward.guest_port, err,
                    });
                    return error.Unexpected;
                };
                if (index < self.forwarded_ports.len) {
                    self.forwarded_ports[index].store(port, .release);
                }
            }
        }
    }

    pub fn guestToolsStatus(self: *const Machine) agent.native.Status {
        if (self.native_agent) |native| {
            if (native.status() == .protocol_error) return .protocol_error;
            if (native.status() == .ready) return .ready;
        }
        if (self.wayland_agent) |native| {
            if (native.status() == .protocol_error) return .protocol_error;
            if (native.status() == .ready) return .ready;
        }
        if (self.qga) |q| if (q.isConnected()) return .ready;
        if (self.vdagent) |*v| if (v.isConnected()) return .ready;
        if (self.native_agent) |native| return native.status();
        if (self.wayland_agent) |native| return native.status();
        return .disconnected;
    }

    pub fn guestToolsCapabilities(self: *const Machine) u64 {
        var capabilities: u64 = 0;
        if (self.native_agent) |native| capabilities |= native.capabilities();
        if (self.wayland_agent) |native| capabilities |= native.capabilities();
        if (self.qga) |q| {
            if (q.isConnected()) capabilities |= agent.native.HostCapability.management;
        }
        if (self.vdagent) |*v| {
            if (v.isConnected()) capabilities |= agent.native.HostCapability.clipboard;
        }
        return capabilities;
    }

    pub fn sendFileToGuest(self: *Machine, path: []const u8) !void {
        const native = self.native_agent orelse return error.AgentUnavailable;
        if (native.capabilities() & agent.native.HostCapability.file_transfer == 0) {
            return error.AgentUnavailable;
        }
        try native.offerFile(path);
    }

    /// Ask the guest to shut down gracefully via qemu-guest-agent
    /// (requires the agent running in the guest). The guest then powers
    /// off through the normal PSCI SYSTEM_OFF path. Thread-safe.
    pub fn requestGuestShutdown(self: *Machine) void {
        if (self.qga) |q| q.shutdown("powerdown");
    }

    pub fn requestGuestReboot(self: *Machine) void {
        if (self.qga) |q| q.shutdown("reboot");
    }

    pub fn trimGuestFilesystems(self: *Machine) void {
        if (self.qga) |q| q.trimFilesystems();
    }

    pub fn guestManagementReady(self: *const Machine) bool {
        if (self.qga) |q| return q.isConnected();
        return false;
    }

    /// Host wall clock in nanoseconds (zig 0.16 moved timestamps into Io).
    fn hostRealNs() i64 {
        return @intCast(std.Io.Clock.real.now(global.io()).nanoseconds);
    }

    /// Probe guest-agent liveness (response visible via qga state/logs).
    pub fn pingGuestAgent(self: *Machine) void {
        if (self.qga) |q| {
            q.sync(@divTrunc(hostRealNs(), std.time.ns_per_ms));
            q.ping();
        }
    }

    /// Set the guest wall clock to the host's (for restore-from-disk).
    pub fn syncGuestTime(self: *Machine) void {
        if (self.qga) |q| q.setTime(hostRealNs());
    }

    /// Ask the agent for guest interface IPs (lands in qga.guest_ips).
    pub fn queryGuestIps(self: *Machine) void {
        if (self.qga) |q| q.queryNetworkInterfaces();
    }

    pub const GuestExecResult = struct {
        exit_code: i64,
        signal: ?i64,
        stdout: []u8,
        stderr: []u8,
        out_truncated: bool,
        err_truncated: bool,

        pub fn deinit(self: *GuestExecResult, alloc: Allocator) void {
            alloc.free(self.stdout);
            alloc.free(self.stderr);
        }
    };

    /// Run a program in the guest via qemu-guest-agent and wait for it
    /// to exit. Output is capped by the agent (16 MiB per stream by
    /// default) and the returned buffers are owned by the caller. The
    /// guest must allow guest-exec (automation.enable in the guest
    /// module). Watched qga requests are single-slot, so callers must
    /// not interleave this with other watched operations (snapshots).
    pub fn guestExec(
        self: *Machine,
        argv: []const []const u8,
        timeout_ms: u32,
    ) !GuestExecResult {
        const qga = self.qga orelse return error.AgentUnavailable;
        if (!qga.isConnected()) return error.AgentUnavailable;

        const spawn = try qga.exec(argv);
        try self.waitForQgaResponse(qga, spawn);
        const pid = qga.execPid() orelse return error.AgentRejected;

        var waited_ms: u32 = 0;
        while (true) {
            const poll = qga.execStatusRequest(pid);
            try self.waitForQgaResponse(qga, poll);
            var result = try qga.copyExecResult(self.alloc);
            if (result.status.exited) {
                return .{
                    .exit_code = result.status.exit_code orelse -1,
                    .signal = result.status.signal,
                    .stdout = result.out,
                    .stderr = result.err,
                    .out_truncated = result.status.out_truncated,
                    .err_truncated = result.status.err_truncated,
                };
            }
            result.deinit(self.alloc);
            if (waited_ms >= timeout_ms) return error.ExecTimeout;
            std.Io.Clock.Duration.sleep(.{
                .raw = .{ .nanoseconds = 20 * std.time.ns_per_ms },
                .clock = .awake,
            }, global.io()) catch {};
            waited_ms += 20;
        }
    }

    /// Request a live guest display resolution change (host window resized).
    /// Thread-safe: takes the machine lock, which serializes against all GPU
    /// MMIO/queue processing on the vCPU thread. Lock order (machine_lock ->
    /// scanout_mutex -> GIC via the irq callback) matches handleMmio's.
    pub fn requestDisplayResize(self: *Machine, width: u32, height: u32) void {
        const gpu = self.gpu orelse return;
        log.info("display resize requested: {}x{}", .{ width, height });
        self.machine_lock.lockUncancelable(global.io());
        gpu.resizeDisplay(width, height);
        self.machine_lock.unlock(global.io());
        // Wake the guest from WFI so the config-change IRQ lands promptly.
        self.kickCpu(0);
    }

    /// Set console output callback.
    pub fn setConsoleOutput(
        self: *Machine,
        callback: *const fn ([]const u8, ?*anyopaque) void,
        userdata: ?*anyopaque,
    ) void {
        self.console_output = callback;
        self.console_userdata = userdata;
    }

    /// Clean up hypervisor resources.
    /// VM.destroy() handles vCPU cleanup internally.
    fn cleanupHypervisor(self: *Machine) void {
        // Destroy the VM (this also destroys vCPUs and unmaps memory)
        if (self.hv_vm) |vm| {
            vm.destroy();
            self.hv_vm = null;
        }
        if (self.pflash_vars) |vars| {
            std.posix.munmap(vars);
            self.pflash_vars = null;
        }
        self.pflash_code = null;
        self.pflash_code_mapped_len = 0;
        self.pflash_vars_mapped_len = 0;
        self.vars_flash = null;
        self.ram = null;
        self.ram_overlay_count = 0;
        self.ram_restored_via_overlay = false;
    }

    /// Stop the machine.
    /// Async-signal-safe stop request: only an atomic store and the
    /// hv_vcpus_exit/write syscalls — no locks, no allocation. Safe to call
    /// from a signal handler; the durable pipe byte wakes a WFI-halted vCPU.
    pub fn requestStop(self: *Machine) void {
        self.stop_requested.store(true, .release);
        self.running.store(false, .release);
        self.start_pipe.signal();
        self.wakeAllVcpus();
    }

    /// Pull every vCPU out of WFI or hv_vcpu_run so it re-checks `running`.
    fn wakeAllVcpus(self: *Machine) void {
        for (self.cpu_states) |*state| {
            state.wake_pipe.signal();
            if (state.vcpu) |v| v.forceExit() catch {};
        }
    }

    /// True once startup (including any restore) has finished and the
    /// vCPUs are entering the run loop. Used to time warm restore.
    /// True once the guest requested a reboot through PSCI SYSTEM_RESET.
    pub fn resetRequested(self: *const Machine) bool {
        return self.reset_requested.load(.acquire);
    }

    pub fn isRunning(self: *const Machine) bool {
        return self.running.load(.acquire) and !self.stop_requested.load(.acquire);
    }

    /// Wait until restore has completed and the vCPU loop can accept input.
    /// Stop and startup failure both wake the wait and return false.
    pub fn waitUntilRunning(self: *Machine, timeout_ns: u64) bool {
        const deadline_ns = monotonicNs() +| timeout_ns;
        while (!self.isRunning()) {
            if (self.stop_requested.load(.acquire)) return false;
            const now_ns = monotonicNs();
            if (now_ns >= deadline_ns) return false;
            self.start_pipe.wait(deadline_ns - now_ns) catch return false;
        }
        return true;
    }

    /// Publish startup unless a concurrent stop request won the race. The
    /// second check closes the window between observing stop and publishing
    /// running; a later request clears running itself.
    fn markRunning(self: *Machine) bool {
        if (self.stop_requested.load(.acquire)) return false;
        self.running.store(true, .release);
        self.start_pipe.signal();
        for (self.cpu_states) |*state| {
            state.wake_mutex.lockUncancelable(global.io());
            state.wake_cond.signal(global.io());
            state.wake_mutex.unlock(global.io());
        }
        if (!self.stop_requested.load(.acquire)) return true;
        self.running.store(false, .release);
        return false;
    }

    pub fn stop(self: *Machine) void {
        self.stop_requested.store(true, .release);
        self.start_pipe.signal();
        for (self.cpu_states) |*state| {
            state.wake_mutex.lockUncancelable(global.io());
            state.wake_cond.signal(global.io());
            state.wake_mutex.unlock(global.io());
        }
        if (!self.running.load(.acquire)) return;

        log.info("stopping machine", .{});

        self.running.store(false, .release);

        // Kick every sync-loop vCPU out of hv_vcpu_run and wake both WFI
        // pipe waits and pause/snapshot condition waits.
        for (self.cpu_states) |*state| {
            state.wake_pipe.signal();
            state.wake_mutex.lockUncancelable(global.io());
            state.wake_cond.signal(global.io());
            state.wake_mutex.unlock(global.io());
            if (state.vcpu) |v| v.forceExit() catch {};
        }

        log.info("machine stop requested", .{});
    }

    /// Freeze the guest in place: vCPUs are kicked out of hv_vcpu_run and
    /// park on their wake condvars; RAM, registers and device state stay
    /// intact. Thread-safe (atomics + syscalls only). Guest wall-clock
    /// time keeps advancing while paused (CNTVCT is host-time based), so
    /// the guest sees a time jump on resume.
    pub fn pause(self: *Machine) void {
        if (!self.running.load(.acquire)) return;
        if (self.paused.swap(true, .acq_rel)) return;
        log.info("pausing machine", .{});
        for (self.cpu_states) |*state| {
            state.wake_pipe.signal();
            if (state.vcpu) |v| v.forceExit() catch {};
        }
    }

    /// Resume a paused guest exactly where it stopped. Thread-safe.
    pub fn unpause(self: *Machine) void {
        if (!self.paused.swap(false, .acq_rel)) return;
        log.info("resuming machine", .{});
        for (self.cpu_states) |*state| {
            state.wake_mutex.lockUncancelable(global.io());
            state.wake_cond.signal(global.io());
            state.wake_mutex.unlock(global.io());
        }
    }

    /// Run one register capture/restore on a vCPU's owning thread (the
    /// machine must be paused so the thread is parked at the gate).
    fn runVcpuSnapOp(self: *Machine, cpu_id: u8, req: *VcpuSnapRequest) !void {
        const state = &self.cpu_states[cpu_id];
        if (state.vcpu == null) return error.VcpuNotRunning;
        const deadline_ns = monotonicNs() + 2 * std.time.ns_per_s;
        state.wake_mutex.lockUncancelable(global.io());
        defer state.wake_mutex.unlock(global.io());
        state.snap_request.store(req, .release);
        state.wake_cond.signal(global.io());
        while (!req.done.load(.acquire)) {
            const now_ns = monotonicNs();
            if (now_ns >= deadline_ns) return error.Timeout;
            thread_compat.waitTimeout(&state.wake_cond, global.io(), &state.wake_mutex, .{
                .duration = .{
                    .raw = .{ .nanoseconds = @min(deadline_ns - now_ns, 50 * std.time.ns_per_ms) },
                    .clock = .awake,
                },
            }) catch {};
        }
        if (req.failed.load(.acquire)) return error.SnapshotOpFailed;
    }

    /// Serialize all machine state except guest RAM. The machine must be
    /// paused. Caller owns the returned bytes.
    pub fn captureState(self: *Machine, alloc: Allocator) ![]u8 {
        // The snapshot format has no xHCI rings or USB transport state yet.
        // Reject the operation before writing a suspend image that cannot resume.
        if (self.xhci != null) return error.Unsupported;
        if (!self.paused.load(.acquire)) return error.NotPaused;

        var builder = try snapshot.Builder.init(alloc);
        defer builder.deinit();

        // vCPUs (only started ones; secondary CPUs may be offline).
        for (self.cpu_states, 0..) |*state, i| {
            if (state.vcpu == null or !state.started.load(.acquire)) continue;
            var vstate = snapshot.VcpuState{};
            var req = VcpuSnapRequest{ .kind = .capture, .state = &vstate };
            try self.runVcpuSnapOp(@intCast(i), &req);
            var name_buf: [8]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "vcpu{d}", .{i}) catch unreachable;
            try builder.section(name, std.mem.asBytes(&vstate));
        }

        // Drain any in-flight asynchronous block/NVMe I/O before serializing device state.
        if (self.block) |blk| blk.drain();
        if (self.block2) |blk2| blk2.drain();
        for (self.nvme) |maybe_nvme| {
            if (maybe_nvme) |nvme| nvme.drain();
        }

        inline for (snapshot_sections) |Section| {
            try Section.capture(self, alloc, &builder);
        }
        try self.captureExtraSections(alloc, &builder);

        // Guest virtual counter at capture, so restore can resume the
        // guest's monotonic clock exactly where it stopped.
        var vtimer_bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &vtimer_bytes, machTicks() -% self.vtimer_offset, .little);
        try builder.section("vtimer", &vtimer_bytes);

        // UEFI variable store (firmware boots): the mapping is not part
        // of guest RAM, so vars written since boot would otherwise be
        // lost on restore. Scan only the materialized prefix so untouched
        // tail pages are never faulted, and trim trailing erased flash (0xFF).
        if (self.vars_flash) |*flash| {
            const active = flash.activeBytes();
            try builder.section("pflash_vars", active[0..trimErasedFlash(active)]);
        }

        return try builder.finish();
    }

    extern "c" fn mach_absolute_time() u64;

    fn hostMachTimebase() MachTimebase {
        if (builtin.os.tag != .macos) return .{};
        var info: std.c.mach_timebase_info_data = undefined;
        if (std.c.mach_timebase_info(&info) != 0 or info.denom == 0) return .{};
        return .{ .numer = info.numer, .denom = info.denom };
    }

    /// Host tick counter in CNTVCT units (Apple Silicon's
    /// mach_absolute_time is the physical counter).
    fn machTicks() u64 {
        return mach_absolute_time();
    }

    fn ticksToNsCeil(ticks: u64, timebase: MachTimebase) u64 {
        assert(timebase.numer > 0);
        assert(timebase.denom > 0);
        const product = @as(u128, ticks) * timebase.numer + timebase.denom - 1;
        const ns = product / timebase.denom;
        return @intCast(@min(ns, @as(u128, std.math.maxInt(u64))));
    }

    fn timerWaitNs(ctl: u64, cval: u64, counter: u64, timebase: MachTimebase) ?u64 {
        if (ctl & CNTV_CTL_ENABLE == 0 or ctl & CNTV_CTL_IMASK != 0) {
            return null;
        }
        if (cval <= counter) return 0;
        return ticksToNsCeil(cval - counter, timebase);
    }

    fn wfiWaitNs(self: *const Machine, vcpu: *hypervisor.Vcpu) ?u64 {
        const ctl = vcpu.getSysReg(.cntv_ctl_el0) catch return WFI_WAIT_ERROR_BACKSTOP_NS;
        const cval = vcpu.getSysReg(.cntv_cval_el0) catch return WFI_WAIT_ERROR_BACKSTOP_NS;
        const counter = machTicks() -% self.vtimer_offset;
        return timerWaitNs(ctl, cval, counter, self.mach_timebase);
    }

    /// Length of the flash content up to the last programmed byte;
    /// everything after reads back as erased (0xFF).
    fn trimErasedFlash(flash: []const u8) usize {
        var len = flash.len;
        while (len > 0 and flash[len - 1] == 0xFF) len -= 1;
        return len;
    }

    fn captureExtraSections(self: *Machine, alloc: Allocator, builder: *snapshot.Builder) !void {
        try snapshot.appendUartSection(builder, alloc, "uart", &self.uart);
        try builder.section("pci_intx", &self.pci_intx_asserted);
    }

    fn restoreExtraSections(self: *Machine, alloc: Allocator, reader: *const snapshot.Reader) !void {
        if (reader.section("uart")) |data| {
            try snapshot.deserializeUart(alloc, &self.uart, data);
        }
        if (reader.section("pci_intx")) |data| {
            if (data.len != self.pci_intx_asserted.len) return error.BadImage;
            @memcpy(&self.pci_intx_asserted, data);
        }
    }

    /// Apply a captured state to a freshly-initialized, paused machine
    /// whose vCPU threads are parked at the gate (RAM is restored
    /// separately by the suspend layer before this).
    pub fn applyState(self: *Machine, alloc: Allocator, bytes: []const u8) !void {
        if (!self.paused.load(.acquire)) return error.NotPaused;
        const reader = try snapshot.Reader.init(bytes);

        for (self.cpu_states, 0..) |*state, i| {
            var name_buf: [8]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "vcpu{d}", .{i}) catch unreachable;
            const data = reader.section(name) orelse continue;
            if (data.len != @sizeOf(snapshot.VcpuState)) return error.Corrupt;
            if (state.vcpu == null) return error.VcpuNotRunning;
            var vstate: snapshot.VcpuState = undefined;
            @memcpy(std.mem.asBytes(&vstate), data);
            var req = VcpuSnapRequest{ .kind = .restore, .state = &vstate };
            try self.runVcpuSnapOp(@intCast(i), &req);
        }

        inline for (snapshot_sections) |Section| {
            try Section.restore(self, self.alloc, &reader);
        }
        try self.restoreExtraSections(self.alloc, &reader);
        _ = alloc;
    }

    /// Take a live snapshot: freeze, write the suspend image plus
    /// copy-on-write clones of every writable disk into `dir` (instant
    /// on APFS via clonefile), then RESUME — the VM keeps running.
    /// Revert later with --restore <dir>.
    pub fn snapshotTo(self: *Machine, dir: []const u8) !void {
        const io = global.io();
        std.Io.Dir.cwd().createDir(io, dir, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };

        self.pause();
        defer self.unpause();

        var path_buf: [1024]u8 = undefined;
        const state_path = try std.fmt.bufPrint(&path_buf, "{s}/state.img", .{dir});
        try self.suspendToDisk(state_path);

        // Clone writable disks (quiescent: the machine is paused and all
        // blk writes are synchronous on the parked vCPU thread).
        const Disk = struct { orig: []const u8, copy: []const u8 };
        var disks: [2]Disk = undefined;
        var disk_idx: u32 = 0;
        const candidates = [_]struct { path: ?[]const u8, writable: bool }{
            .{ .path = self.config.disk_path, .writable = !self.config.disk_read_only },
            .{ .path = self.config.disk2_path, .writable = !self.config.disk2_read_only },
        };
        for (candidates) |cand| {
            const disk_path = cand.path orelse continue;
            if (!cand.writable) continue;
            const copy_name = if (disk_idx == 0) "disk0.raw" else "disk1.raw";
            var copy_buf: [1024]u8 = undefined;
            const copy_path = try std.fmt.bufPrint(&copy_buf, "{s}/{s}", .{ dir, copy_name });
            try cloneFile(self.alloc, disk_path, copy_path);
            disks[disk_idx] = .{ .orig = disk_path, .copy = copy_name };
            disk_idx += 1;
        }
        const meta = try std.json.Stringify.valueAlloc(
            self.alloc,
            .{ .disks = disks[0..disk_idx] },
            .{},
        );
        defer self.alloc.free(meta);

        const meta_path = try std.fmt.bufPrint(&path_buf, "{s}/meta.json", .{dir});
        const meta_file = try std.Io.Dir.cwd().createFile(io, meta_path, .{});
        defer meta_file.close(io);
        try meta_file.writePositionalAll(io, meta, 0);

        log.info("snapshot written to {s} ({} disk clones)", .{ dir, disk_idx });
    }

    /// Capture a filesystem-consistent snapshot using qemu-guest-agent.
    /// Thaw is attempted after every capture outcome once vCPUs are running.
    pub fn snapshotToQuiesced(self: *Machine, dir: []const u8) !void {
        const qga = self.qga orelse return error.AgentUnavailable;
        if (!qga.isConnected()) return error.AgentUnavailable;

        const freeze_request = qga.freezeFilesystems();
        defer self.thawAfterSnapshot(qga);
        try self.waitForQgaResponse(qga, freeze_request);
        try self.snapshotTo(dir);
    }

    fn thawAfterSnapshot(self: *Machine, qga: *agent.Qga) void {
        const thaw_request = qga.thawFilesystems();
        self.waitForQgaResponse(qga, thaw_request) catch |err| {
            log.err("failed to thaw guest filesystems after snapshot: {}", .{err});
        };
    }

    fn waitForQgaResponse(
        self: *Machine,
        qga: *agent.Qga,
        request: agent.Qga.WatchedRequest,
    ) !void {
        var waited_ms: u32 = 0;
        while (!qga.watchedResponseReady(request)) {
            if (waited_ms >= 5000) return error.AgentTimeout;
            std.Io.Clock.Duration.sleep(.{
                .raw = .{ .nanoseconds = 2 * std.time.ns_per_ms },
                .clock = .awake,
            }, global.io()) catch {};
            waited_ms += 2;
        }
        _ = self;
        if (qga.watchedResponseFailed(request)) return error.AgentRejected;
    }

    /// Copy-on-write file clone (instant on APFS); replaces dst.
    pub fn cloneFile(alloc: Allocator, src: []const u8, dst: []const u8) !void {
        const src_z = try alloc.dupeSentinel(u8, src, 0);
        defer alloc.free(src_z);
        const dst_z = try alloc.dupeSentinel(u8, dst, 0);
        defer alloc.free(dst_z);
        _ = std.c.unlink(dst_z.ptr);
        if (clonefile(src_z.ptr, dst_z.ptr, 0) != 0) return error.CloneFailed;
    }

    /// Suspend-to-disk image magic.
    /// v1: RAM begins immediately at `28 + state_len` (unaligned).
    /// v2: RAM begins at `alignForward(28 + state_len, 16 KiB)` so restore maps
    /// guest RAM directly via MAP_PRIVATE FileOverlay (zero-copy demand paging).
    const SUSPEND_MAGIC = "BBRVSUSP";
    const SUSPEND_VERSION: u32 = 2;
    const RAM_CHUNK: usize = 64 * 1024;

    /// Write the paused machine (device/vCPU state + RAM) to a file.
    /// Pauses the machine if it isn't already; caller decides whether to
    /// unpause or shut down afterwards. Zero RAM chunks become file
    /// holes, so the image is roughly the guest's working set on APFS.
    pub fn suspendToDisk(self: *Machine, path: []const u8) !void {
        const was_paused = self.paused.load(.acquire);
        if (!was_paused) self.pause();
        errdefer if (!was_paused) self.unpause();

        const state = try self.captureState(self.alloc);
        defer self.alloc.free(state);
        const ram = self.ram orelse return error.NoRam;

        const io = global.io();
        const file = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);

        var header: [8 + 4 + 8 + 8]u8 = undefined;
        @memcpy(header[0..8], SUSPEND_MAGIC);
        std.mem.writeInt(u32, header[8..12], SUSPEND_VERSION, .little);
        std.mem.writeInt(u64, header[12..20], state.len, .little);
        std.mem.writeInt(u64, header[20..28], ram.len, .little);
        try file.writePositionalAll(io, &header, 0);
        try file.writePositionalAll(io, state, header.len);

        // RAM: 16 KiB-aligned for MAP_PRIVATE demand-paged restore; skip
        // untouched pages via mincore(2) and coalesce non-zero runs up to 8 MiB.
        const ram_base = try snapshot_directory.suspendRamOffset(SUSPEND_VERSION, state.len);
        const written_bytes = try writeSparseRam(
            io,
            file,
            ram,
            ram_base,
            self.ram_overlay_ranges[0..self.ram_overlay_count],
        );
        // Pin the file's logical size even if the tail was a hole.
        if (std.c.ftruncate(file.handle, @intCast(ram_base + ram.len)) != 0) {
            return error.Truncate;
        }
        log.info("suspended to {s} ({} KiB state, {} MiB RAM written)", .{
            path, state.len / 1024, written_bytes / (1024 * 1024),
        });
    }

    const SUSPEND_WRITE_COALESCE_MAX: usize = 8 * 1024 * 1024;
    const MINCORE_VEC_PAGES: usize = 1024;

    fn chunkOverlapsOverlay(
        chunk_off: usize,
        chunk_len: usize,
        overlay_ranges: []const RamOverlayRange,
    ) bool {
        const chunk_end = chunk_off + chunk_len;
        for (overlay_ranges) |range| {
            if (chunk_off < range.end and range.start < chunk_end) return true;
        }
        return false;
    }

    /// Write guest RAM sparsely to `file` starting at `ram_base`. Uses
    /// `mincore(2)` when available to skip untouched anonymous pages without
    /// faulting them in, while checking all flags (`vec[i] == 0`) so compressed
    /// or paged-out macOS pages are never skipped. Chunks overlapping private
    /// file overlays bypass `mincore(2)` because clean non-resident file pages
    /// report zero even when their backing file holds non-zero bytes.
    fn writeSparseRam(
        io: std.Io,
        file: std.Io.File,
        ram: []const u8,
        ram_base: u64,
        overlay_ranges: []const RamOverlayRange,
    ) !usize {
        const page_size = std.heap.pageSize();
        const can_mincore = (@intFromPtr(ram.ptr) % page_size == 0) and
            (ram.len % page_size == 0) and
            (RAM_CHUNK % page_size == 0);
        const pages_per_chunk = @max(@as(usize, 1), RAM_CHUNK / page_size);
        var mincore_vec: [MINCORE_VEC_PAGES]u8 = undefined;

        var written_bytes: usize = 0;
        var run_start: ?usize = null;
        var off: usize = 0;

        while (off < ram.len) {
            const batch_pages = @min(
                (ram.len - off) / page_size,
                MINCORE_VEC_PAGES - (MINCORE_VEC_PAGES % pages_per_chunk),
            );
            const batch_len = if (can_mincore and batch_pages > 0)
                batch_pages * page_size
            else
                @min(RAM_CHUNK, ram.len - off);
            const have_vec = can_mincore and batch_pages > 0 and
                mincore(ram.ptr + off, batch_len, &mincore_vec) == 0;

            var rel: usize = 0;
            while (rel < batch_len) : (rel += RAM_CHUNK) {
                const chunk_off = off + rel;
                const chunk_len = @min(RAM_CHUNK, ram.len - chunk_off);
                var maybe_present = true;
                if (have_vec and !chunkOverlapsOverlay(chunk_off, chunk_len, overlay_ranges)) {
                    const page_start = rel / page_size;
                    const page_count = (chunk_len + page_size - 1) / page_size;
                    maybe_present = !std.mem.allEqual(
                        u8,
                        mincore_vec[page_start .. page_start + page_count],
                        0,
                    );
                }
                const non_zero = maybe_present and
                    !std.mem.allEqual(u8, ram[chunk_off .. chunk_off + chunk_len], 0);
                if (non_zero) {
                    if (run_start == null) run_start = chunk_off;
                    const start = run_start.?;
                    if ((chunk_off + chunk_len) - start >= SUSPEND_WRITE_COALESCE_MAX) {
                        const span = ram[start .. chunk_off + chunk_len];
                        try file.writePositionalAll(io, span, ram_base + start);
                        written_bytes += span.len;
                        run_start = null;
                    }
                } else if (run_start) |start| {
                    const span = ram[start..chunk_off];
                    try file.writePositionalAll(io, span, ram_base + start);
                    written_bytes += span.len;
                    run_start = null;
                }
            }
            off += batch_len;
        }
        if (run_start) |start| {
            const span = ram[start..ram.len];
            try file.writePositionalAll(io, span, ram_base + start);
            written_bytes += span.len;
        }
        return written_bytes;
    }

    /// Restore state from a suspend image. Runs on vCPU 0's owning
    /// thread (called from startSync before the run loop), so its
    /// registers apply directly; captured secondaries are spawned onto
    /// their own threads.
    fn restoreFromFile(self: *Machine, path: []const u8, vcpu: *hypervisor.Vcpu) Error!void {
        const io = global.io();
        const file = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only }) catch {
            log.err("cannot open suspend image {s}", .{path});
            return Error.RestoreFailed;
        };
        defer file.close(io);

        self.restoreFromFileInner(file, vcpu) catch |err| {
            log.err("restore from {s} failed: {}", .{ path, err });
            return Error.RestoreFailed;
        };
        log.info("restored machine state from {s}", .{path});
    }

    fn restoreFromFileInner(self: *Machine, file: std.Io.File, vcpu: *hypervisor.Vcpu) !void {
        const io = global.io();
        var header: [28]u8 = undefined;
        const got = try file.readPositionalAll(io, &header, 0);
        if (got != header.len or !std.mem.eql(u8, header[0..8], SUSPEND_MAGIC)) {
            return error.BadImage;
        }
        const version = std.mem.readInt(u32, header[8..12], .little);
        const state_len = std.mem.readInt(u64, header[12..20], .little);
        const ram_len = std.mem.readInt(u64, header[20..28], .little);
        const ram_base = try snapshot_directory.suspendRamOffset(version, state_len);
        const ram = self.ram orelse return error.NoRam;
        if (ram_len != ram.len) return error.RamSizeMismatch;

        const state = try self.alloc.alloc(u8, @intCast(state_len));
        defer self.alloc.free(state);
        if (try file.readPositionalAll(io, state, header.len) != state.len) {
            return error.BadImage;
        }

        // RAM: v2 images are demand-paged via MAP_PRIVATE FileOverlay during
        // `mapGuestRam`, so no eager pread is needed. Legacy v1 images (or
        // fallback mode) stream only non-hole data regions via SEEK_DATA.
        if (!self.ram_restored_via_overlay) {
            if (!readRamDataRegions(file, ram, ram_base)) {
                var off: usize = 0;
                while (off < ram.len) : (off += RAM_CHUNK) {
                    const chunk = ram[off..@min(off + RAM_CHUNK, ram.len)];
                    const n = try file.readPositionalAll(io, chunk, ram_base + off);
                    if (n < chunk.len) @memset(chunk[n..], 0);
                }
            }
        }

        // Devices + GIC.
        const reader = try snapshot.Reader.init(state);

        // Guest clock: resume CNTVCT from the capture point so the
        // guest's monotonic time never jumps (or runs backward after a
        // host reboot). Must be computed before secondaries spawn —
        // they apply the same offset on their own threads.
        if (reader.section("vtimer")) |data| {
            if (data.len != 8) return error.BadImage;
            const guest_counter = std.mem.readInt(u64, data[0..8], .little);
            self.vtimer_offset = machTicks() -% guest_counter;
            try vcpu.setVTimerOffset(self.vtimer_offset);
        }

        // UEFI variable store: what the guest programmed since boot,
        // materializing only the active var-store prefix (tail stays lazy 0xFF).
        if (reader.section("pflash_vars")) |data| {
            const vars = self.pflash_vars orelse return error.BadImage;
            if (data.len > vars.len) return error.BadImage;
            const target_active = pflashVarsActiveSize(data.len);
            @memcpy(vars[0..data.len], data);
            if (data.len < target_active) {
                @memset(vars[data.len..target_active], 0xFF);
            }
            if (self.vars_flash) |*flash| {
                flash.active_len = target_active;
                flash.dirty = false;
            }
            try self.syncPflashVarsMapping(target_active, hypervisor.MEM_READ);
        }

        // Secondary vCPUs: each captured CPU gets its own thread (HVF
        // requires create+run on the owning thread) which applies its
        // registers and then waits for the machine to start. CPUs the
        // image doesn't carry stay offline, matching the captured
        // guest. An image with MORE CPUs than this machine cannot
        // restore faithfully. Spawn all secondaries first so HVF vCPU
        // creation and register restoration overlap across cores.
        var restored_secondaries: [config_policy.vcpu_count_max]bool = @splat(false);
        for (1..self.cpu_states.len) |i| {
            var name_buf: [8]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "vcpu{d}", .{i}) catch unreachable;
            const data = reader.section(name) orelse continue;
            if (data.len != @sizeOf(snapshot.VcpuState)) return error.BadImage;
            try self.spawnRestoredSecondaryAsync(@intCast(i), data);
            restored_secondaries[i] = true;
        }
        const restore_deadline_ns = monotonicNs() + 2 * std.time.ns_per_s;
        for (1..self.cpu_states.len) |i| {
            if (!restored_secondaries[i]) continue;
            try self.waitRestoredSecondary(@intCast(i), restore_deadline_ns);
        }
        {
            var name_buf: [8]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "vcpu{d}", .{self.cpu_states.len}) catch unreachable;
            if (reader.section(name)) |_| return error.VcpuCountMismatch;
        }

        inline for (snapshot_sections) |Section| {
            try Section.restore(self, self.alloc, &reader);
        }
        try self.restoreExtraSections(self.alloc, &reader);

        // vCPU 0 registers — we are its owning thread.
        const vdata = reader.section("vcpu0") orelse return error.BadImage;
        if (vdata.len != @sizeOf(snapshot.VcpuState)) return error.BadImage;
        var vstate: snapshot.VcpuState = undefined;
        @memcpy(std.mem.asBytes(&vstate), vdata);
        try snapshot.restoreVcpu(vcpu, &vstate);

        self.console_rx_pacer_lock.lockUncancelable(global.io());
        self.console_rx_pacer = .{};
        self.console_rx_pacer_lock.unlock(global.io());
    }

    /// Register state handed to a restored secondary's thread; the
    /// thread owns and frees it (the suspend-image buffer it was
    /// copied from dies with restoreFromFileInner).
    const SecondaryRestore = struct {
        vstate: snapshot.VcpuState,
    };

    /// Spawn one restored secondary vCPU without blocking so multiple CPUs
    /// initialize their HVF handles and registers in parallel.
    fn spawnRestoredSecondaryAsync(self: *Machine, cpu_id: u8, data: []const u8) !void {
        const state = &self.cpu_states[cpu_id];
        assert(!state.started.load(.acquire));
        assert(data.len == @sizeOf(snapshot.VcpuState));

        const boot = try self.alloc.create(SecondaryRestore);
        @memcpy(std.mem.asBytes(&boot.vstate), data);

        state.restore_ready.store(false, .release);
        state.started.store(true, .release);
        state.thread = std.Thread.spawn(
            .{},
            restoredSecondaryVcpuMain,
            .{ self, cpu_id, boot },
        ) catch {
            state.started.store(false, .release);
            self.alloc.destroy(boot);
            return error.RestoreFailed;
        };
    }

    /// Wait until a spawned restored secondary vCPU has created its HVF vCPU
    /// and applied its captured registers.
    fn waitRestoredSecondary(self: *Machine, cpu_id: u8, deadline_ns: u64) !void {
        const state = &self.cpu_states[cpu_id];
        state.wake_mutex.lockUncancelable(global.io());
        defer state.wake_mutex.unlock(global.io());
        while (!state.restore_ready.load(.acquire)) {
            if (!state.started.load(.acquire)) return error.RestoreFailed;
            const now_ns = monotonicNs();
            if (now_ns >= deadline_ns) return error.RestoreFailed;
            thread_compat.waitTimeout(&state.wake_cond, global.io(), &state.wake_mutex, .{
                .duration = .{
                    .raw = .{ .nanoseconds = @min(deadline_ns - now_ns, 50 * std.time.ns_per_ms) },
                    .clock = .awake,
                },
            }) catch {};
        }
    }

    /// Entry point for a restored secondary vCPU thread: create the
    /// vCPU here (owning thread), apply the captured registers, then
    /// hold until the machine starts and enter the normal run loop.
    fn restoredSecondaryVcpuMain(self: *Machine, cpu_id: u8, boot: *SecondaryRestore) void {
        const state = &self.cpu_states[cpu_id];
        defer self.alloc.destroy(boot);
        var setup_ok = false;
        defer if (!setup_ok) {
            state.wake_mutex.lockUncancelable(global.io());
            state.started.store(false, .release);
            state.wake_cond.signal(global.io());
            state.wake_mutex.unlock(global.io());
        };
        const vm = self.hv_vm orelse return;

        const vcpu = vm.createVcpu() catch |err| {
            log.err("cpu {}: restored vCPU creation failed: {}", .{ cpu_id, err });
            return;
        };
        setupVcpuFeatures(vcpu) catch |err| {
            log.err("cpu {}: restored vCPU feature setup failed: {}", .{ cpu_id, err });
            return;
        };
        setupVcpuIdentity(vcpu, cpu_id) catch |err| {
            log.err("cpu {}: restored vCPU identity setup failed: {}", .{ cpu_id, err });
            return;
        };
        snapshot.restoreVcpu(vcpu, &boot.vstate) catch |err| {
            log.err("cpu {}: register restore failed: {}", .{ cpu_id, err });
            return;
        };
        // The clock offset was computed before this thread spawned.
        if (self.vtimer_offset != 0) {
            vcpu.setVTimerOffset(self.vtimer_offset) catch |err| {
                log.err("cpu {}: vtimer offset failed: {}", .{ cpu_id, err });
                return;
            };
        }
        setup_ok = true;
        state.vcpu = vcpu;
        state.wake_mutex.lockUncancelable(global.io());
        state.restore_ready.store(true, .release);
        state.wake_cond.signal(global.io());
        // The machine starts running after restoreFromFile returns; a
        // failed startup sets stop_requested and signals wake_cond.
        while (!self.running.load(.acquire)) {
            if (self.stop_requested.load(.acquire)) {
                state.started.store(false, .release);
                state.wake_mutex.unlock(global.io());
                return;
            }
            thread_compat.waitTimeout(&state.wake_cond, global.io(), &state.wake_mutex, .{
                .duration = .{ .raw = .{ .nanoseconds = 50 * std.time.ns_per_ms }, .clock = .awake },
            }) catch {};
        }
        state.wake_mutex.unlock(global.io());

        self.runVcpuLoop(vcpu, cpu_id) catch |err| {
            log.warn("cpu {}: restored vCPU loop failed: {}", .{ cpu_id, err });
        };
        state.started.store(false, .release);
    }

    /// Darwin lseek whence values for sparse-file traversal. This file
    /// is Hypervisor.framework-only, so Darwin's numbering applies —
    /// note Linux numbers the same pair the other way around.
    const SEEK_HOLE: c_int = 3;
    const SEEK_DATA: c_int = 4;

    /// Read only the data regions of a sparse suspend image into `ram`.
    /// Requires `ram` to be all zeros (a fresh guest mapping): skipped
    /// holes are never written. Returns false when the filesystem cannot
    /// enumerate holes or a read fails mid-walk; the caller's full-read
    /// fallback overwrites everything, so a partial walk is harmless.
    fn readRamDataRegions(file: std.Io.File, ram: []u8, ram_base: u64) bool {
        if (std.c.getenv("BOBRVM_NO_SPARSE_RESTORE") != null) return false;
        const io = global.io();
        const ram_end: u64 = ram_base + ram.len;
        var pos: u64 = ram_base;
        while (pos < ram_end) {
            const data_rc = std.c.lseek(file.handle, @intCast(pos), SEEK_DATA);
            if (data_rc < 0) {
                // ENXIO: no data at or after pos — the tail is one hole.
                return std.c.errno(@as(c_int, -1)) == .NXIO;
            }
            const data_start: u64 = @intCast(data_rc);
            if (data_start >= ram_end) return true;
            const hole_rc = std.c.lseek(file.handle, @intCast(data_start), SEEK_HOLE);
            if (hole_rc < 0) return false;
            const data_end: u64 = @min(@as(u64, @intCast(hole_rc)), ram_end);
            assert(data_end > data_start);
            const dst = ram[@intCast(data_start - ram_base)..@intCast(data_end - ram_base)];
            const n = file.readPositionalAll(io, dst, data_start) catch return false;
            if (n != dst.len) return false;
            pos = data_end;
        }
        return true;
    }

    /// Start and run the machine synchronously on the current thread.
    /// vCPU is created and run on the same thread (required by Apple Hypervisor).
    pub fn startSync(self: *Machine) Error!void {
        self.prepareStart();
        return self.startSyncPrepared();
    }

    /// Perform every startup step through primary vCPU register setup, then return.
    pub fn benchmarkStartupSync(self: *Machine) Error!void {
        self.prepareStart();
        var profile = StartupProfile{};
        try self.startSyncPreparedMode(.setup_only, &profile);
        log.info(
            "startup profile (Hypervisor.framework): total={}us hv={}us firmware={}us " ++
                "ram={}us dtb={}us gic={}us devices={}us",
            .{
                profile.total_ns / std.time.ns_per_us,
                profile.hypervisor_ns / std.time.ns_per_us,
                profile.firmware_ns / std.time.ns_per_us,
                profile.ram_ns / std.time.ns_per_us,
                profile.dtb_ns / std.time.ns_per_us,
                profile.gic_ns / std.time.ns_per_us,
                profile.devices_ns / std.time.ns_per_us,
            },
        );
        log.info(
            "startup profile (Hypervisor.framework): vcpu-create={}us vcpu-setup={}us " ++
                "restore={}us",
            .{
                profile.vcpu_create_ns / std.time.ns_per_us,
                profile.vcpu_setup_ns / std.time.ns_per_us,
                profile.restore_ns / std.time.ns_per_us,
            },
        );
    }

    pub fn prepareStart(self: *Machine) void {
        assert(!self.running.load(.acquire));
        assert(self.hv_vm == null);
        self.start_pipe.drain();
        self.stop_requested.store(false, .release);
        self.paused.store(false, .release);
    }

    pub fn startSyncPrepared(self: *Machine) Error!void {
        return self.startSyncPreparedMode(.run, null);
    }

    const SyncStartMode = enum { run, setup_only };

    fn startSyncPreparedMode(
        self: *Machine,
        mode: SyncStartMode,
        profile: ?*StartupProfile,
    ) Error!void {
        assert(!self.running.load(.acquire));
        assert(self.hv_vm == null);
        errdefer {
            self.stop_requested.store(true, .release);
            self.start_pipe.signal();
        }
        const startup_started_ns = if (profile != null) monotonicNs() else 0;
        var step_started_ns = startup_started_ns;
        try self.checkStartupCancelled();
        log.info("starting machine (sync)", .{});

        // Verify requested vCPU count fits host hypervisor capability.
        if (hypervisor.VM.maxVcpuCount()) |host_max| {
            if (self.config.vcpu_count > host_max) {
                log.err("requested {} vCPUs exceeds host hypervisor limit {}", .{
                    self.config.vcpu_count,
                    host_max,
                });
                return error.InvalidVcpuCount;
            }
        } else |_| {}

        // Create hypervisor VM
        self.hv_vm = try hypervisor.VM.create(self.alloc);
        errdefer self.cleanupHypervisor();
        try self.checkStartupCancelled();
        if (profile) |value| finishStartupStep(&value.hypervisor_ns, &step_started_ns);

        const vm = self.hv_vm.?;

        // Map pflash regions if firmware boot
        log.debug("isFirmwareBoot={}, firmware_path={?s}", .{
            self.config.isFirmwareBoot(),
            self.config.firmware_path,
        });
        if (self.config.isFirmwareBoot()) {
            try self.mapPflashRegions(vm);
            try self.checkStartupCancelled();
        }
        if (profile) |value| finishStartupStep(&value.firmware_ns, &step_started_ns);

        // Map guest RAM
        try self.mapGuestRam(vm);
        try self.checkStartupCancelled();
        if (profile) |value| finishStartupStep(&value.ram_ns, &step_started_ns);
        log.debug("mapped RAM: 0x{x} - 0x{x}", .{
            MemoryLayout.RAM_BASE,
            MemoryLayout.RAM_BASE + self.config.ram_size,
        });

        // Load kernel/initrd/DTB only when booting fresh — a restore
        // overwrites all of RAM from the suspend image anyway.
        if (self.config.restore_path == null) {
            // Generate and load DTB
            try self.generateDtb();
            try self.checkStartupCancelled();
        }
        if (self.config.isFirmwareBoot()) {
            try self.publishAcpiTables();
            if (self.config.enable_ramfb) self.publishRamfb();
            self.publishFirmwareBootConfig();
        }
        if (std.c.getenv("BOBRVM_DUMP_RAM_AFTER")) |seconds_z| {
            const seconds = std.fmt.parseInt(u64, std.mem.span(seconds_z), 10) catch 0;
            if (seconds > 0) {
                const thread = std.Thread.spawn(.{}, timedRamDumpMain, .{ self, seconds }) catch null;
                if (thread) |t| t.detach();
            }
        }
        if (profile) |value| finishStartupStep(&value.dtb_ns, &step_started_ns);

        // Initialize GIC (interrupt controller)
        try self.initGic();
        try self.checkStartupCancelled();
        if (profile) |value| finishStartupStep(&value.gic_ns, &step_started_ns);

        // Initialize virtio devices
        try self.initVirtioDevices();
        try self.checkStartupCancelled();
        if (profile) |value| finishStartupStep(&value.devices_ns, &step_started_ns);

        // Create vCPU on THIS thread (required by Apple Hypervisor)
        const vcpu = try vm.createVcpu();
        if (profile) |value| finishStartupStep(&value.vcpu_create_ns, &step_started_ns);
        log.debug("created vCPU on main thread", .{});

        // Set up initial vCPU state (as vCPU 0 - the boot CPU)
        try self.setupVcpuState(vcpu, 0);
        self.cpu_states[0].vcpu = vcpu;
        self.cpu_states[0].started.store(true, .release);
        if (profile) |value| finishStartupStep(&value.vcpu_setup_ns, &step_started_ns);

        // Restoring: we ARE vCPU 0's owning thread here, so registers,
        // RAM, and device state can be applied directly before running.
        // Restored secondaries wait on running/stop_requested, so a
        // failed restore must raise stop and reap them before erroring.
        if (self.config.restore_path) |path| {
            self.restoreFromFile(path, vcpu) catch |err| {
                self.stop_requested.store(true, .release);
                self.joinSecondaryVcpus();
                return err;
            };
            self.syncGuestTime();
        }
        try self.checkStartupCancelled();
        if (profile) |value| {
            finishStartupStep(&value.restore_ns, &step_started_ns);
            value.total_ns = monotonicNs() - startup_started_ns;
        }

        if (!self.markRunning()) return error.StartCancelled;
        log.info("machine started, running vCPU loop", .{});

        if (mode == .setup_only) {
            self.running.store(false, .release);
            return;
        }

        // Run vCPU loop on this thread
        self.runVcpuLoop(vcpu, 0) catch |err| {
            log.err("vCPU loop error: {}", .{err});
        };

        self.running.store(false, .release);
        self.joinSecondaryVcpus();
        self.persistVars();
        log.info("machine stopped", .{});
    }

    fn checkStartupCancelled(self: *const Machine) error{StartCancelled}!void {
        assert(!self.running.load(.acquire));
        assert(self.cpu_states.len == self.config.vcpu_count);
        if (self.stop_requested.load(.acquire)) return error.StartCancelled;
    }

    fn signalHostPoll(self: *Machine, bits: u8) void {
        _ = self.host_poll_mask.fetchOr(bits, .release);
        self.kickCpu(0);
    }

    fn pollHostDevices(self: *Machine) void {
        if (self.host_poll_mask.load(.acquire) == 0) return;
        const mask = self.host_poll_mask.swap(0, .acq_rel);
        if (mask == 0) return;
        self.machine_lock.lockUncancelable(global.io());
        defer self.machine_lock.unlock(global.io());
        if (mask & HostPoll.console != 0) {
            if (self.console) |console| {
                console.pollTransmit();
                console.pollReceive();
            }
        }
        if (mask & HostPoll.keyboard != 0) {
            if (self.keyboard) |kbd| kbd.pollEvents();
        }
        if (mask & HostPoll.mouse != 0) {
            if (self.mouse) |mouse| mouse.pollEvents();
        }
        if (mask & HostPoll.xhci != 0) {
            if (self.xhci) |usb| usb.poll();
        }
        if (mask & HostPoll.net != 0) {
            if (self.net) |net| net.poll();
        }
        if (mask & HostPoll.blk != 0) {
            if (self.block) |blk| blk.pollCompletions();
            if (self.block2) |blk2| blk2.pollCompletions();
        }
        if (mask & HostPoll.nvme != 0) {
            for (self.nvme) |maybe_nvme| {
                if (maybe_nvme) |nvme| nvme.pollCompletions();
            }
        }
        if (mask & HostPoll.gpu != 0) {
            if (self.gpu) |gpu| gpu.pollFences();
        }
    }

    fn runVcpuLoop(self: *Machine, vcpu: *hypervisor.Vcpu, cpu_id: u8) !void {
        var exit_count: u64 = 0;
        var irq_asserted = false;
        const state = &self.cpu_states[cpu_id];
        current_vcpu_machine = self;
        current_vcpu_id = cpu_id;
        defer {
            state.exec_state.store(@backingInt(VcpuExecState.in_userspace), .release);
            current_vcpu_machine = null;
            current_vcpu_id = 0xFF;
        }
        if (cpu_id == 0) {
            // Drain any host input or restored queue traffic queued before start.
            _ = self.host_poll_mask.fetchOr(HostPoll.all, .release);
        }

        const trace_exits = std.c.getenv("BOBRVM_TRACE_EXITS") != null;
        state.trace_exits = trace_exits;
        var trace_exit_counter = std.atomic.Value(u64).init(0);
        var trace_stop = std.atomic.Value(bool).init(false);
        var trace_thread: ?std.Thread = null;
        if (trace_exits) {
            trace_thread = std.Thread.spawn(
                .{},
                traceWatchdogMain,
                .{ vcpu, &trace_exit_counter, &trace_stop },
            ) catch null;
        }
        defer if (trace_thread) |t| {
            trace_stop.store(true, .release);
            t.join();
        };

        while (self.running.load(.acquire)) {
            // Pause gate: park until unpaused (or stopping). The 50ms
            // timeout is only a missed-wakeup backstop — unpause()/stop()
            // signal the condvar for prompt wakeups. Snapshot register
            // ops are serviced here: this is the vCPU's owning thread.
            while (self.paused.load(.acquire) and self.running.load(.acquire)) {
                if (state.snap_request.swap(null, .acq_rel)) |req| {
                    const result = switch (req.kind) {
                        .capture => snapshot.captureVcpu(vcpu, req.state),
                        .restore => snapshot.restoreVcpu(vcpu, req.state),
                    };
                    if (result) |_| {} else |err| {
                        log.err("vCPU {} snapshot op failed: {}", .{ cpu_id, err });
                        req.failed.store(true, .release);
                    }
                    state.wake_mutex.lockUncancelable(global.io());
                    req.done.store(true, .release);
                    state.wake_cond.signal(global.io());
                    state.wake_mutex.unlock(global.io());
                    continue;
                }
                state.wake_mutex.lockUncancelable(global.io());
                thread_compat.waitTimeout(&state.wake_cond, global.io(), &state.wake_mutex, .{
                    .duration = .{ .raw = .{ .nanoseconds = 50_000_000 }, .clock = .awake },
                }) catch {};
                state.wake_mutex.unlock(global.io());
            }
            if (!self.running.load(.acquire)) break;

            // Clear pending_irq before polling host producers and reading the
            // lock-free GIC deliverable bit so any concurrent kick re-arms it.
            state.pending_irq.store(false, .seq_cst);

            // Poll only host-input-fed queues that signaled work (vCPU 0 only).
            if (cpu_id == 0) {
                self.pollHostDevices();
            }

            // Drive the IRQ line from the lock-free per-CPU GIC deliverable bit.
            // HVF clears the pending interrupt at each hv_vcpu_run entry, so we
            // assert whenever an IRQ is deliverable and skip redundant clear
            // calls when the line was not previously asserted.
            const irq_line = if (self.gic_device) |g| g.hasDeliverableIrq(cpu_id) else false;
            if (irq_line) {
                try vcpu.setPendingInterrupt(.irq, true);
                irq_asserted = true;
            } else if (irq_asserted) {
                try vcpu.setPendingInterrupt(.irq, false);
                irq_asserted = false;
            }

            // Unmask the HVF vtimer once the guest has EOI'd PPI 27.
            if (state.vtimer_unmask.load(.acquire)) {
                if (state.vtimer_unmask.swap(false, .acq_rel)) {
                    try vcpu.setVTimerMask(false);
                }
            }

            // Publish guest-entry state with seq_cst and re-check wake flags
            // before entering hv_vcpu_run so no cross-thread kick is lost.
            state.exec_state.store(@backingInt(VcpuExecState.in_guest), .seq_cst);
            if (state.pending_irq.load(.seq_cst) or
                !self.running.load(.acquire) or
                self.paused.load(.acquire) or
                (cpu_id == 0 and self.host_poll_mask.load(.acquire) != 0))
            {
                state.exec_state.store(@backingInt(VcpuExecState.in_userspace), .release);
                continue;
            }

            const exit_info = try vcpu.run();
            irq_asserted = false;
            state.exec_state.store(@backingInt(VcpuExecState.in_userspace), .release);
            exit_count += 1;
            if (trace_exits) {
                trace_exit_counter.store(exit_count, .release);
                const pc = vcpu.getPC() catch 0;
                log.debug("vCPU {} exit {}: reason={} ec=0x{x} pc=0x{x} va=0x{x} pa=0x{x}", .{
                    cpu_id,
                    exit_count,
                    @backingInt(exit_info.reason),
                    @backingInt(exit_info.exceptionClass()),
                    pc,
                    exit_info.virtual_address,
                    exit_info.physical_address,
                });
                if (exit_info.reason == .canceled) self.traceDumpVcpu(vcpu, cpu_id, pc);
            }

            switch (exit_info.reason) {
                .canceled => {
                    // hv_vcpus_exit kick: either a cross-thread IRQ kick
                    // (handled by the flag checks at the top of the loop)
                    // or shutdown (running=false ends the loop).
                    continue;
                },
                .exception => {
                    const ec = exit_info.exceptionClass();
                    switch (ec) {
                        .data_abort_lower, .data_abort_same => {
                            self.machine_lock.lockUncancelable(global.io());
                            defer self.machine_lock.unlock(global.io());
                            try self.handleMmio(vcpu, exit_info);
                        },
                        .wf_trapped => {
                            // Poll flagged host queues and flush any buffered UART/console
                            // output before parking in WFI. Skip machine_lock when both TX
                            // buffers are empty (the common idle case).
                            if (cpu_id == 0) {
                                self.pollHostDevices();
                            }
                            const need_tx_flush = self.uart.hasPendingTx() or
                                (if (self.console) |console| console.hasBufferedTx() else false);
                            if (need_tx_flush) {
                                self.machine_lock.lockUncancelable(global.io());
                                self.uart.flushTx();
                                if (self.console) |console| console.flushTx();
                                self.machine_lock.unlock(global.io());
                            }
                            try vcpu.advancePC(exit_info);
                            // Publish WFI state with seq_cst, then re-check lock-free
                            // GIC/host flags before sleeping on wake_pipe.
                            state.pending_irq.store(false, .seq_cst);
                            state.exec_state.store(@backingInt(VcpuExecState.in_wfi), .seq_cst);
                            const has_irq = if (self.gic_device) |g|
                                g.hasDeliverableIrq(cpu_id)
                            else
                                false;
                            const has_poll = cpu_id == 0 and
                                self.host_poll_mask.load(.acquire) != 0;
                            if (!has_irq and
                                !has_poll and
                                !state.pending_irq.load(.seq_cst) and
                                self.running.load(.acquire) and
                                !self.paused.load(.acquire))
                            {
                                try state.wake_pipe.wait(self.wfiWaitNs(vcpu));
                            }
                            state.exec_state.store(
                                @backingInt(VcpuExecState.in_userspace),
                                .release,
                            );
                        },
                        .hvc_aarch64, .smc_aarch64 => {
                            self.machine_lock.lockUncancelable(global.io());
                            defer self.machine_lock.unlock(global.io());
                            try self.handlePsci(vcpu, exit_info);
                        },
                        .msr_mrs_system => {
                            try self.handleSysReg(vcpu, cpu_id, exit_info);
                        },
                        else => {
                            log.warn("unhandled exception class: 0x{x}", .{@backingInt(ec)});
                            log.warn("syndrome: 0x{x}, VA: 0x{x}, PA: 0x{x}", .{
                                exit_info.syndrome,
                                exit_info.virtual_address,
                                exit_info.physical_address,
                            });
                            break;
                        },
                    }
                },
                .vtimer_activated => {
                    // Pend the virtual timer PPI (intid 27). HVF masks the
                    // vtimer on this exit; we unmask when the guest EOIs.
                    self.machine_lock.lockUncancelable(global.io());
                    if (self.gic_device) |gic_dev| {
                        gic_dev.setPpiPending(cpu_id, 27, true);
                    }
                    self.machine_lock.unlock(global.io());
                },
                .unknown => {
                    log.warn("unknown exit reason", .{});
                    break;
                },
            }
        }

        log.info("vCPU loop finished after {} exits", .{exit_count});
    }

    fn traceWatchdogMain(
        vcpu: *hypervisor.Vcpu,
        counter: *std.atomic.Value(u64),
        stop_flag: *std.atomic.Value(bool),
    ) void {
        var last: u64 = 0;
        while (!stop_flag.load(.acquire)) {
            std.Io.Clock.Duration.sleep(.{
                .raw = .{ .nanoseconds = 2 * std.time.ns_per_s },
                .clock = .awake,
            }, global.io()) catch {};
            const now = counter.load(.acquire);
            if (now == last) vcpu.forceExit() catch {};
            last = now;
        }
    }

    fn traceDumpVcpu(self: *Machine, vcpu: *hypervisor.Vcpu, cpu_id: u8, pc: u64) void {
        const cpsr = vcpu.getReg(.cpsr) catch 0;
        const ctl = vcpu.getSysReg(.cntv_ctl_el0) catch 0;
        const cval = vcpu.getSysReg(.cntv_cval_el0) catch 0;
        const counter = machTicks() -% self.vtimer_offset;
        const x0 = vcpu.getReg(.x0) catch 0;
        const x1 = vcpu.getReg(.x1) catch 0;
        const x2 = vcpu.getReg(.x2) catch 0;
        const x19 = vcpu.getReg(.x19) catch 0;
        const lr = vcpu.getReg(.lr) catch 0;
        log.debug(
            "vCPU {} dump: cpsr=0x{x} cntv_ctl=0x{x} cntv_cval=0x{x} cntvct~0x{x} x0=0x{x} x1=0x{x} x2=0x{x} x19=0x{x} lr=0x{x}",
            .{ cpu_id, cpsr, ctl, cval, counter, x0, x1, x2, x19, lr },
        );
        const esr = vcpu.getSysReg(.esr_el1) catch 0;
        const elr = vcpu.getSysReg(.elr_el1) catch 0;
        const far = vcpu.getSysReg(.far_el1) catch 0;
        const vbar = vcpu.getSysReg(.vbar_el1) catch 0;
        const sctlr = vcpu.getSysReg(.sctlr_el1) catch 0;
        log.debug("vCPU {} exception state: esr_el1=0x{x} elr_el1=0x{x} far_el1=0x{x} vbar_el1=0x{x} sctlr_el1=0x{x}", .{
            cpu_id, esr, elr, far, vbar, sctlr,
        });
        const ram = self.ram orelse return;
        if (elr >= MemoryLayout.RAM_BASE and elr + 16 <= MemoryLayout.RAM_BASE + ram.len) {
            const elr_off: usize = @intCast(elr - MemoryLayout.RAM_BASE);
            log.debug("vCPU {} code@elr: {x:0>8} {x:0>8} {x:0>8} {x:0>8}", .{
                cpu_id,
                std.mem.readInt(u32, ram[elr_off..][0..4], .little),
                std.mem.readInt(u32, ram[elr_off + 4 ..][0..4], .little),
                std.mem.readInt(u32, ram[elr_off + 8 ..][0..4], .little),
                std.mem.readInt(u32, ram[elr_off + 12 ..][0..4], .little),
            });
        }
        // Frame-pointer backtrace (AAPCS64: [fp] = caller fp, [fp+8] = lr).
        var fp = vcpu.getReg(.fp) catch 0;
        var frames: [8]u64 = @splat(0);
        var depth: usize = 0;
        while (depth < frames.len) : (depth += 1) {
            if (fp < MemoryLayout.RAM_BASE or fp + 16 > MemoryLayout.RAM_BASE + ram.len) break;
            if (fp % 8 != 0) break;
            const fp_off: usize = @intCast(fp - MemoryLayout.RAM_BASE);
            frames[depth] = std.mem.readInt(u64, ram[fp_off + 8 ..][0..8], .little);
            fp = std.mem.readInt(u64, ram[fp_off..][0..8], .little);
        }
        log.debug("vCPU {} backtrace: {x} {x} {x} {x} {x} {x} {x} {x}", .{
            cpu_id,    frames[0], frames[1], frames[2], frames[3], frames[4], frames[5],
            frames[6], frames[7],
        });
        if (pc < MemoryLayout.RAM_BASE or pc + 64 > MemoryLayout.RAM_BASE + ram.len) return;
        const off: usize = @intCast(pc - MemoryLayout.RAM_BASE);
        var buf: [16]u32 = undefined;
        for (&buf, 0..) |*w, i| {
            w.* = std.mem.readInt(u32, ram[off + i * 4 ..][0..4], .little);
        }
        log.debug("vCPU {} code@pc: {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8}", .{
            cpu_id, buf[0], buf[1], buf[2], buf[3], buf[4], buf[5], buf[6], buf[7],
        });
        log.debug("vCPU {} code@pc+32: {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8}", .{
            cpu_id, buf[8], buf[9], buf[10], buf[11], buf[12], buf[13], buf[14], buf[15],
        });
    }

    fn advanceMmioPC(vcpu: *hypervisor.Vcpu, info: hypervisor.ExitInfo, cached_pc: ?u64) !void {
        if (cached_pc) |pc| {
            const len: u64 = if (info.instructionLength() == 1) 4 else 2;
            try vcpu.setPC(pc + len);
            return;
        }
        try vcpu.advancePC(info);
    }

    fn handleMmio(self: *Machine, vcpu: *hypervisor.Vcpu, info: hypervisor.ExitInfo) !void {
        const access = try self.decodeMmioAccess(vcpu, info) orelse {
            try vcpu.advancePC(info);
            return;
        };
        const is_write = access.is_write;
        const size = access.size;
        const srt = access.srt;
        const addr = info.physical_address;

        // Hot-path order: Virtio MMIO -> PCI BARs -> GIC -> UART -> ECAM -> rare boot devices.

        // Virtio MMIO devices (console/blk/gpu/net/9p/rng/balloon/snd, slot-addressed)
        const virtio_end = MemoryLayout.VIRTIO_BASE + MemoryLayout.VIRTIO_SIZE * VIRTIO_SLOT_COUNT;
        if (addr >= MemoryLayout.VIRTIO_BASE and addr < virtio_end) {
            const slot: u8 = @intCast((addr - MemoryLayout.VIRTIO_BASE) / MemoryLayout.VIRTIO_SIZE);
            const offset: u12 = @truncate(addr - MemoryLayout.virtioBase(slot));
            const value: u32 = if (is_write)
                @truncate(if (srt == 31) 0 else try vcpu.getReg(@fromBackingInt(@intCast(srt))))
            else
                0;
            var result: u32 = 0;

            if (self.mmio_devices[slot]) |device| {
                if (is_write) device.write(offset, value) else result = device.read(offset);
            }

            if (!is_write and srt != 31) {
                try vcpu.setReg(@fromBackingInt(@intCast(srt)), result);
            }
            try advanceMmioPC(vcpu, info, access.pc);
            return;
        }

        // PCI BAR MMIO window (32-bit default aperture)
        if (addr >= MemoryLayout.PCI_MMIO_BASE and
            addr < MemoryLayout.PCI_MMIO_BASE + MemoryLayout.PCI_MMIO_SIZE)
        {
            if (is_write) {
                const value = if (srt == 31) 0 else try vcpu.getReg(@fromBackingInt(@intCast(srt)));
                _ = self.pciBarWriteAt(addr, size, value);
            } else {
                const value = self.pciBarReadAt(addr, size) orelse 0xffffffff;
                if (srt != 31) try vcpu.setReg(@fromBackingInt(@intCast(srt)), value);
            }
            try advanceMmioPC(vcpu, info, access.pc);
            return;
        }

        // GIC Distributor (GICD)
        const gic_dist_end = MemoryLayout.GIC_DIST_BASE + 0x10000;
        if (addr >= MemoryLayout.GIC_DIST_BASE and addr < gic_dist_end) {
            if (self.gic_device) |gic_dev| {
                const offset = addr - MemoryLayout.GIC_DIST_BASE;
                if (is_write) {
                    const value = if (srt == 31) 0 else try vcpu.getReg(@fromBackingInt(@intCast(srt)));
                    gic_dev.distWrite(offset, size, value);
                } else {
                    const value = gic_dev.distRead(offset, size);
                    if (srt != 31) {
                        try vcpu.setReg(@fromBackingInt(@intCast(srt)), value);
                    }
                }
            }
            try advanceMmioPC(vcpu, info, access.pc);
            return;
        }

        // GIC Redistributor (GICR) - 128KB per CPU
        const gicr_size = @as(u64, gic.GICR_FRAME_SIZE) * self.config.vcpu_count;
        const gic_redist_end = MemoryLayout.GIC_REDIST_BASE + gicr_size;
        if (addr >= MemoryLayout.GIC_REDIST_BASE and addr < gic_redist_end) {
            if (self.gic_device) |gic_dev| {
                const offset = addr - MemoryLayout.GIC_REDIST_BASE;
                if (is_write) {
                    const value = if (srt == 31) 0 else try vcpu.getReg(@fromBackingInt(@intCast(srt)));
                    gic_dev.redistWrite(offset, size, value);
                } else {
                    const value = gic_dev.redistRead(offset, size);
                    if (srt != 31) {
                        try vcpu.setReg(@fromBackingInt(@intCast(srt)), value);
                    }
                }
            }
            try advanceMmioPC(vcpu, info, access.pc);
            return;
        }

        // UART (PL011)
        if (addr >= MemoryLayout.UART_BASE and addr < MemoryLayout.UART_BASE + MemoryLayout.UART_SIZE) {
            const offset: u12 = @truncate(addr - MemoryLayout.UART_BASE);
            if (is_write) {
                const value = if (srt == 31) 0 else try vcpu.getReg(@fromBackingInt(@intCast(srt)));
                self.uart.write(offset, @truncate(value));
            } else {
                const value = self.uart.read(offset);
                if (srt != 31) {
                    try vcpu.setReg(@fromBackingInt(@intCast(srt)), value);
                }
            }
            try advanceMmioPC(vcpu, info, access.pc);
            return;
        }

        // PCIe ECAM (configuration space)
        if (addr >= MemoryLayout.ECAM_BASE and addr < MemoryLayout.ECAM_BASE + MemoryLayout.ECAM_SIZE) {
            const offset = addr - MemoryLayout.ECAM_BASE;
            if (is_write) {
                const value = if (srt == 31) 0 else try vcpu.getReg(@fromBackingInt(@intCast(srt)));
                ecamMmioWrite(self, offset, size, value);
            } else if (srt != 31) {
                try vcpu.setReg(@fromBackingInt(@intCast(srt)), ecamMmioRead(self, offset, size));
            }
            try advanceMmioPC(vcpu, info, access.pc);
            return;
        }

        // UEFI code flash tail (unmapped erased 0xFF region and RO write ignore)
        const code_end = MemoryLayout.PFLASH_CODE_BASE + MemoryLayout.PFLASH_CODE_SIZE;
        if (addr >= MemoryLayout.PFLASH_CODE_BASE and addr < code_end) {
            if (!is_write and srt != 31) {
                try vcpu.setReg(@fromBackingInt(@intCast(srt)), Pflash.erasedWord(size));
            }
            try advanceMmioPC(vcpu, info, access.pc);
            return;
        }

        // UEFI variable store flash (CFI command interface)
        const vars_end = MemoryLayout.PFLASH_VARS_BASE + MemoryLayout.PFLASH_VARS_SIZE;
        if (addr >= MemoryLayout.PFLASH_VARS_BASE and addr < vars_end) {
            try self.handlePflashVarsMmio(vcpu, access, addr);
            try advanceMmioPC(vcpu, info, access.pc);
            return;
        }

        // fw_cfg
        if (addr >= MemoryLayout.FW_CFG_BASE and addr < MemoryLayout.FW_CFG_BASE + MemoryLayout.FW_CFG_SIZE) {
            const offset = addr - MemoryLayout.FW_CFG_BASE;
            if (is_write) {
                const value = if (srt == 31) 0 else try vcpu.getReg(@fromBackingInt(@intCast(srt)));
                self.fw_cfg.write(offset, size, value, self.guestMemory());
            } else {
                const value = self.fw_cfg.read(offset, size);
                if (srt != 31) try vcpu.setReg(@fromBackingInt(@intCast(srt)), value);
            }
            try advanceMmioPC(vcpu, info, access.pc);
            return;
        }

        // RTC (PL031)
        if (addr >= MemoryLayout.RTC_BASE and addr < MemoryLayout.RTC_BASE + MemoryLayout.RTC_SIZE) {
            const offset: u12 = @truncate(addr - MemoryLayout.RTC_BASE);
            if (is_write) {
                const value = if (srt == 31) 0 else try vcpu.getReg(@fromBackingInt(@intCast(srt)));
                self.rtc.write(offset, @truncate(value));
            } else {
                const value = self.rtc.read(offset);
                if (srt != 31) {
                    try vcpu.setReg(@fromBackingInt(@intCast(srt)), value);
                }
            }
            try advanceMmioPC(vcpu, info, access.pc);
            return;
        }

        // Relocated 64-bit PCI BARs (outside the default 32-bit aperture)
        if (self.ecam_host != null) {
            if (is_write) {
                const value = if (srt == 31) 0 else try vcpu.getReg(@fromBackingInt(@intCast(srt)));
                if (self.pciBarWriteAt(addr, size, value)) {
                    try advanceMmioPC(vcpu, info, access.pc);
                    return;
                }
            } else if (self.pciBarReadAt(addr, size)) |value| {
                if (srt != 31) try vcpu.setReg(@fromBackingInt(@intCast(srt)), value);
                try advanceMmioPC(vcpu, info, access.pc);
                return;
            }
        }

        if (enable_debug_logs) {
            log.debug("unhandled MMIO {s} at 0x{x}", .{ if (is_write) "write" else "read", addr });
        }
        try advanceMmioPC(vcpu, info, access.pc);
    }

    const MmioAccess = struct {
        is_write: bool,
        size: u8,
        srt: u5,
        pc: ?u64 = null,
    };

    fn decodeMmioAccess(
        self: *Machine,
        vcpu: *hypervisor.Vcpu,
        info: hypervisor.ExitInfo,
    ) !?MmioAccess {
        assert(info.isDataAbort());
        assert(self.hv_vm != null);

        const iss = info.iss();
        if ((iss >> 24) & 1 != 0) {
            return .{
                .is_write = info.isWrite(),
                .size = @as(u8, 1) << info.accessSize(),
                .srt = @truncate(iss >> 16),
            };
        }

        const pc = try vcpu.getReg(.pc);
        const instr_ptr = self.hv_vm.?.guestToHost(pc) orelse return error.InvalidAddress;
        const instr = @as(*align(1) const u32, @ptrCast(instr_ptr)).*;
        return switch (hypervisor.load_store.decodeLoadStore(instr)) {
            .load_store => |load_store| access: {
                if (load_store.writeback_rn) |rn| {
                    try hypervisor.load_store.applyLoadStoreWriteback(
                        vcpu,
                        rn,
                        load_store.writeback_imm,
                    );
                }
                break :access .{
                    .is_write = load_store.is_write,
                    .size = load_store.size,
                    .srt = load_store.rt,
                    .pc = pc,
                };
            },
            .cache_op => null,
            .unknown => {
                log.err("unsupported MMIO instruction at pc=0x{x}: 0x{x}", .{ pc, instr });
                return error.UnsupportedMmioInstruction;
            },
        };
    }

    fn handlePsci(self: *Machine, vcpu: *hypervisor.Vcpu, _: hypervisor.ExitInfo) !void {
        const fn_id = try vcpu.getReg(.x0);
        if (self.cpu_states[0].trace_exits) {
            log.debug("hvc fn=0x{x} x1=0x{x} x2=0x{x} x3=0x{x}", .{
                fn_id,
                vcpu.getReg(.x1) catch 0,
                vcpu.getReg(.x2) catch 0,
                vcpu.getReg(.x3) catch 0,
            });
        }

        const result: u64 = switch (fn_id) {
            // PSCI_VERSION - return v1.0
            0x84000000 => 0x00010000,

            // PSCI_FEATURES
            0x8400000A => blk: {
                const feature = try vcpu.getReg(.x1);
                break :blk switch (feature) {
                    0x84000000,
                    0x84000008,
                    0x84000009,
                    0x8400000A,
                    0x84000003,
                    0xC4000003,
                    0x84000004,
                    0xC4000004,
                    => 0,
                    else => 0xFFFFFFFF,
                };
            },

            // PSCI_CPU_ON (32- and 64-bit calling conventions)
            0x84000003, 0xC4000003 => blk: {
                const target_mpidr = try vcpu.getReg(.x1);
                const entry_point = try vcpu.getReg(.x2);
                const context_id = try vcpu.getReg(.x3);
                break :blk self.psciCpuOn(target_mpidr, entry_point, context_id);
            },

            // PSCI_AFFINITY_INFO
            0x84000004, 0xC4000004 => blk: {
                const target_mpidr = try vcpu.getReg(.x1);
                const cpu_id = target_mpidr;
                if (cpu_id >= self.cpu_states.len) break :blk PSCI_INVALID_PARAMETERS;
                break :blk if (self.cpu_states[cpu_id].started.load(.acquire)) 0 else 1;
            },

            // PSCI_SYSTEM_OFF
            0x84000008 => blk: {
                log.info("PSCI SYSTEM_OFF", .{});
                self.uart.flushTx();
                if (self.console) |console| console.flushTx();
                self.running.store(false, .release);
                self.wakeAllVcpus();
                break :blk 0;
            },

            // PSCI_SYSTEM_RESET
            0x84000009 => blk: {
                log.info("PSCI SYSTEM_RESET", .{});
                self.uart.flushTx();
                if (self.console) |console| console.flushTx();
                self.dumpRamOnReset();
                self.reset_requested.store(true, .release);
                self.running.store(false, .release);
                // The request may come from a secondary CPU while CPU0 sits
                // in WFI; it has to notice `running` to tear the machine down.
                self.wakeAllVcpus();
                break :blk 0;
            },

            else => blk: {
                log.debug("unknown PSCI fn=0x{x}", .{fn_id});
                break :blk 0xFFFFFFFF;
            },
        };

        try vcpu.setReg(.x0, result);
        // NOTE: Do NOT advance PC - for HVC/SMC, PC already points past the instruction
    }

    const PSCI_INVALID_PARAMETERS: u64 = @bitCast(@as(i64, -2));
    const PSCI_ALREADY_ON: u64 = @bitCast(@as(i64, -4));
    const PSCI_INTERNAL_FAILURE: u64 = @bitCast(@as(i64, -6));

    /// PSCI CPU_ON: bring a secondary vCPU online on its own thread.
    fn psciCpuOn(self: *Machine, target_mpidr: u64, entry_point: u64, context_id: u64) u64 {
        const cpu_id = target_mpidr;
        if (cpu_id == 0 or cpu_id >= self.cpu_states.len) return PSCI_INVALID_PARAMETERS;

        const state = &self.cpu_states[cpu_id];
        if (state.started.load(.acquire)) return PSCI_ALREADY_ON;

        state.entry_point = entry_point;
        state.context_id = context_id;
        state.started.store(true, .release);

        state.thread = std.Thread.spawn(.{}, secondaryVcpuMain, .{ self, @as(u8, @intCast(cpu_id)) }) catch {
            state.started.store(false, .release);
            return PSCI_INTERNAL_FAILURE;
        };

        log.info("PSCI CPU_ON: cpu {} entry=0x{x}", .{ cpu_id, entry_point });
        return 0;
    }

    /// Entry point for secondary vCPU threads (HVF requires create+run
    /// on the same thread).
    fn secondaryVcpuMain(self: *Machine, cpu_id: u8) void {
        const state = &self.cpu_states[cpu_id];
        const vm = self.hv_vm orelse return;

        const vcpu = vm.createVcpu() catch |err| {
            log.err("cpu {}: vCPU creation failed: {}", .{ cpu_id, err });
            state.started.store(false, .release);
            return;
        };

        self.setupSecondaryState(vcpu, cpu_id, state.entry_point, state.context_id) catch |err| {
            log.err("cpu {}: state setup failed: {}", .{ cpu_id, err });
            state.started.store(false, .release);
            return;
        };
        state.vcpu = vcpu;

        self.runVcpuLoop(vcpu, cpu_id) catch |err| {
            log.warn("cpu {}: vCPU loop failed: {}", .{ cpu_id, err });
        };
        state.started.store(false, .release);
    }

    /// EL1 boot state for a CPU_ON'd secondary: like the primary but with
    /// the PSCI-provided entry point and context id.
    fn setupSecondaryState(
        self: *Machine,
        vcpu: *hypervisor.Vcpu,
        cpu_id: u8,
        entry_point: u64,
        context_id: u64,
    ) !void {
        _ = self;
        try setupVcpuFeatures(vcpu);
        try setupVcpuIdentity(vcpu, cpu_id);
        try vcpu.setSysReg(.vbar_el1, MemoryLayout.RAM_BASE);
        try vcpu.setSysReg(.sctlr_el1, 0);
        try vcpu.setReg(.cpsr, 0x3c5);
        try vcpu.setPC(entry_point);
        try vcpu.setReg(.x0, context_id);
    }

    /// Stop execution before joining: a secondary may be waiting on its WFI
    /// pipe or the startup barrier rather than inside hv_vcpu_run.
    fn joinSecondaryVcpus(self: *Machine) void {
        self.requestStop();
        for (self.cpu_states, 0..) |*state, i| {
            if (i == 0) continue;
            if (state.thread) |thread| {
                thread.join();
                state.thread = null;
            }
        }
    }

    fn handleSysReg(self: *Machine, vcpu: *hypervisor.Vcpu, cpu_id: u8, info: hypervisor.ExitInfo) !void {
        const iss = info.iss();
        const decoded = icc.IccHandler.decodeIss(iss);
        if (self.cpu_states[cpu_id].trace_exits) {
            const value = if (decoded.is_read or decoded.rt == 31) 0 else vcpu.getReg(@fromBackingInt(@intCast(decoded.rt))) catch 0;
            log.debug("sysreg {s} S{}_{}_C{}_C{}_{} (0x{x}) rt=x{} value=0x{x}", .{
                if (decoded.is_read) "read" else "write",
                (decoded.reg >> 14) & 3,
                (decoded.reg >> 11) & 7,
                (decoded.reg >> 7) & 0xF,
                (decoded.reg >> 3) & 0xF,
                decoded.reg & 7,
                decoded.reg,
                decoded.rt,
                value,
            });
        }

        if (self.handleTimerSysReg(vcpu, decoded.reg, decoded.rt, decoded.is_read)) {
            try vcpu.advancePC(info);
            return;
        }

        if (Pmu.isPmuReg(decoded.reg)) {
            const pmu = &self.cpu_states[cpu_id].pmu;
            const now_ticks = machTicks() -% self.vtimer_offset;
            if (decoded.is_read) {
                const value = pmu.read(decoded.reg, now_ticks);
                if (decoded.rt != 31) try vcpu.setReg(@fromBackingInt(@intCast(decoded.rt)), value);
            } else {
                const value = if (decoded.rt == 31) 0 else try vcpu.getReg(@fromBackingInt(@intCast(decoded.rt)));
                pmu.write(decoded.reg, value, now_ticks);
            }
            try vcpu.advancePC(info);
            return;
        }

        // Check if this is an ICC register. Only registers that touch shared
        // GIC distributor/redistributor state acquire `machine_lock`; per-CPU
        // ICC registers (PMR, BPR, CTLR, SRE, IGRPEN, RPR) are lock-free.
        if (self.icc_handler) |handler| {
            const need_lock = icc.IccHandler.needsSharedLock(decoded.reg, decoded.is_read);
            if (decoded.is_read) {
                const value = blk: {
                    if (need_lock) self.machine_lock.lockUncancelable(global.io());
                    defer if (need_lock) self.machine_lock.unlock(global.io());
                    break :blk handler.read(cpu_id, decoded.reg);
                };
                if (decoded.rt != 31) {
                    try vcpu.setReg(@fromBackingInt(@intCast(decoded.rt)), value);
                }
            } else {
                const value = if (decoded.rt == 31) 0 else try vcpu.getReg(@fromBackingInt(@intCast(decoded.rt)));
                if (need_lock) self.machine_lock.lockUncancelable(global.io());
                defer if (need_lock) self.machine_lock.unlock(global.io());
                handler.write(cpu_id, decoded.reg, value);
            }
        }

        try vcpu.advancePC(info);
    }

    /// Generic-timer registers HVF traps: the physical counter reads as the
    /// guest's virtual counter (no visible offset), and the EL1 physical
    /// timer is recorded but never fires (Windows programs the virtual one).
    fn handleTimerSysReg(self: *Machine, vcpu: *hypervisor.Vcpu, reg: u32, rt: u5, is_read: bool) bool {
        const CNTPCT_EL0: u32 = 0xDF01;
        const CNTPCTSS_EL0: u32 = 0xDF05;
        const CNTVCTSS_EL0: u32 = 0xDF06;
        const CNTP_TVAL_EL0: u32 = 0xDF10;
        const CNTP_CTL_EL0: u32 = 0xDF11;
        const CNTP_CVAL_EL0: u32 = 0xDF12;
        switch (reg) {
            CNTPCT_EL0, CNTPCTSS_EL0, CNTVCTSS_EL0 => {
                if (is_read and rt != 31) {
                    const counter = machTicks() -% self.vtimer_offset;
                    vcpu.setReg(@fromBackingInt(@intCast(rt)), counter) catch {};
                }
                return true;
            },
            CNTP_TVAL_EL0, CNTP_CTL_EL0, CNTP_CVAL_EL0 => {
                if (is_read) {
                    if (rt != 31) vcpu.setReg(@fromBackingInt(@intCast(rt)), 0) catch {};
                } else if (reg == CNTP_CTL_EL0) {
                    const value = if (rt == 31) 0 else vcpu.getReg(@fromBackingInt(@intCast(rt))) catch 0;
                    if (value & 1 != 0) log.warn("guest enabled the EL1 physical timer (unsupported)", .{});
                }
                return true;
            },
            else => return false,
        }
    }

    /// BOBRVM_DUMP_RAM_AFTER=<seconds> with BOBRVM_DUMP_RAM_ON_RESET=<path>:
    /// dump RAM once after the delay, for inspecting a guest that is wedged
    /// rather than crashing.
    fn timedRamDumpMain(self: *Machine, seconds: u64) void {
        std.Io.Clock.Duration.sleep(.{
            .raw = .{ .nanoseconds = seconds * std.time.ns_per_s },
            .clock = .awake,
        }, global.io()) catch {};
        if (!self.running.load(.acquire)) return;
        self.dumpRamOnReset();
    }

    /// BOBRVM_DUMP_RAM_ON_RESET=<path>: write guest RAM out when the guest
    /// asks for a reset, so a crash (e.g. a Windows bugcheck) can be
    /// examined offline.
    fn dumpRamOnReset(self: *Machine) void {
        const path_z = std.c.getenv("BOBRVM_DUMP_RAM_ON_RESET") orelse return;
        self.dumpRam(std.mem.span(path_z));
    }

    /// Write the guest RAM image to `path` (also the BOBRVM_KEY_FIFO "D<path>"
    /// command, for inspecting a live guest's logs).
    pub fn dumpRam(self: *Machine, path: []const u8) void {
        const ram = self.ram orelse return;
        const io = global.io();
        const file = std.Io.Dir.cwd().createFile(io, path, .{}) catch |err| {
            log.err("cannot dump RAM to {s}: {}", .{ path, err });
            return;
        };
        defer file.close(io);
        // pwrite rejects multi-gigabyte requests; chunk the image.
        const chunk_bytes: usize = 64 * 1024 * 1024;
        var offset: usize = 0;
        while (offset < ram.len) : (offset += chunk_bytes) {
            const end = @min(offset + chunk_bytes, ram.len);
            file.writePositionalAll(io, ram[offset..end], offset) catch |err| {
                log.err("cannot dump RAM to {s}: {}", .{ path, err });
                return;
            };
        }
        log.info("dumped {} bytes of guest RAM to {s}", .{ ram.len, path });
    }

    // =========================================================================
    // Private Methods
    // =========================================================================

    fn mapGuestRam(self: *Machine, vm: *hypervisor.VM) !void {
        var files: [2]std.Io.File = undefined;
        var files_len: u8 = 0;
        defer for (files[0..files_len]) |file| file.close(global.io());

        var overlays: [2]hypervisor.FileOverlay = undefined;
        var overlays_len: u8 = 0;
        self.ram_restored_via_overlay = false;
        if (self.config.restore_path) |restore_path| {
            if (self.openRestoreRamOverlay(restore_path, &files, &files_len)) |overlay| {
                overlays[overlays_len] = overlay;
                overlays_len += 1;
                self.ram_restored_via_overlay = true;
            }
        } else if (!self.config.isFirmwareBoot()) {
            if (self.config.kernel_path) |path| {
                overlays[overlays_len] = try self.openBootOverlay(
                    path,
                    MemoryLayout.KERNEL_BASE,
                    .kernel,
                    &files,
                    &files_len,
                );
                overlays_len += 1;
            }
            if (self.config.initrd_path) |path| {
                overlays[overlays_len] = try self.openBootOverlay(
                    path,
                    MemoryLayout.INITRD_BASE,
                    .initrd,
                    &files,
                    &files_len,
                );
                overlays_len += 1;
            }
        }

        self.ram_overlay_count = 0;
        self.ram = try vm.mapWithFileOverlays(
            MemoryLayout.RAM_BASE,
            self.config.ram_size,
            hypervisor.MEM_READ_WRITE_EXEC,
            overlays[0..overlays_len],
        );
        for (overlays[0..overlays_len], 0..) |overlay, i| {
            self.ram_overlay_ranges[i] = .{
                .start = overlay.memory_offset,
                .end = overlay.memory_offset + overlay.size,
            };
        }
        self.ram_overlay_count = overlays_len;
    }

    /// Open a suspend image for zero-copy MAP_PRIVATE demand-paged RAM restore.
    /// Returns null on unaligned (v1) or invalid images so `restoreFromFile`
    /// handles fallback streaming or reports `RestoreFailed` uniformly.
    fn openRestoreRamOverlay(
        self: *const Machine,
        path: []const u8,
        files: *[2]std.Io.File,
        files_len: *u8,
    ) ?hypervisor.FileOverlay {
        if (std.c.getenv("BOBRVM_NO_MMAP_RESTORE") != null) return null;
        assert(files_len.* < files.len);

        const io = global.io();
        const file = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only }) catch return null;
        var kept = false;
        defer if (!kept) file.close(io);

        var header: [28]u8 = undefined;
        const got = file.readPositionalAll(io, &header, 0) catch return null;
        if (got != header.len or !std.mem.eql(u8, header[0..8], SUSPEND_MAGIC)) return null;
        const version = std.mem.readInt(u32, header[8..12], .little);
        const state_len = std.mem.readInt(u64, header[12..20], .little);
        const ram_len = std.mem.readInt(u64, header[20..28], .little);
        if (ram_len != self.config.ram_size or ram_len == 0) return null;
        const ram_base = snapshot_directory.suspendRamOffset(version, state_len) catch return null;
        if (ram_base % std.heap.pageSize() != 0) return null;
        const stat = file.stat(io) catch return null;
        const expected_size = std.math.add(u64, ram_base, ram_len) catch return null;
        if (stat.size != expected_size) return null;

        files[files_len.*] = file;
        files_len.* += 1;
        kept = true;
        log.info("demand-paging snapshot RAM: {} MiB at file offset 0x{x}", .{
            ram_len / (1024 * 1024),
            ram_base,
        });
        return .{
            .fd = file.handle,
            .memory_offset = 0,
            .size = @intCast(ram_len),
            .file_offset = ram_base,
        };
    }

    const BootOverlayKind = enum { kernel, initrd };

    fn openBootOverlay(
        self: *Machine,
        path: []const u8,
        guest_addr: u64,
        kind: BootOverlayKind,
        files: *[2]std.Io.File,
        files_len: *u8,
    ) !hypervisor.FileOverlay {
        assert(files_len.* < files.len);
        assert(guest_addr >= MemoryLayout.RAM_BASE);

        const file = try std.Io.Dir.cwd().openFile(global.io(), path, .{});
        files[files_len.*] = file;
        files_len.* += 1;
        const size_u64 = (try file.stat(global.io())).size;
        const offset_u64 = guest_addr - MemoryLayout.RAM_BASE;
        if (size_u64 == 0) return error.EmptyBootImage;
        if (kind == .kernel and size_u64 > self.config.ram_size / 2) {
            return error.KernelTooLarge;
        }
        if (offset_u64 > self.config.ram_size or
            size_u64 > self.config.ram_size - offset_u64)
        {
            return error.InitrdTooLarge;
        }
        const size: usize = @intCast(size_u64);
        const offset: usize = @intCast(offset_u64);

        if (kind == .initrd) {
            self.initrd_start = guest_addr;
            self.initrd_end = guest_addr + size;
        }
        log.info("mapped {s}: {} bytes at 0x{x}", .{ @tagName(kind), size, guest_addr });
        return .{ .fd = file.handle, .memory_offset = offset, .size = size };
    }

    /// Minimum active pflash VARS prefix (768 KiB = 3 sectors: EDK2's variable
    /// store + FTW working + FTW spare). Avoids faulting 63+ MiB of erased tail.
    const PFLASH_VARS_MIN_ACTIVE_BYTES: usize = 3 * Pflash.SECTOR_SIZE;

    fn pflashVarsActiveSize(loaded_bytes: usize) usize {
        const wanted = @max(loaded_bytes, PFLASH_VARS_MIN_ACTIVE_BYTES);
        const aligned = std.mem.alignForward(usize, wanted, Pflash.SECTOR_SIZE);
        return @min(aligned, MemoryLayout.PFLASH_VARS_SIZE);
    }

    fn mapPflashRegions(self: *Machine, vm: *hypervisor.VM) !void {
        try self.mapPflashCode(vm);
        try self.mapPflashVars(vm);
    }

    fn mapPflashCode(self: *Machine, vm: *hypervisor.VM) !void {
        // Map only the populated page-aligned firmware prefix via MAP_PRIVATE
        // overlay; unmapped tail reads trap and return erased flash (0xFF)
        // without faulting or memsetting ~61 MiB of unused bank space.
        self.pflash_code = null;
        self.pflash_code_mapped_len = 0;
        const firmware_path = self.config.firmware_path orelse return;

        log.info("loading firmware: {s}", .{firmware_path});
        const file = try std.Io.Dir.cwd().openFile(global.io(), firmware_path, .{});
        defer file.close(global.io());
        const stat = try file.stat(global.io());
        if (stat.size > MemoryLayout.PFLASH_CODE_SIZE) {
            log.err("firmware too large: {} bytes (max {})", .{
                stat.size, MemoryLayout.PFLASH_CODE_SIZE,
            });
            return error.FirmwareTooLarge;
        }
        const firmware_size: usize = @intCast(stat.size);
        if (firmware_size == 0) return;

        const mapped_size = @min(
            std.mem.alignForward(usize, firmware_size, std.heap.pageSize()),
            MemoryLayout.PFLASH_CODE_SIZE,
        );
        const overlays = [_]hypervisor.FileOverlay{.{
            .fd = file.handle,
            .memory_offset = 0,
            .size = firmware_size,
        }};
        const code = try vm.mapWithFileOverlays(
            MemoryLayout.PFLASH_CODE_BASE,
            mapped_size,
            hypervisor.MEM_READ_EXEC,
            &overlays,
        );
        if (firmware_size < mapped_size) {
            @memset(code[firmware_size..mapped_size], 0xFF);
        }
        self.pflash_code = code;
        self.pflash_code_mapped_len = mapped_size;
        log.info("mapped firmware: {} bytes ({} KiB active) at 0x{x}", .{
            firmware_size,
            mapped_size / 1024,
            MemoryLayout.PFLASH_CODE_BASE,
        });
    }

    fn mapPflashVars(self: *Machine, vm: *hypervisor.VM) !void {
        // Reserve the 64 MiB bank VA anonymously without touching tail pages.
        // Only the active var-store prefix is mapped into HVF so startup avoids
        // faulting 63+ MiB and hv_vm_protect only walks the active pages.
        const vars = try std.posix.mmap(
            null,
            MemoryLayout.PFLASH_VARS_SIZE,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        );
        self.pflash_vars = vars;
        self.pflash_vars_mapped_len = 0;

        // Snapshot restore populates pflash_vars from the snapshot image; skip
        // disk reads and flash erasing here.
        if (self.config.restore_path != null) {
            self.vars_flash = Pflash.initLazy(vars, 0);
            return;
        }

        const vars_filled = try self.loadPflashVarsInitial(vars);
        const active_len = pflashVarsActiveSize(vars_filled);
        if (vars_filled < active_len) {
            erasePflashSlices(&.{}, vars[vars_filled..active_len]);
        }
        try vm.mapExisting(
            vars[0..active_len],
            MemoryLayout.PFLASH_VARS_BASE,
            hypervisor.MEM_READ,
        );
        self.pflash_vars_mapped_len = active_len;
        self.vars_flash = Pflash.initLazy(vars, active_len);
        log.debug("mapped pflash VARS active prefix: 0x{x} + {} KiB", .{
            MemoryLayout.PFLASH_VARS_BASE,
            active_len / 1024,
        });
    }

    fn loadPflashVarsInitial(self: *Machine, vars: []align(std.heap.page_size_min) u8) !usize {
        const vars_path = self.config.vars_path orelse return 0;
        const existing = std.Io.Dir.cwd().openFile(global.io(), vars_path, .{}) catch |err| {
            if (err != error.FileNotFound) return err;
            if (try self.overlayBundledVarsTemplate(vars)) |filled| {
                log.info("initialized UEFI vars from bundled template", .{});
                return filled;
            }
            log.info("UEFI vars file not found, starting erased: {s}", .{vars_path});
            return 0;
        };
        defer existing.close(global.io());

        // User vars_path may be truncated by persistVars(), so read into
        // anonymous memory instead of MAP_PRIVATE-mapping it.
        const stat = try existing.stat(global.io());
        const vars_size: usize = @intCast(@min(stat.size, vars.len));
        const bytes_read = try existing.readPositionalAll(global.io(), vars[0..vars_size], 0);
        log.info("loaded UEFI vars: {} bytes from {s}", .{ bytes_read, vars_path });
        return bytes_read;
    }

    fn overlayBundledVarsTemplate(
        self: *Machine,
        vars: []align(std.heap.page_size_min) u8,
    ) !?usize {
        assert(self.config.isFirmwareBoot());
        const firmware_path = self.config.firmware_path orelse return null;
        const firmware_dir = std.fs.path.dirname(firmware_path) orelse return null;
        const template_path = try std.fs.path.join(self.alloc, &.{ firmware_dir, "QEMU_VARS.fd" });
        defer self.alloc.free(template_path);

        const file = std.Io.Dir.cwd().openFile(global.io(), template_path, .{}) catch |err| {
            if (err == error.FileNotFound) return null;
            return err;
        };
        defer file.close(global.io());

        const stat = try file.stat(global.io());
        const template_size: usize = @intCast(@min(stat.size, vars.len));
        if (template_size > 0) {
            const mapped = try std.posix.mmap(
                vars.ptr,
                template_size,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .PRIVATE, .FIXED = true },
                file.handle,
                0,
            );
            assert(mapped.ptr == vars.ptr);
        }
        return template_size;
    }

    /// Keep the HVF guest mapping of `pflash_vars` in sync with `target_len`.
    fn syncPflashVarsMapping(
        self: *Machine,
        target_len: usize,
        flags: hypervisor.MemoryFlags,
    ) !void {
        const vm = self.hv_vm orelse return;
        const vars = self.pflash_vars orelse return;
        assert(target_len <= vars.len);
        assert(target_len % Pflash.SECTOR_SIZE == 0);
        if (target_len == self.pflash_vars_mapped_len) {
            if (target_len > 0) {
                try vm.protect(MemoryLayout.PFLASH_VARS_BASE, target_len, flags);
            }
            return;
        }
        if (self.pflash_vars_mapped_len > 0) {
            try vm.unmap(MemoryLayout.PFLASH_VARS_BASE, self.pflash_vars_mapped_len);
            self.pflash_vars_mapped_len = 0;
        }
        if (target_len > 0) {
            try vm.mapExisting(vars[0..target_len], MemoryLayout.PFLASH_VARS_BASE, flags);
            self.pflash_vars_mapped_len = target_len;
        }
    }

    /// Route a guest access to the VARS flash bank through the CFI device and
    /// keep only the active var-store HVF mapping in step with array/command mode.
    fn handlePflashVarsMmio(
        self: *Machine,
        vcpu: *hypervisor.Vcpu,
        access: MmioAccess,
        addr: u64,
    ) !void {
        const flash = &(self.vars_flash orelse return);
        const offset = addr - MemoryLayout.PFLASH_VARS_BASE;
        if (access.is_write) {
            const value = if (access.srt == 31)
                0
            else
                try vcpu.getReg(@fromBackingInt(@intCast(access.srt)));
            const trapped_reads = flash.readsTrap();
            flash.write(offset, access.size, value);
            const flags: hypervisor.MemoryFlags = if (flash.readsTrap()) .{} else hypervisor.MEM_READ;
            if (flash.active_len > self.pflash_vars_mapped_len) {
                try self.syncPflashVarsMapping(flash.active_len, flags);
            } else if (flash.readsTrap() != trapped_reads and self.pflash_vars_mapped_len > 0) {
                try self.hv_vm.?.protect(
                    MemoryLayout.PFLASH_VARS_BASE,
                    self.pflash_vars_mapped_len,
                    flags,
                );
            }
        } else {
            const value = flash.read(offset, access.size);
            if (access.srt != 31) try vcpu.setReg(@fromBackingInt(@intCast(access.srt)), value);
        }
    }

    /// Write the trimmed active variable store back to `vars_path` when changed.
    fn persistVars(self: *Machine) void {
        const vars_path = self.config.vars_path orelse return;
        const flash = &(self.vars_flash orelse return);
        if (!flash.dirty) return;

        const active = flash.activeBytes();
        const trimmed_len = trimErasedFlash(active);
        const payload = active[0..trimmed_len];

        const io = global.io();
        const file = std.Io.Dir.cwd().createFile(io, vars_path, .{}) catch |err| {
            log.err("cannot write UEFI vars {s}: {}", .{ vars_path, err });
            return;
        };
        defer file.close(io);
        file.writePositionalAll(io, payload, 0) catch |err| {
            log.err("cannot write UEFI vars {s}: {}", .{ vars_path, err });
            return;
        };
        flash.dirty = false;
        log.info("saved UEFI vars: {} bytes to {s}", .{ payload.len, vars_path });
    }

    fn erasePflashSlices(code: []u8, vars: []u8) void {
        const total_bytes = code.len + vars.len;
        if (total_bytes == 0) return;
        const page_size = std.heap.pageSize();
        if (total_bytes <= page_size) {
            if (code.len > 0) @memset(code, 0xFF);
            if (vars.len > 0) @memset(vars, 0xFF);
            return;
        }
        const worker_count_max = 8;
        const max_useful_workers = std.math.divCeil(usize, total_bytes, page_size) catch 1;
        const worker_count = @min(
            @min(std.Thread.getCpuCount() catch 4, worker_count_max),
            max_useful_workers,
        );
        assert(worker_count > 0);
        const chunk_bytes_unaligned = std.math.divCeil(
            usize,
            total_bytes,
            worker_count,
        ) catch unreachable;
        const chunk_bytes = std.mem.alignForward(
            usize,
            chunk_bytes_unaligned,
            page_size,
        );
        var jobs: [worker_count_max]PflashEraseJob = undefined;
        var threads: [worker_count_max - 1]?std.Thread = @splat(null);

        // Anonymous mappings start at zero, but flash must read as erased
        // (0xFF). Fault the independent banks in parallel; serial first-touch
        // dominates UEFI host startup on large QEMU-compatible flash windows.
        for (0..worker_count) |index| {
            const start = @min(index * chunk_bytes, total_bytes);
            const end = @min(start + chunk_bytes, total_bytes);
            jobs[index] = .{
                .code = code,
                .vars = vars,
                .start = start,
                .end = end,
            };
        }
        for (threads[0 .. worker_count - 1], jobs[0 .. worker_count - 1]) |*thread, *job| {
            thread.* = std.Thread.spawn(
                .{ .stack_size = 64 * 1024 },
                PflashEraseJob.run,
                .{job},
            ) catch null;
        }
        jobs[worker_count - 1].run();
        for (threads[0 .. worker_count - 1], jobs[0 .. worker_count - 1]) |thread, *job| {
            if (thread) |worker| worker.join() else job.run();
        }
    }

    /// Firmware boots get their ACPI tables through fw_cfg; Windows boots
    /// from nothing else, and EDK2 installs them alongside the DTB.
    fn publishAcpiTables(self: *Machine) !void {
        assert(self.acpi_blobs == null);
        const layout = acpi.Layout{
            .cpu_count = self.config.vcpu_count,
            .gicd_base = MemoryLayout.GIC_DIST_BASE,
            .gicr_base = MemoryLayout.GIC_REDIST_BASE,
            .uart_base = MemoryLayout.UART_BASE,
            .uart_gsiv = 32 + 1,
            .rtc_base = MemoryLayout.RTC_BASE,
            .rtc_gsiv = 32 + 2,
            .fw_cfg_base = MemoryLayout.FW_CFG_BASE,
            .ecam_base = MemoryLayout.ECAM_BASE,
            .ecam_size = MemoryLayout.ECAM_SIZE,
            .pci_mmio_base = MemoryLayout.PCI_MMIO_BASE,
            .pci_mmio_size = MemoryLayout.PCI_MMIO_SIZE,
            .pci_mmio64_base = MemoryLayout.pciMmio64Base(self.config.ram_size),
            .pci_mmio64_size = MemoryLayout.PCI_MMIO64_SIZE,
            .pci_io_base = MemoryLayout.PCI_IO_BASE,
            .pci_io_size = MemoryLayout.PCI_IO_SIZE,
            .pci_intx_gsiv_base = 32 + 48,
        };
        var blobs = try acpi.build(self.alloc, layout);
        errdefer blobs.deinit(self.alloc);
        // Three short, fixed names on an empty table cannot fail.
        _ = self.fw_cfg.addFile(acpi.LOADER_FILE, blobs.loader, null, null) catch unreachable;
        _ = self.fw_cfg.addFile(acpi.TABLES_FILE, blobs.tables, null, null) catch unreachable;
        _ = self.fw_cfg.addFile(acpi.RSDP_FILE, blobs.rsdp, null, null) catch unreachable;
        self.acpi_blobs = blobs;
        log.info("published ACPI tables: {} bytes", .{blobs.tables.len});
    }

    const RAMFB_CONFIG_SIZE = 28;
    const RAMFB_TICK_NS: u64 = std.time.ns_per_s / 30;

    /// Publish EDK2 fast-boot knobs and OpenFirmware boot order over fw_cfg.
    ///
    /// - `etc/boot-menu-wait` = 0 (u16 LE) removes the front-page countdown.
    /// - For local UEFI boots (`!firmware_netboot`), disable DXE network, PXE,
    ///   and EFI shell drivers so firmware boots straight to local media
    ///   without binding network stacks or stalling on PXE fallback.
    /// - `bootorder` prefers attached optical installer media when present,
    ///   otherwise the primary disk first, followed by `HALT` so EDK2 never
    ///   appends slow fallback entries.
    ///
    /// QemuBootOrderLib translates these OpenFirmware paths to UEFI prefixes:
    /// https://github.com/tianocore/edk2/blob/master/OvmfPkg/Library/QemuBootOrderLib/QemuBootOrderLib.c
    const BOOT_MENU_WAIT_ZERO: [2]u8 = .{ 0, 0 };

    fn publishFirmwareBootConfig(self: *Machine) void {
        _ = self.fw_cfg.addConstFile("etc/boot-menu-wait", &BOOT_MENU_WAIT_ZERO) catch unreachable;

        const has_optical_installer = self.config.disk2_optical and self.config.disk2_path != null;
        if (!self.config.firmware_netboot) {
            const disable_opts = [_][]const u8{
                "opt/org.tianocore/VirtioNetSupport",
                "opt/org.tianocore/IPv4PXESupport",
                "opt/org.tianocore/IPv6PXESupport",
                "opt/org.tianocore/IPv4Support",
                "opt/org.tianocore/IPv6Support",
                "opt/org.tianocore/EFIShellSupport",
            };
            for (disable_opts) |opt| {
                _ = self.fw_cfg.addConstFile(opt, "no") catch unreachable;
            }
        }

        if (has_optical_installer) {
            const optical_order = if (self.config.firmware_netboot)
                std.fmt.comptimePrint(
                    "/pci@i0cf8/usb@{x}/storage@3/channel@0/disk@0,0\n" ++
                        "/pci@i0cf8/storage@0\n",
                    .{PCI_SLOT_USB},
                )
            else
                std.fmt.comptimePrint(
                    "/pci@i0cf8/usb@{x}/storage@3/channel@0/disk@0,0\n" ++
                        "/pci@i0cf8/storage@0\nHALT\n",
                    .{PCI_SLOT_USB},
                );
            _ = self.fw_cfg.addConstFile("bootorder", optical_order) catch unreachable;
            return;
        }

        if (self.config.firmware_netboot) return;

        const local_order: ?[]const u8 = if (self.config.disk_path != null and
            self.config.disk2_path != null)
            "/pci@i0cf8/storage@0\n/pci@i0cf8/storage@1\nHALT\n"
        else if (self.config.disk_path != null)
            "/pci@i0cf8/storage@0\nHALT\n"
        else if (self.config.disk2_path != null)
            "/pci@i0cf8/storage@1\nHALT\n"
        else
            null;
        if (local_order) |order| {
            _ = self.fw_cfg.addConstFile("bootorder", order) catch unreachable;
        }
    }

    /// Offer "etc/ramfb": EDK2's QemuRamfbDxe allocates a framebuffer in
    /// reserved guest RAM and writes its geometry back through fw_cfg.
    fn publishRamfb(self: *Machine) void {
        _ = self.fw_cfg.addFile("etc/ramfb", &self.ramfb_config, ramfbConfigWritten, self) catch unreachable;
    }

    /// fw_cfg write callback: RAMFBCfg {addr u64, fourcc u32, flags u32,
    /// width u32, height u32, stride u32}, all big-endian.
    fn ramfbConfigWritten(userdata: ?*anyopaque, offset: u32, bytes: []const u8) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        if (offset + bytes.len < RAMFB_CONFIG_SIZE) return; // partial write, wait for the rest
        const cfg = &self.ramfb_config;
        const addr = std.mem.readInt(u64, cfg[0..8], .big);
        const fourcc = std.mem.readInt(u32, cfg[8..12], .big);
        const width = std.mem.readInt(u32, cfg[16..20], .big);
        const height = std.mem.readInt(u32, cfg[20..24], .big);
        var stride = std.mem.readInt(u32, cfg[24..28], .big);
        if (stride == 0) stride = width *| 4;
        const gpu_dev = self.gpu orelse return;

        const DRM_FORMAT_XRGB8888: u32 = 0x3432_5258; // 'XR24'
        const ram_len: u64 = if (self.ram) |ram| ram.len else 0;
        const fb_bytes = @as(u64, stride) * height;
        const valid = addr == 0 or
            (fourcc == DRM_FORMAT_XRGB8888 and width > 0 and height > 0 and
                width <= virtio.Gpu.MAX_RESOURCE_DIM and height <= virtio.Gpu.MAX_RESOURCE_DIM and
                stride >= width * 4 and stride % 4 == 0 and
                addr >= MemoryLayout.RAM_BASE and addr - MemoryLayout.RAM_BASE + fb_bytes <= ram_len);
        if (!valid) {
            log.warn("ramfb: rejected config addr=0x{x} fourcc=0x{x} {}x{} stride={}", .{
                addr, fourcc, width, height, stride,
            });
            return;
        }
        if (addr == 0) {
            gpu_dev.setRamfb(null);
            return;
        }
        log.info("ramfb: {}x{} stride={} at 0x{x}", .{ width, height, stride, addr });
        gpu_dev.setRamfb(.{ .addr = addr, .width = width, .height = height, .stride = stride });
        if (self.ramfb_ticker == null) {
            self.ramfb_ticker = std.Thread.spawn(.{}, ramfbTickerMain, .{self}) catch null;
        }
    }

    fn ramfbTickerMain(self: *Machine) void {
        while (!self.ramfb_ticker_stop.load(.acquire)) {
            std.Io.Clock.Duration.sleep(.{
                .raw = .{ .nanoseconds = RAMFB_TICK_NS },
                .clock = .awake,
            }, global.io()) catch {};
            if (self.gpu) |gpu_dev| gpu_dev.ramfbTick();
        }
    }

    /// Firmware boots reach block and GPU devices over virtio-pci; hide
    /// their virtio-mmio twins from the device tree so EDK2 does not drive
    /// one device through two transports (its second instance never gets
    /// a response and VirtioFlush() polls forever).
    fn firmwareVirtioSkipMask(self: *const Machine) u16 {
        if (!self.config.isFirmwareBoot()) return 0;
        var mask: u16 = 0;
        if (self.config.disk_path != null) mask |= 1 << 1;
        if (self.config.disk2_path != null) mask |= 1 << 2;
        if (self.config.enable_gpu) {
            const gpu_slot: u4 = @intCast(1 + self.config.blockDeviceCount());
            mask |= @as(u16, 1) << gpu_slot; // virtio-gpu
            mask |= @as(u16, 1) << (gpu_slot + 1); // keyboard
            mask |= @as(u16, 1) << (gpu_slot + 2); // tablet
        }
        if (self.config.enable_net and self.pciNetEnabled()) {
            const net_slot: u4 = @intCast(1 + self.config.blockDeviceCount() +
                (if (self.config.enable_gpu) @as(u8, 3) else 0));
            mask |= @as(u16, 1) << net_slot;
        }
        if (self.config.shared_dir != null) {
            const rng_slot: u4 = @intCast(1 + self.config.blockDeviceCount() +
                (if (self.config.enable_gpu) @as(u8, 3) else 0) +
                @intFromBool(self.config.enable_net));
            const balloon_slot: u4 = rng_slot + 2; // rng + p9
            const fs_slot: u4 = balloon_slot + 1 + @intFromBool(self.config.enable_snd);
            mask |= @as(u16, 1) << fs_slot;
        }
        return mask;
    }

    fn generateDtb(self: *Machine) !void {
        var stack_allocator_buffer: [dtb.DtbBuilder.scratch_bytes]u8 = undefined;
        var stack_allocator: std.heap.BufferFirstAllocator = .init(&stack_allocator_buffer, self.alloc);
        var builder = dtb.DtbBuilder.init(stack_allocator.allocator());
        defer builder.deinit();

        // Count virtio devices: console (slot 0) + block devices + gpu
        // + keyboard + mouse (input accompanies the display) + net + rng
        // (always present) + 9p (with shared_dir) + balloon (always present)
        // + snd (opt-in) + virtio-fs (with shared_dir).
        const virtio_count: u8 = 1 + self.config.blockDeviceCount() +
            (if (self.config.enable_gpu) @as(u8, 3) else 0) +
            @intFromBool(self.config.enable_net) + 1 +
            @intFromBool(self.config.shared_dir != null) + 1 +
            @intFromBool(self.config.enable_snd) +
            @intFromBool(self.config.shared_dir != null);

        const config = dtb.DtbConfig{
            .ram_base = MemoryLayout.RAM_BASE,
            .ram_size = self.config.ram_size,
            .vcpu_count = self.config.vcpu_count,
            .cmdline = self.config.cmdline,
            .initrd_start = self.initrd_start,
            .initrd_end = self.initrd_end,
            .virtio_count = virtio_count,
            .virtio_skip_mask = self.firmwareVirtioSkipMask(),
            .virtio_base = MemoryLayout.VIRTIO_BASE,
            .virtio_size = MemoryLayout.VIRTIO_SIZE,
            .uart_base = MemoryLayout.UART_BASE,
            .rtc_base = MemoryLayout.RTC_BASE,
            .gic_dist_base = MemoryLayout.GIC_DIST_BASE,
            .gic_redist_base = MemoryLayout.GIC_REDIST_BASE,
            .flash_enabled = self.config.isFirmwareBoot(),
            .flash_base = MemoryLayout.PFLASH_CODE_BASE,
            .flash_bank_size = MemoryLayout.PFLASH_CODE_SIZE,
            .pcie_enabled = self.config.isFirmwareBoot(),
            .pcie_ecam_base = MemoryLayout.ECAM_BASE,
            .pcie_ecam_size = MemoryLayout.ECAM_SIZE,
            .pcie_mmio_base = MemoryLayout.PCI_MMIO_BASE,
            .pcie_mmio_size = MemoryLayout.PCI_MMIO_SIZE,
            .pcie_mmio64_base = MemoryLayout.pciMmio64Base(self.config.ram_size),
            .pcie_mmio64_size = MemoryLayout.PCI_MMIO64_SIZE,
            .pcie_io_base = MemoryLayout.PCI_IO_BASE,
            .pcie_io_size = MemoryLayout.PCI_IO_SIZE,
            .fw_cfg_base = MemoryLayout.FW_CFG_BASE,
        };

        const dtb_addr = self.dtbGuestAddress();
        const ram_offset = dtb_addr - MemoryLayout.RAM_BASE;
        const ram = self.ram.?;

        if (ram_offset >= ram.len) {
            log.err("DTB too large or wrong offset", .{});
            return error.InitrdTooLarge; // Reuse error
        }

        const dtb_data = builder.generateInto(config, ram[ram_offset..]) catch |err| switch (err) {
            error.NoSpaceLeft => {
                log.err("DTB too large or wrong offset", .{});
                return error.InitrdTooLarge;
            },
            else => return err,
        };
        log.info("loaded DTB: {} bytes at 0x{x}", .{ dtb_data.len, dtb_addr });
    }

    fn dtbGuestAddress(self: *const Machine) u64 {
        // ArmVirtQemu firmware has PcdDeviceTreeInitialBaseAddress fixed at
        // the first byte of RAM. Direct Linux boot keeps the DTB near the top
        // of the low-memory window to avoid the kernel and initrd.
        return if (self.config.isFirmwareBoot())
            MemoryLayout.RAM_BASE
        else
            MemoryLayout.dtbBase(self.config.ram_size);
    }

    fn initGic(self: *Machine) !void {
        // Initialize GIC
        self.gic_device = try gic.Gic.init(self.alloc, self.config.vcpu_count);
        // Set up IRQ injection callback
        self.gic_device.?.setInjectCallback(gicInjectIrqCallback, self);
        self.gic_device.?.setEoiCallback(gicEoiCallback, self);
        log.debug("initialized GIC at 0x{x}", .{MemoryLayout.GIC_DIST_BASE});

        // Initialize ICC handler
        self.icc_handler = try icc.IccHandler.init(self.alloc, self.gic_device.?, self.config.vcpu_count);
        log.debug("initialized ICC handler", .{});
    }

    fn initVirtioDevices(self: *Machine) !void {
        // Initialize UART (PL011 for earlycon)
        self.uart = virtio.Uart.init();
        if (self.console_output) |cb| {
            self.uart.setOutputCallback(
                virtio.uart.Output.initRaw(cb, self.console_userdata),
            );
        }
        self.uart.setIrqCallback(
            callback_binding.Handler1(Machine, bool, void, uartIrqCallback).bind(self),
        );
        log.debug("initialized UART at 0x{x}", .{MemoryLayout.UART_BASE});

        self.rtc = virtio.Rtc.init();
        log.debug("initialized RTC at 0x{x}", .{MemoryLayout.RTC_BASE});

        // Initialize console (slot 0). The extra multiport ports are the
        // guest-agent substrate: stock spice-vdagent and qemu-guest-agent
        // attach to these names; host-side protocol handlers arrive with
        // the clipboard/agent features (ports are inert until then).
        self.console = try virtio.Console.init(self.alloc, &.{
            "com.redhat.spice.0",
            "org.qemu.guest_agent.0",
            "org.bobrvm.agent.0",
            "org.bobrvm.clipboard.0",
        });
        self.console.?.setInitialSize(
            self.config.console_size.columns,
            self.config.console_size.rows,
        );
        if (self.console_output) |cb| {
            self.console.?.setOutputCallback(
                virtio.console.Output.initRaw(cb, self.console_userdata),
            );
        }
        // Set up IRQ callback - virtio console is SPI 32 (intid 32)
        self.registerVirtioMmioDevice(
            0,
            .{ .console = self.console.? },
            consoleIrqCallback,
        );
        log.debug("initialized virtio-console at 0x{x}", .{MemoryLayout.virtioBase(0)});

        // qemu-guest-agent channel on the second named port.
        self.qga = try self.alloc.create(agent.Qga);
        self.qga.?.* = agent.Qga.init(
            self.alloc,
            callback_binding.Handler1(Machine, []const u8, void, qgaSend).bind(self),
        );
        self.console.?.setPortOutput(
            QGA_PORT,
            callback_binding.Handler1(Machine, []const u8, void, qgaFeed).bind(self),
        );
        self.qga.?.sync(@divTrunc(hostRealNs(), std.time.ns_per_ms));
        self.qga.?.ping();

        // spice-vdagent clipboard channel on the first named port.
        self.vdagent = agent.Vdagent.init(
            self.alloc,
            callback_binding.Handler1(Machine, []const u8, void, vdagentSend).bind(self),
        );
        self.console.?.setPortOutput(
            SPICE_PORT,
            callback_binding.Handler1(Machine, []const u8, void, vdagentFeed).bind(self),
        );

        self.native_agent = try self.alloc.create(agent.Native);
        const authentication_capability = if (self.config.enable_touch_id)
            agent.native.Capability.authentication_v1
        else
            0;
        self.native_agent.?.* = agent.Native.init(
            self.alloc,
            callback_binding.Handler1(Machine, []const u8, void, nativeAgentSend).bind(self),
            .{
                .capabilities = agent.native.Capability.file_transfer | authentication_capability,
            },
        );
        self.console.?.setPortOutput(
            BOBRVM_AGENT_PORT,
            callback_binding.Handler1(Machine, []const u8, void, nativeAgentFeed).bind(self),
        );
        self.native_agent.?.begin();

        self.wayland_agent = try self.alloc.create(agent.Native);
        self.wayland_agent.?.* = agent.Native.init(
            self.alloc,
            callback_binding.Handler1(Machine, []const u8, void, waylandAgentSend).bind(self),
            .{ .capabilities = agent.native.Capability.clipboard },
        );
        self.console.?.setPortOutput(
            BOBRVM_CLIPBOARD_PORT,
            callback_binding.Handler1(Machine, []const u8, void, waylandAgentFeed).bind(self),
        );
        self.wayland_agent.?.begin();

        // Initialize primary block device (slot 1) if disk_path is set
        if (self.config.disk_path) |disk_path| {
            self.block = try virtio.Block.init(self.alloc);
            try self.block.?.attachDisk(disk_path, self.config.disk_read_only);
            self.block.?.setAsyncCompletion(
                callback_binding.Handler0(Machine, void, blkCompletionCallback).bind(self),
            );
            self.registerVirtioMmioDevice(1, .{ .block = self.block.? }, blk1IrqCallback);
            log.debug("initialized virtio-blk at 0x{x} with disk: {s}", .{
                MemoryLayout.virtioBase(1),
                disk_path,
            });
        }

        // Initialize secondary block device (slot 2) if disk2_path is set (typically ISO)
        if (!self.config.disk2_optical) if (self.config.disk2_path) |disk2_path| {
            log.debug("attaching disk2: {s} (len={})", .{ disk2_path, disk2_path.len });
            self.block2 = try virtio.Block.init(self.alloc);
            self.block2.?.attachDisk(disk2_path, self.config.disk2_read_only) catch |err| {
                log.err("failed to attach disk2 '{s}': {}", .{ disk2_path, err });
                return err;
            };
            self.block2.?.setAsyncCompletion(
                callback_binding.Handler0(Machine, void, blkCompletionCallback).bind(self),
            );
            self.registerVirtioMmioDevice(2, .{ .block = self.block2.? }, blk2IrqCallback);
            log.debug("initialized virtio-blk2 at 0x{x} with disk: {s} (read-only: {})", .{
                MemoryLayout.virtioBase(2),
                disk2_path,
                self.config.disk2_read_only,
            });
        };

        // Initialize GPU (slot after the block devices) if enabled
        if (self.config.enable_gpu) {
            self.gpu_slot = 1 + self.config.blockDeviceCount();
            self.gpu = try virtio.Gpu.initWithMemoryLimit(
                self.alloc,
                self.config.enable_virgl,
                self.config.gpu_memory_bytes,
            );
            // Venus host-visible memory window: a guest-PA range above RAM that
            // host blob memory is hv_vm_map'd into on RESOURCE_MAP_BLOB. Its
            // presence makes the guest kernel set VIRTGPU_PARAM_HOST_VISIBLE.
            if (self.config.enable_virgl) {
                if (self.hv_vm) |vm| {
                    const hv_base = MemoryLayout.pciMmio64Base(self.config.ram_size);
                    self.gpu.?.setHostVisible(
                        hv_base,
                        self.config.gpu_memory_bytes,
                        hostVisibleMapFn,
                        hostVisibleUnmapFn,
                        vm,
                    );
                    log.debug("virtio-gpu host-visible window: 0x{x} + {}MB", .{
                        hv_base,
                        self.config.gpu_memory_bytes / (1024 * 1024),
                    });
                }
            }
            self.gpu.?.setDisplaySize(self.config.display_width, self.config.display_height);
            self.gpu.?.setCpuScanoutRequired(self.frame_readback_required);
            self.gpu.?.setFenceWakeCallback(
                virtio.gpu.FenceWake.initRaw(gpuFenceWakeCallback, self),
            );
            self.registerVirtioMmioDevice(
                self.gpu_slot,
                .{ .gpu = self.gpu.? },
                gpuIrqCallback,
            );
            if (self.frame_callback) |cb| {
                self.gpu.?.setFrameCallback(
                    virtio.gpu.FrameReady.initRaw(cb, self.frame_userdata),
                );
            }
            log.debug("initialized virtio-gpu at 0x{x} (slot {}, {}x{})", .{
                MemoryLayout.virtioBase(self.gpu_slot),
                self.gpu_slot,
                self.config.display_width,
                self.config.display_height,
            });

            // Input devices accompany the display.
            self.keyboard_slot = self.gpu_slot + 1;
            self.keyboard = try virtio.Input.init(self.alloc, .keyboard);
            self.registerVirtioMmioDevice(
                self.keyboard_slot,
                .{ .input = self.keyboard.? },
                keyboardIrqCallback,
            );

            self.mouse_slot = self.gpu_slot + 2;
            self.mouse = try virtio.Input.init(self.alloc, .tablet);
            self.registerVirtioMmioDevice(
                self.mouse_slot,
                .{ .input = self.mouse.? },
                mouseIrqCallback,
            );

            log.debug("initialized virtio-input at slots {} (kbd), {} (mouse)", .{
                self.keyboard_slot,
                self.mouse_slot,
            });
        }

        // Initialize network (slot after everything else) if enabled
        if (self.config.enable_net) {
            self.net_slot = 1 + self.config.blockDeviceCount() +
                (if (self.config.enable_gpu) @as(u8, 3) else 0);
            self.net = try virtio.Net.init(self.alloc);
            self.registerVirtioMmioDevice(
                self.net_slot,
                .{ .net = self.net.? },
                netIrqCallback,
            );
            self.nat = mininat.MiniNat.init(
                self.alloc,
                callback_binding.Handler1(
                    Machine,
                    []const u8,
                    void,
                    natReplyCallback,
                ).bind(self),
            );
            self.nat.setReplyLease(
                callback_binding.Handler1(
                    Machine,
                    usize,
                    ?mininat.ReplyLease,
                    natReplyReserveCallback,
                ).bind(self),
                callback_binding.Handler1(
                    Machine,
                    mininat.ReplyLease,
                    void,
                    natReplyCommitCallback,
                ).bind(self),
            );
            self.nat.setRxReady(
                callback_binding.Handler0(Machine, bool, natRxReadyCallback).bind(self),
            );
            self.nat.setBatchNotify(
                callback_binding.Handler0(Machine, void, natBatchNotifyCallback).bind(self),
            );
            self.nat.setGsoEnabled(true);
            self.nat.setGsoReady(
                callback_binding.Handler0(Machine, bool, natGsoReadyCallback).bind(self),
            );
            self.net.?.setRxDrainNotify(
                callback_binding.Handler0(Machine, void, netRxDrainCallback).bind(self),
            );
            if (self.config.network_shared) self.net.?.config.mac = self.config.network_mac;
            if (!self.config.isolate_host and self.config.network_shared) {
                if (self.config.forwards.len != 0 or self.config.docker_socket_path != null)
                    return error.Unexpected;
                self.shared_network = SharedNetwork.create(
                    self.alloc,
                    self.config.network_mac,
                    .{
                        .reserve = callback_binding.Handler1(
                            Machine,
                            usize,
                            ?SharedNetwork.ReceiveLease,
                            sharedReserveCallback,
                        ).bind(self),
                        .commit = callback_binding.Handler1(
                            Machine,
                            SharedNetwork.ReceiveLease,
                            void,
                            sharedCommitCallback,
                        ).bind(self),
                        .cancel = callback_binding.Handler1(
                            Machine,
                            SharedNetwork.ReceiveLease,
                            void,
                            sharedCancelCallback,
                        ).bind(self),
                        .reserve_batch = callback_binding.Handler2(
                            Machine,
                            usize,
                            []SharedNetwork.ReceiveLease,
                            usize,
                            sharedReserveBatchCallback,
                        ).bind(self),
                        .commit_batch = callback_binding.Handler1(
                            Machine,
                            []const SharedNetwork.ReceiveLease,
                            void,
                            sharedCommitBatchCallback,
                        ).bind(self),
                        .cancel_batch = callback_binding.Handler1(
                            Machine,
                            []const SharedNetwork.ReceiveLease,
                            void,
                            sharedCancelBatchCallback,
                        ).bind(self),
                    },
                ) catch |err| {
                    log.err("shared networking failed: {}. " ++
                        "Install the network helper or select user networking", .{err});
                    return error.Unexpected;
                };
            } else if (!self.config.isolate_host) {
                try self.initializeForwards();
                if (self.config.docker_socket_path) |path| {
                    self.nat.addUnixForward(path, 2375) catch |err| {
                        log.err("Docker socket forward {s} failed: {}", .{ path, err });
                        return error.Unexpected;
                    };
                }
                try self.nat.start();
            }
            self.net.?.setTxCallback(
                callback_binding.Handler1(Machine, []const u8, void, netTxCallback).bind(self),
            );
            log.debug("initialized virtio-net at slot {} (built-in NAT)", .{self.net_slot});
        }

        // Entropy device: always present, in the slot after everything else.
        self.rng_slot = 1 + self.config.blockDeviceCount() +
            (if (self.config.enable_gpu) @as(u8, 3) else 0) +
            @intFromBool(self.config.enable_net);
        self.rng = try virtio.Rng.init(self.alloc);
        self.registerVirtioMmioDevice(
            self.rng_slot,
            .{ .rng = self.rng.? },
            rngIrqCallback,
        );
        log.debug("initialized virtio-rng at slot {}", .{self.rng_slot});

        // 9p shared folder (slot after the rng) if configured.
        if (self.config.shared_dir) |dir| {
            self.p9_slot = self.rng_slot + 1;
            self.p9 = try virtio.P9.init(self.alloc, "host", dir, self.config.share_read_only);
            self.p9.?.server.access_enabled = !self.config.isolate_host;
            self.registerVirtioMmioDevice(
                self.p9_slot,
                .{ .p9 = self.p9.? },
                p9IrqCallback,
            );
            log.debug("initialized virtio-9p at slot {} sharing {s}", .{ self.p9_slot, dir });
        }

        // Memory balloon: always present, in the slot after the rng (and
        // after the 9p device when a shared folder is configured).
        self.balloon_slot = self.rng_slot + 1 + @intFromBool(self.config.shared_dir != null);
        self.balloon = try virtio.Balloon.init(self.alloc);
        self.registerVirtioMmioDevice(
            self.balloon_slot,
            .{ .balloon = self.balloon.? },
            balloonIrqCallback,
        );
        log.debug("initialized virtio-balloon at slot {}", .{self.balloon_slot});

        // Sound device (opt-in), in the slot after the balloon.
        if (self.config.enable_snd) {
            self.snd_slot = self.balloon_slot + 1;
            self.snd = try virtio.Snd.init(self.alloc);
            if (comptime builtin.os.tag == .macos) {
                if (CoreAudio.create(self.alloc)) |audio_dev| {
                    self.audio = audio_dev;
                    self.snd.?.setSink(audio_dev.playbackSink());
                } else |err| {
                    log.warn("CoreAudio playback unavailable, using silent sink: {}", .{err});
                }
            }
            self.registerVirtioMmioDevice(
                self.snd_slot,
                .{ .snd = self.snd.? },
                sndIrqCallback,
            );
            log.debug("initialized virtio-snd at slot {}", .{self.snd_slot});
        }

        // Virtio-fs (FUSE 7.x) shared folder, placed after balloon/snd so existing
        // virtio-mmio slot indices and snapshots remain unchanged.
        if (self.config.shared_dir) |dir| {
            self.fs_slot = self.balloon_slot + 1 + @intFromBool(self.config.enable_snd);
            self.fs = try virtio.Fs.init(self.alloc, "host", dir, self.config.share_read_only);
            self.fs.?.server.access_enabled = !self.config.isolate_host;
            self.registerVirtioMmioDevice(
                self.fs_slot,
                .{ .fs = self.fs.? },
                fsIrqCallback,
            );
            log.debug("initialized virtio-fs at slot {} sharing {s}", .{ self.fs_slot, dir });
        }

        // Initialize PCIe ECAM host bridge for UEFI boot
        if (self.config.isFirmwareBoot()) {
            try self.initEcam();
        }
    }

    fn guestMemory(self: *Machine) GuestMemory {
        if (self.ram) |ram| {
            return GuestMemory.bindSlice(MemoryLayout.RAM_BASE, ram);
        }
        return GuestMemory.bind(Machine, self, getGuestMemory);
    }

    fn registerVirtioMmioDevice(
        self: *Machine,
        slot: u8,
        device: VirtioMmioDevice,
        comptime irq_handler: fn (*Machine, bool) void,
    ) void {
        assert(slot < self.mmio_devices.len);
        assert(self.mmio_devices[slot] == null);
        device.setGuestMemory(self.guestMemory());
        device.setIrqCallback(
            callback_binding.Handler1(Machine, bool, void, irq_handler).bind(self),
        );
        self.mmio_devices[slot] = device;
    }

    fn initEcam(self: *Machine) !void {
        assert(self.config.isFirmwareBoot());
        assert(self.ecam_host == null);

        self.ecam_host = try pci.EcamHost.init(self.alloc, self.config.disk_path != null);
        log.debug("initialized PCIe ECAM at 0x{x}-0x{x}", .{
            MemoryLayout.ECAM_BASE,
            MemoryLayout.ECAM_BASE + MemoryLayout.ECAM_SIZE,
        });

        if (self.config.storage_nvme) {
            if (self.config.disk_path) |path| try self.initNvme(0, path, self.config.disk_read_only);
            if (!self.config.disk2_optical) {
                if (self.config.disk2_path) |path| try self.initNvme(1, path, self.config.disk2_read_only);
            }
        } else {
            if (self.block) |blk| try self.initPciBlock(blk);
            if (self.block2) |blk| try self.initPciBlock2(blk);
        }
        if (self.gpu) |gpu_dev| {
            if (!self.config.enable_ramfb) try self.initPciGpu(gpu_dev);
        }
        // BOBRVM_NO_PCI_INPUT=1 leaves input on virtio-mmio only (bisecting aid).
        if (self.config.enable_usb) try self.initUsb();
        const pci_input = !self.config.enable_usb and std.c.getenv("BOBRVM_NO_PCI_INPUT") == null;
        if (self.keyboard) |kbd| {
            if (pci_input) self.pci_keyboard = try self.createPciInput(kbd, PCI_SLOT_KEYBOARD, pciKeyboardNotify, pciKeyboardIrq);
        }
        if (self.mouse) |mouse| {
            // BOBRVM_NO_PCI_TABLET=1 keeps the absolute pointer off PCI (bisecting aid).
            if (pci_input and std.c.getenv("BOBRVM_NO_PCI_TABLET") == null) {
                self.pci_mouse = try self.createPciInput(mouse, PCI_SLOT_MOUSE, pciMouseNotify, pciMouseIrq);
            }
        }
        if (self.net) |net| {
            if (self.config.isFirmwareBoot() and self.pciNetEnabled()) self.pci_net = try self.createPciNet(net);
        }
        if (self.fs) |fs_dev| {
            self.pci_fs = try self.createPciFs(fs_dev);
        }
    }

    const PCI_SLOT_KEYBOARD: u5 = 3;
    const PCI_SLOT_MOUSE: u5 = 4;
    const PCI_SLOT_NET: u5 = 5;
    const PCI_SLOT_USB: u5 = 6;
    const PCI_SLOT_FS: u5 = 7;

    /// Firmware guests can use ACPI, which does not describe virtio-mmio
    /// devices. Expose the NIC on PCI regardless of the display backend.
    /// BOBRVM_NO_PCI_NET=1 disables it (bisecting aid).
    fn pciNetEnabled(self: *const Machine) bool {
        return self.config.isFirmwareBoot() and std.c.getenv("BOBRVM_NO_PCI_NET") == null;
    }

    /// Expose the virtio-net device on PCI as well; the PCI transport's
    /// queue setup is mirrored into the mmio transport on every kick, so the
    /// existing NAT/shared-network plumbing keeps driving the same device.
    fn createPciNet(self: *Machine, net: *virtio.Net) !*pci.VirtioPciDevice {
        assert(self.ecam_host != null);
        const device = try pci.VirtioPciDevice.init(
            self.alloc,
            1,
            net.transport.device_features,
            2,
            @sizeOf(virtio.net.Config),
        );
        errdefer device.deinit();
        device.bar0_addr = @truncate(
            MemoryLayout.PCI_MMIO_BASE + @as(u64, PCI_SLOT_NET) * pci.virtio_pci.BAR0_SIZE,
        );
        for (device.transport.queues) |*queue| {
            queue.size_max = virtio.Net.QUEUE_SIZE;
            queue.size = virtio.Net.QUEUE_SIZE;
        }
        device.transport.setDeviceConfig(std.mem.asBytes(&net.config));
        device.transport.setNotifyCallback(pciNetNotify, self);
        net.setIrqCallback(virtio.mmio.Irq.initRaw(pciNetIrq, self));
        // Class 02h/00h Ethernet controller.
        device.config[0x09] = 0x00;
        device.config[0x0A] = 0x00;
        device.config[0x0B] = 0x02;
        const ecam_device = pci.PciDevice{ .config = device.config, .present = true };
        try self.ecam_host.?.addDevice(PCI_SLOT_NET, 0, ecam_device);
        log.info("initialized virtio-pci-net at PCI 00:0{}.0, BAR0=0x{x}", .{ PCI_SLOT_NET, device.bar0_addr });
        return device;
    }

    fn pciNetNotify(queue_idx: u32, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        const device = self.pci_net orelse return;
        const net = self.net orelse return;
        if (queue_idx >= device.transport.queues.len or queue_idx >= net.transport.queues.len) return;
        net.transport.driver_features = device.transport.driver_features;
        const source = device.transport.queues[queue_idx];
        const target = &net.transport.queues[queue_idx];
        target.num = source.size;
        target.ready = source.enable;
        target.desc_addr = source.desc_addr;
        target.driver_addr = source.driver_addr;
        target.device_addr = source.device_addr;
        net.poll();
    }

    fn pciNetIrq(level: bool, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        if (self.pci_net) |device| {
            if (self.net) |net| {
                device.transport.isr_status.queue_interrupt = net.transport.interrupt_status.used_buffer;
                device.transport.isr_status.config_change = net.transport.interrupt_status.config_change;
            }
        }
        self.setPciIntx(PCI_SLOT_NET, level);
    }

    fn pciNetBarWrite(pci_net: *pci.VirtioPciDevice, net: *virtio.Net, offset: u32, size: u8, value: u32) void {
        pci_net.writeBar0(offset, size, value);
        // A device reset (status := 0) must also reset the mirrored device,
        // or ring indices left by the firmware's driver poison the OS's.
        if (pciDeviceResetWritten(offset, value)) net.reset();
    }

    fn pciNetBarRead(pci_net: *pci.VirtioPciDevice, net: *virtio.Net, offset: u32, size: u8) u32 {
        const value = pci_net.readBar0(offset, size);
        if (offset >= pci.virtio_pci.BAR_ISR_OFFSET and
            offset < pci.virtio_pci.BAR_ISR_OFFSET + pci.virtio_pci.BAR_ISR_SIZE)
        {
            net.transport.write(@backingInt(virtio.mmio.Reg.interrupt_ack), value);
        }
        return value;
    }

    /// Expose the virtio-fs device on PCI for UEFI/ACPI boots; the PCI
    /// transport's queue setup is mirrored into the embedded MMIO transport on
    /// every kick so both transports share the same FUSE 7.x server.
    fn createPciFs(self: *Machine, fs_dev: *virtio.Fs) !*pci.VirtioPciDevice {
        assert(self.ecam_host != null);
        const device = try pci.VirtioPciDevice.init(
            self.alloc,
            26,
            fs_dev.transport.device_features,
            2,
            @sizeOf(virtio.fs.Config),
        );
        errdefer device.deinit();
        device.bar0_addr = @truncate(
            MemoryLayout.PCI_MMIO_BASE + @as(u64, PCI_SLOT_FS) * pci.virtio_pci.BAR0_SIZE,
        );
        for (device.transport.queues) |*queue| {
            queue.size_max = virtio.fs.QUEUE_SIZE;
            queue.size = virtio.fs.QUEUE_SIZE;
        }
        device.transport.setDeviceConfig(std.mem.asBytes(&fs_dev.config));
        device.transport.setNotifyCallback(pciFsNotify, self);
        fs_dev.setIrqCallback(virtio.mmio.Irq.initRaw(pciFsIrq, self));
        // Class 01h/80h Mass storage controller (other).
        device.config[0x09] = 0x00;
        device.config[0x0A] = 0x80;
        device.config[0x0B] = 0x01;
        const ecam_device = pci.PciDevice{ .config = device.config, .present = true };
        try self.ecam_host.?.addDevice(PCI_SLOT_FS, 0, ecam_device);
        log.info("initialized virtio-pci-fs at PCI 00:0{}.0, BAR0=0x{x}", .{
            PCI_SLOT_FS,
            device.bar0_addr,
        });
        return device;
    }

    fn pciFsNotify(queue_idx: u32, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        const device = self.pci_fs orelse return;
        const fs_dev = self.fs orelse return;
        if (queue_idx >= device.transport.queues.len or queue_idx >= fs_dev.transport.queues.len) {
            return;
        }
        fs_dev.transport.driver_features = device.transport.driver_features;
        const source = device.transport.queues[queue_idx];
        const target = &fs_dev.transport.queues[queue_idx];
        target.num = source.size;
        target.ready = source.enable;
        target.desc_addr = source.desc_addr;
        target.driver_addr = source.driver_addr;
        target.device_addr = source.device_addr;
        fs_dev.processQueue(queue_idx);
    }

    fn pciFsIrq(level: bool, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        if (self.pci_fs) |device| {
            if (self.fs) |fs_dev| {
                device.transport.isr_status.queue_interrupt =
                    fs_dev.transport.interrupt_status.used_buffer;
                device.transport.isr_status.config_change =
                    fs_dev.transport.interrupt_status.config_change;
            }
        }
        self.setPciIntx(PCI_SLOT_FS, level);
    }

    fn pciFsBarWrite(
        pci_fs: *pci.VirtioPciDevice,
        fs_dev: *virtio.Fs,
        offset: u32,
        size: u8,
        value: u32,
    ) void {
        pci_fs.writeBar0(offset, size, value);
        if (pciDeviceResetWritten(offset, value)) fs_dev.reset();
    }

    fn pciFsBarRead(
        pci_fs: *pci.VirtioPciDevice,
        fs_dev: *virtio.Fs,
        offset: u32,
        size: u8,
    ) u32 {
        const value = pci_fs.readBar0(offset, size);
        if (offset >= pci.virtio_pci.BAR_ISR_OFFSET and
            offset < pci.virtio_pci.BAR_ISR_OFFSET + pci.virtio_pci.BAR_ISR_SIZE)
        {
            fs_dev.transport.write(@backingInt(virtio.mmio.Reg.interrupt_ack), value);
        }
        return value;
    }

    /// Drive a PCI INTx line shared by every slot with the same (slot % 4):
    /// the line stays asserted while any of them asserts it.
    fn setPciIntx(self: *Machine, slot: u5, level: bool) void {
        const line: u8 = slot % 4;
        const bit: u8 = @as(u8, 1) << @intCast(slot / 4);
        if (level) {
            self.pci_intx_asserted[line] |= bit;
        } else {
            self.pci_intx_asserted[line] &= ~bit;
        }
        if (self.gic_device) |gic_dev| {
            gic_dev.setSpiPending(80 + @as(u32, line), self.pci_intx_asserted[line] != 0);
        }
    }

    fn createPciInput(
        self: *Machine,
        input: *virtio.Input,
        slot: u5,
        notify: *const fn (u32, ?*anyopaque) void,
        irq: *const fn (bool, ?*anyopaque) void,
    ) !*pci.VirtioPciDevice {
        assert(self.ecam_host != null);
        const device = try pci.VirtioPciDevice.init(
            self.alloc,
            18,
            input.transport.device_features,
            2,
            @sizeOf(virtio.input.Config),
        );
        errdefer device.deinit();
        device.bar0_addr = @truncate(
            MemoryLayout.PCI_MMIO_BASE + @as(u64, slot) * pci.virtio_pci.BAR0_SIZE,
        );
        // The input device processes rings of at most its own queue size;
        // the driver negotiates against size_max.
        for (device.transport.queues) |*queue| {
            queue.size_max = virtio.Input.QUEUE_SIZE;
            queue.size = virtio.Input.QUEUE_SIZE;
        }
        device.transport.setDeviceConfig(std.mem.asBytes(&input.config));
        device.transport.setNotifyCallback(notify, self);
        input.transport.setIrqCallback(virtio.mmio.Irq.initRaw(irq, self));
        // Class 09h/80h "input device, other" as QEMU's virtio-input-pci.
        device.config[0x09] = 0x00;
        device.config[0x0A] = 0x80;
        device.config[0x0B] = 0x09;
        const ecam_device = pci.PciDevice{ .config = device.config, .present = true };
        try self.ecam_host.?.addDevice(slot, 0, ecam_device);
        log.info("initialized virtio-pci-input at PCI 00:0{}.0, BAR0=0x{x}", .{ slot, device.bar0_addr });
        return device;
    }

    /// Copy the PCI transport's queue setup into the input device's mmio
    /// transport and let it process the kick.
    fn syncPciInputQueue(self: *Machine, pci_input: ?*pci.VirtioPciDevice, input: ?*virtio.Input, queue_idx: u32) void {
        const device = pci_input orelse return;
        const dev = input orelse return;
        if (traceInput()) log.debug("input {s} notify queue {}", .{ dev.name, queue_idx });
        if (queue_idx >= device.transport.queues.len or queue_idx >= dev.transport.queues.len) return;
        dev.transport.driver_features = device.transport.driver_features;
        const source = device.transport.queues[queue_idx];
        const target = &dev.transport.queues[queue_idx];
        target.num = source.size;
        target.ready = source.enable;
        target.desc_addr = source.desc_addr;
        target.driver_addr = source.driver_addr;
        target.device_addr = source.device_addr;
        // The mirrored mmio transport never sees DRIVER_OK, so bypass its
        // notify gate and service both rings directly.
        dev.pollEvents();
        if (traceInput()) {
            const memory = self.guestMemory();
            const avail = virtio.ring.availIdxMemory(target.*, memory);
            log.debug("input {s} queue {} after kick: ready={} num={} driver=0x{x} avail_idx={?} status_last_avail={} event_last_avail={}", .{
                dev.name, queue_idx, target.ready, target.num, target.driver_addr, avail, dev.status_last_avail, dev.event_last_avail,
            });
        }
    }

    fn pciKeyboardNotify(queue_idx: u32, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        self.syncPciInputQueue(self.pci_keyboard, self.keyboard, queue_idx);
    }

    fn pciMouseNotify(queue_idx: u32, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        self.syncPciInputQueue(self.pci_mouse, self.mouse, queue_idx);
    }

    fn setPciInputIrq(self: *Machine, pci_input: ?*pci.VirtioPciDevice, input: ?*virtio.Input, slot: u5, level: bool) void {
        if (traceInput()) log.debug("input slot {} irq level={}", .{ slot, level });
        if (pci_input) |device| {
            if (input) |dev| {
                device.transport.isr_status.queue_interrupt = dev.transport.interrupt_status.used_buffer;
                device.transport.isr_status.config_change = dev.transport.interrupt_status.config_change;
            }
        }
        self.setPciIntx(slot, level);
    }

    fn pciKeyboardIrq(level: bool, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        self.setPciInputIrq(self.pci_keyboard, self.keyboard, PCI_SLOT_KEYBOARD, level);
    }

    fn pciMouseIrq(level: bool, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        self.setPciInputIrq(self.pci_mouse, self.mouse, PCI_SLOT_MOUSE, level);
    }

    /// BOBRVM_TRACE_INPUT=1: log the guest's virtio-pci input traffic.
    fn traceInput() bool {
        const state = trace_input.load(.acquire);
        if (state != 0) return state == 1;
        const on = std.c.getenv("BOBRVM_TRACE_INPUT") != null;
        trace_input.store(if (on) 1 else 2, .release);
        return on;
    }

    /// virtio-input publishes its configuration through select/subsel
    /// registers, so device-config accesses go through the input device.
    fn pciInputBarRead(pci_input: *pci.VirtioPciDevice, input: *virtio.Input, offset: u32, size: u8) u32 {
        if (offset >= pci.virtio_pci.BAR_DEVICE_CFG_OFFSET) {
            const rel = offset - pci.virtio_pci.BAR_DEVICE_CFG_OFFSET;
            _ = input.read(@intCast(@backingInt(virtio.mmio.Reg.config) + (rel & ~@as(u32, 3))));
            pci_input.transport.setDeviceConfig(std.mem.asBytes(&input.config));
        }
        const value = pci_input.readBar0(offset, size);
        if (offset >= pci.virtio_pci.BAR_ISR_OFFSET and
            offset < pci.virtio_pci.BAR_ISR_OFFSET + pci.virtio_pci.BAR_ISR_SIZE)
        {
            input.transport.write(@backingInt(virtio.mmio.Reg.interrupt_ack), value);
        }
        if (traceInput()) {
            log.debug("input {s} bar read off=0x{x} size={} -> 0x{x} (select={} subsel={} cfgsize={})", .{
                input.name, offset, size, value, input.config.select, input.config.subsel, input.config.size,
            });
        }
        return value;
    }

    fn pciInputBarWrite(pci_input: *pci.VirtioPciDevice, input: *virtio.Input, offset: u32, size: u8, value: u32) void {
        if (traceInput()) {
            log.debug("input {s} bar write off=0x{x} size={} value=0x{x}", .{ input.name, offset, size, value });
        }
        pci_input.writeBar0(offset, size, value);
        if (offset >= pci.virtio_pci.BAR_DEVICE_CFG_OFFSET) {
            const rel = offset - pci.virtio_pci.BAR_DEVICE_CFG_OFFSET;
            var index: u32 = 0;
            while (index < size and rel + index < 2) : (index += 1) {
                const byte: u8 = @truncate(value >> @intCast(index * 8));
                input.write(@intCast(@backingInt(virtio.mmio.Reg.config) + rel + index), byte);
            }
        }
    }

    fn initUsb(self: *Machine) !void {
        const usb = @import("../usb/device.zig");
        var devices: [pci.Xhci.ports_max]?usb.Device = .{
            .{ .keyboard = .{ .implementation = .{} } },
            .{ .tablet = .{ .implementation = .{} } },
            null,
            null,
            null,
        };
        var handed_off = false;
        errdefer if (!handed_off) {
            for (&devices) |*entry| if (entry.*) |*attached| attached.deinit();
        };
        if (self.config.disk2_optical) {
            if (self.config.disk2_path) |path| devices[2] = .{ .optical = .{
                .implementation = .{
                    .media = try usb.Optical.Media.init(path),
                    .serial = "B0B200000001",
                },
            } };
        }
        if (self.config.disk3_optical_path) |path| {
            devices[3] = .{ .optical = .{
                .implementation = .{
                    .media = try usb.Optical.Media.init(path),
                    .serial = "B0B200000002",
                },
            } };
        }
        if (self.config.disk4_optical_path) |path| {
            devices[4] = .{ .optical = .{
                .implementation = .{
                    .media = try usb.Optical.Media.init(path),
                    .serial = "B0B200000003",
                },
            } };
        }
        const device = try pci.Xhci.init(self.alloc, self.guestMemory(), devices);
        handed_off = true;
        errdefer device.deinit();
        device.irq = .{ .function = usbIrq, .userdata = self };
        try self.ecam_host.?.addDevice(PCI_SLOT_USB, 0, .{ .config = device.config, .present = true });
        self.xhci = device;
    }

    fn usbIrq(level: bool, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        self.setPciIntx(PCI_SLOT_USB, level);
    }

    fn initNvme(self: *Machine, slot: u5, path: []const u8, read_only: bool) !void {
        assert(self.ecam_host != null);
        assert(slot < self.nvme.len);
        assert(self.nvme[slot] == null);
        const serial = if (slot == 0) "BOBRVM000001" else "BOBRVM000002";
        const device = try pci.Nvme.init(self.alloc, path, read_only, serial);
        errdefer device.deinit();
        device.setGuestMemory(self.guestMemory());
        device.setAsyncCompletion(
            callback_binding.Handler0(Machine, void, nvmeCompletionCallback).bind(self),
        );
        device.setIrqCallback(.{
            .function = if (slot == 0) nvme0Irq else nvme1Irq,
            .userdata = self,
        });
        const ecam_device = pci.PciDevice{ .config = device.config, .present = true };
        try self.ecam_host.?.addDevice(slot, 0, ecam_device);
        self.nvme[slot] = device;
        log.info("initialized NVMe controller at PCI 00:0{}.0: {s}", .{ slot, path });
    }

    fn nvme0Irq(level: bool, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        self.setPciIntx(0, level);
    }

    fn nvme1Irq(level: bool, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        self.setPciIntx(1, level);
    }

    fn initPciBlock(self: *Machine, blk: *virtio.Block) !void {
        assert(self.ecam_host != null);
        assert(self.pci_block == null);
        self.pci_block = try self.createPciBlock(blk, 0, pciBlockNotify, pciBlockBackendIrq);
    }

    fn initPciBlock2(self: *Machine, blk: *virtio.Block) !void {
        assert(self.ecam_host != null);
        assert(self.pci_block2 == null);

        self.pci_block2 = try self.createPciBlock(blk, 1, pciBlock2Notify, pciBlock2BackendIrq);
    }

    fn createPciBlock(
        self: *Machine,
        blk: *virtio.Block,
        slot: u5,
        notify: *const fn (u32, ?*anyopaque) void,
        irq: *const fn (bool, ?*anyopaque) void,
    ) !*pci.VirtioPciDevice {
        assert(self.ecam_host != null);
        assert(slot < 2);
        const blk_features = virtio.blk.Features.SIZE_MAX |
            virtio.blk.Features.SEG_MAX |
            virtio.blk.Features.BLK_SIZE |
            virtio.blk.Features.FLUSH;
        const device = try pci.VirtioPciDevice.init(
            self.alloc,
            2,
            blk_features,
            1,
            @sizeOf(virtio.blk.Config),
        );
        errdefer device.deinit();
        const bar0_addr: u32 = @truncate(
            MemoryLayout.PCI_MMIO_BASE + @as(u64, slot) * pci.virtio_pci.BAR0_SIZE,
        );
        device.bar0_addr = bar0_addr;
        device.transport.setDeviceConfig(std.mem.asBytes(&blk.config));
        device.transport.setNotifyCallback(notify, self);
        blk.transport.setIrqCallback(virtio.mmio.Irq.initRaw(irq, self));

        const ecam_device = pci.PciDevice{ .config = device.config, .present = true };
        try self.ecam_host.?.addDevice(slot, 0, ecam_device);
        log.info("initialized virtio-pci-blk at PCI 00:0{}.0, BAR0=0x{x}", .{ slot, bar0_addr });
        return device;
    }

    fn initPciGpu(self: *Machine, gpu_dev: *virtio.Gpu) !void {
        assert(self.ecam_host != null);
        assert(self.pci_gpu == null);

        self.pci_gpu = try pci.VirtioPciDevice.init(
            self.alloc,
            16,
            gpu_dev.transport.device_features,
            2,
            @sizeOf(virtio.gpu.Config),
        );
        const bar0_addr: u32 = @truncate(
            MemoryLayout.PCI_MMIO_BASE + 2 * pci.virtio_pci.BAR0_SIZE,
        );
        self.pci_gpu.?.bar0_addr = bar0_addr;
        self.pci_gpu.?.transport.setDeviceConfig(std.mem.asBytes(&gpu_dev.config));
        self.pci_gpu.?.transport.setNotifyCallback(pciGpuNotify, self);
        if (gpu_dev.host_visible_size > 0) {
            // Expose VIRTIO_GPU_SHM_ID_HOST_VISIBLE (1) over PCI BAR4/BAR5 so
            // UEFI guests discover VIRTGPU_PARAM_HOST_VISIBLE for Venus.
            self.pci_gpu.?.setShmRegion(1, gpu_dev.host_visible_size, gpu_dev.host_visible_base);
            self.pci_gpu.?.setBar4Callback(pciGpuShmBarAssigned, self);
        }
        gpu_dev.transport.setIrqCallback(
            virtio.mmio.Irq.initRaw(pciGpuBackendIrq, self),
        );

        const ecam_dev = pci.PciDevice{ .config = self.pci_gpu.?.config, .present = true };
        try self.ecam_host.?.addDevice(2, 0, ecam_dev);
        log.info("initialized virtio-pci-gpu at PCI 00:02.0, BAR0=0x{x} SHM=0x{x} ({}MB)", .{
            bar0_addr,
            self.pci_gpu.?.getBar4Addr(),
            gpu_dev.host_visible_size / (1024 * 1024),
        });
    }

    fn pciGpuShmBarAssigned(addr: u64, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        if (addr == 0) return;
        if (self.gpu) |gpu_dev| {
            gpu_dev.updateHostVisibleBase(addr);
        }
    }

    fn pciBlockNotify(queue_idx: u32, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        syncPciBlockQueue(self.pci_block, self.block, queue_idx);
    }

    fn pciBlockBackendIrq(level: bool, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        self.setPciBlockIrq(self.pci_block, self.block, 0, level);
    }

    fn pciBlock2Notify(queue_idx: u32, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        syncPciBlockQueue(self.pci_block2, self.block2, queue_idx);
    }

    fn pciBlock2BackendIrq(level: bool, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        self.setPciBlockIrq(self.pci_block2, self.block2, 1, level);
    }

    fn syncPciBlockQueue(
        pci_block: ?*pci.VirtioPciDevice,
        block: ?*virtio.Block,
        queue_idx: u32,
    ) void {
        if (queue_idx != 0) return;
        const device = pci_block orelse return;
        const blk = block orelse return;
        assert(device.transport.queues.len == 1);
        assert(blk.transport.queues.len == 1);
        blk.transport.driver_features = device.transport.driver_features;
        const source = device.transport.queues[queue_idx];
        const target = &blk.transport.queues[queue_idx];
        target.num = source.size;
        target.ready = source.enable;
        target.desc_addr = source.desc_addr;
        target.driver_addr = source.driver_addr;
        target.device_addr = source.device_addr;
        blk.pollRequests();
        assert(target.num == source.size);
    }

    fn setPciBlockIrq(
        self: *Machine,
        pci_block: ?*pci.VirtioPciDevice,
        block: ?*virtio.Block,
        slot: u5,
        level: bool,
    ) void {
        assert(slot < 2);
        if (pci_block) |device| {
            if (block) |blk| {
                device.transport.isr_status.queue_interrupt =
                    blk.transport.interrupt_status.used_buffer;
                device.transport.isr_status.config_change =
                    blk.transport.interrupt_status.config_change;
            }
        }
        self.setPciIntx(slot, level);
    }

    fn pciGpuNotify(queue_idx: u32, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        const gpu_dev = self.gpu orelse return;
        const pci_gpu = self.pci_gpu orelse return;
        if (queue_idx >= pci_gpu.transport.queues.len) return;
        if (queue_idx >= gpu_dev.transport.queues.len) return;

        gpu_dev.transport.driver_features = pci_gpu.transport.driver_features;
        const source = pci_gpu.transport.queues[queue_idx];
        const target = &gpu_dev.transport.queues[queue_idx];
        target.num = source.size;
        target.ready = source.enable;
        target.desc_addr = source.desc_addr;
        target.driver_addr = source.driver_addr;
        target.device_addr = source.device_addr;
        gpu_dev.poll();
    }

    fn pciGpuBackendIrq(level: bool, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        if (self.pci_gpu) |pci_gpu| {
            if (self.gpu) |gpu_dev| {
                pci_gpu.transport.isr_status.queue_interrupt =
                    gpu_dev.transport.interrupt_status.used_buffer;
                pci_gpu.transport.isr_status.config_change =
                    gpu_dev.transport.interrupt_status.config_change;
            }
        }
        if (self.gic_device) |gic_dev| {
            gic_dev.setSpiPending(82, level);
        }
    }

    fn pciGpuBarRead(
        self: *Machine,
        pci_gpu: *pci.VirtioPciDevice,
        offset: u32,
        size: u8,
    ) u32 {
        assert(self.gpu != null);
        assert(offset < pci.virtio_pci.BAR0_SIZE);
        const gpu_dev = self.gpu.?;

        if (offset >= pci.virtio_pci.BAR_DEVICE_CFG_OFFSET) {
            pci_gpu.transport.setDeviceConfig(std.mem.asBytes(&gpu_dev.config));
        }
        const value = pci_gpu.readBar0(offset, size);
        if (offset >= pci.virtio_pci.BAR_ISR_OFFSET and
            offset < pci.virtio_pci.BAR_ISR_OFFSET + pci.virtio_pci.BAR_ISR_SIZE)
        {
            gpu_dev.transport.write(@backingInt(virtio.mmio.Reg.interrupt_ack), value);
        }
        return value;
    }

    fn pciGpuBarWrite(
        self: *Machine,
        pci_gpu: *pci.VirtioPciDevice,
        offset: u32,
        size: u8,
        value: u32,
    ) void {
        assert(self.gpu != null);
        assert(offset < pci.virtio_pci.BAR0_SIZE);
        const gpu_dev = self.gpu.?;

        if (offset >= pci.virtio_pci.BAR_DEVICE_CFG_OFFSET) {
            pci_gpu.transport.setDeviceConfig(std.mem.asBytes(&gpu_dev.config));
        }
        pci_gpu.writeBar0(offset, size, value);
        if (pciDeviceResetWritten(offset, value)) gpu_dev.reset();
        if (offset >= pci.virtio_pci.BAR_DEVICE_CFG_OFFSET) {
            const config_size = @sizeOf(virtio.gpu.Config);
            @memcpy(
                std.mem.asBytes(&gpu_dev.config),
                pci_gpu.transport.device_config[0..config_size],
            );
        }
    }

    fn pciBlockBarRead(
        self: *Machine,
        pci_block: *pci.VirtioPciDevice,
        block: *virtio.Block,
        offset: u32,
        size: u8,
    ) u32 {
        assert(self.hv_vm != null);
        assert(block.transport.device_id == 2);
        assert(offset < pci.virtio_pci.BAR0_SIZE);
        const value = pci_block.readBar0(offset, size);
        if (offset >= pci.virtio_pci.BAR_ISR_OFFSET and
            offset < pci.virtio_pci.BAR_ISR_OFFSET + pci.virtio_pci.BAR_ISR_SIZE)
        {
            block.transport.write(@backingInt(virtio.mmio.Reg.interrupt_ack), value);
        }
        return value;
    }

    fn pciBlockBarWrite(
        device: *pci.VirtioPciDevice,
        block: *virtio.Block,
        offset: u32,
        size: u8,
        value: u32,
    ) void {
        device.writeBar0(offset, size, value);
        // Firmware and the OS own different rings; reset the backend cursor too.
        if (pciDeviceResetWritten(offset, value)) block.reset();
    }

    fn pciDeviceResetWritten(offset: u32, value: u32) bool {
        const status_offset = pci.virtio_pci.BAR_COMMON_CFG_OFFSET +
            @backingInt(pci.virtio_pci.CommonCfgReg.device_status);
        return offset == status_offset and (value & 0xFF) == 0;
    }

    const PciFunction = pci.Function(VirtioFunction);

    /// Couples a virtio PCI transport to its backend's reset/config/IRQ behavior.
    const VirtioFunction = struct {
        machine: *Machine,
        device: *pci.VirtioPciDevice,
        slot: u5,

        pub fn readConfig(self: @This(), offset: u12, size: u8) u64 {
            return self.device.readConfig(offset, size);
        }

        pub fn writeConfig(self: @This(), offset: u12, size: u8, value: u64) void {
            self.device.writeConfig(offset, size, value);
        }

        pub fn configBytes(self: @This()) *const [pci.ecam.CONFIG_SPACE_SIZE]u8 {
            return &self.device.config;
        }

        pub fn barOffset(self: @This(), address: u64) ?u32 {
            const base: u64 = self.device.getBar0Addr();
            if (base == 0 or address < base or
                address - base >= pci.virtio_pci.BAR0_SIZE) return null;
            return @intCast(address - base);
        }

        pub fn readBar(self: @This(), offset: u32, size: u8) u64 {
            const m = self.machine;
            return switch (self.slot) {
                0 => m.pciBlockBarRead(self.device, m.block.?, offset, size),
                1 => m.pciBlockBarRead(self.device, m.block2.?, offset, size),
                2 => m.pciGpuBarRead(self.device, offset, size),
                PCI_SLOT_KEYBOARD => pciInputBarRead(self.device, m.keyboard.?, offset, size),
                PCI_SLOT_MOUSE => pciInputBarRead(self.device, m.mouse.?, offset, size),
                PCI_SLOT_NET => pciNetBarRead(self.device, m.net.?, offset, size),
                PCI_SLOT_FS => pciFsBarRead(self.device, m.fs.?, offset, size),
                else => unreachable,
            };
        }

        pub fn writeBar(self: @This(), offset: u32, size: u8, value: u64) void {
            const m = self.machine;
            const low: u32 = @truncate(value);
            switch (self.slot) {
                0 => pciBlockBarWrite(self.device, m.block.?, offset, size, low),
                1 => pciBlockBarWrite(self.device, m.block2.?, offset, size, low),
                2 => m.pciGpuBarWrite(self.device, offset, size, low),
                PCI_SLOT_KEYBOARD => pciInputBarWrite(self.device, m.keyboard.?, offset, size, low),
                PCI_SLOT_MOUSE => pciInputBarWrite(self.device, m.mouse.?, offset, size, low),
                PCI_SLOT_NET => pciNetBarWrite(self.device, m.net.?, offset, size, low),
                PCI_SLOT_FS => pciFsBarWrite(self.device, m.fs.?, offset, size, low),
                else => unreachable,
            }
        }
    };

    fn pciBarReadAt(self: *Machine, addr: u64, size: u8) ?u64 {
        for (0..PCI_SLOT_FS + 1) |slot| {
            const device = self.pciFunctionAt(@intCast(slot)) orelse continue;
            const offset = device.barOffset(addr) orelse continue;
            return device.readBar(offset, size);
        }
        return null;
    }

    fn pciBarWriteAt(self: *Machine, addr: u64, size: u8, value: u64) bool {
        for (0..PCI_SLOT_FS + 1) |slot| {
            const device = self.pciFunctionAt(@intCast(slot)) orelse continue;
            const offset = device.barOffset(addr) orelse continue;
            device.writeBar(offset, size, value);
            return true;
        }
        return false;
    }

    fn ecamMmioRead(ctx: *anyopaque, offset: u64, size: u8) u64 {
        const self: *Machine = @ptrCast(@alignCast(ctx));
        const addr = MemoryLayout.ECAM_BASE + offset;
        const ecam_addr = pci.EcamAddr.decode(addr);

        // PCI config space only supports 1/2/4 byte accesses
        // For 8-byte reads, do two 4-byte reads (if within bounds)
        if (size == 8) {
            const reg_offset: u16 = ecam_addr.reg;
            var result: u64 = 0xFFFFFFFF_FFFFFFFF;
            if (reg_offset + 4 <= 4096) {
                result = (result & 0xFFFFFFFF_00000000) | ecamMmioRead(ctx, offset, 4);
            }
            if (reg_offset + 8 <= 4096 and offset + 4 < MemoryLayout.ECAM_SIZE) {
                result = (result & 0x00000000_FFFFFFFF) | (ecamMmioRead(ctx, offset + 4, 4) << 32);
            }
            return result;
        }

        if (ecam_addr.bus == 0 and ecam_addr.function == 0) {
            if (self.pciFunctionAt(ecam_addr.device)) |device|
                return device.readConfig(ecam_addr.reg, size);
        }

        if (self.ecam_host) |ecam| {
            return ecam.read(addr, size);
        }

        return 0xFFFFFFFF;
    }

    fn ecamMmioWrite(ctx: *anyopaque, offset: u64, size: u8, value: u64) void {
        const self: *Machine = @ptrCast(@alignCast(ctx));
        const addr = MemoryLayout.ECAM_BASE + offset;
        const ecam_addr = pci.EcamAddr.decode(addr);

        // PCI config space only supports 1/2/4 byte accesses
        // For 8-byte writes, do two 4-byte writes (if within bounds)
        if (size == 8) {
            // Check if second half would be out of bounds for this function's config space
            const reg_offset: u16 = ecam_addr.reg;
            if (reg_offset + 4 <= 4096) {
                ecamMmioWrite(ctx, offset, 4, value & 0xFFFFFFFF);
            }
            if (reg_offset + 8 <= 4096 and offset + 4 < MemoryLayout.ECAM_SIZE) {
                ecamMmioWrite(ctx, offset + 4, 4, value >> 32);
            }
            return;
        }

        if (ecam_addr.bus == 0 and ecam_addr.function == 0) {
            if (self.pciFunctionAt(ecam_addr.device)) |device| {
                device.writeConfig(ecam_addr.reg, size, value);
                if (self.ecam_host) |ecam| {
                    const start: usize = @as(usize, ecam_addr.reg) & ~@as(usize, 3);
                    const write_end = @min(
                        @as(usize, ecam_addr.reg) + size,
                        pci.ecam.CONFIG_SPACE_SIZE,
                    );
                    var end = std.mem.alignForward(usize, write_end, 4);
                    if (ecam_addr.reg < 0x14 and write_end > 0x10) {
                        end = @max(end, 0x14);
                    }
                    if (ecam_addr.reg < 0x28 and write_end > 0x20) {
                        end = @max(end, 0x28);
                    }
                    const cfg = device.configBytes();
                    ecam.updateConfigRange(
                        ecam_addr.device,
                        0,
                        @intCast(start),
                        cfg[start..end],
                    );
                }
                return;
            }
        }

        if (self.ecam_host) |ecam| {
            ecam.write(addr, size, value);
        }
    }

    fn pciFunctionAt(self: *Machine, slot: u5) ?PciFunction {
        if (slot < self.nvme.len) {
            if (self.nvme[slot]) |device| return .{ .nvme = device };
        }
        if (slot == PCI_SLOT_USB) {
            if (self.xhci) |device| return .{ .xhci = device };
        }
        const device = switch (slot) {
            0 => self.pci_block,
            1 => self.pci_block2,
            2 => self.pci_gpu,
            PCI_SLOT_KEYBOARD => self.pci_keyboard,
            PCI_SLOT_MOUSE => self.pci_mouse,
            PCI_SLOT_NET => self.pci_net,
            PCI_SLOT_FS => self.pci_fs,
            else => null,
        } orelse return null;
        return .{ .virtio = .{ .machine = self, .device = device, .slot = slot } };
    }

    fn pciBarMmioRead(ctx: *anyopaque, offset: u64, size: u8) u64 {
        const self: *Machine = @ptrCast(@alignCast(ctx));
        return self.pciBarReadAt(MemoryLayout.PCI_MMIO_BASE + offset, size) orelse 0xFFFFFFFF;
    }

    fn pciBarMmioWrite(ctx: *anyopaque, offset: u64, size: u8, value: u64) void {
        const self: *Machine = @ptrCast(@alignCast(ctx));
        _ = self.pciBarWriteAt(MemoryLayout.PCI_MMIO_BASE + offset, size, value);
    }

    /// Set up initial state for a single vCPU.
    /// Only vCPU 0 gets the boot configuration; others wait for IPI.
    fn setupVcpuState(self: *Machine, vcpu: *hypervisor.Vcpu, id: u32) !void {
        try setupVcpuFeatures(vcpu);
        try setupVcpuIdentity(vcpu, @intCast(id));

        // Set up SP_EL0 and SP_EL1 to valid addresses (per-vCPU)
        const stack_base = MemoryLayout.RAM_BASE + 0x10000 + @as(u64, id) * 0x20000;
        try vcpu.setSysReg(.sp_el0, stack_base);
        try vcpu.setSysReg(.sp_el1, stack_base + 0x10000);

        // VBAR_EL1 - Vector Base Address
        try vcpu.setSysReg(.vbar_el1, MemoryLayout.RAM_BASE);

        // Set up SCTLR_EL1 (MMU off, caches off)
        try vcpu.setSysReg(.sctlr_el1, 0);

        // Start in EL1h so firmware and Linux use the initialized SP_EL1.
        try vcpu.setReg(.cpsr, 0x3c5);

        if (id == 0) {
            // Primary vCPU boot configuration
            const boot_pc = if (self.config.isFirmwareBoot())
                MemoryLayout.PFLASH_CODE_BASE // UEFI firmware entry
            else
                MemoryLayout.KERNEL_BASE; // Direct kernel boot

            try vcpu.setPC(boot_pc);

            // x0 = DTB address (used by both firmware and kernel)
            try vcpu.setReg(.x0, self.dtbGuestAddress());

            // x1, x2, x3 = 0 (reserved)
            try vcpu.setReg(.x1, 0);
            try vcpu.setReg(.x2, 0);
            try vcpu.setReg(.x3, 0);

            if (self.config.isFirmwareBoot()) {
                log.debug("vCPU 0: firmware boot PC=0x{x}", .{boot_pc});
            } else {
                log.debug("vCPU 0: direct boot PC=0x{x}", .{boot_pc});
            }
        } else {
            // Secondary vCPUs: start halted, waiting for PSCI CPU_ON
            // Write a WFI loop at a per-vCPU location in RAM
            const wfi_offset = 0x1000 * @as(u64, id);
            const wfi_addr = MemoryLayout.RAM_BASE + wfi_offset;

            // Write WFI loop: wfi; b -4 (loop back to wfi)
            // WFI = 0xD503207F, B #-4 = 0x17FFFFFF
            const ram = self.ram.?;
            const wfi_code = [_]u8{
                0x7F, 0x20, 0x03, 0xD5, // wfi
                0xFF, 0xFF, 0xFF, 0x17, // b #-4
            };
            @memcpy(ram[wfi_offset..][0..wfi_code.len], &wfi_code);

            try vcpu.setPC(wfi_addr);
            try vcpu.setReg(.x0, 0);

            log.debug("vCPU {}: secondary state at 0x{x} (waiting for PSCI CPU_ON)", .{ id, wfi_addr });
        }
    }

    /// Match DTB, ACPI and GICR_TYPER regardless of host vCPU creation order.
    fn setupVcpuIdentity(
        vcpu: *hypervisor.Vcpu,
        cpu_id: u8,
    ) (hypervisor.Vcpu.Error || error{InvalidVcpuIdentity})!void {
        try vcpu.setSysReg(.mpidr_el1, (@as(u64, 1) << 31) | cpu_id);
        const affinity_mask: u64 = 0xFF00FFFFFF;
        if ((try vcpu.getSysReg(.mpidr_el1)) & affinity_mask != cpu_id)
            return error.InvalidVcpuIdentity;
    }

    fn setupVcpuFeatures(vcpu: *hypervisor.Vcpu) !void {
        // Apple CPUs do not expose a host GIC, but every guest vCPU uses
        // bobrvm's emulated GICv3 system-register interface.
        const pfr0 = try vcpu.getSysReg(.id_aa64pfr0_el1);
        try vcpu.setSysReg(.id_aa64pfr0_el1, withGicSystemRegisters(pfr0));
        try vcpu.setSysReg(.cpacr_el1, 3 << 20);
    }

    fn getGuestMemory(self: *Machine, addr: u64, len: usize) ?[]u8 {
        const ram = self.ram orelse return null;

        // Check if address is within RAM region
        if (addr < MemoryLayout.RAM_BASE) return null;
        const ram_offset = addr - MemoryLayout.RAM_BASE;
        if (ram_offset > ram.len or len > ram.len - ram_offset) {
            log.warn("get_mem: OOB addr=0x{x} len={} ram_len=0x{x}", .{ addr, len, ram.len });
            return null;
        }

        return ram[ram_offset..][0..len];
    }

    fn consoleIrqCallback(self: *Machine, level: bool) void {
        // DTB declares virtio slot 0 as GIC_SPI 32 → intid 32 + 32 = 64.
        if (self.gic_device) |gic_dev| {
            gic_dev.setSpiPending(64, level);
        }
    }

    fn blkCompletionCallback(self: *Machine) void {
        self.signalHostPoll(HostPoll.blk);
    }

    fn nvmeCompletionCallback(self: *Machine) void {
        self.signalHostPoll(HostPoll.nvme);
    }

    fn blk1IrqCallback(self: *Machine, level: bool) void {
        // DTB declares virtio slot 1 as GIC_SPI 33 → intid 32 + 33 = 65.
        if (self.gic_device) |gic_dev| {
            gic_dev.setSpiPending(65, level);
        }
    }

    fn blk2IrqCallback(self: *Machine, level: bool) void {
        // DTB declares virtio slot 2 as GIC_SPI 34 → intid 32 + 34 = 66.
        if (self.gic_device) |gic_dev| {
            gic_dev.setSpiPending(66, level);
        }
    }

    fn gpuIrqCallback(self: *Machine, level: bool) void {
        // Virtio slot N is GIC_SPI 32+N → intid 64 + N.
        if (self.gic_device) |gic_dev| {
            gic_dev.setSpiPending(64 + @as(u32, self.gpu_slot), level);
        }
    }

    fn gpuFenceWakeCallback(userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        self.signalHostPoll(HostPoll.gpu);
    }

    /// Map host blob memory into the guest host-visible window (Venus). Returns
    /// false on any alignment/HVF error so the guest gets a clean map failure.
    fn hostVisibleMapFn(userdata: ?*anyopaque, host_ptr: [*]u8, guest_pa: u64, size: usize) bool {
        const vm: *hypervisor.VM = @ptrCast(@alignCast(userdata orelse return false));
        const PS: usize = 0x4000; // Apple Silicon host page (16 KiB); hv_vm_map needs this alignment.
        if (@intFromPtr(host_ptr) % PS != 0 or guest_pa % PS != 0 or size % PS != 0) {
            log.warn("host-visible map unaligned: ptr=0x{x} pa=0x{x} size=0x{x}", .{ @intFromPtr(host_ptr), guest_pa, size });
            return false;
        }
        const aligned: []align(4096) u8 = @alignCast(host_ptr[0..size]);
        vm.mapExisting(aligned, guest_pa, .{ .read = true, .write = true }) catch |e| {
            log.warn("host-visible hv_vm_map failed (pa=0x{x} size=0x{x}): {}", .{ guest_pa, size, e });
            return false;
        };
        return true;
    }

    fn hostVisibleUnmapFn(userdata: ?*anyopaque, guest_pa: u64, size: usize) void {
        const vm: *hypervisor.VM = @ptrCast(@alignCast(userdata orelse return));
        vm.unmap(guest_pa, size) catch {};
    }

    fn rngIrqCallback(self: *Machine, level: bool) void {
        if (self.gic_device) |gic_dev| {
            gic_dev.setSpiPending(64 + @as(u32, self.rng_slot), level);
        }
    }

    fn p9IrqCallback(self: *Machine, level: bool) void {
        if (self.gic_device) |gic_dev| {
            gic_dev.setSpiPending(64 + @as(u32, self.p9_slot), level);
        }
    }

    fn fsIrqCallback(self: *Machine, level: bool) void {
        if (self.gic_device) |gic_dev| {
            gic_dev.setSpiPending(64 + @as(u32, self.fs_slot), level);
        }
    }

    fn balloonIrqCallback(self: *Machine, level: bool) void {
        if (self.gic_device) |gic_dev| {
            gic_dev.setSpiPending(64 + @as(u32, self.balloon_slot), level);
        }
    }

    fn sndIrqCallback(self: *Machine, level: bool) void {
        if (self.gic_device) |gic_dev| {
            gic_dev.setSpiPending(64 + @as(u32, self.snd_slot), level);
        }
    }

    fn keyboardIrqCallback(self: *Machine, level: bool) void {
        if (self.gic_device) |gic_dev| {
            gic_dev.setSpiPending(64 + @as(u32, self.keyboard_slot), level);
        }
    }

    fn mouseIrqCallback(self: *Machine, level: bool) void {
        if (self.gic_device) |gic_dev| {
            gic_dev.setSpiPending(64 + @as(u32, self.mouse_slot), level);
        }
    }

    fn netIrqCallback(self: *Machine, level: bool) void {
        if (self.gic_device) |gic_dev| {
            gic_dev.setSpiPending(64 + @as(u32, self.net_slot), level);
        }
    }

    /// Guest → host frame: hand to the selected backend (vCPU thread,
    /// machine lock held).
    fn netTxCallback(self: *Machine, frame: []const u8) void {
        if (self.config.isolate_host) return;
        if (self.shared_network) |shared| shared.send(frame) else self.nat.handleFrame(frame);
    }

    /// NAT responder → guest frame.
    fn natReplyCallback(self: *Machine, frame: []const u8) void {
        if (self.net) |net| {
            net.queueRxFrame(frame);
            self.signalHostPoll(HostPoll.net);
        }
    }

    fn sharedReserveCallback(self: *Machine, length: usize) ?SharedNetwork.ReceiveLease {
        const reservation = (self.net orelse return null).reserveRxFrame(length) orelse return null;
        return .{ .frame = reservation.bytes, .token = reservation.storage_index };
    }

    fn sharedCommitCallback(self: *Machine, lease: SharedNetwork.ReceiveLease) void {
        self.net.?.commitRxFrame(.{ .bytes = lease.frame, .storage_index = @intCast(lease.token) });
        self.signalHostPoll(HostPoll.net);
    }

    fn sharedCancelCallback(self: *Machine, lease: SharedNetwork.ReceiveLease) void {
        self.net.?.cancelRxFrame(.{ .bytes = lease.frame, .storage_index = @intCast(lease.token) });
    }

    fn sharedReserveBatchCallback(
        self: *Machine,
        length: usize,
        out: []SharedNetwork.ReceiveLease,
    ) usize {
        const net = self.net orelse return 0;
        var raw: [SharedNetwork.rx_batch_max]virtio.net.RxReservation = undefined;
        const limit = @min(out.len, raw.len);
        const count = net.reserveRxBatch(length, raw[0..limit]);
        for (raw[0..count], out[0..count]) |res, *dst| {
            dst.* = .{ .frame = res.bytes, .token = res.storage_index };
        }
        return count;
    }

    fn sharedCommitBatchCallback(self: *Machine, leases: []const SharedNetwork.ReceiveLease) void {
        const net = self.net orelse return;
        var raw: [SharedNetwork.rx_batch_max]virtio.net.RxReservation = undefined;
        var offset: usize = 0;
        while (offset < leases.len) {
            const chunk = @min(leases.len - offset, raw.len);
            for (leases[offset..][0..chunk], raw[0..chunk]) |lease, *dst| {
                dst.* = .{ .bytes = lease.frame, .storage_index = @intCast(lease.token) };
            }
            _ = net.commitRxBatch(raw[0..chunk]);
            offset += chunk;
        }
        if (leases.len > 0) self.signalHostPoll(HostPoll.net);
    }

    fn sharedCancelBatchCallback(self: *Machine, leases: []const SharedNetwork.ReceiveLease) void {
        const net = self.net orelse return;
        var raw: [SharedNetwork.rx_batch_max]virtio.net.RxReservation = undefined;
        var offset: usize = 0;
        while (offset < leases.len) {
            const chunk = @min(leases.len - offset, raw.len);
            for (leases[offset..][0..chunk], raw[0..chunk]) |lease, *dst| {
                dst.* = .{ .bytes = lease.frame, .storage_index = @intCast(lease.token) };
            }
            net.cancelRxBatch(raw[0..chunk]);
            offset += chunk;
        }
    }

    fn natReplyReserveCallback(self: *Machine, frame_len: usize) ?mininat.ReplyLease {
        assert(frame_len > 0);
        assert(frame_len <= virtio.Net.MAX_FRAME);
        const net = self.net orelse return null;
        const reservation = net.reserveRxFrame(frame_len) orelse return null;
        return .{
            .frame = reservation.bytes,
            .token = reservation.storage_index,
        };
    }

    fn natReplyCommitCallback(self: *Machine, lease: mininat.ReplyLease) void {
        assert(lease.frame.len > 0);
        assert(lease.token <= std.math.maxInt(u16));
        const net = self.net orelse unreachable;
        net.commitRxFrame(.{
            .bytes = lease.frame,
            .storage_index = @intCast(lease.token),
        });
        // Guest wakeup is coalesced once per poll batch via natBatchNotifyCallback.
    }

    fn natBatchNotifyCallback(self: *Machine) void {
        self.signalHostPoll(HostPoll.net);
    }

    fn natGsoReadyCallback(self: *Machine) bool {
        if (self.net) |net| return net.rxGsoReady();
        return false;
    }

    fn netRxDrainCallback(self: *Machine) void {
        self.nat.wakeRxReady();
    }

    /// NAT back-pressure: true while the guest RX queue has headroom.
    fn natRxReadyCallback(self: *Machine) bool {
        if (self.net) |net| return net.rxReady();
        return true;
    }

    fn uartIrqCallback(self: *Machine, level: bool) void {
        // DTB declares the PL011 as GIC_SPI 1 → intid 32 + 1 = 33.
        if (self.gic_device) |gic_dev| {
            gic_dev.setSpiPending(33, level);
        }
    }

    fn gicEoiCallback(cpu_id: u8, intid: u32, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        if (intid == 27) {
            // vtimer PPI: drop the (level) pending state and unmask HVF's
            // vtimer. If the timer condition still holds, HVF exits again
            // with vtimer_activated and we re-pend.
            if (self.gic_device) |gic_dev| {
                gic_dev.setPpiPending(cpu_id, 27, false);
            }
            if (cpu_id < self.cpu_states.len) {
                self.cpu_states[cpu_id].vtimer_unmask.store(true, .release);
            }
        }
    }

    fn gicInjectIrqCallback(cpu_id: u8, userdata: ?*anyopaque) void {
        const self: *Machine = @ptrCast(@alignCast(userdata));
        self.kickCpu(cpu_id);
    }

    /// Mark an IRQ pending for a vCPU and wake it only if it is actually in
    /// guest execution (`forceExit`) or parked in WFI (`wake_pipe.signal`).
    /// Self-kicks and kicks targeting a vCPU already in userspace or already
    /// kicked issue zero syscalls.
    fn kickCpu(self: *Machine, cpu_id: u8) void {
        if (cpu_id >= self.cpu_states.len) return;
        const state = &self.cpu_states[cpu_id];
        state.pending_irq.store(true, .seq_cst);
        if (current_vcpu_machine == self and current_vcpu_id == cpu_id) return;

        var cur = state.exec_state.load(.seq_cst);
        while (true) {
            switch (@as(VcpuExecState, @fromBackingInt(@intCast(cur)))) {
                .in_userspace, .kicked_guest, .kicked_wfi => return,
                .in_guest => {
                    if (state.exec_state.cmpxchgWeak(
                        cur,
                        @backingInt(VcpuExecState.kicked_guest),
                        .acq_rel,
                        .acquire,
                    )) |actual| {
                        cur = actual;
                        continue;
                    }
                    if (state.vcpu) |v| v.forceExit() catch {};
                    return;
                },
                .in_wfi => {
                    if (state.exec_state.cmpxchgWeak(
                        cur,
                        @backingInt(VcpuExecState.kicked_wfi),
                        .acq_rel,
                        .acquire,
                    )) |actual| {
                        cur = actual;
                        continue;
                    }
                    state.wake_pipe.signal();
                    return;
                },
            }
        }
    }
};

// Custom errors
const MachineError = error{
    KernelTooLarge,
    InitrdTooLarge,
    RestoreFailed,
};

test {
    _ = MemoryLayout;
    _ = gic;
    _ = icc;
    _ = mininat;
    _ = dtb;
    _ = snapshot;
    _ = Pflash;
    _ = FwCfg;
    _ = acpi;
    _ = Pmu;
}

test "MemoryLayout constants" {
    const testing = std.testing;

    try testing.expectEqual(@as(u64, 0x4000_0000), MemoryLayout.RAM_BASE);
    try testing.expectEqual(@as(u64, 0x4020_0000), MemoryLayout.KERNEL_BASE); // 2MB aligned
    try testing.expectEqual(@as(u64, 0x5fe0_0000), MemoryLayout.dtbBase(512 * 1024 * 1024));
    try testing.expectEqual(@as(u64, 0x7fe0_0000), MemoryLayout.dtbBase(16 * 1024 * 1024 * 1024));
    try testing.expectEqual(@as(u64, 0x0A00_0000), MemoryLayout.virtioBase(0));
    try testing.expectEqual(@as(u64, 0x0A00_0200), MemoryLayout.virtioBase(1));
}

test "virtual timer wait follows the programmed deadline and stays bounded" {
    const testing = std.testing;
    const timebase = MachTimebase{ .numer = 125, .denom = 3 };

    try testing.expectEqual(@as(u64, 1_000), Machine.ticksToNsCeil(24, timebase));
    try testing.expectEqual(
        @as(u64, std.time.ns_per_ms),
        Machine.timerWaitNs(CNTV_CTL_ENABLE, 25_000, 1_000, timebase),
    );
    try testing.expectEqual(
        @as(u64, 0),
        Machine.timerWaitNs(CNTV_CTL_ENABLE, 1_000, 1_000, timebase),
    );
    try testing.expectEqual(
        null,
        Machine.timerWaitNs(0, 25_000, 1_000, timebase),
    );
    try testing.expectEqual(
        null,
        Machine.timerWaitNs(CNTV_CTL_ENABLE | CNTV_CTL_IMASK, 25_000, 1_000, timebase),
    );
    try testing.expectEqual(
        @as(u64, 1_000_000_000),
        Machine.timerWaitNs(CNTV_CTL_ENABLE, 24_000_001, 1, timebase),
    );
}

test "withGicSystemRegisters advertises GICv3 without changing other features" {
    const pfr0: u64 = 0xA501_0000_5F00_1234;
    const updated = withGicSystemRegisters(pfr0);

    try std.testing.expectEqual(@as(u64, 1), (updated & ID_AA64PFR0_GIC_MASK) >> 24);
    try std.testing.expectEqual(pfr0 & ~ID_AA64PFR0_GIC_MASK, updated & ~ID_AA64PFR0_GIC_MASK);
}

test "pflash erase job handles a bank boundary without touching adjacent bytes" {
    var code: [8]u8 = @splat(0);
    var vars: [8]u8 = @splat(0);
    const job = PflashEraseJob{
        .code = &code,
        .vars = &vars,
        .start = 4,
        .end = 12,
    };

    job.run();

    try std.testing.expect(std.mem.allEqual(u8, code[0..4], 0));
    try std.testing.expect(std.mem.allEqual(u8, code[4..], 0xFF));
    try std.testing.expect(std.mem.allEqual(u8, vars[0..4], 0xFF));
    try std.testing.expect(std.mem.allEqual(u8, vars[4..], 0));
}

test "MachineConfig.isFirmwareBoot" {
    const testing = std.testing;

    // Direct kernel boot: no firmware_path
    const direct_boot = MachineConfig{
        .kernel_path = "/path/to/Image",
        .initrd_path = "/path/to/initrd",
    };
    try testing.expect(!direct_boot.isFirmwareBoot());

    // Firmware boot: firmware_path set
    const firmware_boot = MachineConfig{
        .firmware_path = "/path/to/QEMU_EFI.fd",
    };
    try testing.expect(firmware_boot.isFirmwareBoot());

    // Empty firmware_path is not firmware boot
    const empty_firmware = MachineConfig{
        .firmware_path = "",
    };
    try testing.expect(!empty_firmware.isFirmwareBoot());
}

test "MachineConfig.blockDeviceCount" {
    const testing = std.testing;

    const no_disks = MachineConfig{};
    try testing.expectEqual(@as(u8, 0), no_disks.blockDeviceCount());

    const one_disk = MachineConfig{ .disk_path = "/disk1" };
    try testing.expectEqual(@as(u8, 1), one_disk.blockDeviceCount());

    const two_disks = MachineConfig{
        .disk_path = "/disk1",
        .disk2_path = "/disk2",
    };
    try testing.expectEqual(@as(u8, 2), two_disks.blockDeviceCount());

    // Disk 2 alone still occupies slot 2, so slot 1 stays reserved.
    const iso_only = MachineConfig{ .disk2_path = "/install.iso" };
    try testing.expectEqual(@as(u8, 2), iso_only.blockDeviceCount());
}

test "GUI forwarding publishes the configured slots after reserving manual ports" {
    const testing = std.testing;
    const forwards = [_]mininat.Forward{
        .{ .host_port = 0, .guest_port = 22, .automatic = true },
        .{ .host_port = 0, .guest_port = 80 },
        .{ .host_port = 0, .guest_port = 0 },
    };
    const machine = try Machine.init(testing.allocator, .{ .forwards = &forwards });
    defer machine.deinit();
    machine.nat = mininat.MiniNat.init(
        testing.allocator,
        callback_binding.Handler1(Machine, []const u8, void, Machine.natReplyCallback).bind(machine),
    );
    defer machine.nat.stop();
    try machine.initializeForwards();
    try testing.expectEqual(@as(usize, 2), machine.nat.listeners.items.len);
    try testing.expectEqual(@as(u16, 80), machine.nat.listeners.items[0].guest_port);
    try testing.expectEqual(@as(u16, 22), machine.nat.listeners.items[1].guest_port);
    try testing.expectEqual(
        machine.nat.listeners.items[1].host_port,
        machine.forwarded_ports[0].load(.acquire),
    );
    try testing.expectEqual(
        machine.nat.listeners.items[0].host_port,
        machine.forwarded_ports[1].load(.acquire),
    );
    try testing.expectEqual(@as(u16, 0), machine.forwarded_ports[2].load(.acquire));
}

test "Machine and CPU states allocation profile" {
    const testing = std.testing;
    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    const config = MachineConfig{ .vcpu_count = 2 };

    const machine = try Machine.init(counted.allocator(), config);
    defer machine.deinit();

    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(
        @sizeOf(Machine) + @as(usize, config.vcpu_count) * @sizeOf(VcpuRunState),
        counted.allocated_bytes,
    );
    try testing.expectEqual(@as(usize, config.vcpu_count), machine.cpu_states.len);
    // Includes embedded MiniNat O(1) flow hash tables, Uart TX batching
    // buffer, forwarded ports, fw_cfg file directory, and cache-line alignment.
    if (@sizeOf(Machine) > 32 * 1024) {
        std.debug.print("Machine is {} bytes\n", .{@sizeOf(Machine)});
        return error.MachineTooLarge;
    }
}

test "stop before synchronous thread entry cancels startup" {
    const testing = std.testing;
    const machine = try Machine.init(testing.allocator, .{ .vcpu_count = 1 });
    defer machine.deinit();

    machine.prepareStart();
    machine.requestStop();

    try testing.expectError(error.StartCancelled, machine.startSyncPrepared());
    try testing.expect(!machine.running.load(.acquire));
    try testing.expect(machine.stop_requested.load(.acquire));
}

test "startup publication cannot overwrite a prior stop request" {
    const testing = std.testing;
    const machine = try Machine.init(testing.allocator, .{ .vcpu_count = 1 });
    defer machine.deinit();

    machine.prepareStart();
    machine.requestStop();

    try testing.expect(!machine.markRunning());
    try testing.expect(!machine.waitUntilRunning(std.time.ns_per_ms));
    try testing.expect(!machine.running.load(.acquire));
}

test "trimErasedFlash keeps content up to the last programmed byte" {
    const testing = std.testing;
    try testing.expectEqual(@as(usize, 0), Machine.trimErasedFlash(&.{}));
    try testing.expectEqual(@as(usize, 0), Machine.trimErasedFlash(&.{ 0xFF, 0xFF }));
    try testing.expectEqual(@as(usize, 3), Machine.trimErasedFlash(&.{ 0xFF, 0x00, 0x01, 0xFF }));
    try testing.expectEqual(@as(usize, 2), Machine.trimErasedFlash(&.{ 0x00, 0x00 }));
}

test "readRamDataRegions reads only the data regions of a sparse image" {
    const testing = std.testing;
    const io = global.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Layout mirrors a suspend image: header+state bytes, then a RAM
    // span whose zero chunks are file holes. The filesystem may round
    // data extents up to block granularity; the walk tolerates that
    // because the surrounding file bytes are zeros.
    const ram_base: u64 = 100;
    const ram_len: usize = 512 * 1024;
    const header_bytes = @as([100]u8, @splat(0xEE));
    var region_a: [16 * 1024]u8 = @splat(0xA5);
    var region_b: [4 * 1024]u8 = @splat(0x5A);

    {
        const out = try tmp.dir.createFile(io, "state.img", .{});
        defer out.close(io);
        try out.writePositionalAll(io, &header_bytes, 0);
        try out.writePositionalAll(io, &region_a, ram_base + 64 * 1024);
        try out.writePositionalAll(io, &region_b, ram_base + ram_len - region_b.len);
        if (std.c.ftruncate(out.handle, @intCast(ram_base + ram_len)) != 0) {
            return error.Truncate;
        }
    }

    const file = try tmp.dir.openFile(io, "state.img", .{ .mode = .read_only });
    defer file.close(io);

    const ram = try testing.allocator.alloc(u8, ram_len);
    defer testing.allocator.free(ram);
    @memset(ram, 0);

    try testing.expect(Machine.readRamDataRegions(file, ram, ram_base));
    try testing.expect(std.mem.allEqual(u8, ram[64 * 1024 .. 80 * 1024], 0xA5));
    try testing.expect(std.mem.allEqual(u8, ram[ram_len - region_b.len ..], 0x5A));
    try testing.expect(std.mem.allEqual(u8, ram[0 .. 64 * 1024], 0));
    try testing.expect(std.mem.allEqual(u8, ram[80 * 1024 .. ram_len - region_b.len], 0));
}

test "readRamDataRegions handles an image whose RAM span is one hole" {
    const testing = std.testing;
    const io = global.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const ram_base: u64 = 64 * 1024;
    const ram_len: usize = 256 * 1024;
    const header_bytes = @as([128]u8, @splat(0xEE));

    {
        const out = try tmp.dir.createFile(io, "hole.img", .{});
        defer out.close(io);
        try out.writePositionalAll(io, &header_bytes, 0);
        if (std.c.ftruncate(out.handle, @intCast(ram_base + ram_len)) != 0) {
            return error.Truncate;
        }
    }

    const file = try tmp.dir.openFile(io, "hole.img", .{ .mode = .read_only });
    defer file.close(io);

    const ram = try testing.allocator.alloc(u8, ram_len);
    defer testing.allocator.free(ram);
    @memset(ram, 0);

    // The SEEK_DATA walk must terminate cleanly via ENXIO (or an
    // extent that ends before ram_base) and leave RAM untouched.
    try testing.expect(Machine.readRamDataRegions(file, ram, ram_base));
    try testing.expect(std.mem.allEqual(u8, ram, 0));
}

test "snapshot section registry stays analyzable" {
    // Mirrors the x86 machine's registry test: force analysis of every
    // section codec so codec rot is a compile error on all hosts. The
    // comptime gate keeps Hypervisor.framework analysis out of Linux
    // test builds.
    if (builtin.os.tag == .macos) {
        inline for (snapshot_sections) |Section| {
            _ = &Section.capture;
            _ = &Section.restore;
        }
    }
}

test "CPU configuration rejects unsupported counts before allocation" {
    try std.testing.expectError(error.InvalidVcpuCount, Machine.init(std.testing.allocator, .{
        .vcpu_count = 0,
    }));
    try std.testing.expectError(error.InvalidVcpuCount, Machine.init(std.testing.allocator, .{
        .vcpu_count = 17,
    }));
}

test "CPU_ON rejects nonexistent affinity instead of aliasing a CPU" {
    const machine = try Machine.init(std.testing.allocator, .{ .vcpu_count = 16 });
    defer machine.deinit();
    for ([_]u64{ 16, 0x101, 0x10001, 0x100000001 }) |target| {
        try std.testing.expectEqual(Machine.PSCI_INVALID_PARAMETERS, machine.psciCpuOn(target, 0, 0));
    }
}

test "PCI block reset releases firmware queue ownership" {
    const testing = std.testing;
    const block = try virtio.Block.init(testing.allocator);
    defer block.deinit();
    const device = try pci.VirtioPciDevice.init(testing.allocator, 2, 0, 1, 64);
    defer device.deinit();
    const status_offset = pci.virtio_pci.BAR_COMMON_CFG_OFFSET +
        @backingInt(pci.virtio_pci.CommonCfgReg.device_status);

    block.request_last_avail = 37;
    Machine.pciBlockBarWrite(device, block, status_offset, 1, 0x0F);
    try testing.expectEqual(@as(u16, 37), block.request_last_avail);
    Machine.pciBlockBarWrite(device, block, status_offset, 1, 0);
    try testing.expectEqual(@as(u16, 0), block.request_last_avail);
    try testing.expectEqual(virtio.mmio.Status{}, block.transport.status);
}

test "PCI GPU reset releases firmware queue ownership" {
    const testing = std.testing;
    const machine = try Machine.init(testing.allocator, .{});
    defer machine.deinit();
    machine.gpu = try virtio.Gpu.init(testing.allocator, false);
    const device = try pci.VirtioPciDevice.init(testing.allocator, 16, 0, 2, 64);
    defer device.deinit();
    const status_offset = pci.virtio_pci.BAR_COMMON_CFG_OFFSET +
        @backingInt(pci.virtio_pci.CommonCfgReg.device_status);

    machine.gpu.?.ctrl_last_avail = 17;
    machine.gpu.?.cursor_last_avail = 9;
    machine.pciGpuBarWrite(device, status_offset, 1, 0x0F);
    try testing.expectEqual(@as(u16, 17), machine.gpu.?.ctrl_last_avail);
    machine.pciGpuBarWrite(device, status_offset, 1, 0);
    try testing.expectEqual(@as(u16, 0), machine.gpu.?.ctrl_last_avail);
    try testing.expectEqual(@as(u16, 0), machine.gpu.?.cursor_last_avail);
    try testing.expectEqual(virtio.mmio.Status{}, machine.gpu.?.transport.status);
}

test "PCI disk and network acknowledgements preserve shared interrupts" {
    const testing = std.testing;
    const machine = try Machine.init(testing.allocator, .{});
    defer machine.deinit();
    machine.gic_device = try gic.Gic.init(testing.allocator, 1);
    const pending = gic.GICD.ISPENDR + 8;
    const mask: u64 = 1 << (81 - 64);

    machine.setPciBlockIrq(null, null, 1, true);
    machine.setPciIntx(Machine.PCI_SLOT_NET, true);
    machine.setPciIntx(Machine.PCI_SLOT_NET, false);
    try testing.expectEqual(mask, machine.gic_device.?.distRead(pending, 4) & mask);
    machine.setPciBlockIrq(null, null, 1, false);
    try testing.expectEqual(@as(u64, 0), machine.gic_device.?.distRead(pending, 4) & mask);

    machine.setPciIntx(Machine.PCI_SLOT_NET, true);
    machine.setPciBlockIrq(null, null, 1, true);
    machine.setPciBlockIrq(null, null, 1, false);
    try testing.expectEqual(mask, machine.gic_device.?.distRead(pending, 4) & mask);
    machine.setPciIntx(Machine.PCI_SLOT_NET, false);
    try testing.expectEqual(@as(u64, 0), machine.gic_device.?.distRead(pending, 4) & mask);
}

test "machine guest memory remains bound to its owner before startup" {
    const testing = std.testing;
    var first_bytes: [16]u8 align(4096) = @splat(1);
    var second_bytes: [16]u8 align(4096) = @splat(2);
    var first: Machine = .{ .alloc = testing.allocator, .config = .{}, .ram = &first_bytes };
    var second: Machine = .{ .alloc = testing.allocator, .config = .{}, .ram = &second_bytes };
    const a = GuestMemory.bind(Machine, &first, Machine.getGuestMemory);
    const b = GuestMemory.bind(Machine, &second, Machine.getGuestMemory);
    try a.write(MemoryLayout.RAM_BASE, &.{9});
    try testing.expectEqual(@as(u8, 2), b.get(MemoryLayout.RAM_BASE, 1).?[0]);
    try testing.expectEqual(@as(u8, 9), a.get(MemoryLayout.RAM_BASE, 1).?[0]);
    try testing.expect(a.get(MemoryLayout.RAM_BASE - 1, 1) == null);
    try testing.expect(a.get(MemoryLayout.RAM_BASE + 15, 2) == null);
    try testing.expect(a.get(std.math.maxInt(u64), 1) == null);
}

test "PCI dispatch routes config and preserves native 64-bit BAR values" {
    const testing = std.testing;
    const machine = try Machine.init(testing.allocator, .{});
    defer machine.deinit();
    const nvme = try testing.allocator.create(pci.Nvme);
    nvme.* = .{
        .alloc = testing.allocator,
        .file = null,
        .capacity_blocks = 1,
        .read_only = false,
        .config = @splat(0),
        .serial = @splat(0),
    };
    machine.nvme[0] = nvme;
    machine.xhci = try pci.Xhci.init(testing.allocator, GuestMemory.bind(Machine, machine, Machine.getGuestMemory), @splat(null));
    machine.block2 = try virtio.Block.init(testing.allocator);
    machine.pci_block2 = try pci.VirtioPciDevice.init(testing.allocator, 2, 0, 1, 64);
    const bases = [_]u32{ 0x10000000, 0x10010000, 0x10020000 };
    const slots = [_]u5{ 0, 1, Machine.PCI_SLOT_USB };
    for (slots, bases) |slot, base| {
        const config_offset = (@as(u64, slot) << 15) + 0x10;
        Machine.ecamMmioWrite(machine, config_offset, 4, base);
        try testing.expectEqual(@as(u64, base), Machine.ecamMmioRead(machine, config_offset, 4) & ~@as(u64, 15));
    }
    const address: u64 = 0x12345678000;
    try testing.expect(machine.pciBarWriteAt(bases[0] + 0x28, 8, address));
    try testing.expectEqual(address, machine.pciBarReadAt(bases[0] + 0x28, 8).?);
    try testing.expect(machine.pciBarWriteAt(bases[2] + 0x70, 8, address));
    try testing.expectEqual(address, machine.pciBarReadAt(bases[2] + 0x70, 8).?);
    machine.block2.?.request_last_avail = 17;
    const status = @backingInt(pci.virtio_pci.CommonCfgReg.device_status);
    try testing.expect(machine.pciBarWriteAt(bases[1] + status, 1, 0));
    try testing.expectEqual(@as(u16, 0), machine.block2.?.request_last_avail);
    try testing.expect(machine.pciBarReadAt(0x20000000, 4) == null);
    try testing.expect(!machine.pciBarWriteAt(0x20000000, 4, 1));
    try testing.expectEqual(@as(u64, 0xffffffff), Machine.ecamMmioRead(machine, (@as(u64, 7) << 15), 4));
}

test "kickCpu tracks atomic run states and avoids syscalls on self-kick and userspace" {
    const testing = std.testing;
    const machine = try Machine.init(testing.allocator, .{ .vcpu_count = 2 });
    defer machine.deinit();

    const state0 = &machine.cpu_states[0];
    const state1 = &machine.cpu_states[1];

    // in_userspace: marks pending_irq without changing state or writing wake_pipe.
    state0.exec_state.store(@backingInt(VcpuExecState.in_userspace), .release);
    machine.kickCpu(0);
    try testing.expect(state0.pending_irq.load(.acquire));
    try testing.expectEqual(
        @backingInt(VcpuExecState.in_userspace),
        state0.exec_state.load(.acquire),
    );

    // Self-kick on the owning vCPU thread skips state transition even if marked in_wfi.
    current_vcpu_machine = machine;
    current_vcpu_id = 0;
    defer {
        current_vcpu_machine = null;
        current_vcpu_id = 0xFF;
    }
    state0.pending_irq.store(false, .release);
    state0.exec_state.store(@backingInt(VcpuExecState.in_wfi), .release);
    machine.kickCpu(0);
    try testing.expect(state0.pending_irq.load(.acquire));
    try testing.expectEqual(@backingInt(VcpuExecState.in_wfi), state0.exec_state.load(.acquire));

    // Cross-CPU kick transitions in_guest -> kicked_guest and coalesces repeats.
    state1.pending_irq.store(false, .release);
    state1.exec_state.store(@backingInt(VcpuExecState.in_guest), .release);
    machine.kickCpu(1);
    try testing.expect(state1.pending_irq.load(.acquire));
    try testing.expectEqual(
        @backingInt(VcpuExecState.kicked_guest),
        state1.exec_state.load(.acquire),
    );
    machine.kickCpu(1);
    try testing.expectEqual(
        @backingInt(VcpuExecState.kicked_guest),
        state1.exec_state.load(.acquire),
    );

    // Cross-CPU kick transitions in_wfi -> kicked_wfi and signals wake_pipe.
    state1.wake_pipe.drain();
    state1.exec_state.store(@backingInt(VcpuExecState.in_wfi), .release);
    machine.kickCpu(1);
    try testing.expectEqual(
        @backingInt(VcpuExecState.kicked_wfi),
        state1.exec_state.load(.acquire),
    );
    try state1.wake_pipe.wait(0);
}

test "host_poll_mask coalesces producer signals and drains cleanly" {
    const testing = std.testing;
    const machine = try Machine.init(testing.allocator, .{ .vcpu_count = 1 });
    defer machine.deinit();

    try testing.expectEqual(@as(u8, 0), machine.host_poll_mask.load(.acquire));
    machine.signalHostPoll(HostPoll.console);
    machine.signalHostPoll(HostPoll.net);
    try testing.expectEqual(
        HostPoll.console | HostPoll.net,
        machine.host_poll_mask.load(.acquire),
    );

    machine.pollHostDevices();
    try testing.expectEqual(@as(u8, 0), machine.host_poll_mask.load(.acquire));
}

test "writeSparseRam skips untouched pages via mincore and coalesces dirty runs" {
    const testing = std.testing;
    const io = global.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const ram_len: usize = 512 * 1024;
    const ram = try std.posix.mmap(
        null,
        ram_len,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    defer std.posix.munmap(ram);

    // Touch two non-adjacent spans; leave everything else untouched.
    @memset(ram[64 * 1024 .. 192 * 1024], 0x3C);
    @memset(ram[ram_len - 16 * 1024 ..], 0xC3);

    const ram_base: u64 = 4096;
    {
        const out = try tmp.dir.createFile(io, "sparse.img", .{});
        defer out.close(io);
        const written = try Machine.writeSparseRam(io, out, ram, ram_base, &.{});
        try testing.expectEqual(@as(usize, 192 * 1024), written);
        if (std.c.ftruncate(out.handle, @intCast(ram_base + ram_len)) != 0) {
            return error.Truncate;
        }
    }

    const in_file = try tmp.dir.openFile(io, "sparse.img", .{ .mode = .read_only });
    defer in_file.close(io);
    const restored = try testing.allocator.alloc(u8, ram_len);
    defer testing.allocator.free(restored);
    @memset(restored, 0);

    try testing.expect(Machine.readRamDataRegions(in_file, restored, ram_base));
    try testing.expectEqualSlices(u8, ram, restored);
}

test "writeSparseRam preserves cold non-resident file-overlay pages" {
    const testing = std.testing;
    const io = global.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const overlay_off: usize = 128 * 1024;
    const overlay_len: usize = 128 * 1024;
    const ram_len: usize = 512 * 1024;

    var expected_overlay: [overlay_len]u8 = undefined;
    for (&expected_overlay, 0..) |*byte, i| {
        byte.* = @truncate((i % 251) + 1);
    }

    {
        const overlay_out = try tmp.dir.createFile(io, "overlay.bin", .{});
        defer overlay_out.close(io);
        if (builtin.os.tag == .macos) {
            const F_NOCACHE: c_int = 48;
            try testing.expect(std.c.fcntl(overlay_out.handle, F_NOCACHE, @as(c_int, 1)) != -1);
        }
        try overlay_out.writePositionalAll(io, &expected_overlay, 0);
    }

    const overlay_in = try tmp.dir.openFile(io, "overlay.bin", .{ .mode = .read_only });
    defer overlay_in.close(io);
    if (builtin.os.tag == .macos) {
        const F_NOCACHE: c_int = 48;
        try testing.expect(std.c.fcntl(overlay_in.handle, F_NOCACHE, @as(c_int, 1)) != -1);
    }

    const ram = try std.posix.mmap(
        null,
        ram_len,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    defer std.posix.munmap(ram);

    const target: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(
        ram.ptr + overlay_off,
    ));
    const mapped = try std.posix.mmap(
        target,
        overlay_len,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .FIXED = true },
        overlay_in.handle,
        0,
    );
    try testing.expectEqual(target, mapped.ptr);

    const ram_base: u64 = 4096;
    const overlays = [_]RamOverlayRange{.{
        .start = overlay_off,
        .end = overlay_off + overlay_len,
    }};
    {
        const out = try tmp.dir.createFile(io, "overlay-sparse.img", .{});
        defer out.close(io);
        const written = try Machine.writeSparseRam(io, out, ram, ram_base, &overlays);
        try testing.expectEqual(overlay_len, written);
        if (std.c.ftruncate(out.handle, @intCast(ram_base + ram_len)) != 0) {
            return error.Truncate;
        }
    }

    const in_file = try tmp.dir.openFile(io, "overlay-sparse.img", .{ .mode = .read_only });
    defer in_file.close(io);
    const restored = try testing.allocator.alloc(u8, ram_len);
    defer testing.allocator.free(restored);
    @memset(restored, 0);

    try testing.expect(Machine.readRamDataRegions(in_file, restored, ram_base));
    try testing.expect(std.mem.allEqual(u8, restored[0..overlay_off], 0));
    try testing.expectEqualSlices(
        u8,
        &expected_overlay,
        restored[overlay_off .. overlay_off + overlay_len],
    );
    try testing.expect(std.mem.allEqual(u8, restored[overlay_off + overlay_len ..], 0));
}

test "ecamMmioWrite syncs unaligned cross-dword writes into ecam_host" {
    const testing = std.testing;
    const machine = try Machine.init(testing.allocator, .{});
    defer machine.deinit();

    const ecam = try pci.EcamHost.init(testing.allocator, true);
    machine.ecam_host = ecam;
    machine.block2 = try virtio.Block.init(testing.allocator);
    machine.pci_block2 = try pci.VirtioPciDevice.init(testing.allocator, 2, 0, 1, 64);

    const slot: u5 = 1;
    try ecam.addDevice(slot, 0, pci.PciDevice.initVirtioBlock(0x10002000));
    const slot_base: u64 = @as(u64, slot) << 15;

    Machine.ecamMmioWrite(machine, slot_base + 0x10, 4, 0x10002000);
    try testing.expectEqual(
        @as(u64, 0x10002000),
        ecam.read(MemoryLayout.ECAM_BASE + slot_base + 0x10, 4),
    );

    // Unaligned 4-byte write at reg=0x0E spans 0x0E..0x11 and updates BAR0 low 16 bits.
    Machine.ecamMmioWrite(machine, slot_base + 0x0E, 4, 0x5000 << 16);
    try testing.expectEqual(
        @as(u64, 0x10005000),
        Machine.ecamMmioRead(machine, slot_base + 0x10, 4),
    );
    try testing.expectEqual(
        @as(u64, 0x10005000),
        ecam.read(MemoryLayout.ECAM_BASE + slot_base + 0x10, 4),
    );
}

test "erasePflashSlices handles empty, sub-page, and sub-worker-window tails safely" {
    const testing = std.testing;

    // Both empty: no-op.
    Machine.erasePflashSlices(&.{}, &.{});

    // Empty code + 4 KiB vars tail (previously panicked when start > end).
    var vars_small: [4096]u8 = @splat(0);
    Machine.erasePflashSlices(&.{}, &vars_small);
    try testing.expect(std.mem.allEqual(u8, &vars_small, 0xFF));

    // 4 KiB code tail + empty vars.
    var code_small: [4096]u8 = @splat(0);
    Machine.erasePflashSlices(&code_small, &.{});
    try testing.expect(std.mem.allEqual(u8, &code_small, 0xFF));

    // Empty code + multi-page tail smaller than worker_count * pageSize().
    var vars_medium: [24 * 1024]u8 = @splat(0);
    Machine.erasePflashSlices(&.{}, &vars_medium);
    try testing.expect(std.mem.allEqual(u8, &vars_medium, 0xFF));

    // Direct PflashEraseJob with empty/inverted range must be a safe no-op.
    var untouched: [16]u8 = @splat(0);
    const noop_job = PflashEraseJob{
        .code = &.{},
        .vars = &untouched,
        .start = 32,
        .end = 16,
    };
    noop_job.run();
    try testing.expect(std.mem.allEqual(u8, &untouched, 0));
}

test "Machine.init rejects extra USB optical media paths without enable_usb" {
    const testing = std.testing;

    try testing.expectError(error.Unsupported, Machine.init(testing.allocator, .{
        .firmware_path = "/tmp/firmware.fd",
        .enable_usb = false,
        .disk3_optical_path = "/tmp/unattended.iso",
    }));
    try testing.expectError(error.Unsupported, Machine.init(testing.allocator, .{
        .firmware_path = "/tmp/firmware.fd",
        .enable_usb = false,
        .disk4_optical_path = "/tmp/virtio-drivers.iso",
    }));

    const machine = try Machine.init(testing.allocator, .{
        .firmware_path = "/tmp/firmware.fd",
        .enable_usb = true,
        .disk3_optical_path = "/tmp/unattended.iso",
        .disk4_optical_path = "/tmp/virtio-drivers.iso",
    });
    defer machine.deinit();
    try testing.expectEqualStrings("/tmp/unattended.iso", machine.config.disk3_optical_path.?);
    try testing.expectEqualStrings("/tmp/virtio-drivers.iso", machine.config.disk4_optical_path.?);
}

test "Machine.initUsb attaches disk3 and disk4 optical media and cleans up on failure" {
    const testing = std.testing;
    const io = global.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const iso_bytes: [2048]u8 = @splat(0);
    {
        const f3 = try tmp.dir.createFile(io, "unattended.iso", .{});
        defer f3.close(io);
        try f3.writePositionalAll(io, &iso_bytes, 0);
        const f4 = try tmp.dir.createFile(io, "virtio.iso", .{});
        defer f4.close(io);
        try f4.writePositionalAll(io, &iso_bytes, 0);
    }

    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir_path);
    const iso3_path = try std.fs.path.join(testing.allocator, &.{ dir_path, "unattended.iso" });
    defer testing.allocator.free(iso3_path);
    const iso4_path = try std.fs.path.join(testing.allocator, &.{ dir_path, "virtio.iso" });
    defer testing.allocator.free(iso4_path);
    const missing_path = try std.fs.path.join(testing.allocator, &.{ dir_path, "missing.iso" });
    defer testing.allocator.free(missing_path);

    // Both extra optical ISOs attach onto xHCI devices[3] and devices[4].
    {
        const machine = try Machine.init(testing.allocator, .{
            .firmware_path = "/tmp/firmware.fd",
            .enable_usb = true,
            .disk3_optical_path = iso3_path,
            .disk4_optical_path = iso4_path,
        });
        defer machine.deinit();
        machine.ecam_host = try pci.EcamHost.init(testing.allocator, true);
        try machine.initUsb();
        const xhci = machine.xhci.?;
        try testing.expect(xhci.devices[0] != null);
        try testing.expect(xhci.devices[1] != null);
        try testing.expect(xhci.devices[2] == null);
        try testing.expect(xhci.devices[3] != null and xhci.devices[3].? == .optical);
        try testing.expect(xhci.devices[4] != null and xhci.devices[4].? == .optical);
    }

    // Failure opening disk4 cleans up previously opened disk3 without leaking.
    {
        const machine = try Machine.init(testing.allocator, .{
            .firmware_path = "/tmp/firmware.fd",
            .enable_usb = true,
            .disk3_optical_path = iso3_path,
            .disk4_optical_path = missing_path,
        });
        defer machine.deinit();
        machine.ecam_host = try pci.EcamHost.init(testing.allocator, true);
        try testing.expectError(error.FileNotFound, machine.initUsb());
        try testing.expect(machine.xhci == null);
    }
}
test "Machine.initUsb assigns distinct BOT hex serials to simultaneous USB optical drives" {
    const testing = std.testing;
    const usb = @import("../usb/device.zig");
    const io = global.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const iso_bytes: [2048]u8 = @splat(0);
    const names = [_][]const u8{ "install.iso", "unattended.iso", "virtio.iso" };
    for (names) |name| {
        const file = try tmp.dir.createFile(io, name, .{});
        defer file.close(io);
        try file.writePositionalAll(io, &iso_bytes, 0);
    }

    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir_path);
    const iso2_path = try std.fs.path.join(testing.allocator, &.{ dir_path, names[0] });
    defer testing.allocator.free(iso2_path);
    const iso3_path = try std.fs.path.join(testing.allocator, &.{ dir_path, names[1] });
    defer testing.allocator.free(iso3_path);
    const iso4_path = try std.fs.path.join(testing.allocator, &.{ dir_path, names[2] });
    defer testing.allocator.free(iso4_path);

    const machine = try Machine.init(testing.allocator, .{
        .firmware_path = "/tmp/firmware.fd",
        .enable_usb = true,
        .disk2_path = iso2_path,
        .disk2_optical = true,
        .disk3_optical_path = iso3_path,
        .disk4_optical_path = iso4_path,
    });
    defer machine.deinit();
    machine.ecam_host = try pci.EcamHost.init(testing.allocator, true);
    try machine.initUsb();

    const xhci = machine.xhci.?;
    const get_serial = usb.Setup{
        .request_type = 0x80,
        .request = 6,
        .value = 0x0303,
        .index = 0x0409,
        .length = 256,
    };

    var serial_bufs: [3][64]u8 = undefined;
    var serials: [3][]const u8 = undefined;
    for ([_]usize{ 2, 3, 4 }, 0..) |port_index, slot| {
        var reply: [256]u8 = undefined;
        const len = try xhci.devices[port_index].?.control(get_serial, &reply);
        try testing.expect(len >= 2 + 12 * 2);
        try testing.expectEqual(@as(u8, @intCast(len)), reply[0]);
        try testing.expectEqual(@as(u8, 3), reply[1]);
        try testing.expectEqual(@as(usize, 0), (len - 2) % 2);

        const char_count = (len - 2) / 2;
        try testing.expect(char_count >= 12);
        try testing.expect(char_count <= serial_bufs[slot].len);
        for (0..char_count) |i| {
            const ch = reply[2 + i * 2];
            try testing.expectEqual(@as(u8, 0), reply[2 + i * 2 + 1]);
            const is_upper_hex = (ch >= '0' and ch <= '9') or (ch >= 'A' and ch <= 'F');
            try testing.expect(is_upper_hex);
            serial_bufs[slot][i] = ch;
        }
        serials[slot] = serial_bufs[slot][0..char_count];
    }

    try testing.expect(!std.mem.eql(u8, serials[0], serials[1]));
    try testing.expect(!std.mem.eql(u8, serials[0], serials[2]));
    try testing.expect(!std.mem.eql(u8, serials[1], serials[2]));

    // Verify comptime serial fallback still works for HID devices.
    var kbd_reply: [256]u8 = undefined;
    const kbd_len = try xhci.devices[0].?.control(get_serial, &kbd_reply);
    try testing.expectEqual(@as(usize, 2 + usb.Keyboard.serial.len * 2), kbd_len);
}

test "Machine.setFrameReadbackRequired propagates immediately to an initialized GPU" {
    const testing = std.testing;
    const hw = try Machine.init(testing.allocator, .{});
    defer hw.deinit();

    hw.gpu = try virtio.Gpu.initWithMemoryLimit(testing.allocator, false, hw.config.gpu_memory_bytes);
    try testing.expect(!hw.gpu.?.isCpuScanoutRequired());

    hw.setFrameReadbackRequired(true);
    try testing.expect(hw.frame_readback_required);
    try testing.expect(hw.gpu.?.isCpuScanoutRequired());

    hw.setFrameReadbackRequired(false);
    try testing.expect(!hw.frame_readback_required);
    try testing.expect(!hw.gpu.?.isCpuScanoutRequired());
}

test "ConsoleRxPacer: paces to min while both have space and requires sustained stall duration" {
    const testing = std.testing;
    const ms = std.time.ns_per_ms;
    const stall_ns = Machine.ConsoleRxPacer.STALL_DURATION_NS;
    var pacer = Machine.ConsoleRxPacer.init(.{ .uart_drains = 0, .console_drains = 0 });

    // Mode A check: even when console drains immediately before UART, both have space -> @min.
    try testing.expectEqual(
        @as(usize, 3840),
        pacer.pace(0, 256, true, 3840, 65536, false, 1 * ms),
    );
    try testing.expectEqual(@as(?u64, null), pacer.uart_full_since_ns);
    try testing.expectEqual(@as(?u64, null), pacer.console_full_since_ns);

    // Mode B reproducer: after both drain, 30 rapid polls within 3 ms while uart_avail == 0
    // must all return 0 (never bypass due to poll count alone).
    try testing.expectEqual(
        @as(usize, 4096),
        pacer.pace(256, 256, true, 4096, 65536, false, 10 * ms),
    );
    const full_start_ns: u64 = 100 * ms;
    for (0..30) |i| {
        const now_ns = full_start_ns + i * 100 * std.time.ns_per_us;
        try testing.expectEqual(
            @as(usize, 0),
            pacer.pace(256, 512, true, 0, 61696, false, now_ns),
        );
    }
    try testing.expectEqual(@as(?u64, full_start_ns), pacer.uart_full_since_ns);

    // Still blocked 1 ns before STALL_DURATION_NS.
    try testing.expectEqual(
        @as(usize, 0),
        pacer.pace(256, 512, true, 0, 61696, false, full_start_ns + stall_ns - 1),
    );

    // Any UART drain progress resets uart_full_since_ns.
    try testing.expectEqual(
        @as(usize, 0),
        pacer.pace(257, 512, true, 0, 61696, false, full_start_ns + stall_ns),
    );
    try testing.expectEqual(@as(?u64, null), pacer.uart_full_since_ns);

    // Once console outpaces UART again and UART stays full for >= STALL_DURATION_NS
    // with zero drain progress, pacer bypasses stalled UART.
    const second_start_ns: u64 = full_start_ns + stall_ns + 50 * ms;
    try testing.expectEqual(
        @as(usize, 0),
        pacer.pace(257, 768, true, 0, 61696, false, second_start_ns),
    );
    try testing.expectEqual(@as(?u64, second_start_ns), pacer.uart_full_since_ns);
    try testing.expectEqual(
        @as(usize, 0),
        pacer.pace(257, 768, true, 0, 61696, false, second_start_ns + stall_ns - 1),
    );
    try testing.expectEqual(
        @as(usize, 61696),
        pacer.pace(257, 768, true, 0, 61696, false, second_start_ns + stall_ns),
    );

    // Symmetrical console stall: 25 polls within 3 ms do not bypass; drain resets timer;
    // elapsed >= STALL_DURATION_NS while UART outpaced console bypasses console.
    var con_pacer = Machine.ConsoleRxPacer.init(.{ .uart_drains = 0, .console_drains = 0 });
    try testing.expectEqual(
        @as(usize, 4096),
        con_pacer.pace(256, 256, true, 4096, 65536, false, 1 * ms),
    );
    const con_start_ns: u64 = 50 * ms;
    for (0..25) |i| {
        const now_ns = con_start_ns + i * 100 * std.time.ns_per_us;
        try testing.expectEqual(
            @as(usize, 0),
            con_pacer.pace(512, 256, true, 4096, 0, false, now_ns),
        );
    }
    try testing.expectEqual(@as(?u64, con_start_ns), con_pacer.console_full_since_ns);
    try testing.expectEqual(
        @as(usize, 0),
        con_pacer.pace(512, 257, true, 4096, 0, false, con_start_ns + stall_ns),
    );
    try testing.expectEqual(@as(?u64, null), con_pacer.console_full_since_ns);
    const con_retry_ns: u64 = con_start_ns + stall_ns + 50 * ms;
    try testing.expectEqual(
        @as(usize, 0),
        con_pacer.pace(768, 257, true, 4096, 0, false, con_retry_ns),
    );
    try testing.expectEqual(
        @as(usize, 4096),
        con_pacer.pace(768, 257, true, 4096, 0, false, con_retry_ns + stall_ns),
    );

    // Both stalled (neither outpaced the other): never bypasses even past STALL_DURATION_NS.
    var stalled = Machine.ConsoleRxPacer.init(.{ .uart_drains = 10, .console_drains = 10 });
    try testing.expectEqual(
        @as(usize, 4096),
        stalled.pace(266, 266, true, 4096, 65536, false, 1 * ms),
    );
    try testing.expectEqual(
        @as(usize, 0),
        stalled.pace(266, 266, true, 0, 61696, false, 10 * ms),
    );
    try testing.expectEqual(
        @as(usize, 0),
        stalled.pace(266, 266, true, 0, 61696, false, 10 * ms + stall_ns * 4),
    );

    // Default-constructed (machine-persisted) pacer lazy-initializes on first call,
    // enforces full STALL_DURATION_NS even on initial writes, and preserves stalled
    // state across both initial and follow-up chunks until the stalled device drains.
    var persisted: Machine.ConsoleRxPacer = .{};
    try testing.expectEqual(
        @as(usize, 0),
        persisted.pace(1, 0, true, 0, 65536, true, 100 * ms),
    );
    try testing.expectEqual(
        @as(usize, 0),
        persisted.pace(1, 0, true, 0, 65536, true, 100 * ms + stall_ns - 1),
    );
    try testing.expectEqual(
        @as(usize, 65536),
        persisted.pace(1, 0, true, 0, 65536, true, 100 * ms + stall_ns),
    );
    // Once console drains and outpaces UART, follow-up chunks (both initial and non-initial)
    // bypass the already-stalled UART immediately without waiting again.
    try testing.expectEqual(
        @as(usize, 65536),
        persisted.pace(1, 256, true, 0, 65536, false, 100 * ms + stall_ns + 1 * ms),
    );
    try testing.expectEqual(
        @as(usize, 65536),
        persisted.pace(1, 512, true, 0, 65536, true, 100 * ms + stall_ns + 50 * ms),
    );
    try testing.expectEqual(
        @as(usize, 65536),
        persisted.pace(1, 512, true, 0, 65536, false, 100 * ms + stall_ns + 51 * ms),
    );
}

test "Machine.consoleRxAvailableForSession persists stall state across sessions" {
    const testing = std.testing;
    const hw = try Machine.init(testing.allocator, .{});
    defer hw.deinit();

    hw.console = try virtio.Console.init(testing.allocator, &.{});

    // Both devices empty -> paces to min (PL011 4 KiB).
    try testing.expectEqual(@as(usize, 4096), hw.consoleRxAvailableForSession(true));

    // Fill UART RX FIFO completely while virtio-console drains some bytes.
    var fill: [4096]u8 = @splat('x');
    hw.uart.queueInput(&fill);
    try hw.console.?.queueInput("hello");
    hw.console.?.input_mutex.lockUncancelable(global.io());
    hw.console.?.input_buffer.consume(5);
    hw.console.?.input_mutex.unlock(global.io());

    // Immediately after UART fills, must block (return 0) on both initial and non-initial calls.
    try testing.expectEqual(@as(usize, 0), hw.consoleRxAvailableForSession(true));
    try testing.expectEqual(@as(usize, 0), hw.consoleRxAvailableForSession(false));
    try testing.expect(hw.console_rx_pacer.uart_full_since_ns != null);

    // Backdate the persisted stall timestamp past STALL_DURATION_NS to verify persisted bypass
    // works immediately for both initial and subsequent writes without waiting again.
    hw.console_rx_pacer.uart_full_since_ns =
        hw.console_rx_pacer.uart_full_since_ns.? -| Machine.ConsoleRxPacer.STALL_DURATION_NS;
    try testing.expect(hw.consoleRxAvailableForSession(true) > 0);
    try testing.expect(hw.consoleRxAvailableForSession(false) > 0);
    try testing.expect(hw.consoleRxAvailable() > 0);
}

test "publishFirmwareBootConfig publishes zero boot wait, disables net/shell, and orders disks" {
    const testing = std.testing;

    // Local disk boot (with secondary cloud-init/data disk): disk0 first, disk1 fallback, HALT.
    {
        const hw = try Machine.init(testing.allocator, .{
            .firmware_path = "/path/to/QEMU_EFI.fd",
            .disk_path = "/tmp/root.raw",
            .disk2_path = "/tmp/seed.iso",
        });
        defer hw.deinit();

        hw.publishFirmwareBootConfig();

        const wait = hw.fw_cfg.findFile("etc/boot-menu-wait").?;
        try testing.expectEqualSlices(u8, &.{ 0, 0 }, wait.data);
        for ([_][]const u8{
            "opt/org.tianocore/VirtioNetSupport",
            "opt/org.tianocore/IPv4PXESupport",
            "opt/org.tianocore/IPv6PXESupport",
            "opt/org.tianocore/IPv4Support",
            "opt/org.tianocore/IPv6Support",
            "opt/org.tianocore/EFIShellSupport",
        }) |name| {
            try testing.expectEqualStrings("no", hw.fw_cfg.findFile(name).?.data);
        }
        try testing.expectEqualStrings(
            "/pci@i0cf8/storage@0\n/pci@i0cf8/storage@1\nHALT\n",
            hw.fw_cfg.findFile("bootorder").?.data,
        );
    }

    // Optical installer boot preserves USB optical media ahead of primary disk.
    {
        const hw = try Machine.init(testing.allocator, .{
            .firmware_path = "/path/to/QEMU_EFI.fd",
            .disk_path = "/tmp/root.raw",
            .disk2_path = "/tmp/install.iso",
            .disk2_optical = true,
            .enable_usb = true,
        });
        defer hw.deinit();

        hw.publishFirmwareBootConfig();

        try testing.expectEqualSlices(u8, &.{ 0, 0 }, hw.fw_cfg.findFile("etc/boot-menu-wait").?.data);
        try testing.expectEqualStrings(
            "/pci@i0cf8/usb@6/storage@3/channel@0/disk@0,0\n/pci@i0cf8/storage@0\nHALT\n",
            hw.fw_cfg.findFile("bootorder").?.data,
        );
    }

    // Explicit firmware_netboot keeps network/PXE enabled while keeping zero boot-menu wait.
    {
        const hw = try Machine.init(testing.allocator, .{
            .firmware_path = "/path/to/QEMU_EFI.fd",
            .disk_path = "/tmp/root.raw",
            .firmware_netboot = true,
        });
        defer hw.deinit();

        hw.publishFirmwareBootConfig();

        try testing.expectEqualSlices(u8, &.{ 0, 0 }, hw.fw_cfg.findFile("etc/boot-menu-wait").?.data);
        try testing.expect(hw.fw_cfg.findFile("opt/org.tianocore/IPv4PXESupport") == null);
        try testing.expect(hw.fw_cfg.findFile("bootorder") == null);
    }
}

test "persistVars trims erased tail and avoids scanning beyond active_len" {
    const testing = std.testing;
    const io = global.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir_path);
    const vars_path = try std.fs.path.join(testing.allocator, &.{ dir_path, "vars.fd" });
    defer testing.allocator.free(vars_path);

    const bank = try testing.allocator.alloc(u8, 4 * Pflash.SECTOR_SIZE);
    defer testing.allocator.free(bank);
    // Keep sectors 2..3 zeroed (simulating untouched lazy tail); active_len covers sectors 0..1.
    @memset(bank, 0x00);
    @memset(bank[0 .. 2 * Pflash.SECTOR_SIZE], 0xFF);
    @memcpy(bank[0..8], "UEFIVARS");

    const hw = try Machine.init(testing.allocator, .{
        .firmware_path = "/path/to/QEMU_EFI.fd",
        .vars_path = vars_path,
    });
    defer hw.deinit();
    hw.vars_flash = Pflash.initLazy(bank, 2 * Pflash.SECTOR_SIZE);
    hw.vars_flash.?.dirty = true;

    hw.persistVars();
    try testing.expect(!hw.vars_flash.?.dirty);

    const saved = try tmp.dir.openFile(io, "vars.fd", .{});
    defer saved.close(io);
    const stat = try saved.stat(io);
    try testing.expectEqual(@as(u64, 8), stat.size);
    var read_back: [8]u8 = undefined;
    try testing.expectEqual(@as(usize, 8), try saved.readPositionalAll(io, &read_back, 0));
    try testing.expectEqualStrings("UEFIVARS", &read_back);
    // Untouched tail beyond active_len was never modified.
    try testing.expectEqual(@as(u8, 0x00), bank[2 * Pflash.SECTOR_SIZE]);
}

test "openRestoreRamOverlay demand-pages v2 aligned images and skips unaligned v1" {
    const testing = std.testing;
    const io = global.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir_path);

    const ram_bytes: usize = 64 * 1024;
    const state_bytes = "BBRSNAP1\x01\x00\x00\x00";

    // v2: 16 KiB aligned ram_base -> returns a FileOverlay with file_offset == 16 KiB.
    const v2_path = try std.fs.path.join(testing.allocator, &.{ dir_path, "v2.img" });
    defer testing.allocator.free(v2_path);
    {
        const f = try tmp.dir.createFile(io, "v2.img", .{});
        defer f.close(io);
        var hdr: [28]u8 = undefined;
        @memcpy(hdr[0..8], Machine.SUSPEND_MAGIC);
        std.mem.writeInt(u32, hdr[8..12], 2, .little);
        std.mem.writeInt(u64, hdr[12..20], state_bytes.len, .little);
        std.mem.writeInt(u64, hdr[20..28], ram_bytes, .little);
        try f.writePositionalAll(io, &hdr, 0);
        try f.writePositionalAll(io, state_bytes, 28);
        const ram_base = try snapshot_directory.suspendRamOffset(2, state_bytes.len);
        try testing.expectEqual(snapshot_directory.SUSPEND_RAM_ALIGN, ram_base);
        if (std.c.ftruncate(f.handle, @intCast(ram_base + ram_bytes)) != 0) return error.Truncate;
    }

    // v1: unaligned ram_base (40 bytes) -> returns null so restore streams via fallback.
    const v1_path = try std.fs.path.join(testing.allocator, &.{ dir_path, "v1.img" });
    defer testing.allocator.free(v1_path);
    {
        const f = try tmp.dir.createFile(io, "v1.img", .{});
        defer f.close(io);
        var hdr: [28]u8 = undefined;
        @memcpy(hdr[0..8], Machine.SUSPEND_MAGIC);
        std.mem.writeInt(u32, hdr[8..12], 1, .little);
        std.mem.writeInt(u64, hdr[12..20], state_bytes.len, .little);
        std.mem.writeInt(u64, hdr[20..28], ram_bytes, .little);
        try f.writePositionalAll(io, &hdr, 0);
        try f.writePositionalAll(io, state_bytes, 28);
        if (std.c.ftruncate(f.handle, @intCast(28 + state_bytes.len + ram_bytes)) != 0) {
            return error.Truncate;
        }
    }

    const hw = try Machine.init(testing.allocator, .{ .ram_size = ram_bytes });
    defer hw.deinit();

    var files: [2]std.Io.File = undefined;
    var files_len: u8 = 0;
    defer for (files[0..files_len]) |f| f.close(io);

    const overlay = hw.openRestoreRamOverlay(v2_path, &files, &files_len).?;
    try testing.expectEqual(@as(usize, 0), overlay.memory_offset);
    try testing.expectEqual(ram_bytes, overlay.size);
    try testing.expectEqual(snapshot_directory.SUSPEND_RAM_ALIGN, overlay.file_offset);
    try testing.expectEqual(@as(u8, 1), files_len);

    try testing.expect(hw.openRestoreRamOverlay(v1_path, &files, &files_len) == null);
    try testing.expectEqual(@as(u8, 1), files_len);
}

test "captureExtraSections and restoreExtraSections preserve UART and PCI INTx state" {
    const testing = std.testing;
    const src = try Machine.init(testing.allocator, .{});
    defer src.deinit();
    src.uart.cr = 0x0305;
    src.uart.imsc = virtio.uart.INT.RX;
    src.uart.queueInput("abc");
    src.pci_intx_asserted = .{ 0x01, 0x02, 0x04, 0x08 };

    var builder = try snapshot.Builder.init(testing.allocator);
    defer builder.deinit();
    try src.captureExtraSections(testing.allocator, &builder);
    const bytes = try builder.finish();
    defer testing.allocator.free(bytes);

    const dst = try Machine.init(testing.allocator, .{});
    defer dst.deinit();
    const reader = try snapshot.Reader.init(bytes);
    try dst.restoreExtraSections(testing.allocator, &reader);

    try testing.expectEqual(@as(u32, 0x0305), dst.uart.cr);
    try testing.expectEqual(virtio.uart.INT.RX, dst.uart.imsc);
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x02, 0x04, 0x08 }, &dst.pci_intx_asserted);
    var out: [3]u8 = undefined;
    for (&out) |*b| b.* = @truncate(dst.uart.read(virtio.uart.Reg.UARTDR));
    try testing.expectEqualStrings("abc", &out);
}
