"""The threaded execution mode: N event loops on N threads, one interpreter.

`M0_THREADS=N` (or `m0serve --threads N`) runs N serving threads in ONE
process instead of N forked workers — on free-threaded CPython only. Each
thread runs its own `run_event_loop` with its own handler, and therefore its
own `WSGIApp`, `PyBridge` and shim namespace: the bridge's per-process
singleton (the shim's `_body`, which keeps the last response alive while
Mojo reads it) becomes per-thread without changing a line of the bridge,
and the shared-dict namespace lookups the thread probe measured at 0.7x
never happen across threads. The event loop is
untouched: every per-slot structure is already a local of `run_event_loop`,
so a second thread calling it gets a second, disjoint loop for free.

What the mode buys: one process and one RSS instead of N copies, the app
imported once — fan-out across the loops still rides the bus, one channel
per loop (`ThreadedServer.bus_read_fds`) — and the whole class of
fork-after-init hazards gone: no fork-before-first-Python-call, no
`exit_worker()`, no `_scproxy` abort in a forked child. What it does NOT buy
is per-request balancing: a keep-alive connection stays pinned to the loop
that accepted it, exactly as under prefork, so the keep-alive p99 shape is
unchanged (that is the thread-pool stage, Stage B, recorded in
docs/notes/wsgi-against-gunicorn-and-the-pool.md).

**The discipline, which is the whole file:**

- The main thread initializes the interpreter and imports the application
  BEFORE spawning (`require_free_threading`, then the caller's pre-import),
  so the lazily-created interpreter handle exists and Django's `setup()`
  runs single-threaded. It then detaches with `PyEval_SaveThread` and
  touches no Python until every thread has been joined.
- Every serving thread attaches once with `PyGILState_Ensure` for its
  lifetime (CPython's free-threading guide: foreign threads still need an
  attached thread state even with the GIL gone), builds its handler INSIDE
  that region, and destroys it there too — `PythonObject` destructors need
  the thread state — before releasing.
- A thread must not block while attached: an attached thread that sleeps in
  a syscall stalls every other thread's stop-the-world pauses. The loop's
  only blocking point is `backend.wait()`, and `DetachingBackend` wraps it
  in `PyEval_SaveThread` / `PyEval_RestoreThread` — the
  `Py_BEGIN_ALLOW_THREADS` pattern, nested inside the Ensure region. Two
  cheap calls per loop *pass*, not per request.
- A GIL-enabled interpreter refuses to start. A thread pool under the GIL
  is strictly worse than prefork, and running it silently would mislead
  every benchmark; Granian's policy, adopted. Exit 78 (`EX_CONFIG`).

Shutdown: the process-wide signal pipe (`install_shutdown_signals`, once,
on main) wakes the coordinator — the main thread, blocked in `read(2)`
while detached, which is safe — and it pokes one shutdown pipe per thread
(`ShutdownFanout`): the loop never drains its pipe, so N loops cannot share
one. Each loop drains as it always has, the thread releases its state, and
main joins them all, reattaches, and reports.

Per-process: the interpreter and `sys.modules`; signal dispositions and the
shutdown slot; `SharedAtomics` (still just memory); the listener socket
(one description, N dups — the loop closes its listener on shutdown, and a
dup makes that a per-thread close; on Linux those N dups land in N epoll
instances under `EPOLLET`, and the canary's phase D shows every one of them
waking, so `EPOLLEXCLUSIVE` is not needed to spread accepts). Per-thread:
the event loop and every slot array, the kqueue/epoll fd, the
`ProvisionPool`, `ServerMetrics` (so `/__metrics` is per-thread), the
handler with everything it owns, the shutdown pipe, the Python thread
state.
"""

from std.ffi import c_int
from std.python import Python, PythonObject
from std.sys import stderr

from m0_server import HTTPService
from m0_server.c.fd import Fd
from m0_server.c.process import process_exit
from m0_server.event_loop import run_event_loop
from m0_server.event_loop_backend import EventLoopBackend
from m0_server.offload import OffloadPool
from m0_server.server_config import ServerConfig
from m0_server.c.platform import PlatformBackend
from m0_http import request_qos_class, QOS_CLASS_USER_INTERACTIVE

from .cli import EXIT_CONFIG, EXIT_STARTUP, ServeOptions, serves_offloaded
from .offload_threads import OffloadThreads, join_offload, pool_refusal, wire_offload
from .thread_handler import ThreadContext, ThreadHandler

from m0_http import (
    ThreadSet, ThreadBlock, ShutdownFanout, dup_fd, read_one_byte_blocking,
    BLK_INDEX, BLK_LISTEN_FD, BLK_SHUTDOWN_FD, BLK_BUS_FD, BLK_USER,
    BLK_STATUS, STATUS_OK, STATUS_RAISED,
)


comptime EXIT_NOT_FREE_THREADED = 78
"""The sysexits `EX_CONFIG` code: the interpreter cannot run this mode."""

comptime BLK_SERVER = 6
"""Block slot holding the `ThreadedServer`'s address (config and address)."""

comptime _PROBE_SOURCE = """
import sys, sysconfig


def info():
    build_ft = sysconfig.get_config_var('Py_GIL_DISABLED') or 0
    gil_on = getattr(sys, '_is_gil_enabled', lambda: True)()
    return ('%d.%d.%d' % sys.version_info[:3],
            '1' if build_ft else '0',
            'True' if gil_on else 'False')
"""


struct FreeThreadingReport(Copyable, Movable):
    """What the interpreter says about itself."""

    var version: String
    var free_threaded_build: Bool
    var gil_enabled: Bool

    def __init__(out self, var version: String, free_threaded_build: Bool, gil_enabled: Bool):
        self.version = version^
        self.free_threaded_build = free_threaded_build
        self.gil_enabled = gil_enabled


def probe_free_threading() raises -> FreeThreadingReport:
    """Ask the interpreter whether the GIL is enabled.

    This is a Python call — on a fresh process, the first one, which is
    what initializes the interpreter on the calling thread. Call it on main.
    `sys._is_gil_enabled` is 3.13+; an older interpreter has no way to be
    free-threaded and reports the GIL enabled.
    """
    var builtins = Python.import_module("builtins")
    var ns = Python.dict()
    builtins.exec(PythonObject(_PROBE_SOURCE), ns)
    var info = ns["info"]()
    return FreeThreadingReport(
        String(py=info[0]),
        String(py=info[1]) == "1",
        String(py=info[2]) == "True",
    )


def refusal_message(threads: Int, report: FreeThreadingReport) -> String:
    """The one sentence a GIL-enabled interpreter gets. Names the fix."""
    var why = String(
        "this is not a free-threaded build"
        if not report.free_threaded_build
        else "the GIL is enabled (PYTHON_GIL=1?)"
    )
    return String(
        "m0-wsgi: M0_THREADS=" + String(threads)
        + " requires free-threaded CPython (3.13t+ with the GIL disabled);"
        + " running " + report.version + " and " + why
        + ". Use M0_WORKERS for prefork on this interpreter."
    )


comptime PYOBJECT_LAYOUT_ISSUE = "modular/modular#5726"
"""The upstream bug that keeps the ASGI executor off free-threaded builds."""


def asgi_free_threading_refusal(report: FreeThreadingReport) -> String:
    """The sentence a free-threaded interpreter gets for an ASGI app.

    The asyncio executor is a Python type built in-process with
    `PythonModuleBuilder` (`ExecutorPort`), and the stdlib lays `PyObject`
    out for the GIL build -- a 16-byte header where a free-threaded build
    has 32 -- so creating the module segfaults inside CPython
    (`PyUnicode_FromString` on a misread `PyModuleDef`). That is the
    BUILD's layout, not the GIL's state: `PYTHON_GIL=1` on a 3.14t does not
    help. Named after the upstream issue so the reader can check whether
    it has moved.
    """
    return String(
        "an ASGI application runs on the asyncio executor, and the"
        " executor cannot run on a free-threaded CPython build (running "
        + report.version + "t): Mojo's Python bindings lay out PyObject"
        " for the GIL build, so building the executor's Python type"
        " segfaults (" + PYOBJECT_LAYOUT_ISSUE + "). Run this application"
        " on a GIL-enabled CPython (3.10-3.14 without the t suffix; with uv,"
        " `uv python install 3.14 && uv sync --python 3.14+gil`, since a 3.14"
        " pin is satisfied by 3.14t and uv keeps a venv already on it), with"
        " --workers for concurrency; there is no free-threaded ASGI mode on"
        " this toolchain."
    )


def free_threading_refusal(threads: Int, report: FreeThreadingReport) -> Optional[String]:
    """The threaded mode's one refusal, or None: `threads` loops above one on
    an interpreter whose GIL is on. The rule's only spelling --
    `require_free_threading` refuses by it, and so does `m0serve`'s check
    list (`interpreter_checks`), which `--doctor` renders."""
    if threads > 1 and report.gil_enabled:
        return refusal_message(threads, report)
    return None


def require_free_threading(threads: Int) raises:
    """Refuse to start a threaded mode the interpreter cannot run.

    No-op for `threads <= 1`. Otherwise probes the interpreter — the
    process's first Python call, on the calling thread — and on a
    GIL-enabled one prints `refusal_message` to stderr and exits
    `EXIT_NOT_FREE_THREADED`. Never warns-and-runs, never falls back.
    """
    if threads <= 1:
        return
    var refusal = free_threading_refusal(threads, probe_free_threading())
    if refusal:
        print(refusal.value(), file=stderr)
        process_exit(EXIT_NOT_FREE_THREADED)


struct DetachingBackend[B: EventLoopBackend & Movable & Deinitable](EventLoopBackend, Movable):
    """An event-loop backend whose `wait` releases the thread state.

    Everything forwards to the wrapped backend; only `wait` differs, and it
    is the only place the loop blocks. Detaching around it is what keeps a
    parked thread from stalling the others' stop-the-world pauses.

    Told `set_loop_detached`, it does not touch a thread state at all: the
    loop thread that owns it has released its state for the whole of
    serving (`m0serve._serve_offloaded`, docs/notes/detached-loop.md), and a
    `PyEval_RestoreThread` here would be the per-pass GIL acquisition that
    kept the loop's parsing and writing from ever overlapping the Python
    threads' work.
    """

    var inner: Self.B
    var loop_detached: Bool

    def __init__(out self, var inner: Self.B):
        self.inner = inner^
        self.loop_detached = False

    def set_loop_detached(mut self):
        """The owning thread holds no thread state; `wait` must not restore one."""
        self.loop_detached = True

    def wait(mut self, timeout_ms: Int) raises -> Int:
        if self.loop_detached:
            return self.inner.wait(timeout_ms)
        ref cpy = Python().cpython()
        var ts = cpy.PyEval_SaveThread()
        var n: Int
        try:
            n = self.inner.wait(timeout_ms)
        except e:
            cpy.PyEval_RestoreThread(ts)
            raise e^
        cpy.PyEval_RestoreThread(ts)
        return n

    def wait_ns(mut self, timeout_ns: Int) raises -> Int:
        """`wait`, in nanoseconds (the pool's timed look); forwarded
        whole, or the trait's default would round it up to a millisecond."""
        if self.loop_detached:
            return self.inner.wait_ns(timeout_ns)
        ref cpy = Python().cpython()
        var ts = cpy.PyEval_SaveThread()
        var n: Int
        try:
            n = self.inner.wait_ns(timeout_ns)
        except e:
            cpy.PyEval_RestoreThread(ts)
            raise e^
        cpy.PyEval_RestoreThread(ts)
        return n

    def event_ident(self, i: Int) -> UInt:
        return self.inner.event_ident(i)

    def event_filter(self, i: Int) -> Int16:
        return self.inner.event_filter(i)

    def event_flags(self, i: Int) -> UInt16:
        return self.inner.event_flags(i)

    def event_data(self, i: Int) -> Int:
        return self.inner.event_data(i)

    def add_read_listen(mut self, fd: Int) raises:
        self.inner.add_read_listen(fd)

    def add_read(mut self, fd: Int) raises:
        self.inner.add_read(fd)

    def watch_read(mut self, fd: Int) raises:
        self.inner.watch_read(fd)

    def try_add_read(mut self, fd: Int):
        self.inner.try_add_read(fd)

    def add_write_oneshot(mut self, fd: Int) raises:
        self.inner.add_write_oneshot(fd)

    def try_add_write_oneshot(mut self, fd: Int):
        self.inner.try_add_write_oneshot(fd)

    def try_delete_read(mut self, fd: Int):
        self.inner.try_delete_read(fd)

    def try_delete_write(mut self, fd: Int):
        self.inner.try_delete_write(fd)

    def try_add_timer(mut self, ident: UInt, timeout_ms: Int):
        self.inner.try_add_timer(ident, timeout_ms)

    def try_delete_timer(mut self, ident: UInt):
        self.inner.try_delete_timer(ident)


struct ThreadedServer(Movable):
    """Run N event loops on N threads against one listener.

        var server = ThreadedServer(config, address, listener.socket.fd.value)
        var failed = server.serve[MyHandler](threads, spec_addr, shutdown_fd)

    `MyHandler.make(ctx)` (the `ThreadHandler` trait) is called ON each
    serving thread, attached, with `ctx.user` = `spec_addr`; it constructs
    the thread's own `WSGIApp` (the module is already imported, so that is
    a `sys.modules` hit and a fresh shim namespace). `serve` returns once
    the signal pipe has fired and every thread has been joined, with the
    count of threads that did not end cleanly.
    """

    var config: ServerConfig
    var address: String
    var listen_fd: Int
    var bus_read_fds: List[Int]
    """Per-thread bus channels for in-process fan-out; empty = no bus."""

    var bus_write_fds: List[Int]
    """The write ends, parallel to `bus_read_fds`: under `--realtime
    --blocking-threads`, loop i's pool threads send their holds on
    `bus_write_fds[i]` and nowhere else."""

    var blocking_threads: Int
    """Handler threads EACH loop spawns (`--blocking-threads`); 0 = off.

    Per loop rather than per process: a job names a slot, and a slot means
    nothing outside the loop whose provision pool it indexes. `--threads 4
    --blocking-threads 4` is therefore four pools of four, not one of four.
    """

    var asgi_executor: Bool
    """EACH loop spawns one asyncio-executor thread instead of a pool.

    The ASGI serving shape: per loop for the same slot-locality reason as
    `blocking_threads`, and mutually exclusive with it (`use_asgi_executor`
    only answers True at zero pool threads).
    """

    def __init__(out self, var config: ServerConfig, var address: String, listen_fd: Int):
        self.config = config^
        self.address = address^
        self.listen_fd = listen_fd
        self.bus_read_fds = List[Int]()
        self.bus_write_fds = List[Int]()
        self.blocking_threads = 0
        self.asgi_executor = False

    def serve[
        T: ThreadHandler
    ](mut self, threads: Int, user: Int, signal_read_fd: Int) raises -> Int:
        """Spawn, wait for the stop signal, fan it out, join. See the struct."""
        if signal_read_fd < 0:
            raise Error(
                "ThreadedServer.serve needs the signal pipe from"
                " install_shutdown_signals(); nothing else can stop the threads"
            )
        var fanout = ShutdownFanout(threads)
        var set = ThreadSet(threads)
        var self_ptr = Pointer(to=self)
        var self_addr = Pointer(to=self_ptr).unsafe_bitcast[Int]()[]
        for i in range(threads):
            var block = set.block(i)
            block.set(BLK_LISTEN_FD, dup_fd(self.listen_fd))
            block.set(BLK_SHUTDOWN_FD, fanout.read_fd(i))
            block.set(
                BLK_BUS_FD,
                self.bus_read_fds[i] if i < len(self.bus_read_fds) else -1,
            )
            block.set(BLK_USER, user)
            block.set(BLK_SERVER, self_addr)

        # Main detaches; from here until join, no Python on this thread.
        ref cpy = Python().cpython()
        var main_ts = cpy.PyEval_SaveThread()

        var body = _thread_body[T]
        var body_addr = Pointer(to=body).unsafe_bitcast[Int]()[]
        for i in range(threads):
            set.spawn(i, body_addr)
        print(
            "threaded: " + String(threads) + " loops on " + self.address,
            file=stderr,
        )

        # The coordinator: sleep until the signal handler writes its byte.
        _ = read_one_byte_blocking(signal_read_fd)
        fanout.notify_all()
        set.join_all()
        cpy.PyEval_RestoreThread(main_ts)

        var failed = 0
        for i in range(threads):
            if set.status(i) == STATUS_OK:
                print("thread[" + String(i) + "] exited cleanly", file=stderr)
            else:
                failed += 1
                print("thread[" + String(i) + "] did not exit cleanly", file=stderr)
        return failed


def _serve_one[T: ThreadHandler](block: ThreadBlock) raises:
    """One thread's whole life, inside its attached region.

    Separate from `_thread_body` so the handler — and every `PythonObject`
    it owns — is destroyed when this scope ends, which is before the caller
    releases the thread state.
    """
    var server = Pointer[ThreadedServer, MutUntrackedOrigin](
        unsafe_from_address=block.get(BLK_SERVER)
    )
    var ctx = ThreadContext(block.get(BLK_INDEX), block.get(BLK_USER))
    var handler = T.make(ctx)
    print("thread[" + String(ctx.index) + "] serving", file=stderr)
    var listen = Fd(c_int(block.get(BLK_LISTEN_FD)))

    # `--blocking-threads` or the asyncio executor: this loop's own queue
    # and its own receiver thread(s). Built before the loop because the
    # receivers hold the pool's address for their whole lives, and retired
    # after it, so an in-flight job always has somewhere to land.
    #
    # Under `--mount` this loop runs BOTH kinds at once, one submit lane per
    # mount, through the wiring prefork's `_serve_offloaded` uses
    # (`wire_offload`): the sync mounts' pool threads and the async mounts'
    # executors are parked on different lanes of one pool, so
    # `submit(slot, path)` reaches the worker that can actually run that
    # request. Per-mount modes are per-LANE -- the two server fields below
    # decide what a lane's worker is, never "what this loop is".
    var opts = Pointer[ServeOptions, MutUntrackedOrigin](
        unsafe_from_address=ctx.user
    )
    if opts[].qos:
        _ = request_qos_class(QOS_CLASS_USER_INTERACTIVE)

    var blocking = server[].blocking_threads
    var executor_mode = server[].asgi_executor
    var use_offload = serves_offloaded(opts[], executor_mode, blocking)
    var pool = OffloadPool(
        server[].config.max_connections if use_offload else 0,
        opts[].pool_inflight(executor_mode, server[].config.max_connections),
    )
    # This mode refused a GIL-enabled interpreter at startup, so the pool
    # wakes eagerly (`OffloadPool.parallel`).
    pool.set_parallel(True)
    var threads = OffloadThreads()
    if use_offload:
        # A pool thread's hold must land in THIS loop's registries, so it
        # rides this loop's own bus channel -- never another loop's, whose
        # slot numbers mean nothing here.
        var hold_fd = -1
        if opts[].realtime and ctx.index < len(server[].bus_write_fds):
            hold_fd = server[].bus_write_fds[ctx.index]
        # A stop during an executor's startup needs no case of its own
        # here: the byte stays in this loop's pipe, so the loop below
        # drains at once and `join_offload` bounds the executor.
        threads = wire_offload[T](
            pool, handler, opts[], executor_mode, blocking, ctx.user,
            hold_notify_fd=hold_fd,
            shutdown_fd=block.get(BLK_SHUTDOWN_FD),
        )
        if threads.refusal:
            # The system would not start this loop's pool (SPEC E46): the
            # configuration is refused for every loop, never served one
            # loop short. Exit, never unwind, as below.
            print(
                "m0serve: thread[" + String(ctx.index) + "]: "
                + pool_refusal("the WSGI handler pool", threads.refusal),
                file=stderr,
            )
            process_exit(EXIT_CONFIG)
    var pool_addr = pool.addr() if use_offload else 0
    # The chunk channel consumes `bus_read_fd`, so this thread's own
    # BroadcastBus channel rides the loop's second registered fd. Both are
    # drained identically (same codec, same `sse_peer_frame`), which is
    # what lets the chunk channel displace it without losing `state["m0"]`.
    var stream_bus_fd = pool.stream_chunk_read if pool.chunk_active() else -1
    var peer_fd = block.get(BLK_BUS_FD)

    try:
        var backend = DetachingBackend[PlatformBackend](PlatformBackend())
        run_event_loop(
            listen, handler, backend, server[].config, server[].address, True,
            block.get(BLK_SHUTDOWN_FD), stream_bus_fd, pool_addr,
            peer_bus_fd=peer_fd,
        )
    except e:
        # Exit, never unwind: the unwind frees `pool` under its running
        # threads, and one spun on the freed job ring holding the GIL every
        # other thread then waited for (m0serve.mojo's `_loop_raised`).
        print(
            "m0serve: thread[" + String(ctx.index) + "]'s event loop raised: "
            + String(e),
            file=stderr,
        )
        process_exit(EXIT_STARTUP)

    if use_offload:
        # From a serving thread a straggler's `_exit` ends every loop at
        # once -- acceptable, because by now every loop's own 5 s drain has
        # long elapsed.
        join_offload(threads, pool, "thread[" + String(ctx.index) + "] ")
    # `pool` must outlive the join — a thread still finishing a job writes
    # into it. This use is what keeps destroy-at-last-use from freeing it
    # somewhere above.
    _ = pool.capacity

    # After the loop and the pool join, before the handler's destructors:
    # attached, idle, and still owning the app.
    handler.shutdown()


def _thread_body[T: ThreadHandler](arg: Int) -> Int:
    """pthread start routine: attach, serve, release, report."""
    var block = ThreadBlock(arg)
    ref cpy = Python().cpython()
    var gs = cpy.PyGILState_Ensure()
    var status = STATUS_RAISED
    try:
        _serve_one[T](block)
        status = STATUS_OK
    except e:
        print(
            "thread[" + String(block.get(BLK_INDEX)) + "] raised: " + String(e),
            file=stderr,
        )
    cpy.PyGILState_Release(gs)
    block.set(BLK_STATUS, status)
    return 0
