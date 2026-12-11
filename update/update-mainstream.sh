#!/usr/bin/env bash
# update-mainstream.sh - update the host's distribution packages
#
# A plain, non-interactive package upgrade with the distribution's own tool
# (the installed hooks refresh the PROJ-MK-ULTRA boot entries and the boot
# integrity baseline when the upgrade touches /boot):
#   Arch            pacman -Syu
#   Debian/Ubuntu   apt-get update && apt-get upgrade
#   Kali (rolling)  apt-get update && apt-get full-upgrade
#   Fedora          dnf upgrade
# It never touches the multikernel kernel (update/update-multikernel.sh) or
# the child disk (update/sync-child-kernel.sh), and does not reboot.
#
# Runs only when AUTO_UPDATE_MAINSTREAM=true in the config, or with --force.
# Usage: sudo update/update-mainstream.sh [--force] [--dry-run]
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/../lib/common.sh"
. "${SCRIPT_DIR}/../lib/detect.sh"
mk_load_config
FORCE=0
for a in "$@"; do
    case "${a}" in
        --force) FORCE=1 ;; --dry-run) MK_DRY_RUN=1 ;;
        --install) mk_ok "nothing to install"; exit 0 ;;
        -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) mk_die "unknown option: ${a}" ;;
    esac
done
mk_require_root
if [ "${AUTO_UPDATE_MAINSTREAM:-false}" != true ] && [ "${FORCE}" = 0 ]; then
    mk_info "AUTO_UPDATE_MAINSTREAM=false - nothing done (run with --force to update now)"
    exit 0
fi
id_like="$( . /etc/os-release 2>/dev/null; echo " ${ID:-} ${ID_LIKE:-} ")"
distro_id="$( . /etc/os-release 2>/dev/null; echo "${ID:-}")"
mk_step "Updating distribution packages"
mk_log INFO "mainstream update started"
rc=0
case "${id_like}" in
    *" arch "*)
        mk_run pacman -Syu --noconfirm || rc=$? ;;
    *" debian "*|*" ubuntu "*)
        export DEBIAN_FRONTEND=noninteractive
        mk_run apt-get update || rc=$?
        if [ "${rc}" = 0 ]; then
            # a rolling release needs full-upgrade (packages get replaced)
            if [ "${distro_id}" = kali ]; then mk_run apt-get -y -o Dpkg::Options::=--force-confold full-upgrade || rc=$?
            else mk_run apt-get -y -o Dpkg::Options::=--force-confold upgrade || rc=$?; fi
        fi ;;
    *" fedora "*|*" rhel "*|*" centos "*)
        mk_run dnf -y upgrade || rc=$? ;;
    *) mk_die "unsupported distribution (${id_like}) - update it with its own package manager" ;;
esac
if [ "${rc}" != 0 ]; then
    mk_log ERROR "mainstream update failed (exit ${rc})"
    mk_die "the package manager reported an error (exit ${rc}) - nothing else was changed"
fi
mk_log INFO "mainstream update finished"
mk_ok "packages updated"
newest="$(ls -1t /lib/modules 2>/dev/null | head -1)"
[ -n "${newest}" ] && [ "${newest}" != "$(uname -r)" ] && mk_info "a kernel was installed or updated - it is used after the next reboot (the PROJ-MK-ULTRA entries keep booting ${HOST_KERNEL_VERSION:-the multikernel kernel})"
exit 0
