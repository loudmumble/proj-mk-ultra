#!/usr/bin/env bash
# setup-filesystem-isolation.sh - verify the child filesystem boundary
#
# Checks (read-only). With --fix, a host fstab line that auto-mounts a child
# partition (v1 wrote one for the data partition) is removed; without it,
# such a line is reported as a problem:
#   - host fstab does not auto-mount any child partition
#   - child fstab mounts /data nosuid,nodev and /tmp as tmpfs
#   - child filesystems are clean (fsck -n, only while unmounted)
# v1 mounted the child data partition on the host, ran 'e2fsck -f -y' on it
# WHILE MOUNTED and chown -R'ed all user data on every run.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/../lib/common.sh"; mk_load_config
. "${SCRIPT_DIR}/child-root.sh"
mk_require_root
FIX=0; [ "${1:-}" = --fix ] && FIX=1
fail=0
mk_step "Host fstab"
for v in CHILD_BOOT_DEVICE CHILD_ROOT_DEVICE CHILD_DATA_DEVICE; do
    dev="${!v:-}"; [ -b "${dev}" ] || continue
    uuid=$(blkid -s UUID -o value "${dev}" 2>/dev/null)
    # (a filesystem UUID is hex digits and dashes; anything else is not used in a pattern)
    [[ "${uuid}" =~ ^[0-9A-Fa-f-]+$ ]] || uuid=""
    if [ -n "${uuid}" ] && grep -q "^UUID=${uuid}[[:space:]]" /etc/fstab; then
        if [ "${FIX}" = 1 ]; then
            mk_backup /etc/fstab
            sed -i "\|^UUID=${uuid}[[:space:]]|d" /etc/fstab
            mk_ok "removed host fstab entry for ${v}"
        else
            mk_err "host /etc/fstab mounts the child partition ${v} (UUID=${uuid}) - remove that line (or run this script with --fix)"; fail=1
        fi
    else
        mk_ok "${v} not in host fstab"
    fi
done
mk_step "Child fstab"
if R=$(mk_child_root_mount ro); then
    trap 'mk_child_root_umount "${R}"' EXIT
    # untrusted tree: resolve the path inside the child root, read it as data
    FST="$(mk_child_path "${R}" /etc/fstab)" || FST=""
    if [ -n "${FST}" ] && [ -f "${FST}" ] && [ ! -L "${FST}" ]; then
        dline="$(grep -E '^[^#]*[[:space:]]/data[[:space:]]' "${FST}" | head -1 || true)"
        if grep -q 'nosuid' <<< "${dline}" && grep -q 'nodev' <<< "${dline}"; then mk_ok "/data: nosuid,nodev"
        else mk_err "/data not nosuid,nodev in child fstab"; fail=1; fi
        if grep -qE '^tmpfs[[:space:]]+/tmp[[:space:]]' "${FST}"; then mk_ok "/tmp: tmpfs"; else mk_warn "/tmp not tmpfs in child"; fi
    else
        mk_warn "the child has no readable /etc/fstab"
    fi
    mk_child_root_umount "${R}"; trap - EXIT
    mk_step "Filesystem check (read-only)"
    for v in CHILD_ROOT_DEVICE CHILD_DATA_DEVICE; do
        dev="${!v:-}"; [ -b "${dev}" ] || continue
        fs=$(blkid -s TYPE -o value "${dev}" 2>/dev/null)
        case "${fs}" in
            ext4) e2fsck -n "${dev}" >/dev/null 2>&1 && mk_ok "${v} clean" || { mk_warn "${v}: e2fsck -n reports issues"; } ;;
            btrfs) btrfs check --readonly "${dev}" >/dev/null 2>&1 && mk_ok "${v} clean" || mk_warn "${v}: btrfs check reports issues" ;;
            *) mk_info "${v}: ${fs} - no offline check" ;;
        esac
    done
else
    mk_info "child root not checkable now (running, absent, or initramfs-only)"
fi
exit ${fail}
