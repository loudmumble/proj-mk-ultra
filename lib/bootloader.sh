#!/usr/bin/env bash
# lib/bootloader.sh - boot-menu entries for the multikernel host
#
# Your existing entries untouched; ours are:
#   "PROJ-MK-ULTRA - host only"       multikernel host, no child
#   "PROJ-MK-ULTRA - isolated agent"  same + mkultra.autolaunch=agent, which
#                                     mkultra-launch.service turns into a
#                                     running child kernel at boot
#   "PROJ-MK-ULTRA - choose at boot"  same + mkultra.autolaunch=pick: a menu
#                                     on the console, before the desktop,
#                                     picks the resources (or host only)
#   "PROJ-MK-ULTRA - NAME (...)"      one per preset in /etc/mkultra/presets.d
#                                     (lib/presets.sh): the agent entry +
#                                     mkultra.preset=NAME, and the preset's own
#                                     movablecore= when it sets one
# Supported: systemd-boot (BLS entries) and GRUB (/etc/grub.d script, so
# grub-mkconfig / update-grub regenerate it instead of dropping it).
# The kernel command line is inherited from the CURRENT boot (minus the
# parameters managed here), so LUKS / LVM / btrfs-subvolume roots keep
# working without re-deriving them.

[ -n "${MK_BOOT_LOADED:-}" ] && return 0
MK_BOOT_LOADED=1
# shellcheck source=presets.sh
[ -n "${MK_PRESETS_LOADED:-}" ] || . "$(dirname "${BASH_SOURCE[0]}")/presets.sh"

MK_BOOT_ENV="${MK_ETC}/boot.env"
MK_GRUB_SCRIPT="/etc/grub.d/41_mkultra"

mk_boot_cmdline_host() {
    local base="${BOOT_CMDLINE_BASE:-${DET_CMDLINE_BASE:-}}" extra=""
    [ -n "${base}" ] || { mk_err "no base kernel command line known - run 'sudo mkultra detect'"; return 1; }
    # a base typed by hand may repeat parameters that are managed here
    base="$(mk_cmdline_strip "${base}")"
    extra="${DET_IOMMU_PARAM:-intel_iommu=on iommu=pt}"
    [ -n "${MOVABLECORE:-}" ] && extra+=" movablecore=${MOVABLECORE}"
    [ "${MODULE_SIGNING_ENFORCE:-false}" = "true" ] && extra+=" module.sig_enforce=1"
    [ -n "${HOST_CMDLINE_EXTRA:-}" ] && extra+=" ${HOST_CMDLINE_EXTRA}"
    echo "${base} ${extra}" | tr -s ' '
}
mk_boot_cmdline_agent() { local h; h="$(mk_boot_cmdline_host)" || return 1; echo "${h} mkultra.autolaunch=agent"; }
mk_boot_cmdline_pick() { local h; h="$(mk_boot_cmdline_host)" || return 1; echo "${h} mkultra.autolaunch=pick"; }

# Boot entries for presets. Sets MK_BOOT_PRESET_COUNT and, for i = 1..count,
# MK_BOOT_PRESET_<i>_NAME / _TITLE / _CMDLINE. A preset that does not load is
# left out with a warning (the other entries are still written).
mk_boot_presets_collect() {
    local name n=0 cl title
    MK_BOOT_PRESET_COUNT=0
    local snap stamp
    for name in $(mk_preset_names); do
        # the entry (title, movablecore=) and its stamp from ONE copy of the
        # preset: a preset replaced meanwhile cannot mix two revisions
        snap="$(mk_preset_snapshot "${name}")" || { mk_warn "preset ${name} left out of the boot menu (not readable, or not root's)"; continue; }
        stamp="$(mk_preset_stamp "${name}" "${snap}")"
        if ! mk_preset_load "${name}" "${snap}"; then rm -f "${snap}"; mk_warn "preset ${name} left out of the boot menu (see above)"; continue; fi
        rm -f "${snap}"
        # a preset that needs a bigger child memory zone brings its own
        if [ -n "${PRESET_MOVABLECORE}" ]; then cl="$(MOVABLECORE="${PRESET_MOVABLECORE}" mk_boot_cmdline_host)" || return 1
        else cl="$(mk_boot_cmdline_host)" || return 1; fi
        cl+=" mkultra.autolaunch=agent mkultra.preset=${name}@${stamp}"
        title="PROJ-MK-ULTRA - ${name}${PRESET_DESCRIPTION:+: ${PRESET_DESCRIPTION}} (CPUs ${PRESET_CPUS}, ${PRESET_MEMORY})"
        n=$(( n + 1 ))
        printf -v "MK_BOOT_PRESET_${n}_NAME" '%s' "${name}"
        printf -v "MK_BOOT_PRESET_${n}_TITLE" '%s' "${title}"
        printf -v "MK_BOOT_PRESET_${n}_CMDLINE" '%s' "${cl}"
    done
    MK_BOOT_PRESET_COUNT="${n}"
}

# BOOT_DEFAULT_ENTRY (host | agent | preset:NAME) -> entry id, empty = leave.
# A preset counts only when an entry was written for it
# (mk_boot_presets_collect / boot.env), not merely when its file exists.
_boot_default_id() {
    case "${BOOT_DEFAULT_ENTRY:-unchanged}" in
        host|agent|pick) echo "mkultra-${BOOT_DEFAULT_ENTRY}" ;;
        preset:*)
            local p="${BOOT_DEFAULT_ENTRY#preset:}" i nv
            for (( i=1; i<=${MK_BOOT_PRESET_COUNT:-0}; i++ )); do
                nv="MK_BOOT_PRESET_${i}_NAME"
                [ "${!nv}" = "${p}" ] && { echo "mkultra-preset-${p}"; return 0; }
            done
            mk_warn "BOOT_DEFAULT_ENTRY names preset '${p}', which has no boot entry (missing or not valid: sudo mkultra preset list) - default left unchanged" ;;
    esac
}

# Write /etc/mkultra/boot.env: the single source both adapters render from
mk_boot_env_write() {
    local kver="${HOST_KERNEL_VERSION:-}" vmlinuz initrd
    [ -n "${kver}" ] || { mk_err "HOST_KERNEL_VERSION is not set - build or select the multikernel kernel first (sudo bash ./install)"; return 1; }
    vmlinuz=$(mk_kernel_image "${kver}") || { mk_err "kernel image for ${kver} not found in /boot"; return 1; }
    initrd=$(mk_kernel_initrd "${kver}") || { mk_err "initramfs for ${kver} not found in /boot - build it first"; return 1; }
    MK_BOOT_KVER="${kver}"; MK_BOOT_VMLINUZ="${vmlinuz}"; MK_BOOT_INITRD="${initrd}"
    MK_BOOT_UCODE="${DET_UCODE_IMAGES:-}"
    MK_BOOT_CMDLINE_HOST="$(mk_boot_cmdline_host)" || return 1
    MK_BOOT_CMDLINE_AGENT="${MK_BOOT_CMDLINE_HOST} mkultra.autolaunch=agent"
    MK_BOOT_CMDLINE_PICK="${MK_BOOT_CMDLINE_HOST} mkultra.autolaunch=pick"
    # These strings are written into a file that root later sources, and
    # into GRUB/BLS entries: allow only characters that are inert in all
    # three (no quotes, $, backticks, ;, braces, newlines).
    mk_boot_presets_collect || return 1
    local v i presets=""
    for v in "${kver}" "${vmlinuz}" "${initrd}" "${MK_BOOT_UCODE}" "${MK_BOOT_CMDLINE_AGENT}"; do
        [[ "${v}" =~ ^[A-Za-z0-9\ _=,.:/@%+~-]*$ ]] || { mk_err "boot entry value contains characters that are unsafe to write into boot configuration: '${v}'. Set a clean BOOT_CMDLINE_BASE with: sudo mkultra config set BOOT_CMDLINE_BASE '<options>'"; return 1; }
    done
    # preset titles are built only from checked parts (name, description,
    # CPU list, size), but are checked again with the command lines
    for (( i=1; i<=MK_BOOT_PRESET_COUNT; i++ )); do
        local nv="MK_BOOT_PRESET_${i}_NAME" tv="MK_BOOT_PRESET_${i}_TITLE" cv="MK_BOOT_PRESET_${i}_CMDLINE"
        [[ "${!cv}" =~ ^[A-Za-z0-9\ _=,.:/@%+~-]*$ ]] && [[ "${!tv}" =~ ^[A-Za-z0-9\ _=,.:/@%+~()-]*$ ]] \
            || { mk_err "boot entry for preset ${!nv} contains characters that are unsafe in boot configuration"; return 1; }
        presets+="MK_BOOT_PRESET_${i}_NAME=\"${!nv}\""$'\n'"MK_BOOT_PRESET_${i}_TITLE=\"${!tv}\""$'\n'"MK_BOOT_PRESET_${i}_CMDLINE=\"${!cv}\""$'\n'
    done
    mk_write_file "${MK_BOOT_ENV}" 0644 <<EOF
# Generated by mkultra - edit ${MK_CONF} (or the presets in ${MK_PRESET_DIR})
# and run 'mkultra boot-entries refresh'
MK_BOOT_KVER="${kver}"
MK_BOOT_VMLINUZ="${vmlinuz}"
MK_BOOT_INITRD="${initrd}"
MK_BOOT_UCODE="${MK_BOOT_UCODE}"
MK_BOOT_CMDLINE_HOST="${MK_BOOT_CMDLINE_HOST}"
MK_BOOT_CMDLINE_AGENT="${MK_BOOT_CMDLINE_AGENT}"
MK_BOOT_CMDLINE_PICK="${MK_BOOT_CMDLINE_PICK}"
MK_BOOT_PRESET_COUNT="${MK_BOOT_PRESET_COUNT}"
${presets%$'\n'}
EOF
}

mk_boot_preview() {
    mk_detect_load
    cat <<EOF
Bootloader: ${DET_BOOTLOADER}
Kernel:     ${HOST_KERNEL_VERSION}
  image     $(mk_kernel_image "${HOST_KERNEL_VERSION}" 2>/dev/null || echo '(not built yet)')
  initramfs $(mk_kernel_initrd "${HOST_KERNEL_VERSION}" 2>/dev/null || echo '(not built yet)')

Entry "PROJ-MK-ULTRA - host only":
  $(mk_boot_cmdline_host 2>&1)

Entry "PROJ-MK-ULTRA - isolated agent":
  $(mk_boot_cmdline_agent 2>&1)

Entry "PROJ-MK-ULTRA - choose at boot" (a menu on the screen before the desktop):
  $(mk_boot_cmdline_pick 2>&1)
EOF
    local i t c
    mk_boot_presets_collect 2>&1 | sed 's/^/  /'
    mk_boot_presets_collect >/dev/null 2>&1
    for (( i=1; i<=MK_BOOT_PRESET_COUNT; i++ )); do
        t="MK_BOOT_PRESET_${i}_TITLE"; c="MK_BOOT_PRESET_${i}_CMDLINE"
        printf '\nEntry "%s":\n  %s\n' "${!t}" "${!c}"
    done
    [ "${MK_BOOT_PRESET_COUNT}" = 0 ] && printf '\n(no presets in %s - add one with: sudo mkultra preset save NAME --cpus LIST --memory SIZE)\n' "${MK_PRESET_DIR}"
    cat <<EOF

Your existing boot entries are not modified.
Default entry: ${BOOT_DEFAULT_ENTRY:-unchanged}
EOF
}

# ---------------------------------------------------------- systemd-boot ---
# BLS paths are relative to the partition holding the entries. When the
# kernel is not on that partition (ESP mounted at /efi), copy it under
# /mkultra/ there; the refresh hook keeps the copy current.
_sdboot_root() { dirname "$(dirname "${DET_BLS_DIR}")"; }

_sdboot_stage() { # file -> path relative to the BLS partition root
    local f="$1" root rf rr
    root="$(_sdboot_root)"
    rf="$(readlink -f "${f}")"; rr="$(readlink -f "${root}")"
    case "${rf}" in
        "${rr}"/*) echo "/${rf#"${rr}"/}"; return ;;
    esac
    if [ "${MK_DRY_RUN:-0}" = 1 ]; then echo "/mkultra/$(basename "${f}")"; return 0; fi
    mkdir -p "${root}/mkultra"
    local need free
    need=$(( $(stat -c %s "${f}" 2>/dev/null || echo 0) / 1048576 + 1 ))
    free=$(df -Pm "${root}" 2>/dev/null | awk 'NR==2{print $4}')
    if [ -n "${free}" ] && [ "${free}" -lt "$(( need + 8 ))" ]; then
        mk_err "not enough space on the boot partition ${root} for $(basename "${f}") (${need} MiB needed, ${free} MiB free) - remove old kernels from it or enlarge it"
        return 1
    fi
    # copy to a temporary name first: a full partition must not leave a
    # truncated kernel under the name the boot entry points at
    cp -f "${f}" "${root}/mkultra/.$(basename "${f}").new" && mv -f "${root}/mkultra/.$(basename "${f}").new" "${root}/mkultra/$(basename "${f}")" \
        || { rm -f "${root}/mkultra/.$(basename "${f}").new"; mk_err "copying $(basename "${f}") to ${root}/mkultra failed"; return 1; }
    mk_manifest file "${root}/mkultra/$(basename "${f}")"
    echo "/mkultra/$(basename "${f}")"
}

_sdboot_write() {
    # shellcheck disable=SC1090
    [ -n "${MK_BOOT_VMLINUZ:-}" ] || . "${MK_BOOT_ENV}"
    local lk ir uc u lines
    [ -n "${DET_BLS_DIR:-}" ] || { mk_err "systemd-boot entries directory unknown - run: sudo mkultra detect"; return 1; }
    # installs that boot unified kernel images have <esp>/loader but no
    # entries directory; systemd-boot reads one as soon as it exists
    if [ ! -d "${DET_BLS_DIR}" ]; then
        [ -d "$(dirname "${DET_BLS_DIR}")" ] || { mk_err "systemd-boot loader directory not found ($(dirname "${DET_BLS_DIR}")) - is the EFI partition mounted? Then run: sudo mkultra detect"; return 1; }
        if [ "${MK_DRY_RUN:-0}" = 1 ]; then echo "  [dry-run] mkdir ${DET_BLS_DIR}"
        else mkdir -p "${DET_BLS_DIR}" || { mk_err "cannot create ${DET_BLS_DIR}"; return 1; }; fi
    fi
    lk=$(_sdboot_stage "${MK_BOOT_VMLINUZ}") || return 1
    ir=$(_sdboot_stage "${MK_BOOT_INITRD}") || return 1
    lines=""
    for u in ${MK_BOOT_UCODE}; do uc=$(_sdboot_stage "${u}") || return 1; lines+="initrd  ${uc}"$'\n'; done
    lines+="initrd  ${ir}"
    mk_write_file "${DET_BLS_DIR}/mkultra-host.conf" 0644 <<EOF
title   PROJ-MK-ULTRA - host only
version ${MK_BOOT_KVER}
sort-key mkultra-1
linux   ${lk}
${lines}
options ${MK_BOOT_CMDLINE_HOST}
EOF
    mk_write_file "${DET_BLS_DIR}/mkultra-agent.conf" 0644 <<EOF
title   PROJ-MK-ULTRA - isolated agent
version ${MK_BOOT_KVER}
sort-key mkultra-2
linux   ${lk}
${lines}
options ${MK_BOOT_CMDLINE_AGENT}
EOF
    mk_write_file "${DET_BLS_DIR}/mkultra-pick.conf" 0644 <<EOF
title   PROJ-MK-ULTRA - choose at boot
version ${MK_BOOT_KVER}
sort-key mkultra-2-pick
linux   ${lk}
${lines}
options ${MK_BOOT_CMDLINE_PICK:-${MK_BOOT_CMDLINE_HOST} mkultra.autolaunch=pick}
EOF
    mk_manifest bootentry "${DET_BLS_DIR}/mkultra-host.conf"
    mk_manifest bootentry "${DET_BLS_DIR}/mkultra-agent.conf"
    mk_manifest bootentry "${DET_BLS_DIR}/mkultra-pick.conf"
    local i f keep=" " nv tv cv
    for (( i=1; i<=${MK_BOOT_PRESET_COUNT:-0}; i++ )); do
        nv="MK_BOOT_PRESET_${i}_NAME"; tv="MK_BOOT_PRESET_${i}_TITLE"; cv="MK_BOOT_PRESET_${i}_CMDLINE"
        f="${DET_BLS_DIR}/mkultra-preset-${!nv}.conf"; keep+="${f} "
        mk_write_file "${f}" 0644 <<EOF || { mk_err "writing the boot entry for preset ${!nv} failed"; return 1; }
title   ${!tv}
version ${MK_BOOT_KVER}
sort-key mkultra-3-${!nv}
linux   ${lk}
${lines}
options ${!cv}
EOF
        mk_manifest bootentry "${f}"
    done
    # entries of presets that were deleted (or became invalid) since the
    # last refresh: an entry left behind would boot a stale choice
    for f in "${DET_BLS_DIR}"/mkultra-preset-*.conf; do
        [ -f "${f}" ] || continue
        case "${keep}" in *" ${f} "*) ;; *) mk_run rm -f "${f}" || { mk_err "cannot remove the stale entry ${f}"; return 1; } ;; esac
    done
    local def; def="$(_boot_default_id)"
    if [ -n "${def}" ]; then
        mk_run bootctl set-default "${def}.conf" || mk_warn "bootctl did not accept ${def}.conf as the default - default left unchanged"
    fi
    mk_ok "systemd-boot entries written to ${DET_BLS_DIR}"
}

# ------------------------------------------------------------------ GRUB ---
_grub_regen() {
    local mk="${DET_GRUB_MKCONFIG:-grub-mkconfig}"
    if mk_have update-grub; then mk_run update-grub
    elif mk_have "${mk}"; then mk_run "${mk}" -o "${DET_GRUB_CFG:-/boot/grub/grub.cfg}"
    else mk_err "neither update-grub nor grub-mkconfig found"; return 1; fi
}

_grub_write() {
    mk_write_file "${MK_GRUB_SCRIPT}" 0755 <<'EOF'
#!/bin/sh
# PROJ-MK-ULTRA boot entries - generated from /etc/mkultra/boot.env
# Regenerated on every grub-mkconfig / update-grub run.
set -e
[ -f /etc/mkultra/boot.env ] || exit 0
. /etc/mkultra/boot.env
[ -f "${MK_BOOT_VMLINUZ}" ] || exit 0
prefix="/usr"; exec_prefix="/usr"; datarootdir="/usr/share"
for lib in /usr/share/grub/grub-mkconfig_lib /usr/share/grub2/grub-mkconfig_lib; do
    [ -f "${lib}" ] && . "${lib}" && break
done
GRUB_PROBE="$(command -v grub-probe || command -v grub2-probe)"
dev=$(${GRUB_PROBE} --target=device "${MK_BOOT_VMLINUZ}")
prep=$(prepare_grub_to_access_device "${dev}" | sed 's/^/\t/')
kpath=$(make_system_path_relative_to_its_root "${MK_BOOT_VMLINUZ}")
ipaths=""
for u in ${MK_BOOT_UCODE}; do ipaths="${ipaths} $(make_system_path_relative_to_its_root "${u}")"; done
ipaths="${ipaths} $(make_system_path_relative_to_its_root "${MK_BOOT_INITRD}")"
entry() { # id title options
    echo "Found $2 (${MK_BOOT_KVER})" >&2
    cat <<ENTRY
menuentry '$2' --class gnu-linux --id '$1' {
	load_video
	insmod gzio
${prep}
	linux ${kpath} $3
	initrd ${ipaths}
}
ENTRY
}
entry mkultra-host "PROJ-MK-ULTRA - host only" "${MK_BOOT_CMDLINE_HOST}"
entry mkultra-agent "PROJ-MK-ULTRA - isolated agent" "${MK_BOOT_CMDLINE_AGENT}"
# a boot.env written by an older version has no pick line
[ -z "${MK_BOOT_CMDLINE_PICK:-}" ] || entry mkultra-pick "PROJ-MK-ULTRA - choose at boot" "${MK_BOOT_CMDLINE_PICK}"
# one entry per preset (/etc/mkultra/presets.d)
i=1
while [ "${i}" -le "${MK_BOOT_PRESET_COUNT:-0}" ]; do
    eval "name=\${MK_BOOT_PRESET_${i}_NAME} title=\${MK_BOOT_PRESET_${i}_TITLE} opts=\${MK_BOOT_PRESET_${i}_CMDLINE}"
    entry "mkultra-preset-${name}" "${title}" "${opts}"
    i=$((i + 1))
done
EOF
    _grub_regen || { mk_err "regenerating the GRUB configuration failed"; return 1; }
    local def; def="$(_boot_default_id)"
    if [ -n "${def}" ]; then
        if grep -q '^GRUB_DEFAULT=saved' /etc/default/grub 2>/dev/null; then
            local gs; gs=$(command -v grub-set-default || command -v grub2-set-default)
            [ -n "${gs}" ] && { mk_run "${gs}" "${def}" || mk_warn "${gs} did not accept ${def} as the default - default left unchanged"; }
        else
            mk_warn "GRUB_DEFAULT is not 'saved' - pick the PROJ-MK-ULTRA entry from the menu (default left unchanged)"
        fi
    fi
    mk_ok "GRUB entries generated (${MK_GRUB_SCRIPT})"
}

# ------------------------------------------------------- menu visibility ---
# Many installs hide the boot menu (Arch systemd-boot: timeout 0; Ubuntu/
# some Kali: GRUB_TIMEOUT_STYLE=hidden). Then there is nothing to select.
mk_boot_menu_show() { # seconds
    local secs="${1:-5}"
    [[ "${secs}" =~ ^[0-9]+$ ]] || secs=5
    mk_detect_load
    case "${DET_BOOTLOADER}" in
        systemd-boot)
            [ -n "${DET_ESP:-}" ] && [ -d "${DET_ESP}/loader" ] || { mk_warn "systemd-boot's loader directory was not found - menu timeout left unchanged"; return 0; }
            local lc="${DET_ESP}/loader/loader.conf"
            mk_backup "${lc}"
            if grep -q '^timeout' "${lc}" 2>/dev/null; then mk_run sed -i "s/^timeout.*/timeout ${secs}/" "${lc}"
            else mk_run sh -c 'printf "%s\n" "$1" >> "$2"' _ "timeout ${secs}" "${lc}"; fi
            mk_ok "systemd-boot menu: shown for ${secs}s (${lc})" ;;
        grub)
            mk_backup /etc/default/grub
            [ -f /etc/default/grub ] || { mk_warn "/etc/default/grub not found - menu settings left unchanged"; return 0; }
            if grep -q '^GRUB_TIMEOUT_STYLE=' /etc/default/grub; then mk_run sed -i 's/^GRUB_TIMEOUT_STYLE=.*/GRUB_TIMEOUT_STYLE=menu/' /etc/default/grub
            else mk_run sh -c 'printf "%s\n" "$1" >> "$2"' _ 'GRUB_TIMEOUT_STYLE=menu' /etc/default/grub; fi
            if grep -q '^GRUB_TIMEOUT=' /etc/default/grub; then mk_run sed -i "s/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=${secs}/" /etc/default/grub
            else mk_run sh -c 'printf "%s\n" "$1" >> "$2"' _ "GRUB_TIMEOUT=${secs}" /etc/default/grub; fi
            ls /etc/default/grub.d/*.cfg >/dev/null 2>&1 && grep -lE '^GRUB_TIMEOUT(_STYLE)?=' /etc/default/grub.d/*.cfg >/dev/null 2>&1 \
                && mk_warn "a file in /etc/default/grub.d also sets the GRUB timeout and wins over /etc/default/grub - if no menu appears, edit it there"
            mk_ok "GRUB menu: shown for ${secs}s (applied when entries are generated)" ;;
    esac
}

# ----------------------------------------------------------- public API ---
mk_boot_entries_write() {
    mk_detect_load
    case "${DET_BOOTLOADER:-unknown}" in
        systemd-boot|grub) ;;
        *) mk_err "no supported bootloader detected (${DET_BOOTLOADER:-unknown}) - add the two entries by hand. Kernel: $(mk_kernel_image "${HOST_KERNEL_VERSION:-}" 2>/dev/null || echo '?'), options: $(mk_boot_cmdline_agent 2>/dev/null)"
           return 1 ;;
    esac
    # one writer at a time: two refreshes (preset save + a package hook)
    # must not publish an older set of presets over a newer one
    (
        if mk_have flock && [ "${MK_DRY_RUN:-0}" != 1 ]; then
            mkdir -p "${MK_RUN}" 2>/dev/null
            exec 9> "${MK_RUN}/boot-entries.lock" && flock -w 60 9 || { mk_err "another boot entry refresh is still running"; exit 1; }
        fi
        # The watcher compares the boot files with a baseline. When they
        # matched it before this write, every difference afterwards is this
        # write (refreshes are serialised by the lock above): record exactly
        # that. When they did NOT match, the earlier drift stays reported -
        # it is not accepted on the back of a preset change.
        local integ="${MK_ROOT}/detection/monitor-boot-integrity.sh" clean=0 rc=0
        if [ "${MK_DRY_RUN:-0}" != 1 ] && [ -s "${MK_STATE}/boot-baseline.sha256" ] && [ -x "${integ}" ]; then
            "${integ}" --verify --quiet >/dev/null 2>&1 && clean=1
        fi
        mk_boot_env_write || exit 1
        case "${DET_BOOTLOADER}" in
            systemd-boot) _sdboot_write ;;
            grub)         _grub_write ;;
        esac
        rc=$?
        if [ "${clean}" = 1 ]; then
            "${integ}" --baseline --quiet --reason boot-entries >/dev/null 2>&1 || mk_warn "boot integrity baseline not updated - run: sudo mkultra rebaseline"
        elif [ -s "${MK_STATE}/boot-baseline.sha256" ] && [ "${MK_DRY_RUN:-0}" != 1 ]; then
            mk_warn "the boot files already differed from the integrity baseline before this refresh - the watcher keeps reporting it. Check: sudo mkultra audit; if all of it is yours: sudo mkultra rebaseline"
        fi
        exit "${rc}"
    )
}

mk_boot_entries_remove() {
    mk_detect_load
    case "${DET_BLS_DIR:-}" in
        /*/loader/entries)
            mk_run rm -f "${DET_BLS_DIR}/mkultra-host.conf" "${DET_BLS_DIR}/mkultra-agent.conf" "${DET_BLS_DIR}/mkultra-pick.conf"
            local f; for f in "${DET_BLS_DIR}"/mkultra-preset-*.conf; do [ -f "${f}" ] && mk_run rm -f "${f}"; done
            [ -d "$(_sdboot_root)/mkultra" ] && mk_run rm -rf "$(_sdboot_root)/mkultra"
            # a default that pointed at our entries would now point nowhere
            case "${BOOT_DEFAULT_ENTRY:-unchanged}" in host|agent|pick|preset:*) mk_have bootctl && mk_run bootctl set-default "" 2>/dev/null || true ;; esac ;;
    esac
    if [ -f "${MK_GRUB_SCRIPT}" ]; then
        mk_run rm -f "${MK_GRUB_SCRIPT}"
        _grub_regen || mk_warn "could not regenerate the GRUB configuration - run update-grub / grub-mkconfig yourself"
    fi
    mk_run rm -f "${MK_BOOT_ENV}"
    mk_ok "PROJ-MK-ULTRA boot entries removed"
}

# Next boot only: host-only entry (autolaunch safety net). MK_ONESHOT=1 then.
mk_boot_oneshot_host() {
    MK_ONESHOT=0
    mk_detect_load
    case "${DET_BOOTLOADER}" in
        systemd-boot) bootctl set-oneshot mkultra-host.conf 2>/dev/null && MK_ONESHOT=1 && mk_info "next boot: host-only entry (one time)" ;;
        grub)
            local gr; gr=$(command -v grub-reboot || command -v grub2-reboot)
            [ -n "${gr}" ] && grep -q '^GRUB_DEFAULT=saved' /etc/default/grub 2>/dev/null && "${gr}" mkultra-host 2>/dev/null && MK_ONESHOT=1 && mk_info "next boot: host-only entry (one time)" ;;
    esac
    return 0
}

# Offer the restart into that entry. 1: not now.
mk_restart_offer() {
    echo
    mk_info "this machine has to restart into the entry 'PROJ-MK-ULTRA - host only'. After that, run: sudo mkultra"
    mk_is_tty && [ "${MK_DRY_RUN:-0}" != 1 ] && mk_confirm "Restart now? (save your work first)" n || return 1
    mk_boot_oneshot_host
    [ "${MK_ONESHOT}" = 1 ] || { mk_warn "choose 'PROJ-MK-ULTRA - host only' in the boot menu yourself (hold Space for systemd-boot, Shift or Esc for GRUB)"; sleep 5; }
    systemctl reboot || { mk_err "the restart could not be started"; return 1; }
    exit 0
}

# Hooks that keep entries and integrity baselines correct across updates
mk_boot_hooks_install() {
    local bin="${MK_PREFIX}/bin/mkultra"
    if [ -d /etc/pacman.d ] || [ "${DET_PKG:-}" = pacman ]; then
        mk_write_file /etc/pacman.d/hooks/95-mkultra.hook 0644 <<EOF
[Trigger]
Operation = Install
Operation = Upgrade
Operation = Remove
Type = Path
Target = usr/lib/modules/*/vmlinuz
Target = boot/*
Target = usr/lib/initcpio/*

[Action]
Description = PROJ-MK-ULTRA: refresh boot entries and integrity baseline
When = PostTransaction
Exec = ${bin} post-update pacman
EOF
    fi
    if [ "${DET_PKG:-}" = apt ]; then
        mk_write_file /etc/kernel/postinst.d/zz-mkultra 0755 <<EOF
#!/bin/sh
exec ${bin} post-update kernel-postinst "\$@"
EOF
        mk_write_file /etc/apt/apt.conf.d/99mkultra 0644 <<EOF
DPkg::Post-Invoke { "if [ -x ${bin} ]; then ${bin} post-update apt || true; fi"; };
EOF
    fi
    if [ "${DET_KERNEL_INSTALL:-no}" = yes ]; then
        mk_write_file /etc/kernel/install.d/95-mkultra.install 0755 <<EOF
#!/bin/sh
# kernel-install plugin: COMMAND KERNEL_VERSION ...
case "\${1:-}" in
    add|remove) exec ${bin} post-update kernel-install "\$@" ;;
esac
exit 0
EOF
    fi
    if [ -d /etc/initramfs/post-update.d ] || [ "${DET_INITRAMFS:-}" = initramfs-tools ]; then
        mk_write_file /etc/initramfs/post-update.d/zz-mkultra 0755 <<EOF
#!/bin/sh
exec ${bin} post-update initramfs "\$@"
EOF
    fi
    mk_ok "update hooks installed"
}
