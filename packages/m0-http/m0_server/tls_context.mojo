"""The server's TLS context, built once by the entry point before the bind
and the fork (SPEC H1; docs/notes/tls-in-the-loop.md).

An entry point (m0serve, the Mojo host) calls `load_tls` with the
certificate and key it was given and hands the result to its refusal list,
so a configuration that cannot be served is refused before the bind, and
`--doctor`, which calls it too, reports the same. A context that loaded
goes into `ServerConfig.tls`; every loop the process starts, on a thread or
in a forked worker, takes its address from there and copies the OpenSSL
table (`c/openssl.mojo`) the load opened. Nothing after the fork opens a
file or the library, and every loop shares one context, and through it one
record of session-ticket keys (`tls_tickets.mojo`).

`--spawn-workers` re-executes the binary, so each spawned worker builds its
own context and its own ticket keys: a ticket resumes only on the worker
that issued it there.

Not in `loop/`: `ServerConfig` carries a `TlsContext`, and nothing in
`m0_http`'s `src/` may reach the loop at any depth (CLAUDE.md).
"""

from std.os import getenv
from std.ffi import c_int, c_uint
from m0_server.c.openssl import OpenSslFns, openssl_library, openssl_path
from m0_server.tls_tickets import install_ticket_keys, ticket_epoch_from_env


comptime TLS_PAIR_FIX = "give both (M0_TLS_CERT and M0_TLS_KEY), or neither"
"""The fix for `tls_half`'s refusal, m0serve's and the Mojo host's."""

comptime TLS_LOAD_FIX = (
    "give --tls-cert a PEM certificate chain, the server's first, with keys and"
    " signatures strong enough for OpenSSL's security level, and --tls-key the"
    " first one's key, not encrypted; set M0_LIBSSL to a libssl from OpenSSL 3"
    " where none is found"
)
"""The fix for a pair `load_tls` refused, m0serve's and the Mojo host's: one
for every refusal, each of which says in its own words what is wrong."""


def tls_half(cert: String, key: String) -> String:
    """Why half a pair cannot be served, naming the flag given alone; empty
    for a whole pair or none. Both entry points' refusal lists say it, so
    the two name the mistake in the same words."""
    if (cert.byte_length() == 0) == (key.byte_length() == 0):
        return String("")
    return (
        String("--tls-cert and --tls-key go together; ")
        + ("--tls-key" if key.byte_length() > 0 else "--tls-cert")
        + " was given alone"
    )


def tls_resume_from_env() -> Bool:
    """`M0_TLS_RESUME`: `0` turns session tickets off, an A/B knob (the gate's
    negative arm); anything else, or nothing, leaves them on."""
    return getenv("M0_TLS_RESUME", "") != "0"


struct TlsContext(ImplicitlyCopyable, Movable):
    """What a loop needs to serve TLS: the `SSL_CTX` address (0 for plain)
    and whether it issues tickets (reported, not consulted). `load_tls`
    makes one whose ticket key turns over; an `SSL_CTX` from anywhere else
    keeps OpenSSL's, which does not."""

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


def load_tls(cert: String, key: String, resume: Bool, http2: Bool = False) -> TlsLoad:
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
        if resume:
            install_ticket_keys(lib, ctx, ticket_epoch_from_env())
        if http2:
            lib.set_alpn_callback(ctx, _choose_protocol)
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


def _choose_protocol(
    ssl: Int, answer: Int, answer_len: Int, offered: Int, n: c_uint, arg: Int
) abi("C") -> c_int:
    """OpenSSL's ALPN callback: `h2` where the client offers it, else
    `http/1.1`, else no answer (SSL_TLSEXT_ERR_NOACK, 3), as without one."""
    if _offers(answer, answer_len, offered, Int(n), "h2"):
        return 0
    if _offers(answer, answer_len, offered, Int(n), "http/1.1"):
        return 0
    return 3


def _offers(
    answer: Int, answer_len: Int, offered: Int, n: Int, name: StaticString
) -> Bool:
    """Find `name` in the client's list and answer with it, where it stands."""
    var list = Span(
        unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=offered),
        length=n,
    )
    var want = name.as_bytes()
    var at = 0
    while at < n:
        var size = Int(list[at])
        at += 1
        if at + size > n:
            return False
        if size == len(want):
            var same = True
            for k in range(size):
                same = same and list[at + k] == want[k]
            if same:
                Pointer[Int, MutUntrackedOrigin](
                    unsafe_from_address=answer
                )[] = offered + at
                Pointer[UInt8, MutUntrackedOrigin](
                    unsafe_from_address=answer_len
                )[] = UInt8(size)
                return True
        at += size
    return False
