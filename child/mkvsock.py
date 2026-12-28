"""mkvsock - the socket between the host kernel and the child kernel.

Used on both sides. What the kernel's transport (net/vmw_vsock/mk_transport.c)
does not do has to be done here:
  - it has no flow control: unread data is queued in kernel memory without a
    limit, so the host never leaves a connection unread (Drain)
  - a send fails with ENOSPC while the message ring is full instead of waiting
  - any user may open such a socket: both sides accept only peers whose port is
    below 1024, which takes a privilege to bind (kerf exec does the same)
The host always dials; nothing on the host listens on a vsock port.
"""

import errno
import random
import socket
import threading
import time

SO_VM_SOCKETS_TRANSPORT = 9
VSOCK_TRANSPORT_MULTIKERNEL = 1
HOST_CID = 0

PORT_RESULTS = 1001
PORT_MODEL = 1002
PORT_STATUS = 1003
PORT_ENDING = 1004
PORT_HOLD = 1005

CHUNK = 3900            # one message of the transport carries just under 4 KiB
WINDOW = 65536          # most a sender may have unacknowledged


class Overflow(Exception):
    """The peer sent more than it was allowed to."""


def new_socket():
    sock = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM | socket.SOCK_CLOEXEC)
    sock.setsockopt(socket.AF_VSOCK, SO_VM_SOCKETS_TRANSPORT, VSOCK_TRANSPORT_MULTIKERNEL)
    return sock


def reserved_socket():
    """A socket bound to a reserved port of our own."""
    # not 1001-1023: the broker's ports, and kerf exec's
    ports = random.sample(range(600, 1000), 50)
    sock = new_socket()
    try:
        for own in ports:
            try:
                sock.bind((socket.VMADDR_CID_ANY, own))
                break
            except OSError as err:
                if err.errno != errno.EADDRINUSE:
                    raise
        else:
            raise OSError(errno.EADDRINUSE, "no free reserved vsock port")
        return sock
    except BaseException:
        sock.close()
        raise


def dial(cid, port, timeout=5.0):
    """Connect to a port of the child from a reserved port of our own."""
    sock = reserved_socket()
    try:
        sock.settimeout(timeout)
        sock.connect((cid, port))
        return sock
    except BaseException:
        sock.close()
        raise


def send_all(sock, data, timeout=60.0):
    """sendall() for a transport that refuses instead of waiting."""
    view = memoryview(data)
    deadline = time.monotonic() + timeout
    while view:
        try:
            sent = sock.send(view[:CHUNK])
        except OSError as err:
            if err.errno not in (errno.ENOSPC, errno.EAGAIN, errno.ENOBUFS, errno.EINTR):
                raise
            if time.monotonic() > deadline:
                raise TimeoutError("the other kernel does not take the data") from err
            time.sleep(0.001)
            continue
        view = view[sent:]


class Drain:
    """Reads a socket from the moment it exists, so nothing piles up in the
    kernel. LIMIT bytes may wait here; one more ends the connection."""

    def __init__(self, sock, limit):
        self.sock = sock
        self.limit = limit
        self.buf = bytearray()
        self.cond = threading.Condition()
        self.eof = False
        self.error = None
        sock.settimeout(None)
        threading.Thread(target=self._run, daemon=True).start()

    def _run(self):
        error = None
        while True:
            try:
                data = self.sock.recv(65536)
            except OSError as err:
                error = err
                break
            if not data:
                break
            with self.cond:
                if len(self.buf) + len(data) > self.limit:
                    error = Overflow("the child sent more than allowed")
                    break
                self.buf += data
                self.cond.notify_all()
        with self.cond:
            self.error = error
            self.eof = True
            self.cond.notify_all()
        if isinstance(error, Overflow):
            self.close()

    def close(self):
        """Ends the connection; the kernel then frees what it still holds."""
        try:
            self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        self.sock.close()

    def read(self, most, timeout=None):
        """Up to MOST bytes; b'' at the end of the stream, OSError if the
        connection broke instead of ending."""
        with self.cond:
            if not self.cond.wait_for(lambda: self.buf or self.eof, timeout):
                raise TimeoutError("the child does not answer")
            if self.error is not None and (isinstance(self.error, Overflow) or not self.buf):
                raise self.error
            data = bytes(self.buf[:most])
            del self.buf[:most]
            return data

    def read_exact(self, count, timeout=None):
        out = bytearray()
        while len(out) < count:
            data = self.read(count - len(out), timeout)
            if not data:
                raise EOFError("the connection ended early")
            out += data
        return bytes(out)
