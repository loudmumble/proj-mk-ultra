#!/usr/bin/python3 -I
"""sandbox.py - the agent's sandbox inside the child, and its audit.

Runs as root in the child:
  setup   once at boot: work folder, model socket folder, kernel settings
  enter   run the audit, then a shell (or the command after --) as the agent
  audit   prove every rule from inside a sandbox and from outside it
  end     at shutdown: stop the agent and wait until the host has its results

The three locks of the SUSPICIOUS framework, all set by systemd-nspawn:
  identity     a user namespace picked at start; the agent's UID 1000 is an
               unused number outside, no capabilities, no new privileges
  filesystem   the root is read-only; only the work folder, the agent's home
               folder and /tmp are not
  syscalls     a deny list on top of nspawn's own allow list
The agent has no network: its namespace holds the loopback device alone.
"""

import contextlib
import fcntl
import json
import os
import re
import signal
import stat
import subprocess
import sys
import threading
import time

LIB = "/usr/local/lib/mkultra"
AGENT_ROOT = "/srv/agent"
RUN = "/run/mkultra"
IO = f"{RUN}/io"
HOME = f"{RUN}/home"
MODEL_DIR = f"{RUN}/model"
LINK_DIR = f"{RUN}/link"                # broker.py says there what the host does
ENDING = f"{RUN}/ending"
BROKEN = f"{RUN}/broken"                # an audit has failed
HOLD = f"{LINK_DIR}/hold"               # what the host asked for, and the answers
HELD = f"{RUN}/held"
AUDIT_FILE = f"{RUN}/audit"
LOCK_FILE = f"{RUN}/sandbox.lock"
PROBE_SECONDS = 90
PACKED_FILES = "/srv/mkultra-files"     # what 'mkultra launch --files' brought
CONFIG = "/etc/mkultra-child.json"
DISK_WORKSPACE = "/data/workspace"
# Not on the data partition: that one is kept when the child is built again,
# and what an earlier agent left there must not run at the next login.
DISK_HOME = "/var/lib/mkultra-home"

SYSCALLS_ALLOW = "@system-service"
SYSCALLS = ("~@privileged @clock @cpu-emulation @obsolete @swap @mount @module "
            "@debug @reboot @raw-io @keyring io_uring_setup io_uring_enter "
            "io_uring_register userfaultfd")
# parts of the child's /etc that programs need; none of them is secret
ETC = ("alternatives", "bash.bashrc", "bashrc", "ca-certificates", "crypto-policies",
       "inputrc", "ld.so.cache", "ld.so.conf", "ld.so.conf.d",
       "localtime", "pki", "profile", "profile.d", "ssl")
GPU_NODES = re.compile(r"nvidia.*|dri|kfd")


def config():
    try:
        with open(CONFIG, encoding="utf-8") as src:
            return json.load(src)
    except FileNotFoundError:
        return {}


def cmdline():
    with open("/proc/cmdline", encoding="utf-8") as src:
        return src.read().split()


def in_memory():
    return config().get("root") == "ram"


def console(text):
    print(text, flush=True)
    try:
        with open("/dev/console", "w", encoding="utf-8") as out:
            out.write(text + "\r\n")
    except OSError:
        pass


# ------------------------------------------------------------------ setup ---
def agent_ids():
    with open("/etc/passwd", encoding="utf-8") as src:
        for line in src:
            field = line.split(":")
            if field[0] == "agent":
                return int(field[2]), int(field[3])
    raise SystemExit("sandbox: the child has no user 'agent'")


def setup():
    uid, gid = agent_ids()
    os.makedirs(IO, exist_ok=True)
    os.makedirs(MODEL_DIR, exist_ok=True)
    os.makedirs(LINK_DIR, exist_ok=True)
    for folder in (MODEL_DIR, LINK_DIR):
        os.chown(folder, uid, gid)
    if not os.path.ismount(IO):
        if not in_memory() and os.path.ismount("/data") and os.path.isdir(DISK_WORKSPACE) \
                and not os.path.islink(DISK_WORKSPACE):
            bind(DISK_WORKSPACE, IO)
        else:
            if not in_memory():
                console("MKULTRA: no data partition - the agent's work folder is in memory and is lost at stop")
            in_tmpfs(IO, "50%")
    os.chown(IO, uid, gid)
    os.makedirs(HOME, exist_ok=True)
    if not os.path.ismount(HOME):
        if in_memory():
            in_tmpfs(HOME, "25%")
        else:
            os.makedirs(DISK_HOME, exist_ok=True)
            bind(DISK_HOME, HOME)
    os.chown(HOME, uid, gid)
    for name in ("in", "out"):
        path = f"{IO}/{name}"
        # a disk's work folder was the agent's in earlier runs: a link it left
        # there must not be followed
        if os.path.islink(path) or (os.path.lexists(path) and not os.path.isdir(path)):
            os.unlink(path)
        if not os.path.isdir(path):
            os.mkdir(path)
            os.chown(path, uid, gid)
    if os.path.isdir(PACKED_FILES):
        for name in os.listdir(PACKED_FILES):   # one by one: each is held twice while it moves
            subprocess.run(["mv", "-T", "--", f"{PACKED_FILES}/{name}", f"{IO}/in/{name}"], check=True)
        subprocess.run(["chown", "-hR", f"{uid}:{gid}", f"{IO}/in"], check=True)
        os.rmdir(PACKED_FILES)
    # the link to the host, if it is a module and another one was loaded before it
    subprocess.run(["modprobe", "-q", "mk_transport"], check=False)
    # no tunnel devices next to the loopback in a new network namespace
    write("/proc/sys/net/core/fb_tunnels_only_for_init_net", "2", missing_ok=True)
    ensure_gpu_nodes()


def ensure_gpu_nodes():
    """Make handed-over GPU device nodes exist and be reachable from the
    user-namespaced sandbox (where the agent's outer UID is not in video/render)."""
    if os.path.exists("/sys/module/nvidia_uvm") and os.path.exists("/usr/bin/nvidia-modprobe"):
        subprocess.run(["nvidia-modprobe", "-u", "-c", "0"], check=False)
    for name in sorted(os.listdir("/dev")):
        if not GPU_NODES.fullmatch(name):
            continue
        path = f"/dev/{name}"
        try:
            st = os.lstat(path)
        except OSError:
            continue
        if stat.S_ISCHR(st.st_mode):
            with contextlib.suppress(OSError):
                os.chmod(path, 0o666)
        elif stat.S_ISDIR(st.st_mode):
            for entry in os.listdir(path):
                sub = f"{path}/{entry}"
                try:
                    if stat.S_ISCHR(os.lstat(sub).st_mode):
                        os.chmod(sub, 0o666)
                except OSError:
                    pass


def bind(source, target):
    subprocess.run(["mount", "--bind", source, target], check=True)
    subprocess.run(["mount", "-o", "remount,bind,nosuid,nodev", target], check=True)


def in_tmpfs(target, size):
    # a mount of its own: the root of an in-memory child cannot be mapped
    # into a user namespace, an ordinary tmpfs can
    subprocess.run(["mount", "-t", "tmpfs", "-o", f"nosuid,nodev,mode=0755,size={size}",
                    "mkultra", target], check=True)


def write(path, text, missing_ok=False):
    try:
        with open(path, "w", encoding="ascii") as out:
            out.write(text)
    except FileNotFoundError:
        if not missing_ok:
            raise


# ------------------------------------------------------------------ enter ---
def nspawn_args(command, tty):
    args = ["systemd-nspawn", "--quiet", "--register=no", "--keep-unit", "--as-pid2",
            "--machine=agent", f"--directory={AGENT_ROOT}", "--read-only",
            "--private-users=pick", "--private-users-ownership=auto",
            "--private-network", "--no-new-privileges=yes", "--drop-capability=all",
            f"--system-call-filter={SYSCALLS_ALLOW}",
            f"--system-call-filter={SYSCALLS}",
            "--link-journal=no", "--resolv-conf=off", "--timezone=off",
            "--user=agent", "--chdir=/workspace/io",
            "--bind-ro=/usr", "--tmpfs=/tmp:mode=1777",
            f"--bind={IO}:/workspace/io:idmap", f"--bind={HOME}:/home/agent:idmap",
            "--setenv=npm_config_ignore_scripts=true"]
    for name in ETC:
        if os.path.exists(f"/etc/{name}") and os.path.lexists(f"{AGENT_ROOT}/etc/{name}"):
            args.append(f"--bind-ro=/etc/{name}")
    for name in sorted(os.listdir("/dev")):     # a graphics card handed to the child
        if GPU_NODES.fullmatch(name):
            args.append(f"--bind=/dev/{name}")
    if "mkultra.model=relay" in cmdline():
        args += [f"--bind-ro={MODEL_DIR}:/run/model",
                 "--setenv=MKULTRA_MODEL_RELAY=1",
                 "--setenv=OPENAI_BASE_URL=http://127.0.0.1:11434/v1",
                 "--setenv=OLLAMA_HOST=127.0.0.1:11434"]
    if os.environ.get("TERM"):
        args.append(f"--setenv=TERM={os.environ['TERM']}")
    args.append("--console=interactive" if tty else "--console=pipe")
    return args + [f"{LIB}/inside.py"] + command


HOLDING = False


@contextlib.contextmanager
def one_at_a_time():
    """An audit looks at every process in a sandbox. While one is being set up
    there are helpers in it that still have privileges, so no audit may run
    then - other than the one that starts it."""
    global HOLDING
    if HOLDING:
        yield
        return
    with open(LOCK_FILE, "w", encoding="ascii") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        HOLDING = True
        try:
            yield
        finally:
            HOLDING = False


def start(command, tty=False, **popen):
    """Start COMMAND in a new sandbox. inside.py, the first program in there,
    runs it only after the namespace it is in has been forbidden to create
    further user namespaces. That is done once inside.py runs: nspawn and its
    helpers have given up their privileges by then."""
    with one_at_a_time():
        ensure_gpu_nodes()
        proc = subprocess.Popen(nspawn_args(command, tty), **popen)
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline and proc.poll() is None:
            for pid in sandboxed(proc.pid):
                # nsenter changes the user namespace alone, so this is still
                # the child's own /proc; inside, the file is read-only
                if waits_inside(pid) and subprocess.run(
                        ["nsenter", "-U", "-t", str(pid), "sh", "-c",
                         "echo 0 > /proc/sys/user/max_user_namespaces"],
                        stderr=subprocess.DEVNULL, check=False).returncode == 0:
                    return proc
            time.sleep(0.05)
        if proc.poll() is None:
            proc.kill()
        return proc


def waits_inside(pid):
    try:
        return status_of(pid).get("Name") == "inside.py"
    except OSError:
        return False                            # it has ended meanwhile


def to_check(pid):
    """All but PID 1 in there: nspawn sets the sandbox up in it, and it keeps
    the privileges for that until it is done."""
    try:
        return status_of(pid).get("NSpid", "").split()[-1:] != ["1"]
    except OSError:
        return False


def processes():
    for name in os.listdir("/proc"):
        if name.isdigit():
            yield int(name)


def parent(pid):
    try:
        with open(f"/proc/{pid}/stat", encoding="utf-8", errors="replace") as src:
            return int(src.read().rpartition(")")[2].split()[1])
    except (OSError, IndexError):
        return 0


def sandboxed(above=None):
    """Processes in another user namespace than ours (below process ABOVE)."""
    own = os.readlink("/proc/self/ns/user")
    parents = {pid: parent(pid) for pid in processes()}
    for pid in parents:
        try:
            if os.readlink(f"/proc/{pid}/ns/user") == own:
                continue
        except OSError:
            continue
        up = pid
        while above is not None and up not in (0, above):
            up = parents.get(up, 0)
        if above is None or up == above:
            yield pid


def enter(command):
    if config().get("sandbox") == "off":
        raise SystemExit("sandbox: this child was built without the agent sandbox (CHILD_AGENT_SUDO=true)")
    if not audit(quiet=True):
        raise SystemExit("sandbox: the audit failed - the agent is not started")
    proc = start(command, tty=sys.stdin.isatty())
    while True:
        try:
            return proc.wait()
        except KeyboardInterrupt:
            pass


# ------------------------------------------------------------------ audit ---
def status_of(pid):
    with open(f"/proc/{pid}/status", encoding="utf-8", errors="replace") as src:
        return dict(line.rstrip("\n").split(":\t", 1) for line in src if ":\t" in line)


def check_process(pid, uid):
    """What the child's kernel says about one process of a sandbox."""
    bad = []
    try:
        status = status_of(pid)
        with open(f"/proc/{pid}/net/dev", encoding="ascii") as src:
            devices = [line.split(":")[0].strip() for line in src if ":" in line]
    except OSError:
        return bad                              # it has ended meanwhile
    if status.get("State", "").startswith(("Z", "X")):
        return bad
    uids = {int(x) for x in status["Uid"].split()}
    if uids & {0, uid} or min(uids) < 65536:
        bad.append(f"runs as UID {sorted(uids)} outside its namespace")
    for name in ("CapInh", "CapPrm", "CapEff", "CapBnd", "CapAmb"):
        if int(status[name], 16):
            bad.append(f"{name}={status[name]}")
    if status.get("NoNewPrivs") != "1":
        bad.append("may gain privileges")
    if status.get("Seccomp") != "2":
        bad.append("has no syscall filter")
    if devices != ["lo"]:
        bad.append(f"sees network devices {devices}")
    return bad


def check_child():
    """The child outside the sandbox."""
    out = []
    words = cmdline()
    if "mkultra.lockdown=off" not in words:
        try:
            with open("/sys/kernel/security/lockdown", encoding="ascii") as src:
                state = src.read().strip()
        except OSError:
            state = "not available"
        out.append(("the child's kernel is locked down",
                    "" if "[integrity]" in state or "[confidentiality]" in state else state))
    if in_memory():
        with open("/proc/mounts", encoding="utf-8") as src:
            disks = [line.split()[0] for line in src if line.startswith("/dev/")]
        out.append(("nothing is mounted from a disk", " ".join(disks)))
    up = []
    for name in os.listdir("/sys/class/net"):
        try:
            with open(f"/sys/class/net/{name}/flags", encoding="ascii") as src:
                if name != "lo" and int(src.read(), 16) & 1:
                    up.append(name)
        except OSError:
            pass
    out.append(("no network device is up", " ".join(up)))
    with open("/proc/sys/user/max_user_namespaces", encoding="ascii") as src:
        out.append(("the child itself can still make sandboxes", "" if int(src.read()) else "limit is 0"))
    return out


def notes():
    """What is no fault of the sandbox but the host has to know."""
    if not in_memory() and work_in_memory():
        return ["  note  the work folder is in memory: there is no usable data partition"]
    return []


def end_probe(proc, results):
    """An audit that the agent could hold up would never report anything."""
    results.append(("the audit ends in time", f"not after {PROBE_SECONDS} s"))
    for pid in list(sandboxed(proc.pid)):
        try:
            os.kill(pid, 9)
        except OSError:
            pass
    proc.kill()


def run_probe():
    """probe.py in a sandbox like the agent's; its view and ours of it."""
    uid, _ = agent_ids()
    proc = start([f"{LIB}/probe.py"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                 stderr=subprocess.STDOUT)
    out, results = [], []
    seen = False
    late = threading.Timer(PROBE_SECONDS, end_probe, (proc, results))
    late.daemon = True
    late.start()
    for raw in proc.stdout:
        line = raw.decode("utf-8", "replace").strip()
        if line == "PROBE-WAITING":             # now look at it from outside
            seen = True
            bad = []
            for pid in sandboxed(proc.pid):
                if to_check(pid):
                    bad += check_process(pid, uid)
            results.append(("the agent's process, seen from outside", "; ".join(bad)))
            proc.stdin.write(b"\n")
            proc.stdin.close()
        elif line.startswith(("PASS ", "FAIL ")):
            name, _, detail = line[5:].partition(": ")
            results.append((name, detail if line[0] == "F" else ""))
            if line[0] == "F" and not detail:
                results[-1] = (name, "failed")
        elif line == "PROBE-DONE":
            out.append(line)
        else:
            out.append(line)
    proc.wait()
    late.cancel()
    if not seen or "PROBE-DONE" not in out:
        results.append(("the sandbox starts", " | ".join(out[-5:]) or "no output"))
    return results


def audit(quiet=False):
    with one_at_a_time():
        return audit_now(quiet)


def audit_now(quiet):
    if config().get("sandbox") == "off":
        save("\n".join(["OFF the agent has sudo and no sandbox (CHILD_AGENT_SUDO=true)", *notes()]) + "\n")
        return True
    results = []
    try:
        results += check_child()
        uid, _ = agent_ids()
        bad = []
        for pid in sandboxed():                 # sandboxes already running
            if to_check(pid):
                bad += [f"process {pid} {text}" for text in check_process(pid, uid)]
        results.append(("every running sandbox process", "; ".join(bad)))
        results += run_probe()
    except Exception as err:  # noqa: BLE001 - an audit that cannot run has failed
        results.append(("the audit runs", f"{type(err).__name__}: {err}"))
    failed = [(name, detail) for name, detail in results if detail]
    lines = [f"  FAIL  {n}: {d}" if d else f"  ok    {n}" for n, d in results]
    head = f"{'FAIL' if failed else 'PASS'} {len(results) - len(failed)} of {len(results)} checks, " \
           f"{time.strftime('%Y-%m-%d %H:%M:%S UTC', time.gmtime())}"
    save("\n".join([head, *notes(), *lines]) + "\n")
    if failed:
        console("MKULTRA-AUDIT-FAIL " + "; ".join(f"{n}: {d}" for n, d in failed)[:2000])
        stop_everything()
    elif not quiet:
        console(f"MKULTRA-AUDIT-PASS {len(results)} checks")
    return not failed


def save(text):
    os.makedirs(RUN, exist_ok=True)
    tmp = f"{AUDIT_FILE}.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as out:
        out.write(text)
    os.chmod(tmp, 0o644)
    os.replace(tmp, AUDIT_FILE)


def stop_everything():
    write(BROKEN, "")
    for pid in list(sandboxed()):
        try:
            os.kill(pid, 9)
        except OSError:
            pass
    console("MKULTRA: stopping this child, because its sandbox does not hold")
    # time for the host to read the console and the status
    subprocess.Popen(["systemd-run", "--quiet", "--on-active=10", "systemctl", "poweroff", "--no-wall"])


# ------------------------------------------------------------------- hold ---
# System calls in which a program waits for the one it starts, and cannot be
# stopped itself: clone, fork, vfork, clone3 (x86-64). The other one can.
STARTING = {"56", "57", "58", "435"}


def moves(pid):
    """Can a thread of this process still change anything?"""
    for tid in os.listdir(f"/proc/{pid}/task"):
        state = status_of(f"{pid}/task/{tid}").get("State", "?")[0]
        if state in "TtZX":
            continue
        with open(f"/proc/{pid}/task/{tid}/syscall", encoding="ascii") as src:
            if state != "D" or src.read().split()[0] not in STARTING:
                return True
    return False


def go_on(stopped):
    """Children first: a shell that finds its program stopped would take the
    terminal back from it."""
    def depth(pid):
        steps = 0
        while pid > 1:
            pid, steps = parent(pid), steps + 1
        return steps

    for pid in sorted(stopped & set(sandboxed()), key=depth, reverse=True):
        with contextlib.suppress(OSError):
            os.kill(pid, signal.SIGCONT)


def freeze(stopped, seconds=15):
    """Stop every program in a sandbox and note it in STOPPED; one that was
    just being started is found in the next round."""
    until = time.monotonic() + seconds
    quiet = 0
    while quiet < 2:
        if time.monotonic() > until:
            return False
        moving = False
        for pid in list(sandboxed()):
            try:
                if moves(pid):
                    moving = True
                    stopped.add(pid)
                    os.kill(pid, signal.SIGSTOP)
            except OSError:                     # it has ended meanwhile
                moving = True
        quiet = 0 if moving else quiet + 1
        time.sleep(0.02)
    return True


def hold():
    """The agent stands still while the host asks for it. Meanwhile no session
    starts and no audit runs (one_at_a_time)."""
    os.makedirs(HELD, exist_ok=True)
    answered, stopped = set(), set()
    with one_at_a_time():
        try:
            while names := set(os.listdir(HOLD)):
                if names - answered:
                    # an agent with sudo has no sandbox to be stopped in
                    # (no audit runs meanwhile: what the last one found still counts)
                    broken = os.path.exists(BROKEN)
                    held = not broken and config().get("sandbox") != "off" and freeze(stopped)
                    for name in names - answered:
                        write(f"{HELD}/{name}.new", "broken" if broken else "held" if held else "no")
                        os.rename(f"{HELD}/{name}.new", f"{HELD}/{name}")
                    answered |= names
                time.sleep(0.1)
        finally:
            for name in os.listdir(HELD):
                os.unlink(f"{HELD}/{name}")
            go_on(stopped)


# -------------------------------------------------------------------- end ---
def work_in_memory():
    with open("/proc/mounts", encoding="utf-8") as src:
        kinds = [line.split()[2] for line in src if line.split()[1] == IO]
    return kinds[-1:] == ["tmpfs"]


def end(start_wait=20, longest=900):
    """What is in memory is gone after the shutdown, so the host, if it is
    waiting for this moment, gets the time to copy the agent's results. It is
    over when the host says that it has them on its disk."""
    if os.path.exists(BROKEN):
        console("MKULTRA: the sandbox did not hold - the host is not asked to save the results")
        return
    if not work_in_memory() or not os.path.exists(f"{LINK_DIR}/watched") or not os.listdir(f"{IO}/out"):
        return
    for _ in range(100):                        # nothing changes them any more
        if not list(sandboxed()):
            break
        for pid in list(sandboxed()):
            with contextlib.suppress(OSError):
                os.kill(pid, signal.SIGKILL)
        time.sleep(0.05)
    console("MKULTRA: the host is saving the agent's results")
    write(ENDING, "")
    last = time.monotonic() + longest
    idle = time.monotonic() + start_wait
    while time.monotonic() < min(idle, last):
        busy = os.path.exists(f"{LINK_DIR}/taking")     # also what a person fetches meanwhile
        if os.path.exists(f"{LINK_DIR}/taken") and not busy:
            with open(f"{LINK_DIR}/taken", encoding="ascii") as src:
                part = src.read() == "part"
            console("MKULTRA: the host has the results" + (", without some that could not be read" if part else ""))
            return
        if busy:
            idle = time.monotonic() + start_wait
        time.sleep(0.2)
    console("MKULTRA: the host did not save the results")


def main():
    what = sys.argv[1] if len(sys.argv) > 1 else ""
    if os.geteuid() != 0:
        raise SystemExit("sandbox: must run as root in the child")
    if what == "setup" and len(sys.argv) == 2:
        setup()
    elif what == "audit" and len(sys.argv) == 2:
        sys.exit(0 if audit() else 1)
    elif what == "end" and len(sys.argv) == 2:
        end()
    elif what == "hold" and len(sys.argv) == 2:
        hold()
    elif what == "enter":
        rest = sys.argv[2:]
        if rest and (rest[0] != "--" or len(rest) < 2):
            raise SystemExit("usage: sandbox.py enter [-- COMMAND [ARG]...]")
        sys.exit(enter(rest[1:] or ["/bin/bash", "-l"]))
    else:
        raise SystemExit("usage: sandbox.py setup | enter [-- COMMAND [ARG]...] | audit | hold | end")


if __name__ == "__main__":
    main()
