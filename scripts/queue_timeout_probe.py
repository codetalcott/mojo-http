#!/usr/bin/env python3
"""A request that has waited too long for a handler thread is answered 503,
and the rest are served at the rate they always were (SPEC E49).

One handler thread on a view that spins for `SPIN` ms, offered three times
what it completes, each request on a connection of its own:

  overload   with --queue-timeout: every request is answered 200 or 503.
             The 503s carry Retry-After, their connections serve another
             request, /__metrics counts them and the application never saw
             one; the thread stays busy; and once the queue has stood for
             the timeout, those served have waited a fraction of it.
  burst      32 requests at once for a view that sleeps, on eight threads:
             the last wait several times the tenth of the timeout a standing
             queue is held to, and none is refused.
  control    the same overload without the flag: nothing is refused, and
             the median wait passes the timeout.

usage: queue_timeout_probe.py SERVER_BINARY PORT APPDIR LOG
  see `poe smoke-queue-timeout`
"""

import http.client
import resource
import statistics
import sys
import threading
import time

from probelib import fail, phase, server, stamp

stamp("queue_timeout_probe: FAIL")

BIN, PORT, APPDIR, LOG = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
HOST = "127.0.0.1"

TIMEOUT = 500
SPIN = 20
# Three requests for each the thread can serve, for four timeouts: the queue
# has stood for one of them by the second, and the second half is judged.
EVERY = SPIN / 1000 / 3
OFFERED = int(4 * TIMEOUT / 1000 / EVERY)


class Client(threading.Thread):
    """One request, sent `after` seconds into the phase, on a connection
    that stays open: `status`, `retry` and `ms`, or `error`."""

    def __init__(self, path, after):
        super().__init__()
        self.path, self.after = path, after
        self.status = self.retry = self.error = None
        # Connected here, one after another: together they would overflow
        # macOS's accept queue of 128, which resets what it cannot hold.
        self.conn = http.client.HTTPConnection(HOST, PORT, timeout=60)
        self.conn.connect()

    def run(self):
        try:
            time.sleep(max(0, self.begins + self.after - time.perf_counter()))
            t0 = time.perf_counter()
            self.conn.request("GET", self.path)
            r = self.conn.getresponse()
            r.read()
            self.ms = (time.perf_counter() - t0) * 1000
            self.status, self.retry = r.status, r.getheader("Retry-After")
        except Exception as e:  # reported by `offer`, under its phase
            self.error = repr(e)


def offer(paths_and_times):
    clients = [Client(path, after) for path, after in paths_and_times]
    Client.begins = time.perf_counter() + 0.3
    for c in clients:
        c.start()
    for c in clients:
        c.join()
    errors = [c.error for c in clients if c.error]
    if errors:
        fail("%d of %d requests got no answer: %s" % (len(errors), len(clients), errors[0]))
    odd = [c.status for c in clients if c.status not in (200, 503)]
    if odd:
        fail("%d of %d requests were answered %r" % (len(odd), len(clients), odd[0]))
    return clients


def get(path):
    conn = http.client.HTTPConnection(HOST, PORT, timeout=60)
    conn.request("GET", path)
    body = conn.getresponse().read().decode()
    conn.close()
    return body


def shed_total():
    for line in get("/__metrics").splitlines():
        if line.startswith("http_requests_shed_total "):
            return int(line.split()[1])
    fail("/__metrics has no http_requests_shed_total")


def serving(threads, *flags):
    return server(
        [BIN, "queue_app", "--host", HOST, "--port", str(PORT), "--metrics",
         "--blocking-threads", str(threads), *flags],
        # Answered, not only bound: the port is bound before the import, and
        # until that ends nothing accepts what this probe then connects.
        "http://%s:%d/seen" % (HOST, PORT), log=LOG, cwd=APPDIR)


def overload():
    return offer([("/spin?ms=%d" % SPIN, i * EVERY) for i in range(OFFERED)])


def waits(clients):
    """What the requests served in the second half waited, in ms."""
    return [c.ms - SPIN for c in clients[len(clients) // 2:] if c.status == 200]


def main():
    # A socket for each request offered: past macOS's default limit of 256.
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    want = 4096 if hard == resource.RLIM_INFINITY else min(4096, hard)
    if soft != resource.RLIM_INFINITY and soft < want:
        resource.setrlimit(resource.RLIMIT_NOFILE, (want, hard))

    phase("overload with a queue timeout")
    with serving(1, "--queue-timeout", str(TIMEOUT)):
        began = time.perf_counter()
        clients = overload()
        took = time.perf_counter() - began
        served = [c for c in clients if c.status == 200]
        shed = [c for c in clients if c.status == 503]
        print("overload: %d offered, %d served, %d refused, in %.1f s"
              % (len(clients), len(served), len(shed), took))
        if not shed:
            fail("three times what the thread serves was offered and nothing was refused")
        if any(c.retry != "1" for c in shed):
            fail("a 503 came with Retry-After %r" % next(c.retry for c in shed if c.retry != "1"))
        late = max(c.ms for c in clients)
        if late > 2 * TIMEOUT:
            fail("a request was answered %d after %.0f ms, twice the %d ms timeout"
                 % (next(c.status for c in clients if c.ms == late), late, TIMEOUT))
        # The thread had a job in hand throughout: at least two thirds of
        # what it could spin through while requests were arriving.
        least = int(OFFERED * EVERY * 1000 / SPIN * 2 / 3)
        if len(served) < least:
            fail("%d were served, want %d or more: the thread was left waiting" % (len(served), least))
        wait = statistics.median(waits(clients))
        print("served_wait_ms %.0f" % wait)
        if wait > TIMEOUT / 2:
            fail("the median request served from a standing queue waited %.0f ms, over half the "
                 "%d ms timeout: the queue was not held to its target" % (wait, TIMEOUT))
        phase("after the overload")
        counted = shed_total()
        if counted != len(shed):
            fail("/__metrics counts %d refused, the clients %d" % (counted, len(shed)))
        seen = int(get("/seen"))
        if seen != len(served):
            fail("the application saw %d requests and %d were served: a refused one ran"
                 % (seen, len(served)))
        # A refusal is not a close: the same connection is served next.
        again = shed[-1].conn
        again.request("GET", "/seen")
        if again.getresponse().status != 200:
            fail("the connection of a refused request was not served again")
        for c in clients:
            c.conn.close()
    said = open(LOG).read().count("a request was answered 503: it had waited too long")
    if said != 1:
        fail("the server named --queue-timeout %d times, want once" % said)

    phase("a burst with a queue timeout")
    with serving(8, "--queue-timeout", "2000"):
        clients = offer([("/sleep?ms=200", 0)] * 32)
        refused = sum(c.status == 503 for c in clients)
        last = max(c.ms for c in clients)
        print("burst: 32 at once on eight threads, %d refused, the last after %.0f ms" % (refused, last))
        if refused or shed_total():
            fail("%d of a burst of 32 were refused" % refused)
        if last < 700:
            fail("the last of the burst came after %.0f ms: it did not queue, so this proves "
                 "nothing" % last)

    phase("the control: overload with no queue timeout")
    with serving(1):
        clients = overload()
        refused = sum(c.status == 503 for c in clients)
        wait = statistics.median(waits(clients))
        print("control: %d refused, the median wait %.0f ms" % (refused, wait))
        if refused or shed_total():
            fail("%d requests were refused with no queue timeout set" % refused)
        if wait < TIMEOUT:
            fail("the median request waited %.0f ms with no queue timeout: this is not overload"
                 % wait)
    print("queue_timeout_probe OK")


main()
