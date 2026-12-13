#!/usr/bin/env bash
# lib/tui.sh - "mkultra tui": the day-to-day menu
#
# Built on lib/ui.sh (whiptail, dialog or plain prompts) and on the scan in
# lib/detect.sh. Every action runs the matching mkultra subcommand, so the
# menu never does anything the command line could not, and a failing step
# shows its messages and returns to the menu instead of ending the program.
#
#   status, launch with the saved settings, launch with CPUs / memory /
#   devices picked from the scan (limited to what this boot can give a
#   child), launch or delete a preset, save a custom choice as a preset or
#   as the saved settings, console, stop, stop + release, smoke test, doctor
#
# Uses, when present:
#   mk_launch_limits / mk_launch_validate (lib/backend.sh)  - limits of this boot
#   mk_preset_names / _load / _save / _delete (lib/presets.sh) - presets
# Without them the menu falls back to the scan and hides the preset items.

[ -n "${MK_TUI_LOADED:-}" ] && return 0
MK_TUI_LOADED=1

# The command the actions run. Tests point MK_TUI_MKULTRA at a recorder.
_tui_bin() { echo "${MK_TUI_MKULTRA:-${SELF:-mkultra}}"; }
_tui_strip() { sed 's/\x1b\[[0-9;]*m//g'; }
_tui_have() { declare -F "$1" >/dev/null 2>&1; }

# Presets are optional. lib/presets.sh is loaded only for the menu, and
# only when it is root-owned and not group/world-writable (it runs as root).
tui_presets_load() {
    _tui_have mk_preset_names && return 0
    local f="${MK_LIB_DIR}/presets.sh"
    [ -f "${f}" ] || return 0
    if mk_conf_trusted "${f}"; then
        # shellcheck disable=SC1090
        . "${f}"
    else mk_warn "ignoring ${f}: not owned by root or group/world-writable"; fi
    return 0
}

# The scan is redone once per boot: devices and the movable zone can only
# change across a reboot, and a scan after a launch would miss parked CPUs
# (mk_detect_all keeps the complete cpu-map from before the pool for that).
tui_scan_refresh() {
    local f="${MK_STATE}/detect.env" bt mt
    bt=$(awk '/^btime/{print $2; exit}' /proc/stat 2>/dev/null); bt="${bt:-0}"
    mt=$(stat -c %Y "${f}" 2>/dev/null || echo 0)
    if [ ! -f "${f}" ] || [ "${mt}" -lt "${bt}" ]; then
        mk_info "scanning this machine (once per boot)"
        mk_detect_all >/dev/null 2>&1 || mk_warn "the scan reported problems: sudo mkultra detect"
    fi
    mk_detect_load
}

# What a child may use this boot:
#   LIM_CPUS         CPUs a child may get (never CPU 0)
#   LIM_MEM_MAX_MIB  largest child memory, "" or 0 when unknown
#   LIM_POOL_CPUS / LIM_POOL_MEMORY  the pool reserved this boot, if any
tui_limits() {
    LIM_CPUS=""; LIM_MEM_MAX_MIB=""; LIM_POOL_CPUS=""; LIM_POOL_MEMORY=""
    if _tui_have mk_launch_limits; then
        mk_launch_limits >/dev/null 2>&1 || true
        return 0
    fi
    local all c out=""
    all=$(awk '{print $1}' "${MK_STATE}/cpu-map" 2>/dev/null | tr '\n' ' ')
    [ -n "${all// /}" ] || all=$(mk_list_expand "${DET_CPU_ONLINE:-0}")
    for c in ${all}; do [ "${c}" = 0 ] || out+="${c} "; done
    LIM_CPUS=$(mk_list_compress "${out}")
    local z="${DET_ZONE_MOVABLE_MIB:-0}" hr="${POOL_HEADROOM_MB:-128}"
    [[ "${z}" =~ ^[0-9]+$ ]] || z=0; [[ "${hr}" =~ ^[0-9]+$ ]] || hr=128
    [ "${z}" -gt "${hr}" ] && LIM_MEM_MAX_MIB=$(( z - hr ))
    if [ -f "${MK_POOL_ENV}" ]; then
        LIM_POOL_CPUS="$(. "${MK_POOL_ENV}" 2>/dev/null; echo "${POOL_CPUS:-}")"
        LIM_POOL_MEMORY="$(. "${MK_POOL_ENV}" 2>/dev/null; echo "${POOL_MEMORY:-}")"
    fi
    return 0
}

tui_running() { # -> instance names, one line
    mountpoint -q "${MK_SYSFS}" 2>/dev/null || return 0
    mk_instances 2>/dev/null | tr '\n' ' ' | sed 's/ $//'
}

_tui_gib() { # MiB -> "12G" / "11.5G"
    local m="$1"
    if [ $(( m % 1024 )) -eq 0 ]; then echo "$(( m / 1024 ))G"
    else printf '%d.%dG' $(( m / 1024 )) $(( (m % 1024) * 10 / 1024 )); fi
}

tui_summary() { # the text above the main menu
    local run n
    if [ "${DET_RUNNING_IS_MK:-no}" = yes ]; then echo "Kernel   $(uname -r) (multikernel)"
    else echo "Kernel   $(uname -r) - NOT the multikernel kernel: reboot into 'PROJ-MK-ULTRA - host only' to launch"; fi
    run="$(tui_running)"
    if [ -n "${run}" ]; then
        for n in ${run}; do echo "Child    ${n}: $(mk_instance_status "${n}")"; done
    else echo "Child    not running"; fi
    [ -n "${LIM_POOL_CPUS}" ] && echo "Pool     CPUs ${LIM_POOL_CPUS}, ${LIM_POOL_MEMORY} (reserved this boot)"
    echo "Saved    CPUs ${CHILD_CPUS:-?}, ${CHILD_MEMORY:-?}, devices: ${CHILD_DEVICES:-none}"
    if [ "${LIM_MEM_MAX_MIB:-0}" -gt 0 ] 2>/dev/null; then echo "Limit    up to $(_tui_gib "${LIM_MEM_MAX_MIB}") of memory this boot"
    else echo "Limit    memory limit of this boot unknown (no movablecore= reservation)"; fi
}

# ------------------------------------------------------------- choices ---
# Fill TUI_ITEMS with "tag text on|off" triples for ui_checklist.
tui_cpu_items() { # selected-list
    local sel hostrec c line type node core txt
    sel=" $(mk_list_expand "$1" 2>/dev/null) "; hostrec=" $(mk_list_expand "${REC_HOST_CPUS:-}" 2>/dev/null) "
    TUI_ITEMS=()
    for c in $(mk_list_expand "${LIM_CPUS}" 2>/dev/null); do
        line=$(awk -v c="${c}" '$1==c{print; exit}' "${MK_STATE}/cpu-map" 2>/dev/null)
        type=""; node=""; core=""
        [ -n "${line}" ] && read -r _ _ type node core _ <<< "${line}"
        case "${type}" in P) txt="P-core" ;; E) txt="E-core" ;; *) txt="core" ;; esac
        txt="CPU ${c}  ${txt} ${core:-${c}}, node ${node:-0}"
        case "${hostrec}" in *" ${c} "*) txt+="  (scan: better left to the host)" ;; esac
        case "${sel}" in *" ${c} "*) TUI_ITEMS+=("${c}" "${txt}" on) ;; *) TUI_ITEMS+=("${c}" "${txt}" off) ;; esac
    done
}

# PCI functions the child can be given. Anything carrying the host's root
# disk is never offered (the launch would refuse it anyway).
tui_device_items() { # selected "pci pci ..."
    local sel=" $1 " kind lines bdf drv grp holds name txt
    TUI_ITEMS=()
    for kind in GPU USB Network Storage; do
        case "${kind}" in
            GPU) lines="${DET_GPUS:-}" ;; USB) lines="${DET_USB_CONTROLLERS:-}" ;;
            Network) lines="${DET_NICS:-}" ;; Storage) lines="${DET_STORAGE_CONTROLLERS:-}" ;;
        esac
        while IFS='|' read -r bdf drv grp holds name; do
            mk_is_pci "${bdf}" || continue
            [[ "${holds}" == *host-root-disk* ]] && continue
            txt="${kind}: ${name:-unknown} [${drv:-none}]"
            [ "${grp}" = none ] && txt+=" (no IOMMU)"
            [ -n "${holds}" ] && txt+=" - host loses its ${holds//,/, }"
            case "${sel}" in *" ${bdf} "*) TUI_ITEMS+=("${bdf}" "${txt}" on) ;; *) TUI_ITEMS+=("${bdf}" "${txt}" off) ;; esac
        done <<< "${lines}"
    done
}

# The saved CHILD_DEVICES as PCI addresses (names and /dev paths resolved
# when possible; whatever does not resolve is left out of the preselection).
tui_saved_devices() {
    local d out=""
    [ -n "${CHILD_DEVICES:-}" ] || return 0
    out="$( (mk_devices_resolve "${CHILD_DEVICES}") 2>/dev/null )" && { echo "${out}"; return 0; }
    out=""
    for d in ${CHILD_DEVICES}; do
        case "${d}" in [0-9a-fA-F]*:*) mk_is_pci "$(mk_pci_full "${d}")" && out+="$(mk_pci_full "${d}" | tr 'A-F' 'a-f') " ;; esac
    done
    echo "${out% }"
}

# 0 when SIZE is a usable child memory size this boot; otherwise the reason on stdout
tui_mem_check() { # SIZE
    local m
    [[ "$1" =~ ^[0-9]+([KkMmGgTt]([Ii]?[Bb])?)?$ ]] || { echo "'$1' is not a size. Use e.g. 8G or 6144M."; return 1; }
    m=$(mk_size_mib "$1" 2>/dev/null); m="${m:-0}"
    [ "${m}" -ge 512 ] || { echo "$1 is too small for a child (at least 512M)."; return 1; }
    if [ "${LIM_MEM_MAX_MIB:-0}" -gt 0 ] 2>/dev/null && [ "${m}" -gt "${LIM_MEM_MAX_MIB}" ]; then
        echo "$1 is more than this boot can give a child (at most $(_tui_gib "${LIM_MEM_MAX_MIB}")). A larger child needs a larger reservation at boot: sudo mkultra config set MOVABLECORE <size>, then sudo mkultra boot-entries refresh and reboot."
        return 1
    fi
    return 0
}

# A preset is also a boot menu entry: once the entries are installed, bring
# the menu in line after a preset was saved or deleted (the command line's
# 'preset save' / 'preset delete' do the same). Prints one line for the message.
tui_boot_refresh() {
    if [ ! -f "${MK_BOOT_ENV:-/nonexistent}" ]; then
        echo "The boot menu is not installed yet: sudo mkultra boot-entries refresh adds one entry per preset."
    elif ! mk_conf_is_system; then
        echo "The boot menu was NOT changed: this menu runs with --conf ${MK_CONF}, and the boot entries belong to ${MK_ETC}/mkultra.conf. To publish: sudo mkultra boot-entries refresh"
    elif "$(_tui_bin)" boot-entries refresh >/dev/null 2>&1; then
        echo "The boot menu was updated."
    else
        echo "The boot menu could NOT be updated - run: sudo mkultra boot-entries refresh"
    fi
}

_tui_devargs() { # devices -> launch arguments, one per line
    if [ -n "$1" ]; then printf '%s\n' --devices "$1"; else echo --no-devices; fi
}

# ------------------------------------------------------------- actions ---
tui_run() { # title mkultra-args...
    local title="$1" rc; shift
    ui_run "${title}" "$(_tui_bin)" "$@"; rc=$?
    echo
    if [ "${rc}" = 0 ]; then mk_ok "${title}: done"; else mk_err "${title}: failed (exit ${rc}) - the messages above say why"; fi
    ui_pause "[Enter] back to the menu"
    return "${rc}"
}

tui_status() {
    local f; f=$(mktemp)
    "$(_tui_bin)" status 2>&1 | _tui_strip > "${f}"
    ui_text "Status" "${f}"
    rm -f "${f}"
}

tui_console() {
    [ "${MK_UI}" != plain ] && clear 2>/dev/null
    "$(_tui_bin)" console || ui_pause "[Enter] back to the menu"
}

_tui_saved_profile() { # the saved settings a launch uses, as one line
    echo "${CHILD_CPUS:-}|${CHILD_MEMORY:-}|${CHILD_DEVICES:-}|${CHILD_DISK:-}|${CHILD_ROOT_MODE:-}"
}

tui_launch_saved() {
    local shown now
    shown="$(_tui_saved_profile)"
    ui_yesno "Launch" "Launch the child with the saved settings?\n\nCPUs ${CHILD_CPUS:-?}\nMemory ${CHILD_MEMORY:-?}\nDevices ${CHILD_DEVICES:-none}${CHILD_DISK:+ + its disk ${CHILD_DISK}}" y || return 0
    # the launch reads the file again: launch only what was confirmed
    now="$( mk_load_config >/dev/null 2>&1; _tui_saved_profile )"
    if [ "${now}" != "${shown}" ]; then
        ui_msg "Launch" "The saved settings changed while this question was open. Nothing was launched; look at them again."
        return 0
    fi
    tui_run "Launch" launch
}

# Pick CPUs, memory and devices, then launch, save as a preset or save as
# the default. Returns to the main menu on Cancel at any step.
tui_custom() {
    local cpus mem devs sel why err act devlist=() summary
    cpus="${TUI_CPUS:-${CHILD_CPUS:-${REC_CHILD_CPUS:-}}}"
    mem="${TUI_MEM:-${CHILD_MEMORY:-${REC_CHILD_MEMORY:-}}}"
    devs="${TUI_DEVS-$(tui_saved_devices)}"

    tui_cpu_items "${cpus}"
    [ "${#TUI_ITEMS[@]}" -gt 0 ] || { ui_msg "CPUs" "The scan lists no CPUs a child could use. Run: sudo mkultra detect"; return 0; }
    while :; do
        sel=$(ui_checklist "Child CPUs" "CPUs for the child. CPU 0 always stays with the host.${LIM_POOL_CPUS:+\nReserved this boot: ${LIM_POOL_CPUS} (other CPUs are added to the pool at launch).}" "${TUI_ITEMS[@]}") || return 0
        [ -n "${sel}" ] && break
        ui_msg "Child CPUs" "Pick at least one CPU."
    done
    cpus=$(mk_list_compress "${sel}")

    local lim="unknown (no movablecore= reservation at boot; large sizes may not be found)"
    [ "${LIM_MEM_MAX_MIB:-0}" -gt 0 ] 2>/dev/null && lim="$(_tui_gib "${LIM_MEM_MAX_MIB}")"
    while :; do
        mem=$(ui_input "Child memory" "Memory for the child, e.g. 8G or 6144M.\n\nLargest this boot: ${lim}" "${mem}") || return 0
        mem="${mem// /}"
        why=$(tui_mem_check "${mem}") && break
        ui_msg "Child memory" "${why}"
    done

    tui_device_items "${devs}"
    if [ "${#TUI_ITEMS[@]}" -gt 0 ]; then
        while :; do
            sel=$(ui_checklist "Child devices" "PCI devices that leave the host while the child runs.${CHILD_DISK:+ The disk the child boots from (${CHILD_DISK}) always goes with it.}" "${TUI_ITEMS[@]}") || return 0
            if why=$(mk_devices_lockout "${sel}"); then
                ui_msg "Child devices" "Not allowed: ${why}.\n\nKeep the network adapter, or the keyboard and display, on the host."
                tui_device_items "${sel}"; continue
            fi
            break
        done
        devs="${sel}"
    else devs=""; fi

    if _tui_have mk_launch_validate; then
        err=$(mk_launch_validate "${cpus}" "${mem}" 2>&1 >/dev/null | _tui_strip) || { ui_msg "Cannot use this choice" "${err}"; return 0; }
    fi
    mapfile -t devlist < <(_tui_devargs "${devs}")
    summary="CPUs     ${cpus}\nMemory   ${mem}\nDevices  ${devs:-none}${CHILD_DISK:+ + the child disk}"
    local acts=(launch "Launch now" console "Launch now and attach to its console")
    _tui_have mk_preset_save && acts+=(preset "Save as a preset (also gets its own boot menu entry)")
    acts+=(saved "Make this the saved setting (launch default and boot entry)" back "Back to the menu")
    while :; do
        act=$(ui_menu "Custom child" "${summary}" "${acts[@]}") || return 0
        case "${act}" in
            launch)  tui_run "Launch (custom)" launch --cpus "${cpus}" --memory "${mem}" "${devlist[@]}"; return 0 ;;
            console) tui_run "Launch (custom)" launch --cpus "${cpus}" --memory "${mem}" "${devlist[@]}" --console; return 0 ;;
            preset)  tui_preset_save "${cpus}" "${mem}" "${devs}" ;;
            saved)   tui_save_default "${cpus}" "${mem}" "${devs}" ;;
            *)       return 0 ;;
        esac
    done
}

tui_preset_save() { # cpus mem devs
    local name desc
    while :; do
        name=$(ui_input "Preset name" "A short name: letters, digits, _ and - (it also names the boot entry)." "") || return 0
        mk_name_ok "${name}" && break
        ui_msg "Preset name" "'${name}' is not a valid name."
    done
    if mk_preset_names 2>/dev/null | grep -qx -- "${name}"; then
        ui_yesno "Preset ${name}" "A preset named ${name} exists. Replace it?" n || return 0
    fi
    desc=$(ui_input "Preset description" "Optional: one line shown in the menus." "") || desc=""
    if [ "${MK_DRY_RUN:-0}" = 1 ]; then ui_msg "Preset ${name}" "--dry-run: nothing was saved."; return 0; fi
    if (mk_preset_save "${name}" "$1" "$2" "$3" "" "${desc}") >/dev/null 2>"${MK_RUN:-/tmp}/tui.err"; then
        ui_msg "Preset ${name}" "Saved.\n\nLaunch it from this menu, or with: sudo mkultra launch --preset ${name}\n$(tui_boot_refresh)"
    else
        ui_msg "Preset ${name}" "Could not save it:\n\n$(_tui_strip < "${MK_RUN:-/tmp}/tui.err")"
    fi
    rm -f "${MK_RUN:-/tmp}/tui.err"
}

# Write CPUs, memory and devices as one replacement of the config file, so
# a launch or boot never reads half of a change. A legacy
# PASSTHROUGH_PCI_DEVICES line is emptied with them: otherwise an empty
# CHILD_DEVICES would bring the old list back (mk_legacy_config_map).
tui_config_commit() { # cpus mem devs
    local tmp k ok=1
    tmp="$(mktemp "${MK_CONF}.tui.XXXXXX")" || return 1
    cp -p "${MK_CONF}" "${tmp}" || { rm -f "${tmp}"; return 1; }
    (
        mk_config_set CHILD_CPUS "$1" "${tmp}" && mk_config_set CHILD_MEMORY "$2" "${tmp}" && mk_config_set CHILD_DEVICES "$3" "${tmp}" || exit 1
        if grep -q '^PASSTHROUGH_PCI_DEVICES=' "${tmp}"; then mk_config_set PASSTHROUGH_PCI_DEVICES "" "${tmp}" || exit 1; fi
    ) >/dev/null 2>&1 || ok=0
    if [ "${ok}" = 1 ]; then
        for k in "CHILD_CPUS=$1" "CHILD_MEMORY=$2" "CHILD_DEVICES=$3"; do
            [ "$(mk_config_get "${k%%=*}" "${tmp}")" = "${k#*=}" ] || ok=0
        done
    fi
    [ "${ok}" = 1 ] && bash -n "${tmp}" 2>/dev/null && mv -f "${tmp}" "${MK_CONF}" && return 0
    rm -f "${tmp}"
    return 1
}

tui_save_default() { # cpus mem devs
    ui_yesno "Saved settings" "Make these the saved settings?\n\nCHILD_CPUS=$1\nCHILD_MEMORY=$2\nCHILD_DEVICES=${3:-(none)}\n\nThey are used by 'mkultra launch' and the 'isolated agent' boot entry." n || return 0
    if [ "${MK_DRY_RUN:-0}" = 1 ]; then ui_msg "Saved settings" "--dry-run: nothing was saved."; return 0; fi
    if tui_config_commit "$1" "$2" "$3"; then ui_msg "Saved settings" "Saved to ${MK_CONF}."
    else ui_msg "Saved settings" "Could not write ${MK_CONF}; nothing was changed."; fi
}

tui_presets() {
    local names n items=() pick act
    _tui_have mk_preset_names || return 0
    names="$(mk_preset_names 2>/dev/null)"
    [ -n "${names}" ] || { ui_msg "Presets" "No presets yet. Make one with 'Launch with custom CPUs, memory and devices'."; return 0; }
    for n in ${names}; do
        PRESET_CPUS=""; PRESET_MEMORY=""; PRESET_DEVICES=""; PRESET_DEVICES_SET=0; PRESET_DESCRIPTION=""
        mk_preset_load "${n}" >/dev/null 2>&1 || continue
        items+=("${n}" "CPUs ${PRESET_CPUS:-saved}, ${PRESET_MEMORY:-saved}$( [ "${PRESET_DEVICES_SET:-0}" = 1 ] && echo ", devices: ${PRESET_DEVICES:-none}")${PRESET_DESCRIPTION:+ - ${PRESET_DESCRIPTION}}")
    done
    [ "${#items[@]}" -gt 0 ] || { ui_msg "Presets" "No readable presets."; return 0; }
    pick=$(ui_menu "Presets" "Pick a preset." "${items[@]}") || return 0
    act=$(ui_menu "Preset ${pick}" "What to do with ${pick}?" \
        launch  "Launch it" \
        console "Launch it and attach to its console" \
        delete  "Delete it" \
        back    "Back") || return 0
    case "${act}" in
        launch)  tui_run "Launch preset ${pick}" launch --preset "${pick}" ;;
        console) tui_run "Launch preset ${pick}" launch --preset "${pick}" --console ;;
        delete)  [ "${MK_DRY_RUN:-0}" = 1 ] && { ui_msg "Presets" "--dry-run: nothing was deleted."; return 0; }
                 ui_yesno "Delete ${pick}" "Delete preset ${pick} and its boot menu entry?" n \
                     && { if mk_preset_delete "${pick}" >/dev/null 2>&1; then ui_msg "Presets" "${pick} deleted.\n$(tui_boot_refresh)"
                          else ui_msg "Presets" "Could not delete ${pick}."; fi; } ;;
    esac
    return 0
}

# Stop exactly the instances that were shown; one that appeared since is
# left alone (it was never confirmed).
tui_stop() { # "name name ..."
    local n rc=0
    ui_yesno "Stop" "Stop ${1}? The pool stays reserved." y || return 0
    for n in $1; do
        mk_name_ok "${n}" || continue
        ui_run "Stop ${n}" "$(_tui_bin)" stop "${n}" || rc=1
    done
    echo
    if [ "${rc}" = 0 ]; then mk_ok "Stop: done"; else mk_err "Stop: failed - the messages above say why"; fi
    ui_pause "[Enter] back to the menu"
}

# ----------------------------------------------------------------- main ---
cmd_tui() {
    mk_require_root
    [ -f "${MK_CONF}" ] || mk_die "not installed yet (${MK_CONF} missing) - run: sudo ./install"
    mk_load_config
    UI_BACKTITLE="PROJ-MK-ULTRA ${MK_VERSION} - mkultra tui"
    UI_LOG="${MK_LOG_DIR}/tui.log"
    case "${1:-}" in --plain) MK_UI=plain ;; "") ;; *) mk_die "usage: mkultra tui [--plain]" ;; esac
    ui_init
    _ui_tty || mk_die "mkultra tui needs a terminal (the command line does the same: mkultra help)"
    mkdir -p "${MK_LOG_DIR}" "${MK_RUN}"
    tui_presets_load
    tui_scan_refresh
    local choice items run
    while :; do
        mk_load_config; mk_detect_load; tui_limits
        run="$(tui_running)"
        items=(status "Status report")
        if [ -z "${run}" ]; then
            items+=(launch "Launch with the saved settings (CPUs ${CHILD_CPUS:-?}, ${CHILD_MEMORY:-?})"
                    custom "Launch with custom CPUs, memory and devices")
            _tui_have mk_preset_names && [ -n "$(mk_preset_names 2>/dev/null)" ] && items+=(presets "Presets: launch or delete")
        else
            items+=(console "Attach to the child console (Ctrl+] then . to leave)"
                    stop    "Stop the child (the pool stays reserved for a quick relaunch)")
        fi
        { [ -n "${run}" ] || [ -n "${LIM_POOL_CPUS}" ]; } && items+=(release "Stop everything and give CPUs, memory and devices back to the host")
        [ -z "${run}" ] && items+=(smoke "Run the smoke test (tiny child, no devices)")
        items+=(doctor "Check the whole setup (doctor)" quit "Quit")
        choice=$(ui_menu "mkultra" "$(tui_summary)" "${items[@]}") || break
        case "${choice}" in
            status)  tui_status ;;
            launch)  tui_launch_saved ;;
            custom)  tui_custom ;;
            presets) tui_presets ;;
            console) tui_console ;;
            stop)    tui_stop "${run}" ;;
            release) ui_yesno "Stop and release" "Stop ${run:-the child} and give its CPUs, memory and devices back to the host?" y && tui_run "Stop and release" stop --all --release ;;
            smoke)   tui_run "Smoke test" smoke-test ;;
            doctor)  tui_run "Doctor" doctor ;;
            quit|*)  break ;;
        esac
    done
    [ "${MK_UI}" != plain ] && clear 2>/dev/null
    return 0
}

# ------------------------------------------------- the menu at boot time ---
# Boot entry "PROJ-MK-ULTRA - choose at boot" (mkultra.autolaunch=pick):
# before the desktop starts, mkultra-launch.service runs 'mkultra boot-pick'
# on the console (tty1). It only CHOOSES. The answer is written as kernel
# command line words - "mkultra.preset=NAME", "mkultra.cpus=LIST
# mkultra.memory=SIZE [mkultra.devices=none]", "" for the saved settings, or
# "host" - and autolaunch checks them exactly like parameters typed at the
# boot menu (lib/presets.sh: mk_cmdline_resources). So this menu, like the
# boot loader, can narrow the device handover but never add a device.
# Nobody at the keyboard: after BOOT_PICK_TIMEOUT seconds BOOT_PICK_DEFAULT
# is used (saved | host | preset:NAME).

# the default choice as command line words ("" = the saved settings)
tui_pick_default() {
    case "${BOOT_PICK_DEFAULT:-saved}" in
        host) echo host ;;
        preset:*) mk_preset_name_ok "${BOOT_PICK_DEFAULT#preset:}" && echo "mkultra.preset=${BOOT_PICK_DEFAULT#preset:}" ;;
        *) echo "" ;;
    esac
    return 0
}
_tui_pick_label() { # words -> what they mean, for the screen
    case "$1" in
        "") echo "the saved settings (CPUs ${CHILD_CPUS:-?}, ${CHILD_MEMORY:-?})" ;;
        host) echo "host only (no child this boot)" ;;
        mkultra.preset=*) echo "preset ${1#mkultra.preset=}" ;;
        *) echo "$1" ;;
    esac
}

# Countdown on the terminal. 0 = someone pressed a key (show the menu);
# 1 = time ran out, or there is nobody to answer (use the default).
tui_pick_wait() { # seconds default-text
    local t="$1" k i rc
    [ "${t}" -gt 0 ] 2>/dev/null || return 0     # 0 = no countdown, straight to the menu
    if [ -n "${UI_FD:-}" ]; then                 # tests: an answer line "choose" = a key
        read -r -u "${UI_FD}" k || return 1
        [ "${k}" = choose ]; return
    fi
    for (( i=t; i>0; i-- )); do
        printf '\r  PROJ-MK-ULTRA: starting %s in %2ds - press any key to choose   ' "$2" "${i}" >&2
        read -r -s -n 1 -t 1 k </dev/tty 2>/dev/null; rc=$?
        [ "${rc}" = 0 ] && { echo >&2; return 0; }
        # anything but a time-out (no terminal, end of input): nobody to wait for
        [ "${rc}" -gt 128 ] || { echo >&2; return 1; }
    done
    echo >&2
    return 1
}

# CPUs and memory for this boot (devices: as saved, or none)
tui_pick_custom() {
    local sel cpus mem why words
    tui_cpu_items "${CHILD_CPUS:-${REC_CHILD_CPUS:-}}"
    [ "${#TUI_ITEMS[@]}" -gt 0 ] || { ui_msg "CPUs" "The scan lists no CPUs a child could use."; return 1; }
    while :; do
        sel=$(ui_checklist "Child CPUs" "CPUs for the child this boot. CPU 0 always stays with the host." "${TUI_ITEMS[@]}") || return 1
        [ -n "${sel}" ] && break
        ui_msg "Child CPUs" "Pick at least one CPU."
    done
    cpus=$(mk_list_compress "${sel}")
    local lim="unknown (no movablecore= reservation)"
    [ "${LIM_MEM_MAX_MIB:-0}" -gt 0 ] 2>/dev/null && lim="$(_tui_gib "${LIM_MEM_MAX_MIB}")"
    mem="${CHILD_MEMORY:-${REC_CHILD_MEMORY:-}}"
    while :; do
        mem=$(ui_input "Child memory" "Memory for the child this boot, e.g. 8G.\n\nLargest this boot: ${lim}" "${mem}") || return 1
        mem="${mem// /}"
        why=$(tui_mem_check "${mem}") && break
        ui_msg "Child memory" "${why}"
    done
    if _tui_have mk_launch_validate; then
        why=$(mk_launch_validate "${cpus}" "${mem}" 2>&1 >/dev/null | _tui_strip) || { ui_msg "Cannot use this choice" "${why}"; return 1; }
    fi
    words="mkultra.cpus=${cpus} mkultra.memory=${mem}"
    if [ -n "${CHILD_DEVICES:-}" ] && ! ui_yesno "Devices" "Hand over the saved devices too?\n\n${CHILD_DEVICES}" y; then
        words+=" mkultra.devices=none"
    fi
    echo "${words}"
}

cmd_boot_pick() { # --out FILE
    mk_require_root
    local out="" def t
    while [ $# -gt 0 ]; do
        case "$1" in --out) out="${2:-}"; shift ;; *) mk_die "usage: mkultra boot-pick --out FILE (run by mkultra autolaunch)" ;; esac
        shift
    done
    [ -n "${out}" ] || mk_die "usage: mkultra boot-pick --out FILE"
    mk_load_config; mk_detect_load
    UI_BACKTITLE="PROJ-MK-ULTRA ${MK_VERSION} - choose at boot"
    UI_LOG="${MK_LOG_DIR}/boot-pick.log"
    mkdir -p "${MK_LOG_DIR}" "${MK_RUN}"
    ui_init
    tui_limits
    def="$(tui_pick_default)"
    # the default goes in first: whatever happens below, autolaunch has an answer
    _tui_pick_write "${out}" "${def}" || return 1
    t="${BOOT_PICK_TIMEOUT:-15}"; [[ "${t}" =~ ^[0-9]+$ ]] || t=15; [ "${t}" -gt 60 ] && t=60
    _ui_tty || return 0
    # The desktop waits for this menu: whoever walks away from it half-way
    # still gets a boot. After the countdown plus two minutes the whole
    # process group (this shell and the dialog program) is ended; the answer
    # written last (the default, or the choice) stands.
    local wd="" rc=0
    if [ -z "${UI_FD:-}" ]; then
        ( sleep $(( t + ${MK_PICK_LIMIT:-120} )); kill -TERM -- "-$$" ) >/dev/null 2>&1 &   # MK_PICK_LIMIT: tests only
        wd=$!
    fi
    _tui_boot_pick_menu "${out}" "${t}" "${def}" || rc=$?
    [ -n "${wd}" ] && kill "${wd}" $(pgrep -P "${wd}" 2>/dev/null) 2>/dev/null
    return "${rc}"
}
_tui_boot_pick_menu() { # out seconds default-words
    local out="$1" t="$2" def="$3" choice words items=() n
    tui_pick_wait "${t}" "$(_tui_pick_label "${def}")" || return 0
    items=(saved "Saved settings: CPUs ${CHILD_CPUS:-?}, ${CHILD_MEMORY:-?}, devices: ${CHILD_DEVICES:-none}")
    [ -n "${CHILD_DEVICES:-}" ] && items+=(nodev "Saved CPUs and memory, without devices")
    for n in $(mk_preset_names 2>/dev/null); do
        PRESET_DEVICES_SET=0
        mk_preset_load "${n}" >/dev/null 2>&1 || continue
        items+=("preset:${n}" "Preset ${n}: CPUs ${PRESET_CPUS}, ${PRESET_MEMORY}$( [ "${PRESET_DEVICES_SET}" = 1 ] && echo ", devices: ${PRESET_DEVICES:-none}")${PRESET_DESCRIPTION:+ - ${PRESET_DESCRIPTION}}")
    done
    items+=(custom "Other CPUs and memory for this boot" host "Host only - no child this boot")
    while :; do
        choice=$(ui_menu "Choose at boot" "$(tui_summary)\n\nWhat should start before the desktop?" "${items[@]}") || return 0
        case "${choice}" in
            saved)    words="" ;;
            nodev)    words="mkultra.devices=none" ;;
            preset:*) words="mkultra.preset=${choice#preset:}" ;;
            host)     words="host" ;;
            custom)   words="$(tui_pick_custom)" || continue ;;
            *)        continue ;;
        esac
        break
    done
    _tui_pick_write "${out}" "${words}"
}
_tui_pick_write() { # file words
    local tmp
    tmp="$(mktemp "$1.XXXXXX")" || { mk_err "cannot write $1"; return 1; }
    printf '%s\n' "$2" > "${tmp}" && mv -f "${tmp}" "$1" || { rm -f "${tmp}"; return 1; }
}
