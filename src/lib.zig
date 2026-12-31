//! Linux virtualization for macOS.

const std = @import("std");
const builtin = @import("builtin");

pub const agent = @import("agent/main.zig");
pub const audio = @import("audio/coreaudio.zig");
pub const auth = @import("auth/main.zig");
pub const apprt = @import("apprt/main.zig");
pub const config = @import("config.zig");
pub const console = @import("console/main.zig");
pub const disk = @import("disk.zig");
pub const fs = @import("fs/main.zig");
pub const global = @import("global.zig");
pub const guest_memory = @import("guest_memory.zig");
pub const hypervisor = @import("hypervisor/platform.zig");
pub const logging = @import("logging.zig");
pub const machine = @import("machine/main.zig");
pub const os = @import("os/main.zig");
pub const virtio = @import("virtio/main.zig");
pub const gpu = @import("gpu/main.zig");
pub const renderer = @import("renderer/main.zig");
pub const runtime = @import("runtime/main.zig");

pub const version: [:0]const u8 = "0.1.0";

test {
    if (builtin.os.tag == .linux) {
        _ = std.testing.refAllDecls(agent);
        _ = std.testing.refAllDecls(auth);
        _ = std.testing.refAllDecls(config);
        _ = std.testing.refAllDecls(console);
        _ = std.testing.refAllDecls(disk);
        _ = std.testing.refAllDecls(fs);
        _ = std.testing.refAllDecls(guest_memory);
        _ = std.testing.refAllDecls(hypervisor);
        _ = std.testing.refAllDecls(@import("machine/x86/boot.zig"));
        _ = std.testing.refAllDecls(@import("machine/x86/main.zig"));
        _ = @import("linux/VM.zig");
        _ = @import("linux/AppConfig.zig");
        _ = @import("linux/Preferences.zig");
        _ = std.testing.refAllDecls(@import("pci/virtio_pci.zig"));
        _ = std.testing.refAllDecls(@import("pci/x86_config.zig"));
        _ = std.testing.refAllDecls(@import("virtio/queue.zig"));
        _ = std.testing.refAllDecls(@import("virtio/mmio.zig"));
        _ = std.testing.refAllDecls(@import("virtio/console.zig"));
        _ = std.testing.refAllDecls(@import("virtio/blk.zig"));
        _ = std.testing.refAllDecls(@import("virtio/input.zig"));
        _ = std.testing.refAllDecls(@import("virtio/net.zig"));
        _ = std.testing.refAllDecls(@import("virtio/uart.zig"));
        _ = std.testing.refAllDecls(@import("virtio/rtc.zig"));
        _ = std.testing.refAllDecls(@import("virtio/rng.zig"));
        _ = std.testing.refAllDecls(@import("virtio/balloon.zig"));
        _ = std.testing.refAllDecls(@import("virtio/snd.zig"));
        _ = std.testing.refAllDecls(@import("virtio/p9.zig"));
        _ = std.testing.refAllDecls(@import("virtio/fs.zig"));
        _ = @import("cli/Config.zig");
        _ = @import("cli/boot_extract.zig");
        _ = @import("inventory.zig");
        return;
    }

    _ = std.testing.refAllDecls(@This());

    _ = agent;
    _ = apprt;
    _ = config;
    _ = console;
    _ = disk;
    _ = fs;
    _ = global;
    _ = hypervisor;
    _ = logging;
    _ = machine;
    _ = os;
    _ = virtio;
    _ = gpu;
    _ = renderer;
    _ = runtime;
    _ = @import("cli/Config.zig");
    _ = @import("inventory.zig");
    _ = @import("cli/checkpoint.zig");
    _ = @import("cli/runner.zig");
    _ = @import("cli/toml.zig");
    _ = @import("cli/project.zig");
    _ = @import("cli/mcp.zig");
    _ = @import("cli/console_exec.zig");
    _ = @import("cli/ctl.zig");
    _ = @import("cli/exec.zig");
    _ = @import("cli/bench.zig");
    _ = @import("cli/bench_host.zig");
    _ = @import("cli/host_metrics.zig");
    _ = @import("cli/bench_command.zig");
    _ = @import("cli/ssh.zig");
    _ = @import("cli/docker.zig");
    _ = @import("cli/docker_readiness.zig");
    _ = @import("cli/docker_launcher.zig");
    _ = @import("cli/install_cli.zig");
    _ = @import("cli/start.zig");
    _ = @import("cli/up.zig");
    _ = @import("cli/fork.zig");
    _ = @import("cli/list.zig");
    _ = @import("cli/delete.zig");
    _ = @import("cli/create.zig");
    _ = @import("cli/boot_extract.zig");
    _ = @import("compat/file.zig");
    _ = @import("compat/net.zig");
    _ = @import("compat/thread.zig");
    _ = @import("gic/main.zig");
    _ = @import("pci/main.zig");
    _ = @import("c_abi_test.zig");
}
