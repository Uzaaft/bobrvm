//! Machine state serialization (suspend/snapshot substrate).
//!
//! A snapshot is a sequence of named sections:
//!   magic "BBRSNAP1" + version u32 + sections:
//!   { name_len u8, name bytes, size u64, data }
//! Guest RAM is NOT a section here — the suspend-to-disk layer streams
//! it separately (it dwarfs everything else).
//!
//! What is captured: vCPU registers (GP + sysregs + SIMD; capture must
//! run on the vCPU's owning thread — HVF rejects cross-thread register
//! access, so the machine hops the request over to the parked thread),
//! the fully-emulated GIC, every virtio transport (status/features/
//! queues), and per-device cursors/state. Deliberately NOT captured:
//! mininat flows (host sockets can't survive a suspend; the guest's TCP
//! retransmits/reconnects, same story as any laptop sleep) and virgl 3D
//! contexts (reset on restore, QEMU's policy too).

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const hypervisor = if (builtin.os.tag == .macos)
    @import("../hypervisor/main.zig")
else
    @import("../hypervisor/arm_unsupported.zig");
const virtio = @import("../virtio/main.zig");
const gic_mod = @import("../gic/main.zig");
const icc_mod = @import("../gic/icc.zig");
const mmio = @import("../virtio/mmio.zig");
const pci = @import("../pci/main.zig");
const global = @import("../global.zig");
const snapshot_container = @import("snapshot_container.zig");

const log = std.log.scoped(.snapshot);

pub const MAGIC = snapshot_container.MAGIC;
pub const VERSION = snapshot_container.VERSION;
const block_section_scratch_bytes = 128;
const console_section_scratch_bytes = 512;
const gic_section_scratch_bytes = 2 * 1024;
const icc_section_scratch_bytes = 512;
const input_section_scratch_bytes = 128;
const net_section_scratch_bytes = 128;
const p9_section_scratch_bytes = 256;
const rng_section_scratch_bytes = 128;

// =============================================================================
// vCPU state
// =============================================================================

/// Everything needed to freeze/thaw one vCPU. Extern struct: serialized
/// by memcpy, so field order is ABI (bump VERSION on change).
pub const VcpuState = extern struct {
    /// x0..x28, fp(x29), lr(x30).
    gp: [31]u64 = @splat(0),
    pc: u64 = 0,
    cpsr: u64 = 0,
    fpcr: u64 = 0,
    fpsr: u64 = 0,
    sys: [35]u64 = @splat(0),
    simd: [32][16]u8 = @splat(@splat(0)),
};

/// Writable system registers, in VcpuState.sys order.
pub const sys_regs = [_]hypervisor.SystemRegister{
    .sctlr_el1,      .ttbr0_el1,     .ttbr1_el1,     .tcr_el1,       .mair_el1,
    .vbar_el1,       .esr_el1,       .far_el1,       .elr_el1,       .spsr_el1,
    .sp_el0,         .sp_el1,        .tpidr_el0,     .tpidr_el1,     .tpidrro_el0,
    .cpacr_el1,      .cntv_ctl_el0,  .cntv_cval_el0, .cntkctl_el1,   .mdscr_el1,
    .contextidr_el1, .par_el1,       .afsr0_el1,     .afsr1_el1,     .amair_el1,
    // PAC keys: without these every signed return address in the guest
    // fails authentication after restore (panic in arch_cpu_idle).
    .apiakeylo_el1,  .apiakeyhi_el1, .apibkeylo_el1, .apibkeyhi_el1, .apdakeylo_el1,
    .apdakeyhi_el1,  .apdbkeylo_el1, .apdbkeyhi_el1, .apgakeylo_el1, .apgakeyhi_el1,
};

const gp_regs = [_]hypervisor.Register{
    .x0,  .x1,  .x2,  .x3,  .x4,  .x5,  .x6,  .x7,
    .x8,  .x9,  .x10, .x11, .x12, .x13, .x14, .x15,
    .x16, .x17, .x18, .x19, .x20, .x21, .x22, .x23,
    .x24, .x25, .x26, .x27, .x28, .fp,  .lr,
};

/// Capture registers. MUST run on the vCPU's owning thread.
pub fn captureVcpu(vcpu: *hypervisor.Vcpu, out: *VcpuState) !void {
    for (gp_regs, 0..) |reg, i| out.gp[i] = try vcpu.getReg(reg);
    out.pc = try vcpu.getReg(.pc);
    out.cpsr = try vcpu.getReg(.cpsr);
    out.fpcr = try vcpu.getReg(.fpcr);
    out.fpsr = try vcpu.getReg(.fpsr);
    for (sys_regs, 0..) |reg, i| out.sys[i] = try vcpu.getSysReg(reg);
    inline for (0..32) |q| {
        out.simd[q] = try vcpu.getSimdFpReg(@fromBackingInt(@intCast(q)));
    }
}

/// Restore registers. MUST run on the vCPU's owning thread.
pub fn restoreVcpu(vcpu: *hypervisor.Vcpu, state: *const VcpuState) !void {
    for (gp_regs, 0..) |reg, i| try vcpu.setReg(reg, state.gp[i]);
    try vcpu.setReg(.pc, state.pc);
    try vcpu.setReg(.cpsr, state.cpsr);
    try vcpu.setReg(.fpcr, state.fpcr);
    try vcpu.setReg(.fpsr, state.fpsr);
    for (sys_regs, 0..) |reg, i| try vcpu.setSysReg(reg, state.sys[i]);
    inline for (0..32) |q| {
        try vcpu.setSimdFpReg(@fromBackingInt(@intCast(q)), state.simd[q]);
    }
}

// =============================================================================
// Container
// =============================================================================

pub const Builder = struct {
    alloc: Allocator,
    buf: std.ArrayListUnmanaged(u8) = .empty,

    pub fn init(alloc: Allocator) !Builder {
        var b = Builder{ .alloc = alloc };
        try b.buf.appendSlice(alloc, MAGIC);
        try b.appendInt(u32, VERSION);
        return b;
    }

    pub fn deinit(self: *Builder) void {
        self.buf.deinit(self.alloc);
    }

    pub fn appendInt(self: *Builder, comptime T: type, v: T) !void {
        var tmp: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &tmp, v, .little);
        try self.buf.appendSlice(self.alloc, &tmp);
    }

    pub fn section(self: *Builder, name: []const u8, data: []const u8) !void {
        if (name.len > std.math.maxInt(u8)) return error.NameTooLong;

        try self.buf.append(self.alloc, @intCast(name.len));
        try self.buf.appendSlice(self.alloc, name);
        try self.appendInt(u64, data.len);
        try self.buf.appendSlice(self.alloc, data);
    }

    fn prepareSection(self: *Builder, name: []const u8, data_len: usize) !void {
        assert(name.len > 0);
        assert(name.len <= std.math.maxInt(u8));
        assert(data_len <= std.math.maxInt(u64));
        const header_len = @sizeOf(u8) + name.len + @sizeOf(u64);
        const section_len = try std.math.add(usize, header_len, data_len);
        try self.buf.ensureUnusedCapacity(self.alloc, section_len);
        self.buf.appendAssumeCapacity(@intCast(name.len));
        self.buf.appendSliceAssumeCapacity(name);
        var size_bytes: [@sizeOf(u64)]u8 = undefined;
        std.mem.writeInt(u64, &size_bytes, data_len, .little);
        self.buf.appendSliceAssumeCapacity(&size_bytes);
    }

    /// Take ownership of the finished snapshot bytes.
    pub fn finish(self: *Builder) ![]u8 {
        return self.buf.toOwnedSlice(self.alloc);
    }
};

pub const Reader = snapshot_container.Reader;

// =============================================================================
// Field-wise value serialization helpers
// =============================================================================

const Cursor = struct {
    buf: []const u8,
    off: usize = 0,

    fn int(self: *Cursor, comptime T: type) !T {
        if (@sizeOf(T) > self.buf.len - self.off) return error.Truncated;
        defer self.off += @sizeOf(T);
        return std.mem.readInt(T, self.buf[self.off..][0..@sizeOf(T)], .little);
    }
    fn bytes(self: *Cursor, len: usize) ![]const u8 {
        if (len > self.buf.len - self.off) return error.Truncated;
        defer self.off += len;
        return self.buf[self.off..][0..len];
    }
    fn blob(self: *Cursor) ![]const u8 {
        const len = try self.int(u64);
        return self.bytes(@intCast(len));
    }
};

const Out = struct {
    alloc: Allocator,
    buf: std.ArrayListUnmanaged(u8) = .empty,

    fn int(self: *Out, comptime T: type, v: T) !void {
        var tmp: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &tmp, v, .little);
        try self.buf.appendSlice(self.alloc, &tmp);
    }
    fn bytes(self: *Out, data: []const u8) !void {
        try self.buf.appendSlice(self.alloc, data);
    }
    fn blob(self: *Out, data: []const u8) !void {
        try self.int(u64, data.len);
        try self.bytes(data);
    }
};

fn inputBufferBlob(out: *Out, buffer: anytype) !void {
    assert(buffer.count <= virtio.Console.INPUT_BUFFER_MAX);
    assert(buffer.firstSlice().len + buffer.secondSlice().len == buffer.count);
    try out.int(u64, buffer.count);
    try out.bytes(buffer.firstSlice());
    try out.bytes(buffer.secondSlice());
}

// =============================================================================
// GIC
// =============================================================================

fn putIrqState(out: *Out, s: anytype) !void {
    const flags: u8 = @as(u8, @intFromBool(s.enabled)) |
        (@as(u8, @intFromBool(s.pending)) << 1) |
        (@as(u8, @intFromBool(s.active)) << 2) |
        (@as(u8, s.config) << 3) |
        (@as(u8, s.group) << 5);
    try out.int(u8, flags);
    try out.int(u8, s.priority);
    try out.int(u8, s.target_cpu);
}

fn getIrqState(cur: *Cursor, s: anytype) !void {
    const flags = try cur.int(u8);
    s.enabled = flags & 1 != 0;
    s.pending = flags & 2 != 0;
    s.active = flags & 4 != 0;
    s.config = @truncate(flags >> 3);
    s.group = @truncate(flags >> 5);
    s.priority = try cur.int(u8);
    s.target_cpu = try cur.int(u8);
}

pub fn serializeGic(alloc: Allocator, gic: *const gic_mod.Gic) ![]u8 {
    assert(gic.spis.len == gic_mod.MAX_SPI);
    assert(gic.redists.len == gic.num_cpus);
    const irq_state_bytes = 3;
    const redist_state_bytes = @sizeOf(u32) + 32 * irq_state_bytes;
    const serialized_bytes = 2 * @sizeOf(u32) + gic.spis.len * irq_state_bytes +
        @sizeOf(u8) + gic.redists.len * redist_state_bytes;
    var out = Out{ .alloc = alloc };
    errdefer out.buf.deinit(alloc);
    try out.buf.ensureTotalCapacityPrecise(alloc, serialized_bytes);
    try out.int(u32, gic.ctlr);
    try out.int(u32, @intCast(gic.spis.len));
    for (gic.spis) |spi| try putIrqState(&out, spi);
    try out.int(u8, gic.num_cpus);
    for (gic.redists) |redist| {
        try out.int(u32, redist.waker);
        for (redist.sgi_ppi) |irq| try putIrqState(&out, irq);
    }
    assert(out.buf.items.len == serialized_bytes);
    assert(out.buf.items.len == out.buf.capacity);
    const result = out.buf.items;
    out.buf = .empty;
    return result;
}

pub fn appendGicSection(
    builder: *Builder,
    fallback_alloc: Allocator,
    name: []const u8,
    gic: *const gic_mod.Gic,
) !void {
    assert(gic.num_cpus > 0);
    assert(gic.num_cpus <= gic_mod.MAX_VCPUS);
    var stack_allocator_buffer: [gic_section_scratch_bytes]u8 = undefined;
    var stack_allocator: std.heap.BufferFirstAllocator = .init(&stack_allocator_buffer, fallback_alloc);
    const scratch_alloc = stack_allocator.allocator();
    const data = try serializeGic(scratch_alloc, gic);
    defer scratch_alloc.free(data);
    try builder.section(name, data);
}

pub fn deserializeGic(_: Allocator, gic: *gic_mod.Gic, data: []const u8) !void {
    var cur = Cursor{ .buf = data };
    gic.ctlr = try cur.int(u32);
    const nspis = try cur.int(u32);
    if (nspis != gic.spis.len) return error.Mismatch;
    for (gic.spis) |*spi| try getIrqState(&cur, spi);
    const ncpus = try cur.int(u8);
    if (ncpus != gic.num_cpus) return error.Mismatch;
    for (gic.redists) |*redist| {
        redist.waker = try cur.int(u32);
        for (&redist.sgi_ppi) |*irq| try getIrqState(&cur, irq);
    }
    gic.rebuildMasks();
}

// =============================================================================
// Virtio transport
// =============================================================================

pub fn serializeTransport(out: *Out, t: *const mmio.Transport) !void {
    try out.int(u64, t.driver_features);
    try out.int(u32, t.device_features_sel);
    try out.int(u32, t.driver_features_sel);
    try out.int(u8, @bitCast(t.status));
    try out.int(u32, t.queue_sel);
    try out.int(u32, @bitCast(t.interrupt_status));
    try out.int(u32, t.config_generation);
    try out.int(u8, @intCast(t.queues.len));
    for (t.queues) |q| {
        try out.int(u16, q.num);
        try out.int(u8, @intFromBool(q.ready));
        try out.int(u64, q.desc_addr);
        try out.int(u64, q.driver_addr);
        try out.int(u64, q.device_addr);
    }
}

pub fn deserializeTransport(cur: *Cursor, t: *mmio.Transport) !void {
    t.driver_features = try cur.int(u64);
    t.device_features_sel = try cur.int(u32);
    t.driver_features_sel = try cur.int(u32);
    t.status = @bitCast(try cur.int(u8));
    t.queue_sel = try cur.int(u32);
    t.interrupt_status = @bitCast(try cur.int(u32));
    t.config_generation = try cur.int(u32);
    const nq = try cur.int(u8);
    if (nq != t.queues.len) return error.Mismatch;
    for (t.queues) |*q| {
        q.num = try cur.int(u16);
        q.ready = (try cur.int(u8)) != 0;
        q.desc_addr = try cur.int(u64);
        q.driver_addr = try cur.int(u64);
        q.device_addr = try cur.int(u64);
    }
}

fn transportSerializedBytes(t: *const mmio.Transport) usize {
    assert(t.queues.len <= std.math.maxInt(u8));
    assert(t.queues.len <= mmio.Transport.MAX_QUEUES);
    const queue_state_bytes = @sizeOf(u16) + @sizeOf(u8) + 3 * @sizeOf(u64);
    return @sizeOf(u64) + 5 * @sizeOf(u32) + 2 * @sizeOf(u8) +
        t.queues.len * queue_state_bytes;
}

// =============================================================================
// Devices
// =============================================================================

pub fn serializeConsole(alloc: Allocator, con: *const virtio.Console) ![]u8 {
    assert(con.ports.len <= std.math.maxInt(u8));
    assert(con.input_buffer.count <= virtio.Console.INPUT_BUFFER_MAX);
    var serialized_bytes = transportSerializedBytes(&con.transport) + 2 * @sizeOf(u16) +
        @sizeOf(u64) + con.input_buffer.count + con.mp_last_avail.len * @sizeOf(u16) +
        @sizeOf(u8);
    for (con.ports) |port| {
        serialized_bytes += @sizeOf(u8) + @sizeOf(u64) + port.input_buffer.count;
    }
    var out = Out{ .alloc = alloc };
    errdefer out.buf.deinit(alloc);
    try out.buf.ensureTotalCapacityPrecise(alloc, serialized_bytes);
    try serializeTransport(&out, &con.transport);
    try out.int(u16, con.receive_last_avail);
    try out.int(u16, con.transmit_last_avail);
    try inputBufferBlob(&out, &con.input_buffer);
    for (con.mp_last_avail) |cursor| try out.int(u16, cursor);
    try out.int(u8, @intCast(con.ports.len));
    for (con.ports) |port| {
        try out.int(u8, @intFromBool(port.guest_open));
        try inputBufferBlob(&out, &port.input_buffer);
    }
    assert(out.buf.items.len == serialized_bytes);
    assert(out.buf.items.len == out.buf.capacity);
    const result = out.buf.items;
    out.buf = .empty;
    return result;
}

pub fn appendConsoleSection(
    builder: *Builder,
    fallback_alloc: Allocator,
    name: []const u8,
    con: *const virtio.Console,
) !void {
    assert(con.ports.len <= std.math.maxInt(u8));
    assert(con.input_buffer.count <= virtio.Console.INPUT_BUFFER_MAX);
    var stack_allocator_buffer: [console_section_scratch_bytes]u8 = undefined;
    var stack_allocator: std.heap.BufferFirstAllocator = .init(&stack_allocator_buffer, fallback_alloc);
    const scratch_alloc = stack_allocator.allocator();
    const data = try serializeConsole(scratch_alloc, con);
    defer scratch_alloc.free(data);
    try builder.section(name, data);
}

pub fn deserializeConsole(_: Allocator, con: *virtio.Console, data: []const u8) !void {
    var cur = Cursor{ .buf = data };
    try deserializeTransport(&cur, &con.transport);
    con.receive_last_avail = try cur.int(u16);
    con.transmit_last_avail = try cur.int(u16);
    const input = try cur.blob();
    if (!con.input_buffer.replace(input)) return error.Mismatch;
    for (&con.mp_last_avail) |*cursor| cursor.* = try cur.int(u16);
    const nports = try cur.int(u8);
    if (nports != con.ports.len) return error.Mismatch;
    for (con.ports) |*port| {
        port.guest_open = (try cur.int(u8)) != 0;
        const pbuf = try cur.blob();
        if (!port.input_buffer.replace(pbuf)) return error.Mismatch;
    }
}

pub fn serializeBlock(alloc: Allocator, blk: *const virtio.Block) ![]u8 {
    const serialized_bytes = transportSerializedBytes(&blk.transport) + @sizeOf(u16);
    var out = Out{ .alloc = alloc };
    errdefer out.buf.deinit(alloc);
    try out.buf.ensureTotalCapacityPrecise(alloc, serialized_bytes);
    try serializeTransport(&out, &blk.transport);
    try out.int(u16, blk.request_last_avail);
    assert(out.buf.items.len == serialized_bytes);
    assert(out.buf.items.len == out.buf.capacity);
    const result = out.buf.items;
    out.buf = .empty;
    return result;
}

pub fn appendBlockSection(
    builder: *Builder,
    fallback_alloc: Allocator,
    name: []const u8,
    blk: *const virtio.Block,
) !void {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u8));
    var stack_allocator_buffer: [block_section_scratch_bytes]u8 = undefined;
    var stack_allocator: std.heap.BufferFirstAllocator = .init(&stack_allocator_buffer, fallback_alloc);
    const scratch_alloc = stack_allocator.allocator();
    const data = try serializeBlock(scratch_alloc, blk);
    defer scratch_alloc.free(data);
    try builder.section(name, data);
}

pub fn deserializeBlock(_: Allocator, blk: *virtio.Block, data: []const u8) !void {
    var cur = Cursor{ .buf = data };
    try deserializeTransport(&cur, &blk.transport);
    blk.request_last_avail = try cur.int(u16);
}

pub fn serializeRng(alloc: Allocator, rng: *const virtio.Rng) ![]u8 {
    const serialized_bytes = transportSerializedBytes(&rng.transport) + @sizeOf(u16);
    var out = Out{ .alloc = alloc };
    errdefer out.buf.deinit(alloc);
    try out.buf.ensureTotalCapacityPrecise(alloc, serialized_bytes);
    try serializeTransport(&out, &rng.transport);
    try out.int(u16, rng.last_avail);
    assert(out.buf.items.len == serialized_bytes);
    assert(out.buf.items.len == out.buf.capacity);
    const result = out.buf.items;
    out.buf = .empty;
    return result;
}

pub fn appendRngSection(
    builder: *Builder,
    fallback_alloc: Allocator,
    name: []const u8,
    rng: *const virtio.Rng,
) !void {
    assert(rng.transport.queues.len > 0);
    assert(rng.transport.queues.len <= mmio.Transport.MAX_QUEUES);
    var stack_allocator_buffer: [rng_section_scratch_bytes]u8 = undefined;
    var stack_allocator: std.heap.BufferFirstAllocator = .init(&stack_allocator_buffer, fallback_alloc);
    const scratch_alloc = stack_allocator.allocator();
    const data = try serializeRng(scratch_alloc, rng);
    defer scratch_alloc.free(data);
    try builder.section(name, data);
}

pub fn deserializeRng(_: Allocator, rng: *virtio.Rng, data: []const u8) !void {
    var cur = Cursor{ .buf = data };
    try deserializeTransport(&cur, &rng.transport);
    rng.last_avail = try cur.int(u16);
}

pub fn serializeNet(alloc: Allocator, net: *const virtio.Net) ![]u8 {
    const serialized_bytes = transportSerializedBytes(&net.transport) + 2 * @sizeOf(u16);
    var out = Out{ .alloc = alloc };
    errdefer out.buf.deinit(alloc);
    try out.buf.ensureTotalCapacityPrecise(alloc, serialized_bytes);
    try serializeTransport(&out, &net.transport);
    try out.int(u16, net.rx_last_avail);
    try out.int(u16, net.tx_last_avail);
    assert(out.buf.items.len == serialized_bytes);
    assert(out.buf.items.len == out.buf.capacity);
    const result = out.buf.items;
    out.buf = .empty;
    return result;
}

pub fn appendNetSection(
    builder: *Builder,
    fallback_alloc: Allocator,
    name: []const u8,
    net: *const virtio.Net,
) !void {
    assert(net.transport.queues.len > 0);
    assert(net.transport.queues.len <= mmio.Transport.MAX_QUEUES);
    var stack_allocator_buffer: [net_section_scratch_bytes]u8 = undefined;
    var stack_allocator: std.heap.BufferFirstAllocator = .init(&stack_allocator_buffer, fallback_alloc);
    const scratch_alloc = stack_allocator.allocator();
    const data = try serializeNet(scratch_alloc, net);
    defer scratch_alloc.free(data);
    try builder.section(name, data);
}

pub fn deserializeNet(_: Allocator, net: *virtio.Net, data: []const u8) !void {
    var cur = Cursor{ .buf = data };
    try deserializeTransport(&cur, &net.transport);
    net.rx_last_avail = try cur.int(u16);
    net.tx_last_avail = try cur.int(u16);
}

pub fn serializeInput(alloc: Allocator, input: *const virtio.Input) ![]u8 {
    const serialized_bytes = transportSerializedBytes(&input.transport) + 2 * @sizeOf(u16);
    var out = Out{ .alloc = alloc };
    errdefer out.buf.deinit(alloc);
    try out.buf.ensureTotalCapacityPrecise(alloc, serialized_bytes);
    try serializeTransport(&out, &input.transport);
    try out.int(u16, input.event_last_avail);
    try out.int(u16, input.status_last_avail);
    assert(out.buf.items.len == serialized_bytes);
    assert(out.buf.items.len == out.buf.capacity);
    const result = out.buf.items;
    out.buf = .empty;
    return result;
}

pub fn appendInputSection(
    builder: *Builder,
    fallback_alloc: Allocator,
    name: []const u8,
    input: *const virtio.Input,
) !void {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u8));
    var stack_allocator_buffer: [input_section_scratch_bytes]u8 = undefined;
    var stack_allocator: std.heap.BufferFirstAllocator = .init(&stack_allocator_buffer, fallback_alloc);
    const scratch_alloc = stack_allocator.allocator();
    const data = try serializeInput(scratch_alloc, input);
    defer scratch_alloc.free(data);
    try builder.section(name, data);
}

pub fn deserializeInput(_: Allocator, input: *virtio.Input, data: []const u8) !void {
    var cur = Cursor{ .buf = data };
    try deserializeTransport(&cur, &input.transport);
    input.event_last_avail = try cur.int(u16);
    input.status_last_avail = try cur.int(u16);
}

pub fn serializeP9(alloc: Allocator, dev: *const virtio.P9) ![]u8 {
    assert(dev.server.fids.count() <= std.math.maxInt(u32));
    const fid_state_bytes = @sizeOf(u32) + @sizeOf(u64) + @sizeOf(u32);
    var serialized_bytes = transportSerializedBytes(dev.transport) + @sizeOf(u16) +
        2 * @sizeOf(u32);
    var size_iter = dev.server.fids.valueIterator();
    while (size_iter.next()) |fid| serialized_bytes += fid_state_bytes + fid.rel.len;
    var out = Out{ .alloc = alloc };
    errdefer out.buf.deinit(alloc);
    try out.buf.ensureTotalCapacityPrecise(alloc, serialized_bytes);
    try serializeTransport(&out, dev.transport);
    try out.int(u16, dev.last_avail);
    try out.int(u32, dev.server.msize);
    try out.int(u32, dev.server.fids.count());
    var iter = dev.server.fids.iterator();
    while (iter.next()) |entry| {
        try out.int(u32, entry.key_ptr.*);
        try out.blob(entry.value_ptr.rel);
        try out.int(u32, entry.value_ptr.open_linux_flags orelse 0xFFFF_FFFF);
    }
    assert(out.buf.items.len == serialized_bytes);
    assert(out.buf.items.len == out.buf.capacity);
    const result = out.buf.items;
    out.buf = .empty;
    return result;
}

pub fn appendP9Section(
    builder: *Builder,
    fallback_alloc: Allocator,
    name: []const u8,
    dev: *const virtio.P9,
) !void {
    assert(dev.server.fids.count() <= std.math.maxInt(u32));
    assert(dev.transport.queues.len <= mmio.Transport.MAX_QUEUES);
    var stack_allocator_buffer: [p9_section_scratch_bytes]u8 = undefined;
    var stack_allocator: std.heap.BufferFirstAllocator = .init(&stack_allocator_buffer, fallback_alloc);
    const scratch_alloc = stack_allocator.allocator();
    const data = try serializeP9(scratch_alloc, dev);
    defer scratch_alloc.free(data);
    try builder.section(name, data);
}

pub fn deserializeP9(alloc: Allocator, dev: *virtio.P9, data: []const u8) !void {
    var cur = Cursor{ .buf = data };
    try deserializeTransport(&cur, dev.transport);
    dev.last_avail = try cur.int(u16);
    dev.server.msize = try cur.int(u32);
    const nfids = try cur.int(u32);
    var i: u32 = 0;
    while (i < nfids) : (i += 1) {
        const fid = try cur.int(u32);
        const rel = try cur.blob();
        const flags = try cur.int(u32);
        try dev.server.restoreFid(
            alloc,
            fid,
            rel,
            if (flags == 0xFFFF_FFFF) null else flags,
        );
    }
}

// =============================================================================
// GPU (2D scanout state only)
// =============================================================================
//
// Serializes the transport, display size, and the 2D framebuffer resources
// (id/format/dims + host pixels) so a GUI VM restores with its screen
// intact instead of a black frame until the guest's next redraw. virgl 3D
// contexts/resources are NOT captured (reset on restore, per QEMU policy).

fn gpuSerializedBytes(g: *const virtio.Gpu) !usize {
    assert(g.resources.count() <= std.math.maxInt(u32));
    assert(g.transport.queues.len <= mmio.Transport.MAX_QUEUES);
    const resource_state_bytes = 4 * @sizeOf(u32) + @sizeOf(u64);
    var serialized_bytes = transportSerializedBytes(g.transport) + 2 * @sizeOf(u16) +
        5 * @sizeOf(u32);
    var size_it = g.resources.valueIterator();
    while (size_it.next()) |resource| {
        const resource_bytes = try std.math.add(
            usize,
            resource_state_bytes,
            resource.host_data.len,
        );
        serialized_bytes = try std.math.add(usize, serialized_bytes, resource_bytes);
    }
    return serialized_bytes;
}

fn writeGpu(out: *Out, g: *const virtio.Gpu, serialized_bytes: usize) !void {
    assert(g.resources.count() <= std.math.maxInt(u32));
    assert(serialized_bytes > 0);
    const start = out.buf.items.len;
    try serializeTransport(out, g.transport);
    try out.int(u16, g.ctrl_last_avail);
    try out.int(u16, g.cursor_last_avail);
    try out.int(u32, g.config.events_read);
    try out.int(u32, g.display_width);
    try out.int(u32, g.display_height);
    try out.int(u32, g.scanout_resource_id);
    try out.int(u32, g.resources.count());
    var it = g.resources.iterator();
    while (it.next()) |entry| {
        const resource = entry.value_ptr;
        try out.int(u32, resource.id);
        try out.int(u32, resource.format);
        try out.int(u32, resource.width);
        try out.int(u32, resource.height);
        try out.blob(resource.host_data);
    }
    assert(out.buf.items.len - start == serialized_bytes);
}

pub fn serializeGpu(alloc: Allocator, g: *const virtio.Gpu) ![]u8 {
    assert(g.resources.count() <= std.math.maxInt(u32));
    assert(g.transport.queues.len <= mmio.Transport.MAX_QUEUES);
    const serialized_bytes = try gpuSerializedBytes(g);
    var out = Out{ .alloc = alloc };
    errdefer out.buf.deinit(alloc);
    try out.buf.ensureTotalCapacityPrecise(alloc, serialized_bytes);
    try writeGpu(&out, g, serialized_bytes);
    assert(out.buf.items.len == serialized_bytes);
    assert(out.buf.items.len == out.buf.capacity);
    const result = out.buf.items;
    out.buf = .empty;
    return result;
}

pub fn appendGpuSection(
    builder: *Builder,
    _: Allocator,
    name: []const u8,
    g: *const virtio.Gpu,
) !void {
    assert(g.resources.count() <= std.math.maxInt(u32));
    assert(g.transport.queues.len <= mmio.Transport.MAX_QUEUES);
    const serialized_bytes = try gpuSerializedBytes(g);
    try builder.prepareSection(name, serialized_bytes);
    var out = Out{ .alloc = builder.alloc, .buf = builder.buf };
    builder.buf = .empty;
    defer {
        assert(builder.buf.items.len == 0);
        builder.buf = out.buf;
        out.buf = .empty;
    }
    try writeGpu(&out, g, serialized_bytes);
}

pub fn deserializeGpu(_: Allocator, g: *virtio.Gpu, data: []const u8) !void {
    var cur = Cursor{ .buf = data };
    try deserializeTransport(&cur, g.transport);
    g.ctrl_last_avail = try cur.int(u16);
    g.cursor_last_avail = try cur.int(u16);
    g.config.events_read = try cur.int(u32);
    g.display_width = try cur.int(u32);
    g.display_height = try cur.int(u32);
    const scanout_id = try cur.int(u32);
    const nres = try cur.int(u32);
    var i: u32 = 0;
    while (i < nres) : (i += 1) {
        const id = try cur.int(u32);
        const format = try cur.int(u32);
        const width = try cur.int(u32);
        const height = try cur.int(u32);
        const pixels = try cur.blob();
        try g.restore2dResource(id, format, width, height, pixels);
    }
    g.scanout_resource_id = scanout_id;
    g.frame_generation +%= 1; // force the renderer to re-present
}

/// Builds a statically-typed snapshot codec from normalized append/decode
/// functions. The calls in these wrappers are analyzed at comptime for every
/// section descriptor that uses the codec.
pub fn DeviceCodec(
    comptime DeviceType: type,
    comptime append_fn: anytype,
    comptime decode_fn: anytype,
) type {
    return struct {
        pub const Device = DeviceType;

        pub fn append(
            builder: *Builder,
            alloc: Allocator,
            name: []const u8,
            device: *const Device,
        ) !void {
            try append_fn(builder, alloc, name, device);
        }

        pub fn decode(
            alloc: Allocator,
            device: *Device,
            data: []const u8,
        ) !void {
            try decode_fn(alloc, device, data);
        }
    };
}

/// Emulated GICv3 CPU-interface state, per vCPU. Without this section
/// a restored guest never accepts another interrupt (igrpen resets to
/// disabled) and the periodic vtimer turns into a silent exit storm.
pub fn serializeIcc(alloc: Allocator, handler: *const icc_mod.IccHandler) ![]u8 {
    const per_cpu_bytes = 5 * @sizeOf(u8) + @sizeOf(u32);
    const serialized_bytes = @sizeOf(u8) + per_cpu_bytes * handler.states.len;
    var out = Out{ .alloc = alloc };
    errdefer out.buf.deinit(alloc);
    try out.buf.ensureTotalCapacityPrecise(alloc, serialized_bytes);
    try out.int(u8, @intCast(handler.states.len));
    for (handler.states) |*state| {
        try out.int(u8, state.pmr);
        try out.int(u8, state.bpr0);
        try out.int(u8, state.bpr1);
        const flags: u8 = @as(u8, @intFromBool(state.igrpen0)) |
            (@as(u8, @intFromBool(state.igrpen1)) << 1);
        try out.int(u8, flags);
        try out.int(u8, state.running_priority);
        try out.int(u32, state.ctlr);
    }
    assert(out.buf.items.len == serialized_bytes);
    assert(out.buf.items.len == out.buf.capacity);
    const result = out.buf.items;
    out.buf = .empty;
    return result;
}

pub fn appendIccSection(
    builder: *Builder,
    fallback_alloc: Allocator,
    name: []const u8,
    handler: *const icc_mod.IccHandler,
) !void {
    assert(handler.states.len > 0);
    var stack_allocator_buffer: [icc_section_scratch_bytes]u8 = undefined;
    var stack_allocator: std.heap.BufferFirstAllocator = .init(&stack_allocator_buffer, fallback_alloc);
    const scratch_alloc = stack_allocator.allocator();
    const data = try serializeIcc(scratch_alloc, handler);
    defer scratch_alloc.free(data);
    try builder.section(name, data);
}

pub fn deserializeIcc(_: Allocator, handler: *icc_mod.IccHandler, data: []const u8) !void {
    var cur = Cursor{ .buf = data };
    const count = try cur.int(u8);
    for (0..count) |i| {
        const pmr = try cur.int(u8);
        const bpr0 = try cur.int(u8);
        const bpr1 = try cur.int(u8);
        const flags = try cur.int(u8);
        const running_priority = try cur.int(u8);
        const ctlr = try cur.int(u32);
        // Images from a larger machine: extra CPUs have no target.
        if (i >= handler.states.len) continue;
        handler.states[i] = .{
            .pmr = pmr,
            .bpr0 = bpr0,
            .bpr1 = bpr1,
            .igrpen0 = flags & 1 != 0,
            .igrpen1 = flags & 2 != 0,
            .running_priority = running_priority,
            .ctlr = ctlr,
        };
    }
}

// =============================================================================
// Virtio PCI transport (x86/KVM machine)
// =============================================================================

fn pciTransportSerializedBytes(device: *const pci.VirtioPciDevice) usize {
    const transport = device.transport;
    const queue_bytes = 2 * @sizeOf(u16) + @sizeOf(u8) + 3 * @sizeOf(u64);
    return device.config.len + 5 * @sizeOf(u32) + 3 * @sizeOf(u64) +
        2 * @sizeOf(u16) + 3 * @sizeOf(u8) +
        transport.queues.len * queue_bytes + transport.device_config.len;
}

pub fn serializePciDevice(alloc: Allocator, device: *const pci.VirtioPciDevice) ![]u8 {
    const transport = device.transport;
    assert(transport.queues.len > 0);
    assert(transport.queues.len <= pci.virtio_pci.VirtioPciTransport.MAX_QUEUES);
    assert(transport.device_config.len <= std.math.maxInt(u32));
    const serialized_bytes = pciTransportSerializedBytes(device);
    var out = Out{ .alloc = alloc };
    errdefer out.buf.deinit(alloc);
    try out.buf.ensureTotalCapacityPrecise(alloc, serialized_bytes);
    try out.bytes(&device.config);
    try out.int(u32, device.bar0_addr);
    try out.int(u32, transport.device_id);
    try out.int(u64, transport.device_features);
    try out.int(u64, transport.driver_features);
    try out.int(u32, transport.device_feature_select);
    try out.int(u32, transport.driver_feature_select);
    try out.int(u8, @bitCast(transport.status));
    try out.int(u8, transport.config_generation);
    try out.int(u16, transport.queue_select);
    try out.int(u16, transport.num_queues);
    try out.int(u8, @bitCast(transport.isr_status));
    for (transport.queues) |queue| {
        try out.int(u16, queue.size);
        try out.int(u8, @intFromBool(queue.enable));
        try out.int(u16, queue.notify_off);
        try out.int(u64, queue.desc_addr);
        try out.int(u64, queue.driver_addr);
        try out.int(u64, queue.device_addr);
    }
    try out.int(u32, @intCast(transport.device_config.len));
    try out.bytes(transport.device_config);
    try out.int(u64, device.bar4_addr);
    assert(out.buf.items.len == serialized_bytes);
    const result = out.buf.items;
    out.buf = .empty;
    return result;
}

pub fn appendPciDeviceSection(
    builder: *Builder,
    alloc: Allocator,
    name: []const u8,
    device: *const pci.VirtioPciDevice,
) !void {
    const data = try serializePciDevice(alloc, device);
    defer alloc.free(data);
    try builder.section(name, data);
}

pub fn deserializePciDevice(
    _: Allocator,
    device: *pci.VirtioPciDevice,
    data: []const u8,
) !void {
    var cur = Cursor{ .buf = data };
    const config = try cur.bytes(device.config.len);
    @memcpy(&device.config, config);
    device.bar0_addr = try cur.int(u32);
    const transport = device.transport;
    if (try cur.int(u32) != transport.device_id) return error.Mismatch;
    if (try cur.int(u64) != transport.device_features) return error.Mismatch;
    transport.driver_features = try cur.int(u64);
    transport.device_feature_select = try cur.int(u32);
    transport.driver_feature_select = try cur.int(u32);
    transport.status = @bitCast(try cur.int(u8));
    transport.config_generation = try cur.int(u8);
    transport.queue_select = try cur.int(u16);
    const queue_count = try cur.int(u16);
    if (queue_count != transport.num_queues or queue_count != transport.queues.len) {
        return error.Mismatch;
    }
    transport.isr_status = @bitCast(try cur.int(u8));
    for (transport.queues) |*queue| {
        queue.size = try cur.int(u16);
        if (queue.size > queue.size_max) {
            return error.Mismatch;
        }
        queue.enable = try cur.int(u8) != 0;
        queue.notify_off = try cur.int(u16);
        queue.desc_addr = try cur.int(u64);
        queue.driver_addr = try cur.int(u64);
        queue.device_addr = try cur.int(u64);
    }
    const config_len = try cur.int(u32);
    if (config_len != transport.device_config.len) return error.Mismatch;
    @memcpy(transport.device_config, try cur.bytes(config_len));
    if (cur.off < cur.buf.len) {
        const bar4_addr = try cur.int(u64);
        if (device.bar4_size == 0) {
            if (bar4_addr != 0) return error.Mismatch;
        } else {
            device.bar4_addr = bar4_addr;
            if (bar4_addr != 0) {
                if (device.bar4_callback) |cb| cb(bar4_addr, device.bar4_userdata);
            }
        }
    }
    if (cur.off != cur.buf.len) return error.Mismatch;
}

pub fn serializeEcamHost(alloc: Allocator, ecam: *const pci.EcamHost) ![]u8 {
    var count: u16 = 0;
    for (ecam.slots) |slot| {
        if (slot != null) count += 1;
    }
    const entry_bytes = 2 * @sizeOf(u8) + pci.ecam.CONFIG_SPACE_SIZE;
    const serialized_bytes = @sizeOf(u16) + @as(usize, count) * entry_bytes;
    var out = Out{ .alloc = alloc };
    errdefer out.buf.deinit(alloc);
    try out.buf.ensureTotalCapacityPrecise(alloc, serialized_bytes);
    try out.int(u16, count);
    for (ecam.slots, 0..) |maybe_dev, idx| {
        const dev = maybe_dev orelse continue;
        try out.int(u8, @intCast(idx));
        try out.int(u8, @intFromBool(dev.present));
        try out.bytes(&dev.config);
    }
    assert(out.buf.items.len == serialized_bytes);
    const result = out.buf.items;
    out.buf = .empty;
    return result;
}

pub fn appendEcamHostSection(
    builder: *Builder,
    alloc: Allocator,
    name: []const u8,
    ecam: *const pci.EcamHost,
) !void {
    const data = try serializeEcamHost(alloc, ecam);
    defer alloc.free(data);
    try builder.section(name, data);
}

pub fn deserializeEcamHost(_: Allocator, ecam: *pci.EcamHost, data: []const u8) !void {
    var cur = Cursor{ .buf = data };
    const count = try cur.int(u16);
    var i: u16 = 0;
    while (i < count) : (i += 1) {
        const idx = try cur.int(u8);
        const present = try cur.int(u8) != 0;
        const cfg = try cur.bytes(pci.ecam.CONFIG_SPACE_SIZE);
        const dev = ecam.slots[idx] orelse return error.Mismatch;
        dev.present = present;
        @memcpy(&dev.config, cfg);
    }
    if (cur.off != cur.buf.len) return error.Mismatch;
}

fn validFsInodeName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |byte| {
        if (byte == '/' or byte == 0) return false;
    }
    return true;
}

pub fn serializeFs(alloc: Allocator, dev: *const virtio.Fs) ![]u8 {
    var non_root_count: u32 = 0;
    const inode_fixed_bytes = 5 * @sizeOf(u64) + @sizeOf(u8) + @sizeOf(u64);
    var serialized_bytes = transportSerializedBytes(&dev.transport) +
        dev.last_avail.len * @sizeOf(u16) +
        @sizeOf(u8) + 2 * @sizeOf(u64) + @sizeOf(u32);
    var size_it = dev.server.inodes.valueIterator();
    while (size_it.next()) |inode| {
        if (inode.nodeid == 1) continue;
        non_root_count += 1;
        serialized_bytes += inode_fixed_bytes + inode.name.len;
    }
    var out = Out{ .alloc = alloc };
    errdefer out.buf.deinit(alloc);
    try out.buf.ensureTotalCapacityPrecise(alloc, serialized_bytes);
    try serializeTransport(&out, &dev.transport);
    for (dev.last_avail) |cursor| try out.int(u16, cursor);
    try out.int(u8, @intFromBool(dev.server.initialized));
    try out.int(u64, dev.server.next_nodeid);
    try out.int(u64, dev.server.next_fh);
    try out.int(u32, non_root_count);
    var it = dev.server.inodes.valueIterator();
    while (it.next()) |inode| {
        if (inode.nodeid == 1) continue;
        try out.int(u64, inode.nodeid);
        try out.int(u64, inode.key.dev);
        try out.int(u64, inode.key.ino);
        try out.int(u64, inode.parent_id);
        try out.int(u64, inode.nlookup);
        const flags: u8 = @as(u8, @intFromBool(inode.is_dir)) |
            (@as(u8, @intFromBool(inode.is_symlink)) << 1);
        try out.int(u8, flags);
        try out.blob(inode.name);
    }
    assert(out.buf.items.len == serialized_bytes);
    const result = out.buf.items;
    out.buf = .empty;
    return result;
}

pub fn appendFsSection(
    builder: *Builder,
    alloc: Allocator,
    name: []const u8,
    dev: *const virtio.Fs,
) !void {
    const data = try serializeFs(alloc, dev);
    defer alloc.free(data);
    try builder.section(name, data);
}

pub fn deserializeFs(_: Allocator, dev: *virtio.Fs, data: []const u8) !void {
    var cur = Cursor{ .buf = data };
    dev.server.resetState();
    try deserializeTransport(&cur, &dev.transport);
    for (&dev.last_avail) |*cursor| cursor.* = try cur.int(u16);
    dev.server.initialized = (try cur.int(u8)) != 0;
    dev.server.next_nodeid = try cur.int(u64);
    dev.server.next_fh = try cur.int(u64);
    const inode_count = try cur.int(u32);
    var i: u32 = 0;
    while (i < inode_count) : (i += 1) {
        const nodeid = try cur.int(u64);
        const key_dev = try cur.int(u64);
        const key_ino = try cur.int(u64);
        const parent_id = try cur.int(u64);
        const nlookup = try cur.int(u64);
        const flags = try cur.int(u8);
        const name = try cur.blob();
        if (!dev.server.access_enabled) continue;
        if (nodeid <= 1 or !validFsInodeName(name)) return error.Mismatch;
        const owned_name = try dev.server.alloc.dupe(u8, name);
        errdefer dev.server.alloc.free(owned_name);
        try dev.server.inodes.put(nodeid, .{
            .nodeid = nodeid,
            .key = .{ .dev = key_dev, .ino = key_ino },
            .parent_id = parent_id,
            .name = owned_name,
            .nlookup = nlookup,
            .dir_fd = null,
            .dir_fd_owned = false,
            .is_dir = flags & 1 != 0,
            .is_symlink = flags & 2 != 0,
        });
        try dev.server.ino_to_id.put(.{ .dev = key_dev, .ino = key_ino }, nodeid);
    }
    if (cur.off != cur.buf.len) return error.Mismatch;
}

pub fn serializeUart(alloc: Allocator, uart: *virtio.Uart) ![]u8 {
    var rx_copy: [virtio.Uart.RX_FIFO_SIZE]u8 = undefined;
    var rx_len: usize = 0;
    uart.rx_mutex.lockUncancelable(global.io());
    rx_len = @min(uart.rx_len, virtio.Uart.RX_FIFO_SIZE);
    for (0..rx_len) |i| {
        rx_copy[i] = uart.rx_fifo[(uart.rx_head + i) % virtio.Uart.RX_FIFO_SIZE];
    }
    uart.rx_mutex.unlock(global.io());

    const serialized_bytes = 6 * @sizeOf(u32) + @sizeOf(u8) + @sizeOf(u64) + rx_len;
    var out = Out{ .alloc = alloc };
    errdefer out.buf.deinit(alloc);
    try out.buf.ensureTotalCapacityPrecise(alloc, serialized_bytes);
    try out.int(u32, uart.cr);
    try out.int(u32, uart.lcr_h);
    try out.int(u32, uart.ibrd);
    try out.int(u32, uart.fbrd);
    try out.int(u32, uart.imsc);
    try out.int(u32, uart.ifls);
    try out.int(u8, @intFromBool(uart.irq_level));
    try out.blob(rx_copy[0..rx_len]);
    assert(out.buf.items.len == serialized_bytes);
    const result = out.buf.items;
    out.buf = .empty;
    return result;
}

pub fn appendUartSection(
    builder: *Builder,
    alloc: Allocator,
    name: []const u8,
    uart: *virtio.Uart,
) !void {
    const data = try serializeUart(alloc, uart);
    defer alloc.free(data);
    try builder.section(name, data);
}

pub fn deserializeUart(_: Allocator, uart: *virtio.Uart, data: []const u8) !void {
    var cur = Cursor{ .buf = data };
    const cr = try cur.int(u32);
    const lcr_h = try cur.int(u32);
    const ibrd = try cur.int(u32);
    const fbrd = try cur.int(u32);
    const imsc = try cur.int(u32);
    const ifls = try cur.int(u32);
    const irq_level = (try cur.int(u8)) != 0;
    const rx_bytes = try cur.blob();
    if (rx_bytes.len > virtio.Uart.RX_FIFO_SIZE) return error.Mismatch;
    if (cur.off != cur.buf.len) return error.Mismatch;

    uart.cr = cr;
    uart.lcr_h = lcr_h;
    uart.ibrd = ibrd;
    uart.fbrd = fbrd;
    uart.imsc = imsc;
    uart.ifls = ifls;
    uart.irq_level = irq_level;
    uart.rx_irq_enabled.store((imsc & (virtio.uart.INT.RX | virtio.uart.INT.RT)) != 0, .release);

    uart.rx_mutex.lockUncancelable(global.io());
    @memcpy(uart.rx_fifo[0..rx_bytes.len], rx_bytes);
    uart.rx_head = 0;
    uart.rx_len = rx_bytes.len;
    uart.rx_has_data.store(rx_bytes.len > 0, .release);
    uart.rx_mutex.unlock(global.io());
}

pub fn serializeSnd(alloc: Allocator, snd: *const virtio.Snd) ![]u8 {
    const state = snd.snapshotState();
    const serialized_bytes = transportSerializedBytes(snd.transport) +
        6 * @sizeOf(u16) + 2 * @sizeOf(u32);
    var out = Out{ .alloc = alloc };
    errdefer out.buf.deinit(alloc);
    try out.buf.ensureTotalCapacityPrecise(alloc, serialized_bytes);
    try serializeTransport(&out, snd.transport);
    try out.int(u16, state.ctrl_last_avail);
    try out.int(u16, state.tx_last_avail);
    try out.int(u32, state.buffer_bytes);
    try out.int(u32, state.period_bytes);
    try out.int(u16, state.channels);
    try out.int(u16, state.format);
    try out.int(u16, state.rate);
    try out.int(u16, state.stream_state);
    assert(out.buf.items.len == serialized_bytes);
    const result = out.buf.items;
    out.buf = .empty;
    return result;
}

pub fn appendSndSection(
    builder: *Builder,
    alloc: Allocator,
    name: []const u8,
    snd: *const virtio.Snd,
) !void {
    const data = try serializeSnd(alloc, snd);
    defer alloc.free(data);
    try builder.section(name, data);
}

pub fn deserializeSnd(_: Allocator, snd: *virtio.Snd, data: []const u8) !void {
    var cur = Cursor{ .buf = data };
    try deserializeTransport(&cur, snd.transport);
    const state = virtio.snd.SnapshotState{
        .ctrl_last_avail = try cur.int(u16),
        .tx_last_avail = try cur.int(u16),
        .buffer_bytes = try cur.int(u32),
        .period_bytes = try cur.int(u32),
        .channels = @intCast(try cur.int(u16)),
        .format = @intCast(try cur.int(u16)),
        .rate = @intCast(try cur.int(u16)),
        .stream_state = @intCast(try cur.int(u16)),
    };
    if (cur.off != cur.buf.len) return error.Mismatch;
    try snd.restoreSnapshotState(state);
}

pub const GicCodec = DeviceCodec(gic_mod.Gic, appendGicSection, deserializeGic);
pub const IccCodec = DeviceCodec(icc_mod.IccHandler, appendIccSection, deserializeIcc);
pub const SndCodec = DeviceCodec(virtio.Snd, appendSndSection, deserializeSnd);
pub const PciDeviceCodec = DeviceCodec(
    pci.VirtioPciDevice,
    appendPciDeviceSection,
    deserializePciDevice,
);
pub const EcamHostCodec = DeviceCodec(pci.EcamHost, appendEcamHostSection, deserializeEcamHost);
pub const FsCodec = DeviceCodec(virtio.Fs, appendFsSection, deserializeFs);
pub const ConsoleCodec = DeviceCodec(virtio.Console, appendConsoleSection, deserializeConsole);
pub const BlockCodec = DeviceCodec(virtio.Block, appendBlockSection, deserializeBlock);
pub const RngCodec = DeviceCodec(virtio.Rng, appendRngSection, deserializeRng);
pub const NetCodec = DeviceCodec(virtio.Net, appendNetSection, deserializeNet);
pub const InputCodec = DeviceCodec(virtio.Input, appendInputSection, deserializeInput);
pub const P9Codec = DeviceCodec(virtio.P9, appendP9Section, deserializeP9);
pub const GpuCodec = DeviceCodec(virtio.Gpu, appendGpuSection, deserializeGpu);

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test {
    // Force analysis of every codec on all hosts. The x86/KVM machine
    // is the only consumer of the Snd and PCI codecs, and Zig's lazy
    // analysis let a merge delete them without any macOS build or test
    // noticing — this makes that class of rot loud everywhere.
    testing.refAllDecls(@This());
}

test "snapshot: ICC CPU-interface state roundtrips" {
    var states = [_]icc_mod.IccState{
        .{
            .pmr = 0xF0,
            .bpr0 = 2,
            .bpr1 = 3,
            .igrpen0 = false,
            .igrpen1 = true,
            .running_priority = 0x80,
            .ctlr = 0x2,
        },
        .{}, // secondary CPU still at reset defaults
    };
    var handler = icc_mod.IccHandler{ .gic = undefined, .states = &states };

    const data = try serializeIcc(testing.allocator, &handler);
    defer testing.allocator.free(data);

    var restored_states = [_]icc_mod.IccState{ .{}, .{} };
    var restored = icc_mod.IccHandler{ .gic = undefined, .states = &restored_states };
    try deserializeIcc(testing.allocator, &restored, data);

    try testing.expectEqual(states[0], restored_states[0]);
    try testing.expectEqual(states[1], restored_states[1]);

    // An image from a bigger machine restores the CPUs that exist.
    var one_state = [_]icc_mod.IccState{.{}};
    var smaller = icc_mod.IccHandler{ .gic = undefined, .states = &one_state };
    try deserializeIcc(testing.allocator, &smaller, data);
    try testing.expectEqual(states[0], one_state[0]);

    // Truncated payloads error instead of half-applying.
    try testing.expectError(
        error.Truncated,
        deserializeIcc(testing.allocator, &restored, data[0 .. data.len - 1]),
    );
}

test "snapshot: container roundtrip and unknown sections" {
    var b = try Builder.init(testing.allocator);
    defer b.deinit();
    try b.section("alpha", "aaa");
    try b.section("beta", "bb-bb");
    const bytes = try b.finish();
    defer testing.allocator.free(bytes);

    const r = try Reader.init(bytes);
    try testing.expectEqualStrings("aaa", r.section("alpha").?);
    try testing.expectEqualStrings("bb-bb", r.section("beta").?);
    try testing.expect(r.section("gamma") == null);

    try testing.expectError(error.BadMagic, Reader.init("XXXXXXXX\x01\x00\x00\x00"));
}

test "snapshot: malformed section size does not overflow" {
    var bytes: [MAGIC.len + 4 + 1 + 1 + 8]u8 = undefined;
    @memcpy(bytes[0..MAGIC.len], MAGIC);
    std.mem.writeInt(u32, bytes[MAGIC.len..][0..4], VERSION, .little);
    bytes[MAGIC.len + 4] = 1;
    bytes[MAGIC.len + 5] = 'x';
    std.mem.writeInt(u64, bytes[bytes.len - 8 ..][0..8], std.math.maxInt(u64), .little);

    try testing.expectError(error.Malformed, Reader.init(&bytes));
}

test "snapshot: reader rejects a malformed suffix after a valid section" {
    var bytes: [MAGIC.len + @sizeOf(u32) + 1 + 1 + @sizeOf(u64) + 1 + 1]u8 = undefined;
    @memcpy(bytes[0..MAGIC.len], MAGIC);
    std.mem.writeInt(u32, bytes[MAGIC.len..][0..4], VERSION, .little);

    var offset: usize = MAGIC.len + @sizeOf(u32);
    bytes[offset] = 1;
    offset += 1;
    bytes[offset] = 'x';
    offset += 1;
    std.mem.writeInt(u64, bytes[offset..][0..8], 1, .little);
    offset += @sizeOf(u64);
    bytes[offset] = 'a';
    offset += 1;
    bytes[offset] = 0xFF;

    try testing.expectError(error.Malformed, Reader.init(&bytes));
}

test "snapshot: builder rejects section names above the wire limit" {
    var builder = try Builder.init(testing.allocator);
    defer builder.deinit();
    var name: [std.math.maxInt(u8) + 1]u8 = @splat('x');
    try testing.expectError(error.NameTooLong, builder.section(&name, "data"));
}

test "snapshot: gic state roundtrip" {
    const gic = try gic_mod.Gic.init(testing.allocator, 2);
    defer gic.deinit();
    gic.ctlr = 0x33;
    gic.spis[10].enabled = true;
    gic.spis[10].pending = true;
    gic.spis[10].priority = 0x40;
    gic.spis[10].target_cpu = 1;
    gic.redists[1].waker = 7;
    gic.redists[1].sgi_ppi[27].pending = true;

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    const data = try serializeGic(counted.allocator(), gic);
    defer counted.allocator().free(data);
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(data.len, counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 0), counted.resize_index);

    const gic2 = try gic_mod.Gic.init(testing.allocator, 2);
    defer gic2.deinit();
    try deserializeGic(testing.allocator, gic2, data);
    try testing.expectEqual(@as(u32, 0x33), gic2.ctlr);
    try testing.expect(gic2.spis[10].enabled and gic2.spis[10].pending);
    try testing.expectEqual(@as(u8, 0x40), gic2.spis[10].priority);
    try testing.expectEqual(@as(u8, 1), gic2.spis[10].target_cpu);
    try testing.expectEqual(@as(u32, 7), gic2.redists[1].waker);
    try testing.expect(gic2.redists[1].sgi_ppi[27].pending);
}

test "snapshot: GIC section assembly allocation profile" {
    const gic = try gic_mod.Gic.init(testing.allocator, 2);
    defer gic.deinit();

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    const alloc = counted.allocator();
    var builder = try Builder.init(alloc);
    defer builder.deinit();
    try appendGicSection(&builder, alloc, "gic", gic);
    const bytes = try builder.finish();
    defer alloc.free(bytes);

    const reader = try Reader.init(bytes);
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(@as(usize, 1053), counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 2), counted.resize_index);
    try testing.expectEqual(@as(usize, 593), reader.section("gic").?.len);
}

test "snapshot: twelve-queue PCI device roundtrip" {
    const queue_count: u16 = 12;
    const config_bytes: usize = 12;
    const device = try pci.VirtioPciDevice.init(
        testing.allocator,
        3,
        1 << 1,
        queue_count,
        config_bytes,
    );
    defer device.deinit();
    device.writeConfig(0x10, 4, 0xd008_0000);
    device.transport.driver_features = 1 << 1;
    device.transport.status = @bitCast(@as(u8, 0x0f));
    device.transport.queue_select = queue_count - 1;
    device.transport.queues[11] = .{
        .size_max = 128,
        .size = 64,
        .enable = true,
        .notify_off = 11,
        .desc_addr = 0x4000_0000,
        .driver_addr = 0x4001_0000,
        .device_addr = 0x4002_0000,
    };
    @memset(device.transport.device_config, 0xa5);

    const data = try serializePciDevice(testing.allocator, device);
    defer testing.allocator.free(data);
    const restored = try pci.VirtioPciDevice.init(
        testing.allocator,
        3,
        1 << 1,
        queue_count,
        config_bytes,
    );
    defer restored.deinit();
    restored.transport.setQueueSizeMax(queue_count - 1, 128);
    try deserializePciDevice(testing.allocator, restored, data);

    try testing.expectEqual(@as(u32, 0xd008_0000), restored.bar0_addr);
    try testing.expectEqual(queue_count, restored.transport.num_queues);
    try testing.expectEqual(queue_count - 1, restored.transport.queue_select);
    try testing.expectEqual(device.transport.queues[11], restored.transport.queues[11]);
    try testing.expectEqualSlices(
        u8,
        device.transport.device_config,
        restored.transport.device_config,
    );
}

test "snapshot: console device roundtrip (multiport)" {
    const con = try virtio.Console.init(testing.allocator, &.{"org.qemu.guest_agent.0"});
    defer con.deinit();
    con.transport.status = @bitCast(@as(u8, 0x0F));
    con.transport.driver_features = 0xdead_beef;
    con.transport.queues[0].ready = true;
    con.transport.queues[0].desc_addr = 0x4000_0000;
    con.receive_last_avail = 17;
    con.input_buffer.head = virtio.Console.INPUT_BUFFER_MAX - 4;
    try con.queueInput("pending host input");
    con.ports[0].input_buffer.head = virtio.Console.INPUT_BUFFER_MAX - 3;
    try con.queuePortInput(1, "agent bytes");
    con.ports[0].guest_open = true;

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    const data = try serializeConsole(counted.allocator(), con);
    defer counted.allocator().free(data);
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(data.len, counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 0), counted.resize_index);

    const con2 = try virtio.Console.init(testing.allocator, &.{"org.qemu.guest_agent.0"});
    defer con2.deinit();
    try deserializeConsole(testing.allocator, con2, data);
    try testing.expectEqual(@as(u8, 0x0F), @as(u8, @bitCast(con2.transport.status)));
    try testing.expectEqual(@as(u64, 0xdead_beef), con2.transport.driver_features);
    try testing.expect(con2.transport.queues[0].ready);
    try testing.expectEqual(@as(u64, 0x4000_0000), con2.transport.queues[0].desc_addr);
    try testing.expectEqual(@as(u16, 17), con2.receive_last_avail);
    try testing.expectEqualStrings("pending host input", con2.input_buffer.firstSlice());
    try testing.expectEqualStrings("agent bytes", con2.ports[0].input_buffer.firstSlice());
    try testing.expect(con2.ports[0].guest_open);
}

test "snapshot: console section assembly allocation profile" {
    const con = try virtio.Console.init(testing.allocator, &.{"org.qemu.guest_agent.0"});
    defer con.deinit();
    try con.queueInput("pending host input");
    try con.queuePortInput(1, "agent bytes");

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    const alloc = counted.allocator();
    var builder = try Builder.init(alloc);
    defer builder.deinit();
    try appendConsoleSection(&builder, alloc, "console", con);
    const bytes = try builder.finish();
    defer alloc.free(bytes);

    const reader = try Reader.init(bytes);
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(@as(usize, 582), counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 2), counted.resize_index);
    try testing.expectEqual(@as(usize, 275), reader.section("console").?.len);
}

test "snapshot: block device roundtrip" {
    const blk = try virtio.Block.init(testing.allocator);
    defer blk.deinit();
    blk.transport.status = @bitCast(@as(u8, 0x0F));
    blk.transport.driver_features = 0xfeed_face;
    blk.transport.queues[0].ready = true;
    blk.transport.queues[0].device_addr = 0x5000_0000;
    blk.request_last_avail = 23;

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    const data = try serializeBlock(counted.allocator(), blk);
    defer counted.allocator().free(data);
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(data.len, counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 0), counted.resize_index);

    const blk2 = try virtio.Block.init(testing.allocator);
    defer blk2.deinit();
    try deserializeBlock(testing.allocator, blk2, data);
    try testing.expectEqual(@as(u8, 0x0F), @as(u8, @bitCast(blk2.transport.status)));
    try testing.expectEqual(@as(u64, 0xfeed_face), blk2.transport.driver_features);
    try testing.expect(blk2.transport.queues[0].ready);
    try testing.expectEqual(@as(u64, 0x5000_0000), blk2.transport.queues[0].device_addr);
    try testing.expectEqual(@as(u16, 23), blk2.request_last_avail);
}

test "snapshot: block section assembly allocation profile" {
    const blk = try virtio.Block.init(testing.allocator);
    defer blk.deinit();

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    const alloc = counted.allocator();
    var builder = try Builder.init(alloc);
    defer builder.deinit();
    try appendBlockSection(&builder, alloc, "blk1", blk);
    const bytes = try builder.finish();
    defer alloc.free(bytes);

    const reader = try Reader.init(bytes);
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(@as(usize, 140), counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 1), counted.resize_index);
    try testing.expectEqual(@as(usize, 59), reader.section("blk1").?.len);
}

test "snapshot: RNG device roundtrip" {
    const rng = try virtio.Rng.init(testing.allocator);
    defer rng.deinit();
    rng.transport.status = @bitCast(@as(u8, 0x0F));
    rng.transport.queues[0].ready = true;
    rng.transport.queues[0].driver_addr = 0x6000_0000;
    rng.last_avail = 29;

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    const data = try serializeRng(counted.allocator(), rng);
    defer counted.allocator().free(data);
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(data.len, counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 0), counted.resize_index);

    const rng2 = try virtio.Rng.init(testing.allocator);
    defer rng2.deinit();
    try deserializeRng(testing.allocator, rng2, data);
    try testing.expectEqual(@as(u8, 0x0F), @as(u8, @bitCast(rng2.transport.status)));
    try testing.expect(rng2.transport.queues[0].ready);
    try testing.expectEqual(@as(u64, 0x6000_0000), rng2.transport.queues[0].driver_addr);
    try testing.expectEqual(@as(u16, 29), rng2.last_avail);
}

test "snapshot: RNG section assembly allocation profile" {
    const rng = try virtio.Rng.init(testing.allocator);
    defer rng.deinit();

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    const alloc = counted.allocator();
    var builder = try Builder.init(alloc);
    defer builder.deinit();
    try appendRngSection(&builder, alloc, "rng", rng);
    const bytes = try builder.finish();
    defer alloc.free(bytes);

    const reader = try Reader.init(bytes);
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(@as(usize, 140), counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 1), counted.resize_index);
    try testing.expectEqual(@as(usize, 59), reader.section("rng").?.len);
}

test "snapshot: network device roundtrip" {
    const net = try virtio.Net.init(testing.allocator);
    defer net.deinit();
    net.transport.status = @bitCast(@as(u8, 0x0F));
    net.transport.queues[0].ready = true;
    net.transport.queues[1].ready = true;
    net.transport.queues[1].desc_addr = 0x7000_0000;
    net.rx_last_avail = 31;
    net.tx_last_avail = 37;

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    const data = try serializeNet(counted.allocator(), net);
    defer counted.allocator().free(data);
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(data.len, counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 0), counted.resize_index);

    const net2 = try virtio.Net.init(testing.allocator);
    defer net2.deinit();
    try deserializeNet(testing.allocator, net2, data);
    try testing.expectEqual(@as(u8, 0x0F), @as(u8, @bitCast(net2.transport.status)));
    try testing.expect(net2.transport.queues[0].ready);
    try testing.expect(net2.transport.queues[1].ready);
    try testing.expectEqual(@as(u64, 0x7000_0000), net2.transport.queues[1].desc_addr);
    try testing.expectEqual(@as(u16, 31), net2.rx_last_avail);
    try testing.expectEqual(@as(u16, 37), net2.tx_last_avail);
}

test "snapshot: network section assembly allocation profile" {
    const net = try virtio.Net.init(testing.allocator);
    defer net.deinit();

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    const alloc = counted.allocator();
    var builder = try Builder.init(alloc);
    defer builder.deinit();
    try appendNetSection(&builder, alloc, "net", net);
    const bytes = try builder.finish();
    defer alloc.free(bytes);

    const reader = try Reader.init(bytes);
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(@as(usize, 140), counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 1), counted.resize_index);
    try testing.expectEqual(@as(usize, 88), reader.section("net").?.len);
}

test "snapshot: input device roundtrip" {
    const input = try virtio.Input.init(testing.allocator, .keyboard);
    defer input.deinit();
    input.transport.status = @bitCast(@as(u8, 0x0F));
    input.transport.queues[0].ready = true;
    input.transport.queues[1].ready = true;
    input.transport.queues[0].device_addr = 0x8000_0000;
    input.event_last_avail = 41;
    input.status_last_avail = 43;

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    const data = try serializeInput(counted.allocator(), input);
    defer counted.allocator().free(data);
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(data.len, counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 0), counted.resize_index);

    const input2 = try virtio.Input.init(testing.allocator, .keyboard);
    defer input2.deinit();
    try deserializeInput(testing.allocator, input2, data);
    try testing.expectEqual(@as(u8, 0x0F), @as(u8, @bitCast(input2.transport.status)));
    try testing.expect(input2.transport.queues[0].ready);
    try testing.expect(input2.transport.queues[1].ready);
    try testing.expectEqual(@as(u64, 0x8000_0000), input2.transport.queues[0].device_addr);
    try testing.expectEqual(@as(u16, 41), input2.event_last_avail);
    try testing.expectEqual(@as(u16, 43), input2.status_last_avail);
}

test "snapshot: input section assembly allocation profile" {
    const input = try virtio.Input.init(testing.allocator, .keyboard);
    defer input.deinit();

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    const alloc = counted.allocator();
    var builder = try Builder.init(alloc);
    defer builder.deinit();
    try appendInputSection(&builder, alloc, "kbd", input);
    const bytes = try builder.finish();
    defer alloc.free(bytes);

    const reader = try Reader.init(bytes);
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(@as(usize, 140), counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 1), counted.resize_index);
    try testing.expectEqual(@as(usize, 88), reader.section("kbd").?.len);
}

test "snapshot: P9 device roundtrip with fids" {
    const dev = try virtio.P9.init(testing.allocator, "hostshare", ".", false);
    defer dev.deinit();
    dev.transport.status = @bitCast(@as(u8, 0x0F));
    dev.transport.queues[0].ready = true;
    dev.server.msize = 64 * 1024;
    dev.last_avail = 47;
    try dev.server.restoreFid(testing.allocator, 3, "src", null);
    try dev.server.restoreFid(testing.allocator, 9, "src/machine", null);

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    const data = try serializeP9(counted.allocator(), dev);
    defer counted.allocator().free(data);
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(data.len, counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 0), counted.resize_index);

    const dev2 = try virtio.P9.init(testing.allocator, "hostshare", ".", false);
    defer dev2.deinit();
    try deserializeP9(testing.allocator, dev2, data);
    try testing.expectEqual(@as(u8, 0x0F), @as(u8, @bitCast(dev2.transport.status)));
    try testing.expect(dev2.transport.queues[0].ready);
    try testing.expectEqual(@as(u32, 64 * 1024), dev2.server.msize);
    try testing.expectEqual(@as(u16, 47), dev2.last_avail);
    try testing.expectEqual(@as(usize, 2), dev2.server.fids.count());
    try testing.expectEqualStrings("src", dev2.server.fids.get(3).?.rel);
    try testing.expectEqualStrings("src/machine", dev2.server.fids.get(9).?.rel);
}

test "snapshot: P9 section assembly allocation profile" {
    const dev = try virtio.P9.init(testing.allocator, "hostshare", ".", false);
    defer dev.deinit();
    try dev.server.restoreFid(testing.allocator, 3, "src", null);
    try dev.server.restoreFid(testing.allocator, 9, "src/machine", null);

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    const alloc = counted.allocator();
    var builder = try Builder.init(alloc);
    defer builder.deinit();
    try appendP9Section(&builder, alloc, "p9", dev);
    const bytes = try builder.finish();
    defer alloc.free(bytes);

    const reader = try Reader.init(bytes);
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(@as(usize, 140), counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 1), counted.resize_index);
    try testing.expectEqual(@as(usize, 113), reader.section("p9").?.len);
}

test "snapshot: gpu 2D framebuffer survives roundtrip" {
    const gpu = try virtio.Gpu.init(testing.allocator, false);
    defer gpu.deinit();

    // A 4x2 scanout resource with a known pixel pattern (4*2*4 = 32 bytes).
    var pattern: [32]u8 = undefined;
    for (&pattern, 0..) |*b, i| b.* = @truncate(i * 3 + 1);
    try gpu.restore2dResource(7, 2, 4, 2, &pattern);
    const res = gpu.resources.getPtr(7).?;
    gpu.scanout_resource_id = 7;
    gpu.setDisplaySize(4, 2);
    gpu.transport.status = @bitCast(@as(u8, 0x0F));

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    const data = try serializeGpu(counted.allocator(), gpu);
    defer counted.allocator().free(data);
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(data.len, counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 0), counted.resize_index);

    const gpu2 = try virtio.Gpu.init(testing.allocator, false);
    defer gpu2.deinit();
    try deserializeGpu(testing.allocator, gpu2, data);

    try testing.expectEqual(@as(u32, 7), gpu2.scanout_resource_id);
    try testing.expectEqual(@as(u32, 4), gpu2.display_width);
    try testing.expectEqual(@as(u32, 2), gpu2.display_height);
    try testing.expectEqual(@as(u8, 0x0F), @as(u8, @bitCast(gpu2.transport.status)));
    const r2 = gpu2.resources.getPtr(7).?;
    try testing.expectEqual(@as(u32, 4), r2.width);
    try testing.expectEqual(@as(u32, 2), r2.height);
    try testing.expectEqualSlices(u8, res.host_data, r2.host_data);
    // Restored scanout serves the same pixels.
    const view = gpu2.scanout().?;
    try testing.expectEqual(@as(u32, 4), view.width);
    try testing.expectEqualSlices(u8, res.host_data, view.data);
}

test "snapshot: GPU section assembly allocation profile" {
    const gpu = try virtio.Gpu.init(testing.allocator, false);
    defer gpu.deinit();
    const pattern: [32]u8 = @splat(0xA5);
    try gpu.restore2dResource(7, 2, 4, 2, &pattern);
    gpu.scanout_resource_id = 7;

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    const alloc = counted.allocator();
    var builder = try Builder.init(alloc);
    defer builder.deinit();
    try appendGpuSection(&builder, alloc, "gpu", gpu);
    const bytes = try builder.finish();
    defer alloc.free(bytes);

    const reader = try Reader.init(bytes);
    const section = reader.section("gpu").?;
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(@as(usize, 410), counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 2), counted.resize_index);
    try testing.expectEqual(@as(usize, 164), section.len);

    const restored = try virtio.Gpu.init(testing.allocator, false);
    defer restored.deinit();
    try deserializeGpu(testing.allocator, restored, section);
    const restored_resource = restored.resources.getPtr(7).?;
    try testing.expectEqualSlices(u8, &pattern, restored_resource.host_data);
}

test "snapshot: VcpuState is a stable extern layout" {
    // 31 GP + pc + cpsr + fpcr + fpsr + 35 sys = 70 u64s + 512 SIMD bytes.
    try testing.expectEqual(@as(usize, 70 * 8 + 512), @sizeOf(VcpuState));
    try testing.expectEqual(sys_regs.len, @as(usize, 35));
}

test "snapshot: isolated P9 restore retains queues without reopening host fids" {
    const io = @import("../global.zig").io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    {
        const file = try tmp.dir.createFile(io, "host.txt", .{});
        defer file.close(io);
        try file.writePositionalAll(io, "host content", 0);
    }
    const dev = try virtio.P9.init(testing.allocator, "host", root, false);
    defer dev.deinit();
    dev.transport.queues[0].ready = true;
    dev.last_avail = 47;
    try dev.server.restoreFid(testing.allocator, 9, "host.txt", 0);
    // A snapshot can carry write/truncate flags. Isolation must apply before
    // restore attempts any host open, not only to subsequent guest requests.
    dev.server.fids.getPtr(9).?.open_linux_flags = 0o1001;
    const data = try serializeP9(testing.allocator, dev);
    defer testing.allocator.free(data);

    const restored = try virtio.P9.init(testing.allocator, "host", root, false);
    defer restored.deinit();
    restored.server.access_enabled = false;
    try deserializeP9(testing.allocator, restored, data);
    try testing.expect(restored.transport.queues[0].ready);
    try testing.expectEqual(@as(u16, 47), restored.last_avail);
    try testing.expect(!restored.server.access_enabled);
    try testing.expectEqual(@as(usize, 0), restored.server.fids.count());
    const file = try tmp.dir.openFile(io, "host.txt", .{});
    defer file.close(io);
    var content: [32]u8 = undefined;
    const len = try file.readPositionalAll(io, &content, 0);
    try testing.expectEqualStrings("host content", content[0..len]);
}

test "snapshot: PCI device BAR4/5 SHM address roundtrip invokes callback" {
    const dev = try pci.VirtioPciDevice.init(testing.allocator, 16, 0, 2, 16);
    defer dev.deinit();
    dev.setShmRegion(1, 256 * 1024 * 1024, 0x1_0000_0000);
    dev.writeConfig(pci.virtio_pci.BAR4_CONFIG_OFFSET, 4, 0x8000_0000);
    dev.writeConfig(pci.virtio_pci.BAR5_CONFIG_OFFSET, 4, 0x0000_0002);
    try testing.expectEqual(@as(u64, 0x2_8000_0000), dev.getBar4Addr());

    const data = try serializePciDevice(testing.allocator, dev);
    defer testing.allocator.free(data);

    const CbCtx = struct {
        assigned: u64 = 0,
        fn onBar4(addr: u64, ud: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ud));
            self.assigned = addr;
        }
    };
    var cb_ctx = CbCtx{};
    const restored = try pci.VirtioPciDevice.init(testing.allocator, 16, 0, 2, 16);
    defer restored.deinit();
    restored.setShmRegion(1, 256 * 1024 * 1024, 0x1_0000_0000);
    restored.setBar4Callback(CbCtx.onBar4, &cb_ctx);
    try deserializePciDevice(testing.allocator, restored, data);

    try testing.expectEqual(@as(u64, 0x2_8000_0000), restored.getBar4Addr());
    try testing.expectEqual(@as(u64, 0x2_8000_0000), cb_ctx.assigned);
}

test "snapshot: ECAM host config spaces roundtrip" {
    const host = try pci.EcamHost.init(testing.allocator, true);
    defer host.deinit();
    try host.addDevice(0, 0, pci.PciDevice.initVirtioBlock(0x1000_0000));
    try host.addDevice(2, 0, pci.PciDevice.initVirtioConsole(0x1002_0000));
    host.write(pci.ecam.ECAM_BASE + 0x10, 4, 0x1008_0000);

    const data = try serializeEcamHost(testing.allocator, host);
    defer testing.allocator.free(data);

    const restored = try pci.EcamHost.init(testing.allocator, true);
    defer restored.deinit();
    try restored.addDevice(0, 0, pci.PciDevice.initVirtioBlock(0x1000_0000));
    try restored.addDevice(2, 0, pci.PciDevice.initVirtioConsole(0x1002_0000));
    try deserializeEcamHost(testing.allocator, restored, data);

    try testing.expectEqual(@as(u64, 0x1008_0000), restored.read(pci.ecam.ECAM_BASE + 0x10, 4));
}

test "snapshot: virtio-fs device roundtrip preserves inodes and honors isolation" {
    const dev = try virtio.Fs.init(testing.allocator, "host", ".", false);
    defer dev.deinit();
    dev.transport.status = @bitCast(@as(u8, 0x0F));
    dev.transport.queues[1].ready = true;
    dev.last_avail = .{ 3, 19 };
    dev.server.initialized = true;
    dev.server.next_nodeid = 5;
    dev.server.next_fh = 11;
    const owned = try dev.server.alloc.dupe(u8, "readme.txt");
    try dev.server.inodes.put(2, .{
        .nodeid = 2,
        .key = .{ .dev = 7, .ino = 99 },
        .parent_id = 1,
        .name = owned,
        .nlookup = 2,
        .is_dir = false,
        .is_symlink = false,
    });

    const data = try serializeFs(testing.allocator, dev);
    defer testing.allocator.free(data);

    const restored = try virtio.Fs.init(testing.allocator, "host", ".", false);
    defer restored.deinit();
    try deserializeFs(testing.allocator, restored, data);
    try testing.expectEqual(@as(u16, 3), restored.last_avail[0]);
    try testing.expectEqual(@as(u16, 19), restored.last_avail[1]);
    try testing.expect(restored.server.initialized);
    try testing.expectEqual(@as(u64, 5), restored.server.next_nodeid);
    try testing.expectEqual(@as(u64, 11), restored.server.next_fh);
    const node = restored.server.inodes.get(2).?;
    try testing.expectEqualStrings("readme.txt", node.name);
    try testing.expectEqual(@as(u64, 1), node.parent_id);

    // Isolated host skips restoring host inodes while preserving queues.
    const isolated = try virtio.Fs.init(testing.allocator, "host", ".", false);
    defer isolated.deinit();
    isolated.server.access_enabled = false;
    try deserializeFs(testing.allocator, isolated, data);
    try testing.expectEqual(@as(u16, 19), isolated.last_avail[1]);
    try testing.expectEqual(@as(usize, 0), isolated.server.inodes.count());
}

test "snapshot: PL011 UART registers and wrapped RX FIFO roundtrip" {
    var uart = virtio.Uart.init();
    uart.cr = 0x0301;
    uart.lcr_h = 0x70;
    uart.ibrd = 12;
    uart.fbrd = 34;
    uart.imsc = virtio.uart.INT.RX;
    uart.ifls = 0x12;
    uart.irq_level = true;
    uart.rx_head = virtio.Uart.RX_FIFO_SIZE - 3;
    uart.queueInput("hello!");

    const data = try serializeUart(testing.allocator, &uart);
    defer testing.allocator.free(data);

    var restored = virtio.Uart.init();
    try deserializeUart(testing.allocator, &restored, data);
    try testing.expectEqual(@as(u32, 0x0301), restored.cr);
    try testing.expectEqual(@as(u32, 0x70), restored.lcr_h);
    try testing.expectEqual(@as(u32, 12), restored.ibrd);
    try testing.expectEqual(@as(u32, 34), restored.fbrd);
    try testing.expectEqual(virtio.uart.INT.RX, restored.imsc);
    try testing.expect(restored.irq_level);
    try testing.expect(restored.rx_irq_enabled.load(.acquire));
    var out: [6]u8 = undefined;
    for (&out) |*b| b.* = @truncate(restored.read(virtio.uart.Reg.UARTDR));
    try testing.expectEqualStrings("hello!", &out);
}
