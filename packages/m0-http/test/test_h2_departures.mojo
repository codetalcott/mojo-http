"""An HTTP/2 client that leaves while its request is out on another thread.

Over HTTP/1.1 nothing closes such a slot: the connection is what the answer
goes out on. An HTTP/2 stream is reset, and then the request is still out and
nobody is waiting for it. Two things are owed. An ASGI application listening in
`receive()` is told (SPEC L42), after its job has been submitted and only if it
is still out; and whatever the request began is ended when it comes back. The
octets are a client's, on a socket pair, and the jobs are finished by the test.
"""

from std.ffi import c_int
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from m0_server import HTTPRequest, HTTPResponse, HTTPService, OK
from m0_server.c.fcntl import dup_cloexec
from m0_server.c.fd import Fd
from m0_server.c.platform import PlatformBackend
from m0_server.c.socket import ShutdownOption, close, send, shutdown
from m0_server.connection import ConnectionState
from m0_server.h2.frame import PREFACE
from m0_server.loop.h2 import _flush_h2
from m0_server.loop.offload import _flush_submits, _service_completions, _tell_departed
from m0_server.loop.request import _on_read
from m0_server.loop.state import LoopState, UNUSED, _await_write, _close_slot
from m0_server.offload import OffloadPool
from m0_server.server_config import ServerConfig
from test.support import _stream_pair


comptime SLOTS = 8


struct Hears(HTTPService):
    """Records whose client it was told has left, and whose stream ended."""

    var told: List[Int]
    var ended: List[Int]

    def __init__(out self):
        self.told = List[Int]()
        self.ended = List[Int]()

    def func(mut self, req: HTTPRequest) raises -> HTTPResponse:
        return OK("unused", "text/plain")

    def peer_finished(mut self, slot: Int, lane: Int):
        self.told.append(slot)

    def sse_slot_disconnected(mut self, slot: Int):
        self.ended.append(slot)


def _loop(mut pool: OffloadPool) -> LoopState:
    var config = ServerConfig()
    config.sse_heartbeat_ms = 0
    config.max_connections = SLOTS
    config.http2 = True
    return LoopState(Fd(-1), config, String(""), True, offload_addr=pool.addr())


def _connect(mut st: LoopState) raises -> Tuple[Int, Int]:
    """A connection in a slot of its own, and its client's end."""
    var pair = _stream_pair()
    var slot = st.provision_pool.borrow()
    st.slot_fds[slot] = pair[0]
    st.fd_to_slot[pair[0]] = slot
    st.active_count += 1
    st.provision_pool.provisions[slot].state = ConnectionState.reading_headers()
    return (slot, pair[1])


def _opening() -> List[UInt8]:
    """The preface and an empty SETTINGS."""
    var out = List[UInt8](PREFACE.as_bytes())
    for b in [0, 0, 0, 4, 0, 0, 0, 0, 0]:
        out.append(UInt8(b))
    return out^


def _get(mut to: List[UInt8], id: Int):
    """`GET /` of `http://x`, whole: HEADERS of the static table's fields."""
    for b in [0, 0, 6, 1, 5, 0, 0, 0, id, 0x82, 0x86, 0x84, 0x41, 1, 0x78]:
        to.append(UInt8(b))


def _reset(mut to: List[UInt8], id: Int):
    for b in [0, 0, 4, 3, 0, 0, 0, 0, id, 0, 0, 0, 8]:
        to.append(UInt8(b))


def _say(
    mut app: Hears, mut backend: PlatformBackend, mut st: LoopState,
    slot: Int, client: Int, octets: List[UInt8],
) raises:
    assert_equal(Int(send(Fd(c_int(client)), Span(octets), 0)), len(octets))
    _on_read(app, backend, st, st.slot_fds[slot], False)


def _streams(st: LoopState, slot: Int) -> List[Int]:
    """The slots of a connection's open streams."""
    return st.tls.h2.conns[st.tls.h2.conn_at[slot]].live.copy()


def test_what_a_departed_client_s_request_began_is_ended_when_it_comes_back() raises:
    """Its stream is reset while a thread has the request. What the thread
    then parks goes nowhere, and a stream it began has a producer, which
    nothing else will ever tell: the hook of every stream's close does. A
    response of a file has its descriptor closed, and a plain one is dropped.
    Each gives the slot back.

    covers: A44
    """
    var pool = OffloadPool(SLOTS)
    var st = _loop(pool)
    var backend = PlatformBackend()
    var app = Hears()
    var made = _connect(st)
    var conn = made[0]
    var client = made[1]
    _say(app, backend, st, conn, client, _opening())
    var free = st.provision_pool.available_count()
    var id = 1
    for kind in ["plain", "stream", "file"]:
        var ask = List[UInt8]()
        _get(ask, id)
        _say(app, backend, st, conn, client, ask)
        var open = _streams(st, conn)
        assert_equal(len(open), 1, kind)
        var s = open[0]
        assert_true(st.offload.offloaded[s], kind)
        var leave = List[UInt8]()
        _reset(leave, id)
        id += 2
        _say(app, backend, st, conn, client, leave)
        assert_equal(st.slot_fds[s], UNUSED, kind)
        assert_equal(
            st.provision_pool.available_count(), free - 1, "a slot given away while in use"
        )

        var buf = List[UInt8](length=4096, fill=0)
        assert_equal(pool.next_job(0, buf).slot, s)
        _ = pool.take_request(s)
        var response = OK("late", "text/plain")
        var file = -1
        if kind == "stream":
            response.sse_streaming = True
        elif kind == "file":
            file = dup_cloexec(client)
            response.body_fd = file
            response.body_fd_len = 4
        pool.put_response(s, response^)
        pool.complete(s)
        _service_completions(app, backend, st)
        assert_equal(len(app.ended), 1 if kind == "stream" else 0, kind)
        app.ended.clear()
        assert_equal(st.provision_pool.available_count(), free, kind)
        if file >= 0:
            # The lowest free descriptor is the next one given: this one, if
            # it was closed.
            var next = dup_cloexec(client)
            assert_true(next <= file, "the file was left open")
            close(Fd(c_int(next)))
    _close_slot(app, backend, st, conn, st.slot_fds[conn])
    close(Fd(c_int(client)))
    _ = pool.capacity


def test_only_a_request_still_out_is_told_of_its_client() raises:
    """A request opened and reset in one read is told of after its job has
    been submitted. One that came back meanwhile is not, nor is whoever has
    its slot by then; one whose connection hears nothing more is.

    covers: L42
    """
    var pool = OffloadPool(SLOTS)
    pool.enable_stream_channel()
    pool.enable_base_stream_ack()
    var st = _loop(pool)
    var backend = PlatformBackend()
    var app = Hears()
    var made = _connect(st)
    var conn = made[0]
    var client = made[1]
    var octets = _opening()
    _get(octets, 1)
    _reset(octets, 1)
    _get(octets, 3)
    _say(app, backend, st, conn, client, octets)
    assert_equal(len(app.told), 0, "told before the job it is about was sent")
    assert_equal(len(st.offload.departed), 1)
    var gone = st.offload.departed[0]
    var here = _streams(st, conn)[0]
    _flush_submits(app, backend, st)
    _tell_departed(app, st)
    assert_equal(len(app.told), 1)
    assert_equal(app.told[0], gone)
    assert_equal(len(st.offload.departed), 0)

    # Its slot is somebody else's now, whose client is there.
    st.offload.departed.append(here)
    # And one that is back.
    st.offload.offloaded[gone] = False
    st.offload.departed.append(gone)
    _tell_departed(app, st)
    assert_equal(len(app.told), 1, "told of a client that had not left")
    st.offload.offloaded[gone] = True

    # The client sends no more: the request still out is told of.
    st.tls.h2.conns[st.tls.h2.conn_at[conn]].deaf = True
    st.offload.departed.append(here)
    _tell_departed(app, st)
    assert_equal(len(app.told), 2)
    assert_equal(app.told[1], here)
    assert_false(st.offload.offloaded[conn])
    _close_slot(app, backend, st, conn, st.slot_fds[conn])
    close(Fd(c_int(client)))
    _ = pool.capacity


def test_a_stream_goes_on_for_a_client_that_has_finished_sending() raises:
    """The client of three requests sends its FIN: one streams text, one
    streams events, and one is still out. The text goes on, since its
    application ends it; the events are a subscription, and close. The
    application behind the text is told at once and the one still out as the
    pass ends, each once. The FIN stays in the socket, and is reported once,
    not on every wait. A write the socket refuses takes the registration, and
    the send that lands gives it back: it is how a client that has gone is
    heard.

    covers: A44
    """
    var pool = OffloadPool(SLOTS)
    pool.enable_stream_channel()
    pool.enable_base_stream_ack()
    var st = _loop(pool)
    var backend = PlatformBackend()
    var app = Hears()
    var made = _connect(st)
    var conn = made[0]
    var client = made[1]
    var fd = st.slot_fds[conn]
    var octets = _opening()
    for id in [1, 3, 5]:
        _get(octets, id)
    _say(app, backend, st, conn, client, octets)
    _flush_submits(app, backend, st)
    var open = _streams(st, conn)
    assert_equal(len(open), 3)
    for k in range(2):
        _ = pool.take_request(open[k])
        var response = OK("", "text/plain" if k == 0 else "text/event-stream")
        response.sse_streaming = True
        pool.put_response(open[k], response^)
        pool.complete(open[k])
    _service_completions(app, backend, st)
    assert_true(st.slot_sse[open[0]] and st.slot_sse[open[1]])

    shutdown(Fd(c_int(client)), ShutdownOption.SHUT_WR)
    _on_read(app, backend, st, fd, True)
    assert_equal(st.slot_fds[conn], fd, "the connection closed at its client's FIN")
    assert_equal(len(app.ended), 1)
    assert_equal(app.ended[0], open[1], "the stream that closed is not the subscription")
    assert_true(st.slot_sse[open[0]], "the text stream was cut at its client's FIN")
    assert_equal(len(app.told), 1)
    assert_equal(app.told[0], open[0])
    _tell_departed(app, st)
    assert_equal(len(app.told), 2)
    assert_equal(app.told[1], open[2])

    for turn in range(3):
        var n = backend.wait(0)
        assert_true(n <= (1 if turn == 0 else 0), "the FIN is reported on every wait")
        for _ in range(n):
            _on_read(app, backend, st, fd, True)
    assert_equal(st.slot_fds[conn], fd)
    assert_equal(len(app.told), 2, "told again")
    assert_true(_await_write(backend, st, conn, fd))
    assert_false(st.slot_read_armed[conn])
    st.tls.h2.mark(st.tls.h2.conn_at[conn])
    _flush_h2(app, backend, st)
    assert_true(st.slot_read_armed[conn], "unheard after a write it waited for")
    _close_slot(app, backend, st, conn, fd)
    close(Fd(c_int(client)))
    _ = pool.capacity


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
