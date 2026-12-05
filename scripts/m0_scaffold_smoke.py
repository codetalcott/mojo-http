"""smoke-scaffold: `m0 new`, and what it writes, from OUTSIDE the tree.

    python3 scripts/m0_scaffold_smoke.py dist/m0 PORT [TEMPLATE...]

`poe check-templates` compiles the template files where they lie, against
the tree. That cannot show that what `m0 new` WRITES -- substituted,
renamed, in a directory of its own, against the installed wheel -- is an
application. This does, per template, as a user would:

  new       `uvx --offline --from <wheel> m0 new NAME`: no network, and no
            toolchain anywhere -- PATH holds uv's directory and the system's
            alone; `--no-cache`, or uv serves the m0 it cached under this
            wheel's version rather than the wheel under test. The written tree EQUALS this script's own spelling of the
            manifest (`new.py` has the recipe's; the two must agree), holds
            both exact pins and no `__M0_` token, and smoke.sh is executable
  again     `m0 new` onto what it just wrote is exit 2, its sentence whole,
            and the tree untouched; an unusable name is exit 2 and writes
            nothing
  build     `uv sync`, refreshing m0 (the gate's own step: uv caches a
            version, and this wheel is rebuilt under one), the venv's m0
            byte-equal to the wheel under test, then the user's literal
            `UV_FIND_LINKS=<dist> uv run m0 build`
  test      `uv run m0 test` green; red, exit 1, with a failing test appended
  wire      served on a port of this run's own, stopped by pid.
            views: a document with the pinned htmx 4 tag; `HX-Request-Type:
            partial` a bare fragment under its root id; `Vary`'s five names;
            an empty POST a 422 `Unprocessable Content` whose body is the
            FRAGMENT holding role="alert", not problem+json; create; detail;
            a missing item a 404 fragment; delete.
            producer: the document holds the fragment and the pinned Datastar
            tag; two DIFFERING datastar-patch-elements frames for the root id
            inside five seconds; a kick, posted with that stream open, lifts
            every bar of a later frame above the highest bar before it; the
            kick counted; nothing refused by the bus.
            board: the document holds the form, the board and `LIVE_INIT`;
            two streams of the page (`Accept: text/event-stream`) are each
            sent the post, escaped and without the form; a stream opened
            later is sent the board at once; an empty POST a 422
            problem+json; the document holds the board as it stands.
            auth: signed out, a navigation is a 303 to /login and a swap a
            401 carrying the form, neither cacheable; the wrong password a
            401 with an alert and no cookie; the right one a 303 setting an
            HttpOnly, SameSite=Lax session; then the list, a write without
            the token a 403 and with it the item escaped, its delete button
            carrying the token as `hx-headers`; the empty title's 422
            fragment; a DELETE with the token in its URL a 403, in the
            header a 200; sign-out a 303 expiring the cookie. No redirect
            is followed anywhere: a 3xx is an answer to read
  deploy    auth: `deploy/fly.toml` forces HTTPS, and the binary run with
            that file's `[env]` and the two secrets `fly secrets set` adds,
            nothing of this run's own, sets a `Secure` session cookie
  doctor    `uv run m0 doctor --json`: green, the host's report inside it;
            the scaffold it wrote matches, and an edited Dockerfile is named.
            auth: without APP_PASSWORD the doctor is exit 78 naming it, the
            application's own refusal reaching the doctor before `serve`
  smoke.sh  the scaffold's own gate is green, on another port

Resolution is online by design (the handoff's §10.2 measured that a
scaffold's `uv sync` cannot resolve offline from a cache a locked sync
left), with every wheel already cached by the job's own sync. `m0` itself
can never come from the index: the tree's wheel is `<version>+tree`, a local
label no index serves, and the scaffold pins it exactly.
"""

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import tomllib
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path

from m0_wheel_smoke import ROOT, healthy, phase, root_pin

# The manifest, spelled a second time on purpose: packaging/m0/src/m0/new.py
# has the recipe's copy, and a file added to one and not the other fails here.
COMMON = [
    ".dockerignore", ".github/workflows/test.yml", ".gitignore", "AGENTS.md",
    "CLAUDE.md", "README.md", "deploy/Dockerfile", "deploy/README.md",
    "deploy/fly.toml", "pyproject.toml", "smoke.sh",
]
WRITES = {
    "views": COMMON + ["src/pages.mojo", "src/server.mojo", "src/views.mojo",
                       "test/test_views.mojo"],
    "auth": COMMON + ["src/pages.mojo", "src/server.mojo", "src/views.mojo",
                      "test/test_auth.mojo"],
    "board": COMMON + ["src/pages.mojo", "src/server.mojo", "src/views.mojo",
                       "test/test_board.mojo"],
    "producer": COMMON + ["src/board.mojo", "src/pages.mojo", "src/server.mojo",
                      "src/store.mojo", "src/views.mojo", "src/wave.mojo",
                      "test/test_producer.mojo"],
}
TEST_FILE = {"views": "test/test_views.mojo", "producer": "test/test_producer.mojo",
             "board": "test/test_board.mojo", "auth": "test/test_auth.mojo"}
# What a template's server is started with beyond its port. `board` and
# `producer` are served behind a handler pool: a view that opens a stream, or
# touches what a stream or a live page sends, must run on the loop, and only a
# pool shows one that does not (`producer`'s stream, the template then named `live`, was
# refused 409 behind one until 2026-10-07). Their own smoke.sh serves them without one, so both shapes
# are on the wire.
SERVE_ARGS = {"views": ["--blocking-threads", "2"], "auth": ["--blocking-threads", "2"],
              "board": ["--blocking-threads", "2"], "producer": ["--blocking-threads", "2"]}

# What a template's server needs in its environment to serve at all; `auth`
# refuses to start without all three (exit 78, naming the variable), and
# this run is plain http, so its `APP_SECURE` is 0, as the printed hint's is.
AUTH_PASSWORD = "smoke scaffold"
SERVE_ENV = {"auth": {"APP_KEY": "scaffold-smoke-key-0123456789abcdef0123456789",
                      "APP_PASSWORD": AUTH_PASSWORD, "APP_SECURE": "0"}}
AUTH_HINT = ("export APP_KEY=\"$(openssl rand -hex 32)\" APP_PASSWORD='choose one' "
             "APP_SECURE=0")
# What `fly secrets set` adds to a deployed `auth` app, beside
# `deploy/fly.toml`'s `[env]`: the two variables that file must never hold.
DEPLOY_SECRETS = {"APP_KEY": "scaffold-deploy-key-0123456789abcdef0123456789",
                  "APP_PASSWORD": AUTH_PASSWORD}

HTMX_TAG = '<script src="https://cdn.jsdelivr.net/npm/htmx.org@4.0.0/dist/htmx.min.js"></script>'
DATASTAR_TAG = ('<script type="module" src="https://cdn.jsdelivr.net/gh/starfederation/'
                'datastar@v1.0.4/bundles/datastar.js"></script>')
VARY = "HX-Request, HX-History-Restore-Request, HX-Boosted, Datastar-Request, HX-Request-Type"
PARTIAL = {"HX-Request-Type": "partial"}
PLAIN_FORM = {"Content-Type": "application/x-www-form-urlencoded"}
FORM = dict(PARTIAL, **PLAIN_FORM)
DATASTAR_FORM = dict(PLAIN_FORM, **{"Datastar-Request": "true"})

RED_TEST = '''

def test_m0_smoke_scaffold_red() raises:
    assert_true(False)
'''


def fail(msg):
    print("smoke-scaffold: " + msg, file=sys.stderr)
    sys.exit(1)


def emit(*args):
    subprocess.run([sys.executable, str(ROOT / "scripts" / "emit.py"), *args,
                    "--task", "smoke-scaffold"])


def clean_env(**extra):
    e = {k: v for k, v in os.environ.items()
         if k not in ("VIRTUAL_ENV", "PYTHONPATH", "PYTHONHOME", "UV_FIND_LINKS")}
    e.update(extra)
    return e


def sh(argv, cwd, env, what, code=0, timeout=1200):
    done = subprocess.run(argv, cwd=cwd, env=env, capture_output=True, text=True,
                          timeout=timeout)
    if done.returncode != code:
        fail("%s exited %d, not %d:\n%s\n%s" % (what, done.returncode, code,
                                                done.stdout[-3000:], done.stderr[-3000:]))
    return done


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


_OPENER = urllib.request.build_opener(_NoRedirect)


def request(port, method, path, headers=None, body=None):
    """(status, reason, headers, body) -- a 4xx is an answer here, not an
    error, and a 3xx is an answer, not an address to follow."""
    req = urllib.request.Request("http://127.0.0.1:%d%s" % (port, path), data=body,
                                 headers=headers or {}, method=method)
    try:
        with _OPENER.open(req, timeout=5) as r:
            return r.status, r.reason, r.headers, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.reason, e.headers, e.read().decode()


def tree_of(path):
    return sorted(str(p.relative_to(path)) for p in path.rglob("*") if p.is_file())


# --- new ---------------------------------------------------------------------

def check_new(work, whl, template, name, pin, m0v):
    uv = shutil.which("uv")
    if not uv:
        fail("uv is not on PATH")
    # No toolchain anywhere: uv's own directory and the system's. A `mojo`
    # or a venv reachable from here would let `new` lean on one unnoticed.
    bare = clean_env(PATH=os.pathsep.join([str(Path(uv).parent), "/usr/bin", "/bin"]))
    # The interpreter is named: with PATH stripped, an offline uv otherwise
    # takes the system's python3 (3.9 on a macOS runner, below m0's floor)
    # and cannot download another. A Python is not a toolchain; the base
    # interpreter under this script's own venv has no mojo beside it.
    python = os.path.realpath(sys.executable)
    # `--no-cache`: uv caches a tool environment by the wheel's name and
    # version, and this wheel is rebuilt under ONE version, so on a machine
    # that ran this before a plain `uvx` runs the m0 it cached and not the
    # wheel under test. MEASURED: a `new.py` rule reverted, the wheel
    # rebuilt, the smoke green -- sabotage-scaffold's "MAX pin token" rule
    # was missed that way. CI's fresh runner never sees it, which is exactly
    # how a stale gate passes. Not `--refresh-package`: CI's uv refuses that
    # beside `--offline` ("cannot be used with --refresh"), and offline is
    # the point. The venv half has `uv sync --refresh-package` below.
    new = [uv, "tool", "run", "--offline", "--no-cache", "--python", python,
           "--from", str(whl), "m0", "new"]

    # The agent runs' first command, before `m0 new --help`: every run that
    # found no template named here took the default and wrote twice.
    done = sh(new[:-1] + ["--help"], work, bare, "m0 --help")
    lines = done.stdout.splitlines()
    heading = "templates, for `m0 new NAME --template T`:"
    listed = [ln.split()[0] for ln in lines[lines.index(heading) + 1:] if ln.strip()] \
        if heading in lines else []
    if sorted(listed) != sorted(WRITES):
        fail("m0 --help lists the templates %s, and they are %s:\n%s" % (
            listed, sorted(WRITES), done.stdout))

    done = sh(new + ["Not_A_Name", "--template", template], work, bare, "m0 new Not_A_Name", code=2)
    want = ("m0 new: 'Not_A_Name' is not a usable name (lowercase letters, digits and "
            "hyphens, starting with a letter and ending with a letter or digit, "
            "at most 40)")
    if done.stderr.strip().splitlines()[-1] != want:
        fail("an unusable name said:\n  %s\nwant:\n  %s" % (done.stderr.strip(), want))
    if (work / "Not_A_Name").exists():
        fail("m0 new wrote something for a name it refused")

    done = sh(new + [name, "--template", template], work, bare, "uvx --offline m0 new")
    project = work / name
    lines = ["cd " + name, "uv sync", "uv run m0 build && bin/server --host 127.0.0.1 --port 8080"]
    if template == "auth":
        lines.insert(2, AUTH_HINT)
    for line in lines:
        if line not in done.stdout:
            fail("m0 new did not print the next command %r:\n%s" % (line, done.stdout))

    wrote = tree_of(project)
    if wrote != sorted(WRITES[template]):
        fail("m0 new --template %s wrote\n  %s\nand the manifest is\n  %s\n(differing: %s)" % (
            template, wrote, sorted(WRITES[template]),
            sorted(set(wrote) ^ set(WRITES[template]))))
    for rel in wrote:
        text = (project / rel).read_text()
        if "__M0_" in text:
            fail("%s still holds a template token" % rel)
    pins = (project / "pyproject.toml").read_text()
    for want in ('name = "%s"' % name, '"mojo==%s"' % pin, '"m0==%s"' % m0v):
        if want not in pins:
            fail("the scaffold's pyproject.toml lacks %s:\n%s" % (want, pins))
    if "build-system" in tomllib.loads(pins):
        fail("the scaffold's pyproject.toml has a [build-system]")
    if not os.access(project / "smoke.sh", os.X_OK):
        fail("smoke.sh is not executable")
    for rel in ("AGENTS.md", "deploy/fly.toml", "src/server.mojo"):
        if name not in (project / rel).read_text():
            fail("%s does not carry the application's name" % rel)

    before = {rel: (project / rel).read_bytes() for rel in wrote}
    done = sh(new + [name], work, bare, "m0 new onto its own output", code=2)
    want = "m0 new: ./%s exists and is not empty (choose another name, or empty it)" % name
    if done.stderr.strip().splitlines()[-1] != want:
        fail("a second m0 new said:\n  %s\nwant:\n  %s" % (done.stderr.strip(), want))
    if {rel: (project / rel).read_bytes() for rel in tree_of(project)} != before:
        fail("a refused m0 new changed the tree")
    # `m0 new .`: the current directory, named for itself, and no `cd`.
    here = work / ("%s-here" % name)
    here.mkdir()
    done = sh(new + [".", "--template", template], here, bare, "m0 new .")
    if tree_of(here) != sorted(WRITES[template]):
        fail("m0 new . --template %s wrote\n  %s" % (template, tree_of(here)))
    if 'name = "%s-here"' % name not in (here / "pyproject.toml").read_text():
        fail("m0 new . did not name the project after its directory")
    if "    cd " in done.stdout:
        fail("m0 new . printed a cd:\n" + done.stdout)
    done = sh(new + ["."], here, bare, "m0 new . onto its own output", code=2)
    want = "m0 new: the current directory is not empty (empty it, or name a new directory)"
    if done.stderr.strip().splitlines()[-1] != want:
        fail("a second m0 new . said:\n  %s\nwant:\n  %s" % (done.stderr.strip(), want))
    shutil.rmtree(here)
    print("new[%s]: m0 --help lists every template; %d files, both pins, no token; "
          "a second run and a bad name are 2; `m0 new .` writes the current directory"
          % (template, len(wrote)))
    return project


def check_installed_is_the_wheel(project, whl):
    """Every file the wheel carries under m0/ is what the venv holds.

    The wheel under test is rebuilt under ONE version, `<version>+tree`, and a
    resolver that has met that version before may hand back the one it
    cached. The application's own files come from `m0 new`, through a path,
    so a stale framework underneath them shows nowhere: this gate once
    passed with the layer's reason-phrase fix reverted.
    """
    site = next((project / ".venv" / "lib").glob("python*/site-packages"))
    with zipfile.ZipFile(whl) as z:
        for name in z.namelist():
            if not name.startswith("m0/") or name.endswith("/"):
                continue
            have = site / name
            if not have.is_file() or have.read_bytes() != z.read(name):
                fail("the venv's %s is not the wheel's: uv installed an m0 %s it had "
                     "cached, not the one under test" % (name, whl.name.split("-")[1]))


# --- the wire ----------------------------------------------------------------

def wire_views(port):
    status, _, headers, body = request(port, "GET", "/items")
    if status != 200 or not body.startswith("<!doctype html>"):
        fail("GET /items is not a document: %d %s" % (status, body[:200]))
    if HTMX_TAG not in body:
        fail("the document does not carry the pinned htmx 4 tag")
    if headers.get("Vary") != VARY:
        fail("the document's Vary is %r" % headers.get("Vary"))

    status, _, headers, body = request(port, "GET", "/items", PARTIAL)
    if status != 200 or not body.startswith('<section id="items"') or "<html" in body:
        fail("a partial GET /items is not the bare fragment: %s" % body[:200])
    if headers.get("Vary") != VARY:
        fail("the fragment's Vary is %r" % headers.get("Vary"))

    status, reason, headers, body = request(port, "POST", "/items", FORM, b"title=")
    if (status, reason) != (422, "Unprocessable Content"):
        fail("an empty title answered %d %s" % (status, reason))
    if not headers.get("Content-Type", "").startswith("text/html"):
        fail("the 422 is %s, not a fragment" % headers.get("Content-Type"))
    if not body.startswith('<section id="items"') or 'role="alert"' not in body:
        fail("the 422's body is not the fragment holding an alert: %s" % body[:300])

    status, _, _, body = request(port, "POST", "/items", FORM, b"title=milk+%3Cb%3E")
    if status != 200 or "milk &lt;b&gt;" not in body or 'hx-delete="/items/1"' not in body:
        fail("create did not answer the list with the item escaped: %s" % body[:400])
    # Under --blocking-threads each pool thread would hold a list of its own:
    # the item must be in EVERY answer, whichever thread a connection lands on.
    for n in range(12):
        status, _, _, body = request(port, "GET", "/items", PARTIAL)
        if status != 200 or "milk &lt;b&gt;" not in body:
            fail("GET /items, read %d after the create, lacks the item: %d %s" % (n + 1, status, body[:300]))
    status, _, _, body = request(port, "GET", "/items/1", PARTIAL)
    if status != 200 or "milk &lt;b&gt;" not in body:
        fail("GET /items/1: %d %s" % (status, body[:200]))
    status, reason, _, body = request(port, "GET", "/items/9", PARTIAL)
    if (status, reason) != (404, "Not Found") or not body.startswith('<section id="items"'):
        fail("a missing item is not a 404 fragment: %d %s %s" % (status, reason, body[:200]))
    status, _, _, body = request(port, "DELETE", "/items/1", PARTIAL)
    if status != 200 or "milk" in body or not body.startswith('<section id="items"'):
        fail("DELETE /items/1: %d %s" % (status, body[:300]))
    print("wire[views]: document, fragment, Vary, 422 fragment with an alert, create, the item in 12 reads, 404, delete")


def stream_frames(stream, enough, seconds=5, root="wave"):
    """The #ROOT patch-elements frames an open stream delivers, in
    order, until `enough(frames)` or `seconds` pass. A stream that ends or
    goes quiet for the socket's timeout ends the read, not the smoke: the
    caller's assertion names what was missing."""
    frames, event, deadline = [], None, time.time() + seconds
    while time.time() < deadline and not enough(frames):
        try:
            raw = stream.readline()
        except TimeoutError:
            break
        if not raw:
            break
        line = raw.decode().rstrip("\n")
        if line.startswith("event: "):
            event = line[7:]
        elif line.startswith('data: elements <section id="%s"' % root) and event == "datastar-patch-elements":
            frames.append(line)
    return frames


def heights(frame):
    """The bars of one #wave frame: the percentages their styles carry."""
    return [int(h) for h in re.findall(r"height:(\d+)%", frame)]


def wire_producer(port):
    status, _, _, body = request(port, "GET", "/")
    if status != 200 or '<section id="wave"' not in body or DATASTAR_TAG not in body:
        fail("GET / lacks the fragment or the pinned Datastar tag: %s" % body[:300])

    # ONE stream, open across the kick: the producer steps only while
    # somebody watches, and the frame a kick lifts is one a viewer receives.
    with open_stream("http://127.0.0.1:%d/events" % port) as stream:
        frames = stream_frames(stream, lambda fs: len(set(fs)) >= 2)
        if len(set(frames)) < 2:
            fail("%d differing patch-elements frame(s) for #wave inside five seconds" % len(set(frames)))
        # Nothing has kicked this server yet: the highest bar the wave alone drew.
        top = max(max(heights(f), default=0) for f in frames)

        status, _, _, _ = request(port, "POST", "/kick", {"Datastar-Request": "true"}, b"{}")
        if status != 204:
            fail("POST /kick answered %d" % status)
        # The board's word is the kick's only way to the producer -- /stats
        # counts it from the database -- and the step that applies it lifts
        # EVERY bar: that frame's lowest stands above the highest before it.
        after = stream_frames(stream, lambda fs: bool(fs) and min(heights(fs[-1]), default=0) > top)
        if not after or min(heights(after[-1]), default=0) <= top:
            fail("no frame lifted the wave inside five seconds of the kick: %d frame(s), the lowest "
                 "bar of each at or below %d%%, the highest before it" % (len(after), top))
        lifted = heights(after[-1])

    stats = json.loads(request(port, "GET", "/stats")[3])
    if stats["kicks"] != 1 or stats["refused"] != 0 or stats["steps"] < 2:
        fail("after one kick /stats says %s" % stats)
    print("wire[producer]: the fragment at first paint, %d differing frames, a kick lifting every bar "
          "to %d-%d%% where the wave alone drew at most %d%%, counted, 0 refused"
          % (len(set(frames)), min(lifted), max(lifted), top))


def wire_auth(port):
    status, _, headers, _ = request(port, "GET", "/items")
    if (status, headers.get("Location")) != (303, "/login"):
        fail("a signed-out GET /items answered %d to %r, not a 303 to /login"
             % (status, headers.get("Location")))
    if headers.get("Cache-Control") != "no-store":
        fail("the signed-out redirect is cacheable: Cache-Control %r" % headers.get("Cache-Control"))
    status, reason, headers, body = request(port, "GET", "/items", PARTIAL)
    if (status, reason) != (401, "Unauthorized") or not body.startswith('<section id="items"') \
            or 'action="/login"' not in body:
        fail("a signed-out swap is not a 401 carrying the login form: %d %s %s"
             % (status, reason, body[:300]))
    if headers.get("Cache-Control") != "no-store" or headers.get("Vary") != VARY:
        fail("the signed-out 401 says Cache-Control %r, Vary %r"
             % (headers.get("Cache-Control"), headers.get("Vary")))

    status, _, _, body = request(port, "GET", "/login")
    if status != 200 or HTMX_TAG not in body or 'type="password"' not in body:
        fail("GET /login is not a document with the pinned htmx 4 tag and the form: %s" % body[:300])
    status, _, headers, body = request(port, "POST", "/login", PLAIN_FORM,
                                       b"user=admin&password=wrong")
    if status != 401 or 'role="alert"' not in body or headers.get("Set-Cookie"):
        fail("the wrong password answered %d, cookie %r: %s"
             % (status, headers.get("Set-Cookie"), body[:300]))
    status, _, headers, _ = request(port, "POST", "/login", PLAIN_FORM,
                                    ("user=admin&password=%s"
                                     % urllib.parse.quote_plus(AUTH_PASSWORD)).encode())
    cookie = headers.get("Set-Cookie", "")
    if (status, headers.get("Location")) != (303, "/items"):
        fail("signing in answered %d to %r, not a 303 to /items" % (status, headers.get("Location")))
    if not cookie.startswith("corner-auth-session=v1.") or "; HttpOnly; SameSite=Lax;" not in cookie:
        fail("signing in set %r" % cookie)
    jar = {"Cookie": cookie.split(";", 1)[0]}

    status, _, headers, body = request(port, "GET", "/items", jar)
    found = re.search(r'name="csrf" value="([^"]+)"', body)
    if status != 200 or not body.startswith("<!doctype html>") or not found:
        fail("GET /items signed in is not a document carrying a token: %d %s" % (status, body[:300]))
    if headers.get("Cache-Control") != "no-store":
        fail("the signed-in list is cacheable: Cache-Control %r" % headers.get("Cache-Control"))
    token = found.group(1)
    signed = dict(FORM, **jar)
    status, _, _, _ = request(port, "POST", "/items", signed, b"title=milk")
    if status != 403:
        fail("POST /items without the token answered %d, not 403" % status)
    status, _, _, body = request(port, "POST", "/items", signed,
                                 ("title=milk+%%3Cb%%3E&csrf=%s" % token).encode())
    if status != 200 or "milk &lt;b&gt;" not in body or 'hx-delete="/items/1"' not in body:
        fail("create did not answer the list with the item escaped: %s" % body[:400])
    for n in range(12):
        status, _, _, body = request(port, "GET", "/items", dict(PARTIAL, **jar))
        if status != 200 or "milk &lt;b&gt;" not in body:
            fail("GET /items, read %d after the create, lacks the item: %d %s" % (n + 1, status, body[:300]))
    carried = 'hx-headers="{&quot;X-CSRF-Token&quot;:&quot;%s&quot;}"' % token
    if carried not in body:
        fail("the delete button does not carry the token as hx-headers: %s" % body[:600])
    status, reason, _, body = request(port, "POST", "/items", signed,
                                      ("title=&csrf=%s" % token).encode())
    if (status, reason) != (422, "Unprocessable Content") or 'role="alert"' not in body:
        fail("an empty title answered %d %s: %s" % (status, reason, body[:300]))

    status, _, _, _ = request(port, "DELETE", "/items/1?csrf=" + token, dict(PARTIAL, **jar))
    if status != 403:
        fail("a DELETE with the token in its URL answered %d, not 403" % status)
    status, _, _, body = request(port, "DELETE", "/items/1",
                                 dict(PARTIAL, **jar, **{"X-CSRF-Token": token}))
    if status != 200 or "milk" in body:
        fail("DELETE /items/1 with the token in its header: %d %s" % (status, body[:300]))

    status, _, headers, _ = request(port, "POST", "/logout", dict(PLAIN_FORM, **jar),
                                    ("csrf=%s" % token).encode())
    if (status, headers.get("Location")) != (303, "/login") \
            or "Max-Age=0" not in headers.get("Set-Cookie", ""):
        fail("signing out answered %d to %r, cookie %r"
             % (status, headers.get("Location"), headers.get("Set-Cookie")))
    print("wire[auth]: signed out 303 or 401 form, a wrong password refused, a session set; "
          "403 without the token, create, hx-headers, 422, a token in the URL refused, "
          "delete, sign-out")


def deploy_auth(project, env, port):
    """The session cookie a DEPLOYED `auth` app sets is `Secure`, from the
    deploy configuration exactly as `m0 new` wrote it.

    Fly runs the image with `deploy/fly.toml`'s `[env]` and the secrets
    `fly secrets set` stored, and with nothing of the shell that built it.
    So the binary runs here with those alone -- every `APP_` variable of
    this run's own removed -- and is signed in to over plain http, which is
    how the proxy that terminated TLS forwards a request. A fly.toml that
    states nothing is refused by the login (exit 78, naming APP_SECURE),
    and one that states 0 sets a cookie a browser sends in clear on a
    visitor's first http:// request, before `force_https` redirects it.
    """
    fly = tomllib.loads((project / "deploy" / "fly.toml").read_text())
    if fly.get("http_service", {}).get("force_https") is not True:
        fail("deploy/fly.toml does not force HTTPS: [http_service] is %r"
             % fly.get("http_service"))
    deploy_env = {k: v for k, v in env.items() if not k.startswith("APP_")}
    deploy_env.update({k: str(v) for k, v in fly.get("env", {}).items()})
    deploy_env.update(DEPLOY_SECRETS)
    server = subprocess.Popen([str(project / "bin" / "server"), "--port", str(port)],
                              cwd=project, env=deploy_env, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True)
    try:
        deadline = time.time() + 10
        while True:
            if server.poll() is not None:
                fail("under deploy/fly.toml's [env] and its two secrets the server exited "
                     "%d without serving:\n%s" % (server.returncode, server.stdout.read()[-1500:]))
            try:
                if request(port, "GET", "/health")[0] == 200:
                    break
            except OSError:
                pass
            if time.time() > deadline:
                fail("under deploy/fly.toml's [env] and its two secrets no /health within 10 s")
            time.sleep(0.1)
        status, _, headers, _ = request(port, "POST", "/login", PLAIN_FORM,
                                        ("user=admin&password=%s"
                                         % urllib.parse.quote_plus(AUTH_PASSWORD)).encode())
        cookie = headers.get("Set-Cookie", "")
        attributes = [a.strip() for a in cookie.split(";")[1:]]
        if status != 303 or not cookie.startswith("corner-auth-session=v1."):
            fail("under deploy/fly.toml's [env] and its two secrets signing in answered %d, "
                 "cookie %r" % (status, cookie))
        if "Secure" not in attributes:
            fail("under deploy/fly.toml's [env] and its two secrets the session cookie has no "
                 "Secure, so a browser sends it in clear on a first http:// request: %r" % cookie)
    finally:
        server.terminate()
        server.wait(timeout=15)
    print("deploy[auth]: under deploy/fly.toml's [env] and its two secrets, force_https and a "
          "Secure session cookie")


def open_stream(url, headers=None):
    """An open stream, or a failure naming its status: a stream opened off
    the loop is refused 409, and that is an answer to report."""
    try:
        return urllib.request.urlopen(urllib.request.Request(url, headers=headers or {}), timeout=5)
    except urllib.error.HTTPError as e:
        fail("GET %s answered %d, not a stream" % (urllib.parse.urlsplit(url).path, e.code))


# What Datastar's `data-init="@get(location.href, ...)"` sends: the page's
# own address, taking a stream and nothing else.
LIVE_ASK = {"Accept": "text/event-stream"}


def wire_board(port):
    """Served under `--blocking-threads 2`, so a view that touches the state
    off the loop writes a pool thread's list, which no live page reads."""
    status, _, _, body = request(port, "GET", "/")
    if status != 200 or DATASTAR_TAG not in body:
        fail("GET / is not the document with the pinned Datastar tag: %s" % body[:300])
    if '<section id="board"' not in body or '<section id="compose"' not in body:
        fail("GET / lacks the board or the form: %s" % body[:600])
    if "contentType: &#x27;form&#x27;" not in body or " data-bind:text" not in body:
        fail("the form does not post its fields with its input bound to $text")
    if 'data-init="@get(location.href' not in body:
        fail("GET / does not ask for itself again as a stream (LIVE_INIT): %s" % body[:600])

    page = "http://127.0.0.1:%d/" % port
    # Two tabs, two streams open at once; `urlopen` returns once the head
    # is in, by which time the tab's page is held.
    with open_stream(page, LIVE_ASK) as one, open_stream(page, LIVE_ASK) as two:
        status, _, headers, body = request(port, "POST", "/messages", DATASTAR_FORM,
                                           b"text=hello+%3Cb%3E")
        if (status, body) != (200, '{"text":""}') or \
                not headers.get("Content-Type", "").startswith("application/json"):
            fail("POST /messages answered %d %s %r, not the signal patch emptying $text"
                 % (status, headers.get("Content-Type"), body[:200]))
        want = "<li>hello &lt;b&gt;</li>"
        for which, stream in (("first", one), ("second", two)):
            frames = stream_frames(stream, lambda fs: any(want in f for f in fs), root="board")
            if not any(want in f for f in frames):
                fail("the %s stream was not sent the message, escaped, inside five seconds: "
                     "%d frame(s)" % (which, len(frames)))
            if any('id="compose"' in f for f in frames):
                fail("a frame carries the form, so it would clear another tab's draft")

    # A tab that opens its stream after the post is sent the board as it stands at once.
    with open_stream(page, LIVE_ASK) as late:
        frames = stream_frames(late, bool, seconds=3, root="board")
        if not frames or "<li>hello &lt;b&gt;</li>" not in frames[0]:
            fail("a stream opened after the post was not sent the board as it stands at once")

    status, reason, headers, body = request(port, "POST", "/messages", DATASTAR_FORM, b"text=")
    if (status, reason) != (422, "Unprocessable Content") or \
            headers.get("Content-Type") != "application/problem+json" or \
            '"instance":"/messages"' not in body:
        fail("an empty message answered %d %s %s: %s" % (
            status, reason, headers.get("Content-Type"), body[:200]))
    status, _, _, body = request(port, "GET", "/")
    if body.count("<li>") != 1 or "hello &lt;b&gt;" not in body:
        fail("the document does not hold the board as it stands: %s" % body[-600:])
    print("wire[board]: under a handler pool, the page live, a post reaching two open "
          "streams escaped and without the form, the poster's input emptied, a late stream "
          "sent the board as it stands, a 422 problem+json, the document holding the board")


WIRE = {"views": wire_views, "producer": wire_producer, "board": wire_board, "auth": wire_auth}


# --- one template ------------------------------------------------------------

def run_template(work, whl, template, port, pin, m0v, servers):
    name = "corner-%s" % template
    phase("new [%s]" % template)
    project = check_new(work, whl, template, name, pin, m0v)
    env = clean_env(UV_FIND_LINKS=str(whl.parent))

    phase("build [%s]" % template)
    # The gate's own step, not the user's: only a gate rebuilds a wheel under
    # one version, and uv then serves the `<version>+tree` it cached (measured:
    # a reverted layer fix passed). A published version is immutable.
    t0 = time.time()
    sh(["uv", "sync", "--refresh-package", "m0"], project, env, "uv sync")
    synced = time.time() - t0
    check_installed_is_the_wheel(project, whl)
    t0 = time.time()
    built = sh(["uv", "run", "m0", "build"], project, env, "uv run m0 build")
    took = time.time() - t0
    if not os.access(project / "bin" / "server", os.X_OK):
        fail("uv run m0 build left no bin/server")
    # A person's first build is the product's first impression, and the
    # templates compile UNSUBSTITUTED in check-templates: `__M0_APP__` opening
    # a docstring passes the summary lint there and `corner-views` does not.
    # Only the written project can show it (found by smoke-quickstart-mojo).
    noise = [l for l in (built.stdout + built.stderr).splitlines() if "warning:" in l]
    if noise:
        fail("the first build of a fresh %s scaffold warns:\n  %s" % (template, "\n  ".join(noise)))
    print("build[%s]: sync %.1f s, first build %.1f s" % (template, synced, took))
    emit("m0.scaffold_%s_sync_s" % template, "%.1f" % synced, "--unit", "s")
    emit("m0.scaffold_%s_first_build_s" % template, "%.1f" % took, "--unit", "s")

    if os.environ.get("M0_SCAFFOLD_SKIP_TEST") == "1":
        # sabotage-scaffold's wire rules: the template's own tests would
        # catch several of them first, which is a catch but not an answer to
        # "does the WIRE assertion fail?"
        print("test[%s]: SKIPPED (M0_SCAFFOLD_SKIP_TEST)" % template)
    else:
        check_test(project, env, template)
    serve_and_probe(project, env, template, name, port, pin, m0v, servers)


def check_test(project, env, template):
    phase("test [%s]" % template)
    t0 = time.time()
    done = sh(["uv", "run", "m0", "test"], project, env, "uv run m0 test")
    took = time.time() - t0
    if "0 failed" not in done.stdout:
        fail("m0 test printed no passing summary:\n" + done.stdout[-1500:])
    emit("m0.scaffold_%s_test_s" % template, "%.1f" % took, "--unit", "s")
    test_file = project / TEST_FILE[template]
    green = test_file.read_text()
    marker = "\n\ndef main() raises:"
    if marker not in green:
        fail("%s has no main to append a test before" % TEST_FILE[template])
    test_file.write_text(green.replace(marker, RED_TEST + marker))
    sh(["uv", "run", "m0", "test"], project, env, "m0 test with a failing test", code=1)
    test_file.write_text(green)
    print("test[%s]: green in %.1f s, red (exit 1) with a failing test appended" % (template, took))


def serve_and_probe(project, env, template, name, port, pin, m0v, servers):
    phase("wire [%s]" % template)
    serve_env = dict(env, **SERVE_ENV.get(template, {}))
    server = subprocess.Popen([str(project / "bin" / "server"), "--port", str(port)]
                              + SERVE_ARGS.get(template, []),
                              cwd=project, env=serve_env, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True)
    servers.append(server)
    if not healthy(port):
        server.kill()
        fail("the scaffolded server never answered /health:\n" + server.communicate()[0][-2000:])
    WIRE[template](port)
    server.terminate()
    code = server.wait(timeout=15)
    banner = server.stdout.read()
    if code != 0:
        fail("the server exited %d on SIGTERM:\n%s" % (code, banner[-1500:]))
    if name not in banner:
        fail("the server's banner does not carry the application's name:\n" + banner[:500])

    if template == "auth":
        phase("deploy [auth]")
        deploy_auth(project, env, port + 20)

    phase("doctor [%s]" % template)
    if template == "auth":
        # The application's own configuration is checked in its `main`,
        # BEFORE `serve`, so the doctor -- which reaches no `make` -- refuses
        # it as the run would, naming the variable.
        bare = {k: v for k, v in serve_env.items() if k != "APP_PASSWORD"}
        done = sh(["uv", "run", "m0", "doctor", "--json"], project, bare,
                  "uv run m0 doctor --json without APP_PASSWORD", code=78)
        refused = json.loads(done.stdout.strip().splitlines()[-1])
        if refused["ok"] or "APP_PASSWORD" not in (refused["app"] or {}).get("output", ""):
            fail("without APP_PASSWORD the doctor said:\n" + done.stdout[-1500:])
    done = sh(["uv", "run", "m0", "doctor", "--json"], project, serve_env, "uv run m0 doctor --json")
    report = json.loads(done.stdout.strip().splitlines()[-1])
    if not report["ok"] or report["app"] is None or report["app"]["report"].get("m0_host") != "1":
        fail("m0 doctor --json is not green with the host's report inside:\n" + done.stdout[-1500:])
    if report["versions"]["m0"] != m0v or report["versions"]["mojo"] != pin:
        fail("m0 doctor names %s" % report["versions"])
    # The upgrade path (D52): nothing rewrites a project's files, so the
    # doctor names the scaffold's own that differ from what this m0 writes.
    # A fresh scaffold differs in none; an edit is named and left alone.
    if report["scaffold"]["differ"] or "deploy/Dockerfile" not in report["scaffold"]["present"]:
        fail("a fresh scaffold does not match itself: %r" % report["scaffold"])
    dockerfile = project / "deploy" / "Dockerfile"
    written = dockerfile.read_text()
    dockerfile.write_text(written + "\n# the application's own\n")
    done = sh(["uv", "run", "m0", "doctor", "--json"], project, serve_env, "uv run m0 doctor --json")
    drift = json.loads(done.stdout.strip().splitlines()[-1])["scaffold"]
    dockerfile.write_text(written)
    if drift["differ"] != ["deploy/Dockerfile"]:
        fail("the doctor does not name an edited deploy/Dockerfile: %r" % drift)
    print("doctor[%s]: green, the host's report inside; the scaffold matches, an edit named"
          % template)

    phase("smoke.sh [%s]" % template)
    done = sh(["./smoke.sh", str(port + 10)], project, env, "the scaffold's own smoke.sh")
    if "smoke: ok" not in done.stdout:
        fail("smoke.sh exited 0 without saying ok:\n" + done.stdout[-1500:])
    print("smoke.sh[%s]: %s" % (template, done.stdout.strip().splitlines()[-1]))


def main():
    if len(sys.argv) < 3:
        fail("usage: m0_scaffold_smoke.py DIST_DIR PORT [TEMPLATE...]")
    wheels = sorted(Path(sys.argv[1]).glob("*.whl"))
    if len(wheels) != 1:
        fail("want exactly one wheel in %s, found %d" % (sys.argv[1], len(wheels)))
    whl = wheels[0].resolve()
    port = int(sys.argv[2])
    templates = sys.argv[3:] or sorted(WRITES)
    m0v = whl.name.split("-")[1]
    if "+" not in m0v:
        fail("the wheel is %s: without a local label the scaffold's exact pin could "
             "resolve to a PUBLISHED m0 (poe build-m0-wheel sets M0_WHEEL_LOCAL)" % m0v)
    pin = root_pin()

    work = Path(tempfile.mkdtemp(prefix="m0-scaffold-smoke-")).resolve()
    servers = []
    try:
        for i, template in enumerate(templates):
            run_template(work, whl, template, port + i, pin, m0v, servers)
    finally:
        for p in servers:
            if p.poll() is None:
                p.kill()
        shutil.rmtree(work, ignore_errors=True)
    print("smoke-scaffold OK")


if __name__ == "__main__":
    main()
