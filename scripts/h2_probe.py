#!/usr/bin/env python3
"""What HTTP/2 owes a client that h2spec does not ask (SPEC A18, A43, A44, C30, H15, L42).

    python3 scripts/h2_probe.py SERVER CERT KEY ARM [CHECK...]

`h2spec` knows the protocol and nothing of the application behind it. This
asks what a person would notice: that a body arrives whole and its own, that
the application is given the request it would have been given over HTTP/1.1,
that a client which stops reading holds up nobody, and that a connection
ends without losing an answer. The client's framing is the `h2` package's
(`h2lib.py`), and the application is `scripts/smoke/h2_app.py`.

  wsgi       every exchange below, on four handler threads
  inline     the same with none, on the loop's own thread
  asgi       the same, an ASGI application on the executor
  inverted   the same under M0_INVERTED=1
  tls        the same over TLS, `h2` chosen in the handshake, and HTTP/1.1
             still served to a client that does not offer it
  ends       drain, cap, idle timeout, half-close and stalled upload, each
             on a server of its own
  pressure   a stream its client does not read stops its own producer, and
             nobody else on its connection
  off        a server not given --http2: a client that offers `h2` is
             served HTTP/1.1, and one that opens with the preface is
             refused as any malformed request is
"""

import os
import signal
import socket
import ssl
import struct
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from h2lib import HOST, Client, connect, tls_context  # noqa: E402
from probelib import fail, free_port, phase, server, stamp  # noqa: E402

stamp("h2_probe: FAIL")

SERVER, CERT, KEY, ARM = sys.argv[1:5]
WANT = sys.argv[5:]
APPS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "smoke")
HELLO = b"hello from m0"
FILE = os.urandom(3 << 20)
PIECES = b"".join(b"piece %d\n" % k for k in range(5))
PREFACE = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

# What the current server is, for the checks that differ by it.
port = 0
cert = None
asgi = False
log = None


def only(*arms):
    """A check of these arms and no other."""
    def mark(check):
        check.arms = arms
        return check
    return mark


def serving(*flags, app="h2_app", tls=False, **env):
    """A server for one phase, on a port of its own."""
    global port, cert, asgi, log
    port, cert, asgi = free_port(), CERT if tls else None, app.endswith(":asgi")
    if tls:
        flags += ("--tls-cert", CERT, "--tls-key", KEY)
    log = os.path.join(os.environ.get("SMOKE_DIR", "."), "h2-%s.log" % ARM)
    return server(
        [SERVER, app, "--app-dir", APPS, "--host", HOST, "--port", str(port), *flags],
        (HOST, port), log=log, env={**os.environ, **env})


def client(**k):
    return Client(port, cert, **k)


def pattern(n):
    return (bytes(range(251)) * (n // 251 + 1))[:n]


def in_the_end(c, path, within=5):
    """An answer, asked for again while it is refused with `REFUSED_STREAM`:
    what a client does with that (SPEC C30)."""
    until = time.time() + within
    while (r := c.one(path)).reset == 7 and time.time() < until:
        time.sleep(0.01)
    return r


def same(got, want, what=""):
    if got != want:
        raise AssertionError("%s: %.200r, want %.200r" % (what, got, want))


# --- exchanges: each on a connection of its own, against one server ----------


def x_a_get():
    r = client().one("/")
    same((r.status, bytes(r.body)), ("200", HELLO))
    same(r.fields("server"), ["mojo-http"])
    same(len(r.fields("date")), 1, "date")
    names = [n for n, _ in r.head]
    same(names, [n.lower() for n in names], "a field name in capitals (8.2.1)")
    same([n for n in names if n in ("connection", "transfer-encoding", "keep-alive")], [])


def x_requests_side_by_side():
    c = client()
    for _ in range(30):
        for r in c.wait(*[c.ask("/") for _ in range(100)]):
            same((r.status, bytes(r.body)), ("200", HELLO))


def x_the_request_as_the_application_sees_it():
    r = client().one("/seen?a=%20b", extra=[
        ("cookie", "a=1"), ("x-n", "v"), ("cookie", "b=2"), ("te", "trailers")])
    lines = r.body.decode().splitlines()
    same(lines[0], "GET /seen?a=%%20b 2 %s" % ("https" if cert else "http"))
    for want in ("host: t.example", "cookie: a=1; b=2", "x-n: v"):
        assert want in lines, lines
    assert not any(x.startswith(":") for x in lines), lines


def x_bodies_go_up_whole():
    c = client()
    for n in (0, 1, 16384, 16385, 70000, 3_000_000):
        b = pattern(n)
        # One that declares no length is given it, as a chunked body is over
        # HTTP/1.1 (SPEC L25); an ASGI application reads to the end instead.
        for extra in ([], [("content-length", str(n))]):
            r = c.one("/echo", "POST", body=b, extra=extra)
            same(bytes(r.body), b, n)
            same(r.fields("x-length"), [str(n)], n)


def x_bodies_go_up_side_by_side():
    c = client()
    ids = [c.ask("/echo", "POST", end=False) for _ in range(20)]
    for part in range(5):
        for k, i in enumerate(ids):
            c.send(i, bytes([k]) * 3000, end=part == 4)
    for k, r in enumerate(c.wait(*ids)):
        same(bytes(r.body), bytes([k]) * 15000, k)


def x_a_body_that_is_not_the_length_it_declared():
    c = client()
    for body in (b"y" * 4, b"y" * 6):
        r = c.one("/echo", "POST", body=body, extra=[("content-length", "5")])
        same((r.head, r.reset), (None, 1), len(body))
    same(c.one("/").status, "200")


def x_a_body_over_the_limit():
    c = client()
    r = c.one("/echo", "POST", end=False, extra=[("content-length", str(5 << 20))])
    same(r.status, "413")
    i = c.ask("/echo", "POST", end=False)
    while c.send(i, b"y" * 65536, end=False):
        pass
    same(c.got[i].status, "413")
    same(c.one("/").status, "200")


def x_bodies_come_down_whole():
    c = client()
    for n in (0, 1, 16384, 65535, 65536, 5_000_000):
        same(bytes(c.one("/big?n=%d" % n).body), pattern(n), n)
    for r in c.wait(*[c.ask("/big?n=700000") for _ in range(12)]):
        same(bytes(r.body), pattern(700000))


def x_a_static_file():
    c = client()
    whole = FILE
    a, b = c.wait(c.ask("/files/big.bin"), c.ask("/files/big.bin"))
    same(bytes(a.body), whole)
    same(bytes(b.body), whole)
    same(a.fields("content-length"), [str(len(whole))])
    r = c.one("/files/big.bin", extra=[("if-none-match", a.fields("etag")[0])])
    same((r.status, bytes(r.body)), ("304", b""))
    r = c.one("/files/big.bin", "HEAD")
    same((r.status, r.fields("content-length"), bytes(r.body)), ("200", [str(len(whole))], b""))


def x_a_window_is_kept_to():
    c = client(window=10)
    i, j = c.ask("/big?n=95"), c.ask("/big?n=7")
    same(bytes(c.wait(j)[0].body), pattern(7))
    c.s.settimeout(0.2)
    try:
        while c.read():
            pass
    except TimeoutError:
        pass
    same(bytes(c.got[i].body), pattern(10), "before the window opened")
    c.s.settimeout(5)
    for _ in range(9):
        c.grant(10, i)
    same(bytes(c.wait(i)[0].body), pattern(95))


def x_a_slow_reader_holds_nobody():
    slow, quick = client(), client()
    ids = [slow.ask("/big?n=3000000") for _ in range(4)]
    t = time.time()
    for _ in range(50):
        same(bytes(quick.one("/").body), HELLO)
    assert time.time() - t < 2, time.time() - t
    for r in slow.wait(*ids):
        same(bytes(r.body), pattern(3000000))


def x_a_head():
    r = client().one("/big?n=13", "HEAD")
    same((r.status, r.fields("content-length"), bytes(r.body), r.ended), ("200", ["13"], b"", True))


def x_an_answer_without_a_body():
    c = client()
    r = c.one("/none")
    same((r.status, r.fields("content-length"), bytes(r.body), r.ended), ("204", [], b"", True))
    same(bytes(c.one("/").body), HELLO)


def x_an_exception_costs_its_own_stream():
    c = client()
    a, b = c.wait(c.ask("/raise"), c.ask("/"))
    same((a.status, b.status), ("500", "200"))


def x_a_101_is_no_answer():
    c = client()
    same(c.one("/switch").status, "500")
    same(c.one("/").status, "200")


def x_two_cookies():
    same(client().one("/cookies").fields("set-cookie"), [
        "a=1; Path=/; Expires=Thu, 31 Dec 2037 00:00:00 GMT", "b=2; HttpOnly"])


def x_a_head_over_one_frame():
    c = client()
    same(c.one("/long").fields("x-long"), ["abcdefgh" * 5000])
    same(bytes(c.one("/").body), HELLO)


def x_a_100_continue():
    c = client()
    i = c.ask("/echo", "POST", end=False, extra=[
        ("expect", "100-continue"), ("content-length", "2")])
    while not c.interim:
        assert c.read(), c.over
    same(c.interim, [i])
    c.send(i, b"ok")
    same(bytes(c.wait(i)[0].body), b"ok")


def x_a_client_that_cancels():
    c = client()
    for _ in range(200):
        c.cancel(c.ask("/big?n=2000000"))
    # Those still on a thread count against the connection's 128, so this may
    # be refused for as long as they run, as SPEC C7 and C30 have it.
    r = in_the_end(c, "/")
    same((r.reset, bytes(r.body)), (None, HELLO))


def leave(c, ids, how):
    """The client of requests not yet answered goes."""
    if how == "reset":
        for i in ids:
            c.cancel(i)
    elif how == "half-close":
        c.shut()
    else:
        # With everything it was sent read, or the close is a reset.
        c.s.close()


def told(want, within=5):
    """`/left`'s counts once they read `want`, whoever else is asking."""
    until = time.time() + within
    while (got := bytes(client().one("/left").body).split()) != [b"%d" % n for n in want]:
        if time.time() > until:
            raise AssertionError("waiting, heard, begun, ended: %s, want %s" % (got, want))
        time.sleep(0.05)


def counted():
    return [int(n) for n in bytes(client().one("/left").body).split()]


@only("asgi", "inverted")
def x_an_application_hears_its_client_leave():
    """SPEC L42, and that it may then answer nothing (L46)."""
    for how in ("reset", "close", "half-close"):
        _, heard, *rest = counted()
        c = client()
        same(bytes(c.one("/").body), HELLO)
        ids = [c.ask("/listen") for _ in range(3)]
        told([3, heard, *rest])
        leave(c, ids, how)
        told([0, heard + 3, *rest])
        if how == "reset":
            same(bytes(c.one("/").body), HELLO, "its connection after")
        elif how == "half-close":
            until_closed(c, 2)
            same([(c.got[i].head, c.got[i].reset) for i in ids], [(None, 8)] * 3)
    # Asked and reset in one write: the notice may not overtake the request.
    _, heard, *rest = counted()
    c = client()
    for _ in range(20):
        i = c.c.get_next_available_stream_id()
        c.c.send_headers(i, [(":method", "GET"), (":scheme", c.scheme),
                             (":authority", "t"), (":path", "/listen")], end_stream=True)
        c.c.reset_stream(i, 8)
    c.push()
    told([0, heard + 20, *rest])
    with open(log) as f:
        assert "without sending" not in f.read(), "a departed client was logged as an error"


@only("wsgi", "tls", "asgi", "inverted")
def x_a_stream_that_begins_when_its_client_has_left():
    """It ends at once. Five at a time, on four threads: one that went on
    would keep its thread, and the four would have answered nobody again."""
    for how in ("reset", "close", "half-close"):
        *rest, begun, ended = counted()
        c = client()
        same(bytes(c.one("/").body), HELLO)
        ids = [c.ask("/late") for _ in range(5)]
        time.sleep(0.1)
        leave(c, ids, how)
        told([*rest, begun + 5, ended + 5])


@only("wsgi", "tls", "asgi", "inverted")
def x_a_half_closed_client_gets_its_stream_whole():
    """SPEC A45 over HTTP/2: its end beside the requests, or after the first
    piece. An event stream is a subscription, and ends there."""
    for first in (False, True):
        c = client()
        same(bytes(c.one("/").body), HELLO)
        ids = [c.ask("/pieces") for _ in range(3)]
        events = c.ask("/late")
        while first and not all(c.got[i].body for i in ids):
            assert c.read(), c.over
        c.shut()
        _, took = until_closed(c, 5)
        same([(bytes(c.got[i].body), c.got[i].ended) for i in ids], [(PIECES, True)] * 3, first)
        same((c.got[events].ended, c.got[events].reset), (False, 8), "the event stream")
        assert took < 3, took


@only("asgi", "inverted")
def x_an_application_that_stops_for_it_leaves_no_whole_answer():
    c = client()
    i = c.ask("/pieces?listen")
    while not c.got[i].body:
        assert c.read(), c.over
    c.shut()
    until_closed(c, 5)
    r = c.got[i]
    assert PIECES.startswith(bytes(r.body)) and bytes(r.body) != PIECES, r.body
    # INTERNAL_ERROR, as any answer its application leaves unfinished.
    same((r.ended, r.reset), (False, 2), "a part that ended as the whole")


@only("wsgi", "tls", "asgi", "inverted")
def x_a_client_gone_behind_its_end_is_found():
    """By the next piece it is sent: four streams hold all four threads."""
    *rest, begun, ended = counted()
    c = client()
    for _ in range(4):
        c.ask("/late?text")
    c.shut()
    time.sleep(0.6)
    c.s.close()
    told([*rest, begun + 4, ended + 4])


@only("asgi", "inverted")
def x_and_by_its_reset_when_nothing_is_sent():
    *rest, begun, ended = counted()
    c = client()
    i = c.ask("/silent")
    while not c.got[i].body:
        assert c.read(), c.over
    c.shut()
    time.sleep(0.3)
    told([*rest, begun + 1, ended])
    c.s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    c.s.close()
    told([*rest, begun + 1, ended + 1])


def x_http_1_beside_it():
    s = socket.create_connection((HOST, port), timeout=5)
    if cert:
        s = tls_context(cert, ["http/1.1"]).wrap_socket(s, server_hostname="localhost")
        same(s.selected_alpn_protocol(), "http/1.1")
    for _ in range(3):
        s.sendall(b"GET / HTTP/1.1\r\nHost: t\r\n\r\n")
        d = b""
        while HELLO not in d:
            got = s.recv(4096)
            assert got, d
            d += got
        assert d.startswith(b"HTTP/1.1 200"), d


def x_the_preface_an_octet_at_a_time():
    s = connect(port, cert)

    class Pieces:
        def __getattr__(self, name):
            return getattr(s, name)

        sent = 0

        def sendall(self, data):
            for b in data:
                s.sendall(bytes([b]))
                self.sent += 1
                # The first few each in a read of their own, whatever the load.
                time.sleep(0.05 if self.sent < 5 else 0.0005)

    c = Client(port, sock=Pieces())
    same((bytes(c.one("/").body), c.over), (HELLO, None))


def x_almost_the_preface():
    for text in (b"PRI / HTTP/1.1\r\nHost: t\r\n\r\n", b"PRI * HTTP/2.0\r\n\r\nXX\r\n\r\n"):
        s = connect(port, cert)
        s.sendall(text)
        if cert:
            # Agreed on `h2`, it owes the preface: a GOAWAY of PROTOCOL_ERROR.
            d = b""
            while got := s.recv(4096):
                d += got
            same(d[-17:][3:4] + d[-4:], b"\x07\x00\x00\x00\x01", text)
        else:
            d = s.recv(4096)
            assert d.startswith(b"HTTP/1.1 "), (text, d)


def x_events_as_they_come():
    """An event stream beside another request on its connection."""
    c = client()
    i = c.ask("/events" if asgi else "/hold")
    t = time.time()
    while not c.got[i].body:
        assert c.read(), c.over
    assert time.time() - t < 0.4, "the first event waited %.2f s" % (time.time() - t)
    same(bytes(c.one("/").body), HELLO)
    assert not c.got[i].over, c.got[i]
    if asgi:
        same(bytes(c.wait(i)[0].body).replace(b": flush\n\n", b""),
             b"".join(b"data: %d\n\n" % k for k in range(10)))
        return
    # A hold's heartbeat comes while another stream is answered.
    while bytes(c.got[i].body).count(b": heartbeat") < 2:
        assert c.read(), c.over
    c.cancel(i)
    same(bytes(c.one("/").body), HELLO)
    # HTTP/2 has no upgrade, so a view that approves a WebSocket is told so.
    same(c.one("/ws").status, "426")


# --- ends: each check starts the server it needs -----------------------------


def until_closed(c, within):
    """Read to the connection's end: its GOAWAY's code, and how long it took."""
    t, code = time.time(), None
    c.s.settimeout(within)
    try:
        while c.read():
            code = c.over
    except TimeoutError:
        raise AssertionError("still open after %g s" % within) from None
    except ConnectionResetError:
        raise AssertionError("reset, which can overtake what was sent") from None
    return code, time.time() - t


def threads(*flags, **env):
    return serving("--http2", "--blocking-threads", "4", *flags, **env)


def e_a_drain():
    with threads() as proc:
        idle, busy = client(), client()
        same(bytes(idle.one("/").body), HELLO)
        i = busy.ask("/slow")
        time.sleep(0.2)
        proc.send_signal(signal.SIGTERM)
        time.sleep(0.2)
        # Sent after the GOAWAY, which this client has not read: not run.
        late = busy.ask("/")
        code, took = until_closed(idle, 3)
        assert code == 0 and took < 0.5, ("the idle connection", code, took)
        code, _ = until_closed(busy, 5)
        same((bytes(busy.got[i].body), busy.got[i].ended), (b"slow but whole", True))
        same(busy.got[late].head, None, "a request sent after the GOAWAY")
        same(code, 0, "the busy connection's GOAWAY")
        same(proc.wait(5), 0, "the server's exit")


def e_the_request_cap():
    with threads("--max-keepalive-requests", "5"):
        c = client()
        ids = [c.ask("/") for _ in range(5)]
        same(until_closed(c, 3)[0], 0)
        same([bytes(c.got[i].body) for i in ids], [HELLO] * 5)
    with threads("--max-keepalive-requests", "0"):
        c = client()
        for _ in range(12):
            for r in c.wait(*[c.ask("/") for _ in range(100)]):
                same(bytes(r.body), HELLO)
        same(c.over, None)


def e_an_idle_timeout():
    with threads("--idle-timeout", "1"):
        # An answer that takes as long is not idleness.
        c = client()
        for _ in range(2):
            same(bytes(c.one("/slow").body), b"slow but whole")
        code, took = until_closed(c, 5)
        same(code, 0)
        assert 0.8 < took < 3.5, took


def e_a_half_close():
    with threads() as proc:
        c = client()
        ids = [c.ask("/slow"), c.ask("/"), c.ask("/length", "POST", body=b"y" * 5000)]
        c.shut()
        _, took = until_closed(c, 5)
        same([bytes(c.got[i].body) for i in ids], [b"slow but whole", HELLO, b"5000"])
        assert took < 2, took
        # The end in the same event as the request it follows, and as the
        # preface: the server is stopped while the client does both.
        for warm in (True, False):
            s = connect(port)
            time.sleep(0.1)
            c = Client(port, sock=s) if warm else None
            if warm:
                same(bytes(c.one("/").body), HELLO)
            proc.send_signal(signal.SIGSTOP)
            time.sleep(0.05)
            c = c or Client(port, sock=s)
            i = c.ask("/")
            c.shut()
            time.sleep(0.05)
            proc.send_signal(signal.SIGCONT)
            _, took = until_closed(c, 5)
            same(bytes(c.got[i].body), HELLO, "warm %s" % warm)
            assert took < 1, took
        # Nothing asked, or a request that can no longer end: over at once.
        for half in (True, False):
            c = client()
            same(bytes(c.one("/").body), HELLO)
            if half:
                i = c.ask("/length", "POST", end=False, extra=[("content-length", "100")])
                c.send(i, b"y" * 10, end=False)
            c.shut()
            took = until_closed(c, 5)[1]
            assert took < 1, (half, took)


def e_a_stream_its_half_closed_client_stopped():
    """Its windows are as it left them, and no update can open one. A stream
    that fills its own ends, whether a piece fits it exactly (9 octets each)
    or not; so do an answer, and streams that fill the connection's."""
    with threads("--idle-timeout", "0"):
        for window, path, n in ((10, "/late?text", 4), (18, "/late?text", 4),
                                (10, "/big?n=95", 4), (None, "/firehose", 2)):
            c = client(window=window)
            ids = [c.ask(path) for _ in range(n)]
            c.shut()
            _, took = until_closed(c, 5)
            same([(c.got[i].ended, c.got[i].reset) for i in ids], [(False, 8)] * n, path)
            sent = [len(c.got[i].body) for i in ids]
            same(sum(sent), window * n if window else 65535, path)
            assert took < 2, (path, took)
        # And the four threads that wrote them are back.
        same(bytes(client().one("/").body), HELLO)


def e_a_stalled_upload():
    with threads("--idle-timeout", "0", "--body-timeout", "1"):
        c = client()
        i = c.ask("/length", "POST", end=False, extra=[("content-length", "100")])
        c.send(i, b"y" * 10, end=False)
        t = time.time()
        c.s.settimeout(6)
        c.wait(i)
        took = time.time() - t
        assert c.got[i].over and 0.8 < took < 4.5, (c.got[i], took)
        same(bytes(c.one("/").body), HELLO)


def e_streams_count_as_connections():
    """Each takes a slot of --max-connections, and gives it back (C20)."""
    with threads("--max-connections", "16"):
        c = client()
        ids = [c.ask("/slow") for _ in range(40)]
        c.wait(*ids)
        served = [r for r in map(c.got.get, ids) if r.status == "200"]
        refused = [r for r in map(c.got.get, ids) if r.reset == 7]
        assert len(served) + len(refused) == 40, [r for r in map(c.got.get, ids)]
        assert 10 <= len(served) <= 16, len(served)
        for r in c.wait(*[c.ask("/") for _ in range(10)]):
            same(bytes(r.body), HELLO)


def e_streams_leave_room():
    """A client holding a stream holds its connection's slot too, and streams
    still leave the last slots for requests (C20)."""
    def answered(c, i):
        while not c.got[i].over and not c.got[i].head:
            assert c.read(), c.over
        return c.got[i].status

    with threads("--realtime", "--max-connections", "32"):
        # Twice: what the first lot held is given back when they go.
        for turn in ("first", "second"):
            held = []
            for _ in range(24):
                c = client()
                got = answered(c, i := c.ask("/hold"))
                if got == "200":
                    held.append(c)
                    continue
                # Refused, with nothing else on its connection: closed, as
                # over HTTP/1.1, and not left holding what was kept.
                same((got, c.got[i].fields("retry-after")), ("503", ["5"]))
                until_closed(c, 1)
                same(c.over, 0, "a refused client's GOAWAY")
                c.close()
            same(len(held), 15, "clients holding a stream, the %s time" % turn)
            for _ in range(3):
                x_http_1_beside_it()
                # Two slots, and the last connection's may not be back yet.
                same(in_the_end(client(), "/", 1).status, "200")
            for c in held:
                c.close()
            time.sleep(0.2)
            # A stream that ends by itself is given back by another road.
            r = client().one("/firehose")
            assert r.ended and len(r.body) == 800 * 65536, r
        # And on one connection, one after another: at once they would find no
        # slot to be answered in.
        c = client()
        got = [answered(c, c.ask("/hold")) for _ in range(40)]
        same((got.count("200"), got.count("503")), (29, 11), "streams on one connection")
        same(c.one("/").status, "200")


# --- pressure ----------------------------------------------------------------

LET = 40  # chunks of 64 KB: the client's 64 KB, and what the pipe holds


def hold_back(name, *flags, **k):
    with serving("--http2", *flags, **k):
        c = client(window=65535)
        c.grant(1 << 30)
        big = c.ask("/firehose")
        while len(c.got[big].body) < 65535:
            assert c.read(), c.over
        time.sleep(0.5)
        worst, counts = 0, []
        for _ in range(20):
            t = time.time()
            counts.append(int(bytes(c.one("/wrote").body)))
            worst = max(worst, time.time() - t)
            time.sleep(0.01)
        same(len(c.got[big].body), 65535, "octets past the window")
        assert counts[0] == counts[-1] <= LET, ("chunks written", counts)
        assert worst < 0.25, "a neighbour waited %.3f s" % worst
        c.grant(1 << 29, big)
        r = c.wait(big)[0]
        assert r.ended and bytes(r.body) == bytes(range(256)) * 256 * 800, r
        print("h2_probe: pressure, %s: held after %d chunks, a neighbour's worst %.1f ms"
              % (name, counts[0], worst * 1000), flush=True)


def p_asgi():
    hold_back("asgi", app="h2_app:asgi")


def p_inverted():
    hold_back("inverted", app="h2_app:asgi", M0_INVERTED="1")


def p_wsgi():
    hold_back("wsgi", "--blocking-threads", "4")


# --- off ---------------------------------------------------------------------


def o_the_preface_is_a_bad_request():
    with serving():
        s = connect(port)
        s.sendall(PREFACE)
        d = s.recv(4096)
        assert d.startswith(b"HTTP/1.1 4") or d.startswith(b"HTTP/1.1 5"), d


def o_h2_is_not_chosen():
    with serving(tls=True):
        s = socket.create_connection((HOST, port), timeout=5)
        s = tls_context(CERT).wrap_socket(s, server_hostname="localhost")
        same(s.selected_alpn_protocol(), None)
        s.sendall(b"GET / HTTP/1.1\r\nHost: t\r\n\r\n")
        assert s.recv(4096).startswith(b"HTTP/1.1 200")


# --- the run -----------------------------------------------------------------


def checks(prefix):
    found = [(n[2:].replace("_", " "), f) for n, f in globals().items() if n.startswith(prefix)]
    return [(n, f) for n, f in found if ARM in getattr(f, "arms", (ARM,))
            and (not WANT or any(w in n for w in WANT))]


def run(prefix):
    todo = checks(prefix)
    if not todo:
        fail("no check of the %s arm is named %s" % (ARM, WANT))
    for name, check in todo:
        phase("%s: %s" % (ARM, name))
        t = time.time()
        try:
            check()
        except (AssertionError, OSError, ssl.SSLError) as e:
            fail("%s: %s: %s" % (ARM, name, e or type(e).__name__))
        print("h2_probe: %s: %s (%.1f s)" % (ARM, name, time.time() - t), flush=True)
    return len(todo)


def main(files):
    with open(os.path.join(files, "big.bin"), "wb") as f:
        f.write(FILE)
    phase("%s: the server starts" % ARM)
    if ARM in ("ends", "pressure", "off"):
        n = run({"ends": "e_", "pressure": "p_", "off": "o_"}[ARM])
    else:
        flags = ["--http2", "--max-keepalive-requests", "0", "--static", "/files=" + files]
        env = {"M0_SSE_HEARTBEAT_MS": "200"}
        if ARM in ("wsgi", "inline", "tls"):
            flags += ["--realtime", "--blocking-threads", "0" if ARM == "inline" else "4"]
        if ARM == "inverted":
            env["M0_INVERTED"] = "1"
        app = "h2_app:asgi" if ARM in ("asgi", "inverted") else "h2_app"
        with serving(*flags, app=app, tls=ARM == "tls", **env) as proc:
            n = run("x_")
            phase("%s: the server stops" % ARM)
        if proc.returncode != 0:
            fail("%s: the server exited %s" % (ARM, proc.returncode))
    print("h2_probe: %s OK, %d checks" % (ARM, n))


with tempfile.TemporaryDirectory() as made:
    main(made)
