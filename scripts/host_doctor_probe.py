#!/usr/bin/env python3
"""Hold the Mojo host's `--doctor` to its contract, for `poe smoke-host-doctor`.

    host_doctor_probe.py BIN BASE_PORT

The contract is m0serve's (`smoke-doctor`): `--doctor` exits with **the code
the server itself exits with for the same arguments**, having started
nothing. It is held the same way -- every row below is run BOTH ways, as
`BIN --doctor ARGS` and as `BIN ARGS`, and the two exit codes must agree with
each other and with the row. A served row is really served: the probe waits
for `/health` on the port the FLAGS name (never the environment's, where the
two differ -- that is the precedence, on the wire), then SIGTERMs it and
wants 0.

Beyond the code, per row: the doctor prints exactly one JSON object as the
LAST line of its stdout (an application may print its own banner first), its
`exit` and `ok` agree with the process's, the facts say what the row says
(port, mode, where each value came from), a refusal names its check and
carries a `fix` -- the server's on stderr, never stdout, as a usage error is
both ways -- and no doctor run ever logs `listening` -- nothing was bound,
which one row proves outright by doctoring a port a live server holds.

A row given the TLS pair (SPEC H4, H10) is served over HTTPS and asked over
it, the chain verified: a host that read the pair and answered in plain
HTTP is not serving that row.

Exits 0 printing one summary line, or 1 naming the first row that failed.
Stdlib only.
"""

from __future__ import annotations

import http.client
import json
import os
import signal
import socket
import ssl
import subprocess
import sys
import time

from probelib import NotServing, fail, phase, server, stamp, wait_healthy

# Which row is running, for failures and for the crash handler: the rows
# share every helper here, and a traceback names the helper, never what was
# being proven (scripts/phase_stamp_check.py).
stamp("host_doctor_probe: FAIL", fail="host_doctor_probe: FAIL: {phase}: {msg}", stream=sys.stderr)


def clean_env(extra: dict) -> dict:
    env = {k: v for k, v in os.environ.items() if not k.startswith("M0_")}
    env.update(extra)
    return env


def run_doctor(binary: str, args: list, env: dict) -> tuple:
    try:
        p = subprocess.run(
            [binary, "--doctor", *args], env=clean_env(env),
            capture_output=True, text=True, timeout=20,
        )
    except subprocess.TimeoutExpired:
        fail("--doctor had not exited after 20 s: it is serving")
    return p.returncode, p.stdout, p.stderr


def healthy(port: int) -> bool:
    try:
        c = http.client.HTTPConnection("127.0.0.1", port, timeout=1)
        c.request("GET", "/health")
        ok = c.getresponse().status == 200
        c.close()
        return ok
    except OSError:
        return False


def run_server(binary: str, args: list, env: dict, port: int, log: str, ca: str = "") -> tuple:
    """Run for real. A process that exits on its own reports its code; one
    that serves is probed on `port`, SIGTERMed, and reports its drain's.

    The log is stdout then stderr, and stderr alone comes back too: a
    refusal is said there (host.mojo, step 0). `ca` is the certificate a
    row served over TLS is verified against; there the wait is for the
    listener, and `after_healthy` is the one that asks."""
    err_log = log + ".err"
    with open(log, "w") as out, open(err_log, "w") as err:
        p = subprocess.Popen([binary, *args], env=clean_env(env), stdout=out, stderr=err)
        try:
            wait_healthy(("127.0.0.1", port) if ca else "http://127.0.0.1:%d/health" % port,
                         p, timeout=30)
            served = True
        except NotServing:
            # Exiting on its own is an answer; neither exiting nor serving is not.
            if p.poll() is None:
                p.kill()
                fail("neither exited nor became healthy on port %d in 30 s" % port)
            served = False
        extra = None
        if served:
            extra = after_healthy(port, ca)
            p.send_signal(signal.SIGTERM)
        try:
            code = p.wait(timeout=20)
        except subprocess.TimeoutExpired:
            p.kill()
            fail("still running 20 s after SIGTERM")
    said = open(err_log).read()
    return code, served, open(log).read() + said, said, extra


def after_healthy(port: int, ca: str = "") -> str:
    """One more request, so an access log has a line to show; over TLS,
    verified, where the row gave the pair."""
    if ca:
        c = http.client.HTTPSConnection("127.0.0.1", port, timeout=5,
                                        context=ssl.create_default_context(cafile=ca))
    else:
        c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        c.request("GET", "/instance")
        r = c.getresponse()
    except (OSError, http.client.HTTPException) as e:
        fail("serving on port %d, and a request over %s failed: %r"
             % (port, "TLS" if ca else "HTTP", e))
    r.read()
    worker = r.getheader("x-worker") or ""
    c.close()
    return worker


def report_of(stdout: str) -> dict:
    lines = [ln for ln in stdout.splitlines() if ln.strip()]
    if not lines:
        fail("the doctor printed nothing")
    try:
        doc = json.loads(lines[-1])
    except ValueError:
        fail("the doctor's last line is not JSON: %r" % lines[-1][:200])
    for ln in lines[:-1]:
        if ln.lstrip().startswith("{"):
            fail("the doctor printed more than one JSON object")
    return doc


def _connect(port: int) -> socket.socket:
    s = socket.create_connection(("127.0.0.1", port), timeout=5)
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    return s


def _head(s: socket.socket, timeout: float = 5.0) -> bytes:
    """The response head `s` reads, or what it read before EOF or a reset."""
    s.settimeout(timeout)
    got = b""
    deadline = time.monotonic() + timeout
    while b"\r\n\r\n" not in got and time.monotonic() < deadline:
        try:
            chunk = s.recv(4096)
        except ConnectionResetError:
            return got + b"<reset>"
        except socket.timeout:
            break
        if not chunk:
            return got + b"<eof>"
        got += chunk
    return got


def _status(head: bytes):
    parts = head.split(b"\r\n", 1)[0].split(b" ")
    return int(parts[1]) if len(parts) > 1 and parts[1].isdigit() else None


def _ask(port: int, path: str, close: bool = True) -> tuple:
    """A GET on a new connection: its socket and the head it read."""
    s = _connect(port)
    conn = b"close" if close else b"keep-alive"
    s.sendall(b"GET " + path.encode() + b" HTTP/1.1\r\nHost: x\r\nConnection: " + conn + b"\r\n\r\n")
    return s, _head(s)


def holds_its_count(binary: str, args: list, env: dict, port: int, out_dir: str) -> None:
    """A loop of 32 connections, asked for by `args` and `env` (SPEC E43):
    streams take 30 of them, the 31st and 32nd are answered 503 and the
    health path still 200, and the stream line is said once; then two idle
    keep-alive connections fill the loop, and the next connection is let
    in, the one idle a second closed, the full-loop line said once. The
    reserve, the 503 and the taking back are the loop's (C20, C23); what is
    the host's is the count and the two lines that name its settings."""
    n, reserve = 32, 2
    log = os.path.join(out_dir, "count.log")
    err_log = log + ".err"
    held = []
    with open(log, "w") as out, open(err_log, "w") as err:
        p = subprocess.Popen([binary, "--port", str(port), *args], env=clean_env(env),
                             stdout=out, stderr=err)
        try:
            try:
                wait_healthy("http://127.0.0.1:%d/health" % port, p, timeout=30, log=log)
            except NotServing as e:
                fail("never served: %s" % e)
            for i in range(n - reserve):
                s, head = _ask(port, "/events", close=False)
                if _status(head) != 200:
                    fail("stream %d of %d was answered %r" % (i + 1, n - reserve, head[:80]))
                held.append(s)
            for i in range(2):
                s, head = _ask(port, "/events")
                if _status(head) != 503 or b"retry-after" not in head.lower():
                    fail("a stream past the %d held was answered %r" % (n - reserve, head[:120]))
                s.close()
            s, head = _ask(port, "/health")
            if _status(head) != 200:
                fail("the health path was answered %r while streams held their share" % head[:80])
            s.close()
            # Two connections idle between requests fill the loop's last
            # slots; a second later the next connection is let in.
            for _ in range(reserve):
                s, head = _ask(port, "/pid", close=False)
                if _status(head) != 200:
                    fail("an ordinary request was answered %r" % head[:80])
                held.append(s)
            time.sleep(1.3)
            s, head = _ask(port, "/health")
            if _status(head) != 200:
                fail("a connection to a full loop was answered %r, not let in" % head[:80])
            s.close()
            time.sleep(0.2)
        finally:
            for s in held:
                s.close()
            p.send_signal(signal.SIGTERM)
            try:
                code = p.wait(timeout=20)
            except subprocess.TimeoutExpired:
                p.kill()
                fail("the server did not stop on SIGTERM")
    said = open(err_log).read()
    cap = ("host: a stream was answered 503: streams held %d of this loop's %d connections,"
           " and the last %d are kept for requests; raise --max-connections or"
           " M0_MAX_CONNECTIONS" % (n - reserve, n, reserve))
    if said.count(cap) != 1:
        fail("the stream line should be said once on stderr, was said %d times:\n%s"
             % (said.count(cap), said))
    full = "host: all %d of a loop's connections were in use: one idle between requests" % n
    if said.count(full) != 1:
        fail("the full-loop line should be said once on stderr, was said %d times:\n%s"
             % (said.count(full), said))
    if code != 0:
        fail("the server exited %d on SIGTERM" % code)


def main() -> int:
    binary, base = sys.argv[1], int(sys.argv[2])
    out_dir = os.path.dirname(binary)
    ports = iter(range(base, base + 50))

    def P() -> int:
        return next(ports)

    phase("the certificates")
    tls = {}
    for kind in ("valid", "expired"):
        where = os.path.join(out_dir, "tls-" + kind)
        subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                                     "tls_cert.py"), kind, where],
                       check=True, stdout=subprocess.DEVNULL)
        tls[kind] = (os.path.join(where, "cert.pem"), os.path.join(where, "key.pem"))
    cert, key = tls["valid"]

    # (name, args, env, want_code, expect) -- `expect` checks the report.
    rows = []
    p = P()
    rows.append(("no flags: the environment alone", [], {"M0_PORT": str(p)}, 0,
                 {"port": p, "mode": "single", "sources": {"port": "env", "workers": "default"}}))
    p, shadowed = P(), P()
    rows.append(("a flag outranks its variable", ["--port", str(p), "--access-log"],
                 {"M0_PORT": str(shadowed)}, 0,
                 {"port": p, "not_port": shadowed, "access_log": True,
                  "sources": {"port": "flag", "access_log": "flag"}}))
    # The same, in the application shape `serve(AppConfig())`: the gate app
    # otherwise takes `host_config()`, which has applied the command line
    # before `serve` sees it and would hide whether `serve` applies it.
    p, shadowed = P(), P()
    rows.append(("serve(AppConfig()) applies the command line itself",
                 ["--port", str(p), "--access-log"],
                 {"M0_PORT": str(shadowed), "M0_HOSTCHECK_ENV_CONFIG": "1"}, 0,
                 {"port": p, "not_port": shadowed, "access_log": True,
                  "sources": {"port": "flag", "access_log": "flag"}}))
    p = P()
    rows.append(("two workers by flag", ["--port=%d" % p, "--workers=2"], {}, 0,
                 {"port": p, "mode": "prefork", "loops": 2, "banner": "2 worker(s)",
                  "sources": {"workers": "flag"}}))
    p = P()
    rows.append(("loops on threads, pooled, by flag",
                 ["--port", str(p), "--threads", "2", "--blocking-threads", "2"], {}, 0,
                 {"port": p, "mode": "threads", "loops": 2, "handler_threads": 4,
                  "log": "2 loops on 2 threads"}))
    p = P()
    rows.append(("both modes, by flag", ["--port", str(p), "--workers", "2", "--threads", "2"],
                 {}, 78, {"check": "workers-vs-threads"}))
    p = P()
    rows.append(("both modes, one from each source", ["--port", str(p), "--threads", "2"],
                 {"M0_WORKERS": "2"}, 78,
                 {"check": "workers-vs-threads", "sources": {"workers": "env", "threads": "flag"}}))
    p = P()
    rows.append(("--threads 0", ["--port", str(p), "--threads", "0"], {}, 78,
                 {"check": "threads-count"}))
    p = P()
    rows.append(("--workers 0", ["--port", str(p), "--workers", "0"], {}, 78,
                 {"check": "workers-count"}))
    # A port outside 1-65535, whichever way it came: read, then refused by
    # the first check (review record LF56). The environment's 0 served on a
    # port the kernel chose, and the flag's was a usage error.
    rows.append(("an environment port of 0", [], {"M0_PORT": "0"}, 78,
                 {"check": "port"}))
    rows.append(("--port 0", ["--port", "0"], {}, 78, {"check": "port"}))
    rows.append(("--port 70000", ["--port", "70000"], {}, 78, {"check": "port"}))
    # A listen address the listener would refuse: a 78 before the bind,
    # where the server failed at the bind with 1 and the doctor said 0
    # (review record LF48).
    p = P()
    rows.append(("a host with an IPv6 zone", ["--port", str(p), "--host", "fe80::1%en0"], {}, 78,
                 {"check": "address"}))
    p = P()
    rows.append(("more workers than the application serves", ["--port", str(p), "--workers", "2"],
                 {"M0_HOSTCHECK_MAX_WORKERS": "1"}, 78,
                 {"check": "workers-vs-application", "max_workers": 1}))
    p = P()
    rows.append(("more loops than the application serves", ["--port", str(p), "--threads", "2"],
                 {"M0_HOSTCHECK_MAX_WORKERS": "1"}, 78, {"check": "threads-vs-application"}))
    # Two failures at once: the doctor's FIRST failed check is the one the
    # server refuses by, because both read `host_checks` in order.
    p = P()
    rows.append(("two refusals, and both name the first",
                 ["--port", str(p), "--workers", "2", "--threads", "2"],
                 {"M0_HOSTCHECK_MAX_WORKERS": "1"}, 78, {"check": "workers-vs-application"}))
    p = P()
    rows.append(("--spawn-workers", ["--port", str(p), "--spawn-workers"], {}, 78,
                 {"check": "spawn-workers"}))
    # TLS (SPEC H4, H10): the pair by flag over a variable naming no file,
    # and by variable in the other application shape, each served over HTTPS
    # with both banners saying so; then what cannot be served, each 78.
    p = P()
    rows.append(("the TLS pair by flag, over its variable",
                 ["--port", str(p), "--tls-cert", cert, "--tls-key", key],
                 {"M0_TLS_CERT": os.path.join(out_dir, "absent.pem")}, 0,
                 {"port": p, "ca": cert, "tls": ["/CN=localhost until ", "tickets on (OpenSSL "],
                  "banner": "host_check on https://localhost:%d," % p,
                  "log": "listening on https://127.0.0.1:%d" % p,
                  "sources": {"tls_cert": "flag", "tls_key": "flag"}}))
    p = P()
    rows.append(("the TLS pair by variable, serve(AppConfig())", ["--port", str(p)],
                 {"M0_TLS_CERT": cert, "M0_TLS_KEY": key, "M0_TLS_RESUME": "0",
                  "M0_HOSTCHECK_ENV_CONFIG": "1"}, 0,
                 {"port": p, "ca": cert, "tls": ["tickets off"],
                  "log": "listening on https://127.0.0.1:%d" % p,
                  "sources": {"tls_cert": "env", "tls_key": "env"}}))
    # And a context the application set in its own ServerConfig, with no pair
    # given: kept, where `serve` replaced it with none and answered in plain
    # HTTP on a port the application had configured for TLS.
    p = P()
    rows.append(("the application's own TLS context", ["--port", str(p)],
                 {"M0_HOSTCHECK_OWN_TLS": os.path.dirname(cert)}, 0,
                 {"port": p, "ca": cert, "tls": ["the application's own context"],
                  "log": "listening on https://127.0.0.1:%d" % p,
                  "sources": {"tls_cert": "default", "tls_key": "default"}}))
    p = P()
    rows.append(("--tls-cert alone", ["--port", str(p), "--tls-cert", cert], {}, 78,
                 {"port": p, "check": "tls", "detail": "--tls-cert was given alone"}))
    p = P()
    rows.append(("M0_TLS_KEY alone", ["--port", str(p)], {"M0_TLS_KEY": key}, 78,
                 {"port": p, "check": "tls", "detail": "--tls-key was given alone"}))
    p = P()
    rows.append(("an expired certificate",
                 ["--port", str(p), "--tls-cert", tls["expired"][0], "--tls-key", tls["expired"][1]],
                 {}, 78, {"port": p, "check": "tls", "detail": "2020-01-02"}))
    p = P()
    absent = os.path.join(out_dir, "absent-libssl")
    rows.append(("an OpenSSL that cannot be found",
                 ["--port", str(p), "--tls-cert", cert, "--tls-key", key],
                 {"M0_LIBSSL": absent}, 78, {"port": p, "check": "tls", "detail": absent}))
    # The connections each loop holds (SPEC E43): flag over variable over
    # default, in both application shapes, as the doctor and the loop report
    # it; a count one loop cannot hold is refused with 78 whichever way it
    # came, and a sign is unreadable (below, with the other usage errors).
    for shape, extra in (("", {}), (", serve(AppConfig())", {"M0_HOSTCHECK_ENV_CONFIG": "1"})):
        p = P()
        rows.append(("--max-connections outranks its variable" + shape,
                     ["--port", str(p), "--max-connections", "64"],
                     dict(extra, M0_MAX_CONNECTIONS="128"), 0,
                     {"port": p, "max_connections": 64,
                      "topology": {"max_connections_per_loop": 64, "stream_limit_per_loop": 60},
                      "sources": {"max_connections": "flag"}}))
    p = P()
    rows.append(("M0_MAX_CONNECTIONS alone", ["--port", str(p)], {"M0_MAX_CONNECTIONS": "128"}, 0,
                 {"port": p, "max_connections": 128,
                  "topology": {"max_connections_per_loop": 128, "stream_limit_per_loop": 120},
                  "sources": {"max_connections": "env"}}))
    # Each names its port, so a server that should have refused and served
    # instead is found there and stopped, and the codes then disagree.
    p = P()
    rows.append(("--max-connections 0", ["--port", str(p), "--max-connections", "0"], {}, 78,
                 {"port": p, "check": "max-connections"}))
    p = P()
    rows.append(("an environment count of 65537", ["--port", str(p)],
                 {"M0_MAX_CONNECTIONS": "65537"}, 78, {"port": p, "check": "max-connections"}))
    # Usage errors: 2 both ways, the usage text, and no report at all.
    for name, args in (
        ("an unknown flag", ["--prot", "9"]),
        ("a port that is not a number", ["--port", "abc"]),
        ("a flag with no value", ["--workers"]),
        ("a value on a boolean", ["--qos=1"]),
        ("a positional", ["notes.db"]),
        ("a connection count with a sign", ["--max-connections", "-1"]),
        ("a certificate path of nothing", ["--tls-cert", "", "--tls-key", key]),
    ):
        rows.append((name, args, {"M0_PORT": str(P())}, 2, None))
    # The application's OWN check runs in its main before serve, so it is
    # the same 78 both ways and the doctor never runs.
    rows.append(("the application's own refusal", [],
                 {"M0_PORT": str(P()), "M0_HOSTCHECK_REFUSES": "1"}, 78, "app"))

    for name, args, env, want, expect in rows:
        phase(name)
        dcode, dout, derr = run_doctor(binary, args, env)
        if "listening" in (dout + derr).lower() or "Event loop started" in dout + derr:
            fail("the doctor started a server:\n" + dout + derr)
        port = expect["port"] if isinstance(expect, dict) and "port" in expect else int(env.get("M0_PORT", "0") or 0)
        log = os.path.join(out_dir, "row.log")
        ca = expect.get("ca", "") if isinstance(expect, dict) else ""
        scode, served, slog, serr, worker = run_server(binary, args, env, port, log, ca)
        if dcode != scode:
            fail("--doctor exited %d, the server %d, for the same arguments\n--- doctor\n%s%s--- server\n%s"
                 % (dcode, scode, dout, derr, slog))
        if dcode != want:
            fail("both exited %d, want %d\n--- doctor\n%s%s--- server\n%s" % (dcode, want, dout, derr, slog))
        if served != (want == 0):
            fail("exit %d but served=%s" % (scode, served))

        if want == 2:
            # On stderr both ways, and nothing on the doctor's stdout: no
            # report, and no line a reader of the last one could take for it.
            for text, who in ((derr, "the doctor"), (serr, "the server")):
                if "usage:" not in text or "host: " not in text:
                    fail("%s did not print the usage and the reason on stderr:\n%s" % (who, text))
            if dout.strip():
                fail("a usage error printed on stdout:\n" + dout)
            continue
        if expect == "app":
            if "M0_HOSTCHECK_REFUSES" not in dout or "M0_HOSTCHECK_REFUSES" not in slog:
                fail("the application's refusal is not named both ways")
            continue

        doc = report_of(dout)
        if doc.get("m0_host") != "1":
            fail("the report does not open with its format: %r" % list(doc)[:1])
        if doc["exit"] != dcode or doc["ok"] != (dcode == 0):
            fail("the report says exit=%r ok=%r, the process exited %d" % (doc["exit"], doc["ok"], dcode))
        failed = [c for c in doc["checks"] if not c["ok"]]
        if want == 0:
            if failed:
                fail("a served configuration has failed checks: %r" % failed)
        else:
            if not failed or failed[0]["name"] != expect["check"]:
                fail("want the first failed check to be %r, got %r" % (expect["check"], failed[:1]))
            if not failed[0].get("fix") or failed[0].get("exit") != 78:
                fail("a failed check without a fix or its exit: %r" % failed[0])
            # The server's own line is the same finding, and names the fix,
            # on stderr: one line, as docs/MOJO_HOST.md says.
            if "host: %s (%s)" % (failed[0]["detail"], failed[0]["fix"]) not in serr.splitlines():
                fail("the server's refusal on stderr is not the doctor's check:\n%s\n%r" % (slog, failed[0]))
            if expect.get("detail", "") not in failed[0]["detail"]:
                fail("the refusal does not say %r: %r" % (expect["detail"], failed[0]["detail"]))
            if "listening" in slog.lower():
                fail("a refused configuration was bound first:\n" + slog)
        cfg, topo = doc["config"], doc["topology"]
        if "port" in expect and cfg["port"] != expect["port"]:
            fail("config.port is %r, want %r" % (cfg["port"], expect["port"]))
        if "not_port" in expect and healthy(expect["not_port"]):
            fail("something answers on the environment's port %d" % expect["not_port"])
        for key in ("mode", "loops", "handler_threads"):
            if key in expect and topo[key] != expect[key]:
                fail("topology.%s is %r, want %r" % (key, topo[key], expect[key]))
        if "max_connections" in expect and cfg["max_connections"] != expect["max_connections"]:
            fail("config.max_connections is %r, want %r" % (cfg["max_connections"], expect["max_connections"]))
        for key, want_value in expect.get("topology", {}).items():
            if topo[key] != want_value:
                fail("topology.%s is %r, want %r" % (key, topo[key], want_value))
        if doc["tls"]["on"] != (bool(ca) or expect.get("check") == "tls"):
            fail("tls.on is %r" % doc["tls"]["on"])
        for said in expect.get("tls", ()):
            if said not in doc["tls"].get("certificate", ""):
                fail("the report's certificate does not say %r: %r" % (said, doc["tls"]))
        if "max_workers" in expect and doc["application"]["max_workers"] != expect["max_workers"]:
            fail("application.max_workers is %r" % doc["application"]["max_workers"])
        for key, src in expect.get("sources", {}).items():
            if doc["sources"][key] != src:
                fail("sources.%s is %r, want %r" % (key, doc["sources"][key], src))
        if expect.get("access_log"):
            if not cfg["access_log"]:
                fail("config.access_log is false under --access-log")
            if "/instance" not in slog:
                fail("--access-log logged no request:\n" + slog)
        for key in ("banner", "log"):
            if key in expect and expect[key] not in slog:
                fail("the server's log lacks %r:\n%s" % (expect[key], slog))

    # --help: the usage, 0, nothing started -- with and without --doctor.
    phase("--help")
    for args in (["--help"], ["-h"], ["--doctor", "--help"]):
        h = subprocess.run([binary, *args], env=clean_env({"M0_PORT": str(P())}),
                           capture_output=True, text=True, timeout=20)
        if h.returncode != 0 or not h.stdout.startswith("usage: host_check [OPTIONS]"):
            fail("%r exited %d:\n%s" % (args, h.returncode, h.stdout))
        if "--max-keepalive-requests" not in h.stdout or "M0_BLOCKING_THREADS" not in h.stdout:
            fail("the usage does not name every flag and its variable")

    # Nothing is bound: doctor a port a live server is holding.
    phase("the doctor binds nothing")
    held = P()
    # A holder that exits is reported at once, with its log's tail.
    with server([binary, "--port", str(held)], "http://127.0.0.1:%d/health" % held,
                timeout=30, log=os.path.join(out_dir, "holder.log"), grace=20,
                env=clean_env({})):
        code, dout, derr = run_doctor(binary, ["--port", str(held)], {})
        if code != 0 or report_of(dout)["config"]["port"] != held:
            fail("doctoring a held port exited %d:\n%s%s" % (code, dout, derr))

    for shape, args, env in (
        ("by flag", ["--max-connections", "32"], {}),
        ("by flag, serve(AppConfig())", ["--max-connections", "32"], {"M0_HOSTCHECK_ENV_CONFIG": "1"}),
        ("by M0_MAX_CONNECTIONS", [], {"M0_MAX_CONNECTIONS": "32"}),
    ):
        phase("a loop holds the count it was given, " + shape)
        holds_its_count(binary, args, env, P(), out_dir)

    print("host_doctor_probe: %d configurations agree both ways" % len(rows))
    return 0


if __name__ == "__main__":
    sys.exit(main())
