"""HTTP/2 on the loop: frames off a connection, a slot to each stream, and one
write a pass.

A connection that opens with the preface becomes `HTTP2` and reads frames
(`_read_h2`). A request takes a slot as a connection does (`_open_stream`) and
goes through `_process_request` like any other; its response comes back through
`_finish_response`, `conn_send` and `_after_send`, which know a stream by its
`h2_stream_fd`. What they write collects in the connection's output, and
`_flush_h2` sends it as the pass ends, then lets streams that waited for room go
on.
"""

from m0_server.c.fd import Fd
from m0_server.c.socket import take_socket_error
from m0_server.connection import ConnectionState
from m0_server.event_loop_backend import EventLoopBackend
from m0_server.h2.conn import (
    MAX_FRAME,
    MOST_WINDOW,
    RECV_CONN,
    RECV_STREAM,
    h2_stream_fd,
)
from m0_server.h2.frame import (
    ACK,
    COMPRESSION_ERROR,
    CONTINUATION,
    DATA,
    END_HEADERS,
    END_STREAM,
    ENHANCE_YOUR_CALM,
    FLOW_CONTROL_ERROR,
    FRAME_SIZE_ERROR,
    GOAWAY,
    HAS_PRIORITY,
    HEAD,
    HEADERS,
    Head,
    NO_ERROR,
    PING,
    PREFACE,
    PRIORITY,
    PROTOCOL_ERROR,
    PUSH_PROMISE,
    REFUSED_STREAM,
    RST_STREAM,
    SETTINGS,
    STREAM_CLOSED,
    WINDOW_UPDATE,
    body,
    check,
    read_head,
    u32,
)
from m0_server.h2.hpack import _append
from m0_server.h2.request import MALFORMED, request_of, trailers_are_valid
from m0_server.header import (
    HeaderKey,
    KH_CONTENT_LENGTH,
    KH_EXPECT,
    ParsedRequestHeaders,
)
from m0_server.http import HTTPResponse
from m0_server.http.common_response import (
    BadRequest,
    HeadersTooLarge,
    NotImplemented,
    PayloadTooLarge,
    URITooLong,
)
from m0_server.io.bytes import Bytes
from m0_server.server import BodyReadState
from m0_server.service import HTTPService
from std.ffi import c_int
from std.memory import unsafe_memmove
from std.time import perf_counter_ns

from m0_server.loop.accept import _borrow_slot
from m0_server.loop.request import _linger_close, _process_request
from m0_server.loop.response import _finish_response, _on_write
from m0_server.loop.state import (
    LoopState,
    RECLAIM_IDLE,
    UNUSED,
    _arm_reads,
    _arm_send_deadline,
    _await_write,
    _close_slot,
    _close_streams,
    _lend_recv,
    _spend_read_edge,
    _watch_reads,
)
from m0_server.loop.tls import conn_recv

comptime PREFACE_NO = 0
comptime PREFACE_PART = 1
comptime PREFACE_WHOLE = 2

comptime H2_READS_PER_EVENT = 4
"""Reads one event takes while each fills its buffer, so an upload is not one
read a pass."""
comptime H2_READ = 4 * MAX_FRAME
"""What each read after an event's first asks for: the first filled its buffer,
so this is an upload."""
comptime BLOCK_LIMIT = 65536
"""A header block still arriving in CONTINUATIONs is refused past this."""


def _opens_h2(mut st: LoopState, slot: Int) -> Int:
    """Whether a connection's first octets are the preface, or may yet be. The
    first settles it for most HTTP/1.1 requests, and the third for every other:
    no method in use begins `PRI`.
    """
    ref p = st.provision_pool.provisions[slot]
    var n = len(p.recv_buffer)
    var want = PREFACE.as_bytes()
    for k in range(min(n, len(want))):
        if p.recv_buffer[k] != want[k]:
            # Octets that matched were counted as framed, below; a head's own
            # count is past `k`.
            if p.last_parse_len <= k:
                p.last_parse_len = 0
            return PREFACE_NO
    if n >= len(want):
        return PREFACE_WHOLE
    # Nothing of it is a head: the drain is not to frame it.
    p.last_parse_len = n
    return PREFACE_PART


def _begin_h2[
    T: HTTPService, B: EventLoopBackend
](mut handler: T, mut backend: B, mut st: LoopState, slot: Int, fd_val: Int,):
    """The preface has come. The connection speaks HTTP/2 from here, and what is
    behind it is frames.
    """
    st.tls.h2.open(slot, fd_val, st.config.max_total_header_size)
    st.provision_pool.provisions[slot].state = ConnectionState.http2()
    st.provision_pool.provisions[slot].last_parse_len = 0
    st.slot_header_start[slot] = 0
    st.reclaim.remove(slot)
    var buffer = Bytes()
    swap(buffer, st.provision_pool.provisions[slot].recv_buffer)
    if not _take(handler, backend, st, slot, fd_val, buffer, len(PREFACE.as_bytes())):
        return
    _keep(st, slot, buffer^)
    if st.provision_pool.provisions[slot].peer_eof:
        # The event that brought these said its end had come too: the next one
        # is to say so again.
        _spend_read_edge(st, slot)
    _ = _arm_reads(backend, st, slot, fd_val)


def _refuse_opening[
    T: HTTPService, B: EventLoopBackend
](mut handler: T, mut backend: B, mut st: LoopState, slot: Int, fd_val: Int,):
    """A client that agreed on `h2` opened with something else (3.4)."""
    st.tls.h2.open(slot, fd_val, st.config.max_total_header_size)
    st.tls.h2.goaway(st.tls.h2.conn_at[slot], PROTOCOL_ERROR)
    _end_h2(handler, backend, st, slot, fd_val)


def _read_h2[
    T: HTTPService, B: EventLoopBackend
](mut handler: T, mut backend: B, mut st: LoopState, slot: Int, fd_val: Int,):
    """The connection's socket is readable: take its frames."""
    if st.tls.h2.conns[st.tls.h2.conn_at[slot]].deaf:
        # It has sent its last octet; this is that end again, or the reset of a
        # client that has gone (`_hear_no_more`).
        if take_socket_error(Fd(c_int(fd_val))) != 0:
            _close_slot(handler, backend, st, slot, fd_val)
        return
    # A local for the while: a DATA frame is copied from it to another slot's
    # buffer, and a request it holds is answered with the loop's state whole.
    _lend_recv(st, slot)
    var buffer = Bytes()
    swap(buffer, st.provision_pool.provisions[slot].recv_buffer)
    for turn in range(H2_READS_PER_EVENT):
        var want = st.provision_pool.staging.capacity() if turn == 0 else H2_READ
        var have = len(buffer)
        buffer.reserve(have + want)
        var n: Int
        var reset = False
        try:
            n = Int(
                conn_recv(
                    st.tls,
                    slot,
                    fd_val,
                    Span(
                        unsafe_ptr=buffer.unsafe_ptr().unsafe_offset(have), length=want
                    ),
                )
            )
        except e:
            if e.would_block():
                break
            n = 0
            reset = True
        if n == 0:
            var i = st.tls.h2.conn_at[slot]
            if (
                reset
                or len(st.tls.h2.conns[i].live) == 0
                and st.tls.h2.unsent(i) == 0
            ):
                _close_slot(handler, backend, st, slot, fd_val)
                return
            _hear_no_more(handler, backend, st, slot, fd_val, i)
            return
        buffer._len = have + n
        if not _take(handler, backend, st, slot, fd_val, buffer, 0):
            return
        # A short read has emptied the socket, but for an end that came in the
        # same event.
        if n < want and not st.provision_pool.provisions[slot].peer_eof:
            break
        if turn == H2_READS_PER_EVENT - 1:
            _spend_read_edge(st, slot)
    _keep(st, slot, buffer^)
    _ = _arm_reads(backend, st, slot, fd_val)


def _hear_no_more[
    T: HTTPService, B: EventLoopBackend
](mut handler: T, mut backend: B, mut st: LoopState, slot: Int, fd_val: Int, i: Int,):
    """The peer has shut down its sending side with answers still owed to it.
    Whole requests get theirs, as over HTTP/1.1 (SPEC A12), and so does a
    stream its application finishes (A45); an application on the executor is
    told, before its answer or beside it (L42). A subscription closes, and so
    does a request that can no longer end.

    Nothing more is read, and the connection is watched: a client that has
    gone answers what it is sent with a reset, and a silent stream's is the
    keepalive's to find. Its windows stay as it left them: an answer goes as
    far as they let it, and ends there.
    """
    st.tls.h2.conns[i].deaf = True
    st.tls.h2.conns[i].leaving = True
    _drop_unheard(handler, backend, st, i)
    for s in st.tls.h2.conns[i].live:
        if st.offload.offloaded[s]:
            st.offload.departed.append(s)
        elif st.slot_outlasts_eof[s] and st.offload.pool()[].slot_is_executor(s):
            handler.peer_finished(s, st.offload.pool()[].lane_of(s))
    st.slot_outlasts_eof[slot] = True
    if not _watch_reads(backend, st, slot, fd_val):
        _close_slot(handler, backend, st, slot, fd_val)
        return
    st.tls.h2.mark(i)


def _drop_unheard[
    T: HTTPService, B: EventLoopBackend
](mut handler: T, mut backend: B, mut st: LoopState, i: Int,):
    """Close what a connection that hears nothing more cannot finish: an event
    stream or a hold, which has no end to wait for, a request still arriving,
    and an answer that waits for a window to open."""
    var live = st.tls.h2.conns[i].live.copy()
    for s in live:
        var subscribed = st.slot_sse[s] and not st.slot_outlasts_eof[s]
        if (
            subscribed
            or not st.tls.h2.streams[s].remote_done
            or st.tls.h2.is_stuck(s, i)
        ):
            _drop_stream(handler, backend, st, s)


@always_inline
def _keep(mut st: LoopState, slot: Int, var buffer: Bytes):
    """The start of a frame stays with its connection. A buffer with nothing in
    it does not.
    """
    if len(buffer):
        st.provision_pool.provisions[slot].recv_buffer = buffer^
    else:
        st.provision_pool.spare.take_back(buffer)


def _take[
    T: HTTPService, B: EventLoopBackend
](
    mut handler: T,
    mut backend: B,
    mut st: LoopState,
    slot: Int,
    fd_val: Int,
    mut buffer: Bytes,
    start: Int,
) -> Bool:
    """Act on every whole frame from `start` and leave the rest at the buffer's
    front. False once the connection has closed."""
    var at = start
    var n = len(buffer)
    while n - at >= HEAD:
        var h = read_head(Span(buffer), at)
        var wrong = check(h, MAX_FRAME)
        if wrong == NO_ERROR and n - at - HEAD < h.length:
            break
        var i = st.tls.h2.conn_at[slot]
        if wrong == NO_ERROR:
            # Nothing comes between a block's frames, or before the first
            # SETTINGS (6.10, 3.4).
            var block = st.tls.h2.conns[i].block_stream
            if block and (h.kind != CONTINUATION or h.stream != block):
                wrong = PROTOCOL_ERROR
            elif not st.tls.h2.conns[i].settled and h.kind != SETTINGS:
                wrong = PROTOCOL_ERROR
        if wrong == NO_ERROR:
            at += HEAD
            var payload = Span(buffer)[at : at + h.length]
            at += h.length
            if h.kind == HEADERS:
                wrong = _on_headers(handler, backend, st, slot, i, h, payload)
            elif h.kind == DATA:
                wrong = _on_data(handler, backend, st, slot, i, h, payload)
            elif h.kind == WINDOW_UPDATE:
                wrong = _on_window(
                    handler, backend, st, i, h.stream, u32(payload, 0) & MOST_WINDOW
                )
            elif h.kind == RST_STREAM:
                st.tls.h2.fault(i)
                var s = st.tls.h2.find(i, h.stream)
                if s >= 0:
                    # Nothing is owed to a stream its peer has reset.
                    st.tls.h2.streams[s].ended = True
                    st.tls.h2.streams[s].remote_done = True
                    _drop_stream(handler, backend, st, s)
                elif _is_idle(st, i, h.stream):
                    wrong = PROTOCOL_ERROR
            elif h.kind == SETTINGS:
                if h.flags & ACK == 0:
                    st.tls.h2.idle(i)
                    wrong = _on_settings(st, i, payload)
            elif h.kind == PING:
                if h.flags & ACK == 0:
                    st.tls.h2.idle(i)
                    st.tls.h2.ping_ack(i, payload)
            elif h.kind == CONTINUATION:
                st.tls.h2.idle(i)
                wrong = _on_continuation(
                    handler, backend, st, slot, i, h.flags, payload
                )
            elif h.kind == PRIORITY:
                st.tls.h2.idle(i)
                if u32(payload, 0) & MOST_WINDOW == h.stream:
                    _fail_stream(handler, backend, st, i, h.stream, PROTOCOL_ERROR)
            elif h.kind == GOAWAY:
                st.tls.h2.conns[i].leaving = True
                st.tls.h2.mark(i)
            elif h.kind == PUSH_PROMISE:
                wrong = PROTOCOL_ERROR
            if st.tls.h2.conns[i].over and wrong == NO_ERROR:
                wrong = ENHANCE_YOUR_CALM
        if wrong != NO_ERROR:
            st.tls.h2.goaway(i, wrong)
            _end_h2(handler, backend, st, slot, fd_val)
            return False
    if at >= n:
        buffer.clear()
    elif at > 0:
        var address = Int(buffer.unsafe_ptr())
        unsafe_memmove(
            dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=address),
            src=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=address + at),
            count=n - at,
        )
        buffer.shrink(n - at)
    return True


def _end_h2[
    T: HTTPService, B: EventLoopBackend
](mut handler: T, mut backend: B, mut st: LoopState, slot: Int, fd_val: Int,):
    """The connection is over. Its GOAWAY goes out, and what its client was
    still sending is read and dropped: closed on, it would answer with a reset,
    which overtakes the GOAWAY."""
    _close_streams(handler, backend, st, slot)
    _ = st.tls.flush(st.tls.h2.conn_at[slot])
    st.tls.h2.drop(slot)
    _linger_close(handler, backend, st, slot, fd_val)


@always_inline
def _is_idle(st: LoopState, i: Int, id: Int) -> Bool:
    """No request has opened stream `id` (5.1). Behind a GOAWAY that is not
    known: its HEADERS were ignored, and what follows them is too."""
    return id & 1 == 0 or (
        id > st.tls.h2.conns[i].last_id and not st.tls.h2.conns[i].leaving
    )


def _drop_stream[
    T: HTTPService, B: EventLoopBackend
](mut handler: T, mut backend: B, mut st: LoopState, s: Int,):
    _close_slot(handler, backend, st, s, h2_stream_fd(s), not st.offload.offloaded[s])


def _fail_stream[
    T: HTTPService, B: EventLoopBackend
](mut handler: T, mut backend: B, mut st: LoopState, i: Int, id: Int, code: Int,):
    """A stream error (5.4.2): RST_STREAM, and the slot goes if the stream had
    one."""
    st.tls.h2.fault(i)
    var s = st.tls.h2.find(i, id)
    if s < 0:
        st.tls.h2.rst(i, id, code)
        return
    st.tls.h2.streams[s].code = code
    st.tls.h2.streams[s].ended = False
    _drop_stream(handler, backend, st, s)


def _on_settings(mut st: LoopState, i: Int, payload: Span[UInt8, _]) -> Int:
    st.tls.h2.conns[i].settled = True
    for at in range(0, len(payload), 6):
        var id = Int(payload[at]) << 8 | Int(payload[at + 1])
        var value = u32(payload, at + 2)
        if id == 1:
            st.tls.h2.conns[i].encoder.set_limit(value)
        elif id == 2:
            if value > 1:
                return PROTOCOL_ERROR
        elif id == 4:
            if value > MOST_WINDOW:
                return FLOW_CONTROL_ERROR
            # 6.9.2: every open stream's window moves by the difference.
            var more = value - st.tls.h2.conns[i].initial
            st.tls.h2.conns[i].initial = value
            for k in range(len(st.tls.h2.conns[i].live)):
                if not st.tls.h2.widen(st.tls.h2.conns[i].live[k], i, more):
                    return FLOW_CONTROL_ERROR
        elif id == 5:
            # What this side sends is never over the least of them.
            if value < MAX_FRAME or value > 0xFF_FFFF:
                return PROTOCOL_ERROR
    st.tls.h2.settings_ack(i)
    return NO_ERROR


def _on_window[
    T: HTTPService, B: EventLoopBackend
](
    mut handler: T,
    mut backend: B,
    mut st: LoopState,
    i: Int,
    id: Int,
    more: Int,
) -> Int:
    if id == 0:
        if more == 0:
            return PROTOCOL_ERROR
        st.tls.h2.conns[i].window += more
        if st.tls.h2.conns[i].window > MOST_WINDOW:
            return FLOW_CONTROL_ERROR
        if len(st.tls.h2.conns[i].waiting):
            st.tls.h2.mark(i)
        return NO_ERROR
    var s = st.tls.h2.find(i, id)
    if s < 0:
        return PROTOCOL_ERROR if _is_idle(st, i, id) else NO_ERROR
    if more == 0:
        _fail_stream(handler, backend, st, i, id, PROTOCOL_ERROR)
    elif not st.tls.h2.widen(s, i, more):
        _fail_stream(handler, backend, st, i, id, FLOW_CONTROL_ERROR)
    return NO_ERROR


# --- requests ---


def _on_headers[
    T: HTTPService, B: EventLoopBackend
](
    mut handler: T,
    mut backend: B,
    mut st: LoopState,
    slot: Int,
    i: Int,
    h: Head,
    payload: Span[UInt8, _],
) -> Int:
    var own = body(h, payload)
    if h.stream & 1 == 0 or own.end < 0:
        return PROTOCOL_ERROR
    # The priority's five octets are the last before the block. Its stream
    # depending on itself was an error in RFC 7540 5.3.1. RFC 9113 dropped
    # priorities, and h2spec still asks for it.
    var selfish = (
        h.has(HAS_PRIORITY) and u32(payload, own.start - 5) & MOST_WINDOW == h.stream
    )
    var block = payload[own.start : own.end]
    if not h.has(END_HEADERS):
        st.tls.h2.conns[i].block_stream = h.stream
        st.tls.h2.conns[i].block_ends = h.has(END_STREAM)
        st.tls.h2.conns[i].block.clear()
        _append(st.tls.h2.conns[i].block, block)
        return NO_ERROR
    return _on_block(
        handler, backend, st, slot, i, h.stream, h.has(END_STREAM), block, selfish
    )


def _on_continuation[
    T: HTTPService, B: EventLoopBackend
](
    mut handler: T,
    mut backend: B,
    mut st: LoopState,
    slot: Int,
    i: Int,
    flags: Int,
    payload: Span[UInt8, _],
) -> Int:
    var id = st.tls.h2.conns[i].block_stream
    if id == 0:
        return PROTOCOL_ERROR
    if len(st.tls.h2.conns[i].block) + len(payload) > BLOCK_LIMIT:
        return ENHANCE_YOUR_CALM
    _append(st.tls.h2.conns[i].block, payload)
    if flags & END_HEADERS == 0:
        return NO_ERROR
    st.tls.h2.conns[i].block_stream = 0
    var block = Bytes()
    swap(block, st.tls.h2.conns[i].block)
    return _on_block(
        handler,
        backend,
        st,
        slot,
        i,
        id,
        st.tls.h2.conns[i].block_ends,
        Span(block),
        False,
    )


def _on_block[
    T: HTTPService, B: EventLoopBackend
](
    mut handler: T,
    mut backend: B,
    mut st: LoopState,
    slot: Int,
    i: Int,
    id: Int,
    ends: Bool,
    block: Span[UInt8, _],
    selfish: Bool,
) -> Int:
    """A header block is whole: a request's head, or its trailers. It is decoded
    whatever becomes of it, because the next one is read with the table this one
    leaves."""
    st.tls.h2.fields.clear()
    if not st.tls.h2.conns[i].decoder.decode(
        block, st.tls.h2.fields, st.config.max_total_header_size
    ):
        return COMPRESSION_ERROR
    var last = st.tls.h2.conns[i].last_id
    if id > last:
        if st.tls.h2.conns[i].leaving:
            return NO_ERROR
        st.tls.h2.conns[i].last_id = id
        if (
            st.config.max_keepalive_requests > 0
            and (id + 1) // 2 >= st.config.max_keepalive_requests
        ):
            st.tls.h2.goaway(i, NO_ERROR)
        if selfish:
            _fail_stream(handler, backend, st, i, id, PROTOCOL_ERROR)
        elif st.tls.h2.is_full(i):
            _fail_stream(handler, backend, st, i, id, REFUSED_STREAM)
        else:
            _open_stream(handler, backend, st, slot, i, id, ends)
        return NO_ERROR
    var s = st.tls.h2.find(i, id)
    if s < 0:
        return NO_ERROR if st.tls.h2.conns[i].was_reset(id) else STREAM_CLOSED
    if st.tls.h2.streams[s].remote_done:
        _fail_stream(handler, backend, st, i, id, STREAM_CLOSED)
    elif not ends or selfish or not trailers_are_valid(st.tls.h2.fields):
        _fail_stream(handler, backend, st, i, id, PROTOCOL_ERROR)
    else:
        _request_ends(handler, backend, st, i, s)
    return NO_ERROR


def _open_stream[
    T: HTTPService, B: EventLoopBackend
](
    mut handler: T,
    mut backend: B,
    mut st: LoopState,
    slot: Int,
    i: Int,
    id: Int,
    ends: Bool,
):
    """A request's head: a slot for its stream, as `_admit_connection` gives one
    to a connection.
    """
    var parsed: Optional[ParsedRequestHeaders] = None
    var status = request_of(st.tls.h2.fields, parsed, st.config.max_request_uri_length)
    var declared = -1
    if status == 0:
        ref headers = parsed.value().headers
        if headers.known_index(KH_CONTENT_LENGTH) >= 0:
            declared = headers.content_length()
    if status == MALFORMED or (ends and declared > 0):
        _fail_stream(handler, backend, st, i, id, PROTOCOL_ERROR)
        return
    # No longer idle, or a full loop would take this connection back to answer it.
    st.reclaim.remove(slot)
    var s = _borrow_slot(handler, backend, st)
    if s == UNUSED:
        st.tls.h2.rst(i, id, REFUSED_STREAM)
        return
    var fd_val = h2_stream_fd(s)
    st.slot_fds[s] = fd_val
    st.slot_send_offset[s] = 0
    st.slot_read_armed[s] = True
    st.slot_idle_deadline[s] = 0
    st.slot_header_start[s] = 0
    if st.config.access_log or st.config.enable_metrics:
        st.slot_header_start[s] = perf_counter_ns()
    st.offload.clear_stream(s)
    st.offload.is_head[s] = False
    var host = st.provision_pool.provisions[slot].peer_host
    st.provision_pool.provisions[s].peer_host = host^
    st.provision_pool.provisions[s].peer_port = st.provision_pool.provisions[
        slot
    ].peer_port
    st.tls.h2.attach(s, slot, id, ends)
    st.slot_idle_deadline[slot] = 0
    if status != 0:
        st.tls.h2.fault(i)
        var response: HTTPResponse
        if status == 414:
            response = URITooLong()
        elif status == 431:
            response = HeadersTooLarge()
        else:
            response = NotImplemented()
        _finish_response(handler, backend, st, s, fd_val, response^)
        return
    if ends:
        st.provision_pool.provisions[s].parsed_headers = parsed^
        st.provision_pool.provisions[s].state = ConnectionState.processing()
        _process_request(handler, backend, st, s, fd_val)
        return
    if declared > st.config.max_request_body_size:
        _finish_response(handler, backend, st, s, fd_val, PayloadTooLarge())
        return
    st.tls.h2.streams[s].declared = declared
    if parsed.value().headers.known_index(KH_EXPECT) >= 0:
        if parsed.value().headers.value_equals_ignore_case(
            HeaderKey.EXPECT, "100-continue"
        ):
            st.tls.h2.interim(s)
    st.provision_pool.provisions[s].parsed_headers = parsed^
    st.provision_pool.provisions[s].state = ConnectionState.reading_body()
    if st.config.body_read_timeout > 0:
        st.slot_idle_deadline[s] = (
            perf_counter_ns() + st.config.body_read_timeout * 1_000_000_000
        )


def _on_data[
    T: HTTPService, B: EventLoopBackend
](
    mut handler: T,
    mut backend: B,
    mut st: LoopState,
    slot: Int,
    i: Int,
    h: Head,
    payload: Span[UInt8, _],
) -> Int:
    var id = h.stream
    var n = h.length
    var own = body(h, payload)
    if own.end < 0:
        return PROTOCOL_ERROR
    if own.end == own.start:
        st.tls.h2.idle(i)
    # The connection's window counts every octet, whatever becomes of its stream
    # (6.9).
    st.tls.h2.conns[i].recv -= n
    if st.tls.h2.conns[i].recv < 0:
        return FLOW_CONTROL_ERROR
    if st.tls.h2.conns[i].recv < RECV_CONN // 2:
        st.tls.h2.window_update(i, 0, RECV_CONN - st.tls.h2.conns[i].recv)
        st.tls.h2.conns[i].recv = RECV_CONN
    var s = st.tls.h2.find(i, id)
    if s < 0:
        if _is_idle(st, i, id):
            return PROTOCOL_ERROR
        var ignored = id > st.tls.h2.conns[i].last_id or st.tls.h2.conns[i].was_reset(
            id
        )
        return NO_ERROR if ignored else STREAM_CLOSED
    if st.tls.h2.streams[s].remote_done:
        _fail_stream(handler, backend, st, i, id, STREAM_CLOSED)
        return NO_ERROR
    st.tls.h2.streams[s].recv -= n
    if st.tls.h2.streams[s].recv < 0:
        _fail_stream(handler, backend, st, i, id, FLOW_CONTROL_ERROR)
        return NO_ERROR
    var ends = h.has(END_STREAM)
    if st.provision_pool.provisions[s].state.kind != ConnectionState.READING_BODY:
        # Already answered: the rest of its body is read and dropped until the
        # RST_STREAM reaches it.
        st.tls.h2.streams[s].remote_done = ends
        return NO_ERROR
    var got = len(st.provision_pool.provisions[s].recv_buffer) + own.end - own.start
    if got > st.config.max_request_body_size:
        _finish_response(handler, backend, st, s, h2_stream_fd(s), PayloadTooLarge())
        return NO_ERROR
    if own.end > own.start:
        st.tls.h2.conns[i].idles.earn()
        _lend_recv(st, s)
        _append(
            st.provision_pool.provisions[s].recv_buffer, payload[own.start : own.end]
        )
    if ends:
        _request_ends(handler, backend, st, i, s)
        return NO_ERROR
    if st.tls.h2.streams[s].recv < RECV_STREAM // 2:
        st.tls.h2.window_update(i, id, RECV_STREAM - st.tls.h2.streams[s].recv)
        st.tls.h2.streams[s].recv = RECV_STREAM
    if st.config.body_read_timeout > 0:
        st.slot_idle_deadline[s] = (
            perf_counter_ns() + st.config.body_read_timeout * 1_000_000_000
        )
    return NO_ERROR


def _request_ends[
    T: HTTPService, B: EventLoopBackend
](mut handler: T, mut backend: B, mut st: LoopState, i: Int, s: Int,):
    """The request's body is whole: answer it."""
    st.tls.h2.streams[s].remote_done = True
    if st.provision_pool.provisions[s].state.kind != ConnectionState.READING_BODY:
        return
    var n = len(st.provision_pool.provisions[s].recv_buffer)
    var declared = st.tls.h2.streams[s].declared
    if declared >= 0 and declared != n:
        _fail_stream(handler, backend, st, i, st.tls.h2.streams[s].id, PROTOCOL_ERROR)
        return
    if declared < 0:
        # As a de-chunked body is given its length (SPEC L25): WSGI reads none
        # without one.
        st.provision_pool.provisions[s].parsed_headers.value().headers.set_known(
            KH_CONTENT_LENGTH, HeaderKey.CONTENT_LENGTH.as_bytes(), String(n).as_bytes()
        )
    st.slot_idle_deadline[s] = 0
    st.provision_pool.provisions[s].body_state = BodyReadState(
        content_length=n, bytes_read=n, header_end_offset=0, is_chunked=False
    )
    st.provision_pool.provisions[s].request_end = n
    st.provision_pool.provisions[s].state = ConnectionState.processing()
    _process_request(handler, backend, st, s, h2_stream_fd(s))


# --- output ---


def _flush_h2[
    T: HTTPService, B: EventLoopBackend
](mut handler: T, mut backend: B, mut st: LoopState,):
    """Send each connection what the pass gave it, last of all."""
    var k = 0
    while k < len(st.tls.h2.dirty):
        var slot = st.tls.h2.dirty[k]
        k += 1
        var i = st.tls.h2.conn_at[slot]
        if i >= 0 and st.tls.h2.conns[i].dirty:
            _flush_one(handler, backend, st, slot, i)
    st.tls.h2.dirty.clear()


def _flush_one[
    T: HTTPService, B: EventLoopBackend
](mut handler: T, mut backend: B, mut st: LoopState, slot: Int, i: Int,):
    var fd_val = st.slot_fds[slot]
    while True:
        if st.tls.h2.conns[i].deaf:
            # A subscription whose head came after its client had left, or an
            # answer that has used its window up.
            _drop_unheard(handler, backend, st, i)
        var owed = st.tls.h2.unsent(i)
        var went = st.tls.flush(i)
        if went < 0:
            _close_slot(handler, backend, st, slot, fd_val)
            return
        if went == 0:
            st.tls.h2.conns[i].dirty = False
            # Only a send that moved puts the deadline off: a peer that reads
            # nothing is let go.
            if st.slot_idle_deadline[slot] == 0 or st.tls.h2.unsent(i) < owed:
                _arm_send_deadline(st, slot)
            if not _await_write(backend, st, slot, fd_val):
                _close_slot(handler, backend, st, slot, fd_val)
            return
        if len(st.tls.h2.conns[i].waiting) == 0 or st.tls.h2.conns[i].window <= 0:
            break
        var waited = List[Int]()
        swap(waited, st.tls.h2.conns[i].waiting)
        for s in waited:
            if st.tls.h2.streams[s].conn != slot or not st.tls.h2.streams[s].queued:
                continue
            st.tls.h2.streams[s].queued = False
            _on_write(handler, backend, st, h2_stream_fd(s))
        if st.tls.h2.unsent(i) == 0:
            break
    st.tls.h2.conns[i].dirty = False
    if len(st.tls.h2.conns[i].live) == 0:
        if st.tls.h2.conns[i].leaving:
            _end_h2(handler, backend, st, slot, fd_val)
            return
        st.reclaim.push_back(RECLAIM_IDLE, slot)
        # Between requests, as a kept-alive connection is.
        if st.config.idle_timeout > 0:
            st.slot_idle_deadline[slot] = (
                perf_counter_ns() + st.config.idle_timeout * 1_000_000_000
            )
    else:
        st.slot_idle_deadline[slot] = 0
    _ = _arm_reads(backend, st, slot, fd_val)
