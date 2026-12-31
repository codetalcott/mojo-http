"""What the backend's timers fire, and the deadlines the loop sweeps.

A timer's ident says whose it is (`TIMER_*`, in `loop/state.mojo`): the
application's tick, a stream's heartbeat (`_heartbeat`, in
`loop/streams.mojo`), the flush that follows SSE events (`_flush_streams`,
there too, one timer for the loop) or a request body that stopped
arriving. The loop's
other clocks -- the idle, send, linger and header deadlines -- are stamps
in `LoopState` (`slot_idle_deadline`, `slot_header_start`) that
`_sweep_deadlines` checks once a second, rather than a timer per request.
"""

from m0_server.event_loop_backend import EventLoopBackend
from m0_server.connection import ConnectionState
from m0_server.http.common_response import RequestTimeout
from m0_server.service import HTTPService
from std.time import perf_counter_ns

from m0_server.loop.state import (
    LoopState, TIMER_APP_TICK, TIMER_BODY, TIMER_SSE_FLUSH,
    TIMER_STREAM_HEARTBEAT, UNUSED, _close_slot, _notice_once, _slot_of,
)
from m0_server.h2.conn import is_h2_stream
from m0_server.loop.response import _send_error_to_fd, _take_owed_interim
from m0_server.loop.streams import _flush_streams, _heartbeat


def _on_timer[T: HTTPService, B: EventLoopBackend](
    mut handler: T, mut backend: B, mut st: LoopState, timer_ident: UInt,
):
    """A timer fired: the application tick, a stream's heartbeat, the
    loop's flush timer, or a request's body timer. Nothing arms a timer of
    any other kind: idle, send and header deadlines are swept
    (`_sweep_deadlines`)."""
    # Application tick: hand the handler its scheduled wakeup.
    if timer_ident >= TIMER_APP_TICK:
        # Re-arm FIRST — one-shot on both backends, and on epoll
        # the re-arm is also what clears the fired timerfd's
        # readability (the same level-triggered storm the SSE
        # heartbeat hit; see `_heartbeat`).
        backend.try_add_timer(TIMER_APP_TICK, st.config.app_tick_ms)
        handler.tick(Int(perf_counter_ns() // 1_000_000))
        # Whatever the handler broadcast is queued in per-slot
        # outboxes now; the SSE drain at the bottom of this pass
        # pushes it to the wire.
        return

    # Stream heartbeat timer: an SSE comment or a WebSocket ping,
    # depending on what the slot is — same cadence, same job
    # (keep intermediaries from timing the connection out, and
    # discover dead clients that never sent a FIN).
    if timer_ident >= TIMER_STREAM_HEARTBEAT:
        _heartbeat(handler, backend, st, timer_ident)
        return

    # The comment that follows SSE events: one timer for the loop, below
    # the body timers' range. The check under this would pass it over, and
    # on epoll an expired timer passed over is reported by every wait.
    if timer_ident == TIMER_SSE_FLUSH:
        _flush_streams(handler, backend, st)
        return

    # A body timer, the one kind left. Idle deadlines are swept, never
    # armed, so nothing has an idle timer to fire (review record LF26).
    if timer_ident < TIMER_BODY:
        return
    var fd_val = Int(timer_ident - TIMER_BODY)

    var slot = _slot_of(st, fd_val)
    if slot == UNUSED:
        return

    # A body timer ends a body that stopped arriving, and nothing
    # else. It closed its slot unasked -- a keep-alive connection
    # idle between requests, or one whose request was out on a pool
    # thread, whose provision `_close_slot` then RELEASED: the next
    # connection took the slot and was sent the pool thread's
    # response (B1). The arm below the decode in
    # `_frame_buffered` leaves no timer behind a body that is
    # complete, but an expiry already in this batch outlives any
    # delete: the body's last bytes and the timer can land in one
    # `wait`, the read first, and the pass that completes the body
    # then reaches the timer. Retired rather than skipped, because
    # epoll's timerfd is level-triggered and an unread expiry is
    # reported by every wait after it.
    if (
        st.provision_pool.provisions[slot].state.kind
        != ConnectionState.READING_BODY
        or st.offload.offloaded[slot]
    ):
        backend.try_delete_timer(timer_ident)
        return

    # A body that stopped arriving, refused whichever request it was; the
    # 408 goes only to a connection's first request.
    _notice_once(st.config.body_timeout_notice)
    if st.provision_pool.provisions[slot].keepalive_count == 0:
        _send_error_to_fd(
            st.tls, slot, fd_val, RequestTimeout(), _take_owed_interim(st, slot)
        )

    _close_slot(handler, backend, st, slot, fd_val)


def _expire_head[T: HTTPService, B: EventLoopBackend](
    mut handler: T, mut backend: B, mut st: LoopState, slot: Int,
):
    """End a connection whose head is still arriving, as the header timeout
    ends it: a 408 to a connection's first request, nothing to a kept-alive
    one's next, then the close. The sweep calls it once the timeout has
    passed, and a full loop that cannot wait for it (SPEC C23,
    `_reclaim_slot`). The 408 tells a client with a request in transit that
    it may repeat it (RFC 9110 §15.5.9), where a bare close says nothing.

    It is delivered, measured on macOS and Linux (#660): a client that has
    stopped sending has nothing unread here, so the close is a FIN behind
    the 408; one still sending its head reads the 408 too, and its next
    write is refused, that segment reaching a closed socket and being
    answered with a reset. So a client that writes its whole request before
    it reads (`http.client`) reports that write's error, not the 408.
    Draining what the socket holds before the close changes nothing for it
    (measured: its later segments still reach a closed socket); only a
    linger would, as the read path's does (`_reject_and_linger`, review
    record LF75), and here that would hold the slot a full loop takes back
    to free. The header timeout met at a read, a client still sending,
    lingers there; this is the quiet client's close, and the full loop's.
    `reclaim_probe.py`'s last phase pins both halves."""
    if st.provision_pool.provisions[slot].keepalive_count == 0:
        _send_error_to_fd(st.tls, slot, st.slot_fds[slot], RequestTimeout())
    _close_slot(handler, backend, st, slot, st.slot_fds[slot])


def _sweep_deadlines[T: HTTPService, B: EventLoopBackend](
    mut handler: T, mut backend: B, mut st: LoopState,
):
    """Idle-timeout sweep. Replaces the old per-request timerfd re-arm
    (one timerfd_settime per keep-alive request) with a once-a-second
    scan of active slots. Timeouts are whole seconds, so the 1 s sweep
    granularity changes nothing observable; the loop's wait() timeout
    of 1000 ms guarantees the sweep runs even when the server is idle.
    """
    if st.config.idle_timeout > 0 or st.config.header_read_timeout > 0 or st.tls.h2.on:
        var sweep_now = perf_counter_ns()
        if sweep_now - st.last_idle_sweep >= 1_000_000_000:
            st.last_idle_sweep = sweep_now
            var header_ns = st.config.header_read_timeout * 1_000_000_000
            for s in range(st.max_conns):
                if st.slot_fds[s] == UNUSED:
                    continue
                # A slot with a job in a pool thread is working, not idle,
                # and its request belongs to another thread — closing it
                # here would release a provision still in use.
                if st.offload.offloaded[s]:
                    continue
                if (
                    # With idle timeouts off, an HTTP/2 stream's is its body's.
                    (st.config.idle_timeout > 0 or is_h2_stream(st.slot_fds[s]))
                    and st.slot_idle_deadline[s] != 0
                    and sweep_now > st.slot_idle_deadline[s]
                ):
                    _close_slot(handler, backend, st, s, st.slot_fds[s])
                    continue
                # Header deadline, sweeping rather than by timerfd. A client
                # that connects and says nothing produces no read event, so
                # the check in `_read_headers` can never fire for it and
                # something has to notice on its own. Unlike the timerfd this
                # replaces, it also covers a client that stalls midway through
                # headers on a REUSED connection — that timer was armed on
                # accept and retired at the first complete header parse.
                if (
                    st.config.header_read_timeout > 0
                    and st.slot_header_start[s] != 0
                    and st.provision_pool.provisions[s].state.kind
                    == ConnectionState.READING_HEADERS
                    and sweep_now - st.slot_header_start[s] > header_ns
                ):
                    _expire_head(handler, backend, st, s)
