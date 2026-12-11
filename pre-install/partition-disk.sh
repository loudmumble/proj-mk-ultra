#!/usr/bin/env bash
# partition-disk.sh - partition and format the child disk
#
# Layout (GPT):
#   1  boot   FAT32  (CHILD_BOOT_SIZE, default 512M)   PARTLABEL mkultra-boot
#   2  root   CHILD_ROOT_FS  (CHILD_ROOT_SIZE, 20G)    PARTLABEL mkultra-root
#   3  data   CHILD_DATA_FS  (rest of the disk)        PARTLABEL mkultra-data
#
# Safety:
#   - refuses any disk the host is using: /, /boot, /efi, anything else
#     mounted, swap, members of a mounted multi-device btrfs (through
#     partitions, LUKS, LVM or md)
#   - refuses disks that are part of an open LUKS/LVM/RAID device
#   - requires typing the disk's kernel name (e.g. WIPE-sdb); without a
#     terminal only MK_CONFIRM_TOKEN=WIPE-<name> is accepted
#   - partition names are derived correctly for sdX, nvmeXnY, mmcblkX
#
# Usage: sudo pre-install/partition-disk.sh --disk /dev/disk/by-id/... [--dry-run]
# Writes CHILD_DISK / CHILD_*_DEVICE / CHILD_ROOT_PARTUUID to the config.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "${SCRIPT_DIR}/../lib/common.sh"
mk_load_config

DISK="${CHILD_DISK:-}"
while [ $# -gt 0 ]; do
    case "$1" in
        --disk) DISK="$2"; shift ;;
        --dry-run) MK_DRY_RUN=1 ;;
        -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) mk_die "unknown option: $1" ;;
    esac
    shift
done

mk_require_root
[ -n "${DISK}" ] || mk_die "no disk given (--disk, or CHILD_DISK in ${MK_CONF}) - the installer picks one for you"
case "${DISK}" in /dev/*) ;; *) DISK="/dev/${DISK}" ;; esac
[ -b "${DISK}" ] || mk_die "${DISK} is not a block device"
REAL="$(readlink -f "${DISK}")"; NAME="$(basename "${REAL}")"
[ "$(lsblk -dno TYPE "${REAL}")" = "disk" ] || mk_die "${DISK} is not a whole disk"

# --- guards -----------------------------------------------------------------
for hd in $(mk_root_disks) $(for m in /boot /efi /boot/efi; do s=$(findmnt -nvo SOURCE "${m}" 2>/dev/null) && [ -n "${s}" ] && mk_disks_under "${s}"; done); do
    [ "${hd}" = "${NAME}" ] && mk_die "/dev/${NAME} holds this host's root or boot filesystem - refusing"
done
if mk_disk_in_use "${REAL}" || mk_host_disks | grep -qx "${NAME}"; then
    mk_err "/dev/${NAME} is in use by this host (mounted filesystem or swap):"; lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINT "${REAL}" >&2
    mk_die "unmount it first (or pick another disk)"
fi
if grep -qE "^/dev/${NAME}(p?[0-9]+)?[[:space:]]" /proc/swaps 2>/dev/null; then mk_die "/dev/${NAME} has active swap"; fi
if lsblk -nro TYPE "${REAL}" 2>/dev/null | grep -qE '^(crypt|lvm|raid[0-9]*|md|dm|mpath)$'; then
    mk_err "/dev/${NAME} is part of an open encrypted/LVM/RAID device:"; lsblk -o NAME,SIZE,TYPE,FSTYPE "${REAL}" >&2
    mk_die "close it first (cryptsetup close / vgchange -an / mdadm --stop), or pick another disk"
fi
if [ "$(cat "/sys/block/${NAME}/ro" 2>/dev/null || echo 0)" = 1 ]; then mk_die "/dev/${NAME} is read-only (write-protect switch?)"; fi

# everything that can make the layout invalid is checked BEFORE anything is erased
case "${CHILD_ROOT_FS}" in ext4|btrfs|xfs|f2fs) ;; *) mk_die "unsupported CHILD_ROOT_FS '${CHILD_ROOT_FS}' (ext4, btrfs, xfs or f2fs)" ;; esac
case "${CHILD_DATA_FS}" in ext4|btrfs|xfs|f2fs) ;; *) mk_die "unsupported CHILD_DATA_FS '${CHILD_DATA_FS}' (ext4, btrfs, xfs or f2fs)" ;; esac

BOOT_MIB=$(mk_size_mib "${CHILD_BOOT_SIZE}")
ROOT_MIB=$(mk_size_mib "${CHILD_ROOT_SIZE}")
DISK_MIB=$(( $(lsblk -bdno SIZE "${REAL}") / 1048576 ))
[ "${BOOT_MIB}" -ge 64 ] || mk_die "CHILD_BOOT_SIZE '${CHILD_BOOT_SIZE}' is not a size of at least 64M (write it like 512M)"
[ "${ROOT_MIB}" -ge 4096 ] || mk_die "CHILD_ROOT_SIZE '${CHILD_ROOT_SIZE}' is not a size of at least 4G (write it like 20G)"
NEED=$(( 1 + BOOT_MIB + ROOT_MIB + 1024 + 1 ))
[ "${DISK_MIB}" -ge "${NEED}" ] || mk_die "/dev/${NAME} is ${DISK_MIB} MiB; need at least ${NEED} MiB (boot ${CHILD_BOOT_SIZE} + root ${CHILD_ROOT_SIZE} + 1G data)"

mk_step "Child disk: /dev/${NAME} ($(lsblk -dno SIZE,MODEL "${REAL}" | xargs))"
lsblk -o NAME,SIZE,FSTYPE,LABEL,PARTLABEL "${REAL}"
echo
echo "  New layout: boot ${CHILD_BOOT_SIZE} FAT32 | root ${CHILD_ROOT_SIZE} ${CHILD_ROOT_FS} | data rest ${CHILD_DATA_FS}"
mk_confirm_typed "WIPE-${NAME}" "ALL DATA on /dev/${NAME} will be destroyed." || mk_die "cancelled - nothing was changed"

for t in parted mkfs.fat "mkfs.${CHILD_ROOT_FS}" "mkfs.${CHILD_DATA_FS}" wipefs; do mk_have "${t}" || mk_die "missing tool: ${t}"; done

P1="$(mk_part_path "${REAL}" 1)"; P2="$(mk_part_path "${REAL}" 2)"; P3="$(mk_part_path "${REAL}" 3)"
b_end=$(( 1 + BOOT_MIB )); r_end=$(( b_end + ROOT_MIB )); d_end=$(( DISK_MIB - 1 ))

mk_step "Partitioning"
mk_run wipefs -a -q "${REAL}"
mk_run parted -s "${REAL}" mklabel gpt
mk_run parted -s "${REAL}" mkpart mkultra-boot fat32 1MiB "${b_end}MiB"
mk_run parted -s "${REAL}" set 1 esp on
# (the filesystem argument is only a partition-type hint; "ext4" = Linux filesystem)
mk_run parted -s "${REAL}" mkpart mkultra-root ext4 "${b_end}MiB" "${r_end}MiB"
mk_run parted -s "${REAL}" mkpart mkultra-data ext4 "${r_end}MiB" "${d_end}MiB"
mk_run partprobe "${REAL}" 2>/dev/null || true
mk_have udevadm && mk_run udevadm settle
[ "${MK_DRY_RUN:-0}" = 1 ] || for p in "${P1}" "${P2}" "${P3}"; do
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ -b "${p}" ] && break; sleep 1; done
    [ -b "${p}" ] || mk_die "partition ${p} did not appear"
done

mk_step "Formatting"
mk_run mkfs.fat -F 32 -n MKBOOT "${P1}" >/dev/null
mk_mkfs "${CHILD_ROOT_FS}" "${P2}" mkultra-root
mk_mkfs "${CHILD_DATA_FS}" "${P3}" mkultra-data

mk_step "Recording devices"
mk_have udevadm && mk_run udevadm settle
partuuid=$(blkid -s PARTUUID -o value "${P2}" 2>/dev/null || true)
if [ "${MK_DRY_RUN:-0}" != 1 ] && [ -f "${MK_CONF}" ]; then
    mk_config_set CHILD_DISK "$(mk_byid "${REAL}")"
    mk_config_set CHILD_BOOT_DEVICE "$(mk_byid "${P1}")"
    mk_config_set CHILD_ROOT_DEVICE "$(mk_byid "${P2}")"
    mk_config_set CHILD_DATA_DEVICE "$(mk_byid "${P3}")"
    mk_config_set CHILD_ROOT_PARTUUID "${partuuid}"
    mk_config_set CHILD_ROOT_UUID "$(blkid -s UUID -o value "${P2}" 2>/dev/null || true)"
    # a child initramfs built for the previous disk/filesystem is stale now
    rm -f "${MK_STATE}"/child/initramfs-*.img
elif [ "${MK_DRY_RUN:-0}" != 1 ]; then
    mk_warn "${MK_CONF} does not exist - the new partitions were NOT recorded. Run the installer, or set CHILD_DISK / CHILD_*_DEVICE yourself."
fi
lsblk -o NAME,SIZE,FSTYPE,LABEL,PARTLABEL,PARTUUID "${REAL}"
mk_ok "child disk ready (root PARTUUID=${partuuid:-?})"
