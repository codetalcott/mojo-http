# Views and fragments

The application layer of `m0_http`: a table of views over one state, HTML
fragments that name their own swap target, one view answering both a page
and a fragment, URLs built from the routes, and signed sessions. The
`views` scaffold uses the table, fragments and the page-or-fragment answer
in three files, and the examples start from it; the `auth` scaffold is the
same list behind a login, on `m0_http.login`. Both use htmx; `board` and
`producer` use Datastar, and what changes with the library is under
[Vocabularies](#vocabularies).

## Views

A view is a free function:

```mojo
def index(req: HTTPRequest, params: List[String], items: Items) raises -> HTTPResponse
def create(req: HTTPRequest, params: List[String], mut items: Items) raises -> HTTPResponse
```

The table says which kind each is, and the compiler holds it to that:

```mojo
def item_urls() raises -> Views[Items]:
    var v = Views[Items]()
    v.add_loop("GET", "/health", health)
    v.add_read("GET", ITEMS, index, on_loop=True)
    v.add_write("POST", ITEMS, create, on_loop=True)
    v.add_read("GET", ITEM, detail, on_loop=True)
    v.add_write("DELETE", ITEM, delete, on_loop=True)
    return v^
```

| registration | the view gets | runs |
|---|---|---|
| `add_read` | the state, borrowed | on a pool thread if there is a pool, else the loop |
| `add_write` | the state, `mut` | the same |
| `add_loop` | no state | on the event loop, never queued |

`add_read` and `add_write` take `on_loop=True` for a view that needs the
state and must run on the loop, which is where a stream is opened. A view
over state that lives in the process is `on_loop=True` too, because under
`--blocking-threads` each pool thread builds a state of its own; the
`views` and `auth` scaffolds register every such view this way.
`params` holds the route's `:name` captures in order. A method the path
does not take is answered 405 with an `Allow` header, and `OPTIONS` on a
registered path 204. A GET route answers HEAD too, the body dropped and its
`Content-Length` kept; a route registered for HEAD itself wins.

When two routes match a path, the one registered first answers, wherever
each runs: `GET /items/new` registered before an `on_loop` `GET /items/:id`
answers `/items/new` on the pool, and the loop leaves it to it. Register a
literal path before a capture that would take it.

There is no middleware and no decorator. A stored view is a plain function
pointer, and a closure is not one. A guard is a function returning
`Optional[HTTPResponse]`, called on the view's first lines:

```mojo
var refused = require_login(req, st)
if refused:
    return refused.take()
```

A table over rows registers the same routes each time, and `resource` is
that registration:

```mojo
comptime ITEMS = "/items"
comptime ITEM = ITEMS + RESOURCE_ITEM         # /items/:id
comptime ITEM_EDIT = ITEMS + RESOURCE_EDIT    # /items/:id/edit

v.resource(
    ITEMS, list=index, new=new_form, create=create, show=detail,
    edit=edit_form, update=update, delete=delete,
)
```

| slot | route | the view |
|---|---|---|
| `list` | `GET /items` | reads |
| `new` | `GET /items/new` | reads |
| `create` | `POST /items` | writes |
| `show` | `GET /items/:id` | reads |
| `edit` | `GET /items/:id/edit` | reads |
| `update` | `PUT /items/:id` and `POST /items/:id/edit` | writes |
| `delete` | `DELETE /items/:id` | writes |

Every slot is optional, and an empty one registers nothing. `update` has
two routes because a plain form cannot PUT: the edit form posts to the URL
it was served from. A view of the other kind takes its route through
`add_read` or `add_write` with the slot left empty.

`resource` leaves every view on the pool. A table whose state lives in
the process registers its routes with `add_read` and `add_write` and
`on_loop=True` instead; otherwise the host refuses it under
`--blocking-threads` (`pool-vs-application`).

`form(req)` returns `None` unless the body is `application/x-www-form-urlencoded`,
so a missing form cannot be read as an empty one. The `Form` keeps every
value of a repeated key; `first("title")` is the usual read. htmx and
Datastar both send a DELETE's fields in the query string, which
`parse_form(req.uri.query_string)` reads into the same `Form`. Multipart
is not parsed. For more than a field or two, see
[A form's fields](#a-forms-fields).

A view answers with an `HTTPResponse`, and `reply` builds the usual ones:

| call | answers |
|---|---|
| `reply.html(body)` | 200, `text/html` |
| `reply.json(status, text, body)` | the status and reason phrase given, `application/json`, the body verbatim |
| `reply.redirect(status, location)` | a 3xx with `Location` |
| `reply.no_content()` | 204 |
| `reply.empty(status, text)` | the status, no body |
| `reply.problem(status, title, detail, instance)` | an RFC 9457 `application/problem+json` body; all four arguments are required, and `instance` is the request's path |

`reply.problem` is for a route no browser swaps; how an error reaches a
person depends on the library ([Vocabularies](#vocabularies)).
`reply.param_int(s)` reads a `:id` capture, -1 for anything but a number.

## A form's fields

A struct says once what its form holds. `Draft` reads a form into it, says
what is wrong, and writes the inputs again with what was typed:

```mojo
struct Task(Fields):
    var id: Int              # not named below, so no request can set it
    var title: String
    var hours: Int
    var done: Bool

    @staticmethod
    def fields(mut d: Draft[Self]):
        d.text["title"]("Title", required="Give it a title", maxlength=80)
        d.number["hours"]("Hours", 1, 60)
        d.checkbox["done"]("Done")

# in the view that saves
var d = Draft(f.take(), stored^)         # or Draft[Task](f.take()) for a new one
if d.ok() and store.title_taken(d.value.title):
    d["title"].error = "There is one already"
if not d.ok():
    return page_or_fragment(req, render_form(d), Site("task"), 422, "Unprocessable Content")
store.save(d.value)

# in render_form, which a GET calls with Draft(stored^) or Draft[Task]()
for c in d.controls:                     # or d["title"], to place one yourself
    out += el("label", "", text(c.label), c.input()) + el("p", "", text(c.error))
```

| method | fills | arguments |
|---|---|---|
| `text`, `textarea` | a `String` | `required=` (the message), `maxlength=` |
| `number` | an `Int` | `min`, `max` |
| `checkbox` | a `Bool` | |
| `select` | a `String` | `options`, `required=` |

Each also takes `name=`, for a field that is sent under another name.
`input()` takes more attributes: `c.input(attr("type", "email"))`.

- **A field the request leaves out keeps its value**, so an agent can send
  only what it changes. A browser leaves out an unticked checkbox, and
  `input()` writes the hidden field that tells the two apart. Write a
  checkbox with `input()`, or add that field yourself.
- A field the struct doesn't have, or of the wrong type, doesn't compile.
  `m0 check` can't see it; a build does.
- What `fields` doesn't name is read from `d.form`: `d.form.all("tag")` for a
  group of checkboxes.
- There is no optional number, date or file, and the built-in messages are in
  English. Set `d["hours"].error` for another.

## Fragments

A `Fragment` writes its root id once and generates every attribute that
targets it:

```mojo
comptime Frag = Fragment[Htmx]

var f = Frag("items")
f.raw(f.el("form", "post", ITEMS, attr("class", "new"),
    void("input", attr("name", "title")),
    el("button", "", "Add"),
))
return f^.finish()
```

`f.el(tag, verb, url, attrs, children...)` is an element that swaps the
fragment; `f.swap(verb, url)` is the attributes alone, for the builder
style. Application code never types an `hx-` or `data-on:` swap attribute,
and never retypes the id as `#items`.

`push=True` on either makes the swap move the address bar to its URL, so
the view it arrives at (a filtered list, a detail) can be reloaded,
bookmarked and gone back to: `f.el("a", "get", url, attr("href", url),
text(title), push=True)`. Only a `get` is pushed, a pushed URL being one
the browser GETs on reload. htmx asks for it again on back with
`HX-Request-Type: full`, which `page_or_fragment` answers as a document.
`Fragment[Datastar]` refuses a push: Datastar has no history handling, so
a view that needs an address there is a plain link.

Escaping is named at every hole:

| call | for | escapes |
|---|---|---|
| `text(x)` | data inside an element | yes |
| `attr(name, x)` | data inside an attribute; writes the quotes | yes |
| `el`, `void`, `flag` | markup this code wrote | children are taken as given |
| `raw(x)` | markup this code wrote | no |

The builder's `h.text(...)` also takes bytes, so a page of many SQLite rows
can read each column into one buffer (`column_blob_into`) and make no
`String` per cell.

Request data passed as a bare string is an injection. `String` stays the
currency: a fragment finishes to a `String`.

### Vocabularies

The type parameter is the client library.

**`Fragment[Htmx]`** emits `hx-get`/`hx-post`/…, `hx-target` and `hx-swap`,
for htmx 4. Its verbs are `get`, `post`, `put`, `patch`, `delete` and
`query`. `header=csrf_header(token)` on `f.el` or `f.swap` writes
`hx-headers` beside the swap. The layer refuses a header name that is not a
token, and a value holding a control byte or a byte outside ASCII.

**`Fragment[Datastar]`** emits `data-on:EVENT="@verb('url')"` with no
target: Datastar morphs a `text/html` answer into the element whose id it
carries. The event follows the element: a form on `submit__prevent`, with
`{contentType: 'form'}` so its fields travel; a field on `change`; a link
or button on `click__prevent`; anything else on `click`. The URL sits
inside a JavaScript string, so one carrying `'`, `\`, CR or LF is refused;
`url_for` encodes them. `header=` is refused: Datastar spells a request
header inside the action, which the layer does not write.

What an application does differently under each:

| | `Fragment[Htmx]` | `Fragment[Datastar]` |
|---|---|---|
| an error a person may see | a fragment with its status (`page_or_fragment(..., status=422)`), since every 4xx is swapped | kept in the browser (`required`), since only a 200 is applied; `reply.problem` answers a client that bypasses it |
| a write's CSRF token | the header, `header=csrf_header(token)` | a form field, `csrf_input(token)` |
| a delete behind a login | `DELETE`, as any write | a POST ([a delete button](#a-delete-button)) |
| `refuse_signed_out` | its 401 swaps the login form in | its 401 is dropped, and the click does nothing |

**Your own.** `Vocabulary` is a trait an application may conform to:
`swap` writes the attributes, `h.open_kind()` says which element is open,
and a static `verbs()` names the verbs the library takes. The layer refuses
a verb outside that list before `swap` runs. `push_url` and
`request_header` refuse by default, so `push=True` and `header=` raise
under a vocabulary that does not spell them.

## A page or a fragment

```mojo
return page_or_fragment(req, render_list(items), Site("shop"))
```

`page_or_fragment` answers the bare fragment to a swap and the whole
document to a navigation, deciding from the request's headers, and names
all five in `Vary`. No view branches on a header.

| header | reading |
|---|---|
| `HX-Request-Type` | decides when present: `partial` a fragment, `full` a document. htmx 4 sends it on every request |
| `Datastar-Request: true` | a fragment |
| `HX-Request: true` | a fragment, unless one of the two below is beside it |
| `HX-History-Restore-Request: true` | a document |
| `HX-Boosted: true` | a document |

The third argument conforms to `PageShell`: a struct whose `wrap(fragment)`
returns the document, called only when a document was asked for. `status=`
sets the status, with its standard reason phrase.

## URLs

A route is a `comptime` constant given to the table and to `url_for`:

```mojo
comptime ITEM = "/items/:id"

v.add_read("GET", ITEM, detail)
var url = url_for(ITEM, String(id))
```

A misspelled constant is a compile error. `url_for` percent-encodes each
value and raises when the count of values is not the pattern's, when a
value is empty, and when one is `.` or `..`: each would reverse to another
route, the last two because a browser resolves a dot segment before it
sends the request.

A query string is `Query`, which encodes names and values the same way:

```mojo
var q = Query()
q.add("q", want.q)          # an empty value is skipped
q.add("page", String(page))
var url = q.on(url_for(ITEMS))   # /items?q=a%20b&page=2
```

`add` writes only what is set, so one filtered view has one address;
`add_empty` writes the pair whose presence is the meaning. A value that
came from a request is encoded byte by byte, so the URL is one
`Datastar.swap` accepts whatever the value held.

`Views[S](Mount("/shop"))` registers every pattern under a prefix, and
`mount.url_for(ITEM, ...)` puts the prefix in front. One `Mount` value does
both, so a table moved under a prefix keeps its links.

## A rendering kept until the data changes

`Cached` keeps one rendering and the clock value it was made at.
`conditional` puts an `ETag` over a response's body and answers 304 to a
GET that names it:

```mojo
def index(req: HTTPRequest, params: List[String], mut st: Store) raises -> HTTPResponse:
    var now = st.reader.data_version()
    if not st.rows.current(now):
        var body = render_rows(st.reader)
        _ = st.rows.fill(now, body^)
    return conditional(req, page_or_fragment(req, st.rows.body, Site("items")))
```

The clock is any number that differs once the data may have. For SQLite it
is `Connection.data_version()`, asked on a connection opened with
`open_readonly` beside the one that writes:

- Render through the connection the clock is asked on, and ask before
  rendering.
- The view fills a cache, so it registers with `add_write`.
- Each thread that serves builds its own state, so each has its own two
  connections and its own `Cached`. They serve what the others wrote, with
  nothing shared but the file.

The tag is a hash of the bytes sent. A page and its fragment have two
tags, and a commit to another table moves the clock and leaves both alone.
`conditional` adds `Cache-Control: no-cache` where the response names no
policy and keeps a policy the response names, and leaves any status but
200 and any method but GET and HEAD as they are. `apps/table_notes` in the
repository is a resource, the clock and the 304 over one SQLite file.

## What changed since a client last asked

The clock says that something was committed. `m0_sqlite`'s stamps say
what:

```mojo
install_stamps(writer)
watch(writer, "items")
```

From then on every row written to `items`, by this program or any other,
has one entry in `m0_changes` with the stamp of its last change (`seq`),
the stamp it was created at (`born`) and whether it was deleted (`gone`).
The rows above a stamp are one query:

```mojo
var q = st.reader.prepare(
    "SELECT c.row, c.seq, c.born, c.gone, i.name FROM m0_changes c"
    " LEFT JOIN items i ON i.id = c.row"
    " WHERE c.tbl = 'items' AND c.seq > ?1 ORDER BY c.seq"
)
q.bind_int(1, since)
```

- The client keeps the highest `seq` it was answered and asks from there.
  The server keeps nothing for it, so any thread answers.
- A client at stamp N has a row when `born <= N`. Send what is above a
  stamp whole: the rule holds only for a stamp that ended an answer.
- `prune_stamps` forgets deleted rows up to a stamp, and `raise_floor`
  puts every client below the floor at once. A client below
  `stamp_floor`, or above `stamp_head`, is told to read everything again.
  Read the floor, the head and the rows in one read transaction.
- A row that was in the table before `watch` appears in no answer until
  it is written.
- `stamp_of(db, "items")` is the highest stamp in one table.
- A process that derives something from the table keeps its place with
  `cursor(db, name)` and `advance(db, name, seq)`, the latter inside the
  transaction that writes what it derived. It registers before its first
  read (`advance` to 0) and deletes its row when it retires; between the
  two, `prune_stamps(db, slowest_cursor(db))` forgets nothing it still
  needs, and a retired process that kept its row stops pruning for good.

Three limits. A writer that uses `INSERT OR REPLACE` or
`UPDATE OR REPLACE` sets `PRAGMA recursive_triggers = ON`, or a row it
displaces is deleted unrecorded. A migration that rebuilds a table drops
the triggers; ask `watched` at startup. The table's key is
`INTEGER PRIMARY KEY` and the table is not `WITHOUT ROWID`. Because a
stamp can be bypassed, keep `Cached` on the clock.

A client holding a row that a bypass changed keeps its old title, since
nothing stamps the row again. `apps/table_notes` keeps a copy of each title
with triggers of its own (`notes_seen`), compares its first 100 rows with
their copies in the snapshot each answer is read in, and raises the floor
when they differ (SPEC N57), so every client starts over. Rows beyond those
100 are not checked.

`apps/table_notes` answers `GET /notes/changes?since=N` this way.

## Sessions

`m0_http.session` is a signed cookie and nothing else:
`v1.<kid>.<exp>.<subject>.<tag>`, HMAC-SHA256 over the rest.
`issue_session` signs one, its expiry in Unix seconds (it raises on a
timestamp in milliseconds, which would make a cookie that never verifies),
`verify_session` refuses in the order malformed,
unknown key, bad signature, expired, and `session_cookie_line` builds the
`Set-Cookie`. `csrf_token` is a MAC over the session's own tag, so it needs
no storage. Keys rotate through a ring: a session ends at its expiry, or
when its key leaves the ring.

There is no session store and no password hashing; the application supplies
the identity.

### A login

`m0_http.login` is one user behind that cookie:

```mojo
var login = Login.from_env("APP", "shop-session")   # APP_KEY, APP_PASSWORD, APP_SECURE

var session = st.login.session_of(req)                # a view's first lines
if not session.ok:
    return refuse_signed_out(req, LOGIN, render_login(""))
var refused = csrf_refusal(req, form(req), session, url)   # and a write's
if refused:
    return refused.take()
```

- `Login.from_env(PREFIX, cookie)` reads `PREFIX_KEY` (`LOGIN_KEY_MIN`
  bytes at least; `openssl rand -hex 32` makes one), `PREFIX_PASSWORD` and
  `PREFIX_SECURE`, with `PREFIX_KEY_PREV`, `PREFIX_USER` and `PREFIX_TTL`
  optional, and raises naming what is missing or malformed. Read it in
  `main` before `serve` and exit 78 on the error, so `--doctor` refuses
  what the run would.
- `PREFIX_SECURE` is stated, never assumed: `1` wherever the application
  is served over HTTPS, so the session cookie carries `Secure`, and `0`
  over plain http such as `http://localhost`. The server cannot see the
  scheme a proxy terminated, and a cookie without `Secure` behind an HTTPS
  redirect travels in clear on a visitor's first `http://` request.
- `sign_in(user, password)` is the credential check and the session in one
  call: None for the wrong pair, else `.session` (the subject and CSRF
  token a page renders) and `set_cookie(resp)`. `sign_out(resp)` expires
  the cookie.
- `refuse_signed_out` answers a navigation with a 303 to the login page and
  a swap with a 401 carrying the form; what each library does with it is
  under [Vocabularies](#vocabularies).
- An agent, or any program, signs in with `PREFIX_API_KEY`, which is optional
  (`openssl rand -hex 32` makes one). Your views don't change, and its writes
  need no CSRF token:

  ```bash
  curl -H "Authorization: Bearer $APP_API_KEY" -d title=milk http://localhost:8080/items
  ```

  The key can do everything the user can. Change it to lock a program out; the
  user stays signed in. Without it, a program that sends a wrong key or asks
  for JSON gets a 401 instead of the login page.
- `csrf_refusal` answers 403 unless a write carries this session's token:
  the `X-CSRF-Token` header, else the form's `csrf` field, never the query
  string. `csrf_input(token)` and `csrf_header(token)` write the two.
- `no_store(resp)` marks an answer the session chose as not cacheable.

`m0 new NAME --template auth` writes an application on it, and so does
`apps/fragment_notes` in the repository.

`m0_http.grant` verifies a signed, expiring permission to open one stream
channel, bound to a session cookie. It is how a Python application behind
`m0serve` authorizes a held stream it does not serve itself.

## An agent's tools

An agent can call the routes you choose, over MCP. Name each one after its
route is in the table:

```mojo
v.resource(TASKS, list=index, create=create, show=show, update=update)
v.tool("find_tasks", "Find tasks by title", "GET", TASKS, "q", "page")
v.tool("read_task", "One task", "GET", TASKS + RESOURCE_ITEM)
v.tool[Task]("add_task", "Add a task", "POST", TASKS)
v.tool[Task]("change_task", "Change a task", "PUT", TASKS + RESOURCE_ITEM)
```

`find_tasks` sends `q` and `page`, which its view reads from the query. The
last two send [a form's fields](#a-forms-fields), and the agent is told the
limits a browser is. A `:id` is an argument without being named. The view gets
an ordinary request and doesn't change; what it answers is the tool's result.

A view that reads JSON, as a Datastar action's signals are, takes them with
`json_body=True`: the arguments arrive as one JSON object, each value as the
agent wrote it. One that answers an agent in text is asked for it with
`accept`:

```mojo
v.tool[Order]("place_order", "Place an order", "POST", ORDERS, json_body=True)
v.tool("read_board", "The board, as text", "GET", BOARD, accept="text/plain")
```

An argument named in the line is described to the agent as a string. A view
that reads a number from JSON should describe it with `v.tool[T]`, whose
fields say what each is; told "string", a model may send `"5"`. A GET or a
DELETE has no body, so JSON for one is refused as the table is built.

```bash
claude mcp add --transport http tasks http://localhost:8080/mcp --header "Authorization: Bearer $APP_API_KEY"
```

- **Answer a form that has errors with 422**, as above, and the agent is told
  that the call failed. One sent as 200 isn't marked as a failure.
- An argument the tool doesn't take is refused, naming the ones it does, so a
  misspelled field isn't a change that quietly changed nothing.
- A view that raises is that call's error, which the agent is told; the
  request still answers.
- Behind [a login](#a-login), a call needs the API key. The list of tools
  doesn't: their names and descriptions are public.
- Without a login, anyone who can reach the server can call its tools, as they
  can its pages. Another site's page can't: a request with an `Origin` is refused.
  So is every MCP client that runs in a browser, since a browser sends one.
- A call carries the client's `Authorization` and never its cookie, so a
  session that lives in a cookie isn't the tool's.
- The view is asked for a fragment, which is shorter than a page. A tool can't
  answer with a file or a stream.
- A hook of your own, such as `before_request`, sees `POST /mcp` and not the
  tool's route. Check a session in the view.

Claude Code and the official TypeScript client (2.4.0) were tried on 2026-12-04.
Connectors on claude.ai weren't.

## A live page

A page open in a browser can follow the data with no code of its own. Mark
its route, and give the page the attribute that opens its stream (the
`board` scaffold is written this way):

```mojo
v.add_read("GET", TASKS, index)     # index answers page_or_fragment(req, html, Site())
v.live(TASKS)

def wrap(self, fragment: String) raises -> String:    # Site, the page's PageShell
    return String(
        '<!doctype html><script type="module" src="', DATASTAR_CDN, '"></script>',
        "<body ", attr("data-init", LIVE_INIT), ">", fragment,
    )
```

`LIVE_INIT` is a Datastar action: it asks for the page's own address again,
as a stream, and opens it again whenever it ends. That request is answered on
the loop. The view runs as it would for a fragment, and the stream's first
event is what it answered. After that:

- **After every write, every loop asks again.** A write is any request but a
  GET, HEAD or OPTIONS, answered by a view on any loop or pool thread. The
  other loops and workers are woken over the bus. The view runs once for each
  distinct request that tabs sent, and its answer goes to those tabs only if
  its bytes changed.
- **Tabs share an answer only when they sent the same request:** the same
  path and query, every header, and the same cookies. Each signed-in user's
  tabs are a page of their own.
- **A tab is sent only the newest page,** when its socket can take one.
  Nothing is queued for a tab, and nothing is replayed: a tab that comes back
  is sent the page as it is now, after a restart too.
- **An answer that isn't a 200 is not sent.** A tab signed out elsewhere
  keeps what it shows. When the stream opens, such an answer (a redirect to
  the login, a 404) is given as it is.
- **The fragment's root needs an `id`.** Datastar morphs it into the page by
  that id.

The limits:

- **Every open page is asked for again after every write,** whether the write
  touched it or not, since nothing says which pages a write affects. Every
  other request on the loop waits while it runs, a millisecond at a time.
- **A write by another program,** such as a script or a second server on the
  same database, reaches no tab until the application answers a write of its
  own.
- **A change with no write behind it,** such as a clock's, reaches no tab.
  That is a producer's work: `m0 new --template producer` writes one.
- **Datastar only.** The stream's events are `datastar-patch-elements`, which
  htmx doesn't read.
- **The host's `ViewsApp` only.** A table that anything else dispatches
  answers the stream's request 501.
- **On macOS, run `--workers` if many tabs may connect at once,** as they do
  after a restart. One loop renders each tab's page as it takes the
  connection, a burst can outrun it, and macOS resets the connections past
  a listener's queue of 128 (SPEC C12). Workers cost more CPU under writes
  (measured below), since each asks again for the pages its own tabs hold.

Measured once on an Apple M4 (macOS 27.2.1, Mojo 1.2.0, 2026-12-05), with
1,000 tabs open on 100 projects' pages, ten renames a second, and the load
generator on the same machine:

- <!-- observed: experiments/live-pages/results-2026-12-05.json -->m0 used 0.095 of a core, and a tab had the new title at a p99 of 14.12 ms
  after the rename was sent.
- <!-- observed: experiments/live-pages/results-2026-12-05.json -->Go 1.26 with Datastar's SDK, used as its examples use it (every tab's page
  rendered again on any change), used 1.1373 cores at a p99 of 24.12 ms. m0
  used 0.084 times as much.
- <!-- observed: experiments/live-pages/results-2026-12-05.json -->Go written to render once a write, only for the tabs of the project
  written, used 0.0133 cores, 0.14 times m0's, at a p99 of 1.63 ms. That is
  what knowing which pages a write affects is worth.
- <!-- observed: experiments/live-pages/results-burst-2026-12-05.json -->With 1,000 tabs connecting back to back, one loop refused 102 to 316
  of them in each of five bursts, and `--workers 4` refused none. Go on one
  core refused 173 to 221, and on ten, none.
- <!-- observed: experiments/live-pages/results-2026-12-05-workers.json -->Under `--workers 4`, run once, every tab had every title, at a p99 of
  12.14 ms, and the workers used 0.2333 cores against one loop's 0.1117.
- Phoenix LiveView wasn't measured. The programs and every run are in
  `experiments/live-pages/`.

## Streams

A view opens a Server-Sent Events stream by subscribing the connection's
slot to a registry, and must run on the loop (`add_write(...,
on_loop=True)`). Two streams, for two kinds of state:

**A `Feed`** is for a table that remembers what changed
([above](#what-changed-since-a-client-last-asked)). Its event ids are the
application's stamps, the server keeps one number per subscriber, and a
reconnect is the application's own query:

```mojo
def refresh(mut self) raises:              # on the ViewState
    var now = self.reader.data_version()
    if now == self.clock and not self.feed.lagging():
        return
    self.clock = now
    self.reader.begin()                    # one snapshot: head, floor, rows
    try:
        var head = stamp_head(self.reader)
        for slot in self.feed.behind(head):
            var at = self.feed.at(slot)
            var to = at
            var frames = delta_frames(self.reader, at, to)   # the application's
            if to == at:
                self.feed.skip(slot, head)
            else:
                _ = self.feed.send(slot, to, frames)
        self.reader.commit()
    except e:
        self.reader.rollback()
        raise e^

def tick(mut self, now_ms: Int):           # the trait's: it does not raise
    try:
        self.refresh()
    except e:
        print("feed:", e)

def events(req: HTTPRequest, params: List[String], mut st: Store) raises -> HTTPResponse:
    return st.feed.open(req, "items")      # the next tick sends what it lacks
```

The tick is off by default: `--app-tick-ms` (`M0_APP_TICK_MS`) is 0. A
state that fans out from `tick` needs a period, given on the command line
or set in `main` before `serve`, as `apps/table_notes` sets it:
`if config.app_tick_ms == 0: config.app_tick_ms = 50`.

The state forwards the stream hooks to the feed
([the host](MOJO_HOST.md#what-an-application-supplies)), and with
`take_ready_streams` each pass drains only the slots the feed sent a
delta to. A delta is sent whole: one that does not fit beside what a slow
subscriber still holds waits, the subscriber is left out of `behind`
until its socket drains, and the next asks from where that subscriber
stands. A page that renders the view again opens its feed again from
that rendering's stamp. Below the floor, or at a number this database
never gave, the application answers with the view whole.
`apps/table_notes` does this for its list, with htmx 4's `htmx.swap`
applying each row's `hx-swap-oob`.

**A `DatastarStream`** is for state the server computes and publishes. A
`Producer` ([the host](MOJO_HOST.md)) publishes frames to every worker.
The rules the `producer` scaffold follows:

- Every frame is the whole state. A slow reader's outbox drops frames, and
  the next whole frame heals it.
- `DatastarStream(send_latest=True)` gives a new subscriber the newest
  frame at once, and a reader whose outbox dropped one the newest as soon
  as it drains (SPEC I44).
- `stream.open(req, url, compress=True)` sends the stream in zstd to a
  client that accepts it: one context for the stream's life, so a frame
  that repeats the markup before it costs a fraction of its size. A
  client that did not offer zstd reads the stream as written, and so does
  every client of a box without libzstd (SPEC I45).
- <!-- observed: docs/notes/compressing-a-stream.md, "What step 6 measured" -->Each compressed subscriber costs the loop its own compression of every
  frame and a context of about 160 KB. On blobs's whole-state frames that
  was 3.4:1, for 2.6 times the loop's CPU at 100 subscribers on an M4
  core. On a Fly shared-cpu-1x each compressed subscriber cost 12 times a
  plain one.
- The registry's capacity is at least `ctx.capacity`.
- What workers and the producer share lives on the `page_slots` page.

A view sends through the same stream:
`st.stream.patch_elements(EVENTS, render_list(st))` numbers one frame and
queues it for this process's subscribers. The view runs `on_loop=True`,
as does every view that reads or writes what the stream sends: a pool
thread's state has a stream that nothing drains ([Views](#views)). Other
workers' subscribers are reached through the bus, which takes an
`AppHandler` of the application's own
([the host](MOJO_HOST.md#what-an-application-supplies)). `producer` sends
from a producer. A page that should follow every write needs no stream of
the state's own: [a live page](#a-live-page) is sent again after any write,
which is how the `board` scaffold reaches every tab.

## A delete button

A button on every row of a `Fragment[Datastar]` list, and the view it
calls:

```mojo
comptime Frag = Fragment[Datastar]
comptime ITEM = "/items/:id"

def render_list(items: Items) raises -> String:
    var f = Frag("items")
    var rows = String()
    for i in range(len(items.ids)):
        var url = url_for(ITEM, String(items.ids[i]))
        rows += el("li", "", text(items.titles[i]),
            f.el("button", "delete", url, attr("aria-label", "delete"), "&times;"),
        )
    f.raw(el("ul", "", rows))
    return f^.finish()

def delete(req: HTTPRequest, params: List[String], mut items: Items) raises -> HTTPResponse:
    var i = items.find(reply.param_int(params[0]))
    if i >= 0:
        items.remove(i)
    return page_or_fragment(req, render_list(items), Site("items"))

v.add_write("DELETE", ITEM, delete, on_loop=True)
```

The button is written as

```html
<button aria-label="delete" data-on:click__prevent="@delete(&#x27;/items/3&#x27;)">&times;</button>
```

and a click sends `DELETE /items/3?datastar=…` with no body. Datastar
puts a DELETE's signals in the query string as JSON, including whatever
has been typed into a `data-bind` field; a signal whose name starts with
`_` is not sent. The view reads only its `:id`.

The answer is the list, at 200, and Datastar morphs it into the page by
its id. An id that is already gone gets the list too, so a tab rendered
before another tab deleted the row catches up. A 404 would be dropped,
and the deleted row would stay on that tab.

**On a live page**, as in the `board` scaffold, every open tab is sent the
list after the write, including the one that clicked. So the view answers
204, which Datastar ignores:

```mojo
def delete(req: HTTPRequest, params: List[String], mut st: Board) raises -> HTTPResponse:
    _ = st.remove(reply.param_int(params[0]))     # the state's own: False if absent
    return reply.no_content()
```

With a stream of the state's own, the view publishes the list first:
`_ = st.stream.patch_elements(EVENTS, render_list(st))`.

**Behind a login** a Datastar delete is a POST. `Fragment[Datastar]`
writes no header and a DELETE's fields go in the query string, so
`csrf_refusal` finds no token: the DELETE is answered 403, which Datastar
drops, and the button does nothing. A form posting to a route of its own
sends the token in the body:

```mojo
comptime ITEM_DELETE = ITEM + "/delete"

f.el("form", "post", url_for(ITEM_DELETE, String(id)), attr("class", "delete"),
    csrf_input(session.csrf),
    el("button", attr("aria-label", "delete"), "&times;"),
)

v.add_write("POST", ITEM_DELETE, delete, on_loop=True)
```

The view starts the way every write does: the session, then
`csrf_refusal(req, form(req), session, req.uri.path)` ([a login](#a-login)).

## Not built

A template engine, middleware, named route parameters, multipart parsing, a
session store and a password KDF. Each is a row of
[Decisions](DECISIONS.md) with the condition that would retire it. For an
application that needs an ORM and an admin, Django behind
[m0serve](RUNNING.md) is the answer, and [the ramp](MOJO_RAMP.md) is how
the two share a process.

The capability rows are section N of [Capabilities](SPEC.md), with O25 to
O27 for the clock and stamps and I44 and I45 for a `DatastarStream`.
