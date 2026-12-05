"""One assertion per rule, through the table the server serves.

`uv run m0 test` runs this in two or three seconds: no link, no socket, no
server. Put logic where a test like these can reach it.
"""

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from m0_server.header import Header, Headers, HeaderKey
from m0_server.http import HTTPRequest, HTTPResponse
from m0_server.io.bytes import Bytes
from m0_server.uri import URI

from m0_http import LIVE_INIT, attr

from pages import PAGE, Site, render_board, render_compose
from views import MAX_MESSAGES, Board, board_urls


def _post(
    body: String, content_type: String = "application/x-www-form-urlencoded"
) raises -> HTTPRequest:
    return HTTPRequest(
        URI.parse("http://127.0.0.1/messages"),
        headers=Headers(Header(HeaderKey.CONTENT_TYPE, content_type)),
        method="POST",
        body=Bytes(body.as_bytes()),
    )


def _body(resp: HTTPResponse) -> String:
    return String(StringSpan(unsafe_from_utf8=Span(resp.body_raw)))


def test_a_post_adds_the_message_and_empties_the_input() raises:
    var board = Board()
    var table = board_urls()
    var resp = table.dispatch(_post("text=hello+there"), board)
    assert_equal(resp.status_code, 200)
    assert_equal(_body(resp), '{"text":""}')
    assert_equal(len(board.messages), 1)
    assert_equal(board.messages[0], "hello there")


def test_the_page_is_live_and_an_open_tab_is_asked_for_the_board_alone() raises:
    """`v.live(PAGE)`: after a write the host asks `page` for the fragment
    again, and what a tab is sent is that answer. It is the board, with
    the post in it, and not the form, so another visitor's draft stays."""
    var board = Board()
    var table = board_urls()
    assert_true(table.is_live(PAGE))
    _ = table.dispatch(_post("text=hi"), board)
    var ask = HTTPRequest(
        URI.parse(String("http://127.0.0.1", PAGE)),
        headers=Headers(Header("Datastar-Request", "true")),
    )
    var sent = _body(table.dispatch(ask, board))
    assert_equal(sent, '<section id="board"><ul><li>hi</li></ul></section>')


def test_an_empty_or_missing_message_is_refused_as_problem_json() raises:
    var board = Board()
    var table = board_urls()
    var empty = table.dispatch(_post("text="), board)
    assert_equal(empty.status_code, 422)
    assert_true('"instance":"/messages"' in _body(empty))
    assert_equal(table.dispatch(_post("other=x"), board).status_code, 422)
    var not_form = table.dispatch(_post('{"text":"x"}', "application/json"), board)
    assert_equal(not_form.status_code, 400)
    assert_equal(len(board.messages), 0)


def test_the_board_is_newest_first_and_keeps_the_newest_fifty() raises:
    var board = Board()
    for i in range(MAX_MESSAGES + 5):
        board.add(String("m", i))
    assert_equal(len(board.messages), MAX_MESSAGES)
    var html = render_board(board.messages)
    assert_true(html.startswith('<section id="board"'))
    var newest = html.find(String(">m", MAX_MESSAGES + 4, "</li>"))
    var older = html.find(String(">m", MAX_MESSAGES + 3, "</li>"))
    assert_true(newest >= 0 and older > newest)
    assert_false(">m4</li>" in html)


def test_a_message_is_escaped_where_it_is_rendered() raises:
    var html = render_board([String("<b>&")])
    assert_true("&lt;b&gt;&amp;" in html)
    assert_false("<b>" in html)


def test_the_form_posts_its_fields_and_the_document_keeps_itself_live() raises:
    var compose = render_compose()
    assert_true(compose.startswith('<section id="compose"'))
    # `attr` escaped the quotes for the HTML context; a browser undoes it.
    assert_true("data-on:submit__prevent=" in compose)
    assert_true("contentType: &#x27;form&#x27;" in compose)
    assert_true(" data-bind:text" in compose)
    assert_true(" required" in compose)
    assert_false("</input>" in compose)
    var page = Site().wrap(render_board(List[String]()))
    assert_true(page.startswith("<!doctype html>"))
    assert_true(attr("data-init", LIVE_INIT) in page)
    assert_true(compose in page)
    assert_true("nothing yet" in page)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
