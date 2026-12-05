"""The m0 arm: a project's tasks, live."""

from std.os import getenv

from m0_server import HTTPRequest, HTTPResponse
from m0_host.flags import host_config
from m0_host.host import HostContext, ViewState, ViewsApp, serve
from m0_http import LIVE_INIT, PageShell, Views, attr, el, page_or_fragment, parse_form, reply, text
from m0_sqlite import Connection, Read, Write, open, prepared


struct Task(Copyable, Defaultable, Movable):
    var id: Int
    var title: String


struct Queries(Defaultable, Movable):
    var of: Read[Task, "SELECT id, title FROM tasks WHERE project = ?1 ORDER BY id", Int]
    var rename: Write["UPDATE tasks SET title = ?2 WHERE id = ?1", Int, String]


struct Tasks(ViewState):
    var q: Queries
    var db: Connection

    @staticmethod
    def make(ctx: HostContext) raises -> Self:
        return Tasks()

    def __init__(out self) raises:
        self.db = open(getenv("M0_DB"))
        self.q = prepared[Queries](self.db)

    @staticmethod
    def urls() raises -> Views[Self]:
        var v = Views[Self]()
        v.add_read("GET", "/tasks", index)
        v.add_write("POST", "/rename", rename)
        v.live("/tasks")
        return v^


struct Site(PageShell):
    def __init__(out self):
        pass

    def wrap(self, fragment: String) raises -> String:
        return String(
            "<!doctype html><title>tasks</title><script type=module src=https://cdn.jsdelivr.net/gh/starfederation/datastar@v1.0.4/bundles/datastar.js></script>",
            "<body ", attr("data-init", LIVE_INIT), ">", fragment,
        )


def index(req: HTTPRequest, params: List[String], st: Tasks) raises -> HTTPResponse:
    var project = reply.param_int(parse_form(req.uri.query_string).first("project"))
    var rows = String()
    for t in st.q.of.all(project):
        rows += el("li", attr("id", String("t", t.id)), text(t.title))
    return page_or_fragment(req, el("ul", attr("id", "tasks"), rows), Site())


def rename(req: HTTPRequest, params: List[String], mut st: Tasks) raises -> HTTPResponse:
    var f = parse_form(String(from_utf8_lossy=Span(req.body_raw)))
    st.q.rename.run(reply.param_int(f.first("id")), f.first("title"))
    return reply.no_content()


def main() raises:
    serve[ViewsApp[Tasks]](host_config())
