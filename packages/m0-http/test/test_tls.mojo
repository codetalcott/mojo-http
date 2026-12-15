"""Tests for the TLS context and the loop's TLS layer (`m0_server/c/openssl.mojo`,
`m0_server/tls_context.mojo`, `m0_server/loop/tls.mojo`;
docs/notes/tls-in-the-loop.md).

libssl is opened at run time, so these run under `mojo run` with nothing
linked. An absent library FAILS them, naming every path tried: every Linux
runner has libssl 3 and a Mac has Homebrew's `openssl@3`, so a skip would
be green having tested nothing. Certificates are made per test by
`scripts/tls_cert.py` with the `openssl` command, run from the repository's
root as the suite is.
"""

from std.ffi import c_int, external_call
from std.os import getenv
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from m0_server.c.openssl import (
    OPENSSL_MIN_VERSION, c_string, open_openssl, openssl_library, openssl_path,
)
from m0_server.c.process import getpid
from m0_server.c.socket import close, recv, send
from m0_server.c.socket_error import SysError
from m0_server.loop.tls import LoopTls, PLAIN_HTTP_ON_TLS_PORT, conn_recv
from m0_server.tls_context import TlsContext, load_tls
from test.support import _stream_pair


def _shell(cmd: String) -> Int:
    """`system(3)`'s exit status for `cmd`. Not `std.subprocess`: it
    declares libc's `free` with a pointer, and `src/threads.mojo` declares
    it with an `Int`, so the two cannot be in one program, and `test-http`
    builds every test file as one."""
    var buf = c_string(cmd)
    var status = Int(external_call["system", c_int, Int](Int(buf.unsafe_ptr())))
    _ = buf
    return (status >> 8) & 0xFF


def _certs(kind: String) raises -> String:
    """A fresh directory holding `cert.pem` and `key.pem` of `kind`."""
    var dir = getenv("TMPDIR", "/tmp").rstrip("/") + "/m0-test-tls-" + String(getpid()) + "-" + kind
    var code = _shell(
        "rm -rf '" + dir + "' && mkdir -p '" + dir + "' && python3 scripts/tls_cert.py "
        + kind + " '" + dir + "' > /dev/null"
    )
    assert_equal(code, 0, "tls_cert.py " + kind + " failed")
    return dir


def _drop(dir: String) raises:
    _ = _shell("rm -rf '" + dir + "'")


def test_library_opens_at_or_above_the_floor() raises:
    """The search path, or `M0_LIBSSL`, finds a libssl at or above 3.0,
    opened at run time, and every entry point the server calls, libcrypto's
    included, resolves through that one handle.

    covers: H3
    """
    var fns = openssl_library()
    assert_true(fns.version_number() >= OPENSSL_MIN_VERSION, fns.version_text())
    assert_true(openssl_path().byte_length() > 0, "the path opened is reported")


def test_absent_paths_are_each_named() raises:
    """A library that cannot be found is one error naming every path tried
    and the variable that names one outright."""
    var tried = List[String]()
    tried.append("/nonexistent/m0-tls/a/libssl.so.3")
    tried.append("/nonexistent/m0-tls/b/libssl.so.3")
    try:
        _ = open_openssl(tried)
    except e:
        var msg = String(e)
        assert_true("/nonexistent/m0-tls/a/libssl.so.3" in msg, msg)
        assert_true("/nonexistent/m0-tls/b/libssl.so.3" in msg, msg)
        assert_true("M0_LIBSSL" in msg, msg)
        return
    raise Error("absent paths opened a library")


def test_a_library_that_is_not_libssl_is_named() raises:
    """A library that opens and lacks an entry point is refused naming the
    symbol, never passed over for the next candidate."""
    var tried = List[String]()
    tried.append(openssl_path().replace("libssl", "libcrypto"))
    try:
        _ = open_openssl(tried)
    except e:
        var msg = String(e)
        assert_true("SSL_" in msg or "TLS_" in msg, msg)
        return
    raise Error("libcrypto was taken for libssl")


def test_a_valid_certificate_builds_a_context() raises:
    """The context loads, and what loaded is reported: the subject, the
    expiry, whether tickets are on, and the library.

    covers: H4
    """
    var dir = _certs("valid")
    var tls = load_tls(dir + "/cert.pem", dir + "/key.pem", True)
    assert_true(tls.ok(), tls.error)
    assert_true(tls.context.on())
    assert_true(tls.context.resume)
    assert_true("CN=localhost" in tls.subject, tls.subject)
    assert_true(tls.not_after.startswith("20"), tls.not_after)
    assert_true(tls.not_after.endswith("Z"), tls.not_after)
    assert_true("tickets on" in tls.found, tls.found)
    assert_true(openssl_path() in tls.found, tls.found)
    var off = load_tls(dir + "/cert.pem", dir + "/key.pem", False)
    assert_true(off.ok(), off.error)
    assert_false(off.context.resume)
    assert_true("tickets off" in off.found, off.found)
    _drop(dir)


def test_an_expired_certificate_is_refused_with_its_date() raises:
    """Every client would refuse it, so the server does, first.

    covers: H4
    """
    var dir = _certs("expired")
    var tls = load_tls(dir + "/cert.pem", dir + "/key.pem", True)
    assert_false(tls.ok())
    assert_false(tls.context.on())
    assert_true("expired at 2020-01-02T00:00:00Z" in tls.error, tls.error)
    _drop(dir)


def test_a_certificate_not_yet_valid_is_refused_with_its_date() raises:
    var dir = _certs("future")
    var tls = load_tls(dir + "/cert.pem", dir + "/key.pem", True)
    assert_false(tls.ok())
    assert_true("not valid until 2099-01-01T00:00:00Z" in tls.error, tls.error)
    _drop(dir)


def test_a_key_that_is_not_the_certificates_is_refused() raises:
    var dir = _certs("mismatch")
    var tls = load_tls(dir + "/cert.pem", dir + "/key.pem", True)
    assert_false(tls.ok())
    assert_true("does not match the certificate" in tls.error, tls.error)
    _drop(dir)


def test_a_missing_file_is_refused_naming_it() raises:
    var dir = _certs("valid")
    var tls = load_tls(dir + "/absent.pem", dir + "/key.pem", True)
    assert_false(tls.ok())
    assert_true("cannot load the certificate " + dir + "/absent.pem" in tls.error, tls.error)
    var key = load_tls(dir + "/cert.pem", dir + "/absent-key.pem", True)
    assert_false(key.ok())
    assert_true("cannot load the key " + dir + "/absent-key.pem" in key.error, key.error)
    _drop(dir)


def test_a_loop_without_a_context_reads_the_socket() raises:
    """TLS off: no `SSL` for any slot, and `conn_recv` is `recv`."""
    var tls = LoopTls(2, TlsContext())
    assert_false(tls.on())
    var pair = _stream_pair()
    assert_true(tls.attach(0, pair[0]))
    assert_equal(tls.ssl[0], 0)
    var msg = String("plain")
    _ = send(RawFileDescriptor(c_int(pair[1])), msg.as_bytes(), 0)
    var buf = List[UInt8](length=16, fill=0)
    var n = conn_recv(tls, 0, pair[0], Span(buf))
    assert_equal(Int(n), 5)
    close(RawFileDescriptor(c_int(pair[0])))
    close(RawFileDescriptor(c_int(pair[1])))


def test_a_plain_request_on_a_tls_port_is_answered_in_plain_http() raises:
    """A request in plain HTTP to the TLS port reads, before the close, a
    `400` that says to use https, where OpenSSL alone closes with nothing
    a person can read; the loop counts it.

    covers: H6
    """
    var dir = _certs("valid")
    var load = load_tls(dir + "/cert.pem", dir + "/key.pem", True)
    assert_true(load.ok(), load.error)
    var tls = LoopTls(2, load.context)
    var pair = _stream_pair()
    assert_true(tls.attach(1, pair[0]))
    var req = String("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
    _ = send(RawFileDescriptor(c_int(pair[1])), req.as_bytes(), 0)
    var buf = List[UInt8](length=256, fill=0)
    var refused = False
    try:
        _ = conn_recv(tls, 1, pair[0], Span(buf))
    except e:
        refused = not e.would_block()
    assert_true(refused, "a plain request was not refused")
    assert_equal(tls.plain_requests, 1)
    var back = List[UInt8](length=512, fill=0)
    var n = Int(recv(RawFileDescriptor(c_int(pair[1])), Span(back), 0))
    var wire = String(unsafe_from_utf8=Span(back)[:n])
    assert_equal(wire, String(PLAIN_HTTP_ON_TLS_PORT))
    tls.detach(1)
    assert_equal(tls.ssl[1], 0)
    close(RawFileDescriptor(c_int(pair[0])))
    close(RawFileDescriptor(c_int(pair[1])))
    _drop(dir)


def test_the_plain_answer_states_its_own_length() raises:
    """`Content-Length` is the body's: a hand-counted constant."""
    var s = String(PLAIN_HTTP_ON_TLS_PORT)
    var at = s.find("\r\n\r\n")
    var body = s.as_bytes()[at + 4:]
    assert_true("Content-Length: " + String(len(body)) + "\r\n" in s, s)


def test_garbage_that_is_not_http_is_refused_without_an_answer() raises:
    """Bytes that are neither TLS nor HTTP close the connection with
    nothing written: the plain answer is for a request OpenSSL names as
    HTTP, not for every failed handshake."""
    var dir = _certs("valid")
    var load = load_tls(dir + "/cert.pem", dir + "/key.pem", True)
    var tls = LoopTls(2, load.context)
    var pair = _stream_pair()
    assert_true(tls.attach(0, pair[0]))
    var junk = String("\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a")
    _ = send(RawFileDescriptor(c_int(pair[1])), junk.as_bytes(), 0)
    var buf = List[UInt8](length=256, fill=0)
    var refused = False
    try:
        _ = conn_recv(tls, 0, pair[0], Span(buf))
    except e:
        refused = not e.would_block()
    assert_true(refused, "garbage was not refused")
    assert_equal(tls.plain_requests, 0)
    tls.detach(0)
    var back = List[UInt8](length=512, fill=0)
    var n: Int
    try:
        n = Int(recv(RawFileDescriptor(c_int(pair[1])), Span(back), 0))
    except:
        n = 0
    # A TLS alert may be written; plain HTTP never is.
    var wire = String(unsafe_from_utf8=Span(back)[:n])
    assert_false("HTTP/1.1" in wire, wire)
    close(RawFileDescriptor(c_int(pair[0])))
    close(RawFileDescriptor(c_int(pair[1])))
    _drop(dir)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
