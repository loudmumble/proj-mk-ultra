#!/usr/bin/env python3
"""child-link.py - the host's end of the link to the child: files in and out.

  pack DIR           write DIR to stdout as the part of the child's memory
                     image that becomes the agent's work folder 'in'
  fetch CID DEST MB  copy the agent's folder 'out' into the new folder DEST
  save CID DIR MB    the same into a new folder of DIR, named after the time;
                     prints its name, exit code 5 if there are no results
  watch CID          wait until the child shuts down and holds its results ready
  status CID         print what the child's sandbox audit reported last

Everything that comes from the child is hostile. This program is started as
root only because a connection must come from a reserved port; it becomes the
user behind sudo before it reads a byte (of the child, or of DIR).
"""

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


class Refused(Exception):
    pass


class Incomplete(Exception):
    pass


class Nothing(Exception):
    pass


def drop_root():
    """For good: to the user behind sudo, else to nobody."""
    if os.geteuid() != 0:
        return
    try:
        uid, gid = int(os.environ["SUDO_UID"]), int(os.environ["SUDO_GID"])
    except (KeyError, ValueError):
        uid = gid = 0
    if uid <= 0 or gid <= 0:
        # started by root itself, without sudo: then root's own folders are meant
        if sys.argv[1] in ("fetch", "save", "pack"):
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


def save(cid, parent, limit_mib):
    dest = fetch(cid, parent, limit_mib, into=True)
    if not os.listdir(dest):
        os.rmdir(dest)
        raise Nothing


def fetch(cid, dest, limit_mib, into=False):
    limit = limit_mib << 20
    sock = mkvsock.dial(cid, mkvsock.PORT_RESULTS)
    drop_root()
    if into:
        dest = new_folder(dest)
    resource.setrlimit(resource.RLIMIT_AS, (1 << 30, 1 << 30))
    drain = mkvsock.Drain(sock, 2 * mkvsock.WINDOW)
    os.mkdir(dest, 0o700)
    try:
        # archive overhead: a header per file on top of the contents
        stream = Blocks(drain, sock, limit + (limit >> 2) + (1 << 20))
        with tarfile.open(fileobj=stream, mode="r|") as tar:
            files, total, skipped = unpack(tar, dest, limit)
        missed = stream.missed()
    except Exception:
        print(f"  what had arrived until then is in {show(dest)}", file=sys.stderr)
        raise
    finally:
        drain.close()
    if into:
        print(dest)
    print(f"{files} file(s), {total} bytes" + (f", {skipped} left out" if skipped else ""))
    for line in missed[:20]:
        print(f"  not complete: {show(line)}", file=sys.stderr)
    if missed:
        raise Incomplete(f"{len(missed)} result(s) could not be read or changed meanwhile")
    return dest


# ------------------------------------------------------------------ watch ---
def watch(cid):
    sock = mkvsock.dial(cid, mkvsock.PORT_ENDING)
    drop_root()
    sock.settimeout(None)
    if sock.recv(1) != b"E":
        raise EOFError("the connection ended")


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
        elif len(argv) == 4 and argv[0] == "save":
            save(int(argv[1]), argv[2], int(argv[3]))
        elif len(argv) == 2 and argv[0] == "watch":
            watch(int(argv[1]))
        elif len(argv) == 2 and argv[0] == "status":
            status(int(argv[1]))
        else:
            print("usage: child-link.py pack DIR | fetch CID DEST MB | save CID DIR MB | watch CID | status CID", file=sys.stderr)
            return 2
    except Nothing:
        return 5
    except Incomplete as err:
        print(f"  {err}", file=sys.stderr)
        return 4
    except (Refused, mkvsock.Overflow, EOFError, OSError, MemoryError, tarfile.TarError) as err:
        print(f"  {type(err).__name__}: {err}" if not isinstance(err, Refused) else f"  refused: {err}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
