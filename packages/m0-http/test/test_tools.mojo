"""`Views.tool`: a table's routes, called by an agent over MCP.

SPEC section N is the framework layer's; N61 is this file's row.
"""

from std.testing import TestSuite, assert_equal, assert_false, assert_raises, assert_true

from m0_core.json_parse import parse_json_raw, parse_json_string
from m0_server.c.pipe import create_shutdown_pipe
from m0_server.header import Header, Headers
from m0_server.http import HTTPRequest, HTTPResponse
from m0_server.io.bytes import Bytes
from m0_server.uri import URI

from src import reply
from src.draft import Draft, Fields
from src.form import form, parse_form
from src.fragment import wants_fragment
from src.router import Mount
from src.views import Views


struct Task(Fields):
    var title: String
    var size: Int
    var done: Bool
    var kind: String

    def __init__(out self):
        self.title = ""
        self.size = 0
        self.done = False
        self.kind = ""

    @staticmethod
    def fields(mut d: Draft[Self]):
        d.text["title"]("Title", required="Give it a title", maxlength=20)
        d.number["size"]("Size", 1, 9)
        d.checkbox["done"]("Done")
        d.select["kind"]("Kind", ["home", 'a "b"'], name="class")


struct Tasks(Movable):
    var titles: List[String]

    def __init__(out self):
        self.titles = List[String]()


def _find(req: HTTPRequest, params: List[String], st: Tasks) raises -> HTTPResponse:
    """What reached the view, a tool's call being a request like another."""
    return reply.html(String(
        req.method, " ", req.uri.path, " ", req.uri.queries.get("q", "-"), " ", req.uri.queries.get("page", "-"),
        " ", req.headers.get("authorization").or_else("-"), " ", req.headers.get("cookie").or_else("-"),
        " ", req.headers.get("accept").or_else("-"), " ", req.remote_addr, " ", wants_fragment(req),
        " ", req.slot_id,
    ))


def _show(req: HTTPRequest, params: List[String], st: Tasks) raises -> HTTPResponse:
    return reply.html("shown " + params[0])


def _add(req: HTTPRequest, params: List[String], mut st: Tasks) raises -> HTTPResponse:
    var d = Draft[Task](form(req).or_else(parse_form("")))
    if not d.ok():
        var resp = reply.html(d["title"].error)
        resp.status_code = 422
        return resp^
    st.titles.append(String(d.value.title, " ", d.value.size, " ", d.value.done, " ", d.value.kind))
    return reply.redirect(303, "/tasks/1")


def _drop(req: HTTPRequest, params: List[String], mut st: Tasks) raises -> HTTPResponse:
    st.titles.append(String("dropped ", req.uri.queries.get("why", "-"), " ", len(req.body_raw)))
    return reply.html("")


def _signals(req: HTTPRequest, params: List[String], mut st: Tasks) raises -> HTTPResponse:
    """What a view that reads JSON gets."""
    return reply.html(String(req.headers.get("content-type").or_else("-"), " ", String(from_utf8_lossy=Span(req.body_raw))))


def _broken(req: HTTPRequest, params: List[String], st: Tasks) raises -> HTTPResponse:
    raise Error("a view's own mistake")


def _locked(req: HTTPRequest, params: List[String], st: Tasks) raises -> HTTPResponse:
    return reply.empty(401, "Unauthorized")


def _file(req: HTTPRequest, params: List[String], mut st: Tasks) raises -> HTTPResponse:
    var ends = create_shutdown_pipe()
    st.titles.append(String(ends[0]))
    var resp = reply.empty(200, "OK")
    resp.body_fd = ends[0]
    return resp^


def _table(*, on_loop: Bool = False, mount: Mount = Mount()) raises -> Views[Tasks]:
    var v = Views[Tasks](mount)
    v.add_read("GET", "/tasks", _find)
    v.add_write("POST", "/tasks", _add, on_loop=on_loop)
    v.add_read("GET", "/tasks/:id", _show)
    v.add_write("DELETE", "/tasks/:id", _drop)
    v.add_read("GET", "/locked", _locked)
    v.add_write("GET", "/file", _file)
    v.add_write("POST", "/signals", _signals)
    v.add_read("GET", "/broken", _broken)
    v.tool("find", "Find tasks", "GET", "/tasks", "q", "page")
    v.tool[Task]("add", 'Add a "task"', "POST", "/tasks")
    v.tool("show", "One task", "GET", "/tasks/:id")
    v.tool("drop", "Drop a task", "DELETE", "/tasks/:id", "why")
    v.tool("locked", "Locked", "GET", "/locked")
    v.tool("file", "A file", "GET", "/file")
    v.tool("signal", "Send signals", "POST", "/signals", "n", "s", "b", "gone", json_body=True)
    v.tool[Task]("add_json", "Add a task as JSON", "POST", "/signals", json_body=True)
    v.tool("find_text", "Find tasks, in text", "GET", "/tasks", "q", accept="text/plain")
    v.tool("broken", "A view that raises", "GET", "/broken")
    return v^


def _post(body: String, var headers: Headers = Headers(), path: String = "/mcp") raises -> HTTPRequest:
    var req = HTTPRequest(URI.parse(path), headers=headers^, method="POST", body=Bytes(body.as_bytes()))
    req.remote_addr = "203.0.113.9"
    req.slot_id = 5
    return req^


def _rpc(method: String, params: String = "{}") -> String:
    return String('{"jsonrpc":"2.0","id":7,"method":"', method, '","params":', params, "}")


def _call(name: String, arguments: String) -> String:
    return _rpc("tools/call", String('{"name":"', name, '","arguments":', arguments, "}"))


def _said(v: Views[Tasks], mut st: Tasks, name: String, arguments: String) raises -> String:
    """The text a tool answers, `!` before it for an error. The client sends
    a cookie, as one may, beside its key."""
    var headers = Headers(Header("Authorization", "Bearer k"), Header("Cookie", "session=s"))
    var resp = v.dispatch(_post(_call(name, arguments), headers^), st)
    assert_equal(resp.status_code, 200)
    var body = String(resp.get_body())
    var content = parse_json_raw(parse_json_raw(body, "result").value(), "content").value()
    var text = parse_json_string(String(content.removeprefix("[").removesuffix("]")), "text").value()
    return ("!" if '"isError":true' in body else "") + text


def test_a_call_reaches_the_view_as_a_request() raises:
    """The view reads the arguments where a browser's would be.

    covers: N61
    """
    var v = _table()
    var st = Tasks()
    # The key, and not the cookie: a call is who its `Authorization` says.
    assert_equal(
        _said(v, st, "find", '{"q":"a&b c","page":2}'),
        "GET /tasks a&b c 2 Bearer k - application/json 203.0.113.9 True -1",
    )
    assert_equal(_said(v, st, "show", '{"id":12}'), "shown 12")
    assert_equal(_said(v, st, "add", '{"title":"Tea","size":3,"done":true,"class":"home"}'), "303 See Other: /tasks/1")
    assert_equal(_said(v, st, "drop", '{"id":"4","why":"old"}'), "200 OK: an empty answer")
    assert_equal(st.titles[0], "Tea 3 True home")
    assert_equal(st.titles[1], "dropped old 0")


def test_a_call_that_fails_says_what_the_view_says() raises:
    """And an id that isn't one never reaches another route.

    covers: N61
    """
    var v = _table()
    var st = Tasks()
    assert_equal(_said(v, st, "add", '{"size":3,"title":null}'), "!Give it a title")
    # An id that names the list, not a row.
    for id in ['""', '".."', "null"]:
        assert_true(_said(v, st, "show", String('{"id":', id, "}")).startswith("!url_for"), id)
    assert_equal(len(st.titles), 0)
    assert_true(_said(v, st, "file", "{}").startswith("!this is a file"))
    # Closed by the answer, so its number is the next one given.
    var next = create_shutdown_pipe()
    assert_equal(String(next[0]), st.titles[0])


def test_an_argument_the_tool_does_not_take_is_refused() raises:
    """Not dropped: on a row's own route, where every field may be left out,
    a misspelled one would change nothing and be answered as a success.

    covers: N61
    """
    var v = _table()
    var st = Tasks()
    assert_equal(_said(v, st, "find", '{"q":"a","other":"x"}'), '!"other" is not an argument of find; it takes q, page')
    assert_equal(_said(v, st, "show", '{"id":1,"title":"x"}'), '!"title" is not an argument of show; it takes id')
    assert_equal(_said(v, st, "locked", '{"x":1}'), '!"x" is not an argument of locked; it takes none')
    assert_equal(_said(v, st, "find", "[1]"), "!the arguments must be a JSON object")
    assert_equal(_said(v, st, "find", "null"), "GET /tasks - - Bearer k - application/json 203.0.113.9 True -1")
    assert_equal(len(st.titles), 0)


def test_a_view_that_raises_is_the_calls_error() raises:
    """Off the loop as on it: the tool reports it, rather than the whole
    request failing as a transport error the model never sees.

    covers: N61
    """
    var st = Tasks()
    var said = _said(_table(), st, "broken", "{}")
    assert_true(said.startswith("!") and '"status":500' in said and "the view raised" in said, said)


def test_a_tool_may_send_json_and_ask_for_text() raises:
    """A view that reads JSON gets the arguments as the agent wrote them, a
    number as a number; a view that answers in text is asked for it.

    covers: N61
    """
    var v = _table()
    var st = Tasks()
    assert_equal(
        _said(v, st, "signal", '{"n":3,"s":"a\\"b","b":true,"gone":null}'),
        'application/json {"n":3,"s":"a\\"b","b":true}',
    )
    assert_equal(_said(v, st, "signal", "{}"), "application/json {}")
    assert_equal(_said(v, st, "add_json", '{"title":"Tea","size":3}'), 'application/json {"title":"Tea","size":3}')
    assert_equal(_said(v, st, "find_text", '{"q":"a"}'), "GET /tasks a - Bearer k - text/plain 203.0.113.9 True -1")


def test_a_tool_is_described_by_its_fields() raises:
    """The schema is the form's own limits.

    covers: N61
    """
    var v = _table()
    var st = Tasks()
    var body = String(v.dispatch(_post(_rpc("tools/list")), st).get_body())
    assert_true(
        '{"name":"add","description":"Add a \\"task\\"","inputSchema":{"type":"object","properties":{'
        + '"title":{"title":"Title","type":"string","minLength":1,"maxLength":20},'
        + '"size":{"title":"Size","type":"integer","minimum":1,"maximum":9},'
        + '"done":{"title":"Done","type":"boolean"},'
        + '"class":{"title":"Kind","type":"string","enum":["home","a \\"b\\"",""]}'
        + '},"required":["title","size"],"additionalProperties":false},"annotations":{"readOnlyHint":false}}' in body,
        body,
    )
    assert_true('"properties":{"why":{"title":"why","type":"string"},"id":{"type":"string"}},"required":["id"]' in body)
    assert_true('"name":"find"' in body and '"readOnlyHint":true' in body)


def test_a_change_may_leave_fields_out() raises:
    """A row's own route requires only the row.

    covers: N61
    """
    var v = Views[Tasks]()
    v.add_write("POST", "/tasks/:id", _add)
    v.tool[Task]("change", "Change a task", "POST", "/tasks/:id")
    var st = Tasks()
    assert_true('"required":["id"]' in String(v.dispatch(_post(_rpc("tools/list")), st).get_body()))


def test_a_call_runs_where_its_route_does() raises:
    """An `on_loop` route's state is the loop's.

    covers: N61
    """
    var v = _table(on_loop=True)
    var loop = Tasks()
    var add = _post(_call("add", '{"title":"Tea","size":3}'))
    assert_true(Bool(v.answer_on_loop(add, loop)))
    assert_equal(len(loop.titles), 1)
    # The others are a pool thread's to answer, with its own state.
    assert_false(Bool(v.answer_on_loop(_post(_call("drop", '{"id":1}')), loop)))
    assert_false(Bool(v.answer_on_loop(_post(_call("find", "{}")), loop)))
    assert_false(Bool(_table().answer_on_loop(add, loop)))
    assert_equal(len(loop.titles), 1)


def test_a_missing_key_is_a_401_over_http() raises:
    """A client looks for it there, not in the result.

    covers: N61
    """
    var st = Tasks()
    var resp = _table().dispatch(_post(_call("locked", "{}")), st)
    assert_equal(resp.status_code, 401)
    assert_equal(resp.headers["www-authenticate"], "Bearer")


def test_a_web_page_cannot_call_a_tool() raises:
    """Whatever page it is, and whatever key it adds.

    covers: N61
    """
    var st = Tasks()
    var v = _table()
    for origin in ["http://localhost:8080", "https://example.com", "null"]:
        var headers = Headers(Header("Origin", origin), Header("Host", "localhost:8080"), Header("Authorization", "Bearer k"))
        assert_equal(v.dispatch(_post(_call("add", '{"title":"Tea","size":3}'), headers^), st).status_code, 403)
    assert_equal(len(st.titles), 0)


def _modern(method: String, said: String, name: String = "", version: String = "2026-07-28") -> Headers:
    var out = Headers(Header("MCP-Protocol-Version", version), Header("Mcp-Method", said))
    if name:
        out["Mcp-Name"] = name
    return out^


def test_both_protocol_eras_are_answered() raises:
    """With the status and code each gives an error.

    covers: N61
    """
    var v = _table()
    var st = Tasks()
    for asked, given in [("2025-06-18", "2025-06-18"), ("2099-01-01", "2025-11-25"), ("2026-07-28", "2025-11-25")]:
        var hello = v.dispatch(_post(_rpc("initialize", String('{"protocolVersion":"', asked, '"}'))), st)
        assert_true(String('"protocolVersion":"', given, '"') in String(hello.get_body()))

    var meta = '"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}'
    var find = _rpc("tools/call", String('{"name":"find","arguments":{},', meta, "}"))
    var cases = [
        # The headers, the body, the HTTP status, and what the answer has.
        (_modern("tools/call", "tools/call", "find"), find, 200, '"isError":false'),
        (_modern("tools/call", "tools/call", "drop"), find, 400, "-32020"),
        (_modern("tools/call", "tools/list", "find"), find, 400, "-32020"),
        (_modern("x", "server/discover"), _rpc("server/discover", String("{", meta, "}")), 200, '"2025-11-25"'),
        (_modern("x", "nope"), _rpc("nope", String("{", meta, "}")), 404, "-32601"),
        (_modern("x", "ping", version="2099-01-01"), _rpc("ping"), 400, "-32022"),
        (Headers(), _rpc("ping"), 200, '"id":7,"result":{"resultType":"complete"}'),
        (Headers(), _rpc("nope"), 200, "-32601"),
        (Headers(), _call("nope", "{}"), 200, "-32602"),
        (Headers(), String('{"jsonrpc":"2.0","method":"notifications/initialized"}'), 202, ""),
        (Headers(), String("not json"), 400, "-32600"),
        (Headers(), String(""), 400, "-32600"),
    ]
    for c in cases:
        var resp = v.dispatch(_post(c[1], c[0].copy()), st)
        assert_equal(resp.status_code, c[2], c[1])
        assert_true(c[3] in String(resp.get_body()), c[1])


def test_bytes_that_are_not_utf8_are_answered() raises:
    """And an answer that repeats them is still JSON.

    covers: N61
    """
    var st = Tasks()
    var req = _post(_call("?", "{}"))
    for i in range(len(req.body_raw)):
        if req.body_raw[i] == UInt8(ord("?")):
            req.body_raw[i] = 0xFF
    var resp = _table().dispatch(req, st)
    assert_true("Unknown tool: \uFFFD" in String(from_utf8_lossy=Span(resp.body_raw)))
    assert_false(UInt8(0xFF) in resp.body_raw)


def test_a_tool_needs_a_route_and_a_name() raises:
    """Both mistakes are refused as the table is built.

    covers: N61
    """
    var v = _table()
    with assert_raises(contains="needs a route first: PUT /tasks"):
        v.tool("change", "Change a task", "PUT", "/tasks")
    for name in ["add a task", "find", "", "é"]:
        with assert_raises():
            v.tool(name, "Find tasks", "GET", "/tasks")
    with assert_raises(contains="sends JSON, which a GET has no body for"):
        v.tool("find_json", "Find tasks", "GET", "/tasks", "q", json_body=True)
    with assert_raises(contains="sends JSON, which a DELETE has no body for"):
        v.tool[Task]("drop_json", "Drop a task", "DELETE", "/tasks/:id", json_body=True)
    with assert_raises(contains="asks for nothing"):
        v.tool("find_nothing", "Find tasks", "GET", "/tasks", accept="")
    var taken = Views[Tasks]()
    taken.add_write("POST", "/mcp", _add)
    with assert_raises(contains="POST /mcp, which has a view"):
        taken.tool("add", "Add a task", "POST", "/mcp")


def test_mounted_tools_are_under_the_prefix() raises:
    """And only a POST is a call.

    covers: N61
    """
    var v = _table(mount=Mount("/native"))
    var st = Tasks()
    assert_equal(v.dispatch(_post(_rpc("ping")), st).status_code, 404)
    var resp = v.dispatch(_post(_call("show", '{"id":3}'), path="/native/mcp"), st)
    assert_true("shown 3" in String(resp.get_body()))
    var get = v.dispatch(HTTPRequest(URI.parse("/native/mcp")), st)
    assert_equal(get.status_code, 405)
    assert_equal(get.headers["allow"], "POST, OPTIONS")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
