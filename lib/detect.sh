#!/usr/bin/env bash
# lib/detect.sh - environment scanner
#
# mk_detect_all writes ${MK_STATE}/detect.env (sourceable KEY="value" lines)
# plus ${MK_STATE}/cpu-map (logical-cpu apic-id core-type node, one per
# line) and prints nothing. mk_detect_report renders a human summary.
# mk_recommend derives installer defaults from the scan.
#
# Read-only: the scanner never changes system state.
#
# Test hook: MK_SYSROOT=/path/to/fixture reroots /proc, /sys, /etc and /boot
# reads so the scanner can be tested against captured machines.

[ -n "${MK_DETECT_LOADED:-}" ] && return 0
MK_DETECT_LOADED=1

_R="${MK_SYSROOT:-}"
_det_out=""
_det() { # KEY value
    local v="$2"
    v="${v//\\/\\\\}"; v="${v//\"/\\\"}"; v="${v//\$/\\\$}"; v="${v//\`/\\\`}"
    _det_out+="$1=\"${v}\""$'\n'
    printf -v "$1" '%s' "$2"
}

# --------------------------------------------------------------- system ---
_detect_os() {
    local ID="" ID_LIKE="" PRETTY_NAME="" VERSION_ID="" VERSION_CODENAME="" _osr=()
    # read in a subshell: os-release defines many more variables (NAME,
    # VERSION, ...) that must not leak into this shell
    if [ -f "${_R}/etc/os-release" ]; then
        # shellcheck disable=SC1090,SC1091
        mapfile -t _osr < <( . "${_R}/etc/os-release" 2>/dev/null; printf '%s\n' "${ID:-}" "${ID_LIKE:-}" "${PRETTY_NAME:-}" "${VERSION_ID:-}" "${VERSION_CODENAME:-}" )
        ID="${_osr[0]:-}"; ID_LIKE="${_osr[1]:-}"; PRETTY_NAME="${_osr[2]:-}"; VERSION_ID="${_osr[3]:-}"; VERSION_CODENAME="${_osr[4]:-}"
    fi
    _det DET_DISTRO_ID "${ID:-unknown}"
    _det DET_DISTRO_LIKE "${ID_LIKE:-}"
    _det DET_DISTRO_NAME "${PRETTY_NAME:-unknown}"
    _det DET_DISTRO_VERSION "${VERSION_ID:-}"
    local fam="unknown" pkg="unknown"
    case " ${ID} ${ID_LIKE} " in
        *" arch "*)                     fam=arch;   pkg=pacman ;;
        *" debian "*|*" ubuntu "*)      fam=debian; pkg=apt ;;
        *" fedora "*|*" rhel "*|*" centos "*) fam=fedora; pkg=dnf ;;
        *" suse "*|*" opensuse "*)      fam=suse;   pkg=zypper ;;
    esac
    _det DET_DISTRO_FAMILY "${fam}"
    _det DET_DISTRO_CODENAME "${VERSION_CODENAME:-}"
    _det DET_PKG "${pkg}"
    if [ -d "${_R}/run/systemd/system" ]; then _det DET_INIT systemd; else _det DET_INIT other; fi
    _det DET_HOSTNAME "$(cat "${_R}/etc/hostname" 2>/dev/null || uname -n 2>/dev/null || echo unknown)"
    _det DET_ARCH "$(uname -m 2>/dev/null || echo unknown)"
}

_detect_firmware_boot() {
    local fw=bios sb=unknown esp="" bl=unknown bls="" grubcfg="" grubmk="" ki=no
    [ -d "${_R}/sys/firmware/efi" ] && fw=uefi
    if [ "${fw}" = uefi ]; then
        local f
        f=$(ls "${_R}"/sys/firmware/efi/efivars/SecureBoot-* 2>/dev/null | head -1)
        if [ -n "${f}" ]; then
            # 4 bytes attributes + 1 byte value
            case "$(od -An -t u1 -j4 -N1 "${f}" 2>/dev/null | tr -d ' ')" in
                1) sb=enabled ;; 0) sb=disabled ;;
            esac
        elif mk_have mokutil && [ -z "${_R}" ]; then
            mokutil --sb-state 2>/dev/null | grep -qi enabled && sb=enabled || sb=disabled
        fi
    else
        sb=disabled
    fi
    # ESP: prefer bootctl's view, then common mountpoints
    if [ -z "${_R}" ] && mk_have bootctl; then
        esp=$(bootctl --print-esp-path 2>/dev/null || true)
    fi
    if [ -z "${esp}" ]; then
        local m
        for m in /efi /boot/efi /boot; do
            if [ -d "${_R}${m}/EFI" ]; then esp="${m}"; break; fi
        done
    fi
    # Bootloader in use
    if [ -n "${esp}" ] && { [ -f "${_R}${esp}/EFI/systemd/systemd-bootx64.efi" ] || [ -f "${_R}${esp}/loader/loader.conf" ]; }; then
        bl=systemd-boot
        bls="${esp}/loader/entries"
        # XBOOTLDR partition holds entries on some setups
        if [ -z "${_R}" ] && mk_have bootctl; then
            local xb; xb=$(bootctl --print-boot-path 2>/dev/null || true)
            [ -n "${xb}" ] && [ -d "${xb}/loader/entries" ] && bls="${xb}/loader/entries"
        fi
    fi
    for grubcfg in /boot/grub/grub.cfg /boot/grub2/grub.cfg; do
        [ -f "${_R}${grubcfg}" ] && break; grubcfg=""
    done
    # Both present (a leftover systemd-boot on the ESP of a GRUB machine, or
    # the reverse): systemd-boot says so itself in the LoaderInfo EFI
    # variable when it is the one that booted this session; GRUB sets none.
    if [ "${bl}" = systemd-boot ] && [ -n "${grubcfg}" ]; then
        local li; li=$(ls "${_R}"/sys/firmware/efi/efivars/LoaderInfo-* 2>/dev/null | head -1)
        if [ -z "${li}" ] || ! tr -d '\0' < "${li}" 2>/dev/null | grep -qi 'systemd-boot'; then bl=grub; fi
    fi
    if [ "${bl}" = unknown ] && [ -n "${grubcfg}" ]; then bl=grub; fi
    if mk_have grub-mkconfig; then grubmk=grub-mkconfig; elif mk_have grub2-mkconfig; then grubmk=grub2-mkconfig; fi
    [ -x "${_R}/usr/bin/kernel-install" ] || [ -x "${_R}/bin/kernel-install" ] && ki=yes
    _det DET_FIRMWARE "${fw}"
    _det DET_SECUREBOOT "${sb}"
    _det DET_ESP "${esp}"
    _det DET_BOOTLOADER "${bl}"
    _det DET_BLS_DIR "${bls}"
    _det DET_GRUB_CFG "${grubcfg}"
    _det DET_GRUB_MKCONFIG "${grubmk}"
    _det DET_KERNEL_INSTALL "${ki}"
    local initramfs=unknown
    if mk_have mkinitcpio || [ -f "${_R}/etc/mkinitcpio.conf" ]; then initramfs=mkinitcpio
    elif mk_have dracut || [ -d "${_R}/etc/dracut.conf.d" ]; then initramfs=dracut
    elif mk_have update-initramfs || [ -d "${_R}/etc/initramfs-tools" ]; then initramfs=initramfs-tools; fi
    _det DET_INITRAMFS "${initramfs}"
    # Is the boot menu shown at all? (systemd-boot timeout 0 / GRUB hidden)
    local menu=visible
    if [ "${bl}" = systemd-boot ] && [ -n "${esp}" ]; then
        local t; t=$(awk '$1=="timeout"{print $2}' "${_R}${esp}/loader/loader.conf" 2>/dev/null | tail -1)
        case "${t:-0}" in 0|"") menu=hidden ;; menu-force) menu=visible ;; esac
    elif [ "${bl}" = grub ]; then
        grep -qE '^GRUB_TIMEOUT_STYLE="?(hidden|countdown)"?' "${_R}/etc/default/grub" 2>/dev/null && menu=hidden
        grep -qE '^GRUB_TIMEOUT="?0*"?[[:space:]]*$' "${_R}/etc/default/grub" 2>/dev/null && menu=hidden
    fi
    _det DET_BOOT_MENU "${menu}"
    local espfree=""
    [ -n "${esp}" ] && [ -z "${_R}" ] && espfree=$(df -Pm "${esp}" 2>/dev/null | awk 'NR==2{print $4}')
    _det DET_ESP_FREE_MIB "${espfree}"
    local ucode=""
    local u
    for u in /boot/intel-ucode.img /boot/amd-ucode.img; do [ -f "${_R}${u}" ] && ucode+="${u} "; done
    _det DET_UCODE_IMAGES "${ucode% }"
}

# Strip parameters we manage; keep the rest (root=, rootflags=, cryptdevice=,
# rd.luks.*, resume=, quiet...). This is how the host entries inherit a
# working root stack on any machine without us re-deriving LUKS/LVM/btrfs.
mk_cmdline_strip() {
    local out="" p
    for p in $1; do
        case "${p}" in
            BOOT_IMAGE=*|initrd=*|mkultra.*|movablecore=*|kernelcore=*|intel_iommu=*|amd_iommu=*|iommu=*|module.sig_enforce=*) ;;
            *) out+="${p} " ;;
        esac
    done
    echo "${out% }"
}

_detect_kernel() {
    local cmdline running
    cmdline=$(cat "${_R}/proc/cmdline" 2>/dev/null)
    running=$(cat "${_R}/proc/sys/kernel/osrelease" 2>/dev/null || uname -r)
    _det DET_CMDLINE "${cmdline}"
    _det DET_CMDLINE_BASE "$(mk_cmdline_strip "${cmdline}")"
    _det DET_CMDLINE_MOVABLECORE "$(grep -oE '(^| )movablecore=[^ ]+' <<< "${cmdline}" | sed 's/.*=//')"
    _det DET_CMDLINE_IOMMU "$(grep -oE '(intel|amd)_iommu=[^ ]+' <<< "${cmdline}" | head -1)"
    _det DET_CMDLINE_AUTOLAUNCH "$(grep -oE 'mkultra\.autolaunch=[^ ]+' <<< "${cmdline}" | sed 's/.*=//')"
    _det DET_RUNNING_KERNEL "${running}"
    local running_mk=no
    if [ -d "${_R}${MK_SYSFS}" ] || grep -qw multikernel "${_R}/proc/filesystems" 2>/dev/null; then running_mk=yes
    elif mk_kconfig_has "${running}" CONFIG_MULTIKERNEL=y; then running_mk=yes; fi
    _det DET_RUNNING_IS_MK "${running_mk}"
    # Installed multikernel kernels: any version whose config enables it
    local v found="" d
    for d in "${_R}"/lib/modules/*/; do
        v=$(basename "${d}")
        mk_kconfig_has "${v}" CONFIG_MULTIKERNEL=y && found+="${v} "
    done
    _det DET_MK_KERNELS "${found% }"
    local best=""
    if [ "${running_mk}" = yes ]; then best="${running}"; else best="$(echo "${found}" | tr ' ' '\n' | awk 'NF' | sort -V | tail -1)"; fi
    # one that cannot reach a child is only taken when there is no other
    if [ -n "${best}" ] && ! mk_kconfig_link "${best}"; then
        for v in $(echo "${found}" | tr ' ' '\n' | sort -V); do ! mk_kconfig_link "${v}" || best="${v}"; done
    fi
    _det DET_MK_KERNEL "${best}"
    _det DET_MK_VMLINUZ "$( [ -n "${best}" ] && mk_kernel_image "${best}")"
    _det DET_MK_INITRD "$( [ -n "${best}" ] && mk_kernel_initrd "${best}")"
    local missing=""
    if [ -n "${best}" ]; then
        local o
        for o in CONFIG_MULTIKERNEL=y CONFIG_MKTTY=y CONFIG_MEMORY_HOTPLUG=y CONFIG_MEMORY_HOTREMOVE=y CONFIG_CONTIG_ALLOC=y CONFIG_KEXEC_FILE=y; do
            mk_kconfig_has "${best}" "${o}" || missing+="${o%%=*} "
        done
        # the child is confined by lockdown + signed modules (lib/backend.sh)
        for o in CONFIG_SECURITY_LOCKDOWN_LSM=y CONFIG_MODULE_SIG_ALL=y; do
            mk_kconfig_has "${best}" "${o}" || missing+="${o%%=*} "
        done
    fi
    [ -z "${best}" ] || mk_kconfig_link "${best}" || missing+="CONFIG_MULTIKERNEL_VSOCKETS "
    _det DET_MK_CONFIG_MISSING "${missing% }"
    _det DET_TAINT "$(cat "${_R}/proc/sys/kernel/tainted" 2>/dev/null || echo unknown)"
}

# mk_kconfig_has KVER CONFIG_X=y - checks every place a kernel config lives
# Can this kernel reach a child (its audit, results and model)? Kernels built
# before 2026-12-23 may lack that part.
mk_kconfig_link() { mk_kconfig_has "$1" 'CONFIG_VSOCKETS=[ym]' && mk_kconfig_has "$1" 'CONFIG_MULTIKERNEL_VSOCKETS=[ym]'; } # KVER
# Can graphics drivers start in a child of this kernel? (patches/0002)
mk_kconfig_screen() { mk_kconfig_has "$1" CONFIG_MULTIKERNEL_DISPLAY=y; } # KVER
mk_kconfig_has() {
    local v="$1" opt="$2" f
    for f in "${_R}/boot/config-${v}" "${_R}/lib/modules/${v}/config" "${_R}/lib/modules/${v}/build/.config"; do
        [ -f "${f}" ] && { grep -qx "${opt}" "${f}"; return; }
    done
    if [ -z "${_R}" ] && [ "${v}" = "$(uname -r)" ] && [ -r /proc/config.gz ]; then
        zcat /proc/config.gz 2>/dev/null | grep -qx "${opt}"; return
    fi
    return 1
}

mk_kernel_image() {
    local v="$1" c
    for c in "/boot/vmlinuz-${v}" "/lib/modules/${v}/vmlinuz" "/usr/lib/modules/${v}/vmlinuz" "/boot/vmlinuz-mkultra-${v}"; do
        [ -f "${_R}${c}" ] && { echo "${c}"; return 0; }
    done
    # Arch installs as /boot/vmlinuz-<pkgbase>; match by embedded version string
    for c in /boot/vmlinuz-*; do
        [ -f "${_R}${c}" ] || continue
        if [ -z "${_R}" ] && mk_have file && file -b "${c}" 2>/dev/null | grep -qF "version ${v} "; then echo "${c}"; return 0; fi
    done
    return 1
}

mk_kernel_initrd() {
    local v="$1" c
    for c in "/boot/initramfs-${v}.img" "/boot/initrd.img-${v}" "/boot/initramfs-mkultra-${v}.img" "/boot/initrd-${v}"; do
        [ -f "${_R}${c}" ] && { echo "${c}"; return 0; }
    done
    return 1
}

_detect_tools() {
    local kerf="" kv=""
    kerf=$(command -v kerf 2>/dev/null || true)
    [ -z "${kerf}" ] && [ -x /usr/local/bin/kerf ] && kerf=/usr/local/bin/kerf
    [ -z "${kerf}" ] && [ -x /root/.local/bin/kerf ] && kerf=/root/.local/bin/kerf
    [ -z "${kerf}" ] && [ -x "${MK_PREFIX}/venv/bin/kerf" ] && kerf="${MK_PREFIX}/venv/bin/kerf"
    [ -n "${kerf}" ] && [ -z "${_R}" ] && kv=$("${kerf}" --version 2>/dev/null | head -1 || true)
    _det DET_KERF "${kerf}"
    _det DET_KERF_VERSION "${kv}"
    local t miss=""
    for t in dtc git make gcc bison flex bc perl parted mkfs.fat mkfs.ext4 rsync python3 lsblk udevadm; do
        mk_have "${t}" || miss+="${t} "
    done
    _det DET_TOOLS_MISSING "${miss% }"
    local srcfree=""
    if [ -z "${_R}" ]; then
        local d="${KERNEL_SRC:-/opt/multikernel/linux}"
        while [ ! -d "${d}" ] && [ "${d}" != "/" ]; do d=$(dirname "${d}"); done
        srcfree=$(df -Pm "${d}" 2>/dev/null | awk 'NR==2{print $4}')
    fi
    _det DET_BUILD_FREE_MIB "${srcfree}"
    _det DET_TUI "$(mk_have whiptail && echo whiptail || { mk_have dialog && echo dialog || echo plain; })"
    local sshd=no
    if [ -z "${_R}" ] && mk_have systemctl; then
        { systemctl is-active --quiet sshd 2>/dev/null || systemctl is-active --quiet ssh 2>/dev/null; } && sshd=yes
    fi
    _det DET_SSHD_ACTIVE "${sshd}"
}

# ------------------------------------------------------------------ CPU ---
_detect_cpu() {
    local vendor model
    vendor=$(awk -F': ' '/^vendor_id/{print $2; exit}' "${_R}/proc/cpuinfo")
    model=$(awk -F': ' '/^model name/{print $2; exit}' "${_R}/proc/cpuinfo")
    case "${vendor}" in GenuineIntel) vendor=intel ;; AuthenticAMD) vendor=amd ;; *) vendor=other ;; esac
    _det DET_CPU_VENDOR "${vendor}"
    _det DET_CPU_MODEL "${model}"
    _det DET_CPU_ONLINE "$(cat "${_R}/sys/devices/system/cpu/online" 2>/dev/null)"
    _det DET_CPU_COUNT "$(mk_list_expand "$(cat "${_R}/sys/devices/system/cpu/online" 2>/dev/null || echo 0)" | wc -w)"
    _det DET_VIRT_FLAG "$(grep -m1 -oE '\b(vmx|svm)\b' "${_R}/proc/cpuinfo" 2>/dev/null || echo none)"
    local hybrid=no pcores="" ecores=""
    if [ -f "${_R}/sys/devices/cpu_core/cpus" ] && [ -f "${_R}/sys/devices/cpu_atom/cpus" ]; then
        hybrid=yes
        pcores=$(cat "${_R}/sys/devices/cpu_core/cpus"); ecores=$(cat "${_R}/sys/devices/cpu_atom/cpus")
    fi
    _det DET_CPU_HYBRID "${hybrid}"
    _det DET_CPU_PCORES "${pcores}"
    _det DET_CPU_ECORES "${ecores}"
    local nodes; nodes=$(ls -d "${_R}"/sys/devices/system/node/node[0-9]* 2>/dev/null | wc -l)
    _det DET_NUMA_NODES "${nodes:-1}"
    local smt; smt=$(cat "${_R}/sys/devices/system/cpu/smt/active" 2>/dev/null || echo 0)
    _det DET_SMT "$([ "${smt}" = 1 ] && echo yes || echo no)"
    # cpu-map: logical apicid coretype node core_id siblings
    local map="" cpu apic type node core sib
    while read -r cpu apic; do
        type=std
        if [ "${hybrid}" = yes ]; then
            grep -qw "${cpu}" <<< "$(mk_list_expand "${pcores}")" && type=P || type=E
        fi
        node=$(basename "$(ls -d "${_R}/sys/devices/system/cpu/cpu${cpu}"/node[0-9]* 2>/dev/null | head -1)" 2>/dev/null); node="${node#node}"
        core=$(cat "${_R}/sys/devices/system/cpu/cpu${cpu}/topology/core_id" 2>/dev/null || echo "${cpu}")
        sib=$(cat "${_R}/sys/devices/system/cpu/cpu${cpu}/topology/thread_siblings_list" 2>/dev/null || echo "${cpu}")
        map+="${cpu} ${apic} ${type} ${node:-0} ${core} ${sib}"$'\n'
    done < <(awk '/^processor/{p=$3} /^apicid/{print p, $3}' "${_R}/proc/cpuinfo")
    DET_CPU_MAP_TEXT="${map}"
}

# ---------------------------------------------------------------- memory ---
_detect_memory() {
    local total_kb movable=0 found=0 line
    total_kb=$(awk '/^MemTotal/{print $2}' "${_R}/proc/meminfo")
    _det DET_MEM_TOTAL_MIB "$(( total_kb / 1024 ))"
    # Physical size: firmware/kernel reservations hide a few %; round up to 2 GiB
    local gib=$(( (total_kb + 1048575) / 1048576 ))
    _det DET_MEM_PHYS_GIB "$(( (gib + 1) / 2 * 2 ))"
    while IFS= read -r line; do
        case "${line}" in
            *zone*Movable*) found=1 ;;
            *"present "*) if [ "${found}" = 1 ]; then movable=$(( movable + ${line##*[[:space:]]} )); found=0; fi ;;
        esac
    done < "${_R}/proc/zoneinfo"
    _det DET_ZONE_MOVABLE_MIB "$(( movable * 4 / 1024 ))"
}

# ------------------------------------------------------------- IOMMU/PCI ---
_detect_iommu() {
    local groups=0
    [ -d "${_R}/sys/kernel/iommu_groups" ] && groups=$(ls "${_R}/sys/kernel/iommu_groups" 2>/dev/null | wc -l)
    _det DET_IOMMU_GROUPS "${groups}"
    _det DET_IOMMU_ACTIVE "$([ "${groups}" -gt 0 ] && echo yes || echo no)"
    # Intel's IOMMU is off unless intel_iommu=on. AMD-Vi is on by default
    # whenever firmware enables it ("amd_iommu=on" is not a valid value);
    # iommu=pt keeps host DMA fast on both.
    case "${DET_CPU_VENDOR}" in
        amd) _det DET_IOMMU_PARAM "iommu=pt" ;;
        *)   _det DET_IOMMU_PARAM "intel_iommu=on iommu=pt" ;;
    esac
}

_pci_attr() { cat "${_R}/sys/bus/pci/devices/$1/$2" 2>/dev/null; }
_pci_driver() { basename "$(readlink -f "${_R}/sys/bus/pci/devices/$1/driver" 2>/dev/null)" 2>/dev/null || echo none; }
_pci_name() {
    if [ -z "${_R}" ] && mk_have lspci; then lspci -s "$1" 2>/dev/null | cut -d' ' -f2- | sed 's/^[^:]*: //'
    else echo "vendor $(_pci_attr "$1" vendor) device $(_pci_attr "$1" device)"; fi
}

# Holds: what the host loses if this PCI function is handed to the child
_pci_holds() {
    local bdf="$1" holds="" d rd
    for rd in ${DET_ROOT_DISKS}; do
        # the controller, anything it sits behind (bridge, VMD), and anything
        # the IOMMU can only move together with those
        if [ "$(mk_pci_of_dev "${rd}" 2>/dev/null)" = "${bdf}" ] || mk_pci_carries_disk "${bdf}" "${rd}"; then holds+="host-root-disk,"; break; fi
    done
    for d in ${_DET_KBD_PCI}; do [ "${d}" = "${bdf}" ] && { holds+="keyboard,"; break; }; done
    [ -n "${_DET_DEFAULT_NIC_PCI}" ] && [ "${_DET_DEFAULT_NIC_PCI}" = "${bdf}" ] && holds+="default-network,"
    [ "$(_pci_attr "${bdf}" boot_vga)" = 1 ] && holds+="boot-display,"
    echo "${holds%,}"
}

_detect_pci() {
    # keyboards -> owning PCI function (input devices bound to the kbd handler)
    _DET_KBD_PCI=""
    local blk p
    while IFS= read -r -d '' blk; do
        grep -q 'Handlers=.*\bkbd\b' <<< "${blk}" || continue
        # a real keyboard autorepeats (EV_REP, bit 20); power buttons, mice
        # and headsets with a few media keys also use the kbd handler
        local ev; ev=$(sed -n 's/^B: EV=//p' <<< "${blk}" | head -1)
        [[ "${ev}" =~ ^[0-9a-fA-F]+$ ]] && [ $(( 16#${ev} & 0x100000 )) -ne 0 ] || continue
        p=$(grep -E '^S: Sysfs=' <<< "${blk}" | grep -oE "${MK_PCI_RE}" | tail -1)
        [ -n "${p}" ] && _DET_KBD_PCI+="${p} "
    done < <(awk 'BEGIN{RS=""; ORS="\0"} {print}' "${_R}/proc/bus/input/devices" 2>/dev/null)
    _DET_KBD_PCI="$(echo "${_DET_KBD_PCI}" | tr ' ' '\n' | grep . | sort -u | tr '\n' ' ')"
    # default-route NIC
    local defif=""
    defif=$(awk '$2=="00000000"{print $1; exit}' "${_R}/proc/net/route" 2>/dev/null)
    _det DET_NET_DEFAULT_IF "${defif}"
    _DET_DEFAULT_NIC_PCI="$( [ -n "${defif}" ] && mk_pci_of_dev "${defif}" 2>/dev/null)"

    local gpus="" usbs="" nics="" stors="" dev cls bdf drv grp holds name
    for dev in "${_R}"/sys/bus/pci/devices/*; do
        [ -e "${dev}" ] || continue
        bdf=$(basename "${dev}"); cls=$(_pci_attr "${bdf}" class)
        drv=$(_pci_driver "${bdf}"); grp=$(mk_iommu_group_of "${bdf}")
        case "${cls}" in
            0x03*)   name=$(_pci_name "${bdf}"); holds=$(_pci_holds "${bdf}"); gpus+="${bdf}|${drv}|${grp:-none}|${holds}|${name}"$'\n' ;;
            0x0c0340|0x0c0330|0x0c0320|0x0c0310) name=$(_pci_name "${bdf}"); holds=$(_pci_holds "${bdf}"); usbs+="${bdf}|${drv}|${grp:-none}|${holds}|${name}"$'\n' ;;
            0x02*)   name=$(_pci_name "${bdf}"); holds=$(_pci_holds "${bdf}"); nics+="${bdf}|${drv}|${grp:-none}|${holds}|${name}"$'\n' ;;
            0x0108*|0x0106*|0x0104*|0x0107*|0x0101*|0x0100*|0x0805*) name=$(_pci_name "${bdf}"); holds=$(_pci_holds "${bdf}"); stors+="${bdf}|${drv}|${grp:-none}|${holds}|${name}"$'\n' ;;
            0xff00*) [ "${drv}" = rtsx_pci ] && { name=$(_pci_name "${bdf}"); holds=$(_pci_holds "${bdf}"); stors+="${bdf}|${drv}|${grp:-none}|${holds}|${name}"$'\n'; } ;;
        esac
    done
    _det DET_GPUS "${gpus%$'\n'}"
    _det DET_USB_CONTROLLERS "${usbs%$'\n'}"
    _det DET_NICS "${nics%$'\n'}"
    _det DET_STORAGE_CONTROLLERS "${stors%$'\n'}"
    _det DET_KEYBOARD_PCI "$(echo ${_DET_KBD_PCI})"
}

# Devices sharing an IOMMU group must move together; report group peers.
mk_iommu_peers() {
    local bdf; bdf="$(mk_pci_full "$1")"
    local g; g=$(mk_iommu_group_of "${bdf}")
    [ -n "${g}" ] || return 0
    ls "${_R}/sys/kernel/iommu_groups/${g}/devices" 2>/dev/null | grep -v "^${bdf}\$" | tr '\n' ' '
}

# ---------------------------------------------------------------- disks ---
_detect_disks() {
    local rootsrc; rootsrc=$(findmnt -nvo SOURCE / 2>/dev/null)
    _det DET_ROOT_SOURCE "${rootsrc}"
    _det DET_ROOT_FSTYPE "$(findmnt -nro FSTYPE / 2>/dev/null)"
    _det DET_ROOT_DISKS "$(mk_root_disks | tr '\n' ' ' | sed 's/ $//')"
    local stack; stack=$(lsblk -snro TYPE "${rootsrc}" 2>/dev/null | tr '\n' ' ')
    _det DET_ROOT_CRYPT "$(grep -qw crypt <<< "${stack}" && echo yes || echo no)"
    _det DET_ROOT_LVM "$(grep -qw lvm <<< "${stack}" && echo yes || echo no)"
    local boot_disks; boot_disks=$(for m in /boot /efi /boot/efi; do s=$(findmnt -nvo SOURCE "${m}" 2>/dev/null) && [ -n "${s}" ] && mk_disks_under "${s}"; done | sort -u | tr '\n' ' ')
    _det DET_BOOT_DISKS "${boot_disks% }"
    # Candidate child disks: whole disks not backing / or /boot, not zram/loop
    # host = anything the host has mounted or swaps on (root, /boot, /home on
    # a second disk, ...): never offered as the child disk
    local hostdisks; hostdisks="$(mk_host_disks | tr '\n' ' ')"
    _det DET_HOST_DISKS "${hostdisks% }"
    local disks="" name size tran rm model ro byid mkpart host line
    # -P (KEY="value" pairs): columns can be empty and models contain spaces
    while IFS= read -r line; do
        name=$(sed -n 's/.*\bNAME="\([^"]*\)".*/\1/p' <<< "${line}");  size=$(sed -n 's/.*\bSIZE="\([^"]*\)".*/\1/p' <<< "${line}")
        tran=$(sed -n 's/.*\bTRAN="\([^"]*\)".*/\1/p' <<< "${line}");  rm=$(sed -n 's/.*\bRM="\([^"]*\)".*/\1/p' <<< "${line}")
        ro=$(sed -n 's/.*\bRO="\([^"]*\)".*/\1/p' <<< "${line}");      model=$(sed -n 's/.*\bMODEL="\([^"]*\)".*/\1/p' <<< "${line}")
        [ -n "${name}" ] || continue
        case "${name}" in zram*|loop*|sr*|ram*|fd*) continue ;; esac
        host=no
        grep -qw "${name}" <<< "${DET_ROOT_DISKS} ${boot_disks} ${hostdisks}" && host=yes
        byid=$(mk_byid "/dev/${name}")
        mkpart=$(lsblk -nro PARTLABEL "/dev/${name}" 2>/dev/null | grep -c '^mkultra-' || true)
        model="${model//|/ }"
        disks+="${name}|${size}|${tran:-?}|${rm:-0}|${ro:-0}|${host}|${mkpart:-0}|${byid}|${model:-?}"$'\n'
    done < <(lsblk -dnPo NAME,SIZE,TRAN,RM,RO,MODEL 2>/dev/null)
    _det DET_DISKS "${disks%$'\n'}"
}

# ------------------------------------------------------- multikernel state ---
_detect_mk_state() {
    local mounted=no inst=""
    if [ -d "${MK_SYSFS}" ] && mountpoint -q "${MK_SYSFS}" 2>/dev/null; then mounted=yes; fi
    if [ "${mounted}" = yes ] && [ -d "${MK_SYSFS}/instances" ]; then
        local d
        for d in "${MK_SYSFS}"/instances/*; do
            [ -d "${d}" ] || continue
            inst+="$(basename "${d}"):$(cat "${d}/status" 2>/dev/null || echo ?) "
        done
    fi
    _det DET_MK_SYSFS_MOUNTED "${mounted}"
    _det DET_MK_INSTANCES "${inst% }"
    local existing=no
    [ -f "${MK_ETC}/mkultra.conf" ] && existing=yes
    _det DET_EXISTING_INSTALL "${existing}"
}

# ------------------------------------------------------------------ main ---
mk_detect_all() {
    _det_out=""
    _detect_os
    _detect_firmware_boot
    _detect_kernel
    _detect_tools
    _detect_cpu
    _detect_memory
    _detect_iommu
    _detect_disks
    _detect_pci
    _detect_mk_state
    mk_recommend
    _det DET_TIMESTAMP "$(date -Iseconds)"
    if [ "${MK_DETECT_NO_WRITE:-0}" != "1" ]; then
        mkdir -p "${MK_STATE}"
        printf '%s' "${_det_out}" > "${MK_STATE}/detect.env"
        # The CPU map is only trustworthy BEFORE CPUs are parked in the pool:
        # keep the first complete map so post-pool translations stay correct.
        # (a map with at least as many CPUs replaces the stored one, so a
        # changed machine is picked up; a shorter one means CPUs are parked)
        if [ ! -s "${MK_STATE}/cpu-map" ] || [ "$(wc -l < "${MK_STATE}/cpu-map")" -le "$(printf '%s' "${DET_CPU_MAP_TEXT}" | grep -c . || true)" ]; then
            printf '%s' "${DET_CPU_MAP_TEXT}" > "${MK_STATE}/cpu-map"
        fi
    fi
}

mk_detect_load() {
    local f="${MK_STATE}/detect.env"
    [ -f "${f}" ] || return 0
    # sourced as root by services: same rule as the config file
    if [ "$(id -u)" = 0 ] && ! mk_conf_trusted "${f}"; then
        mk_warn "ignoring ${f}: not owned by root or group/world-writable (run: sudo mkultra detect)"
        return 0
    fi
    # shellcheck disable=SC1090
    . "${f}"
}

# ------------------------------------------------------- recommendations ---
# Memory model (generalises the reference build: 128G -> 80G child):
#   host_keep = max(8G, 10% of RAM)        non-movable host base
#   zone      = phys - host_keep           ZONE_MOVABLE (movablecore=)
#   slack     = max(4G, 50% of zone)       contiguous-scan slack
#   child     = zone - slack
# The pool probe (mkultra pool probe) refines this on the real machine.
mk_recommend() {
    local phys="${DET_MEM_PHYS_GIB:-0}" keep zone slack child
    keep=$(( phys / 10 )); [ "${keep}" -lt 8 ] && keep=8
    zone=$(( phys - keep )); [ "${zone}" -lt 0 ] && zone=0
    # Half the zone, not 30%: on a 96 GB laptop a 59 GB pool out of an 85 GB
    # zone (30% slack) was found once in 35 s and not at all on the next boot
    # (three minutes of searching, then -ENOMEM).
    slack=$(( (zone + 1) / 2 )); [ "${slack}" -lt 4 ] && slack=4
    child=$(( zone - slack )); [ "${child}" -lt 0 ] && child=0
    _det REC_CHILD_MEMORY "$([ "${child}" -ge 2 ] && echo "${child}G" || echo "")"
    _det REC_MOVABLECORE "$([ "${child}" -ge 2 ] && echo "${zone}G" || echo "")"
    _det REC_SMOKE_MEMORY "$([ "${child}" -ge 4 ] && echo 4G || echo 2G)"

    # CPU split: host keeps whole cores starting at CPU0 - ~25% of CPUs,
    # min 2, max 8 logical. Hybrid Intel: host keeps E-cores first (child
    # gets the P-cores) when there are enough of them.
    local all host="" child_cpus="" n cnt want
    all=$(mk_list_expand "${DET_CPU_ONLINE:-0}")
    cnt=$(wc -w <<< "${all}")
    want=$(( (cnt + 3) / 4 )); [ "${want}" -lt 2 ] && want=2; [ "${want}" -gt 8 ] && want=8
    if [ "${cnt}" -lt 3 ]; then
        _det REC_CHILD_CPUS ""; _det REC_SMOKE_CPUS ""; _det REC_HOST_CPUS "${DET_CPU_ONLINE}"
    else
        local order="${all}"
        if [ "${DET_CPU_HYBRID}" = yes ] && [ "$(mk_list_expand "${DET_CPU_ECORES}" | wc -w)" -ge "${want}" ]; then
            order="$(mk_list_expand "${DET_CPU_ECORES}") $(mk_list_expand "${DET_CPU_PCORES}")"
        fi
        # take whole SMT sibling groups for the host, CPU0's group first
        local sib picked=" "
        for n in 0 ${order}; do
            [ "$(wc -w <<< "${host}")" -ge "${want}" ] && break
            case "${picked}" in *" ${n} "*) continue ;; esac
            sib=$(awk -v c="${n}" '$1==c{print $6}' <<< "${DET_CPU_MAP_TEXT}")
            local s
            for s in $(mk_list_expand "${sib:-${n}}"); do
                case "${picked}" in *" ${s} "*) ;; *) host+="${s} "; picked+="${s} " ;; esac
            done
        done
        for n in ${all}; do case "${picked}" in *" ${n} "*) ;; *) child_cpus+="${n} " ;; esac; done
        _det REC_HOST_CPUS "$(mk_list_compress "${host}")"
        _det REC_CHILD_CPUS "$(mk_list_compress "${child_cpus}")"
        # smoke test: first 2 child CPUs
        _det REC_SMOKE_CPUS "$(mk_list_compress "$(echo ${child_cpus} | cut -d' ' -f1-2)")"
    fi

    # Child disk candidates: not host, not read-only, not already a host fs -
    # and on a controller that can leave the host. A disk whose controller
    # sits behind the same bridge/VMD as a host disk, or in its IOMMU group,
    # cannot be handed over without taking the host's disk along.
    local cand="" tied="" name host ro cpci hd t
    while IFS='|' read -r name _ _ _ ro host _ _ _; do
        [ -n "${name}" ] || continue
        [ "${host}" = no ] && [ "${ro}" = 0 ] || continue
        t=""
        if [ -z "${_R}" ]; then
            cpci="$(mk_pci_of_dev "${name}" 2>/dev/null || true)"
            if [ -n "${cpci}" ]; then
                for hd in ${DET_HOST_DISKS:-${DET_ROOT_DISKS:-}}; do mk_pci_carries_disk "${cpci}" "${hd}" && { t="${hd}"; break; }; done
            fi
        fi
        if [ -n "${t}" ]; then tied+="${name} "; else cand+="${name} "; fi
    done <<< "${DET_DISKS}"
    _det REC_CHILD_DISK_CANDIDATES "${cand% }"
    _det REC_CHILD_DISK_TIED "${tied% }"

    # Readiness verdict
    local blockers=""
    [ "${DET_FIRMWARE}" = uefi ] || [ "${DET_BOOTLOADER}" = grub ] || blockers+="no-supported-bootloader "
    [ "${DET_BOOTLOADER}" = unknown ] && blockers+="bootloader-unknown "
    [ "${DET_INIT}" = systemd ] || blockers+="not-systemd "
    [ "${cnt}" -ge 3 ] || blockers+="too-few-cpus "
    [ "${child}" -ge 2 ] || blockers+="too-little-ram "
    [ "${DET_ARCH:-x86_64}" = x86_64 ] || blockers+="not-x86_64 "
    _det REC_BLOCKERS "${blockers% }"
}

# --------------------------------------------------------------- report ---
mk_detect_report() {
    mk_detect_load
    local tied_line=""
    if [ -n "${REC_CHILD_DISK_TIED:-}" ]; then
        tied_line=$'\n'"  Not usable        ${REC_CHILD_DISK_TIED}  (same controller path or IOMMU group as the host's disk)"
    fi
    cat <<EOF
PROJ-MK-ULTRA environment scan  (${DET_TIMESTAMP:-now})

System
  Distribution      ${DET_DISTRO_NAME} [${DET_DISTRO_FAMILY}, ${DET_PKG}]
  Firmware / SB     ${DET_FIRMWARE} / Secure Boot ${DET_SECUREBOOT}
  Bootloader        ${DET_BOOTLOADER}  ESP=${DET_ESP:-?}  entries=${DET_BLS_DIR:-${DET_GRUB_CFG:-?}}
  Initramfs tool    ${DET_INITRAMFS}
  Boot menu         ${DET_BOOT_MENU}$( [ "${DET_BOOT_MENU}" = hidden ] && echo '  (the installer can make it visible)')
  Free space        build dir ${DET_BUILD_FREE_MIB:-?} MiB, ESP ${DET_ESP_FREE_MIB:-?} MiB
  Running kernel    ${DET_RUNNING_KERNEL}  (multikernel: ${DET_RUNNING_IS_MK})
  MK kernels found  ${DET_MK_KERNELS:-none}
  MK config gaps    ${DET_MK_CONFIG_MISSING:-none}
  kerf              ${DET_KERF:-not installed} ${DET_KERF_VERSION}
  Missing tools     ${DET_TOOLS_MISSING:-none}
  SSH daemon        ${DET_SSHD_ACTIVE}

CPU / memory
  CPU               ${DET_CPU_MODEL} (${DET_CPU_VENDOR}, ${DET_CPU_COUNT} online, hybrid=${DET_CPU_HYBRID}, NUMA nodes=${DET_NUMA_NODES})
  Virtualisation    ${DET_VIRT_FLAG}  (informational: multikernel uses no hypervisor)
  RAM               ${DET_MEM_TOTAL_MIB} MiB visible (~${DET_MEM_PHYS_GIB} GiB physical)
  ZONE_MOVABLE now  ${DET_ZONE_MOVABLE_MIB} MiB  (cmdline movablecore=${DET_CMDLINE_MOVABLECORE:-none})
  IOMMU             active=${DET_IOMMU_ACTIVE} groups=${DET_IOMMU_GROUPS} cmdline=${DET_CMDLINE_IOMMU:-none} -> will use "${DET_IOMMU_PARAM}"

Root filesystem
  Source            ${DET_ROOT_SOURCE} (${DET_ROOT_FSTYPE}, LUKS=${DET_ROOT_CRYPT}, LVM=${DET_ROOT_LVM})
  On disk(s)        ${DET_ROOT_DISKS}   boot on: ${DET_BOOT_DISKS:-same}   all disks in use by the host: ${DET_HOST_DISKS:-?}
  Inherited cmdline ${DET_CMDLINE_BASE}

Disks  (name | size | transport | removable | read-only | host | mkultra-labels | by-id | model)
$(sed 's/^/  /' <<< "${DET_DISKS}")

GPUs   (pci | driver | iommu-group | host-depends-on | name)
$(sed 's/^/  /' <<< "${DET_GPUS:-  none}")
USB controllers
$(sed 's/^/  /' <<< "${DET_USB_CONTROLLERS:-  none}")
Network
$(sed 's/^/  /' <<< "${DET_NICS:-  none}")
Storage controllers
$(sed 's/^/  /' <<< "${DET_STORAGE_CONTROLLERS:-  none}")
Keyboards on PCI    ${DET_KEYBOARD_PCI:-none}

Recommendations
  Host CPUs         ${REC_HOST_CPUS}
  Child CPUs        ${REC_CHILD_CPUS:-none (too few CPUs)}
  Child memory      ${REC_CHILD_MEMORY:-none (too little RAM)}   movablecore=${REC_MOVABLECORE:-n/a}
  Smoke test        CPUs ${REC_SMOKE_CPUS:-n/a}, ${REC_SMOKE_MEMORY}, no devices
  Child disk picks  ${REC_CHILD_DISK_CANDIDATES:-none - in-memory child only}${tied_line}
  Blockers          ${REC_BLOCKERS:-none}
EOF
}
