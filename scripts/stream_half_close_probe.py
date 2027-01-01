#!/usr/bin/env python3
"""A stream is finished for a client that has finished sending, and a request
sent behind it is answered after it (SPEC A45, A46).

A client that half-closes says "that is my last request", not "I have left",
and it is still reading. A chunked answer was cut at its first piece for
one, and one that sent its next request while a stream was going out had the
connection reset under both. Any readable event on a streaming slot closed
it, which is right for a subscription and for nothing else.

  - the half-closed client reads every piece and the terminator, whether its
    FIN came with the request or between two pieces
  - a request sent between two pieces is answered after the last, on a
    connection that then serves a third
  - an event stream still closes at its client's FIN: nobody is owed its end
  - clients that half-close and then really leave are found by the next
    piece sent to them, and one whose stream is silent by its reset
  - an application listening beside its stream is told (ASGI), and when it
    stops for that the body does not end as though it were whole

    python3 scripts/stream_half_close_probe.py --port N --app wsgi|asgi

`wsgi` wants apps/wsgi_bare on four handler threads: four streams nobody
reads would hold all four, so a fifth request answered at once says they
were let go. `asgi` wants apps/asgi_bare, which counts its streams.
"""

import argparse
import http.client
import json
import os
import socket
import struct
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from probelib import fail, phase, stamp  # noqa: E402

stamp("stream_half_close_probe: FAIL")

THREADS = 4
# How long a departed client may go unheard. Its stream sends a piece every
# 50 ms and would run for 20 s.
HEARD_WITHIN = 5.0


def connect(port):
    return socket.create_connection(("127.0.0.1", port), timeout=10)


def request(path):
    return b"GET %s HTTP/1.1\r\nHost: probe\r\n\r\n" % path.encode()


def read_until(sock, want, got=b""):
    while want not in got:
        part = sock.recv(65536)
        if not part:
            fail("closed while waiting for %r, having sent %r" % (want, got[-200:]))
        got += part
    return got


def read_to_eof(sock, got=b""):
    """Everything to the server's FIN. Bounded as a whole: a stream that
    should have closed and did not goes on sending, and no read times out."""
    deadline = time.monotonic() + 10
    while True:
        if time.monotonic() > deadline:
            fail("still open after 10 s, last sending %r" % got[-60:])
        try:
            part = sock.recv(65536)
        except ConnectionResetError:
            fail("the connection was reset after %r" % got[-200:])
        except TimeoutError:
            fail("silent for 10 s and still open, after %r" % got[-200:])
        if not part:
            return got
        got += part


def body_of(raw):
    """The chunked body of one response, whether it ended with the
    terminator, and what followed it."""
    head, _, rest = raw.partition(b"\r\n\r\n")
    if b"transfer-encoding: chunked" not in head.lower():
        fail("not a chunked answer: %r" % head[:200])
    body = b""
    while b"\r\n" in rest:
        size_line, _, rest = rest.partition(b"\r\n")
        size = int(size_line, 16)
        if size == 0:
            return body, True, rest[2:]
        body, rest = body + rest[:size], rest[size + 2:]
    return body, False, rest


def pieces(n):
    return b"".join(b"piece %d\n" % i for i in range(n))


def get(port, path, timeout=10):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        conn.request("GET", path)
        return conn.getresponse().read()
    finally:
        conn.close()


def wait_none_open(port, what):
    deadline = time.monotonic() + HEARD_WITHIN
    while True:
        counts = json.loads(get(port, "/pieces-open"))
        if counts["open"] == 0:
            return counts
        if time.monotonic() > deadline:
            fail("%s: %d stream(s) still being produced %.0f s later"
                 % (what, counts["open"], HEARD_WITHIN))
        time.sleep(0.05)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--app", choices=("wsgi", "asgi"), required=True)
    args = parser.parse_args()
    port = args.port
    stream = "/stream" if args.app == "wsgi" else "/pieces"

    phase("a client that half-closed with its request reads the whole stream")
    with connect(port) as s:
        s.sendall(request(stream + "?n=4&delay=0.15"))
        s.shutdown(socket.SHUT_WR)
        body, ended, _ = body_of(read_to_eof(s))
    if (body, ended) != (pieces(4), True):
        fail("it read %r, %s the terminator" % (body, "with" if ended else "without"))

    phase("a client that half-closed between two pieces reads the whole stream")
    with connect(port) as s:
        s.sendall(request(stream + "?n=4&delay=0.15"))
        got = read_until(s, b"piece 0\n")
        s.shutdown(socket.SHUT_WR)
        body, ended, _ = body_of(read_to_eof(s, got))
    if (body, ended) != (pieces(4), True):
        fail("it read %r, %s the terminator" % (body, "with" if ended else "without"))

    phase("a request sent between two pieces is answered after the last")
    with connect(port) as s:
        s.sendall(request(stream + "?n=4&delay=0.15"))
        got = read_until(s, b"piece 0\n")
        s.sendall(request(stream + "?n=2&delay=0.15"))
        got = read_until(s, b"\r\n0\r\n\r\n", got)
        first, _, rest = body_of(got)
        second, ended, rest = body_of(read_until(s, b"\r\n0\r\n\r\n", rest))
        if (first, second, ended, rest) != (pieces(4), pieces(2), True, b""):
            fail("the two answers were %r and %r" % (first, second))
        s.sendall(request("/"))
        if not read_until(s, b"\r\n\r\n").startswith(b"HTTP/1.1 200"):
            fail("the connection did not serve a third request")

    phase("an event stream closes at its client's FIN")
    with connect(port) as s:
        s.sendall(request("/stream-forever"))
        got = read_until(s, b"data: ")
        began = time.monotonic()
        s.shutdown(socket.SHUT_WR)
        _, ended, _ = body_of(read_to_eof(s, got))
        took = time.monotonic() - began
    if ended:
        fail("a stream nobody ended was given a terminator")
    if took > 2:
        fail("it went on for %.1f s" % took)

    phase("clients that half-closed and then left are found")
    gone = [connect(port) for _ in range(THREADS)]
    for s in gone:
        s.sendall(request(stream + "?n=400&delay=0.05"))
        read_until(s, b"piece 0\n")
        s.shutdown(socket.SHUT_WR)
    time.sleep(0.2)
    for s in gone:
        s.close()
    if args.app == "wsgi":
        try:
            get(port, "/", timeout=HEARD_WITHIN)
        except TimeoutError:
            fail("%.0f s after they left, their streams still hold every "
                 "handler thread" % HEARD_WITHIN)
        print("stream_half_close_probe OK (wsgi)")
        return
    wait_none_open(port, "clients that left")

    phase("a silent stream's client half-closed and then reset")
    with connect(port) as s:
        s.sendall(request("/pieces?n=2&delay=60"))
        read_until(s, b"piece 0\n")
        s.shutdown(socket.SHUT_WR)
        time.sleep(0.2)
        if json.loads(get(port, "/pieces-open"))["open"] != 1:
            fail("the half-close alone stopped a stream that was not listening")
        s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    told = wait_none_open(port, "a client that reset")["told"]

    phase("an application listening beside its stream is told, and may stop")
    with connect(port) as s:
        s.sendall(request("/pieces?n=100&delay=0.1&listen"))
        got = read_until(s, b"piece 0\n")
        s.shutdown(socket.SHUT_WR)
        body, ended, _ = body_of(read_to_eof(s, got))
    counts = wait_none_open(port, "an application told its client had finished")
    if counts["told"] != told + 1:
        fail("receive() never said http.disconnect: %r" % counts)
    if ended or len(body) >= len(pieces(100)):
        fail("a stream its application cut short ended as though whole: %r" % body[-80:])
    print("stream_half_close_probe OK (asgi)")


if __name__ == "__main__":
    main()
