#!/usr/bin/env python3
"""Break each rule the scaffold keeps, and insist its smoke fails.

Three smokes, one runner: `smoke-scaffold` (what `m0 new` writes, on the
wire), `smoke-scaffold-dev` (`m0 dev`'s build-then-swap) and
`smoke-scaffold-image` (`m0 image`, and the image). A rule names the one
that holds it.

`m0_wheel_sabotage.py`'s shape, from the TEMPLATE side: each entry replaces
one EXACT block in a template, in `new.py` or in the layer, rebuilds the
wheel from the edited source, runs the smoke for the one template the rule
belongs to, and restores the file. Caught means the smoke failed AND said
the expected thing; a wheel that does not build is a miss, never a catch.
Every MISSED and NOT APPLICABLE (an anchor that does not match exactly
once) exits 1; re-point the anchor with the line. `sabotage_lib.py` owns
everything around the table: the restore on SIGINT or SIGTERM, a planted
file removed, and a baseline each gate must pass on the unsabotaged tree
before any rule runs -- nine in a full run, eight of them a wheel build and
a smoke, the image's a cold build of its own.

A gate is named for what it runs: `smoke-scaffold TEMPLATE`, the same with
` (wire)` for the template's own tests switched off, `smoke-scaffold-dev`,
`smoke-scaffold-image` and `check-templates`; `--only` and `--skip` take one
of those, or else part of a label.

Rules the WIRE holds run with `M0_SCAFFOLD_SKIP_TEST=1`. A template's own
`m0 test` comes first in the smoke and catches several of these by itself
-- which is the template doing its job, and not an answer to "does the wire
assertion fail when the behaviour is broken?" Rules marked TEST are the
other way round: the template's test is what must catch them.

(`check-templates` has rules of its own -- a template that does not compile
unsubstituted, a file in no manifest, a misspelled token. They run FIRST
here, against `scripts/check_templates.py` rather than the smoke, since
that gate fails before the smoke would and says so better.)

Not here, and why:

- `DatastarStream(capacity)` below the connection count, and `send_latest`:
  neither shows inside one connection and five seconds.
- `uv sync --frozen` in the Dockerfile. Dropping it changes nothing a gate
  can read: a lock that satisfies `--frozen` satisfies a plain sync too.
  What is held instead is that the Dockerfile is built AS WRITTEN (its hash
  before and after) against a lock `--frozen` accepts.
- `m0 dev` starting the new server before the old one is GONE. The old
  server drains in milliseconds with no connection open, so the overlap
  cannot be seen from outside; `dev.stop` returning only after the pid has
  exited is `test_m0.py`'s (`test_stop_waits_for_the_pid_to_be_gone`). What
  the wire holds is the rule's two neighbours: the old server is never
  stopped at all, and it is killed rather than drained.
- `m0 dev` watching `pyproject.toml`: `test_m0.py`'s snapshot test. On the
  wire it would be a fourth build for a line of `dev.py`.

    uv run poe sabotage-scaffold
    uv run poe sabotage-scaffold --only "a bad form is a 200"   one rule, by label substring
    uv run poe sabotage-scaffold --only dev:      one smoke's rules (dev:, image:)
"""

import datetime
import re
import subprocess
import sys

from probelib import free_port
from sabotage_lib import POE, Command, Gate, Outcome, last_line, rule, run, run_command

M0 = "packaging/m0/src/m0/"
T = M0 + "templates/"
WIRE, TEST, NEW, DEV, IMAGE = "wire", "test", "new", "dev", "image"
DEV_SMOKE = "scripts/m0_scaffold_dev_smoke.py"
IMAGE_SMOKE = "scripts/m0_scaffold_image_smoke.py"


class Ports:
    """A run of `count` free ports, drawn each time a gate runs: a fixed port
    is shared with every other run on the machine, and one drawn as the
    table is read could be taken by the time a rule an hour in used it."""

    def __init__(self, count):
        self.count = count


# smoke-scaffold counts up from its port: a server per template, each
# template's smoke.sh ten above it, and the auth deploy twenty above.
PORTS = Ports(21)

# holder -> (the smoke's argv after `python3`, the prefix of its failure line).
# The image smoke draws its own port as the container starts.
SMOKES = {
    DEV: ([DEV_SMOKE, "dist/m0", Ports(1)], "smoke-scaffold-dev:"),
    IMAGE: ([IMAGE_SMOKE, "dist/m0"], "smoke-scaffold-image:"),
}

# (label, template, file, old, new, the smoke must say, what holds it)
SABOTAGES = [
    # --- m0 new ---------------------------------------------------------------
    ("new: any name is accepted", "views", M0 + "new.py",
     "    if not NAME.match(app) or len(app) > NAME_MAX:\n",
     "    if False:\n",
     "m0 new Not_A_Name exited 0, not 2", NEW),
    ("new: writes over what is there", "views", M0 + "new.py",
     "    if target.exists() and (not target.is_dir() or _entries(target)):\n",
     "    if False:\n",
     "m0 new onto its own output exited 0, not 2", NEW),
    ("new: needs the toolchain", "views", M0 + "new.py",
     "    root = paths.PACKAGE / \"templates\"\n",
     "    if checks.installed_mojo() is None:\n        return 78\n"
     "    root = paths.PACKAGE / \"templates\"\n",
     "uvx --offline m0 new exited 78", NEW),
    ("new: a manifest file is not written", "views", M0 + "new.py",
     '        "src/views.mojo",\n        "test/test_views.mojo",\n',
     '        "src/views.mojo",\n',
     "and the manifest is", NEW),
    ("new: a token is left in place", "views", M0 + "new.py",
     '        text.replace("__M0_APP__", app)\n',
     '        text.replace("__M0_APP__X", app)\n',
     "still holds a template token", NEW),
    ("new: the MAX pin token is left in place", "views", M0 + "new.py",
     '        .replace("__M0_MAX_VERSION__", max_version)\n',
     "",
     "still holds a template token", NEW),
    ("new: smoke.sh is not executable", "views", M0 + "new.py",
     "            out.chmod(0o755)\n",
     "            pass\n",
     "smoke.sh is not executable", NEW),
    ("new: mojo is not pinned exactly", "views", T + "_common/pyproject.toml",
     '    "mojo==__MOJO_VERSION__",\n',
     '    "mojo>=__MOJO_VERSION__",\n',
     "the scaffold's pyproject.toml lacks \"mojo==", NEW),
    ("new: m0 is not pinned exactly", "views", T + "_common/pyproject.toml",
     '    "m0==__M0_VERSION__",\n',
     '    "m0>=__M0_VERSION__",\n',
     "the scaffold's pyproject.toml lacks \"m0==", NEW),
    ("new: the current directory is refused", "views", M0 + "new.py",
     "    app = target.name or target.resolve().name\n",
     "    app = target.name\n",
     "m0 new . exited 2, not 0", NEW),
    ("new: the next command binds every interface", "views", M0 + "new.py",
     '    print("    uv run m0 build && bin/server --host 127.0.0.1 --port 8080")\n',
     '    print("    uv run m0 build && bin/server --port 8080")\n',
     "did not print the next command", NEW),
    ("new: the top-level help lists no template", "views", M0 + "cli.py",
     '        epilog="templates, for `m0 new NAME --template T`:\\n"\n'
     '        + new.listing(new.TEMPLATES, indent="  "),\n',
     "",
     "m0 --help lists the templates []", NEW),
    ("new: the next commands are not printed", "views", M0 + "new.py",
     '    print("    uv sync")\n',
     "",
     "did not print the next command 'uv sync'", NEW),
    # N34. Only the WRITTEN project can show this: check-templates compiles
    # the file unsubstituted, where `__M0_APP__` passes the summary lint.
    ("new: the app's name opens the entry file's docstring bare [views]", "views",
     T + "views/src/server.mojo",
     '"""`__M0_APP__` — a server-rendered list',
     '"""__M0_APP__ — a server-rendered list',
     "the first build of a fresh views scaffold warns", NEW),
    ("new: the app's name opens the entry file's docstring bare [producer]", "producer",
     T + "producer/src/server.mojo",
     '"""`__M0_APP__` — one shared state',
     '"""__M0_APP__ — one shared state',
     "the first build of a fresh producer scaffold warns", NEW),

    # --- views, on the wire ---------------------------------------------------
    ("views: a bad form is a 200", "views", T + "views/src/views.mojo",
     '            Site("__M0_APP__"),\n            status=422,\n',
     '            Site("__M0_APP__"),\n',
     "an empty title answered 200 OK", WIRE),
    ("views: a bad form is problem+json", "views", T + "views/src/views.mojo",
     "        return page_or_fragment(\n            req,\n"
     '            render_list(items.ids, items.titles, String("a title is required")),\n'
     '            Site("__M0_APP__"),\n            status=422,\n        )\n',
     '        return reply.problem(422, "Unprocessable Content", "a title is required", ITEMS)\n',
     "the 422 is application/problem+json", WIRE),
    ("views: the error carries no alert role", "views", T + "views/src/pages.mojo",
     '        f.raw(el("p", attr("role", "alert"), text(error)))\n',
     '        f.raw(el("p", "", text(error)))\n',
     "is not the fragment holding an alert", WIRE),
    ("layer: a status alone says OK", "views", "packages/m0-http/src/fragment.mojo",
     "        resp.status_text = reason_phrase(status)\n",
     '        resp.status_text = "OK"\n',
     "an empty title answered 422 OK", WIRE),
    ("views: htmx floats", "views", T + "views/src/pages.mojo",
     "htmx.org@4.0.0/dist", "htmx.org@latest/dist",
     "does not carry the pinned htmx 4 tag", WIRE),
    ("views: a title is rendered raw", "views", T + "views/src/pages.mojo",
     '            f.el("a", "get", url, attr("href", url), text(titles[i])),\n',
     '            f.el("a", "get", url, attr("href", url), titles[i]),\n',
     "create did not answer the list with the item escaped", WIRE),
    # Served under --blocking-threads 2: the list is one handler's memory, so
    # a read left on the pool is refused at startup with 78, naming its route
    # (SPEC E42). Before E42 it answered from a list of its own, which the
    # item just created was not in.
    ("views: the list is read off the loop", "views", T + "views/src/views.mojo",
     '    v.add_read("GET", ITEMS, index, on_loop=True)\n',
     '    v.add_read("GET", ITEMS, index)\n',
     "but GET /items read or write the state on a pool thread", WIRE),
    ("views: delete removes nothing", "views", T + "views/src/views.mojo",
     "    items.remove(i)\n",
     "    _ = i\n",
     "DELETE /items/1", WIRE),
    ("views: a missing item is a 200", "views", T + "views/src/views.mojo",
     '    if i < 0:\n        return page_or_fragment(\n'
     '            req, render_missing(), Site("not found"), status=404\n        )\n'
     "    return page_or_fragment(\n        req, render_item(",
     '    if i < 0:\n        return page_or_fragment(\n'
     '            req, render_missing(), Site("not found")\n        )\n'
     "    return page_or_fragment(\n        req, render_item(",
     "a missing item is not a 404 fragment", WIRE),
    ("views: the template's own test is what goes red", "views", T + "views/src/views.mojo",
     "    items.remove(i)\n",
     "    _ = i\n",
     "uv run m0 test exited 1, not 0", TEST),
    ("views: smoke.sh's status is read", "views", T + "views/smoke.sh",
     '[ "$code" = 422 ] ||', '[ "$code" = 400 ] ||',
     "the scaffold's own smoke.sh exited 1, not 0", WIRE),

    # --- auth, on the wire ----------------------------------------------------
    ("new: the auth template's variables are not printed", "auth", M0 + "new.py",
     "        print(\"    \" + ENV_HINT[template])\n",
     "        pass\n",
     "did not print the next command 'export APP_KEY", NEW),
    ("new: the app's name opens the entry file's docstring bare [auth]", "auth",
     T + "auth/src/server.mojo",
     '"""`__M0_APP__` — a list behind a login',
     '"""__M0_APP__ — a list behind a login',
     "the first build of a fresh auth scaffold warns", NEW),
    ("auth: a write is not checked for its token", "auth", T + "auth/src/views.mojo",
     "    var refused = csrf_refusal(req, maybe, session, ITEMS)\n",
     "    var refused = Optional[HTTPResponse](None)\n",
     "POST /items without the token answered 200, not 403", WIRE),
    ("auth: the delete button carries no token", "auth", T + "auth/src/pages.mojo",
     '            f.el("button", "delete", url, attr("aria-label", "delete"), "&times;",\n'
     "                 header=csrf_header(csrf)),\n",
     '            f.el("button", "delete", url, attr("aria-label", "delete"), "&times;"),\n',
     "the delete button does not carry the token as hx-headers", WIRE),
    ("auth: the list is read off the loop", "auth", T + "auth/src/views.mojo",
     '    v.add_read("GET", ITEMS, index, on_loop=True)\n',
     '    v.add_read("GET", ITEMS, index)\n',
     "but GET /items read or write the state on a pool thread", WIRE),
    ("auth: the list is cacheable", "auth", T + "auth/src/views.mojo",
     "    return no_store(page_or_fragment(\n        req,\n"
     "        render_list(items.ids, items.titles, session.subject, session.csrf, error),\n",
     "    return (page_or_fragment(\n        req,\n"
     "        render_list(items.ids, items.titles, session.subject, session.csrf, error),\n",
     "the signed-in list is cacheable", WIRE),
    # The branch deleted, not `if False:`, which the compiler warns about.
    ("layer: a signed-out swap is redirected", "auth", "packages/m0-http/src/login.mojo",
     "    if wants_fragment(req):\n        var resp = html(login_form)\n"
     "        resp.status_code = 401\n        resp.status_text = reason_phrase(401)\n"
     "        return no_store(vary_on_fragment_headers(resp^))\n",
     "",
     "a signed-out swap is not a 401 carrying the login form", WIRE),
    # Still a call that raises: a `try` around one that cannot is a warning,
    # and N34's no-warning check would fail first -- MISSED (failed elsewhere).
    ("auth: the configuration is read only in make", "auth", T + "auth/src/server.mojo",
     "        _ = login_from_env()\n",
     "        _ = Items.urls()\n",
     "without APP_PASSWORD exited 0, not 78", WIRE),
    ("auth: the template's own test is what goes red", "auth", T + "auth/src/views.mojo",
     "    var refused = csrf_refusal(req, maybe, session, ITEMS)\n",
     "    var refused = Optional[HTTPResponse](None)\n",
     "uv run m0 test exited 1, not 0", TEST),
    ("auth: smoke.sh's status is read", "auth", T + "auth/smoke.sh",
     '[ "$code" = 403 ] || fail "POST /items without the token',
     '[ "$code" = 200 ] || fail "POST /items without the token',
     "the scaffold's own smoke.sh exited 1, not 0", WIRE),
    # The deploy as written: the wire runs with this run's own
    # APP_SECURE=0, so only the deploy phase, under fly.toml's [env], can
    # see the file say nothing (the login refuses) or say 0 (no Secure).
    ("auth: the deploy does not state Secure", "auth", T + "_common/deploy/fly.toml",
     '  APP_SECURE = "1"\n',
     "",
     "under deploy/fly.toml's [env] and its two secrets the server exited 78", WIRE),
    ("auth: the deploy states Secure off", "auth", T + "_common/deploy/fly.toml",
     '  APP_SECURE = "1"\n',
     '  APP_SECURE = "0"\n',
     "the session cookie has no Secure", WIRE),

    # --- producer, on the wire ------------------------------------------------
    ("producer: the state never steps", "producer", T + "producer/src/server.mojo",
     "        self.wave.advance(kicks - self.kicks_seen)\n",
     "",
     "differing patch-elements frame(s)", WIRE),
    ("producer: the frame patches another id", "producer", T + "producer/src/pages.mojo",
     "        elements=render_wave(step, heights, viewers),\n",
     '        elements=render_wave(step, heights, viewers).replace(\'id="wave"\', \'id="other"\'),\n',
     "differing patch-elements frame(s)", WIRE),
    ("producer: the kick view does not count in the database", "producer", T + "producer/src/views.mojo",
     "    st.store.add_kick()\n    st.board.add(B_KICKS, 1)\n",
     "    st.board.add(B_KICKS, 1)\n",
     "after one kick /stats says", WIRE),
    # The store counts and then forgets: only the restart can see it, which
    # is what the scaffold's own smoke.sh holds.
    ("producer: the kick count is not kept across a restart", "producer", T + "producer/src/server.mojo",
     "                KickStore.open_file(db_path()),\n",
     "                KickStore.in_memory(),\n",
     "after a restart /stats does not carry the kick", WIRE),
    # The board's word no longer counts anything /stats shows -- the database
    # does -- so only the wave can see it go: MISSED against /stats on the
    # 2026-09-26 pre-release run, until the wire watched a frame after the kick.
    ("producer: a kick never reaches the wave", "producer", T + "producer/src/views.mojo",
     "    st.board.add(B_KICKS, 1)\n",
     "",
     "no frame lifted the wave", WIRE),
    # Served under --blocking-threads 2: either half of the stream's place
    # on the loop, reverted, is a 409 from a pool thread.
    ("producer: the stream opens off the loop", "producer", T + "producer/src/views.mojo",
     '    v.add_write("GET", EVENTS, events, on_loop=True)\n',
     '    v.add_write("GET", EVENTS, events)\n',
     "GET /events answered 409", WIRE),
    ("producer: the handler answers only stateless loop routes", "producer", T + "producer/src/server.mojo",
     "        return self.views.answer_on_loop(req, self.state)\n",
     "        return self.views.answer_on_loop(req)\n",
     "GET /events answered 409", WIRE),
    ("producer: Datastar floats", "producer", T + "producer/src/pages.mojo",
     "datastar@v1.0.4/bundles", "datastar@main/bundles",
     "lacks the fragment or the pinned Datastar tag", WIRE),
    ("producer: the document paints no fragment", "producer", T + "producer/src/pages.mojo",
     "        render_wave(0, still, 0),\n",
     # `still` stays USED: dropping its one use makes the build warn, and
     # N34's no-warning check then fails first -- MISSED (failed elsewhere).
     '        String("<!-- ", len(still), " -->"),\n',
     "lacks the fragment or the pinned Datastar tag", WIRE),

    # --- board, on the wire: served under --blocking-threads 2 ----------------
    # A view is the sender. The board is one handler's memory, so each view
    # moved off the loop is refused at startup with 78, naming its route
    # (SPEC E42): the wire runs behind a handler pool, where every pool
    # thread would build a state of its own.
    ("board: a post reaches no stream", "board", T + "board/src/views.mojo",
     "    _ = st.stream.patch_elements(EVENTS, render_board(st.messages))\n",
     "    _ = render_board(st.messages)\n",
     "stream did not receive the message", WIRE),
    ("board: the post runs off the loop", "board", T + "board/src/views.mojo",
     '    v.add_write("POST", MESSAGES, post, on_loop=True)\n',
     '    v.add_write("POST", MESSAGES, post)\n',
     "but POST /messages read or write the state on a pool thread", WIRE),
    ("board: the stream opens off the loop", "board", T + "board/src/views.mojo",
     '    v.add_write("GET", EVENTS, events, on_loop=True)\n',
     '    v.add_write("GET", EVENTS, events)\n',
     "but GET /events read or write the state on a pool thread", WIRE),
    ("board: the document is rendered off the loop", "board", T + "board/src/views.mojo",
     '    v.add_read("GET", PAGE, page, on_loop=True)\n',
     '    v.add_read("GET", PAGE, page)\n',
     "but GET / read or write the state on a pool thread", WIRE),
    ("board: the frame is not held to the outbox", "board", T + "board/src/pages.mojo",
     "comptime BOARD_BUDGET = OUTBOX_BYTES - FRAME_MARGIN\n",
     "comptime BOARD_BUDGET = OUTBOX_BYTES * 100\n",
     "test_a_full_board_still_reaches_an_open_stream", TEST),
    ("board: a message is rendered raw", "board", T + "board/src/pages.mojo",
     '        var row = el("li", "", text(messages[i]))\n',
     '        var row = el("li", "", messages[i])\n',
     "did not receive the message, escaped", WIRE),
    ("board: a late stream is sent nothing", "board", T + "board/src/views.mojo",
     "journal_entries=0, send_latest=True)", "journal_entries=0, send_latest=False)",
     "was not sent the newest board at once", WIRE),
    ("board: the poster's input is not emptied", "board", T + "board/src/views.mojo",
     "    return reply.json(200, \"OK\", '{\"text\":\"\"}')\n",
     "    return reply.no_content()\n",
     "not the signal patch emptying $text", WIRE),
    ("new: the app's name opens the entry file's docstring bare [board]", "board",
     T + "board/src/server.mojo",
     '"""`__M0_APP__` — a list every tab shares',
     '"""__M0_APP__ — a list every tab shares',
     "the first build of a fresh board scaffold warns", NEW),
    ("board: the template's own test is what goes red", "board", T + "board/src/views.mojo",
     "    _ = st.stream.patch_elements(EVENTS, render_board(st.messages))\n",
     "    _ = render_board(st.messages)\n",
     "uv run m0 test exited 1, not 0", TEST),
    ("board: smoke.sh's status is read", "board", T + "board/smoke.sh",
     '[ "$code" = 422 ] ||', '[ "$code" = 400 ] ||',
     "the scaffold's own smoke.sh exited 1, not 0", WIRE),

    # --- m0 dev (smoke-scaffold-dev; the template slot is unused) -------------
    ("dev: the old server is stopped BEFORE the build", "-", M0 + "dev.py",
     '            say("change seen, building" + (\n',
     '            stop(server)\n            say("change seen, building" + (\n',
     "it was not serving while the build ran", DEV),
    ("dev: a failed build ends the old server", "-", M0 + "dev.py",
     "                continue\n            stop(server)\n",
     "                stop(server)\n                server = None\n"
     "                continue\n            stop(server)\n",
     "after a failed build the port answers", DEV),
    ("dev: a failed build ends m0 dev", "-", M0 + "dev.py",
     "                continue\n            stop(server)\n",
     "                return 1\n            stop(server)\n",
     "m0 dev exited 1", DEV),
    ("dev: the old server is never stopped", "-", M0 + "dev.py",
     "            stop(server)\n            server = start(project, args.host_args)\n",
     "            server = start(project, args.host_args)\n",
     "the swapped-in server exited on its own", DEV),
    ("dev: the old server is killed, not drained", "-", M0 + "dev.py",
     "    server.send_signal(signal.SIGTERM)\n    killed = False\n",
     "    server.kill()\n    killed = False\n",
     "does not say the old server", DEV),
    ("dev: Ctrl-C leaves the server running", "-", M0 + "dev.py",
     "    except (KeyboardInterrupt, _Stop):\n        finish(server)\n        return 0\n",
     "    except (KeyboardInterrupt, _Stop):\n        server = None\n        return 0\n",
     "after m0 dev exited, pid", DEV),
    ("dev: Ctrl-C is a failure", "-", M0 + "dev.py",
     "    except (KeyboardInterrupt, _Stop):\n        finish(server)\n        return 0\n",
     "    except (KeyboardInterrupt, _Stop):\n        finish(server)\n        return 130\n",
     "m0 dev exited 130 on SIGINT, not 0", DEV),
    ("doctor: an edited scaffold file is never named", "views", M0 + "doctor.py",
     "        if have != want:\n            differ.append(str(target))\n",
     "        if False:\n            differ.append(str(target))\n",
     "the doctor does not name an edited deploy/Dockerfile", NEW),
    ("dev: src/ is not watched", "-", M0 + "dev.py",
     'WATCHED_DIR = "src"\n', 'WATCHED_DIR = "source"\n',
     "the edited literal was never served", DEV),

    # --- m0 image (smoke-scaffold-image) --------------------------------------
    ("image: the whole toolchain is demanded", "-", M0 + "image.py",
     "    failed = checks.preflight(project, skip=others)\n",
     "    failed = checks.preflight(project)\n",
     "with no docker on PATH m0 image exited 78", IMAGE),
    # The exit docker RETURNED, apart from docker being absent (an OSError,
    # which has an arm of its own and comes first in the smoke).
    ("image: docker's failure is exit 0", "-", M0 + "image.py",
     "        return subprocess.run(argv, cwd=project).returncode\n",
     "        subprocess.run(argv, cwd=project)\n        return 0\n",
     "m0 image with a flag docker refuses exited 0, not 1", IMAGE),
    ("image: docker missing is a traceback", "-", M0 + "image.py",
     "    except OSError as exc:\n", "    except ZeroDivisionError as exc:\n",
     "with no docker on PATH m0 image exited 1 saying", IMAGE),
    ("image: --tag is ignored", "-", M0 + "image.py",
     "    tag = args.tag or doctor._app_name(project)\n", "    tag = doctor._app_name(project)\n",
     "`docker run -d --name", IMAGE),
    ("image: about.json is not printed", "-", M0 + "image.py",
     "    return 1 if _docker(about_argv(tag), project) != 0 else 0\n", "    return 0\n",
     "the last stdout line is not about.json", IMAGE),
    ("image: --target-cpu never reaches the builder", "-", M0 + "image.py",
     "    if target_cpu:\n", "    if False:\n",
     "did not reach the builder's m0 build", IMAGE),
    ("image: the release build is not for the baseline", "-", M0 + "build.py",
     '    return "generic" if machine == "aarch64" else "x86-64-v2"\n',
     '    return "neoverse-n1" if machine == "aarch64" else "x86-64-v3"\n',
     "about.json is", IMAGE),
    ("image: an interpreter, and the Dockerfile's own measurement refuses it", "-",
     T + "_common/deploy/Dockerfile",
     "\nRUN useradd",
     "\nRUN ln -s /bin/true /usr/local/bin/python3\nRUN useradd",
     "an interpreter is in the image", IMAGE),
    ("image: an interpreter added AFTER the image measured itself", "-",
     T + "_common/deploy/Dockerfile",
     "\nUSER app\n",
     "\nRUN ln -s /bin/true /usr/local/bin/python3\nUSER app\n",
     'about.json says "python":false and the image holds', IMAGE),
    ("image: the runtime image carries no libsqlite3", "-", T + "_common/deploy/Dockerfile",
     'ARG RUNTIME_LIBS="libsqlite3-0"\n', 'ARG RUNTIME_LIBS="ca-certificates"\n',
     "about.json is", IMAGE),
    ("image: the server is not PID 1", "-", T + "_common/deploy/Dockerfile",
     'ENTRYPOINT ["/app/server"]', 'ENTRYPOINT ["/bin/sh", "-c", "/app/server; exit $?"]',
     "PID 1 is", IMAGE),
    ("image: the builder holds another m0 than the wheel under test", "-", IMAGE_SMOKE,
     '    shutil.copytree(project / ".wheels", basedir / ".wheels")\n',
     '    shutil.copytree(project / ".wheels", basedir / ".wheels")\n'
     '    _stale = next((basedir / ".wheels").glob("*.whl"))\n'
     '    with zipfile.ZipFile(_stale) as _z:\n'
     '        _all = {n: _z.read(n) for n in _z.namelist()}\n'
     '    _all["m0/include.py"] += b"\\n# a stale layer\\n"\n'
     '    with zipfile.ZipFile(_stale, "w") as _z:\n'
     '        for _n, _b in _all.items():\n'
     '            _z.writestr(_n, _b)\n',
     "is not the wheel's", IMAGE),
]

# Held by check-templates, not by the smoke: (label, file, old, new, it must say).
# An `old` of None PLANTS the file instead.
TEMPLATE_SABOTAGES = [
    ("check-templates: a file in no manifest", T + "views/src/extra.mojo",
     None, "def f():\n    pass\n", "is in no manifest"),
    ("check-templates: a misspelled token", T + "_common/README.md",
     "# __M0_APP__\n", "# __M0_NAME__\n", "which m0 new does not replace"),
    ("check-templates: a version token outside pyproject", T + "_common/README.md",
     "# __M0_APP__\n", "# __M0_APP__\n\nm0 __M0_VERSION__\n", "only pyproject.toml may"),
    ("check-templates: the name outside a string literal", T + "views/src/server.mojo",
     "def main() raises:\n", "def main() raises:\n    __M0_APP__-main()\n",
     "build src/server.mojo failed"),
    ("check-templates: a template test that fails", T + "producer/test/test_producer.mojo",
     "    assert_equal(board.viewers(2), 5)\n", "    assert_equal(board.viewers(2), 6)\n",
     "run test_producer.mojo failed"),
]


def prune_build_cache(since):
    """Drop the BuildKit records this run created, and only those.

    Every image rule is a cold build -- the wheel changes, so the base image
    does, so every layer after `FROM` does -- and leaves about 1.2 GB of
    build cache behind. Ten rules once filled the disk under a colima VM,
    whose journal aborted; `docker rmi` does not touch the cache, and
    `docker builder prune`'s time filter selects OLD records, the opposite of
    what is wanted. So records are picked by their creation time and pruned
    by id. (On colima the host gets the space back only after
    `colima ssh -- sudo fstrim -av`.)
    """
    # In passes: a record with a child is not reclaimable until the child is
    # gone, so one pass takes the leaves and leaves the gigabytes.
    pruned = 0
    for _ in range(12):
        out = subprocess.run(["docker", "buildx", "du", "--verbose"],
                             capture_output=True, text=True).stdout
        ids = []
        for block in out.split("\n\n"):
            rid = re.search(r"^ID:\s+(\S+)", block, re.M)
            made = re.search(r"^Created at:\s+(\S+ \S+)", block, re.M)
            if rid and made and re.search(r"^Reclaimable:\s+true", block, re.M) \
                    and made.group(1)[:19] >= since:
                ids.append(rid.group(1))
        if not ids:
            break
        for rid in ids:
            subprocess.run(["docker", "builder", "prune", "-f", "--filter", "id=" + rid],
                           capture_output=True)
        pruned += len(ids)
    return pruned


CHECK_TEMPLATES = "check-templates"


def gate_name(holder, template):
    """The gate a rule runs, named for what it runs."""
    if holder in SMOKES:
        return SMOKES[holder][1][:-1]
    return "smoke-scaffold %s%s" % (template, " (wire)" if holder == WIRE else "")


RULES = ([rule(label, rel, old, new, gate=CHECK_TEMPLATES, expect=want)
          for label, rel, old, new, want in TEMPLATE_SABOTAGES]
         + [rule(label, rel, old, new, gate=gate_name(holder, template), expect=want)
            for label, template, rel, old, new, want, holder in SABOTAGES])

# When this run began, for `prune_build_cache`; set by `main`.
_started = ""
# Whether this run has built `dist/m0` from a sabotaged tree.
_wheel_built = False


def _own_line(prefix):
    """A smoke's own last word: its last line opening with `prefix`."""
    def said(out):
        line = [ln for ln in out.splitlines() if ln.startswith(prefix)]
        return line[-1][:200] if line else "(no line of the smoke's own)"
    return said


class Scaffold(Gate):
    """The wheel rebuilt from the tree as it stands, then one smoke.

    A wheel that does not build is a sabotage nothing was asked about: a
    miss, never a catch. An image smoke's build cache is pruned after it
    (`prune_build_cache`), except when a signal is ending the run."""

    def __init__(self, argv, prefix, skip_test, image):
        self.argv = [sys.executable, *argv]
        self.smoke = Command(
            self.argv, passes=prefix[:-1] + " OK",
            env={"M0_SCAFFOLD_SKIP_TEST": "1" if skip_test else None},
            timeout=3600, detail=_own_line(prefix))
        self.image = image

    def run(self, texts):
        global _wheel_built
        _wheel_built = True
        built = run_command([POE, "build-m0-wheel"], timeout=1800)
        if built.returncode != 0:
            return Outcome.unbuilt("the wheel would not build: " + last_line(built.output),
                                   built.output)
        self.smoke.argv = [str(free_port(a.count)) if isinstance(a, Ports) else str(a)
                           for a in self.argv]
        outcome = self.smoke.run(texts)
        if self.image:
            print("    (pruned %d build-cache records of this run's)"
                  % prune_build_cache(_started), flush=True)
        return outcome


def gates():
    out = {CHECK_TEMPLATES: Command([sys.executable, "scripts/check_templates.py"],
                                    passes="compile unsubstituted and their tests pass",
                                    timeout=3600)}
    for _, template, _, _, _, _, holder in SABOTAGES:
        name = gate_name(holder, template)
        if name not in out:
            argv, prefix = SMOKES.get(
                holder, (["scripts/m0_scaffold_smoke.py", "dist/m0", PORTS, template],
                         "smoke-scaffold:"))
            out[name] = Scaffold(argv, prefix, skip_test=holder == WIRE,
                                 image=holder == IMAGE)
    return out


def finish(interrupted):
    """Leave `dist/m0` holding a wheel of the restored tree, when this run
    built one from a sabotaged source."""
    if not _wheel_built:
        return True
    if interrupted:
        print("dist/m0 may still hold a sabotaged wheel: run `uv run poe build-m0-wheel`",
              flush=True)
        return False
    if run_command([POE, "build-m0-wheel"], timeout=1800).returncode != 0:
        print("rebuilding the wheel from the restored tree FAILED", flush=True)
        return False
    return True


def main(argv):
    global _started
    _started = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
    return run("sabotage-scaffold", RULES, gates(), argv, finish=finish)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
