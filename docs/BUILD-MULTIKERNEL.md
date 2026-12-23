# Building the Multikernel Kernel

> **v2 note:** installation and operation are now `sudo ./install` and the `mkultra` command (see the README and docs/LAUNCH-RUNBOOK.md). Hardware values in this document describe the original 128 GB reference build (`etc/reference-build.conf`); on any other machine the installer derives them from a scan. Commands below have been updated where they changed; background sections are kept for context.


## Fork constant (REQUIRED for child pools > ~64G)

The multikernel identity page table allocates one page-table page per GB of
pool at 2MB pages, from a fixed array bounded by `MK_CTRL_PGTABLE_PAGES`
(arch/x86/include/asm/multikernel.h — default 64). Pools larger than ~64GB
exceed it: the baseline claims the chunk, then `mk_arch_pool_chunk_added` →
`mk_ident_map_range` fails and the kernel returns the memory
(`Multikernel pool: removed` follows the war). Patch before building:

```
arch/x86/include/asm/multikernel.h
- #define MK_CTRL_PGTABLE_PAGES	64
+ #define MK_CTRL_PGTABLE_PAGES	256
```

Then rebuild, reinstall, regen the initramfs, reboot. 256 covers ~250GB of
pool at 2MB pages. (Reference: 16GB pools work unpatched — the 16G baseline
is how the bound hides until a bigger child is attempted.)

## Kernel source acquisition for PROJ-MK-ULTRA

**Credit:** the base procedure follows the official Getting Started guide at
https://multikernel.io/getting-started.html (Multikernel Technologies). This
document adapts it for PROJ-MK-ULTRA: pinned commit, config fragment, and the
bootloader specifics this deployment requires.

---

## Reproducibility lock (no vendoring)

| Piece | Location | Purpose |
|-------|----------|---------|
| **Pinned commit** | `af74898a6646` (tag `v7.0-mk6`) | The upstream source this project is written and tested against, together with kerf 0.6.0. The build script checks out this commit — upstream drift cannot change what you build. |
| **Config fragment** | `config/multikernel-proj-mk-ultra.fragment` | The required CONFIG_* deltas, merged via `scripts/kconfig/merge_config.sh`. Never edit upstream files. |
| **Build script** | `pre-install/build-multikernel.sh` | Fetches the pin → merges the fragment → verifies required flags → builds → installs → creates the BLS boot entry → rebuilds initramfs. |
| Fork policy | — | **Deferred.** No fork while requirements are config-only. A fork (or patch-queue) is needed only if the multikernel core itself requires source changes. Upstream contribution of the integration is the long-term path. |

---

## Build dependencies (per distribution)

| Distro | Packages |
|--------|----------|
| Arch / Manjaro / EndeavourOS | `base-devel bc bison flex libelf openssl zstd cpio perl git kmod` |
| Debian / **Kali** / Ubuntu | `build-essential libncurses-dev bison flex libelf-dev libssl-dev zstd cpio kmod dwarves git` |
| Fedora / RHEL / CentOS | `@development-tools bc bison flex elfutils-libelf-devel openssl-devel zstd cpio kmod dwarves git` |

Kali users: Kali is Debian-based — use the Debian package line and the `deb`
tooling variant. `mk-susboot/install.sh` maps `kali*` → `deb` automatically.

---

## Step 1: Build the kernel

The installer runs this for you. By hand:

```bash
sudo pre-install/build-multikernel.sh                 # base = running kernel config (default)
sudo pre-install/build-multikernel.sh --base running-local   # faster: only loaded modules
sudo pre-install/build-multikernel.sh --menuconfig --config-only   # review, don't build
```

What it does:

1. clone `multikernel/linux` and check out the chosen track: `--track pinned` (`KERNEL_PINNED_COMMIT`, the default) or `--track latest` (upstream master; it has since renamed the child console, which this project does not follow yet). Apply `patches/*.patch` (idempotent; on `latest` a patch that no longer applies is skipped with a warning). The built commit and its date are recorded so the installer can install the matching kerf
2. base config from the **running kernel** (upstream's recommended path - keeps your root filesystem, dm-crypt, NVMe and GPU drivers; v1 used vanilla `defconfig`, which lacks e.g. btrfs), clear distro signing-key paths, `LOCALVERSION=-mkultra`
3. merge `config/multikernel-proj-mk-ultra.fragment`, then enable the child's disk/filesystem drivers from `config/child-drivers.list` as modules wherever the base config has them off (includes the `MEMORY_HOTPLUG` / `MEMORY_HOTREMOVE` / `CONTIG_ALLOC` dependencies without which `CONFIG_MULTIKERNEL` is silently dropped, plus `CONFIG_MKTTY` and both Intel and AMD IOMMU)
4. verify every required option and that this host's root filesystem driver is present
5. build with a RAM-aware job count, install explicitly to `/boot/vmlinuz-<kver>` (+ System.map, config) and build the initramfs with this distro's tool (mkinitcpio / dracut / initramfs-tools)

## Step 2: Boot entries

`sudo mkultra boot-entries refresh` (the installer does this) writes two entries -
"PROJ-MK-ULTRA - host only" and "PROJ-MK-ULTRA - isolated agent" - for
systemd-boot or GRUB. The options line is your current kernel command line
plus the IOMMU parameter for your CPU vendor and `movablecore=` if configured.
Preview: `sudo mkultra boot-entries preview`.

Verify after reboot: `uname -r` ends in `-mkultra`; `sudo mkultra detect` shows `multikernel: yes`.

## Module signing note (honest scope)

Distro-seeded configs usually set `CONFIG_MODULE_SIG_ALL=y`, so the build signs its own modules. `enforce-module-signing.sh` only ever adds `module.sig_enforce=1` to the PROJ-MK-ULTRA entries, and refuses while unsigned modules remain — enforcing would break the next boot. Options:
(a) build with `CONFIG_MODULE_SIG_ALL=y` + `CONFIG_MODULE_SIG_KEY` pointing at
a generated key; (b) Secure Boot hosts: enroll via `mokutil --import` (MOK
trust chain - for MODULES; the kernel image itself must also be signed for
the firmware to boot it, which this project does not automate); (c) leave `MODULE_SIGNING_ENFORCE=false` until (a)/(b) are done.
The trust chain (key → kernel) is what matters — a generated key alone
signs nothing the kernel will accept.

## Entry points

`sudo ./install` (interactive, resumable) and `sudo mkultra ...`. `1_pre-install.sh` / `2_setup.sh` forward to the installer.

## Upstream relationship

`multikernel/linux` is actively developed. The pin + fragment keep this repo
immune to upstream drift: rebase cadence is manual — re-pin, re-merge the
fragment, re-verify flags, rebuild. If a future requirement needs kernel
*source* changes, fork at that point (config-only needs never require it).
