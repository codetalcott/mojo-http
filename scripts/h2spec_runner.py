#!/usr/bin/env python3
"""h2spec against m0serve's HTTP/2, cleartext and TLS, compared to the pinned
baseline (SPEC B8).

    uv run poe h2spec            # builds bin/m0serve, then --selftest and the run
    python3 scripts/h2spec_runner.py --selftest

h2spec is a conformance tester written elsewhere: 147 cases, `--strict`
among them, of RFC 7541 and of HTTP/2 as RFC 7540 had it, which RFC 9113
replaced. It asks each of four servers: WSGI on handler threads and on the
loop's own, and ASGI on the executor and inverted. A run fails when

- h2spec ran another number of cases than the baseline's, or is not the
  version it was read with, or
- a case fails that `ACCEPTED` does not name for that transport, or one it
  names passes.

h2spec is not fetched here: it wants the one on PATH, or `$H2SPEC`.
Homebrew has it, and `go install github.com/summerwind/h2spec/cmd/h2spec@v2.6.0`
builds it.
"""

import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

from probelib import NotServing, free_port, server

VERSION = "2.6.0"
CASES = 147

# transport -> {case: why it fails}. A case is its section and its number.
ACCEPTED = {
    "clear": {
        "http2/3.5/2": "a client that opens with neither preface: this port "
                       "speaks HTTP/1.1 too, and answers its 400",
    },
    "tls": {},
}

SERVERS = {
    "wsgi": (["h2_app", "--blocking-threads", "4"], {}),
    "inline": (["h2_app", "--blocking-threads", "0"], {}),
    "asgi": (["h2_app:asgi"], {}),
    "inverted": (["h2_app:asgi"], {"M0_INVERTED": "1"}),
}


def fail(msg):
    sys.exit("h2spec: " + msg)


def compare(transport, results):
    """What is wrong with one run, a sentence each. `results` maps a case to
    None, or to why it failed."""
    accepted = ACCEPTED[transport]
    errors = []
    if len(results) != CASES:
        errors.append("%d cases ran, not %d" % (len(results), CASES))
    for case, why in results.items():
        if why is not None and case not in accepted:
            errors.append("NEW failure %s: %s" % (case, why))
    for case, why in accepted.items():
        if case not in results:
            errors.append("accepted case %s did not run" % case)
        elif results[case] is None:
            errors.append("accepted failure %s passed (%s): take it off "
                          "ACCEPTED if that is for good" % (case, why))
    return errors


def selftest():
    """Break a clean result one way at a time; each must be named, alone."""
    def clean(transport):
        out = {"http2/x/%d" % i: None for i in range(CASES - len(ACCEPTED[transport]))}
        out.update({case: "failed" for case in ACCEPTED[transport]})
        return out

    for transport in ACCEPTED:
        if compare(transport, clean(transport)):
            return "selftest: a clean %s result was refused" % transport
    known = next(iter(ACCEPTED["clear"]))
    arms = (
        ("a new failure", {**clean("clear"), "http2/x/3": "late"}, "NEW failure http2/x/3: late"),
        ("an accepted failure gone", {**clean("clear"), known: None},
         "accepted failure %s passed" % known),
        ("a case missing", {k: v for k, v in clean("clear").items() if k != "http2/x/3"},
         "%d cases ran" % (CASES - 1)),
    )
    for name, results, want in arms:
        got = compare("clear", results)
        if len(got) != 1 or not got[0].startswith(want):
            return "selftest: %s: wanted one error opening %r, got %s" % (name, want, got)
    print("h2spec comparator selftest OK (%d broken results named)" % len(arms))
    return None


def command():
    named = os.environ.get("H2SPEC") or shutil.which("h2spec")
    if not named:
        fail("no h2spec on PATH: `brew install h2spec`, or name one with H2SPEC")
    said = subprocess.run([named, "--version"], capture_output=True, text=True)
    if not re.search(r"\b%s\b" % re.escape(VERSION), said.stdout + said.stderr):
        fail("%s says %r, and the baseline was read with %s"
             % (named, (said.stdout + said.stderr).strip(), VERSION))
    return named


def cases(report):
    """h2spec's JUnit report as {case: None or why}."""
    out = {}
    for suite in ET.parse(report).getroot().iter("testsuite"):
        section = suite.get("package")
        for i, case in enumerate(suite.iter("testcase"), 1):
            bad = case.find("failure")
            if bad is None:
                bad = case.find("error")
            out["%s/%d" % (section, i)] = None if bad is None else " ".join(
                [case.get("classname") or "", *"".join(bad.itertext()).split()])[:300]
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("--serve", default="bin/m0serve")
    ap.add_argument("--only", choices=SERVERS)
    args = ap.parse_args()
    if args.selftest:
        problem = selftest()
        if problem:
            sys.exit(problem)
        return
    if not Path(args.serve).exists():
        fail("%s does not exist: run `poe build-serve` first" % args.serve)
    h2spec = command()
    here = Path(__file__).resolve().parent
    errors = []
    with tempfile.TemporaryDirectory() as tmp:
        subprocess.run([sys.executable, str(here / "tls_cert.py"), "valid", tmp + "/tls"],
                       check=True, stdout=subprocess.DEVNULL)
        for name, (app, env) in SERVERS.items():
            if args.only and name != args.only:
                continue
            for transport in ACCEPTED:
                port = free_port()
                argv = [args.serve, *app, "--app-dir", str(here / "smoke"), "--http2",
                        "--host", "127.0.0.1", "--port", str(port)]
                asks = [h2spec, "--strict", "-h", "127.0.0.1", "-p", str(port),
                        "-j", tmp + "/report.xml"]
                if transport == "tls":
                    argv += ["--tls-cert", tmp + "/tls/cert.pem", "--tls-key", tmp + "/tls/key.pem"]
                    asks += ["--tls", "--insecure"]
                Path(tmp, "report.xml").unlink(missing_ok=True)
                try:
                    with server(argv, ("127.0.0.1", port), log=tmp + "/server.log",
                                env={**os.environ, **env}) as proc:
                        said = subprocess.run(asks, capture_output=True, text=True, timeout=300)
                except NotServing as e:
                    fail(str(e))
                if not Path(tmp, "report.xml").exists():
                    fail("h2spec wrote no report: " + (said.stdout + said.stderr)[-600:])
                results = cases(tmp + "/report.xml")
                wrong = compare(transport, results)
                if proc.returncode != 0:
                    wrong.append("m0serve exited %s" % proc.returncode)
                passed = sum(why is None for why in results.values())
                print("h2spec: %s, %s: %d of %d" % (name, transport, passed, len(results)), flush=True)
                errors += ["%s, %s: %s" % (name, transport, e) for e in wrong]
    for e in errors:
        print("h2spec: " + e, file=sys.stderr)
    if errors:
        fail("%d difference(s) from the baseline" % len(errors))
    print("h2spec OK: every failure is one the baseline accepts")


if __name__ == "__main__":
    main()
