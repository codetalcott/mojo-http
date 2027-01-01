"""OpenSSL, opened at run time: the library the server's TLS calls
(SPEC H1; docs/notes/tls-in-the-loop.md).

libssl is never linked. `openssl_library` opens it on first use under the
loader rules `zstd.mojo` follows (m0-sqlite's, each found there or in
m0-postgres by crashing):

  - **The handle and the pointers loaded from it live in ONE struct**
    (`OpenSslLibrary`). A `thin` pointer loaded from a handle carries no
    borrow, so a handle held anywhere else is `dlclose`d at its last
    mention and the next call jumps into unmapped memory.
  - **A `thin` pointer FIELD is called only from a method beside it.**
    Every entry point is private behind a wrapper in `OpenSslFns`.
  - **The library is never unloaded once opened.** One handle per process,
    opened `RTLD_NOW | RTLD_LOCAL`, is published in a global word
    (`_library_slot`) and never closed, so a table copied out of it stays
    valid for the life of the process, and in every worker forked after it
    was opened. Each loop holds its own copy.

**A buffer handed over by address is on the heap**, a `List` kept by
`_ = x`, and never an `Array` in the frame. The table takes addresses as
`Int`, so the compiler cannot see that one points into the frame and emits
a `tail call`, which promises LLVM the callee reads nothing there
(docs/notes/mut-arguments-and-raw-addresses.md, M2): `mac_init`'s list,
written as an `Array`, reached libcrypto as garbage (2026-12-15).

One handle, libssl's: `dlsym` on a handle searches the image and the images
it loaded, so libcrypto's entry points (the error queue, the version, the
certificate's fields) resolve through it, from the libcrypto libssl itself
depends on. Local, so this copy never captures the calls of the OpenSSL a
Python application's `ssl` module loads, nor theirs ours
(docs/notes/tls-in-the-loop.md, "The library").

`M0_LIBSSL` names the file outright; otherwise `default_search_path`.
Apple's own libssl is never tried: a process that loads it directly is
killed. An absent library is one error naming every path tried; a library
that is not OpenSSL, or one older than 3.0, is refused by name.

This module imports nothing from the fork, as `zstd.mojo` does not.
"""

from std.atomic import Atomic
from std.collections.string.string_span import _get_kgen_string
from std.ffi import OwnedDLHandle, c_int, c_uint
from std.memory import Pointer
from std.memory.alloc import unsafe_alloc
from std.os import getenv
from std.sys import CompilationTarget


comptime OPENSSL_MIN_VERSION: Int = 0x30000000
"""The floor: OpenSSL 3.0.0, as `OpenSSL_version_num` spells it."""

# The constants, each read from OpenSSL 3.6.4's headers (2026-12-14) and
# unchanged since 3.0.
comptime SSL_ERROR_NONE = 0
comptime SSL_ERROR_SSL = 1
comptime SSL_ERROR_WANT_READ = 2
comptime SSL_ERROR_WANT_WRITE = 3
comptime SSL_ERROR_SYSCALL = 5
comptime SSL_ERROR_ZERO_RETURN = 6
comptime ERR_LIB_SSL = 20
comptime ERR_LIB_X509 = 11
comptime SSL_R_HTTP_REQUEST = 156
"""`sslerr.h`: the first bytes on a TLS port were a plain HTTP request."""
comptime X509_R_KEY_VALUES_MISMATCH = 116
comptime SSL_R_EE_KEY_TOO_SMALL = 399
"""`sslerr.h` (3.x and 4.x): the certificate's key is too small for the
context's security level."""
comptime SSL_R_CA_KEY_TOO_SMALL = 397
"""The same of a certificate after the first in the chain file."""
comptime SSL_R_CA_MD_TOO_WEAK = 398
"""The digest in a certificate's signature, the server's own or one after
it, is too weak for the level. A self-signed one is not asked. OpenSSL
3.5.8, 3.6.4, 4.0.2 and 4.1.0 dropped the check and load the chain."""
comptime _ERR_REASON_MASK = 0x7FFFFF
"""`ERR_GET_REASON`'s mask for a library error (`err.h`)."""
comptime _ERR_LIB_OFFSET = 23
comptime _ERR_LIB_MASK = 0xFF
comptime _ERR_SYSTEM_FLAG = 0x80000000
comptime _OSSL_PARAM_UTF8_STRING = 4
comptime _OSSL_PARAM_OCTET_STRING = 5
comptime _OSSL_PARAM_UNMODIFIED = -1
"""`core.h` and `params.h`: what an `OSSL_PARAM` entry's value is."""
comptime AES_BLOCK_SIZE = 16
"""The IV OpenSSL's ticket callback is given room for (`EVP_MAX_IV_LENGTH`),
and AES-CBC's own."""
comptime _SSL_FILETYPE_PEM = 1
comptime _SSL_CTRL_MODE = 33
comptime _SSL_CTRL_SET_READ_AHEAD = 41
comptime _SSL_CTRL_SET_SESS_CACHE_MODE = 44
comptime _SSL_CTRL_SET_MIN_PROTO_VERSION = 123
comptime _SSL_SESS_CACHE_OFF = 0
comptime _SSL_MODE_ENABLE_PARTIAL_WRITE = 0x1
comptime _SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER = 0x2
comptime _SSL_MODE_RELEASE_BUFFERS = 0x10
comptime _SSL_OP_IGNORE_UNEXPECTED_EOF = UInt64(1) << 7
comptime _SSL_OP_NO_TICKET = UInt64(1) << 14
comptime _SSL_OP_SERVER_PREFERENCE = UInt64(1) << 22
comptime _SSL_OP_NO_RENEGOTIATION = UInt64(1) << 30
comptime _TLS1_2_VERSION = 0x0303
comptime _TLS1_3_VERSION = 0x0304

comptime TLS12_CIPHERS = "ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305"
"""TLS 1.2's suites, in the server's order: an ECDHE key exchange (forward
secret) and an AEAD cipher, nothing else. OpenSSL's default list offers CBC
suites too, which `testssl.sh` reported (docs/notes/tls-in-the-loop.md).
TLS 1.3's suites are
all of this kind already, and stay OpenSSL's."""


# --- The C signatures ------------------------------------------------------
#
# Every pointer an Int; a `const char *` the Int address of a NUL-terminated
# buffer the caller keeps alive across the call (`_ = buf` after it).

comptime _VersionNumFn = def () thin abi("C") -> UInt
"""`unsigned long OpenSSL_version_num(void)`"""
comptime _VersionFn = def (c_int) thin abi("C") -> Int
"""`const char *OpenSSL_version(int)`"""
comptime _MethodFn = def () thin abi("C") -> Int
"""`const SSL_METHOD *TLS_server_method(void)`"""
comptime _CtxNewFn = def (Int) thin abi("C") -> Int
"""`SSL_CTX *SSL_CTX_new(const SSL_METHOD *)`"""
comptime _CtxFreeFn = def (Int) thin abi("C") -> None
"""`void SSL_CTX_free(SSL_CTX *)`"""
comptime _CtxUseChainFn = def (Int, Int) thin abi("C") -> c_int
"""`int SSL_CTX_use_certificate_chain_file(SSL_CTX *, const char *)`"""
comptime _CtxUseKeyFn = def (Int, Int, c_int) thin abi("C") -> c_int
"""`int SSL_CTX_use_PrivateKey_file(SSL_CTX *, const char *, int)`"""
comptime _CtxIntFn = def (Int) thin abi("C") -> c_int
"""`int SSL_CTX_check_private_key(const SSL_CTX *)`, and the like."""
comptime _CtxSetOptionsFn = def (Int, UInt64) thin abi("C") -> UInt64
"""`uint64_t SSL_CTX_set_options(SSL_CTX *, uint64_t)`"""
comptime _CtxCtrlFn = def (Int, c_int, Int, Int) thin abi("C") -> Int
"""`long SSL_CTX_ctrl(SSL_CTX *, int, long, void *)`"""
comptime _CtxSetNumTicketsFn = def (Int, UInt) thin abi("C") -> c_int
"""`int SSL_CTX_set_num_tickets(SSL_CTX *, size_t)`"""
comptime _CtxSetSidCtxFn = def (Int, Int, UInt32) thin abi("C") -> c_int
"""`int SSL_CTX_set_session_id_context(SSL_CTX *, const unsigned char *, unsigned int)`"""
comptime _CtxSetCipherListFn = def (Int, Int) thin abi("C") -> c_int
"""`int SSL_CTX_set_cipher_list(SSL_CTX *, const char *)`"""
comptime _CtxGetCertFn = def (Int) thin abi("C") -> Int
"""`X509 *SSL_CTX_get0_certificate(const SSL_CTX *)`"""
comptime _PassphraseFn = def (Int, c_int, c_int, Int) thin abi("C") -> c_int
"""`int (*)(char *buf, int size, int rwflag, void *userdata)`: what OpenSSL
asks for the passphrase of a PEM file it reads (`pem_password_cb`)."""
comptime _CtxSetPassphraseCbFn = def (Int, _PassphraseFn) thin abi("C") -> None
"""`void SSL_CTX_set_default_passwd_cb(SSL_CTX *, pem_password_cb *)`"""
comptime _CtxSetPassphraseDataFn = def (Int, Int) thin abi("C") -> None
"""`void SSL_CTX_set_default_passwd_cb_userdata(SSL_CTX *, void *)`"""
comptime _SslNewFn = def (Int) thin abi("C") -> Int
"""`SSL *SSL_new(SSL_CTX *)`"""
comptime _SslVoidFn = def (Int) thin abi("C") -> None
"""`void SSL_free(SSL *)`, `void SSL_set_accept_state(SSL *)`"""
comptime _SslIntFn = def (Int) thin abi("C") -> c_int
"""`int SSL_has_pending(const SSL *)`, `SSL_shutdown`, `SSL_session_reused`"""
comptime _SslSetFdFn = def (Int, c_int) thin abi("C") -> c_int
"""`int SSL_set_fd(SSL *, int)`"""
comptime _SslIoFn = def (Int, Int, c_int) thin abi("C") -> c_int
"""`int SSL_read(SSL *, void *, int)`, `int SSL_write(SSL *, const void *, int)`"""
comptime _SslGetErrorFn = def (Int, c_int) thin abi("C") -> c_int
"""`int SSL_get_error(const SSL *, int)`"""
comptime _ErrGetFn = def () thin abi("C") -> UInt
"""`unsigned long ERR_get_error(void)`, `ERR_peek_error`"""
comptime _ErrStringFn = def (UInt, Int, UInt) thin abi("C") -> None
"""`void ERR_error_string_n(unsigned long, char *, size_t)`"""
comptime _ErrClearFn = def () thin abi("C") -> None
"""`void ERR_clear_error(void)`"""
comptime _X509TimeFn = def (Int) thin abi("C") -> Int
"""`const ASN1_TIME *X509_get0_notAfter(const X509 *)`, `_notBefore`;
`X509_NAME *X509_get_subject_name(const X509 *)`"""
comptime _X509CmpNowFn = def (Int) thin abi("C") -> c_int
"""`int X509_cmp_current_time(const ASN1_TIME *)`"""
comptime _Asn1ToTmFn = def (Int, Int) thin abi("C") -> c_int
"""`int ASN1_TIME_to_tm(const ASN1_TIME *, struct tm *)`"""
comptime _NameOnelineFn = def (Int, Int, c_int) thin abi("C") -> Int
"""`char *X509_NAME_oneline(const X509_NAME *, char *, int)`"""
comptime _CtxSetExDataFn = def (Int, c_int, Int) thin abi("C") -> c_int
"""`int SSL_CTX_set_ex_data(SSL_CTX *, int, void *)`"""
comptime _CtxGetExDataFn = def (Int, c_int) thin abi("C") -> Int
"""`void *SSL_CTX_get_ex_data(const SSL_CTX *, int)`"""
comptime TicketKeyFn = def (Int, Int, Int, Int, Int, c_int) thin abi("C") -> c_int
"""`int (*)(SSL *, unsigned char key_name[16], unsigned char iv[16],
EVP_CIPHER_CTX *, EVP_MAC_CTX *, int enc)`: what OpenSSL asks for the key
of a ticket it seals (`enc` 1) or was shown (0)."""
comptime _CtxSetTicketCbFn = def (Int, TicketKeyFn) thin abi("C") -> c_int
"""`int SSL_CTX_set_tlsext_ticket_key_evp_cb(SSL_CTX *, TicketKeyFn)`"""
comptime AlpnFn = def (Int, Int, Int, Int, c_uint, Int) thin abi("C") -> c_int
"""`int cb(SSL *, const unsigned char **out, unsigned char *outlen, const
unsigned char *in, unsigned int inlen, void *arg)`: which of the client's
protocols the connection speaks."""
comptime _CtxSetAlpnFn = def (Int, AlpnFn, Int) thin abi("C") -> None
"""`void SSL_CTX_set_alpn_select_cb(SSL_CTX *, AlpnFn, void *arg)`"""
comptime _AlpnSelectedFn = def (Int, Int, Int) thin abi("C") -> None
"""`void SSL_get0_alpn_selected(const SSL *, const unsigned char **data,
unsigned int *len)`"""
comptime _CipherInitFn = def (Int, Int, Int, Int, Int, c_int) thin abi("C") -> c_int
"""`int EVP_CipherInit_ex(EVP_CIPHER_CTX *, const EVP_CIPHER *, ENGINE *,
const unsigned char *key, const unsigned char *iv, int enc)`"""
comptime _MacSetParamsFn = def (Int, Int) thin abi("C") -> c_int
"""`int EVP_MAC_CTX_set_params(EVP_MAC_CTX *, const OSSL_PARAM [])`"""
comptime _RandBytesFn = def (Int, c_int) thin abi("C") -> c_int
"""`int RAND_priv_bytes(unsigned char *, int)`"""
comptime _CleanseFn = def (Int, UInt) thin abi("C") -> None
"""`void OPENSSL_cleanse(void *, size_t)`"""


def _open_flags() -> Int:
    """`RTLD_NOW | RTLD_LOCAL`. `OwnedDLHandle`'s default is `RTLD_GLOBAL`,
    so the mode is spelled; `RTLD_LOCAL` is 0 in glibc's `dlfcn.h` and 4 in
    macOS's."""
    comptime if CompilationTarget.is_macos():
        return 2 | 4
    else:
        return 2


def _checked[
    T: TrivialRegisterPassable
](ref handle: OwnedDLHandle, name: StaticString, path: String) raises -> T:
    """Resolve one entry point, or raise naming the symbol that is missing."""
    if not handle.check_symbol(String(name)):
        raise Error(
            "the library at " + path + " has no symbol `" + String(name)
            + "`: it is not OpenSSL, or an OpenSSL older than 3.0, the oldest"
            " the server supports"
        )
    return handle.borrow().get_function[T](String(name))


def c_string(s: String) -> List[UInt8]:
    """`s` and a NUL, for a `const char *` argument."""
    var out = List[UInt8](capacity=s.byte_length() + 1)
    for b in s.as_bytes():
        out.append(b)
    out.append(0)
    return out^


def _from_c(addr: Int, limit: Int) -> String:
    """The NUL-terminated string at `addr`, at most `limit` bytes; empty
    for a null pointer."""
    if addr == 0:
        return String("")
    var p = Pointer[UInt8, MutAnyOrigin](unsafe_from_address=addr)
    var n = 0
    while n < limit and p[unsafe_offset=n] != 0:
        n += 1
    return String(unsafe_from_utf8=Span(unsafe_ptr=p, length=n))


def default_search_path() -> List[String]:
    """Where to look for libssl when `M0_LIBSSL` does not say.

    On Linux the bare name first, which the loader resolves from its cache,
    then the distributions' directories: OpenSSL 3 alone, since no OpenSSL
    4 there has been measured. On macOS only the package managers' paths:
    a bare name could reach Apple's, which kills the process that loads it.
    Their OpenSSL 3 first, which every gate runs on, then Homebrew's
    `openssl@4`, what `brew install openssl` installs, so a Mac with only
    that one serves (SPEC H13; `smoke-tls-openssl4` runs it).
    """
    var out = List[String]()
    comptime if CompilationTarget.is_macos():
        out.append("/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib")
        out.append("/usr/local/opt/openssl@3/lib/libssl.3.dylib")
        out.append("/opt/local/lib/libssl.3.dylib")
        out.append("/opt/homebrew/opt/openssl@4/lib/libssl.4.dylib")
        out.append("/usr/local/opt/openssl@4/lib/libssl.4.dylib")
    else:
        out.append("libssl.so.3")
        out.append("/usr/lib/x86_64-linux-gnu/libssl.so.3")
        out.append("/usr/lib/aarch64-linux-gnu/libssl.so.3")
        out.append("/usr/lib64/libssl.so.3")
        out.append("/usr/local/lib64/libssl.so.3")
        out.append("/usr/local/lib/libssl.so.3")
    return out^


def openssl_candidates() -> List[String]:
    """`M0_LIBSSL` alone when it is set, else `default_search_path`."""
    var from_env = getenv("M0_LIBSSL", "")
    if from_env:
        var out = List[String]()
        out.append(from_env)
        return out^
    return default_search_path()


def _no_passphrase(buf: Int, size: c_int, rwflag: c_int, asked: Int) abi("C") -> c_int:
    """OpenSSL's question for a PEM file's passphrase, answered with none.

    Its own answer reads one from the controlling terminal and waits there,
    so a server given an encrypted key by hand sat at `Enter PEM pass
    phrase:` before the bind, and its `--doctor` with it. -1 is OpenSSL's
    "no passphrase": the file is refused without a decryption tried, so a
    key sealed under an empty passphrase is refused too. The word at
    `asked`, when there is one, is set so the refusal can say why.
    """
    if asked != 0:
        Pointer[Int, MutUntrackedOrigin](unsafe_from_address=asked)[] = 1
    return c_int(-1)


def security_level_needs(level: Int) -> String:
    """OpenSSL's security `level` and the smallest certificate key it takes,
    for the refusal of a key too small for it: `2, which needs at least
    2048 bits for an RSA key or 224 for an EC key`. The sizes are
    `SSL_CTX_set_security_level(3)`'s, the same in 3.6 and 4.1; level 0
    refuses no key, and a level past 5 is named alone."""
    var rsa: Int
    var ec: Int
    if level == 1:
        rsa = 1024
        ec = 160
    elif level == 2:
        rsa = 2048
        ec = 224
    elif level == 3:
        rsa = 3072
        ec = 256
    elif level == 4:
        rsa = 7680
        ec = 384
    elif level == 5:
        rsa = 15360
        ec = 512
    else:
        return String(level)
    return (
        String(level) + ", which needs at least " + String(rsa)
        + " bits for an RSA key or " + String(ec) + " for an EC key"
    )


def security_level_needs_digest(level: Int) -> String:
    """OpenSSL's security `level` and the weakest digest it takes in a
    certificate's signature, for the refusal of one weaker: `2, which needs
    at least SHA-224`. A digest is worth half its length in bits against
    the level's 80, 112, 128, 192 or 256, and SHA-1, worth 63 since 3.0,
    passes none; a level past 5 is named alone."""
    var digest: String
    if level == 1 or level == 2:
        digest = "SHA-224"
    elif level == 3:
        digest = "SHA-256"
    elif level == 4:
        digest = "SHA-384"
    elif level == 5:
        digest = "SHA-512"
    else:
        return String(level)
    return String(level) + ", which needs at least " + digest


struct OpenSslFns(ImplicitlyCopyable, Movable):
    """Every OpenSSL entry point the server calls, and the wrapper for each.

    The one place an entry point is added: its signature above, then a
    field, a load and a wrapper here. Implicitly copyable because it owns
    nothing, only addresses into a library that is never unloaded, so
    every loop holds a copy.
    """

    var _version_num: _VersionNumFn
    var _version: _VersionFn
    var _tls_server_method: _MethodFn
    var _ctx_new: _CtxNewFn
    var _ctx_free: _CtxFreeFn
    var _ctx_use_chain: _CtxUseChainFn
    var _ctx_use_key: _CtxUseKeyFn
    var _ctx_check_key: _CtxIntFn
    var _ctx_security_level: _CtxIntFn
    var _ctx_set_options: _CtxSetOptionsFn
    var _ctx_ctrl: _CtxCtrlFn
    var _ctx_set_num_tickets: _CtxSetNumTicketsFn
    var _ctx_set_sid_ctx: _CtxSetSidCtxFn
    var _ctx_set_cipher_list: _CtxSetCipherListFn
    var _ctx_get_cert: _CtxGetCertFn
    var _ctx_set_passphrase_cb: _CtxSetPassphraseCbFn
    var _ctx_set_passphrase_data: _CtxSetPassphraseDataFn
    var _new: _SslNewFn
    var _free: _SslVoidFn
    var _set_fd: _SslSetFdFn
    var _set_accept_state: _SslVoidFn
    var _read: _SslIoFn
    var _write: _SslIoFn
    var _get_error: _SslGetErrorFn
    var _has_pending: _SslIntFn
    var _shutdown: _SslIntFn
    var _session_reused: _SslIntFn
    var _ssl_version: _SslIntFn
    var _err_get: _ErrGetFn
    var _err_peek: _ErrGetFn
    var _err_string: _ErrStringFn
    var _err_clear: _ErrClearFn
    var _not_after: _X509TimeFn
    var _not_before: _X509TimeFn
    var _cmp_now: _X509CmpNowFn
    var _time_to_tm: _Asn1ToTmFn
    var _subject_name: _X509TimeFn
    var _name_oneline: _NameOnelineFn
    var _ctx_set_ex_data: _CtxSetExDataFn
    var _ctx_get_ex_data: _CtxGetExDataFn
    var _get_ctx: _SslNewFn
    var _ctx_set_ticket_cb: _CtxSetTicketCbFn
    var _ctx_set_alpn_cb: _CtxSetAlpnFn
    var _alpn_selected: _AlpnSelectedFn
    var _aes_256_cbc: _MethodFn
    var _cipher_init: _CipherInitFn
    var _mac_set_params: _MacSetParamsFn
    var _rand_bytes: _RandBytesFn
    var _cleanse: _CleanseFn
    """Every entry point, private: the module docstring's second rule."""

    def __init__(out self, ref handle: OwnedDLHandle, path: String) raises:
        """Resolve every entry point from `handle` (libssl, and through it
        libcrypto), checking each first."""
        self._version_num = _checked[_VersionNumFn](handle, "OpenSSL_version_num", path)
        self._version = _checked[_VersionFn](handle, "OpenSSL_version", path)
        self._tls_server_method = _checked[_MethodFn](handle, "TLS_server_method", path)
        self._ctx_new = _checked[_CtxNewFn](handle, "SSL_CTX_new", path)
        self._ctx_free = _checked[_CtxFreeFn](handle, "SSL_CTX_free", path)
        self._ctx_use_chain = _checked[_CtxUseChainFn](
            handle, "SSL_CTX_use_certificate_chain_file", path
        )
        self._ctx_use_key = _checked[_CtxUseKeyFn](handle, "SSL_CTX_use_PrivateKey_file", path)
        self._ctx_check_key = _checked[_CtxIntFn](handle, "SSL_CTX_check_private_key", path)
        self._ctx_security_level = _checked[_CtxIntFn](
            handle, "SSL_CTX_get_security_level", path
        )
        self._ctx_set_options = _checked[_CtxSetOptionsFn](handle, "SSL_CTX_set_options", path)
        self._ctx_ctrl = _checked[_CtxCtrlFn](handle, "SSL_CTX_ctrl", path)
        self._ctx_set_num_tickets = _checked[_CtxSetNumTicketsFn](
            handle, "SSL_CTX_set_num_tickets", path
        )
        self._ctx_set_sid_ctx = _checked[_CtxSetSidCtxFn](
            handle, "SSL_CTX_set_session_id_context", path
        )
        self._ctx_set_cipher_list = _checked[_CtxSetCipherListFn](
            handle, "SSL_CTX_set_cipher_list", path
        )
        self._ctx_get_cert = _checked[_CtxGetCertFn](handle, "SSL_CTX_get0_certificate", path)
        self._ctx_set_passphrase_cb = _checked[_CtxSetPassphraseCbFn](
            handle, "SSL_CTX_set_default_passwd_cb", path
        )
        self._ctx_set_passphrase_data = _checked[_CtxSetPassphraseDataFn](
            handle, "SSL_CTX_set_default_passwd_cb_userdata", path
        )
        self._new = _checked[_SslNewFn](handle, "SSL_new", path)
        self._free = _checked[_SslVoidFn](handle, "SSL_free", path)
        self._set_fd = _checked[_SslSetFdFn](handle, "SSL_set_fd", path)
        self._set_accept_state = _checked[_SslVoidFn](handle, "SSL_set_accept_state", path)
        self._read = _checked[_SslIoFn](handle, "SSL_read", path)
        self._write = _checked[_SslIoFn](handle, "SSL_write", path)
        self._get_error = _checked[_SslGetErrorFn](handle, "SSL_get_error", path)
        self._has_pending = _checked[_SslIntFn](handle, "SSL_has_pending", path)
        self._shutdown = _checked[_SslIntFn](handle, "SSL_shutdown", path)
        self._session_reused = _checked[_SslIntFn](handle, "SSL_session_reused", path)
        self._ssl_version = _checked[_SslIntFn](handle, "SSL_version", path)
        self._err_get = _checked[_ErrGetFn](handle, "ERR_get_error", path)
        self._err_peek = _checked[_ErrGetFn](handle, "ERR_peek_error", path)
        self._err_string = _checked[_ErrStringFn](handle, "ERR_error_string_n", path)
        self._err_clear = _checked[_ErrClearFn](handle, "ERR_clear_error", path)
        self._not_after = _checked[_X509TimeFn](handle, "X509_get0_notAfter", path)
        self._not_before = _checked[_X509TimeFn](handle, "X509_get0_notBefore", path)
        self._cmp_now = _checked[_X509CmpNowFn](handle, "X509_cmp_current_time", path)
        self._time_to_tm = _checked[_Asn1ToTmFn](handle, "ASN1_TIME_to_tm", path)
        self._subject_name = _checked[_X509TimeFn](handle, "X509_get_subject_name", path)
        self._name_oneline = _checked[_NameOnelineFn](handle, "X509_NAME_oneline", path)
        self._ctx_set_ex_data = _checked[_CtxSetExDataFn](handle, "SSL_CTX_set_ex_data", path)
        self._ctx_get_ex_data = _checked[_CtxGetExDataFn](handle, "SSL_CTX_get_ex_data", path)
        self._get_ctx = _checked[_SslNewFn](handle, "SSL_get_SSL_CTX", path)
        self._ctx_set_ticket_cb = _checked[_CtxSetTicketCbFn](
            handle, "SSL_CTX_set_tlsext_ticket_key_evp_cb", path
        )
        self._ctx_set_alpn_cb = _checked[_CtxSetAlpnFn](
            handle, "SSL_CTX_set_alpn_select_cb", path
        )
        self._alpn_selected = _checked[_AlpnSelectedFn](
            handle, "SSL_get0_alpn_selected", path
        )
        self._aes_256_cbc = _checked[_MethodFn](handle, "EVP_aes_256_cbc", path)
        self._cipher_init = _checked[_CipherInitFn](handle, "EVP_CipherInit_ex", path)
        self._mac_set_params = _checked[_MacSetParamsFn](handle, "EVP_MAC_CTX_set_params", path)
        self._rand_bytes = _checked[_RandBytesFn](handle, "RAND_priv_bytes", path)
        self._cleanse = _checked[_CleanseFn](handle, "OPENSSL_cleanse", path)

    # --- the library --------------------------------------------------------

    def version_number(self) -> Int:
        """`OpenSSL_version_num`: 0xMNN00PP0 (3.6.4 is 0x30600040)."""
        return Int(self._version_num())

    def version_text(self) -> String:
        """`OpenSSL_version(OPENSSL_VERSION)`: `OpenSSL 3.6.4 25 Aug 2026`."""
        return _from_c(self._version(c_int(0)), 256)

    def errors(self) -> String:
        """Drain OpenSSL's error queue into one line."""
        var out = String()
        var buf = List[UInt8](length=256, fill=0)
        while True:
            var code = self._err_get()
            if code == 0:
                break
            self._err_string(code, Int(buf.unsafe_ptr()), UInt(256))
            var n = 0
            while n < 256 and buf[n] != 0:
                n += 1
            if out.byte_length() > 0:
                out += "; "
            out += String(unsafe_from_utf8=Span(buf)[:n])
        _ = buf
        return out

    def first_error_is(self, lib: Int, reason: Int) -> Bool:
        """The queue's oldest error is `lib`'s `reason` (`ERR_GET_LIB`,
        `ERR_GET_REASON`): the queue left as it is. A reason means nothing
        without its library, and a system error has neither."""
        var code = Int(self._err_peek())
        if code == 0 or (code & _ERR_SYSTEM_FLAG) != 0:
            return False
        return (
            (code >> _ERR_LIB_OFFSET) & _ERR_LIB_MASK == lib
            and code & _ERR_REASON_MASK == reason
        )

    def clear_errors(self):
        self._err_clear()

    def errors_pending(self) -> Bool:
        """The thread's error queue holds anything, left as it is."""
        return self._err_peek() != 0

    # --- the context --------------------------------------------------------

    def server_context(self, cert: String, key: String, resume: Bool) raises -> Int:
        """A server `SSL_CTX` holding `cert`'s chain and `key`, or an error
        naming what is wrong: the file, a key encrypted with a passphrase
        (never asked for), the key's match, or the certificate's dates.

        TLS 1.2 and 1.3 only; TLS 1.2's suites `TLS12_CIPHERS` in the
        server's order; partial and moving writes; read-ahead; buffers
        released while idle; no renegotiation; a FIN without close_notify
        read as the peer's end, as a socket's is (the loop's half-close
        rule, SPEC A12, holds over TLS).

        `resume`: stateless session tickets, OpenSSL's default two per TLS
        1.3 handshake, under keys the caller installs
        (`tls_tickets.install_ticket_keys`). Every worker forked after this
        call and every loop thread holds the same context, so a ticket
        resumes on any of them (docs/notes/tls-in-the-loop.md). No server
        session cache either way: TLS 1.2 resumes by ticket only. Without
        `resume`, no tickets at all.
        """
        var ctx = self._ctx_new(self._tls_server_method())
        if ctx == 0:
            raise Error("SSL_CTX_new failed: " + self.errors())
        try:
            self._load(ctx, cert, key)
        except e:
            self._ctx_free(ctx)
            raise e^
        # OpenSSL refuses a client's renegotiation by default, but the
        # system's configuration applies first and may allow it
        # (`Options = ClientRenegotiation`): this option, set after it,
        # refuses it whatever that says (SPEC H12).
        var opts = (
            _SSL_OP_NO_RENEGOTIATION | _SSL_OP_IGNORE_UNEXPECTED_EOF
            | _SSL_OP_SERVER_PREFERENCE
        )
        if not resume:
            opts = opts | _SSL_OP_NO_TICKET
        _ = self._ctx_set_options(ctx, opts)
        _ = self._ctx_ctrl(ctx, c_int(_SSL_CTRL_SET_MIN_PROTO_VERSION), _TLS1_2_VERSION, 0)
        _ = self._ctx_ctrl(ctx, c_int(_SSL_CTRL_SET_SESS_CACHE_MODE), _SSL_SESS_CACHE_OFF, 0)
        _ = self._ctx_ctrl(
            ctx, c_int(_SSL_CTRL_MODE),
            _SSL_MODE_ENABLE_PARTIAL_WRITE | _SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER
            | _SSL_MODE_RELEASE_BUFFERS,
            0,
        )
        _ = self._ctx_ctrl(ctx, c_int(_SSL_CTRL_SET_READ_AHEAD), 1, 0)
        var suites = c_string(TLS12_CIPHERS)
        var suites_ok = self._ctx_set_cipher_list(ctx, Int(suites.unsafe_ptr()))
        _ = suites
        if suites_ok != 1:
            var why = self.errors()
            self._ctx_free(ctx)
            raise Error("this OpenSSL refused the TLS 1.2 suites: " + why)
        if resume:
            # What a session is bound to: a session from another context
            # with the same id would be refused.
            var sid = c_string("m0")
            _ = self._ctx_set_sid_ctx(ctx, Int(sid.unsafe_ptr()), UInt32(2))
            _ = sid
        else:
            _ = self._ctx_set_num_tickets(ctx, UInt(0))
        return ctx

    def _load(self, ctx: Int, cert: String, key: String) raises:
        # No PEM file this context reads may ask for a passphrase
        # (`_no_passphrase`), the certificate's included. `asked` is on the
        # heap and lives past the key's load, after which the context is
        # left pointing at nothing of ours; a certificate that does not
        # load raises before that, and `server_context` frees the context.
        var asked = List[Int](length=1, fill=0)
        self._ctx_set_passphrase_cb(ctx, _no_passphrase)
        self._ctx_set_passphrase_data(ctx, Int(asked.unsafe_ptr()))
        var cert_c = c_string(cert)
        var ok = self._ctx_use_chain(ctx, Int(cert_c.unsafe_ptr()))
        _ = cert_c
        if ok != 1:
            raise Error(self.chain_refusal(ctx, cert))
        var key_c = c_string(key)
        ok = self._ctx_use_key(ctx, Int(key_c.unsafe_ptr()), c_int(_SSL_FILETYPE_PEM))
        _ = key_c
        self._ctx_set_passphrase_data(ctx, 0)
        var encrypted = asked[0] != 0
        _ = asked
        if ok != 1:
            if encrypted:
                self.clear_errors()
                raise Error(
                    "the key " + key + " is encrypted with a passphrase, which the"
                    " server does not ask for: give it the key decrypted, in a file"
                    " only the server's user can read (`umask 077; openssl pkey -in "
                    + key + " -out plain-key.pem`)"
                )
            # OpenSSL checks a key against the certificate as it loads it.
            if self.first_error_is(ERR_LIB_X509, X509_R_KEY_VALUES_MISMATCH):
                self.clear_errors()
                raise Error(
                    "the key " + key + " does not match the certificate " + cert
                )
            raise Error("cannot load the key " + key + ": " + self.errors())
        if self._ctx_check_key(ctx) != 1:
            raise Error(
                "the key " + key + " does not match the certificate " + cert + ": "
                + self.errors()
            )
        var x509 = self._ctx_get_cert(ctx)
        if x509 == 0:
            raise Error("the certificate " + cert + " holds no certificate")
        if self._cmp_now(self._not_after(x509)) == -1:
            raise Error(
                "the certificate " + cert + " expired at " + self.not_after(ctx)
                + "; every client would refuse it"
            )
        if self._cmp_now(self._not_before(x509)) == 1:
            raise Error(
                "the certificate " + cert + " is not valid until "
                + self._time_text(self._not_before(x509))
            )

    def chain_refusal(self, ctx: Int, cert: String) -> String:
        """Why `ctx` did not load the chain file `cert`, from the error
        queue, which is left empty.

        The context never sets a security level, so the one in force is
        OpenSSL's configuration's, and OpenSSL's own words for what it
        refuses (`ee key too small`, `ca key too small`, `ca md too weak`)
        name neither the level nor what it needs. Apart from `_load` so a
        test can hand it the digest's error, which newer libraries never
        raise.
        """
        var level = Int(self._ctx_security_level(ctx))
        var what: String
        if self.first_error_is(ERR_LIB_SSL, SSL_R_EE_KEY_TOO_SMALL):
            what = (
                "the certificate " + cert + " has a key too small for this"
                " OpenSSL's security level " + security_level_needs(level)
                + ": reissue it with a larger key"
            )
        elif self.first_error_is(ERR_LIB_SSL, SSL_R_CA_KEY_TOO_SMALL):
            what = (
                "a CA certificate in the chain " + cert + " has a key too small for"
                " this OpenSSL's security level " + security_level_needs(level)
                + ": have the certificate issued by a CA with a larger key"
            )
        elif self.first_error_is(ERR_LIB_SSL, SSL_R_CA_MD_TOO_WEAK):
            # The server's certificate is in the context before the chain's
            # are read, so one there means the refused one came after it.
            var whose = String("the certificate ")
            if self._ctx_get_cert(ctx) != 0:
                whose = String("a CA certificate in the chain ")
            what = (
                whose + cert + " is signed with a digest too weak for this OpenSSL's"
                " security level " + security_level_needs_digest(level)
                + ": have it reissued with a stronger one"
            )
        else:
            return "cannot load the certificate " + cert + ": " + self.errors()
        self.clear_errors()
        return (
            what + " (the level is set by OpenSSL's configuration, OPENSSL_CONF or"
            " its openssl.cnf)"
        )

    def free_context(self, ctx: Int):
        self._ctx_free(ctx)

    def subject(self, ctx: Int) -> String:
        """The certificate's subject, OpenSSL's one-line form
        (`/CN=localhost`)."""
        var x509 = self._ctx_get_cert(ctx)
        if x509 == 0:
            return String("")
        var buf = List[UInt8](length=512, fill=0)
        _ = self._name_oneline(self._subject_name(x509), Int(buf.unsafe_ptr()), c_int(512))
        var out = _from_c(Int(buf.unsafe_ptr()), 512)
        _ = buf
        return out^

    def not_after(self, ctx: Int) -> String:
        """When the certificate expires, as `2027-03-14T12:00:00Z`."""
        var x509 = self._ctx_get_cert(ctx)
        if x509 == 0:
            return String("")
        return self._time_text(self._not_after(x509))

    def _time_text(self, asn1_time: Int) -> String:
        # `struct tm` opens with nine `int`s on every platform; 64 bytes
        # covers the fields glibc and macOS add after them.
        var tm = List[c_int](length=16, fill=0)
        if self._time_to_tm(asn1_time, Int(tm.unsafe_ptr())) != 1:
            _ = tm
            return String("(unreadable)")
        var year = Int(tm[5]) + 1900
        var out = String(year) + "-" + _two(Int(tm[4]) + 1) + "-" + _two(Int(tm[3]))
        out += "T" + _two(Int(tm[2])) + ":" + _two(Int(tm[1])) + ":" + _two(Int(tm[0])) + "Z"
        _ = tm
        return out^

    # --- the ticket keys (`tls_tickets.mojo`) --------------------------------

    def set_ticket_callback(self, ctx: Int, callback: TicketKeyFn, state: Int) -> Bool:
        """Have `ctx` ask `callback` for its ticket keys, `state` being what
        `ticket_state` then finds from any `SSL` made from it. The slot is
        the context's `app_data` (index 0), which nothing else here uses."""
        return (
            self._ctx_set_ex_data(ctx, c_int(0), state) == 1
            and self._ctx_set_ticket_cb(ctx, callback) == 1
        )

    def set_alpn_callback(self, ctx: Int, callback: AlpnFn):
        self._ctx_set_alpn_cb(ctx, callback, 0)

    def alpn_is_h2(self, ssl: Int) -> Bool:
        """The handshake settled on HTTP/2."""
        var got: List[Int] = [0, 0]
        var at = Int(got.unsafe_ptr())
        self._alpn_selected(ssl, at, at + 8)
        var name = got[0]
        var n = got[1] & 0xFFFF_FFFF
        if name == 0 or n != 2:
            return False
        var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=name)
        return p[] == 0x68 and p.unsafe_offset(1)[] == 0x32

    def ticket_state(self, ssl: Int) -> Int:
        return self._ctx_get_ex_data(self._get_ctx(ssl), c_int(0))

    def is_tls13(self, ssl: Int) -> Bool:
        """The handshake settled on TLS 1.3, known by the time OpenSSL asks
        for a ticket's key."""
        return self._ssl_version(ssl) == _TLS1_3_VERSION

    def random(self, to: Int, n: Int) -> Bool:
        """`n` bytes at `to` from OpenSSL's generator for secrets, which
        reseeds itself after a fork."""
        return self._rand_bytes(to, c_int(n)) == 1

    def cleanse(self, at: Int, n: Int):
        """Zero `n` bytes at `at`, in a way no compiler drops."""
        self._cleanse(at, UInt(n))

    def cipher_init(self, cipher_ctx: Int, key: Int, iv: Int, seal: Bool) -> Bool:
        """AES-256-CBC under the 32 bytes at `key`, to seal or to open."""
        return self._cipher_init(
            cipher_ctx, self._aes_256_cbc(), 0, key, iv, c_int(1 if seal else 0)
        ) == 1

    def mac_init(self, mac_ctx: Int, key: Int, key_len: Int) -> Bool:
        """Set the HMAC OpenSSL made for a ticket to SHA-256 under the bytes
        at `key`: an `OSSL_PARAM` list, five words an entry, zeros last."""
        var digest_name = StaticString("digest\0")
        var digest = StaticString("SHA256\0")
        var key_name = StaticString("key\0")
        var params = List[Int](length=15, fill=0)
        params[0] = Int(digest_name.unsafe_ptr())
        params[1] = _OSSL_PARAM_UTF8_STRING
        params[2] = Int(digest.unsafe_ptr())
        params[3] = 6
        params[4] = _OSSL_PARAM_UNMODIFIED
        params[5] = Int(key_name.unsafe_ptr())
        params[6] = _OSSL_PARAM_OCTET_STRING
        params[7] = key
        params[8] = key_len
        params[9] = _OSSL_PARAM_UNMODIFIED
        var ok = self._mac_set_params(mac_ctx, Int(params.unsafe_ptr())) == 1
        _ = params
        return ok

    # --- a connection -------------------------------------------------------

    def new(self, ctx: Int) -> Int:
        return self._new(ctx)

    def free(self, ssl: Int):
        self._free(ssl)

    def set_fd(self, ssl: Int, fd: Int) -> Bool:
        return self._set_fd(ssl, c_int(fd)) == 1

    def set_accept_state(self, ssl: Int):
        self._set_accept_state(ssl)

    def read(self, ssl: Int, buf: Int, n: Int) -> Int:
        return Int(self._read(ssl, buf, c_int(n)))

    def write(self, ssl: Int, buf: Int, n: Int) -> Int:
        return Int(self._write(ssl, buf, c_int(n)))

    def get_error(self, ssl: Int, ret: Int) -> Int:
        return Int(self._get_error(ssl, c_int(ret)))

    def has_pending(self, ssl: Int) -> Bool:
        return self._has_pending(ssl) != 0

    def shutdown(self, ssl: Int) -> Int:
        return Int(self._shutdown(ssl))

    def session_reused(self, ssl: Int) -> Bool:
        """The handshake resumed a session (a ticket was accepted)."""
        return self._session_reused(ssl) == 1


def _two(n: Int) -> String:
    return ("0" if n < 10 else "") + String(n)


struct OpenSslLibrary(Movable):
    """An open libssl: the handle, which file it is, and every entry point.

    One struct on purpose, the module docstring's first rule: the table
    lives and moves with the handle it was loaded from.
    """

    var _lib: OwnedDLHandle
    """First field, and the reason this struct exists."""

    var path: String
    """Which file was opened, reported and never guessed at."""

    var fns: OpenSslFns

    def __init__(out self, var handle: OwnedDLHandle, var path: String, fns: OpenSslFns):
        self.fns = fns
        self.path = path^
        # Last, so the handle's own last mention is after every load.
        self._lib = handle^


def open_openssl(candidates: List[String]) raises -> OpenSslLibrary:
    """Open the first candidate that opens, and check it is an OpenSSL the
    server can use.

    The first candidate that opens is the answer or the error: a library
    that opens and is refused is reported, never passed over for the next.
    Publishes nothing: `openssl_library` is what keeps one.
    """
    var tried = List[String]()
    for candidate in candidates:
        var handle: OwnedDLHandle
        try:
            handle = OwnedDLHandle(candidate, _open_flags())
        except:
            tried.append(candidate)
            continue
        var fns = OpenSslFns(handle, candidate)
        check_floor(fns.version_number(), fns.version_text(), candidate)
        return OpenSslLibrary(handle^, candidate, fns)

    var names = String("")
    for i in range(len(tried)):
        names += (", " if i else "") + tried[i]
    raise Error(
        "OpenSSL could not be opened. Install " + _install_hint()
        + ", or set M0_LIBSSL to its libssl. Tried: " + names
    )


def _install_hint() -> String:
    """What to install so the search path finds a libssl, for the refusal."""
    comptime if CompilationTarget.is_macos():
        return "Homebrew's (brew install openssl@3)"
    else:
        return "the system's OpenSSL 3 (libssl.so.3)"


def check_floor(have: Int, text: String, path: String) raises:
    """Refuse an OpenSSL older than `OPENSSL_MIN_VERSION`, naming it and
    where it was found. Apart from `open_openssl` so a test can hand it an
    older library's number: no runner carries a 1.1 libssl to open."""
    if have < OPENSSL_MIN_VERSION:
        raise Error(
            "the OpenSSL at " + path + " is " + text
            + ", older than the 3.0 the server requires"
        )


@no_inline
def _library_slot() -> Pointer[Int, MutUntrackedOrigin]:
    """Return the word holding the address of the process's
    `OpenSslLibrary`, 0 until the first TLS context.

    `@no_inline` IS LOAD-BEARING: `pop.global_alloc` is `Pure`, so an
    inlined copy of this accessor would make a word of its own (m0-http's
    `src/global_slot.mojo` holds the measurement), and every copy would open
    the library again.
    """
    return {
        kgen_pointer = __mlir_op.`pop.global_alloc`[
            name = _get_kgen_string["m0_http_openssl_library"](),
            count = Int(1).__mlir_index__(),
            _type = Pointer[Int, MutUntrackedOrigin]._mlir_kgen_pointer_type,
            alignment = Int(8).__mlir_index__(),
        ]()
    }


def opened_library() -> Int:
    """The address of the process's `OpenSslLibrary`, 0 before the first
    context: for a callback, which cannot raise and runs only once there
    is one."""
    return Int(Pointer[Atomic[Int64], MutUntrackedOrigin](
        unsafe_from_address=Int(_library_slot())
    )[].load())


def openssl_library() raises -> OpenSslFns:
    """The process's OpenSSL table, opening the library on first use.

    Published by compare-and-swap, as `zstd_library` is. The winner's
    record is never freed and its handle never closed.
    """
    var word = Pointer[Atomic[Int64], MutUntrackedOrigin](
        unsafe_from_address=Int(_library_slot())
    )
    var current = Int(word[].load())
    if current == 0:
        var record = unsafe_alloc[OpenSslLibrary](count=1)
        record.unsafe_write(open_openssl(openssl_candidates()))
        var expected = Int64(0)
        if word[].compare_exchange(expected, Int64(Int(record))):
            current = Int(record)
        else:
            _ = record.unsafe_take_pointee()
            record.unsafe_free()
            current = Int(expected)
    return Pointer[OpenSslLibrary, MutUntrackedOrigin](unsafe_from_address=current)[].fns


def openssl_path() -> String:
    """Which libssl the process opened; empty before the first context."""
    var word = Pointer[Atomic[Int64], MutUntrackedOrigin](
        unsafe_from_address=Int(_library_slot())
    )
    var current = Int(word[].load())
    if current == 0:
        return String("")
    return Pointer[OpenSslLibrary, MutUntrackedOrigin](unsafe_from_address=current)[].path
