//! Builds the native macOS app after its Zig XCFramework is ready.

const XcodebuildStep = @This();

const std = @import("std");
const RunStep = std.Build.Step.Run;
const XCFrameworkStep = @import("XCFrameworkStep.zig");

build: *RunStep,
app_executable: std.Build.LazyPath,

pub const Configuration = enum {
    Debug,
    Release,

    pub fn toString(self: Configuration) []const u8 {
        return switch (self) {
            .Debug => "Debug",
            .Release => "Release",
        };
    }
};

pub const Options = struct {
    gpu_venus: bool = false,
    virgl_prefix: []const u8 = "",
};

pub fn create(
    b: *std.Build,
    xcframework: *XCFrameworkStep,
    optimize: std.builtin.OptimizeMode,
    options: Options,
) *XcodebuildStep {
    const configuration: Configuration = switch (optimize) {
        .debug => .Debug,
        else => .Release,
    };
    const build_step = RunStep.create(b, "macos/build.nu");
    build_step.has_side_effects = true;
    build_step.addFileArg(b.path("macos/build.nu"));
    build_step.addArgs(&.{
        "--configuration",
        configuration.toString(),
        "--skip-dependencies",
    });
    if (options.gpu_venus) {
        build_step.addArgs(&.{
            "--venus",
            "--virgl-prefix",
            options.virgl_prefix,
        });
    } else {
        build_step.addArg("--no-venus");
    }
    build_step.expectExitCode(0);
    build_step.step.dependOn(xcframework.step);

    const self = b.allocator.create(XcodebuildStep) catch @panic("OOM");
    self.* = .{
        .build = build_step,
        .app_executable = b.path(b.fmt(
            "macos/build/{s}/Bobrvm.app/Contents/MacOS/Bobrvm",
            .{configuration.toString()},
        )),
    };

    return self;
}
