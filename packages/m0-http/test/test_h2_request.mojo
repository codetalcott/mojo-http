"""A header block's fields to a request's head (RFC 9113 8.2 and 8.3;
`m0_server/h2/request.mojo`): what is a request, and what is malformed."""

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from m0_server.h2.hpack import Decoder, Encoder, Fields, LITERAL
from m0_server.h2.request import MALFORMED, request_of, trailers_are_valid
from m0_server.header import HeaderKey, ParsedRequestHeaders

comptime PLAIN: StaticString = ":method=GET|:scheme=http|:path=/|:authority=t.example"


def _fields(list: String, limit: Int = 65536) raises -> Fields:
    """`name=value|name=value`, encoded and decoded as a client's are."""
    var e = Encoder()
    var block = List[UInt8]()
    for part in list.split("|"):
        guard case .some(at) = part.find("=") else:
            raise Error("no '=' in a field")
        var b = part.as_bytes()
        e.field(block, b[:at], b[at + 1 :], LITERAL)
    var d = Decoder()
    var f = Fields()
    assert_true(d.decode(block, f, limit))
    return f^


def _status(list: String, max_uri: Int = 1024) raises -> Int:
    var parsed: Optional[ParsedRequestHeaders] = None
    return request_of(_fields(list), parsed, max_uri)


def _malformed(list: String) raises:
    assert_equal(_status(list), MALFORMED, list)


def test_a_request_is_what_the_http_1_parser_would_have_left() raises:
    """The pseudo-headers become the method, the target and `Host`, and the
    pieces of a cookie one field (8.2.3)."""
    var parsed: Optional[ParsedRequestHeaders] = None
    var list = String(":method=POST|:scheme=https|:path=/a?b=%20|:authority=t.example|cookie=a=1|x-n=v|cookie=b=2")
    assert_equal(request_of(_fields(list), parsed, 1024), 0)
    ref head = parsed.value()
    assert_equal(head.method, "POST")
    assert_equal(head.path, "/a?b=%20")
    assert_equal(head.protocol, "HTTP/2")
    assert_equal(head.headers.get(HeaderKey.HOST).or_else(""), "t.example")
    assert_equal(head.headers.get(HeaderKey.COOKIE).or_else(""), "a=1; b=2")
    assert_equal(head.headers.get("x-n").or_else(""), "v")
    assert_false(":path" in head.headers)


def test_host_may_stand_for_the_authority_and_may_not_differ() raises:
    assert_equal(_status(":method=GET|:scheme=http|:path=/|host=t.example"), 0)
    assert_equal(_status(String(PLAIN) + "|host=t.example"), 0)
    _malformed(String(PLAIN) + "|host=other.example")
    _malformed(":method=GET|:scheme=http|:path=/")
    _malformed(":method=GET|:scheme=http|:path=/|:authority=user@t.example")


def test_what_is_no_request() raises:
    """Each pseudo-header once, before every field, and nothing HTTP/1.1
    says about a connection (8.2.2, 8.3)."""
    _malformed(":method=GET|:path=/|:authority=t")
    _malformed(":method=GET|:scheme=http|:authority=t")
    _malformed(":scheme=http|:path=/|:authority=t")
    _malformed(":method=GET|:method=GET|:scheme=http|:path=/|:authority=t")
    _malformed(":method=GET|:scheme=http|x=1|:path=/|:authority=t")
    _malformed(String(PLAIN) + "|:status=200")
    _malformed(":method=GET|:scheme=http|:path=nowhere|:authority=t")
    _malformed(":method=GET|:scheme=http|:path=/a b|:authority=t")
    _malformed(":method=G T|:scheme=http|:path=/|:authority=t")
    _malformed(String(PLAIN) + "|connection=close")
    _malformed(String(PLAIN) + "|transfer-encoding=chunked")
    _malformed(String(PLAIN) + "|upgrade=websocket")
    _malformed(String(PLAIN) + "|keep-alive=5")
    _malformed(String(PLAIN) + "|proxy-connection=close")
    _malformed(String(PLAIN) + "|te=gzip")
    assert_equal(_status(String(PLAIN) + "|te=trailers"), 0)
    _malformed(String(PLAIN) + "|content-length=1|content-length=1")
    _malformed(String(PLAIN) + "|content-length=1x")
    _malformed(String(PLAIN) + "|content-length=")


def test_a_field_that_could_split_an_http_1_head_is_malformed() raises:
    """8.2.1: what a proxy or an application writing HTTP/1.1 would turn into
    another field, or another request."""
    _malformed(String(PLAIN) + "|x=a\r\nb: c")
    _malformed(String(PLAIN) + "|x=a\nb")
    _malformed(String(PLAIN) + "|x=a\x00b")
    _malformed(String(PLAIN) + "|x= a")
    _malformed(String(PLAIN) + "|x=a ")
    _malformed(String(PLAIN) + "|X-Upper=a")
    _malformed(String(PLAIN) + "|x y=a")
    _malformed(String(PLAIN) + "|x:y=a")
    _malformed(":method=GET|:scheme=http|:path=/\r\nx: y|:authority=t")
    _malformed(":method=GET|:scheme=http|:path=/|:authority=t\r\nx: y")


def test_what_is_answered_with_a_status() raises:
    """A list over the limit, a target over its own, and CONNECT."""
    var parsed: Optional[ParsedRequestHeaders] = None
    var long = String(PLAIN) + "|x=" + "a" * 500
    assert_equal(request_of(_fields(long, 300), parsed, 1024), 431)
    assert_equal(_status(":method=GET|:scheme=http|:path=/" + "a" * 100 + "|:authority=t", 100), 414)
    assert_equal(_status(":method=CONNECT|:authority=t:443"), 501)
    assert_equal(_status(":method=OPTIONS|:scheme=http|:path=*|:authority=t"), 0)


def test_trailers_carry_no_pseudo_header() raises:
    assert_true(trailers_are_valid(_fields("x-sum=1|x-n=2")))
    assert_false(trailers_are_valid(_fields("x-sum=1|:path=/")))
    assert_false(trailers_are_valid(_fields("X-Sum=1")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
