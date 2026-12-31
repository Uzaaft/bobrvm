#!/bin/sh
# Self-contained Linux guest setup script for Bobrvm.
#
# Installs and enables:
#   - qemu-guest-agent (graceful shutdown, IP discovery, filesystem trim/quiesce)
#   - spice-vdagent (clipboard integration on graphical sessions)
#   - automatic host shared-folder mount at /mnt/shared (virtio-fs or virtio-9p)
#   - optional 16 KiB Venus blob-alignment LD_PRELOAD shim on 4 KiB-page guests
#     running Mesa >= 25.2 on Apple Silicon hosts
#
# Usage:
#   sudo sh install-guest-tools.sh [--background] [--headless|--desktop]
#       [--venus-shim] [--shared-mount /mnt/shared]
set -eu

SHARED_MOUNT="${BOBRVM_SHARED_MOUNT:-/mnt/shared}"
INSTALL_VENUS_SHIM="${BOBRVM_VENUS_SHIM:-0}"
INSTALL_DESKTOP="${BOBRVM_DESKTOP:-auto}"
RUN_BACKGROUND="${BOBRVM_BACKGROUND:-0}"
PACKAGES_ONLY=0
LOG_FILE="${BOBRVM_GUEST_TOOLS_LOG:-/var/log/bobrvm-guest-tools.log}"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --venus-shim)
            INSTALL_VENUS_SHIM=1
            ;;
        --desktop)
            INSTALL_DESKTOP=1
            ;;
        --headless)
            INSTALL_DESKTOP=0
            ;;
        --background)
            RUN_BACKGROUND=1
            ;;
        --packages-only)
            PACKAGES_ONLY=1
            ;;
        --log-file)
            shift
            if [ "$#" -gt 0 ]; then
                LOG_FILE="$1"
            fi
            ;;
        --shared-mount)
            shift
            if [ "$#" -gt 0 ]; then
                SHARED_MOUNT="$1"
            fi
            ;;
        --help|-h)
            cat <<'EOF'
Usage: install-guest-tools.sh [options]
  --background           Run local setup synchronously, detach package & shim installs
  --packages-only        Run only package installs and optional Venus shim build
  --log-file <path>      Log file for detached setup (default: /var/log/bobrvm-guest-tools.log)
  --venus-shim           Build and install 16 KiB Venus alignment shim (4K-page guests)
  --desktop              Install graphical session tools (spice-vdagent)
  --headless             Skip desktop-only packages
  --shared-mount <path>  Mount point for host shared folder (default: /mnt/shared)
EOF
            exit 0
            ;;
    esac
    shift
done

log() {
    printf '[bobrvm-guest-tools] %s\n' "$*"
}

has_cmd() {
    command -v "$1" >/dev/null 2>&1
}

is_desktop_guest() {
    if [ "$INSTALL_DESKTOP" = "1" ]; then
        return 0
    fi
    if [ "$INSTALL_DESKTOP" = "0" ]; then
        return 1
    fi
    if [ -n "${WAYLAND_DISPLAY:-}" ] || [ -n "${DISPLAY:-}" ] ||
        [ -d /usr/share/wayland-sessions ] || [ -d /usr/share/xsessions ]; then
        return 0
    fi
    return 1
}

enable_service() {
    svc="$1"
    if has_cmd systemctl && [ -d /run/systemd/system ]; then
        if [ ! -e "/usr/lib/systemd/system/${svc}.service" ] &&
            [ ! -e "/lib/systemd/system/${svc}.service" ] &&
            [ ! -e "/etc/systemd/system/${svc}.service" ]; then
            return 1
        fi
        # Never block on the active boot transaction (avoids 90s cloud-final deadlock).
        systemctl enable "$svc" >/dev/null 2>&1 || true
        systemctl start --no-block "$svc" >/dev/null 2>&1 || true
        return 0
    elif has_cmd rc-update; then
        if [ ! -x "/etc/init.d/${svc}" ]; then
            return 1
        fi
        rc-update add "$svc" default >/dev/null 2>&1 || true
        rc-service "$svc" start >/dev/null 2>&1 || true
        return 0
    fi
    return 0
}

configure_alpine_doas() {
    if has_cmd doas || [ -d /etc/doas.d ]; then
        mkdir -p /etc/doas.d
        printf 'permit nopass :wheel\n' >/etc/doas.d/bobrvm.conf
        chmod 0640 /etc/doas.d/bobrvm.conf || true
    fi
}

install_packages() {
    if [ -f /etc/NIXOS ]; then
        log "NixOS detected: enable services.qemuGuest.enable = true; in configuration.nix"
        return 0
    fi

    desktop_wanted=0
    if is_desktop_guest; then
        desktop_wanted=1
    fi

    if has_cmd qemu-ga && { [ "$desktop_wanted" != "1" ] || has_cmd spice-vdagentd; }; then
        if ! has_cmd apk || has_cmd sudo || has_cmd doas; then
            log "Guest tools already installed; enabling services"
            enable_service qemu-guest-agent || true
            if [ "$desktop_wanted" = "1" ]; then
                enable_service spice-vdagentd || enable_service spice-vdagent || true
            fi
            return 0
        fi
    fi

    if has_cmd apt-get; then
        log "Detected apt package manager"
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq || true
        pkgs="qemu-guest-agent"
        if [ "$desktop_wanted" = "1" ]; then
            pkgs="$pkgs spice-vdagent"
        fi
        apt-get install -y -qq $pkgs || apt-get install -y -qq qemu-guest-agent || true
        enable_service qemu-guest-agent || true
        if [ "$desktop_wanted" = "1" ]; then
            enable_service spice-vdagentd || enable_service spice-vdagent || true
        fi
    elif has_cmd dnf; then
        log "Detected dnf package manager"
        pkgs="qemu-guest-agent"
        if [ "$desktop_wanted" = "1" ]; then
            pkgs="$pkgs spice-vdagent"
        fi
        dnf install -y -q $pkgs || dnf install -y -q qemu-guest-agent || true
        enable_service qemu-guest-agent || true
        if [ "$desktop_wanted" = "1" ]; then
            enable_service spice-vdagentd || true
        fi
    elif has_cmd zypper; then
        log "Detected zypper package manager"
        pkgs="qemu-guest-agent"
        if [ "$desktop_wanted" = "1" ]; then
            pkgs="$pkgs spice-vdagent"
        fi
        zypper --non-interactive install -y $pkgs ||
            zypper --non-interactive install -y qemu-guest-agent || true
        enable_service qemu-guest-agent || true
        if [ "$desktop_wanted" = "1" ]; then
            enable_service spice-vdagentd || true
        fi
    elif has_cmd pacman; then
        log "Detected pacman package manager"
        pkgs="qemu-guest-agent"
        if [ "$desktop_wanted" = "1" ]; then
            pkgs="$pkgs spice-vdagent"
        fi
        pacman -Sy --noconfirm --needed $pkgs || true
        enable_service qemu-guest-agent || true
        if [ "$desktop_wanted" = "1" ]; then
            enable_service spice-vdagentd || true
        fi
    elif has_cmd apk; then
        log "Detected apk package manager"
        apk add --no-cache qemu-guest-agent sudo || apk add --no-cache qemu-guest-agent || true
        enable_service qemu-guest-agent || true
    else
        log "No supported package manager found; skipping package installation"
    fi
}

configure_shared_folder() {
    mkdir -p "$SHARED_MOUNT"

    # Prefer virtio-fs if present, fall back to virtio-9p (tag: host).
    fs_type="9p"
    fs_opts="trans=virtio,version=9p2000.L,msize=1048576,nofail"

    if grep -q virtiofs /proc/filesystems 2>/dev/null || modprobe virtiofs 2>/dev/null; then
        if mount -t virtiofs host "$SHARED_MOUNT" 2>/dev/null; then
            fs_type="virtiofs"
            fs_opts="defaults,nofail"
            log "Mounted host shared folder via virtiofs at $SHARED_MOUNT"
        fi
    fi

    if [ "$fs_type" = "9p" ]; then
        modprobe 9p 2>/dev/null || true
        modprobe 9pnet_virtio 2>/dev/null || true
        if ! mountpoint -q "$SHARED_MOUNT" 2>/dev/null; then
            if mount -t 9p -o "$fs_opts" host "$SHARED_MOUNT" 2>/dev/null; then
                log "Mounted host shared folder via virtio-9p at $SHARED_MOUNT"
            else
                log "No host shared folder attached yet; configured fstab entry for $SHARED_MOUNT"
            fi
        fi
    fi

    if [ -w /etc/fstab ] && ! grep -q "[[:space:]]${SHARED_MOUNT}[[:space:]]" /etc/fstab; then
        fstab_opts="$fs_opts"
        if [ -d /run/systemd/system ]; then
            fstab_opts="${fstab_opts},x-systemd.automount"
        fi
        printf 'host %s %s %s 0 0\n' "$SHARED_MOUNT" "$fs_type" "$fstab_opts" >> /etc/fstab
        log "Added $SHARED_MOUNT ($fs_type) to /etc/fstab"
    fi
}

mesa_supports_venus() {
    ver=""
    if has_cmd dpkg-query; then
        ver="$(dpkg-query -W -f='${Version}' libgl1-mesa-dri 2>/dev/null || true)"
    elif has_cmd rpm; then
        ver="$(rpm -q --qf '%{VERSION}' mesa-dri-drivers 2>/dev/null || true)"
    elif has_cmd pacman; then
        ver="$(pacman -Q mesa 2>/dev/null | awk '{print $2}' || true)"
    fi
    [ -n "$ver" ] || return 1
    major="$(printf '%s' "$ver" | sed -E 's/^[0-9]+://; s/^([0-9]+)\..*/\1/')"
    minor="$(printf '%s' "$ver" | sed -E 's/^[0-9]+://; s/^[0-9]+\.([0-9]+).*/\1/')"
    case "$major" in ''|*[!0-9]*) return 1 ;; esac
    case "$minor" in ''|*[!0-9]*) return 1 ;; esac
    if [ "$major" -gt 25 ] || { [ "$major" -eq 25 ] && [ "$minor" -ge 2 ]; }; then
        return 0
    fi
    return 1
}

install_venus_align_shim() {
    pagesize="$(getconf PAGESIZE 2>/dev/null || echo 4096)"
    if [ "$pagesize" != "4096" ]; then
        log "Kernel page size is ${pagesize} bytes; 16 KiB Venus alignment shim not required"
        return 0
    fi

    if [ "$INSTALL_VENUS_SHIM" != "1" ]; then
        if ! mesa_supports_venus; then
            return 0
        fi
        if [ ! -e /dev/dri/renderD128 ]; then
            return 0
        fi
    fi

    cc_bin=""
    for candidate in cc gcc clang; do
        if has_cmd "$candidate"; then
            cc_bin="$candidate"
            break
        fi
    done

    if [ -z "$cc_bin" ]; then
        log "Skipping Venus 16 KiB shim build (no C compiler installed; install gcc and rerun with --venus-shim)"
        return 0
    fi

    mkdir -p /usr/local/lib/bobrvm /usr/local/bin
    shim_src="$(mktemp /tmp/bobrvm-venus-shim.XXXXXX.c)"
    cat >"$shim_src" <<'EOF'
#define _GNU_SOURCE
#include <stdarg.h>
#include <stdint.h>
#include <sys/syscall.h>
#include <unistd.h>

#define APPLE_PAGE 0x4000UL
#define SHIM_IOC(dir, type, nr, size) \
    (((unsigned)(dir) << 30) | ((unsigned)(size) << 16) | \
     ((unsigned)(type) << 8) | (unsigned)(nr))

struct drm_virtgpu_resource_create_blob {
    uint32_t blob_mem;
    uint32_t blob_flags;
    uint32_t bo_handle;
    uint32_t res_handle;
    uint64_t size;
    uint32_t pad;
    uint32_t cmd_size;
    uint64_t cmd;
    uint64_t blob_id;
};

#define VIRTGPU_BLOB_MEM_HOST3D 0x0002u
#define DRM_IOCTL_VIRTGPU_RESOURCE_CREATE_BLOB \
    SHIM_IOC(3U, 'd', 0x40 + 0x0a, sizeof(struct drm_virtgpu_resource_create_blob))

#define MAX_FDS 16
static int learned_fds[MAX_FDS];
static int learned_count;

static void learn_fd(int fd) {
    for (int i = 0; i < learned_count; i++) {
        if (learned_fds[i] == fd) return;
    }
    if (learned_count < MAX_FDS) learned_fds[learned_count++] = fd;
}

static int is_learned(int fd) {
    for (int i = 0; i < learned_count; i++) {
        if (learned_fds[i] == fd) return 1;
    }
    return 0;
}

int ioctl(int fd, unsigned long request, ...) {
    va_list ap;
    va_start(ap, request);
    void *arg = va_arg(ap, void *);
    va_end(ap);
    if (request == DRM_IOCTL_VIRTGPU_RESOURCE_CREATE_BLOB && arg) {
        struct drm_virtgpu_resource_create_blob *blob = arg;
        learn_fd(fd);
        if (blob->blob_mem == VIRTGPU_BLOB_MEM_HOST3D) {
            blob->size = (blob->size + APPLE_PAGE - 1) & ~(APPLE_PAGE - 1);
        }
    }
    return (int)syscall(SYS_ioctl, fd, request, arg);
}

void *mmap(void *addr, size_t length, int prot, int flags, int fd, off_t offset) {
    if (fd >= 0 && is_learned(fd)) {
        length = (length + APPLE_PAGE - 1) & ~(APPLE_PAGE - 1);
    }
    return (void *)syscall(SYS_mmap, addr, length, prot, flags, fd, offset);
}

void *mmap64(void *addr, size_t length, int prot, int flags, int fd, off_t offset)
    __attribute__((alias("mmap")));
EOF

    if "$cc_bin" -shared -fPIC -O2 -o /usr/local/lib/bobrvm/venus_align_shim.so "$shim_src" 2>/dev/null; then
        cat >/usr/local/bin/bobrvm-venus-run <<'EOF'
#!/bin/sh
export MESA_LOADER_DRIVER_OVERRIDE="${MESA_LOADER_DRIVER_OVERRIDE:-zink}"
export GALLIUM_DRIVER="${GALLIUM_DRIVER:-zink}"
export LD_PRELOAD="/usr/local/lib/bobrvm/venus_align_shim.so${LD_PRELOAD:+:$LD_PRELOAD}"
exec "$@"
EOF
        chmod 0755 /usr/local/bin/bobrvm-venus-run
        log "Installed 16 KiB Venus alignment shim at /usr/local/lib/bobrvm/venus_align_shim.so"
    else
        log "Failed to compile Venus alignment shim; continuing without it"
    fi
    rm -f "$shim_src"
}

print_summary() {
    log "Virtio guest channels:"
    for port in org.qemu.guest_agent.0 com.redhat.spice.0 org.bobrvm.agent.0; do
        if [ -e "/dev/virtio-ports/$port" ]; then
            log "  $port: present"
        else
            log "  $port: absent"
        fi
    done
    log "Guest tools setup complete."
}

resolve_script_path() {
    case "$0" in
        /*) printf '%s\n' "$0" ;;
        *) printf '%s/%s\n' "$(pwd)" "$0" ;;
    esac
}

launch_background_setup() {
    script_path="$(resolve_script_path)"
    if [ ! -r "$script_path" ] && [ -r /usr/local/bin/bobrvm-setup-guest-tools.sh ]; then
        script_path="/usr/local/bin/bobrvm-setup-guest-tools.sh"
    fi

    set -- /bin/sh "$script_path" --packages-only --log-file "$LOG_FILE"
    if [ "$INSTALL_VENUS_SHIM" = "1" ]; then
        set -- "$@" --venus-shim
    fi
    if [ "$INSTALL_DESKTOP" = "1" ]; then
        set -- "$@" --desktop
    elif [ "$INSTALL_DESKTOP" = "0" ]; then
        set -- "$@" --headless
    fi

    if has_cmd systemd-run && [ -d /run/systemd/system ]; then
        if has_cmd systemctl &&
            systemctl is-active --quiet bobrvm-guest-tools-setup.service 2>/dev/null; then
            log "Background guest tools setup already running"
            return 0
        fi
        log "Launching detached guest tools setup via systemd-run (log: $LOG_FILE)"
        if systemd-run --no-block --collect --unit=bobrvm-guest-tools-setup "$@" >/dev/null 2>&1; then
            return 0
        fi
        log "systemd-run unavailable; falling back to detached background subshell"
    fi

    log "Launching detached guest tools setup in background (log: $LOG_FILE)"
    (
        trap '' HUP
        exec "$@"
    ) </dev/null >/dev/null 2>&1 &
}

if [ "$PACKAGES_ONLY" = "1" ]; then
    if [ -n "$LOG_FILE" ]; then
        mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
        exec >>"$LOG_FILE" 2>&1 </dev/null
    fi
    install_packages
    install_venus_align_shim
    print_summary
elif [ "$RUN_BACKGROUND" = "1" ]; then
    configure_alpine_doas
    configure_shared_folder
    launch_background_setup
else
    configure_alpine_doas
    configure_shared_folder
    install_packages
    install_venus_align_shim
    print_summary
fi
