"""`Views.live` and `Live`: a page asked again after a write.

SPEC section N is the framework layer's; N62 is this file's row.
"""

from std.testing import TestSuite, assert_equal, assert_false, assert_true
from std.time import perf_counter_ns

from m0_server.header import Header, Headers
from m0_server.http import HTTPRequest, HTTPResponse
from m0_server.uri import URI

from src import reply
from src.fragment import wants_fragment
from src.live import Live, wants_live
from src.router import Mount
from src.views import Views


struct Board(Movable):
    """Titles by project, and how many times a page was asked for."""

    var titles: List[String]
    var asked: Int
    var refuse: Bool
    var slow_ns: Int

    def __init__(out self):
        self.titles = ["one", "two", "three"]
        self.asked = 0
        self.refuse = False
        self.slow_ns = 0


def _page(req: HTTPRequest, params: List[String], mut st: Board) raises -> HTTPResponse:
    """A project's title, and what reached the view."""
    st.asked += 1
    if st.refuse:
        return reply.empty(401, "Unauthorized")
    var began = perf_counter_ns()
    while perf_counter_ns() - began < st.slow_ns:
        pass
    var p = Int(req.uri.queries.get("p", "0"))
    return reply.html(String(
        '<p id="p', p, '">', st.titles[p], "</p>",
        "<!-- ", req.uri.query_string, " ", wants_fragment(req), " ", req.headers.get("accept").or_else("-"), " -->",
    ))


def _table() -> Views[Board]:
    var v = Views[Board]()
    v.add_write("GET", "/board", _page)
    v.live("/board")
    return v^


def _tab(slot: Int, project: Int, cookie: String = "") raises -> HTTPRequest:
    var headers = Headers(Header("accept", "text/event-stream"), Header("datastar-request", "true"))
    if cookie:
        headers["cookie"] = cookie
    var req = HTTPRequest(URI.parse(String("/board?p=", project, "&datastar=%7B%22x%22%3A1%7D")), headers=headers^)
    req.slot_id = slot
    return req^


def _text(bytes: List[UInt8]) -> String:
    return String(from_utf8_lossy=Span(bytes))


def _refreshed(mut live: Live, views: Views[Board], mut st: Board) -> List[Int]:
    """Ask again until every page is current, and name the tabs to send to."""
    while not live.refresh(views, st):
        pass
    var ready = List[Int]()
    live.take_ready(ready)
    return ready^


def test_a_live_page_opens_as_a_stream_that_starts_with_it() raises:
    """The first event is the page, as a fragment of a plain GET without the
    tab's signals, framed for Datastar.

    covers: N62
    """
    var v = _table()
    var st = Board()
    var live = Live(8)
    var resp = live.open(_tab(3, 1), v, st)
    assert_true(resp.sse_streaming)
    assert_equal(
        _text(resp.body_raw),
        'event: datastar-patch-elements\ndata: elements <p id="p1">two</p><!-- p=1 True text/html -->\n\n',
    )
    assert_true(live.holds(3))
    assert_false(live.holds(4))


def test_after_a_write_only_tabs_whose_page_changed_are_sent_it() raises:
    """A tab is named when its page's bytes differ, and then drains the new
    page once.

    covers: N62
    """
    var v = _table()
    var st = Board()
    var live = Live(8)
    _ = live.open(_tab(1, 1), v, st)
    _ = live.open(_tab(2, 1), v, st)
    _ = live.open(_tab(5, 2), v, st)
    st.titles[1] = "renamed"
    live.wrote()
    assert_equal(_refreshed(live, v, st), [1, 2])
    assert_true("renamed" in _text(live.drain(1)))
    assert_equal(len(live.drain(1)), 0)
    assert_true("renamed" in _text(live.drain(2)))
    assert_equal(len(live.drain(5)), 0)


def test_a_write_that_changes_no_page_sends_nothing() raises:
    """A write to what no open page shows names no tab.

    covers: N62
    """
    var v = _table()
    var st = Board()
    var live = Live(8)
    _ = live.open(_tab(1, 1), v, st)
    st.titles[0] = "not shown"
    live.wrote()
    assert_equal(len(_refreshed(live, v, st)), 0)


def test_tabs_that_ask_the_same_share_one_asking() raises:
    """Three tabs on two pages: two askings a write.

    covers: N62
    """
    var v = _table()
    var st = Board()
    var live = Live(8)
    _ = live.open(_tab(1, 1), v, st)
    _ = live.open(_tab(2, 1), v, st)
    _ = live.open(_tab(3, 2), v, st)
    st.asked = 0
    live.wrote()
    _ = _refreshed(live, v, st)
    assert_equal(st.asked, 2)


def test_tabs_with_another_cookie_are_another_page() raises:
    """A cookie is someone's: their tabs are asked for apart.

    covers: N62
    """
    var v = _table()
    var st = Board()
    var live = Live(8)
    _ = live.open(_tab(1, 1, "s=ann"), v, st)
    _ = live.open(_tab(2, 1, "s=bob"), v, st)
    st.asked = 0
    live.wrote()
    _ = _refreshed(live, v, st)
    assert_equal(st.asked, 2)


def test_a_tab_that_opens_on_a_newer_page_brings_the_others_up() raises:
    """A tab that opens after a write no other loop has announced is shown
    the page as it is, and the tabs already on it are named for it too;
    a new page alone leaves nothing to ask for.

    covers: N62
    """
    var v = _table()
    var st = Board()
    var live = Live(8)
    _ = live.open(_tab(1, 1), v, st)
    assert_false(live.pending())
    st.titles[1] = "moved"
    var resp = live.open(_tab(2, 1), v, st)
    assert_true("moved" in _text(resp.body_raw))
    var ready = List[Int]()
    live.take_ready(ready)
    assert_true(1 in ready)
    assert_true("moved" in _text(live.drain(1)))
    assert_equal(len(live.drain(2)), 0)


def test_a_tab_is_sent_only_the_newest_page() raises:
    """Two writes before its socket takes one: one page, the second.

    covers: N62
    """
    var v = _table()
    var st = Board()
    var live = Live(8)
    _ = live.open(_tab(1, 1), v, st)
    st.titles[1] = "first"
    live.wrote()
    _ = _refreshed(live, v, st)
    st.titles[1] = "second"
    live.wrote()
    _ = _refreshed(live, v, st)
    var sent = _text(live.drain(1))
    assert_true("second" in sent and "first" not in sent)
    assert_equal(len(live.drain(1)), 0)


def test_an_answer_that_is_not_a_page_is_given_as_it_is() raises:
    """A 401 opens no stream.

    covers: N62
    """
    var v = _table()
    var st = Board()
    st.refuse = True
    var live = Live(8)
    var resp = live.open(_tab(1, 1), v, st)
    assert_equal(resp.status_code, 401)
    assert_false(resp.sse_streaming)
    assert_false(live.holds(1))


def test_a_page_that_stops_answering_is_not_sent() raises:
    """A tab signed out elsewhere keeps what it has, and is sent nothing.

    covers: N62
    """
    var v = _table()
    var st = Board()
    var live = Live(8)
    _ = live.open(_tab(1, 1), v, st)
    st.titles[1] = "secret"
    st.refuse = True
    live.wrote()
    assert_equal(len(_refreshed(live, v, st)), 0)
    assert_equal(len(live.drain(1)), 0)


def test_asking_again_stops_after_a_millisecond_and_resumes() raises:
    """Every other request waits while pages are asked for, so a refresh
    gives the loop back and the next one carries on where it stopped.

    covers: N62
    """
    var v = _table()
    var st = Board()
    var live = Live(8)
    for p in range(3):
        _ = live.open(_tab(p, p), v, st)
    st.slow_ns = 1_500_000
    for p in range(3):
        st.titles[p] += "!"
    live.wrote()
    st.asked = 0
    assert_false(live.refresh(v, st))
    assert_equal(st.asked, 1)
    assert_true(live.pending())
    var calls = 1
    while not live.refresh(v, st):
        calls += 1
    assert_equal(st.asked, 3)
    assert_equal(calls, 3)
    var ready = List[Int]()
    live.take_ready(ready)
    assert_equal(ready, [0, 1, 2])


def test_a_closed_tab_is_forgotten() raises:
    """A tab whose connection closed is neither asked for nor sent.

    covers: N62
    """
    var v = _table()
    var st = Board()
    var live = Live(8)
    _ = live.open(_tab(1, 1), v, st)
    live.closed(1)
    assert_false(live.holds(1))
    st.titles[1] = "renamed"
    live.wrote()
    assert_equal(len(_refreshed(live, v, st)), 0)


def test_each_line_of_a_page_is_its_own_data_line() raises:
    """A page with a line break is sent as one `data:` line per line.

    covers: N62
    """
    var v = _table()
    var st = Board()
    st.titles[1] = "a\nb"
    var live = Live(8)
    var resp = live.open(_tab(1, 1), v, st)
    assert_true(_text(resp.body_raw).startswith(
        'event: datastar-patch-elements\ndata: elements <p id="p1">a\ndata: elements b</p>'
    ))


def test_only_a_get_for_the_stream_alone_on_the_loop_is_live() raises:
    """A stream is a GET on the loop that takes `text/event-stream` alone.

    covers: N62
    """
    var req = _tab(1, 1)
    assert_true(wants_live(req))
    req.method = "POST"
    assert_false(wants_live(req))
    var other = _tab(1, 1)
    other.headers["accept"] = "text/event-stream, text/html"
    assert_false(wants_live(other))
    var off = _tab(-1, 1)
    assert_false(wants_live(off))


def test_a_table_knows_its_live_routes_under_its_mount() raises:
    """`live` registers its pattern under the table's mount.

    covers: N62
    """
    var v = Views[Board](Mount("/app"))
    assert_false(v.has_live())
    v.add_write("GET", "/board/:id", _page)
    v.live("/board/:id")
    assert_true(v.has_live())
    assert_true(v.is_live("/app/board/7"))
    assert_false(v.is_live("/board/7"))


def test_a_live_page_another_server_dispatches_says_why_it_is_not() raises:
    """Only the host's `ViewsApp` opens the stream: a table dispatched by
    anything else answers the stream's request 501, not with the page, and
    answers the page itself as before.

    covers: N62
    """
    var v = _table()
    var st = Board()
    var resp = v.dispatch(_tab(1, 1), st)
    assert_equal(resp.status_code, 501)
    assert_true("ViewsApp" in _text(resp.body_raw))
    var page = _tab(1, 1)
    page.headers["accept"] = "text/html"
    assert_equal(v.dispatch(page, st).status_code, 200)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
