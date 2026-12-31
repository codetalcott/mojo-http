#!/usr/bin/env python3
"""ASGI clients that stop reading, or read slowly, hold up no others (SPEC L45).

Every ASGI stream and WebSocket of a loop shares one channel to it, and a
limit on what may be in that channel at once. The limit used to count bytes
until the CLIENT took them, so two clients that had stopped reading held all
of it, and no other stream or socket in the process was sent a byte; four
that read a megabyte a second left a 300-byte stream waiting five seconds.

    M0_PORT=... python3 scripts/asgi_unread_probe.py
"""

import http.client
import os
import socket
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from probelib import fail, parse_frames, phase, stamp, upgrade_request, ws_key  # noqa: E402

PORT = int(os.environ.get("M0_PORT", "8000"))
HELD = 2_000_000
BIG = 5 * 1024 * 1024
FLOOD = 400 * 4096
BLOCK = bytes(range(256)) * 256
# What a further client may take. It is served in milliseconds; held up, it
# was sent nothing at all for as long as the others stayed.
SOON = 10.0

stamp("asgi unread_probe FAIL")


def ask(raw, small=False):
    s = socket.socket()
    if small:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
    s.settimeout(SOON)
    s.connect(("127.0.0.1", PORT))
    s.sendall(raw)
    return s


def download(size, piece, small=False):
    return ask(b"GET /stream?size=%d&piece=%d HTTP/1.1\r\nHost: probe\r\n\r\n" % (size, piece), small)


def flood(small=False):
    return ask(upgrade_request("/ws/flood", ws_key()), small)


def body_of(s, what, size, piece):
    """The whole chunked body, checked byte for byte."""
    r = http.client.HTTPResponse(s)
    try:
        r.begin()
        got = r.read()
    except (OSError, http.client.HTTPException) as exc:
        fail("%s: not whole within %g s of its last byte: %r" % (what, SOON, exc))
    finally:
        s.close()
    block = BLOCK[:piece]
    if got != (block * (size // piece + 1))[:size]:
        fail("%s: %d bytes, want %d, or the wrong ones" % (what, len(got), size))


def messages_of(s, what):
    """Every message of a flood, to its close frame."""
    buf = b""
    try:
        while True:
            d = s.recv(1 << 18)
            if not d:
                break
            buf += d
    except OSError as exc:
        fail("%s: %d bytes, then nothing for %g s: %r" % (what, len(buf), SOON, exc))
    finally:
        s.close()
    frames, _ = parse_frames(buf.partition(b"\r\n\r\n")[2])
    sent = sum(len(f.payload) for f in frames if f.opcode == 2)
    if sent != FLOOD or not frames or frames[-1].opcode != 8:
        fail("%s: %d bytes of messages of %d, and the last frame was %r"
             % (what, sent, FLOOD, frames[-1].opcode if frames else None))


def further(beside):
    """Three clients that read, beside the ones that do not."""
    body_of(download(BIG, 65536), "a download beside " + beside, BIG, 65536)
    body_of(download(BIG, 4096), "a download of 4 KB pieces beside " + beside, BIG, 4096)
    messages_of(flood(), "a WebSocket beside " + beside)


def trickle(s, stop):
    """About a megabyte a second."""
    s.settimeout(0.2)
    while not stop.is_set():
        try:
            s.recv(16384)
        except TimeoutError:
            pass
        time.sleep(0.016)
    s.close()


def main():
    phase("a stream and a socket nobody reads hold up no other")
    held = [(download(HELD, 65536, small=True), 65536), (flood(small=True), None)]
    time.sleep(0.5)
    further("one unread stream and one unread socket")

    phase("nor do thirty")
    for i in range(14):
        piece = 65536 if i % 2 else 4096
        held.append((download(HELD, piece, small=True), piece))
        held.append((flood(small=True), None))
    time.sleep(0.5)
    further("fifteen unread streams and fifteen unread sockets")

    phase("what they were sent is whole when they read it")
    for s, piece in held:
        if piece:
            body_of(s, "a stream read late", HELD, piece)
        else:
            messages_of(s, "a socket read late")

    phase("clients that read slowly hold up no other")
    stop = threading.Event()
    slow = [threading.Thread(target=trickle, args=(
        download(1 << 30, 4096 if i % 2 else 65536, small=True), stop)) for i in range(4)]
    for t in slow:
        t.start()
    time.sleep(0.7)
    worst = 0.0
    for _ in range(50):
        t = time.perf_counter()
        body_of(download(300, 100), "a 300-byte stream beside four slow readers", 300, 100)
        worst = max(worst, time.perf_counter() - t)
        time.sleep(0.002)
    further("four slow readers")
    stop.set()
    for t in slow:
        t.join()

    print("asgi unread_probe OK: beside 30 clients that read nothing and 4 that read slowly, every"
          " other was served; the slowest 300-byte stream took %.1f ms" % (worst * 1e3))


if __name__ == "__main__":
    main()
