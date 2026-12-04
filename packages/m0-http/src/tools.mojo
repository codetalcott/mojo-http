"""What `Views.tool` answers at `POST /mcp`: a table's routes, as tools an
agent calls over MCP (the Model Context Protocol).

A call becomes the request a browser would have sent, for the table to route
as it does any other, and what the view answers is the tool's result. So a
tool has no view of its own, and nothing here knows one.

Both protocol eras are answered, with no session: 2026-07-28, and the versions
before it that begin with `initialize`.
"""

from m0_core.json_escape import escape_json_string
from m0_core.json_parse import parse_json_raw, parse_json_string
from m0_server.c.pipe import close_fd
from m0_server.header import HeaderKey
from m0_server.http import HTTPRequest, HTTPResponse
from m0_server.io.bytes import Bytes
from m0_server.uri import URI

from .draft import Control
from .fragment import REQUEST_TYPE_HEADER
from .reply import empty, json, reason_phrase
from .router import Query, reverse

comptime MCP_PATH = "/mcp"
comptime MCP_MODERN = "2026-07-28"


struct Tool(Copyable, Movable):
    """A route, and how it is described to an agent."""

    var name: String
    var method: String
    var pattern: String
    var fields: List[Control]
    """What its form or query sends."""
    var spec: String

    def __init__(out self, name: String, about: String, method: String, pattern: String, var fields: List[Control]):
        var properties = List[String]()
        var required = List[String]()
        for f in fields:
            properties.append(String(escape_json_string(f.name), ":", f.schema()))
            # A change to one row may leave out what it doesn't change.
            if f.required and ":" not in pattern:
                required.append(escape_json_string(f.name))
        for c in _captures(pattern):
            properties.append(escape_json_string(c) + ':{"type":"string"}')
            required.append(escape_json_string(c))
        self.spec = String(
            '{"name":', escape_json_string(name), ',"description":', escape_json_string(about),
            ',"inputSchema":{"type":"object","properties":{', String(",").join(properties),
            '},"required":[', String(",").join(required), '],"additionalProperties":false}',
            ',"annotations":{"readOnlyHint":', "true" if method == "GET" else "false", "}}",
        )
        self.name = name
        self.method = method
        self.pattern = pattern
        self.fields = fields^


def _captures(pattern: String) -> List[String]:
    """`/notes/:id` as `["id"]`."""
    return [String(part.removeprefix(":")) for part in pattern.split("/") if part.startswith(":")]


def answer_tools[
    Run: def(HTTPRequest) raises -> Optional[HTTPResponse]
](tools: List[Tool], req: HTTPRequest, run: Run) raises -> Optional[HTTPResponse]:
    """The answer to a `POST /mcp`, `run` being how a tool's own request is
    answered. None only where `run` gives none."""
    # A browser sends `Origin` with every POST, and an agent has none. Whether
    # it names this host proves nothing: a page can point its own name here.
    if "origin" in req.headers:
        return _error(403, "null", -32600, "a web page can't call tools")
    var body = String(from_utf8_lossy=Span(req.body_raw))
    var method = parse_json_string(body, "method").or_else("")
    var id = parse_json_raw(body, "id").or_else("")
    var params = parse_json_raw(body, "params").or_else("{}")
    if not method:
        return _error(400, "null", -32600, "not a JSON-RPC request")
    if not id:
        return empty(202, "Accepted")

    var known: List[String] = [MCP_MODERN, "2025-11-25", "2025-06-18", "2025-03-26"]
    var info = '{"name":"m0","version":"1"}'
    if method == "initialize":
        var version = parse_json_string(params, "protocolVersion").or_else("")
        if version not in known or version == MCP_MODERN:
            version = known[1]
        return _result(id, String(
            '"protocolVersion":"', version, '","capabilities":{"tools":{}},"serverInfo":', info
        ))

    # A client from before the header says nothing.
    var version = req.headers.get("mcp-protocol-version").or_else("2025-03-26")
    if version not in known:
        return _error(
            400, id, -32022, "unsupported protocol version",
            String('{"supported":["', String('","').join(known), '"],"requested":', escape_json_string(version), "}"),
        )
    var name = parse_json_string(params, "name").or_else("")
    if version == MCP_MODERN:
        var meta = parse_json_raw(params, "_meta").or_else("{}")
        if (
            parse_json_string(meta, "io.modelcontextprotocol/protocolVersion").or_else("") != version
            or req.headers.get("mcp-method").or_else("") != method
            or (method == "tools/call" and req.headers.get("mcp-name").or_else("") != name)
        ):
            return _error(400, id, -32020, "the headers and the body disagree")

    if method == "ping":
        return _result(id, "")
    if method == "server/discover":
        return _result(id, String(
            '"supportedVersions":["', String('","').join(known),
            '"],"capabilities":{"tools":{}},"ttlMs":60000,"cacheScope":"public"',
            ',"_meta":{"io.modelcontextprotocol/serverInfo":', info, "}",
        ))
    if method == "tools/list":
        var specs = String(",").join([t.spec for t in tools])
        return _result(id, String('"tools":[', specs, '],"ttlMs":60000,"cacheScope":"public"'))
    if method == "tools/call":
        for t in tools:
            if t.name == name:
                return _call(t, req, run, id, parse_json_raw(params, "arguments").or_else("{}"))
        return _error(200, id, -32602, String("Unknown tool: ", name))
    return _error(404 if version == MCP_MODERN else 200, id, -32601, "Method not found")


def _call[
    Run: def(HTTPRequest) raises -> Optional[HTTPResponse]
](tool: Tool, req: HTTPRequest, run: Run, id: String, given: String) raises -> Optional[HTTPResponse]:
    var form = Query()
    for f in tool.fields:
        var v = _argument(given, f.name)
        if v:
            form.add_empty(f.name, v.value())
    var path: String
    try:
        path = reverse(tool.pattern, [_argument(given, c).or_else("") for c in _captures(tool.pattern)])
    except e:
        return _said(id, String(e), failed=True)

    # The client's own headers, so a view sees the same key and the same
    # proxy, but asking for a fragment rather than a page. No cookie's session.
    var headers = req.headers.copy()
    headers[HeaderKey.ACCEPT] = "application/json"
    headers[REQUEST_TYPE_HEADER] = "partial"
    headers[HeaderKey.CONTENT_TYPE] = "application/x-www-form-urlencoded"
    var sent = form.encoded()
    if tool.method in ["GET", "DELETE"]:
        path = form.on(path)
        sent = ""
    var call = HTTPRequest(URI.parse(path), headers=headers^, method=tool.method, body=Bytes(sent.as_bytes()))
    call.remote_addr = req.remote_addr
    call.remote_port = req.remote_port

    var ran = run(call)
    if not ran:
        return None
    var resp = ran.take()
    if resp.status_code == 401:
        # Over HTTP, where a client looks for it.
        var refused = _error(401, id, -32600, "send this application's API key as a bearer token")
        refused.headers[HeaderKey.WWW_AUTHENTICATE] = "Bearer"
        return refused^
    if resp.body_fd >= 0:
        close_fd(resp.body_fd)
        return _said(id, "this is a file, which a tool can't answer with", failed=True)
    var text = String(from_utf8_lossy=Span(resp.body_raw))
    if not text:
        var to = resp.headers.get(HeaderKey.LOCATION).or_else("an empty answer")
        text = String(resp.status_code, " ", resp.status_text, ": ", to)
    return _said(id, text, failed=resp.status_code >= 400)


def _argument(given: String, name: String) -> Optional[String]:
    """An argument as a form sends it: a string's text, a number or `true` as
    it was written. None for `null`, or one not given."""
    var raw = parse_json_raw(given, name)
    if not raw or raw.value() == "null":
        return None
    return parse_json_string(given, name).or_else(raw.value())


def _said(id: String, text: String, *, failed: Bool) -> HTTPResponse:
    var content = String('"content":[{"type":"text","text":', escape_json_string(text), "}]")
    return _result(id, String(content, ',"isError":', "true" if failed else "false"))


def _result(id: String, members: String) -> HTTPResponse:
    var comma = "," if members else ""
    return json(200, "OK", String(
        '{"jsonrpc":"2.0","id":', id, ',"result":{"resultType":"complete"', comma, members, "}}"
    ))


def _error(status: Int, id: String, code: Int, message: String, data: String = "null") -> HTTPResponse:
    return json(status, reason_phrase(status), String(
        '{"jsonrpc":"2.0","id":', id, ',"error":{"code":', code, ',"message":', escape_json_string(message),
        ',"data":', data, "}}"
    ))
