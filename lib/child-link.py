#!/usr/bin/env python3
"""child-link.py - the host's end of the link to the child: files in and out.

  pack DIR           write DIR to stdout as the part of the child's memory
                     image that becomes the agent's work folder 'in'
  fetch CID DEST MB  copy the agent's folder 'out' into the new folder DEST
  save CID DIR MB    the same into a new folder of DIR, named after the time;
                     prints its name, and tells the child that it is stored.
                     Exit code 5: there are no results, 3: refused.
                     With 'last' the agent is paused first, because the child
                     is ended next; 6: copied, but it could not be paused.
                     MK_SAVE_RUN="FILE MARK": only while FILE says MARK, so
                     that it is not the results of a child started since
  watch CID          wait until the child shuts down and holds its results ready
  status CID         print what the child's sandbox audit reported last

Everything that comes from the child is hostile. This program is started as
root only because a connection must come from a reserved port; it becomes the
user behind sudo before it reads a byte (of the child, or of DIR). 'save'
without such a user becomes 'nobody'. Only 'fetch' and 'pack' by root itself,
who names the folder, stay root.
"""

import contextlib
import errno
import gzip
import os
import re
import resource
import stat
import sys
import tarfile
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "child"))
import mkvsock  # noqa: E402

NOBODY = 65534
IMAGE_DIR = "srv/mkultra-files"         # PACKED_FILES in child/sandbox.py
MAX_ENTRIES = 200000
STATUS_MAX = 16384
NO_CHILD = 4094                         # as a child's number


class Refused(Exception):
    pass


class Incomplete(Exception):
    pass


class Nothing(Exception):
    pass


class Moving(Exception):
    pass


def drop_root():
    """For good: to the user behind sudo, else to nobody."""
    if os.geteuid() != 0:
        return
    uid, gid = os.environ.get("SUDO_UID") or "0", os.environ.get("SUDO_GID") or ""
    if uid == "0":
        gid = "0"
    if not (uid.isascii() and uid.isdigit() and gid.isascii() and gid.isdigit()):
        raise Refused("cannot tell whose files these are (SUDO_UID, SUDO_GID)")
    uid, gid = int(uid), int(gid)
    if uid == 0:
        # started by root itself, without sudo: then root's own folders are meant
        if sys.argv[1] in ("fetch", "pack"):
            return
        uid = gid = NOBODY
    os.setgroups(os.getgrouplist(user_name(uid), gid) if uid != NOBODY else [])
    os.setresgid(gid, gid, gid)
    os.setresuid(uid, uid, uid)


def user_name(uid):
    import pwd
    try:
        return pwd.getpwuid(uid).pw_name
    except KeyError:
        return ""


# ------------------------------------------------------------------- pack ---
def header(name, mode, size, mtime, inode):
    fields = (inode, mode, 0, 0, 1, max(0, min(int(mtime), 0xffffffff)), size, 0, 0, 0, 0, len(name) + 1, 0)
    text = b"070701" + b"".join(b"%08X" % f for f in fields) + name + b"\0"
    return text + b"\0" * (-len(text) % 4)


def pack(folder, out):
    """newc cpio, gzip'd: the kernel unpacks it over the child's image."""
    count = total = 0
    with gzip.GzipFile(fileobj=out, mode="wb", compresslevel=1, mtime=0) as dst:
        for name in ("srv", IMAGE_DIR):
            dst.write(header(name.encode(), stat.S_IFDIR | 0o755, 0, 0, 0))
        for top, dirs, files in os.walk(os.fsencode(folder), onerror=stop):
            dirs.sort()
            for entry in sorted(dirs + files):
                path = os.path.join(top, entry)
                name = IMAGE_DIR.encode() + b"/" + os.path.relpath(path, os.fsencode(folder))
                info = os.lstat(path)
                mode = stat.S_IFMT(info.st_mode) | (info.st_mode & 0o777)
                count += 1
                if stat.S_ISDIR(mode):
                    dst.write(header(name, mode, 0, info.st_mtime, count))
                elif stat.S_ISLNK(mode):        # copied as a link, never followed
                    target = os.readlink(path)
                    dst.write(header(name, mode, len(target), info.st_mtime, count))
                    dst.write(target + b"\0" * (-len(target) % 4))
                elif stat.S_ISREG(mode):
                    total += copy_file(path, name, mode, count, dst)
                else:
                    print(f"  left out (not a file): {show(path)}", file=sys.stderr)
        dst.write(header(b"TRAILER!!!", 0, 0, 0, 0))
    return count, total


def stop(error):
    raise error


def copy_file(path, name, mode, inode, dst):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with open(fd, "rb") as src:
        info = os.fstat(src.fileno())
        size = info.st_size
        if size > 0xffffffff:
            raise Refused(f"{show(path)} is larger than 4 GiB, the limit of a memory image")
        dst.write(header(name, mode, size, info.st_mtime, inode))
        left = size
        while left:
            data = src.read(min(left, 1 << 20))
            if not data:
                raise Refused(f"{show(path)} became shorter while it was read")
            dst.write(data)
            left -= len(data)
        dst.write(b"\0" * (-size % 4))
    return size


def show(name):
    """A file name that cannot do anything to a terminal."""
    if isinstance(name, bytes):
        name = os.fsdecode(name)
    return ascii(name)[:200]


# ------------------------------------------------------------------ fetch ---
class Blocks:
    """The stream of broker.py (class Windowed) as a file for tarfile."""

    def __init__(self, drain, sock, limit):
        self.drain = drain
        self.sock = sock
        self.limit = limit
        self.total = 0
        self.block = b""
        self.ended = False

    def read(self, count):
        out = bytearray()
        while len(out) < count:
            if not self.block:
                if self.ended or not self._next():
                    break
            take = count - len(out)
            out += self.block[:take]
            self.block = self.block[take:]
        return bytes(out)

    def _next(self):
        size = int.from_bytes(self.drain.read_exact(4, 60), "little")
        if size > mkvsock.WINDOW:
            raise Refused("the child broke the protocol")
        self.block = self.drain.read_exact(size, 60)
        self.total += size
        if self.total > self.limit:
            raise Refused(f"the results are larger than {self.limit >> 20} MiB (FETCH_MAX_MB)")
        mkvsock.send_all(self.sock, b"k")
        self.ended = size == 0
        return not self.ended

    def missed(self):
        """After the archive: what the child says is missing from it."""
        while self.read(mkvsock.WINDOW):
            pass
        size = int.from_bytes(self.drain.read_exact(4, 60), "little")
        if size > mkvsock.WINDOW:
            raise Refused("the child broke the protocol")
        text = self.drain.read_exact(size, 60).decode("utf-8", "replace")
        mkvsock.send_all(self.sock, b"k")
        return text.split("\n") if text else []


def parts_of(name):
    parts = [p for p in name.split("/") if p not in ("", ".")]
    if name.startswith("/") or ".." in parts or not parts or "\0" in name:
        raise Refused(f"unsafe name {show(name)}")
    return parts


def safe_link(parts, target):
    """A link may only lead to a place inside the folder. '..' is accepted at
    its start alone: after a name it could climb out through another link."""
    steps = [p for p in target.split("/") if p not in ("", ".")]
    up = 0
    while up < len(steps) and steps[up] == "..":
        up += 1
    return not (target.startswith("/") or "\0" in target or ".." in steps[up:] or up > len(parts) - 1)


def unpack(tar, dest, limit):
    files = skipped = total = entries = 0
    links = []
    for info in tar:
        entries += 1
        if entries > MAX_ENTRIES:
            raise Refused(f"more than {MAX_ENTRIES} files")
        parts = parts_of(info.name)
        where = open_parent(dest, parts[:-1])
        try:
            if info.isdir():
                make_dir(parts[-1], where)
            elif info.issym():                  # made last: nothing is written through one
                links.append((parts, info.linkname))
            elif info.isreg() and not info.issparse():
                total += info.size
                if total > limit:
                    raise Refused(f"the results are larger than {limit >> 20} MiB (FETCH_MAX_MB)")
                mode = 0o755 if info.mode & 0o100 else 0o644
                fd = os.open(parts[-1], os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode, dir_fd=where)
                with open(fd, "wb") as out:
                    src = tar.extractfile(info)
                    while data := src.read(1 << 20):
                        out.write(data)
                files += 1
            else:
                skipped += 1
                print(f"  left out (not a plain file): {show(info.name)}", file=sys.stderr)
        finally:
            os.close(where)
    for parts, target in links:
        if not safe_link(parts, target):
            skipped += 1
            print(f"  left out (a link that leads outside): {show('/'.join(parts))}", file=sys.stderr)
            continue
        where = open_parent(dest, parts[:-1])
        try:
            os.symlink(target, parts[-1], dir_fd=where)
        finally:
            os.close(where)
    return files, total, skipped


def make_dir(name, where):
    try:
        os.mkdir(name, 0o755, dir_fd=where)
    except FileExistsError:
        pass                                    # used only through open_parent


def open_parent(dest, parts):
    """The folder PARTS below DEST, step by step and never through a link."""
    fd = os.open(dest, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    for part in parts:
        try:
            make_dir(part, fd)
            following = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
        finally:
            os.close(fd)
        fd = following
    return fd


def new_folder(parent):
    """As the user it is for, who may own what leads there."""
    os.makedirs(parent, mode=0o700, exist_ok=True)
    name = os.path.join(parent, time.strftime("%Y-%m-%d_%H-%M-%S"))
    for more in ("", *(f"-{n}" for n in range(2, 100))):
        if not os.path.lexists(name + more):
            return name + more
    raise Refused(f"no free name in {show(parent)}")


def private_folder(parent):
    """Without a user to give them to: a folder that only root can reach, for
    'nobody', who unpacks in there. Returns its open descriptor and its name."""
    os.makedirs(parent, mode=0o700, exist_ok=True)
    os.chmod(parent, 0o700)
    dest = new_folder(parent)
    os.mkdir(dest, 0o700)
    fd = os.open(dest, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    os.fchown(fd, NOBODY, NOBODY)
    return fd, dest


def hold(cid):
    """The agent stands still until this connection ends. None: it does not."""
    try:
        sock = mkvsock.dial(cid, mkvsock.PORT_HOLD)
    except OSError:                             # a child built before this
        return None
    try:
        sock.settimeout(150)
        said = sock.recv(1)
    except OSError:
        said = b""
    if said == b"H":
        return sock
    sock.close()
    if said == b"B":
        raise Refused("the child's sandbox audit has failed")
    return None


def same_run():
    """Asked once the connections are made: the file changes before the next
    child is started, so until then they lead to the one that was meant."""
    path, _, mark = os.environ.get("MK_SAVE_RUN", "").partition(" ")
    if not path:
        return
    try:
        with open(path, encoding="utf-8") as src:
            now = src.read().strip()
    except FileNotFoundError:
        now = ""
    if now != mark:
        raise Refused("another child runs by now - its results are not the ones to be saved")


def save(cid, parent, limit_mib, last=False):
    """The copy the host keeps by itself. LAST: the child is ended after it, so
    the agent is paused first, and stays so if the copy is complete."""
    held = hold(cid) if last else None
    sock = mkvsock.dial(cid, mkvsock.PORT_RESULTS)
    same_run()
    name = inside = None
    if os.geteuid() == 0 and (os.environ.get("SUDO_UID") or "0") == "0":
        inside, name = private_folder(parent)
    drop_root()
    if inside is not None:
        os.fchdir(inside)
        dest, there = ".", True
    else:
        dest, there = new_folder(parent), False
        name = dest
    receive(sock, dest, limit_mib, there, name)
    empty = not os.listdir(dest)
    if empty and not there:                     # the other one is the caller's to remove
        os.rmdir(dest)
    if last and not (held and stay(held)):
        raise Moving
    if empty:
        raise Nothing


def stay(held):
    """The agent stays paused while the host ends the child."""
    try:
        held.sendall(b"k")
        return held.recv(1) == b"k"
    except OSError:
        return False


def fetch(cid, dest, limit_mib):
    sock = mkvsock.dial(cid, mkvsock.PORT_RESULTS)
    drop_root()
    receive(sock, dest, limit_mib)


def receive(sock, dest, limit_mib, there=False, name=None):
    limit = limit_mib << 20
    resource.setrlimit(resource.RLIMIT_AS, (1 << 30, 1 << 30))
    drain = mkvsock.Drain(sock, 2 * mkvsock.WINDOW)
    if not there:
        os.mkdir(dest, 0o700)
    try:
        # archive overhead: a header per file on top of the contents
        stream = Blocks(drain, sock, limit + (limit >> 2) + (1 << 20))
        with tarfile.open(fileobj=stream, mode="r|") as tar:
            files, total, skipped = unpack(tar, dest, limit)
        missed = stream.missed()
        if name:                                # the child does not end before it hears this
            with contextlib.suppress(OSError, mkvsock.Overflow):
                mkvsock.send_all(sock, b"p" if missed else b"a")
                drain.read(1, 10)
    except Exception:
        print(f"  what had arrived until then is in {show(name or dest)}", file=sys.stderr)
        raise
    finally:
        drain.close()
    if name:
        print(name)
    print(f"{files} file(s), {total} bytes" + (f", {skipped} left out" if skipped else ""))
    for line in missed[:20]:
        print(f"  not complete: {show(line)}", file=sys.stderr)
    if missed:
        raise Incomplete(f"{len(missed)} result(s) could not be read or changed meanwhile")


# ------------------------------------------------------------------ watch ---
def watch(cid):
    sock = mkvsock.dial(cid, mkvsock.PORT_ENDING)
    drop_root()
    sock.settimeout(None)
    if sock.recv(1) != b"E":
        raise EOFError("the connection ended")


# ------------------------------------------------------------------- link ---
def link():
    """Can this kernel talk to a child at all? Asked of one that does not
    exist, so only an error that means "no transport" or "not allowed" counts."""
    with mkvsock.reserved_socket() as sock:
        sock.settimeout(1)
        try:
            sock.connect((NO_CHILD, mkvsock.PORT_STATUS))
        except OSError as err:
            if err.errno in (errno.ENODEV, errno.ENOPROTOOPT, errno.EAFNOSUPPORT, errno.EACCES, errno.EPERM):
                raise


# ----------------------------------------------------------------- status ---
def status(cid):
    sock = mkvsock.dial(cid, mkvsock.PORT_STATUS)
    drop_root()
    drain = mkvsock.Drain(sock, STATUS_MAX)
    text = b""
    try:
        while len(text) < STATUS_MAX:
            data = drain.read(STATUS_MAX, 10)
            if not data:
                break
            text += data
    finally:
        drain.close()
    if not text:
        raise EOFError("the child sent no status")
    print(re.sub(r"[^\n -~]", "?", text.decode("utf-8", "replace")), end="")


def main(argv):
    try:
        if len(argv) == 2 and argv[0] == "pack":
            drop_root()
            if not os.path.isdir(argv[1]):
                raise Refused(f"{show(argv[1])} is not a folder")
            count, total = pack(argv[1], sys.stdout.buffer)
            print(f"{count} {total}", file=sys.stderr)
        elif len(argv) == 4 and argv[0] == "fetch":
            fetch(int(argv[1]), argv[2], int(argv[3]))
        elif argv[:1] == ["save"] and (len(argv) == 4 or argv[4:] == ["last"]):
            save(int(argv[1]), argv[2], int(argv[3]), last=len(argv) == 5)
        elif len(argv) == 2 and argv[0] == "watch":
            watch(int(argv[1]))
        elif argv == ["link"]:
            link()
        elif len(argv) == 2 and argv[0] == "status":
            status(int(argv[1]))
        else:
            print("usage: child-link.py pack DIR | fetch CID DEST MB | save CID DIR MB [last] | watch CID | status CID | link", file=sys.stderr)
            return 2
    except Nothing:
        return 5
    except Moving:
        print("  the agent could not be paused for the copy", file=sys.stderr)
        return 6
    except Incomplete as err:
        print(f"  {err}", file=sys.stderr)
        return 4
    except Refused as err:
        print(f"  refused: {err}", file=sys.stderr)
        return 3 if argv[0] == "save" else 1
    except (mkvsock.Overflow, EOFError, OSError, MemoryError, tarfile.TarError) as err:
        print(f"  {type(err).__name__}: {err}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
