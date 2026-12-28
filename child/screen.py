#!/usr/bin/python3 -I
"""screen.py - bring up the screen of a graphics card handed to the child.

Runs once at boot, as root in the child, outside the agent's sandbox. The
drivers load by themselves (udev); this waits for them, tries the others that
can drive the card when the first one does not, and writes down whether a
monitor shows a picture. The host reads that with the audit result: it takes
the card back when the screen stays off.
"""

import glob
import os
import re
import subprocess
import sys
import time

SYS = "/sys"
RESULT = "/run/mkultra/screen"
FIRST = 12          # seconds the driver that udev picks has for itself
EACH = 15           # seconds for every further one
NVIDIA = "0x10de"
REFUSED = []        # what modprobe said about drivers that did not load
NVIDIA_MODULES = ("nvidia_drm", "nvidia_modeset", "nvidia_uvm", "nvidia")


def read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as src:
            return src.read().strip()
    except OSError:
        return ""


def cards():
    """PCI addresses of the graphics cards."""
    return [os.path.basename(path) for path in sorted(glob.glob(f"{SYS}/bus/pci/devices/*"))
            if read(f"{path}/class").startswith("0x03")]


def driver(card):
    link = f"{SYS}/bus/pci/devices/{card}/driver"
    return os.path.basename(os.path.realpath(link)) if os.path.exists(link) else ""


def monitors(card):
    """(connector, shows a picture) of every connector that has a monitor, or
    cannot tell."""
    found = []
    for path in sorted(glob.glob(f"{SYS}/bus/pci/devices/{card}/drm/card*/card*-*")):
        if read(f"{path}/status") in ("connected", "unknown"):
            found.append((os.path.basename(path), read(f"{path}/enabled") == "enabled"))
    return found


def lit():
    """The monitors that show the child's text console."""
    if not glob.glob(f"{SYS}/class/graphics/fb[0-9]*"):
        return []
    return [f"{name} ({driver(card)})" for card in cards() for name, on in monitors(card) if on]


def wait(seconds):
    end = time.monotonic() + seconds
    while True:
        found = lit()
        if found or time.monotonic() >= end:
            return found
        time.sleep(0.5)


def modprobe(*words):
    done = subprocess.run(["modprobe", *words], stderr=subprocess.PIPE, check=False)
    for line in done.stderr.decode("utf-8", "replace").splitlines():
        if line not in REFUSED:
            REFUSED.append(line)


def others():
    """Further ways to get a picture, best first; each is tried when it is
    reached."""
    for card in cards():
        nvidia = read(f"{SYS}/bus/pci/devices/{card}/vendor") == NVIDIA
        if nvidia and driver(card) == "nvidia":
            yield lambda: modprobe("nvidia_drm", "modeset=1", "fbdev=1")
        if not driver(card):
            alias = read(f"{SYS}/bus/pci/devices/{card}/modalias")
            if alias:
                yield lambda alias=alias: modprobe("-a", alias)
        if nvidia:
            yield nouveau


def nouveau():
    """Not next to NVIDIA's own driver, which has just shown nothing."""
    for name in NVIDIA_MODULES:
        subprocess.run(["rmmod", name], stderr=subprocess.DEVNULL, check=False)
    modprobe("nouveau", "modeset=1")


def why_not():
    parts = []
    for card in cards():
        name = driver(card)
        if not name:
            parts.append(f"no driver took graphics card {card}")
        elif not monitors(card):
            parts.append(f"{name} sees no monitor on graphics card {card}")
        else:
            parts.append(f"{name} shows no picture on {', '.join(m for m, _ in monitors(card))}")
    return "; ".join(parts)


def kernel_lines():
    """What the kernel said about the cards, for the host's log of the console."""
    out = subprocess.run(["dmesg"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False).stdout
    want = re.compile("|".join([re.escape(card) for card in cards()]
                               + ["nouveau", "NVRM", "nvidia", "amdgpu", "i915", r"\bxe\b", "drm", "firmware"]))
    return [line for line in out.decode("utf-8", "replace").splitlines() if want.search(line)][-120:]


def save(text):
    os.makedirs(os.path.dirname(RESULT), exist_ok=True)
    with open(f"{RESULT}.new", "w", encoding="utf-8") as out:
        out.write(text + "\n")
    os.chmod(f"{RESULT}.new", 0o644)
    os.replace(f"{RESULT}.new", RESULT)


def main():
    if not cards():
        save("  screen  none")
        return 0
    found = wait(FIRST)
    if not found:
        for attempt in others():
            attempt()
            found = wait(EACH)
            if found:
                break
    if found:
        save(f"  screen  on {', '.join(found)}")
        text = [f"MKULTRA-SCREEN-ON {', '.join(found)}"]
    else:
        save(f"  screen  off {why_not()}")
        text = [f"MKULTRA-SCREEN-OFF {why_not()}", *REFUSED, *kernel_lines()]
    try:
        with open("/dev/console", "w", encoding="utf-8") as out:
            out.write("\r\n".join(text) + "\r\n")
    except OSError:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
