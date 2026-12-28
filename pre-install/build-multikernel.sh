#!/usr/bin/env bash
# build-multikernel.sh - fetch, configure, build and install the multikernel host kernel
#
# Reproducibility lock: pinned upstream commit + config fragment + repo
# patches + flag verification. Base config comes from the RUNNING kernel
# (upstream's recommended path) so distro-specific root needs - btrfs,
# dm-crypt, LVM, NVMe, GPU drivers - keep working on whatever machine this
# runs on. 'defconfig' is still available for minimal builds.
#
# Usage: sudo pre-install/build-multikernel.sh [options]
#   --src DIR            source tree            (config KERNEL_SRC, /opt/multikernel/linux)
#   --track pinned|latest  pinned = KERNEL_PINNED_COMMIT, the kernel this project is
#                        tested with (default); latest = upstream master
#   --commit SHA         pinned commit          (config KERNEL_PINNED_COMMIT)
#   --base running|running-local|defconfig
#                        running       = full distro config (safest, slowest)
#                        running-local = distro config trimmed to loaded modules (fast)
#   --jobs N|auto        parallel jobs (auto = RAM-aware)
#   --menuconfig         review the merged config interactively before building
#   --need-screen        stop before the build if a child of this kernel could not
#                        light a screen (patches/0002 does not apply)
#   --config-only        stop after configuring + verifying (no build)
#   --dry-run            show what would happen
#
# Installs: /boot/vmlinuz-<kver>, /boot/System.map-<kver>, /boot/config-<kver>,
# modules, and an initramfs built with this distro's tool. <kver> ends in
# "-mkultra" so every tool can recognise it.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "${SCRIPT_DIR}/../lib/common.sh"
. "${SCRIPT_DIR}/../lib/detect.sh"
mk_load_config

FRAGMENT="${MK_ROOT}/config/multikernel-proj-mk-ultra.fragment"
UPSTREAM="https://github.com/multikernel/linux.git"
SRC="${KERNEL_SRC}"; COMMIT="${KERNEL_PINNED_COMMIT}"; BASE="${KERNEL_BASE_CONFIG}"
JOBS="${KERNEL_BUILD_JOBS}"; MENU="${KERNEL_MENUCONFIG}"; CONFIG_ONLY=0; NEED_SCREEN=0; TRACK="${KERNEL_TRACK}"

while [ $# -gt 0 ]; do
    case "$1" in
        --src) SRC="$2"; shift ;;
        --commit) COMMIT="$2"; TRACK=pinned; shift ;;
        --track) TRACK="$2"; shift ;;
        --base) BASE="$2"; shift ;;
        --jobs) JOBS="$2"; shift ;;
        --menuconfig) MENU=true ;;
        --config-only) CONFIG_ONLY=1 ;;
        --need-screen) NEED_SCREEN=1 ;;
        --dry-run) MK_DRY_RUN=1 ;;
        --ignore-space) MK_SPACE_CHECK=off ;;
        -h|--help) sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) mk_die "unknown option: $1" ;;
    esac
    shift
done

check_toolchain() {
    mk_step "Toolchain"
    local missing="" t
    for t in gcc make bison flex git perl bc cpio zstd; do mk_have "${t}" || missing+=" ${t}"; done
    [ -e /usr/include/libelf.h ] || missing+=" libelf-headers"
    [ -e /usr/include/openssl/ssl.h ] || missing+=" openssl-headers"
    if [ -n "${missing}" ]; then
        mk_err "missing:${missing}"
        echo "  Arch:   pacman -S --needed base-devel bc bison flex libelf openssl zstd cpio perl git kmod pahole"
        echo "  Debian: apt install build-essential bc bison flex libelf-dev libssl-dev zstd cpio kmod dwarves git libncurses-dev"
        echo "  Fedora: dnf install @development-tools bc bison flex elfutils-libelf-devel openssl-devel zstd cpio kmod dwarves git ncurses-devel"
        [ "${MK_DRY_RUN:-0}" = 1 ] && { mk_warn "[dry-run] the toolchain is incomplete - a real build would stop here"; return 0; }
        mk_die "install the toolchain (sudo ./install does this for you), then re-run"
    fi
    mk_ok "toolchain complete"
}

fetch_source() {
    local target="${COMMIT}"
    [ "${TRACK}" = latest ] && target="origin/HEAD"
    mk_step "Source (${UPSTREAM}, ${TRACK}: ${target})"
    if [ -d "${SRC}/.git" ]; then
        # our own patches are the only expected local changes: drop them, refuse anything else
        local p
        for p in "${MK_ROOT}"/patches/*.patch; do
            [ -f "${p}" ] && git -C "${SRC}" apply --reverse --check "${p}" 2>/dev/null && git -C "${SRC}" apply --reverse "${p}"
        done
        if [ -n "$(git -C "${SRC}" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
            mk_die "${SRC} has local modifications - commit/stash them or use --src elsewhere"
        fi
        mk_run git -C "${SRC}" fetch --quiet --tags --force origin || mk_warn "fetch failed - using the existing tree"
        mk_run git -C "${SRC}" remote set-head origin --auto >/dev/null 2>&1 || true
    else
        mkdir -p "$(dirname "${SRC}")"
        mk_run git clone --filter=blob:none "${UPSTREAM}" "${SRC}"
    fi
    mk_run git -C "${SRC}" checkout --quiet --force --detach "${target}"
    if [ "${MK_DRY_RUN:-0}" = 1 ]; then
        echo "  [dry-run] then: apply repo patches, configure (base: ${BASE}), verify options, build, install to /boot and /lib/modules, build the initramfs"
        exit 0
    fi
    BUILT_COMMIT=$(git -C "${SRC}" rev-parse --short=12 HEAD)
    BUILT_DATE=$(git -C "${SRC}" log -1 --format=%cs HEAD)
    printf 'KERNEL_BUILT_COMMIT="%s"\nKERNEL_BUILT_DATE="%s"\nKERNEL_BUILT_TRACK="%s"\n' "${BUILT_COMMIT}" "${BUILT_DATE}" "${TRACK}" > "${MK_STATE}/kernel-source.env"
    mk_ok "source at ${BUILT_COMMIT} (${BUILT_DATE})"
}

apply_patches() {
    mk_step "Repo patches"
    local p
    for p in "${MK_ROOT}"/patches/*.patch; do
        [ -f "${p}" ] || continue
        if git -C "${SRC}" apply --reverse --check "${p}" 2>/dev/null; then
            mk_ok "already applied: $(basename "${p}")"
        elif git -C "${SRC}" apply --check "${p}" 2>/dev/null; then
            mk_run git -C "${SRC}" apply "${p}"; mk_ok "applied: $(basename "${p}")"
        elif [ "${TRACK}" = latest ]; then
            # The patches were written against the pinned commit. On newer
            # upstream the code they touch has changed (often because the
            # limit they lift was fixed upstream); the build is still valid.
            mk_warn "skipped (does not apply to current upstream): $(basename "${p}")"
            case "${NEED_SCREEN}${p}" in
                1*/0002-*) mk_die "the child is to get the screen, and without this patch it would stay dark. Choose the pinned kernel (--track pinned), or leave the graphics card with the host" ;;
                */0002-*) mk_info "  without it a child cannot take over a screen; for that, build with --track pinned" ;;
                *) mk_info "  it only matters for very large pools; if 'mkultra pool probe' tops out low, build with --track pinned" ;;
            esac
        else
            mk_die "patch does not apply at ${COMMIT}: $(basename "${p}")"
        fi
    done
}

running_config() {
    local f="/boot/config-$(uname -r)"
    if [ -f "${f}" ]; then cp "${f}" .config
    elif [ -r /proc/config.gz ]; then zcat /proc/config.gz > .config
    elif [ -f "/lib/modules/$(uname -r)/build/.config" ]; then cp "/lib/modules/$(uname -r)/build/.config" .config
    else mk_warn "running kernel config not found - falling back to defconfig"; make -s defconfig; fi
}

configure() {
    mk_step "Configure (base: ${BASE})"
    cd "${SRC}"
    case "${BASE}" in
        running) running_config ;;
        running-local) running_config; mk_run make -s olddefconfig; yes '' | mk_run make -s localmodconfig || true ;;
        defconfig) mk_run make -s defconfig ;;
        *) mk_die "unknown --base ${BASE}" ;;
    esac
    # Distro configs point at distro signing material that is not on this
    # machine (Debian: debian/canonical-certs.pem) - clear those so the
    # build does not fail; the kernel generates its own module signing key.
    scripts/config --set-str SYSTEM_TRUSTED_KEYS "" --set-str SYSTEM_REVOCATION_KEYS "" \
                   --set-str MODULE_SIG_KEY "certs/signing_key.pem" --set-str LOCALVERSION "-mkultra" \
                   --disable LOCALVERSION_AUTO --disable DEBUG_INFO_BTF --disable WERROR 2>/dev/null || true
    # Distro configs build full debug info: hours longer and tens of GB.
    scripts/config --disable DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT --disable DEBUG_INFO_DWARF4 \
                   --disable DEBUG_INFO_DWARF5 --enable DEBUG_INFO_NONE 2>/dev/null || true
    if [ -f /etc/mkultra/keys/signing_cert.pem ]; then
        scripts/config --set-str SYSTEM_TRUSTED_KEYS /etc/mkultra/keys/signing_cert.pem
        mk_info "trusting /etc/mkultra/keys/signing_cert.pem (module signing key)"
    fi
    mk_run scripts/kconfig/merge_config.sh -m -O . .config "${FRAGMENT}" >/dev/null
    # Child disk/filesystem drivers: module where the base config has them off
    # NAME -> module, NAME=y -> built in (for options that cannot be modules)
    local o added=""
    while read -r o; do
        case "${o}" in ""|\#*) continue ;; esac
        grep -qE "^CONFIG_${o%%=*}=(y|m)$" .config && continue
        case "${o}" in
            *=y) scripts/config --enable "${o%%=*}" ;;
            *)   scripts/config --module "${o}" ;;
        esac
        added+="${o%%=*} "
    done < "${MK_ROOT}/config/child-drivers.list"
    # The graphics cards of this machine, whatever drives them now: with
    # NVIDIA's own driver on the host, running-local would leave nouveau out,
    # and neither the host nor a child could light the screen.
    for o in $(cat /sys/bus/pci/devices/*/uevent 2>/dev/null | awk -F= '$1=="PCI_CLASS"{g=($2 ~ /^3[0-9A-F][0-9A-F][0-9A-F][0-9A-F]$/)} $1=="PCI_ID" && g{print substr($2,1,4)}' | sort -u); do
        case "${o}" in 10DE) o="DRM_NOUVEAU" ;; 1002) o="DRM_AMDGPU DRM_RADEON" ;; 8086) o="DRM_I915 DRM_XE" ;; *) continue ;; esac
        for o in ${o}; do
            grep -qE "^CONFIG_${o}=(y|m)$" .config || { scripts/config --module "${o}"; added+="${o} "; }
        done
    done
    [ -n "${added}" ] && mk_info "enabled for the child: ${added}"
    mk_run make -s olddefconfig
    if [ "${MENU}" = true ] && mk_is_tty; then make menuconfig; fi
}

verify_flags() {
    mk_step "Verify required options"
    local missing="" o
    for o in CONFIG_MULTIKERNEL=y CONFIG_MEMORY_HOTPLUG=y CONFIG_MEMORY_HOTREMOVE=y \
             CONFIG_CONTIG_ALLOC=y CONFIG_KEXEC_FILE=y CONFIG_OF=y CONFIG_OF_OVERLAY=y \
             CONFIG_IKCONFIG=y CONFIG_IKCONFIG_PROC=y CONFIG_DEVTMPFS=y CONFIG_BLK_DEV_INITRD=y \
             CONFIG_USER_NS=y CONFIG_PID_NS=y CONFIG_NET_NS=y CONFIG_SECCOMP_FILTER=y; do
        grep -qx "${o}" .config || missing+=" ${o%%=*}"
    done
    grep -qE '^CONFIG_MULTIKERNEL_VSOCKETS=(y|m)$' .config || missing+=" CONFIG_MULTIKERNEL_VSOCKETS"
    # Companion options: names can change between upstream versions, so
    # these warn instead of stopping the build.
    grep -qE '^CONFIG_MKTTY=(y|m)$' .config || mk_warn "CONFIG_MKTTY not set in this tree (child console / 'mkultra console' may be unavailable)"
    grep -qx 'CONFIG_SECURITY_LOCKDOWN_LSM=y' .config || mk_warn "CONFIG_SECURITY_LOCKDOWN_LSM not set - the child cannot be locked down (root in the child could load kernel code)"
    grep -qx 'CONFIG_MULTIKERNEL_DISPLAY=y' .config || mk_warn "patches/0002 is not in this tree - graphics drivers cannot start in a child, so it cannot take over a screen"
    grep -qx 'CONFIG_MODULE_SIG_ALL=y' .config || mk_warn "CONFIG_MODULE_SIG_ALL not set - module signatures cannot be enforced in the child"
    grep -E '^CONFIG_(MULTIKERNEL|MK)[A-Z_]*=' .config | sed 's/^/    /' || true
    grep -qE '^CONFIG_(INTEL|AMD)_IOMMU=y$' .config || missing+=" CONFIG_INTEL_IOMMU|CONFIG_AMD_IOMMU"
    # The root filesystem of THIS host must be built in or as a module
    local rootfs; rootfs=$(findmnt -nro FSTYPE / 2>/dev/null || echo ext4)
    case "${rootfs}" in
        btrfs) grep -qE '^CONFIG_BTRFS_FS=(y|m)$' .config || missing+=" CONFIG_BTRFS_FS(host root)" ;;
        ext4)  grep -qE '^CONFIG_EXT4_FS=(y|m)$' .config || missing+=" CONFIG_EXT4_FS(host root)" ;;
        xfs)   grep -qE '^CONFIG_XFS_FS=(y|m)$' .config || missing+=" CONFIG_XFS_FS(host root)" ;;
    esac
    for o in EXT4_FS BTRFS_FS VFAT_FS USB_STORAGE BLK_DEV_NVME BLK_DEV_SD; do
        grep -qE "^CONFIG_${o}=(y|m)$" .config || mk_warn "CONFIG_${o} is off - a child on that kind of disk/filesystem will not boot"
    done
    [ -n "${missing}" ] && mk_die "required options missing after merge:${missing} - a dependency is unmet; run with --menuconfig to inspect"
    mk_ok "all required options present"
}

build_install() {
    mk_step "Build"
    local jobs="${JOBS}" mem_gb kver
    if [ "${jobs}" = auto ]; then
        jobs=$(nproc); mem_gb=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) / 1048576 ))
        local cap=$(( mem_gb > 4 ? mem_gb - 2 : 2 ))   # ~1GB per job, keep 2GB
        [ "${jobs}" -gt "${cap}" ] && jobs="${cap}"
    fi
    [[ "${jobs}" =~ ^[1-9][0-9]*$ ]] || mk_die "invalid --jobs value '${jobs}'"
    mk_info "make -j${jobs} (this takes a while)"
    # Keep certs/ private BEFORE make runs so certs/signing_key.pem is never
    # world-readable while the build is in progress or if it is interrupted.
    if [ "${MK_DRY_RUN:-0}" != 1 ]; then
        mkdir -p "${SRC}/certs" && chmod 0700 "${SRC}/certs"
    fi
    ( umask 077; mk_run make -j"${jobs}" )
    kver=$(make -s kernelrelease)
    # the key that signs this kernel's modules is what the child's
    # module.sig_enforce trusts: readable by root only
    [ -f certs/signing_key.pem ] && chmod 0600 certs/signing_key.pem
    mk_step "Install ${kver}"
    local bootfree bootneed; bootfree=$(df -Pm /boot 2>/dev/null | awk 'NR==2{print $4}'); bootneed=$(_space_boot_need "${BASE}")
    if [ -n "${bootfree}" ] && [ "${bootfree}" -lt "${bootneed}" ] && [ "${MK_SPACE_CHECK:-on}" != off ]; then
        mk_die "/boot has only ${bootfree} MiB free; the kernel, System.map and initramfs need about ${bootneed} MiB - remove an old kernel or enlarge /boot, then re-run (the build itself is kept)"
    fi
    # stripped: an unstripped distro-config module tree is several GB and
    # produces an initramfs that does not fit a normal /boot
    mk_run make -s modules_install INSTALL_MOD_STRIP=1
    mk_run install -m 0644 "$(make -s image_name)" "/boot/vmlinuz-${kver}"
    mk_run install -m 0644 System.map "/boot/System.map-${kver}"
    mk_run install -m 0644 .config "/boot/config-${kver}"
    mk_manifest file "/boot/vmlinuz-${kver}"; mk_manifest file "/boot/System.map-${kver}"; mk_manifest file "/boot/config-${kver}"
    mk_manifest dir "/lib/modules/${kver}"
    mk_detect_all >/dev/null 2>&1 || true; mk_detect_load
    mk_step "Initramfs (${DET_INITRAMFS})"
    case "${DET_INITRAMFS}" in
        mkinitcpio)
            # mkinitcpio exits non-zero for problems that do not stop it from
            # writing a usable image - typically a module named in
            # /etc/mkinitcpio.conf MODULES=() that exists only for the distro
            # kernel (nvidia, a DKMS driver). Only a missing image is fatal.
            local img="/boot/initramfs-${kver}.img" irc=0
            [ "${MK_DRY_RUN:-0}" = 1 ] || rm -f "${img}"
            mk_run mkinitcpio -k "${kver}" -g "${img}" || irc=$?
            if [ "${MK_DRY_RUN:-0}" != 1 ]; then
                [ -s "${img}" ] || mk_die "mkinitcpio did not produce ${img} (exit ${irc}) - see its messages above; fix /etc/mkinitcpio.conf and re-run (the kernel build itself is kept)"
                [ "${irc}" = 0 ] || mk_warn "mkinitcpio reported problems (exit ${irc}) but wrote ${img}. The usual cause is a module listed in /etc/mkinitcpio.conf that this kernel does not have (nvidia*, DKMS drivers) - harmless unless that module is needed to reach your root disk"
            fi
            mk_manifest file "${img}" ;;
        dracut)          mk_run dracut --force --kver "${kver}" "/boot/initramfs-${kver}.img"; mk_manifest file "/boot/initramfs-${kver}.img" ;;
        initramfs-tools) mk_run update-initramfs -c -k "${kver}"; mk_manifest file "/boot/initrd.img-${kver}" ;;
        *) mk_warn "unknown initramfs tool - create /boot/initramfs-${kver}.img yourself" ;;
    esac
    if [ -f "${MK_CONF}" ]; then
        mk_config_set HOST_KERNEL_VERSION "${kver}"
        mk_config_set KERNEL_BUILT_COMMIT "${BUILT_COMMIT:-}"; mk_config_set KERNEL_BUILT_DATE "${BUILT_DATE:-}"
        mk_config_set KERNEL_TRACK "${TRACK}"
    fi
    echo "${kver}" > "${MK_STATE}/built-kernel" 2>/dev/null || true
    mk_ok "installed ${kver}"
}

mk_require_root
mkdir -p "${MK_STATE}"
# Disk space is checked NOW, not after an hour of compiling - but with
# figures taken from this machine, added up per filesystem, and never as a
# guess that blocks a build which would have fitted:
#   build tree   source ~3.2 GB (skipped when already fetched) + objects:
#                ~6.5 GB for a full distro config, ~1.5 GB for running-local
#                (debug info is switched off, which is what makes this small)
#   modules      stripped: ~700 MiB full, ~150 MiB running-local
#   /boot        kernel + System.map + an initramfs about the size of the
#                one this machine already uses for its running kernel
# A full-config build that does not fit falls back to running-local when
# that does. MK_SPACE_CHECK=off (or --ignore-space) skips the stop.
_space_boot_need() { # base -> MiB needed in /boot
    local cur="" sz=0
    cur="$(mk_kernel_initrd "$(uname -r)" 2>/dev/null || true)"
    [ -n "${cur}" ] && [ -f "${cur}" ] && sz=$(( $(stat -c %s "${cur}") / 1048576 ))
    case "$1" in
        running-local) [ "${sz}" -gt 0 ] && [ "${sz}" -lt 60 ] && echo $(( sz + 35 )) || echo 90 ;;
        *)             [ "${sz}" -gt 0 ] && echo $(( sz * 5 / 4 + 35 )) || echo 180 ;;
    esac
}
_space_plan() { # base -> lines "mountpoint<TAB>needMiB<TAB>what" (one per use)
    local base="$1" tree mods
    if [ -f "${SRC}/vmlinux" ]; then tree=1500
    else
        case "${base}" in running-local) tree=1500 ;; defconfig) tree=2500 ;; *) tree=6500 ;; esac
        [ -d "${SRC}/.git" ] && [ -f "${SRC}/Makefile" ] || tree=$(( tree + 3200 ))
    fi
    case "${base}" in running-local) mods=150 ;; defconfig) mods=100 ;; *) mods=700 ;; esac
    _sp() { local d="$1"; while [ ! -e "${d}" ] && [ "${d}" != / ]; do d="$(dirname "${d}")"; done
            printf '%s\t%s\t%s\n' "$(df -P "${d}" 2>/dev/null | awk 'NR==2{print $6}')" "$2" "$3"; }
    _sp "${SRC}" "${tree}" "kernel build tree ${SRC}"
    _sp /lib/modules "${mods}" "kernel modules"
    _sp /boot "$(_space_boot_need "${base}")" "kernel + initramfs in /boot"
    if [ "${DET_BOOTLOADER:-}" = systemd-boot ] && [ -n "${DET_BLS_DIR:-}" ]; then
        local broot; broot="$(dirname "$(dirname "${DET_BLS_DIR}")")"
        [ "$(df -P "${broot}" 2>/dev/null | awk 'NR==2{print $6}')" = "$(df -P /boot 2>/dev/null | awk 'NR==2{print $6}')" ] \
            || _sp "${broot}" "$(( $(_space_boot_need "${base}") - 10 ))" "boot-entry copies of kernel + initramfs"
    fi
}
_space_short() { # base -> text describing every filesystem that is too small (empty = fits)
    _space_plan "$1" | awk -F'\t' '$1!=""{need[$1]+=$2; what[$1]=what[$1] (what[$1]?", ":"") $3 " ~" $2 " MiB"} END{for(m in need) print m "\t" need[m] "\t" what[m]}' \
    | while IFS=$'\t' read -r mp need what; do
        free=$(df -Pm "${mp}" 2>/dev/null | awk 'NR==2{print $4}')
        [ -n "${free}" ] || continue
        [ "${free}" -ge "${need}" ] || printf '  - %s: %s MiB free, about %s MiB needed (%s)\n' "${mp}" "${free}" "${need}" "${what}"
    done
}
check_space() {
    local short alt
    mk_detect_load
    short="$(_space_short "${BASE}")"
    [ -z "${short}" ] && { mk_info "disk space: enough for a '${BASE}' build"; return 0; }
    if [ "${BASE}" = running ] && [ "${MK_SPACE_FALLBACK:-on}" != off ] && [ -z "$(_space_short running-local)" ]; then
        mk_warn "a full-config build does not fit on this machine:"; printf '%s\n' "${short}" >&2
        mk_warn "building with '--base running-local' instead (same config, only the drivers loaded right now - plug in the devices you want supported before this point; a later rebuild can change it)"
        BASE=running-local
        return 0
    fi
    if [ "${MK_SPACE_CHECK:-on}" = off ]; then
        mk_warn "disk space looks short, continuing because the check is switched off:"; printf '%s\n' "${short}" >&2
        return 0
    fi
    mk_err "not enough disk space for the kernel build (nothing has been changed yet):"
    printf '%s\n' "${short}" >&2
    if grep -q "^  - $(df -P /boot 2>/dev/null | awk 'NR==2{print $6}'): " <<< "${short}" && [ "$(df -P /boot | awk 'NR==2{print $6}')" != / ]; then
        echo "  /boot currently holds:" >&2
        ls -1sh /boot 2>/dev/null | grep -E 'vmlinuz|initr|System.map' | sed 's/^/      /' >&2 || true
        echo "  Remove a kernel you do not boot (Debian/Kali: sudo apt purge linux-image-<version>; Arch: remove the unused kernel package), not the running one ($(uname -r))." >&2
    fi
    if grep -q "kernel build tree" <<< "${short}"; then
        alt="$(df -Pm -x tmpfs -x devtmpfs -x vfat -x squashfs -x overlay 2>/dev/null | awk 'NR>1 && $4>12000 {printf "%s (%d GB free)  ", $6, $4/1024}')"
        [ -n "${alt}" ] && echo "  The build tree can go elsewhere - filesystems with room: ${alt}" >&2 \
            && echo "  set  KERNEL_SRC=\"<that filesystem>/mkultra-build/linux\"  in ${MK_CONF}, then run the installer again" >&2
    fi
    [ "${BASE}" != running-local ] && echo "  A 'running-local' build needs far less everywhere (choose it in step 3)." >&2
    echo "  To build regardless: sudo MK_SPACE_CHECK=off bash ./install" >&2
    if [ "${MK_DRY_RUN:-0}" = 1 ]; then mk_warn "[dry-run] a real build would stop here"; return 0; fi
    exit 1
}
check_toolchain
check_space
fetch_source
apply_patches
configure
verify_flags
[ "${CONFIG_ONLY}" = 1 ] && { mk_ok "configured (no build requested)"; exit 0; }
build_install
mk_info "next: boot entries are written by the installer (or: sudo mkultra boot-entries refresh)"
