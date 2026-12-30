#!/usr/bin/env bash
# lib/common.sh - shared foundation for every PROJ-MK-ULTRA script
#
# Provides: paths, config loading/saving, logging, status output, safe
# prompts (never block or guess when there is no terminal), device-name
# helpers that are correct for sdX / nvmeXnY / mmcblkX / LUKS / LVM, and an
# install manifest so uninstall can reverse exactly what install did.
#
# Source it; do not execute it.

[ -n "${MK_COMMON_LOADED:-}" ] && return 0
MK_COMMON_LOADED=1

# ---------------------------------------------------------------- paths ---
MK_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MK_ROOT="$(cd "${MK_LIB_DIR}/.." && pwd)"          # repo checkout or /opt/mkultra
MK_PREFIX="${MK_PREFIX:-/opt/mkultra}"              # installed location
MK_ETC="${MK_ETC:-/etc/mkultra}"
MK_STATE="${MK_STATE:-/var/lib/mkultra}"
MK_LOG_DIR="${MK_LOG_DIR:-/var/log/mkultra}"
MK_RUN="${MK_RUN:-/run/mkultra}"
MK_SYSFS="${MK_SYSFS:-/sys/fs/multikernel}"
MK_VERSION="2.0.0"

# Config file resolution: explicit override > installed system config.
# There is deliberately no fallback to a config shipped with the repo: it
# would hand another machine's PCI slots and memory sizes to this one.
# Is the configuration in use the system one? Only that one may publish the
# shared boot menu: mkultra-launch.service always starts with it, so entries
# written from a --conf file would boot settings the service never reads.
mk_conf_is_system() {
    [ "$(readlink -m "${MK_CONF}")" = "$(readlink -m "${MK_ETC}/mkultra.conf")" ]
}

mk_conf_path() {
    if [ -n "${MKULTRA_CONF:-}" ]; then echo "${MKULTRA_CONF}"; return; fi
    echo "${MK_ETC}/mkultra.conf"
}
MK_CONF="$(mk_conf_path)"

# --------------------------------------------------------------- output ---
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RED=$'\033[0;31m'; C_GRN=$'\033[0;32m'; C_YLW=$'\033[1;33m'
    C_BLU=$'\033[0;34m'; C_CYN=$'\033[0;36m'; C_BLD=$'\033[1m'; C_OFF=$'\033[0m'
else
    C_RED=""; C_GRN=""; C_YLW=""; C_BLU=""; C_CYN=""; C_BLD=""; C_OFF=""
fi
# Legacy names used by older scripts
RED="${C_RED}"; GREEN="${C_GRN}"; YELLOW="${C_YLW}"; BLUE="${C_BLU}"
CYAN="${C_CYN}"; BOLD="${C_BLD}"; NC="${C_OFF}"

mk_ok()   { echo "  ${C_GRN}✓${C_OFF} $*"; }
mk_warn() { echo "  ${C_YLW}⚠${C_OFF} $*" >&2; }
mk_err()  { echo "  ${C_RED}✗${C_OFF} $*" >&2; }
mk_info() { echo "  ${C_BLU}→${C_OFF} $*"; }
mk_step() { echo; echo "${C_BLD}== $* ==${C_OFF}"; }
mk_die()  { mk_err "$*"; mk_log ERROR "$*"; exit 1; }

# show_status OK|WARN|ERROR|INFO|STEP "msg" - legacy-compatible
show_status() {
    case "$1" in
        OK) mk_ok "$2" ;; WARN) mk_warn "$2" ;; ERROR) mk_err "$2" ;;
        STEP) mk_step "$2" ;; *) mk_info "$2" ;;
    esac
}

mk_log() {
    local level="$1"; shift
    local line
    line="[$(date '+%Y-%m-%d %H:%M:%S')] [${level}] $*"
    if [ -w "${MK_LOG_DIR}" ] || mkdir -p -m 0750 "${MK_LOG_DIR}" 2>/dev/null; then
        echo "${line}" >> "${MK_LOG_DIR}/mkultra.log" 2>/dev/null || true
    fi
    command -v logger >/dev/null 2>&1 && logger -t mkultra "${level}: $*" 2>/dev/null || true
}

# ------------------------------------------------------------ execution ---
# MK_DRY_RUN=1: print state-changing commands instead of running them.
mk_run() {
    if [ "${MK_DRY_RUN:-0}" = "1" ]; then
        echo "  ${C_CYN}[dry-run]${C_OFF} $*"
        return 0
    fi
    mk_log CMD "$*"
    "$@"
}

mk_require_root() {
    [ "$(id -u)" -eq 0 ] || mk_die "must run as root (sudo)"
}

mk_have() { command -v "$1" >/dev/null 2>&1; }

mk_is_tty() { [ -t 0 ] && [ -t 1 ]; }

# mk_confirm "question" [default y|n]  -> 0 yes / 1 no
# Without a terminal it never blocks: returns the default, or yes only when
# MK_ASSUME_YES=1 (non-destructive answers only - see mk_confirm_typed).
mk_confirm() {
    local q="$1" def="${2:-n}" ans
    if ! mk_is_tty; then
        [ "${MK_ASSUME_YES:-0}" = "1" ] && return 0
        [ "${def}" = "y" ]
        return
    fi
    local hint="[y/N]"; [ "${def}" = "y" ] && hint="[Y/n]"
    read -r -p "  ${q} ${hint} " ans
    ans="${ans:-${def}}"
    [[ "${ans}" =~ ^[Yy] ]]
}

# mk_confirm_typed WORD "explanation" -> 0 only if the user types WORD.
# Destructive steps use this. Non-interactively it succeeds ONLY when
# MK_CONFIRM_TOKEN equals WORD exactly (an explicit, per-target opt-in).
mk_confirm_typed() {
    local word="$1" why="$2" ans
    # The installer collects the typed word in its own dialog and passes it
    # down; it only ever matches the one target it was typed for.
    [ -n "${MK_CONFIRM_TOKEN:-}" ] && [ "${MK_CONFIRM_TOKEN}" = "${word}" ] && return 0
    if ! mk_is_tty; then
        mk_err "${why} - needs a terminal (or MK_CONFIRM_TOKEN=${word})"
        return 1
    fi
    echo "  ${C_YLW}${why}${C_OFF}"
    read -r -p "  Type ${C_BLD}${word}${C_OFF} to continue, anything else cancels: " ans
    [ "${ans}" = "${word}" ]
}

# --------------------------------------------------------------- config ---
# Defaults: only machine-independent values. Hardware values (CPUs, memory,
# devices, disks) have NO defaults - they come from detection + the
# installer, so nothing silently inherits another machine's layout.
mk_config_defaults() {
    : "${CONFIG_VERSION:=2}"
    : "${INSTANCE_NAME:=agent}"
    : "${CHILD_CPUS:=}"                 # logical CPU list, e.g. "4-15"
    : "${CHILD_MEMORY:=}"               # e.g. 16G
    : "${MOVABLECORE:=}"                # "" = not used, e.g. 24G
    : "${CHILD_DEVICES:=}"              # kerf --devices list (names or PCI BDFs)
    : "${CHILD_CMDLINE_EXTRA:=}"
    : "${CHILD_KERNEL_PATH:=}"          # "" = auto (multikernel kernel)
    : "${CHILD_INITRD_PATH:=}"          # "" = generated child initramfs
    # ram (full OS in memory, no disk) | disk (one of its own) | initramfs (busybox
    # only). A disk is never assumed: without a recorded one the child is in memory.
    [ "${CHILD_ROOT_MODE:-disk}" != disk ] || [ -n "${CHILD_DISK:-}${CHILD_ROOT_DEVICE:-}${CHILD_ROOT_UUID:-}${CHILD_ROOT_PARTUUID:-}" ] || CHILD_ROOT_MODE=ram
    : "${CHILD_ROOT_MODE:=disk}"
    : "${CHILD_BUILD_VERSION:=0}"       # recorded by the child OS build: MK_CHILD_BUILD_VERSION then
    : "${CHILD_BUILT_FOR:=}"            # and the devices it has drivers and firmware for
    : "${CHILD_SCREEN_WAIT:=90}"        # seconds the child has to light the screen it was given
    : "${SMOKE_CMDLINE_EXTRA:=}"        # extra kernel options for the smoke-test child (debugging)
    : "${POOL_HEADROOM_MB:=128}"        # the pool is reserved this much larger than the child's memory
    : "${CHILD_NVIDIA:=auto}"           # NVIDIA driver in the child: auto (when an NVIDIA GPU is handed over) | true | false
    : "${CHILD_NVIDIA_BUILT:=}"         # version built into the current child image (recorded by the build)
    : "${CHILD_RAMROOT_MIB:=0}"         # unpacked size of the in-memory root, recorded by the build
    : "${CHILD_DISK:=}"                 # by-id path of the whole child disk
    : "${CHILD_BOOT_DEVICE:=}"
    : "${CHILD_ROOT_DEVICE:=}"
    : "${CHILD_DATA_DEVICE:=}"
    : "${CHILD_ROOT_PARTUUID:=}"
    : "${CHILD_ROOT_UUID:=}"
    : "${CHILD_INITRD_BUILDER:=minimal}"
    : "${DEVICE_UNBIND_FIRST:=false}"
    : "${KERNEL_TRACK:=pinned}"         # pinned | latest
    : "${CHILD_DISTRO:=auto}"           # auto | arch | debian | fedora
    : "${CHILD_ROOT_FS:=ext4}"
    : "${CHILD_DATA_FS:=ext4}"
    : "${CHILD_ROOT_SIZE:=20G}"
    : "${CHILD_BOOT_SIZE:=512M}"
    : "${HOST_KERNEL_VERSION:=}"        # multikernel kver used for the boot entries
    : "${KERNEL_SRC:=/opt/multikernel/linux}"
    : "${KERNEL_PINNED_COMMIT:=af74898a6646}" # upstream tag v7.0-mk6
    : "${KERNEL_BASE_CONFIG:=running}"  # running | defconfig
    : "${KERNEL_BUILD_JOBS:=auto}"
    : "${KERNEL_MENUCONFIG:=false}"
    : "${KERF_VERSION:=}"               # recorded by the installer
    : "${KERF_PINNED_RELEASE:=0.6.0}"   # the kerf release that goes with KERNEL_PINNED_COMMIT
    : "${KERF_VERSION_PIN:=}"           # force a PyPI version, e.g. 0.5.0
    : "${BOOT_DEFAULT_ENTRY:=unchanged}" # unchanged | host | agent | pick | preset:NAME
    : "${BOOT_PICK_TIMEOUT:=15}"        # "choose at boot": seconds before the default is used (0 = wait)
    : "${BOOT_PICK_DEFAULT:=saved}"     # "choose at boot" default: saved | host | preset:NAME
    : "${AUTOLAUNCH_TIMEOUT:=120}"
    : "${AUTOLAUNCH_MAX_FAILURES:=2}"
    : "${MODULE_SIGNING_ENFORCE:=false}"
    : "${WATCHER_ENABLE:=true}"
    : "${WATCH_INTERVAL:=5}"
    : "${AUDIT_TIMER_ENABLE:=true}"
    : "${AUTO_DESTROY_ON_DETECTION:=true}"
    : "${AUTO_RELAUNCH_AFTER_DESTROY:=false}"
    : "${PRESERVE_ON_AUTO_DESTROY:=false}"  # mounting a just-compromised child's fs on the host is a risk
    : "${CHILD_LOCKDOWN:=integrity}"        # integrity | confidentiality | none
    : "${CHILD_AGENT_SUDO:=false}"
    : "${ALLOW_DEVICES_WITHOUT_IOMMU:=false}"
    : "${CONSOLE_LOG_MAX_MB:=64}"
    : "${AUTO_UPDATE_MAINSTREAM:=false}"
    : "${AUTO_UPDATE_MULTIKERNEL:=false}"
    : "${AUTO_SYNC_CHILD:=false}"
    : "${CHILD_SANDBOX:=}"                  # on | off, recorded by the child OS build ("" = built before there was one)
    : "${CHILD_AUDIT_WAIT:=120}"            # seconds a launch waits for the child's sandbox audit
    : "${MODEL_ENDPOINT:=}"                 # "" | child | http://127.0.0.1:PORT | unix:/path (mkultra endpoint)
    : "${MODEL_NAMES:=}"
    : "${RESULTS_SAVE:=true}"           # save the results of a child in memory when it ends
    : "${RESULTS_DIR:=}"                # "" = mkultra-results in the home folder of RESULTS_USER
    : "${RESULTS_USER:=}"               # who gets them (the installer: who ran it); "" = who calls sudo, else only root can read them, in MK_STATE/results
    : "${FETCH_MAX_MB:=1024}"
    : "${BTRFS_SNAPSHOT_ENABLE:=false}"
    : "${BTRFS_SNAPSHOT_KEEP:=5}"
    : "${HOST_TAINT_ALLOW_MODULES:=}"       # signed out-of-tree host modules allowed under sig_enforce (e.g. "nvidia nvidia_modeset nvidia_drm nvidia_uvm")
}

# Refuse to source a config another user could have written (it runs as root).
mk_conf_trusted() {
    local f="$1" owner perm
    [ -f "${f}" ] || return 1
    owner=$(stat -c %u "${f}" 2>/dev/null || echo 1)
    perm=$(stat -c %a "${f}" 2>/dev/null || echo 777)
    [ "${owner}" = "0" ] || [ "${owner}" = "$(id -u)" ] || return 1
    [ $(( 8#${perm} & 8#022 )) -eq 0 ]
}

mk_load_config() {
    local f="${1:-${MK_CONF}}"
    if [ -f "${f}" ]; then
        mk_conf_trusted "${f}" || mk_die "refusing ${f}: not owned by root or group/world-writable"
        # shellcheck disable=SC1090
        . "${f}"
        MK_CONF_HAS_CHILD_DEVICES=0
        grep -q '^CHILD_DEVICES=' "${f}" 2>/dev/null && MK_CONF_HAS_CHILD_DEVICES=1
    fi
    mk_legacy_config_map
    mk_config_defaults
}

# Map v1 keys (proj-mk-ultra.conf) onto v2 names so old configs keep working.
mk_legacy_config_map() {
    if [ -z "${CHILD_MEMORY:-}" ] && [ -n "${CHILD_MEMORY_SIZE:-}" ]; then CHILD_MEMORY="${CHILD_MEMORY_SIZE}"; fi
    if [ -z "${CHILD_CPUS:-}" ] && [ -n "${CHILD_CPU_MASK:-}" ]; then
        CHILD_CPUS="$(mk_mask_to_list "${CHILD_CPU_MASK}" "$(mk_cpu_possible_max)")"
    fi
    # a CHILD_DEVICES line in the config - even an empty one - is the
    # operator's choice ("no devices"); the v1 list only fills in when the
    # v2 key was never written
    if [ -z "${CHILD_DEVICES:-}" ] && [ "${MK_CONF_HAS_CHILD_DEVICES:-0}" != 1 ] && [ -n "${PASSTHROUGH_PCI_DEVICES:-}" ]; then
        local s out=""
        for s in ${PASSTHROUGH_PCI_DEVICES}; do out+="$(mk_pci_full "${s}") "; done
        CHILD_DEVICES="${out% }"
    fi
    if [ -z "${CHILD_ROOT_FS:-}" ] && [ -n "${CORE_HOST_FILESYSTEM:-}" ]; then
        CHILD_ROOT_FS="${CORE_HOST_FILESYSTEM}"
        [ "${CHILD_LEAPFROG_FS_ENABLE:-false}" = "true" ] && CHILD_ROOT_FS="${CHILD_LEAPFROG_FS:-${CHILD_ROOT_FS}}"
        CHILD_DATA_FS="${CHILD_ROOT_FS}"
    fi
    if [ -z "${CHILD_DISK:-}" ] && [ -n "${TARGET_DISK:-}" ]; then
        case "${TARGET_DISK}" in /dev/*) CHILD_DISK="${TARGET_DISK}" ;; *) CHILD_DISK="/dev/${TARGET_DISK}" ;; esac
    fi
    return 0
}

# mk_config_set KEY VALUE [file] - atomic, preserves other lines/comments
mk_config_set() {
    if [ $# -ge 3 ]; then MK_CONF="$3" mk_config_set_many "$1" "$2" || return 1; printf -v "$1" '%s' "$2"
    else mk_config_set_many "$1" "$2"; fi
}

# mk_config_set_many KEY VALUE [KEY VALUE ...] - all keys in ONE atomic
# replacement of ${MK_CONF}: a reader (launch, autolaunch) sees either the
# old settings or the new ones, never a mix. Returns 1 (file untouched)
# when the new file could not be written.
mk_config_set_many() {
    local f="${MK_CONF}" tmp key val i n=$# args=("$@") lines="" keys=" " fd="" rc=0
    [ $(( n % 2 )) -eq 0 ] && [ "${n}" -ge 2 ] || mk_die "mk_config_set_many: KEY VALUE pairs expected"
    for (( i=0; i<n; i+=2 )); do
        key="${args[i]}"; val="${args[i+1]}"
        [[ "${key}" =~ ^[A-Z][A-Z0-9_]*$ ]] || mk_die "invalid config key: ${key}"
        # one KEY="value" line per key: a newline in the value would become a
        # second line that root later sources as code
        case "${val}" in *[[:cntrl:]]*) mk_die "config value for ${key} contains control characters - refusing" ;; esac
        val="${val//\\/\\\\}"; val="${val//\"/\\\"}"; val="${val//\$/\\\$}"; val="${val//\`/\\\`}"
        lines+="${key}=\"${val}\""$'\n'; keys+="${key} "
    done
    if [ "${MK_DRY_RUN:-0}" = 1 ] && [ "${MK_DRY_RUN_CONFIG:-0}" = 1 ]; then echo "  [dry-run] set${keys}in ${f}"; return 0; fi
    mkdir -p "$(dirname "${f}")" || { mk_err "cannot create $(dirname "${f}")"; return 1; }
    # one writer at a time: another one's change must not be lost
    if mk_have flock && exec {fd}< "$(dirname "${f}")"; then
        flock -w 60 "${fd}" || { exec {fd}<&-; mk_err "another command is still writing ${f} - nothing was changed"; return 1; }
    fi
    _mk_config_write || rc=1
    [ -z "${fd}" ] || exec {fd}<&-
    [ "${rc}" = 0 ] || return 1
    for (( i=0; i<n; i+=2 )); do printf -v "${args[i]}" '%s' "${args[i+1]}"; done
    return 0
}
# the part of mk_config_set_many that reads and writes, with its variables
_mk_config_write() {
    [ -f "${f}" ] || { : > "${f}" && chmod 0644 "${f}"; } || { mk_err "cannot write ${f}"; return 1; }
    tmp="$(mktemp "${f}.XXXXXX")" || { mk_err "cannot write ${f}"; return 1; }
    # lines passed via the environment: awk -v would interpret the escapes
    MK_CFG_LINES="${lines}" MK_CFG_KEYS="${keys}" awk '
        BEGIN { n = split(ENVIRON["MK_CFG_LINES"], L, "\n"); for (i = 1; i <= n; i++) if (L[i] != "") { k = L[i]; sub(/=.*/, "", k); want[k] = L[i]; order[++m] = k } }
        { k = $0; if (k ~ /^[A-Z][A-Z0-9_]*=/) { sub(/=.*/, "", k); if (k in want) { if (!(k in done)) { print want[k]; done[k] = 1 }; next } } print }
        END { for (i = 1; i <= m; i++) if (!(order[i] in done)) { print want[order[i]]; done[order[i]] = 1 } }' "${f}" > "${tmp}" \
        && chmod 0644 "${tmp}" && mv -f "${tmp}" "${f}" || { rm -f "${tmp}"; mk_err "could not save to ${f} - nothing was changed"; return 1; }
}

# The editor works on a copy: what another command wrote meanwhile (a model
# that was withdrawn, say) must not come back with an older version of the file.
mk_config_edit() {
    local dir fd="" rc=0
    [ -f "${MK_CONF}" ] || mk_die "${MK_CONF} not found - run: sudo bash ./install"
    dir="$(mktemp -d "${MK_CONF}.edit.XXXXXX")" && cp "${MK_CONF}" "${dir}/before" && cp "${MK_CONF}" "${dir}/mkultra.conf" || mk_die "cannot write next to ${MK_CONF}"
    "${EDITOR:-vi}" "${dir}/mkultra.conf" || { rm -rf "${dir}"; mk_err "the editor ended with an error - nothing was changed"; return 1; }
    if cmp -s "${dir}/before" "${dir}/mkultra.conf"; then rm -rf "${dir}"; mk_info "nothing was changed"; return 0; fi
    if mk_have flock && exec {fd}< "$(dirname "${MK_CONF}")"; then flock -w 60 "${fd}" || rc=1; fi
    if [ "${rc}" = 0 ] && cmp -s "${dir}/before" "${MK_CONF}"; then
        chmod 0644 "${dir}/mkultra.conf" && mv -f "${dir}/mkultra.conf" "${MK_CONF}" || rc=1
    else rc=1; fi
    [ -z "${fd}" ] || exec {fd}<&-
    [ "${rc}" = 0 ] || { mk_err "another command changed ${MK_CONF} meanwhile - nothing was saved. Your version: ${dir}/mkultra.conf"; return 1; }
    rm -rf "${dir}"
}

mk_config_get() {
    local key="$1" f="${2:-${MK_CONF}}"
    [[ "${key}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    [ -f "${f}" ] || return 1
    mk_conf_trusted "${f}" || return 1
    (
        # shellcheck disable=SC1090
        . "${f}" 2>/dev/null
        printf '%s\n' "${!key:-}"
    )
}

# ----------------------------------------------------------------- sizes ---
# Accepts 512M, 16G, 16GB, 16GiB, 1T, bare bytes. Prints bytes.
mk_size_bytes() {
    local s="${1^^}" n
    s="${s%IB}"; s="${s%B}"
    n="${s%[KMGT]}"
    # at most 15 digits, and never more than 2^50 bytes (1 PiB): sizes come
    # from boot parameters and presets, and bash arithmetic wraps silently on
    # overflow (a huge number could come out as a small, "valid" size)
    [[ "${n}" =~ ^[0-9]{1,15}$ ]] || { echo 0; return 1; }
    n=$(( 10#${n} ))
    local shift=0
    case "${s}" in *K) shift=10 ;; *M) shift=20 ;; *G) shift=30 ;; *T) shift=40 ;; esac
    [ "${n}" -le $(( (1 << 50) >> shift )) ] || { echo 0; return 1; }
    echo $(( n << shift ))
}
mk_size_mib() { echo $(( $(mk_size_bytes "$1") / 1048576 )); }
mk_size_gib() { echo $(( $(mk_size_bytes "$1") / 1073741824 )); }
# kerf takes "8GB" style sizes; emit whole GB when exact, else MB.
mk_size_kerf() {
    local b; b=$(mk_size_bytes "$1")
    if [ $(( b % 1073741824 )) -eq 0 ]; then echo "$(( b / 1073741824 ))GB"
    else echo "$(( b / 1048576 ))MB"; fi
}

# ------------------------------------------------------------------ CPUs ---
mk_cpu_possible_max() {
    local r; r=$(cat /sys/devices/system/cpu/possible 2>/dev/null || echo 0)
    echo $(( ${r##*-} + 1 ))
}

# CPUs this machine has (logical ids, sorted, space-separated): the scan's
# cpu-map (written before any CPU was parked in a pool, so it still lists
# CPUs a running pool holds) plus the CPUs online now. Empty when unknown.
mk_cpus_known() {
    local map="${MK_STATE}/cpu-map" out=""
    [ -s "${map}" ] && out="$(awk '$1 ~ /^[0-9]+$/ {print $1}' "${map}" | tr '\n' ' ')"
    out+=" $(mk_list_expand "${DET_CPU_ONLINE:-}" 2>/dev/null) $(mk_list_expand "$(cat "${MK_CPU_ONLINE_FILE:-/sys/devices/system/cpu/online}" 2>/dev/null)" 2>/dev/null)"
    # shellcheck disable=SC2086
    [ -n "${out// /}" ] && printf '%s\n' ${out} | sort -nu | tr '\n' ' ' | sed 's/ $//'
    return 0
}

# "0-3,8,10-11" -> "0 1 2 3 8 10 11"
mk_list_expand() {
    local spec="$1" part a b out="" parts
    spec="${spec// /,}"
    # no machine has CPU numbers this large: refuse them before a range like
    # 4-999999 is expanded one number at a time (boot parameters end up here)
    local n
    for n in ${spec//[-,]/ }; do
        [[ "${n}" =~ ^[0-9]{1,5}$ ]] && [ "${n}" -le "${MK_CPU_ID_MAX:-8191}" ] || return 1
    done
    IFS=',' read -r -a parts <<< "${spec}"
    for part in "${parts[@]}"; do
        [ -n "${part}" ] || continue
        if [[ "${part}" == *-* ]]; then
            a="${part%-*}"; b="${part#*-}"
            [[ "${a}" =~ ^[0-9]+$ && "${b}" =~ ^[0-9]+$ ]] || return 1
            [ "${a}" -le "${b}" ] || return 1   # 9-8: malformed, not empty
            while [ "${a}" -le "${b}" ]; do out+="${a} "; a=$((a + 1)); done
        else
            [[ "${part}" =~ ^[0-9]+$ ]] || return 1
            out+="${part} "
        fi
    done
    echo "${out% }"
}

# "0 1 2 3 8 10 11" -> "0-3,8,10-11" (input need not be sorted)
mk_list_compress() {
    local sorted out="" start="" prev="" n
    sorted=$(tr ' ,' '\n\n' <<< "$*" | grep -E '^[0-9]+$' | sort -n | uniq || true)
    for n in ${sorted}; do
        if [ -z "${start}" ]; then start="${n}"; prev="${n}"; continue; fi
        if [ "${n}" -eq $(( prev + 1 )) ]; then prev="${n}"; continue; fi
        if [ "${start}" = "${prev}" ]; then out+="${start},"; else out+="${start}-${prev},"; fi
        start="${n}"; prev="${n}"
    done
    if [ -n "${start}" ]; then
        if [ "${start}" = "${prev}" ]; then out+="${start}"; else out+="${start}-${prev}"; fi
    fi
    echo "${out%,}"
}

# Hex mask (any width, e.g. 0xFFFFFFFFFFF0) -> "4-43" style list, capped at max CPUs
mk_mask_to_list() {
    local mask="${1#0x}" max="${2:-4096}" i=0 out="" d v bit
    mask="${mask#0X}"
    local k
    for (( k=${#mask}-1; k>=0; k-- )); do
        d="${mask:k:1}"; v=$(( 16#${d} ))
        for bit in 0 1 2 3; do
            [ $(( (v >> bit) & 1 )) -eq 1 ] && [ "${i}" -lt "${max}" ] && out+="${i} "
            i=$((i + 1))
        done
    done
    mk_list_compress "${out}"
}

# --------------------------------------------------------------- devices ---
# Partition N of a disk: sda->sda1, nvme0n1->nvme0n1p1, mmcblk0->mmcblk0p1
mk_part_path() {
    local disk="$1" n="$2" base
    disk="$(readlink -f "${disk}")"
    base="$(basename "${disk}")"
    case "${base}" in
        *[0-9]) echo "/dev/${base}p${n}" ;;
        *)      echo "/dev/${base}${n}" ;;
    esac
}

# Every whole disk underneath a block device (handles partitions, LUKS,
# LVM, md): /dev/mapper/root -> nvme0n1
mk_disks_under() {
    local dev="$1"
    lsblk -snro NAME,TYPE "${dev}" 2>/dev/null | awk '$2=="disk"{print $1}' | sort -u
}

# The disk(s) holding the running root filesystem
mk_root_disks() {
    local src d
    src=$(findmnt -nvo SOURCE / 2>/dev/null)
    case "${src}" in
        /dev/*) mk_disks_under "${src}" ;;
        *)
            # btrfs multi-device / zfs etc: fall back to every device backing /
            local uuid; uuid=$(findmnt -nro UUID / 2>/dev/null)
            [ -n "${uuid}" ] && for d in /dev/disk/by-uuid/"${uuid}"; do mk_disks_under "$(readlink -f "${d}")"; done
            ;;
    esac
}

# Does this block device (or anything stacked on it: partitions, LUKS, LVM)
# carry a mounted filesystem or active swap? MOUNTPOINT (singular) exists
# in every lsblk version; the plural column is newer.
mk_disk_in_use() { lsblk -nro MOUNTPOINT "$1" 2>/dev/null | grep -q .; }

# Every whole disk the HOST is using right now: anything mounted or swapped
# on (through any stack), every member of a mounted multi-device btrfs, and
# the root disks. Handing one of these (or its controller) to the child, or
# wiping it, would take a filesystem out from under the host.
mk_host_disks() {
    local d n
    {
        mk_root_disks
        for d in $(lsblk -dnro NAME 2>/dev/null); do
            mk_disk_in_use "/dev/${d}" && echo "${d}"
        done
        for n in /sys/fs/btrfs/*/devices/*; do
            [ -e "${n}" ] && [ -b "/dev/$(basename "${n}")" ] && mk_disks_under "/dev/$(basename "${n}")"
        done
    } | awk 'NF' | sort -u
}

# Stable /dev/disk/by-id path for a device (falls back to /dev/NAME)
mk_byid() {
    local dev link best=""
    dev="$(readlink -f "$1")"
    for link in /dev/disk/by-id/*; do
        [ -e "${link}" ] || continue
        [ "$(readlink -f "${link}")" = "${dev}" ] || continue
        case "$(basename "${link}")" in
            wwn-*|nvme-eui.*) [ -z "${best}" ] && best="${link}" ;;
            *) best="${link}"; break ;;
        esac
    done
    echo "${best:-${dev}}"
}

# 01:00.0 -> 0000:01:00.0 ; already-full and non-PCI names pass through
# A PCI address is domain:bus:device.function. The domain is usually 0000
# but NOT always four digits: devices behind Intel VMD (most recent Intel
# laptops put their NVMe drives there) live in domain 10000, Hyper-V and
# some servers use other long domains.
MK_PCI_RE='[0-9a-f]{4,8}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]'
mk_is_pci() { [[ "$1" =~ ^[0-9a-fA-F]{4,8}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-7]$ ]]; }
mk_pci_full() {
    if mk_is_pci "$1"; then echo "$1"; return 0; fi
    case "$1" in
        [0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F].[0-7]) echo "0000:$1" ;;
        *) echo "$1" ;;
    esac
}

# Every PCI function on the way from the root of the machine to a block
# device: the disk's own controller, and each bridge or VMD controller it
# sits behind. Handing ANY of them to a child takes the disk with it.
mk_pci_path_of_dev() { # block-device-name -> "pci pci ..." (may be empty)
    local name="$1" p out="" ctrl
    p="$(readlink -f "/sys/class/block/${name}/device" 2>/dev/null || true)"
    out="$(grep -oE "${MK_PCI_RE}" <<< "${p}" | tr '\n' ' ' || true)"
    if [ -z "${out// /}" ] && [[ "${name}" =~ ^(nvme[0-9]+)n[0-9]+ ]]; then
        ctrl="${BASH_REMATCH[1]}"
        p="$(readlink -f "/sys/class/nvme/${ctrl}" 2>/dev/null || true)"
        out="$(grep -oE "${MK_PCI_RE}" <<< "${p}" | tr '\n' ' ' || true)"
    fi
    echo "${out% }"
}
# Is PCI function $1 on the path to disk $2, or in the same IOMMU group as a
# function on that path (a group can only be handed over as a whole)?
mk_pci_carries_disk() { # pci disk-name
    local pci="$1" disk="$2" c g gp
    g="$(basename "$(readlink -f "/sys/bus/pci/devices/${pci}/iommu_group" 2>/dev/null)" 2>/dev/null || true)"
    for c in $(mk_pci_path_of_dev "${disk}"); do
        [ "${c}" = "${pci}" ] && return 0
        [ -n "${g}" ] || continue
        gp="$(basename "$(readlink -f "/sys/bus/pci/devices/${c}/iommu_group" 2>/dev/null)" 2>/dev/null || true)"
        [ "${gp}" = "${g}" ] && return 0
    done
    return 1
}

# PCI function that owns a block/net device name (nvme0n1, sdb, enp9s0)
mk_pci_of_dev() {
    local name="$1" p
    local re="${MK_PCI_RE}" out ctrl
    for p in "/sys/class/block/${name}/device" "/sys/class/net/${name}/device"; do
        [ -e "${p}" ] || continue
        out=$(readlink -f "${p}" | grep -oE "${re}" | tail -1 || true)
        # NVMe with native multipath: the namespace hangs off a virtual
        # subsystem node; the controller (nvme0 of nvme0n1) has the PCI parent
        if [ -z "${out}" ] && [[ "${name}" =~ ^(nvme[0-9]+)n[0-9]+ ]]; then
            ctrl="${BASH_REMATCH[1]}"
            [ -e "/sys/class/nvme/${ctrl}" ] && out=$(readlink -f "/sys/class/nvme/${ctrl}" | grep -oE "${re}" | tail -1 || true)
        fi
        [ -n "${out}" ] || return 1
        echo "${out}"
        return 0
    done
    return 1
}

mk_iommu_group_of() {
    local pci link; pci="$(mk_pci_full "$1")"
    link="${MK_SYSROOT:-}/sys/bus/pci/devices/${pci}/iommu_group"
    [ -e "${link}" ] || return 0
    basename "$(readlink -f "${link}")"
}

# ------------------------------------------------- untrusted child files ---
# Once a child has run, EVERYTHING on its disk is attacker-controlled,
# including symlinks. A host tool given "${R}/lib/modules" follows a symlink
# planted there to a HOST path (as root). mk_child_path resolves a path the
# way a chroot would - absolute links restart at the child root, ".." never
# climbs above it - so the result is always inside ROOT.
mk_child_path() { # ROOT /path/inside/child -> real path under ROOT
    local root="${1%/}" rest="${2#/}" cur="" comp target hops=0
    while [ -n "${rest}" ]; do
        comp="${rest%%/*}"
        if [ "${rest}" = "${comp}" ]; then rest=""; else rest="${rest#*/}"; fi
        case "${comp}" in ""|.) continue ;; ..) cur="${cur%/*}"; continue ;; esac
        if [ -L "${root}${cur}/${comp}" ]; then
            hops=$((hops + 1)); [ "${hops}" -gt 40 ] && return 1
            target="$(readlink "${root}${cur}/${comp}")"
            case "${target}" in
                /*) cur=""; rest="${target#/}${rest:+/${rest}}" ;;
                *)  rest="${target}${rest:+/${rest}}" ;;
            esac
            continue
        fi
        cur="${cur}/${comp}"
    done
    echo "${root}${cur}"
}

# Mount a child partition on the host. The partition may have been written
# by a child that has run, so: only the filesystem type we created it with
# (an attacker must not get to pick which of the host kernel's filesystem
# parsers reads their image), always nosuid,nodev.
mk_child_mount() { # device expected-fs mountpoint [extra-options]
    local dev="$1" want="$2" mnt="$3" extra="${4:-}" have
    have=$(blkid -s TYPE -o value "${dev}" 2>/dev/null || true)
    case "${want}" in ext4|btrfs|xfs|f2fs|vfat) ;; *) mk_err "unsupported child filesystem '${want}'"; return 1 ;; esac
    if [ "${have}" != "${want}" ]; then
        mk_err "${dev} holds '${have:-no filesystem}', expected ${want} - refusing to mount it on the host"
        return 1
    fi
    mount -t "${want}" -o "nosuid,nodev${extra:+,${extra}}" "${dev}" "${mnt}"
}

# Copy SRC to DEST for OWNER (a user name; "" = root), never following or
# replacing anything already at DEST. With an OWNER the copy is made AS
# that user, so a link planted at a predictable name in their home only
# ever reaches files that user could write anyway.
mk_deliver_file() { # SRC OWNER DEST
    local src="$1" owner="$2" dest="$3"
    [ -f "${src}" ] || return 1
    if [ -n "${owner}" ]; then
        mk_have runuser || return 1
        runuser -u "${owner}" -- sh -c '[ ! -e "$1" ] && [ ! -L "$1" ] && umask 077 && set -C && cat > "$1"' _ "${dest}" < "${src}" 2>/dev/null
    else
        [ ! -e "${dest}" ] && [ ! -L "${dest}" ] || return 1
        ( umask 077; set -C; cat > "${dest}" ) < "${src}" 2>/dev/null
    fi
}

# Is a device mounted anywhere? (by-id paths are symlinks: compare the real node)
mk_dev_mounted() { findmnt -rn -S "$(readlink -f "$1")" >/dev/null 2>&1; }

# Set a password in a child root WITHOUT chroot (which would load the
# child's libraries and PAM modules as host root): hash on the host, edit
# the shadow file as data at a path resolved inside ROOT.
# The two accounts never share a password: an agent that learns its own must
# not thereby become root, because root in the child can attack the child
# kernel, which is the isolation boundary.
#   agent (default)  sets agent's password and LOCKS root - also on a child
#                    from before this rule, where both had the same one
#   root             sets root's own password; refused when it is agent's
mk_child_set_password() { # ROOT [agent|root]  (password on stdin)
    local root="$1" who="${2:-agent}" pw hash sh cur salt
    mk_have openssl || { mk_err "openssl is needed to hash the password"; return 1; }
    IFS= read -r pw || true
    [ -n "${pw}" ] || { mk_err "empty password"; return 1; }
    if [ "${who}" = root ]; then
        sh="$(mk_child_path "${root}" /etc/shadow)" && [ -f "${sh}" ] && [ ! -L "${sh}" ] || { mk_err "cannot read the child's /etc/shadow"; return 1; }
        cur="$(awk -F: '$1=="agent"{print $2; exit}' "${sh}")"
        case "${cur}" in
            ''|'!'*|'*'*) ;;
            '$6$'*) salt="$(cut -d'$' -f3 <<< "${cur}")"
                    # a rounds= field, or a salt openssl would not take as is: not written by us
                    [[ "${salt}" =~ ^[A-Za-z0-9./]{1,16}$ ]] || { mk_err "cannot compare with the agent's password - set that one first: sudo mkultra child-passwd"; return 1; }
                    [ "$(printf '%s\n' "${pw}" | openssl passwd -6 -salt "${salt}" -stdin)" != "${cur}" ] || { mk_err "that is the agent's password - root needs a different one"; return 1; } ;;
            *) mk_err "cannot compare with the agent's password - set that one first: sudo mkultra child-passwd"; return 1 ;;
        esac
    fi
    hash="$(printf '%s\n' "${pw}" | openssl passwd -6 -stdin)" || return 1
    [ -n "${hash}" ] || { mk_err "hashing the password failed"; return 1; }
    if [ "${who}" = root ]; then _mk_child_shadow_field "${root}" "${hash}" root
    else _mk_child_shadow_field "${root}" '!' root && _mk_child_shadow_field "${root}" "${hash}" agent; fi
}
# No password: make sure neither account can log in (Arch ships root with an
# EMPTY password field, which would be a password-less root console).
mk_child_lock_passwords() { _mk_child_shadow_field "$1" '!' root && _mk_child_shadow_field "$1" '!' agent; }
_mk_child_shadow_field() { # ROOT VALUE USER - set USER's password field
    local root="$1" sh tmp
    sh="$(mk_child_path "${root}" /etc/shadow)" || { mk_err "cannot resolve the child's /etc/shadow"; return 1; }
    [ -f "${sh}" ] && [ ! -L "${sh}" ] || { mk_err "the child's /etc/shadow is missing or not a regular file"; return 1; }
    tmp="$(mktemp "${sh}.XXXXXX")" || return 1
    MK_PW_FIELD="$2" MK_PW_USER="$3" awk -F: 'BEGIN{OFS=":"} $1==ENVIRON["MK_PW_USER"]{$2=ENVIRON["MK_PW_FIELD"]} {print}' "${sh}" > "${tmp}" \
        && chmod 0600 "${tmp}" && { chown --reference="${sh}" "${tmp}" 2>/dev/null || true; } && mv -f "${tmp}" "${sh}" \
        || { rm -f "${tmp}"; return 1; }
}

# Does the kernel log contain a line matching this ERE? (Not "dmesg | grep
# -q": with pipefail, grep leaving early kills dmesg and the pipeline then
# counts as failed although the line was found.)
mk_dmesg_has() { [ -n "$(dmesg 2>/dev/null | grep -E -m1 -- "$1" || true)" ]; }
MK_RE_POOL_LEAK='leaking its [0-9]+ byte pool|never parked, keeping its memory|keeping its PCI devices, a CPU of it is still on'

# rm -rf for our own state directories only: the path must look like ours
mk_rm_own_dir() {
    local d="${1%/}"
    case "${d}" in
        ""|/|/etc|/var|/var/lib|/var/log|/run|/opt|/usr|/boot|/home|/root) mk_err "refusing to remove '${1}'"; return 1 ;;
        *mkultra*) [ -e "${d}" ] || return 0; mk_run rm -rf -- "${d}" ;;
        *) mk_err "refusing to remove '${1}' (not a PROJ-MK-ULTRA directory)"; return 1 ;;
    esac
}

mk_mkfs() { # fs device label [uuid-to-keep]
    local u="${4:-}"
    case "$1" in
        ext4)  mk_run mkfs.ext4 -F -q ${u:+-U "${u}"} -L "$3" "$2" ;;
        btrfs) mk_run mkfs.btrfs -f -q ${u:+-U "${u}"} -L "$3" "$2" ;;
        xfs)   mk_run mkfs.xfs -f -q ${u:+-m "uuid=${u}"} -L "$3" "$2" ;;
        f2fs)  mk_run mkfs.f2fs -f -q ${u:+-U "${u}"} -l "$3" "$2" ;;
        *)     mk_err "unsupported filesystem: $1"; return 1 ;;
    esac
}

# Code that runs as root from systemd units and package hooks must not be
# writable by anyone but root.
mk_tree_trusted() {
    local bad
    # the whole tree (scripts source each other across directories, and the
    # venv holds kerf, which runs as root too); only .git is skipped
    bad=$(find "${MK_ROOT}" -path "${MK_ROOT}/.git" -prune -o \
            \( ! -user root -o -perm /022 \) ! -type l -print -quit 2>/dev/null)
    [ -z "${bad}" ] || { mk_err "refusing to run as a service: ${bad} is not root-owned or is group/world-writable (reinstall: sudo bash ./install)"; return 1; }
}

# -------------------------------------------------------------- manifest ---
# Everything install writes is recorded; uninstall replays it in reverse.
MK_MANIFEST="${MK_STATE}/install.manifest"
mk_manifest() {   # mk_manifest file|dir|unit|backup|bootentry <path> [extra]
    mkdir -p "${MK_STATE}"
    grep -qxF "$*" "${MK_MANIFEST}" 2>/dev/null || echo "$*" >> "${MK_MANIFEST}"
}

# Back up a file before modifying it (once per file per install)
mk_backup() {
    local f="$1" dst
    [ -e "${f}" ] || return 0
    [ "${MK_DRY_RUN:-0}" = "1" ] && return 0
    dst="${MK_STATE}/backups${f}.orig"
    [ -e "${dst}" ] && return 0
    mkdir -p "$(dirname "${dst}")"
    cp -a "${f}" "${dst}"
    mk_manifest backup "${f}" "${dst}"
}

# Write a file from stdin, recording it in the manifest
mk_write_file() {
    local f="$1" mode="${2:-0644}"
    [ "${MK_DRY_RUN:-0}" = "1" ] && { echo "  [dry-run] write ${f}"; cat > /dev/null; return 0; }
    [ -e "${f}" ] && ! grep -q "^file ${f}\$" "${MK_MANIFEST}" 2>/dev/null && mk_backup "${f}"
    mkdir -p "$(dirname "${f}")"
    # atomic: boot entries and unit files must never be left half-written
    local tmp
    tmp="$(mktemp "${f}.XXXXXX")" || { cat > /dev/null; mk_err "cannot write ${f}"; return 1; }
    cat > "${tmp}" && chmod "${mode}" "${tmp}" && mv -f "${tmp}" "${f}" || { rm -f "${tmp}"; mk_err "cannot write ${f}"; return 1; }
    mk_manifest file "${f}"
}
