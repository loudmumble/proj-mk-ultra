#!/usr/bin/env bash
# kernel-pin.sh - read / move / verify the multikernel source pin
#
# The pin is KERNEL_PINNED_COMMIT: default in lib/common.sh, overridable in
# /etc/mkultra/mkultra.conf. 'set' updates both (when installed).
#   kernel-pin.sh get
#   kernel-pin.sh set <sha>        then: sudo update/update-multikernel.sh
#   kernel-pin.sh verify [srcdir]
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/../lib/common.sh"
mk_load_config
LIBF="${MK_ROOT}/lib/common.sh"
case "${1:-get}" in
    get) echo "pin: ${KERNEL_PINNED_COMMIT}" ;;
    set)
        new="${2:-}"; [[ "${new}" =~ ^[0-9a-f]{7,40}$ ]] || mk_die "usage: $0 set <commit sha>"
        old="${KERNEL_PINNED_COMMIT}"
        [ -w "${LIBF}" ] || mk_die "cannot write ${LIBF} - run with sudo"
        sed -i "s|^\(    : \"\${KERNEL_PINNED_COMMIT:=\)[0-9a-f]*\(}\"\)|\1${new}\2|" "${LIBF}"
        [ -f "${MK_CONF}" ] && [ -w "${MK_CONF}" ] && mk_config_set KERNEL_PINNED_COMMIT "${new}"
        mk_ok "pin: ${old} -> ${new}"
        mk_info "the pin is used when KERNEL_TRACK=pinned (now: ${KERNEL_TRACK}); rebuild with: sudo update/update-multikernel.sh" ;;
    verify)
        src="${2:-${KERNEL_SRC}}"; head=$(git -C "${src}" rev-parse HEAD 2>/dev/null || echo none)
        [[ "${head}" == "${KERNEL_PINNED_COMMIT}"* ]] && mk_ok "${src} at pin ${KERNEL_PINNED_COMMIT}" || { mk_err "${src} at ${head:0:12}, pin ${KERNEL_PINNED_COMMIT}"; exit 1; } ;;
    *) echo "usage: $0 get|set <sha>|verify [srcdir]"; exit 1 ;;
esac
