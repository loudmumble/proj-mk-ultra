#!/usr/bin/env bash
# complete-uninstall.sh - remove PROJ-MK-ULTRA (mkultra uninstall)
#
# Reverses what the installer recorded in /var/lib/mkultra/install.manifest:
# stops the child and returns its resources, disables units, removes boot
# entries and hooks, restores backed-up files, removes installed files.
#
# NOT removed unless asked: the multikernel kernel in /boot + its modules,
# the kernel source tree, and the child disk.
# The child disk is only ever wiped by explicit choice, and only the disk
# recorded as CHILD_DISK - never "every other disk" (v1 offered all disks,
# and on NVMe/LUKS hosts mis-detected the root disk).
#
# Usage: sudo scripts/complete-uninstall.sh [--keep-config] [--dry-run]

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/../lib/common.sh"
. "${SCRIPT_DIR}/../lib/detect.sh"
. "${SCRIPT_DIR}/../lib/backend.sh"
. "${SCRIPT_DIR}/../lib/bootloader.sh"
KEEP_CONF=0
for a in "$@"; do case "${a}" in --keep-config) KEEP_CONF=1 ;; --dry-run) MK_DRY_RUN=1 ;; esac; done
mk_require_root
mk_load_config

mk_step "Uninstall PROJ-MK-ULTRA"
mk_confirm_typed UNINSTALL "This removes PROJ-MK-ULTRA services, boot entries and files." || { mk_info "cancelled"; exit 0; }

mk_step "Stop child"
if grep -qw multikernel /proc/filesystems 2>/dev/null; then
    if [ "${MK_DRY_RUN:-0}" = 1 ]; then echo "  [dry-run] stop every instance and release the pool"
    else mk_stop_all release || mk_warn "stop reported problems"; fi
fi

mk_step "Services"
for u in mkultra-launch.service mkultra-pool.service mkultra-watch.service mkultra-relay.service mkultra-audit.timer mkultra-audit.service mkultra-update.timer mkultra-update.service \
         mk-baseline.service suspicious-watch.service suspicious-updates.timer suspicious-updates.service; do
    if [ "${MK_DRY_RUN:-0}" = 1 ]; then echo "  [dry-run] systemctl disable --now ${u}"
    else systemctl disable --now "${u}" >/dev/null 2>&1 || true; fi
    [ -f "/etc/systemd/system/${u}" ] && mk_run rm -f "/etc/systemd/system/${u}"
done
mk_run systemctl daemon-reload

mk_step "Boot entries"
mk_detect_all >/dev/null 2>&1; mk_detect_load
mk_boot_entries_remove

mk_step "Files recorded at install"
if [ -f "${MK_MANIFEST}" ]; then
    tac "${MK_MANIFEST}" | while read -r kind path extra; do
        case "${path}" in /*) ;; *) continue ;; esac
        case "${kind}" in
            backup) [ -e "${extra}" ] && mk_run cp -a "${extra}" "${path}" && mk_ok "restored ${path}" ;;
            file|bootentry)
                case "${path}" in /boot/vmlinuz-*|/boot/initramfs-*|/boot/initrd.img-*|/boot/System.map-*|/boot/config-*) continue ;; esac
                [ -e "${path}" ] && mk_run rm -f "${path}" ;;
            dir)
                # only ever remove directories of our own
                case "${path}" in "${MK_PREFIX}"|"${MK_PREFIX}"/*) ;; *) continue ;; esac
                [ "${MK_PREFIX}" != "/" ] && [ -n "${MK_PREFIX}" ] || continue
                [ -d "${path}" ] && mk_run rm -rf "${path}" ;;
            unit) ;;
        esac
    done
else
    mk_warn "no install manifest - removing known locations only"
fi
for f in /etc/pacman.d/hooks/95-mkultra.hook /etc/kernel/postinst.d/zz-mkultra /etc/apt/apt.conf.d/99mkultra \
         /etc/kernel/install.d/95-mkultra.install /etc/initramfs/post-update.d/zz-mkultra /usr/local/bin/mkultra \
         /usr/bin/mkultra /usr/local/bin/kerf \
         /etc/modprobe.d/suspicious-signing.conf /etc/systemd/nspawn/local_agent.nspawn; do
    [ -e "${f}" ] && mk_run rm -f "${f}"
done
mk_run rm -f /run/motd.d/mkultra /run/motd.d/mkultra-boot
# files restored above (/etc/default/grub, loader.conf) only take effect in
# the generated GRUB configuration after it is rebuilt
if [ "${DET_BOOTLOADER:-}" = grub ]; then _grub_regen >/dev/null 2>&1 || mk_warn "run update-grub / grub-mkconfig to finish restoring your GRUB settings"; fi

mk_step "Multikernel kernel"
if [ -n "${HOST_KERNEL_VERSION:-}" ] && [ -d "/lib/modules/${HOST_KERNEL_VERSION}" ]; then
    if mk_confirm "Also remove the multikernel kernel ${HOST_KERNEL_VERSION} from /boot and /lib/modules?" n; then
        [ "$(uname -r)" = "${HOST_KERNEL_VERSION}" ] && mk_warn "that kernel is RUNNING - removing its files is safe only if another entry boots"
        mk_run rm -f "/boot/vmlinuz-${HOST_KERNEL_VERSION}" "/boot/System.map-${HOST_KERNEL_VERSION}" "/boot/config-${HOST_KERNEL_VERSION}" \
              "/boot/initramfs-${HOST_KERNEL_VERSION}.img" "/boot/initrd.img-${HOST_KERNEL_VERSION}"
        case "${HOST_KERNEL_VERSION}" in */*|.|..|"") mk_err "odd kernel version '${HOST_KERNEL_VERSION}' - not removing modules" ;; *) mk_run rm -rf "/lib/modules/${HOST_KERNEL_VERSION}" ;; esac
        [ "${DET_BOOTLOADER:-}" = grub ] && { _grub_regen >/dev/null 2>&1 || true; }
    else mk_info "kept (remove later by hand if wanted)"; fi
fi

mk_step "Child disk"
if [ -n "${CHILD_DISK:-}" ] && [ -b "${CHILD_DISK}" ]; then
    name=$(basename "$(readlink -f "${CHILD_DISK}")")
    if grep -qw "${name}" <<< "$(mk_host_disks)" || mk_disk_in_use "/dev/${name}"; then
        mk_err "CHILD_DISK (/dev/${name}) is in use by this host (mounted or root disk) - not touching it"
    elif mk_confirm "Erase the partition table of the child disk ${CHILD_DISK} (/dev/${name})?" n \
         && mk_confirm_typed "WIPE-${name}" "All data on /dev/${name} will be lost."; then
        mk_run wipefs -a "/dev/${name}" && mk_ok "child disk wiped"
    else mk_info "child disk kept"; fi
fi

mk_step "State"
if [ "${KEEP_CONF}" = 1 ]; then mk_info "keeping ${MK_ETC} and ${MK_STATE}"
else
    for d in "${MK_STATE}" "${MK_LOG_DIR}" "${MK_RUN}" "${MK_ETC}"; do mk_rm_own_dir "${d}" || true; done
fi
mk_ok "PROJ-MK-ULTRA removed. Reboot into one of your normal entries."
