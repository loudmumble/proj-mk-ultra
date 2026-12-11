#!/usr/bin/env bash
# recovery.sh - bring the agent back after an incident
#
#   1. show state (taint, instances, boot integrity)
#   2. stop anything still running and return resources
#   3. optionally restore /data from a preserve-data archive (child stopped)
#   4. relaunch the agent through the kerf backend
#
# Usage: sudo response/recovery.sh [--restore ARCHIVE] [--no-launch]

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/../scripts/lib-hardware.sh"
mk_load_config

RESTORE=""; LAUNCH=1
while [ $# -gt 0 ]; do
    case "$1" in
        --restore) RESTORE="$2"; shift ;; --no-launch) LAUNCH=0 ;;
        --install) mk_ok "recovery ready (nothing to install)"; exit 0 ;;
    esac
    shift
done
mk_require_root

mk_step "State"
read -r t b <<< "$(assess_host_taint)"; mk_info "host taint: ${t} (${b})"
bash "${SCRIPT_DIR}/../detection/monitor-boot-integrity.sh" --verify || mk_warn "boot chain differs from baseline - investigate before relaunching"

mk_step "Stop + release"
mk_stop_all release || mk_warn "stop reported problems"

if [ -n "${RESTORE}" ]; then
    mk_step "Restore /data from ${RESTORE}"
    [ -f "${RESTORE}" ] || mk_die "archive not found"
    [ -b "${CHILD_DATA_DEVICE:-}" ] || mk_die "child data device absent"
    [ -z "$(mk_instances)" ] || mk_die "instance still present"
    # Extracting as root into a filesystem the child controlled would follow
    # symlinks it planted there. Restore therefore goes onto a FRESH
    # filesystem; tar itself defers symlinks contained in the archive.
    mk_dev_mounted "${CHILD_DATA_DEVICE}" && mk_die "${CHILD_DATA_DEVICE} is mounted"
    case "${RESTORE}" in *.tar.zst|*.tar.gz) ;; *) mk_die "not a preserve-data archive (.tar.zst or .tar.gz): ${RESTORE}" ;; esac
    mk_confirm_typed RESTORE "The child /data partition will be REFORMATTED (${CHILD_DATA_FS}), then filled from ${RESTORE}. Anything newer than the archive is lost." || mk_die "cancelled"
    # keep the filesystem UUID: the child's fstab mounts /data by it
    olduuid=$(blkid -s UUID -o value "${CHILD_DATA_DEVICE}" 2>/dev/null || true)
    mk_mkfs "${CHILD_DATA_FS}" "${CHILD_DATA_DEVICE}" mkultra-data "${olduuid}" || mk_die "mkfs failed"
    m=$(mktemp -d /run/mkultra-restore.XXXXXX) || mk_die "mktemp failed"
    mk_child_mount "${CHILD_DATA_DEVICE}" "${CHILD_DATA_FS}" "${m}" noexec || { rmdir "${m}"; mk_die "mount failed"; }
    trc=0
    case "${RESTORE}" in *.zst) tar -C "${m}" --zstd --numeric-owner -xpf "${RESTORE}" || trc=$? ;; *) tar -C "${m}" --numeric-owner -xzpf "${RESTORE}" || trc=$? ;; esac
    sync; umount "${m}" || mk_die "could not unmount ${m} - do not launch the child until it is unmounted"
    rmdir "${m}"
    [ "${trc}" = 0 ] || mk_die "extracting ${RESTORE} failed (tar exit ${trc}) - /data is incomplete; fix the cause and run the restore again"
    mk_ok "restored"
fi

if [ "${LAUNCH}" = 1 ]; then
    mk_step "Relaunch"
    "${MK_ROOT}/bin/mkultra" launch agent && rm -f /run/motd.d/mkultra && mk_ok "agent running" || mk_die "relaunch failed - sudo mkultra report"
fi
