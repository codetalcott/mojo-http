"""A live page: its own URL, asked again when data changes.

    v.live(TASKS)                          # a GET route already in the table
    attr("data-init", LIVE_INIT)           # on an element of the page's document

A `GET` for the route that takes only `text/event-stream` opens a stream on
the loop, and its first event is the page. After a write, which is any other
method answered on any thread of any loop, every loop runs the view again,
once for each distinct request its tabs sent, and sends the answer to those
tabs if its bytes changed. The view is the one that draws the page and doesn't
know. The stream speaks Datastar (`datastar-patch-elements`), which morphs the
fragment into the page by its id.

A tab is given the newest page when its socket can take one: a slow tab gets
fewer, and none is behind for good. Nothing is replayed, so a tab that comes
back is sent the page as it is now.

Asking runs on the loop, a millisecond at a time, every other request waiting
meanwhile. A write by another program reaches no tab until the application
writes too.
"""

from std.memory import ArcPointer
from std.sys import stderr
from std.time import perf_counter_ns

from m0_core.hashing import wyhash64
from m0_server.header import HeaderKey
from m0_server.http import HTTPRequest, HTTPResponse
from m0_server.uri import URI

from .form import parse_form
from .fragment import REQUEST_TYPE_HEADER
from .router import Query
from .sse import SSE_CONTENT_TYPE, sse_response
from .views import Views

comptime LIVE_WAKE = "m0-live"
"""The bus channel that says another thread or process has written."""
comptime SLICE_NS = 1_000_000
"""How long the loop asks for pages before it serves anything else."""

comptime LIVE_INIT = "@get(location.href, {headers: {Accept: 'text/event-stream'}, retry: 'always'})"
"""What a page's `data-init` says to keep it live: its own address, as a
stream, opened again whenever it ends, the server's restart included."""


struct Page(Movable):
    """What some tabs are showing."""

    var key: String
    var ask: HTTPRequest
    var hash: UInt64
    var frame: List[UInt8]
    var version: Int
    var round: Int
    """The round of writes it was last asked after."""

    def __init__(out self, var key: String, var ask: HTTPRequest, round: Int):
        self.key = key^
        self.ask = ask^
        self.hash = 0
        self.frame = List[UInt8]()
        self.version = 0
        self.round = round

    def show(mut self, html: List[UInt8]):
        var hash = wyhash64(Span(html))
        if hash != self.hash:
            self.hash = hash
            self.frame = _frame(html)
            self.version += 1


struct Live(Movable):
    """The open tabs of one loop, by connection slot."""

    var _pages: List[Optional[ArcPointer[Page]]]
    var _at: List[Int]
    """The version of its page that each tab was last sent."""
    var _ready: List[Int]
    var _round: Int
    var _next: Int
    var _left: Int
    """How many slots are still to be looked at after the last write."""

    def __init__(out self, capacity: Int):
        self._pages = List[Optional[ArcPointer[Page]]](length=capacity, fill=None)
        self._at = List[Int](length=capacity, fill=0)
        self._ready = List[Int]()
        self._round = 0
        self._next = 0
        self._left = 0

    def open[S: Movable](mut self, req: HTTPRequest, views: Views[S], mut state: S) raises -> HTTPResponse:
        """Answer `req` as a stream that starts with the page. An answer that
        isn't a page (a login, a 404) is given as it is."""
        var ask = _question(req)
        var resp = views.dispatch(ask, state)
        if resp.status_code != 200 or resp.body_fd >= 0 or resp.sse_streaming:
            return resp^
        # Tabs share an answer only when they asked the same question: a view
        # may read any header, and a cookie or a key is someone's.
        var key = String(ask.uri.path, "?", ask.uri.query_string, "\n", ask.headers, ask.cookies)
        var page = Optional[ArcPointer[Page]]()
        for p in self._pages:
            if p and p.value()[].key == key:
                page = p.copy()
                break
        if page:
            # Tabs already on it are owed what this one is shown, if it is newer.
            var before = page.value()[].version
            page.value()[].show(resp.body_raw)
            if page.value()[].version != before:
                for slot in range(len(self._pages)):
                    if self._pages[slot] and self._pages[slot].value()[].key == key:
                        self._ready.append(slot)
        else:
            page = ArcPointer(Page(key^, ask^, self._round))
            page.value()[].show(resp.body_raw)
        self._at[req.slot_id] = page.value()[].version
        var first = String(from_utf8_lossy=Span(page.value()[].frame))
        self._pages[req.slot_id] = page^
        return sse_response(first)

    def pending(self) -> Bool:
        """Whether some page is still to be asked for after the last write."""
        return self._left > 0

    def wrote(mut self):
        """Something was written: every page is to be asked for again."""
        self._round += 1
        self._left = len(self._pages)

    def refresh[S: Movable](mut self, views: Views[S], mut state: S) -> Bool:
        """Ask for pages until each is newer than the last write, or for a
        millisecond, since every other request waits. Whether all are."""
        var began = perf_counter_ns()
        while self._left > 0:
            if perf_counter_ns() - began > SLICE_NS:
                return False
            var slot = self._next
            self._next = (slot + 1) % len(self._pages)
            self._left -= 1
            if not self._pages[slot]:
                continue
            ref page = self._pages[slot].value()[]
            if page.round != self._round:
                page.round = self._round
                try:
                    var resp = views.dispatch(page.ask, state)
                    if resp.status_code == 200:
                        page.show(resp.body_raw)
                except e:
                    print("live:", page.ask.uri.path, "raised:", e, file=stderr)
            if self._at[slot] != page.version:
                self._ready.append(slot)
        return True

    def take_ready(mut self, mut slots: List[Int]):
        slots.extend(self._ready^)
        self._ready = List[Int]()

    def drain(mut self, slot: Int) -> List[UInt8]:
        """The page, if it has changed since the tab was sent it."""
        if not self._pages[slot]:
            return List[UInt8]()
        ref page = self._pages[slot].value()[]
        if self._at[slot] == page.version:
            return List[UInt8]()
        self._at[slot] = page.version
        return page.frame.copy()

    def holds(self, slot: Int) -> Bool:
        return slot < len(self._pages) and Bool(self._pages[slot])

    def closed(mut self, slot: Int):
        if self.holds(slot):
            self._pages[slot] = None


def wants_live(req: HTTPRequest) -> Bool:
    """Whether `req` asks for a page as a stream: a GET on the loop that takes
    `text/event-stream` and nothing else."""
    return (
        req.method == "GET"
        and req.slot_id >= 0
        and req.headers.value_equals_ignore_case(HeaderKey.ACCEPT, SSE_CONTENT_TYPE)
    )


def _question(req: HTTPRequest) raises -> HTTPRequest:
    """`req` as the page's own request, for a fragment."""
    var form = parse_form(req.uri.query_string)
    var query = Query()
    for i in range(len(form)):
        if form.key(i) != "datastar":  # the tab's signals, which are its own
            query.add_empty(form.key(i), form.value(i))
    var headers = req.headers.copy()
    headers[HeaderKey.ACCEPT] = "text/html"
    headers[REQUEST_TYPE_HEADER] = "partial"
    var ask = HTTPRequest(URI.parse(query.on(req.uri.path)), headers=headers^)
    ask.cookies = req.cookies.copy()
    ask.remote_addr = req.remote_addr
    return ask^


def _frame(html: List[UInt8]) -> List[UInt8]:
    """A fragment as the event that Datastar patches the page with."""
    var out = List[UInt8](capacity=len(html) + 64)
    out.extend("event: datastar-patch-elements\ndata: elements ".as_bytes())
    var start = 0
    for i in range(len(html)):
        if html[i] == 0x0A:
            out.extend(Span(html)[start : i + 1])
            out.extend("data: elements ".as_bytes())
            start = i + 1
    out.extend(Span(html)[start:])
    out.extend("\n\n".as_bytes())
    return out^
