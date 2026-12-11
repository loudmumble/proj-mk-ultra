#!/usr/bin/env bash
# verify-iommu.sh - is the IOMMU able to confine the devices the child gets?
#
# The IOMMU is what stops a device handed to the child from reading and
# writing host memory (DMA). The launch refuses to hand over a device that
# has no IOMMU group; this script shows the same facts ahead of time.
#
#   1. IOMMU active: /sys/kernel/iommu_groups is populated (the one check
#      that counts - kernel messages and command-line words are advisory)
#   2. every configured child device: present, in a group, not a bridge;
#      other devices in its group are listed (they are confined together)
#   3. interrupt remapping (advisory, from the kernel log)
#
# Usage: sudo prevention/verify-iommu.sh        exit 1 if a check failed
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/../lib/common.sh"
. "${SCRIPT_DIR}/../lib/detect.sh"
. "${SCRIPT_DIR}/../lib/backend.sh"
mk_load_config
mk_require_root
fail=0

mk_step "IOMMU"
groups=$(ls /sys/kernel/iommu_groups 2>/dev/null | wc -l)
if [ "${groups}" -gt 0 ]; then
    mk_ok "active: ${groups} IOMMU groups"
else
    vendor=$(awk -F': ' '/^vendor_id/{print $2; exit}' /proc/cpuinfo)
    if [ "${vendor}" = AuthenticAMD ]; then how="enable 'IOMMU' / 'AMD-Vi' in the firmware setup (AMD needs no kernel parameter)"
    else how="enable 'VT-d' in the firmware setup and boot with intel_iommu=on (the PROJ-MK-ULTRA entries add it)"; fi
    mk_err "not active - no device can be handed to the child safely. To fix: ${how}"
    fail=1
fi
mk_info "kernel command line: $(grep -oE '(intel_iommu|amd_iommu|iommu)=[^ ]+' /proc/cmdline | tr '\n' ' ' | grep . || echo 'no iommu parameters')"
if mk_dmesg_has '([Ii][Rr][Qq]|[Ii]nterrupt) remapping.*enabled|Enabled IRQ remapping'; then
    mk_ok "interrupt remapping enabled (kernel log)"
else
    mk_info "interrupt remapping: not confirmed from the kernel log (it may have scrolled out; check: dmesg | grep -i remapping)"
fi

mk_step "Devices configured for the child"
devs="$(mk_devices_resolve "$(mk_child_devices)" 2>/dev/null)" || { mk_err "the configured devices do not resolve (sudo mkultra status shows them)"; devs=""; fail=1; }
if [ -z "${devs}" ]; then
    mk_info "none configured - nothing to hand over"
else
    for d in ${devs}; do
        if [ ! -e "/sys/bus/pci/devices/${d}" ]; then mk_err "${d}: not present"; fail=1; continue; fi
        name="$(mk_have lspci && lspci -s "${d}" 2>/dev/null | cut -d' ' -f2- || true)"
        if [ "$(cut -c1-6 "/sys/bus/pci/devices/${d}/class" 2>/dev/null)" = 0x0604 ]; then mk_err "${d} is a PCI bridge - it cannot be handed over"; fail=1; continue; fi
        g="$(mk_iommu_group_of "${d}")"
        if [ -z "${g}" ]; then mk_err "${d} ${name}: no IOMMU group - its DMA would be unrestricted"; fail=1; continue; fi
        peers="$(mk_iommu_peers "${d}")"; missing=""
        for p in ${peers}; do
            [ "$(cut -c1-6 "/sys/bus/pci/devices/${p}/class" 2>/dev/null)" = 0x0604 ] && continue
            case " ${devs} " in *" ${p} "*) ;; *) missing+="${p} " ;; esac
        done
        mk_ok "${d} ${name}: group ${g}"
        [ -n "${missing}" ] && mk_warn "${d} shares group ${g} with ${missing}- not in the child's device list (the installer adds group members; re-run its device step)"
    done
fi
echo
if [ "${fail}" = 0 ]; then mk_ok "IOMMU checks passed"; else mk_err "IOMMU checks failed"; fi
exit "${fail}"
