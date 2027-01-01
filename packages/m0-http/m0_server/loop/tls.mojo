"""TLS on the loop's connections (SPEC H1; docs/notes/tls-in-the-loop.md).

Every socket read and write of the loop goes through `conn_recv` and
`conn_send`, which are the plain calls when TLS is off and OpenSSL's
otherwise, raising the same `SysError` either way: an `SSL_ERROR_WANT_*` is
`would_block()`, so each call site keeps the meaning it has for a socket.
The `SSL` reads and writes the socket itself, read-ahead on (the note's
"The shape"). Every `SSL_*` call is made here, on the loop's own thread; a pool
thread never touches a connection's `SSL`.

The context is not built here: the entry point built it before the bind
and the fork (`m0_server.tls_context`), and `ServerConfig.tls` carries its
address to every loop. A loop copies the OpenSSL table that load opened.

The one thing a socket does not do is keep bytes where no event can see
them, and OpenSSL does: a read that fills the caller's buffer may leave
plaintext (or a whole record, read ahead) inside the `SSL`, and the
backend reports nothing for it. Such a slot is OWED a read (`owed`), and a
pass with owed reads does not block (`owes_reads`). An owed read is
dispatched only while the slot has read interest standing; one waiting to
write is owed again when `_arm_reads` registers its reads.

The error queue is per thread and shared with whatever else on the thread
calls OpenSSL: a Python `ssl` linked against the same libssl (a
distribution's Python, on Linux, finds the one this process opened by
its soname) leaves its errors there. `SSL_get_error` reads the queue
first, so a stale entry turns the peer's close_notify into a failure and
the end is lost: every read, write and shutdown here starts with the
queue cleared, as nginx's do.

This module imports nothing of the loop's state, so `state.mojo` can hold
a `LoopTls` without a cycle.
"""

from m0_server.c.fd import Fd
from m0_server.c.openssl import (
    OpenSslFns,
    SSL_ERROR_SSL,
    SSL_ERROR_WANT_READ,
    SSL_ERROR_WANT_WRITE,
    SSL_ERROR_ZERO_RETURN,
    ERR_LIB_SSL,
    SSL_R_HTTP_REQUEST,
    openssl_library,
)
from m0_server.c.socket import MSG_PEEK, recv, send
from m0_server.c.socket_error import SysError
from m0_server.h2.conn import H2Loop, MAX_FRAME, OUT_LIMIT, is_h2_stream
from m0_server.tls_context import TlsContext
from std.ffi import ErrNo, c_int, get_errno
from std.sys import stderr
from std.sys import exit as sys_exit


comptime OWED_READ_PASSES = 64
"""How many passes one `run_pass_once` call runs for owed reads, past its
first. The inverted driver runs a pass when the backend's descriptor is
readable, and an owed read raises nothing there, so the call itself comes
back for it. Each pass reads every owed slot to its buffer's end; a slot
holds at most what one read-ahead took from its socket (a record of up to
16 KiB and the start of the next), so a handful of passes empties it. The
bound is for the call, which must return for the application's tasks to
run; what is left is the next readiness's or the 1 Hz tick's."""


comptime PLAIN_HTTP_ON_TLS_PORT = (
    "HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\n"
    + "Content-Length: 46\r\nConnection: close\r\n\r\n"
    + "This port speaks HTTPS: use an https:// URL.\r\n"
)
"""The answer to a plain HTTP request on a TLS port, in plain HTTP, before
the connection closes: what nginx answers, where OpenSSL alone ends the
connection with nothing a person can read."""


struct LoopTls(Movable):
    """The loop's OpenSSL table, its context, and each slot's `SSL`."""

    var lib: Optional[OpenSslFns]
    var ctx: Int
    var ssl: List[Int]
    """Each slot's `SSL *`, 0 for none."""
    var fd: List[Int]
    """Each slot's socket, for the one write that bypasses the `SSL`: the
    plain answer to a plain request (`PLAIN_HTTP_ON_TLS_PORT`)."""
    var more: List[Bool]
    """The slot's last read filled its buffer with the `SSL` still holding
    bytes: a read is owed while reads are armed."""
    var queued: List[Bool]
    """The slot is in `owed` (a slot is in it once)."""
    var owed: List[Int]
    var handshook: List[Bool]
    var ended: List[Bool]
    """The `SSL` has read the peer's end (close_notify, or a FIN): what a
    read event's EOF flag says of a socket, and which no event will say
    now, the socket's FIN having been read by OpenSSL. The read path sets
    `peer_eof` from it (`peer_ended`)."""
    var handshakes: Int
    var resumed: Int
    """Of `handshakes`, those that resumed a session."""
    var plain_requests: Int
    """Plain HTTP requests answered with `PLAIN_HTTP_ON_TLS_PORT`."""
    var resume: Bool
    var h2: H2Loop
    """The HTTP/2 connections. Here because a stream's bytes go where a
    connection's do, through `conn_send`, and end in its `SSL`."""

    def __init__(out self, max_conns: Int, context: TlsContext, http2: Bool = False):
        """`context` off: no library touched, every call the plain one."""
        self.h2 = H2Loop(max_conns, http2)
        self.lib = None
        self.ctx = context.ctx
        self.resume = context.resume
        self.ssl = List[Int](length=max_conns, fill=0)
        self.fd = List[Int](length=max_conns, fill=-1)
        self.more = List[Bool](length=max_conns, fill=False)
        self.queued = List[Bool](length=max_conns, fill=False)
        self.owed = List[Int]()
        self.handshook = List[Bool](length=max_conns, fill=False)
        self.ended = List[Bool](length=max_conns, fill=False)
        self.handshakes = 0
        self.resumed = 0
        self.plain_requests = 0
        if context.on():
            # The entry point opened the library to build the context, so
            # this copies the published table; it cannot open anything.
            try:
                self.lib = openssl_library()
            except e:
                print("m0 tls: a context without its library:", e, file=stderr)
                sys_exit(70)

    @always_inline
    def on(self) -> Bool:
        return self.ctx != 0

    def attach(mut self, slot: Int, fd_val: Int) -> Bool:
        """A new connection's `SSL`, in the accept state on its socket.
        False when OpenSSL refused one: the caller closes the connection."""
        if self.ctx == 0:
            return True
        ref lib = self.lib.value()
        var ssl = lib.new(self.ctx)
        if ssl == 0:
            lib.clear_errors()
            return False
        if not lib.set_fd(ssl, fd_val):
            lib.free(ssl)
            lib.clear_errors()
            return False
        lib.set_accept_state(ssl)
        self.ssl[slot] = ssl
        self.fd[slot] = fd_val
        self.more[slot] = False
        self.handshook[slot] = False
        self.ended[slot] = False
        return True

    def detach(mut self, slot: Int):
        """The connection is closing: a close_notify, if the socket takes
        it, and the `SSL` freed. Before the descriptor closes.

        `SSL_shutdown` whatever `handshook` says: OpenSSL refuses it itself
        during a handshake (SHUTDOWN_WHILE_IN_INIT, nothing sent), and a
        flag guarding it skipped the close_notify after a request that came
        with its peer's end, the read having returned through the end's
        branch before the handshake was noted."""
        var ssl = self.ssl[slot]
        if ssl == 0:
            return
        ref lib = self.lib.value()
        lib.clear_errors()
        _ = lib.shutdown(ssl)
        lib.free(ssl)
        lib.clear_errors()
        self.ssl[slot] = 0
        self.fd[slot] = -1
        self.more[slot] = False
        self.handshook[slot] = False
        self.ended[slot] = False
        # `queued` stays: the owed list still names the slot, and the
        # dispatch clears it, skipping a slot with no `SSL`.

    def close_notify(mut self, slot: Int):
        """This side's close_notify, ahead of a half-close the loop makes
        itself (`_reject_and_linger`): after `SHUT_WR` the socket takes no
        alert, and `detach`'s would be lost. The linger reads on through
        the `SSL`, which a sent close_notify leaves open for reading."""
        var ssl = self.ssl[slot]
        if ssl == 0:
            return
        ref lib = self.lib.value()
        lib.clear_errors()
        _ = lib.shutdown(ssl)
        lib.clear_errors()

    @always_inline
    def owes_reads(self) -> Bool:
        return len(self.owed) > 0

    def owe_if_more(mut self, slot: Int):
        """Read interest was just registered: a slot whose `SSL` holds what
        no event will announce is owed a read."""
        if self.more[slot]:
            self._owe(slot)

    def _owe(mut self, slot: Int):
        self.more[slot] = True
        if not self.queued[slot]:
            self.queued[slot] = True
            self.owed.append(slot)

    def take_owed(mut self) -> List[Int]:
        """The owed slots, the list emptied; each slot's `queued` cleared, so
        a read that leaves more owes it again for the next pass.

        Only the slots still owed: a slot closed after it was owed and
        given to a new connection in the same pass is in the list with
        `more` reset by `attach`, and a read dispatched to it would be the
        new connection's, unasked -- the dispatch's `_stop_reads` for a
        request out on an executor would drop the read interest that
        reports its client's end (SPEC L42)."""
        var listed = List[Int]()
        swap(listed, self.owed)
        var out = List[Int]()
        for s in listed:
            self.queued[s] = False
            if self.more[s] and self.ssl[s] != 0:
                out.append(s)
        return out^

    def chose_h2(self, slot: Int) -> Bool:
        return self.ssl[slot] != 0 and self.lib.value().alpn_is_h2(self.ssl[slot])

    def _note_handshake(mut self, slot: Int):
        if self.handshook[slot]:
            return
        self.handshook[slot] = True
        self.handshakes += 1
        ref lib = self.lib.value()
        if lib.session_reused(self.ssl[slot]):
            self.resumed += 1

    def read(mut self, slot: Int, ptr: Int, n: Int) raises SysError -> UInt:
        """`SSL_read` until `n` bytes, or until the `SSL` would wait. 0 is
        the peer's end (close_notify, or a FIN: unexpected EOFs are
        ignored, as a socket's are)."""
        var ssl = self.ssl[slot]
        # The library is asked for at each use: a `ref` to it does not
        # outlive a call that takes `mut self`, and this method makes two.
        self.lib.value().clear_errors()
        var got = 0
        while got < n:
            var r = self.lib.value().read(ssl, ptr + got, n - got)
            if r > 0:
                # Application data: the handshake is done, whichever branch
                # this read returns from.
                self._note_handshake(slot)
                got += r
                continue
            var err = self.lib.value().get_error(ssl, r)
            if err == SSL_ERROR_WANT_READ or err == SSL_ERROR_WANT_WRITE:
                self.more[slot] = False
                if got > 0:
                    self._note_handshake(slot)
                    return UInt(got)
                raise SysError("SSL_read", ErrNo.EAGAIN)
            if err == SSL_ERROR_ZERO_RETURN:
                self.ended[slot] = True
                if got > 0:
                    # The end follows these bytes: the next read says so.
                    self._owe(slot)
                    return UInt(got)
                self.more[slot] = False
                return 0
            var e = get_errno()
            if (
                err == SSL_ERROR_SSL and got == 0 and not self.handshook[slot]
                and self.lib.value().first_error_is(ERR_LIB_SSL, SSL_R_HTTP_REQUEST)
            ):
                self._answer_plain(slot)
            self.lib.value().clear_errors()
            self.more[slot] = False
            if got > 0:
                return UInt(got)
            raise SysError("SSL_read", e if e != ErrNo(0) else ErrNo.ECONNRESET)
        self._note_handshake(slot)
        if self.lib.value().has_pending(ssl):
            self._owe(slot)
        else:
            self.more[slot] = False
        return UInt(got)

    def write(mut self, slot: Int, ptr: Int, n: Int) raises SysError -> UInt:
        """`SSL_write` until `n` bytes went, or until the socket is full.
        Partial and moving writes are on: a retry passes the same bytes
        from wherever the caller now keeps them."""
        var ssl = self.ssl[slot]
        ref lib = self.lib.value()
        lib.clear_errors()
        var sent = 0
        while sent < n:
            var r = lib.write(ssl, ptr + sent, n - sent)
            if r > 0:
                sent += r
                continue
            var err = lib.get_error(ssl, r)
            if err == SSL_ERROR_WANT_WRITE or err == SSL_ERROR_WANT_READ:
                if sent > 0:
                    return UInt(sent)
                raise SysError("SSL_write", ErrNo.EAGAIN)
            var e = get_errno()
            lib.clear_errors()
            if sent > 0:
                return UInt(sent)
            raise SysError("SSL_write", e if e != ErrNo(0) else ErrNo.EPIPE)
        return UInt(sent)

    def flush(mut self, i: Int) -> Int:
        """Send HTTP/2 connection `i` what it is owed: 1 when all of it went, 0
        when the socket is full, -1 when the connection is gone."""
        var n = self.h2.unsent(i)
        if n == 0:
            return 1
        var slot = self.h2.conns[i].slot
        # By address: the bytes are this struct's own, and `write` takes all of it.
        var at = Int(self.h2.conns[i].out.unsafe_ptr()) + self.h2.conns[i].sent
        var sent: UInt
        try:
            if self.ssl[slot] == 0:
                sent = send(
                    Fd(c_int(self.h2.conns[i].fd)),
                    Span(
                        unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](
                            unsafe_from_address=at
                        ),
                        length=n,
                    ),
                    0,
                )
            else:
                sent = self.write(slot, at, n)
        except e:
            return 0 if e.would_block() else -1
        self.h2.took(i, Int(sent))
        return 1 if Int(sent) == n else 0

    def stream_send[
        origin: ImmOrigin
    ](mut self, slot: Int, buffer: Span[UInt8, origin]) raises SysError -> UInt:
        """`conn_send` for a stream: DATA frames onto its connection's output, as
        many as both windows and the output's limit let. None is EAGAIN, as a
        full socket's is, and `_await_write` then waits for room."""
        var i = self.h2.conn_at[self.h2.streams[slot].conn]
        var took = 0
        while took < len(buffer):
            var n = min(min(self.h2.room(slot, i), len(buffer) - took), MAX_FRAME)
            if n > 0:
                self.h2.data(slot, i, buffer[took : took + n])
                took += n
                continue
            if self.h2.unsent(i) < OUT_LIMIT:
                break  # a window's
            var r = self.flush(i)
            if r < 0:
                raise SysError("send", ErrNo.EPIPE)
            if r == 0 and self.h2.unsent(i) >= OUT_LIMIT:
                break
        if took == 0:
            raise SysError("send", ErrNo.EAGAIN)
        return UInt(took)

    @always_inline
    def peer_ended(self, slot: Int) -> Bool:
        return self.ended[slot]

    def peer_has_more(self, slot: Int) -> Bool:
        """The `SSL` holds bytes the peer sent: `MSG_PEEK`'s question,
        asked of the TLS layer first."""
        var ssl = self.ssl[slot]
        return ssl != 0 and self.lib.value().has_pending(ssl)

    def _answer_plain(mut self, slot: Int):
        """The plain answer to a plain request, written past the `SSL`,
        best effort: the connection closes after it whatever it does."""
        var fd_val = self.fd[slot]
        if fd_val < 0:
            return
        self.plain_requests += 1
        try:
            _ = send(
                Fd(c_int(fd_val)),
                StringSpan(PLAIN_HTTP_ON_TLS_PORT).as_bytes(),
                0,
            )
        except:
            pass

    def report(self):
        """The shutdown line under TLS: how many handshakes, how many of them
        resumed a session, and how many plain requests were turned away."""
        if self.ctx == 0:
            return
        print(
            "m0 tls: resume", 1 if self.resume else 0,
            "handshakes", self.handshakes, "resumed", self.resumed,
            "plain_requests", self.plain_requests,
            file=stderr,
        )


@always_inline
def conn_recv[
    origin: MutOrigin
](mut tls: LoopTls, slot: Int, fd_val: Int, buffer: Span[UInt8, origin]) raises SysError -> UInt:
    """The loop's `recv(fd, buffer, 0)`, through the slot's `SSL` when TLS
    is on."""
    if tls.ssl[slot] == 0:
        return recv(Fd(c_int(fd_val)), buffer, 0)
    return tls.read(slot, Int(buffer.unsafe_ptr()), len(buffer))


@always_inline
def conn_send[
    origin: ImmOrigin
](mut tls: LoopTls, slot: Int, fd_val: Int, buffer: Span[UInt8, origin]) raises SysError -> UInt:
    """The loop's `send(fd, buffer, 0)`, through the slot's `SSL` when TLS
    is on, or as a stream's DATA."""
    if tls.ssl[slot] == 0:
        if is_h2_stream(fd_val):
            return tls.stream_send(slot, buffer)
        return send(Fd(c_int(fd_val)), buffer, 0)
    return tls.write(slot, Int(buffer.unsafe_ptr()), len(buffer))


def conn_peek_ended(tls: LoopTls, slot: Int, fd_val: Int) -> Bool:
    """`_answers_the_last_request`'s look behind a FIN: True when nothing
    follows. The `SSL`'s own buffer first, then the socket's."""
    if tls.peer_has_more(slot):
        return False
    var one = Array[UInt8, 1](fill=0)
    var n: UInt
    try:
        n = recv(Fd(c_int(fd_val)), Span(one), MSG_PEEK)
    except:
        return True
    return n == 0
