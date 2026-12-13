#!/usr/bin/env bash
# lib/presets.sh - named child resource presets + boot-time resource choice
#
# A preset is one file, /etc/mkultra/presets.d/NAME.conf:
#
#   DESCRIPTION="GPU work"
#   CHILD_CPUS="4-11"
#   CHILD_MEMORY="24G"
#   CHILD_DEVICES="0000:01:00.0 0000:01:00.1"   (optional; omitted = saved setting)
#   MOVABLECORE="32G"                           (optional; boot entry only)
#
# Preset files are read as data (KEY="value" lines, fixed keys, plain
# characters only), never sourced: they end up in boot entries and in the
# root-run autolaunch.
#
# `mkultra boot-entries refresh` writes one boot entry per preset; picking it
# boots with mkultra.autolaunch=agent mkultra.preset=NAME and
# mkultra-launch.service starts the child with that preset's resources.
#
# Kernel command line parameters understood by `mkultra autolaunch` (each one
# wins over the preset, which wins over mkultra.conf):
#   mkultra.preset=NAME[@STAMP]  (boot entries add @STAMP, a checksum of the
#                             preset file when the menu was written: a preset
#                             changed or deleted since then is not used)
#   mkultra.cpus=LIST         e.g. 4-7,12
#   mkultra.memory=SIZE       e.g. 8G, 4096M
#   mkultra.devices=LIST      comma-separated PCI addresses / /dev/disk/by-id
#                             paths, or "none". Only devices already saved by
#                             root (CHILD_DEVICES, the child disk, or a preset)
#                             are accepted: the boot menu cannot hand over
#                             anything new.
# They can also be typed by hand at the boot menu (GRUB: 'e' on the
# "isolated agent" entry), for one boot.

[ -n "${MK_PRESETS_LOADED:-}" ] && return 0
MK_PRESETS_LOADED=1

MK_PRESET_DIR="${MK_PRESET_DIR:-${MK_ETC}/presets.d}"

# ------------------------------------------------------------ validation ---
# characters that are inert in a sourced sh file, a GRUB menuentry and a
# BLS entry (same set mk_boot_env_write allows)
mk_plain_ok() { [[ "$1" =~ ^[A-Za-z0-9\ _=,.:/@%+~-]*$ ]]; }

mk_preset_name_ok() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$ ]]; }

# CPU list for the child: syntax, ranges ascending and within the machine
# (checked before anything is expanded), never CPU 0 (the host boots on
# it), and only CPUs this machine has
mk_cpus_valid() {
    local list="$1" c known max part a b parts
    [[ "${list}" =~ ^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$ ]] || { echo "'${list}' is not a CPU list (use e.g. 4-7,12)"; return 1; }
    known=" $(mk_cpus_known) "
    if [ -n "${known// /}" ]; then max="$(echo ${known} | tr ' ' '\n' | tail -1)"; else max=8191; fi
    IFS=',' read -r -a parts <<< "${list}"
    for part in "${parts[@]}"; do
        a="${part%-*}"; b="${part#*-}"
        # 10# : no octal surprises from leading zeros; length cap: no overflow
        [ "${#a}" -le 5 ] && [ "${#b}" -le 5 ] || { echo "CPU ${part} is beyond this machine's CPUs (0-${max})"; return 1; }
        [ $((10#${a})) -le $((10#${b})) ] || { echo "CPU range ${part} runs backwards"; return 1; }
        [ $((10#${b})) -le "${max}" ] || { echo "CPU ${part} is beyond this machine's CPUs (0-${max})"; return 1; }
    done
    list="$(mk_list_expand "${list}")" || { echo "'$1' is not a CPU list"; return 1; }
    [ -n "${list}" ] || { echo "empty CPU list"; return 1; }
    for c in ${list}; do
        [ "$((10#${c}))" = 0 ] && { echo "CPU 0 always stays with the host"; return 1; }
        if [ -n "${known// /}" ]; then
            case "${known}" in *" $((10#${c})) "*) ;; *) echo "CPU ${c} does not exist on this machine (CPUs: $(mk_list_compress "${known}"))"; return 1 ;; esac
        fi
    done
    return 0
}

mk_memory_valid() {
    local m="$1"
    [[ "${m^^}" =~ ^[0-9]+([KMGT](I?B)?)?$ ]] || { echo "'${m}' is not a memory size (use e.g. 8G or 4096M)"; return 1; }
    local b; b="$(mk_size_bytes "${m}" 2>/dev/null)" || { echo "memory '${m}' is too large"; return 1; }
    [ "${b:-0}" -ge 536870912 ] || { echo "memory '${m}' is below the 512M minimum"; return 1; }
    return 0
}

# space-separated PCI addresses (short form allowed) or /dev/disk/... paths,
# as in CHILD_DEVICES; empty = no devices. mk_devices_resolve does the rest
# at launch time.
mk_device_list_valid() {
    local d -
    set -f      # a '*' in a list must be refused, not expanded to real paths
    for d in $1; do
        [[ "${d}" =~ ^([0-9a-fA-F]{4}:)?[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-7]$ ]] && continue
        [[ "${d}" =~ ^/dev/[A-Za-z0-9_.:@+-][A-Za-z0-9_.:@+/-]*$ ]] && [[ "${d}" != *..* ]] && continue
        echo "'${d}' is not a PCI address (e.g. 0000:01:00.0) or a /dev/disk/by-id path"; return 1
    done
    return 0
}

# ---------------------------------------------------------------- files ---
mk_preset_file() { echo "${MK_PRESET_DIR}/$1.conf"; }

# checksum of a preset file: boot entries carry it so that autolaunch only
# uses the preset version the entry (and its movablecore=) was written for
mk_preset_stamp() { local f; f="${2:-$(mk_preset_file "$1")}"; [ -f "${f}" ] && cksum < "${f}" | cut -d' ' -f1; }
# Copy a preset (checked: root's, not group/world-writable) to a private
# temporary file and print its path; load and stamp THAT copy, then remove it.
mk_preset_snapshot() { # NAME
    local f s
    mk_preset_name_ok "$1" || return 1
    f="$(mk_preset_file "$1")"
    [ -f "${f}" ] && mk_conf_trusted "${f}" || return 1
    s="$(mktemp)" || return 1
    cat "${f}" > "${s}" 2>/dev/null || { rm -f "${s}"; return 1; }
    echo "${s}"
}

# every device root has saved for the child: CHILD_DEVICES, the child disk
# and the device lists of all presets (normalised, one per line)
_dev_norm() { case "$1" in /dev/*) echo "$1" ;; *) mk_pci_full "$1" | tr 'A-F' 'a-f' ;; esac; }
mk_devices_saved() {
    local d n
    for d in ${CHILD_DEVICES:-} ${CHILD_DISK:-}; do _dev_norm "${d}"; done
    for n in $(mk_preset_names); do
        ( mk_preset_load "${n}" >/dev/null 2>&1 && for d in ${PRESET_DEVICES}; do _dev_norm "${d}"; done )
    done
}

mk_preset_names() {
    local f n
    [ -d "${MK_PRESET_DIR}" ] || return 0
    for f in "${MK_PRESET_DIR}"/*.conf; do
        [ -f "${f}" ] || continue
        n="$(basename "${f}" .conf)"
        mk_preset_name_ok "${n}" && echo "${n}"
    done | LC_ALL=C sort
}

# mk_preset_load NAME -> PRESET_NAME PRESET_DESCRIPTION PRESET_CPUS
# PRESET_MEMORY PRESET_DEVICES PRESET_DEVICES_SET (1 when the preset names
# its own device list, even an empty one) PRESET_MOVABLECORE; on failure
# PRESET_ERROR says why
# reason kept in PRESET_ERROR for callers that report it elsewhere
_preset_fail() { PRESET_ERROR="$*"; mk_err "$*"; }

# mk_preset_load NAME [FILE] - FILE: a snapshot of the preset taken by the
# caller (mk_preset_snapshot), so that what is loaded and its stamp come from
# the same revision even when the preset is replaced meanwhile
mk_preset_load() {
    local name="$1" f="${2:-}" line k v why
    PRESET_NAME=""; PRESET_DESCRIPTION=""; PRESET_CPUS=""; PRESET_MEMORY=""
    PRESET_DEVICES=""; PRESET_DEVICES_SET=0; PRESET_MOVABLECORE=""; PRESET_ERROR=""
    mk_preset_name_ok "${name}" || { _preset_fail "invalid preset name '${name}' (letters, digits, _ and -, max 32)"; return 1; }
    [ -n "${f}" ] || f="$(mk_preset_file "${name}")"
    [ -f "${f}" ] || { _preset_fail "no preset '${name}' (${f})"; return 1; }
    mk_conf_trusted "${f}" || { _preset_fail "refusing ${f}: not owned by root or group/world-writable"; return 1; }
    while IFS= read -r line || [ -n "${line}" ]; do
        case "${line}" in ''|'#'*) continue ;; esac
        [[ "${line}" =~ ^([A-Z_]+)=\"(.*)\"$ ]] || { _preset_fail "${f}: unreadable line '${line}'"; return 1; }
        k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"
        mk_plain_ok "${v}" || { _preset_fail "${f}: ${k} contains characters that are not allowed"; return 1; }
        case "${k}" in
            DESCRIPTION)   PRESET_DESCRIPTION="${v}" ;;
            CHILD_CPUS)    PRESET_CPUS="${v}" ;;
            CHILD_MEMORY)  PRESET_MEMORY="${v}" ;;
            CHILD_DEVICES) PRESET_DEVICES="${v}"; PRESET_DEVICES_SET=1 ;;
            MOVABLECORE)   PRESET_MOVABLECORE="${v}" ;;
            *) _preset_fail "${f}: unknown key ${k}"; return 1 ;;
        esac
    done < "${f}"
    [ -n "${PRESET_CPUS}" ] && [ -n "${PRESET_MEMORY}" ] || { _preset_fail "${f}: CHILD_CPUS and CHILD_MEMORY are required"; return 1; }
    why="$(mk_cpus_valid "${PRESET_CPUS}")" || { _preset_fail "preset ${name}: ${why}"; return 1; }
    why="$(mk_memory_valid "${PRESET_MEMORY}")" || { _preset_fail "preset ${name}: ${why}"; return 1; }
    [ -z "${PRESET_MOVABLECORE}" ] || why="$(mk_memory_valid "${PRESET_MOVABLECORE}")" || { _preset_fail "preset ${name}: MOVABLECORE: ${why}"; return 1; }
    why="$(mk_device_list_valid "${PRESET_DEVICES}")" || { _preset_fail "preset ${name}: ${why}"; return 1; }
    PRESET_NAME="${name}"
    return 0
}

# mk_preset_save NAME CPUS MEMORY [DEVICES|-] [MOVABLECORE] [DESCRIPTION]
# DEVICES "-" (or not given) = the preset uses the saved device setting
mk_preset_save() {
    local name="$1" cpus="$2" mem="$3" devs="${4--}" mc="${5:-}" desc="${6:-}" why
    mk_preset_name_ok "${name}" || { mk_err "invalid preset name '${name}' (letters, digits, _ and -, max 32)"; return 1; }
    why="$(mk_cpus_valid "${cpus}")" || { mk_err "${why}"; return 1; }
    why="$(mk_memory_valid "${mem}")" || { mk_err "${why}"; return 1; }
    if [ "${devs}" != "-" ]; then why="$(mk_device_list_valid "${devs}")" || { mk_err "${why}"; return 1; }; fi
    [ -z "${mc}" ] || why="$(mk_memory_valid "${mc}")" || { mk_err "movablecore: ${why}"; return 1; }
    mk_plain_ok "${desc}" || { mk_err "description may only contain letters, digits, spaces and _=,.:/@%+~-"; return 1; }
    local zone="${mc:-${MOVABLECORE:-}}"
    if [ -n "${zone}" ] && [ "$(mk_size_bytes "${mem}")" -gt "$(mk_size_bytes "${zone}")" ]; then
        mk_warn "preset ${name}: ${mem} is more than the movable zone this boot entry reserves (${zone}) - the pool will not fit. Add --movablecore with at least ${mem} plus a few G."
    fi
    {
        echo "# mkultra preset '${name}' - written by 'mkultra preset save'"
        echo "DESCRIPTION=\"${desc}\""
        echo "CHILD_CPUS=\"${cpus}\""
        echo "CHILD_MEMORY=\"${mem}\""
        [ "${devs}" != "-" ] && echo "CHILD_DEVICES=\"$(echo ${devs})\""
        [ -n "${mc}" ] && echo "MOVABLECORE=\"${mc}\""
    } | _preset_write "$(mk_preset_file "${name}")" || return 1
    mk_ok "preset ${name} saved ($(mk_preset_file "${name}"))"
}

# Like mk_write_file, but not recorded in the install manifest: presets are
# configuration and stay with 'mkultra uninstall --keep-config'.
_preset_write() {
    local f="$1" tmp
    [ "${MK_DRY_RUN:-0}" = 1 ] && { echo "  [dry-run] write ${f}"; cat > /dev/null; return 0; }
    mkdir -p "$(dirname "${f}")" || { cat > /dev/null; mk_err "cannot create $(dirname "${f}")"; return 1; }
    tmp="$(mktemp "${f}.XXXXXX")" || { cat > /dev/null; mk_err "cannot write ${f}"; return 1; }
    cat > "${tmp}" && chmod 0644 "${tmp}" && mv -f "${tmp}" "${f}" || { rm -f "${tmp}"; mk_err "cannot write ${f}"; return 1; }
}

mk_preset_delete() {
    local name="$1" f
    mk_preset_name_ok "${name}" || { mk_err "invalid preset name '${name}'"; return 1; }
    f="$(mk_preset_file "${name}")"
    [ -f "${f}" ] || { mk_err "no preset '${name}'"; return 1; }
    mk_run rm -f "${f}" && mk_ok "preset ${name} deleted"
}

# one line per preset, for menus and `mkultra preset list`
mk_preset_summary() { # NAME (after mk_preset_load)
    local d="${PRESET_DEVICES_SET}"
    printf '%s: CPUs %s, %s, devices %s%s%s\n' "${PRESET_NAME}" "${PRESET_CPUS}" "${PRESET_MEMORY}" \
        "$( [ "${d}" = 1 ] && echo "${PRESET_DEVICES:-none}" || echo 'as saved')" \
        "${PRESET_MOVABLECORE:+, movablecore ${PRESET_MOVABLECORE}}" \
        "${PRESET_DESCRIPTION:+ - ${PRESET_DESCRIPTION}}"
}

# ------------------------------------------------- boot-time resources ---
# mk_cmdline_resources "CMDLINE"
# Reads mkultra.preset= / mkultra.cpus= / mkultra.memory= / mkultra.devices=
# and sets MK_SEL_CPUS, MK_SEL_MEMORY, MK_SEL_DEVICES (+ MK_SEL_DEVICES_SET=1
# when the devices were chosen) and MK_SEL_SOURCE (what was used, for the
# status line). Values that are not valid are left out, each with a line
# in MK_SEL_PROBLEMS; the preset's value (when one was chosen) or else the
# saved configuration fills the gap.
mk_cmdline_resources() {
    local cl="$1" p k v why preset="" stamp="" cpus="" mem="" devs="" devs_set=0 d saved words=()
    MK_SEL_CPUS=""; MK_SEL_MEMORY=""; MK_SEL_DEVICES=""; MK_SEL_DEVICES_SET=0; MK_SEL_SOURCE=""; MK_SEL_PROBLEMS=""
    # the command line can be typed by hand at the boot menu: split it into
    # words without pathname expansion (read -a never globs, so a word such
    # as mkultra.devices=/dev/* stays text and is refused below), and
    # without control characters (the reasons end up on the console)
    read -r -a words <<< "${cl//[[:cntrl:]]/ }"
    for p in "${words[@]}"; do
        case "${p}" in mkultra.preset=*|mkultra.cpus=*|mkultra.memory=*|mkultra.devices=*) ;; *) continue ;; esac
        k="${p%%=*}"; v="${p#*=}"
        case "${k}" in
            mkultra.preset)  preset="${v}" ;;
            mkultra.cpus)    cpus="${v}" ;;
            mkultra.memory)  mem="${v}" ;;
            mkultra.devices) devs="${v}"; devs_set=1 ;;
        esac
    done
    case "${preset}" in *@*) stamp="${preset##*@}"; preset="${preset%@*}" ;; esac
    local snap=""
    [ -n "${preset}" ] && snap="$(mk_preset_snapshot "${preset}")"
    if [ -n "${preset}" ]; then
        # the stamp and the values come from ONE copy of the preset (snap)
        if [ -n "${stamp}" ] && [ -z "${snap}" ] && mk_preset_name_ok "${preset}" && [ ! -f "$(mk_preset_file "${preset}")" ]; then
            PRESET_ERROR="the preset was deleted after the boot menu was written - run: sudo mkultra boot-entries refresh"
            MK_SEL_PROBLEMS+="mkultra.preset=${preset} ignored: ${PRESET_ERROR}"$'\n'
        elif [ -n "${stamp}" ] && [ -n "${snap}" ] && [ "$(mk_preset_stamp "${preset}" "${snap}")" != "${stamp}" ]; then
            PRESET_ERROR="the preset was changed after the boot menu was written - run: sudo mkultra boot-entries refresh"
            MK_SEL_PROBLEMS+="mkultra.preset=${preset} ignored: ${PRESET_ERROR}"$'\n'
        elif mk_preset_load "${preset}" "${snap}" 2>/dev/null; then
            MK_SEL_CPUS="${PRESET_CPUS}"; MK_SEL_MEMORY="${PRESET_MEMORY}"
            if [ "${PRESET_DEVICES_SET}" = 1 ]; then MK_SEL_DEVICES="${PRESET_DEVICES}"; MK_SEL_DEVICES_SET=1; fi
            MK_SEL_SOURCE="preset ${preset}"
        else
            MK_SEL_PROBLEMS+="mkultra.preset=${preset} ignored: ${PRESET_ERROR}"$'\n'
        fi
    fi
    [ -z "${snap}" ] || rm -f "${snap}"
    if [ -n "${cpus}" ]; then
        if why="$(mk_cpus_valid "${cpus}")"; then MK_SEL_CPUS="${cpus}"; MK_SEL_SOURCE+="${MK_SEL_SOURCE:+, }cpus=${cpus}"
        else MK_SEL_PROBLEMS+="mkultra.cpus ignored: ${why}"$'\n'; fi
    fi
    if [ -n "${mem}" ]; then
        if why="$(mk_memory_valid "${mem}")"; then MK_SEL_MEMORY="${mem}"; MK_SEL_SOURCE+="${MK_SEL_SOURCE:+, }memory=${mem}"
        else MK_SEL_PROBLEMS+="mkultra.memory ignored: ${why}"$'\n'; fi
    fi
    if [ "${devs_set}" = 1 ]; then
        [ "${devs}" = none ] && devs=""
        devs="${devs//,/ }"
        why="$(mk_device_list_valid "${devs}")"
        if [ -z "${why}" ] && [ -n "${devs}" ]; then
            # the boot menu may choose among devices root saved, never add one
            saved=" $(mk_devices_saved | tr '\n' ' ') "
            for d in ${devs}; do
                case "${saved}" in *" $(_dev_norm "${d}") "*) ;; *) why="${d} is not one of the saved child devices (CHILD_DEVICES or a preset) - save it first, e.g. sudo mkultra preset save NAME --devices \"${d}\""; break ;; esac
            done
        fi
        if [ -z "${why}" ]; then
            MK_SEL_DEVICES="${devs}"; MK_SEL_DEVICES_SET=1; MK_SEL_SOURCE+="${MK_SEL_SOURCE:+, }devices=${devs:-none}"
        else MK_SEL_PROBLEMS+="mkultra.devices ignored: ${why}"$'\n'; fi
    fi
    MK_SEL_PROBLEMS="${MK_SEL_PROBLEMS%$'\n'}"
    return 0
}
