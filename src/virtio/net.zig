//! Virtio network device from virtio 1.2 section 5.1.
//!
//! Frames cross guest-memory virtqueues and a pluggable host backend.
//!
//! Queues:
//!   0: receiveq (host → guest frames)
//!   1: transmitq (guest → host frames)
//!
//! Every buffer starts with the 12-byte virtio_net_hdr (VIRTIO_F_VERSION_1).
//! Supports checksum offload (CSUM/GUEST_CSUM), TCPv4 TSO/GSO (HOST_TSO4/
//! GUEST_TSO4), mergeable RX buffers (MRG_RXBUF), and split-ring EVENT_IDX/
//! INDIRECT_DESC batching.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const callback_binding = @import("../callback.zig");
const global = @import("../global.zig");
const GuestMemory = @import("../guest_memory.zig").GuestMemory;
const mmio = @import("mmio.zig");
const ring = @import("ring.zig");

const log = std.log.scoped(.virtio_net);

/// Net feature bits (virtio 1.2 section 5.1.3).
pub const Features = struct {
    /// Device handles packets with partial checksum.
    pub const CSUM: u64 = 1 << 0;
    /// Driver handles packets with partial checksum.
    pub const GUEST_CSUM: u64 = 1 << 1;
    /// Device provides a MAC address in config space.
    pub const MAC: u64 = 1 << 5;
    /// Driver can receive TSOv4.
    pub const GUEST_TSO4: u64 = 1 << 7;
    /// Device can receive TSOv4.
    pub const HOST_TSO4: u64 = 1 << 11;
    /// Driver can merge receive buffers.
    pub const MRG_RXBUF: u64 = 1 << 15;
    /// All supported offload bits.
    pub const OFFLOADS: u64 = CSUM | GUEST_CSUM | GUEST_TSO4 | HOST_TSO4 | MRG_RXBUF;
};

/// virtio_net_hdr with VIRTIO_F_VERSION_1 (12 bytes).
pub const NetHeader = extern struct {
    flags: u8 = 0,
    gso_type: u8 = 0,
    hdr_len: u16 = 0,
    gso_size: u16 = 0,
    csum_start: u16 = 0,
    csum_offset: u16 = 0,
    num_buffers: u16 = 1,

    pub const F_NEEDS_CSUM: u8 = 1;
    pub const F_DATA_VALID: u8 = 2;
    pub const GSO_NONE: u8 = 0;
    pub const GSO_TCPV4: u8 = 1;
    pub const GSO_ECN: u8 = 0x80;
};

/// Net config space.
pub const Config = extern struct {
    mac: [6]u8,
    status: u16 = 0,
    max_virtqueue_pairs: u16 = 1,
    mtu: u16 = 1500,
};

/// Frame sink for guest → host traffic. The frame is borrowed only for the
/// callback duration. The callback may run on the vCPU thread; backends queue
/// replies via queueRxFrame.
pub const Tx = callback_binding.Binding1([]const u8, void);

const RxFrame = packed struct(u32) {
    storage_index: u10,
    len: u17,
    data_valid: bool = false,
    gso_tcpv4: bool = false,
    _padding: u3 = 0,
};

const RxStorage = struct {
    ptr: ?[*]u8,
    capacity: u32,
    next_free: u16,
    reserved: bool,

    fn bytes(self: RxStorage) []u8 {
        assert(self.ptr != null);
        assert(self.capacity > 0);
        return self.ptr.?[0..self.capacity];
    }
};

const rx_index_none: u16 = std.math.maxInt(u16);

pub const RxReservation = struct {
    bytes: []u8,
    storage_index: u16,
};

/// Network device.
pub const Net = struct {
    alloc: Allocator,
    transport: mmio.Transport,
    transport_queues: [2]mmio.QueueConfig,
    config: Config,

    /// Shadow avail-ring cursors.
    rx_last_avail: u16,
    tx_last_avail: u16,
    /// Payload byte offset into the head RX GSO frame when fallback
    /// segmentation pauses mid-frame due to a full/short guest RX ring.
    rx_gso_offset: u32 = 0,
    /// Set once an impossible avail jump has been logged; cleared by reset.
    avail_jump_warned: bool = false,
    /// When true, pass non-GSO NEEDS_CSUM TX frames directly to backend without
    /// finalizing checksums (safe only for backends that ignore L4 checksums).
    tx_csum_passthrough: bool = false,

    /// Frames waiting for guest RX buffers. Guarded by rx_mutex: backend
    /// threads append, the vCPU thread detaches batches and copies unlocked.
    rx_frames: [MAX_RX_QUEUED]RxFrame,
    rx_storage: [MAX_RX_QUEUED]RxStorage,
    rx_buffer_pool: [MAX_RX_QUEUED][RX_BUFFER_SIZE]u8,
    rx_head: usize,
    rx_count: usize,
    rx_reserved_count: usize,
    /// O(1) free list of pooled RX_BUFFER_SIZE slots.
    rx_free_head: u16,
    /// O(1) free list of heap-grown oversized (>RX_BUFFER_SIZE) slots.
    rx_large_free_head: u16 = rx_index_none,
    /// Fast-path atomic indicator so idle vCPU polls skip rx_mutex completely.
    rx_has_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Atomic mirror of `rx_count + rx_reserved_count` so `rxReady()` is lock-free.
    rx_occupancy: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    rx_mutex: std.Io.Mutex,
    /// Optional wakeup fired when RX occupancy drops below RX_BACKPRESSURE.
    rx_drain_notify: ?callback_binding.Binding0(void) = null,

    /// Guest memory accessor.
    guest_memory: ?GuestMemory,

    /// Guest → host frame sink.
    tx: ?Tx,

    pub const Error = Allocator.Error;
    pub const QUEUE_SIZE: u16 = 256;
    pub const MAX_FRAME: usize = 65550;
    pub const MAX_RX_QUEUED: usize = 1024;
    pub const RX_BUFFER_SIZE: usize = 2048;
    pub const MAX_RX_BATCH: usize = 64;
    pub const MAX_MERGED_BUFFERS: usize = QUEUE_SIZE;
    pub const DEFAULT_GSO_MSS: u16 = 1400;
    /// Back-pressure threshold: a frame source (e.g. the NAT TCP relay)
    /// should stop producing while the queue is at/above this, so it never
    /// overflows and drops — dropping a TCP segment in a proxy with no
    /// retransmit stalls the connection permanently.
    pub const RX_BACKPRESSURE: usize = 768;

    /// Default guest MAC (locally administered).
    pub const GUEST_MAC = [6]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 };

    pub fn init(alloc: Allocator) Error!*Net {
        // VIRTIO_F_VERSION_1 (bit 32) is required for modern virtio-mmio
        const virtio_version_1: u64 = 1 << 32;
        const features = Features.MAC | Features.OFFLOADS |
            ring.Features.RING_COMMON | virtio_version_1;
        const net = try alloc.create(Net);
        errdefer alloc.destroy(net);
        net.* = .{
            .alloc = alloc,
            .transport = undefined,
            .transport_queues = undefined,
            .config = .{ .mac = GUEST_MAC },
            .rx_last_avail = 0,
            .tx_last_avail = 0,
            .rx_frames = undefined,
            .rx_storage = undefined,
            .rx_buffer_pool = undefined,
            .rx_head = 0,
            .rx_count = 0,
            .rx_reserved_count = 0,
            .rx_free_head = 0,
            .rx_large_free_head = rx_index_none,
            .rx_mutex = .init,
            .guest_memory = null,
            .tx = null,
        };
        for (&net.rx_storage, 0..) |*storage, index| {
            storage.* = .{
                .ptr = net.rx_buffer_pool[index][0..].ptr,
                .capacity = RX_BUFFER_SIZE,
                .next_free = if (index + 1 < MAX_RX_QUEUED)
                    @intCast(index + 1)
                else
                    rx_index_none,
                .reserved = false,
            };
        }

        net.transport.initEmbedded(1, features, &net.transport_queues); // 1 = net device ID
        net.transport.setNotifyCallback(mmio.bindNotify(Net, net, handleNotify));

        assert(net.transport.device_id == 1);
        assert(@sizeOf(RxFrame) == 4);
        assert(@sizeOf(RxStorage) == 16);

        return net;
    }

    /// Enable or disable advertised offload features before driver negotiation.
    pub fn setOffloadsEnabled(self: *Net, enabled: bool) void {
        if (enabled) {
            self.transport.device_features |= Features.OFFLOADS;
        } else {
            self.transport.device_features &= ~Features.OFFLOADS;
        }
    }

    pub fn setRxDrainNotify(self: *Net, notify: callback_binding.Binding0(void)) void {
        self.rx_drain_notify = notify;
    }

    pub fn deinit(self: *Net) void {
        for (&self.rx_storage, 0..) |*storage, index| {
            if (storage.ptr != null and !self.isPooledStorage(@intCast(index))) {
                self.alloc.free(storage.bytes());
            }
        }
        self.alloc.destroy(self);
    }

    pub fn setGuestMemory(self: *Net, memory: GuestMemory) void {
        self.guest_memory = memory;
    }

    pub fn setIrqCallback(self: *Net, irq: mmio.Irq) void {
        self.transport.setIrqCallback(irq);
    }

    pub fn setTxCallback(self: *Net, tx: Tx) void {
        self.tx = tx;
    }

    /// Reset queue-owned state when the guest resets the PCI transport.
    pub fn reset(self: *Net) void {
        self.transport.reset();
        self.rx_last_avail = 0;
        self.tx_last_avail = 0;
        self.rx_gso_offset = 0;
        self.avail_jump_warned = false;
    }

    /// True when the guest has negotiated all features required to receive
    /// partial-checksum multi-MSS GSO_TCPV4 RX frames without host fallback.
    pub fn rxGsoReady(self: *const Net) bool {
        const required = Features.GUEST_TSO4 | Features.GUEST_CSUM | Features.MRG_RXBUF;
        return (self.transport.negotiatedFeatures() & required) == required;
    }

    /// Queue a frame for delivery to the guest. Thread-safe; the frame
    /// is copied. Drops when the queue is full (like a real NIC).
    pub fn queueRxFrame(self: *Net, frame: []const u8) void {
        if (frame.len == 0 or frame.len > MAX_FRAME) return;

        self.rx_mutex.lockUncancelable(global.io());
        defer self.rx_mutex.unlock(global.io());
        if (self.rx_count + self.rx_reserved_count >= self.rx_frames.len) return;

        const storage_index = self.takeRxStorage(frame.len) orelse return;
        const storage = self.rx_storage[storage_index].bytes();
        @memcpy(storage[0..frame.len], frame);
        self.appendRxFrameLocked(storage_index, frame.len, false, frame.len > 1514);
    }

    /// Queue multiple frames under a single rx_mutex acquisition.
    /// Returns the number of frames accepted.
    pub fn queueRxFrameBatch(self: *Net, frames: []const []const u8) usize {
        if (frames.len == 0) return 0;

        self.rx_mutex.lockUncancelable(global.io());
        defer self.rx_mutex.unlock(global.io());
        var accepted: usize = 0;
        for (frames) |frame| {
            if (frame.len == 0 or frame.len > MAX_FRAME) continue;
            if (self.rx_count + self.rx_reserved_count >= self.rx_frames.len) break;
            const storage_index = self.takeRxStorage(frame.len) orelse break;
            const storage = self.rx_storage[storage_index].bytes();
            @memcpy(storage[0..frame.len], frame);
            self.appendRxFrameLocked(storage_index, frame.len, false, frame.len > 1514);
            accepted += 1;
        }
        return accepted;
    }

    /// Reserve exclusive RX slab storage for a producer to fill directly.
    pub fn reserveRxFrame(self: *Net, frame_len: usize) ?RxReservation {
        if (frame_len == 0 or frame_len > MAX_FRAME) return null;

        self.rx_mutex.lockUncancelable(global.io());
        defer self.rx_mutex.unlock(global.io());
        return self.reserveRxFrameLocked(frame_len);
    }

    /// Reserve up to `out.len` RX slots under a single rx_mutex acquisition.
    pub fn reserveRxBatch(self: *Net, frame_len: usize, out: []RxReservation) usize {
        if (frame_len == 0 or frame_len > MAX_FRAME or out.len == 0) return 0;

        self.rx_mutex.lockUncancelable(global.io());
        defer self.rx_mutex.unlock(global.io());
        var count: usize = 0;
        while (count < out.len) : (count += 1) {
            out[count] = self.reserveRxFrameLocked(frame_len) orelse break;
        }
        return count;
    }

    fn reserveRxFrameLocked(self: *Net, frame_len: usize) ?RxReservation {
        if (self.rx_count + self.rx_reserved_count >= self.rx_frames.len) return null;

        const storage_index = self.takeRxStorage(frame_len) orelse return null;
        const storage = &self.rx_storage[storage_index];
        assert(!storage.reserved);
        assert(storage.capacity >= frame_len);
        storage.reserved = true;
        self.rx_reserved_count += 1;
        self.syncRxOccupancyLocked();
        return .{
            .bytes = storage.bytes()[0..frame_len],
            .storage_index = storage_index,
        };
    }

    /// Return an unpublished reservation to the pool without enqueuing a frame.
    pub fn cancelRxFrame(self: *Net, reservation: RxReservation) void {
        assert(reservation.storage_index < self.rx_storage.len);
        self.rx_mutex.lockUncancelable(global.io());
        defer self.rx_mutex.unlock(global.io());
        self.cancelRxFrameLocked(reservation);
    }

    /// Cancel multiple unpublished reservations under a single rx_mutex lock.
    pub fn cancelRxBatch(self: *Net, reservations: []const RxReservation) void {
        if (reservations.len == 0) return;
        self.rx_mutex.lockUncancelable(global.io());
        defer self.rx_mutex.unlock(global.io());
        for (reservations) |reservation| self.cancelRxFrameLocked(reservation);
    }

    fn cancelRxFrameLocked(self: *Net, reservation: RxReservation) void {
        const storage = &self.rx_storage[reservation.storage_index];
        assert(storage.reserved);
        assert(storage.bytes().ptr == reservation.bytes.ptr);
        assert(self.rx_reserved_count > 0);
        storage.reserved = false;
        self.rx_reserved_count -= 1;
        self.pushFreeStorage(reservation.storage_index);
        self.syncRxOccupancyLocked();
    }

    /// Publish a directly-filled RX reservation to the guest queue.
    pub fn commitRxFrame(self: *Net, reservation: RxReservation) void {
        assert(reservation.bytes.len > 0);
        assert(reservation.storage_index < self.rx_storage.len);

        self.rx_mutex.lockUncancelable(global.io());
        defer self.rx_mutex.unlock(global.io());
        self.commitRxFrameLocked(reservation);
    }

    /// Publish multiple directly-filled RX reservations under one rx_mutex lock.
    /// Returns true if the queue transitioned from empty to non-empty.
    pub fn commitRxBatch(self: *Net, reservations: []const RxReservation) bool {
        if (reservations.len == 0) return false;
        self.rx_mutex.lockUncancelable(global.io());
        defer self.rx_mutex.unlock(global.io());
        const was_empty = self.rx_count == 0;
        for (reservations) |reservation| self.commitRxFrameLocked(reservation);
        return was_empty;
    }

    fn commitRxFrameLocked(self: *Net, reservation: RxReservation) void {
        const storage = &self.rx_storage[reservation.storage_index];
        assert(storage.reserved);
        assert(storage.bytes().ptr == reservation.bytes.ptr);
        assert(self.rx_reserved_count > 0);
        assert(self.rx_count < self.rx_frames.len);

        storage.reserved = false;
        self.rx_reserved_count -= 1;
        self.appendRxFrameLocked(
            reservation.storage_index,
            reservation.bytes.len,
            false,
            reservation.bytes.len > 1514,
        );
    }

    fn appendRxFrameLocked(
        self: *Net,
        storage_index: u16,
        frame_len: usize,
        data_valid: bool,
        gso_tcpv4: bool,
    ) void {
        const tail = (self.rx_head + self.rx_count) % self.rx_frames.len;
        self.rx_frames[tail] = .{
            .storage_index = @intCast(storage_index),
            .len = @intCast(frame_len),
            .data_valid = data_valid,
            .gso_tcpv4 = gso_tcpv4,
        };
        self.rx_count += 1;
        self.rx_has_pending.store(true, .release);
        self.syncRxOccupancyLocked();
    }

    inline fn syncRxOccupancyLocked(self: *Net) void {
        self.rx_occupancy.store(self.rx_count + self.rx_reserved_count, .seq_cst);
    }

    /// True while the RX queue has headroom. Lock-free atomic check so frame
    /// producers (e.g. the NAT TCP relay) never contend on `rx_mutex`.
    pub fn rxReady(self: *const Net) bool {
        return self.rx_occupancy.load(.seq_cst) < RX_BACKPRESSURE;
    }

    pub fn read(self: *Net, offset: u12) u32 {
        if (offset >= @backingInt(mmio.Reg.config)) {
            return self.readConfig(offset - @backingInt(mmio.Reg.config));
        }
        return self.transport.read(offset);
    }

    pub fn write(self: *Net, offset: u12, value: u32) void {
        if (offset >= @backingInt(mmio.Reg.config)) {
            return; // config is read-only
        }
        self.transport.write(offset, value);
    }

    fn readConfig(self: *Net, offset: u12) u32 {
        const config_bytes = std.mem.asBytes(&self.config);
        if (offset + 4 <= config_bytes.len) {
            return std.mem.readInt(u32, config_bytes[offset..][0..4], .little);
        }
        // MAC is read with byte/short granularity by some drivers; serve
        // partial tail reads as zero-extended.
        if (offset < config_bytes.len) {
            var value: u32 = 0;
            var i: u12 = 0;
            while (offset + i < config_bytes.len and i < 4) : (i += 1) {
                value |= @as(u32, config_bytes[offset + i]) << @intCast(8 * i);
            }
            return value;
        }
        return 0;
    }

    fn handleNotify(self: *Net, queue_idx: u32) void {
        switch (queue_idx) {
            0 => self.processRx(),
            1 => self.processTx(),
            else => {},
        }
    }

    /// Poll both directions. Called from the vCPU loop.
    pub fn poll(self: *Net) void {
        self.processTx();
        self.processRx();
    }

    fn processTx(self: *Net) void {
        const qc = self.transport.queues[1];
        const get_mem = self.guest_memory orelse return;
        const features = self.transport.negotiatedFeatures();
        var view = ring.QueueView.init(qc, features, get_mem) orelse return;
        const pending = view.validPending(self.tx_last_avail) orelse {
            if (!self.avail_jump_warned) {
                self.avail_jump_warned = true;
                const jump = view.avail_idx -% self.tx_last_avail;
                log.warn("rejecting TX avail jump {} larger than queue {}", .{ jump, qc.num });
            }
            return;
        };
        if (pending == 0) return;

        var desc_buf: [ring.Chain.MAX_CHAIN]ring.Desc = undefined;
        var processed: u32 = 0;
        var avail_idx = view.avail_idx;
        outer: while (processed < qc.num) {
            while (self.tx_last_avail != avail_idx and processed < qc.num) : (processed += 1) {
                const head = view.availHead(self.tx_last_avail) orelse break :outer;
                const count = view.collectChain(head, &desc_buf);
                self.transmitDescs(desc_buf[0..count], get_mem);
                view.pushUsed(head, 0);
                self.tx_last_avail +%= 1;
            }
            view.setAvailEvent(self.tx_last_avail);
            if (!view.event_idx or processed >= qc.num) break;
            avail_idx = view.refreshAvailIdx();
            if (self.tx_last_avail == avail_idx) break;
            if (avail_idx -% self.tx_last_avail > qc.num) break;
        }
        view.setAvailEvent(self.tx_last_avail);

        if (view.commitUsed()) {
            self.transport.signalUsedBuffer();
        }
    }

    /// Gather one TX chain (validating the 12-byte header) and hand the
    /// frame to the backend.
    fn transmitChain(self: *Net, chain: *const ring.Chain, memory: GuestMemory) void {
        self.transmitDescs(chain.slice(), memory);
    }

    fn transmitDescs(self: *Net, descs: []const ring.Desc, memory: GuestMemory) void {
        if (descs.len == 1) {
            const desc = descs[0];
            if (!desc.isWrite() and desc.len > @sizeOf(NetHeader) and
                desc.len <= @sizeOf(NetHeader) + MAX_FRAME)
            {
                const mem = memory.get(desc.addr, desc.len) orelse return;
                const hdr = std.mem.bytesToValue(NetHeader, mem[0..@sizeOf(NetHeader)]);
                const frame = mem[@sizeOf(NetHeader)..];
                self.dispatchTxFrame(hdr, frame);
                return;
            }
        }
        if (descs.len == 2) {
            const header_desc = descs[0];
            const frame_desc = descs[1];
            if (!header_desc.isWrite() and !frame_desc.isWrite() and
                header_desc.len == @sizeOf(NetHeader) and
                frame_desc.len > 0 and frame_desc.len <= MAX_FRAME)
            {
                const hdr_mem = memory.get(header_desc.addr, header_desc.len) orelse return;
                const frame = memory.get(frame_desc.addr, frame_desc.len) orelse return;
                const hdr = std.mem.bytesToValue(NetHeader, hdr_mem[0..@sizeOf(NetHeader)]);
                self.dispatchTxFrame(hdr, frame);
                return;
            }
        }

        self.transmitGathered(descs, memory);
    }

    noinline fn transmitGathered(
        self: *Net,
        descs: []const ring.Desc,
        memory: GuestMemory,
    ) void {
        var hdr_bytes: [@sizeOf(NetHeader)]u8 = undefined;
        var hdr_filled: usize = 0;
        var frame_buf: [MAX_FRAME]u8 = undefined;
        var frame_len: usize = 0;

        for (descs) |desc| {
            if (desc.isWrite()) continue;
            const mem = memory.get(desc.addr, desc.len) orelse return;
            var data: []const u8 = mem;
            if (hdr_filled < hdr_bytes.len) {
                const n = @min(hdr_bytes.len - hdr_filled, data.len);
                @memcpy(hdr_bytes[hdr_filled..][0..n], data[0..n]);
                hdr_filled += n;
                data = data[n..];
            }
            const room = frame_buf.len - frame_len;
            const n = @min(room, data.len);
            @memcpy(frame_buf[frame_len..][0..n], data[0..n]);
            frame_len += n;
        }

        if (hdr_filled < hdr_bytes.len or frame_len == 0) return;
        const hdr = std.mem.bytesToValue(NetHeader, &hdr_bytes);
        self.dispatchTxFrame(hdr, frame_buf[0..frame_len]);
    }

    /// Validate guest NetHeader offload fields (when negotiated) and forward
    /// frame to backend.
    fn dispatchTxFrame(self: *Net, hdr: NetHeader, frame: []const u8) void {
        assert(frame.len > 0);
        assert(frame.len <= MAX_FRAME);
        const tx = self.tx orelse return;
        const features = self.transport.negotiatedFeatures();
        const csum_negotiated = (features & Features.CSUM) != 0;
        const tso4_negotiated = (features & Features.HOST_TSO4) != 0;
        if (!csum_negotiated and !tso4_negotiated) {
            tx.call(frame);
            return;
        }
        if (!validateTxHeader(hdr, frame, csum_negotiated, tso4_negotiated)) return;

        const gso_base = hdr.gso_type & ~NetHeader.GSO_ECN;
        if (!self.tx_csum_passthrough and gso_base == NetHeader.GSO_TCPV4) {
            if (self.dispatchSegmentedTcpV4(hdr, frame, tx)) return;
        }
        if ((hdr.flags & NetHeader.F_NEEDS_CSUM) != 0 and !self.tx_csum_passthrough) {
            self.dispatchChecksumCompleted(hdr, frame, tx);
            return;
        }
        tx.call(frame);
    }

    const L2Header = struct {
        eth_type: u16,
        l2_len: usize,
    };

    /// Parse Ethernet II plus optional 802.1Q (0x8100) / 802.1ad (0x88A8) tags.
    fn parseEthernetL2(frame: []const u8) ?L2Header {
        if (frame.len < 14) return null;
        var offset: usize = 12;
        var eth_type = std.mem.readInt(u16, frame[offset..][0..2], .big);
        offset += 2;
        var tags: usize = 0;
        while ((eth_type == 0x8100 or eth_type == 0x88A8) and tags < 4) : (tags += 1) {
            if (offset + 4 > frame.len) return null;
            eth_type = std.mem.readInt(u16, frame[offset + 2 ..][0..2], .big);
            offset += 4;
        }
        return .{ .eth_type = eth_type, .l2_len = offset };
    }

    /// Validate all guest-controlled VirtIO 1.2 section 5.1.6.2 offload fields.
    pub fn validateTxHeader(
        hdr: NetHeader,
        frame: []const u8,
        allow_csum: bool,
        allow_tso4: bool,
    ) bool {
        const gso_base = hdr.gso_type & ~NetHeader.GSO_ECN;
        if (gso_base != NetHeader.GSO_NONE and
            !(allow_tso4 and gso_base == NetHeader.GSO_TCPV4))
        {
            return false;
        }
        if ((hdr.flags & NetHeader.F_NEEDS_CSUM) != 0) {
            if (!allow_csum) return false;
            const csum_off = std.math.add(usize, hdr.csum_start, hdr.csum_offset) catch return false;
            const csum_end = std.math.add(usize, csum_off, 2) catch return false;
            if (csum_end > frame.len) return false;
        }
        if (gso_base == NetHeader.GSO_TCPV4) {
            if (hdr.gso_size == 0) return false;
            const l2 = parseEthernetL2(frame) orelse return false;
            if (l2.eth_type != 0x0800) return false;
            if (hdr.hdr_len < l2.l2_len + 40 or hdr.hdr_len > frame.len) return false;
            const ip = frame[l2.l2_len..];
            if ((ip[0] >> 4) != 4) return false;
            const ihl: usize = @as(usize, ip[0] & 0x0F) * 4;
            if (ihl < 20 or ip[9] != 6) return false;
            const tcp_off = l2.l2_len + ihl;
            if (tcp_off + 20 > hdr.hdr_len) return false;
            const tcp_hdr_len: usize = @as(usize, frame[tcp_off + 12] >> 4) * 4;
            if (tcp_hdr_len < 20 or tcp_off + tcp_hdr_len > frame.len) return false;
        }
        return true;
    }

    /// Segment a guest GSO_TCPV4 frame whose payload exceeds
    /// min(hdr.gso_size, (l2_len + 1500) - hdr_len) into wire-sized TCP/IPv4
    /// segments with fresh per-segment IPv4 and TCP checksums. Returns true if
    /// the frame was handled (segmented or dropped for exceeding the bound).
    noinline fn dispatchSegmentedTcpV4(
        _: *Net,
        hdr: NetHeader,
        frame: []const u8,
        tx: Tx,
    ) bool {
        const l2 = parseEthernetL2(frame) orelse return false;
        if (l2.eth_type != 0x0800 or hdr.gso_size == 0 or frame.len < l2.l2_len + 40) return false;
        const ip = frame[l2.l2_len..];
        if ((ip[0] >> 4) != 4 or ip[9] != 6) return false;
        const ihl: usize = @as(usize, ip[0] & 0x0F) * 4;
        const tcp_off = l2.l2_len + ihl;
        if (ihl < 20 or tcp_off + 20 > frame.len) return false;
        const tcp_hdr_len: usize = @as(usize, frame[tcp_off + 12] >> 4) * 4;
        const hdr_len = tcp_off + tcp_hdr_len;
        const max_wire_len = l2.l2_len + 1500;
        if (tcp_hdr_len < 20 or hdr_len > frame.len or hdr_len >= max_wire_len) return false;

        const ip_total = std.mem.readInt(u16, ip[2..4], .big);
        const l3_len: usize = if (ip_total >= ihl + tcp_hdr_len and ip_total <= frame.len - l2.l2_len)
            ip_total
        else
            frame.len - l2.l2_len;
        if (l3_len <= ihl + tcp_hdr_len) return false;
        const payload = frame[hdr_len .. l2.l2_len + l3_len];

        const mss: usize = @min(@as(usize, hdr.gso_size), max_wire_len - hdr_len);
        if (payload.len <= mss) return false;

        const max_segments: usize = 1024;
        if (payload.len > mss * max_segments) return true;

        const base_ip_id = std.mem.readInt(u16, ip[4..6], .big);
        const base_seq = std.mem.readInt(u32, frame[tcp_off + 4 ..][0..4], .big);
        const base_flags = frame[tcp_off + 13];

        var seg_buf: [14 + 4 * 4 + 1500]u8 = undefined;
        assert(max_wire_len <= seg_buf.len);
        @memcpy(seg_buf[0..hdr_len], frame[0..hdr_len]);

        var offset: usize = 0;
        var seg_idx: u16 = 0;
        while (offset < payload.len) : (seg_idx += 1) {
            const chunk = @min(payload.len - offset, mss);
            const seg_len = buildTcpV4Segment(
                &seg_buf,
                l2.l2_len,
                ihl,
                tcp_hdr_len,
                base_ip_id +% seg_idx,
                base_seq +% @as(u32, @intCast(offset)),
                base_flags,
                seg_idx == 0,
                offset + chunk == payload.len,
                payload[offset..][0..chunk],
            );
            tx.call(seg_buf[0..seg_len]);
            offset += chunk;
        }
        return true;
    }

    fn buildTcpV4Segment(
        seg_buf: []u8,
        l2_len: usize,
        ihl: usize,
        tcp_hdr_len: usize,
        ip_id: u16,
        seq: u32,
        base_flags: u8,
        is_first: bool,
        is_last: bool,
        chunk: []const u8,
    ) usize {
        const tcp_off = l2_len + ihl;
        const hdr_len = tcp_off + tcp_hdr_len;
        const seg_len = hdr_len + chunk.len;

        const seg_ip = seg_buf[l2_len .. l2_len + ihl];
        std.mem.writeInt(u16, seg_ip[2..4], @intCast(ihl + tcp_hdr_len + chunk.len), .big);
        std.mem.writeInt(u16, seg_ip[4..6], ip_id, .big);
        seg_ip[10] = 0;
        seg_ip[11] = 0;
        std.mem.writeInt(u16, seg_ip[10..12], checksumOnesComplement(seg_ip, 0), .big);

        const seg_tcp = seg_buf[tcp_off..seg_len];
        std.mem.writeInt(u32, seg_tcp[4..8], seq, .big);
        var seg_flags = base_flags;
        if (!is_last) seg_flags &= ~@as(u8, 0x09); // clear FIN (0x01) and PSH (0x08)
        if (!is_first) seg_flags &= ~@as(u8, 0x80); // clear CWR (0x80)
        seg_tcp[13] = seg_flags;
        seg_tcp[16] = 0;
        seg_tcp[17] = 0;
        @memcpy(seg_buf[hdr_len..seg_len], chunk);

        const tcp_sum = tcpV4Checksum(seg_ip[12..16].*, seg_ip[16..20].*, seg_tcp);
        std.mem.writeInt(u16, seg_tcp[16..18], tcp_sum, .big);
        return seg_len;
    }

    /// Complete a guest partial checksum into a local copy without mutating
    /// device-readable guest memory (virtio 1.2 section 2.7.5).
    noinline fn dispatchChecksumCompleted(
        _: *Net,
        hdr: NetHeader,
        frame: []const u8,
        tx: Tx,
    ) void {
        if (frame.len > 2048) {
            dispatchChecksumLarge(hdr, frame, tx);
            return;
        }
        var small_scratch: [2048]u8 = undefined;
        @memcpy(small_scratch[0..frame.len], frame);
        finalizeChecksumAndSend(hdr, small_scratch[0..frame.len], tx);
    }

    noinline fn dispatchChecksumLarge(hdr: NetHeader, frame: []const u8, tx: Tx) void {
        var large_scratch: [MAX_FRAME]u8 = undefined;
        @memcpy(large_scratch[0..frame.len], frame);
        finalizeChecksumAndSend(hdr, large_scratch[0..frame.len], tx);
    }

    fn finalizeChecksumAndSend(hdr: NetHeader, buf: []u8, tx: Tx) void {
        const start: usize = hdr.csum_start;
        const pos = start + hdr.csum_offset;
        // Per VirtIO 1.2 §5.1.6.2, guest partial checksums (including GSO_TCPV4)
        // already seed the pseudo-header sum with tcp_len in buf[pos..pos+2].
        const completed = checksumOnesComplement(buf[start..buf.len], 0);
        // UDP uses 0xFFFF for a zero computed checksum (RFC 768 / RFC 8200 §8.1).
        const final: u16 = if (completed == 0 and isUdpChecksumPacket(buf, hdr)) 0xFFFF else completed;
        std.mem.writeInt(u16, buf[pos..][0..2], final, .big);
        tx.call(buf);
    }

    /// Classify whether `buf` has a UDP header at `hdr.csum_start` (stripping
    /// 802.1Q/802.1ad tags and walking IPv6 extension headers bounded by
    /// `hdr.csum_start`) for RFC 768 / RFC 8200 §8.1 zero-checksum normalization.
    fn isUdpChecksumPacket(buf: []const u8, hdr: NetHeader) bool {
        if (hdr.csum_offset != 6) return false;
        const csum_start: usize = hdr.csum_start;
        if (csum_start > buf.len) return false;
        const l2 = parseEthernetL2(buf) orelse return false;
        const l3_off = l2.l2_len;
        if (l2.eth_type == 0x0800) {
            if (l3_off + 20 > buf.len or (buf[l3_off] >> 4) != 4) return false;
            const ihl: usize = @as(usize, buf[l3_off] & 0x0F) * 4;
            if (ihl < 20 or l3_off + ihl != csum_start) return false;
            return buf[l3_off + 9] == 17;
        }
        if (l2.eth_type == 0x86DD) {
            if (l3_off + 40 > csum_start or (buf[l3_off] >> 4) != 6) return false;
            var next_hdr: u8 = buf[l3_off + 6];
            var off: usize = l3_off + 40;
            while (off < csum_start) {
                switch (next_hdr) {
                    0, 43, 60 => {
                        if (off + 2 > csum_start) return false;
                        const ext_len = (@as(usize, buf[off + 1]) + 1) * 8;
                        if (off + ext_len > csum_start) return false;
                        next_hdr = buf[off];
                        off += ext_len;
                    },
                    44 => {
                        if (off + 8 > csum_start) return false;
                        const frag_off = std.mem.readInt(u16, buf[off + 2 ..][0..2], .big);
                        if ((frag_off & 0xFFF8) != 0) return false;
                        next_hdr = buf[off];
                        off += 8;
                    },
                    else => return false,
                }
            }
            return next_hdr == 17 and off == csum_start;
        }
        return false;
    }

    fn checksumOnesComplement(data: []const u8, initial_sum: u32) u16 {
        var sum: u32 = initial_sum;
        var i: usize = 0;
        while (i + 1 < data.len) : (i += 2) {
            sum += (@as(u32, data[i]) << 8) | data[i + 1];
        }
        if (i < data.len) sum += @as(u32, data[i]) << 8;
        while (sum >> 16 != 0) sum = (sum & 0xFFFF) + (sum >> 16);
        return @truncate(~sum);
    }

    fn tcpV4Checksum(src_ip: [4]u8, dst_ip: [4]u8, tcp_segment: []const u8) u16 {
        var pseudo: u32 = 0;
        pseudo += (@as(u32, src_ip[0]) << 8) | src_ip[1];
        pseudo += (@as(u32, src_ip[2]) << 8) | src_ip[3];
        pseudo += (@as(u32, dst_ip[0]) << 8) | dst_ip[1];
        pseudo += (@as(u32, dst_ip[2]) << 8) | dst_ip[3];
        pseudo += 6; // IPPROTO_TCP
        pseudo += @as(u32, @intCast(tcp_segment.len));
        return checksumOnesComplement(tcp_segment, pseudo);
    }

    /// Detach batches of queued RX frames under rx_mutex, scatter them into
    /// guest memory unlocked, then return storage slots in batch locks,
    /// draining up to `qc.num` descriptors per call.
    fn processRx(self: *Net) void {
        if (!self.rx_has_pending.load(.acquire)) return;
        const qc = self.transport.queues[0];
        const get_mem = self.guest_memory orelse return;
        const features = self.transport.negotiatedFeatures();
        var view = ring.QueueView.init(qc, features, get_mem) orelse return;
        const init_pending = view.validPending(self.rx_last_avail) orelse {
            if (!self.avail_jump_warned) {
                self.avail_jump_warned = true;
                const jump = view.avail_idx -% self.rx_last_avail;
                log.warn("rejecting RX avail jump {} larger than queue {}", .{ jump, qc.num });
            }
            return;
        };
        if (init_pending == 0) {
            view.setAvailEvent(view.avail_idx);
            return;
        }

        const mrg_rxbuf = (features & Features.MRG_RXBUF) != 0;
        const guest_gso = self.rxGsoReady();
        var last_avail = self.rx_last_avail;
        var total_descs: u32 = 0;
        var frames_left = true;
        var notify_drain = false;
        var batch: [MAX_RX_BATCH]RxFrame = undefined;
        var desc_buf: [ring.Chain.MAX_CHAIN]ring.Desc = undefined;
        var batches: usize = 0;
        const max_batches = MAX_RX_QUEUED / MAX_RX_BATCH;

        while (frames_left and total_descs < qc.num and batches < max_batches) : (batches += 1) {
            const pending = view.validPending(last_avail) orelse break;
            if (pending == 0) {
                const prev_avail = view.avail_idx;
                view.setAvailEvent(prev_avail);
                if (!view.event_idx or view.refreshAvailIdx() == prev_avail) break;
                continue;
            }
            const desc_budget: usize = qc.num - total_descs;
            const batch_len = self.detachRxBatch(&batch, @min(pending, desc_budget));
            if (batch_len == 0) {
                frames_left = false;
                break;
            }
            const processed = self.deliverRxBatch(
                &view,
                batch[0..batch_len],
                &last_avail,
                &total_descs,
                mrg_rxbuf,
                guest_gso,
                &desc_buf,
            );
            if (self.finishRxBatch(batch[0..batch_len], processed, &frames_left)) {
                notify_drain = true;
            }
            if (processed < batch_len) break;
        }

        self.rx_last_avail = last_avail;
        // Never write avail_event behind view.avail_idx when frames remain queued,
        // otherwise guest EVENT_IDX refill kicks would be suppressed.
        view.setAvailEvent(if (frames_left) view.avail_idx else last_avail);
        const should_irq = view.commitUsed();

        if (should_irq) self.transport.signalUsedBuffer();
        if (notify_drain) {
            if (self.rx_drain_notify) |notify| notify.call();
        }
    }

    fn detachRxBatch(self: *Net, batch: []RxFrame, max_count: usize) usize {
        self.rx_mutex.lockUncancelable(global.io());
        defer self.rx_mutex.unlock(global.io());
        if (self.rx_count == 0) {
            self.rx_has_pending.store(false, .release);
            return 0;
        }
        const limit = @min(@min(self.rx_count, batch.len), max_count);
        var count: usize = 0;
        while (count < limit) : (count += 1) {
            const queued = self.rx_frames[self.rx_head];
            self.rx_head = (self.rx_head + 1) % self.rx_frames.len;
            self.rx_count -= 1;
            const storage = &self.rx_storage[queued.storage_index];
            assert(!storage.reserved);
            storage.reserved = true;
            self.rx_reserved_count += 1;
            batch[count] = queued;
        }
        if (self.rx_count == 0) self.rx_has_pending.store(false, .release);
        return count;
    }

    fn finishRxBatch(
        self: *Net,
        batch: []const RxFrame,
        processed: usize,
        frames_left: *bool,
    ) bool {
        self.rx_mutex.lockUncancelable(global.io());
        defer self.rx_mutex.unlock(global.io());
        const was_backpressured = self.rx_count + self.rx_reserved_count >= RX_BACKPRESSURE;
        for (batch[0..processed]) |queued| {
            const storage = &self.rx_storage[queued.storage_index];
            assert(storage.reserved);
            assert(self.rx_reserved_count > 0);
            storage.reserved = false;
            self.rx_reserved_count -= 1;
            self.pushFreeStorage(queued.storage_index);
        }
        var idx = batch.len;
        while (idx > processed) {
            idx -= 1;
            const queued = batch[idx];
            const storage = &self.rx_storage[queued.storage_index];
            assert(storage.reserved);
            assert(self.rx_reserved_count > 0);
            storage.reserved = false;
            self.rx_reserved_count -= 1;
            self.rx_head = (self.rx_head + self.rx_frames.len - 1) % self.rx_frames.len;
            self.rx_frames[self.rx_head] = queued;
            self.rx_count += 1;
        }
        frames_left.* = self.rx_count > 0;
        self.rx_has_pending.store(frames_left.*, .release);
        self.syncRxOccupancyLocked();
        return was_backpressured and self.rx_count + self.rx_reserved_count < RX_BACKPRESSURE;
    }

    fn deliverRxBatch(
        self: *Net,
        view: *ring.QueueView,
        batch: []const RxFrame,
        last_avail: *u16,
        total_descs: *u32,
        mrg_rxbuf: bool,
        guest_gso: bool,
        desc_buf: []ring.Desc,
    ) usize {
        var processed: usize = 0;
        var retries: u32 = 0;
        while (processed < batch.len and total_descs.* < view.num) {
            while (processed < batch.len and
                last_avail.* != view.avail_idx and
                total_descs.* < view.num)
            {
                const queued = batch[processed];
                const frame = self.rx_storage[queued.storage_index].bytes()[0..queued.len];
                if (queued.gso_tcpv4 and !guest_gso and parseIpv4TcpOffsets(frame) != null) {
                    switch (self.deliverRxSegmentedTcpV4(
                        view,
                        last_avail,
                        total_descs,
                        mrg_rxbuf,
                        frame,
                        desc_buf,
                    )) {
                        .finished => processed += 1,
                        .stalled => break,
                    }
                    continue;
                }
                const header = self.buildRxHeader(queued, frame);
                const result = if (mrg_rxbuf)
                    deliverMergedFrame(view, last_avail.*, header, frame, desc_buf)
                else
                    deliverSingleFrame(view, last_avail.*, header, frame, desc_buf);
                switch (result) {
                    .delivered => |consumed| {
                        last_avail.* +%= consumed;
                        total_descs.* += consumed;
                    },
                    .need_more_buffers => break,
                    .drop => {},
                }
                processed += 1;
            }
            if (processed >= batch.len or total_descs.* >= view.num) break;
            const prev_avail = view.avail_idx;
            view.setAvailEvent(prev_avail);
            if (!view.event_idx or retries >= view.num) break;
            retries += 1;
            if (view.refreshAvailIdx() == prev_avail) break;
            if (view.validPending(last_avail.*) == null) break;
        }
        return processed;
    }

    const RxSegmentResult = enum { finished, stalled };

    /// Fallback segmentation for a queued GSO_TCPV4 super-frame when the guest
    /// did not negotiate `GUEST_TSO4 | GUEST_CSUM | MRG_RXBUF`. Produces wire-
    /// sized `<= 1514B` TCP/IPv4 segments with valid RFC 1071 checksums so the
    /// guest never receives partial-checksum or oversized frames.
    noinline fn deliverRxSegmentedTcpV4(
        self: *Net,
        view: *ring.QueueView,
        last_avail: *u16,
        total_descs: *u32,
        mrg_rxbuf: bool,
        frame: []const u8,
        desc_buf: []ring.Desc,
    ) RxSegmentResult {
        const off = parseIpv4TcpOffsets(frame) orelse {
            self.rx_gso_offset = 0;
            return .finished;
        };
        const ip = frame[14..];
        const ihl: usize = @as(usize, ip[0] & 0x0F) * 4;
        const tcp_off: usize = off.tcp_start;
        const hdr_len: usize = off.hdr_len;
        const tcp_hdr_len = hdr_len - tcp_off;
        if (hdr_len >= 1514) {
            self.rx_gso_offset = 0;
            return .finished;
        }

        const ip_total = std.mem.readInt(u16, ip[2..4], .big);
        const l3_len: usize = if (ip_total >= ihl + tcp_hdr_len and ip_total <= frame.len - 14)
            ip_total
        else
            frame.len - 14;
        if (l3_len <= ihl + tcp_hdr_len) {
            self.rx_gso_offset = 0;
            return .finished;
        }
        const payload = frame[hdr_len .. 14 + l3_len];
        const mss: usize = @min(@as(usize, DEFAULT_GSO_MSS), 1514 - hdr_len);

        var offset: usize = self.rx_gso_offset;
        if (offset >= payload.len) {
            self.rx_gso_offset = 0;
            return .finished;
        }
        const base_ip_id = std.mem.readInt(u16, ip[4..6], .big);
        const base_seq = std.mem.readInt(u32, frame[tcp_off + 4 ..][0..4], .big);
        const base_flags = frame[tcp_off + 13];
        var seg_buf: [1514]u8 = undefined;
        @memcpy(seg_buf[0..hdr_len], frame[0..hdr_len]);
        var seg_idx: u16 = @truncate(offset / mss);

        while (offset < payload.len and last_avail.* != view.avail_idx and total_descs.* < view.num) {
            const chunk = @min(payload.len - offset, mss);
            const seg_len = buildTcpV4Segment(
                &seg_buf,
                14,
                ihl,
                tcp_hdr_len,
                base_ip_id +% seg_idx,
                base_seq +% @as(u32, @intCast(offset)),
                base_flags,
                seg_idx == 0,
                offset + chunk == payload.len,
                payload[offset..][0..chunk],
            );
            const seg = seg_buf[0..seg_len];
            const res = if (mrg_rxbuf)
                deliverMergedFrame(view, last_avail.*, .{}, seg, desc_buf)
            else
                deliverSingleFrame(view, last_avail.*, .{}, seg, desc_buf);
            switch (res) {
                .delivered => |consumed| {
                    last_avail.* +%= consumed;
                    total_descs.* += consumed;
                    offset += chunk;
                    seg_idx +%= 1;
                },
                .need_more_buffers => {
                    self.rx_gso_offset = @intCast(offset);
                    return .stalled;
                },
                .drop => {
                    self.rx_gso_offset = 0;
                    return .finished;
                },
            }
        }
        if (offset >= payload.len) {
            self.rx_gso_offset = 0;
            return .finished;
        }
        self.rx_gso_offset = @intCast(offset);
        return .stalled;
    }

    fn buildRxHeader(self: *const Net, queued: RxFrame, frame: []const u8) NetHeader {
        var header = NetHeader{};
        const features = self.transport.negotiatedFeatures();
        const guest_csum = (features & Features.GUEST_CSUM) != 0;
        // VirtIO 1.2 §5.1.3.1: GUEST_TSO4 requires GUEST_CSUM before emitting F_NEEDS_CSUM.
        if ((queued.gso_tcpv4 or frame.len > 1514) and self.rxGsoReady()) {
            if (parseIpv4TcpOffsets(frame)) |off| {
                header.flags = NetHeader.F_NEEDS_CSUM;
                header.gso_type = NetHeader.GSO_TCPV4;
                header.hdr_len = off.hdr_len;
                header.gso_size = DEFAULT_GSO_MSS;
                header.csum_start = off.tcp_start;
                header.csum_offset = 16;
                return header;
            }
        }
        if (queued.data_valid and guest_csum) {
            header.flags = NetHeader.F_DATA_VALID;
        }
        return header;
    }

    const TcpOffsets = struct {
        tcp_start: u16,
        hdr_len: u16,
    };

    fn parseIpv4TcpOffsets(frame: []const u8) ?TcpOffsets {
        if (frame.len < 54) return null;
        if (std.mem.readInt(u16, frame[12..14], .big) != 0x0800) return null;
        const ip = frame[14..];
        if ((ip[0] >> 4) != 4 or ip[9] != 6) return null;
        const ihl: usize = @as(usize, ip[0] & 0x0F) * 4;
        if (ihl < 20 or 14 + ihl + 20 > frame.len) return null;
        const tcp_off = 14 + ihl;
        const tcp_hdr_len: usize = @as(usize, frame[tcp_off + 12] >> 4) * 4;
        if (tcp_hdr_len < 20 or tcp_off + tcp_hdr_len > frame.len) return null;
        return .{
            .tcp_start = @intCast(tcp_off),
            .hdr_len = @intCast(tcp_off + tcp_hdr_len),
        };
    }

    /// O(1) size-class storage allocation: pooled 2 KiB slots live on
    /// `rx_free_head`; heap-grown oversized slots live on `rx_large_free_head`.
    fn takeRxStorage(self: *Net, frame_len: usize) ?u16 {
        assert(frame_len > 0);
        assert(frame_len <= MAX_FRAME);

        if (frame_len <= RX_BUFFER_SIZE) {
            if (self.rx_free_head != rx_index_none) {
                return self.popFreeHead(&self.rx_free_head);
            }
            if (self.rx_large_free_head != rx_index_none) {
                return self.popFreeHead(&self.rx_large_free_head);
            }
            return null;
        }

        // Oversized (>2 KiB) frame: O(1) reuse from large free list if available.
        var index: u16 = rx_index_none;
        if (self.rx_large_free_head != rx_index_none) {
            index = self.popFreeHead(&self.rx_large_free_head);
            if (self.rx_storage[index].capacity >= frame_len) return index;
        } else if (self.rx_free_head != rx_index_none) {
            index = self.popFreeHead(&self.rx_free_head);
        } else {
            return null;
        }

        const storage = &self.rx_storage[index];
        const capacity = rxStorageGrowth(storage.capacity, frame_len);
        const replacement = self.alloc.alloc(u8, capacity) catch {
            self.pushFreeStorage(index);
            return null;
        };
        if (storage.ptr != null and !self.isPooledStorage(index)) {
            self.alloc.free(storage.bytes());
        }
        storage.ptr = replacement.ptr;
        storage.capacity = @intCast(replacement.len);
        return index;
    }

    fn popFreeHead(self: *Net, head: *u16) u16 {
        const index = head.*;
        assert(index != rx_index_none);
        assert(index < self.rx_storage.len);
        head.* = self.rx_storage[index].next_free;
        self.rx_storage[index].next_free = rx_index_none;
        return index;
    }

    fn pushFreeStorage(self: *Net, index: u16) void {
        assert(index < self.rx_storage.len);
        assert(!self.rx_storage[index].reserved);
        assert(self.rx_storage[index].next_free == rx_index_none);
        const head = if (self.isPooledStorage(index))
            &self.rx_free_head
        else
            &self.rx_large_free_head;
        self.rx_storage[index].next_free = head.*;
        head.* = index;
    }

    fn rxStorageGrowth(capacity: u32, frame_len: usize) usize {
        assert(capacity >= RX_BUFFER_SIZE);
        assert(frame_len > capacity and frame_len <= MAX_FRAME);
        const current: usize = capacity;
        const growth = current + current / 2;
        const result = @min(MAX_FRAME, @max(frame_len, growth));
        assert(result >= frame_len);
        assert(result <= MAX_FRAME);
        return result;
    }

    fn isPooledStorage(self: *const Net, index: u16) bool {
        assert(index < self.rx_storage.len);
        assert(self.rx_storage[index].ptr != null);
        return self.rx_storage[index].ptr.? == self.rx_buffer_pool[index][0..].ptr;
    }

    fn releaseRxFrame(self: *Net) void {
        assert(self.rx_count > 0);
        const storage_index = self.rx_frames[self.rx_head].storage_index;
        self.pushFreeStorage(storage_index);
        self.rx_head = (self.rx_head + 1) % self.rx_frames.len;
        self.rx_count -= 1;
        if (self.rx_count == 0) self.rx_has_pending.store(false, .release);
        self.syncRxOccupancyLocked();
    }

    fn releaseQueuedFrames(self: *Net) void {
        assert(self.rx_count <= self.rx_frames.len);
        while (self.rx_count > 0) self.releaseRxFrame();
        self.rx_head = 0;
        self.rx_gso_offset = 0;
    }

    pub fn queuedFrame(self: *const Net, frame_index: usize) []const u8 {
        assert(frame_index < self.rx_frames.len);
        const frame = self.rx_frames[frame_index];
        const storage = self.rx_storage[frame.storage_index].bytes();
        assert(frame.len > 0);
        assert(frame.len <= storage.len);
        return storage[0..frame.len];
    }

    /// Scatter header + frame into one writable RX chain; returns bytes
    /// written or null when the chain is unusable.
    fn deliverFrame(chain: *const ring.Chain, frame: []const u8, memory: GuestMemory) ?u32 {
        return deliverFrameDescs(chain.slice(), .{}, frame, memory);
    }

    /// Deliver one non-`MRG_RXBUF` RX frame into the next available descriptor
    /// chain. Distinguishes a transient empty ring (`.need_more_buffers`) from
    /// an available descriptor chain that cannot hold the frame (`.drop`) so an
    /// oversized frame cannot head-of-line deadlock the RX queue.
    fn deliverSingleFrame(
        view: *ring.QueueView,
        last_avail: u16,
        header: NetHeader,
        frame: []const u8,
        desc_buf: []ring.Desc,
    ) MergeResult {
        if (last_avail == view.avail_idx) return .need_more_buffers;
        const head = view.availHead(last_avail) orelse return .need_more_buffers;
        const count = view.collectChain(head, desc_buf);
        if (count == 0) return .drop;
        const written = deliverFrameDescs(desc_buf[0..count], header, frame, view.memory) orelse
            return .drop;
        view.pushUsed(head, written);
        return .{ .delivered = 1 };
    }

    fn deliverFrameDescs(
        descs: []const ring.Desc,
        header: NetHeader,
        frame: []const u8,
        memory: GuestMemory,
    ) ?u32 {
        const header_bytes = std.mem.asBytes(&header);
        const total = header_bytes.len + frame.len;
        var slices: [ring.Chain.MAX_CHAIN][]u8 = undefined;
        var slice_count: usize = 0;
        var writable: usize = 0;
        for (descs) |desc| {
            if (!desc.isWrite()) continue;
            const mem = memory.get(desc.addr, desc.len) orelse return null;
            if (slice_count >= slices.len) return null;
            slices[slice_count] = mem;
            slice_count += 1;
            writable += mem.len;
            if (writable >= total) break;
        }
        if (writable < total) return null;

        var written: u32 = 0;
        var src_stage: usize = 0;
        for (slices[0..slice_count]) |mem| {
            var dst = mem;
            while (dst.len > 0 and src_stage < total) {
                if (src_stage < header_bytes.len) {
                    const n = @min(dst.len, header_bytes.len - src_stage);
                    @memcpy(dst[0..n], header_bytes[src_stage..][0..n]);
                    dst = dst[n..];
                    src_stage += n;
                    written += @intCast(n);
                } else {
                    const off = src_stage - header_bytes.len;
                    const n = @min(dst.len, frame.len - off);
                    @memcpy(dst[0..n], frame[off..][0..n]);
                    dst = dst[n..];
                    src_stage += n;
                    written += @intCast(n);
                }
            }
            if (src_stage >= total) break;
        }

        if (src_stage < total) return null;
        return written;
    }

    const MergeResult = union(enum) {
        delivered: u16,
        need_more_buffers,
        drop,
    };

    /// Scatter header + frame across 1..MAX_MERGED_BUFFERS consecutive RX
    /// avail-ring chains (VIRTIO_NET_F_MRG_RXBUF), patching header.num_buffers
    /// and pushing each used entry atomically only if the full frame fits.
    fn deliverMergedFrame(
        view: *ring.QueueView,
        start_avail: u16,
        header: NetHeader,
        frame: []const u8,
        desc_buf: []ring.Desc,
    ) MergeResult {
        const header_bytes = std.mem.asBytes(&header);
        const total = header_bytes.len + frame.len;
        const max_merge: usize = @min(@as(usize, view.num), MAX_MERGED_BUFFERS);
        const avail_count: usize = view.avail_idx -% start_avail;
        const avail_budget: usize = @min(avail_count, max_merge);
        if (avail_budget == 0) return .need_more_buffers;

        const UsedRecord = struct { head: u16, written: u32 };
        var records: [MAX_MERGED_BUFFERS]UsedRecord = undefined;
        var used_count: u16 = 0;
        var src_stage: usize = 0;
        var num_buf_lo: ?*u8 = null;
        var num_buf_hi: ?*u8 = null;

        while (src_stage < total and used_count < avail_budget) {
            const head = view.availHead(start_avail +% used_count) orelse return .need_more_buffers;
            const count = view.collectChain(head, desc_buf);
            var buf_written: u32 = 0;
            for (desc_buf[0..count]) |desc| {
                if (!desc.isWrite()) continue;
                const mem = view.memory.get(desc.addr, desc.len) orelse return .need_more_buffers;
                var dst = mem;
                while (dst.len > 0 and src_stage < total) {
                    if (src_stage < header_bytes.len) {
                        const n = @min(dst.len, header_bytes.len - src_stage);
                        for (0..n) |k| {
                            const h_off = src_stage + k;
                            dst[k] = header_bytes[h_off];
                            if (h_off == @offsetOf(NetHeader, "num_buffers")) num_buf_lo = &dst[k];
                            if (h_off == @offsetOf(NetHeader, "num_buffers") + 1) num_buf_hi = &dst[k];
                        }
                        dst = dst[n..];
                        src_stage += n;
                        buf_written += @intCast(n);
                    } else {
                        const off = src_stage - header_bytes.len;
                        const n = @min(dst.len, frame.len - off);
                        @memcpy(dst[0..n], frame[off..][0..n]);
                        dst = dst[n..];
                        src_stage += n;
                        buf_written += @intCast(n);
                    }
                }
                if (src_stage >= total) break;
            }
            if (buf_written == 0) return .need_more_buffers;
            records[used_count] = .{ .head = head, .written = buf_written };
            used_count += 1;
        }

        if (src_stage < total) {
            return if (used_count >= max_merge) .drop else .need_more_buffers;
        }
        if (num_buf_lo) |lo| lo.* = @truncate(used_count);
        if (num_buf_hi) |hi| hi.* = @truncate(used_count >> 8);
        for (records[0..used_count]) |rec| view.pushUsed(rec.head, rec.written);
        return .{ .delivered = used_count };
    }

    pub fn mmioSize() usize {
        return mmio.REGION_SIZE;
    }
};

const testing = std.testing;

test "Net init" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();

    try testing.expectEqual(@as(u32, 1), net.read(@backingInt(mmio.Reg.device_id)));
    // MAC low bytes in config
    const mac0 = net.read(@backingInt(mmio.Reg.config));
    try testing.expectEqual(@as(u32, 0x00005452), mac0 & 0x00FFFFFF);
}

test "NetHeader size" {
    try testing.expectEqual(@as(usize, 12), @sizeOf(NetHeader));
}

test "Net reset clears queue cursors" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();
    net.rx_last_avail = 17;
    net.tx_last_avail = 23;

    net.reset();

    try testing.expectEqual(@as(u16, 0), net.rx_last_avail);
    try testing.expectEqual(@as(u16, 0), net.tx_last_avail);
}

test "Net queues and drops rx frames at capacity" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    net.alloc = counted.allocator();
    var i: usize = 0;
    while (i < Net.MAX_RX_QUEUED + 10) : (i += 1) {
        net.queueRxFrame(&[_]u8{ 1, 2, 3, 4 });
    }
    net.alloc = testing.allocator;
    try testing.expectEqual(@as(usize, 0), counted.allocations);
    try testing.expectEqual(@as(usize, 0), counted.allocated_bytes);
    try testing.expectEqual(Net.MAX_RX_QUEUED, net.rx_count);
    try testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3, 4 }, net.queuedFrame(net.rx_head));
}

test "Net recycles normal RX buffers" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();

    var frame: [1514]u8 = @splat(0xA5);
    net.queueRxFrame(&frame);
    const storage_index = net.rx_frames[net.rx_head].storage_index;
    const storage = net.rx_storage[storage_index].ptr;
    net.releaseQueuedFrames();
    net.queueRxFrame(&frame);
    const recycled_index = net.rx_frames[net.rx_head].storage_index;
    try testing.expectEqual(storage, net.rx_storage[recycled_index].ptr);
}

test "Net queues directly-filled RX reservation without copying" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();

    const reservation = net.reserveRxFrame(42).?;
    @memset(reservation.bytes, 0xA5);
    const producer_ptr = reservation.bytes.ptr;
    net.commitRxFrame(reservation);

    const queued = net.queuedFrame(net.rx_head);
    try testing.expectEqual(producer_ptr, queued.ptr);
    try testing.expectEqual(@as(usize, 42), queued.len);
    try testing.expect(std.mem.allEqual(u8, queued, 0xA5));
    try testing.expectEqual(@as(usize, 0), net.rx_reserved_count);
}

test "Net RX reservations participate in backpressure" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();

    var reservations: [Net.RX_BACKPRESSURE]RxReservation = undefined;
    for (&reservations, 0..) |*reservation, index| {
        reservation.* = net.reserveRxFrame(1).?;
        reservation.bytes[0] = @truncate(index);
        if (index + 1 < reservations.len) try testing.expect(net.rxReady());
    }
    try testing.expect(!net.rxReady());
    try testing.expectEqual(Net.RX_BACKPRESSURE, net.rx_reserved_count);

    for (reservations) |reservation| net.commitRxFrame(reservation);
    try testing.expectEqual(@as(usize, 0), net.rx_reserved_count);
    try testing.expectEqual(Net.RX_BACKPRESSURE, net.rx_count);
}

test "Net allocates oversized RX buffers outside the fixed slab" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    net.alloc = counted.allocator();
    var frame: [Net.RX_BUFFER_SIZE + 1]u8 = @splat(0x5A);
    net.queueRxFrame(&frame);

    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(@as(usize, 3072), counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 1), net.rx_count);
    try testing.expectEqualSlices(u8, &frame, net.queuedFrame(net.rx_head));
}

test "Net oversized RX growth allocation profile" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();

    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    net.alloc = counted.allocator();
    var frame: [Net.RX_BUFFER_SIZE + 64]u8 = @splat(0xA5);
    for (1..65) |extra| {
        net.queueRxFrame(frame[0 .. Net.RX_BUFFER_SIZE + extra]);
        net.releaseQueuedFrames();
    }

    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(@as(usize, 3072), counted.allocated_bytes);
    try testing.expectEqual(@as(usize, 0), net.rx_count);
}

var test_tx_memory: [1514]u8 = @splat(0xA5);
var test_tx_frame: ?[]const u8 = null;
var test_tx_split_header: [@sizeOf(NetHeader)]u8 = @splat(0);
var test_tx_split_payload: [1500]u8 = @splat(0x5A);
var test_tx_split_ptr: usize = 0;
var test_tx_split_matches: bool = false;

fn testTxGetMem(addr: u64, len: usize) ?[]u8 {
    if (addr != 0x1000 or len > test_tx_memory.len) return null;
    return test_tx_memory[0..len];
}

fn testTxCallback(frame: []const u8, _: ?*anyopaque) void {
    test_tx_frame = frame;
}

fn testTxSplitGetMem(addr: u64, len: usize) ?[]u8 {
    if (addr == 0x1000 and len <= test_tx_split_header.len) {
        return test_tx_split_header[0..len];
    }
    if (addr == 0x2000 and len <= test_tx_split_payload.len) {
        return test_tx_split_payload[0..len];
    }
    return null;
}

fn testTxSplitCallback(frame: []const u8, _: ?*anyopaque) void {
    test_tx_split_ptr = @intFromPtr(frame.ptr);
    test_tx_split_matches = std.mem.eql(u8, frame, &test_tx_split_payload);
}

test "Net sends a contiguous TX payload without copying" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();
    net.setTxCallback(Tx.initRaw(testTxCallback, null));

    var chain: ring.Chain = .{};
    chain.descs[0] = .{ .addr = 0x1000, .len = test_tx_memory.len, .flags = 0, .next = 0 };
    chain.count = 1;

    test_tx_frame = null;
    net.transmitChain(&chain, GuestMemory.bindGlobal(testTxGetMem));
    const frame = test_tx_frame.?;
    try testing.expectEqual(test_tx_memory.len - @sizeOf(NetHeader), frame.len);
    try testing.expectEqual(
        @intFromPtr(&test_tx_memory) + @sizeOf(NetHeader),
        @intFromPtr(frame.ptr),
    );
}

test "Net borrows a split-header TX payload without copying" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();
    net.setTxCallback(Tx.initRaw(testTxSplitCallback, null));

    var chain: ring.Chain = .{};
    chain.descs[0] = .{ .addr = 0x1000, .len = test_tx_split_header.len, .flags = 0, .next = 1 };
    chain.descs[1] = .{ .addr = 0x2000, .len = test_tx_split_payload.len, .flags = 0, .next = 0 };
    chain.count = 2;

    test_tx_split_ptr = 0;
    test_tx_split_matches = false;
    net.transmitChain(&chain, GuestMemory.bindGlobal(testTxSplitGetMem));
    try testing.expect(test_tx_split_matches);
    try testing.expectEqual(@intFromPtr(&test_tx_split_payload), test_tx_split_ptr);
}

test "Net advertises checksum, TSO4, MRG_RXBUF, and ring offload features" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();

    const f = net.transport.device_features;
    try testing.expect((f & Features.CSUM) != 0);
    try testing.expect((f & Features.GUEST_CSUM) != 0);
    try testing.expect((f & Features.GUEST_TSO4) != 0);
    try testing.expect((f & Features.HOST_TSO4) != 0);
    try testing.expect((f & Features.MRG_RXBUF) != 0);
    try testing.expect((f & ring.Features.EVENT_IDX) != 0);
    try testing.expect((f & ring.Features.INDIRECT_DESC) != 0);

    net.setOffloadsEnabled(false);
    try testing.expect((net.transport.device_features & Features.OFFLOADS) == 0);
    net.setOffloadsEnabled(true);
    try testing.expect((net.transport.device_features & Features.OFFLOADS) == Features.OFFLOADS);
}

test "Net validateTxHeader rejects malformed guest offload headers" {
    var tcp_frame: [128]u8 = @splat(0);
    std.mem.writeInt(u16, tcp_frame[12..14], 0x0800, .big);
    tcp_frame[14] = 0x45; // IPv4, ihl=20
    tcp_frame[23] = 6; // TCP
    tcp_frame[46] = 5 << 4;

    // Valid GSO_TCPV4 + F_NEEDS_CSUM.
    const valid = NetHeader{
        .flags = NetHeader.F_NEEDS_CSUM,
        .gso_type = NetHeader.GSO_TCPV4,
        .hdr_len = 54,
        .gso_size = 1460,
        .csum_start = 34,
        .csum_offset = 16,
    };
    try testing.expect(Net.validateTxHeader(valid, &tcp_frame, true, true));

    // Unnegotiated offload flags must be rejected.
    try testing.expect(!Net.validateTxHeader(valid, &tcp_frame, false, true));
    try testing.expect(!Net.validateTxHeader(valid, &tcp_frame, true, false));

    // Unsupported GSO type (UDP/TCPv6).
    var bad = valid;
    bad.gso_type = 4;
    try testing.expect(!Net.validateTxHeader(bad, &tcp_frame, true, true));

    // Zero gso_size or short/out-of-bounds hdr_len.
    bad = valid;
    bad.gso_size = 0;
    try testing.expect(!Net.validateTxHeader(bad, &tcp_frame, true, true));
    bad = valid;
    bad.hdr_len = 40;
    try testing.expect(!Net.validateTxHeader(bad, &tcp_frame, true, true));
    bad = valid;
    bad.hdr_len = 200;
    try testing.expect(!Net.validateTxHeader(bad, &tcp_frame, true, true));

    // Checksum range out of bounds / u16 wrap.
    bad = valid;
    bad.csum_start = 127;
    bad.csum_offset = 0;
    try testing.expect(!Net.validateTxHeader(bad, &tcp_frame, true, true));
    bad = valid;
    bad.csum_start = 0xFFFF;
    bad.csum_offset = 0xFFFF;
    try testing.expect(!Net.validateTxHeader(bad, &tcp_frame, true, true));

    // Non-TCP protocol rejected for GSO_TCPV4.
    tcp_frame[23] = 17; // UDP
    try testing.expect(!Net.validateTxHeader(valid, &tcp_frame, true, true));
}

test "Net completes TX F_NEEDS_CSUM without mutating guest memory" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();
    net.transport.driver_features = Features.CSUM | Features.HOST_TSO4;

    const Capture = struct {
        buf: [256]u8 = @splat(0),
        len: usize = 0,
        fn onTx(frame: []const u8, ud: ?*anyopaque) void {
            const cap: *@This() = @ptrCast(@alignCast(ud.?));
            @memcpy(cap.buf[0..frame.len], frame);
            cap.len = frame.len;
        }
    };
    var cap = Capture{};
    net.setTxCallback(Tx.initRaw(Capture.onTx, &cap));

    // Build guest TX buffer: NetHeader (12B) + Eth (14B) + IPv4 (20B) + TCP (20B) + 8B payload.
    const Mem = struct {
        buf: [12 + 62]u8 = @splat(0),
        fn get(self: *@This(), addr: u64, len: usize) ?[]u8 {
            if (addr != 0x1000 or len > self.buf.len) return null;
            return self.buf[0..len];
        }
    };
    var mem = Mem{};
    const hdr = NetHeader{
        .flags = NetHeader.F_NEEDS_CSUM,
        .gso_type = NetHeader.GSO_NONE,
        .csum_start = 34,
        .csum_offset = 16,
    };
    @memcpy(mem.buf[0..12], std.mem.asBytes(&hdr));
    const frame = mem.buf[12..];
    std.mem.writeInt(u16, frame[12..14], 0x0800, .big);
    frame[14] = 0x45;
    std.mem.writeInt(u16, frame[16..18], 48, .big);
    frame[23] = 6;
    @memcpy(frame[26..30], &[_]u8{ 10, 0, 2, 15 });
    @memcpy(frame[30..34], &[_]u8{ 93, 184, 216, 34 });
    std.mem.writeInt(u16, frame[34..36], 12345, .big);
    std.mem.writeInt(u16, frame[36..38], 80, .big);
    frame[46] = 5 << 4;
    frame[47] = 0x18;
    @memcpy(frame[54..62], "testdata");

    // Partial pseudo-header checksum (un-inverted, includes TCP length = 28).
    var pseudo: u32 = 0x0a00 + 0x020f + 0x5db8 + 0xd822 + 6 + 28;
    while (pseudo >> 16 != 0) pseudo = (pseudo & 0xFFFF) + (pseudo >> 16);
    const partial_csum: u16 = @truncate(pseudo);
    std.mem.writeInt(u16, frame[50..52], partial_csum, .big);

    var chain: ring.Chain = .{};
    chain.descs[0] = .{ .addr = 0x1000, .len = mem.buf.len, .flags = 0, .next = 0 };
    chain.count = 1;
    net.transmitChain(&chain, GuestMemory.bind(Mem, &mem, Mem.get));

    // Guest memory must remain untouched (partial checksum preserved).
    try testing.expectEqual(partial_csum, std.mem.readInt(u16, mem.buf[12 + 50 ..][0..2], .big));
    // Delivered frame must verify to 0 under RFC 1071 TCP checksum.
    try testing.expectEqual(@as(usize, 62), cap.len);
    var verify: u32 = pseudo;
    var i: usize = 34;
    while (i + 1 < cap.len) : (i += 2) {
        verify += (@as(u32, cap.buf[i]) << 8) | cap.buf[i + 1];
    }
    while (verify >> 16 != 0) verify = (verify & 0xFFFF) + (verify >> 16);
    try testing.expectEqual(@as(u16, 0xFFFF), @as(u16, @truncate(verify)));
}

test "Net RX MRG_RXBUF merges oversized GSO frame, respects NO_INTERRUPT, and preserves FIFO" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();

    // Allocate a flat fake guest RAM containing desc table, avail ring, used ring, and 8 RX buffers.
    const ram = try testing.allocator.alloc(u8, 64 * 1024);
    defer testing.allocator.free(ram);
    @memset(ram, 0);

    net.setGuestMemory(GuestMemory.bindSlice(0, ram));

    const qnum: u16 = 8;
    const desc_addr: u64 = 0x0000;
    const avail_addr: u64 = 0x1000;
    const used_addr: u64 = 0x2000;
    const buf_base: u64 = 0x4000;
    const buf_size: u32 = 1024;

    net.transport.driver_features = Features.MRG_RXBUF | Features.GUEST_TSO4 | Features.GUEST_CSUM;
    net.transport.queues[0] = .{
        .num = qnum,
        .ready = true,
        .desc_addr = desc_addr,
        .driver_addr = avail_addr,
        .device_addr = used_addr,
    };

    // Populate 4 writable 1024-byte RX buffers and set AVAIL_F_NO_INTERRUPT.
    for (0..4) |idx| {
        const d_off = @as(usize, @intCast(desc_addr)) + idx * 16;
        std.mem.writeInt(u64, ram[d_off..][0..8], buf_base + idx * buf_size, .little);
        std.mem.writeInt(u32, ram[d_off + 8 ..][0..4], buf_size, .little);
        std.mem.writeInt(u16, ram[d_off + 12 ..][0..2], ring.Desc.F_WRITE, .little);
        std.mem.writeInt(u16, ram[avail_addr + 4 + idx * 2 ..][0..2], @intCast(idx), .little);
    }
    std.mem.writeInt(u16, ram[avail_addr..][0..2], ring.AVAIL_F_NO_INTERRUPT, .little);
    std.mem.writeInt(u16, ram[avail_addr + 2 ..][0..2], 4, .little);

    // Queue a 2500-byte IPv4/TCP GSO frame (needs 3 x 1024B buffers: 12+2500 = 2512 bytes)
    // followed by a 60-byte second frame (needs 1 buffer) and a 60-byte third frame (won't fit).
    var gso_frame: [2500]u8 = @splat(0x33);
    std.mem.writeInt(u16, gso_frame[12..14], 0x0800, .big);
    gso_frame[14] = 0x45;
    gso_frame[23] = 6;
    gso_frame[46] = 5 << 4;
    var small1: [60]u8 = @splat(0x11);
    var small2: [60]u8 = @splat(0x22);

    net.queueRxFrame(&gso_frame);
    net.queueRxFrame(&small1);
    net.queueRxFrame(&small2);

    net.processRx();

    // First 2 frames consumed all 4 buffers; 3rd frame must remain queued in FIFO order.
    try testing.expectEqual(@as(u16, 4), net.rx_last_avail);
    try testing.expectEqual(@as(u16, 4), std.mem.readInt(u16, ram[used_addr + 2 ..][0..2], .little));
    try testing.expectEqual(@as(usize, 1), net.rx_count);
    try testing.expectEqual(@as(usize, 0), net.rx_reserved_count);
    try testing.expectEqual(@as(u8, 0x22), net.queuedFrame(net.rx_head)[0]);
    // AVAIL_F_NO_INTERRUPT must have suppressed the device IRQ.
    try testing.expect(!net.transport.interrupt_status.used_buffer);

    // Verify patched MRG_RXBUF + GSO_TCPV4 header in buffer 0.
    const rx_hdr = std.mem.bytesToValue(NetHeader, ram[buf_base..][0..12]);
    try testing.expectEqual(@as(u16, 3), rx_hdr.num_buffers);
    try testing.expectEqual(NetHeader.F_NEEDS_CSUM, rx_hdr.flags);
    try testing.expectEqual(NetHeader.GSO_TCPV4, rx_hdr.gso_type);
    try testing.expectEqual(@as(u16, 54), rx_hdr.hdr_len);
    try testing.expectEqual(Net.DEFAULT_GSO_MSS, rx_hdr.gso_size);
    try testing.expectEqual(@as(u16, 34), rx_hdr.csum_start);
    try testing.expectEqual(@as(u16, 16), rx_hdr.csum_offset);

    // Verify buffer 3 received small1 with num_buffers == 1.
    const small_hdr = std.mem.bytesToValue(NetHeader, ram[buf_base + 3 * buf_size ..][0..12]);
    try testing.expectEqual(@as(u16, 1), small_hdr.num_buffers);
    try testing.expectEqualSlices(u8, &small1, ram[buf_base + 3 * buf_size + 12 ..][0..60]);
}

test "Net batch reserve/commit/cancel works with zero allocations" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();

    var counted = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    net.alloc = counted.allocator();

    var reservations: [8]RxReservation = undefined;
    const got = net.reserveRxBatch(1519, &reservations);
    try testing.expectEqual(@as(usize, 8), got);
    try testing.expectEqual(@as(usize, 8), net.rx_reserved_count);

    for (reservations[0..5], 0..) |*r, i| {
        r.bytes[0] = @intCast(i + 1);
        r.bytes = r.bytes[0..64];
    }
    try testing.expect(net.commitRxBatch(reservations[0..5]));
    net.cancelRxBatch(reservations[5..8]);

    try testing.expectEqual(@as(usize, 5), net.rx_count);
    try testing.expectEqual(@as(usize, 0), net.rx_reserved_count);
    for (0..5) |i| {
        try testing.expectEqual(@as(u8, @intCast(i + 1)), net.queuedFrame(i)[0]);
    }
    try testing.expectEqual(@as(usize, 0), counted.allocations);
}

test "Net processTx exits cleanly on malformed availHead >= qc.num with and without EVENT_IDX" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();

    const ram = try testing.allocator.alloc(u8, 16 * 1024);
    defer testing.allocator.free(ram);
    @memset(ram, 0);
    net.setGuestMemory(GuestMemory.bindSlice(0, ram));

    const qnum: u16 = 8;
    const desc_addr: u64 = 0x0000;
    const avail_addr: u64 = 0x1000;
    const used_addr: u64 = 0x2000;
    net.transport.queues[1] = .{
        .num = qnum,
        .ready = true,
        .desc_addr = desc_addr,
        .driver_addr = avail_addr,
        .device_addr = used_addr,
    };

    // Write malformed out-of-range descriptor head 0xFFFF at avail.ring[0].
    std.mem.writeInt(u16, ram[avail_addr + 2 ..][0..2], 1, .little);
    std.mem.writeInt(u16, ram[avail_addr + 4 ..][0..2], 0xFFFF, .little);

    // Without EVENT_IDX: must not hang, must not advance tx_last_avail or publish used.
    net.transport.driver_features = 0;
    net.processTx();
    try testing.expectEqual(@as(u16, 0), net.tx_last_avail);
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, ram[used_addr + 2 ..][0..2], .little));

    // With EVENT_IDX: must not hang and must still leave tx_last_avail at 0.
    net.transport.driver_features = ring.Features.EVENT_IDX;
    net.processTx();
    try testing.expectEqual(@as(u16, 0), net.tx_last_avail);
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, ram[used_addr + 2 ..][0..2], .little));
}

test "Net masks driver_features against device_features and gates GUEST_TSO4 on GUEST_CSUM" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();

    var gso_frame: [2500]u8 = @splat(0x33);
    std.mem.writeInt(u16, gso_frame[12..14], 0x0800, .big);
    gso_frame[14] = 0x45;
    gso_frame[23] = 6;
    gso_frame[46] = 5 << 4;

    const queued = RxFrame{ .storage_index = 0, .len = gso_frame.len, .gso_tcpv4 = true };

    // GUEST_TSO4 without GUEST_CSUM must not emit GSO_TCPV4 / F_NEEDS_CSUM.
    net.transport.driver_features = Features.GUEST_TSO4;
    const no_csum_hdr = net.buildRxHeader(queued, &gso_frame);
    try testing.expectEqual(@as(u8, 0), no_csum_hdr.flags);
    try testing.expectEqual(NetHeader.GSO_NONE, no_csum_hdr.gso_type);

    // Disabling device offloads must mask out guest-claimed features.
    net.setOffloadsEnabled(false);
    net.transport.driver_features = Features.OFFLOADS;
    const masked_hdr = net.buildRxHeader(queued, &gso_frame);
    try testing.expectEqual(@as(u8, 0), masked_hdr.flags);
    try testing.expectEqual(NetHeader.GSO_NONE, masked_hdr.gso_type);
}

test "Net normalizes IPv6 UDP zero checksum to 0xFFFF on TX F_NEEDS_CSUM" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();
    net.transport.driver_features = Features.CSUM;

    const Capture = struct {
        buf: [128]u8 = @splat(0),
        len: usize = 0,
        fn onTx(frame: []const u8, ud: ?*anyopaque) void {
            const cap: *@This() = @ptrCast(@alignCast(ud.?));
            @memcpy(cap.buf[0..frame.len], frame);
            cap.len = frame.len;
        }
    };
    var cap = Capture{};
    net.setTxCallback(Tx.initRaw(Capture.onTx, &cap));

    // Eth (14B) + IPv6 (40B, next_hdr=17 UDP) + UDP (8B) = 62 bytes.
    var frame: [62]u8 = @splat(0);
    std.mem.writeInt(u16, frame[12..14], 0x86DD, .big);
    frame[14] = 0x60; // IPv6
    frame[20] = 17; // Next Header = UDP
    // Choose UDP header words whose 1's-complement sum with partial csum equals 0xFFFF (~sum == 0).
    std.mem.writeInt(u16, frame[54..56], 0x1234, .big); // src port
    std.mem.writeInt(u16, frame[56..58], 0x0000, .big); // dst port
    std.mem.writeInt(u16, frame[58..60], 0x0008, .big); // length = 8
    // 0x1234 + 0x0008 + 0xEDC3 == 0xFFFF -> ~0xFFFF == 0x0000 -> must become 0xFFFF!
    std.mem.writeInt(u16, frame[60..62], 0xEDC3, .big);

    const hdr = NetHeader{
        .flags = NetHeader.F_NEEDS_CSUM,
        .gso_type = NetHeader.GSO_NONE,
        .csum_start = 54,
        .csum_offset = 6,
    };
    net.dispatchTxFrame(hdr, &frame);
    try testing.expectEqual(@as(usize, 62), cap.len);
    try testing.expectEqual(@as(u16, 0xFFFF), std.mem.readInt(u16, cap.buf[60..62], .big));
}

test "Net RX EVENT_IDX sets avail_event to avail_idx on short-ring MRG_RXBUF stall" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();

    const ram = try testing.allocator.alloc(u8, 64 * 1024);
    defer testing.allocator.free(ram);
    @memset(ram, 0);
    net.setGuestMemory(GuestMemory.bindSlice(0, ram));

    const qnum: u16 = 8;
    const desc_addr: u64 = 0x0000;
    const avail_addr: u64 = 0x1000;
    const used_addr: u64 = 0x2000;
    const buf_base: u64 = 0x4000;
    const buf_size: u32 = 1024;

    net.transport.driver_features = Features.MRG_RXBUF | Features.GUEST_TSO4 |
        Features.GUEST_CSUM | ring.Features.EVENT_IDX;
    net.transport.queues[0] = .{
        .num = qnum,
        .ready = true,
        .desc_addr = desc_addr,
        .driver_addr = avail_addr,
        .device_addr = used_addr,
    };

    // Post only 2 x 1024B buffers; a 2500B GSO frame needs 3 buffers.
    for (0..2) |idx| {
        const d_off = @as(usize, @intCast(desc_addr)) + idx * 16;
        std.mem.writeInt(u64, ram[d_off..][0..8], buf_base + idx * buf_size, .little);
        std.mem.writeInt(u32, ram[d_off + 8 ..][0..4], buf_size, .little);
        std.mem.writeInt(u16, ram[d_off + 12 ..][0..2], ring.Desc.F_WRITE, .little);
        std.mem.writeInt(u16, ram[avail_addr + 4 + idx * 2 ..][0..2], @intCast(idx), .little);
    }
    std.mem.writeInt(u16, ram[avail_addr + 2 ..][0..2], 2, .little);

    var gso_frame: [2500]u8 = @splat(0x44);
    std.mem.writeInt(u16, gso_frame[12..14], 0x0800, .big);
    gso_frame[14] = 0x45;
    gso_frame[23] = 6;
    gso_frame[46] = 5 << 4;
    net.queueRxFrame(&gso_frame);

    net.processRx();

    // Frame must stay queued and avail_event must be 2 (avail_idx), so posting buffer #2 kicks.
    try testing.expectEqual(@as(u16, 0), net.rx_last_avail);
    try testing.expectEqual(@as(usize, 1), net.rx_count);
    const avail_event_off = @as(usize, @intCast(used_addr)) + 4 + @as(usize, qnum) * 8;
    const avail_event = std.mem.readInt(u16, ram[avail_event_off..][0..2], .little);
    try testing.expectEqual(@as(u16, 2), avail_event);
    try testing.expect(ring.needEvent(avail_event, 3, 2));

    // Guest posts buffer #2 (avail_idx: 2 -> 3) and kicks: frame must now deliver across 3 buffers.
    const d2_off = @as(usize, @intCast(desc_addr)) + 2 * 16;
    std.mem.writeInt(u64, ram[d2_off..][0..8], buf_base + 2 * buf_size, .little);
    std.mem.writeInt(u32, ram[d2_off + 8 ..][0..4], buf_size, .little);
    std.mem.writeInt(u16, ram[d2_off + 12 ..][0..2], ring.Desc.F_WRITE, .little);
    std.mem.writeInt(u16, ram[avail_addr + 4 + 2 * 2 ..][0..2], 2, .little);
    std.mem.writeInt(u16, ram[avail_addr + 2 ..][0..2], 3, .little);

    net.processRx();
    try testing.expectEqual(@as(u16, 3), net.rx_last_avail);
    try testing.expectEqual(@as(usize, 0), net.rx_count);
    const rx_hdr = std.mem.bytesToValue(NetHeader, ram[buf_base..][0..12]);
    try testing.expectEqual(@as(u16, 3), rx_hdr.num_buffers);
}

test "Net processRx fires rx_drain_notify when occupancy crosses RX_BACKPRESSURE during Step 2" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();

    const ram = try testing.allocator.alloc(u8, 64 * 1024);
    defer testing.allocator.free(ram);
    @memset(ram, 0);

    const qnum: u16 = 32;
    const desc_addr: u64 = 0x0000;
    const avail_addr: u64 = 0x1000;
    const used_addr: u64 = 0x2000;
    const buf_base: u64 = 0x4000;
    const buf_size: u32 = 256;

    const Notify = struct {
        count: usize = 0,
        fn onDrain(ud: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.count += 1;
        }
    };
    var notify = Notify{};
    net.setRxDrainNotify(callback_binding.Binding0(void).initRaw(Notify.onDrain, &notify));

    // Custom GuestMemory injects extra frames during unlocked Step 2 (on first buffer write)
    // to deterministically cross RX_BACKPRESSURE after Step 1 detached the batch.
    const RaceMem = struct {
        ram: []u8,
        net: *Net,
        buf_base: u64,
        injected: bool = false,

        fn get(self: *@This(), addr: u64, len: usize) ?[]u8 {
            if (!self.injected and addr >= self.buf_base) {
                self.injected = true;
                var extra: [60]u8 = @splat(0xEE);
                for (0..8) |_| self.net.queueRxFrame(&extra);
            }
            if (addr + len > self.ram.len) return null;
            return self.ram[@intCast(addr)..][0..len];
        }
    };
    var race_mem = RaceMem{ .ram = ram, .net = net, .buf_base = buf_base };
    net.setGuestMemory(GuestMemory.bind(RaceMem, &race_mem, RaceMem.get));

    net.transport.driver_features = Features.MRG_RXBUF;
    net.transport.queues[0] = .{
        .num = qnum,
        .ready = true,
        .desc_addr = desc_addr,
        .driver_addr = avail_addr,
        .device_addr = used_addr,
    };

    for (0..qnum) |idx| {
        const d_off = @as(usize, @intCast(desc_addr)) + idx * 16;
        std.mem.writeInt(u64, ram[d_off..][0..8], buf_base + idx * buf_size, .little);
        std.mem.writeInt(u32, ram[d_off + 8 ..][0..4], buf_size, .little);
        std.mem.writeInt(u16, ram[d_off + 12 ..][0..2], ring.Desc.F_WRITE, .little);
        std.mem.writeInt(u16, ram[avail_addr + 4 + idx * 2 ..][0..2], @intCast(idx), .little);
    }
    std.mem.writeInt(u16, ram[avail_addr + 2 ..][0..2], qnum, .little);

    // Pre-fill right below RX_BACKPRESSURE (767 < 768).
    var small: [60]u8 = @splat(0x55);
    for (0..Net.RX_BACKPRESSURE - 1) |_| net.queueRxFrame(&small);
    try testing.expect(net.rxReady());

    // Step 2 injects 8 frames (occupancy hits 775 >= 768), then Step 3 frees 32 -> 743 < 768.
    net.processRx();
    try testing.expect(race_mem.injected);
    try testing.expectEqual(@as(usize, 1), notify.count);
    try testing.expect(net.rxReady());
}

test "Net RX MRG_RXBUF delivers 65549B GSO across 65 x 1024B buffers and drops permanently oversized frames" {
    // Part 1: 65549B GSO frame + trailing 60B frame with 128 x 1024B buffers must deliver both.
    {
        const net = try Net.init(testing.allocator);
        defer net.deinit();

        const qnum: u16 = 128;
        const buf_size: u32 = 1024;
        const desc_addr: u64 = 0x0000;
        const avail_addr: u64 = 0x1000;
        const used_addr: u64 = 0x2000;
        const buf_base: u64 = 0x4000;
        const ram = try testing.allocator.alloc(u8, @as(usize, @intCast(buf_base)) + @as(usize, qnum) * buf_size);
        defer testing.allocator.free(ram);
        @memset(ram, 0);
        net.setGuestMemory(GuestMemory.bindSlice(0, ram));

        net.transport.driver_features = Features.MRG_RXBUF | Features.GUEST_TSO4 | Features.GUEST_CSUM;
        net.transport.queues[0] = .{
            .num = qnum,
            .ready = true,
            .desc_addr = desc_addr,
            .driver_addr = avail_addr,
            .device_addr = used_addr,
        };

        for (0..qnum) |idx| {
            const d_off = @as(usize, @intCast(desc_addr)) + idx * 16;
            std.mem.writeInt(u64, ram[d_off..][0..8], buf_base + idx * buf_size, .little);
            std.mem.writeInt(u32, ram[d_off + 8 ..][0..4], buf_size, .little);
            std.mem.writeInt(u16, ram[d_off + 12 ..][0..2], ring.Desc.F_WRITE, .little);
            std.mem.writeInt(u16, ram[avail_addr + 4 + idx * 2 ..][0..2], @intCast(idx), .little);
        }
        std.mem.writeInt(u16, ram[avail_addr + 2 ..][0..2], qnum, .little);

        const gso_frame = try testing.allocator.alloc(u8, 65549);
        defer testing.allocator.free(gso_frame);
        @memset(gso_frame, 0xAB);
        std.mem.writeInt(u16, gso_frame[12..14], 0x0800, .big);
        gso_frame[14] = 0x45;
        gso_frame[23] = 6;
        gso_frame[46] = 5 << 4;
        var small: [60]u8 = @splat(0x77);

        net.queueRxFrame(gso_frame);
        net.queueRxFrame(&small);
        net.processRx();

        // 12 + 65549 = 65561 bytes -> 65 buffers + 1 buffer for small = 66 buffers total.
        try testing.expectEqual(@as(usize, 0), net.rx_count);
        try testing.expectEqual(@as(usize, 0), net.rx_reserved_count);
        try testing.expectEqual(@as(u16, 66), net.rx_last_avail);
        const rx_hdr = std.mem.bytesToValue(NetHeader, ram[buf_base..][0..12]);
        try testing.expectEqual(@as(u16, 65), rx_hdr.num_buffers);
        try testing.expectEqual(NetHeader.GSO_TCPV4, rx_hdr.gso_type);
        const small_hdr = std.mem.bytesToValue(NetHeader, ram[buf_base + 65 * buf_size ..][0..12]);
        try testing.expectEqual(@as(u16, 1), small_hdr.num_buffers);
        try testing.expectEqualSlices(u8, &small, ram[buf_base + 65 * buf_size + 12 ..][0..60]);
    }

    // Part 2: Permanently undeliverable 65549B GSO frame on a full 32 x 1024B ring must be
    // dropped instead of head-of-line deadlocking the trailing 60B frame.
    {
        const net = try Net.init(testing.allocator);
        defer net.deinit();

        const qnum: u16 = 32;
        const buf_size: u32 = 1024;
        const desc_addr: u64 = 0x0000;
        const avail_addr: u64 = 0x1000;
        const used_addr: u64 = 0x2000;
        const buf_base: u64 = 0x4000;
        const ram = try testing.allocator.alloc(u8, @as(usize, @intCast(buf_base)) + @as(usize, qnum) * buf_size);
        defer testing.allocator.free(ram);
        @memset(ram, 0);
        net.setGuestMemory(GuestMemory.bindSlice(0, ram));

        net.transport.driver_features = Features.MRG_RXBUF | Features.GUEST_TSO4 | Features.GUEST_CSUM;
        net.transport.queues[0] = .{
            .num = qnum,
            .ready = true,
            .desc_addr = desc_addr,
            .driver_addr = avail_addr,
            .device_addr = used_addr,
        };

        for (0..qnum) |idx| {
            const d_off = @as(usize, @intCast(desc_addr)) + idx * 16;
            std.mem.writeInt(u64, ram[d_off..][0..8], buf_base + idx * buf_size, .little);
            std.mem.writeInt(u32, ram[d_off + 8 ..][0..4], buf_size, .little);
            std.mem.writeInt(u16, ram[d_off + 12 ..][0..2], ring.Desc.F_WRITE, .little);
            std.mem.writeInt(u16, ram[avail_addr + 4 + idx * 2 ..][0..2], @intCast(idx), .little);
        }
        std.mem.writeInt(u16, ram[avail_addr + 2 ..][0..2], qnum, .little);

        const gso_frame = try testing.allocator.alloc(u8, 65549);
        defer testing.allocator.free(gso_frame);
        @memset(gso_frame, 0xCD);
        std.mem.writeInt(u16, gso_frame[12..14], 0x0800, .big);
        gso_frame[14] = 0x45;
        gso_frame[23] = 6;
        gso_frame[46] = 5 << 4;
        var small: [60]u8 = @splat(0x88);

        net.queueRxFrame(gso_frame);
        net.queueRxFrame(&small);
        net.processRx();

        // Oversized frame dropped; trailing small frame delivered in buffer 0.
        try testing.expectEqual(@as(usize, 0), net.rx_count);
        try testing.expectEqual(@as(usize, 0), net.rx_reserved_count);
        try testing.expectEqual(@as(u16, 1), net.rx_last_avail);
        const small_hdr = std.mem.bytesToValue(NetHeader, ram[buf_base..][0..12]);
        try testing.expectEqual(@as(u16, 1), small_hdr.num_buffers);
        try testing.expectEqualSlices(u8, &small, ram[buf_base + 12 ..][0..60]);
    }
}

test "Net dispatchTxFrame aligns GSO_TCPV4 segmentation and checksum completion to 1514 bytes" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();
    net.transport.driver_features = Features.CSUM | Features.HOST_TSO4;

    const Capture = struct {
        count: usize = 0,
        lens: [4]usize = @splat(0),
        frames: [4][1516]u8 = undefined,
        fn onTx(frame: []const u8, ud: ?*anyopaque) void {
            const cap: *@This() = @ptrCast(@alignCast(ud.?));
            if (cap.count < cap.lens.len) {
                cap.lens[cap.count] = frame.len;
                @memcpy(cap.frames[cap.count][0..frame.len], frame);
            }
            cap.count += 1;
        }
    };
    var cap = Capture{};
    net.setTxCallback(Tx.initRaw(Capture.onTx, &cap));

    const hdr = NetHeader{
        .flags = NetHeader.F_NEEDS_CSUM,
        .gso_type = NetHeader.GSO_TCPV4,
        .hdr_len = 54,
        .gso_size = 1460,
        .csum_start = 34,
        .csum_offset = 16,
    };

    // 1516B GSO_TCPV4 (> 1514, payload 1462 > gso_size 1460) segments into 1514B + 56B wire frames.
    var frame_1516: [1516]u8 = @splat(0);
    std.mem.writeInt(u16, frame_1516[12..14], 0x0800, .big);
    frame_1516[14] = 0x45;
    std.mem.writeInt(u16, frame_1516[16..18], 40 + 1462, .big);
    frame_1516[23] = 6;
    @memcpy(frame_1516[26..30], &[_]u8{ 10, 0, 2, 15 });
    @memcpy(frame_1516[30..34], &[_]u8{ 93, 184, 216, 34 });
    frame_1516[46] = 5 << 4;
    frame_1516[47] = 0x18;
    for (frame_1516[54..], 0..) |*b, i| b.* = @truncate(i +% 1);
    net.dispatchTxFrame(hdr, &frame_1516);
    try testing.expectEqual(@as(usize, 2), cap.count);
    try testing.expectEqual(@as(usize, 1514), cap.lens[0]);
    try testing.expectEqual(@as(usize, 56), cap.lens[1]);
    for (0..2) |idx| {
        const seg = cap.frames[idx][0..cap.lens[idx]];
        try testing.expectEqual(@as(u16, 0), Net.checksumOnesComplement(seg[14..34], 0));
        try testing.expectEqual(
            @as(u16, 0),
            Net.tcpV4Checksum(seg[26..30].*, seg[30..34].*, seg[34..]),
        );
    }

    // 1514B GSO_TCPV4 (<= 1514, payload 1460 <= gso_size) completes guest partial checksum
    // without double-counting tcp_len (RFC 1071 verification sum == 0xFFFF).
    cap.count = 0;
    var frame_1514: [1514]u8 = @splat(0);
    std.mem.writeInt(u16, frame_1514[12..14], 0x0800, .big);
    frame_1514[14] = 0x45;
    std.mem.writeInt(u16, frame_1514[16..18], 40 + 1460, .big);
    frame_1514[23] = 6;
    @memcpy(frame_1514[26..30], &[_]u8{ 10, 0, 2, 15 });
    @memcpy(frame_1514[30..34], &[_]u8{ 93, 184, 216, 34 });
    std.mem.writeInt(u16, frame_1514[34..36], 40000, .big);
    std.mem.writeInt(u16, frame_1514[36..38], 443, .big);
    frame_1514[46] = 5 << 4;
    frame_1514[47] = 0x18;
    for (frame_1514[54..], 0..) |*b, i| b.* = @truncate(i *% 7 +% 3);
    // Guest seeds th->check with un-inverted IPv4 TCP pseudo-header sum (including tcp_len=1480).
    var psum: u32 = 0;
    psum += (@as(u32, 10) << 8) | 0;
    psum += (@as(u32, 2) << 8) | 15;
    psum += (@as(u32, 93) << 8) | 184;
    psum += (@as(u32, 216) << 8) | 34;
    psum += 6;
    psum += 1480;
    while (psum >> 16 != 0) psum = (psum & 0xFFFF) + (psum >> 16);
    std.mem.writeInt(u16, frame_1514[50..52], @truncate(psum), .big);

    net.dispatchTxFrame(hdr, &frame_1514);
    try testing.expectEqual(@as(usize, 1), cap.count);
    try testing.expectEqual(@as(usize, 1514), cap.lens[0]);
    const out = cap.frames[0][0..1514];
    const verify_sum: u16 = ~Net.tcpV4Checksum(out[26..30].*, out[30..34].*, out[34..]);
    try testing.expectEqual(@as(u16, 0xFFFF), verify_sum);
}

test "Net dispatchTxFrame completes 1126B GSO_TCPV4 partial checksum without double-counting tcp_len" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();
    net.transport.driver_features = Features.CSUM | Features.HOST_TSO4;

    const Capture = struct {
        len: usize = 0,
        buf: [1514]u8 = undefined,
        fn onTx(frame: []const u8, ud: ?*anyopaque) void {
            const cap: *@This() = @ptrCast(@alignCast(ud.?));
            cap.len = frame.len;
            @memcpy(cap.buf[0..frame.len], frame);
        }
    };
    var cap = Capture{};
    net.setTxCallback(Tx.initRaw(Capture.onTx, &cap));

    // 1126B Ethernet frame: 14B Eth + 20B IPv4 + 20B TCP + 1072B payload (tcp_len = 1092).
    var frame: [1126]u8 = @splat(0);
    std.mem.writeInt(u16, frame[12..14], 0x0800, .big);
    frame[14] = 0x45;
    std.mem.writeInt(u16, frame[16..18], 20 + 1092, .big);
    frame[22] = 64;
    frame[23] = 6;
    @memcpy(frame[26..30], &[_]u8{ 10, 0, 2, 15 });
    @memcpy(frame[30..34], &[_]u8{ 1, 1, 1, 1 });
    std.mem.writeInt(u16, frame[34..36], 54321, .big);
    std.mem.writeInt(u16, frame[36..38], 443, .big);
    std.mem.writeInt(u32, frame[38..42], 0x10000, .big);
    frame[46] = 5 << 4;
    frame[47] = 0x18;
    for (frame[54..], 0..) |*b, i| b.* = @truncate(i *% 11 +% 5);

    // Seed th->check with un-inverted pseudo-header sum including tcp_len=1092 (VirtIO 1.2 §5.1.6.2).
    var pseudo: u32 = 0;
    pseudo += (@as(u32, 10) << 8) | 0;
    pseudo += (@as(u32, 2) << 8) | 15;
    pseudo += (@as(u32, 1) << 8) | 1;
    pseudo += (@as(u32, 1) << 8) | 1;
    pseudo += 6;
    pseudo += 1092;
    while (pseudo >> 16 != 0) pseudo = (pseudo & 0xFFFF) + (pseudo >> 16);
    std.mem.writeInt(u16, frame[50..52], @truncate(pseudo), .big);

    const hdr = NetHeader{
        .flags = NetHeader.F_NEEDS_CSUM,
        .gso_type = NetHeader.GSO_TCPV4,
        .hdr_len = 54,
        .gso_size = 1460,
        .csum_start = 34,
        .csum_offset = 16,
    };
    net.dispatchTxFrame(hdr, &frame);

    try testing.expectEqual(@as(usize, 1126), cap.len);
    const out = cap.buf[0..cap.len];
    const rfc1071_sum: u16 = ~Net.tcpV4Checksum(out[26..30].*, out[30..34].*, out[34..]);
    try testing.expectEqual(@as(u16, 0xFFFF), rfc1071_sum);
}

test "Net dispatchTxFrame segments GSO_TCPV4 honoring hdr.gso_size < 1460" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();
    net.transport.driver_features = Features.CSUM | Features.HOST_TSO4;

    const Capture = struct {
        count: usize = 0,
        lens: [8]usize = @splat(0),
        frames: [8][1514]u8 = undefined,
        fn onTx(frame: []const u8, ud: ?*anyopaque) void {
            const cap: *@This() = @ptrCast(@alignCast(ud.?));
            if (cap.count < cap.lens.len) {
                cap.lens[cap.count] = frame.len;
                @memcpy(cap.frames[cap.count][0..frame.len], frame);
            }
            cap.count += 1;
        }
    };
    var cap = Capture{};
    net.setTxCallback(Tx.initRaw(Capture.onTx, &cap));

    // 2680B GSO_TCPV4 frame (54B headers + 2626B payload) with gso_size = 536:
    // must emit 5 segments (4x536 + 482) each with payload <= 536 and valid checksums.
    var frame: [2680]u8 = @splat(0);
    std.mem.writeInt(u16, frame[12..14], 0x0800, .big);
    frame[14] = 0x45;
    std.mem.writeInt(u16, frame[16..18], 2680 - 14, .big);
    std.mem.writeInt(u16, frame[18..20], 0x3000, .big); // base IP ID
    frame[22] = 64;
    frame[23] = 6;
    @memcpy(frame[26..30], &[_]u8{ 192, 168, 64, 9 });
    @memcpy(frame[30..34], &[_]u8{ 93, 184, 216, 34 });
    std.mem.writeInt(u16, frame[34..36], 50000, .big);
    std.mem.writeInt(u16, frame[36..38], 443, .big);
    std.mem.writeInt(u32, frame[38..42], 200_000, .big); // base seq
    frame[46] = 5 << 4;
    frame[47] = 0x99; // CWR | ACK | PSH | FIN
    for (frame[54..], 0..) |*b, i| b.* = @truncate(i *% 17 +% 9);

    const hdr = NetHeader{
        .flags = NetHeader.F_NEEDS_CSUM,
        .gso_type = NetHeader.GSO_TCPV4,
        .hdr_len = 54,
        .gso_size = 536,
        .csum_start = 34,
        .csum_offset = 16,
    };
    net.dispatchTxFrame(hdr, &frame);

    const expected_payloads = [_]usize{ 536, 536, 536, 536, 482 };
    try testing.expectEqual(expected_payloads.len, cap.count);

    var reassembled: [2680 - 54]u8 = undefined;
    var off: usize = 0;
    for (expected_payloads, 0..) |exp_payload, idx| {
        const seg = cap.frames[idx][0..cap.lens[idx]];
        try testing.expectEqual(54 + exp_payload, seg.len);
        try testing.expect(exp_payload <= 536);
        try testing.expectEqual(
            @as(u16, @intCast(40 + exp_payload)),
            std.mem.readInt(u16, seg[16..18], .big),
        );
        try testing.expectEqual(
            @as(u16, 0x3000) +% @as(u16, @intCast(idx)),
            std.mem.readInt(u16, seg[18..20], .big),
        );
        try testing.expectEqual(@as(u16, 0), Net.checksumOnesComplement(seg[14..34], 0));
        try testing.expectEqual(
            @as(u16, 0),
            Net.tcpV4Checksum(seg[26..30].*, seg[30..34].*, seg[34..]),
        );
        try testing.expectEqual(
            @as(u32, 200_000) +% @as(u32, @intCast(off)),
            std.mem.readInt(u32, seg[38..42], .big),
        );
        const flags = seg[47];
        try testing.expectEqual(idx == 0, (flags & 0x80) != 0); // CWR only on segment 0
        try testing.expectEqual(idx + 1 == expected_payloads.len, (flags & 0x09) == 0x09); // PSH|FIN only on last
        @memcpy(reassembled[off..][0..exp_payload], seg[54..]);
        off += exp_payload;
    }
    try testing.expectEqualSlices(u8, frame[54..], &reassembled);
}

test "Net processRx drains >MAX_RX_BATCH frames in one poll and keeps EVENT_IDX avail_event current" {
    // Part 1: 80 queued frames with 128 posted buffers drain completely in a single poll().
    {
        const net = try Net.init(testing.allocator);
        defer net.deinit();

        const qnum: u16 = 128;
        const buf_size: u32 = 256;
        const desc_addr: u64 = 0x0000;
        const avail_addr: u64 = 0x1000;
        const used_addr: u64 = 0x2000;
        const buf_base: u64 = 0x4000;
        const ram = try testing.allocator.alloc(
            u8,
            @as(usize, @intCast(buf_base)) + @as(usize, qnum) * buf_size,
        );
        defer testing.allocator.free(ram);
        @memset(ram, 0);
        net.setGuestMemory(GuestMemory.bindSlice(0, ram));

        net.transport.driver_features = Features.MRG_RXBUF | ring.Features.EVENT_IDX;
        net.transport.queues[0] = .{
            .num = qnum,
            .ready = true,
            .desc_addr = desc_addr,
            .driver_addr = avail_addr,
            .device_addr = used_addr,
        };
        for (0..qnum) |idx| {
            const d_off = @as(usize, @intCast(desc_addr)) + idx * 16;
            std.mem.writeInt(u64, ram[d_off..][0..8], buf_base + idx * buf_size, .little);
            std.mem.writeInt(u32, ram[d_off + 8 ..][0..4], buf_size, .little);
            std.mem.writeInt(u16, ram[d_off + 12 ..][0..2], ring.Desc.F_WRITE, .little);
            std.mem.writeInt(u16, ram[avail_addr + 4 + idx * 2 ..][0..2], @intCast(idx), .little);
        }
        std.mem.writeInt(u16, ram[avail_addr + 2 ..][0..2], qnum, .little);

        for (0..80) |i| {
            var frame: [60]u8 = @splat(@truncate(i +% 1));
            net.queueRxFrame(&frame);
        }

        net.poll();
        try testing.expectEqual(@as(usize, 0), net.rx_count);
        try testing.expectEqual(@as(usize, 0), net.rx_reserved_count);
        try testing.expectEqual(@as(u16, 80), net.rx_last_avail);
        try testing.expectEqual(@as(u16, 80), std.mem.readInt(u16, ram[used_addr + 2 ..][0..2], .little));
        for (0..80) |i| {
            const payload_off = @as(usize, @intCast(buf_base)) + i * buf_size + 12;
            try testing.expectEqual(@as(u8, @truncate(i +% 1)), ram[payload_off]);
        }
    }

    // Part 2: 150 queued frames with 128 posted buffers drain 128 in one poll() and set
    // avail_event == view.avail_idx (128) so guest refills (128 -> 192) trigger a kick.
    {
        const net = try Net.init(testing.allocator);
        defer net.deinit();

        const qnum: u16 = 128;
        const buf_size: u32 = 256;
        const desc_addr: u64 = 0x0000;
        const avail_addr: u64 = 0x1000;
        const used_addr: u64 = 0x2000;
        const buf_base: u64 = 0x4000;
        const ram = try testing.allocator.alloc(
            u8,
            @as(usize, @intCast(buf_base)) + @as(usize, qnum) * buf_size,
        );
        defer testing.allocator.free(ram);
        @memset(ram, 0);
        net.setGuestMemory(GuestMemory.bindSlice(0, ram));

        net.transport.driver_features = Features.MRG_RXBUF | ring.Features.EVENT_IDX;
        net.transport.queues[0] = .{
            .num = qnum,
            .ready = true,
            .desc_addr = desc_addr,
            .driver_addr = avail_addr,
            .device_addr = used_addr,
        };
        for (0..qnum) |idx| {
            const d_off = @as(usize, @intCast(desc_addr)) + idx * 16;
            std.mem.writeInt(u64, ram[d_off..][0..8], buf_base + idx * buf_size, .little);
            std.mem.writeInt(u32, ram[d_off + 8 ..][0..4], buf_size, .little);
            std.mem.writeInt(u16, ram[d_off + 12 ..][0..2], ring.Desc.F_WRITE, .little);
            std.mem.writeInt(u16, ram[avail_addr + 4 + idx * 2 ..][0..2], @intCast(idx), .little);
        }
        std.mem.writeInt(u16, ram[avail_addr + 2 ..][0..2], qnum, .little);

        for (0..150) |i| {
            var frame: [60]u8 = @splat(@truncate(i));
            net.queueRxFrame(&frame);
        }

        net.poll();
        try testing.expectEqual(@as(usize, 22), net.rx_count);
        try testing.expectEqual(@as(u16, 128), net.rx_last_avail);
        const avail_event_off = @as(usize, @intCast(used_addr)) + 4 + @as(usize, qnum) * 8;
        const avail_event = std.mem.readInt(u16, ram[avail_event_off..][0..2], .little);
        try testing.expectEqual(@as(u16, 128), avail_event);
        try testing.expect(ring.needEvent(avail_event, 192, 128));
    }
}

test "Net non-MRG_RXBUF keeps frames on empty ring and drops permanently oversized frames without deadlock" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();

    const qnum: u16 = 8;
    const buf_size: u32 = 1526;
    const desc_addr: u64 = 0x0000;
    const avail_addr: u64 = 0x1000;
    const used_addr: u64 = 0x2000;
    const buf_base: u64 = 0x4000;
    const ram = try testing.allocator.alloc(
        u8,
        @as(usize, @intCast(buf_base)) + @as(usize, qnum) * buf_size,
    );
    defer testing.allocator.free(ram);
    @memset(ram, 0);
    net.setGuestMemory(GuestMemory.bindSlice(0, ram));

    net.transport.driver_features = 0; // non-MRG_RXBUF
    net.transport.queues[0] = .{
        .num = qnum,
        .ready = true,
        .desc_addr = desc_addr,
        .driver_addr = avail_addr,
        .device_addr = used_addr,
    };

    // Transient empty ring (avail_idx == 0) must keep queued frames intact.
    var small: [60]u8 = @splat(0x5A);
    net.queueRxFrame(&small);
    net.poll();
    try testing.expectEqual(@as(usize, 1), net.rx_count);
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, ram[used_addr + 2 ..][0..2], .little));

    // Post 4 x 1526B buffers: first drain the small frame, then test oversized non-TCP + trailing small.
    for (0..4) |idx| {
        const d_off = @as(usize, @intCast(desc_addr)) + idx * 16;
        std.mem.writeInt(u64, ram[d_off..][0..8], buf_base + idx * buf_size, .little);
        std.mem.writeInt(u32, ram[d_off + 8 ..][0..4], buf_size, .little);
        std.mem.writeInt(u16, ram[d_off + 12 ..][0..2], ring.Desc.F_WRITE, .little);
        std.mem.writeInt(u16, ram[avail_addr + 4 + idx * 2 ..][0..2], @intCast(idx), .little);
    }
    std.mem.writeInt(u16, ram[avail_addr + 2 ..][0..2], 4, .little);
    net.poll();
    try testing.expectEqual(@as(usize, 0), net.rx_count);
    try testing.expectEqual(@as(u16, 1), net.rx_last_avail);

    // Permanently oversized 2000B non-TCP frame must be dropped so trailing 60B frame delivers in buffer 1.
    var oversized: [2000]u8 = @splat(0xDD);
    std.mem.writeInt(u16, oversized[12..14], 0x88B5, .big); // experimental non-IPv4 ethertype
    var trailing: [60]u8 = @splat(0x7C);
    net.queueRxFrame(&oversized);
    net.queueRxFrame(&trailing);
    net.poll();

    try testing.expectEqual(@as(usize, 0), net.rx_count);
    try testing.expectEqual(@as(usize, 0), net.rx_reserved_count);
    try testing.expectEqual(@as(u16, 2), net.rx_last_avail);
    try testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, ram[used_addr + 2 ..][0..2], .little));
    const buf1_off = @as(usize, @intCast(buf_base)) + buf_size;
    try testing.expectEqualSlices(u8, &trailing, ram[buf1_off + 12 ..][0..60]);
}

test "Net normalizes zero UDP checksum to 0xFFFF for 802.1Q VLAN and IPv6 extension headers" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();
    net.transport.driver_features = Features.CSUM;

    const Capture = struct {
        buf: [160]u8 = @splat(0),
        len: usize = 0,
        fn onTx(frame: []const u8, ud: ?*anyopaque) void {
            const cap: *@This() = @ptrCast(@alignCast(ud.?));
            @memcpy(cap.buf[0..frame.len], frame);
            cap.len = frame.len;
        }
    };
    var cap = Capture{};
    net.setTxCallback(Tx.initRaw(Capture.onTx, &cap));

    // Case 1: 802.1Q VLAN (18B) + IPv6 (40B, next_hdr=17) + UDP (8B) = 66B.
    {
        var frame: [66]u8 = @splat(0);
        std.mem.writeInt(u16, frame[12..14], 0x8100, .big); // 802.1Q
        std.mem.writeInt(u16, frame[14..16], 100, .big); // VLAN ID 100
        std.mem.writeInt(u16, frame[16..18], 0x86DD, .big); // IPv6
        frame[18] = 0x60;
        frame[24] = 17; // Next Header = UDP
        std.mem.writeInt(u16, frame[58..60], 0x1234, .big);
        std.mem.writeInt(u16, frame[62..64], 0x0008, .big);
        std.mem.writeInt(u16, frame[64..66], 0xEDC3, .big); // sum == 0xFFFF -> ~sum == 0

        cap.len = 0;
        net.dispatchTxFrame(.{
            .flags = NetHeader.F_NEEDS_CSUM,
            .csum_start = 58,
            .csum_offset = 6,
        }, &frame);
        try testing.expectEqual(@as(usize, 66), cap.len);
        try testing.expectEqual(@as(u16, 0xFFFF), std.mem.readInt(u16, cap.buf[64..66], .big));
    }

    // Case 2: Eth (14B) + IPv6 (40B, next_hdr=0 HBH) + Hop-by-Hop (8B, next_hdr=17) + UDP (8B) = 70B.
    {
        var frame: [70]u8 = @splat(0);
        std.mem.writeInt(u16, frame[12..14], 0x86DD, .big);
        frame[14] = 0x60;
        frame[20] = 0; // Hop-by-Hop Options
        frame[54] = 17; // Next Header = UDP
        frame[55] = 0; // Hdr Ext Len = 0 -> 8 bytes
        std.mem.writeInt(u16, frame[62..64], 0x1234, .big);
        std.mem.writeInt(u16, frame[66..68], 0x0008, .big);
        std.mem.writeInt(u16, frame[68..70], 0xEDC3, .big);

        cap.len = 0;
        net.dispatchTxFrame(.{
            .flags = NetHeader.F_NEEDS_CSUM,
            .csum_start = 62,
            .csum_offset = 6,
        }, &frame);
        try testing.expectEqual(@as(usize, 70), cap.len);
        try testing.expectEqual(@as(u16, 0xFFFF), std.mem.readInt(u16, cap.buf[68..70], .big));
    }

    // Case 3: 802.1ad (0x88A8) + 802.1Q (0x8100) + IPv6 + Routing(43) + Fragment(44) + DestOpts(60) + UDP.
    {
        // L2 = 22B, IPv6 = 40B, Routing = 8B, Fragment = 8B, DestOpts = 8B -> UDP at 86, total 94B.
        var frame: [94]u8 = @splat(0);
        std.mem.writeInt(u16, frame[12..14], 0x88A8, .big);
        std.mem.writeInt(u16, frame[16..18], 0x8100, .big);
        std.mem.writeInt(u16, frame[20..22], 0x86DD, .big);
        frame[22] = 0x60;
        frame[28] = 43; // Routing
        frame[62] = 44; // Fragment
        frame[63] = 0; // 8 bytes
        frame[70] = 60; // Destination Options (frag offset == 0)
        frame[78] = 17; // UDP
        frame[79] = 0; // 8 bytes
        std.mem.writeInt(u16, frame[86..88], 0x1234, .big);
        std.mem.writeInt(u16, frame[90..92], 0x0008, .big);
        std.mem.writeInt(u16, frame[92..94], 0xEDC3, .big);

        cap.len = 0;
        net.dispatchTxFrame(.{
            .flags = NetHeader.F_NEEDS_CSUM,
            .csum_start = 86,
            .csum_offset = 6,
        }, &frame);
        try testing.expectEqual(@as(usize, 94), cap.len);
        try testing.expectEqual(@as(u16, 0xFFFF), std.mem.readInt(u16, cap.buf[92..94], .big));
    }

    // Case 4: 802.1Q VLAN (18B) + IPv4 (20B, proto=17) + UDP (8B) = 46B.
    {
        var frame: [46]u8 = @splat(0);
        std.mem.writeInt(u16, frame[12..14], 0x8100, .big);
        std.mem.writeInt(u16, frame[16..18], 0x0800, .big);
        frame[18] = 0x45;
        frame[27] = 17; // UDP
        std.mem.writeInt(u16, frame[38..40], 0x1234, .big);
        std.mem.writeInt(u16, frame[42..44], 0x0008, .big);
        std.mem.writeInt(u16, frame[44..46], 0xEDC3, .big);

        cap.len = 0;
        net.dispatchTxFrame(.{
            .flags = NetHeader.F_NEEDS_CSUM,
            .csum_start = 38,
            .csum_offset = 6,
        }, &frame);
        try testing.expectEqual(@as(usize, 46), cap.len);
        try testing.expectEqual(@as(u16, 0xFFFF), std.mem.readInt(u16, cap.buf[44..46], .big));
    }
}

test "Net validateTxHeader and dispatchTxFrame segment 802.1Q VLAN GSO_TCPV4 frames" {
    const net = try Net.init(testing.allocator);
    defer net.deinit();
    net.transport.driver_features = Features.CSUM | Features.HOST_TSO4;

    const Capture = struct {
        count: usize = 0,
        lens: [4]usize = @splat(0),
        frames: [4][1518]u8 = undefined,
        fn onTx(frame: []const u8, ud: ?*anyopaque) void {
            const cap: *@This() = @ptrCast(@alignCast(ud.?));
            if (cap.count < cap.lens.len) {
                cap.lens[cap.count] = frame.len;
                @memcpy(cap.frames[cap.count][0..frame.len], frame);
            }
            cap.count += 1;
        }
    };
    var cap = Capture{};
    net.setTxCallback(Tx.initRaw(Capture.onTx, &cap));

    // 2058B 802.1Q VLAN IPv4/TCP GSO frame: 18B VLAN L2 + 20B IPv4 + 20B TCP + 2000B payload.
    var frame: [58 + 2000]u8 = @splat(0);
    std.mem.writeInt(u16, frame[12..14], 0x8100, .big); // 802.1Q TPID
    std.mem.writeInt(u16, frame[14..16], 42, .big); // VLAN ID 42
    std.mem.writeInt(u16, frame[16..18], 0x0800, .big); // IPv4
    frame[18] = 0x45;
    std.mem.writeInt(u16, frame[20..22], 40 + 2000, .big);
    std.mem.writeInt(u16, frame[22..24], 0x4000, .big); // base IP ID
    frame[26] = 64;
    frame[27] = 6; // TCP
    @memcpy(frame[30..34], &[_]u8{ 10, 0, 2, 15 });
    @memcpy(frame[34..38], &[_]u8{ 93, 184, 216, 34 });
    std.mem.writeInt(u16, frame[38..40], 45000, .big);
    std.mem.writeInt(u16, frame[40..42], 443, .big);
    std.mem.writeInt(u32, frame[42..46], 300_000, .big);
    frame[50] = 5 << 4;
    frame[51] = 0x99; // CWR | ACK | PSH | FIN
    for (frame[58..], 0..) |*b, i| b.* = @truncate(i *% 19 +% 7);

    const hdr = NetHeader{
        .flags = NetHeader.F_NEEDS_CSUM,
        .gso_type = NetHeader.GSO_TCPV4,
        .hdr_len = 58,
        .gso_size = 1460,
        .csum_start = 38,
        .csum_offset = 16,
    };
    try testing.expect(Net.validateTxHeader(hdr, &frame, true, true));

    net.dispatchTxFrame(hdr, &frame);
    const expected_payloads = [_]usize{ 1460, 540 };
    try testing.expectEqual(expected_payloads.len, cap.count);

    var reassembled: [2000]u8 = undefined;
    var off: usize = 0;
    for (expected_payloads, 0..) |exp_len, idx| {
        const seg = cap.frames[idx][0..cap.lens[idx]];
        try testing.expectEqual(58 + exp_len, seg.len);
        try testing.expectEqual(@as(u16, 0x8100), std.mem.readInt(u16, seg[12..14], .big));
        try testing.expectEqual(@as(u16, 42), std.mem.readInt(u16, seg[14..16], .big));
        try testing.expectEqual(@as(u16, 0x0800), std.mem.readInt(u16, seg[16..18], .big));
        try testing.expectEqual(@as(u16, 0), Net.checksumOnesComplement(seg[18..38], 0));
        try testing.expectEqual(
            @as(u16, 0),
            Net.tcpV4Checksum(seg[30..34].*, seg[34..38].*, seg[38..]),
        );
        try testing.expectEqual(
            @as(u16, 0x4000) +% @as(u16, @intCast(idx)),
            std.mem.readInt(u16, seg[22..24], .big),
        );
        try testing.expectEqual(
            @as(u32, 300_000) +% @as(u32, @intCast(off)),
            std.mem.readInt(u32, seg[42..46], .big),
        );
        try testing.expectEqual(idx == 0, (seg[51] & 0x80) != 0);
        try testing.expectEqual(idx == 1, (seg[51] & 0x09) == 0x09);
        @memcpy(reassembled[off..][0..exp_len], seg[58..]);
        off += exp_len;
    }
    try testing.expectEqualSlices(u8, frame[58..], &reassembled);
}
