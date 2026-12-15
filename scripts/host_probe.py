"""Drive `apps/host_check` on the wire for `poe smoke-host` (SPEC E21, E23).

    host_probe.py streams PORT N SECONDS WORKERS
        open N streams, retrying until they span WORKERS workers, hold them
        SECONDS, and require every one to carry every beat: ids contiguous
        from its first, no repeats, and at least half the beats the period
        allows
    host_probe.py hold PORT FLAG N WORKERS
        hold N streams spanning WORKERS workers; touch FLAG once each has a
        beat; exit 0 once the server has ended every one (the drain)
    host_probe.py respawn PORT N WORKERS
        hold N streams spanning WORKERS workers for a few seconds, SIGKILL
        the producer's process (the pid its beats name: worker 0, the tick
        owner), and require the streams STILL HELD on the sibling to beat
        again within a bound, from the respawned producer, with an id above
        the last one they saw
    host_probe.py placement PORT K SECONDS
        hold K connections each looping `GET /slow?ms=200` for SECONDS
        while sampling `GET /health` 24 times at random gaps, and print
        the worst sample, the second-worst, and where the worst one spent
        its time; the caller says what they mean (under a pool the
        second-worst must stay small, on the bare loop it must not -- the
        negative arm)
    host_probe.py isolation PORT LOOPS
        keep-alive connections spanning LOOPS loops of ONE process
        (`M0_THREADS`), five `GET /instance` on each: every answer names
        the same pid, and each loop's handler has counted exactly its own
        requests -- 1..n with no gap and no repeat -- so the loops are
        threads and their handlers are N distinct instances
    host_probe.py inflight PORT FLAG LOOPS MS
        one connection on each of LOOPS loops, a `GET /slow?ms=MS` written
        on every one at once; touch FLAG; exit 0 once every one has been
        answered 200 (the caller signals the server while they spin)

Each prints one summary line and exits 0, or exits 1 naming the phase and
the first assertion that failed. Stdlib only.

`--tls CERT`, anywhere after the command, speaks TLS on every connection,
verified against CERT (`poe smoke-host-tls`). A held stream counts as ended
only when the server says so: over TLS that is a close_notify, and a bare
FIN fails the drain as a cut stream does.

The placement phase's 24 samples are `sim_loop_probe.py`'s arithmetic: a
sample lands too late to see a 200 ms spin with probability about 0.68,
so 24 at random phases miss it about once in 10,000 runs. The line is
`ramp_probe.py`'s, whose docstring says why a gate reads the second-worst
(a shared macOS runner stalls a single sample for 80 to 190 ms; a request
waiting on the pool is slow on many) and what the connect and request
figures separate:

    worst_health_ms=3 second_health_ms=1 worst_connect_ms=0 worst_request_ms=2 slow_requests=40

Every beat names the pid that produced it, and one run must see exactly
one: the loop's redelivery filter keeps the newer of two racing ids, so a
producer in every worker repeats no id a stream can see.

"Spanning" is the point of all three. A producer that publishes to worker
0's channel alone passes every frame count while every stream happens to
sit on worker 0, so a run that could not put a stream on each worker fails
as vacuous rather than passing.

The respawn phase asserts on the ALREADY-HELD sibling stream, never on a
fresh one. The loop drops any frame whose id is not above the slot's
last-seen id, so a respawned producer that numbers from a per-process
counter restarts at 1 and every stream held before the kill goes silent
for exactly the pre-kill uptime (measured: 4.21 s of silence after 41
beats over 4 s), while a stream opened after the respawn beats at once.
The pre-kill hold is longer than the post-kill bound for that reason: the
broken host's silence is the hold plus the respawn, and cannot fit.
"""

from __future__ import annotations

import http.client
import json
import socket
import ssl
import sys
import threading
import time

from probelib import fail, phase, placement_line, sse_events, stamp

PERIOD_S = 0.1

stamp("host_probe: FAIL", fail="host_probe: FAIL: {phase}: {msg}", stream=sys.stderr)

TLS: ssl.SSLContext | None = None


class _TlsConnection(http.client.HTTPSConnection):
    """`HTTPSConnection` on a socket whose end is the server's close_notify:
    a bare FIN raises, where the default reads it as an end."""

    def connect(self) -> None:
        http.client.HTTPConnection.connect(self)
        self.sock = TLS.wrap_socket(
            self.sock, server_hostname="localhost", suppress_ragged_eofs=False
        )


def connection(port: int, timeout: float = 60) -> http.client.HTTPConnection:
    """A connection to the server, over TLS under `--tls`."""
    cls = _TlsConnection if TLS else http.client.HTTPConnection
    return cls("127.0.0.1", port, timeout=timeout)


class Stream:
    """One held `/events` stream; a reader thread collects the beat ids."""

    def __init__(self, port: int):
        self.conn = connection(port)
        self.conn.request("GET", "/events", headers={"Accept": "text/event-stream"})
        self.sock = self.conn.sock
        self.resp = self.conn.getresponse()
        if self.resp.status != 200:
            fail(f"the stream did not open: HTTP {self.resp.status}")
        self.worker = self.resp.getheader("x-worker")
        self.ids: list[int] = []
        self.pids: set[int] = set()
        self.ended = False
        self.lock = threading.Lock()
        self.thread = threading.Thread(target=self._read, daemon=True)
        self.thread.start()

    def _read(self) -> None:
        # Through the response, whose readline decodes a chunked body; a
        # read that fails ends the stream without calling it ended.
        try:
            for ev in sse_events(self.resp):
                if ev.event == "beat" and ev.id is not None:
                    pid = None if ev.data is None else json.loads(ev.data).get("pid")
                    with self.lock:
                        self.ids.append(int(ev.id))
                        self.pids.add(pid)
        except (OSError, ValueError, http.client.HTTPException):
            return
        self.ended = True

    def snapshot(self) -> list[int]:
        with self.lock:
            return list(self.ids)

    def close(self) -> None:
        try:
            self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        self.thread.join(timeout=5)
        self.conn.close()


def spread(port: int, n: int, workers: int) -> list[Stream]:
    streams: list[Stream] = []
    for _ in range(4 * n):
        streams.append(Stream(port))
        if len(streams) >= n and len({s.worker for s in streams}) >= workers:
            break
    got = sorted({s.worker for s in streams})
    if len(got) < workers:
        fail(
            f"{len(streams)} streams landed on workers {got}, not {workers} of them"
            " -- accept sharing did not spread them, so nothing here would be proven"
        )
    return streams


def check_beats(s: Stream, ids: list[int], seconds: float) -> None:
    if not ids:
        fail(f"a stream on worker {s.worker} carried no beats in {seconds} s")
    repeats = len(ids) - len(set(ids))
    if repeats:
        fail(
            f"a stream on worker {s.worker} carried {repeats} repeated beat ids"
            " -- more than one producer is publishing"
        )
    gaps = [(a, b) for a, b in zip(ids, ids[1:]) if b != a + 1]
    if gaps:
        fail(f"a stream on worker {s.worker} skipped beats, first gap {gaps[0]}")
    if len(ids) < 0.5 * seconds / PERIOD_S:
        fail(
            f"a stream on worker {s.worker} carried {len(ids)} beats in {seconds} s"
            f" at {1 / PERIOD_S:.0f} Hz -- the producer does not reach this worker's channel"
        )


def streams(port: int, n: int, seconds: float, workers: int) -> None:
    phase("streams spanning the workers")
    held = spread(port, n, workers)
    phase("every stream gets every beat")
    time.sleep(seconds)
    snaps = [(s, s.snapshot()) for s in held]
    for s, ids in snaps:
        check_beats(s, ids, seconds)
    tops = [ids[-1] for _, ids in snaps]
    if max(tops) - min(tops) > 3:
        fail(f"the streams are at different beats: {tops}")
    for s in held:
        s.close()
    # The loop keeps the newer of two racing ids, so a second producer in
    # lockstep with the first repeats no id on the wire. Its pid gives it
    # away: every beat names the process that produced it. Read after the
    # close, which joined the readers that write it.
    producers = set().union(*(s.pids for s in held))
    if len(producers) != 1:
        fail(
            f"beats came from {len(producers)} processes {sorted(producers)}"
            " -- a producer runs in more than one worker"
        )
    print(
        "workers=%d streams=%d min_beats=%d"
        % (len({s.worker for s in held}), len(held), min(len(ids) for _, ids in snaps))
    )


def hold(port: int, flag: str, n: int, workers: int) -> None:
    phase("holding streams for the drain")
    held = spread(port, n, workers)
    end = time.perf_counter() + 5
    while time.perf_counter() < end and not all(s.snapshot() for s in held):
        time.sleep(0.02)
    if not all(s.snapshot() for s in held):
        fail("a held stream got no beat within 5 s")
    with open(flag, "w") as fh:
        fh.write("holding\n")
    phase("waiting for the drain to end every stream")
    for s in held:
        s.thread.join(timeout=15)
    ended = sum(1 for s in held if s.ended)
    if ended != len(held):
        fail(f"the drain ended {ended} of {len(held)} held streams within 15 s")
    print("ended=%d workers=%d" % (ended, len({s.worker for s in held})))


PRE_KILL_S = 4.0
"""How long the streams are held before the producer's worker is killed.
Longer than `POST_KILL_BOUND_S` on purpose: see the module docstring."""

POST_KILL_BOUND_S = 2.0
"""How long a held sibling stream may go without a beat after the kill:
the supervisor's reap and fork, the worker's startup and one period, with
room for a loaded runner. Twenty periods."""


def respawn(port: int, n: int, workers: int) -> None:
    import os
    import signal

    phase("streams spanning the workers")
    held = spread(port, n, workers)
    end = time.perf_counter() + 5
    while time.perf_counter() < end and not all(s.snapshot() for s in held):
        time.sleep(0.02)
    if not all(s.snapshot() for s in held):
        fail("a held stream got no beat within 5 s")
    phase("holding streams before the kill")
    time.sleep(PRE_KILL_S)
    siblings = [s for s in held if s.worker != "0"]
    if not siblings:
        fail("no held stream sits on a sibling of worker 0, so nothing here would be proven")
    producers = set().union(*(s.pids for s in held))
    if len(producers) != 1:
        fail(f"beats came from {len(producers)} processes {sorted(producers)}")
    producer_pid = producers.pop()
    before = {id(s): s.snapshot() for s in siblings}
    phase("killing the producer's worker")
    os.kill(producer_pid, signal.SIGKILL)
    t_kill = time.perf_counter()
    phase("a beat on the already-held sibling streams after the respawn")
    deadline = t_kill + POST_KILL_BOUND_S
    silence = {}
    while time.perf_counter() < deadline and len(silence) < len(siblings):
        for s in siblings:
            if id(s) in silence:
                continue
            ids = s.snapshot()
            if len(ids) > len(before[id(s)]):
                silence[id(s)] = time.perf_counter() - t_kill
        time.sleep(0.01)
    for s in siblings:
        if id(s) not in silence:
            ids = before[id(s)]
            fail(
                f"a stream held on worker {s.worker} through the kill carried no beat"
                f" in the {POST_KILL_BOUND_S} s after it (last id {ids[-1]}, {len(ids)}"
                f" beats before) -- the respawned producer's ids are below what the"
                f" stream has seen, so the loop drops them"
            )
        ids = s.snapshot()
        last_before = before[id(s)][-1]
        first_after = ids[len(before[id(s)])]
        if first_after <= last_before:
            fail(f"a sibling stream saw id {first_after} after id {last_before}")
        if s.ended:
            fail(f"a stream held on worker {s.worker} was ended by the kill of worker 0")
    with_new = set().union(*(s.pids for s in siblings))
    if with_new == {producer_pid}:
        fail("the beats after the kill still name the killed pid")
    for s in held:
        s.close()
    print(
        "workers=%d held=%d siblings=%d silence_ms=%d pre_kill_beats=%d"
        % (
            len({s.worker for s in held}), len(held), len(siblings),
            int(1000 * max(silence.values())),
            min(len(v) for v in before.values()),
        )
    )


PLACEMENT_SAMPLES = 24
SLOW_MS = 200


def _slow_loop(port: int, until: float, counts: list) -> None:
    conn = connection(port)
    n = 0
    while time.perf_counter() < until:
        conn.request("GET", "/slow?ms=%d" % SLOW_MS)
        resp = conn.getresponse()
        resp.read()
        if resp.status != 200:
            fail("a /slow request answered HTTP %d" % resp.status)
        n += 1
    conn.close()
    counts.append(n)


def placement(port: int, k: int, seconds: float) -> None:
    import random

    phase("holding %d connections on /slow" % k)
    until = time.perf_counter() + seconds
    counts: list = []
    loaders = [
        threading.Thread(target=_slow_loop, args=(port, until, counts), daemon=True)
        for _ in range(k)
    ]
    for t in loaders:
        t.start()
    time.sleep(0.3)
    phase("sampling /health under the load")
    samples: list = []
    for _ in range(PLACEMENT_SAMPLES):
        conn = connection(port, 30)
        t0 = time.perf_counter()
        try:
            conn.connect()
            t1 = time.perf_counter()
            conn.request("GET", "/health")
            resp = conn.getresponse()
            resp.read()
            t2 = time.perf_counter()
        finally:
            conn.close()
        if resp.status != 200:
            fail("/health answered HTTP %d under the load" % resp.status)
        # The total ends where it always did, after the close.
        total = (time.perf_counter() - t0) * 1000.0
        samples.append((total, (t1 - t0) * 1000.0, (t2 - t1) * 1000.0))
        time.sleep(random.uniform(0.05, 0.3))
    for t in loaders:
        t.join(timeout=seconds + 30)
    if len(counts) != k or min(counts) == 0:
        fail("the slow connections did not all serve: %r" % counts)
    print(placement_line(samples, "health", sum(counts)))


class Conn:
    """One keep-alive connection, and the loop `/instance` says it is on."""

    def __init__(self, port: int):
        self.conn = connection(port)
        self.answers: list[dict] = []
        self.worker = self.instance()["worker"]

    def instance(self) -> dict:
        self.conn.request("GET", "/instance")
        resp = self.conn.getresponse()
        body = resp.read()
        if resp.status != 200:
            fail(f"/instance answered HTTP {resp.status}")
        got = json.loads(body)
        if str(got["worker"]) != resp.getheader("x-worker"):
            fail(f"/instance's body and its x-worker header disagree: {got}")
        self.answers.append(got)
        return got


def spread_conns(port: int, loops: int) -> list[Conn]:
    conns: list[Conn] = []
    for _ in range(8 * loops):
        conns.append(Conn(port))
        if len({c.worker for c in conns}) >= loops:
            break
    got = sorted({c.worker for c in conns})
    if len(got) < loops:
        fail(
            f"{len(conns)} connections landed on loops {got}, not {loops} of them"
            " -- nothing here would be proven"
        )
    return conns


def isolation(port: int, loops: int) -> None:
    phase("connections spanning the loops")
    conns = spread_conns(port, loops)
    phase("each loop's handler counts its own requests")
    for _ in range(4):
        for c in conns:
            if c.instance()["worker"] != c.worker:
                fail("a keep-alive connection changed loops between requests")
    answers = [a for c in conns for a in c.answers]
    pids = {a["pid"] for a in answers}
    if len(pids) != 1:
        fail(f"the loops answered from {len(pids)} processes {sorted(pids)}, not threads of one")
    for w in sorted({a["worker"] for a in answers}):
        hits = sorted(a["hits"] for a in answers if a["worker"] == w)
        if hits != list(range(1, len(hits) + 1)):
            fail(
                f"loop {w}'s handler counted {hits} for its {len(hits)} requests"
                " -- its state is not its own"
            )
    for c in conns:
        c.conn.close()
    print("loops=%d pid=%d requests=%d" % (len({c.worker for c in conns}), pids.pop(), len(answers)))


def inflight(port: int, flag: str, loops: int, ms: int) -> None:
    phase("one connection on each loop")
    by_loop: dict = {}
    for c in spread_conns(port, loops):
        if c.worker in by_loop:
            c.conn.close()
        else:
            by_loop[c.worker] = c
    phase("a slow request in flight on every loop")
    for c in by_loop.values():
        c.conn.request("GET", "/slow?ms=%d" % ms)
    time.sleep(0.2)
    with open(flag, "w") as fh:
        fh.write("in flight\n")
    phase("every in-flight request is answered through the drain")
    for w, c in sorted(by_loop.items()):
        try:
            resp = c.conn.getresponse()
            body = resp.read()
        except (OSError, http.client.HTTPException) as exc:
            fail(f"the request in flight on loop {w} was dropped by the drain: {exc!r}")
        if resp.status != 200 or json.loads(body).get("ms") != ms:
            fail(f"the request in flight on loop {w} answered HTTP {resp.status} {body!r}")
    print("answered=%d loops=%d" % (len(by_loop), loops))


def main() -> None:
    global TLS
    a = list(sys.argv)
    if "--tls" in a:
        i = a.index("--tls")
        TLS = ssl.create_default_context(cafile=a[i + 1])
        del a[i:i + 2]
    if len(a) == 5 and a[1] == "placement":
        placement(int(a[2]), int(a[3]), float(a[4]))
    elif len(a) == 6 and a[1] == "streams":
        streams(int(a[2]), int(a[3]), float(a[4]), int(a[5]))
    elif len(a) == 6 and a[1] == "hold":
        hold(int(a[2]), a[3], int(a[4]), int(a[5]))
    elif len(a) == 4 and a[1] == "isolation":
        isolation(int(a[2]), int(a[3]))
    elif len(a) == 6 and a[1] == "inflight":
        inflight(int(a[2]), a[3], int(a[4]), int(a[5]))
    elif len(a) == 5 and a[1] == "respawn":
        respawn(int(a[2]), int(a[3]), int(a[4]))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
