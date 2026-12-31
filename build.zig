const std = @import("std");
const builtin = @import("builtin");
const XCFrameworkStep = @import("src/build/XCFrameworkStep.zig");
const XcodebuildStep = @import("src/build/XcodebuildStep.zig");
const Translator = @import("translate_c").Translator;

const GhosttySteps = struct {
    install_root_step: *std.Build.Step,
};

fn environmentVariable(b: *std.Build, key: []const u8) ?[]const u8 {
    return b.graph.environ_map.get(key);
}

fn macosCFlags(b: *std.Build) []const []const u8 {
    const sdk = environmentVariable(b, "SDKROOT") orelse std.mem.trim(
        u8,
        b.run(&.{ "xcrun", "--sdk", "macosx", "--show-sdk-path" }),
        &std.ascii.whitespace,
    );
    return b.dupeStrings(&.{
        "-std=c11",
        b.fmt("-isysroot{s}", .{sdk}),
        b.fmt("-I{s}/usr/include", .{sdk}),
    });
}

/// C headers that Zig sources import as modules, translated for one target.
const CImports = struct {
    p9: *std.Build.Module,
    bobrvm: *std.Build.Module,
    kvm: ?*std.Build.Module,
    alsa: ?*std.Build.Module,

    fn create(
        b: *std.Build,
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        options: struct { alsa: bool },
    ) CImports {
        const dep = b.dependency("translate_c", .{});
        const headers = b.addWriteFiles();
        const is_linux = target.result.os.tag == .linux;
        const p9_h = headers.add("p9.h",
            \\#include <dirent.h>
            \\#include <fcntl.h>
            \\#include <sys/stat.h>
            \\#include <unistd.h>
            \\
        );
        const bobrvm_h = headers.addCopyFile(b.path("include/bobrvm.h"), "bobrvm.h");
        const kvm_h = headers.add("kvm.h",
            \\#undef _FORTIFY_SOURCE
            \\#include <fcntl.h>
            \\#include <linux/kvm.h>
            \\#include <sys/eventfd.h>
            \\#include <sys/ioctl.h>
            \\
        );
        const alsa_h = headers.add("alsa.h",
            \\#undef _FORTIFY_SOURCE
            \\#include <alsa/asoundlib.h>
            \\
        );
        return .{
            .p9 = translate(dep, target, optimize, "p9", p9_h, &.{}),
            .bobrvm = translate(dep, target, optimize, "bobrvm", bobrvm_h, &.{}),
            .kvm = if (is_linux) translate(dep, target, optimize, "kvm", kvm_h, &.{}) else null,
            .alsa = if (is_linux and options.alsa)
                translate(dep, target, optimize, "alsa", alsa_h, &.{.{ .name = "alsa" }})
            else
                null,
        };
    }

    fn translate(
        dep: *std.Build.Dependency,
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        name: []const u8,
        header: std.Build.LazyPath,
        link_system_libs: []const Translator.LinkSystemLib,
    ) *std.Build.Module {
        const translator: Translator = .init(dep, .{
            .name = name,
            .c_source_file = header,
            .target = target,
            .optimize = optimize,
            .link_system_libs = link_system_libs,
        });
        return translator.mod;
    }

    fn addTo(self: CImports, m: *std.Build.Module) void {
        m.addImport("p9_c", self.p9);
        m.addImport("bobrvm_c", self.bobrvm);
        if (self.kvm) |kvm| m.addImport("kvm_c", kvm);
        if (self.alsa) |alsa| m.addImport("alsa_c", alsa);
    }
};

pub fn build(b: *std.Build) !void {
    var target = b.standardTargetOptions(.{});
    if (target.result.os.tag == .macos and builtin.target.os.tag.isDarwin()) {
        target = b.resolveTargetQuery(.{
            .cpu_arch = target.query.cpu_arch orelse builtin.target.cpu.arch,
            .os_tag = .macos,
            .os_version_min = .{ .semver = .{
                .major = 13,
                .minor = 0,
                .patch = 0,
            } },
        });
    }
    const optimize = b.standardOptimizeOption(.{});
    const log_level_default: std.log.Level = switch (optimize) {
        .debug => .debug,
        else => .info,
    };
    const log_level = b.option(
        std.log.Level,
        "log-level",
        "Minimum compiled log level: debug, info, warn, or err",
    ) orelse log_level_default;
    const emit_guest_tools = b.option(
        bool,
        "emit-guest-tools",
        "Build Linux guest integration tools",
    ) orelse false;
    if (emit_guest_tools) {
        addGuestTools(b, target, optimize);
        return;
    }
    // A sandboxed `nix build` sets NIX_BUILD_TOP but not IN_NIX_SHELL;
    // `nix develop` sets both. The sandbox cannot use Apple's Xcode tools,
    // while the development shell can build frameworks for the native app.
    const in_nix_shell = environmentVariable(b, "IN_NIX_SHELL") != null;
    const is_nix_build = environmentVariable(b, "NIX_BUILD_TOP") != null and !in_nix_shell;
    const objc_dependency = if (target.result.os.tag == .macos)
        b.dependency("zig_objc", .{
            .target = target,
            .optimize = optimize,
        })
    else
        null;

    const emit_xcframework = b.option(
        bool,
        "emit-xcframework",
        "Build XCFramework",
    ) orelse false;
    const emit_macos_app = b.option(
        bool,
        "emit-macos-app",
        "Build macOS app via xcodebuild",
    ) orelse false;
    const test_filters = b.option(
        [][]const u8,
        "test-filter",
        "Filter Zig tests by name",
    ) orelse &[0][]const u8{};

    // Keep the primary workflows visible in `zig build --help` regardless of
    // which artifacts the default install emits.
    const run_step = b.step("run", "Build and run the native app");
    const macos_app_step = b.step("macos-app", "Build the macOS app");
    const xcframework_step = b.step("xcframework", "Build BobrvmKit.xcframework");
    var network_helper_install: ?*std.Build.Step = null;
    const ghostty_step = b.step("ghostty-lib", "Build ghostty-vt.xcframework");
    const bare_metal_integration_step = b.step(
        "test-bare-metal",
        "Run the bare-metal SMP integration test",
    );
    const virtqueue_fuzz_step = b.step(
        "test-fuzz-virtqueue",
        "Run split virtqueue property tests",
    );
    const virgl_decoder_fuzz_step = b.step(
        "test-fuzz-virgl-decoder",
        "Run virgl command decoder property tests",
    );
    const agent_protocol_fuzz_step = b.step(
        "test-fuzz-agent-protocol",
        "Run guest agent protocol property tests",
    );
    const snapshot_container_fuzz_step = b.step(
        "test-fuzz-snapshot-container",
        "Run snapshot container property tests",
    );
    const p9_fuzz_step = b.step(
        "test-fuzz-p9",
        "Run 9P request decoder property tests",
    );
    const virtio_mmio_fuzz_step = b.step(
        "test-fuzz-virtio-mmio",
        "Run virtio MMIO transport property tests",
    );
    const pci_fuzz_step = b.step(
        "test-fuzz-pci",
        "Run PCI configuration and transport property tests",
    );
    const gic_fuzz_step = b.step(
        "test-fuzz-gic",
        "Run GIC distributor and redistributor property tests",
    );
    const tgsi_fuzz_step = b.step(
        "test-fuzz-tgsi",
        "Run TGSI parser and emitter property tests",
    );

    // Venus (KosmicKrisp) GPU backend — opt-in. When set, the GPU device routes
    // 3D contexts to virglrenderer(venus); the default build never links it.
    // Needs the macOS-patched virglrenderer (see third_party/build.sh).
    const gpu_venus = b.option(
        bool,
        "gpu-venus",
        "Enable the Venus/KosmicKrisp GPU backend",
    ) orelse false;
    const home = environmentVariable(b, "HOME") orelse "/tmp";
    const default_virgl_prefix = b.fmt("{s}/.local/opt/virgl-upstream", .{home});
    const virgl_prefix = b.option(
        []const u8,
        "virgl-prefix",
        "virglrenderer(venus) install prefix",
    ) orelse default_virgl_prefix;
    const virgl_lib = b.fmt("{s}/lib", .{virgl_prefix});

    const gpu_virglrenderer = b.option(
        bool,
        "gpu-virglrenderer",
        "Back the Linux-host GPU with the system virglrenderer",
    ) orelse false;

    const build_options = b.addOptions();
    build_options.addOption(u2, "log_level", @backingInt(log_level));
    build_options.addOption([:0]const u8, "bundle_id", "com.bobrvm.app");
    build_options.addOption(bool, "gpu_venus", gpu_venus);
    // Consumed by virtio/gpu.zig on Linux hosts; without a definition
    // here the Linux graph cannot even be analyzed.
    build_options.addOption(bool, "gpu_virglrenderer", gpu_virglrenderer);
    // Carried into venus.zig so it can self-configure the render-server binary +
    // KosmicKrisp ICD paths from this install prefix (no manual env needed).
    build_options.addOption([]const u8, "virgl_prefix", virgl_prefix);

    const c_imports = CImports.create(b, target, optimize, .{ .alsa = true });

    // Applies the build_options import and, when venus is enabled, the
    // virglrenderer link, to a module that compiles the GPU device.
    const wireVenus = struct {
        fn apply(
            m: *std.Build.Module,
            opts: *std.Build.Step.Options,
            enabled: bool,
            libdir: []const u8,
        ) void {
            m.addOptions("build_options", opts);
            if (enabled) {
                m.addLibraryPath(.{ .cwd_relative = libdir });
                m.linkSystemLibrary("virglrenderer", .{});
                if (m.resolved_target) |rt| {
                    if (rt.result.os.tag == .macos) {
                        m.addRPathSpecial("@executable_path/../Frameworks");
                        m.addRPathSpecial("@executable_path/../lib");
                    }
                }
                m.addRPath(.{ .cwd_relative = libdir });
            }
        }
    }.apply;

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main_c.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    if (target.result.os.tag == .macos) {
        root_module.addImport("objc", objc_dependency.?.module("objc"));
        if (environmentVariable(b, "SDKROOT")) |sdk| {
            const framework_path = b.fmt("{s}/System/Library/Frameworks", .{sdk});
            const include_path = b.fmt("{s}/usr/include", .{sdk});
            const library_path = b.fmt("{s}/usr/lib", .{sdk});
            root_module.addFrameworkPath(.{ .cwd_relative = framework_path });
            root_module.addSystemIncludePath(.{ .cwd_relative = include_path });
            root_module.addLibraryPath(.{ .cwd_relative = library_path });
        }

        root_module.linkFramework("Hypervisor", .{});
        root_module.linkFramework("Metal", .{});
        root_module.linkFramework("MetalKit", .{});
        root_module.linkFramework("QuartzCore", .{});
        root_module.linkFramework("IOSurface", .{});
        root_module.linkFramework("CoreFoundation", .{});
        root_module.linkFramework("Foundation", .{});
        root_module.linkFramework("AppKit", .{});
        root_module.linkFramework("AudioToolbox", .{});
        root_module.linkFramework("Virtualization", .{});
        root_module.linkSystemLibrary("objc", .{});

        root_module.addCSourceFile(.{
            .file = b.path("src/os/log.c"),
            .flags = macosCFlags(b),
        });
    }

    wireVenus(root_module, build_options, gpu_venus, virgl_lib);
    c_imports.addTo(root_module);

    const lib = b.addLibrary(.{
        .name = "bobrvm",
        .root_module = root_module,
        .linkage = .static,
    });

    if (target.result.os.tag == .macos) b.installArtifact(lib);

    b.installDirectory(.{
        .source_dir = b.path("include"),
        .install_dir = .header,
        .install_subdir = "",
    });

    const cli_module = b.createModule(.{
        .root_source_file = b.path(if (target.result.os.tag == .linux)
            "src/main_linux.zig"
        else
            "src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    if (target.result.os.tag == .macos) {
        cli_module.addImport("objc", objc_dependency.?.module("objc"));
        if (environmentVariable(b, "SDKROOT")) |sdk| {
            const framework_path = b.fmt("{s}/System/Library/Frameworks", .{sdk});
            const include_path = b.fmt("{s}/usr/include", .{sdk});
            const library_path = b.fmt("{s}/usr/lib", .{sdk});
            cli_module.addFrameworkPath(.{ .cwd_relative = framework_path });
            cli_module.addSystemIncludePath(.{ .cwd_relative = include_path });
            cli_module.addLibraryPath(.{ .cwd_relative = library_path });
        }

        cli_module.linkFramework("Hypervisor", .{});
        cli_module.linkFramework("Metal", .{});
        cli_module.linkFramework("QuartzCore", .{});
        cli_module.linkFramework("IOSurface", .{});
        cli_module.linkFramework("CoreFoundation", .{});
        cli_module.linkFramework("Foundation", .{});
        cli_module.linkFramework("AppKit", .{});
        cli_module.linkFramework("AudioToolbox", .{});
        cli_module.linkFramework("Virtualization", .{});
        cli_module.linkSystemLibrary("objc", .{});
        cli_module.linkSystemLibrary("proc", .{});

        cli_module.addCSourceFile(.{
            .file = b.path("src/os/log.c"),
            .flags = macosCFlags(b),
        });
    }

    wireVenus(cli_module, build_options, gpu_venus, virgl_lib);
    c_imports.addTo(cli_module);
    if (target.result.os.tag == .linux) {
        cli_module.linkSystemLibrary("alsa", .{});
        if (gpu_virglrenderer) cli_module.linkSystemLibrary("virglrenderer", .{});
    }

    const cli_exe = b.addExecutable(.{
        .name = "bobrvm",
        .root_module = cli_module,
    });

    const install_cli = b.addInstallArtifact(cli_exe, .{});
    b.getInstallStep().dependOn(&install_cli.step);

    if (target.result.os.tag == .macos) {
        const helper_module = b.createModule(.{
            .root_source_file = b.path("src/network_helper_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        helper_module.addImport("objc", objc_dependency.?.module("objc"));
        helper_module.linkFramework("vmnet", .{});
        helper_module.linkSystemLibrary("objc", .{});
        if (environmentVariable(b, "SDKROOT")) |sdk| {
            helper_module.addFrameworkPath(.{ .cwd_relative = b.fmt("{s}/System/Library/Frameworks", .{sdk}) });
            helper_module.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/usr/lib", .{sdk}) });
        }
        const helper = b.addExecutable(.{ .name = "bobrvm-network-helper", .root_module = helper_module });
        const install_helper = b.addInstallArtifact(helper, .{});
        b.getInstallStep().dependOn(&install_helper.step);
        network_helper_install = &install_helper.step;
        b.step("network-helper", "Build the privileged shared-network helper").dependOn(&install_helper.step);
        const docker_launcher_module = b.createModule(.{
            .root_source_file = b.path("src/docker_launcher_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        const docker_launcher = b.addExecutable(.{
            .name = "bobrvm-docker-launcher",
            .root_module = docker_launcher_module,
        });
        b.installArtifact(docker_launcher);
    }

    if (target.result.os.tag == .linux) {
        const gtk_module = b.createModule(.{
            .root_source_file = b.path("src/main_gtk.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        wireVenus(gtk_module, build_options, gpu_venus, virgl_lib);
        c_imports.addTo(gtk_module);
        gtk_module.linkSystemLibrary("adwaita-1", .{});
        gtk_module.linkSystemLibrary("gtk-4", .{});
        gtk_module.linkSystemLibrary("alsa", .{});
        if (gpu_virglrenderer) gtk_module.linkSystemLibrary("virglrenderer", .{});

        const gtk_exe = b.addExecutable(.{
            .name = "bobrvm-gtk",
            .root_module = gtk_module,
        });
        b.installArtifact(gtk_exe);

        const gtk_run = b.addRunArtifact(gtk_exe);
        gtk_run.step.dependOn(b.getInstallStep());
        gtk_run.addPassthruArgs();
        run_step.dependOn(&gtk_run.step);
    }

    // Code-sign the installed CLI with hypervisor entitlement (macOS only)
    if (target.result.os.tag == .macos and !is_nix_build) {
        // Venus loads ad-hoc-signed third-party dylibs (virglrenderer/KosmicKrisp),
        // so that build needs library validation disabled in addition to the
        // hypervisor entitlement.
        const cli_entitlements = if (gpu_venus) "cli-venus.entitlements" else "cli.entitlements";
        const codesign = b.addSystemCommand(&.{
            "codesign",
            "--sign",
            "-",
            "--entitlements",
            cli_entitlements,
            "--force",
            "zig-out/bin/bobrvm",
        });
        codesign.step.dependOn(&install_cli.step);
        b.getInstallStep().dependOn(&codesign.step);
    }

    const cli_run = b.addRunArtifact(cli_exe);
    cli_run.step.dependOn(b.getInstallStep());
    cli_run.addPassthruArgs();

    const cli_step = b.step("cli", "Run the headless CLI");
    cli_step.dependOn(&cli_run.step);

    // ==========================================================================
    // Venus GPU backend smoke test (macOS): prove the Zig↔virglrenderer(venus)
    // FFI creates a Venus context through the render server. Opt-in via
    // `zig build venus-smoke`; needs the macOS-patched virglrenderer
    // (third_party/build.sh → ~/.local/opt/virgl-upstream) + the KosmicKrisp
    // ICD + vulkan-loader/spirv-tools/libepoxy. See docs/gpu-venus-moltenvk.md.
    // ==========================================================================
    if (target.result.os.tag == .macos) {
        // virgl_prefix / virgl_lib come from the top-level options block. The
        // Venus path needs the macOS-patched virglrenderer built by
        // third_party/build.sh (installs to ~/.local/opt/virgl-upstream).
        const venus_mod = b.createModule(.{
            .root_source_file = b.path("src/gpu/venus.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        venus_mod.addOptions("build_options", build_options);

        const venus_smoke_mod = b.createModule(.{
            .root_source_file = b.path("tools/venus_smoke.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        venus_smoke_mod.addImport("venus", venus_mod);
        venus_smoke_mod.addLibraryPath(.{ .cwd_relative = virgl_lib });
        venus_smoke_mod.linkSystemLibrary("virglrenderer", .{});
        // virglrenderer's own dylib is resolved via this rpath.
        venus_smoke_mod.addRPath(.{ .cwd_relative = virgl_lib });

        const venus_smoke_exe = b.addExecutable(.{
            .name = "venus_smoke",
            .root_module = venus_smoke_mod,
        });

        const install_venus_smoke = b.addInstallArtifact(venus_smoke_exe, .{});

        // Codesign with the Venus entitlements (library validation must be off
        // to load the ad-hoc-signed third-party GPU dylibs).
        const sign_venus_smoke = b.addSystemCommand(&.{
            "codesign", "--sign",                  "-", "--entitlements", "venus.entitlements",
            "--force",  "zig-out/bin/venus_smoke",
        });
        sign_venus_smoke.step.dependOn(&install_venus_smoke.step);

        // Run it. Wire the KosmicKrisp ICD, the render-server binary, and the
        // runtime library path (fixed virglrenderer + loader + spirv + angle).
        const run_venus_smoke = b.addSystemCommand(&.{"zig-out/bin/venus_smoke"});
        run_venus_smoke.setEnvironmentVariable(
            "VK_ICD_FILENAMES",
            b.fmt("{s}/share/vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json", .{virgl_prefix}),
        );
        run_venus_smoke.setEnvironmentVariable(
            "RENDER_SERVER_EXEC_PATH",
            b.fmt("{s}/libexec/virgl_render_server", .{virgl_prefix}),
        );
        run_venus_smoke.setEnvironmentVariable(
            "DYLD_LIBRARY_PATH",
            b.fmt("{s}:/opt/homebrew/opt/vulkan-loader/lib:/opt/homebrew/opt/spirv-tools/lib:" ++
                "/opt/homebrew/opt/angle/lib:/opt/homebrew/lib", .{virgl_lib}),
        );
        run_venus_smoke.step.dependOn(&sign_venus_smoke.step);

        const venus_smoke_step = b.step(
            "venus-smoke",
            "Build+run the Venus host backend smoke test",
        );
        venus_smoke_step.dependOn(&run_venus_smoke.step);

        // Build-and-sign only (no run) — useful where the sandbox blocks the run.
        const venus_smoke_build_step = b.step(
            "venus-smoke-build",
            "Build+sign the Venus smoke test (no run)",
        );
        venus_smoke_build_step.dependOn(&sign_venus_smoke.step);
    }

    // Test module
    const test_module = b.createModule(.{
        .root_source_file = b.path(if (target.result.os.tag == .linux)
            "src/linux_test.zig"
        else
            "src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_module.addIncludePath(b.path("include"));

    // Link frameworks for tests on macOS. Mirror the lib/cli modules so
    // Metal-backed tests (virgl renderer) can create a real device: the
    // SDK library path is what lets -lobjc resolve.
    if (target.result.os.tag == .macos) {
        test_module.addImport("objc", objc_dependency.?.module("objc"));
        if (environmentVariable(b, "SDKROOT")) |sdk| {
            const framework_path = b.fmt("{s}/System/Library/Frameworks", .{sdk});
            const include_path = b.fmt("{s}/usr/include", .{sdk});
            const library_path = b.fmt("{s}/usr/lib", .{sdk});
            test_module.addFrameworkPath(.{ .cwd_relative = framework_path });
            test_module.addSystemIncludePath(.{ .cwd_relative = include_path });
            test_module.addLibraryPath(.{ .cwd_relative = library_path });
        }
        test_module.linkFramework("Hypervisor", .{});
        test_module.linkFramework("Metal", .{});
        test_module.linkFramework("QuartzCore", .{});
        test_module.linkFramework("IOSurface", .{});
        test_module.linkFramework("CoreFoundation", .{});
        test_module.linkFramework("Foundation", .{});
        test_module.linkFramework("AppKit", .{});
        test_module.linkFramework("AudioToolbox", .{});
        test_module.linkFramework("Virtualization", .{});
        test_module.linkSystemLibrary("objc", .{});
        test_module.linkSystemLibrary("proc", .{});
    }

    wireVenus(test_module, build_options, gpu_venus, virgl_lib);
    c_imports.addTo(test_module);

    // Test step
    const main_tests = b.addTest(.{
        .name = "bobrvm-core-tests",
        .root_module = test_module,
        .filters = test_filters,
    });

    const run_tests = b.addRunArtifact(main_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    // Reproducible microbenchmark suite (`zig build bench -Doptimize=ReleaseFast`).
    const bench_lib_module = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    bench_lib_module.addIncludePath(b.path("include"));
    if (target.result.os.tag == .macos) {
        bench_lib_module.addImport("objc", objc_dependency.?.module("objc"));
        if (environmentVariable(b, "SDKROOT")) |sdk| {
            const framework_path = b.fmt("{s}/System/Library/Frameworks", .{sdk});
            const include_path = b.fmt("{s}/usr/include", .{sdk});
            const library_path = b.fmt("{s}/usr/lib", .{sdk});
            bench_lib_module.addFrameworkPath(.{ .cwd_relative = framework_path });
            bench_lib_module.addSystemIncludePath(.{ .cwd_relative = include_path });
            bench_lib_module.addLibraryPath(.{ .cwd_relative = library_path });
        }
        bench_lib_module.linkFramework("Hypervisor", .{});
        bench_lib_module.linkFramework("Metal", .{});
        bench_lib_module.linkFramework("QuartzCore", .{});
        bench_lib_module.linkFramework("IOSurface", .{});
        bench_lib_module.linkFramework("CoreFoundation", .{});
        bench_lib_module.linkFramework("Foundation", .{});
        bench_lib_module.linkFramework("AppKit", .{});
        bench_lib_module.linkFramework("AudioToolbox", .{});
        bench_lib_module.linkFramework("Virtualization", .{});
        bench_lib_module.linkSystemLibrary("objc", .{});
        bench_lib_module.linkSystemLibrary("proc", .{});
    }
    wireVenus(bench_lib_module, build_options, gpu_venus, virgl_lib);
    c_imports.addTo(bench_lib_module);
    if (target.result.os.tag == .linux) {
        bench_lib_module.linkSystemLibrary("alsa", .{});
        if (gpu_virglrenderer) bench_lib_module.linkSystemLibrary("virglrenderer", .{});
    }

    const bench_module = b.createModule(.{
        .root_source_file = b.path("tests/bench_suite.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    bench_module.addImport("bobrvm", bench_lib_module);

    const bench_exe = b.addExecutable(.{
        .name = "bobrvm-bench",
        .root_module = bench_module,
    });
    const bench_step = b.step("bench", "Run the microbenchmark suite");
    if (target.result.os.tag == .macos and !is_nix_build) {
        const install_bench = b.addInstallArtifact(bench_exe, .{});
        const bench_bin: std.Build.LazyPath = .{
            .relative = .{ .base = .install_bin, .sub_path = "bobrvm-bench" },
        };
        const bench_entitlements = if (gpu_venus) "cli-venus.entitlements" else "cli.entitlements";
        const sign_bench = b.addSystemCommand(&.{
            "codesign",
            "--sign",
            "-",
            "--entitlements",
            bench_entitlements,
            "--force",
        });
        sign_bench.addFileArg(bench_bin);
        sign_bench.step.dependOn(&install_bench.step);
        const run_bench = std.Build.Step.Run.create(b, "run bobrvm-bench");
        run_bench.addFileArg(bench_bin);
        run_bench.addPassthruArgs();
        run_bench.step.dependOn(&sign_bench.step);
        bench_step.dependOn(&run_bench.step);
    } else {
        const run_bench = b.addRunArtifact(bench_exe);
        run_bench.addPassthruArgs();
        bench_step.dependOn(&run_bench.step);
    }

    // Semantic analysis of the whole test graph for the Linux host,
    // without linking (macOS-only externs cannot link for that
    // target). This is what catches Linux-only compile rot — code
    // referenced solely by the x86 machine — from a macOS checkout:
    // an unrun addTest defaults to -fno-emit-bin, so this stops after
    // analysis. CI runs `zig build check-linux`.
    const linux_check_module = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = b.resolveTargetQuery(.{
            .cpu_arch = .x86_64,
            .os_tag = .linux,
            .abi = .gnu,
        }),
        .optimize = optimize,
        .link_libc = true,
    });
    linux_check_module.addOptions("build_options", build_options);
    CImports.create(
        b,
        linux_check_module.resolved_target.?,
        optimize,
        .{ .alsa = false },
    ).addTo(linux_check_module);
    const linux_check = b.addTest(.{
        .name = "bobrvm-linux-analysis",
        .root_module = linux_check_module,
    });
    const check_linux_step = b.step(
        "check-linux",
        "Analyze the Linux test graph without linking",
    );
    check_linux_step.dependOn(&linux_check.step);

    if (target.result.os.tag == .macos) {
        const c_api_smoke_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        c_api_smoke_module.addCSourceFile(.{
            .file = b.path("tests/c_api_smoke.c"),
            .flags = &.{"-std=c11"},
        });
        c_api_smoke_module.addIncludePath(b.path("include"));
        c_api_smoke_module.linkLibrary(lib);
        if (gpu_venus) {
            c_api_smoke_module.addLibraryPath(.{ .cwd_relative = virgl_lib });
            c_api_smoke_module.addRPath(.{ .cwd_relative = virgl_lib });
        }
        const sdk = environmentVariable(b, "SDKROOT") orelse std.mem.trim(
            u8,
            b.run(&.{ "xcrun", "--sdk", "macosx", "--show-sdk-path" }),
            &std.ascii.whitespace,
        );
        const framework_path = b.fmt("{s}/System/Library/Frameworks", .{sdk});
        c_api_smoke_module.addFrameworkPath(.{ .cwd_relative = framework_path });
        c_api_smoke_module.addSystemIncludePath(.{
            .cwd_relative = b.fmt("{s}/usr/include", .{sdk}),
        });
        c_api_smoke_module.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/usr/lib", .{sdk}) });

        const c_api_smoke = b.addExecutable(.{
            .name = "c_api_smoke",
            .root_module = c_api_smoke_module,
        });
        const run_c_api_smoke = b.addRunArtifact(c_api_smoke);
        test_step.dependOn(&run_c_api_smoke.step);

        const cli_smoke_module = b.createModule(.{
            .root_source_file = b.path("tests/cli_smoke.zig"),
            .target = target,
            .optimize = optimize,
        });
        const cli_smoke = b.addExecutable(.{
            .name = "cli_smoke",
            .root_module = cli_smoke_module,
        });
        const run_cli_smoke = b.addRunArtifact(cli_smoke);
        run_cli_smoke.addArtifactArg(cli_exe);
        test_step.dependOn(&run_cli_smoke.step);
    }

    const signal_smoke_signal_module = b.createModule(.{
        .root_source_file = b.path("src/os/signal.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const signal_smoke_module = b.createModule(.{
        .root_source_file = b.path("tests/signal_smoke.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    signal_smoke_module.addImport("signal", signal_smoke_signal_module);
    const signal_smoke = b.addExecutable(.{
        .name = "signal_smoke",
        .root_module = signal_smoke_module,
    });
    const run_signal_smoke = b.addRunArtifact(signal_smoke);
    test_step.dependOn(&run_signal_smoke.step);

    const virtqueue_fuzz_module = b.createModule(.{
        .root_source_file = b.path("src/virtqueue_fuzz.zig"),
        .target = target,
        .optimize = optimize,
    });
    const virtqueue_fuzz_tests = b.addTest(.{
        .root_module = virtqueue_fuzz_module,
        .filters = test_filters,
    });
    const run_virtqueue_fuzz_tests = b.addRunArtifact(virtqueue_fuzz_tests);
    test_step.dependOn(&run_virtqueue_fuzz_tests.step);
    virtqueue_fuzz_step.dependOn(&run_virtqueue_fuzz_tests.step);

    const virgl_decoder_fuzz_module = b.createModule(.{
        .root_source_file = b.path("src/virgl_decoder_fuzz.zig"),
        .target = target,
        .optimize = optimize,
    });
    const virgl_decoder_fuzz_tests = b.addTest(.{
        .root_module = virgl_decoder_fuzz_module,
        .filters = test_filters,
    });
    const run_virgl_decoder_fuzz_tests = b.addRunArtifact(virgl_decoder_fuzz_tests);
    test_step.dependOn(&run_virgl_decoder_fuzz_tests.step);
    virgl_decoder_fuzz_step.dependOn(&run_virgl_decoder_fuzz_tests.step);

    const agent_protocol_fuzz_module = b.createModule(.{
        .root_source_file = b.path("src/agent_protocol_fuzz.zig"),
        .target = target,
        .optimize = optimize,
    });
    const agent_protocol_fuzz_tests = b.addTest(.{
        .root_module = agent_protocol_fuzz_module,
        .filters = test_filters,
    });
    const run_agent_protocol_fuzz_tests = b.addRunArtifact(agent_protocol_fuzz_tests);
    test_step.dependOn(&run_agent_protocol_fuzz_tests.step);
    agent_protocol_fuzz_step.dependOn(&run_agent_protocol_fuzz_tests.step);

    const snapshot_container_fuzz_module = b.createModule(.{
        .root_source_file = b.path("src/snapshot_container_fuzz.zig"),
        .target = target,
        .optimize = optimize,
    });
    const snapshot_container_fuzz_tests = b.addTest(.{
        .root_module = snapshot_container_fuzz_module,
        .filters = test_filters,
    });
    const run_snapshot_container_fuzz_tests = b.addRunArtifact(
        snapshot_container_fuzz_tests,
    );
    test_step.dependOn(&run_snapshot_container_fuzz_tests.step);
    snapshot_container_fuzz_step.dependOn(&run_snapshot_container_fuzz_tests.step);

    const p9_fuzz_module = b.createModule(.{
        .root_source_file = b.path("src/p9_fuzz.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_imports.addTo(p9_fuzz_module);
    const p9_fuzz_tests = b.addTest(.{
        .root_module = p9_fuzz_module,
        .filters = test_filters,
    });
    const run_p9_fuzz_tests = b.addRunArtifact(p9_fuzz_tests);
    test_step.dependOn(&run_p9_fuzz_tests.step);
    p9_fuzz_step.dependOn(&run_p9_fuzz_tests.step);

    const virtio_mmio_fuzz_module = b.createModule(.{
        .root_source_file = b.path("src/virtio_mmio_fuzz.zig"),
        .target = target,
        .optimize = optimize,
    });
    const virtio_mmio_fuzz_tests = b.addTest(.{
        .root_module = virtio_mmio_fuzz_module,
        .filters = test_filters,
    });
    const run_virtio_mmio_fuzz_tests = b.addRunArtifact(virtio_mmio_fuzz_tests);
    test_step.dependOn(&run_virtio_mmio_fuzz_tests.step);
    virtio_mmio_fuzz_step.dependOn(&run_virtio_mmio_fuzz_tests.step);

    const pci_fuzz_module = b.createModule(.{
        .root_source_file = b.path("src/pci_fuzz.zig"),
        .target = target,
        .optimize = optimize,
    });
    const pci_fuzz_tests = b.addTest(.{
        .root_module = pci_fuzz_module,
        .filters = test_filters,
    });
    const run_pci_fuzz_tests = b.addRunArtifact(pci_fuzz_tests);
    test_step.dependOn(&run_pci_fuzz_tests.step);
    pci_fuzz_step.dependOn(&run_pci_fuzz_tests.step);

    const gic_fuzz_module = b.createModule(.{
        .root_source_file = b.path("src/gic_fuzz.zig"),
        .target = target,
        .optimize = optimize,
    });
    const gic_fuzz_tests = b.addTest(.{
        .root_module = gic_fuzz_module,
        .filters = test_filters,
    });
    const run_gic_fuzz_tests = b.addRunArtifact(gic_fuzz_tests);
    test_step.dependOn(&run_gic_fuzz_tests.step);
    gic_fuzz_step.dependOn(&run_gic_fuzz_tests.step);

    const tgsi_fuzz_module = b.createModule(.{
        .root_source_file = b.path("src/tgsi_fuzz.zig"),
        .target = target,
        .optimize = optimize,
    });
    const tgsi_fuzz_tests = b.addTest(.{
        .root_module = tgsi_fuzz_module,
        .filters = test_filters,
    });
    const run_tgsi_fuzz_tests = b.addRunArtifact(tgsi_fuzz_tests);
    test_step.dependOn(&run_tgsi_fuzz_tests.step);
    tgsi_fuzz_step.dependOn(&run_tgsi_fuzz_tests.step);

    const test_compile_step = b.step("test-compile", "Compile unit tests without running them");
    test_compile_step.dependOn(&main_tests.step);

    const wayland_test_module = b.createModule(.{
        .root_source_file = b.path("src/guest_tools/wayland.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const wayland_tests = b.addTest(.{
        .name = "bobrvm-wayland-tests",
        .root_module = wayland_test_module,
        .filters = test_filters,
    });
    const run_wayland_tests = b.addRunArtifact(wayland_tests);
    test_step.dependOn(&run_wayland_tests.step);
    test_compile_step.dependOn(&wayland_tests.step);

    const guest_protocol_test_module = b.createModule(.{
        .root_source_file = b.path("src/guest_protocol.zig"),
        .target = target,
        .optimize = optimize,
    });
    const guest_agent_test_module = b.createModule(.{
        .root_source_file = b.path("src/guest_tools/agentd.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    guest_agent_test_module.addImport("guest_protocol", guest_protocol_test_module);
    const guest_agent_tests = b.addTest(.{
        .root_module = guest_agent_test_module,
        .filters = test_filters,
    });
    const run_guest_agent_tests = b.addRunArtifact(guest_agent_tests);
    test_step.dependOn(&run_guest_agent_tests.step);

    const fprint_transport_test_module = b.createModule(.{
        .root_source_file = b.path("src/guest_tools/fprint_transport.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const fprint_transport_tests = b.addTest(.{
        .name = "bobrvm-fprint-transport-tests",
        .root_module = fprint_transport_test_module,
        .filters = test_filters,
    });
    const run_fprint_transport_tests = b.addRunArtifact(fprint_transport_tests);
    test_step.dependOn(&run_fprint_transport_tests.step);
    test_compile_step.dependOn(&fprint_transport_tests.step);

    // ==========================================================================
    // Integration test: bare-metal ARM64 test binary (pure assembly)
    // ==========================================================================
    const bare_metal_target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .freestanding,
        .abi = .none,
    });

    const bare_metal_module = b.createModule(.{
        .target = bare_metal_target,
        .optimize = .small,
    });

    // Pure assembly test
    bare_metal_module.addAssemblyFile(b.path("tests/integration/bare_metal/test.S"));

    const bare_metal_test = b.addExecutable(.{
        .name = "bare_metal_test",
        .root_module = bare_metal_module,
    });
    bare_metal_test.setLinkerScript(b.path("tests/integration/bare_metal/link.ld"));

    // Extract raw binary from ELF
    const bare_metal_bin = bare_metal_test.addObjCopy(.{
        .format = .binary,
    });

    // Install the binary
    const install_bare_metal = b.addInstallFile(
        bare_metal_bin.getOutput(),
        "test/bare_metal_test.bin",
    );

    const bare_metal_step = b.step("bare-metal-test", "Build bare-metal ARM64 test binary");
    bare_metal_step.dependOn(&install_bare_metal.step);

    if (target.result.os.tag == .macos and !is_nix_build) {
        const run_bare_metal = b.addSystemCommand(&.{
            "bash",
            "tests/integration/bare_metal/test.sh",
        });
        run_bare_metal.addFileInput(b.path("tests/integration/bare_metal/test.sh"));
        run_bare_metal.step.dependOn(b.getInstallStep());
        run_bare_metal.step.dependOn(&install_bare_metal.step);
        bare_metal_integration_step.dependOn(&run_bare_metal.step);
    } else if (target.result.os.tag == .macos) {
        bare_metal_integration_step.dependOn(
            &b.addFail("bare-metal integration requires nix develop or native macOS").step,
        );
    } else {
        bare_metal_integration_step.dependOn(
            &b.addFail("bare-metal integration requires macOS Hypervisor.framework").step,
        );
    }

    // Register native Apple workflows only when their SDK discovery and Xcode
    // processes can run. The steps remain visible in sandboxed Nix builds, but
    // their Ghostty dependency must not be instantiated while building the
    // portable Zig artifacts.
    if (target.result.os.tag == .macos and !is_nix_build) {
        const xcframework = XCFrameworkStep.create(b, lib);
        xcframework_step.dependOn(xcframework.step);
        // Xcode copies zig-out/bin/bobrvm-network-helper as an app resource.
        // Keep it on the xcframework path so CI/frameworks builds produce it
        // even when macos-app / install is skipped.
        xcframework_step.dependOn(network_helper_install.?);

        const ghostty_steps = addGhosttySteps(b, optimize);
        ghostty_step.dependOn(ghostty_steps.install_root_step);

        if (emit_xcframework) {
            b.default_step.dependOn(xcframework.step);
            b.default_step.dependOn(ghostty_steps.install_root_step);
        }

        const xcodebuild = XcodebuildStep.create(b, xcframework, optimize, .{
            .gpu_venus = gpu_venus,
            .virgl_prefix = virgl_prefix,
        });
        xcodebuild.build.step.dependOn(ghostty_steps.install_root_step);
        xcodebuild.build.step.dependOn(network_helper_install.?);
        macos_app_step.dependOn(&xcodebuild.build.step);
        if (emit_macos_app) b.default_step.dependOn(macos_app_step);

        // Run the signed Xcode product directly so stderr remains visible.
        const run_cmd = std.Build.Step.Run.create(b, "run Bobrvm");
        run_cmd.addFileArg(xcodebuild.app_executable);
        run_cmd.setEnvironmentVariable("BOBRVM_LOG", "stderr,macos");
        run_cmd.step.dependOn(&xcodebuild.build.step);
        run_cmd.addPassthruArgs();
        run_step.dependOn(&run_cmd.step);
    } else if (target.result.os.tag == .macos) {
        const message = "native Apple workflows require nix develop or Xcode";
        run_step.dependOn(&b.addFail(message).step);
        macos_app_step.dependOn(&b.addFail(message).step);
        xcframework_step.dependOn(&b.addFail(message).step);
        ghostty_step.dependOn(&b.addFail(message).step);
        if (emit_xcframework) b.default_step.dependOn(xcframework_step);
        if (emit_macos_app) b.default_step.dependOn(macos_app_step);
    } else if (target.result.os.tag == .linux) {
        macos_app_step.dependOn(&b.addFail("the macOS app can only build on macOS").step);
        xcframework_step.dependOn(&b.addFail("BobrvmKit.xcframework requires macOS").step);
        ghostty_step.dependOn(&b.addFail("GhosttyKit.xcframework requires macOS").step);
    } else {
        run_step.dependOn(&b.addFail("the native app is only available on macOS and Linux").step);
        macos_app_step.dependOn(&b.addFail("the macOS app can only build on macOS").step);
        xcframework_step.dependOn(&b.addFail("BobrvmKit.xcframework requires macOS").step);
        ghostty_step.dependOn(&b.addFail("ghostty-vt.xcframework requires macOS").step);
    }
}

fn addGuestTools(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) void {
    if (target.result.os.tag != .linux) {
        std.debug.panic("guest tools require a Linux target", .{});
    }
    const tools = .{
        .{ "bobrvm-agentd", "src/guest_tools/agentd.zig" },
        .{ "bobrvm-docker-proxy", "src/guest_tools/docker_proxy.zig" },
        .{ "bobrvm-session-agent", "src/guest_tools/session_agent.zig" },
        .{ "bobrvm-toolbox", "src/guest_tools/toolbox.zig" },
    };
    const socket_copy_module = b.createModule(.{
        .root_source_file = b.path("src/net/socket_copy.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const protocol_module = b.createModule(.{
        .root_source_file = b.path("src/guest_protocol.zig"),
        .target = target,
        .optimize = optimize,
    });
    const wayland_module = b.createModule(.{
        .root_source_file = b.path("src/guest_tools/wayland.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const fprint_transport_module = b.createModule(.{
        .root_source_file = b.path("src/guest_tools/fprint_transport.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const fprint_transport = b.addLibrary(.{
        .name = "bobrvm-fprint-transport",
        .root_module = fprint_transport_module,
        .linkage = .static,
    });
    b.installArtifact(fprint_transport);
    b.installFile(
        "pkg/libfprint-bobrvm/bobrvm_transport.h",
        "include/bobrvm_transport.h",
    );
    inline for (tools) |tool| {
        const module = b.createModule(.{
            .root_source_file = b.path(tool[1]),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        if (std.mem.eql(u8, tool[0], "bobrvm-agentd") or
            std.mem.eql(u8, tool[0], "bobrvm-session-agent"))
        {
            module.addImport("guest_protocol", protocol_module);
        }
        if (std.mem.eql(u8, tool[0], "bobrvm-docker-proxy")) {
            module.addImport("socket_copy", socket_copy_module);
        }
        if (std.mem.eql(u8, tool[0], "bobrvm-session-agent")) {
            module.addImport("wayland_client", wayland_module);
        }
        const executable = b.addExecutable(.{
            .name = tool[0],
            .root_module = module,
        });
        b.installArtifact(executable);
    }
}

fn addGhosttySteps(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
) GhosttySteps {
    const ghostty_dep = b.dependency("ghostty", .{ .@"version-string" = "0.0.0" });

    // libghostty-vt only: escape-sequence parsing and terminal state, without
    // the Ghostty application runtime, its configuration loading, or its
    // renderer. Bobrvm draws the cell grid itself; see
    // macos/Sources/Bobrvm/TerminalView.swift.
    //
    // In lib-vt mode the xcframework is always a macOS universal binary plus a
    // slice per installed Apple SDK, so -Dxcframework-target does not apply.
    const ghostty_cmd = b.addSystemCommand(&.{
        "zig",
        "build",
        "-Demit-lib-vt=true",
        "-Demit-xcframework=true",
        "-Dversion-string=0.0.0",
        b.fmt("-Doptimize={s}", .{@tagName(optimize)}),
    });
    if (environmentVariable(b, "BOBRVM_ZIG_SYSTEM_PACKAGE_DIR")) |dir| {
        ghostty_cmd.addArgs(&.{ "--system", dir });
    }
    ghostty_cmd.setCwd(ghostty_dep.path("."));
    // This is a nested Zig build. Sharing the parent's local cache can reuse
    // successful step metadata without materializing Ghostty's output.
    ghostty_cmd.addArg("--cache-dir");
    ghostty_cmd.addDirectoryArg(b.path(".zig-cache/ghostty"));
    ghostty_cmd.expectExitCode(0);
    ghostty_cmd.addFileInput(ghostty_dep.path("build.zig"));
    ghostty_cmd.addFileInput(ghostty_dep.path("build.zig.zon"));
    ghostty_cmd.addFileInput(ghostty_dep.path("include/ghostty/vt.h"));

    const ghostty_install = b.addInstallDirectory(.{
        .source_dir = ghostty_dep.path("zig-out/lib/ghostty-vt.xcframework"),
        .install_dir = .prefix,
        .install_subdir = "ghostty-vt.xcframework",
    });
    ghostty_install.step.dependOn(&ghostty_cmd.step);

    return .{ .install_root_step = &ghostty_install.step };
}
