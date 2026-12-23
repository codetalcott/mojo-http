"""testssl.sh against m0serve's TLS port, compared to the pinned baseline.

    uv run poe testssl            # builds bin/m0serve, then --selftest and the run
    python3 scripts/testssl_runner.py --selftest

The pre-release scan (SPEC H14): what a stranger's scanner says of the
versions, suites, order, certificate handling and known vulnerabilities of a
server started with `--tls-cert` and `--tls-key` and nothing else, two
workers, on the OpenSSL this machine has. `smoke-tls` holds the settings
themselves on every pull request; this is the second opinion, written by
people who were not reading our code.

The comparison runs in both directions:

- a finding testssl.sh rates anything but OK or INFO, and `ACCEPTED` does not
  name at that rating, fails the run, a check it could not finish (WARN)
  included;
- an accepted finding that is NOT reported fails it too: the list went stale,
  and a stale entry would hide the finding coming back;
- every check in `REQUIRED` must be reported and say what it says there. The
  JSON holds only what ran, so a scan that stopped early, or a testssl.sh that
  renamed a check, would otherwise pass having looked at nothing.

testssl.sh is not vendored: it is GPL-2.0, and 22 MB. The first run clones the
pinned tag into `bin/cache/` and every run checks that the tree there is the
pinned COMMIT, unmodified, so a moved tag is refused. The baseline belongs to
that version: moving the pin means reading the new output, not only the diff.

It needs git, bash (macOS's 3.2 will do) and an OpenSSL 3 `openssl` command
(`$OPENSSL`, the one on PATH, or Homebrew's `openssl@3`), which is testssl.sh's
client and makes the certificate. testssl.sh contacts nobody but the server and the resolver.
"""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from probelib import NotServing, free_port, server, wait_healthy

REPO = "https://github.com/testssl/testssl.sh"
TAG = "v3.2.5"
COMMIT = "4f17be931a9d60f3f987975aea8221f1a8eaf7aa"
CACHE = Path("bin/cache") / f"testssl-{COMMIT[:12]}"

# id -> (severity, whose it is). Nothing here is the server's TLS.
ACCEPTED = {
    "cert_revocation": ("HIGH", "the throwaway certificate names no CRL or OCSP"),
    "security_headers": ("MEDIUM", "the application's to send"),
    "HSTS": ("LOW", "the application's to send"),
    "DNS_CAArecord": ("LOW", "`localhost` can have no CAA record"),
}

# Accepted when it is reported and not missed when it is not: it describes the
# client's `openssl`, which differs by machine.
CLIENT = {"engine_problem": "WARN"}

HOMEBREW_OPENSSL_3 = ("/opt/homebrew/opt/openssl@3/bin/openssl",
                      "/usr/local/opt/openssl@3/bin/openssl")

# id -> what the finding must open with.
REQUIRED = {
    "SSLv2": "not offered",
    "SSLv3": "not offered",
    "TLS1": "not offered",
    "TLS1_1": "not offered",
    "TLS1_2": "offered",
    "TLS1_3": "offered",
    "cipherlist_NULL": "not offered",
    "cipherlist_aNULL": "not offered",
    "cipherlist_EXPORT": "not offered",
    "cipherlist_LOW": "not offered",
    "cipherlist_3DES_IDEA": "not offered",
    "cipherlist_OBSOLETED": "not offered",
    "cipherlist_STRONG_NOFS": "not offered",
    "cipherlist_STRONG_FS": "offered",
    "cipher_order": "server",
    "FS": "offered",
    "cert_trust": "Ok",
    "heartbleed": "not vulnerable",
    "CCS": "not vulnerable",
    "ticketbleed": "not vulnerable",
    "ROBOT": "not vulnerable",
    "secure_renego": "supported",
    "secure_client_renego": "not vulnerable",
    "CRIME_TLS": "not vulnerable",
    "BREACH": "not vulnerable",
    "POODLE_SSL": "not vulnerable",
    "SWEET32": "not vulnerable",
    "FREAK": "not vulnerable",
    "DROWN": "not vulnerable",
    "LOGJAM": "not vulnerable",
    "BEAST": "not vulnerable",
    "LUCKY13": "not vulnerable",
    "winshock": "not vulnerable",
    "RC4": "not vulnerable",
    "overall_grade": "A+",
}


def fail(msg):
    sys.exit(f"testssl: {msg}")


def run(*argv, **kw):
    return subprocess.run(argv, capture_output=True, text=True, **kw)


# --- the comparison ---------------------------------------------------------


def compare(findings):
    """What is wrong with a run's findings, one sentence each."""
    errors = []
    seen = {}
    for f in findings:
        fid, severity, text = f["id"], f["severity"], f["finding"]
        seen.setdefault(fid, text)
        if severity in ("OK", "INFO") or CLIENT.get(fid) == severity:
            continue
        if fid not in ACCEPTED:
            errors.append(f"NEW finding {fid} ({severity}): {text}")
        elif ACCEPTED[fid][0] != severity:
            errors.append(
                f"accepted finding {fid} is now {severity}, not "
                f"{ACCEPTED[fid][0]}: {text}")
    rated = {f["id"] for f in findings if f["severity"] not in ("OK", "INFO")}
    for fid, (severity, why) in ACCEPTED.items():
        if fid not in rated:
            errors.append(
                f"accepted finding {fid} ({severity}; {why}) was not reported: "
                "take it off ACCEPTED if it is gone for good")
    for fid, want in REQUIRED.items():
        if fid not in seen:
            errors.append(f"check {fid} never ran: the scan is incomplete")
        elif not seen[fid].startswith(want):
            errors.append(f"check {fid} says {seen[fid]!r}, not {want!r}")
    return errors


def selftest():
    """Break a clean result one way at a time; each must be named, alone."""
    def clean():
        out = [{"id": i, "severity": "OK", "finding": w} for i, w in REQUIRED.items()]
        out += [{"id": i, "severity": s, "finding": "--"} for i, (s, _) in ACCEPTED.items()]
        return out

    def edit(fid, **change):
        return [dict(f, **change) if f["id"] == fid else f for f in clean()]

    def without(fid):
        return [f for f in clean() if f["id"] != fid]

    def also(fid, severity):
        return clean() + [{"id": fid, "severity": severity, "finding": "x"}]

    if compare(clean()):
        return f"selftest: a clean result was refused: {compare(clean())}"
    if compare(also("engine_problem", "WARN")):
        return "selftest: the client's own warning was refused"
    arms = (
        ("a new finding", also("cipherlist_CBC", "LOW"), "NEW finding cipherlist_CBC (LOW)"),
        ("a check it could not finish", also("GREASE", "WARN"), "NEW finding GREASE (WARN)"),
        ("the client's warning made worse", also("engine_problem", "HIGH"),
         "NEW finding engine_problem (HIGH)"),
        ("an accepted finding made worse", edit("HSTS", severity="HIGH"),
         "accepted finding HSTS is now HIGH"),
        ("an accepted finding gone", without("HSTS"), "accepted finding HSTS (LOW"),
        ("an accepted finding now fine", edit("HSTS", severity="OK"),
         "accepted finding HSTS (LOW"),
        ("a check that never ran", without("ROBOT"), "check ROBOT never ran"),
        ("TLS 1.1 offered, rated INFO", edit("TLS1_1", severity="INFO", finding="offered"),
         "check TLS1_1 says 'offered'"),
        ("a lower grade", edit("overall_grade", finding="A"), "check overall_grade says 'A'"),
    )
    for name, findings, want in arms:
        got = compare(findings)
        if len(got) != 1 or not got[0].startswith(want):
            return f"selftest: {name}: wanted one error opening {want!r}, got {got}"
    if len(compare([])) != len(ACCEPTED) + len(REQUIRED):
        return "selftest: an empty result was not refused whole"
    print(f"testssl comparator selftest OK ({len(arms) + 1} broken results named)")
    return None


# --- the run ----------------------------------------------------------------


def openssl_command():
    """An OpenSSL 3 `openssl`: `$OPENSSL` and no other when it is set, else the
    one on PATH, else Homebrew's `openssl@3`, which a Mac whose PATH finds
    LibreSSL or OpenSSL 4 first may still have."""
    named = os.environ.get("OPENSSL")
    tried = []
    for name in [named] if named else ["openssl", *HOMEBREW_OPENSSL_3]:
        exe = shutil.which(name)
        if exe is None:
            tried.append(f"{name} is not there")
            continue
        version = run(exe, "version").stdout.strip()
        if version.startswith("OpenSSL 3."):
            return exe, version
        tried.append(f"{exe} is {version!r}")
    fail("the baseline is an OpenSSL 3 client's, and none was found ("
         + "; ".join(tried) + "): install one, or name it with OPENSSL")


def fetch():
    """The pinned testssl.sh, cloned once; its script's absolute path."""
    if not CACHE.exists():
        print(f"testssl: cloning {REPO} {TAG} into {CACHE}")
        CACHE.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=CACHE.parent) as tmp:
            p = run("git", "-c", "advice.detachedHead=false", "clone", "-q",
                    "--depth", "1", "--branch", TAG, REPO, f"{tmp}/clone")
            if p.returncode != 0:
                fail(f"could not clone {REPO} at {TAG}: {p.stderr.strip()}")
            os.rename(f"{tmp}/clone", CACHE)
    head = run("git", "-C", str(CACHE), "rev-parse", "HEAD").stdout.strip()
    if head != COMMIT:
        fail(f"{CACHE} is at {head or 'no commit'}, not the pinned {COMMIT}: if "
             f"{TAG} moved upstream, read what changed before moving the pin; "
             "else delete the directory and run again")
    if run("git", "-C", str(CACHE), "status", "--porcelain").stdout:
        fail(f"{CACHE} has been modified: delete it and run again")
    return CACHE.resolve() / "testssl.sh"


def scan(script, serve, openssl, out):
    """Serve on a free port, scan it, and return the findings."""
    env = dict(os.environ, OPENSSL=openssl)
    made = run(sys.executable, "scripts/tls_cert.py", "valid", str(out / "tls"), env=env)
    if made.returncode != 0:
        fail(f"could not make a certificate: {made.stderr.strip()}")
    cert, key = out / "tls/cert.pem", out / "tls/key.pem"
    port = free_port()
    argv = [serve, "bareapp.wsgi:application", "--app-dir", "apps/wsgi_bare",
            "--port", str(port), "--workers", "2", "--health-path", "/health",
            "--tls-cert", str(cert), "--tls-key", str(key)]
    log = out / "server.log"
    with server(argv, ("127.0.0.1", port), timeout=60, log=log, group=True) as proc:
        with open(out / "testssl.txt", "w") as text:
            p = subprocess.run(
                [str(script), "--quiet", "--color", "0", "--warnings", "off",
                 "--openssl", openssl, "--add-ca", str(cert), "--ip", "127.0.0.1",
                 "--jsonfile", str(out / "findings.json"), f"https://localhost:{port}"],
                stdin=subprocess.DEVNULL, stdout=text, stderr=subprocess.STDOUT,
                timeout=900)
        wait_healthy(("127.0.0.1", port), proc, 10, log)
    if p.returncode != 0:
        fail(f"testssl.sh exited {p.returncode}: it counts what it could not "
             f"settle, and 242 and up are its own failures ({out}/testssl.txt)")
    # `server` stops the group and reaps it, so this is the drain's status.
    if proc.returncode != 0:
        fail(f"m0serve exited {proc.returncode} after the scan ({log})")
    fact = re.search(r"m0 tls: .*handshakes (\d+)", log.read_text())
    if fact is None:
        fail(f"m0serve's log counts no handshakes ({log})")
    return json.loads((out / "findings.json").read_text())


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("--serve", default="bin/m0serve")
    ap.add_argument("--keep-dir", default="bin/logs/testssl",
                    help="where each run's findings, transcript and server log "
                    "go, in a directory of its own (default: %(default)s)")
    args = ap.parse_args()
    if args.selftest:
        problem = selftest()
        if problem:
            sys.exit(problem)
        return

    if not Path(args.serve).exists():
        fail(f"{args.serve} does not exist: run `poe build-serve` first")
    openssl, version = openssl_command()
    script = fetch()
    out = (Path(args.keep_dir) / f"{time.strftime('%Y%m%dT%H%M%S')}-{os.getpid()}").resolve()
    out.mkdir(parents=True)
    print(f"testssl: {TAG} with {version}, about a minute and a half")
    try:
        findings = scan(script, args.serve, openssl, out)
    except NotServing as e:
        fail(str(e))
    except subprocess.TimeoutExpired:
        fail(f"testssl.sh had not finished after 15 minutes ({out}/testssl.txt)")
    finally:
        shutil.rmtree(out / "tls", ignore_errors=True)

    print(f"testssl: {len(findings)} findings")
    for f in findings:
        if f["severity"] not in ("OK", "INFO"):
            why = ACCEPTED.get(f["id"], ("", "the client's openssl"
                               if f["id"] in CLIENT else "NOT ACCEPTED"))[1]
            print(f"testssl:   {f['severity']} {f['id']}: {why}")
    errors = compare(findings)
    for e in errors:
        print(f"testssl: {e}", file=sys.stderr)
    if errors:
        fail(f"{len(errors)} difference(s) from the baseline; the run is in {out}")
    print("testssl OK: grade A+, and every finding is one the baseline accepts")


if __name__ == "__main__":
    main()
