#!/usr/bin/env python3
"""Unit tests of the Python programs: console filter, files in and out, model
relay, child broker. No child, no root and no network needed: the vsock link
is replaced by socket pairs."""

import contextlib
import errno
import gzip
import http.server
import importlib.util
import io
import json
import os
import socket
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import unittest
import unittest.mock

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.dont_write_bytecode = True


def load(path):
    spec = importlib.util.spec_from_file_location(os.path.basename(path)[:-3].replace("-", "_"), os.path.join(ROOT, path))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


console = load("lib/console-filter.py")
link = load("lib/child-link.py")
relay = load("lib/model-relay.py")
broker = load("child/broker.py")
sandbox = load("child/sandbox.py")
mkvsock = sys.modules["mkvsock"]


class ConsoleFilter(unittest.TestCase):
    def check(self, data, want, utf8=True):
        self.assertEqual(console.Filter(utf8).feed(data), want)
        split = console.Filter(utf8)            # the same, one byte at a time
        self.assertEqual(b"".join(split.feed(bytes([b])) for b in data), want)

    def test_text_and_colours_pass(self):
        for data in (b"login: \r\n", b"\x1b[1;31mred\x1b[0m", b"\x1b[2J\x1b[H", b"\x1b[?1049h", "\u00e4\u4e2d".encode()):
            self.check(data, data)

    def test_clipboard_title_and_links_are_dropped(self):
        self.check(b"a\x1b]52;c;QUJD\x07b", b"ab")
        self.check(b"a\x1b]0;title\x1b\\b", b"ab")
        self.check(b"a\x1b]8;;http://x/\x07b", b"ab")
        self.check(b"a\x1bP+q544e\x1b\\b", b"ab")

    def test_requests_the_terminal_would_answer_are_dropped(self):
        for data in (b"\x1b[6n", b"\x1b[c", b"\x1b[>c", b"\x1b[21t", b"\x1b[?6n", b"\x1bZ", b"\x05", b"\x1b[>q", b"\x1b[?2004$p"):
            self.check(b"a" + data + b"b", b"ab")

    def test_reset_mouse_printing_and_c1_are_dropped(self):
        for data in (b"\x1bc", b"\x1b[?1000h", b"\x1b[5i", b"\x1b[3J", b"\xc2\x9b6n", b"\xc2\x9d0;x"):
            self.assertNotIn(b"\x1b", console.Filter().feed(b"a" + data))

    def test_direction_overrides_are_dropped(self):
        self.check("a\u202eb".encode(), b"ab")

    def test_unterminated_string_does_not_silence_the_console(self):
        self.assertIn(b"alive", console.Filter().feed(b"\x1b]0;" + b"x" * 70000 + b"alive"))

    def test_not_utf8_terminal(self):
        self.check("a\u009bb\u00e4".encode(), b"ab?", utf8=False)

    def test_restore(self):
        flt = console.Filter()
        flt.feed(b"\x1b[?1049h\x1b[?25l")
        self.assertIn(b"\x1b[?1049l", flt.restore())
        self.assertIn(b"\x1b[?25h", flt.restore())

    def test_run_copies_filtered_output_and_exit_code(self):
        done = subprocess.run([sys.executable, os.path.join(ROOT, "lib/console-filter.py"), "--charset", "C.UTF-8", "--",
                               "sh", "-c", "printf 'x\\033]0;t\\ay'; exit 3"],
                              stdin=subprocess.DEVNULL, capture_output=True, check=False, timeout=30)
        self.assertEqual(done.returncode, 3)
        self.assertTrue(done.stdout.startswith(b"xy"))

    @unittest.skipUnless(os.geteuid() == 0, "needs root")
    def test_root_is_given_up(self):
        code = "import importlib.util as u,os;s=u.spec_from_file_location('f',%r);m=u.module_from_spec(s);s.loader.exec_module(m);" \
               "m.drop_root();print(os.getresuid(),os.getresgid(),os.getgroups())" % os.path.join(ROOT, "lib/console-filter.py")
        for env, want in (({"SUDO_UID": "1234", "SUDO_GID": "1235"}, "(1234, 1234, 1234) (1235, 1235, 1235) []"),
                          ({}, "(65534, 65534, 65534) (65534, 65534, 65534) []"),
                          ({"SUDO_UID": "0", "SUDO_GID": "0"}, "(65534, 65534, 65534) (65534, 65534, 65534) []")):
            got = subprocess.run([sys.executable, "-c", code], env=env, capture_output=True, text=True, check=True).stdout
            self.assertEqual(got.strip(), want)


    @unittest.skipUnless(os.geteuid() == 0, "needs root")
    def test_results_are_written_as_their_owner(self):
        code = "import importlib.util as u,os,sys;sys.path.insert(0,%r);s=u.spec_from_file_location('l',%r);m=u.module_from_spec(s);" \
               "s.loader.exec_module(m);sys.argv=['l','save'];m.drop_root();print(os.getresuid(),os.getresgid())" \
               % (os.path.join(ROOT, "child"), os.path.join(ROOT, "lib/child-link.py"))
        for env, want in (({"SUDO_UID": "1234", "SUDO_GID": "0"}, "(1234, 1234, 1234) (0, 0, 0)"),
                          ({"SUDO_UID": "", "SUDO_GID": ""}, "(65534, 65534, 65534) (65534, 65534, 65534)"),
                          ({"SUDO_UID": "1234", "SUDO_GID": ""}, ""), ({"SUDO_UID": "-5", "SUDO_GID": "5"}, "")):
            done = subprocess.run([sys.executable, "-c", code], env=env, capture_output=True, text=True, check=False)
            self.assertEqual(done.stdout.strip(), want, done.stderr)


class FilesIn(unittest.TestCase):
    def test_pack(self):
        with tempfile.TemporaryDirectory() as tmp:
            os.makedirs(f"{tmp}/a/sub")
            with open(f"{tmp}/a/file", "w", encoding="ascii") as out:
                out.write("hello")
            os.chmod(f"{tmp}/a/file", 0o4755)
            os.symlink("/etc/shadow", f"{tmp}/a/sub/link")
            os.mkfifo(f"{tmp}/a/pipe")
            image = io.BytesIO()
            self.assertEqual(link.pack(f"{tmp}/a", image), (4, 5))
            data = gzip.decompress(image.getvalue())
            self.assertIn(b"srv/mkultra-files/file\0", data)
            self.assertIn(b"/etc/shadow", data)             # the link itself ...
            self.assertNotIn(b"root:", data)                # ... not what it points to
            self.assertTrue(data.rstrip(b"\0").endswith(b"TRAILER!!!"))
            at = data.index(b"srv/mkultra-files/file\0") - 110
            self.assertEqual(int(data[at + 14:at + 22], 16), 0o100755)   # no setuid bit


def archive(*members):
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w") as tar:
        for name, kind, extra in members:
            info = tarfile.TarInfo(name)
            info.type = kind
            data = b""
            if kind == tarfile.REGTYPE:
                data = extra
                info.size = len(data)
                info.mode = 0o6755
            elif extra:
                info.linkname = extra
            tar.addfile(info, io.BytesIO(data))
    return out.getvalue()


class ResultsOut(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dest = f"{self.tmp.name}/dest"
        os.mkdir(self.dest)
        self.err = sys.stderr
        sys.stderr = io.StringIO()
        self.addCleanup(setattr, sys, "stderr", self.err)

    def unpack(self, *members, limit=1 << 20):
        with tarfile.open(fileobj=io.BytesIO(archive(*members)), mode="r|") as tar:
            return link.unpack(tar, self.dest, limit)

    def test_plain_files(self):
        self.assertEqual(self.unpack(("d", tarfile.DIRTYPE, ""), ("d/f", tarfile.REGTYPE, b"abc"), ("d/l", tarfile.SYMTYPE, "f")), (1, 3, 0))
        self.assertEqual(os.stat(f"{self.dest}/d/f").st_mode & 0o7777, 0o755)
        self.assertEqual(os.readlink(f"{self.dest}/d/l"), "f")

    def test_names_that_lead_outside(self):
        for name in ("../x", "/etc/x", "a/../../x"):
            with self.assertRaises(link.Refused):
                self.unpack((name, tarfile.REGTYPE, b"x"))
        self.assertEqual(sorted(os.listdir(self.tmp.name)), ["dest"])

    def test_links_that_lead_outside(self):
        for target in ("/etc/passwd", "../x", "a/../../x", "d/.."):
            self.assertEqual(self.unpack((f"l{target.replace('/', '_')}", tarfile.SYMTYPE, target))[2], 1, target)
        self.assertEqual(os.listdir(self.dest), [])

    def test_writing_through_a_link(self):
        outside = f"{self.tmp.name}/outside"
        os.mkdir(outside)
        with self.assertRaises(OSError):
            self.unpack(("l", tarfile.SYMTYPE, outside), ("l/x", tarfile.REGTYPE, b"x"), ("l", tarfile.REGTYPE, b"x"))
        self.assertEqual(os.listdir(outside), [])

    def test_same_name_twice(self):
        with self.assertRaises(OSError):
            self.unpack(("f", tarfile.REGTYPE, b"1"), ("f", tarfile.REGTYPE, b"2"))

    def test_devices_and_pipes_are_left_out(self):
        self.assertEqual(self.unpack(("c", tarfile.CHRTYPE, ""), ("p", tarfile.FIFOTYPE, ""), ("h", tarfile.LNKTYPE, "x"))[2], 3)
        self.assertEqual(os.listdir(self.dest), [])

    def test_limit(self):
        with self.assertRaises(link.Refused):
            self.unpack(("f", tarfile.REGTYPE, b"x" * 2000), limit=1000)

    def both_ends(self, limit=1 << 20):
        here, there = socket.socketpair()
        with tempfile.TemporaryDirectory() as out:
            broker.OUT_DIR = out
            with open(f"{out}/big", "wb") as dst:
                dst.write(os.urandom(300000))
            os.symlink("big", f"{out}/link")
            os.mkfifo(f"{out}/pipe")
            thread = threading.Thread(target=broker.guarded, args=(broker.results, there))
            thread.start()
            drain = mkvsock.Drain(here, 2 * mkvsock.WINDOW)
            try:
                stream = link.Blocks(drain, here, limit)
                with tarfile.open(fileobj=stream, mode="r|") as tar:
                    done = link.unpack(tar, self.dest, limit)
                self.missed = stream.missed()
                with open(f"{out}/big", "rb") as a, open(f"{self.dest}/big", "rb") as b:
                    self.assertEqual(a.read(), b.read())
                return done
            finally:
                drain.close()
                thread.join(20)

    def test_broker_to_host(self):
        self.assertEqual(self.both_ends(), (1, 300000, 0))
        self.assertEqual(self.missed, [])

    def collect(self, change):
        """What the broker archives while CHANGE(entry) runs before each entry."""
        missed, data, real = [], io.BytesIO(), broker.add

        def add(tar, folder, entry, *rest):
            change(entry)
            real(tar, folder, entry, *rest)

        broker.add = add
        self.addCleanup(setattr, broker, "add", real)
        with tarfile.open(fileobj=data, mode="w|", format=tarfile.PAX_FORMAT) as tar:
            top = os.open(self.dest, os.O_RDONLY)
            read = {}
            broker.add_folder(tar, top, "", 0, missed, read)
            broker.compare(read, broker.stamps(top, "", 0, {}), missed)
            os.close(top)
        broker.add = real
        data.seek(0)
        with tarfile.open(fileobj=data) as tar:
            return {m.name: tar.extractfile(m).read() if m.isreg() else None for m in tar}, missed

    def test_folder_swapped_for_a_link(self):
        secret = f"{self.tmp.name}/secret"
        os.makedirs(f"{self.dest}/d")
        os.mkdir(secret)
        for folder in (secret, f"{self.dest}/d"):
            with open(f"{folder}/f", "w", encoding="ascii") as out:
                out.write(os.path.basename(folder))

        def swap(entry):
            if entry == "f":                    # the broker is in 'd' already
                os.rename(f"{self.dest}/d", f"{self.dest}/e")
                os.symlink(secret, f"{self.dest}/d")

        self.assertEqual(self.collect(swap)[0]["d/f"], b"d")

    def test_missing_and_changed_results_are_reported(self):
        for name in ("a", "b", "c"):
            with open(f"{self.dest}/{name}", "wb") as out:
                out.write(b"x" * 10)
        got, missed = self.collect(lambda entry: os.unlink(f"{self.dest}/b") if entry == "b" else None)
        self.assertEqual(sorted(got), ["a", "c"])
        self.assertEqual(len(missed), 1)
        self.assertTrue(missed[0].startswith("b: "))

        def late(entry):
            if entry == "c":
                with open(f"{self.dest}/late", "wb"):
                    pass

        got, missed = self.collect(late)
        self.assertNotIn("late", got)
        self.assertEqual(missed, ["late: was added while the results were read"])
        os.unlink(f"{self.dest}/late")

        def behind(entry):                      # "a" is in the archive already
            if entry == "c":
                seen = os.stat(f"{self.dest}/a")
                with open(f"{self.dest}/a", "r+b") as out:
                    out.write(b"y" * 10)
                os.utime(f"{self.dest}/a", ns=(seen.st_atime_ns, seen.st_mtime_ns))

        got, missed = self.collect(behind)
        self.assertEqual((got["a"], missed), (b"x" * 10, ["a: changed while the results were read"]))
        self.assertEqual(self.collect(lambda entry: None)[1], [])
        real = broker.Exactly.read

        def read(this, count):                  # the agent cuts the file now
            os.truncate(f"{self.dest}/a", 4)
            return real(this, count)

        broker.Exactly.read = read
        self.addCleanup(setattr, broker.Exactly, "read", real)
        got, missed = self.collect(lambda entry: None)
        self.assertEqual((len(got["a"]), missed), (10, ["a: changed while it was read"]))

    def test_very_deep_folders_do_not_end_the_archive(self):
        path = self.dest
        for _ in range(broker.MAX_DEPTH + 5):
            path += "/d"
            os.mkdir(path)
        with open(f"{self.dest}/z", "wb") as out:
            out.write(b"z")
        got, missed = self.collect(lambda entry: None)
        self.assertEqual((got["z"], len(missed)), (b"z", 1))

    def test_a_broken_connection_is_no_clean_end(self):
        class Broken:
            def settimeout(self, _):
                pass

            def recv(self, _):
                raise ConnectionResetError(104, "reset")

        with self.assertRaises(ConnectionResetError):
            mkvsock.Drain(Broken(), 100).read(10, 5)

    @unittest.mock.patch.dict(os.environ, {"SUDO_UID": "1234", "SUDO_GID": "1234"})
    def test_the_child_waits_until_the_host_has_the_results(self):
        run = f"{self.tmp.name}/run"
        os.makedirs(f"{run}/io/out")
        os.mkdir(f"{run}/link")
        with open(f"{run}/io/out/r", "wb") as out:
            out.write(b"result")
        for module, names in ((broker, {"OUT_DIR": f"{run}/io/out", "ENDING": f"{run}/ending", "WATCHED": f"{run}/link/watched",
                                        "TAKING": f"{run}/link/taking", "TAKEN": f"{run}/link/taken", "LINK_DIR": f"{run}/link",
                                        "HOLD": f"{run}/link/hold", "HELD": f"{run}/held"}),
                              (sandbox, {"IO": f"{run}/io", "ENDING": f"{run}/ending", "BROKEN": f"{run}/broken", "LINK_DIR": f"{run}/link",
                                         "HOLD": f"{run}/link/hold", "HELD": f"{run}/held", "LOCK_FILE": f"{run}/lock",
                                         "work_in_memory": lambda: True, "sandboxed": lambda: [], "console": lambda text: said.append(text)})):
            for name, value in names.items():
                self.addCleanup(setattr, module, name, getattr(module, name))
                setattr(module, name, value)
        said = []
        sandbox.end()                           # no host is waiting: no delay, no word
        self.assertEqual(said, [])
        with open(f"{run}/link/watched", "wb"), open(f"{run}/broken", "wb"):
            pass
        sandbox.end()                           # a sandbox that did not hold
        self.assertEqual(said.pop(), "MKULTRA: the sandbox did not hold - the host is not asked to save the results")
        self.assertFalse(os.path.exists(f"{run}/ending"))
        os.unlink(f"{run}/link/watched")
        os.unlink(f"{run}/broken")
        self.addCleanup(setattr, mkvsock, "dial", mkvsock.dial)

        def dial(_, port):
            here, there = socket.socketpair()
            handler = {mkvsock.PORT_ENDING: broker.ending, mkvsock.PORT_RESULTS: broker.results,
                       mkvsock.PORT_HOLD: broker.hold}[port]
            threading.Thread(target=broker.guarded, args=(handler, there), daemon=True).start()
            return here

        mkvsock.dial = dial
        self.addCleanup(setattr, link, "drop_root", link.drop_root)
        self.addCleanup(setattr, link.resource, "setrlimit", link.resource.setrlimit)
        link.drop_root = lambda: None
        link.resource.setrlimit = lambda *_: None
        kept = f"{self.tmp.name}/home/kept"

        failed = []

        def host():
            try:
                link.watch(1)
                link.save(1, kept, 5)
            except BaseException as err:  # noqa: BLE001 - told to the test below
                failed.append(err)

        waiting = threading.Thread(target=host, daemon=True)
        waiting.start()
        while not os.path.exists(f"{run}/link/watched"):
            time.sleep(0.05)
        sandbox.end()
        waiting.join(20)
        self.assertFalse(waiting.is_alive())
        self.assertEqual(failed, [])
        self.assertEqual(said[-1], "MKULTRA: the host has the results")
        folder, = os.listdir(kept)
        with open(f"{kept}/{folder}/r", "rb") as src:
            self.assertEqual(src.read(), b"result")
        os.unlink(f"{run}/io/out/r")
        with self.assertRaises(link.Nothing):   # and no empty folder is left
            link.save(1, kept, 5)
        self.assertEqual(os.listdir(kept), [folder])
        with open(f"{run}/io/out/r", "wb"):     # the host has gone away
            pass
        with open(f"{run}/link/watched", "wb"):
            pass
        os.unlink(f"{run}/link/taken")
        fetched = threading.Thread(target=link.fetch, args=(1, f"{self.tmp.name}/fetched", 5), daemon=True)
        fetched.start()                         # what a person fetches meanwhile is not the host's own copy
        sandbox.end(start_wait=1)
        fetched.join(10)
        self.assertEqual(os.listdir(f"{self.tmp.name}/fetched"), ["r"])
        self.assertEqual(said[-1], "MKULTRA: the host did not save the results")

        def cannot(*_):
            raise OSError(28, "disk full")

        self.addCleanup(setattr, link, "unpack", link.unpack)
        run_file = f"{self.tmp.name}/run-agent"
        with open(run_file, "w", encoding="ascii") as out:
            out.write("second\n")
        before = os.listdir(kept)
        with unittest.mock.patch.dict(os.environ, {"MK_SAVE_RUN": f"{run_file} first"}):
            with self.assertRaises(link.Refused):   # a child started since
                link.save(1, kept, 5)
        self.assertEqual(os.listdir(kept), before)
        with unittest.mock.patch.dict(os.environ, {"MK_SAVE_RUN": f"{run_file} second"}):
            link.save(1, kept, 5)
        # the host has its copy, but a person still fetches
        with open(f"{run}/link/taking", "wb"):
            pass
        done = []
        ending = threading.Thread(target=lambda: done.append(sandbox.end(start_wait=5)), daemon=True)
        ending.start()
        time.sleep(0.6)
        self.assertEqual(done, [])
        os.unlink(f"{run}/link/taking")
        ending.join(5)
        self.assertEqual((done, said[-1]), ([None], "MKULTRA: the host has the results"))
        os.unlink(f"{run}/link/taken")
        # one of two copies ends: the other one still holds up the shutdown
        ends = [socket.socketpair() for _ in range(2)]
        for _, there in ends:
            threading.Thread(target=broker.guarded, args=(broker.results, there), daemon=True).start()
        while len(broker.TAKERS) < 2:
            time.sleep(0.02)
        for left, (here, _) in ((1, ends[0]), (0, ends[1])):
            here.close()
            while len(broker.TAKERS) > left:
                time.sleep(0.02)
            with broker.TAKERS_LOCK:
                self.assertEqual(os.path.exists(f"{run}/link/taking"), left == 1)
        good, link.unpack = link.unpack, cannot
        with self.assertRaises(OSError):        # nor one that could not be stored
            link.save(1, kept, 5)
        self.assertFalse(os.path.exists(f"{run}/link/taken"))
        link.unpack = good
        self.addCleanup(setattr, broker, "add_folder", broker.add_folder)
        broker.add_folder = lambda tar, top, prefix, depth, missed, read: missed.append("r")
        with self.assertRaises(link.Incomplete):
            link.save(1, kept, 5)
        sandbox.end(start_wait=1)
        self.assertEqual(said[-1], "MKULTRA: the host has the results, without some that could not be read")

    def test_the_agent_is_paused_for_the_last_copy(self):
        run = f"{self.tmp.name}/run"
        for folder in ("io/out", "link/hold"):
            os.makedirs(f"{run}/{folder}")
        # an agent that writes all the time, with a program it started
        agent = subprocess.Popen([sys.executable, "-c", "import os,sys,time\nos.fork()\nn=0\nwhile True:\n n+=1\n "
                                  "open(sys.argv[1]+str(os.getpid()),'w').write(str(n))\n time.sleep(0.001)", f"{run}/io/out/r"],
                                 start_new_session=True)
        self.addCleanup(agent.wait)
        self.addCleanup(os.killpg, agent.pid, 9)

        def group():
            return [pid for pid in sandbox.processes() if self.group_of(pid) == agent.pid]

        for module, names in ((broker, {"OUT_DIR": f"{run}/io/out", "ENDING": f"{run}/ending", "TAKING": f"{run}/link/taking",
                                        "TAKEN": f"{run}/link/taken", "LINK_DIR": f"{run}/link", "HOLD": f"{run}/link/hold",
                                        "HELD": f"{run}/held", "HOLD_KEPT": 2, "HOLD_WAIT": 5}),
                              (sandbox, {"HOLD": f"{run}/link/hold", "HELD": f"{run}/held", "LOCK_FILE": f"{run}/lock", "BROKEN": f"{run}/broken",
                                         "sandboxed": group, "config": lambda: {}}),
                              (link, {"drop_root": lambda: None}), (link.resource, {"setrlimit": lambda *_: None})):
            for name, value in names.items():
                self.addCleanup(setattr, module, name, getattr(module, name))
                setattr(module, name, value)
        self.addCleanup(setattr, mkvsock, "dial", mkvsock.dial)

        def dial(_, port):
            here, there = socket.socketpair()
            handler = {mkvsock.PORT_RESULTS: broker.results, mkvsock.PORT_HOLD: broker.hold}[port]
            threading.Thread(target=broker.guarded, args=(handler, there), daemon=True).start()
            return here

        mkvsock.dial = dial

        def contents():
            return {name: open(f"{run}/io/out/{name}", encoding="ascii").read() for name in os.listdir(f"{run}/io/out")}

        while len(os.listdir(f"{run}/io/out")) < 2:
            time.sleep(0.05)

        def unit():                             # mkultra-hold.path
            while not os.listdir(f"{run}/link/hold"):
                time.sleep(0.02)
            sandbox.hold()

        holder = threading.Thread(target=unit, daemon=True)
        holder.start()
        with unittest.mock.patch.dict(os.environ, {"SUDO_UID": "1234", "SUDO_GID": "1234"}):
            link.save(1, f"{self.tmp.name}/kept", 5, last=True)
            time.sleep(0.3)
            folder, = os.listdir(f"{self.tmp.name}/kept")
            copy = {name: open(f"{self.tmp.name}/kept/{folder}/{name}", encoding="ascii").read() for name in contents()}
            self.assertEqual(copy, contents())  # still what was copied
            holder.join(10)                     # the child was not ended: the agent goes on
            self.assertFalse(holder.is_alive())
            time.sleep(0.3)
            self.assertNotEqual(copy, contents())
            broker.HOLD_WAIT = 0.3              # nothing answers
            with self.assertRaises((link.Moving, link.Incomplete)):
                link.save(1, f"{self.tmp.name}/kept", 5, last=True)
            sandbox.config = lambda: {"sandbox": "off"}
            broker.HOLD_WAIT = 5
            holder = threading.Thread(target=unit, daemon=True)
            holder.start()                      # an agent with sudo cannot be held
            self.assertIsNone(link.hold(1))
            holder.join(10)
            with open(f"{run}/broken", "wb"):   # an audit failed since the host last asked
                pass
            holder = threading.Thread(target=unit, daemon=True)
            holder.start()
            before = os.listdir(f"{self.tmp.name}/kept")
            with self.assertRaises(link.Refused):
                link.save(1, f"{self.tmp.name}/kept", 5, last=True)
            holder.join(10)
            self.assertEqual(os.listdir(f"{self.tmp.name}/kept"), before)

    def test_a_kernel_without_the_link_is_noticed(self):
        for code, fine in ((errno.ENODEV, False), (errno.EACCES, False), (errno.EPERM, False), (errno.EHOSTDOWN, True), (errno.ETIMEDOUT, True)):
            sock = unittest.mock.MagicMock()
            sock.__enter__.return_value = sock
            sock.connect.side_effect = OSError(code, "x")
            with unittest.mock.patch.object(mkvsock, "reserved_socket", return_value=sock), \
                    contextlib.redirect_stderr(io.StringIO()) as said:
                self.assertEqual(link.main(["link"]) == 0, fine)
            self.assertEqual(bool(said.getvalue()), not fine)
        # a socket that cannot even be made or bound proves nothing
        for code in (errno.EPERM, errno.EADDRINUSE):
            with unittest.mock.patch.object(mkvsock, "reserved_socket", side_effect=OSError(code, "x")), \
                    contextlib.redirect_stderr(io.StringIO()):
                self.assertNotEqual(link.main(["link"]), 0)

    def test_a_pause_outlasts_the_broker(self):
        hold = f"{self.tmp.name}/hold"
        os.mkdir(hold)
        for name in ("asked", "kept-promised"):
            open(f"{hold}/{name}", "wb").close()
        with unittest.mock.patch.multiple(broker, HOLD=hold, HOLD_KEPT=0.5):
            broker.holds_left()
            self.assertEqual(os.listdir(hold), ["kept-promised"])
            time.sleep(1)
            self.assertEqual(os.listdir(hold), [])

    @staticmethod
    def group_of(pid):
        try:
            return os.getpgid(pid)
        except OSError:
            return 0

    @unittest.skipUnless(os.geteuid() == 0, "needs root")
    def test_without_a_user_nobody_unpacks_for_root(self):
        parent = f"{self.tmp.name}/results"
        fd, name = link.private_folder(parent)
        os.close(fd)
        self.assertEqual((os.stat(parent).st_uid, os.stat(parent).st_mode & 0o777), (0, 0o700))
        self.assertEqual((os.stat(name).st_uid, os.stat(name).st_mode & 0o777), (65534, 0o700))

    def test_broker_to_host_over_the_limit(self):
        with self.assertRaises(link.Refused):
            self.both_ends(limit=100000)

    def test_flood_ends_the_connection(self):
        here, there = socket.socketpair()
        drain = mkvsock.Drain(here, 1000)
        with self.assertRaises(OSError):
            while True:
                there.sendall(b"x" * 65536)
        with self.assertRaises(mkvsock.Overflow):
            while drain.read(10000):
                pass
        there.close()


class Model(http.server.BaseHTTPRequestHandler):
    seen = []

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        Model.seen.append((self.path, dict(self.headers), body))
        if self.path == "/api/show":
            answer = {"remote_host": "https://x"} if body["model"] == "far" else {"details": {}, "modelfile": "FROM /home"}
        else:
            answer = {"ok": True}
        data = json.dumps(answer).encode()
        broken = self.path == "/api/show" and body["model"] == "unclear"
        self.send_response(500 if broken else 302 if body.get("prompt") == "redirect" else 200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


class ModelRelay(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Model)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        endpoint = relay.parse_endpoint(f"http://127.0.0.1:{cls.server.server_port}")
        cls.relay = relay.Relay(3, endpoint, ["demo:7b", "far", "unclear"])
        relay.log = lambda text: None

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def send(self, raw):
        here, there = socket.socketpair()
        there.sendall(raw)
        answer = b""

        def child():
            nonlocal answer
            while data := there.recv(65536):
                answer += data
            there.close()

        thread = threading.Thread(target=child)
        thread.start()
        drain = mkvsock.Drain(here, 1 << 25)
        self.relay.serve(here, drain)
        drain.close()
        thread.join(20)
        head, _, body = answer.partition(b"\r\n\r\n")
        return int(head.split()[1]), body

    def post(self, path, body, extra=""):
        data = json.dumps(body).encode()
        return self.send(f"POST {path} HTTP/1.1\r\nHost: x\r\n{extra}Content-Length: {len(data)}\r\n\r\n".encode() + data)

    def chat(self, content, **more):
        return self.post("/v1/chat/completions", {"model": "demo:7b", "messages": [{"role": "user", "content": content}], **more})

    def test_endpoints(self):
        for url, want in (("http://127.0.0.1:11434", "http://127.0.0.1:11434"), ("http://localhost:80/", "http://127.0.0.1:80"),
                          ("http://[::1]:8080", "http://[::1]:8080"), ("unix:/run/llama.sock", "unix:/run/llama.sock")):
            self.assertEqual(relay.normal(relay.parse_endpoint(url)), want)
        for url in ("https://api.example.com", "http://192.168.1.2:11434", "http://0.0.0.0:1", "http://127.0.0.1", "http://127.1:80",
                    "http://127.0.0.1:80/v1", "http://127.0.0.1:80@example.com:80", "http://u:p@127.0.0.1:80", "http://localhost.example.com:80",
                    "http://[::ffff:8.8.8.8]:80", "http://2130706433:80", "http://127.0.0.1:99999", "http://127.0.0.1:80?x", "unix:relative",
                    "unix:/a/../b", "unix:/a b", "unix:/tmp/m.sock", "unix:///home/u/m.sock", "unix://run/user/1/m", "unix:/run/./user/1/m", "file:///etc/passwd", "", "http://127.0.0.1:80\nX=1", "child"):
            with self.assertRaises(ValueError, msg=url):
                relay.parse_endpoint(url)

    def test_model_names(self):
        self.assertEqual(relay.parse_names("a:7b org/b"), ["a:7b", "org/b"])
        for names in ("", "x:cloud", "gpt-oss:120b-cloud", 'a"b', "-x", "a;b"):
            with self.assertRaises(ValueError, msg=names):
                relay.parse_names(names)

    def test_chat_is_written_anew(self):
        Model.seen.clear()
        data = json.dumps({"model": "demo:7b", "messages": [{"role": "user", "content": "hi", "x": 1}], "store": True, "temperature": 0}).encode()
        status, body = self.send(b"POST /v1/chat/completions HTTP/1.1\r\nHost: evil\r\nAuthorization: Bearer x\r\nCookie: y\r\nContent-Length: %d\r\n\r\n" % len(data) + data)
        self.assertEqual((status, json.loads(body)), (200, {"ok": True}))
        path, headers, sent = Model.seen[-1]
        self.assertEqual(path, "/v1/chat/completions")
        self.assertEqual(sent, {"model": "demo:7b", "messages": [{"role": "user", "content": "hi"}], "temperature": 0})
        self.assertFalse({"Authorization", "Cookie"} & set(headers))
        self.assertNotIn("evil", headers.values())

    def test_lists_name_only_what_is_offered(self):
        status, body = self.send(b"GET /v1/models HTTP/1.1\r\n\r\n")
        self.assertEqual((status, [m["id"] for m in json.loads(body)["data"]]), (200, ["demo:7b", "far", "unclear"]))

    def test_show_names_no_host_files(self):
        status, body = self.post("/api/show", {"name": "demo:7b"})
        self.assertEqual((status, json.loads(body)), (200, {"details": {}}))

    def test_refused_paths(self):
        for path in ("/api/pull", "/api/delete", "/api/create", "/v1/files", "/v1/chat/completions?x=1", "/v1//models", "/v1/chat/completions/../../api/pull"):
            self.assertEqual(self.post(path, {"model": "demo:7b"})[0], 404, path)
        self.assertEqual(self.send(b"DELETE /api/delete HTTP/1.1\r\n\r\n")[0], 404)
        self.assertEqual(self.send(b"GET http://192.0.2.1/ HTTP/1.1\r\n\r\n")[0], 400)

    def test_refused_models(self):
        self.assertEqual(self.post("/api/chat", {"model": "other", "messages": []})[0], 404)
        self.assertEqual(self.post("/api/chat", {"messages": []})[0], 404)
        self.assertEqual(self.post("/api/chat", {"model": "far", "messages": []})[0], 403)
        self.assertEqual(self.post("/api/chat", {"model": "unclear", "messages": []})[0], 502)

    def test_nothing_to_fetch_for_the_server(self):
        inline = {"type": "image_url", "image_url": {"url": "data:image/png;base64,AAAA"}}
        self.assertEqual(self.chat([{"type": "text", "text": "x"}, inline])[0], 200)
        for part in ({"type": "image_url", "image_url": {"url": "http://192.0.2.1/"}}, {"type": "image_url", "image_url": "file:///etc/shadow"},
                     {"type": "image_url", "image_url": {"url": "data:text/html,x"}}, {"type": "file", "file": {"file_id": "x"}},
                     {"type": "video_url", "video_url": {"url": "http://x"}}, {"type": "text", "text": "x", "video": "y"}, "x"):
            self.assertEqual(self.chat([part])[0], 400, part)
        self.assertEqual(self.post("/api/generate", {"model": "demo:7b", "prompt": "x", "images": ["/etc/shadow"]})[0], 400)
        self.assertEqual(self.chat("x", tools=[{"type": "web_search"}])[0], 400)
        self.assertEqual(self.chat("x", tools=[{"type": "function", "function": {"name": "f"}}])[0], 200)

    def test_redirect_is_not_followed(self):
        self.assertEqual(self.post("/v1/completions", {"model": "demo:7b", "prompt": "redirect"})[0], 502)

    def test_malformed_requests(self):
        line = b"POST /v1/chat/completions HTTP/1.1\r\n"
        self.assertEqual(self.send(line + b"Content-Length: 2\r\nContent-Length: 3\r\n\r\n{}")[0], 400)
        self.assertEqual(self.send(line + b"Transfer-Encoding: chunked\r\n\r\n0\r\n\r\n")[0], 411)
        self.assertEqual(self.send(line + b"Content-Length: 999999999\r\n\r\n")[0], 413)
        self.assertEqual(self.send(line + b"Content-Length: +2\r\n\r\n{}")[0], 411)
        self.assertEqual(self.send(line + b"X : y\r\nContent-Length: 2\r\n\r\n{}")[0], 400)
        self.assertEqual(self.send(b"GET /v1/models HTTP/1.1\r\nX: " + b"a" * 40000)[0], 431)
        for body in (b"[]", b"{", b'{"model":NaN}', b"[" * 100000):
            self.assertEqual(self.send(line + b"Content-Length: %d\r\n\r\n" % len(body) + body)[0], 400)

    def test_a_cancelled_answer_does_not_end_the_worker(self):
        """The agent hangs up in the middle of a chunked answer, twice."""
        served = []

        class Slow(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def do_POST(self):
                self.rfile.read(int(self.headers["Content-Length"]))
                self.send_response(404 if self.path == "/api/show" else 200)
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                try:
                    while self.path != "/api/show":
                        self.wfile.write(b"1\r\nx\r\n")
                        threading.Event().wait(0.02)
                    self.wfile.write(b"0\r\n\r\n")
                except OSError:
                    served.append("stopped")
                self.close_connection = True

            def log_message(self, *args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Slow)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        pairs = [socket.socketpair() for _ in range(2)]
        waiting = [pair[0] for pair in pairs]
        idle = threading.Event()

        def dial(cid, port):
            if waiting:
                return waiting.pop(0)
            idle.set()
            threading.Event().wait()            # park the worker for good

        real, mkvsock.dial = mkvsock.dial, dial
        self.addCleanup(setattr, mkvsock, "dial", real)
        one = relay.Relay(3, relay.parse_endpoint(f"http://127.0.0.1:{server.server_port}"), ["m"])
        threading.Thread(target=one.worker, daemon=True).start()
        for _, there in pairs:
            body = b'{"model":"m","messages":[],"stream":true}'
            there.sendall(b"GPOST /v1/chat/completions HTTP/1.1\r\nContent-Length: %d\r\n\r\n" % len(body) + body)
            self.assertIn(b"200", there.recv(100))
            there.close()
        self.assertTrue(idle.wait(10), "the worker did not come back")
        for _ in range(100):
            if len(served) == 2:
                break
            threading.Event().wait(0.05)
        self.assertEqual(served, ["stopped"] * 2)

    def test_server_down(self):
        dead = relay.Relay(3, relay.parse_endpoint("http://127.0.0.1:1"), ["m"])
        live, self.__class__.relay = self.relay, dead
        try:
            self.assertEqual(self.post("/api/chat", {"model": "m", "messages": []})[0], 502)
        finally:
            self.__class__.relay = live


if __name__ == "__main__":
    unittest.main()
