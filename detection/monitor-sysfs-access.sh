#!/usr/bin/env bash
# monitor-sysfs-access.sh - state of the multikernel control interface
#
# One-shot, read-only check (mkultra audit runs it on a multikernel kernel):
#   - the multikernel filesystem is mounted and only root can write to it
#   - /dev/mktty (the child console) is not accessible to ordinary users
#   - every instance and its state; an instance in a failed state is ✗
#   - instances that PROJ-MK-ULTRA did not start (other names than the
#     configured agent and the smoke test) are pointed out
# Exit 1 if any ✗.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/../lib/common.sh"
. "${SCRIPT_DIR}/../lib/detect.sh"
. "${SCRIPT_DIR}/../lib/backend.sh"
mk_load_config
fail=0

if ! mountpoint -q "${MK_SYSFS}" 2>/dev/null; then
    if grep -qw multikernel /proc/filesystems 2>/dev/null; then mk_info "multikernel filesystem not mounted yet (it is mounted at the first launch)"
    else mk_info "not running a multikernel kernel - nothing to check"; fi
    exit 0
fi
mk_ok "multikernel filesystem mounted at ${MK_SYSFS}"
perm="$(stat -c %a "${MK_SYSFS}" 2>/dev/null || echo 0)"; own="$(stat -c %u "${MK_SYSFS}" 2>/dev/null || echo 0)"
if [ "${own}" != 0 ] || [ $(( 8#${perm} & 8#022 )) -ne 0 ]; then mk_err "${MK_SYSFS} is writable by non-root (owner uid ${own}, mode ${perm})"; fail=1; fi

if [ -e /dev/mktty ]; then
    tperm="$(stat -c %a /dev/mktty)"
    if [ $(( 8#${tperm} & 8#006 )) -ne 0 ]; then mk_err "/dev/mktty is accessible to every user (mode ${tperm}) - anyone could attach to the child console"; fail=1
    else mk_ok "/dev/mktty mode ${tperm}"; fi
fi

n=0
for i in $(mk_instances); do
    n=$((n + 1)); st="$(mk_instance_status "${i}")"
    case "${st}" in
        active|ready|loaded|empty) mk_ok "instance ${i}: ${st}" ;;
        *) mk_err "instance ${i}: ${st}"; fail=1 ;;
    esac
    case "${i}" in "${INSTANCE_NAME:-agent}"|mkultra-smoke) ;; *) mk_warn "instance ${i} was not created by PROJ-MK-ULTRA (expected: ${INSTANCE_NAME:-agent}, mkultra-smoke)" ;; esac
done
[ "${n}" = 0 ] && mk_ok "no instances"
[ -f "${MK_POOL_ENV}" ] && mk_info "pool: $(cat "${MK_POOL_ENV}")"
exit "${fail}"
