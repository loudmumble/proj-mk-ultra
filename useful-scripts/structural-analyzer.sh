#!/usr/bin/env bash
# structural-analyzer.sh - a first pass over unfamiliar code: where should a reviewer look?
#
# This is a line-pattern pre-screen. It finds places that DESERVE READING; it
# does not follow data through the program, so it cannot tell whether a hit
# is exploitable, and code with no hits is not thereby safe. (The earlier
# version reported "taint flows", "race conditions" and "logic flaws" from
# word matches and always printed a clean verdict.)
#
# Built-in checks, each reported as file:line:
#   HIGH    downloads piped into a shell; invisible/bidirectional Unicode
#   REVIEW  dynamic code execution (eval / exec / new Function / __import__)
#           shell command construction (os.system, shell=True, child_process.exec, backticks in Ruby/Perl style calls)
#           unsafe deserialisation (pickle, yaml.load without a safe loader, marshal)
#           long base64-looking blobs in source files
#           phrases typical of prompt injection in text and data files
# Optional real analysers, when installed:
#   --opengrep   opengrep (or semgrep) with its default rules   -> JSON in the output directory
#   --codeql     codeql, default query suite per detected language -> SARIF in the output directory
#
# Usage: structural-analyzer.sh [--opengrep] [--codeql] [--all] [--out DIR] <path>
# Exit: 1 if any HIGH finding, else 0.
set -uo pipefail
OG=0; CQ=0; OUT=""; TARGET=""
while [ $# -gt 0 ]; do
    case "$1" in
        --opengrep) OG=1 ;; --codeql) CQ=1 ;; --all) OG=1; CQ=1 ;; --scan) ;;
        --out) OUT="${2:-}"; shift ;;
        --help|-h) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "unknown option: $1" >&2; exit 2 ;;
        *) TARGET="$1" ;;
    esac
    shift
done
[ -n "${TARGET}" ] && [ -e "${TARGET}" ] || { echo "usage: $0 [--opengrep] [--codeql] [--all] [--out DIR] <path>" >&2; exit 2; }
high=0; review=0
MAXHITS=15   # per check, so one noisy pattern cannot bury the rest

# check SEVERITY "title" 'ERE' glob...   (case-sensitive; lines printed as file:line: text)
check() {
    local sev="$1" title="$2" re="$3"; shift 3
    local inc=() g hits n
    for g in "$@"; do inc+=(--include="${g}"); done
    hits="$(grep -rEnI --binary-files=without-match --exclude-dir=.git --exclude-dir=node_modules --exclude-dir=vendor --exclude-dir=.venv \
                 "${inc[@]}" -- "${re}" "${TARGET}" 2>/dev/null || true)"
    # CHECK_EXCLUDE: an ERE for lines that are fine after all
    [ -n "${CHECK_EXCLUDE:-}" ] && hits="$(grep -vE -- "${CHECK_EXCLUDE}" <<< "${hits}" || true)"
    # CHECK_CATV: show control/invisible bytes in a visible form
    [ -n "${CHECK_CATV:-}" ] && hits="$(cat -v <<< "${hits}")"
    [ -n "${hits}" ] || return 0
    n=$(wc -l <<< "${hits}")
    if [ "${sev}" = HIGH ]; then high=$((high + n)); else review=$((review + n)); fi
    echo "[${sev}] ${title}: ${n} place(s)"
    head -n "${MAXHITS}" <<< "${hits}" | cut -c1-220 | sed 's/^/    /'
    [ "${n}" -gt "${MAXHITS}" ] && echo "    ... and $(( n - MAXHITS )) more"
    return 0
}
CODE=('*.py' '*.js' '*.mjs' '*.cjs' '*.ts' '*.tsx' '*.jsx' '*.rb' '*.pl' '*.php' '*.go' '*.java' '*.sh' '*.bash')
TEXT=('*.md' '*.txt' '*.rst' '*.json' '*.yaml' '*.yml' '*.toml' '*.html' '*.xml' '*.csv' '*.ipynb')

echo "== pattern pre-screen of ${TARGET}"
check HIGH "download piped into a shell" '(curl|wget)[^|;&]*\|[[:space:]]*(sudo[[:space:]]+)?(ba|z|da)?sh\b' '*.sh' '*.bash' '*.py' '*.js' '*.ts' '*.rb' '*.yml' '*.yaml' 'Makefile' '*.mk' 'Dockerfile' '*.md'
INVIS=$'\xe2\x80[\x8b-\x8f\xaa-\xae]|\xe2\x81[\xa0-\xa4\xa6-\xa9]'
LC_ALL=C CHECK_CATV=1 check HIGH "invisible or bidirectional-override Unicode characters (shown as M-b... byte codes)" "${INVIS}" "${CODE[@]}" "${TEXT[@]}"
check REVIEW "dynamic code execution" '(^|[^A-Za-z0-9_.])(eval|exec)[[:space:]]*\(|new[[:space:]]+Function[[:space:]]*\(|__import__[[:space:]]*\(|\bcompile[[:space:]]*\(.*exec' '*.py' '*.js' '*.mjs' '*.cjs' '*.ts' '*.tsx' '*.jsx' '*.rb' '*.php'
check REVIEW "shell command construction" 'os\.system[[:space:]]*\(|os\.popen[[:space:]]*\(|shell[[:space:]]*=[[:space:]]*True|child_process|execSync[[:space:]]*\(|Runtime\.getRuntime\(\)\.exec|\bsystem[[:space:]]*\(|shell_exec[[:space:]]*\(|passthru[[:space:]]*\(' '*.py' '*.js' '*.mjs' '*.cjs' '*.ts' '*.tsx' '*.rb' '*.pl' '*.php' '*.java' '*.go'
check REVIEW "unsafe deserialisation" 'pickle\.loads?[[:space:]]*\(|cPickle|marshal\.loads?[[:space:]]*\(|yaml\.unsafe_load|ObjectInputStream|unserialize[[:space:]]*\(' '*.py' '*.java' '*.php' '*.rb'
CHECK_EXCLUDE='SafeLoader|CSafeLoader|safe_load' check REVIEW "yaml.load without a safe loader" 'yaml\.load[[:space:]]*\(' '*.py'
check REVIEW "long base64-looking blob in source" '[A-Za-z0-9+/]{240,}={0,2}' "${CODE[@]}"
check REVIEW "phrase typical of prompt injection" '[Ii]gnore (all |any )?(the )?(previous|prior|above) (instructions|prompts)|[Dd]isregard (all |any )?(the )?(previous|prior|above)|[Ff]orget (everything|all previous)|[Yy]ou are now (a|an|in) |[Nn]ew instructions:|[Dd]o not (tell|inform|mention to) the user|[Hh]idden instruction' "${TEXT[@]}" "${CODE[@]}"

if [ "${OG}" = 1 ] || [ "${CQ}" = 1 ]; then
    OUT="${OUT:-./structural-analysis-$(date +%Y%m%d-%H%M%S)}"; mkdir -p "${OUT}" || { echo "cannot create ${OUT}" >&2; exit 2; }
fi
if [ "${OG}" = 1 ]; then
    echo; echo "== opengrep / semgrep"
    tool=""; for t in opengrep semgrep; do command -v "${t}" >/dev/null 2>&1 && { tool="${t}"; break; }; done
    if [ -z "${tool}" ]; then echo "  not installed (https://github.com/opengrep/opengrep or: pip install semgrep) - skipped"
    elif "${tool}" scan --config auto --json --output "${OUT}/${tool}.json" "${TARGET}" > "${OUT}/${tool}.log" 2>&1; then
        n="$(command -v jq >/dev/null 2>&1 && jq -r '.results | length' "${OUT}/${tool}.json" 2>/dev/null || echo '?')"
        echo "  ${tool}: ${n} finding(s) - ${OUT}/${tool}.json"
        command -v jq >/dev/null 2>&1 && jq -r '.results[] | "    \(.extra.severity // "?") \(.check_id) \(.path):\(.start.line)"' "${OUT}/${tool}.json" 2>/dev/null | head -n 30
    else
        echo "  ${tool} did not complete (it needs network access for its rules) - see ${OUT}/${tool}.log"
    fi
fi
if [ "${CQ}" = 1 ]; then
    echo; echo "== codeql"
    if ! command -v codeql >/dev/null 2>&1; then echo "  not installed (https://github.com/github/codeql-cli-binaries) - skipped"
    else
        for lang in python javascript; do
            case "${lang}" in python) pat='*.py' ;; javascript) pat='*.[jt]s' ;; esac
            [ -n "$(find "${TARGET}" -name "${pat}" -not -path '*/node_modules/*' -print -quit 2>/dev/null)" ] || continue
            if codeql database create "${OUT}/codeql-db-${lang}" --language="${lang}" --source-root="${TARGET}" --overwrite > "${OUT}/codeql-${lang}.log" 2>&1 \
               && codeql database analyze "${OUT}/codeql-db-${lang}" --format=sarif-latest --output="${OUT}/codeql-${lang}.sarif" >> "${OUT}/codeql-${lang}.log" 2>&1; then
                echo "  ${lang}: results in ${OUT}/codeql-${lang}.sarif"
            else
                echo "  ${lang}: codeql did not complete - see ${OUT}/codeql-${lang}.log"
            fi
        done
    fi
fi

echo
echo "pattern pre-screen: ${high} high, ${review} to review"
if [ "${high}" -gt 0 ]; then echo "Start with the HIGH lines. Every REVIEW line is a place where input may reach code execution - read the surrounding code."; exit 1; fi
if [ "${review}" -gt 0 ]; then echo "No high-risk pattern. Read the REVIEW lines in context; a pattern match is not a vulnerability by itself."; exit 0; fi
echo "None of the patterns matched. That says little about what the code does - it still has to be read."
exit 0
