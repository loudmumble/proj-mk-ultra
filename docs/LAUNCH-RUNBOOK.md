# LAUNCH RUNBOOK (v2)

First time on a machine? Follow [TESTING-GUIDE.md](TESTING-GUIDE.md) instead - it is the literal step-by-step version.

Everything below runs on the target machine. Values (CPUs, memory, devices,
disks) come from that machine's scan - never from another machine.

## 0. Install (once)

```bash
sudo bash ./install            # scan -> packages -> kernel -> kerf -> resources -> devices
                          # -> where the child lives (in memory: no second disk) -> child OS -> protection -> boot entries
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
| Boot menu: **PROJ-MK-ULTRA - choose at boot** | a menu on the console before the desktop (saved settings, a preset, other CPUs and memory, or host only); after `BOOT_PICK_TIMEOUT` seconds without a key, `BOOT_PICK_DEFAULT` starts |
| Any agent entry + `mkultra.cpus=` / `mkultra.memory=` / `mkultra.devices=` typed at the boot menu | same, with those values for this boot only |
| Host-only boot, then `sudo mkultra launch` | same steps, on demand (`--console` attaches the child console) |
| `sudo mkultra launch --cpus LIST --memory SIZE` | same, with other resources for this launch only (`--preset NAME` takes them from a preset; flags win over it; `--check` validates and prints the plan without launching) |
| `sudo mkultra launch --files DIR` | same, with a copy of DIR for the agent (in-memory child; `mkultra fetch NEWDIR` takes the results back) |
| Host-only boot, then `sudo mkultra tui` | a menu: the same launch, or one with CPUs / memory / devices picked for this run, or a preset |

Per-launch resources are checked before anything is touched: CPU 0 stays with
the host, every CPU must exist in the scan, and memory must fit in the movable
zone set at boot (`movablecore=`, minus `POOL_HEADROOM_MB`). That zone is the
hard ceiling for this boot: for more, `sudo mkultra config set MOVABLECORE <size>`,
`sudo mkultra boot-entries refresh`, reboot. A launch that fits inside the pool
reserved at boot runs inside it without shrinking it; one that needs more memory
than that pool is warned that growing it may fail.

An empty value (`--cpus ""`, e.g. an unset variable in a script) is an error,
never a silent fall back to the saved setting. If the child is already running
and the launch asks for other resources, nothing is changed and the command
exits with status 3 (stop the child first). The saved `CHILD_MEMORY` is still
tried when only CPUs or devices are overridden, with a warning if it is above
the ceiling; a `--memory` above the ceiling is refused.

### First run on real hardware: the short order

Nothing below has been run on real hardware by the test suite (it uses a
recorded machine scan and a stand-in `kerf`). Go in this order and stop at the
first step that fails; `sudo mkultra report` collects what is needed to debug.

1. `sudo bash ./install`, reboot into **host only**, `sudo bash ./install` again (smoke test).
2. `sudo mkultra doctor`, then `sudo mkultra launch --check` (plan and limits, nothing started).
3. `sudo mkultra launch --cpus <two CPUs> --memory 2G --no-devices --console`, then `sudo mkultra stop --all --release`.
4. `sudo mkultra tui`: launch with picked CPUs and memory, stop, save the choice as a preset.
5. `sudo mkultra boot-entries refresh`, reboot, pick the preset's entry: the child must be up before the desktop (`sudo mkultra status`).
6. Reboot, on an agent entry press `e` and add `mkultra.cpus=... mkultra.memory=...`: that boot uses them.
7. Only then hand over devices (`--devices`, or a preset with devices).

### The menu (`mkultra tui`)

`sudo mkultra tui` opens a menu (whiptail, else dialog, else numbered
prompts; `--plain` forces the prompts). The top shows the running kernel,
whether a child runs, the pool reserved this boot, the saved settings and
the largest child memory this boot allows. Items:

| Item | Runs |
|---|---|
| Status report | `mkultra status` |
| Launch with the saved settings | `mkultra launch` |
| Launch with custom CPUs, memory and devices | `mkultra launch --cpus ... --memory ... --devices ... \| --no-devices` |
| Presets: launch or delete | `mkultra launch --preset NAME` (shown once a preset exists) |
| Attach to the child console | `mkultra console` (while a child runs) |
| Stop the child | `mkultra stop --all` (the pool stays for a quick relaunch) |
| Stop everything and give it back | `mkultra stop --all --release` |
| Smoke test / doctor | `mkultra smoke-test` / `mkultra doctor` |

The custom launch picks from the scan (refreshed once per boot):

- **CPUs**: every scanned CPU except CPU 0, which always stays with the
  host. Each shows its core type (P/E on hybrid Intel) and whether the scan
  suggests keeping it for the host.
- **Memory**: checked against the largest child this boot can hold. That
  limit is set at boot by `movablecore=`; a larger child needs
  `sudo mkultra config set MOVABLECORE <size>`, `sudo mkultra boot-entries refresh`
  and a reboot. Without a `movablecore=` reservation the limit is unknown and
  the launch finds out.
- **Devices**: GPUs, USB, network and storage controllers from the scan,
  with what the host loses with each (keyboard, display, network). A
  controller carrying the host's root disk is never offered, and when
  the child gets the screen or keyboard, the host keeps its network adapter.
  The disk of a child that has one always goes with it.

The choice can then be launched (with or without attaching the console),
saved as a preset (which also gets its own boot menu entry: once the
entries are installed, saving or deleting a preset in the menu updates the
boot menu, as `mkultra preset save` / `delete` do), or made the saved setting used by
`mkultra launch` and the "isolated agent" boot entry. Everything the menu
runs is logged to `/var/log/mkultra/tui.log`.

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
| "boot parameters not used" message | an `mkultra.preset=` / `cpus=` / `memory=` / `devices=` value was invalid, a device was not one already saved, or the preset changed since the boot menu was written (`sudo mkultra boot-entries refresh`); the preset's value or the saved setting was used. `journalctl -u mkultra-launch` names each one; `sudo mkultra preset list` shows broken presets |
| autolaunch "skipped" | 2 failures in a row; fix, then `sudo mkultra autolaunch --reset` |
| keyboard/display gone | expected if those PCI devices were handed over: Ctrl+Alt+Del on the child's keyboard, or `sudo mkultra stop` over SSH, returns them |
| screen comes back to the host after a launch | the child could not light it; the reason: `journalctl -u mkultra-handover`, `sudo mkultra console --log` |

Always attach: `sudo mkultra report`.

## 5. Changing things

```bash
sudo mkultra config set CHILD_MEMORY 48G
sudo mkultra config set MOVABLECORE 64G && sudo mkultra boot-entries refresh   # reboot to apply
sudo mkultra preset save big --cpus 4-11 --memory 24G   # new boot entry "PROJ-MK-ULTRA - big (...)"
sudo mkultra config set BOOT_DEFAULT_ENTRY preset:big && sudo mkultra boot-entries refresh
sudo mkultra preset delete old                          # entry "PROJ-MK-ULTRA - old (...)" removed
sudo bash ./install            # menu -> "Change settings" to walk the screens again
```

## 6. Kernel updates

Distro kernel updates: nothing to do (hooks refresh entries + integrity baseline).
Multikernel: move the pin deliberately, then rebuild:

```bash
bash useful-scripts/kernel-pin.sh set <sha>
sudo update/update-multikernel.sh     # build -> boot entries -> child module sync -> rebaseline
```
