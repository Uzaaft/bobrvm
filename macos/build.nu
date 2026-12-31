#!/usr/bin/env nu

# Build the Zig frameworks before running Xcode with a clean environment so
# Nix compiler and linker overrides cannot interfere with Xcode's toolchain.

def venus-runtime-paths [
    virgl_prefix: path
] {
    let homebrew_prefix = if ("/opt/homebrew/opt/vulkan-loader/lib/libvulkan.1.dylib" | path exists) {
        "/opt/homebrew"
    } else {
        "/usr/local"
    }
    {
        virgl_dylib: ($virgl_prefix | path join "lib/libvirglrenderer.1.dylib")
        render_server: ($virgl_prefix | path join "libexec/virgl_render_server")
        epoxy_dylib: ($homebrew_prefix | path join "opt/libepoxy/lib/libepoxy.0.dylib")
        vulkan_dylib: ($homebrew_prefix | path join "opt/vulkan-loader/lib/libvulkan.1.dylib")
        spirv_dylib: ($homebrew_prefix | path join "opt/spirv-tools/lib/libSPIRV-Tools.dylib")
        kosmickrisp_dylib: ($homebrew_prefix | path join "lib/libvulkan_kosmickrisp.dylib")
    }
}

def venus-runtime-available [
    paths: record
] {
    ($paths.virgl_dylib | path exists)
        and ($paths.render_server | path exists)
        and ($paths.epoxy_dylib | path exists)
        and ($paths.vulkan_dylib | path exists)
        and ($paths.spirv_dylib | path exists)
        and ($paths.kosmickrisp_dylib | path exists)
}

def prepare-frameworks [
    repo_root: path
    optimize: string
    use_venus: bool
    virgl_prefix: path
] {
    cd $repo_root
    mut args = [
        "build"
        "xcframework"
        "ghostty-lib"
        "network-helper"
        "-Demit-macos-app=false"
        $"-Doptimize=($optimize)"
    ]
    if $use_venus {
        $args = ($args | append ["-Dgpu-venus=true", $"-Dvirgl-prefix=($virgl_prefix)"])
    }
    ^zig ...$args
    if $env.LAST_EXIT_CODE != 0 {
        exit $env.LAST_EXIT_CODE
    }
}

def find-dylib-dep [
    binary: path
    basename: string
] {
    let matches = (^otool -L $binary
        | lines
        | skip 1
        | each { |line| $line | str trim | split row " " | first }
        | where { |dep| ($dep | str ends-with $basename) })
    if ($matches | is-empty) { null } else { $matches | first }
}

def bundle-venus [
    app_bundle: path
    entitlements: path
    configuration: string
    paths: record
] {
    let frameworks_dir = ($app_bundle | path join "Contents/Frameworks")
    let helpers_dir = ($app_bundle | path join "Contents/Helpers")
    let icd_dir = ($app_bundle | path join "Contents/Resources/vulkan/icd.d")
    let app_exec = ($app_bundle | path join "Contents/MacOS/Bobrvm")

    mkdir $frameworks_dir $helpers_dir $icd_dir

    let dst_virgl = ($frameworks_dir | path join "libvirglrenderer.1.dylib")
    let dst_epoxy = ($frameworks_dir | path join "libepoxy.0.dylib")
    let dst_vulkan = ($frameworks_dir | path join "libvulkan.1.dylib")
    let dst_spirv = ($frameworks_dir | path join "libSPIRV-Tools.dylib")
    let dst_kk = ($frameworks_dir | path join "libvulkan_kosmickrisp.dylib")
    let dst_server = ($helpers_dir | path join "virgl_render_server")

    ^cp -fL $paths.virgl_dylib $dst_virgl
    ^cp -fL $paths.epoxy_dylib $dst_epoxy
    ^cp -fL $paths.vulkan_dylib $dst_vulkan
    ^cp -fL $paths.spirv_dylib $dst_spirv
    ^cp -fL $paths.kosmickrisp_dylib $dst_kk
    ^cp -fL $paths.render_server $dst_server

    ^chmod u+w $dst_virgl $dst_epoxy $dst_vulkan $dst_spirv $dst_kk $dst_server
    ^chmod u+x $dst_server

    ^install_name_tool -id "@rpath/libvirglrenderer.1.dylib" $dst_virgl
    let epoxy_dep = (find-dylib-dep $dst_virgl "libepoxy.0.dylib")
    if $epoxy_dep != null {
        ^install_name_tool -change $epoxy_dep "@loader_path/libepoxy.0.dylib" $dst_virgl
    }

    ^install_name_tool -id "@rpath/libepoxy.0.dylib" $dst_epoxy
    ^install_name_tool -id "@rpath/libvulkan.1.dylib" $dst_vulkan
    ^install_name_tool -id "@rpath/libSPIRV-Tools.dylib" $dst_spirv

    ^install_name_tool -id "@rpath/libvulkan_kosmickrisp.dylib" $dst_kk
    let spirv_dep = (find-dylib-dep $dst_kk "libSPIRV-Tools.dylib")
    if $spirv_dep != null {
        ^install_name_tool -change $spirv_dep "@loader_path/libSPIRV-Tools.dylib" $dst_kk
    }

    let server_rpaths = (^otool -l $dst_server)
    if not ($server_rpaths | str contains "@loader_path/../Frameworks") {
        ^install_name_tool -add_rpath "@loader_path/../Frameworks" $dst_server
    }

    let app_virgl_dep = (find-dylib-dep $app_exec "libvirglrenderer.1.dylib")
    if $app_virgl_dep != null and $app_virgl_dep != "@rpath/libvirglrenderer.1.dylib" {
        ^install_name_tool -change $app_virgl_dep "@rpath/libvirglrenderer.1.dylib" $app_exec
    }

    let icd_json = '{
    "ICD": {
        "api_version": "1.4.354",
        "library_path": "../../../Frameworks/libvulkan_kosmickrisp.dylib"
    },
    "file_format_version": "1.0.1"
}
'
    $icd_json | save --force ($icd_dir | path join "kosmickrisp_mesa_icd.aarch64.json")

    for dylib in [$dst_epoxy, $dst_spirv, $dst_vulkan, $dst_kk, $dst_virgl] {
        ^codesign --force --sign - $dylib
    }
    ^codesign --force --sign - $dst_server

    mut sign_args = ["--force", "--sign", "-", "--entitlements", $entitlements]
    if $configuration == "Release" {
        $sign_args = ($sign_args | append ["--options", "runtime"])
    }
    ^codesign ...$sign_args $app_bundle
}

def main [
    --scheme: string = "Bobrvm"        # Xcode scheme
    --configuration: string = "Debug"  # Build configuration (Debug or Release)
    --action: string = "build"         # xcodebuild action (build, test, clean, etc.)
    --skip-dependencies                 # Zig already prepared the XCFrameworks
    --venus                            # Enable and bundle the Venus/KosmicKrisp GPU stack
    --no-venus                         # Disable Venus even if host libraries are present
    --virgl-prefix: string = ""        # virglrenderer(venus) install prefix
] {
    if $venus and $no_venus {
        error make {
            msg: "--venus and --no-venus are mutually exclusive"
        }
    }

    let repo_root = ($env.FILE_PWD | path dirname)
    let project = ($env.FILE_PWD | path join "Bobrvm.xcodeproj")
    let entitlements = ($env.FILE_PWD | path join "Bobrvm.entitlements")
    let build_dir = ($env.FILE_PWD | path join "build")
    let xcode_cache = ($env.HOME |
        path join "Library/Developer/Xcode/DerivedData/CompilationCache.noindex")
    let optimize = match $configuration {
        "Debug" => "Debug"
        "Release" => "ReleaseFast"
        _ => {
            error make {
                msg: $"unsupported build configuration: ($configuration)"
                help: "expected Debug or Release"
            }
        }
    }

    let resolved_virgl_prefix = if ($virgl_prefix | is-empty) {
        $env.HOME | path join ".local/opt/virgl-upstream"
    } else {
        $virgl_prefix
    }
    let venus_paths = (venus-runtime-paths $resolved_virgl_prefix)
    let venus_available = (venus-runtime-available $venus_paths)
    let use_venus = if $venus {
        if not $venus_available {
            error make {
                msg: $"--venus requested but required runtime files are missing under ($resolved_virgl_prefix) or Homebrew"
                help: "run third_party/build.sh and install vulkan-loader, spirv-tools, and libepoxy"
            }
        }
        true
    } else if $no_venus {
        false
    } else {
        $venus_available
    }

    if ($action != "clean") and (not $skip_dependencies) {
        prepare-frameworks $repo_root $optimize $use_venus $resolved_virgl_prefix
    }

    mut xcode_args = [
        -project $project
        -scheme $scheme
        -configuration $configuration
        $"SYMROOT=($build_dir)"
        CODE_SIGNING_ALLOWED=YES
        ONLY_ACTIVE_ARCH=YES
        $"COMPILATION_CACHE_CAS_PATH=($xcode_cache)"
        COMPILATION_CACHE_KEEP_CAS_DIRECTORY=YES
    ]
    if $use_venus {
        let virgl_lib = ($resolved_virgl_prefix | path join "lib")
        $xcode_args = ($xcode_args | append $"OTHER_LDFLAGS=$\(inherited) -framework Carbon -lc++ -L($virgl_lib) -lvirglrenderer")
    }
    $xcode_args = ($xcode_args | append $action)

    (^env -i
        $"HOME=($env.HOME)"
        "PATH=/usr/bin:/bin:/usr/sbin:/sbin"
        xcodebuild
        ...$xcode_args)
    if $env.LAST_EXIT_CODE != 0 {
        exit $env.LAST_EXIT_CODE
    }

    if $use_venus and ($action == "build") and ($scheme == "Bobrvm") {
        let app_bundle = ($build_dir | path join $configuration "Bobrvm.app")
        bundle-venus $app_bundle $entitlements $configuration $venus_paths
    }
}
