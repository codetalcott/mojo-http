import io
from collections import deque

_app = None

# Keeps the last response body alive after `run` returns, so the pointer
# Mojo takes into it (via PyBytes_AsString) stays valid until the next
# request replaces it.
_body = b''

# --- the ASGI half -----------------------------------------------------
# One persistent event loop per bridge namespace (so per worker, per
# serving thread, and per pool thread -- each has its own bridge). Each
# ASGI request runs to completion on it, buffered: real await-concurrency
# is the asyncio executor's job, not this bridge's.
_is_asgi = False
_loop = None
_lifespan_state = {}
_lifespan_rq = None
_lifespan_task = None
_lifespan_ok = False

# A buffered response body larger than this is refused rather than grown
# without bound; a streaming response (`more_body=True`) that has not
# finished after the grace is an infinite stream (SSE/EventStream), which
# the buffered bridge cannot carry.
_ASGI_BUFFER_CAP = 16 * 1024 * 1024
_ASGI_STREAM_GRACE = 10.0

# How long an application whose HEAD was answered at its first streamed
# body may keep running when nothing could tell it the response is over --
# it never called receive() -- before it is cancelled (see _Cycle.send).
_HEAD_GRACE = 1.0

# A response's head leaves when the application sends it, not at its first
# body (SPEC L40; `_Cycle._head_due`). `M0_ASGI_HEAD_AT_START=0` puts the
# old answer back: the head of a response waits for its first body.


def _head_at_start():
    import os

    return os.environ.get('M0_ASGI_HEAD_AT_START', '1') != '0'


_HEAD_AT_START = _head_at_start()

# --- streamed WSGI bodies ---------------------------------------------------
# On a pool thread with a chunk channel, an iterable the application did not
# size is streamed rather than joined: `run` returns the head and keeps the
# iterable here, and the thread pulls chunks through wsgi_stream_next until
# it is exhausted, then wsgi_stream_close. The loop's own handler never
# enables this -- streaming from the loop thread is the hostage problem the
# pool exists to remove.
_stream_capable = False
_stream_result = None
_stream_iter = None
_stream_first = b''
_stream_written = None


def set_stream_capable(flag):
    global _stream_capable
    _stream_capable = bool(flag)


def _stream_this(result, environ, status, headers):
    # A lazily produced body streams, except a HEAD's: that is answered at
    # its first item instead (`_lazily_produced`, below; SPEC K13).
    return environ.get('REQUEST_METHOD') != 'HEAD' and _lazily_produced(
        result, status, headers
    )


def _lazily_produced(result, status, headers):
    # What streams and what buffers, in order. Rule 1 is what keeps every
    # framework page byte-identical on the wire: Werkzeug computes a
    # Content-Length for every list body, Django's CommonMiddleware adds
    # one, FileResponse sets its own. Rule 3 catches Django's HttpResponse
    # -- an iterable, not a list -- for a project without CommonMiddleware
    # (a bare settings.configure()), where without it every page would go
    # out chunked through the channel. What is left is a lazily produced
    # body: a generator, StreamingHttpResponse, a Flask Response over one,
    # wsgiref.validate's IteratorWrapper.
    if not _stream_capable:
        return False
    if isinstance(result, (bytes, bytearray, list, tuple)):
        return False
    if getattr(result, 'streaming', None) is False:
        return False
    try:
        code = int(status[:3])
    except (TypeError, ValueError):
        return False
    if code < 200 or code == 204 or code == 304:
        return False
    for name, value in headers:
        n = name.lower()
        if n == 'content-length' or n == 'm0-hold':
            return False
    return True


def wsgi_stream_next():
    # The next chunk to send, b'' at the end. Empty chunks the application
    # yields are skipped here so b'' means exactly one thing. Anything the
    # application passed to write() since the last chunk goes out first:
    # PEP 3333 lets a generator call write() between its yields, and the
    # bytes must reach the wire in the order they were produced.
    global _stream_first
    if _stream_iter is None:
        return b''
    if _stream_first:
        first, _stream_first = _stream_first, b''
        return first
    written = _stream_written
    while True:
        try:
            chunk = next(_stream_iter)
        except StopIteration:
            if written:
                out = b''.join(written)
                del written[:]
                return out
            return b''
        if chunk:
            if written:
                out = b''.join(written) + bytes(chunk)
                del written[:]
                return out
            return bytes(chunk)


def wsgi_stream_close():
    # Idempotent, and safe to call whether the iterable was exhausted, the
    # client vanished, or the generator raised: close() goes to the
    # ORIGINAL result (wsgiref.validate's wrapper asserts exactly that),
    # once, and the iterator is dropped so a later wsgi_stream_next
    # answers b'' instead of iterating a closed object.
    global _stream_result, _stream_iter, _stream_first, _stream_written
    result = _stream_result
    _stream_result = None
    _stream_iter = None
    _stream_first = b''
    _stream_written = None
    if result is not None:
        close = getattr(result, 'close', None)
        if close is not None:
            close()


def set_app(app, forced='auto', run_lifespan=True):
    # run_lifespan=False builds an ASGI bridge whose loop exists but whose
    # lifespan never ran: the executor mode's fallback shape, where the
    # event loop's own handler serves only queue-overflow requests and the
    # executor's bridge owns the one real lifespan per loop.
    global _app, _is_asgi
    _app = app
    if forced == 'auto':
        _is_asgi = _detect(app) == 'asgi'
    else:
        _is_asgi = forced == 'asgi'
    if _is_asgi:
        _asgi_init(run_lifespan)
    return 'asgi' if _is_asgi else 'wsgi'


def _detect(app):
    # The duck-typing uvicorn and asgiref agree on: an ASGI application is
    # a coroutine function, or an object whose __call__ is one (Starlette
    # and FastHTML instances, Django's ASGIHandler,
    # asgiref.markcoroutinefunction). functools.partial is unwrapped first
    # so a partial over either kind detects as the thing it wraps.
    import functools, inspect

    target = app
    while isinstance(target, functools.partial):
        target = target.func
    if not callable(target):
        raise ValueError(
            'the application object is not callable: expected a WSGI '
            'callable app(environ, start_response) or an ASGI callable '
            'async app(scope, receive, send), got %s' % type(target).__name__
        )
    if inspect.iscoroutinefunction(target):
        return 'asgi'
    call = getattr(target, '__call__', None)
    if call is not None and inspect.iscoroutinefunction(call):
        return 'asgi'
    return 'wsgi'


def detect_spec(module_name, attribute):
    # Startup-only: import and classify without installing anything.
    #
    # A module that does not exist -- the spec's own, or a parent package
    # of it -- is discovery's ordinary miss and stays a one-line message,
    # because a bare MODULE tries four candidates and the misses must stay
    # quiet. Anything else the import raises is the APPLICATION failing to
    # load (a settings module without its environment variable, a bad
    # database URL, a dependency that is not installed), and the one-line
    # str(e) that used to be all m0serve printed is not enough to find it:
    # the traceback travels with the message.
    import importlib

    try:
        module = importlib.import_module(module_name)
    except ModuleNotFoundError as e:
        missing = getattr(e, 'name', None) or ''
        if missing and (
            missing == module_name or module_name.startswith(missing + '.')
        ):
            raise
        raise RuntimeError(_load_failure(e)) from None
    except Exception as e:
        raise RuntimeError(_load_failure(e)) from None
    return _detect(getattr(module, attribute))


# asyncio's own words for "no loop is running here": get_running_loop() --
# and so create_task -- on every version, and get_event_loop() once 3.14
# stopped making a loop on demand.
_NO_LOOP = ('no running event loop', 'There is no current event loop')


def _load_failure(e):
    # The application raised on import: its own words, then the traceback.
    # Work scheduled at import is the one such failure with a known fix, so
    # it is named (SPEC L26): m0serve imports an application before any
    # event loop runs, as uvicorn does without --reload, and FastHTML's
    # first official example calls asyncio.create_task at module level.
    import traceback

    head = '%s: %s' % (type(e).__name__, e)
    if isinstance(e, RuntimeError) and str(e).startswith(_NO_LOOP):
        head = (
            'the module scheduled asyncio work at import, before any event '
            'loop runs (' + head + '). m0serve imports an application '
            'outside a running loop, as uvicorn does without --reload: start '
            'that work from a lifespan startup handler instead (FastHTML: '
            'on_startup=[...] or lifespan=...; Starlette and FastAPI: '
            'lifespan=...)'
        )
    # chr(10), not a backslash escape: this source is a Mojo string
    # literal, and Mojo would turn the escape into a real newline.
    return head + chr(10) + traceback.format_exc()


def _asgi_init(run_lifespan=True):
    global _loop
    import asyncio

    if _loop is None:
        # Opportunistic uvloop: strictly faster where installed, and the
        # interface this bridge uses (run_until_complete, create_task,
        # add_reader, futures) is identical. Zero-config means picking the
        # best loop available, not shipping one -- stdlib asyncio is the
        # unconditional fallback (and the free-threaded canary's path,
        # where uvloop may not import).
        try:
            import uvloop

            _loop = uvloop.new_event_loop()
        except Exception:
            _loop = asyncio.new_event_loop()
        # Thread-local, so per-bridge loops never collide across serving
        # threads.
        asyncio.set_event_loop(_loop)
    if 'm0' not in _lifespan_state:
        # Before lifespan runs, so an application can take it during
        # startup; inert (active=False) when no bus fds were exported.
        _lifespan_state['m0'] = _M0Broadcast()
    if run_lifespan:
        _lifespan_startup()


def _lifespan_startup():
    # uvicorn's "auto" lifespan: offer the protocol, and treat an
    # application that errors on the lifespan scope as one that does not
    # speak it. An explicit startup.failed is fatal -- Starlette apps use
    # it to refuse to serve half-initialized.
    global _lifespan_rq, _lifespan_task, _lifespan_ok
    import asyncio

    scope = {
        'type': 'lifespan',
        'asgi': {'version': '3.0', 'spec_version': '2.0'},
        'state': _lifespan_state,
    }
    _lifespan_rq = asyncio.Queue()
    started = _loop.create_future()

    async def receive():
        return await _lifespan_rq.get()

    async def send(message):
        t = message.get('type', '')
        if not started.done():
            if t == 'lifespan.startup.complete':
                started.set_result(True)
            elif t == 'lifespan.startup.failed':
                started.set_exception(
                    RuntimeError(
                        'ASGI lifespan startup failed: %s' % message.get('message', '')
                    )
                )

    _lifespan_task = _loop.create_task(_app(scope, receive, send))
    _lifespan_rq.put_nowait({'type': 'lifespan.startup'})

    async def wait_started():
        await asyncio.wait(
            {_lifespan_task, started}, return_when=asyncio.FIRST_COMPLETED
        )
        if _lifespan_task.done() and not started.done():
            # Returned or raised without answering: lifespan unsupported.
            # The exception (usually "unknown scope type") is retrieved so
            # the loop never logs "exception was never retrieved".
            if not _lifespan_task.cancelled():
                _ = _lifespan_task.exception()
            return False
        return bool(await started)

    _lifespan_ok = _loop.run_until_complete(wait_started())


def lifespan_shutdown():
    global _lifespan_task
    import asyncio

    if _loop is None or _loop.is_closed():
        return
    if _lifespan_ok and _lifespan_task is not None and not _lifespan_task.done():
        _lifespan_rq.put_nowait({'type': 'lifespan.shutdown'})
        try:
            _loop.run_until_complete(
                asyncio.wait_for(asyncio.shield(_lifespan_task), 5.0)
            )
        except Exception:
            pass
    if _lifespan_task is not None and not _lifespan_task.done():
        _lifespan_task.cancel()
        try:
            _loop.run_until_complete(
                asyncio.gather(_lifespan_task, return_exceptions=True)
            )
        except Exception:
            pass
    _lifespan_task = None
    _loop.close()


def _scope_from_environ(environ):
    # The reverse of the CGI transform build_environ applied; latin-1 is
    # PEP 3333's byte tunnel, so encoding it back yields the request's own
    # bytes. ASGI wants `path` decoded UTF-8 and the rest as bytes.
    headers = []
    for key, value in environ.items():
        if key == 'CONTENT_TYPE':
            headers.append((b'content-type', value.encode('latin-1')))
        elif key == 'CONTENT_LENGTH':
            headers.append((b'content-length', value.encode('latin-1')))
        elif key.startswith('HTTP_'):
            headers.append(
                (
                    key[5:].replace('_', '-').lower().encode('latin-1'),
                    value.encode('latin-1'),
                )
            )
    try:
        port = int(environ.get('SERVER_PORT', '') or 0)
    except ValueError:
        port = 0
    # ASGI's `path` INCLUDES root_path -- Django's ASGIHandler strips the
    # prefix itself (`get_script_prefix` then `path[len(script_name):]`),
    # and hands `request.path` the untrimmed value. WSGI's PATH_INFO is
    # the trimmed remainder, so the whole path is SCRIPT_NAME + PATH_INFO.
    raw_path = (environ.get('SCRIPT_NAME', '') + environ.get('PATH_INFO', '')).encode(
        'latin-1'
    )
    return {
        'type': 'http',
        'asgi': {'version': '3.0', 'spec_version': '2.3'},
        'http_version': environ.get('SERVER_PROTOCOL', 'HTTP/1.1').split('/')[-1],
        'method': environ.get('REQUEST_METHOD', 'GET'),
        'scheme': environ.get('wsgi.url_scheme', 'http'),
        'path': raw_path.decode('utf-8', 'replace'),
        # Best effort: the loop hands over the decoded path, so the
        # percent-encoded original is not available here.
        'raw_path': raw_path,
        'query_string': environ.get('QUERY_STRING', '').encode('latin-1'),
        'root_path': environ.get('SCRIPT_NAME', ''),
        'headers': headers,
        'client': (
            (environ['REMOTE_ADDR'], int(environ.get('REMOTE_PORT') or 0))
            if environ.get('REMOTE_ADDR')
            else None
        ),
        'server': (environ.get('SERVER_NAME', ''), port),
        # NB: 'client' is computed above and must not be repeated here. A
        # second `'client': None` key used to follow, and a dict literal
        # keeps the LAST value -- so the peer computed from REMOTE_ADDR was
        # thrown away and every buffered-ASGI request saw
        # `scope["client"] is None`, while the executor path (which builds
        # its scope separately) reported the real peer. An app doing
        # IP-based rate limiting or allow-listing off scope["client"] would
        # behave differently in the two modes for no visible reason.
        # A shallow copy per request, matching uvicorn: the app may add
        # request-scoped keys without polluting the lifespan state.
        'state': dict(_lifespan_state),
    }


async def _serve_one_buffered(scope, body):
    # One request through the app, buffered: returns the same
    # (status, headers, body) triple the WSGI path returns, or raises what
    # the application raised. Shared by the per-request bridge (which runs
    # it to completion) and the executor (which runs many as tasks).
    #
    # Deliberately ONE coroutine awaiting the app directly -- no inner
    # task, no asyncio.wait arbiter, no per-request futures. An earlier
    # version arbitrated app-vs-streaming with ensure_future +
    # wait(FIRST_COMPLETED) + wait_for(shield(...)), and that scaffolding
    # (two tasks and three futures per request, streaming or not) was a
    # measured seven percent of hello-world throughput under the executor.
    # The watchdog moved into send(): a streaming response that is still
    # sending after the grace gets the explanatory error at its next
    # send(). The one shape that arbiter caught and this does not -- an
    # app that sends more_body=True once and then never sends again --
    # hangs exactly as a hung WSGI view does, which is the bridge's
    # documented parity everywhere else.
    from http.client import responses as _reasons
    from time import monotonic as _now

    delivered = []
    captured = {'status': None, 'headers': []}
    chunks = []
    total = [0]
    stream_deadline = [None]

    async def receive():
        # The whole body in one message -- the buffered bridge's contract.
        if not delivered:
            delivered.append(True)
            return {'type': 'http.request', 'body': body, 'more_body': False}
        # uvicorn parity: a further receive() WAITS -- for a disconnect a
        # buffered bridge can never observe mid-request. Answering
        # http.disconnect here instead makes Starlette's streaming
        # responses (which race receive against their own send loop) stop
        # after one chunk and answer a truncated 200 that looks fine.
        # Waiting means a streaming app meets the watchdog's explanatory
        # error, and an app that blocks on receive without streaming hangs
        # exactly as a hung WSGI view does -- documented parity.
        await _loop.create_future()

    async def send(message):
        t = message.get('type', '')
        if t == 'http.response.start':
            captured['status'] = int(message.get('status', 500))
            captured['headers'] = list(message.get('headers', []))
        elif t == 'http.response.body':
            chunk = bytes(message.get('body', b'') or b'')
            if chunk:
                chunks.append(chunk)
                total[0] += len(chunk)
                if total[0] > _ASGI_BUFFER_CAP:
                    raise RuntimeError(
                        'ASGI response body exceeded the buffered '
                        'bridge cap (%d bytes)' % _ASGI_BUFFER_CAP
                    )
            if message.get('more_body', False):
                if stream_deadline[0] is None:
                    stream_deadline[0] = _now() + _ASGI_STREAM_GRACE
                elif _now() > stream_deadline[0]:
                    raise RuntimeError(
                        'ASGI streaming response did not complete within '
                        '%.0fs -- infinite streams (SSE/EventStream) are '
                        'not supported by the buffered ASGI bridge; see '
                        'docs/WSGI_VS_ASGI.md section 8' % _ASGI_STREAM_GRACE
                    )

    await _app(scope, receive, send)

    if captured['status'] is None:
        raise RuntimeError(
            'ASGI application completed without sending ' 'http.response.start'
        )
    status = captured['status']
    headers = [
        (n.decode('latin-1'), v.decode('latin-1')) for n, v in captured['headers']
    ]
    return ('%d %s' % (status, _reasons.get(status, '')), headers, b''.join(chunks))


def _run_asgi(environ, body):
    global _body
    result = _loop.run_until_complete(
        _serve_one_buffered(_scope_from_environ(environ), body)
    )
    _body = result[2]
    return result


# --- the executor mode -------------------------------------------------
# One Python thread per Mojo event loop runs this namespace's `_loop`
# persistently: the loop parks each request and submits its slot through
# the OffloadPool's datagram channel exactly as `--blocking-threads`
# does, `add_reader` on the submit fd turns each slot into a task, and
# task completion hands a ('done', ...) event back to the Mojo pump,
# which answers through the pool's completion channel. Requests overlap
# wherever the application awaits -- uvicorn's shape -- while every
# Python object stays owned by this one thread.

_exec_queue = None
_exec_tasks = set()

# Streaming state, all keyed by slot and owned by this thread. Credits
# implement backpressure: a chunk is only emitted when the loop has acked
# enough drained bytes, so the registry's pending buffer never exceeds
# the window and its drop threshold is never reached.
_exec_credits = {}
_exec_credit_evts = {}
_exec_disconnects = {}
_exec_stream_tasks = {}
# slot -> the task that currently owns the slot's per-slot state (spawned
# last). A slot is recycled the instant the loop closes its connection,
# and the previous task may still be alive for an iteration or two; only
# the OWNER may clean the slot up, and a disconnect is delivered to the
# task, not left on the slot for its successor to trip over.
_exec_slot_task = {}


class ClientDisconnected(OSError):
    '''A send on a connection whose client has gone.

    uvicorn's name and base class (`uvicorn.protocols.utils`), so an
    application written against uvicorn handles it unchanged: Starlette's
    `WebSocket.send` turns an OSError into `WebSocketDisconnect(1006)`.
    '''

_ASGI_CREDIT_WINDOW = 64 * 1024
_ASGI_CHUNK_SPLIT = 32 * 1024

# Per-stream credit bounds ONE stream's pending bytes, wherever they are.
# This bounds what sits in the chunk channel: a single SOCK_DGRAM pair that
# every stream on this loop shares, so N streams could put N windows into one
# finite buffer. Past it the send waits with the thread, and every other
# request on this loop waits with it (`_send_chunk_frame`); here the wait is
# an await. Kept well under the 256 KB socket buffer because the kernel
# charges per-datagram overhead on top of payload.
#
# It counts bytes the loop has not READ (`_port.queued()`), not bytes a
# client has not taken. Counted that way, as it was, a client that stopped
# reading kept its share for as long as it liked with nothing of its in the
# channel, and two of them held all of it: no other stream or socket in the
# process was sent a byte (SPEC L45). Four whole pieces and their headers.
_ASGI_CHANNEL_WINDOW = 4 * _ASGI_CHUNK_SPLIT + 1024

# What one turn of the asyncio loop may send, every stream and socket
# together. A send that has room does not suspend its task, so an
# application that yields a body with no await of its own sends all of it in
# one step, and sixteen of them one after the other while a request that has
# just arrived waits. The bytes in flight used to stop them, held as they
# were until clients took them. Each send is charged for more than its
# bytes, because a small one costs as much as a large one. A turn holds one
# stream's whole window of 4 KB pieces: shorter, and a stream gives way
# inside every window. The figures behind all three are
# docs/notes/a-client-that-stops-reading.md.
_ASGI_TURN = 3 * _ASGI_CHUNK_SPLIT
_ASGI_SEND_COST = 1024

# How long the shutdown drain lets in-flight tasks finish before it cancels
# the WebSocket tasks still running. A socket is never cancelled for its
# client's departure (see spawn_ws), so a handler blocked somewhere other
# than receive() -- forwarding from a queue, sleeping between pushes -- is
# only ended here. Well inside the Mojo side's 5 s join bound.
_WS_DRAIN_GRACE = 1.0
# And how long it lets EVERY task finish -- background work after a response
# is the common case -- before it cancels the rest. Not unbounded: a task
# that never ends held run_forever open until the 5 s join gave up, so the
# lifespan shutdown after it never ran. Three seconds leaves lifespan
# shutdown about 2 s of the 5 s join (1.5 s after a task that outlives its
# cancellation), against its own 5 s wait: a slower shutdown is still cut.
_HTTP_DRAIN_GRACE = 3.0
# How long cancelled tasks get for their cancellation to land before one
# that swallowed it is named and left behind.
_CANCEL_GRACE = 0.5
# Set at every drain ack: the loop has been through the channel.
_exec_room_evt = None
_room_timer = [False]
_ROOM_RETRY = 0.001
# This turn's sends so far, whether its end is scheduled, and who waits for
# another, in the order they asked (`_next_turn`).
_turn = [0, False]
_turn_waiters = deque()

# Tags on the submit channel beyond the plain 8-byte job datagram.
_TAG_DISCONNECT = 1
# The tag's code for a peer that finished sending while its request is in
# flight: `PEER_FINISHED` in handler.mojo, below every WebSocket close code.
_PEER_FINISHED = 1
_TAG_WS_MESSAGE = 2
_TAG_BUS_FRAME = 3
_TAG_JOB_BATCH = 4

# Numbers the Mojo side owns, mirrored because this file cannot import
# them; `render_shim.py --check` (in the docs gate) holds each equal to its
# source, named beside it. The largest datagram a submit lane carries, and
# so the read that takes one whole (`WS_DATAGRAM_MAX`, m0_server's
# offload.mojo):
_WS_DATAGRAM_MAX = 65546
# The header before an inbound WebSocket message's payload, tag, slot and
# opcode (`WS_TAG_HEADER`, m0_wsgi's handler.mojo):
_WS_TAG_HEADER = 10
# The loop's inbound window per socket, the most one message is charged
# (`WS_IN_WINDOW`, m0_wsgi's handler.mojo):
_WS_IN_WINDOW = 65536

_m0_subs = {}
'''channel -> set of asyncio.Queue: this loop's live subscriptions.

Fed by _TAG_BUS_FRAME datagrams the loop's handler forwards off the
BroadcastBus, so a publish on ANY worker reaches subscribers on every
worker -- the Channels channel-layer shape, with no Redis, because the
bus socketpairs already exist pre-fork for exactly this.'''


class _M0Broadcast:
    '''The object at `scope['state']['m0']`: cross-worker pub/sub.

    `publish` is m0pub.py's protocol verbatim -- one datagram per worker
    channel (the publisher's own included; there is no separate local
    path to keep in sync), ids from the shared atomic where available,
    best-effort on a full or dead channel. `subscribe` is executor-mode
    only: frames arrive as forwarded submit-channel datagrams, and the
    buffered bridge has no reader to forward them to.
    '''

    def __init__(self):
        import os

        self._fds = [
            int(x)
            for x in os.environ.get('M0_BUS_WRITE_FDS', '').split(',')
            if x.strip()
        ]
        self._next_id = None
        addr = os.environ.get('M0_SHARED_ID_ADDR', '')
        lib = os.environ.get('M0_CORE_LIB', '')
        if addr and lib:
            try:
                import ctypes

                core = ctypes.CDLL(lib)
                core.m0_shared_fetch_add.restype = ctypes.c_int64
                core.m0_shared_fetch_add.argtypes = [
                    ctypes.c_uint64,
                    ctypes.c_int64,
                ]
                base = int(addr)
                # The previous value + 1, as `m0pub.next_event_id` and every
                # Mojo publisher number: the first id is 1, since a
                # first-visit subscriber stands at 0 behind a strictly-
                # greater filter. The previous value alone handed this and
                # m0pub one id, and a hold dropped the second of the pair.
                self._next_id = lambda: core.m0_shared_fetch_add(base, 1) + 1
            except Exception:
                self._next_id = None

    @property
    def active(self):
        return bool(self._fds)

    def publish(self, channel, payload):
        '''One frame to every worker's loop. Returns the event id (-1
        when no shared counter is available -- delivery still happens,
        duplicate suppression is what degrades).

        A channel opening with 0x01 is REFUSED. That namespace addresses
        connection slots directly on the receiving loop (inject into this
        slot's stream, unsubscribe it, re-point it), and an application's
        channel name is routinely user input -- a `%01` in a form body
        decodes to a real control byte. `channel_is_reserved` in
        `m0_server/broadcast.mojo` is the same predicate.'''
        import os
        import struct

        if isinstance(channel, str):
            channel = channel.encode('utf-8')
        if isinstance(payload, str):
            payload = payload.encode('utf-8')
        if channel[:1] == b'\x01' or len(channel) > 65535:
            # Returns rather than raises, matching `m0pub.publish_frame`
            # and the Mojo `publish_to_channels`. All three refuse the same
            # names; they used to disagree on how, so the same user-supplied
            # channel was a silent no-op under WSGI and a 500 under ASGI.
            # Publishing is best-effort on every other failure here (a full
            # channel, a dead worker), and a view that passes a request
            # field as the channel should not become a 500 because of it.
            return -1
        event_id = self._next_id() if self._next_id is not None else -1
        frame = struct.pack('<qH', event_id, len(channel)) + channel + payload
        if len(frame) > 65536:
            raise ValueError('m0 publish frame exceeds 65536 bytes')
        for fd in self._fds:
            try:
                os.write(fd, frame)
            except (BlockingIOError, BrokenPipeError, OSError):
                pass  # best-effort, exactly as between workers
        return event_id

    def subscribe(self, channel, max_queue=256):
        '''An async iterator of (event_id, payload) for `channel`.

        Per-connection, per-loop; drop-oldest at `max_queue` (a slow
        consumer must not grow memory without bound -- the same
        backpressure posture as the registry's outboxes).

        Refuses the reserved namespace for the same reason `publish` does,
        from the other side: a subscription named `\x01...` would be asking
        to receive the loop's internal control frames.'''
        import asyncio

        if isinstance(channel, bytes):
            channel = channel.decode('utf-8')
        if channel[:1] == '\x01':
            # Subscribe DOES raise where publish returns: publish is
            # best-effort and its return value says what happened, while a
            # subscription that silently yielded nothing forever would be
            # a debugging trap with no signal at all.
            raise ValueError(
                'm0 subscribe channel may not begin with 0x01 '
                '(reserved for internal control frames)'
            )
        q = asyncio.Queue(maxsize=max_queue)
        _m0_subs.setdefault(channel, set()).add(q)

        class _Sub:
            def __aiter__(self):
                return self

            async def __anext__(self):
                return await q.get()

            async def aclose(self):
                subs = _m0_subs.get(channel)
                if subs is not None:
                    subs.discard(q)
                    if not subs:
                        _m0_subs.pop(channel, None)

            async def __aenter__(self):
                return self

            async def __aexit__(self, *exc):
                await self.aclose()

        return _Sub()


def _m0_dispatch(event_id, url, frame):
    subs = _m0_subs.get(url)
    if not subs:
        return
    for q in tuple(subs):
        if q.full():
            try:
                q.get_nowait()  # drop-oldest
            except Exception:
                pass
        try:
            q.put_nowait((event_id, bytes(frame)))
        except Exception:
            pass


# WebSocket state, keyed by slot, owned by this thread: the inbound
# message queue behind receive(). Whether a socket was accepted, and
# whether it closed itself, is each socket's own (`_serve_one_ws`), never
# the slot's: a finished socket's record read by slot was the NEXT
# client's.
_exec_ws_inbox = {}


def _ws_frame_bytes(n):
    '''What the LOOP will queue for a message of `n` payload bytes.

    `encode_ws_frame` builds an unmasked server frame, so the header is 2,
    4 or 10 bytes. Credit is charged in THESE bytes rather than the
    payload's, because these are the bytes the loop acks back: its outbox
    drain acks `len(pending)`, and pending holds encoded frames. Charging
    the payload and being credited the frame drifts by the header on every
    message -- threefold on one-byte sends, which is exactly the traffic
    that reaches the outbox cap first.
    '''
    if n <= 125:
        return n + 2
    if n <= 0xFFFF:
        return n + 4
    return n + 10


async def _ws_spend(slot, owner, nbytes):
    '''Charge a socket's window for a frame, once there is room for it.

    Until this existed `websocket.send` was not gated at all. An
    application that outran its client filled the loop's 64 KB per-slot
    outbox, and the frame the loop then had to refuse was a message the
    peer has no protocol-level way to notice is missing: measured at
    430,693 of 1,638,400 bytes delivered under a clean close frame. The
    loop was already acking a socket's drained bytes -- a WS slot on an
    executor lane answers `slot_channel_stream` -- so what was missing was
    only the window to credit them to, seeded at `websocket.accept`.

    A message bigger than the window is charged the whole window rather
    than waiting for credit that can never exist; the ack that follows
    over-credits by the difference and the clamp in `_on_ack` absorbs it.
    (Such a message is refused by the outbox anyway -- `queue_frame` caps a
    single frame at `MAX_PENDING_BYTES` -- and now says so.)
    '''
    if slot not in _exec_credit_evts:
        # No window: a socket the loop is not acking (a `--realtime` hold
        # on a WSGI lane). Nothing to wait for and nothing to charge.
        return
    if nbytes > _ASGI_CREDIT_WINDOW:
        nbytes = _ASGI_CREDIT_WINDOW
    if not await _spend(slot, owner, nbytes):
        raise ClientDisconnected()


async def _spend(slot, owner, nbytes):
    '''Wait for room in the slot's window, which its client makes by
    reading, in the chunk channel, which the loop makes, and in this turn
    of the asyncio loop, then charge the window. False, and nothing
    charged, once the connection has gone.

    `owner` is the connection's own task. All of it is asked again after
    every wait, and before the slot is read. The room one wait was for may
    be gone by the end of the next: two tasks sending to one socket waited
    for the channel together, and each was charged for the same room. And
    an ack and the disconnect can end a wait in the same pass: the slot is
    the next connection's by then, and so is the window.

    Who has waited for a turn has it: asked again it could be spent, by
    streams that did not have to wait, and its place in the line lost. And
    a connection alone on its loop gives way to nobody: its window is limit
    enough, and to give way costs it the GIL, 30 us at a time.
    '''
    waited = False
    while not _task_gone(owner):
        if _exec_credits[slot] < nbytes:
            evt = _exec_credit_evts[slot]
            evt.clear()
            await evt.wait()
        elif _port.queued() + nbytes > _ASGI_CHANNEL_WINDOW:
            await _channel_drained()
        elif (
            _turn[0] > _ASGI_TURN and not waited and len(_exec_slot_task) > 1
        ):
            await _next_turn(_exec_credits[slot])
            waited = True
        else:
            _exec_credits[slot] -= nbytes
            _turn[0] += nbytes + _ASGI_SEND_COST
            return True
    return False


async def _next_turn(room):
    # The rest of this turn is other tasks'. `room` is what this one could
    # send before it waits for its client.
    turn = _loop.create_future()
    _turn_waiters.append((turn, room))
    if not _turn[1]:
        _turn[1] = True
        _loop.call_soon(_turn_over)
    await turn


def _turn_over():
    # The next turn goes to as many as could fill it, first come first. Woken
    # all together, nearly all of 64 streams found it spent and waited again,
    # which cost them a third of their rate.
    _turn[0] = given = 0
    while _turn_waiters and given < _ASGI_TURN:
        turn, room = _turn_waiters.popleft()
        if not turn.done():
            turn.set_result(None)
            given += room
    _turn[1] = bool(_turn_waiters)
    if _turn[1]:
        _loop.call_soon(_turn_over)


async def _channel_drained():
    # Until the loop has been through the chunk channel. It says so with the
    # acks for what it then sent, and usually one is on its way. When all it
    # took was for clients that are not reading there is none, so the wait
    # is also ended by a timer, one for every waiter: the loop reads the
    # whole channel in its next pass, so that is once, not a poll.
    _exec_room_evt.clear()
    if not _room_timer[0]:
        _room_timer[0] = True
        _loop.call_later(_ROOM_RETRY, _room_retry)
    await _exec_room_evt.wait()


def _room_retry():
    _room_timer[0] = False
    _exec_room_evt.set()


def _task_gone(owner):
    # Has the connection OWNER serves gone? `owner` is the task `spawn` or
    # `spawn_ws` created for the connection a send ADDRESSES -- never the
    # caller's. Applications send to one connection from another's task: a
    # disconnect hook telling the room who left, a background task
    # broadcasting, a request pushing to a held stream. Judged by
    # asyncio.current_task(), those sends were refused when the CALLER had
    # gone and let through when the TARGET had -- into whichever client the
    # loop had given the slot to since. FastAPI's documented chat example
    # delivered every message for a departed client to the next one.
    #
    # Gone: stamped by the loop's disconnect tag (never cleared, so a task
    # that lingers past its slot's reuse cannot produce under the
    # successor's generation, nor end the successor's stream in its
    # finally), or finished -- its connection is over, and a task that
    # finished before the tag was never stamped.
    return getattr(owner, '_m0_disconnected', False) or owner.done()


async def _dropped():
    # A send to a stream whose client has gone: a no-op under ASGI spec 2.3
    # (and uvicorn's), but a YIELDING one. A producer that loops on send
    # with no other await would otherwise never let its own cancellation
    # land.
    import asyncio

    await asyncio.sleep(0)


def _describe(exc):
    # What the log says about an application error: the one-line summary it
    # has always carried (`ValueError: kaboom`), then the traceback, which
    # is where the file and line an application author needs are. uvicorn
    # logs the same traceback; without it this server said only that
    # something raised.
    import traceback

    head = '%s: %s' % (type(exc).__name__, exc)
    lines = ''.join(traceback.format_exception(exc)).rstrip('\n').split('\n')
    # The traceback ends with the exception's own summary -- its type
    # qualified by module for an application's class -- then any notes: the
    # summary is said once, at the top where a grep finds it (PR 1 review
    # M6), and the notes stay where they are.
    only = traceback.format_exception_only(exc)
    summary = only[0].rstrip('\n').split('\n')
    notes = sum(len(item.rstrip('\n').split('\n')) for item in only[1:])
    end = len(lines) - notes
    if end >= len(summary) and lines[end - len(summary):end] == summary:
        del lines[end - len(summary):end]
    return head + '\n' + '\n'.join(lines)


def _exec_on_disconnect(slot, code=0):
    # The loop closed this slot (client vanished, or end-of-stream close
    # raced): resolve the pending receive() into http.disconnect (or
    # queue websocket.disconnect), wake any credit waiter, and cancel a
    # streaming response's task. The cancellation is what stops an
    # EventStream generator; frameworks handle CancelledError as cleanup.
    # A WebSocket's task is NOT cancelled: it hears websocket.disconnect
    # from receive(), uvicorn's contract, so the application's own
    # `except WebSocketDisconnect:` cleanup runs (see spawn_ws).
    owner = _exec_slot_task.get(slot)
    if code == _PEER_FINISHED:
        # Not a disconnect: the client of a request still in flight has
        # finished SENDING (SPEC L42). Its connection is open and its
        # answer still owed -- a half-close says "that is the whole
        # request" -- so nothing is cancelled, the task is not marked gone
        # and what it sends is still delivered. Only receive() changes: it
        # answers http.disconnect, as uvicorn's does, which is how a long
        # poll learns nobody is waiting, and how a framework that listens
        # beside its stream stops one (SPEC A45). A socket has its own
        # disconnect, and a slot with no task has nobody to tell.
        if (
            owner is None
            or owner.done()
            or getattr(owner, '_m0_ws', False)
        ):
            return
        fut = _exec_disconnects.get(slot)
        if fut is None:
            fut = _loop.create_future()
            _exec_disconnects[slot] = fut
        if not fut.done():
            fut.set_result(True)
        return
    if owner is not None:
        owner._m0_disconnected = True
    fut = _exec_disconnects.get(slot)
    if fut is not None and not fut.done():
        fut.set_result(True)
    inbox = _exec_ws_inbox.get(slot)
    if inbox is not None:
        # Cost 0: a disconnect consumes no inbound window, and there is
        # no loop-side charge to ack for it.
        # The client's own close code when the loop parsed one (SPEC L28);
        # 1006, RFC 6455's "no Close arrived", when it did not.
        inbox.put_nowait(
            ({'type': 'websocket.disconnect', 'code': code or 1006}, 0)
        )
    evt = _exec_credit_evts.get(slot)
    if evt is not None:
        evt.set()
    task = _exec_stream_tasks.get(slot)
    if task is not None and not task.done():
        task.cancel()


def _exec_on_disconnect_direct(slot, code=0):
    # M0_INVERTED's disconnect is a direct call from the loop's pass, and the
    # connection's last messages may still be datagrams on the submit
    # channel this same thread reads: drain them first, or the disconnect
    # overtakes them and the application never sees what its client sent
    # last -- a message and a hang-up in the same instant lost the message
    # 3 of 3. On the pump both ride the channel, in order.
    reader = _exec_submit_reader[0]
    if reader is not None:
        reader()
    _exec_on_disconnect(slot, code)


def _exec_on_ws_message(slot, opcode, payload):
    # An inbound frame the loop's parser assembled, forwarded by the
    # handler as a tagged datagram. Opcode 1 is text (the loop already
    # validated UTF-8), 2 is binary.
    #
    # Each entry carries its COST against the loop's inbound window
    # (`WS_IN_WINDOW`): the datagram bytes -- the tag header and the
    # payload -- clamped to the window exactly as the handler's
    # `_ws_in_cost` clamps its charge. `receive()` acks the running total
    # as it consumes, which is what refills the window and resumes a
    # suspended read; queue entries that were never consumed are simply
    # never acked, and the loop's per-slot state is reset at the next
    # socket's begin.
    inbox = _exec_ws_inbox.get(slot)
    if inbox is None:
        return
    cost = _WS_TAG_HEADER + len(payload)
    if cost > _WS_IN_WINDOW:
        cost = _WS_IN_WINDOW
    if opcode == 1:
        inbox.put_nowait(
            (
                {
                    'type': 'websocket.receive',
                    'text': payload.decode('utf-8', 'replace'),
                },
                cost,
            )
        )
    else:
        inbox.put_nowait(({'type': 'websocket.receive', 'bytes': payload}, cost))


def _exec_cleanup_slot(slot):
    _exec_credits.pop(slot, None)
    _exec_credit_evts.pop(slot, None)
    _exec_disconnects.pop(slot, None)
    _exec_stream_tasks.pop(slot, None)
    _exec_ws_inbox.pop(slot, None)


def asgi_executor_init(fd, ack_fd):
    # `fd` is the OffloadPool's submit_read end, `ack_fd` the streaming
    # channel's ack read end; both already non-blocking. Submit datagrams:
    # 8 bytes = a little-endian job slot (-1 is the poison pill); 9 or 11
    # bytes = _TAG_DISCONNECT's [tag u8][slot i64 LE], the 11-byte shape
    # adding a WebSocket's close code as a u16 LE (SPEC L28); tagged WS
    # messages, bus frames and job batches are longer. Ack datagrams:
    # (slot: i32, bytes: i32) LE -- drained bytes to re-credit.
    global _exec_queue, _exec_room_evt
    import asyncio, os

    _exec_queue = None  # every event goes straight to _port (see _exec_put)
    # Read here and not in set_port, which nothing calls: the bridge stores
    # the port in this namespace itself, before it calls this.
    _marks[0] = bool(_port.marks())
    # Created here rather than at import: an asyncio.Event binds to the
    # running loop, and this is the first point where that loop exists.
    _exec_room_evt = asyncio.Event()

    def _on_submit():
        while True:
            try:
                data = os.read(fd, _WS_DATAGRAM_MAX)
            except (BlockingIOError, InterruptedError):
                return
            except OSError:
                _loop.remove_reader(fd)
                _exec_put(('job', -1))
                return
            if len(data) == 8:
                _exec_put(('job', int.from_bytes(data, 'little', signed=True)))
            elif (
                len(data) >= 9
                and data[0] == _TAG_JOB_BATCH
                and (len(data) - 1) % 8 == 0
            ):
                # [tag u8][slot i64 LE] x n: the loop's whole pass of
                # submits in one datagram. Checked BEFORE the generic
                # fallthrough, which treats an unknown shape as EOF.
                for at in range(1, len(data), 8):
                    _exec_put(
                        (
                            'job',
                            int.from_bytes(data[at : at + 8], 'little', signed=True),
                        )
                    )
            elif len(data) in (9, 11) and data[0] == _TAG_DISCONNECT:
                # [tag u8][slot i64 LE], then a WebSocket's close code as a
                # u16 LE when the loop parsed one (SPEC L28).
                _exec_on_disconnect(
                    int.from_bytes(data[1:9], 'little', signed=True),
                    int.from_bytes(data[9:11], 'little') if len(data) == 11 else 0,
                )
            elif len(data) >= _WS_TAG_HEADER and data[0] == _TAG_WS_MESSAGE:
                # [tag u8][slot i64 LE][opcode u8][payload...]
                _exec_on_ws_message(
                    int.from_bytes(data[1:9], 'little', signed=True),
                    data[9],
                    data[_WS_TAG_HEADER:],
                )
            elif len(data) >= 11 and data[0] == _TAG_BUS_FRAME:
                # [tag u8][event_id i64 LE][url_len u16 LE][url][frame...]
                _ulen = int.from_bytes(data[9:11], 'little')
                _m0_dispatch(
                    int.from_bytes(data[1:9], 'little', signed=True),
                    data[11 : 11 + _ulen].decode('utf-8', 'replace'),
                    data[11 + _ulen :],
                )
            else:
                _loop.remove_reader(fd)
                _exec_put(('job', -1))
                return

    _exec_submit_reader[0] = _on_submit

    def _on_ack():
        # Read once a turn at most, so this is a new one. Unsaid, a stream
        # that waits for its client at every window was made to give up a
        # turn it had only just been given.
        _turn[0] = 0
        while True:
            try:
                data = os.read(ack_fd, 8)
            except (BlockingIOError, InterruptedError):
                return
            except OSError:
                _loop.remove_reader(ack_fd)
                return
            if len(data) < 8:
                return
            slot = int.from_bytes(data[0:4], 'little')
            n = int.from_bytes(data[4:8], 'little')
            if slot in _exec_credits:
                # CLAMPED to the window, never merely added. An ack names a
                # SLOT and carries no generation, and the loop recycles a
                # slot the instant it closes a connection -- so an ack for
                # the stream that just ended can land after the next stream
                # on that slot has seeded its window whole. Added, that
                # lets the new stream have more than one window of bytes
                # out, and the loop's outbox for it holds one: the frame
                # past it is refused and the connection ended. min() is what
                # makes a stale ack unable to do that.
                credited = _exec_credits[slot] + n
                if credited > _ASGI_CREDIT_WINDOW:
                    credited = _ASGI_CREDIT_WINDOW
                _exec_credits[slot] = credited
                evt = _exec_credit_evts.get(slot)
                if evt is not None:
                    evt.set()
            _exec_room_evt.set()

    _loop.add_reader(fd, _on_submit)
    if ack_fd >= 0:
        _loop.add_reader(ack_fd, _on_ack)


# The Mojo side of the pump: an m0native.ExecutorPort the executor thread
# built inside this interpreter and set here before the submit reader
# existed. Every event is handed to it NOW, on this thread, inside the
# loop iteration that produced it -- a ~70 ns call into Mojo -- and the
# loop is never left: the executor thread parks in one run for its life
# (run_forever below), not a run_until_complete per pass.
_port = None
_flush_armed = [False]
# Accept sharing's stamp (`ExecutorPort.flush_round`). The port stamps the
# shared page when it hands this loop a request, and the stamp says the
# application holds the loop until a flush runs BEHIND that request's first
# step. call_soon is first in, first out, so a flush is behind every task
# created before it was queued: _spawned counts the tasks, _armed_at is the
# count when the pending flush was queued, _settled the count the stamp was
# last settled at. All stay 0 unless the port marks (two workers or more).
_marks = [False]
_spawned = [0]
_armed_at = [0]
_settled = [0]
# M0_INVERTED needs none of that: the loop's own pass is the stamp. A pass
# or flush answers 2 when requests it handed over owe their first step; this
# is set when that happened with a flush already queued AHEAD of them.
_behind = [False]
# The drain starts ONCE: a pill can reach the pump twice (macOS reports the
# lane's close after the pill as a second one) and the inverted mode's tick
# sees the same stop its backend callback did. Two drains used to end
# together; with a bound, the later one's stop landed inside lifespan
# shutdown and cut it short.
_exec_draining = [False]
# The submit channel's reader, kept for M0_INVERTED's direct disconnect
# (`_exec_on_disconnect_direct`).
_exec_submit_reader = [None]
# And once the drain has stopped the loop, the port is gone: the Mojo side
# frees its executor state as run_forever returns, and lifespan shutdown
# steps this loop again, so a task left behind that finished then reached
# freed memory (a segmentation fault, 3 of 3). Its events are dropped.
_exec_closed = [False]
# M0_INVERTED's drain starter, set by run_forever_inverted. The pass a flush
# runs can be the one that reads the shutdown pipe, and that pass has begun
# the drain: the listener is closed and the pipe no longer watched, so no
# later pass will see the stop. `_port.flush()` says so, and the drain starts
# from there -- not from the backend's next readiness or the 1 Hz tick,
# neither of which is the drain's trigger (SPEC L8).
_exec_start_drain = [None]
# What ends the serving run: a future the run's root task awaits (see
# _serve_under_a_root_task). None while nothing of the shim's is serving.
_exec_stop = [None]


def set_port(port):
    global _port
    _port = port


def _exec_put(ev):
    # Dispatch, and arm ONE flush for the end of this loop iteration: the
    # port parks each completion and pokes the loop for all of them at
    # once when _flush runs -- every done-callback of the iteration lands
    # in the same datagram, batching without a batch buffer. The port's
    # own ordering rules (begin frame before head, flush before any
    # non-begin chunk frame) are inside dispatch and unchanged.
    if _exec_closed[0]:
        return
    stopping = _port.dispatch(ev)
    if not _flush_armed[0]:
        _flush_armed[0] = True
        _armed_at[0] = _spawned[0]
        _loop.call_soon(_flush)
    if stopping and not _exec_draining[0]:
        _exec_draining[0] = True
        # The pill: the submit channel is quiet behind it. Run the
        # in-flight tasks to completion -- their events dispatch here as
        # they finish -- then stop the loop, which returns run_forever to
        # the executor thread for the final flush and lifespan shutdown.
        _loop.create_task(_finish_and_stop())


# Responses whose head was sent in this loop iteration (`_Cycle.send`).
_heads_pending = []


def _declared_length(headers):
    # The Content-Length an ASGI head declares, or -1 when it declares none
    # or one that is not digits alone: the bridge's rule
    # (`_declared_length` in response.mojo), which decides whether the loop
    # writes a stream under it.
    for name, value in headers:
        if name.lower() == b'content-length':
            if value.isdigit() and len(value) <= 18:
                return int(value)
            return -1
    return -1


def _flush():
    if _heads_pending:
        # Before the port's flush, and while the flush is still armed, so
        # a head that leaves here rides this flush and arms no other.
        due = _heads_pending[:]
        del _heads_pending[:]
        for cycle in due:
            try:
                cycle._head_due()
            except Exception as exc:
                # Its own request fails; the flush goes on. Raised out of
                # here, the flush stayed marked armed and nothing on the
                # worker was announced to the loop again (SPEC L40).
                cycle._head_failed(exc)
    owed = -1
    if _settled[0] != _spawned[0]:
        # First steps were handed to this loop since the stamp was settled.
        # Those counted when this flush was queued have run. If that is all
        # of them the stamp clears (0). If more were handed over behind it,
        # the loop has still come round: the stamp moves to now (1), or
        # stays when none of them was ahead of this flush.
        covered = _armed_at[0]
        if covered == _spawned[0]:
            _settled[0] = covered
            owed = 0
        elif covered != _settled[0]:
            _settled[0] = covered
            owed = 1
    _flush_armed[0] = False
    if _exec_closed[0]:
        return
    if _behind[0]:
        _behind[0] = False
        code = _port.flush_behind()
    elif owed < 0:
        code = _port.flush()
    else:
        code = _port.flush_round(owed)
    if code == 1 and not _exec_draining[0] and _exec_start_drain[0] is not None:
        _exec_start_drain[0]()
    if (code == 2 or _settled[0] != _spawned[0]) and not _flush_armed[0]:
        # A flush behind the first steps still owed one: what settles the
        # stamp, whether or not any of them sends anything.
        _flush_armed[0] = True
        _armed_at[0] = _spawned[0]
        _loop.call_soon(_flush)


async def _gather_in_flight():
    # Run the in-flight tasks to completion, bounded: every client is gone by
    # the pill. A socket task still running after _WS_DRAIN_GRACE is waiting
    # on something that will not come; any task still running after
    # _HTTP_DRAIN_GRACE is background work that has had its time. Each is
    # cancelled, the cancellations get _CANCEL_GRACE to land, and a task
    # that swallows its cancellation is left behind and named rather than
    # waited on (PR 3 review): past this the lifespan shutdown must run.
    import asyncio

    if not _exec_tasks:
        return
    _, pending = await asyncio.wait(list(_exec_tasks), timeout=_WS_DRAIN_GRACE)
    for t in pending:
        if getattr(t, '_m0_ws', False):
            t.cancel()
    rest = [t for t in _exec_tasks if not t.done()]
    if rest:
        _, pending = await asyncio.wait(
            rest, timeout=max(0.0, _HTTP_DRAIN_GRACE - _WS_DRAIN_GRACE)
        )
        for t in pending:
            t.cancel()
        if pending:
            # Named, as uvicorn names the tasks it cancels at shutdown: work
            # cut short is the application's to know about.
            _exec_put(
                (
                    'log',
                    -1,
                    'cancelled %d task(s) still running %.1f s into the drain'
                    % (len(pending), _HTTP_DRAIN_GRACE),
                )
            )
            _, stuck = await asyncio.wait(pending, timeout=_CANCEL_GRACE)
            if stuck:
                _exec_put(
                    (
                        'log',
                        -1,
                        '%d task(s) still running after their cancellation; '
                        'leaving them to the process exit' % len(stuck),
                    )
                )


async def _finish_and_stop():
    import asyncio

    await _gather_in_flight()
    await asyncio.sleep(0)
    _exec_closed[0] = True
    _stop_serving()


async def _drain_and_stop():
    # The INVERTED mode's graceful shutdown. The Mojo drain used to run to
    # completion inside the `_on_backend` callback below, and the
    # application's in-flight request tasks live on THIS loop: a blocking
    # drain is a loop that cannot step them, so nothing finished, the
    # drain's `active_count` never fell, and every in-flight request was
    # answered when the 5 s budget ran out rather than when it was done.
    # Measured on `/slow?ms=1500`: 5.36 s inverted against the pump's
    # 1.50, and the pump does not have the bug because its drain runs on
    # the Mojo thread while asyncio keeps running on another.
    #
    # So the drain is STEPPED, one non-blocking pass at a time, with an
    # await between passes so the loop runs everything else it has ready.
    # A millisecond, not `sleep(0)`: a zero sleep spins a core for the
    # length of the drain, and the drain's own granularity was 100 ms
    # before this.
    import asyncio

    while not _port.drain_step():
        await asyncio.sleep(0.001)
    await _gather_in_flight()
    await asyncio.sleep(0)
    # The tail the blocking drain used to run inline: a farewell to any
    # stream that appeared during the drain, the last submit flush, the
    # accept-sharing record. Before `stop()`, so `run_forever` returns to
    # a loop with nothing owed, and after it the Mojo side runs the
    # application's lifespan shutdown.
    _port.drain_finish()
    _exec_closed[0] = True
    _stop_serving()


async def _until_stopped():
    await _exec_stop[0]


def _serve_under_a_root_task():
    # The serving run is ONE run_until_complete, so the loop has a root
    # task for its whole life. anyio ends each thread of its thread pool
    # with the task it calls the root, and it finds that task by the
    # done-callback run_until_complete leaves on it (find_root_task, in
    # anyio's asyncio backend). Under a bare run_forever there was none,
    # the root was each request's own task, and every `def` handler --
    # Starlette's run_in_threadpool, so FastAPI's and FastHTML's -- started
    # a thread and ended it with its request (SPEC L37): 0.83x uvicorn on a
    # FastHTML page that an `async def` handler served at 1.09x.
    _exec_stop[0] = _loop.create_future()
    _loop.run_until_complete(_until_stopped())


def _stop_serving():
    # Ends the run above. The root task finishes first and the loop stops
    # an iteration after it, so the threads anyio bound to it are told to
    # stop on the way out. _exec_closed is already set by both callers:
    # nothing in those iterations reaches the port. Where the loop is
    # being run by something else (the shim's tests run it themselves),
    # stopping it is all there is to do.
    stop = _exec_stop[0]
    if stop is None or stop.done():
        _loop.stop()
    else:
        stop.set_result(None)


def run_forever():
    # The executor thread's whole serving life. Returns after the pill,
    # via _finish_and_stop; a task that never completes (a chunk credit
    # that never arrives) keeps it here until stop_and_join's budget runs
    # out, exactly as the per-pass pump was.
    _serve_under_a_root_task()


def run_forever_inverted(backend_fd):
    # M0_INVERTED: the event loop runs INSIDE this loop. The backend's own
    # kqueue/epoll fd is a readable fd like any other, so one readiness
    # callback runs one non-blocking pass of the Mojo loop on this thread;
    # the pass parks executor-bound requests and calls direct_job, which
    # spawns their tasks here with no datagram and no wake. Completions
    # are parked as ever and handed straight to the loop by _port.flush,
    # which in this mode runs a pass first (see the port). A 1 Hz tick
    # runs a pass for the sweeps and caches that assume one wake a second.
    # Any of the three passes can be the one that reads the shutdown pipe,
    # so each reports it and each starts the drain: the flush's through
    # _exec_start_drain.

    tick = [None]

    def _start_drain():
        # Once, from whichever callback saw the stop first; the tick is
        # cancelled so it runs no pass into a drain already under way.
        _loop.remove_reader(backend_fd)
        if tick[0] is not None:
            tick[0].cancel()
        if not _exec_draining[0]:
            _exec_draining[0] = True
            _loop.create_task(_drain_and_stop())

    def _on_backend():
        if _exec_draining[0]:
            return
        code = _port.pass_()
        if code == 1:
            _start_drain()
            return
        if not _flush_armed[0]:
            _flush_armed[0] = True
            _loop.call_soon(_flush)
        elif code == 2:
            _behind[0] = True

    def _tick():
        if _exec_draining[0]:
            return
        code = _port.pass_()
        if code == 1:
            _start_drain()
            return
        if code == 2:
            # Nothing else arms a flush behind what this pass handed over.
            if _flush_armed[0]:
                _behind[0] = True
            else:
                _flush_armed[0] = True
                _loop.call_soon(_flush)
        tick[0] = _loop.call_later(1.0, _tick)

    _exec_start_drain[0] = _start_drain
    _loop.add_reader(backend_fd, _on_backend)
    tick[0] = _loop.call_later(1.0, _tick)
    _serve_under_a_root_task()


# The request-invariant half of every executor scope, built once by
# set_scope_base. The executor path never builds a WSGI environ at all:
# Mojo hands over method/path/query/headers directly (headers as ready
# lowercase (bytes, bytes) pairs -- no CGI names, no latin-1 re-encodes,
# no Python-side re-transform), which is what closed the measured gap to
# uvicorn's parser-to-scope path.
_scope_base = None
_root_path = ''


def set_scope_base(server_name, server_port, root_path='', secure=False):
    # The WebSocket scope's invariant half. The HTTP scope no longer starts
    # here: the bridge holds its own template and builds each request's
    # scope through the C API (`_build_scope`), handing `spawn` the
    # finished dict; `spawn_ws` still assembles its scope in Python from
    # these, a handshake being per connection rather than per request.
    global _scope_base, _root_path
    try:
        port = int(server_port)
    except ValueError:
        port = 0
    _root_path = root_path
    _scope_base = {
        'type': 'http',
        'asgi': {'version': '3.0', 'spec_version': '2.3'},
        'scheme': 'https' if secure else 'http',
        'root_path': root_path,
        'server': (server_name, port),
        'client': None,
    }


class _Cycle:
    # One request on the executor. What used to be `_serve_one_exec`'s
    # three closures (receive, _emit, send) over seven per-request cells,
    # plus the done-callback closure `_task_done` built per request, is one
    # object with __slots__ and bound methods: fewer allocations on the
    # executor thread's per-request path, which is the bound at low
    # concurrency. THE OWNERSHIP RULES DO NOT MOVE with the shape: the
    # streaming mark and the cancellable stream task go on the slot's
    # OWNER, this request's own task (`self.task`), never
    # asyncio.current_task() and never what the slot's owner record names
    # in an eager first step (B29); cleanup runs only if the finishing task
    # is the owner; every "am I gone" check asks `_task_gone(self.task)`
    # about this request's own task; the credit windows are per slot.
    # `poe test-shim` sabotages each of them.
    #
    # Buffered until the application proves it is streaming (its first
    # more_body=True chunk, or a head with no body by the end of the loop
    # iteration: `_head_due`), then a credit-gated chunk producer. A
    # buffered request returns a (status, headers, body) triple and the
    # done-callback answers through the completion channel; a streaming
    # one returns None and its bytes travel as events instead --
    # ('stream_start', slot, status, headers, b''), ('stream_chunk',
    # slot, bytes), ('stream_end', slot). After stream_start the
    # completion channel must never be used for this slot again: the head
    # already answered it, and the slot may be recycled the instant the
    # loop closes it. The head crosses UNTOUCHED, both ways: the int
    # status and the (bytes, bytes) list exactly as the application sent
    # them. Mojo reads both through the C API (`build_asgi_response`), so
    # no reason phrase is formatted and no name or value is decoded to
    # str here -- a measured share of the executor thread's per-request
    # work.
    #
    # `asyncio` is imported on the rare branches that need it (a
    # disconnect wait, the switch to streaming) rather than per call: the
    # buffered request path touches it nowhere.
    #
    # `task` is this request's OWN task, set by `spawn` the moment it is
    # created: every "has this connection gone?" asks about it, never about
    # whichever task happens to be calling `send` (see `_task_gone`).
    __slots__ = (
        'slot',
        'body',
        'delivered',
        'status',
        'headers',
        'chunks',
        'total',
        'streaming',
        'aborted',
        'task',
        'completed',
        'head',
        'left',
        'told',
    )

    def __init__(self, slot, body):
        self.slot = slot
        self.body = body
        self.delivered = False
        self.status = None
        self.headers = None
        self.chunks = []
        self.total = 0
        self.streaming = False
        self.aborted = False
        self.task = None
        self.completed = False
        self.head = False
        # What a stream whose head declared a Content-Length may still
        # send; -1 for any other response (SPEC L41).
        self.left = -1
        # receive() has said http.disconnect: an application that then ends
        # without a response owed none (`run`, SPEC L46).
        self.told = False

    async def receive(self):
        if not self.delivered:
            self.delivered = True
            return {'type': 'http.request', 'body': self.body, 'more_body': False}
        if self.completed or _task_gone(self.task):
            # Answered, or gone: say so at once, uvicorn's behaviour. A
            # buffered response gets no disconnect tag, so a background
            # task that asked waited for the life of the process (and held
            # the shutdown drain to its bound); and a gone request never
            # waits on the slot's future, which belongs to the slot's next
            # request once the loop has recycled it.
            self.told = True
            return {'type': 'http.disconnect'}
        # Unlike the buffered bridge, the executor CAN observe a
        # disconnect: the loop's close sends a tag that resolves this
        # future. Shielded so a task cancellation cancels the await, not
        # the shared future.
        import asyncio

        slot = self.slot
        fut = _exec_disconnects.get(slot)
        if fut is None:
            fut = _loop.create_future()
            _exec_disconnects[slot] = fut
        await asyncio.shield(fut)
        self.told = True
        return {'type': 'http.disconnect'}

    async def _emit(self, data):
        # Split under the bus frame cap, and never outrun the loop: each
        # piece waits for its room (`_spend`). Waiting there is an await, so
        # the loop's GIL and this executor's other tasks both keep running
        # -- which is why the wait belongs here and not in the Mojo send.
        #
        # A stream whose client has gone drops what it is given, and asks
        # BEFORE touching the slot's state: the loop may already have given
        # the slot to the next response, and a send kept by the application
        # (a hub pushing to held streams) wrote into that response. Its task
        # can still be running (a finally awaiting its cleanup), which
        # `send`'s check lets through, and once the slot's next request is
        # answered, that request's task has cleaned the slot: read then, it
        # raised KeyError into whoever sent. `poe test-shim` holds this.
        slot = self.slot
        view = memoryview(data)
        for start in range(0, len(view), _ASGI_CHUNK_SPLIT):
            piece = bytes(view[start : start + _ASGI_CHUNK_SPLIT])
            if not await _spend(slot, self.task, len(piece)):
                return await _dropped()
            _exec_put(('stream_chunk', slot, piece))

    async def send(self, message):
        if self.completed or self.task.done():
            # The response is over -- answered at its final body, or by the
            # done-callback once the application returned. A send now has
            # nothing to answer, and emitting one handed it to whichever
            # request held the slot next: a task the application left
            # behind answered ANOTHER client's request with its response.
            # (uvicorn: a no-op after a disconnect, RuntimeError on a live
            # connection.) Yielding, like every dropped send.
            return await _dropped()
        t = message.get('type', '')
        if t == 'http.response.start':
            self.status = int(message.get('status', 500))
            self.headers = list(message.get('headers', []))
            if _HEAD_AT_START:
                # Looked at by the iteration's one flush (`_flush`), which
                # the body that usually follows would arm anyway: a
                # callback of its own per response cost 2.7% of the bare
                # hello row.
                _heads_pending.append(self)
                if not _flush_armed[0]:
                    _flush_armed[0] = True
                    _armed_at[0] = _spawned[0]
                    _loop.call_soon(_flush)
        elif t == 'http.response.body':
            chunk = bytes(message.get('body', b'') or b'')
            more = bool(message.get('more_body', False))
            if self.streaming:
                if chunk:
                    self._spend_declared(len(chunk))
                    await self._emit(chunk)
                if not more:
                    # The final body: end the stream on the wire NOW.
                    # Starlette runs a response's background tasks after
                    # this send, inside the same call, and ending it from
                    # `run`'s finally held the client until they were done.
                    self.completed = True
                    if _exec_stream_tasks.get(self.slot) is self.task:
                        # Ended: a later disconnect must not cancel the
                        # application's background work (uvicorn does not).
                        _exec_stream_tasks.pop(self.slot, None)
                    if not _task_gone(self.task):
                        _exec_put(('stream_end', self.slot))
                return
            if more:
                # The switch: this response is a stream. Send the head
                # through the completion channel (the pump turns it into
                # the sse_streaming response), flush what was buffered,
                # and stream from here on.
                if self.status is None:
                    raise RuntimeError(
                        'ASGI streamed a body chunk before ' 'http.response.start'
                    )
                if self.head or self.status < 200 or self.status in (204, 304):
                    # Nothing here may stream: a HEAD's response is its head
                    # (RFC 9110 §9.3.2) and a 1xx, 204 or 304 has no content
                    # (§6.4.1). Streamed, the loop -- which frames none of
                    # them -- wrote the body raw after the head, 10,000 of
                    # 10,000 bytes measured, where a keep-alive connection's
                    # next response begins (SPEC L27). Answer now with no
                    # body, as a final body would, and drop the rest:
                    # receive() then says http.disconnect, which is what
                    # stops a StreamingResponse. `_run_wsgi` is the WSGI
                    # side's same rule (SPEC K13).
                    self.completed = True
                    self.chunks = []
                    self.total = 0
                    _exec_put(('done', self.slot, self.status, self.headers, b''))
                    # Nothing else will tell the application: the loop saw
                    # an answer, not a stream, and sends no disconnect for
                    # it. A receive() parked from before this body --
                    # Starlette's listen_for_disconnect, Django's listener --
                    # waits on the slot's future, still this request's
                    # because the loop has not read this `done`: resolve it,
                    # as a departure would, but cancel nothing, so a
                    # response's background work still runs. With nothing
                    # parked, the application is cancelled if it is still
                    # running when _HEAD_GRACE has passed. Unstopped, an
                    # endless body ran for the life of the process, one task
                    # per HEAD, and held the shutdown drain open.
                    fut = _exec_disconnects.get(self.slot)
                    if fut is not None and not fut.done():
                        fut.set_result(True)
                    else:
                        _loop.call_later(_HEAD_GRACE, self._stop_unheard)
                    return
                import asyncio

                # Before anything is marked: refused here, nothing has gone
                # out, and the request is answered 500.
                self.left = _declared_length(self.headers)
                self._spend_declared(self.total + len(chunk))
                slot = self.slot
                self.streaming = True
                # This request's OWN task, the slot's owner: never
                # `asyncio.current_task()`, and never read back from the
                # slot's owner record. Starlette (so FastAPI and FastHTML)
                # runs a StreamingResponse's body inside an anyio task group,
                # so this `send` arrives from a CHILD task. Marking the child
                # left the request task's done-callback thinking it had a
                # buffered result to unpack -- one `TypeError` traceback in
                # the log per streamed response -- and pointed disconnect
                # cancellation at a task the app's task group would simply
                # restart around. And under an eager task factory this can
                # run inside `spawn`'s create_task, before `spawn` records
                # the owner: the record named the previous connection's task
                # or nothing, so the mark went to that task, and this stream
                # outlived its client, or to the child, and the request was
                # reported failed after its head (B29). `run` sets
                # `self.task` before the application starts.
                task = self.task
                task._m0_streaming = True
                _exec_stream_tasks[slot] = task
                _exec_credits[slot] = _ASGI_CREDIT_WINDOW
                _exec_credit_evts[slot] = asyncio.Event()
                _exec_put(
                    (
                        'stream_start',
                        slot,
                        self.status,
                        self.headers,
                        b'',
                    )
                )
                buffered = self.chunks
                self.chunks = []
                self.total = 0
                for piece in buffered:
                    await self._emit(piece)
                if chunk:
                    await self._emit(chunk)
                return
            # Refused BEFORE the bytes are kept: an application that catches
            # this and then answers properly must not find them at the front
            # of its real body (PR 1 review M5).
            if self.status is None:
                raise RuntimeError(
                    'ASGI sent http.response.body before http.response.start'
                )
            if chunk:
                self.chunks.append(chunk)
                self.total += len(chunk)
                if self.total > _ASGI_BUFFER_CAP:
                    raise RuntimeError(
                        'ASGI response body exceeded the buffered '
                        'bridge cap (%d bytes)' % _ASGI_BUFFER_CAP
                    )
            # The final body: answer NOW, not when the application returns.
            # Starlette runs background tasks after this send (the response
            # waited for them: 1.5 s against uvicorn's 0), and its
            # ServerErrorMiddleware sends a finished 500 before re-raising
            # (the executor replaced it with its own). Exactly one completion
            # per job either way: `done` below skips `_on_task_done`.
            self.completed = True
            body, self.chunks = b''.join(self.chunks), []
            _exec_put(('done', self.slot, self.status, self.headers, body))

    def _spend_declared(self, n):
        # A stream whose head declared its length sends that many bytes and
        # no more; the send that would pass it raises, with uvicorn's
        # words. The loop writes such a stream under its length and used
        # to trim the excess there, where the producer's credit was never
        # returned: a FileResponse over a file that grew after it was
        # measured waited for ever once a window's worth had been trimmed.
        if self.left < 0:
            return
        if n > self.left:
            raise RuntimeError('Response content longer than Content-Length')
        self.left -= n

    def _head_failed(self, exc):
        # `_flush` caught this response's `_head_due` raising: a head the
        # shim cannot read or send. Only this request fails. Cancelled, it
        # is answered 500 by its done-callback, or aborted if its stream had
        # begun, and the log says why.
        _exec_put(
            ('log', self.slot, 'a response head could not be sent: ' + _describe(exc))
        )
        if self.task is not None and not self.task.done():
            self.task.cancel()

    def _head_due(self):
        # At the end of the loop iteration http.response.start was sent in
        # (`_flush`). A response whose body follows its head at once (Starlette's Response, Django's)
        # is answered by now and this does nothing. One still without a
        # body is waiting on something -- a StreamingResponse's generator,
        # an EventStream nobody has published to -- and its head goes out
        # NOW, as uvicorn sends it: answered at the first body, a quiet
        # stream had no head for as long as it was quiet, an EventSource
        # did not open, the request counted against the loop's 256 in
        # flight, and its client could leave unheard, since nothing tells
        # an application about a request not yet answered (SPEC L40).
        #
        # It is the switch to streaming, taken as though the application
        # had sent an empty body with more to come: `send`'s own branch, so
        # the ownership rules and the HEAD, 1xx, 204 and 304 answers there
        # are this path's too. With no chunk and nothing buffered that
        # branch awaits nothing, so one step runs it whole.
        if (
            self.completed
            or self.streaming
            or self.chunks
            or self.status is None
            or self.task is None
            or self.task.done()
            or _task_gone(self.task)
        ):
            return
        if _declared_length(self.headers) >= 0:
            # A body of a declared length is not an open stream: it is
            # answered whole at its body, with that length. Streamed, the
            # loop frames it chunked and drops the length, which is what
            # Starlette's FileResponse lost here: it reads its file between
            # its head and its body (15,406 bytes of favicon chunked, where
            # uvicorn sent a Content-Length).
            return
        step = self.send(
            {'type': 'http.response.body', 'body': b'', 'more_body': True}
        )
        try:
            step.send(None)
        except StopIteration:
            return
        step.close()
        raise RuntimeError('the switch to streaming awaited with nothing to send')

    def _stop_unheard(self):
        # A HEAD answered early whose application nothing could tell (see
        # send): still running now, it is producing a body nobody reads.
        if not self.task.done():
            self.task.cancel()

    async def run(self, scope):
        if self.task is None:
            # asyncio.eager_task_factory runs a task's first step INSIDE
            # create_task, before `spawn` can record it; every "am I gone"
            # would then ask about None and a stream would never end, and
            # the switch to streaming would have no task to mark.
            import asyncio

            self.task = asyncio.current_task()
        self.head = scope.get('method') == 'HEAD'
        slot = self.slot
        try:
            await _app(scope, self.receive, self.send)
        except BaseException:
            self.aborted = True
            raise
        finally:
            if (
                self.streaming
                and not self.completed
                and not _task_gone(self.task)
            ):
                # End of a stream the application never finished with a
                # final body (a completed one ended at its final body, in
                # `send`). A normal completion ends with the chunked
                # terminator and the connection returns to keep-alive; an
                # application error after the head -- or a cancellation that
                # was not a disconnect -- aborts instead, and the loop closes
                # WITHOUT the terminator, so the client sees a truncated body
                # rather than a short one under a clean ending. So does an
                # application that stopped because receive() said its client
                # had left: Starlette cancels its stream and returns, and a
                # client that only half-closed is still reading.
                short = self.aborted or self.told
                _exec_put(('stream_abort' if short else 'stream_end', slot))

        if self.streaming or self.completed:
            return None
        if self.status is None:
            if self.told:
                # Told its client had left, the application ended without a
                # response: Django's ASGIHandler does. That is no error, and
                # uvicorn logs none (SPEC L46). Asked of what receive() SAID,
                # never of `_task_gone`: a client that closes is first a peer
                # that has finished sending (L42), which marks no task gone;
                # and an application that was never told and answers nothing
                # is broken whoever is still listening.
                return None
            raise RuntimeError(
                'ASGI application completed without sending ' 'http.response.start'
            )
        return (self.status, self.headers, b''.join(self.chunks))

    def done(self, t):
        # The done-callback: a bound method, where `_task_done` built a
        # closure per request.
        if not self.completed:
            # The rule is `_on_task_done`'s.
            _on_task_done(self.slot, t)
            return
        # Answered at its final body (see send). What ran after it, a
        # background task, is the application's own: clean up only as the
        # owner, and report a late error to the log, never to the slot,
        # which may belong to the connection's next request by now.
        _exec_tasks.discard(t)
        if _exec_slot_task.get(self.slot) is t:
            _exec_slot_task.pop(self.slot, None)
            _exec_cleanup_slot(self.slot)
        if not t.cancelled():
            exc = t.exception()
            if exc is not None and not isinstance(exc, ClientDisconnected):
                _exec_put(
                    (
                        'log',
                        self.slot,
                        'request raised after its response: ' + _describe(exc),
                    )
                )


def spawn(slot, scope, body):
    # Called from the pump. The scope arrives FINISHED: Mojo copies the
    # bridge's template (PyDict_Copy) and stores the eight per-request
    # keys through PyDict_SetItem -- method, path, raw_path, query_string,
    # http_version, headers, client (None when the loop had no peer to
    # give, which Django and Starlette branch on) and a fresh copy of the
    # lifespan state -- so the dict(_scope_base) and eight Python-level
    # stores this used to do per request are gone from the request path.
    # Every argument arrived as a stolen tuple slot through one
    # PyObject_CallObject. Completion is an event, never a callback into
    # Mojo (there is no such thing): ('done', slot, status, headers,
    # body_bytes) or ('err', slot, message) for buffered responses;
    # stream_* events for streaming ones.
    # A disconnect that reached the slot before this task existed was the
    # previous connection's (the tag precedes this job on the FIFO). So is a
    # stream task still named for the slot: its disconnect has been
    # delivered already, and left here it was cancelled a second time by
    # THIS connection's (PR 1 review M3). Both are dropped BEFORE the task
    # exists: under an eager task factory its first step runs inside
    # create_task and may register its own stream, which a pop after it
    # would take away.
    _exec_disconnects.pop(slot, None)
    _exec_stream_tasks.pop(slot, None)
    cycle = _Cycle(slot, body)
    task = _loop.create_task(cycle.run(scope))
    if _marks[0]:
        _spawned[0] += 1
    # Before the task first runs (it starts at the loop's next step), so
    # every send it makes is judged by its own task from the first one.
    cycle.task = task
    _exec_tasks.add(task)
    _exec_slot_task[slot] = task
    task.add_done_callback(cycle.done)


def _on_task_done(slot, t):
    _exec_tasks.discard(t)
    was_streaming = getattr(t, '_m0_streaming', False)
    if _exec_slot_task.get(slot) is t:
        # Still the slot's owner: the per-slot state is this task's.
        _exec_slot_task.pop(slot, None)
        _exec_cleanup_slot(slot)
    # Otherwise a newer task owns the slot (the loop recycled it while
    # this one was still winding down); its state is not ours to wipe.
    if was_streaming:
        # The stream's own finally already signalled the loop; the
        # completion channel is off limits (the slot may be recycled).
        # Surface an application error to the log only -- and not the
        # client's own departure escaping the app (ClientDisconnected from
        # a send to a gone socket), which uvicorn does not log either.
        if not t.cancelled():
            exc = t.exception()
            if exc is not None and not isinstance(exc, ClientDisconnected):
                _exec_put(('stream_note', slot, _describe(exc)))
        return
    if t.cancelled():
        _exec_put(('err', slot, 'cancelled'))
        return
    exc = t.exception()
    if exc is not None:
        _exec_put(('err', slot, _describe(exc)))
        return
    answer = t.result()
    if answer is None:
        # Nobody was left to answer (`_Cycle.run`). The job still completes,
        # once, or its slot would never come back.
        _exec_put(('unanswered', slot))
        return
    status, headers, body_bytes = answer
    _exec_put(('done', slot, status, headers, body_bytes))


def _task_done(slot):
    # The WebSocket path's done-callback: a closure per CONNECTION, which
    # is what a handshake is; the HTTP path binds `_Cycle.done` per
    # request instead. Both apply `_on_task_done`'s rule.
    def _done(t):
        _on_task_done(slot, t)

    return _done


async def _serve_one_ws(slot, scope):
    # One WebSocket connection: the loop already validated the handshake
    # and holds the ready 101; the application decides. accept releases
    # the 101 through the completion channel (via the pump); frames go
    # out as 'w' chunk-channel datagrams and come in as tagged
    # submit-channel datagrams the handler forwards from ws_message.
    import asyncio

    # This socket's own task. `send` and `receive` are closures the
    # application may call from ANY task -- a disconnect hook on another
    # socket's task, a background broadcaster -- so whether this socket has
    # gone is asked about this task, never about the caller (`_task_gone`).
    owner = asyncio.current_task()
    inbox = asyncio.Queue()
    _exec_ws_inbox[slot] = inbox
    connected = [False]
    resolved = [False]  # accept or reject reached the pump
    consumed = [0]  # cumulative inbound bytes acked back to the loop
    ended = [None]  # the disconnect, once delivered
    # This socket's own record of its accept and its close, never the
    # slot's: the loop recycles a slot the instant a connection closes, and
    # it tells the executor nothing about a socket the APPLICATION closed
    # (its close frame ends the subscription before the connection does).
    # Kept by slot, a finished socket's send or finally acted on the NEXT
    # client's accept -- a kept send delivered into it, a late finally
    # closed it, a second close rejected its handshake.
    accepted = [False]
    closed = [False]

    async def receive():
        if not connected[0]:
            connected[0] = True
            return {'type': 'websocket.connect'}
        if ended[0] is not None:
            # The client has gone and the application was told: every
            # later receive() says so again at once, uvicorn's behaviour,
            # rather than waiting on a queue nothing will ever fill.
            return ended[0]
        msg, cost = await inbox.get()
        if msg['type'] == 'websocket.disconnect':
            ended[0] = msg
        if cost and not _task_gone(owner):
            # The ack that reopens the loop's inbound window -- sent as
            # `receive()` CONSUMES, not as the message arrives, because
            # arrival is exactly what an app that stopped receiving does
            # not do. CUMULATIVE (the running total, not the delta), so
            # an 'r' frame the chunk channel had to drop heals at the
            # next consume instead of leaving the window short for ever.
            # Closure-local, so a recycled slot's new task starts at 0
            # with the loop's own counters, which 'B' reset.
            consumed[0] += cost
            _exec_put(('ws_ack', slot, consumed[0]))
        return msg

    async def send(message):
        t = message.get('type', '')
        if _task_gone(owner):
            if t == 'websocket.close':
                # Closing a socket whose client has gone: already closed.
                return
            # uvicorn's answer, and the only safe one: this socket's slot
            # may already be the next client's, and a send kept by the
            # application for a client that left was delivered there.
            raise ClientDisconnected()
        if closed[0]:
            # This socket's own close has gone out: nothing more may.
            # (uvicorn raises RuntimeError here too; a second close is
            # already done.)
            if t == 'websocket.close':
                return
            raise RuntimeError(
                'ASGI sent %r after its own websocket.close' % (t,)
            )
        if t == 'websocket.accept':
            accepted[0] = True
            # The send window, seeded BEFORE the accept reaches the pump:
            # from that moment the loop can drain frames and ack them, and
            # an ack for a slot with no window is discarded. See
            # `_ws_spend`.
            _exec_credits[slot] = _ASGI_CREDIT_WINDOW
            _exec_credit_evts[slot] = asyncio.Event()
            resolved[0] = True
            # Its headers and subprotocol ride the event: the pump puts
            # them on the 101 it holds (`_ws_accept_headers`).
            _exec_put(('ws_accept', slot, _ws_accept_headers(message)))
        elif t == 'websocket.send':
            if not accepted[0]:
                raise RuntimeError('websocket.send before websocket.accept')
            data = message.get('bytes')
            if data is None:
                payload = (message.get('text') or '').encode('utf-8')
                opcode = 1
            else:
                payload = bytes(data)
                opcode = 2
            # Backpressure: this await is the whole point. An application
            # faster than its client waits here, exactly as a streaming
            # HTTP response waits in `_emit`.
            await _ws_spend(slot, owner, _ws_frame_bytes(len(payload)))
            if _task_gone(owner):
                raise ClientDisconnected()
            _exec_put(('ws_send', slot, opcode, payload))
        elif t == 'websocket.close':
            # Closed from here on, before any await, so nothing slips in
            # behind the close frame. And the app's own receive() now says
            # the socket is over: the loop will not say so for a close the
            # application made, and an app waiting for the reply (a
            # Channels consumer that closed itself) waited for ever.
            closed[0] = True
            if ended[0] is None:
                ended[0] = {
                    'type': 'websocket.disconnect',
                    'code': int(message.get('code', 1000)),
                }
            if accepted[0]:
                # The close frame rides the same outbox, so it is charged
                # the same way. A peer that has genuinely gone is what
                # `_task_gone` covers; a merely slow one is worth waiting
                # for, because a close that overflows the outbox takes the
                # connection down without its close frame.
                try:
                    await _ws_spend(slot, owner, _ws_frame_bytes(2))
                except ClientDisconnected:
                    return
                if _task_gone(owner):
                    return
                _exec_put(('ws_close', slot, int(message.get('code', 1000))))
            else:
                resolved[0] = True
                _exec_put(('ws_reject', slot))

    failed = False
    try:
        await _app(scope, receive, send)
    except BaseException as exc:
        # An application error closes the socket with 1011 (RFC 6455
        # 7.4.1: "an unexpected condition"), never 1000, which tells the
        # client all went well. A cancellation (the drain) and the
        # client's own departure are not errors.
        failed = not isinstance(exc, (asyncio.CancelledError, ClientDisconnected))
        raise
    finally:
        if not _task_gone(owner):
            if accepted[0] and not closed[0]:
                # The app returned with the socket open: close it for it,
                # uvicorn's contract.
                _exec_put(('ws_close', slot, 1011 if failed else 1000))
            elif not resolved[0]:
                # Returned (or raised) without ever answering the
                # handshake: the held 101 must not leak its slot.
                _exec_put(('ws_reject', slot))
    return None


def spawn_ws(slot, path, query, protocol, headers, host='', port=0):
    scope = {
        'type': 'websocket',
        'asgi': {'version': '3.0', 'spec_version': '2.3'},
        'scheme': 'wss' if _scope_base['scheme'] == 'https' else 'ws',
        'root_path': _root_path,
        'server': _scope_base['server'],
        'client': (host, port) if host else None,
        'http_version': protocol.split('/')[-1],
        'path': path,
        'raw_path': path.encode('utf-8', 'replace'),
        'query_string': query,
        'headers': headers,
        'subprotocols': _ws_subprotocols(headers),
        'state': dict(_lifespan_state),
    }
    # The previous connection's stream task, as in spawn: not this
    # socket's to cancel when its client leaves (PR 1 review M3).
    _exec_stream_tasks.pop(slot, None)
    task = _loop.create_task(_serve_one_ws(slot, scope))
    if _marks[0]:
        _spawned[0] += 1
    task._m0_streaming = True
    # A socket is told its client has gone through receive() -- the
    # `websocket.disconnect` `_exec_on_disconnect` queues -- and is never
    # cancelled for it, which is why it is not a stream task: FastAPI's
    # documented `except WebSocketDisconnect:` cleanup runs only if the
    # task survives to see it. A send to the gone socket raises
    # ClientDisconnected; the drain cancels what is left
    # (`_gather_in_flight`), and this mark is how it knows a socket.
    task._m0_ws = True
    _exec_tasks.add(task)
    _exec_slot_task[slot] = task
    _exec_disconnects.pop(slot, None)
    task.add_done_callback(_task_done(slot))


# The handshake's own headers, which the server computes and an accept
# cannot supply: a second `Sec-WebSocket-Accept` or `Connection` on the 101
# contradicts the first, and no extension is negotiated, so one named here
# would have the client compress frames this server reads as they are.
# `sec-websocket-protocol` is the message's `subprotocol` field and nothing
# else, as the ASGI spec has it.
_WS_HANDSHAKE_HEADERS = frozenset((
    b'connection', b'upgrade', b'sec-websocket-accept',
    b'sec-websocket-extensions', b'sec-websocket-protocol',
    b'content-length', b'transfer-encoding',
))


def _ws_accept_headers(message):
    '''What a `websocket.accept` asks to be on the 101, as the (bytes,
    bytes) list the bridge's head reader takes: the message's `headers`
    less the handshake's own, then its `subprotocol` as the header that
    names it. A cookie set while accepting a socket exists nowhere else.
    A header that is not bytes raises here, in the application's `send`,
    where a response head's raises too.
    '''
    out = []
    for name, value in message.get('headers') or ():
        name = bytes(name).lower()
        if name not in _WS_HANDSHAKE_HEADERS:
            out.append((name, bytes(value)))
    subprotocol = message.get('subprotocol')
    if subprotocol:
        out.append((b'sec-websocket-protocol', subprotocol.encode('latin-1')))
    return out


def _ws_subprotocols(headers):
    for name, value in headers:
        if name == b'sec-websocket-protocol':
            return [p.strip() for p in value.decode('latin-1').split(',') if p.strip()]
    return []


def run(environ, body):
    if _is_asgi:
        return _run_asgi(environ, body)
    return _run_wsgi(environ, body)


def _run_wsgi(environ, body):
    # Mojo built `environ` through the C API and `body` is a real bytes
    # built with PyBytes_FromStringAndSize; both arrive as stolen tuple
    # slots. BytesIO(bytes) SHARES the immutable buffer until first write
    # (measured: getsizeof(BytesIO(b)) is ~46 bytes over the header for a
    # 256-byte b), so this line copies nothing -- the request-body path's
    # single copy already happened inside PyBytes_FromStringAndSize.
    global _body
    environ['wsgi.input'] = io.BytesIO(body)

    captured = {}
    written = []
    sent = [False]

    def start_response(status, headers, exc_info=None):
        # PEP 3333: a second call without exc_info is an application error.
        # With exc_info it must replace the stored status and headers, and may
        # only re-raise once the headers have actually gone out -- which for a
        # buffered response is never, so replacing is the branch taken; for a
        # STREAMED one the head is on the wire, and re-raising is the only
        # honest answer left.
        if exc_info is not None and sent[0]:
            raise exc_info[1].with_traceback(exc_info[2])
        if captured and exc_info is None:
            raise AssertionError('start_response() called twice without exc_info')
        captured['status'] = status
        # A list, so Mojo walks it with PyList_GetItem: PEP 3333 says list
        # and every framework sends one, so the type test is the whole
        # cost here; a tuple of pairs is copied once.
        captured['headers'] = headers if type(headers) is list else list(headers)
        return written.append

    result = _app(environ, start_response)
    try:
        # Which shape answers: a HEAD's first-item probe, a stream, or the
        # join below. Both questions read the application's headers, and a
        # malformed one -- a name that is not a str -- raises HERE, before
        # any branch has taken charge of `result`; PEP 3333 still owes the
        # application its close().
        head_probe = (
            captured
            and environ.get('REQUEST_METHOD') == 'HEAD'
            and _lazily_produced(result, captured['status'], captured['headers'])
        )
        stream = captured and _stream_this(
            result, environ, captured['status'], captured['headers']
        )
    except BaseException:
        close = getattr(result, 'close', None)
        if close is not None:
            close()
        raise
    if head_probe:
        # A HEAD to what a GET would stream (SPEC K13, L27's WSGI twin): the
        # head is all it gets, so the body is pulled to its first item --
        # an application that raises before producing anything is still an
        # ordinary 500, as for a GET -- and then closed, so a generator's
        # `finally` runs and its pool thread comes straight back. Joined,
        # as every HEAD used to be, a body that never ends never answered,
        # and held its thread until shutdown. No length is invented: RFC
        # 9110 §9.3.2 lets a HEAD omit a field known only by generating the
        # content, and the GET's stream carries none either.
        produced = False
        try:
            for chunk in result:
                if chunk:
                    produced = True
                    break
        finally:
            close = getattr(result, 'close', None)
            if close is not None:
                close()
        # A body that produced nothing is the GET's buffered case, whose
        # measured length is what write() produced: the same bytes here,
        # which the gateway measures for the head and the loop never sends.
        _body = b'' if produced else b''.join(written)
        return (captured['status'], captured['headers'], _body, False)
    if stream:
        # Stream. PEP 3333 forbids sending the headers before the first
        # non-empty chunk exists, so it is pulled now: an application that
        # raises before producing anything is still an ordinary 500, and
        # an iterable that exhausts with nothing takes the buffered path
        # with whatever write() produced.
        global _stream_result, _stream_iter, _stream_first, _stream_written
        it = iter(result)
        first = b''
        try:
            while True:
                chunk = next(it)
                if chunk:
                    first = bytes(chunk)
                    break
        except StopIteration:
            it = None
        except BaseException:
            close = getattr(result, 'close', None)
            if close is not None:
                close()
            raise
        if it is not None:
            _stream_result = result
            _stream_iter = it
            _stream_written = written
            _stream_first = b''.join(written) + first
            del written[:]
            sent[0] = True
            return (captured['status'], captured['headers'], b'', True)
        try:
            _body = b''.join(written)
        finally:
            close = getattr(result, 'close', None)
            if close is not None:
                close()
        return (captured['status'], captured['headers'], _body, False)
    try:
        # PEP 3333: everything passed to write() is transmitted before the
        # iterable's output. The iterable is drained FIRST even so, because an
        # application is allowed to call write() from inside the generator it
        # returned, and joining `written` before draining would drop those.
        chunks = b''.join(result)
        _body = b''.join(written) + chunks
    finally:
        close = getattr(result, 'close', None)
        if close is not None:
            close()
    return (
        captured.get('status', '500 Internal Server Error'),
        captured.get('headers', []),
        _body,
        False,
    )
