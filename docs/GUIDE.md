# Guide

Everything needed to install PROJ-MK-ULTRA, use it, and get out of trouble.
Every setting is described in [SETTINGS.md](SETTINGS.md); what the isolation is
worth, and where it ends, is in the [README](../README.md#security-model).

1. [What you need](#what-you-need)
2. [Install](#install)
3. [Use it](#use-it): [files and results](#files-and-results), [a local model](#a-local-model), [screen and keyboard](#screen-and-keyboard)
4. [Change something](#change-something): [CPUs and memory](#cpus-and-memory), [choosing at boot](#choosing-at-boot), [a child on a disk](#a-child-on-a-disk), [updates](#updates)
5. [When something fails](#when-something-fails)
6. [Remove it](#remove-it)
7. [Background](#background): what a launch does, the kernel, the framework

---

## What you need

- An x86_64 machine with 4 or more CPU threads and 16 GB of memory or more. **One disk is enough.**
- Linux with systemd: Arch, Debian/Kali/Ubuntu or Fedora, with GRUB or systemd-boot. With another boot loader the installer prints the two entries for you to add by hand.
- Internet, and about 12 GB free for the kernel build. The boot partition needs 100-200 MB for a second kernel.

In the firmware setup (usually Del or F2 at power-on):

| Setting | Value | Why |
|---|---|---|
| IOMMU: "VT-d" (Intel), "IOMMU" or "AMD-Vi" (AMD) | **on** | keeps devices you give to the child away from the host's memory. Without it no device is handed over |
| Secure Boot | **off** | the firmware refuses a kernel you built yourself, unless you sign it yourself. That way is not tested |

Useful, not required: SSH on this machine (`openssh`), so that a second computer can reach it while the child has the screen.

---

## Install

```bash
git clone https://github.com/loudmumble/proj-mk-ultra.git
cd proj-mk-ultra
sudo bash ./install
```

The installer looks at the machine and shows one page:

| Line | What it is |
|---|---|
| Child gets | the CPUs and memory that leave the host while a child runs. CPU 0 always stays |
| Devices | what the child takes over; nothing at first. See [screen and keyboard](#screen-and-keyboard) |
| Child lives | in memory (no disk needed), or on [a disk of its own](#a-child-on-a-disk) |
| Child runs | Arch, Debian/Kali/Ubuntu or Fedora; the same as this machine at first |
| Kernel | an installed multikernel kernel, or a build of the version this project is tested with |
| Protection | the child's lockdown, the watcher, and which boot entry is the default |

Choose a line to change it, then **INSTALL**. It asks for the child's password (you log in to the child as `agent` with it) and then nothing more. The kernel build takes most of the time, 15 to 60 minutes with the drivers in use now.

At the end it offers the restart. In the boot menu choose **PROJ-MK-ULTRA - host only**. (No menu? Hold Space for systemd-boot, Shift or Esc for GRUB.) Your normal entries are not changed: if the new one does not boot, take the normal one. Then:

```bash
sudo mkultra
```

This runs the first test, a tiny child without devices. The line that counts is `printed MKULTRA-SMOKE-OK`, which comes from inside the child. After it, the same command offers to start the real one.

You can stop at any point: `sudo bash ./install` or `sudo mkultra` goes on where it was.

| Option | Effect |
|---|---|
| `--all-screens` | ask every question on a screen of its own |
| `--plain` | plain text instead of dialog boxes |
| `--dry-run` | go through everything, change nothing |
| `--answers FILE --yes` | unattended, with the settings in FILE (owned by root). Erasing a disk also needs `MK_CONFIRM_TOKEN=WIPE-<disk>`; the child has no password until you set one |
| `--reset` | forget which steps are done |

---

## Use it

`sudo mkultra` does whatever comes next: finish the installation, offer the restart, start the child, or, while one runs, show a menu.

| Task | Command |
|---|---|
| Start the child | `sudo mkultra launch`, with `--console` to log in at once |
| Start it with the machine | boot entry **PROJ-MK-ULTRA - isolated agent** |
| Log in to it | `sudo mkultra console`, user `agent`. Leave with **Ctrl+]** then **.**; the child goes on. `--log` shows its boot messages |
| End it | `sudo mkultra stop`; `--release` also gives the reserved memory back to the host |
| See what is going on | `sudo mkultra status` |
| Menu for all of this | `sudo mkultra tui` |
| Check the setup | `sudo mkultra doctor` (its last line says what to do next), `sudo mkultra launch --check` (the plan, nothing started) |
| Security audit, host and sandbox | `sudo mkultra audit` |

Inside, `agent` is in its sandbox: the system is read-only, there is no network, and only `/workspace/io`, its home and `/tmp` can be written.

### Files and results

```bash
sudo mkultra launch --files ~/task      # a copy, at /workspace/io/in in the child
sudo mkultra console                    # the agent works, and puts its results in /workspace/io/out
sudo mkultra stop                       # they are now in ~/mkultra-results/<date and time>
```

A child in memory is gone when it ends, so its results are saved first, by themselves: at `mkultra stop`, and when the child is shut down with Ctrl+Alt+Del. Each run gets a new folder, owned by `RESULTS_USER`, which the installer sets to who ran it; if that is empty, by who calls `sudo mkultra stop`, or, when the child shuts itself down, by who launched it. Nothing is made when `out` is empty.

- `stop` pauses the agent for this copy, so nothing is written after it. If the child goes on running, so does the agent. A copy that is not done after seven minutes is given up.
- If the results cannot be saved, or not all of them, `stop` says so and asks before it ends the child. `sudo mkultra stop --discard` ends it without saving.
- `sudo mkultra fetch NEWDIR` takes a copy while the child runs.
- A child that crashes, that the watcher stops, or whose sandbox audit fails is not asked for its results.
- `RESULTS_DIR` and `RESULTS_SAVE` change the place or turn it off.

The copy is made as that user, never as root. Without an ordinary user it goes to `/var/lib/mkultra/results`, which only root can open, and is made as `nobody`. It takes plain files, folders and links that stay inside the folder, drops setuid bits, and stops at `FETCH_MAX_MB` (1024). If a file changed or could not be read during the copy, it says so. **The contents are the agent's: look before you run anything.** Links in what you bring with `--files` are copied as links, never followed.

### A local model

The agent can use one model server. It is one of these, never another machine:

- **on this host** - `sudo mkultra endpoint set http://127.0.0.1:11434 --model NAME` (repeat `--model` for more; `unix:/path/to/socket` works too, but not below `/tmp`, `/home`, `/root` or `/run/user`, which the relay cannot see). Inside the sandbox it is at `http://127.0.0.1:11434`, and `OPENAI_BASE_URL` and `OLLAMA_HOST` are set. A small service without root (`mkultra-relay`) dials the child and passes on chat, completion and embedding requests for the models you named. It writes each request anew, refuses everything else (other models, model downloads, images by link, models that Ollama runs on its maker's computers), and systemd allows it no address but loopback.
- **inside the child** - `sudo mkultra endpoint set child`. The server runs next to the agent in the sandbox; bring the program and the model file with `--files`, and count them twice in the child's memory.

`sudo mkultra endpoint show | test | off` do what they say. A change applies to the next launch.

### Screen and keyboard

Give the child the graphics card and the USB controllers (`sudo bash ./install`, "Change settings", Devices) and it takes over the screen and the keyboard. Selecting everything is fine: the launch leaves out what the host needs for itself, which is the controller of its own disk and its network adapter, and says so.

1. `sudo mkultra launch` asks once, then closes the desktop, because a graphics card cannot be taken from under one. The rest goes on by itself (`journalctl -u mkultra-handover`).
2. The child lights the screen: its boot messages, then a login.
3. If it has no picture within `CHILD_SCREEN_WAIT` seconds, or does not prove its sandbox, it is stopped, and the desktop comes back.
4. **Ctrl+Alt+Del** on the child's keyboard ends it: the results are saved and the desktop comes back. Over SSH: `sudo mkultra stop`.

The child's image holds drivers and firmware for the devices it was built for. When the selection changed, the launch builds it again first and keeps the password. Some graphics cards, mostly AMD, cannot be reset by software and may stay dark until the machine is restarted, whichever side had them last.

An NVIDIA card is driven by NVIDIA's open driver in an Arch child, which is built for this kernel and installed in the child only. The host uses nouveau or nothing: see [taint policy](../README.md#host-taint-policy-and-nvidia-in-the-child). Arch's own `nvidia` packages do not fit the multikernel kernel, so on the PROJ-MK-ULTRA entries the host's screen needs another driver; without one, use a text console (Ctrl+Alt+F3).

---

## Change something

`sudo bash ./install`, "Change settings", shows the page again with what is set now. Single settings:

```bash
sudo mkultra config set CHILD_MEMORY 48G
sudo mkultra profile test          # first boots of a new setup: no lockdown, the watcher only reports
sudo mkultra profile hardened      # normal
```

The password of a child in memory changes with a new build: `sudo bash /opt/mkultra/pre-install/install-child-kernel.sh --ram`. For a child on a disk: `sudo mkultra child-passwd` (`--root` gives root one of its own).

### CPUs and memory

`sudo mkultra launch --cpus 4-7 --memory 16G` uses other values once. They are checked first: CPU 0 stays with the host, and the memory must fit in what the boot entry reserved with `movablecore=`. For a larger child:

```bash
sudo mkultra config set MOVABLECORE 64G && sudo mkultra boot-entries refresh     # then restart
sudo mkultra pool probe                                                         # the largest this machine can do
```

If a child already runs with other resources, nothing is changed and the command ends with status 3.

### Choosing at boot

**A menu at boot.** The entry **PROJ-MK-ULTRA - choose at boot** (`mkultra.autolaunch=pick`) shows a menu on the first console before the desktop starts. It offers the saved settings, the saved settings without devices, each preset, other CPUs and memory for this boot, or host only. A countdown of `BOOT_PICK_TIMEOUT` seconds (15 by default, at most 60; 0 waits for a choice) runs first. If nobody presses a key, it starts `BOOT_PICK_DEFAULT` (`saved`, `host` or `preset:NAME`). The menu only produces the same `mkultra.*` parameters listed below, which are checked the same way, so it cannot hand over a device that is not already saved. It closes itself two minutes after the countdown, so a forgotten menu never blocks the boot. `BOOT_DEFAULT_ENTRY=pick` makes it the default entry.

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

### A child on a disk

Only if the child should keep its system between runs. Choose the disk under "Child lives": disks this machine uses are not listed, and it is erased only after you type `WIPE-<disk>`. A USB stick or drive of 32 GB is fine.

- The child gets the whole controller the disk is attached to. If your keyboard or network is on it too, the installer says so; another port is often another controller.
- `agent` works in `/data/workspace` on that disk. It stays, also when the child's system is built again. **After a compromise treat it as hostile**, and format the data partition for a clean start. The agent's home is on the root partition and is replaced with it.
- `--files`, `fetch` before a stop and the automatic saving are for a child in memory. `stop` ends the child's kernel at once: type `sync` in it first.
- A file system other than the host's is suggested ("leapfrog"): what was crafted against one does not also fit the other.

### Updates

Updates of your distribution need nothing: hooks rewrite the boot entries and accept the new `/boot`. After a change you made there yourself: `sudo mkultra rebaseline`.

This project: `git pull && sudo bash ./install`, then Exit. If the child's image is from an older version, the next launch builds it again first.

The multikernel kernel moves only when you move it:

```bash
bash useful-scripts/kernel-pin.sh set <commit>
sudo update/update-multikernel.sh        # build, boot entries, the child's modules, baseline
```

---

## When something fails

`sudo mkultra doctor` first. Then `sudo mkultra report`: it writes one `.tar.gz` with the scan, settings, logs and kernel messages. It holds host names and disk serial numbers, no passwords.

| What you see | What to do |
|---|---|
| The new entry does not boot | hold the power button, start your normal entry, `sudo mkultra report` |
| The first test: "not running a multikernel kernel" | wrong entry: take **PROJ-MK-ULTRA - host only**, not the plain one named `-mkultra` |
| The first test: the child printed NOTHING | restart before the next try, because the kernel keeps the memory of a child that failed; bring the report |
| `kerf init failed`, "Cannot allocate memory" | no block that large is free: `sudo mkultra pool probe`; for the test alone `sudo mkultra config set SMOKE_MEMORY 2G` |
| `kerf load failed` | Secure Boot is on, or the kernel file is missing |
| The kernel build stops | `/var/log/mkultra/install.log`. Not enough space, or a missing package (Arch: `sudo pacman -Syu` first). "Required options missing": build with the config "running" |
| The child's system cannot be built | the mirror cannot be reached, or `debootstrap` / `arch-install-scripts` is missing |
| A device "is not behind an active IOMMU" | switch the IOMMU on in the firmware and boot a PROJ-MK-ULTRA entry |
| The screen went dark | wait `CHILD_SCREEN_WAIT` seconds (90): the desktop comes back by itself. The reason: `journalctl -u mkultra-handover` and `sudo mkultra console --log` |
| The child ends right after the start | its sandbox audit failed; `sudo mkultra console --log` names the check |
| The child boots with `profile test` only | the kernel has no signed modules or no lockdown: `sudo mkultra doctor` names it; build it again |
| "ROOT NOT FOUND" in the child | it cannot see its disk; the lines around it list the disks it does see |
| "has not reported a sandbox audit" | the message says why: whether the child was reached, and what its console says. `sudo mkultra doctor` tests the connection |
| The agent entry does not start the child | `journalctl -u mkultra-launch`. After two failures it pauses: `sudo mkultra autolaunch --reset` |
| "boot parameters not used" | a value typed or saved for that entry is not valid: `journalctl -u mkultra-launch` names it |
| New entry missing in GRUB | `sudo mkultra boot-entries refresh` |

Logs: `/var/log/mkultra/` (`install.log`, `kerf.log`, `console-agent.log`).

---

## Remove it

```bash
sudo mkultra stop --all --release
sudo mkultra uninstall
```

It asks you to type `UNINSTALL`, takes away services, boot entries, hooks and files, and restores what it changed (all recorded in `/var/lib/mkultra/install.manifest`). It asks separately about the multikernel kernel and the child's disk.

---

## Background

### What a launch does

1. `kerf init`: the CPUs (as APIC ids), memory and devices leave the host and form the pool. Only the difference to the pool there is is applied.
2. `kerf create agent`, `kerf load agent --kernel ... --initrd ... --cmdline ...`: the instance and what it boots.
3. `kerf start agent`; its console is captured.
4. The child proves its sandbox to the host, or is stopped.
5. The files and the model address go in; the watcher looks after the host.

The entry "isolated agent" does this in `mkultra-launch.service`, before the desktop starts. The boot entries take over your current kernel options, so encrypted, LVM and btrfs roots go on working. They add `intel_iommu=on iommu=pt` (Intel) or `iommu=pt` (AMD), and `movablecore=`. `sudo mkultra boot-entries preview` shows them.

**Memory.** Devices are kept apart by the IOMMU; for memory there is no such guard between two kernels. The boundary is the pool: `movablecore=` keeps a range at boot that holds nothing fixed, `mkultra-pool.service` takes the child's block out of it before the desktop starts, and the host's allocator does not touch it from then on. Taking it later can fail, because programs pin pages by then.

### The kernel

`pre-install/build-multikernel.sh` checks out the pinned commit (`v7.0-mk6`, with kerf 0.6.0), applies `patches/`, starts from the configuration of the running kernel, merges `config/multikernel-proj-mk-ultra.fragment` and the drivers a child disk may need, checks that every required option survived, builds, and installs to `/boot` and `/lib/modules`. One patch raises `MK_CTRL_PGTABLE_PAGES`: without it a pool above about 64 GB fails. The other lets graphics drivers start in a child, which has no ACPI and sees none of the host's PCI bridges: without it the child's screen stays dark. `mkultra doctor` says when an installed kernel lacks it, a launch then refuses to give the screen away, and the installer builds a new kernel. `--menuconfig --config-only` shows the configuration without building. `KERNEL_TRACK=latest` builds upstream's newest and is not tested here; upstream has since renamed the child's console. A kernel built before 23 December 2026 may lack the connection to the child (`CONFIG_MULTIKERNEL_VSOCKETS`); `mkultra doctor` says so, and the installer then builds the pinned version in its place.

Modules are signed during the build. `MODULE_SIGNING_ENFORCE=true` makes the host's PROJ-MK-ULTRA entries refuse unsigned ones; with Secure Boot, `prevention/enroll-mok.sh` enrolls the key (for modules, not for the kernel image).

### The framework

How the [SUSPICIOUS Framework](https://github.com/loudmumble/cbpi-sus-pub) is put into practice:

| The problem it names | What answers it here |
|---|---|
| A boundary that is only claimed (Compositional Boundary Precedence Inversion) | boundaries are checked, not assumed: the launch refuses without IOMMU or reserved memory, and the child has to prove its sandbox at every start |
| Two masters (Dual-Master Agentic Paradox) | the agent has no network, and its model runs in the child or on this host; no other address is accepted |
| The same UID on both sides of a soft boundary | another kernel, and in it a user range picked at each start (`--private-users=pick`): the agent's UID exists nowhere else |
| Privilege escalation | no capabilities, no new privileges, a system call filter; the child's kernel is locked down and takes signed modules only |
| Persistence after a compromise | a child in memory is unpacked anew at each start. On a disk it persists: build it again after a compromise |
| Host changes that go unnoticed | the watcher checks the host's taint every few seconds and stops the child on a violation, unless `AUTO_DESTROY_ON_DETECTION` (default `true`) is `false`. It checks the boot files every minute; a change there only raises an alert |

### Without the hardware at risk

`bash tests/run.sh` checks the scripts. A virtual machine can serve as a rehearsal of the installation (QEMU/KVM: type q35, CPU host-passthrough, 6 CPUs, 16 GB, Secure Boot off; for devices an emulated IOMMU). It says nothing about your firmware, IOMMU or graphics card.
