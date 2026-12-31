//! ARM64 Linux flattened device tree using the QEMU virt layout.
//!
//! References:
//! - Devicetree Specification v0.4
//! - Linux Documentation/devicetree/bindings/
//! - QEMU hw/arm/virt.c

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;

const log = std.log.scoped(.dtb);

/// FDT header magic.
pub const FDT_MAGIC: u32 = 0xd00dfeed;

/// FDT version we generate.
pub const FDT_VERSION: u32 = 17;

/// FDT tokens.
pub const FDT_BEGIN_NODE: u32 = 0x00000001;
pub const FDT_END_NODE: u32 = 0x00000002;
pub const FDT_PROP: u32 = 0x00000003;
pub const FDT_NOP: u32 = 0x00000004;
pub const FDT_END: u32 = 0x00000009;

/// FDT header structure.
pub const FdtHeader = extern struct {
    magic: u32,
    totalsize: u32,
    off_dt_struct: u32,
    off_dt_strings: u32,
    off_mem_rsvmap: u32,
    version: u32,
    last_comp_version: u32,
    boot_cpuid_phys: u32,
    size_dt_strings: u32,
    size_dt_struct: u32,
};

/// DTB configuration for generation.
pub const DtbConfig = struct {
    /// RAM base address.
    ram_base: u64,
    /// RAM size in bytes.
    ram_size: u64,
    /// Number of vCPUs.
    vcpu_count: u8,
    /// Kernel command line.
    cmdline: []const u8,
    /// Initrd start address (0 if none).
    initrd_start: u64 = 0,
    /// Initrd end address (0 if none).
    initrd_end: u64 = 0,
    /// Number of virtio MMIO devices.
    virtio_count: u8 = 1,
    /// Slots (bit index) to leave out of the tree: devices that a firmware
    /// boot exposes through virtio-pci instead, so the guest never binds
    /// two transports to one device.
    virtio_skip_mask: u16 = 0,
    /// Virtio MMIO base address.
    virtio_base: u64 = 0x0A00_0000,
    /// Virtio MMIO size per device.
    virtio_size: u64 = 0x200,
    /// UART base address.
    uart_base: u64 = 0x0900_0000,
    /// PL031 RTC base address.
    rtc_base: u64 = 0x0901_0000,
    /// GIC distributor base.
    gic_dist_base: u64 = 0x0800_0000,
    /// GIC redistributor base.
    gic_redist_base: u64 = 0x080A_0000,
    /// Advertise the two QEMU virt CFI flash banks.
    flash_enabled: bool = false,
    /// First flash bank base address.
    flash_base: u64 = 0,
    /// Size of each flash bank.
    flash_bank_size: u64 = 64 * 1024 * 1024,
    /// Enable PCIe host bridge (for UEFI boot).
    pcie_enabled: bool = false,
    /// PCIe ECAM base address.
    pcie_ecam_base: u64 = 0x3c00_0000,
    /// PCIe ECAM size.
    pcie_ecam_size: u64 = 64 * 1024 * 1024,
    /// PCIe MMIO base address.
    pcie_mmio_base: u64 = 0x1000_0000,
    /// PCIe MMIO size.
    pcie_mmio_size: u64 = 0x2bff_0000,
    /// Optional 64-bit prefetchable PCIe MMIO aperture (for large SHM BARs).
    pcie_mmio64_base: u64 = 0,
    pcie_mmio64_size: u64 = 0,
    /// PCI I/O port window (CPU address of port 0).
    pcie_io_base: u64 = 0x3bff_0000,
    pcie_io_size: u64 = 0x1_0000,
    /// QEMU fw_cfg MMIO registers; 0 omits the node.
    fw_cfg_base: u64 = 0,
};

/// DTB builder.
pub const DtbBuilder = struct {
    alloc: Allocator,
    struct_buf: std.ArrayListUnmanaged(u8),
    strings_buf: std.ArrayListUnmanaged(u8),
    string_offsets: std.StringHashMapUnmanaged(u32),

    pub const scratch_bytes = 8 * 1024;

    pub fn init(alloc: Allocator) DtbBuilder {
        return .{
            .alloc = alloc,
            .struct_buf = .empty,
            .strings_buf = .empty,
            .string_offsets = .empty,
        };
    }

    pub fn deinit(self: *DtbBuilder) void {
        self.struct_buf.deinit(self.alloc);
        self.strings_buf.deinit(self.alloc);
        self.string_offsets.deinit(self.alloc);
    }

    /// Generate a DTB directly into caller-owned storage.
    pub fn generateInto(self: *DtbBuilder, config: DtbConfig, output: []u8) ![]u8 {
        assert(config.ram_size > 0);
        assert(config.vcpu_count > 0);
        assert(@intFromPtr(output.ptr) % @alignOf(FdtHeader) == 0);

        // Build the device tree structure
        try self.buildTree(config);

        // Calculate sizes and offsets
        const header_size: u32 = @sizeOf(FdtHeader);
        const rsvmap_size: u32 = 16; // One empty entry (16 bytes)
        const struct_size: u32 = @intCast(self.struct_buf.items.len);
        const strings_size: u32 = @intCast(self.strings_buf.items.len);

        const off_mem_rsvmap = header_size;
        const off_dt_struct = off_mem_rsvmap + rsvmap_size;
        const off_dt_strings = off_dt_struct + struct_size;
        const totalsize = off_dt_strings + strings_size;

        if (output.len < totalsize) return error.NoSpaceLeft;
        const dtb = output[0..totalsize];

        // Write header
        const header = @as(*FdtHeader, @ptrCast(@alignCast(dtb.ptr)));
        header.* = .{
            .magic = std.mem.nativeToBig(u32, FDT_MAGIC),
            .totalsize = std.mem.nativeToBig(u32, totalsize),
            .off_dt_struct = std.mem.nativeToBig(u32, off_dt_struct),
            .off_dt_strings = std.mem.nativeToBig(u32, off_dt_strings),
            .off_mem_rsvmap = std.mem.nativeToBig(u32, off_mem_rsvmap),
            .version = std.mem.nativeToBig(u32, FDT_VERSION),
            .last_comp_version = std.mem.nativeToBig(u32, 16),
            .boot_cpuid_phys = 0,
            .size_dt_strings = std.mem.nativeToBig(u32, strings_size),
            .size_dt_struct = std.mem.nativeToBig(u32, struct_size),
        };

        // Write memory reservation map (empty)
        @memset(dtb[off_mem_rsvmap..][0..rsvmap_size], 0);

        // Write structure block
        @memcpy(dtb[off_dt_struct..][0..struct_size], self.struct_buf.items);

        // Write strings block
        @memcpy(dtb[off_dt_strings..][0..strings_size], self.strings_buf.items);

        log.debug("generated DTB: {} bytes", .{totalsize});
        return dtb;
    }

    fn buildTree(self: *DtbBuilder, config: DtbConfig) !void {
        // Root node
        try self.beginNode("");
        try self.prop_u32("#address-cells", 2);
        try self.prop_u32("#size-cells", 2);
        try self.prop_string("compatible", "linux,dummy-virt");
        try self.prop_u32("interrupt-parent", 0x8001); // phandle for GIC

        if (config.flash_enabled) {
            try self.beginNode("flash@0");
            try self.prop_string("compatible", "cfi-flash");
            try self.prop_u64_array("reg", &.{
                config.flash_base,
                config.flash_bank_size,
                config.flash_base + config.flash_bank_size,
                config.flash_bank_size,
            });
            try self.prop_u32("bank-width", 4);
            try self.endNode();
        }

        // Chosen node (boot parameters)
        try self.beginNode("chosen");
        try self.prop_string("bootargs", config.cmdline);
        try self.prop_string("stdout-path", "/pl011@9000000");
        if (config.initrd_start != 0 and config.initrd_end != 0) {
            try self.prop_u64("linux,initrd-start", config.initrd_start);
            try self.prop_u64("linux,initrd-end", config.initrd_end);
        }
        try self.endNode();

        // Memory node
        try self.beginNode("memory@40000000");
        try self.prop_string("device_type", "memory");
        try self.prop_reg64(config.ram_base, config.ram_size);
        try self.endNode();

        // CPUs node
        try self.beginNode("cpus");
        try self.prop_u32("#address-cells", 1);
        try self.prop_u32("#size-cells", 0);
        for (0..config.vcpu_count) |i| {
            var cpu_name: [16]u8 = undefined;
            const cpu_name_len = std.fmt.bufPrint(&cpu_name, "cpu@{}", .{i}) catch unreachable;
            try self.beginNode(cpu_name[0..cpu_name_len.len]);
            try self.prop_string("device_type", "cpu");
            try self.prop_string("compatible", "arm,cortex-a72");
            try self.prop_u32("reg", @intCast(i));
            try self.prop_string("enable-method", "psci");
            try self.endNode();
        }
        try self.endNode();

        // PSCI node (Power State Coordination Interface)
        try self.beginNode("psci");
        // EDK2's ArmVirtPsciResetSystemLib matches "arm,psci-0.2" exactly.
        try self.prop_string_list("compatible", &[_][]const u8{
            "arm,psci-1.0", "arm,psci-0.2", "arm,psci",
        });
        try self.prop_string("method", "hvc");
        try self.endNode();

        // Timer node
        try self.beginNode("timer");
        try self.prop_string("compatible", "arm,armv8-timer");
        try self.prop_empty("always-on");
        // Interrupts: secure phys, non-secure phys, virt, hyp
        const timer_irqs = [_]u32{
            1, 13, 0xf04, // Secure physical timer
            1, 14, 0xf04, // Non-secure physical timer
            1, 11, 0xf04, // Virtual timer
            1, 10, 0xf04, // Hypervisor timer
        };
        try self.prop_u32_array("interrupts", &timer_irqs);
        try self.endNode();

        // GIC (interrupt controller)
        try self.beginNode("intc@8000000");
        try self.prop_string("compatible", "arm,gic-v3");
        try self.prop_u32("#interrupt-cells", 3);
        try self.prop_empty("interrupt-controller");
        try self.prop_u32("phandle", 0x8001);
        try self.prop_u32("#address-cells", 2);
        try self.prop_u32("#size-cells", 2);
        try self.prop_empty("ranges");
        // reg: distributor (64KB), redistributor (128KB per CPU)
        const redist_size: u64 = @as(u64, config.vcpu_count) * 0x20000;
        const gic_reg = [_]u64{
            config.gic_dist_base,   0x10000,
            config.gic_redist_base, redist_size,
        };
        try self.prop_u64_array("reg", &gic_reg);
        try self.endNode();

        // UART (PL011)
        try self.beginNode("pl011@9000000");
        try self.prop_string("compatible", "arm,pl011\x00arm,primecell");
        try self.prop_reg64(config.uart_base, 0x1000);
        const uart_irqs = [_]u32{ 0, 1, 4 }; // SPI 1, level high
        try self.prop_u32_array("interrupts", &uart_irqs);
        try self.prop_u32_array("clocks", &[_]u32{ 0x8002, 0x8002 });
        try self.prop_string_list("clock-names", &[_][]const u8{ "uartclk", "apb_pclk" });
        try self.endNode();

        // Fixed clock for UART
        try self.beginNode("apb-pclk");
        try self.prop_string("compatible", "fixed-clock");
        try self.prop_u32("#clock-cells", 0);
        try self.prop_u32("clock-frequency", 24000000);
        try self.prop_u32("phandle", 0x8002);
        try self.endNode();

        // PL031 real-time clock
        try self.beginNode("pl031@9010000");
        try self.prop_string("compatible", "arm,pl031\x00arm,primecell");
        try self.prop_reg64(config.rtc_base, 0x1000);
        const rtc_irqs = [_]u32{ 0, 2, 4 };
        try self.prop_u32_array("interrupts", &rtc_irqs);
        try self.prop_u32_array("clocks", &[_]u32{0x8002});
        try self.prop_string("clock-names", "apb_pclk");
        try self.endNode();

        // QEMU fw_cfg: the firmware fetches ACPI tables and ramfb setup here.
        if (config.fw_cfg_base != 0) {
            try self.beginNode("fw-cfg@9020000");
            try self.prop_string("compatible", "qemu,fw-cfg-mmio");
            try self.prop_reg64(config.fw_cfg_base, 0x18);
            try self.prop_empty("dma-coherent");
            try self.endNode();
        }

        // Virtio MMIO devices
        for (0..config.virtio_count) |i| {
            const idx: u32 = @intCast(i);
            if (config.virtio_skip_mask & (@as(u16, 1) << @intCast(i)) != 0) continue;
            const base = config.virtio_base + idx * config.virtio_size;

            var node_name: [32]u8 = undefined;
            const name_len = std.fmt.bufPrint(&node_name, "virtio_mmio@{x}", .{base}) catch unreachable;
            try self.beginNode(node_name[0..name_len.len]);
            try self.prop_string("compatible", "virtio,mmio");
            try self.prop_reg64(base, config.virtio_size);
            // IRQ: SPI (32 + i), level high
            const virtio_irq = [_]u32{ 0, 32 + idx, 1 };
            try self.prop_u32_array("interrupts", &virtio_irq);
            try self.prop_empty("dma-coherent");
            try self.endNode();
        }

        // PCIe host bridge (for UEFI boot)
        if (config.pcie_enabled) {
            try self.buildPcieNode(config);
        }

        try self.endNode(); // End root
        try self.writeToken(FDT_END);
    }

    fn buildPcieNode(self: *DtbBuilder, config: DtbConfig) !void {
        // PCIe host bridge node
        // Based on QEMU virt machine and pci-host-ecam-generic binding
        try self.beginNode("pcie@3c000000");
        try self.prop_string("compatible", "pci-host-ecam-generic");
        try self.prop_string("device_type", "pci");
        try self.prop_u32("#address-cells", 3);
        try self.prop_u32("#size-cells", 2);
        try self.prop_u32("#interrupt-cells", 1);

        // ECAM configuration space
        try self.prop_reg64(config.pcie_ecam_base, config.pcie_ecam_size);

        // Bus range (inclusive): only as many buses as the ECAM window holds.
        // EDK2's FdtPciHostBridgeLib rejects the host bridge when the range
        // exceeds `reg`, and it also requires a non-empty I/O range below.
        const ecam_bus_bytes: u64 = 4096 * 8 * 32;
        const bus_max: u32 = @intCast(@min(config.pcie_ecam_size / ecam_bus_bytes, 256) - 1);
        const bus_range = [_]u32{ 0, bus_max };
        try self.prop_u32_array("bus-range", &bus_range);

        // Ranges: PCI I/O ports, 32-bit MMIO, and optional 64-bit MMIO.
        // Format: phys.hi phys.mid phys.lo cpu_addr.hi cpu_addr.lo size.hi size.lo
        // phys.hi bits: ss=00 (config), 01 (I/O), 10 (32-bit MMIO), 11 (64-bit MMIO).
        // Use 0x03000000 (non-prefetchable 64-bit MMIO, matching QEMU virt) so
        // EDK2's FdtPciPcdProducerLib populates MemAbove4G and assigns large
        // 64-bit BARs above 4 GiB instead of overflowing the 32-bit MMIO window.
        var ranges_buf: [21]u32 = .{
            0x01000000, // flags: I/O space
            0, // PCI addr high
            0, // PCI addr low (port 0)
            @truncate(config.pcie_io_base >> 32), // CPU addr high
            @truncate(config.pcie_io_base), // CPU addr low
            @truncate(config.pcie_io_size >> 32), // size high
            @truncate(config.pcie_io_size), // size low
            0x02000000, // flags: 32-bit MMIO, non-prefetchable
            0, // PCI addr high
            @truncate(config.pcie_mmio_base), // PCI addr low
            @truncate(config.pcie_mmio_base >> 32), // CPU addr high
            @truncate(config.pcie_mmio_base), // CPU addr low
            @truncate(config.pcie_mmio_size >> 32), // size high
            @truncate(config.pcie_mmio_size), // size low
            0x03000000, // flags: 64-bit MMIO, non-prefetchable (EDK2 MemAbove4G)
            @truncate(config.pcie_mmio64_base >> 32), // PCI addr high
            @truncate(config.pcie_mmio64_base), // PCI addr low
            @truncate(config.pcie_mmio64_base >> 32), // CPU addr high
            @truncate(config.pcie_mmio64_base), // CPU addr low
            @truncate(config.pcie_mmio64_size >> 32), // size high
            @truncate(config.pcie_mmio64_size), // size low
        };
        const ranges_len: usize = if (config.pcie_mmio64_size > 0) 21 else 14;
        try self.prop_u32_array("ranges", ranges_buf[0..ranges_len]);

        // MSI parent (use GIC)
        try self.prop_u32("msi-parent", 0x8001);

        // Interrupt map mask (extract device number for IRQ routing)
        // PCI address: bus(8) device(5) function(3) reg(12) = 28 bits in 3 cells
        const interrupt_map_mask = [_]u32{
            0x1800, // device bits in phys.hi
            0,
            0,
            7, // 3-bit interrupt
        };
        try self.prop_u32_array("interrupt-map-mask", &interrupt_map_mask);

        // Interrupt map: INTx pins swizzle onto SPIs 48-51 as on QEMU virt,
        // irq = 48 + (device + pin) % 4. The mask keeps two device bits, so
        // four devices' worth of entries cover every slot.
        // Format: child unit, child IRQ, parent phandle, parent unit, parent IRQ.
        var interrupt_map: [16 * 10]u32 = undefined;
        for (0..4) |device| {
            for (0..4) |pin| {
                const entry = interrupt_map[(device * 4 + pin) * 10 ..][0..10];
                entry.* = .{
                    @as(u32, @intCast(device)) << 11,            0, 0, @as(u32, @intCast(pin + 1)),
                    0x8001,                                      0, 0, 0,
                    @as(u32, @intCast(48 + (device + pin) % 4)), 4,
                };
            }
        }
        try self.prop_u32_array("interrupt-map", &interrupt_map);

        try self.prop_empty("dma-coherent");
        try self.endNode();
    }

    // =========================================================================
    // Node/Property helpers
    // =========================================================================

    fn beginNode(self: *DtbBuilder, name: []const u8) !void {
        try self.writeToken(FDT_BEGIN_NODE);
        try self.writeString(name);
    }

    fn endNode(self: *DtbBuilder) !void {
        try self.writeToken(FDT_END_NODE);
    }

    fn prop_u32(self: *DtbBuilder, name: []const u8, value: u32) !void {
        try self.writePropHeader(name, 4);
        try self.writeU32(value);
    }

    fn prop_u64(self: *DtbBuilder, name: []const u8, value: u64) !void {
        try self.writePropHeader(name, 8);
        try self.writeU32(@truncate(value >> 32));
        try self.writeU32(@truncate(value));
    }

    fn prop_string(self: *DtbBuilder, name: []const u8, value: []const u8) !void {
        try self.writePropHeader(name, @intCast(value.len + 1));
        try self.struct_buf.appendSlice(self.alloc, value);
        try self.struct_buf.append(self.alloc, 0);
        try self.align4();
    }

    fn prop_string_list(self: *DtbBuilder, name: []const u8, values: []const []const u8) !void {
        var total_len: u32 = 0;
        for (values) |v| {
            total_len += @intCast(v.len + 1);
        }
        try self.writePropHeader(name, total_len);
        for (values) |v| {
            try self.struct_buf.appendSlice(self.alloc, v);
            try self.struct_buf.append(self.alloc, 0);
        }
        try self.align4();
    }

    fn prop_empty(self: *DtbBuilder, name: []const u8) !void {
        try self.writePropHeader(name, 0);
    }

    fn prop_u32_array(self: *DtbBuilder, name: []const u8, values: []const u32) !void {
        try self.writePropHeader(name, @intCast(values.len * 4));
        for (values) |v| {
            try self.writeU32(v);
        }
    }

    fn prop_u64_array(self: *DtbBuilder, name: []const u8, values: []const u64) !void {
        try self.writePropHeader(name, @intCast(values.len * 8));
        for (values) |v| {
            try self.writeU32(@truncate(v >> 32));
            try self.writeU32(@truncate(v));
        }
    }

    fn prop_reg64(self: *DtbBuilder, addr: u64, size: u64) !void {
        try self.writePropHeader("reg", 16);
        try self.writeU32(@truncate(addr >> 32));
        try self.writeU32(@truncate(addr));
        try self.writeU32(@truncate(size >> 32));
        try self.writeU32(@truncate(size));
    }

    // =========================================================================
    // Low-level write helpers
    // =========================================================================

    fn writeToken(self: *DtbBuilder, token: u32) !void {
        try self.writeU32(token);
    }

    fn writeU32(self: *DtbBuilder, value: u32) !void {
        const bytes = std.mem.toBytes(std.mem.nativeToBig(u32, value));
        try self.struct_buf.appendSlice(self.alloc, &bytes);
    }

    fn writeString(self: *DtbBuilder, s: []const u8) !void {
        try self.struct_buf.appendSlice(self.alloc, s);
        try self.struct_buf.append(self.alloc, 0);
        try self.align4();
    }

    fn writePropHeader(self: *DtbBuilder, name: []const u8, len: u32) !void {
        const name_off = try self.getStringOffset(name);
        try self.writeToken(FDT_PROP);
        try self.writeU32(len);
        try self.writeU32(name_off);
    }

    fn getStringOffset(self: *DtbBuilder, name: []const u8) !u32 {
        if (self.string_offsets.get(name)) |off| {
            return off;
        }

        const off: u32 = @intCast(self.strings_buf.items.len);
        try self.strings_buf.appendSlice(self.alloc, name);
        try self.strings_buf.append(self.alloc, 0);
        try self.string_offsets.put(self.alloc, name, off);
        return off;
    }

    fn align4(self: *DtbBuilder) !void {
        const padding = (4 - (self.struct_buf.items.len % 4)) % 4;
        for (0..padding) |_| {
            try self.struct_buf.append(self.alloc, 0);
        }
    }
};

// =============================================================================
// Tests
// =============================================================================

test "DtbBuilder basic generation" {
    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var stack_allocator_buffer: [DtbBuilder.scratch_bytes]u8 = undefined;
    var stack_allocator: std.heap.BufferFirstAllocator = .init(&stack_allocator_buffer, counted.allocator());
    const alloc = stack_allocator.allocator();
    var builder = DtbBuilder.init(alloc);
    defer builder.deinit();

    const config = DtbConfig{
        .ram_base = 0x40000000,
        .ram_size = 512 * 1024 * 1024,
        .vcpu_count = 2,
        .cmdline = "console=ttyAMA0",
    };

    var output: [4096]u8 align(@alignOf(FdtHeader)) = undefined;
    const dtb = try builder.generateInto(config, &output);

    // Verify magic
    const header = @as(*const FdtHeader, @ptrCast(@alignCast(dtb.ptr)));
    try std.testing.expectEqual(FDT_MAGIC, std.mem.bigToNative(u32, header.magic));
    try std.testing.expectEqual(FDT_VERSION, std.mem.bigToNative(u32, header.version));
    try std.testing.expectEqual(@as(u32, @intCast(dtb.len)), std.mem.bigToNative(u32, header.totalsize));
    try std.testing.expect(std.mem.bigToNative(u32, header.off_dt_strings) < dtb.len);
    try std.testing.expectEqual(@as(usize, 0), counted.allocations);
    try std.testing.expectEqual(@as(usize, 0), counted.allocated_bytes);
}

test "DtbConfig defaults" {
    const config = DtbConfig{
        .ram_base = 0x40000000,
        .ram_size = 512 * 1024 * 1024,
        .vcpu_count = 1,
        .cmdline = "console=ttyAMA0",
    };

    try std.testing.expectEqual(@as(u64, 0x0A00_0000), config.virtio_base);
    try std.testing.expectEqual(@as(u8, 1), config.virtio_count);
}

test "DtbBuilder advertises firmware flash and PCIe" {
    var stack_allocator_buffer: [DtbBuilder.scratch_bytes]u8 = undefined;
    var stack_allocator: std.heap.BufferFirstAllocator = .init(&stack_allocator_buffer, std.testing.allocator);
    var builder = DtbBuilder.init(stack_allocator.allocator());
    defer builder.deinit();

    const config = DtbConfig{
        .ram_base = 0x40000000,
        .ram_size = 512 * 1024 * 1024,
        .vcpu_count = 2,
        .cmdline = "",
        .flash_enabled = true,
        .pcie_enabled = true,
    };
    var output: [4096]u8 align(@alignOf(FdtHeader)) = undefined;
    const blob = try builder.generateInto(config, &output);

    try std.testing.expect(std.mem.indexOf(u8, blob, "cfi-flash") != null);
    try std.testing.expect(std.mem.indexOf(u8, blob, "pci-host-ecam-generic") != null);
}

test "DtbBuilder stack scratch falls back for large configurations" {
    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var stack_allocator_buffer: [DtbBuilder.scratch_bytes]u8 = undefined;
    var stack_allocator: std.heap.BufferFirstAllocator = .init(&stack_allocator_buffer, counted.allocator());
    var builder = DtbBuilder.init(stack_allocator.allocator());
    defer builder.deinit();

    const cmdline: [12 * 1024]u8 = @splat('x');
    const config = DtbConfig{
        .ram_base = 0x40000000,
        .ram_size = 512 * 1024 * 1024,
        .vcpu_count = 2,
        .cmdline = &cmdline,
    };
    var output: [20 * 1024]u8 align(@alignOf(FdtHeader)) = undefined;
    const blob = try builder.generateInto(config, &output);

    try std.testing.expect(blob.len > cmdline.len);
    try std.testing.expect(counted.allocations > 0);
}

test "DtbBuilder encodes 64-bit PCI MMIO range with non-prefetchable flag for EDK2" {
    var stack_allocator_buffer: [DtbBuilder.scratch_bytes]u8 = undefined;
    var stack_allocator: std.heap.BufferFirstAllocator = .init(
        &stack_allocator_buffer,
        std.testing.allocator,
    );
    var builder = DtbBuilder.init(stack_allocator.allocator());
    defer builder.deinit();

    const mmio64_base: u64 = 0x1_8000_0000;
    const mmio64_size: u64 = 4 * 1024 * 1024 * 1024;
    const config = DtbConfig{
        .ram_base = 0x4000_0000,
        .ram_size = 2 * 1024 * 1024 * 1024,
        .vcpu_count = 2,
        .cmdline = "",
        .pcie_enabled = true,
        .pcie_mmio64_base = mmio64_base,
        .pcie_mmio64_size = mmio64_size,
    };
    var output: [4096]u8 align(@alignOf(FdtHeader)) = undefined;
    const blob = try builder.generateInto(config, &output);

    const header: *const FdtHeader = @ptrCast(@alignCast(blob.ptr));
    const struct_off = std.mem.bigToNative(u32, header.off_dt_struct);
    const struct_size = std.mem.bigToNative(u32, header.size_dt_struct);
    const strings_off = std.mem.bigToNative(u32, header.off_dt_strings);
    const struct_bytes = blob[struct_off .. struct_off + struct_size];
    const strings_bytes = blob[strings_off..];

    var pos: usize = 0;
    var in_pcie = false;
    var found_ranges: ?[]const u8 = null;
    while (pos + 4 <= struct_bytes.len) {
        const token = std.mem.readInt(u32, struct_bytes[pos..][0..4], .big);
        pos += 4;
        switch (token) {
            FDT_BEGIN_NODE => {
                const nul = std.mem.indexOfScalarPos(u8, struct_bytes, pos, 0).?;
                in_pcie = std.mem.startsWith(u8, struct_bytes[pos..nul], "pcie@");
                pos = std.mem.alignForward(usize, nul + 1, 4);
            },
            FDT_END_NODE => in_pcie = false,
            FDT_NOP => {},
            FDT_PROP => {
                const len = std.mem.readInt(u32, struct_bytes[pos..][0..4], .big);
                const nameoff = std.mem.readInt(u32, struct_bytes[pos + 4 ..][0..4], .big);
                pos += 8;
                const name = std.mem.sliceTo(strings_bytes[nameoff..], 0);
                if (in_pcie and std.mem.eql(u8, name, "ranges")) {
                    found_ranges = struct_bytes[pos .. pos + len];
                    break;
                }
                pos = std.mem.alignForward(usize, pos + len, 4);
            },
            FDT_END => break,
            else => return error.UnexpectedToken,
        }
    }

    const ranges = found_ranges orelse return error.RangesPropertyMissing;
    try std.testing.expectEqual(@as(usize, 21 * 4), ranges.len);
    const mmio64_entry = ranges[14 * 4 .. 21 * 4];
    const flags = std.mem.readInt(u32, mmio64_entry[0..4], .big);
    const pci_addr = (@as(u64, std.mem.readInt(u32, mmio64_entry[4..8], .big)) << 32) |
        std.mem.readInt(u32, mmio64_entry[8..12], .big);
    const cpu_addr = (@as(u64, std.mem.readInt(u32, mmio64_entry[12..16], .big)) << 32) |
        std.mem.readInt(u32, mmio64_entry[16..20], .big);
    const size = (@as(u64, std.mem.readInt(u32, mmio64_entry[20..24], .big)) << 32) |
        std.mem.readInt(u32, mmio64_entry[24..28], .big);

    try std.testing.expectEqual(@as(u32, 0x0300_0000), flags);
    try std.testing.expectEqual(mmio64_base, pci_addr);
    try std.testing.expectEqual(mmio64_base, cpu_addr);
    try std.testing.expectEqual(mmio64_size, size);
}
