#!/usr/bin/env bash
# monitor-hardware-isolation.sh - what can the child reach on this machine?
#
# One-shot, read-only check (mkultra audit runs it):
#   - IOMMU: required as soon as any device is configured for the child
#   - every configured device: present, has an IOMMU group, is not a bridge,
#     does not carry a disk the host is using; who drives it right now
#     (the pool's lease driver "mk_pciback" while it is handed over)
#   - devices that share an IOMMU group with a child device but are not in
#     the child's list
#   - the host's default-route network card is not among the child's devices
# Prints ✓ / ⚠ / ✗ lines; exit 1 if any ✗.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/../lib/common.sh"
. "${SCRIPT_DIR}/../lib/detect.sh"
. "${SCRIPT_DIR}/../lib/backend.sh"
mk_load_config
mk_require_root
fail=0

groups=$(ls /sys/kernel/iommu_groups 2>/dev/null | wc -l)
devs="$(mk_devices_resolve "$(mk_child_devices)" 2>/dev/null)" || { mk_err "configured child devices do not resolve to PCI devices: $(mk_child_devices)"; fail=1; devs=""; }

if [ "${groups}" -gt 0 ]; then mk_ok "IOMMU active (${groups} groups)"
elif [ -n "${devs}" ]; then mk_err "IOMMU not active, but devices are configured for the child (${devs}) - the launch will refuse them"; fail=1
else mk_warn "IOMMU not active (fine while no device is handed to the child)"; fi

if [ -z "${devs}" ]; then
    mk_ok "no devices configured for the child"
else
    hostdisks="$(mk_host_disks | tr '\n' ' ')"
    defif=$(awk '$2=="00000000"{print $1; exit}' /proc/net/route 2>/dev/null)
    defpci=""; [ -n "${defif}" ] && defpci="$(mk_pci_of_dev "${defif}" 2>/dev/null || true)"
    for d in ${devs}; do
        if [ ! -e "/sys/bus/pci/devices/${d}" ]; then mk_err "${d}: not present on this machine"; fail=1; continue; fi
        drv="$(basename "$(readlink -f "/sys/bus/pci/devices/${d}/driver" 2>/dev/null)" 2>/dev/null || true)"
        if [ "$(cut -c1-6 "/sys/bus/pci/devices/${d}/class" 2>/dev/null)" = 0x0604 ]; then mk_err "${d}: is a PCI bridge"; fail=1; continue; fi
        if [ ! -e "/sys/bus/pci/devices/${d}/iommu_group" ]; then
            if [ "${ALLOW_DEVICES_WITHOUT_IOMMU:-false}" = true ]; then mk_warn "${d}: no IOMMU group - DMA unrestricted (ALLOW_DEVICES_WITHOUT_IOMMU=true)"
            else mk_err "${d}: no IOMMU group - the launch will refuse it"; fail=1; fi
            continue
        fi
        bad=0
        for hd in ${hostdisks}; do
            [ "$(mk_pci_of_dev "${hd}" 2>/dev/null || true)" = "${d}" ] && { mk_err "${d}: carries /dev/${hd}, which the host is using"; fail=1; bad=1; }
        done
        [ -n "${defpci}" ] && [ "${defpci}" = "${d}" ] && { mk_err "${d}: is the host's default-route network card (${defif})"; fail=1; bad=1; }
        peers=""
        for p in $(mk_iommu_peers "${d}"); do
            [ "$(cut -c1-6 "/sys/bus/pci/devices/${p}/class" 2>/dev/null)" = 0x0604 ] && continue
            case " ${devs} " in *" ${p} "*) ;; *) peers+="${p} " ;; esac
        done
        [ -n "${peers}" ] && mk_warn "${d}: shares its IOMMU group with ${peers}(not in the child's device list)"
        [ "${bad}" = 0 ] && mk_ok "${d}: group $(mk_iommu_group_of "${d}"), driver now: ${drv:-none}$([ "${drv}" = "${MK_LEASE_DRIVER}" ] && echo ' (handed to the pool)')"
    done
fi
exit "${fail}"
