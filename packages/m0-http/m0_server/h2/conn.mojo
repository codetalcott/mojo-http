"""One loop's HTTP/2 connections and streams: what is written to each and how
much more it may be.

A stream has a slot of the loop's own, as a connection has. It has no
descriptor, so `slot_fds` holds `h2_stream_fd(slot)` for it: below `UNUSED`, so
never a real one and never taken for a free slot.

Nothing here reads or writes a socket or knows the loop's state, so
`loop/tls.mojo` can hold an `H2Loop`. Frames are written to their connection's
`out`, which the loop sends once a pass.
"""

from m0_server.cookie import ResponseCookieJar
from m0_server.event_loop_backend import BY_ADDRESS
from m0_server.header import (
    HEADER_VALUE_ASCII,
    HEADER_VALUE_BREAKS,
    Headers,
    KH_CONNECTION,
    KH_CONTENT_LENGTH,
    KH_SERVER,
    KH_TRANSFER_ENCODING,
    KH_UPGRADE,
    encode_latin1_header_value,
    header_value_kind,
    known_header_id,
    span_breaks_header_line,
)
from m0_server.io.bytes import Bytes
from std.time import perf_counter_ns

from .frame import (
    ACK,
    CANCEL,
    CONTINUATION,
    DATA,
    END_HEADERS,
    END_STREAM,
    GOAWAY,
    HEAD,
    HEADERS,
    NO_ERROR,
    PING,
    RST_STREAM,
    SETTINGS,
    WINDOW_UPDATE,
    write_head,
    write_u32,
)
from .hpack import (
    Decoder,
    Encoder,
    Fields,
    INDEXED,
    LITERAL,
    _append,
    _same,
    static_name,
    write_int,
    write_string,
)


@always_inline
def h2_stream_fd(slot: Int) -> Int:
    """What stands for the descriptor of the stream in `slot`: -2 and down.
    Handed to a system call by mistake it is EBADF, and never somebody's
    socket."""
    return -2 - slot


@always_inline
def is_h2_stream(fd_val: Int) -> Bool:
    return fd_val < -1


@always_inline
def h2_stream_slot(fd_val: Int) -> Int:
    """`h2_stream_fd`'s inverse, which is itself."""
    return -2 - fd_val


comptime MAX_FRAME = 16384
"""The largest frame either side sends: the default, which every peer accepts."""
comptime MAX_STREAMS = 128
"""Streams a connection may have open: SETTINGS_MAX_CONCURRENT_STREAMS."""
comptime OUT_LIMIT = 65536
"""DATA waits once this much of a connection's output is unsent."""
comptime RECV_STREAM = 1 << 20
"""What a stream's peer may send before it is told it may send more."""
comptime RECV_CONN = 1 << 20
comptime FIRST_WINDOW = 65535
comptime MOST_WINDOW = 0x7FFF_FFFF
comptime RESETS_KEPT = 32
comptime BURST = 1000
"""Frames of one unwelcome kind a connection may send at once."""
comptime REFILL_NS = 10_000_000
"""And one more for each of these after that: 100 a second."""


struct Allowance(TrivialRegisterPassable):
    """`BURST`, and what time adds. The clock is read only when it has run out."""

    var left: Int
    var since: Int

    def __init__(out self):
        self.left = BURST
        self.since = Int(perf_counter_ns())

    @always_inline
    def spend(mut self) -> Bool:
        self.left -= 1
        return self.left >= 0 or self._refill()

    @no_inline
    def _refill(mut self) -> Bool:
        var now = Int(perf_counter_ns())
        self.left += min(BURST, (now - self.since) // REFILL_NS)
        self.since = now
        return self.left >= 0

    @always_inline
    def earn(mut self):
        if self.left < BURST:
            self.left += 1


@fieldwise_init
struct Stream(TrivialRegisterPassable):
    var conn: Int
    """The slot of its connection, -1 for a slot that is no stream."""
    var at: Int
    """Where it is in its connection's `live`."""
    var id: Int
    var window: Int
    """What the peer will still take of it."""
    var recv: Int
    """What the peer may still send on it."""
    var left: Int
    """Octets of the response's body to come, -1 while that is not known."""
    var declared: Int
    """The request's Content-Length, or -1."""
    var code: Int
    """What a RST_STREAM says if it is closed unfinished."""
    var remote_done: Bool
    """The peer has ended the request."""
    var ended: Bool
    """This side has ended the response."""
    var queued: Bool
    """In its connection's `waiting`."""
    var stalled: Bool
    """Its own window is what it waits for."""
    var owner: Int
    """The connection (its place in `conns`) this counts against although it is
    over: its request is still out on another thread, and holds the slot. -1
    when it is not."""
    var serial: Int
    """That connection's, since its place may be another's by then."""


comptime NO_STREAM = Stream(
    -1, 0, 0, 0, 0, -1, -1, CANCEL, False, False, False, False, -1, 0
)


struct Conn(Movable):
    var slot: Int
    var fd: Int
    var decoder: Decoder
    var encoder: Encoder
    var out: Bytes
    var sent: Int
    """How much of `out` the socket has taken."""
    var window: Int
    var recv: Int
    var initial: Int
    """A new stream's `window`: the peer's SETTINGS_INITIAL_WINDOW_SIZE."""
    var live: List[Int]
    """The slots of its open streams."""
    var last_id: Int
    var waiting: List[Int]
    """Streams with more to send than they were let."""
    var block: Bytes
    """A header block that CONTINUATION frames are still adding to."""
    var block_stream: Int
    """Its stream, 0 while there is none."""
    var block_ends: Bool
    """Its HEADERS had END_STREAM."""
    var settled: Bool
    """The peer's first SETTINGS has come."""
    var dirty: Bool
    var leaving: Bool
    """A GOAWAY has been sent or received: it closes when its last stream does."""
    var deaf: Bool
    """Its peer has shut down its sending side: what was asked is answered, and
    nothing more is read."""
    var resets: List[Int]
    """The last streams this side reset, whose frames may still be on their way."""
    var resets_at: Int
    var serial: Int
    var away: Int
    """Streams that are over and still hold a slot (`Stream.owner`)."""
    var held: Int
    """Its responses that are streams, SSE or a producer's."""
    var faults: Allowance
    """Streams reset, by the peer or for what the peer did (CVE-2023-44487,
    CVE-2025-8671)."""
    var idles: Allowance
    """Frames that carried nothing. One that did earns one back."""
    var over: Bool
    """One of the two has run out."""

    def __init__(out self, slot: Int, fd: Int, serial: Int = 0):
        self.slot = slot
        self.fd = fd
        self.serial = serial
        self.away = 0
        self.held = 0
        self.faults = Allowance()
        self.idles = Allowance()
        self.over = False
        self.decoder = Decoder()
        self.encoder = Encoder()
        self.out = Bytes()
        self.sent = 0
        self.window = FIRST_WINDOW
        self.recv = RECV_CONN
        self.initial = FIRST_WINDOW
        self.live = List[Int]()
        self.last_id = 0
        self.waiting = List[Int]()
        self.block = Bytes()
        self.block_stream = 0
        self.block_ends = False
        self.settled = False
        self.dirty = False
        self.leaving = False
        self.deaf = False
        self.resets = List[Int]()
        self.resets_at = 0

    def forget(mut self, id: Int):
        """This side has reset stream `id`."""
        if len(self.resets) < RESETS_KEPT:
            self.resets.append(id)
            return
        self.resets[self.resets_at] = id
        self.resets_at = (self.resets_at + 1) % RESETS_KEPT

    def was_reset(self, id: Int) -> Bool:
        for r in self.resets:
            if r == id:
                return True
        return False


struct H2Loop(Movable):
    var on: Bool
    var conn_at: List[Int]
    """Each slot's index into `conns`, -1 for a slot that is no HTTP/2
    connection."""
    var conns: List[Conn]
    var free: List[Int]
    var streams: List[Stream]
    """By slot."""
    var dirty: List[Int]
    """Connections with something to send, or a stream that may go on."""
    var fields: Fields
    """The header block being read."""
    var spare: List[Bytes]
    """Output buffers no connection is using."""
    var opened: Int
    var holding: Int
    """Connections with a stream `held`: the slots they take themselves count
    against the streams' share of the loop (SPEC C20)."""
    var _by_address: Array[UInt8, BY_ADDRESS]
    """Never read: over 256 bytes, a `mut` argument is passed by its address."""

    def __init__(out self, max_conns: Int, on: Bool):
        self.on = on
        self.conn_at = List[Int](length=max_conns if on else 0, fill=-1)
        self.conns = List[Conn]()
        self.free = List[Int]()
        self.streams = List[Stream](length=max_conns if on else 0, fill=NO_STREAM)
        self.dirty = List[Int]()
        self.fields = Fields()
        self.spare = List[Bytes]()
        self.opened = 0
        self.holding = 0
        self._by_address = Array[UInt8, BY_ADDRESS](fill=0)

    # --- connections ---

    @always_inline
    def is_conn(self, slot: Int) -> Bool:
        return self.on and self.conn_at[slot] >= 0

    def open(mut self, slot: Int, fd: Int, max_list: Int):
        """`slot` speaks HTTP/2 from here. This side's SETTINGS are its first
        frame (3.4).
        """
        var i: Int
        self.opened += 1
        if len(self.free):
            i = self.free.pop()
            self.conns[i] = Conn(slot, fd, self.opened)
        else:
            i = len(self.conns)
            self.conns.append(Conn(slot, fd, self.opened))
        self.conn_at[slot] = i
        self._ready(i)
        ref out = self.conns[i].out
        write_head(out, 18, SETTINGS, 0, 0)
        _setting(out, 3, MAX_STREAMS)
        _setting(out, 4, RECV_STREAM)
        _setting(out, 6, max_list)
        self.window_update(i, 0, RECV_CONN - FIRST_WINDOW)

    def drop(mut self, slot: Int):
        """The connection is gone. Its streams went before it."""
        var i = self.conn_at[slot]
        if i < 0:
            return
        self._give_back(i)
        self.conn_at[slot] = -1
        # Its tables and lists go now, not when the record is used again.
        self.conns[i] = Conn(-1, -1)
        self.free.append(i)

    @always_inline
    def mark(mut self, i: Int):
        if not self.conns[i].dirty:
            self.conns[i].dirty = True
            self.dirty.append(self.conns[i].slot)

    def _ready(mut self, i: Int):
        """A frame is about to be added to the connection's output, which is
        then owed a send.
        """
        self.mark(i)
        if self.conns[i].out.capacity() == 0:
            if len(self.spare):
                self.conns[i].out = self.spare.pop()
            else:
                self.conns[i].out = Bytes(capacity=8192)

    def _give_back(mut self, i: Int):
        """All of `out` is sent: a connection with nothing to say holds no
        buffer."""
        var taken = Bytes()
        swap(taken, self.conns[i].out)
        self.conns[i].sent = 0
        if 8192 <= taken.capacity() <= 4 * OUT_LIMIT and len(self.spare) < 64:
            taken.clear()
            self.spare.append(taken^)

    @always_inline
    def unsent(self, i: Int) -> Int:
        return len(self.conns[i].out) - self.conns[i].sent

    def took(mut self, i: Int, n: Int):
        self.conns[i].sent += n
        if self.conns[i].sent == len(self.conns[i].out):
            self._give_back(i)

    @always_inline
    def fault(mut self, i: Int):
        if not self.conns[i].faults.spend():
            self.conns[i].over = True

    @always_inline
    def idle(mut self, i: Int):
        if not self.conns[i].idles.spend():
            self.conns[i].over = True

    # --- frames ---

    def settings_ack(mut self, i: Int):
        self._ready(i)
        write_head(self.conns[i].out, 0, SETTINGS, ACK, 0)

    def ping_ack(mut self, i: Int, data: Span[UInt8, _]):
        self._ready(i)
        ref out = self.conns[i].out
        write_head(out, 8, PING, ACK, 0)
        _append(out, data)

    def window_update(mut self, i: Int, id: Int, more: Int):
        self._ready(i)
        ref out = self.conns[i].out
        write_head(out, 4, WINDOW_UPDATE, 0, id)
        write_u32(out, more)

    def rst(mut self, i: Int, id: Int, code: Int):
        self._ready(i)
        ref out = self.conns[i].out
        write_head(out, 4, RST_STREAM, 0, id)
        write_u32(out, code)
        self.conns[i].forget(id)

    def goaway(mut self, i: Int, code: Int):
        self.conns[i].leaving = True
        var last = self.conns[i].last_id
        self._ready(i)
        ref out = self.conns[i].out
        write_head(out, 8, GOAWAY, 0, 0)
        write_u32(out, last)
        write_u32(out, code)

    # --- streams ---

    def find(self, i: Int, id: Int) -> Int:
        """The slot of the connection's open stream `id`, or -1."""
        ref live = self.conns[i].live
        for k in range(len(live)):
            if self.streams[live[k]].id == id:
                return live[k]
        return -1

    def attach(mut self, slot: Int, conn: Int, id: Int, remote_done: Bool):
        """Stream `id` of the connection in slot `conn` has `slot`."""
        ref c = self.conns[self.conn_at[conn]]
        self.streams[slot] = Stream(
            conn,
            len(c.live),
            id,
            c.initial,
            RECV_STREAM,
            -1,
            -1,
            CANCEL,
            remote_done,
            False,
            False,
            False,
            -1,
            0,
        )
        c.live.append(slot)
        c.idles.earn()

    def is_deaf(self, slot: Int) -> Bool:
        """Whether the connection of the stream in `slot` hears nothing more."""
        return self.conns[self.conn_at[self.streams[slot].conn]].deaf

    @always_inline
    def is_full(self, i: Int) -> Bool:
        return len(self.conns[i].live) + self.conns[i].away >= MAX_STREAMS

    def came_back(mut self, slot: Int):
        """The request of a stream that was over is back, and its slot free."""
        if not self.on:
            return
        ref s = self.streams[slot]
        if s.owner >= 0 and self.conns[s.owner].serial == s.serial:
            self.conns[s.owner].away -= 1
        s.owner = -1

    def detach(mut self, slot: Int, away: Bool):
        """The stream is over. The peer is told unless both sides had ended it
        (8.1, 5.4.2).
        """
        var s = self.streams[slot]
        if s.conn < 0:
            return
        var i = self.conn_at[s.conn]
        if not s.ended:
            self.rst(i, s.id, s.code)
        elif not s.remote_done:
            self.rst(i, s.id, NO_ERROR)
        ref live = self.conns[i].live
        var last = live.pop()
        if last != slot:
            live[s.at] = last
            self.streams[last].at = s.at
        self.streams[slot].conn = -1
        if s.queued:
            # At most one for each open stream, and gone with it: the queue is
            # not read while the connection's window is shut, which a peer may
            # leave it for good.
            self.streams[slot].queued = False
            ref waiting = self.conns[i].waiting
            for k in range(len(waiting)):
                if waiting[k] == slot:
                    _ = waiting.pop(k)
                    break
        if away:
            self.conns[i].away += 1
            self.streams[slot].owner = i
            self.streams[slot].serial = self.conns[i].serial
        # What the loop does for a connection with no streams left is done where
        # it is sent.
        self.mark(i)

    @always_inline
    def held_by(self, slot: Int) -> Int:
        """How many streams the connection of the one in `slot` holds."""
        return self.conns[self.conn_at[self.streams[slot].conn]].held

    def hold(mut self, slot: Int):
        var i = self.conn_at[self.streams[slot].conn]
        self.conns[i].held += 1
        if self.conns[i].held == 1:
            self.holding += 1

    def let_go(mut self, slot: Int):
        """Before `detach`, which forgets whose stream it was."""
        var i = self.conn_at[self.streams[slot].conn]
        self.conns[i].held -= 1
        if self.conns[i].held == 0:
            self.holding -= 1

    @always_inline
    def room(self, slot: Int, i: Int) -> Int:
        """How much DATA the stream may add now."""
        return min(
            min(self.streams[slot].window, self.conns[i].window),
            OUT_LIMIT - self.unsent(i),
        )

    @always_inline
    def data(mut self, slot: Int, i: Int, data: Span[UInt8, _]):
        """One DATA frame, which the caller has found room for."""
        var n = len(data)
        ref s = self.streams[slot]
        s.window -= n
        if s.left >= 0:
            s.left -= n
        s.ended = s.left == 0
        var flags = END_STREAM if s.ended else 0
        var id = s.id
        self.conns[i].window -= n
        self.conns[i].idles.earn()
        self._ready(i)
        ref out = self.conns[i].out
        write_head(out, n, DATA, flags, id)
        _append(out, data)

    def end(mut self, slot: Int):
        """The response is over, and nothing said so when its last octets went."""
        ref s = self.streams[slot]
        if s.conn < 0 or s.ended:
            return
        s.ended = True
        var id = s.id
        var i = self.conn_at[s.conn]
        self._ready(i)
        write_head(self.conns[i].out, 0, DATA, END_STREAM, id)

    def wait(mut self, slot: Int):
        """The stream has more to send than there was room for."""
        var i = self.conn_at[self.streams[slot].conn]
        if self.conns[i].deaf:
            self.mark(i)  # which ends it, if it is stuck
        ref s = self.streams[slot]
        if s.window <= 0:
            s.stalled = True
            return
        if s.queued:
            return
        s.queued = True
        self.conns[i].waiting.append(slot)

    def is_stuck(self, slot: Int, i: Int) -> Bool:
        """The stream waits for a window to open: for good, where its
        connection hears nothing more."""
        ref s = self.streams[slot]
        return s.stalled or s.queued and self.conns[i].window <= 0

    def widen(mut self, slot: Int, i: Int, more: Int) -> Bool:
        """The stream's window grew, or shrank. False when it passed 2**31 - 1."""
        ref s = self.streams[slot]
        s.window += more
        if s.window > MOST_WINDOW:
            return False
        if s.stalled and s.window > 0:
            s.stalled = False
            if not s.queued:
                s.queued = True
                self.conns[i].waiting.append(slot)
            self.mark(i)
        return True

    def interim(mut self, slot: Int):
        """`100 Continue`."""
        var id = self.streams[slot].id
        var i = self.conn_at[self.streams[slot].conn]
        self._ready(i)
        ref c = self.conns[i]
        var at = len(c.out)
        write_head(c.out, 0, HEADERS, END_HEADERS, id)
        c.encoder.begin(c.out)
        c.encoder.field(c.out, static_name(8), "100".as_bytes(), LITERAL)
        c.out[at + 2] = UInt8(len(c.out) - at - HEAD)

    def head(
        mut self,
        slot: Int,
        status: Int,
        headers: Headers,
        cookies: ResponseCookieJar,
        left: Int,
    ):
        """The response's head. `left` is its body's length, -1 when that is not
        known.
        """
        ref s = self.streams[slot]
        s.left = left
        s.ended = left == 0
        var id = s.id
        var flags = END_HEADERS | (END_STREAM if s.ended else 0)
        var i = self.conn_at[s.conn]
        self._ready(i)
        ref c = self.conns[i]
        var at = len(c.out)
        write_head(c.out, 0, HEADERS, flags, id)
        c.encoder.begin(c.out)
        if status == 200:
            c.out.append(0x88)
        else:
            c.encoder.field(c.out, static_name(8), String(status).as_bytes(), INDEXED)
        if headers.known_index(KH_SERVER) < 0:
            c.encoder.field(c.out, "server".as_bytes(), "mojo-http".as_bytes(), INDEXED)
        var length_at = headers.known_index(KH_CONTENT_LENGTH)
        var skip = SIMD[DType.int64, 4](
            Int64(headers.known_index(KH_CONNECTION)),
            Int64(headers.known_index(KH_TRANSFER_ENCODING)),
            Int64(headers.known_index(KH_UPGRADE)),
            -1,
        )
        for k in range(headers.count()):
            if skip.eq(SIMD[DType.int64, 4](Int64(k))).reduce_or():
                continue
            var name = headers.name_span(k)
            if _hop_by_hop(name):
                continue
            var value = headers.value_span(k)
            var kind = header_value_kind(value)
            if kind == HEADER_VALUE_BREAKS or span_breaks_header_line(name):
                continue
            var how = LITERAL if k == length_at or _once(name) else INDEXED
            if kind == HEADER_VALUE_ASCII:
                c.encoder.field(c.out, name, value, how)
            else:
                var latin1 = encode_latin1_header_value(String(unsafe_from_utf8=value))
                if not span_breaks_header_line(Span(latin1)):
                    c.encoder.field(c.out, name, Span(latin1), how)
        if not cookies.empty():
            for line in cookies.lines():
                c.encoder.field(c.out, "set-cookie".as_bytes(), Span(line), LITERAL)
        var length = len(c.out) - at - HEAD
        if length > MAX_FRAME:
            _split(c.out, at, length, flags, id)
            return
        c.out[at] = UInt8(length >> 16)
        c.out[at + 1] = UInt8(length >> 8 & 0xFF)
        c.out[at + 2] = UInt8(length & 0xFF)


def _setting(mut to: Bytes, id: Int, value: Int):
    to.append(0)
    to.append(UInt8(id))
    write_u32(to, value)


def _split(mut to: Bytes, at: Int, length: Int, flags: Int, id: Int):
    """A block over one frame long, as HEADERS and its CONTINUATIONs."""
    var block = Bytes(Span(to)[at + HEAD :])
    to.shrink(at)
    var k = 0
    while k < length:
        var n = min(length - k, MAX_FRAME)
        var last = END_HEADERS if k + n == length else 0
        if k == 0:
            write_head(to, n, HEADERS, (flags & ~END_HEADERS) | last, id)
        else:
            write_head(to, n, CONTINUATION, last, id)
        _append(to, Span(block)[k : k + n])
        k += n


@always_inline
def _hop_by_hop(name: Span[UInt8, _]) -> Bool:
    """What 8.2.2 bars beside the fields the loop has ids for."""
    return (len(name) == 10 and _same(name, "keep-alive".as_bytes())) or (
        len(name) == 16 and _same(name, "proxy-connection".as_bytes())
    )


@always_inline
def _once(name: Span[UInt8, _]) -> Bool:
    """A field whose value is this response's alone, and would only push others
    out of the table.
    """
    var n = len(name)
    if n == 4:
        return _same(name, "etag".as_bytes())
    if n == 8:
        return _same(name, "location".as_bytes())
    if n == 10:
        return _same(name, "set-cookie".as_bytes())
    if n == 13:
        return _same(name, "last-modified".as_bytes()) or _same(
            name, "content-range".as_bytes()
        )
    return False
