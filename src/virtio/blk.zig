//! Virtio Block Device.
//!
//! Implements virtio-blk per virtio 1.2 spec section 5.2.
//! Provides block storage I/O for guest disk access.
//!
//! Queues:
//!   0: requestq (read/write/flush requests)
//!
//! Request format:
//!   [header][data buffers...][status]
//!   - header: 16 bytes (type, reserved, sector)
//!   - data: variable size read/write buffers
//!   - status: 1 byte result

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const global = @import("../global.zig");
const GuestMemory = @import("../guest_memory.zig").GuestMemory;
const mmio = @import("mmio.zig");
const ring = @import("ring.zig");

extern "c" fn preadv(
    fd: std.c.fd_t,
    iov: [*]const std.posix.iovec,
    iovcnt: c_int,
    offset: std.c.off_t,
) isize;

extern "c" fn pwritev(
    fd: std.c.fd_t,
    iov: [*]const std.posix.iovec_const,
    iovcnt: c_int,
    offset: std.c.off_t,
) isize;

/// Block feature bits.
pub const Features = struct {
    /// Maximum size of any single segment is in size_max.
    pub const SIZE_MAX: u64 = 1 << 1;
    /// Maximum number of segments in a request is in seg_max.
    pub const SEG_MAX: u64 = 1 << 2;
    /// Disk-style geometry specified in geometry.
    pub const GEOMETRY: u64 = 1 << 4;
    /// Device is read-only.
    pub const RO: u64 = 1 << 5;
    /// Block size of disk is in blk_size.
    pub const BLK_SIZE: u64 = 1 << 6;
    /// Device exports flush command.
    pub const FLUSH: u64 = 1 << 9;
    /// Device exports topology info.
    pub const TOPOLOGY: u64 = 1 << 10;
    /// Device can toggle cache writeback.
    pub const CONFIG_WCE: u64 = 1 << 11;
    /// Device supports discard command.
    pub const DISCARD: u64 = 1 << 13;
    /// Device supports write zeroes command.
    pub const WRITE_ZEROES: u64 = 1 << 14;
};

/// Request types.
pub const RequestType = enum(u32) {
    in = 0, // Read
    out = 1, // Write
    flush = 4,
    get_id = 8,
    discard = 11,
    write_zeroes = 13,
    _,
};

/// Request status.
pub const Status = enum(u8) {
    ok = 0,
    io_err = 1,
    unsupp = 2,
};

/// Block geometry.
pub const Geometry = extern struct {
    cylinders: u16 = 0,
    heads: u8 = 0,
    sectors: u8 = 0,
};

/// Block topology.
pub const Topology = extern struct {
    physical_block_exp: u8 = 0,
    alignment_offset: u8 = 0,
    min_io_size: u16 = 1,
    opt_io_size: u32 = 1,
};

/// Block config space (virtio 1.2 section 5.2.4).
pub const Config = extern struct {
    /// Capacity in 512-byte sectors.
    capacity: u64 = 0,
    /// Maximum segment size (if SIZE_MAX).
    size_max: u32 = 0,
    /// Maximum number of segments (if SEG_MAX).
    seg_max: u32 = 0,
    /// Geometry (if GEOMETRY).
    geometry: Geometry = .{},
    /// Block size in bytes (if BLK_SIZE).
    blk_size: u32 = 512,
    /// Topology (if TOPOLOGY).
    topology: Topology = .{},
    /// Writeback mode (if CONFIG_WCE).
    writeback: u8 = 0,
    _unused0: u8 = 0,
    /// Number of queues (if MQ).
    num_queues: u16 = 1,
    /// Max discard sectors (if DISCARD).
    max_discard_sectors: u32 = 0,
    /// Max discard segments (if DISCARD).
    max_discard_seg: u32 = 0,
    /// Discard sector alignment (if DISCARD).
    discard_sector_alignment: u32 = 0,
    /// Max write zeroes sectors (if WRITE_ZEROES).
    max_write_zeroes_sectors: u32 = 0,
    /// Max write zeroes segments (if WRITE_ZEROES).
    max_write_zeroes_seg: u32 = 0,
    /// Write zeroes may unmap (if WRITE_ZEROES).
    write_zeroes_may_unmap: u8 = 0,
    _unused1: [3]u8 = .{ 0, 0, 0 },
};

/// Block request header (guest → host).
pub const RequestHeader = extern struct {
    type: u32, // RequestType
    reserved: u32 = 0,
    sector: u64,
};

/// One discard/write-zeroes segment (virtio 1.2 section 5.2.6): the data
/// descriptor of those requests carries an array of these.
pub const DiscardWriteZeroes = extern struct {
    sector: u64,
    num_sectors: u32,
    /// Bit 0: unmap (write-zeroes may deallocate). Reserved otherwise.
    flags: u32 = 0,
};

/// Darwin fcntl(F_PUNCHHOLE) argument (sys/fcntl.h); deallocates a
/// byte range of an APFS file, which then reads back as zeros.
const FPunchhole = extern struct {
    fp_flags: c_uint = 0,
    reserved: c_uint = 0,
    fp_offset: c_longlong,
    fp_length: c_longlong,
};

/// APFS punch-hole granularity: both offset and length must be
/// multiples of the filesystem block size.
const PUNCH_ALIGN: u64 = 4096;

/// Block device.
const log = std.log.scoped(.virtio_blk);

/// Set by BOBRVM_TRACE_BLK=1 (0 = unchecked, 1 = on, 2 = off).
var trace_reads = std.atomic.Value(u8).init(0);

/// Maximum concurrent workers in the block I/O pool.
const WORKER_COUNT: usize = 4;
/// Maximum requests prepared per parallel batch.
const MAX_BATCH_OPS: usize = 64;
/// Total coalesced iovecs reserved across a parallel batch.
const MAX_BATCH_IOVS: usize = 1024;

const OpKind = enum(u8) {
    read,
    write,
    flush,
    inline_done,
};

const PreparedOp = struct {
    head: u16,
    kind: OpKind,
    offset: u64 = 0,
    total_bytes: u32 = 0,
    iov_start: u16 = 0,
    iov_count: u16 = 0,
    status_ptr: ?*u8 = null,
    result_status: Status = .ok,
    result_written: u32 = 0,
};

/// Pre-spawned worker pool that executes parallel `preadv`/`pwritev` epochs
/// separated by `FLUSH` barriers, keeping single-request latency inline while
/// saturating host NVMe concurrency on multi-request batches.
const WorkerPool = struct {
    alloc: Allocator,
    mutex: std.Io.Mutex = .init,
    work_cond: std.Io.Condition = .init,
    done_cond: std.Io.Condition = .init,
    threads: [WORKER_COUNT]?std.Thread = @splat(null),
    started_count: usize = 0,
    stopping: bool = false,

    // Active parallel epoch state (protected by mutex + atomic work index).
    generation: u64 = 0,
    fd: std.c.fd_t = -1,
    epoch_ops: []PreparedOp = &.{},
    epoch_active: bool = false,
    next_index: std.atomic.Value(usize) = .init(0),
    remaining: usize = 0,
    active_workers: usize = 0,

    // Preallocated batch staging storage.
    ops: [MAX_BATCH_OPS]PreparedOp = undefined,
    iovs: [MAX_BATCH_IOVS]std.posix.iovec = undefined,

    fn create(alloc: Allocator) Allocator.Error!*WorkerPool {
        const pool = try alloc.create(WorkerPool);
        errdefer alloc.destroy(pool);
        pool.* = .{ .alloc = alloc };
        for (&pool.threads) |*slot| {
            slot.* = std.Thread.spawn(.{}, workerMain, .{pool}) catch break;
            pool.started_count += 1;
        }
        return pool;
    }

    fn destroy(self: *WorkerPool) void {
        self.mutex.lockUncancelable(global.io());
        self.stopping = true;
        self.work_cond.broadcast(global.io());
        self.mutex.unlock(global.io());
        for (&self.threads) |*slot| {
            if (slot.*) |thread| {
                thread.join();
                slot.* = null;
            }
        }
        self.alloc.destroy(self);
    }

    /// Execute `ops` (all `.read`/`.write`) concurrently across workers + caller,
    /// returning only once every op in the epoch has completed.
    fn runEpoch(self: *WorkerPool, fd: std.c.fd_t, ops: []PreparedOp) void {
        assert(ops.len > 0);
        if (self.started_count == 0 or ops.len == 1) {
            for (ops) |*op| self.executeOp(fd, op);
            return;
        }

        self.mutex.lockUncancelable(global.io());
        self.fd = fd;
        self.epoch_ops = ops;
        self.next_index.store(0, .release);
        self.remaining = ops.len;
        self.epoch_active = true;
        self.generation +%= 1;
        self.work_cond.broadcast(global.io());
        self.mutex.unlock(global.io());

        // Caller also pulls ops so there is zero idle wait overhead.
        self.helpRun(fd, ops);

        self.mutex.lockUncancelable(global.io());
        while (self.remaining > 0 or self.active_workers > 0) {
            self.done_cond.waitUncancelable(global.io(), &self.mutex);
        }
        self.epoch_ops = &.{};
        self.epoch_active = false;
        self.mutex.unlock(global.io());
    }

    fn helpRun(self: *WorkerPool, fd: std.c.fd_t, ops: []PreparedOp) void {
        var local_done: usize = 0;
        while (true) {
            const idx = self.next_index.fetchAdd(1, .acq_rel);
            if (idx >= ops.len) break;
            self.executeOp(fd, &ops[idx]);
            local_done += 1;
        }
        if (local_done > 0) {
            self.mutex.lockUncancelable(global.io());
            self.remaining -= local_done;
            if (self.remaining == 0 and self.active_workers == 0) {
                self.done_cond.broadcast(global.io());
            }
            self.mutex.unlock(global.io());
        }
    }

    fn workerMain(self: *WorkerPool) void {
        var seen_gen: u64 = 0;
        while (true) {
            self.mutex.lockUncancelable(global.io());
            while (!self.stopping and self.generation == seen_gen) {
                self.work_cond.waitUncancelable(global.io(), &self.mutex);
            }
            if (self.stopping) {
                self.mutex.unlock(global.io());
                return;
            }
            seen_gen = self.generation;
            if (!self.epoch_active or self.epoch_ops.len == 0) {
                self.mutex.unlock(global.io());
                continue;
            }
            const fd = self.fd;
            const ops = self.epoch_ops;
            self.active_workers += 1;
            self.mutex.unlock(global.io());

            self.helpRun(fd, ops);

            self.mutex.lockUncancelable(global.io());
            self.active_workers -= 1;
            if (self.remaining == 0 and self.active_workers == 0) {
                self.done_cond.broadcast(global.io());
            }
            self.mutex.unlock(global.io());
        }
    }

    fn executeOp(self: *WorkerPool, fd: std.c.fd_t, op: *PreparedOp) void {
        const iovs = self.iovs[op.iov_start..][0..op.iov_count];
        switch (op.kind) {
            .read => {
                op.result_status = Block.preadvAll(fd, iovs, op.offset, op.total_bytes);
                op.result_written = if (op.result_status == .ok) op.total_bytes + 1 else 1;
            },
            .write => {
                op.result_status = Block.pwritevAll(fd, iovs, op.offset, op.total_bytes);
                op.result_written = 1;
            },
            .flush, .inline_done => {},
        }
    }
};

pub const Block = struct {
    alloc: Allocator,
    transport: mmio.Transport,
    transport_queues: [1]mmio.QueueConfig,
    config: Config,

    /// Shadow cursor for the guest-owned request queue.
    request_last_avail: u16,

    /// Backing file.
    file: ?std.Io.File,
    capacity_bytes: u64,
    read_only: bool,

    /// Lazily spawned parallel I/O worker pool for multi-request batches.
    worker_pool: ?*WorkerPool = null,

    /// Guest memory accessor.
    guest_memory: ?GuestMemory,

    /// Interrupt callback.
    interrupt_callback: ?*const fn (userdata: ?*anyopaque) void,
    interrupt_userdata: ?*anyopaque,

    pub const Error = Allocator.Error || std.Io.File.OpenError;
    pub const QUEUE_SIZE: u16 = 512;
    pub const SECTOR_SIZE: u64 = 512;
    pub const DEFAULT_SIZE_MAX: u32 = 4 * 1024 * 1024;

    pub fn init(alloc: Allocator) Error!*Block {
        if (trace_reads.load(.acquire) == 0) {
            trace_reads.store(if (std.c.getenv("BOBRVM_TRACE_BLK") != null) 1 else 2, .release);
        }
        // VIRTIO_F_VERSION_1 (bit 32) is required for modern virtio-mmio
        const virtio_version_1: u64 = 1 << 32;
        const features = Features.SIZE_MAX | Features.SEG_MAX | Features.BLK_SIZE |
            Features.FLUSH | Features.DISCARD | Features.WRITE_ZEROES |
            ring.Features.RING_COMMON | virtio_version_1;
        const blk = try alloc.create(Block);
        errdefer alloc.destroy(blk);
        blk.* = .{
            .alloc = alloc,
            .transport = undefined,
            .transport_queues = undefined,
            .config = .{
                .size_max = DEFAULT_SIZE_MAX,
                .seg_max = 128,
                .blk_size = 512,
                // Discard/write-zeroes limits: 2 GiB per request, one
                // segment per request, 4 KiB granularity (APFS punch-hole
                // alignment; 8 sectors).
                .max_discard_sectors = 4_194_304,
                .max_discard_seg = 1,
                .discard_sector_alignment = @intCast(PUNCH_ALIGN / SECTOR_SIZE),
                .max_write_zeroes_sectors = 4_194_304,
                .max_write_zeroes_seg = 1,
                .write_zeroes_may_unmap = 1,
            },
            .request_last_avail = 0,
            .file = null,
            .capacity_bytes = 0,
            .read_only = false,
            .worker_pool = null,
            .guest_memory = null,
            .interrupt_callback = null,
            .interrupt_userdata = null,
        };

        // Set up notification callback
        blk.transport.initEmbedded(2, features, &blk.transport_queues);
        blk.transport.queue_num_max = QUEUE_SIZE;
        blk.transport.setNotifyCallback(mmio.bindNotify(Block, blk, handleNotify));

        // Post-condition
        assert(blk.transport.device_id == 2); // block device ID

        return blk;
    }

    pub fn deinit(self: *Block) void {
        self.drain();
        if (self.worker_pool) |pool| {
            pool.destroy();
            self.worker_pool = null;
        }
        if (self.file) |f| f.close(global.io());
        self.alloc.destroy(self);
    }

    /// Ensure all in-flight worker pool I/O has completed (safe before reset,
    /// snapshot save, or detach).
    pub fn drain(self: *Block) void {
        if (self.worker_pool) |pool| {
            pool.mutex.lockUncancelable(global.io());
            while (pool.remaining > 0 or pool.active_workers > 0) {
                pool.done_cond.waitUncancelable(global.io(), &pool.mutex);
            }
            pool.mutex.unlock(global.io());
        }
    }

    /// Attach a disk image file.
    pub fn attachDisk(self: *Block, path: []const u8, read_only: bool) !void {
        const flags: std.Io.Dir.OpenFileOptions = if (read_only)
            .{ .mode = .read_only }
        else
            .{ .mode = .read_write };

        const file = try std.Io.Dir.cwd().openFile(global.io(), path, flags);
        errdefer file.close(global.io());

        const stat = try file.stat(global.io());
        const size = stat.size;

        // Drain any in-flight worker pool I/O before closing the old backing file.
        self.drain();
        if (self.file) |f| f.close(global.io());

        self.file = file;
        self.capacity_bytes = size;
        self.read_only = read_only;
        self.config.capacity = size / SECTOR_SIZE;

        // Update features if read-only
        if (read_only) {
            self.transport.device_features |= Features.RO;
        }
    }

    /// Set guest memory accessor.
    pub fn setGuestMemory(
        self: *Block,
        memory: GuestMemory,
    ) void {
        self.guest_memory = memory;
    }

    pub fn setIrqCallback(self: *Block, irq: mmio.Irq) void {
        self.transport.setIrqCallback(irq);
    }

    /// Reset transport and relinquish the previous driver's request ring.
    pub fn reset(self: *Block) void {
        self.drain();
        self.transport.reset();
        self.request_last_avail = 0;
    }

    /// Set interrupt callback.
    pub fn setInterruptCallback(
        self: *Block,
        callback: *const fn (?*anyopaque) void,
        userdata: ?*anyopaque,
    ) void {
        self.interrupt_callback = callback;
        self.interrupt_userdata = userdata;
    }

    /// Handle MMIO read.
    pub fn read(self: *Block, offset: u12) u32 {
        if (offset >= @backingInt(mmio.Reg.config)) {
            return self.readConfig(offset - @backingInt(mmio.Reg.config));
        }
        return self.transport.read(offset);
    }

    /// Handle MMIO write.
    pub fn write(self: *Block, offset: u12, value: u32) void {
        if (offset >= @backingInt(mmio.Reg.config)) {
            self.writeConfig(offset - @backingInt(mmio.Reg.config), value);
            return;
        }
        self.transport.write(offset, value);
    }

    fn readConfig(self: *Block, offset: u12) u32 {
        const config_bytes = std.mem.asBytes(&self.config);
        if (offset + 4 <= config_bytes.len) {
            return std.mem.readInt(u32, config_bytes[offset..][0..4], .little);
        }
        return 0;
    }

    fn writeConfig(_: *Block, _: u12, _: u32) void {
        // Config is read-only for block device
    }

    fn handleNotify(self: *Block, queue_idx: u32) void {
        if (queue_idx == 0) {
            self.processRequestQueue();
        }
    }

    /// Poll the request queue. Can be called from the vCPU loop.
    pub fn pollRequests(self: *Block) void {
        self.processRequestQueue();
    }

    /// A descriptor read out of guest memory (alias for `ring.Desc`).
    const GuestDesc = ring.Desc;

    /// Longest descriptor chain we accept: sized to QUEUE_SIZE so any valid
    /// guest chain within the queue fits without truncation even when SEG_MAX
    /// is not negotiated.
    const MAX_CHAIN: usize = QUEUE_SIZE;

    fn ensureWorkerPool(self: *Block) ?*WorkerPool {
        if (self.worker_pool) |pool| return pool;
        self.worker_pool = WorkerPool.create(self.alloc) catch return null;
        return self.worker_pool;
    }

    fn processRequestQueue(self: *Block) void {
        const qc = self.transport.queues[0];
        if (!qc.ready or qc.num == 0 or qc.num > QUEUE_SIZE) return;
        const memory = self.guest_memory orelse return;
        var view = ring.QueueView.init(qc, self.transport.negotiatedFeatures(), memory) orelse return;

        var last_avail = self.request_last_avail;
        var processed: u32 = 0;

        outer: while (true) {
            const avail_pending = view.boundedPending(last_avail);
            const budget: u32 = @min(@as(u32, avail_pending), @as(u32, qc.num) - processed);
            if (budget == 0) {
                if (!view.event_idx) break;
                view.setAvailEvent(last_avail);
                if (processed >= qc.num) break;
                if (view.refreshAvailIdx() == last_avail) break;
                continue;
            }

            if (budget == 1 or self.file == null) {
                // Single-request fast path: inline execution avoids thread wakeups.
                var descs: [MAX_CHAIN]GuestDesc = undefined;
                var i: u32 = 0;
                while (i < budget) : (i += 1) {
                    const head = view.availHead(last_avail) orelse break :outer;
                    const count = view.collectChain(head, &descs);
                    const written = self.processRequestDescs(descs[0..count], memory);
                    view.pushUsed(head, written);
                    last_avail +%= 1;
                    processed += 1;
                }
            } else {
                const handled = self.processBatch(&view, &last_avail, budget, memory);
                processed += handled;
                if (handled == 0) break :outer;
            }

            if (processed >= qc.num) {
                if (view.event_idx) view.setAvailEvent(last_avail);
                break;
            }
            if (last_avail == view.avail_idx) {
                if (!view.event_idx) break;
                view.setAvailEvent(last_avail);
                if (view.refreshAvailIdx() == last_avail) break;
            }
        }

        self.request_last_avail = last_avail;
        if (view.commitUsed()) {
            self.transport.signalUsedBuffer();
        }
    }

    fn opsConflict(a: PreparedOp, b: PreparedOp) bool {
        if (a.kind != .write and b.kind != .write) return false;
        if (a.total_bytes == 0 or b.total_bytes == 0) return false;
        const a_end = a.offset + a.total_bytes;
        const b_end = b.offset + b.total_bytes;
        return a.offset < b_end and b.offset < a_end;
    }

    /// Prepare up to `MAX_BATCH_OPS` requests, execute read/write epochs in
    /// parallel across the worker pool while honoring `FLUSH`/control barriers
    /// and overlapping-write ordering, and push all completions into `view`.
    fn processBatch(
        self: *Block,
        view: *ring.QueueView,
        last_avail: *u16,
        budget: u32,
        memory: GuestMemory,
    ) u32 {
        const pool = self.ensureWorkerPool() orelse {
            var descs: [MAX_CHAIN]GuestDesc = undefined;
            var done: u32 = 0;
            while (done < budget) : (done += 1) {
                const head = view.availHead(last_avail.*) orelse break;
                const count = view.collectChain(head, &descs);
                const written = self.processRequestDescs(descs[0..count], memory);
                view.pushUsed(head, written);
                last_avail.* +%= 1;
            }
            return done;
        };

        const batch_limit: usize = @min(@as(usize, budget), MAX_BATCH_OPS);
        var descs: [MAX_CHAIN]GuestDesc = undefined;
        var op_count: usize = 0;
        var iov_cursor: usize = 0;

        while (op_count < batch_limit) {
            const head = view.availHead(last_avail.*) orelse break;
            const count = view.collectChain(head, &descs);
            const prepared = self.prepareOp(
                head,
                descs[0..count],
                memory,
                pool,
                &iov_cursor,
                op_count > 0,
            ) orelse {
                // IOV staging full or barrier op: execute what we have collected so far.
                if (op_count > 0) break;
                const written = self.processRequestDescs(descs[0..count], memory);
                view.pushUsed(head, written);
                last_avail.* +%= 1;
                return 1;
            };
            pool.ops[op_count] = prepared;
            op_count += 1;
            last_avail.* +%= 1;
        }

        if (op_count == 0) return 0;

        const file = self.file.?;
        const ops = pool.ops[0..op_count];
        var start: usize = 0;
        while (start < ops.len) {
            // Skip already-completed inline ops.
            while (start < ops.len and ops[start].kind == .inline_done) : (start += 1) {}
            if (start >= ops.len) break;

            if (ops[start].kind == .flush) {
                file.sync(global.io()) catch {
                    ops[start].result_status = .io_err;
                };
                ops[start].result_written = 1;
                start += 1;
                continue;
            }

            // Collect maximal contiguous run of non-conflicting read/write ops.
            var end = start + 1;
            while (end < ops.len and (ops[end].kind == .read or ops[end].kind == .write)) : (end += 1) {
                var conflict = false;
                for (ops[start..end]) |prev| {
                    if (opsConflict(prev, ops[end])) {
                        conflict = true;
                        break;
                    }
                }
                if (conflict) break;
            }
            pool.runEpoch(file.handle, ops[start..end]);
            start = end;
        }

        for (ops) |op| {
            if (op.status_ptr) |ptr| ptr.* = @backingInt(op.result_status);
            view.pushUsed(op.head, op.result_written);
        }
        return @intCast(op_count);
    }

    fn prepareOp(
        self: *Block,
        head: u16,
        descs: []const GuestDesc,
        memory: GuestMemory,
        pool: *WorkerPool,
        iov_cursor: *usize,
        has_prior_ops: bool,
    ) ?PreparedOp {
        if (descs.len < 2) {
            return .{ .head = head, .kind = .inline_done, .result_written = 0 };
        }
        const header_desc = descs[0];
        const status_desc = descs[descs.len - 1];
        if (status_desc.len < 1 or !status_desc.isWrite()) {
            return .{ .head = head, .kind = .inline_done, .result_written = 0 };
        }
        const status_ptr: ?*u8 = if (memory.get(status_desc.addr, 1)) |m| &m[0] else null;
        if (header_desc.len < @sizeOf(RequestHeader)) {
            return .{
                .head = head,
                .kind = .inline_done,
                .status_ptr = status_ptr,
                .result_status = .io_err,
                .result_written = 1,
            };
        }
        const hdr_mem = memory.get(header_desc.addr, @sizeOf(RequestHeader)) orelse {
            return .{
                .head = head,
                .kind = .inline_done,
                .status_ptr = status_ptr,
                .result_status = .io_err,
                .result_written = 1,
            };
        };
        const header = std.mem.bytesToValue(RequestHeader, hdr_mem[0..@sizeOf(RequestHeader)]);
        const data = descs[1 .. descs.len - 1];
        const req_type: RequestType = @fromBackingInt(@intCast(header.type));

        switch (req_type) {
            .in, .out => {
                const is_write = req_type == .out;
                if (is_write and self.read_only) {
                    return .{
                        .head = head,
                        .kind = .inline_done,
                        .status_ptr = status_ptr,
                        .result_status = .io_err,
                        .result_written = 1,
                    };
                }
                const room = pool.iovs.len - iov_cursor.*;
                if (room < data.len and data.len > 0) return null;

                const built = self.collectCoalescedIovecs(
                    data,
                    !is_write,
                    memory,
                    pool.iovs[iov_cursor.*..],
                ) orelse {
                    return .{
                        .head = head,
                        .kind = .inline_done,
                        .status_ptr = status_ptr,
                        .result_status = .io_err,
                        .result_written = 1,
                    };
                };
                const offset = std.math.mul(u64, header.sector, SECTOR_SIZE) catch {
                    return .{
                        .head = head,
                        .kind = .inline_done,
                        .status_ptr = status_ptr,
                        .result_status = .io_err,
                        .result_written = 1,
                    };
                };
                const end = std.math.add(u64, offset, built.total) catch {
                    return .{
                        .head = head,
                        .kind = .inline_done,
                        .status_ptr = status_ptr,
                        .result_status = .io_err,
                        .result_written = 1,
                    };
                };
                if (end > self.capacity_bytes) {
                    return .{
                        .head = head,
                        .kind = .inline_done,
                        .status_ptr = status_ptr,
                        .result_status = .io_err,
                        .result_written = 1,
                    };
                }
                const start_idx: u16 = @intCast(iov_cursor.*);
                iov_cursor.* += built.count;
                if (!is_write and trace_reads.load(.acquire) == 1) {
                    log.debug("blk read cap={} sector={} bytes={}", .{
                        self.capacity_bytes,
                        header.sector,
                        built.total,
                    });
                }
                return .{
                    .head = head,
                    .kind = if (is_write) .write else .read,
                    .offset = offset,
                    .total_bytes = @intCast(built.total),
                    .iov_start = start_idx,
                    .iov_count = @intCast(built.count),
                    .status_ptr = status_ptr,
                    .result_status = .ok,
                    .result_written = 1,
                };
            },
            .flush => return .{
                .head = head,
                .kind = .flush,
                .status_ptr = status_ptr,
                .result_status = .ok,
                .result_written = 1,
            },
            else => {
                // Control/discard ops execute inline; any preceding batch has
                // not run yet, so break the batch if needed — for simplicity,
                // run `get_id` inline immediately and treat mutating discard/
                // write_zeroes as a barrier by signaling caller to flush first.
                if (req_type == .discard or req_type == .write_zeroes) {
                    if (has_prior_ops) return null;
                }
                var data_written: u32 = 0;
                const status = self.executeRequest(header, data, memory, &data_written);
                return .{
                    .head = head,
                    .kind = .inline_done,
                    .status_ptr = status_ptr,
                    .result_status = status,
                    .result_written = data_written + 1,
                };
            },
        }
    }

    /// Execute one already-collected request chain. Returns the number of bytes
    /// written to device-writable buffers (data for reads, plus the status byte).
    fn processRequestDescs(
        self: *Block,
        descs: []const GuestDesc,
        memory: GuestMemory,
    ) u32 {
        // Minimum viable request: header + status.
        if (descs.len < 2) return 0;
        const header_desc = descs[0];
        const status_desc = descs[descs.len - 1];
        if (status_desc.len < 1 or !status_desc.isWrite()) return 0;

        var status: Status = .ok;
        var data_written: u32 = 0;

        if (header_desc.len < @sizeOf(RequestHeader)) {
            status = .io_err;
        } else if (memory.get(header_desc.addr, @sizeOf(RequestHeader))) |hdr_mem| {
            const header = std.mem.bytesToValue(RequestHeader, hdr_mem[0..@sizeOf(RequestHeader)]);
            const data = descs[1 .. descs.len - 1];
            status = self.executeRequest(header, data, memory, &data_written);
        } else {
            status = .io_err;
        }

        // Status byte is always written.
        if (memory.get(status_desc.addr, 1)) |status_mem| {
            status_mem[0] = @backingInt(status);
        }

        return data_written + 1;
    }

    fn executeRequest(
        self: *Block,
        header: RequestHeader,
        data: []const GuestDesc,
        memory: GuestMemory,
        data_written: *u32,
    ) Status {
        const req_type: RequestType = @fromBackingInt(@intCast(header.type));
        switch (req_type) {
            .in => return self.executeRead(header.sector, data, memory, data_written),
            .out => return self.executeWrite(header.sector, data, memory),
            .flush => {
                if (self.file) |f| {
                    f.sync(global.io()) catch return .io_err;
                }
                return .ok;
            },
            .get_id => {
                // Serial ID: write into the first writable data buffer.
                for (data) |desc| {
                    if ((desc.flags & GuestDesc.F_WRITE) == 0) continue;
                    const buf = memory.get(desc.addr, desc.len) orelse return .io_err;
                    const id = "bobrvm";
                    const n = @min(buf.len, id.len);
                    @memcpy(buf[0..n], id[0..n]);
                    @memset(buf[n..], 0);
                    data_written.* += @intCast(buf.len);
                    return .ok;
                }
                return .io_err;
            },
            .discard, .write_zeroes => {
                if (self.read_only) return .io_err;
                if (self.file == null) return .io_err;
                // The readable data descriptors carry an array of segments.
                for (data) |desc| {
                    if ((desc.flags & GuestDesc.F_WRITE) != 0) continue;
                    if (desc.len % @sizeOf(DiscardWriteZeroes) != 0) return .unsupp;
                    const buf = memory.get(desc.addr, desc.len) orelse return .io_err;
                    var off: usize = 0;
                    while (off < buf.len) : (off += @sizeOf(DiscardWriteZeroes)) {
                        const seg = std.mem.bytesToValue(
                            DiscardWriteZeroes,
                            buf[off..][0..@sizeOf(DiscardWriteZeroes)],
                        );
                        const st = self.executeDiscardSegment(seg, req_type == .write_zeroes);
                        if (st != .ok) return st;
                    }
                }
                return .ok;
            },
            else => return .unsupp,
        }
    }

    const CoalescedIovecs = struct {
        count: usize,
        total: usize,
    };

    /// Validate data descriptors, resolve guest pointers, and coalesce
    /// host-contiguous slices so `preadv`/`pwritev` uses the minimum number of
    /// iovecs (often 1) in a single syscall.
    fn collectCoalescedIovecs(
        self: *const Block,
        data: []const GuestDesc,
        want_writable: bool,
        memory: GuestMemory,
        out: []std.posix.iovec,
    ) ?CoalescedIovecs {
        const enforce_size_max = (self.transport.driver_features & Features.SIZE_MAX) != 0;
        var count: usize = 0;
        var total: usize = 0;
        for (data) |desc| {
            if (desc.isWrite() != want_writable) continue;
            if (enforce_size_max and desc.len > self.config.size_max) return null;
            const buf = memory.get(desc.addr, desc.len) orelse return null;
            total = std.math.add(usize, total, buf.len) catch return null;
            if (total > std.math.maxInt(u32) - 1) return null;
            if (buf.len == 0) continue;

            if (count > 0) {
                const prev = &out[count - 1];
                if (@intFromPtr(prev.base) + prev.len == @intFromPtr(buf.ptr)) {
                    prev.len += buf.len;
                    continue;
                }
            }
            if (count >= out.len) return null;
            out[count] = .{ .base = buf.ptr, .len = buf.len };
            count += 1;
        }
        return .{ .count = count, .total = total };
    }

    fn advanceIovecs(iovs: []std.posix.iovec, consumed: usize) []std.posix.iovec {
        var active = iovs;
        var remaining = consumed;
        while (active.len > 0 and remaining >= active[0].len) {
            remaining -= active[0].len;
            active = active[1..];
        }
        if (active.len > 0 and remaining > 0) {
            active[0].base += remaining;
            active[0].len -= remaining;
        }
        return active;
    }

    /// Direct POSIX `preadv` loop handling up to `IOV_MAX` segments in a single
    /// syscall (avoiding Zig's `std.Io.Threaded` `max_iovecs_len = 8` cap).
    fn preadvAll(fd: std.c.fd_t, iovs: []std.posix.iovec, offset: u64, total: usize) Status {
        if (total == 0) return .ok;
        var active = iovs;
        var completed: usize = 0;
        while (completed < total and active.len > 0) {
            const off: std.c.off_t = std.math.cast(std.c.off_t, offset + completed) orelse
                return .io_err;
            const rc = preadv(fd, active.ptr, @intCast(active.len), off);
            if (rc < 0) {
                if (std.c.errno(@as(c_int, -1)) == .INTR) continue;
                return .io_err;
            }
            if (rc == 0) {
                // Past physical EOF on a sparse disk: virtio-blk reads zeros.
                for (active) |v| @memset(v.base[0..v.len], 0);
                break;
            }
            const n: usize = @intCast(rc);
            active = advanceIovecs(active, n);
            completed += n;
        }
        return .ok;
    }

    /// Direct POSIX `pwritev` loop handling up to `IOV_MAX` segments in a single
    /// syscall.
    fn pwritevAll(fd: std.c.fd_t, iovs: []std.posix.iovec, offset: u64, total: usize) Status {
        if (total == 0) return .ok;
        var active = iovs;
        var completed: usize = 0;
        while (completed < total and active.len > 0) {
            const off: std.c.off_t = std.math.cast(std.c.off_t, offset + completed) orelse
                return .io_err;
            const const_ptr: [*]const std.posix.iovec_const = @ptrCast(active.ptr);
            const rc = pwritev(fd, const_ptr, @intCast(active.len), off);
            if (rc < 0) {
                if (std.c.errno(@as(c_int, -1)) == .INTR) continue;
                return .io_err;
            }
            if (rc == 0) return .io_err;
            const n: usize = @intCast(rc);
            active = advanceIovecs(active, n);
            completed += n;
        }
        return .ok;
    }

    fn executeRead(
        self: *Block,
        sector: u64,
        data: []const GuestDesc,
        memory: GuestMemory,
        data_written: *u32,
    ) Status {
        assert(data.len <= MAX_CHAIN - 2);
        assert(data_written.* == 0);
        const file = self.file orelse return .io_err;
        var iovs: [MAX_CHAIN]std.posix.iovec = undefined;
        const built = self.collectCoalescedIovecs(data, true, memory, &iovs) orelse return .io_err;
        const offset = std.math.mul(u64, sector, SECTOR_SIZE) catch return .io_err;
        const end = std.math.add(u64, offset, built.total) catch return .io_err;
        if (end > self.capacity_bytes) return .io_err;
        if (trace_reads.load(.acquire) == 1) {
            log.debug("blk read cap={} sector={} bytes={}", .{
                self.capacity_bytes,
                sector,
                built.total,
            });
        }
        const status = preadvAll(file.handle, iovs[0..built.count], offset, built.total);
        if (status != .ok) return status;
        data_written.* = @intCast(built.total);
        return .ok;
    }

    fn executeWrite(
        self: *Block,
        sector: u64,
        data: []const GuestDesc,
        memory: GuestMemory,
    ) Status {
        assert(data.len <= MAX_CHAIN - 2);
        assert(SECTOR_SIZE > 0);
        if (self.read_only) return .io_err;
        const file = self.file orelse return .io_err;
        var iovs: [MAX_CHAIN]std.posix.iovec = undefined;
        const built = self.collectCoalescedIovecs(data, false, memory, &iovs) orelse return .io_err;
        const offset = std.math.mul(u64, sector, SECTOR_SIZE) catch return .io_err;
        const end = std.math.add(u64, offset, built.total) catch return .io_err;
        if (end > self.capacity_bytes) return .io_err;
        return pwritevAll(file.handle, iovs[0..built.count], offset, built.total);
    }

    fn advanceBuffers(buffers: [][]u8, consumed: usize) [][]u8 {
        assert(buffers.len > 0);
        assert(consumed > 0);
        var active = buffers;
        var remaining = consumed;
        while (remaining >= active[0].len) {
            remaining -= active[0].len;
            active = active[1..];
            if (active.len == 0) return active;
        }
        active[0] = active[0][remaining..];
        return active;
    }

    fn advanceBuffersConst(buffers: [][]const u8, consumed: usize) [][]const u8 {
        assert(buffers.len > 0);
        assert(consumed > 0);
        var active = buffers;
        var remaining = consumed;
        while (remaining >= active[0].len) {
            remaining -= active[0].len;
            active = active[1..];
            if (active.len == 0) return active;
        }
        active[0] = active[0][remaining..];
        return active;
    }

    /// Apply one discard/write-zeroes segment. Discard is advisory: the
    /// aligned interior is hole-punched (APFS reclaims the space and reads
    /// back zeros) and failures are ignored. Write-zeroes must be exact, so
    /// any remainder the punch couldn't cover is explicitly zeroed.
    fn executeDiscardSegment(self: *Block, seg: DiscardWriteZeroes, must_zero: bool) Status {
        const file = self.file orelse return .io_err;
        const start = std.math.mul(u64, seg.sector, SECTOR_SIZE) catch return .io_err;
        const len = std.math.mul(u64, seg.num_sectors, SECTOR_SIZE) catch return .io_err;
        if (len == 0) return .ok;
        const end = std.math.add(u64, start, len) catch return .io_err;
        if (end > self.capacity_bytes) return .io_err;

        // Punch the aligned interior so sparse files actually shrink.
        const hole_start = std.mem.alignForward(u64, start, PUNCH_ALIGN);
        const hole_end = std.mem.alignBackward(u64, end, PUNCH_ALIGN);
        const punched = hole_end > hole_start and
            punchHole(file.handle, hole_start, hole_end - hole_start);

        if (!must_zero) return .ok; // discard: advisory, done either way

        // write_zeroes: explicitly zero whatever the punch didn't cover.
        var ranges: [2][2]u64 = undefined;
        var n_ranges: usize = 0;
        if (punched) {
            if (start < hole_start) {
                ranges[n_ranges] = .{ start, hole_start };
                n_ranges += 1;
            }
            if (hole_end < end) {
                ranges[n_ranges] = .{ hole_end, end };
                n_ranges += 1;
            }
        } else {
            ranges[0] = .{ start, end };
            n_ranges = 1;
        }
        if (n_ranges == 0) return .ok;
        return writeZeroRanges(file, ranges[0..n_ranges]);
    }

    fn punchHole(fd: std.posix.fd_t, offset: u64, length: u64) bool {
        if (comptime builtin.os.tag == .macos) {
            var args = FPunchhole{
                .fp_offset = @intCast(offset),
                .fp_length = @intCast(length),
            };
            return std.c.fcntl(fd, std.c.F.PUNCHHOLE, &args) == 0;
        }
        if (comptime builtin.os.tag == .linux) {
            const mode = std.os.linux.FALLOC.FL_KEEP_SIZE |
                std.os.linux.FALLOC.FL_PUNCH_HOLE;
            return std.os.linux.fallocate(
                fd,
                mode,
                @intCast(offset),
                @intCast(length),
            ) == 0;
        }
        return false;
    }

    noinline fn writeZeroRanges(file: std.Io.File, ranges: []const [2]u64) Status {
        assert(ranges.len > 0);
        assert(ranges.len <= 2);
        var zeros: [65536]u8 = @splat(0);
        for (ranges) |range| {
            var pos = range[0];
            while (pos < range[1]) {
                const chunk = @min(range[1] - pos, zeros.len);
                file.writePositionalAll(global.io(), zeros[0..chunk], pos) catch return .io_err;
                pos += chunk;
            }
        }
        return .ok;
    }

    /// Get MMIO region size.
    pub fn mmioSize() usize {
        return mmio.REGION_SIZE;
    }
};

test "Block init" {
    const blk = try Block.init(std.testing.allocator);
    defer blk.deinit();

    // Check magic value
    const magic = blk.read(@backingInt(mmio.Reg.magic));
    try std.testing.expectEqual(mmio.MAGIC, magic);

    // Check device ID
    const device_id = blk.read(@backingInt(mmio.Reg.device_id));
    try std.testing.expectEqual(@as(u32, 2), device_id);
}

test "Block reset clears request queue ownership" {
    const blk = try Block.init(std.testing.allocator);
    defer blk.deinit();

    blk.request_last_avail = 37;
    blk.transport.queues[0].ready = true;
    blk.transport.interrupt_status.used_buffer = true;

    blk.reset();

    try std.testing.expectEqual(@as(u16, 0), blk.request_last_avail);
    try std.testing.expect(!blk.transport.queues[0].ready);
    try std.testing.expect(!blk.transport.interrupt_status.used_buffer);
}

test "Block config read" {
    const blk = try Block.init(std.testing.allocator);
    defer blk.deinit();

    // Set capacity
    blk.config.capacity = 2048; // 1MB in sectors

    // Read capacity low
    const cap_low = blk.read(@backingInt(mmio.Reg.config));
    try std.testing.expectEqual(@as(u32, 2048), cap_low);
}

test "RequestHeader size" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(RequestHeader));
}

test "Config size" {
    // Ensure config is properly aligned
    try std.testing.expect(@sizeOf(Config) >= 56);
}

test "discard and write_zeroes advertised" {
    const blk = try Block.init(std.testing.allocator);
    defer blk.deinit();

    try std.testing.expect(blk.transport.device_features & Features.DISCARD != 0);
    try std.testing.expect(blk.transport.device_features & Features.WRITE_ZEROES != 0);
    try std.testing.expect(blk.config.max_discard_sectors > 0);
    try std.testing.expectEqual(@as(u32, 8), blk.config.discard_sector_alignment);
}

test "write_zeroes zeroes exactly the requested range" {
    const io = global.io();
    const path = ".zig-cache/blk-wz-test.raw";
    {
        const f = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer f.close(io);
        var pattern: [64 * 1024]u8 = @splat(0xAA);
        try f.writePositionalAll(io, &pattern, 0);
    }
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const blk = try Block.init(std.testing.allocator);
    defer blk.deinit();
    try blk.attachDisk(path, false);

    // Zero a deliberately unaligned range: sectors 3..9 (1536..4608).
    const seg = DiscardWriteZeroes{ .sector = 3, .num_sectors = 6 };
    try std.testing.expectEqual(Status.ok, blk.executeDiscardSegment(seg, true));

    var buf: [64 * 1024]u8 = undefined;
    const f = blk.file.?;
    _ = try f.readPositionalAll(io, &buf, 0);
    // Before, inside, after.
    for (buf[0..1536]) |b| try std.testing.expectEqual(@as(u8, 0xAA), b);
    for (buf[1536..4608]) |b| try std.testing.expectEqual(@as(u8, 0), b);
    for (buf[4608 .. 8 * 1024]) |b| try std.testing.expectEqual(@as(u8, 0xAA), b);
}

test "write_zeroes 4 KiB-aligned request succeeds without panicking" {
    const io = global.io();
    const path = ".zig-cache/blk-wz-aligned-test.raw";
    {
        const f = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer f.close(io);
        var pattern: [16 * 1024]u8 = @splat(0xDD);
        try f.writePositionalAll(io, &pattern, 0);
    }
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const blk = try Block.init(std.testing.allocator);
    defer blk.deinit();
    try blk.attachDisk(path, false);

    // Drive VIRTIO_BLK_T_WRITE_ZEROES for a full 4 KiB-aligned range (sector=0, num_sectors=8).
    var mem: [4096]u8 = @splat(0);
    const seg = DiscardWriteZeroes{ .sector = 0, .num_sectors = 8 };
    @memcpy(mem[0..@sizeOf(DiscardWriteZeroes)], std.mem.asBytes(&seg));

    const header = RequestHeader{
        .type = @backingInt(RequestType.write_zeroes),
        .sector = 0,
    };
    const data = [_]Block.GuestDesc{
        .{ .addr = 0x1000, .len = @sizeOf(DiscardWriteZeroes), .flags = 0, .next = 0 },
    };
    var written: u32 = 0;
    const memory = GuestMemory.bindSlice(0x1000, &mem);
    try std.testing.expectEqual(Status.ok, blk.executeRequest(header, &data, memory, &written));

    var buf: [8 * 1024]u8 = undefined;
    _ = try blk.file.?.readPositionalAll(io, &buf, 0);
    try std.testing.expect(std.mem.allEqual(u8, buf[0..4096], 0));
    try std.testing.expect(std.mem.allEqual(u8, buf[4096..8192], 0xDD));
}

test "discard punches aligned range and rejects out-of-bounds" {
    const io = global.io();
    const path = ".zig-cache/blk-discard-test.raw";
    {
        const f = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer f.close(io);
        var pattern: [64 * 1024]u8 = @splat(0xBB);
        try f.writePositionalAll(io, &pattern, 0);
    }
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const blk = try Block.init(std.testing.allocator);
    defer blk.deinit();
    try blk.attachDisk(path, false);

    // 4K-aligned discard: sectors 8..24 (4096..12288). On APFS the punched
    // hole reads back as zeros.
    const seg = DiscardWriteZeroes{ .sector = 8, .num_sectors = 16 };
    try std.testing.expectEqual(Status.ok, blk.executeDiscardSegment(seg, false));

    var buf: [16 * 1024]u8 = undefined;
    _ = try blk.file.?.readPositionalAll(io, &buf, 0);
    for (buf[0..4096]) |b| try std.testing.expectEqual(@as(u8, 0xBB), b);
    for (buf[4096..12288]) |b| try std.testing.expectEqual(@as(u8, 0), b);
    for (buf[12288..]) |b| try std.testing.expectEqual(@as(u8, 0xBB), b);

    // Out-of-bounds segment must fail, not corrupt.
    const oob = DiscardWriteZeroes{ .sector = 1 << 40, .num_sectors = 8 };
    try std.testing.expectEqual(Status.io_err, blk.executeDiscardSegment(oob, false));
}

test "discard request path via executeRequest" {
    const io = global.io();
    const path = ".zig-cache/blk-discard-req-test.raw";
    {
        const f = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer f.close(io);
        var pattern: [32 * 1024]u8 = @splat(0xCC);
        try f.writePositionalAll(io, &pattern, 0);
    }
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const blk = try Block.init(std.testing.allocator);
    defer blk.deinit();
    try blk.attachDisk(path, false);

    // Fake guest memory holding the segment array at 0x1000.
    const Ctx = struct {
        var mem: [4096]u8 = undefined;
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr < 0x1000) return null;
            const off = addr - 0x1000;
            if (off + len > mem.len) return null;
            return mem[off..][0..len];
        }
    };
    const seg = DiscardWriteZeroes{ .sector = 8, .num_sectors = 8 };
    @memcpy(Ctx.mem[0..@sizeOf(DiscardWriteZeroes)], std.mem.asBytes(&seg));

    const header = RequestHeader{ .type = @backingInt(RequestType.discard), .sector = 0 };
    const data = [_]Block.GuestDesc{
        .{ .addr = 0x1000, .len = @sizeOf(DiscardWriteZeroes), .flags = 0, .next = 0 },
    };
    var written: u32 = 0;
    const memory = GuestMemory.bindGlobal(Ctx.get);
    try std.testing.expectEqual(Status.ok, blk.executeRequest(header, &data, memory, &written));

    // Read-only disks refuse.
    blk.read_only = true;
    try std.testing.expectEqual(Status.io_err, blk.executeRequest(header, &data, memory, &written));
}

test "block bounds request processing to the configured queue size" {
    const blk = try Block.init(std.testing.allocator);
    defer blk.deinit();

    const Ctx = struct {
        var mem: [4096]u8 = @splat(0);
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr < 0x1000) return null;
            const off = addr - 0x1000;
            if (off + len > mem.len) return null;
            return mem[off..][0..len];
        }
    };
    const queue = &blk.transport.queues[0];
    queue.* = .{
        .num = 8,
        .ready = true,
        .desc_addr = 0x1000,
        .driver_addr = 0x1100,
        .device_addr = 0x1200,
    };
    std.mem.writeInt(u16, Ctx.mem[0x102..0x104], 1000, .little);
    blk.setGuestMemory(GuestMemory.bindGlobal(Ctx.get));

    blk.pollRequests();

    try std.testing.expectEqual(@as(u16, 8), blk.request_last_avail);
    try std.testing.expectEqual(@as(u16, 8), std.mem.readInt(u16, Ctx.mem[0x202..0x204], .little));
}

test "block rejects overflowing sector offsets" {
    const io = global.io();
    const path = ".zig-cache/blk-sector-overflow-test.raw";
    {
        const file = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        try file.setLength(io, Block.SECTOR_SIZE);
    }
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const blk = try Block.init(std.testing.allocator);
    defer blk.deinit();
    try blk.attachDisk(path, false);

    const Ctx = struct {
        var mem: [512]u8 = @splat(0);
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr < 0x1000) return null;
            const off = addr - 0x1000;
            if (off + len > mem.len) return null;
            return mem[off..][0..len];
        }
    };
    const data = [_]Block.GuestDesc{
        .{
            .addr = 0x1000,
            .len = 512,
            .flags = Block.GuestDesc.F_WRITE,
            .next = 0,
        },
    };
    const header = RequestHeader{
        .type = @backingInt(RequestType.in),
        .sector = std.math.maxInt(u64),
    };
    var written: u32 = 0;
    const memory = GuestMemory.bindGlobal(Ctx.get);

    try std.testing.expectEqual(Status.io_err, blk.executeRequest(header, &data, memory, &written));
}

test "size_max applies only when negotiated" {
    const io = global.io();
    const path = ".zig-cache/blk-size-max-test.raw";
    var disk: [8192]u8 = undefined;
    for (&disk, 0..) |*byte, index| byte.* = @truncate(index);
    {
        const file = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        try file.writePositionalAll(io, &disk, 0);
    }
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const blk = try Block.init(std.testing.allocator);
    defer blk.deinit();
    try blk.attachDisk(path, true);

    const Ctx = struct {
        var mem: [8192]u8 = @splat(0);
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr < 0x1000) return null;
            const offset = addr - 0x1000;
            if (offset + len > mem.len) return null;
            return mem[offset..][0..len];
        }
    };
    const data = [_]Block.GuestDesc{.{
        .addr = 0x1000,
        .len = 8192,
        .flags = Block.GuestDesc.F_WRITE,
        .next = 0,
    }};
    const header = RequestHeader{ .type = @backingInt(RequestType.in), .sector = 0 };
    const memory = GuestMemory.bindGlobal(Ctx.get);
    var written: u32 = 0;

    try std.testing.expectEqual(Status.ok, blk.executeRequest(header, &data, memory, &written));
    try std.testing.expectEqual(@as(u32, 8192), written);
    try std.testing.expectEqualSlices(u8, &disk, &Ctx.mem);

    blk.config.size_max = 4096;
    blk.transport.driver_features |= Features.SIZE_MAX;
    written = 0;
    try std.testing.expectEqual(
        Status.io_err,
        blk.executeRequest(header, &data, memory, &written),
    );
}

test "vectored block reads and writes preserve descriptor order" {
    const io = global.io();
    const path = ".zig-cache/blk-vectored-test.raw";
    var disk: [4096]u8 = undefined;
    for (&disk, 0..) |*byte, i| byte.* = @truncate(i);
    {
        const file = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        try file.writePositionalAll(io, &disk, 0);
    }
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const blk = try Block.init(std.testing.allocator);
    defer blk.deinit();
    try blk.attachDisk(path, false);

    const Ctx = struct {
        var mem: [2048]u8 = @splat(0);
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr < 0x1000) return null;
            const off = addr - 0x1000;
            if (off + len > mem.len) return null;
            return mem[off..][0..len];
        }
    };
    const read_data = [_]Block.GuestDesc{
        .{ .addr = 0x1000, .len = 512, .flags = Block.GuestDesc.F_WRITE, .next = 0 },
        .{ .addr = 0x1400, .len = 512, .flags = Block.GuestDesc.F_WRITE, .next = 0 },
    };
    var written: u32 = 0;
    const read_header = RequestHeader{ .type = @backingInt(RequestType.in), .sector = 2 };
    const memory = GuestMemory.bindGlobal(Ctx.get);
    try std.testing.expectEqual(
        Status.ok,
        blk.executeRequest(read_header, &read_data, memory, &written),
    );
    try std.testing.expectEqual(@as(u32, 1024), written);
    try std.testing.expectEqualSlices(u8, disk[1024..1536], Ctx.mem[0..512]);
    try std.testing.expectEqualSlices(u8, disk[1536..2048], Ctx.mem[1024..1536]);

    @memset(Ctx.mem[0..512], 0xA5);
    @memset(Ctx.mem[1024..1536], 0x5A);
    const write_data = [_]Block.GuestDesc{
        .{ .addr = 0x1000, .len = 512, .flags = 0, .next = 0 },
        .{ .addr = 0x1400, .len = 512, .flags = 0, .next = 0 },
    };
    const write_header = RequestHeader{ .type = @backingInt(RequestType.out), .sector = 4 };
    try std.testing.expectEqual(
        Status.ok,
        blk.executeRequest(write_header, &write_data, memory, &written),
    );
    _ = try blk.file.?.readPositionalAll(io, &disk, 0);
    try std.testing.expectEqualSlices(u8, Ctx.mem[0..512], disk[2048..2560]);
    try std.testing.expectEqualSlices(u8, Ctx.mem[1024..1536], disk[2560..3072]);
}

test "vectored block short I/O advancement crosses buffers" {
    var first: [4]u8 = undefined;
    var second: [6]u8 = undefined;
    var buffers = [_][]u8{ &first, &second };
    const active = Block.advanceBuffers(&buffers, 7);
    try std.testing.expectEqual(@as(usize, 1), active.len);
    try std.testing.expectEqual(@as(usize, 3), active[0].len);
    try std.testing.expectEqual(second[3..].ptr, active[0].ptr);
}

test "block coalesces contiguous descriptors and handles >8 iovecs via direct preadv/pwritev" {
    const io = global.io();
    const path = ".zig-cache/blk-coalesce-test.raw";
    var disk: [64 * 1024]u8 = undefined;
    for (&disk, 0..) |*b, i| b.* = @truncate(i * 17 + 3);
    {
        const file = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        try file.writePositionalAll(io, &disk, 0);
    }
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const blk = try Block.init(std.testing.allocator);
    defer blk.deinit();
    try blk.attachDisk(path, false);
    try std.testing.expect(blk.config.size_max >= 1024 * 1024);
    try std.testing.expectEqual(@as(u16, 512), Block.QUEUE_SIZE);
    try std.testing.expect(blk.transport.device_features & ring.Features.INDIRECT_DESC != 0);
    try std.testing.expect(blk.transport.device_features & ring.Features.EVENT_IDX != 0);

    const Ctx = struct {
        var mem: [64 * 1024]u8 = @splat(0);
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr < 0x1000) return null;
            const off = addr - 0x1000;
            if (off + len > mem.len) return null;
            return mem[off..][0..len];
        }
    };
    const memory = GuestMemory.bindGlobal(Ctx.get);

    // 16 contiguous 4 KiB descriptors should coalesce into 1 iovec.
    var contig: [16]Block.GuestDesc = undefined;
    for (&contig, 0..) |*d, i| {
        d.* = .{
            .addr = 0x1000 + @as(u64, i) * 4096,
            .len = 4096,
            .flags = Block.GuestDesc.F_WRITE,
            .next = 0,
        };
    }
    var iovs: [16]std.posix.iovec = undefined;
    const coalesced = blk.collectCoalescedIovecs(&contig, true, memory, &iovs).?;
    try std.testing.expectEqual(@as(usize, 1), coalesced.count);
    try std.testing.expectEqual(@as(usize, 64 * 1024), coalesced.total);

    // 12 non-contiguous 512 B descriptors (> Zig's max_iovecs_len=8) read accurately.
    var scattered: [12]Block.GuestDesc = undefined;
    for (&scattered, 0..) |*d, i| {
        d.* = .{
            .addr = 0x1000 + @as(u64, i) * 1024,
            .len = 512,
            .flags = Block.GuestDesc.F_WRITE,
            .next = 0,
        };
    }
    const sc = blk.collectCoalescedIovecs(&scattered, true, memory, &iovs).?;
    try std.testing.expectEqual(@as(usize, 12), sc.count);
    var written: u32 = 0;
    const hdr = RequestHeader{ .type = @backingInt(RequestType.in), .sector = 0 };
    try std.testing.expectEqual(Status.ok, blk.executeRequest(hdr, &scattered, memory, &written));
    try std.testing.expectEqual(@as(u32, 12 * 512), written);
    for (0..12) |i| {
        try std.testing.expectEqualSlices(
            u8,
            disk[i * 512 ..][0..512],
            Ctx.mem[i * 1024 ..][0..512],
        );
    }
}

test "block worker pool executes parallel batches and honors flush barrier ordering" {
    const io = global.io();
    const path = ".zig-cache/blk-worker-batch-test.raw";
    {
        const file = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        try file.setLength(io, 64 * 1024);
    }
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const blk = try Block.init(std.testing.allocator);
    defer blk.deinit();
    try blk.attachDisk(path, false);

    // Synthetic guest RAM:
    //   desc @ 0x0000 (32 descs = 512B), avail @ 0x0400, used @ 0x0600,
    //   headers/status @ 0x1000, data buffers @ 0x2000.
    const Ctx = struct {
        var mem: [32 * 1024]u8 = @splat(0);
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr + len > mem.len) return null;
            return mem[@intCast(addr)..][0..len];
        }
        fn putDesc(idx: usize, addr: u64, len: u32, flags: u16, next: u16) void {
            const d = mem[idx * 16 ..][0..16];
            std.mem.writeInt(u64, d[0..8], addr, .little);
            std.mem.writeInt(u32, d[8..12], len, .little);
            std.mem.writeInt(u16, d[12..14], flags, .little);
            std.mem.writeInt(u16, d[14..16], next, .little);
        }
    };
    @memset(&Ctx.mem, 0);
    blk.setGuestMemory(GuestMemory.bindGlobal(Ctx.get));
    blk.transport.queues[0] = .{
        .num = 32,
        .ready = true,
        .desc_addr = 0x0000,
        .driver_addr = 0x0400,
        .device_addr = 0x0600,
    };

    // Enqueue 5 requests in one batch:
    //   0: write 4 KiB of 0x11 to sector 0
    //   1: write 4 KiB of 0x22 to sector 8
    //   2: FLUSH barrier
    //   3: read 4 KiB from sector 0 into 0x4000
    //   4: read 4 KiB from sector 8 into 0x5000
    @memset(Ctx.mem[0x2000..0x3000], 0x11);
    @memset(Ctx.mem[0x3000..0x4000], 0x22);

    const reqs = [_]struct { hdr: RequestHeader, buf: u64, len: u32, writable: bool }{
        .{ .hdr = .{ .type = @backingInt(RequestType.out), .sector = 0 }, .buf = 0x2000, .len = 4096, .writable = false },
        .{ .hdr = .{ .type = @backingInt(RequestType.out), .sector = 8 }, .buf = 0x3000, .len = 4096, .writable = false },
        .{ .hdr = .{ .type = @backingInt(RequestType.flush), .sector = 0 }, .buf = 0, .len = 0, .writable = false },
        .{ .hdr = .{ .type = @backingInt(RequestType.in), .sector = 0 }, .buf = 0x4000, .len = 4096, .writable = true },
        .{ .hdr = .{ .type = @backingInt(RequestType.in), .sector = 8 }, .buf = 0x5000, .len = 4096, .writable = true },
    };

    var desc_cursor: usize = 0;
    for (reqs, 0..) |r, i| {
        const head: u16 = @intCast(desc_cursor);
        const hdr_addr: u64 = 0x1000 + @as(u64, i) * 32;
        const st_addr: u64 = hdr_addr + 16;
        Ctx.mem[@intCast(st_addr)] = 0xFF;
        @memcpy(Ctx.mem[@intCast(hdr_addr)..][0..@sizeOf(RequestHeader)], std.mem.asBytes(&r.hdr));

        if (r.len > 0) {
            Ctx.putDesc(desc_cursor, hdr_addr, @sizeOf(RequestHeader), ring.Desc.F_NEXT, @intCast(desc_cursor + 1));
            Ctx.putDesc(
                desc_cursor + 1,
                r.buf,
                r.len,
                ring.Desc.F_NEXT | (if (r.writable) ring.Desc.F_WRITE else 0),
                @intCast(desc_cursor + 2),
            );
            Ctx.putDesc(desc_cursor + 2, st_addr, 1, ring.Desc.F_WRITE, 0);
            desc_cursor += 3;
        } else {
            Ctx.putDesc(desc_cursor, hdr_addr, @sizeOf(RequestHeader), ring.Desc.F_NEXT, @intCast(desc_cursor + 1));
            Ctx.putDesc(desc_cursor + 1, st_addr, 1, ring.Desc.F_WRITE, 0);
            desc_cursor += 2;
        }
        std.mem.writeInt(u16, Ctx.mem[0x0404 + i * 2 ..][0..2], head, .little);
    }
    std.mem.writeInt(u16, Ctx.mem[0x0402..0x0404], reqs.len, .little);

    blk.pollRequests();

    try std.testing.expectEqual(@as(u16, reqs.len), blk.request_last_avail);
    try std.testing.expectEqual(@as(u16, reqs.len), std.mem.readInt(u16, Ctx.mem[0x0602..0x0604], .little));
    for (0..reqs.len) |i| {
        try std.testing.expectEqual(@as(u8, @backingInt(Status.ok)), Ctx.mem[0x1000 + i * 32 + 16]);
    }
    try std.testing.expect(std.mem.allEqual(u8, Ctx.mem[0x4000..0x5000], 0x11));
    try std.testing.expect(std.mem.allEqual(u8, Ctx.mem[0x5000..0x6000], 0x22));

    // Rapid back-to-back epochs separated by FLUSH barriers must never race or
    // leak stale ops into subsequent epochs.
    for (0..8) |round| {
        const pat_a: u8 = @intCast(0x30 + round * 2);
        const pat_b: u8 = @intCast(0x31 + round * 2);
        @memset(Ctx.mem[0x2000..0x3000], pat_a);
        @memset(Ctx.mem[0x3000..0x4000], pat_b);
        @memset(Ctx.mem[0x4000..0x6000], 0);

        const base_idx = blk.request_last_avail;
        for (0..reqs.len) |i| {
            const head: u16 = @intCast(if (i <= 2) i * 3 else 2 * 3 + 2 + (i - 3) * 3);
            std.mem.writeInt(
                u16,
                Ctx.mem[0x0404 + ((base_idx +% @as(u16, @intCast(i))) % 32) * 2 ..][0..2],
                head,
                .little,
            );
            Ctx.mem[0x1000 + i * 32 + 16] = 0xFF;
        }
        std.mem.writeInt(
            u16,
            Ctx.mem[0x0402..0x0404],
            base_idx +% @as(u16, @intCast(reqs.len)),
            .little,
        );
        blk.pollRequests();

        try std.testing.expect(std.mem.allEqual(u8, Ctx.mem[0x4000..0x5000], pat_a));
        try std.testing.expect(std.mem.allEqual(u8, Ctx.mem[0x5000..0x6000], pat_b));
        if (blk.worker_pool) |pool| {
            pool.mutex.lockUncancelable(global.io());
            const active = pool.active_workers;
            const rem = pool.remaining;
            pool.mutex.unlock(global.io());
            try std.testing.expectEqual(@as(usize, 0), active);
            try std.testing.expectEqual(@as(usize, 0), rem);
        }
    }
}

test "Block full-ring EVENT_IDX updates avail_event and malformed availHead does not hang" {
    const Ctx = struct {
        var mem: [8192]u8 = undefined;
        fn get(addr: u64, len: usize) ?[]u8 {
            if (addr + len > mem.len) return null;
            return mem[@intCast(addr)..][0..len];
        }
        fn putDesc(idx: usize, addr: u64, len: u32, flags: u16, next: u16) void {
            const off = idx * 16;
            std.mem.writeInt(u64, mem[off..][0..8], addr, .little);
            std.mem.writeInt(u32, mem[off + 8 ..][0..4], len, .little);
            std.mem.writeInt(u16, mem[off + 12 ..][0..2], flags, .little);
            std.mem.writeInt(u16, mem[off + 14 ..][0..2], next, .little);
        }
    };
    @memset(&Ctx.mem, 0);

    const blk = try Block.init(std.testing.allocator);
    defer blk.deinit();
    blk.setGuestMemory(GuestMemory.bindGlobal(Ctx.get));
    blk.transport.driver_features = (1 << 32) | ring.Features.EVENT_IDX;

    // Queue size 4: fill all 4 slots with 1-desc invalid requests so processed == qc.num.
    blk.transport.queues[0] = .{
        .num = 4,
        .ready = true,
        .desc_addr = 0x0000,
        .driver_addr = 0x0200,
        .device_addr = 0x0400,
    };
    for (0..4) |i| {
        Ctx.putDesc(i, 0x0800, 16, 0, 0);
        std.mem.writeInt(u16, Ctx.mem[0x0204 + i * 2 ..][0..2], @intCast(i), .little);
    }
    std.mem.writeInt(u16, Ctx.mem[0x0202..0x0204], 4, .little);
    blk.pollRequests();

    // avail_event at used_ring + 4 + 4*8 = 0x0424 MUST advance to 4 (not stay 0).
    try std.testing.expectEqual(@as(u16, 4), blk.request_last_avail);
    try std.testing.expectEqual(@as(u16, 4), std.mem.readInt(u16, Ctx.mem[0x0424..0x0426], .little));

    // Malformed avail.ring head (0xFFFF >= qc.num) must terminate immediately.
    std.mem.writeInt(u16, Ctx.mem[0x0204..0x0206], 0xFFFF, .little);
    std.mem.writeInt(u16, Ctx.mem[0x0202..0x0204], 5, .little);
    blk.pollRequests();
    try std.testing.expectEqual(@as(u16, 4), blk.request_last_avail);
}

test "Block 131-descriptor read without SEG_MAX fills all sectors and writes real status byte" {
    const path = ".zig-cache/blk-131-desc-test.img";
    const num_sectors: usize = 129;
    {
        const f = try std.Io.Dir.cwd().createFile(global.io(), path, .{});
        defer f.close(global.io());
        var sector_buf: [Block.SECTOR_SIZE]u8 = undefined;
        for (0..num_sectors) |s| {
            @memset(&sector_buf, @as(u8, @truncate(0x20 + s)));
            try f.writePositionalAll(global.io(), &sector_buf, s * Block.SECTOR_SIZE);
        }
    }
    defer std.Io.Dir.cwd().deleteFile(global.io(), path) catch {};

    const blk = try Block.init(std.testing.allocator);
    defer blk.deinit();
    try blk.attachDisk(path, false);

    // 256 KiB synthetic guest RAM for a 512-entry ring + 129 * 512 B data buffers.
    const mem = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(mem);
    @memset(mem, 0);
    blk.setGuestMemory(GuestMemory.bindSlice(0, mem));

    // Negotiate VERSION_1 + RING_COMMON only (SEG_MAX intentionally omitted).
    blk.transport.driver_features = (1 << 32) | ring.Features.RING_COMMON;

    const desc_addr: u64 = 0x0000;
    const avail_addr: u64 = 0x3000;
    const used_addr: u64 = 0x4000;
    const hdr_addr: u64 = 0x6000;
    const status_addr: u64 = 0x6100;
    const data_base: u64 = 0x10000;

    blk.transport.queues[0] = .{
        .num = Block.QUEUE_SIZE,
        .ready = true,
        .desc_addr = desc_addr,
        .driver_addr = avail_addr,
        .device_addr = used_addr,
    };

    const putDesc = struct {
        fn write(buf: []u8, idx: usize, addr: u64, len: u32, flags: u16, next: u16) void {
            const off = idx * 16;
            std.mem.writeInt(u64, buf[off..][0..8], addr, .little);
            std.mem.writeInt(u32, buf[off + 8 ..][0..4], len, .little);
            std.mem.writeInt(u16, buf[off + 12 ..][0..2], flags, .little);
            std.mem.writeInt(u16, buf[off + 14 ..][0..2], next, .little);
        }
    }.write;

    // Header: read starting at sector 0.
    const hdr = RequestHeader{ .type = @backingInt(RequestType.in), .sector = 0 };
    @memcpy(mem[@intCast(hdr_addr)..][0..@sizeOf(RequestHeader)], std.mem.asBytes(&hdr));
    mem[@intCast(status_addr)] = 0xFF;

    // 131 descriptors: 1 header + 129 writable 512 B buffers + 1 writable status byte.
    putDesc(mem, 0, hdr_addr, @sizeOf(RequestHeader), ring.Desc.F_NEXT, 1);
    for (0..num_sectors) |s| {
        const buf_addr = data_base + @as(u64, s) * Block.SECTOR_SIZE;
        putDesc(
            mem,
            1 + s,
            buf_addr,
            @intCast(Block.SECTOR_SIZE),
            ring.Desc.F_WRITE | ring.Desc.F_NEXT,
            @intCast(2 + s),
        );
    }
    putDesc(mem, 1 + num_sectors, status_addr, 1, ring.Desc.F_WRITE, 0);

    std.mem.writeInt(u16, mem[@intCast(avail_addr + 4)..][0..2], 0, .little);
    std.mem.writeInt(u16, mem[@intCast(avail_addr + 2)..][0..2], 1, .little);
    blk.pollRequests();

    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, mem[@intCast(used_addr + 2)..][0..2], .little));
    const used_len = std.mem.readInt(u32, mem[@intCast(used_addr + 8)..][0..4], .little);
    try std.testing.expectEqual(@as(u32, num_sectors * Block.SECTOR_SIZE + 1), used_len);
    try std.testing.expectEqual(@as(u8, @backingInt(Status.ok)), mem[@intCast(status_addr)]);
    for (0..num_sectors) |s| {
        const expected: u8 = @truncate(0x20 + s);
        const buf = mem[@intCast(data_base + @as(u64, s) * Block.SECTOR_SIZE)..][0..Block.SECTOR_SIZE];
        try std.testing.expect(std.mem.allEqual(u8, buf, expected));
    }
}
