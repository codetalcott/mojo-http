#!/usr/bin/env python3
"""The TLS gateway smoke's client (SPEC H8; `poe smoke-tls-gateway`):
what a Python application sees when the server terminates TLS.

    tls_gateway_probe.py realtime PORT CERT   apps/django_realtime under
                                              --realtime --replay-frames 4
    tls_gateway_probe.py csrf     PORT CERT   apps/django_wsgi
    tls_gateway_probe.py asgi     PORT CERT   apps/django_asgi, on the executor
                                              or under M0_INVERTED=1
    tls_gateway_probe.py wss      PORT CERT   apps/asgi_bare
    tls_gateway_probe.py fetch    PORT CERT   apps/wsgi_bare under two workers
    tls_gateway_probe.py mounts   PORT CERT   apps/wsgi_bare at /a and at /b, on
                                              pool lanes or (--blocking-threads 0)
                                              on the loop
    tls_gateway_probe.py echo     PORT CERT   apps/asgi_bare, on the executor or
                                              under M0_INVERTED=1

Every connection verifies the chain against CERT for `localhost`.
`realtime` is phase 3b of `smoke-django-realtime` over TLS: two frames
missed while away are replayed in order ahead of a live one, another
channel's left out; a reconnect past the 4-frame journal is told so with
`m0-gap`; and a WebSocket subscribed through the same view hears a publish.
Exits 1 naming the first check that failed.
"""

import base64
import json
import os
import socket
import ssl
import sys
import time
import urllib.parse

from probelib import fail, phase, stamp

stamp("tls_gateway_probe", fail="tls_gateway_probe: FAIL: {msg}")


PORT = 0
CTX = None


def connect(timeout=15):
    raw = socket.create_connection(("127.0.0.1", PORT), timeout=timeout)
    return CTX.wrap_socket(raw, server_hostname="localhost")


def request(method, path, headers=(), body=b""):
    """One request on its own connection: (status, headers, body)."""
    s = connect()
    lines = ["%s %s HTTP/1.1" % (method, path), "Host: localhost:%d" % PORT,
             "Connection: close", "Content-Length: %d" % len(body)]
    lines += ["%s: %s" % kv for kv in headers]
    s.sendall(("\r\n".join(lines) + "\r\n\r\n").encode() + body)
    got = b""
    try:
        while True:
            c = s.recv(65536)
            if not c:
                break
            got += c
    except ssl.SSLEOFError as e:
        fail("%s %s ended with a bare FIN (%r)" % (method, path, e))
    s.close()
    head, _, rest = got.partition(b"\r\n\r\n")
    hl = head.decode("latin-1").split("\r\n")
    hdrs = []
    for line in hl[1:]:
        k, _, v = line.partition(":")
        hdrs.append((k.strip().lower(), v.strip()))
    status = int(hl[0].split()[1])
    if ("transfer-encoding", "chunked") in hdrs:
        out = b""
        while rest:
            size_line, _, rest = rest.partition(b"\r\n")
            size = int(size_line.split(b";")[0], 16)
            if size == 0:
                break
            out += rest[:size]
            rest = rest[size + 2:]
        rest = out
    return status, hdrs, rest


def publish(channel, msg):
    body = urllib.parse.urlencode({"channel": channel, "msg": msg}).encode()
    status, _, out = request("POST", "/publish",
                             [("Content-Type", "application/x-www-form-urlencoded")], body)
    if status != 200:
        fail("publish answered %d: %r" % (status, out[:80]))
    return json.loads(out)["id"]


def hold(channel, last_id, during):
    """Hold /events with Last-Event-ID; run `during()` once it is open, then
    read for a second more and return what arrived."""
    s = connect()
    s.sendall(("GET /events?channel=%s&token=letmein HTTP/1.1\r\nHost: localhost:%d\r\n"
               "Last-Event-ID: %s\r\n\r\n" % (channel, PORT, last_id)).encode())
    s.settimeout(0.2)
    got = b""
    end = time.monotonic() + 1.0
    while time.monotonic() < end:
        try:
            got += s.recv(65536)
        except (socket.timeout, TimeoutError):
            pass
    during()
    end = time.monotonic() + 1.5
    while time.monotonic() < end:
        try:
            c = s.recv(65536)
            if not c:
                break
            got += c
        except (socket.timeout, TimeoutError):
            pass
    s.close()
    if not got.startswith(b"HTTP/1.1 200"):
        fail("the hold opened as %r" % got[:120])
    return got.decode("utf-8", "replace")


def check_realtime():
    phase("realtime")
    before = publish("replay", "before")
    if before <= 0:
        fail("publish allocated no id (%d): is M0_CORE_LIB reachable?" % before)
    m1 = publish("replay", "missed-one")
    m2 = publish("replay", "missed-two")
    publish("elsewhere", "not-mine")
    live = []
    got = hold("replay", before, lambda: live.append(publish("replay", "live-after")))
    for want in ("id: %d" % m1, "id: %d" % m2, "data: live-after"):
        if want not in got:
            fail("the replay is missing %r: %r" % (want, got[-400:]))
    if "data: before" in got or "not-mine" in got or "m0-gap" in got:
        fail("the replay carried what it must not: %r" % got[-400:])
    seq = [w for w in ("missed-one", "missed-two", "live-after") if w in got]
    order = sorted(seq, key=got.index)
    if order != ["missed-one", "missed-two", "live-after"]:
        fail("replayed out of order: %s" % order)
    print("  a hold through the pool replayed %d and %d ahead of the live frame" % (m1, m2))

    for _ in range(5):
        publish("elsewhere", "filler")
    got = hold("replay", live[0], lambda: publish("replay", "after-gap"))
    if "event: m0-gap" not in got or "data: after-gap" not in got or "filler" in got:
        fail("a reconnect past the journal: %r" % got[-400:])
    print("  a reconnect past the journal is told m0-gap, and the live feed follows")

    # The same view, as a WebSocket: the 101 over TLS, then a publish heard.
    s = connect()
    key = base64.b64encode(os.urandom(16)).decode()
    s.sendall(("GET /ws?channel=wsx&token=letmein HTTP/1.1\r\nHost: localhost:%d\r\n"
               "Origin: https://localhost:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
               "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n"
               % (PORT, PORT, key)).encode())
    head = _read_head(s)
    if not head.startswith(b"HTTP/1.1 101"):
        fail("the WebSocket upgrade over TLS was answered %r" % head[:120])
    time.sleep(0.3)
    publish("wsx", "over-wss")
    text = _read_text_frame(s)
    if "over-wss" not in text:
        fail("the WebSocket heard %r, not the publish" % text[:120])
    s.close()
    print("  a WebSocket held through the same view heard a publish (same-origin https)")


def _read_head(s):
    got = b""
    while b"\r\n\r\n" not in got:
        c = s.recv(4096)
        if not c:
            break
        got += c
    head, _, rest = got.partition(b"\r\n\r\n")
    s._m0_rest = rest
    return head


def _read_exact(s, n):
    out = getattr(s, "_m0_rest", b"")
    while len(out) < n:
        c = s.recv(65536)
        if not c:
            fail("the WebSocket ended inside a frame")
        out += c
    s._m0_rest = out[n:]
    return out[:n]


def _read_text_frame(s):
    """The next text frame's payload, skipping pings."""
    while True:
        b0, b1 = _read_exact(s, 2)
        n = b1 & 0x7F
        if n == 126:
            n = int.from_bytes(_read_exact(s, 2), "big")
        elif n == 127:
            n = int.from_bytes(_read_exact(s, 8), "big")
        payload = _read_exact(s, n)
        if b0 & 0x0F == 1:
            return payload.decode("utf-8", "replace")
        if b0 & 0x0F == 8:
            fail("the WebSocket closed: %r" % payload)


def check_csrf():
    phase("csrf")
    status, hdrs, token = request("GET", "/csrf")
    cookie = next((v.split(";")[0] for k, v in hdrs if k == "set-cookie" and v.startswith("csrftoken=")), None)
    if status != 200 or not cookie:
        fail("GET /csrf answered %d without a csrftoken cookie" % status)
    origin = "https://localhost:%d" % PORT
    status, _, body = request("POST", "/csrf", [("Cookie", cookie), ("X-CSRFToken", token.decode()),
                                               ("Origin", origin)])
    if status != 200 or body != b"accepted over https":
        fail("a POST with Origin %s answered %d %r" % (origin, status, body[:120]))
    status, _, _ = request("POST", "/csrf", [("Cookie", cookie), ("X-CSRFToken", token.decode()),
                                            ("Origin", "http://localhost:%d" % PORT)])
    if status != 403:
        fail("a POST from the http origin was not refused: %d" % status)
    print("  Django's CSRF check takes the https origin with no forwarded-proto header, and refuses http")


def check_asgi():
    phase("asgi")
    s = connect()
    s.sendall(("GET /meta HTTP/1.1\r\nHost: localhost:%d\r\nConnection: close\r\n\r\n" % PORT).encode())
    got = b""
    while True:
        c = s.recv(65536)
        if not c:
            break
        got += c
    mine = s.getsockname()[1]
    s.close()
    meta = json.loads(got.partition(b"\r\n\r\n")[2])
    if meta["scheme"] != "https":
        fail("the ASGI scope's scheme is %r" % meta["scheme"])
    if str(meta["remote_port"]) != str(mine):
        fail("REMOTE_PORT %r, the client's port is %d" % (meta["remote_port"], mine))
    print("  an ASGI request's scheme is https and its client port the client's")


def check_wss():
    phase("wss")
    s = connect()
    key = base64.b64encode(os.urandom(16)).decode()
    s.sendall(("GET /ws/scheme HTTP/1.1\r\nHost: localhost:%d\r\nUpgrade: websocket\r\n"
               "Connection: Upgrade\r\nSec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n"
               % (PORT, key)).encode())
    head = _read_head(s)
    if not head.startswith(b"HTTP/1.1 101"):
        fail("the ASGI WebSocket upgrade over TLS was answered %r" % head[:120])
    text = _read_text_frame(s)
    s.close()
    if text != "wss":
        fail("the ASGI WebSocket scope's scheme is %r" % text)
    print("  an ASGI WebSocket's scheme is wss")


def check_fetch():
    phase("fetch")
    for i in range(6):
        status, _, body = request("GET", "/tls-fetch")
        if status != 200 or not body.startswith(b"fetched 200 TLSv1.3 pid="):
            fail("fetch %d: a view's own ssl fetching this server answered %d %r" % (i, status, body[:120]))
    print("  a view fetched this server over Python's own ssl, six times")


def _response(s, buf):
    """One response off `s`, past what `buf` holds: (status, body, what
    was read past its end). Content-Length or chunked."""
    while b"\r\n\r\n" not in buf:
        c = s.recv(65536)
        if not c:
            fail("the connection ended inside a head: %r" % buf[:120])
        buf += c
    head, buf = buf.split(b"\r\n\r\n", 1)
    lines = head.decode("latin-1").split("\r\n")
    status = int(lines[0].split()[1])
    fields = {k.strip().lower(): v.strip()
              for k, _, v in (line.partition(":") for line in lines[1:])}
    if "content-length" in fields:
        n = int(fields["content-length"])
        while len(buf) < n:
            c = s.recv(65536)
            if not c:
                fail("a body ended at %d of %d bytes" % (len(buf), n))
            buf += c
        return status, buf[:n], buf[n:]
    body = b""
    while True:
        while b"\r\n" not in buf:
            buf += s.recv(65536)
        size_line, buf = buf.split(b"\r\n", 1)
        size = int(size_line.split(b";")[0], 16)
        while len(buf) < size + 2:
            c = s.recv(65536)
            if not c:
                fail("a chunk ended at %d of %d bytes" % (len(buf), size))
            buf += c
        body, buf = body + buf[:size], buf[size + 2:]
        if size == 0:
            return status, body, buf


def _post(payload):
    return (b"POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: %d\r\n\r\n"
            % len(payload) + payload)


def check_echo():
    """Requests that arrive in one burst: OpenSSL's read-ahead takes more
    of each than one read of the loop's 4 KiB buffer, and no socket event
    announces the rest, so the loop must come back for it at once. Ten
    64 KiB bodies; twenty bodies one record and a few bytes long, whose
    tail can sit in the `SSL` after the socket is empty; and five rounds
    of four 2 KiB requests pipelined, the three behind the first read with
    it and owed after its response -- each answered whole, inside 3 s in
    all, where a read that waited for the inverted driver's 1 Hz tick cost
    a second (the pipelined rounds two each)."""
    phase("echo")
    s = connect()
    # This client writes each burst as several TLS records, and Nagle held
    # the last for the server's delayed ACK: 45 ms a round on Linux, half
    # the bound below spent on the client (0.2 ms with this set).
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    start = time.monotonic()
    left = b""
    rounds = [[64 << 10]] * 10 + [[16384 - len(_post(b"")) + 100]] * 20 + [[2 << 10] * 4] * 5
    for i, sizes in enumerate(rounds):
        payloads = [os.urandom(n) for n in sizes]
        s.sendall(b"".join(_post(p) for p in payloads))
        for payload in payloads:
            status, body, left = _response(s, left)
            if status != 200 or body != payload:
                fail("round %d's echo answered %d with %d of %d bytes"
                     % (i, status, len(body), len(payload)))
    took = time.monotonic() - start
    s.close()
    if took > 3:
        fail("%d rounds of echoed bodies took %.1f s: a read waited for a tick"
             % (len(rounds), took))
    print("  %d rounds of bodies sent in one burst each echoed whole in %.2f s"
          % (len(rounds), took))


def check_mounts():
    phase("mounts")
    for prefix in ("/a", "/b"):
        status, _, body = request("GET", prefix + "/environ")
        if status != 200:
            fail("%s/environ answered %d" % (prefix, status))
        env = dict(line.split("=", 1) for line in body.decode().splitlines() if "=" in line)
        if env.get("SCRIPT_NAME") != "'%s'" % prefix:
            fail("%s/environ was served by SCRIPT_NAME %s" % (prefix, env.get("SCRIPT_NAME")))
        if env.get("wsgi.url_scheme") != "'https'":
            fail("the application mounted at %s sees wsgi.url_scheme %s"
                 % (prefix, env.get("wsgi.url_scheme")))
    print("  both mounted applications see wsgi.url_scheme https")


def main(argv):
    global PORT, CTX
    if len(argv) != 4:
        sys.exit(__doc__)
    PORT = int(argv[2])
    CTX = ssl.create_default_context(cafile=argv[3])
    {"realtime": check_realtime, "csrf": check_csrf, "asgi": check_asgi,
     "wss": check_wss, "fetch": check_fetch, "mounts": check_mounts,
     "echo": check_echo}[argv[1]]()
    print("tls_gateway_probe: %s passed" % argv[1])


if __name__ == "__main__":
    main(sys.argv)
