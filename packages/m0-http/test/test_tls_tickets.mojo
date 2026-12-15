"""The session-ticket keys and their rotation (SPEC H11), without a
handshake: the clock is an argument, so twelve hours is a number."""

from std.ffi import c_int
from std.memory import Pointer
from std.os import setenv, unsetenv
from std.sys import size_of
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from std.time import perf_counter_ns

from m0_server.c.openssl import openssl_library
from m0_server.c.process import exit_code, fork, process_exit, waitpid_blocking
from m0_server.tls_tickets import (
    AES_KEY_SIZE, KeysPtr, MAC_KEY_SIZE, TICKET_EPOCH_S, TICKET_KEY_SIZE,
    TICKET_NAME_AT, TicketKeys, _lock, _unlock, new_ticket_keys, open_key,
    seal_key, ticket_epoch_from_env,
)
from src.threads import BLK_STATUS, BLK_USER, STATUS_OK, ThreadBlock, ThreadSet

comptime S = 1_000_000_000


def _new() raises -> KeysPtr:
    """A record whose epoch is 10 s, started at 0."""
    return new_ticket_keys(openssl_library(), 10, 0)


def _sealed(keys: KeysPtr, at_s: Int) raises -> List[UInt8]:
    """The key a ticket sealed at `at_s` seconds is sealed under."""
    var out = List[UInt8](length=TICKET_KEY_SIZE, fill=0)
    assert_true(seal_key(openssl_library(), keys, at_s * S, Int(out.unsafe_ptr())))
    return out^


def _opened(keys: KeysPtr, at_s: Int, sealed: List[UInt8]) raises -> Int:
    """`open_key`'s answer for a ticket sealed under `sealed`, checking that
    an answer hands back that same key."""
    var out = List[UInt8](length=TICKET_KEY_SIZE, fill=0)
    var name = Int(sealed.unsafe_ptr()) + TICKET_NAME_AT
    var got = open_key(openssl_library(), keys, at_s * S, name, Int(out.unsafe_ptr()))
    if got != 0:
        assert_true(out == sealed, "the key returned is not the one that sealed")
    _ = sealed
    return got


def _holds(keys: KeysPtr, bytes: Span[UInt8, _]) -> Bool:
    """`bytes` appear anywhere in the record."""
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(keys))
    for at in range(size_of[TicketKeys]() - len(bytes) + 1):
        var i = 0
        while i < len(bytes) and p[unsafe_offset=at + i] == bytes[i]:
            i += 1
        if i == len(bytes):
            return True
    return False


def _holds_a_key(keys: KeysPtr, sealed: List[UInt8]) -> Bool:
    """Either secret part of `sealed` is in the record."""
    return _holds(keys, Span(sealed)[:MAC_KEY_SIZE]) or _holds(
        keys, Span(sealed)[MAC_KEY_SIZE : MAC_KEY_SIZE + AES_KEY_SIZE]
    )


def test_a_ticket_opens_in_its_epoch_and_the_next_and_not_after() raises:
    """One epoch to seal in, one more to open in: 1, then 2, then nothing.

    covers: H11
    """
    var keys = _new()
    var first = _sealed(keys, 0)
    assert_equal(_opened(keys, 9, first), 1)
    assert_equal(_opened(keys, 10, first), 2)
    assert_equal(_opened(keys, 19, first), 2)
    assert_equal(_opened(keys, 20, first), 0)


def test_an_epoch_nobody_connected_in_ends_the_key_before_it() raises:
    """Sealed in the first epoch and next asked for in the third: the key is
    two epochs old, though only one turn was made.

    covers: H11
    """
    var keys = _new()
    var first = _sealed(keys, 0)
    assert_equal(_opened(keys, 20, first), 0)
    assert_false(_holds_a_key(keys, first), "a key two epochs old is still held")


def test_every_part_of_the_key_is_drawn_again() raises:
    """The MAC key, the AES key and the name all turn over.

    covers: H11
    """
    var keys = _new()
    var one = _sealed(keys, 0)
    var two = _sealed(keys, 10)
    assert_false(Span(one)[:MAC_KEY_SIZE] == Span(two)[:MAC_KEY_SIZE], "the MAC key did not turn over")
    assert_false(
        Span(one)[MAC_KEY_SIZE:TICKET_NAME_AT] == Span(two)[MAC_KEY_SIZE:TICKET_NAME_AT],
        "the AES key did not turn over",
    )
    assert_false(Span(one)[TICKET_NAME_AT:] == Span(two)[TICKET_NAME_AT:], "the name did not turn over")


def test_a_forked_workers_turn_is_the_supervisors_too() raises:
    """Two processes, one record. The worker turns it twice; the parent,
    which seals and opens nothing, then holds neither the key it forked
    with nor a key of its own.

    covers: H11
    """
    var keys = _new()
    var first = _sealed(keys, 0)
    var pid = fork()
    if pid == 0:
        try:
            _ = _sealed(keys, 10)
            _ = _sealed(keys, 20)
            process_exit(0)
        except:
            process_exit(1)
    assert_equal(exit_code(waitpid_blocking(Int(pid))[1]), 0)
    assert_equal(keys[].epoch, 2)
    assert_false(_holds_a_key(keys, first), "the parent kept the key it forked with")


def test_a_clock_that_reads_earlier_turns_nothing_back() raises:
    """A reading from before the last turn leaves the epoch where it is.

    covers: H11
    """
    var keys = _new()
    var ticket = _sealed(keys, 25)
    assert_equal(_opened(keys, 5, ticket), 1)
    assert_equal(keys[].epoch, 2)


def test_a_name_nobody_gave_opens_nothing() raises:
    """Zeros name no key, in the first epoch too, where the last epoch's is
    zeros.

    covers: H11
    """
    var keys = _new()
    var zeros = List[UInt8](length=TICKET_KEY_SIZE, fill=0)
    assert_equal(_opened(keys, 0, zeros), 0)
    assert_equal(_opened(keys, 15, zeros), 0)


def test_a_lock_held_for_a_moment_costs_a_ticket_and_not_a_wait() raises:
    """Another process has the record: no key to seal with or to open with,
    said at once, and the lock left with its holder.

    covers: H11
    """
    var keys = _new()
    var ticket = _sealed(keys, 0)
    # A minute ahead, so that no stall of this process makes it look
    # abandoned.
    var asked = perf_counter_ns()
    var taken = Int64(asked) + 60 * S
    keys[].held_since_ns = taken
    var out = List[UInt8](length=TICKET_KEY_SIZE, fill=0)
    assert_false(seal_key(openssl_library(), keys, 0, Int(out.unsafe_ptr())))
    _ = out
    assert_equal(_opened(keys, 0, ticket), 0)
    assert_true(perf_counter_ns() - asked < 2 * S, "a held lock was waited out")
    assert_equal(keys[].held_since_ns, taken)


def test_a_lock_its_holder_died_with_is_taken_and_the_keys_drawn_again() raises:
    """Held for two seconds: taken over, and since the holder may have died
    half way through a turn, neither key it left is trusted.

    covers: H11
    """
    var keys = _new()
    var old = _sealed(keys, 0)
    var last = _sealed(keys, 10)
    keys[].held_since_ns = Int64(perf_counter_ns()) - 2 * S
    var fresh = _sealed(keys, 11)
    assert_equal(keys[].held_since_ns, 0)
    assert_equal(_opened(keys, 11, fresh), 1)
    assert_equal(_opened(keys, 11, last), 0)
    assert_equal(_opened(keys, 11, old), 0)


def test_a_holder_whose_lock_was_taken_does_not_release_the_taker() raises:
    """Stopped for two seconds inside the lock, then running again: what it
    gives back is its own hold, which is gone, and not the taker's.

    covers: H11
    """
    var keys = _new()
    var stopped = _lock(keys) - 2 * S
    keys[].held_since_ns = Int64(stopped)
    var taker = _lock(keys)
    assert_true(taker > stopped)
    _unlock(keys, stopped)
    assert_equal(Int(keys[].held_since_ns), taker)
    _unlock(keys, taker)
    assert_equal(keys[].held_since_ns, 0)


comptime ROUNDS = 20000
comptime BLK_TORN = 10
comptime BLK_CHECKED = 11
"""Spare slots of a `ThreadBlock`: keys that came back in two versions, and
how many were asked for twice."""


def _sealing_body(arg: Int) -> Int:
    """A loop on a thread: take the key to seal with, then ask for it again
    by the name it came with. The two must be the same key."""
    var block = ThreadBlock(arg)
    var keys = KeysPtr(unsafe_from_address=block.get(BLK_USER))
    var a = List[UInt8](length=TICKET_KEY_SIZE, fill=0)
    var b = List[UInt8](length=TICKET_KEY_SIZE, fill=0)
    var torn = 0
    var checked = 0
    try:
        var lib = openssl_library()
        for now in range(ROUNDS):
            if not seal_key(lib, keys, now, Int(a.unsafe_ptr())):
                continue
            var name = Int(a.unsafe_ptr()) + TICKET_NAME_AT
            if open_key(lib, keys, now, name, Int(b.unsafe_ptr())) != 0:
                checked += 1
                if a != b:
                    torn += 1
    except:
        return 1
    block.set(BLK_TORN, torn)
    block.set(BLK_CHECKED, checked)
    block.set(BLK_STATUS, STATUS_OK)
    return 0


def test_two_loops_never_take_a_key_half_turned() raises:
    """Two threads on one record, as under `M0_THREADS=2`, turning it at
    every call: each key taken is one epoch's, whole.

    covers: H11
    """
    var keys = _new()
    keys[].period_ns = 1
    var threads = ThreadSet(2)
    var body = _sealing_body
    for i in range(2):
        threads.block(i).set(BLK_USER, Int(keys))
        threads.spawn(i, Pointer(to=body).unsafe_bitcast[Int]()[])
    threads.join_all()
    assert_true(threads.all_ok())
    for i in range(2):
        assert_equal(threads.block(i).get(BLK_TORN), 0, "keys taken half turned")
        # The sibling turning twice in between is a key no longer there.
        assert_true(threads.block(i).get(BLK_CHECKED) > ROUNDS // 10, "too few keys were asked for twice")


def test_the_epoch_is_twelve_hours_and_the_knob_only_shortens_it() raises:
    """What is not a whole number of seconds up to that is the default, not
    a key that never turns: the last of these overflows in nanoseconds.

    covers: H11
    """
    assert_equal(TICKET_EPOCH_S, 43200)
    _ = unsetenv("M0_TLS_TICKET_EPOCH_S")
    assert_equal(ticket_epoch_from_env(), TICKET_EPOCH_S)
    _ = setenv("M0_TLS_TICKET_EPOCH_S", "2")
    assert_equal(ticket_epoch_from_env(), 2)
    for bad in [String("0"), String("-5"), String("soon"), String("43201"), String("9300000000")]:
        _ = setenv("M0_TLS_TICKET_EPOCH_S", bad)
        assert_equal(ticket_epoch_from_env(), TICKET_EPOCH_S)
    _ = unsetenv("M0_TLS_TICKET_EPOCH_S")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
