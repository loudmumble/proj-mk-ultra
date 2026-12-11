#!/usr/bin/env bash
# auto-destroy.sh - response to a detected violation
#
# Order matters (v1 got it backwards and mounted the child's data partition
# on the host while the child was still writing to it):
#   1. collect host-side forensic evidence (no child data touched)
#   2. stop every child instance and return pool + devices to the host
#   3. only then, if PRESERVE_ON_AUTO_DESTROY=true, snapshot the child's /data
#      READ-ONLY (nosuid,nodev,noexec, journal replay disabled where possible)
#   4. relaunch a clean child ONLY if AUTO_RELAUNCH_AFTER_DESTROY=true
#
# Usage: auto-destroy.sh [--reason TEXT] [--no-preserve]

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "${SCRIPT_DIR}/../lib/common.sh"
. "${SCRIPT_DIR}/../lib/detect.sh"
. "${SCRIPT_DIR}/../lib/backend.sh"
mk_load_config

REASON="unspecified"; PRESERVE="${PRESERVE_ON_AUTO_DESTROY}"
while [ $# -gt 0 ]; do
    case "$1" in
        --reason) REASON="${2:-unspecified}"; shift ;;
        --no-preserve) PRESERVE=false ;;
        --preserve) PRESERVE=true ;;
        --install) mk_ok "response layer ready (nothing to install)"; exit 0 ;;
    esac
    shift
done
mk_require_root
REASON="$(tr -d '[:cntrl:]' <<< "${REASON}")"
FORENSIC_DIR="${MK_STATE}/forensic"; mkdir -p -m 0700 "${FORENSIC_DIR}"; chmod 0700 "${FORENSIC_DIR}"
ts=$(date +%Y%m%d-%H%M%S)
mk_log WARN "auto-destroy triggered: ${REASON}"
echo "PROJ-MK-ULTRA: stopping the isolated agent - ${REASON}" > /dev/console 2>/dev/null || true

mk_step "1/4 Evidence (host side)"
bash "${SCRIPT_DIR}/forensic-logging.sh" --tag "destroy-${ts}" --reason "${REASON}" >/dev/null 2>&1 \
    && mk_ok "forensics: ${FORENSIC_DIR}" || mk_warn "forensic collection incomplete"

mk_step "2/4 Stop child, return resources"
if ! mk_stop_all release; then
    mk_err "instances did not stop cleanly - forcing"
    for n in $(mk_instances); do mk_kerf kill --force "${n}" || true; mk_kerf unload "${n}" || true; mk_kerf delete "${n}" || true; done
    mk_pool_release || mk_err "the pool could not be released - CPUs/memory/devices stay with it until: sudo mkultra stop --all --release (or a reboot)"
fi
if [ -n "$(mk_instances 2>/dev/null)" ]; then
    mk_err "an instance is STILL present: $(mk_instances | tr '\n' ' ')- reboot the host to be sure it is gone"
    echo "PROJ-MK-ULTRA: could NOT stop the isolated agent - reboot the host" > /dev/console 2>/dev/null || true
fi

mk_step "3/4 Child data"
if [ "${PRESERVE}" = true ] && [ -n "${CHILD_DATA_DEVICE:-}" ] && [ -b "${CHILD_DATA_DEVICE}" ]; then
    if [ -n "$(mk_instances 2>/dev/null)" ]; then
        mk_err "an instance still exists - NOT touching child data"
    else
        bash "${SCRIPT_DIR}/preserve-data.sh" --tag "destroy-${ts}" || mk_warn "data snapshot failed"
    fi
else
    mk_info "child data left untouched on its disk (not mounted on the host). To archive it later, deliberately: sudo ${MK_ROOT}/response/preserve-data.sh"
fi

mk_step "4/4 Relaunch"
if [ "${AUTO_RELAUNCH_AFTER_DESTROY}" = true ]; then
    "${MK_ROOT}/bin/mkultra" launch agent && mk_ok "clean child relaunched" || mk_err "relaunch failed"
else
    mk_info "not relaunching (AUTO_RELAUNCH_AFTER_DESTROY=false). Investigate, then: sudo mkultra launch"
    mkdir -p /run/motd.d && echo "PROJ-MK-ULTRA: agent stopped by watcher at ${ts}: ${REASON}. Evidence: ${FORENSIC_DIR}" > /run/motd.d/mkultra
fi
mk_log WARN "auto-destroy complete (${REASON})"
