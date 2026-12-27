# PROJ-MK-ULTRA

## Sovereign Agentic Computing Isolation Platform

**Version:** 2.0.0
**Status:** Child boot path implemented against kerf 0.6.0's interface (kerf backend), boot-menu auto-launch, interactive installer. Runs end to end in an emulator (kernel `v7.0-mk6`, kerf 0.6.0). Awaiting first validation on target hardware - see [First run on a new machine](#first-run-on-a-new-machine).
**License:**

This project is dual-licensed under the **GNU Affero General Public License v3.0 (AGPL-3.0)** and a **Commercial License**.

- **Open Source & Non-Profit Use:** You may use, modify, and distribute this software under the terms of the AGPL-3.0. This includes end-users, non-profits, and open-source projects, provided that any derivative works or network-hosted versions also remain fully open source under the AGPL-3.0.
- **Commercial & For-Profit Use:** For-profit organizations that wish to use this codebase without being bound by the open-source restrictions of the AGPL-3.0 (such as keeping your own proprietary code open-source) must acquire a commercial license.

For commercial licensing inquiries, please contact dev@loudmumble.com

---

## What is this?

PROJ-MK-ULTRA runs an AI agent inside its **own Linux kernel**, side by side with your normal Linux, on CPUs, memory and (optionally) PCI devices that are carved away from the host with [multikernel Linux](https://github.com/multikernel/linux). It is a deployment of the **SUSPICIOUS Framework**:

- **Kernel-level isolation** - the agent's kernel is not a VM or container; the host kernel never schedules its code
- **Hardware-level partitioning** - dedicated CPUs and memory, IOMMU-mapped devices
- **Pick it from the boot menu** - "PROJ-MK-ULTRA - isolated agent" boots the host and starts the child automatically
- **Watcher + response** - host taint, boot-chain integrity and instance health are watched; a violation stops the child and returns its resources
- **No second disk needed** - the child's whole OS runs from its own memory and is gone when it stops; a disk of its own (OS, data partition, optionally another filesystem than the host's) stays available as the other choice
- **Triple-lock sandbox inside the child** - the agent runs under a UID that exists nowhere else, on a read-only system, behind a syscall filter, without a network; the child proves this at every start and stops itself if it does not hold
- **Local model only** - the agent can use a model inside the child or one on this host's loopback; nothing beyond the machine is accepted

---

## Install

```bash
git clone <this repo> && cd proj-mk-ultra
sudo bash ./install      # 'bash' keeps it working if the copy lost the executable flag
```

The installer scans the machine first and pre-fills every answer from what it finds (distribution, bootloader, initramfs tool, CPU topology and APIC ids, RAM, IOMMU groups, GPUs/USB/NICs and what the host depends on, disks, your current root/LUKS/btrfs kernel command line). Screens:

1. **Scan results** and blockers (needs systemd, VT-x/AMD-V, 3+ CPUs, ~16 GB+ RAM)
2. **Packages** for your distro (toolchain, dtc, parted, busybox, python venv, ...)
3. **Kernel** - use an installed multikernel kernel or build one: the *pinned* commit this project is tested with (default) or *latest* upstream; base config = your running kernel, plus the drivers a child disk needs
4. **kerf** - the upstream multikernel tool matching that kernel (release 0.6.0 for the pinned kernel, else its source from the same days), in an isolated venv at `/opt/mkultra/venv`
5. **CPU / memory split** - recommended split shown; CPU 0 always stays with the host
6. **Devices** - optional whole-PCI-device handoff; anything holding your root disk is not offered. With the graphics card and the USB controllers the child takes over the screen and keyboard; Ctrl+Alt+Del in the child gives them back, and so does a child that cannot light the screen
7. **Where the child OS lives** - in memory (first choice, no disk needed), or on a disk of its own (host disks are never listed; type `WIPE-<disk>`), or no OS at all: a busybox shell for testing the kernel
8. **Child OS** - Arch / Debian / Fedora bootstrap, password for the child console
9. **Protection** - watcher, daily audit, auto-stop on violation, module signing; default boot entry
10. **Boot entries** - exact kernel command lines are shown before anything is written
11. **Smoke test** - after one reboot into "PROJ-MK-ULTRA - host only", re-run `sudo bash ./install`: it resumes and boots a tiny child (2 CPUs, 2-4 GB, no devices) to prove the boot path

Options: `--plain` (no dialog boxes), `--dry-run` (walk every screen, change nothing), `--reset`, `--answers FILE --yes` (unattended; a disk wipe additionally needs `MK_CONFIRM_TOKEN=WIPE-<disk>`).

The installer is resumable: quit at any point and run it again. Everything it writes is recorded in `/var/lib/mkultra/install.manifest`; `sudo mkultra uninstall` reverses it.

## First run on a new machine

**Literal step-by-step procedure (firmware settings, Kali and Arch/AMD specifics, every installer screen, what success looks like, what to bring back): [docs/TESTING-GUIDE.md](docs/TESTING-GUIDE.md).** Short version:

```bash
sudo bash ./install                 # through to "Reboot needed"
# reboot -> choose "PROJ-MK-ULTRA - host only"
sudo mkultra doctor                 # checks kernel, kerf and settings; last line = what to do next
sudo bash ./install                 # resumes: smoke test
sudo mkultra launch --console       # start the child by hand first (Ctrl+] then . leaves it running)
sudo mkultra stop --all
# once that works: reboot -> choose "PROJ-MK-ULTRA - isolated agent"
sudo mkultra status
```

If any step fails: `sudo mkultra report` writes one `.tar.gz` under `/root/` with the scan, config, logs, kernel messages and kerf output - bring that file back for diagnosis.

---

## Daily use

| Task | Command |
|---|---|
| Start the agent with the machine | choose **PROJ-MK-ULTRA - isolated agent** in the boot menu |
| Start it with other resources at boot | choose a preset's entry, e.g. **PROJ-MK-ULTRA - big (CPUs 4-11, 24G)** (see [Choosing resources at boot](#choosing-resources-at-boot)) |
| Choose at boot from a menu | choose **PROJ-MK-ULTRA - choose at boot**: a menu on the screen, before the desktop, offers the saved settings, each preset, other CPUs and memory, or host only |
| Menu for all of the below | `sudo mkultra tui` (see [the menu](docs/LAUNCH-RUNBOOK.md#the-menu-mkultra-tui)) |
| Start it from a host-only boot | `sudo mkultra launch` (`--console` to attach) |
| Give it the screen and keyboard | select the graphics card and the USB controllers in the installer (step 6), then `sudo mkultra launch`: the desktop closes and the child's login appears. Ctrl+Alt+Del brings the desktop back, and so does a child that cannot light the screen (see [Display-handoff](docs/DEPLOYMENT-GUIDE.md#10-spawning-the-child)) |
| One launch with other CPUs / memory | `sudo mkultra launch --cpus 4-7 --memory 16G` (or `--preset NAME`; add `--check` to only validate). Saved config is unchanged; memory is capped by the zone reserved at boot |
| Give the agent files (in-memory child) | `sudo mkultra launch --files DIR` - a copy, in the child at `/workspace/io/in` |
| Take the results | `sudo mkultra fetch NEWDIR` - from `/workspace/io/out`, **before** a stop |
| Let the agent use a local model | `sudo mkultra endpoint set http://127.0.0.1:11434 --model NAME` (see [Files and model](#files-and-model)) |
| Status | `sudo mkultra status` |
| Check the whole setup | `sudo mkultra doctor` |
| Bring-up vs. normal protection | `sudo mkultra profile test` / `sudo mkultra profile hardened` |
| Child console | `sudo mkultra console` (detach: Ctrl+] then `.`; `--log` follows the captured log) |
| Stop and give everything back | `sudo mkultra stop --all --release` |
| Largest pool this machine supports | `sudo mkultra pool probe` |
| Security audit, host and sandbox | `sudo mkultra audit` |
| Accept /boot after your own update | `sudo mkultra rebaseline` (hooks do this after package updates) |
| Change a setting | `sudo mkultra config set KEY VALUE` |
| Save named resources as a boot entry | `sudo mkultra preset save NAME --cpus 4-11 --memory 24G` (`preset list`, `preset delete NAME`) |
| Re-render boot entries | `sudo mkultra boot-entries refresh` |
| Child password | `sudo mkultra child-passwd` for `agent`; root is locked unless you add `--root` (disk child; an in-memory child is rebuilt: `pre-install/install-child-kernel.sh --ram`) |
| Diagnostics bundle | `sudo mkultra report` |
| Remove everything | `sudo mkultra uninstall` |

### How the child starts

```
boot menu: "isolated agent"  ->  kernel cmdline has mkultra.autolaunch=agent
  mkultra-launch.service (early, before the display manager)
    kerf init   --cpus=<APIC ids> --memory=<N>GB --devices=<PCI addresses|none>   pool
    kerf create agent --cpus=... --memory=...                       instance
    kerf load   agent --kernel=<mk kernel> --initrd=<child initrd>
                      --cmdline="root=UUID=<child root fs> ... console=mktty0"
    kerf start  agent
  mkultra-watch.service
```

The child's initramfs is built by PROJ-MK-ULTRA itself (static busybox + only the drivers its disk and filesystem need, root mounted by filesystem UUID), so it does not depend on the host's mkinitcpio/dracut/initramfs-tools setup or inherit the host's disk-encryption configuration. Set `CHILD_INITRD_BUILDER=distro` to use the distro tool instead.

Supported distribution families (validated by the automated tests, not yet on real hardware): Arch (pacman, mkinitcpio, systemd-boot or GRUB), Debian/Kali/Ubuntu (apt, initramfs-tools, GRUB; Kali children bootstrap from http.kali.org), Fedora (dnf, dracut). Intel and AMD CPUs: Intel entries get `intel_iommu=on iommu=pt`, AMD entries `iommu=pt` (AMD-Vi is on by default once enabled in firmware).

### Files and model

The agent works in `/workspace/io`: what you brought is in `in`, what it wants to hand back goes to `out`. Its home folder and `/tmp` are writable too, but are not fetched. Everything else it sees is read-only.

```bash
sudo mkultra launch --files ~/task          # copied; links are copied as links, never followed
sudo mkultra console                        # log in as agent: you are in its sandbox
sudo mkultra fetch ~/task-results           # a new folder, owned by you
sudo mkultra stop --all
```

`fetch` runs as you, not as root. It takes plain files, folders and links that stay inside the folder, drops setuid bits, and stops at `FETCH_MAX_MB` (1024). If a file could not be read or changed during the copy, it says so and does not count as fetched; what the agent writes after that is not in the copy, so let it finish first. The contents are the agent's: look before you run anything. With a child disk the work folder is `/data/workspace` on that disk and stays, even when the child OS is built again: after a compromise treat it as hostile, and format the data partition if you want a clean start. The agent's home is on the root partition and is replaced with it. `--files` is for the in-memory child only.

The model server is one of these, never another machine:

- **on this host** - `sudo mkultra endpoint set http://127.0.0.1:11434 --model NAME` (repeat `--model` for more; `unix:/path/to/socket` works too, but not below `/tmp`, `/home`, `/root` or `/run/user`, which the relay cannot see). Inside the sandbox it is at `http://127.0.0.1:11434`, and `OPENAI_BASE_URL` and `OLLAMA_HOST` are set. A small service without root (`mkultra-relay`) dials the child and passes on chat, completion and embedding requests for the models you named. It writes each request anew, refuses everything else (other models, model downloads, images by link, models that Ollama runs on its maker's computers), and systemd allows it no address but loopback.
- **inside the child** - `sudo mkultra endpoint set child`. The server runs next to the agent in the sandbox; bring the program and the model file with `--files`, and count them twice in the child's memory.

`sudo mkultra endpoint show | test | off` do what they say. A change applies to the next launch.

### Choosing resources at boot

**A menu at boot.** The entry **PROJ-MK-ULTRA - choose at boot** (`mkultra.autolaunch=pick`) shows a menu on the first console before the desktop starts. It offers the saved settings, the saved settings without devices, each preset, other CPUs and memory for this boot, or host only. A countdown of `BOOT_PICK_TIMEOUT` seconds (15 by default, at most 60; 0 waits for a choice) runs first. If nobody presses a key, it starts `BOOT_PICK_DEFAULT` (`saved`, `host` or `preset:NAME`). The menu only produces the same `mkultra.*` parameters described below, which are checked the same way, so it cannot hand over a device that is not already saved. It closes itself two minutes after the countdown, so a forgotten menu never blocks the boot. `BOOT_DEFAULT_ENTRY=pick` makes it the default entry.

Each preset is a named set of child resources in `/etc/mkultra/presets.d/NAME.conf`, and each one gets its own boot menu entry next to "host only" and "isolated agent":

```bash
sudo mkultra preset save big   --cpus 4-11 --memory 24G --movablecore 32G --description "GPU work"
sudo mkultra preset save small --cpus 4-5  --memory 4G  --no-devices
sudo mkultra preset list
sudo mkultra boot-entries preview          # shows every entry and its kernel command line
```

`preset save` and `preset delete` refresh the boot entries when they are installed. Values you leave out (`--cpus`, `--memory`) come from the saved config; without `--devices` / `--no-devices` the preset uses the saved device list. `--movablecore` is only needed when the preset wants more memory than the global `MOVABLECORE` reserves; that entry then carries its own `movablecore=`.

The preset entries boot with `mkultra.autolaunch=agent mkultra.preset=NAME`. `mkultra-launch.service` reads these kernel parameters, which you can also type yourself for one boot (GRUB: press `e` on the "isolated agent" entry and append them to the `linux` line):

| Parameter | Example | Meaning |
|---|---|---|
| `mkultra.preset=NAME` | `mkultra.preset=big` | use that preset |
| `mkultra.cpus=LIST` | `mkultra.cpus=4-7,12` | child CPUs (never CPU 0) |
| `mkultra.memory=SIZE` | `mkultra.memory=12G` | child memory |
| `mkultra.devices=LIST` | `mkultra.devices=01:00.0,01:00.1` or `none` | devices handed to the child, comma-separated |

Single parameters win over the preset, and the preset wins over `mkultra.conf`. The choice applies to that boot only, and the saved config is not changed. A parameter that is invalid (unknown preset, CPU 0, a CPU the machine does not have, a backwards range, a malformed size or address) is ignored with a console and login message, and the preset's value, or else the saved setting, fills in. `mkultra.devices=` only accepts devices root already saved (`CHILD_DEVICES`, the child disk, or a preset's list), so the boot menu can narrow the handover but never add a device. Preset entries carry a checksum of the preset file (`mkultra.preset=big@123...`): a preset changed or deleted after the menu was written is not used until `sudo mkultra boot-entries refresh` (which `preset save` / `preset delete` run for you). If the agent is already running when autolaunch runs again, it is left as it is and the status says the boot choice was not applied. Memory is still limited by the `movablecore=` of the entry you booted. `BOOT_DEFAULT_ENTRY=preset:NAME` makes a preset entry the default.

**Safety net:** if the launch fails or times out, the instance is stopped, the pool and devices are returned to the host, a message goes to the console and the SSH login banner, and the next boot is set to "host only" once. After `AUTOLAUNCH_MAX_FAILURES` (2) consecutive failures autolaunch pauses until `sudo mkultra autolaunch --reset`.

The boot entries inherit your current kernel command line (minus parameters PROJ-MK-ULTRA manages), so encrypted/LVM/btrfs-subvolume roots keep working. Package-manager hooks (pacman, apt, kernel-install, initramfs-tools) refresh the entries and the integrity baseline after updates.

---

## Layout

```
install                  interactive installer (entry point)
bin/mkultra              control command
lib/common.sh            paths, config, logging, prompts, device helpers, manifest
lib/detect.sh            environment scanner + recommendations
lib/backend.sh           kerf lifecycle: pool, create, load, start, stop, devices, smoke test
lib/bootloader.sh        systemd-boot / GRUB entries, update hooks, one-shot fallback
lib/ui.sh                whiptail / dialog / plain prompts
lib/child-link.py        files into and out of the child     lib/model-relay.py  the one model server the agent may use
lib/console-filter.py    what of the child's output reaches your terminal
child/                   the part installed in the child: the agent's sandbox, its audit, the link to the host
pre-install/             build-multikernel.sh, partition-disk.sh, install-child-kernel.sh, setup-updates.sh
prevention/              IOMMU check, module signing (+ MOK), filesystem/network boundary checks
detection/               resident watcher, boot integrity, device/control-interface/module/installation checks
response/                auto-destroy (stop -> evidence -> read-only data snapshot), forensics, recovery
update/                  multikernel rebuild (pinned or latest track), child module sync, distro updates
scripts/                 uninstall, audit, post-launch validation, btrfs snapshots, v1 wrappers
useful-scripts/          stand-alone helpers: safe git clone + repo scan, code pre-screen, file-metadata
                         cleaner, live monitor, update dispatcher, kernel pin
systemd/                 mkultra-launch / -pool / -watch / -audit / -relay units (templated to /opt/mkultra)
config/                  kernel config fragment       patches/   multikernel fork patches
etc/mkultra.conf.example every config key, documented
etc/reference-build.conf the original 128 GB development machine (reference only, never read)
tests/run.sh             syntax, unit and fixture tests (no hardware needed); runs test_link.py too
docs/                    background: build, deployment, filesystems, test checklist
```

Installed: `/opt/mkultra` (code), `/etc/mkultra/mkultra.conf` (config), `/var/lib/mkultra` (state, scan, baselines, forensics, backups), `/var/log/mkultra` (logs, child console capture).

The v1 entry points (`1_pre-install.sh`, `2_setup.sh`, `scripts/spawn-child-instance.sh`, `scripts/boot-instance.sh`, ...) still exist as thin wrappers around the commands above.

---

## Security model

**What the boundary is - and is not.** The child is a second Linux kernel on its own CPUs and memory. There is no hypervisor underneath it: *the child's kernel itself is the boundary.* Code running as an ordinary user inside the child is contained by that kernel; code that gains kernel privileges inside the child (a kernel exploit, or root loading its own module) is no longer contained by anything in hardware except the IOMMU. This is weaker than a virtual machine against kernel exploits, and the rest of the design is built around keeping the agent out of the child's kernel:

- the agent runs in a sandbox inside the child (`child/sandbox.py`, systemd-nspawn), the triple lock of the framework: a user namespace picked at each start, so its UID exists nowhere else and carries no capabilities; a read-only system, with only `/workspace/io` and `/tmp` writable; and a syscall filter without mount, modules, kexec, ptrace, bpf and the like. It has no network but its own loopback and cannot make further user namespaces
- the child audits that sandbox at boot, before every session and every five minutes, from inside (it tries what must fail) and from outside. If one check fails it stops the agent and then itself, and `mkultra launch` reports the failure
- logging in as `agent` leads into the sandbox; sudo allows that account this one command. `CHILD_AGENT_SUDO=true` turns the sandbox off and gives the agent root in the child. Root is locked: the two never share a password
- nothing on the host listens for the child: the host dials, from a port that needs privilege, and a launch is refused while any host program listens on a vsock port
- the child boots with `lockdown=integrity module.sig_enforce=1` (`CHILD_LOCKDOWN`), so even root in the child cannot load unsigned modules, kexec, or write `/dev/mem`, MSRs or I/O ports; upstream's own LSM additionally denies a child `/dev/mem` and I/O-port access
- devices are handed over **only behind an active IOMMU** (the launch refuses otherwise), where upstream confines the device's DMA to the child's memory
- the host treats the child's disk as hostile once the child has run: it is never chrooted into, paths in it are resolved as a chroot would (`mk_child_path`), restores go onto a fresh filesystem, and the automatic response does not mount it (`PRESERVE_ON_AUTO_DESTROY=false`)
- the child's console output is untrusted: the log is size-capped and shown with control characters neutralised, and a live console (`lib/console-filter.py`) passes only text, colours, cursor movement and basic screen modes to your terminal

Known limits, stated plainly: the check for host programs that listen on a vsock port runs at launch only, so do not start one while a child runs; `mkultra stop` halts the child's kernel at once, without its programs shutting down, so on a child with a disk the last half minute of writes can be lost (type `sync` in the child first, or `fetch`); the child's audit is the child's own word - it finds a sandbox that is broken by a mistake or an update, not a child whose kernel has been taken over; whether a model runs on this machine can only be asked of Ollama - a server without that question (llama.cpp and others) is taken at your word, so do not enter one that passes requests on to another machine; an in-memory child's data stays in RAM after a stop until that memory is used again; host-side detection (watcher, boot baseline) lives on the host and cannot survive a host-root compromise; a re-baseline after a package update accepts whatever is in `/boot` (the accepted files are logged in `/var/lib/mkultra/boot-baseline.log`); devices that return from the child (USB, GPU) come back in whatever state the child left them and are re-probed by host drivers; the kernel and kerf are built from upstream sources without signature pinning (commits and versions are recorded in the config); the `latest` kernel track is untested here - upstream has since renamed the child's console.

Within that, the boundary is **hardware partitioning by a second kernel**: the child owns its CPUs, its memory range and any IOMMU-mapped devices handed to it; it has no network unless a NIC is handed over; it has no disk, or one of its own. The host watches itself:

- **Host taint** stays 0 (bit 18, the multikernel fork's own TAINT_TEST marker, is the documented exception). Out-of-tree/unsigned modules on the host trigger the response.
- **Boot chain** (kernels, initramfs, entries, GRUB script) is hashed against a baseline that only sanctioned updates move. Drift raises an alert; it does not tear down the agent.
- **Response** stops the child and returns its resources *before* anything on the host touches child data, and then only read-only.
- **Leapfrog filesystems**: the installer suggests a child filesystem different from the host's, so a filesystem-metadata exploit crafted inside the child does not also parse cleanly on the host.
- Optional: module-signature enforcement on the PROJ-MK-ULTRA entries.

### Host taint policy (and NVIDIA in the child)

The host kernel is expected to run only modules built with it. The watcher reads `/proc/sys/kernel/tainted` every few seconds:

| Host taint | Meaning | Reaction |
|---|---|---|
| `0` | clean | none |
| bit 18 only | the multikernel fork's own test marker | none (documented exception) |
| bit 0, 1, 12 or 13 | a proprietary, force-loaded, out-of-tree or unsigned module was loaded into the HOST | violation: the child is stopped (`AUTO_DESTROY_ON_DETECTION`) |
| anything else | e.g. a kernel warning | logged for review, no automatic reaction |

Consequences for the host: no proprietary NVIDIA driver, no DKMS modules (VirtualBox, out-of-tree Wi-Fi drivers, ZFS) on the PROJ-MK-ULTRA boot entries - they taint the host and the watcher will stop the child. The host drives an NVIDIA card with nouveau, or not at all.

In the child the picture is different, and the default hardening matters: the child boots with `module.sig_enforce=1`, so an **unsigned** module such as a stock `nvidia-open-dkms` build does not load there at all. To run NVIDIA's module in the child either sign it with the key the multikernel kernel was built with (`<KERNEL_SRC>/certs/signing_key.pem`, via the kernel's `scripts/sign-file`), which leaves the child tainted with bit 12 (out-of-tree) only, or set `CHILD_LOCKDOWN=none`, which lets root in the child load any kernel code and gives up that part of the boundary. The child's own taint is not monitored by the host; a child is disposable.

---

## Testing

```bash
bash tests/run.sh             # no hardware: syntax, helpers, scanner on a fixture machine
sudo bash tests/run.sh        # also: launch/stop flow against a fake kerf, mounts on a loop device
sudo bash ./install --dry-run      # every screen on this machine; only the scan results are saved
sudo mkultra doctor           # checks every assumption about kernel, kerf and settings; says what to do next
sudo mkultra smoke-test       # on the multikernel kernel: tiny child, no devices
sudo bash scripts/first-spawn-validate.sh   # while a child runs: instance, devices, console, watcher, taint
```

---

## References

### Primary Sources

1. **Multikernel Linux**
   - Repository: https://github.com/multikernel/linux
   - Announcement: https://lore.kernel.org/lkml/2026/08/25/1911

2. **SUSPICIOUS Framework (CBPI Research)**
   - Repository: https://github.com/loudmumble/cbpi-sus-pub
   - Thesis: `documents/Thesis_SUSPICIOUS_Complete.md`

### Key Concepts

- **CBPI**: Compositional Boundary Precedence Inversion
- **DMAP**: Dual-Master Agentic Paradox
- **SUSPICIOUS**: Sovereign User-System Protocol for Instantiated Computational Interface and Operational User Standards

---

---

## License

- **Scripts**: AGPLv3
- **Documentation**: CC-BY-NC-ND-4.0

---

## Acknowledgments

- **loudmumble**: Creator of the SUSPICIOUS Framework and CBPI research
- **Multikernel Technologies**: Multikernel Linux implementation
- **Arch Linux Community**: Distribution and packaging

---

*This software is provided as-is for educational purposes. Always verify security configurations meet your specific requirements.*
