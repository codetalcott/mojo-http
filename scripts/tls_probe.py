#!/usr/bin/env python3
"""The TLS smoke's client (SPEC H1, H5, H6, H7; `poe smoke-tls`).

    tls_probe.py serve   PORT CERT        T1: one server, every path over TLS
    tls_probe.py resume  PORT CERT ROUNDS [--tls12] [--expect-none | --per-worker]
    tls_probe.py rotate  PORT CERT EPOCH_S [--loops]  a ticket's key is retired
    tls_probe.py suites  PORT CERT        T5: what the server will negotiate
    tls_probe.py stall   PORT CERT        a peer that stops inside its handshake
    tls_probe.py randoms PORT CERT ROUNDS every worker's ServerHello random its own
    tls_probe.py host    PORT CERT        a Mojo host application over TLS

CERT is the server's self-signed certificate, which every connection
verifies the chain against, for the name `localhost`. `serve` expects
`apps/wsgi_bare` under `--realtime` with `--static /files=DIR` holding
`big.bin`, its SHA-256 in `$TLS_BIG_SHA256`, `--max-body` of at least
8 MiB and `M0_SSE_HEARTBEAT_MS` of at most 1000.

`resume` proves a ticket one worker issued resumes on another: each round
opens a connection, keeps it open, and opens a second on the first's
ticket, which accept sharing hands to the less loaded worker, the other
one; `/pid` says which served each. Every reconnect must resume, and at
least a quarter of the rounds must have crossed workers. On TLS 1.3 each
that resumed must also have been given its next ticket: a client that uses
a ticket once, as TLS 1.3 asks, has nothing to show next time otherwise,
and resumes every second connection. This client would show the old one
again, so only the ticket's name tells. `--expect-none`
is the knob's arm (`M0_TLS_RESUME=0`): no connection may resume.
`--per-worker` is `--spawn-workers`, where each worker draws its own key:
a reconnect resumes exactly when the worker that issued its ticket serves
it, and a quarter of the rounds must still cross. `--loops` is the Mojo
host on threads (`M0_THREADS`), whose loops share one pid: `/instance`'s
`x-worker` says which loop served.

`rotate` is SPEC H11, against a server whose `M0_TLS_TICKET_EPOCH_S` is
EPOCH_S and whose two workers (two loops, with `--loops`) each turn the key
over alone. It takes ten tickets across one epoch on TLS 1.3 and ten on
1.2, and shows each twice. Younger than one epoch it must resume, though
most of them have met a turn by then, and on the sibling of the worker that
sealed it as on that worker; older than two it must not, and is served by a
full handshake. Ages are this probe's clock around each handshake, so a
slow machine makes an attempt say nothing rather than fail it, and at least
half of each kind must say something.

`host` is `poe smoke-host-tls`'s arm against `apps/host_check` (SPEC H10):
the chain verified, 50 requests and then three pipelined on one connection,
close_notify after `Connection: close` and after a half-closed request,
and the plain `400`. What the host adds to `serve`'s subject is who
answers, the loop or a pool thread behind it, so the smoke runs it on both.

`stall` opens three connections at once, one that sends part of a
ClientHello and stops, one that sends nothing, and one that completes its
handshake and sends half a request head: the first two must be closed by
the server's header deadline (inside 20 s) with no byte written to them --
no plain `408` inside a TLS stream -- and the third must read a `408` and
then close_notify, never a bare FIN; the server must answer afterwards.

`randoms` is the fork's check (the context is built before it): under
`--workers 2`, each round holds two connections open, each its own
hand-written TLS 1.2 ClientHello, which accept sharing gives to the two
workers. A worker that kept its parent's random generator would repeat
its sibling's sequence, so a round's two randoms would match; every random
of every round must differ from every other.

Exits 1 naming the first check that failed.
"""

import hashlib
import os
import socket
import ssl
import sys
import time

from probelib import fail, phase, stamp

stamp("tls_probe", fail="tls_probe: FAIL: {msg}")


def context(cert, tls12=False):
    ctx = ssl.create_default_context(cafile=cert)
    if tls12:
        ctx.maximum_version = ssl.TLSVersion.TLSv1_2
    return ctx


def connect(port, ctx, session=None, timeout=15):
    raw = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    return ctx.wrap_socket(raw, server_hostname="localhost", session=session,
                           suppress_ragged_eofs=False)


def read_response(s):
    """One HTTP/1.1 response: (status line, headers dict, body). Reads a
    Content-Length or chunked body whole."""
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = s.recv(65536)
        if not chunk:
            fail("the connection ended inside a head: %r" % buf[:200])
        buf += chunk
    head, rest = buf.split(b"\r\n\r\n", 1)
    lines = head.decode("latin-1").split("\r\n")
    headers = {}
    for line in lines[1:]:
        k, _, v = line.partition(":")
        headers[k.strip().lower()] = v.strip()
    if "content-length" in headers:
        n = int(headers["content-length"])
        while len(rest) < n:
            chunk = s.recv(min(1 << 20, n - len(rest)))
            if not chunk:
                fail("the body ended at %d of %d bytes" % (len(rest), n))
            rest += chunk
        return lines[0], headers, rest[:n], rest[n:]
    if headers.get("transfer-encoding") == "chunked":
        body = b""
        while True:
            while b"\r\n" not in rest:
                rest += s.recv(65536)
            size_line, rest = rest.split(b"\r\n", 1)
            size = int(size_line.split(b";")[0], 16)
            while len(rest) < size + 2:
                chunk = s.recv(1 << 20)
                if not chunk:
                    fail("a chunk ended at %d of %d bytes" % (len(rest), size))
                rest += chunk
            body += rest[:size]
            rest = rest[size + 2:]
            if size == 0:
                return lines[0], headers, body, rest
    return lines[0], headers, rest, b""


def get(s, path, extra=b""):
    s.sendall(b"GET " + path.encode() + b" HTTP/1.1\r\nHost: localhost\r\n" + extra + b"\r\n")
    return read_response(s)


def check_serve(port, cert):
    phase("serve: handshake")
    ctx = context(cert)

    s = connect(port, ctx)
    if s.version() != "TLSv1.3":
        fail("TLS 1.3 was not negotiated: %s" % s.version())
    status, _, body, _ = get(s, "/environ")
    if not status.startswith("HTTP/1.1 200"):
        fail("/environ: %s" % status)
    env = dict(line.split("=", 1) for line in body.decode().splitlines() if "=" in line)
    if env.get("wsgi.url_scheme") != "'https'":
        fail("wsgi.url_scheme is %s, want 'https'" % env.get("wsgi.url_scheme"))
    mine = str(s.getsockname()[1])
    if env.get("REMOTE_PORT") != "'%s'" % mine:
        fail("REMOTE_PORT is %s, the client's port is %s" % (env.get("REMOTE_PORT"), mine))
    print("  verified for localhost over %s (%s); the scheme is https and REMOTE_PORT the client's"
          % (s.version(), s.cipher()[0]))

    phase("serve: keep-alive")
    for i in range(50):
        status, _, body, _ = get(s, "/method")
        if body != b"GET":
            fail("keep-alive request %d answered %s %r" % (i, status, body[:40]))
    print("  50 requests on one connection")

    phase("serve: pipelining")
    s.sendall(b"".join(b"GET /method HTTP/1.1\r\nHost: localhost\r\n\r\n" for _ in range(3)))
    left = b""
    for i in range(3):
        status, _, body, left = read_response(_Prefixed(s, left))
        if body != b"GET":
            fail("pipelined request %d answered %s %r" % (i, status, body[:40]))
    print("  three pipelined requests answered in order")

    phase("serve: request body")
    payload = os.urandom(4 << 20)
    s.sendall(b"POST /input/read HTTP/1.1\r\nHost: localhost\r\nContent-Length: %d\r\n\r\n"
              % len(payload) + payload)
    status, _, body, _ = read_response(s)
    want = b"len=%d sum=%d" % (len(payload), sum(payload))
    if body != want:
        fail("a 4 MiB body read back as %s %r" % (status, body[:80]))
    print("  a 4 MiB request body arrived whole")

    phase("serve: static file")
    status, headers, body, _ = get(s, "/files/big.bin")
    digest = hashlib.sha256(body).hexdigest()
    if digest != os.environ["TLS_BIG_SHA256"]:
        fail("the static file arrived as %d bytes, digest %s" % (len(body), digest))
    print("  a %d-byte static file arrived whole" % len(body))

    phase("serve: streamed body")
    status, _, body, _ = get(s, "/stream?n=4&size=1048576&delay=0")
    if body != b"".join((b"%d" % i) * 1048576 for i in range(4)):
        fail("a 4 MiB streamed body arrived as %d bytes" % len(body))
    print("  a 4 MiB streamed body arrived whole")
    s.close()

    phase("serve: held stream")
    s = connect(port, ctx)
    s.sendall(b"GET /stream-hold HTTP/1.1\r\nHost: localhost\r\n\r\n")
    got = b""
    end = time.monotonic() + 5
    while b": heartbeat" not in got and time.monotonic() < end:
        got += s.recv(4096)
    if b" 200 " not in got.split(b"\r\n", 1)[0] or b": one" not in got:
        fail("the held stream opened as %r" % got[:200])
    if b": heartbeat" not in got:
        fail("no heartbeat on the held stream within 5 s: %r" % got[-200:])
    s.close()
    print("  a held stream opened and its heartbeat arrived")

    phase("serve: alpn")
    # ALPN: the server selects nothing, so a client offering h2 first
    # speaks HTTP/1.1.
    actx = context(cert)
    actx.set_alpn_protocols(["h2", "http/1.1"])
    s = connect(port, actx)
    if s.selected_alpn_protocol() is not None:
        fail("the server selected ALPN %r" % s.selected_alpn_protocol())
    status, _, body, _ = get(s, "/")
    if body != b"bare wsgi app":
        fail("a client that offered h2: %s %r" % (status, body[:40]))
    s.close()
    print("  a client offering h2 is selected nothing and served HTTP/1.1")

    phase("serve: tls 1.2")
    s = connect(port, context(cert, tls12=True))
    if s.version() != "TLSv1.2":
        fail("the client held to TLS 1.2 negotiated %s" % s.version())
    status, _, body, _ = get(s, "/")
    if body != b"bare wsgi app":
        fail("over TLS 1.2: %s %r" % (status, body[:40]))
    print("  TLS 1.2 serves (%s)" % s.cipher()[0])
    s.close()

    phase("serve: close_notify")
    # The server's own close is a close_notify, never a bare FIN: with
    # `suppress_ragged_eofs=False` a FIN alone raises SSLEOFError.
    s = connect(port, ctx)
    status, _, _, _ = get(s, "/", b"Connection: close\r\n")
    try:
        tail = s.recv(4096)
    except ssl.SSLEOFError as e:
        fail("the server closed with a bare FIN after Connection: close (%r)" % e)
    if tail != b"":
        fail("bytes after a Connection: close response: %r" % tail[:80])
    s.close()
    print("  a close the server makes sends close_notify")

    phase("serve: half-close")
    # A request followed at once by the client's end (a FIN; the server
    # reads it as the peer's end) is answered, then closed with close_notify.
    s = connect(port, ctx)
    s.sendall(b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
    socket.socket.shutdown(s, socket.SHUT_WR)
    got = b""
    try:
        while True:
            c = s.recv(4096)
            if not c:
                break
            got += c
    except (ssl.SSLEOFError, BrokenPipeError) as e:
        fail("a half-closed request ended with a bare FIN (%r; %r)" % (e, got[:60]))
    except (ssl.SSLError, ConnectionResetError) as e:
        fail("a half-closed request ended in an error (%r; %r)" % (e, got[:60]))
    if not got.startswith(b"HTTP/1.1 200"):
        fail("a half-closed request was not answered: %r" % got[:80])
    s.close()
    print("  a half-closed request is answered, then close_notify")

    # A body over `--max-body` is refused 413 and the connection lingers,
    # half-closed behind it, for the rest of the body (A27): the
    # close_notify goes ahead of the half-close, or none goes at all.
    phase("serve: 413")
    s = connect(port, ctx)
    s.sendall(b"POST /input/read HTTP/1.1\r\nHost: localhost\r\nContent-Length: %d\r\n\r\n"
              % (64 << 20))
    status, _, _, _ = read_response(s)
    if not status.startswith("HTTP/1.1 413"):
        fail("a body over --max-body was answered %s" % status)
    try:
        tail = s.recv(4096)
    except ssl.SSLEOFError as e:
        fail("the server closed with a bare FIN after a 413 (%r)" % e)
    if tail != b"":
        fail("bytes after a 413: %r" % tail[:80])
    s.close()
    print("  a body over --max-body reads its 413, then close_notify")

    phase("serve: plain http")
    raw = socket.create_connection(("127.0.0.1", port), timeout=15)
    raw.sendall(b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
    got = _read_all(raw)
    want = (b"HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\n"
            b"Content-Length: 46\r\nConnection: close\r\n\r\n"
            b"This port speaks HTTPS: use an https:// URL.\r\n")
    if got != want:
        fail("plain HTTP on the TLS port was answered %r" % got[:200])
    print("  plain HTTP on the TLS port reads a 400 that says to use https")

    phase("serve: not tls")
    raw = socket.create_connection(("127.0.0.1", port), timeout=15)
    raw.sendall(bytes(range(1, 64)))
    got = _read_all(raw)
    if b"HTTP/" in got:
        fail("bytes that are neither TLS nor HTTP were answered in HTTP: %r" % got[:80])
    print("  bytes that are neither TLS nor HTTP close the connection")

    phase("serve: after refusals")
    s = connect(port, ctx)
    status, _, body, _ = get(s, "/")
    if body != b"bare wsgi app":
        fail("the server stopped serving after the refusals: %s" % status)
    s.close()
    print("tls_probe: serve passed")


class _Prefixed:
    """A socket whose first reads return `left`, what a previous response's
    read took past its end."""

    def __init__(self, s, left):
        self.s, self.left = s, left

    def recv(self, n):
        if self.left:
            out, self.left = self.left[:n], self.left[n:]
            return out
        return self.s.recv(n)


def _read_all(raw):
    got = b""
    try:
        while True:
            c = raw.recv(4096)
            if not c:
                break
            got += c
    except ConnectionResetError:
        pass
    raw.close()
    return got


def _who_and_ticket(port, ctx, session, loops):
    s = connect(port, ctx, session=session)
    status, headers, body, _ = get(s, "/instance" if loops else "/pid")
    who = headers.get("x-worker") if loops else body.decode()
    if not status.startswith("HTTP/1.1 200") or not who:
        fail("asked who served a connection, the server answered %s %r" % (status, body[:80]))
    return s, who, s.session_reused, s.session


# OpenSSL's own: how long a client may show a ticket. A ticket key has to
# open tickets for longer than this (SPEC H11), or rotating it costs a
# client the resumption it was promised.
TICKET_LIFETIME_S = 7200


def check_resume(port, cert, rounds, tls12, expect_none, per_worker=False, loops=False):
    phase("resume")
    ctx = context(cert, tls12)
    session = issuer = None
    reused = crossed = attempts = renewed = 0
    for r in range(rounds):
        first, pid1, reused1, ticket = _who_and_ticket(port, ctx, session, loops)
        if session is not None:
            attempts += 1
            reused += reused1
            # A client names its session after its ticket.
            renewed += reused1 and ticket.id != session.id
            if per_worker and bool(reused1) != (issuer == pid1):
                fail("round %d: a ticket from worker %s %s on worker %s"
                     % (r, issuer, "resumed" if reused1 else "did not resume", pid1))
        second, pid2, reused2, session = _who_and_ticket(port, ctx, ticket, loops)
        if not expect_none and ticket.ticket_lifetime_hint != TICKET_LIFETIME_S:
            fail("a ticket promised for %d s, not the %d the key's epoch was chosen against"
                 % (ticket.ticket_lifetime_hint, TICKET_LIFETIME_S))
        issuer = pid2
        attempts += 1
        reused += reused2
        renewed += reused2 and session.id != ticket.id
        first.close()
        second.close()
        if per_worker and bool(reused2) != (pid1 == pid2):
            fail("round %d: a ticket from worker %s %s on worker %s"
                 % (r, pid1, "resumed" if reused2 else "did not resume", pid2))
        if pid1 != pid2:
            crossed += 1
            if not expect_none and not per_worker and not reused2:
                fail("round %d: a ticket from worker %s did not resume on worker %s"
                     % (r, pid1, pid2))
    proto = "TLS 1.2" if tls12 else "TLS 1.3"
    kind = "loops" if loops else "workers"
    if not tls12 and renewed != reused:
        fail("%d of %d resumed connections were given a next ticket: a client that uses each once"
             " then makes a full handshake (%s)" % (renewed, reused, proto))
    if per_worker:
        if crossed * 4 < rounds:
            fail("only %d of %d rounds reached two workers: accept sharing did not spread them"
                 % (crossed, rounds))
        print("tls_probe: resume, a key per worker: %d of %d reconnects resumed, each on its"
              " issuer; %d rounds across workers resumed none (%s)"
              % (reused, attempts, crossed, proto))
        return
    if expect_none:
        if reused:
            fail("%d of %d reconnects resumed with tickets off" % (reused, attempts))
        print("tls_probe: resume, tickets off: 0 of %d reconnects resumed (%s)" % (attempts, proto))
        return
    if reused != attempts:
        fail("%d of %d reconnects resumed (%s)" % (reused, attempts, proto))
    if crossed * 4 < rounds:
        fail("only %d of %d rounds reached two %s: accept sharing did not spread them"
             % (crossed, rounds, kind))
    print("tls_probe: resume passed: %d of %d reconnects resumed, %d given a next ticket, %d rounds"
          " across %s (%s)" % (reused, attempts, renewed, crossed, kind, proto))


def check_rotate(port, cert, epoch, loops):
    phase("rotate")
    per = 10
    protos = {False: "TLS 1.3", True: "TLS 1.2"}
    ctxs = {tls12: context(cert, tls12) for tls12 in protos}
    # (when, what, protocol, ticket): taken across one epoch, then shown at
    # eight tenths of an epoch and again past two, with room on both sides for
    # a runner that takes a while over each. Every connection is held,
    # and the server gives each new one to whichever worker holds fewer, so a
    # young ticket shown twice in a row is shown to both.
    plan = []
    for k in range(per):
        at = epoch * k / per
        for tls12 in protos:
            plan += [(at, "take", tls12, k), (at + 2.25 * epoch, "old", tls12, k)]
            plan += [(at + 0.8 * epoch, "young", tls12, k)] * 2
    plan.sort(key=lambda step: step[0])
    tickets, held = {}, []
    said = {(kind, tls12): 0 for kind in ("young", "old") for tls12 in protos}
    crossed = renewed = 0
    start = time.monotonic()
    for at, kind, tls12, k in plan:
        time.sleep(max(0.0, start + at - time.monotonic()))
        before = time.monotonic()
        if kind == "take":
            s, who, _, ticket = _who_and_ticket(port, ctxs[tls12], None, loops)
            tickets[tls12, k] = (before, time.monotonic(), who, ticket)
            held.append(s)
            continue
        taken_from, taken_by, issuer, ticket = tickets[tls12, k]
        s, who, reused, after_it = _who_and_ticket(port, ctxs[tls12], ticket, loops)
        after = time.monotonic()
        held.append(s)
        if kind == "young" and after - taken_from < epoch:
            said[kind, tls12] += 1
            crossed += who != issuer
            if not reused:
                fail("a ticket %.2f s old did not resume under an epoch of %g s (%s, sealed by %s,"
                     " shown to %s)" % (after - taken_from, epoch, protos[tls12], issuer, who))
            # TLS 1.2 sends a resumed client a ticket only to replace the one
            # it showed, and a client names its session after its ticket.
            renewed += tls12 and after_it.id != ticket.id
        elif kind == "old" and before - taken_by > 2 * epoch:
            said[kind, tls12] += 1
            if reused:
                fail("a ticket %.2f s old resumed under an epoch of %g s: its key outlived two"
                     " epochs (%s)" % (before - taken_by, epoch, protos[tls12]))
    for s in held:
        s.close()
    for (kind, tls12), n in said.items():
        planned = per * (2 if kind == "young" else 1)
        if n * 2 < planned:
            fail("only %d of %d showings of %s tickets were at the age this arm needs (%s): the"
                 " machine is too slow for an epoch of %g s"
                 % (n, planned, kind, protos[tls12], epoch))
    young = said["young", False] + said["young", True]
    if crossed * 4 < young:
        fail("only %d of %d showings of a young ticket were to the other %s"
             % (crossed, young, "loop" if loops else "worker"))
    # Shown at eight tenths of an epoch, eight in ten are in the next one.
    if renewed * 2 < said["young", True]:
        fail("only %d of %d TLS 1.2 tickets were replaced: one shown in the epoch after its own is"
             " to be answered with a fresh one" % (renewed, said["young", True]))
    print("tls_probe: rotate passed: a ticket under one epoch (%g s) old resumed %d of %d times it"
          " was shown, %d to the other %s; one over two epochs old 0 of %d, each served by a full"
          " handshake; %d of %d on TLS 1.2 were replaced with a fresh one"
          % (epoch, young, young, crossed, "loop" if loops else "worker",
             said["old", False] + said["old", True], renewed, said["young", True]))


# A TLS 1.1 ClientHello, written by hand so the arm does not depend on what
# the client's own OpenSSL is still willing to send.
def _client_hello_tls11():
    suites = b"\x00\x2f\xc0\x13\xc0\x14"
    body = (b"\x03\x02" + os.urandom(32) + b"\x00" + len(suites).to_bytes(2, "big") + suites
            + b"\x01\x00")
    hs = b"\x01" + len(body).to_bytes(3, "big") + body
    return b"\x16\x03\x01" + len(hs).to_bytes(2, "big") + hs


def check_suites(port, cert):
    phase("suites")
    raw = socket.create_connection(("127.0.0.1", port), timeout=15)
    raw.sendall(_client_hello_tls11())
    got = _read_all(raw)
    # An alert record: fatal (2), protocol_version (70).
    if len(got) < 7 or got[0] != 0x15 or got[5:7] != b"\x02\x46":
        fail("a TLS 1.1 ClientHello was not refused with protocol_version: %r" % got[:16])
    print("  TLS 1.1 is refused with protocol_version")

    accepted = ["ECDHE-RSA-AES128-GCM-SHA256", "ECDHE-RSA-AES256-GCM-SHA384",
                "ECDHE-RSA-CHACHA20-POLY1305"]
    refused = ["AES128-GCM-SHA256", "AES256-SHA", "ECDHE-RSA-AES128-SHA",
               "ECDHE-RSA-AES256-SHA384", "DHE-RSA-AES128-GCM-SHA256"]
    for suite in accepted + refused:
        ctx = context(cert, tls12=True)
        try:
            ctx.set_ciphers(suite + ":@SECLEVEL=0")
        except ssl.SSLError:
            fail("this client cannot offer %s, so the arm would prove nothing" % suite)
        why = "it negotiated another"
        try:
            s = connect(port, ctx)
            got = s.cipher()[0]
            s.close()
        except ssl.SSLError as e:
            got = None
            why = e.reason or str(e)
        if suite in accepted and got != suite:
            fail("TLS 1.2 with %s alone was refused (%s)" % (suite, why))
        if suite in refused and got is not None:
            fail("TLS 1.2 negotiated %s, which the server's list leaves out" % got)
    print("  TLS 1.2 takes %d suites and refuses %d others" % (len(accepted), len(refused)))

    # The server's order: a client that prefers ChaCha20 is given AES-GCM,
    # the server's first.
    ctx = context(cert, tls12=True)
    ctx.set_ciphers("ECDHE-RSA-CHACHA20-POLY1305:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-RSA-AES128-GCM-SHA256")
    s = connect(port, ctx)
    got = s.cipher()[0]
    s.close()
    if got != "ECDHE-RSA-AES128-GCM-SHA256":
        fail("a client preferring ChaCha20 negotiated %s: the client's order won" % got)
    print("  the server's order wins: a client preferring ChaCha20 gets %s" % got)

    s = connect(port, context(cert))
    if s.version() != "TLSv1.3":
        fail("TLS 1.3 was not negotiated: %s" % s.version())
    s.close()
    print("tls_probe: suites passed")


HEAD = "half a head"


def check_stall(port, cert):
    phase("stall")
    import threading
    partial = b"\x16\x03\x01\x02\x00" + b"\x01\x00\x01\xfc\x03\x03" + os.urandom(14)
    results = {}

    def one(label, send):
        s = socket.create_connection(("127.0.0.1", port), timeout=20)
        if send:
            s.sendall(send)
        if label == HEAD:
            s = context(cert).wrap_socket(s, server_hostname="localhost",
                                          suppress_ragged_eofs=False)
            s.sendall(b"GET / HTTP/1.1\r\nHost: localhost\r\n")
        start = time.monotonic()
        got, why = b"", "closed"
        try:
            while True:
                c = s.recv(4096)
                if not c:
                    break
                got += c
        except socket.timeout:
            why = "still open"
        except ConnectionResetError:
            why = "reset"
        except ssl.SSLEOFError:
            why = "a bare FIN"
        s.close()
        results[label] = (why, time.monotonic() - start, got)

    threads = [threading.Thread(target=one, args=("a partial ClientHello", partial)),
               threading.Thread(target=one, args=("nothing at all", b"")),
               threading.Thread(target=one, args=(HEAD, b""))]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    why, took, got = results.pop(HEAD)
    if why == "still open":
        fail("a head begun and stopped was still open after 20 s")
    if not got.startswith(b"HTTP/1.1 408"):
        fail("a head begun and stopped was answered %r (%s)" % (got[:60], why))
    if why != "closed":
        fail("a head begun and stopped read its 408, then %s" % why)
    print("  a head begun and stopped read its 408 after %.1f s, then close_notify" % took)
    for label, (why, took, got) in sorted(results.items()):
        if why == "still open":
            fail("a peer that sent %s was still open after 20 s" % label)
        if got:
            fail("a peer that sent %s was written %d bytes: %r" % (label, len(got), got[:60]))
        print("  a peer that sent %s was %s after %.1f s, nothing written" % (label, why, took))
    s = connect(port, context(cert))
    status, _, _, _ = get(s, "/")
    s.close()
    if not status.startswith("HTTP/1.1 200"):
        fail("after the stalled peers: %s" % status)
    print("tls_probe: stall passed")


def _client_hello_tls12():
    suites = b"\xc0\x2f\xc0\x30"
    groups = b"\x00\x1d\x00\x17"
    sigalgs = b"\x08\x04\x04\x01"
    ext = (b"\x00\x0a" + (len(groups) + 2).to_bytes(2, "big") + len(groups).to_bytes(2, "big") + groups
           + b"\x00\x0b\x00\x02\x01\x00"
           + b"\x00\x0d" + (len(sigalgs) + 2).to_bytes(2, "big") + len(sigalgs).to_bytes(2, "big")
           + sigalgs)
    body = (b"\x03\x03" + os.urandom(32) + b"\x00" + len(suites).to_bytes(2, "big") + suites
            + b"\x01\x00" + len(ext).to_bytes(2, "big") + ext)
    hs = b"\x01" + len(body).to_bytes(3, "big") + body
    return b"\x16\x03\x01" + len(hs).to_bytes(2, "big") + hs


def _server_random(s):
    got = b""
    while len(got) < 43:
        c = s.recv(4096)
        if not c:
            fail("the server closed before its ServerHello: %r" % got[:16])
        got += c
    if got[0] != 0x16 or got[5] != 0x02:
        fail("the answer to a TLS 1.2 ClientHello is not a ServerHello: %r" % got[:16])
    return got[11:43]


def check_randoms(port, cert, rounds):
    phase("randoms")
    seen = {}
    for r in range(rounds):
        held = []
        for i in range(2):
            s = socket.create_connection(("127.0.0.1", port), timeout=15)
            s.sendall(_client_hello_tls12())
            rnd = _server_random(s)
            if rnd in seen:
                fail("round %d's random %d repeats round %d's: %s"
                     % (r, i, seen[rnd], rnd.hex()))
            seen[rnd] = r
            held.append(s)
        for s in held:
            s.close()
    print("tls_probe: randoms passed: %d ServerHello randoms over %d rounds, all distinct"
          % (len(seen), rounds))


def _ends_in_close_notify(s, what):
    """Everything `s` reads until the server's close_notify."""
    got = b""
    try:
        while True:
            c = s.recv(4096)
            if not c:
                return got
            got += c
    except ssl.SSLEOFError as e:
        fail("%s ended with a bare FIN (%r; %r)" % (what, e, got[:60]))
    except (ssl.SSLError, ConnectionResetError, BrokenPipeError) as e:
        fail("%s ended in an error (%r; %r)" % (what, e, got[:60]))


def check_host(port, cert):
    phase("host: handshake")
    ctx = context(cert)
    s = connect(port, ctx)
    if s.version() != "TLSv1.3":
        fail("TLS 1.3 was not negotiated: %s" % s.version())

    phase("host: keep-alive and pipelining")
    _, _, pid, _ = get(s, "/pid")
    if not pid.isdigit():
        fail("/pid answered %r" % pid[:80])
    for i in range(49):
        status, _, body, _ = get(s, "/pid")
        if body != pid:
            fail("keep-alive request %d answered %s %r, want %r" % (i, status, body[:40], pid))
    s.sendall(b"".join(b"GET /slow?ms=%d HTTP/1.1\r\nHost: localhost\r\n\r\n" % ms
                       for ms in (3, 2, 1)))
    left = b""
    for ms in (3, 2, 1):
        status, _, body, left = read_response(_Prefixed(s, left))
        if not body.startswith(b'{"ms":%d,' % ms):
            fail("pipelined request /slow?ms=%d answered %s %r" % (ms, status, body[:40]))
    s.close()

    phase("host: close_notify")
    s = connect(port, ctx)
    get(s, "/pid", b"Connection: close\r\n")
    tail = _ends_in_close_notify(s, "a Connection: close response")
    if tail:
        fail("bytes after a Connection: close response: %r" % tail[:80])
    s.close()
    s = connect(port, ctx)
    s.sendall(b"GET /pid HTTP/1.1\r\nHost: localhost\r\n\r\n")
    socket.socket.shutdown(s, socket.SHUT_WR)
    got = _ends_in_close_notify(s, "a half-closed request")
    if not got.startswith(b"HTTP/1.1 200") or not got.endswith(pid):
        fail("a half-closed request was answered %r" % got[:80])
    s.close()

    phase("host: plain http")
    raw = socket.create_connection(("127.0.0.1", port), timeout=15)
    raw.sendall(b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
    got = _read_all(raw)
    if not got.startswith(b"HTTP/1.1 400 ") or b"use an https:// URL" not in got:
        fail("plain HTTP on the TLS port was answered %r" % got[:200])
    print("tls_probe: host passed: 53 requests on one connection, three of them pipelined;"
          " each close a close_notify; plain HTTP told to use https")


def main(argv):
    if len(argv) < 4:
        sys.exit(__doc__)
    cmd, port, cert = argv[1], int(argv[2]), argv[3]
    if cmd == "serve":
        check_serve(port, cert)
    elif cmd == "resume":
        check_resume(port, cert, int(argv[4]), "--tls12" in argv, "--expect-none" in argv,
                     "--per-worker" in argv, "--loops" in argv)
    elif cmd == "rotate":
        check_rotate(port, cert, float(argv[4]), "--loops" in argv)
    elif cmd == "suites":
        check_suites(port, cert)
    elif cmd == "stall":
        check_stall(port, cert)
    elif cmd == "randoms":
        check_randoms(port, cert, int(argv[4]))
    elif cmd == "host":
        check_host(port, cert)
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv)
