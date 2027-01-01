"""HTTP/2 frames, RFC 9113 4 and 6: nine octets to a head and back, and what
each payload holds.

Pure functions. Which frame may come when is the connection's rule, not decided
here; whether one is well formed by itself (its size, its stream, its padding)
is `check`.
"""

comptime HEAD = 9
comptime PREFACE: StaticString = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

comptime DATA = 0
comptime HEADERS = 1
comptime PRIORITY = 2
comptime RST_STREAM = 3
comptime SETTINGS = 4
comptime PUSH_PROMISE = 5
comptime PING = 6
comptime GOAWAY = 7
comptime WINDOW_UPDATE = 8
comptime CONTINUATION = 9

comptime END_STREAM = 0x1
comptime ACK = 0x1
comptime END_HEADERS = 0x4
comptime PADDED = 0x8
comptime HAS_PRIORITY = 0x20

comptime NO_ERROR = 0x0
comptime PROTOCOL_ERROR = 0x1
comptime INTERNAL_ERROR = 0x2
comptime FLOW_CONTROL_ERROR = 0x3
comptime STREAM_CLOSED = 0x5
comptime FRAME_SIZE_ERROR = 0x6
comptime REFUSED_STREAM = 0x7
comptime CANCEL = 0x8
comptime COMPRESSION_ERROR = 0x9
comptime ENHANCE_YOUR_CALM = 0xB


@fieldwise_init
struct Head(TrivialRegisterPassable):
    var length: Int
    var kind: Int
    var flags: Int
    var stream: Int

    @always_inline
    def has(self, flag: Int) -> Bool:
        return self.flags & flag != 0


@always_inline
def u32(data: Span[UInt8, _], at: Int) -> Int:
    return (
        Int(data[at]) << 24
        | Int(data[at + 1]) << 16
        | Int(data[at + 2]) << 8
        | Int(data[at + 3])
    )


@always_inline
def read_head(data: Span[UInt8, _], at: Int = 0) -> Head:
    """The head at `at`; the caller has checked that nine octets are there. The
    reserved bit is ignored (4.1).
    """
    var first = u32(data, at)
    return Head(
        first >> 8, first & 0xFF, Int(data[at + 4]), u32(data, at + 5) & 0x7FFF_FFFF
    )


@always_inline
def write_head(mut to: List[UInt8], length: Int, kind: Int, flags: Int, stream: Int):
    var at = len(to)
    to.resize(unsafe_uninit_length=at + HEAD)
    var p = to.unsafe_ptr().unsafe_offset(at)
    p.unsafe_offset(0).unsafe_write(UInt8(length >> 16 & 0xFF))
    p.unsafe_offset(1).unsafe_write(UInt8(length >> 8 & 0xFF))
    p.unsafe_offset(2).unsafe_write(UInt8(length & 0xFF))
    p.unsafe_offset(3).unsafe_write(UInt8(kind))
    p.unsafe_offset(4).unsafe_write(UInt8(flags))
    p.unsafe_offset(5).unsafe_write(UInt8(stream >> 24 & 0x7F))
    p.unsafe_offset(6).unsafe_write(UInt8(stream >> 16 & 0xFF))
    p.unsafe_offset(7).unsafe_write(UInt8(stream >> 8 & 0xFF))
    p.unsafe_offset(8).unsafe_write(UInt8(stream & 0xFF))


def write_u32(mut to: List[UInt8], value: Int):
    for shift in range(24, -8, -8):
        to.append(UInt8(value >> shift & 0xFF))


def check(h: Head, max_frame: Int) -> Int:
    """What is wrong with this head whatever the connection's state, as an error
    code; 0 for nothing.

    All of these end the connection but two, which 6.3 and 5.4.2 let end the
    stream: a PRIORITY of the wrong size, and an oversized frame that changes no
    state shared by the connection. The caller may treat both as the
    connection's.
    """
    if h.length > max_frame:
        return FRAME_SIZE_ERROR
    if (
        h.kind == DATA
        or h.kind == HEADERS
        or h.kind == CONTINUATION
        or h.kind == PUSH_PROMISE
    ):
        if h.stream == 0:
            return PROTOCOL_ERROR
        if h.kind != CONTINUATION:
            var least = 1 if h.has(PADDED) else 0
            if h.kind == HEADERS and h.has(HAS_PRIORITY):
                least += 5
            if h.kind == PUSH_PROMISE:
                least += 4
            if h.length < least:
                return FRAME_SIZE_ERROR
    elif h.kind == PRIORITY:
        if h.stream == 0:
            return PROTOCOL_ERROR
        if h.length != 5:
            return FRAME_SIZE_ERROR
    elif h.kind == RST_STREAM:
        if h.stream == 0:
            return PROTOCOL_ERROR
        if h.length != 4:
            return FRAME_SIZE_ERROR
    elif h.kind == SETTINGS:
        if h.stream != 0:
            return PROTOCOL_ERROR
        if h.length % 6 != 0 or (h.has(ACK) and h.length != 0):
            return FRAME_SIZE_ERROR
    elif h.kind == PING:
        if h.stream != 0:
            return PROTOCOL_ERROR
        if h.length != 8:
            return FRAME_SIZE_ERROR
    elif h.kind == GOAWAY:
        if h.stream != 0:
            return PROTOCOL_ERROR
        if h.length < 8:
            return FRAME_SIZE_ERROR
    elif h.kind == WINDOW_UPDATE:
        if h.length != 4:
            return FRAME_SIZE_ERROR
    return NO_ERROR


@fieldwise_init
struct Body(TrivialRegisterPassable):
    """Where a DATA or HEADERS frame's own octets are, its padding and priority
    taken off.
    """

    var start: Int
    var end: Int
    """-1 when the padding is as long as the payload or longer: a PROTOCOL_ERROR
    (6.1, 6.2)."""


@always_inline
def body(h: Head, payload: Span[UInt8, _]) -> Body:
    """`payload` is the frame's, whole, and `check` has passed its head."""
    var start = 0
    var end = h.length
    if h.has(PADDED):
        start = 1
        end -= Int(payload[0])
    if h.kind == HEADERS and h.has(HAS_PRIORITY):
        start += 5
    if end < start:
        return Body(start, -1)
    return Body(start, end)
