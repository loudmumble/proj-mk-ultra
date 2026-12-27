#!/usr/bin/env python3
"""console-filter.py - attach to a child console without trusting its output.

Usage: console-filter.py [--charset LOCALE] -- COMMAND [ARG]...

Runs COMMAND (kerf console / kerf start --console) on a pseudo-terminal of
its own and copies between it and the real terminal. Input passes through
unchanged. Output is reduced to an ALLOW-list, because every byte of it is
chosen by the child: plain text, colours, cursor movement, erasing and the
few screen modes editors need. Everything else is dropped, above all
  - requests the terminal answers by itself (the answer would be typed
    into whatever reads the terminal next, e.g. root's shell after a detach)
  - OSC/DCS/APC/PM/SOS strings (clipboard, title, hyperlinks, key mappings)
  - printing, mouse reporting, resets, 8-bit control characters
On exit the modes the child switched on are switched off again.

COMMAND needs root (it opens /dev/mktty); reading what the child sends does
not. So this process gives root up, for the user who called sudo, as soon as
COMMAND has started and before the first byte of the child is read.
"""

import codecs
import fcntl
import os
import pty
import re
import select
import signal
import sys
import termios
import tty

C0_OK = set("\a\b\t\n\r\x0e\x0f")
ESC_OK = set("78DEMH=>")
CHARSETS = {i + f for i in "()" for f in "0AB"}
CSI_OK = set("@ABCDEFGHJKLMPSTXdfgmrsu")
PARAMS = re.compile(r"[0-9]{0,4}(?:[;:][0-9]{0,4}){0,31}")
PRIVATE_MODES = {"1", "7", "12", "25", "47", "1047", "1049"}
ALT_SCREEN = {"47", "1047", "1049"}
# invisible characters that reorder the text around them
BIDI = set("\u202a\u202b\u202c\u202d\u202e\u2066\u2067\u2068\u2069")
NOBODY = 65534
MAX_CSI = 160
MAX_STRING = 65536      # an unterminated string must not silence the console

GROUND, ESC, CHARSET, SKIP, CSI, STRING, STRING_ESC = range(7)


class Filter:
    """Incremental: sequences and characters may be split over any reads."""

    def __init__(self, utf8=True):
        self.utf8 = utf8
        self.decoder = codecs.getincrementaldecoder("utf-8")("replace")
        self.state = GROUND
        self.buf = ""
        self.count = 0
        self.modes = {}         # private mode -> last setting
        self.insert = False
        self.region = False

    def feed(self, data):
        out = []
        for ch in self.decoder.decode(data):
            self._char(ch, out)
        # In a terminal that is not UTF-8, the bytes of a multi-byte
        # character can themselves be 8-bit control characters.
        return "".join(out).encode("utf-8" if self.utf8 else "ascii", "replace")

    def _char(self, ch, out):
        if ch == "\x1b":
            self.state = STRING_ESC if self.state in (STRING, STRING_ESC) else ESC
            return
        if ch in "\x18\x1a":                    # CAN, SUB abort any sequence
            self.state = GROUND
            return
        if self.state == GROUND:
            self._ground(ch, out)
        elif self.state == ESC:
            self._escape(ch, out)
        elif self.state == CHARSET:
            if self.buf + ch in CHARSETS:
                out.append("\x1b" + self.buf + ch)
            self.state = GROUND
        elif self.state == SKIP:                # ESC, intermediates, final
            if not " " <= ch <= "/":
                self.state = GROUND
        elif self.state == CSI:
            self._csi(ch, out)
        elif self.state == STRING_ESC:
            if ch == "\\":
                self.state = GROUND
            else:                               # ESC aborts the string
                self.state = ESC
                self._escape(ch, out)
        else:
            self.count += 1
            if ch == "\a" or self.count >= MAX_STRING:
                self.state = GROUND

    def _ground(self, ch, out):
        if ch < " ":
            if ch in C0_OK:
                out.append(ch)
        elif not ("\x7f" <= ch <= "\x9f" or ch in BIDI):
            out.append(ch)

    def _escape(self, ch, out):
        self.state = GROUND
        if ch == "[":
            self.state, self.buf = CSI, ""
        elif ch in "]PX^_":
            self.state, self.count = STRING, 0
        elif ch in "()":
            self.state, self.buf = CHARSET, ch
        elif " " <= ch <= "/":
            self.state = SKIP
        elif ch in ESC_OK:
            out.append("\x1b" + ch)

    def _csi(self, ch, out):
        if " " <= ch <= "?":
            # keep reading an overlong one to its end, but do not store it
            if len(self.buf) <= MAX_CSI:
                self.buf += ch
            return
        self.state = GROUND
        if not "@" <= ch <= "~":
            return
        body = self.buf
        if len(body) > MAX_CSI:
            return
        if body.startswith("?") and ch in "hl":
            keep = [m for m in body[1:].split(";") if m in PRIVATE_MODES]
            for mode in keep:
                self.modes[mode] = ch == "h"
            if keep:
                out.append("\x1b[?" + ";".join(keep) + ch)
        elif not PARAMS.fullmatch(body):
            return
        elif ch in "hl":
            if body == "4":
                self.insert = ch == "h"
                out.append("\x1b[4" + ch)
        elif ch == "J" and body not in ("", "0", "1", "2"):
            return                              # 3J wipes the scrollback
        elif ch in CSI_OK:
            if ch == "r":
                self.region = True
            out.append("\x1b[" + body + ch)

    def restore(self):
        """What puts the terminal back as it was before the child used it."""
        out = "\x1b[0m\x1b(B\x0f"
        if self.insert:
            out += "\x1b[4l"
        if self.region:
            out += "\x1b7\x1b[r\x1b8"
        if self.modes.get("1"):
            out += "\x1b[?1l\x1b>"
        if self.modes.get("7") is False:
            out += "\x1b[?7h"
        for mode in sorted(ALT_SCREEN):
            if self.modes.get(mode):
                out += f"\x1b[?{mode}l"
        if self.modes.get("25") is False:
            out += "\x1b[?25h"
        return out.encode()


def write_all(fd, data):
    while data:
        data = data[os.write(fd, data):]


def copy_winsize(master):
    try:
        size = fcntl.ioctl(0, termios.TIOCGWINSZ, b"\0" * 8)
        fcntl.ioctl(master, termios.TIOCSWINSZ, size)
    except OSError:
        pass


def terminated(signo, _frame):
    raise SystemExit(128 + signo)


def drop_root():
    """For good: to the user behind sudo, else to nobody."""
    if os.geteuid() != 0:
        return
    try:
        uid, gid = int(os.environ["SUDO_UID"]), int(os.environ["SUDO_GID"])
    except (KeyError, ValueError):
        uid = gid = 0
    if uid <= 0 or gid <= 0:
        uid = gid = NOBODY
    os.setgroups([])
    os.setresgid(gid, gid, gid)
    os.setresuid(uid, uid, uid)


def run(command, utf8):
    pid, master = pty.fork()
    if pid == 0:
        try:
            os.execvp(command[0], command)
        except OSError as err:
            os.write(2, f"{command[0]}: {err.strerror}\n".encode())
        os._exit(127)
    drop_root()
    flt = Filter(utf8)
    copy_winsize(master)
    signal.signal(signal.SIGWINCH, lambda *_: copy_winsize(master))
    for signo in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(signo, terminated)
    saved = termios.tcgetattr(0) if os.isatty(0) else None
    try:
        if saved is not None:
            tty.setraw(0)
        sources = [0, master]
        while True:
            ready, _, _ = select.select(sources, [], [])
            if master in ready:
                try:
                    data = os.read(master, 65536)
                except OSError:                 # EIO: COMMAND has gone
                    data = b""
                if not data:
                    break
                write_all(1, flt.feed(data))
            if 0 in ready:
                data = os.read(0, 4096)
                if data:
                    write_all(master, data)
                else:
                    sources.remove(0)
    finally:
        try:
            write_all(1, flt.restore())
        except OSError:
            pass
        if saved is not None:
            termios.tcsetattr(0, termios.TCSADRAIN, saved)
        os.close(master)                        # hangs up COMMAND if it still runs
    # COMMAND still runs as root, so it cannot be signalled from here: the
    # hangup above ends it
    return os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])


def main(argv):
    charset = ""
    if argv[:1] == ["--charset"] and len(argv) > 1:
        charset, argv = argv[1], argv[2:]
    if argv[:1] != ["--"] or len(argv) < 2:
        print("usage: console-filter.py [--charset LOCALE] -- COMMAND [ARG]...", file=sys.stderr)
        return 2
    code = run(argv[1:], re.search(r"utf-?8", charset, re.I) is not None)
    return 128 - code if code < 0 else code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
