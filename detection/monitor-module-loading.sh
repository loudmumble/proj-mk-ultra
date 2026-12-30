#!/usr/bin/env bash
# monitor-module-loading.sh - kernel modules on the HOST
#
# One-shot, read-only check (mkultra audit runs it). The host kernel is the
# one that can reach everything, so what is loaded into it matters:
#   - every loaded module that taints the kernel is listed with its flags
#     (/sys/module/<name>/taint: O = out-of-tree, E = unsigned, P = proprietary,
#     F = force-loaded, C = staging)
#   - whether module signatures are enforced (module.sig_enforce)
#   - the kernel lockdown state
# Out-of-tree, unsigned, proprietary or force-loaded modules are ✗ here (the
# resident watcher treats the same taint as a violation); everything else
# is informational. Exit 1 if any ✗.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/../lib/common.sh"
mk_load_config 2>/dev/null || true
fail=0; total=0; tainting=0
enf="$(cat "${MK_SYSROOT:-}/sys/module/module/parameters/sig_enforce" 2>/dev/null || echo '?')"
allow=" ${HOST_TAINT_ALLOW_MODULES:-} "

for m in "${MK_SYSROOT:-}"/sys/module/*; do
    [ -f "${m}/taint" ] || continue          # built-in "modules" have no taint file
    total=$((total + 1))
    flags="$(cat "${m}/taint" 2>/dev/null || true)"
    [ -n "${flags}" ] || continue
    tainting=$((tainting + 1))
    name="$(basename "${m}")"
    case "${flags}" in
        *[EPF]*) mk_err "module ${name} taints the host kernel (${flags})"; fail=1 ;;
        *O*)
            if [ "${enf}" = Y ] && [ -n "${HOST_TAINT_ALLOW_MODULES:-}" ] && [[ "${allow}" == *" ${name} "* ]]; then
                mk_ok "module ${name} is signed and allowlisted (HOST_TAINT_ALLOW_MODULES, flags: ${flags})"
            else
                mk_err "module ${name} taints the host kernel (${flags})"; fail=1
            fi ;;
        *)        mk_warn "module ${name} taint flags: ${flags}" ;;
    esac
done
[ "${tainting}" = 0 ] && mk_ok "${total} loaded modules, none taints the kernel"

case "${enf}" in
    Y) mk_ok "module signatures are enforced on the host" ;;
    N) mk_info "module signatures are not enforced on the host (MODULE_SIGNING_ENFORCE=${MODULE_SIGNING_ENFORCE:-false})" ;;
    *) mk_info "this kernel was built without module signature support" ;;
esac
if [ -r "${MK_SYSROOT:-}/sys/kernel/security/lockdown" ]; then
    mk_info "host kernel lockdown: $(grep -o '\[[a-z]*\]' "${MK_SYSROOT:-}/sys/kernel/security/lockdown" | tr -d '[]')"
fi
exit "${fail}"
