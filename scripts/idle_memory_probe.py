#!/usr/bin/env python3
"""What a connection that waits costs the server, in memory (SPEC C29).

A connection has a receive buffer while part of a request is in it, and an
encoding buffer while a response is going out. Waiting, it has neither. It
kept both from its accept on, and a staging buffer beside them: about 10 KiB
for a keep-alive connection between requests.

A fresh server for each state, `CONNS` connections in it, and the growth of
the server's footprint over a warmed-up server with none:

  silent   connected, nothing sent
  used     one keep-alive request answered, idle since
  hold     an SSE hold (`M0-Hold: stream`) whose head has been read
  partial  half a request's head sent, the rest never: the control. Each of
           these does need its buffer, so a probe that cannot see one, or a
           server that refused the connections, fails here.

usage: idle_memory_probe.py SERVER_BINARY PORT APPDIR LOG
  starts SERVER_BINARY (m0serve) itself on apps/wsgi_bare, since it reads
  that process's footprint; see `poe smoke-idle-memory`
"""

import os
import resource
import socket
import sys
import time

from probelib import fail, footprint_kb, phase, server, stamp

stamp("idle_memory_probe: FAIL")

BIN, PORT, APPDIR, LOG = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
HOST = "127.0.0.1"

# Under the default 1024 connections, less the slots kept from streams.
CONNS = 900
# KiB a connection. Before the change these read 6 to 10 on Linux.
LIMIT = 1.0
# A partial head's buffer is 4 KiB, of which the head touches one page.
CONTROL = 3.0

HEAD = b"GET %s HTTP/1.1\r\nHost: x\r\nUser-Agent: idle-memory-probe\r\nAccept: */*\r\n"
SENT = {
    "silent": b"",
    "used": HEAD % b"/" + b"\r\n",
    "hold": HEAD % b"/stream-hold" + b"\r\n",
    "partial": HEAD % b"/",
}


def grown(state):
    """KiB a connection in `state` adds to a fresh server."""
    phase("the server starting, for the %s state" % state)
    argv = [BIN, "bareapp.wsgi:application", "--realtime", "--host", HOST, "--port", str(PORT)]
    held = []
    with server(argv, (HOST, PORT), log=LOG, cwd=APPDIR) as proc:
        for _ in range(64):
            with socket.create_connection((HOST, PORT), timeout=10) as s:
                s.sendall(SENT["used"])
                s.recv(65536)
        time.sleep(0.5)
        before = footprint_kb(proc.pid)
        phase("opening %d %s connections" % (CONNS, state))
        try:
            for i in range(CONNS):
                s = socket.create_connection((HOST, PORT), timeout=10)
                held.append(s)
                if SENT[state]:
                    s.sendall(SENT[state])
                if state in ("used", "hold"):
                    head = s.recv(65536)
                    if not head.startswith(b"HTTP/1.1 200"):
                        fail("connection %d was answered %r" % (i, head[:80]))
            time.sleep(0.5)
            after = footprint_kb(proc.pid)
            phase("the %s connections still held" % state)
            # Still there, every one: a server that dropped them holds nothing.
            for i, s in enumerate(held):
                s.setblocking(False)
                try:
                    if s.recv(65536) == b"":
                        fail("the server closed connection %d" % i)
                except BlockingIOError:
                    pass
        finally:
            for s in held:
                s.close()
    return (after - before) / CONNS


def main():
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    want = 4096 if hard == resource.RLIM_INFINITY else min(4096, hard)
    if soft != resource.RLIM_INFINITY and soft < want:
        resource.setrlimit(resource.RLIMIT_NOFILE, (want, hard))

    kib = {state: grown(state) for state in SENT}
    for state, value in kib.items():
        print("idle_%s_kib_per_conn %.2f" % (state, value))
    if kib["partial"] < CONTROL:
        fail("the control saw %.2f KiB for a connection holding half a head, want %.1f or more: "
             "this probe cannot see a buffer" % (kib["partial"], CONTROL))
    for state in ("silent", "used", "hold"):
        if kib[state] > LIMIT:
            fail("a %s connection holds %.2f KiB, want %.1f or less: it kept a buffer while it "
                 "waited" % (state, kib[state], LIMIT))
    print("idle_memory_probe OK: %d connections" % CONNS)


main()
