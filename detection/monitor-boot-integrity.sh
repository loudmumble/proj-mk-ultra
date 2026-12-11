#!/usr/bin/env bash
# monitor-boot-integrity.sh - boot chain integrity (kernel, initramfs, boot entries)
#
#   --verify   (default) compare /boot against the stored baseline; exit 1 on drift
#   --baseline --reason WHY
#              record the current state as trusted. Called by the installer,
#              the package-manager hooks after a sanctioned update, and
#              'mkultra rebaseline'. Never called implicitly by --verify (the
#              v1 script re-baselined before comparing, so it could never fail).
#   --quiet    print only problems
#
# Baseline: /var/lib/mkultra/boot-baseline.sha256 (sha256sum format) +
#           boot-baseline.log (who/why/when for every re-baseline)

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "${SCRIPT_DIR}/../lib/common.sh"
. "${SCRIPT_DIR}/../lib/detect.sh"

BASELINE="${MK_STATE}/boot-baseline.sha256"
MODE=verify; REASON="manual"; QUIET=0
while [ $# -gt 0 ]; do
    case "$1" in
        --verify) MODE=verify ;;
        --baseline) MODE=baseline ;;
        --reason) REASON="$(tr -c 'A-Za-z0-9._-' '_' <<< "${2:-manual}" | sed 's/_$//')"; shift ;;
        --quiet) QUIET=1 ;;
        --install|--audit) ;;   # v1 flags: verify
        *) ;;
    esac
    shift
done

mk_require_root   # initramfs images are often readable by root only

# Files that define what boots: kernels + initramfs + microcode in /boot,
# the bootloader's own EFI programs, BLS entries and the kernels they point
# at on the entries partition (kernel-install layout and our own copies),
# GRUB config + our GRUB script, our boot.env.
boot_files() {
    mk_detect_load
    local blsroot=""
    case "${DET_BLS_DIR:-}" in /*/loader/entries) blsroot="$(dirname "$(dirname "${DET_BLS_DIR}")")" ;; esac
    {
        find /boot -maxdepth 1 -type f \( -name 'vmlinuz*' -o -name 'initramfs*' -o -name 'initrd*' -o -name '*-ucode.img' \) 2>/dev/null
        [ -n "${DET_ESP:-}" ] && [ -d "${DET_ESP}/EFI" ] && find "${DET_ESP}/EFI" -maxdepth 3 -type f -iname '*.efi' 2>/dev/null
        [ -n "${blsroot}" ] && find "${DET_BLS_DIR}" -maxdepth 1 -type f -name '*.conf' 2>/dev/null
        [ -n "${blsroot}" ] && [ -f "${blsroot}/loader/loader.conf" ] && echo "${blsroot}/loader/loader.conf"
        [ -n "${blsroot}" ] && [ -d "${blsroot}/mkultra" ] && find "${blsroot}/mkultra" -type f 2>/dev/null
        [ -n "${blsroot}" ] && find "${blsroot}" -mindepth 3 -maxdepth 3 -type f \( -name 'linux' -o -name 'initrd*' -o -name '*.img' \) -not -path "${blsroot}/EFI/*" 2>/dev/null
        [ -n "${DET_GRUB_CFG:-}" ] && [ -f "${DET_GRUB_CFG}" ] && echo "${DET_GRUB_CFG}"
        [ -f /etc/grub.d/41_mkultra ] && echo /etc/grub.d/41_mkultra
        [ -f "${MK_ETC}/boot.env" ] && echo "${MK_ETC}/boot.env"
        [ -f /etc/kernel/cmdline ] && echo /etc/kernel/cmdline
    } | grep -vF '\' | LC_ALL=C sort -u
}
# names recorded in a baseline (sha256sum format: 64 hex, two spaces, name)
baseline_names() { sed 's/^[0-9a-f]\{64\}  //' "${BASELINE}" | LC_ALL=C sort -u; }

case "${MODE}" in
    baseline)
        mkdir -p "${MK_STATE}"
        # Audit trail: a re-baseline accepts whatever is in /boot now. Record
        # exactly which files it accepted, so a change that was slipped in
        # before a routine update is visible afterwards.
        if [ -s "${BASELINE}" ]; then
            acc=$( { sha256sum --quiet -c "${BASELINE}" 2>/dev/null | sed 's/: [A-Za-z ]*$//'; LC_ALL=C comm -13 <(baseline_names) <(boot_files); } | tr '\n' ' ')
            if [ -n "${acc// /}" ]; then
                echo "$(date -Iseconds) ACCEPTED-CHANGES reason=${REASON} files: ${acc}" >> "${MK_STATE}/boot-baseline.log"
                mk_log WARN "boot re-baseline (${REASON}) accepted changed/new files: ${acc}"
            fi
        fi
        boot_files | xargs -r -d '\n' sha256sum > "${BASELINE}.tmp" 2>/dev/null
        [ -s "${BASELINE}.tmp" ] || { rm -f "${BASELINE}.tmp"; mk_die "no boot files found to baseline (is /boot mounted?)"; }
        mv -f "${BASELINE}.tmp" "${BASELINE}"
        echo "$(date -Iseconds) baseline by ${SUDO_USER:-$(id -un)} reason=${REASON} files=$(wc -l < "${BASELINE}")" >> "${MK_STATE}/boot-baseline.log"
        mk_log INFO "boot baseline recorded (${REASON})"
        [ "${QUIET}" = 1 ] || mk_ok "boot baseline recorded: $(wc -l < "${BASELINE}") files (${REASON})"
        ;;
    verify)
        if [ ! -s "${BASELINE}" ]; then
            mk_warn "no boot baseline yet - run: sudo mkultra rebaseline"
            exit 2
        fi
        drift=0
        # sha256sum prints "<name>: FAILED" (changed) or "<name>: FAILED open or read" (gone)
        changed=$(sha256sum --quiet -c "${BASELINE}" 2>/dev/null | sed 's/: [A-Za-z ]*$//' || true)
        added=$(LC_ALL=C comm -13 <(baseline_names) <(boot_files))
        while IFS= read -r f; do [ -n "${f}" ] || continue; if [ -e "${f}" ]; then mk_err "CHANGED  ${f}"; else mk_err "MISSING  ${f}"; fi; drift=1; done <<< "${changed}"
        while IFS= read -r f; do [ -n "${f}" ] || continue; mk_err "NEW      ${f}"; drift=1; done <<< "${added}"
        if [ "${drift}" = 0 ]; then
            [ "${QUIET}" = 1 ] || mk_ok "boot chain matches baseline ($(wc -l < "${BASELINE}") files, last: $(tail -1 "${MK_STATE}/boot-baseline.log" 2>/dev/null | cut -d' ' -f1))"
            exit 0
        fi
        mk_log WARN "boot integrity drift: ${changed//$'\n'/ } ${added//$'\n'/ }"
        mk_info "if you just updated your system yourself: sudo mkultra rebaseline"
        exit 1
        ;;
esac
