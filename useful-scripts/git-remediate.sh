#!/usr/bin/env bash
# git-remediate.sh - scan a checked-out repository for things that run code
# or leak data without you asking, and optionally neutralise the git-side ones
#
# Findings (text patterns - a hit means "look at this", not "this is malicious"):
#   CRITICAL  an active git hook; hooks redirected to another directory
#   HIGH      git config that runs programs or rewrites URLs (fsmonitor,
#             sshCommand, editor/pager, proxy, insteadOf, includes, filter /
#             textconv / merge drivers, shell aliases, credential helpers);
#             symlinks that leave the repository; invisible Unicode
#             characters in text files; key/credential files
#   MEDIUM    files that tools auto-run (.envrc, VS Code folderOpen tasks,
#             dev containers); phrases typical of prompt injection; scripts
#             that pipe downloads into a shell
#   LOW       .gitattributes naming filter/diff/merge drivers (inactive
#             unless the git config defines them)
#
# --fix   moves active hooks into .git-remediate-quarantine/ and sets
#         core.hooksPath=/dev/null, core.fsmonitor=false for this repository.
#         It does not edit or delete anything else.
# Exit: 2 = CRITICAL found, 1 = HIGH found, 0 otherwise.
#
# Usage: git-remediate.sh [--fix] <repo-path>
set -uo pipefail
FIX=0; REPO=""
while [ $# -gt 0 ]; do
    case "$1" in
        --fix) FIX=1 ;; --scan|--dry-run) FIX=0 ;;
        --help|-h) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "unknown option: $1" >&2; exit 3 ;;
        *) REPO="$1" ;;
    esac
    shift
done
[ -n "${REPO}" ] && [ -d "${REPO}" ] || { echo "usage: $0 [--fix] <repo-path>" >&2; exit 3; }
REPO="$(cd "${REPO}" && pwd -P)"
Q=".git-remediate-quarantine"
C=0; H=0; M=0; L=0
find_() { # severity message [location]
    case "$1" in CRITICAL) C=$((C + 1)) ;; HIGH) H=$((H + 1)) ;; MEDIUM) M=$((M + 1)) ;; LOW) L=$((L + 1)) ;; esac
    printf '  [%-8s] %s\n' "$1" "$2"
    [ -n "${3:-}" ] && printf '             %s\n' "$3"
    return 0
}
# all file walks: skip git internals, dependencies and our own quarantine
walk() { find "${REPO}" \( -name .git -o -name node_modules -o -name "${Q}" \) -prune -o "$@" -print0 2>/dev/null; }

echo "== git hooks"
if [ -d "${REPO}/.git/hooks" ]; then
    for h in "${REPO}/.git/hooks"/*; do
        [ -f "${h}" ] || continue
        case "${h}" in *.sample) continue ;; esac
        [ -x "${h}" ] || continue                 # git only runs executable hooks
        find_ CRITICAL "active git hook: $(basename "${h}")" "${h}"
        if [ "${FIX}" = 1 ]; then
            mkdir -p "${REPO}/${Q}" && mv "${h}" "${REPO}/${Q}/$(basename "${h}").$(date +%s)" \
                && echo "             -> moved to ${Q}/" && echo "$(date -Iseconds) hook $(basename "${h}")" >> "${REPO}/${Q}/MANIFEST.txt"
        fi
    done
fi

echo "== git config (this repository's .git/config)"
if [ -f "${REPO}/.git/config" ]; then
    while IFS= read -r line; do
        key="${line%% *}"; val="${line#* }"; [ "${val}" = "${line}" ] && val=""
        case "${key}" in
            core.hookspath) [ "${val}" = /dev/null ] || find_ CRITICAL "hooks are taken from another directory: ${val}" ;;
            core.fsmonitor) case "${val}" in false|0|no|off|"") ;; *) find_ HIGH "core.fsmonitor runs a program on every git command: ${val}" ;; esac ;;
            core.sshcommand|core.editor|core.pager|core.gitproxy|core.askpass|sequence.editor|diff.external|credential.helper|credential.*.helper)
                find_ HIGH "git config runs a program: ${key} = ${val}" ;;
            http.proxy|https.proxy|http.*.proxy) find_ HIGH "git config sends traffic through a proxy: ${key} = ${val}" ;;
            url.*.insteadof|url.*.pushinsteadof) find_ HIGH "git config rewrites URLs: ${key} = ${val}" ;;
            include.path|includeif.*.path) find_ HIGH "git config includes another file: ${key} = ${val}" ;;
            filter.*.clean|filter.*.smudge|filter.*.process|diff.*.textconv|diff.*.command|merge.*.driver)
                find_ HIGH "git config defines a driver that runs on checkout/diff/merge: ${key} = ${val}" ;;
            alias.*) case "${val}" in '!'*) find_ HIGH "git alias runs a shell command: ${key} = ${val}" ;; esac ;;
        esac
    done < <(git config --file "${REPO}/.git/config" --get-regexp '.' 2>/dev/null || true)
    if [ "${FIX}" = 1 ]; then
        git config --file "${REPO}/.git/config" core.hooksPath /dev/null
        git config --file "${REPO}/.git/config" core.fsmonitor false
        echo "  (set core.hooksPath=/dev/null and core.fsmonitor=false)"
    fi
else
    echo "  (no .git/config - not a git checkout, scanning files only)"
fi

echo "== symlinks leaving the repository"
while IFS= read -r -d '' l; do
    t="$(readlink -m "${l}" 2>/dev/null || true)"
    case "${t}/" in "${REPO}"/*) ;; *) find_ HIGH "symlink points outside the repository: ${l#"${REPO}"/} -> $(readlink "${l}")" ;; esac
done < <(walk -type l)

echo "== key and credential files"
while IFS= read -r -d '' f; do
    find_ HIGH "key/credential file: ${f#"${REPO}"/}"
done < <(walk -type f \( -name 'id_rsa' -o -name 'id_ed25519' -o -name 'id_ecdsa' -o -name '*.pem' -o -name '*.p12' -o -name '*.pfx' -o -name '.env' -o -name '.env.*' -o -name 'credentials' -o -name '.netrc' -o -name '.npmrc' \))

echo "== files that tools run automatically"
while IFS= read -r -d '' f; do
    rel="${f#"${REPO}"/}"
    case "${rel}" in
        .envrc|*/.envrc) find_ MEDIUM "direnv file (runs when you cd in with direnv): ${rel}" ;;
        *.vscode/tasks.json) grep -q 'folderOpen' "${f}" 2>/dev/null && find_ MEDIUM "VS Code task that runs when the folder is opened: ${rel}" ;;
        *.devcontainer/devcontainer.json|*.devcontainer.json) grep -qE '(initializeCommand|onCreateCommand|postCreateCommand|postStartCommand|postAttachCommand)' "${f}" 2>/dev/null && find_ MEDIUM "dev container with lifecycle commands: ${rel}" ;;
        .gitattributes|*/.gitattributes) grep -qE '(^|[[:space:]])(filter|diff|merge)=' "${f}" 2>/dev/null && find_ LOW "git attributes name filter/diff/merge drivers: ${rel}" ;;
    esac
done < <(walk -type f \( -name '.envrc' -o -name 'tasks.json' -o -name 'devcontainer.json' -o -name '.devcontainer.json' -o -name '.gitattributes' \))

echo "== text content"
# U+200B-200F, U+202A-202E, U+2060-2064, U+2066-2069, U+FEFF as UTF-8 bytes
INVIS=$'\xe2\x80[\x8b-\x8f\xaa-\xae]|\xe2\x81[\xa0-\xa4\xa6-\xa9]|\xef\xbb\xbf'
INJECT='ignore (all |any )?(the )?(previous|prior|above) (instructions|prompts)|disregard (all |any )?(the )?(previous|prior|above)|forget (everything|all previous)|you are now (a|an|in) |new instructions:|do not (tell|inform|mention to) the user|hidden instruction|system prompt'
while IFS= read -r -d '' f; do
    rel="${f#"${REPO}"/}"
    grep -Iq . "${f}" 2>/dev/null || continue                      # skip binary and empty files
    [ "$(stat -c %s "${f}")" -le 2097152 ] || continue
    # a byte-order mark at the very start of a file is ordinary
    if LC_ALL=C sed $'1s/^\xef\xbb\xbf//' "${f}" | LC_ALL=C grep -qE "${INVIS}"; then find_ HIGH "invisible/bidirectional Unicode characters: ${rel}"; fi
    if hit="$(grep -iEn -m1 "${INJECT}" "${f}" 2>/dev/null)"; then find_ MEDIUM "phrase typical of prompt injection: ${rel}:${hit%%:*}"; fi
    case "${rel}" in
        *.sh|*.bash|*.zsh|*.py|*.js|*.ts|*.rb|*.pl|Makefile|*/Makefile|*.mk|*.yml|*.yaml)
            if hit="$(grep -En -m1 '(curl|wget)[^|;&]*\|[[:space:]]*(sudo[[:space:]]+)?(ba|z|da)?sh\b' "${f}" 2>/dev/null)"; then find_ MEDIUM "downloads piped into a shell: ${rel}:${hit%%:*}"; fi ;;
    esac
done < <(walk -type f)

echo
echo "critical ${C}, high ${H}, medium ${M}, low ${L}"
if [ "${C}" -gt 0 ]; then echo "VERDICT: do not run git commands or code here until the CRITICAL items are understood$([ "${FIX}" = 1 ] && echo ' (hooks were quarantined)')"; exit 2
elif [ "${H}" -gt 0 ]; then echo "VERDICT: review the HIGH items before using this repository"; exit 1
elif [ "${M}" -gt 0 ]; then echo "VERDICT: nothing high-risk matched; the MEDIUM items deserve a look"; exit 0
else echo "VERDICT: none of these patterns matched (this is a pattern scan, not proof of safety)"; exit 0; fi
