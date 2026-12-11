#!/usr/bin/env bash
# enforce-module-signing.sh - module signature enforcement for the multikernel host
#
# Scope: ONLY the PROJ-MK-ULTRA boot entries get module.sig_enforce=1 (via
# MODULE_SIGNING_ENFORCE in the config + 'mkultra boot-entries refresh').
# Your other kernels/entries are never edited (v1 sed'ed every entry).
#
#   1. key + certificate in /etc/mkultra/keys (separate files, key 0600)
#   2. sign any unsigned module of HOST_KERNEL_VERSION:
#        sign-file sha256 <key> <cert> <module>   (v1 passed 3 args - nothing was signed)
#   3. refuse to enforce while unsigned modules remain (next boot would lose
#      them - GPU/display drivers especially), unless you type ENFORCE
#   4. Secure Boot hosts: the cert must also be enrolled (prevention/enroll-mok.sh)
#
# Usage: sudo prevention/enforce-module-signing.sh [--disable] [--dry-run]

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/../lib/common.sh"
. "${SCRIPT_DIR}/../lib/detect.sh"
. "${SCRIPT_DIR}/../lib/bootloader.sh"
mk_load_config
KEYS="${MK_ETC}/keys"; KEY="${KEYS}/signing_key.pem"; CERT="${KEYS}/signing_cert.pem"
case "${1:-}" in
    --install) ;; --dry-run) MK_DRY_RUN=1 ;;
    --disable) mk_require_root; mk_config_set MODULE_SIGNING_ENFORCE false; "${MK_ROOT}/bin/mkultra" boot-entries refresh; exit $? ;;
esac
mk_require_root
KVER="${HOST_KERNEL_VERSION:?HOST_KERNEL_VERSION not set - install first}"
MODDIR="/lib/modules/${KVER}"; [ -d "${MODDIR}" ] || mk_die "${MODDIR} missing"

mk_step "Key"
if [ ! -f "${KEY}" ]; then
    mk_have openssl || mk_die "openssl is not installed"
    if [ "${MK_DRY_RUN:-0}" = 1 ]; then echo "  [dry-run] create ${KEY} and ${CERT}"
    else
        mkdir -p "${KEYS}"; chmod 700 "${KEYS}"
        # umask: the private key must never exist with wider permissions
        ( umask 077; openssl req -new -x509 -newkey rsa:4096 -sha256 -nodes -days 3650 \
            -subj "/CN=PROJ-MK-ULTRA module signing/" -keyout "${KEY}" -out "${CERT}" 2>/dev/null ) || mk_die "key generation failed"
        chmod 600 "${KEY}"; chmod 644 "${CERT}"; mk_manifest file "${KEY}"; mk_manifest file "${CERT}"
        mk_ok "created ${CERT}"
    fi
    mk_info "rebuild the kernel to trust it (build-multikernel.sh picks it up automatically)"
else mk_ok "key present"; fi

mk_step "Signing unsigned modules of ${KVER}"
SIGN=""
for c in "${KERNEL_SRC}/scripts/sign-file" "${MODDIR}/build/scripts/sign-file"; do [ -x "${c}" ] && SIGN="${c}" && break; done
unsigned=0; signed=0
while IFS= read -r m; do
    modinfo -F signer "${m}" 2>/dev/null | grep -q . && continue
    case "${m}" in *.zst|*.xz|*.gz) unsigned=$((unsigned + 1)); continue ;; esac   # compressed: sign before compression (rebuild)
    if [ -n "${SIGN}" ] && mk_run "${SIGN}" sha256 "${KEY}" "${CERT}" "${m}"; then signed=$((signed + 1)); else unsigned=$((unsigned + 1)); fi
done < <(find "${MODDIR}" -name '*.ko*' -type f)
[ -z "${SIGN}" ] && mk_warn "sign-file not found (kernel source tree absent)"
mk_info "signed now: ${signed}; still unsigned: ${unsigned}"

mk_step "Enforcement"
if [ "${unsigned}" -gt 0 ]; then
    mk_warn "${unsigned} module(s) of ${KVER} are unsigned or compressed-unsigned - enforcing would block them at the next boot"
    mk_confirm_typed ENFORCE "Enforce anyway?" || { mk_info "not enforced"; exit 0; }
fi
mk_config_set MODULE_SIGNING_ENFORCE true
"${MK_ROOT}/bin/mkultra" boot-entries refresh && mk_ok "module.sig_enforce=1 on the PROJ-MK-ULTRA entries only"
if [ "$(mk_detect_load; echo "${DET_SECUREBOOT:-}")" = enabled ]; then mk_info "Secure Boot: the certificate must also be enrolled - sudo bash prevention/enroll-mok.sh import"; fi
exit 0
