#!/usr/bin/env bash
# lib-hardware.sh - compatibility shim for v1 scripts.
# Hardware helpers now live in lib/common.sh, lib/detect.sh, lib/backend.sh.
_mk_shim_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)"
. "${_mk_shim_dir}/common.sh"
. "${_mk_shim_dir}/detect.sh"
. "${_mk_shim_dir}/backend.sh"

size_to_bytes() { mk_size_bytes "$1"; }
size_to_mib()   { mk_size_mib "$1"; }

# Host taint policy (shared by the watcher and first-spawn validation):
#   clean     - 0
#   violation - a module the host kernel should not be running: bit 0
#               (proprietary), 1 (force-loaded), 12 (out-of-tree) or 13 (unsigned)
#   exception - only bit 18 (TAINT_TEST, set by the multikernel fork's own module)
#   unknown   - anything else: review, never auto-respond
# Prints "<status> <bits>"
assess_host_taint() {
    local taint n bit=0 bits="" b violation=0 exception=1
    taint=$(cat /proc/sys/kernel/tainted 2>/dev/null || echo x)
    [ "${taint}" = 0 ] && { echo "clean 0"; return 0; }
    [[ "${taint}" =~ ^[0-9]+$ ]] || { echo "unknown x"; return 0; }
    n=${taint}
    while [ "${n}" -gt 0 ]; do [ $(( n % 2 )) -eq 1 ] && bits+="${bit} "; n=$(( n / 2 )); bit=$(( bit + 1 )); done
    for b in ${bits}; do case ${b} in 0|1|12|13) violation=1 ;; 18) ;; *) exception=0 ;; esac; done
    [ "${violation}" = 1 ] && { echo "violation ${bits}"; return 0; }
    [ "${exception}" = 1 ] && { echo "exception ${bits}"; return 0; }
    echo "unknown ${bits}"
}
