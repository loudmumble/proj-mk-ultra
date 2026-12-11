#!/usr/bin/env bash
# setup-network-isolation.sh - verify the child has no network path
#
# The child's network isolation is structural: it has no NIC unless one is
# listed in CHILD_DEVICES. Host firewall rules cannot affect a separate
# kernel. Checks:
#   - the host's default-route NIC is not handed to the child
#   - any NIC that IS handed over is reported (intentional?)
#   - the child root has network services masked and the drop-all nftables
#     ruleset enabled (checked read-only)
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/../lib/common.sh"; . "${SCRIPT_DIR}/../lib/detect.sh"; mk_load_config
. "${SCRIPT_DIR}/child-root.sh"
mk_require_root
mk_detect_all; mk_detect_load
fail=0
mk_step "Devices"
defpci=$(mk_pci_of_dev "${DET_NET_DEFAULT_IF:-none}" 2>/dev/null || true)
. "${SCRIPT_DIR}/../lib/backend.sh"
for d in $(mk_child_devices); do
    pci="$(mk_pci_full "${d}")"
    case "${d}" in /dev/*) pci=$(mk_pci_of_dev "$(basename "$(readlink -f "${d}")")" 2>/dev/null || echo "") ;; esac
    [ -n "${defpci}" ] && [ "${pci}" = "${defpci}" ] && { mk_err "${d} is the host's default-route NIC (${DET_NET_DEFAULT_IF})"; fail=1; continue; }
    [ -n "${pci}" ] && [ "$(cat "/sys/bus/pci/devices/${pci}/class" 2>/dev/null | cut -c1-4)" = "0x02" ] && mk_warn "${d} is a network controller - the child WILL have network"
done
[ "${fail}" = 0 ] && mk_ok "host network stays with the host${DET_NET_DEFAULT_IF:+ (${DET_NET_DEFAULT_IF})}"
mk_step "Child services"
if R=$(mk_child_root_mount ro); then
    trap 'mk_child_root_umount "${R}"' EXIT
    # untrusted tree: only readlink / existence tests on paths resolved inside it
    ETC="$(mk_child_path "${R}" /etc/systemd/system)" || ETC=""
    ULIB="$(mk_child_path "${R}" /usr/lib/systemd/system)" || ULIB=""
    for s in NetworkManager systemd-networkd sshd ssh; do
        if [ -n "${ETC}" ] && [ "$(readlink "${ETC}/${s}.service" 2>/dev/null)" = /dev/null ]; then mk_ok "${s} masked in child"
        elif [ -n "${ULIB}" ] && [ -e "${ULIB}/${s}.service" ]; then mk_warn "${s} installed and not masked in child"; fi
    done
    if [ -n "${ETC}" ] && ls "${ETC}"/*/nftables.service >/dev/null 2>&1; then mk_ok "child nftables drop-all enabled"; else mk_warn "child nftables not enabled"; fi
else
    mk_info "child root not checkable now"
fi
exit ${fail}
