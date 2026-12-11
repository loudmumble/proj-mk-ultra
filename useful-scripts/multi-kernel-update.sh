#!/usr/bin/env bash
# multi-kernel-update.sh - one entry point for the update scripts
#
# The v1 version of this script built and installed kernels on its own
# (make install, copies into a mounted child root, "rollback" by overwriting
# /boot/vmlinuz-linux). That bypassed the boot entries, the pinned source,
# and every check that keeps writes to the child disk off the host. It now
# only dispatches to the scripts that do each job properly:
#
#   status        kernel track, pin, built commit, kerf version
#   mainstream    update/update-mainstream.sh     (distribution packages)
#   multikernel   update/update-multikernel.sh    (rebuild the multikernel kernel,
#                                                  refresh boot entries, sync the child)
#   child         update/sync-child-kernel.sh     (modules + firmware onto the child disk)
#   all           mainstream, then multikernel
# Rolling back a kernel: reboot and pick your previous boot entry; the
# files of earlier kernels stay in /boot and /lib/modules.
#
# Usage: sudo useful-scripts/multi-kernel-update.sh <command> [--dry-run]
set -uo pipefail
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
. "${here}/../lib/common.sh"
mk_load_config
cmd="${1:-help}"; shift || true
case "${cmd}" in
    status)
        echo "  running kernel   $(uname -r)"
        echo "  multikernel      ${HOST_KERNEL_VERSION:-not built yet}"
        echo "  track            ${KERNEL_TRACK}  (pinned commit: ${KERNEL_PINNED_COMMIT})"
        echo "  built from       ${KERNEL_BUILT_COMMIT:-?} (${KERNEL_BUILT_DATE:-?})"
        echo "  kerf             ${KERF_VERSION:-not installed}"
        echo "  source tree      ${KERNEL_SRC}$([ -d "${KERNEL_SRC}/.git" ] || echo ' (not present)')" ;;
    mainstream)  exec bash "${here}/../update/update-mainstream.sh" --force "$@" ;;
    multikernel|build|update) exec bash "${here}/../update/update-multikernel.sh" "$@" ;;
    child|modules) exec bash "${here}/../update/sync-child-kernel.sh" "$@" ;;
    all)
        bash "${here}/../update/update-mainstream.sh" --force "$@" || mk_die "distribution update failed - multikernel not rebuilt"
        exec bash "${here}/../update/update-multikernel.sh" "$@" ;;
    rollback) mk_info "to go back to an earlier kernel, reboot and choose its boot entry (nothing is overwritten by updates)"; exit 0 ;;
    *) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; [ "${cmd}" = help ] || exit 1 ;;
esac
