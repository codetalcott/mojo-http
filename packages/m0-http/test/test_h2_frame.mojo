"""HTTP/2's nine-octet frame heads and what each payload holds (RFC 9113 4
and 6; `m0_server/h2/frame.mojo`)."""

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from m0_server.h2.conn import h2_stream_fd, h2_stream_slot, is_h2_stream
from m0_server.h2.frame import (
    ACK, CONTINUATION, DATA, END_HEADERS, FRAME_SIZE_ERROR, GOAWAY,
    HAS_PRIORITY, HEAD, HEADERS, Head, NO_ERROR, PADDED, PING, PRIORITY,
    PROTOCOL_ERROR, PUSH_PROMISE, RST_STREAM, SETTINGS, WINDOW_UPDATE, body,
    check, read_head, write_head,
)

comptime LIMIT = 16384


def test_a_head_is_read_as_it_was_written() raises:
    """At any offset, every length up to 24 bits, and with the reserved bit
    of the stream ignored (4.1)."""
    var lengths: List[Int] = [0, 1, 255, 256, 16384, 0xFFFFFF]
    var streams: List[Int] = [0, 1, 0x1234567, 0x7FFFFFFF]
    var out: List[UInt8] = [9, 9]
    for length in lengths:
        for stream in streams:
            write_head(out, length, HEADERS, END_HEADERS | PADDED, stream)
    var at = 2
    for length in lengths:
        for stream in streams:
            out[at + 5] |= 0x80
            var h = read_head(out, at)
            assert_equal(h.length, length)
            assert_equal(h.kind, HEADERS)
            assert_equal(h.flags, END_HEADERS | PADDED)
            assert_equal(h.stream, stream)
            at += HEAD
    assert_equal(at, len(out))


def _refused(
    length: Int, kind: Int, flags: Int, stream: Int, code: Int, what: String
) raises:
    assert_equal(check(Head(length, kind, flags, stream), LIMIT), code, what)


def test_what_a_head_can_have_wrong_by_itself() raises:
    """The size and the stream of each kind of frame (6.1 to 6.10). A kind
    nobody knows is not refused (5.5)."""
    _refused(16385, DATA, 0, 1, FRAME_SIZE_ERROR, "a frame past the limit")
    _refused(1, DATA, 0, 0, PROTOCOL_ERROR, "DATA on stream 0")
    _refused(0, DATA, PADDED, 1, FRAME_SIZE_ERROR, "no room for the pad length")
    _refused(4, HEADERS, HAS_PRIORITY, 1, FRAME_SIZE_ERROR, "no room for the priority")
    _refused(1, HEADERS, 0, 0, PROTOCOL_ERROR, "HEADERS on stream 0")
    _refused(1, CONTINUATION, 0, 0, PROTOCOL_ERROR, "CONTINUATION on stream 0")
    _refused(3, PUSH_PROMISE, 0, 1, FRAME_SIZE_ERROR, "no room for the promise")
    _refused(4, PRIORITY, 0, 1, FRAME_SIZE_ERROR, "a short PRIORITY")
    _refused(5, PRIORITY, 0, 0, PROTOCOL_ERROR, "PRIORITY on stream 0")
    _refused(5, RST_STREAM, 0, 1, FRAME_SIZE_ERROR, "a long RST_STREAM")
    _refused(4, RST_STREAM, 0, 0, PROTOCOL_ERROR, "RST_STREAM on stream 0")
    _refused(6, SETTINGS, ACK, 0, FRAME_SIZE_ERROR, "an ACK that carries settings")
    _refused(5, SETTINGS, 0, 0, FRAME_SIZE_ERROR, "SETTINGS not of six")
    _refused(6, SETTINGS, 0, 1, PROTOCOL_ERROR, "SETTINGS on a stream")
    _refused(7, PING, 0, 0, FRAME_SIZE_ERROR, "a short PING")
    _refused(8, PING, 0, 1, PROTOCOL_ERROR, "PING on a stream")
    _refused(7, GOAWAY, 0, 0, FRAME_SIZE_ERROR, "a short GOAWAY")
    _refused(8, GOAWAY, 0, 1, PROTOCOL_ERROR, "GOAWAY on a stream")
    _refused(5, WINDOW_UPDATE, 0, 1, FRAME_SIZE_ERROR, "a long WINDOW_UPDATE")
    _refused(1, 0x42, 0xFF, 9, NO_ERROR, "a kind nobody knows")
    _refused(LIMIT, DATA, 0, 1, NO_ERROR, "a frame of the limit")
    _refused(0, SETTINGS, ACK, 0, NO_ERROR, "an ACK")


def test_a_payload_lies_inside_its_padding() raises:
    """Padding and priority come off, and padding as long as what it pads is
    refused (6.1)."""
    var payload: List[UInt8] = [2, 0, 0, 0, 0, 7, 97, 98, 0, 0]
    var whole = body(Head(10, DATA, 0, 1), payload)
    assert_equal(whole.start, 0)
    assert_equal(whole.end, 10)
    var padded = body(Head(10, DATA, PADDED, 1), payload)
    assert_equal(padded.start, 1)
    assert_equal(padded.end, 8)
    var both = body(Head(10, HEADERS, PADDED | HAS_PRIORITY, 1), payload)
    assert_equal(both.start, 6)
    assert_equal(both.end, 8)
    # The flag means nothing on DATA.
    assert_equal(body(Head(10, DATA, HAS_PRIORITY, 1), payload).start, 0)
    payload[0] = 9
    var nothing = body(Head(10, DATA, PADDED, 1), payload)
    assert_equal(nothing.start, nothing.end)
    payload[0] = 10
    assert_equal(body(Head(10, DATA, PADDED, 1), payload).end, -1)
    payload[0] = 5
    assert_equal(body(Head(10, HEADERS, PADDED | HAS_PRIORITY, 1), payload).end, -1)


def test_a_streams_stand_in_is_never_a_descriptor() raises:
    """What the loop keeps where a connection has its descriptor: negative,
    so no real one, and not the -1 of a slot nobody has."""
    for slot in [0, 1, 1023, 65535]:
        var fd = h2_stream_fd(slot)
        assert_true(fd < -1)
        assert_true(is_h2_stream(fd))
        assert_equal(h2_stream_slot(fd), slot)
    for fd in [-1, 0, 5, 1 << 20]:
        assert_false(is_h2_stream(fd))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
