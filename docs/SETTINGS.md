# Settings

Every key of `/etc/mkultra/mkultra.conf`. The installer fills in what it needs; most never have to be touched.

```bash
sudo mkultra config show
sudo mkultra config set KEY VALUE
```

A change counts from the next launch. Keys marked **boot** are part of the boot entries: `sudo mkultra boot-entries refresh`, then restart. Keys marked **build** count when the child or the kernel is built again (`sudo bash ./install`, "Change settings"). Keys marked *recorded* are written by the tools; leave them alone. The file is read by bash as root, so only root may be able to write it.

## What the child gets

| Key | Default | Meaning |
|---|---|---|
| `INSTANCE_NAME` | `agent` | name of the child |
| `CHILD_CPUS` | from the scan | its CPUs, as Linux numbers them: `4-15`. Never CPU 0 |
| `CHILD_MEMORY` | from the scan | its memory: `16G`. The largest possible: `sudo mkultra pool probe` |
| `MOVABLECORE` | from the scan | **boot**. Memory kept free of fixed pages at boot, so that a block of that size can leave the host. Larger than `CHILD_MEMORY`; empty: none |
| `CHILD_DEVICES` | none | PCI devices for the child: `0000:01:00.0 0000:01:00.1`. The controller of `CHILD_DISK` is added by itself |
| `ALLOW_DEVICES_WITHOUT_IOMMU` | `false` | `true` hands devices over without DMA protection: **the child can then reach all of the host's memory** |
| `DEVICE_UNBIND_FIRST` | `false` | `true` takes devices from their host drivers before the pool is made; the kernel normally does it |
| `KERF_CPU_IDS` | `apic` | how CPUs are named to kerf: `apic`, or `logical` (as Linux numbers them) |
| `CHILD_SCREEN_WAIT` | `90` | seconds the child has to light a screen it was given; after that the host takes it back |

## The child's system

| Key | Default | Meaning |
|---|---|---|
| `CHILD_ROOT_MODE` | `ram` | `ram`: held in memory, no disk needed. `disk`: on `CHILD_DISK`. `initramfs`: only a busybox shell, for testing |
| `CHILD_DISTRO` | `auto` | **build**. `arch`, `debian` (Debian, Kali or Ubuntu, like the host) or `fedora`; `auto`: like the host |
| `CHILD_NVIDIA` | `auto` | **build**. NVIDIA's open driver in the child: `auto` when an NVIDIA card is among its devices, `true`, `false` |
| `CHILD_SUITE` | like the host | **build**. release for debootstrap, for example `kali-rolling` |
| `CHILD_MIRROR` | per distribution | **build**. mirror for debootstrap |
| `CHILD_CMDLINE_EXTRA` | empty | more options for the child's kernel command line |
| `CHILD_KERNEL_PATH` | empty | another kernel image for the child; empty: that of `HOST_KERNEL_VERSION` |
| `CHILD_INITRD_PATH` | empty | another initramfs for a child on a disk |
| `CHILD_INITRD_BUILDER` | `minimal` | `minimal`: busybox and the drivers of the child's disk. `distro`: the distribution's own tool |
| `CHILD_DISK` | empty | the child's whole disk, `/dev/disk/by-id/...`; set by the installer, which erases it |
| `CHILD_ROOT_FS` | `ext4` | **build**. file system of its root partition; one that the host does not use is better |
| `CHILD_DATA_FS` | `ext4` | **build**. file system of its data partition |
| `CHILD_ROOT_SIZE` | `20G` | **build**. size of its root partition, 8G or more; the rest of the disk is data |
| `CHILD_BOOT_SIZE` | `512M` | **build**. size of its boot partition |
| `CHILD_BOOT_DEVICE` | empty | *recorded*: partitions of the child's disk |
| `CHILD_ROOT_DEVICE` | empty | *recorded* |
| `CHILD_DATA_DEVICE` | empty | *recorded* |
| `CHILD_ROOT_UUID` | empty | *recorded*: the child's kernel finds its root by it |
| `CHILD_ROOT_PARTUUID` | empty | *recorded* |

## Protection

| Key | Default | Meaning |
|---|---|---|
| `CHILD_LOCKDOWN` | `integrity` | lockdown of the child's kernel: `integrity`, `confidentiality`, or `none` (then root in the child can load any kernel code). `sudo mkultra profile` sets it |
| `CHILD_AGENT_SUDO` | `false` | **build**. `true`: no sandbox, and the agent is root in the child. Gives up the triple lock |
| `CHILD_SANDBOX` | empty | *recorded*: whether the child was built with the sandbox |
| `CHILD_AUDIT_WAIT` | `120` | seconds a launch waits for the child to prove its sandbox; without proof it is stopped |
| `WATCHER_ENABLE` | `true` | watch the host's taint, its boot files and the child |
| `WATCH_INTERVAL` | `5` | seconds between two looks |
| `AUTO_DESTROY_ON_DETECTION` | `true` | stop the child on a violation; `false` only reports it |
| `AUTO_RELAUNCH_AFTER_DESTROY` | `false` | start a new child after that |
| `PRESERVE_ON_AUTO_DESTROY` | `false` | `true` also mounts the data partition of a child that was stopped, read-only, and archives it. The host then reads a file system the child wrote |
| `AUDIT_TIMER_ENABLE` | `true` | a security audit every day; it only reports |
| `MODULE_SIGNING_ENFORCE` | `false` | **boot**. the host's kernel refuses unsigned modules. Only with a kernel that signs all of its own |
| `HOST_TAINT_ALLOW_MODULES` | empty | space-separated signed out-of-tree host module names (e.g. `nvidia nvidia_modeset nvidia_drm nvidia_uvm`) permitted by the watcher when `module.sig_enforce=1` is active; unsigned, proprietary, or unlisted modules still trigger a violation. The running watcher reads this allowlist only at startup, so restart `mkultra-watch.service` after changing it |
| `CONSOLE_LOG_MAX_MB` | `64` | most that is kept of the child's console output |

## Results and model

| Key | Default | Meaning |
|---|---|---|
| `RESULTS_SAVE` | `true` | save the agent's results on the host when a child in memory ends |
| `RESULTS_DIR` | empty | where to; empty: `mkultra-results` in the home of `RESULTS_USER` |
| `RESULTS_USER` | who installed | who gets them, whoever stops the child. The copy is made as this user. Empty: who calls `sudo mkultra stop`, or who launched the child when it shuts itself down; without an ordinary user the copy goes to `/var/lib/mkultra/results`, made without root rights and open to root only (`RESULTS_DIR` is then not used) |
| `FETCH_MAX_MB` | `1024` | most that is taken from the child in one copy |
| `MODEL_ENDPOINT` | empty | set with `sudo mkultra endpoint set`, which checks it. Empty: none; `child`; `http://127.0.0.1:PORT` or `unix:/path` on this host. Nothing beyond this machine |
| `MODEL_NAMES` | empty | the models the agent may use there |

## Boot entries

| Key | Default | Meaning |
|---|---|---|
| `BOOT_DEFAULT_ENTRY` | `unchanged` | **boot**. what starts when nobody chooses: `unchanged`, `host`, `agent`, `pick`, `preset:NAME` |
| `BOOT_PICK_TIMEOUT` | `15` | seconds the entry "choose at boot" waits, at most 60; `0` waits for a choice |
| `BOOT_PICK_DEFAULT` | `saved` | what it then starts: `saved`, `host`, `preset:NAME` |
| `AUTOLAUNCH_TIMEOUT` | `120` | seconds a launch at boot may take |
| `AUTOLAUNCH_MAX_FAILURES` | `2` | failures in a row after which it pauses, until `sudo mkultra autolaunch --reset` |
| `HOST_KERNEL_VERSION` | empty | **boot**, *recorded*: the multikernel kernel |
| `BOOT_CMDLINE_BASE` | empty | **boot**, *recorded*: your own kernel options (root, encryption) |
| `HOST_CMDLINE_EXTRA` | empty | **boot**. more options for the PROJ-MK-ULTRA entries |
| `SMOKE_CPUS` | 2 of the child's | CPUs of the first test |
| `SMOKE_MEMORY` | 4G, or 2G | its memory |

## Kernel build

| Key | Default | Meaning |
|---|---|---|
| `KERNEL_TRACK` | `pinned` | **build**. `pinned`: the commit below, with its kerf. `latest`: upstream's newest, not tested here |
| `KERNEL_PINNED_COMMIT` | `af74898a6646` | **build**. that commit (`v7.0-mk6`) |
| `KERF_PINNED_RELEASE` | `0.6.0` | **build**. the kerf that goes with it |
| `KERF_VERSION_PIN` | empty | **build**. force another kerf release |
| `KERNEL_SRC` | `/opt/multikernel/linux` | **build**. where the source is kept |
| `KERNEL_BASE_CONFIG` | `running` | **build**. `running-local`: this machine's config, only drivers in use now (what the installer takes). `running`: all of them, hours. `defconfig`: upstream's small one |
| `KERNEL_BUILD_JOBS` | `auto` | **build**. parallel jobs |
| `KERNEL_MENUCONFIG` | `false` | **build**. open menuconfig before the build |
| `KERNEL_BUILT_COMMIT` | empty | *recorded* |
| `KERNEL_BUILT_DATE` | empty | *recorded* |
| `KERF_VERSION` | empty | *recorded* |

## Updates

| Key | Default | Meaning |
|---|---|---|
| `AUTO_UPDATE_MAINSTREAM` | `false` | update the distribution's packages by a timer |
| `AUTO_UPDATE_MULTIKERNEL` | `false` | build the multikernel kernel again by a timer |
| `AUTO_SYNC_CHILD` | `false` | bring the modules on a child disk up to date after an update |
| `BTRFS_SNAPSHOT_ENABLE` | `false` | allow snapshots of a child's btrfs root on a disk: `scripts/btrfs-snapshot.sh` |
| `BTRFS_SNAPSHOT_KEEP` | `5` | how many `cleanup` keeps |
| `CONFIG_VERSION` | `2` | *recorded*: layout of this file |

Presets (`/etc/mkultra/presets.d/NAME.conf`) hold CPUs, memory and devices under a name: see the [guide](GUIDE.md#choosing-at-boot).
