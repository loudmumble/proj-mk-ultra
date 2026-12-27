#!/usr/bin/env bash
# lib/ui.sh - dialog abstraction for the interactive installer
#
# Backends, in order: whiptail, dialog, plain terminal prompts.
# Force one with MK_UI=whiptail|dialog|plain (./install --plain sets plain).
# Every function returns the user's answer on stdout and 0 on OK / 1 on
# Cancel/Esc, so callers can do:  v=$(ui_input ...) || ui_cancelled
#
# Callers other than the installer set UI_BACKTITLE and UI_LOG before
# ui_init. Tests drive the plain backend without a terminal by opening a
# file of answers on a descriptor and setting UI_FD to it (one answer per
# line, read in order).

# UI_AUTO=1: the choices were made before (the installer's one page). Messages
# are printed without waiting, questions get their default; only what cannot
# have one is still asked: a password, and the word that confirms an erase.

[ -n "${MK_UI_LOADED:-}" ] && return 0
MK_UI_LOADED=1
_ui_auto() { [ "${UI_AUTO:-0}" = 1 ]; }

ui_init() {
    if [ -z "${MK_UI:-}" ]; then
        if mk_have whiptail; then MK_UI=whiptail
        elif mk_have dialog; then MK_UI=dialog
        else MK_UI=plain; fi
    fi
    if [ "${MK_UI}" != "plain" ] && ! mk_is_tty; then MK_UI=plain; fi
    UI_H=$(( $(tput lines 2>/dev/null || echo 24) - 4 )); [ "${UI_H}" -lt 18 ] && UI_H=18
    UI_W=$(( $(tput cols 2>/dev/null || echo 80) - 8 )); [ "${UI_W}" -gt 100 ] && UI_W=100; [ "${UI_W}" -lt 60 ] && UI_W=60
    UI_BACKTITLE="${UI_BACKTITLE:-PROJ-MK-ULTRA ${MK_VERSION} installer}"
    UI_LOG="${UI_LOG:-${MK_LOG_DIR}/install.log}"
}

# Is there someone to answer? (a scripted answer file, or a terminal to
# read from). Not mk_is_tty: callers capture the answer with $(...), so
# stdout is a pipe even when a person is sitting at the terminal.
_ui_tty() { [ -n "${UI_FD:-}" ] || { [ -t 0 ] && ( : </dev/tty ) 2>/dev/null; }; }
_ui_read() { # read options... (one line from the terminal or the answer file)
    if [ -n "${UI_FD:-}" ]; then
        local _p="" ; [ "${1:-}" = -p ] && { _p="$2"; shift 2; printf '%s' "${_p}" >&2; }
        read -r -u "${UI_FD}" "$@" || { echo >&2; return 1; }
        echo >&2
    else read -r "$@" </dev/tty; fi
}

ui_pause() { # [text] - wait for Enter so output stays readable before the next dialog
    _ui_tty || return 0
    _ui_read -p "  ${1:-[Enter] to continue} " _ || true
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
    if _ui_auto; then _plain_header "$1" "$2"; return 0; fi
    if [ "${MK_UI}" = "plain" ]; then
        _plain_header "$1" "$2"
        ui_pause
        return 0
    fi
    _ui_box --title "$1" --msgbox "$2" "${UI_H}" "${UI_W}" >/dev/null
    return 0
}

ui_text() { # title file - scrollable text
    if _ui_auto; then _plain_header "$1" ""; cat "$2" >&2; return 0; fi
    if [ "${MK_UI}" = "plain" ]; then
        _plain_header "$1" ""; cat "$2" >&2
        ui_pause
        return 0
    fi
    _ui_box --title "$1" --scrolltext --textbox "$2" "${UI_H}" "${UI_W}" >/dev/null
    return 0
}

ui_yesno() { # title text [default y|n]
    local def="${3:-y}"
    if _ui_auto; then [ "${def}" = y ] || _plain_header "$1" "$2"; [ "${def}" = y ]; return; fi
    if [ "${MK_UI}" = "plain" ]; then
        _plain_header "$1" "$2"
        _ui_tty || { mk_confirm "Continue?" "${def}"; return; }
        # a lost answer stream is "no", never the default
        local a; _ui_read -p "  Continue? [y/n] " a || return 1
        [[ "${a:-${def}}" =~ ^[Yy] ]]
        return
    fi
    local extra=()
    [ "${def}" = "n" ] && extra=(--defaultno)
    _ui_box --title "$1" "${extra[@]}" --yesno "$2" "${UI_H}" "${UI_W}" >/dev/null
}

ui_input() { # title text default
    if _ui_auto; then printf '%s' "$3"; return 0; fi
    if [ "${MK_UI}" = "plain" ]; then
        _plain_header "$1" "$2"
        local v
        _ui_tty || { printf '%s' "$3"; return 0; }
        _ui_read -p "  [${3}] > " v || return 1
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
            _ui_tty || return 1
            _plain_header "$1" "$2"
            _ui_read -s -p "  password: " a || return 1; [ -n "${UI_FD:-}" ] || echo >&2
            _ui_read -s -p "  again:    " b || return 1; [ -n "${UI_FD:-}" ] || echo >&2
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
    if _ui_auto; then printf '%s' "$1"; return 0; fi
    if [ "${MK_UI}" = "plain" ]; then
        _plain_header "${title}" "${text}"
        local -a tags=() ; local i=1 v
        while [ $# -gt 0 ]; do tags+=("$1"); printf '   %2d) %s\n' "${i}" "$2" >&2; shift 2; i=$((i + 1)); done
        _ui_tty || { printf '%s' "${tags[0]}"; return 0; }
        while :; do
            _ui_read -p "  choice [1] > " v || return 1; v="${v:-1}"
            # the tag itself (e.g. "quit") works as well as its number
            for i in "${!tags[@]}"; do [ "${tags[$i]}" = "${v}" ] && v=$((i + 1)) && break; done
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
        _ui_tty || { printf '%s' "${sel% }"; return 0; }
        _ui_read -p "  numbers to select (space-separated, Enter keeps [x] marks, 0 = none) > " v || return 1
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
    [ "${MK_UI}" = "plain" ] || _ui_auto || clear 2>/dev/null
    echo "${C_BLD}=== ${title} ===${C_OFF}"
    mk_log INFO "run: ${title}: $*"
    # 'script' keeps a real terminal (menuconfig, prompts) while logging
    if mk_is_tty && mk_have script; then
        local q; q=$(printf '%q ' "$@")
        SHELL=/bin/bash script -qefa -c "${q}" "${UI_LOG}"
    else
        "$@" 2>&1 | tee -a "${UI_LOG}"
        return "${PIPESTATUS[0]}"
    fi
}

ui_cancelled() {
    echo
    mk_warn "Cancelled. Progress is saved - run 'sudo ./install' again to resume."
    exit 130
}
