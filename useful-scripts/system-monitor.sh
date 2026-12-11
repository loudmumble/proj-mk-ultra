#!/usr/bin/env bash
# system-monitor.sh - live view of the host while a child kernel runs
#
# Refreshes every few seconds: host CPU use (from /proc/stat), memory,
# root filesystem, multikernel pool and instances with their state, the
# host kernel's taint status, and the busiest processes.
# It displays; it does not detect intrusions (the watcher service and
# 'mkultra audit' do the checking).
#
# Usage: system-monitor.sh [--interval SEC] [--once] [--no-processes]
set -uo pipefail
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
. "${here}/../scripts/lib-hardware.sh"
INTERVAL=2; ONCE=0; PROCS=1
while [ $# -gt 0 ]; do
    case "$1" in
        --interval) INTERVAL="${2:-}"; shift ;;
        --once) ONCE=1 ;; --no-processes) PROCS=0 ;; --no-network|--no-kernel) ;;
        --help|-h) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 1 ;;
    esac
    shift
done
[[ "${INTERVAL}" =~ ^[1-9][0-9]*$ ]] || { echo "--interval needs a whole number of seconds (1 or more)" >&2; exit 1; }

bar() { # percent width
    local p="$1" w="$2" f; [ "${p}" -gt 100 ] && p=100; [ "${p}" -lt 0 ] && p=0
    f=$(( p * w / 100 ))
    printf '[%s%s]' "$(printf '%*s' "${f}" '' | tr ' ' '#')" "$(printf '%*s' "$(( w - f ))" '' | tr ' ' '.')"
}
cpu_sample() { awk '/^cpu /{print $2+$3+$4+$6+$7+$8, $2+$3+$4+$5+$6+$7+$8; exit}' /proc/stat; }
read -r pb pt <<< "$(cpu_sample)"
show() {
    local b t cpu=0 mt ma mu mp line
    read -r b t <<< "$(cpu_sample)"
    [ "$(( t - pt ))" -gt 0 ] && cpu=$(( (b - pb) * 100 / (t - pt) ))
    pb="${b}"; pt="${t}"
    mt=$(awk '/^MemTotal/{print int($2/1024)}' /proc/meminfo); ma=$(awk '/^MemAvailable/{print int($2/1024)}' /proc/meminfo)
    mu=$(( mt - ma )); mp=0; [ "${mt}" -gt 0 ] && mp=$(( mu * 100 / mt ))
    echo "PROJ-MK-ULTRA host monitor   $(date '+%F %T')   $(uname -n)   kernel $(uname -r)"
    echo
    printf '  CPU   %s %3d%%   online CPUs: %s   load: %s\n' "$(bar "${cpu}" 30)" "${cpu}" "$(cat /sys/devices/system/cpu/online 2>/dev/null)" "$(cut -d' ' -f1-3 /proc/loadavg)"
    printf '  Mem   %s %3d%%   %d of %d MiB used (the host sees less while a pool is reserved)\n' "$(bar "${mp}" 30)" "${mp}" "${mu}" "${mt}"
    line="$(df -Pm / | awk 'NR==2{gsub(/%/,"",$5); print $5, $3, $2}')"
    printf '  Disk  %s %3d%%   / : %d of %d MiB used\n' "$(bar "${line%% *}" 30)" "${line%% *}" "$(awk '{print $2}' <<< "${line}")" "$(awk '{print $3}' <<< "${line}")"
    echo
    if mountpoint -q "${MK_SYSFS}" 2>/dev/null; then
        echo "  Pool       $(cat "${MK_RUN}/pool.env" 2>/dev/null || echo 'none reserved by mkultra this boot')"
        local n=0 i
        for i in $(mk_instances); do n=$((n + 1)); echo "  Instance   ${i}: $(mk_instance_status "${i}")"; done
        [ "${n}" = 0 ] && echo "  Instances  none"
    else
        echo "  Multikernel filesystem not mounted$(grep -qw multikernel /proc/filesystems 2>/dev/null || echo ' (not a multikernel kernel)')"
    fi
    echo "  Host taint $(assess_host_taint)"
    if [ "${PROCS}" = 1 ]; then
        echo; echo "  Busiest processes"
        ps -eo user:10,pcpu,pmem,rss,comm --sort=-pcpu 2>/dev/null | head -6 | sed 's/^/    /'
    fi
}
if [ "${ONCE}" = 1 ]; then sleep 1; show; exit 0; fi
trap 'echo; exit 0' INT
while :; do
    out="$(show)"; clear 2>/dev/null || true
    echo "${out}"; echo; echo "  refresh ${INTERVAL}s - Ctrl+C to leave"
    sleep "${INTERVAL}"
done
