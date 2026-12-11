#!/usr/bin/env bash
# forensic-logging.sh - snapshot of the HOST's state when something went wrong
#
# Called by response/auto-destroy.sh before the child is stopped (and usable
# by hand). Collects, best effort, into one root-only archive:
#   kernel version / command line / taint, loaded modules, process list,
#   sockets and addresses, firewall rules, mounts and block devices,
#   multikernel instances and pool, IOMMU groups, this boot's journal tail
#   and kernel log, and PROJ-MK-ULTRA's own logs (console logs: last 2 MiB each).
# Nothing on the child's disks is read. A missing tool skips that item.
# Archives: /var/lib/mkultra/forensic/evidence-<tag>.tar.gz, newest 20 kept.
#
# Usage: sudo response/forensic-logging.sh [--tag NAME] [--reason TEXT]
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/../lib/common.sh"
TAG=""; REASON=""
while [ $# -gt 0 ]; do
    case "$1" in
        --tag) TAG="${2:-}"; shift ;;
        --reason) REASON="${2:-}"; shift ;;
        --install) mk_ok "forensic collection ready (nothing to install)"; exit 0 ;;
    esac
    shift
done
mk_require_root
umask 077
TAG="$(tr -c 'A-Za-z0-9._-' '_' <<< "${TAG:-$(date +%Y%m%d-%H%M%S)}" | sed 's/_*$//')"
DIR="${MK_STATE}/forensic"; mkdir -p -m 0700 "${DIR}"; chmod 0700 "${DIR}"
W="$(mktemp -d "${DIR}/.collect.XXXXXX")" || mk_die "cannot create a work directory in ${DIR}"
E="${W}/evidence-${TAG}"; mkdir -p "${E}"
trap 'rm -rf "${W}"' EXIT

cap() { # name command... : run with a time limit, keep stdout+stderr
    local out="${E}/$1"; shift
    if mk_have "$1"; then timeout 20 "$@" > "${out}" 2>&1 || true; fi
}
{
    echo "collected: $(date -Iseconds)"
    echo "host:      $(uname -n)"
    echo "reason:    ${REASON:-not given}"
    echo "kernel:    $(uname -r)"
    echo "taint:     $(cat /proc/sys/kernel/tainted 2>/dev/null)"
    echo "uptime:    $(cut -d' ' -f1 /proc/uptime 2>/dev/null) s"
} > "${E}/summary.txt"
cat /proc/cmdline > "${E}/cmdline.txt" 2>/dev/null
cat /proc/modules > "${E}/modules.txt" 2>/dev/null
for m in /sys/module/*/taint; do [ -s "${m}" ] && echo "$(basename "$(dirname "${m}")") $(cat "${m}")"; done > "${E}/tainting-modules.txt" 2>/dev/null
cap ps.txt ps -eo pid,ppid,user,lstart,cmd --forest
cap sockets.txt ss -tulpn
cap connections.txt ss -tnp
cap addresses.txt ip addr
cap routes.txt ip route
cap firewall.txt nft list ruleset
cap mounts.txt findmnt -A
cap lsblk.txt lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,PARTLABEL,MOUNTPOINT
cap lspci.txt lspci -nnk
cap dmesg.txt dmesg
cap journal.txt journalctl -b --no-pager -n 3000
{
    for d in "${MK_SYSFS}"/instances/*; do
        [ -d "${d}" ] && echo "instance $(basename "${d}"): status=$(cat "${d}/status" 2>/dev/null) id=$(cat "${d}/id" 2>/dev/null)"
    done
    [ -f "${MK_RUN}/pool.env" ] && { echo "pool: $(cat "${MK_RUN}/pool.env")"; }
    [ -f "${MK_RUN}/released-devices" ] && { echo "pooled devices (pci, former host driver):"; cat "${MK_RUN}/released-devices"; }
} > "${E}/multikernel.txt" 2>/dev/null
for g in /sys/kernel/iommu_groups/*/devices/*; do
    [ -e "${g}" ] && echo "group $(basename "$(dirname "$(dirname "${g}")")"): $(basename "${g}") driver=$(basename "$(readlink -f "${g}/driver" 2>/dev/null)" 2>/dev/null)"
done > "${E}/iommu.txt" 2>/dev/null
mkdir -p "${E}/mkultra-logs"
for f in "${MK_LOG_DIR}"/*; do
    [ -f "${f}" ] || continue
    case "$(basename "${f}")" in
        console-*) tail -c 2097152 "${f}" > "${E}/mkultra-logs/$(basename "${f}")" 2>/dev/null ;;   # the child controls its size
        *)         tail -c 4194304 "${f}" > "${E}/mkultra-logs/$(basename "${f}")" 2>/dev/null ;;
    esac
done
[ -f "${MK_STATE}/watch/watch.log" ] && tail -n 500 "${MK_STATE}/watch/watch.log" > "${E}/mkultra-logs/watch.log" 2>/dev/null
[ -f "${MK_CONF}" ] && cp "${MK_CONF}" "${E}/mkultra.conf" 2>/dev/null

OUT="${DIR}/evidence-${TAG}.tar.gz"
tar -C "${W}" -czf "${OUT}.tmp" "evidence-${TAG}" && mv -f "${OUT}.tmp" "${OUT}" || { rm -f "${OUT}.tmp"; mk_die "could not write ${OUT}"; }
chmod 0600 "${OUT}"
# keep the newest 20 (each incident adds one)
ls -1t "${DIR}"/evidence-*.tar.gz 2>/dev/null | tail -n +21 | while IFS= read -r old; do rm -f -- "${old}"; done
mk_log WARN "forensic evidence collected: ${OUT} (${REASON:-no reason given})"
mk_ok "evidence: ${OUT}"
