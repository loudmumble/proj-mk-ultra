#!/usr/bin/env bash
# lib/ui.sh - dialog abstraction for the interactive installer
#
# Backends, in order: whiptail, dialog, plain terminal prompts.
# Force one with MK_UI=whiptail|dialog|plain (./install --plain sets plain).
# Every function returns the user's answer on stdout and 0 on OK / 1 on
# Cancel/Esc, so callers can do:  v=$(ui_input ...) || ui_cancelled

[ -n "${MK_UI_LOADED:-}" ] && return 0
MK_UI_LOADED=1

ui_init() {
    if [ -z "${MK_UI:-}" ]; then
        if mk_have whiptail; then MK_UI=whiptail
        elif mk_have dialog; then MK_UI=dialog
        else MK_UI=plain; fi
    fi
    if [ "${MK_UI}" != "plain" ] && ! mk_is_tty; then MK_UI=plain; fi
    UI_H=$(( $(tput lines 2>/dev/null || echo 24) - 4 )); [ "${UI_H}" -lt 18 ] && UI_H=18
    UI_W=$(( $(tput cols 2>/dev/null || echo 80) - 8 )); [ "${UI_W}" -gt 100 ] && UI_W=100; [ "${UI_W}" -lt 60 ] && UI_W=60
    UI_BACKTITLE="PROJ-MK-ULTRA ${MK_VERSION} installer"
}

_ui_box() { # whiptail/dialog wrapper, swaps stdout/stderr
    local rc out
    if [ "${MK_UI}" = "dialog" ]; then
        out=$(dialog --backtitle "${UI_BACKTITLE}" "$@" 3>&1 1>&2 2>&3 >/dev/tty) ; rc=$?
    else
        out=$(whiptail --backtitle "${UI_BACKTITLE}" "$@" 3>&1 1>&2 2>&3) ; rc=$?
    fi
    printf '%s' "${out}"
    return ${rc}
}

_plain_header() { echo >&2; echo "${C_BLD}--- $1 ---${C_OFF}" >&2; echo -e "$2" | fold -s -w "${UI_W}" >&2; }

ui_msg() { # title text
    if [ "${MK_UI}" = "plain" ]; then
        _plain_header "$1" "$2"
        mk_is_tty && read -r -p "  [Enter] to continue " _ </dev/tty
        return 0
    fi
    _ui_box --title "$1" --msgbox "$2" "${UI_H}" "${UI_W}" >/dev/null
    return 0
}

ui_text() { # title file - scrollable text
    if [ "${MK_UI}" = "plain" ]; then
        _plain_header "$1" ""; cat "$2" >&2
        mk_is_tty && read -r -p "  [Enter] to continue " _ </dev/tty
        return 0
    fi
    _ui_box --title "$1" --scrolltext --textbox "$2" "${UI_H}" "${UI_W}" >/dev/null
    return 0
}

ui_yesno() { # title text [default y|n]
    local def="${3:-y}"
    if [ "${MK_UI}" = "plain" ]; then
        _plain_header "$1" "$2"
        mk_confirm "Continue?" "${def}"
        return
    fi
    local extra=()
    [ "${def}" = "n" ] && extra=(--defaultno)
    _ui_box --title "$1" "${extra[@]}" --yesno "$2" "${UI_H}" "${UI_W}" >/dev/null
}

ui_input() { # title text default
    if [ "${MK_UI}" = "plain" ]; then
        _plain_header "$1" "$2"
        local v
        mk_is_tty || { printf '%s' "$3"; return 0; }
        read -r -p "  [${3}] > " v </dev/tty
        printf '%s' "${v:-$3}"
        return 0
    fi
    _ui_box --title "$1" --inputbox "$2" "${UI_H}" "${UI_W}" "$3"
}

ui_password() { # title text -> password (asked twice)
    local a b
    while :; do
        if [ "${MK_UI}" = "plain" ]; then
            # no terminal: there is nobody to type one (callers treat this
            # as "no password given")
            mk_is_tty || return 1
            _plain_header "$1" "$2"
            read -r -s -p "  password: " a </dev/tty; echo >&2
            read -r -s -p "  again:    " b </dev/tty; echo >&2
        else
            a=$(_ui_box --title "$1" --passwordbox "$2" 10 "${UI_W}") || return 1
            b=$(_ui_box --title "$1" --passwordbox "Type it again:" 10 "${UI_W}") || return 1
        fi
        [ -n "${a}" ] && [ "${a}" = "${b}" ] && { printf '%s' "${a}"; return 0; }
        ui_msg "$1" "Passwords were empty or did not match. Try again."
    done
}

ui_menu() { # title text tag item [tag item ...] ; default = first tag
    local title="$1" text="$2"; shift 2
    if [ "${MK_UI}" = "plain" ]; then
        _plain_header "${title}" "${text}"
        local -a tags=() ; local i=1 v
        while [ $# -gt 0 ]; do tags+=("$1"); printf '   %2d) %s\n' "${i}" "$2" >&2; shift 2; i=$((i + 1)); done
        mk_is_tty || { printf '%s' "${tags[0]}"; return 0; }
        while :; do
            read -r -p "  choice [1] > " v </dev/tty; v="${v:-1}"
            [[ "${v}" =~ ^[0-9]+$ ]] && [ "${v}" -ge 1 ] && [ "${v}" -le "${#tags[@]}" ] && break
        done
        printf '%s' "${tags[$((v - 1))]}"
        return 0
    fi
    local n=$(( $# / 2 )); [ "${n}" -gt $(( UI_H - 8 )) ] && n=$(( UI_H - 8 ))
    _ui_box --title "${title}" --menu "${text}" "${UI_H}" "${UI_W}" "${n}" "$@"
}

ui_checklist() { # title text tag item on|off [...] -> space-separated tags
    local title="$1" text="$2"; shift 2
    if [ "${MK_UI}" = "plain" ]; then
        _plain_header "${title}" "${text}"
        local -a tags=() states=(); local i=1 v sel=""
        while [ $# -gt 0 ]; do
            tags+=("$1"); states+=("$3")
            printf '   %2d) [%s] %s\n' "${i}" "$([ "$3" = on ] && echo x || echo ' ')" "$2" >&2
            shift 3; i=$((i + 1))
        done
        for i in "${!tags[@]}"; do [ "${states[$i]}" = on ] && sel+="${tags[$i]} "; done
        mk_is_tty || { printf '%s' "${sel% }"; return 0; }
        read -r -p "  numbers to select (space-separated, Enter keeps [x] marks, 0 = none) > " v </dev/tty
        if [ -n "${v}" ]; then
            sel=""
            for i in ${v}; do
                [ "${i}" = 0 ] && { sel=""; break; }
                [[ "${i}" =~ ^[0-9]+$ ]] && [ "${i}" -ge 1 ] && [ "${i}" -le "${#tags[@]}" ] && sel+="${tags[$((i - 1))]} "
            done
        fi
        printf '%s' "${sel% }"
        return 0
    fi
    local n=$(( $# / 3 )); [ "${n}" -gt $(( UI_H - 8 )) ] && n=$(( UI_H - 8 ))
    local out rc
    out=$(_ui_box --title "${title}" --separate-output --checklist "${text}" "${UI_H}" "${UI_W}" "${n}" "$@"); rc=$?
    printf '%s' "$(echo "${out}" | tr -d '"' | tr '\n' ' ' | sed 's/ $//')"
    return ${rc}
}

# Destructive confirmation: user must type WORD exactly.
ui_typed_confirm() { # title text WORD
    local v
    if [ "${MK_UI}" = "plain" ]; then
        _plain_header "$1" "$2"
        mk_confirm_typed "$3" "This cannot be undone."
        return
    fi
    v=$(_ui_box --title "$1" --inputbox "$2\n\nType  $3  to continue:" "${UI_H}" "${UI_W}" "") || return 1
    [ "${v}" = "$3" ]
}

# Run a long command outside the dialog, showing its output live.
ui_run() { # title cmd...
    local title="$1"; shift
    [ "${MK_UI}" != "plain" ] && clear 2>/dev/null
    echo "${C_BLD}=== ${title} ===${C_OFF}"
    mk_log INFO "run: ${title}: $*"
    # 'script' keeps a real terminal (menuconfig, prompts) while logging
    if mk_is_tty && mk_have script; then
        local q; q=$(printf '%q ' "$@")
        SHELL=/bin/bash script -qefa -c "${q}" "${MK_LOG_DIR}/install.log"
    else
        "$@" 2>&1 | tee -a "${MK_LOG_DIR}/install.log"
        return "${PIPESTATUS[0]}"
    fi
}

ui_cancelled() {
    echo
    mk_warn "Cancelled. Progress is saved - run 'sudo ./install' again to resume."
    exit 130
}
