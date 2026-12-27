#!/usr/bin/env python3
"""model-relay.py - lets the agent use one model server of this host.

  run             serve the child (environment: MKULTRA_CID, MODEL_ENDPOINT,
                  MODEL_NAMES); a service without root, see mkultra-relay.service
  check URL       print the endpoint in its normal form, or say what is wrong
  names NAMES     the same for the list of model names
  test URL NAMES  ask the model server whether it has these models

The endpoint is a loopback address or a UNIX socket of this host. Anything
else is refused here as well as in the 'mkultra endpoint' command: the agent's
requests never leave the machine. The relay dials the child, never the other
way round, and passes on only what a model needs. It does not copy bytes: a
request is parsed, checked against the lists below and written anew, so what
the model server receives was produced on this side.
"""

import base64
import binascii
import http.client
import json
import os
import re
import socket
import sys
import threading
import time
from urllib.parse import urlsplit

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "child"))
import mkvsock  # noqa: E402

WORKERS = 8
MAX_HEAD = 32768
MAX_BODY = 16 << 20
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:/@+-]{0,199}")

CHAT_KEYS = frozenset("""
    model messages prompt suffix input system template context raw echo stream stream_options
    temperature top_p top_k min_p typical_p max_tokens max_completion_tokens stop seed n best_of
    frequency_penalty presence_penalty repeat_penalty repetition_penalty logit_bias logprobs top_logprobs
    tools tool_choice parallel_tool_calls response_format format reasoning_effort think
    chat_template_kwargs options keep_alive images dimensions encoding_format truncate verbose user""".split())
MESSAGE_KEYS = frozenset("""
    role content name tool_calls tool_call_id tool_name images thinking reasoning_content
    refusal""".split())
# what mkultra-relay.service hides from the relay (PrivateTmp, ProtectHome)
HIDDEN = re.compile(r"/+(tmp|var/tmp|home|root|run/user|var/run/user)(/|$)")
SHOW_KEYS = ("details", "model_info", "capabilities", "parameters", "template")
GET_PATHS = ("/v1/models", "/api/tags", "/api/version")
POST_PATHS = ("/v1/chat/completions", "/v1/completions", "/v1/embeddings", "/api/chat",
              "/api/generate", "/api/embed", "/api/embeddings", "/api/show")


class Bad(Exception):
    def __init__(self, status, text):
        super().__init__(text)
        self.status = status


# --------------------------------------------------------------- endpoint ---
def parse_endpoint(url):
    """('tcp', host, port) or ('unix', path, None); ValueError otherwise."""
    if url.startswith("unix:"):
        path = url[5:]
        if path.startswith("//"):
            path = path[2:]
        if not re.fullmatch(r"/[A-Za-z0-9._/+@-]{1,100}", path) or ".." in path.split("/"):
            raise ValueError("a UNIX socket is written unix:/path/to/socket")
        if HIDDEN.match(os.path.normpath(path)):
            raise ValueError("the relay runs without access to /tmp, /var/tmp, /home, /root and /run/user: "
                             "let the model server put its socket elsewhere, e.g. in a folder below /run")
        return "unix", path, None
    try:
        parts = urlsplit(url)
        port = parts.port
    except ValueError as err:
        raise ValueError(f"not an address: {err}") from None
    if parts.scheme != "http":
        raise ValueError("use http://127.0.0.1:PORT or unix:/path/to/socket")
    host = {"127.0.0.1": "127.0.0.1", "localhost": "127.0.0.1", "::1": "::1"}.get(parts.hostname or "")
    if host is None:
        raise ValueError("the model must run on this machine: only 127.0.0.1, ::1 or a UNIX socket is accepted")
    if not port or parts.username is not None or parts.password is not None or parts.query or parts.fragment \
            or parts.path not in ("", "/"):
        raise ValueError("give only the address and the port, e.g. http://127.0.0.1:11434")
    return "tcp", host, port


def normal(endpoint):
    kind, where, port = endpoint
    if kind == "unix":
        return f"unix:{where}"
    return f"http://[{where}]:{port}" if ":" in where else f"http://{where}:{port}"


def parse_names(text):
    names = text.split()
    for name in names:
        if not NAME.fullmatch(name):
            raise ValueError(f"not a model name: {name!r}")
        if hosted(name):
            raise ValueError(f"{name} runs on somebody else's computers, not on this machine")
    if not names:
        raise ValueError("no model name given")
    return names


def hosted(name):
    return re.search(r"[:-]cloud$", name, re.I) is not None


class Connection(http.client.HTTPConnection):
    """To the endpoint and nowhere else."""

    def __init__(self, endpoint, timeout):
        super().__init__("localhost", timeout=timeout)
        self.endpoint = endpoint

    def connect(self):
        kind, where, port = self.endpoint
        if kind == "unix":
            self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            self.sock.settimeout(self.timeout)
            self.sock.connect(where)
        else:
            self.sock = socket.create_connection((where, port), self.timeout)


def ask(endpoint, method, path, body=None, timeout=10):
    conn = Connection(endpoint, timeout)
    try:
        conn.request(method, path, body=None if body is None else json.dumps(body),
                     headers={"Content-Type": "application/json"} if body is not None else {})
        answer = conn.getresponse()
        data = answer.read(8 << 20)
        return answer.status, (json.loads(data) if data else None)
    except ValueError:
        return answer.status, None
    finally:
        conn.close()


def runs_here(endpoint, name):
    """Ollama can hold names of models that run on its maker's computers.
    None: the server gave no clear answer, which is not a yes."""
    status, info = ask(endpoint, "POST", "/api/show", {"model": name})
    if status == 200 and isinstance(info, dict):
        return not (info.get("remote_host") or info.get("remote_model"))
    if status in (404, 405, 501):
        return True                             # not Ollama: it has no such request
    return None


# ---------------------------------------------------------------- request ---
def read_head(drain):
    head = bytearray()
    while b"\r\n\r\n" not in head:
        data = drain.read(1, 60) if len(head) >= MAX_HEAD else drain.read(MAX_HEAD - len(head), 60)
        if len(head) >= MAX_HEAD:
            raise Bad(431, "the request header is too long")
        if not data:
            raise EOFError
        head += data
    head, _, rest = bytes(head).partition(b"\r\n\r\n")
    lines = head.decode("latin-1").split("\r\n")
    match = re.fullmatch(r"([A-Z]{1,10}) (/[!-~]{0,200}) HTTP/1\.[01]", lines[0])
    if not match:
        raise Bad(400, "not an HTTP/1.1 request")
    fields = {}
    for line in lines[1:]:
        key, colon, value = line.partition(":")
        key = key.lower()
        if not colon or not re.fullmatch(r"[a-z0-9!#$%&'*+.^_`|~-]+", key) or (key in fields and key == "content-length"):
            raise Bad(400, "malformed header")
        fields[key] = value.strip()
    return match[1], match[2], fields, rest


def read_body(drain, sock, fields, rest):
    if "transfer-encoding" in fields:
        raise Bad(411, "send the request with a Content-Length")
    size = fields.get("content-length", "")
    if not re.fullmatch(r"[0-9]{1,9}", size):
        raise Bad(411, "send the request with a Content-Length")
    size = int(size)
    if size > MAX_BODY:
        raise Bad(413, f"a request may have at most {MAX_BODY >> 20} MiB")
    if fields.get("expect", "").lower() == "100-continue":
        mkvsock.send_all(sock, b"HTTP/1.1 100 Continue\r\n\r\n")
    if len(rest) > size:
        raise Bad(400, "more data than announced")
    return rest + drain.read_exact(size - len(rest), 60)


def constant(text):
    raise ValueError(text)


def clean(path, raw, names):
    """The request in our own words, or Bad."""
    try:
        body = json.loads(raw, parse_constant=constant)
    except (ValueError, RecursionError):
        raise Bad(400, "the body is not JSON") from None
    if not isinstance(body, dict):
        raise Bad(400, "the body is not a JSON object")
    name = body.get("model", body.get("name") if path == "/api/show" else None)
    if not isinstance(name, str) or name not in names:
        raise Bad(404, "this model is not offered; GET /v1/models lists those that are")
    if path == "/api/show":
        return {"model": name}
    body = {key: value for key, value in body.items() if key in CHAT_KEYS}
    if "messages" in body:
        body["messages"] = [clean_message(m) for m in listed(body["messages"])]
    for tool in listed(body.get("tools") or []):
        # other kinds are run by the server itself (web search, ...)
        if not isinstance(tool, dict) or tool.get("type") != "function":
            raise Bad(400, "only tools of the type 'function' are passed on")
    check_images(body.get("images"))
    return body


def listed(value):
    if not isinstance(value, list):
        raise Bad(400, "a list was expected")
    return value


def clean_message(message):
    if not isinstance(message, dict):
        raise Bad(400, "a message is not a JSON object")
    message = {key: value for key, value in message.items() if key in MESSAGE_KEYS}
    check_images(message.get("images"))
    content = message.get("content")
    if isinstance(content, list):
        for part in content:
            check_part(part)
    elif content is not None and not isinstance(content, str):
        raise Bad(400, "message content must be text or a list of parts")
    return message


def check_part(part):
    """Nothing that would make the server fetch a file or an address."""
    kind = part.get("type") if isinstance(part, dict) else None
    if kind in ("text", "refusal", "input_audio"):
        if set(part) <= {"type", "text", "refusal", "input_audio", "cache_control"}:
            return
    elif kind == "image_url" and set(part) <= {"type", "image_url"}:
        url = part.get("image_url")
        url = url.get("url") if isinstance(url, dict) else url
        if isinstance(url, str) and re.match(r"data:image/[a-z0-9.+-]{1,30};base64,", url):
            return
        raise Bad(400, "an image must be sent inside the request (data:image/...;base64,), not as a link")
    raise Bad(400, "only text, inline images and inline audio are passed on")


def check_images(images):
    if images is None:
        return
    for image in listed(images):
        try:
            if not isinstance(image, str):
                raise ValueError
            base64.b64decode(image, validate=True)
        except (ValueError, binascii.Error):
            raise Bad(400, "an image must be sent as base64, not as a link or a path") from None


# ------------------------------------------------------------------ relay ---
class Relay:
    def __init__(self, cid, endpoint, names):
        self.cid = cid
        self.endpoint = endpoint
        self.names = names
        self.checked = {}
        self.lock = threading.Lock()
        self.waiting = False

    def local(self, name):
        with self.lock:
            when, good = self.checked.get(name, (0, False))
        if time.monotonic() - when > 60 or not good:
            good = runs_here(self.endpoint, name)
            with self.lock:
                self.checked[name] = (time.monotonic(), good)
        return good

    def worker(self):
        while True:
            try:
                sock = mkvsock.dial(self.cid, mkvsock.PORT_MODEL)
            except OSError as err:
                if not self.waiting:            # once, not once per worker
                    self.waiting = True
                    log(f"waiting for the child ({err.strerror or err})")
                time.sleep(2)
                continue
            self.waiting = False
            drain = mkvsock.Drain(sock, MAX_HEAD + MAX_BODY + 65536)
            asked = False
            try:
                asked = drain.read(1) == b"G"   # waits here until the agent asks
                if asked:
                    self.serve(sock, drain)
            except Exception as err:  # noqa: BLE001 - the agent must not be able to end a worker
                log(f"request ended: {type(err).__name__}: {err}")
            finally:
                drain.close()
            if not asked:                       # the child's broker went away
                time.sleep(1)

    def serve(self, sock, drain):
        what = "?"
        try:
            method, path, fields, rest = read_head(drain)
            what = f"{method} {path}"
            if method == "GET" and path in GET_PATHS:
                status, answer = self.get(path)
                reply(sock, status, answer)
            elif method == "POST" and path in POST_PATHS:
                body = clean(path, read_body(drain, sock, fields, rest), self.names)
                if not self.local(body["model"]):
                    if self.checked[body["model"]][1] is None:
                        raise Bad(502, "the model server does not say where this model runs; try again")
                    raise Bad(403, "this model does not run on this machine")
                status = self.post(sock, drain, path, body)
            else:
                raise Bad(404, "not offered to the agent")
            log(f"{what}: {status}")
        except Bad as err:
            log(f"{what}: {err.status} {err}")
            reply(sock, err.status, {"error": {"message": f"mkultra relay: {err}", "type": "relay"}})
        except (ConnectionRefusedError, FileNotFoundError, PermissionError) as err:
            log(f"{what}: the model server does not answer: {err}")
            reply(sock, 502, {"error": {"message": "mkultra relay: the model server on the host does not answer", "type": "relay"}})
        # the child acknowledges the end by closing; do not cut off what is
        # still under way
        with drain.cond:
            drain.cond.wait_for(lambda: drain.eof, 10)

    def get(self, path):
        # the host may have more models than the agent is to know of
        if path == "/v1/models":
            return 200, {"object": "list", "data": [{"id": n, "object": "model", "created": 0, "owned_by": "local"} for n in self.names]}
        if path == "/api/tags":
            return 200, {"models": [{"name": n, "model": n} for n in self.names]}
        status, answer = ask(self.endpoint, "GET", path)
        version = answer.get("version") if isinstance(answer, dict) else None
        if status != 200 or not isinstance(version, str):
            raise Bad(404, "not offered by this model server")
        return 200, {"version": version}

    def post(self, sock, drain, path, body):
        if path == "/api/show":
            status, answer = ask(self.endpoint, "POST", path, body)
            if status != 200 or not isinstance(answer, dict):
                raise Bad(404, "not offered by this model server")
            # not the rest: it names files of the host
            reply(sock, 200, {key: answer[key] for key in SHOW_KEYS if key in answer})
            return 200
        conn = Connection(self.endpoint, 10)
        try:
            conn.request("POST", path, body=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
            upstream = conn.sock
            upstream.settimeout(3600)               # a model may think for long
            threading.Thread(target=hang_up, args=(drain, upstream), daemon=True).start()
            answer = conn.getresponse()
            if 300 <= answer.status < 400:
                raise Bad(502, "the model server answered with a redirect, which is not followed")
            kind = answer.getheader("Content-Type", "application/json")
            if not re.fullmatch(r"[A-Za-z0-9/+.;=\" -]{1,100}", kind):
                kind = "application/octet-stream"
            head = f"HTTP/1.1 {answer.status} {http.client.responses.get(answer.status, 'Answer')}\r\n" \
                   f"Content-Type: {kind}\r\nConnection: close\r\n\r\n"
            mkvsock.send_all(sock, head.encode())
            upstream.settimeout(600)
            while data := answer.read1(65536):
                mkvsock.send_all(sock, data)
            sock.shutdown(socket.SHUT_WR)
            return answer.status
        finally:
            conn.close()


def hang_up(drain, upstream):
    """The agent has gone: stop the model from working for nobody."""
    with drain.cond:
        drain.cond.wait_for(lambda: drain.eof)
    try:
        upstream.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass


def reply(sock, status, answer):
    data = json.dumps(answer).encode()
    head = f"HTTP/1.1 {status} {http.client.responses.get(status, 'Answer')}\r\nContent-Type: application/json\r\n" \
           f"Content-Length: {len(data)}\r\nConnection: close\r\n\r\n"
    mkvsock.send_all(sock, head.encode() + data)
    sock.shutdown(socket.SHUT_WR)


def log(text):
    print(text, flush=True)


# ---------------------------------------------------------------- command ---
def run():
    try:
        endpoint = parse_endpoint(os.environ["MODEL_ENDPOINT"])
        names = parse_names(os.environ["MODEL_NAMES"])
        cid = int(os.environ["MKULTRA_CID"])
    except (KeyError, ValueError) as err:
        raise SystemExit(f"model-relay: {type(err).__name__}: {err}") from None
    if os.geteuid() == 0:
        raise SystemExit("model-relay: refusing to run as root")
    relay = Relay(cid, endpoint, names)
    log(f"offering {' '.join(names)} at {normal(endpoint)} to child {cid}")
    threads = [threading.Thread(target=relay.worker) for _ in range(WORKERS)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()


def test(url, text):
    if os.geteuid() == 0:                       # as little as the relay itself has
        os.setgroups([])
        os.setresgid(65534, 65534, 65534)
        os.setresuid(65534, 65534, 65534)
    endpoint = parse_endpoint(url)
    names = parse_names(text)
    try:
        status, answer = ask(endpoint, "GET", "/v1/models")
    except OSError as err:
        raise SystemExit(f"{normal(endpoint)} does not answer: {err.strerror or err}") from None
    if status != 200 or not isinstance(answer, dict) or not isinstance(answer.get("data"), list):
        raise SystemExit(f"{normal(endpoint)} answers, but not like a model server (GET /v1/models: {status})")
    there = {m.get("id") for m in answer["data"] if isinstance(m, dict)}
    bad = 0
    for name in names:
        if name not in there:
            print(f"{name}: not on this server (it has: {', '.join(sorted(map(ascii, there))) or 'none'})")
            bad = 1
            continue
        here = runs_here(endpoint, name)
        if here is None:
            print(f"{name}: the server does not say where it runs - refused until it does")
            bad = 1
        elif not here:
            print(f"{name}: runs on somebody else's computers - refused")
            return 3
        else:
            print(f"{name}: ready")
    return bad


def main(argv):
    try:
        if argv == ["run"]:
            run()
        elif len(argv) == 2 and argv[0] == "check":
            print(normal(parse_endpoint(argv[1])))
        elif len(argv) == 2 and argv[0] == "names":
            print(" ".join(parse_names(argv[1])))
        elif len(argv) == 3 and argv[0] == "test":
            return test(argv[1], argv[2])
        else:
            print("usage: model-relay.py run | check URL | names NAMES | test URL NAMES", file=sys.stderr)
            return 2
    except ValueError as err:
        print(err, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
