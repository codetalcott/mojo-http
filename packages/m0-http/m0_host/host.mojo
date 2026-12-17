"""The Mojo host: everything in a Mojo application's `main` that is not the application.

    def main() raises:
        serve[MyHandler, MyProducer](AppConfig())

Every Mojo app with more than one process, or a thread of its own, used to
write the same forty to a hundred lines of startup by hand, re-derived from
comments, and the reference apps got them wrong: a bus joined only above one
worker, a producer handed one worker's channel, no accept sharing at all. The
rules those lines obey are this repo's hardest-won (CLAUDE.md, "Runtime
constraints"), so `serve` owns them and an application cannot spell them
wrong. In this order:

0. **Read the command line** over the `AppConfig` it was handed
   (`m0_host.flags`; flag > env > default, m0serve's precedence). One that
   cannot be read is the usage and exit 2; `--doctor` prints what the
   steps below WOULD do as one JSON object (`host_report`) and leaves with
   the code step 1 would, having bound nothing. The report, `--help`, the
   listening line and the access log are stdout's; every other line the
   host prints, a refusal, a startup failure or a notice, is stderr's.
1. **Refuse what it does not serve** (`host_checks`): `M0_SPAWN_WORKERS`
   is m0serve's, and a variable the host silently ignored would be a
   configuration that reads as applied; `M0_WORKERS` and `M0_THREADS`
   together, the two being one choice; and more workers than
   `AppHandler.max_workers()` allows, or more loops than `max_threads()`
   (which defaults to it), for an application whose state lives in one
   handler. Exit 78, before anything is bound. A certificate and its key
   (`--tls-cert`, `--tls-key`) are loaded first, once, and the list is
   given what came of it: half a pair, an expired certificate or no
   OpenSSL is refused here like the rest, and a pair that loads is the one
   context every worker and every loop serves, so a session resumes on any
   of them (SPEC H5, H10). Nothing after this step opens a file or the
   library.
2. **Listen**, once, in the process that will fork.
3. **The shared pages**, before the fork. The host's own page is
   m0serve's, made by the same function (`m0_http.prefork.prefork_page`):
   slot 0 the SSE event id, slot 2 `SHARED_PAGE_MAGIC`, each worker's
   accept-share line after, file-backed where the host allows it and
   exported by descriptor. The application's page, if
   `AppHandler.page_slots` asks for one, is separate, so an app numbers its
   words from 0 and can never write over a sibling's load.
4. **The bus, unconditionally**, at one worker too: it is the
   thread-to-loop channel as well as the worker-to-worker one, and a
   producer publishing into a channel nothing drains fails silently.
5. **The accept-share channels** (SPEC E16), above one worker unless
   `M0_ACCEPT_SHARE=0` asks for the bare race.
6. **Fork** when `M0_WORKERS > 1`. The supervisor never returns.
7. **Bind** this worker's accept share to the page.
8. **Arm the signals**, after the fork: a pre-fork install points every
   worker at the supervisor's pipe, which nothing watches.
9. **Build the handler** with `H.make(ctx)`, after the fork, per worker.
    A `make` that raises is a REFUSAL, not a crash: the error is printed
    under `host:` and the worker exits 78, which the supervisor reads as a
    configuration it must not respawn (`EX_CONFIG`). It used to crash-loop
    five times and exit 1 under `M0_WORKERS=2`, and print the listening
    banner before the trace at one worker.
9a. **The pool lane**, under `M0_BLOCKING_THREADS=N` (since 2026-09-17,
    D31): N `MojoPool` threads behind this worker's loop, each building
    the application's handler AGAIN with `H.make` on its own thread
    (`PoolLane[H]` is the `PoolHandler` the pool asks for; `ctx.thread`
    says which thread, -1 being the loop's own instance), on one lane the
    host marks GIL-free -- there is no interpreter here -- so a job that
    has waited past the idle spin wakes a parked sibling. Every `func`
    then runs on a pool thread; `before_request` and the streaming hooks
    stay the loop's, so a route that must answer while the pool is busy,
    or that opens a stream, is `add_loop` or `on_loop=True` on its table
    (`m0_http.views`). A stream begun in `func` is refused 409 from a pool
    thread, per request and named in the log, exactly as on a Mojo mount.
    The host WAITS for every thread to report its handler built before it
    serves, and a `make` that raises on a pool thread is the same 78 the
    loop's gets -- never a server one thread short. So is a thread the
    system will not start (a process or thread limit): those that did
    start are stopped and joined first. No pool by default;
    `M0_BLOCKING_THREADS=0` is the same as unset.
10. **Start the producer** on the tick owner (worker 0) alone, handed EVERY
    worker's bus channel through a `Publisher` that always sends to all of
    them — the application never sees a descriptor, so it cannot publish to
    a subset — and the shared event-id word through `Publisher.next_id`,
    so a respawned producer continues the numbering its siblings' streams
    have seen rather than restarting at 1 below it. The producer is BUILT
    here, on the spawning thread, before the server listens, so a raising
    `Producer.make` is refused with 78 as the handler's is, by construction
    rather than by racing the banner; the thread takes it from there.
11. **Serve** with this worker's bus channel drained and its share bound.
12. **Stop and join the producer and the pool** within `JOIN_TIMEOUT_NS`,
    counted from the moment the DRAIN BEGAN, not from its end: the loop
    stamps the producer's stop word as its first act of the drain
    (`run_event_loop`'s `stop_addr`), so the producer ends while the drain
    runs and the join afterwards waits only for what is left of the one
    bound. The pool is pilled after the loop returns -- a pill read with a
    job still on the ring would strand it -- and joined within the same
    remainder, floored at `POOL_JOIN_FLOOR_NS` so idle threads are not
    miscounted as stragglers. A producer or thread still inside its work
    after that is abandoned by name and the process leaves with `_exit`,
    because `pthread_join` has no timeout and waiting longer only makes
    SIGTERM a no-op. Told to stop only after the drain, as until
    2026-09-17, a 4 s request in flight at SIGTERM beside a step past its
    bound took 8.5 s to leave -- the two 5 s budgets in sequence, most of
    `docker stop`'s default grace.
13. **`exit_worker()`** in a forked worker, never a return from `main`.

**Under `M0_THREADS=N` the same order runs with "fork" struck out**
(`_serve_threaded`, since 2026-09-18; DECISIONS D35, SPEC E27-E29;
docs/notes/loops-on-threads.md): N loops on N threads of this one process.
Steps 2 to 5 happen once, sized by the LOOP count -- the bus is one channel
per loop, and fan-out across loops rides it exactly as fan-out across
workers does; accept sharing runs unchanged, an `SCM_RIGHTS` hand-off to a
sibling thread being a `dup` the kernel does for us (measured on macOS
without it: 30 of 32 connections on one loop of four). Step 8 moves BEFORE
the threads exist, one process having one disposition, and the one signal
pipe is fanned out to a pipe per loop (`ShutdownFanout`), because a loop
never drains its shutdown pipe and N loops cannot share one. Steps 7, 9,
9a, 11 and the pool's half of 12 run per thread (`_loop_run`), behind a
barrier: no loop takes a connection until every loop has its handler, so a
raising `make` on any loop is a 78 before anything was served.
`HostContext.worker`/`workers` count loops, `threaded` says which kind, and
an application written for workers is served unchanged. The producer is one
thread beside the loops, built after every handler and before the barrier
opens. There is no supervisor: **a loop that dies takes the process**
(exit 1, named), and whatever restarts the process plays that part. And
step 13 has no counterpart -- nothing was forked, so `main` returns.

**Where it lives, and why.** In a package of its own, `m0_host`
(`packages/m0-http/m0_host/`), resolved from source the way the fork is
and sitting above both it and `m0_http`. It was written in the fork,
because on Mojo 1.0 an application's conformance to `AppHandler` and
`Producer` behind a `.mojoc` got no witness table; Mojo 1.1.0 fixed that
and the file left the fork on 2026-09-18 (DECISIONS D28, retired;
docs/notes/the-host-leaves-the-fork.md). It is NOT inside `m0_http`, and
cannot be: this file names `run_event_loop`, `event_loop.mojo` reaches
`m0_http.log`, and that resolves through `m0_http.mojoc` -- the file
`build-http` would be writing while it compiled this one (`invalid magic
bytes`, from a clean build and every one after; a function-local import
does not help, a precompile parses every body it reaches). A package
above both has no such cycle. `mojo_pool.mojo` names no loop and did move
into `m0_http`, so an edit THERE reaches an app only after `build-http`;
an edit here needs no rebuild.

**What the host decides for every producer** (DECISIONS D26, which it
retires):

- *Cadence*: `step` returns the nanoseconds from this step's scheduled start
  to the next one. Fixed-rate, never catching up: a step that overruns moves
  the schedule to now rather than running the missed steps back to back. A
  producer that pauses returns its poll interval and publishes nothing; one
  that changes pace returns a different number. Sleeps are sliced
  (`SLEEP_SLICE_NS`), so a long period never delays the stop.
- *Shutdown bound*: the drain's own 5 s (`JOIN_TIMEOUT_NS`); then the
  process leaves without the producer and says so.
- *Publish shape*: every worker's channel, `skip_worker = -1` (nothing has
  queued the frame locally), with each shortfall counted on the publisher
  and reported to the step as `False`, and every id from the ONE shared
  word (`Publisher.next_id`, `fetch_add` on `HostContext.id_addr`) that
  the handlers' own publishes number from. The id is handed out rather
  than stamped inside `publish`, because it sits inside the frame body
  and the framing is the application's (`format_sse_event` puts `id:`
  first, Datastar puts `event:` first), so the publisher cannot write it;
  what `publish` could check instead — an id at or below the word's
  current value — is true of every correctly numbered frame too, a
  handler having taken the next one meanwhile. A step that raises ends the
  producer, named in the log; the server keeps serving what it has.

**A table and its state need no handler of their own.** `ViewsApp[S]` is
the host's `ViewService`: a state type conforming to `ViewState` (`make`,
`urls`, optionally `max_workers` and `page_slots`) is served as
`serve[ViewsApp[MyState]](config)`, with `func` dispatching the table and
`before_request` answering its loop routes. An application that also owns
the SSE hooks writes its own `AppHandler` over `Views.dispatch`, as
`apps/blobs` does.

**What it does not do.** No `--spawn-workers`: refused rather than
half-served. Flags and `--doctor` arrived on 2026-09-19 (D29, retired); an
application's OWN settings stay in its own variables, and the doctor does
not render them. The pool lane (D31) and the
loops on threads (D35) are what v1 refused and are served now; a hold from a
pool thread (`set_hold_notify`) is not, and a Mojo application that wants a
held stream opens it on the loop. Nor is m0serve's hold: a view `ViewsApp`
serves that answers `M0-Hold` is answered 500 and named on stderr (SPEC
E45), on the loop and on a pool thread alike, where it once went to the
client as a short response nothing held. A handler of the application's
own answers what it returns.
"""

from m0_http.parallel_runtime import PARALLEL_RUNTIME_IMAGE, parallel_runtime_linked
from std.ffi import c_int
from std.memory import Pointer
from std.os import getenv
from std.sys import stderr
from std.sys.info import CompilationTarget
from std.memory.alloc import unsafe_alloc
from std.time import perf_counter_ns, sleep

from m0_server.accept_share import AcceptShare
from m0_server.address import NetworkType
from m0_server.address import join_host_port, parse_address
from m0_server.broadcast import BroadcastBus, publish_to_channels
from m0_server.c.fd import Fd
from m0_server.c.platform import PlatformBackend
from m0_server.c.process import (
    DESCRIPTOR_HEADROOM, DESCRIPTORS_PER_CONNECTION, connections_within,
    getpid, process_exit, raise_descriptor_limit,
)
from m0_server.connection import ListenConfig
from m0_server.event_loop import run_event_loop
from m0_server.hold import HOLD_HEADER
from m0_server.offload import OffloadPool
from m0_server.server_config import ServerConfig, reclaim_from_env
from m0_server.http import HTTPRequest, HTTPResponse, InternalError
from m0_server.service import HTTPService
from m0_server.tls_context import (
    TLS_LOAD_FIX, TLS_PAIR_FIX, TlsContext, TlsLoad, load_tls, tls_half,
    tls_resume_from_env,
)

# Downward, through `m0_http.mojoc`: this package sits above both the fork
# and `m0_http`, and neither imports it. See the module docstring.
from m0_http.config import AppConfig, threads_conflict
from m0_http.doctor import Report
from m0_http.limits import (
    MAX_CONNECTIONS, connections_servable, slots_full_notice, stream_cap_notice,
)
from m0_http.mojo_pool import JOIN_TIMEOUT_NS, MojoPool, PoolContext, PoolHandler
from m0_http.multiworker import (
    EX_CONFIG,
    SharedAtomics,
    WorkerSupervisor,
    exit_worker,
    shared_fetch_add,
)
from m0_http.prefork import (
    bind_accept_share,
    prefork_accept_share,
    prefork_bus,
    prefork_page,
    shared_id_addr,
    spawned_worker_index,
)
from m0_http.signal import install_shutdown_signals
from m0_http.live import LIVE_WAKE, Live, wants_live
from m0_http.views import Views
from m0_core.json_escape import escape_json_string

from .flags import DOCTOR_FORMAT, HostFlags, read_flags_or_exit
from m0_http.threads import (
    BLK_BUS_FD,
    BLK_INDEX,
    BLK_LISTEN_FD,
    BLK_SHUTDOWN_FD,
    BLK_STATUS,
    BLK_USER,
    STATUS_NEVER_RAN,
    STATUS_OK,
    STATUS_RAISED,
    ShutdownFanout,
    ThreadBlock,
    ThreadSet,
    dup_fd,
    read_one_byte_blocking,
)


comptime BLK_STOP = 10
"""Producer block slot: set to 1 to end the producer. `ThreadSet` names
slots 0-9; 10 upward are the spawner's."""

comptime BLK_PRODUCER = 11
"""Producer block slot: the address of the producer `start` built, which
the thread takes as its first act."""

comptime BLK_LOOP_READY = 12
"""Loop block slot (`M0_THREADS`): set to 1 by a loop thread once its
handler, and its pool's handlers, are built."""

comptime BLK_LOOP_GO = 13
"""Loop block slot: set to 1 by the spawning thread once EVERY loop is
ready. No loop takes a connection before it."""

comptime LOOP_JOIN_SLACK_NS = 1_000_000_000
"""What the spawning thread allows a loop past its own bounds (the drain's
`JOIN_TIMEOUT_NS`, then the pool join's floor) before it calls the loop a
straggler and leaves without it."""

comptime SLEEP_SLICE_NS = 50_000_000
"""The longest a producer sleeps before it looks at `BLK_STOP` again."""

comptime POOL_READY_TIMEOUT_NS = 600_000_000_000
"""How long the host waits for every pool thread's `make` before it refuses
the configuration as one it cannot build. Ten minutes: a `make` that loads
a model is the application's business and the loop's own `make` has no
bound at all, so this exists only so a wedged build ends in a named 78
rather than a server that never listens. A `make` that RAISES is refused
at once, whatever this says."""

comptime POOL_JOIN_FLOOR_NS = 500_000_000
"""The least the pool's join waits after the drain, whatever is left of the
bound. A thread that is idle takes its pill and ends in microseconds, but
under a loaded runner not always inside the zero a spent bound leaves, and
a thread counted a straggler while it is exiting is a lie in the log."""


struct HostContext(Copyable, Movable):
    """What `AppHandler.make` and `Producer.make` are handed."""

    var worker: Int
    """This worker's index, 0-based: a process under `M0_WORKERS`, a loop
    thread under `M0_THREADS`. Always 0 for a producer."""
    var workers: Int
    """How many workers serve: `M0_WORKERS`, or `M0_THREADS`."""
    var capacity: Int
    """The server's connection capacity. Slots index a stream registry
    directly, so a registry needs at least this many entries."""
    var page: Int
    """Address of the application's shared page (`AppHandler.page_slots`
    words, created before the fork), or 0 when it asked for none."""
    var id_addr: Int
    """Address of the shared SSE event-id word every worker numbers from."""
    var bus: BroadcastBus
    """Every worker's channel. The loop already drains this worker's; a
    handler that publishes to its peers (`DatastarStream.enable_bus`) takes
    it from here."""
    var config: AppConfig
    """The environment the host was started with."""
    var threaded: Bool
    """Whether the workers are loops on threads of ONE process
    (`M0_THREADS`) rather than forked processes (`M0_WORKERS`). `worker`
    and `workers` count loops either way, so a handler written for one is
    served by the other; what differs is that a threaded sibling shares
    this address space, and `getpid()` no longer tells two of them apart."""
    var thread: Int
    """Which instance this `make` builds: -1 for the loop's own handler, the
    one whose `before_request` and streaming hooks run; 0 upward for a pool
    thread's under `M0_BLOCKING_THREADS`, whose `func` runs there. A handler
    that keeps a stream registry keeps it on the loop's instance alone."""

    def __init__(
        out self,
        worker: Int,
        workers: Int,
        capacity: Int,
        page: Int,
        id_addr: Int,
        var bus: BroadcastBus,
        var config: AppConfig,
        thread: Int = -1,
        threaded: Bool = False,
    ):
        self.worker = worker
        self.workers = workers
        self.capacity = capacity
        self.page = page
        self.id_addr = id_addr
        self.bus = bus^
        self.config = config^
        self.thread = thread
        self.threaded = threaded

    def tick_owner(self) -> Bool:
        """Whether this worker does the once-per-interval work: worker 0."""
        return self.worker == 0

    def on_loop(self) -> Bool:
        """Whether this is the loop's own instance (see `thread`)."""
        return self.thread < 0


trait AppHandler(HTTPService, Movable, Deinitable):
    """An `HTTPService` the host can build once per worker, after the fork."""

    @staticmethod
    def make(ctx: HostContext) raises -> Self:
        """Build a handler: once per worker, after the fork (per loop under
        `M0_THREADS`), and again for each pool thread under
        `M0_BLOCKING_THREADS`, which `ctx.thread` names."""
        ...

    @staticmethod
    def page_slots(workers: Int) -> Int:
        """How many shared Int64 words the application needs for `workers`.

        The page is created before the fork and every worker and the
        producer see the same memory at `ctx.page`. 0, the default, asks for
        no page.
        """
        return 0

    @staticmethod
    def max_workers() -> Int:
        """The most workers this application can be served from; 0, the
        default, is any number.

        An application whose state lives in one process's memory (a list in
        a struct, not a database or the shared page) answers 1, and the host
        refuses `M0_WORKERS` above it with 78 rather than serving workers
        that each hold a different copy.
        """
        return 0

    @staticmethod
    def max_threads() -> Int:
        """The most loops of ONE process (`M0_THREADS`) this application can
        be served from; 0 is any number. Defaults to `max_workers()`.

        Every loop builds its own handler with `make`, exactly as every
        forked worker does, so state that lives in a struct is as divided
        under threads as under workers -- N lists in one process instead of
        N processes of one -- and an application that refuses workers
        refuses threads without being asked. One whose state really is
        shared across its loops (behind `ctx.page`, which under threads is
        plain memory every loop sees, or a database) overrides this.
        """
        return Self.max_workers()

    @staticmethod
    def pool_state_routes() raises -> List[String]:
        """The routes whose views read or write the state on a pool thread,
        as `METHOD /pattern`; none, the default.

        Under `M0_BLOCKING_THREADS` each pool thread builds the handler
        again with `make`, so where `max_threads()` is 1, the state living
        in one handler's memory, such a route answers from a copy no other
        thread sees: an item one thread creates is missing from the list
        another answers. The host refuses that with 78 (SPEC E42).
        `ViewsApp` answers from its table; a handler of its own that keeps
        state in memory and answers from it in `func` names its routes.
        """
        return List[String]()


trait ViewState(Movable, Deinitable):
    """The state a `Views` table dispatches to, served by `ViewsApp`."""

    @staticmethod
    def make(ctx: HostContext) raises -> Self:
        """Build a state, wherever `ViewsApp.make` builds a handler: once
        per worker or loop, and again for each pool thread."""
        ...

    @staticmethod
    def urls() raises -> Views[Self]:
        """The table, built beside each state."""
        ...

    @staticmethod
    def page_slots(workers: Int) -> Int:
        """As `AppHandler.page_slots`."""
        return 0

    @staticmethod
    def max_workers() -> Int:
        """As `AppHandler.max_workers`."""
        return 0

    @staticmethod
    def max_threads() -> Int:
        """As `AppHandler.max_threads`."""
        return Self.max_workers()

    # The stream hooks and the tick, with the handler's defaults: a state
    # that holds a stream (`m0_http.Feed`, a `DatastarStream`) forwards
    # these to it, and the tick is where it fans out. They are called on
    # the LOOP's instance of the state; under a pool, a view that opens a
    # stream registers `on_loop=True` so it reaches that instance (D32).

    def sse_drain_slot(mut self, slot: Int) -> List[UInt8]:
        """As `HTTPService.sse_drain_slot`."""
        return List[UInt8]()

    def sse_is_streaming(self, slot: Int) -> Bool:
        """As `HTTPService.sse_is_streaming`."""
        return False

    def sse_slot_disconnected(mut self, slot: Int):
        """As `HTTPService.sse_slot_disconnected`."""
        pass

    def take_ready_streams(mut self, mut slots: List[Int]) -> Bool:
        """As `HTTPService.take_ready_streams`: a state whose streams all
        live in one `Feed` or `DatastarStream` forwards its `take_ready`
        and answers True, and the loop drains the streams it names rather
        than every one (SPEC C24)."""
        return False

    def tick(mut self, now_ms: Int):
        """As `HTTPService.tick`: on the loop thread, every `app_tick_ms`."""
        pass


def hold_refused_line(req: HTTPRequest) -> String:
    """What the host prints when a view answers `M0-Hold` (SPEC E45).

    The request's method and path are request bytes, so they are printed
    as one JSON string, through the escaper the access log uses.
    """
    return String(
        "host: ", escape_json_string(req.method + " " + req.uri.path),
        " answered M0-Hold, refused with 500: the Mojo host holds no"
        " connection for that header (m0serve does, SPEC N11); open the"
        " stream on the loop instead, with on_loop=True and a DatastarStream"
        " or a Feed",
    )


def _refuse_hold(req: HTTPRequest, mut resp: HTTPResponse):
    """Answer a hold instruction 500, by name (SPEC E45).

    Under m0serve the same view holds the connection (SPEC N11); here
    nothing reads the header, so the short response it rides on went to
    the client, both headers with it, and nothing was held or said. Any
    value of `M0-Hold`, since none means anything on the host.
    """
    if HOLD_HEADER in resp.headers:
        print(hold_refused_line(req), file=stderr, flush=True)
        resp = InternalError()


struct ViewsApp[S: ViewState](AppHandler):
    """A `Views` table and its state as the host's handler.

    `m0_http.ViewService` with a `make`: it forwards `func` to `dispatch`,
    `before_request` to `answer_on_loop`, and the four stream hooks and
    the tick to the state, whose defaults are the handler's. An answer
    carrying `M0-Hold`, from either, is refused 500 (`_refuse_hold`).
    """

    var views: Views[Self.S]
    var state: Self.S
    var live: Live
    var _peers: List[Int]
    """The bus channels that a write on this thread wakes, once for each loop."""
    var _self_loop: Int
    """This loop's own channel, which needs no waking; -1 on a pool thread."""
    var _own_streams: Bool
    """Whether a view has opened a stream of the state's own."""

    def __init__(out self, var views: Views[Self.S], var state: Self.S):
        self.views = views^
        self.state = state^
        self.live = Live(0)
        self._peers = List[Int]()
        self._self_loop = -1
        self._own_streams = False

    @staticmethod
    def make(ctx: HostContext) raises -> Self:
        var app = Self(Self.S.urls(), Self.S.make(ctx))
        if app.views.has_live():
            app.live = Live(ctx.capacity)
            app._peers = ctx.bus.write_fds.copy()
            app._self_loop = ctx.worker if ctx.on_loop() else -1
        return app^

    @staticmethod
    def page_slots(workers: Int) -> Int:
        return Self.S.page_slots(workers)

    @staticmethod
    def max_workers() -> Int:
        return Self.S.max_workers()

    @staticmethod
    def max_threads() -> Int:
        return Self.S.max_threads()

    @staticmethod
    def pool_state_routes() raises -> List[String]:
        # The table's own: every view given the state and not `on_loop`.
        return Self.S.urls().pool_state_routes()

    def before_request(mut self, req: HTTPRequest) -> Optional[HTTPResponse]:
        # With the state: an `on_loop` route is answered here, on the loop
        # instance, before the request becomes a pool job.
        if wants_live(req) and self.views.is_live(req.uri.path):
            try:
                return self.live.open(req, self.views, self.state)
            except e:
                print("live:", req.uri.path, "raised:", e, file=stderr)
                return InternalError()
        var answer = self.views.answer_on_loop(req, self.state)
        if not answer:
            return None
        var resp = answer.take()
        _refuse_hold(req, resp)
        self._answered(req, resp)
        return resp^

    def func(mut self, req: HTTPRequest) raises -> HTTPResponse:
        # On the loop, or on a pool thread through `PoolLane.func`.
        var resp = self.views.dispatch(req, self.state)
        _refuse_hold(req, resp)
        self._answered(req, resp)
        return resp^

    def _answered(mut self, req: HTTPRequest, resp: HTTPResponse):
        """After a request that may have written, have every loop ask for its
        live pages again."""
        self._own_streams = self._own_streams or resp.sse_streaming
        if len(self._peers) == 0 or req.method in ["GET", "HEAD", "OPTIONS"]:
            return
        self.live.wrote()
        _ = publish_to_channels(self._peers, self._self_loop, LIVE_WAKE, 0, List[UInt8]())

    def sse_drain_slot(mut self, slot: Int) -> List[UInt8]:
        if self.live.holds(slot):
            return self.live.drain(slot)
        return self.state.sse_drain_slot(slot)

    def sse_is_streaming(self, slot: Int) -> Bool:
        return self.live.holds(slot) or self.state.sse_is_streaming(slot)

    def sse_slot_disconnected(mut self, slot: Int):
        self.live.closed(slot)
        self.state.sse_slot_disconnected(slot)

    def sse_peer_frame(mut self, url: String, event_id: Int, frame: List[UInt8]):
        if url == LIVE_WAKE and event_id == 0:
            self.live.wrote()

    def take_ready_streams(mut self, mut slots: List[Int]) -> Bool:
        # The loop's last act in a pass, so one look covers all its writes.
        if not self.live.refresh(self.views, self.state):
            # More to ask for: come round again at once.
            _ = publish_to_channels([self._peers[self._self_loop]], -1, LIVE_WAKE, 1, List[UInt8]())
        self.live.take_ready(slots)
        return self.state.take_ready_streams(slots) or (self.views.has_live() and not self._own_streams)

    def tick(mut self, now_ms: Int):
        self.state.tick(now_ms)


struct PoolLane[H: AppHandler](PoolHandler):
    """A pool thread's instance of the application's handler.

    What `MojoPool.start[T]` asks for is a `PoolHandler`, built by
    `make(PoolContext)` on the thread that will use it; what the
    application wrote is an `AppHandler`, built by `make(HostContext)`.
    This is the adapter between the two, so an application conforms ONCE
    and the host does the rest: `ctx.user` is the address of the worker's
    `HostContext` (copied to memory that outlives `serve`, as the
    producer's is), and the copy handed to `H.make` names the thread in
    `thread`. Only `func`, `before_request` and `after_response` are
    forwarded, because only those run on a pool thread; the streaming
    hooks, `tick` and `ws_message` are the loop instance's.

    A raising `H.make` is printed here under `host:` with the thread named
    and re-raised, so the thread ends `STATUS_RAISED`, `wait_ready` counts
    it, and `serve` exits 78 (D30) -- the same refusal the loop's own
    `make` gets, and the line the smoke greps for.
    """

    var inner: Self.H

    def __init__(out self, var inner: Self.H):
        self.inner = inner^

    @staticmethod
    def make(ctx: PoolContext) raises -> Self:
        ref host = Pointer[HostContext, MutUntrackedOrigin](
            unsafe_from_address=ctx.user
        )[]
        var mine = host.copy()
        mine.thread = ctx.index
        try:
            return Self(Self.H.make(mine))
        except e:
            print(
                "host: the handler's make raised on pool thread "
                + String(ctx.index)
                + ", so this configuration is refused: "
                + String(e),
                file=stderr,
            )
            raise e

    def before_request(mut self, req: HTTPRequest) -> Optional[HTTPResponse]:
        return self.inner.before_request(req)

    def func(mut self, req: HTTPRequest) raises -> HTTPResponse:
        return self.inner.func(req)

    def after_response(
        mut self, req_method: String, req_path: String, mut resp: HTTPResponse
    ):
        self.inner.after_response(req_method, req_path, resp)

    def shutdown(mut self):
        pass


struct Publisher(Movable):
    """A producer's only way out: one frame to every worker's channel, and
    the one id space every stream is numbered in."""

    var _fds: List[Int]
    var _id_addr: Int
    var refused: Int
    """Frames at least one channel did not take: over `BUS_MAX_FRAME`, a
    reserved name, or a full channel."""

    def __init__(out self, var write_fds: List[Int], id_addr: Int) raises:
        """`id_addr` is `HostContext.id_addr`, the pre-fork word. 0 is
        refused: `shared_fetch_add` answers 0 for it, and an id of 0 is
        below every slot's last-seen id, so nothing would be delivered."""
        if id_addr == 0:
            raise Error("Publisher: the shared event-id word's address is 0")
        self._fds = write_fds^
        self._id_addr = id_addr
        self.refused = 0

    def channels(self) -> Int:
        return len(self._fds)

    def next_id(self) -> Int:
        """The next event id, from the word every worker numbers from.

        `SSERegistry` delivers a frame only if its id is above the slot's
        last-seen id. A producer numbering from its own counter restarts at
        1 when the supervisor respawns worker 0, and every stream held on a
        sibling then goes silent for exactly the pre-crash uptime; numbered
        here, the respawned producer's first id is above whatever the
        streams have seen. Take it BEFORE formatting the frame, since the
        frame carries it.
        """
        return shared_fetch_add(self._id_addr, 1) + 1

    def publish(mut self, url: String, event_id: Int, frame: Span[Byte, _]) -> Bool:
        """Send `frame` on `url` to every worker; False if any channel refused it.

        `skip_worker = -1`: nothing has queued the frame locally, so this
        worker's own subscribers want it as much as any sibling's.
        """
        var sent = publish_to_channels(self._fds, -1, url, event_id, frame)
        if sent < len(self._fds):
            self.refused += 1
            return False
        return True


trait Producer(Movable, Deinitable):
    """Work on a cadence, off the loop, published through the bus."""

    @staticmethod
    def make(ctx: HostContext) raises -> Self:
        """Build the producer, on the thread that starts it and before the
        listen, so a raise is the same 78 as a handler's (D30). Called
        once."""
        ...

    @staticmethod
    def wanted(ctx: HostContext) -> Bool:
        """Whether this configuration runs a producer at all.

        Asked on the tick owner only. `NoProducer` answers False; an app with
        an A/B knob that moves the work elsewhere answers from the knob.
        """
        return True

    def step(mut self, mut out: Publisher) raises -> Int:
        """One step. Returns the nanoseconds from this step's scheduled
        start to the next one's; 0 or less means at once."""
        ...


struct NoProducer(Producer):
    """What an application with nothing to produce names: no thread."""

    def __init__(out self):
        pass

    @staticmethod
    def make(ctx: HostContext) raises -> Self:
        return NoProducer()

    @staticmethod
    def wanted(ctx: HostContext) -> Bool:
        return False

    def step(mut self, mut out: Publisher) raises -> Int:
        return 0


def _producer_run[P: Producer](block: ThreadBlock) raises:
    """The producer's whole life. Separate from `_producer_body` so the
    producer is destroyed before the body reports its status.

    The producer itself was built by `start`, on the spawning thread; this
    thread takes it out of the memory `start` left it in and owns it from
    the first step to the last.
    """
    ref ctx = Pointer[HostContext, MutUntrackedOrigin](
        unsafe_from_address=block.get(BLK_USER)
    )[]
    var out = Publisher(ctx.bus.write_fds.copy(), ctx.id_addr)
    var built = Pointer[P, MutUntrackedOrigin](
        unsafe_from_address=block.get(BLK_PRODUCER)
    )
    var producer = built.unsafe_take_pointee()
    built.unsafe_free()
    var next_ns = perf_counter_ns()
    while block.get(BLK_STOP) == 0:
        var wait_ns = producer.step(out)
        if wait_ns < 0:
            wait_ns = 0
        next_ns += wait_ns
        # Behind: never catch up, or an overrun compounds into a loop that
        # never sleeps.
        var now = perf_counter_ns()
        if next_ns <= now:
            next_ns = now
            continue
        while block.get(BLK_STOP) == 0:
            var left = next_ns - perf_counter_ns()
            if left <= 0:
                break
            if left > SLEEP_SLICE_NS:
                left = SLEEP_SLICE_NS
            sleep(Float64(left) / 1_000_000_000.0)


def _producer_body[P: Producer](arg: Int) -> Int:
    """pthread start routine: produce, then report."""
    var block = ThreadBlock(arg)
    var status = STATUS_RAISED
    try:
        _producer_run[P](block)
        status = STATUS_OK
    except e:
        print("host: the producer raised and has stopped: " + String(e), file=stderr)
    # Last act, and load-bearing: `join_within` waits on this slot.
    block.set(BLK_STATUS, status)
    return 0


struct ProducerThread(Movable):
    """One producer on a thread of its own, stopped and joined within a bound."""

    var _set: ThreadSet
    var _started: Bool
    var stragglers: Int
    """1 when `stop_and_join` left the producer running: still inside a
    step when its bound ran out."""

    def __init__(out self):
        self._set = ThreadSet(1)
        self._started = False
        self.stragglers = 0

    def start[P: Producer](mut self, ctx: HostContext) raises:
        """Build the producer, then spawn its thread.

        `P.make` runs HERE, on the calling thread, and a raise propagates
        to the caller with no thread started: `serve` turns it into the
        same exit 78 a raising `AppHandler.make` gets, before the server
        listens. Built on its own thread instead, the refusal would race
        the listening banner, since the thread starts just before the
        serve. The producer and `ctx` are copied to memory that outlives
        the caller: a producer abandoned at the join may outlive `main`.
        """
        var producer = P.make(ctx)
        var built = unsafe_alloc[P](count=1)
        built.unsafe_write(producer^)
        var owned = unsafe_alloc[HostContext](count=1)
        owned.unsafe_write(ctx.copy())
        var block = self._set.block(0)
        block.set(BLK_USER, Int(owned))
        block.set(BLK_PRODUCER, Int(built))
        block.set(BLK_STOP, 0)
        var body = _producer_body[P]
        self._set.spawn(0, Pointer(to=body).unsafe_bitcast[Int]()[])
        self._started = True

    def running(self) -> Bool:
        """Whether the producer is still inside its body."""
        return self._started and self._set.status(0) == STATUS_NEVER_RAN

    def status(self) -> Int:
        return self._set.status(0)

    def stop_addr(self) -> Int:
        """The stop word's address, for the loop to stamp when its drain
        begins (`run_event_loop`'s `stop_addr`). Valid before `start` and
        for a producer never started: the block is the thread set's, made
        with it and never freed."""
        return self._set.block(0).slot_addr(BLK_STOP)

    def drain_began(self) -> Int:
        """When the loop stamped the stop word (`perf_counter_ns`), or 0 if
        nothing has told the producer to stop yet."""
        return self._set.block(0).get(BLK_STOP)

    def stop_and_join(mut self, timeout_ns: Int) raises -> Int:
        """Tell the producer to stop and wait until `timeout_ns` after it
        was told.

        The stop word holds WHEN it was set: the loop stamps it as its
        drain begins, so a producer told then has been stopping through
        the drain and the join here waits only for what is left of the
        bound. Unstamped -- no loop, or a test -- it is set now and the
        whole bound applies. Returns how many were left running (0 or 1),
        also kept in `stragglers`. A producer never started joins at once.
        """
        if not self._started:
            return 0
        var block = self._set.block(0)
        var now = perf_counter_ns()
        var began = block.get(BLK_STOP)
        if began == 0:
            block.set(BLK_STOP, now)
            began = now
        var left = began + timeout_ns - now
        if left < 0:
            left = 0
        self.stragglers = self._set.join_within(left)
        return self.stragglers


struct HostCheck(Copyable, Movable):
    """One rule `serve` refuses by, evaluated: what `--doctor` lists."""

    var name: String
    var ok: Bool
    var detail: String
    """What was found: the refusal `serve` prints under `host:` when not ok."""
    var fix: String
    """What to change. Empty when ok."""

    def __init__(out self, var name: String, var detail: String):
        self.name = name^
        self.ok = True
        self.detail = detail^
        self.fix = String("")

    def __init__(out self, var name: String, var detail: String, var fix: String):
        self.name = name^
        self.ok = False
        self.detail = detail^
        self.fix = fix^


def host_checks(
    config: AppConfig,
    max_workers: Int = 0,
    max_threads: Int = 0,
    parallel_runtime: Optional[Bool] = None,
    pool_state_routes: List[String] = List[String](),
    tls: TlsLoad = TlsLoad(),
) -> List[HostCheck]:
    """Every rule the host refuses a configuration by, in the order `serve`
    applies them, each evaluated.

    ONE description, read twice: `host_refusal` is the first of these that
    failed, which is what `serve` exits 78 on, and `--doctor` lists them all
    and exits on the same first failure -- so the doctor cannot report a
    configuration as served that the server refuses, or refuse for another
    reason. Each is a setting another server honours, or a count the
    application cannot keep one state across; ignoring either would serve a
    configuration other than the one written down. Whether the number came
    from a flag or a variable is not asked: both are named.

    `parallel_runtime` is the one fact a caller may supply instead of
    letting this gather it (`parallel_runtime_linked`): the unit test links
    no MAX and still has to see the refusal, and the smoke that links it
    (SPEC E32) is where the gathered fact is proven. `pool_state_routes`
    is the application's `AppHandler.pool_state_routes`, and `tls` what
    `load_host_tls` made of the certificate and its key: loaded by the
    caller, because the context it holds is the one served.
    """
    var out = List[HostCheck]()
    # The port, first: what the listener binds. `--port` and `M0_PORT` are
    # both read whatever the number, and refused here (review record LF56):
    # the variable's 0 listened on a port the kernel chose, and the flag's
    # was a usage error.
    if config.port < 1 or config.port > 65535:
        out.append(HostCheck(
            "port",
            String("M0_PORT must be 1-65535, got ", config.port),
            "set --port (M0_PORT) to a port from 1 to 65535",
        ))
    else:
        out.append(HostCheck("port", String("port ", config.port)))
    # The address, parsed as the listener will parse it: a refusal it makes,
    # such as a `%` in the host (an IPv6 zone), failed at the bind with 1
    # while the doctor said 0 (review record LF48).
    # A port out of range is the `port` check's alone: the host is parsed
    # with a placeholder port then, so this fails on the host's own cause
    # and the doctor reports a bad host and a bad port at once, each by its
    # own check.
    var address = config.address()
    var port_ok = config.port >= 1 and config.port <= 65535
    var parsed = address if port_ok else join_host_port(config.host, "1")
    var unparsed = String("")
    try:
        _ = parse_address[NetworkType.tcp](StringSpan(parsed))
    except parse_err:
        unparsed = String(parse_err)
    if unparsed.byte_length() > 0:
        out.append(HostCheck(
            "address",
            String("cannot listen on ", address, ": ", unparsed),
            "set --host (M0_HOST) to an IPv4 or IPv6 address, or localhost,"
            " and --port (M0_PORT) to a port from 1 to 65535",
        ))
    else:
        out.append(HostCheck("address", address))
    if config.workers < 1:
        out.append(HostCheck(
            "workers-count",
            String("M0_WORKERS must be at least 1, not ", config.workers),
            "set --workers (M0_WORKERS) to 1 or more, or leave it unset for one process",
        ))
    else:
        out.append(HostCheck("workers-count", String(config.workers, " worker process(es)")))
    if max_workers > 0 and config.workers > max_workers:
        out.append(HostCheck(
            "workers-vs-application",
            String(
                "M0_WORKERS=", config.workers, ", but this"
                " application serves from at most ", max_workers,
                " process(es): its state lives in one process's memory",
            ),
            String("set --workers (M0_WORKERS) to ", max_workers, " or fewer"),
        ))
    else:
        out.append(HostCheck(
            "workers-vs-application",
            String("the application serves from any number of processes")
            if max_workers == 0
            else String("the application serves from at most ", max_workers, " process(es)"),
        ))
    if config.threads < 1:
        out.append(HostCheck(
            "threads-count",
            String("M0_THREADS must be at least 1, not ", config.threads),
            "set --threads (M0_THREADS) to 1 or more, or leave it unset for one loop",
        ))
    else:
        out.append(HostCheck("threads-count", String(config.threads, " loop(s) per process")))
    var conflict = threads_conflict(config.workers, config.threads)
    if conflict:
        out.append(HostCheck(
            "workers-vs-threads",
            conflict.value(),
            "keep --workers (M0_WORKERS) or --threads (M0_THREADS) above 1, not both",
        ))
    else:
        out.append(HostCheck("workers-vs-threads", "one execution mode"))
    if max_threads > 0 and config.threads > max_threads:
        out.append(HostCheck(
            "threads-vs-application",
            String(
                "M0_THREADS=", config.threads, ", but this"
                " application serves from at most ", max_threads, " loop(s):"
                " every loop builds its own handler, and its state lives in"
                " one handler's memory",
            ),
            String("set --threads (M0_THREADS) to ", max_threads, " or fewer"),
        ))
    else:
        out.append(HostCheck(
            "threads-vs-application",
            String("the application serves from any number of loops")
            if max_threads == 0
            else String("the application serves from at most ", max_threads, " loop(s)"),
        ))
    # The connections each loop holds (SPEC E43): read whatever count the
    # flag or the variable names, and refused here outside 1-65536, as
    # m0serve's `max-connections` rule refuses it. The ceiling keeps one
    # loop's slot sweeps short; more connections are more loops.
    if not connections_servable(config.max_connections):
        out.append(HostCheck(
            "max-connections",
            String(
                "M0_MAX_CONNECTIONS must be 1-", MAX_CONNECTIONS, ", got ",
                config.max_connections, ": a loop's sweeps walk every slot",
            ),
            String(
                "set --max-connections (M0_MAX_CONNECTIONS) to a number from"
                " 1 to ", MAX_CONNECTIONS, ", and serve more with --workers or"
                " --threads",
            ),
        ))
    else:
        var asked = ServerConfig()
        asked.max_connections = config.max_connections
        out.append(HostCheck(
            "max-connections",
            String(
                config.max_connections, " connections per loop, streams taking"
                " up to ", asked.stream_limit(),
            ),
        ))
    # A pool thread's handler is built by `make` like a loop's, so state an
    # application keeps in one handler's memory (`max_threads()` of 1) is
    # divided by the pool as by `--threads`; the view that reads it there
    # answers from its own thread's copy. Unrefused, an item one thread
    # created was missing from a list another answered, silently (SPEC E42).
    if (
        config.blocking_threads > 0
        and max_threads == 1
        and len(pool_state_routes) > 0
    ):
        var named = String(pool_state_routes[0])
        if len(pool_state_routes) > 1:
            named += String(" and ", len(pool_state_routes) - 1, " more")
        out.append(HostCheck(
            "pool-vs-application",
            String(
                "M0_BLOCKING_THREADS=", config.blocking_threads, ", but ",
                named, " read or write the state on a pool thread, and each"
                " pool thread builds a state of its own: this application"
                " keeps its state in one handler's memory (max_threads() is"
                " 1), so its threads would answer from different copies",
            ),
            "register those views with on_loop=True, or keep the state where"
            " every thread sees it (a database, ctx.page) and raise"
            " max_threads(), or set --blocking-threads (M0_BLOCKING_THREADS)"
            " to 0",
        ))
    elif config.blocking_threads == 0:
        out.append(HostCheck("pool-vs-application", "no handler pool"))
    elif max_threads != 1:
        out.append(HostCheck(
            "pool-vs-application",
            "the application's state may be built once per pool thread",
        ))
    else:
        out.append(HostCheck(
            "pool-vs-application",
            "every view given the state is answered on the loop",
        ))
    if config.spawn_workers:
        out.append(HostCheck(
            "spawn-workers",
            "M0_SPAWN_WORKERS is m0serve's; the Mojo host"
            " forks without exec",
            "drop --spawn-workers and unset M0_SPAWN_WORKERS",
        ))
    else:
        out.append(HostCheck("spawn-workers", "workers fork without exec"))
    if spawned_worker_index() >= 0:
        # An exec'd m0serve worker's marker, inherited: the pre-fork pieces
        # would be adopted from descriptors this process never received.
        out.append(HostCheck(
            "spawned-marker",
            "M0_WORKER_SPAWNED marks an exec'd m0serve worker; the Mojo host"
            " forks without exec",
            "unset M0_WORKER_SPAWNED",
        ))
    else:
        out.append(HostCheck("spawned-marker", "not an exec'd m0serve worker"))
    # TLS (SPEC H10): the pair, then what loading it found, in m0serve's
    # words (`m0_server.tls_context`). 78 for half a pair, where m0serve's
    # is its usage error: the host refuses what it read and will not serve
    # with one code, whether a flag or a variable brought it.
    var half = tls_half(config.tls_cert, config.tls_key)
    if half.byte_length() > 0:
        out.append(HostCheck("tls", half, TLS_PAIR_FIX))
    elif not config.tls_given():
        out.append(HostCheck("tls", tls.found if tls.context.on() else "plain HTTP"))
    elif not tls.ok():
        out.append(HostCheck("tls", tls.error, TLS_LOAD_FIX))
    elif not tls.context.on():
        # A caller that skipped the load. Refused rather than passed: the
        # host would answer in plain HTTP on a port configured for TLS.
        out.append(HostCheck(
            "tls", "the certificate was not loaded",
            "load it with load_host_tls and pass the result",
        ))
    else:
        out.append(HostCheck("tls", tls.found))
    var linked: Bool
    if parallel_runtime:
        linked = parallel_runtime.value()
    else:
        linked = parallel_runtime_linked()
    if config.workers > 1 and linked:
        # A forked worker holds the runtime's bookkeeping and none of its
        # threads: `parallelize` there never returns, and it took the
        # worker's loop and the shutdown with it when measured. Loops on
        # threads share the one runtime; refuse the fork before the bind.
        out.append(HostCheck(
            "workers-vs-parallel-runtime",
            String(
                "M0_WORKERS=", config.workers, ", but this binary links MAX's"
                " parallel runtime (", PARALLEL_RUNTIME_IMAGE, "), whose worker"
                " threads a fork() does not copy: a parallelize in a forked"
                " worker never returns",
            ),
            String(
                "set --threads (M0_THREADS) to ", config.workers,
                " and leave --workers (M0_WORKERS) at 1: loops on threads"
                " share the one runtime",
            ),
        ))
    else:
        out.append(HostCheck(
            "workers-vs-parallel-runtime",
            String("MAX's parallel runtime is linked; one process serves it")
            if linked
            else String("MAX's parallel runtime is not linked"),
        ))
    return out^


def host_refusal(
    config: AppConfig,
    max_workers: Int = 0,
    max_threads: Int = 0,
    parallel_runtime: Optional[Bool] = None,
    pool_state_routes: List[String] = List[String](),
    tls: TlsLoad = TlsLoad(),
) -> Optional[String]:
    """Why the host will not serve `config`, or None: the first of
    `host_checks` that failed, with its fix. `parallel_runtime`,
    `pool_state_routes` and `tls` are `host_checks`' own."""
    var checks = host_checks(
        config, max_workers, max_threads, parallel_runtime, pool_state_routes, tls
    )
    for i in range(len(checks)):
        if not checks[i].ok:
            return String(checks[i].detail, " (", checks[i].fix, ")")
    return None


def load_host_tls(config: AppConfig, own: TlsContext = TlsContext()) -> TlsLoad:
    """The certificate and key `config` names, loaded: what `host_checks`
    refuses by, and the context every loop then serves. Neither named, or
    half a pair, loads nothing and opens no library. `own` is the context
    the application set in the `ServerConfig` it gave `serve`: a pair
    outranks it, as a flag outranks tuning set in code, and with no pair it
    stands."""
    if not config.tls_given():
        var out = TlsLoad()
        out.context = own
        if own.on():
            out.found = String("the application's own context")
        return out^
    return load_tls(config.tls_cert, config.tls_key, tls_resume_from_env())


def _pool_state_routes[H: AppHandler]() -> List[String]:
    """`H.pool_state_routes()`, or none where the table cannot be built:
    that is `make`'s refusal to report, 78 with its own line (D30), and
    this check has nothing to add to it."""
    try:
        return H.pool_state_routes()
    except:
        return List[String]()


def host_report[H: AppHandler](
    flags: HostFlags,
    server_config: ServerConfig,
    parallel_runtime: Optional[Bool] = None,
    tls: TlsLoad = TlsLoad(),
) -> Report:
    """`--doctor`: the configuration `serve` would run, and whether it would.

    Facts first: the resolved configuration, where each value came from
    (`flag`, `env` or `default`), the topology it adds up to, and what the
    application declares about itself. Then `host_checks`, whole. The exit
    code is the first failed check's, which is `serve`'s own (`host_checks`).

    What it does NOT cover, because finding out means doing it: the bind,
    and the application's `make`. An address in use, or a handler that
    cannot be built, is reported by the run. The application's own
    configuration is not rendered either; its checks run in its `main`
    before `serve` and so fire under `--doctor` exactly as they do without.
    `parallel_runtime` and `tls` are `host_checks`' own.
    """
    ref config = flags.config
    var report = Report(String(DOCTOR_FORMAT), String("m0_host"))
    report.add_fact(
        "build", "os",
        String("macos") if CompilationTarget.is_macos() else String("linux"),
    )
    var arch: String
    if CompilationTarget.is_x86():
        arch = String("x86_64")
    elif CompilationTarget.is_macos():
        arch = String("arm64")
    else:
        arch = String("aarch64")
    report.add_fact("build", "arch", arch)

    report.add_fact("config", "host", config.host)
    report.add_int("config", "port", config.port)
    report.add_fact("config", "address", config.address())
    report.add_fact("config", "base_url", config.base_url)
    report.add_int("config", "workers", config.workers)
    report.add_int("config", "threads", config.threads)
    report.add_int("config", "blocking_threads", config.blocking_threads)
    # The four fields a `ServerConfig` shares are read from IT: that is what
    # the loop consults, and an application may have set them in code.
    report.add_bool("config", "access_log", server_config.access_log)
    report.add_int("config", "sse_heartbeat_ms", server_config.sse_heartbeat_ms)
    report.add_int("config", "app_tick_ms", server_config.app_tick_ms)
    report.add_int("config", "max_keepalive_requests", server_config.max_keepalive_requests)
    report.add_int("config", "max_connections", config.max_connections)
    report.add_bool("config", "qos", config.qos)
    report.add_bool("config", "spawn_workers", config.spawn_workers)

    report.add_fact("sources", "host", flags.source("--host"))
    report.add_fact("sources", "port", flags.source("--port"))
    report.add_fact("sources", "workers", flags.source("--workers"))
    report.add_fact("sources", "threads", flags.source("--threads"))
    report.add_fact("sources", "blocking_threads", flags.source("--blocking-threads"))
    report.add_fact("sources", "access_log", flags.source("--access-log"))
    report.add_fact("sources", "sse_heartbeat_ms", flags.source("--sse-heartbeat-ms"))
    report.add_fact("sources", "app_tick_ms", flags.source("--app-tick-ms"))
    report.add_fact("sources", "max_keepalive_requests", flags.source("--max-keepalive-requests"))
    report.add_fact("sources", "max_connections", flags.source("--max-connections"))
    report.add_fact("sources", "qos", flags.source("--qos"))
    report.add_fact("sources", "spawn_workers", flags.source("--spawn-workers"))
    report.add_fact("sources", "tls_cert", flags.source("--tls-cert"))
    report.add_fact("sources", "tls_key", flags.source("--tls-key"))

    # m0serve's own two facts: whether TLS was asked for, and what loaded.
    report.add_bool(
        "tls", "on",
        config.tls_cert.byte_length() > 0 or config.tls_key.byte_length() > 0
        or tls.context.on(),
    )
    if tls.context.on():
        report.add_fact("tls", "certificate", tls.found)

    var loops = config.threads if config.threads > 1 else config.workers
    var mode = String("single")
    if config.threads > 1:
        mode = String("threads")
    elif config.workers > 1:
        mode = String("prefork")
    report.add_fact("topology", "mode", mode)
    report.add_int("topology", "loops", loops)
    report.add_int(
        "topology", "handler_threads",
        loops * config.blocking_threads if _wants_pool(config) else 0,
    )
    # As fitted under the limit the host would run under (SPEC C21, C25):
    # what a loop would hold, not what it asked for, when the hard limit is
    # short.
    var fitted = server_config.copy()
    var limit = raise_descriptor_limit(_descriptors_wanted(config, server_config))
    _ = _fit_connections(config, fitted, limit)
    report.add_int("topology", "max_connections_per_loop", fitted.max_connections)
    report.add_int("topology", "stream_limit_per_loop", fitted.stream_limit())
    report.add_int("topology", "descriptor_limit", limit)
    report.add_bool(
        "topology", "accept_share",
        loops > 1 and getenv("M0_ACCEPT_SHARE", "") != "0",
    )

    report.add_int("application", "max_workers", H.max_workers())
    report.add_int("application", "max_threads", H.max_threads())
    report.add_int("application", "page_slots", H.page_slots(loops if loops > 0 else 1))

    var checks = host_checks(
        config, H.max_workers(), H.max_threads(), parallel_runtime,
        _pool_state_routes[H](), tls,
    )
    for i in range(len(checks)):
        if checks[i].ok:
            report.pass_check(checks[i].name, checks[i].detail)
        else:
            report.fail_check(checks[i].name, checks[i].detail, checks[i].fix, EX_CONFIG)
    return report^


def _startup_descriptors(config: AppConfig) -> Int:
    """About how many descriptors one host process holds before its first
    connection (SPEC C25), counted as m0serve counts its own
    (`m0_wsgi.checks.startup_descriptors`, measured on an M4): 8, and per
    loop with a handler pool 8 more and 4 a thread."""
    var loops = config.threads if config.threads > 1 else 1
    var per_loop = (8 + 4 * config.blocking_threads) if _wants_pool(config) else 0
    return 8 + loops * per_loop


def _descriptors_wanted(config: AppConfig, server_config: ServerConfig) -> Int:
    """The open descriptors one process of this host needs (SPEC C21): each
    of its loops' connections -- `M0_THREADS` loops in one process, a
    forked worker a process of its own, each connection two on Linux
    (`DESCRIPTORS_PER_CONNECTION`) -- what the host holds itself
    (`_startup_descriptors`), and the headroom beside them."""
    var loops = config.threads if config.threads > 1 else 1
    return (
        server_config.max_connections * loops * DESCRIPTORS_PER_CONNECTION
        + _startup_descriptors(config) + DESCRIPTOR_HEADROOM
    )


def _fit_connections(
    config: AppConfig, mut server_config: ServerConfig, limit: Int
) -> Bool:
    """Cut each loop's connections to what `limit` can hold (SPEC C25,
    `connections_within`); True when it cut them. The loop's slots and its
    stream reserve count from the cut."""
    var loops = config.threads if config.threads > 1 else 1
    var asked = server_config.max_connections
    var each = connections_within(limit, _startup_descriptors(config), loops, asked)
    if each >= asked:
        return False
    server_config.max_connections = each
    return True


def _raise_descriptors(config: AppConfig, mut server_config: ServerConfig):
    """Raise the soft descriptor limit to what the connections need, fit each
    loop's connections to it where the hard limit stops it short, and say
    so (SPEC C21, C25). Before, a loop kept its count under a limit that
    could not hold it, and streams took every descriptor before they reached
    the reserve kept for requests (C20)."""
    var asked = server_config.max_connections
    var wanted = _descriptors_wanted(config, server_config)
    var limit = raise_descriptor_limit(wanted)
    if limit < 0 or limit >= wanted:
        return
    var said = String(
        "host: the open-file limit is ", limit, ", under the ", wanted,
        " that ", asked, " connections per loop and the host's own need",
    )
    if _fit_connections(config, server_config, limit):
        said += String(
            ": each loop holds ", server_config.max_connections, ", streams ",
            server_config.stream_limit(), " of them, so its last are still"
            " kept for requests",
        )
    else:
        said += ", leaving less room for the application's own files"
    said += ". Raise the hard limit (ulimit -Hn, systemd's LimitNOFILE=)"
    print(said, file=stderr)


def _size(n: Int) -> String:
    """A byte count as the notices name it: whole MB or KB where it is one."""
    if n > 0 and n % (1024 * 1024) == 0:
        return String(n // (1024 * 1024), " MB")
    if n > 0 and n % 1024 == 0:
        return String(n // 1024, " KB")
    return String(n, " bytes")


def _set_notices(mut server_config: ServerConfig):
    """The lines a loop prints the first time it refuses a body, ends one
    that stopped arriving, answers a stream 503 at its reserve, or finds
    every slot in use (SPEC E43): each once, naming the setting that moves
    it, as m0serve's name its flags. A notice the application set itself is
    kept. The connection lines are `m0_http.limits`', m0serve's own under
    the host's name, since both take the same flags; the body has no flag
    here, so its lines name the `ServerConfig` field."""
    if server_config.body_size_notice.byte_length() == 0:
        server_config.body_size_notice = String(
            "host: a request body over ", _size(server_config.max_request_body_size),
            " was refused with 413; raise max_request_body_size on the"
            " ServerConfig the application passes to serve if it expects more",
        )
    if server_config.body_timeout_notice.byte_length() == 0:
        server_config.body_timeout_notice = String(
            "host: a request body still arriving ",
            server_config.body_read_timeout, "s after its headers was refused;"
            " raise body_read_timeout on the ServerConfig the application"
            " passes to serve if clients upload that slowly",
        )
    if server_config.stream_cap_notice.byte_length() == 0:
        server_config.stream_cap_notice = stream_cap_notice(server_config, "host")
    if server_config.slots_full_notice.byte_length() == 0:
        server_config.slots_full_notice = slots_full_notice(
            server_config, reclaim_from_env(), "host"
        )


def serve[H: AppHandler, P: Producer = NoProducer](config: AppConfig) raises:
    """Serve `H` (and run `P` on the tick owner) as the command line and the
    environment say."""
    serve[H, P](config, config.server_config())


struct PreforkPieces(Movable):
    """Steps 3 to 5 of the module docstring, made once by either path
    before any fork or thread (`_prefork_pieces`).

    Not the listener, which both paths make first and keep as a local: a
    field cannot be moved out of a value whose other fields live on, and
    `serve` hands its listener to the loop by `listener^.into_fd()`.
    """

    var host_page: SharedAtomics
    """The host's own page (`prefork_page`): slot 0 the SSE event id every
    worker numbers from, then each worker's accept-share line."""
    var app_page: Int
    """The application's page (`AppHandler.page_slots`), or 0 when it
    asked for none."""
    var bus: BroadcastBus
    """One channel per worker or loop, at one too."""
    var share: AcceptShare
    """The accept-share channels, unbound: `serve` binds these in place
    after any fork, and each loop thread binds a copy of its own
    (`LoopShared`)."""

    def __init__(
        out self,
        var host_page: SharedAtomics,
        app_page: Int,
        var bus: BroadcastBus,
        var share: AcceptShare,
    ):
        self.host_page = host_page^
        self.app_page = app_page
        self.bus = bus^
        self.share = share^


def _prefork_pieces[H: AppHandler](loops: Int) raises -> PreforkPieces:
    """The pages, the bus and the accept-share channels, in that order,
    sized by `loops`: `M0_WORKERS` under prefork, `M0_THREADS` under
    threads, one loop per worker either way."""
    # The page, the bus and the accept-share channels are m0serve's too:
    # `m0_http.prefork` makes (and exports) all three for both hosts.
    var host_page = prefork_page(loops)
    var app_page = 0
    var app_slots = H.page_slots(loops)
    if app_slots > 0:
        app_page = SharedAtomics(app_slots).addr(0)
    var bus = prefork_bus(loops)
    var share = prefork_accept_share(loops)
    return PreforkPieces(host_page^, app_page, bus^, share^)


def _make_handler[H: AppHandler](ctx: HostContext) raises -> H:
    """`H.make`, or the refusal a raise means.

    A handler that cannot be built would not be built by the next
    incarnation either, so the worker leaves with `EX_CONFIG` and the
    supervisor stops rather than respawning it five times. Named under
    `host:` with the application's own error, because that error is the
    whole diagnosis.
    """
    try:
        return H.make(ctx)
    except e:
        print(
            "host: the handler's make raised, so this configuration is refused: "
            + String(e),
            file=stderr,
        )
        process_exit(EX_CONFIG)
        raise e  # never reached: the process has left


def _start_producer_or_refuse[P: Producer](
    mut producer: ProducerThread, ctx: HostContext
):
    """`producer.start[P](ctx)`, or the refusal a raise means.

    `P.make` runs on this thread, before anything is served, so a producer
    that cannot be built leaves with `EX_CONFIG` as a handler does
    (`_make_handler`), named under `host:` with its own error.
    """
    try:
        producer.start[P](ctx)
    except e:
        print(
            "host: the producer's make raised, so this configuration is refused: "
            + String(e),
            file=stderr,
        )
        process_exit(EX_CONFIG)


def serve[H: AppHandler, P: Producer = NoProducer](
    seed: AppConfig, var server_config: ServerConfig
) raises:
    """`serve`, with server tuning the environment does not reach.

    `seed` is the environment's word (`AppConfig()`); the command line is
    laid over it here, first, so everything below reads one resolved
    `config` (`m0_host.flags`). A line that cannot be read has already left
    with 2, and `--help` with 0.
    """
    var flags = read_flags_or_exit(seed)
    var config = flags.config.copy()
    flags.apply_to(server_config)
    # The certificate, before the checks that refuse by it, and before the
    # bind, the fork and the threads that will share its context (step 1).
    var tls = load_host_tls(config, server_config.tls)
    if flags.doctor:
        # Before the refusal, not instead of it: the report carries the
        # same checks and leaves with the same code, having bound nothing.
        var report = host_report[H](flags, server_config, tls=tls)
        print(report.render(), flush=True)
        process_exit(report.exit_code())
    var refusal = host_refusal(
        config, H.max_workers(), H.max_threads(),
        pool_state_routes=_pool_state_routes[H](), tls=tls,
    )
    if refusal:
        print("host: " + refusal.value(), file=stderr)
        process_exit(EX_CONFIG)
    server_config.tls = tls.context
    # The descriptors the connections need, before the bind, the fork and
    # the threads, so every loop inherits them (SPEC C21).
    _raise_descriptors(config, server_config)
    # After the fit, so the lines name the count a loop holds.
    _set_notices(server_config)
    if config.threads > 1:
        _serve_threaded[H, P](config, server_config)
        return
    var workers = config.workers

    var listener = ListenConfig(secure=server_config.tls.on()).listen(config.address())
    var pieces = _prefork_pieces[H](workers)

    var worker = 0
    var forked = workers > 1
    if forked:
        var supervisor = WorkerSupervisor(workers)
        # A worker it reaps is marked gone on the page, so no sibling hands
        # it a connection nothing would read (review RP). The address by
        # its export, as m0serve's: `prefork_page` set it.
        supervisor.share_accepts(pieces.share, shared_id_addr())
        supervisor.fork_all()
        worker = supervisor.worker_index
    # Inactive with one worker or under the knob; binding is harmless there.
    bind_accept_share(pieces.share, worker, pieces.host_page.addr(0))
    var shutdown_fd = install_shutdown_signals()
    if forked and shutdown_fd >= 0:
        # Until here a SIGTERM took the default action, and a worker it
        # reached died without draining; from here it drains. A gate that
        # signals the supervisor waits for this line from every worker,
        # since one worker answering says nothing of the rest (S1).
        print("[worker {}] pid={} armed for a graceful stop".format(worker, getpid()), file=stderr)

    var ctx = HostContext(
        worker, workers, server_config.max_connections, pieces.app_page,
        pieces.host_page.addr(0), pieces.bus.copy(), config.copy(),
    )
    var handler = _make_handler[H](ctx)
    var producer = ProducerThread()
    if ctx.tick_owner() and P.wanted(ctx):
        # Built on this thread, before the serve: a raise here is the same
        # refusal as the handler's, and the supervisor ends the siblings
        # for it, since a server with no worker 0 and no producer is not
        # the configuration that was written down.
        _start_producer_or_refuse[P](producer, ctx)

    # The pool lane (docstring, 9a). One pool per loop, and this worker has
    # one loop; one lane, which the host marks GIL-free because nothing
    # here ever attaches to an interpreter. A disabled pool (capacity 0)
    # when there is none, since `Optional` will not hold this type.
    var pooled = _wants_pool(config)
    var pool = OffloadPool(server_config.max_connections if pooled else 0)
    var threads = MojoPool(config.blocking_threads if pooled else 0)
    if pooled:
        _start_pool[H](pool, threads, ctx)

    # `run_event_loop` directly rather than through `Server`, for the two
    # things `Server.serve_nonblocking` cannot pass: the pool, and the stop
    # word the loop stamps as its drain begins (docstring, 12). The listener
    # goes with it, given up by `into_fd`, to be closed once, by the drain.
    _run_loop(
        listener^.into_fd(),
        handler,
        server_config,
        config.address(),
        shutdown_fd,
        bus_read_fd=pieces.bus.read_fd(worker),
        offload_addr=pool.addr() if pooled else 0,
        accept_share=pieces.share,
        stop_addr=producer.stop_addr(),
    )

    # The drain is over. The pool first, pilled only now (a pill read with a
    # job still on the ring strands the job) and joined within what the
    # drain left of the bound; a thread still inside a view is the one the
    # drain already waited its budget for. Then the producer, told to stop
    # when the drain began and joined within the rest of ITS bound. Either
    # still running is left, named, and the process leaves with `_exit`
    # rather than through teardown under that thread. (A plain return was
    # measured to exit just as promptly; `_exit` is here so teardown never
    # races a step, not because anything on the wire differs.)
    var stuck = 0
    if pooled:
        stuck = _join_pool(pool, threads, producer.drain_began())
    if producer.stop_and_join(JOIN_TIMEOUT_NS) > 0:
        _abandoned_step_note()
        stuck += 1
    if stuck > 0:
        process_exit(0)
    if forked:
        exit_worker()
    # Alive to here, whatever path left: a straggler thread the join gave
    # up on still holds the pool's address in its block and writes its
    # completion into it when its view returns -- into freed memory, had
    # the pool been destroyed at its last use above (m0serve pins its own
    # the same way at the end of `_serve_offloaded`). Found by review.
    _ = pool.capacity
    _ = threads.count


def _wants_pool(config: AppConfig) -> Bool:
    """Whether `M0_BLOCKING_THREADS` puts a pool behind each loop."""
    return config.blocking_threads > 0


def _start_pool[H: AppHandler](
    mut pool: OffloadPool, mut threads: MojoPool, ctx: HostContext
) raises:
    """Start one loop's pool lane and wait for every thread's handler
    (docstring, 9a). The caller owns `pool` and `threads`: the threads hold
    the pool's address, so neither may move once this has run."""
    pool.set_lane_gil_free(0)
    # The context every pool thread's `make` reads, in memory that
    # outlives this frame: a thread abandoned at the join may outlive
    # `main`, as the producer may.
    var owned = unsafe_alloc[HostContext](count=1)
    owned.unsafe_write(ctx.copy())
    try:
        threads.start[PoolLane[H]](pool.addr(), user=Int(owned))
    except e:
        # The system would not start every thread (a process or thread
        # limit). Those that started are stopped and joined, and this is a
        # refusal like a `make` that raises: exit 1 would be respawned by
        # the supervisor, into the same limit.
        _ = threads.stop_and_join(pool, JOIN_TIMEOUT_NS)
        print(
            "host: " + String(e) + "; this configuration is refused",
            file=stderr,
        )
        process_exit(EX_CONFIG)
    # Every thread has its handler, or one of them could not build it:
    # then this is the refusal the loop's own `make` gets, before the
    # server takes a connection, never a pool one thread short. Which
    # kind is said, because they are different diagnoses: a raise
    # (named above by `PoolLane.make`) or a build still running at the
    # bound.
    var short = threads.wait_ready(POOL_READY_TIMEOUT_NS)
    if short > 0:
        var raised = threads.raised_before_ready()
        if raised > 0:
            print(
                String(
                    "host: the handler's make raised on ", raised,
                    " pool thread(s), so this configuration is refused",
                ),
                file=stderr,
            )
        else:
            print(
                String(
                    "host: ", short, " pool thread(s) were still building the"
                    " handler ", POOL_READY_TIMEOUT_NS // 1_000_000_000,
                    " s after starting, so this configuration is refused",
                ),
                file=stderr,
            )
        process_exit(EX_CONFIG)
    print(
        String(
            "host: ", ctx.config.blocking_threads,
            " handler thread(s) behind the loop (M0_BLOCKING_THREADS)",
        ),
        file=stderr,
    )


def _run_loop[H: AppHandler](
    listen_fd: Fd,
    mut handler: H,
    config: ServerConfig,
    address: String,
    shutdown_fd: Int,
    bus_read_fd: Int,
    offload_addr: Int,
    accept_share: AcceptShare,
    stop_addr: Int,
) raises:
    """The serve, for both paths: this loop's backend and `run_event_loop`,
    handed a listening descriptor that the loop closes.

    The loop closes it once, as its drain begins (review B26). `serve`
    gives its listener up with `listener^.into_fd()`, which ends it
    without the destructor that would close the number again; a loop
    thread passes its own dup of the listener (`BLK_LISTEN_FD`). Before
    B26 this function borrowed the listener itself, which kept it alive
    for the call -- reading `listener.socket.fd` inline in `serve` had been
    its last use, and Mojo destroyed it there, closing the socket before
    the loop's first `fcntl` (EBADF, measured on 2026-09-17) -- and `serve`
    destroyed it once this returned: a second close of the number, before
    `_join_pool` and the producer's join, when a straggler thread may hold
    it.
    """
    var backend = PlatformBackend()
    run_event_loop(
        listen_fd,
        handler,
        backend,
        config,
        address,
        True,
        shutdown_read_fd=shutdown_fd,
        bus_read_fd=bus_read_fd,
        offload_addr=offload_addr,
        accept_share=accept_share,
        stop_addr=stop_addr,
    )


struct LoopShared(Movable):
    """What every loop thread reads under `M0_THREADS`: made once by the
    spawning thread, in memory that is never freed, because a loop the join
    gave up on may outlive `main`."""

    var ctx: HostContext
    """Loop 0's context; each loop copies it and names itself in `worker`."""
    var server_config: ServerConfig
    var address: String
    var share: AcceptShare
    """Unbound. Each loop binds a COPY to its own index: `AcceptShare`
    carries per-worker counters, and one value shared by N loops is a race."""
    var page_addr: Int
    var stop_addr: Int

    def __init__(
        out self,
        var ctx: HostContext,
        var server_config: ServerConfig,
        var address: String,
        var share: AcceptShare,
        page_addr: Int,
        stop_addr: Int,
    ):
        self.ctx = ctx^
        self.server_config = server_config^
        self.address = address^
        self.share = share^
        self.page_addr = page_addr
        self.stop_addr = stop_addr


def _loop_run[H: AppHandler](block: ThreadBlock) raises:
    """One loop's whole life on its own thread (`M0_THREADS`).

    Steps 7 to 12 of the module docstring, per THREAD instead of per
    process: bind this loop's accept share, build its handler and its pool,
    serve, join the pool. Everything here is this thread's own -- the
    handler and whatever registries it keeps, the pool, the backend, and
    inside `run_event_loop` the `ProvisionPool` a slot indexes -- and
    nothing is shared with a sibling but the page, the bus and the
    listener's description.
    """
    ref shared = Pointer[LoopShared, MutUntrackedOrigin](
        unsafe_from_address=block.get(BLK_USER)
    )[]
    var index = block.get(BLK_INDEX)
    var ctx = shared.ctx.copy()
    ctx.worker = index
    var handler = _make_handler[H](ctx)
    var pooled = _wants_pool(ctx.config)
    var pool = OffloadPool(shared.server_config.max_connections if pooled else 0)
    var threads = MojoPool(ctx.config.blocking_threads if pooled else 0)
    if pooled:
        _start_pool[H](pool, threads, ctx)
    var share = shared.share.copy()
    bind_accept_share(share, index, shared.page_addr)

    # The barrier. No loop takes a connection until EVERY loop has its
    # handler: a `make` that raises on loop 3 is a refusal (78), and a
    # refusal that arrives after loop 0 has answered requests is a server
    # that ran a configuration it then said it would not run.
    block.set(BLK_LOOP_READY, 1)
    while block.get(BLK_LOOP_GO) == 0:
        sleep(0.001)

    _run_loop(
        Fd(c_int(block.get(BLK_LISTEN_FD))),
        handler,
        shared.server_config,
        shared.address,
        block.get(BLK_SHUTDOWN_FD),
        bus_read_fd=block.get(BLK_BUS_FD),
        offload_addr=pool.addr() if pooled else 0,
        accept_share=share,
        stop_addr=shared.stop_addr,
    )

    if pooled:
        var began = Pointer[Int, MutUntrackedOrigin](
            unsafe_from_address=shared.stop_addr
        )[]
        if _join_pool(pool, threads, began) > 0:
            # From a loop thread this ends every loop at once, as in
            # m0serve's threaded mode: by now each loop's own drain has
            # had its whole bound.
            process_exit(0)
    _ = pool.capacity
    _ = threads.count


def _loop_body[H: AppHandler](arg: Int) -> Int:
    """pthread start routine: serve, then report.

    **A loop that dies takes the process.** Under `M0_WORKERS` a worker
    that raises exits 1 and the supervisor forks another; there is no
    supervisor here, and a process that kept serving on the loops it had
    left would be N-1 loops behind a listener N were promised -- with every
    stream the dead loop held open and silent. Exit 1, named, and whatever
    restarts the process (a container runtime, systemd) plays supervisor.
    """
    var block = ThreadBlock(arg)
    try:
        _loop_run[H](block)
    except e:
        print(
            String(
                "host: loop ", block.get(BLK_INDEX), " raised, and a loop"
                " that dies takes the process: ", e,
            ),
            file=stderr,
        )
        process_exit(1)
    # Last act, and load-bearing: `join_within` waits on this slot.
    block.set(BLK_STATUS, STATUS_OK)
    return 0


def _serve_threaded[H: AppHandler, P: Producer](
    config: AppConfig, server_config: ServerConfig
) raises:
    """`serve` under `M0_THREADS=N`: N loops on N threads of this process.

    The order is the prefork one with "fork" struck out. Once, here: the
    listener, the pages, the bus (one channel per LOOP -- fan-out across
    loops rides it exactly as fan-out across workers does), the
    accept-share channels, the signals, the producer. Per thread, in
    `_loop_run`: the handler, the pool, the loop. What has no counterpart:
    `fork_all`, the after-fork placement of the signal install (one
    process has one disposition, so it is armed before the threads exist
    and the ONE pipe is fanned out to a pipe per loop, since a loop never
    drains its shutdown pipe and N loops cannot share one), and
    `exit_worker` -- nothing here was forked, so `main` returns.
    """
    var loops = config.threads
    var listener = ListenConfig(secure=server_config.tls.on()).listen(config.address())
    var pieces = _prefork_pieces[H](loops)
    var shutdown_fd = install_shutdown_signals()
    if shutdown_fd < 0:
        raise Error("host: the shutdown signals could not be installed, and nothing else stops the loops")

    var ctx = HostContext(
        0, loops, server_config.max_connections, pieces.app_page,
        pieces.host_page.addr(0), pieces.bus.copy(), config.copy(), threaded=True,
    )
    var producer = ProducerThread()
    var shared = unsafe_alloc[LoopShared](count=1)
    shared.unsafe_write(
        LoopShared(
            ctx.copy(), server_config.copy(), config.address(),
            pieces.share.copy(), pieces.host_page.addr(0), producer.stop_addr(),
        )
    )

    var fanout = ShutdownFanout(loops)
    var set = ThreadSet(loops)
    var body = _loop_body[H]
    var body_addr = Pointer(to=body).unsafe_bitcast[Int]()[]
    for i in range(loops):
        var block = set.block(i)
        # One description, N dups: a loop closes its listener as it shuts
        # down, and a dup makes that a per-thread close.
        block.set(BLK_LISTEN_FD, dup_fd(Int(listener.socket.fd.value)))
        block.set(BLK_SHUTDOWN_FD, fanout.read_fd(i))
        block.set(BLK_BUS_FD, pieces.bus.read_fd(i))
        block.set(BLK_USER, Int(shared))
        set.spawn(i, body_addr)

    # Every loop has its handler (a raising `make` has already left with
    # 78, from its own thread, which ends the process). No bound, as the
    # prefork `make` has none.
    var ready = 0
    while ready < loops:
        ready = 0
        for i in range(loops):
            ready += set.block(i).get(BLK_LOOP_READY)
        if ready < loops:
            sleep(0.001)
    if P.wanted(ctx):
        _start_producer_or_refuse[P](producer, ctx)
    for i in range(loops):
        set.block(i).set(BLK_LOOP_GO, 1)
    print(String("host: ", loops, " loops on ", loops, " threads (M0_THREADS)"), file=stderr)

    # The coordinator: asleep until the signal handler writes its byte.
    _ = read_one_byte_blocking(shutdown_fd)
    fanout.notify_all()
    var lost = set.join_within(
        JOIN_TIMEOUT_NS + POOL_JOIN_FLOOR_NS + LOOP_JOIN_SLACK_NS
    )
    if lost > 0:
        print(
            String(
                "host: ", lost, " loop(s) still running past the drain's"
                " bound; exiting without them",
            ),
            file=stderr,
        )
    if producer.stop_and_join(JOIN_TIMEOUT_NS) > 0:
        _abandoned_step_note()
        process_exit(1 if lost > 0 else 0)
    if lost > 0:
        process_exit(1)
    _ = listener.socket.fd.value
    _ = pieces.host_page.addr(0)


def _join_pool(mut pool: OffloadPool, mut threads: MojoPool, began: Int) raises -> Int:
    """Pill and join one loop's pool within what the drain left of the
    bound; how many threads were left inside the application, named."""
    _ = threads.stop_and_join(pool, _left_of_bound(began))
    var stuck = threads.stragglers
    if stuck > 0:
        print(
            String(
                "host: ", stuck, " handler thread(s) still inside the"
                " application ", JOIN_TIMEOUT_NS // 1_000_000_000,
                " s after the drain began; exiting without them",
            ),
            file=stderr,
        )
    return stuck


def _abandoned_step_note():
    """Name a producer the join left inside a step (module docstring, 12).
    Both paths print it; each decides its own exit."""
    print(
        String(
            "host: abandoned a producer step still running ",
            JOIN_TIMEOUT_NS // 1_000_000_000,
            " s after the drain; exiting without it",
        ),
        file=stderr,
    )


def _left_of_bound(began: Int) -> Int:
    """What remains of `JOIN_TIMEOUT_NS` counted from `began` (a
    `perf_counter_ns` stamp; 0 means never stamped and the whole bound
    applies), never less than `POOL_JOIN_FLOOR_NS`."""
    if began == 0:
        return JOIN_TIMEOUT_NS
    var left = began + JOIN_TIMEOUT_NS - perf_counter_ns()
    if left < POOL_JOIN_FLOOR_NS:
        return POOL_JOIN_FLOOR_NS
    return left
