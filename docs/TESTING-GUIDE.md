# PROJ-MK-ULTRA - Testing Guide (Kali, then Arch on AMD)

This is the exact, start-to-finish procedure for testing PROJ-MK-ULTRA on a
fresh machine. Follow it top to bottom. Every command is meant to be typed
exactly as shown. Lines starting with `$` are typed in a terminal (do not type
the `$`).

Two test machines are covered:

| | Machine 1 | Machine 2 |
|---|---|---|
| OS | Kali Linux (rolling) | Arch Linux |
| CPU | Intel or AMD | AMD |
| GPU | anything (not handed over) | AMD (handed over in stage 3) |
| Bootloader | usually GRUB | systemd-boot or GRUB |
| Stages to run | 1 and 2 | 1, 2 and 3 |

The test is split into stages so a failure is easy to locate:

- **Stage 1 - boot path:** install, reboot into the multikernel host, run the
  smoke test (a tiny child kernel, no disk, no devices). This proves the core
  mechanism works on the machine.
- **Stage 1b - a full OS without a disk:** the child's whole operating system
  is held in its memory. No disk is erased and no device leaves the host, so
  this tests a real userspace (systemd, login) with the fewest moving parts.
- **Stage 2 - a child on a disk (optional):** only if the child should keep
  its system between runs. Give it its own disk and OS, start it by hand, log in; only then let the "isolated agent" boot entry start it.
- **Stage 3 - screen and keyboard:** give the child the GPU and the USB
  controllers. Works with a child in memory: no second disk.

At any point, if something fails: run `sudo mkultra report` and bring back the
file it prints (see [Bringing results back](#bringing-results-back)). Your
normal boot entries are never changed, so you can always reboot into your
usual system.

---

## 0. What you need

- The machine itself for results that count. A virtual machine is useful as
  a rehearsal of stages 1 and 1b (see "Rehearsing in a virtual machine"
  below) - a failed boot costs nothing there - but it says nothing about
  your real hardware's IOMMU, firmware or devices.
- 16 GB RAM or more, 4 or more CPU threads, 40 GB free disk space (the kernel
  build), internet access.
- For stage 2 only, which is optional: a spare disk the child can own - a USB 3 stick/SSD (32 GB+)
  is fine for testing. **It will be erased.**
- For stage 3: nothing more. Ctrl+Alt+Del on the child's keyboard ends the
  child and brings the host's screen back, and so does a child that cannot
  light the screen. A second computer with SSH is a useful extra.
- About 1-3 hours for stage 1 (most of it is the kernel build).

### Rehearsing in a virtual machine (optional, untested by this project)

Whether the multikernel kernel runs under a hypervisor has not been verified
here; treat the VM as an experiment. Settings that give it the best chance
(QEMU/KVM, e.g. through virt-manager):

- machine type **q35**, CPU model **host-passthrough**, 6 or more CPUs,
  16 GB RAM or more, a 80 GB disk (the kernel build), UEFI or BIOS firmware
  with Secure Boot off
- install Kali (or Arch) in it as usual, then follow this guide from
  section 2
- stages 1 and 1b need nothing else. In step 3 of the installer choose
  **running-local**: a VM loads few drivers, so the build is short
- only for stage 2 in a VM: an emulated IOMMU (libvirt: `<iommu
  model='intel'/>` plus `<ioapic driver='qemu'/>` in the features; plain
  QEMU: `-machine q35,kernel-irqchip=split -device intel-iommu,intremap=on`)
  and the child's disk on its **own controller** (add a second disk of type
  NVMe, not a second disk on the existing SATA/virtio controller)

If the smoke test fails in the VM but you want to know why, `sudo mkultra
report` works there too.

---

## 1. Firmware (BIOS/UEFI) settings

Reboot and enter the firmware setup (usually **Del** or **F2** right after
power-on). Set:

| Setting | Intel name | AMD name | Value |
|---|---|---|---|
| CPU virtualisation | Intel Virtualization Technology / VT-x | SVM Mode | either (not needed: multikernel uses no hypervisor) |
| IOMMU | VT-d | IOMMU / AMD-Vi (often Advanced > AMD CBS > NBIO Common Options) | **Enabled** |
| Secure Boot | Secure Boot | Secure Boot | **Disabled** (recommended for testing) |
| Boot mode | UEFI | UEFI | UEFI (CSM/Legacy off) if your OS was installed that way |

Save and boot back into your OS.

> Secure Boot must be **off** for these tests. With it on, the firmware
> refuses the self-built kernel unless you sign the kernel image yourself
> (sbctl, or sbsign with an enrolled MOK key); the installer does not do
> that, and that path has not been tested. (`prevention/enroll-mok.sh`
> covers module signatures only, not the kernel image.)

---

## 2. Prepare the operating system

### Kali

```
$ sudo apt update
$ sudo apt full-upgrade -y
$ sudo apt install -y git
$ sudo reboot
```

Optional but strongly recommended (you need it for any device handoff):

```
$ sudo apt install -y openssh-server
$ sudo systemctl enable --now ssh
```

### Arch

```
$ sudo pacman -Syu
$ sudo pacman -S --needed git
$ sudo reboot
```

Optional but strongly recommended (required for stage 3 if the AMD GPU is
the only GPU):

```
$ sudo pacman -S --needed openssh
$ sudo systemctl enable --now sshd
```

Note this machine's IP address for SSH later: `ip -brief address`.

#### Arch: choices that matter when you install Arch itself

| Choice | Use | Why |
|---|---|---|
| Bootloader | **systemd-boot** or **GRUB** | The installer writes its two menu entries for these. With Limine, rEFInd or a direct EFI boot it prints the lines and you add them by hand. |
| EFI / boot partition | **1 GiB is comfortable** | A second kernel and its initramfs (about 100-200 MiB) go next to Arch's own. The installer checks the real figure before it builds. |
| Root filesystem free space | **6 GB for the quick build, 12 GB for the full one** | Kernel source plus build output under `/opt`. The installer measures this itself and switches to the quick build when the full one does not fit. |
| Secure Boot | off | As on Kali. |
| Kernel | the standard `linux` package | Its configuration is the starting point for the multikernel kernel (read from `/proc/config.gz`). |

#### Arch: the NVIDIA driver is not available on the multikernel host

Arch's `nvidia` / `nvidia-open` packages are built for Arch's own kernels.
The multikernel kernel is built here from source, so those modules do not
exist for it:

- On a laptop with Intel graphics plus an NVIDIA GPU the screen keeps
  working through the Intel GPU. The NVIDIA GPU is simply unused while you
  are in a PROJ-MK-ULTRA boot entry. Your normal Arch entry is unchanged.
- If `/etc/mkinitcpio.conf` lists `nvidia` modules in `MODULES=(...)`,
  mkinitcpio prints `module not found: nvidia` while the installer builds the
  initramfs. The installer reports that as a warning and continues; it is
  expected.
- If the graphical login does not start in the PROJ-MK-ULTRA entry (some
  setups force the NVIDIA driver), switch to a text console with
  **Ctrl+Alt+F3**, log in there and run the tests from it. Nothing in
  stage 1 needs a desktop.

---

## 3. Get the project onto the machine

On your development machine, commit and push the current state first (from
the project folder):

```
$ git checkout -b mkultra-v2        # if not done yet
$ git rm --cached --ignore-unmatch systemd/mk-baseline.service detection/suspicious-watch.service etc/proj-mk-ultra.conf etc/proj-mk-ultra.conf.example
$ rm -f systemd/mk-baseline.service detection/suspicious-watch.service etc/proj-mk-ultra.conf etc/proj-mk-ultra.conf.example
$ git add -A && git commit -m "PROJ-MK-ULTRA v2"
$ git push -u origin mkultra-v2
```

On the test machine:

```
$ cd ~
$ git clone -b mkultra-v2 <your repository URL> proj-mk-ultra
$ cd ~/proj-mk-ultra
```

(Copying the folder over with a USB stick or `scp -r` also works. Always start
the installer with `sudo bash ./install` - the `bash` makes it work even if
the copy lost the files' "executable" flag.)

### Optional self-check (1 minute, changes nothing)

```
$ bash tests/run.sh
```

Expected last line: `NNN passed, 0 failed`. This checks the scripts, not your
hardware.

---

## 4. Stage 1 - install and smoke test

### 4.1 Run the installer

```
$ cd ~/proj-mk-ultra
$ sudo bash ./install
```

Dialog boxes appear. Keys: **arrow keys** move, **Space** ticks a checkbox,
**Tab** jumps to OK/Cancel, **Enter** confirms, **Esc** cancels (progress is
kept - running the command again resumes). If the boxes look broken, quit
and use `sudo bash ./install --plain` for simple text prompts.

Choose exactly this for the first test:

| Screen | What it is | Choose |
|---|---|---|
| PROJ-MK-ULTRA installer | Overview of the whole process | Enter |
| Step 1 of 12: What was detected | The scan of this machine. Check: correct distro, bootloader, CPU vendor, RAM | Read, then Enter |
| Step 1: IOMMU / Secure Boot / SSH | Only shown if relevant | Read, Enter |
| Step 2 of 12: Packages | Packages it will install | **Yes** (1-10 min) |
| Step 3 of 12: Build the multikernel kernel | Explanation | Enter |
| Step 3: Which multikernel version | Kernel + kerf must match | **pinned** |
| Step 3: Kernel source location | Where the source goes | Enter (default) |
| Step 3: Kernel configuration | Base config | **running-local** (plug in the USB disk for stage 2 *before* this) |
| Step 3: Review configuration? | menuconfig | **No** |
| Step 3: Start the build | The long part | **Yes** - 15-60 min, output scrolls |
| Step 4 of 12: kerf | Installs the multikernel tool matching the kernel just built | Enter (about a minute) |
| Step 5 of 12: CPU and memory split | Recommended split | **Use the recommendation** |
| Step 6 of 12: Devices for the child | GPU/USB/NIC handoff | **Tick nothing**, Enter |
| Step 7 of 12: Where the child OS lives | In memory, or on a disk of its own | **In memory** (then step 8 asks for the distribution and a password, 5-15 min) |
| Step 9 of 12: Protection on the host | Watcher etc. | Leave the defaults, Enter |
| Step 9: Default boot entry | Default in the boot menu | **Keep my current default** |
| Step 10 | Installs files/services (no screen) | - |
| Step 11 of 12: Boot menu entries (preview) | The two entries and their kernel options | Read, Enter |
| Step 11: Boot menu | Write the entries | **Yes** |
| Step 11: Your boot menu is hidden | Only if your menu is hidden (common on Arch) | **Yes** |
| Step 12 of 12: Reboot now | Instructions | Read, Enter |

The installer exits after the last screen. What it wrote:

- `/etc/mkultra/mkultra.conf` - your settings
- `/opt/mkultra` - installed copy; command `mkultra`
- boot entries "PROJ-MK-ULTRA - host only" and "PROJ-MK-ULTRA - isolated agent"
- `/var/log/mkultra/install.log` - everything that happened

### 4.2 Reboot into the multikernel host

```
$ sudo reboot
```

In the boot menu choose **PROJ-MK-ULTRA - host only**.

- **Kali (GRUB):** the entry is in the main list, below the Kali entries. You
  will also see a plain entry named after the new kernel (ending in
  `-mkultra`) - **don't** use that one; use the one starting with
  `PROJ-MK-ULTRA`.
- **Arch (systemd-boot):** the entry is in the list. If no menu appears, hold
  **Space** while the machine starts.
- **Arch (GRUB):** as Kali.

If it does not boot (black screen for over 2 minutes, kernel panic): hold the
power button, start again, pick your normal entry, and run
`sudo mkultra report` (see [Bringing results back](#bringing-results-back)).

### 4.3 Check the host came up right

Log in normally, open a terminal:

```
$ uname -r
```

Must end in `-mkultra`.

```
$ sudo mkultra detect
```

Check these lines:

- `Running kernel  ... (multikernel: yes)`
- `IOMMU  active=yes` (if `no`: recheck the firmware IOMMU setting, section 1.
  Not needed for stage 1. **Required for stages 2 and 3**: a GPU, a USB
  controller and the controller of a child's disk are devices, and the launch refuses to hand any device
  over without an active IOMMU, because the child could otherwise reach all
  host memory through it)

Then let the tool check its own assumptions about this kernel, kerf and
your settings:

```
$ sudo mkultra doctor
```

Every line is ✓, ⚠ or ✗, and the last line says what to do next. Before the
smoke test the expected result is no ✗ (warnings about the test profile or a
missing `/dev/mktty` are worth noting in your report). If a line under
"Running kernel" fails, stop and bring back `sudo mkultra report`: it means
this kernel version behaves differently from what the tool expects.

### 4.4 Smoke test

```
$ cd ~/proj-mk-ultra
$ sudo bash ./install
```

It resumes at **Step 12 of 12: Smoke test**. Choose **Yes**. Under a minute.

Success looks like this (numbers differ):

```
== Launching smoke instance 'mkultra-smoke' ==
  → pool: kerf init --cpus=2,4 --memory=4224MB --devices=none
  ✓ pool ready: CPUs 1-2 (physical 2,4), 4G for instances (+128M pool overhead)
  ✓ instance mkultra-smoke created (CPUs 1-2, 4G)
  ✓ kernel loaded into mkultra-smoke
  ✓ instance mkultra-smoke started (status: active)
  → waiting up to 30s for the child to report on its console
  ✓ the child booted and its init printed MKULTRA-SMOKE-OK (status: active)
...
  ✓ SMOKE TEST PASSED - the child kernel boots on this machine.
```

The line that counts is `printed MKULTRA-SMOKE-OK`: it comes from inside the
child. `status: active` alone only means the host issued the start. If the
test says the child **printed NOTHING**, the child kernel did not come up
(on a virtual machine this is the likely outcome if the hypervisor does not
cope with a second kernel taking over CPUs); the host kernel messages it
prints, and `sudo mkultra report`, are what to bring back. After such a
failure the kernel usually keeps the child's memory out of the pool
("leaking its ... byte pool"): **reboot before the next attempt**.

Then the "PROJ-MK-ULTRA ready" screen. **Stage 1 is done.** Run
`sudo mkultra report` anyway and bring the file back - it is the record of a
successful run on this hardware.

If it fails, see [If the smoke test fails](#if-the-smoke-test-fails).

### 4.5 Start the agent by hand

Still on the "host only" entry:

```
$ sudo mkultra launch --console
```

The child's boot messages scroll past and you end up at its prompt (with no
child disk this is the tiny busybox child). Leave the console with
**Ctrl+]** then **.** - the child keeps running. Then:

```
$ sudo mkultra status
$ sudo mkultra stop --all
```

Starting by hand first matters: you see every message, and a failure leaves
you at a working terminal instead of in the middle of a boot.

### 4.6 Try the automatic start (optional)

Only after 4.5 worked:

```
$ sudo reboot
```

Choose **PROJ-MK-ULTRA - isolated agent**. After logging in:

```
$ sudo mkultra status
```

Expect `autolaunch  ok: agent running since ...` and an instance `agent`
with status `active`. (With no child disk the agent is the tiny busybox
child.) If the start failed, the host still boots normally, the status line
says `FAILED`, and the next boot automatically uses "host only" once.

---

## 4b. Stage 1b - a full child OS held in memory

No disk, no devices, nothing erased: the child's operating system is built
into one image and unpacked into the child's memory at start. Everything
written inside the child is gone when it stops.

1. Boot **PROJ-MK-ULTRA - host only**, then:

```
$ cd ~/proj-mk-ultra
$ sudo bash ./install
```

Menu "PROJ-MK-ULTRA is installed" → **Change settings**. Then:

| Screen | Choose |
|---|---|
| Step 5: CPU and memory split | Keep the current values - but the child needs about **4G or more** for this stage; choose "my own values" if it has less |
| Step 6: Devices | Tick nothing |
| Step 7: Where the child OS lives | **In memory** |
| Step 8: Child operating system | Kali machine: **Kali Linux rolling**. Arch machine: **Arch Linux** |
| Step 8: Child login password | a password you will remember (twice) |
| Step 9: Protection profile | **Test** for the first boot (see below) |

2. Start it by hand and watch it boot:

```
$ sudo mkultra doctor
$ sudo mkultra launch --console
```

Press **Enter** for the login prompt `mkultra-agent login:`, log in as
`agent`: you are in the agent's sandbox. `uname -r` shows the `-mkultra`
kernel, `nproc` and `free -g` the child's CPUs and memory, `cat /proc/net/dev`
only `lo`, and `touch /usr/x` fails with "Read-only file system". Leave with
**Ctrl+]** then **.**, then:

```
$ sudo mkultra audit
$ sudo bash /opt/mkultra/scripts/first-spawn-validate.sh
$ sudo mkultra stop --all --release
```

The last part of `mkultra audit`, "The agent's sandbox", must start with
`PASS`. A line with `FAIL` there means the child refused to run the agent:
bring back the report.

Then the round trip with files:

```
$ mkdir ~/mk-in && echo hello > ~/mk-in/a.txt
$ sudo mkultra launch --files ~/mk-in
$ sudo mkultra console                 # as agent: cp /workspace/io/in/a.txt /workspace/io/out/b.txt
$ sudo mkultra fetch ~/mk-out && cat ~/mk-out/b.txt
$ sudo mkultra stop --all --release
```

And, with a model server such as Ollama running on this machine:

```
$ sudo mkultra endpoint set http://127.0.0.1:11434 --model NAME
$ sudo mkultra launch
$ sudo mkultra console                 # as agent: curl http://127.0.0.1:11434/v1/models
```

3. Now switch the protection on and repeat step 2:

```
$ sudo mkultra profile hardened
```

**About the two profiles.** `test` boots the child without kernel lockdown
and module-signature enforcement, and the watcher only reports. `hardened`
(the normal state) enables both. Booting once with `test` and once with
`hardened` tells you which of the two a failure belongs to: if the child
boots with `test` but not with `hardened`, the kernel was built without
signed modules or the lockdown option - `sudo mkultra doctor` names it.
`sudo mkultra profile` shows the current one.

---

## 5. Stage 2 (optional) - a child with its own disk and OS

Skip this if the child runs in memory; nothing after it depends on it.

1. Plug in the disk for the child (USB SSD/stick). Make sure it does not
   contain anything you need.
2. Boot **PROJ-MK-ULTRA - host only** (or your normal entry - both work for
   this step).
3. Run the installer and walk the settings again:

```
$ cd ~/proj-mk-ultra
$ sudo bash ./install
```

Menu "PROJ-MK-ULTRA is installed" → **Change settings**. Then:

| Screen | Choose |
|---|---|
| Step 5: CPU and memory split | Keep the current values (first line) |
| Step 6: Devices | Tick nothing (stage 3 handles the GPU) |
| Step 7: Where the child OS lives | **your USB disk** (check the size and model!) - the first line of this menu is "In memory"; move down to the disk |
| Step 7: Child filesystem | the "different from the host (recommended)" option |
| Step 7: Child root size | Enter (20G) |
| Step 7: ERASE /dev/sdX | type `WIPE-sdX` exactly as shown, Enter |
| Step 8: Child operating system | Kali machine: **Kali Linux rolling**. Arch machine: **Arch Linux** |
| Step 8: Child login password | a password you will remember (twice) |
| (install runs 5-15 min) | |
| Step 9: Protection, default entry | as before |
| Step 11: boot entries | Yes |

The child disk is added to the child's devices automatically (the child must
own the disk it boots from, and with it the controller the disk is attached
to). **If your keyboard or network is on that same controller**, the
installer says so and asks. In that case either plug the child disk into a different USB
port/controller (a port on the other side of the case, or a USB-C port, is
often a different controller - re-run the step and compare), or make sure SSH
works first (section 2).

| Step 9: Protection profile | **Test** for the first boot of the disk child; `sudo mkultra profile hardened` once it boots |

4. Still on "host only", start the child by hand (as in 4.5):

```
$ sudo mkultra doctor
$ sudo mkultra launch --console
```

   The disk's controller is handed to the child at this moment: the disk
   disappears from the host (`lsblk`) and returns after `stop --release`.
   When this works, stop it (`sudo mkultra stop --all --release`) and
   reboot into **PROJ-MK-ULTRA - isolated agent** to let it start by itself.
5. Check and log in to the child:

```
$ sudo mkultra status
$ sudo mkultra console
```

You see the last captured boot messages and are attached to the child's
console. Press **Enter** to get the login prompt `mkultra-agent login:`.
Log in as `agent` with the child password. Inside the child:

```
$ uname -r          # same -mkultra kernel
$ nproc             # the child's CPU count
$ free -h           # the child's memory
$ ip link           # only "lo" - no network, by design
$ df -h /data       # the child's data partition
```

Note: `agent` is an ordinary user without `sudo` - by design (root inside the
child could attack the child's kernel, which is the isolation boundary). `root`
is locked. To administer the child, stop it, give root a password of its own
with `sudo mkultra child-passwd --root`, launch again and log in as `root` on
the console.

Leave the console with **Ctrl+]** followed by **.** (the child keeps running).
`sudo mkultra console --log` shows the captured boot log without attaching.

6. Run the validation script on the host (each line is PASS, FAIL or
   REVIEW; it checks that the instance is active, that the child's devices
   are held by the pool, what the console captured, the watcher and the
   host's taint state):

```
$ sudo bash /opt/mkultra/scripts/first-spawn-validate.sh
```

7. Stop the child and give everything back:

```
$ sudo mkultra stop --all --release
```

   Optional, to also check that every device returns to its host driver:
   run `sudo bash /opt/mkultra/scripts/first-spawn-validate.sh --pre`
   BEFORE a launch (for the boot-menu launch: boot "host only", run it,
   then `sudo mkultra launch`), and `... --post` after the stop.

Bring back `sudo mkultra report`.

---

## 6. Stage 3 - hand the AMD GPU to the child (Arch/AMD machine)

Requirements before you start:

- Stage 2 works on this machine.
- `sudo mkultra detect` shows `IOMMU active=yes`.
- Useful, not required: SSH from another computer (test it now:
  `ssh <user>@<ip>` from the other computer).
- Arch: `sudo pacman -S --needed linux-firmware` (amdgpu firmware is copied
  into the child from the host).

Steps:

1. `sudo bash ~/proj-mk-ultra/install` → **Change settings**.
2. Step 6, Devices: tick the line `GPU: ... (amdgpu)`. The next screen shows
   the devices that must go with it (its HDMI/DP audio function) - Enter.
   Tick the USB controllers too: without them you cannot type into the child.
3. Read the "AMD graphics card" screen and the one that lists what the host
   does without meanwhile.
4. Step 7: keep the first line (**In memory**, or your current child disk).
5. Finish the screens, reboot, choose **PROJ-MK-ULTRA - host only**, then
   `sudo mkultra launch`.
6. The desktop closes and the child's login appears on the screen. If it does
   not, the desktop comes back by itself. To look from a second computer:

```
$ ssh <user>@<ip>
$ sudo mkultra status
$ sudo bash /opt/mkultra/scripts/first-spawn-validate.sh
$ sudo mkultra console
```

In the child: `lspci -k | grep -A3 -i vga` should show `Kernel driver in use:
amdgpu`, and a monitor plugged into that GPU shows the child's console.

7. Give it back: Ctrl+Alt+Del in the child, or `sudo mkultra stop`. **Known AMD
   limitation:** many AMD GPUs cannot be reset without a reboot, so the card
   may not return to the host until you reboot. That is expected.

Bring back `sudo mkultra report`.

---

## Bringing results back

```
$ sudo mkultra report
```

It prints a path like `/root/mkultra-report-<hostname>-<date>.tar.gz`. Copy
it somewhere you can reach:

```
$ sudo cp /root/mkultra-report-*.tar.gz ~/ && sudo chown "$USER" ~/mkultra-report-*.tar.gz
```

Then copy it off the machine with a USB stick, or from another computer:
`scp <user>@<ip>:~/mkultra-report-*.tar.gz .`

The report contains the scan, config, logs, kernel messages and kerf output.
No passwords; it does contain hostnames and disk serial numbers.

If the machine cannot boot the new entries at all, boot your normal entry and
run the same command - the installer's logs are still collected.

---

## If something fails

### If the smoke test fails

Look at the first `✗` line in the output.

| Message contains | Do this |
|---|---|
| `not running a multikernel kernel` | You booted the wrong entry. Reboot, pick **PROJ-MK-ULTRA - host only** (not the plain `-mkultra` GRUB entry). |
| `kerf is not installed` | `sudo bash ./install --reset`, run through to step 4 again (finished steps are quick: choose "Use" for the existing kernel). |
| `kerf init failed`, other reasons | bring back the report - `kerf.log` in it has kerf's exact message |
| `kerf init failed` + `Cannot allocate memory` | `sudo mkultra config set SMOKE_MEMORY 2G`, then `sudo mkultra smoke-test`; also `sudo mkultra pool probe` |
| `kerf load failed` | Secure Boot on? (turn it off). Otherwise bring back the report. |
| `went to 'failed' after start` / `did not become active` | Bring back the report (the child console log is in it). If you chose the *latest* kernel, rebuild with *pinned* (installer, step 3) - kernel and kerf versions must match. |
| `busybox not found` | Kali: `sudo apt install busybox-static`; Arch: `sudo pacman -S busybox` |

After a change, rerun just the test: `sudo mkultra smoke-test`.

### Machine-specific

| Problem | Kali | Arch |
|---|---|---|
| Package step fails | `sudo apt update` (mirror sync), retry | the installer does not refresh the package lists (that would be a partial upgrade): run `sudo pacman -Syu`, reboot if the kernel was updated, retry |
| kerf install fails | `sudo apt install python3-venv python3-pip python3-dev musl-tools swig libfdt-dev` | `sudo pacman -S python musl swig dtc` |
| Kernel build "required options missing" | rerun installer, step 4 with **running** instead of running-local | same |
| No boot menu | `sudo mkultra boot-entries refresh` after accepting the "menu is hidden" fix; or hold **Shift**/**Esc** at boot | hold **Space** (systemd-boot) |
| New entry missing from GRUB | `sudo update-grub` then reboot | `sudo grub-mkconfig -o /boot/grub/grub.cfg` |
| Entry fails with "not enough space on the boot partition" | - | ESP too small for a second kernel: remove old kernels from it or enlarge it |
| Child OS step fails at debootstrap | check `http.kali.org` is reachable; `sudo apt install debootstrap` | - |
| Launch says a device "is not behind an active IOMMU" | enable IOMMU in firmware (section 1), boot a PROJ-MK-ULTRA entry, check `sudo mkultra detect` | same |
| Child fails to boot with module "Key was rejected" / "Loading of unsigned module is rejected" | the kernel was built before module signing was added to the config: re-run the installer, step 3, **Build**. To test without it meanwhile: `sudo mkultra config set CHILD_LOCKDOWN none` | same |
| Child console says `ROOT NOT FOUND` | the child cannot see its disk. The console lists the disks it does see and the drivers it loaded. Check that `sudo mkultra status` shows the disk in the "child plan ... devices" line (the disk's controller is handed over automatically), and try a port on a different USB controller | same |
| Lost keyboard/display after launch | SSH in: `sudo mkultra stop --all --release`; or reboot and pick a normal entry | same |

### The agent entry keeps failing at boot

After two failed automatic starts in a row, auto-start pauses (the host
boots normally and the login message says so). Fix the cause, then:

```
$ sudo mkultra autolaunch --reset
$ sudo mkultra launch
```

---

## Undo everything

```
$ sudo mkultra stop --all --release
$ sudo mkultra uninstall
```

`uninstall` asks you to type `UNINSTALL`, then removes the services, boot
entries, hooks and installed files, and restores anything it backed up
(e.g. the boot menu timeout). It asks separately whether to remove the
multikernel kernel and whether to wipe the child disk (default: keep both).
Reboot into your normal entry afterwards. Firmware settings (section 1) are
yours to revert.

---

## Reference: what the boot entries contain

```
$ sudo mkultra boot-entries preview
```

- Your current kernel options (root device, encryption, `quiet`...) copied
  from the running system.
- Intel: `intel_iommu=on iommu=pt`. AMD: `iommu=pt` (the AMD IOMMU is on by
  default when enabled in the firmware).
- `movablecore=<size>` if configured (reserves memory for large children).
- The agent entry additionally has `mkultra.autolaunch=agent`, which is what
  tells `mkultra-launch.service` to start the child during boot.
