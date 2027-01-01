"""ServerConfig — extracted to avoid circular imports between server.mojo
and event_loop.mojo."""

from m0_server.connection import default_buffer_size
from m0_server.tls_context import TlsContext
from std.os import getenv


def reclaim_from_env() -> Bool:
    """`M0_RECLAIM`: `0` keeps a full loop from taking a slot back (SPEC
    C23); anything else, or nothing, leaves it on. The loop reads it as it
    starts, and a server reads it to word its full-loop notice, so the line
    describes what the loop does."""
    return getenv("M0_RECLAIM", "") != "0"


struct ServerConfig(Copyable, Movable):
    """Configuration for the HTTP server."""

    var max_connections: Int
    """Connections one event loop holds open at once: its slot count.

    Streams may take all of them but `stream_reserve()`, which a loop keeps
    for requests (`stream_limit`, SPEC C20). Every per-slot table a handler
    keeps is sized from this, because slots index those tables directly.
    """

    var max_keepalive_requests: Int
    """Maximum requests per keepalive connection (0 = unlimited)."""

    var socket_buffer_size: Int
    """Size of socket read buffer."""

    var recv_buffer_max: Int
    """Floor for one connection's receive buffer; the cap is `recv_buffer_limit`.

    Never the effective ceiling on its own. A request is headers plus body
    and each has its own limit, so the buffer must be allowed to hold
    `max_total_header_size + max_request_body_size`, or a body the server
    advertises as acceptable is refused — and refused by the buffer check as
    a `400 Bad Request`, not the `413` the body limit sends. That is what
    happened: 2 MB here against the 4 MB body default meant every upload
    between the two failed with a 400 under every `--max-body`, including
    no flag at all; three real Django projects' image uploads found it
    (docs/notes/the-soak-record.md, 2026-08-26).
    """

    var max_request_body_size: Int
    """Maximum request body size."""

    var max_request_uri_length: Int
    """Maximum URI length."""

    var max_total_header_size: Int
    """Maximum total header size in bytes."""

    var header_read_timeout: Int
    """Seconds to wait for complete request headers (0 = no timeout)."""

    var body_read_timeout: Int
    """Seconds to wait for request body (0 = no timeout)."""

    var idle_timeout: Int
    """Seconds to wait for next request on keep-alive connection (0 = no timeout)."""

    var access_log: Bool
    """Write one access log line per completed request to stdout (default: False)."""

    var enable_metrics: Bool
    """Serve Prometheus-format metrics at GET /__metrics (default: False)."""

    var sse_heartbeat_ms: Int
    """Milliseconds between SSE heartbeat comments (default: 15000)."""

    var app_tick_ms: Int
    """Milliseconds between application `tick` hook calls (0 = never, default)."""

    var body_size_notice: String
    """Printed the first time a loop refuses a body as too large; empty
    (the default) prints nothing.

    The 413 itself says only "Payload Too Large", and the application never
    sees the request, so nothing in its log says which knob refused it. The
    server that owns the knob's name writes the sentence (m0serve names
    `--max-body`); the loop says it once, then empties its own copy.
    """

    var body_timeout_notice: String
    """The same, the first time a loop ends a body that stopped arriving
    (`body_read_timeout`)."""

    var stream_cap_notice: String
    """The same, the first time a loop answers a stream 503 because streams
    already hold all its slots but the reserve (`stream_limit`)."""

    var slots_full_notice: String
    """The same, the first time a new connection finds every one of a
    loop's slots in use, whether an idle one was then taken back for it or
    it was refused (SPEC C23)."""

    var queue_timeout_ms: Int
    """The longest a request waits for a handler thread before the loop
    answers it 503, in milliseconds; 0, the default, never does (SPEC E49).
    While a queue stands it is held to a tenth of this (`LaneShed`). It
    reaches a pool lane alone: an asyncio executor queues in its own loop."""

    var queue_shed_notice: String
    """What the loop prints, once, when it first refuses a request for
    `queue_timeout_ms`."""

    var http2: Bool
    """Serve HTTP/2 (SPEC A18) to a client that opens with its preface. Over
    TLS a client opens with it when the handshake chose `h2`, which takes the
    same setting where the context is loaded (`load_tls`)."""

    var tls: TlsContext
    """TLS on every connection when `tls.on()`: the context the entry point
    built before the bind and the fork (`m0_server.tls_context.load_tls`).
    Plain HTTP by default."""

    def __init__(out self):
        self.max_connections = 1024
        # 1000, nginx's default since 1.19.10, from 100: every close is a
        # reconnect for the client, and one per hundred requests was the
        # fast route's whole 99th percentile on a loopback benchmark
        # (docs/notes/pool-tail.md). 0 never closes for count.
        self.max_keepalive_requests = 1000

        self.socket_buffer_size = default_buffer_size
        self.recv_buffer_max = 2 * 1024 * 1024  # a floor; see recv_buffer_limit

        self.max_request_body_size = 4 * 1024 * 1024  # 4MB
        self.max_request_uri_length = 8192
        self.max_total_header_size = 32 * 1024  # 32KB

        self.header_read_timeout = 10
        self.body_read_timeout = 30
        self.idle_timeout = 60

        self.access_log = False
        self.enable_metrics = False
        self.sse_heartbeat_ms = 15000
        self.app_tick_ms = 0
        self.body_size_notice = String("")
        self.body_timeout_notice = String("")
        self.stream_cap_notice = String("")
        self.slots_full_notice = String("")
        self.queue_timeout_ms = 0
        self.queue_shed_notice = String("")
        self.http2 = False
        self.tls = TlsContext()

    def stream_reserve(self) -> Int:
        """Slots a loop keeps for requests, which no stream may take: a
        sixteenth of `max_connections`, and never more than 16.

        A stream holds its slot until its client leaves, so a loop whose
        every slot is a stream refuses every connection after it, its
        health path's among them: a load balancer marks the server dead at
        the moment it is busiest (SPEC C20). Sixteen is room for the health
        checks and the page loads that arrive while streams are full; a
        loop of fewer than 16 slots keeps none, so a test's small loop is
        unchanged.
        """
        var share = self.max_connections // 16
        return share if share < 16 else 16

    def stream_limit(self) -> Int:
        """Streams a loop holds at once: `max_connections` less the reserve.
        One that would be the next is answered 503 (`_finish_response`)."""
        return self.max_connections - self.stream_reserve()

    def recv_buffer_limit(self) -> Int:
        """The most bytes one connection may hold buffered and unprocessed.

        `recv_buffer_max` or the headers-plus-body allowance, whichever is
        larger — so raising `max_request_body_size` (m0serve's `--max-body`)
        raises this with it, whichever field a caller set and in whichever
        order. The check site, `_handle_read_headers` in
        `loop/request.mojo`, compares against this, never against the
        field. The body path checks the body's own sizes instead (review
        record LF70): the buffer also holds the head and the next
        pipelined request.
        """
        var allowance = self.max_total_header_size + self.max_request_body_size
        return self.recv_buffer_max if self.recv_buffer_max > allowance else allowance
