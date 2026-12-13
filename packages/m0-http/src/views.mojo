"""A URL table that names view functions directly, and the service that runs it.

`Router` answers *which* route matched, as an integer. Turning that integer
back into code used to be every app's own business, and the Mojo apps in
this tree all did it the same way: a `comptime H_GET = 2` block, a
`router.add("GET", "/notes/:id", H_GET)` call, and an
`if m.handler_id == H_GET: return self._get_one(...)` chain. The URL and
the code that answered it were three edits apart, and nothing checked
that they agreed — `apps/notes_api`'s chain ended in a bare
`return self._delete(req, id)`, so a route added without a matching arm
would not have 404'd, it would have deleted. Both notes apps now register
through this table, which has no chain to fall through.

This module removes the integer from the app's view. `add_read` and
`add_write` take the function, assign the id themselves and store the two
together, so a route cannot be registered without a view or point at the
wrong one. What an app writes is the mapping and nothing else:

```mojo
views.add_read("GET", "/notes", list_notes)
views.add_write("POST", "/notes", create_note)
```

A **view** is a plain function — not a method, not a struct, not a trait
conformance:

```mojo
def note_detail(
    req: HTTPRequest, params: List[String], store: AppState
) raises -> HTTPResponse:
    ...
```

Three arguments rather than Python's one, and each is a constraint of the
language rather than a taste:

- `req` is **borrowed**, so passing it costs nothing and the view type
  names no origin. A wrapper struct holding a `Pointer[HTTPRequest, o]`
  would put `o` in the stored function type and the table could no longer
  be one uniform list; a wrapper that *owned* the request would copy it
  per dispatch, which is the allocation `Router.match` is written to
  avoid. So captured parameters ride beside the request instead of inside
  it.
- `params` carries the `:id` captures in registration order, borrowed
  from the `MatchResult`. `reply.param_int` is the usual next call. The
  positions are the residual weakness of this design and the module
  docstring's last section says why they stay.
- `state` is what Django reaches through a module-level global. Mojo has
  no global `var`, and this framework could not use one anyway: under
  `--threads` a `WSGIApp`, an `SSERegistry` and an m0-sqlite `Connection`
  are per-thread by rule, so the thing a view needs is the *caller's*
  state, handed in. The parameter is that rule made visible.

## Reading views cannot write

There are two tables, and registering a view means saying which it is.
A view added with `add_read` receives the state **borrowed**, so a write
to it does not compile; `add_write` receives it `mut`. Nothing infers this
from the method — a GET that bumps a counter is ordinary and registers as
a write — but having to name it is the point, and it is checked rather
than documented.

This is the one place the translation gains something Python cannot state.
Django has no way to say a view does not write, and this framework has a
specific reason to care: shared mutable state across serving threads is a
measured 0.7x cliff (docs/notes/wsgi-vs-asgi-history.md §5), so which
views mutate is a question the deployment shape actually asks.

## A GET route answers HEAD

RFC 9110 has a server that answers GET answer HEAD (§9.1), and
`Router.match` does it for both tables: a HEAD that no route registers for
its path reaches the view a GET would, and the server drops the body and
keeps the GET's `Content-Length`. It is the GET's view, a writing one
included, as in Flask and Starlette; a stream a HEAD opens ends at its head
and leaves no subscriber (L27). A route registered for HEAD itself wins over
its own table's GET, the loop table being asked first for HEAD as for every
method, and `Allow` names HEAD beside GET.

## A table knows where it is mounted

`Views[S](Mount("/native"))` registers every pattern under the prefix, so
the table matches the paths the loop actually routes to it under
`--mount /native=mojo`, and `Mount.url_for` reverses to those same paths.
The default is the root, where the prefix is empty and nothing changes.
The state an app hands its views is the natural carrier for the same
`Mount` value, so a renderer reaches `st.at.url_for(NOTE, id)` and never
spells the prefix; the `Mount` docstring says why a table that did not
know it is a dead link nobody sees until it is clicked.

## A route's placement is a property of the route

Under a handler pool (`M0_BLOCKING_THREADS` on the Mojo host, or a
`--mount X=mojo` lane under `m0serve`) every view runs on a pool thread
unless it says otherwise, and two kinds of route must not: one that
touches what only the event loop drains -- a view that subscribes a slot
to a stream registry, which a pool thread's own registries would hold and
nothing would drain (`mojo_pool.mojo` refuses it 409) -- and one that must
answer while the pool is saturated, `/health` above all. `add_read` and
`add_write` take `on_loop=True` for those: the route stays in the table
(one `Allow`, one `url_for`, one 404), and `answer_on_loop(req, state)`,
which `ViewsApp.before_request` and `ViewService.before_request` call,
answers it ON THE LOOP with the loop instance's state before the request
becomes a job. `add_loop` stays the stateless form. With no pool nothing
changes: `before_request` answers it a hair earlier than `dispatch` would.

Placement never changes which route answers. The loop's routes sit in a
second router, so the two would disagree where both match a path -- an
`on_loop` `/items/:id` registered after `/items/new` capturing `new` on the
loop, or a stateless `/health` losing in `dispatch` to a `/:page` after it
-- and registration order decides instead, as it does within one router:
`answer_on_loop` declines a path whose first route is not on the loop, and
`dispatch` answers a stateless route registered before its match.

`m0serve` cannot honour the flag. Its loop handler is `WSGIHandler`, which
holds no Mojo table, so a mounted table's loop routes -- `add_loop` and
`on_loop` alike -- are answered on a pool thread by `dispatch`, bytes
identical, one round trip later, with THAT thread's state. Recorded rather
than built (DECISIONS D32): the divergence is latency under a full lane,
not a stall, and `smoke-ramp` measures it on both hosts.

## A resource is its routes, named once

A table over a collection of rows registers the same routes every time: a
list, a form and the POST that creates, one row, a form and the PUT that
updates, a DELETE. Two applications wrote them out by hand, five times in
one of them, with the same seven view names in every module.
`resource(NOTES, list=index, create=create, show=detail, ...)` is that
registration, and nothing else: the views stay free functions, a slot left
out registers nothing, and the patterns are `NOTES` and three suffixes
(`RESOURCE_NEW`, `RESOURCE_ITEM`, `RESOURCE_EDIT`) an application joins
once into the constants it gives `url_for`.

What it names that the layer had not is the twin of the update. A plain
HTML form sends GET or POST, so an edit form answered with a 303 -- the
default, a swap being the exception -- cannot reach a PUT. `update`
registers for `PUT pattern/:id` and for `POST pattern/:id/edit`, the URL
the form was served from, so the form posts to where it is.

## Views are stored as thin function pointers

`fn` is gone in Mojo 1.0 and a function type spells `def (...) -> ...`,
but that type is an existential and is not `Movable`, so it cannot go in a
`List`. The compiler's own error message names the storable one:
`raises thin`. A capturing closure is not thin either, which means there is
no way to wrap a view in a decorator and put the result back in the table.
Guards are therefore written as early returns inside the view — the shape a
flat, readable view wanted anyway.

## What positional parameters cost, and why they stay

`params[0]` is an index, and an index can drift against the pattern the
same way a handler id drifted against its dispatch arm: insert a segment
before an existing capture and every view reading that route silently
shifts by one. The router already carries the names — `add` stores `:name`
minus the colon, and says in a comment that matching never reads it — so a
named lookup is not a data problem.

It is a type problem. A `RouteParams` that *borrowed* the names needs a
`Pointer`, so an origin as a struct parameter, and origins are not
spellable as struct parameters on the pinned toolchain (probed: none of
`ImmutableAnyOrigin`, `Origin[False]`, `Origin[False]._mlir_type` or
`type_of(MutUntrackedOrigin)` resolve). One that *owned* them allocates a
`String` per name per request, doubling what a matched route allocates, on
a hot path whose docstring exists to say it allocates nothing on a miss.
Passing names as a fourth borrowed argument is free but puts two adjacent
`List[String]` arguments in every signature, which is its own footgun.

So positions stay, and the mitigation is a convention rather than a type:
a view with more than one capture names them on its first lines, which
localises the damage to those lines instead of spreading it through the
body.
"""

from std.sys import stderr
from m0_server.header import HeaderKey
from m0_server.http import HTTPRequest, HTTPResponse
from m0_server.service import HTTPService

from .draft import Draft, Fields, text_control
from .reply import empty, problem
from .router import MatchResult, Mount, Router, _list_contains, reverse
from .tools import MCP_PATH, Tool, answer_tools


comptime RESOURCE_NEW = "/new"
"""What `Views.resource` appends to a collection's pattern for the form
that creates a row. With the two below, the suffixes an application gives
`url_for`: `comptime NOTE = NOTES + RESOURCE_ITEM`."""
comptime RESOURCE_ITEM = "/:id"
"""The suffix of one row."""
comptime RESOURCE_EDIT = "/:id/edit"
"""The suffix of the form that updates a row, and of the POST a plain
form sends it to."""


comptime LOOP_STATELESS: UInt8 = 0
"""A loop-router entry that is an `add_loop` view: no state, any host."""
comptime LOOP_READ: UInt8 = 1
"""An `add_read(..., on_loop=True)` view: answered on the loop with the
loop instance's state borrowed, by a host whose loop handler holds it."""
comptime LOOP_WRITE: UInt8 = 2
"""An `add_write(..., on_loop=True)` view: the same, state `mut`."""
comptime LOOP_TOOLS: UInt8 = 3
"""`POST /mcp`, when the route of one of its tools is a loop route."""


struct Views[S: Movable]:
    """A `Router` and the view functions its handler ids stand for.

    Parameterized on the application's state type, which every view of a
    given table receives as its third argument.
    """

    comptime ReadView = def (
        HTTPRequest, List[String], Self.S
    ) raises thin -> HTTPResponse
    """A view that does not write: the state arrives borrowed."""

    comptime WriteView = def (
        HTTPRequest, List[String], mut Self.S
    ) raises thin -> HTTPResponse
    """A view that may write: the state arrives `mut`."""

    comptime LoopView = def (HTTPRequest, List[String]) thin -> HTTPResponse
    """A view answered on the EVENT LOOP, before the request becomes a job.

    It receives **no state**, which is what lets EVERY host answer it on
    the loop: under `--blocking-threads` each pool thread owns a whole
    handler of its own, built on the thread that will use it
    (`mojo_pool.mojo`: "Nothing in a handler is shared between pool threads
    unless the handler itself shares it"), and the loop has its own -- so
    on `m0serve`, whose loop handler holds no Mojo table, a loop route is
    answered by `dispatch` on a pool thread instead, and a view with no
    state answers the same bytes from either. A route that needs the
    LOOP instance's state -- a stream open, or a read of what the loop
    keeps -- is `add_read`/`add_write` with `on_loop=True`, which only a
    host whose loop handler holds the table (`ViewsApp`) answers there.

    Non-raising, because `HTTPService.before_request` is.
    """

    var _router: Router
    """Private: a route registered here without a view would index the
    tables below out of bounds, which in a release build is a call through
    whatever is there. `add_read`/`add_write` are the only way in;
    `allow_header` is the one thing an app needed from it."""

    var _loop_router: Router
    """Loop routes only, kept apart from `_router` on purpose.

    `before_request` runs for every request, so matching loop routes against
    the whole table would route twice on every request that is not one. A
    second router holding one or two routes makes the loop's check a scan of
    one or two routes instead. `dispatch` still knows it: a loop route in
    the wrong method is a 405 with the merged `Allow`, and a loop route that
    reaches `dispatch` at all — a handler that forgot to wire
    `before_request` — is answered there, one round trip slower.
    """

    var _reads: List[Self.ReadView]
    var _writes: List[Self.WriteView]

    var _is_read: List[Bool]
    """Indexed by the handler id: which table `_slot` indexes."""
    var _slot: List[Int32]
    """Indexed by the handler id: the position within that table.

    The router's id space is one list; the two view tables are separate
    because their types differ. These two arrays are what joins them, and
    only `add_read`/`add_write` write to them — which is what keeps a route
    from ever naming a view that is not there.
    """

    var _loops: List[Self.LoopView]

    var _loop_kind: List[UInt8]
    """Indexed by the LOOP router's handler id: `LOOP_STATELESS` (a
    `LoopView` in `_loops`), `LOOP_READ` or `LOOP_WRITE` (an `on_loop`
    route, whose view sits in `_reads`/`_writes` at `_loop_slot`)."""
    var _loop_slot: List[Int32]
    var _loop_rank: List[Int32]
    """Indexed by the LOOP router's handler id: where the route stands in
    the main router's registration order. An `on_loop` route's is its own
    id there; a stateless route's, which the main router does not hold, is
    how many main routes were registered before it. `_registered_before`
    compares a match of each table by it."""

    var _tools_id: Int
    """The main router's id for the tools route, -1 before the first tool."""

    var _not_found: Optional[Self.ReadView]

    var _pool_routes: List[String]
    """`METHOD /pattern` of every `add_read`/`add_write` route WITHOUT
    `on_loop`: the views a pool thread answers with a state of its own
    (`pool_state_routes`)."""

    var _tools: List[Tool]

    var _live: Router

    var mount: Mount
    """Where this table is mounted; every pattern registers under it."""

    def __init__(out self, mount: Mount = Mount()):
        self.mount = mount
        self._router = Router()
        self._loop_router = Router()
        self._reads = List[Self.ReadView]()
        self._writes = List[Self.WriteView]()
        self._is_read = List[Bool]()
        self._slot = List[Int32]()
        self._loops = List[Self.LoopView]()
        self._loop_kind = List[UInt8]()
        self._loop_slot = List[Int32]()
        self._loop_rank = List[Int32]()
        self._tools_id = -1
        self._not_found = None
        self._pool_routes = List[String]()
        self._tools = List[Tool]()
        self._live = Router()

    def add_read(
        mut self,
        method: String,
        pattern: String,
        view: Self.ReadView,
        *,
        on_loop: Bool = False,
    ):
        """Register a view that does not write. State arrives borrowed.

        `on_loop=True` keeps it on the event loop under a pool (module
        docstring, "A route's placement is a property of the route").
        """
        self._router.add(method, self.mount.join(pattern), len(self._is_read))
        self._is_read.append(True)
        self._slot.append(Int32(len(self._reads)))
        if on_loop:
            self._place_on_loop(method, pattern, LOOP_READ, len(self._reads), len(self._is_read) - 1)
        else:
            self._pool_routes.append(method + " " + self.mount.join(pattern))
        self._reads.append(view)

    def add_write(
        mut self,
        method: String,
        pattern: String,
        view: Self.WriteView,
        *,
        on_loop: Bool = False,
    ):
        """Register a view that may write. State arrives `mut`.

        `on_loop=True` as for `add_read`: the view that subscribes a slot
        to a stream registry is the usual one, since a stream begun on a
        pool thread has no producer the loop can drain.
        """
        self._router.add(method, self.mount.join(pattern), len(self._is_read))
        self._is_read.append(False)
        self._slot.append(Int32(len(self._writes)))
        if on_loop:
            self._place_on_loop(method, pattern, LOOP_WRITE, len(self._writes), len(self._is_read) - 1)
        else:
            self._pool_routes.append(method + " " + self.mount.join(pattern))
        self._writes.append(view)

    def resource(
        mut self,
        pattern: String,
        *,
        list: Optional[Self.ReadView] = None,
        new: Optional[Self.ReadView] = None,
        create: Optional[Self.WriteView] = None,
        show: Optional[Self.ReadView] = None,
        edit: Optional[Self.ReadView] = None,
        update: Optional[Self.WriteView] = None,
        delete: Optional[Self.WriteView] = None,
    ):
        """Register a collection and its rows under `pattern`, each view
        named for what it does (module docstring, "A resource is its
        routes, named once"). Every slot is optional; an empty one
        registers nothing, so its method is a 405 or its path a 404.

            GET    pattern            list
            GET    pattern/new        new      the form that creates
            POST   pattern            create
            GET    pattern/:id        show
            GET    pattern/:id/edit   edit     the form that updates
            PUT    pattern/:id        update
            POST   pattern/:id/edit   update   the same view: a form cannot PUT
            DELETE pattern/:id        delete

        The reading slots take a view that does not write and the others
        one that may, which is the table's rule and not this method's. A
        view the slot's kind does not fit -- a list that fills a cache as
        it answers -- registers through `add_write` on the same pattern,
        its slot left empty.
        """
        var item = pattern + RESOURCE_ITEM
        var item_edit = pattern + RESOURCE_EDIT
        if list:
            self.add_read("GET", pattern, list.value())
        # Before `show`: the router answers with the first route that
        # matches, and `:id` would capture `new`.
        if new:
            self.add_read("GET", pattern + RESOURCE_NEW, new.value())
        if create:
            self.add_write("POST", pattern, create.value())
        if show:
            self.add_read("GET", item, show.value())
        if edit:
            self.add_read("GET", item_edit, edit.value())
        if update:
            self.add_write("PUT", item, update.value())
            self.add_write("POST", item_edit, update.value())
        if delete:
            self.add_write("DELETE", item, delete.value())

    def live(mut self, pattern: String):
        """Keep an open page of this `GET` route up to date (`live.mojo`)."""
        self._live.add("GET", self.mount.join(pattern), 0)

    def has_live(self) -> Bool:
        return self._live.route_count() > 0

    def is_live(self, path: String) -> Bool:
        return self._live.match("GET", path).matched

    def tool(
        mut self,
        name: String,
        about: String,
        method: String,
        pattern: String,
        *arguments: String,
        json_body: Bool = False,
        accept: String = "application/json",
    ) raises:
        """Let an agent call a route that is already in the table, over MCP at
        `POST /mcp` (`tools.mojo`). `arguments` are the fields its view reads
        from the query or the form, the pattern's captures being arguments
        without being named; each is described to the agent as a string.

        `json_body` sends them as a JSON object instead, each value as the
        agent wrote it, for a view that reads JSON (a Datastar action's
        signals); a GET or a DELETE has no body to send it in. `accept` is
        what the call asks the view for, `text/plain` for a view that
        answers an agent in text."""
        self._add_tool(Tool(
            name, about, method, self.mount.join(pattern), [text_control(a) for a in arguments],
            json_body=json_body, accept=accept,
        ))

    def tool[T: Fields](
        mut self,
        name: String,
        about: String,
        method: String,
        pattern: String,
        *,
        json_body: Bool = False,
        accept: String = "application/json",
    ) raises:
        """The same for a view that reads a `Draft[T]`: the arguments, and
        what each may be, are what `T.fields` says of a form. With
        `json_body`, this is how a view that reads JSON numbers or booleans
        describes them as such."""
        self._add_tool(Tool(
            name, about, method, self.mount.join(pattern), Draft[T]().controls.copy(),
            json_body=json_body, accept=accept,
        ))

    def _add_tool(mut self, var tool: Tool) raises:
        # What a URL would escape is what a client refuses in a name.
        if reverse("/:name", [tool.name]) != "/" + tool.name or tool.name in [t.name for t in self._tools]:
            raise Error("a tool needs a name of its own, of letters, digits, `_` and `-`: `", tool.name, "`")
        if tool.json_body and tool.method in ["GET", "DELETE"]:
            raise Error(
                "the tool `", tool.name, "` sends JSON, which a ", tool.method, " has no body for: its arguments go in the query"
            )
        if not tool.accept:
            raise Error("the tool `", tool.name, "` asks for nothing: `accept` names a media type")
        var on_route = self._loop_router.match(tool.method, tool.pattern)
        var on_loop = on_route.matched and not self._registered_before(
            self._router.match(tool.method, tool.pattern), on_route
        )
        if not on_loop and not self._router.match(tool.method, tool.pattern).matched:
            raise Error("the tool `", tool.name, "` needs a route first: ", tool.method, " ", tool.pattern)
        var path = self.mount.join(MCP_PATH)
        if len(self._tools) == 0:
            if self._router.match("POST", path).matched:
                raise Error("tools are answered at POST ", path, ", which has a view")
            self._tools_id = len(self._is_read)
            self._router.add("POST", path, self._tools_id)
            self._is_read.append(False)
            self._slot.append(-1)
        if on_loop and not self._loop_router.match("POST", path).matched:
            self._place_on_loop("POST", MCP_PATH, LOOP_TOOLS, -1, self._tools_id)
        self._tools.append(tool^)

    def _place_on_loop(
        mut self, method: String, pattern: String, kind: UInt8, slot: Int, rank: Int
    ):
        """Register the route in the loop router too, naming which table
        and slot its view lives in, and its place in registration order."""
        self._loop_router.add(method, self.mount.join(pattern), len(self._loop_kind))
        self._loop_kind.append(kind)
        self._loop_slot.append(Int32(slot))
        self._loop_rank.append(Int32(rank))

    def _registered_before(self, main: MatchResult, loop: MatchResult) -> Bool:
        """Whether the main router's match was registered before the loop
        router's, so that one table holding both would answer with it:
        registration order decides, except that a route registered for HEAD
        beats a GET's twin (`Router.match`). An `on_loop` route is in both
        tables under one rank, so it is never before itself."""
        if not main.matched:
            return False
        if main.head_by_get != loop.head_by_get:
            return loop.head_by_get
        return main.handler_id < Int(self._loop_rank[loop.handler_id])

    def pool_state_routes(self) -> List[String]:
        """The routes whose views get the state and are answered by
        `dispatch`, which under a pool runs on a pool thread: every
        `add_read` and `add_write` without `on_loop=True`, `resource`'s
        included, as `METHOD /pattern` in registration order.

        Under `--blocking-threads` each pool thread holds a state of its
        own, so where the state lives in the handler's memory these views
        answer from a copy no other thread sees. The host refuses that
        configuration from this list (`ViewsApp.pool_state_routes`, SPEC
        E42); a stateless `add_loop` route is never on it.
        """
        return self._pool_routes.copy()

    def add_loop(mut self, method: String, pattern: String, view: Self.LoopView):
        """Register a view answered on the loop, without becoming a job.

        For the routes that must not pay an offload round trip and have no
        state to read: health checks, `robots.txt`, a redirect. `WSGIHandler`
        answers its static mounts and its health path this way for the same
        reason. Keep the body quick — it runs on the thread every other
        connection is waiting on.
        """
        self._place_on_loop(method, pattern, LOOP_STATELESS, len(self._loops), len(self._is_read))
        self._loops.append(view)

    def answer_on_loop(self, req: HTTPRequest) -> Optional[HTTPResponse]:
        """The `before_request` body of a handler with no state at hand: a
        stateless loop route's answer, or nothing.

        A miss returns None and the request goes on to `dispatch` as usual,
        so a 404 here is never this table's to give. An `on_loop` route is
        a miss here too -- it needs the state -- and `dispatch` answers it,
        as it does a path whose first registered route is not on the loop.
        """
        if len(self._loop_kind) == 0:
            return None
        var m = self._loop_router.match(req.method, req.uri.path)
        if not m.matched or self._loop_kind[m.handler_id] != LOOP_STATELESS:
            return None
        if self._registered_before(self._router.match(req.method, req.uri.path), m):
            return None
        return self._loops[Int(self._loop_slot[m.handler_id])](req, m.params)

    def answer_on_loop(
        self, req: HTTPRequest, mut state: Self.S
    ) -> Optional[HTTPResponse]:
        """The `before_request` body of a handler that holds the state: a
        loop route's answer, stateless or `on_loop`, or nothing.

        Non-raising like the hook it serves: a view that raises here is
        answered 500 and named in the log, as a raising `func` is. A path
        whose first registered route is not on the loop is a miss, and
        `dispatch` answers it.
        """
        if len(self._loop_kind) == 0:
            return None
        var m = self._loop_router.match(req.method, req.uri.path)
        if not m.matched:
            return None
        if self._registered_before(self._router.match(req.method, req.uri.path), m):
            return None
        var kind = self._loop_kind[m.handler_id]
        var slot = Int(self._loop_slot[m.handler_id])
        if kind == LOOP_STATELESS:
            return self._loops[slot](req, m.params)
        try:
            if kind == LOOP_TOOLS:
                def run(call: HTTPRequest) raises {imm self, mut state} -> Optional[HTTPResponse]:
                    return self.answer_on_loop(call, state)

                return answer_tools(self._tools, req, run)
            if kind == LOOP_READ:
                return self._reads[slot](req, m.params, state)
            return self._writes[slot](req, m.params, state)
        except e:
            print(
                "views: an on-loop view raised (" + req.method + " " + req.uri.path
                + "): " + String(e),
                file=stderr,
            )
            return problem(
                500,
                String("Internal Server Error"),
                String("the view raised"),
                req.uri.path,
            )

    def allow_header(self, path: String) -> String:
        """The `Allow` value for `path`: every method either table registers
        for it, `OPTIONS` appended once. What a preflight or a 405 says."""
        var allow = self._router.allow_header(path)
        if len(self._loop_kind) == 0:
            return allow
        var loop_allow = self._loop_router.allow_header(path)
        if loop_allow == "OPTIONS":
            return allow
        if allow == "OPTIONS":
            return loop_allow
        # Both tables know the path: merge the method lists, one OPTIONS.
        var merged = String(unsafe_from_utf8=allow.as_bytes()[: allow.byte_length() - 9])
        var loop_methods = String(
            unsafe_from_utf8=loop_allow.as_bytes()[: loop_allow.byte_length() - 9]
        )
        for item in loop_methods.split(","):
            var m = String(String(item).strip())
            if not _list_contains(merged, m):
                merged += ", " + m
        return merged + ", OPTIONS"

    def set_not_found(mut self, view: Self.ReadView):
        """Answer unmatched paths with `view` instead of RFC 9457 problem+json.

        A 404 an app wants to *style* is a page, and a page is a view. It is
        a reading one: a request that matched no route has no business
        writing. The default stays machine-readable because most of this
        framework's callers are not browsers.
        """
        self._not_found = view

    def route_count(self) -> Int:
        """How many routes are registered: each view's, and one for all the tools."""
        return len(self._is_read)

    def loop_route_count(self) -> Int:
        """How many loop routes are registered. One per `add_loop`."""
        return len(self._loops)

    def dispatch(
        self, req: HTTPRequest, mut state: Self.S
    ) raises -> HTTPResponse:
        """Match `req` and call the view that owns it.

        Answers 405 with the `Allow` header RFC 9110 requires (loop routes
        included), `OPTIONS` on any registered path with 204 and that same
        `Allow`, and 404 through `set_not_found`'s view when one was given.
        A HEAD with no route of its own reaches its GET's view (`Router.match`).
        Every path returns a response; there is no fallthrough to guess
        about.
        """
        var path = req.uri.path
        var m = self._router.match(req.method, path)

        if m.matched and len(self._loops) > 0:
            # A stateless loop route registered before the match answers in
            # its place, as `answer_on_loop` would have.
            var first = self._loop_router.match(req.method, path)
            if (
                first.matched
                and self._loop_kind[first.handler_id] == LOOP_STATELESS
                and not self._registered_before(m, first)
            ):
                return self._loops[Int(self._loop_slot[first.handler_id])](req, first.params)

        if m.matched:
            if (
                req.method == "GET"
                and self.has_live()
                and req.headers.value_equals_ignore_case(HeaderKey.ACCEPT, "text/event-stream")
                and self.is_live(path)
            ):
                # `m0_host`'s `ViewsApp` opens the stream before dispatch; a
                # page answered here instead would be fetched again forever.
                return problem(
                    501,
                    String("Not Implemented"),
                    String("a live page is served by m0_host's ViewsApp, which this server isn't"),
                    path,
                )
            var slot = Int(self._slot[m.handler_id])
            if slot < 0:
                def run(call: HTTPRequest) raises {imm self, mut state} -> Optional[HTTPResponse]:
                    return self.dispatch(call, state)

                var answer = answer_tools(self._tools, req, run)
                return answer.take()
            if self._is_read[m.handler_id]:
                return self._reads[slot](req, m.params, state)
            return self._writes[slot](req, m.params, state)

        # A loop route that reaches dispatch: the handler did not wire
        # `before_request` (its own struct, not `ViewService`), or the
        # request is in a method the loop route does not take. Answer the
        # first inline, and let the second fall into the 405 below.
        var loop_405 = False
        if len(self._loop_kind) > 0:
            var lm = self._loop_router.match(req.method, path)
            if lm.matched:
                # Only a stateless loop route can match here: an `on_loop`
                # route is in `_router` too and was answered above.
                return self._loops[Int(self._loop_slot[lm.handler_id])](req, lm.params)
            loop_405 = lm.method_not_allowed

        # A preflight, or any OPTIONS on a path that exists: the server
        # answers it itself, which is what `Allow` naming OPTIONS promises.
        # Cross-origin headers are the app's `after_response` to add.
        if m.method_not_allowed or loop_405:
            if req.method == "OPTIONS":
                var pre = empty(204, String("No Content"))
                pre.headers[HeaderKey.ALLOW] = self.allow_header(path)
                return pre^
            var resp = problem(
                405,
                String("Method Not Allowed"),
                String(req.method, " is not supported by ", path),
                path,
            )
            resp.headers[HeaderKey.ALLOW] = self.allow_header(path)
            return resp^

        if self._not_found:
            return self._not_found.value()(req, m.params, state)
        return problem(
            404, String("Not Found"), String("no route for this path"), path
        )


struct ViewService[S: Movable & Deinitable](HTTPService):
    """A table and its state, as a handler — so an app writes neither.

    The shell an app used to write for itself is ceremony: hold the table,
    hold the state, delegate. Django never asks anyone to write it, and
    there is no reason to here. `main` becomes

    ```mojo
    var handler = ViewService(urls(), NoteStore())
    server.listen_and_serve_nonblocking(config.address(), handler)
    ```

    This is the convenience, not the pattern. It forwards exactly two
    hooks: `func` to `dispatch`, and `before_request` to `answer_on_loop`.
    An app that needs any other `HTTPService` hook — `after_response` for
    CORS, the `sse_*` four, `tick`, `ws_message` — writes its own struct
    and calls both from it (`apps/notes_api` is the shape), which is a
    three-line handler and still has no dispatch chain in it.
    """

    var views: Views[Self.S]
    var state: Self.S

    def __init__(out self, var views: Views[Self.S], var state: Self.S):
        self.views = views^
        self.state = state^

    def before_request(mut self, req: HTTPRequest) -> Optional[HTTPResponse]:
        """Answer a loop route here, so it never becomes a pool job."""
        return self.views.answer_on_loop(req, self.state)

    def func(mut self, req: HTTPRequest) raises -> HTTPResponse:
        return self.views.dispatch(req, self.state)
