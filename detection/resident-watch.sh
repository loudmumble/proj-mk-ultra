#!/usr/bin/env bash
# resident-watch.sh - resident watcher (mkultra-watch.service)
#
# Invariants checked every WATCH_INTERVAL seconds:
#   1. host kernel taint (policy in scripts/lib-hardware.sh:assess_host_taint)
#      violation (out-of-tree/unsigned module on the HOST) -> response
#   2. boot chain integrity vs the baseline -> ALERT ONLY. Boot files change
#      on every legitimate kernel/initramfs update; the package-manager
#      hooks re-baseline those. An unexplained change is reported, never
#      answered by destroying/relaunching the child (v1 did, so routine
#      updates tore the agent down).
#   3. instance states: a status containing fail/error/crash/panic -> response
#
# Response = stop the child and return its resources (never an automatic
# relaunch unless AUTO_RELAUNCH_AFTER_DESTROY=true), via response/auto-destroy.sh.
# A response needs something to respond to: with no instance present a
# violation is logged once and nothing is run.
# Circuit breaker: at most 3 responses per 5 minutes.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Before ANY file of the installation is sourced: refuse a tree that
# someone other than root could have changed. Inline on purpose - a check
# defined in lib/common.sh could be replaced by the very file it guards.
_mk_tree="$(cd "${SCRIPT_DIR}/.." && pwd)"
_mk_bad="$(find "${_mk_tree}" -path "${_mk_tree}/.git" -prune -o \( ! -user root -o -perm /022 \) ! -type l -print -quit 2>/dev/null)"
# Exit 78 is RestartPreventExitStatus in mkultra-watch.service: no restart loop.
if [ -n "${_mk_bad}" ]; then
    echo "  ✗ refusing to run as a service: ${_mk_bad} is not root-owned or is group/world-writable (reinstall: sudo bash ./install)" >&2
    echo "PROJ-MK-ULTRA watcher NOT running: ${_mk_tree} is not root-owned or is group/world-writable (reinstall: sudo bash ./install)" > /dev/console 2>/dev/null || true
    exit 78
fi
# shellcheck source=../scripts/lib-hardware.sh
. "${SCRIPT_DIR}/../scripts/lib-hardware.sh"
mk_load_config

STATE_DIR="${MK_STATE}/watch"
mkdir -p "${STATE_DIR}"
INTERVAL="${WATCH_INTERVAL:-5}"
[[ "${INTERVAL}" =~ ^[1-9][0-9]*$ ]] || INTERVAL=5      # a bad value must not turn this into a busy loop
BOOT_CHECK_EVERY=60     # seconds between boot-chain hashes (cheap but not free)
VSOCK_CHECK_EVERY=30    # seconds between host vsock listener checks while a child runs
CHILD_AUDIT_EVERY=60    # seconds between child sandbox audit polls while the agent runs
AUDIT_GRACE="${CHILD_AUDIT_WAIT:-120}"
[[ "${AUDIT_GRACE}" =~ ^[0-9]+$ ]] || AUDIT_GRACE=120
last_boot_check=0
last_boot_state=ok
last_vsock_check=0
last_audit_check=0
audit_mark=""
audit_first_seen=0
audit_seen_pass=0
audit_misses=0

last_line=""
log() {  # consecutive identical lines are written once (this loop runs every few seconds)
    [ "$*" = "${last_line}" ] && return 0
    last_line="$*"
    echo "[$(date '+%F %T')] $*" >> "${STATE_DIR}/watch.log"; mk_log WATCH "$*"
}
have_instances() { [ -d "${MK_SYSFS}/instances" ] && [ -n "$(mk_instances)" ]; }

respond() {
    local reason="$1" now count=0 f="${STATE_DIR}/responses"
    if ! have_instances; then log "violation, no child running (nothing to stop): ${reason}"; return; fi
    if [ "${AUTO_DESTROY_ON_DETECTION}" != true ]; then
        if [ "ALERT-ONLY: ${reason}" != "${last_line}" ]; then
            echo "PROJ-MK-ULTRA watcher: ${reason}" > /dev/console 2>/dev/null || true
        fi
        log "ALERT-ONLY: ${reason}"
        return
    fi
    now=$(date +%s)
    [ -f "${f}" ] && awk -v n="${now}" 'n - $1 < 300' "${f}" > "${f}.tmp" && mv -f "${f}.tmp" "${f}"
    [ -f "${f}" ] && count=$(wc -l < "${f}")
    if [ "${count}" -ge 3 ]; then log "circuit breaker open (3 responses/5min) - NOT responding to: ${reason}"; return; fi
    echo "${now}" >> "${f}"
    log "RESPONSE: ${reason}"
    # run outside this service's (deliberately tiny) CPU/memory limits:
    # stopping the child must not be throttled
    if mk_have systemd-run; then
        systemd-run --quiet --wait --collect --unit="mkultra-response-${now}" \
            -p "StandardOutput=append:${STATE_DIR}/response.log" \
            -p "StandardError=append:${STATE_DIR}/response.log" \
            "${SCRIPT_DIR}/../response/auto-destroy.sh" --reason "${reason}" || log "response script failed (see ${STATE_DIR}/response.log)"
    else
        "${SCRIPT_DIR}/../response/auto-destroy.sh" --reason "${reason}" >> "${STATE_DIR}/response.log" 2>&1 || log "response script failed (see ${STATE_DIR}/response.log)"
    fi
}

log "watcher started (pid $$, interval ${INTERVAL}s)"
while :; do
    read -r tstatus tbits <<< "$(assess_host_taint)"
    case "${tstatus}" in
        violation) respond "host kernel tainted by an out-of-tree/unsigned module (bits ${tbits})" ;;
        unknown)   [ "${tbits}" != "$(cat "${STATE_DIR}/last-taint" 2>/dev/null)" ] && log "host taint bits ${tbits} unexplained - review (no response)" ;;
    esac
    [ "${tbits}" = "$(cat "${STATE_DIR}/last-taint" 2>/dev/null)" ] || echo "${tbits}" > "${STATE_DIR}/last-taint"

    now=$(date +%s)
    if [ $(( now - last_boot_check )) -ge "${BOOT_CHECK_EVERY}" ]; then
        last_boot_check=${now}
        bout="$("${SCRIPT_DIR}/monitor-boot-integrity.sh" --verify --quiet 2>&1)"; rc=$?
        if [ "${rc}" = 0 ]; then
            [ "${last_boot_state}" = ok ] || { log "boot chain matches the baseline again"; rm -f /run/motd.d/mkultra-boot; }
            last_boot_state=ok
        else
            if [ "${rc}" = 1 ] && [ "${last_boot_state}" = ok ]; then
                # details once per change, not once a minute
                { echo "[$(date '+%F %T')]"; echo "${bout}"; } >> "${STATE_DIR}/boot-check.log"
                log "ALERT: boot chain differs from baseline (see ${STATE_DIR}/boot-check.log; if this was your own update: sudo mkultra rebaseline)"
                echo "PROJ-MK-ULTRA: boot chain changed since baseline - check 'sudo mkultra audit'" > /dev/console 2>/dev/null || true
                mkdir -p /run/motd.d && echo "PROJ-MK-ULTRA: boot chain changed since baseline - run 'sudo mkultra audit'" > /run/motd.d/mkultra-boot
                last_boot_state=drift
            fi
        fi
    fi

    if [ -d "${MK_SYSFS}/instances" ]; then
        for d in "${MK_SYSFS}"/instances/*; do
            [ -d "${d}" ] || continue
            st=$(cat "${d}/status" 2>/dev/null || echo absent)
            case "${st,,}" in
                *fail*|*error*|*crash*|*panic*) respond "instance $(basename "${d}") reports '${st%%[[:space:]]*}'" ;;
            esac
        done
    fi

    # Continuous post-launch check: no host process may start listening on a
    # vsock port while a child runs.
    if have_instances && [ $(( now - last_vsock_check )) -ge "${VSOCK_CHECK_EVERY}" ]; then
        last_vsock_check=${now}
        if ! mk_vsock_listeners_ok >/dev/null 2>&1; then
            respond "a program on the host started listening on a vsock port while the child runs"
        fi
    fi

    # Continuous child sandbox audit poll: catches a failed periodic audit or
    # a dead broker even if the child kernel did not stop itself.
    agent="${INSTANCE_NAME:-agent}"
    if [ "${CHILD_SANDBOX:-}" = on ] && [ "$(mk_instance_status "${agent}")" = active ]; then
        cur_mark="$(mk_run_mark "${agent}")"
        if [ "${cur_mark}" != "${audit_mark}" ]; then
            audit_mark="${cur_mark}"; audit_first_seen=${now}; audit_seen_pass=0; audit_misses=0; last_audit_check=${now}
        fi
        if [ $(( now - last_audit_check )) -ge "${CHILD_AUDIT_EVERY}" ]; then
            last_audit_check=${now}
            astat="$(mk_child_status "${agent}" 2>/dev/null || true)"
            case "${astat}" in
                PASS*) audit_seen_pass=1; audit_misses=0 ;;
                FAIL*) respond "child ${agent} sandbox audit failed: $(head -n 1 <<< "${astat}")" ;;
                OFF*)  respond "child ${agent} reports sandbox off while CHILD_SANDBOX=on" ;;
                *)
                    if [ "${audit_seen_pass}" = 1 ] || [ $(( now - audit_first_seen )) -ge "${AUDIT_GRACE}" ]; then
                        audit_misses=$(( audit_misses + 1 ))
                        if [ "${audit_misses}" -ge 3 ]; then
                            respond "child ${agent} stopped answering sandbox audit polls (${audit_misses} consecutive misses)"
                        fi
                    fi ;;
            esac
        fi
    else
        audit_mark=""; audit_first_seen=0; audit_seen_pass=0; audit_misses=0
    fi
    sleep "${INTERVAL}"
done
