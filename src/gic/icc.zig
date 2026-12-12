//! Emulates the trapped GICv3 CPU interface system registers.

const std = @import("std");
const assert = @import("../quirks.zig").inlineAssert;
const gic_module = @import("main.zig");
const Gic = gic_module.Gic;

const log = std.log.scoped(.icc);
const CTLR_EOI_MODE: u32 = 1 << 1;

/// ICC system-register encodings in `(Op0, Op1, CRn, CRm, Op2)` form.
pub const Reg = struct {
    pub const PMR: u32 = encode(3, 0, 4, 6, 0);
    pub const IAR0: u32 = encode(3, 0, 12, 8, 0);
    pub const IAR1: u32 = encode(3, 0, 12, 12, 0);
    pub const EOIR0: u32 = encode(3, 0, 12, 8, 1);
    pub const EOIR1: u32 = encode(3, 0, 12, 12, 1);
    pub const HPPIR0: u32 = encode(3, 0, 12, 8, 2);
    pub const HPPIR1: u32 = encode(3, 0, 12, 12, 2);
    pub const BPR0: u32 = encode(3, 0, 12, 8, 3);
    pub const BPR1: u32 = encode(3, 0, 12, 12, 3);
    pub const CTLR: u32 = encode(3, 0, 12, 12, 4);
    pub const SRE: u32 = encode(3, 0, 12, 12, 5);
    pub const IGRPEN0: u32 = encode(3, 0, 12, 12, 6);
    pub const IGRPEN1: u32 = encode(3, 0, 12, 12, 7);
    pub const SGI1R: u32 = encode(3, 0, 12, 11, 5);
    pub const SGI0R: u32 = encode(3, 0, 12, 11, 7);
    pub const DIR: u32 = encode(3, 0, 12, 11, 1);
    pub const RPR: u32 = encode(3, 0, 12, 11, 3);

    fn encode(op0: u32, op1: u32, crn: u32, crm: u32, op2: u32) u32 {
        return (op0 << 14) | (op1 << 11) | (crn << 7) | (crm << 3) | op2;
    }
};

/// Per-CPU ICC state, cache-line aligned to prevent false sharing across vCPUs.
pub const IccState = struct {
    /// Priority Mask (0xFF = all interrupts enabled).
    pmr: u8 align(std.atomic.cache_line) = 0xFF,

    /// Binary Point Register (preemption grouping).
    bpr0: u8 = 0,
    bpr1: u8 = 0,

    /// Group enables.
    igrpen0: bool = false,
    igrpen1: bool = false,

    ctlr: u32 = 0,

    /// Running priority (lowest active interrupt priority).
    running_priority: u8 = 0xFF,
};

/// ICC register handler.
pub const IccHandler = struct {
    gic: *Gic,
    states: []IccState,

    const alloc_align = std.mem.Alignment.fromByteUnits(
        @max(@alignOf(IccHandler), @alignOf(IccState)),
    );

    pub fn init(allocator: std.mem.Allocator, gic: *Gic, num_cpus: u8) !*IccHandler {
        assert(num_cpus > 0);
        assert(num_cpus <= gic_module.MAX_VCPUS);

        const states_offset = std.mem.alignForward(
            usize,
            @sizeOf(IccHandler),
            @alignOf(IccState),
        );
        const allocation_len = states_offset + @sizeOf(IccState) * @as(usize, num_cpus);
        const allocation = try allocator.alignedAlloc(u8, alloc_align, allocation_len);

        const handler: *IccHandler = @ptrCast(@alignCast(allocation.ptr));
        const states_ptr: [*]IccState = @ptrCast(
            @alignCast(allocation.ptr + states_offset),
        );

        handler.* = .{
            .gic = gic,
            .states = states_ptr[0..num_cpus],
        };

        for (handler.states) |*state| {
            state.* = .{};
        }

        return handler;
    }

    pub fn deinit(self: *IccHandler, allocator: std.mem.Allocator) void {
        assert(self.states.len > 0);
        assert(self.states.len <= gic_module.MAX_VCPUS);

        const states_offset = std.mem.alignForward(
            usize,
            @sizeOf(IccHandler),
            @alignOf(IccState),
        );
        const allocation_len = states_offset + @sizeOf(IccState) * self.states.len;
        const allocation_ptr: [*]align(alloc_align.toByteUnits()) u8 = @ptrCast(@alignCast(self));
        allocator.free(allocation_ptr[0..allocation_len]);
    }

    /// Decode ISS from MSR/MRS trap and extract register encoding.
    /// ISS format: [24:22]=Op0, [21:19]=Op2, [18:16]=Op1, [15:12]=CRn, [11:8]=Rt, [4:1]=CRm, [0]=direction
    pub fn decodeIss(iss: u32) struct { reg: u32, rt: u5, is_read: bool } {
        const op0: u32 = (iss >> 20) & 0x3;
        const op2: u32 = (iss >> 17) & 0x7;
        const op1: u32 = (iss >> 14) & 0x7;
        const crn: u32 = (iss >> 10) & 0xF;
        const rt: u5 = @truncate((iss >> 5) & 0x1F);
        const crm: u32 = (iss >> 1) & 0xF;
        const is_read = (iss & 1) == 1;

        const reg = (op0 << 14) | (op1 << 11) | (crn << 7) | (crm << 3) | op2;

        return .{ .reg = reg, .rt = rt, .is_read = is_read };
    }

    /// Returns true if accessing `reg` touches shared `Gic` distributor or
    /// redistributor state and therefore requires holding `machine_lock`.
    /// Registers that only touch per-CPU `IccState` are lock-free.
    pub fn needsSharedLock(reg: u32, is_read: bool) bool {
        return if (is_read) switch (reg) {
            Reg.IAR0, Reg.IAR1, Reg.HPPIR0, Reg.HPPIR1 => true,
            else => false,
        } else switch (reg) {
            Reg.EOIR0, Reg.EOIR1, Reg.SGI0R, Reg.SGI1R, Reg.DIR => true,
            else => false,
        };
    }

    /// Handle ICC register read.
    pub fn read(self: *IccHandler, cpu_id: u8, reg: u32) u64 {
        if (cpu_id >= self.states.len) return 0;
        const state = &self.states[cpu_id];

        return switch (reg) {
            Reg.PMR => state.pmr,
            Reg.IAR0 => if (state.igrpen0)
                self.gic.ackInterruptForGroup(cpu_id, 0, state.pmr)
            else
                1023,
            Reg.IAR1 => if (state.igrpen1)
                self.gic.ackInterruptForGroup(cpu_id, 1, state.pmr)
            else
                1023,
            Reg.HPPIR0 => self.gic.peekInterruptForGroup(cpu_id, 0, state.pmr),
            Reg.HPPIR1 => self.gic.peekInterruptForGroup(cpu_id, 1, state.pmr),
            Reg.BPR0 => state.bpr0,
            Reg.BPR1 => state.bpr1,
            Reg.CTLR => state.ctlr,
            Reg.SRE => 0x7, // SRE=1, DIB=1, DFB=1 (system registers enabled, no bypass)
            Reg.IGRPEN0 => @intFromBool(state.igrpen0),
            Reg.IGRPEN1 => @intFromBool(state.igrpen1),
            Reg.RPR => state.running_priority,
            else => blk: {
                log.debug("CPU{}: ICC read unknown reg 0x{x}", .{ cpu_id, reg });
                break :blk 0;
            },
        };
    }

    /// Handle ICC register write.
    pub fn write(self: *IccHandler, cpu_id: u8, reg: u32, value: u64) void {
        if (cpu_id >= self.states.len) return;
        const state = &self.states[cpu_id];

        switch (reg) {
            Reg.PMR => state.pmr = @truncate(value),
            Reg.EOIR0, Reg.EOIR1 => {
                if (state.ctlr & CTLR_EOI_MODE == 0) {
                    const intid: u32 = @truncate(value & 0xFFFFFF);
                    self.gic.endInterrupt(cpu_id, intid);
                }
            },
            Reg.BPR0 => state.bpr0 = @as(u8, @truncate(value)) & 0x7,
            Reg.BPR1 => state.bpr1 = @as(u8, @truncate(value)) & 0x7,
            Reg.CTLR => state.ctlr = @truncate(value),
            Reg.IGRPEN0 => {
                state.igrpen0 = (value & 1) != 0;
                log.debug("CPU{}: IGRPEN0 = {}", .{ cpu_id, state.igrpen0 });
            },
            Reg.IGRPEN1 => {
                state.igrpen1 = (value & 1) != 0;
                log.debug("CPU{}: IGRPEN1 = {}", .{ cpu_id, state.igrpen1 });
            },
            Reg.SGI0R, Reg.SGI1R => {
                // Software Generated Interrupt
                self.handleSgi(cpu_id, value);
            },
            Reg.DIR => {
                // Deactivate Interrupt (for split EOI mode)
                const intid: u32 = @truncate(value & 0xFFFFFF);
                self.gic.endInterrupt(cpu_id, intid);
            },
            Reg.SRE => {
                // SRE is read-only (system registers always enabled)
            },
            else => {
                log.debug("CPU{}: ICC write unknown reg 0x{x} = 0x{x}", .{ cpu_id, reg, value });
            },
        }
    }

    fn handleSgi(self: *IccHandler, source_cpu: u8, value: u64) void {
        const intid: u32 = @truncate((value >> 24) & 0xF);
        const target_list: u16 = @truncate(value);
        const irm = (value >> 40) & 1; // Interrupt Routing Mode

        // DTB, ACPI and MPIDR expose only Aff3:Aff2:Aff1 = 0 and Aff0 < 16.
        // Do not alias another affinity group or range onto our CPUs.
        const affinity_and_range_mask: u64 = 0x00FF_F0FF_00FF_0000;
        if (irm == 0 and value & affinity_and_range_mask != 0) return;
        self.gic.sendSgi(source_cpu, intid, target_list, irm == 1);
    }
};

fn enableDistributorGroup1(gic: *Gic) void {
    gic.distWrite(gic_module.GICD.CTLR, 4, gic_module.GICD.CTLR_ENABLE_G1NS);
}

test "ICC IAR1 honors its group enable and priority mask" {
    const gic = try Gic.init(std.testing.allocator, 1);
    defer gic.deinit();
    const handler = try IccHandler.init(std.testing.allocator, gic, 1);
    defer handler.deinit(std.testing.allocator);
    enableDistributorGroup1(gic);

    const sgi_frame = gic_module.GICR.SGI_OFFSET;
    gic.redistWrite(sgi_frame + gic_module.GICR.ISENABLER0, 4, 1 << 5);
    gic.setPpiPending(0, 5, true);

    try std.testing.expectEqual(@as(u64, 1023), handler.read(0, Reg.IAR1));
    handler.write(0, Reg.IGRPEN1, 1);
    handler.write(0, Reg.PMR, 0x80);
    try std.testing.expectEqual(@as(u64, 1023), handler.read(0, Reg.IAR1));

    handler.write(0, Reg.PMR, 0xB0);
    try std.testing.expectEqual(@as(u64, 5), handler.read(0, Reg.IAR1));
}

test "ICC HPPIR1 reports the highest pending interrupt without acknowledging it" {
    const gic = try Gic.init(std.testing.allocator, 1);
    defer gic.deinit();
    const handler = try IccHandler.init(std.testing.allocator, gic, 1);
    defer handler.deinit(std.testing.allocator);
    enableDistributorGroup1(gic);

    const sgi_frame = gic_module.GICR.SGI_OFFSET;
    gic.redistWrite(sgi_frame + gic_module.GICR.ISENABLER0, 4, 1 << 5);
    gic.setPpiPending(0, 5, true);
    handler.write(0, Reg.IGRPEN1, 1);
    handler.write(0, Reg.PMR, 0xB0);

    try std.testing.expectEqual(@as(u64, 5), handler.read(0, Reg.HPPIR1));
    try std.testing.expectEqual(@as(u64, 5), handler.read(0, Reg.IAR1));
}

const EoiRecord = struct {
    count: usize = 0,
    cpu_id: u8 = 0,
    intid: u32 = 0,

    fn record(cpu_id: u8, intid: u32, userdata: ?*anyopaque) void {
        const self: *EoiRecord = @ptrCast(@alignCast(userdata));
        self.count += 1;
        self.cpu_id = cpu_id;
        self.intid = intid;
    }
};

test "ICC split EOI mode keeps an interrupt active until DIR" {
    const gic = try Gic.init(std.testing.allocator, 1);
    defer gic.deinit();
    const handler = try IccHandler.init(std.testing.allocator, gic, 1);
    defer handler.deinit(std.testing.allocator);
    enableDistributorGroup1(gic);
    var eoi_record: EoiRecord = .{};
    gic.setEoiCallback(EoiRecord.record, &eoi_record);

    const sgi_frame = gic_module.GICR.SGI_OFFSET;
    gic.redistWrite(sgi_frame + gic_module.GICR.ISENABLER0, 4, 1 << 5);
    gic.setPpiPending(0, 5, true);
    handler.write(0, Reg.IGRPEN1, 1);
    handler.write(0, Reg.PMR, 0xB0);
    handler.write(0, Reg.CTLR, 1 << 1);

    try std.testing.expectEqual(@as(u64, 5), handler.read(0, Reg.IAR1));
    handler.write(0, Reg.EOIR1, 5);
    const active_after_eoi = gic.redistRead(
        sgi_frame + gic_module.GICR.ISACTIVER0,
        4,
    );
    try std.testing.expect(active_after_eoi & (1 << 5) != 0);
    try std.testing.expectEqual(@as(usize, 0), eoi_record.count);

    handler.write(0, Reg.DIR, 5);
    const active_after_dir = gic.redistRead(
        sgi_frame + gic_module.GICR.ISACTIVER0,
        4,
    );
    try std.testing.expectEqual(@as(u64, 0), active_after_dir & (1 << 5));
    try std.testing.expectEqual(@as(usize, 1), eoi_record.count);
    try std.testing.expectEqual(@as(u8, 0), eoi_record.cpu_id);
    try std.testing.expectEqual(@as(u32, 5), eoi_record.intid);
}

test "ICC binary point registers discard reserved bits" {
    const gic = try Gic.init(std.testing.allocator, 1);
    defer gic.deinit();
    const handler = try IccHandler.init(std.testing.allocator, gic, 1);
    defer handler.deinit(std.testing.allocator);

    handler.write(0, Reg.BPR0, std.math.maxInt(u64));
    handler.write(0, Reg.BPR1, 0xFA);

    try std.testing.expectEqual(@as(u64, 7), handler.read(0, Reg.BPR0));
    try std.testing.expectEqual(@as(u64, 2), handler.read(0, Reg.BPR1));
}

test "ICC trap decoding matches known MRS and MSR encodings" {
    const mrs_sre = IccHandler.decodeIss(0x003A_30B9);
    try std.testing.expectEqual(Reg.SRE, mrs_sre.reg);
    try std.testing.expectEqual(@as(u5, 5), mrs_sre.rt);
    try std.testing.expect(mrs_sre.is_read);

    const msr_sgi1r = IccHandler.decodeIss(0x003A_3196);
    try std.testing.expectEqual(Reg.SGI1R, msr_sgi1r.reg);
    try std.testing.expectEqual(@as(u5, 12), msr_sgi1r.rt);
    try std.testing.expect(!msr_sgi1r.is_read);
}

test "ICC register state is isolated per CPU" {
    const gic = try Gic.init(std.testing.allocator, 2);
    defer gic.deinit();
    const handler = try IccHandler.init(std.testing.allocator, gic, 2);
    defer handler.deinit(std.testing.allocator);

    handler.write(1, Reg.PMR, 0xA5);
    handler.write(1, Reg.BPR1, 6);
    handler.write(1, Reg.IGRPEN1, 1);
    handler.write(1, Reg.SRE, 0);

    try std.testing.expectEqual(@as(u64, 0xFF), handler.read(0, Reg.PMR));
    try std.testing.expectEqual(@as(u64, 0), handler.read(0, Reg.IGRPEN1));
    try std.testing.expectEqual(@as(u64, 0xA5), handler.read(1, Reg.PMR));
    try std.testing.expectEqual(@as(u64, 6), handler.read(1, Reg.BPR1));
    try std.testing.expectEqual(@as(u64, 1), handler.read(1, Reg.IGRPEN1));
    try std.testing.expectEqual(@as(u64, 7), handler.read(1, Reg.SRE));
    try std.testing.expectEqual(@as(u64, 0), handler.read(2, Reg.PMR));
}

test "ICC SGI targets only CPUs selected by the affinity bitmap" {
    const gic = try Gic.init(std.testing.allocator, 16);
    defer gic.deinit();
    const handler = try IccHandler.init(std.testing.allocator, gic, 16);
    defer handler.deinit(std.testing.allocator);

    gic.distWrite(gic_module.GICD.CTLR, 4, gic_module.GICD.CTLR_ENABLE_G1NS);
    for (0..16) |cpu_id| {
        const redist_base = cpu_id * gic_module.GICR_FRAME_SIZE;
        const enable_addr = redist_base + gic_module.GICR.SGI_OFFSET +
            gic_module.GICR.ISENABLER0;
        gic.redistWrite(enable_addr, 4, 1 << 3);
        handler.write(@intCast(cpu_id), Reg.IGRPEN1, 1);
    }

    const targets = (1 << 1) | (1 << 8) | (1 << 11) | (1 << 15);
    for ([_]u6{ 16, 32, 44, 48 }) |shift| {
        handler.write(0, Reg.SGI1R, (@as(u64, 1) << shift) | (3 << 24) | targets);
        for (0..16) |cpu_id| {
            try std.testing.expect(!gic.hasDeliverableIrq(@intCast(cpu_id)));
        }
    }
    handler.write(0, Reg.SGI1R, (3 << 24) | targets);
    for (0..16) |cpu_id| {
        const expected: u64 = if (targets & (@as(u16, 1) << @intCast(cpu_id)) != 0) 3 else 1023;
        try std.testing.expectEqual(expected, handler.read(@intCast(cpu_id), Reg.IAR1));
        handler.write(@intCast(cpu_id), Reg.EOIR1, 3);
    }
    handler.write(11, Reg.SGI1R, (@as(u64, 1) << 40) | (3 << 24));
    for (0..16) |cpu_id| {
        const expected: u64 = if (cpu_id == 11) 1023 else 3;
        try std.testing.expectEqual(expected, handler.read(@intCast(cpu_id), Reg.IAR1));
    }
}
