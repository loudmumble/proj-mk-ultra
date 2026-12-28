#!/usr/bin/env bash
# make-fixture.sh DIR - build a fake sysroot: 16-CPU Intel (hybrid 8P/8E
# without SMT for simplicity), 64 GiB, Arch, systemd-boot, NVMe root.
set -euo pipefail
R="$1"; rm -rf "${R}"; mkdir -p "${R}"/{proc/sys/kernel,etc,boot/loader/entries,boot/EFI/systemd,run/systemd/system,sys/devices/system/cpu/smt,sys/devices/cpu_core,sys/devices/cpu_atom,sys/devices/system/node/node0,lib/modules/6.18.0-mkultra,sys/firmware/efi/efivars,sys/kernel/iommu_groups/0,sys/bus/pci/devices,proc/net,proc/bus/input}
: > "${R}/boot/EFI/systemd/systemd-bootx64.efi"; : > "${R}/boot/loader/loader.conf"
cat > "${R}/etc/os-release" <<X
NAME="Arch Linux"
PRETTY_NAME="Arch Linux"
ID=arch
X
echo testbox > "${R}/etc/hostname"
echo "BOOT_IMAGE=/vmlinuz-linux root=UUID=1234 rw rootflags=subvol=@ cryptdevice=UUID=abcd:root quiet initrd=/initramfs-linux.img" > "${R}/proc/cmdline"
echo 6.18.0-arch1 > "${R}/proc/sys/kernel/osrelease"; echo 0 > "${R}/proc/sys/kernel/tainted"
: > "${R}/proc/cpuinfo"
for c in $(seq 0 15); do
    printf 'processor\t: %d\nvendor_id\t: GenuineIntel\nmodel name\t: Test CPU\nflags\t\t: fpu vmx sse\napicid\t\t: %d\n\n' "${c}" "$(( c * 2 ))" >> "${R}/proc/cpuinfo"
    mkdir -p "${R}/sys/devices/system/cpu/cpu${c}/topology" "${R}/sys/devices/system/cpu/cpu${c}/node0"
    echo "${c}" > "${R}/sys/devices/system/cpu/cpu${c}/topology/core_id"
    echo "${c}" > "${R}/sys/devices/system/cpu/cpu${c}/topology/thread_siblings_list"
done
echo 0-15 > "${R}/sys/devices/system/cpu/online"; echo 0-15 > "${R}/sys/devices/system/cpu/possible"
echo 0 > "${R}/sys/devices/system/cpu/smt/active"
echo 0-7 > "${R}/sys/devices/cpu_core/cpus"; echo 8-15 > "${R}/sys/devices/cpu_atom/cpus"
echo "MemTotal:       65536000 kB" > "${R}/proc/meminfo"
printf 'Node 0, zone   Normal\n        present  16000000\nNode 0, zone  Movable\n        present  0\n' > "${R}/proc/zoneinfo"
printf 'CONFIG_%s\n' MULTIKERNEL=y VSOCKETS=y MULTIKERNEL_VSOCKETS=m > "${R}/lib/modules/6.18.0-mkultra/config"
printf 'Iface\tDestination\tGateway\nenp5s0\t00000000\t0101A8C0\n' > "${R}/proc/net/route"
