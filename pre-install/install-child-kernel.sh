#!/usr/bin/env bash
# install-child-kernel.sh - install the child OS onto the partitioned child disk
#
# What the child gets:
#   - a minimal base system (Arch: pacstrap, Debian/Ubuntu: debootstrap,
#     Fedora: dnf --installroot); default = same family as the host
#   - the HOST-BUILT multikernel kernel's modules (the child boots that same
#     kernel image via kerf load; no distro kernel is installed)
#   - fstab, hostname, root + 'agent' user, console login on mktty0
#   - the agent's sandbox (child/: sandbox, its audit, the link to the host);
#     logging in as 'agent' leads into it
#   - no network services; an nftables drop-all ruleset that the CHILD
#     kernel loads at its own boot
#
# Safety: everything is configured OFFLINE against the mounted child root
# (systemctl --root, plain files). Nothing here runs a command that could
# change the host's firewall, services or network - the v1 script's
# 'chroot ... iptables -P ... DROP' hit the HOST netfilter. The root
# partition is always freshly formatted or empty when this runs, so the
# tree it works in holds only what the package manager just put there.
#
# --ram builds the same system into a directory instead of onto a disk and
# packs it as an initramfs (/var/lib/mkultra/child/ramroot-<kver>.img,
# CHILD_ROOT_MODE=ram): the whole child OS lives in the child's memory. No
# disk, no device handover, nothing to erase - the middle test stage
# between the smoke test and a disk-rooted child. Everything written inside
# such a child is gone when it stops.
#
# NVIDIA (CHILD_NVIDIA=auto|true|false, or --nvidia / --no-nvidia): when an
# NVIDIA GPU is among the child's devices, the child also gets NVIDIA's
# user-space (nvidia-utils) and NVIDIA's open kernel modules, compiled here
# against the multikernel kernel and placed ONLY in the child's module
# directory. The host never installs or loads them, so the host kernel
# stays untainted. Arch only for now.
#
# Usage: sudo pre-install/install-child-kernel.sh [--ram] [--distro auto|arch|debian|fedora]
#                         [--nvidia | --no-nvidia]
#                         [--password-file FILE | --no-password | --keep-password]
#                         [--dry-run]
# --keep-password: the password of the current in-memory image stays.
# MK_CHILD_BUILD_DEVICES="PCI ...": build for these devices instead of CHILD_DEVICES.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "${SCRIPT_DIR}/../lib/common.sh"
. "${SCRIPT_DIR}/../lib/detect.sh"
. "${SCRIPT_DIR}/../lib/backend.sh"
mk_load_config

DISTRO="${CHILD_DISTRO:-auto}"; PWFILE=""; NOPW=0; KEEPPW=""; RAM=0; NV="${CHILD_NVIDIA:-auto}"
while [ $# -gt 0 ]; do
    case "$1" in
        --distro) DISTRO="$2"; shift ;;
        --password-file) PWFILE="$2"; shift ;;
        --no-password) NOPW=1 ;;
        --keep-password) KEEPPW=1 ;;
        --ram) RAM=1 ;;
        --nvidia) NV=true ;;
        --no-nvidia) NV=false ;;
        --dry-run) MK_DRY_RUN=1 ;;
        -h|--help) sed -n '2,39p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) mk_die "unknown option: $1" ;;
    esac
    shift
done

mk_require_root
mk_detect_load
# run by hand before any scan was saved: scan now
[ -n "${DET_DISTRO_ID:-}" ] || { mk_detect_all >/dev/null 2>&1 || true; mk_detect_load; }
: "${DET_DISTRO_ID:=unknown}" "${DET_DISTRO_FAMILY:=unknown}" "${DET_DISTRO_CODENAME:=}"
[ "${DISTRO}" = auto ] && DISTRO="${DET_DISTRO_FAMILY:-unknown}"
case "${DISTRO}" in arch|debian|fedora) ;; *) mk_die "unsupported child distro '${DISTRO}' (arch|debian|fedora)" ;; esac

# PCI devices the child is configured to get, and whether one is an NVIDIA GPU
# that NVIDIA's open modules support (Turing and later; nouveau drives the rest)
child_pci_devices() { local d; for d in ${MK_CHILD_BUILD_DEVICES-${CHILD_DEVICES:-}}; do mk_is_pci "${d}" && echo "${d}"; done; return 0; }
has_nvidia_gpu() {
    local d id
    for d in $(child_pci_devices); do
        [ "$(cat "/sys/bus/pci/devices/${d}/vendor" 2>/dev/null)" = 0x10de ] \
            && [[ "$(cat "/sys/bus/pci/devices/${d}/class" 2>/dev/null)" == 0x03* ]] || continue
        id="$(cat "/sys/bus/pci/devices/${d}/device" 2>/dev/null)"
        [[ "${id}" =~ ^0x[0-9a-fA-F]+$ ]] && [ $(( id )) -ge $(( 0x1e00 )) ] && return 0
    done
    return 1
}
# Every module that can drive a PCI device, whichever driver has it now: the
# pool may hold it, and the host may use another driver than the child will.
device_modules() { # PCI
    local m
    m="$(basename "$(readlink -f "/sys/bus/pci/devices/$1/driver/module" 2>/dev/null)" 2>/dev/null || true)"
    { [ -z "${m}" ] || [ "${m}" = module ] || echo "${m}"
      modprobe -S "${KVER}" -R "$(cat "/sys/bus/pci/devices/$1/modalias" 2>/dev/null)" 2>/dev/null || true
    } | sort -u
}
case "${NV}" in
    auto) if has_nvidia_gpu; then NV=true; else NV=false; fi ;;
    true|false) ;;
    *) mk_die "CHILD_NVIDIA must be auto, true or false (is '${NV}')" ;;
esac
if [ "${NV}" = true ] && [ "${DISTRO}" != arch ]; then
    mk_warn "the NVIDIA driver for the child is only implemented for an Arch child so far - continuing without it (nouveau drives the screen; no compute)"
    NV=false
fi
if [ "${MK_DRY_RUN:-0}" = 1 ]; then
    if [ "${RAM}" = 1 ]; then echo "  [dry-run] would build a minimal ${DISTRO} system in ${MK_STATE}/child/ramroot.build and pack it as an in-memory root image,"
    else echo "  [dry-run] would install a minimal ${DISTRO} system on ${CHILD_ROOT_DEVICE:-<the new root partition>} (${CHILD_ROOT_FS}),"; fi
    echo "            copy the modules of ${HOST_KERNEL_VERSION:-<the multikernel kernel>} and firmware, write fstab/hostname/console login,"
    echo "            mask all network services, enable a drop-all nftables ruleset, create the user 'agent',"
    echo "            and build the child initramfs"
    exit 0
fi
KVER="${HOST_KERNEL_VERSION:-}"
[ -n "${KVER}" ] && [ -d "/lib/modules/${KVER}" ] || mk_die "multikernel kernel not installed (HOST_KERNEL_VERSION='${KVER}') - build it first"
[ "${RAM}" = 1 ] && { CHILD_BOOT_DEVICE=""; CHILD_ROOT_DEVICE=""; CHILD_DATA_DEVICE=""; }
for v in CHILD_BOOT_DEVICE CHILD_ROOT_DEVICE CHILD_DATA_DEVICE; do
    [ "${RAM}" = 1 ] && break
    [ -n "${!v}" ] && [ -b "${!v}" ] || mk_die "${v} not set or missing ('${!v}') - run partition-disk.sh first"
done
for d in $( [ "${RAM}" = 1 ] || mk_disks_under "${CHILD_ROOT_DEVICE}"); do
    grep -qw "${d}" <<< "$(mk_root_disks)" && mk_die "child root ${CHILD_ROOT_DEVICE} is on the host root disk - refusing"
done
for v in CHILD_BOOT_DEVICE CHILD_ROOT_DEVICE CHILD_DATA_DEVICE; do
    [ "${RAM}" = 1 ] && break
    if mk_dev_mounted "${!v}"; then
        mk_die "${!v} is mounted at $(findmnt -rn -o TARGET -S "$(readlink -f "${!v}")" | head -1) (did the desktop auto-mount it?) - unmount it first"
    fi
done
if [ "${RAM}" = 0 ] && mountpoint -q "${MK_SYSFS}" 2>/dev/null && [ -n "$(mk_instances)" ]; then mk_die "a child instance exists - stop it first: sudo mkultra stop --all --release"; fi
case "${CHILD_ROOT_FS}" in ext4|btrfs|xfs|f2fs) ;; *) mk_die "unsupported CHILD_ROOT_FS '${CHILD_ROOT_FS}'" ;; esac
if [ -n "${PWFILE}" ] || [ "${NOPW}" = 0 ]; then mk_have openssl || mk_die "openssl is needed to set the child password (install it, or use --no-password)"; fi

if [ -n "${KEEPPW}" ]; then
    KEEPPW="$(mk_ramroot_password)" || mk_die "the current image has no password to keep"
fi

if [ "${RAM}" = 1 ]; then
    # a build directory on a filesystem that allows device nodes, setuid
    # programs and execution (the package manager unpacks and runs there)
    R="${MK_RAMROOT_BUILD_DIR:-${MK_STATE}/child}/ramroot.build"
    case "${R}" in /*mkultra*/ramroot.build) ;; *) mk_die "build directory '${R}' must be an absolute path containing 'mkultra'" ;; esac
    grep -q " ${R}/" /proc/mounts && mk_die "something is still mounted under ${R} from an earlier run - unmount it (findmnt -R ${R}) and retry"
    rm -rf --one-file-system "${R}"; mkdir -p "${R}"; chmod 0755 "${R}"
    bopts=",$(findmnt -no OPTIONS -T "${R}" 2>/dev/null),"
    case "${bopts}" in *,nodev,*|*,noexec,*|*,nosuid,*) mk_die "${R} is on a filesystem mounted ${bopts//,/ } - set MK_RAMROOT_BUILD_DIR to a directory (name containing 'mkultra') on a normal filesystem" ;; esac
    bfree=$(df -Pm "${R}" | awk 'NR==2{print $4}')
    [ "${bfree:-0}" -ge 3000 ] || mk_die "only ${bfree} MiB free for the build directory ${R}; about 3 GB is needed"
else
    R="$(mktemp -d /run/mkultra-child-root.XXXXXX)"
fi
cleanup() {
    local m
    sync
    if [ "${RAM}" = 1 ]; then
        # package managers mount /proc & co inside the tree while they run
        { grep " ${R}/" /proc/mounts || true; } | awk '{print $2}' | sort -r | while read -r m; do umount -R "${m}" 2>/dev/null || true; done
        if grep -q " ${R}/" /proc/mounts; then mk_err "mounts are left under ${R} - not removing it (findmnt -R ${R})"
        else rm -rf --one-file-system "${R}"; fi
        return 0
    fi
    for m in data boot; do mountpoint -q "${R}/${m}" 2>/dev/null && umount -R "${R}/${m}" 2>/dev/null; done
    mountpoint -q "${R}" 2>/dev/null && umount -R "${R}" 2>/dev/null
    if mountpoint -q "${R}" 2>/dev/null; then
        # never leave this unnoticed: a child started while the host still
        # has its disk mounted would corrupt the filesystem
        mk_err "could NOT unmount ${R} - something is still using it. Do not launch the child until this succeeds: sudo umount -R ${R}"
    else
        rmdir "${R}" 2>/dev/null || true
    fi
}
trap cleanup EXIT

if [ "${RAM}" = 0 ]; then
mk_step "Mounting child partitions at ${R}"
mk_child_mount "${CHILD_ROOT_DEVICE}" "${CHILD_ROOT_FS}" "${R}" || mk_die "cannot mount the child root (run partition-disk.sh again if its filesystem was changed)"
# Only ever install onto an EMPTY root. Anything already there is either a
# half-finished install or a filesystem a child has run on (untrusted:
# planted symlinks would redirect the root writes below onto the host).
if [ -n "$(ls -A "${R}" 2>/dev/null | grep -vx 'lost+found' || true)" ]; then
    mk_warn "child root partition is not empty - reformatting it (${CHILD_ROOT_FS}) before installing"
    umount "${R}"
    mk_mkfs "${CHILD_ROOT_FS}" "${CHILD_ROOT_DEVICE}" mkultra-root || mk_die "mkfs failed"
    mk_have udevadm && udevadm settle
    mk_config_set CHILD_ROOT_UUID "$(blkid -s UUID -o value "${CHILD_ROOT_DEVICE}")"
    mk_child_mount "${CHILD_ROOT_DEVICE}" "${CHILD_ROOT_FS}" "${R}" || mk_die "mount failed"
fi
# the installed system needs device nodes and setuid programs to be
# unpacked: this fresh, empty filesystem is remounted without nosuid/nodev
mount -o remount,suid,dev "${R}" || mk_die "remount failed"
mkdir -p "${R}/boot" "${R}/data"
# the boot partition is recreated: the child never needs anything from an
# earlier life of it (the kernel is loaded by the host)
mkfs.fat -F 32 -n MKBOOT "${CHILD_BOOT_DEVICE}" >/dev/null || mk_die "formatting the child boot partition failed"
mk_child_mount "${CHILD_BOOT_DEVICE}" vfat "${R}/boot" || mk_die "cannot mount the child boot partition"
# (the data partition is mounted only for the short data-layout step below)
fi

fs_pkgs() { # distro -> filesystem tool packages for the child's own filesystems
    local p="" fs
    [ "${RAM}" = 1 ] && return 0          # no disks, no filesystem tools
    for fs in "${CHILD_ROOT_FS}" "${CHILD_DATA_FS}"; do
        case "${fs}:$1" in
            btrfs:*) p+=" btrfs-progs" ;;
            xfs:*)   p+=" xfsprogs" ;;
            f2fs:*)  p+=" f2fs-tools" ;;
            ext4:fedora) p+=" e2fsprogs" ;;
            ext4:*)  p+=" e2fsprogs" ;;
        esac
    done
    echo "${p}" | tr ' ' '\n' | sort -u | tr '\n' ' '
}

mk_step "Installing base system (${DISTRO})"
case "${DISTRO}" in
    arch)
        mk_have pacstrap || mk_die "pacstrap missing (pacman -S arch-install-scripts)"
        # -G: the host's pacman keyring (it holds a private signing key) stays on the host
        # shellcheck disable=SC2046
        mk_run pacstrap -c -G "${R}" base kmod nftables sudo nano dosfstools pciutils python $(fs_pkgs arch) $([ "${NV}" = true ] && echo nvidia-utils)
        ;;
    debian)
        mk_have debootstrap || mk_die "debootstrap missing (apt install debootstrap)"
        # Same distribution as the host by default. Kali's packages live on
        # http.kali.org under suite kali-rolling (deb.debian.org has no such
        # suite); Ubuntu on archive.ubuntu.com.
        suite="${CHILD_SUITE:-${DET_DISTRO_CODENAME:-stable}}"
        mirror="${CHILD_MIRROR:-http://deb.debian.org/debian}"; kr=""
        case "${DET_DISTRO_ID}" in
            kali)   suite="${CHILD_SUITE:-kali-rolling}"; mirror="${CHILD_MIRROR:-http://http.kali.org/kali}"
                    kr=/usr/share/keyrings/kali-archive-keyring.gpg ;;
            ubuntu) mirror="${CHILD_MIRROR:-http://archive.ubuntu.com/ubuntu}"; kr=/usr/share/keyrings/ubuntu-archive-keyring.gpg ;;
            *)      kr=/usr/share/keyrings/debian-archive-keyring.gpg ;;
        esac
        [ -f "/usr/share/debootstrap/scripts/${suite}" ] || mk_die "debootstrap has no script for '${suite}' - update debootstrap or set CHILD_SUITE"
        # Packages arrive over plain http: the archive signature check is
        # what makes that safe, so it is mandatory.
        if [ -f "${kr}" ]; then kropt=(--keyring="${kr}")
        elif [ "${CHILD_ALLOW_UNVERIFIED:-false}" = true ]; then kropt=(--no-check-gpg); mk_warn "installing the child WITHOUT signature verification (CHILD_ALLOW_UNVERIFIED=true)"
        else mk_die "archive keyring ${kr} not found - install it (kali-archive-keyring / debian-archive-keyring / ubuntu-keyring) so the child's packages can be verified"; fi
        mk_info "debootstrap ${suite} from ${mirror}"
        inc="systemd-sysv,systemd-container,udev,kmod,nftables,sudo,nano,dosfstools,pciutils,python3,$(fs_pkgs debian | tr -s ' ' ',')"; inc="$(sed 's/,,*/,/g;s/,$//' <<< "${inc}")"
        mk_run debootstrap "${kropt[@]}" --include="${inc}" "${suite}" "${R}" "${mirror}"
        ;;
    fedora)
        mk_have dnf || mk_die "dnf missing"
        rel="$( . /etc/os-release; echo "${VERSION_ID}")"
        # shellcheck disable=SC2046
        mk_run dnf -y --installroot="${R}" --releasever="${rel}" --setopt=install_weak_deps=False \
            install @core systemd systemd-container kmod nftables sudo nano dosfstools pciutils python3 $(fs_pkgs fedora)
        ;;
esac
[ -d "${R}/etc" ] && [ -e "${R}/usr/bin" ] || mk_die "the base system did not install (no /etc or /usr/bin in the child root) - see the package manager's output above"

mk_step "Kernel modules for ${KVER}"
mkdir -p "${R}/lib/modules"
mk_run cp -a "/lib/modules/${KVER}" "${R}/lib/modules/"
rm -f "${R}/lib/modules/${KVER}/build" "${R}/lib/modules/${KVER}/source"
if [ "${RAM}" = 1 ] && [ -z "$(child_pci_devices)" ]; then
    # every megabyte here is child memory: drop driver families a child
    # without devices cannot use. A child that is given devices keeps them
    # all - it needs the graphics, USB and input drivers for what it gets.
    for x in drivers/gpu drivers/media drivers/net/wireless drivers/net/ethernet drivers/infiniband drivers/staging drivers/iio drivers/bluetooth sound net/mac80211 net/wireless net/bluetooth; do
        rm -rf "${R}/lib/modules/${KVER}/kernel/${x}"
    done
fi
# firmware for devices handed to the child (GPU, Wi-Fi, NVMe quirks)
if [ "${RAM}" = 0 ] && [ -d /lib/firmware ] && [ -z "$(ls -A "${R}/lib/firmware" 2>/dev/null)" ]; then
    mk_have rsync && mk_run rsync -a /lib/firmware/ "${R}/lib/firmware/" || mk_run cp -a /lib/firmware "${R}/lib/"
elif [ "${RAM}" = 1 ] && [ -n "$(child_pci_devices)" ] && [ "${MK_DRY_RUN:-0}" != 1 ]; then
    # in-memory child: only the firmware files the handed-over devices'
    # drivers name (the whole of /lib/firmware would cost ~1 GB of memory)
    fwn=0
    for mod in $(for d in $(child_pci_devices); do device_modules "${d}"; done | sort -u); do
        while IFS= read -r fw; do
            [ -n "${fw}" ] || continue
            for f in /lib/firmware/${fw} /lib/firmware/${fw}.zst /lib/firmware/${fw}.xz; do
                [ -f "${f}" ] || continue
                mkdir -p "${R}$(dirname "${f}")" && cp -L "${f}" "${R}${f}" && fwn=$((fwn + 1))
            done
        done < <(modinfo -k "${KVER}" -F firmware "${mod}" 2>/dev/null)
    done
    mk_info "firmware for the child's devices: ${fwn} file(s) copied"
    for d in $(child_pci_devices); do
        [[ "$(cat "/sys/bus/pci/devices/${d}/class" 2>/dev/null)" == 0x03* ]] || continue
        mods="$(device_modules "${d}" | tr '\n' ' ')"
        if [ -n "${mods// /}" ]; then
            mk_ok "graphics card ${d}: the child gets ${mods% }"
            # shellcheck disable=SC2086
            [ "${fwn}" -gt 0 ] || [ -z "$(for mod in ${mods}; do modinfo -k "${KVER}" -F firmware "${mod}" 2>/dev/null; done)" ] \
                || mk_warn "this host has no firmware for it - install linux-firmware (Arch, Fedora) or firmware-linux (Debian, Kali) and build the child again"
        else mk_warn "kernel ${KVER} has no driver for graphics card ${d}: the child cannot use its screen"; fi
    done
fi

# ----- NVIDIA open kernel modules, for the child only ------------------------
# Source: Arch's nvidia-open-dkms package, same version as the nvidia-utils
# just installed into the child. It is only downloaded and unpacked - never
# installed on the host, where DKMS would build and load it for the host's
# kernels and taint them. The modules are compiled here against the
# multikernel kernel's build tree and copied into the child's module
# directory. A failure is not fatal: the child is built without them.
build_nvidia_arch() {
    local kbuild="/lib/modules/${KVER}/build" loc pkg bdir src n=0 ko ver log="${MK_LOG_DIR}/nvidia-build.log"
    mkdir -p "${MK_LOG_DIR}" 2>/dev/null || true
    [ -f "${kbuild}/Makefile" ] || { mk_warn "NVIDIA: the kernel build tree (${kbuild}) is not available - it is needed to compile the modules"; return 1; }
    mk_have bsdtar || { mk_warn "NVIDIA: bsdtar is missing (pacman -S libarchive)"; return 1; }
    mk_run pacman -Swdd --noconfirm nvidia-open-dkms || { mk_warn "NVIDIA: could not download nvidia-open-dkms"; return 1; }
    loc="$(pacman -Sddp nvidia-open-dkms 2>/dev/null | tail -1)"
    pkg="$(pacman-conf CacheDir 2>/dev/null | head -1)"; pkg="${pkg:-/var/cache/pacman/pkg/}"; pkg="${pkg%/}/$(basename "${loc}")"
    [ -f "${pkg}" ] || { mk_warn "NVIDIA: downloaded package not found (${pkg})"; return 1; }
    bdir="$(mktemp -d "${MK_STATE}/child/nvidia-build.XXXXXX")" || return 1
    bsdtar -xf "${pkg}" -C "${bdir}" usr/src 2>/dev/null || { mk_warn "NVIDIA: could not unpack ${pkg}"; rm -rf "${bdir}"; return 1; }
    src="$(find "${bdir}/usr/src" -maxdepth 2 -name dkms.conf -printf '%h\n' 2>/dev/null | head -1)"
    [ -n "${src}" ] && [ -f "${src}/Makefile" ] || { mk_warn "NVIDIA: no module source found in ${pkg}"; rm -rf "${bdir}"; return 1; }
    ver="$(basename "${src}")"; ver="${ver#nvidia-}"
    # It refuses a card without an interrupt line, which no card has in a
    # child, though it only ever uses message interrupts (on Hyper-V it knows).
    sed -i '/^static NvBool nv_treat_missing_irq_as_error/,/^}/s/return .*;/return NV_FALSE;/' "${src}/kernel-open/nvidia/nv-pci.c" 2>/dev/null
    grep -A9 '^static NvBool nv_treat_missing_irq_as_error' "${src}/kernel-open/nvidia/nv-pci.c" 2>/dev/null | grep -q 'return NV_FALSE;' \
        || mk_warn "NVIDIA: this release checks for an interrupt line in another way than expected - its driver may refuse the card in the child"
    # kernel modules and user-space libraries must be the same release
    if ls "${R}"/usr/lib/libnvidia-ml.so.*.* >/dev/null 2>&1 && [ ! -e "${R}/usr/lib/libnvidia-ml.so.${ver}" ]; then
        mk_warn "NVIDIA: module source ${ver} and the nvidia-utils in the child differ - they must match; run 'sudo pacman -Syu' and rebuild the child"
    fi
    mk_info "compiling NVIDIA open modules ${ver} for ${KVER} (5-15 minutes; log: ${log})"
    if ! make -C "${src}" -j"$(nproc)" KERNEL_UNAME="${KVER}" SYSSRC="${kbuild}" IGNORE_CC_MISMATCH=1 modules > "${log}" 2>&1; then
        mk_warn "NVIDIA: the modules did not compile against ${KVER} - last lines:"; tail -n 12 "${log}" | sed 's/^/      /' >&2
        rm -rf "${bdir}"; return 1
    fi
    local sighash
    sighash="$(sed -n 's/^CONFIG_MODULE_SIG_HASH="\([^"]*\)"/\1/p' "${kbuild}/.config" 2>/dev/null | head -1)"
    sighash="${sighash:-sha256}"
    mkdir -p "${R}/lib/modules/${KVER}/updates/nvidia"
    while IFS= read -r ko; do
        strip --strip-debug "${ko}" 2>/dev/null || true
        # signed with the kernel's own build key when there is one, so the
        # child can keep module signature checking and lockdown on
        if [ -x "${kbuild}/scripts/sign-file" ] && [ -f "${kbuild}/certs/signing_key.pem" ] && [ -f "${kbuild}/certs/signing_key.x509" ]; then
            if ! "${kbuild}/scripts/sign-file" "${sighash}" "${kbuild}/certs/signing_key.pem" "${kbuild}/certs/signing_key.x509" "${ko}" >> "${log}" 2>&1; then
                mk_warn "NVIDIA: signing $(basename "${ko}") with ${sighash} failed (see ${log})"
                if [ "${CHILD_LOCKDOWN:-integrity}" != none ]; then
                    rm -rf "${bdir}" "${R}/lib/modules/${KVER}/updates/nvidia"
                    return 1
                fi
            fi
        elif [ "${CHILD_LOCKDOWN:-integrity}" != none ]; then
            mk_warn "NVIDIA: kernel build key missing (${kbuild}/certs/signing_key.pem) - unsigned modules would be rejected under CHILD_LOCKDOWN=${CHILD_LOCKDOWN}"
        fi
        install -m 0644 "${ko}" "${R}/lib/modules/${KVER}/updates/nvidia/" && n=$((n + 1))
    done < <(find "${src}" -name 'nvidia*.ko' -type f)
    rm -rf "${bdir}"
    [ "${n}" -gt 0 ] || { mk_warn "NVIDIA: the build produced no modules (see ${log})"; return 1; }
    [ -f "${R}/lib/modules/${KVER}/updates/nvidia/nvidia-drm.ko" ] || mk_warn "NVIDIA: the build has no nvidia-drm module, so the child uses nouveau for the screen"
    # The child loads them at its own boot; nouveau must not grab the card
    # first. nvidia_drm is the one that shows a picture: without it the card
    # computes and the screen stays dark. child/screen.py falls back to nouveau.
    mkdir -p "${R}/etc/modules-load.d" "${R}/etc/modprobe.d"
    printf '%s\n' nvidia nvidia_uvm nvidia_modeset nvidia_drm > "${R}/etc/modules-load.d/mkultra-nvidia.conf"
    printf '%s\n' 'blacklist nouveau' 'options nvidia_drm modeset=1 fbdev=1' > "${R}/etc/modprobe.d/mkultra-nvidia.conf"
    mk_ok "NVIDIA open modules ${ver}: ${n} module(s) installed into the child (not on the host)"
    NV_BUILT="${ver}"
}
NV_BUILT=""
if [ "${NV}" = true ]; then
    mk_step "NVIDIA driver for the child"
    if [ "${MK_DRY_RUN:-0}" = 1 ]; then echo "  [dry-run] would download nvidia-open-dkms, compile its modules against ${KVER} and install them into the child"
    else build_nvidia_arch || mk_warn "the child is built WITHOUT NVIDIA kernel modules: nouveau drives the screen, and the GPU is not usable for compute"; fi
fi
mk_run depmod -b "${R}" "${KVER}"

mk_step "fstab, hostname, console"
if [ "${RAM}" = 1 ]; then
printf '# PROJ-MK-ULTRA child (root in memory)\ntmpfs       /tmp   tmpfs  defaults,nosuid,nodev,mode=1777  0 0\n' > "${R}/etc/fstab"
else
ru=$(blkid -s UUID -o value "${CHILD_ROOT_DEVICE}"); bu=$(blkid -s UUID -o value "${CHILD_BOOT_DEVICE}"); du=$(blkid -s UUID -o value "${CHILD_DATA_DEVICE}")
[ -n "${ru}" ] && [ -n "${bu}" ] && [ -n "${du}" ] || mk_die "could not read the filesystem UUIDs of the child partitions"
# fsck only where the checker is certain to exist (ext4); nofail on /boot
# and /data so that a missing driver there cannot keep the child from booting
rp=0; dp=0; [ "${CHILD_ROOT_FS}" = ext4 ] && rp=1; [ "${CHILD_DATA_FS}" = ext4 ] && dp=2
cat > "${R}/etc/fstab" <<EOF
# PROJ-MK-ULTRA child
UUID=${ru}  /      ${CHILD_ROOT_FS}  defaults,noatime  0 ${rp}
UUID=${bu}  /boot  vfat   defaults,noatime,umask=0077,nofail,x-systemd.device-timeout=10s  0 0
UUID=${du}  /data  ${CHILD_DATA_FS}  defaults,noatime,nosuid,nodev,nofail,x-systemd.device-timeout=30s  0 ${dp}
tmpfs       /tmp   tmpfs  defaults,nosuid,nodev,mode=1777  0 0
EOF
fi
echo "mkultra-agent" > "${R}/etc/hostname"
printf '127.0.0.1 localhost\n::1 localhost\n127.0.1.1 mkultra-agent\n' > "${R}/etc/hosts"
echo "# PROJ-MK-ULTRA child: no network" > "${R}/etc/resolv.conf"
echo "mktty0" >> "${R}/etc/securetty" 2>/dev/null || true
# systemd starts a serial getty only once the tty has a device unit, and
# udev creates those only for the tty names in its own list (ttyS*, hvc*,
# ...). mktty0 is not in it: without this rule the login prompt never comes.
mkdir -p "${R}/etc/udev/rules.d"
printf '%s\n' '# PROJ-MK-ULTRA: give the multikernel console a systemd device unit' \
    'SUBSYSTEM=="tty", KERNEL=="mktty*", TAG+="systemd"' > "${R}/etc/udev/rules.d/99-mkultra-console.rules"
mkdir -p "${R}/etc/systemd/system/getty.target.wants"
systemctl --root="${R}" enable serial-getty@mktty0.service >/dev/null 2>&1 || \
    ln -sf /usr/lib/systemd/system/serial-getty@.service "${R}/etc/systemd/system/getty.target.wants/serial-getty@mktty0.service" 2>/dev/null || true

# The child's own screen and keyboard, when it is given a graphics card.
systemctl --root="${R}" enable getty@tty1.service >/dev/null 2>&1 || \
    ln -sf /usr/lib/systemd/system/getty@.service "${R}/etc/systemd/system/getty.target.wants/getty@tty1.service" 2>/dev/null || true
[ "${DISTRO}" != "${DET_DISTRO_FAMILY}" ] || for f in vconsole.conf default/keyboard; do   # the same keyboard layout
    [ ! -f "/etc/${f}" ] || [ ! -d "$(dirname "${R}/etc/${f}")" ] || cp -L "/etc/${f}" "${R}/etc/${f}"
done
for d in $(child_pci_devices); do
    [[ "$(cat "/sys/bus/pci/devices/${d}/class" 2>/dev/null)" == 0x03* ]] || continue
    mkdir -p "${R}/etc/issue.d"
    printf '%s\n' 'PROJ-MK-ULTRA: this is the isolated child. Log in as agent.' \
        'Ctrl+Alt+Del stops it and gives screen and keyboard back to the host.' '' > "${R}/etc/issue.d/mkultra.issue"
done

mk_step "Network: none (structural) + child-side drop-all firewall"
for s in NetworkManager.service systemd-networkd.service systemd-networkd.socket systemd-networkd-wait-online.service \
         systemd-resolved.service wpa_supplicant.service iwd.service dhcpcd.service sshd.service ssh.service sshd.socket ssh.socket \
         rpcbind.service rpcbind.socket avahi-daemon.service avahi-daemon.socket; do
    systemctl --root="${R}" disable "${s}" >/dev/null 2>&1 || true
    systemctl --root="${R}" mask "${s}" >/dev/null 2>&1 || true
done
# no first-boot wizard asking questions on a console nobody may be watching
systemctl --root="${R}" mask systemd-firstboot.service >/dev/null 2>&1 || true
nft_conf="${R}/etc/nftables.conf"; [ -d "${R}/etc/sysconfig" ] && [ "${DISTRO}" = fedora ] && nft_conf="${R}/etc/sysconfig/nftables.conf"
cat > "${nft_conf}" <<'EOF'
#!/usr/sbin/nft -f
# PROJ-MK-ULTRA child firewall - loaded by the CHILD kernel at its boot.
flush ruleset
table inet mkultra {
    chain input   { type filter hook input priority 0; policy drop; iif "lo" accept; }
    chain forward { type filter hook forward priority 0; policy drop; }
    chain output  { type filter hook output priority 0; policy drop; oif "lo" accept; }
}
EOF
systemctl --root="${R}" enable nftables.service >/dev/null 2>&1 || mk_warn "could not enable nftables.service in the child"

mk_step "Accounts"
pw=""
if [ -n "${PWFILE}" ]; then pw="$(cat "${PWFILE}")"; shred -u "${PWFILE}" 2>/dev/null || rm -f "${PWFILE}"
elif [ "${NOPW}" = 0 ] && [ -z "${KEEPPW}" ] && mk_is_tty; then
    while :; do
        read -r -s -p "  child password for 'agent': " pw; echo
        read -r -s -p "  again: " pw2; echo
        [ -n "${pw}" ] && [ "${pw}" = "${pw2}" ] && break
        mk_warn "empty or mismatched - try again"
    done
fi
# 'agent' is an ordinary user: no wheel, and sudo only for the command that
# puts it into its sandbox (mk_child_install_sandbox). Root inside the child can
# attack the child KERNEL, which is the isolation boundary, so the agent
# should not get there by default (CHILD_AGENT_SUDO=true changes that).
if ! grep -q '^agent:' "${R}/etc/passwd"; then
    sh_agent=/bin/bash; [ -x "${R}/bin/bash" ] || [ -x "${R}/usr/bin/bash" ] || sh_agent=/bin/sh
    useradd -R "${R}" -m -s "${sh_agent}" agent || mk_die "could not create the user 'agent' in the child"
fi
if [ -n "${KEEPPW}" ]; then
    _mk_child_shadow_field "${R}" '!' root && _mk_child_shadow_field "${R}" "${KEEPPW}" agent || mk_die "could not set the child password"
    mk_ok "the password of agent is the one of the previous image; root is locked in the child"
elif [ -n "${pw}" ]; then
    printf '%s' "${pw}" | mk_child_set_password "${R}" || mk_die "could not set the child password"
    mk_ok "password set for agent; root is locked in the child"
else
    mk_child_lock_passwords "${R}" || mk_die "could not lock the child accounts"
    if [ "${RAM}" = 1 ]; then mk_warn "no password given - console login is disabled in this image (rebuild it with a password to log in)"
    else mk_warn "no password given - console login disabled; set one later: sudo mkultra child-passwd"; fi
fi
unset pw pw2 KEEPPW
mk_step "Agent sandbox"
mk_child_install_sandbox "${R}" "$([ "${RAM}" = 1 ] && echo ram || echo disk)" || mk_die "could not install the agent's sandbox in the child"
if [ "${CHILD_AGENT_SUDO}" = true ]; then
    mkdir -p "${R}/etc/sudoers.d"; echo 'agent ALL=(ALL:ALL) ALL' > "${R}/etc/sudoers.d/10-agent"; chmod 0440 "${R}/etc/sudoers.d/10-agent"
    mk_warn "agent has sudo inside the child and runs WITHOUT the sandbox (CHILD_AGENT_SUDO=true)"
fi

# saved with the finished child below: until then the config describes the old one
sandbox="$([ "${CHILD_AGENT_SUDO}" = true ] && echo off || echo on)"

mk_step "Data layout"
# Only on a fresh data partition. A used one belongs to a child that has
# run: its entries may be symlinks, and mkdir/chown through them as root
# would land on the host.
if [ "${RAM}" = 1 ]; then
    agent_ids="$(awk -F: '$1=="agent"{print $3":"$4}' "${R}/etc/passwd")"
    for d in workspace documents downloads config logs; do mkdir -p "${R}/data/${d}" && chown "${agent_ids:-1000:1000}" "${R}/data/${d}"; done
    mk_ok "/data prepared (in memory - its contents do not survive a stop)"
elif mk_child_mount "${CHILD_DATA_DEVICE}" "${CHILD_DATA_FS}" "${R}/data" noexec; then
    if [ -z "$(ls -A "${R}/data" 2>/dev/null | grep -vx 'lost+found' || true)" ]; then
        agent_ids="$(awk -F: '$1=="agent"{print $3":"$4}' "${R}/etc/passwd")"
        for d in workspace documents downloads config logs; do
            mkdir "${R}/data/${d}" && chown "${agent_ids:-1000:1000}" "${R}/data/${d}"
        done
        chmod 0755 "${R}/data"
        mk_ok "/data prepared for the agent"
    else
        mk_info "existing /data kept as it is (not modified from the host)"
    fi
    umount "${R}/data" || mk_die "could not unmount the child data partition"
else
    mk_warn "the data partition was not prepared (see above) - the child will boot without /data"
fi

if [ "${RAM}" = 1 ]; then
    mk_step "Packing the in-memory root image"
    # nothing the running child needs: package caches, documentation
    rm -rf "${R}"/var/cache/apt/archives/*.deb "${R}"/var/lib/apt/lists/* "${R}"/var/cache/pacman/pkg/* "${R}"/var/cache/dnf/* \
           "${R}"/usr/share/doc/* "${R}"/usr/share/man/* "${R}"/usr/share/info/* 2>/dev/null || true
    # the kernel starts /init of an initramfs; here that is the child's own init
    [ -e "${R}/sbin/init" ] || [ -L "${R}/sbin/init" ] || mk_die "the child system has no /sbin/init"
    ln -sfn sbin/init "${R}/init"
    # the kernel opens /dev/console for init before anything is mounted
    [ -e "${R}/dev/console" ] || mknod -m 600 "${R}/dev/console" c 5 1 2>/dev/null || true
    [ -e "${R}/dev/null" ]    || mknod -m 666 "${R}/dev/null" c 1 3 2>/dev/null || true
    size_mib=$(du -sm "${R}" | cut -f1)
    out="$(mk_ramroot_path "${KVER}")"; mkdir -p "$(dirname "${out}")"
    mk_info "unpacked size ${size_mib} MiB - compressing (a minute or two)"
    ( umask 077; MK_GZIP_LEVEL=3 mk_pack_initrd "${R}" "${out}.tmp" ) || { rm -f "${out}.tmp"; mk_die "packing the image failed"; }
    # the old image comes back if the settings of the new one cannot be saved
    rm -f "${out}.old"; [ ! -f "${out}" ] || ln "${out}" "${out}.old" || mk_die "cannot keep the previous image"
    mv -f "${out}.tmp" "${out}" || { rm -f "${out}.tmp" "${out}.old"; mk_die "cannot replace the image"; }
    chmod 0600 "${out}"       # it contains the child's password hashes
    mk_config_set_many CHILD_RAMROOT_MIB "${size_mib}" CHILD_NVIDIA_BUILT "${NV_BUILT}" CHILD_DISTRO "${DISTRO}" \
        CHILD_SANDBOX "${sandbox}" CHILD_ROOT_MODE ram \
        CHILD_BUILD_VERSION "${MK_CHILD_BUILD_VERSION}" CHILD_BUILT_FOR "$(child_pci_devices | tr '\n' ' ' | sed 's/ $//')" || {
        if [ -f "${out}.old" ]; then mv -f "${out}.old" "${out}"; else rm -f "${out}"; fi
        mk_die "the settings of the new image could not be saved - the previous child is unchanged"; }
    rm -f "${out}.old"
    mk_ok "in-memory child root: ${out} ($(( $(stat -c %s "${out}") / 1048576 )) MiB packed, ${size_mib} MiB in the child's memory)"
    need=$(( size_mib * 5 / 2 + 512 ))
    [ "$(mk_size_mib "${CHILD_MEMORY:-0}" 2>/dev/null || echo 0)" -ge "${need}" ] || mk_warn "CHILD_MEMORY=${CHILD_MEMORY:-unset} is small for this image: the root may use at most half of the child's memory. Give the child at least $(( (need + 1023) / 1024 ))G (sudo mkultra config set CHILD_MEMORY ...)"
    exit 0
fi
mk_step "Child initramfs (built on the host, generic)"
mk_build_child_initrd "${KVER}"

mk_config_set_many CHILD_DISTRO "${DISTRO}" CHILD_NVIDIA_BUILT "${NV_BUILT}" CHILD_SANDBOX "${sandbox}" CHILD_ROOT_MODE disk \
    CHILD_BUILD_VERSION "${MK_CHILD_BUILD_VERSION}" CHILD_BUILT_FOR "$(child_pci_devices | tr '\n' ' ' | sed 's/ $//')" \
    || mk_die "the child is ready, but its settings could not be saved"
mk_ok "child OS installed on $(mk_disks_under "${CHILD_ROOT_DEVICE}" | head -1)"
