"""The state, the views and the table that joins them.

The state is the list, and nothing sends: `v.live(PAGE)` marks the page
live, so after any write the host runs `page` again for every open tab,
asking for the fragment, and sends the board to the tabs it changed for.

Every view that touches the state runs on the event loop (`on_loop=True`).
A live page is asked for on the loop, with the loop's instance of the
state; under `--blocking-threads N` the host builds a state for every pool
thread too, and a post answered there would land in a list no page shows.
"""

from m0_server import HTTPRequest, HTTPResponse
from m0_host.host import HostContext, ViewState

from m0_http import Views, form, page_or_fragment, reply

from pages import HEALTH, MESSAGES, PAGE, Site, render_board

comptime MAX_MESSAGES = 50
"""The board keeps the newest fifty."""

comptime MAX_TEXT = 1500
"""Bytes in one message; longer is refused, never cut (a cut can split a
UTF-8 character). The page's `maxlength` is 500 characters, which is at
most 1500 bytes, so the browser never sends a message this refuses."""


struct Board(ViewState):
    """The messages, oldest first."""

    var messages: List[String]

    def __init__(out self):
        self.messages = List[String]()

    @staticmethod
    def make(ctx: HostContext) raises -> Self:
        return Board()

    @staticmethod
    def urls() raises -> Views[Self]:
        return board_urls()

    @staticmethod
    def max_workers() -> Int:
        # The list lives in this struct: a second worker would hold a
        # second list, and its tabs would show that one. So `M0_WORKERS=2`
        # and `M0_THREADS=2` are refused (exit 78) rather than served.
        # Several workers need the list where each of them reads it, a
        # SQLite file: a write on any worker has every worker's open tabs
        # asked again (the views page, "A live page").
        return 1

    def add(mut self, var text: String):
        self.messages.append(text^)
        if len(self.messages) > MAX_MESSAGES:
            _ = self.messages.pop(0)


def health(req: HTTPRequest, params: List[String]) -> HTTPResponse:
    return reply.json(200, "OK", '{"status":"ok"}')


def page(req: HTTPRequest, params: List[String], st: Board) raises -> HTTPResponse:
    """GET / — the document with the board as it stands, or the board
    alone when a fragment is asked for, as the host does for an open tab."""
    return page_or_fragment(req, render_board(st.messages), Site())


def post(
    req: HTTPRequest, params: List[String], mut st: Board
) raises -> HTTPResponse:
    """POST /messages — add one. Being a write, it has every open tab sent
    the board again.

    Datastar 1.0 applies an action's answer only when it is a 200: the
    page's `required` keeps an empty message in the browser, and the
    refusals below are for a client that is not the page, as
    `problem+json`.
    """
    var maybe = form(req)
    if not maybe:
        return reply.problem(
            400, "Bad Request",
            "the request body must be application/x-www-form-urlencoded",
            MESSAGES,
        )
    var text = maybe.take().first("text")
    if text.byte_length() == 0 or text.byte_length() > MAX_TEXT:
        return reply.problem(
            422, "Unprocessable Content",
            String("a message is 1 to ", MAX_TEXT, " bytes of text in the field `text`"),
            MESSAGES,
        )
    st.add(text^)
    # The poster's own answer: Datastar reads an `application/json` answer
    # as a signal patch, and `$text` is bound to the input, so this empties
    # it. Other tabs keep whatever their visitor is typing.
    return reply.json(200, "OK", '{"text":""}')


def board_urls() raises -> Views[Board]:
    """The whole URL-to-view mapping."""
    var v = Views[Board]()
    v.add_loop("GET", HEALTH, health)
    v.add_read("GET", PAGE, page, on_loop=True)
    v.live(PAGE)
    v.add_write("POST", MESSAGES, post, on_loop=True)
    return v^
