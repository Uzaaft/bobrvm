//! Reproducible microbenchmark suite for bobrvm performance verification.
//!
//! Run with:
//!   zig build bench -Doptimize=ReleaseFast
//!   zig build bench -Doptimize=ReleaseFast -- --json benchmarks/baseline.json

const std = @import("std");
const builtin = @import("builtin");
const bobrvm = @import("bobrvm");

const Allocator = std.mem.Allocator;
const global = bobrvm.global;
const GuestMemory = bobrvm.guest_memory.GuestMemory;
const ring = bobrvm.virtio.ring;
const mmio = bobrvm.virtio.mmio;
const Uart = bobrvm.virtio.uart.Uart;
const UartReg = bobrvm.virtio.uart.Reg;
const UartOutput = bobrvm.virtio.uart.Output;
const Console = bobrvm.virtio.Console;
const Block = bobrvm.virtio.Block;
const Net = bobrvm.virtio.Net;
const p9 = bobrvm.fs.p9;
const virtio_fs = bobrvm.fs.virtio_fs;
const gpu_mod = bobrvm.gpu;
const virtio_gpu = bobrvm.virtio.gpu;

const Gic = @typeInfo(@typeInfo(@FieldType(bobrvm.machine.Machine, "gic_device")).optional.child).pointer.child;
const EcamHost = @typeInfo(@typeInfo(@FieldType(bobrvm.machine.Machine, "ecam_host")).optional.child).pointer.child;
const PciDevice = @typeInfo(@TypeOf(EcamHost.addDevice)).@"fn".param_types[3].?;
const MiniNat = @FieldType(bobrvm.machine.Machine, "nat");

pub const std_options: std.Options = .{
    .log_level = .err,
};

const BenchResult = struct {
    name: []const u8,
    category: []const u8,
    iterations: u64,
    total_ns: u64,
    ns_per_op: f64,
    ops_per_sec: f64,
    unit: []const u8,
    extra: []const u8 = "",
};

const SuiteReport = struct {
    schema_version: u32 = 1,
    optimize_mode: []const u8,
    arch: []const u8,
    os: []const u8,
    benchmarks: []const BenchResult,
};

fn nowNs() u64 {
    return @intCast(std.Io.Clock.awake.now(global.io()).nanoseconds);
}

fn writeStdout(bytes: []const u8) !void {
    var remaining = bytes;
    while (remaining.len > 0) {
        const written = std.c.write(std.posix.STDOUT_FILENO, remaining.ptr, remaining.len);
        if (written <= 0) return error.WriteFailed;
        remaining = remaining[@intCast(written)..];
    }
}

const ResultList = struct {
    items: std.ArrayListUnmanaged(BenchResult) = .empty,
    arena: std.heap.ArenaAllocator,

    fn init(backing: Allocator) ResultList {
        return .{ .arena = std.heap.ArenaAllocator.init(backing) };
    }

    fn deinit(self: *ResultList, backing: Allocator) void {
        self.items.deinit(backing);
        self.arena.deinit();
    }

    fn fmtExtra(self: *ResultList, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), fmt, args);
    }
};

fn ensureDirPath(io: std.Io, dir: []const u8) !void {
    if (dir.len == 0) return;
    if (std.Io.Dir.cwd().access(io, dir, .{})) {
        return;
    } else |_| {}

    // Walk upward until an existing ancestor (which may be a symlink such as
    // `/tmp` -> `/private/tmp` on macOS) is found, then create only the
    // missing relative suffix beneath it.
    var cur = dir;
    while (std.fs.path.dirname(cur)) |parent| {
        if (parent.len == 0 or std.mem.eql(u8, parent, cur)) break;
        if (std.Io.Dir.cwd().access(io, parent, .{})) {
            var base = try std.Io.Dir.cwd().openDir(io, parent, .{});
            defer base.close(io);
            var rel = dir[parent.len..];
            while (rel.len > 0 and rel[0] == '/') rel = rel[1..];
            if (rel.len > 0) try base.createDirPath(io, rel);
            return;
        } else |_| {}
        cur = parent;
    }
    try std.Io.Dir.cwd().createDirPath(io, dir);
}

fn recordResult(
    results: *ResultList,
    alloc: Allocator,
    name: []const u8,
    category: []const u8,
    iterations: u64,
    total_ns: u64,
    unit: []const u8,
    extra: []const u8,
) !void {
    const safe_ns: f64 = if (total_ns == 0) 1.0 else @floatFromInt(total_ns);
    const iters_f: f64 = @floatFromInt(iterations);
    const ns_per_op = safe_ns / iters_f;
    const ops_per_sec = (iters_f * 1e9) / safe_ns;
    try results.items.append(alloc, .{
        .name = name,
        .category = category,
        .iterations = iterations,
        .total_ns = total_ns,
        .ns_per_op = ns_per_op,
        .ops_per_sec = ops_per_sec,
        .unit = unit,
        .extra = extra,
    });
}

// =============================================================================
// 1. GICv3 benchmarks (#9 finding 4)
// =============================================================================

fn benchGic(alloc: Allocator, results: *ResultList) !void {
    const gic = try Gic.init(alloc, 16);
    defer gic.deinit();

    // Enable Group 1 NS on distributor (GICD_CTLR = 0x0000).
    gic.distWrite(0x0000, 4, (1 << 1) | (1 << 4) | (1 << 5));
    // Enable SPIs 32..159 (GICD_ISENABLER = 0x0100, registers 1..4).
    for (1..5) |reg_idx| {
        gic.distWrite(0x0100 + @as(u64, reg_idx) * 4, 4, 0xFFFF_FFFF);
    }
    // Set edge-triggered for SPIs (GICD_ICFGR = 0x0C00) for clean ack/eoi cycles.
    for (2..10) |reg_idx| {
        gic.distWrite(0x0C00 + @as(u64, reg_idx) * 4, 4, 0xAAAA_AAAA);
    }
    // Set priorities to 0x80 (GICD_IPRIORITYR = 0x0400).
    for (8..40) |reg_idx| {
        gic.distWrite(0x0400 + @as(u64, reg_idx) * 4, 4, 0x8080_8080);
    }

    var sink: u64 = 0;

    // 1a. hasDeliverableIrq with 0 pending IRQs (worst-case full scan, 16 vCPUs).
    {
        const iters: u64 = 1_000_000;
        for (0..10_000) |i| sink +%= @intFromBool(gic.hasDeliverableIrq(@intCast(i & 15)));
        const t0 = nowNs();
        for (0..iters) |i| {
            sink +%= @intFromBool(gic.hasDeliverableIrq(@intCast(i & 15)));
        }
        const dt = nowNs() - t0;
        try recordResult(results, alloc, "gic_has_deliverable_0irq_16cpu", "vm", iters, dt, "call", "");
    }

    // 1b. hasDeliverableIrq with 1 pending SPI near the end of the table (SPI 150).
    {
        gic.setSpiPending(150, true);
        defer gic.setSpiPending(150, false);
        const iters: u64 = 1_000_000;
        for (0..10_000) |_| sink +%= @intFromBool(gic.hasDeliverableIrq(0));
        const t0 = nowNs();
        for (0..iters) |_| {
            sink +%= @intFromBool(gic.hasDeliverableIrq(0));
        }
        const dt = nowNs() - t0;
        try recordResult(results, alloc, "gic_has_deliverable_1irq_16cpu", "vm", iters, dt, "call", "spi=150");
    }

    // 1c. hasDeliverableIrq + highestPending (peekInterruptForGroup) with 16 pending SPIs.
    {
        for (0..16) |i| gic.setSpiPending(@intCast(40 + i * 7), true);
        defer {
            for (0..16) |i| gic.setSpiPending(@intCast(40 + i * 7), false);
        }
        const iters: u64 = 1_000_000;
        const t0 = nowNs();
        for (0..iters) |_| {
            sink +%= @intFromBool(gic.hasDeliverableIrq(0));
        }
        const dt = nowNs() - t0;
        try recordResult(results, alloc, "gic_has_deliverable_16irq_16cpu", "vm", iters, dt, "call", "");

        const t1 = nowNs();
        for (0..iters) |_| {
            sink +%= gic.peekInterruptForGroup(0, 1, 0xF0);
        }
        const dt_peek = nowNs() - t1;
        try recordResult(results, alloc, "gic_highest_pending_16irq_16cpu", "vm", iters, dt_peek, "call", "");
    }

    // 1d. highestPending with 0 pending IRQs.
    {
        const iters: u64 = 1_000_000;
        const t0 = nowNs();
        for (0..iters) |_| {
            sink +%= gic.peekInterruptForGroup(0, 1, 0xF0);
        }
        const dt = nowNs() - t0;
        try recordResult(results, alloc, "gic_highest_pending_0irq_16cpu", "vm", iters, dt, "call", "");
    }

    // 1e. Full SPI raise + ack + EOI cycle.
    {
        const iters: u64 = 500_000;
        const t0 = nowNs();
        for (0..iters) |i| {
            const intid: u32 = @intCast(32 + (i & 127));
            gic.setSpiPending(intid, true);
            const acked = gic.ackInterruptForGroup(0, 1, 0xF0);
            gic.endInterrupt(0, acked);
            sink +%= acked;
        }
        const dt = nowNs() - t0;
        try recordResult(results, alloc, "gic_raise_ack_eoi_16cpu", "vm", iters, dt, "cycle", "");
    }

    std.mem.doNotOptimizeAway(&sink);
}

// =============================================================================
// 2. VM.regions lookup & PCI ECAM benchmarks (#9 finding 9)
// =============================================================================

fn benchVmRegions(alloc: Allocator, results: *ResultList) !void {
    if (comptime builtin.os.tag != .macos) return;

    const vm_mod = bobrvm.hypervisor.backend.vm;
    const vm = vm_mod.VM.create(alloc) catch return;
    defer vm.destroy();

    const ram_base: u64 = 0x4000_0000;
    const ram_size: usize = 4 * 1024 * 1024;
    _ = try vm.map(ram_base, ram_size, vm_mod.MEM_READ_WRITE);

    var sink: u64 = 0;

    // 2a. 1 region (RAM only).
    {
        const iters: u64 = 2_000_000;
        const t0 = nowNs();
        for (0..iters) |i| {
            const addr = ram_base + ((i * 64) & (ram_size - 64));
            if (vm.getHostMemory(addr, 64)) |slice| {
                sink +%= @intFromPtr(slice.ptr);
            }
        }
        const dt = nowNs() - t0;
        try recordResult(results, alloc, "vm_get_host_memory_1_region", "vm", iters, dt, "lookup", "");
    }

    // 2b. 1,000 regions (RAM + 999 16 KiB Venus-style mapExisting blobs).
    const page_size: usize = 16 * 1024;
    const extra_regions: usize = 999;
    const blob_total = extra_regions * page_size;
    const blob_mem = try std.posix.mmap(
        null,
        blob_total,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    defer std.posix.munmap(blob_mem);

    const blob_base: u64 = 0x1_0000_0000;
    var mapped: usize = 0;
    errdefer {
        for (0..mapped) |i| {
            vm.unmap(blob_base + @as(u64, i) * page_size, page_size) catch {};
        }
    }
    for (0..extra_regions) |i| {
        const slice: []align(4096) u8 = @alignCast(blob_mem[i * page_size ..][0..page_size]);
        try vm.mapExisting(slice, blob_base + @as(u64, i) * page_size, vm_mod.MEM_READ_WRITE);
        mapped += 1;
    }

    // Target the last blob region (worst-case linear scan).
    {
        const iters: u64 = 200_000;
        const last_addr = blob_base + @as(u64, extra_regions - 1) * page_size;
        const t0 = nowNs();
        for (0..iters) |i| {
            const addr = last_addr + ((i * 64) & (page_size - 64));
            if (vm.getHostMemory(addr, 64)) |slice| {
                sink +%= @intFromPtr(slice.ptr);
            }
        }
        const dt = nowNs() - t0;
        try recordResult(
            results,
            alloc,
            "vm_get_host_memory_1000_regions",
            "vm",
            iters,
            dt,
            "lookup",
            "tail-region",
        );
    }

    for (0..mapped) |i| {
        vm.unmap(blob_base + @as(u64, i) * page_size, page_size) catch {};
    }
    std.mem.doNotOptimizeAway(&sink);
}

fn benchPciEcam(alloc: Allocator, results: *ResultList) !void {
    const ecam = try EcamHost.init(alloc, true);
    defer ecam.deinit();

    // Populate 16 PCI devices on bus 0 (devices 0..15).
    for (0..16) |dev_idx| {
        const dev = PciDevice.initVirtioBlock(@intCast(0x1000_0000 + dev_idx * 0x10000));
        try ecam.addDevice(@intCast(dev_idx), 0, dev);
    }

    const ecam_base: u64 = 0x3c00_0000;
    const dev0_cmd_addr = ecam_base + (0 << 15) + 0x04;
    const dev15_cmd_addr = ecam_base + (15 << 15) + 0x04;
    var sink: u64 = 0;

    // 2c. ECAM 4B write (direct indexed slot lookup to device 0).
    {
        const iters: u64 = 1_000_000;
        const t0 = nowNs();
        for (0..iters) |i| {
            ecam.write(dev0_cmd_addr, 4, @intCast(i & 0xFFFF));
        }
        const dt = nowNs() - t0;
        sink +%= ecam.read(dev0_cmd_addr, 4);
        try recordResult(results, alloc, "pci_ecam_write_4b_16dev", "vm", iters, dt, "write", "");
    }

    // 2d. ECAM 4B write + updateConfigRange 4B sync (mirrors ecamMmioWrite in machine/main.zig).
    {
        const iters: u64 = 200_000;
        var dword_bytes: [4]u8 = .{ 0, 0, 0, 0 };
        const t0 = nowNs();
        for (0..iters) |i| {
            const val: u32 = @intCast(i & 0xFFFF);
            ecam.write(dev15_cmd_addr, 4, val);
            std.mem.writeInt(u32, &dword_bytes, val, .little);
            ecam.updateConfigRange(15, 0, 0x04, &dword_bytes);
        }
        const dt = nowNs() - t0;
        sink +%= ecam.read(dev15_cmd_addr, 4);
        try recordResult(
            results,
            alloc,
            "pci_ecam_write_4b_range_sync",
            "vm",
            iters,
            dt,
            "write",
            "4B-range-sync",
        );
    }

    std.mem.doNotOptimizeAway(&sink);
}

// =============================================================================
// 3. Virtqueue split-ring drain/push throughput (#10 finding 5)
// =============================================================================

const RingFixture = struct {
    ram: []u8,
    base: u64 = 0x4000_0000,

    fn getMem(self: *RingFixture, addr: u64, len: usize) ?[]u8 {
        if (addr < self.base) return null;
        const off = addr - self.base;
        if (off > self.ram.len or len > self.ram.len - off) return null;
        return self.ram[@intCast(off)..][0..len];
    }
};

fn benchVirtqueueRing(alloc: Allocator, results: *ResultList) !void {
    const qnum: u16 = 256;
    const ram = try alloc.alloc(u8, 64 * 1024);
    defer alloc.free(ram);
    @memset(ram, 0);

    var fix = RingFixture{ .ram = ram };
    const mem = GuestMemory.bind(RingFixture, &fix, RingFixture.getMem);

    const desc_off: usize = 0;
    const avail_off: usize = 4096;
    const used_off: usize = 8192;
    const buf_off: usize = 16384;

    const qc = mmio.QueueConfig{
        .num = qnum,
        .ready = true,
        .desc_addr = fix.base + desc_off,
        .driver_addr = fix.base + avail_off,
        .device_addr = fix.base + used_off,
    };

    // Populate 256 single-descriptor entries pointing into guest buffer space.
    for (0..qnum) |i| {
        const d = ram[desc_off + i * 16 ..][0..16];
        std.mem.writeInt(u64, d[0..8], fix.base + buf_off + i * 128, .little);
        std.mem.writeInt(u32, d[8..12], 128, .little);
        std.mem.writeInt(u16, d[12..14], 0, .little);
        std.mem.writeInt(u16, d[14..16], 0, .little);
        std.mem.writeInt(u16, ram[avail_off + 4 + i * 2 ..][0..2], @intCast(i), .little);
    }

    const batches: u64 = 10_000; // 10,000 * 256 = 2,560,000 chains

    // 3a. Production QueueView batched drain/push path.
    {
        const features = ring.Features.EVENT_IDX | ring.Features.INDIRECT_DESC;
        var last_avail: u16 = 0;
        var avail_idx: u16 = 0;
        var descs: [ring.Chain.MAX_CHAIN]ring.Desc = undefined;
        var sink: u64 = 0;

        const t0 = nowNs();
        for (0..batches) |_| {
            avail_idx +%= qnum;
            std.mem.writeInt(u16, ram[avail_off + 2 ..][0..2], avail_idx, .little);

            var view = ring.QueueView.init(qc, features, mem).?;
            var processed: u16 = 0;
            while (last_avail != view.avail_idx and processed < qc.num) : (processed += 1) {
                const head = view.availHead(last_avail).?;
                last_avail +%= 1;
                const count = view.collectChain(head, &descs);
                sink +%= descs[0].len + count;
                view.pushUsed(head, 128);
            }
            view.setAvailEvent(last_avail);
            sink +%= @intFromBool(view.commitUsed());
        }
        const dt = nowNs() - t0;
        std.mem.doNotOptimizeAway(&sink);
        try recordResult(
            results,
            alloc,
            "virtqueue_drain_push_256_batch",
            "io",
            batches,
            dt,
            "batch(256)",
            "queue-view",
        );
    }

    // 3b. Legacy per-entry helper comparison row.
    {
        std.mem.writeInt(u16, ram[avail_off + 2 ..][0..2], 0, .little);
        std.mem.writeInt(u16, ram[used_off + 2 ..][0..2], 0, .little);

        var last_avail: u16 = 0;
        var avail_idx: u16 = 0;
        var sink: u64 = 0;

        const t0 = nowNs();
        for (0..batches) |_| {
            avail_idx +%= qnum;
            std.mem.writeInt(u16, ram[avail_off + 2 ..][0..2], avail_idx, .little);

            const cur_avail = ring.availIdxMemory(qc, mem).?;
            var processed: u16 = 0;
            while (last_avail != cur_avail and processed < qc.num) : (processed += 1) {
                const head = ring.availEntryMemory(qc, last_avail, mem).?;
                last_avail +%= 1;
                const chain = ring.Chain.collectMemory(qc, head, mem);
                sink +%= chain.descs[0].len;
                ring.pushUsedMemory(qc, head, 128, mem);
            }
        }
        const dt = nowNs() - t0;
        std.mem.doNotOptimizeAway(&sink);
        try recordResult(
            results,
            alloc,
            "virtqueue_drain_push_256_legacy",
            "io",
            batches,
            dt,
            "batch(256)",
            "legacy-helpers",
        );
    }
}

// =============================================================================
// 4. 9P2000.L server benchmarks (#10 finding 4)
// =============================================================================

const P9Payload = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,

    fn u16v(self: *P9Payload, v: u16) *P9Payload {
        std.mem.writeInt(u16, self.buf[self.len..][0..2], v, .little);
        self.len += 2;
        return self;
    }
    fn u32v(self: *P9Payload, v: u32) *P9Payload {
        std.mem.writeInt(u32, self.buf[self.len..][0..4], v, .little);
        self.len += 4;
        return self;
    }
    fn u64v(self: *P9Payload, v: u64) *P9Payload {
        std.mem.writeInt(u64, self.buf[self.len..][0..8], v, .little);
        self.len += 8;
        return self;
    }
    fn str(self: *P9Payload, s: []const u8) *P9Payload {
        _ = self.u16v(@intCast(s.len));
        @memcpy(self.buf[self.len..][0..s.len], s);
        self.len += s.len;
        return self;
    }
    fn slice(self: *const P9Payload) []const u8 {
        return self.buf[0..self.len];
    }
};

fn buildP9Msg(out: []u8, msg_type: u8, tag: u16, payload: []const u8) []const u8 {
    const total = 7 + payload.len;
    std.mem.writeInt(u32, out[0..4], @intCast(total), .little);
    out[4] = msg_type;
    std.mem.writeInt(u16, out[5..7], tag, .little);
    @memcpy(out[7..total], payload);
    return out[0..total];
}

fn benchP9(alloc: Allocator, results: *ResultList) !void {
    const io = global.io();
    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "/tmp/bobrvm-bench-p9-{d}", .{std.c.getpid()});
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try ensureDirPath(io, root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    // Create 3,000 files in root/bigdir.
    var path_buf: [256]u8 = undefined;
    const bigdir = try std.fmt.bufPrint(&path_buf, "{s}/bigdir", .{root});
    try ensureDirPath(io, bigdir);
    for (0..3000) |i| {
        const fpath = try std.fmt.bufPrint(&path_buf, "{s}/bigdir/f{d:0>4}.txt", .{ root, i });
        const f = try std.Io.Dir.cwd().createFile(io, fpath, .{});
        f.close(io);
    }

    // Create 6-level deep path root/a/b/c/d/e/leaf.txt.
    const deep_dir = try std.fmt.bufPrint(&path_buf, "{s}/a/b/c/d/e", .{root});
    try ensureDirPath(io, deep_dir);
    const leaf_path = try std.fmt.bufPrint(&path_buf, "{s}/a/b/c/d/e/leaf.txt", .{root});
    {
        const f = try std.Io.Dir.cwd().createFile(io, leaf_path, .{});
        f.close(io);
    }

    // Create 1 MiB file root/blob.bin.
    const blob_path = try std.fmt.bufPrint(&path_buf, "{s}/blob.bin", .{root});
    const one_mb = try alloc.alloc(u8, 1024 * 1024);
    defer alloc.free(one_mb);
    @memset(one_mb, 0x5A);
    {
        const f = try std.Io.Dir.cwd().createFile(io, blob_path, .{});
        defer f.close(io);
        try f.writePositionalAll(io, one_mb, 0);
    }

    var srv = try p9.P9Server.init(alloc, root);
    defer srv.deinit();

    const req_buf = try alloc.alloc(u8, p9.MSIZE_MAX + 64);
    defer alloc.free(req_buf);
    const resp_buf = try alloc.alloc(u8, p9.MSIZE_MAX + 64);
    defer alloc.free(resp_buf);

    // Tversion + Tattach (root fid = 1).
    {
        var pl = P9Payload{};
        const req = buildP9Msg(req_buf, p9.Tversion, 0xFFFF, pl.u32v(p9.MSIZE_MAX).str("9P2000.L").slice());
        _ = srv.handle(req, resp_buf);
    }
    {
        var pl = P9Payload{};
        const req = buildP9Msg(
            req_buf,
            p9.Tattach,
            1,
            pl.u32v(1).u32v(0xFFFF_FFFF).str("").str("").u32v(0).slice(),
        );
        _ = srv.handle(req, resp_buf);
    }

    // Walk fid 2 -> bigdir and Tlopen it.
    {
        var pl = P9Payload{};
        const req = buildP9Msg(req_buf, p9.Twalk, 2, pl.u32v(1).u32v(2).u16v(1).str("bigdir").slice());
        _ = srv.handle(req, resp_buf);
    }
    {
        var pl = P9Payload{};
        const req = buildP9Msg(req_buf, p9.Tlopen, 3, pl.u32v(2).u32v(0).slice());
        _ = srv.handle(req, resp_buf);
    }

    var sink: u64 = 0;

    // 4a. Treaddir full scan of 3,000-entry directory (8 KiB chunks, like Linux v9fs).
    {
        const iters: u64 = 3;
        var entries_seen: u64 = 0;
        const t0 = nowNs();
        for (0..iters) |_| {
            var offset: u64 = 0;
            while (true) {
                var pl = P9Payload{};
                const req = buildP9Msg(req_buf, p9.Treaddir, 4, pl.u32v(2).u64v(offset).u32v(8192).slice());
                const n = srv.handle(req, resp_buf);
                if (n < 11 or resp_buf[4] != p9.Treaddir + 1) break;
                const count = std.mem.readInt(u32, resp_buf[7..11], .little);
                if (count == 0) break;
                // Advance offset to the last dirent's offset field (bytes 13..21 of each entry).
                var pos: usize = 11;
                const end = 11 + count;
                while (pos + 24 <= end) {
                    const next_off = std.mem.readInt(u64, resp_buf[pos + 13 ..][0..8], .little);
                    const name_len = std.mem.readInt(u16, resp_buf[pos + 22 ..][0..2], .little);
                    offset = next_off;
                    pos += 24 + name_len;
                    entries_seen += 1;
                }
            }
        }
        const dt = nowNs() - t0;
        sink +%= entries_seen;
        const extra = try results.fmtExtra("entries/scan={d}", .{entries_seen / iters});
        try recordResult(results, alloc, "p9_treaddir_3000_entries", "io", iters, dt, "full-scan", extra);
    }

    // 4b. Deep Twalk (6 components) + Tgetattr + Tclunk.
    {
        var walk_pl = P9Payload{};
        _ = walk_pl.u32v(1).u32v(10).u16v(6).str("a").str("b").str("c").str("d").str("e").str("leaf.txt");
        var walk_msg: [256]u8 = undefined;
        const walk_req = buildP9Msg(&walk_msg, p9.Twalk, 5, walk_pl.slice());

        var getattr_pl = P9Payload{};
        _ = getattr_pl.u32v(10).u64v(0x7ff);
        var getattr_msg: [64]u8 = undefined;
        const getattr_req = buildP9Msg(&getattr_msg, p9.Tgetattr, 6, getattr_pl.slice());

        var clunk_pl = P9Payload{};
        _ = clunk_pl.u32v(10);
        var clunk_msg: [32]u8 = undefined;
        const clunk_req = buildP9Msg(&clunk_msg, p9.Tclunk, 7, clunk_pl.slice());

        const iters: u64 = 2_000;
        const t0 = nowNs();
        for (0..iters) |_| {
            sink +%= srv.handle(walk_req, resp_buf);
            sink +%= srv.handle(getattr_req, resp_buf);
            sink +%= srv.handle(clunk_req, resp_buf);
        }
        const dt = nowNs() - t0;
        try recordResult(results, alloc, "p9_twalk_deep6_tgetattr", "io", iters, dt, "op", "");

        // 4b2. Repeated Tgetattr on a cached deep-6 fid (no root-to-leaf re-walk).
        sink +%= srv.handle(walk_req, resp_buf);
        const stat_iters: u64 = 10_000;
        const t_stat = nowNs();
        for (0..stat_iters) |_| {
            sink +%= srv.handle(getattr_req, resp_buf);
        }
        const dt_stat = nowNs() - t_stat;
        sink +%= srv.handle(clunk_req, resp_buf);
        try recordResult(results, alloc, "p9_cached_dirfd_tgetattr_deep6", "io", stat_iters, dt_stat, "stat", "cached-parent-fd");
    }

    // 4e. virtio-fs (FUSE 7.x) deep lookup/getattr + 1 MiB read on the same tree.
    {
        var fs_srv = try virtio_fs.VirtioFsServer.init(alloc, root);
        defer fs_srv.deinit();

        const buildFuse = struct {
            fn call(buf: []u8, opcode: u32, unique: u64, nodeid: u64, body: []const u8) []const u8 {
                const total = @sizeOf(virtio_fs.FuseInHeader) + body.len;
                const hdr = virtio_fs.FuseInHeader{
                    .len = @intCast(total),
                    .opcode = opcode,
                    .unique = unique,
                    .nodeid = nodeid,
                    .uid = 0,
                    .gid = 0,
                    .pid = 1,
                    .padding = 0,
                };
                @memcpy(buf[0..40], std.mem.asBytes(&hdr));
                @memcpy(buf[40..total], body);
                return buf[0..total];
            }
        }.call;

        const init_in = virtio_fs.FuseInitIn{
            .major = 7,
            .minor = 31,
            .max_readahead = 128 * 1024,
            .flags = virtio_fs.FUSE_BIG_WRITES | virtio_fs.FUSE_MAX_PAGES,
        };
        _ = fs_srv.handle(buildFuse(req_buf, virtio_fs.FUSE_INIT, 1, 0, std.mem.asBytes(&init_in)), resp_buf);

        // Walk a/b/c/d/e/leaf.txt once to get parent dir nodeid and leaf nodeid.
        var cur_id: u64 = virtio_fs.FUSE_ROOT_ID;
        for ([_][]const u8{ "a\x00", "b\x00", "c\x00", "d\x00", "e\x00", "leaf.txt\x00" }) |comp| {
            const n = fs_srv.handle(buildFuse(req_buf, virtio_fs.FUSE_LOOKUP, 2, cur_id, comp), resp_buf);
            if (n >= 16 + @sizeOf(virtio_fs.FuseEntryOut)) {
                cur_id = std.mem.bytesToValue(virtio_fs.FuseEntryOut, resp_buf[16 .. 16 + 128]).nodeid;
            }
        }
        const leaf_id = cur_id;

        var getattr_msg: [64]u8 = undefined;
        const gin = virtio_fs.FuseGetattrIn{ .getattr_flags = 0, .dummy = 0, .fh = 0 };
        const getattr_req = buildFuse(&getattr_msg, virtio_fs.FUSE_GETATTR, 3, leaf_id, std.mem.asBytes(&gin));

        const stat_iters: u64 = 10_000;
        const t_fs_stat = nowNs();
        for (0..stat_iters) |_| {
            sink +%= fs_srv.handle(getattr_req, resp_buf);
        }
        const dt_fs_stat = nowNs() - t_fs_stat;
        try recordResult(results, alloc, "virtiofs_getattr_deep6", "io", stat_iters, dt_fs_stat, "stat", "fuse7-dirfd");

        // Open blob.bin and benchmark 1 MiB read.
        const blob_n = fs_srv.handle(
            buildFuse(req_buf, virtio_fs.FUSE_LOOKUP, 4, virtio_fs.FUSE_ROOT_ID, "blob.bin\x00"),
            resp_buf,
        );
        const blob_id = if (blob_n >= 16 + 128)
            std.mem.bytesToValue(virtio_fs.FuseEntryOut, resp_buf[16 .. 16 + 128]).nodeid
        else
            0;
        const oin = virtio_fs.FuseOpenIn{ .flags = 0, .open_flags = 0 };
        _ = fs_srv.handle(buildFuse(req_buf, virtio_fs.FUSE_OPEN, 5, blob_id, std.mem.asBytes(&oin)), resp_buf);
        const blob_fh = std.mem.bytesToValue(virtio_fs.FuseOpenOut, resp_buf[16..32]).fh;

        const read_iters: u64 = 100;
        const t_fs_read = nowNs();
        for (0..read_iters) |_| {
            const rin = virtio_fs.FuseReadIn{
                .fh = blob_fh,
                .offset = 0,
                .size = 1024 * 1024,
                .read_flags = 0,
                .lock_owner = 0,
                .flags = 0,
                .padding = 0,
            };
            var rhdr: [16]u8 = undefined;
            var iov = [_]std.posix.iovec{.{ .base = one_mb.ptr, .len = one_mb.len }};
            const hdr = virtio_fs.FuseInHeader{
                .len = 80,
                .opcode = virtio_fs.FUSE_READ,
                .unique = 6,
                .nodeid = blob_id,
                .uid = 0,
                .gid = 0,
                .pid = 1,
                .padding = 0,
            };
            sink +%= fs_srv.handleReadVectored(hdr, rin, &rhdr, &iov);
        }
        const dt_fs_read = nowNs() - t_fs_read;
        try recordResult(results, alloc, "virtiofs_read_1mb_zerocopy", "io", read_iters, dt_fs_read, "MiB", "preadv");
    }

    // Walk fid 3 -> blob.bin and open read-write (O_RDWR = 2).
    {
        var pl = P9Payload{};
        const req = buildP9Msg(req_buf, p9.Twalk, 8, pl.u32v(1).u32v(3).u16v(1).str("blob.bin").slice());
        _ = srv.handle(req, resp_buf);
    }
    {
        var pl = P9Payload{};
        const req = buildP9Msg(req_buf, p9.Tlopen, 9, pl.u32v(3).u32v(2).slice());
        _ = srv.handle(req, resp_buf);
    }

    // 4c. 1 MiB Tread in chunk_size chunks.
    const chunk_size: u32 = p9.MSIZE_MAX - 64;
    {
        const iters: u64 = 100;
        const t0 = nowNs();
        for (0..iters) |_| {
            var off: u64 = 0;
            while (off < 1024 * 1024) {
                const want: u32 = @intCast(@min(@as(u64, chunk_size), 1024 * 1024 - off));
                var pl = P9Payload{};
                const req = buildP9Msg(req_buf, p9.Tread, 10, pl.u32v(3).u64v(off).u32v(want).slice());
                const n = srv.handle(req, resp_buf);
                sink +%= n;
                off += want;
            }
        }
        const dt = nowNs() - t0;
        try recordResult(results, alloc, "p9_tread_1mb", "io", iters, dt, "MiB", "");
    }

    // 4d. 1 MiB Twrite in chunk_size chunks.
    {
        const iters: u64 = 100;
        const t0 = nowNs();
        for (0..iters) |_| {
            var off: u64 = 0;
            while (off < 1024 * 1024) {
                const want: u32 = @intCast(@min(@as(u64, chunk_size), 1024 * 1024 - off));
                const total = 7 + 4 + 8 + 4 + want;
                std.mem.writeInt(u32, req_buf[0..4], @intCast(total), .little);
                req_buf[4] = p9.Twrite;
                std.mem.writeInt(u16, req_buf[5..7], 11, .little);
                std.mem.writeInt(u32, req_buf[7..11], 3, .little);
                std.mem.writeInt(u64, req_buf[11..19], off, .little);
                std.mem.writeInt(u32, req_buf[19..23], want, .little);
                @memcpy(req_buf[23..][0..want], one_mb[@intCast(off)..][0..want]);
                const n = srv.handle(req_buf[0..total], resp_buf);
                sink +%= n;
                off += want;
            }
        }
        const dt = nowNs() - t0;
        try recordResult(results, alloc, "p9_twrite_1mb", "io", iters, dt, "MiB", "");
    }

    std.mem.doNotOptimizeAway(&sink);
}

// =============================================================================
// 4b. Virtio-blk sync vs async throughput & MMIO kick latency
// =============================================================================

fn benchBlock(alloc: Allocator, results: *ResultList) !void {
    const io = global.io();
    var path_buf: [128]u8 = undefined;
    const disk_path = try std.fmt.bufPrint(&path_buf, "/tmp/bobrvm-bench-blk-{d}.img", .{std.c.getpid()});
    std.Io.Dir.cwd().deleteFile(io, disk_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, disk_path) catch {};

    const disk_size: usize = 4 * 1024 * 1024;
    {
        const f = try std.Io.Dir.cwd().createFile(io, disk_path, .{ .truncate = true });
        defer f.close(io);
        const page = try alloc.alloc(u8, 64 * 1024);
        defer alloc.free(page);
        @memset(page, 0xAB);
        var off: usize = 0;
        while (off < disk_size) : (off += page.len) {
            try f.writePositionalAll(io, page, off);
        }
    }

    const batch_ops: usize = 64;
    const block_bytes: usize = 4096;
    const qnum: u16 = 256;
    const ram_size: usize = 1024 * 1024;
    const ram = try alloc.alloc(u8, ram_size);
    defer alloc.free(ram);
    @memset(ram, 0);

    const desc_addr: u64 = 0x1000;
    const avail_addr: u64 = 0x4000;
    const used_addr: u64 = 0x5000;
    const reqs_addr: u64 = 0x8000;
    const status_addr: u64 = 0x9000;
    const data_addr: u64 = 0x10000;

    const setupBatch = struct {
        fn build(buf: []u8, n_ops: usize) void {
            for (0..n_ops) |i| {
                const req_off = reqs_addr + i * 16;
                std.mem.writeInt(u32, buf[@intCast(req_off)..][0..4], 0, .little); // IN (read)
                std.mem.writeInt(u32, buf[@intCast(req_off + 4)..][0..4], 0, .little);
                std.mem.writeInt(u64, buf[@intCast(req_off + 8)..][0..8], @intCast((i * 8) % 4096), .little);

                const d_base = i * 3;
                const d0 = buf[@intCast(desc_addr + d_base * 16)..][0..16];
                std.mem.writeInt(u64, d0[0..8], req_off, .little);
                std.mem.writeInt(u32, d0[8..12], 16, .little);
                std.mem.writeInt(u16, d0[12..14], ring.Desc.F_NEXT, .little);
                std.mem.writeInt(u16, d0[14..16], @intCast(d_base + 1), .little);

                const d1 = buf[@intCast(desc_addr + (d_base + 1) * 16)..][0..16];
                std.mem.writeInt(u64, d1[0..8], data_addr + i * block_bytes, .little);
                std.mem.writeInt(u32, d1[8..12], block_bytes, .little);
                std.mem.writeInt(u16, d1[12..14], ring.Desc.F_WRITE | ring.Desc.F_NEXT, .little);
                std.mem.writeInt(u16, d1[14..16], @intCast(d_base + 2), .little);

                const d2 = buf[@intCast(desc_addr + (d_base + 2) * 16)..][0..16];
                std.mem.writeInt(u64, d2[0..8], status_addr + i, .little);
                std.mem.writeInt(u32, d2[8..12], 1, .little);
                std.mem.writeInt(u16, d2[12..14], ring.Desc.F_WRITE, .little);
                std.mem.writeInt(u16, d2[14..16], 0, .little);
            }
        }
    }.build;
    setupBatch(ram, batch_ops);

    const iters: u64 = 100;
    var sink: u64 = 0;

    // 4b1. Synchronous blocking kick (64x 4 KiB reads per kick).
    {
        const blk = try Block.init(alloc);
        defer blk.deinit();
        try blk.attachDisk(disk_path, false);
        blk.setGuestMemory(GuestMemory.bindSlice(0, ram));
        blk.transport.queues[0] = .{
            .num = qnum,
            .ready = true,
            .desc_addr = desc_addr,
            .driver_addr = avail_addr,
            .device_addr = used_addr,
        };
        blk.write(@backingInt(mmio.Reg.status), 0x0C);

        var avail_idx: u16 = 0;
        std.mem.writeInt(u16, ram[@intCast(avail_addr + 2)..][0..2], 0, .little);
        std.mem.writeInt(u16, ram[@intCast(used_addr + 2)..][0..2], 0, .little);

        const t0 = nowNs();
        for (0..iters) |_| {
            for (0..batch_ops) |i| {
                const slot = avail_idx % qnum;
                std.mem.writeInt(
                    u16,
                    ram[@intCast(avail_addr + 4 + @as(usize, slot) * 2)..][0..2],
                    @intCast(i * 3),
                    .little,
                );
                avail_idx +%= 1;
            }
            std.mem.writeInt(u16, ram[@intCast(avail_addr + 2)..][0..2], avail_idx, .little);
            blk.write(@backingInt(mmio.Reg.queue_notify), 0);
            sink +%= std.mem.readInt(u16, ram[@intCast(used_addr + 2)..][0..2], .little);
        }
        const dt = nowNs() - t0;
        try recordResult(results, alloc, "virtio_blk_sync_64x4k_batch", "io", iters, dt, "batch(256KiB)", "sync-kick");
    }

    // 4b2. Async worker-pool mode: measure non-blocking MMIO kick return latency & e2e throughput.
    {
        const AsyncState = struct {
            ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
            fn onReady(self: *@This()) void {
                self.ready.store(true, .release);
            }
        };
        var astate = AsyncState{};
        const blk = try Block.init(alloc);
        defer blk.deinit();
        try blk.attachDisk(disk_path, false);
        blk.setGuestMemory(GuestMemory.bindSlice(0, ram));
        blk.setAsyncCompletion(bobrvm.virtio.blk.CompletionNotify.initRaw(
            struct {
                fn cb(ud: ?*anyopaque) void {
                    const s: *AsyncState = @ptrCast(@alignCast(ud));
                    s.onReady();
                }
            }.cb,
            &astate,
        ));
        blk.transport.queues[0] = .{
            .num = qnum,
            .ready = true,
            .desc_addr = desc_addr,
            .driver_addr = avail_addr,
            .device_addr = used_addr,
        };
        blk.write(@backingInt(mmio.Reg.status), 0x0C);

        var avail_idx: u16 = 0;
        std.mem.writeInt(u16, ram[@intCast(avail_addr + 2)..][0..2], 0, .little);
        std.mem.writeInt(u16, ram[@intCast(used_addr + 2)..][0..2], 0, .little);

        var total_kick_ns: u64 = 0;
        const t_e2e = nowNs();
        for (0..iters) |_| {
            for (0..batch_ops) |i| {
                const slot = avail_idx % qnum;
                std.mem.writeInt(
                    u16,
                    ram[@intCast(avail_addr + 4 + @as(usize, slot) * 2)..][0..2],
                    @intCast(i * 3),
                    .little,
                );
                avail_idx +%= 1;
            }
            std.mem.writeInt(u16, ram[@intCast(avail_addr + 2)..][0..2], avail_idx, .little);
            astate.ready.store(false, .release);
            const tk0 = nowNs();
            blk.write(@backingInt(mmio.Reg.queue_notify), 0);
            total_kick_ns += nowNs() - tk0;

            while (std.mem.readInt(u16, ram[@intCast(used_addr + 2)..][0..2], .little) != avail_idx) {
                blk.pollCompletions();
                if (std.mem.readInt(u16, ram[@intCast(used_addr + 2)..][0..2], .little) != avail_idx) {
                    std.atomic.spinLoopHint();
                }
            }
            sink +%= avail_idx;
        }
        const dt_e2e = nowNs() - t_e2e;
        try recordResult(results, alloc, "virtio_blk_async_kick_latency", "io", iters, total_kick_ns, "kick(64ops)", "non-blocking");
        try recordResult(results, alloc, "virtio_blk_async_64x4k_e2e", "io", iters, dt_e2e, "batch(256KiB)", "async-pool");
    }

    std.mem.doNotOptimizeAway(&sink);
}

// =============================================================================
// 5. MiniNat & PL011 UART benchmarks (#10 findings 1 & 6)
// =============================================================================

fn benchNetAndUart(alloc: Allocator, results: *ResultList) !void {
    // 5a. MiniNat handleFrame (98B & 1500B ICMP echo to gateway).
    {
        const Sink = struct {
            var committed_bytes: u64 = 0;

            fn reply(frame: []const u8, _: ?*anyopaque) void {
                committed_bytes +%= frame.len;
            }
        };

        var nat = MiniNat.init(alloc, .initRaw(Sink.reply, null));
        defer {
            nat.udp_flows.deinit();
            nat.tcp_flows.deinit();
            nat.icmp_flows.deinit();
            nat.listeners.deinit(alloc);
        }

        // Small 98B ICMP echo frame.
        {
            var req: [14 + 20 + 64]u8 = @as([(14 + 20 + 64)]u8, @splat(0));
            @memcpy(req[0..6], &[_]u8{ 0x52, 0x55, 0x0a, 0x00, 0x02, 0x02 });
            @memcpy(req[6..12], &[_]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 });
            std.mem.writeInt(u16, req[12..14], 0x0800, .big);
            req[14] = 0x45;
            std.mem.writeInt(u16, req[16..18], 20 + 64, .big);
            req[23] = 1; // ICMP
            @memcpy(req[26..30], &[_]u8{ 10, 0, 2, 15 });
            @memcpy(req[30..34], &[_]u8{ 10, 0, 2, 2 });
            req[34] = 8; // echo request

            const iters: u64 = 500_000;
            const t0 = nowNs();
            for (0..iters) |_| {
                nat.handleFrame(&req);
            }
            const dt = nowNs() - t0;
            try recordResult(results, alloc, "mininat_icmp_98b_handle_frame", "net", iters, dt, "frame", "");
        }

        // MTU-sized 1500B ICMP echo frame (exercises full checksum + framing path).
        {
            var req: [14 + 1486]u8 = @as([(14 + 1486)]u8, @splat(0));
            @memcpy(req[0..6], &[_]u8{ 0x52, 0x55, 0x0a, 0x00, 0x02, 0x02 });
            @memcpy(req[6..12], &[_]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 });
            std.mem.writeInt(u16, req[12..14], 0x0800, .big);
            req[14] = 0x45;
            std.mem.writeInt(u16, req[16..18], 1486, .big);
            req[23] = 1; // ICMP
            @memcpy(req[26..30], &[_]u8{ 10, 0, 2, 15 });
            @memcpy(req[30..34], &[_]u8{ 10, 0, 2, 2 });
            req[34] = 8; // echo request
            for (req[42..], 0..) |*b, i| b.* = @truncate(i * 131 + 17);

            const iters: u64 = 500_000;
            const t0 = nowNs();
            for (0..iters) |_| {
                nat.handleFrame(&req);
            }
            const dt = nowNs() - t0;
            try recordResult(results, alloc, "mininat_icmp_1500b_handle_frame", "net", iters, dt, "frame", "");
        }

        std.mem.doNotOptimizeAway(&Sink.committed_bytes);
    }

    // 5b. MiniNat high-flow (512 active flows) O(1) computeWaitTimeoutMs scaling.
    {
        const DropSink = struct {
            fn reply(_: []const u8, _: ?*anyopaque) void {}
        };
        var nat = MiniNat.init(alloc, .initRaw(DropSink.reply, null));
        defer nat.stop();

        // Seed 256 UDP + 256 TCP flows through handleFrame (512 active flows).
        var udp_frame: [14 + 20 + 8 + 4]u8 = @splat(0);
        @memcpy(udp_frame[0..6], &[_]u8{ 0x52, 0x55, 0x0a, 0x00, 0x02, 0x02 });
        @memcpy(udp_frame[6..12], &[_]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 });
        std.mem.writeInt(u16, udp_frame[12..14], 0x0800, .big);
        udp_frame[14] = 0x45;
        std.mem.writeInt(u16, udp_frame[16..18], 20 + 12, .big);
        udp_frame[23] = 17;
        @memcpy(udp_frame[26..30], &[_]u8{ 10, 0, 2, 15 });
        @memcpy(udp_frame[30..34], &[_]u8{ 127, 0, 0, 1 });
        std.mem.writeInt(u16, udp_frame[36..38], 9, .big);
        std.mem.writeInt(u16, udp_frame[38..40], 12, .big);
        for (0..MiniNat.UDP_FLOW_MAX) |i| {
            std.mem.writeInt(u16, udp_frame[34..36], @intCast(20000 + i), .big);
            nat.handleFrame(&udp_frame);
        }

        var syn_frame: [14 + 20 + 20]u8 = @splat(0);
        @memcpy(syn_frame[0..6], &[_]u8{ 0x52, 0x55, 0x0a, 0x00, 0x02, 0x02 });
        @memcpy(syn_frame[6..12], &[_]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 });
        std.mem.writeInt(u16, syn_frame[12..14], 0x0800, .big);
        syn_frame[14] = 0x45;
        std.mem.writeInt(u16, syn_frame[16..18], 40, .big);
        syn_frame[23] = 6;
        @memcpy(syn_frame[26..30], &[_]u8{ 10, 0, 2, 15 });
        @memcpy(syn_frame[30..34], &[_]u8{ 127, 0, 0, 1 });
        std.mem.writeInt(u16, syn_frame[36..38], 9, .big);
        syn_frame[46] = 5 << 4;
        syn_frame[47] = 0x02; // SYN
        std.mem.writeInt(u16, syn_frame[48..50], 65535, .big);
        for (0..MiniNat.TCP_FLOW_MAX) |i| {
            std.mem.writeInt(u16, syn_frame[34..36], @intCast(30000 + i), .big);
            nat.handleFrame(&syn_frame);
        }

        const iters: u64 = 200_000;
        var sink: i64 = 0;
        const t0 = nowNs();
        for (0..iters) |_| {
            sink +%= nat.computeWaitTimeoutMs(false);
        }
        const dt = nowNs() - t0;
        std.mem.doNotOptimizeAway(&sink);
        const extra = try results.fmtExtra(
            "flows={d}",
            .{nat.udp_flows.count() + nat.tcp_flows.count()},
        );
        try recordResult(results, alloc, "mininat_timeout_512_flows", "net", iters, dt, "call", extra);
    }

    // 5b2. virtio-net lock-free atomic rxReady() check.
    {
        const net_dev = try Net.init(alloc);
        defer net_dev.deinit();
        const iters: u64 = 2_000_000;
        var sink: u64 = 0;
        const t0 = nowNs();
        for (0..iters) |_| {
            sink +%= @intFromBool(net_dev.rxReady());
        }
        const dt = nowNs() - t0;
        std.mem.doNotOptimizeAway(&sink);
        try recordResult(results, alloc, "virtio_net_rx_ready_atomic", "net", iters, dt, "call", "lock-free");
    }

    // 5d. WFI fast path: lockless atomic empty-TX check (UART + Console) vs locked check.
    {
        var uart = Uart.init();
        const console = try Console.init(alloc, &.{});
        defer console.deinit();
        const iters: u64 = 2_000_000;
        var sink: u64 = 0;
        const t0 = nowNs();
        for (0..iters) |_| {
            if (uart.hasPendingTx() or console.hasBufferedTx()) {
                sink +%= 1;
            }
        }
        const dt = nowNs() - t0;
        std.mem.doNotOptimizeAway(&sink);
        try recordResult(results, alloc, "wfi_empty_flush_atomic_check", "vm", iters, dt, "wfi", "lockless");
    }

    // 5c. PL011 UART 100 KiB byte-at-a-time TX storm (writes to /dev/null like runner.zig).
    {
        const UartSink = struct {
            var fd: std.c.fd_t = -1;
            var callbacks: u64 = 0;
            var bytes: u64 = 0;
            fn onOutput(data: []const u8, _: ?*anyopaque) void {
                callbacks += 1;
                bytes += data.len;
                _ = std.c.write(fd, data.ptr, data.len);
            }
        };
        const devnull = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY }, @as(std.c.mode_t, 0));
        if (devnull < 0) return error.OpenDevNullFailed;
        defer _ = std.c.close(devnull);

        UartSink.fd = devnull;
        UartSink.callbacks = 0;
        UartSink.bytes = 0;

        var uart = Uart.init();
        uart.setOutputCallback(UartOutput.initRaw(UartSink.onOutput, null));

        const payload_len: usize = 100 * 1024;
        const iters: u64 = 5;
        const t0 = nowNs();
        for (0..iters) |_| {
            for (0..payload_len) |i| {
                const ch: u32 = if ((i & 63) == 63) '\n' else 'A';
                uart.write(UartReg.UARTDR, ch);
            }
        }
        const dt = nowNs() - t0;
        std.mem.doNotOptimizeAway(&UartSink.bytes);

        const cbs_per_100k = UartSink.callbacks / iters;
        const extra = try results.fmtExtra("callbacks/100KiB={d}", .{cbs_per_100k});
        try recordResult(results, alloc, "uart_tx_100kb_storm", "io", iters, dt, "100KiB", extra);
    }
}

// =============================================================================
// 6. GPU / Virgl / Metal / Transfer2D benchmarks (#7 findings 1, 2, 5, 6, 7)
// =============================================================================

const VirglBuilder = struct {
    buf: []u32,
    i: usize = 0,

    fn w(self: *VirglBuilder, v: u32) void {
        self.buf[self.i] = v;
        self.i += 1;
    }
    fn f(self: *VirglBuilder, v: f32) void {
        self.w(@bitCast(v));
    }
    fn cmd(self: *VirglBuilder, opcode: u8, obj_type: u8, len: u16) void {
        self.w(@as(u32, opcode) | (@as(u32, obj_type) << 8) | (@as(u32, len) << 16));
    }
    fn shader(self: *VirglBuilder, handle: u32, shader_type: u32, text: []const u8) void {
        const text_with_nul = text.len + 1;
        const words = (text_with_nul + 3) / 4;
        self.cmd(1, 4, @intCast(5 + words));
        self.w(handle);
        self.w(shader_type);
        self.w(@intCast(text_with_nul));
        self.w(0); // offlen
        self.w(0); // num_tokens
        const dst_bytes = std.mem.sliceAsBytes(self.buf[self.i .. self.i + words]);
        @memset(dst_bytes, 0);
        @memcpy(dst_bytes[0..text.len], text);
        self.i += words;
    }
};

fn benchGpuAndVirgl(alloc: Allocator, results: *ResultList) !void {
    const virgl = gpu_mod.virgl;

    // 6a. virgl.decoder unaligned 64 KiB command stream copy (#7 finding 7).
    {
        const total_words: usize = 16 * 1024; // 64 KiB
        const raw = try alloc.alloc(u8, total_words * 4 + 16);
        defer alloc.free(raw);
        // Unaligned by +1 byte to hit the unaligned copy path in Decoder.payload().
        const stream = raw[1 .. 1 + total_words * 4];
        var pos: usize = 0;
        const payload_words: u16 = 63; // 64 words/cmd -> 256 commands = 64 KiB
        const hdr = (virgl.protocol.CommandHeader{
            .opcode = .nop,
            .object_type = .null,
            .length = payload_words,
        }).encode();
        while (pos + 64 <= total_words) : (pos += 64) {
            std.mem.writeInt(u32, stream[pos * 4 ..][0..4], hdr, .little);
            for (1..64) |k| {
                std.mem.writeInt(u32, stream[(pos + k) * 4 ..][0..4], @intCast(pos + k), .little);
            }
        }

        var sink: u64 = 0;
        const iters: u64 = 10_000;
        const t0 = nowNs();
        for (0..iters) |_| {
            var dec = virgl.decoder.Decoder.init(stream);
            while (dec.hasMore()) {
                const h = try dec.nextHeader();
                const words = try dec.payload(h.length);
                sink +%= words[0];
            }
        }
        const dt = nowNs() - t0;
        std.mem.doNotOptimizeAway(&sink);
        try recordResult(results, alloc, "virgl_decoder_unaligned_64kb", "gpu", iters, dt, "64KiB", "");
    }

    // 6b. TGSI -> MSL translation (#7 findings 2 & 7).
    {
        const vs_text =
            "VERT\n" ++
            "DCL IN[0]\n" ++
            "DCL IN[1]\n" ++
            "DCL OUT[0], POSITION\n" ++
            "DCL OUT[1], GENERIC[0]\n" ++
            "DCL CONST[0..3]\n" ++
            "DCL TEMP[0..1]\n" ++
            "0: MUL TEMP[0], IN[0].xxxx, CONST[0]\n" ++
            "1: MAD TEMP[0], IN[0].yyyy, CONST[1], TEMP[0]\n" ++
            "2: MAD TEMP[0], IN[0].zzzz, CONST[2], TEMP[0]\n" ++
            "3: ADD OUT[0], TEMP[0], CONST[3]\n" ++
            "4: MOV OUT[1], IN[1]\n" ++
            "5: END\n";
        const fs_text =
            "FRAG\n" ++
            "DCL IN[0], GENERIC[0], LINEAR\n" ++
            "DCL OUT[0], COLOR\n" ++
            "DCL CONST[0]\n" ++
            "0: MUL OUT[0], IN[0], CONST[0]\n" ++
            "1: END\n";

        var sink: u64 = 0;
        const iters: u64 = 5_000;
        const t0 = nowNs();
        for (0..iters) |_| {
            const p_vs = try virgl.tgsi.parse(vs_text);
            var msl_vs = try virgl.tgsi.emit(alloc, &p_vs);
            sink +%= msl_vs.source.len;
            msl_vs.deinit(alloc);

            const p_fs = try virgl.tgsi.parse(fs_text);
            var msl_fs = try virgl.tgsi.emit(alloc, &p_fs);
            sink +%= msl_fs.source.len;
            msl_fs.deinit(alloc);
        }
        const dt = nowNs() - t0;
        std.mem.doNotOptimizeAway(&sink);
        try recordResult(results, alloc, "virgl_tgsi_to_msl_pair", "gpu", iters, dt, "pair", "");
    }

    // 6c. Headless Metal GpuDevice 150-draw frame submit (#7 findings 1, 2, 5, 6).
    if (comptime builtin.os.tag == .macos) {
        var gpu = gpu_mod.GpuDevice.init(alloc);
        defer gpu.deinit();

        const rt: u32 = 10;
        const vbuf: u32 = 30;
        try gpu.createResourceRecord(.{
            .handle = rt,
            .target = .texture_2d,
            .format = .b8g8r8a8_unorm,
            .width = 256,
            .height = 256,
            .depth = 1,
            .array_size = 1,
            .last_level = 0,
            .nr_samples = 0,
            .flags = 0,
            .bind = gpu_mod.PipeBind.render_target,
        });
        try gpu.createResourceRecord(.{
            .handle = vbuf,
            .target = .buffer,
            .format = .none,
            .width = 36,
            .height = 0,
            .depth = 1,
            .array_size = 1,
            .last_level = 0,
            .nr_samples = 0,
            .flags = 0,
            .bind = gpu_mod.PipeBind.vertex_buffer,
        });

        if (gpu.renderer != null) {
            const verts = [_][3]f32{
                .{ -0.5, -0.5, 0.0 },
                .{ 0.5, -0.5, 0.0 },
                .{ 0.0, 0.5, 0.0 },
            };
            const vb: [*]const u8 = @ptrCast(&verts);
            _ = gpu.uploadToBuffer(vbuf, 0, vb[0..@sizeOf(@TypeOf(verts))]);
            try gpu.createContextId(1);

            const vs_text = "VERT\nDCL IN[0]\nDCL OUT[0], POSITION\n0: MOV OUT[0], IN[0]\n1: END\n";
            const fs_text = "FRAG\nDCL OUT[0], COLOR\nDCL CONST[0]\n0: MOV OUT[0], CONST[0]\n1: END\n";

            // One-time setup stream: shaders, VE, surface, framebuffer, VBO.
            var setup_words: [256]u32 = undefined;
            var sb = VirglBuilder{ .buf = &setup_words };
            sb.shader(50, 0, vs_text);
            sb.shader(51, 1, fs_text);
            sb.cmd(1, 5, 5); // vertex_elements
            sb.w(52);
            sb.w(0);
            sb.w(0);
            sb.w(0);
            sb.w(@backingInt(virgl.protocol.Format.r32g32b32_float));
            sb.cmd(31, 0, 2); // bind vs
            sb.w(50);
            sb.w(0);
            sb.cmd(31, 0, 2); // bind fs
            sb.w(51);
            sb.w(1);
            sb.cmd(2, 5, 1); // bind vertex_elements
            sb.w(52);
            sb.cmd(1, 8, 3); // color surface
            sb.w(60);
            sb.w(rt);
            sb.w(@backingInt(virgl.protocol.Format.b8g8r8a8_unorm));
            sb.cmd(5, 0, 3); // set_framebuffer_state: nr_cbufs=1, zsurf=0, cbuf0=60
            sb.w(1);
            sb.w(0);
            sb.w(60);
            sb.cmd(6, 0, 3); // set_vertex_buffers: stride 12
            sb.w(12);
            sb.w(0);
            sb.w(vbuf);
            try gpu.submit(1, std.mem.sliceAsBytes(setup_words[0..sb.i]));

            // Build a single frame command buffer: 1 clear + 150 draw_vbo calls.
            const draws_per_frame: usize = 150;
            const frame_words = try alloc.alloc(u32, 32 + draws_per_frame * 24);
            defer alloc.free(frame_words);
            var fb = VirglBuilder{ .buf = frame_words };
            fb.cmd(7, 0, 8); // clear color0
            fb.w(4);
            fb.f(0.1);
            fb.f(0.2);
            fb.f(0.3);
            fb.f(1.0);
            fb.w(0);
            fb.w(0x3FF00000);
            fb.w(0);
            for (0..draws_per_frame) |d| {
                fb.cmd(12, 0, 6); // set_constant_buffer fragment
                fb.w(1);
                fb.w(0);
                fb.f(@as(f32, @floatFromInt(d & 15)) / 15.0);
                fb.f(0.5);
                fb.f(0.8);
                fb.f(1.0);
                fb.cmd(8, 0, 12); // draw_vbo
                fb.w(0);
                fb.w(3);
                fb.w(@backingInt(virgl.protocol.PrimitiveType.triangles));
                for (0..9) |_| fb.w(0);
            }
            const frame_bytes = std.mem.sliceAsBytes(frame_words[0..fb.i]);

            // Warmup frame (compiles pipeline once).
            try gpu.submit(1, frame_bytes);
            var px: [256 * 256 * 4]u8 = undefined;
            _ = gpu.readbackResource(rt, &px);

            const frames: u64 = 20;
            const t0 = nowNs();
            for (0..frames) |_| {
                try gpu.submit(1, frame_bytes);
                _ = gpu.readbackResource(rt, &px);
            }
            const dt = nowNs() - t0;
            var sink: u64 = px[0];
            std.mem.doNotOptimizeAway(&sink);
            try recordResult(
                results,
                alloc,
                "gpu_metal_frame_150_draws",
                "gpu",
                frames,
                dt,
                "frame(150d)",
                "256x256+readback",
            );
        }
    }

    // 6d. 1920x1080 4KB-fragmented transfer_2d through production virtio.gpu.Gpu.
    {
        const w: u32 = 1920;
        const h: u32 = 1080;
        const total: usize = @as(usize, w) * @as(usize, h) * 4;
        const page: usize = 4096;
        const n_pages: u32 = @intCast((total + page - 1) / page);

        // Layout inside one guest RAM buffer:
        //   [0x00000..0x01000): controlq descriptor table (16 descs)
        //   [0x01000..0x02000): controlq avail ring
        //   [0x02000..0x03000): controlq used ring
        //   [0x03000..0x04000): request header buffer
        //   [0x04000..0x05000): response header buffer
        //   [0x05000..0x10000): MemEntry backing table (2025 * 16 = 32,400 bytes)
        //   [0x10000..0x10000+total): 1920x1080x4 guest framebuffer pages
        const desc_off: usize = 0x0000;
        const avail_off: usize = 0x1000;
        const used_off: usize = 0x2000;
        const req_off: usize = 0x3000;
        const resp_off: usize = 0x4000;
        const entries_off: usize = 0x5000;
        const fb_off: usize = 0x10000;
        const ram = try alloc.alloc(u8, fb_off + total);
        defer alloc.free(ram);
        @memset(ram[0..fb_off], 0);
        for (ram[fb_off .. fb_off + total], 0..) |*b, i| b.* = @truncate(i);

        var fix = RingFixture{ .ram = ram };
        const mem = GuestMemory.bind(RingFixture, &fix, RingFixture.getMem);

        const gpu = try virtio_gpu.Gpu.init(alloc, false);
        defer gpu.deinit();
        gpu.setDisplaySize(w, h);
        gpu.setGuestMemory(mem);

        const qnum: u16 = 16;
        gpu.transport.queues[0] = .{
            .num = qnum,
            .ready = true,
            .desc_addr = fix.base + desc_off,
            .driver_addr = fix.base + avail_off,
            .device_addr = fix.base + used_off,
        };

        var avail_idx: u16 = 0;
        const submitCtrl = struct {
            fn call(
                g: *virtio_gpu.Gpu,
                buf: []u8,
                base: u64,
                avail_i: *u16,
                req_bytes: []const u8,
                extra_addr: ?u64,
                extra_len: u32,
            ) !virtio_gpu.CmdType {
                @memcpy(buf[req_off..][0..req_bytes.len], req_bytes);
                @memset(buf[resp_off..][0..@sizeOf(virtio_gpu.CtrlHeader)], 0);

                // Desc 0: command header/request
                const d0 = buf[desc_off..][0..16];
                std.mem.writeInt(u64, d0[0..8], base + req_off, .little);
                std.mem.writeInt(u32, d0[8..12], @intCast(req_bytes.len), .little);
                std.mem.writeInt(u16, d0[12..14], ring.Desc.F_NEXT, .little);
                std.mem.writeInt(u16, d0[14..16], 1, .little);

                const resp_desc_idx: usize = if (extra_addr) |ea| blk: {
                    const d1 = buf[desc_off + 16 ..][0..16];
                    std.mem.writeInt(u64, d1[0..8], ea, .little);
                    std.mem.writeInt(u32, d1[8..12], extra_len, .little);
                    std.mem.writeInt(u16, d1[12..14], ring.Desc.F_NEXT, .little);
                    std.mem.writeInt(u16, d1[14..16], 2, .little);
                    break :blk 2;
                } else 1;

                const dr = buf[desc_off + resp_desc_idx * 16 ..][0..16];
                std.mem.writeInt(u64, dr[0..8], base + resp_off, .little);
                std.mem.writeInt(u32, dr[8..12], @sizeOf(virtio_gpu.CtrlHeader), .little);
                std.mem.writeInt(u16, dr[12..14], ring.Desc.F_WRITE, .little);
                std.mem.writeInt(u16, dr[14..16], 0, .little);

                const slot: usize = avail_i.* & (qnum - 1);
                std.mem.writeInt(u16, buf[avail_off + 4 + slot * 2 ..][0..2], 0, .little);
                avail_i.* +%= 1;
                std.mem.writeInt(u16, buf[avail_off + 2 ..][0..2], avail_i.*, .little);

                g.poll();

                const resp = std.mem.bytesToValue(
                    virtio_gpu.CtrlHeader,
                    buf[resp_off..][0..@sizeOf(virtio_gpu.CtrlHeader)],
                );
                return @fromBackingInt(@intCast(resp.type));
            }
        }.call;

        // Setup: RESOURCE_CREATE_2D + RESOURCE_ATTACH_BACKING (2025 x 4 KiB) + SET_SCANOUT.
        const create_cmd = virtio_gpu.ResourceCreate2D{
            .header = .{ .type = @backingInt(virtio_gpu.CmdType.resource_create_2d) },
            .resource_id = 1,
            .format = 1, // B8G8R8A8_UNORM
            .width = w,
            .height = h,
        };
        if (try submitCtrl(gpu, ram, fix.base, &avail_idx, std.mem.asBytes(&create_cmd), null, 0) != .resp_ok_nodata) {
            return error.GpuSetupFailed;
        }

        const entries_bytes = @as(usize, n_pages) * @sizeOf(virtio_gpu.MemEntry);
        for (0..n_pages) |i| {
            const entry = virtio_gpu.MemEntry{
                .addr = fix.base + fb_off + i * page,
                .length = page,
            };
            @memcpy(
                ram[entries_off + i * @sizeOf(virtio_gpu.MemEntry) ..][0..@sizeOf(virtio_gpu.MemEntry)],
                std.mem.asBytes(&entry),
            );
        }
        const attach_cmd = virtio_gpu.ResourceAttachBacking{
            .header = .{ .type = @backingInt(virtio_gpu.CmdType.resource_attach_backing) },
            .resource_id = 1,
            .nr_entries = n_pages,
        };
        if (try submitCtrl(
            gpu,
            ram,
            fix.base,
            &avail_idx,
            std.mem.asBytes(&attach_cmd),
            fix.base + entries_off,
            @intCast(entries_bytes),
        ) != .resp_ok_nodata) {
            return error.GpuSetupFailed;
        }

        const scanout_cmd = virtio_gpu.SetScanout{
            .header = .{ .type = @backingInt(virtio_gpu.CmdType.set_scanout) },
            .r = .{ .x = 0, .y = 0, .width = w, .height = h },
            .scanout_id = 0,
            .resource_id = 1,
        };
        if (try submitCtrl(gpu, ram, fix.base, &avail_idx, std.mem.asBytes(&scanout_cmd), null, 0) != .resp_ok_nodata) {
            return error.GpuSetupFailed;
        }

        // Pre-stage TransferToHost2D descriptors once; timed loop posts & polls the control queue.
        const xfer_cmd = virtio_gpu.TransferToHost2D{
            .header = .{ .type = @backingInt(virtio_gpu.CmdType.transfer_to_host_2d) },
            .r = .{ .x = 0, .y = 0, .width = w, .height = h },
            .offset = 0,
            .resource_id = 1,
        };
        @memcpy(ram[req_off..][0..@sizeOf(virtio_gpu.TransferToHost2D)], std.mem.asBytes(&xfer_cmd));
        const d0 = ram[desc_off..][0..16];
        std.mem.writeInt(u64, d0[0..8], fix.base + req_off, .little);
        std.mem.writeInt(u32, d0[8..12], @sizeOf(virtio_gpu.TransferToHost2D), .little);
        std.mem.writeInt(u16, d0[12..14], ring.Desc.F_NEXT, .little);
        std.mem.writeInt(u16, d0[14..16], 1, .little);
        const d1 = ram[desc_off + 16 ..][0..16];
        std.mem.writeInt(u64, d1[0..8], fix.base + resp_off, .little);
        std.mem.writeInt(u32, d1[8..12], @sizeOf(virtio_gpu.CtrlHeader), .little);
        std.mem.writeInt(u16, d1[12..14], ring.Desc.F_WRITE, .little);
        std.mem.writeInt(u16, d1[14..16], 0, .little);

        var sink: u64 = 0;
        const iters: u64 = 100;
        const t0 = nowNs();
        for (0..iters) |_| {
            const slot: usize = avail_idx & (qnum - 1);
            std.mem.writeInt(u16, ram[avail_off + 4 + slot * 2 ..][0..2], 0, .little);
            avail_idx +%= 1;
            std.mem.writeInt(u16, ram[avail_off + 2 ..][0..2], avail_idx, .little);
            gpu.poll();
            sink +%= std.mem.readInt(u32, ram[resp_off..][0..4], .little);
        }
        const dt = nowNs() - t0;
        const view = gpu.scanout() orelse return error.GpuScanoutMissing;
        if (view.data[total - 1] != @as(u8, @truncate(total - 1))) return error.GpuTransferMismatch;
        sink +%= view.data[total - 1];
        std.mem.doNotOptimizeAway(&sink);
        try recordResult(
            results,
            alloc,
            "transfer_2d_1080p_4kb_pages",
            "gpu",
            iters,
            dt,
            "frame",
            "virtio-gpu-2d",
        );
    }
}

// =============================================================================
// Formatting & CLI entry
// =============================================================================

fn formatDuration(buf: []u8, ns: f64) []const u8 {
    if (ns >= 1e6) {
        return std.fmt.bufPrint(buf, "{d:.3} ms", .{ns / 1e6}) catch "?";
    } else if (ns >= 1e3) {
        return std.fmt.bufPrint(buf, "{d:.2} us", .{ns / 1e3}) catch "?";
    } else {
        return std.fmt.bufPrint(buf, "{d:.2} ns", .{ns}) catch "?";
    }
}

fn formatRate(buf: []u8, ops_per_sec: f64) []const u8 {
    if (ops_per_sec >= 1e6) {
        return std.fmt.bufPrint(buf, "{d:.2} M/s", .{ops_per_sec / 1e6}) catch "?";
    } else if (ops_per_sec >= 1e3) {
        return std.fmt.bufPrint(buf, "{d:.2} K/s", .{ops_per_sec / 1e3}) catch "?";
    } else {
        return std.fmt.bufPrint(buf, "{d:.2} /s", .{ops_per_sec}) catch "?";
    }
}

fn printMarkdownTable(alloc: Allocator, results: []const BenchResult) !void {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(alloc);

    try out.appendSlice(
        alloc,
        "| Benchmark | Category | Iters | Time / op | Throughput | Unit | Notes |\n",
    );
    try out.appendSlice(
        alloc,
        "| --- | --- | ---: | ---: | ---: | --- | --- |\n",
    );

    var dur_buf: [32]u8 = undefined;
    var rate_buf: [32]u8 = undefined;
    for (results) |r| {
        const line = try std.fmt.allocPrint(
            alloc,
            "| `{s}` | {s} | {d} | {s} | {s} | {s} | {s} |\n",
            .{
                r.name,
                r.category,
                r.iterations,
                formatDuration(&dur_buf, r.ns_per_op),
                formatRate(&rate_buf, r.ops_per_sec),
                r.unit,
                r.extra,
            },
        );
        defer alloc.free(line);
        try out.appendSlice(alloc, line);
    }
    try writeStdout(out.items);
}

fn writeJsonReport(alloc: Allocator, path: []const u8, report: SuiteReport) !void {
    const io = global.io();
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len > 0) try ensureDirPath(io, dir);
    }
    const json = try std.json.Stringify.valueAlloc(alloc, report, .{
        .whitespace = .indent_2,
    });
    defer alloc.free(json);

    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    try file.writePositionalAll(io, json, 0);
    try file.writePositionalAll(io, "\n", json.len);
}

pub fn main(minimal: std.process.Init.Minimal) !void {
    global.state.init();
    defer global.state.deinit();

    var debug_alloc: std.heap.DebugAllocator(.{}) = .init;
    defer if (comptime builtin.mode == .debug) {
        std.debug.assert(debug_alloc.deinit() == .ok);
    };
    const alloc = if (comptime builtin.mode == .debug)
        debug_alloc.allocator()
    else
        std.heap.c_allocator;

    var json_path: ?[]const u8 = null;
    var filter: ?[]const u8 = null;
    var args = minimal.args.iterate();
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json_path = args.next() orelse return error.InvalidArgument;
        } else if (std.mem.eql(u8, arg, "--filter")) {
            filter = args.next() orelse return error.InvalidArgument;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try writeStdout(
                "Usage: bobrvm-bench [--json PATH] [--filter SUBSTR]\n",
            );
            return;
        }
    }

    var results = ResultList.init(alloc);
    defer results.deinit(alloc);

    const runGroup = struct {
        fn want(f: ?[]const u8, group: []const u8) bool {
            const needle = f orelse return true;
            return std.mem.indexOf(u8, group, needle) != null;
        }
    }.want;

    if (runGroup(filter, "gic")) try benchGic(alloc, &results);
    if (runGroup(filter, "vm")) try benchVmRegions(alloc, &results);
    if (runGroup(filter, "pci")) try benchPciEcam(alloc, &results);
    if (runGroup(filter, "virtqueue")) try benchVirtqueueRing(alloc, &results);
    if (runGroup(filter, "p9")) try benchP9(alloc, &results);
    if (runGroup(filter, "blk")) try benchBlock(alloc, &results);
    if (runGroup(filter, "net_uart")) try benchNetAndUart(alloc, &results);
    if (runGroup(filter, "gpu")) try benchGpuAndVirgl(alloc, &results);

    try printMarkdownTable(alloc, results.items.items);

    if (json_path) |path| {
        try writeJsonReport(alloc, path, .{
            .optimize_mode = @tagName(builtin.mode),
            .arch = @tagName(builtin.cpu.arch),
            .os = @tagName(builtin.os.tag),
            .benchmarks = results.items.items,
        });
    }
}
