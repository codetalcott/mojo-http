# AGENTS.md — __M0_APP__

A web application in Mojo on the `m0` framework: one compiled binary, no
Python at run time. This page is the rules that are not obvious from the
code. The reference is two pages: https://m0serve.dev/mojo/host/ (what
`main` hands over, workers and threads, flags, every refusal) and
https://m0serve.dev/mojo/views/ (the views table, `reply`, fragments and
their vocabularies, a page or a fragment from one view, URLs, sessions,
streams); each is Markdown at its URL with `.md` in place of the trailing
slash. For what the pages leave out, read the framework's own source:
`uv run m0 include` prints where it is installed.

## Commands

Always `uv run m0 …` (the project's own venv; `uvx` is for `m0 new` alone).

| command | what it does | time |
|---|---|---|
| `uv run m0 check` | type-checks every function under `src/`, called or not; builds nothing | < 1 s with an error, 3 s without |
| `uv run m0 test` | runs `test/test_*.mojo`; no link, no server | 2–4 s |
| `uv run m0 build` | compiles `src/server.mojo` to `bin/server` | 10–13 s after an edit |
| `uv run m0 dev` | builds, serves, and rebuilds when `src/` or `pyproject.toml` changes; the old server keeps serving until a build SUCCEEDS, so a syntax error costs a compiler message and not the page; `-- --port 8080` goes to the binary | a build per save |
| `uv run m0 doctor` | every toolchain check, then the binary's resolved configuration, then which of the files `m0 new` wrote differ from what this `m0` writes; `--json` for a machine | < 1 s |
| `uv run m0 build --release` | a relocatable `dist/` for the baseline CPU | a build, plus the bundling |
| `uv run m0 image` | `docker build -f deploy/Dockerfile`, then the image's own `about.json`; needs docker and a committed `uv.lock`, and no local toolchain | minutes the first time |
| `./smoke.sh` | build, serve on its own port, probe the wire, stop | a build, plus a second |

The test loop is three to five times faster than the build loop. **Put
logic in functions a test can reach**, such as a renderer that takes values
or a state struct with methods, and keep views thin. Run `m0 check` after an
edit: in the modules `server.mojo` imports, a build does not look at a
function nothing calls, malformed signature included, so a green build says
nothing about one. A failing `comptime assert` is the reverse: only a build
finds it.
`bin/server --host 127.0.0.1 --port 8080` runs the app on this machine
alone, as it does without `--host`;
`--host 0.0.0.0` takes every interface, which the image sets; `--doctor`
prints its configuration and starts nothing.

Every refusal, from `m0` and from the binary, is exit **78** and one line
naming the fix. Exit 1 is a failure of what ran: under `m0` the compiler
or a test, from the binary the bind or a loop. Exit 2 is a command line
that cannot be read. Read the line; do not retry.

## Layout

`src/server.mojo` is `main` and imports its siblings by bare name (`from
views import …`); tests reach them the same way. There is no
`__init__.mojo` and no package named for the app. Tests are `test_*`
functions in `test/test_*.mojo`; adding one needs no registration.

## Views

- A view is a free function `(req, params, state) raises -> HTTPResponse`.
  `add_read` hands it the state borrowed, `add_write` hands it `mut`,
  `add_loop` registers a stateless view answered on the event loop.
- **No middleware, no decorators**: a stored view is a `thin` function
  pointer and a closure is not one. A guard is an early return of
  `Optional[HTTPResponse]` on the view's first lines.
- Routes are `comptime` patterns given to the table AND to `url_for`, so a
  misspelled route is a compile error. Never build a path by hand, and
  never a query string: `Query().add(name, value)` then `q.on(url_for(X))`
  encodes both halves, request data included.
- State that lives in one process answers `max_workers() -> 1`, and
  `M0_WORKERS=2` is then refused, since two workers would hold two
  different copies. Every view that reads or writes it is `on_loop=True`,
  since under `--blocking-threads` each pool thread builds a state of its
  own; the host refuses a view left on the pool there with 78, naming it
  (`pool-vs-application`). Move the state out (a database, the shared
  page) before raising `M0_WORKERS`.
- `form(req)` is `None` unless the body is a urlencoded form. Check it.
- A form of several fields, or one that edits a stored row, is a struct:

  ```mojo
  struct Task(Fields):
      var id: Int            # not named below, so no request can set it
      var title: String
      var done: Bool

      @staticmethod
      def fields(mut d: Draft[Self]):
          d.text["title"]("Title", required="Give it a title", maxlength=80)
          d.checkbox["done"]("Done")
  ```

  `Draft[Task](f.take())` reads a new one and `Draft(f.take(), stored^)` a
  change. Save `d.value` when `d.ok()`; otherwise render `d` again, which
  keeps what was typed: `c.label`, `c.input()` and `c.error` for each `c` in
  `d.controls`. Also `textarea`, `number` and `select`.
- **An agent calls a route as a tool** (MCP, at `POST /mcp`) once the table
  names it, after the route itself. The view doesn't change:

  ```mojo
  v.tool("find_tasks", "Find tasks by title", "GET", TASKS, "q", "page")
  v.tool[Task]("add_task", "Add a task", "POST", TASKS)    # a view that reads a Draft[Task]
  ```

  Answer a form that has errors with 422, so the agent is told it failed.
  A view that reads JSON (Datastar signals) takes `json_body=True`, and one
  that answers text `accept="text/plain"`. A call carries the client's
  `Authorization`, never its cookie.
- **A page follows the data** once its GET route is marked live and its
  shell opens the stream. Neither view changes:

  ```mojo
  v.live(TASKS)                                     # after its add_read
  String("<body ", attr("data-init", LIVE_INIT), ">", fragment)   # in wrap
  ```

  After any write (not a GET, HEAD or OPTIONS) every open page's view runs
  again, once for the tabs that sent the same request, and goes to them if it
  changed. The fragment's root needs an `id`. Only `ViewsApp` serves it, and
  a write by another program reaches no tab. The `board` template is
  written this way.
- `reply.html(body)`, `reply.json(status, text, body)`, `reply.redirect(status,
  url)`, `reply.no_content()`, and `reply.problem(status, title, detail,
  instance)`, which takes all four: `instance` is the request's path.
- `read_signals(req)` is Datastar's signal store as JSON text: the query on
  GET and DELETE, the body otherwise. An action sent with `{contentType:
  'form'}` carries no signals: read it with `form(req)`. The Datastar frame
  builders raise on a line break in a selector, mode or event id.

## Rendering

- `void(tag, attrs)` writes a void element (`<input>`, `<br>`, `<img>`);
  `el` closes its tag, so `el("input", …)` renders `</input>`.
- `Fragment[V]("id")` writes the root id once; `f.el(tag, verb, url, …)`
  and `f.swap(verb, url)` generate the attributes that target it. **Never
  type an `hx-*` or `data-on:*` swap attribute by hand**, and never retype
  the id as `#id`.
- A swap that arrives at a VIEW (a filtered list, a detail) takes
  `push=True`, so the address bar follows and the view can be reloaded and
  linked to. A `get` only; `Fragment[Datastar]` refuses it (Datastar has no
  history handling), so a view that needs an address there is a plain link.
- Escaping is named at every hole: `text(x)` for data in an element,
  `attr(name, x)` for data in an attribute (it owns the quotes), `raw`/a
  bare string only for markup this code wrote. Request data in a bare
  string is an injection.
- `page_or_fragment(req, fragment, Shell(...))` decides document-or-fragment
  from the request's headers and sets `Vary`. No view branches on a header.
- **htmx 4 swaps every answer, 4xx included.** An error a person may see is
  the fragment with the message in it and the right status
  (`status=422`); `reply.problem` is for routes no browser swaps.
- **Datastar 1.0 applies an action's answer only on a 200**: a 204 does
  nothing and a 4xx is dropped. Keep an invalid submission in the browser
  (`required`), and answer a client that bypasses it with `reply.problem`.
  An `application/json` answer is a signal patch: `{"text":""}` empties
  an input bound with `data-bind:text`.
- Moving a `Fragment[Htmx]` app to Datastar is `Fragment[Datastar]`, the
  script tag, and the four differences the views page lists under
  Vocabularies: an error is kept in the browser (`required`), a write's
  CSRF token goes in a field, a delete behind a login is a POST, and a 401
  is dropped. A Datastar URL sits inside a JavaScript string: build it with
  `url_for`, which encodes; a URL carrying `'`, `\`, CR or LF is refused.

## A login

`--template auth` has one: the list behind a signed session, every write
carrying a CSRF token. `m0_http.login` is the glue it is written on, and
what a `views`, `board` or `producer` application adds the day it needs one.

- `Login.from_env("APP", "NAME-session")` reads `APP_KEY` (at least 32
  bytes), `APP_PASSWORD` and `APP_SECURE`, and raises naming what is
  missing. Read it in `main` BEFORE `serve` and exit 78 on the error, so
  `--doctor` refuses what the run would; read it again in `make`.
- **`APP_SECURE` is stated, never assumed**: `1` wherever the app is
  served over HTTPS, so the session cookie carries `Secure`
  (`deploy/fly.toml` says so), and `0` over plain http such as
  `http://localhost`, where a browser need not keep a `Secure` cookie at
  all. Never put it in the image: a platform that says nothing is then
  refused, and no session goes out in clear.
- A view behind it opens with two lines: `var session =
  st.login.session_of(req)`, then, without one, `return
  refuse_signed_out(req, LOGIN, render_login(...))`: a 303 for a
  navigation, a 401 carrying the form for a swap.
- **An agent signs in with `APP_API_KEY`** (optional, at least 32 bytes), sent
  as `Authorization: Bearer KEY`. The views don't change, and its writes need
  no CSRF token. The key can do everything the user can.
- **Every write needs the session's CSRF token**, checked on the view's
  next line by `csrf_refusal(req, form(req), session, url)`: a POST carries
  it as a hidden field (`csrf_input(token)`), a DELETE as a header
  (`header=csrf_header(token)` on its swap), because htmx 4 puts a DELETE's
  fields in the query string and a token in a URL is a token in every log.
  `Fragment[Datastar]` refuses a header: a Datastar write carries its token
  in a field.
- **Login and logout are PLAIN forms** (`el("form", attr("method", "post")
  + attr("action", url))`), answered with a 303 — never `f.el("form", …)`.
  A swap changes the fragment and not the address bar, so signing in
  leaves the application under `/login` and signing out leaves the login
  form under whatever was open. `sign_in(user, password)` is the
  credential check and the session in one call.
- Every answer the session chose is `no_store(...)`: `Vary` names the
  fragment headers, not the cookie, and a cache in front would otherwise
  hand one visitor's page to another.
- **A hand-built request parses no `Cookie` header**; only the server's
  parser fills `req.cookies`. A test of a view behind a session fills the
  jar itself: `var jar = RequestCookieJar()` (from `m0_server.cookie`),
  `jar.add_pairs("name=value")`, then `HTTPRequest(uri, headers=…,
  cookies=jar^)`. Without it every such test is answered as signed out.
  The `auth` template's test signs in through the table and does this.
- One user, its secret in the environment. There is no user table,
  password hashing or session store. A session ends at its expiry, or when
  its key leaves the ring (`APP_KEY_PREV` keeps the old key through a
  rotation).

## Streaming (SSE)

- Opening a stream is an `add_write(..., on_loop=True)` view: it
  subscribes a connection slot, and only the loop's handler is drained.
- A stream registry's capacity must be at least the server's connection
  count (`ctx.capacity`): slots index it directly.
- **Every frame is the full state, never a delta.** A slow viewer's 64 KB
  outbox DROPS frames, it does not queue them; a dropped full frame is
  healed by the next one.
  A full-state frame must also fit that 64 KB outbox: one larger is refused
  for every slot, and no viewer sees it. Render the newest that fit a byte
  budget.
- A view sends through the state's stream: `st.stream.patch_elements(url,
  html)` reaches this process's subscribers. Every view that reads or
  writes what a stream sends is `on_loop=True`: under
  `--blocking-threads` each pool thread builds a state of its own, and
  nothing drains its stream. The `producer` template sends from a
  producer. A page that should follow every write needs no stream of its
  own: mark it live (above), as the `board` template does.
- Other workers' subscribers are reached through the bus: `make` calls
  `stream.enable_bus(ctx.bus, ctx.worker, ctx.id_addr)` and the handler's
  `sse_peer_frame` forwards to `deliver_peer`. `ViewsApp` does not forward
  `sse_peer_frame`, so that is an `AppHandler` of your own.
- Work on a cadence goes in a `Producer` (`step` returns the nanoseconds to
  the next step), never in the loop's `tick`, which stalls every
  connection. Number frames with `out.next_id()`, and COUNT a publish that
  returns `False`: a refused frame is otherwise invisible. A `Feed`'s
  fan-out is the exception: it asks the database and sends what changed,
  from `tick`, which runs only once `--app-tick-ms` gives it a period (the
  views page, Streams).
- What workers and the producer share crosses a process boundary: it lives
  on the `page_slots` shared page, never in `malloc`'d memory.

## Storage

- `m0_sqlite` and `m0_postgres` ship with the framework and link NOTHING:
  each opens its C library at run time (`libsqlite3`, `libpq`), so `m0
  build` takes no flag and `m0 test` can open a database. The library
  must be on the machine: `libsqlite3-0` is in the image already and
  `libpq5` is one build argument away (`deploy/README.md`);
  `M0_LIBSQLITE3` and `M0_LIBPQ` name a file outright.
- **A connection belongs to one thread, opened where that thread runs**:
  a handler's `make` (once per worker, loop or pool thread), a producer's
  first `step`. Never before the fork, never shared across threads.
  `open(path)` puts the file in WAL mode and refuses a target that cannot
  be (`:memory:`); `open_memory()` is for tests.
- **A value that must survive a restart is written in the request that
  changes it**, so the answer the client sees is a committed row. A
  producer that writes state back on its poll loses whatever landed
  between its last poll and SIGTERM.
- **Queries are fields of one struct**, which `prepared` makes when the
  database opens. It raises an error naming every query that can't work, so
  a test that opens the store checks them all:

  ```mojo
  struct Queries(Defaultable, Movable):
      var find: Read[User, "SELECT id, name FROM users WHERE id = ?1", Int]
      var add: Write["INSERT INTO users (name) VALUES (:name)", User]

  var q = prepared[Queries](db)
  q.add.run(user)                                # `:name` is a field of User
  var found = q.find.one(db.last_insert_rowid()) # Optional[User]; `all` a List
  ```

  `User` is a struct of `Int`, `String`, `Bool`, `Float64`, `List[UInt8]` or
  `Optional` fields, in the order the SQL answers them.
- **Change a table with a new step at the end of `migrate(db, [...])`**,
  and never edit a step that has shipped: a file runs only the steps it has
  not had. `CREATE TABLE IF NOT EXISTS` does nothing to a table that is
  there.
- Two workers over one file are fine under WAL. A mutation that then
  BROADCASTS holds the write lock (`db.begin_immediate()` … `db.commit()`)
  from its change until its frame is numbered, or a stale render can take
  the newer id and every tab shows the older list.
- `M0_DB` names the file; the image points it at `/app/data`, the one
  directory the container may write, and a deploy keeps it only on a
  volume mounted there. The `producer` template's `store.mojo` is the worked
  example.

## Mojo traps

- A `String` that came from a request may not be UTF-8. **Never slice one
  with `s[byte=a:b]`** — it traps on a non-boundary byte and takes the
  server down. Use `String(unsafe_from_utf8=s.as_bytes()[a:b])`.
- A pointer handed to C does not keep its buffer alive. After an FFI call
  that reads through `x.unsafe_ptr()`, write a bare `_ = x`. Deleting that
  line is a use-after-free with no symptom at the call site.
- `s.find(x)` and `s.rfind(x)` answer `Optional[Int]`, and the old test
  still compiles: `s.find(x) != -1` is always true. Write `x in s`, or bind
  the position with `if case .some(i) = s.find(x):`.
- `from std.…` imports; `comptime` for constants; `s.as_bytes()[i]`, not
  `s[i]`; write `__init__` explicitly.

## Configuration the host reads

Flag > environment > default; `bin/server --doctor` prints the result.
`M0_HOST`, `M0_PORT`, `M0_BASE_URL`, `M0_WORKERS` (processes),
`M0_THREADS` (loops in one process; not beside `M0_WORKERS>1`),
`M0_BLOCKING_THREADS` (handler threads per loop), `M0_SPAWN_WORKERS`
(refused), `M0_ACCESS_LOG`, `M0_SSE_HEARTBEAT_MS`, `M0_SSE_FLUSH_MS` (the
comment that follows an SSE event), `M0_STREAM_KEEPALIVE_S` (TCP keepalive
on a stream's socket), `M0_APP_TICK_MS`, `M0_MAX_KEEPALIVE_REQUESTS`,
`M0_MAX_CONNECTIONS` (connections per loop; 1024, at most 65536),
`M0_TLS_CERT` and `M0_TLS_KEY` (PEM files: the host then serves HTTPS,
through an OpenSSL 3 opened at run time, and the image needs `libssl3` in
`RUNTIME_LIBS`), `M0_QOS`. A count that cannot be
served is a 78 whichever way it arrived. More than one core is
`M0_THREADS=N`; `M0_WORKERS` forks, and is refused when the binary links
MAX's parallel runtime (`max.algorithm.parallelize`), whose threads a
fork does not copy.

## Probing a running server

One port per run, never a shared one; wait for `/health` before the first
probe; stop the server **by pid**, never by name; take the exit status from
the probe, not from the last command of a pipe. `smoke.sh` does all four.

## MAX, if a step needs every core

- Optional, and pinned beside mojo: `uv add --dev 'max-core==X'` with the
  X `m0 doctor`'s `max-gated` line names (`pyproject.toml` has it in a
  comment). Any other version is refused: `max-core` pins its own
  `mojo-compiler` exactly, so a second version is a second toolchain.
- `parallelize` is `from max.algorithm import parallelize`, and its
  closure needs a capture list: `def work(i: Int) {var out} -> None:`.
- Where it belongs: a producer's `step`, or a heavy view that is rarely
  busy twice at once. Never a hot route: under load it adds nothing (the
  cores are already busy with other requests) and alone it pays the spread.
- A binary that links it is served as loops on threads (`M0_THREADS`), and
  `M0_WORKERS` above 1 is refused (78): a forked worker never returns from
  `parallelize`, because `fork()` copies one thread and the runtime's
  workers were started before `main`. On macOS this holds for every
  binary built while `max-core` is installed, whether or not it imports
  MAX, because the toolchain links the runtime regardless. There
  `M0_THREADS` is the way to N cores for any app in a MAX venv.
- `uv run m0 build --release` bundles its runtime library
  (`libAsyncRTMojoBindings`) beside the binary with the rest, so the image
  needs nothing more.

## Upgrading m0

Take the newer `m0` (`uv add --dev 'm0==X'`), then run `uv run m0 doctor`.
Its `mojo-gated` line names the ONE `uv add` that moves the rest of the
toolchain: `mojo`, and `max-core` beside it when it is installed, since
`max-core` pins its own compiler exactly and moving `mojo` alone cannot
resolve. Nothing rewrites this project's files. The doctor's `scaffold`
line names the files `m0 new` wrote (the deploy files, the ignore files,
the workflow, this page) that differ from what the new `m0` writes,
whether you edited them or an older `m0` wrote them. `uv run m0 new /tmp/NAME`
writes the new ones beside yours; carry over what you want by hand.

## Not built

No template engine, middleware, ORM, multipart parsing, session store or
password hashing. Documentation: https://m0serve.dev/mojo/ (the host, views
and fragments, deploy), and https://m0serve.dev/llms.txt for an agent.
