#!/usr/bin/env python3
"""broker.py - the child's end of the link to the host.

Runs in the child as the user 'agent' with one privilege (ports below 1024),
outside the agent's sandbox. It only answers: the host dials.
  1001  results   one tar of the output folder, then the connection ends
  1002  model     carries one request of the agent to the host's relay
  1003  status    the last result of the sandbox audit, and of the screen
  1004  ending    says when the child shuts down and waits for its results to be saved
  1005  hold      pauses the agent until the connection ends: the last copy before a stop
The agent sees none of this, only the UNIX socket MODEL_SOCKET.
"""

import os
import select
import socket
import stat
import sys
import tarfile
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mkvsock  # noqa: E402

OUT_DIR = "/run/mkultra/io/out"
AUDIT_FILE = "/run/mkultra/audit"
SCREEN_FILE = "/run/mkultra/screen"
MODEL_SOCKET = "/run/mkultra/model/model.sock"
# between this program and 'sandbox.py end', which holds up the shutdown
ENDING = "/run/mkultra/ending"
LINK_DIR = "/run/mkultra/link"
WATCHED, TAKING, TAKEN = (f"{LINK_DIR}/{name}" for name in ("watched", "taking", "taken"))
# between this program and 'sandbox.py hold': one name for each request
HOLD, HELD = f"{LINK_DIR}/hold", "/run/mkultra/held"
KEPT = "kept-"          # in front of a request whose copy is made
HOLD_WAIT = 120         # an audit or a new session may be under way
HOLD_KEPT = 420         # after the copy: the host waits up to 300 s for its other commands before it ends this child
MAX_DEPTH = 200         # folders inside each other; one file descriptor each


def listen(port):
    sock = mkvsock.new_socket()
    sock.bind((socket.VMADDR_CID_ANY, port))
    sock.listen(16)
    return sock


def from_host(peer):
    cid, port = peer
    return cid == mkvsock.HOST_CID and port < 1024


def serve(sock, handler):
    while True:
        try:
            conn, peer = sock.accept()
        except OSError as err:
            # not this thread alone: the port would stay unserved. The unit
            # starts the broker again.
            print(f"broker: {handler.__name__}: {err}", file=sys.stderr, flush=True)
            os._exit(1)
        if not from_host(peer):
            conn.close()
            continue
        threading.Thread(target=guarded, args=(handler, conn), daemon=True).start()


def guarded(handler, conn):
    try:
        handler(conn)
    except Exception as err:  # noqa: BLE001 - one connection, not the broker
        print(f"broker: {handler.__name__}: {type(err).__name__}: {err}", file=sys.stderr, flush=True)
    finally:
        conn.close()


class Windowed:
    """File object for tarfile: blocks of at most WINDOW bytes, each preceded
    by its length and followed by one byte from the host once it has read it.
    A block of length 0 ends the stream; one more block follows it, with a
    line for each result that is missing or changed (empty if none is).
    A lost connection is an EOFError: an OSError means a file."""

    def __init__(self, conn):
        self.conn = conn
        self.buf = bytearray()

    def write(self, data):
        self.buf += data
        while len(self.buf) >= mkvsock.WINDOW:
            self._block(bytes(self.buf[:mkvsock.WINDOW]))
            del self.buf[:mkvsock.WINDOW]
        return len(data)

    def _block(self, block):
        try:
            mkvsock.send_all(self.conn, len(block).to_bytes(4, "little") + block)
            answer = self.conn.recv(1)
        except OSError as err:
            raise EOFError(f"the host is gone: {err}") from err
        if answer != b"k":
            raise EOFError("the host stopped reading")

    def finish(self, missed):
        if self.buf:
            self._block(bytes(self.buf))
        self._block(b"")
        text = "\n".join(line.replace("\n", "?") for line in missed)
        self._block(text.encode("utf-8", "replace")[:mkvsock.WINDOW])


TAKERS = []
TAKERS_LOCK = threading.Lock()


def results(conn):
    """The child may end once the host says that the copy is on its disk.
    Only the copy it keeps by itself says so, not one that a person fetches."""
    ending = os.path.exists(ENDING)
    with TAKERS_LOCK:
        TAKERS.append(conn)
        mark(TAKING, True)
    try:
        send_results(conn)
        said = conn.recv(1)
        if ending and said in (b"a", b"p"):     # all, or all but what could not be read
            mark(TAKEN, True, "all" if said == b"a" else "part")
    finally:
        with TAKERS_LOCK:
            TAKERS.remove(conn)
            if not TAKERS:
                mark(TAKING, False)


def mark(path, there, text=""):
    try:
        if there:
            with open(f"{path}.new", "w", encoding="ascii") as out:
                out.write(text)
            os.rename(f"{path}.new", path)
        else:
            os.unlink(path)
    except OSError:
        pass


WATCHERS = []
WATCHING = threading.Lock()                     # the list and its marker change together


def ending(conn):
    """The host waits here for the whole life of the child."""
    with WATCHING:
        WATCHERS.append(conn)
        mark(WATCHED, True)
    try:
        while not os.path.exists(ENDING):
            if select.select([conn], [], [], 0.5)[0]:
                return                          # the host has gone
        mkvsock.send_all(conn, b"E")
        conn.recv(1)
    finally:
        with WATCHING:
            WATCHERS.remove(conn)
            if not WATCHERS:
                mark(WATCHED, False)


def hold(conn):
    """The agent stands still from the answer "H" until the host has gone, or,
    if the host has its copy and ends this child, for a little longer."""
    name = os.urandom(8).hex()
    mark(f"{LINK_DIR}/{name}", True)            # made there: 'hold' lists requests only
    os.rename(f"{LINK_DIR}/{name}", f"{HOLD}/{name}")
    try:
        until = time.monotonic() + HOLD_WAIT
        while not os.path.exists(f"{HELD}/{name}"):
            if time.monotonic() > until or select.select([conn], [], [], 0.1)[0]:
                return
        with open(f"{HELD}/{name}", encoding="ascii") as src:
            said = src.read()
            if said != "held":
                conn.sendall(b"B" if said == "broken" else b"N")
                conn.recv(1)
                return
        conn.sendall(b"H")
        if conn.recv(1) == b"k":
            mark(f"{LINK_DIR}/{name}", True)
            os.rename(f"{LINK_DIR}/{name}", f"{HOLD}/{KEPT}{name}")
            conn.sendall(b"k")
            time.sleep(HOLD_KEPT)
    finally:
        mark(f"{HOLD}/{KEPT}{name}", False)
        mark(f"{HOLD}/{name}", False)


def holds_left():
    """By a broker that was started again. The host counts on what it was
    promised: such a pause goes on for its time."""
    for name in os.listdir(HOLD):
        if name.startswith(KEPT):
            later = threading.Timer(HOLD_KEPT, mark, (f"{HOLD}/{name}", False))
            later.daemon = True
            later.start()
        else:
            mark(f"{HOLD}/{name}", False)


def send_results(conn):
    out = Windowed(conn)
    missed = []
    with tarfile.open(fileobj=out, mode="w|", format=tarfile.PAX_FORMAT) as tar:
        top = os.open(OUT_DIR, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            read = {}
            add_folder(tar, top, "", 0, missed, read)
            compare(read, stamps(top, "", 0, {}), missed)
        finally:
            os.close(top)
    out.finish(missed)


def add_folder(tar, folder, prefix, depth, missed, read):
    """Everything in the open folder FOLDER. The agent can change its files
    meanwhile, so nothing is looked up by its path a second time: a folder
    swapped for a link must not lead out of OUT_DIR. What could not be read
    goes to MISSED and the rest goes on; READ gets the stamp each result had
    before it was read."""
    for entry in sorted(os.listdir(folder)):
        name = prefix + entry
        try:
            add(tar, folder, entry, name, depth, missed, read)
        except OSError as err:
            missed.append(f"{name}: {err.strerror}")


def stamp(seen):
    # ctime: the agent can set mtime back, but not this one
    return stat.S_IFMT(seen.st_mode), seen.st_ino, seen.st_size, seen.st_mtime_ns, seen.st_ctime_ns


def stamps(folder, prefix, depth, found):
    """The stamps of all results as they are now, for a comparison with READ.
    A folder has none: what matters is in it."""
    for entry in os.listdir(folder):
        name = prefix + entry
        try:
            seen = os.stat(entry, dir_fd=folder, follow_symlinks=False)
            if stat.S_ISDIR(seen.st_mode):
                found[name] = None
                if depth < MAX_DEPTH:
                    fd = os.open(entry, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=folder)
                    try:
                        stamps(fd, name + "/", depth + 1, found)
                    finally:
                        os.close(fd)
            elif stat.S_ISREG(seen.st_mode) or stat.S_ISLNK(seen.st_mode):
                found[name] = stamp(seen)
        except OSError:
            pass                                # gone, or reported when it was read
    return found


def compare(read, now, missed):
    """The archive holds the results of one moment only if none of them has
    changed between its own turn and the end."""
    known = {line.rpartition(": ")[0] for line in missed}
    for name in sorted(read.keys() | now.keys()):
        if name in known:
            continue
        if name not in now:
            missed.append(f"{name}: was removed while the results were read")
        elif name not in read:
            missed.append(f"{name}: was added while the results were read")
        elif read[name] != now[name]:
            missed.append(f"{name}: changed while the results were read")


def add(tar, folder, entry, name, depth, missed, read):
    info = tarfile.TarInfo(name)
    seen = os.stat(entry, dir_fd=folder, follow_symlinks=False)
    info.mode, info.mtime = stat.S_IMODE(seen.st_mode), int(seen.st_mtime)
    if stat.S_ISLNK(seen.st_mode):
        read[name] = stamp(seen)
        info.type, info.linkname = tarfile.SYMTYPE, os.readlink(entry, dir_fd=folder)
        tar.addfile(info)
    elif stat.S_ISDIR(seen.st_mode):
        if depth >= MAX_DEPTH:
            missed.append(f"{name}: too many folders inside each other")
            return
        fd = os.open(entry, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=folder)
        try:
            read[name] = None
            info.type = tarfile.DIRTYPE
            tar.addfile(info)
            add_folder(tar, fd, name + "/", depth + 1, missed, read)
        finally:
            os.close(fd)
    elif stat.S_ISREG(seen.st_mode):
        fd = os.open(entry, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=folder)
        with open(fd, "rb") as file:
            before = os.fstat(fd)
            if not stat.S_ISREG(before.st_mode):
                missed.append(f"{name}: changed while it was read")
                return
            read[name] = stamp(before)
            info.size = before.st_size
            src = Exactly(file, info.size)
            tar.addfile(info, src)
            if src.short:
                missed.append(f"{name}: changed while it was read")
    # anything else (pipes, sockets, devices) is not a result


class Exactly:
    """SIZE bytes whatever happens to the file meanwhile, so that a file the
    agent is still writing does not break the archive."""

    def __init__(self, src, size):
        self.src = src
        self.left = size
        self.short = False

    def read(self, count):
        count = min(count, self.left)
        try:
            data = self.src.read(count) or b""
        except OSError:
            data = b""
        if len(data) < count:
            self.short = True
            data += bytes(count - len(data))
        self.left -= count
        return data


def status(conn):
    try:
        with open(AUDIT_FILE, "rb") as src:
            data = src.read(16384)
    except FileNotFoundError:
        data = b"PENDING the sandbox audit has not finished yet\n"
    try:
        with open(SCREEN_FILE, "rb") as src:
            data += src.read(2048)
    except FileNotFoundError:
        pass
    mkvsock.send_all(conn, data)
    conn.shutdown(socket.SHUT_WR)
    conn.recv(1)


def pump(src, dst, send):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            send(dst, data)
    except OSError:
        pass
    try:
        dst.shutdown(socket.SHUT_WR)
    except OSError:
        pass


def model_listener():
    try:
        os.unlink(MODEL_SOCKET)
    except FileNotFoundError:
        pass
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM | socket.SOCK_CLOEXEC)
    sock.bind(MODEL_SOCKET)
    os.chmod(MODEL_SOCKET, 0o666)               # the sandboxed agent has another UID
    sock.listen(16)
    sock.setblocking(False)
    return sock


AGENT_SIDE = None


def model(conn):
    # an idle connection of the host waits here for the agent's next request
    while True:
        ready, _, _ = select.select([AGENT_SIDE, conn], [], [])
        if conn in ready:                       # the relay has gone
            return
        try:
            request, _ = AGENT_SIDE.accept()
            break
        except BlockingIOError:                 # another thread was faster
            continue
    request.setblocking(True)
    with request:
        mkvsock.send_all(conn, b"G")
        threading.Thread(target=pump, args=(request, conn, mkvsock.send_all), daemon=True).start()
        pump(conn, request, lambda dst, data: dst.sendall(data))


def main():
    global AGENT_SIDE
    for left in (WATCHED, TAKING, TAKEN):       # by a broker that was started again
        mark(left, False)
    os.makedirs(HOLD, exist_ok=True)
    holds_left()
    services = [(mkvsock.PORT_RESULTS, results), (mkvsock.PORT_STATUS, status), (mkvsock.PORT_ENDING, ending),
                (mkvsock.PORT_HOLD, hold)]
    with open("/proc/cmdline", encoding="utf-8") as src:
        relayed = "mkultra.model=relay" in src.read().split()
    if relayed:
        AGENT_SIDE = model_listener()
        services.append((mkvsock.PORT_MODEL, model))
    # all ports first: one that cannot be had ends the program here
    services = [(listen(port), handler) for port, handler in services]
    threads = [threading.Thread(target=serve, args=s) for s in services]
    for thread in threads:
        thread.start()
    print(f"broker: ready ({', '.join(h.__name__ for _, h in services)})", flush=True)
    for thread in threads:
        thread.join()


if __name__ == "__main__":
    main()
