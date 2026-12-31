#!/usr/bin/env python3
"""Do `--workers N` share a burst of keep-alive connections? (SPEC E16)

Start `m0serve --workers N` on the bare WSGI app, open a burst of keep-alive
connections, ask `/pid` on each while they are all open, and count how many
landed on each worker. A keep-alive load runs at the throughput of the
workers that hold its connections, so a burst that lands 32 to 0 is a
second worker that adds nothing — measured 2026-09-04 on macOS with two
workers, forked or spawned alike (docs/notes/accept-sharing.md).

Three shapes per worker mode, each a list of per-worker counts, largest
first:

    burst N      N connections opened as fast as `connect()` returns
    ramp N       N connections opened 50 ms apart
    burst 8      the small burst, where one accept per wakeup is the whole
                 story

The pass line is the SPEC row's: the largest share of a burst of N is at
most twice the smallest (`--assert`), for every worker mode tried. A
single worker is exempt (there is nothing to share) and refused as a
pass by construction — the probe demands N >= 2.

    python3 scripts/accept_spread.py                      # print the table
    python3 scripts/accept_spread.py --assert             # the gate
    python3 scripts/accept_spread.py --modes fork --bin ./bin/m0serve

`--bin` defaults to `bin/m0serve` relative to the repository, `--app-dir`
to `apps/wsgi_bare`. Ports are taken from `--port` upward, one per mode,
and without `--port` from a free run of them.

`--app-bin PATH` measures a Mojo application on the Mojo host instead
(SPEC E22): the binary is started with `M0_PORT` and `M0_WORKERS`, must
answer `/pid` the same way, and has one worker mode, `fork` — the host
refuses `M0_SPAWN_WORKERS`.

    python3 scripts/accept_spread.py --app-bin /tmp/host_check --modes fork

`--unstarted-gap MS` measures the other half of the rule instead: that a
worker whose loop has not started is handed nothing (review AR). It
starts `m0serve --workers 2` with `M0_TEST_ARM_GAP_MS` holding worker 1
that long after its fork, before its loop starts, and inside the hold
opens a burst of keep-alive connections to worker 0 and asks `/pid` on
each at once. Every answer must come from worker 0, promptly, and at
shutdown worker 0 must report no connection passed. Handed to the held
worker, each answer waited out the hold, and a stop inside it closed them
all unanswered.

    python3 scripts/accept_spread.py --unstarted-gap 3000

`--reaped` measures the third: that a worker the supervisor reaps and does
not replace is handed nothing (review RP). It starts `--workers 2`, kills
worker 1 with SIGKILL once its loop has started -- parked, idle -- and
again as each replacement's loop starts, until the supervisor stops
respawning it (five deaths inside a second of their fork, or the respawn
budget), then opens a burst of keep-alive connections and asks `/pid` on
each at once. Every one must be answered, by worker 0. Before the
supervisor marked the index, the dead worker's page still read parked
with no load, and `pick` handed it about half of every burst, each into a
channel nothing would read again: accepted, and never answered. SIGKILL
because it is the death that leaves the page as the worker last wrote it
and writes no crash report; one mode per `--modes` entry, `--app-bin`
included.

`--reaped` then measures what was handed to such a worker BEFORE it died
(review RB), on a second server per mode, on a free port of its own, with
`M0_TEST_MAX_RESPAWNS=0` so the supervisor gives up on the first death. It
stops worker 1 with SIGSTOP once its loop has started, parked, sends a
burst of keep-alive `/pid` requests, and waits `--queued-wait` for worker
0's answers: what worker 0 handed to the stopped worker is left queued in
that worker's channel. Then it kills worker 1 with SIGKILL, and every
queued connection must read a close, EOF or a reset, within
`--queued-wait` of the kill, so its client can retry. Before the
supervisor closed them, each stayed open and unanswered until the server
stopped. A burst that queued nothing is a failure, the measurement having
measured nothing.

    python3 scripts/accept_spread.py --reaped --modes fork,spawn

`--self-call` measures the fourth: that a connection handed to a worker
stuck in a view is taken back (SPEC E50). It holds three keep-alive
connections, which two workers share two and one, and asks each for a view
that calls its own server and waits for the answer (`/reentrant`). On the
worker holding one, that inner connection is the lighter worker's by the
count, and it was handed to the worker waiting for it: every such request
waited out its client's timeout, 10 s in this view. Each must be answered
within `--self-call-bound`, and at shutdown the workers must report at
least one connection taken back, or the arm met no such hand-off and
measured nothing.

    python3 scripts/accept_spread.py --self-call --modes fork,spawn

`--held` measures the fifth: that a worker whose ASGI application holds its
asyncio loop is passed over (SPEC E51). One keep-alive connection asks an
`async def` view that sleeps synchronously (`/block`), again and again, and
beside it eight connections are opened and each asked `/pid`: none may be
answered by the blocked worker, in the default shape and under
`M0_INVERTED=1`. Once the blocker has gone, a burst must spread within
`--ratio` again. Then the same with `M0_ACCEPT_HELD=0`, where the counts
alone must send at least one of the eight to the blocked worker, or the
arm did not measure the rule.

    python3 scripts/accept_spread.py --held

`--tls CERT KEY` serves every measurement but `--unstarted-gap`,
`--self-call` and `--held` over TLS,
the pair given to the server as `M0_TLS_CERT` and `M0_TLS_KEY`. A
connection is handed over before a byte of it is read, so what changes
hands is a connection whose handshake has not begun: a worker that will
never run leaves its client waiting for a ServerHello, not for an answer.
Each connection makes its handshake in its own thread, and one that times
out there stays open, for the close to be read off its socket.

    python3 scripts/accept_spread.py --reaped --tls cert.pem key.pem

Every server is measured once all its workers have started, which each
announces with its `Accept sharing: worker I of N` line: a worker that
has not started is handed nothing, so a burst sent before then measures
the startup, not the spread.

Each server leads a process group of its own and is stopped with it,
`probelib.stop`'s way: SIGTERM, GRACE_S for the drain, then SIGKILL, and
reaped. A server that never listens is stopped the same way before the
probe exits (it used to be left running in its session), and one that
ignores SIGTERM costs GRACE_S rather than the CI job's cap. The per-mode
logs go to a temporary directory, removed however the probe ends.
"""
import argparse
import collections
import http.client
import os
import re
import select
import signal
import socket
import subprocess
import sys
import tempfile
import time

import threading

from probelib import NotServing, TlsClient, free_port, phase, stamp, stop, wait_healthy

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# SIGTERM to SIGKILL. The probe has closed every connection before it stops a
# server, so the drain has nothing to wait for; this bounds one that hangs.
GRACE_S = 15.0

# Which phase is running, for the crash handler: a traceback names the call
# that raised, never the phase being proven (scripts/phase_stamp_check.py).
stamp("accept_spread: FAIL")

STARTED = "Accept sharing: worker %d of %d passes"
"""What `prepare_loop` prints once a worker's loop has started."""

GAVE_UP = ("reached, not respawning", "rapid crashes detected, stopping respawn")
"""What the supervisor prints when it stops respawning (`_try_respawn`)."""

ASK = b"GET /pid HTTP/1.1\r\nHost: x\r\n\r\n"

TLS = None
"""`--tls`: a `TlsClient`, and its server's environment in `TLS_ENV`."""
TLS_ENV = {}


def dial(port):
    """A connection to the server. Over TLS its handshake is still to come
    (`pid_over`): made here, the first one a stopped worker held would stop
    the burst behind it."""
    s = socket.create_connection(("127.0.0.1", port), 5)
    if TLS:
        s = TLS.ctx.wrap_socket(s, server_hostname="localhost",
                                do_handshake_on_connect=False)
    return s


def send_asks(conns):
    """Every `/pid` request at once, ahead of any answer. Over TLS nothing
    can be sent before the handshake, so `pid_over` sends each its own."""
    if not TLS:
        for c in conns:
            c.sendall(ASK)


INCARNATION = re.compile(r"^\[worker (?:respawn )?(\d+)\] pid=(\d+) starting", re.M)
"""The line each worker prints as it is forked, first or respawned."""


def started_workers(log_path, workers):
    """How many of `workers` have printed their loop's start line."""
    with open(log_path, errors="replace") as log:
        text = log.read()
    return sum(1 for i in range(workers) if STARTED % (i, workers) in text)


def wait_started(p, log_path, workers, timeout=60):
    """Until every worker's loop has started, or fail naming how many had.

    Under `M0_ACCEPT_SHARE=0` (the negative arm) no worker prints the line,
    and nothing is handed to one that has not started because nothing is
    handed at all: a pause stands in, as it did for every mode before."""
    if os.environ.get("M0_ACCEPT_SHARE") == "0":
        time.sleep(0.3)
        return
    deadline = time.monotonic() + timeout
    while started_workers(log_path, workers) < workers:
        if p.poll() is not None or time.monotonic() > deadline:
            stop(p, GRACE_S, group=True)
            raise SystemExit("%d of %d workers started their loops"
                             % (started_workers(log_path, workers), workers))
        time.sleep(0.05)


def start(bin_path, app_dir, port, workers, extra, log, app_bin=None,
          env_extra=None, target=None, spec="bareapp.wsgi"):
    """Start the server and return it once it listens (`target`, a URL,
    once that answers). The caller waits for the workers it needs."""
    env = dict(os.environ, **TLS_ENV, **(env_extra or {}))
    if app_bin:
        cmd = [app_bin]
        env.update(M0_PORT=str(port), M0_WORKERS=str(workers))
    else:
        cmd = [bin_path, spec, "--app-dir", app_dir, "--port", str(port),
               "--workers", str(workers)] + extra
    p = subprocess.Popen(cmd, stdout=log, stderr=subprocess.STDOUT,
                         start_new_session=True, env=env)
    try:
        wait_healthy(target or ("127.0.0.1", port), p, timeout=60)
    except NotServing:
        exited = p.poll()
        stop(p, GRACE_S, group=True)
        if exited is not None:
            raise SystemExit("the server exited %d before it listened" % exited)
        raise SystemExit("the server did not listen on %d within 60 s" % port)
    except BaseException:
        stop(p, GRACE_S, group=True)
        raise
    return p


def stop_server(p):
    stop(p, GRACE_S, group=True)
    time.sleep(0.3)


def pid_over(conn, send=True):
    """The pid `conn` is answered with; `send` unless `send_asks` sent its
    request. Over TLS the handshake and the request are both made here."""
    if TLS:
        conn.do_handshake()
    if send or TLS:
        conn.sendall(ASK)
    data = b""
    while True:
        head, sep, body = data.partition(b"\r\n\r\n")
        if sep:
            length = 0
            for line in head.split(b"\r\n"):
                if line.lower().startswith(b"content-length:"):
                    length = int(line.split(b":", 1)[1])
            if len(body) >= length:
                return body[:length].decode()
        chunk = conn.recv(4096)
        if not chunk:
            raise SystemExit("connection closed before /pid answered")
        data += chunk


def spread(port, n, gap):
    """Open `n` keep-alive connections `gap` s apart, then ask each for
    its worker's pid while all are open. Returns per-worker counts,
    largest first."""
    conns = []
    for _ in range(n):
        conns.append(dial(port))
        if gap:
            time.sleep(gap)
    counts = collections.Counter(pid_over(c) for c in conns)
    for c in conns:
        c.close()
    return sorted(counts.values(), reverse=True)


def unstarted(args, logs):
    """The `--unstarted-gap` measurement: nothing is handed to a worker
    whose loop has not started. Returns a list of failures."""
    port = args.port if args.port is not None else free_port()
    gap_ms = args.unstarted_gap
    log_path = os.path.join(logs, "accept-unstarted.log")
    phase("unstarted: start the server with worker 1 held %d ms" % gap_ms)
    with open(log_path, "w") as log:
        p = start(args.bin, args.app_dir, port, 2, [], log,
                  env_extra={"M0_TEST_ARM_GAP_MS": str(gap_ms)},
                  target="http://127.0.0.1:%d/pid" % port)
    failed = []
    try:
        if started_workers(log_path, 2) != 1:
            stop(p, GRACE_S, group=True)
            raise SystemExit("worker 1 was not held unstarted (%d of 2 loops "
                             "started): M0_TEST_ARM_GAP_MS did not take, and "
                             "this phase would prove nothing" % started_workers(log_path, 2))
        phase("unstarted: a burst of %d while worker 1 is held" % args.n)
        conns = [socket.create_connection(("127.0.0.1", port), 5) for _ in range(args.n)]
        began = time.monotonic()
        for c in conns:
            c.sendall(b"GET /pid HTTP/1.1\r\nHost: x\r\n\r\n")
        # Every request is in while worker 1 is still held, or the phase
        # measures nothing.
        held = started_workers(log_path, 2) == 1
        answers = [None] * len(conns)

        def ask(i):
            conns[i].settimeout(gap_ms / 1000.0 + 10)
            try:
                who = pid_over(conns[i], send=False)
            except (OSError, SystemExit) as exc:
                who = "no answer (%s)" % exc
            answers[i] = (who, time.monotonic() - began)

        askers = [threading.Thread(target=ask, args=(i,)) for i in range(len(conns))]
        for t in askers:
            t.start()
        for t in askers:
            t.join()
        for c in conns:
            c.close()
        pids = sorted({who for who, _ in answers})
        slowest = max(took for _, took in answers)
        print("unstarted: burst %d inside a %d ms hold: answered by %s, slowest %.3f s"
              % (args.n, gap_ms, pids, slowest), flush=True)
        if not held:
            failed.append(("unstarted", "worker 1 started before the burst was "
                           "sent, so it measured nothing: lengthen --unstarted-gap"))
        if len(pids) != 1 or slowest > args.unstarted_bound:
            failed.append(("unstarted", "connections went to the worker that had "
                           "not started: answered by %s, slowest %.3f s (bound %g s)"
                           % (pids, slowest, args.unstarted_bound)))
        phase("unstarted: worker 1 starts, and the server stops")
        wait_started(p, log_path, 2, timeout=gap_ms / 1000.0 + 60)
    finally:
        stop_server(p)
    with open(log_path) as log:
        text = log.read()
    passed = [ln for ln in text.splitlines()
              if ln.startswith("Accept sharing: worker 0 passed ")]
    print("      " + (passed[0].strip() if passed else "(worker 0 printed no summary)"))
    if not passed or not passed[0].startswith("Accept sharing: worker 0 passed 0 "):
        failed.append(("unstarted", "worker 0 did not report passing nothing "
                       "while its sibling was held"))
    return failed


def self_call(args, logs, mode, extra, port):
    """The `--self-call` measurement for one worker mode. Returns a list of
    failures."""
    log_path = os.path.join(logs, "accept-self-call-%s.log" % mode)
    phase("self-call %s: start the server on %d" % (mode, port))
    with open(log_path, "w") as log:
        p = start(args.bin, args.app_dir, port, 2, extra, log)
    wait_started(p, log_path, 2)
    failed = []
    bound = args.self_call_bound
    path = "/reentrant?url=http%%3A%%2F%%2F127.0.0.1%%3A%d" % port
    held = []
    slowest = 0.0
    try:
        phase("self-call %s: hold three connections" % mode)
        for _ in range(3):
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=bound)
            c.request("GET", "/pid")
            c.getresponse().read()
            held.append(c)
        phase("self-call %s: a view that calls its own server, on each" % mode)
        for r in range(args.self_call_rounds):
            for i, c in enumerate(held):
                began = time.monotonic()
                try:
                    c.request("GET", path)
                    got = c.getresponse().read()
                except OSError as exc:
                    got = repr(exc).encode()
                took = time.monotonic() - began
                slowest = max(slowest, took)
                if got != b"reentrant: subview":
                    failed.append((mode, "a view that called its own server on "
                                   "connection %d of 3, round %d, got %r after "
                                   "%.3f s" % (i + 1, r + 1, got, took)))
                    return failed
        print("%-5s self-call: %d answered on each of 3 connections, slowest %.1f ms"
              % (mode, args.self_call_rounds, slowest * 1000), flush=True)
    finally:
        for c in held:
            c.close()
        stop_server(p)
    summary = [ln.strip() for ln in read_log(log_path).splitlines()
               if ln.startswith("Accept sharing:") and "took back" in ln]
    for ln in summary:
        print("      " + ln)
    if sum(int(ln.rsplit(None, 1)[1]) for ln in summary) == 0:
        failed.append((mode, "no connection was taken back, so no self-call "
                       "was handed to the worker making it and this measured "
                       "nothing"))
    return failed


def ask_over(conn, path):
    conn.request("GET", path)
    return conn.getresponse().read().decode()


def held_beside(args, logs, shape, env, port):
    """Eight connections opened beside one that keeps blocking its worker:
    how many each of the two groups got, and the burst after it."""
    log_path = os.path.join(logs, "accept-held-%s-%d.log" % (shape, port))
    with open(log_path, "w") as log:
        p = start(args.bin, os.path.join(REPO, "apps", "asgi_bare"), port, 2, [], log,
                  env_extra=env, spec="bareapp.asgi:application")
    done = threading.Event()
    blocked = []

    def block(conn):
        while not done.is_set():
            ask_over(conn, "/block?ms=%d" % args.held_ms)
            blocked.append(1)

    conns = []
    try:
        wait_started(p, log_path, 2)
        blocker = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
        conns.append(blocker)
        who = ask_over(blocker, "/pid")
        t = threading.Thread(target=block, args=(blocker,))
        t.start()
        # Two whole blocks, so the worker is held or was so lately at every
        # instant from here on.
        until = time.monotonic() + 30
        while len(blocked) < 2 and time.monotonic() < until:
            time.sleep(0.01)
        before = len(blocked)
        beside = []
        for _ in range(8):
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
            conns.append(c)
            beside.append(ask_over(c, "/pid"))
        done.set()
        t.join()
        if before < 2 or len(blocked) <= before:
            raise SystemExit("held %s: the blocker made %d requests before the "
                             "eight and %d in all: it blocked nothing beside them"
                             % (shape, before, len(blocked)))
        for c in conns:
            c.close()
        conns = []
        # Passed over for as long again as it was last held.
        time.sleep(3 * args.held_ms / 1000.0)
        after = spread(port, args.n, 0)
    finally:
        done.set()
        for c in conns:
            c.close()
        stop_server(p)
    return beside.count(who), after


def held(args, logs):
    """The `--held` measurement in both ASGI shapes. Returns a list of
    failures."""
    failed = []
    for shape, env in (("default", {}), ("inverted", {"M0_INVERTED": "1"})):
        phase("held %s: eight connections beside a view that blocks" % shape)
        stuck, after = held_beside(args, logs, shape, env, free_port())
        phase("held %s: the same with the rule off" % shape)
        off, _ = held_beside(args, logs, shape, dict(env, M0_ACCEPT_HELD="0"),
                             free_port())
        print("%-8s held: %d of 8 went to the blocked worker (%d with the rule "
              "off); burst %d after it: %s" % (shape, stuck, off, args.n, after),
              flush=True)
        if stuck:
            failed.append((shape, "%d of 8 connections went to a worker whose "
                           "application held its loop" % stuck))
        if not off:
            failed.append((shape, "with M0_ACCEPT_HELD=0 none went to the "
                           "blocked worker, so this did not measure the rule"))
        if not within(after, args.ratio, 2):
            failed.append((shape, "a burst of %d after the blocker had gone "
                           "landed %s, outside %g:1" % (args.n, after, args.ratio)))
    return failed


def read_log(log_path):
    with open(log_path, errors="replace") as log:
        return log.read()


def incarnations(text, index):
    """The pids worker `index` has run as, in order, from the server's log."""
    return [int(m.group(2)) for m in INCARNATION.finditer(text)
            if int(m.group(1)) == index]


def kill_until_not_respawned(p, log_path, name):
    """SIGKILL worker 1 each time its loop has started, until the supervisor
    says it will not respawn it. Returns the pids killed.

    Only a pid the log names for index 1, never one already killed, and
    only while it is still in the server's process group: a number the
    kernel handed on since is not ours to signal."""
    killed = []
    deadline = time.monotonic() + 90
    while True:
        text = read_log(log_path)
        if any(g in text for g in GAVE_UP):
            return killed
        if p.poll() is not None:
            raise SystemExit("%s: the server exited %d while worker 1 was "
                             "being killed" % (name, p.returncode))
        if time.monotonic() > deadline or len(killed) > 40:
            raise SystemExit("%s: the supervisor was still respawning worker 1 "
                             "after %d deaths" % (name, len(killed)))
        pids = incarnations(text, 1)
        loops = text.count(STARTED % (1, 2))
        if not pids or pids[-1] in killed or loops < len(pids):
            time.sleep(0.01)
            continue
        try:
            if os.getpgid(pids[-1]) != p.pid:
                raise SystemExit("%s: pid %d is not in the server's group"
                                 % (name, pids[-1]))
            os.kill(pids[-1], signal.SIGKILL)
        except ProcessLookupError:
            pass
        killed.append(pids[-1])


def reaped(args, logs, mode, extra, port):
    """The `--reaped` measurement for one worker mode: a worker the
    supervisor reaps and does not replace is handed nothing. Returns a
    list of failures."""
    name = "reaped " + mode + (" tls" if TLS else "")
    log_path = os.path.join(logs, "accept-reaped-%s.log" % mode)
    phase("%s: start the server on %d" % (name, port))
    with open(log_path, "w") as log:
        p = start(args.bin, args.app_dir, port, 2, extra, log, args.app_bin)
    failed = []
    try:
        wait_started(p, log_path, 2)
        phase("%s: kill worker 1 until the supervisor stops respawning it" % name)
        killed = kill_until_not_respawned(p, log_path, name)
        # Each death was after its loop's start line, with nothing sent to
        # the server, so the last one left its page parked with no load.
        text = read_log(log_path)
        worker0 = incarnations(text, 0)
        if len(worker0) != 1:
            raise SystemExit("%s: worker 0 did not stay one process: %s"
                             % (name, worker0))
        phase("%s: a burst of %d with worker 1 gone" % (name, args.n))
        conns = [dial(port) for _ in range(args.n)]
        began = time.monotonic()
        send_asks(conns)
        answers = [None] * len(conns)

        def ask(i):
            conns[i].settimeout(args.reaped_wait)
            try:
                who = pid_over(conns[i], send=False)
            except (OSError, SystemExit):
                who = None
            answers[i] = (who, time.monotonic() - began)

        askers = [threading.Thread(target=ask, args=(i,)) for i in range(len(conns))]
        for t in askers:
            t.start()
        for t in askers:
            t.join()
        for c in conns:
            c.close()
        unanswered = sum(1 for who, _ in answers if who is None)
        pids = sorted({who for who, _ in answers if who is not None})
        print("%s: worker 1 killed %d times, then not respawned; burst %d: "
              "%d answered by %s, %d unanswered within %g s"
              % (name, len(killed), args.n, args.n - unanswered, pids,
                 unanswered, args.reaped_wait), flush=True)
        if unanswered or pids != [str(worker0[0])]:
            failed.append((name, "%d of %d connections were never answered "
                           "(answered by %s; worker 0 is %d): they went to the "
                           "worker the supervisor had reaped"
                           % (unanswered, args.n, pids, worker0[0])))
    finally:
        stop_server(p)
    passed = [ln.strip() for ln in read_log(log_path).splitlines()
              if ln.startswith("Accept sharing: worker 0 passed ")]
    print("      " + (passed[0] if passed else "(worker 0 printed no summary)"))
    return failed


def queued(args, logs, mode, extra):
    """The `--reaped` measurement's second half for one worker mode: what
    was handed to a worker before it died, and was never received, is
    closed once the supervisor gives up on it (review RB). Returns a list
    of failures."""
    name = "queued " + mode + (" tls" if TLS else "")
    port = free_port()
    log_path = os.path.join(logs, "accept-queued-%s.log" % mode)
    phase("%s: start the server on %d, no respawns allowed" % (name, port))
    with open(log_path, "w") as log:
        p = start(args.bin, args.app_dir, port, 2, extra, log, args.app_bin,
                  env_extra={"M0_TEST_MAX_RESPAWNS": "0"})
    failed = []
    victim = None
    conns = []
    try:
        wait_started(p, log_path, 2)
        text = read_log(log_path)
        victim = incarnations(text, 1)[-1]
        worker0 = incarnations(text, 0)[-1]
        if os.getpgid(victim) != p.pid:
            raise SystemExit("%s: pid %d is not in the server's group"
                             % (name, victim))
        for _ in range(3):
            phase("%s: stop worker 1, parked, and send a burst of %d"
                  % (name, args.n))
            os.kill(victim, signal.SIGSTOP)
            conns = [dial(port) for _ in range(args.n)]
            send_asks(conns)
            answers = [None] * len(conns)

            def ask(i):
                conns[i].settimeout(args.queued_wait)
                try:
                    answers[i] = pid_over(conns[i], send=False)
                except socket.timeout:
                    answers[i] = "queued"
                except (OSError, SystemExit):
                    answers[i] = "closed"

            askers = [threading.Thread(target=ask, args=(i,))
                      for i in range(len(conns))]
            for t in askers:
                t.start()
            for t in askers:
                t.join()
            waiting = [i for i, a in enumerate(answers) if a == "queued"]
            kept = sum(1 for a in answers if a == str(worker0))
            if kept != len(conns):
                break
            # The stop landed inside one of worker 1's passes, not in its
            # wait, and a worker inside a pass is rightly handed nothing: 2
            # servers of 105 on a loaded machine (Linux, 2026-12-30, read
            # off the shared page). Let the pass end and stop it again. A
            # parked worker that is handed nothing fails all three.
            for c in conns:
                c.close()
            os.kill(victim, signal.SIGCONT)
            time.sleep(0.2)
        if not waiting or kept + len(waiting) != len(conns):
            failed.append((name, "the burst of %d did not split between worker 0 "
                           "and the stopped worker 1: %d answered by worker 0, "
                           "%d waiting, the rest %s" % (
                               len(conns), kept, len(waiting),
                               sorted(set(a for a in answers
                                          if a not in ("queued", str(worker0)))))))
            return failed
        phase("%s: kill the stopped worker 1 with %d connections queued to it"
              % (name, len(waiting)))
        killed = time.monotonic()
        os.kill(victim, signal.SIGKILL)
        victim = None
        deadline = killed + args.queued_wait
        open_ = {conns[i]: i for i in waiting}
        closed_after = {}
        hung = []
        while open_:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            ready, _, _ = select.select(list(open_), [], [], remaining)
            now = time.monotonic()
            for s in ready:
                i = open_.pop(s)
                try:
                    # The socket's own bytes: over TLS the handshake is
                    # unfinished, and what is asked is whether it was closed.
                    data = socket.socket.recv(s, 4096)
                except OSError:  # a reset is a close
                    data = b""
                if data:
                    hung.append("answered %r" % data[:40])
                else:
                    closed_after[i] = now - killed
        hung += ["open"] * len(open_)
        slowest = max(closed_after.values()) if closed_after else 0.0
        print("%s: burst %d with worker 1 stopped: %d answered by worker 0, %d "
              "queued to worker 1; after its SIGKILL %d closed (slowest %.3f s), "
              "%d not within %g s" % (name, len(conns), kept, len(waiting),
                                      len(closed_after), slowest, len(hung),
                                      args.queued_wait), flush=True)
        if hung:
            failed.append((name, "%d of %d connections queued to the worker the "
                           "supervisor gave up on were not closed within %g s of "
                           "its death (%s)" % (len(hung), len(waiting),
                                               args.queued_wait, hung[0])))
        text = read_log(log_path)
        if not any(g in text for g in GAVE_UP):
            failed.append((name, "the supervisor did not give up on worker 1"))
    finally:
        # A stopped worker would hold the drain until SIGKILL anyway.
        if victim is not None:
            try:
                os.kill(victim, signal.SIGKILL)
            except ProcessLookupError:
                pass
        for c in conns:
            c.close()
        stop_server(p)
    return failed


def within(counts, ratio, workers):
    """True when every worker took a share and the largest is at most
    `ratio` times the smallest."""
    if len(counts) < workers:
        return False
    return counts[0] <= ratio * counts[-1]


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--bin", default=os.path.join(REPO, "bin", "m0serve"))
    ap.add_argument("--app-dir", default=os.path.join(REPO, "apps", "wsgi_bare"))
    ap.add_argument("--app-bin", default=None,
                    help="a Mojo host application to measure instead of m0serve")
    ap.add_argument("--workers", type=int, default=2)
    ap.add_argument("--modes", default="fork,spawn",
                    help="comma-separated: fork, spawn")
    ap.add_argument("--n", type=int, default=32, help="burst and ramp size")
    ap.add_argument("--port", type=int, default=None,
                    help="the first of one port per mode (default: a free run)")
    ap.add_argument("--ratio", type=float, default=2.0,
                    help="largest share may be at most this times the smallest")
    ap.add_argument("--assert", dest="assert_", action="store_true",
                    help="exit 1 unless every mode's burst is within --ratio")
    ap.add_argument("--rounds", type=int, default=1,
                    help="repeat the three shapes this many times per mode")
    ap.add_argument("--extra", default="",
                    help="extra m0serve arguments, space-separated")
    ap.add_argument("--unstarted-gap", type=int, default=0, metavar="MS",
                    help="measure instead that a worker held MS ms before its "
                         "loop starts is handed nothing (m0serve only)")
    ap.add_argument("--unstarted-bound", type=float, default=1.0, metavar="S",
                    help="with --unstarted-gap: the slowest answer allowed")
    ap.add_argument("--expect-handoffs", action="store_true",
                    help="with --assert: each server's shutdown must report "
                         "at least one connection passed between workers, "
                         "so a balanced split is the mechanism, not luck")
    ap.add_argument("--reaped", action="store_true",
                    help="measure instead that a worker the supervisor reaps "
                         "and does not replace is handed nothing")
    ap.add_argument("--reaped-wait", type=float, default=3.0, metavar="S",
                    help="with --reaped: how long each connection waits for "
                         "its answer")
    ap.add_argument("--queued-wait", type=float, default=1.0, metavar="S",
                    help="with --reaped: how long worker 0's answers are "
                         "waited for, and then how long a connection queued "
                         "to the dead worker may stay open after its death")
    ap.add_argument("--self-call", action="store_true",
                    help="measure instead that a view calling its own server "
                         "is answered, whichever worker runs it")
    ap.add_argument("--self-call-rounds", type=int, default=5, metavar="N",
                    help="with --self-call: calls on each held connection")
    ap.add_argument("--self-call-bound", type=float, default=2.0, metavar="S",
                    help="with --self-call: the slowest answer allowed; the "
                         "view itself gives up after 10 s")
    ap.add_argument("--held", action="store_true",
                    help="measure instead that a worker whose ASGI application "
                         "holds its asyncio loop is passed over")
    ap.add_argument("--held-ms", type=int, default=200, metavar="MS",
                    help="with --held: how long the blocking view sleeps")
    ap.add_argument("--tls", nargs=2, metavar=("CERT", "KEY"),
                    help="serve and measure over TLS, the chain verified "
                         "against CERT")
    args = ap.parse_args()
    if args.tls:
        global TLS
        TLS = TlsClient(args.tls[0])
        TLS_ENV.update(M0_TLS_CERT=args.tls[0], M0_TLS_KEY=args.tls[1])
        if args.unstarted_gap > 0:
            raise SystemExit("--unstarted-gap is measured in plain HTTP")
        if args.self_call or args.held:
            raise SystemExit("--self-call and --held are measured in plain HTTP")
    if args.workers < 2:
        raise SystemExit("--workers must be >= 2: one worker has nothing to share")
    extra_common = args.extra.split() if args.extra else []
    modes = {"fork": [], "spawn": ["--spawn-workers"]}
    if args.app_bin:
        modes = {"fork": []}
    chosen = [m.strip() for m in args.modes.split(",") if m.strip()]
    for mode in chosen:
        if mode not in modes:
            raise SystemExit("unknown mode %r" % mode)
    if args.reaped:
        if args.workers != 2:
            raise SystemExit("--reaped measures two workers")
        failed = []
        port = args.port if args.port is not None else free_port(max(1, len(chosen)))
        with tempfile.TemporaryDirectory(prefix="accept-spread-") as logs:
            for mode in chosen:
                failed += reaped(args, logs, mode, modes[mode] + extra_common, port)
                port += 1
                failed += queued(args, logs, mode, modes[mode] + extra_common)
        for mode, why in failed:
            print("accept_spread: %s: %s" % (mode, why))
        if failed:
            sys.exit(1)
        print("accept_spread: a worker the supervisor reaped and did not "
              "replace was handed nothing, and what it had been handed was "
              "closed")
        return
    if args.held:
        if args.workers != 2 or args.app_bin:
            raise SystemExit("--held measures two m0serve workers")
        with tempfile.TemporaryDirectory(prefix="accept-spread-") as logs:
            failed = held(args, logs)
        for shape, why in failed:
            print("accept_spread: held %s: %s" % (shape, why))
        if failed:
            sys.exit(1)
        print("accept_spread: a worker whose application held its loop was "
              "passed over, and shared again once it did not")
        return
    if args.self_call:
        if args.workers != 2 or args.app_bin:
            raise SystemExit("--self-call measures two m0serve workers")
        failed = []
        port = args.port if args.port is not None else free_port(max(1, len(chosen)))
        with tempfile.TemporaryDirectory(prefix="accept-spread-") as logs:
            for mode in chosen:
                failed += self_call(args, logs, mode, modes[mode] + extra_common, port)
                port += 1
        for mode, why in failed:
            print("accept_spread: %s: %s" % (mode, why))
        if failed:
            sys.exit(1)
        print("accept_spread: a view that called its own server was answered "
              "on every connection")
        return
    if args.unstarted_gap > 0:
        if args.app_bin:
            raise SystemExit("--unstarted-gap measures m0serve, not --app-bin")
        with tempfile.TemporaryDirectory(prefix="accept-spread-") as logs:
            failed = unstarted(args, logs)
        for mode, why in failed:
            print("accept_spread: %s: %s" % (mode, why))
        if failed:
            sys.exit(1)
        print("accept_spread: a worker that had not started was handed nothing")
        return
    failed = []
    port = args.port if args.port is not None else free_port(max(1, len(chosen)))
    with tempfile.TemporaryDirectory(prefix="accept-spread-") as logs:
        for mode in chosen:
            log_path = os.path.join(logs, "accept-spread-%s.log" % mode)
            phase("%s: start the server on %d" % (mode, port))
            with open(log_path, "w") as log:
                p = start(args.bin, args.app_dir, port, args.workers,
                          modes[mode] + extra_common, log, args.app_bin)
            wait_started(p, log_path, args.workers)
            try:
                for r in range(args.rounds):
                    phase("%s: round %d of %d" % (mode, r + 1, args.rounds))
                    burst = spread(port, args.n, 0)
                    ramp = spread(port, args.n, 0.05)
                    small = spread(port, 8, 0)
                    ok = within(burst, args.ratio, args.workers)
                    print("%-5s burst %d: %-12s ramp %d @50ms: %-12s burst 8: %-10s %s"
                          % (mode, args.n, burst, args.n, ramp, small,
                             "ok" if ok else "SKEWED"), flush=True)
                    if not ok:
                        failed.append((mode, burst))
            finally:
                # No phase of its own: an exception in flight keeps the
                # round that raised it.
                stop_server(p)
            with open(log_path) as log:
                summary = [ln.strip() for ln in log if ln.startswith("Accept sharing:")
                           and "passed" in ln]
            for ln in summary:
                print("      " + ln)
            handed = sum(int(ln.split("passed ")[1].split()[0]) for ln in summary)
            if args.expect_handoffs and handed == 0:
                failed.append((mode, "no connection was passed between workers"))
            port += 1
    if args.assert_ and failed:
        for mode, burst in failed:
            if isinstance(burst, str):
                print("accept_spread: %s: %s" % (mode, burst))
            else:
                print("accept_spread: %s burst of %d landed %s, outside %g:1"
                      % (mode, args.n, burst, args.ratio))
        sys.exit(1)
    if args.assert_:
        print("accept_spread: every burst of %d within %g:1 across %d workers"
              % (args.n, args.ratio, args.workers))


if __name__ == "__main__":
    main()
