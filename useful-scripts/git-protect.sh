#!/usr/bin/env bash
# git-protect.sh - fetch a git repository and look at it BEFORE any of its files are written
#
# What cloning can and cannot do to you: a clone never transfers hooks or
# git config, so those are not the risk. The risks are in the CONTENT -
# symbolic links pointing outside the checkout, submodules fetched from
# other places, files that tools run automatically when you open the
# directory, and (after checkout) anything you then execute.
#
# Steps:
#   1. bare clone into a temporary directory (objects only, nothing checked
#      out, no terminal prompts, no "ext::" transports, no clone templates)
#   2. inspect the tree of the default branch straight from the object store:
#        HIGH    symlinks whose target is absolute or climbs out with ..
#        HIGH    submodules with non-https URLs or paths that climb out
#        HIGH    entries named .git inside the tree, embedded bare repositories
#        NOTE    submodules (not fetched), files that tools auto-run
#                (.envrc, .vscode/tasks.json, .devcontainer, git filter attributes)
#   3. stop on any HIGH finding unless --force
#   4. check out into DEST with hooks disabled, symlinks written as plain
#      files (core.symlinks=false) and submodules NOT fetched
#
# It does not judge what the code does when you run it: read it, and see
# git-remediate.sh / structural-analyzer.sh for pattern scans.
#
# Usage: git-protect.sh [--force] [--dry-run] [--strip-history] <repo-url> [dest]
#   --dry-run        stop after the inspection (nothing is written to dest)
#   --strip-history  deliver the files with a fresh, empty git history
set -uo pipefail
FORCE=0; DRY=0; STRIP=0; URL=""; DEST=""
usage() { sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; }
while [ $# -gt 0 ]; do
    case "$1" in
        --force|-f) FORCE=1 ;; --dry-run) DRY=1 ;; --strip-history) STRIP=1 ;;
        --help|-h) usage; exit 0 ;;
        -*) echo "unknown option: $1" >&2; usage; exit 2 ;;
        *) if [ -z "${URL}" ]; then URL="$1"; elif [ -z "${DEST}" ]; then DEST="$1"; else echo "too many arguments" >&2; exit 2; fi ;;
    esac
    shift
done
[ -n "${URL}" ] || { usage; exit 2; }
command -v git >/dev/null || { echo "git is not installed" >&2; exit 2; }
case "${URL}" in ext::*|-*) echo "refusing transport/option-like URL: ${URL}" >&2; exit 2 ;; esac
[ -n "${DEST}" ] || { DEST="$(basename "${URL%/}")"; DEST="${DEST%.git}"; }
[ -n "${DEST}" ] && [ "${DEST}" != . ] && [ "${DEST}" != .. ] || { echo "cannot derive a destination from the URL - give one" >&2; exit 2; }
if [ -e "${DEST}" ] && [ -n "$(ls -A "${DEST}" 2>/dev/null)" ]; then echo "destination ${DEST} exists and is not empty" >&2; exit 2; fi

TMP="$(mktemp -d)" || exit 2
trap 'rm -rf "${TMP}"' EXIT
BARE="${TMP}/repo.git"
high=0; notes=0
hi()   { high=$((high + 1));  echo "  ! [HIGH] $*"; }
note() { notes=$((notes + 1)); echo "  . [NOTE] $*"; }
# every git call: no prompts, no ext:: transport, no hooks, no user templates
g() { GIT_TERMINAL_PROMPT=0 git -c protocol.ext.allow=never -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"; }

echo "== 1. bare clone (nothing checked out): ${URL}"
g clone --quiet --bare --template= -- "${URL}" "${BARE}" || { echo "clone failed" >&2; exit 2; }
if ! g -C "${BARE}" rev-parse --verify --quiet HEAD >/dev/null; then echo "the repository has no commits on its default branch - nothing to check out" >&2; exit 2; fi

echo "== 2. inspecting the tree of $(g -C "${BARE}" symbolic-ref --short HEAD 2>/dev/null || echo HEAD)"
while IFS= read -r -d '' rec; do
    meta="${rec%%$'\t'*}"; path="${rec#*$'\t'}"
    mode="${meta%% *}"; rest="${meta#* }"; type="${rest%% *}"; obj="${rest#* }"
    lower="$(tr 'A-Z' 'a-z' <<< "/${path}/")"
    case "${lower}" in */.git/*) hi "tree entry inside a .git directory: ${path}" ;; esac
    case "${mode}" in
        120000)
            target="$(g -C "${BARE}" cat-file blob "${obj}" 2>/dev/null | head -c 4096 | tr -d '\000')"
            case "${target}" in
                /*) hi "symlink to an absolute path: ${path} -> ${target}" ;;
                ..|../*|*/../*|*/..) hi "symlink that climbs out of its directory: ${path} -> ${target}" ;;
            esac ;;
        160000) note "submodule (will NOT be fetched): ${path}" ;;
    esac
    case "${path}" in
        .envrc|*/.envrc) note "direnv file, runs when you cd in with direnv: ${path}" ;;
        .vscode/tasks.json|*/.vscode/tasks.json)
            g -C "${BARE}" cat-file blob "${obj}" 2>/dev/null | grep -q 'folderOpen' && note "VS Code task that runs when the folder is opened: ${path}" ;;
        .devcontainer/*|*/.devcontainer/*) note "dev container definition (can run commands when opened): ${path}" ;;
        .gitattributes|*/.gitattributes)
            g -C "${BARE}" cat-file blob "${obj}" 2>/dev/null | grep -qE '(^|[[:space:]])(filter|diff|merge)=' && note "git attributes name filter/diff/merge drivers (inactive unless your git config defines them): ${path}" ;;
        HEAD|*/HEAD)
            dir="${path%HEAD}"
            if g -C "${BARE}" cat-file -e "HEAD:${dir}objects" 2>/dev/null && g -C "${BARE}" cat-file -e "HEAD:${dir}refs" 2>/dev/null; then hi "embedded bare git repository: ${dir:-/}"; fi ;;
        .gitmodules)
            while read -r key val; do
                case "${key}" in
                    *.url) case "${val}" in https://*) ;; *) hi "submodule URL is not https: ${val}" ;; esac ;;
                    *.path) case "/${val}/" in */../*|//*) hi "submodule path leaves the repository: ${val}" ;; esac ;;
                    *.update) case "${val}" in '!'*) hi "submodule update runs a command: ${val}" ;; esac ;;
                esac
            done < <(g -C "${BARE}" cat-file blob "${obj}" 2>/dev/null | git config --file /dev/stdin --get-regexp '^submodule\.' 2>/dev/null || true) ;;
    esac
done < <(g -C "${BARE}" ls-tree -r -z --full-tree HEAD)
echo "   ${high} high, ${notes} notes"

if [ "${high}" -gt 0 ] && [ "${FORCE}" = 0 ]; then
    echo "== stopped: ${high} HIGH finding(s). Nothing was written to ${DEST}. Use --force to check out anyway." >&2
    exit 1
fi
if [ "${DRY}" = 1 ]; then echo "== dry run: inspection only, nothing written to ${DEST}"; exit 0; fi

echo "== 3. checkout into ${DEST} (hooks off, symlinks as plain files, no submodules)"
g clone --quiet --template= --no-recurse-submodules -c core.symlinks=false -- "${BARE}" "${DEST}" || { echo "checkout failed" >&2; exit 2; }
if [ "${STRIP}" = 1 ]; then
    rm -rf "${DEST}/.git"
    g init --quiet --template= "${DEST}" || exit 2
else
    g -C "${DEST}" remote set-url origin "${URL}"
fi
for kv in core.hooksPath=/dev/null core.fsmonitor=false core.symlinks=false safe.bareRepository=explicit submodule.recurse=false; do
    git -C "${DEST}" config "${kv%%=*}" "${kv#*=}"
done
echo "== done: ${DEST}"
echo "   hooks are disabled for this checkout (git config core.hooksPath); symlinks are plain"
echo "   text files holding their target. Next: read the code; optional pattern scans:"
echo "     useful-scripts/git-remediate.sh ${DEST}     useful-scripts/structural-analyzer.sh ${DEST}"
[ "${high}" -gt 0 ] && exit 1
exit 0
