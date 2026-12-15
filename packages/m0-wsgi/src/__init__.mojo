"""`m0-wsgi`: run a WSGI application — Django, Flask, anything — on this server.

A sibling of `m0-datastar`: it layers on `m0_http`/`m0_server` and nothing
here is imported back. **This is the only package that embeds CPython.** Keep
it that way — a Python dependency in `m0-http` or `m0-core` would put libpython
on the link line of every build in the repo.

    var app = WSGIApp("myproject.wsgi", server_name="0.0.0.0", server_port="8080")
    ...
    def func(mut self, req: HTTPRequest) raises -> HTTPResponse:
        return self.app.serve(req)

`WSGIHandler` is that handler, written once, with static mounts in front of
it; `m0serve` (the package-root entry file, built by `poe build-serve`) is the
uvicorn-shaped binary that runs it:

    bin/m0serve myproject.wsgi:application --app-dir /path/to/project --port 8000

Known limits, all inherited from the server rather than the bridge:

- **WSGI responses are fully buffered.** A WSGI response always emits
  `Content-Length`, so Django's `StreamingHttpResponse` and `FileResponse`
  are materialized in memory on this path. ASGI streams do not buffer: they
  stream through the executor, chunk-framed on HTTP/1.1 so the connection
  survives the stream.
- **Request bodies are fully buffered too**, and capped by
  `ServerConfig.max_request_body_size` (4 MB by default). Raise it for uploads.
- **One request at a time per process.** See `WSGIApp` for why.
- **TLS is the server's when it is given a certificate** (`--tls-cert`,
  `--tls-key`): `wsgi.url_scheme` and the ASGI scope's `scheme` then say
  `https` (`wss` for a WebSocket). Behind a proxy that terminates TLS they
  say `http`, and Django's `SECURE_PROXY_SSL_HEADER` is the answer.
"""

from .bridge import PyBridge
from .shim_source import SHIM_SOURCE
from .environ import (
    all_ascii,
    append_cgi_name_as_utf8,
    append_latin1_as_utf8,
    cgi_header_name,
    cgi_name_utf8,
)
from .response import build_response, split_status
from .app import WSGIApp, detect_protocol, prepend_to_path, resolve_app
from .handler import WSGIHandler
from .threaded import (
    ThreadedServer,
    ThreadHandler,
    ThreadContext,
    DetachingBackend,
    FreeThreadingReport,
    probe_free_threading,
    refusal_message,
    asgi_free_threading_refusal,
    free_threading_refusal,
    PYOBJECT_LAYOUT_ISSUE,
    require_free_threading,
    EXIT_NOT_FREE_THREADED,
)
from .doctor import Report, DOCTOR_OK
from .checks import (
    ServeCheck,
    CheckFacts,
    flag_checks,
    interpreter_checks,
    app_checks,
    first_refusal,
    refuse_first,
    add_checks,
    pg_listen_needs_libpq,
    realtime_without_wsgi,
    startup_descriptors_bound,
)
from .blocking_pool import BlockingPool, JOIN_TIMEOUT_NS
from .asgi_executor import AsgiExecutor, serve_inverted
from .offload_threads import OffloadThreads, wire_offload, join_offload, pool_refusal
from .cli import (
    ServeOptions,
    parse_args,
    parse_app_spec,
    parse_size,
    parse_int,
    usage,
    static_header_set,
    zero_config_topology,
    default_blocking_threads,
    resolve_blocking_threads,
    use_asgi_executor,
    use_loop_inversion,
    loop_inversion_topology,
    wsgi_lanes,
    mojo_lanes,
    has_wsgi_mount,
    compiled_mount_threads_needed,
    wsgi_lanes_unserved,
    mounts_need_threads,
    pool_is_default, parallel_runtime_forked,
    supervised, forks_without_exec, pg_listen_forked, tls_wanted,
    serves_offloaded, pool_thread_count, MAX_MOUNTS,
    asgi_mount_names,
    effective_cpus, performance_cpus, pool_cpus, usable_cpus, clamp_cpus,
    parse_cpus_allowed, parse_cgroup_cpu_max, parse_cgroup_v1_quota,
    cgroup_cpu_quota, apple_target,
    discovery_specs,
    M0SERVE_VERSION,
    DEFAULT_PORT,
    EXIT_CONFIG,
    EXIT_USAGE,
    EXIT_STARTUP,
    PROTOCOL_AUTO,
    PROTOCOL_WSGI,
    PROTOCOL_ASGI,
    MAX_AUTO_BLOCKING_THREADS,
    hold_lanes,
    is_compiled_mount,
    has_python_mount,
)
from m0_server.hold import (
    HoldResult,
    take_hold,
    take_stream_hold,
    request_last_event_id,
    ws_message_request,
    HOLD_NONE,
    HOLD_STREAM,
    HOLD_WEBSOCKET,
    CHANNEL_HEADER,
    SLOT_HEADER,
    OPCODE_HEADER,
)
from .pg_listen import (
    DEFAULT_CHANNEL,
    PgListener,
    PgListenSpec,
    listener_body,
)
