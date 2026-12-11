#!/usr/bin/env bash
# monitor-behavioral-anomalies.sh - is the PROJ-MK-ULTRA installation itself intact,
# and what has it reacted to recently?
#
# One-shot, read-only check (mkultra audit runs it). It does NOT analyse
# processes, system calls or network traffic - the earlier version of this
# script claimed to and only matched process names. What it checks:
#   - the installed code and the config can only be changed by root (they
#     run as root from systemd units and package-manager hooks)
#   - the systemd units start the programs of this installation
#   - the watcher is running when it is enabled
#   - watcher responses and boot-chain alerts of the last 24 hours
#   - failed automatic launches
#   - the captured child console logs stay inside their size cap
# Exit 1 if any ✗.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/../lib/common.sh"
mk_load_config
mk_require_root
fail=0

if mk_tree_trusted 2>/dev/null; then mk_ok "installed code under ${MK_ROOT} is root-owned and not group/world-writable"
else mk_tree_trusted || true; fail=1; fi

if [ -f "${MK_CONF}" ]; then
    if mk_conf_trusted "${MK_CONF}"; then mk_ok "config ${MK_CONF} is root-owned and not group/world-writable"
    else mk_err "config ${MK_CONF} can be changed by non-root users"; fail=1; fi
else
    mk_info "no config yet (${MK_CONF})"
fi

for u in mkultra-launch.service mkultra-pool.service mkultra-watch.service mkultra-audit.service; do
    f="/etc/systemd/system/${u}"
    [ -f "${f}" ] || continue
    if ! mk_conf_trusted "${f}"; then mk_err "${f} can be changed by non-root users"; fail=1; continue; fi
    bad="$(grep -E '^Exec(Start|Stop)=' "${f}" | sed 's/^Exec[A-Za-z]*=//' | awk '{print $1}' | grep -v "^${MK_PREFIX}/" || true)"
    if [ -n "${bad}" ]; then mk_err "${u} runs a program outside ${MK_PREFIX}: ${bad//$'\n'/ }"; fail=1; fi
done
[ "${fail}" = 0 ] && mk_ok "systemd units point at this installation"

if [ "${WATCHER_ENABLE:-true}" = true ] && mk_have systemctl && [ -f /etc/systemd/system/mkultra-watch.service ]; then
    if systemctl is-active --quiet mkultra-watch.service; then mk_ok "watcher running"
    elif [ -d "${MK_SYSFS}/instances" ] && [ -n "$(ls "${MK_SYSFS}/instances" 2>/dev/null)" ]; then mk_err "a child instance exists but the watcher is not running (sudo systemctl start mkultra-watch)"; fail=1
    else mk_info "watcher not running (no child instance exists)"; fi
fi

wl="${MK_STATE}/watch/watch.log"
if [ -f "${wl}" ]; then
    since="$(date -d '24 hours ago' '+%F %T' 2>/dev/null || echo '')"
    recent="$(awk -v s="[${since}" 'substr($0,1,20) >= s' "${wl}" 2>/dev/null | grep -E 'RESPONSE|ALERT|circuit breaker' || true)"
    if [ -n "${recent}" ]; then
        mk_warn "watcher events in the last 24 hours:"
        tail -10 <<< "${recent}" | sed 's/^/      /' >&2
    else
        mk_ok "no watcher responses or alerts in the last 24 hours"
    fi
fi

ff="${MK_STATE}/autolaunch.failures"
if [ -f "${ff}" ]; then mk_warn "automatic launch has failed $(cat "${ff}" 2>/dev/null) time(s) in a row (limit ${AUTOLAUNCH_MAX_FAILURES}); after fixing the cause: sudo mkultra autolaunch --reset"; fi

cap=$(( ${CONSOLE_LOG_MAX_MB:-64} * 1048576 * 2 ))
for l in "${MK_LOG_DIR}"/console-*.log; do
    [ -f "${l}" ] || continue
    sz=$(stat -c %s "${l}")
    if [ "${sz}" -gt "${cap}" ]; then mk_err "${l} is $(( sz / 1048576 )) MiB, above its cap - the console capture limit is not working"; fail=1; fi
done
exit "${fail}"
