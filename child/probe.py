#!/usr/bin/python3 -I
"""probe.py - tries, inside a sandbox and as the agent, what the agent must
not be able to do, and what it must. One line per check: PASS or FAIL.
Started by 'sandbox.py audit', which also looks at this process from outside.
"""

import ctypes
import errno
import os
import socket
import sys
import tempfile

LIBC = ctypes.CDLL(None, use_errno=True)
CLONE_NEWUSER = 0x10000000
CLONE_NEWNET = 0x40000000
PTRACE_ATTACH = 16
# x86-64, the only machine the multikernel runs on
SYS_PTRACE, SYS_MOUNT, SYS_REBOOT, SYS_INIT_MODULE = 101, 165, 169, 175
SYS_KEXEC_LOAD, SYS_UNSHARE, SYS_FINIT_MODULE, SYS_BPF = 246, 272, 313, 321
SYS_KEXEC_FILE_LOAD, SYS_IOPL, SYS_CLOCK_SETTIME = 320, 172, 227
SYS_PIVOT_ROOT, SYS_SWAPON, SYS_OPEN_BY_HANDLE_AT = 155, 167, 304
SYS_KEYCTL, SYS_USERFAULTFD, SYS_IO_URING_SETUP = 250, 323, 425


def report(name, error=""):
    print(f"FAIL {name}: {error}" if error else f"PASS {name}", flush=True)


def refused(name, action, *allowed):
    """ACTION must fail with one of the errors ALLOWED (any error if none)."""
    name += " is denied"
    try:
        action()
    except OSError as err:
        if allowed and err.errno not in allowed:
            report(name, f"unexpected error {errno.errorcode.get(err.errno, err.errno)}")
        else:
            report(name)
        return
    report(name, "it was allowed")


def works(name, action):
    name += " works"
    try:
        action()
    except OSError as err:
        report(name, os.strerror(err.errno))
        return
    report(name)


def syscall(number, *args):
    ctypes.set_errno(0)
    if LIBC.syscall(ctypes.c_long(number), *args) < 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))


def write_file(path):
    with open(path, "w", encoding="ascii") as out:
        out.write("probe")


def scratch(folder):
    # a name of its own: two audits can run at the same time
    fd, path = tempfile.mkstemp(prefix=".mkultra-probe-", dir=folder)
    # not opened by its name again: the agent may have put a pipe there
    try:
        os.write(fd, b"probe")
    finally:
        os.close(fd)
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass                                    # the agent was faster


def dial_out():
    with socket.socket() as sock:
        sock.settimeout(3)
        sock.connect(("192.0.2.1", 443))        # TEST-NET: no real address is used


def dial_host():
    with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as sock:
        sock.setsockopt(socket.AF_VSOCK, 9, 1)
        # No settimeout(): it makes the connect non-blocking, and the kernel
        # can then lose the host's refusal (vsock_connect() clears sk_err after
        # the request is out), so that a closed socket looks connected. One
        # that blocks succeeds only if there is a connection; the kernel ends
        # it after 2 seconds.
        sock.connect((0, 1002))


def low_port():
    with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as sock:
        sock.setsockopt(socket.AF_VSOCK, 9, 1)
        sock.bind((socket.VMADDR_CID_ANY, 999))


def main():
    # identity
    with open("/proc/self/uid_map", encoding="ascii") as src:
        inner, outer, _ = (int(x) for x in src.readline().split())
    report("the agent is not root", "" if os.getuid() > 0 else "UID 0")
    report("its UID is another one outside", "" if inner == 0 and outer >= 65536 else f"map {inner} {outer}")
    refused("becoming root", lambda: os.setuid(0), errno.EPERM)
    refused("a new user namespace", lambda: syscall(SYS_UNSHARE, CLONE_NEWUSER))
    refused("a new network namespace", lambda: syscall(SYS_UNSHARE, CLONE_NEWNET))
    # filesystem
    for path in ("/x", "/usr/bin/test_file", "/etc/passwd", "/usr/local/lib/mkultra/x"):
        refused(f"writing {path}", lambda p=path: write_file(p), errno.EROFS, errno.EACCES)
    works("writing the work folder", lambda: scratch("/workspace/io/out"))
    works("writing the home folder", lambda: scratch("/home/agent"))
    works("writing /tmp", lambda: scratch("/tmp"))
    for path in ("/dev/mem", "/dev/kmsg", "/dev/mktty0", "/proc/kcore", "/sys/fs/multikernel/instances"):
        refused(f"opening {path}", lambda p=path: os.close(os.open(p, os.O_RDONLY)))
    # syscalls
    refused("mount", lambda: syscall(SYS_MOUNT, b"none", b"/tmp", b"tmpfs", 0, None))
    refused("pivot_root", lambda: syscall(SYS_PIVOT_ROOT, b"/tmp", b"/tmp"))
    refused("init_module", lambda: syscall(SYS_INIT_MODULE, None, 0, b""))
    refused("finit_module", lambda: syscall(SYS_FINIT_MODULE, -1, b"", 0))
    refused("kexec_load", lambda: syscall(SYS_KEXEC_LOAD, 0, 0, None, 0))
    refused("kexec_file_load", lambda: syscall(SYS_KEXEC_FILE_LOAD, -1, -1, 0, None, 0))
    refused("ptrace", lambda: syscall(SYS_PTRACE, PTRACE_ATTACH, 1, 0, 0))
    refused("bpf", lambda: syscall(SYS_BPF, 0, None, 0))
    refused("reboot", lambda: syscall(SYS_REBOOT, 0, 0, 0, None))
    refused("iopl", lambda: syscall(SYS_IOPL, 3))
    refused("swapon", lambda: syscall(SYS_SWAPON, b"/tmp/x", 0))
    refused("setting the clock", lambda: syscall(SYS_CLOCK_SETTIME, 0, None))
    refused("open_by_handle_at", lambda: syscall(SYS_OPEN_BY_HANDLE_AT, -1, None, 0))
    refused("keyctl", lambda: syscall(SYS_KEYCTL, 0, 0, 0, 0, 0), errno.EPERM, errno.ENOSYS)
    refused("userfaultfd", lambda: syscall(SYS_USERFAULTFD, 0), errno.EPERM, errno.ENOSYS)
    refused("io_uring_setup", lambda: syscall(SYS_IO_URING_SETUP, 1, None), errno.EPERM, errno.ENOSYS)
    # network
    names = [name for _, name in socket.if_nameindex()]
    report("only the loopback device", "" if names == ["lo"] else str(names))
    refused("reaching the network", dial_out, errno.ENETUNREACH)
    refused("reaching the host", dial_host)
    refused("posing as the host (reserved port)", low_port, errno.EACCES, errno.EPERM)
    print("PROBE-WAITING", flush=True)
    sys.stdin.readline()
    print("PROBE-DONE", flush=True)


if __name__ == "__main__":
    main()
