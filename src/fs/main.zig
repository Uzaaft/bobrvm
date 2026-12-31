//! Host filesystem services exported to the guest.

pub const p9 = @import("p9.zig");
pub const P9Server = p9.P9Server;
pub const virtio_fs = @import("virtio_fs.zig");
pub const VirtioFsServer = virtio_fs.VirtioFsServer;

test {
    _ = p9;
    _ = virtio_fs;
}
