#!/usr/bin/env bash
# lib/backend.sh - multikernel instance lifecycle, driven through kerf
#
# Why kerf: the multikernel tree boots a spawn kernel via kexec_file_load
# into an instance created from the resource pool. The upstream userspace
# (kerf, https://github.com/multikernel/kerf) does exactly that:
#     kerf init   --cpus --memory [--devices]   resource pool (host -> pool)
#     kerf create NAME --cpus --memory           instance from the pool
#     kerf load   NAME --kernel --initrd --cmdline   kexec_file_load
#     kerf start  NAME [--console]               boot it
#     kerf kill [--force] / unload / delete      tear down
#     kerf init --cpus=none --memory=none        return everything to host
# The v1 scripts skipped `load` and guessed control-file words instead; that
# is why no child ever booted. Everything below goes through mk_kerf.

[ -n "${MK_BACKEND_LOADED:-}" ] && return 0
MK_BACKEND_LOADED=1

MK_KERF_LOG="${MK_LOG_DIR}/kerf.log"
MK_POOL_ENV="${MK_RUN}/pool.env"

# ------------------------------------------------------------------ kerf ---
mk_kerf_bin() {
    local k
    for k in "${DET_KERF:-}" "$(command -v kerf 2>/dev/null)" /usr/local/bin/kerf /root/.local/bin/kerf "${MK_PREFIX}/venv/bin/kerf"; do
        [ -n "${k}" ] && [ -x "${k}" ] && { echo "${k}"; return 0; }
    done
    return 1
}

# mk_kerf ARGS... - run kerf, tee output to the kerf log, keep it for errors
MK_KERF_LAST_OUT=""
mk_kerf() {
    local k rc
    k=$(mk_kerf_bin) || mk_die "kerf is not installed - run 'sudo ./install' (or: pip install kerf-multikernel)"
    mkdir -p "${MK_LOG_DIR}"
    echo "[$(date '+%F %T')] kerf $*" >> "${MK_KERF_LOG}"
    if [ "${MK_DRY_RUN:-0}" = "1" ]; then echo "  [dry-run] kerf $*"; return 0; fi
    MK_KERF_LAST_OUT=$("${k}" "$@" 2>&1); rc=$?
    [ -n "${MK_KERF_LAST_OUT}" ] && echo "${MK_KERF_LAST_OUT}" >> "${MK_KERF_LOG}"
    echo "  rc=${rc}" >> "${MK_KERF_LOG}"
    [ "${MK_VERBOSE:-0}" = "1" ] && [ -n "${MK_KERF_LAST_OUT}" ] && echo "${MK_KERF_LAST_OUT}" | sed 's/^/    kerf: /'
    return ${rc}
}

# Print the last kerf output and recent kernel messages after a failure
mk_kerf_explain() {
    mk_err "$1"
    [ -n "${MK_KERF_LAST_OUT}" ] && echo "${MK_KERF_LAST_OUT}" | tail -15 | sed 's/^/      kerf: /' >&2
    dmesg 2>/dev/null | grep -iE 'multikernel|kexec|mk_|baseline|pool|overlay' | tail -8 | sed 's/^/      dmesg: /' >&2
    mk_log ERROR "$1 :: ${MK_KERF_LAST_OUT//$'\n'/ | }"
}

# ------------------------------------------------------------- sysfs/fs ---
mk_mount_sysfs() {
    mountpoint -q "${MK_SYSFS}" 2>/dev/null && return 0
    mkdir -p "${MK_SYSFS}" 2>/dev/null || true
    mk_run mount -t multikernel none "${MK_SYSFS}" 2>/dev/null || \
        mk_die "cannot mount the multikernel filesystem - is this the multikernel kernel? (uname -r: $(uname -r))"
}

mk_instance_exists() { [ -d "${MK_SYSFS}/instances/$1" ]; }
# always lower-case, one word (the kernel prints e.g. "active")
mk_instance_status() {
    local st
    st=$(cat "${MK_SYSFS}/instances/$1/status" 2>/dev/null) || { echo absent; return 0; }
    st="${st,,}"; st="${st%%[[:space:]]*}"
    echo "${st:-absent}"
}
mk_name_ok() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$ ]]; }
mk_instance_id() { cat "${MK_SYSFS}/instances/$1/id" 2>/dev/null; }
mk_instances() { local d; for d in "${MK_SYSFS}"/instances/*; do [ -d "${d}" ] && basename "${d}"; done; }

# --------------------------------------------------------------- CPU ids ---
# kerf --cpus takes physical CPU ids (x86: APIC ids, see upstream docs).
# Translate a logical list using the cpu-map captured by the scanner BEFORE
# any CPU was parked (parked CPUs vanish from /proc/cpuinfo).
# KERF_CPU_IDS=logical passes logical numbers through unchanged.
mk_cpus_physical() {
    local list="$1" out="" c a map="${MK_STATE}/cpu-map"
    if [ "${KERF_CPU_IDS:-apic}" = "logical" ]; then mk_list_compress "$(mk_list_expand "${list}")"; return 0; fi
    for c in $(mk_list_expand "${list}") ; do
        a=""
        [ -s "${map}" ] && a=$(awk -v c="${c}" '$1==c{print $2; exit}' "${map}")
        [ -z "${a}" ] && a=$(awk -v c="${c}" '/^processor/{p=$3} /^apicid/{ if (p==c) {print $3; exit} }' /proc/cpuinfo)
        [ -n "${a}" ] || { mk_err "no physical id known for logical CPU ${c} (run 'mkultra detect' before the pool is applied)"; return 1; }
        out+="${a} "
    done
    mk_list_compress "${out}"
}

# --------------------------------------------------------------- devices ---
# CHILD_DEVICES entries: PCI addresses, /dev paths or kernel names
# (nvme1n1, enp9s0). They are resolved at launch time into PCI addresses.
# kerf identifies a pool device by PCI address only ("host names such as
# nvme0n1 are probe-order artifacts"); a disk name means its nearest PCI
# ancestor - the NVMe controller, or the USB/SATA controller a disk hangs
# off. Resolving here makes that explicit, stable across sdX renames, and
# lets the safety checks see exactly what leaves the host.
#
# A disk that the pool already holds is gone from the host (its controller
# is bound to the lease driver, so /dev/disk/by-id/... no longer exists).
# The path -> PCI mapping is therefore remembered when it resolves, and
# reused ONLY while that PCI function is still held by the lease driver.
MK_LEASE_DRIVER="mk_pciback"
_mk_devmap() { echo "${MK_STATE}/device-pci.map"; }
_mk_devmap_put() { # path pci
    local f; f="$(_mk_devmap)"
    [ "${MK_DRY_RUN:-0}" = 1 ] && return 0
    [ "${MK_DEVMAP_READONLY:-0}" = 1 ] && return 0   # mkultra launch --check: look, don't record
    mkdir -p "${MK_STATE}" 2>/dev/null || return 0
    { grep -v "^$1 " "${f}" 2>/dev/null || true; echo "$1 $2"; } > "${f}.tmp" 2>/dev/null && mv -f "${f}.tmp" "${f}" 2>/dev/null || true
}
_mk_devmap_get() { # path -> pci, only if the lease driver holds it now
    local pci drv
    pci=$(awk -v p="$1" '$1==p{print $2; exit}' "$(_mk_devmap)" 2>/dev/null)
    mk_is_pci "${pci}" || return 1
    drv=$(basename "$(readlink -f "/sys/bus/pci/devices/${pci}/driver" 2>/dev/null)" 2>/dev/null)
    [ "${drv}" = "${MK_LEASE_DRIVER}" ] || return 1
    echo "${pci}"
}

# Everything the agent instance gets: CHILD_DEVICES plus, for a disk-rooted
# child, the controller of its disk (kept out of CHILD_DEVICES so that
# re-running the installer's device step can never drop it).
mk_child_devices() {
    local out="${CHILD_DEVICES:-}"
    # one launch with a different device set (mkultra launch --no-devices /
    # --devices "..."): the saved configuration is not changed
    [ -n "${MK_LAUNCH_DEVICES+x}" ] && out="${MK_LAUNCH_DEVICES}"
    if [ "${CHILD_ROOT_MODE:-ram}" = disk ] && [ -n "${CHILD_DISK:-}" ]; then
        case " ${out} " in *" ${CHILD_DISK} "*) ;; *) out+=" ${CHILD_DISK}" ;; esac
    fi
    echo "${out# }"
}

mk_devices_resolve() {
    local d n pk pci out="" i -
    set -f      # list words are names, never patterns
    for d in $1; do
        case "${d}" in
            /dev/*) # at boot the by-id links can lag behind this service
                    for (( i=0; i<${MK_DEVICE_WAIT:-0}; i++ )); do [ -e "${d}" ] && break; sleep 1; done
                    if [ ! -e "${d}" ]; then
                        if pci="$(_mk_devmap_get "${d}")"; then out+="${pci} "; continue; fi
                        mk_err "configured device ${d} is not present (is the child disk plugged in?)"; return 1
                    fi
                    n="$(basename "$(readlink -f "${d}")")"
                    # a partition or disk -> its whole-disk name -> PCI function
                    pk="$(lsblk -dno PKNAME "/dev/${n}" 2>/dev/null | head -1 || true)"; n="${pk:-${n}}"
                    pci="$(mk_pci_of_dev "${n}" 2>/dev/null || true)"
                    [ -n "${pci}" ] && _mk_devmap_put "${d}" "${pci}"
                    out+="${pci:-${n}} " ;;
            [0-9a-fA-F]*:*) out+="$(mk_pci_full "${d}" | tr 'A-F' 'a-f') " ;;
            *) pci="$(mk_pci_of_dev "${d}" 2>/dev/null || true)"; out+="${pci:-${d}} " ;;
        esac
    done
    # everything below is interpolated into commands: accept exact PCI
    # addresses only
    for d in ${out}; do
        mk_is_pci "${d}" || { mk_err "device '${d}' did not resolve to a PCI address - refusing"; return 1; }
    done
    echo "${out}" | tr ' ' '\n' | awk 'NF && !seen[$0]++' | tr '\n' ' ' | sed 's/ $//'
    return 0
}

# What the scan says the host loses with a PCI function (keyboard,
# boot-display, default-network, host-root-disk), from detect.env.
mk_device_holds() { # pci -> comma list (empty when nothing or unknown)
    grep -h "^$1|" <<< "${DET_GPUS:-}"$'\n'"${DET_NICS:-}"$'\n'"${DET_USB_CONTROLLERS:-}"$'\n'"${DET_STORAGE_CONTROLLERS:-}" 2>/dev/null | head -1 | cut -d'|' -f4
}
# A host needs one way in while the child runs: its network adapter (SSH)
# or its own keyboard and screen. Handing over the network adapter together
# with the keyboard or the display leaves none - the only way back is the
# power button.
mk_devices_lockout() { # "pci pci ..." -> prints the reason and returns 0 when the set locks the host out
    local d h net="" local_io=""
    for d in $1; do
        h="$(mk_device_holds "${d}")"
        [[ "${h}" == *default-network* ]] && net+="${d} "
        [[ "${h}" == *keyboard* || "${h}" == *boot-display* ]] && local_io+="${d} "
    done
    [ -n "${net}" ] && [ -n "${local_io}" ] || return 1
    echo "the host's network adapter (${net% }) AND its keyboard/display (${local_io% }) would all go to the child: no SSH, no keyboard, no screen"
}
# Devices the host cannot give away under any setting: anything that
# carries a disk the host is using. Prints the remaining list on stdout and
# what was dropped on stderr.
mk_devices_sanitize() { # "dev dev ..."
    local d rd keep="" hostdisks drop
    hostdisks="$(mk_host_disks | tr '\n' ' ')"
    for d in $1; do
        drop=""
        if mk_is_pci "${d}"; then
            for rd in ${hostdisks}; do
                if [ "$(mk_pci_of_dev "${rd}" 2>/dev/null)" = "${d}" ] || mk_pci_carries_disk "${d}" "${rd}"; then drop="${rd}"; break; fi
            done
        fi
        if [ -n "${drop}" ]; then mk_warn "removed ${d} from the child's devices: it carries (or can only move together with) the host's own disk /dev/${drop}"
        else keep+="${d} "; fi
    done
    echo "${keep% }"
}

# ------------------------------------------- what the host can give away ---
_mk_dev() { echo "${MK_SYSROOT:-}/sys/bus/pci/devices/$1"; }
_mk_dev_class() { cat "$(_mk_dev "$1")/class" 2>/dev/null; }
_mk_dev_driver() { [ ! -e "$(_mk_dev "$1")/driver" ] || basename "$(readlink -f "$(_mk_dev "$1")/driver")"; }
# the others in its IOMMU group that the host uses; one without a driver of the
# host does no DMA and may stay, a bridge always does
_mk_dev_group() {
    local p
    for p in $(ls "$(_mk_dev "$1")/iommu_group/devices" 2>/dev/null); do
        [ "${p}" != "$1" ] || continue
        case "$(_mk_dev_class "${p}")" in 0x0600*|0x0604*) continue ;; esac
        case "$(_mk_dev_driver "${p}")" in ''|pcieport|"${MK_LEASE_DRIVER}") continue ;; esac
        echo "${p}"
    done
}
mk_is_gpu() { [[ "$(_mk_dev_class "$1")" == 0x03* ]]; }

# mk_devices_usable "pci pci ..." - the part of a device list that can go to a
# child, on stdout; what stays and why, on stderr. A selection of "everything"
# is a fair wish: what the host needs for itself is left out of it, so that a
# machine whose only disk is the host's own can launch with all the rest.
#   - the controller of a disk the host runs from
#   - the network adapter the host is reached through, when its screen or
#     keyboard goes: one way in has to stay
#   - a device whose IOMMU group holds a network adapter that is not given
#     away: a group moves as a whole. Other members of a group are added.
#   - a device the IOMMU does not confine, while it confines others
mk_devices_usable() {
    local d p list="" out="" iommu
    iommu="$(ls "${MK_SYSROOT:-}/sys/kernel/iommu_groups" 2>/dev/null | head -1)"
    for d in $1; do
        if [ ! -e "$(_mk_dev "${d}")" ]; then
            # named for this launch: not something to pass over
            [ -z "${MK_LAUNCH_DEVICES+x}" ] || { mk_err "${d} is not in this machine"; return 1; }
            mk_warn "${d} is not in this machine any more - left out"; continue
        fi
        case "$(_mk_dev_class "${d}")" in 0x0600*|0x0604*) mk_info "${d} is a bridge - it stays with the host" >&2; continue ;; esac
        if [ -n "${iommu}" ] && [ ! -e "$(_mk_dev "${d}")/iommu_group" ] && [ "${ALLOW_DEVICES_WITHOUT_IOMMU:-false}" != true ]; then
            mk_warn "${d} stays with the host: the IOMMU does not confine it, so the child could reach all host memory through it"; continue
        fi
        list+="${d} "
    done
    list="$(mk_devices_sanitize "${list}")"
    if mk_devices_lockout "${list}" >/dev/null && [ "${ALLOW_HOST_LOCKOUT:-false}" != true ]; then
        for d in ${list}; do
            if [[ "$(mk_device_holds "${d}")" == *default-network* ]]; then
                mk_warn "network adapter ${d} stays with the host: it is the way in while the child has the screen or the keyboard"
            else out+="${d} "; fi
        done
        list="${out% }"
    fi
    # groups first lose what cannot go, then gain what has to come along
    out=""
    for d in ${list}; do
        for p in $(_mk_dev_group "${d}"); do
            case " ${list} " in *" ${p} "*) continue ;; esac
            case "$(_mk_dev_class "${p}")" in 0x02*)
                mk_warn "${d} stays with the host: the IOMMU can only move it together with network adapter ${p}"; continue 2 ;;
            esac
        done
        out+="${d} "
    done
    list="${out% }"
    for d in ${list}; do
        for p in $(_mk_dev_group "${d}"); do
            case " ${list} " in *" ${p} "*) continue ;; esac
            mk_info "${p} goes with ${d}: the IOMMU can only move them together" >&2
            list+=" ${p}"
        done
    done
    echo "${list}"
}

# The graphics cards that show the host's picture: those with a monitor. Of
# one whose driver cannot tell, the firmware's choice counts.
mk_screen_gpus() {
    local s p known=" " out=""
    for s in "${MK_SYSROOT:-}"/sys/class/drm/card*-*/status; do
        p="$(readlink -f "$(dirname "${s}")" | grep -oE "${MK_PCI_RE}" | tail -1)"
        [ -n "${p}" ] || continue
        case "$(cat "${s}" 2>/dev/null)" in
            connected) out+="${p} " ;;
            disconnected) known+="${p} " ;;
        esac
    done
    for s in "${MK_SYSROOT:-}"/sys/bus/pci/devices/*; do
        p="$(basename "${s}")"
        case "${known}" in *" ${p} "*) continue ;; esac
        [ "$(cat "${s}/boot_vga" 2>/dev/null)" = 1 ] && [ "$(_mk_dev_driver "${p}")" != "${MK_LEASE_DRIVER}" ] && out+="${p} "
    done
    tr ' ' '\n' <<< "${out}" | awk 'NF && !seen[$0]++' | tr '\n' ' ' | sed 's/ $//'
}
# those of them that are in a device list
mk_screens_in() { # "pci pci ..."
    local d out=""
    for d in $(mk_screen_gpus); do case " $1 " in *" ${d} "*) out+="${d} " ;; esac; done
    echo "${out% }"
}
# does the child get a keyboard with these devices? (only what the scan saw)
mk_keyboard_in() { # "pci pci ..."
    local d
    for d in $1; do [[ "$(mk_device_holds "${d}")" == *keyboard* ]] && return 0; done
    return 1
}

# ------------------------------------------- handing the screen over ---
# A graphics card cannot leave the host while a desktop draws on it: the
# driver waits for, or trips over, the programs that hold it open. So the
# desktop is closed first, and started again when the card is back. What was
# closed is written down before anything is.
MK_HANDOVER="${MK_RUN}/handover"
_mk_char_exists() {
    if [ -n "${MK_SYSROOT:-}" ]; then [ -e "${MK_SYSROOT}$1" ]
    else [ -c "$1" ]; fi
}
mk_handover_nodes() { # "pci pci ..." -> the device nodes of their graphics, compute and sound
    local d f n v bdf g other sel_bdfs=" "
    for d in $1; do sel_bdfs+="$(mk_pci_full "${d}" | tr 'A-F' 'a-f') "; done
    for d in $1; do
        find "$(readlink -f "$(_mk_dev "${d}")")" \( -path '*/drm/*' -o -path '*/sound/*' -o -path '*/graphics/*' -o -path '*/video4linux/*' \) -name uevent 2>/dev/null \
            | while read -r f; do n="$(sed -n 's/^DEVNAME=//p' "${f}")"; [ -z "${n}" ] || echo "/dev/${n#/dev/}"; done
        if mk_is_gpu "${d}"; then
            v="$(cat "$(_mk_dev "${d}")/vendor" 2>/dev/null)"
            if [ "${v}" = 0x1002 ] && _mk_char_exists /dev/kfd; then
                other=""
                for g in "${MK_SYSROOT:-}"/sys/bus/pci/devices/*; do
                    [ -d "${g}" ] || continue
                    [ "$(cat "${g}/vendor" 2>/dev/null)" = 0x1002 ] || continue
                    mk_is_gpu "$(basename "${g}")" || continue
                    case "${sel_bdfs}" in *" $(basename "${g}" | tr 'A-F' 'a-f') "*) ;; *) other=1; break ;; esac
                done
                [ -n "${other}" ] || echo /dev/kfd
            fi
            if [ "${v}" = 0x10de ]; then
                bdf="$(mk_pci_full "${d}" | tr 'A-F' 'a-f')"
                n="$(awk -F: '/^Device Minor:/{gsub(/[[:space:]]/, "", $2); print $2}' "${MK_SYSROOT:-}/proc/driver/nvidia/gpus/${bdf}/information" 2>/dev/null)"
                if [[ "${n}" =~ ^[0-9]+$ ]] && _mk_char_exists "/dev/nvidia${n}"; then
                    echo "/dev/nvidia${n}"
                fi
            fi
        fi
    done | sort -u
}
mk_handover_users() { # NODES -> PIDs that hold one open, without this program and its parents
    local n args=() p own=" 1 "
    for n in $1; do args+=(-o -lname "${n}"); done
    [ "${#args[@]}" -gt 0 ] || return 0
    p=$$
    while [ "${p:-0}" -gt 1 ]; do own+="${p} "; p="$(awk '/^PPid:/{print $2}' "/proc/${p}/status" 2>/dev/null)"; done
    find /proc/[0-9]*/fd -maxdepth 1 -type l \( "${args[@]:1}" \) 2>/dev/null | cut -d/ -f3 | sort -un \
        | while read -r p; do case "${own}" in *" ${p} "*) ;; *) echo "${p}" ;; esac; done
}
_mk_fb_pci() { # platform-fb-dir -> owning PCI BDF if sysfs exposes one
    local dir="$1" real l base
    real="$(readlink -f "${dir}" 2>/dev/null || true)"
    if [[ "${real}" =~ /([0-9a-fA-F]{4}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-9a-fA-F])/ ]]; then
        echo "${BASH_REMATCH[1],,}"; return 0
    fi
    for l in "${dir}"/supplier:pci:*; do
        [ -e "${l}" ] || continue
        base="$(basename "${l}")"
        base="${base#supplier:pci:}"
        if [[ "${base}" =~ ^[0-9a-fA-F]{4}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-9a-fA-F]$ ]]; then
            echo "${base,,}"; return 0
        fi
    done
    if [ -e "${dir}/device" ]; then
        real="$(readlink -f "${dir}/device" 2>/dev/null || true)"
        if [[ "${real}" =~ /([0-9a-fA-F]{4}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-9a-fA-F])(/|$) ]]; then
            echo "${BASH_REMATCH[1],,}"; return 0
        fi
    fi
    return 1
}
# A card without a driver of its own shows the firmware's picture, which the
# host would go on writing to: DRIVER/DEVICE of what draws it. On modern
# kernels simple-framebuffer / efi-framebuffer live under /sys/bus/platform.
mk_firmware_screens() { # "pci pci ..."
    local d s fbdir owner sel_gpus=" " has_boot_gpu=""
    {
        for d in $1; do
            if mk_is_gpu "${d}"; then
                sel_gpus+="$(mk_pci_full "${d}" | tr 'A-F' 'a-f') "
                [ "$(cat "$(_mk_dev "${d}")/boot_vga" 2>/dev/null)" = 1 ] && has_boot_gpu=1
            fi
            for s in "$(_mk_dev "${d}")"/{simple-framebuffer,efi-framebuffer,vesa-framebuffer}.*/driver; do
                [ -e "${s}" ] && echo "$(basename "$(readlink -f "${s}")")/$(basename "$(dirname "${s}")")"
            done
        done
        if [ "${sel_gpus}" != " " ]; then
            for s in "${MK_SYSROOT:-}"/sys/bus/platform/devices/{simple-framebuffer,efi-framebuffer,vesa-framebuffer}.*/driver; do
                [ -e "${s}" ] || continue
                fbdir="$(dirname "${s}")"
                if owner="$(_mk_fb_pci "${fbdir}")"; then
                    [[ "${sel_gpus}" == *" ${owner} "* ]] || continue
                else
                    [ -n "${has_boot_gpu}" ] || continue
                fi
                echo "$(basename "$(readlink -f "${s}")")/$(basename "${fbdir}")"
            done
        fi
    } | sort -u
    return 0
}
# Bound framebuffer virtual consoles: fbcon holds a kernel DRM reference
# until unbound, which can stall GPU unbind on handover.
mk_vtcon_fb_bound() {
    local v
    for v in "${MK_SYSROOT:-}"/sys/class/vtconsole/vtcon*; do
        [ -d "${v}" ] || continue
        grep -qi 'frame buffer' "${v}/name" 2>/dev/null || continue
        [ "$(cat "${v}/bind" 2>/dev/null)" = 1 ] && basename "${v}"
    done
    return 0
}
# A keyboard that stays with the host (its USB controller cannot move without
# the host's disk or network) has to work as the way back too: until then,
# Ctrl+Alt+Del there stops the child instead of restarting the machine.
MK_SYSTEMD_RUN="${MK_SYSTEMD_RUN:-/run/systemd/system}"
mk_handover_key() { # on|off
    [ -d "${MK_SYSTEMD_RUN}" ] || return 0
    rm -f "${MK_SYSTEMD_RUN}/ctrl-alt-del.target" "${MK_SYSTEMD_RUN}/mkultra-giveback.service"
    if [ "$1" = on ]; then
        printf '%s\n' '[Unit]' 'Description=PROJ-MK-ULTRA: stop the child that has the screen' '[Service]' 'Type=oneshot' \
            "ExecStart=${MK_ROOT}/bin/mkultra stop --all" > "${MK_SYSTEMD_RUN}/mkultra-giveback.service"
        printf '%s\n' '[Unit]' 'Description=PROJ-MK-ULTRA: Ctrl+Alt+Del while a child has the screen' \
            'Wants=mkultra-giveback.service' 'StopWhenUnneeded=yes' > "${MK_SYSTEMD_RUN}/ctrl-alt-del.target"
    fi
    systemctl daemon-reload 2>/dev/null || true
}
mk_handover_begin() { # "pci pci ..."
    local nodes pids p i units="" sig=TERM u vtcons=""
    nodes="$(mk_handover_nodes "$1" | tr '\n' ' ')"
    vtcons="$(mk_vtcon_fb_bound | tr '\n' ' ' | sed 's/ $//')"
    if mk_have systemctl; then
        u="$(systemctl show -p Id --value display-manager.service 2>/dev/null)"
        # active, or this boot is about to start it (and it will find no screen)
        if systemctl is-active --quiet display-manager.service 2>/dev/null \
           || { [ "$(systemctl is-system-running 2>/dev/null)" = starting ] && [ "$(systemctl show -p LoadState --value display-manager.service 2>/dev/null)" = loaded ] && [ "$(systemctl get-default 2>/dev/null)" = graphical.target ]; }; then units+="${u} "; fi
        if [ -n "$(mk_handover_users "${nodes}")" ]; then      # an automatic login on a text console would start the desktop again
            units+="$(systemctl list-units --plain --no-legend --state=active 'getty@tty*.service' 2>/dev/null | awk '{print $1}' | tr '\n' ' ')"
        fi
    fi
    mkdir -p "${MK_RUN}"
    { echo "devices=$1"; echo "units=${units% }"; echo "firmware=$(mk_firmware_screens "$1" | tr '\n' ' ' | sed 's/ $//')"; echo "vtcons=${vtcons}"; } > "${MK_HANDOVER}" || return 1
    mk_handover_key on
    if [ -n "${units}" ]; then
        mk_info "closing the desktop (${units% })"
        # shellcheck disable=SC2086
        timeout 30 systemctl stop ${units} 2>/dev/null || true
    fi
    for (( i=0; i<30; i++ )); do
        pids="$(mk_handover_users "${nodes}" | tr '\n' ' ')"
        if [ -z "${pids// /}" ]; then
            for p in ${vtcons}; do echo 0 > "${MK_SYSROOT:-}/sys/class/vtconsole/${p}/bind" 2>/dev/null || true; done
            for p in $(mk_firmware_screens "$1"); do echo "${p#*/}" > "${MK_SYSROOT:-}/sys/bus/platform/drivers/${p%/*}/unbind" 2>/dev/null || true; done
            return 0
        fi
        [ "${i}" -lt 16 ] || sig=KILL
        for p in ${pids}; do
            # logind lets go by itself once the session is over
            [ "$(cat "/proc/${p}/comm" 2>/dev/null)" = systemd-logind ] || kill "-${sig}" "${p}" 2>/dev/null
        done
        sleep 0.5
    done
    # a sound server that keeps coming back lets go when its card disappears
    for p in $(mk_handover_users "$(tr ' ' '\n' <<< "${nodes}" | grep -v '^/dev/snd/' | tr '\n' ' ')"); do
        [ "$(cat "/proc/${p}/comm" 2>/dev/null)" = systemd-logind ] || { mk_err "process ${p} ($(cat "/proc/${p}/comm" 2>/dev/null)) does not let go of the graphics card - it stays with the host"; return 1; }
    done
    for p in ${vtcons}; do echo 0 > "${MK_SYSROOT:-}/sys/class/vtconsole/${p}/bind" 2>/dev/null || true; done
    for p in $(mk_firmware_screens "$1"); do echo "${p#*/}" > "${MK_SYSROOT:-}/sys/bus/platform/drivers/${p%/*}/unbind" 2>/dev/null || true; done
}
# The devices are back with the host (or never left): its desktop too.
mk_handover_end() {
    local units p d m firmware="" vtcons=""
    [ -f "${MK_HANDOVER}" ] || return 0
    # The firmware's picture does not survive another kernel using the card. A
    # host that ran on it (Arch's nvidia-utils keeps nouveau from loading by
    # itself) needs the real driver now, by name.
    for d in $(sed -n 's/^devices=//p' "${MK_HANDOVER}"); do
        mk_is_gpu "${d}" || continue
        for m in $(mk_gpu_driver "${d}"); do
            [ -z "$(_mk_dev_driver "${d}")" ] || break
            mk_info "loading ${m} for graphics card ${d}"; modprobe "${m}" 2>/dev/null
        done
        [ -n "$(_mk_dev_driver "${d}")" ] || firmware="$(sed -n 's/^firmware=//p' "${MK_HANDOVER}")"
    done
    for p in ${firmware}; do echo "${p#*/}" > "${MK_SYSROOT:-}/sys/bus/platform/drivers/${p%/*}/bind" 2>/dev/null || true; done
    vtcons="$(sed -n 's/^vtcons=//p' "${MK_HANDOVER}")"
    for p in ${vtcons}; do echo 1 > "${MK_SYSROOT:-}/sys/class/vtconsole/${p}/bind" 2>/dev/null || true; done
    units="$(sed -n 's/^units=//p' "${MK_HANDOVER}")"
    rm -f "${MK_HANDOVER}"
    mk_handover_key off
    [ -n "${units}" ] || return 0
    mk_have udevadm && udevadm settle --timeout=15 2>/dev/null
    mk_info "starting the desktop again (${units})"
    # shellcheck disable=SC2086
    { systemctl reset-failed ${units}; systemctl --no-block start ${units}; } 2>/dev/null || true
}
# No child is left: a screen that was handed over goes back to the host at
# once, not only when the pool is released. CPUs and memory stay in the pool.
mk_devices_home() {
    local POOL_CPUS="" POOL_PHYS="" POOL_MEMORY="" POOL_DEVICES=""
    [ -f "${MK_HANDOVER}" ] && [ -z "$(mk_instances)" ] || return 0
    # shellcheck disable=SC1090
    [ ! -f "${MK_POOL_ENV}" ] || . "${MK_POOL_ENV}" 2>/dev/null
    if [ -n "${POOL_DEVICES}" ]; then
        mk_info "giving the screen and the other devices back to the host"
        if mk_pool_apply "${POOL_CPUS}" "${POOL_MEMORY}" ""; then mk_devices_reclaim
        else mk_pool_release; return; fi            # ends the handover itself
    fi
    mk_handover_end
}

# After a handover: 0 the child shows a picture, 1 it does not
mk_child_wait_screen() { # NAME MARK
    local end line
    end=$(( $(date +%s) + ${CHILD_SCREEN_WAIT:-90} ))
    mk_info "waiting for the child to light the screen (up to ${CHILD_SCREEN_WAIT:-90}s)"
    while [ "$(date +%s)" -lt "${end}" ] && [ "$(mk_instance_status "$1")" = active ] && [ "$(mk_run_mark "$1")" = "$2" ]; do
        line="$(mk_child_status "$1" | sed -n 's/^  screen  //p' | tail -1)"
        case "${line}" in
            on\ *) mk_ok "the child shows its login on ${line#on }"; return 0 ;;
            off*)  mk_err "the child cannot light the screen: ${line#off }"; return 1 ;;
            none)  mk_err "the child does not see the graphics card"; return 1 ;;
        esac
        sleep 2
    done
    mk_err "the child has not reported a picture on the screen"
    return 1
}

# ---------------------------------------- does the child image fit? ---
# 2: with screen.py, the drivers of the handed-over devices, NVIDIA's display module
# 4: waits at its end until the host has stored the results, and pauses the
#    agent for the last copy before a stop
# 5: NVIDIA's driver starts without an interrupt line
# 6: inside.py frees port 11434 for in-child models, GPU node perms, SUSPICIOUS seccomp allowlist and git/npm guardrails
MK_CHILD_BUILD_VERSION=6
mk_child_image_misfit() { # "pci pci ..." -> the reason, and 0, when the child has to be built again for them
    local d miss=""
    case "${CHILD_ROOT_MODE:-ram}" in initramfs) return 1 ;; esac
    # the build keeps the previous image until the settings of the new one are saved
    if [ "${CHILD_ROOT_MODE:-ram}" = ram ] && [ -f "$(mk_ramroot_path "${HOST_KERNEL_VERSION:-$(uname -r)}").old" ]; then
        echo "its last build was interrupted before its settings were saved"; return 0
    fi
    # without an image the launch says how to build one
    [ -n "$1" ] || [ "${CHILD_ROOT_MODE:-ram}" != ram ] || [ -f "$(mk_ramroot_path "${HOST_KERNEL_VERSION:-$(uname -r)}")" ] || return 1
    if [ "${CHILD_ROOT_MODE:-ram}" = ram ]; then
        # /dev/disk names and the like were resolved by the caller
        for d in $1; do case " ${CHILD_BUILT_FOR:-} " in *" ${d} "*) ;; *) miss+="${d} " ;; esac; done
    fi
    if [ "${CHILD_BUILD_VERSION:-0}" -lt "${MK_CHILD_BUILD_VERSION}" ] 2>/dev/null; then
        # a child on a disk has all drivers; only the screen needs the new parts
        [ "${CHILD_ROOT_MODE:-ram}" = ram ] || { [ "${CHILD_BUILD_VERSION:-0}" -lt 2 ] && [ -n "$(mk_screens_in "$1")" ]; } || return 1
        echo "it was built by an older version, which lacks parts that this one needs"; return 0
    fi
    [ -n "${miss}" ] || return 1
    echo "it has no drivers for ${miss% }"
}
# The agent's password hash in the current in-memory image
mk_ramroot_password() {
    local img hash
    img="$(mk_ramroot_path "${HOST_KERNEL_VERSION:-$(uname -r)}")"
    [ -f "${img}" ] || return 1
    if mk_have cpio; then hash="$(gzip -dc "${img}" 2>/dev/null | cpio -i --quiet --to-stdout etc/shadow ./etc/shadow 2>/dev/null)"
    else hash="$(gzip -dc "${img}" 2>/dev/null | bsdtar -xOf - --include etc/shadow --include ./etc/shadow 2>/dev/null)"; fi
    hash="$(awk -F: '$1=="agent"{print $2; exit}' <<< "${hash}")"
    [[ "${hash}" =~ ^\$6\$[A-Za-z0-9./]{1,16}\$[A-Za-z0-9./]{60,100}$ ]] || return 1
    echo "${hash}"
}
# Can the installed kernel drive this graphics card at all? The child runs the
# same kernel, and the host needs the driver to get its picture back.
mk_gpu_driver() { # PCI -> module names, without the old framebuffer drivers
    modprobe -S "${HOST_KERNEL_VERSION:-$(uname -r)}" -R "$(cat "$(_mk_dev "$1")/modalias" 2>/dev/null)" 2>/dev/null | grep -vE 'fb$|^snd' | sort -u | tr '\n' ' ' | sed 's/ $//'
}
mk_gpus_without_driver() { # "pci pci ..."
    local d out=""
    for d in $1; do if mk_is_gpu "${d}" && [ -z "$(mk_gpu_driver "${d}")" ]; then out+="${d} "; fi; done
    echo "${out% }"
}
# A new kernel: also a child whose settings the installer may bring back (its
# marks os-was-SYSTEM-VERSION) has the modules of the one before
mk_child_was_outdated() { [ ! -f "${MK_STATE}/install.state" ] || sed -i 's/^\(os-was-[a-z]*\)-[0-9]*=done$/\1-0=done/' "${MK_STATE}/install.state"; }
# A kernel without the driver ('running-local' leaves out what was not loaded)
# gets it: the same configuration, built again on top of the last build.
mk_kernel_add_gpu() { # PCI...
    mk_warn "the kernel ${HOST_KERNEL_VERSION:-} was built without a driver for graphics card $*"
    mk_is_tty || { mk_err "add it with: sudo mkultra launch  (in a terminal)"; return 1; }
    mk_confirm "Add the driver to the kernel now (compiles for a while, then needs a restart)?" y || return 1
    bash "${MK_ROOT}/pre-install/build-multikernel.sh" --base running || { mk_err "the kernel could not be built"; return 1; }
    mk_load_config
    mk_config_set CHILD_BUILD_VERSION 0         # the child has the modules of the kernel before
    mk_child_was_outdated
    [ ! -f "${MK_BOOT_ENV}" ] || mk_boot_entries_write || mk_warn "boot entries not refreshed: sudo mkultra boot-entries refresh"
    if [ -n "$(mk_gpus_without_driver "$*")" ]; then mk_err "the new kernel still has no driver for $*"; return 1; fi
    mk_ok "the kernel has the driver now. Restart, choose 'PROJ-MK-ULTRA - host only', and run: sudo mkultra launch"
}

# mk_child_image_ready "pci pci ..." - build the child again when it does not
# fit. Not where a time limit or a dark screen would get in the way (a start at
# boot, the handover itself): there it is an error that says what to do.
mk_child_image_ready() {
    local why
    why="$(mk_child_image_misfit "$1")" || return 0
    if [ "${MK_DRY_RUN:-0}" = 1 ]; then mk_info "[dry-run] the child would be built again: ${why}"; return 0; fi
    if [ "${MK_HANDOVER_RUN:-0}" = 1 ]; then
        mk_err "the child has to be built again: ${why}. Start 'PROJ-MK-ULTRA - host only' and run: sudo mkultra launch"
        return 1
    fi
    mk_step "Building the child again (a few minutes): ${why}"
    mk_child_rebuild "$1" || { mk_err "the child could not be built again - nothing was changed on this host's screen or devices"; return 1; }
}
# mk_child_rebuild "pci pci ..." - build it again for these devices. In memory
# nothing is lost; a child on a disk loses its system partition, so ask.
mk_child_rebuild() {
    local args=(--distro "${CHILD_DISTRO:-auto}")
    if [ "${CHILD_ROOT_MODE:-ram}" = ram ]; then
        args+=(--ram)
        if mk_ramroot_password >/dev/null; then args+=(--keep-password)
        elif ! mk_is_tty; then args+=(--no-password); fi
    else
        mk_is_tty || return 1
        mk_confirm "Building it again erases the child's system partition (its /data stays). Go on?" n || return 1
    fi
    MK_CHILD_BUILD_DEVICES="$1" bash "${MK_ROOT}/pre-install/install-child-kernel.sh" "${args[@]}" || return 1
    mk_load_config
}

mk_device_preflight() {
    local devs="$1" d pci rd bad=0 peers hostdisks roots lock
    if lock="$(mk_devices_lockout "${devs}")"; then
        if [ "${ALLOW_HOST_LOCKOUT:-false}" = true ]; then mk_warn "${lock} (ALLOW_HOST_LOCKOUT=true)"
        else mk_err "${lock}. Keep either the network adapter or the keyboard and display on the host: sudo bash ./install -> Change settings -> step 6"; bad=1; fi
    fi
    hostdisks="$(mk_host_disks | tr '\n' ' ')"; roots=" $(mk_root_disks | tr '\n' ' ') "
    for d in ${devs}; do
        pci="${d}"
        mk_is_pci "${d}" || pci="$(mk_pci_of_dev "${d}" 2>/dev/null || echo "")"
        # The controller goes as a whole: every disk on it leaves the host.
        # So does everything behind a bridge or VMD controller, and every
        # function that shares an IOMMU group with the disk's path.
        for rd in ${hostdisks}; do
            if [ "${d}" = "${rd}" ] || { [ -n "${pci}" ] && { [ "$(mk_pci_of_dev "${rd}" 2>/dev/null)" = "${pci}" ] || mk_pci_carries_disk "${pci}" "${rd}"; }; }; then
                case "${roots}" in
                    *" ${rd} "*) mk_err "device ${d} carries the HOST root disk (${rd}) - refusing" ;;
                    *) mk_err "device ${d} carries /dev/${rd}, which the host has mounted (or swaps on) - unmount it or move it to another controller; refusing" ;;
                esac
                bad=1
            fi
        done
        # Without an IOMMU nothing confines the device's DMA: whoever drives
        # it can read and write ALL host memory (upstream: "a device
        # without an IOMMU is left alone: its DMA is unrestricted").
        if [ -n "${pci}" ] && [ ! -e "/sys/bus/pci/devices/${pci}/iommu_group" ]; then
            if [ "${ALLOW_DEVICES_WITHOUT_IOMMU:-false}" = true ]; then
                mk_warn "${d} has NO IOMMU protection - the child can reach all host memory through it (ALLOW_DEVICES_WITHOUT_IOMMU=true)"
            else
                mk_err "${d} is not behind an active IOMMU - handing it over would give the child access to all host memory. Enable VT-d / AMD-Vi in firmware and boot a PROJ-MK-ULTRA entry."; bad=1
            fi
        fi
        if [ -n "${pci}" ] && [ "$(cut -c1-6 "/sys/bus/pci/devices/${pci}/class" 2>/dev/null)" = 0x0604 ]; then
            mk_err "${d} is a PCI bridge - handing it over would take everything behind it; refusing"; bad=1
        fi
        if [ -n "${pci}" ] && [ -d "/sys/bus/pci/devices/${pci}" ]; then
            # shellcheck disable=SC2010
            peers=$(ls "/sys/bus/pci/devices/${pci}/iommu_group/devices" 2>/dev/null | grep -v "^${pci}\$" | tr '\n' ' ')
            [ -n "${peers}" ] && mk_info "${d} shares its IOMMU group with: ${peers}"
        fi
    done
    return ${bad}
}

# The multikernel core detaches a pooled device from its host driver
# itself; kerf does no unbinding either. Manual unbinding is therefore OFF
# by default (DEVICE_UNBIND_FIRST=true enables it for drivers that refuse
# to let go). The pooled PCI functions are always recorded so that after a
# release any left driverless can be re-probed on the host.
mk_devices_release_host() {
    local devs="$1" d drv rec="${MK_RUN}/released-devices"
    mkdir -p "${MK_RUN}"
    for d in ${devs}; do
        mk_is_pci "${d}" || continue
        drv=""
        [ -e "/sys/bus/pci/devices/${d}/driver" ] && drv=$(basename "$(readlink -f "/sys/bus/pci/devices/${d}/driver")")
        grep -q "^${d} " "${rec}" 2>/dev/null || echo "${d} ${drv:-none}" >> "${rec}"
        if [ "${DEVICE_UNBIND_FIRST:-false}" = true ] && [ -n "${drv}" ]; then
            mk_info "releasing ${d} from host driver ${drv}"
            mk_run sh -c 'printf "%s" "$1" > "/sys/bus/pci/devices/$1/driver/unbind"' _ "${d}" || mk_warn "unbind ${d} failed"
        fi
    done
}

# After the pool is released: re-probe any pooled device left without a driver
mk_devices_reclaim() {
    local rec="${MK_RUN}/released-devices" pci drv
    [ -f "${rec}" ] || return 0
    while read -r pci drv; do
        mk_is_pci "${pci}" || continue
        [ -e "/sys/bus/pci/devices/${pci}" ] || { mk_warn "${pci} is not visible to the host (some GPUs need a reboot to come back)"; continue; }
        # has a driver: either the host's again, or the pool's lease driver
        # (still pooled) - nothing to do in both cases
        [ -e "/sys/bus/pci/devices/${pci}/driver" ] && continue
        [ "${drv}" = none ] && continue
        mk_info "returning ${pci} to the host (${drv})"
        mk_run sh -c 'printf "%s" "$1" > /sys/bus/pci/drivers_probe' _ "${pci}" 2>/dev/null || \
            mk_warn "could not re-probe ${pci} - it may need a reboot (common for AMD GPUs)"
    done < "${rec}"
    # keep the record while a pool exists: its devices come back at release
    [ -f "${MK_POOL_ENV}" ] || rm -f "${rec}"
}

# ------------------------------------------------------------------ pool ---
mk_pool_current() { [ -f "${MK_POOL_ENV}" ] && cat "${MK_POOL_ENV}"; }

# mk_pool_apply CPUS MEMORY DEVICES(resolved)
# 'kerf init' is idempotent: it compares the request with the live pool and
# applies only the difference. So an early CPU+memory reservation followed
# by a launch that adds devices keeps its (hard to get) contiguous memory.
# Pool changes are serialised: the record (${MK_POOL_ENV}) and what kerf
# holds must change together, or a release racing an apply could leave a
# record for a pool that is gone.
_mk_pool_locked() { # function args...
    local rc
    mkdir -p "${MK_RUN}" 2>/dev/null || true
    if mk_have flock && [ -d "${MK_RUN}" ]; then
        ( flock -w "${MK_POOL_LOCK_WAIT:-300}" 9 || { mk_err "another mkultra command is still changing the pool - try again when it has finished"; exit 1; }
          "$@" ) 9> "${MK_RUN}/pool.lock"; rc=$?
    else "$@"; rc=$?; fi
    return "${rc}"
}
mk_pool_apply() { _mk_pool_locked _mk_pool_apply "$@"; }

# Starting and stopping children takes turns: from the look at what is there
# to the last change that follows from it. A launch gives the lock back while
# it waits for the child's audit or shows its console, and looks again after
# that (its run mark). Taken before the pool's lock and the relay's.
MK_CHILDREN_HELD=0 MK_CHILDREN_FD=""
mk_children_lock() {
    if [ "${MK_CHILDREN_HELD}" -gt 0 ]; then MK_CHILDREN_HELD=$(( MK_CHILDREN_HELD + 1 )); return 0; fi
    mkdir -p "${MK_RUN}" 2>/dev/null || true
    if [ "${MK_DRY_RUN:-0}" != 1 ] && mk_have flock && [ -d "${MK_RUN}" ]; then
        exec {MK_CHILDREN_FD}> "${MK_RUN}/children.lock" || return 1
        if ! flock -w "${MK_CHILDREN_LOCK_WAIT:-300}" "${MK_CHILDREN_FD}"; then
            exec {MK_CHILDREN_FD}>&-
            mk_err "another mkultra command is still starting or stopping a child - try again when it has finished"
            return 1
        fi
    fi
    MK_CHILDREN_HELD=1
}
mk_children_unlock() {
    [ "${MK_CHILDREN_HELD}" -gt 0 ] || return 0
    MK_CHILDREN_HELD=$(( MK_CHILDREN_HELD - 1 ))
    [ "${MK_CHILDREN_HELD}" = 0 ] && [ -n "${MK_CHILDREN_FD}" ] || return 0
    exec {MK_CHILDREN_FD}>&-
    MK_CHILDREN_FD=""
}
mk_children_locked() { # COMMAND...
    local rc=0
    mk_children_lock || return 1
    "$@" || rc=$?
    mk_children_unlock
    return "${rc}"
}
_mk_pool_apply() {
    local cpus="$1" mem="$2" devs="${3:-}" phys want
    mk_mount_sysfs
    [ -n "${cpus}" ] || { mk_err "no CPUs given for the pool"; return 1; }
    [ "$(mk_size_bytes "${mem}" 2>/dev/null || echo 0)" -ge 1048576 ] 2>/dev/null || { mk_err "invalid pool memory size '${mem}' (use e.g. 8G or 4096M)"; return 1; }
    phys=$(mk_cpus_physical "${cpus}") || return 1
    [ -n "${phys}" ] || { mk_err "CPU list '${cpus}' is empty or invalid"; return 1; }
    # the record below is sourced as root later: only plain lists and sizes
    [[ "${cpus}" =~ ^[0-9,-]+$ && "${phys}" =~ ^[0-9,-]+$ && "${mem}" =~ ^[0-9]+[A-Za-z]*$ ]] \
        || { mk_err "refusing pool values '${cpus}' / '${mem}'"; return 1; }
    local _d; for _d in ${devs}; do mk_is_pci "${_d}" || { mk_err "refusing pool device '${_d}'"; return 1; }; done
    want="POOL_CPUS=\"${cpus}\" POOL_PHYS=\"${phys}\" POOL_MEMORY=\"${mem}\" POOL_DEVICES=\"${devs}\""
    # MK_POOL_REUSE="CPUS|MEMORY": keep an existing reservation - return 2
    # (nothing done) when the live record is no longer that reservation
    if [ -n "${MK_POOL_REUSE:-}" ]; then
        local live
        live="$( [ -f "${MK_POOL_ENV}" ] && . "${MK_POOL_ENV}" 2>/dev/null && echo "${POOL_CPUS:-}|${POOL_MEMORY:-}")"
        [ "${live}" = "${MK_POOL_REUSE}" ] || return 2
    fi
    if [ -f "${MK_POOL_ENV}" ] && [ "$(cat "${MK_POOL_ENV}")" = "${want}" ]; then
        mk_ok "pool already holds CPUs ${cpus}, ${mem}${devs:+, devices ${devs}}"
        return 0
    fi
    if [ -n "${devs}" ]; then mk_device_preflight "${devs}" || return 1; mk_devices_release_host "${devs}"; fi
    # The movable zone as it is before the first pool of this boot takes
    # memory out of it: the launch ceiling (mk_launch_limits) is measured
    # against this, however the kernel accounts for pooled memory later.
    # ${MK_RUN} is a tmpfs, so the record never outlives the boot.
    if [ ! -f "${MK_POOL_ENV}" ] && [ ! -s "${MK_RUN}/zone-mib" ] && [ "${MK_DRY_RUN:-0}" != 1 ]; then
        local zmib; zmib="$(mk_movable_mib)"
        [ "${zmib:-0}" -gt 0 ] 2>/dev/null && { mkdir -p "${MK_RUN}"; echo "${zmib}" > "${MK_RUN}/zone-mib"; }
    fi
    # The pool keeps a little of its memory for itself (CPU park area,
    # bookkeeping), so an instance can never get all of it: a 4G pool
    # refuses a 4G instance. MEMORY is what instances may use; the pool is
    # reserved that much larger.
    local hr="${POOL_HEADROOM_MB:-128}"; [[ "${hr}" =~ ^[0-9]+$ ]] || hr=128
    local poolmem="$(( $(mk_size_mib "${mem}") + hr ))M"
    local args=(init "--cpus=${phys}" "--memory=$(mk_size_kerf "${poolmem}")" "--devices=$( [ -n "${devs}" ] && echo ${devs} | tr ' ' ',' || echo none)")
    mk_info "pool: kerf ${args[*]}"
    if ! mk_kerf "${args[@]}"; then
        mk_kerf_explain "kerf init failed (pool CPUs ${cpus} -> physical ${phys}, memory ${mem}${devs:+, devices ${devs}})"
        # nothing was pooled by this call: re-probe anything it left
        # driverless (devices the pool does hold keep the lease driver and
        # are skipped by the reclaim)
        mk_devices_reclaim
        return 1
    fi
    mkdir -p "${MK_RUN}"; echo "${want}" > "${MK_POOL_ENV}"
    rm -f "${MK_RUN}/pool-degraded"
    mk_ok "pool ready: CPUs ${cpus} (physical ${phys}), ${mem} for instances (+${hr}M pool overhead)${devs:+, devices ${devs}}"
}

# Does the pool recorded for this boot already contain these CPUs and at
# least this much memory?
mk_pool_covers() { # CPUS MEMORY
    local POOL_CPUS="" POOL_PHYS="" POOL_MEMORY="" POOL_DEVICES=""
    [ -f "${MK_POOL_ENV}" ] || return 1
    # shellcheck disable=SC1090
    . "${MK_POOL_ENV}" 2>/dev/null || return 1
    mk_pool_fits "${POOL_CPUS}" "${POOL_MEMORY}" "$1" "$2"
}
# mk_pool_fits POOL_CPUS POOL_MEMORY CPUS MEMORY - the same test on values
# already read (so a decision and what it acts on come from one read)
mk_pool_fits() {
    local c have
    [ -n "$3" ] && [ -n "$1" ] || return 1
    have=" $(mk_list_expand "$1") "
    for c in $(mk_list_expand "$3"); do case "${have}" in *" ${c} "*) ;; *) return 1 ;; esac; done
    [ "$(mk_size_bytes "$4" 2>/dev/null || echo 0)" -gt 0 ] && [ "$(mk_size_bytes "$2" 2>/dev/null || echo 0)" -ge "$(mk_size_bytes "$4")" ]
}

mk_pool_release() { mk_children_locked _mk_pool_locked _mk_pool_release "$@"; }
_mk_pool_release() {
    local rec=""
    mk_mount_sysfs
    mk_info "returning pooled CPUs, memory and devices to the host"
    # The record goes first: if this is interrupted, "no record" only makes
    # the next launch ask kerf again (kerf init is idempotent), whereas a
    # record for a pool that is gone would make it skip the reservation.
    [ -f "${MK_POOL_ENV}" ] && rec="$(cat "${MK_POOL_ENV}" 2>/dev/null)"
    [ "${MK_DRY_RUN:-0}" = 1 ] || rm -f "${MK_POOL_ENV}"
    mk_kerf init --cpus=none --memory=none --devices=none || {
        # still reserved: keep saying so
        [ -n "${rec}" ] && [ "${MK_DRY_RUN:-0}" != 1 ] && echo "${rec}" > "${MK_POOL_ENV}"
        mk_kerf_explain "kerf could not release the pool"; return 1; }
    mk_devices_reclaim
    mk_handover_end
    mk_ok "pool released"
}

# ------------------------------------------------------------- instances ---
# Instance states (kernel mk_instance_state): empty, ready, loaded, active, failed
mk_instance_create() { # NAME CPUS MEMORY [DEVICES]
    local name="$1" cpus="$2" mem="$3" devs="${4:-}" phys
    if mk_instance_exists "${name}"; then mk_err "instance ${name} exists already ($(mk_instance_status "${name}")) - it is left alone"; return 1; fi
    phys=$(mk_cpus_physical "${cpus}") || return 1
    local args=(create "${name}" "--cpus=${phys}" "--memory=$(mk_size_kerf "${mem}")")
    [ -n "${devs}" ] && args+=("--devices=$(echo ${devs} | tr ' ' ',')")
    mk_kerf "${args[@]}" || { mk_kerf_explain "kerf create ${name} failed"; return 1; }
    if ! mk_instance_has_ring "${name}"; then
        mk_err "instance ${name} was created WITHOUT a message channel to the host: this kernel gives one only when the tool asks for it, and the installed kerf is older than that change."
        mk_err "Without it the child has no console, cannot be stopped cleanly and cannot use devices. Fix (no rebuild, no reboot):  sudo mkultra update-kerf"
        mk_kerf delete "${name}" >/dev/null 2>&1 || true
        return 1
    fi
    mk_ok "instance ${name} created (CPUs ${cpus}, ${mem}${devs:+, devices ${devs}})"
}

# Upstream kernels from 2026-11-24 on give an instance its message ring to
# the host (console, graceful stop, device lending all ride on it) only when
# instance-create asks for one with a multikernel,ipi-buffer property in
# /chosen, and they show that request in the instance's device tree. A kerf
# older than the change never asks. Older kernels have no /chosen node in
# the instance tree at all and always allocate the ring.
mk_instance_has_ring() { # NAME -> 1 only when the kernel shows the instance has no ring
    local dt="${MK_SYSFS}/instances/$1/device_tree"
    [ -r "${dt}" ] || return 0
    grep -aq 'chosen' "${dt}" 2>/dev/null || return 0
    grep -aq 'multikernel,ipi-buffer' "${dt}" 2>/dev/null
}
mk_kerf_requests_ring() { # does the installed kerf know to ask for the ring?
    local f
    f="$(find "${MK_PREFIX}/venv" -path '*/kerf/dtc/overlay.py' 2>/dev/null | head -1)"
    [ -n "${f}" ] || return 0             # cannot tell
    grep -q 'multikernel,ipi-buffer' "${f}"
}

mk_instance_load() { # NAME KERNEL INITRD CMDLINE
    local name="$1" kernel="$2" initrd="$3" cmdline="$4"
    [ -f "${kernel}" ] || { mk_err "kernel image not found: ${kernel}"; return 1; }
    [ -z "${initrd}" ] || [ -f "${initrd}" ] || { mk_err "initrd not found: ${initrd}"; return 1; }
    local opt=("--kernel=${kernel}")
    [ -n "${initrd}" ] && opt+=("--initrd=${initrd}")
    opt+=("--cmdline=${cmdline}")
    mk_info "load: kernel=${kernel} initrd=${initrd:-none}"
    mk_info "      cmdline: ${cmdline}"
    if mk_kerf load "${name}" "${opt[@]}"; then mk_ok "kernel loaded into ${name}"; return 0; fi
    mk_kerf_explain "kerf load failed for ${name}"
    grep -qiE 'signature|keyring|lockdown|EKEYREJECTED|Key was rejected|Required key' <<< "${MK_KERF_LAST_OUT}" && \
        mk_info "the kernel image was rejected as unsigned: turn Secure Boot off, or sign it (kerf sign) with an enrolled key"
    return 1
}

# Run an interactive kerf console command with the child's output filtered
# (lib/console-filter.py): the child chooses those bytes, and a terminal
# obeys some of them. Without python3 nothing is attached (never raw).
# Returns kerf's exit code; 2 when the filter cannot run.
mk_console_filtered() { # KERF ARGS...
    local py="" p
    for p in "${MK_PREFIX}/venv/bin/python3" "$(command -v python3 2>/dev/null)"; do
        [ -n "${p}" ] && [ -x "${p}" ] && { py="${p}"; break; }
    done
    if [ -z "${py}" ] || [ ! -f "${MK_ROOT}/lib/console-filter.py" ]; then
        mk_err "cannot attach safely: python3 or ${MK_ROOT}/lib/console-filter.py is missing. Follow the filtered log instead: sudo mkultra console --log"
        return 2
    fi
    "${py}" -I "${MK_ROOT}/lib/console-filter.py" --charset "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" -- "$@"
}

# Attach this terminal to a running child. The background capture would
# compete for the same output, so it pauses meanwhile.
mk_console_attach() { # NAME - exit status of the console
    local name="$1" log="${MK_LOG_DIR}/console-$1.log" k rc=0
    k="$(mk_kerf_bin)" || { mk_err "kerf is not installed"; return 1; }
    [ -f "${log}" ] && { echo "--- last lines captured so far ---"; tail -n 25 "${log}" | cat -v; echo "---"; }
    systemctl stop "mkultra-console-${name}.service" 2>/dev/null || true
    mk_info "attaching to ${name}. Press Enter for a login prompt. Detach: Ctrl+] then ."
    mk_mount_sysfs
    mk_console_filtered "${k}" console "${name}" || rc=$?
    [ "$(mk_instance_status "${name}")" = active ] && mk_console_capture "${name}" >/dev/null
    return "${rc}"
}

mk_instance_start() { # NAME [console]
    local name="$1" console="${2:-}" st i
    if [ "${console}" = console ] && mk_is_tty; then
        local k rc help flag=""; k=$(mk_kerf_bin) || return 1
        help="$("${k}" start --help 2>&1 || true)"
        if grep -qw -- '--attach' <<< "${help}"; then flag="--attach"
        elif grep -qw -- '--console' <<< "${help}"; then flag="--console"; fi
        if [ -n "${flag}" ]; then
            mk_info "starting ${name} with console attached (detach: Ctrl+] then .)"
            mkdir -p "${MK_LOG_DIR}"
            echo "[$(date '+%F %T')] kerf start ${flag} ${name}" >> "${MK_KERF_LOG}"
            mk_console_filtered "${k}" start "${flag}" "${name}"; rc=$?
            # back from the console (detached, or the start failed)
            st=$(mk_instance_status "${name}")
            if [ "${st}" = active ]; then mk_console_capture "${name}"; mk_ok "instance ${name} is running (status: active)"; return 0; fi
            if [ "${rc}" != 2 ] || [ "${st}" != loaded ]; then
                mk_err "instance ${name} is not running after 'kerf start ${flag}' (status: ${st}, kerf exit ${rc})"
                return 1
            fi
            mk_warn "'kerf start ${flag}' was rejected (exit 2) - starting normally and attaching 'kerf console'"
        fi
    fi
    mk_console_capture "${name}"
    mk_kerf start "${name}" || { mk_kerf_explain "kerf start ${name} failed"; return 1; }
    for (( i=0; i<${MK_START_WAIT:-30}; i++ )); do
        st=$(mk_instance_status "${name}")
        case "${st}" in
            active)
                mk_ok "instance ${name} started (status: active)"
                if [ "${console}" = console ] && mk_is_tty; then
                    mk_console_attach "${name}" || true
                fi
                return 0 ;;
            failed|absent) mk_kerf_explain "instance ${name} went to '${st}' after start"; return 1 ;;
        esac
        sleep 1
    done
    mk_kerf_explain "instance ${name} did not become active within ${MK_START_WAIT:-30}s (status: ${st})"
    return 1
}

# Background capture of the child console into the log dir. Protocol (same
# as 'kerf console'): open /dev/mktty read-write, write the instance id,
# then read. Started BEFORE 'kerf start' so early boot messages are kept.
mk_console_capture() {
    local name="$1" id log
    mk_name_ok "${name}" || return 0
    id=$(mk_instance_id "${name}")
    [ -c /dev/mktty ] && [ -n "${id}" ] || { mk_info "no /dev/mktty - console capture off (use: mkultra console ${name})"; return 0; }
    log="${MK_LOG_DIR}/console-${name}.log"
    mk_have systemd-run || return 0
    [ "${MK_DRY_RUN:-0}" = 1 ] && return 0
    [[ "${id}" =~ ^[0-9]+$ ]] || return 0
    systemctl stop "mkultra-console-${name}.service" 2>/dev/null || true
    # The child controls how much it prints: cap the log so it cannot fill
    # the host's disk (one rotated copy kept; capture stops at the cap).
    local max=$(( ${CONSOLE_LOG_MAX_MB:-64} * 1048576 ))
    if [ -f "${log}" ] && [ "$(stat -c %s "${log}")" -ge "${max}" ]; then mv -f "${log}" "${log}.1"; fi
    ( umask 077; echo "===== $(date '+%F %T') console of ${name} (id ${id}) =====" >> "${log}" )
    # The reader must write every byte to the log as it arrives. 'head -c'
    # does not: it writes through a buffered stream, so the last few KB (the
    # end of the boot, the login prompt, the smoke-test marker) stayed in its
    # memory and were lost when it was stopped. dd copies each read straight
    # through and still enforces the size cap; cat is the fallback.
    local reader='exec cat <&3'
    dd iflag=count_bytes count=0 bs=1 status=none </dev/null >/dev/null 2>&1 \
        && reader='exec dd bs=65536 iflag=count_bytes count="$3" status=none <&3'
    local script="exec 3<>/dev/mktty && printf '%s\\n' \"\$1\" >&3 && ${reader} >> \"\$2\""
    # real-time priority: the kernel holds only 16 KiB of unread console
    # output per connection and drops the rest, so the reader has to be quick.
    # Fall back to normal scheduling if the cgroup disallows RT priority.
    if systemd-run --quiet --unit="mkultra-console-${name}" --collect \
            -p CPUSchedulingPolicy=fifo -p CPUSchedulingPriority=20 \
            sh -c "${script}" _ "${id}" "${log}" "${max}" 2>/dev/null \
       || systemd-run --quiet --unit="mkultra-console-${name}" --collect \
            sh -c "${script}" _ "${id}" "${log}" "${max}" 2>/dev/null; then
        sleep 0.2
        mk_info "console capture: ${log}"
    else
        mk_info "console capture could not start (not fatal)"
    fi
}

# Every start of a child gets a mark of its own (MK_RUN/run-NAME, written once
# the name is taken and before the child runs). What is known about one run -
# results fetched, work folder in memory - is stored with the mark and so never
# says anything about a later child of the same name.
mk_run_mark() { cat "${MK_RUN}/run-$1" 2>/dev/null; } # NAME
mk_run_note() { mkdir -p "${MK_RUN}" && echo "$3" > "${MK_RUN}/$1-$2"; } # KIND NAME MARK
mk_run_has() { local m; m="$(mk_run_mark "$2")"; [ -n "${m}" ] && [ "$(cat "${MK_RUN}/$1-$2" 2>/dev/null)" = "${m}" ]; } # KIND NAME

# MK_STOP_ONLY="NAME|MARK": the caller decided about this one run; a child of
# that name that was started since is not stopped.
mk_instance_stop() { mk_children_locked _mk_instance_stop "$@"; } # NAME
_mk_instance_stop() {
    local name="$1" i mark
    mk_instance_exists "${name}" || { mk_info "${name}: not present"; return 0; }
    mark="$(mk_run_mark "${name}")"
    case "${MK_STOP_ONLY:-}" in "${name}|"*) mark="${MK_STOP_ONLY#*|}" ;; esac
    [ "$(mk_run_mark "${name}")" = "${mark}" ] || { mk_warn "${name} was replaced by a new child meanwhile - that one is left running"; return 1; }
    [ "${name}" = mkultra-smoke ] || mk_relay_stop || true
    mk_info "stopping ${name} (status: $(mk_instance_status "${name}"))"
    if [ "$(mk_instance_status "${name}")" = active ]; then
        mk_kerf kill "${name}" || true
        for (( i=0; i<${MK_STOP_WAIT:-30}; i++ )); do
            [ "$(mk_instance_status "${name}")" = active ] || break
            sleep 1
        done
        if [ "$(mk_instance_status "${name}")" = active ]; then
            mk_warn "${name} did not stop gracefully - forcing"; mk_kerf kill --force "${name}" || true; sleep 1
        fi
    fi
    systemctl stop "mkultra-console-${name}.service" 2>/dev/null || true
    case "$(mk_instance_status "${name}")" in loaded|failed|active) mk_kerf unload "${name}" || true ;; esac
    mk_kerf delete "${name}" || true
    if mk_instance_exists "${name}"; then mk_kerf_explain "instance ${name} still present after delete"; return 1; fi
    mk_ok "${name} stopped and deleted"
    # The kernel only hands an instance's memory and PCI devices back once it
    # has seen every one of its CPUs stop. If a CPU never reported back (a
    # child that hung or never came up), it keeps them out of the pool.
    local leak; leak="$(dmesg 2>/dev/null | tail -n 60 | grep -E "\(${name}\): (leaking its|keeping its PCI devices)" | tail -1 || true)"
    if [ -n "${leak}" ]; then
        mkdir -p "${MK_RUN}"; echo "${leak}" > "${MK_RUN}/pool-degraded"
        mk_warn "the kernel could not confirm that ${name}'s CPUs stopped, so it kept that instance's memory out of the pool:"
        mk_warn "  ${leak#*] }"
        mk_warn "the pool is smaller until the host is rebooted - reboot before the next launch"
    fi
    mk_devices_home
    return 0
}

# Has the child written anything to its console since this start?
# (bytes in the capture log after the last "===== ... console of NAME" header)
mk_console_bytes() {
    local log="${MK_LOG_DIR}/console-$1.log"
    [ -f "${log}" ] || { echo 0; return 0; }
    awk '/^===== .* console of /{n=0; next} {n+=length($0)+1} END{print n+0}' "${log}" 2>/dev/null || echo 0
}
mk_console_alive() { # NAME SECONDS
    local i
    for (( i=0; i<${2:-15}; i++ )); do
        [ "$(mk_console_bytes "$1")" -gt 0 ] && return 0
        sleep 1
    done
    [ "$(mk_console_bytes "$1")" -gt 0 ]
}

# --------------------------------------------------------- kernel / initrd ---
mk_child_kernel() {
    [ -n "${CHILD_KERNEL_PATH:-}" ] && { echo "${CHILD_KERNEL_PATH}"; return 0; }
    local v="${HOST_KERNEL_VERSION:-}"
    [ -n "${v}" ] || v="$(uname -r)"
    mk_kernel_image "${v}"
}

mk_child_initrd_path() { echo "${MK_STATE}/child/initramfs-${1}.img"; }
mk_ramroot_path() { echo "${MK_STATE}/child/ramroot-${1}.img"; }

# Child initramfs. Default builder "minimal": a static busybox + exactly the
# kernel modules the child's root disk and filesystem need (resolved with
# modprobe --show-depends against the multikernel kernel), mounting root by
# filesystem UUID and switch_root'ing into the child OS. It is independent
# of the host's initramfs tool, so nothing host-specific leaks in: no host
# crypttab (Kali/Debian full-disk encryption would otherwise make the child
# wait for the HOST's encrypted disk), no hostonly driver lists, no hooks.
# CHILD_INITRD_BUILDER=distro uses mkinitcpio/dracut/initramfs-tools instead.
MK_BUSYBOX_APPLETS="sh mount umount insmod switch_root setsid sleep cat ls cut grep head uname blkid"
_mk_busybox_missing() { # busybox -> applets the generated init scripts need but it lacks
    local have a miss=""
    have="$("$1" --list 2>/dev/null)" || true
    [ -n "${have}" ] || return 0          # cannot tell: assume complete
    for a in ${MK_BUSYBOX_APPLETS}; do grep -qx "${a}" <<< "${have}" || miss+="${a} "; done
    echo "${miss% }"
}
mk_find_busybox() {
    local c first=""
    # the full busybox first: the one inside Arch's mkinitcpio
    # (/usr/lib/initcpio/busybox) is built with a reduced set of applets
    for c in "$(command -v busybox 2>/dev/null)" /usr/bin/busybox /bin/busybox /usr/lib/initcpio/busybox /usr/lib/klibc/bin/busybox; do
        [ -n "${c}" ] && [ -x "${c}" ] || continue
        [ -n "${first}" ] || first="${c}"
        [ -z "$(_mk_busybox_missing "${c}")" ] && { echo "${c}"; return 0; }
    done
    if [ -n "${first}" ]; then
        mk_warn "busybox ${first} lacks: $(_mk_busybox_missing "${first}") - install the full one (Kali/Debian: busybox-static, Arch: busybox)"
        echo "${first}"; return 0
    fi
    mk_err "busybox not found - install it (Kali/Debian: busybox-static, Arch: busybox)"
    return 1
}

# Copy busybox (and its libraries if it is dynamically linked) into a tree
_mk_initrd_busybox() {
    local bb="$1" root="$2" lib
    mkdir -p "${root}"/{bin,sbin,dev,proc,sys,tmp,newroot,lib,lib64,run}
    # The kernel opens /dev/console for init BEFORE /init runs; in an
    # initramfs nothing creates it. Without the node init starts with no
    # stdin/stdout/stderr and everything it prints is lost.
    [ -e "${root}/dev/console" ] || mknod -m 600 "${root}/dev/console" c 5 1 2>/dev/null || true
    [ -e "${root}/dev/null" ]    || mknod -m 666 "${root}/dev/null" c 1 3 2>/dev/null || true
    [ -e "${root}/dev/kmsg" ]    || mknod -m 644 "${root}/dev/kmsg" c 1 11 2>/dev/null || true
    cp "${bb}" "${root}/bin/busybox"
    if ldd "${bb}" >/dev/null 2>&1; then
        ldd "${bb}" 2>/dev/null | grep -oE '/[^ ]+' | while read -r lib; do
            [ -e "${lib}" ] || continue
            mkdir -p "${root}$(dirname "${lib}")"; cp -L "${lib}" "${root}${lib}"
        done
    fi
}

# Pack a directory as a gzip'd newc cpio: cpio, bsdtar, or python3
mk_pack_initrd() { # dir out
    local dir="$1" out="$2"
    if mk_have cpio; then (cd "${dir}" && find . | LC_ALL=C sort | cpio -o -H newc --quiet | gzip "-${MK_GZIP_LEVEL:-9}") > "${out}"
    elif mk_have bsdtar; then (cd "${dir}" && bsdtar --format newc -cf - . | gzip "-${MK_GZIP_LEVEL:-9}") > "${out}"
    elif mk_have python3; then python3 - "${dir}" "${out}" <<'PY'
import os, sys, gzip, stat
root, out = sys.argv[1], sys.argv[2]
ino = [1]
def hdr(name, st, size, nlink):
    dev = stat.S_ISCHR(st.st_mode) or stat.S_ISBLK(st.st_mode)
    f = "070701%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X" % (
        ino[0], st.st_mode, 0, 0, nlink, int(st.st_mtime), size, 0, 0,
        os.major(st.st_rdev) if dev else 0, os.minor(st.st_rdev) if dev else 0, len(name) + 1, 0)
    ino[0] += 1
    b = f.encode() + name.encode() + b"\0"
    return b + b"\0" * ((4 - len(b) % 4) % 4)
with gzip.open(out, "wb", 9) as o:
    for d, dirs, files in os.walk(root):
        dirs.sort()
        for n in [""] + sorted(dirs) + sorted(files):
            p = os.path.join(d, n) if n else d
            rel = os.path.relpath(p, root)
            if n == "" and d != root: continue
            st = os.lstat(p)
            if stat.S_ISLNK(st.st_mode): data = os.readlink(p).encode()
            elif stat.S_ISREG(st.st_mode): data = open(p, "rb").read()
            else: data = b""
            o.write(hdr(rel, st, len(data), 2 if stat.S_ISDIR(st.st_mode) else 1))
            o.write(data + b"\0" * ((4 - len(data) % 4) % 4))
    st = os.lstat(root)
    o.write(hdr("TRAILER!!!", st, 0, 1))
PY
    else mk_err "need cpio, bsdtar or python3 to pack an initramfs"; return 1; fi
}

# Modules the child needs to reach its root: the driver chain of the child
# disk as the host sees it (e.g. xhci_pci -> uas -> sd_mod, or nvme), the
# root filesystem, and a small generic set so a disk that enumerates
# differently inside the child still works.
mk_child_root_modules() {
    local disk="" p out=""
    [ -n "${CHILD_DISK:-}" ] && [ -e "${CHILD_DISK}" ] && disk="$(basename "$(readlink -f "${CHILD_DISK}")")"
    if [ -n "${disk}" ] && [ -e "/sys/block/${disk}" ]; then
        p="$(readlink -f "/sys/block/${disk}/device")"
        while [ -n "${p}" ] && [ "${p}" != "/" ] && [ "${p}" != "/sys" ]; do
            [ -e "${p}/driver/module" ] && out+="$(basename "$(readlink -f "${p}/driver/module")") "
            p="$(dirname "${p}")"
        done
        case "${disk}" in sd*) out+="sd_mod " ;; nvme*) out+="nvme " ;; mmcblk*) out+="mmc_block " ;; esac
    fi
    # Crypto/compression softdeps BEFORE the filesystem module: modprobe --show-depends
    # does not emit softdeps, and insmod loads /lib/mkmods/order sequentially.
    out="crc32c_generic crc32c_intel xxhash_generic blake2b_generic sha256_generic zstd_compress ${out}${CHILD_ROOT_FS:-ext4} nvme ahci sd_mod usb_storage uas xhci_pci ehci_pci ohci_pci uhci_hcd mmc_block sdhci_pci rtsx_pci rtsx_pci_sdmmc rtsx_usb rtsx_usb_sdmmc"
    echo "${out}" | tr ' ' '\n' | grep . | awk '!seen[$0]++' | tr '\n' ' '
}

mk_build_child_initrd() {
    local kver="$1" out
    out="$(mk_child_initrd_path "${kver}")"
    mkdir -p "$(dirname "${out}")"
    if [ "${CHILD_INITRD_BUILDER:-minimal}" = distro ]; then
        mk_info "building child initramfs for ${kver} with ${DET_INITRAMFS:-?} (generic)"
        case "${DET_INITRAMFS:-}" in
            mkinitcpio)      mk_run mkinitcpio -k "${kver}" -S autodetect -g "${out}" ;;
            dracut)          mk_run dracut --force --no-hostonly --kver "${kver}" "${out}" ;;
            initramfs-tools) mk_run mkinitramfs -o "${out}" "${kver}" ;;
            *) mk_err "unknown initramfs tool"; return 1 ;;
        esac || { mk_err "child initramfs build failed"; return 1; }
        mk_ok "child initramfs: ${out}"; return 0
    fi
    [ "${MK_DRY_RUN:-0}" = 1 ] && { echo "  [dry-run] build minimal child initramfs ${out}"; return 0; }
    local bb tmp mods m ko f n=0 order=""
    bb=$(mk_find_busybox) || return 1
    [ -f "/lib/modules/${kver}/modules.dep" ] || { mk_err "/lib/modules/${kver} has no modules.dep (run: depmod ${kver})"; return 1; }
    tmp=$(mktemp -d)
    _mk_initrd_busybox "${bb}" "${tmp}"
    mkdir -p "${tmp}/lib/mkmods"
    mods=$(mk_child_root_modules)
    mk_info "child root drivers: ${mods}"
    for m in ${mods}; do
        while read -r ko; do
            f="$(basename "${ko}")"; f="${f%.zst}"; f="${f%.xz}"; f="${f%.gz}"
            [ -f "${tmp}/lib/mkmods/${f}" ] && continue
            case "${ko}" in
                *.zst) zstd -dcq "${ko}" > "${tmp}/lib/mkmods/${f}" ;;
                *.xz)  xz -dc "${ko}" > "${tmp}/lib/mkmods/${f}" ;;
                *.gz)  gzip -dc "${ko}" > "${tmp}/lib/mkmods/${f}" ;;
                *)     cp "${ko}" "${tmp}/lib/mkmods/${f}" ;;
            esac || { mk_warn "could not unpack ${ko} (is zstd/xz installed?)"; rm -f "${tmp}/lib/mkmods/${f}"; continue; }
            order+="${f}"$'\n'; n=$((n + 1))
        done < <(modprobe -S "${kver}" --show-depends "${m}" 2>/dev/null | awk '$1=="insmod"{print $2}')
    done
    printf '%s' "${order}" > "${tmp}/lib/mkmods/order"
    cat > "${tmp}/init" <<'EOF'
#!/bin/busybox sh
# PROJ-MK-ULTRA child initramfs (minimal): load root drivers, mount root, switch_root
/bin/busybox --install -s /bin
mount -t proc proc /proc; mount -t sysfs sys /sys; mount -t devtmpfs dev /dev
[ -c /dev/console ] && exec </dev/console >/dev/console 2>&1
echo "mkultra-initrd: loading drivers"
while read -r m; do
    [ -n "$m" ] || continue
    insmod "/lib/mkmods/$m" || echo "mkultra-initrd: could not load $m (see the kernel message above)"
done < /lib/mkmods/order
root=""; fstype=""; flags=""; init=/sbin/init
for a in $(cat /proc/cmdline); do
    case "$a" in root=*) root="${a#root=}" ;; rootfstype=*) fstype="${a#rootfstype=}" ;;
                 rootflags=*) flags="${a#rootflags=}" ;; init=*) init="${a#init=}" ;; esac
done
rescue() {
    echo "mkultra-initrd: $1 (the host is unaffected)."
    # PID 1 must never exit (kernel panic prevents clean CPU parking / leaks pool)
    while :; do sh </dev/console >/dev/console 2>&1; sleep 1; done
}
dev=""; i=0
while [ $i -lt 30 ]; do
    case "$root" in
        UUID=*|LABEL=*|PARTUUID=*)
            dev=$(findfs "$root" 2>/dev/null)
            # busybox builds without findfs (or PARTUUID in findfs): match blkid output
            [ -z "$dev" ] && dev=$(blkid 2>/dev/null | grep -F "${root%%=*}=\"${root#*=}\"" | head -1 | cut -d: -f1)
            # busybox blkid may omit PARTUUID: match /sys/class/block/*/uevent
            if [ -z "$dev" ] && [ "${root%%=*}" = PARTUUID ]; then
                for u in /sys/class/block/*/uevent; do
                    [ -r "$u" ] || continue
                    grep -qi "^PARTUUID=${root#PARTUUID=}$" "$u" 2>/dev/null || continue
                    dn=$(grep '^DEVNAME=' "$u" | head -1 | cut -d= -f2)
                    [ -b "/dev/$dn" ] && { dev="/dev/$dn"; break; }
                done
            fi ;;
        /dev/*) [ -b "$root" ] && dev="$root" ;;
    esac
    [ -n "$dev" ] && break
    [ $i = 0 ] && echo "mkultra-initrd: waiting for root $root"
    sleep 1; i=$((i + 1))
done
if [ -z "$dev" ]; then
    echo "mkultra-initrd: ROOT NOT FOUND ($root). Block devices the child sees:"
    ls /sys/class/block; echo "Loaded drivers:"; cat /proc/modules | cut -d' ' -f1
    rescue "dropping to a shell"
fi
echo "mkultra-initrd: mounting $dev"
mount ${fstype:+-t $fstype} -o "rw${flags:+,$flags}" "$dev" /newroot || rescue "mount failed"
[ -x "/newroot${init}" ] || [ -L "/newroot${init}" ] || rescue "no ${init} in child root"
mount --move /dev /newroot/dev 2>/dev/null || umount /dev 2>/dev/null
umount /proc /sys 2>/dev/null
exec switch_root /newroot "$init"
EOF
    chmod 755 "${tmp}/init"
    mk_pack_initrd "${tmp}" "${out}" || { rm -rf "${tmp}"; return 1; }
    rm -rf "${tmp}"
    mk_ok "child initramfs: ${out} (${n} modules, $(( $(stat -c %s "${out}") / 1024 )) KiB)"
}

mk_child_cmdline() {
    local root="" uuid=""
    [ -n "${CHILD_ROOT_DEVICE:-}" ] && [ -b "${CHILD_ROOT_DEVICE}" ] && uuid=$(blkid -s UUID -o value "${CHILD_ROOT_DEVICE}" 2>/dev/null)
    # the stored value is used when the disk already belongs to the pool
    uuid="${uuid:-${CHILD_ROOT_UUID:-}}"
    if [ -n "${uuid}" ]; then root="root=UUID=${uuid}"
    elif [ -n "${CHILD_ROOT_PARTUUID:-}" ]; then root="root=PARTUUID=${CHILD_ROOT_PARTUUID}"
    elif [ -n "${CHILD_ROOT_DEVICE:-}" ]; then root="root=${CHILD_ROOT_DEVICE}"; fi
    # rd.luks=0 etc only matter for CHILD_INITRD_BUILDER=distro: a host-built
    # initramfs must not wait for the HOST's encrypted/LVM root.
    echo "${root} rootfstype=${CHILD_ROOT_FS:-ext4} rw rootwait $(mk_child_consoles "${1:-}") rd.luks=0 luks=0 rd.lvm=0 rd.md=0 $(mk_child_hardening) $(mk_child_words) ${CHILD_CMDLINE_EXTRA:-}" | tr -s ' ' | sed 's/^ //;s/ $//'
}

# The child KERNEL is the isolation boundary: nothing below it confines it
# (no hypervisor). Root inside the child must therefore not be able to run
# its own kernel code. lockdown + enforced module signatures block unsigned
# modules, kexec, /dev/mem, MSR/ioport writes and similar from child root.
mk_child_hardening() {
    local kv="${HOST_KERNEL_VERSION:-$(uname -r)}" out=""
    [ "${CHILD_LOCKDOWN:-integrity}" = none ] && return 0
    if mk_kconfig_has "${kv}" CONFIG_SECURITY_LOCKDOWN_LSM=y; then out+="lockdown=${CHILD_LOCKDOWN:-integrity} "
    else mk_warn "kernel ${kv} lacks CONFIG_SECURITY_LOCKDOWN_LSM - child root can load kernel code (rebuild the kernel with the current fragment)" ; fi
    if mk_kconfig_has "${kv}" CONFIG_MODULE_SIG_ALL=y; then out+="module.sig_enforce=1 "
    else mk_warn "kernel ${kv} modules are not signed (CONFIG_MODULE_SIG_ALL) - cannot enforce module signatures in the child"; fi
    echo "${out% }"
}

# ----------------------------------------------------- agent sandbox ---
# The child's side of child/: installed offline into a child root that has
# not run yet (plain files and links, nothing is executed from it).
mk_child_install_sandbox() { # ROOT ram|disk
    local r="$1" mode="$2" lib="$1/usr/local/lib/mkultra" src="${MK_ROOT}/child" a d f u state=on want
    [ -x "${r}/usr/bin/systemd-nspawn" ] || { mk_err "the child has no systemd-nspawn (package systemd-container)"; return 1; }
    [ -x "${r}/usr/bin/python3" ] || { mk_err "the child has no python3"; return 1; }
    [ "${CHILD_AGENT_SUDO:-false}" = true ] && state=off
    mkdir -p "${lib}" "${r}/etc/sudoers.d" "${r}/etc/systemd/system"/{multi-user,timers}.target.wants || return 1
    chmod 0755 "${r}/usr/local/lib" "${lib}"
    install -m 0755 "${src}/sandbox.py" "${src}/inside.py" "${src}/probe.py" "${src}/broker.py" "${src}/screen.py" "${src}/login" "${lib}/" || return 1
    install -m 0644 "${src}/mkvsock.py" "${lib}/" || return 1
    printf '{"root": "%s", "sandbox": "%s"}\n' "${mode}" "${state}" > "${r}/etc/mkultra-child.json" || return 1
    for u in "${src}"/units/*; do
        f="$(basename "${u}")"; want=multi-user; [[ "${f}" == *.timer ]] && want=timers
        install -m 0644 "${u}" "${r}/etc/systemd/system/${f}" || return 1
        grep -q '^\[Install\]' "${u}" || continue
        ln -sfn "../${f}" "${r}/etc/systemd/system/${want}.target.wants/${f}" || return 1
    done
    if [ "${state}" = on ]; then
        printf '%s\n' '# PROJ-MK-ULTRA: the login shell of agent, nothing else' \
            'agent ALL=(root) NOPASSWD: /usr/local/lib/mkultra/sandbox.py enter' > "${r}/etc/sudoers.d/20-mkultra-sandbox" || return 1
        chmod 0440 "${r}/etc/sudoers.d/20-mkultra-sandbox"
        usermod -R "${r}" -s /usr/local/lib/mkultra/login agent || return 1
    fi
    # The root the agent sees: empty but for links into /usr, which is
    # mounted read-only when it starts, and an /etc without secrets.
    a="${r}/srv/agent"
    rm -rf --one-file-system "${a}"
    mkdir -p "${a}"/{usr,etc,proc,sys,dev,run/model,tmp,var/tmp,root,home/agent,workspace/io} || return 1
    for d in bin sbin lib lib32 lib64 libx32; do
        [ -L "${r}/${d}" ] && cp -P "${r}/${d}" "${a}/${d}"
    done
    awk -F: '$1=="agent"{print $3, $4}' "${r}/etc/passwd" > "${a}/etc/ids" && read -r d f < "${a}/etc/ids"; rm -f "${a}/etc/ids"
    printf 'root:x:0:0::/root:/usr/sbin/nologin\nagent:x:%s:%s::/home/agent:/bin/bash\nnobody:x:65534:65534::/:/usr/sbin/nologin\n' "${d:-1000}" "${f:-1000}" > "${a}/etc/passwd"
    printf 'root:x:0:\nagent:x:%s:\nnogroup:x:65534:\n' "${f:-1000}" > "${a}/etc/group"
    printf '127.0.0.1 localhost agent\n::1 localhost\n' > "${a}/etc/hosts"
    printf 'agent\n' > "${a}/etc/hostname"
    printf 'hosts: files\n' > "${a}/etc/nsswitch.conf"
    printf '# no network\n' > "${a}/etc/resolv.conf"
    printf '%032d\n' 1 > "${a}/etc/machine-id"
    # SUSPICIOUS workspace guardrails: block repo-supplied git hooks and npm lifecycle scripts
    printf '[core]\n\thooksPath = /dev/null\n[protocol "ext"]\n\tallow = never\n' > "${a}/etc/gitconfig"
    printf 'ignore-scripts=true\n' > "${a}/etc/npmrc"
    cp -L "${r}/usr/lib/os-release" "${a}/etc/os-release" 2>/dev/null || echo 'ID=agent' > "${a}/etc/os-release"
    # places for the parts of the child's own /etc that programs need (ETC in
    # sandbox.py): they are mounted at start, so package updates show up
    for f in $(sed -n '/^ETC = (/,/)/p' "${src}/sandbox.py" | grep -oE '"[^"]+"' | tr -d '"'); do
        [ -e "${r}/etc/${f}" ] || [ -L "${r}/etc/${f}" ] || continue
        if [ -d "${r}/etc/${f}" ] && [ ! -L "${r}/etc/${f}" ]; then mkdir -p "${a}/etc/${f}"; else : > "${a}/etc/${f}"; fi
    done
    chown -Rh 0:0 "${a}" "${lib}"
    find "${a}" -type d -exec chmod 0755 {} +; find "${a}" -type f -exec chmod 0644 {} +
    mk_ok "agent sandbox installed (${state})"
}

# ------------------------------------------------- files, model, audit ---
# lib/child-link.py and lib/model-relay.py: the only programs that talk to
# the child over its socket. They dial; nothing here listens for a child.
mk_py() { # SCRIPT ARGS... - with a python3 that is not influenced by the caller
    local p
    for p in /usr/bin/python3 "${MK_PREFIX}/venv/bin/python3" "$(command -v python3 2>/dev/null)"; do
        [ -n "${p}" ] && [ -x "${p}" ] && { ${MK_PY_TIMEOUT:+timeout --foreground "${MK_PY_TIMEOUT}"} "${p}" -I -B "$@"; return; }
    done
    mk_err "python3 is missing"; return 127
}

# a model server of this host is to be offered to the agent
mk_model_on_host() { case "${MODEL_ENDPOINT:-}" in ''|child) return 1 ;; *) return 0 ;; esac; }

# what the child's own programs need to know (read from /proc/cmdline there)
mk_child_words() {
    local out=""
    [ "${CHILD_LOCKDOWN:-integrity}" = none ] && out+="mkultra.lockdown=off "
    mk_model_on_host && out+="mkultra.model=relay "
    echo "${out% }"
}

# Refuse to start a child next to a program of this host that listens on a
# vsock port: the child could connect to it.
mk_vsock_listeners_ok() {
    local l
    mk_have ss || { mk_err "ss (package iproute2) is missing - cannot check for programs of this host that a child could reach"; return 1; }
    l="$(ss -H -l -p --vsock 2>&1)" || { mk_err "cannot check for programs of this host that a child could reach: ss: ${l}"; return 1; }
    l="$(grep . <<< "${l}" || true)"
    [ -z "${l}" ] && return 0
    mk_err "a program on this host listens for vsock connections, and a child could reach it - stop it first:"
    sed 's/^/      /' <<< "${l}" >&2
    return 1
}

# The multikernel part of the sockets can be a module, and nothing else loads it
# when another program (one for virtual machines, say) was first to use them.
mk_vsock_link_ok() {
    local why
    modprobe mk_transport 2>/dev/null
    why="$(mk_py "${MK_ROOT}/lib/child-link.py" link 2>&1)" && return 0
    mk_err "this kernel has no connection to a child (${why#"${why%%[! ]*}"}): the kernel module mk_transport is missing or does not load. A new kernel is needed: sudo bash ${MK_ROOT}/install, then 'Change settings' and INSTALL"
    return 1
}
# Why a child that was started has not reported its audit, from the last answer
# of the wait: a stop must not have to wait for one more
mk_child_silent_why() { # NAME EXIT-STATUS ERROR of the last query
    local why="${3##*$'\n'}"; why="${why#"${why%%[! ]*}"}"
    case "$2" in
        0) echo "it answers, but its audit is not finished"; return 0 ;;
        124) why="its answer did not end in time" ;;
    esac
    # only what this run printed: the log keeps the earlier ones, each under its header
    if LC_ALL=C awk '/^===== .* console of /{p=0; next} /MKULTRA-AUDIT-PASS/{p=1} END{exit !p}' "${MK_LOG_DIR}/console-$1.log" 2>/dev/null; then
        echo "its console says that the sandbox holds, but the host cannot reach it: ${why:-no answer}"
    else echo "the host cannot reach it: ${why:-no answer}"; fi
}

# mk_files_image DIR IMAGE - IMAGE plus the files of DIR, as a new private
# file; prints its name, the number of files and their size in bytes.
mk_files_image() {
    local dir="$1" image="$2" out note
    mkdir -p "${MK_RUN}" && out="$(umask 077; mktemp "${MK_RUN}/initrd.XXXXXX")" && note="$(mktemp)" || return 1
    if { cat "${image}" && mk_py "${MK_ROOT}/lib/child-link.py" pack "${dir}" 2> "${note}"; } > "${out}"; then
        grep -v '^[0-9]* [0-9]*$' "${note}" >&2
        echo "${out} $(tail -n 1 "${note}")"
        rm -f "${note}"; return 0
    fi
    cat "${note}" >&2; rm -f "${out}" "${note}"
    mk_err "could not pack ${dir} for the child"
    return 1
}

mk_child_status() { # NAME - the child's last audit result, as text it chose
    local id; id="$(mk_instance_id "$1")"
    [[ "${id}" =~ ^[0-9]+$ ]] || return 1
    if [ -n "${MK_STATUS_ERRORS:-}" ]; then MK_PY_TIMEOUT=20 mk_py "${MK_ROOT}/lib/child-link.py" status "${id}" 2>&1
    else MK_PY_TIMEOUT=20 mk_py "${MK_ROOT}/lib/child-link.py" status "${id}" 2>/dev/null; fi
}

# After a start: 0 the sandbox is proven (or was never wanted), 1 it failed,
# 2 no answer in time (MK_AUDIT_WHY says why), 3 another command stopped it, or put another child in its place
mk_child_wait_audit() { # NAME [MARK of the run that is meant]
    local name="$1" end text="" mark="${2:-}" rc
    MK_AUDIT_WHY="it was not asked"
    [ -n "${mark}" ] || mark="$(mk_run_mark "${name}")"
    end=$(( $(date +%s) + ${CHILD_AUDIT_WAIT:-120} ))
    mk_info "waiting for the child to prove its sandbox (up to ${CHILD_AUDIT_WAIT:-120}s)"
    while [ "$(date +%s)" -lt "${end}" ] && [ "$(mk_instance_status "${name}")" = active ]; do
        rc=0; text="$(MK_STATUS_ERRORS=1 mk_child_status "${name}")" || rc=$?
        [ "$(mk_run_mark "${name}")" = "${mark}" ] || return 3
        MK_AUDIT_WHY="${rc} ${text}"
        [ "${rc}" = 0 ] || text=""
        case "${text}" in
            PASS*|OFF*)
                if [ "${text:0:4}" = PASS ]; then mk_ok "sandbox audit in the child: $(head -n 1 <<< "${text}")"
                elif [ "${CHILD_SANDBOX:-}" = off ]; then mk_warn "sandbox: $(head -n 1 <<< "${text}")"
                else mk_err "the child has no agent sandbox, but this host expects one (CHILD_SANDBOX=${CHILD_SANDBOX:-})"; return 1; fi
                if mk_child_volatile_note "${text}"; then
                    mk_warn "the child found no usable data partition: the agent's work is in memory and is gone at a stop. $([ "${RESULTS_SAVE}" = true ] && echo "'sudo mkultra stop' saves the results first" || echo "Take the results before: sudo mkultra fetch DIR")"
                    # not a reason to erase its system and build it again unasked
                    # (4: the first version that saves the results at its own shutdown)
                    [ "${CHILD_ROOT_MODE:-ram}" = ram ] || [ "${CHILD_BUILD_VERSION:-0}" -ge 4 ] \
                        || mk_warn "this child was built by an older version: when it shuts itself down, nothing is saved. End it with 'sudo mkultra stop', or build it again: sudo bash ${MK_ROOT}/pre-install/install-child-kernel.sh"
                    mk_run_note volatile "${name}" "${mark}"
                else mk_run_note ondisk "${name}" "${mark}"; fi
                return 0 ;;
            FAIL*) mk_err "the sandbox audit in the child failed:"; grep -v '^  ok ' <<< "${text}" | sed 's/^/      /' >&2; return 1 ;;
        esac
        sleep 2
    done
    [[ ! "${MK_AUDIT_WHY}" =~ ^[0-9]+\  ]] || MK_AUDIT_WHY="$(mk_child_silent_why "${name}" "${MK_AUDIT_WHY%% *}" "${MK_AUDIT_WHY#* }")"
    # locked: another command may be in the middle of stopping it
    mk_children_locked mk_instance_exists "${name}" && [ "$(mk_run_mark "${name}")" = "${mark}" ] || return 3
    return 2
}

# A child that runs already counts as launched only if its audit says so now:
# "active" means that its kernel was started, and a later audit may have failed.
mk_child_proven() { # NAME
    [ -n "${CHILD_SANDBOX:-}" ] && [ "$1" != mkultra-smoke ] && [ "${MK_DRY_RUN:-0}" != 1 ] || return 0
    mk_child_wait_audit "$1"
}

mk_child_volatile_note() { grep -q '^  note  the work folder is in memory' <<< "$1"; } # STATUS-TEXT

# Is the agent's work gone when this child stops? 0 yes, 1 no, 2 it cannot be
# told: a child on a disk may have had to do without its data partition, and it
# has not said yet which it is
mk_work_volatile() { # NAME
    local text
    [ "${CHILD_ROOT_MODE:-}" != ram ] || return 0
    ! mk_run_has volatile "$1" || return 0
    ! mk_run_has ondisk "$1" || return 1
    text="$(mk_child_status "$1")"
    ! mk_child_volatile_note "${text}" || return 0
    case "${text}" in PASS*|OFF*|FAIL*) return 1 ;; esac
    return 2
}

# mk_relay_locked COMMAND... - one change of the relay or of the endpoint at
# a time: 'endpoint off' must also hold for a launch that is under way.
mk_relay_locked() {
    if [ "${MK_DRY_RUN:-0}" = 1 ]; then "$@"; return; fi
    mkdir -p "${MK_RUN}" || return 1
    ( flock -w 60 9 || { mk_err "the model relay is being changed by another command"; exit 1; }; "$@" ) 9> "${MK_RUN}/relay.lock"
}

# The running relay ends, then KEY VALUE pairs go into the config: whatever
# interrupts this, a config without the model never has a relay behind it. Run
# it with mk_relay_locked.
mk_endpoint_withdraw() {
    local rc=0
    trap '' INT TERM HUP
    mk_relay_stop || rc=1
    mk_config_set_many "$@" || return 1
    [ "${rc}" = 0 ] || mk_err "the setting is saved, so the next child gets no model from this host"
    return "${rc}"
}
# The model was withdrawn, but its relay could not be stopped
mk_relay_left_over() { ! mk_model_on_host && [ -f "${MK_RUN}/relay.env" ] && systemctl is-active --quiet mkultra-relay.service; }

mk_relay_start() { mk_relay_locked _mk_relay_start "$1"; } # NAME
_mk_relay_start() {
    local id now; id="$(mk_instance_id "$1")"
    mk_relay_stop || return 1
    mk_model_on_host || return 0
    if [ "${MK_DRY_RUN:-0}" = 1 ]; then echo "  [dry-run] start mkultra-relay.service (${MODEL_ENDPOINT})"; return 0; fi
    # the settings this launch began with may have been withdrawn since
    now="$(unset MODEL_ENDPOINT MODEL_NAMES; mk_load_config >/dev/null 2>&1; echo "${MODEL_ENDPOINT:-}|${MODEL_NAMES:-}")"
    [ "${now}" = "${MODEL_ENDPOINT}|${MODEL_NAMES}" ] || { mk_warn "the model endpoint was changed during this launch: this child gets no model"; return 0; }
    [[ "${id}" =~ ^[0-9]+$ ]] || return 1
    ( umask 077; printf 'MKULTRA_CID=%s\nMODEL_ENDPOINT=%s\nMODEL_NAMES="%s"\n' "${id}" "${MODEL_ENDPOINT}" "${MODEL_NAMES}" > "${MK_RUN}/relay.env" )
    if systemctl start mkultra-relay.service 2>/dev/null; then mk_ok "the agent can use ${MODEL_NAMES} at ${MODEL_ENDPOINT} (inside: http://127.0.0.1:11434)"
    else mk_warn "the model relay did not start - look: journalctl -u mkultra-relay"; fi
}
mk_relay_stop() {
    [ -f "${MK_RUN}/relay.env" ] || return 0
    if [ "${MK_DRY_RUN:-0}" = 1 ]; then echo "  [dry-run] stop mkultra-relay.service"; return 0; fi
    if ! systemctl stop mkultra-relay.service 2>/dev/null && systemctl is-active --quiet mkultra-relay.service; then
        mk_err "the model relay could not be stopped: the running child can still use the model. Try again, or: sudo systemctl kill -s KILL mkultra-relay.service"
        return 1
    fi
    rm -f "${MK_RUN}/relay.env"
}

# ------------------------------------------------------------ smoke test ---
# A tiny static-busybox initramfs: proves create -> load -> start works
# before any disk, GPU or USB handoff is involved.
mk_build_smoke_initrd() {
    local out="${MK_STATE}/smoke/initramfs.img" bb tmp
    bb=$(mk_find_busybox) || return 1
    tmp=$(mktemp -d)
    _mk_initrd_busybox "${bb}" "${tmp}"
    cat > "${tmp}/init" <<'EOF'
#!/bin/busybox sh
/bin/busybox --install -s /bin
mount -t proc proc /proc; mount -t sysfs sys /sys; mount -t devtmpfs dev /dev 2>/dev/null
# make sure there is somewhere to print, whatever the kernel gave us
[ -c /dev/console ] && exec </dev/console >/dev/console 2>&1
echo
echo "=============================================="
echo " MKULTRA-SMOKE-OK  child kernel is running"
echo " kernel:  $(uname -r)"
echo " cpus:    $(grep -c ^processor /proc/cpuinfo)"
echo " memory:  $(grep MemTotal /proc/meminfo)"
echo " cmdline: $(cat /proc/cmdline)"
echo "=============================================="
echo "MKULTRA-SMOKE-OK" > /dev/kmsg 2>/dev/null
# PID 1 must never exit: that is a kernel panic, and a child that panics
# cannot be parked again by the host (its memory is then lost until reboot).
setsid sh -c 'exec sh </dev/console >/dev/console 2>&1'
while :; do sleep 3600; done
EOF
    chmod 755 "${tmp}/init"
    mkdir -p "$(dirname "${out}")"
    mk_pack_initrd "${tmp}" "${out}" || { rm -rf "${tmp}"; return 1; }
    rm -rf "${tmp}"
    mk_ok "smoke initramfs: ${out}"
}

# ------------------------------------------------- per-launch resources ---
# One launch with other CPUs / memory than the saved CHILD_CPUS /
# CHILD_MEMORY: MK_LAUNCH_CPUS / MK_LAUNCH_MEMORY (set by 'mkultra launch
# --cpus/--memory/--preset' or by autolaunch). The saved config is not
# changed.
#
# Memory has a hard ceiling fixed at boot: the pool is carved out of
# ZONE_MOVABLE (movablecore= on the host command line), so no launch can
# get more than that zone minus the pool's own overhead. Going higher needs
# a larger MOVABLECORE, refreshed boot entries and a reboot.

# Memory an in-memory child root needs (MiB): the unpacked image lives on a
# tmpfs limited to half of the child's memory, plus room to run.
# Files brought along (MK_LAUNCH_FILES_MIB) are held twice while they are
# moved to the work folder, which has the same limit of its own.
mk_ramroot_need_mib() { echo $(( ${CHILD_RAMROOT_MIB:-0} * 5 / 2 + 512 + ${MK_LAUNCH_FILES_MIB:-0} * 5 / 2 )); }

# Size of the movable zone right now (MiB), 0 when there is none / unknown.
mk_movable_mib() {
    local f="${MK_ZONEINFO:-/proc/zoneinfo}"
    [ -r "${f}" ] || { echo 0; return 0; }
    awk '/zone +Movable/{m=1; next} /zone /{m=0} m && $1=="present"{p+=$2; m=0} END{print int(p*4/1024)}' "${f}"
}

# mk_launch_limits: sets
#   LIM_CPUS         CPUs a child may use (every known CPU except CPU 0)
#   LIM_POOL_CPUS    CPUs of the pool reserved this boot ("" = none)
#   LIM_POOL_MEMORY  memory of that pool ("" = none)
#   LIM_MEM_MAX_MIB  largest instance memory this boot allows
#   LIM_ZONE_KNOWN   1 when there is a movable zone (else LIM_MEM_MAX_MIB=0 means unknown)
#   LIM_MOVABLE_MIB  size of the movable zone the ceiling comes from
mk_launch_limits() {
    local POOL_CPUS="" POOL_PHYS="" POOL_MEMORY="" POOL_DEVICES="" hr zone pool_mib
    LIM_CPUS="$(mk_list_compress "$(mk_cpus_known | tr ' ' '\n' | grep -vx 0)")"
    if [ -f "${MK_POOL_ENV}" ]; then
        # shellcheck disable=SC1090
        . "${MK_POOL_ENV}" 2>/dev/null || true
    fi
    LIM_POOL_CPUS="${POOL_CPUS}"; LIM_POOL_MEMORY="${POOL_MEMORY}"
    hr="${POOL_HEADROOM_MB:-128}"; [[ "${hr}" =~ ^[0-9]+$ ]] || hr=128
    # The zone of THIS boot, read live (0 = unknown when unreadable). The
    # scan's DET_ZONE_MOVABLE_MIB is never used: it may come from an earlier
    # boot with another movablecore=. A pool reserved this boot proves at
    # least its own size (its memory may no longer be counted as present in
    # the zone while the pool holds it).
    zone="$(mk_movable_mib)"
    # Once a pool exists the live reading may or may not still count the
    # pooled pages; the size recorded just before the first pool of this
    # boot (mk_pool_apply, in the per-boot ${MK_RUN}) counts them exactly once.
    local rec; rec="$(cat "${MK_ZONE_RECORD:-${MK_RUN}/zone-mib}" 2>/dev/null)"
    [[ "${rec}" =~ ^[0-9]+$ ]] && [ "${rec}" -gt 0 ] && zone="${rec}"
    pool_mib=0
    [ -n "${POOL_MEMORY}" ] && pool_mib=$(( $(mk_size_mib "${POOL_MEMORY}" 2>/dev/null || echo 0) + hr ))
    [ "${pool_mib}" -gt "${zone}" ] && zone="${pool_mib}"
    LIM_MOVABLE_MIB="${zone}"
    # known zone with no room left (e.g. smaller than the headroom) is a
    # real ceiling of 0, not "unknown"
    if [ "${zone}" -gt 0 ]; then LIM_ZONE_KNOWN=1; else LIM_ZONE_KNOWN=0; fi
    if [ "${zone}" -gt "${hr}" ]; then LIM_MEM_MAX_MIB=$(( zone - hr )); else LIM_MEM_MAX_MIB=0; fi
}

# mk_launch_validate CPUS MEMORY - errors on stderr, return 1 when the
# request cannot work; warnings when it may.
mk_launch_validate() {
    local cpus="$1" mem="$2" rc=0 list c known mib n_host
    mk_launch_limits
    # an earlier child that did not stop cleanly: the kernel holds part of
    # the pool back until reboot (mk_launch refuses too; --check says so early)
    if [ -f "${MK_RUN}/pool-degraded" ] || mk_dmesg_has "${MK_RE_POOL_LEAK}"; then
        mk_err "an earlier child did not stop cleanly and the kernel is holding part of the pool back until the host is rebooted - reboot (host only), then launch"; rc=1
    fi
    # --- CPUs
    if ! list="$(mk_list_expand "${cpus}")" || [ -z "${list}" ]; then
        mk_err "CPU list '${cpus}' is not valid (use e.g. 4-7 or 2,3,8-11)"; rc=1
    else
        # CPU numbers as decimal values: a saved "04" is CPU 4
        list="$(for c in ${list}; do echo $(( 10#${c} )); done | tr '\n' ' ')"; list="${list% }"
        known=" $(mk_cpus_known) "
        for c in ${list}; do
            if [ "${c}" = 0 ]; then mk_err "CPU 0 stays with the host - leave it out of the child's CPUs"; rc=1
            elif [ "${known}" != "  " ] && [[ "${known}" != *" ${c} "* ]]; then mk_err "CPU ${c} does not exist on this machine (CPUs: $(mk_list_compress "$(mk_cpus_known)"))"; rc=1; fi
        done
        if [ "${rc}" = 0 ] && [ "${known}" != "  " ]; then
            n_host=$(( $(wc -w <<< "${known}") - $(wc -w <<< "${list}") ))
            [ "${n_host}" -lt 2 ] && mk_warn "the host keeps only ${n_host} CPU(s) while the child runs"
            # SMT siblings split between host and child share a core's caches
            local sib s split=""
            for c in ${list}; do
                sib=$(awk -v c="${c}" '$1==c{print $6}' "${MK_STATE}/cpu-map" 2>/dev/null)
                for s in $(mk_list_expand "${sib:-${c}}" 2>/dev/null); do
                    [[ " ${list} " == *" ${s} "* ]] || split+="${s} "
                done
            done
            [ -n "${split}" ] && mk_warn "CPU(s) $(mk_list_compress "${split}") share a core with the child's CPUs but stay with the host (give whole cores for better isolation)"
            if [ -n "${LIM_POOL_CPUS}" ] && ! mk_pool_covers "${cpus}" 1M; then
                mk_info "CPUs ${cpus} are not all in the pool reserved this boot (${LIM_POOL_CPUS}); the pool will be changed for this launch"
            fi
        fi
    fi
    # --- memory
    mib="$(mk_size_mib "${mem}" 2>/dev/null || echo 0)"
    if [ "$(mk_size_bytes "${mem}" 2>/dev/null || echo 0)" -eq 0 ] 2>/dev/null; then
        mk_err "memory size '${mem}' is not valid (use e.g. 8G or 4096M)"; rc=1
    elif [ "${mib}" -lt 512 ]; then
        mk_err "memory ${mem} is too small for a child kernel (at least 512M)"; rc=1
    elif [ "${CHILD_ROOT_MODE:-ram}" = ram ] && [ "${mib}" -lt "$(mk_ramroot_need_mib)" ]; then
        mk_err "memory ${mem} is too small for the in-memory root (${CHILD_RAMROOT_MIB:-?} MiB unpacked): give the child at least $(( ($(mk_ramroot_need_mib) + 1023) / 1024 ))G"; rc=1
    elif [ "${LIM_ZONE_KNOWN}" = 1 ] && [ "${mib}" -gt "${LIM_MEM_MAX_MIB}" ] && [ -z "${MK_LAUNCH_MEMORY:-}" ] && [ "${mem}" = "${CHILD_MEMORY:-}" ]; then
        # the saved memory, not a value picked for this launch: a plain
        # 'mkultra launch' tries it, so an override of something else (CPUs,
        # devices) must not turn the same memory into a refusal
        mk_warn "the saved CHILD_MEMORY=${mem} is more than the movable zone leaves for a child ($(( LIM_MEM_MAX_MIB / 1024 ))G, ${LIM_MEM_MAX_MIB}M): the pool may not fit (give less with --memory, or enlarge the zone: sudo mkultra config set MOVABLECORE <size> && sudo mkultra boot-entries refresh, reboot)"
    elif [ "${LIM_ZONE_KNOWN}" = 1 ] && [ "${mib}" -gt "${LIM_MEM_MAX_MIB}" ]; then
        mk_err "memory ${mem} is more than this boot can give a child: at most $(( LIM_MEM_MAX_MIB / 1024 ))G (${LIM_MEM_MAX_MIB}M; movable zone ${LIM_MOVABLE_MIB}M minus ${POOL_HEADROOM_MB:-128}M pool overhead)."
        mk_err "For more, enlarge the zone and reboot: sudo mkultra config set MOVABLECORE <size> && sudo mkultra boot-entries refresh"
        rc=1
    elif [ "${LIM_ZONE_KNOWN}" = 0 ] && [ -n "${DET_MEM_TOTAL_MIB:-}" ] && [ "${mib}" -ge "${DET_MEM_TOTAL_MIB}" ]; then
        mk_err "memory ${mem} is more than the machine has (${DET_MEM_TOTAL_MIB}M)"; rc=1
    else
        [ "${LIM_ZONE_KNOWN}" = 0 ] && mk_warn "no movable zone found (movablecore= not set?): the pool may not find ${mem} of contiguous memory"
        if [ -n "${LIM_POOL_MEMORY}" ] && [ "${mib}" -gt "$(mk_size_mib "${LIM_POOL_MEMORY}" 2>/dev/null || echo 0)" ]; then
            mk_warn "memory ${mem} is more than the pool reserved this boot (${LIM_POOL_MEMORY}); growing it may fail once the desktop has fragmented memory"
        fi
    fi
    return "${rc}"
}

# ---------------------------------------------------------------- launch ---
# A launch that is interrupted while it waits for the child's proof does not
# leave a child behind that nobody looks after.
mk_launch_interrupted() { # NAME MARK
    trap '' INT TERM HUP
    mk_warn "interrupted before the child had proven its sandbox: stopping it"
    if ! mk_children_locked mk_run_undo "$1" "$2" || mk_children_locked mk_run_is_there "$1" "$2"; then
        mk_err "the child could NOT be stopped - try again: sudo mkultra stop $1"
    fi
    exit 130
}
mk_run_is_there() { [ "$(mk_run_mark "$1")" = "$2" ] && mk_instance_exists "$1"; } # NAME MARK

# mk_launch agent|smoke [console]
mk_launch() {
    local profile="${1:-agent}" console="${2:-}" name cpus mem devs kernel initrd cmdline packed=""
    mk_detect_load
    mk_name_ok "${INSTANCE_NAME:-agent}" || { mk_err "INSTANCE_NAME may only contain letters, digits, _ and - (max 32)"; return 1; }
    case "${profile}" in
        smoke)
            name="mkultra-smoke"
            cpus="${SMOKE_CPUS:-${REC_SMOKE_CPUS:-}}"
            [ -n "${cpus}" ] || cpus="$(mk_list_compress "$(mk_list_expand "${CHILD_CPUS}" | tr ' ' '\n' | head -2)")"
            mem="${SMOKE_MEMORY:-${REC_SMOKE_MEMORY:-2G}}"
            devs=""
            # a pool reserved earlier this boot: run the test inside it
            if [ -f "${MK_POOL_ENV}" ] && ! mk_pool_covers "${cpus}" "${mem}"; then
                local pc pm
                pc="$(. "${MK_POOL_ENV}" 2>/dev/null; echo "${POOL_CPUS:-}")"; pm="$(. "${MK_POOL_ENV}" 2>/dev/null; echo "${POOL_MEMORY:-}")"
                if [ -n "${pc}" ] && [ -n "${pm}" ]; then
                    cpus="$(mk_list_compress "$(mk_list_expand "${pc}" | tr ' ' '\n' | head -2)")"
                    [ "$(mk_size_bytes "${pm}")" -lt "$(mk_size_bytes "${mem}")" ] && mem="${pm}"
                fi
            fi
            kernel=$(mk_child_kernel) || { mk_err "no multikernel kernel image found"; return 1; }
            initrd="${MK_STATE}/smoke/initramfs.img"
            [ -f "${initrd}" ] || mk_build_smoke_initrd || return 1
            # SMOKE_CMDLINE_EXTRA: for diagnosing a child that never reports
            # (e.g. earlyprintk=serial,ttyS0,115200,keep - see mkultra smoke-test --help)
            cmdline="$(echo "console=mktty0 rdinit=/init panic=-1 ${SMOKE_CMDLINE_EXTRA:-}" | tr -s ' ' | sed 's/ $//')"
            ;;
        agent)
            name="${INSTANCE_NAME:-agent}"
            # MK_LAUNCH_CPUS / MK_LAUNCH_MEMORY: this launch only (mkultra launch
            # --cpus/--memory/--preset, the TUI, or the boot-time choice via
            # mkultra.preset= / mkultra.cpus= / mkultra.memory=): checked against
            # the machine and the boot-time memory ceiling first
            cpus="${MK_LAUNCH_CPUS:-${CHILD_CPUS:-}}"; mem="${MK_LAUNCH_MEMORY:-${CHILD_MEMORY:-}}"
            [ -n "${cpus}" ] && [ -n "${mem}" ] || { mk_err "CHILD_CPUS / CHILD_MEMORY not set in ${MK_CONF} - run 'sudo ./install'"; return 1; }
            # A running child keeps what it was started with. Asking for
            # other resources while it runs changes nothing: say so with a
            # distinct result (3) instead of reporting this launch as done.
            if mk_instance_exists "${name}" && [ "$(mk_instance_status "${name}")" = active ]; then
                if [ -n "${MK_LAUNCH_FILES:-}" ]; then
                    mk_err "instance ${name} is already running - the files were NOT copied. Stop it first: sudo mkultra stop ${name}"
                    return 3
                fi
                local was want
                was="$(cat "${MK_RUN}/active-instance.res" 2>/dev/null)"; want="${cpus}|${mem}|$(mk_child_devices)"
                if [ -n "${MK_LAUNCH_CPUS:-}${MK_LAUNCH_MEMORY:-}${MK_LAUNCH_DEVICES+x}" ] && [ "${was}" != "${want}" ]; then
                    mk_err "instance ${name} is already running${was:+ (CPUs ${was%%|*}, $(cut -d'|' -f2 <<< "${was}"))} - the resources asked for were NOT applied. Stop it first: sudo mkultra stop ${name}"
                    return 3
                fi
                mk_child_proven "${name}" || { mk_err "instance ${name} is running, but its sandbox is not proven - look: sudo mkultra audit"; return 1; }
                mk_ok "instance ${name} is already running${was:+ with CPUs ${was%%|*}, $(cut -d'|' -f2 <<< "${was}")} (stop it first to relaunch: sudo mkultra stop ${name})"
                mkdir -p "${MK_RUN}"; echo "${name}" > "${MK_RUN}/active-instance"
                return 0
            fi
            # the saved values too: a hand-edited CHILD_CPUS with CPU 0 or a
            # CPU this machine does not have must be refused before kerf
            # takes anything away from the host (a saved memory size above
            # this boot's ceiling only warns, see mk_launch_validate)
            mk_launch_validate "${cpus}" "${mem}" || return 1
            devs="$(mk_launch_devices)" || return 1
            [ -z "$(mk_screens_in "${devs}")" ] || mk_child_can_show "${devs}" || return 1
            # before a child is built again for a host that cannot reach it
            if [ "${MK_DRY_RUN:-0}" != 1 ] && { [ -n "${CHILD_SANDBOX:-}" ] || mk_child_image_misfit "${devs}" >/dev/null; }; then mk_vsock_link_ok || return 1; fi
            mk_child_image_ready "${devs}" || return 1
            kernel=$(mk_child_kernel) || { mk_err "no multikernel kernel image found (HOST_KERNEL_VERSION=${HOST_KERNEL_VERSION:-unset})"; return 1; }
            if [ -n "${MK_LAUNCH_FILES:-}" ] && [ "${CHILD_ROOT_MODE:-ram}" != ram ]; then
                mk_err "--files works with an in-memory child only (this one is '${CHILD_ROOT_MODE:-ram}')"; return 1
            fi
            mk_vsock_listeners_ok || return 1
            if [ "${CHILD_ROOT_MODE:-ram}" = ram ]; then
                # the whole child OS as an initramfs (install-child-kernel.sh --ram)
                initrd="${CHILD_INITRD_PATH:-$(mk_ramroot_path "${HOST_KERNEL_VERSION:-$(uname -r)}")}"
                [ -f "${initrd}" ] || { mk_err "no in-memory child root image (${initrd}) - build it: sudo bash ${MK_ROOT}/pre-install/install-child-kernel.sh --ram  (or the installer, child disk step: 'in memory')"; return 1; }
                # no root= : the kernel then keeps the unpacked image on a tmpfs, limited to half of the child's memory
                local rneed; rneed="$(mk_ramroot_need_mib)"
                [ "$(mk_size_mib "${mem}" 2>/dev/null || echo 0)" -ge "${rneed}" ] || { mk_err "CHILD_MEMORY=${mem} is too small for the in-memory root (${CHILD_RAMROOT_MIB:-?} MiB unpacked): give the child at least $(( (rneed + 1023) / 1024 ))G"; return 1; }
                if [ -n "${MK_LAUNCH_FILES:-}" ]; then
                    [ -n "${CHILD_SANDBOX:-}" ] || { mk_err "this child image was built before files could be brought along - build it again: sudo bash ${MK_ROOT}/pre-install/install-child-kernel.sh --ram"; return 1; }
                    packed="$(mk_files_image "${MK_LAUNCH_FILES}" "${initrd}")" || return 1
                    local fcount fbytes; read -r packed fcount fbytes <<< "${packed}"
                    initrd="${packed}"; MK_LAUNCH_FILES_MIB=$(( fbytes / 1048576 ))
                    rneed="$(mk_ramroot_need_mib)"
                    if [ "$(mk_size_mib "${mem}")" -lt "${rneed}" ]; then
                        rm -f "${packed}"; mk_err "with ${MK_LAUNCH_FILES_MIB} MiB of files the child needs at least $(( (rneed + 1023) / 1024 ))G (it has ${mem})"; return 1
                    fi
                    mk_info "${fcount} file(s) from ${MK_LAUNCH_FILES} go to /workspace/io/in in the child"
                fi
                cmdline="$(echo "$(mk_child_consoles "${devs}") rdinit=/init rw $(mk_child_hardening) $(mk_child_words) ${CHILD_CMDLINE_EXTRA:-}" | tr -s ' ' | sed 's/ $//')"
            elif [ "${CHILD_ROOT_MODE:-ram}" = initramfs ]; then
                initrd="${CHILD_INITRD_PATH:-${MK_STATE}/smoke/initramfs.img}"
                [ -f "${initrd}" ] || mk_build_smoke_initrd || return 1
                cmdline="console=mktty0 rdinit=/init ${CHILD_CMDLINE_EXTRA:-}"
            else
                initrd="${CHILD_INITRD_PATH:-$(mk_child_initrd_path "${HOST_KERNEL_VERSION:-$(uname -r)}")}"
                [ -f "${initrd}" ] || mk_build_child_initrd "${HOST_KERNEL_VERSION:-$(uname -r)}" || return 1
                [ -n "${CHILD_ROOT_UUID:-}${CHILD_ROOT_PARTUUID:-}${CHILD_ROOT_DEVICE:-}" ] || { mk_err "no child root configured - run 'sudo ./install' (child disk step)"; return 1; }
                cmdline="$(mk_child_cmdline "${devs}")"
            fi
            ;;
        *) mk_err "unknown profile: ${profile}"; return 1 ;;
    esac
    local rc=0
    mk_children_lock || rc=1
    [ "${rc}" != 0 ] || _mk_launch_start || rc=$?
    # a launch that did not get as far as a running child: the screen and the
    # rest go back to the host
    if [ "${rc}" != 0 ] && [ -f "${MK_HANDOVER}" ]; then mk_children_locked mk_devices_home; fi
    mk_children_unlock      # already given back when the child was started
    # the files are in the child's memory now, or nowhere
    [ -z "${packed}" ] || rm -f "${packed}"
    return "${rc}"
}

# What this launch hands over: the configured devices without what the host
# needs. The child's own disk is not optional.
mk_launch_devices() {
    local all devs d
    all="$(mk_devices_resolve "$(mk_child_devices)")" || return 1
    [ -n "${all}" ] || return 0
    devs="$(mk_devices_usable "${all}")" || return 1
    if [ "${CHILD_ROOT_MODE:-ram}" = disk ] && [ -n "${CHILD_DISK:-}" ]; then
        d="$(MK_DEVMAP_READONLY=1 mk_devices_resolve "${CHILD_DISK}")" || return 1
        case " ${devs} " in *" ${d} "*) ;; *)
            mk_err "the child's own disk ${CHILD_DISK} cannot leave the host (see above). Without a second disk, use the child in memory: sudo bash ${MK_ROOT}/pre-install/install-child-kernel.sh --ram"; return 1 ;;
        esac
    fi
    echo "${devs}"
}
# Does a child of this kernel leave these graphics cards dark? Without
# patches/0002 no driver for Intel, AMD or NVIDIA starts in a child.
mk_kernel_dark() { # KVER "pci pci ..."
    local d
    for d in $2; do
        mk_is_gpu "${d}" || continue
        case "$(cat "$(_mk_dev "${d}")/vendor" 2>/dev/null)" in 0x8086|0x1002|0x10de) ! mk_kconfig_screen "$1"; return ;; esac
    done
    return 1
}
# Refuse to give away the screen to a child that has no driver for it.
mk_child_can_show() { # "pci pci ..."
    local d
    for d in $(mk_gpus_without_driver "$(mk_screens_in "$1")"); do
        [ -n "${CHILD_NVIDIA_BUILT:-}" ] && [ "$(cat "$(_mk_dev "${d}")/vendor" 2>/dev/null)" = 0x10de ] && continue
        mk_err "neither the kernel nor the child has a driver for graphics card ${d}: the screen would stay dark"
        return 1
    done
    mk_child_lit "$1"
}
# The same for the kernel the child will run. What an image of the user's own
# can do is not known: said, not refused, as the host takes a dark screen back.
mk_child_dark() { # "pci pci ..."
    local v="${HOST_KERNEL_VERSION:-$(uname -r)}"
    if [ -n "${CHILD_KERNEL_PATH:-}" ] && ! cmp -s "${CHILD_KERNEL_PATH}" "$(mk_kernel_image "${v}")"; then
        ! mk_kernel_dark none "$1" || mk_warn "the child runs your own kernel image ${CHILD_KERNEL_PATH} (CHILD_KERNEL_PATH): it can only light the screen if it was built with patches/0002"
        return 1
    fi
    mk_kernel_dark "${v}" "$1"
}
mk_child_lit() { # "pci pci ..."
    ! mk_child_dark "$1" || { mk_err "this kernel was built before graphics drivers could start in a child: the screen would stay dark. Build a new one: sudo bash ./install, then 'Change settings' and INSTALL. Until then, without the screen: sudo mkultra launch --console --no-devices"; return 1; }
}
# With a graphics card the child's messages also go to its screen.
mk_child_consoles() { # "pci pci ..."
    local d
    for d in $1; do if mk_is_gpu "${d}"; then echo "console=tty0 console=mktty0"; return 0; fi; done
    echo "console=mktty0"
}

# second half of mk_launch, with its variables
_mk_launch_start() {
    mk_step "Launching ${profile} instance '${name}'"
    mk_mount_sysfs
    # An earlier child whose CPUs never stopped: the kernel has kept its
    # memory (and that CPU) out of the pool for the rest of this boot.
    if [ -f "${MK_RUN}/pool-degraded" ] || mk_dmesg_has "${MK_RE_POOL_LEAK}"; then
        mk_err "an earlier child did not stop cleanly, and the kernel is holding part of the pool back until the host is rebooted."
        mk_err "Reboot (choose 'PROJ-MK-ULTRA - host only'), then try again."
        return 1
    fi
    # An instance of that name already there: running -> nothing to do;
    # anything else is the remains of an earlier attempt and is rebuilt.
    if mk_instance_exists "${name}"; then
        if [ "$(mk_instance_status "${name}")" = active ]; then
            [ -z "${packed:-}" ] || { mk_err "instance ${name} was started meanwhile - the files were NOT copied"; return 3; }
            mk_children_unlock
            mk_child_proven "${name}" || { mk_err "instance ${name} is running, but its sandbox is not proven"; return 1; }
            mk_ok "instance ${name} is already running (stop it first to relaunch: sudo mkultra stop ${name})"
            mkdir -p "${MK_RUN}"; echo "${name}" > "${MK_RUN}/active-instance"
            return 0
        fi
        mk_info "removing leftover instance ${name} ($(mk_instance_status "${name}"))"
        mk_instance_stop "${name}" || return 1
    fi
    local screens=""
    if [ "${profile}" = agent ] && [ -n "${devs}" ]; then
        # refuse before anything goes dark
        mk_device_preflight "${devs}" >/dev/null 2>&1 || { mk_device_preflight "${devs}"; return 1; }
        screens="$(mk_screens_in "${devs}")"
        [ -z "${screens}" ] || [ "${MK_DRY_RUN:-0}" = 1 ] || mk_handover_begin "${devs}" || return 1
    fi
    # A pool that already covers the smoke test (the early boot reservation)
    # is used as it is: shrinking it would throw away contiguous memory that
    # cannot be had again after the desktop has started.
    if [ "${profile}" = smoke ] && mk_pool_covers "${cpus}" "${mem}"; then
        mk_info "using the existing pool for the smoke test"
    elif [ "${profile}" = agent ] && mk_pool_covers "${cpus}" "${mem}"; then
        # the same for an agent that fits inside the pool reserved at boot
        # (e.g. a smaller one-off launch): keep its CPUs and memory, only
        # the devices change
        local pc pm
        pc="$(. "${MK_POOL_ENV}" 2>/dev/null; echo "${POOL_CPUS:-}|${POOL_MEMORY:-}")"; pm="${pc#*|}"; pc="${pc%%|*}"
        if mk_pool_fits "${pc}" "${pm}" "${cpus}" "${mem}"; then
            [ "${pc}/${pm}" = "${cpus}/${mem}" ] || mk_info "running inside the reserved pool (CPUs ${pc}, ${pm})"
            # a new child: its devices are checked against today's policy
            # even when the pool already holds them
            if [ -n "${devs}" ]; then mk_device_preflight "${devs}" || return 1; fi
            # only while that reservation is still the live one: if it was
            # released meanwhile, ask for this launch's own size, not the old one
            local rc=0
            MK_POOL_REUSE="${pc}|${pm}" mk_pool_apply "${pc}" "${pm}" "${devs}" || rc=$?
            if [ "${rc}" = 2 ]; then
                mk_info "the reserved pool changed meanwhile - reserving this launch's own size"
                mk_pool_apply "${cpus}" "${mem}" "${devs}" || return 1
            elif [ "${rc}" != 0 ]; then return 1; fi
        else
            mk_pool_apply "${cpus}" "${mem}" "${devs}" || return 1
        fi
    else
        mk_pool_apply "${cpus}" "${mem}" "${devs}" || return 1
    fi
    # MK_LAUNCH_MARK: autolaunch, to know afterwards which child it started
    local mark="${MK_LAUNCH_MARK:-$(date +%s)-${BASHPID}-${RANDOM}}"
    # after the create: if that fails, the name may be another launch's child
    mk_instance_create "${name}" "${cpus}" "${mem}" "${devs}" || return 1
    [ "${MK_DRY_RUN:-0}" = 1 ] || mk_run_note run "${name}" "${mark}" || { mk_instance_stop "${name}" >/dev/null 2>&1; return 1; }
    mk_instance_load "${name}" "${kernel}" "${initrd}" "${cmdline}" || { MK_STOP_ONLY="${name}|${mark}" mk_instance_stop "${name}" >/dev/null 2>&1; return 1; }
    [ -z "${packed}" ] || rm -f "${packed}"
    # a child that did not come up is removed again (the pool stays, the
    # console log and the kerf log keep the evidence)
    #
    # With a sandbox the console comes last: first the child has to prove it,
    # and the model has to be there when the agent's first session begins.
    local attach=""
    if [ "${profile}" = agent ] && [ -n "${CHILD_SANDBOX:-}" ] && [ -n "${console}" ]; then attach="${console}"; console=""; fi
    local traps=""
    if [ "${profile}" = agent ] && [ -n "${CHILD_SANDBOX:-}" ] && [ "${MK_DRY_RUN:-0}" != 1 ]; then
        traps="$(trap -p INT TERM)"
        # shellcheck disable=SC2064
        trap "mk_launch_interrupted $(printf '%q %q' "${name}" "${mark}")" INT TERM
    fi
    [ -z "${console}" ] || mk_children_unlock       # this start lasts as long as the console is open
    mk_instance_start "${name}" "${console}" || { MK_STOP_ONLY="${name}|${mark}" mk_instance_stop "${name}" >/dev/null 2>&1; return 1; }
    if [ "$(mk_run_mark "${name}")" = "${mark}" ] || [ "${MK_DRY_RUN:-0}" = 1 ]; then
        mkdir -p "${MK_RUN}"; echo "${name}" > "${MK_RUN}/active-instance"
        [ "${profile}" = agent ] && echo "${cpus}|${mem}|$(mk_child_devices)" > "${MK_RUN}/active-instance.res"
    fi
    if [ "${profile}" = agent ] && [ -n "${CHILD_SANDBOX:-}" ] && [ "${MK_DRY_RUN:-0}" != 1 ]; then mk_relay_start "${name}"; fi
    mk_children_unlock
    # "active" only says the start was issued. The first sign of life is
    # console output; say so plainly when there is none.
    if [ -z "${console}" ] && [ "${MK_DRY_RUN:-0}" != 1 ] && [ -c /dev/mktty ] && [ "${MK_ALIVE_WAIT:-15}" -gt 0 ]; then
        if mk_console_alive "${name}" "${MK_ALIVE_WAIT:-15}"; then mk_ok "the child is printing to its console (it is running)"
        else mk_warn "no console output from ${name} after ${MK_ALIVE_WAIT:-15}s - its kernel may not have come up. Look: sudo mkultra console --log ; sudo dmesg | tail -40"; fi
    fi
    if [ "${profile}" = agent ] && [ -n "${CHILD_SANDBOX:-}" ] && [ "${MK_DRY_RUN:-0}" != 1 ]; then
        local proven=0; mk_child_wait_audit "${name}" "${mark}" || proven=$?
        if [ "${proven}" = 3 ]; then
            mk_err "${name} was stopped by another command while this launch was waiting for its audit"
            return 1
        elif [ "${proven}" != 0 ]; then
            [ "${proven}" = 1 ] || mk_err "the child has not reported a sandbox audit within ${CHILD_AUDIT_WAIT:-120}s: ${MK_AUDIT_WHY} (more time: CHILD_AUDIT_WAIT in ${MK_CONF}). Look: sudo mkultra console --log ${name}"
            if mk_children_locked mk_run_undo "${name}" "${mark}"; then mk_err "the child was stopped: the agent is not run without a proven sandbox"
            else mk_err "the child has no proven sandbox and could NOT be stopped (see above) - try again: sudo mkultra stop ${name}"; fi
            return 1
        fi
        if [ -n "${screens}" ]; then
            if ! mk_child_wait_screen "${name}" "${mark}"; then
                if mk_children_locked mk_run_undo "${name}" "${mark}"; then mk_err "the child was stopped, and the screen and the other devices go back to the host. What the child said: sudo mkultra console --log ${name}"
                else mk_err "the child could NOT be stopped - try again: sudo mkultra stop ${name}"; fi
                return 1
            fi
        fi
        mk_guard_start "${name}" "${mark}"
        trap - INT TERM; eval "${traps}"
        if [ -n "${attach}" ] && mk_is_tty; then mk_console_attach "${name}" || true; fi
    fi
    mk_log INFO "launched ${profile} instance ${name} (cpus ${cpus}, ${mem}, devices '${devs}')"
    return 0
}

# ------------------------------------------------- the agent's results ---
# The work of an agent whose child is in memory ends with it, so it is copied
# first: before a stop, and when the child shuts itself down (mk_guard_run).
mk_results_in_memory() { # NAME
    [ -n "${CHILD_SANDBOX:-}" ] && [ "$1" != mkultra-smoke ] && [ "$(mk_instance_status "$1")" = active ] || return 1
    # when it cannot be told, a copy too many does no harm
    local rc=0; mk_work_volatile "$1" || rc=$?
    [ "${rc}" != 1 ]
}
# To RESULTS_USER, else to who called sudo. Without either they are unpacked as
# 'nobody' into a folder that only root can open: never as root.
# LAST: the child is ended next, so the agent is paused first.
# 0 saved or nothing there, 4 saved but not all of it, 6 saved, but the agent
# was not paused, 3 refused, 1 not saved
mk_results_save() { # NAME MARK [last]
    local id out user="${RESULTS_USER:-}" uid="" gid="" dir="${RESULTS_DIR:-}" rc=0 folder
    id="$(mk_instance_id "$1")"; [[ "${id}" =~ ^[0-9]+$ ]] && [[ "${FETCH_MAX_MB}" =~ ^[1-9][0-9]{0,6}$ ]] || return 1
    user="${user:-${SUDO_USER:-}}"
    if [ -n "${user}" ] && uid="$(id -u "${user}" 2>/dev/null)" && [ "${uid}" != 0 ]; then
        gid="$(id -g "${user}")"; dir="${dir:-$(getent passwd "${user}" | cut -d: -f6)/mkultra-results}"
    else
        [ -z "${RESULTS_USER:-}${dir}" ] || mk_warn "RESULTS_USER='${RESULTS_USER:-}' is no ordinary user of this host - the results go to ${MK_STATE}/results"
        uid=""; dir="${MK_STATE}/results"
    fi
    # child-link.py becomes that user before it writes anything
    # and no child holds up its own end: the units that stop one wait 600 s in all
    out="$(MK_PY_TIMEOUT="${3:+${MK_SAVE_LONGEST:-420}}" MK_SAVE_RUN="${MK_RUN}/run-$1 $2" SUDO_UID="${uid}" SUDO_GID="${gid}" mk_py "${MK_ROOT}/lib/child-link.py" save "${id}" "${dir}" "${FETCH_MAX_MB}" ${3:+last})" || rc=$?
    folder="$(head -n 1 <<< "${out}")"
    case "${rc}" in
        5|6) [ -z "${folder}" ] || [ -n "${uid}" ] || rmdir "${folder}" 2>/dev/null     # an empty one
             if [ -z "${folder}" ] || [ ! -d "${folder}" ]; then mk_info "the agent left no results"; [ "${rc}" = 6 ] || rc=0; return "${rc}"; fi ;;
    esac
    case "${rc}" in
        0|4|6) mk_ok "the agent's results are in ${folder} ($(tail -n 1 <<< "${out}")). They were made by the agent: look at them before you run or open anything"
             echo "${folder}" > "${MK_STATE}/last-results"
             return "${rc}" ;;
        3) return 3 ;;
        124) mk_warn "the copy took too long and was given up; what had arrived is in ${dir}" ;;
    esac
    return 1
}

# While the child has the screen nobody can type on the host: when the child
# ends by itself (Ctrl+Alt+Del on its keyboard, shutdown, a crash), this gives
# the screen and the rest back. And a child in memory that shuts down waits
# for this to save the agent's results.
mk_guard_start() { # NAME MARK
    mk_have systemd-run || return 0
    [ -f "${MK_HANDOVER}" ] || { [ "${RESULTS_SAVE:-true}" = true ] && mk_results_in_memory "$1"; } || return 0
    systemctl stop mkultra-guard.service 2>/dev/null
    systemctl reset-failed mkultra-guard.service 2>/dev/null
    systemd-run --quiet --collect --unit=mkultra-guard --setenv=SUDO_USER="${SUDO_USER:-}" "${MK_ROOT}/bin/mkultra" --conf "$(readlink -f "${MK_CONF}")" _guard "$1" "$2" 2>/dev/null && return 0
    [ ! -f "${MK_HANDOVER}" ] || mk_warn "nothing watches for the end of the child: give the screen back over SSH with: sudo mkultra stop ${1}"
}
mk_guard_run() { # NAME MARK
    local i id rc save="" watch="" since=0 failed=0
    [ "${RESULTS_SAVE:-true}" = true ] && mk_results_in_memory "$1" && save=1
    id="$(mk_instance_id "$1")"
    while [ "$(mk_run_mark "$1")" = "$2" ] && [ "$(mk_instance_status "$1")" = active ]; do
        if [ -n "${watch}" ] && ! kill -0 "${watch}" 2>/dev/null; then
            if wait "${watch}"; then
                mk_info "$1 is shutting down - saving the agent's results"
                # the child waits a while for another try
                for (( i=1; i<=3; i++ )); do
                    # with the settings of now, also when one was taken out: who gets the results may have changed
                    rc=0; ( unset RESULTS_SAVE RESULTS_DIR RESULTS_USER FETCH_MAX_MB; mk_load_config; [ "${RESULTS_SAVE}" = true ] || exit 7; mk_results_save "$1" "$2" ) || rc=$?
                    [ "${rc}" = 1 ] && [ "${i}" -lt 3 ] && [ "$(mk_run_mark "$1")" = "$2" ] && [ "$(mk_instance_status "$1")" = active ] || break
                    mk_warn "that did not work - trying again"; sleep "${MK_GUARD_POLL:-2}"
                done
                case "${rc}" in
                    0) ;;
                    7) mk_info "not saved: RESULTS_SAVE was turned off" ;;
                    4) mk_err "some of the agent's results could not be read (see above)" ;;
                    *) mk_err "the agent's results could not be saved" ;;
                esac
                save=""
            elif [ $(( SECONDS - since )) -gt 60 ]; then failed=0
            # a child built before this, or one that does not answer now: less often
            else failed=$(( failed + 1 )); fi
            watch=""
        fi
        if [ -n "${save}" ] && [ -z "${watch}" ] && { [ "${failed}" -lt 10 ] || [ $(( SECONDS - since )) -ge "${MK_GUARD_RETRY:-30}" ]; }; then
            mk_py "${MK_ROOT}/lib/child-link.py" watch "${id}" 2>/dev/null & watch=$!; since="${SECONDS}"
        fi
        sleep "${MK_GUARD_POLL:-2}"
    done
    [ -z "${watch}" ] || kill "${watch}" 2>/dev/null
    [ -f "${MK_HANDOVER}" ] || return 0
    sleep 1         # its last console lines
    mk_info "$1 has ended - the host takes its devices back"
    # nobody can type on this host until that has worked: do not give up at once
    for (( i=1; i<=${MK_GUARD_TRIES:-20}; i++ )); do
        MK_CHILDREN_LOCK_WAIT=60 mk_children_locked _mk_guard_home "$1" "$2" && return 0
        if grep -q 'keeping its PCI devices' "${MK_RUN}/pool-degraded" 2>/dev/null; then
            mk_err "the kernel withheld $1's PCI devices because a CPU did not park - a reboot is required to recover the screen"
            return 1
        fi
        sleep "${MK_GUARD_PAUSE:-5}"
    done
    mk_err "the screen could not be taken back - over SSH: sudo mkultra stop --all --release, or restart this machine"
    return 1
}
_mk_guard_home() { # NAME MARK - 0 when nothing is left to give back
    if [ "$(mk_run_mark "$1")" = "$2" ] && mk_instance_exists "$1"; then mk_run_undo "$1" "$2" || return 1; fi
    mk_devices_home
    [ ! -f "${MK_HANDOVER}" ] || [ -n "$(mk_instances)" ]
}

# This run of the child goes, and then what was noted about the active child
mk_run_undo() { # NAME MARK
    [ "$(mk_run_mark "$1")" = "$2" ] || return 0        # another command was faster
    MK_STOP_ONLY="$1|$2" mk_instance_stop "$1" || return 1
    rm -f "${MK_RUN}/active-instance" "${MK_RUN}/active-instance.res"
}

mk_stop_all() { mk_children_locked _mk_stop_all "$@"; } # [release]
_mk_stop_all() {
    local n rc=0
    mk_mount_sysfs
    for n in $(mk_instances); do mk_instance_stop "${n}" || rc=1; done
    [ -n "$(mk_instances)" ] || rm -f "${MK_RUN}/active-instance" "${MK_RUN}/active-instance.res"
    # devices return to their host drivers when the pool is released
    # (mk_pool_release); while the pool is kept, it keeps them
    # (a screen that was handed over does not wait for that: mk_devices_home)
    if [ "${1:-}" = release ]; then mk_pool_release || rc=1; fi
    mk_devices_home
    return ${rc}
}
