#!/usr/bin/env bash
# metadata-cleaner.sh - find (and with --fix remove) file metadata that can carry privilege
#
# For every regular file and directory under PATH (never following symlinks,
# never crossing into other filesystems):
#   CRITICAL  file capabilities (getcap)                         --fix: setcap -r
#   HIGH      set-uid / set-gid bits on files                    --fix: chmod u-s,g-s
#   MEDIUM    POSIX ACLs beyond the plain permission bits        --fix: setfacl -b
#   LOW       extended attributes in the user.* namespace        --fix: setfattr -x
#   NOTE      control characters in a file name (reported only)
# The sticky bit on directories and set-gid on directories are ordinary
# (shared directories) and are left alone.
#
# Default is a SCAN: nothing is changed. --fix changes the files in place;
# what was removed is appended to .metadata-cleaner.log in the current
# directory (the values of removed attributes are not kept).
# Checks whose tool is missing (getcap, getfacl, getfattr) are skipped and
# said so. Removing capabilities and other users' files' bits needs root.
#
# Usage: metadata-cleaner.sh [--fix] [--verbose] <path>
# Exit: 1 if anything CRITICAL/HIGH was found and not fixed, else 0.
set -uo pipefail
FIX=0; VERBOSE=0; TARGET=""
while [ $# -gt 0 ]; do
    case "$1" in
        --fix) FIX=1 ;; --scan|--dry-run) FIX=0 ;; --verbose|-v) VERBOSE=1 ;; --no-backup) ;;
        --help|-h) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "unknown option: $1" >&2; exit 2 ;;
        *) TARGET="$1" ;;
    esac
    shift
done
[ -n "${TARGET}" ] && { [ -e "${TARGET}" ] || [ -L "${TARGET}" ]; } || { echo "usage: $0 [--fix] [--verbose] <path>" >&2; exit 2; }
case "${TARGET}" in -*) TARGET="./${TARGET}" ;; esac    # getcap/setcap know no "--"
LOG="./.metadata-cleaner.log"
found=0; fixed=0; left=0; scanned=0
have() { command -v "$1" >/dev/null 2>&1; }
for t in getcap getfacl getfattr; do have "${t}" || echo "note: ${t} is not installed - that check is skipped"; done
report() { # severity message file
    found=$((found + 1)); printf '  [%-8s] %s: %s\n' "$1" "$2" "$(printf '%s' "$3" | cat -v)"
}
did() { # ok? severity description file
    if [ "$1" = 0 ]; then fixed=$((fixed + 1)); echo "             fixed"; echo "$(date -Iseconds) $3: $4" >> "${LOG}"
    else echo "             could NOT be fixed (permission?)"; case "$2" in CRITICAL|HIGH) left=$((left + 1)) ;; esac; fi
}

while IFS= read -r -d '' f; do
    scanned=$((scanned + 1))
    [ "${VERBOSE}" = 1 ] && printf '  . %s\n' "$(printf '%s' "${f}" | cat -v)"
    case "$(basename -- "${f}")" in *[[:cntrl:]]*) report NOTE "control characters in the file name" "${f}" ;; esac
    if [ -f "${f}" ]; then
        if have getcap; then
            caps="$(getcap "${f}" 2>/dev/null || true)"
            if [ -n "${caps}" ]; then
                report CRITICAL "file capabilities (${caps##* })" "${f}"
                if [ "${FIX}" = 1 ]; then setcap -r "${f}" 2>/dev/null; did $? CRITICAL "capabilities removed (${caps##* })" "${f}"; else left=$((left + 1)); fi
            fi
        fi
        mode="$(stat -c %a -- "${f}" 2>/dev/null || echo 0)"
        special=$(( 8#${mode} & 8#6000 ))
        if [ "${special}" -ne 0 ]; then
            report HIGH "set-uid/set-gid bit (mode ${mode})" "${f}"
            if [ "${FIX}" = 1 ]; then chmod u-s,g-s -- "${f}" 2>/dev/null; did $? HIGH "set-uid/set-gid removed (was ${mode})" "${f}"; else left=$((left + 1)); fi
        fi
    fi
    if have getfacl; then
        # --skip-base prints nothing for files whose ACL is just the permission bits
        if [ -n "$(getfacl --skip-base --absolute-names -- "${f}" 2>/dev/null)" ]; then
            report MEDIUM "POSIX ACL" "${f}"
            if [ "${FIX}" = 1 ]; then setfacl -b -- "${f}" 2>/dev/null; did $? MEDIUM "ACL removed" "${f}"; fi
        fi
    fi
    if have getfattr; then
        while IFS= read -r x; do
            [ -n "${x}" ] || continue
            report LOW "extended attribute ${x}" "${f}"
            if [ "${FIX}" = 1 ]; then setfattr -x "${x}" -- "${f}" 2>/dev/null; did $? LOW "xattr ${x} removed" "${f}"; fi
        done < <(getfattr --absolute-names -m '^user\.' -- "${f}" 2>/dev/null | grep -v '^#' | grep . || true)
    fi
done < <(find "${TARGET}" -xdev \( -type f -o -type d \) -print0 2>/dev/null)

echo
echo "scanned ${scanned} files/directories: ${found} finding(s)$([ "${FIX}" = 1 ] && echo ", ${fixed} fixed (log: ${LOG})")"
[ "${FIX}" = 0 ] && [ "${found}" -gt 0 ] && echo "nothing was changed - run again with --fix to remove them"
[ "${left}" -gt 0 ] && exit 1
exit 0
