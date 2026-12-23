#!/usr/bin/env python3
"""broker.py - the child's end of the link to the host.

Runs in the child as the user 'agent' with one privilege (ports below 1024),
outside the agent's sandbox. It only answers: the host dials.
  1001  results   one tar of the output folder, then the connection ends
  1002  model     carries one request of the agent to the host's relay
  1003  status    the last result of the sandbox audit
The agent sees none of this, only the UNIX socket MODEL_SOCKET.
"""

import os
import select
import socket
import sys
import tarfile
import threading

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mkvsock  # noqa: E402

OUT_DIR = "/run/mkultra/io/out"
AUDIT_FILE = "/run/mkultra/audit"
MODEL_SOCKET = "/run/mkultra/model/model.sock"


def listen(port):
    sock = mkvsock.new_socket()
    sock.bind((socket.VMADDR_CID_ANY, port))
    sock.listen(16)
    return sock


def from_host(peer):
    cid, port = peer
    return cid == mkvsock.HOST_CID and port < 1024


def serve(port, handler):
    sock = listen(port)
    while True:
        conn, peer = sock.accept()
        if not from_host(peer):
            conn.close()
            continue
        threading.Thread(target=guarded, args=(handler, conn), daemon=True).start()


def guarded(handler, conn):
    try:
        handler(conn)
    except (OSError, EOFError, tarfile.TarError) as err:
        print(f"broker: {handler.__name__}: {err}", file=sys.stderr, flush=True)
    finally:
        conn.close()


class Windowed:
    """File object for tarfile: blocks of at most WINDOW bytes, each preceded
    by its length and followed by one byte from the host once it has read it.
    A block of length 0 ends the stream."""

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
        mkvsock.send_all(self.conn, len(block).to_bytes(4, "little") + block)
        if self.conn.recv(1) != b"k":
            raise EOFError("the host stopped reading")

    def finish(self):
        if self.buf:
            self._block(bytes(self.buf))
        mkvsock.send_all(self.conn, bytes(4))
        self.conn.recv(1)


def results(conn):
    out = Windowed(conn)
    with tarfile.open(fileobj=out, mode="w|", format=tarfile.PAX_FORMAT) as tar:
        for name in sorted(os.listdir(OUT_DIR)):
            add(tar, os.path.join(OUT_DIR, name), name)
    out.finish()


def add(tar, path, name):
    try:
        info = tar.gettarinfo(path, name)
        if info is None or not (info.isreg() or info.isdir() or info.issym() or info.islnk()):
            return
        if info.islnk():                        # send the content once more instead
            info.type, info.linkname = tarfile.REGTYPE, ""
            info.size = os.lstat(path).st_size
        if info.isreg():
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            with open(fd, "rb") as src:
                info.size = os.fstat(src.fileno()).st_size
                tar.addfile(info, Exactly(src, info.size))
            return
        tar.addfile(info)
        if info.isdir():
            for entry in sorted(os.listdir(path)):
                add(tar, os.path.join(path, entry), f"{name}/{entry}")
    except (PermissionError, FileNotFoundError, NotADirectoryError) as err:
        print(f"broker: left out {name!r}: {err.strerror}", file=sys.stderr, flush=True)


class Exactly:
    """SIZE bytes whatever happens to the file meanwhile, so that a file the
    agent is still writing does not break the archive."""

    def __init__(self, src, size):
        self.src = src
        self.left = size

    def read(self, count):
        count = min(count, self.left)
        data = self.src.read(count)
        data += bytes(count - len(data))
        self.left -= count
        return data


def status(conn):
    try:
        with open(AUDIT_FILE, "rb") as src:
            data = src.read(16384)
    except FileNotFoundError:
        data = b"PENDING the sandbox audit has not finished yet\n"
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
    services = [(mkvsock.PORT_RESULTS, results), (mkvsock.PORT_STATUS, status)]
    with open("/proc/cmdline", encoding="utf-8") as src:
        relayed = "mkultra.model=relay" in src.read().split()
    if relayed:
        AGENT_SIDE = model_listener()
        services.append((mkvsock.PORT_MODEL, model))
    threads = [threading.Thread(target=serve, args=s) for s in services]
    for thread in threads:
        thread.start()
    print(f"broker: ready ({', '.join(h.__name__ for _, h in services)})", flush=True)
    for thread in threads:
        thread.join()


if __name__ == "__main__":
    main()
