"""The keys a session ticket is sealed under, and their rotation (SPEC H11;
docs/notes/tls-in-the-loop.md, "The ticket key turns over").

A stateless ticket is the session itself, sealed under a key only the
server holds. Left to itself OpenSSL draws that key once, when the context
is made, so it lives as long as the server, and whoever copies it opens
every ticket the server ever sealed. Here a key seals tickets for one
epoch (`TICKET_EPOCH_S`), opens them for one more, and is overwritten.

**One record for the whole server, in a page shared across the fork.** Every
worker forked after the context was made, and every loop on a thread, reads
the same two keys, so a ticket resumes wherever it is shown; and whichever
of them seals or opens the first ticket of an epoch draws the new key for
all. No process keeps a copy: not a worker that has been idle for a day,
and not the supervisor, which serves nobody and would never turn one. So
the keys of an epoch two turns gone are nowhere. A key per process, worked
out by each from a secret copied at the fork, agrees as well and cannot say
that: the supervisor holds the first secret for as long as it runs.

Turned over inside a handshake, not by a timer, so a server nobody connects
to keeps its last keys until somebody does.

**A process that dies holding the lock does not hold up the rest.** The lock
is the time it was taken. A loop that finds it held waits `_WAIT_NS` at
most and then does without: no ticket is sealed, or the one shown is not
opened, and the client gets a full handshake. One held for
`_ABANDONED_NS` is taken from its holder, and both keys are drawn again,
since it may have died half way through writing them. One that was only
stopped, and goes on writing, can leave a key part one draw and part
another: random bytes still, under which a ticket may not open.

The record is reached through the context and never freed.
"""

from std.atomic import Atomic
from std.ffi import c_int
from std.memory import Pointer
from std.os import getenv
from std.sys import size_of
from std.time import perf_counter_ns

from m0_server.c.openssl import (
    AES_BLOCK_SIZE, OpenSslFns, OpenSslLibrary, opened_library,
)
from m0_server.c.process import map_shared_anonymous
from m0_server.offload_wire import _sched_yield


comptime TICKET_EPOCH_S = 12 * 60 * 60
"""How long one key seals tickets. Each opens them for as long again, so a
key outlives every ticket it sealed: OpenSSL promises one for 7200 s."""

comptime TICKET_NAME_SIZE = 16
"""OpenSSL's: the bytes ahead of a ticket that say which key sealed it."""

comptime MAC_KEY_SIZE = 32
comptime AES_KEY_SIZE = 32
comptime TICKET_KEY_SIZE = MAC_KEY_SIZE + AES_KEY_SIZE + TICKET_NAME_SIZE
"""One epoch's key, as the record holds it: a key for HMAC-SHA256, one for
AES-256-CBC, and the name."""
comptime _AES_AT = MAC_KEY_SIZE
comptime TICKET_NAME_AT = MAC_KEY_SIZE + AES_KEY_SIZE

comptime _WAIT_NS = 2_000_000
"""The lock is held for a copy of 80 bytes, or for drawing as many once an
epoch: 2 ms is a holder that was scheduled out, or is gone. The gates that
want every ticket resumed rest on that being rare."""
comptime _ABANDONED_NS = 1_000_000_000


def ticket_epoch_from_env() -> Int:
    """`M0_TLS_TICKET_EPOCH_S`, the epoch in seconds: the gate's knob, so a
    turn fits in a smoke. It only shortens: anything but a whole number from
    1 to the default is the default."""
    try:
        var s = Int(getenv("M0_TLS_TICKET_EPOCH_S", "").strip())
        return s if 0 < s <= TICKET_EPOCH_S else TICKET_EPOCH_S
    except:
        return TICKET_EPOCH_S


struct TicketKeys(Movable):
    """The record in the shared page. Read and written only through its
    address and under its lock: another process may be at it."""

    var held_since_ns: Int64
    """The lock: 0, or the clock when it was taken. Read and written only
    as an atomic."""
    var period_ns: Int
    var started_ns: Int
    var epoch: Int
    var has_previous: Bool
    """`previous` is the last epoch's key. False in the first epoch and
    after an epoch nobody connected in."""
    var current: Array[UInt8, TICKET_KEY_SIZE]
    var previous: Array[UInt8, TICKET_KEY_SIZE]

    def __init__(out self, period_s: Int, started_ns: Int):
        self.held_since_ns = 0
        self.period_ns = period_s * 1_000_000_000
        self.started_ns = started_ns
        self.epoch = -1
        self.has_previous = False
        self.current = Array[UInt8, TICKET_KEY_SIZE](fill=0)
        self.previous = Array[UInt8, TICKET_KEY_SIZE](fill=0)


comptime KeysPtr = Pointer[TicketKeys, MutUntrackedOrigin]


def seal_key(lib: OpenSslFns, keys: KeysPtr, now_ns: Int, to: Int) -> Bool:
    """This epoch's key, copied to the `TICKET_KEY_SIZE` bytes at `to`.
    False when there is none to be had, and then no ticket is sealed."""
    var held = _lock(keys)
    if held == 0:
        return False
    var ok = _turn_to(lib, keys, now_ns)
    if ok:
        _copy(_address(keys[].current), to, TICKET_KEY_SIZE)
    _unlock(keys, held)
    return ok


def open_key(lib: OpenSslFns, keys: KeysPtr, now_ns: Int, name: Int, to: Int) -> Int:
    """The key that sealed a ticket named by the 16 bytes at `name`, copied
    to `to`: 1 for this epoch's, 2 for the last one's (the client is then
    owed a ticket under this epoch's), 0 for any other, which is a full
    handshake and not an error."""
    var held = _lock(keys)
    if held == 0:
        return 0
    var found = 0
    if _turn_to(lib, keys, now_ns):
        if _same(_address(keys[].current) + TICKET_NAME_AT, name):
            found = 1
            _copy(_address(keys[].current), to, TICKET_KEY_SIZE)
        elif keys[].has_previous and _same(
            _address(keys[].previous) + TICKET_NAME_AT, name
        ):
            found = 2
            _copy(_address(keys[].previous), to, TICKET_KEY_SIZE)
    _unlock(keys, held)
    return found


def new_ticket_keys(lib: OpenSslFns, period_s: Int, now_ns: Int) raises -> KeysPtr:
    """A record in its first epoch, in a page of its own that every process
    forked after this shares."""
    var keys = KeysPtr(unsafe_from_address=map_shared_anonymous(size_of[TicketKeys]()))
    keys.unsafe_write(TicketKeys(period_s, now_ns))
    if not _turn_to(lib, keys, now_ns):
        raise Error("OpenSSL gave no key for session tickets: " + lib.errors())
    return keys


def install_ticket_keys(lib: OpenSslFns, ctx: Int, period_s: Int) raises:
    """Seal `ctx`'s tickets under keys that turn over every `period_s`.
    Called once for a context, before the fork."""
    var keys = new_ticket_keys(lib, period_s, Int(perf_counter_ns()))
    if not lib.set_ticket_callback(ctx, _ticket_key, Int(keys)):
        raise Error("OpenSSL took no session-ticket callback: " + lib.errors())


def _ticket_key(
    ssl: Int, name: Int, iv: Int, cipher_ctx: Int, mac_ctx: Int, seal: c_int
) abi("C") -> c_int:
    """OpenSSL's callback, on the loop's thread inside a handshake. Sealing:
    1 with `name`, `iv` and both contexts set, or 0 for no ticket. Opening:
    `open_key`'s answer, where 2 has OpenSSL send the client a new ticket
    and 1 has it send none. Never an error, which would end the handshake:
    a client that cannot resume is served by a full one.

    On TLS 1.3 a ticket that opens is always a 2, which is OpenSSL's own
    rule for the key it draws itself: a client uses each ticket once, so one
    resumed without a new ticket makes a full handshake next time, and
    resumes every second connection."""
    var library = opened_library()
    if library == 0:
        return 0
    ref lib = Pointer[OpenSslLibrary, MutUntrackedOrigin](
        unsafe_from_address=library
    )[].fns
    var state = lib.ticket_state(ssl)
    if state == 0:
        return 0
    var keys = KeysPtr(unsafe_from_address=state)
    var mine = List[UInt8](length=TICKET_KEY_SIZE, fill=0)
    var at = Int(mine.unsafe_ptr())
    var now = Int(perf_counter_ns())
    var answer = 0
    if seal == 1:
        if seal_key(lib, keys, now, at) and lib.random(iv, AES_BLOCK_SIZE):
            _copy(at + TICKET_NAME_AT, name, TICKET_NAME_SIZE)
            answer = 1
    else:
        answer = open_key(lib, keys, now, name, at)
        if answer == 1 and lib.is_tls13(ssl):
            answer = 2
    if answer != 0 and not (
        lib.cipher_init(cipher_ctx, at + _AES_AT, iv, seal == 1)
        and lib.mac_init(mac_ctx, at, MAC_KEY_SIZE)
    ):
        answer = 0
    lib.cleanse(at, TICKET_KEY_SIZE)
    _ = mine
    return c_int(answer)


def _turn_to(lib: OpenSslFns, keys: KeysPtr, now_ns: Int) -> Bool:
    """Bring the record to the epoch `now_ns` is in, under the lock: this
    epoch's key becomes the last one's, and a new one is drawn over it. A
    clock that reads earlier than the last call's turns nothing back. False
    when OpenSSL gives no random bytes, the record then as it was."""
    ref k = keys[]
    var due = (now_ns - k.started_ns) // k.period_ns
    if due <= k.epoch:
        return True
    var aside = List[UInt8](length=TICKET_KEY_SIZE, fill=0)
    var fresh = Int(aside.unsafe_ptr())
    var ok = lib.random(fresh, TICKET_KEY_SIZE)
    if ok:
        # After an epoch nobody connected in, `current` is two epochs old.
        k.has_previous = k.epoch >= 0 and due == k.epoch + 1
        if k.has_previous:
            _copy(_address(k.current), _address(k.previous), TICKET_KEY_SIZE)
        else:
            lib.cleanse(_address(k.previous), TICKET_KEY_SIZE)
        _copy(fresh, _address(k.current), TICKET_KEY_SIZE)
        k.epoch = due
    lib.cleanse(fresh, TICKET_KEY_SIZE)
    _ = aside
    return ok


def _held_since(keys: KeysPtr) -> Pointer[Atomic[Int64], MutUntrackedOrigin]:
    return Pointer[Atomic[Int64], MutUntrackedOrigin](
        unsafe_from_address=_address(keys[].held_since_ns)
    )


def _lock(keys: KeysPtr) -> Int:
    """What to hand `_unlock`, or 0 when the lock was not to be had."""
    var word = _held_since(keys)
    var started = Int(perf_counter_ns())
    var now = started
    while now - started <= _WAIT_NS:
        var holder = Int64(0)
        if word[].compare_exchange(holder, Int64(now)):
            return now
        # `holder` now says when it was taken; the same moment, from two
        # processes that both found it old, is one process's to take.
        if holder != 0 and now - Int(holder) >= _ABANDONED_NS:
            if word[].compare_exchange(holder, Int64(now)):
                # Every key in the record is suspect: forget them, and the
                # turn its caller takes next draws one for this epoch.
                keys[].has_previous = False
                keys[].epoch = -1
                return now
        _sched_yield()
        now = Int(perf_counter_ns())
    return 0


def _unlock(keys: KeysPtr, held: Int):
    """Give back the lock taken at `held`, unless it was taken away since."""
    var mine = Int64(held)
    _ = _held_since(keys)[].compare_exchange(mine, Int64(0))


def _address[T: AnyType, //](ref value: T) -> Int:
    return Int(Pointer(to=value))


def _copy(source: Int, to: Int, n: Int):
    var a = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=source)
    var b = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=to)
    for i in range(n):
        b[unsafe_offset=i] = a[unsafe_offset=i]


def _same(a: Int, b: Int) -> Bool:
    """Two ticket names. A name is public, so the first difference ends it."""
    var x = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=a)
    var y = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=b)
    for i in range(TICKET_NAME_SIZE):
        if x[unsafe_offset=i] != y[unsafe_offset=i]:
            return False
    return True
