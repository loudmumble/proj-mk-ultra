# LAUNCH RUNBOOK (v2)

First time on a machine? Follow [TESTING-GUIDE.md](TESTING-GUIDE.md) instead - it is the literal step-by-step version.

Everything below runs on the target machine. Values (CPUs, memory, devices,
disks) come from that machine's scan - never from another machine.

## 0. Install (once)

```bash
sudo bash ./install            # scan -> packages -> kernel -> kerf -> resources -> devices
                          # -> child disk -> child OS -> protection -> boot entries
# reboot, choose "PROJ-MK-ULTRA - host only"
sudo bash ./install            # resumes: smoke test (tiny child, no devices)
```

Smoke test pass = `kerf init/create/load/start` work on this machine with
the multikernel kernel. Fail = `sudo mkultra report`, bring back the file.

## 1. Every launch

| Way | What happens |
|---|---|
| Boot menu: **PROJ-MK-ULTRA - isolated agent** | `mkultra-launch.service` launches the child before the desktop starts |
| Boot menu: **PROJ-MK-ULTRA - NAME (CPUs ..., ...G)** | same, with that preset's CPUs, memory and devices (`mkultra.preset=NAME`) |
| Any agent entry + `mkultra.cpus=` / `mkultra.memory=` / `mkultra.devices=` typed at the boot menu | same, with those values for this boot only |
| Host-only boot, then `sudo mkultra launch` | same steps, on demand (`--console` attaches the child console) |
| `sudo mkultra launch --cpus LIST --memory SIZE` | same, with other resources for this launch only (`--preset NAME` takes them from a preset; flags win over it; `--check` validates and prints the plan without launching) |

Per-launch resources are checked before anything is touched: CPU 0 stays with
the host, every CPU must exist in the scan, and memory must fit in the movable
zone set at boot (`movablecore=`, minus `POOL_HEADROOM_MB`). That zone is the
hard ceiling for this boot: for more, `sudo mkultra config set MOVABLECORE <size>`,
`sudo mkultra boot-entries refresh`, reboot. A launch that fits inside the pool
reserved at boot runs inside it without shrinking it; one that needs more memory
than that pool is warned that growing it may fail.

Steps inside a launch (logged to `/var/log/mkultra/kerf.log`):

1. `kerf init` - CPUs (translated to APIC ids from the scan's cpu-map), memory, devices (as PCI addresses) -> pool. Idempotent: only the difference to the live pool is applied
2. `kerf create agent`
3. `kerf load agent --kernel ... --initrd ... --cmdline "root=UUID=... console=mktty0 ..."`
4. console capture starts (`/dev/mktty`), `kerf start agent`, wait for status `active`
5. watcher running (`mkultra-watch.service`)

## 2. Check

```bash
sudo mkultra status
sudo mkultra console                      # child console (Ctrl+] then . detaches, child keeps running)
sudo bash scripts/first-spawn-validate.sh # handoff / watcher / taint checks
```

## 3. Stop

```bash
sudo mkultra stop --all --release         # kill -> unload -> delete -> pool released -> devices rebound
```

## 4. When something fails

| Symptom | Look at |
|---|---|
| `kerf init` fails | memory too large for a contiguous pool: `sudo mkultra pool probe`; exact reason in `/var/log/mkultra/kerf.log` |
| `kerf load` fails | kernel/initrd path in the message; `CONFIG_KEXEC_FILE` in the kernel; Secure Boot (kernel must be signed: `kerf sign`) |
| starts, then error status | child console log `/var/log/mkultra/console-agent.log`; child cmdline root=UUID matches `lsblk -o NAME,UUID` of the child root partition; "ROOT NOT FOUND" means the child cannot see its disk |
| autolaunch failed at boot | `journalctl -u mkultra-launch`; host is up, devices returned, next boot is host-only once |
| "boot parameters not used" message | an `mkultra.preset=` / `cpus=` / `memory=` / `devices=` value was invalid; the saved setting was used. `journalctl -u mkultra-launch` names each one; `sudo mkultra preset list` shows broken presets |
| autolaunch "skipped" | 2 failures in a row; fix, then `sudo mkultra autolaunch --reset` |
| keyboard/display gone | expected if those PCI devices were handed over - use SSH; `sudo mkultra stop --all --release` returns them |

Always attach: `sudo mkultra report`.

## 5. Changing things

```bash
sudo mkultra config set CHILD_MEMORY 48G
sudo mkultra config set MOVABLECORE 64G && sudo mkultra boot-entries refresh   # reboot to apply
sudo mkultra preset save big --cpus 4-11 --memory 24G   # new boot entry "PROJ-MK-ULTRA - big (...)"
sudo mkultra preset delete big                          # entry removed
sudo mkultra config set BOOT_DEFAULT_ENTRY preset:big && sudo mkultra boot-entries refresh
sudo bash ./install            # menu -> "Change settings" to walk the screens again
```

## 6. Kernel updates

Distro kernel updates: nothing to do (hooks refresh entries + integrity baseline).
Multikernel: move the pin deliberately, then rebuild:

```bash
bash useful-scripts/kernel-pin.sh set <sha>
sudo update/update-multikernel.sh     # build -> boot entries -> child module sync -> rebaseline
```
