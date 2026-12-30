//! XCFramework generation step.
//!
//! Creates macos/BobrvmKit.xcframework from the static library and headers.

const XCFrameworkStep = @This();

const std = @import("std");
const Step = std.Build.Step;
const RunStep = std.Build.Step.Run;

step: *Step,

pub fn create(b: *std.Build, lib: *Step.Compile) *XCFrameworkStep {
    const output_path = "macos/BobrvmKit.xcframework";

    // Zig archives Mach-O members at four-byte boundaries, while Apple's
    // linker requires eight-byte alignment. Repack the emitted objects with
    // Apple's libtool before placing the library in the XCFramework.
    const repack = RunStep.create(b, "repack libbobrvm");
    repack.addFileArg(b.path("tools/repack-static-library.sh"));
    repack.addArtifactArg2(lib, .{});
    const repacked_lib = repack.addOutputFileArg("libbobrvm.a");

    // xcodebuild refuses to overwrite an existing xcframework.
    const delete = RunStep.create(b, "delete BobrvmKit.xcframework");
    delete.has_side_effects = true;
    delete.addArgs(&.{ "rm", "-rf", output_path });

    const run = RunStep.create(b, "xcframework");
    run.has_side_effects = true;
    run.addArgs(&.{ "xcodebuild", "-create-xcframework", "-library" });
    run.addFileArg(repacked_lib);
    run.addArg("-headers");
    run.addDirectoryArg(b.path("include"));
    run.addArgs(&.{ "-output", output_path });
    run.expectExitCode(0);
    run.step.dependOn(&delete.step);

    const self = b.allocator.create(XCFrameworkStep) catch @panic("OOM");
    self.* = .{ .step = &run.step };
    return self;
}
