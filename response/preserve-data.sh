#!/usr/bin/env bash
# preserve-data.sh - snapshot the child's /data partition, safely
#
# Rules (v1 broke all three):
#   - never while any child instance exists (two kernels on one filesystem
#     corrupts it)
#   - always READ-ONLY, nosuid,nodev,noexec; ext4/xfs also skip journal
#     replay so the host kernel never writes the child's metadata
#   - check free space before archiving
#
# Usage: preserve-data.sh [--tag NAME] [--dest DIR]
#   default destination: /var/lib/mkultra/backups

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/../lib/common.sh"
. "${SCRIPT_DIR}/../lib/backend.sh"
mk_load_config

TAG="$(date +%Y%m%d-%H%M%S)"; DEST="${MK_STATE}/backups"
while [ $# -gt 0 ]; do
    case "$1" in
        --tag) TAG="$2"; shift ;; --dest) DEST="$2"; shift ;;
        --install) mk_ok "data preservation ready (nothing to install)"; exit 0 ;;
    esac
    shift
done
mk_require_root
dev="${CHILD_DATA_DEVICE:-}"
[ -n "${dev}" ] && [ -b "${dev}" ] || mk_die "child data device not set or absent (${dev:-unset})"
if mountpoint -q "${MK_SYSFS}" 2>/dev/null && [ -n "$(mk_instances)" ]; then
    mk_die "a child instance exists - stop it first (sudo mkultra stop --all --release)"
fi
mk_dev_mounted "${dev}" && mk_die "${dev} is already mounted somewhere - refusing"
TAG="$(tr -c 'A-Za-z0-9._-' '_' <<< "${TAG}" | sed 's/_*$//')"

# only the filesystem type the partition was created with (mk_child_mount)
fs="${CHILD_DATA_FS:-ext4}"
opts="ro,noexec"
case "${fs}" in ext4) opts+=",noload" ;; xfs) opts+=",norecovery" ;; btrfs) opts+=",rescue=nologreplay" ;; esac
mnt=$(mktemp -d /run/mkultra-data.XXXXXX)
trap 'umount "${mnt}" 2>/dev/null; rmdir "${mnt}" 2>/dev/null' EXIT
mk_child_mount "${dev}" "${fs}" "${mnt}" "${opts}" || mk_die "read-only mount failed"

need=$(du -sB1 "${mnt}" 2>/dev/null | cut -f1); mkdir -p -m 0700 "${DEST}"; chmod 0700 "${DEST}"; umask 077
free=$(df -B1 --output=avail "${DEST}" | tail -1)
[ "${need:-0}" -lt "${free:-0}" ] || mk_die "not enough space in ${DEST} ($(( need / 1048576 )) MiB needed)"
out="${DEST}/child-data-${TAG}.tar.zst"
if mk_have zstd && tar -C "${mnt}" --one-file-system --sparse --zstd -cf "${out}" . 2>/dev/null; then :
else
    rm -f "${out}"; out="${DEST}/child-data-${TAG}.tar.gz"
    tar -C "${mnt}" --one-file-system --sparse -czf "${out}" . || { rm -f "${out}"; mk_die "archiving failed"; }
fi
chmod 600 "${out}"
mk_ok "child data archived: ${out} (files: $(find "${mnt}" -xdev -type f | wc -l))"
mk_info "archive contents came from an untrusted child - inspect in a sandbox"
