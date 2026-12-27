# PROJ-MK-ULTRA

## Sovereign Agentic Computing Isolation Platform

**Version:** 2.0.0
**Status:** Child boot path implemented against kerf 0.6.0's interface (kerf backend), boot-menu auto-launch, interactive installer. Runs end to end in an emulator (kernel `v7.0-mk6`, kerf 0.6.0). First runs on target hardware are under way.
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

## Install and use

```bash
git clone https://github.com/loudmumble/proj-mk-ultra.git && cd proj-mk-ultra
sudo bash ./install      # one page of detected settings, the child's password, then it runs by itself
# restart, choose "PROJ-MK-ULTRA - host only" in the boot menu
sudo mkultra             # the first test, then the child
```

`sudo mkultra` does whatever comes next. Beyond that, the everyday commands are:

```bash
sudo mkultra launch --files ~/task     # start the child with a copy of a folder
sudo mkultra console                   # log in as agent
sudo mkultra stop                      # end it; its results are saved in ~/mkultra-results
sudo mkultra endpoint set http://127.0.0.1:11434 --model NAME     # let the agent use a model on this machine
sudo mkultra doctor                    # check the setup; says what to do next
sudo mkultra report                    # one file with everything needed to find a problem
sudo mkultra uninstall
```

- **[Guide](docs/GUIDE.md)**: install, use, files and results, the model, screen and keyboard, boot choices, when something fails
- **[Settings](docs/SETTINGS.md)**: every key of `/etc/mkultra/mkultra.conf`

Supported distribution families (validated by the automated tests, not yet on real hardware): Arch (pacman, mkinitcpio, systemd-boot or GRUB), Debian/Kali/Ubuntu (apt, initramfs-tools, GRUB), Fedora (dnf, dracut). Intel and AMD CPUs.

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
scripts/                 uninstall, audit, post-launch validation, btrfs snapshots
useful-scripts/          stand-alone helpers: safe git clone + repo scan, code pre-screen, file-metadata
                         cleaner, live monitor, kernel pin
systemd/                 mkultra-launch / -pool / -watch / -audit / -relay units (templated to /opt/mkultra)
config/                  kernel config fragment       patches/   multikernel fork patches
etc/mkultra.conf.example every config key, documented
tests/run.sh             syntax, unit and fixture tests (no hardware needed); runs test_link.py too
docs/                    GUIDE.md (install, use, troubleshooting) and SETTINGS.md (every config key)
```

Installed: `/opt/mkultra` (code), `/etc/mkultra/mkultra.conf` (config), `/var/lib/mkultra` (state, scan, baselines, forensics, backups), `/var/log/mkultra` (logs, child console capture).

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

Known limits, stated plainly: the check for host programs that listen on a vsock port runs at launch only, so do not start one while a child runs; `mkultra stop` halts the child's kernel at once, without its programs shutting down, so on a child with a disk the last half minute of writes can be lost (type `sync` in the child first); the child's audit is the child's own word - it finds a sandbox that is broken by a mistake or an update, not a child whose kernel has been taken over; whether a model runs on this machine can only be asked of Ollama - a server without that question (llama.cpp and others) is taken at your word, so do not enter one that passes requests on to another machine; an in-memory child's data stays in RAM after a stop until that memory is used again; host-side detection (watcher, boot baseline) lives on the host and cannot survive a host-root compromise; a re-baseline after a package update accepts whatever is in `/boot` (the accepted files are logged in `/var/lib/mkultra/boot-baseline.log`); devices that return from the child (USB, GPU) come back in whatever state the child left them and are re-probed by host drivers; the kernel and kerf are built from upstream sources without signature pinning (commits and versions are recorded in the config); the `latest` kernel track is untested here - upstream has since renamed the child's console.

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
sudo bash ./install --dry-run      # the installer on this machine; only the scan results are saved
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
