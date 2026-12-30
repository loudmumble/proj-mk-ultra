#!/usr/bin/env bash
# lib-hardware.sh - compatibility shim for v1 scripts.
# Hardware helpers now live in lib/common.sh, lib/detect.sh, lib/backend.sh.
_mk_shim_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)"
. "${_mk_shim_dir}/common.sh"
. "${_mk_shim_dir}/detect.sh"
. "${_mk_shim_dir}/backend.sh"

size_to_bytes() { mk_size_bytes "$1"; }
size_to_mib()   { mk_size_mib "$1"; }

# Out-of-tree taint (bit 12, 'O') is only excused when module signatures are
# enforced on the host AND every O-tainted loaded module is explicitly listed
# in HOST_TAINT_ALLOW_MODULES (never unsigned E, proprietary P, or forced F).
host_oot_taint_allowed() {
    local allow=" ${HOST_TAINT_ALLOW_MODULES:-} " m flags name seen=0
    [ -n "${HOST_TAINT_ALLOW_MODULES:-}" ] || return 1
    [ "$(cat "${MK_SYSROOT:-}/sys/module/module/parameters/sig_enforce" 2>/dev/null)" = Y ] || return 1
    for m in "${MK_SYSROOT:-}"/sys/module/*; do
        [ -f "${m}/taint" ] || continue
        flags="$(cat "${m}/taint" 2>/dev/null || true)"
        case "${flags}" in
            *[EPF]*) return 1 ;;
            *O*)
                name="$(basename "${m}")"
                case "${allow}" in *" ${name} "*) seen=1 ;; *) return 1 ;; esac ;;
        esac
    done
    [ "${seen}" = 1 ]
}

# Host taint policy (shared by the watcher and first-spawn validation):
#   clean     - 0
#   violation - a module the host kernel should not be running: bit 0
#               (proprietary), 1 (force-loaded), 12 (out-of-tree, unless
#               signed and allowlisted via HOST_TAINT_ALLOW_MODULES under
#               sig_enforce=Y) or 13 (unsigned)
#   exception - only bit 18 (TAINT_TEST, set by the multikernel fork's own module)
#               and/or allowlisted signed out-of-tree modules (bit 12)
#   unknown   - anything else: review, never auto-respond
# Prints "<status> <bits>"
assess_host_taint() {
    local taint n bit=0 bits="" b violation=0 exception=1
    taint=$(cat "${MK_SYSROOT:-}/proc/sys/kernel/tainted" 2>/dev/null || echo x)
    [ "${taint}" = 0 ] && { echo "clean 0"; return 0; }
    [[ "${taint}" =~ ^[0-9]+$ ]] || { echo "unknown x"; return 0; }
    n=${taint}
    while [ "${n}" -gt 0 ]; do [ $(( n % 2 )) -eq 1 ] && bits+="${bit} "; n=$(( n / 2 )); bit=$(( bit + 1 )); done
    for b in ${bits}; do
        case ${b} in
            0|1|13) violation=1 ;;
            12)     host_oot_taint_allowed || violation=1 ;;
            18)     ;;
            *)      exception=0 ;;
        esac
    done
    [ "${violation}" = 1 ] && { echo "violation ${bits}"; return 0; }
    [ "${exception}" = 1 ] && { echo "exception ${bits}"; return 0; }
    echo "unknown ${bits}"
}
