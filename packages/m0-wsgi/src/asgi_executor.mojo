"""The asyncio executor: one Python thread per event loop, real
await-concurrency for ASGI applications.

The buffered bridge (Phase 1) runs one ASGI request at a time to
completion, so an app that awaits a database holds its handler exactly as
a blocking WSGI view does, and concurrency comes from workers or pool
threads. This file is Phase 2: the same `OffloadPool` the blocking pool
speaks — the loop parks a request and submits its slot as one datagram —
but the receiver is a single thread running the shim's persistent asyncio
loop. `loop.add_reader` on the submit fd turns each slot into a task, so
thousands of requests overlap wherever the application awaits (uvicorn's
shape), and each completion answers through `put_response`/`complete`,
which any producer holding the pool's address may drive. The event loop
gains no code and no Python; its slot invariants (sweeps skip offloaded
slots, a disconnect leaves the provision borrowed until the completion)
already cover a response that arrives later from *anywhere*.

The structure deliberately mirrors `blocking_pool.mojo` — a `ThreadSet(1)`
against an `OffloadPool`, `PyGILState_Ensure` once for the thread's life,
serve split from the pthread body so every `PythonObject` dies inside the
attached region — because that file's discipline is proven. What differs
is the pump: instead of detach → block in `recv` → attach → run one job,
this thread parks *attached* inside `run_until_complete`, which is where
CPython itself releases the GIL (the selector's `Py_BEGIN_ALLOW_THREADS`),
so on a GIL build the detached Mojo loop and this thread interleave and on
a free-threaded build they simply run. Every Python object — namespace,
loop, queue, tasks, scopes — is touched by exactly one thread, so the
measured shared-object cliff (docs/WSGI_VS_ASGI.md §5) is avoided
structurally, not carefully.

Streaming is still refused here (the Phase-1 watchdog rides along in
`_serve_one_buffered`): Phase 3 is the chunk transport, not this file.
"""

from std.ffi import c_int
from std.python import Python, PythonObject
from std.python.bindings import PythonModuleBuilder
from std.sys import stderr
from std.format import Writable, Writer
from std.time import perf_counter_ns, sleep

from std.collections import Optional

from m0_server.accept_share import AcceptShare, app_begin, app_round
from m0_server.broadcast import encode_bus_frame
from m0_server.c.fcntl import set_nonblocking
from m0_server.c.fd import Fd
from m0_server.header import Headers, Header, HeaderKey
from m0_server.http import HTTPResponse
from m0_server.http.common_response import InternalError
from m0_server.offload import (
    OffloadPool, stream_gen_seed, COMPLETE_BATCH_MAX, ns_left, stop_deadline,
)
from m0_server.event_loop import (
    LoopState,
    prepare_loop,
    run_pass_once,
    service_direct_completions,
    _deliver_bus_frames,
    _run_shutdown,
    _shutdown_begin,
    _shutdown_drain_step,
    _shutdown_finish,
)
from m0_server.server_config import ServerConfig
from m0_server.event_loop_backend import EventLoopBackend
from m0_server.websocket import (
    websocket_upgrade, encode_ws_frame,
    WS_OP_TEXT, WS_OP_BINARY,
)
from m0_server.c.platform import PlatformBackend
from m0_server.c.process import process_exit
from m0_http import BLK_QOS, request_qos_class, QOS_CLASS_USER_INITIATED

from m0_http.sse.format import NO_EVENT_ID

from m0_http import (
    ThreadSet, ThreadBlock, BLK_INDEX, BLK_USER, BLK_STATUS,
    STATUS_OK, STATUS_RAISED, STATUS_NEVER_RAN,
)

from .app import WSGIApp
from .blocking_pool import BLK_POOL
from .pg_listen import _poll_two
from m0_http.mojo_pool import BLK_READY
from m0_http import BLK_LANE
from .cli import ServeOptions, EXIT_STARTUP
from .handler import (
    WSGIHandler, asgi_stream_url, ws_close_frame, _send_disconnect_tag,
)
from .response import build_asgi_response
from .thread_handler import ThreadContext


comptime READY_STOPPED = -1
"""`AsgiExecutor.wait_ready`'s answer when a stop arrived on the shutdown
pipe before every executor was ready."""

comptime _HAND_OVER_TRIES = 3
"""Inverted mode: how many times a frame the full chunk channel refused is
offered again, each after the channel's frames were handed to the loop's
handler (`ExecutorPort._place_frame`). On one thread nothing else writes the
channel, so the first retry goes into an empty one; the rest are for a
datagram the kernel refused for a moment, not for a channel refilling."""


struct AsgiExecutor(Movable):
    """One executor thread against one loop's `OffloadPool`.

        var pool = OffloadPool(config.max_connections)
        var executor = AsgiExecutor()
        executor.start(pool.addr(), opts_addr)
        run_event_loop(..., offload_addr=pool.addr())   # DetachingBackend
        executor.stop_and_join(pool)                     # detached, see below

    `stop_and_join` sends exactly one poison pill, because there is
    exactly one receiver — the same count-is-structural rule as
    `BlockingPool.stop_and_join`, degenerate at N=1.
    """

    var _set: ThreadSet
    var _started: Bool
    var _lanes: List[Int]
    """Each executor thread's submit lane, so `stop_and_join` poisons the
    channel that thread is actually parked on. One entry for the unmounted
    server; one per ASGI mount otherwise."""
    var stragglers: Int
    """Executors `stop_and_join` gave up waiting for — still inside the
    application when its budget ran out, left running and unjoined."""

    def __init__(out self, count: Int = 1):
        self._set = ThreadSet(count if count > 0 else 1)
        self._started = False
        self._lanes = List[Int]()
        self.stragglers = 0

    def start(
        mut self, pool_addr: Int, user: Int, var lanes: List[Int],
        qos: Bool = False,
    ) raises:
        """Spawn one executor thread per lane in `lanes`.

        `user` is the `ServeOptions` address. A lane is the submit channel
        that executor reads and the mount it serves — under `--mount` a
        sync application's pool threads are parked on other lanes at the
        same time, and a job must reach the worker that can actually run
        it. `[-1]` is the unmounted server: one executor, the base
        channels. Each executor owns its own bridge, asyncio loop,
        lifespan and drain-ack fd; they share only the chunk channel,
        whose datagrams are slot-addressed.
        """
        var body = _executor_body
        var body_addr = Pointer(to=body).unsafe_bitcast[Int]()[]
        if len(lanes) == 0:
            lanes.append(-1)
        self._lanes = lanes^
        for i in range(len(self._lanes)):
            var block = self._set.block(i)
            block.set(BLK_USER, user)
            block.set(BLK_POOL, pool_addr)
            block.set(BLK_LANE, self._lanes[i])
            block.set(BLK_QOS, 1 if qos else 0)
            self._set.spawn(i, body_addr)
        self._started = True

    def wait_ready(self, shutdown_fd: Int = -1) -> Int:
        """How many executors ended without serving: their application could
        not be built -- an import error, or a lifespan startup that failed.
        `READY_STOPPED` if a stop arrived on `shutdown_fd` first.

        Waits until every executor has either set `BLK_READY` (its
        application is built, its lifespan startup complete and its submit
        reader armed) or ended. The caller prints the banner only after
        this returns 0, so "ready" means ready, as it does for a pool or
        the inline loop, whose handler runs the lifespan on the main thread
        before either. Before this, a lifespan startup that failed left the
        server accepting with nothing to answer: requests hung, the health
        path said 200, and SIGTERM exited 0.

        No deadline: a lifespan startup may run migrations for minutes, and
        uvicorn waits for it too. What ends a startup that never finishes
        is the shutdown pipe, which the signals were armed to write before
        this: polled rather than slept on, because the loop that would
        read it has not started, and CPython's own SIGINT handler, which
        the arming replaced, only sets a flag for a main thread that runs
        no Python here. The byte is left in the pipe.

        DETACHED for the wait, exactly as `stop_and_join`: the caller is
        attached, and every executor needs the GIL to run its startup.
        """
        if not self._started:
            return 0
        ref cpy = Python().cpython()
        var ts = cpy.PyEval_SaveThread()
        var failed = 0
        var stopped = False
        for i in range(len(self._lanes)):
            var block = self._set.block(i)
            while (
                not stopped
                and block.get(BLK_READY) == 0
                and self._set.status(i) == STATUS_NEVER_RAN
            ):
                # One millisecond, as a sleep would be; with no pipe (-1)
                # poll waits on nothing and is exactly that sleep.
                stopped = _poll_two(shutdown_fd, -1, 1)[0]
            if stopped:
                break
            if block.get(BLK_READY) == 0:
                failed += 1
        cpy.PyEval_RestoreThread(ts)
        return READY_STOPPED if stopped else failed

    def stop_and_join(mut self, mut pool: OffloadPool, timeout_ns: Int = -1) raises -> Int:
        """One pill per executor, each on ITS OWN lane, then join.

        Returns the count of threads that did not end cleanly. With
        `timeout_ns >= 0` the join is bounded, as `BlockingPool`'s is: an
        executor whose loop never comes back (a task awaiting a chunk credit
        that will never arrive, docs/notes/the-soak-record.md) is counted in
        `stragglers` and left behind rather than waited for forever.

        BLOCKS — detach from the interpreter around it, exactly as with
        `BlockingPool.stop_and_join`: an executor must attach-and-run to
        drain its in-flight tasks, and it cannot while the joiner holds a
        thread state and sleeps in `pthread_join`.

        **The lanes are load-bearing.** Under `--mount` each executor
        sleeps on its own mount's submit channel, and a pill sent to lane
        0 goes to the pool threads instead — `next_job` has no timeout, so
        the executor never wakes and this join hangs forever rather than
        failing. That is exactly what a mounted server's SIGTERM did
        before the pills named their lanes.

        An executor never registers, so its pill rides the lane socket
        behind any inbound WebSocket messages there, and `stop` waits for
        room; the pills and the join share one deadline (`stop_deadline`).
        """
        if not self._started:
            return 0
        var deadline = stop_deadline(timeout_ns)
        for i in range(len(self._lanes)):
            var lane = self._lanes[i]
            pool.stop(1, lane if lane > 0 else 0, deadline)
        if timeout_ns >= 0:
            self.stragglers = self._set.join_within(ns_left(deadline))
        else:
            self._set.join_all()
        var failed = 0
        for i in range(len(self._lanes)):
            if self._set.status(i) != STATUS_OK:
                failed += 1
        return failed


def _executor_serve(block: ThreadBlock) raises:
    """The executor thread's whole life, inside its attached region.

    Separate from `_executor_body` so the handler — and every
    `PythonObject` it owns, the asyncio loop included — is destroyed when
    this scope ends, before the thread state is released.
    """
    ref pool = Pointer[OffloadPool, MutUntrackedOrigin](
        unsafe_from_address=block.get(BLK_POOL)
    )[]
    var opts = Pointer[ServeOptions, MutUntrackedOrigin](
        unsafe_from_address=block.get(BLK_USER)
    )
    var lane = block.get(BLK_LANE)
    if block.get(BLK_QOS) == 1:
        _ = request_qos_class(QOS_CLASS_USER_INITIATED)

    # This thread's own app, and THE lifespan for this loop: the module was
    # imported before this thread existed, so this is a sys.modules hit
    # plus a fresh shim namespace — the same economics as a pool thread's
    # handler. The event loop's fallback handler was built with
    # `lifespan=False`, so exactly one lifespan runs per event loop.
    #
    # Under `--mount` this builds ONLY the mount on this executor's lane
    # (`only_mount`), for the reason a pool thread does: the sync mounts'
    # applications belong to the pool threads, and building them here would
    # run their lifespans a second time. `thread_index` stays -1 either way
    # — one executor is not a pool, and stamping `x-thread: 0` on every
    # response would claim it is.
    #
    # `owns_streams=False`, as a pool thread's: this loop's streams are its
    # OWN handler's, the outboxes the chunk channel feeds, and nothing
    # drains this one's, so sized by the count they were about 200 B a
    # slot for nothing (#682). The inverted shape's handler IS the loop's
    # (`serve_inverted`) and keeps them.
    var handler = WSGIHandler.build(
        opts[],
        multiprocess=opts[].workers > 1,
        multithread=False,
        lifespan=True,
        only_mount=lane,
        owns_streams=False,
    ) if len(opts[].mount_prefixes) > 0 else WSGIHandler.for_options(
        WSGIApp(
            opts[].module,
            server_name=opts[].host,
            server_port=String(opts[].port),
            attribute=opts[].attribute,
            multiprocess=opts[].workers > 1,
            multithread=False,
            protocol="asgi",
            lifespan=True,
            secure=opts[].tls.on(),
        ),
        opts[],
        owns_streams=False,
    )

    # The executor's side of the pump, as a Python type the shim calls
    # into (`_port.dispatch`, `_port.flush`); the loop below is entered
    # ONCE. The type is built here rather than at import so each executor
    # thread (one per ASGI mount) gets its own, bound to its own pool
    # address and handler; the module object only has to outlive the
    # instance, and it does -- both are locals of this frame.
    var native = _ensure_port_type()
    var state = ExecutorState(lane, pool.capacity, pool.job_entries())
    # Addresses the way `OffloadPool.addr` takes its own: a Pointer to the
    # value, read back through a Pointer to that pointer.
    var handler_ptr = Pointer(to=handler)
    var state_ptr = Pointer(to=state)
    var port_obj = PythonObject(
        alloc=ExecutorPort(
            block.get(BLK_POOL),
            Pointer(to=handler_ptr).unsafe_bitcast[Int]()[],
            Pointer(to=state_ptr).unsafe_bitcast[Int]()[],
            lane,
        )
    )
    # The port goes in before the submit reader exists: from
    # `executor_init` on, a readable submit channel produces events.
    handler.apps[0]._bridge.set_port(port_obj)

    # The shim's loop reads the submit channel itself from here on. The fd
    # must be non-blocking: `add_reader` fires level-ish per readability,
    # and the drain-until-EAGAIN read inside the shim must never park the
    # whole loop in a blocking `read`. The ack fd (streaming credit) was
    # made non-blocking by `enable_stream_channel`, in the wiring, before
    # this thread existed.
    set_nonblocking(Fd(c_int(pool.submit_read_fd(lane))))
    if lane >= 0:
        set_nonblocking(Fd(c_int(pool.ack_read_fd(lane))))
    handler.apps[0]._bridge.executor_init(
        pool.submit_read_fd(lane), pool.ack_read_fd(lane)
    )
    # Built, its lifespan started and its reader armed: what
    # `AsgiExecutor.wait_ready` waits for before the server says it serves.
    # A raise anywhere above never gets here, and the thread ends
    # `STATUS_RAISED` instead.
    block.set(BLK_READY, 1)

    # Parked attached, inside the loop's selector -- which is where CPython
    # releases the GIL -- for the thread's whole life; every event is
    # handled by the port from inside the loop. Returns after the pill,
    # once the shim has run the in-flight tasks to completion and stopped
    # the loop.
    handler.apps[0]._bridge.run_forever()
    # Anything parked after the last scheduled flush, then lifespan
    # shutdown and the destructors, in this scope.
    _flush_completions(pool, state.pending_done)
    handler.shutdown()
    _ = native
    _ = port_obj



def _ensure_port_type() raises -> PythonObject:
    """Build the `m0native` module and the `ExecutorPort` Python type, ONCE
    per process.

    The stdlib keeps one Python type object per Mojo type for the whole
    process and refuses a second ("Error building multiple Python type
    objects bound to Mojo type ..."), and there is one executor thread per
    ASGI mount and per `--threads` loop, each of which arrives here. The
    first to arrive builds; every later one hits that refusal and simply
    goes on -- `PythonObject(alloc=ExecutorPort(...))` finds the type in
    the same registry. Both run attached, so the registration is complete
    before a second thread can see it. Any other error is real and is
    raised. Returns the module (an empty `PythonObject` when this thread
    did not build it); the caller keeps it alive beside the port.
    """
    try:
        var builder = PythonModuleBuilder("m0native")
        _ = builder.add_type[ExecutorPort]("ExecutorPort").def_method[
            ExecutorPort.dispatch
        ]("dispatch").def_method[ExecutorPort.flush]("flush").def_method[
            ExecutorPort.flush_round
        ]("flush_round").def_method[ExecutorPort.flush_behind](
            "flush_behind"
        ).def_method[ExecutorPort.marks]("marks").def_method[
            ExecutorPort.queued
        ]("queued").def_method[
            ExecutorPort.drain_step
        ]("drain_step").def_method[ExecutorPort.drain_finish]("drain_finish").def_method[
            ExecutorPort.pass_
        ]("pass_")
        return builder.finalize()
    except e:
        if "multiple Python type objects" not in String(e):
            raise e
        return PythonObject(None)


struct ExecutorState(Movable):
    """The executor's per-slot tables, owned by `_executor_serve`'s frame
    and reached by the port by address.

    Kept OUT of `ExecutorPort` on purpose: `PythonModuleBuilder.add_type`
    wraps `__repr__` through a `Writable` the compiler DERIVES from the
    fields — an explicit `write_to` on the type does not stop it — and the
    derivation recurses into every field's element type: a
    `List[Optional[HTTPResponse]]` fails on `HTTPResponse` itself, whose
    `ResponseCookieJar` holds a `Dict` that is not `Writable` (probed on
    1.0.0 when `OwningList` was retired; the container was never the
    obstacle). Four integers can. Per JOB in flight, in the pool's job
    entries (`OffloadPool.job_entry`): what `after_response` needs after
    the request itself has crossed into Python, and the ready 101 held for
    a WebSocket handshake until the application's `websocket.accept` comes
    back -- read only between the job's `take_request` and its one
    `put_response`, the time the entry is the job's, so at most
    `OFFLOAD_MAX_INFLIGHT` of them, not one a slot (#682). Per slot: each
    stream's generation and whether it lost a frame, which outlive the job
    (a stream's frames follow its head). And the completions parked since
    the last flush. Only ever touched by this thread.

    **Never pass it to a function as a `mut` argument; resolve it by address
    in the frame that uses it.** A `mut` argument is exclusive for the
    call, so the compiler may pass this struct BY VALUE and store the
    callee's copy back when it returns, and on 1.1.0 it does. The port is
    re-entered from inside its own calls, and what the inner call writes
    goes to the struct by address, so a store-back erases it. Twice:
    `_flush_inverted` took this struct that way, its pass read the shutdown
    pipe and began the drain through `_pass_with`, and the store-back reset
    `stopping` and `drain_start` -- an inverted server that never exited
    on SIGTERM (CI, macOS, about 2 in 100; SPEC L8); and `dispatch_job`
    did, and a task an eager task factory started inside its spawn parked
    its response through `_dispatch`, which the store-back erased -- every
    request answered in its first step went unanswered, on the pump as
    well (SPEC L30).
    """

    var methods: List[String]
    """Per job entry: the request's method, for `after_response` and HEAD."""
    var paths: List[String]
    """Per job entry: the request's path, for `after_response`."""
    var pending_101: List[Optional[HTTPResponse]]
    """Per job entry: the 101 held until the application accepts, or None.
    Cleared where a job completes, so an entry carries none to the next."""
    var gens: List[Int]
    var lost: List[Bool]
    """Per slot: this stream lost a frame the chunk channel would not take,
    and has been torn down. Every later frame of it is pointless — and
    expensive, because `_send_chunk_frame` waits ~5 s before giving up —
    so they are skipped rather than retried one by one. Cleared where a
    slot starts a new stream, which is the only place it can be true of
    the previous one."""

    var next_gen: Int
    var pending_done: List[Int]
    var stopping: Bool
    var drain_start: Int
    """When the graceful drain began, `perf_counter_ns`. Inverted mode
    only: the drain is stepped from the asyncio loop there rather than run
    to completion inside one callback, so its deadline has to outlive the
    call that started it. 0 until `_shutdown_begin` has run."""
    var in_pass: Bool
    """Inverted mode only: loop work this port runs is on the stack -- a
    pass, a drain step, or a flush answering its completions.

    None of them is run inside another (`ExecutorPort._refuse_nested_pass`,
    SPEC L32). The backend keeps ONE event buffer, and the outer pass is
    still walking it by index: a wait inside overwrote the events it had
    not reached yet -- a new connection's accept, or a keep-alive request
    that epoll reports once -- and the pass inside accepts connections, so
    an event the outer pass still holds could name a descriptor that now
    belongs to a new connection. Here, in the state the port reaches by
    address, because the port and the backend are copied into each call
    and stored back: a flag on either would be invisible to the nested
    call, and the outer copy-back would erase what it wrote."""
    var nested_named: Bool
    """Whether a refused nested pass has been named in the log (once)."""
    var app_marked: Bool
    """Accept sharing's stamp is on the shared page: requests were handed to
    the application and the asyncio loop has not come round behind their
    first step (`dispatch_job`, `ExecutorPort.flush_round`)."""

    def __init__(out self, lane: Int, capacity: Int, jobs: Int):
        """`capacity` slots, and `jobs` job entries: the pool's
        `job_entries()`, which is where that count is decided. Required, so
        no second copy of the pool's sizing rule can drift from it; an entry
        past these tables' end would stop the process at `List`'s bounds
        assertion."""
        self.methods = List[String](length=jobs, fill=String(""))
        self.paths = List[String](length=jobs, fill=String(""))
        self.pending_101 = List[Optional[HTTPResponse]](capacity=jobs)
        for _ in range(jobs):
            self.pending_101.append(None)
        self.gens = List[Int](length=capacity, fill=0)
        self.lost = List[Bool](length=capacity, fill=False)
        # This executor's generations are disjoint from every other
        # producer's by construction (`stream_gen_seed`).
        self.next_gen = stream_gen_seed(lane + 1)
        self.pending_done = List[Int](capacity=COMPLETE_BATCH_MAX)
        self.stopping = False
        self.drain_start = 0
        self.in_pass = False
        self.nested_named = False
        self.app_marked = False


struct ExecutorPort(Movable, Writable):
    """The executor's side of the pump, as a Python type Python calls INTO.

    Built by `PythonModuleBuilder` inside the interpreter this binary
    embeds -- no shared library, no `PyInit_`, no ctypes; a call costs
    ~70 ns -- and handed to the shim as `_port`. Every event the shim used
    to queue for a Mojo pass (`('job', slot)`, `('done', ...)`,
    `stream_*`, `ws_*`) is now `_port.dispatch(ev)`, handled at once on
    this thread inside the loop iteration that produced it, and the loop
    never stops: the executor thread parks in ONE `run_forever` for its
    whole life instead of a `run_until_complete` per pass (38 us on
    stdlib asyncio, 64 on uvloop -- the shape uvloop is built not to
    pay). Completions park as before and are poked to the loop once per
    loop iteration by `flush`, which the shim schedules with `call_soon`
    on the first event of an iteration -- batching without a batch
    buffer, uvicorn's write-coalescing shape.

    Runs attached, on the executor thread, with the GIL held -- exactly
    where the pass used to run -- so every rule of that code holds
    unchanged: a send that may block detaches first (`_send_chunk_frame`,
    `_flush_completions`), a begin frame goes out before its head is
    queued, and every non-begin chunk frame is preceded by a flush of the
    queued completions. Holds the loop's `OffloadPool` and this thread's
    handler by ADDRESS: both are locals of `_executor_serve`, alive for
    as long as `run_forever` runs.
    """

    var pool_addr: Int
    var handler_addr: Int
    var state_addr: Int
    var lane: Int
    var loop_addr: Int
    """Inverted mode only: the `LoopState` this port drives, by address."""
    var backend_addr: Int
    """Inverted mode only: the platform backend (`KqueueBackend` on macOS,
    `EpollBackend` on Linux — never a `DetachingBackend`, there is nothing
    to detach from when the wait is `wait(0)`), by address."""
    var inverted: Int
    """1 when this port drives the event loop itself (`M0_INVERTED`), 0 on
    the pump. An Int, not a Bool: the bound type's fields must be ones the
    compiler can derive a `Writable` for."""

    def __init__(
        out self, pool_addr: Int, handler_addr: Int, state_addr: Int, lane: Int,
        loop_addr: Int = 0, backend_addr: Int = 0, inverted: Int = 0,
    ):
        self.pool_addr = pool_addr
        self.handler_addr = handler_addr
        self.state_addr = state_addr
        self.lane = lane
        self.loop_addr = loop_addr
        self.backend_addr = backend_addr
        self.inverted = inverted

    def write_to[W: Writer, //](self, mut writer: W):
        writer.write("ExecutorPort(lane=", self.lane, ", inverted=", self.inverted, ")")

    @staticmethod
    def pass_(py_self: PythonObject) raises -> PythonObject:
        """`_port.pass_()`: one non-blocking pass of the event loop, on this
        thread. Inverted mode only. 1 once the shutdown pipe has fired and
        the drain has begun, 2 when requests it handed over still owe their
        first step (`_turn_owed`), else 0."""
        var port = py_self.downcast_value_ptr[ExecutorPort]()
        if port[]._pass():
            return PythonObject(1)
        return PythonObject(2 if port[]._turn_owed() else 0)

    def _turn_owed(self) -> Bool:
        """Accept sharing waits to see the asyncio loop come round behind
        requests this loop handed over. Inverted mode only."""
        return Pointer[LoopState, MutUntrackedOrigin](
            unsafe_from_address=self.loop_addr
        )[].accept_share.turn_owed

    def _pass(mut self) raises -> Bool:
        return self._pass_with[PlatformBackend]()

    def _pass_with[B: EventLoopBackend](mut self) raises -> Bool:
        ref handler = Pointer[WSGIHandler, MutUntrackedOrigin](
            unsafe_from_address=self.handler_addr
        )[]
        ref st = Pointer[LoopState, MutUntrackedOrigin](
            unsafe_from_address=self.loop_addr
        )[]
        ref xs = Pointer[ExecutorState, MutUntrackedOrigin](
            unsafe_from_address=self.state_addr
        )[]
        ref backend = Pointer[B, MutUntrackedOrigin](
            unsafe_from_address=self.backend_addr
        )[]
        if xs.stopping:
            return True
        if xs.in_pass:
            self._refuse_nested_pass()
            return False
        xs.in_pass = True
        var shutdown: Bool
        try:
            shutdown = run_pass_once(handler, backend, st)
        except e:
            xs.in_pass = False
            raise e
        xs.in_pass = False
        if shutdown:
            # BEGIN the drain only. Running it to completion here -- which
            # is what this did until 2026-09-08 -- blocks the asyncio
            # callback it is called from, and the in-flight request tasks
            # live on THAT loop: they cannot be stepped, so nothing
            # finishes, `active_count` never falls, and every one of them
            # is answered when the 5 s budget runs out instead of when it
            # is done. Measured on `/slow?ms=1500`: 5.36 s inverted
            # against the pump's 1.50. The shim now steps
            # `drain_step` from the loop and calls `drain_finish` when it
            # reports the drain over.
            xs.drain_start = _shutdown_begin(handler, backend, st)
            xs.stopping = True
        return shutdown

    @staticmethod
    def drain_step(py_self: PythonObject) raises -> PythonObject:
        """`_port.drain_step()`: ONE non-blocking pass of the graceful
        drain. True once the drain is over -- nothing left in flight, or
        its budget spent. Inverted mode only.

        Non-blocking is the whole point: this runs inside an asyncio
        callback, and the application's own request tasks are on that same
        loop. The shim awaits between calls so they run.
        """
        var port = py_self.downcast_value_ptr[ExecutorPort]()
        return PythonObject(port[]._drain_step())

    def _drain_step(mut self) raises -> Bool:
        return self._drain_step_with[PlatformBackend]()

    def _drain_step_with[B: EventLoopBackend](mut self) raises -> Bool:
        ref handler = Pointer[WSGIHandler, MutUntrackedOrigin](
            unsafe_from_address=self.handler_addr
        )[]
        ref st = Pointer[LoopState, MutUntrackedOrigin](
            unsafe_from_address=self.loop_addr
        )[]
        ref xs = Pointer[ExecutorState, MutUntrackedOrigin](
            unsafe_from_address=self.state_addr
        )[]
        ref backend = Pointer[B, MutUntrackedOrigin](
            unsafe_from_address=self.backend_addr
        )[]
        if xs.in_pass:
            self._refuse_nested_pass()
            return False
        xs.in_pass = True
        var over: Bool
        try:
            over = _shutdown_drain_step(handler, backend, st, xs.drain_start, 0)
        except e:
            xs.in_pass = False
            raise e
        xs.in_pass = False
        return over

    def _refuse_nested_pass(mut self):
        """Loop work asked for while some is on the stack: refused, and
        named once (SPEC L32; `ExecutorState.in_pass` says what it would
        break).

        Nothing in the tree asks for any since `_place_frame` stopped
        running passes. This is what keeps a caller that does -- an
        application running the asyncio loop re-entrantly, a future seam --
        from walking over the batch and the state the outer work holds. A
        refused pass runs once the outer one has returned (the backend's fd
        is still readable, and every caller asks again); a refused flush
        leaves its completions parked for the flush the next dispatch
        arms."""
        ref xs = Pointer[ExecutorState, MutUntrackedOrigin](
            unsafe_from_address=self.state_addr
        )[]
        if not xs.nested_named:
            xs.nested_named = True
            print(
                "inverted executor: a loop pass was asked for inside another"
                " pass and refused; it would have overwritten the events the"
                " outer pass had not reached",
                file=stderr,
            )

    @staticmethod
    def drain_finish(py_self: PythonObject) raises -> PythonObject:
        """`_port.drain_finish()`: the drain's tail -- a farewell to any
        stream that appeared during it, the last submit flush, the accept
        sharing record. Called once, after `drain_step` reports True."""
        var port = py_self.downcast_value_ptr[ExecutorPort]()
        port[]._drain_finish()
        return PythonObject(None)

    def _drain_finish(mut self) raises:
        self._drain_finish_with[PlatformBackend]()

    def _drain_finish_with[B: EventLoopBackend](mut self) raises:
        ref handler = Pointer[WSGIHandler, MutUntrackedOrigin](
            unsafe_from_address=self.handler_addr
        )[]
        ref st = Pointer[LoopState, MutUntrackedOrigin](
            unsafe_from_address=self.loop_addr
        )[]
        ref backend = Pointer[B, MutUntrackedOrigin](
            unsafe_from_address=self.backend_addr
        )[]
        _shutdown_finish(handler, backend, st)

    def _place_frame(mut self, mut pool: OffloadPool, frame: Span[Byte, _]) -> Bool:
        """Place one chunk datagram: `_send_chunk_frame` on the pump; under
        inversion, a full channel is handed to the loop's handler first.

        `_send_chunk_frame` waits DETACHED for the event loop to drain the
        channel, which on the pump is another thread. Inverted, the loop is
        THIS thread, and that wait is a self-deadlock until its 5 s give-up
        — which the ASGI smoke found on its first inverted run as a 237 KB
        stream that stopped mid-body. The shim suspends only on credit, 64 KB
        per stream, and the channel fills long before that (small frames:
        the kernel charges each datagram's overhead as well as its bytes),
        so the producer fills it synchronously.

        This used to run a pass -- drain, write, ack -- and retry. That was
        a pass INSIDE a pass whenever the producer had been called from one,
        which an eager task factory makes the ordinary case: a task's first
        step runs inside the spawn the pass made, and a stream it began
        filled the channel inside the pass that read its request. The wait
        in there overwrote the backend's one event buffer while the outer
        pass was still walking it, so an accept later in the same batch was
        never taken, and on epoll a keep-alive request behind it was never
        read (SPEC L32).

        So a full channel gets only the part of a pass it needs: the frames
        it holds go to the loop's handler (`_deliver_bus_frames`, the pass's
        own drain), and this one goes in behind them. The order is the
        channel's, so a begin frame still reaches the handler before the
        rest of its stream, and before its head, which `_complete_one`
        finishes only after draining the channel itself. The handler takes
        whatever the credit windows let a producer send (a slot's outbox is
        one window), so the hand-over is never refused; what it queued
        reaches the wire in the next pass, the one the flush that every
        dispatch arms runs at the end of this loop iteration. Bounded: a
        frame that will not go into an emptied channel never will.
        """
        if self.inverted == 0:
            return _send_chunk_frame(pool, frame)
        if pool.send_stream_chunk(frame):
            return True
        ref handler = Pointer[WSGIHandler, MutUntrackedOrigin](
            unsafe_from_address=self.handler_addr
        )[]
        ref st = Pointer[LoopState, MutUntrackedOrigin](
            unsafe_from_address=self.loop_addr
        )[]
        for _ in range(_HAND_OVER_TRIES):
            _deliver_bus_frames(handler, st, pool.stream_chunk_read)
            if pool.send_stream_chunk(frame):
                return True
        return False

    def _flush_inverted[B: EventLoopBackend](mut self) raises:
        # A PASS first, then the completions — a streamed response's begin
        # frame rides the chunk channel and is drained by the pass, so a
        # head completed before it would precede its own begin frame, the
        # recycled-slot hazard the streaming rules exist for. On one thread
        # the order is the order of these two calls.
        #
        # The pass may be the one that reads the shutdown pipe, and then it
        # has begun the drain (`_pass_with` records it in the state). Its
        # result is not this function's to act on -- `_flush` reads the
        # state afterwards and the shim starts the drain -- but the state
        # is read HERE, after the pass, by address: taken as a `mut`
        # argument it was a copy from before the pass, stored back over the
        # drain's record (`ExecutorState`'s docstring).
        #
        # Refused WHOLE while loop work is on the stack (SPEC L32), which
        # only an application running the asyncio loop re-entrantly could
        # arrange: the completions write the loop's state as much as a pass
        # does, and the frame below holds it across the call that led here.
        # They stay parked for the flush the next dispatch arms. And the
        # answering is loop work itself, marked like a pass, because a
        # response it finishes can start the request pipelined behind it.
        if Pointer[ExecutorState, MutUntrackedOrigin](
            unsafe_from_address=self.state_addr
        )[].in_pass:
            self._refuse_nested_pass()
            return
        _ = self._pass_with[B]()
        ref st = Pointer[ExecutorState, MutUntrackedOrigin](
            unsafe_from_address=self.state_addr
        )[]
        if len(st.pending_done) == 0:
            return
        ref handler = Pointer[WSGIHandler, MutUntrackedOrigin](
            unsafe_from_address=self.handler_addr
        )[]
        ref loop = Pointer[LoopState, MutUntrackedOrigin](
            unsafe_from_address=self.loop_addr
        )[]
        ref backend = Pointer[B, MutUntrackedOrigin](
            unsafe_from_address=self.backend_addr
        )[]
        var slots = st.pending_done.copy()
        st.pending_done.clear()
        st.in_pass = True
        service_direct_completions(handler, backend, loop, slots)
        st.in_pass = False
        # A response finished here re-arms its connection's reads, and
        # under TLS the request pipelined behind it may already be inside
        # the `SSL`, owed a read that raises no readiness: without a pass
        # now it waited for the 1 Hz tick (`smoke-tls-gateway`'s echo).
        if loop.tls.owes_reads():
            _ = self._pass_with[B]()

    @staticmethod
    def dispatch(py_self: PythonObject, ev: PythonObject) raises -> PythonObject:
        """`_port.dispatch(ev)`: handle one event now. True after the pill."""
        var port = py_self.downcast_value_ptr[ExecutorPort]()
        return PythonObject(port[]._dispatch(ev))

    @staticmethod
    def flush(py_self: PythonObject) raises -> PythonObject:
        """`_port.flush()`: poke the loop for every completion parked since
        the last flush -- once per loop iteration, scheduled by the shim.
        Inverted mode only: 1 once the drain has begun, and the shim starts
        its half of the drain on it; 2 when the pass inside handed over
        requests whose first step is still owed, and the shim then queues a
        flush behind them. 0 otherwise."""
        var port = py_self.downcast_value_ptr[ExecutorPort]()
        if port[].inverted != 0:
            # Queued behind every request handed over before it, or the shim
            # calls `flush_behind`.
            Pointer[LoopState, MutUntrackedOrigin](
                unsafe_from_address=port[].loop_addr
            )[].accept_share.turn_over()
        return port[]._flush_code()

    @staticmethod
    def flush_behind(py_self: PythonObject) raises -> PythonObject:
        """`_port.flush_behind()`: `flush`, when a pass handed requests over
        after this flush was queued. They have not run, so the turn stays
        owed."""
        var port = py_self.downcast_value_ptr[ExecutorPort]()
        return port[]._flush_code()

    def _flush_code(mut self) raises -> PythonObject:
        if self._flush():
            return PythonObject(1)
        return PythonObject(2 if self.inverted != 0 and self._turn_owed() else 0)

    @staticmethod
    def queued(py_self: PythonObject) raises -> PythonObject:
        """`_port.queued()`: the bytes sent on the chunk channel that the
        loop has not read, which the shim keeps under
        `_ASGI_CHANNEL_WINDOW`."""
        var port = py_self.downcast_value_ptr[ExecutorPort]()
        return PythonObject(
            Pointer[OffloadPool, MutUntrackedOrigin](
                unsafe_from_address=port[].pool_addr
            )[].chunk_bytes_queued()
        )

    @staticmethod
    def marks(py_self: PythonObject) raises -> PythonObject:
        """`_port.marks()`: whether this executor stamps accept sharing's
        page, so the shim counts the first steps it hands its loop. False
        with one worker, and the shim then does nothing for it."""
        var port = py_self.downcast_value_ptr[ExecutorPort]()
        return PythonObject(
            Pointer[OffloadPool, MutUntrackedOrigin](
                unsafe_from_address=port[].pool_addr
            )[].app_line != 0
        )

    @staticmethod
    def flush_round(py_self: PythonObject, owed: PythonObject) raises -> PythonObject:
        """`_port.flush_round(owed)`: `flush`, for a turn of the asyncio
        loop that came round behind first steps it was handed. The stamp is
        cleared, or moved to now when `owed` is 1: more were handed over
        behind this turn and have not run."""
        var port = py_self.downcast_value_ptr[ExecutorPort]()
        port[]._round(Int(py=owed) != 0)
        return PythonObject(port[]._flush())

    def _round(mut self, owed: Bool):
        ref pool = Pointer[OffloadPool, MutUntrackedOrigin](
            unsafe_from_address=self.pool_addr
        )[]
        if pool.app_line == 0:
            return
        app_round(pool.app_line, perf_counter_ns(), owed)
        Pointer[ExecutorState, MutUntrackedOrigin](
            unsafe_from_address=self.state_addr
        )[].app_marked = owed

    def _flush(mut self) -> Bool:
        ref pool = Pointer[OffloadPool, MutUntrackedOrigin](
            unsafe_from_address=self.pool_addr
        )[]
        if self.inverted == 0:
            ref st = Pointer[ExecutorState, MutUntrackedOrigin](
                unsafe_from_address=self.state_addr
            )[]
            _flush_completions(pool, st.pending_done)
            return False
        # Inverted: no datagram; see `_flush_inverted` for the ordering.
        try:
            self._flush_inverted[PlatformBackend]()
        except e:
            print("inverted executor: flush raised: " + String(e), file=stderr)
        # Whether the drain has begun, read by address after everything the
        # flush ran. The pass inside it may be the one that read the
        # shutdown pipe, and that pass closed the listener and stopped
        # watching the pipe: no later pass will see the stop, so unless it
        # is reported here the drain waits for the next backend readiness
        # or the 1 Hz tick, and before the state was read by address it
        # waited for ever (SPEC L8).
        return Pointer[ExecutorState, MutUntrackedOrigin](
            unsafe_from_address=self.state_addr
        )[].stopping

    def _dispatch(mut self, ev: PythonObject) raises -> Bool:
        """One event of the shim's, in the order the pass used to see it.

        ORDER, spelled out, because it is the correctness of the streaming
        seam. A stream's begin frame (`b`/`B`) goes out on the chunk
        channel immediately, and its head completion is parked behind it:
        begin still precedes head by construction. Every NON-begin chunk
        frame (`s`, `e`, `w`, `x`) is preceded by a flush of the parked
        completions, so no chunk can ever overtake the head -- or any
        completion -- it used to follow. A `('job', -1)` is the pill: it
        only sets `stopping` and reports it; the shim finishes the
        in-flight tasks (their events arrive here as they complete) and
        stops the loop.
        """
        ref pool = Pointer[OffloadPool, MutUntrackedOrigin](
            unsafe_from_address=self.pool_addr
        )[]
        ref handler = Pointer[WSGIHandler, MutUntrackedOrigin](
            unsafe_from_address=self.handler_addr
        )[]
        ref st = Pointer[ExecutorState, MutUntrackedOrigin](
            unsafe_from_address=self.state_addr
        )[]
        var kind = String(py=ev[0])
        var slot = Int(py=ev[1])
        if kind == "job":
            return dispatch_job(
                self.pool_addr, self.handler_addr, self.state_addr, self.lane, slot
            )
        elif kind == "done":
            # The head as the application sent it -- an int status and its
            # own (bytes, bytes) list -- read through the C API. `ev[2]` is
            # a call result's item, one of the crossings the bridge
            # documents as leak-free.
            var e = pool.job_entry(slot)
            var method = _job_method(st.methods, e)
            var response: HTTPResponse
            var raised = False
            try:
                response = build_asgi_response(
                    handler.apps[0]._bridge, Int(py=ev[2]), ev[3], ev[4],
                    is_head=method == "HEAD",
                )
            except:
                response = InternalError()
                raised = True
            handler.after_response(method, _job_path(st.paths, e), response)
            # Written here, never through a function: the state is reached by
            # address and is no function's `mut` argument (its docstring). A
            # 101 the job still holds goes with it, so its entry carries none
            # to the next job that takes it.
            if e >= 0:
                st.pending_101[e] = None
            pool.put_response(slot, response^, raised)
            _queue_completion(pool, st.pending_done, slot)
        elif kind == "err":
            print(
                "asgi-executor: request raised: " + String(py=ev[2]),
                file=stderr,
            )
            var e = pool.job_entry(slot)
            var response = InternalError()
            handler.after_response(_job_method(st.methods, e), _job_path(st.paths, e), response)
            if e >= 0:
                st.pending_101[e] = None
            pool.put_response(slot, response^, True)
            _queue_completion(pool, st.pending_done, slot)
        elif kind == "unanswered":
            # The application was told its client had left and ended without
            # a response (SPEC L46). Completed with none parked, the loop
            # closes the connection (`_complete_one`): nothing is sent, so
            # nothing is logged as sent or counted, as under uvicorn.
            var e = pool.job_entry(slot)
            if e >= 0:
                st.pending_101[e] = None
            _queue_completion(pool, st.pending_done, slot)
        elif kind == "stream_start":
            # ORDER IS THE CORRECTNESS HERE. The begin frame goes out on
            # the chunk channel BEFORE the head completion: its send
            # syscall returns before the completion's begins, so any loop
            # pass that can see the head can already see the begin — the
            # handler is subscribed before the slot ever shows up
            # streaming in a drain pass, which is what makes
            # "not subscribed" an unambiguous end-of-stream signal and
            # closes the wrongful-early-close race. It also anchors the
            # FIFO that keeps a recycled slot safe: every frame of this
            # stream sits between its begin and its end on one channel.
            var e = pool.job_entry(slot)
            st.gens[slot] = st.next_gen
            st.next_gen += 1
            st.lost[slot] = False
            var begin = List[UInt8]()
            var begin_frame = encode_bus_frame(
                asgi_stream_url(String("b"), slot, self.lane), st.gens[slot], Span(begin)
            )
            if not self._place_frame(pool, Span(begin_frame)):
                # The begin never landed, so the loop will never subscribe
                # this slot -- and a streaming head on an unsubscribed slot
                # is read as a stream that ended before it began: an empty
                # 200 under a clean terminator, while the application goes
                # on producing into a channel nobody is listening to until
                # its credit runs out and it awaits forever.
                # So the head does NOT go out as a stream. 500 and close,
                # and the task is told the connection is gone through the
                # same disconnect tag the loop would send -- which the loop
                # cannot send here, because it never saw a stream.
                st.lost[slot] = True
                _report_lost(String("stream begin"), slot, len(begin_frame))
                _send_disconnect_tag(pool.submit_write_fd(self.lane), slot)
                var failed = InternalError()
                handler.after_response(_job_method(st.methods, e), _job_path(st.paths, e), failed)
                if e >= 0:
                    st.pending_101[e] = None
                pool.put_response(slot, failed^, True)
                _queue_completion(pool, st.pending_done, slot)
                return False
            # The head: an ordinary completion whose response is marked
            # streaming — _finish_response pops content-length, keeps the
            # connection, and flips the slot into streaming state once the
            # head is on the wire. From here this slot's bytes travel ONLY
            # as chunk frames; the completion channel carries nothing more
            # for it except, if the app raises mid-body, the abort.
            var response: HTTPResponse
            var raised = False
            try:
                response = build_asgi_response(
                    handler.apps[0]._bridge, Int(py=ev[2]), ev[3], ev[4],
                    streaming=True, is_head=_job_method(st.methods, e) == "HEAD",
                )
            except:
                response = InternalError()
                raised = True
            response.stream_gen = st.gens[slot]
            handler.after_response(_job_method(st.methods, e), _job_path(st.paths, e), response)
            if e >= 0:
                st.pending_101[e] = None
            pool.put_response(slot, response^, raised)
            _queue_completion(pool, st.pending_done, slot)
        elif kind == "stream_chunk":
            if st.lost[slot]:
                return False
            _flush_completions(pool, st.pending_done)
            # Park-then-poke does not apply here: the chunk's bytes ride
            # IN the datagram, so the send is both the publish and the
            # happens-before edge. Retried, never dropped — a lost chunk
            # is a corrupt body.
            var chunk = handler.apps[0]._bridge.body_bytes(ev[2])
            var frame = encode_bus_frame(
                asgi_stream_url(String("s"), slot, self.lane), st.gens[slot], Span(chunk)
            )
            if not self._place_frame(pool, Span(frame)):
                # Unplaceable even after waiting detached: the loop is not
                # draining this channel at all, so this body is short. It is
                # ABORTED rather than left to end normally, because the end
                # frame that follows would put a clean chunked terminator
                # after a truncated body — a 200 indistinguishable from a
                # good one, which is the silent-wrong this whole seam is
                # built to refuse. `stream_pump` (the pool thread's copy of
                # this decision) does the same thing for the same reason.
                st.lost[slot] = True
                _report_lost(String("stream chunk"), slot, len(frame))
                _report_abort(pool, slot, st.gens[slot])
        elif kind == "stream_end":
            if st.lost[slot]:
                return False
            _flush_completions(pool, st.pending_done)
            var empty = List[UInt8]()
            var frame = encode_bus_frame(
                asgi_stream_url(String("e"), slot, self.lane), st.gens[slot], Span(empty)
            )
            if not self._place_frame(pool, Span(frame)):
                # The body is whole but its end marker cannot be delivered,
                # and the loop only closes a stream it has been told ended:
                # dropped, this connection streams nothing and closes never.
                # The abort rides the COMPLETION channel — a different
                # socket, which is why it is worth trying — and closes
                # without the terminator, so a client sees a truncated body
                # rather than a hang.
                st.lost[slot] = True
                _report_lost(String("stream end"), slot, len(frame))
                _report_abort(pool, slot, st.gens[slot])
        elif kind == "stream_abort":
            # The app raised after its head went out: the loop closes the
            # connection WITHOUT the chunked terminator, so the client sees
            # a truncated body rather than a short one under a clean end.
            # Rides the completion channel, gen-checked there against the
            # head this slot last completed.
            _report_abort(pool, slot, st.gens[slot])
        elif kind == "stream_note":
            print(
                "asgi-executor: stream raised after its head: "
                + String(py=ev[2]),
                file=stderr,
            )
        elif kind == "log":
            # An application error the executor can only report: raised
            # after its response was answered (ServerErrorMiddleware
            # re-raises the error its 500 was for; a background task can
            # fail), so the slot is not this event's to touch.
            print("asgi-executor: " + String(py=ev[2]), file=stderr)
        elif kind == "ws_accept":
            # Begin frame before the 101 — the same FIFO anchor as a
            # stream's head, for the sockets registry this time. A slot with
            # no job in flight holds no 101 (`_held_101`).
            var e = pool.job_entry(slot)
            if _held_101(st.pending_101, e):
                st.gens[slot] = st.next_gen
                st.next_gen += 1
                st.lost[slot] = False
                var begin = List[UInt8]()
                var begin_frame = encode_bus_frame(
                    asgi_stream_url(String("B"), slot, self.lane), st.gens[slot],
                    Span(begin),
                )
                if not self._place_frame(pool, Span(begin_frame)):
                    # Without the begin the sockets registry never learns
                    # about this slot, so the 101 would hand the connection
                    # to a frame mode with no producer and no outbox: a
                    # socket that connects and then says nothing, for ever.
                    # Release the held 101 as a 500 and close, and tell the
                    # task its connection is gone.
                    st.lost[slot] = True
                    _report_lost(String("websocket begin"), slot, len(begin_frame))
                    _ = st.pending_101[e].take()
                    _send_disconnect_tag(pool.submit_write_fd(self.lane), slot)
                    var failed = InternalError()
                    handler.after_response(st.methods[e], st.paths[e], failed)
                    pool.put_response(slot, failed^, True)
                    _queue_completion(pool, st.pending_done, slot)
                    return False
                var held = st.pending_101[e].take()
                # What the accept carried, onto the 101: its headers, its
                # cookies line for line through the jar, and its
                # subprotocol, which the shim has already made a header
                # and from which it has struck the handshake's own (SPEC
                # L34). `ev[2]` is the event's item, read as a response
                # head's list is. The list is the shim's own, so a raise
                # here is not the application's doing: the socket is still
                # accepted, and the line says what it went without.
                try:
                    handler.apps[0]._bridge.read_head(
                        ev[2], True, held.headers, held.cookies
                    )
                except err:
                    print(
                        "asgi-executor: a websocket.accept's headers could"
                        + " not be read, and its 101 carries none: "
                        + String(err),
                        file=stderr,
                    )
                held.stream_gen = st.gens[slot]
                handler.after_response(st.methods[e], st.paths[e], held)
                pool.put_response(slot, held^, False)
                _queue_completion(pool, st.pending_done, slot)
        elif kind == "ws_reject":
            # The application refused (or never answered) the handshake.
            var e = pool.job_entry(slot)
            if _held_101(st.pending_101, e):
                _ = st.pending_101[e].take()
                var response = _ws_forbidden()
                handler.after_response(st.methods[e], st.paths[e], response)
                pool.put_response(slot, response^, False)
                _queue_completion(pool, st.pending_done, slot)
        elif kind == "ws_send":
            if st.lost[slot]:
                return False
            _flush_completions(pool, st.pending_done)
            var opcode = Int(py=ev[2])
            var payload = handler.apps[0]._bridge.body_bytes(ev[3])
            var frame_bytes = encode_ws_frame(
                WS_OP_TEXT if opcode == 1 else WS_OP_BINARY, Span(payload)
            )
            var frame = encode_bus_frame(
                asgi_stream_url(String("w"), slot, self.lane), st.gens[slot],
                Span(frame_bytes),
            )
            if not self._place_frame(pool, Span(frame)):
                # A WebSocket message that silently never arrives is worse
                # than a closed socket: the peer waits on a protocol that
                # gives it no way to know. Unlike a stream's chunks, these
                # are not credit-gated at all — the shim's `websocket.send`
                # has no window — so this is the reachable one. Abort: the
                # loop flushes what is queued and closes, and the
                # application's task learns of it through the disconnect
                # that follows. (The loop's abort path had to learn about
                # sockets for this: it gated on `slot_sse`, which a 101
                # never sets, so an abort of a socket used to be a silent
                # no-op.)
                st.lost[slot] = True
                _report_lost(String("websocket frame"), slot, len(frame))
                _report_abort(pool, slot, st.gens[slot])
        elif kind == "ws_close":
            if st.lost[slot]:
                # Already torn down (a frame this socket needed did not go
                # out, and the abort that followed closes the connection).
                # Trying anyway costs two more ~5 s detached waits on a
                # channel that is not draining, and answers nothing.
                return False
            _flush_completions(pool, st.pending_done)
            # The Close frame with the app's code INSIDE the end marker, one
            # datagram: the loop must not write the Close before it knows
            # the socket is ending (`ws_close_frame` has the race).
            var f = ws_close_frame(slot, self.lane, st.gens[slot], Int(py=ev[2]))
            if not self._place_frame(pool, Span(f)):
                st.lost[slot] = True
                _report_lost(String("websocket close"), slot, len(f))
                _report_abort(pool, slot, st.gens[slot])
        elif kind == "ws_ack":
            # The inbound window refill: the shim's cumulative count of
            # bytes the app's `receive()` consumed, riding the chunk
            # channel as an 'r' frame the loop's handler credits and
            # drains parked messages against. Gen-stamped HERE, where the
            # slot's current generation is known, so a late ack from a
            # finished task is dropped by the same `_gen_matches` that
            # protects every sibling frame.
            if st.lost[slot]:
                return False
            _flush_completions(pool, st.pending_done)
            var consumed = Int(py=ev[2])
            var body = List[UInt8](capacity=8)
            var cbits = UInt64(consumed)
            for shift in range(0, 64, 8):
                body.append(UInt8((cbits >> UInt64(shift)) & 0xFF))
            var rframe = encode_bus_frame(
                asgi_stream_url(String("r"), slot, self.lane), st.gens[slot],
                Span(body),
            )
            if not self._place_frame(pool, Span(rframe)):
                # Droppable, uniquely on this seam: the counter is
                # cumulative, so the NEXT consume's ack carries everything
                # this one did. No abort, no lost-claim — the cost of a
                # drop is latency on a suspended read, not correctness.
                pass
        return False




# The three take a TABLE of the state's, never the state: a struct the port
# writes by address must not be any function's argument, read-only copies
# included (`copyback_guard.py`, docs/notes/mut-arguments-and-raw-addresses.md).


def _job_method(methods: List[String], e: Int) -> String:
    """The method of the job at entry `e` of `ExecutorState.methods`, or
    empty for an event on a slot with no job in flight (`OffloadPool.
    job_entry` answered -1)."""
    return methods[e] if e >= 0 else String("")


def _job_path(paths: List[String], e: Int) -> String:
    """The path of the job at entry `e` of `ExecutorState.paths`, or empty,
    as `_job_method`."""
    return paths[e] if e >= 0 else String("")


def _held_101(pending: List[Optional[HTTPResponse]], e: Int) -> Bool:
    """Whether the job at entry `e` of `ExecutorState.pending_101` holds a
    101 for its application to accept; a slot with no job in flight holds
    none."""
    return e >= 0 and Bool(pending[e])


def _stamp_handed(pool: OffloadPool, marked: Bool) -> Bool:
    """Accept sharing's stamp, as the application is about to be handed a
    request: True when this call wrote it, which is once for all the
    requests handed over before the asyncio loop next comes round
    (`marked`, the executor state's `app_marked`, which the caller sets).

    Until the loop comes round behind that first step a sibling reads this
    worker as inside it. A view that blocks there holds every connection
    the worker has, and after 2 ms a hand-off passes the worker over
    (`AcceptShare.held`). Written BEFORE the spawn, which an eager task
    factory runs the step inside. Nothing with one worker (`app_line` 0).
    """
    if pool.app_line == 0 or marked:
        return False
    app_begin(pool.app_line, perf_counter_ns())
    return True


def dispatch_job(
    pool_addr: Int, handler_addr: Int, state_addr: Int, lane: Int, slot: Int,
) raises -> Bool:
    """One `('job', slot)`: take the parked request and start it.

    The port's job branch, as a function, because the loop inversion has a
    second caller: `WSGIHandler.direct_job`, invoked by the event loop on
    this same thread with the request already parked, which is exactly
    what the datagram path delivered. It is that handler's `direct_fn`
    as it stands, which is one reason it takes addresses: `handler.mojo`
    needs no import of this module. Returns True for the pill.

    The other reason is `ExecutorState`'s rule. The spawn can run the
    application INSIDE this call -- an eager task factory starts a task's
    first step in `create_task` -- and what that step sends re-enters the
    port and writes the state by address. Taken as a `mut` argument the
    state was a copy stored back as this returned, so a response sent in
    that first step was parked and then erased, and the request was never
    answered (SPEC L30).
    """
    ref pool = Pointer[OffloadPool, MutUntrackedOrigin](
        unsafe_from_address=pool_addr
    )[]
    ref handler = Pointer[WSGIHandler, MutUntrackedOrigin](
        unsafe_from_address=handler_addr
    )[]
    ref st = Pointer[ExecutorState, MutUntrackedOrigin](
        unsafe_from_address=state_addr
    )[]
    if slot < 0:
        st.stopping = True
        return True
    var request = pool.take_request(slot)
    # The job's entry, held until the loop takes its answer: its method,
    # path and held 101 live there, not in a table a slot (#682).
    var e = pool.job_entry(slot)
    st.methods[e] = request.method
    st.paths[e] = request.uri.path
    st.pending_101[e] = None
    var early = handler.before_request(request)
    if early:
        var response = early.take()
        handler.after_response(st.methods[e], st.paths[e], response)
        pool.put_response(slot, response^, False)
        _queue_completion(pool, st.pending_done, slot)
        return False
    var local = handler.serve_local(request)
    if local:
        var response = local.take()
        handler.after_response(st.methods[e], st.paths[e], response)
        pool.put_response(slot, response^, False)
        _queue_completion(pool, st.pending_done, slot)
        return False
    # A WebSocket handshake gets a `websocket` scope. The 101 the
    # loop's validator built is held here — the application
    # APPROVES with websocket.accept, this thread PERFORMS, the
    # same split as M0-Hold, for the same reason: the accept value
    # comes from the original request's key.
    var upgrade = websocket_upgrade(request)
    if upgrade:
        var probe = upgrade.take()
        if probe.status_code != 101:
            # Malformed or wrong-version handshake: 400/426 verbatim.
            handler.after_response(st.methods[e], st.paths[e], probe)
            pool.put_response(slot, probe^, False)
            _queue_completion(pool, st.pending_done, slot)
            return False
        st.pending_101[e] = probe^
        var stamped = _stamp_handed(pool, st.app_marked)
        st.app_marked = st.app_marked or stamped
        try:
            handler.apps[0]._bridge.spawn_asgi_ws(slot, request)
        except:
            if stamped:
                st.app_marked = False
                app_round(pool.app_line, 0, False)
            st.pending_101[e] = None
            var response = InternalError()
            handler.after_response(st.methods[e], st.paths[e], response)
            pool.put_response(slot, response^, True)
            _queue_completion(pool, st.pending_done, slot)
        return False
    var stamped = _stamp_handed(pool, st.app_marked)
    st.app_marked = st.app_marked or stamped
    try:
        handler.apps[0]._bridge.spawn_asgi(slot, request)
    except:
        # The spawn itself failed (environ build, task creation):
        # same policy as a raising handler — 500 and a closed
        # connection, because what it left behind is unknown.
        if stamped:
            st.app_marked = False
            app_round(pool.app_line, 0, False)
        var response = InternalError()
        handler.after_response(st.methods[e], st.paths[e], response)
        pool.put_response(slot, response^, True)
        _queue_completion(pool, st.pending_done, slot)
    return False


def serve_inverted(
    opts: ServeOptions,
    listen_fd: Fd,
    config: ServerConfig,
    address: String,
    shutdown_fd: Int,
    mut pool: OffloadPool,
    banner: String,
    peer_bus_fd: Int = -1,
    accept_share: AcceptShare = AcceptShare(),
) raises:
    """`M0_INVERTED`: serve an unmounted ASGI application on ONE thread.

    The executor's asyncio loop is the driver and the Mojo event loop runs
    inside it, one non-blocking pass per readiness of the backend's own fd
    (`run_forever_inverted`). One handler is both the loop's and the
    executor's, built with the lifespan; a request reaches the app through
    `WSGIHandler.direct_job` → `dispatch_job` with no datagram, and its
    response reaches the wire through `service_direct_completions` with no
    wake. The submit and ack channels stay registered on the asyncio loop:
    disconnect tags, WebSocket messages and stream credit still ride them,
    to this same thread.

    Runs on the calling thread — `m0serve`'s main, which is attached since
    `Py_Initialize` — so there is no thread to spawn and nothing to detach:
    the only wait is asyncio's own selector, which releases the GIL itself.

    `banner` prints once the application is built, its lifespan startup
    included, as it does for every other shape (SPEC L33); a build that
    raised exits `EXIT_STARTUP` before it, naming the error as `m0serve`
    does. A stop during that startup waits for it: the lifespan runs on
    this thread, and no other is free to watch the shutdown pipe.
    """
    var lane = -1
    var handler: WSGIHandler
    try:
        handler = WSGIHandler.for_options(
            WSGIApp(
                opts.module,
                server_name=opts.host,
                server_port=String(opts.port),
                attribute=opts.attribute,
                multiprocess=opts.workers > 1,
                multithread=False,
                protocol="asgi",
                lifespan=True,
                secure=opts.tls.on(),
            ),
            opts,
        )
    except e:
        print(
            "m0serve: could not load " + opts.served() + " from "
            + opts.app_dir + ": " + String(e),
            file=stderr,
        )
        process_exit(EXIT_STARTUP)
        return
    handler.set_abort_pool(pool.addr())
    handler.set_asgi_notify(pool.submit_write_fd(lane))

    var native = _ensure_port_type()
    var state = ExecutorState(lane, pool.capacity, pool.job_entries())
    var handler_ptr = Pointer(to=handler)
    var state_ptr = Pointer(to=state)
    var handler_addr = Pointer(to=handler_ptr).unsafe_bitcast[Int]()[]
    var state_addr = Pointer(to=state_ptr).unsafe_bitcast[Int]()[]
    handler.set_direct_executor(pool.addr(), state_addr, lane, dispatch_job)

    var stream_bus_fd = pool.stream_chunk_read if pool.chunk_active() else -1

    var backend = PlatformBackend()
    var st = prepare_loop(
        listen_fd, backend, config, address, True, shutdown_fd,
        stream_bus_fd, pool.addr(), peer_bus_fd, accept_share,
    )
    var st_ptr = Pointer(to=st)
    var backend_ptr = Pointer(to=backend)
    var port_obj = PythonObject(
        alloc=ExecutorPort(
            pool.addr(), handler_addr, state_addr, lane,
            Pointer(to=st_ptr).unsafe_bitcast[Int]()[],
            Pointer(to=backend_ptr).unsafe_bitcast[Int]()[],
            1,
        )
    )
    handler.apps[0]._bridge.set_port(port_obj)
    set_nonblocking(Fd(c_int(pool.submit_read_fd(lane))))
    set_nonblocking(Fd(c_int(pool.ack_read_fd(lane))))
    handler.apps[0]._bridge.executor_init(
        pool.submit_read_fd(lane), pool.ack_read_fd(lane)
    )
    print(banner, flush=True)
    print("inverted: the event loop runs inside asyncio (multiplexer fd " + String(backend.multiplexer_fd()) + ")", file=stderr)
    handler.apps[0]._bridge.run_forever_inverted(backend.multiplexer_fd())
    _ = st
    _ = port_obj
    handler.shutdown()
    # The port reaches the backend through `backend_ptr`, so its last
    # tracked use is the `multiplexer_fd()` above: destroyed there, it
    # would close the multiplexer asyncio watches (a backend closes its fd
    # when destroyed, LF21). Kept to the end, past the shutdown.
    _ = backend
    _ = native
    _ = state


def _report_lost(what: String, slot: Int, nbytes: Int):
    """Name a frame the chunk channel would not take, and its consequence.

    Every one of these was a silent failure until 0.14.1: the send's result
    was discarded at five of the six sites, so a dropped begin was a stream
    the loop never subscribed, a dropped end a connection that never closed,
    and a dropped WebSocket frame a message the peer had no way to miss.
    The channel only refuses after `_send_chunk_frame` has waited detached
    for ~5 s, so reaching here means the loop is not draining at all — the
    caller tears the connection down, and this says which one and why."""
    print(
        "asgi-executor: chunk channel would not take " + String(nbytes)
        + " bytes of " + what + " for slot " + String(slot)
        + " after ~5s — tearing this connection down rather than hanging it",
        file=stderr,
    )


def _report_abort(mut pool: OffloadPool, slot: Int, gen: Int):
    """Abort a stream, and say so if even the abort will not go.

    The abort rides the COMPLETION channel, not the chunk channel, so it is
    genuinely a second chance when the chunk channel is the one that is
    wedged. If it is refused too there is nothing left to do but name it:
    the connection stays open until the client or the shutdown budget ends
    it."""
    if not pool.abort_stream(slot, gen):
        print(
            "asgi-executor: could not abort slot " + String(slot)
            + "'s stream — the completion channel is full too; the "
            "connection will hang until the client closes it",
            file=stderr,
        )


def _queue_completion(mut pool: OffloadPool, mut pending: List[Int], slot: Int):
    """Park-then-poke, deferred: the response is already parked; the poke
    joins this pass's batch, flushed at the end of the pass or when full."""
    pending.append(slot)
    if len(pending) >= COMPLETE_BATCH_MAX:
        _flush_completions(pool, pending)


def _flush_completions(mut pool: OffloadPool, mut pending: List[Int]):
    """One completion datagram for every queued slot; never a drop.

    `complete_many` already retries with yields. If the channel still will
    not take it the loop is not draining completions at that instant, and
    the wait has to be DETACHED — this thread is attached, and the loop
    needs to attach for other work — the `_send_chunk_frame` discipline.
    Bounded at ~5 s like the drain; past that the slots stay queued for the
    next flush rather than being dropped, and the log says so. The old
    per-response `complete` dropped silently after its retries, leaving the
    slot leaked for the process's life; this is strictly better.
    """
    if len(pending) == 0:
        return
    if pool.complete_many(pending):
        pending.clear()
        return
    ref cpy = Python().cpython()
    var ts = cpy.PyEval_SaveThread()
    var placed = False
    for _ in range(25000):
        sleep(0.0002)
        if pool.complete_many(pending):
            placed = True
            break
    cpy.PyEval_RestoreThread(ts)
    if placed:
        pending.clear()
        return
    print(
        "asgi-executor: completion channel full, " + String(len(pending))
        + " completion(s) still queued — the loop is not draining",
        file=stderr,
    )

def _send_chunk_frame(mut pool: OffloadPool, frame: Span[Byte, _]) -> Bool:
    """Place one chunk datagram, waiting **detached** if the channel is full.

    A dropped chunk is a corrupt body — a short response under a clean
    terminator, or, for an end frame, one that never completes — so this may
    not simply give up. But it also may not wait while attached: the executor
    holds the GIL here, and the thread that has to drain this channel is the
    event loop, which needs to attach for other work. So the wait releases
    the thread state first, touches no Python object inside it, and takes it
    back before returning. The same discipline `DetachingBackend` applies to
    the loop, in the other direction.

    The shim's wait for room (`_ASGI_CHANNEL_WINDOW`) is what makes this rare;
    what makes it *correct* is that being wrong about that budget on some
    platform now costs a few hundred microseconds of backpressure rather
    than a truncated response. CI found exactly that: a budget that never
    overflowed on macOS overflowed on Linux, where the kernel charges each
    datagram's whole `skb` against the receiver's buffer.

    Bounded at ~5 s, matching the drain: past that the loop is not draining
    at all and nothing this thread does will help.
    """
    if pool.send_stream_chunk(frame):
        return True
    ref cpy = Python().cpython()
    var ts = cpy.PyEval_SaveThread()
    var placed = False
    for _ in range(25000):
        sleep(0.0002)
        if pool.send_stream_chunk(frame):
            placed = True
            break
    cpy.PyEval_RestoreThread(ts)
    return placed


def _ws_forbidden() -> HTTPResponse:
    return HTTPResponse(
        body_bytes=String(
            '{"error":"the application refused the WebSocket handshake"}'
        ).as_bytes(),
        headers=Headers(Header(HeaderKey.CONTENT_TYPE, "application/json")),
        status_code=403,
        status_text="Forbidden",
    )


def _executor_body(arg: Int) -> Int:
    """pthread start routine: attach, serve, release, report."""
    var block = ThreadBlock(arg)
    ref cpy = Python().cpython()
    var gs = cpy.PyGILState_Ensure()
    var status = STATUS_RAISED
    try:
        _executor_serve(block)
        status = STATUS_OK
    except e:
        # stderr: at startup this is the error `wire_offload`'s refusal
        # points up at ("the error is above"), and the two share a stream.
        print("asgi-executor raised: " + String(e), file=stderr)
    cpy.PyGILState_Release(gs)
    block.set(BLK_STATUS, status)
    return 0
