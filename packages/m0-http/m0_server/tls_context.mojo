"""The server's TLS context, built once by the entry point before the bind
and the fork (SPEC H1; docs/notes/tls-in-the-loop.md).

An entry point (m0serve, the Mojo host) calls `load_tls` with the
certificate and key it was given and hands the result to its refusal list,
so a configuration that cannot be served is refused before the bind, and
`--doctor`, which calls it too, reports the same. A context that loaded
goes into `ServerConfig.tls`; every loop the process starts, on a thread or
in a forked worker, takes its address from there and copies the OpenSSL
table (`c/openssl.mojo`) the load opened. Nothing after the fork opens a
file or the library, and every loop shares one context, which is what puts
one session-ticket key under every worker.

`--spawn-workers` re-executes the binary, so each spawned worker builds its
own context and its own ticket key: a ticket resumes only on the worker
that issued it there.

Not in `loop/`: `ServerConfig` carries a `TlsContext`, and nothing in
`m0_http`'s `src/` may reach the loop at any depth (CLAUDE.md).
"""

from std.os import getenv
from m0_server.c.openssl import OpenSslFns, openssl_library, openssl_path


def tls_resume_from_env() -> Bool:
    """`M0_TLS_RESUME`: `0` turns session tickets off, an A/B knob (the gate's
    negative arm); anything else, or nothing, leaves them on."""
    return getenv("M0_TLS_RESUME", "") != "0"


struct TlsContext(ImplicitlyCopyable, Movable):
    """What a loop needs to serve TLS: the `SSL_CTX` address (0 for plain)
    and whether it issues tickets (reported, not consulted)."""

    var ctx: Int
    var resume: Bool

    def __init__(out self):
        """Plain HTTP."""
        self.ctx = 0
        self.resume = False

    def __init__(out self, ctx: Int, resume: Bool):
        self.ctx = ctx
        self.resume = resume

    @always_inline
    def on(self) -> Bool:
        return self.ctx != 0


struct TlsLoad(Copyable, Movable):
    """`load_tls`'s outcome: the context, or why there is none."""

    var context: TlsContext
    var error: String
    """Why the configuration cannot be served; empty when it loaded."""
    var found: String
    """What was loaded, for the refusal list's passing line and the doctor:
    `/CN=localhost until 2027-03-14T12:00:00Z (OpenSSL 3.6.4 at PATH)`."""
    var subject: String
    var not_after: String
    var library: String

    def __init__(out self):
        self.context = TlsContext()
        self.error = String("")
        self.found = String("")
        self.subject = String("")
        self.not_after = String("")
        self.library = String("")

    def ok(self) -> Bool:
        return self.error.byte_length() == 0


def load_tls(cert: String, key: String, resume: Bool) -> TlsLoad:
    """Open OpenSSL and build the server's context from `cert` (a PEM chain,
    the server's certificate first) and `key`. Never raises: a refusal is
    `error`, which the caller's refusal list turns into an exit."""
    var out = TlsLoad()
    var lib: OpenSslFns
    try:
        lib = openssl_library()
    except e:
        out.error = String(e)
        return out^
    out.library = lib.version_text() + " at " + openssl_path()
    try:
        var ctx = lib.server_context(cert, key, resume)
        out.context = TlsContext(ctx, resume)
        out.subject = lib.subject(ctx)
        out.not_after = lib.not_after(ctx)
        out.found = (
            out.subject + " until " + out.not_after + ", tickets "
            + ("on" if resume else "off") + " (" + out.library + ")"
        )
    except e:
        lib.clear_errors()
        out.error = String(e)
    return out^
