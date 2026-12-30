#!/usr/bin/env python3
"""A connection that closes hands the buffers a large request grew back to
the allocator, for connections on any slot to reuse (SPEC C17).

A slot's receive buffer grows to the largest request it has held, and a
slot is never rebuilt: closing a connection used to CLEAR the buffer, which
keeps its capacity, so every slot that ever took a large upload kept that
memory, of no use to any other slot (review record LF25). 64 concurrent
4 MiB uploads left apps/hello at 431-448 MB resident, against 14 MB after
64 small requests, and each further 64 uploads on other slots added another
386-400 MB.

The memory after one burst cannot be the gate. The allocator keeps what is
freed for reuse rather than handing it back to the system -- with the fix,
283-309 MB stayed resident after the same burst -- so the probe asks the
question that tells the two apart: can connections on OTHER slots reuse
what the first ones grew?

  1. 64 keep-alive connections each upload 4 MiB less one byte and stop.
     The server's footprint must rise by at least `GREW`: the control that
     the buffers really grew, so a server that refused the bodies cannot
     pass with nothing to keep. What it rose by is what one round of uploads
     costs this server, on this allocator. Measured BEFORE the last byte,
     because a grown buffer goes back once its request is answered (C29):
     measured after the answers, a runner that took the uploads one after
     another had grown 41 MB in all and failed the control.
  2. The last bytes go, each is answered 200, they close, and the server
     closes their slots.
  3. `ROUNDS` times: 64 idle connections take every slot used so far (the
     pool hands out the lowest free slot), each after one small keep-alive
     request, so the idle timeout holds them rather than the header
     timeout; and 64 more 4 MiB uploads, held a byte short in the same way,
     land on slots never used, then close.
  4. The footprint above the start may never exceed `LIMIT` times what the
     first round cost.

usage: slot_buffer_probe.py SERVER_BINARY PORT [LOG]
  starts SERVER_BINARY (apps/hello) itself, since it reads that process's
  footprint; see `poe smoke-slot-buffers`
"""

import os
import resource
import socket
import sys
import threading
import time

from probelib import fail, footprint_kb, phase, server, stamp

stamp("slot_buffer_probe: FAIL")

BIN = sys.argv[1]
PORT = int(sys.argv[2])
LOG = sys.argv[3] if len(sys.argv) > 3 else None
HOST = "127.0.0.1"

CONNS = 64
BODY = 4 * 1024 * 1024  # the default body cap, which the server accepts
ROUNDS = 3
# The first round's buffers must show: 64 bodies of 4 MiB held a byte short
# are 256 MiB of receive buffers; half of that is a control no real growth
# misses.
GREW = 128 * 1024
# Measured on macOS, in the footprint, as multiples of one round's cost:
# 1.12-1.40 with the buffers handed back (1.40 is where an eight-round run
# levelled off), 3.62-3.88 after three rounds with them kept. 2.5 leaves
# either side room for an allocator that behaves otherwise.
LIMIT = 2.5
# Time for the loop to close the slots whose clients closed, and to settle.
SETTLE = 1.5


def read_response(sock):
    """The status line of one response, read whole by its Content-Length."""
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = sock.recv(65536)
        if not chunk:
            raise ConnectionError("closed before the response head: %r" % buf[:200])
        buf += chunk
    head, rest = buf.split(b"\r\n\r\n", 1)
    length = 0
    for line in head.split(b"\r\n")[1:]:
        name, _, value = line.partition(b":")
        if name.strip().lower() == b"content-length":
            length = int(value.strip())
    while len(rest) < length:
        chunk = sock.recv(65536)
        if not chunk:
            raise ConnectionError("closed inside the response body")
        rest += chunk
    return head.split(b"\r\n", 1)[0].decode("latin-1")


def on_each(socks, what, act):
    """`act(i)` for every socket at once, each on a thread of its own."""
    errors = []

    def one(i):
        try:
            act(i)
        except Exception as e:  # reported below, under the phase that ran it
            errors.append(repr(e))

    threads = [threading.Thread(target=one, args=(i,)) for i in range(len(socks))]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    if errors:
        fail("%d of %d uploads failed %s: %s" % (len(errors), len(socks), what, errors[0]))


def upload_round(socks, pid):
    """One 4 MiB POST on each socket, every one of them held a byte short
    until all are; then the last bytes, and each answered 200. Returns the
    server's footprint while they were held, every buffer full at once."""
    head = ("POST /upload HTTP/1.1\r\nHost: x\r\nContent-Type: application/octet-stream\r\n"
            "Content-Length: %d\r\n\r\n" % BODY).encode()
    statuses = [None] * len(socks)
    on_each(socks, "sending", lambda i: socks[i].sendall(head + b"x" * (BODY - 1)))
    # What was sent last is still in the sockets when `sendall` returns: the
    # footprint is read once the server has stopped taking it in.
    held, before = footprint_kb(pid), -1
    while held - before > 1024:
        time.sleep(0.25)
        before, held = held, footprint_kb(pid)

    def finish(i):
        socks[i].sendall(b"x")
        statuses[i] = read_response(socks[i])

    on_each(socks, "finishing", finish)
    refused = [s for s in statuses if " 200 " not in (s or "") + " "]
    if refused:
        fail("%d of %d uploads were not answered 200: %r" % (len(refused), len(socks), refused[0]))
    return held


def connect_all():
    return [socket.create_connection((HOST, PORT), timeout=60) for _ in range(CONNS)]


def hold_all():
    """64 connections that each complete one small keep-alive request and
    then sit idle. A connection that sent nothing would be closed by the
    header timeout (10 s) and give its slot back mid-run, which a slow
    runner reaches; after a request it waits out the idle timeout (60 s)."""
    socks = connect_all()
    for s in socks:
        s.sendall(b"GET /health HTTP/1.1\r\nHost: x\r\n\r\n")
        status = read_response(s)
        if " 200 " not in status + " ":
            fail("an idle connection's request was answered %r" % status)
    return socks


def close_all(socks):
    for s in socks:
        s.close()


def main():
    # 64 x (ROUNDS + 1) sockets at the end, on both sides: past macOS's
    # default soft limit of 256. The server inherits the raised one.
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    want = 4096 if hard == resource.RLIM_INFINITY else min(4096, hard)
    if soft != resource.RLIM_INFINITY and soft < want:
        resource.setrlimit(resource.RLIMIT_NOFILE, (want, hard))

    env = dict(os.environ, M0_PORT=str(PORT), M0_HOST=HOST)
    phase("the server starting")
    with server([BIN], "http://%s:%d/health" % (HOST, PORT), log=LOG, env=env) as proc:
        time.sleep(0.5)
        start = footprint_kb(proc.pid)

        phase("the first round, held open")
        first = connect_all()
        one_round = upload_round(first, proc.pid) - start
        if one_round < GREW:
            fail("64 held 4 MiB uploads grew the footprint by %d KB, under the %d KB control: the "
                 "buffers this probe is about never grew" % (one_round, GREW))

        phase("the first round's connections closing")
        close_all(first)
        time.sleep(SETTLE)
        after = [footprint_kb(proc.pid)]

        holders = []
        for r in range(ROUNDS):
            phase("idle connections taking every slot used before round %d" % (r + 2))
            holders += hold_all()
            phase("round %d, on slots never used" % (r + 2))
            fresh = connect_all()
            upload_round(fresh, proc.pid)
            close_all(fresh)
            time.sleep(SETTLE)
            after.append(footprint_kb(proc.pid))
        close_all(holders)

    worst = max(after) - start
    print("slot buffers: footprint %d KB at start; one round of 64 held 4 MiB uploads cost "
          "%d KB; after it and %d more on fresh slots: %s KB"
          % (start, one_round, ROUNDS, ", ".join(str(a) for a in after)))
    print("footprint_rounds_ratio %.2f" % (worst / one_round))
    if worst > LIMIT * one_round:
        fail("uploads on fresh slots took the footprint %d KB above the start, %.1f times "
             "what one round cost (limit %.1f): the slots that closed kept their buffers"
             % (worst, worst / one_round, LIMIT))
    print("slot_buffer_probe: OK")


main()
