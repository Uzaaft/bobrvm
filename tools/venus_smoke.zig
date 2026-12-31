//! Smoke test for the Zig↔virglrenderer Venus bindings.
//!
//! `zig build venus-smoke` configures the required renderer and Vulkan paths.
//! Sandboxed shells may need LLDB because the sandbox can kill virglrenderer's
//! initializer before `main`.

const std = @import("std");
const venus = @import("venus");

pub fn main() !void {
    const host = venus.ensureHost() orelse {
        std.debug.print("venus init FAILED (host unavailable)\n", .{});
        std.process.exit(1);
    };
    defer venus.deinitHost();

    const v = host.getCapset(venus.CAPSET_VENUS);
    const v1 = host.getCapset(venus.CAPSET_VIRGL);
    const v2 = host.getCapset(venus.CAPSET_VIRGL2);
    std.debug.print("venus init OK\n", .{});
    std.debug.print("  VIRGL  capset: max_ver={d} max_size={d} -> {s}\n", .{ v1.max_ver, v1.max_size, if (v1.present()) "PRESENT" else "absent" });
    std.debug.print("  VIRGL2 capset: max_ver={d} max_size={d} -> {s}\n", .{ v2.max_ver, v2.max_size, if (v2.present()) "PRESENT" else "absent" });
    std.debug.print("  VENUS  capset: max_ver={d} max_size={d} -> {s}\n", .{ v.max_ver, v.max_size, if (v.present()) "PRESENT" else "absent" });

    if (!v.present()) {
        std.debug.print("venus-smoke: VENUS capset absent — venus not enabled in this virglrenderer\n", .{});
        std.process.exit(2);
    }

    // These are the first two operations issued by a guest.
    var caps: [4096]u8 = undefined;
    host.fillCaps(venus.CAPSET_VENUS, v.max_ver, caps[0..v.max_size]);
    std.debug.print("  fill_caps(VENUS, ver={d}) wrote {d} bytes; head={x:0>2}{x:0>2}{x:0>2}{x:0>2}\n", .{ v.max_ver, v.max_size, caps[0], caps[1], caps[2], caps[3] });

    const FenceProbe = struct {
        seen: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        last_fence: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

        fn onFence(userdata: ?*anyopaque, ev: venus.FenceEvent) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.last_fence.store(ev.fence_id, .release);
            _ = self.seen.fetchAdd(1, .release);
        }
    };

    var probe = FenceProbe{};
    const slot = venus.registerFenceListener(FenceProbe.onFence, &probe) orelse {
        std.debug.print("registerFenceListener FAILED\n", .{});
        std.process.exit(4);
    };
    defer venus.unregisterFenceListener(slot);

    host.createVenusContext(1) catch |e| {
        std.debug.print("createVenusContext FAILED: {s}\n", .{@errorName(e)});
        std.process.exit(3);
    };
    std.debug.print("  createVenusContext(1) OK\n", .{});

    host.createContextFence(1, 0, 0, 42) catch |e| {
        std.debug.print("createContextFence FAILED: {s}\n", .{@errorName(e)});
        std.process.exit(5);
    };
    var attempts: u32 = 0;
    while (probe.seen.load(.acquire) == 0 and attempts < 100) : (attempts += 1) {
        host.contextPoll(1);
        host.poll();
        if (probe.seen.load(.acquire) > 0) break;
        var ts = std.c.timespec{ .sec = 0, .nsec = 1_000_000 };
        _ = std.c.nanosleep(&ts, null);
    }
    const seen = probe.seen.load(.acquire);
    const last = probe.last_fence.load(.acquire);
    std.debug.print("  contextFence(42) retired: seen={d} last={d} attempts={d}\n", .{ seen, last, attempts });
    if (seen == 0 or last != 42) {
        std.debug.print("contextFence(42) did not retire!\n", .{});
        std.process.exit(9);
    }

    host.destroyContext(1);
    std.debug.print("  destroyContext(1) OK\n", .{});

    // Verify safe multi-cycle lifecycle (nested acquire + full teardown + re-init).
    const host_nested = venus.acquireHost() orelse {
        std.debug.print("nested acquireHost FAILED\n", .{});
        std.process.exit(6);
    };
    _ = host_nested;
    venus.releaseHost();
    venus.deinitHost();

    const host2 = venus.acquireHost() orelse {
        std.debug.print("second-cycle acquireHost FAILED\n", .{});
        std.process.exit(7);
    };
    host2.createVenusContext(2) catch |e| {
        std.debug.print("second-cycle createVenusContext FAILED: {s}\n", .{@errorName(e)});
        std.process.exit(8);
    };
    host2.destroyContext(2);
    std.debug.print("  second-cycle re-init OK\n", .{});

    std.debug.print("venus-smoke ok\n", .{});
}
