//! PL011 UART emulation.
//!
//! TX output is forwarded to a host callback. RX input is buffered in a
//! FIFO and delivered to the guest via the RX interrupt (level-triggered,
//! asserted while the FIFO is non-empty and RX interrupts are unmasked).

const std = @import("std");
const assert = @import("../quirks.zig").inlineAssert;
const callback_binding = @import("../callback.zig");
const global = @import("../global.zig");

const log = std.log.scoped(.uart);

pub const Output = callback_binding.Binding1([]const u8, void);
pub const Irq = callback_binding.Binding1(bool, void);

/// PL011 register offsets.
pub const Reg = struct {
    pub const UARTDR: u12 = 0x000; // Data Register
    pub const UARTRSR: u12 = 0x004; // Receive Status Register
    pub const UARTFR: u12 = 0x018; // Flag Register
    pub const UARTILPR: u12 = 0x020; // IrDA Low-Power Counter
    pub const UARTIBRD: u12 = 0x024; // Integer Baud Rate
    pub const UARTFBRD: u12 = 0x028; // Fractional Baud Rate
    pub const UARTLCR_H: u12 = 0x02C; // Line Control
    pub const UARTCR: u12 = 0x030; // Control Register
    pub const UARTIFLS: u12 = 0x034; // Interrupt FIFO Level
    pub const UARTIMSC: u12 = 0x038; // Interrupt Mask
    pub const UARTRIS: u12 = 0x03C; // Raw Interrupt Status
    pub const UARTMIS: u12 = 0x040; // Masked Interrupt Status
    pub const UARTICR: u12 = 0x044; // Interrupt Clear
    pub const UARTDMACR: u12 = 0x048; // DMA Control
    pub const UARTPeriphID0: u12 = 0xFE0;
    pub const UARTPeriphID1: u12 = 0xFE4;
    pub const UARTPeriphID2: u12 = 0xFE8;
    pub const UARTPeriphID3: u12 = 0xFEC;
    pub const UARTPCellID0: u12 = 0xFF0;
    pub const UARTPCellID1: u12 = 0xFF4;
    pub const UARTPCellID2: u12 = 0xFF8;
    pub const UARTPCellID3: u12 = 0xFFC;
};

/// Flag Register bits.
pub const FR = struct {
    pub const TXFE: u32 = 1 << 7; // TX FIFO empty
    pub const RXFF: u32 = 1 << 6; // RX FIFO full
    pub const TXFF: u32 = 1 << 5; // TX FIFO full
    pub const RXFE: u32 = 1 << 4; // RX FIFO empty
    pub const BUSY: u32 = 1 << 3; // UART busy
};

/// Interrupt bits (RIS/MIS/IMSC/ICR).
pub const INT = struct {
    pub const RX: u32 = 1 << 4; // Receive
    pub const TX: u32 = 1 << 5; // Transmit
    pub const RT: u32 = 1 << 6; // Receive timeout
};

/// Simple UART state.
pub const Uart = struct {
    output: ?Output = null,

    /// IRQ line callback (level-triggered).
    irq: ?Irq = null,

    // Registers
    cr: u32 = 0x0300, // Control: TX/RX enabled
    lcr_h: u32 = 0,
    ibrd: u32 = 0,
    fbrd: u32 = 0,
    imsc: u32 = 0,
    ifls: u32 = 0,

    // RX FIFO (ring buffer). Guarded by mutex: the host input thread
    // pushes while the vCPU thread pops.
    rx_fifo: [RX_FIFO_SIZE]u8 = undefined,
    rx_head: usize = 0,
    rx_len: usize = 0,
    rx_has_data: std.atomic.Value(bool) = .init(false),
    rx_consumed: std.atomic.Value(bool) = .init(false),
    rx_irq_enabled: std.atomic.Value(bool) = .init(false),
    rx_drain_count: std.atomic.Value(u64) = .init(0),
    rx_mutex: std.Io.Mutex = .init,

    // TX coalesce buffer (vCPU-thread-owned). Batches byte-at-a-time UARTDR
    // writes into line/chunk callbacks instead of 1 syscall or UI dispatch per byte.
    tx_buf: [TX_BUF_SIZE]u8 = undefined,
    tx_len: usize = 0,
    tx_pending: std.atomic.Value(bool) = .init(false),

    /// Last IRQ level we reported, to avoid redundant callbacks.
    irq_level: bool = false,

    pub const RX_FIFO_SIZE: usize = 4096;
    pub const TX_BUF_SIZE: usize = 4096;

    pub fn init() Uart {
        return .{};
    }

    pub fn setOutputCallback(self: *Uart, output: Output) void {
        self.flushTx();
        self.output = output;
    }

    /// Lock-free check for whether buffered TX bytes need flushing before WFI.
    pub fn hasPendingTx(self: *const Uart) bool {
        return self.tx_pending.load(.acquire);
    }

    /// Flush any buffered TX bytes to the host output callback.
    /// Call on vCPU WFI/idle/shutdown so prompts without trailing '\n' appear promptly.
    pub fn flushTx(self: *Uart) void {
        if (self.tx_len == 0) return;
        const len = self.tx_len;
        self.tx_len = 0;
        self.tx_pending.store(false, .release);
        if (self.output) |output| {
            output.call(self.tx_buf[0..len]);
        }
    }

    pub fn setIrqCallback(self: *Uart, irq: Irq) void {
        self.irq = irq;
    }

    /// Queue host input for the guest. Drops bytes if the FIFO is full.
    pub fn queueInput(self: *Uart, data: []const u8) void {
        self.rx_mutex.lockUncancelable(global.io());
        for (data) |byte| {
            if (self.rx_len >= RX_FIFO_SIZE) break;
            const tail = (self.rx_head + self.rx_len) % RX_FIFO_SIZE;
            self.rx_fifo[tail] = byte;
            self.rx_len += 1;
        }
        if (self.rx_len > 0) self.rx_has_data.store(true, .release);
        self.rx_mutex.unlock(global.io());
        self.updateIrq();
    }

    /// Free bytes remaining in the RX FIFO before queueInput drops data.
    pub fn rxAvailable(self: *Uart) usize {
        self.rx_mutex.lockUncancelable(global.io());
        defer self.rx_mutex.unlock(global.io());
        return RX_FIFO_SIZE -| self.rx_len;
    }

    /// True once the guest has enabled UART RX interrupts or read from UARTDR.
    pub fn rxActive(self: *const Uart) bool {
        return self.rx_irq_enabled.load(.acquire) or self.rx_consumed.load(.acquire);
    }

    /// Monotonic count of bytes drained from the RX FIFO by guest UARTDR reads.
    pub fn rxDrainCount(self: *const Uart) u64 {
        return self.rx_drain_count.load(.acquire);
    }

    fn rxPop(self: *Uart) ?u8 {
        if (!self.rx_has_data.load(.acquire)) return null;
        self.rx_mutex.lockUncancelable(global.io());
        defer self.rx_mutex.unlock(global.io());
        if (self.rx_len == 0) {
            self.rx_has_data.store(false, .release);
            return null;
        }
        const byte = self.rx_fifo[self.rx_head];
        self.rx_head = (self.rx_head + 1) % RX_FIFO_SIZE;
        self.rx_len -= 1;
        self.rx_consumed.store(true, .release);
        _ = self.rx_drain_count.fetchAdd(1, .release);
        if (self.rx_len == 0) self.rx_has_data.store(false, .release);
        return byte;
    }

    fn rxEmpty(self: *const Uart) bool {
        return !self.rx_has_data.load(.acquire);
    }

    /// Raw interrupt status: RX (and timeout) assert while data is queued.
    fn ris(self: *Uart) u32 {
        var status: u32 = 0;
        if (!self.rxEmpty()) status |= INT.RX | INT.RT;
        return status;
    }

    /// Recompute the IRQ line and notify on level change.
    fn updateIrq(self: *Uart) void {
        const level = (self.ris() & self.imsc) != 0;
        if (level == self.irq_level) return;
        self.irq_level = level;
        if (self.irq) |irq| {
            irq.call(level);
        }
    }

    pub fn read(self: *Uart, offset: u12) u32 {
        return switch (offset) {
            Reg.UARTDR => blk: {
                self.flushTx();
                const byte = self.rxPop() orelse 0;
                self.updateIrq();
                break :blk byte;
            },
            Reg.UARTRSR => 0, // No errors
            Reg.UARTFR => blk: {
                self.flushTx();
                var fr: u32 = FR.TXFE; // TX always ready
                if (self.rxEmpty()) fr |= FR.RXFE;
                break :blk fr;
            },
            Reg.UARTCR => self.cr,
            Reg.UARTLCR_H => self.lcr_h,
            Reg.UARTIBRD => self.ibrd,
            Reg.UARTFBRD => self.fbrd,
            Reg.UARTIMSC => self.imsc,
            Reg.UARTIFLS => self.ifls,
            Reg.UARTRIS => self.ris(),
            Reg.UARTMIS => self.ris() & self.imsc,
            // PrimeCell ID registers (required for Linux driver detection)
            Reg.UARTPeriphID0 => 0x11,
            Reg.UARTPeriphID1 => 0x10,
            Reg.UARTPeriphID2 => 0x14, // Rev 1, designer 0x41 (ARM)
            Reg.UARTPeriphID3 => 0x00,
            Reg.UARTPCellID0 => 0x0D,
            Reg.UARTPCellID1 => 0xF0,
            Reg.UARTPCellID2 => 0x05,
            Reg.UARTPCellID3 => 0xB1,
            else => 0,
        };
    }

    pub fn write(self: *Uart, offset: u12, value: u32) void {
        switch (offset) {
            Reg.UARTDR => {
                // TX data - buffer and flush on newline or buffer full.
                const char: u8 = @truncate(value);
                self.tx_buf[self.tx_len] = char;
                self.tx_len += 1;
                if (char == '\n' or self.tx_len == TX_BUF_SIZE) {
                    self.flushTx();
                } else if (!self.tx_pending.load(.monotonic)) {
                    self.tx_pending.store(true, .release);
                }
            },
            Reg.UARTRSR => {}, // Clear errors (ignore)
            Reg.UARTCR => self.cr = value,
            Reg.UARTLCR_H => self.lcr_h = value,
            Reg.UARTIBRD => self.ibrd = value,
            Reg.UARTFBRD => self.fbrd = value,
            Reg.UARTIMSC => {
                self.imsc = value;
                self.rx_irq_enabled.store((value & (INT.RX | INT.RT)) != 0, .release);
                self.updateIrq();
            },
            Reg.UARTIFLS => self.ifls = value,
            Reg.UARTICR => {
                // RX/RT are level interrupts tied to FIFO state; a write
                // here only re-evaluates the line.
                self.updateIrq();
            },
            else => {},
        }
    }
};

// =============================================================================
// Tests
// =============================================================================

test "Uart RX fifo delivers input and tracks flags" {
    var uart = Uart.init();

    // Empty: RXFE set, no interrupt
    try std.testing.expect(uart.read(Reg.UARTFR) & FR.RXFE != 0);
    try std.testing.expectEqual(@as(u32, 0), uart.read(Reg.UARTRIS) & INT.RX);

    uart.queueInput("hi");
    try std.testing.expect(uart.read(Reg.UARTFR) & FR.RXFE == 0);
    try std.testing.expect(uart.read(Reg.UARTRIS) & INT.RX != 0);

    try std.testing.expectEqual(@as(u32, 'h'), uart.read(Reg.UARTDR));
    try std.testing.expectEqual(@as(u32, 'i'), uart.read(Reg.UARTDR));
    try std.testing.expect(uart.read(Reg.UARTFR) & FR.RXFE != 0);
}

test "Uart IRQ line follows mask" {
    var uart = Uart.init();

    const Ctx = struct {
        var level: bool = false;
        fn cb(l: bool, _: ?*anyopaque) void {
            level = l;
        }
    };
    uart.setIrqCallback(Irq.initRaw(Ctx.cb, null));

    // Input with RX masked: no IRQ
    uart.queueInput("x");
    try std.testing.expect(!Ctx.level);

    // Unmask RX: IRQ asserts
    uart.write(Reg.UARTIMSC, INT.RX | INT.RT);
    try std.testing.expect(Ctx.level);

    // Drain FIFO: IRQ deasserts
    _ = uart.read(Reg.UARTDR);
    try std.testing.expect(!Ctx.level);
}

test "Uart TX buffers bytes and flushes on newline, full buffer, and flushTx" {
    const Capture = struct {
        callbacks: usize = 0,
        len: usize = 0,
        data: [8192]u8 = undefined,

        fn onOut(bytes: []const u8, userdata: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.callbacks += 1;
            @memcpy(self.data[self.len..][0..bytes.len], bytes);
            self.len += bytes.len;
        }
    };

    var cap = Capture{};
    var uart = Uart.init();
    uart.setOutputCallback(Output.initRaw(Capture.onOut, &cap));

    // Line-buffered: "hello\n" triggers exactly 1 callback, not 6.
    for ("hello\n") |ch| uart.write(Reg.UARTDR, ch);
    try std.testing.expectEqual(@as(usize, 1), cap.callbacks);
    try std.testing.expectEqualStrings("hello\n", cap.data[0..cap.len]);

    // Prompt without newline stays buffered until flushTx().
    try std.testing.expect(!uart.hasPendingTx());
    for ("login: ") |ch| uart.write(Reg.UARTDR, ch);
    try std.testing.expect(uart.hasPendingTx());
    try std.testing.expectEqual(@as(usize, 1), cap.callbacks);
    uart.flushTx();
    try std.testing.expect(!uart.hasPendingTx());
    try std.testing.expectEqual(@as(usize, 2), cap.callbacks);
    try std.testing.expectEqualStrings("hello\nlogin: ", cap.data[0..cap.len]);

    // Filling TX_BUF_SIZE flushes automatically.
    cap.len = 0;
    cap.callbacks = 0;
    for (0..Uart.TX_BUF_SIZE) |_| uart.write(Reg.UARTDR, 'X');
    try std.testing.expectEqual(@as(usize, 1), cap.callbacks);
    try std.testing.expectEqual(@as(usize, Uart.TX_BUF_SIZE), cap.len);
}

test "Uart flushes buffered non-newline prompts on UARTFR and UARTDR reads" {
    const Capture = struct {
        callbacks: usize = 0,
        len: usize = 0,
        data: [256]u8 = undefined,

        fn onOut(bytes: []const u8, userdata: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.callbacks += 1;
            @memcpy(self.data[self.len..][0..bytes.len], bytes);
            self.len += bytes.len;
        }
    };

    var cap = Capture{};
    var uart = Uart.init();
    uart.setOutputCallback(Output.initRaw(Capture.onOut, &cap));

    // Write a prompt without '\n' and poll UARTFR: must flush before reporting TXFE.
    for ("Shell> ") |ch| uart.write(Reg.UARTDR, ch);
    try std.testing.expectEqual(@as(usize, 0), cap.callbacks);
    const fr = uart.read(Reg.UARTFR);
    try std.testing.expect(fr & FR.TXFE != 0);
    try std.testing.expectEqual(@as(usize, 1), cap.callbacks);
    try std.testing.expectEqualStrings("Shell> ", cap.data[0..cap.len]);

    // Reading UARTDR also flushes any pending TX prompt.
    cap.callbacks = 0;
    cap.len = 0;
    for ("login: ") |ch| uart.write(Reg.UARTDR, ch);
    try std.testing.expectEqual(@as(usize, 0), cap.callbacks);
    _ = uart.read(Reg.UARTDR);
    try std.testing.expectEqual(@as(usize, 1), cap.callbacks);
    try std.testing.expectEqualStrings("login: ", cap.data[0..cap.len]);
}
