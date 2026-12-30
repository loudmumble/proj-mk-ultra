#!/usr/bin/env bash
# first-spawn-validate.sh - check a launched child against what should be true
#
#   sudo scripts/first-spawn-validate.sh --pre     BEFORE 'mkultra launch':
#                                                  records which host driver
#                                                  each child device has
#   sudo scripts/first-spawn-validate.sh           WHILE the child runs
#   sudo scripts/first-spawn-validate.sh --post    AFTER 'mkultra stop --all --release':
#                                                  did everything come back?
#
# While running it checks: the instance is active; every device configured
# for the child is held by the pool's lease driver; the console capture
# shows the child kernel booting (and, for a disk-rooted child, leaving the
# initramfs); the watcher is running; the host kernel is not tainted by a
# foreign module. Each line is PASS / FAIL / REVIEW (= look at it yourself).
# The report is saved under /var/lib/mkultra/fsv/. Exit 1 if any FAIL.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
. "${SCRIPT_DIR}/lib-hardware.sh"
mk_load_config
mk_require_root
FSV="${MK_STATE}/fsv"; mkdir -p "${FSV}"
REPORT="${FSV}/fsv-report-$(date +%Y%m%d-%H%M%S).txt"; BASE="${FSV}/pre-launch.txt"
fails=0
say()  { echo "[$1] $2" | tee -a "${REPORT}"; }
pass() { say PASS "$1"; }
fail() { say FAIL "$1"; fails=$((fails + 1)); }
revw() { say REVIEW "$1"; }
drv_of() { basename "$(readlink -f "/sys/bus/pci/devices/$1/driver" 2>/dev/null)" 2>/dev/null || true; }
NAME="${INSTANCE_NAME:-agent}"
DEVS="$(mk_devices_resolve "$(mk_child_devices)" 2>/dev/null || true)"

case "${1:-}" in
    --pre|--pre-spawn)
        mk_instance_exists "${NAME}" && mk_die "instance ${NAME} already exists - record the baseline BEFORE launching (stop it first)"
        { echo "boot_id=$(cat /proc/sys/kernel/random/boot_id)"
          for d in ${DEVS}; do echo "driver ${d} $(drv_of "${d}" | grep . || echo none)"; done; } > "${BASE}"
        mk_ok "baseline recorded (${BASE}): $(grep -c '^driver ' "${BASE}" || true) device(s)"
        mk_info "now: sudo mkultra launch   then run this script again without options"
        exit 0 ;;
    --post)
        echo "=== after stop: $(date) ===" | tee -a "${REPORT}"
        [ -f "${BASE}" ] || mk_die "no baseline - run with --pre before launching"
        if [ "$(sed -n 's/^boot_id=//p' "${BASE}")" = "$(cat /proc/sys/kernel/random/boot_id)" ]; then pass "the host kept running through the child's life (same boot)"
        else fail "the host has rebooted since the baseline was recorded - if you did not reboot it yourself, the child's stop took the host down"; fi
        if [ -n "$(mk_instances 2>/dev/null)" ]; then fail "instances still present: $(mk_instances | tr '\n' ' ')"; else pass "no instance left"; fi
        [ -f "${MK_RUN}/pool.env" ] && revw "the pool is still reserved (stop with --release to return CPUs, memory and devices)"
        while read -r _ d was; do
            [ -n "${d}" ] || continue
            now="$(drv_of "${d}" | grep . || echo none)"
            if [ "${now}" = "${was}" ]; then pass "${d}: back on its host driver (${was})"
            elif [ "${now}" = "${MK_LEASE_DRIVER}" ]; then fail "${d}: still held by the pool (${MK_LEASE_DRIVER})"
            else revw "${d}: host driver was ${was}, is now ${now} (some GPUs only return after a reboot)"; fi
        done < <(grep '^driver ' "${BASE}")
        ;;
    "")
        echo "=== while running: $(date) ===" | tee -a "${REPORT}"
        st="$(mk_instance_status "${NAME}")"
        if [ "${st}" = active ]; then pass "instance ${NAME} is active"
        else fail "instance ${NAME} is '${st}' (expected active) - sudo mkultra status; sudo mkultra console --log"; fi
        if [ -z "${DEVS}" ]; then pass "no devices configured for the child (nothing to hand over)"; fi
        for d in ${DEVS}; do
            now="$(drv_of "${d}")"
            if [ "${now}" = "${MK_LEASE_DRIVER}" ]; then pass "${d}: held by the pool (${MK_LEASE_DRIVER})"
            else fail "${d}: driver is '${now:-none}', expected ${MK_LEASE_DRIVER} - the device was not handed over"; fi
        done
        log="${MK_LOG_DIR}/console-${NAME}.log"
        if [ ! -s "${log}" ]; then revw "no console capture at ${log} (is /dev/mktty present? try: sudo mkultra console)"
        else
            tailpart="$(tail -c 1048576 "${log}" | tr -d '\000' | cat -v)"
            if grep -q 'Linux version' <<< "${tailpart}"; then pass "console: the child kernel booted"
            else revw "console: no kernel banner captured yet (${log})"; fi
            if [ "${CHILD_ROOT_MODE:-ram}" = disk ]; then
                if grep -q 'ROOT NOT FOUND' <<< "${tailpart}"; then fail "console: the child did not find its root disk (the list of disks it saw is in ${log})"
                elif grep -q 'mkultra-initrd: mounting' <<< "${tailpart}"; then pass "console: the child found and mounted its root disk"
                else revw "console: no root-mount message captured yet"; fi
            fi
            grep -qiE 'kernel panic|Oops:' <<< "${tailpart}" && fail "console: the child kernel reported a panic/oops (see ${log})"
        fi
        if [ "${WATCHER_ENABLE:-true}" = true ]; then
            if systemctl is-active --quiet mkultra-watch.service 2>/dev/null; then pass "watcher is running"
            else fail "watcher is enabled but not running (sudo systemctl start mkultra-watch)"; fi
        else revw "watcher disabled in the config (WATCHER_ENABLE=false)"; fi
        read -r t b <<< "$(assess_host_taint)"
        case "${t}" in
            clean) pass "host kernel taint: 0" ;;
            exception) pass "host kernel taint: allowed exception (multikernel test marker / allowlisted signed out-of-tree modules; bits ${b})" ;;
            violation) fail "host kernel is tainted by a foreign module (bits ${b}) - see: sudo mkultra audit" ;;
            *) revw "host kernel taint bits ${b} - not a module violation, but unexplained" ;;
        esac
        ;;
    *) echo "usage: $0 [--pre|--post]"; exit 1 ;;
esac
echo
if [ "${fails}" -gt 0 ]; then mk_err "${fails} FAIL - report: ${REPORT}"; exit 1; fi
mk_ok "no FAIL (REVIEW lines need a look) - report: ${REPORT}"
