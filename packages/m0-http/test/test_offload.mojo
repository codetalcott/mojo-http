"""The `--blocking-threads` work queue, exercised without any threads.

Every handoff `offload.mojo` performs is a socketpair round trip, and a
socketpair does not care whether its two ends are on different threads. So the
whole protocol — park, submit, receive, take, respond, complete, drain — runs
here on one thread, where a failure is a failed assertion rather than a hang.
What is NOT covered here is the concurrency itself; that is what
`poe smoke-blocking-threads` measures against a live server.
"""

from std.collections import Optional
from std.ffi import c_int, external_call
from std.os import setenv
from std.sys.info import CompilationTarget
from std.testing import assert_equal, assert_false, assert_true, TestSuite
from std.time import perf_counter_ns, sleep

from m0_server.c.fd import Fd
from m0_server.http import HTTPResponse, OK
from m0_server.http.request import HTTPRequest
from m0_server.c.platform import MSG_DONTWAIT, PlatformBackend
from m0_server.c.socket import close, recv
from m0_server.event_loop import _wait_for_events
from m0_server.event_loop_backend import EventLoopBackend
from m0_server.loop.offload import _admit_waiting, _hold_unsent, _service_completions
from m0_server.loop.state import LoopState
from m0_server.service import HTTPService
from m0_server.offload import (
    JOB_STOP, JOB_REQUEST, JOB_NONE, JOB_WS_MESSAGE,
    LaneWatch, OffloadPool, OffloadLoopState, OFFLOAD_MAX_INFLIGHT, NO_ENTRY, STREAM_GEN_NONE,
    EXECUTOR_MAX_INFLIGHT, executor_inflight, SUBMIT_RETRY_FIRST_NS, SUBMIT_RETRY_MAX_NS,
    make_stream_ack_pair, drain_ack_fd, stream_gen_seed,
    COMPLETE_BATCH_MAX, SUBMIT_BATCH_MAX, TAG_JOB_BATCH, POOL_SPIN_NS,
    POOL_FREE_WAKE_AGE_NS, POOL_WAKE_WAIT_MS, _WAKE_MAX_LANES,
    WS_DATAGRAM_MAX, ws_message_room, match_path_prefix,
    send_bounded, append_i64_le, read_i64_le, ACK_BYTES, ACK_DISCONNECT,
    encode_ack, decode_ack,
)
from m0_server.ring import atomic_at
from m0_server.server_config import ServerConfig
from m0_server.uri import URI

from src.threads import (
    ThreadSet, ThreadBlock, BLK_USER, BLK_STATUS, BLK_LANE, STATUS_OK,
)
from test.support import _stream_pair


def _read_ack(fd: Int) raises -> Tuple[Int, Int]:
    """One ack datagram off an ack pair's read end, through the codec's
    own reader (`decode_ack`)."""
    var buf = List[UInt8](capacity=ACK_BYTES)
    for _ in range(ACK_BYTES):
        buf.append(0)
    var n = recv(Fd(c_int(fd)), Span(buf), 0)
    assert_equal(Int(n), ACK_BYTES)
    return decode_ack(Span(buf))


def _job_buffer() -> List[UInt8]:
    """A pool thread's receive buffer: one per thread, reused for its life."""
    var buf = List[UInt8](capacity=4096)
    for _ in range(4096):
        buf.append(0)
    return buf^


def _next_slot(mut pool: OffloadPool, lane: Int = 0) raises -> Int:
    """`next_job` as the pool body reads it: the slot, or -1 for the pill.

    The channel carries inbound WebSocket messages too now, so `next_job`
    answers with a `PoolJob` rather than an Int; these tests are about the
    request path, and this is that path's half of the answer.
    """
    var buf = _job_buffer()
    var job = pool.next_job(lane, buf)
    if job.kind == JOB_STOP:
        return -1
    return job.slot


def _request(path: String) raises -> HTTPRequest:
    return HTTPRequest(URI.parse("http://localhost" + path))


def test_round_trip_carries_the_request_and_the_response() raises:
    """A whole job crosses both channels and comes back on the right slot."""
    var pool = OffloadPool(8)

    pool.park_request(3, _request("/hello"))
    assert_true(pool.submit(3))

    # The pool side.
    assert_equal(_next_slot(pool), 3)
    var received = pool.take_request(3)
    assert_equal(received.uri.path, "/hello")
    pool.put_response(3, OK(String("answered")))
    pool.complete(3)

    # The loop side.
    var done = pool.drain_completions()
    assert_equal(len(done), 1)
    assert_equal(done[0], 3)
    assert_true(pool.has_response(3))
    var response = pool.take_response(3)
    assert_equal(response.status_code, 200)
    assert_false(pool.has_response(3))


def test_slots_do_not_bleed_into_each_other() raises:
    """Three jobs in flight at once keep their own requests and responses."""
    var pool = OffloadPool(8)
    for i in range(3):
        pool.park_request(i, _request("/p" + String(i)))
        assert_true(pool.submit(i))

    # Datagrams are ordered on one channel, so the jobs come back in order.
    for i in range(3):
        assert_equal(_next_slot(pool), i)
        var req = pool.take_request(i)
        assert_equal(req.uri.path, "/p" + String(i))
        pool.put_response(i, OK("body" + String(i)))
        pool.complete(i)

    var done = pool.drain_completions()
    assert_equal(len(done), 3)
    for i in range(3):
        assert_equal(done[i], i)
        var resp = pool.take_response(i)
        assert_equal(
            String(StringSpan(unsafe_from_utf8=Span(resp.body_raw))),
            "body" + String(i),
        )


def test_drain_is_empty_when_nothing_finished() raises:
    """The loop's drain must be cheap and silent on an idle pool.

    It runs on a readiness edge, and a spurious wakeup must not invent work.
    """
    var pool = OffloadPool(4)
    var done = pool.drain_completions()
    assert_equal(len(done), 0)


def test_unpark_returns_the_request_for_an_inline_run() raises:
    """A submit the queue refuses must leave the request recoverable.

    This is the overflow path: the loop parks, `submit` fails, and it has to
    get the request back to run it itself. Dropping it there would be a
    request the client never gets an answer to.
    """
    var pool = OffloadPool(4)
    pool.park_request(1, _request("/inline"))
    var back = pool.unpark_request(1)
    assert_equal(back.uri.path, "/inline")


def test_raised_is_reported_and_cleared() raises:
    """The handler-raised signal survives the completion and resets with it."""
    var pool = OffloadPool(4)
    pool.park_request(0, _request("/boom"))
    assert_true(pool.submit(0))
    _ = _next_slot(pool)
    _ = pool.take_request(0)
    pool.put_response(0, OK(String("x")), raised=True)
    pool.complete(0)
    _ = pool.drain_completions()
    assert_true(pool.raised(0))
    pool.discard(0)
    assert_false(pool.raised(0))


def test_the_job_tables_hold_jobs_in_flight_not_slots() raises:
    """At most `OFFLOAD_MAX_INFLIGHT` jobs exist at once, so the request and
    response tables hold that many entries whatever the slot count. Sized
    by the slots they were 752 B a slot, 46 MB idle at 61000 slots (#657);
    the slot keeps only its index.

    covers: C26
    """
    var big = OffloadPool(4096)
    assert_equal(len(big.requests), OFFLOAD_MAX_INFLIGHT)
    assert_equal(len(big.responses), OFFLOAD_MAX_INFLIGHT)
    assert_equal(len(big.free_entries), OFFLOAD_MAX_INFLIGHT)
    assert_equal(len(big.slot_entry), 4096)
    var small = OffloadPool(8)
    assert_equal(len(small.requests), 8)
    assert_equal(len(small.free_entries), 8)


def test_a_slot_past_the_entry_count_round_trips() raises:
    """Slot 4000 of 4096 parks on one of 256 entries, crosses both
    channels, and gives the entry back when the loop takes its answer."""
    var pool = OffloadPool(4096)
    pool.park_request(4000, _request("/far"))
    assert_true(Int(pool.slot_entry[4000]) != Int(NO_ENTRY))
    assert_equal(len(pool.free_entries), OFFLOAD_MAX_INFLIGHT - 1)
    assert_true(pool.submit(4000))
    assert_equal(_next_slot(pool), 4000)
    assert_equal(pool.take_request(4000).uri.path, "/far")
    pool.put_response(4000, OK(String("far")))
    pool.complete(4000)
    var done = pool.drain_completions()
    assert_equal(len(done), 1)
    assert_equal(done[0], 4000)
    assert_true(pool.has_response(4000))
    var resp = pool.take_response(4000)
    assert_equal(String(unsafe_from_utf8=Span(resp.body_raw)), "far")
    assert_equal(Int(pool.slot_entry[4000]), Int(NO_ENTRY))
    assert_equal(len(pool.free_entries), OFFLOAD_MAX_INFLIGHT)


def test_every_entry_held_stops_accepting_until_one_comes_back() raises:
    """Each parked job holds an entry of its own, and with every entry held
    the loop stops accepting even where its in-flight count says it may:
    a count gone wrong runs a request inline, never parks it on another
    job's entry. One given back, and it accepts again.

    covers: C26
    """
    var pool = OffloadPool(1024)
    var state = OffloadLoopState(pool.addr(), 1024)
    var seen = List[Bool](length=OFFLOAD_MAX_INFLIGHT, fill=False)
    for i in range(OFFLOAD_MAX_INFLIGHT):
        var slot = i * 3
        pool.park_request(slot, _request("/s" + String(slot)))
        var e = Int(pool.slot_entry[slot])
        assert_true(e >= 0 and e < OFFLOAD_MAX_INFLIGHT, String(e))
        assert_false(seen[e], "two jobs on entry " + String(e))
        seen[e] = True
    assert_equal(state.inflight, 0)
    assert_false(state.accepting())
    var back = pool.unpark_request(3 * 7)
    assert_equal(back.uri.path, "/s21")
    assert_true(state.accepting())
    assert_equal(pool.unpark_request(3 * 8).uri.path, "/s24")
    _ = pool.capacity


def test_an_entry_comes_back_empty() raises:
    """An entry given back carries nothing to the next job that takes it:
    the next slot finds its own request and no answer of the last job's.
    Given back by `discard`, the abandoned slot's path, where the answer
    is still in the entry; `take_response` empties it by taking it."""
    var pool = OffloadPool(16)
    pool.park_request(5, _request("/five"))
    var e = Int(pool.slot_entry[5])
    _ = pool.take_request(5)
    pool.put_response(5, OK(String("five")))
    pool.discard(5)
    pool.park_request(9, _request("/nine"))
    assert_equal(Int(pool.slot_entry[9]), e, "the stack did not hand back the same entry")
    assert_false(pool.has_response(9))
    assert_false(pool.has_response(5))
    assert_equal(pool.take_request(9).uri.path, "/nine")


def test_discard_gives_the_entry_back() raises:
    """An abandoned slot's job, discarded at its completion, frees its
    entry: discarded jobs must not leak entries until the pool runs dry."""
    var pool = OffloadPool(16)
    for _ in range(40):
        pool.park_request(3, _request("/gone"))
        _ = pool.take_request(3)
        pool.put_response(3, OK(String("x")), raised=True)
        pool.discard(3)
    assert_equal(len(pool.free_entries), 16)
    assert_equal(Int(pool.slot_entry[3]), Int(NO_ENTRY))
    assert_false(pool.raised(3))


def test_a_receiver_finds_its_jobs_entry_while_the_job_is_in_flight() raises:
    """`job_entry` names the slot's entry from the park until the loop takes
    the answer, and -1 before and after: what the asyncio executor indexes
    its own per-job state by (SPEC C27). `job_entries` is the tables' size.

    covers: C27
    """
    var pool = OffloadPool(4096)
    assert_equal(pool.job_entries(), OFFLOAD_MAX_INFLIGHT)
    assert_equal(OffloadPool(8).job_entries(), 8)
    assert_equal(pool.job_entry(4000), -1)
    pool.park_request(4000, _request("/far"))
    var e = pool.job_entry(4000)
    assert_true(e >= 0 and e < OFFLOAD_MAX_INFLIGHT, String(e))
    _ = pool.take_request(4000)
    assert_equal(pool.job_entry(4000), e, "the entry left the job with its request")
    pool.put_response(4000, OK(String("far")))
    assert_equal(pool.job_entry(4000), e, "the entry left the job before its answer was taken")
    _ = pool.take_response(4000)
    assert_equal(pool.job_entry(4000), -1)
    assert_equal(pool.job_entry(-1), -1)
    assert_equal(pool.job_entry(5000), -1)


def test_a_response_for_a_slot_with_no_job_is_dropped() raises:
    """A response for a slot with no job parked has no entry to land in,
    so it is dropped rather than written over another job's; the loop then
    finds none at the completion and closes the connection."""
    var pool = OffloadPool(16)
    pool.park_request(1, _request("/one"))
    pool.put_response(7, OK(String("stray")))
    assert_false(pool.has_response(7))
    assert_false(pool.has_response(1))
    assert_equal(len(pool.free_entries), 15)
    assert_equal(pool.take_request(1).uri.path, "/one")


def test_stop_poisons_every_waiting_thread() raises:
    """`stop(n)` must release exactly `n` blocked receivers.

    A thread only ever leaves `next_job` on a negative slot, so one pill per
    thread is the entire reason `BlockingPool.stop_and_join` terminates.

    Exactly `n` reads, never `n + 1`. An earlier version of this test read a
    fourth time to prove the close was a backstop — it is not, and the fourth
    read blocked forever on Linux while passing on macOS, which cost a
    20-minute CI timeout. `next_job` has no timeout by design, so a test that
    reads more pills than were sent cannot fail; it can only hang.
    """
    var pool = OffloadPool(4)
    pool.stop(3)
    for _ in range(3):
        assert_equal(_next_slot(pool), -1)


def test_a_disabled_pool_builds_and_is_inert() raises:
    """`OffloadPool(0)` is what a loop gets when the flag is off.

    The threaded path constructs one per loop unconditionally (Mojo 1.0's
    `Optional` wants `ImplicitlyCopyable`, and this type deliberately is
    not), so the zero case has to be a real, safe object rather than an
    error — and it must not open descriptors for a pool nobody will use.
    """
    var pool = OffloadPool(0)
    assert_equal(pool.capacity, 0)
    assert_equal(pool.submit_read, -1)
    assert_equal(pool.submit_write, -1)
    assert_equal(pool.complete_read, -1)
    assert_equal(pool.complete_write, -1)


def test_loop_state_is_inert_without_a_pool() raises:
    """`addr == 0` is how a server without the flag says "run it yourself"."""
    var state = OffloadLoopState(0, 16)
    assert_false(state.enabled())
    assert_false(state.accepting())
    assert_equal(len(state.offloaded), 16)
    for i in range(16):
        assert_false(state.offloaded[i])
        assert_false(state.is_head[i])


def test_loop_state_stops_accepting_at_the_inflight_bound() raises:
    """The bound is what keeps the channels inside a default `rmem_max`.

    Past it a request waits for an executor's lane (SPEC L39) and runs on
    the loop for a pool thread's — never dropped — so `accepting()` going
    False is a policy, not an error.
    """
    var pool = OffloadPool(4)
    var state = OffloadLoopState(pool.addr(), 16)
    assert_true(state.enabled())
    assert_true(state.accepting())
    state.inflight = OFFLOAD_MAX_INFLIGHT
    assert_false(state.accepting())
    assert_true(state.enabled())
    state.inflight = OFFLOAD_MAX_INFLIGHT - 1
    assert_true(state.accepting())
    # `pool` must outlive the state that holds its address.
    _ = pool.capacity


def test_loop_state_reaches_the_pool_it_was_given() raises:
    """`pool()` must resolve to the same object `addr()` came from."""
    var pool = OffloadPool(9)
    var state = OffloadLoopState(pool.addr(), 9)
    assert_equal(state.pool()[].capacity, 9)
    _ = pool.capacity


# --- the moves: derived by the compiler, pinned here ---


def _ints(xs: List[Int]) -> String:
    var s = String("[")
    for i in range(len(xs)):
        s += String(xs[i]) + ","
    return s + "]"


def _bools(xs: List[Bool]) -> String:
    var s = String("[")
    for i in range(len(xs)):
        s += "T," if xs[i] else "F,"
    return s + "]"


def _pool_fields(pool: OffloadPool) -> String:
    """Every field of `pool`, rendered: what a move has to carry whole."""
    var s = String()
    for i in range(len(pool.lane_prefixes)):
        s += "'" + pool.lane_prefixes[i] + "',"
    s += _ints(pool.lane_submit_read) + _ints(pool.lane_submit_write)
    s += String(pool.submit_read) + "," + String(pool.submit_write) + ","
    s += String(pool.complete_read) + "," + String(pool.complete_write) + ","
    for i in range(len(pool.requests)):
        s += "R" if pool.requests[i] else "-"
    for i in range(len(pool.responses)):
        s += "S" if pool.responses[i] else "-"
    s += "["
    for i in range(len(pool.slot_entry)):
        s += String(pool.slot_entry[i]) + ","
    s += "]" + _ints(pool.free_entries)
    s += _bools(pool.errored)
    s += String(pool.stream_chunk_read) + "," + String(pool.stream_chunk_write) + ","
    s += String(pool.stream_ack_read) + "," + String(pool.stream_ack_write) + ","
    s += String(pool.hold_notify_fd) + ","
    s += _ints(pool.slot_lane) + _ints(pool.lane_ack_read) + _ints(pool.lane_ack_write)
    s += _ints(pool.slot_ack_fd) + _ints(pool.aborts)
    s += String(len(pool._drain_buf)) + "," + String(pool.sweep_every_pass) + ","
    s += String(pool.capacity) + "," + String(pool.ring_enabled) + ","
    for i in range(len(pool.job_rings)):
        s += String(pool.job_rings[i].base) + "/" + String(pool.job_rings[i].mask) + ","
    s += String(pool.done_ring.base) + "/" + String(pool.done_ring.mask) + ","
    s += String(pool.wake_base) + "," + String(pool.elastic) + ","
    s += String(pool.debug) + ","
    s += _ints(pool.submit_ns) + _ints(pool.lane_pops) + _ints(pool.lane_progress)
    s += String(pool.last_look) + ","
    s += String(pool.parallel) + "," + String(pool._parallel_forced) + ","
    s += _bools(pool.lane_gil_free)
    s += String(pool.wake_age) + "," + String(pool.spin) + ","
    s += String(pool.thread_base) + "," + String(pool.thread_cap)
    return s^


def _loop_state_fields(state: OffloadLoopState) -> String:
    """Every field of `state`, rendered, as `_pool_fields` does the pool's."""
    var s = String(state.addr) + ","
    s += _bools(state.offloaded) + _bools(state.is_head)
    s += _bools(state.http11) + _bools(state.chunked)
    s += _ints(state.ack_payload) + _ints(state.ack_owed)
    s += String(state.ack_owed_count) + "," + String(state.inflight) + ","
    s += _ints(state.stream_gen)
    for i in range(len(state.pending_submit)):
        s += _ints(state.pending_submit[i])
    s += String(state.pending_submit_count) + "," + String(state.streaming_hint) + ","
    s += _ints(state.done_scratch)
    s += String(state.waits) + "," + String(state.waits_capped) + ","
    s += String(state.waits_skipped) + "," + String(state.waits_empty) + ","
    s += _ints(state.wait_over) + _ints(state.pass_over)
    return s^


def _moved_pool(var pool: OffloadPool) -> OffloadPool:
    """A transfer through a call, so the move constructor runs whatever the
    optimiser makes of a transfer between two locals."""
    return pool^


def _moved_loop_state(var state: OffloadLoopState) -> OffloadLoopState:
    return state^


def test_a_moved_pool_carries_every_field() raises:
    """`OffloadPool`'s move is the one Mojo 1.1 derives: the hand-written
    one listed all 39 fields and did nothing else. Every field is set away
    from its default here, the pool is moved, and the moved value reads back
    whole -- and still hands over the job it was holding."""
    var pool = OffloadPool(8)
    pool.add_lane(String(""))
    pool.add_lane(String("/b"))
    pool.enable_stream_channel()
    pool.enable_base_stream_ack()
    pool.enable_stream_ack(1)
    pool.set_hold_notify(42)
    pool.set_sweep_every_pass()
    pool.set_lane_gil_free(1)
    pool.set_parallel(True)
    pool.reserve_threads(2)
    pool.set_slot_ack_fd(3, 17)
    pool.stamp_lane(5, 1)
    # A response needs a job's entry: park one on slot 2 and answer it.
    pool.park_request(2, _request("/r"))
    _ = pool.take_request(2)
    pool.put_response(2, OK(String("x")), raised=True)
    assert_true(pool.abort_stream(4, 9))
    _ = pool.drain_completions()
    _ = pool.wake_aged(12345, 1)
    pool.park_request(6, _request("/a"))
    assert_true(pool.submit(6, String("/a")))
    var before = _pool_fields(pool)
    var moved = _moved_pool(pool^)
    assert_equal(_pool_fields(moved), before)
    var buf = _job_buffer()
    var job = moved.try_next_job(0, buf)
    assert_equal(job.kind, JOB_REQUEST)
    assert_equal(job.slot, 6)
    assert_equal(moved.take_request(6).uri.path, "/a")
    var aborts = moved.take_aborts()
    assert_equal(len(aborts), 2)
    assert_equal(aborts[0], 4)
    assert_equal(aborts[1], 9)


def test_a_moved_loop_state_carries_every_field() raises:
    """The same for `OffloadLoopState`, which `LoopState` moves into itself
    on every server start: all 20 fields set, moved, and read back whole."""
    var pool = OffloadPool(8)
    var state = OffloadLoopState(pool.addr(), 8)
    state.offloaded[1] = True
    state.is_head[2] = True
    state.http11[3] = True
    state.chunked[4] = True
    state.ack_payload[5] = 55
    state.ack_owed[6] = 66
    state.ack_owed_count = 1
    state.inflight = 3
    state.stream_gen[7] = 77
    _ = state.queue_submit(2, 1)
    state.streaming_hint = 4
    state.done_scratch.append(9)
    state.note_wait(True, True, 0, 3_000_000)
    state.note_wait(False, False, 0)
    state.note_pass(5_000_000)
    var before = _loop_state_fields(state)
    var moved = _moved_loop_state(state^)
    assert_equal(_loop_state_fields(moved), before)
    assert_equal(moved.pool()[].capacity, 8)
    _ = pool.capacity


# --- streamed WSGI bodies: a pool thread as a second chunk-channel producer ---


def test_chunk_channel_and_executor_ack_pair_are_separate_switches() raises:
    """A pure-WSGI pool server enables the chunk channel and NOT the
    executor's ack pair: `executor_active` must stay false there, or every
    M0-Hold on the default topology would be read as an executor stream."""
    var pool = OffloadPool(8)
    assert_false(pool.chunk_active())
    assert_false(pool.executor_active())
    pool.enable_stream_channel()
    assert_true(pool.chunk_active())
    assert_false(pool.executor_active())
    assert_false(pool.slot_is_executor(3))
    assert_false(pool.slot_channel_stream(3))
    pool.enable_base_stream_ack()
    assert_true(pool.executor_active())
    # Unmounted with an executor: every slot is the executor's, as before.
    assert_true(pool.slot_is_executor(3))
    assert_true(pool.slot_channel_stream(3))


def test_the_chunk_channel_counts_what_the_loop_has_not_read() raises:
    """Every frame sent on the chunk channel is counted by the one door they
    all go through, and one the channel refused is not: a count that only
    grew would hold every stream back for good. The channel is filled for
    real, by a loop that never reads it.

    covers: L45
    """
    var pool = OffloadPool(8)
    assert_equal(pool.chunk_bytes_queued(), 0, "no channel, and bytes in it")
    pool.enable_stream_channel()
    assert_equal(pool.chunk_bytes_queued(), 0)
    var frame = List[UInt8](length=16384, fill=0x61)
    assert_true(pool.send_stream_chunk(Span(frame)))
    assert_equal(pool.chunk_bytes_queued(), 16384)
    var sent = 1
    while pool.send_stream_chunk(Span(frame)):
        sent += 1
        assert_true(sent < 4096, "the channel never filled")
    assert_equal(
        pool.chunk_bytes_queued(), sent * 16384,
        "a frame the channel refused stayed in its count",
    )
    pool.chunk_bytes_read(16384)
    assert_equal(pool.chunk_bytes_queued(), (sent - 1) * 16384)


def test_a_slot_with_a_pool_ack_fd_is_a_channel_stream_until_cleared() raises:
    var pool = OffloadPool(8)
    pool.enable_stream_channel()
    var pair = make_stream_ack_pair()
    pool.set_slot_ack_fd(5, pair[1])
    assert_true(pool.slot_channel_stream(5))
    assert_false(pool.slot_channel_stream(4))
    assert_false(pool.slot_is_executor(5))
    pool.clear_slot_ack_fd(5)
    assert_false(pool.slot_channel_stream(5))


def test_ack_stream_routes_to_the_pool_threads_own_pair() raises:
    """Credit for a pool thread's stream reaches THAT thread's fd, ahead of
    any lane default; a slot without one still takes the lane path."""
    var pool = OffloadPool(8)
    pool.enable_stream_channel()
    pool.enable_base_stream_ack()
    var pair = make_stream_ack_pair()
    pool.set_slot_ack_fd(2, pair[1])
    assert_true(pool.ack_stream(2, 16384))
    var got = _read_ack(pair[0])
    assert_equal(got[0], 2)
    assert_equal(got[1], 16384)
    # Another slot's ack goes to the base (executor) pair, not this thread.
    assert_true(pool.ack_stream(3, 100))
    var base = _read_ack(pool.stream_ack_read)
    assert_equal(base[0], 3)
    assert_equal(base[1], 100)


def test_drain_ack_fd_discards_what_is_queued() raises:
    var pool = OffloadPool(8)
    pool.enable_stream_channel()
    var pair = make_stream_ack_pair()
    pool.set_slot_ack_fd(1, pair[1])
    assert_true(pool.ack_stream(1, 1))
    assert_true(pool.ack_stream(1, 2))
    drain_ack_fd(pair[0])
    # A fresh ack after the drain is the first thing read.
    assert_true(pool.ack_stream(1, 3))
    var got = _read_ack(pair[0])
    assert_equal(got[1], 3)


def test_abort_rides_the_completion_channel_beside_completions() raises:
    """An abort datagram and an ordinary completion share one channel and one
    drain; the drain keeps them apart and preserves the completions' order."""
    var pool = OffloadPool(8)
    pool.park_request(2, _request("/a"))
    assert_true(pool.submit(2))
    _ = _next_slot(pool)
    _ = pool.take_request(2)
    pool.put_response(2, OK(String("two")))
    pool.complete(2)
    assert_true(pool.abort_stream(6, 4294967297))
    pool.park_request(3, _request("/b"))
    assert_true(pool.submit(3))
    _ = _next_slot(pool)
    _ = pool.take_request(3)
    pool.put_response(3, OK(String("three")))
    pool.complete(3)

    var done = pool.drain_completions()
    assert_equal(len(done), 2)
    assert_equal(done[0], 2)
    assert_equal(done[1], 3)
    var aborts = pool.take_aborts()
    assert_equal(len(aborts), 2)
    assert_equal(aborts[0], 6)
    assert_equal(aborts[1], 4294967297)
    # Taken once: a second take is empty.
    assert_equal(len(pool.take_aborts()), 0)


def test_generation_seeds_are_disjoint_across_producers() raises:
    """Executors (lane + 1) and pool threads (1024 + index) can never hand
    out the same generation, however many streams each produces."""
    var exec_unmounted = stream_gen_seed(0)
    var exec_lane_0 = stream_gen_seed(1)
    var pool_thread_0 = stream_gen_seed(1024)
    var pool_thread_1 = stream_gen_seed(1025)
    assert_true(exec_unmounted != STREAM_GEN_NONE)
    assert_true(exec_lane_0 - exec_unmounted >= (1 << 32))
    assert_true(pool_thread_0 - exec_lane_0 >= (1 << 32))
    assert_true(pool_thread_1 - pool_thread_0 == (1 << 32))
    # A producer's own range: a billion streams stay inside it.
    assert_true(exec_unmounted + 1_000_000_000 < exec_lane_0)


def test_loop_state_clear_stream_forgets_fd_and_generation() raises:
    var pool = OffloadPool(8)
    pool.enable_stream_channel()
    var state = OffloadLoopState(pool.addr(), 8)
    var pair = make_stream_ack_pair()
    pool.set_slot_ack_fd(4, pair[1])
    state.stream_gen[4] = 77
    assert_true(state.slot_channel_stream(4))
    assert_true(state.chunk_active())
    state.clear_stream(4)
    assert_false(state.slot_channel_stream(4))
    assert_equal(state.stream_gen[4], STREAM_GEN_NONE)
    assert_false(pool.slot_channel_stream(4))
# --- pump batching: one datagram per pass in each direction --------------------


def _read_datagram(fd: Int) raises -> List[UInt8]:
    """One whole datagram off a submit lane's read end, as the executor's
    shim would read it."""
    var buf = List[UInt8](capacity=4096)
    for _ in range(4096):
        buf.append(0)
    var n = recv(Fd(c_int(fd)), Span(buf), 0)
    var out = List[UInt8](capacity=Int(n))
    for i in range(Int(n)):
        out.append(buf[i])
    return out^


def test_complete_many_delivers_every_slot_in_one_datagram() raises:
    var pool = OffloadPool(8)
    for slot in [2, 5, 7]:
        pool.park_request(slot, _request("/x"))
        assert_true(pool.submit(slot))
        _ = _next_slot(pool)
        _ = pool.take_request(slot)
        pool.put_response(slot, OK(String("r")))
    assert_true(pool.complete_many([2, 5, 7]))
    var done = pool.drain_completions()
    assert_equal(len(done), 3)
    assert_equal(done[0], 2)
    assert_equal(done[1], 5)
    assert_equal(done[2], 7)
    # An empty batch is a no-op, not a zero-length datagram.
    assert_true(pool.complete_many(List[Int]()))
    assert_equal(len(pool.drain_completions()), 0)


def test_single_and_batched_completions_both_reach_the_drain() raises:
    """The blocking pool's one-slot `complete` (the ring) and the executor's
    batch (the channel) are two producers with no order between them — they
    name different slots — and one drain delivers every slot of both, the
    channel's in datagram order and THEN the ring's in push order. The
    channel goes first on purpose: a stream's abort rides it and its head
    rides the ring, pushed before the abort was sent, so reading the channel
    first is what guarantees a drain never holds an abort without its head
    (`drain_completions_into`'s docstring). This pins that order."""
    var pool = OffloadPool(16)
    pool.complete(2)
    assert_true(pool.complete_many([3, 4]))
    pool.complete(9)
    var done = pool.drain_completions()
    assert_equal(len(done), 4)
    if pool.ring_active():
        assert_equal(done[0], 3)
        assert_equal(done[1], 4)
        assert_equal(done[2], 2)
        assert_equal(done[3], 9)
    else:
        assert_equal(done[0], 2)
        assert_equal(done[1], 3)
        assert_equal(done[2], 4)
        assert_equal(done[3], 9)


def test_a_full_completion_batch_decodes_whole() raises:
    """Pins the drain's receive buffer: a SOCK_DGRAM `recv` into a short
    buffer silently discards the excess, and a batch decoded short is a
    slot that never answers."""
    var pool = OffloadPool(128)
    var slots = List[Int]()
    for i in range(COMPLETE_BATCH_MAX):
        slots.append(i)
    assert_true(pool.complete_many(slots))
    var done = pool.drain_completions()
    assert_equal(len(done), COMPLETE_BATCH_MAX)
    assert_equal(done[COMPLETE_BATCH_MAX - 1], COMPLETE_BATCH_MAX - 1)


def test_job_batch_is_tag_4_and_one_mod_eight() raises:
    """A batch's first byte is 4 and its length is 1 + 8n — so a two-slot
    batch cannot be read as a plain job (8 bytes), and a one-slot batch
    goes out as the legacy job, not as a 9-byte datagram that only its tag
    would distinguish from a disconnect."""
    var pool = OffloadPool(8)
    pool.enable_stream_channel()
    assert_true(pool.submit_batch(0, [3, 6]))
    var batch = _read_datagram(pool.submit_read)
    assert_equal(len(batch), 17)
    assert_equal(batch[0], TAG_JOB_BATCH)
    assert_equal(Int(batch[1]), 3)
    assert_equal(Int(batch[9]), 6)
    assert_true(pool.submit_batch(0, [5]))
    var single = _read_datagram(pool.submit_read)
    assert_equal(len(single), 8)
    assert_equal(Int(single[0]), 5)


def test_next_job_does_not_misparse_a_job_batch() raises:
    """A batch on a pool lane is a sender bug; `next_job` skips it loudly and
    the real job behind it is still served."""
    var pool = OffloadPool(8)
    assert_true(pool.submit_batch(0, [1, 2]))
    pool.park_request(4, _request("/real"))
    assert_true(pool.submit(4))
    var buf = _job_buffer()
    var job = pool.next_job(0, buf)
    assert_equal(job.kind, JOB_REQUEST)
    assert_equal(job.slot, 4)


def test_a_websocket_message_is_one_datagram_in_the_pool_shape() raises:
    """`send_ws_message` is the one encoder of a pool lane's inbound
    WebSocket message, the loop handler's live path included:
    `[2][slot i64 LE][opcode][chan_len u16 LE][channel][payload]` on the
    lane's own socket -- byte for byte what the handler's deleted copy sent
    -- and what `next_job` on that lane takes apart. The channel is longer
    than 255 bytes so its length's high byte is on the wire."""
    var pool = OffloadPool(8)
    pool.add_lane(String(""))
    pool.add_lane(String("/b"))
    var chan = String("")
    for i in range(300):
        chan += String(i % 10)
    var payload = List[UInt8]()
    for b in String("hello").as_bytes():
        payload.append(b)
    assert_true(pool.send_ws_message(1, 1027, 2, chan, Span(payload)))
    var got = _read_datagram(pool.submit_read_fd(1))
    var want: List[UInt8] = [2, 0x03, 0x04, 0, 0, 0, 0, 0, 0, 2, 0x2C, 0x01]
    for b in chan.as_bytes():
        want.append(b)
    for b in payload:
        want.append(b)
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(Int(got[i]), Int(want[i]))
    # Nothing on lane 0: the message went to the lane it was addressed to.
    assert_equal(_try_read(pool.submit_read), -1)
    assert_true(pool.send_ws_message(1, 1027, 2, chan, Span(payload)))
    var buf = _job_buffer()
    var job = pool.next_job(1, buf)
    assert_equal(job.kind, JOB_WS_MESSAGE)
    assert_equal(job.slot, 1027)
    assert_equal(job.opcode, 2)
    assert_equal(job.chan_len, 300)
    var name = String(StringSpan(
        unsafe_from_utf8=Span(buf)[job.chan_start : job.chan_start + job.chan_len]
    ))
    assert_equal(name, chan)
    assert_equal(job.payload_len, 5)
    for i in range(5):
        assert_equal(Int(buf[job.payload_start + i]), Int(payload[i]))


def test_a_websocket_message_fills_its_datagram_and_not_a_byte_more() raises:
    """The bound the loop handler's 1009 check and the encoder share
    (`ws_message_room`, SPEC I26): a payload of exactly the room is one
    datagram of exactly `WS_DATAGRAM_MAX` bytes, the buffer a pool thread
    posts; one byte more is refused, and nothing is sent. Read into a
    buffer LARGER than the bound, so a datagram past it would show its real
    size here rather than arrive truncated."""
    var pool = OffloadPool(8)
    var chan = String("room/42")
    var room = ws_message_room(chan)
    var payload = List[UInt8](capacity=room + 1)
    for i in range(room + 1):
        payload.append(UInt8(i & 0xFF))
    assert_false(pool.send_ws_message(0, 5, 1, chan, Span(payload)))
    assert_equal(_try_read(pool.submit_read), -1)
    _ = payload.pop()
    assert_true(pool.send_ws_message(0, 5, 1, chan, Span(payload)))
    var big = List[UInt8](capacity=WS_DATAGRAM_MAX + 64)
    for _ in range(WS_DATAGRAM_MAX + 64):
        big.append(0)
    var n = recv(Fd(c_int(pool.submit_read)), Span(big), 0)
    assert_equal(Int(n), WS_DATAGRAM_MAX)
    assert_equal(Int(big[WS_DATAGRAM_MAX - 1]), (room - 1) & 0xFF)


def _le(value: Int) -> List[UInt8]:
    var out = List[UInt8]()
    append_i64_le(out, value)
    return out^


def _assert_bytes(got: List[UInt8], want: List[UInt8]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(Int(got[i]), Int(want[i]))


def test_the_i64_codec_is_little_endian_twos_complement() raises:
    """`append_i64_le` and `read_i64_le` are the one codec of every slot,
    generation and event id on the pool's channels and the loop handler's
    tags, where each sender and reader used to spell its own. The pill
    (-1) and the wake (-2) are negative, so two's complement is on the
    wire; a slot is read at an offset, after a tag byte."""
    _assert_bytes(_le(0), [0, 0, 0, 0, 0, 0, 0, 0])
    _assert_bytes(_le(-1), [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
    _assert_bytes(_le(-2), [0xFE, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
    _assert_bytes(_le(0x0102030405060708), [8, 7, 6, 5, 4, 3, 2, 1])
    _assert_bytes(_le(-9223372036854775807 - 1), [0, 0, 0, 0, 0, 0, 0, 0x80])
    for v in [0, 1027, -1, -2, 9223372036854775807, -9223372036854775807 - 1]:
        var buf: List[UInt8] = [4]
        append_i64_le(buf, v)
        buf.append(9)
        assert_equal(read_i64_le(Span(buf), 1), v)


def test_the_ack_codec_is_i32_little_endian_and_sign_extends() raises:
    """`encode_ack` and `decode_ack` are the one codec of a drain ack,
    `(slot: i32 LE, credit: i32 LE)`, where the loop's credit
    (`ack_stream`), its disconnect to a pool thread
    (`_send_pool_disconnect`, `ACK_DISCONNECT`) and the thread's reader
    (`_read_ack`) each used to spell their own. The shim reads an
    executor's with `int.from_bytes(..., 'little')`, so the byte order is
    pinned here, and the disconnect's -1 must come back as -1: a credit of
    4294967295 is a stream that never learns its client left."""
    _assert_bytes(encode_ack(3, 70000), [3, 0, 0, 0, 0x70, 0x11, 0x01, 0])
    _assert_bytes(
        encode_ack(42, ACK_DISCONNECT), [42, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF]
    )
    _assert_bytes(encode_ack(0x01020304, 0), [4, 3, 2, 1, 0, 0, 0, 0])
    assert_equal(len(encode_ack(1023, 65536)), ACK_BYTES)
    for pair in [
        (0, 0), (1023, 65536), (42, ACK_DISCONNECT), (7, 2147483647),
        (7, -2147483648),
    ]:
        var wire = encode_ack(pair[0], pair[1])
        var got = decode_ack(Span(wire))
        assert_equal(got[0], pair[0])
        assert_equal(got[1], pair[1])
    # What `ack_stream` writes is what the codec reads.
    var pool = OffloadPool(8)
    pool.enable_stream_channel()
    pool.enable_base_stream_ack()
    assert_true(pool.ack_stream(5, 4096))
    var got = _read_ack(pool.stream_ack_read)
    assert_equal(got[0], 5)
    assert_equal(got[1], 4096)


def test_send_bounded_reports_a_channel_that_will_not_take_it() raises:
    """`send_bounded` is every sender's retry. A datagram the channel takes
    goes whole; on a channel stuffed until it refuses, it gives up after
    its tries and says so rather than parking (its senders run on the loop,
    or attached); and once the reader takes one, the next goes."""
    var pair = make_stream_ack_pair()
    var msg: List[UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
    assert_true(send_bounded(pair[1], Span(msg)))
    var stuffed = 1
    while send_bounded(pair[1], Span(msg), tries=1):
        stuffed += 1
        assert_true(stuffed < 100_000)
    assert_false(send_bounded(pair[1], Span(msg)))
    _assert_bytes(_read_datagram(pair[0]), msg)
    assert_true(send_bounded(pair[1], Span(msg)))


def test_lane_is_executor_agrees_with_slot_is_executor() raises:
    var pool = OffloadPool(8)
    assert_false(pool.lane_is_executor(0))
    # The chunk channel alone is not an executor — a streaming pool has one
    # too; the executor's own ack pair is what says one exists, and only
    # then are submits to its lane batched.
    pool.enable_stream_channel()
    assert_false(pool.lane_is_executor(0))
    pool.enable_base_stream_ack()
    # Unmounted with an executor: every lane and every slot is its.
    assert_true(pool.lane_is_executor(0))
    assert_true(pool.lane_is_executor(-1))
    pool.stamp_lane(3, 0)
    assert_true(pool.slot_is_executor(3))


def test_loop_state_buffers_submits_per_lane_and_flushes_at_the_cap() raises:
    var pool = OffloadPool(128)
    pool.enable_stream_channel()
    var state = OffloadLoopState(pool.addr(), 128)
    for i in range(SUBMIT_BATCH_MAX - 1):
        assert_false(state.queue_submit(i, 0))
    assert_equal(state.pending_submit_count, SUBMIT_BATCH_MAX - 1)
    # The cap: the last slot says "flush now".
    assert_true(state.queue_submit(SUBMIT_BATCH_MAX - 1, 0))
    var unsent = state.flush_lane(0)
    assert_equal(len(unsent), 0)
    assert_equal(state.pending_submit_count, 0)
    var batch = _read_datagram(pool.submit_read)
    assert_equal(len(batch), 1 + 8 * SUBMIT_BATCH_MAX)
    assert_equal(batch[0], TAG_JOB_BATCH)


def test_flush_submits_sends_every_lane_and_returns_nothing_when_all_went() raises:
    var pool = OffloadPool(16)
    pool.enable_stream_channel()
    var state = OffloadLoopState(pool.addr(), 16)
    _ = state.queue_submit(1, 0)
    _ = state.queue_submit(2, 0)
    var unsent = state.flush_submits()
    assert_equal(len(unsent), 0)
    assert_equal(state.pending_submit_count, 0)
    var batch = _read_datagram(pool.submit_read)
    assert_equal(len(batch), 17)
    # Nothing buffered: a flush sends nothing and reads back nothing.
    assert_equal(len(state.flush_submits()), 0)


def _try_read(fd: Int) -> Int:
    """Bytes of one datagram off `fd`, or -1 when none is waiting."""
    var buf = List[UInt8](capacity=64)
    for _ in range(64):
        buf.append(0)
    try:
        var n = recv(Fd(c_int(fd)), Span(buf), MSG_DONTWAIT)
        return Int(n)
    except:
        return -1


def test_submit_wakes_only_a_parked_thread() raises:
    """The producer's half of the wake protocol: push, then read the parked
    count, then poke — so a thread that is spinning costs the loop no
    syscall, and a thread that is blocked gets exactly one datagram."""
    var pool = OffloadPool(8)
    if not pool.ring_active():
        return
    pool.park_request(1, _request("/a"))
    assert_true(pool.submit(1))
    # Nobody parked: the job is on the ring and the socket stays quiet.
    assert_equal(_try_read(pool.submit_read), -1)
    assert_equal(_next_slot(pool), 1)
    # A parked thread: the push is followed by one wake datagram.
    pool.note_parked(0, 1)
    pool.park_request(2, _request("/b"))
    assert_true(pool.submit(2))
    assert_equal(_try_read(pool.submit_read), 8)
    pool.note_parked(0, -1)
    assert_equal(_next_slot(pool), 2)
    assert_equal(pool.parked_count(0), 0)


def test_a_burst_sends_one_wake_per_parked_thread() raises:
    """Three pushes into two parked threads send two wakes, not three; a
    wake read by a thread retires itself, and a fresh push then wakes."""
    var pool = OffloadPool(8)
    if not pool.ring_active():
        return
    pool.note_parked(0, 2)
    for slot in range(3):
        pool.park_request(slot, _request("/b"))
        assert_true(pool.submit(slot))
    assert_equal(pool.wakes_in_flight(0), 2)
    # The two threads "wake" and read the ring dry; `next_job` retires a
    # wake it reads on its socket poll, and reads the other behind the
    # pill when it parks for good. Two sent, two retired, none served.
    pool.note_parked(0, -2)
    for slot in range(3):
        assert_equal(_next_slot(pool), slot)
    pool.stop(1)
    assert_equal(_next_slot(pool), -1)
    assert_equal(pool.wakes_in_flight(0), 0)


def test_a_job_that_has_waited_past_the_threshold_wakes_a_parked_sibling() raises:
    """Two jobs, one parked sibling, one wake in flight — and the thread
    that takes the first job does NOT wake the sibling for the second (the
    chained wake of 2026-09-05 is gone: it is what put a burst of trivial
    jobs on N threads). The LOOP does, once the second job has aged past
    the threshold: `wake_aged` says no while it is fresh and sends the wake
    the sibling is owed once it is old, however the sibling's original
    wake went — the hole the chain used to fill, now filled every pass."""
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    pool.note_parked(0, 1)
    pool.park_request(1, _request("/a"))
    assert_true(pool.submit(1))
    pool.park_request(2, _request("/b"))
    assert_true(pool.submit(2))
    # One parked thread, so one wake for the two pushes.
    assert_equal(pool.wakes_in_flight(0), 1)
    # This thread stands in for a second, running sibling: its socket poll
    # reads the wake, it takes job 1, and work remains for the parked one.
    assert_equal(_next_slot(pool), 1)
    assert_equal(pool.wakes_in_flight(0), 0)
    # Fresh: the loop leaves it to whoever comes back first.
    assert_equal(pool.wake_aged(perf_counter_ns(), 1_000_000_000), 0)
    assert_equal(pool.wakes_in_flight(0), 0)
    # Aged: the same head, unmoved across the loop's looks for longer than
    # the threshold, and the loop wakes the parked sibling — once, however
    # many passes find it standing, because the cap is a wake per parked
    # thread.
    sleep(0.002)
    assert_equal(pool.wake_aged(perf_counter_ns(), 1_000_000), 1)
    assert_equal(pool.wakes_in_flight(0), 1)
    assert_equal(pool.wake_aged(perf_counter_ns(), 1_000_000), 0)
    assert_equal(pool.wakes_in_flight(0), 1)
    # The "parked" thread takes the rest, and nothing is owed any more.
    pool.note_parked(0, -1)
    assert_equal(_next_slot(pool), 2)
    assert_equal(pool.wake_aged(perf_counter_ns(), 0), 0)
    pool.stop(1)
    assert_equal(_next_slot(pool), -1)
    assert_equal(pool.wakes_in_flight(0), 0)


def test_submit_wakes_nobody_while_a_sibling_is_busy() raises:
    """The elastic rule: a push into a lane where some thread is neither
    parked nor spinning wakes no one — that thread is coming back to the
    ring, and a wake would put a second thread on the GIL for a job the
    first takes in microseconds. Every thread parked, the push wakes one."""
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    # Two threads announced on the lane, one parked: the other is busy.
    pool.note_thread(0, 2)
    pool.note_parked(0, 1)
    pool.park_request(1, _request("/a"))
    assert_true(pool.submit(1))
    assert_equal(pool.wakes_in_flight(0), 0)
    assert_equal(_try_read(pool.submit_read), -1)
    assert_true(pool.jobs_pending())
    # The busy thread comes back and takes it, no wake having been spent.
    assert_equal(_next_slot(pool), 1)
    assert_false(pool.jobs_pending())
    # Both parked: the push wakes exactly one.
    pool.note_parked(0, 1)
    pool.park_request(2, _request("/b"))
    assert_true(pool.submit(2))
    assert_equal(pool.wakes_in_flight(0), 1)
    assert_equal(_try_read(pool.submit_read), 8)
    pool.note_parked(0, -2)
    pool.note_thread(0, -2)
    assert_equal(_next_slot(pool), 2)


def _stuck_lane(mut pool: OffloadPool, threads: Int) raises:
    """Lane 0 with `threads` threads, all but one parked, and the busy one
    inside a view: it took slot 7's job, and the loop has looked twice
    since, a threshold (`_STUCK_T`) apart. The loop's clock runs from the
    job's own push, so no real time is spent."""
    pool.note_thread(0, threads)
    pool.note_parked(0, threads - 1)
    pool.park_request(7, _request("/slow"))
    assert_true(pool.submit(7))
    assert_equal(pool.wakes_in_flight(0), 0)
    assert_equal(_next_slot(pool), 7)
    var t0 = pool.submit_ns[7]
    # The look that first sees the job taken, and one a threshold later.
    _ = pool.wake_aged(t0 + 1, _STUCK_T)
    _ = pool.wake_aged(t0 + 1 + _STUCK_T, _STUCK_T)
    _ = pool.wake_aged(t0 + 1 + 2 * _STUCK_T, _STUCK_T)


comptime _STUCK_T = 1_000_000_000
"""The stuck tests' threshold: a second, which no pause between two lines
of a test crosses."""


def test_submit_wakes_a_sibling_when_every_busy_thread_is_stuck() raises:
    """The one busy thread has been inside its view for a threshold, so it
    is not coming back for the next job: the push wakes a parked sibling
    itself, and the job does not wait the threshold out behind it. One
    wake: a second push finds the first job still queued, which already has
    its thread on the way.

    covers: E47
    """
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    _stuck_lane(pool, 3)
    pool.park_request(1, _request("/fast"))
    assert_true(pool.submit(1))
    assert_equal(pool.wakes_in_flight(0), 1)
    pool.park_request(2, _request("/fast"))
    assert_true(pool.submit(2))
    assert_equal(pool.wakes_in_flight(0), 1)


def test_submit_wakes_nobody_beside_a_thread_that_just_took_a_job() raises:
    """One thread is stuck in a view and another took a job after the last
    look: that one is coming back in microseconds, so the push wakes
    nobody. Once its job is answered and it has parked, the stuck thread is
    the only busy one again and the next push wakes.

    covers: E47
    """
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    _stuck_lane(pool, 3)
    # A sibling wakes and takes the first fast job.
    pool.park_request(1, _request("/fast"))
    assert_true(pool.submit(1))
    assert_equal(pool.wakes_in_flight(0), 1)
    pool.note_parked(0, -1)
    sleep(0.0002)
    assert_equal(_next_slot(pool), 1)
    assert_equal(pool.wakes_in_flight(0), 0)
    pool.park_request(2, _request("/fast"))
    assert_true(pool.submit(2))
    assert_equal(pool.wakes_in_flight(0), 0)
    # It comes back for that one too, answers both, and parks.
    assert_equal(_next_slot(pool), 2)
    for slot in range(1, 3):
        pool.put_response(slot, OK("fast"))
        pool.complete(slot)
    assert_equal(len(pool.drain_completions()), 2)
    for slot in range(1, 3):
        _ = pool.take_response(slot)
    pool.note_parked(0, 1)
    pool.park_request(3, _request("/fast"))
    assert_true(pool.submit(3))
    assert_equal(pool.wakes_in_flight(0), 1)


def test_submit_wakes_nobody_beside_a_thread_between_two_jobs() raises:
    """A thread that is neither parked nor spinning and has no job out is
    on its way to the ring: the push wakes nobody, whatever the others are
    stuck in.

    covers: E47
    """
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    _stuck_lane(pool, 3)
    pool.note_parked(0, -1)
    pool.park_request(1, _request("/fast"))
    assert_true(pool.submit(1))
    assert_equal(pool.wakes_in_flight(0), 0)


def test_a_gil_free_lane_keeps_its_own_threshold() raises:
    """A Mojo or hold mount's lane is looked at 10 µs after a push already,
    and a wake at every push cost its trivial route a fifth of its rate:
    the stuck rule leaves it alone.

    covers: E47
    """
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    pool.set_lane_gil_free(0)
    _stuck_lane(pool, 3)
    pool.park_request(1, _request("/native"))
    assert_true(pool.submit(1))
    assert_equal(pool.wakes_in_flight(0), 0)


def test_a_job_whose_thread_waited_for_the_interpreter_is_not_stuck() raises:
    """A pool thread takes its job and then waits for the GIL, a slice for
    each thread ahead of it, so its job has been out as long as a slow
    view's when it starts to run. The loop looks while the pool's waiter
    word is up and counts nothing; the thread gets the GIL, and a push then
    wakes nobody beside it. Once the job has been running for a threshold
    it is stuck like any other, and a push wakes.

    covers: E47
    """
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    var waiters = List[Int64](length=1, fill=1)
    pool.gil_waiters_addr = Int(waiters.unsafe_ptr())
    _stuck_lane(pool, 3)
    waiters[0] = 0
    pool.park_request(1, _request("/fast"))
    assert_true(pool.submit(1))
    assert_equal(pool.wakes_in_flight(0), 0)
    assert_equal(_next_slot(pool), 1)
    pool.put_response(1, OK("fast"))
    pool.complete(1)
    assert_equal(len(pool.drain_completions()), 1)
    _ = pool.take_response(1)
    var t1 = pool.submit_ns[1]
    for look in range(3):
        _ = pool.wake_aged(t1 + 1 + (3 + look) * _STUCK_T, _STUCK_T)
    pool.park_request(2, _request("/fast"))
    assert_true(pool.submit(2))
    assert_equal(pool.wakes_in_flight(0), 1)
    pool.gil_waiters_addr = 0
    _ = waiters


def test_a_burst_taken_late_is_not_stuck() raises:
    """The age that counts is the time since a thread TOOK the job, never
    since the push: at saturation the last job of a burst has waited its
    turn behind the others and is microseconds from done when the next
    burst arrives. The thread takes a job pushed two thresholds ago, the
    loop has not looked since, and the push wakes nobody.

    covers: E47
    """
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    pool.note_thread(0, 2)
    pool.note_parked(0, 1)
    pool.park_request(1, _request("/burst"))
    assert_true(pool.submit(1))
    # Two looks pass with the job still queued; the wake they send is the
    # age check's, retired here so the count below is the push's.
    var t0 = pool.submit_ns[1]
    for look in range(3):
        _ = pool.wake_aged(t0 + 1 + look * _STUCK_T, _STUCK_T)
    pool.note_parked(0, -1)
    sleep(0.0002)
    assert_equal(_next_slot(pool), 1)
    pool.note_parked(0, 1)
    assert_equal(pool.wakes_in_flight(0), 0)
    pool.park_request(2, _request("/burst"))
    assert_true(pool.submit(2))
    assert_equal(pool.wakes_in_flight(0), 0)


def test_the_lane_watch_counts_what_a_recount_finds() raises:
    """`LaneWatch` keeps running counts, and a count that drifted by one
    would leave a lane that never wakes early again, or always does, with
    nothing failing. Two thousand pushes, pops, answers and looks in a
    fixed pseudo-random order, each followed by a recount from the list of
    jobs that are out.

    covers: E47
    """
    var watch = LaneWatch()
    var queued = List[Int]()
    var taken = List[Int]()
    var pops = 0
    var now = 1_000
    var seed = 12_345
    var stuck_seen = 0
    for _ in range(2_000):
        seed = (seed * 1_103_515_245 + 12_345) % 2_147_483_648
        var step = (seed >> 8) % 8
        now += (seed >> 12) % 60
        # At most four out, or the queue only grows and nothing is stuck.
        if step < 3 and len(queued) + len(taken) < 4:
            queued.append(watch.push())
        elif step < 5 and len(queued) > 0:
            taken.append(queued.pop(0))
            pops += 1
        elif step < 7 and len(taken) > 0:
            # Answers come back in any order.
            watch.back(taken.pop((seed >> 16) % len(taken)))
        else:
            if watch.due(now, 100):
                watch.look(pops, now)
        var fresh = 0
        var since_mark = 0
        for number in queued:
            fresh += 1 if number >= watch.known else 0
            since_mark += 1 if number >= watch.mark else 0
        for number in taken:
            fresh += 1 if number >= watch.known else 0
            since_mark += 1 if number >= watch.mark else 0
        assert_equal(watch.out, len(queued) + len(taken))
        assert_equal(watch.fresh, fresh)
        assert_equal(watch.since_mark, since_mark)
        if watch.stuck(now, 100):
            stuck_seen += 1
            assert_equal(len(queued), 0)
    # The order above does reach the state the rule is about.
    assert_true(stuck_seen > 0)


def test_submit_wakes_nobody_while_a_sibling_spins() raises:
    """The lane's idle spinner sees the push itself; a wake beside it is a
    second thread woken for a job the spinner takes at once."""
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    pool.note_thread(0, 2)
    pool.note_parked(0, 1)
    pool.note_spinning(0, 1)
    pool.park_request(1, _request("/a"))
    assert_true(pool.submit(1))
    assert_equal(pool.wakes_in_flight(0), 0)
    assert_equal(_try_read(pool.submit_read), -1)
    # This thread, arriving beside a spinner, is refused a spin of its own
    # and parks at once — and its re-check after announcing finds the job.
    assert_equal(_next_slot(pool), 1)
    assert_equal(pool.spinner_count(0), 1)
    pool.note_spinning(0, -1)
    pool.note_parked(0, -1)
    pool.note_thread(0, -2)
    assert_equal(pool.spinner_count(0), 0)


def test_a_ring_being_drained_is_never_stalled() raises:
    """The progress rule. A ring whose pop count moved since the loop
    last looked wakes nobody, however old its head; a ring that has not
    moved for the threshold — counted from the later of the head's push
    and the last look that saw it move — does. The loop's clock is
    simulated from one real origin in 50 ms steps against a 100 ms
    threshold, so the real milliseconds between calls cannot cross a
    boundary. The stand-in sibling parks on the lane socket, so each wake
    is a datagram there, retired by the next `next_job`'s socket poll."""
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    comptime T = 100_000_000
    comptime MS = 1_000_000
    pool.note_thread(0, 2)
    pool.note_parked(0, 1)
    # The loop's first look, nothing pending: the ring is drained now.
    var t0 = perf_counter_ns()
    assert_equal(pool.wake_aged(t0, T), 0)
    for slot in range(3):
        pool.park_request(slot, _request("/q"))
        assert_true(pool.submit(slot))
    assert_equal(pool.wakes_in_flight(0), 0)
    # Nothing taken since: at 50 ms not stalled, at 150 ms stalled — one
    # wake, and no second while that one is owed.
    assert_equal(pool.wake_aged(t0 + 50 * MS, T), 0)
    assert_equal(pool.wake_aged(t0 + 150 * MS, T), 1)
    assert_equal(pool.wake_aged(t0 + 150 * MS + 1, T), 0)
    assert_equal(pool.wakes_in_flight(0), 1)
    # The busy thread (this one) takes jobs 0 and 1: the ring moved. Its
    # socket poll retires the wake on the way.
    pool.note_parked(0, -1)
    sleep(0.0002)
    assert_equal(_next_slot(pool), 0)
    assert_equal(_next_slot(pool), 1)
    assert_equal(pool.wakes_in_flight(0), 0)
    pool.note_parked(0, 1)
    # Job 2 is as old as job 0 was, but the ring moved since the loop's
    # 150 ms look: progress at 200 ms, and the stall is counted from
    # there — not at 250 ms, stalled at 310.
    assert_equal(pool.wake_aged(t0 + 200 * MS, T), 0)
    assert_equal(pool.wake_aged(t0 + 250 * MS, T), 0)
    assert_equal(pool.wake_aged(t0 + 310 * MS, T), 1)
    pool.note_parked(0, -1)
    sleep(0.0002)
    assert_equal(_next_slot(pool), 2)
    assert_equal(pool.wakes_in_flight(0), 0)
    # A push into a lane that just drained: the wait counts from the
    # push, not from the loop's last look — a job pushed at 390 ms into
    # a lane last seen moving at 400 ms is not stalled at 450 ms.
    pool.note_parked(0, 1)
    sleep(0.0001)
    pool.park_request(2, _request("/again"))
    assert_true(pool.submit(2))
    assert_equal(pool.wake_aged(t0 + 400 * MS, T), 0)
    assert_equal(pool.wake_aged(t0 + 450 * MS, T), 0)
    assert_equal(pool.wake_aged(t0 + 510 * MS, T), 1)
    pool.note_parked(0, -1)
    sleep(0.0002)
    assert_equal(_next_slot(pool), 2)
    assert_equal(pool.wakes_in_flight(0), 0)
    pool.note_thread(0, -2)


def test_on_a_free_threaded_interpreter_the_pool_wakes_eagerly_and_counts_from_the_push() raises:
    """`set_parallel(True)`, the free-threaded rule. A push beside a busy
    sibling wakes a parked thread anyway (an idle core there), and the
    ring the progress test left alone — moved since the loop's last look
    — is stalled once its head has waited the threshold since its push.
    The knob `M0_POOL_PARALLEL` wins over the wiring's answer."""
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    assert_false(pool.is_parallel())
    pool.set_parallel(True)
    assert_true(pool.is_parallel())
    comptime T = 100_000_000
    comptime MS = 1_000_000
    pool.note_thread(0, 2)
    pool.note_parked(0, 1)
    # A busy sibling is no reason not to wake here.
    pool.park_request(1, _request("/a"))
    assert_true(pool.submit(1))
    assert_equal(pool.wakes_in_flight(0), 1)
    pool.note_parked(0, -1)
    sleep(0.0002)
    assert_equal(_next_slot(pool), 1)
    assert_equal(pool.wakes_in_flight(0), 0)
    pool.note_parked(0, 1)
    # The stall check counts from the push whatever the progress.
    var t0 = perf_counter_ns()
    assert_equal(pool.wake_aged(t0, T), 0)
    for slot in range(2, 5):
        pool.park_request(slot, _request("/q"))
        assert_true(pool.submit(slot))
    # (One wake for the burst: the parked stand-in is owed one already.)
    assert_equal(pool.wakes_in_flight(0), 1)
    pool.note_parked(0, -1)
    sleep(0.0002)
    assert_equal(_next_slot(pool), 2)
    assert_equal(pool.wakes_in_flight(0), 0)
    pool.note_parked(0, 1)
    # The ring moved since the loop's look at t0; under the GIL rule the
    # count would start at 150 ms. Here job 3 has waited since its push.
    assert_equal(pool.wake_aged(t0 + 150 * MS, T), 1)
    assert_equal(pool.wakes_in_flight(0), 1)
    pool.note_parked(0, -1)
    sleep(0.0002)
    assert_equal(_next_slot(pool), 3)
    assert_equal(_next_slot(pool), 4)
    assert_equal(pool.wakes_in_flight(0), 0)
    pool.note_thread(0, -2)
    # The knob: forced off, the wiring cannot turn it on.
    _ = setenv("M0_POOL_PARALLEL", "0", True)
    var forced = OffloadPool(8)
    _ = setenv("M0_POOL_PARALLEL", "", True)
    forced.set_parallel(True)
    assert_false(forced.is_parallel())


def test_a_gil_free_lane_wakes_a_sibling_behind_a_draining_ring() raises:
    """A Mojo mount's lane, beside a Python lane in one pool. Both get the
    same history: two threads, one parked, three jobs pushed, one taken, so
    each ring has MOVED since the loop's last look. The Python lane is left
    alone (the progress rule: a sibling would queue for the GIL). The
    GIL-free lane gets its parked sibling woken, because its head has waited
    past `POOL_FREE_WAKE_AGE_NS` since its push -- at 50 ms on a clock whose
    GIL threshold is 100 ms, so both halves are pinned: counting from the
    push, and the lower threshold. Without them `/native/search` ran on one
    of four threads. `submit` stays elastic on both lanes: a push beside a
    busy thread wakes nobody, which is what keeps a trivial Mojo route at
    one thread's rate. `M0_POOL_PARALLEL=0` puts the GIL rule back.

    covers: M25
    """
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    comptime T = 100_000_000
    comptime MS = 1_000_000
    pool.add_lane(String(""))
    pool.add_lane(String("/native"))
    pool.set_lane_gil_free(1)
    assert_false(pool.is_lane_gil_free(0))
    assert_true(pool.is_lane_gil_free(1))
    assert_true(POOL_FREE_WAKE_AGE_NS < 50 * MS)
    for lane in range(2):
        pool.note_thread(lane, 2)
        pool.note_parked(lane, 1)
    var t0 = perf_counter_ns()
    assert_equal(pool.wake_aged(t0, T), 0)
    for slot in range(3):
        pool.park_request(slot, _request("/q"))
        assert_true(pool.submit(slot, String("/q")))
        pool.park_request(slot + 3, _request("/native/q"))
        assert_true(pool.submit(slot + 3, String("/native/q")))
    # Elastic submit on both: a thread of each lane is busy.
    assert_equal(pool.wakes_in_flight(0), 0)
    assert_equal(pool.wakes_in_flight(1), 0)
    # The busy threads take one job each: both rings moved.
    assert_equal(_next_slot(pool, 0), 0)
    assert_equal(_next_slot(pool, 1), 3)
    assert_equal(pool.wake_aged(t0 + 50 * MS, T), 1)
    assert_equal(pool.wakes_in_flight(0), 0)
    assert_equal(pool.wakes_in_flight(1), 1)
    # One wake per parked thread, however many passes find the head old.
    assert_equal(pool.wake_aged(t0 + 60 * MS, T), 0)
    # The woken sibling takes the rest; its socket poll retires the wake.
    pool.note_parked(1, -1)
    sleep(0.0002)
    assert_equal(_next_slot(pool, 1), 4)
    assert_equal(_next_slot(pool, 1), 5)
    assert_equal(pool.wakes_in_flight(1), 0)
    assert_equal(_next_slot(pool, 0), 1)
    assert_equal(_next_slot(pool, 0), 2)
    pool.note_parked(0, -1)
    for lane in range(2):
        pool.note_thread(lane, -2)

    # The knob: forced to the GIL rule, a marked lane is an ordinary one.
    _ = setenv("M0_POOL_PARALLEL", "0", True)
    var forced = OffloadPool(8)
    _ = setenv("M0_POOL_PARALLEL", "", True)
    forced.add_lane(String(""))
    forced.add_lane(String("/native"))
    forced.set_lane_gil_free(1)
    assert_false(forced.is_lane_gil_free(1))
    forced.note_thread(1, 2)
    forced.note_parked(1, 1)
    var t1 = perf_counter_ns()
    assert_equal(forced.wake_aged(t1, T), 0)
    for slot in range(2):
        forced.park_request(slot, _request("/native/q"))
        assert_true(forced.submit(slot, String("/native/q")))
    assert_equal(_next_slot(forced, 1), 0)
    assert_equal(forced.wake_aged(t1 + 50 * MS, T), 0)
    assert_equal(forced.wakes_in_flight(1), 0)
    assert_equal(_next_slot(forced, 1), 1)
    forced.note_parked(1, -1)
    forced.note_thread(1, -2)


def test_the_idle_spin_follows_its_measurement_knob() raises:
    """`M0_POOL_SPIN_US` overrides `POOL_SPIN_NS`, in microseconds, read once
    when the pool is built. Four records described this knob for a week
    while nothing read it; this is what keeps it read. A value that does not
    parse, or a negative one, keeps the default rather than spinning for
    nothing or forever."""
    _ = setenv("M0_POOL_SPIN_US", "", True)
    assert_equal(OffloadPool(4).spin_ns(), POOL_SPIN_NS)
    _ = setenv("M0_POOL_SPIN_US", "0", True)
    assert_equal(OffloadPool(4).spin_ns(), 0)
    _ = setenv("M0_POOL_SPIN_US", "250", True)
    assert_equal(OffloadPool(4).spin_ns(), 250_000)
    _ = setenv("M0_POOL_SPIN_US", "ten", True)
    assert_equal(OffloadPool(4).spin_ns(), POOL_SPIN_NS)
    _ = setenv("M0_POOL_SPIN_US", "-5", True)
    assert_equal(OffloadPool(4).spin_ns(), POOL_SPIN_NS)
    _ = setenv("M0_POOL_SPIN_US", "", True)


def test_the_wait_is_bounded_only_while_a_job_is_pending() raises:
    """`jobs_pending` is what `_wait_for_events` consults to cap its
    timeout at `POOL_WAKE_WAIT_MS`: false with empty rings (the loop keeps
    its second), true from a push until the pop."""
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    assert_false(pool.jobs_pending())
    pool.park_request(3, _request("/a"))
    assert_true(pool.submit(3))
    assert_true(pool.jobs_pending())
    assert_equal(_next_slot(pool), 3)
    assert_false(pool.jobs_pending())


comptime _QUEUE_T = 1_000_000_000
"""The queue tests' timeout, a second; its tenth is the target."""
comptime _QUEUE_STEP = _QUEUE_T // 100


def _queue_at(mut pool: OffloadPool, slot: Int, at: Int, path: String = "/q") raises:
    """Submit `slot`'s job as if it had been at `at`."""
    pool.park_request(slot, _request(path))
    assert_true(pool.submit(slot, path))
    pool.submit_ns[slot] = at


def _overdue(mut pool: OffloadPool, now: Int) raises -> List[Int]:
    """The loop's look at `now`: the slots it took back, each answered and
    released, so its number leaves the lane's books as the loop has it."""
    var slots = List[Int]()
    pool.take_overdue(now, _QUEUE_T, slots)
    for i in range(len(slots)):
        assert_true(
            Bool(pool.requests[pool._held_entry(slots[i])]),
            "a refused job's request was gone",
        )
        pool.discard(slots[i])
    return slots^


def test_a_job_that_waited_the_timeout_is_taken_back() raises:
    """A job no thread has taken is the loop's again once it has waited the
    whole timeout, oldest first, whatever the queue looks like and with
    every thread inside a view; one pushed later stays until its own time.

    covers: E49
    """
    var pool = OffloadPool(8)
    if not pool.ring_active():
        return
    pool.note_thread(0, 4)
    var t0 = 1_000_000_000_000
    _queue_at(pool, 1, t0)
    _queue_at(pool, 2, t0 + 5)
    assert_equal(len(_overdue(pool, t0 + _QUEUE_T - 1)), 0)
    var first = _overdue(pool, t0 + _QUEUE_T)
    assert_equal(len(first), 1)
    assert_equal(first[0], 1)
    assert_equal(_next_slot(pool), 2)
    assert_equal(len(_overdue(pool, t0 + 2 * _QUEUE_T)), 0)


def test_a_request_is_timed_from_its_arrival_under_the_eager_rules_too() raises:
    """`M0_POOL_ELASTIC=0` turns the wake rules off and not the clock: a
    request parked a moment ago has waited a moment. Unstamped, it read as
    having waited since the clock began and was refused at the first look."""
    _ = setenv("M0_POOL_ELASTIC", "0", True)
    var pool = OffloadPool(8)
    _ = setenv("M0_POOL_ELASTIC", "", True)
    if not pool.ring_active():
        return
    assert_false(pool.elastic_active())
    pool.note_thread(0, 1)
    pool.park_request(1, _request("/q"))
    assert_true(pool.submit(1))
    var now = perf_counter_ns()
    assert_equal(len(_overdue(pool, now)), 0)
    assert_equal(len(_overdue(pool, now + _QUEUE_T)), 1)


def test_a_burst_that_drains_inside_the_timeout_is_refused_nothing() raises:
    """32 requests at once for a 200 ms view on eight threads: the last
    eight wait 600 ms, six times the target, and every one is served. A
    burst makes a queue that drains, and the timeout is a second."""
    var pool = OffloadPool(32)
    if not pool.ring_active():
        return
    pool.note_thread(0, 8)
    var t0 = 1_000_000_000_000
    for slot in range(32):
        _queue_at(pool, slot, t0)
    var served = 0
    for look in range(100):
        var now = t0 + look * _QUEUE_STEP
        if look % 20 == 0:
            for _ in range(min(8, 32 - served)):
                assert_equal(_next_slot(pool), served)
                served += 1
        assert_equal(len(_overdue(pool, now)), 0, "a burst was refused")
    assert_equal(served, 32)


def _stand(mut pool: OffloadPool, t0: Int, depth: Int) raises -> Int:
    """Overload, up to the moment the queue is found to stand: a job pushed
    and one taken each step, `depth` always queued, so the head has waited
    `depth` steps at every look, past the target and well short of the
    timeout. Returns the look at which the timeout has passed, not taken
    yet. Slot numbers go round 0 to 63."""
    var pushed = 0
    for back in range(depth):
        _queue_at(pool, pushed % 64, t0 - (depth - back) * _QUEUE_STEP)
        pushed += 1
    for look in range(100):
        var now = t0 + look * _QUEUE_STEP
        assert_equal(len(_overdue(pool, now)), 0, "refused before the queue had stood a timeout")
        pool.discard(_next_slot(pool))
        _queue_at(pool, pushed % 64, now)
        pushed += 1
    return t0 + _QUEUE_T


def test_a_standing_queue_is_held_to_the_target() raises:
    """Overload makes a queue that stands: once its head has waited past
    the target at every look for a whole timeout, every job past the target
    is taken back, and so is each that passes it from then on, though none
    had waited a third of the timeout. A timeout with nothing refused ends
    it: the next queue is judged from its beginning."""
    var pool = OffloadPool(64)
    if not pool.ring_active():
        return
    pool.note_thread(0, 1)
    var now = _stand(pool, 1_000_000_000_000, 30)
    # Queued: one job a step for 30 steps, so 20 have waited past ten.
    var taken = _overdue(pool, now)
    assert_equal(len(taken), 20)
    var head = -1
    assert_true(pool.job_rings[0].peek(head))
    assert_equal(pool.submit_ns[head], now - 10 * _QUEUE_STEP)
    # A step on, the next has passed it too.
    assert_equal(len(_overdue(pool, now + _QUEUE_STEP)), 1)

    # The threads catch up: the queue empties, and a timeout goes by.
    while not pool.job_rings[0].is_empty():
        pool.discard(_next_slot(pool))
    var later = now + _QUEUE_STEP + _QUEUE_T
    assert_equal(len(_overdue(pool, later)), 0)
    for slot in range(8):
        _queue_at(pool, slot, later)
    for look in range(50):
        assert_equal(
            len(_overdue(pool, later + look * _QUEUE_STEP)), 0,
            "a new queue was refused as the old one's",
        )


def test_a_queue_that_falls_to_the_target_no_longer_stands() raises:
    """The head's wait has to be past the target at EVERY look for a
    timeout. Each look that finds it at or under the target starts the
    count again, so a server that keeps catching up refuses nothing."""
    var pool = OffloadPool(64)
    if not pool.ring_active():
        return
    pool.note_thread(0, 1)
    var t0 = 1_000_000_000_000
    for wave in range(5):
        var start = t0 + wave * 60 * _QUEUE_STEP
        for slot in range(8):
            _queue_at(pool, slot, start)
        for look in range(55):
            assert_equal(
                len(_overdue(pool, start + look * _QUEUE_STEP)), 0,
                "a wave that drained was refused",
            )
        for _ in range(8):
            pool.discard(_next_slot(pool))
        # Nothing looks while the ring is empty; the next wave's first look
        # finds its head fresh.


def test_a_look_at_an_empty_ring_ends_the_queue() raises:
    """A queue that was taken to nothing is over, though nobody saw its head
    fresh again: the next one, first looked at when it is already past the
    target, is not the old one still standing."""
    var pool = OffloadPool(64)
    if not pool.ring_active():
        return
    pool.note_thread(0, 1)
    var t0 = 1_000_000_000_000
    _queue_at(pool, 1, t0)
    assert_equal(len(_overdue(pool, t0 + 50 * _QUEUE_STEP)), 0)
    pool.discard(_next_slot(pool))
    assert_equal(len(_overdue(pool, t0 + 60 * _QUEUE_STEP)), 0)
    for slot in range(2, 6):
        _queue_at(pool, slot, t0 + 100 * _QUEUE_STEP)
    assert_equal(
        len(_overdue(pool, t0 + 150 * _QUEUE_STEP)), 0,
        "a new queue was refused as the old one's",
    )


def test_a_standing_queue_keeps_a_job_for_each_thread() raises:
    """Behind views longer than the target every queued job is past it, and
    a thread that came back to an empty ring would wait for the next
    request. One job for each of the lane's threads is left, until it has
    waited the timeout like any other."""
    var pool = OffloadPool(64)
    if not pool.ring_active():
        return
    pool.note_thread(0, 4)
    var now = _stand(pool, 1_000_000_000_000, 30)
    # 26 of the 30 could go by depth and 20 by age: age decides.
    assert_equal(len(_overdue(pool, now)), 20)
    # Nobody comes back for a while: all ten pass the target, six go.
    assert_equal(len(_overdue(pool, now + 20 * _QUEUE_STEP)), 6)
    assert_equal(len(_overdue(pool, now + 60 * _QUEUE_STEP)), 0)
    # The four left were pushed 4 to 1 steps before `now`.
    assert_equal(len(_overdue(pool, now + _QUEUE_T)), 4)


def test_each_lane_is_judged_by_its_own_queue() raises:
    """One mount's overload refuses nothing of another's: a lane's head,
    its standing and its threads are its own."""
    var pool = OffloadPool(64)
    if not pool.ring_active():
        return
    pool.add_lane("/slow")
    pool.add_lane("")
    pool.note_thread(0, 1)
    pool.note_thread(1, 1)
    var t0 = 1_000_000_000_000
    for slot in range(4):
        _queue_at(pool, slot, t0, "/slow/x")
    _queue_at(pool, 40, t0 + _QUEUE_T - 5 * _QUEUE_STEP, "/fast")
    _queue_at(pool, 41, t0 + _QUEUE_T - 5 * _QUEUE_STEP, "/fast")
    var taken = _overdue(pool, t0 + _QUEUE_T)
    assert_equal(len(taken), 4)
    for i in range(4):
        assert_equal(taken[i], i)
    assert_equal(len(_overdue(pool, t0 + _QUEUE_T + 10 * _QUEUE_STEP)), 0)
    assert_equal(_next_slot(pool, 1), 40)


def test_a_pool_holds_every_job_it_was_built_for() raises:
    """A pool built for more than `OFFLOAD_MAX_INFLIGHT` jobs has rings as
    deep: under a queue timeout a request must never find one full, which
    would run it on the loop that does the timing. Both ways: every job is
    taken and every completion read. On the first lane, whose ring the pool
    is built with, and on one added after it."""
    var jobs = 600
    var pool = OffloadPool(jobs, jobs)
    if not pool.ring_active():
        return
    pool.add_lane("/a")
    pool.add_lane("/m")
    # A loop in the middle of a pass: one that waits is poked for every
    # completion, and Linux's channel is full at 555 with nobody reading.
    pool.set_loop_parked(False)
    var paths: List[String] = ["/a/x", "/m/x"]
    for lane in range(2):
        for slot in range(jobs):
            pool.park_request(slot, _request(paths[lane]))
            assert_true(
                pool.submit(slot, paths[lane]), "the ring filled before the pool"
            )
        for slot in range(jobs):
            assert_equal(_next_slot(pool, lane), slot)
            pool.put_response(slot, OK("ok", "text/plain"))
            pool.complete(slot)
        var done = List[Int]()
        pool.drain_completions_into(done, False)
        assert_equal(len(done), jobs)
        for slot in range(jobs):
            _ = pool.take_response(slot)


def test_a_queue_timeout_bounds_the_wait_under_the_eager_rules_too() raises:
    """With `M0_POOL_ELASTIC=0` a pending job already has its wake, so the
    loop slept its full second on top of it, and would look at a timed
    queue once a second. A timed queue is a reason to look."""
    _ = setenv("M0_POOL_ELASTIC", "0", True)
    var pool = OffloadPool(8)
    _ = setenv("M0_POOL_ELASTIC", "", True)
    if not pool.ring_active():
        return
    pool.park_request(3, _request("/a"))
    assert_true(pool.submit(3))
    assert_false(pool.jobs_pending())
    assert_true(pool.jobs_pending(timed=True))
    assert_equal(_next_slot(pool), 3)
    assert_false(pool.jobs_pending(timed=True))


def test_the_loop_looks_when_a_heads_threshold_runs_out() raises:
    """The look's timing (`OffloadPool.next_look`). A job pushed beside a
    busy thread wakes nobody at the push -- the elastic rule -- and the
    loop's next look must come when that head's threshold runs out: its
    push plus `POOL_FREE_WAKE_AGE_NS` on a GIL-free lane, plus the GIL
    threshold on a GIL lane. It came at the next pass instead, and an idle
    loop passed once per `POOL_WAKE_WAIT_MS`, so a fast request that met
    one slow view waited 1.3 ms whatever its threshold.

    Each deadline is offered ONCE: a look before it wakes nobody and
    leaves it standing, the look at it wakes the parked sibling, and a
    judged deadline is not offered again while its head stands -- or a
    lane whose threads are all busy would turn every wait into a spin. A
    ring a GIL lane is draining is offered a look one threshold after
    now, since the look will count the move as progress. And no look is
    offered where no wake is owed: under the eager rules
    (`M0_POOL_ELASTIC=0`) the push woke a thread itself, and a head the
    lane's spinner took leaves nothing to look at -- the look scheduled
    for it wakes nobody. The clock is simulated from one real origin,
    far enough apart that real time between calls cannot cross a
    boundary.

    covers: E37
    """
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    comptime T = 100_000_000
    pool.add_lane(String(""))
    pool.add_lane(String("/native"))
    pool.set_lane_gil_free(1)
    for lane in range(2):
        pool.note_thread(lane, 2)
        pool.note_parked(lane, 1)
    var t0 = perf_counter_ns()
    assert_equal(pool.wake_aged(t0, T), 0)
    # Nothing pending: nothing to look at.
    assert_equal(pool.next_look(t0, T), 0)
    pool.park_request(1, _request("/q"))
    assert_true(pool.submit(1, String("/q")))
    pool.park_request(2, _request("/native/q"))
    assert_true(pool.submit(2, String("/native/q")))
    # Beside a busy thread the push wakes nobody, on either lane.
    assert_equal(pool.wakes_in_flight(0), 0)
    assert_equal(pool.wakes_in_flight(1), 0)
    var gil_due = pool.submitted_ns(1) + T
    var free_due = pool.submitted_ns(2) + POOL_FREE_WAKE_AGE_NS
    assert_true(free_due < gil_due)
    # The earliest deadline is the GIL-free head's: its push plus 10 µs.
    assert_equal(pool.next_look(t0, T), free_due)
    # A look before it wakes nobody, and the deadline stands.
    assert_equal(pool.wake_aged(free_due - 1, T), 0)
    assert_equal(pool.next_look(free_due - 1, T), free_due)
    # The look at it wakes the parked sibling.
    assert_equal(pool.wake_aged(free_due, T), 1)
    assert_equal(pool.wakes_in_flight(1), 1)
    # Judged: not offered again, though its head stands until the woken
    # thread takes it. The GIL lane's deadline is next, and the same.
    assert_equal(pool.next_look(free_due + 1, T), gil_due)
    assert_equal(pool.wake_aged(gil_due, T), 1)
    assert_equal(pool.wakes_in_flight(0), 1)
    assert_equal(pool.next_look(gil_due + 1, T), 0)
    # The woken threads take their jobs; each one's socket poll retires
    # its wake.
    for lane in range(2):
        pool.note_parked(lane, -1)
    sleep(0.0002)
    assert_equal(_next_slot(pool, 1), 2)
    assert_equal(_next_slot(pool, 0), 1)
    assert_equal(pool.wakes_in_flight(0), 0)
    assert_equal(pool.wakes_in_flight(1), 0)
    for lane in range(2):
        pool.note_thread(lane, -2)

    # A GIL lane being drained: looked at one threshold after now, where
    # the look will see the move and count the wait from itself.
    var drained = OffloadPool(8)
    drained.note_thread(0, 2)
    drained.note_parked(0, 1)
    var t1 = perf_counter_ns()
    assert_equal(drained.wake_aged(t1, T), 0)
    for slot in range(2):
        drained.park_request(slot, _request("/q"))
        assert_true(drained.submit(slot))
    assert_equal(_next_slot(drained), 0)
    var t2 = t1 + 50_000_000
    assert_equal(drained.next_look(t2, T), t2 + T)
    assert_equal(drained.wake_aged(t2, T), 0)
    assert_equal(drained.next_look(t2 + 1, T), t2 + T)
    assert_equal(_next_slot(drained), 1)
    drained.note_parked(0, -1)
    drained.note_thread(0, -2)

    # The lane's spinner takes the head itself: the look scheduled for it
    # finds nothing and wakes nobody.
    var spun = OffloadPool(8)
    spun.set_lane_gil_free(0)
    spun.note_thread(0, 3)
    spun.note_parked(0, 1)
    spun.note_spinning(0, 1)
    var t3 = perf_counter_ns()
    assert_equal(spun.wake_aged(t3, T), 0)
    spun.park_request(4, _request("/q"))
    assert_true(spun.submit(4))
    assert_equal(spun.wakes_in_flight(0), 0)
    var spun_due = spun.submitted_ns(4) + POOL_FREE_WAKE_AGE_NS
    assert_equal(spun.next_look(t3, T), spun_due)
    assert_equal(_next_slot(spun), 4)
    assert_equal(spun.next_look(spun_due, T), 0)
    assert_equal(spun.wake_aged(spun_due, T), 0)
    assert_equal(spun.wakes_in_flight(0), 0)
    spun.note_spinning(0, -1)
    spun.note_parked(0, -1)
    spun.note_thread(0, -3)

    # The eager rules: the push wakes the parked thread itself, and the
    # loop is offered no look.
    _ = setenv("M0_POOL_ELASTIC", "0", True)
    var eager = OffloadPool(8)
    _ = setenv("M0_POOL_ELASTIC", "", True)
    assert_false(eager.elastic_active())
    eager.note_parked(0, 1)
    eager.park_request(1, _request("/a"))
    assert_true(eager.submit(1))
    assert_equal(eager.wakes_in_flight(0), 1)
    assert_equal(eager.next_look(perf_counter_ns(), T), 0)
    eager.note_parked(0, -1)
    sleep(0.0002)
    assert_equal(_next_slot(eager), 1)


struct WaitRecordingBackend(EventLoopBackend):
    """A backend that reports no events and records how each wait was
    asked for: `wait`'s milliseconds, or `wait_ns`'s nanoseconds."""

    var ms: List[Int]
    var ns: List[Int]

    def __init__(out self):
        self.ms = List[Int]()
        self.ns = List[Int]()

    def wait(mut self, timeout_ms: Int) raises -> Int:
        self.ms.append(timeout_ms)
        return 0

    def wait_ns(mut self, timeout_ns: Int) raises -> Int:
        self.ns.append(timeout_ns)
        return 0

    def event_ident(self, i: Int) -> UInt:
        return 0

    def event_filter(self, i: Int) -> Int16:
        return 0

    def event_flags(self, i: Int) -> UInt16:
        return 0

    def event_data(self, i: Int) -> Int:
        return 0

    def add_read_listen(mut self, fd: Int) raises:
        pass

    def add_read(mut self, fd: Int) raises:
        pass

    def watch_read(mut self, fd: Int) raises:
        pass

    def try_add_read(mut self, fd: Int):
        pass

    def add_write_oneshot(mut self, fd: Int) raises:
        pass

    def try_add_write_oneshot(mut self, fd: Int):
        pass

    def try_delete_read(mut self, fd: Int):
        pass

    def try_delete_write(mut self, fd: Int):
        pass

    def try_add_timer(mut self, ident: UInt, timeout_ms: Int):
        pass

    def try_delete_timer(mut self, ident: UInt):
        pass


def test_an_idle_loop_waits_for_a_pending_heads_deadline() raises:
    """`_wait_for_events` is where the look's timing reaches the kernel.
    Rings empty, the wait is the caller's, in milliseconds. A job pending
    beside a busy thread of a GIL-free lane: the wait is `wait_ns`, ending
    at the head's deadline, no later than `POOL_FREE_WAKE_AGE_NS` after its
    push -- where it was `POOL_WAKE_WAIT_MS`. Once the look has judged that
    deadline (it woke the parked sibling), the wait falls back to
    `POOL_WAKE_WAIT_MS` rather than being offered the same deadline, a
    wait of nothing, on every pass."""
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    pool.set_lane_gil_free(0)
    pool.note_thread(0, 2)
    pool.note_parked(0, 1)
    var config = ServerConfig()
    config.max_connections = 8
    var st = LoopState(
        Fd(-1), config, String(""), True, offload_addr=pool.addr()
    )
    var backend = WaitRecordingBackend()
    _ = _wait_for_events(backend, st, 1000)
    assert_equal(len(backend.ms), 1)
    assert_equal(backend.ms[0], 1000)
    assert_equal(len(backend.ns), 0)
    # A job beside the busy thread: nobody woken at the push, and a look
    # at the push finds it fresh. The look is given the push's own clock,
    # not a later one: the threshold is `POOL_FREE_WAKE_AGE_NS`, 10 us, and
    # a test thread paused that long between the two lines aged the job
    # (seen on the macOS runner, 2026-10-02).
    pool.park_request(1, _request("/a"))
    assert_true(pool.submit(1))
    assert_equal(pool.wakes_in_flight(0), 0)
    assert_equal(st.offload.wake_aged(pool.submitted_ns(1)), 0)
    var before = perf_counter_ns()
    _ = _wait_for_events(backend, st, 1000)
    assert_equal(len(backend.ms), 1, "the wait was not timed to the head")
    assert_equal(len(backend.ns), 1)
    var left = pool.submitted_ns(1) + POOL_FREE_WAKE_AGE_NS - before
    assert_true(backend.ns[0] <= (left if left > 0 else 0))
    # The look at the deadline wakes the sibling; judged, the deadline is
    # not offered again, and the wait is the pool's fallback cadence.
    sleep(0.0001)
    assert_equal(st.offload.wake_aged(perf_counter_ns()), 1)
    _ = _wait_for_events(backend, st, 1000)
    assert_equal(len(backend.ns), 1, "a judged deadline was offered again")
    assert_equal(len(backend.ms), 2)
    assert_equal(backend.ms[1], POOL_WAKE_WAIT_MS)
    pool.note_parked(0, -1)
    sleep(0.0002)
    assert_equal(_next_slot(pool), 1)
    assert_equal(pool.wakes_in_flight(0), 0)
    _ = _wait_for_events(backend, st, 1000)
    assert_equal(backend.ms[2], 1000)
    pool.note_thread(0, -2)


def test_the_platform_backend_waits_in_nanoseconds() raises:
    """`wait_ns` on the backend this build serves on keeps its
    nanoseconds: the best of twenty 100 µs waits is at least 90 µs (not
    rounded to nothing, a spin) and under 900 µs (not rounded up to
    `epoll_wait`'s millisecond, the timing the look exists for). On Linux
    this is `epoll_pwait2` by syscall number, and nothing else runs it
    before a request does: an argument out of place is a refusal the
    backend answers by falling back, which serves, silently, at the old
    cadence. A kernel older than 5.11 fails the second bound by design."""
    var backend = PlatformBackend()
    var best = 1_000_000_000
    for _ in range(20):
        var t0 = perf_counter_ns()
        var n = backend.wait_ns(100_000)
        var took = perf_counter_ns() - t0
        assert_equal(n, 0)
        if took < best:
            best = took
    assert_true(best >= 90_000, "a 100 µs wait returned in " + String(best) + " ns")
    assert_true(
        best < 900_000,
        "a 100 µs wait took " + String(best) + " ns: rounded up to a millisecond",
    )


def test_elastic_off_restores_the_chained_wake() raises:
    """`M0_POOL_ELASTIC=0`, the A/B arm: every push into a parked lane
    wakes, a thread that takes a job wakes a sibling for the rest, the
    loop's age check does nothing and the wait is never bounded — the
    rules of 2026-09-05, verbatim."""
    _ = setenv("M0_POOL_ELASTIC", "0", True)
    var pool = OffloadPool(8)
    _ = setenv("M0_POOL_ELASTIC", "", True)
    if not pool.ring_active():
        return
    assert_false(pool.elastic_active())
    pool.note_thread(0, 2)
    pool.note_parked(0, 1)
    pool.park_request(1, _request("/a"))
    assert_true(pool.submit(1))
    # A busy sibling is no reason not to wake here.
    assert_equal(pool.wakes_in_flight(0), 1)
    assert_false(pool.jobs_pending())
    pool.park_request(2, _request("/b"))
    assert_true(pool.submit(2))
    assert_equal(pool.wakes_in_flight(0), 1)
    # This thread's socket poll eats the wake, it takes job 1, and the
    # chain sends the wake the parked sibling is owed for job 2.
    assert_equal(_next_slot(pool), 1)
    assert_equal(pool.wakes_in_flight(0), 1)
    sleep(0.002)
    assert_equal(pool.wake_aged(perf_counter_ns(), 0), 0)
    pool.note_parked(0, -1)
    pool.note_thread(0, -2)
    assert_equal(_next_slot(pool), 2)
    pool.stop(1)
    assert_equal(_next_slot(pool), -1)
    assert_equal(pool.wakes_in_flight(0), 0)


def test_complete_wakes_only_a_parked_loop() raises:
    """The pool thread's half: push, then read the loop's flag, then poke.
    The flag starts SET (the inversion's driver never clears it), so a
    fresh pool pokes on every completion; a loop inside a pass clears it
    and the completion waits in memory, syscall-free."""
    var pool = OffloadPool(8)
    if not pool.ring_active():
        return
    assert_true(pool.loop_parked())
    pool.complete(3)
    assert_equal(_try_read(pool.complete_read), 8)
    var done = pool.drain_completions(read_fd=False)
    assert_equal(len(done), 1)
    assert_equal(done[0], 3)

    pool.set_loop_parked(False)
    pool.complete(4)
    assert_equal(_try_read(pool.complete_read), -1)
    assert_true(pool.done_pending())
    done = pool.drain_completions()
    assert_equal(len(done), 1)
    assert_equal(done[0], 4)
    assert_false(pool.done_pending())

    # A wake read by the drain itself is skipped, not served as slot -2.
    pool.set_loop_parked(True)
    pool.complete(5)
    done = pool.drain_completions()
    assert_equal(len(done), 1)
    assert_equal(done[0], 5)


def test_a_wake_datagram_is_not_a_job() raises:
    """A pool thread that reads a wake goes back to its ring; it never
    serves slot -2, and a pill queued behind a stale wake still ends it."""
    var pool = OffloadPool(8)
    if not pool.ring_active():
        return
    pool.note_parked(0, 1)
    pool.park_request(1, _request("/a"))
    assert_true(pool.submit(1))
    pool.note_parked(0, -1)
    # The socket poll and the ring pop both happen inside next_job, and
    # whichever order they land in the answer is the job, never the wake.
    assert_equal(_next_slot(pool), 1)
    assert_equal(pool.wakes_in_flight(0), 0)
    pool.stop(1)
    assert_equal(_next_slot(pool), -1)


struct _InlineApp(HTTPService):
    """Counts the requests the loop ran itself."""

    var calls: Int

    def __init__(out self):
        self.calls = 0

    def func(mut self, req: HTTPRequest) raises -> HTTPResponse:
        self.calls += 1
        return OK(String("inline"))


def test_a_request_waits_for_an_executor_lane_and_for_no_other() raises:
    """Past the bound a request for an executor's lane waits (SPEC L39):
    run on the loop it was the executor's `run_until_complete` there. A
    pool thread's lane still falls back to the loop, as it did. And once
    one request waits, the next waits behind it though room has appeared."""
    var pool = OffloadPool(8)
    var state = OffloadLoopState(pool.addr(), 8)
    state.inflight = OFFLOAD_MAX_INFLIGHT
    assert_false(state.must_wait("/x"), "a pool thread's lane was made to wait")
    pool.enable_base_stream_ack()
    assert_true(state.must_wait("/x"))
    state.inflight = 0
    assert_false(state.must_wait("/x"), "a request waited with room and nobody ahead")
    state.hold_waiting(3, _request("/first"))
    assert_true(state.must_wait("/x"), "a request overtook one that was waiting")
    assert_equal(state.waiting_count(), 1)
    assert_equal(state.next_waiting(), 3)
    assert_equal(state.take_waiting().uri.path, "/first")
    assert_equal(state.waiting_count(), 0)
    assert_false(OffloadLoopState(0, 8).must_wait("/x"))
    # `pool` must outlive the state that holds its address.
    _ = pool.capacity


def test_a_lone_executor_takes_as_many_requests_as_the_loop_has_connections() raises:
    """L43: a connection has one request in flight at most, so a loop whose
    one lane is an executor's holds a job for each, up to a cap that keeps
    a server asked for tens of thousands of connections from reserving a
    request and a response for every one. A pool built without the rule
    keeps 256. What `M0_EXECUTOR_INFLIGHT` asked for replaces the cap,
    never the connections."""
    assert_equal(executor_inflight(1024), 1024)
    assert_equal(executor_inflight(64), 64)
    assert_equal(executor_inflight(100000), EXECUTOR_MAX_INFLIGHT)
    assert_equal(executor_inflight(1024, 256), 256)
    assert_equal(executor_inflight(300, 4096), 300)
    assert_equal(executor_inflight(100000, 4096), 4096)
    assert_equal(executor_inflight(1024, -1), 1024)
    var pool = OffloadPool(1024, executor_inflight(1024))
    assert_equal(pool.job_entries(), 1024)
    var state = OffloadLoopState(pool.addr(), 1024)
    state.inflight = OFFLOAD_MAX_INFLIGHT
    assert_true(state.accepting(), "a lone executor's loop stopped at the pool's bound")
    state.inflight = 1024
    assert_false(state.accepting())
    var plain = OffloadPool(1024)
    assert_equal(plain.job_entries(), OFFLOAD_MAX_INFLIGHT)
    # Each pool must outlive the state that holds its address.
    _ = pool.capacity
    _ = plain.capacity


def test_a_refused_batch_waits_ahead_of_what_already_waits() raises:
    """A submit batch the channel refused is taken back to wait, never run
    on the loop: its requests give their entries back, leave `inflight`,
    and stand in their own order ahead of a request that was already
    waiting, since they are older (`_hold_unsent`, SPEC L39). The stderr
    line is the refusal's, never the full executor's."""
    var pool = OffloadPool(8)
    pool.enable_base_stream_ack()
    var config = ServerConfig()
    config.max_connections = 8
    var st = LoopState(
        Fd(-1), config, String(""), True, offload_addr=pool.addr()
    )
    var free_before = len(pool.free_entries)
    var late = st.provision_pool.borrow()
    st.offload.hold_waiting(late, _request("/late"))
    st.offload.offloaded[late] = True
    var batch = List[Int]()
    for i in range(2):
        var slot = st.provision_pool.borrow()
        pool.park_request(slot, _request("/batch" + String(i)))
        st.offload.offloaded[slot] = True
        st.offload.inflight += 1
        batch.append(slot)
    _hold_unsent(st, batch)
    # Each notice is its own cause's: the request that waited with room did
    # not say the executor had all it takes, and the refusal said itself.
    assert_true(
        st.offload.waiting_notice.byte_length() > 0,
        "a request that waited with room said the executor was full",
    )
    assert_equal(
        st.offload.refusal_notice.byte_length(), 0,
        "a refused batch put back to wait was not announced",
    )
    assert_equal(st.offload.inflight, 0)
    assert_equal(len(pool.free_entries), free_before, "a refused job kept its entry")
    assert_equal(st.offload.waiting_count(), 3)
    assert_true(st.offload.offloaded[batch[0]] and st.offload.offloaded[batch[1]])
    assert_equal(st.offload.next_waiting(), batch[0])
    assert_equal(st.offload.take_waiting().uri.path, "/batch0")
    assert_equal(st.offload.next_waiting(), batch[1])
    assert_equal(st.offload.take_waiting().uri.path, "/batch1")
    assert_equal(st.offload.next_waiting(), late)
    assert_equal(st.offload.take_waiting().uri.path, "/late")
    # `pool` must outlive the loop state that holds its address.
    _ = pool.capacity


def test_a_backlog_that_never_empties_keeps_its_queue_compact() raises:
    """A waiting queue that is never empty -- more long polls than the
    executor takes, each polling again as it is answered -- keeps no more
    entries than it holds, give or take a bound, and stays oldest first.
    Taking only advanced the head, and the lists were cleared only once
    they emptied, so every request that had waited left its entry behind
    for as long as the backlog lasted (SPEC L39)."""
    var pool = OffloadPool(8)
    var config = ServerConfig()
    config.max_connections = 8
    var st = LoopState(
        Fd(-1), config, String(""), True, offload_addr=pool.addr()
    )
    comptime DEPTH = 16
    for i in range(DEPTH):
        st.offload.hold_waiting(i % 8, _request("/w" + String(i)))
    var most = 0
    for i in range(DEPTH, DEPTH + 2000):
        assert_equal(st.offload.take_waiting().uri.path, "/w" + String(i - DEPTH))
        st.offload.hold_waiting(i % 8, _request("/w" + String(i)))
        most = max(most, len(st.offload.waiting_requests))
    assert_equal(st.offload.waiting_count(), DEPTH)
    assert_true(
        most <= 2 * DEPTH + 64,
        "a backlog of "
        + String(DEPTH)
        + " kept "
        + String(most)
        + " entries after 2000 requests had waited",
    )
    # The front of the queue is still the oldest, after any compaction.
    var late = st.provision_pool.borrow()
    var first_slots = List[Int]()
    first_slots.append(late)
    var first_requests = List[Optional[HTTPRequest]]()
    first_requests.append(Optional[HTTPRequest](_request("/first")))
    st.offload.hold_waiting_first(first_slots^, first_requests^)
    assert_equal(st.offload.take_waiting().uri.path, "/first")
    assert_equal(st.offload.take_waiting().uri.path, "/w2000")
    _ = pool.capacity


def test_waiting_requests_are_admitted_oldest_first_as_room_appears() raises:
    """`_admit_waiting` submits what waited, in order, only while there is
    room, and runs none of it on the loop. A request whose client left
    while it waited is released and takes no room."""
    var pool = OffloadPool(8)
    pool.enable_base_stream_ack()
    var config = ServerConfig()
    config.max_connections = 8
    var st = LoopState(
        Fd(-1), config, String(""), True, offload_addr=pool.addr()
    )
    var backend = PlatformBackend()
    var app = _InlineApp()
    var pair = _stream_pair()
    var slots = List[Int]()
    for i in range(4):
        var slot = st.provision_pool.borrow()
        slots.append(slot)
        # The second one's client has left: its slot has no descriptor.
        if i != 1:
            st.slot_fds[slot] = pair[0]
        st.offload.hold_waiting(slot, _request("/w" + String(i)))
        st.offload.offloaded[slot] = True
    st.offload.inflight = OFFLOAD_MAX_INFLIGHT
    _admit_waiting(app, backend, st)
    assert_equal(st.offload.waiting_count(), 4, "a request was admitted with no room")
    # Room for two: the first and the third go, the second is released on
    # the way, the fourth still waits.
    st.offload.inflight = OFFLOAD_MAX_INFLIGHT - 2
    _admit_waiting(app, backend, st)
    assert_equal(st.offload.waiting_count(), 1)
    assert_equal(st.offload.next_waiting(), slots[3])
    assert_equal(st.offload.inflight, OFFLOAD_MAX_INFLIGHT)
    assert_false(st.offload.offloaded[slots[1]], "the departed client's slot stayed held")
    assert_true(st.offload.offloaded[slots[0]])
    assert_true(st.offload.offloaded[slots[2]])
    assert_equal(st.offload.pending_submit_count, 2)
    assert_equal(st.offload.pending_submit[0][0], slots[0])
    assert_equal(st.offload.pending_submit[0][1], slots[2])
    assert_equal(pool.unpark_request(slots[0]).uri.path, "/w0")
    assert_equal(pool.unpark_request(slots[2]).uri.path, "/w2")
    assert_equal(app.calls, 0, "a waiting request was run on the loop")
    close(Fd(c_int(pair[0])))
    close(Fd(c_int(pair[1])))
    # `pool` must outlive the loop state that holds its address.
    _ = pool.capacity


def test_a_refused_batch_moves_what_waits_once() raises:
    """A refused batch goes back ahead of what waits with ONE rebuild of
    the queue: the requests already waiting move once, whatever the batch's
    size, and the batch keeps its order ahead of them. They moved once for
    each request put back, 64 times what waits for a full batch: with 4000
    connections, about 3400 of them waiting, a health request waited 15-18
    ms behind a retry (SPEC L44)."""
    var pool = OffloadPool(1024)
    pool.enable_base_stream_ack()
    var config = ServerConfig()
    config.max_connections = 1024
    var st = LoopState(
        Fd(-1), config, String(""), True, offload_addr=pool.addr()
    )
    comptime WAITING = 500
    for i in range(WAITING):
        st.offload.hold_waiting(st.provision_pool.borrow(), _request("/w" + String(i)))
    var batch = List[Int]()
    for i in range(SUBMIT_BATCH_MAX):
        var slot = st.provision_pool.borrow()
        pool.park_request(slot, _request("/b" + String(i)))
        st.offload.offloaded[slot] = True
        st.offload.inflight += 1
        batch.append(slot)
    var moved = st.offload.waiting_moved
    _hold_unsent(st, batch)
    assert_equal(
        st.offload.waiting_moved - moved, WAITING,
        "putting back a batch of " + String(SUBMIT_BATCH_MAX) + " moved "
        + String(st.offload.waiting_moved - moved) + " waiting entries, not "
        + String(WAITING),
    )
    assert_equal(st.offload.inflight, 0)
    assert_equal(st.offload.waiting_count(), WAITING + SUBMIT_BATCH_MAX)
    for i in range(SUBMIT_BATCH_MAX):
        assert_equal(st.offload.take_waiting().uri.path, "/b" + String(i))
    assert_equal(st.offload.take_waiting().uri.path, "/w0")
    # `pool` must outlive the loop state that holds its address.
    _ = pool.capacity


def test_a_refusal_waits_until_a_job_comes_back_or_its_wait_ends() raises:
    """After the executor's channel refuses a submit, nothing is offered
    again until a job comes back -- the executor is reading -- or the
    refusal's wait ends, a wait that doubles with each refusal in a row
    from a millisecond to `SUBMIT_RETRY_MAX_NS` and starts again once the
    executor reads (SPEC L44). The loop's wait for events is the refusal's
    while a request waits with room, a millisecond with no refusal, and
    the caller's with nothing waiting. It offered again every millisecond:
    with an application blocking its own asyncio loop, 66% of a core."""
    var pool = OffloadPool(8)
    pool.enable_base_stream_ack()
    var config = ServerConfig()
    config.max_connections = 8
    var st = LoopState(
        Fd(-1), config, String(""), True, offload_addr=pool.addr()
    )
    var backend = WaitRecordingBackend()
    var app = _InlineApp()

    var now = 1_000_000_000
    assert_false(st.offload.backing_off(now))
    var wait = SUBMIT_RETRY_FIRST_NS
    for _ in range(12):
        st.offload.back_off(now)
        assert_equal(st.offload.retry_wait_ns, wait)
        assert_true(st.offload.backing_off(now + wait - 1))
        assert_false(st.offload.backing_off(now + wait))
        wait = min(2 * wait, SUBMIT_RETRY_MAX_NS)
    assert_equal(st.offload.retry_wait_ns, SUBMIT_RETRY_MAX_NS)
    st.offload.executor_read()
    assert_false(st.offload.backing_off(now))
    st.offload.back_off(now)
    assert_equal(
        st.offload.retry_wait_ns, SUBMIT_RETRY_FIRST_NS,
        "a refusal after the executor read again waited as long as the last",
    )
    st.offload.executor_read()

    # Nothing waits: the loop's wait is the caller's.
    _ = _wait_for_events(backend, st, 5000)
    assert_equal(backend.ms[len(backend.ms) - 1], 5000)
    var pair = _stream_pair()
    var slot = st.provision_pool.borrow()
    st.slot_fds[slot] = pair[0]
    st.offload.hold_waiting(slot, _request("/w"))
    st.offload.offloaded[slot] = True
    # A request waits with room and no refusal: a millisecond.
    _ = _wait_for_events(backend, st, 5000)
    assert_equal(backend.ms[len(backend.ms) - 1], 1)
    # A refusal two seconds from its end: the wait is the refusal's.
    st.offload.retry_at_ns = Int(perf_counter_ns()) + 2_000_000_000
    _ = _wait_for_events(backend, st, 5000)
    var asked = backend.ms[len(backend.ms) - 1]
    assert_true(
        asked > 1000 and asked <= 2000,
        "the loop waited " + String(asked) + " ms for a refusal 2000 ms from its end",
    )
    _admit_waiting(app, backend, st)
    assert_equal(st.offload.waiting_count(), 1, "a request was offered while the refusal's wait ran")
    assert_equal(st.offload.pending_submit_count, 0)

    # A job comes back: the wait ends, and what waited is offered.
    var done = st.provision_pool.borrow()
    pool.park_request(done, _request("/done"))
    st.offload.offloaded[done] = True
    st.offload.inflight += 1
    _ = pool.take_request(done)
    pool.put_response(done, OK(String("done")))
    pool.complete(done)
    _service_completions(app, backend, st)
    assert_false(
        st.offload.backing_off(Int(perf_counter_ns())),
        "a job came back and the loop went on waiting out the refusal",
    )
    _admit_waiting(app, backend, st)
    assert_equal(st.offload.waiting_count(), 0)
    assert_equal(st.offload.pending_submit_count, 1)
    assert_equal(pool.unpark_request(slot).uri.path, "/w")
    assert_equal(app.calls, 0, "a waiting request was run on the loop")
    close(Fd(c_int(pair[0])))
    close(Fd(c_int(pair[1])))
    # `pool` must outlive the loop state that holds its address.
    _ = pool.capacity


def test_ring_off_is_the_datagram_handoff() raises:
    """`M0_POOL_RING=0`: no rings, no flags, and the two crossings are the
    socketpair syscalls they were — the A/B arm."""
    _ = setenv("M0_POOL_RING", "0", True)
    var pool = OffloadPool(8)
    _ = setenv("M0_POOL_RING", "", True)
    assert_false(pool.ring_active())
    assert_false(pool.loop_parked())
    assert_false(pool.done_pending())
    # Lane i's ring is `job_rings[i]` on either hand-off: a disabled one
    # each here (review record LF31; lane 1's sat at index 0).
    pool.add_lane(String(""))
    pool.add_lane(String("/x"))
    assert_equal(len(pool.job_rings), 2)
    pool.park_request(1, _request("/a"))
    assert_true(pool.submit(1))
    assert_equal(_next_slot(pool), 1)
    _ = pool.take_request(1)
    pool.put_response(1, OK(String("x")))
    pool.complete(1)
    var done = pool.drain_completions()
    assert_equal(len(done), 1)
    assert_equal(done[0], 1)
    pool.stop(1)
    assert_equal(_next_slot(pool), -1)


def _pool(ring_off: Bool) raises -> OffloadPool:
    """A pool on the ring, or on the datagram hand-off (`M0_POOL_RING=0`)."""
    if ring_off:
        _ = setenv("M0_POOL_RING", "0", True)
    var pool = OffloadPool(8)
    _ = setenv("M0_POOL_RING", "", True)
    return pool^


def test_try_next_job_takes_what_is_queued() raises:
    """`try_next_job` is `next_job` without the wait -- what a pool thread
    calls holding the GIL inside its hand-off slice (`m0_wsgi.blocking_pool`,
    docs/notes/a-slice-keeps-the-gil.md): the jobs already queued, in
    order. On the ring and on the datagram hand-off. The empty lane is the
    next test's, on a thread of its own: asked here, a version that waits
    would hang the suite rather than fail it."""
    for ring_off in range(2):
        var pool = _pool(ring_off == 1)
        var buf = _job_buffer()
        pool.park_request(3, _request("/a"))
        assert_true(pool.submit(3))
        pool.park_request(5, _request("/b"))
        assert_true(pool.submit(5))
        var first = pool.try_next_job(0, buf)
        assert_equal(first.kind, JOB_REQUEST)
        assert_equal(first.slot, 3)
        var second = pool.try_next_job(0, buf)
        assert_equal(second.kind, JOB_REQUEST)
        assert_equal(second.slot, 5)
        _ = pool.take_request(3)
        _ = pool.take_request(5)


comptime _BLK_KIND = 12
"""Block slot `_try_once` leaves the kind it was answered in."""


def _try_once(arg: Int) -> Int:
    """One `try_next_job` against an empty lane, on a thread of its own."""
    var block = ThreadBlock(arg)
    ref pool = Pointer[OffloadPool, MutUntrackedOrigin](
        unsafe_from_address=block.get(BLK_USER)
    )[]
    var buf = _job_buffer()
    block.set(_BLK_KIND, pool.try_next_job(0, buf).kind)
    block.set(BLK_STATUS, STATUS_OK)
    return 0


def test_try_next_job_answers_an_empty_lane_at_once() raises:
    """The contract the keep rule rests on: its caller HOLDS the GIL, so an
    empty lane is answered at once, never spun on or parked in -- a park
    there would hold the GIL through a sleep with no timeout. Called on a
    thread of its own so that a version that waits fails inside a second
    instead of hanging the suite, and is released with a job and a pill."""
    for ring_off in range(2):
        var pool = _pool(ring_off == 1)
        var threads = ThreadSet(1)
        var body = _try_once
        var body_addr = Pointer(to=body).unsafe_bitcast[Int]()[]
        threads.block(0).set(BLK_USER, pool.addr())
        threads.spawn(0, body_addr)
        var left = threads.join_within(1_000_000_000)
        if left != 0:
            pool.park_request(1, _request("/x"))
            _ = pool.submit(1)
            pool.stop(1)
            threads.join_all()
        assert_equal(left, 0)
        assert_equal(threads.block(0).get(_BLK_KIND), JOB_NONE)


def _stop_within(mut pool: OffloadPool, thread: Int) raises -> Bool:
    """Whether `try_next_job` answers the pill within 100 ms of polling."""
    var buf = _job_buffer()
    var deadline = perf_counter_ns() + 100_000_000
    while perf_counter_ns() < deadline:
        if pool.try_next_job(0, buf, thread).kind == JOB_STOP:
            return True
        sleep(0.00005)
    return False


def test_try_next_job_answers_the_pill() raises:
    """A thread taking jobs inside its slice still leaves on its pill: on
    its own channel for a registered thread, on the lane socket for the
    rest, each read on the socket poll's cadence (`POOL_DGRAM_POLL_NS`)."""
    var pool = OffloadPool(8)
    if not pool.ring_active():
        return
    pool.reserve_threads(1)
    var tid = pool.register_thread(0)
    pool.stop(1)
    assert_true(_stop_within(pool, tid))
    pool.unregister_thread(tid, 0)

    var bare = OffloadPool(8)
    bare.stop(1)
    assert_true(_stop_within(bare, -1))


comptime _PARK_ROUNDS = 200

comptime _SLOW_SLOT = 7
"""With `slow`, a job on this slot holds its echo thread for
`_SLOW_HOLD_S`: the slow view of the two-thread test below."""

comptime _SLOW_HOLD_S = 0.2

comptime _HELD_SLOT = 6
"""With `slow`, a job on this slot holds its echo thread until the test
sets `_BLK_RELEASE_AT` in that thread's block (at most `_HOLD_CAP_NS`): a
view that outlasts whatever the test does while it holds, however slowly
the runner runs the test."""


comptime _BLK_SERVED = 11
"""Block slot an echo thread counts its jobs in; read after the join."""

comptime _BLK_WS_SERVED = 12
"""Block slot an echo thread counts the WebSocket messages it took in,
stored atomically as each is taken, so a test can wait on the delivery
itself (review LF68); read after the join too."""


def _echo_thread[slow: Bool](arg: Int) -> Int:
    """A pool thread that answers every job with a 200, until its pill —
    registered on its lane exactly as `m0_wsgi`'s pool body registers
    itself, so it parks on a channel of its own and the elastic rules
    apply to it. With `slow`, `_SLOW_SLOT` is a 200 ms view, and
    `_HELD_SLOT` a view held until its release."""
    var block = ThreadBlock(arg)
    ref pool = Pointer[OffloadPool, MutUntrackedOrigin](
        unsafe_from_address=block.get(BLK_USER)
    )[]
    var buf = _job_buffer()
    var tid = pool.register_thread(0)
    var served = 0
    var ws_served = 0
    while True:
        var job = pool.next_job(0, buf, tid)
        if job.kind == JOB_STOP:
            break
        if job.kind == JOB_WS_MESSAGE:
            ws_served += 1
            atomic_at(block.slot_addr(_BLK_WS_SERVED))[].store(Int64(ws_served))
            continue
        if job.kind != JOB_REQUEST:
            continue
        _ = pool.take_request(job.slot)

        comptime if slow:
            if job.slot == _SLOW_SLOT:
                sleep(_SLOW_HOLD_S)
            elif job.slot == _HELD_SLOT:
                var release = atomic_at(block.slot_addr(_BLK_RELEASE_AT))
                var cap = perf_counter_ns() + _HOLD_CAP_NS
                while True:
                    var now = perf_counter_ns()
                    var at = Int(release[].load())
                    if (at != 0 and now >= at) or now >= cap:
                        break
                    sleep(0.001)
        pool.put_response(job.slot, OK(String("x")))
        pool.complete(job.slot)
        served += 1
    pool.unregister_thread(tid, 0)
    block.set(_BLK_SERVED, served)
    block.set(BLK_STATUS, STATUS_OK)
    return 0


def _spawn_echo[slow: Bool](
    mut pool: OffloadPool, mut threads: ThreadSet, count: Int
) raises:
    """`count` echo threads on `pool`, with a wake channel reserved for
    each; returns once every one is parked."""
    pool.reserve_threads(count)
    var body = _echo_thread[slow]
    var body_addr = Pointer(to=body).unsafe_bitcast[Int]()[]
    for i in range(count):
        threads.block(i).set(BLK_USER, pool.addr())
        threads.spawn(i, body_addr)
    _await_parked(pool, count)
    assert_equal(pool.registered_threads(), count)


def _await_completion(mut pool: OffloadPool, slot: Int, bound_ns: Int) raises -> Int:
    """Poll the completions until `slot` finishes; the nanoseconds it took,
    or -1 past `bound_ns`. Any other slot finishing first is a failure."""
    var start = perf_counter_ns()
    while perf_counter_ns() - start < bound_ns:
        var done = pool.drain_completions()
        if len(done) > 0:
            assert_equal(len(done), 1)
            assert_equal(done[0], slot)
            _ = pool.take_response(slot)
            return perf_counter_ns() - start
        sleep(0.0001)
    return -1


def _await_parked(pool: OffloadPool, count: Int) raises:
    """Wait until `count` threads of lane 0 are parked (bounded)."""
    var deadline = perf_counter_ns() + 2_000_000_000
    while pool.parked_count(0) != count or pool.wakes_in_flight(0) != 0:
        if perf_counter_ns() > deadline:
            assert_equal(pool.parked_count(0), count)
            assert_equal(pool.wakes_in_flight(0), 0)
        sleep(0.0005)


def test_a_job_behind_a_slow_sibling_is_taken_once_the_loop_wakes_a_parked_one() raises:
    """The isolation the pool exists for, under the elastic rules. Two
    threads; one is inside a 200 ms job. A second job pushed then wakes
    nobody (a thread is busy) and sits — until the test, standing in for
    the loop's per-pass age check, calls `wake_aged`: the parked thread
    takes it and it completes well inside the slow one's hold. The sit is
    asserted too, because the wake is the whole claim: without the age
    check the fast job waits the slow view out, which is the bug the pool
    was built against.

    covers: E17
    """
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    var threads = ThreadSet(2)
    _spawn_echo[True](pool, threads, 2)
    assert_equal(pool.thread_count(0), 2)

    # The slow job: every thread parked, so the push wakes one, which
    # takes it and sleeps.
    pool.park_request(_SLOW_SLOT, _request("/slow"))
    assert_true(pool.submit(_SLOW_SLOT))
    var deadline = perf_counter_ns() + 2_000_000_000
    while pool.jobs_pending() or pool.parked_count(0) != 1:
        assert_true(perf_counter_ns() < deadline)
        sleep(0.0005)

    # The fast job: a thread is busy, so nobody is woken, and it sits.
    pool.park_request(1, _request("/fast"))
    assert_true(pool.submit(1))
    assert_equal(pool.wakes_in_flight(0), 0)
    # The loop's look as it pushed: the ring just moved (the slow job was
    # taken), so nothing is stalled yet.
    assert_equal(pool.wake_aged(perf_counter_ns(), 1_000_000), 0)
    sleep(0.02)
    assert_equal(len(pool.drain_completions()), 0)
    assert_true(pool.jobs_pending())

    # The loop's next look: no pop for 20 ms against a 1 ms threshold.
    assert_equal(pool.wake_aged(perf_counter_ns(), 1_000_000), 1)
    var took = _await_completion(pool, 1, 2_000_000_000)
    assert_true(took >= 0)
    # Inside the slow hold by a wide margin: the parked thread took it.
    assert_true(took < 100_000_000)
    took = _await_completion(pool, _SLOW_SLOT, 2_000_000_000)
    assert_true(took >= 0)

    pool.stop(2)
    threads.join_all()
    assert_true(threads.all_ok())
    assert_equal(pool.thread_count(0), 0)


def _stand_down_thread(arg: Int) -> Int:
    """A registered thread that stands down once, notes what it was handed
    back, then serves like any other until its pill."""
    var block = ThreadBlock(arg)
    ref pool = Pointer[OffloadPool, MutUntrackedOrigin](
        unsafe_from_address=block.get(BLK_USER)
    )[]
    var buf = _job_buffer()
    var tid = pool.register_thread(0)
    var handed = pool.stand_down(0, buf, tid)
    block.set(_BLK_SERVED, handed.kind)
    while handed.kind != JOB_STOP:
        var job = pool.next_job(0, buf, tid)
        if job.kind == JOB_STOP:
            break
        _ = pool.take_request(job.slot)
        pool.put_response(job.slot, OK(String("x")))
        pool.complete(job.slot)
    pool.unregister_thread(tid, 0)
    block.set(BLK_STATUS, STATUS_OK)
    return 0


def test_a_thread_that_stood_down_is_woken_when_the_ring_does_not_move() raises:
    """`stand_down` parks a thread with a job on the ring, on the word of a
    sibling that has one in hand. Here that sibling never comes back, as if
    its job were a slow view: the job is still there twenty milliseconds
    on, and the loop's age check wakes the thread that stood down, which
    takes it.

    covers: E48
    """
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    # The sibling: on the lane, never parked, and never seen again.
    pool.note_thread(0, 1)
    pool.park_request(1, _request("/queued"))
    assert_true(pool.submit(1))
    _ = pool.wake_aged(perf_counter_ns(), 1_000_000_000)
    var threads = ThreadSet(1)
    pool.reserve_threads(1)
    var body = _stand_down_thread
    threads.block(0).set(BLK_USER, pool.addr())
    threads.spawn(0, Pointer(to=body).unsafe_bitcast[Int]()[])
    _await_parked(pool, 1)
    sleep(0.02)
    assert_true(pool.jobs_pending())
    assert_equal(len(pool.drain_completions()), 0)
    assert_equal(pool.wake_aged(perf_counter_ns(), 1_000_000), 1)
    assert_true(_await_completion(pool, 1, 2_000_000_000) >= 0)
    pool.note_thread(0, -1)
    pool.stop(1)
    threads.join_all()
    assert_true(threads.all_ok())
    assert_equal(threads.block(0).get(_BLK_SERVED), JOB_NONE)


def test_only_a_registered_thread_of_an_elastic_gil_pool_stands_down() raises:
    """A park that leaves the ring to somebody else is safe only where the
    loop looks for it (elastic), where a second thread is a GIL waiter and
    not a core (`parallel`), and where the wake is by name (registered).
    Anywhere else `stand_down` returns at once: parking here would block
    this test for good.

    covers: E48
    """
    var buf = _job_buffer()
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    assert_equal(pool.stand_down(0, buf, -1).kind, JOB_NONE)
    pool.reserve_threads(1)
    var tid = pool.register_thread(0)
    pool.set_parallel(True)
    assert_equal(pool.stand_down(0, buf, tid).kind, JOB_NONE)
    pool.unregister_thread(tid, 0)


def test_a_parked_thread_is_woken_for_every_job() raises:
    """The lost-wakeup test. Two hundred jobs, each submitted only after the
    previous one completed and after a pause longer than the spin, so the
    thread has parked before every submit and every submit must wake it.
    A wake lost to a reordered announce/re-check/block is a job that never
    completes, which is what the two-second bound catches. The loop's flag
    is never cleared here, so every completion pokes the channel."""
    var pool = OffloadPool(8)
    if not pool.ring_active():
        return
    var threads = ThreadSet(1)
    _spawn_echo[False](pool, threads, 1)
    for round in range(_PARK_ROUNDS):
        sleep(0.0002)
        var slot = round % 8
        pool.park_request(slot, _request("/p"))
        assert_true(pool.submit(slot))
        var deadline = perf_counter_ns() + 2_000_000_000
        var got = False
        while perf_counter_ns() < deadline:
            var done = pool.drain_completions()
            if len(done) == 1:
                assert_equal(done[0], slot)
                got = True
                break
            sleep(0.0001)
        assert_true(got)
        _ = pool.take_response(slot)
    pool.stop(1)
    threads.join_all()
    assert_true(threads.all_ok())


def test_a_job_submitted_the_instant_the_last_completed_is_still_taken() raises:
    """The lost-wakeup test's other edge: each job submitted the moment
    the previous completion is read, with no pause, so the submit races
    the thread's own transitions — busy, then the lane's spinner, then
    parked — and under the elastic rules most of these submits wake
    nobody. Every one must still complete: a thread announcing a state
    re-checks the ring after the announcement, and the push precedes the
    loop's reads."""
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    var threads = ThreadSet(1)
    _spawn_echo[False](pool, threads, 1)
    for round in range(_PARK_ROUNDS):
        var slot = round % 6
        pool.park_request(slot, _request("/r"))
        assert_true(pool.submit(slot))
        var took = _await_completion(pool, slot, 2_000_000_000)
        assert_true(took >= 0)
    pool.stop(1)
    threads.join_all()
    assert_true(threads.all_ok())


def test_a_wake_lands_on_the_parked_threads_own_channel() raises:
    """A registered thread is woken by name: the lane socket stays quiet
    across a wake, and the pill that ends it goes the same way."""
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    var threads = ThreadSet(1)
    _spawn_echo[False](pool, threads, 1)
    pool.park_request(2, _request("/a"))
    assert_true(pool.submit(2))
    assert_equal(_try_read(pool.submit_read), -1)
    assert_true(_await_completion(pool, 2, 2_000_000_000) >= 0)
    assert_equal(pool.wake_counts(0)[1], 1)
    _await_parked(pool, 1)
    pool.stop(1)
    threads.join_all()
    assert_true(threads.all_ok())
    # The pill went to the thread's own channel, not the lane socket.
    assert_equal(_try_read(pool.submit_read), -1)
    assert_equal(pool.registered_threads(), 1)
    assert_equal(pool.thread_count(0), 0)


def test_a_websocket_message_wakes_a_thread_parked_on_its_own_channel() raises:
    """A payload datagram rides the lane socket, which a thread parked on
    its own channel is not watching: `send_ws_message`, the loop handler's
    one way to deliver a message to a pool, wakes the most recently parked
    thread, which polls the socket first thing. The echo thread counts the
    message as served (it answers nothing for it) and parks again; without
    the wake it would sit parked and the message with it — CI's WebSocket
    smoke, "only pings arriving".

    The test waits for the message's DELIVERY, the count the echo thread
    stores as it takes it, never for the parked count's dip: the wake
    retires that count on the sender's side and the woken thread restores
    it as it parks again, tens of microseconds later, so a test thread
    descheduled across the window saw the count back at one and timed out
    with the message served (review LF68: once in a whole-suite run at a
    load of 12; a 5 ms sleep after the send failed it in 5 runs of 5,
    while 5 ms sleeps at four points of the pool's park path failed it in
    none).

    covers: I39
    """
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    var threads = ThreadSet(1)
    _spawn_echo[False](pool, threads, 1)
    var payload = List[UInt8]()
    for b in String("hello").as_bytes():
        payload.append(b)
    assert_true(pool.send_ws_message(0, 3, 1, String("chan"), Span(payload)))
    var taken = atomic_at(threads.block(0).slot_addr(_BLK_WS_SERVED))
    var deadline = perf_counter_ns() + 2_000_000_000
    while taken[].load() == 0:
        assert_true(
            perf_counter_ns() < deadline,
            "the parked thread was never woken for the message",
        )
        sleep(0.0001)
    # Taken, it answers nothing for it and parks again.
    _await_parked(pool, 1)
    pool.stop(1)
    threads.join_all()
    assert_true(threads.all_ok())
    assert_equal(threads.block(0).get(_BLK_SERVED), 0)
    assert_equal(threads.block(0).get(_BLK_WS_SERVED), 1)


def test_a_websocket_message_sent_while_the_thread_is_on_its_way_to_park_is_taken() raises:
    """The parking-in-progress case of the test above: the message lands
    while the lane's one thread is not parked, so `send_ws_message`
    wakes nobody, and the thread's next park must find it on the lane
    socket by itself. Here the thread is inside a 200 ms view when the
    message is sent, and the lane's poll clock is moved past the end of
    the test, standing in for a thread that polled the socket a moment
    before it parked: the poll on that cadence never comes round, so the
    only look at the socket is the one `_park_on_own` takes after
    announcing the park. Without it the thread blocks on its own channel
    with the message left on the socket until something else wakes the
    lane -- the pill, here (review LF22, where the window was held open
    by a sleep before the announcement: 24 messages of 24 stranded).

    covers: I39
    """
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    var threads = ThreadSet(1)
    _spawn_echo[True](pool, threads, 1)
    pool.park_request(_SLOW_SLOT, _request("/slow"))
    assert_true(pool.submit(_SLOW_SLOT))
    # Taken: the ring is empty and nobody is parked, so the thread is
    # inside the view, its last poll of the socket already made.
    var deadline = perf_counter_ns() + 2_000_000_000
    while pool.jobs_pending() or pool.parked_count(0) != 0:
        assert_true(perf_counter_ns() < deadline, "the slow job was never taken")
        sleep(0.0001)
    atomic_at(pool._poll_addr(0))[].store(
        Int64(perf_counter_ns() + 60_000_000_000)
    )
    var payload = List[UInt8]()
    for b in String("hello").as_bytes():
        payload.append(b)
    assert_true(pool.send_ws_message(0, 3, 1, String("chan"), Span(payload)))
    assert_equal(pool.parked_count(0), 0)
    assert_true(_await_completion(pool, _SLOW_SLOT, 2_000_000_000) >= 0)
    _await_parked(pool, 1)
    pool.stop(1)
    threads.join_all()
    assert_true(threads.all_ok())
    assert_equal(threads.block(0).get(_BLK_SERVED), 1)
    assert_equal(
        threads.block(0).get(_BLK_WS_SERVED), 1,
        "the message was left on the lane socket when the thread parked",
    )


def test_sequential_jobs_with_idle_gaps_stay_on_one_thread() raises:
    """Most recently parked first. Two threads, sixty jobs each submitted
    after a pause longer than the spin, so the lane is all parked before
    every one: the thread that served the last job parked last, and is
    the one woken for the next — every job on the same warm thread, the
    other never woken. The kernel's own choice for one shared socket is
    the opposite on both platforms (macOS wakes all, Linux the oldest),
    which is where a third of zero-config's throughput went."""
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    var threads = ThreadSet(2)
    _spawn_echo[False](pool, threads, 2)
    for round in range(60):
        sleep(0.0003)
        var slot = round % 6
        pool.park_request(slot, _request("/s"))
        assert_true(pool.submit(slot))
        assert_true(_await_completion(pool, slot, 2_000_000_000) >= 0)
    _await_parked(pool, 2)
    pool.stop(2)
    threads.join_all()
    assert_true(threads.all_ok())
    var a = threads.block(0).get(_BLK_SERVED)
    var b = threads.block(1).get(_BLK_SERVED)
    assert_equal(a + b, 60)
    assert_true(a == 60 or b == 60)


def test_a_thread_that_takes_a_job_while_spinning_gives_up_the_spin() raises:
    """The lane's one idle spin is given up whatever ends it: a job taken
    off the ring mid-spin as much as the park that ends a spin with
    nothing to take (`next_job`). With the spin held at 500 ms, the one
    thread is spinning when its job is pushed, so the push wakes nobody
    and the spinner takes it; once the thread has parked again no
    spinner may be counted, or `_all_idle` never holds for the lane and
    the next push wakes nobody either, leaving that job on the ring."""
    _ = setenv("M0_POOL_SPIN_US", "500000", True)
    var pool = OffloadPool(8)
    _ = setenv("M0_POOL_SPIN_US", "", True)
    if not pool.elastic_active():
        return
    var threads = ThreadSet(1)
    pool.reserve_threads(1)
    var body = _echo_thread[False]
    var body_addr = Pointer(to=body).unsafe_bitcast[Int]()[]
    threads.block(0).set(BLK_USER, pool.addr())
    threads.spawn(0, body_addr)
    var deadline = perf_counter_ns() + 2_000_000_000
    while pool.spinner_count(0) != 1 and perf_counter_ns() < deadline:
        sleep(0.0001)
    pool.park_request(1, _request("/s"))
    assert_true(pool.submit(1))
    var first = _await_completion(pool, 1, 2_000_000_000)
    var woken_for_first = pool.wake_counts(0)[1]
    _await_parked(pool, 1)
    var spinners_once_parked = pool.spinner_count(0)
    pool.park_request(2, _request("/s"))
    assert_true(pool.submit(2))
    var second = _await_completion(pool, 2, 1_000_000_000)
    pool.stop(1)
    threads.join_all()
    assert_true(threads.all_ok())
    assert_true(first >= 0)
    assert_equal(woken_for_first, 0)
    assert_equal(spinners_once_parked, 0)
    assert_true(second >= 0)


def test_a_burst_into_a_parked_lane_wakes_one_thread() raises:
    """Four jobs pushed back to back into two parked threads send ONE
    wake: the first push wakes the last-parked thread, and from then on
    the lane is not all idle — a woken thread is on its way, then busy —
    so the other three wake nobody. All four complete, on that one thread.

    The first job holds its thread until the four are pushed
    (`_HELD_SLOT`), which is what makes them a burst however slowly the
    runner runs this test. With a job that ended at once, a pause between
    two pushes let the woken thread serve it and park again, and the next
    push then woke a thread, as the rule says it must: a second wake the
    test read as the rule broken, in 12 of 25 failed CI runs from
    2026-09-18 to 2026-10-29. A 10 ms sleep between those pushes made
    every push a wake, 4 against 1, in each of three runs."""
    var pool = OffloadPool(8)
    if not pool.elastic_active():
        return
    var threads = ThreadSet(2)
    _spawn_echo[True](pool, threads, 2)
    var slots: List[Int] = [_HELD_SLOT, 0, 1, 2]
    for slot in slots:
        pool.park_request(slot, _request("/b"))
        assert_true(pool.submit(slot))
    assert_equal(pool.wake_counts(0)[1], 1)
    # The burst is in: the held job may end, and the three behind it are
    # the woken thread's to take.
    var now = perf_counter_ns()
    for t in range(2):
        atomic_at(threads.block(t).slot_addr(_BLK_RELEASE_AT))[].store(Int64(now))
    var seen = 0
    var deadline = perf_counter_ns() + 2_000_000_000
    while seen < 4 and perf_counter_ns() < deadline:
        var done = pool.drain_completions()
        for i in range(len(done)):
            _ = pool.take_response(done[i])
            seen += 1
        sleep(0.0001)
    assert_equal(seen, 4)
    assert_equal(pool.wake_counts(0)[1], 1)
    _await_parked(pool, 2)
    pool.stop(2)
    threads.join_all()
    assert_true(threads.all_ok())
    var a = threads.block(0).get(_BLK_SERVED)
    var b = threads.block(1).get(_BLK_SERVED)
    assert_true(a == 4 or b == 4)


comptime _BLK_TOOK = 13
"""Block slot `_unregistered_thread` sets once it holds its slow job."""

comptime _BLK_RELEASE_AT = 14
"""Block slot holding the `perf_counter_ns` at which `_unregistered_thread`
may leave its slow view, or an echo thread its `_HELD_SLOT` view; 0, the
view holds. The test sets it once what the hold covers is done -- the
lane full, the burst pushed -- so the view outlasts it however slowly the
test runs (review LF76)."""

comptime _HOLD_CAP_NS = 10_000_000_000
"""The longest the slow view waits for its release, so a test that fails
before releasing it still ends."""

comptime _RELEASE_AFTER_NS = 100_000_000
"""How long after its release is set the slow view ends: the time `stop`
has to offer its pill while the lane is still full."""


def _unregistered_thread(arg: Int) -> Int:
    """A pool thread that never registers -- a test's, or every thread
    under the eager rules (`M0_POOL_ELASTIC=0`) and without rings -- so it
    parks on its lane's socket and its pill has to come through that
    socket. Serves the lane in `BLK_LANE` until the pill; `_SLOW_SLOT`
    holds it until the release in `_BLK_RELEASE_AT` (at most
    `_HOLD_CAP_NS`), and anything that is not a request (an inbound
    WebSocket message) is taken and skipped."""
    var block = ThreadBlock(arg)
    ref pool = Pointer[OffloadPool, MutUntrackedOrigin](
        unsafe_from_address=block.get(BLK_USER)
    )[]
    var lane = block.get(BLK_LANE)
    var buf = _job_buffer()
    while True:
        var job = pool.next_job(lane, buf)
        if job.kind == JOB_STOP:
            break
        if job.kind != JOB_REQUEST:
            continue
        _ = pool.take_request(job.slot)
        if job.slot == _SLOW_SLOT:
            block.set(_BLK_TOOK, 1)
            var release = atomic_at(block.slot_addr(_BLK_RELEASE_AT))
            var cap = perf_counter_ns() + _HOLD_CAP_NS
            while True:
                var now = perf_counter_ns()
                var at = Int(release[].load())
                if (at != 0 and now >= at) or now >= cap:
                    break
                sleep(0.001)
        pool.put_response(job.slot, OK(String("x")))
        pool.complete(job.slot)
    block.set(BLK_STATUS, STATUS_OK)
    return 0


def test_stop_pills_an_unregistered_thread_through_a_full_lane() raises:
    """`stop` waits for room to pill a thread that never registered.

    Such a thread parks on its lane's socket, so its pill rides that
    socket, and the socket also carries inbound WebSocket messages. Here
    the one thread of lane 1 is inside a view while messages fill the lane
    until it refuses one, and then the pool is stopped. `stop` used to
    offer that pill with ONE non-blocking send and ignore a refusal: the
    thread came back, took the messages, and parked on an empty socket for
    good -- `pthread_join` never returned, and a bounded join
    (`JOIN_TIMEOUT_NS`) abandoned it. On the ring and on the datagram
    hand-off (`M0_POOL_RING=0`). Lane 1, because stopping lane 0 closes
    its write end, and the rescue below must be able to pill the thread
    again: a lost pill fails this test inside a few seconds rather than
    hanging it.

    The view lasts until the test releases it, once the lane is full, and
    ends `_RELEASE_AFTER_NS` later, while `stop` waits for room. It was a
    fixed 200 ms, which the fill had to finish inside: a test thread
    slower than that -- descheduled, or a refused send's 64 yields each a
    scheduler quantum on a loaded machine -- met a thread already reading,
    and the lane either never refused ("the lane never filled", once in a
    whole-suite run under load) or filled with thousands of empty messages
    the thread drained past the 3 s join ("missed its pill", although the
    pill was taken once they were). Review LF76: a 250 ms sleep before the
    fill's last pass failed it in 8 runs of 9, while sleeps in `stop`'s
    pill path and the thread's park failed it in none.
    """
    for ring_off in range(2):
        var pool = _pool(ring_off == 1)
        pool.add_lane(String(""))
        pool.add_lane(String("/x"))
        var threads = ThreadSet(1)
        var body = _unregistered_thread
        var body_addr = Pointer(to=body).unsafe_bitcast[Int]()[]
        threads.block(0).set(BLK_USER, pool.addr())
        threads.block(0).set(BLK_LANE, 1)
        threads.spawn(0, body_addr)
        pool.park_request(_SLOW_SLOT, _request("/x/slow"))
        assert_true(pool.submit(_SLOW_SLOT, String("/x/slow")))
        var deadline = perf_counter_ns() + 2_000_000_000
        while (
            threads.block(0).get(_BLK_TOOK) == 0
            and perf_counter_ns() < deadline
        ):
            sleep(0.0005)
        var took = threads.block(0).get(_BLK_TOOK) == 1
        # The thread is inside its view until released: nothing reads the
        # lane, so messages fill it -- large ones, then smaller, down to an
        # empty one, which is a datagram longer than a pill: a lane full
        # for the last of them has no room for the pill either.
        var sent = 0
        var refused = False
        for size in [60000, 4096, 256, 0]:
            var payload = List[UInt8](capacity=size)
            for _ in range(size):
                payload.append(0x61)
            refused = False
            while took and sent < 100_000:
                if not pool.send_ws_message(
                    1, 0, 1, String("c"), Span(payload)
                ):
                    refused = True
                    break
                sent += 1
        # The view ends a moment from now, so `stop` offers its pill to a
        # lane still full, and the room it waits for is made by the
        # thread's reads.
        atomic_at(threads.block(0).slot_addr(_BLK_RELEASE_AT))[].store(
            Int64(perf_counter_ns() + _RELEASE_AFTER_NS)
        )
        pool.stop(1, 1)
        var left = threads.join_within(3_000_000_000)
        if left != 0:
            # The pill was lost: the thread has taken the messages and is
            # parked on an empty socket. Pill it again so the suite ends.
            pool.stop(1, 1)
            threads.join_all()
        assert_true(took, "the thread never took its slow job")
        assert_true(refused, "the lane never filled")
        assert_true(sent > 0)
        assert_equal(
            left, 0, "a thread that never registered missed its pill"
        )
        var done = pool.drain_completions()
        assert_equal(len(done), 1)
        _ = pool.take_response(_SLOW_SLOT)


def _ensure_descriptors(want: Int):
    """Raise the soft descriptor limit to `want` when it is lower.

    A macOS shell starts at 256, and the test below holds about 250 of its
    own: every lane past the first is a socketpair. Best effort -- under a
    hard limit below `want` the test's own failure names the socketpair
    that could not be made.
    """
    comptime RLIMIT_NOFILE = 8 if CompilationTarget.is_macos() else 7
    var lim = Array[UInt64, 2](fill=UInt64(0))
    comptime LimPtr = type_of(Pointer(to=lim[0]))
    if external_call["getrlimit", c_int, c_int, LimPtr](
        c_int(RLIMIT_NOFILE), Pointer(to=lim[0])
    ) != 0:
        return
    if lim[0] >= UInt64(want):
        return
    lim[0] = UInt64(want) if lim[1] >= UInt64(want) else lim[1]
    _ = external_call["setrlimit", c_int, c_int, LimPtr](
        c_int(RLIMIT_NOFILE), Pointer(to=lim[0])
    )


def test_a_lane_past_the_wake_block_is_refused() raises:
    """`add_lane` refuses the lane past `_WAKE_MAX_LANES` and takes the last
    one that fits. A lane's wake words are one cache line of an 8192-byte
    block, room for 126 lanes, and `note_thread` writes a lane's line
    whatever its index, so a 127th lane -- 127 mounts under the
    zero-config pool -- wrote past the end of the block (B14). The last
    lane that fits is used as well as made: its thread count round-trips
    through the block's last line.
    """
    assert_equal(_WAKE_MAX_LANES, 126)
    _ensure_descriptors(1024)
    var pool = OffloadPool(4)
    for lane in range(_WAKE_MAX_LANES):
        pool.add_lane(String("/m") + String(lane))
    var refused = False
    try:
        pool.add_lane(String("/one-too-many"))
    except e:
        refused = True
        assert_true(
            String(_WAKE_MAX_LANES) in String(e),
            "the refusal does not name the cap: " + String(e),
        )
    assert_true(refused, "a lane past the wake block was accepted")
    var last = _WAKE_MAX_LANES - 1
    assert_equal(pool.lane_for(String("/m") + String(last)), last)
    if pool.ring_enabled:
        pool.note_thread(last, 1)
        assert_equal(pool.thread_count(last), 1)
        pool.note_thread(last, -1)
        assert_equal(pool.thread_count(last), 0)


def test_the_root_mount_takes_a_server_wide_options() raises:
    """`*` is the one request target that does not start with `/`, and the
    root mount (the empty prefix) takes it: a server-wide `OPTIONS *`
    reaches the root application, which reads `*` (review record LF41),
    where it would otherwise be answered 404 by no mount at all. A
    prefixed mount still matches only on a segment boundary.

    covers: B19
    """
    var mounts = List[String]()
    mounts.append(String(""))
    mounts.append(String("/app"))
    assert_equal(match_path_prefix(mounts, String("*")), 0)
    assert_equal(match_path_prefix(mounts, String("/")), 0)
    assert_equal(match_path_prefix(mounts, String("/app/x")), 1)
    assert_equal(match_path_prefix(mounts, String("/application")), 0)
    var prefixed = List[String]()
    prefixed.append(String("/app"))
    assert_equal(match_path_prefix(prefixed, String("*")), -1)
    assert_equal(match_path_prefix(prefixed, String("/app")), 0)
    assert_equal(match_path_prefix(prefixed, String("/application")), -1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
