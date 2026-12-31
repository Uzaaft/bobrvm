//! CLI subcommand dispatcher.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const Config = @import("Config.zig");
pub const run = @import("run.zig");
pub const up = @import("up.zig");
pub const fork = @import("fork.zig");
pub const mcp = @import("mcp.zig");
pub const vz = @import("vz.zig");
pub const ctl = @import("ctl.zig");
pub const exec = @import("exec.zig");
pub const bench = @import("bench.zig");
pub const bench_command = @import("bench_command.zig");
pub const bench_host = @import("bench_host.zig");
pub const ssh = @import("ssh.zig");
pub const create = @import("create.zig");
pub const list = @import("list.zig");
pub const start = @import("start.zig");
pub const delete = @import("delete.zig");
pub const checkpoint = @import("checkpoint.zig");
pub const docker = @import("docker.zig");
pub const docker_host = @import("docker_host.zig");
pub const install_cli = @import("install_cli.zig");

const log = std.log.scoped(.cli);

pub const Subcommand = enum {
    run,
    up,
    fork,
    exec,
    bench_warm,
    bench_command,
    bench_host,
    ssh,
    mcp,
    vz_run,
    status,
    halt,
    suspend_vm,
    create,
    list,
    info,
    start,
    stop,
    delete,
    snapshot,
    screenshot,
    input,
    display,
    cp,
    install_cli,
    docker_host,
    help,
    version,
};

pub const DispatchError = error{
    UnknownSubcommand,
    HelpRequested,
    VersionRequested,
};

pub fn dispatch(alloc: Allocator, minimal: std.process.Init.Minimal) !void {
    var args = minimal.args.iterate();
    _ = args.skip();

    const subcmd_str = args.next() orelse {
        printUsage();
        return DispatchError.HelpRequested;
    };

    const subcmd = parseSubcommand(subcmd_str) orelse {
        log.err("unknown subcommand: {s}", .{subcmd_str});
        printUsage();
        return DispatchError.UnknownSubcommand;
    };

    switch (subcmd) {
        .run => try run.execute(alloc, &args),
        .up => try up.execute(alloc, &args, minimal.environ),
        .fork => try fork.execute(alloc, &args),
        .exec => try exec.execute(alloc, &args),
        .bench_warm => try bench.execute(alloc, &args),
        .bench_command => try bench_command.execute(alloc, &args, minimal.environ),
        .bench_host => try bench_host.execute(alloc, &args),
        .ssh => try ssh.execute(alloc, &args),
        .mcp => try mcp.execute(alloc, &args, minimal.environ),
        .vz_run => try vz.execute(alloc, &args),
        .status => try executeCtlVerb(alloc, .status, &args),
        .halt => try executeCtlVerb(alloc, .halt, &args),
        .suspend_vm => try executeCtlVerb(alloc, .@"suspend", &args),
        .create => try create.execute(alloc, &args, minimal.environ),
        .list => try list.execute(alloc, &args),
        .info => try start.executeInfo(alloc, &args),
        .start => try start.execute(alloc, &args),
        .stop => try start.executeStop(alloc, &args),
        .delete => try delete.execute(alloc, &args),
        .snapshot => try checkpoint.executeSnapshot(alloc, &args),
        .screenshot => try start.executeScreenshot(alloc, &args),
        .input => try start.executeInput(alloc, &args),
        .display => try start.executeDisplay(alloc, &args),
        .cp => try start.executeCp(alloc, &args),
        .install_cli => try install_cli.execute(alloc, &args),
        .docker_host => try docker_host.execute(alloc, &args, minimal.environ),
        .help => {
            printUsage();
            return DispatchError.HelpRequested;
        },
        .version => {
            printVersion();
            return DispatchError.VersionRequested;
        },
    }
}

pub fn parseCtlVerbJson(args: anytype) !?bool {
    var json = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return null;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else {
            log.warn("unknown argument: {s}", .{arg});
            return error.InvalidArgument;
        }
    }
    return json;
}

fn executeCtlVerb(
    alloc: Allocator,
    verb: ctl.Verb,
    args: *std.process.Args.Iterator,
) !void {
    const json = (try parseCtlVerbJson(args)) orelse {
        printCtlVerbHelp(verb);
        return;
    };
    try ctl.executeWithOptions(alloc, verb, json);
}

fn printCtlVerbHelp(verb: ctl.Verb) void {
    const text = switch (verb) {
        .status => "Usage: bobrvm status [--json]\n\nShow the project's detached runner and warm state.\n",
        .halt => "Usage: bobrvm halt [--json]\n\nStop the project's detached runner.\n",
        .@"suspend" => "Usage: bobrvm suspend [--json]\n\nSave the detached runner's warm state and stop it.\n",
    };
    _ = std.c.write(std.posix.STDOUT_FILENO, text.ptr, text.len);
}

pub fn parseSubcommand(str: []const u8) ?Subcommand {
    const map = std.StaticStringMap(Subcommand).initComptime(.{
        .{ "run", .run },
        .{ "up", .up },
        .{ "fork", .fork },
        .{ "exec", .exec },
        .{ "bench-warm", .bench_warm },
        .{ "bench-command", .bench_command },
        .{ "bench-host", .bench_host },
        .{ "ssh", .ssh },
        .{ "mcp", .mcp },
        .{ "vz-run", .vz_run },
        .{ "status", .status },
        .{ "halt", .halt },
        .{ "suspend", .suspend_vm },
        .{ "create", .create },
        .{ "list", .list },
        .{ "ls", .list },
        .{ "info", .info },
        .{ "start", .start },
        .{ "stop", .stop },
        .{ "delete", .delete },
        .{ "rm", .delete },
        .{ "snapshot", .snapshot },
        .{ "snap", .snapshot },
        .{ "screenshot", .screenshot },
        .{ "input", .input },
        .{ "display", .display },
        .{ "cp", .cp },
        .{ "install-cli", .install_cli },
        .{ "docker-host", .docker_host },
        .{ "help", .help },
        .{ "--help", .help },
        .{ "-h", .help },
        .{ "version", .version },
        .{ "--version", .version },
        .{ "-v", .version },
    });
    return map.get(str);
}

fn printUsage() void {
    const usage =
        \\bobrvm - Linux virtualization for macOS
        \\
        \\Usage: bobrvm <command> [options]
        \\
        \\VM Library & Control Commands (CLI + Bobrvm App VMs):
        \\  list, ls [--json]                List all CLI and Bobrvm App VMs
        \\  info <vm> [--json]               Show VM details, live status, and snapshots
        \\  create <name> [opts] [--json]    Create a named VM configuration
        \\  start <vm> [--snapshot <snap>]   Start a CLI or App VM by name or UUID
        \\  stop <vm> [--force] [--json]     Stop a running VM over its control socket
        \\  delete, rm <vm> [--json]         Delete a CLI or App VM configuration
        \\  snapshot <list|create|restore|delete> <vm> [name] [--quiesced] [--json]
        \\                                   Manage named snapshots shared with Bobrvm.app
        \\  screenshot <vm> [-o out.png] [--region x,y,w,h] [--grid] [--max-width N]
        \\                  [--if-changed-since G] [--json]
        \\                                   Capture a live PNG framebuffer screenshot
        \\  input <vm> <type|key|move|click|scroll> ... [--json]
        \\                                   Inject keyboard, mouse, or scroll input
        \\  display <vm> <WxH[@scale]> [--json]
        \\                                   Set fixed display resolution and scale
        \\  cp <vm>:<remote> <local> | <local> <vm>:<remote> [--json]
        \\                                   Copy files between host and guest
        \\
        \\Project & Sandbox Commands:
        \\  up [--fresh] [--detach] [--json] Boot the project's bobrvm.toml
        \\  fork [--isolate-host] [--json]   Run a disposable clone of warm state
        \\  exec [--vm <vm>] [--json] -- <cmd>
        \\                                   Run a command in a VM or disposable clone
        \\  ssh                              SSH into the project's guest via forwarded port
        \\  status [--json]                  Show the project's detached runner & warm state
        \\  suspend [--json]                 Save the detached runner's state and stop it
        \\  halt [--json]                    Stop the project's detached runner
        \\  mcp [--vm <vm>]                  Serve VMs & sandboxes over MCP (stdio)
        \\
        \\Direct Run, Benchmarks & Utilities:
        \\  run [options]                    Run a VM directly with options
        \\  vz-run                           Boot on Virtualization.framework (lite)
        \\  bench-warm                       Measure warm-restore latency over N trials
        \\  bench-command                    Measure command latency and runtime energy
        \\  bench-host                       Measure macOS CPU, wakeups, memory, I/O, energy
        \\  install-cli                      Install app-bundled CLI symlinks safely
        \\  docker-host                      Manage the shared VZ-backed Docker runtime
        \\  help                             Show this help message
        \\  version                          Show version information
        \\
        \\Examples:
        \\  bobrvm list --json
        \\  bobrvm info "Ubuntu Desktop" --json
        \\  bobrvm start myvm
        \\  bobrvm screenshot myvm -o screen.png --grid
        \\  bobrvm input myvm click 640 400
        \\  bobrvm cp myvm:/etc/os-release ./os-release
        \\  bobrvm snapshot create myvm before-test --quiesced --json
        \\
        \\Run 'bobrvm <command> --help' for command-specific help.
        \\
    ;
    _ = std.c.write(std.posix.STDOUT_FILENO, usage.ptr, usage.len);
}

fn printVersion() void {
    const version = "bobrvm 0.1.0\n";
    _ = std.c.write(std.posix.STDOUT_FILENO, version.ptr, version.len);
}

test "main: parseSubcommand maps all new agent-first subcommands" {
    try std.testing.expectEqual(@as(?Subcommand, .info), parseSubcommand("info"));
    try std.testing.expectEqual(@as(?Subcommand, .stop), parseSubcommand("stop"));
    try std.testing.expectEqual(@as(?Subcommand, .snapshot), parseSubcommand("snapshot"));
    try std.testing.expectEqual(@as(?Subcommand, .snapshot), parseSubcommand("snap"));
    try std.testing.expectEqual(@as(?Subcommand, .screenshot), parseSubcommand("screenshot"));
    try std.testing.expectEqual(@as(?Subcommand, .input), parseSubcommand("input"));
    try std.testing.expectEqual(@as(?Subcommand, .display), parseSubcommand("display"));
    try std.testing.expectEqual(@as(?Subcommand, .cp), parseSubcommand("cp"));
    try std.testing.expectEqual(@as(?Subcommand, null), parseSubcommand("not-a-command"));
}

test "main: parseCtlVerbJson parses --json, --help, and rejects unknown flags" {
    const SliceIter = struct {
        items: []const []const u8,
        idx: usize = 0,
        fn next(self: *@This()) ?[]const u8 {
            if (self.idx >= self.items.len) return null;
            defer self.idx += 1;
            return self.items[self.idx];
        }
    };

    var it1 = SliceIter{ .items = &.{"--json"} };
    try std.testing.expectEqual(@as(?bool, true), try parseCtlVerbJson(&it1));

    var it2 = SliceIter{ .items = &.{} };
    try std.testing.expectEqual(@as(?bool, false), try parseCtlVerbJson(&it2));

    var it3 = SliceIter{ .items = &.{"-h"} };
    try std.testing.expectEqual(@as(?bool, null), try parseCtlVerbJson(&it3));

    var it4 = SliceIter{ .items = &.{"--wat"} };
    try std.testing.expectError(error.InvalidArgument, parseCtlVerbJson(&it4));
}
