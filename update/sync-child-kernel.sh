#!/usr/bin/env bash
# sync-child-kernel.sh - give the child disk the modules/firmware of the
# current multikernel kernel (after a kernel rebuild) and rebuild the
# child initramfs.
#
# The child boots the HOST's multikernel image via kerf load, so only
# /lib/modules/<kver> and firmware need syncing - never the host's /boot
# (v1 rsync'd /boot with --delete, wiping the child's boot partition).
# Refuses while any child instance exists.
#
# Usage: sudo update/sync-child-kernel.sh [--dry-run]

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/../lib/common.sh"
. "${SCRIPT_DIR}/../lib/detect.sh"
. "${SCRIPT_DIR}/../lib/backend.sh"
mk_load_config; mk_detect_load
[ "${1:-}" = --dry-run ] && MK_DRY_RUN=1
[ "${1:-}" = --install ] && { mk_ok "nothing to install"; exit 0; }
mk_require_root
KVER="${HOST_KERNEL_VERSION:?HOST_KERNEL_VERSION not set}"
[ -d "/lib/modules/${KVER}" ] || mk_die "/lib/modules/${KVER} missing"
if [ "${CHILD_ROOT_MODE}" = ram ]; then
    mk_info "the child's root is an in-memory image: rebuild it for ${KVER} with"
    mk_info "  sudo bash ${MK_ROOT}/pre-install/install-child-kernel.sh --ram"
    [ -f "${MK_STATE}/child/ramroot-${KVER}.img" ] || mk_warn "there is no image for ${KVER} yet - the child cannot start until it is rebuilt"
    exit 0
fi
if [ "${CHILD_ROOT_MODE}" != disk ]; then
    mk_ok "initramfs-only child - it has no disk to sync"; exit 0
fi
[ -b "${CHILD_ROOT_DEVICE:-}" ] || mk_die "child root device absent (${CHILD_ROOT_DEVICE:-unset})"
if mountpoint -q "${MK_SYSFS}" 2>/dev/null && [ -n "$(mk_instances)" ]; then mk_die "stop the child first: sudo mkultra stop --all --release"; fi
mk_dev_mounted "${CHILD_ROOT_DEVICE}" && mk_die "${CHILD_ROOT_DEVICE} is mounted elsewhere"
mk_have rsync || mk_die "rsync is not installed"
if [ "${MK_DRY_RUN:-0}" = 1 ]; then
    echo "  [dry-run] mount ${CHILD_ROOT_DEVICE}, rsync /lib/modules/${KVER} and /lib/firmware into it, rebuild the child initramfs"
    exit 0
fi

R=$(mktemp -d /run/mkultra-sync.XXXXXX)
trap 'sync; if mountpoint -q "${R}"; then umount "${R}" || { mk_err "could not unmount ${R} - do not launch the child until it is unmounted"; exit 1; }; fi; rmdir "${R}" 2>/dev/null' EXIT
mk_child_mount "${CHILD_ROOT_DEVICE}" "${CHILD_ROOT_FS}" "${R}" || mk_die "mount failed"
mk_step "Modules ${KVER}"
# The child has run: its filesystem is untrusted. Resolve destinations the
# way a chroot would so a planted symlink (e.g. /lib/modules -> /etc)
# cannot redirect these root writes (and rsync --delete) onto the HOST.
MODDST="$(mk_child_path "${R}" "/lib/modules/${KVER}")" || mk_die "child /lib/modules path does not resolve"
FWDST="$(mk_child_path "${R}" /lib/firmware)" || mk_die "child /lib/firmware path does not resolve"
# nor onto the child's other files, through a link planted there
case "${MODDST}" in "${R}/lib/modules/${KVER}"|"${R}/usr/lib/modules/${KVER}") ;; *) mk_die "the child's /lib/modules/${KVER} leads elsewhere (${MODDST#"${R}"}) - nothing was copied" ;; esac
case "${FWDST}" in "${R}/lib/firmware"|"${R}/usr/lib/firmware") ;; *) mk_die "the child's /lib/firmware leads elsewhere (${FWDST#"${R}"}) - nothing was copied" ;; esac
mkdir -p "${MODDST}" "${FWDST}" || mk_die "cannot create the module/firmware directories in the child"
# NVIDIA's driver was compiled into the child for the kernel before, and is not
# on this host: say so, or a launch would count on it for the screen
if [ -n "${CHILD_NVIDIA_BUILT:-}" ]; then
    nv="${CHILD_NVIDIA_BUILT}"; mk_config_set CHILD_NVIDIA_BUILT "" || mk_die "the settings could not be saved"
    mk_warn "NVIDIA's own driver (${nv}) in the child does not work with this kernel. To compute on that card, install the child again: sudo bash ${MK_ROOT}/pre-install/install-child-kernel.sh (erases its system, /data stays)"
fi
# modules.dep & co. are copied from the host's depmod output; depmod is not
# run against the untrusted tree.
mk_run rsync -a --delete --exclude build --exclude source "/lib/modules/${KVER}/" "${MODDST}/" || mk_die "copying the modules failed (is the child root full?)"
mk_step "Firmware"
if [ -d /lib/firmware ]; then mk_run rsync -a /lib/firmware/ "${FWDST}/" || mk_warn "copying firmware failed (is the child root full?)"; fi
mk_step "Child initramfs"
mk_build_child_initrd "${KVER}" || mk_die "child initramfs build failed"
mk_ok "child synced to ${KVER}"
