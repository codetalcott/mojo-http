"""Cross-worker SSE broadcast bus.

`M0_WORKERS>1` forks, and each worker's SSE registry only reaches the
connections that worker accepted. This bus is what carries a broadcast to the
*other* workers: one datagram channel per worker, created before the fork so
every process inherits every descriptor. A worker that broadcasts writes one
datagram to each peer's channel; each worker's event loop watches its own
channel and hands received frames to the handler through `sse_peer_frame`.

Why SOCK_DGRAM socketpairs and not pipes: datagrams preserve message
boundaries, so concurrent writers on one channel can never interleave bytes
mid-frame — a pipe only guarantees that up to PIPE_BUF, and a rendered HTML
fragment clears 4KB easily. Delivery is fire-and-forget on a full buffer
(non-blocking send, drop on EAGAIN), the same policy the registry applies to
a slot past MAX_PENDING_BYTES: a stalled peer loses frames rather than
stalling the broadcaster.

Wire format, one datagram per frame:

    [event_id: 8 bytes little-endian][url_len: 2 bytes LE][url][frame bytes]

The frame bytes are the complete SSE frame, verbatim — the receiving worker
queues them with `notify_frame` exactly as if it had broadcast them itself.
"""


from m0_server.c.fcntl import set_nonblocking
from m0_server.c.fd import Fd
from m0_server.c.socket import (
    send, recv, setsockopt, SocketOption, SOL_SOCKET,
)
from m0_server.c.socketpair import socketpair_dgram
from m0_server.c.platform import MSG_DONTWAIT
from m0_server.offload_wire import append_i64_le, read_i64_le
from std.ffi import c_int

# Per-call non-blocking I/O. `set_nonblocking` was a silent no-op on ARM64
# macOS until `_fcntl` learned the Darwin variadic convention (see
# c/fcntl.mojo) — a blocking recv() inside the drain loop wedged the event
# loop until the next datagram arrived. O_NONBLOCK works now, but the
# per-call flag stays: it makes each recv/send non-blocking by construction
# rather than by fd state, and it costs nothing.

# One frame per datagram, so the socket buffers bound the largest broadcast
# that can cross workers. 64KB matches the registry's MAX_PENDING_BYTES: a
# frame too big for this bus is also too big for any subscriber's pending
# buffer, so nothing deliverable is ever dropped here.
comptime BUS_MAX_FRAME = 65536
comptime _BUS_HEADER = 10  # 8-byte event id + 2-byte url length

comptime MAX_CHANNEL = 65535
"""Longest channel name the bus wire format can carry (a `uint16` field)."""

comptime BUS_DATAGRAM_MAX = _BUS_HEADER + MAX_CHANNEL + BUS_MAX_FRAME
"""The largest datagram a publisher puts on the bus, 131,081 bytes: the
header, a channel name of `MAX_CHANNEL` bytes and a frame of
`BUS_MAX_FRAME`. Every publisher refuses past either bound
(`publish_to_channels` here, `m0pub.publish` and the shim's `publish` in
Python), and `BusReader` reads whole every datagram up to it. The socket
buffers take one on both platforms (`SO_SNDBUF`/`SO_RCVBUF` of 256 KB,
which Linux doubles)."""

comptime CHANNEL_CONTROL_BYTE = UInt8(1)
"""The byte that opens a RESERVED channel name (`\\x01<kind>/<slot>[/<lane>]`).

The m0-wsgi handler interprets a bus frame whose channel starts with this
byte as an internal control frame addressed at a connection SLOT — inject
these bytes into that slot's stream, unsubscribe it, re-point it at another
channel. Those senders (`asgi_executor`'s chunk frames, `handler`'s hold
frames) build their datagrams directly with `encode_bus_frame`; they never
come through `publish_to_channels`.

Application fan-out does, and an application's channel name is frequently
user input (a room name, a username, a POST field). So the namespaces are
kept apart HERE, at the boundary untrusted names cross, by
`channel_is_reserved` — not by the older claim that a control byte "cannot"
appear in a channel because HTTP header values reject control characters.
That reasoning only ever covered the `M0-Channel` header; a channel handed
to `publish()` is an ordinary string, and `%01` in a form body decodes to a
real 0x01. See `test_broadcast.mojo::test_publish_rejects_reserved_channel`.
"""


def channel_is_reserved(url: String) -> Bool:
    """Whether `url` is in the internal control namespace (leading 0x01).

    The one predicate every publish boundary asks — Mojo's here, and the
    two Python ones in `bridge.mojo`'s shim and `m0pub.py`, which must
    agree with it byte for byte.
    """
    var ub = url.as_bytes()
    return len(ub) > 0 and ub[0] == CHANNEL_CONTROL_BYTE
comptime _BUS_SOCKET_BUF = 262144


struct BroadcastBus(Copyable, Movable):
    """One receive channel per worker, every worker holding every send end.

    Create **before** `fork_all()` so the descriptors are inherited; the fds
    are plain ints, so copying the bus into per-worker state is free. Worker
    `i` passes `read_fd(i)` to the server (the event loop drains it) and
    publishes with `publish(i, ...)`, which skips its own channel — the local
    registry already queued the frame directly.
    """

    var read_fds: List[Int]
    var write_fds: List[Int]

    def __init__(out self, num_workers: Int) raises:
        """Create channels for `num_workers` workers, pre-fork."""
        self.read_fds = List[Int]()
        self.write_fds = List[Int]()
        for _ in range(num_workers):
            var pair = socketpair_dgram()
            # Belt (O_NONBLOCK on the fds) and braces (MSG_DONTWAIT on
            # every send/recv): either alone suffices now that fcntl works
            # on ARM64 macOS, and both together survive either regressing.
            set_nonblocking(Fd(c_int(pair[0])))
            set_nonblocking(Fd(c_int(pair[1])))
            # Default UNIX dgram buffers are far too small for a 64KB frame
            # (2KB on macOS). Sized to hold a few max-size frames.
            setsockopt(
                Fd(c_int(pair[1])), Int32(SOL_SOCKET),
                SocketOption.SO_SNDBUF.value, Int32(_BUS_SOCKET_BUF),
            )
            setsockopt(
                Fd(c_int(pair[0])), Int32(SOL_SOCKET),
                SocketOption.SO_RCVBUF.value, Int32(_BUS_SOCKET_BUF),
            )
            self.read_fds.append(pair[0])
            self.write_fds.append(pair[1])

    def __init__(out self, *, read_fds: List[Int], write_fds: List[Int]):
        """Adopt channels created by another process image.

        A spawned worker (`--spawn-workers`) inherits the parent's socketpairs
        by fd number across its `exec` and rebuilds the bus from them; the
        pairs are neither created nor closed here.
        """
        self.read_fds = read_fds.copy()
        self.write_fds = write_fds.copy()

    def size(self) -> Int:
        return len(self.read_fds)

    def read_fd(self, worker: Int) -> Int:
        """The channel worker `worker` drains — pass to the server."""
        if worker < 0 or worker >= len(self.read_fds):
            return -1
        return self.read_fds[worker]

    def publish(
        self, from_worker: Int, url: String, event_id: Int, frame: Span[Byte, _]
    ) -> Int:
        """Send one frame to every worker except `from_worker`.

        Returns how many channels took it — `publish_to_channels`' count.
        """
        return publish_to_channels(self.write_fds, from_worker, url, event_id, frame)


def publish_to_channels(
    write_fds: List[Int], skip_worker: Int,
    url: String, event_id: Int, frame: Span[Byte, _],
) -> Int:
    """Send one frame to every channel except `skip_worker`'s.

    The free-function form exists so a consumer can hold just the write fds
    (plain ints) instead of the whole bus — `DatastarStream` does, keeping
    its constructor non-raising. Best-effort by design: a peer whose channel
    is full misses the frame (matching per-slot backpressure), and frames
    over BUS_MAX_FRAME are not sent at all — no subscriber could accept them
    anyway.

    Returns how many channels took the datagram. Best-effort is not the same
    as silent: 0 for a frame over `BUS_MAX_FRAME`, a reserved channel or an
    over-long name, and fewer than the channels addressed when some were
    full. A producer that builds every frame whole (`apps/blobs`) counts the
    shortfall, because the refusal is otherwise invisible — the frame is
    simply never seen, and a frame that grew past the limit with the
    application's state looks exactly like a producer that stopped.

    A RESERVED channel name is refused outright (`channel_is_reserved`):
    this is the application fan-out path, so its `url` may be user input,
    and the control namespace addresses connection slots directly. Internal
    senders do not come through here — they build their datagrams with
    `encode_bus_frame` and send them themselves.
    """
    if len(frame) > BUS_MAX_FRAME:
        return 0
    if channel_is_reserved(url):
        return 0
    # `encode_bus_frame` writes the channel length into two bytes, so a
    # longer name would be truncated modulo 65536 and the receiver would
    # split the datagram in the wrong place — a frame delivered to the
    # wrong channel with part of the name prepended to its payload. The
    # two Python publishers refuse the same length; this is the third.
    if url.byte_length() > MAX_CHANNEL:
        return 0
    var datagram = encode_bus_frame(url, event_id, frame)
    var sent = 0
    for w in range(len(write_fds)):
        if w == skip_worker:
            continue
        try:
            _ = send(
                Fd(c_int(write_fds[w])),
                Span(datagram),
                MSG_DONTWAIT,
            )
            sent += 1
        except:
            pass  # full or gone: drop for that peer alone
    return sent


def reserved_stream_url(kind: String, slot: Int, lane: Int = -1) -> String:
    """Build a reserved channel name: `\\x01<kind>/<slot>[/<lane>]`.

    The namespace `channel_is_reserved` refuses at every publish boundary,
    used by the internal senders that address a connection SLOT on the loop:
    the executor's stream frames (`b`/`s`/`e`/`w`/`x`/`r`), a pool thread's
    hold (`h`, `H`). The lane is the sender's own mount index, appended only
    when it has one (so the unmounted wire format is unchanged); it is how
    the loop handler routes a disconnect tag or an inbound WS message back
    to the executor or mount that owns the slot — the name is stored as the
    subscription's filter url, so the routing needs no side table that
    could drift. `m0_wsgi.handler.asgi_stream_url` is this function under
    its older name.
    """
    var b = List[UInt8]()
    b.append(CHANNEL_CONTROL_BYTE)
    for ch in kind.as_bytes():
        b.append(ch)
    b.append(UInt8(ord("/")))
    for ch in String(slot).as_bytes():
        b.append(ch)
    if lane >= 0:
        b.append(UInt8(ord("/")))
        for ch in String(lane).as_bytes():
            b.append(ch)
    return String(StringSpan(unsafe_from_utf8=Span(b)))


def encode_bus_frame(url: String, event_id: Int, frame: Span[Byte, _]) -> List[UInt8]:
    """[event_id: 8 LE][url_len: 2 LE][url][frame]."""
    var out = List[UInt8](capacity=_BUS_HEADER + url.byte_length() + len(frame))
    append_i64_le(out, event_id)
    var url_len = url.byte_length()
    out.append(UInt8(url_len & 0xFF))
    out.append(UInt8((url_len >> 8) & 0xFF))
    out.extend(Span(url.as_bytes()))
    out.extend(frame)
    return out^


struct BusFrame(Movable):
    """One decoded bus datagram."""
    var url: String
    var event_id: Int
    var frame: List[UInt8]

    def __init__(out self, var url: String, event_id: Int, var frame: List[UInt8]):
        self.url = url^
        self.event_id = event_id
        self.frame = frame^


def decode_bus_frame(datagram: Span[Byte, _]) -> Optional[BusFrame]:
    """Inverse of `encode_bus_frame`; None for anything malformed.

    A truncated or garbage datagram is dropped, never delivered partially —
    the bus is same-machine same-binary, so malformed here means a bug, and
    a dropped frame is a far smaller failure than corrupt bytes on an SSE
    stream.
    """
    if len(datagram) < _BUS_HEADER:
        return None
    var event_id = read_i64_le(datagram, 0)
    var url_len = Int(datagram[8]) | (Int(datagram[9]) << 8)
    if _BUS_HEADER + url_len > len(datagram):
        return None
    var url_bytes = List[UInt8](capacity=url_len)
    for i in range(url_len):
        url_bytes.append(datagram[_BUS_HEADER + i])
    var url = String(StringSpan(unsafe_from_utf8=Span(url_bytes)))
    var frame = List[UInt8](capacity=len(datagram) - _BUS_HEADER - url_len)
    for i in range(_BUS_HEADER + url_len, len(datagram)):
        frame.append(datagram[i])
    return BusFrame(url^, event_id, frame^)


struct BusReader(Movable):
    """The receiving end of bus channels: one buffer, made at the first
    drain and kept, and a count of the datagrams it refused.

    The event loop keeps one (`LoopState.bus_reader`) for every channel it
    drains in this codec: its `BroadcastBus` channel and, where an executor
    or a streaming pool runs, the chunk channel. The buffer used to be 70 KB, allocated and zero-filled on every
    drain, and shorter than the datagrams the publishers send: a channel
    name and a frame both near their bounds made one up to
    `BUS_DATAGRAM_MAX`, and the kernel cut it to the buffer. Cut, it still
    decoded -- the frame's tail was simply missing -- and went to the
    subscribers short.

    The buffer is now one byte longer than `BUS_DATAGRAM_MAX`. A SOCK_DGRAM
    `recv` into a buffer shorter than the datagram copies what fits,
    discards the rest and returns the buffer's length, on Linux and on
    macOS alike, so a datagram that FILLS the buffer is longer than any
    publisher sends, cut or not, and is refused rather than decoded.
    `MSG_TRUNC` says less, and differently per platform: Linux's `recv`
    returns a cut datagram's real length when it is passed, macOS's ignores
    it, and only `recvmsg`'s flags carry it on both."""

    var buf: List[UInt8]
    var refused: Int
    """Datagrams drained and not delivered, since the reader was made:
    longer than `BUS_DATAGRAM_MAX` (cut by the kernel, or longer than any
    publisher sends), or malformed. The event loop reports it on
    `/__metrics` as `http_bus_frames_refused_total`."""
    var taken: Int
    """The bytes the last drain took off its channel, refused datagrams
    included."""

    def __init__(out self):
        self.buf = List[UInt8]()
        self.refused = 0
        self.taken = 0

    def drain(mut self, read_fd: Int) -> List[BusFrame]:
        """Read every waiting datagram off a bus channel; decode what parses.

        The channel is non-blocking; EAGAIN ends the drain. The event loop
        calls this on read-readiness — edge-triggered registration means
        every pending datagram must be consumed before returning. A datagram
        that is not delivered is counted in `refused`, never delivered in
        part, and the drain goes on to the next. An EMPTY datagram ends the
        drain uncounted: 0 is also what macOS's `recv` returns at the end of
        a datagram pair, and no publisher sends one (every encoder writes
        the 10-byte header).
        """
        if len(self.buf) == 0:
            self.buf.resize(BUS_DATAGRAM_MAX + 1, 0)
        self.taken = 0
        var frames = List[BusFrame]()
        var fd = Fd(c_int(read_fd))
        while True:
            var n: UInt
            try:
                n = recv(fd, Span(self.buf), MSG_DONTWAIT)
            except:
                break  # EAGAIN: drained (or the channel died; either way, done)
            if n == 0:
                break
            self.taken += Int(n)
            if Int(n) > BUS_DATAGRAM_MAX:
                self.refused += 1
                continue
            var decoded = decode_bus_frame(Span(self.buf)[: Int(n)])
            if decoded:
                frames.append(decoded.take())
            else:
                self.refused += 1
        return frames^


def drain_bus_channel(read_fd: Int) -> List[BusFrame]:
    """`BusReader.drain` with a reader of its own, for a caller that keeps
    none: its buffer is made for this one drain, and what it refused is
    not reported. The event loop keeps a reader instead."""
    var reader = BusReader()
    return reader.drain(read_fd)
