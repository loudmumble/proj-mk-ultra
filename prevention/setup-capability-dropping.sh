#!/usr/bin/env bash
# setup-capability-dropping.sh - OPTIONAL sandbox profile for use INSIDE the child
#
# The child is a separate kernel: its isolation from the host is hardware
# partitioning (CPUs, memory, IOMMU-mapped devices), not namespaces. v1
# wrote an nspawn profile on the HOST that nothing used, and its syscall
# "deny" line lacked '~', so it ALLOWED kexec/mount/reboot.
#
# Superseded: a child is now built with a sandbox that the agent cannot
# avoid and that is audited (child/sandbox.py). This stays for children
# built before that.
#
# What this does (NSPAWN_IN_CHILD=true): writes
# /etc/systemd/nspawn/agent-sandbox.nspawn into the CHILD root, so agent
# workloads inside the child can run as an extra, unprivileged layer:
#     systemd-nspawn --settings=trusted -M agent-sandbox -D /var/lib/machines/agent-sandbox
# Usage: sudo prevention/setup-capability-dropping.sh [--install]
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/../lib/common.sh"; mk_load_config
. "${SCRIPT_DIR}/child-root.sh"
[ "${NSPAWN_IN_CHILD}" = true ] || { mk_info "NSPAWN_IN_CHILD=false - nothing to do"; exit 0; }
mk_require_root
R=$(mk_child_root_mount rw) || exit 1
trap 'mk_child_root_umount "${R}"' EXIT
# untrusted tree: resolve inside the child root (see mk_child_path)
NSDIR="$(mk_child_path "${R}" /etc/systemd/nspawn)" || exit 1
case "${NSDIR}/" in "${R}"/*) ;; *) mk_die "internal: ${NSDIR} is outside the child root" ;; esac
mkdir -p "${NSDIR}" || mk_die "cannot create ${NSDIR}"
rm -f "${NSDIR}/agent-sandbox.nspawn"
cat > "${NSDIR}/agent-sandbox.nspawn" <<'NSPAWN'
# PROJ-MK-ULTRA: optional in-child sandbox for agent workloads
[Exec]
PrivateUsers=pick
NoNewPrivileges=yes
DropCapability=CAP_SYS_ADMIN CAP_SYS_MODULE CAP_SYS_RAWIO CAP_SYS_BOOT CAP_SYS_PTRACE CAP_NET_ADMIN CAP_SYS_CHROOT CAP_MKNOD
SystemCallFilter=@system-service
SystemCallFilter=~@privileged @reboot @module @swap @raw-io @clock @cpu-emulation @obsolete
SystemCallFilter=~kexec_load kexec_file_load mount umount2 pivot_root
[Files]
ReadOnly=yes
Volatile=state
Bind=/data/workspace:/workspace
TemporaryFileSystem=/tmp:mode=1777
[Network]
Private=yes
VirtualEthernet=no
NSPAWN
mk_ok "in-child sandbox profile written (child: /etc/systemd/nspawn/agent-sandbox.nspawn)"
