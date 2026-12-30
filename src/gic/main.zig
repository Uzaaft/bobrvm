//! GICv3 (Generic Interrupt Controller v3) Emulation.
//!
//! Implements the ARM GICv3 interrupt controller for virtual machines.
//! Consists of:
//! - Distributor (GICD): Manages Shared Peripheral Interrupts (SPIs)
//! - Redistributor (GICR): Per-CPU, manages SGIs/PPIs
//! - CPU Interface: Via ICC_* system registers
//!
//! References:
//! - ARM GICv3 Architecture Specification (IHI0069)
//! - Linux kernel drivers/irqchip/irq-gic-v3.c

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;

const log = std.log.scoped(.gic);

/// GICv3 register offsets for Distributor (GICD).
pub const GICD = struct {
    pub const CTLR: u16 = 0x0000; // Control Register
    pub const TYPER: u16 = 0x0004; // Interrupt Controller Type
    pub const IIDR: u16 = 0x0008; // Implementer Identification
    pub const TYPER2: u16 = 0x000C; // Interrupt Controller Type 2
    pub const STATUSR: u16 = 0x0010; // Status Register
    pub const SETSPI_NSR: u16 = 0x0040; // Set SPI pending (non-secure)
    pub const CLRSPI_NSR: u16 = 0x0048; // Clear SPI pending (non-secure)

    // Banked per-interrupt registers (32 interrupts per register)
    pub const IGROUPR: u16 = 0x0080; // Interrupt Group (0x80-0xFC)
    pub const ISENABLER: u16 = 0x0100; // Set-Enable (0x100-0x17C)
    pub const ICENABLER: u16 = 0x0180; // Clear-Enable (0x180-0x1FC)
    pub const ISPENDR: u16 = 0x0200; // Set-Pending (0x200-0x27C)
    pub const ICPENDR: u16 = 0x0280; // Clear-Pending (0x280-0x2FC)
    pub const ISACTIVER: u16 = 0x0300; // Set-Active (0x300-0x37C)
    pub const ICACTIVER: u16 = 0x0380; // Clear-Active (0x380-0x3FC)

    // 8-bit per-interrupt registers
    pub const IPRIORITYR: u16 = 0x0400; // Priority (0x400-0x7FC)

    // 8-bit per-interrupt target (GICv2 compat, not used in GICv3 affinity routing)
    pub const ITARGETSR: u16 = 0x0800; // Target (0x800-0xBFC)

    // 2-bit per-interrupt configuration
    pub const ICFGR: u16 = 0x0C00; // Configuration (0xC00-0xCFC)

    // Identification registers
    pub const PIDR2: u16 = 0xFFE8; // Peripheral ID2

    // CTLR bits
    pub const CTLR_ENABLE_G0: u32 = 1 << 0;
    pub const CTLR_ENABLE_G1NS: u32 = 1 << 1;
    pub const CTLR_ENABLE_G1S: u32 = 1 << 2;
    pub const CTLR_ARE_S: u32 = 1 << 4;
    pub const CTLR_ARE_NS: u32 = 1 << 5;
    pub const CTLR_DS: u32 = 1 << 6;
};

/// GICv3 Redistributor (GICR) register offsets.
/// Each redistributor has two 64KB frames: RD_base and SGI_base.
pub const GICR = struct {
    // RD_base frame (frame 0)
    pub const CTLR: u16 = 0x0000;
    pub const IIDR: u16 = 0x0004;
    pub const TYPER: u16 = 0x0008; // 64-bit
    pub const STATUSR: u16 = 0x0010;
    pub const WAKER: u16 = 0x0014;
    pub const PIDR2: u16 = 0xFFE8;

    // SGI_base frame (frame 1, offset 0x10000)
    pub const SGI_OFFSET: u32 = 0x10000;
    pub const IGROUPR0: u16 = 0x0080;
    pub const ISENABLER0: u16 = 0x0100;
    pub const ICENABLER0: u16 = 0x0180;
    pub const ISPENDR0: u16 = 0x0200;
    pub const ICPENDR0: u16 = 0x0280;
    pub const ISACTIVER0: u16 = 0x0300;
    pub const ICACTIVER0: u16 = 0x0380;
    pub const IPRIORITYR: u16 = 0x0400; // 0x400-0x41F (32 bytes for 32 interrupts)
    pub const ICFGR0: u16 = 0x0C00;
    pub const ICFGR1: u16 = 0x0C04;

    // WAKER bits
    pub const WAKER_PROCESSOR_SLEEP: u32 = 1 << 1;
    pub const WAKER_CHILDREN_ASLEEP: u32 = 1 << 2;

    // TYPER bits
    pub const TYPER_LAST: u64 = 1 << 4;
};

/// Maximum number of SPIs (Shared Peripheral Interrupts).
/// SPIs are numbered 32-1019.
pub const MAX_SPI: u32 = 128; // Support 128 SPIs (32-159)
pub const MAX_INTID: u32 = 32 + MAX_SPI;

/// Number of vCPUs supported.
pub const MAX_VCPUS: u8 = @import("../config.zig").vcpu_count_max;

/// Redistributor frame size (2 x 64KB frames per CPU).
pub const GICR_FRAME_SIZE: u32 = 0x20000; // 128KB per redistributor

var trace_gic = std.atomic.Value(u8).init(0);

/// Per-interrupt state.
const InterruptState = struct {
    enabled: bool = false,
    pending: bool = false,
    active: bool = false,
    priority: u8 = 0xFF, // Lowest priority
    config: u2 = 0, // 0b00=level, 0b10=edge
    group: u1 = 1, // Group 1 (non-secure)
    target_cpu: u8 = 0, // Target CPU for SPI
};

/// Per-CPU redistributor state, cache-line aligned to prevent false sharing
/// across vCPU threads polling deliverable interrupts and handling PPIs/SGIs.
const RedistState = struct {
    waker: u32 align(std.atomic.cache_line) = GICR.WAKER_CHILDREN_ASLEEP,
    /// Lock-free summary bit: true iff any interrupt is deliverable to this CPU.
    deliverable: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Dense SGI/PPI bitmasks (bits 0..31) kept in sync with `sgi_ppi`.
    sgi_ppi_enabled: u32 = 0,
    sgi_ppi_pending: u32 = 0,
    sgi_ppi_active: u32 = 0,
    sgi_ppi_group1: u32 = 0xFFFF_FFFF,
    sgi_ppi_edge: u32 = 0x0000_FFFF,
    sgi_ppi_priority: [32]u8 = @splat(0xA0),
    /// SGIs (0-15) and PPIs (16-31) state
    sgi_ppi: [32]InterruptState = @as([32]InterruptState, @splat(.{})),
};

/// GICv3 emulator state.
pub const Gic = struct {
    alloc: Allocator,

    /// Distributor control register.
    ctlr: u32 = GICD.CTLR_ARE_S | GICD.CTLR_ARE_NS,

    /// Dense SPI bitmasks (bits 0..MAX_SPI-1) kept in sync with `spis`.
    spi_enabled: u128 = 0,
    spi_pending: u128 = 0,
    spi_active: u128 = 0,
    spi_group1: u128 = std.math.maxInt(u128),
    spi_edge: u128 = 0,
    spi_priority: [MAX_SPI]u8 = @splat(0xFF),
    /// Per-CPU bitmask of SPIs routed to each CPU (bit i => SPI 32+i targets cpu).
    spi_target_mask: [MAX_VCPUS]u128 = initSpiTargetMask(),

    /// SPI state (interrupts 32+).
    spis: []InterruptState,

    /// Per-CPU redistributor state.
    redists: []RedistState,

    /// Number of CPUs.
    num_cpus: u8,

    /// Callback to inject IRQ to vCPU.
    inject_irq: ?*const fn (cpu_id: u8, userdata: ?*anyopaque) void = null,
    inject_userdata: ?*anyopaque = null,

    /// Callback invoked when the guest EOIs an interrupt (e.g. to unmask
    /// the HVF vtimer after the guest acknowledges PPI 27).
    eoi_callback: ?*const fn (cpu_id: u8, intid: u32, userdata: ?*anyopaque) void = null,
    eoi_userdata: ?*anyopaque = null,

    pub const Error = Allocator.Error;

    const alloc_align = std.mem.Alignment.fromByteUnits(
        @max(@alignOf(Gic), @alignOf(RedistState)),
    );

    fn initSpiTargetMask() [MAX_VCPUS]u128 {
        var masks: [MAX_VCPUS]u128 = @splat(0);
        masks[0] = std.math.maxInt(u128);
        return masks;
    }

    const AllocationLayout = struct {
        spis_offset: usize,
        redists_offset: usize,
        size: usize,

        fn init(num_cpus: usize) AllocationLayout {
            assert(num_cpus > 0);
            assert(num_cpus <= MAX_VCPUS);

            const spis_offset = std.mem.alignForward(
                usize,
                @sizeOf(Gic),
                @alignOf(InterruptState),
            );
            const redists_offset = std.mem.alignForward(
                usize,
                spis_offset + @sizeOf(InterruptState) * MAX_SPI,
                @alignOf(RedistState),
            );
            return .{
                .spis_offset = spis_offset,
                .redists_offset = redists_offset,
                .size = redists_offset + @sizeOf(RedistState) * num_cpus,
            };
        }
    };

    pub fn init(alloc: Allocator, num_cpus: u8) Error!*Gic {
        assert(num_cpus > 0 and num_cpus <= MAX_VCPUS);
        comptime assert(MAX_SPI == 128);

        const layout = AllocationLayout.init(num_cpus);
        const allocation = try alloc.alignedAlloc(u8, alloc_align, layout.size);

        const gic: *Gic = @ptrCast(@alignCast(allocation.ptr));
        const spis_ptr: [*]InterruptState = @ptrCast(
            @alignCast(allocation.ptr + layout.spis_offset),
        );
        const redists_ptr: [*]RedistState = @ptrCast(
            @alignCast(allocation.ptr + layout.redists_offset),
        );

        gic.* = .{
            .alloc = alloc,
            .spis = spis_ptr[0..MAX_SPI],
            .redists = redists_ptr[0..num_cpus],
            .num_cpus = num_cpus,
        };

        // Initialize SPI state
        for (gic.spis) |*spi| {
            spi.* = .{};
        }

        // Initialize redistributor state
        for (gic.redists) |*redist| {
            redist.* = .{};
            for (&redist.sgi_ppi, 0..) |*irq, intid| {
                irq.priority = 0xA0; // Default priority
                // SGIs (0-15) are always edge-triggered; PPIs (16-31)
                // are level-triggered.
                irq.config = if (intid < 16) 0b10 else 0;
            }
        }

        gic.rebuildMasks();

        log.info("initialized GICv3: {} CPUs, {} SPIs", .{ num_cpus, MAX_SPI });
        return gic;
    }

    pub fn deinit(self: *Gic) void {
        assert(self.num_cpus > 0);
        assert(self.num_cpus <= MAX_VCPUS);

        const alloc = self.alloc;
        const layout = AllocationLayout.init(self.num_cpus);
        const allocation_ptr: [*]align(alloc_align.toByteUnits()) u8 = @ptrCast(@alignCast(self));
        alloc.free(allocation_ptr[0..layout.size]);
    }

    /// Reconstruct all dense bitmasks and per-CPU deliverable hints from
    /// `spis` and `redists[*].sgi_ppi` (e.g. after snapshot deserialization).
    pub fn rebuildMasks(self: *Gic) void {
        self.spi_enabled = 0;
        self.spi_pending = 0;
        self.spi_active = 0;
        self.spi_group1 = 0;
        self.spi_edge = 0;
        self.spi_target_mask = @splat(0);

        for (self.spis, 0..) |spi, idx| {
            const bit = @as(u128, 1) << @intCast(idx);
            if (spi.enabled) self.spi_enabled |= bit;
            if (spi.pending) self.spi_pending |= bit;
            if (spi.active) self.spi_active |= bit;
            if (spi.group == 1) self.spi_group1 |= bit;
            if (spi.config & 0b10 != 0) self.spi_edge |= bit;
            self.spi_priority[idx] = spi.priority;
            if (spi.target_cpu < MAX_VCPUS) {
                self.spi_target_mask[spi.target_cpu] |= bit;
            }
        }

        for (self.redists, 0..) |*redist, cpu| {
            redist.sgi_ppi_enabled = 0;
            redist.sgi_ppi_pending = 0;
            redist.sgi_ppi_active = 0;
            redist.sgi_ppi_group1 = 0;
            redist.sgi_ppi_edge = 0;
            for (redist.sgi_ppi, 0..) |irq, idx| {
                const bit = @as(u32, 1) << @intCast(idx);
                if (irq.enabled) redist.sgi_ppi_enabled |= bit;
                if (irq.pending) redist.sgi_ppi_pending |= bit;
                if (irq.active) redist.sgi_ppi_active |= bit;
                if (irq.group == 1) redist.sgi_ppi_group1 |= bit;
                if (irq.config & 0b10 != 0) redist.sgi_ppi_edge |= bit;
                redist.sgi_ppi_priority[idx] = irq.priority;
            }
            self.updateDeliverable(@intCast(cpu));
        }
    }

    /// Set callback for IRQ injection.
    pub fn setInjectCallback(
        self: *Gic,
        callback: *const fn (cpu_id: u8, userdata: ?*anyopaque) void,
        userdata: ?*anyopaque,
    ) void {
        self.inject_irq = callback;
        self.inject_userdata = userdata;
    }

    /// Set callback for EOI notification.
    pub fn setEoiCallback(
        self: *Gic,
        callback: *const fn (cpu_id: u8, intid: u32, userdata: ?*anyopaque) void,
        userdata: ?*anyopaque,
    ) void {
        self.eoi_callback = callback;
        self.eoi_userdata = userdata;
    }

    /// Set an SPI pending (called by devices).
    pub fn setSpiPending(self: *Gic, intid: u32, pending: bool) void {
        if (intid < 32 or intid >= MAX_INTID) {
            log.warn("invalid SPI: {}", .{intid});
            return;
        }

        const idx: u7 = @intCast(intid - 32);
        const bit = @as(u128, 1) << idx;
        const was_pending = (self.spi_pending & bit) != 0;
        if (pending == was_pending) return;

        self.spis[idx].pending = pending;
        if (pending) {
            self.spi_pending |= bit;
        } else {
            self.spi_pending &= ~bit;
        }

        const target_cpu = self.spis[idx].target_cpu;
        self.updateDeliverable(target_cpu);

        // If newly pending and enabled, signal the target CPU
        if (pending and (self.spi_enabled & bit) != 0) {
            self.checkPendingIrq(target_cpu);
        }
    }

    /// BOBRVM_TRACE_GIC=1: log distributor writes.
    fn traceGic() bool {
        const state = trace_gic.load(.acquire);
        if (state != 0) return state == 1;
        const on = std.c.getenv("BOBRVM_TRACE_GIC") != null;
        trace_gic.store(if (on) 1 else 2, .release);
        return on;
    }

    /// Log every SPI the guest enabled or that is pending (debugging aid).
    pub fn dumpState(self: *const Gic) void {
        log.info("GICD_CTLR=0x{x}", .{self.ctlr});
        for (self.spis, 0..) |spi, idx| {
            if (!spi.enabled and !spi.pending) continue;
            log.info("SPI {}: enabled={} pending={} active={} prio=0x{x} cfg={} group={} target_cpu={}", .{
                idx + 32, spi.enabled, spi.pending, spi.active, spi.priority, spi.config, spi.group, spi.target_cpu,
            });
        }
    }

    /// Deliver a Software Generated Interrupt (ICC_SGI1R write).
    /// With all_but_self, targets every CPU except the source; otherwise
    /// targets the CPUs in target_list (affinity 0 bitmap).
    pub fn sendSgi(
        self: *Gic,
        source_cpu: u8,
        intid: u32,
        target_list: u16,
        all_but_self: bool,
    ) void {
        assert(intid < 16);
        assert(source_cpu < self.num_cpus);

        var cpu: u8 = 0;
        while (cpu < self.num_cpus) : (cpu += 1) {
            if (all_but_self) {
                if (cpu == source_cpu) continue;
            } else {
                if (cpu >= 16 or (target_list >> @intCast(cpu)) & 1 == 0) continue;
            }
            self.setPpiPending(cpu, intid, true);
        }
    }

    /// Set a PPI pending (per-CPU).
    pub fn setPpiPending(self: *Gic, cpu_id: u8, intid: u32, pending: bool) void {
        if (cpu_id >= self.num_cpus or intid >= 32) return;

        const redist = &self.redists[cpu_id];
        const bit = @as(u32, 1) << @intCast(intid);
        const was_pending = (redist.sgi_ppi_pending & bit) != 0;
        if (pending == was_pending) return;

        redist.sgi_ppi[intid].pending = pending;
        if (pending) {
            redist.sgi_ppi_pending |= bit;
        } else {
            redist.sgi_ppi_pending &= ~bit;
        }
        self.updateDeliverable(cpu_id);

        if (pending and (redist.sgi_ppi_enabled & bit) != 0) {
            self.checkPendingIrq(cpu_id);
        }
    }

    inline fn deliverableSgiPpiMask(
        self: *const Gic,
        redist: *const RedistState,
        group: ?u1,
    ) u32 {
        const g0_en = (self.ctlr & GICD.CTLR_ENABLE_G0) != 0;
        const g1_en = (self.ctlr & GICD.CTLR_ENABLE_G1NS) != 0;
        const group_mask: u32 = if (group) |g|
            if (g == 0)
                if (g0_en) ~redist.sgi_ppi_group1 else 0
            else if (g1_en) redist.sgi_ppi_group1 else 0
        else if (g0_en and g1_en)
            0xFFFF_FFFF
        else if (g1_en)
            redist.sgi_ppi_group1
        else if (g0_en)
            ~redist.sgi_ppi_group1
        else
            0;
        return redist.sgi_ppi_pending & redist.sgi_ppi_enabled & ~redist.sgi_ppi_active & group_mask;
    }

    inline fn deliverableSpiMask(
        self: *const Gic,
        cpu_id: u8,
        group: ?u1,
    ) u128 {
        const g0_en = (self.ctlr & GICD.CTLR_ENABLE_G0) != 0;
        const g1_en = (self.ctlr & GICD.CTLR_ENABLE_G1NS) != 0;
        const group_mask: u128 = if (group) |g|
            if (g == 0)
                if (g0_en) ~self.spi_group1 else 0
            else if (g1_en) self.spi_group1 else 0
        else if (g0_en and g1_en)
            std.math.maxInt(u128)
        else if (g1_en)
            self.spi_group1
        else if (g0_en)
            ~self.spi_group1
        else
            0;
        return self.spi_pending & self.spi_enabled & ~self.spi_active &
            self.spi_target_mask[cpu_id] & group_mask;
    }

    inline fn updateDeliverable(self: *Gic, cpu_id: u8) void {
        if (cpu_id >= self.num_cpus) return;
        const redist = &self.redists[cpu_id];
        const has = self.deliverableSgiPpiMask(redist, null) != 0 or
            self.deliverableSpiMask(cpu_id, null) != 0;
        redist.deliverable.store(has, .release);
    }

    fn refreshAllDeliverable(self: *Gic) void {
        var cpu: u8 = 0;
        while (cpu < self.num_cpus) : (cpu += 1) {
            self.updateDeliverable(cpu);
        }
    }

    /// Check if any interrupt is pending for a CPU and inject if needed.
    fn checkPendingIrq(self: *Gic, cpu_id: u8) void {
        if (cpu_id >= self.num_cpus) return;
        if (self.redists[cpu_id].deliverable.load(.monotonic)) {
            self.injectIrq(cpu_id);
        }
    }

    fn injectIrq(self: *Gic, cpu_id: u8) void {
        if (self.inject_irq) |cb| {
            cb(cpu_id, self.inject_userdata);
        }
    }

    /// True when any interrupt is pending+enabled+inactive for this CPU
    /// (the state of the CPU's IRQ line). Lock-free O(1) atomic read; safe
    /// to call from vCPU run loops without holding the machine lock.
    pub fn hasDeliverableIrq(self: *const Gic, cpu_id: u8) bool {
        if (cpu_id >= self.num_cpus) return false;
        return self.redists[cpu_id].deliverable.load(.acquire);
    }

    /// Get highest priority pending interrupt for a CPU (for IAR read).
    pub fn ackInterrupt(self: *Gic, cpu_id: u8) u32 {
        return self.ackInterruptFiltered(cpu_id, null, 0xFF);
    }

    /// Get the highest-priority pending interrupt in one group below the priority mask.
    pub fn ackInterruptForGroup(
        self: *Gic,
        cpu_id: u8,
        group: u1,
        priority_mask: u8,
    ) u32 {
        return self.ackInterruptFiltered(cpu_id, group, priority_mask);
    }

    /// Inspect the highest-priority pending interrupt without acknowledging it.
    pub fn peekInterruptForGroup(
        self: *const Gic,
        cpu_id: u8,
        group: u1,
        priority_mask: u8,
    ) u32 {
        return self.highestPendingInterrupt(cpu_id, group, priority_mask);
    }

    fn ackInterruptFiltered(
        self: *Gic,
        cpu_id: u8,
        group: ?u1,
        priority_mask: u8,
    ) u32 {
        const best_intid = self.highestPendingInterrupt(cpu_id, group, priority_mask);

        // Mark as active, clear pending (for edge-triggered)
        if (best_intid < 32) {
            const redist = &self.redists[cpu_id];
            const bit = @as(u32, 1) << @intCast(best_intid);
            const irq = &redist.sgi_ppi[best_intid];
            irq.active = true;
            redist.sgi_ppi_active |= bit;
            if (redist.sgi_ppi_edge & bit != 0) {
                irq.pending = false;
                redist.sgi_ppi_pending &= ~bit;
            }
            self.updateDeliverable(cpu_id);
        } else if (best_intid < MAX_INTID) {
            const idx: u7 = @intCast(best_intid - 32);
            const bit = @as(u128, 1) << idx;
            const spi = &self.spis[idx];
            spi.active = true;
            self.spi_active |= bit;
            if (self.spi_edge & bit != 0) {
                spi.pending = false;
                self.spi_pending &= ~bit;
            }
            self.updateDeliverable(spi.target_cpu);
        }

        return best_intid;
    }

    fn highestPendingInterrupt(
        self: *const Gic,
        cpu_id: u8,
        group: ?u1,
        priority_mask: u8,
    ) u32 {
        if (cpu_id >= self.num_cpus) return 1023;
        if (!self.redists[cpu_id].deliverable.load(.monotonic)) return 1023;

        const redist = &self.redists[cpu_id];
        var sgi_mask = self.deliverableSgiPpiMask(redist, group);
        const spi_mask = self.deliverableSpiMask(cpu_id, group);
        if (sgi_mask == 0 and spi_mask == 0) return 1023;

        var best_intid: u32 = 1023;
        var best_priority = priority_mask;

        // Check SGIs/PPIs in ascending INTID order for strict tie-breaking.
        while (sgi_mask != 0) {
            const bit = @ctz(sgi_mask);
            sgi_mask &= sgi_mask - 1;
            const prio = redist.sgi_ppi_priority[bit];
            if (prio < best_priority) {
                best_priority = prio;
                best_intid = @intCast(bit);
            }
        }

        // Check SPIs split into two native 64-bit masks for fast @ctz.
        var lo: u64 = @truncate(spi_mask);
        while (lo != 0) {
            const bit = @ctz(lo);
            lo &= lo - 1;
            const prio = self.spi_priority[bit];
            if (prio < best_priority) {
                best_priority = prio;
                best_intid = @as(u32, bit) + 32;
            }
        }
        var hi: u64 = @truncate(spi_mask >> 64);
        while (hi != 0) {
            const bit = @ctz(hi);
            hi &= hi - 1;
            const idx: usize = @as(usize, bit) + 64;
            const prio = self.spi_priority[idx];
            if (prio < best_priority) {
                best_priority = prio;
                best_intid = @as(u32, @intCast(idx)) + 32;
            }
        }
        return best_intid;
    }

    fn groupEnabled(self: *const Gic, group: u1) bool {
        const enable = if (group == 0) GICD.CTLR_ENABLE_G0 else GICD.CTLR_ENABLE_G1NS;
        return self.ctlr & enable != 0;
    }

    /// End of interrupt (EOIR write).
    pub fn endInterrupt(self: *Gic, cpu_id: u8, intid: u32) void {
        if (intid >= 1020) return; // Spurious

        if (intid < 32) {
            if (cpu_id < self.num_cpus) {
                const redist = &self.redists[cpu_id];
                redist.sgi_ppi[intid].active = false;
                redist.sgi_ppi_active &= ~(@as(u32, 1) << @intCast(intid));
                self.updateDeliverable(cpu_id);
            }
        } else if (intid < MAX_INTID) {
            const idx: u7 = @intCast(intid - 32);
            self.spis[idx].active = false;
            self.spi_active &= ~(@as(u128, 1) << idx);
            self.updateDeliverable(self.spis[idx].target_cpu);
        }

        if (self.eoi_callback) |cb| {
            cb(cpu_id, intid, self.eoi_userdata);
        }

        // Check for more pending interrupts
        self.checkPendingIrq(cpu_id);
    }

    // =========================================================================
    // MMIO: Distributor (GICD)
    // =========================================================================

    pub fn distRead(self: *Gic, offset: u64, size: u8) u64 {
        // Registers are 32 bits wide; sub-word accesses (Windows programs
        // GICD_IPRIORITYR one byte at a time) read the word and pick the lane.
        const lane: u5 = @intCast((offset & 3) * 8);
        const off: u16 = @truncate(offset & ~@as(u64, 3));

        const reg: u32 = switch (off) {
            GICD.CTLR => self.ctlr | GICD.CTLR_ARE_S | GICD.CTLR_ARE_NS | GICD.CTLR_DS,
            GICD.TYPER => self.readTyper(),
            GICD.IIDR => 0x0100_043B, // ARM GICv3
            GICD.TYPER2 => 0,
            GICD.PIDR2 => 0x3B, // GICv3

            // IGROUPR: 1 bit per interrupt
            GICD.IGROUPR...GICD.IGROUPR + 0x7C => self.readBitmap(off, GICD.IGROUPR, .group),
            // ISENABLER/ICENABLER
            GICD.ISENABLER...GICD.ISENABLER + 0x7C => self.readBitmap(off, GICD.ISENABLER, .enabled),
            GICD.ICENABLER...GICD.ICENABLER + 0x7C => self.readBitmap(off, GICD.ICENABLER, .enabled),
            // ISPENDR/ICPENDR
            GICD.ISPENDR...GICD.ISPENDR + 0x7C => self.readBitmap(off, GICD.ISPENDR, .pending),
            GICD.ICPENDR...GICD.ICPENDR + 0x7C => self.readBitmap(off, GICD.ICPENDR, .pending),
            // ISACTIVER/ICACTIVER
            GICD.ISACTIVER...GICD.ISACTIVER + 0x7C => self.readBitmap(off, GICD.ISACTIVER, .active),
            GICD.ICACTIVER...GICD.ICACTIVER + 0x7C => self.readBitmap(off, GICD.ICACTIVER, .active),

            // IPRIORITYR: 8 bits per interrupt
            GICD.IPRIORITYR...GICD.IPRIORITYR + 0x3FC => self.readPriority(off - GICD.IPRIORITYR),

            // ICFGR: 2 bits per interrupt
            GICD.ICFGR...GICD.ICFGR + 0xFC => self.readConfig(off - GICD.ICFGR),

            else => 0,
        };
        if (size >= 4) return reg;
        return (@as(u64, reg) >> lane) & accessMask(size);
    }

    pub fn distWrite(self: *Gic, offset: u64, size: u8, value: u64) void {
        if (traceGic()) log.debug("GICD write off=0x{x} size={} value=0x{x}", .{ offset, size, value });
        // Sub-word writes only touch their lane (see distRead); the byte
        // mask keeps a one-byte GICD_IPRIORITYR write from clobbering the
        // three neighbouring interrupts' priorities.
        const lane: u5 = @intCast((offset & 3) * 8);
        const off: u16 = @truncate(offset & ~@as(u64, 3));
        const val: u32 = if (size >= 4) @truncate(value) else @truncate((value & accessMask(size)) << lane);
        const byte_mask = laneByteMask(offset, size);

        switch (off) {
            GICD.CTLR => {
                // Single security state without legacy support: ARE and DS
                // are RAO/WI (as in QEMU's GICv3), only the group enables
                // are guest-controlled.
                self.ctlr = (val & (GICD.CTLR_ENABLE_G0 | GICD.CTLR_ENABLE_G1NS | GICD.CTLR_ENABLE_G1S)) |
                    GICD.CTLR_ARE_S | GICD.CTLR_ARE_NS | GICD.CTLR_DS;
                self.refreshAllDeliverable();
                log.debug("GICD_CTLR = 0x{x}", .{self.ctlr});
            },
            GICD.SETSPI_NSR => self.setSpiPending(val & 0x3FF, true),
            GICD.CLRSPI_NSR => self.setSpiPending(val & 0x3FF, false),

            // IGROUPR
            GICD.IGROUPR...GICD.IGROUPR + 0x7C => self.writeBitmap(off, GICD.IGROUPR, val, .group),
            // ISENABLER
            GICD.ISENABLER...GICD.ISENABLER + 0x7C => self.writeBitmapSet(off, GICD.ISENABLER, val, .enabled),
            // ICENABLER
            GICD.ICENABLER...GICD.ICENABLER + 0x7C => self.writeBitmapClear(off, GICD.ICENABLER, val, .enabled),
            // ISPENDR
            GICD.ISPENDR...GICD.ISPENDR + 0x7C => self.writeBitmapSet(off, GICD.ISPENDR, val, .pending),
            // ICPENDR
            GICD.ICPENDR...GICD.ICPENDR + 0x7C => self.writeBitmapClear(off, GICD.ICPENDR, val, .pending),
            // ISACTIVER
            GICD.ISACTIVER...GICD.ISACTIVER + 0x7C => self.writeBitmapSet(off, GICD.ISACTIVER, val, .active),
            // ICACTIVER
            GICD.ICACTIVER...GICD.ICACTIVER + 0x7C => self.writeBitmapClear(off, GICD.ICACTIVER, val, .active),

            // IPRIORITYR
            GICD.IPRIORITYR...GICD.IPRIORITYR + 0x3FC => self.writePriority(off - GICD.IPRIORITYR, val, byte_mask),

            // ICFGR
            GICD.ICFGR...GICD.ICFGR + 0xFC => self.writeConfig(off - GICD.ICFGR, val),

            else => {},
        }
    }

    fn readTyper(self: *const Gic) u32 {
        _ = self;
        // ITLinesNumber = (max INTID + 1) / 32 - 1 for 32 SGI/PPIs + MAX_SPI.
        const it_lines: u32 = (32 + MAX_SPI) / 32 - 1;
        // No1N=1, A3V=1, IDbits=0xF (16-bit INTIDs); CPUNumber is 0 under
        // affinity routing; SecurityExtn, LPIS, MBIS, DVIS = 0.
        const no_1n: u32 = 1 << 25;
        const a3v: u32 = 1 << 24;
        const id_bits: u32 = 0xF << 19;
        return no_1n | a3v | id_bits | it_lines;
    }

    const BitmapField = enum { enabled, pending, active, group };

    /// Value mask for a 1/2/4-byte MMIO access.
    fn accessMask(size: u8) u64 {
        return switch (size) {
            1 => 0xFF,
            2 => 0xFFFF,
            else => 0xFFFF_FFFF,
        };
    }

    /// Which bytes of the 32-bit register a sub-word access covers.
    fn laneByteMask(offset: u64, size: u8) u4 {
        if (size >= 4) return 0xF;
        const bytes: u4 = @truncate((@as(u8, 1) << @intCast(size)) - 1);
        return bytes << @intCast(offset & 3);
    }

    fn readBitmap(self: *const Gic, offset: u16, base: u16, field: BitmapField) u32 {
        const reg_idx = (offset - base) / 4;
        if (reg_idx == 0) return 0; // SGIs/PPIs handled by redistributor
        const spi_word = reg_idx - 1;
        if (spi_word >= MAX_SPI / 32) return 0;

        const mask: u128 = switch (field) {
            .enabled => self.spi_enabled,
            .pending => self.spi_pending,
            .active => self.spi_active,
            .group => self.spi_group1,
        };
        return @truncate(mask >> @intCast(spi_word * 32));
    }

    fn writeBitmap(self: *Gic, offset: u16, base: u16, value: u32, field: BitmapField) void {
        const reg_idx = (offset - base) / 4;
        if (reg_idx == 0) return;
        const spi_word = reg_idx - 1;
        if (spi_word >= MAX_SPI / 32) return;
        const shift: u7 = @intCast(spi_word * 32);

        if (field == .group) {
            const word_mask = @as(u128, 0xFFFF_FFFF) << shift;
            self.spi_group1 = (self.spi_group1 & ~word_mask) | (@as(u128, value) << shift);
            const start_idx: usize = @as(usize, spi_word) * 32;
            for (0..32) |i| {
                self.spis[start_idx + i].group = @truncate(value >> @intCast(i));
            }
            self.refreshAllDeliverable();
        }
    }

    fn writeBitmapSet(self: *Gic, offset: u16, base: u16, value: u32, field: BitmapField) void {
        const reg_idx = (offset - base) / 4;
        if (reg_idx == 0) return;
        const spi_word = reg_idx - 1;
        if (spi_word >= MAX_SPI / 32) return;
        if (value == 0) return;

        const shift: u7 = @intCast(spi_word * 32);
        const bits = @as(u128, value) << shift;
        switch (field) {
            .enabled => self.spi_enabled |= bits,
            .pending => self.spi_pending |= bits,
            .active => self.spi_active |= bits,
            .group => return,
        }

        const start_idx: usize = @as(usize, spi_word) * 32;
        var rem = value;
        while (rem != 0) {
            const i = @ctz(rem);
            rem &= rem - 1;
            const spi = &self.spis[start_idx + i];
            switch (field) {
                .enabled => spi.enabled = true,
                .pending => spi.pending = true,
                .active => spi.active = true,
                .group => unreachable,
            }
        }

        self.refreshAllDeliverable();

        // A pending interrupt may have just become deliverable
        // (e.g. device set pending before the guest enabled the line).
        if (field == .enabled or field == .pending) {
            var cpu: u8 = 0;
            while (cpu < self.num_cpus) : (cpu += 1) self.checkPendingIrq(cpu);
        }
    }

    fn writeBitmapClear(self: *Gic, offset: u16, base: u16, value: u32, field: BitmapField) void {
        const reg_idx = (offset - base) / 4;
        if (reg_idx == 0) return;
        const spi_word = reg_idx - 1;
        if (spi_word >= MAX_SPI / 32) return;
        if (value == 0) return;

        const shift: u7 = @intCast(spi_word * 32);
        const bits = @as(u128, value) << shift;
        switch (field) {
            .enabled => self.spi_enabled &= ~bits,
            .pending => self.spi_pending &= ~bits,
            .active => self.spi_active &= ~bits,
            .group => return,
        }

        const start_idx: usize = @as(usize, spi_word) * 32;
        var rem = value;
        while (rem != 0) {
            const i = @ctz(rem);
            rem &= rem - 1;
            const spi = &self.spis[start_idx + i];
            switch (field) {
                .enabled => spi.enabled = false,
                .pending => spi.pending = false,
                .active => spi.active = false,
                .group => unreachable,
            }
        }

        self.refreshAllDeliverable();
    }

    fn readPriority(self: *const Gic, offset: u16) u32 {
        const start_intid = offset;
        var result: u32 = 0;

        var i: u8 = 0;
        while (i < 4) : (i += 1) {
            const intid = start_intid + i;
            const priority: u8 = if (intid < 32)
                0xA0 // Default for SGI/PPI
            else if (intid < MAX_INTID)
                self.spi_priority[intid - 32]
            else
                0xFF;

            result |= @as(u32, priority) << (@as(u5, @intCast(i)) * 8);
        }

        return result;
    }

    fn writePriority(self: *Gic, offset: u16, value: u32, byte_mask: u4) void {
        const start_intid = offset;

        var i: u8 = 0;
        while (i < 4) : (i += 1) {
            const intid = start_intid + i;
            if (intid < 32 or intid >= MAX_INTID) continue;
            if (byte_mask & (@as(u4, 1) << @intCast(i)) == 0) continue;

            const priority: u8 = @truncate(value >> (@as(u5, @intCast(i)) * 8));
            self.spis[intid - 32].priority = priority;
            self.spi_priority[intid - 32] = priority;
        }
    }

    fn readConfig(self: *const Gic, offset: u16) u32 {
        const start_intid = (offset / 4) * 16;
        var result: u32 = 0;

        var i: u5 = 0;
        while (i < 16) : (i += 1) {
            const intid = start_intid + i;
            const config: u2 = if (intid < 32)
                0
            else if (intid < MAX_INTID)
                self.spis[intid - 32].config
            else
                0;

            result |= @as(u32, config) << (@as(u5, @intCast(i)) * 2);
        }

        return result;
    }

    fn writeConfig(self: *Gic, offset: u16, value: u32) void {
        const start_intid = (offset / 4) * 16;

        var i: u5 = 0;
        while (i < 16) : (i += 1) {
            const intid = start_intid + i;
            if (intid < 32 or intid >= MAX_INTID) continue;

            const idx: u7 = @intCast(intid - 32);
            const config: u2 = @truncate(value >> (@as(u5, @intCast(i)) * 2));
            const masked = config & 0b10;
            self.spis[idx].config = masked;
            const bit = @as(u128, 1) << idx;
            if (masked != 0) {
                self.spi_edge |= bit;
            } else {
                self.spi_edge &= ~bit;
            }
        }
    }

    // =========================================================================
    // MMIO: Redistributor (GICR)
    // =========================================================================

    pub fn redistRead(self: *Gic, offset: u64, size: u8) u64 {
        const reg = self.redistReadWord(offset & ~@as(u64, 3));
        if (size >= 4) return reg;
        const lane: u5 = @intCast((offset & 3) * 8);
        return (reg >> lane) & accessMask(size);
    }

    fn redistReadWord(self: *Gic, offset: u64) u64 {
        // Determine which CPU's redistributor
        const cpu_index = offset / GICR_FRAME_SIZE;
        if (cpu_index >= self.num_cpus) return 0;
        const cpu_id: u8 = @intCast(cpu_index);

        const frame_offset: u32 = @intCast(offset % GICR_FRAME_SIZE);
        const is_sgi_frame = frame_offset >= GICR.SGI_OFFSET;
        const reg_offset: u16 = @truncate(if (is_sgi_frame) frame_offset - GICR.SGI_OFFSET else frame_offset);

        const redist = &self.redists[cpu_id];

        if (is_sgi_frame) {
            // SGI_base frame
            return switch (reg_offset) {
                GICR.IGROUPR0 => self.redistReadBitmap(redist, .group),
                GICR.ISENABLER0, GICR.ICENABLER0 => self.redistReadBitmap(redist, .enabled),
                GICR.ISPENDR0, GICR.ICPENDR0 => self.redistReadBitmap(redist, .pending),
                GICR.ISACTIVER0, GICR.ICACTIVER0 => self.redistReadBitmap(redist, .active),
                GICR.IPRIORITYR...GICR.IPRIORITYR + 0x1F => self.redistReadPriority(redist, reg_offset - GICR.IPRIORITYR),
                GICR.ICFGR0 => self.redistReadConfig(redist, 0),
                GICR.ICFGR1 => self.redistReadConfig(redist, 16),
                else => 0,
            };
        } else {
            // RD_base frame
            return switch (reg_offset) {
                GICR.CTLR => 0,
                GICR.IIDR => 0x0100_043B,
                GICR.TYPER => self.redistReadTyper(cpu_id),
                GICR.TYPER + 4 => self.redistReadTyper(cpu_id) >> 32,
                GICR.WAKER => redist.waker,
                GICR.PIDR2 => 0x3B,
                else => 0,
            };
        }
    }

    pub fn redistWrite(self: *Gic, offset: u64, size: u8, value: u64) void {
        const cpu_index = offset / GICR_FRAME_SIZE;
        if (cpu_index >= self.num_cpus) return;
        const cpu_id: u8 = @intCast(cpu_index);

        const lane: u5 = @intCast((offset & 3) * 8);
        const frame_offset: u32 = @intCast((offset & ~@as(u64, 3)) % GICR_FRAME_SIZE);
        const is_sgi_frame = frame_offset >= GICR.SGI_OFFSET;
        const reg_offset: u16 = @truncate(if (is_sgi_frame) frame_offset - GICR.SGI_OFFSET else frame_offset);
        const val: u32 = if (size >= 4) @truncate(value) else @truncate((value & accessMask(size)) << lane);
        const byte_mask = laneByteMask(offset, size);

        const redist = &self.redists[cpu_id];

        if (is_sgi_frame) {
            switch (reg_offset) {
                GICR.IGROUPR0 => {
                    self.redistWriteBitmap(redist, val, .group);
                    self.updateDeliverable(cpu_id);
                },
                GICR.ISENABLER0 => {
                    self.redistWriteBitmapSet(redist, val, .enabled);
                    self.updateDeliverable(cpu_id);
                },
                GICR.ICENABLER0 => {
                    self.redistWriteBitmapClear(redist, val, .enabled);
                    self.updateDeliverable(cpu_id);
                },
                GICR.ISPENDR0 => {
                    self.redistWriteBitmapSet(redist, val, .pending);
                    self.updateDeliverable(cpu_id);
                },
                GICR.ICPENDR0 => {
                    self.redistWriteBitmapClear(redist, val, .pending);
                    self.updateDeliverable(cpu_id);
                },
                GICR.ISACTIVER0 => {
                    self.redistWriteBitmapSet(redist, val, .active);
                    self.updateDeliverable(cpu_id);
                },
                GICR.ICACTIVER0 => {
                    self.redistWriteBitmapClear(redist, val, .active);
                    self.updateDeliverable(cpu_id);
                },
                GICR.IPRIORITYR...GICR.IPRIORITYR + 0x1F => self.redistWritePriority(redist, reg_offset - GICR.IPRIORITYR, val, byte_mask),
                GICR.ICFGR0 => self.redistWriteConfig(redist, 0, val),
                GICR.ICFGR1 => self.redistWriteConfig(redist, 16, val),
                else => {},
            }
        } else {
            switch (reg_offset) {
                GICR.WAKER => {
                    // When ProcessorSleep is cleared, clear ChildrenAsleep
                    if ((val & GICR.WAKER_PROCESSOR_SLEEP) == 0) {
                        redist.waker = val & ~GICR.WAKER_CHILDREN_ASLEEP;
                    } else {
                        redist.waker = val | GICR.WAKER_CHILDREN_ASLEEP;
                    }
                    log.debug("CPU{} GICR_WAKER = 0x{x}", .{ cpu_id, redist.waker });
                },
                else => {},
            }
        }
    }

    fn redistReadTyper(self: *const Gic, cpu_id: u8) u64 {
        // Affinity: cpu_id in Aff0
        var typer: u64 = @as(u64, cpu_id) << 32;

        // Processor number
        typer |= @as(u64, cpu_id) << 8;

        // Last redistributor flag
        if (cpu_id == self.num_cpus - 1) {
            typer |= GICR.TYPER_LAST;
        }

        return typer;
    }

    fn redistReadBitmap(self: *const Gic, redist: *const RedistState, field: BitmapField) u32 {
        _ = self;
        return switch (field) {
            .enabled => redist.sgi_ppi_enabled,
            .pending => redist.sgi_ppi_pending,
            .active => redist.sgi_ppi_active,
            .group => redist.sgi_ppi_group1,
        };
    }

    fn redistWriteBitmap(self: *Gic, redist: *RedistState, value: u32, field: BitmapField) void {
        _ = self;
        if (field == .group) {
            redist.sgi_ppi_group1 = value;
            for (&redist.sgi_ppi, 0..) |*irq, i| {
                irq.group = @truncate(value >> @intCast(i));
            }
        }
    }

    fn redistWriteBitmapSet(self: *Gic, redist: *RedistState, value: u32, field: BitmapField) void {
        _ = self;
        if (value == 0) return;
        switch (field) {
            .enabled => redist.sgi_ppi_enabled |= value,
            .pending => redist.sgi_ppi_pending |= value,
            .active => redist.sgi_ppi_active |= value,
            .group => return,
        }
        var rem = value;
        while (rem != 0) {
            const i = @ctz(rem);
            rem &= rem - 1;
            const irq = &redist.sgi_ppi[i];
            switch (field) {
                .enabled => irq.enabled = true,
                .pending => irq.pending = true,
                .active => irq.active = true,
                .group => unreachable,
            }
        }
    }

    fn redistWriteBitmapClear(self: *Gic, redist: *RedistState, value: u32, field: BitmapField) void {
        _ = self;
        if (value == 0) return;
        switch (field) {
            .enabled => redist.sgi_ppi_enabled &= ~value,
            .pending => redist.sgi_ppi_pending &= ~value,
            .active => redist.sgi_ppi_active &= ~value,
            .group => return,
        }
        var rem = value;
        while (rem != 0) {
            const i = @ctz(rem);
            rem &= rem - 1;
            const irq = &redist.sgi_ppi[i];
            switch (field) {
                .enabled => irq.enabled = false,
                .pending => irq.pending = false,
                .active => irq.active = false,
                .group => unreachable,
            }
        }
    }

    fn redistReadPriority(self: *const Gic, redist: *const RedistState, offset: u16) u32 {
        _ = self;
        var result: u32 = 0;

        var i: u8 = 0;
        while (i < 4) : (i += 1) {
            const intid = offset + i;
            if (intid >= 32) break;
            result |= @as(u32, redist.sgi_ppi_priority[intid]) << (@as(u5, @intCast(i)) * 8);
        }

        return result;
    }

    fn redistWritePriority(self: *Gic, redist: *RedistState, offset: u16, value: u32, byte_mask: u4) void {
        _ = self;
        var i: u8 = 0;
        while (i < 4) : (i += 1) {
            const intid = offset + i;
            if (intid >= 32) break;
            if (byte_mask & (@as(u4, 1) << @intCast(i)) == 0) continue;
            const prio: u8 = @truncate(value >> (@as(u5, @intCast(i)) * 8));
            redist.sgi_ppi[intid].priority = prio;
            redist.sgi_ppi_priority[intid] = prio;
        }
    }

    fn redistReadConfig(self: *const Gic, redist: *const RedistState, start: u8) u32 {
        _ = self;
        var result: u32 = 0;

        var i: u5 = 0;
        while (i < 16) : (i += 1) {
            const intid = start + i;
            if (intid >= 32) break;
            result |= @as(u32, redist.sgi_ppi[intid].config) << (i * 2);
        }

        return result;
    }

    fn redistWriteConfig(self: *Gic, redist: *RedistState, start: u8, value: u32) void {
        _ = self;
        var i: u5 = 0;
        while (i < 16) : (i += 1) {
            const intid = start + i;
            if (intid >= 32) break;
            if (intid < 16) continue;
            const config: u2 = @truncate(value >> (i * 2));
            const masked = config & 0b10;
            redist.sgi_ppi[intid].config = masked;
            const bit = @as(u32, 1) << @intCast(intid);
            if (masked != 0) {
                redist.sgi_ppi_edge |= bit;
            } else {
                redist.sgi_ppi_edge &= ~bit;
            }
        }
    }
};

// =============================================================================
// Tests
// =============================================================================

test "Gic init/deinit" {
    const gic = try Gic.init(std.testing.allocator, 2);
    defer gic.deinit();

    try std.testing.expectEqual(@as(u8, 2), gic.num_cpus);
}

test "Gic SPI pending" {
    const gic = try Gic.init(std.testing.allocator, 1);
    defer gic.deinit();

    // Enable SPI 33 (index 1) with a non-default priority
    gic.spis[1].enabled = true;
    gic.spis[1].target_cpu = 0;
    gic.spis[1].priority = 0x80; // Mid-level priority
    gic.rebuildMasks();
    gic.distWrite(GICD.CTLR, 4, GICD.CTLR_ENABLE_G1NS);

    // Set pending
    gic.setSpiPending(33, true);
    try std.testing.expect(gic.spis[1].pending);

    // Acknowledge
    const intid = gic.ackInterrupt(0);
    try std.testing.expectEqual(@as(u32, 33), intid);
    try std.testing.expect(gic.spis[1].active);
}

test "Gic distributor reports affinity routing and a single security state" {
    const gic = try Gic.init(std.testing.allocator, 2);
    defer gic.deinit();

    const ctlr = gic.distRead(GICD.CTLR, 4);
    try std.testing.expect(ctlr & GICD.CTLR_ARE_NS != 0);
    try std.testing.expect(ctlr & GICD.CTLR_DS != 0);
    // An OS clearing everything (EDK2 at ExitBootServices) cannot drop ARE.
    gic.distWrite(GICD.CTLR, 4, 0);
    try std.testing.expect(gic.distRead(GICD.CTLR, 4) & GICD.CTLR_ARE_NS != 0);
    try std.testing.expect(gic.distRead(GICD.CTLR, 4) & GICD.CTLR_ENABLE_G1NS == 0);

    const typer = gic.distRead(GICD.TYPER, 4);
    try std.testing.expectEqual(@as(u64, 0xF), (typer >> 19) & 0x1F); // IDbits
    try std.testing.expectEqual(@as(u64, (32 + MAX_SPI) / 32 - 1), typer & 0x1F);
}

test "Gic distributor enables gate their matching interrupt groups" {
    const gic = try Gic.init(std.testing.allocator, 1);
    defer gic.deinit();

    gic.distWrite(GICD.ISENABLER + 4, 4, 1);
    gic.distWrite(GICD.IPRIORITYR + 32, 4, 0x80);
    gic.setSpiPending(32, true);
    gic.distWrite(GICD.CTLR, 4, GICD.CTLR_ENABLE_G0);

    try std.testing.expect(!gic.hasDeliverableIrq(0));
    try std.testing.expectEqual(@as(u32, 1023), gic.ackInterruptForGroup(0, 1, 0xFF));

    gic.distWrite(GICD.CTLR, 4, GICD.CTLR_ENABLE_G1NS);
    try std.testing.expect(gic.hasDeliverableIrq(0));
    try std.testing.expectEqual(@as(u32, 32), gic.ackInterruptForGroup(0, 1, 0xFF));
}

test "Gic interrupt configuration uses the architectural edge bit" {
    const gic = try Gic.init(std.testing.allocator, 1);
    defer gic.deinit();

    gic.distWrite(GICD.CTLR, 4, GICD.CTLR_ENABLE_G1NS);
    gic.distWrite(GICD.ISENABLER + 4, 4, 1);
    gic.distWrite(GICD.IPRIORITYR + 32, 4, 0x80);
    gic.distWrite(GICD.ICFGR + 8, 4, 0b10);
    gic.setSpiPending(32, true);

    try std.testing.expectEqual(@as(u32, 32), gic.ackInterruptForGroup(0, 1, 0xFF));
    try std.testing.expectEqual(@as(u64, 0), gic.distRead(GICD.ISPENDR + 4, 4) & 1);
    gic.endInterrupt(0, 32);

    gic.distWrite(GICD.ICFGR + 8, 4, 0b01);
    try std.testing.expectEqual(@as(u64, 0), gic.distRead(GICD.ICFGR + 8, 4) & 0b11);
    gic.setSpiPending(32, true);
    try std.testing.expectEqual(@as(u32, 32), gic.ackInterruptForGroup(0, 1, 0xFF));
    try std.testing.expectEqual(@as(u64, 1), gic.distRead(GICD.ISPENDR + 4, 4) & 1);
}

test "Gic priority registers honour byte-sized accesses" {
    const gic = try Gic.init(std.testing.allocator, 2);
    defer gic.deinit();

    // Windows programs GICD_IPRIORITYR one byte per interrupt.
    gic.distWrite(GICD.IPRIORITYR + 80, 4, 0x8080_8080);
    gic.distWrite(GICD.IPRIORITYR + 83, 1, 0xFFFF_FF40); // upper bits are register junk
    gic.distWrite(GICD.IPRIORITYR + 81, 1, 0xFFFF_FF70);
    try std.testing.expectEqual(@as(u8, 0x80), gic.spis[80 - 32].priority);
    try std.testing.expectEqual(@as(u8, 0x70), gic.spis[81 - 32].priority);
    try std.testing.expectEqual(@as(u8, 0x80), gic.spis[82 - 32].priority);
    try std.testing.expectEqual(@as(u8, 0x40), gic.spis[83 - 32].priority);
    try std.testing.expectEqual(@as(u64, 0x40), gic.distRead(GICD.IPRIORITYR + 83, 1));
    try std.testing.expectEqual(@as(u64, 0x4080), gic.distRead(GICD.IPRIORITYR + 82, 2));
    try std.testing.expectEqual(@as(u64, 0x4080_7080), gic.distRead(GICD.IPRIORITYR + 80, 4));

    // Same for the redistributor's SGI/PPI priorities.
    const sgi_base = GICR.SGI_OFFSET + GICR.IPRIORITYR;
    gic.redistWrite(sgi_base + 24, 4, 0xA0A0_A0A0);
    gic.redistWrite(sgi_base + 27, 1, 0x20);
    try std.testing.expectEqual(@as(u8, 0xA0), gic.redists[0].sgi_ppi[26].priority);
    try std.testing.expectEqual(@as(u8, 0x20), gic.redists[0].sgi_ppi[27].priority);
    try std.testing.expectEqual(@as(u64, 0x20), gic.redistRead(sgi_base + 27, 1));
}

test "Gic redistributor rejects offsets outside the configured CPUs" {
    const gic = try Gic.init(std.testing.allocator, 2);
    defer gic.deinit();

    try std.testing.expectEqual(
        @as(u64, 0),
        gic.redistRead(std.math.maxInt(u64), 4),
    );
    gic.redistWrite(std.math.maxInt(u64), 4, std.math.maxInt(u64));

    try std.testing.expectEqual(
        @as(u64, GICR.WAKER_CHILDREN_ASLEEP),
        gic.redistRead(GICR.WAKER, 4),
    );
}

test "Gic bitmasks preserve priority order, tie-breaking, and multi-CPU SPI routing" {
    const gic = try Gic.init(std.testing.allocator, 4);
    defer gic.deinit();

    // Verify RedistState cache-line alignment prevents false sharing.
    try std.testing.expect(@alignOf(RedistState) >= std.atomic.cache_line);
    try std.testing.expect(@sizeOf(RedistState) % std.atomic.cache_line == 0);

    gic.distWrite(GICD.CTLR, 4, GICD.CTLR_ENABLE_G1NS | GICD.CTLR_ENABLE_G0);
    // Route SPI 100 (hi u64 half) to CPU 2 and SPI 40/45 (lo u64 half) to CPU 0.
    gic.spis[100 - 32].target_cpu = 2;
    gic.rebuildMasks();

    // Enable SPI 40, 45, 100.
    gic.distWrite(GICD.ISENABLER + 4, 4, (1 << 8) | (1 << 13));
    gic.distWrite(GICD.ISENABLER + 12, 4, 1 << 4);
    // Same priority on 40 and 45 (lowest INTID must win), higher priority (lower num) on 100.
    gic.distWrite(GICD.IPRIORITYR + 40, 1, 0x60);
    gic.distWrite(GICD.IPRIORITYR + 45, 1, 0x60);
    gic.distWrite(GICD.IPRIORITYR + 100, 1, 0x30);
    // Make SPI 40 edge-triggered, SPI 45 level-triggered.
    gic.distWrite(GICD.ICFGR + 10, 2, 0b10 << 0);

    try std.testing.expect(!gic.hasDeliverableIrq(0));
    try std.testing.expect(!gic.hasDeliverableIrq(2));

    gic.setSpiPending(45, true);
    gic.setSpiPending(40, true);
    gic.setSpiPending(100, true);

    try std.testing.expect(gic.hasDeliverableIrq(0));
    try std.testing.expect(!gic.hasDeliverableIrq(1));
    try std.testing.expect(gic.hasDeliverableIrq(2));

    // CPU 0 gets 40 first (tie-break), edge clears pending; next ack gets 45.
    try std.testing.expectEqual(@as(u32, 40), gic.ackInterruptForGroup(0, 1, 0xFF));
    try std.testing.expectEqual(@as(u64, 0), gic.distRead(GICD.ISPENDR + 4, 4) & (1 << 8));
    try std.testing.expect(gic.hasDeliverableIrq(0));
    try std.testing.expectEqual(@as(u32, 45), gic.ackInterruptForGroup(0, 1, 0xFF));
    try std.testing.expect(!gic.hasDeliverableIrq(0));

    // CPU 2 gets SPI 100 (high u64 word).
    try std.testing.expectEqual(@as(u32, 100), gic.ackInterruptForGroup(2, 1, 0xFF));
    try std.testing.expect(!gic.hasDeliverableIrq(2));
    // Level-triggered 100 becomes deliverable again on EOI while still pending.
    gic.endInterrupt(2, 100);
    try std.testing.expect(gic.hasDeliverableIrq(2));
    gic.setSpiPending(100, false);
    try std.testing.expect(!gic.hasDeliverableIrq(2));
}
