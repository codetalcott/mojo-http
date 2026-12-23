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

from std.ffi import OwnedDLHandle, c_int, external_call
from std.os import getenv
from std.sys import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from m0_server.c.fd import Fd
from m0_server.c.openssl import (
    ERR_LIB_SSL, OPENSSL_MIN_VERSION, SSL_R_CA_MD_TOO_WEAK, _checked, c_string,
    check_floor, default_search_path, open_openssl, openssl_library, openssl_path,
    security_level_needs, security_level_needs_digest,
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
        # What to install, so the search path finds one.
        comptime if CompilationTarget.is_macos():
            assert_true("brew install openssl@3" in msg, msg)
        else:
            assert_true("the system's OpenSSL 3" in msg, msg)
        # One line: both refusal lists print it behind their own prefix.
        assert_false("\n" in msg, msg)
        return
    raise Error("absent paths opened a library")


def test_the_search_path_takes_openssl_3_before_4() raises:
    """On macOS Homebrew's OpenSSL 4 is searched, at the path
    `smoke-tls-openssl4` serves from, and only after every OpenSSL 3, which
    every other gate runs on. On Linux the search path names libssl 3
    alone: no OpenSSL 4 there has been measured.

    covers: H13
    """
    var path = default_search_path()
    var last_3 = -1
    var first_4 = -1
    for i in range(len(path)):
        if "libssl.3." in path[i] or path[i].endswith("libssl.so.3"):
            last_3 = i
        if first_4 < 0 and ("libssl.4." in path[i] or path[i].endswith(".so.4")):
            first_4 = i
    assert_true(last_3 >= 0, "the search path names no OpenSSL 3")
    comptime if CompilationTarget.is_macos():
        var homebrew_4 = String("/opt/homebrew/opt/openssl@4/lib/libssl.4.dylib")
        assert_true(homebrew_4 in path, "Homebrew's openssl@4 is not searched")
        assert_true(first_4 > last_3, "an OpenSSL 4 is searched ahead of an OpenSSL 3")
    else:
        assert_equal(first_4, -1, "the Linux search path names an OpenSSL 4")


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


def test_an_openssl_below_the_floor_is_refused_by_name() raises:
    """The floor's comparison, handed 1.1.1w's number (no runner carries a
    1.1 libssl to open): refused naming the version and the path; 3.0.0
    itself is taken.

    covers: H3
    """
    try:
        check_floor(0x1010117F, "OpenSSL 1.1.1w  11 Sep 2023", "/old/libssl.so.1.1")
    except e:
        var msg = String(e)
        assert_true("OpenSSL 1.1.1w" in msg, msg)
        assert_true("/old/libssl.so.1.1" in msg, msg)
        assert_true("older than the 3.0" in msg, msg)
        check_floor(OPENSSL_MIN_VERSION, "OpenSSL 3.0.0", "/new/libssl.so.3")
        return
    raise Error("OpenSSL 1.1.1 passed the floor")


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


def test_an_encrypted_key_is_refused_without_asking_for_its_passphrase() raises:
    """A key sealed with a passphrase is refused, naming it, and OpenSSL is
    never let ask for the passphrase: its own answer reads one from the
    terminal and waits there, so a server started by hand hung before the
    bind. Under CI there is no terminal and the refusal's words are what
    this holds; `smoke-doctor` runs the server on one. Run from a terminal
    with the callback gone, this test waits at `Enter PEM pass phrase:`.

    covers: H4
    """
    var dir = _certs("encrypted")
    var tls = load_tls(dir + "/cert.pem", dir + "/key.pem", True)
    assert_false(tls.ok())
    assert_false(tls.context.on())
    assert_true(
        "the key " + dir + "/key.pem is encrypted with a passphrase" in tls.error, tls.error
    )
    # One line: both refusal lists print it behind their own prefix.
    assert_false("\n" in tls.error, tls.error)
    _drop(dir)


def test_a_key_too_small_for_the_security_level_is_refused_naming_it() raises:
    """A certificate on a key smaller than OpenSSL's security level allows
    is refused naming the level and the key sizes it needs, not with
    OpenSSL's `ee key too small` alone. The level is the configuration's,
    and a 512-bit RSA key is too small for every level above 0.

    covers: H4
    """
    var dir = _certs("small")
    var tls = load_tls(dir + "/cert.pem", dir + "/key.pem", True)
    assert_false(tls.ok())
    assert_false(tls.context.on())
    assert_true(
        "the certificate " + dir + "/cert.pem has a key too small for this OpenSSL's"
        " security level " in tls.error,
        tls.error,
    )
    assert_true(", which needs at least " in tls.error, tls.error)
    assert_true("reissue it with a larger key" in tls.error, tls.error)
    assert_false("\n" in tls.error, tls.error)
    _drop(dir)


def test_each_security_level_names_the_key_it_needs() raises:
    """The sizes the key-size refusal quotes are OpenSSL's for each level
    (`SSL_CTX_set_security_level(3)`), and a level past them is named alone.

    covers: H4
    """
    assert_equal(
        security_level_needs(2),
        "2, which needs at least 2048 bits for an RSA key or 224 for an EC key",
    )
    assert_true("1024 bits" in security_level_needs(1) and " 160 " in security_level_needs(1))
    assert_true("3072 bits" in security_level_needs(3) and " 256 " in security_level_needs(3))
    assert_true("7680 bits" in security_level_needs(4) and " 384 " in security_level_needs(4))
    assert_true("15360 bits" in security_level_needs(5) and " 512 " in security_level_needs(5))
    assert_equal(security_level_needs(6), "6")


def test_a_ca_key_too_small_in_the_chain_is_refused_naming_it() raises:
    """A chain whose CA certificate is on a key too small for the security
    level says it is the CA's and not the server's own, with the sizes.

    covers: H4
    """
    var dir = _certs("small-ca")
    var tls = load_tls(dir + "/cert.pem", dir + "/key.pem", True)
    assert_false(tls.ok())
    assert_false(tls.context.on())
    assert_true(
        "a CA certificate in the chain " + dir + "/cert.pem has a key too small for"
        " this OpenSSL's security level " in tls.error,
        tls.error,
    )
    assert_true(", which needs at least " in tls.error, tls.error)
    assert_true("issued by a CA with a larger key" in tls.error, tls.error)
    assert_false("\n" in tls.error, tls.error)
    _drop(dir)


def _refused_digest(kind: String, whose: String) raises:
    """`kind`'s chain, signed with SHA-1, is refused as `whose` digest.
    Every 3.0 to 3.4 asks (Ubuntu 24.04's 3.0.13 among them); some release
    of each later series stopped, so there the chain may load instead."""
    var dir = _certs(kind)
    var tls = load_tls(dir + "/cert.pem", dir + "/key.pem", True)
    if openssl_library().version_number() < 0x30500000:
        assert_false(tls.ok(), "a SHA-1 signature loaded on " + openssl_path())
    if not tls.ok():
        assert_true(
            whose + dir + "/cert.pem is signed with a digest too weak for this"
            " OpenSSL's security level " in tls.error,
            tls.error,
        )
        assert_true(", which needs at least SHA-" in tls.error, tls.error)
        assert_false("\n" in tls.error, tls.error)
    _drop(dir)


def test_a_digest_too_weak_is_refused_naming_whose() raises:
    """A SHA-1 signature on the server's certificate, or on a CA's in its
    chain, is refused in words that say which, where OpenSSL asks.

    covers: H4
    """
    _refused_digest("sha1", "the certificate ")
    _refused_digest("sha1-ca", "a CA certificate in the chain ")


def test_the_digest_refusal_is_named_on_every_openssl() raises:
    """OpenSSL's `ca md too weak`, put in the queue by hand because a
    library that stopped asking never raises it, is named as the server's
    certificate's before one is loaded and as a CA's after, and the queue
    is left empty.

    covers: H4
    """
    var fns = openssl_library()
    var lib = OwnedDLHandle(openssl_path())
    var err_new = _checked[def () thin abi("C") -> None](lib, "ERR_new", openssl_path())
    # Variadic past the format, which is NULL here, so nothing follows it.
    var err_set = _checked[def (c_int, c_int, Int) thin abi("C") -> None](
        lib, "ERR_set_error", openssl_path()
    )
    var bare = fns._ctx_new(fns._tls_server_method())
    fns.clear_errors()
    err_new()
    err_set(c_int(ERR_LIB_SSL), c_int(SSL_R_CA_MD_TOO_WEAK), 0)
    var own = fns.chain_refusal(bare, "a.pem")
    assert_true("the certificate a.pem is signed with a digest too weak for" in own, own)
    assert_true("OPENSSL_CONF" in own, own)
    assert_false(fns.errors_pending())
    fns.free_context(bare)

    var dir = _certs("valid")
    var loaded = fns.server_context(dir + "/cert.pem", dir + "/key.pem", True)
    err_new()
    err_set(c_int(ERR_LIB_SSL), c_int(SSL_R_CA_MD_TOO_WEAK), 0)
    var ca = fns.chain_refusal(loaded, "a.pem")
    assert_true("a CA certificate in the chain a.pem is signed with a digest" in ca, ca)
    assert_false(fns.errors_pending())
    fns.free_context(loaded)
    _ = lib
    _drop(dir)


def test_each_security_level_names_the_digest_it_needs() raises:
    """The weakest digest each level takes in a certificate's signature.

    covers: H4
    """
    assert_equal(security_level_needs_digest(1), "1, which needs at least SHA-224")
    assert_equal(security_level_needs_digest(2), "2, which needs at least SHA-224")
    assert_equal(security_level_needs_digest(3), "3, which needs at least SHA-256")
    assert_equal(security_level_needs_digest(4), "4, which needs at least SHA-384")
    assert_equal(security_level_needs_digest(5), "5, which needs at least SHA-512")
    assert_equal(security_level_needs_digest(6), "6")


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
    _ = send(Fd(c_int(pair[1])), msg.as_bytes(), 0)
    var buf = List[UInt8](length=16, fill=0)
    var n = conn_recv(tls, 0, pair[0], Span(buf))
    assert_equal(Int(n), 5)
    close(Fd(c_int(pair[0])))
    close(Fd(c_int(pair[1])))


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
    _ = send(Fd(c_int(pair[1])), req.as_bytes(), 0)
    var buf = List[UInt8](length=256, fill=0)
    var refused = False
    try:
        _ = conn_recv(tls, 1, pair[0], Span(buf))
    except e:
        refused = not e.would_block()
    assert_true(refused, "a plain request was not refused")
    assert_equal(tls.plain_requests, 1)
    var back = List[UInt8](length=512, fill=0)
    var n = Int(recv(Fd(c_int(pair[1])), Span(back), 0))
    var wire = String(unsafe_from_utf8=Span(back)[:n])
    assert_equal(wire, String(PLAIN_HTTP_ON_TLS_PORT))
    tls.detach(1)
    assert_equal(tls.ssl[1], 0)
    close(Fd(c_int(pair[0])))
    close(Fd(c_int(pair[1])))
    _drop(dir)


comptime _ClientMethodFn = def () thin abi("C") -> Int
comptime _PtrToPtrFn = def (Int) thin abi("C") -> Int
comptime _PtrFn = def (Int) thin abi("C") -> None
comptime _PtrToIntFn = def (Int) thin abi("C") -> c_int
comptime _SetFdFn = def (Int, c_int) thin abi("C") -> c_int
comptime _IoFn = def (Int, Int, c_int) thin abi("C") -> c_int


def _rtld_now_local() -> Int:
    comptime if CompilationTarget.is_macos():
        return 2 | 4
    else:
        return 2


struct _TlsClient:
    """A client `SSL` on the far end of a socket pair, stepped by hand: its
    own handle on the library the server opened, so a test can finish a
    handshake without a second process. It verifies nothing."""

    var handle: OwnedDLHandle
    var ctx: Int
    var ssl: Int
    var _handshake: _PtrToIntFn
    var _shutdown: _PtrToIntFn
    var _write: _IoFn
    var _free: _PtrFn
    var _ctx_free: _PtrFn

    def __init__(out self, fd: Int) raises:
        self.handle = OwnedDLHandle(openssl_path(), _rtld_now_local())
        var h = self.handle.borrow()
        var method = h.get_function[_ClientMethodFn]("TLS_client_method")()
        self.ctx = h.get_function[_PtrToPtrFn]("SSL_CTX_new")(method)
        self.ssl = h.get_function[_PtrToPtrFn]("SSL_new")(self.ctx)
        _ = h.get_function[_SetFdFn]("SSL_set_fd")(self.ssl, c_int(fd))
        h.get_function[_PtrFn]("SSL_set_connect_state")(self.ssl)
        self._handshake = h.get_function[_PtrToIntFn]("SSL_do_handshake")
        self._shutdown = h.get_function[_PtrToIntFn]("SSL_shutdown")
        self._write = h.get_function[_IoFn]("SSL_write")
        self._free = h.get_function[_PtrFn]("SSL_free")
        self._ctx_free = h.get_function[_PtrFn]("SSL_CTX_free")

    def step(self) -> Bool:
        """One step of the handshake: True once it is done."""
        return self._handshake(self.ssl) == 1

    def send(self, s: String) -> Int:
        var r = Int(self._write(self.ssl, Int(s.unsafe_ptr()), c_int(s.byte_length())))
        _ = s
        return r

    def close_notify(self):
        _ = self._shutdown(self.ssl)

    def close(self):
        self._free(self.ssl)
        self._ctx_free(self.ctx)


def test_an_error_another_caller_left_does_not_hide_the_peers_end() raises:
    """The client's close_notify reads as its end even with an error on the
    thread's queue that this layer did not put there (a Python `_ssl`
    linked to the same libssl leaves them). `SSL_get_error` reads the queue
    before the call's result, so the stray error turned `ZERO_RETURN` into
    `SSL_ERROR_SSL` (OpenSSL 3.0.18 and 3.6.4 alike, measured): the end
    was lost, and the connection waited or was reset where it owed its own
    close_notify. A would-block hides the same mistake, since the failure
    is raised with the socket's EAGAIN, so the end is what this asserts.
    Planted after the handshake, which clears the queue while it runs."""
    var dir = _certs("valid")
    var load = load_tls(dir + "/cert.pem", dir + "/key.pem", True)
    var tls = LoopTls(2, load.context)
    var pair = _stream_pair()
    assert_true(tls.attach(0, pair[0]))
    var client = _TlsClient(pair[1])
    var buf = List[UInt8](length=64, fill=0)
    var done = False
    for _ in range(50):
        done = client.step()
        try:
            _ = conn_recv(tls, 0, pair[0], Span(buf))
        except e:
            assert_true(e.would_block(), "the server's side of the handshake failed")
        if done:
            break
    assert_true(done, "the handshake did not finish")
    assert_equal(client.send("ping"), 4)
    assert_equal(Int(conn_recv(tls, 0, pair[0], Span(buf))), 4)
    assert_true(tls.handshook[0], "the server did not finish its handshake")
    client.close_notify()
    var lib = openssl_library()
    # Someone else's failure: an `SSL` never put in either state, read.
    var other = lib.new(tls.ctx)
    var one = List[UInt8](length=1, fill=0)
    assert_true(lib.read(other, Int(one.unsafe_ptr()), 1) <= 0)
    _ = one
    assert_true(lib.errors_pending(), "the stray read left no error to test with")
    var got = -1
    try:
        got = Int(conn_recv(tls, 0, pair[0], Span(buf)))
    except:
        pass
    lib.free(other)
    lib.clear_errors()
    assert_equal(got, 0, "the client's close_notify behind a stray error did not read as its end")
    assert_true(tls.peer_ended(0))
    tls.detach(0)
    client.close()
    close(Fd(c_int(pair[0])))
    close(Fd(c_int(pair[1])))
    _drop(dir)


def test_a_slot_owed_then_reused_is_not_read_for_its_successor() raises:
    """A slot owed a read, closed, and given to a new connection in the
    same pass is not handed to the dispatch: `attach` reset `more`, and
    the owed list drops it."""
    var dir = _certs("valid")
    var load = load_tls(dir + "/cert.pem", dir + "/key.pem", True)
    var tls = LoopTls(4, load.context)
    var first = _stream_pair()
    assert_true(tls.attach(3, first[0]))
    tls._owe(3)
    tls.detach(3)
    var second = _stream_pair()
    assert_true(tls.attach(3, second[0]))
    assert_true(tls.owes_reads(), "the list still names the slot")
    assert_equal(len(tls.take_owed()), 0)
    assert_false(tls.owes_reads())
    # And a slot still owed is handed over.
    tls._owe(3)
    var owed = tls.take_owed()
    assert_equal(len(owed), 1)
    assert_equal(owed[0], 3)
    tls.detach(3)
    close(Fd(c_int(first[0])))
    close(Fd(c_int(first[1])))
    close(Fd(c_int(second[0])))
    close(Fd(c_int(second[1])))
    _drop(dir)


def test_the_plain_answer_states_its_own_length() raises:
    """`Content-Length` is the body's: a hand-counted constant."""
    var s = String(PLAIN_HTTP_ON_TLS_PORT)
    var at = s.find("\r\n\r\n")[]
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
    _ = send(Fd(c_int(pair[1])), junk.as_bytes(), 0)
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
        n = Int(recv(Fd(c_int(pair[1])), Span(back), 0))
    except:
        n = 0
    # A TLS alert may be written; plain HTTP never is.
    var wire = String(unsafe_from_utf8=Span(back)[:n])
    assert_false("HTTP/1.1" in wire, wire)
    close(Fd(c_int(pair[0])))
    close(Fd(c_int(pair[1])))
    _drop(dir)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
