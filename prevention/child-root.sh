#!/usr/bin/env bash
# prevention/child-root.sh - helper: mount the child root for offline checks/edits
# (source it after lib/common.sh and a loaded config)
#   mk_child_root_mount ro|rw   prints the mountpoint; refuses while any
#                               instance exists or the device is mounted
#   mk_child_root_umount DIR
# The child's filesystem is untrusted once a child has run: it is mounted
# nosuid,nodev (ro: also noexec), only as the filesystem type it was created
# with, and callers must build paths inside it with mk_child_path.
. "$(dirname "${BASH_SOURCE[0]}")/../lib/backend.sh"
mk_child_root_mount() {
    local mode="${1:-ro}" m opts=""
    [ "${CHILD_ROOT_MODE:-disk}" = disk ] && [ -b "${CHILD_ROOT_DEVICE:-}" ] || { mk_err "no child root disk configured or present"; return 1; }
    if mountpoint -q "${MK_SYSFS}" 2>/dev/null && [ -n "$(mk_instances)" ]; then mk_err "a child instance exists - stop it first: sudo mkultra stop --all --release"; return 1; fi
    mk_dev_mounted "${CHILD_ROOT_DEVICE}" && { mk_err "${CHILD_ROOT_DEVICE} is already mounted"; return 1; }
    m=$(mktemp -d /run/mkultra-check.XXXXXX) || return 1
    [ "${mode}" = ro ] && opts="ro,noexec"
    mk_child_mount "${CHILD_ROOT_DEVICE}" "${CHILD_ROOT_FS:-ext4}" "${m}" "${opts}" || { rmdir "${m}"; return 1; }
    echo "${m}"
}
mk_child_root_umount() {
    [ -n "${1:-}" ] || return 0
    sync
    if mountpoint -q "$1" 2>/dev/null && ! umount "$1"; then
        mk_err "could not unmount $1 - do not launch the child until it is unmounted (sudo umount $1)"
        return 1
    fi
    rmdir "$1" 2>/dev/null || true
}
