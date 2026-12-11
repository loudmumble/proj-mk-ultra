#!/usr/bin/env bash
# btrfs-snapshot.sh - snapshots of the child's root filesystem (btrfs children only)
#
#   create [NAME]      read-only snapshot of the child's current root
#   list               snapshots and which subvolume is the current root
#   rollback NAME      make a snapshot the child's root for its next launch
#   cleanup [KEEP]     delete all but the newest KEEP snapshots (default: BTRFS_SNAPSHOT_KEEP)
#
# How it fits the PROJ-MK-ULTRA layout: the child mounts its root partition
# without naming a subvolume, i.e. it gets the filesystem's DEFAULT
# subvolume. Snapshots live in /mkultra-snapshots at the top of the
# filesystem. A rollback makes a writable copy of the chosen snapshot
# (mkultra-root-<time>) and sets that as the default subvolume; the root
# that was in use stays on the disk untouched until you delete it.
# After a rollback run update/sync-child-kernel.sh: the restored root holds
# the kernel modules of the time the snapshot was taken.
#
# Refuses while any child instance exists. Needs BTRFS_SNAPSHOT_ENABLE=true
# and a btrfs child root. NOTE: written against the btrfs-progs command set
# but not yet exercised on a real child disk - try 'create' and 'list' first.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
. "${SCRIPT_DIR}/../lib/common.sh"
. "${SCRIPT_DIR}/../lib/backend.sh"
mk_load_config

cmd="${1:-help}"
case "${cmd}" in help|-h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;; esac
mk_require_root
[ "${BTRFS_SNAPSHOT_ENABLE:-false}" = true ] || { mk_info "snapshots are disabled (BTRFS_SNAPSHOT_ENABLE=false in ${MK_CONF})"; exit 0; }
mk_have btrfs || mk_die "btrfs-progs is not installed"
DEV="${CHILD_ROOT_DEVICE:-}"
[ "${CHILD_ROOT_MODE:-disk}" = disk ] && [ -b "${DEV}" ] || mk_die "no child root disk configured or present"
[ "${CHILD_ROOT_FS:-}" = btrfs ] || mk_die "the child root is ${CHILD_ROOT_FS:-unknown}, not btrfs - snapshots are not available"
if mountpoint -q "${MK_SYSFS}" 2>/dev/null && [ -n "$(mk_instances)" ]; then mk_die "a child instance exists - stop it first: sudo mkultra stop --all --release"; fi
mk_dev_mounted "${DEV}" && mk_die "${DEV} is mounted - unmount it first"

MNT="$(mktemp -d /run/mkultra-snap.XXXXXX)" || mk_die "mktemp failed"
cleanup() { sync; if mountpoint -q "${MNT}"; then umount "${MNT}" || mk_err "could not unmount ${MNT} - do not launch the child until it is unmounted"; fi; rmdir "${MNT}" 2>/dev/null || true; }
trap cleanup EXIT
# top of the filesystem (subvolid=5), whatever the default subvolume is
mk_child_mount "${DEV}" btrfs "${MNT}" "noexec,subvolid=5" || mk_die "cannot mount the child root filesystem"
SN="${MNT}/mkultra-snapshots"
name_ok() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] && [ "$1" != . ] && [ "$1" != .. ]; }
snapdir() { # the child controls this filesystem: never follow a link it planted
    [ -L "${SN}" ] && mk_die "${SN#"${MNT}"} is a symbolic link on the child disk - refusing"
    [ -e "${SN}" ] && [ ! -d "${SN}" ] && mk_die "${SN#"${MNT}"} exists on the child disk and is not a directory"
    return 0
}
is_subvol() { [ -d "$1" ] && [ ! -L "$1" ] && btrfs subvolume show "$1" >/dev/null 2>&1; }
# current root = the default subvolume: prints its directory under MNT
current_root() {
    local d id path
    d="$(btrfs subvolume get-default "${MNT}")" || return 1
    id="$(awk '{print $2}' <<< "${d}")"
    if [ "${id}" = 5 ]; then echo "${MNT}"; return 0; fi
    path="$(sed -n 's/^.* path //p' <<< "${d}")"
    [ -n "${path}" ] || return 1
    case "/${path}/" in */../*) return 1 ;; esac
    echo "${MNT}/${path}"
}

case "${cmd}" in
    create)
        name="${2:-child-$(date +%Y%m%d-%H%M%S)}"
        name_ok "${name}" || mk_die "snapshot names: letters, digits, . _ - (max 64)"
        snapdir; [ -d "${SN}" ] || mkdir "${SN}" || mk_die "cannot create the snapshot directory"
        [ -e "${SN}/${name}" ] || [ -L "${SN}/${name}" ] && mk_die "a snapshot named ${name} already exists"
        src="$(current_root)" || mk_die "cannot determine the child's current root subvolume"
        is_subvol "${src}" || mk_die "the child's current root (${src#"${MNT}"}) is not a subvolume"
        btrfs subvolume snapshot -r "${src}" "${SN}/${name}" >/dev/null || mk_die "snapshot failed"
        mk_log INFO "btrfs snapshot created: ${name}"
        mk_ok "snapshot ${name} created (of ${src#"${MNT}"}/)" ;;
    list)
        cur="$(current_root)" || cur=""
        mk_info "current root subvolume: ${cur#"${MNT}"}/"
        snapdir
        n=0
        for s in "${SN}"/*; do
            is_subvol "${s}" || continue
            n=$((n + 1))
            echo "  $(basename "${s}")   $(btrfs subvolume show "${s}" 2>/dev/null | sed -n 's/^[[:space:]]*Creation time:[[:space:]]*//p')"
        done
        [ "${n}" = 0 ] && mk_info "no snapshots"
        old="$(for r in "${MNT}"/mkultra-root-*; do is_subvol "${r}" && [ "${r}" != "${cur}" ] && basename "${r}"; done | tr '\n' ' ')"
        [ -n "${old}" ] && mk_info "earlier roots still on the disk (not in use): ${old}"
        exit 0 ;;
    rollback)
        name="${2:-}"; name_ok "${name}" || mk_die "usage: $0 rollback NAME   (see: $0 list)"
        snapdir; is_subvol "${SN}/${name}" || mk_die "no snapshot named ${name}"
        new="mkultra-root-$(date +%Y%m%d-%H%M%S)"
        [ -e "${MNT}/${new}" ] || [ -L "${MNT}/${new}" ] && mk_die "${new} already exists - try again in a second"
        mk_confirm_typed ROLLBACK "The child will start from snapshot '${name}' at its next launch. Its current root stays on the disk but is no longer used." || mk_die "cancelled - nothing was changed"
        btrfs subvolume snapshot "${SN}/${name}" "${MNT}/${new}" >/dev/null || mk_die "could not create the new root from the snapshot"
        id="$(btrfs subvolume show "${MNT}/${new}" | sed -n 's/^[[:space:]]*Subvolume ID:[[:space:]]*//p')"
        [[ "${id}" =~ ^[0-9]+$ ]] || { btrfs subvolume delete "${MNT}/${new}" >/dev/null 2>&1; mk_die "could not read the new subvolume's id - nothing was changed"; }
        btrfs subvolume set-default "${id}" "${MNT}" || { btrfs subvolume delete "${MNT}/${new}" >/dev/null 2>&1; mk_die "could not make it the default subvolume - nothing was changed"; }
        mk_log WARN "btrfs rollback: child root is now ${new} (from snapshot ${name})"
        mk_ok "the child's root is now ${new}, a copy of snapshot ${name}"
        mk_info "next: sudo ${MK_ROOT}/update/sync-child-kernel.sh   (gives it the current kernel modules), then sudo mkultra launch" ;;
    cleanup)
        keep="${2:-${BTRFS_SNAPSHOT_KEEP:-5}}"; [[ "${keep}" =~ ^[0-9]+$ ]] || mk_die "usage: $0 cleanup [KEEP]"
        snapdir
        i=0
        while IFS='|' read -r _ s; do
            [ -n "${s}" ] || continue
            i=$((i + 1)); [ "${i}" -le "${keep}" ] && continue
            if btrfs subvolume delete "${SN}/${s}" >/dev/null; then mk_ok "deleted ${s}"; mk_log INFO "btrfs snapshot deleted: ${s}"; else mk_warn "could not delete ${s}"; fi
        done < <(for d in "${SN}"/*; do
                     is_subvol "${d}" || continue
                     echo "$(btrfs subvolume show "${d}" 2>/dev/null | sed -n 's/^[[:space:]]*Creation time:[[:space:]]*//p')|$(basename "${d}")"
                 done | LC_ALL=C sort -r)
        mk_ok "kept the newest ${keep} snapshot(s)" ;;
    *) mk_die "unknown command '${cmd}' (create | list | rollback NAME | cleanup [KEEP])" ;;
esac
