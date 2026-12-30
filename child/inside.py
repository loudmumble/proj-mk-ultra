#!/usr/bin/python3 -I
"""inside.py - first program in the agent's sandbox, runs as the agent.

Waits until the sandbox may not create user namespaces any more (sandbox.py
sees to that from outside), offers the host's model on 127.0.0.1:11434 when
there is one, then becomes the command it was given.
"""

import os
import socket
import sys
import threading
import time

LIMIT = "/proc/sys/user/max_user_namespaces"
MODEL_SOCKET = "/run/model/model.sock"
PORT = 11434


def pump(src, dst):
    try:
        while data := src.recv(65536):
            dst.sendall(data)
    except OSError:
        pass
    try:
        dst.shutdown(socket.SHUT_WR)
    except OSError:
        pass


def carry(client):
    with client, socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as model:
        try:
            model.connect(MODEL_SOCKET)
        except OSError:
            client.sendall(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        up = threading.Thread(target=pump, args=(client, model), daemon=True)
        up.start()
        pump(model, client)


def forward():
    server = socket.socket()
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind(("127.0.0.1", PORT))
    server.listen(16)
    if os.fork():
        server.close()
        return
    os.setsid()
    null = os.open("/dev/null", os.O_RDWR)
    for fd in (0, 1, 2):
        os.dup2(null, fd)
    while True:
        client, _ = server.accept()
        threading.Thread(target=carry, args=(client,), daemon=True).start()


def main():
    deadline = time.monotonic() + 60
    while True:
        with open(LIMIT, encoding="ascii") as src:
            if int(src.read()) == 0:
                break
        if time.monotonic() > deadline:
            raise SystemExit("sandbox: not closed in time - nothing was started")
        time.sleep(0.02)
    if os.path.exists(MODEL_SOCKET) or os.environ.get("MKULTRA_MODEL_RELAY") == "1":
        forward()
    os.execvp(sys.argv[1], sys.argv[1:])


if __name__ == "__main__":
    main()
