#!/usr/bin/env bash
# setup-updates.sh - optional scheduled updates (all stages off by default)
#
# Installs mkultra-update.service/.timer. Each run executes only the stages
# enabled in /etc/mkultra/mkultra.conf:
#   AUTO_UPDATE_MAINSTREAM=true   distro packages (update/update-mainstream.sh)
#   AUTO_UPDATE_MULTIKERNEL=true  rebuild the multikernel kernel on its track
#                                 (pinned: the pinned commit; latest: upstream head + kerf)
#   AUTO_SYNC_CHILD=true          sync modules to the child disk (skipped while it runs)
# Package-manager hooks re-baseline boot integrity after each update.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/../lib/common.sh"
mk_load_config; mk_require_root
if [ "${1:-}" = "--run" ]; then
    # runs as root from a timer: only from a tree nobody else can edit
    mk_tree_trusted || exit 1
    rc=0
    if [ "${AUTO_UPDATE_MAINSTREAM}" = true ]; then bash "${MK_ROOT}/update/update-mainstream.sh" || rc=1; fi
    if [ "${AUTO_UPDATE_MULTIKERNEL}" = true ]; then bash "${MK_ROOT}/update/update-multikernel.sh" || rc=1      # syncs the child itself
    elif [ "${AUTO_SYNC_CHILD}" = true ]; then bash "${MK_ROOT}/update/sync-child-kernel.sh" || rc=1; fi
    exit "${rc}"
fi
mk_write_file /etc/systemd/system/mkultra-update.service 0644 <<UNIT
[Unit]
Description=PROJ-MK-ULTRA scheduled updates (stages per /etc/mkultra/mkultra.conf)
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=${MK_PREFIX}/pre-install/setup-updates.sh --run
UNIT
mk_write_file /etc/systemd/system/mkultra-update.timer 0644 <<UNIT
[Unit]
Description=PROJ-MK-ULTRA weekly updates
[Timer]
OnCalendar=weekly
RandomizedDelaySec=2h
Persistent=true
[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
if [ "${AUTO_UPDATE_MAINSTREAM}${AUTO_UPDATE_MULTIKERNEL}${AUTO_SYNC_CHILD}" != falsefalsefalse ]; then
    systemctl enable --now mkultra-update.timer; mk_ok "update timer enabled"
else
    mk_info "all update stages disabled - timer installed but not enabled"
fi
