#!/usr/bin/env bash
# update-multikernel.sh - rebuild the multikernel kernel on the configured track (KERNEL_TRACK)
#
# KERNEL_TRACK=pinned: rebuilds at KERNEL_PINNED_COMMIT; updating means
#   moving the pin deliberately (useful-scripts/kernel-pin.sh set <sha>),
#   then running this.
# KERNEL_TRACK=latest: rebuilds at the current upstream head and upgrades
#   kerf (the two are developed together) in PROJ-MK-ULTRA's own Python
#   environment.
#
# Steps: rebuild (build-multikernel.sh) -> [latest: upgrade kerf] -> refresh
# boot entries -> sync the child disk -> re-baseline boot integrity.
# The previous kernel's files stay in /boot and /lib/modules; remove old
# ones by hand when /boot fills up.
# Usage: sudo update/update-multikernel.sh [--dry-run]

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/../lib/common.sh"
mk_load_config
[ "${1:-}" = --install ] && { mk_ok "nothing to install"; exit 0; }
mk_require_root
flags=(); [ "${1:-}" = --dry-run ] && flags+=(--dry-run)
if [ "${KERNEL_TRACK}" = pinned ]; then mk_info "rebuilding multikernel at the pinned commit ${KERNEL_PINNED_COMMIT}"
else mk_info "rebuilding multikernel at the current upstream head (track: latest)"; fi
bash "${SCRIPT_DIR}/../pre-install/build-multikernel.sh" ${flags[@]+"${flags[@]}"} || mk_die "build failed"
[ "${1:-}" = --dry-run ] && exit 0
if [ "${KERNEL_TRACK}" = latest ] && [ -x "${MK_PREFIX}/venv/bin/pip" ]; then
    if MK_INSTALL_ONLY=kerf bash "${MK_ROOT}/install" --yes >/dev/null 2>&1 || "${MK_PREFIX}/venv/bin/pip" install --quiet --upgrade kerf-multikernel; then
        mk_config_set KERF_VERSION "$("${MK_PREFIX}/venv/bin/pip" show kerf-multikernel 2>/dev/null | awk '/^Version/{print $2}')"
        mk_ok "kerf ${KERF_VERSION}"
    else
        mk_warn "kerf could not be upgraded (no network?) - if the new kernel rejects it, run: ${MK_PREFIX}/venv/bin/pip install --upgrade kerf-multikernel"
    fi
fi
"${MK_ROOT}/bin/mkultra" boot-entries refresh || mk_warn "boot entry refresh failed"
bash "${SCRIPT_DIR}/sync-child-kernel.sh" || mk_warn "child sync failed (is the child running?)"
bash "${SCRIPT_DIR}/../detection/monitor-boot-integrity.sh" --baseline --reason update-multikernel
mk_ok "multikernel updated - reboot into a PROJ-MK-ULTRA entry to use it"
