"""`WSGIHandler` — the `HTTPService` that serves one WSGI application.

The whole integration between the server and a WSGI application is one
field and one call: hold a `WSGIApp`, delegate every request to it. Three
example apps in this repo carried that handler as identical copies; this is
the one copy, and `m0serve` is the binary that runs it.

Static mounts come first. A request under a mounted prefix is answered by
`StaticFiles` in Mojo — with type, ETag revalidation, ranges, and whatever
`Cache-Control` the deployment chose — and never enters Python. That is the
WhiteNoise/nginx replacement claim, and it is why a slow view queue cannot
delay a stylesheet. Mounts are a `List`, not an `Optional`: `StaticFiles`
has an explicit copy constructor rather than `ImplicitlyCopyable`, which is
what `Optional` requires, and a list of zero or more mounts is the more
honest shape anyway.

`--realtime` adds the hold machinery `apps/django_realtime` carried in its
own `server.mojo`: two `SSERegistry`s (streams and sockets, holding disjoint
slots), `take_hold` on every application response, the WebSocket handshake
the application cannot perform for itself, and `ws_message_request` to give
an inbound frame the shape of a `POST`. Off by default, because it is not
free and not always wanted — it costs two slot arrays, and it makes
`M0-Hold` a header the server *consumes* rather than one an application may
emit for its own purposes. `--health-path` is opt-in for the mirror-image
reason: an application may already route `/health`, and a server that took
the path silently would shadow it.

**Construct after `fork_all()`, never before.** The handler owns the
`WSGIApp`, whose construction is the process's first Python call, and a
forked copy of a live interpreter is not safe — see `WSGIApp`.
"""

from m0_server.broadcast import encode_bus_frame
from m0_server import HTTPService, HTTPRequest, HTTPResponse, OK
from m0_server.c.process import getpid
from m0_server.offload import (
    OffloadPool, STREAM_GEN_NONE, WS_DATAGRAM_MAX, ws_message_room,
    send_bounded, append_i64_le, read_i64_le, ACK_BYTES, ACK_DISCONNECT,
    encode_ack, decode_ack,
)
from m0_server.header import Headers, Header, HeaderKey
from m0_server.websocket import (
    websocket_upgrade, encode_ws_frame, close_frame, WS_OP_TEXT, WS_OP_CLOSE,
    WS_CLOSE_TOO_BIG,
)
from m0_server.c.platform import MSG_DONTWAIT

from std.ffi import c_int, external_call, get_errno
from std.python import Python
from std.time import sleep
from std.sys import stderr

from m0_http import (
    SSERegistry, ReplayJournal, StaticFiles, sse_data_payload,
    shared_id_addr, shared_load,
)
from m0_http.sse.registry import MAX_PENDING_BYTES
from m0_http.sse.format import NO_EVENT_ID, format_sse_event_bytes

from .app import WSGIApp
from .cli import match_mount, is_compiled_mount
from .cli import ServeOptions, static_header_set
from .ws_origin import ws_origin_allowed
from m0_server.hold import (
    take_hold, request_last_event_id, ws_message_request, send_hold_frame,
    HOLD_STREAM, HOLD_WEBSOCKET,
)
from m0_server.broadcast import reserved_stream_url
from .threaded import ThreadHandler, ThreadContext



comptime NOT_POOL_HELD = -2
"""`hold_lane` for a slot no pool thread's view is holding.

Not -1: that is the unmounted pool's own lane, and a sentinel a real lane
can equal would route an executor's socket into a pool."""

comptime NOT_EXECUTOR_OWNED = -2
"""`exec_lane` for a slot no executor opened: `-1` is a real lane (the
unmounted executor), so the sentinel cannot be -1."""

comptime NOT_INLINE_HELD = -1
"""`hold_app` for a slot this handler's own view is not holding: an index
into `apps` is never negative."""

comptime WS_MESSAGE_PATH = "/ws/message"

comptime STREAM_PIECE = 16 * 1024
"""Largest `s` frame a pool thread sends, and its whole credit window:
stop-and-wait, one piece in flight per stream. Small on purpose — the chunk
channel is ONE 256 KB pair shared by every executor (which waits for room
in it, `_ASGI_CHANNEL_WINDOW`) and every pool thread, and on Linux the
kernel charges each datagram's whole skb against the receiver's buffer
(`rmem_max`, ~212 KB). N threads at one piece each is what keeps that sum
bounded; the never-drop wait in
`_place_stream_frame` is the backstop when it is not."""

comptime STREAM_GEN_HELD = -2
"""`stream_gen` of a slot subscribed by an `M0-Hold` (`h`/`H`): no chunk
frame carries this generation, so a stale `s`/`e` for a stream that used
to have this slot number is dropped rather than queued into the hold."""

def _decline_direct(
    pool_addr: Int, handler_addr: Int, state_addr: Int, lane: Int, slot: Int,
) raises -> Bool:
    """The default `WSGIHandler.direct_fn`: never called, because
    `direct_job` declines before consulting it while `direct_state_addr`
    is 0 — but a function-typed field needs a value, and this is it."""
    return False



def _is_mojo_mount(opts: ServeOptions, i: Int) -> Bool:
    """Whether mount `i` is compiled in (`mojo` or `hold`) rather than a
    Python application this handler could build: `is_compiled_mount`, under
    the name this file has always used."""
    return is_compiled_mount(opts, i)


def _first_python_mount(opts: ServeOptions) -> Int:
    """The first mount this handler can actually build an application for.

    Mount 0 is not automatically it: `--mount /native=mojo --mount /=app`
    puts the Mojo mount first. A server with no Python mount at all is
    refused before this is reached (`m0serve.mojo`), so this always finds
    one.
    """
    for i in range(len(opts.mount_prefixes)):
        if not _is_mojo_mount(opts, i):
            return i
    return 0


struct WSGIHandler(ThreadHandler):
    """Serve a WSGI application, with optional static mounts in front of it.

    Also a `ThreadHandler`: under `--threads N` each serving thread calls
    `make(ctx)` to build its own instance — and its own `WSGIApp` and bridge
    — on that thread, from the `ServeOptions` whose address is `ctx.user`.
    """

    var attach_in_func: Bool
    """This handler serves on a thread that holds NO thread state (the loop
    of `_serve_offloaded`, docs/notes/detached-loop.md), so `func` and the
    inline WebSocket serve attach for their own duration. False on pool
    threads and the executor, whose threads are attached for life."""
    var apps: List[WSGIApp]
    """The mounted applications, parallel to `mount_prefixes`.

    Always at least one: a server with no `--mount` holds a single app at
    the empty prefix, so routing has one shape and the ordinary case is the
    degenerate mount rather than a separate path. `WSGIApp` owns a bridge
    and is Movable but not Copyable — copying one would duplicate an
    interpreter handle — and `List` takes a Movable-only element as it is.
    """
    var mount_prefixes: List[String]
    """Each app's prefix, stored without a trailing slash (`''` at the root).
    Longest match wins; see `match_mount` in `cli.mojo`, which is where the
    matching lives so it can be tested without an interpreter."""
    var mounts: List[StaticFiles]
    var streams: SSERegistry
    """Slots held open as SSE streams; capacity 0 unless `--realtime`."""
    var replay: ReplayJournal
    """The last `--replay-frames` numbered frames delivered through this
    loop, so a stream that reconnects with `Last-Event-ID` is caught up on
    what it missed (`_resume`); keeps nothing unless `--realtime`."""
    var shared_id: Int
    """The shared event counter's address (`M0_SHARED_ID_ADDR`), 0 without
    one: where `_resume` reads the newest id allocated anywhere."""
    var sockets: SSERegistry
    """Slots held open as WebSockets; capacity 0 unless `--realtime`.

    A second `SSERegistry` rather than a `WSHub`, for the reason
    `apps/django_realtime` recorded: a hub is one unfiltered room, and what a
    per-connection channel needs is a filter url, a redelivery filter and an
    outbox — which is what this is. The registry never cared whether the
    bytes in an outbox were an SSE event or an RFC 6455 frame. The two hold
    disjoint slots (a connection is one or the other), so every hook can
    simply ask both.
    """
    var realtime: Bool
    var health_path: String
    var thread_index: Int
    """Which serving thread owns this handler; -1 under prefork or alone.

    Reported as `x-thread` on every response when >= 0 and `thread_header`
    is on — the `X-Worker` precedent, and what `smoke-threads` reads to
    prove connections spread.
    """
    var ws_origins: List[String]
    """The origins beside the request's own that a held WebSocket may be
    opened from (`--ws-origin`, `M0_WS_ORIGIN`; `*` any), each through
    `normalize_ws_origin`. Every other origin is answered 403 before the
    upgrade (`ws_origin_allowed`, SPEC I48)."""
    var ws_buffered_noticed: Bool
    """Whether this handler has said that an ASGI application on the
    buffered path was handed a WebSocket upgrade as a plain GET
    (`_notice_buffered_socket`): once, as the origin notice is."""
    var ws_origin_noticed: Bool
    """Whether this handler has named the knob for a refused origin: once,
    because a page on another origin can be refused as often as it
    likes, and the line is about the setting."""
    var thread_header: Bool
    """`M0_THREAD_HEADER=1`: name the serving thread in `x-thread` on every
    response (SPEC F26). Off by default since 1.17.0: the header told every
    client the server's thread layout, and only the server's own gates and
    an operator matching interleaved log lines to responses read it."""
    var asgi_done: List[Bool]
    """ASGI stream slots whose end frame arrived while bytes were still
    pending: the final `sse_drain_slot` hands those bytes out and then
    unsubscribes, which is what flips `sse_is_streaming` and lets the loop
    close the connection after they land."""
    var stream_gen: List[Int]
    """Per slot, the generation of the channel stream it is subscribed to
    — the begin frame's id (`b`/`B`/`P`) — or `STREAM_GEN_HELD` for a hold,
    `STREAM_GEN_NONE` for nothing. Every `s`/`e`/`w`/`x` frame carries its
    stream's generation and is dropped on a mismatch. The FIFO argument
    covers one writer; this covers two: a slot freed by `_close_slot` is
    reused at the next accept, and a producer still inside the application
    can send its next chunk after a DIFFERENT producer's begin subscribed
    the recycled slot — a pool thread's stream and an executor's, or an
    executor's and a hold arriving on the other bus fd — with no channel
    order between them at all."""
    var stream_fd: Int
    """The chunk channel's write end, or -1: where this handler streams a
    WSGI iterable's body when it is a pool thread's (`ThreadContext.
    stream_fd`). The loop's own handler never has one."""
    var stream_app: Int
    """Which application `func` last served; the one `stream_pending` and
    the stream methods ask."""
    var asgi_notify_fd: Int
    """Executor mode only (-1 otherwise): the submit channel's write end,
    used to send the executor a disconnect tag when a streaming slot
    closes — what resolves the app's `receive()` into `http.disconnect`
    and cancels its task."""
    var answers_local: Bool
    """Whether `before_request` answers static mounts and the health path.

    True on every handler that runs on an event loop — the process's own
    under prefork, each serving thread's under `--threads` — and False on a
    pool thread's. The loop calls `before_request` before it submits a job,
    so answering there keeps a stylesheet and `/health` readable whatever
    the pool is busy with, and gives the health path the registries the
    loop drains: a pool thread's own are always empty, and under
    `--realtime --blocking-threads` that reported zero subscribers while
    events were being delivered."""

    var route_prefixes: List[String]
    """Every mount's prefix, compiled mounts included; empty when unmounted.

    `serve_local` answers a path under none of them with the server's 404,
    and it must be the WHOLE table, never `mount_prefixes`: that one holds
    only the Python applications this handler built (a pool thread builds
    just its own), so asking it would 404 every request to a `mojo` or
    `hold` mount. The miss has to be decided before a lane is chosen,
    because the loop's `lane_for` sends a path no mount claims to lane 0,
    and when lane 0 is an executor or a Mojo pool nothing downstream asks
    the question again -- an ASGI application at `/a` answered `/zzz`."""

    var lane: Int
    """Which mount this handler serves (`ThreadContext.lane`), or -1.

    A pool thread stamps it into the reserved hold frame so the loop learns
    which lane a held socket belongs to, which is where its inbound messages
    have to go back to."""

    var ws_pool_fds: List[Int]
    """Loop side: each lane's pool submit write end, or -1.

    An inbound WebSocket message on a held socket is delivered to the mount
    whose view gated the upgrade — `hold_lane[slot]` names it, the frame
    that subscribed the socket carried it, and this is where it goes: set
    for a lane a WSGI pool serves under `--realtime`, and the descriptor
    `OffloadPool.send_ws_message` sends on for that lane."""

    var exec_lane: List[Int]
    """The executor lane whose `b` or `B` begin frame opened this slot's
    stream or socket, or `NOT_EXECUTOR_OWNED`; reset when the connection
    closes.

    It is what makes `sse_slot_disconnected` tell the executor about EVERY
    connection it produced. The subscription is not enough: an application's
    own `websocket.close` and the loop's `_end_socket` both unsubscribe
    before the connection closes, so the disconnect path found nothing
    subscribed, sent no tag, and the socket's task was never told -- its
    `receive()` waited for ever, its cleanup never ran, and a `send` it kept
    reached the next client the loop gave the slot (SPEC L20, L21). The lane
    routes that tag, because the unsubscribe has erased the channel name the
    lane is otherwise read from."""
    var hold_lane: List[Int]
    """Loop side: for a socket a POOL thread's view held, the lane it belongs
    to; `NOT_POOL_HELD` for every other slot.

    `-1` is a real lane (the unmounted pool), so the sentinel cannot be -1.
    It is what separates the three ways a socket can be held on one loop: by
    a pool thread's view (here), by an executor (a reserved filter url), or
    by the loop's own handler (`hold_app`)."""

    var hold_app: List[Int]
    """Loop side: for a socket THIS handler's own view held — the inline
    shape, where one handler serves every WSGI mount — the index in `apps`
    of the application that approved it; `NOT_INLINE_HELD` for every other
    slot.

    `hold_lane`'s record for the third way a socket is held, and for the
    same reason: an inbound message is a synthetic POST into ONE
    application, and the only defensible one is the application that gated
    the upgrade, at its own prefix. Unrecorded, every message went to
    `apps[0]` — with several WSGI mounts inline (`--workers N` or
    `--blocking-threads 0`), a socket the second mount approved had its
    messages served by the first."""

    var hold_notify_fd: Int
    """Set on a `--blocking-threads` handler under `--realtime`: this loop's
    bus write end (`ThreadContext.hold_fd`). A hold taken on a pool thread
    is not subscribed here — this handler's registries are never drained by
    anything — but sent to the loop's handler as a reserved `h` frame, the
    executor's begin-frame seam applied to a second producer. -1 on the
    loop's own handler, whose registries are the ones that count."""

    var stream_lost: List[Bool]
    """Loop side, per slot: this stream's outbox has already refused a frame
    and the connection is being torn down.

    Without it the tear-down is announced and attempted once per refused
    frame — measured at 336 log lines and 336 aborts for ONE flooding
    WebSocket, because the producer does not learn the connection is gone
    until the loop closes it. Cleared where a slot subscribes, which is the
    only place it can still be true of the previous stream."""

    var abort_pool_addr: Int
    """Loop side: this loop's `OffloadPool` address, or 0.

    The one thing a handler cannot otherwise do about a frame it must
    refuse. `sse_peer_frame` runs ON the loop, and its `s`/`w` branches
    queue a producer's bytes into a slot's outbox — a queue that can say
    no (`MAX_PENDING_BYTES`). Refused and discarded, an `s` frame's bytes
    are never drained, so their credit never returns and the producer
    awaits it for ever, while the client is served a body that is short
    under a clean chunked terminator; a refused `w` frame is a WebSocket
    message the peer has no protocol-level way to notice is missing. Both
    end the connection instead, so the truncation is something the client
    can see — a response through `abort_stream`, which is on the pool and
    is the only reason the pool has to be reachable from here; a socket
    through `asgi_done`, because a held 101 never sets `sse_streaming` and
    the loop's abort path requires it."""

    var direct_fn: def (Int, Int, Int, Int, Int) thin raises -> Bool
    """The loop inversion's job entry, or `_decline_direct`.

    Set by `set_direct_executor` on the ONE handler that is both the loop's
    and the executor's under `M0_INVERTED`: `direct_job` calls it with the
    pool, this handler, the executor state, the lane and the slot, and it
    runs the port's job branch on this thread. A function value rather than
    an import so `handler.mojo` never imports `asgi_executor.mojo`, which
    imports it. The default declines, which is what every other handler
    does."""
    var direct_pool_addr: Int
    var direct_state_addr: Int
    var direct_lane: Int
    var lane_notify_fds: List[Int]
    """Per-lane submit write ends, indexed by mount (`--mount` with more
    than one ASGI mount); -1 where a lane has no executor. A disconnect
    tag or an inbound WS message must reach the executor that owns the
    slot — its lane rides in the reserved channel name the executor
    subscribed with, so the lookup is a parse of the slot's own filter
    url, not a table this handler could let drift."""

    var ws_in_sent: List[Int]
    """Per slot: datagram bytes charged toward `WS_IN_WINDOW` since this
    socket's begin ('B' seeds it to zero)."""
    var ws_refused: List[Bool]
    """Per slot: an inbound message was refused and the socket is ending
    (SPEC I26); nothing more it sends is delivered (RFC 6455 §7.1.7)."""
    var ws_closes: List[Int]
    """Held sockets whose refusal Close is queued, for `take_ws_closes`."""
    var ws_closed_with: List[Int]
    """Per slot: the close code the loop reported for this socket
    (`ws_close_code`), carried in its disconnect tag to the executor so the
    application hears it (SPEC L28); 0 when none was reported, which the
    shim reads as 1006."""
    var ws_in_acked: List[Int]
    """Per slot: the shim's cumulative consumed counter, as of the last 'r'
    frame — monotonic, clamped to `ws_in_sent` so a stale ack cannot open
    the window wider than what was charged."""
    var ws_parked: List[List[UInt8]]
    """Per slot: messages taken off the wire that the channel or the window
    refused — `[opcode u8][len u32 LE][payload]` records, FIFO. Bounded by
    ONE read past the window, because the loop stops
    reading the socket while this is non-empty. Parked is owed: nothing
    here is ever dropped, only delivered late."""
    var ws_parked_count: Int
    """How many slots hold parked messages — the guard that keeps
    `take_ws_resumes`'s retry scan off the per-pass hot path."""
    var ws_resume: List[Int]
    """Slots whose parked queue just drained; handed to the loop once via
    `take_ws_resumes` so it re-arms their reads."""

    def __init__(
        out self,
        var app: WSGIApp,
        var mounts: List[StaticFiles],
        realtime: Bool = False,
        var health_path: String = String(""),
        asgi_streaming: Bool = False,
        var root_prefix: String = String(""),
        replay_frames: Int = 64,
        max_connections: Int = 1024,
        thread_header: Bool = False,
        var ws_origins: List[String] = List[String](),
        owns_streams: Bool = True,
    ):
        # One slot is exactly the unmounted case; `mount` grows it.
        self.apps = List[WSGIApp](capacity=1)
        self.apps.append(app^)
        self.attach_in_func = False
        self.mount_prefixes = List[String]()
        self.mount_prefixes.append(root_prefix^)
        self.mounts = mounts^
        self.realtime = realtime
        self.health_path = health_path^
        self.thread_index = -1
        self.thread_header = thread_header
        self.ws_origins = ws_origins^
        self.ws_origin_noticed = False
        self.ws_buffered_noticed = False
        self.asgi_notify_fd = -1
        self.lane = -1
        self.ws_pool_fds = List[Int]()
        self.route_prefixes = List[String]()
        self.answers_local = True
        self.hold_notify_fd = -1
        self.abort_pool_addr = 0
        self.direct_fn = _decline_direct
        self.direct_pool_addr = 0
        self.direct_state_addr = 0
        self.direct_lane = -1
        self.lane_notify_fds = List[Int]()
        # Capacity 0 when neither mode is on. Every `SSERegistry` method
        # already guards on `slot >= _capacity`, so the hooks below stay
        # correct unconditionally and a plain deployment pays nothing for
        # them — no branch in the hot path, and no branch to get wrong.
        # `asgi_streaming` (the executor mode) needs the same registries:
        # they are the per-slot outboxes ASGI response chunks ride.
        # `max_connections` is the loop's own (`ServeOptions.loop_connections`):
        # slots index the registries directly, so a slot the loop can hand
        # out and a registry cannot hold is a subscription that silently
        # does not happen. It was a constant 1024 while the loop's count was.
        # A pool thread's handler (`owns_streams=False`, from `make`) sizes
        # them at 0: the streaming hooks run on the loop's handler, a hold
        # taken on a pool thread travels to it as a frame, and nothing drains
        # a pool thread's registries. Sized by the count, each thread's copy
        # was about 200 B a slot for nothing, 1600 B at the default eight
        # threads (#657; docs/notes/a-loop-keeps-slots-for-requests.md).
        var slots = (
            max_connections
            if owns_streams and (realtime or asgi_streaming)
            else 0
        )
        self.streams = SSERegistry(slots)
        self.sockets = SSERegistry(slots)
        self.replay = ReplayJournal(replay_frames if realtime else 0)
        self.shared_id = shared_id_addr() if realtime else 0
        if self.shared_id != 0:
            # Frames siblings published before this loop existed — a
            # respawned worker's case — are history it does not have, so a
            # client resuming from before them is told so rather than
            # silently served the live feed alone.
            self.replay.start_after(shared_load(self.shared_id))
        self.asgi_done = List[Bool](capacity=slots)
        self.exec_lane = List[Int](capacity=slots)
        self.hold_lane = List[Int](capacity=slots)
        self.hold_app = List[Int](capacity=slots)
        self.stream_gen = List[Int](capacity=slots)
        self.stream_lost = List[Bool](capacity=slots)
        self.ws_in_sent = List[Int](capacity=slots)
        self.ws_in_acked = List[Int](capacity=slots)
        self.ws_closed_with = List[Int](capacity=slots)
        self.ws_refused = List[Bool](capacity=slots)
        self.ws_closes = List[Int]()
        self.ws_parked = List[List[UInt8]](capacity=slots)
        for _ in range(slots):
            self.asgi_done.append(False)
            self.exec_lane.append(NOT_EXECUTOR_OWNED)
            self.hold_lane.append(NOT_POOL_HELD)
            self.hold_app.append(NOT_INLINE_HELD)
            self.stream_gen.append(STREAM_GEN_NONE)
            self.stream_lost.append(False)
            self.ws_in_sent.append(0)
            self.ws_in_acked.append(0)
            self.ws_closed_with.append(0)
            self.ws_refused.append(False)
            self.ws_parked.append(List[UInt8]())
        self.ws_parked_count = 0
        self.ws_resume = List[Int]()
        self.stream_fd = -1
        self.stream_app = -1

    @staticmethod
    def mounts_for(opts: ServeOptions) -> List[StaticFiles]:
        """The static mounts `opts` names, in order."""
        var mounts = List[StaticFiles]()
        for i in range(len(opts.static_prefixes)):
            mounts.append(
                StaticFiles(
                    opts.static_dirs[i], opts.static_prefixes[i],
                    cache_control=opts.static_cache_control,
                    headers=static_header_set(opts),
                )
            )
        return mounts^

    @staticmethod
    def for_options(
        var app: WSGIApp, opts: ServeOptions, owns_streams: Bool = True
    ) raises -> Self:
        """The handler `opts` describes, around an already-built `WSGIApp`.

        `owns_streams=False` is a pool thread's handler: its stream tables
        are sized at 0, since the loop's handler holds every stream."""
        return Self(
            app^, Self.mounts_for(opts), opts.realtime, opts.health_path,
            asgi_streaming=opts.asgi_streaming,
            replay_frames=opts.replay_frames,
            max_connections=opts.loop_connections(),
            thread_header=opts.thread_header,
            owns_streams=owns_streams,
            ws_origins=opts.ws_origins.copy(),
        )

    @staticmethod
    def build(
        opts: ServeOptions,
        multiprocess: Bool,
        multithread: Bool,
        lifespan: Bool,
        project_path: String = String(""),
        only_mount: Int = -1,
        owns_streams: Bool = True,
    ) raises -> Self:
        """The handler `opts` describes, applications and all.

        The one place applications are constructed, so the mounted and
        unmounted shapes cannot drift: without `--mount` this builds the
        single positional app at the empty prefix, and with it, one app per
        mount carrying its prefix as `script_name`. Every caller that needs
        a handler — m0serve's own path, a `--threads` serving thread, a
        `--blocking-threads` pool thread — comes through here.

        `only_mount >= 0` builds JUST that mount, at its own prefix. That is
        what a pool thread bound to one submit lane wants: it can never
        receive another mount's job, and building the rest would run one
        lifespan per mount per thread for applications it will never call.
        The router still works — a one-mount table has one entry, and every
        job the thread receives already belongs to it.

        `owns_streams=False` is the pool thread's too: the loop's handler
        holds every stream, so this one sizes its stream tables at 0.
        """
        if len(opts.mount_prefixes) == 0:
            var app = WSGIApp(
                opts.module,
                server_name=opts.host,
                server_port=String(opts.port),
                attribute=opts.attribute,
                project_path=project_path,
                multiprocess=multiprocess,
                multithread=multithread,
                protocol=opts.protocol,
                lifespan=lifespan,
                secure=opts.tls.on(),
            )
            return Self.for_options(app^, opts, owns_streams=owns_streams)

        # A `--mount X=mojo` has no Python object to build. Skip it here and
        # never register its prefix, so `app_for` answers -1 and a request
        # that somehow reaches this handler gets `_unmounted()`'s 404 rather
        # than another mount's application. The Mojo mount is served by
        # `MojoPool` threads on its own lane and never arrives here in the
        # ordinary path.
        var head = only_mount if only_mount >= 0 else _first_python_mount(opts)
        var first = WSGIApp(
            opts.mount_modules[head],
            server_name=opts.host,
            server_port=String(opts.port),
            attribute=opts.mount_attributes[head],
            project_path=project_path,
            multiprocess=multiprocess,
            multithread=multithread,
            protocol=opts.protocol,
            lifespan=lifespan,
            script_name=opts.mount_prefixes[head],
            secure=opts.tls.on(),
        )
        var handler = Self(
            first^, Self.mounts_for(opts), opts.realtime, opts.health_path,
            asgi_streaming=opts.asgi_streaming,
            root_prefix=opts.mount_prefixes[head],
            replay_frames=opts.replay_frames,
            max_connections=opts.loop_connections(),
            thread_header=opts.thread_header,
            ws_origins=opts.ws_origins.copy(),
            owns_streams=owns_streams,
        )
        handler.route_prefixes = opts.mount_prefixes.copy()
        if only_mount >= 0:
            return handler^
        for i in range(len(opts.mount_prefixes)):
            if i == head or _is_mojo_mount(opts, i):
                continue
            handler.mount(
                opts.mount_prefixes[i],
                WSGIApp(
                    opts.mount_modules[i],
                    server_name=opts.host,
                    server_port=String(opts.port),
                    attribute=opts.mount_attributes[i],
                    multiprocess=multiprocess,
                    multithread=multithread,
                    protocol=opts.protocol,
                    lifespan=lifespan,
                    script_name=opts.mount_prefixes[i],
                    secure=opts.tls.on(),
                ),
            )
        return handler^

    @staticmethod
    def make(ctx: ThreadContext) raises -> Self:
        """Build this thread's handler from the `ServeOptions` at `ctx.user`.

        Two callers, and the same reasoning covers both: a `--threads N`
        serving loop, and a `--blocking-threads N` handler in the pool behind
        one. Either way the module was imported before any thread existed —
        on main under `--threads`, in the forked worker under
        `--blocking-threads` — so `WSGIApp` here is a `sys.modules` hit plus a
        fresh shim namespace; `project_path` is left empty for that reason
        (the path is already on `sys.path`, and appending it again per thread
        would only grow the list).

        Under `--realtime` the registries are per-thread too, which is the
        whole point: a held connection belongs to the loop that accepted it,
        and so does its outbox. Fan-out between threads is the same
        `BroadcastBus` prefork uses — a socketpair does not care whether the
        peer is a process or a thread.
        """
        var opts = Pointer[ServeOptions, MutUntrackedOrigin](
            unsafe_from_address=ctx.user
        )
        var handler = Self.build(
            opts[],
            # True under `--workers W --blocking-threads B`, where this thread
            # really is one of B in one of W processes; False under
            # `--threads`, which is mutually exclusive with `--workers > 1` and
            # so always leaves `workers` at 1. PEP 3333 asks about the
            # deployment, not about who is asking, and `smoke-django` checks
            # both flags against the mode it started.
            multiprocess=opts[].workers > 1,
            multithread=True,
            # False only in executor mode, where this handler is the
            # queue-overflow fallback and the loop's executor owns the one
            # lifespan.
            lifespan=opts[].handler_lifespan,
            only_mount=ctx.lane,
            # A pool thread's stream tables would be sized by the count and
            # never used: its holds travel to the loop's handler as frames.
            owns_streams=not ctx.pool,
        )
        handler.thread_index = ctx.index
        handler.hold_notify_fd = ctx.hold_fd
        handler.lane = ctx.lane
        handler.answers_local = not ctx.pool
        handler.stream_fd = ctx.stream_fd
        if ctx.pool and ctx.stream_fd >= 0:
            # A pool thread with a chunk channel streams the iterables an
            # application does not size. Never the loop's own handler: a
            # body produced on the loop thread is the hostage problem the
            # pool exists to remove, so there the shim keeps joining.
            for i in range(len(handler.apps)):
                handler.apps[i].set_stream_capable(True)
        return handler^

    def mount(mut self, var prefix: String, var app: WSGIApp):
        """Add a second (or later) application at `prefix`.

        The first application is the constructor's, whose prefix is
        `root_prefix` — so this only ever appends, and there is never a
        placeholder app to displace.
        """
        self.mount_prefixes.append(prefix^)
        self.apps.append(app^)

    def app_for(self, path: String) -> Int:
        """Index of the application serving `path`, or -1 for no mount."""
        return match_mount(self.mount_prefixes, path)

    def set_asgi_notify(mut self, fd: Int):
        """Executor-mode wiring: where stream disconnect tags are sent."""
        self.asgi_notify_fd = fd

    def set_abort_pool(mut self, addr: Int):
        """Loop-side wiring: this loop's `OffloadPool`, for `abort_stream`.

        Set unconditionally beside the pool the loop is given, on the LOOP's
        handler only — a pool thread aborts through the pool it is already
        holding. See `abort_pool_addr`."""
        self.abort_pool_addr = addr

    def set_direct_executor(
        mut self, pool_addr: Int, state_addr: Int, lane: Int,
        job_fn: def (Int, Int, Int, Int, Int) thin raises -> Bool,
    ):
        """Inverted-mode wiring: this handler is the loop's AND the executor's,
        on one thread, and `direct_job` takes jobs itself through `job_fn`."""
        self.direct_pool_addr = pool_addr
        self.direct_state_addr = state_addr
        self.direct_lane = lane
        self.direct_fn = job_fn

    def peer_finished(mut self, slot: Int, lane: Int):
        """`HTTPService.peer_finished`: tell the executor that `slot`'s
        client has finished sending, so an application parked in
        `receive()` hears `http.disconnect` (SPEC L42). The disconnect
        tag with the reserved code `PEER_FINISHED`, which the shim reads
        as a notice: nothing is cancelled and the task is not marked
        gone, so an answer it still produces, or the rest of one it is
        streaming (SPEC A45), is sent."""
        if self.asgi_notify_fd < 0:
            return
        if self.direct_state_addr != 0:
            try:
                self.apps[0]._bridge.notify_disconnect(slot, PEER_FINISHED)
            except e:
                print("inverted executor: peer-finished notify raised: " + String(e), file=stderr)
            return
        _send_disconnect_tag(self._notify_fd_for_lane(lane), slot, PEER_FINISHED)

    def direct_job(mut self, slot: Int) -> Bool:
        """`HTTPService.direct_job`: take the parked request on this thread.

        Only the inverted executor's handler has a `direct_fn` that does
        anything; everywhere else this is the trait's default, declining.
        A raise inside the job branch is already a 500 parked for the slot,
        so it is logged rather than propagated — the read path that calls
        this is non-raising, like every other hook it calls.
        """
        if self.direct_state_addr == 0:
            return False
        var self_ptr = Pointer(to=self)
        var self_addr = Pointer(to=self_ptr).unsafe_bitcast[Int]()[]
        try:
            _ = self.direct_fn(
                self.direct_pool_addr, self_addr, self.direct_state_addr,
                self.direct_lane, slot,
            )
        except e:
            print("inverted executor: direct job raised: " + String(e), file=stderr)
        return True

    def _claim_lost(mut self, slot: Int, what: String) -> Bool:
        """Name a frame this handler's outbox refused, ONCE per stream.

        Returns whether this caller is the one that has to tear the
        connection down — False if the stream has already been given up on,
        which is the common case: the producer goes on sending until the
        loop closes the connection and its disconnect reaches it, so one
        overflowing WebSocket produced 336 refusals where one is the news.
        Named at all because every one of these was silent before: the
        queue's refusal was discarded at both call sites and the frame
        simply vanished."""
        if slot < 0 or slot >= len(self.stream_lost):
            return False
        if self.stream_lost[slot]:
            return False
        self.stream_lost[slot] = True
        print(
            "m0serve: slot " + String(slot) + "'s outbox refused a "
            + what + " (backpressure at " + String(MAX_PENDING_BYTES)
            + " bytes pending) — ending this connection rather than "
            "dropping bytes the client cannot know are missing",
            file=stderr,
        )
        return True

    def _abort_stream(mut self, slot: Int, gen: Int):
        """Close a streamed RESPONSE without its chunked terminator.

        The abort rides the completion channel and the loop applies it after
        that batch's completions. Unsubscribing instead would end the stream
        the ordinary way — a short body under a clean terminator, which is
        exactly the silent-wrong this refuses. Only for an `s` stream: the
        loop's abort path requires the slot to be `slot_sse`, which a
        WebSocket's 101 never sets."""
        if self.abort_pool_addr == 0:
            return
        ref pool = Pointer[OffloadPool, MutUntrackedOrigin](
            unsafe_from_address=self.abort_pool_addr
        )[]
        _ = pool.abort_stream(slot, gen)

    def _end_socket(mut self, slot: Int):
        """Close a WebSocket after flushing what is already queued.

        A socket's outbox is unframed, so `asgi_done` is the whole
        mechanism: the next drain hands out every pending byte, unsubscribes,
        and the loop's `ended and not framed` branch closes the connection.
        The peer sees the bytes that exist and then a close with no close
        frame — the truth about a message stream with a hole in it."""
        self._end_once_drained(slot)

    def _end_once_drained(mut self, slot: Int):
        """End `slot`'s stream at the drain that hands out its last bytes
        (`asgi_done`, read by `sse_drain_slot`), and name the slot to the
        loop so that drain comes (`take_ready_streams`, SPEC C24): with
        nothing more queued for it, nothing else would. Every end of a
        stream with bytes still pending comes through here."""
        if slot >= 0 and slot < len(self.asgi_done):
            self.asgi_done[slot] = True
            self.streams.mark_ready(slot)
            self.sockets.mark_ready(slot)

    def set_ws_pool_notify(mut self, lane: Int, fd: Int):
        """Realtime-with-a-pool wiring: lane `lane`'s submit write end.

        Where an inbound WebSocket message goes when the socket was held by
        a pool thread's view. Grows the table as lanes arrive; lane -1 (the
        unmounted pool) takes slot 0."""
        var at = lane if lane > 0 else 0
        while len(self.ws_pool_fds) <= at:
            self.ws_pool_fds.append(-1)
        self.ws_pool_fds[at] = fd

    def set_lane_notify(mut self, lane: Int, fd: Int):
        """Mounted executor wiring: lane `lane`'s submit write end.

        Grows the table as lanes arrive; the first ASGI lane also becomes
        the default (`asgi_notify_fd`), so the `was_asgi` guard and the
        unmounted path keep one shape."""
        while len(self.lane_notify_fds) <= lane:
            self.lane_notify_fds.append(-1)
        self.lane_notify_fds[lane] = fd
        if self.asgi_notify_fd < 0:
            self.asgi_notify_fd = fd

    def _notify_fd_for(self, url: String) -> Int:
        """The submit fd of the executor that subscribed `url`.

        The lane is the second number of the reserved channel name; absent
        (the unmounted server, or a frame from before lanes existed) means
        the one executor there is."""
        return self._notify_fd_for_lane(_parse_stream_lane(url.as_bytes()))

    def _notify_fd_for_lane(self, lane: Int) -> Int:
        """The submit fd of executor lane `lane`; the one executor there is
        for `-1` or a lane with no fd of its own."""
        if (
            lane >= 0
            and lane < len(self.lane_notify_fds)
            and self.lane_notify_fds[lane] >= 0
        ):
            return self.lane_notify_fds[lane]
        return self.asgi_notify_fd

    def shutdown(mut self):
        """Every application's teardown (ASGI lifespan shutdown; WSGI no-op).

        Reverse order, the mirror of construction: a later mount may have
        started against state an earlier one set up.
        """
        for i in range(len(self.apps) - 1, -1, -1):
            self.apps[i].shutdown()

    def serve_local(mut self, req: HTTPRequest) raises -> Optional[HTTPResponse]:
        """A static-mount or health answer, entirely in Mojo — or None.

        Split out of `func` for the asyncio executor, whose pump must
        answer these itself (never entering Python) while everything else
        becomes a task on the shim's loop.
        """
        # Static assets first: answered in Mojo, never entering Python, so a
        # slow view queue cannot delay a stylesheet.
        for i in range(len(self.mounts)):
            var hit = self.mounts[i].serve(req)
            if hit:
                return hit^
        if (
            self.health_path.byte_length() > 0
            and req.uri.path == self.health_path
        ):
            return self._health()
        # `/ws/message` is the server's to synthesise, not a client's to
        # request. An inbound WebSocket frame is delivered to the
        # application as a POST there, carrying `M0-Channel`, `M0-Slot` and
        # `M0-Opcode` — headers a client can also simply send, to a URL
        # that is an ordinary route in the application's urlconf and must
        # be CSRF-exempt to accept the synthetic request at all. So the
        # view's premise, that "the client is the server itself, on the far
        # side of a connection Django already authorised at upgrade time",
        # held only because nobody had tried the other way in.
        #
        # A request that arrived over the wire is refused here; the
        # synthetic one never passes through `serve_local`
        # (`_serve_synthetic` calls the owning application's `serve`
        # directly), so the real path is untouched.
        # 404 rather than 403: the route's existence is not a client's
        # business.
        #
        # Only under `--realtime`, which is what makes the path mean
        # anything. Without it an application may route `/ws/message`
        # itself and this must not shadow it.
        if self.realtime and self._is_ws_message_path(req.uri.path):
            return _not_found_response()
        # A path no mount claims, answered here because this is the last
        # place that sees every request before a lane is chosen: the loop
        # calls it through `before_request` ahead of `lane_for`, the
        # executor's pump before it spawns a task, and `func` before it asks
        # `app_for`. After the static files and the health path, which are
        # the server's own and live outside every mount.
        if (
            len(self.route_prefixes) > 0
            and match_mount(self.route_prefixes, req.uri.path) < 0
        ):
            return _unmounted()
        return None

    def _is_ws_message_path(self, path: String) -> Bool:
        """Whether `path` names the synthetic WebSocket-message endpoint.

        Under every mount, not just the bare one: the synthetic request is
        built at the prefix of the mount whose view holds the socket, plus
        `WS_MESSAGE_PATH` (`serve_ws_message` on a pool thread, `_ws_forward`
        inline), so on `--mount /app=...` the application's route is at
        `/app/ws/message` and a reservation that only compared the bare path
        would have left it reachable from the network — the exact hole the
        reservation exists to close, still open in the one configuration
        where the path is not obvious.
        """
        if path == WS_MESSAGE_PATH:
            return True
        for i in range(len(self.mount_prefixes)):
            if self.mount_prefixes[i].byte_length() > 0:
                if path == self.mount_prefixes[i] + WS_MESSAGE_PATH:
                    return True
        return False

    def set_attach_in_func(mut self):
        """This handler's thread holds no thread state: `func` attaches itself."""
        self.attach_in_func = True

    def func(mut self, req: HTTPRequest) raises -> HTTPResponse:
        if not self.attach_in_func:
            return self._func_attached(req)
        # The detached loop's inline fallback (a full submit queue, or a pool
        # that is not accepting): the one place the loop thread runs Python.
        # `PyGILState_Ensure` re-attaches the thread's own saved state and
        # `Release` puts it back, so the loop leaves as it came.
        ref cpy = Python().cpython()
        var gs = cpy.PyGILState_Ensure()
        var resp: HTTPResponse
        try:
            resp = self._func_attached(req)
        except e:
            cpy.PyGILState_Release(gs)
            raise e^
        cpy.PyGILState_Release(gs)
        return resp^

    def _serve_synthetic(mut self, req: HTTPRequest, app: Int) raises:
        """Run a synthetic `/ws/message` POST through `apps[app]` — the
        application whose view holds the socket — attaching first when this
        handler's thread holds no thread state; the response is discarded
        (what the view does is the point)."""
        if not self.attach_in_func:
            _ = self.apps[app].serve(req)
            return
        ref cpy = Python().cpython()
        var gs = cpy.PyGILState_Ensure()
        try:
            _ = self.apps[app].serve(req)
        except e:
            cpy.PyGILState_Release(gs)
            raise e^
        cpy.PyGILState_Release(gs)

    def _func_attached(mut self, req: HTTPRequest) raises -> HTTPResponse:
        var local = self.serve_local(req)
        if local:
            return local.take()

        var which = self.app_for(req.uri.path)
        if which < 0:
            return _unmounted()

        self.stream_app = which
        if (
            self.apps[which].is_asgi
            and not self.ws_buffered_noticed
            and req.headers.value_equals_ignore_case(HeaderKey.UPGRADE, "websocket")
        ):
            self._notice_buffered_socket(req.uri.path)
        if not self.realtime:
            return self.apps[which].serve(req)

        var slot = req.slot_id
        var resp = self.apps[which].serve(req)
        var hold = take_hold(resp)

        if hold.mode == HOLD_STREAM:
            if slot < 0:
                return _conflict()
            if self.hold_notify_fd >= 0:
                # A pool thread. The registries the loop drains are the
                # loop handler's, not this one's, so the hold travels there
                # as a reserved frame on this loop's bus channel — sent
                # BEFORE this response completes, the executor's
                # begin-before-head order. Publishes are FIFO behind it on
                # the same channel, so none is lost to the gap; and with no
                # executor there is no end-of-stream signal for the loop to
                # misread a not-yet-subscribed slot as, so a frame drained
                # a pass late is a stream that starts a pass late, nothing
                # worse. A frame the channel would not take is a client
                # holding a dead stream, which is why that is a 503 and not
                # a shrug.
                if not send_hold_frame(
                    self.hold_notify_fd, slot,
                    request_last_event_id(req), hold.channel,
                    kind=String("h"), lane=self.lane,
                ):
                    return _hold_unavailable()
                resp.headers["x-worker"] = String(getpid())
                return resp^
            # A reconnecting client tells us where it left off: the
            # registry's delivery filter declines to re-send what it
            # already has, and `_resume` queues what it missed, or says
            # that it cannot.
            var last = request_last_event_id(req)
            self.streams.subscribe(slot, hold.channel, last)
            self._resume(slot, hold.channel, last)
            resp.headers["x-worker"] = String(getpid())
            return resp^

        if hold.mode == HOLD_WEBSOCKET:
            if slot < 0:
                return _conflict()
            # The application approved the upgrade; performing it is ours.
            # The handshake reads the client's key off the ORIGINAL request
            # — a buffered, re-encoded WSGI response has no way to compute
            # the accept value, which is why approval and performance are
            # split at all.
            var upgraded = websocket_upgrade(req)
            if not upgraded:
                # Approved a WebSocket for a request that never asked for
                # one. Nothing to upgrade, and the app's body would be a lie.
                return _upgrade_required()
            var ws_resp = upgraded.take()
            if ws_resp.status_code != 101:
                # A malformed or wrong-version handshake: 400/426, verbatim.
                return ws_resp^
            # Before the hold frame and the subscription, so a refusal
            # leaves nothing to undo. The view approved a socket; it did not
            # ask which page opened it (`ws_origin.mojo`).
            var origin = req.headers.get("origin").or_else(String(""))
            var host = req.headers.get(HeaderKey.HOST).or_else(String(""))
            if not ws_origin_allowed(
                origin, host,
                req.headers.get("x-forwarded-host").or_else(String("")),
                self.ws_origins,
            ):
                self._notice_origin(origin, host)
                return _cross_origin_refused()
            # The view's response cannot be the reply, and its cookies are
            # not the response's to lose: a session the approving view
            # wrote exists only in its `Set-Cookie`. They ride the 101 (RFC
            # 6455 section 4.2.2 allows it), line for line as the stream
            # hold's head carries them, and only once the upgrade is
            # certain: no refusal above takes one (SPEC I49).
            ws_resp.cookies = resp.cookies.copy()
            ws_resp.headers["x-worker"] = String(getpid())
            if self.hold_notify_fd >= 0:
                # A pool thread: the handshake is ours (the client's key is
                # in the request we hold), but the subscription belongs to
                # the loop, and so does the socket. The frame carries this
                # thread's LANE as well as the channel — an inbound message
                # comes back to the mount whose view gated the upgrade, and
                # nothing else can name it.
                if not send_hold_frame(
                    self.hold_notify_fd, slot,
                    request_last_event_id(req), hold.channel,
                    kind=String("H"), lane=self.lane,
                ):
                    return _hold_unavailable()
                return ws_resp^
            # At the request's `Last-Event-ID` (the upgrade IS an HTTP GET),
            # clamped to the head as the SSE branch's `_resume` clamps it;
            # nothing is replayed (`_socket_last_id`).
            self.sockets.subscribe(
                slot, hold.channel,
                self._socket_last_id(request_last_event_id(req)),
            )
            # And which application approved it: this handler serves every
            # WSGI mount inline, and the socket's messages go back to this
            # one alone, at its own prefix (`_ws_forward`).
            if slot < len(self.hold_app):
                self.hold_app[slot] = which
            return ws_resp^

        return resp^

    def _notice_origin(mut self, origin: String, host: String):
        """Name the knob, once per handler, for a WebSocket refused its
        origin. The origin is the client's to send, so the line quotes it
        and says where it would go, not that it should."""
        if self.ws_origin_noticed:
            return
        self.ws_origin_noticed = True
        print(
            "m0serve: a WebSocket from Origin " + origin + " was answered"
            " 403, its host not this request's (" + host + "); if that page"
            " is yours, add --ws-origin " + origin + " or M0_WS_ORIGIN, or"
            " '*' for any origin",
            file=stderr,
        )

    def _notice_buffered_socket(mut self, path: String):
        """Say, once per handler, why a WebSocket did not open: an ASGI
        application reached through `func` is on the buffered path, which
        builds an `http` scope for every request, an upgrade among them,
        so the application answers the handshake as a plain GET, with its
        404 where the route is a socket's alone. Nothing here refuses the
        request: a path may serve both, and the application's answer is
        the answer. The executor takes an upgrade before any handler does
        (`dispatch_job`), so this never fires there (SPEC L35)."""
        self.ws_buffered_noticed = True
        print(
            "m0serve: a WebSocket upgrade for " + path + " reached the"
            " application as a plain GET: an ASGI application under"
            " --blocking-threads (M0_BLOCKING_THREADS) above 0 is served on"
            " the buffered path, which has no websocket scope; leave the"
            " flag off, or set it to 0, to serve sockets on the executor",
            file=stderr,
        )

    def _health(self) -> HTTPResponse:
        """Liveness, and under `--realtime` the live subscriber counts.

        Answered here rather than in the application on purpose: the counts
        are how a smoke asserts that a vanished client was actually
        unsubscribed, and they have to stay readable while a slow view has
        the interpreter busy. Under a pool that means answered on the LOOP
        (`before_request`, `answers_local`): a pool thread's registries are
        never the ones being drained, and its count would be a lie.
        """
        var body = String('{"status":"ok"')
        if self.realtime:
            body += ',"subscribers":' + String(self.streams.active_count())
            body += ',"sockets":' + String(self.sockets.active_count())
        body += "}"
        return OK(body, "application/json")

    def before_request(mut self, req: HTTPRequest) -> Optional[HTTPResponse]:
        # The loop's hook, called before a job is submitted: static mounts
        # and the health path are answered here, in Mojo, on the loop — see
        # `answers_local`. A pool thread's handler declines, so the same
        # request is never answered twice. `serve_local` may raise on a
        # static file's I/O; that is `func`'s to report as a 500, not this
        # hook's, which the trait declares non-raising.
        if not self.answers_local:
            return None
        try:
            return self.serve_local(req)
        except:
            return None

    def after_response(
        mut self, req_method: String, req_path: String, mut resp: HTTPResponse
    ):
        if self.thread_header and self.thread_index >= 0:
            resp.headers["x-thread"] = String(self.thread_index)

    # --- Streamed WSGI bodies: the pool thread as a chunk-channel producer. ---

    def stream_pending(self) -> Bool:
        return (
            self.stream_app >= 0
            and self.stream_app < len(self.apps)
            and self.apps[self.stream_app]._bridge.stream_pending
        )

    def stream_begin(
        mut self, slot: Int, gen: Int, ack_fd: Int, mut pool: OffloadPool
    ) -> Bool:
        if self.stream_fd < 0 or not self.stream_pending():
            return False
        var empty = List[UInt8]()
        var frame = encode_bus_frame(
            pool_stream_url(slot, self.lane, ack_fd), gen, Span(empty)
        )
        if pool.send_stream_chunk(Span(frame)):
            return True
        # The channel would not take ~60 bytes after 64 tries: the loop is
        # not draining it. Nothing will feed this stream; close the iterable
        # so the caller can answer with a response the client can parse.
        self.apps[self.stream_app].stream_close()
        self.stream_app = -1
        return False

    def stream_pump(
        mut self, slot: Int, gen: Int, ack_read_fd: Int, mut pool: OffloadPool
    ):
        if self.stream_app < 0 or self.stream_app >= len(self.apps):
            return
        var app_index = self.stream_app
        var credit = STREAM_PIECE
        var gone = False
        var aborted = False
        while True:
            var chunk: List[UInt8]
            try:
                chunk = self.apps[app_index].stream_next()
            except e:
                # The generator raised after its head went out. The head
                # is on the wire, so the only honest answer is a truncated
                # body: abort, and the loop closes without a terminator.
                print(
                    "m0serve: streamed response raised after its head: "
                    + String(e),
                    file=stderr,
                )
                aborted = True
                break
            if len(chunk) == 0:
                break
            var offset = 0
            while offset < len(chunk):
                var n = STREAM_PIECE
                if len(chunk) - offset < n:
                    n = len(chunk) - offset
                # Before every piece, take whatever the loop has already
                # acked without blocking — credit, or the disconnect that
                # rides the same fd. A stream of small events never runs
                # out of a 16 KB window, so without this poll a thread
                # whose client vanished would produce until shutdown.
                var polled = _poll_acks(ack_read_fd, slot, credit)
                if polled < 0:
                    gone = True
                    break
                credit = polled
                # Stop-and-wait: the previous piece must have been drained
                # and acked before the next goes out. The wait is detached;
                # a disconnect arrives on the same fd as credit does.
                while credit < n:
                    var acked = _wait_ack(ack_read_fd, slot)
                    if acked < 0:
                        gone = True
                        break
                    credit += acked
                if gone:
                    break
                var frame = encode_bus_frame(
                    asgi_stream_url(String("s"), slot, self.lane), gen,
                    Span(chunk)[offset : offset + n],
                )
                var placed = _place_stream_frame(pool, frame, ack_read_fd, slot)
                if placed == 0:
                    gone = True
                    break
                if placed < 0:
                    # Unplaceable after waiting detached ~5 s: the loop is
                    # not draining the channel at all. Abort rather than
                    # let a truncated body look complete.
                    print(
                        "m0serve: chunk channel full, abandoning slot "
                        + String(slot) + "'s stream — the response is truncated",
                        file=stderr,
                    )
                    aborted = True
                    break
                credit -= n
                offset += n
            if gone or aborted:
                break
        # Always: the application's close(), once, whatever ended this.
        self.apps[app_index].stream_close()
        self.stream_app = -1
        if gone:
            return
        if aborted:
            _ = pool.abort_stream(slot, gen)
            return
        var empty = List[UInt8]()
        var end = encode_bus_frame(
            asgi_stream_url(String("e"), slot, self.lane), gen, Span(empty)
        )
        if _place_stream_frame(pool, end, ack_read_fd, slot) < 0:
            _ = pool.abort_stream(slot, gen)

    # --- Held connections. Inert at capacity 0, so no `realtime` branch. ---

    def take_ready_streams(mut self, mut slots: List[Int]) -> Bool:
        """The streams with something for the loop's drain (SPEC C24): every
        slot either registry queued for or unsubscribed since the last
        pass, and every stream set to end (`_end_once_drained`). Those are
        all the drain's inputs here -- `sse_drain_slot` reads the two
        registries and `asgi_done`, `sse_is_streaming` the registries -- so
        the loop visits these and not every stream it holds."""
        self.streams.take_ready(slots)
        self.sockets.take_ready(slots)
        return True

    def sse_drain_slot(mut self, slot: Int) -> List[UInt8]:
        if self.sockets.is_slot_streaming(slot):
            var ws_out = self.sockets.drain(slot)
            if (
                slot < len(self.asgi_done)
                and self.asgi_done[slot]
                and not self.sockets.has_pending(slot)
            ):
                # The app closed the WebSocket and these bytes end with
                # its close frame: unsubscribing lets the loop close the
                # connection once they land.
                self.sockets.unsubscribe(slot)
                self.asgi_done[slot] = False
            return ws_out^
        var out = self.streams.drain(slot)
        if (
            slot < len(self.asgi_done)
            and self.asgi_done[slot]
            and not self.streams.has_pending(slot)
        ):
            # The end frame arrived and these are the stream's last bytes:
            # unsubscribing here flips `sse_is_streaming`, and the loop
            # closes the connection once they land — how a
            # content-length-free streamed body ends.
            self.streams.unsubscribe(slot)
            self.asgi_done[slot] = False
        return out^

    def sse_is_streaming(self, slot: Int) -> Bool:
        return self.streams.is_slot_streaming(
            slot
        ) or self.sockets.is_slot_streaming(slot)

    def sse_slot_disconnected(mut self, slot: Int):
        # Read before the unsubscribes erase it: was this an ASGI stream
        # the executor still has a task for? `exec_lane` answers it for a
        # connection whose subscription is already gone -- a socket the
        # application closed itself, or one `_end_socket` ended -- whose
        # task is still waiting to be told.
        var exec_lane = (
            self.exec_lane[slot] if slot < len(self.exec_lane) else NOT_EXECUTOR_OWNED
        )
        var was_asgi = self.asgi_notify_fd >= 0 and (
            self.streams.is_slot_streaming(slot)
            or self.sockets.is_slot_streaming(slot)
            or (slot < len(self.asgi_done) and self.asgi_done[slot])
            or exec_lane != NOT_EXECUTOR_OWNED
        )
        # The slot's reserved channel name carries its producer's address
        # — an executor's lane, or a pool thread's own ack fd; read it
        # before the unsubscribes erase it.
        var slot_url = self.streams.filter_url(slot)
        if slot_url.byte_length() == 0:
            slot_url = self.sockets.filter_url(slot)
        var pool_ack_fd = pool_stream_ack_fd(slot_url) if (
            self.streams.is_slot_streaming(slot)
        ) else -1
        # And the code this socket closed with, if the loop reported one;
        # the slot's next socket starts from none.
        var close_code = 0
        if slot < len(self.ws_closed_with):
            close_code = self.ws_closed_with[slot]
            self.ws_closed_with[slot] = 0
            self.ws_refused[slot] = False
        self.streams.unsubscribe(slot)
        self.sockets.unsubscribe(slot)
        if slot < len(self.hold_lane):
            self.hold_lane[slot] = NOT_POOL_HELD
        if slot < len(self.hold_app):
            self.hold_app[slot] = NOT_INLINE_HELD
        if slot < len(self.asgi_done):
            self.asgi_done[slot] = False
        if slot < len(self.exec_lane):
            self.exec_lane[slot] = NOT_EXECUTOR_OWNED
        if slot < len(self.stream_gen):
            self.stream_gen[slot] = STREAM_GEN_NONE
        if slot < len(self.stream_lost):
            self.stream_lost[slot] = False
        if slot < len(self.ws_in_sent):
            self.ws_in_sent[slot] = 0
            self.ws_in_acked[slot] = 0
            if len(self.ws_parked[slot]) > 0:
                # The connection is gone; what it still owed goes with it.
                self.ws_parked[slot].clear()
                self.ws_parked_count -= 1
        if pool_ack_fd >= 0:
            # A pool thread's stream: its disconnect is an ack of -1 on the
            # thread's own pair — the fd it is already waiting on — never
            # the executor's tag, which on a POOL submit lane would be a
            # nine-byte datagram `next_job` cannot decode.
            _send_pool_disconnect(pool_ack_fd, slot)
        elif was_asgi:
            if self.direct_state_addr != 0:
                # Inverted: the executor is this thread; tell it directly
                # so the disconnect lands before the slot's next job, which
                # would otherwise overtake a tag on the channel (see
                # `PyBridge.notify_disconnect`).
                try:
                    self.apps[0]._bridge.notify_disconnect(slot, close_code)
                except e:
                    print("inverted executor: disconnect notify raised: " + String(e), file=stderr)
            elif slot_url.byte_length() > 0:
                _send_disconnect_tag(self._notify_fd_for(slot_url), slot, close_code)
            else:
                # The subscription (and with it the channel name) is gone;
                # the lane recorded at the begin frame still names the
                # executor that owns the connection.
                _send_disconnect_tag(
                    self._notify_fd_for_lane(exec_lane), slot, close_code
                )

    def ws_close_code(mut self, slot: Int, code: Int):
        """The close code the loop parsed for `slot`, kept until its
        disconnect goes to the executor (SPEC L28)."""
        if slot >= 0 and slot < len(self.ws_closed_with):
            self.ws_closed_with[slot] = code

    def sse_peer_frame(mut self, url: String, event_id: Int, frame: List[UInt8]):
        # The executor's ASGI stream frames first: their channel names open
        # with a control byte, and the early return skips both O(capacity)
        # scans below.
        #
        # These branches act on a SLOT NUMBER the frame chose, so reaching
        # them is equivalent to addressing another connection: `s` queues
        # bytes into its stream, `e` ends it, `h` re-points it. Separation
        # from application channels is therefore enforced at every publish
        # boundary -- `publish_to_channels` (broadcast.mojo), the shim's
        # `_M0Broadcast.publish`, and `m0pub.publish_frame` all refuse a
        # leading 0x01 -- because internal senders bypass those helpers and
        # write `encode_bus_frame` datagrams directly.
        #
        # It was previously argued here that the collision was structurally
        # impossible, on the grounds that an HTTP header value cannot carry
        # a control byte. That covers the `M0-Channel` header only. A
        # channel passed to `publish()` is an ordinary string, and `%01` in
        # a form body decodes to a real 0x01 -- which is how an
        # unauthenticated POST reached another connection's SSE stream.
        # See test_broadcast.mojo::test_publish_rejects_reserved_channel.
        var ub = url.as_bytes()
        if len(ub) >= 3 and ub[0] == ASGI_URL_CONTROL:
            var slot = _parse_stream_slot(ub)
            if slot < 0:
                return
            if ub[1] == UInt8(ord("b")) or ub[1] == UInt8(ord("P")):
                # Begin — an executor's (`b`) or a pool thread's (`P`, whose
                # name also carries the thread's ack fd): sent before the
                # stream's head completion, so this subscription exists
                # before the loop ever drains the slot as a stream. The
                # frame's id is the stream's generation; every chunk and
                # the end must carry the same one.
                self.streams.subscribe(slot, url, NO_EVENT_ID)
                if slot < len(self.asgi_done):
                    self.asgi_done[slot] = False
                if ub[1] == UInt8(ord("b")) and slot < len(self.exec_lane):
                    # An executor's stream (a pool thread's `P` is told
                    # through its own ack pair instead).
                    self.exec_lane[slot] = _parse_stream_lane(ub)
                self._clear_lost(slot)
                self._set_stream_gen(slot, event_id)
            elif ub[1] == UInt8(ord("s")):
                # A response chunk — for a SUBSCRIBED slot only, and only
                # for the stream that subscribed it. Never subscribe here:
                # a chunk that outlived its connection must be dropped,
                # not injected into whatever the recycled slot serves now.
                # One writer's frames are FIFO behind its own begin; the
                # generation is what tells two writers' apart.
                if self.streams.is_slot_streaming(slot) and self._gen_matches(slot, event_id):
                    if not self.streams.queue_frame(slot, NO_EVENT_ID, frame):
                        # Only backpressure can refuse here (the slot is
                        # streaming and the id is NO_EVENT_ID), and the
                        # producer's credit window is sized to make that
                        # unreachable: a stream may have at most one
                        # window of un-acked bytes outstanding, bytes are
                        # acked only once they have left this outbox, and
                        # the window equals `MAX_PENDING_BYTES`. Reaching
                        # this is therefore a broken invariant, not a busy
                        # server — and the cost of being wrong about it
                        # silently is a stream that stalls for ever, since
                        # the dropped bytes are never drained and so never
                        # credited back.
                        if self._claim_lost(slot, String("response chunk")):
                            self._abort_stream(slot, event_id)
            elif ub[1] == UInt8(ord("e")):
                # End of stream: hand out anything still pending, then
                # stop being a stream (which is what lets the loop close).
                if not self._gen_matches(slot, event_id):
                    return
                if self.streams.has_pending(slot):
                    self._end_once_drained(slot)
                else:
                    self.streams.unsubscribe(slot)
            elif ub[1] == UInt8(ord("h")):
                # A hold taken on a pool thread: subscribe the slot HERE,
                # in the registries the loop actually drains. The frame's
                # id field carries the request's `Last-Event-ID` and its
                # payload the channel; the pool thread has already
                # rewritten the response into the stream's head. The
                # catch-up is queued here too, behind the head the loop
                # has yet to finish and ahead of any live frame.
                var chan = String(StringSpan(unsafe_from_utf8=Span(frame)))
                self.streams.subscribe(slot, chan, event_id)
                self._clear_lost(slot)
                self._set_stream_gen(slot, STREAM_GEN_HELD)
                self._resume(slot, chan, event_id)
            elif ub[1] == UInt8(ord("H")):
                # A socket hold taken on a pool thread. Subscribe it here,
                # where the registries are drained, and remember the lane:
                # an inbound frame has exactly one mount it may be delivered
                # to, and this is the record of which. The id field is the
                # request's `Last-Event-ID`, clamped as the inline branch's.
                var chan = String(StringSpan(unsafe_from_utf8=Span(frame)))
                self.sockets.subscribe(slot, chan, self._socket_last_id(event_id))
                if slot < len(self.hold_lane):
                    self.hold_lane[slot] = _parse_stream_lane(ub)
                self._clear_lost(slot)
                self._set_stream_gen(slot, STREAM_GEN_HELD)
            elif ub[1] == UInt8(ord("B")):
                # A WebSocket's begin: sent before its held 101 completes,
                # same FIFO anchor as a stream's begin — but into the
                # sockets registry.
                self.sockets.subscribe(slot, url, NO_EVENT_ID)
                if slot < len(self.asgi_done):
                    self.asgi_done[slot] = False
                if slot < len(self.exec_lane):
                    self.exec_lane[slot] = _parse_stream_lane(ub)
                self._clear_lost(slot)
                self._set_stream_gen(slot, event_id)
                if slot < len(self.ws_in_sent):
                    # A NEW socket on this slot: its inbound window opens
                    # whole, and whatever the last tenant left parked was
                    # that connection's, not this one's.
                    self.ws_in_sent[slot] = 0
                    self.ws_in_acked[slot] = 0
                    if len(self.ws_parked[slot]) > 0:
                        self.ws_parked[slot].clear()
                        self.ws_parked_count -= 1
            elif ub[1] == UInt8(ord("w")):
                # An outbound WS frame, already RFC 6455-encoded by the
                # executor. Subscribed slots only, same recycled-slot
                # safety rule as 's', same generation check.
                if self.sockets.is_slot_streaming(slot) and self._gen_matches(slot, event_id):
                    if not self.sockets.queue_frame(slot, NO_EVENT_ID, frame):
                        # Reachable, unlike the `s` case above: an ASGI
                        # application's `websocket.send` is not credit-gated
                        # at all, so a producer faster than the socket
                        # drains fills this outbox. A dropped frame is a
                        # message the peer cannot know it missed, which is
                        # worse than a closed socket — so close it.
                        if self._claim_lost(slot, String("websocket frame")):
                            self._end_socket(slot)
            elif ub[1] == UInt8(ord("x")):
                # WebSocket end, carrying the Close frame that ends it
                # (`ws_close_frame`): queued and marked done in one step,
                # so the drain that hands the Close out is the drain that
                # sees the socket end, and the loop is `closing` before it
                # can read the peer's reply. Subscribed slots only, as `w`.
                if not self._gen_matches(slot, event_id):
                    return
                if len(frame) > 0 and self.sockets.is_slot_streaming(slot):
                    if not self.sockets.queue_frame(slot, NO_EVENT_ID, frame):
                        # A full outbox refuses the Close as it would any
                        # frame (`w`, above): the connection ends without
                        # one, after what is already queued.
                        if self._claim_lost(slot, String("websocket close frame")):
                            self._end_socket(slot)
                if self.sockets.has_pending(slot):
                    self._end_once_drained(slot)
                else:
                    self.sockets.unsubscribe(slot)
            elif ub[1] == UInt8(ord("r")):
                # Inbound consumption ack: the shim's CUMULATIVE count of
                # datagram bytes the application's `receive()` has taken
                # off its queue — cumulative so a frame this channel had
                # to drop heals at the next one, where a delta would be
                # credit lost for ever. Gen-checked like every sibling
                # (an ack names a slot, and the slot may already belong
                # to a successor), then clamped to what was charged, then
                # monotonic — the same discipline as the loop's own drain
                # acks, for the same recycled-slot reasons.
                if not self._gen_matches(slot, event_id):
                    return
                if slot < len(self.ws_in_acked) and len(frame) >= 8:
                    var consumed = read_i64_le(Span(frame), 0)
                    if consumed > self.ws_in_sent[slot]:
                        consumed = self.ws_in_sent[slot]
                    if consumed > self.ws_in_acked[slot]:
                        self.ws_in_acked[slot] = consumed
                    self._ws_drain_parked(slot)
            return
        # Every published GRIP frame arrives here — from peer workers or
        # threads AND from this one's own application, because `m0pub`
        # writes every channel, ours included. `url` is the channel name.
        #
        # Executor mode first: an ASGI application's subscribers are
        # asyncio queues on the executor's loop (`state["m0"]`), not
        # registry slots, so the frame is forwarded to every executor as
        # a tagged submit datagram and the shim fans it out from there.
        # The registries still get it below — under --mount a WSGI GRIP
        # app cannot share the process with --realtime, so the notify is
        # a no-op there, but keeping it unconditional keeps one shape.
        if self.asgi_notify_fd >= 0:
            if len(self.lane_notify_fds) > 0:
                for lane in range(len(self.lane_notify_fds)):
                    if self.lane_notify_fds[lane] >= 0:
                        _send_bus_frame_tag(
                            self.lane_notify_fds[lane], event_id, url, frame
                        )
            else:
                _send_bus_frame_tag(self.asgi_notify_fd, event_id, url, frame)
        # Journaled before it is queued, whether or not anyone is subscribed
        # now: the client it is for is the one that is away.
        self.replay.record(url, event_id, frame)
        _ = self.streams.notify_frame(url, event_id, frame)
        if self.sockets.has_subscribers(url):
            # The bus carries SSE frames; a socket needs an RFC 6455 frame.
            # Translating at delivery rather than publishing twice keeps ONE
            # frame per publish on the wire and gives both transports the
            # same payload — `sse_data_payload` returns exactly what an
            # `EventSource` would hand to `onmessage`.
            var data = sse_data_payload(Span(frame))
            _ = self.sockets.notify_frame(
                url, event_id, encode_ws_frame(WS_OP_TEXT, Span(data))
            )

    def _resume(mut self, slot: Int, url: String, last_id: Int):
        """Catch a stream that reconnected with `Last-Event-ID` up, or say
        that it cannot be.

        Nothing for a first visit (`last_id` 0): a new consumer starts from
        the live feed, which is SSE's own rule. A resuming one is served
        every journaled frame of its channel after `last_id`, in order,
        ahead of anything live — or, when the journal cannot supply them
        all (SPEC I33: the id is below the journal's floor, or the frames
        would not fit the outbox), none of them and one unnumbered
        `event: m0-gap` frame whose data names the id it presented and the
        newest id allocated, so the client can fetch what it missed
        instead of trusting a stream with a hole in it. An id AHEAD of the
        counter — a previous incarnation's, which numbered from 1 again —
        is a gap too, and the subscription is clamped to the head, since
        taken literally it would suppress every frame until the counter
        passed it.
        """
        if last_id <= 0:
            return
        var head = self._event_head()
        var gap = False
        if last_id > head:
            self.streams.subscribe(slot, url, head)
            gap = True
        elif not self.replay.catch_up(self.streams, slot, url, last_id):
            gap = True
        if gap:
            _ = self.streams.queue_frame(
                slot, NO_EVENT_ID,
                format_sse_event_bytes(
                    NO_EVENT_ID, String("m0-gap"),
                    String('{"last_event_id":', last_id, ',"head":', head, "}"),
                ),
            )

    def _event_head(self) -> Int:
        """The newest event id allocated anywhere: the shared counter's
        value, or the newest this loop has seen where there is no page."""
        if self.shared_id != 0:
            return shared_load(self.shared_id)
        return self.replay.head

    def _socket_last_id(self, last_id: Int) -> Int:
        """The id a WebSocket hold subscribes at: the `Last-Event-ID` it
        presented, clamped to `_event_head()` as `_resume` clamps a
        stream's. An id ahead of the counter (a previous incarnation's,
        which numbered from 1 again) taken literally suppresses every frame
        until the counter passes it: a silent socket and a clean log.
        Nothing is replayed and no gap frame is sent, since a browser
        cannot put `Last-Event-ID` on an upgrade and a socket is not
        caught up (docs/notes/a-hold-that-replays.md, "Not built")."""
        var head = self._event_head()
        if last_id > head:
            return head
        return last_id

    def _clear_lost(mut self, slot: Int):
        """A slot subscribing is a NEW stream; whatever the last one lost is
        no longer this one's business."""
        if slot >= 0 and slot < len(self.stream_lost):
            self.stream_lost[slot] = False

    def _set_stream_gen(mut self, slot: Int, gen: Int):
        if slot >= 0 and slot < len(self.stream_gen):
            self.stream_gen[slot] = gen

    def _gen_matches(self, slot: Int, gen: Int) -> Bool:
        """Whether a chunk/end frame belongs to the stream the slot is
        subscribed to. A slot outside the table (no registries) matches
        nothing, which is the same answer its registry gives."""
        return slot >= 0 and slot < len(self.stream_gen) and self.stream_gen[slot] == gen

    def tick(mut self, now_ms: Int):
        pass

    def serve_ws_message(
        mut self, slot: Int, opcode: Int, channel: String,
        payload: Span[Byte, _],
    ):
        """A pool thread's half of `ws_message`: serve it here, drop the reply.

        The loop routed this to the mount whose view gated the upgrade, so
        `apps[0]` is that mount — a pool thread builds only its own
        (`only_mount`). The path carries the mount prefix, because the bridge
        trims exactly that many bytes to make PATH_INFO.

        Non-raising by contract, and the try is what keeps it so: a raising
        view must not take the socket, or this thread, down with it.
        """
        try:
            var req = ws_message_request(
                self.mount_prefixes[0] + WS_MESSAGE_PATH,
                channel, slot, opcode, payload,
            )
            self._serve_synthetic(req, 0)
        except e:
            print("ws_message: " + WS_MESSAGE_PATH + " raised: ", e, file=stderr)

    def ws_message_take(mut self, slot: Int, opcode: Int, payload: List[UInt8]) -> Bool:
        # Three ways a socket on this loop can be held, and the message goes
        # wherever its own hold went (`_ws_forward`). What is new is the
        # answer when the hold's channel says no: PARK and return False —
        # the loop stops reading the socket, TCP's zero window stops the
        # client, and the message is delivered when the channel drains —
        # instead of dropping it with a log line the client can never see
        # (2 881 of 3 000 lost at 4 KB, found by an Autobahn run's
        # fragmentation cases). FIFO is the reason a non-empty parked queue
        # parks unconditionally: a message that jumped its parked
        # predecessors would reorder the application's receive stream.
        if slot < len(self.ws_parked) and len(self.ws_parked[slot]) > 0:
            self._ws_park(slot, opcode, payload)
            return False
        if self._ws_forward(slot, opcode, payload):
            return True
        if slot < len(self.ws_parked):
            self._ws_park(slot, opcode, payload)
            return False
        # No parking table (a plain server has capacity 0, and nothing
        # routes through a channel there) — the legacy drop, kept only for
        # a slot the tables cannot cover.
        print(
            "ws_message: no channel would take an inbound message for slot "
            + String(slot) + "; it is lost",
            file=stderr,
        )
        return True

    def _ws_forward(mut self, slot: Int, opcode: Int, payload: List[UInt8]) -> Bool:
        """One delivery attempt, shared by the live path and the parked
        drain so the two cannot route differently. True = delivered (or
        served inline, or refused for good); False = the channel or the
        window refused, for now."""
        # A message larger than the channel's datagram can never be
        # delivered, however long it waits: parked, it was retried for ever
        # -- no reply, no close, no log (a 70 KB chat message went silent).
        # Refused with 1009 instead (SPEC I26), once per socket, and nothing
        # the socket sends after it is processed (RFC 6455 §7.1.7).
        if slot < len(self.ws_refused) and self.ws_refused[slot]:
            return True
        var limit = self._ws_datagram_room(slot)
        if limit >= 0 and len(payload) > limit:
            self._ws_refuse_too_big(slot, len(payload), limit)
            return True
        # The POOL first: on a mixed mounted server `asgi_notify_fd` is set
        # for the ASGI mount, and asking that question first would hand
        # every socket's message to an executor that never accepted the
        # connection. No credit here — pool threads send no consumption
        # acks — so the channel's own refusal is the whole gate, and the
        # parked drain retries on every pass with something parked.
        if slot < len(self.hold_lane) and self.hold_lane[slot] != NOT_POOL_HELD:
            var held_lane = self.hold_lane[slot]
            var at = held_lane if held_lane > 0 else 0
            if (
                at < len(self.ws_pool_fds)
                and self.ws_pool_fds[at] >= 0
                and self.abort_pool_addr != 0
            ):
                # The pool's own encoder, and it wakes the thread that parked
                # last: one parked on its own wake channel is not watching
                # the lane socket the message rides.
                ref pool = Pointer[OffloadPool, MutUntrackedOrigin](
                    unsafe_from_address=self.abort_pool_addr
                )[]
                return pool.send_ws_message(
                    at, slot, opcode, self.sockets.filter_url(slot),
                    Span(payload),
                )
            return True
        # Executor mode: the message belongs to the app's own
        # `websocket.receive` loop — forward it to the executor thread as
        # a tagged datagram and never enter Python on the loop thread.
        # Credit-gated on `WS_IN_WINDOW`, charged in datagram bytes and
        # refilled by the shim's cumulative 'r' acks as `receive()`
        # actually consumes: without the gate, the bound on unconsumed
        # inbound bytes was the kernel's channel buffer, and past it the
        # message was lost.
        if self.asgi_notify_fd >= 0 and self.sockets.is_slot_streaming(slot):
            var cost = _ws_in_cost(len(payload))
            if (
                slot < len(self.ws_in_sent)
                and self.ws_in_sent[slot] - self.ws_in_acked[slot] + cost
                > WS_IN_WINDOW
            ):
                return False
            if not _send_ws_message_tag(
                self._notify_fd_for(self.sockets.filter_url(slot)),
                slot, opcode, payload,
            ):
                return False
            if slot < len(self.ws_in_sent):
                self.ws_in_sent[slot] += cost
            return True
        # GRIP mode: an inbound message, handed to a plain synchronous view
        # as a POST. This runs ON the event loop thread, so it costs
        # exactly what any other view costs — the hold pattern removes the
        # *connection* cost from Python, not the *request* cost. Nothing
        # here can refuse, so this path always reports delivered.
        var channel = self.sockets.filter_url(slot)
        if channel.byte_length() == 0:
            return True  # not a held socket of ours; nothing names its channel
        # The application that approved the upgrade, and nothing else: this
        # handler holds every WSGI mount, and `apps[0]` is merely the first.
        # Every inline hold records its owner as it subscribes, so the
        # fallback is only the unmounted server's one application.
        var app = 0
        if (
            slot < len(self.hold_app)
            and self.hold_app[slot] >= 0
            and self.hold_app[slot] < len(self.apps)
        ):
            app = self.hold_app[slot]
        # The response is discarded: what the view does — publishing, writing
        # to a database — is the point, and a hold instruction here would
        # subscribe nothing (the synthetic request carries no slot).
        #
        # `ws_message` is the one hook the trait declares non-raising, so the
        # try is mandatory, not defensive: a raising view must not take the
        # socket, or the loop, down with it.
        try:
            # The owner's prefix, as the pool path uses its own mount's: the
            # bridge trims exactly that many bytes to make PATH_INFO.
            var req = ws_message_request(
                self.mount_prefixes[app] + WS_MESSAGE_PATH,
                channel, slot, opcode, Span(payload),
            )
            self._serve_synthetic(req, app)
        except e:
            print("ws_message: " + WS_MESSAGE_PATH + " raised: ", e, file=stderr)
        return True

    def _ws_datagram_room(self, slot: Int) -> Int:
        """The largest inbound payload `slot`'s channel can carry in one
        datagram (`WS_DATAGRAM_MAX` less its header), or -1 where no
        datagram is involved (a GRIP socket served inline)."""
        if slot < len(self.hold_lane) and self.hold_lane[slot] != NOT_POOL_HELD:
            # What `OffloadPool.send_ws_message` refuses above: the same
            # function, so this check and that encoder cannot disagree.
            return ws_message_room(self.sockets.filter_url(slot))
        if self.asgi_notify_fd >= 0 and self.sockets.is_slot_streaming(slot):
            return WS_DATAGRAM_MAX - WS_TAG_HEADER
        return -1

    def _ws_refuse_too_big(mut self, slot: Int, size: Int, limit: Int):
        """End `slot` with a Close carrying 1009, the message dropped: the
        Close is queued and the socket marked done in one step, the `x`
        frame's shape, so the loop is `closing` before the peer's reply can
        arrive; an outbox too full for the Close ends it without one. The
        application hears 1009 in its disconnect (SPEC L28).

        A socket a pool thread holds is not a channel stream, so the loop
        does not end it when its subscription does: it is named in
        `take_ws_closes`, and the loop lingers for the peer's reply as it
        does after its own Close. An application's own close already queued
        (`asgi_done`) gets no second Close behind it."""
        if slot < len(self.ws_refused):
            self.ws_refused[slot] = True
            self.ws_closed_with[slot] = WS_CLOSE_TOO_BIG
        var held = slot < len(self.hold_lane) and self.hold_lane[slot] != NOT_POOL_HELD
        if slot < len(self.asgi_done) and self.asgi_done[slot]:
            return
        var queued = self.sockets.queue_frame(
            slot, NO_EVENT_ID, close_frame(WS_CLOSE_TOO_BIG)
        )
        print(
            "ws_message: an inbound message of " + String(size)
            + " bytes exceeds the channel's " + String(limit)
            + "-byte limit; "
            + (String("closing slot ") + String(slot) + " with 1009" if queued
               else String("ending slot ") + String(slot)
               + " without a Close, its outbox being full"),
            file=stderr,
        )
        if not queued:
            self._end_socket(slot)
        else:
            self._end_once_drained(slot)
        if held:
            self.ws_closes.append(slot)

    def take_ws_closes(mut self) -> List[Int]:
        """The held sockets `_ws_refuse_too_big` closed this pass."""
        var out = self.ws_closes^
        self.ws_closes = List[Int]()
        return out^

    def _ws_park(mut self, slot: Int, opcode: Int, payload: List[UInt8]):
        """Append one `[opcode u8][len u32 LE][payload]` record. Parked is
        owed, never dropped; the count is `take_ws_resumes`'s guard."""
        if len(self.ws_parked[slot]) == 0:
            self.ws_parked_count += 1
        self.ws_parked[slot].append(UInt8(opcode))
        var n = UInt32(len(payload))
        for shift in range(0, 32, 8):
            self.ws_parked[slot].append(UInt8((n >> UInt32(shift)) & 0xFF))
        for b in payload:
            self.ws_parked[slot].append(b)

    def _ws_drain_parked(mut self, slot: Int):
        """Replay parked records through `_ws_forward`, in order, stopping
        at the first refusal. A fully drained slot is named for the loop
        to re-arm its read."""
        if slot >= len(self.ws_parked) or len(self.ws_parked[slot]) == 0:
            return
        var at = 0
        while at + 5 <= len(self.ws_parked[slot]):
            var opcode = Int(self.ws_parked[slot][at])
            var n = 0
            for shift in range(4):
                n |= Int(self.ws_parked[slot][at + 1 + shift]) << (shift * 8)
            if at + 5 + n > len(self.ws_parked[slot]):
                break  # malformed tail; drop below rather than loop forever
            var payload = List[UInt8](capacity=n)
            for i in range(n):
                payload.append(self.ws_parked[slot][at + 5 + i])
            if not self._ws_forward(slot, opcode, payload):
                break
            at += 5 + n
        if at >= len(self.ws_parked[slot]):
            self.ws_parked[slot].clear()
            self.ws_parked_count -= 1
            self.ws_resume.append(slot)
        elif at > 0:
            # Shift the undelivered tail down — cheaper than it looks,
            # because this path only runs while a slot is suspended.
            var rest = List[UInt8](capacity=len(self.ws_parked[slot]) - at)
            for i in range(at, len(self.ws_parked[slot])):
                rest.append(self.ws_parked[slot][i])
            self.ws_parked[slot] = rest^

    def take_ws_resumes(mut self) -> List[Int]:
        # The per-pass retry: acks drive the executor path's drain (the
        # 'r' branch), but a pool-held slot has no ack, and an executor
        # drain stopped by a TRANSIENT channel refusal would otherwise
        # wait for an ack that need not come. One scan per pass, guarded
        # by the count so an idle or ordinary pass pays one integer test.
        if self.ws_parked_count > 0:
            for s in range(len(self.ws_parked)):
                if len(self.ws_parked[s]) > 0:
                    self._ws_drain_parked(s)
        if len(self.ws_resume) == 0:
            return List[Int]()
        var out = self.ws_resume.copy()
        self.ws_resume.clear()
        return out^


def _not_found_response() -> HTTPResponse:
    """A plain 404, for a path the server answers itself rather than routes.

    Used for a wire request to `WS_MESSAGE_PATH` under `--realtime`: that
    path exists for the server to synthesise into, and a client asking for
    it directly is told only that there is nothing there.
    """
    return HTTPResponse(
        body_bytes=String('{"error":"not found"}').as_bytes(),
        headers=Headers(Header(HeaderKey.CONTENT_TYPE, "application/json")),
        status_code=404,
        status_text="Not Found",
    )


def _unmounted() -> HTTPResponse:
    """No mount claims this path — answered in Mojo, never entering Python.

    A 404 rather than a 502: the server is fine and the path is simply not
    served here, which is what a reverse proxy in front of two apps would
    also say.
    """
    return HTTPResponse(
        body_bytes=String('{"error":"no application mounted at this path"}')
        .as_bytes(),
        headers=Headers(Header(HeaderKey.CONTENT_TYPE, "application/json")),
        status_code=404,
        status_text="Not Found",
    )


def _hold_unavailable() -> HTTPResponse:
    return HTTPResponse(
        body_bytes=String(
            '{"error":"the stream could not be registered with the event loop; retry"}'
        ).as_bytes(),
        headers=Headers(Header(HeaderKey.CONTENT_TYPE, "application/json")),
        status_code=503,
        status_text="Service Unavailable",
    )


def _conflict() -> HTTPResponse:
    return HTTPResponse(
        body_bytes=String(
            '{"error":"a held connection requires the non-blocking event loop"}'
        ).as_bytes(),
        headers=Headers(Header(HeaderKey.CONTENT_TYPE, "application/json")),
        status_code=409,
        status_text="Conflict",
    )


def _cross_origin_refused() -> HTTPResponse:
    return HTTPResponse(
        body_bytes=String("cross-origin WebSocket refused\n").as_bytes(),
        headers=Headers(Header(HeaderKey.CONTENT_TYPE, "text/plain")),
        status_code=403,
        status_text="Forbidden",
    )


def _upgrade_required() -> HTTPResponse:
    return HTTPResponse(
        body_bytes=String(
            "This endpoint holds WebSocket connections — connect with a"
            " WebSocket client\n"
        ).as_bytes(),
        headers=Headers(Header(HeaderKey.CONTENT_TYPE, "text/plain")),
        status_code=426,
        status_text="Upgrade Required",
    )


# --- the executor's ASGI stream channel names --------------------------------
#
# Chunks and stream-ends travel from the executor thread to the loop as
# bus-shaped datagrams whose "url" is a slot-addressed channel name opening
# with a control byte (0x01). Kinds: 's' — a response chunk for the slot's
# outbox; 'e' — end of stream.
#
# What keeps an application channel out of this namespace is the check at
# each publish boundary (`channel_is_reserved` in broadcast.mojo, and its
# two Python twins), NOT the shape of an HTTP header. A GRIP channel does
# arrive in the `M0-Channel` response header, whose value the request
# parser would refuse control bytes in — but that is only one of the ways a
# channel is named. `m0pub.publish(channel, ...)` and the ASGI
# `state["m0"].publish(...)` take an arbitrary string, and in the reference
# app that string is a request field.

comptime WS_IN_WINDOW = 65536
"""The INBOUND window: unacked bytes the loop may have in flight toward one
executor-held socket's `receive()` queue.

Charged in DATAGRAM bytes (`_ws_in_cost`) and acked CUMULATIVELY by the
shim as the application's `receive()` actually consumes ('r' frames on the
chunk channel), so a lost ack heals at the next one. Mirrored by the clamp
in the shim's `_exec_on_ws_message`, `_WS_IN_WINDOW`, which
`render_shim.py --check` holds equal to this — a drift is a window that
never fills or never opens. Fits the 256 KB submit channel with 4x headroom
(`_OFFLOAD_SOCKET_BUF`), which is what makes a mid-window channel refusal
rare rather than routine.

The datagram bound itself is the fork's `WS_DATAGRAM_MAX`, shared with the
pool's encoder and the pool thread's buffer: a message over it ends its
socket with a Close carrying 1009, logged once (`_ws_forward`, SPEC I26),
where it used to be parked and retried for ever, a socket gone silent with
nothing in any log.
"""

comptime ASGI_URL_CONTROL = UInt8(1)


def asgi_stream_url(kind: String, slot: Int, lane: Int = -1) -> String:
    """`reserved_stream_url` under the name this package has always used:
    `\\x01<kind>/<slot>[/<lane>]`. The builder moved to the fork
    (`m0_server/broadcast.mojo`) when the hold frame's sender did, so a
    Mojo pool thread and this package spell one format from one function.
    """
    return reserved_stream_url(kind, slot, lane)


def ws_close_frame(slot: Int, lane: Int, gen: Int, code: Int) -> List[UInt8]:
    """An executor's close of a WebSocket, as ONE chunk-channel datagram: the
    socket's end marker (`x`) carrying the RFC 6455 Close frame to send.

    One, because the loop must not write this Close without also knowing the
    socket is ending. It was two, a `w` holding the Close and then an empty
    `x`, and the loop wrote the Close as the `w` arrived but marked the
    socket `closing` only at the `x`. An executor descheduled between the
    two sends let the peer's Close reply arrive first, and the loop, not
    knowing it had closed, echoed the reply: a second Close after the
    handshake (seen on macOS and Linux CI; a 2 ms sleep between the sends
    made it every close). Now the drain that hands the Close out is the
    drain that ends the socket, and `closing` is set in the same pass.
    """
    var body = List[UInt8]()
    body.append(UInt8((code >> 8) & 0xFF))
    body.append(UInt8(code & 0xFF))
    var close = encode_ws_frame(WS_OP_CLOSE, Span(body))
    return encode_bus_frame(asgi_stream_url(String("x"), slot, lane), gen, Span(close))


def pool_stream_url(slot: Int, lane: Int, ack_fd: Int) -> String:
    """A pool thread's begin-frame name: `\x01P/<slot>/<lane>/<ack_fd>`.

    Its own encoder rather than `asgi_stream_url`, which omits a negative
    lane: the unmounted pool's lane IS -1, and the ack fd has to sit at a
    fixed position for `pool_stream_ack_fd` to find it. The lane is written
    literally, `-1` included; nothing parses it out of a `P` name.
    """
    var b = List[UInt8]()
    b.append(ASGI_URL_CONTROL)
    b.append(UInt8(ord("P")))
    b.append(UInt8(ord("/")))
    for ch in String(slot).as_bytes():
        b.append(ch)
    b.append(UInt8(ord("/")))
    for ch in String(lane).as_bytes():
        b.append(ch)
    b.append(UInt8(ord("/")))
    for ch in String(ack_fd).as_bytes():
        b.append(ch)
    return String(StringSpan(unsafe_from_utf8=Span(b)))


def pool_stream_ack_fd(url: String) -> Int:
    """The ack fd a `P` name carries, or -1 for any other name."""
    var ub = url.as_bytes()
    if len(ub) < 3 or ub[0] != ASGI_URL_CONTROL or ub[1] != UInt8(ord("P")):
        return -1
    return _parse_url_number(ub, 2)


def _send_pool_disconnect(fd: Int, slot: Int):
    """`(slot, ACK_DISCONNECT)` on a pool thread's ack pair: the client is
    gone. The same shape as a credit ack (`encode_ack`), so the thread's
    one blocking read learns both. Bounded retry, never a park: this runs
    on the loop."""
    var msg = encode_ack(slot, ACK_DISCONNECT)
    _ = send_bounded(fd, Span(msg))


def _read_ack(fd: Int, flags: c_int, mut slot_out: Int, mut credit_out: Int) -> Int:
    """One ack (`decode_ack`) off an ack pair.

    Returns 1 with the fields filled, 0 for nothing there (non-blocking
    only), -1 for EOF or an error other than EINTR (retried inside)."""
    var buf = List[UInt8](capacity=ACK_BYTES)
    for _ in range(ACK_BYTES):
        buf.append(0)
    while True:
        var rc = external_call["recv", Int](
            c_int(fd), buf.unsafe_ptr(), UInt(ACK_BYTES), flags
        )
        if rc == ACK_BYTES:
            var ack = decode_ack(Span(buf))
            slot_out = ack[0]
            credit_out = ack[1]
            return 1
        if rc < 0:
            var err = get_errno()
            if err == err.EINTR:
                continue
            # EAGAIN on a non-blocking read, or a dead channel.
            return 0 if flags != c_int(0) else -1
        return -1


def _poll_acks(fd: Int, slot: Int, credit: Int) -> Int:
    """Consume every ack already waiting, without blocking: the new credit
    total, or -1 if one of them was the disconnect for `slot`."""
    var total = credit
    var got_slot = -1
    var amount = 0
    while True:
        var rc = _read_ack(fd, MSG_DONTWAIT, got_slot, amount)
        if rc <= 0:
            return total
        if got_slot != slot:
            continue
        if amount < 0:
            return -1
        total += amount


def _wait_ack(fd: Int, slot: Int) -> Int:
    """Block, DETACHED, until an ack for `slot` arrives on this thread's own
    pair: the credited byte count, or -1 for a disconnect (`-1` credit) or
    a dead channel. Acks naming another slot are stale — the previous
    stream's — and skipped."""
    ref cpy = Python().cpython()
    var got_slot = -1
    var credit = 0
    while True:
        var ts = cpy.PyEval_SaveThread()
        var rc = _read_ack(fd, c_int(0), got_slot, credit)
        cpy.PyEval_RestoreThread(ts)
        if rc < 0:
            return -1
        if got_slot != slot:
            continue
        return credit


def _place_stream_frame(
    pool: OffloadPool, frame: List[UInt8], ack_fd: Int, slot: Int
) -> Int:
    """Place one chunk datagram: 1 placed, 0 the client is gone, -1 gave up.

    A dropped chunk is a corrupt body, so a full channel is waited out —
    but DETACHED, the `_send_chunk_frame` discipline: the thread that has
    to drain the channel is the loop, which needs to attach for other
    work. While waiting, the ack pair is polled for a disconnect, so a dead
    client's stream does not sit against a full channel until shutdown.
    Bounded at ~5 s, matching the drain: past that the loop is not
    draining at all and nothing this thread does will help."""
    if pool.send_stream_chunk(Span(frame)):
        return 1
    ref cpy = Python().cpython()
    var ts = cpy.PyEval_SaveThread()
    var result = -1
    var got_slot = -1
    var credit = 0
    for _ in range(25000):
        sleep(0.0002)
        var rc = _read_ack(ack_fd, MSG_DONTWAIT, got_slot, credit)
        if rc == 1 and got_slot == slot and credit < 0:
            result = 0
            break
        if pool.send_stream_chunk(Span(frame)):
            result = 1
            break
    cpy.PyEval_RestoreThread(ts)
    return result


def _parse_url_number(url_bytes: Span[Byte, _], which: Int) -> Int:
    """The `which`-th `/`-separated number of a reserved channel name
    (0 = slot, 1 = lane); -1 if absent or malformed. Digits only —
    anything else is a frame to drop, not raise over (`sse_peer_frame`
    must not raise)."""
    var seen = -1
    var i = 0
    var n = len(url_bytes)
    while i < n:
        if url_bytes[i] == UInt8(ord("/")):
            seen += 1
            if seen == which:
                break
        i += 1
    if seen != which or i + 1 >= n:
        return -1
    var value = 0
    var j = i + 1
    while j < n and url_bytes[j] != UInt8(ord("/")):
        var c = Int(url_bytes[j])
        if c < ord("0") or c > ord("9"):
            return -1
        value = value * 10 + (c - ord("0"))
        j += 1
    return value


def _parse_stream_slot(url_bytes: Span[Byte, _]) -> Int:
    """The slot number of a reserved channel name; -1 if malformed."""
    return _parse_url_number(url_bytes, 0)


def _parse_stream_lane(url_bytes: Span[Byte, _]) -> Int:
    """The lane of a reserved channel name; -1 when it carries none (the
    unmounted server's frames)."""
    return _parse_url_number(url_bytes, 1)


def _send_bus_frame_tag(fd: Int, event_id: Int, url: String, frame: List[UInt8]):
    """One `[tag=3 u8][event_id i64 LE][url_len u16 LE][url][frame]` datagram.

    A BroadcastBus frame, re-framed for the submit channel so an ASGI
    executor's loop receives what a registry slot would have: the shim's
    `_m0_dispatch` fans it out to `state["m0"]` subscribers. Best-effort,
    and given up on sooner than the tags that carry a connection's own
    state: 16 tries where they make `SEND_TRIES` (64), since a dropped
    broadcast matches the bus's own delivery posture, which drops on the
    first refusal.
    """
    var url_bytes = url.as_bytes()
    var msg = List[UInt8](capacity=11 + len(url_bytes) + len(frame))
    msg.append(UInt8(3))
    append_i64_le(msg, event_id)
    var ulen = UInt16(len(url_bytes))
    msg.append(UInt8(ulen & 0xFF))
    msg.append(UInt8((ulen >> UInt16(8)) & 0xFF))
    for b in url_bytes:
        msg.append(b)
    for i in range(len(frame)):
        msg.append(frame[i])
    _ = send_bounded(fd, Span(msg), tries=16)


def _ws_in_cost(payload_len: Int) -> Int:
    """What one inbound message charges against `WS_IN_WINDOW`: the DATAGRAM
    bytes (`WS_TAG_HEADER` plus payload), clamped to the window so a single
    maximal message can still travel. Mirrored by the shim's
    `_exec_on_ws_message`, which acks these exact bytes back — charge
    payload here and be acked datagrams there and the window drifts by the
    header on every message."""
    var cost = WS_TAG_HEADER + payload_len
    if cost > WS_IN_WINDOW:
        return WS_IN_WINDOW
    return cost


comptime WS_TAG_HEADER = 10
"""The header `_send_ws_message_tag` writes before an inbound message's
payload on an EXECUTOR lane: `[tag=2 u8][slot i64 LE][opcode u8]`. The
room left for the payload in one datagram is `WS_DATAGRAM_MAX` less this
(`_ws_datagram_room`), and what a message charges against `WS_IN_WINDOW`
is this plus its payload (`_ws_in_cost`). The shim reads the same header
as `_WS_TAG_HEADER`, which `render_shim.py --check` holds equal to this.
A pool lane's message carries its channel too, a different header
(`m0_server.offload.ws_message_room`)."""


def _send_ws_message_tag(
    fd: Int, slot: Int, opcode: Int, payload: List[UInt8]
) -> Bool:
    """One `[tag=2 u8][slot i64 LE][opcode u8][payload]` datagram.

    The payload rides IN the datagram, so it is bounded by the channel's
    frame size — and by `WS_DATAGRAM_MAX`, which is what the reader
    can actually take. Over that it is refused rather than truncated;
    `_ws_forward` never sends one this large, ending the socket with 1009
    instead (SPEC I26). Retried like the disconnect tag — a lost
    inbound message is an app-visible gap."""
    if WS_TAG_HEADER + len(payload) > WS_DATAGRAM_MAX:
        return False
    var msg = List[UInt8](capacity=WS_TAG_HEADER + len(payload))
    msg.append(2)
    append_i64_le(msg, slot)
    msg.append(UInt8(opcode))
    for b in payload:
        msg.append(b)
    return send_bounded(fd, Span(msg))


comptime PEER_FINISHED = 1
"""The disconnect tag's code for "the peer finished sending while its
request is in flight" (`WSGIHandler.peer_finished`, SPEC L42). Below every
WebSocket close code (RFC 6455 starts them at 1000); the shim's
`_PEER_FINISHED` is the same number."""


def _send_disconnect_tag(fd: Int, slot: Int, code: Int = 0):
    """One `[tag=1 u8][slot i64 LE]` datagram on the submit channel, with a
    `[code u16 LE]` after it when `code` is a WebSocket's close code.

    A raw libc `send` (`send_bounded`) rather than the socket module's
    wrapper: this is nine bytes on a connected SOCK_DGRAM pair, and
    `sse_slot_disconnected` must not raise. Retried briefly rather than
    dropped — a lost disconnect is a leaked task holding state until
    shutdown — but bounded, because this runs on the event loop thread and
    must never park."""
    var msg = List[UInt8](capacity=11)
    msg.append(1)
    append_i64_le(msg, slot)
    if code > 0:
        # A WebSocket's close code (SPEC L28), u16 LE: eleven bytes where the
        # bare tag is nine, which is how the shim tells them apart.
        msg.append(UInt8(code & 0xFF))
        msg.append(UInt8((code >> 8) & 0xFF))
    _ = send_bounded(fd, Span(msg))
