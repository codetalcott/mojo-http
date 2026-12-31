"""Command-line options for `m0serve`, parsed without touching the interpreter.

`m0serve` is the uvicorn-shaped entry point: one built binary that takes
`MODULE[:ATTR]` and the usual flags, and serves any WSGI application. This
module is the pure half — `ServeOptions`, the parser, the size and spec
helpers, and the `--help` text — kept free of `std.python` and of `getenv`
inside the parser so it is testable in `test-wsgi`, which needs no Python.

Precedence is **flag > `M0_*` environment > default**, achieved by layering:
`ServeOptions.from_env()` seeds from `AppConfig` (so every `M0_` variable keeps
its meaning and its one parser in `m0_http.config`), and `parse_args` then
overrides whatever flags name. That is also why the parser takes a seed rather
than reading the environment itself.

Flags are strict where the environment is lenient. `_parse_int_env` swallows
`M0_PORT=80eighty` and serves on the default — a defensible choice for a
variable a container set, documented as a sharp edge in `test_config.mojo`.
A person who typed `--port 80eighty` at a prompt wants to be told, so every
flag value is validated and a bad one is a usage error (exit 2), never a
silent default. Lenient is not silent, though: `from_env` notes each value
it could not use (`ServeOptions.env_ignored`), and `m0serve` prints the
notes at startup.
"""

from std.os import getenv
from std.ffi import external_call
from std.sys.info import CompilationTarget, num_performance_cores

from m0_server.offload import (
    match_path_prefix, _WAKE_MAX_LANES, EXECUTOR_MAX_INFLIGHT,
    OFFLOAD_MAX_INFLIGHT, QUEUE_TARGET_SHARE, executor_inflight,
)
from m0_server.c.platform import SC_NPROCESSORS_ONLN
from m0_server.c.socket import SOMAXCONN
from m0_server.address import join_host_port
from m0_server.server_config import ServerConfig, reclaim_from_env
from m0_server.tls_context import TlsContext
from m0_server.header import Headers
from m0_http.cmdline import is_long_flag, parse_int, read_long_flag
from m0_http.config import AppConfig, listen_host, parse_env_int
# `MAX_CONNECTIONS` is the host's bound too (SPEC E43), so it lives below
# both; imported here, `checks.mojo` and the tests still read it from `cli`.
from m0_http.limits import (
    MAX_CONNECTIONS, slots_full_notice as _slots_full_notice,
    stream_cap_notice,
)

from .ws_origin import normalize_ws_origin


comptime M0SERVE_VERSION = "1.20.0"
"""Reported by `--version`. Bumped with the release (see docs/RELEASING.md)."""

comptime DEFAULT_ATTRIBUTE = "application"
"""PEP 3333's conventional name, and gunicorn's default — not uvicorn's `app`."""

comptime DEFAULT_PORT = 8000
"""The port uvicorn and gunicorn default to; the in-repo rows always pass `--port`."""
comptime MAX_REPLAY_FRAMES = 4096
"""The largest `--replay-frames` the server accepts: each loop keeps that many
frames of up to 64 KB, and the journal evicts by shifting its lists on the
loop thread (`checks.flag_checks`' `replay-frames` rule refuses more)."""
comptime DEFAULT_REPLAY_FRAMES = 64
"""`--replay-frames`' default: `DatastarStream`'s journal depth, per loop."""

comptime EXIT_CONFIG = 78
"""`EX_CONFIG` from sysexits: the configuration names something absent.

The same number `EXIT_NOT_FREE_THREADED` uses, for the same reason — a
server asked for something this machine cannot provide. Distinct from
`EXIT_USAGE`, which is a flag combination that is wrong on any machine:
`--pg-listen` without `--realtime` is usage, and `--pg-listen` on a host
with no libpq is configuration.
"""

comptime EXIT_USAGE = 2
"""A bad command line — getopt's and click's convention."""

comptime EXIT_STARTUP = 1
"""The application could not be loaded or the server could not start."""

comptime PROTOCOL_AUTO = "auto"
"""Detect WSGI vs ASGI from the application object at load time."""

comptime PROTOCOL_WSGI = "wsgi"

comptime PROTOCOL_ASGI = "asgi"

comptime MAX_AUTO_BLOCKING_THREADS = 8
"""Cap on the zero-config handler pool. Past the count of cores the pool's
parallelism is waiting, not computing, and each thread costs a live handler
(interpreter state included); eight covers the common core counts without
turning a 128-core box into 128 interpreters nobody asked for."""

comptime MAX_MOUNTS = _WAKE_MAX_LANES
"""The most `--mount`s one server takes: 126, the lanes a loop's
`OffloadPool` has wake words for. Every mount is a submit lane whenever the
loop hands requests to threads, and `add_lane` raises past the block, so a
larger set is refused before the bind (`flag_checks`, `mount-lanes`) rather
than raising inside the worker after it."""


struct ServeOptions(Copyable, Movable):
    """Everything `m0serve` needs to know, after flags and environment agree."""

    var module: String
    """Importable module holding the application callable, e.g. `myproject.wsgi`."""
    var attribute: String
    """Name of the callable in that module."""
    var attribute_explicit: Bool
    """Whether the user wrote `:ATTR` themselves. A bare MODULE may fall back
    to the discovery conventions (`discovery_specs`) when the default
    attribute is not there; an explicit one never does."""
    var mount_prefixes: List[String]
    """URL prefixes of mounted applications, parallel to `mount_modules`,
    `mount_attributes` and `mount_explicit`. Empty when the server hosts the
    one application the positional spec names — the ordinary case.

    A prefix is stored **without** its trailing slash, so the root mount `/`
    is the empty string: exactly PEP 3333's `SCRIPT_NAME` for an application
    at the root, and exactly ASGI's `root_path`. Longest match wins, which is
    what lets `/` and `/app` coexist without either shadowing the other.
    """
    var mount_modules: List[String]
    var mount_attributes: List[String]
    var asgi_mounts: List[Int]
    """Indexes of the ASGI mounts; empty when every mount is WSGI.

    Written by `m0serve`'s detection pass, not by a flag. Each names a
    submit lane one asyncio executor reads while the handler pool serves
    the rest — the per-mount execution mode that makes a mixed sync/async
    process worth having. Several are allowed: executors share only the
    slot-addressed chunk channel, and each gets its own drain-ack pair,
    because credit belongs to the executor that owns the slot.
    """
    var mojo_mounts: List[Int]
    """Indexes of the mounts answered by a compiled-in Mojo handler.

    Written by the `--mount PREFIX=mojo` parse, not by detection: a Mojo
    handler is a compile-time type, not an importable object, so there is
    nothing to detect. Each names a submit lane a `MojoPool` thread reads,
    and those threads never attach to the interpreter at all.

    A third kind, so nothing may infer "not ASGI" to mean "WSGI" — three
    kinds cannot be read off two booleans, and every place that tried is
    listed in `wsgi_lanes`.
    """
    var hold_mounts: List[Int]
    """Mount indexes whose spec was `hold`: the grant-verified hold mount,
    compiled in like `mojo` and served by its own `MojoPool` threads."""
    var mount_explicit: List[Bool]
    """Per mount, whether the user wrote `:ATTR`. Discovery applies to a
    mount exactly as it does to a positional spec, and for the same reason:
    an explicit attribute never falls back."""
    var protocol: String
    """`auto` (detect from the object), or a forced `wsgi` / `asgi`."""
    var host: String
    var port: Int
    var workers: Int
    var threads: Int
    """Serving threads in one process (free-threaded CPython only); 1 = off."""
    var blocking_threads: Int
    """Handler threads per event loop; 0 = off, and the loop calls handlers itself.

    Stage B. The loop becomes an acceptor: it parses the request, hands it to
    a pool thread, and goes back to `wait()`, so one slow view no longer holds
    the keep-alive connections that loop happens to own. Explicitly 0 means
    off, and the loop calls handlers itself; when no topology flag or `M0_*`
    topology variable is set at all, `resolve_blocking_threads` turns a small
    pool on by default — one slow view stalling every connection is the wrong
    out-of-box experience. Composes with `--workers` and with `--threads`;
    composes with `--realtime` too: a hold a pool thread takes reaches the
    loop's registries as a reserved frame on the loop's own bus channel.
    """
    var workers_set: Bool
    """Whether `--workers` or `M0_WORKERS` was given, at any value.

    The three `*_set` fields exist so zero-config can tell "one worker
    because nobody said" from "one worker, and I chose that" — only the
    former lets `resolve_blocking_threads` pick a default pool.
    """
    var threads_set: Bool
    var blocking_threads_set: Bool
    var handler_lifespan: Bool
    """Internal, never a flag: whether handlers built from these options
    run ASGI lifespan in their own bridge. The executor mode sets it False
    so per-loop fallback handlers do not run a second lifespan beside the
    executor's — the executor's own app is built with lifespan on,
    explicitly."""
    var asgi_streaming: Bool
    """Internal, never a flag: the loop will have a chunk channel — an
    asyncio executor, or a handler pool streaming WSGI iterables — so
    handlers built from these options size their registries to give every
    slot the outbox its chunks ride. The name predates the pool's use of
    the channel."""
    var app_dir: String
    """Prepended to `sys.path` so `module` can be imported; relative to cwd."""
    var static_prefixes: List[String]
    """URL prefixes of static mounts, parallel to `static_dirs`."""
    var static_dirs: List[String]
    var static_cache_control: String
    var static_header_names: List[String]
    """`--static-header 'Name: value'`, repeatable, parallel to
    `static_header_values`: added to every response a static mount answers,
    errors included, over the mount's default `nosniff`
    (`m0_http.static.static_headers`). Global, not per mount: a deployment
    has one header set for its assets. No `M0_*` form, as no repeatable
    flag has one."""
    var static_header_values: List[String]
    var access_log: Bool
    var spawn_workers: Bool
    """`--spawn-workers` / `M0_SPAWN_WORKERS`: each worker is forked and then
    execs this binary afresh, so it starts with no inherited runtime state.
    For applications that use what a forked child cannot — Core ML,
    Objective-C, CoreFoundation, libdispatch — at the cost of a second
    process start per worker. Ignored without `--workers` > 1 (or
    `--reload`, which supervises one worker)."""
    var qos: Bool
    """`--qos` / `M0_QOS`: on macOS, the loop at user-interactive QoS and its
    worker threads at user-initiated (`m0_http.threads.request_qos_class`);
    accepted and ignored elsewhere."""
    var max_body: Int
    """Request body cap in bytes (`--max-body`, `M0_MAX_BODY`); -1 leaves
    `ServerConfig`'s default alone."""
    var replay_frames: Int
    """`--replay-frames` / `M0_REPLAY_FRAMES`: how many published frames
    each loop journals so a held stream that reconnects with
    `Last-Event-ID` is caught up on what it missed (SPEC I33); 0 keeps
    none, so every such reconnect that missed a frame is told so."""
    var max_connections: Int
    """`--max-connections` / `M0_MAX_CONNECTIONS`: connections one loop
    holds open at once, streams included (SPEC C20); -1 leaves
    `ServerConfig`'s default (1024) alone. Streams take all but the
    loop's reserve (`ServerConfig.stream_limit`), and the handler's
    per-slot tables are sized from it (`loop_connections`)."""
    var http2: Bool
    """`--http2` / `M0_HTTP2`: serve HTTP/2 beside HTTP/1.1 (SPEC A18), to a
    TLS client that offers it and to a cleartext one that opens with it."""
    var backlog: Int
    """`--backlog` / `M0_BACKLOG`: how many connections the kernel may queue
    before a loop accepts them (SPEC C28); -1 asks for the platform's
    `SOMAXCONN`, as every listener did before (C12). The kernel holds it
    at its own setting (`net.core.somaxconn`, `kern.ipc.somaxconn`)."""
    var queue_timeout: Int
    """`--queue-timeout` / `M0_QUEUE_TIMEOUT`: the longest a request waits
    for a handler thread, in milliseconds, before the loop answers it 503
    (SPEC E49); 0, the default, never does."""
    var executor_inflight: Int
    """`M0_EXECUTOR_INFLIGHT`: how many requests a loop hands an ASGI
    application served alone on the asyncio executor at once, never more
    than its connections (SPEC L43); -1 leaves the default, its
    connections up to `EXECUTOR_MAX_INFLIGHT`. No flag, as
    `M0_THREAD_HEADER` has none: an operator's setting for a server past
    1024 connections, and the gates' way to meet the bound with a few
    hundred sockets. `executor_inflight_for` is what a loop uses."""
    var ws_origins: List[String]
    """`--ws-origin` (repeatable) / `M0_WS_ORIGIN` (comma-separated): the
    origins a held WebSocket may be opened from beside the request's own,
    each through `normalize_ws_origin`; `*` is any (SPEC I48). Empty is
    same-origin only, the default since 1.17.0."""
    var ws_origins_from_flag: Bool
    """Whether a `--ws-origin` has been read: the first one replaces what
    `M0_WS_ORIGIN` named rather than adding to it (flag over env)."""
    var thread_header: Bool
    """`M0_THREAD_HEADER=1`: every response names the handler-pool thread
    that served it in `x-thread` (SPEC F26). Off by default; an operator's
    switch and the gates', so it has no flag."""
    var max_keepalive_requests: Int
    """`--max-keepalive-requests`: requests a keep-alive connection may carry
    before the server closes it (0 = never); -1 leaves the environment's
    `M0_MAX_KEEPALIVE_REQUESTS` or its default alone."""
    var idle_timeout: Int
    """Seconds a keep-alive connection may sit between requests; -1 leaves
    `ServerConfig`'s default (60) alone.

    0 is a MEANINGFUL value, not an unset one, which is why the sentinel is
    -1: it turns the idle sweep off, and the sweep is what bounds a
    WebSocket that this side has closed while it waits for the peer's Close
    reply (RFC 6455 5.5.1). With no sweep there is nothing to reap a peer
    that never replies, so that configuration deliberately keeps the older
    close-at-once behaviour rather than leaking the slot -- see
    `WS_CLOSE_LINGER_NS` in m0_server/loop/state.mojo.
    """
    var body_timeout: Int
    """`--body-timeout` / `M0_BODY_TIMEOUT`: seconds a request body may take
    to arrive once its headers have; -1 leaves
    `ServerConfig.body_read_timeout` (30) alone, and 0 turns the body timer
    off. A body still short at the deadline is refused -- 408 on a
    connection's first request -- and closed."""
    var env_ignored: List[String]
    """One sentence per `M0_*` value `from_env` could not use, naming the
    variable, its value and what was used instead.

    The environment stays lenient (the module docstring says why), but not
    silent: `M0_MAX_BODY=64mb` kept the 4 MB cap with nothing to say so.
    `m0serve` prints these once at startup, and `--doctor` with them.
    """
    var metrics: Bool
    var realtime: Bool
    """Hold SSE streams and WebSockets that the application approves.

    Off by default: it costs two `SSERegistry` slot arrays, a `BroadcastBus`
    and a `SharedAtomics` page, and it makes `M0-Hold` a header the server
    consumes rather than one the application may emit for its own reasons.
    """
    var reload: Bool
    """Restart workers when a watched `.py` changes. A development flag.

    Forces a supervisor even for one worker and under `--threads`, because
    something has to outlive the process it restarts.
    """
    var reload_dirs: List[String]
    """Directories `--reload` watches; empty means `--app-dir` alone."""
    var health_path: String
    """Path answered in Mojo with a liveness JSON; empty = the app owns it.

    Opt-in for the same reason: a WSGI application may already route
    `/health`, and a server that silently took the path would shadow it.
    """
    var show_help: Bool
    var pg_listen: String
    """`--pg-listen URL`: hold one Postgres `LISTEN` and publish what arrives.

    Empty, the default, starts nothing — and with it empty not one libpq
    symbol is resolved, because the library is opened at run time rather
    than linked. Given, it is worker 0's connection to the database named,
    subscribed to one well-known channel, turning `pg_notify` into a frame
    on the broadcast bus.

    The point is the writers that cannot reach the bus at all: `m0pub`
    writes descriptors the server hands down at fork, so a management
    command, a cron job, a trigger or `psql` publishes to nobody. A
    database NOTIFY is a door all of them already have.

    Needs `--realtime`, which is what creates the bus and the subscriber
    registries there would otherwise be nothing to publish INTO.
    """
    var tls_cert: String
    """`--tls-cert PATH` (`M0_TLS_CERT`): the certificate chain to serve TLS
    with, PEM, the server's certificate first. With `--tls-key`, every
    connection is TLS; neither, none is; one alone is refused."""
    var tls_key: String
    """`--tls-key PATH` (`M0_TLS_KEY`): the certificate's private key, PEM."""
    var tls: TlsContext
    """The context `main` built from the pair before the checks, the bind
    and the fork (`m0_server.tls_context.load_tls`), which `server_config`
    hands every loop. Not a flag: plain until `main` sets it."""
    var show_version: Bool
    var show_doctor: Bool
    """`--doctor`: report what this configuration would do, and start nothing.

    Set here rather than handled in `m0serve.main` alone because the parser
    must know the flag needs no positional — `m0serve --doctor` with no
    MODULE is the "is this environment sane at all" call, and it is the one
    an agent reaches for first.
    """

    def __init__(out self):
        """Hard defaults — what applies when neither flag nor env says."""
        self.module = String("")
        self.attribute = String(DEFAULT_ATTRIBUTE)
        self.attribute_explicit = False
        self.mount_prefixes = List[String]()
        self.mount_modules = List[String]()
        self.mount_attributes = List[String]()
        self.mount_explicit = List[Bool]()
        self.asgi_mounts = List[Int]()
        self.mojo_mounts = List[Int]()
        self.hold_mounts = List[Int]()
        self.protocol = String(PROTOCOL_AUTO)
        self.host = String("127.0.0.1")
        self.port = DEFAULT_PORT
        self.workers = 1
        self.threads = 1
        self.blocking_threads = 0
        self.workers_set = False
        self.threads_set = False
        self.blocking_threads_set = False
        self.handler_lifespan = True
        self.asgi_streaming = False
        self.app_dir = String(".")
        self.static_prefixes = List[String]()
        self.static_dirs = List[String]()
        self.static_cache_control = String("")
        self.static_header_names = List[String]()
        self.static_header_values = List[String]()
        self.access_log = False
        self.qos = False
        self.spawn_workers = False
        self.max_body = -1
        self.replay_frames = DEFAULT_REPLAY_FRAMES
        self.max_connections = -1
        self.backlog = -1
        self.queue_timeout = 0
        self.executor_inflight = -1
        self.ws_origins = List[String]()
        self.ws_origins_from_flag = False
        self.thread_header = False
        self.max_keepalive_requests = -1
        self.idle_timeout = -1
        self.body_timeout = -1
        self.env_ignored = List[String]()
        self.metrics = False
        self.realtime = False
        self.reload = False
        self.reload_dirs = List[String]()
        self.health_path = String("")
        self.pg_listen = String("")
        self.http2 = False
        self.tls_cert = String("")
        self.tls_key = String("")
        self.tls = TlsContext()
        self.show_help = False
        self.show_version = False
        self.show_doctor = False

    @staticmethod
    def from_env() -> Self:
        """Defaults overlaid with whatever `M0_*` variables are set.

        Delegates to `AppConfig` so the environment has exactly one parser in
        the repo; only the fields a flag can also name are taken from it.
        """
        var config = AppConfig(default_port=DEFAULT_PORT)
        var opts = Self()
        opts.host = config.host
        opts.port = config.port
        opts.workers = config.workers
        opts.threads = config.threads
        opts.blocking_threads = config.blocking_threads
        opts.workers_set = config.workers_set
        opts.threads_set = config.threads_set
        opts.blocking_threads_set = config.blocking_threads_set
        opts.access_log = config.access_log
        opts.qos = config.qos
        opts.spawn_workers = config.spawn_workers
        # m0serve's alone, read here as M0_PG_LISTEN is: the Mojo host
        # stamps no thread on its responses.
        var thread_header = getenv("M0_THREAD_HEADER", "")
        opts.thread_header = thread_header == "1" or thread_header == "true"
        # m0serve's alone for now: the Mojo host serves HTTP/1.1.
        var http2 = getenv("M0_HTTP2", "")
        opts.http2 = http2 == "1" or http2 == "true"
        # Read here rather than through `AppConfig`: this is an m0serve
        # option, not a server one, so it has no ServerConfig field to
        # reach — the same position `M0_GRANT_KEY` is in.
        opts.pg_listen = String(getenv("M0_PG_LISTEN", "").strip())
        opts.tls_cert = config.tls_cert
        opts.tls_key = config.tls_key
        # The two body limits, read with their flags' own parsers: a
        # container raises them without a start script. Not `AppConfig`'s,
        # for M0_PG_LISTEN's reason -- the Mojo host has no such flags.
        var defaults = ServerConfig()
        var raw = getenv("M0_MAX_BODY", "")
        if raw.byte_length() > 0:
            try:
                opts.max_body = parse_size(raw)
            except:
                opts.env_ignored.append(
                    _ignored(
                        "M0_MAX_BODY", raw, "a size like 4m or 4194304",
                        format_size(defaults.max_request_body_size),
                    )
                )
        raw = getenv("M0_BODY_TIMEOUT", "")
        if raw.byte_length() > 0:
            try:
                opts.body_timeout = parse_int(raw, "M0_BODY_TIMEOUT")
            except:
                opts.env_ignored.append(
                    _ignored(
                        "M0_BODY_TIMEOUT", raw, "a whole number of seconds",
                        String(defaults.body_read_timeout),
                    )
                )
        raw = getenv("M0_MAX_CONNECTIONS", "")
        if raw.byte_length() > 0:
            try:
                opts.max_connections = parse_max_connections(raw)
            except:
                opts.env_ignored.append(
                    _ignored(
                        "M0_MAX_CONNECTIONS", raw, "a whole number of connections",
                        String(defaults.max_connections),
                    )
                )
        raw = getenv("M0_BACKLOG", "")
        if raw.byte_length() > 0:
            try:
                opts.backlog = parse_backlog(raw)
            except:
                opts.env_ignored.append(
                    _ignored(
                        "M0_BACKLOG", raw, "a whole number of connections from 1 to 65535",
                        String(SOMAXCONN),
                    )
                )
        raw = getenv("M0_QUEUE_TIMEOUT", "")
        if raw.byte_length() > 0:
            try:
                opts.queue_timeout = parse_queue_timeout(raw)
            except:
                opts.env_ignored.append(
                    _ignored(
                        "M0_QUEUE_TIMEOUT", raw,
                        String(
                            "0 or a whole number of milliseconds from ",
                            QUEUE_TIMEOUT_MIN, " to ", QUEUE_TIMEOUT_MAX,
                        ),
                        String(defaults.queue_timeout_ms),
                    )
                )
        raw = getenv("M0_WS_ORIGIN", "")
        if raw.byte_length() > 0:
            try:
                for part in raw.split(","):
                    if String(part.strip()).byte_length() > 0:
                        opts.ws_origins.append(normalize_ws_origin(String(part)))
            except:
                opts.ws_origins = List[String]()
                opts.env_ignored.append(
                    _ignored(
                        "M0_WS_ORIGIN", raw,
                        "origins like https://example.com, comma-separated",
                        "same-origin only",
                    )
                )
        raw = getenv("M0_REPLAY_FRAMES", "")
        if raw.byte_length() > 0:
            try:
                opts.replay_frames = parse_replay_frames(raw)
            except:
                opts.env_ignored.append(
                    _ignored(
                        "M0_REPLAY_FRAMES", raw, "a whole number of frames",
                        String(DEFAULT_REPLAY_FRAMES),
                    )
                )
        raw = getenv("M0_EXECUTOR_INFLIGHT", "")
        if raw.byte_length() > 0:
            try:
                opts.executor_inflight = parse_executor_inflight(raw)
            except:
                opts.env_ignored.append(
                    _ignored(
                        "M0_EXECUTOR_INFLIGHT", raw,
                        "a whole number of requests, 1 or more",
                        String(
                            "as many as a loop's connections, up to ",
                            EXECUTOR_MAX_INFLIGHT,
                        ),
                    )
                )
        # What `AppConfig` read leniently, said when it fell back. A number
        # is read by its own parser (`parse_env_int`), and anything but
        # "true" or "1" is off for a switch.
        _check_int_env(opts.env_ignored, "M0_PORT", config.port)
        _check_int_env(opts.env_ignored, "M0_WORKERS", config.workers)
        _check_int_env(opts.env_ignored, "M0_THREADS", config.threads)
        _check_int_env(
            opts.env_ignored, "M0_BLOCKING_THREADS", config.blocking_threads
        )
        _check_int_env(
            opts.env_ignored, "M0_SSE_HEARTBEAT_MS", config.sse_heartbeat_ms
        )
        _check_int_env(opts.env_ignored, "M0_APP_TICK_MS", config.app_tick_ms)
        _check_int_env(
            opts.env_ignored, "M0_MAX_KEEPALIVE_REQUESTS",
            config.max_keepalive_requests,
        )
        _check_bool_env(opts.env_ignored, "M0_ACCESS_LOG")
        _check_bool_env(opts.env_ignored, "M0_QOS")
        _check_bool_env(opts.env_ignored, "M0_SPAWN_WORKERS")
        _check_bool_env(opts.env_ignored, "M0_THREAD_HEADER")
        _check_bool_env(opts.env_ignored, "M0_HTTP2")
        return opts^

    def executor_inflight_for(self, executor: Bool, max_connections: Int) -> Int:
        """The requests a loop of `max_connections` hands its asyncio
        executor at once: what `_serve_offloaded` builds the pool for and
        `--doctor` reports. An ASGI application served alone takes
        `executor_inflight` of them (SPEC L43); a mount set keeps the pool's
        `OFFLOAD_MAX_INFLIGHT`, since its lanes share the pool's tables with
        handler threads whose rings are that deep; 0 with no executor."""
        if not executor:
            return 0
        if len(self.mount_prefixes) > 0:
            return OFFLOAD_MAX_INFLIGHT
        return executor_inflight(max_connections, self.executor_inflight)

    def pool_inflight(self, executor: Bool, max_connections: Int) -> Int:
        """The jobs a loop's pool holds at once: what it is built for.

        A lone executor's is `executor_inflight_for`; handler threads take
        `OFFLOAD_MAX_INFLIGHT`, past which a request runs on the loop. Not
        with a queue timeout: the loop is what answers a request that waited
        too long, and in a view it answers nobody. So the pool then holds a
        job for every connection, which is all there can be, and no request
        runs on the loop (SPEC E49)."""
        if self.queue_timeout > 0:
            return max_connections
        var inflight = self.executor_inflight_for(executor, max_connections)
        return inflight if inflight > 0 else OFFLOAD_MAX_INFLIGHT

    def loop_connections(self) -> Int:
        """Connections one loop holds: `--max-connections` (or
        `M0_MAX_CONNECTIONS`), else `ServerConfig`'s default. What the
        handler sizes its per-slot tables by, so a slot the loop hands out
        is one they can hold."""
        if self.max_connections > 0:
            return self.max_connections
        return ServerConfig().max_connections

    def listen_backlog(self) -> Int:
        """The backlog the listener asks for: `--backlog` (or `M0_BACKLOG`),
        else the platform's `SOMAXCONN`."""
        if self.backlog > 0:
            return self.backlog
        return SOMAXCONN

    def address(self) -> String:
        """The listen address, `host:port`, an IPv6 host bracketed
        (`[::]:8000`)."""
        return join_host_port(self.host, String(self.port))

    def spec(self) -> String:
        """The `module:attribute` pair as the user would write it."""
        return self.module + ":" + self.attribute

    def served(self) -> String:
        """What this server hosts, as the banner reports it.

        The positional `module:attribute`, or every mount as
        `PREFIX=module:attribute` joined by commas (the root mount shown as
        `/`, since the empty string it is stored as would read as a typo).
        """
        if len(self.mount_prefixes) == 0:
            return self.spec()
        var out = String("")
        for i in range(len(self.mount_prefixes)):
            if i > 0:
                out += ","
            ref shown = self.mount_prefixes[i]
            out += ("/" if shown.byte_length() == 0 else shown) + "="
            out += self.mount_modules[i] + ":" + self.mount_attributes[i]
        return out^

    def scheme(self) -> String:
        """`https` once `main` has loaded a TLS context, else `http`: the
        startup line's."""
        return String("https") if self.tls.on() else String("http")

    def server_config(self, base: AppConfig) -> ServerConfig:
        """`base.server_config()` with the flags that reach `ServerConfig` applied.

        `--access-log` can only turn logging on (the environment may already
        have); `--idle-timeout` and `--metrics` are server-only tunings the
        environment cannot reach and a command line can; `--max-body` and
        `--body-timeout` arrive here with `M0_MAX_BODY` and `M0_BODY_TIMEOUT`
        already under them (`from_env`); `--max-keepalive-requests`
        overrides `M0_MAX_KEEPALIVE_REQUESTS`.

        It also writes the two notices the loop prints on the first refusal
        of each kind, naming the effective limit and the knobs that move it.
        """
        var sc = base.server_config()
        if self.access_log:
            sc.access_log = True
        if self.max_body >= 0:
            sc.max_request_body_size = self.max_body
        if self.max_connections > 0:
            sc.max_connections = self.max_connections
        if self.max_keepalive_requests >= 0:
            sc.max_keepalive_requests = self.max_keepalive_requests
        if self.idle_timeout >= 0:
            sc.idle_timeout = self.idle_timeout
        if self.body_timeout >= 0:
            sc.body_read_timeout = self.body_timeout
        sc.enable_metrics = self.metrics
        sc.tls = self.tls
        sc.http2 = self.http2
        sc.body_size_notice = String(
            "m0serve: a request body over --max-body (",
            format_size(sc.max_request_body_size),
            ") was refused with 413; raise --max-body or M0_MAX_BODY if the"
            " application expects more",
        )
        sc.body_timeout_notice = String(
            "m0serve: a request body still arriving --body-timeout (",
            sc.body_read_timeout,
            "s) after its headers was refused; raise --body-timeout or"
            " M0_BODY_TIMEOUT if clients upload that slowly",
        )
        sc.queue_timeout_ms = self.queue_timeout
        sc.queue_shed_notice = String(
            "m0serve: a request was answered 503: it had waited too long for a"
            " handler thread under --queue-timeout ", self.queue_timeout,
            " (M0_QUEUE_TIMEOUT). A request waits that many milliseconds at"
            " most, and ", self.queue_timeout // QUEUE_TARGET_SHARE,
            " once a queue has stood that long; --metrics counts them as"
            " http_requests_shed_total",
        )
        sc.stream_cap_notice = stream_cap_notice(sc, "m0serve")
        sc.slots_full_notice = slots_full_notice(sc, reclaim_from_env())
        return sc^


def slots_full_notice(sc: ServerConfig, reclaim: Bool) -> String:
    """The line m0serve prints for a loop that finds every slot in use
    (SPEC C23): `m0_http.limits.slots_full_notice`, which the Mojo host
    prints too, under m0serve's name."""
    return _slots_full_notice(sc, reclaim, "m0serve")


def parse_app_spec(spec: String) raises -> Tuple[String, String]:
    """Split `MODULE[:ATTR]`; the attribute defaults to `application`.

    `myproject.wsgi` and `myproject.wsgi:application` mean the same thing.
    An empty module, or a colon with nothing after it, is an error — both
    are typos, and importing `""` would fail five lines deep in Python with
    a message that names none of this.
    """
    var text = String(spec.strip())
    guard case .some(colon) = text.find(":") else:
        if text.byte_length() == 0:
            raise Error("missing MODULE[:ATTR]")
        return (text^, String(DEFAULT_ATTRIBUTE))
    var module = String(unsafe_from_utf8=text.as_bytes()[:colon])
    var attribute = String(unsafe_from_utf8=text.as_bytes()[colon + 1 :])
    if module.byte_length() == 0:
        raise Error("missing module before ':' in '" + text + "'")
    if attribute.byte_length() == 0:
        raise Error("missing attribute after ':' in '" + text + "'")
    return (module^, attribute^)


def parse_size(text: String) raises -> Int:
    """A byte count: plain digits or a `k`/`m`/`g` suffix (`512k`, `64M`, `1g`).

    Binary units — `k` is 1024 — because that is what every server's body
    cap means and what the 4 MB default is measured in.
    """
    var trimmed = String(text.strip())
    var n = trimmed.byte_length()
    if n == 0:
        raise Error("--max-body must be a size like 4m or 4194304, got ''")
    var last = trimmed.as_bytes()[n - 1]
    var multiplier = 1
    var digits = trimmed
    if last == UInt8(ord("k")) or last == UInt8(ord("K")):
        multiplier = 1024
    elif last == UInt8(ord("m")) or last == UInt8(ord("M")):
        multiplier = 1024 * 1024
    elif last == UInt8(ord("g")) or last == UInt8(ord("G")):
        multiplier = 1024 * 1024 * 1024
    if multiplier != 1:
        digits = String(unsafe_from_utf8=trimmed.as_bytes()[: n - 1])
    try:
        var count = parse_int(digits, "--max-body")
        # Refused before it is multiplied: `17179869184g` is 2^64, which
        # wrapped to 0 (every body a 413), and `9999999999g` to a negative
        # that left the default standing with nothing said (review W6).
        if count > Int.max // multiplier:
            raise Error("too large")
        return count * multiplier
    except:
        raise Error(
            "--max-body must be a size like 4m or 4194304, got '" + text + "'"
        )


def parse_max_connections(text: String) raises -> Int:
    """`--max-connections`: a whole number of connections, 1 or more. The
    ceiling is `flag_checks`' (78), since a number above it can be read."""
    var count: Int
    try:
        count = parse_int(String(text.strip()), "--max-connections")
    except:
        count = 0
    if count < 1:
        raise Error(
            "--max-connections must be a whole number of connections, 1 or"
            " more, got '" + text + "'"
        )
    return count


comptime BACKLOG_MAX = 65535
"""The most `--backlog` takes: past every platform's limit on the queue,
which the kernel holds a backlog to anyway."""


def parse_backlog(text: String) raises -> Int:
    """`--backlog`: a whole number of connections from 1 to `BACKLOG_MAX`.
    The kernel holds it at its own setting where that is lower."""
    var count: Int
    try:
        count = parse_int(String(text.strip()), "--backlog")
    except:
        count = 0
    if count < 1 or count > BACKLOG_MAX:
        raise Error(
            "--backlog must be a whole number of connections from 1 to "
            + String(BACKLOG_MAX) + ", got '" + text + "'"
        )
    return count


comptime QUEUE_TIMEOUT_MIN = 10
"""The least `--queue-timeout` takes, in milliseconds. The loop looks at a
queue every `POOL_WAKE_WAIT_MS` and holds a standing one to a tenth of the
timeout, and a tenth of less is under one look."""

comptime QUEUE_TIMEOUT_MAX = 600_000
"""The most `--queue-timeout` takes: ten minutes, past any client's."""


def parse_queue_timeout(text: String) raises -> Int:
    """`--queue-timeout`: milliseconds, 0 for never."""
    var ms: Int
    try:
        ms = parse_int(String(text.strip()), "--queue-timeout")
    except:
        ms = -1
    if ms != 0 and (ms < QUEUE_TIMEOUT_MIN or ms > QUEUE_TIMEOUT_MAX):
        raise Error(
            String(
                "--queue-timeout must be 0 (never) or a whole number of"
                " milliseconds from ", QUEUE_TIMEOUT_MIN, " to ",
                QUEUE_TIMEOUT_MAX, ", got '", text, "'",
            )
        )
    return ms


def parse_executor_inflight(text: String) raises -> Int:
    """`M0_EXECUTOR_INFLIGHT`: a whole number of requests, 1 or more."""
    var count: Int
    try:
        count = parse_int(String(text.strip()), "M0_EXECUTOR_INFLIGHT")
    except:
        count = 0
    if count < 1:
        raise Error(
            "M0_EXECUTOR_INFLIGHT must be a whole number of requests, 1 or"
            " more, got '" + text + "'"
        )
    return count


def parse_replay_frames(text: String) raises -> Int:
    """`--replay-frames`: a whole number of frames, 0 for no journal."""
    var frames: Int
    try:
        frames = parse_int(String(text.strip()), "--replay-frames")
    except:
        raise Error(
            "--replay-frames must be a whole number of frames (0 = none),"
            " got '" + text + "'"
        )
    if frames < 0:
        raise Error(
            "--replay-frames must be a whole number of frames (0 = none),"
            " got '" + text + "'"
        )
    return frames


def _is_tchar(b: UInt8) -> Bool:
    """A header name's byte, RFC 9110 §5.6.2: a letter, a digit, or one of
    ``!#$%&'*+-.^_`|~``."""
    if (b >= UInt8(ord("a")) and b <= UInt8(ord("z"))) or (
        b >= UInt8(ord("A")) and b <= UInt8(ord("Z"))
    ):
        return True
    if b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
        return True
    var punct = "!#$%&'*+-.^_`|~".as_bytes()
    for i in range(len(punct)):
        if b == punct[i]:
            return True
    return False


def static_header_is_the_servers(lower: String) -> Bool:
    """Whether a static response sets `lower` itself, so a
    `--static-header` naming it is refused: framing, the representation's
    own metadata, and the 405's `Allow`. `cache-control` is refused apart,
    pointing to its own flag."""
    return (
        lower == "content-length"
        or lower == "content-type"
        or lower == "content-range"
        or lower == "transfer-encoding"
        or lower == "etag"
        or lower == "last-modified"
        or lower == "accept-ranges"
        or lower == "date"
        or lower == "connection"
        or lower == "allow"
    )


def parse_static_header(
    text: String, taken: List[String]
) raises -> Tuple[String, String]:
    """`Name: value` for `--static-header`, refused here rather than sent
    wrong. `taken` is the names already given.

    Refused: no colon; a name that is not a token; a control character
    anywhere (CR, LF and NUL above all: the fork drops such a header at the
    wire, so it would vanish silently, and CR LF is how a header is
    smuggled); a name given twice, in any case; a name the static server
    sets itself; and `Cache-Control`, which `--static-cache-control` owns
    and sends only on successes. Whitespace around the name and the value
    is trimmed, as a field's is (RFC 9110 §5.5).
    """
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        var b = bytes[i]
        if (b < 0x20 and b != 0x09) or b == 0x7F:
            raise Error(
                "--static-header must not contain a control character"
                " (CR, LF, NUL ...)"
            )
    guard case .some(colon) = text.find(":") else:
        raise Error(
            "--static-header expects 'Name: value', got '" + text + "'"
        )
    var name = String(String(unsafe_from_utf8=bytes[:colon]).strip())
    var value = String(String(unsafe_from_utf8=bytes[colon + 1 :]).strip())
    var name_bytes = name.as_bytes()
    if len(name_bytes) == 0:
        raise Error(
            "--static-header expects 'Name: value', got '" + text + "'"
        )
    for i in range(len(name_bytes)):
        if not _is_tchar(name_bytes[i]):
            raise Error(
                "--static-header name '" + name + "' is not a header name"
                " (letters, digits and !#$%&'*+-.^_`|~ only)"
            )
    var lower = name.lower()
    if lower == "cache-control":
        raise Error(
            "--static-header cannot set Cache-Control; use"
            " --static-cache-control, which sends it on successes only"
        )
    if static_header_is_the_servers(lower):
        raise Error(
            "--static-header cannot set " + name
            + ": the static server sets it on its own responses"
        )
    for i in range(len(taken)):
        if taken[i].lower() == lower:
            raise Error("--static-header names " + name + " twice")
    return (name^, value^)


def static_header_set(opts: ServeOptions) -> Headers:
    """The `--static-header`s as the `Headers` a `StaticFiles` takes."""
    var out = Headers()
    for i in range(len(opts.static_header_names)):
        out[opts.static_header_names[i]] = opts.static_header_values[i]
    return out^


def format_size(n: Int) -> String:
    """A byte count as `parse_size` reads it, in its largest exact unit.

    4194304 is `4m`, 1536 is `1536` rather than `1.5k`: the notice and the
    warnings that print it name a value the user can paste back.
    """
    comptime K = 1024
    if n > 0:
        if n % (K * K * K) == 0:
            return String(n // (K * K * K)) + "g"
        if n % (K * K) == 0:
            return String(n // (K * K)) + "m"
        if n % K == 0:
            return String(n // K) + "k"
    return String(n)


def _ignored(name: String, raw: String, wanted: String, used: String) -> String:
    """The `env_ignored` sentence: the variable, its value, what was used."""
    return String("ignoring ", name, "='", raw, "', not ", wanted, "; using ", used)


def _check_int_env(mut ignored: List[String], name: String, used: Int):
    """Note `name` when `AppConfig` fell back from it: set, and not a number
    `parse_env_int` reads -- not digits, or too large for an `Int` (review
    record LF49), which the note says by naming the largest."""
    var raw = getenv(name, "")
    if raw.byte_length() == 0 or parse_env_int(raw):
        return
    var wanted = String("a whole number up to ", Int.max)
    for b in raw.as_bytes():
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            wanted = String("a whole number")
            break
    ignored.append(_ignored(name, raw, wanted, String(used)))


def _check_bool_env(mut ignored: List[String], name: String):
    """Note `name` when it is set to something `AppConfig` reads as off
    without meaning it: anything but `true`, `1`, `false` and `0`."""
    var raw = getenv(name, "")
    if (
        raw.byte_length() > 0
        and raw != "true" and raw != "1" and raw != "false" and raw != "0"
    ):
        ignored.append(_ignored(name, raw, "true, 1, false or 0", "off"))


def zero_config_topology(opts: ServeOptions) -> Bool:
    """Whether the user said nothing at all about topology.

    True only when none of `--workers`/`--threads`/`--blocking-threads` (or
    their `M0_*` variables) were given — including at their default values:
    `M0_WORKERS=1` is a choice, and a choice disables the auto default.
    """
    return not (
        opts.workers_set or opts.threads_set or opts.blocking_threads_set
    )


def default_blocking_threads(cpus: Int) -> Int:
    """The zero-config handler-pool size: `min(max(cpus, 1), 8)`.

    Floored at one because a broken CPU probe must not disable the pool
    the caller already decided to start; capped because the parallelism a
    handler pool buys is waiting, and past eight threads per loop the extra
    interpreters' worth of handler state buys nothing (see
    `MAX_AUTO_BLOCKING_THREADS`).
    """
    var floored = cpus if cpus > 1 else 1
    if floored > MAX_AUTO_BLOCKING_THREADS:
        return MAX_AUTO_BLOCKING_THREADS
    return floored


def resolve_blocking_threads(
    opts: ServeOptions, is_asgi: Bool, cpus: Int
) -> Int:
    """The handler-pool size actually used, after zero-config kicks in.

    Explicit topology wins — any of the three flags or variables, at any
    value, keeps `opts.blocking_threads` verbatim — with ONE exception,
    `pool_is_default`: a mount set that cannot be served without handler
    threads gets the default pool unless `--blocking-threads` itself was
    given. An unmounted `--realtime` is a WSGI app like any other here and
    gets the same pool: a hold taken on a pool thread is forwarded to the
    loop's registries, for SSE and WebSockets alike
    (docs/notes/hold-on-a-pool-thread.md), and a realtime app is where one
    slow view costs the most, because the connections it stalls are held
    streams. It used to answer 0 -- the single loop the demo's smokes were
    written against -- so the Quickstart's own command ran every view on
    the loop, measured on textshelf as a 1 543 ms fast-path p50 against
    0.3 ms with a pool; `--blocking-threads 0` is the explicit way back to
    that shape (SPEC E20 serves it). A **mounted** `--realtime` follows the
    mount rule below instead: its WSGI mounts need pool threads whatever
    the flag, because those threads are the only workers parked on their
    lanes. A zero-config WSGI app gets a small pool: one slow view
    must not stall every connection out of the box. A zero-config ASGI app
    gets NO pool, because it gets the asyncio executor instead
    (`use_asgi_executor`) — its concurrency is the application's own
    awaits, and pool threads would only multiply interpreter-side handler
    state for nothing.

    A **mounted** server is decided per mount rather than per process: if
    any mount is WSGI it needs a pool, whatever the others are, because its
    handler threads are the only workers parked on its lane. `is_asgi` for
    a mounted server means "some mount is ASGI" and answers a different
    question — which lane the executor takes — so it must not zero the pool
    here.
    """
    if not pool_is_default(opts):
        return opts.blocking_threads
    if len(opts.mount_prefixes) > 0:
        # Counted, not inferred by subtraction: a Mojo mount is neither
        # ASGI nor WSGI and must not conjure a pool of WSGI handler threads
        # -- `_serve_offloaded` starts none when no mount is WSGI. It does
        # need threads of its own, though, and those are sized by this same
        # number: an ASGI mount beside a Mojo one used to answer 0 here,
        # start `MojoPool(0)`, and leave every request to the Mojo mount
        # parked on a lane nothing reads.
        #
        # And never fewer threads than mounts of a kind. Each thread parks
        # on ONE lane, dealt round-robin, so a pool smaller than its lane
        # count leaves a mount with no thread at all -- ten WSGI mounts on
        # an eight-core host, or two on one core. The cap on the default is
        # about waiting parallelism; it cannot be allowed to decide that a
        # mount is never served.
        var wsgi = len(wsgi_lanes(opts))
        var compiled = compiled_mount_threads_needed(opts)
        if wsgi == 0 and compiled == 0:
            return 0
        var n = default_blocking_threads(cpus)
        if wsgi > n:
            n = wsgi
        if compiled > n:
            n = compiled
        return n
    if is_asgi:
        return 0
    return default_blocking_threads(cpus)


def use_asgi_executor(opts: ServeOptions, is_asgi: Bool) -> Bool:
    """Whether this deployment runs the per-loop asyncio executor.

    The executor is ASGI's default concurrency: requests overlap wherever
    the application awaits, uvicorn's shape. It engages whenever the app
    is ASGI and no handler pool is in play — which zero-config guarantees
    (`resolve_blocking_threads` answers 0 for ASGI) and an explicit
    `--blocking-threads 0` also selects. An explicit `--blocking-threads
    N>0` with an ASGI app keeps the Phase-1 buffered pool instead — the
    documented escape hatch while the executor is young. Call AFTER
    `resolve_blocking_threads`'s answer has been written back into
    `opts.blocking_threads`.
    """
    # A mounted server routes by lane, so one executor per ASGI mount
    # serves the async ones while pool threads serve the sync ones;
    # `asgi_mounts` names them and the blocking-threads count is about
    # the pool, not about whether executors run at all.
    if len(opts.mount_prefixes) > 0:
        # `--realtime` no longer zeroes this: under `--mount` the flag is
        # per-mount in effect — WSGI mounts take holds, ASGI mounts stream
        # through their own executor, and the loop tells the two apart by
        # lane (`OffloadPool.slot_is_executor`).
        return len(opts.asgi_mounts) > 0
    return is_asgi and not opts.realtime and opts.blocking_threads == 0


def use_loop_inversion(opts: ServeOptions, executor: Bool, pool_count: Int) -> Bool:
    """Whether the Mojo event loop runs INSIDE the executor's asyncio loop
    on one thread (`M0_INVERTED=1`) rather than beside it on two.

    One predicate so `main` and `--doctor` cannot disagree about which
    loop a deployment gets. `--doctor` reported `mode: single` for both
    shapes before this existed, so the two were indistinguishable from
    outside the process -- only the startup banner said which.

    `executor` is `use_asgi_executor`'s answer -- the asyncio executor
    serves this deployment -- and the rest are the inversion's own
    topology conditions: unmounted, no handler pool, no `--realtime`,
    because those are the shapes `serve_inverted` implements. It stays behind the
    variable and is NOT chosen automatically, even where it measures
    faster (one usable CPU: 1.14x the pump at saturation,
    docs/notes/inversion-on-a-constrained-box.md). Picking it by detected
    core count would switch EXECUTION MODELS on the environment rather
    than a parameter within one, would put the less-exercised path in the
    most constrained deployments, and would silently change model the day
    an application adds a mount, a pool or a hold. The note argues it at
    length; the short version is that a 14 % saturation gain does not buy
    those three.
    """
    return (
        loop_inversion_topology(opts, executor, pool_count)
        and getenv("M0_INVERTED", "") == "1"
    )


def loop_inversion_topology(
    opts: ServeOptions, executor: Bool, pool_count: Int
) -> Bool:
    """Whether this deployment's SHAPE is one `serve_inverted` implements,
    ignoring the variable.

    Split from `use_loop_inversion` so it can be tested: a portable test
    cannot set the process's environment and still be a pure unit test, so
    without this the topology conditions would be the unguarded half --
    the same reason `clamp_cpus` exists beside `usable_cpus`.
    """
    return (
        executor
        and len(opts.mount_prefixes) == 0
        and pool_count == 0
        and not opts.realtime
    )


def _in(indexes: List[Int], i: Int) -> Bool:
    for k in range(len(indexes)):
        if indexes[k] == i:
            return True
    return False


def wsgi_lanes(opts: ServeOptions) -> List[Int]:
    """The lanes the WSGI handler pool serves: neither ASGI nor Mojo.

    Here rather than beside its caller because BOTH execution modes deal
    the same lanes: prefork's `_serve_offloaded` and the `--threads`
    serving loop must partition the mounts identically, or a job reaches a
    worker that cannot run it.

    This used to read "every mount except the ASGI ones", which was correct
    while there were two kinds and silently wrong the moment there were
    three: a Mojo lane would have been dealt to `WSGIHandler.make` with
    `only_mount` naming a Python module that does not exist. Ask what a
    mount IS, never what it is not.
    """
    var lanes = List[Int]()
    for i in range(len(opts.mount_prefixes)):
        if not _in(opts.asgi_mounts, i) and not is_compiled_mount(opts, i):
            lanes.append(i)
    return lanes^


def mojo_lanes(opts: ServeOptions) -> List[Int]:
    """The lanes the `MojoMount` pool serves. Its threads never touch Python."""
    return opts.mojo_mounts.copy()


def hold_lanes(opts: ServeOptions) -> List[Int]:
    """The lanes the `HoldMount` pool serves: `--mount PREFIX=hold`."""
    return opts.hold_mounts.copy()


def is_compiled_mount(opts: ServeOptions, i: Int) -> Bool:
    """Whether mount `i` is a compiled-in handler (`mojo` or `hold`) rather
    than an importable Python object -- nothing to detect, nothing to
    import, and never dealt to a WSGI thread."""
    return _in(opts.mojo_mounts, i) or _in(opts.hold_mounts, i)


def has_python_mount(opts: ServeOptions) -> Bool:
    """Whether any mount is a Python application at all (WSGI or ASGI)."""
    for i in range(len(opts.mount_prefixes)):
        if not is_compiled_mount(opts, i):
            return True
    return False


def has_wsgi_mount(opts: ServeOptions) -> Bool:
    """Whether any mount is WSGI — asked positively, see `wsgi_lanes`."""
    return len(wsgi_lanes(opts)) > 0


def mounts_need_threads(opts: ServeOptions) -> Bool:
    """Whether this mount set can only be served with handler threads.

    A compiled mount (`mojo`, `hold`) is served by a `MojoPool` and by
    nothing else, and an ASGI mount puts the loop on the offloaded path,
    where a WSGI mount beside it is served from its lane and nowhere else.
    Neither set has the inline shape -- the loop calling the application
    itself -- that "no pool" otherwise means. The ASGI half is known only
    after detection; the compiled half is in the flags.
    """
    if len(opts.mount_prefixes) == 0:
        return False
    if compiled_mount_threads_needed(opts) > 0:
        return True
    return len(opts.asgi_mounts) > 0 and has_wsgi_mount(opts)


def pool_is_default(opts: ServeOptions) -> Bool:
    """Whether the pool size is the server's to choose.

    With no topology flag at all, always. With `--workers` or `--threads`
    but no `--blocking-threads`, only for a mount set that cannot be served
    without threads (`mounts_need_threads`). The rule that explicit
    topology turns the zero-config pool off exists to keep one shape
    reachable: `--workers N` with no pool, the loop calling the application
    inline, which the mixed-workload benchmark measures. A mount set with a
    compiled mount, or an ASGI mount beside a WSGI one, has no inline shape
    to keep, so there the rule only turned `--workers 4 --mount /=django
    --mount /native=mojo` into a refusal. `--blocking-threads` itself stays
    authoritative at any value: too few for the mounts is refused, never
    raised.
    """
    if zero_config_topology(opts):
        return True
    return not opts.blocking_threads_set and mounts_need_threads(opts)


def supervised(opts: ServeOptions) -> Bool:
    """Whether a supervisor process forks this server's workers.

    `--workers N` above 1, or `--reload`, which supervises even one worker
    -- and the one child `--threads` runs in -- because something has to
    outlive the process it restarts. `main` forks on it, and every rule
    about what a forked child cannot do asks it through
    `forks_without_exec`, so the two cannot disagree. It was spelled out
    four times -- `main`, the pg-listen refusal, the parallel-runtime
    refusal and the doctor's report of it -- and a spelling that tested
    `workers > 1` alone let `--reload` through the pg-listen refusal into
    the crash loop that refusal exists to prevent. A spawned worker is
    supervised and supervises nothing; that is a fact about the process
    (`spawned_worker_index`), not about the configuration, and `main`
    applies it on top.
    """
    return opts.workers > 1 or opts.reload


def forks_without_exec(opts: ServeOptions) -> Bool:
    """Whether a worker runs in a child forked without exec: `supervised`,
    and not `--spawn-workers`, whose worker execs this binary afresh, which
    is the escape every platform-runtime rule names."""
    return supervised(opts) and not opts.spawn_workers


def tls_wanted(opts: ServeOptions) -> Bool:
    """Whether either half of the TLS pair was given: the TLS rule reads
    the pair, and the caller loads it, exactly then."""
    return opts.tls_cert.byte_length() > 0 or opts.tls_key.byte_length() > 0


def pg_listen_forked(opts: ServeOptions, macos: Bool) -> Bool:
    """Whether this configuration would connect to libpq in a forked child.

    macOS only, and measured rather than assumed: `PQconnectdb` calls
    `pg_GSS_have_cred_cache`, which reaches libgssapi_krb5 and then
    CoreFoundation, and Objective-C aborts a forked child rather than run in
    one. The observed shape is the worker killed by signal 9 and respawned
    until the supervisor gives up -- a churning worker and dropped
    connections, the disguise CLAUDE.md records for `urlopen` and
    `_scproxy`. Linux has no such abort, so it is not refused there, and
    `macos` arrives from the caller (`CheckFacts.macos`) so the test pins
    both platforms' answers on either. "Forked" is `forks_without_exec`,
    never the worker count alone.
    """
    return macos and len(opts.pg_listen.as_bytes()) > 0 and forks_without_exec(opts)


def parallel_runtime_forked(opts: ServeOptions, linked: Bool) -> Bool:
    """Whether this configuration would run MAX's parallel runtime in a
    forked child, which never returns from a `parallelize` (SPEC E33).

    One predicate for `main` and `--doctor`, in `pg_listen_forked`'s shape
    and for its reason: "forked" is `forks_without_exec`, and
    `--spawn-workers` is the escape, because the worker execs and the
    runtime starts fresh in the new image (measured in
    docs/notes/m0serve-and-the-runtime-a-fork-cannot-carry.md: a forked
    worker answers `/par/ser` and never `/par/par`, and both exec'd
    workers answer it). `linked` arrives from the caller so both gather
    the fact once, through `m0_http.parallel_runtime_linked`, the function
    the Mojo host reads -- and so `test_cli.mojo` can supply it by hand in
    a binary that links nothing. Both platforms: the fork rule this rests
    on is the runtime's, not the kernel's.
    """
    return linked and forks_without_exec(opts)


def serves_offloaded(opts: ServeOptions, executor: Bool, blocking_threads: Int) -> Bool:
    """Whether a loop hands requests to threads -- an asyncio executor or a
    WSGI handler pool -- rather than calling the application itself.

    ONE answer for prefork's `main` and for every `--threads` loop, which
    asked it as two expressions: `main` added a mounted mix of ASGI and
    WSGI, the threaded loop the ASGI lanes, and both reduce to this,
    because a mounted server's `executor` is exactly "some mount is ASGI"
    (`use_asgi_executor`). The ASGI lanes are named anyway, so the answer
    does not rest on that equivalence.
    """
    return executor or blocking_threads > 0 or len(opts.asgi_mounts) > 0


def pool_thread_count(opts: ServeOptions, executor: Bool, blocking_threads: Int) -> Int:
    """How many WSGI handler threads a loop starts behind its pool.

    The rule both execution modes deal by (`wire_offload`). Mounted, the
    pool serves the WSGI lanes and nothing else, so a mount set with none
    starts NO pool whatever the count says: its threads would be dealt lane
    -1, which is lane 0 -- on a server whose first mount is Mojo or ASGI,
    that mount's lane, and its jobs taken by threads holding a
    `WSGIHandler` for an application that was never imported. The guard
    used to exist in prefork's `_serve_offloaded` alone; the threaded loop
    was only safe because the refusals in front of it (a compiled mount
    under `--threads`, a mount set with no Python) left it no way to get
    there. Unmounted, an ASGI application's executor takes the lane and the
    pool is off; a WSGI one gets the count it was given.
    """
    if len(opts.mount_prefixes) > 0:
        return blocking_threads if has_wsgi_mount(opts) else 0
    return 0 if executor else blocking_threads


def compiled_mount_threads_needed(opts: ServeOptions) -> Int:
    """The fewest `--blocking-threads` that leave no compiled mount unserved.

    The `mojo` mounts get one `MojoPool` and the `hold` mounts another, each
    of `--blocking-threads` threads dealt round-robin over its own lanes,
    and a thread parks on exactly one lane. So a kind with K mounts needs K
    threads, and the answer is the larger kind's count. Known from the
    flags alone -- a compiled mount is never detected -- which is what lets
    the refusal built on it run before the fork.
    """
    var n = len(opts.mojo_mounts)
    if len(opts.hold_mounts) > n:
        n = len(opts.hold_mounts)
    return n


def wsgi_lanes_unserved(
    opts: ServeOptions, executor: Bool, blocking_threads: Int
) -> Int:
    """How many WSGI mounts would have no handler thread to serve them.

    Only a mounted server on the offloaded loop has lanes to leave empty:
    that is any mount set with an ASGI mount (`executor`) or a pool
    (`blocking_threads > 0`). Without either, the loop's own handler
    answers every WSGI mount inline through `app_for`, and zero threads is
    the configuration rather than a hole in it.

    On the offloaded loop the pool's threads are dealt round-robin over the
    WSGI lanes and a job submitted to a lane with no thread is never taken:
    the request hangs to the client's timeout, and the slot is never swept
    because a job is in flight on it. Measured before this check existed
    with `--blocking-threads 1` and two WSGI mounts (the second never
    answered) and with an ASGI mount beside a WSGI one under `--workers 2`
    (the WSGI mount never answered). Needs detection, since which mounts
    are WSGI is decided by importing them, so `main` asks after the resolve
    and refuses with `EXIT_CONFIG`, which the supervisor does not respawn.
    """
    if len(opts.mount_prefixes) == 0:
        return 0
    var wsgi = len(wsgi_lanes(opts))
    if wsgi == 0:
        return 0
    if not executor and blocking_threads == 0:
        return 0
    if blocking_threads >= wsgi:
        return 0
    return wsgi - blocking_threads


def asgi_mount_names(opts: ServeOptions) -> String:
    """`/app,/api` — the mounts whose lanes executors read, for the banner."""
    var out = String("")
    for k in range(len(opts.asgi_mounts)):
        if k > 0:
            out += ","
        ref prefix = opts.mount_prefixes[opts.asgi_mounts[k]]
        out += "/" if prefix.byte_length() == 0 else prefix
    return out^


def effective_cpus() -> Int:
    """Logical CPU count via `sysconf(_SC_NPROCESSORS_ONLN)`; 1 on failure.

    `sysconf` rather than a Python `os.cpu_count()` because the count is
    needed before the fork, and the fork must precede the first Python
    call. The constant differs per platform (glibc 84, macOS 58).
    """
    var count = external_call["sysconf", Int](Int(SC_NPROCESSORS_ONLN))
    return count if count > 0 else 1


def _read_small_file(path: String) -> String:
    """A whole small text file, or "" if it cannot be read.

    `open` and read-to-EOF rather than a `stat`-sized read: every file this
    is used on lives in `/proc` or `/sys`, which report a size of 0 and
    yield their contents only when read. Verified on the toolchain --
    `/proc/self/status` reads 1128 bytes against a stat size of 0 -- and it
    is why nothing here binds `read(2)` itself. On macOS none of these
    paths exist and the raise is the answer: every caller reads "" as "no
    limit expressed here".
    """
    try:
        with open(path, "r") as f:
            return f.read()
    except:
        return String("")


def parse_cpus_allowed(text: String) -> Int:
    """CPUs in `/proc/self/status`'s `Cpus_allowed:` mask; 0 if absent.

    The mask is hex, most significant group first, 32-bit groups separated
    by commas (`ffffffff,ffffffff`), so the count is a popcount over the hex
    digits and the grouping does not matter. `Cpus_allowed_list` would need
    range parsing for the same answer.

    Byte-wise, not codepoint-wise: the field is ASCII hex by definition, and
    a byte scan needs no decoder. A pure function of the file's text so it
    can be tested without a process that is actually pinned -- the shape
    `spec_sheet.py` and `shim_ownership.py` use for the same reason.
    """
    comptime KEY = "Cpus_allowed:"
    var lines = text.split("\n")
    for i in range(len(lines)):
        ref line = lines[i]
        if not line.startswith(KEY):
            continue
        # The trailing colon in KEY is load-bearing: `/proc/self/status`
        # also carries `Cpus_allowed_list:`, which this prefix does not
        # match, so the mask line is picked and the range line is not.
        var b = line.as_bytes()
        var bits = 0
        for j in range(KEY.byte_length(), len(b)):
            var c = Int(b[j])
            var v = -1
            if c >= ord("0") and c <= ord("9"):
                v = c - ord("0")
            elif c >= ord("a") and c <= ord("f"):
                v = c - ord("a") + 10
            elif c >= ord("A") and c <= ord("F"):
                v = c - ord("A") + 10
            if v < 0:
                continue          # whitespace and the group commas
            while v > 0:
                bits += v & 1
                v >>= 1
        return bits
    return 0


def _ceil_div(a: Int, b: Int) -> Int:
    return (a + b - 1) // b if b > 0 else 0


def parse_cgroup_cpu_max(text: String) -> Int:
    """CPUs from a cgroup **v2** `cpu.max` (`"<quota> <period>"`); 0 if none.

    `"max <period>"` is cgroup v2 for unlimited and answers 0, which every
    caller reads as "this file expresses no limit". A fractional quota
    rounds UP: `--cpus 1.5` may run 2 runnable threads at once, and a count
    used to SIZE things should not claim fewer than can actually run.
    """
    var parts = text.strip().split(" ")
    if len(parts) < 2:
        return 0
    if parts[0] == "max":
        return 0
    try:
        var quota = Int(parts[0])
        var period = Int(parts[1])
        if quota <= 0 or period <= 0:
            return 0
        return _ceil_div(quota, period)
    except:
        return 0


def parse_cgroup_v1_quota(quota_text: String, period_text: String) -> Int:
    """CPUs from cgroup **v1**'s `cpu.cfs_quota_us` / `cpu.cfs_period_us`.

    v1 spells unlimited as a quota of -1. Same rounding rule as v2.
    """
    try:
        var quota = Int(quota_text.strip())
        var period = Int(period_text.strip())
        if quota <= 0 or period <= 0:
            return 0
        return _ceil_div(quota, period)
    except:
        return 0


def cgroup_cpu_quota() -> Int:
    """The container CPU limit in whole CPUs, or 0 where none is expressed.

    v2 first (`/sys/fs/cgroup/cpu.max`), then v1. In a container the cgroup
    namespace makes these the container's OWN files, so no path walking is
    needed; on a host the v2 root has no `cpu.max` and the answer is 0.
    """
    var v2 = parse_cgroup_cpu_max(_read_small_file("/sys/fs/cgroup/cpu.max"))
    if v2 > 0:
        return v2
    return parse_cgroup_v1_quota(
        _read_small_file("/sys/fs/cgroup/cpu/cpu.cfs_quota_us"),
        _read_small_file("/sys/fs/cgroup/cpu/cpu.cfs_period_us"),
    )


def clamp_cpus(online: Int, affinity: Int, quota: Int) -> Int:
    """Whichever CPU bound binds first, never below 1.

    `affinity` and `quota` use 0 for "this mechanism expresses no limit",
    which is what both readers answer when their file is absent (macOS, a
    host with no cgroup v2 root `cpu.max`) or says unlimited (`max`, or
    v1's `-1`). A limit ABOVE the online count is not a limit.

    Split out from `usable_cpus` so the composition is a pure function and
    can be tested: a portable test cannot pin its own process, so without
    this the clamp itself would be the one unguarded line here -- verified
    by reverting it, which no test caught until this existed.
    """
    var n = online
    if affinity > 0 and affinity < n:
        n = affinity
    if quota > 0 and quota < n:
        n = quota
    return n if n >= 1 else 1


def usable_cpus() -> Int:
    """The CPUs this PROCESS may use: online, affinity and quota, whichever
    binds first. Never below 1.

    `effective_cpus` answers how many CPUs the MACHINE has online, which is
    not the same question and in a container is not the same number. Both
    of the ways a deployment is actually limited are invisible to it,
    measured 2026-09-08 in a Linux container:

    - **affinity** (`taskset`, Kubernetes' static CPU manager) -- pinned to
      one CPU, `sysconf` still answered 8 while the kernel answered 1;
    - **quota** (`docker run --cpus 1`, Kubernetes `limits.cpu`) -- the
      usual mechanism, and the one nothing else reveals: `nproc` answered
      8, `sysconf` answered 8, and only `cpu.max` (`100000 100000`) said
      1.0.

    So this is what a decision about the process's own CPU budget must
    ask, and `--doctor` reports it beside `cpus` so the two questions stay
    distinct rather than one silently standing in for the other.

    It deliberately does NOT size the handler pool -- see `pool_cpus`.
    """
    return clamp_cpus(
        effective_cpus(),
        parse_cpus_allowed(_read_small_file("/proc/self/status")),
        cgroup_cpu_quota(),
    )


def performance_cpus() -> Int:
    """Cores worth sizing CPU-bound work to: the performance cores on Apple
    Silicon, every logical CPU elsewhere.

    `sysconf` counts the efficiency cores too, and on an M4 that is 10 for
    a machine with 4 cores that serve at full speed (docs/BENCHMARKS.md
    measured an E-core at about a quarter of a P-core on this workload).
    The stdlib's `num_performance_cores` reads `hw.perflevel0.logicalcpu`;
    a Linux box has one performance level, so this is `effective_cpus`
    there and the two counts agree. A runtime probe, not a compile-time
    one: the wheel is built for the oldest Apple Silicon and runs on all
    of them, and the P-core count is a property of the machine it lands
    on, not of the build.
    """
    comptime if CompilationTarget.is_macos():
        var n = num_performance_cores()
        return n if n > 0 else effective_cpus()
    else:
        return effective_cpus()


def pool_cpus() -> Int:
    """The core count the zero-config handler pool is sized from.

    Every logical CPU, on every platform -- NOT the performance-core count,
    although the M4 that raised the question has 4 of those and 10 logical
    CPUs. Measured 2026-09-04 on that machine, pools of 4 and 8 threads tie:
    a CPU-bound view holding the GIL for 1 ms served about 970 requests per
    second with either, which is the GIL's ceiling and not the pool's, and
    hello-world differed only inside the run-to-run noise. A pool thread's
    parallelism is WAITING -- a thread parked in a view holds no core -- so
    the count that matters is how many views may wait at once, and the
    efficiency cores are as good as any for that. What the P-core count
    does steer is PLACEMENT, through `--qos`; `--doctor` reports it beside
    this count so the two questions stay distinct. One function, so the
    policy has one home to change if a measurement ever says otherwise.

    **Deliberately `effective_cpus`, not `usable_cpus`**, although the
    latter is the truthful count of what this process may run on. The
    obvious reading of a one-CPU container -- eight handler threads is
    seven too many -- is wrong, measured 2026-09-08 on bare WSGI pinned to
    one CPU: the zero-config pool of eight served 77,097 rps against one
    thread's 77,738 at 16 connections (0.99x, inside the noise) and
    **155,740 against 142,159 at 256 (1.10x, a gain)**. It is the same
    reason as the paragraph above -- a pool thread's parallelism is
    WAITING, and how many views may wait at once has nothing to do with
    the CPU budget -- and the elastic wake rules
    (docs/notes/elastic-pool.md) are what stopped the extra threads
    costing anything. What the over-sized pool does cost is memory, about
    17 MB of RSS for seven more bridges (52.8 MB against 35.5), which is a
    footprint question and not this function's.
    """
    return effective_cpus()


def apple_target() -> String:
    """The Apple Silicon generation this binary was COMPILED for; "" off macOS.

    A compile-time fact, deliberately: the portable wheel answers `m1` on
    every Mac it runs on, because `build-serve` pins `--target-cpu` to the
    oldest Apple Silicon so one artifact runs on all of them, while
    `build-serve-native` answers the build host's generation. Comparing
    this line to `sysctl machdep.cpu.brand_string` says which of the two
    a binary is, which nothing else about it reveals.
    """
    comptime if CompilationTarget.is_macos():
        comptime if CompilationTarget.is_apple_m1():
            return String("m1")
        elif CompilationTarget.is_apple_m2():
            return String("m2")
        elif CompilationTarget.is_apple_m3():
            return String("m3")
        elif CompilationTarget.is_apple_m4():
            return String("m4")
        else:
            return String("other")
    else:
        return String("")


def discovery_specs(module: String) -> List[String]:
    """The `MODULE:ATTR` specs a bare MODULE tries, in order.

    Zero-config discovery: `m0serve myproject` should find a Django
    project's `asgi.py`/`wsgi.py` and a FastHTML/FastAPI `main.py` without
    the user learning either convention. The given module with the default
    attribute stays first — today's behavior — and the fallbacks only run
    when the user wrote no `:ATTR` and the first candidate fails to load.
    First match wins; a total miss reports every spec tried.
    """
    var specs = List[String]()
    specs.append(module + ":" + String(DEFAULT_ATTRIBUTE))
    specs.append(module + ".asgi:" + String(DEFAULT_ATTRIBUTE))
    specs.append(module + ".wsgi:" + String(DEFAULT_ATTRIBUTE))
    specs.append(module + ":app")
    specs.append(module + ".main:app")
    return specs^


# The flags that take a value, and the booleans. `test_cli.mojo` asserts that
# `usage()` names every one of them, so the help text cannot drift from the
# parser. (Plain comparisons rather than a comptime list of Strings: an
# `Array[String, N]` cannot be materialized at run time on this toolchain.)
def match_mount(prefixes: List[String], path: String) -> Int:
    """Index of the mount serving `path`, or -1 when none does.

    One line, because the rule belongs to exactly one implementation:
    `m0_server.offload.match_path_prefix`. The pool's `lane_for` routes
    a job to a worker with the same answer this routes a request to an
    application, and the two must never disagree — a request served by the
    wrong mount is the failure this whole feature exists to avoid.
    """
    return match_path_prefix(prefixes, path)


def _takes_value(name: String) -> Bool:
    return (
        name == "--host"
        or name == "--port"
        or name == "--workers"
        or name == "--threads"
        or name == "--blocking-threads"
        or name == "--app-dir"
        or name == "--static"
        or name == "--static-cache-control"
        or name == "--static-header"
        or name == "--max-body"
        or name == "--replay-frames"
        or name == "--max-connections"
        or name == "--backlog"
        or name == "--queue-timeout"
        or name == "--max-keepalive-requests"
        or name == "--idle-timeout"
        or name == "--body-timeout"
        or name == "--health-path"
        or name == "--reload-dir"
        or name == "--protocol"
        or name == "--mount"
        or name == "--pg-listen"
        or name == "--ws-origin"
        or name == "--tls-cert"
        or name == "--tls-key"
    )


def _is_bool(name: String) -> Bool:
    return (
        name == "--access-log"
        or name == "--qos"
        or name == "--spawn-workers"
        or name == "--http2"
        or name == "--metrics"
        or name == "--realtime"
        or name == "--reload"
        or name == "--help"
        or name == "--version"
        or name == "--doctor"
    )


def _apply(mut opts: ServeOptions, name: String, value: String) raises:
    """Set one value-taking flag, validating as a person at a prompt expects."""
    if name == "--host":
        var host = String(value.strip())
        if host.byte_length() == 0:
            raise Error("--host must not be empty")
        opts.host = listen_host(host)
    elif name == "--port":
        # A port out of range is read: the `port` check refuses it with 78
        # before the bind, as it refuses `M0_PORT` (review record LF56).
        opts.port = parse_int(value, "--port")
    elif name == "--workers":
        var workers = parse_int(value, "--workers")
        if workers < 1:
            raise Error("--workers must be at least 1, got " + value)
        opts.workers = workers
        opts.workers_set = True
    elif name == "--threads":
        var threads = parse_int(value, "--threads")
        if threads < 1:
            raise Error("--threads must be at least 1, got " + value)
        opts.threads = threads
        opts.threads_set = True
    elif name == "--blocking-threads":
        var blocking = parse_int(value, "--blocking-threads")
        if blocking < 0:
            raise Error("--blocking-threads cannot be negative, got " + value)
        opts.blocking_threads = blocking
        opts.blocking_threads_set = True
    elif name == "--protocol":
        var protocol = String(value.strip())
        if (
            protocol != PROTOCOL_AUTO
            and protocol != PROTOCOL_WSGI
            and protocol != PROTOCOL_ASGI
        ):
            raise Error(
                "--protocol must be auto, wsgi or asgi, got '" + value + "'"
            )
        opts.protocol = protocol^
    elif name == "--app-dir":
        if value.byte_length() == 0:
            raise Error("--app-dir must not be empty")
        opts.app_dir = value
    elif name == "--static":
        # PREFIX=DIR, split on the FIRST '=': a directory may contain one.
        guard case .some(eq) = value.find("=") else:
            raise Error("--static expects PREFIX=DIR, got '" + value + "'")
        var prefix = String(unsafe_from_utf8=value.as_bytes()[:eq])
        var directory = String(unsafe_from_utf8=value.as_bytes()[eq + 1 :])
        if not prefix.startswith("/"):
            raise Error("--static prefix must start with '/', got '" + prefix + "'")
        if directory.byte_length() == 0:
            raise Error("--static expects PREFIX=DIR, got '" + value + "'")
        opts.static_prefixes.append(prefix^)
        opts.static_dirs.append(directory^)
    elif name == "--mount":
        # PREFIX=SPEC, split on the FIRST '=': a spec never contains one, but
        # splitting last would make a typo'd prefix silently become the spec.
        guard case .some(meq) = value.find("=") else:
            raise Error("--mount expects PREFIX=MODULE[:ATTR], got '" + value + "'")
        var raw = String(unsafe_from_utf8=value.as_bytes()[:meq])
        var spec = String(unsafe_from_utf8=value.as_bytes()[meq + 1 :])
        if not raw.startswith("/"):
            raise Error("--mount prefix must start with '/', got '" + raw + "'")
        # Stored without the trailing slash, so '/' becomes '' -- PEP 3333's
        # SCRIPT_NAME and ASGI's root_path for an app at the root are both
        # the empty string, and the matcher gets one shape to compare.
        var keep = raw.byte_length()
        while keep > 0 and raw.as_bytes()[keep - 1] == UInt8(ord("/")):
            keep -= 1
        var prefix = String(unsafe_from_utf8=raw.as_bytes()[:keep])
        for m in range(len(opts.mount_prefixes)):
            if opts.mount_prefixes[m] == prefix:
                raise Error(
                    "--mount prefix '" + raw + "' is mounted twice"
                )
        var mount_pair = parse_app_spec(spec)
        opts.mount_prefixes.append(prefix^)
        opts.mount_modules.append(mount_pair[0])
        opts.mount_attributes.append(mount_pair[1])
        # `=mojo` names the compiled-in Mojo handler rather than an
        # importable object. A Mojo handler is a compile-time type, so
        # there is nothing to import and nothing to detect: it is recorded
        # here and skipped by `_resolve_mounts`.
        if spec == "mojo":
            opts.mojo_mounts.append(len(opts.mount_prefixes) - 1)
            opts.mount_explicit.append(True)
        elif spec == "hold":
            # `=hold` is the other compiled-in kind: the grant-verified hold
            # mount (`HoldMount` in m0serve.mojo), which needs `--realtime`
            # and `M0_GRANT_KEY`; both are checked once the options are whole.
            opts.hold_mounts.append(len(opts.mount_prefixes) - 1)
            opts.mount_explicit.append(True)
        else:
            opts.mount_explicit.append(":" in spec)
    elif name == "--ws-origin":
        if not opts.ws_origins_from_flag:
            opts.ws_origins = List[String]()
            opts.ws_origins_from_flag = True
        opts.ws_origins.append(normalize_ws_origin(value))
    elif name == "--static-cache-control":
        opts.static_cache_control = value
    elif name == "--static-header":
        var header = parse_static_header(value, opts.static_header_names)
        opts.static_header_names.append(header[0])
        opts.static_header_values.append(header[1])
    elif name == "--max-body":
        opts.max_body = parse_size(value)
    elif name == "--replay-frames":
        opts.replay_frames = parse_replay_frames(value)
    elif name == "--max-connections":
        opts.max_connections = parse_max_connections(value)
    elif name == "--backlog":
        opts.backlog = parse_backlog(value)
    elif name == "--queue-timeout":
        opts.queue_timeout = parse_queue_timeout(value)
    elif name == "--max-keepalive-requests":
        var cap = parse_int(value, "--max-keepalive-requests")
        if cap < 0:
            raise Error(
                "--max-keepalive-requests must be 0 (never close for count)"
                " or a positive count, got '" + value + "'"
            )
        opts.max_keepalive_requests = cap
    elif name == "--idle-timeout":
        var idle = parse_int(value, "--idle-timeout")
        if idle < 0:
            raise Error(
                "--idle-timeout must be 0 or more seconds, got " + value
            )
        opts.idle_timeout = idle
    elif name == "--body-timeout":
        var body = parse_int(value, "--body-timeout")
        if body < 0:
            raise Error(
                "--body-timeout must be 0 or more seconds, got " + value
            )
        opts.body_timeout = body
    elif name == "--reload-dir":
        var watched = String(value.strip())
        if watched.byte_length() == 0:
            raise Error("--reload-dir must not be empty")
        opts.reload_dirs.append(watched^)
    elif name == "--pg-listen":
        var url = String(value.strip())
        if not url:
            raise Error("--pg-listen needs a connection string")
        opts.pg_listen = url^
    elif name == "--tls-cert" or name == "--tls-key":
        var path = String(value.strip())
        if not path:
            raise Error(name + " needs a path")
        if name == "--tls-cert":
            opts.tls_cert = path^
        else:
            opts.tls_key = path^
    elif name == "--health-path":
        var path = String(value.strip())
        if not path.startswith("/"):
            raise Error(
                "--health-path must start with '/', got '" + value + "'"
            )
        opts.health_path = path^
    else:
        raise Error("unknown option " + name)


def parse_args(args: List[String], seed: ServeOptions) raises -> ServeOptions:
    """Overlay the command line on `seed` (normally `ServeOptions.from_env()`).

    `args` excludes argv[0]. Accepts `--opt value` and `--opt=value`, the
    short forms `-h` and `-V`, and exactly one positional `MODULE[:ATTR]`.
    Raises a one-line message for anything else; the caller prints it with
    `usage()` and exits `EXIT_USAGE`. `--help`/`--version` need no positional.
    """
    var opts = seed.copy()
    var have_module = False
    var i = 0
    while i < len(args):
        var arg = args[i]
        if arg == "-h":
            opts.show_help = True
        elif arg == "-V":
            opts.show_version = True
        elif is_long_flag(arg):
            # The option and its value, read the way the Mojo host reads
            # them (`m0_http.cmdline`): by bytes, strictly, and naming what
            # it refuses -- an unknown option, a value on a boolean, a value
            # missing at the end.
            var flag = read_long_flag(args, i, _takes_value, _is_bool)
            var name = flag.name
            if name == "--help":
                opts.show_help = True
            elif name == "--version":
                opts.show_version = True
            elif name == "--access-log":
                opts.access_log = True
            elif name == "--qos":
                opts.qos = True
            elif name == "--spawn-workers":
                opts.spawn_workers = True
            elif name == "--http2":
                opts.http2 = True
            elif name == "--realtime":
                opts.realtime = True
            elif name == "--reload":
                opts.reload = True
            elif name == "--metrics":
                opts.metrics = True
            elif name == "--doctor":
                opts.show_doctor = True
            elif _takes_value(name):
                _apply(opts, name, flag.value)
            else:
                # Unreachable: `_is_bool` gated entry. Explicit anyway --
                # this used to be `opts.metrics = True`, so a new boolean
                # flag added to `_is_bool` and forgotten here silently
                # turned on Prometheus metrics instead of doing its job.
                raise Error("unhandled boolean option " + name)
        elif arg.startswith("-") and arg.byte_length() > 1:
            raise Error("unknown option " + arg)
        else:
            if have_module:
                raise Error("unexpected argument '" + arg + "'")
            var pair = parse_app_spec(arg)
            opts.module = pair[0]
            opts.attribute = pair[1]
            opts.attribute_explicit = ":" in arg
            have_module = True
        i += 1

    if have_module and len(opts.mount_prefixes) > 0:
        raise Error(
            "--mount and a positional MODULE[:ATTR] are exclusive; give one"
            " --mount per application"
        )
    if (
        not have_module
        and len(opts.mount_prefixes) == 0
        and not opts.show_help
        and not opts.show_version
        and not opts.show_doctor
    ):
        raise Error("missing MODULE[:ATTR]")
    return opts^


def usage() -> String:
    """The `--help` text. Every flag the parser knows appears here."""
    return String(
        "usage: m0serve [OPTIONS] MODULE[:ATTR]\n"
        "\n"
        "Serve a WSGI or ASGI application (Django, Flask, FastHTML, Starlette)\n"
        "with mojo-http; the protocol is detected from the object. MODULE is\n"
        "importable from --app-dir; ATTR defaults to 'application', and a bare\n"
        "MODULE also tries MODULE.asgi, MODULE.wsgi, MODULE:app and\n"
        "MODULE.main:app. Flags override M0_* environment variables.\n"
        "\n"
        "  --host ADDR                 bind address (default 127.0.0.1, this\n"
        "                              machine alone; M0_HOST). 0.0.0.0 takes\n"
        "                              every IPv4 interface, as a container\n"
        "                              needs; :: IPv6 and IPv4, ::1 IPv6 alone\n"
        "  --port N                    port (default 8000; M0_PORT)\n"
        "  --workers N                 prefork worker processes (default 1; M0_WORKERS)\n"
        "  --threads N                 serving threads in ONE process, free-threaded\n"
        "                              CPython only; exclusive with --workers (M0_THREADS)\n"
        "  --blocking-threads N        handler threads per loop; isolates slow views\n"
        "                              (M0_BLOCKING_THREADS; auto when no topology\n"
        "                              flag or M0_* topology variable is set, 0 = off)\n"
        "  --protocol P                auto (default), wsgi, or asgi — force the\n"
        "                              application protocol instead of detecting it\n"
        "  --app-dir DIR               prepended to sys.path (default .)\n"
        "  --mount PREFIX=SPEC         mount an application at PREFIX instead of\n"
        "                              taking one positional spec; repeatable, and\n"
        "                              each application's protocol is detected on\n"
        "                              its own (longest prefix wins)\n"
        "  --static PREFIX=DIR         serve DIR at PREFIX from Mojo, never entering\n"
        "                              Python; repeatable\n"
        "  --static-cache-control V    Cache-Control for static responses\n"
        "  --static-header 'N: V'      add a header to every static response,\n"
        "                              errors included; repeatable. Static\n"
        "                              responses always carry\n"
        "                              X-Content-Type-Options: nosniff, which\n"
        "                              this can replace\n"
        "  --access-log                one log line per request (M0_ACCESS_LOG)\n"
        "  --spawn-workers             workers exec a fresh image after the fork:\n"
        "                              for apps using Core ML, Objective-C or\n"
        "                              libdispatch, which a forked child cannot\n"
        "                              (M0_SPAWN_WORKERS)\n"
        "  --qos                       macOS: keep the loop and its worker threads\n"
        "                              on performance cores under contention (M0_QOS)\n"
        "  --max-body SIZE             request body cap: bytes, or 512k / 64m / 1g\n"
        "                              (default 4m; M0_MAX_BODY); over it the\n"
        "                              server answers 413 itself, before the app\n"
        "                              runs\n"
        "  --max-connections N         connections each loop holds open at once\n"
        "                              (default 1024, at most 65536;\n"
        "                              M0_MAX_CONNECTIONS). Streams take all but\n"
        "                              N/16 of them, at most 16, kept for\n"
        "                              requests; one more is answered 503 with\n"
        "                              Retry-After\n"
        "  --backlog N                 connections the kernel queues before a loop\n"
        "                              accepts them (default the system's limit:\n"
        "                              4096 on Linux, 128 on macOS; M0_BACKLOG).\n"
        "                              Lower it to bound how long a connection\n"
        "                              waits unseen when the server is overloaded\n"
        "  --queue-timeout MS          answer 503 with Retry-After to a request that\n"
        "                              has waited MS for a handler thread, and,\n"
        "                              once a queue has stood that long, to each\n"
        "                              that has waited a tenth of it (default 0 =\n"
        "                              never; M0_QUEUE_TIMEOUT). Needs handler\n"
        "                              threads: --blocking-threads\n"
        "  --max-keepalive-requests N  close a keep-alive connection after N\n"
        "                              requests (default 1000, 0 = never;\n"
        "                              M0_MAX_KEEPALIVE_REQUESTS)\n"
        "  --idle-timeout SECONDS      close a keep-alive connection left idle\n"
        "                              this long (default 60, 0 = never)\n"
        "  --body-timeout SECONDS      refuse a request body still arriving this\n"
        "                              long after its headers (default 30,\n"
        "                              0 = never; M0_BODY_TIMEOUT)\n"
        "  --replay-frames N           journal the last N published frames per\n"
        "                              loop, so a held stream reconnecting with\n"
        "                              Last-Event-ID is caught up (default 64,\n"
        "                              0 = none, at most 4096; M0_REPLAY_FRAMES).\n"
        "                              A loop holds up to N frames of up to\n"
        "                              64 KB each\n"
        "  --metrics                   serve Prometheus metrics at /__metrics\n"
        "  --realtime                  hold SSE streams and WebSockets the app\n"
        "                              approves with M0-Hold; publish with m0pub.py\n"
        "  --ws-origin ORIGIN          an origin a held WebSocket may be opened\n"
        "                              from beside the request's own, like\n"
        "                              https://app.example.com; repeatable, '*'\n"
        "                              for any (M0_WS_ORIGIN, comma-separated).\n"
        "                              Other origins are answered 403\n"
        "  --pg-listen URL             also publish what arrives on a Postgres\n"
        "                              LISTEN, so a trigger, a cron job or psql\n"
        "                              can reach a held stream (needs --realtime;\n"
        "                              M0_PG_LISTEN)\n"
        "  --http2                     serve HTTP/2 beside HTTP/1.1 (M0_HTTP2):\n"
        "                              over TLS to a client that offers it, as\n"
        "                              browsers do, and in cleartext to one that\n"
        "                              opens with it, as a proxy can. Each request\n"
        "                              in flight counts against --max-connections\n"
        "  --tls-cert PATH             serve TLS 1.2 and 1.3 with this PEM\n"
        "                              certificate chain, the server's first\n"
        "                              (M0_TLS_CERT; needs --tls-key and\n"
        "                              OpenSSL 3, or Homebrew's 4 on macOS;\n"
        "                              M0_LIBSSL names its libssl). Every\n"
        "                              connection is then TLS; a new\n"
        "                              certificate takes a restart\n"
        "  --tls-key PATH              the certificate's private key, PEM\n"
        "                              (M0_TLS_KEY)\n"
        "  --health-path PATH          answer PATH in Mojo with a liveness JSON,\n"
        "                              never entering the application\n"
        "  --reload                    restart workers when a watched .py changes\n"
        "                              (development; forces a supervisor)\n"
        "  --reload-dir DIR            directory --reload watches; repeatable,\n"
        "                              defaults to --app-dir\n"
        "  --doctor                    report this configuration as JSON and\n"
        "                              exit: platform, interpreter, resolved\n"
        "                              topology, and every startup check, with\n"
        "                              the exit code the server itself would use\n"
        "  -h, --help                  show this help and exit\n"
        "  -V, --version               show the version and exit\n"
        "\n"
        "The binary resolves libpython from the python3 on PATH: run it from a\n"
        "virtualenv that has your framework installed, or set MOJO_PYTHON_LIBRARY.\n"
    )
