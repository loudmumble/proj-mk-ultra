#!/usr/bin/env bash
# security-audit.sh - one-shot security audit (mkultra audit / mkultra-audit.timer)
#
# Runs the read-only detection checks once and summarises. It does NOT run
# the resident watcher (an endless loop - v1 ran every detection/*.sh, which
# hung on it) and never re-baselines anything.
#   --quiet   only print problems (used by the daily timer; results go to the journal)

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Before ANY file of the installation is sourced: refuse a tree that
# someone other than root could have changed. Inline on purpose - a check
# defined in lib/common.sh could be replaced by the very file it guards.
_mk_tree="$(cd "${SCRIPT_DIR}/.." && pwd)"
_mk_bad="$(find "${_mk_tree}" -path "${_mk_tree}/.git" -prune -o \( ! -user root -o -perm /022 \) ! -type l -print -quit 2>/dev/null)"
# the checks run as root (daily, from a timer). Exit 2, not 1: the timer's
# unit counts 1 (problems found) as success.
if [ -n "${_mk_bad}" ]; then
    echo "== installation tree: PROBLEM - checks not run (${_mk_bad} is not root-owned or is group/world-writable)"
    logger -t mkultra "ERROR: audit refused: ${_mk_bad} is not root-owned or is group/world-writable" 2>/dev/null || true
    exit 2
fi
. "${SCRIPT_DIR}/../lib/common.sh"
QUIET=0; [ "${1:-}" = "--quiet" ] && QUIET=1
mk_require_root
D="${SCRIPT_DIR}/../detection"
fails=0

run() { # name cmd...
    local name="$1" out rc; shift
    out=$("$@" 2>&1); rc=$?
    if [ "${rc}" -ne 0 ] || grep -q '✗' <<< "${out}"; then
        fails=$((fails + 1)); echo "== ${name}: PROBLEM"; echo "${out}" | grep -E '✗|⚠' | sed 's/^/   /'
    elif [ "${QUIET}" = 0 ]; then
        echo "== ${name}: ok"; echo "${out}" | grep -E '⚠' | sed 's/^/   /'
    fi
}

[ "${QUIET}" = 0 ] && { echo "PROJ-MK-ULTRA security audit - $(date)"; echo; }
run "boot integrity"      bash "${D}/monitor-boot-integrity.sh" --verify
run "hardware isolation"  bash "${D}/monitor-hardware-isolation.sh"
grep -qw multikernel /proc/filesystems 2>/dev/null && run "multikernel sysfs" bash "${D}/monitor-sysfs-access.sh"
run "module loading"      bash "${D}/monitor-module-loading.sh"
run "installation"        bash "${D}/monitor-behavioral-anomalies.sh"
read -r t b <<< "$(. "${SCRIPT_DIR}/lib-hardware.sh"; assess_host_taint)"
case "${t}" in clean|exception) [ "${QUIET}" = 0 ] && echo "== host taint: ${t} (${b})" ;; *) fails=$((fails+1)); echo "== host taint: ${t} (bits ${b})" ;; esac
mk_log INFO "audit finished: ${fails} problem area(s)"
[ "${QUIET}" = 0 ] && { echo; [ "${fails}" = 0 ] && echo "No problems found." || echo "${fails} area(s) need attention."; }
[ "${fails}" = 0 ]
