//! Level-sensitive PCI INTx callback, bound to the owning machine.
pub const Intx = @import("../callback.zig").Binding1(bool, void);
