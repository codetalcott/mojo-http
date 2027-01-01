"""The work queue behind `--blocking-threads`: an acceptor loop, a pool of
handler threads, and two datagram channels between them.

The problem this exists for is measured, not argued
(`docs/notes/wsgi-against-gunicorn-and-the-pool.md`, "A slow view strands the
connections pinned behind it"): `HTTPService.func` runs synchronously on the
event loop, so one slow view stops every keep-alive connection that loop
happens to hold. One `/slow?ms=200` beside fast traffic takes fast-request p99
from 1.6 ms to ~194 ms while p50 does not move at all — not general slowdown,
a subset of connections stopped dead. More loops does not fix it: a keep-alive
connection belongs to the loop that accepted it under `--workers` and under
`--threads` alike.

The fix is to stop running the handler on the loop. The loop parses the
request, parks it here, and returns to `wait()`; a pool thread picks it up,
calls the handler, parks the response, and pokes the loop; the loop encodes
and writes it through the same `RESPONDING` path every other response takes.
No connection is hostage to whichever request some other connection is
running.

**This module knows nothing about Python or about handlers.** It is storage
and two socketpairs. The threads that consume it live in `m0_wsgi`, which is
the only package that may attach to an interpreter — the split is what keeps
libpython off the link line of everything else.

## Ownership, which is the whole safety argument

A job slot's entry is owned by exactly ONE thread at any moment, and the
ownership handoff is a sequentially consistent publish in memory:

    loop: park_request(slot)  ->  submit(slot)   ~~>  next_job() -> take_request(slot)
    pool: put_response(slot)  ->  complete(slot) ~~>  drain_completions() -> take_response(slot)

`submit` pushes the slot onto its lane's ring and `complete` onto the
completion ring (`ring.mojo`); a push is an atomic store that the pop's
atomic load synchronises with, so the writes before a `submit` are
visible to the thread that pops it. Nothing else is shared: the loop never
touches a slot between `submit` and its completion, and a pool thread
never touches one it did not receive. With `M0_POOL_RING=0` there are no
rings and the same two crossings are the socketpair syscalls they were
before 2026-09-05, whose kernel lock is the same fence.

The slot is also never *recycled* mid-flight. A client that disconnects while
its request is in a pool thread detaches the fd but leaves the provision
borrowed; the completion arrives, finds `slot_fds[slot] == UNUSED`, drops the
response and releases the slot then. A generation counter would detect that
race instead; holding the slot removes it.

## The socketpairs: the wake, and everything that carries a payload

Two `SOCK_DGRAM` pairs per lane, as before, and they still carry
everything that is not a bare slot: an inbound WebSocket message
(`TAG_WS_MESSAGE`), the poison pill, a stream abort, and an executor's job
batch and completion batch — the executor is the shim's asyncio loop,
which reads its lane with `add_reader`, and its datagram protocol is
untouched. Datagrams preserve message boundaries, so N pool threads
reading one channel each dequeue exactly one whole one: a pill retires one
thread, a message reaches one thread. And the completion end is something
kqueue/epoll can wake the loop on, exactly as a `BroadcastBus` channel is.

What a plain job or completion sends on them is a WAKE (`_POKE`, an 8-byte
datagram no reader mistakes for a slot), and only when the other side has
announced that it is parked:

- a pool thread that finds its ring empty spins for `POOL_SPIN_NS`
  (yielding after `POOL_YIELD_AFTER_NS`), then counts itself parked,
  re-checks the ring, and blocks; `submit` pushes, then reads that count,
  and wakes only if the lane needs it (below);
- the loop raises its own flag before `backend.wait` and re-checks the
  completion ring after raising it (`event_loop._wait_for_events`);
  `complete` pushes, then reads the flag, and pokes the completion
  channel only if it is set.

Announce, then re-check, then block — and push, then read the
announcement, then poke. Every one of those is sequentially consistent
(the stdlib's default), so one side always sees the other and a wake is
never lost. Reordering either sequence is a lost wakeup: a request
answered a second late, or at shutdown a thread that never reads its pill.

## The wake is elastic: one thread until a job has waited

Measured 2026-09-06 (docs/notes/elastic-pool.md): the zero-config pool
of eight threads served a trivial view at 0.67x the one-thread rate on
1.6x the cores, because a burst of jobs was taken by as many threads as
were awake and they then serialized on the GIL with an OS wake per
hand-off. The rules are in `next_job`, `submit`, `wake_aged` and
`stand_down`, and all off under `M0_POOL_ELASTIC=0` (the A/B knob, which
restores the rules of 2026-09-05):

- **One idle spinner per lane.** A thread that finds its ring empty spins
  only if no sibling is already spinning idle; otherwise it parks at
  once. The spinner sees every push itself.
- **`submit` wakes nobody while any thread of the lane is spinning, or
  busy and coming back.** A busy thread with an empty ring behind it comes back in
  microseconds and takes the job faster than a wake could land; a wake
  beside it is a second thread on the GIL for nothing. Only a lane whose
  every thread is parked (`_all_idle`: `threads <= parked`, spinners
  zero) gets a wake — and exactly one, because the wake retires the
  woken thread's parked count before the next push can look. Since
  2026-12-30 so does a lane whose every busy thread is STUCK
  (`_all_stuck`, SPEC E47): its job has been running for the threshold
  below, by the loop's own count of the lane (`LaneWatch`), so nobody is
  coming back and the job would wait the threshold out for nothing.
- **Threads on one ring of short jobs come back down to one**
  (`stand_down`, SPEC E48): a thread that ends its GIL slice with a
  sibling waiting for the GIL parks rather than queue behind it.
- **A ring nobody is draining is behind a slow view, and the LOOP wakes
  a sibling for it.** Once per pass `wake_aged` reads each lane's pop
  counter: moved since the last look, the ring is being drained, however
  deep; unmoved, the head has waited since the later of its push and the
  last look that saw the ring move or empty, and past `POOL_WAKE_AGE_NS`
  of that one parked thread is woken. **The loop looks when the head's
  threshold runs out, not at its next pass** (`next_look`): an idle
  loop with a job pending waits exactly until the earliest unjudged
  deadline (`wait_ns`, a wait's timeout rather than a registered timer,
  so nothing is ever left armed), and only once every deadline has been
  judged does it fall back to `POOL_WAKE_WAIT_MS`. With the cadence
  alone, a fast request that met one busy thread at low traffic waited
  for the next 1 ms pass however low its threshold -- 1.3 ms against
  0.07 with the eager wakes (2026-09-30); eager wakes are not the fix,
  for the reasons the next sentences give. On a free-threaded interpreter
  (`parallel`) `submit` wakes a parked thread whenever there is one and
  the wait counts from the push whatever the progress: a parked thread
  beside a queued job is an idle core there. A lane whose threads never
  attach — a Mojo or hold mount (`lane_gil_free`) — takes that count on
  any interpreter, against the spin (`POOL_FREE_WAKE_AGE_NS`) rather than
  the GIL threshold, and keeps the elastic `submit`: the progress rule held
  a compute route there to one thread, and eager wakes cost a trivial one
  a fifth of its rate. This
  replaced the chained wake (a thread that took a job poking a sibling
  for the rest — `_chain_wake`, kept for the knob-off arm): the hole
  the chain filled, a woken thread's socket poll consuming a sibling's
  wake, is now closed on every pass rather than once, because the ring
  is re-examined until it moves.
- **Every pool thread parks on a channel of its OWN, and is woken by
  name — the one that parked LAST first** (`register_thread`,
  `_park_on_own`, `_wake_registered`). The kernel's choice for N
  receivers blocked on one socket is wrong on both platforms: macOS
  wakes all of them (one datagram into eight blocked receivers costs
  59 µs of CPU against 3 into one) and Linux wakes the oldest,
  round-robin, so every job landed on the coldest thread and its cold
  interpreter thread state. Pills go to those channels too (`stop`),
  and a WebSocket message sent on the lane socket is followed by a wake
  to a parked thread, which polls the socket first thing. That wake
  finds only a thread already parked, so a thread on its way to its
  own channel looks at the lane socket AFTER announcing the park, as it
  re-checks the ring (`_park_on_own`): a message that landed while no
  thread was parked is taken there rather than left on the socket until
  a later job wakes the lane (SPEC I39). A thread that never registered
  (a test's, or every thread under the knob) parks on the lane socket
  under the old rule: one poke per parked thread, never one per push.

The spin is what makes a pool thread's park rare rather than free. At
130–180k rps the gap between jobs on one thread is a microsecond or two,
inside the spin, so most jobs are taken without a park and most submits
without a poke — the shape crossbeam's backoff gives Granian's blocking
thread. The spin runs DETACHED (the pool body saves its thread state
before `next_job`), so it holds no GIL. While spinning or working, the
thread polls its socket non-blocking once per `POOL_DGRAM_POLL_NS`, which
is how a pill or a WebSocket message reaches a thread that never runs dry.
The loop's flag starts SET and the inversion's driver never clears it: it
waits inside asyncio rather than in `_wait_for_events`, so every
completion pokes it — the datagram shape that path always had.

Submit is non-blocking on the loop side: a full ring (or, without rings, a
full queue) means "the pool is saturated". For a handler thread's lane the
loop's answer is to run that one request on its own thread rather than
drop it; for an asyncio executor's, which would run it there with
`run_until_complete`, the request waits for room instead (SPEC L39,
`OffloadLoopState.waiting_slots`). Pool threads complete through rings
sized for the pool's `max_inflight`. An executor alone may have more than a
pool's default (`executor_inflight`, SPEC L43); its completions are queued in its own
state, sized by `job_entries()`, and announced in datagrams of at most
`SUBMIT_BATCH_MAX` slots.
"""

from std.collections import Optional
from std.ffi import c_int, external_call

from m0_server.c.fcntl import set_nonblocking
from m0_server.c.fd import Fd
from m0_server.c.socket import (
    send, recv, close, setsockopt, SocketOption, SOL_SOCKET,
)
from m0_server.c.socketpair import socketpair_dgram
from m0_server.http import HTTPRequest, HTTPResponse
from m0_server.c.platform import MSG_DONTWAIT
from m0_server.ring import Ring, atomic_at
from std.atomic import Atomic
from std.os import abort, getenv
from std.time import perf_counter_ns
from std.sys import stderr

# The channels' datagrams, codec and bounded send are offload_wire.mojo's.
# Every name is imported here too, so callers keep importing it from this
# module.
from m0_server.offload_wire import (
    _JOB_BYTES, _POISON, _POKE, TAG_STREAM_ABORT, _ABORT_BYTES,
    STREAM_GEN_NONE, COMPLETE_BATCH_MAX, TAG_JOB_BATCH, SUBMIT_BATCH_MAX,
    TAG_WS_MESSAGE, _WS_HEADER, SEND_TRIES, send_bounded, PILL_WAIT_NS,
    stop_deadline, ns_left, _offer_until, append_i64_le, read_i64_le,
    ACK_BYTES, ACK_DISCONNECT, append_i32_le, read_i32_le, encode_ack,
    decode_ack, _encode_job, _decode_job, stream_gen_seed,
    _encode_job_batch, _encode_completions, _sched_yield,
)


comptime OFFLOAD_MAX_INFLIGHT = 256
"""Jobs that may be outstanding at once, across all pool threads: the
default of `OffloadPool.max_inflight`, which a lone asyncio executor's pool
raises (`executor_inflight`, SPEC L43).

Not a throughput knob — a bound on how much the channels must hold. Linux
charges a UNIX datagram's whole `skb` (several hundred bytes of overhead for
an 8-byte payload) against the RECEIVER's `SO_RCVBUF`, and caps a
non-privileged `SO_RCVBUF` at `net.core.rmem_max` (212 KB by default). 256
jobs fit that with room to spare on every platform this runs on. Past the
bound a request for a pool thread's lane runs on the loop, as on a server
without the flag, and one for an asyncio executor's lane WAITS for a job to
come back (`OffloadLoopState.waiting_slots`, SPEC L39): run on the loop that
one was a `run_until_complete` there, and a handler that awaited stopped the
loop until it returned. Neither drops a request.

It also sizes the pool's job tables (`OffloadPool.requests`): an entry per
job that can be in flight, not per slot.
"""

comptime EXECUTOR_MAX_INFLIGHT = 1024
"""The most requests a loop hands a lone asyncio executor at once, when it
has that many connections (`executor_inflight`, SPEC L43): the default
connection count, so a default server has no bound to meet.

Not higher, because the job tables are sized by it: at 4096 the executor's
idle share of a connection slot measured 468 B between 1024 and 16384
connections, against the 360 B `smoke-max-connections` holds it to (SPEC
C27). At 1024 the tables cost the same at every connection count from
there up, 672 KB a loop over the 256 they held (idle RSS, macOS M4,
2026-11-17)."""


def executor_inflight(max_connections: Int, asked: Int = -1) -> Int:
    """How many requests may be in flight on a loop whose one lane is an
    asyncio executor's: as many as it has connections, since a connection
    has one request in flight at most, up to `EXECUTOR_MAX_INFLIGHT`.

    256 held an application to 256 handlers awaiting at once -- an upstream
    call, a long poll -- with the 257th request waiting for one to finish,
    where uvicorn overlaps them all. The cap keeps a server asked for tens
    of thousands of connections from reserving a request and a response
    for each (SPEC C26); past it a request waits, as before (L39).

    `asked` is `M0_EXECUTOR_INFLIGHT` as m0serve read it
    (`ServeOptions.executor_inflight`), -1 when it is unset. It replaces
    the cap and never the connections: a loop has no more requests to hand
    over than it has connections. Read by m0serve, not here, so a value it
    cannot use is named on stderr and `--doctor` reports the result."""
    var cap = asked if asked >= 1 else EXECUTOR_MAX_INFLIGHT
    return min(max_connections, cap)


comptime WAITING_COMPACT_AT = 32
"""Taken entries a waiting queue may keep before it compacts
(`OffloadLoopState.take_waiting`): below it a short queue is never moved."""

comptime SUBMIT_RETRY_FIRST_NS = 1_000_000
"""How long the loop waits after an executor's channel refuses a submit
before it offers what waits again (`OffloadLoopState.back_off`, SPEC L44):
the millisecond it always waited, so a channel that was full for an instant
costs what it did."""

comptime SUBMIT_RETRY_MAX_NS = 64_000_000
"""The longest the loop waits between offers to a channel that goes on
refusing, each refusal in a row doubling the wait from
`SUBMIT_RETRY_FIRST_NS`. A channel refuses because its executor is not
reading: an application blocking its own asyncio loop. The loop retried
every millisecond, and on Linux, where the channel holds 555 one-job
datagrams, a default server with 1000 requests behind a blocked
application spent 66% of a core retrying, 100% with 4000 (measured
2026-11-17, docs/notes/a-refused-batch-backs-off.md). A completion ends
the wait at once: the executor that sent it is reading again. The ceiling
is how late the first offer can be once an executor reads again without
completing anything, every request it read being a long poll."""


comptime NO_ENTRY: Int32 = -1
"""`OffloadPool.slot_entry` for a slot with no job parked."""

comptime POOL_SPIN_NS = 10_000
"""How long a pool thread whose ring is empty keeps looking before it
parks. Longer than the gap between jobs at the rates the pool serves
(1–2 µs at 130–180k rps). Measured against 30 µs on the same day: the
same throughput at 16 and 256 connections, and ten points less CPU on
the pool thread at 16 (docs/notes/pool-ring-handoff.md). The default of
`OffloadPool.spin`, which `M0_POOL_SPIN_US` overrides for measurement."""

comptime POOL_YIELD_AFTER_NS = 2_000
"""Into the spin, the point after which each look is followed by
`sched_yield`, so a thread waiting past the common gap gives its core up
to whatever else wants it."""

comptime POOL_DGRAM_POLL_NS = 100_000
"""How often a pool thread that is not parked polls its socket
non-blocking. Only pills and payload datagrams (an inbound WebSocket
message) ride the socket now, so this bounds how late one is noticed by a
thread that never runs out of ring work: one recv per 100 µs is a few
tenths of a percent of the thread."""

comptime POOL_WAKE_AGE_NS = 200_000
"""How long the SAME job may sit at the head of a lane's ring, unmoved,
before the LOOP wakes a parked sibling for it (`wake_aged`, once per
pass).

The elastic pool's threshold, `T`. Below it the pool behaves as ONE
handler thread: `submit` wakes nobody while a thread is busy or spinning
on the lane, because a thread that is a few microseconds from coming back
takes the job faster than a wake can land, and a burst of trivial jobs
taken by N threads serializes on the GIL with an OS wake per hand-off —
zero-config's eight threads served a trivial view at 0.67x the one-thread
rate on 1.6x the cores (docs/notes/elastic-pool.md). Above it a thread is
inside a view that is not coming back soon, and the isolation the pool
exists for needs a sibling: a fast request behind two 200 ms views waits
this long plus a wake, against the view's whole hold time without the
pool.

It is time WITHOUT PROGRESS that is measured, not the head's age since
submit. A ring 256 deep behind one thread taking 4 µs a job holds a head
that is a millisecond old and moving every 4 µs, and waking a sibling
for its age puts N threads on the GIL for a queue one thread drains
faster — measured at 256 connections as 0.90x the one-thread rate with
400 such wakes a run; and looking for the SAME job at the head across
the loop's passes is no better there, because a pass at 256 connections
is longer than `T` and every look finds a fresh head as old as the
backlog. The ring's pop counter is the signal: if it advanced since the
loop last looked, the ring is being drained, however deep; if it did
not, the head has waited since the later of its push and the last look
that saw progress, and past `T` of that a thread is not coming back —
the case a sibling is for. Chosen by measurement, recorded in the note."""

comptime POOL_FREE_WAKE_AGE_NS = 10_000
"""`POOL_WAKE_AGE_NS` for a lane whose threads never attach to the
interpreter (`OffloadPool.lane_gil_free`), counted from the head's push
whether or not the ring is moving.

The progress rule exists because a sibling woken beside a draining GIL
lane only queues for the GIL. A Mojo mount's lane has no GIL, and the rule
held it to one thread: `/native/search` on four threads served 15k rps at
1.2 cores where the eager wakes served 42k at 4.2 (Apple M4, 8
connections, 2026-09-14). The eager wakes are not the answer either: they
cost the trivial `/native/probe` 21 % (197k to 156k rps, on 50 % more
CPU), because a push beside a busy thread wakes a sibling for a job the
busy thread takes in microseconds. So `submit` keeps the elastic rule and
only the stall check changes. Its threshold is the idle spin
(`POOL_SPIN_NS`): a job that has waited longer than a sibling would have
spun for it is waiting for nothing a wake could not fix. Measured around
it -- 5 µs and 20 µs bracket the spin: sel=100 at 42.2k and 41.7k, sel=25 at
76.8k and 72.5k (78k eager), the probe at 197k either way, where 200 µs
left sel=25 at 36k. Against the progress rule on the built lane, two runs
each: sel=100 42.9k against 15.7k (p50 175 µs against 508), sel=25 75.7k
against 36.6k; the price is on the lightest routes, the probe 195k on 1.57
cores against 199k on 1.51 and sel=5 111k against 115k."""

comptime POOL_WAKE_WAIT_MS = 1
"""The loop's longest `wait` while a job sits on a lane's ring.

The age check runs once per pass, and under load a pass is every 10–30
µs; an IDLE loop parks in `kevent`/`epoll_wait` for up to a second, which
would be a job behind a slow view waiting a second for its sibling.
`_wait_for_events` bounds the timeout to this whenever `jobs_pending`, so
the wait costs nothing while the rings are empty and a pending job is
looked at within a millisecond, the granularity of `epoll_wait`.

Since 2026-09-30 it is the fallback cadence, not the look: while a head's
deadline is still to come the loop waits exactly until it
(`OffloadPool.next_look`, `wait_ns`), and this bounds only the waits
after every deadline has been judged -- a head a woken thread has not
popped yet, or a lane whose threads are all busy -- which is where it
re-sends a wake a socket poll consumed. A millisecond there was a
millisecond on every request that met a busy thread at low traffic."""

comptime _WAKE_BYTES = 8192
"""The wake words: the loop's parked flag at +0, the registered-thread
counter at +8 and the park sequence at +16; then per lane at
`_WAKE_LANE_BASE + lane * _WAKE_LANE_STRIDE` a count of threads parked on
the LANE socket (+0), the last datagram-poll time (+8), the wakes in
flight to that socket (+16), the idle spinners (+24), the threads serving
the lane (+32), the wakes `wake_aged` sent (+40), the wakes `submit` sent
(+48) and the threads parked on their OWN channel (+56): 64 bytes a lane.
That is not a cache line of its own. Apple silicon's lines are 128-byte,
so two neighbouring lanes share one, and the block comes from `malloc`,
which aligns to 16, so a lane's words can straddle two. A 128-byte
stride with a 128-aligned block measured no faster on an M4 (fork
review LF24, bench/results/pool-ab-2026-10/)."""
comptime _WAKE_THREADS = 8
comptime _WAKE_SEQ = 16
comptime _WAKE_LANE_BASE = 128
comptime _WAKE_LANE_STRIDE = 64
comptime _WAKE_MAX_LANES = (_WAKE_BYTES - _WAKE_LANE_BASE) // _WAKE_LANE_STRIDE

comptime _THREAD_STRIDE = 64
"""Bytes per registered pool thread in the thread block (`reserve_threads`):
its state (+0: running, parked, woken), the sequence it parked with (+8),
its lane (+16; -1 before registration, -2 after leaving), the two ends of
its own wake channel (+24 read, +32 write) and a pill it read while
holding a job (+40): 64 bytes a thread, in a block from `malloc`, so not
a cache line of its own (see `_WAKE_BYTES`, and LF24's measurement).

Why a channel per thread: the kernel decides which of N threads blocked
in `recv` on one socket a datagram wakes, and both platforms decide
badly for this pool. macOS wakes EVERY one of them (measured: one
datagram into eight blocked receivers costs 59 µs of CPU against 3 into
one, and they take turns serving), and Linux wakes exactly one but the
OLDEST — round-robin, so each job lands on the coldest thread. With its
own channel a thread is woken by name, and `_wake_registered` names the
one that parked LAST: the thread whose caches, and whose interpreter
thread state, are still warm. docs/notes/elastic-pool.md has the
measurement."""
comptime _TR_STATE = 0
comptime _TR_SEQ = 8
comptime _TR_LANE = 16
comptime _TR_READ = 24
comptime _TR_WRITE = 32
comptime _TR_PILL = 40
comptime _TS_RUNNING = 0
comptime _TS_PARKED = 1
comptime _TS_WOKEN = 2
comptime _OWN_NONE = 0
comptime _OWN_POKE = 1
comptime _OWN_PILL = 2
comptime _OWN_DEAD = -1

comptime WS_DATAGRAM_MAX = 65546
"""The largest inbound-WebSocket datagram a submit channel carries, and so
the buffer both of its readers post: a pool thread's (`m0_wsgi.blocking_pool`)
and the executor shim's read of its lane, `_WS_DATAGRAM_MAX` there because
the shim is Python and cannot import this -- `render_shim.py --check`, in
the docs gate, holds the two equal.

The channel's own socket buffer, 64 KB, plus a tag header. Both readers
read WITHOUT `MSG_TRUNC`: a SOCK_DGRAM datagram larger than the buffer is
copied up to it and the rest DISCARDED, the short count looking exactly
like a short message. So no sender puts a larger one on the channel --
`send_ws_message` refuses it here, and `m0_wsgi.handler` refuses its
executor tag against this same bound -- and the loop handler, which ends a
socket whose message could never fit with a Close carrying 1009 (SPEC I26)
rather than park it for ever, sizes that check by `ws_message_room`, the
arithmetic `send_ws_message` refuses by. The loop's `max_message_size` does
not keep a message under this, though comments here once said so: it is
`max_request_body_size`, 4 MB by default."""

comptime JOB_REQUEST = 0
"""`PoolJob.kind`: an ordinary request, `slot` names it."""
comptime JOB_WS_MESSAGE = 1
"""`PoolJob.kind`: an inbound WebSocket message, in the caller's buffer."""
comptime JOB_STOP = 2
"""`PoolJob.kind`: the poison pill; this thread is done."""
comptime JOB_NONE = 3
"""`PoolJob.kind`: nothing to serve — a wake datagram, an empty
non-blocking read, or a shape this version does not serve. `next_job`
waits instead of returning it; `try_next_job` returns it for "nothing
yet", and `m0_wsgi.blocking_pool` tests for it."""


@fieldwise_init
struct PoolJob(Copyable, Movable):
    """What `next_job` took off the channel — a view into the caller's buffer.

    The payload is deliberately NOT copied out: a WebSocket message can be
    the size of the whole receive buffer, and the thread that read it is the
    only thread that will look at it.
    """

    var kind: Int
    var slot: Int
    var opcode: Int
    var chan_start: Int
    var chan_len: Int
    var payload_start: Int
    var payload_len: Int

comptime _OFFLOAD_SOCKET_BUF = 262144


def _size_socket(fd: Int):
    """Best-effort: default UNIX datagram buffers are far too small (2 KB on
    macOS) to hold `OFFLOAD_MAX_INFLIGHT` jobs."""
    try:
        setsockopt(
            Fd(c_int(fd)), Int32(SOL_SOCKET),
            SocketOption.SO_SNDBUF.value, Int32(_OFFLOAD_SOCKET_BUF),
        )
    except:
        pass
    try:
        setsockopt(
            Fd(c_int(fd)), Int32(SOL_SOCKET),
            SocketOption.SO_RCVBUF.value, Int32(_OFFLOAD_SOCKET_BUF),
        )
    except:
        pass


def ws_message_room(channel: String) -> Int:
    """The largest payload one `TAG_WS_MESSAGE` datagram carries for a socket
    that joined `channel`: `WS_DATAGRAM_MAX` less the header and the name.

    What `OffloadPool.send_ws_message` refuses above, and what the loop
    handler asks before it sends, ending the socket with 1009 past it (SPEC
    I26). One function for both, because a check that disagreed with the
    encoder by a byte would let through a message the encoder then refuses,
    and the handler parks a refused message and retries it -- for ever, for
    one that can never fit."""
    return WS_DATAGRAM_MAX - _WS_HEADER - channel.byte_length()


def match_path_prefix(prefixes: List[String], path: String) -> Int:
    """Index of the longest prefix in `prefixes` that `path` falls under, or -1.

    A prefix matches only on a segment boundary, so `/app` covers `/app` and
    `/app/x` but never `/application`. The empty prefix is the root: it
    matches every path at length 0, and any deeper prefix outranks it. That
    includes `*`, the one target that does not start with `/`: a
    server-wide `OPTIONS *` is the root application's to answer, as it is
    the one application's under gunicorn or uvicorn (review record LF41).

    Lives here rather than in the WSGI layer because both callers need the
    same answer and there must be exactly one of it -- `m0serve`'s mount
    router picks the application, this pool's `lane_for` picks the worker,
    and a second copy of segment-boundary matching is how `/app` starts
    swallowing `/application` again.
    """
    var best = -1
    var best_len = -1
    for i in range(len(prefixes)):
        ref prefix = prefixes[i]
        var n = prefix.byte_length()
        if n <= best_len:
            continue
        if not path.startswith(prefix):
            continue
        if n > 0 and path.byte_length() > n and path.as_bytes()[n] != UInt8(ord("/")):
            continue
        best = i
        best_len = n
    return best


struct LaneWatch(Copyable, Movable):
    """What the loop knows about the jobs one lane has out, from its own
    pushes and completions and the ring's pop count: whether every one of
    them is behind a thread that has been inside a view for a while.

    A pushed job gets the lane's next number, and the ring is a FIFO, so a
    pop count of `P` says exactly that the jobs numbered below `P` were
    taken. The watch keeps the last count read (`mark`, at `mark_ns`) and
    the one before it (`known`), a threshold apart: a job numbered below
    `known` that is still out was taken at least a threshold ago and has
    not come back.

    What has to be measured is the time inside a VIEW, and two waits look
    like it and are not. The wait in the ring: at saturation the last job
    of a burst is a millisecond old when a thread takes it, and
    microseconds from done, which is why the count is of pops and not of
    pushes. And the wait for the interpreter lock, a slice for each thread
    ahead, which a thread spends with its job already taken: so the loop
    marks a count only while no thread is waiting for the lock
    (`OffloadPool._gil_waited`), and every job below a mark was running by
    then.

    Loop-only, and nothing a pool thread pays for."""

    var pushed: Int
    """Jobs pushed on the lane: the next one's number."""
    var out: Int
    """Pushed and not yet given back."""
    var known: Int
    """Jobs numbered below this were running at least a threshold ago."""
    var fresh: Int
    """Jobs out numbered `known` or above: queued, or taken too recently
    to call."""
    var mark: Int
    var mark_ns: Int
    """The ring's pop count as last read, and when."""
    var since_mark: Int
    """Jobs out numbered `mark` or above."""

    def __init__(out self):
        self.pushed = 0
        self.out = 0
        self.known = 0
        self.fresh = 0
        self.mark = 0
        self.mark_ns = 0
        self.since_mark = 0

    def push(mut self) -> Int:
        """A job went onto the ring; its number."""
        var number = self.pushed
        self.pushed += 1
        self.out += 1
        self.fresh += 1
        self.since_mark += 1
        return number

    def back(mut self, number: Int):
        """Job `number` was given back: answered, or abandoned."""
        self.out -= 1
        if number >= self.known:
            self.fresh -= 1
        if number >= self.mark:
            self.since_mark -= 1

    def due(self, now: Int, age_ns: Int) -> Bool:
        """Whether a threshold has passed since the last `look`."""
        return now - self.mark_ns >= age_ns

    def look(mut self, pops: Int, now: Int):
        """The loop's look at the ring, a threshold or more after the last
        (`due`): `pops` was just read, and nobody who took a job was
        waiting for the interpreter lock."""
        self.known = self.mark
        self.fresh = self.since_mark
        self.mark = pops
        self.mark_ns = now
        # Every job that was taken and given back is numbered below
        # `pops`, so those at or above it are exactly the ring's.
        self.since_mark = self.pushed - pops

    def stuck(self, now: Int, age_ns: Int) -> Bool:
        """Whether jobs are out and every one was running at least `age_ns`
        ago. The second half is for a loop that has been asleep: its last
        look is itself a threshold old, and nothing newer is out."""
        if self.out == 0:
            return False
        return self.fresh == 0 or (
            self.since_mark == 0 and self.due(now, age_ns)
        )


def pool_rings_enabled() -> Bool:
    """Whether a pool hands its jobs over in memory: always, but for the A/B
    knob `M0_POOL_RING=0`. A queue the loop cannot see into cannot be timed,
    so `--queue-timeout` is refused beside it."""
    return getenv("M0_POOL_RING", "") != "0"


comptime QUEUE_TARGET_SHARE = 10
"""A standing queue is shed down to this share of the queue timeout: a
hundred milliseconds of a second (`LaneShed`)."""


struct LaneShed(Copyable, Movable):
    """Whether one lane's queue is overloaded, by the wait of the job at the
    ring's head (`OffloadPool.take_overdue`, SPEC E49).

    A burst makes a queue that drains; overload makes one that stands. So a
    job is refused once it has waited the whole timeout, and, while the
    queue STANDS, once it has waited the target, a tenth of that. The queue
    stands when its head's wait has been above the target at every look for
    a whole timeout, and goes on standing until a timeout has passed with
    nothing refused. Refusing at the timeout alone keeps a server at its
    full rate and every answer a timeout late: the queue is then exactly a
    timeout long for as long as the overload lasts. The two times are
    CoDel's (RFC 8289), whose queue is of packets.

    Loop-only."""

    var above_since: Int
    """The first of the unbroken run of looks that found the head past the
    target; 0 when the last did not."""
    var last_shed: Int
    """When a job of this lane was last refused; 0 before the first."""

    def __init__(out self):
        self.above_since = 0
        self.last_shed = 0

    def look(mut self, waited: Int, now: Int, timeout_ns: Int) -> Bool:
        """The loop's look at a head that has waited `waited`; whether the
        queue stands."""
        if waited <= timeout_ns // QUEUE_TARGET_SHARE:
            self.above_since = 0
            return False
        if self.above_since == 0:
            self.above_since = now
        return now - self.above_since >= timeout_ns or (
            self.last_shed != 0 and now - self.last_shed < timeout_ns
        )


struct OffloadPool(Movable):
    """Job storage plus the two channels; created by the caller, not the loop.

    Constructed BEFORE `run_event_loop` and outliving it, because the pool
    threads hold its address for their whole lives and the loop's own locals
    do not exist yet when they are spawned. `capacity` must be the server's
    `max_connections`: slots index this directly, exactly as they index the
    provision pool.

    Pass `addr()` to `run_event_loop` as `offload_addr`, and to each pool
    thread's argument block.
    """

    var lane_prefixes: List[String]
    """Path prefixes naming the extra submit lanes, parallel to
    `lane_submit_read`/`lane_submit_write` with lane 0's prefix first.

    Empty for an unmounted server: one lane, every job to it, exactly the
    shape this pool had before mounts existed. With `--mount`, one lane per
    mount, so a job reaches the worker that owns that application instead of
    whichever worker happens to read the datagram first — which with one
    channel is a coin flip, not a design.
    """

    var lane_submit_read: List[Int]
    """Read ends for lanes 1..N (lane 0 is `submit_read`)."""

    var lane_submit_write: List[Int]

    var submit_read: Int
    """Pool threads block here. Blocking on purpose — a parked worker sleeps.

    Lane 0's read end; `submit_read_fd(lane)` is the general accessor."""

    var submit_write: Int
    """The loop sends jobs here; non-blocking, so a full queue is visible."""

    var complete_read: Int
    """Registered with the backend like a bus channel; the loop drains it."""

    var complete_write: Int
    """Pool threads poke the loop here."""

    var requests: List[Optional[HTTPRequest]]
    """The parked requests, one ENTRY per job in flight, never one per slot.
    At most `OFFLOAD_MAX_INFLIGHT` jobs exist at once (the loop submits only
    while `OffloadLoopState.accepting`), so the table holds that many
    whatever the slot count, and `slot_entry` names a slot's entry. Sized
    by the slots, this and `responses` were 752 B a slot: 46 MB of a loop's
    idle memory at 61000 slots, for a few hundred jobs (#657)."""

    var responses: List[Optional[HTTPResponse]]
    """The answers, in the entries `requests` uses."""

    var slot_entry: List[Int32]
    """Each slot's entry in `requests` and `responses`, or `NO_ENTRY`.

    The loop alone writes it: `park_request` takes an entry and names it
    here, before the submit that publishes the job -- the edge that
    published the request itself when the tables were per slot -- and
    `unpark_request`, `take_response` and `discard` give it back. A pool
    thread reads it after it has received the job, and is done with the
    entry before its completion, which is what the loop waits for before
    giving it back. Every lookup goes through the slot's own index, so a
    write meant for one slot cannot land on another slot's job."""

    var free_entries: List[Int]
    """Entries no job holds: a stack only the loop touches."""

    var errored: List[Bool]
    """The handler raised for this slot. Written by the pool thread before
    `complete` and therefore published by the same edge as the response; the
    loop reads it to reproduce the synchronous path's `should_close = True`,
    which it cannot infer from a 500 that a handler might have returned
    deliberately."""

    var stream_chunk_read: Int
    var stream_chunk_write: Int
    var stream_ack_read: Int
    var stream_ack_write: Int
    """The streaming channels, -1 until enabled. Chunks travel producer→loop
    as bus-shaped datagrams on ONE pair (`enable_stream_channel`) —
    `stream_chunk_read` is what the wiring passes to `run_event_loop` as its
    `bus_read_fd` — from an asyncio executor and from `--blocking-threads`
    pool threads streaming WSGI iterables alike. Drain acks travel
    loop→producer as `(slot: i32, bytes: i32)` datagrams, which is what
    makes a producer's wait for credit mean something: the executor's base
    pair is `enable_base_stream_ack` (a lane's is `enable_stream_ack`), and
    a pool thread's is its own, registered per slot in `slot_ack_fd`.
    `executor_active` marks an executor; `chunk_active` marks the channel."""

    var chunk_queued: Int
    """The address of one atomic word: the bytes of frames sent on the chunk
    channel that the loop has not read. 0 until `enable_stream_channel`.
    Every producer adds what it sends (`send_stream_chunk`) and the loop
    takes off what it reads (`chunk_bytes_read`), whoever sent it and
    whether or not its stream is still there. In a block of its own, as the
    wake words are, because threads write it: this struct is not where one
    may."""

    var hold_notify_fd: Int
    """This loop's own BroadcastBus write end, or -1: where a pool thread
    sends an `M0-Hold` it took, so the subscription lands in the LOOP's
    registries rather than the pool thread's own. Set by the wiring under
    `--realtime --blocking-threads`; a pool thread reads it through its
    `ThreadContext`. The loop's channel and no other: slot numbers index
    this loop's provisions and mean nothing to any other loop."""

    var slot_lane: List[Int]
    """Which lane each slot's in-flight job was submitted on; stale between
    jobs and overwritten by the next `submit`. What routes a drain ack (and
    nothing else) to the executor that owns the slot — credit sent to a
    different executor is a permanently stalled stream, because the shim's
    `send()` awaits a window only its own ack fd replenishes."""

    var lane_ack_read: List[Int]
    var lane_ack_write: List[Int]
    """Per-lane drain-ack pairs, parallel to `lane_prefixes`; -1 where a
    lane has no executor (a WSGI lane, whose slots never stream). The chunk
    channel stays SHARED — slots are unique per loop so chunks are already
    addressed, and one datagram queue is globally FIFO, which is what keeps
    the recycled-slot argument true with two writers — but acks cannot
    share: credit belongs to the executor that owns the slot."""

    var slot_ack_fd: List[Int]
    """Per slot, the ack fd of a POOL THREAD streaming this slot's body, or -1.

    A pool thread streaming a WSGI iterable is a second producer on the
    chunk channel, and its credit has to come back to that thread — not to
    a lane, since N threads share one. So the thread writes its own ack
    write end here (before its begin frame; the frame's send publishes the
    write), `ack_stream` routes by it first, and `slot_channel_stream`
    reads it to know the slot is a channel stream at all. The LOOP clears
    it — at accept, and where a stream ends — because a stale entry would
    make a later `M0-Hold` on the same slot look like a channel stream:
    chunk-framed, acked into a pair nobody reads, and denied the comment
    heartbeat that keeps it alive through a proxy."""

    var aborts: List[Int]
    """`(slot, gen)` pairs `drain_completions` took off the channel as
    `TAG_STREAM_ABORT` datagrams, flattened; the loop takes them with
    `take_aborts`. Loop-side only."""

    var _drain_buf: List[UInt8]
    """The completion channel's receive buffer, sized once for the largest
    datagram it carries. It used to be allocated and zero-filled a byte at
    a time -- two thousand `append`s -- on every read of the channel."""
    var sweep_every_pass: Bool
    """The loop runs its per-pass outbox sweep even when no slot streams.

    Set by the pump wiring — an executor THREAD draining this loop's
    submits — and by nothing else. The sweep's miss path costs the loop
    thread 1.2 µs per pass, and under the pump that microsecond turned
    out to be load-bearing: without it the loop returns to `wait` sooner,
    a pass batches fewer submits, and the executor takes more wakes per
    request — measured at −3% rps and +6% CPU at c16 (nothing at c256).
    Every other shape (a Mojo-native server, the WSGI pool, the inverted
    executor, which IS the loop's thread) skips the sweep while
    `OffloadLoopState.streaming_hint` is zero: +3.5% on the hello row,
    +4% inverted. Accidental pacing, kept deliberately and named
    (docs/notes/pump-pacing.md)."""

    var capacity: Int

    var max_inflight: Int
    """Jobs that may be outstanding at once: `OFFLOAD_MAX_INFLIGHT` unless
    the pool was built for a lone executor (`executor_inflight`). It sizes
    the job tables and is what `OffloadLoopState.accepting` holds to."""

    var ring_enabled: Bool
    """The in-memory handoff (module docstring). Off under `M0_POOL_RING=0`,
    and always off for a disabled pool."""

    var job_rings: List[Ring]
    """Per lane, the ring `submit` pushes onto and `next_job` pops from:
    `job_rings[i]` is lane `i`'s, rings on or off. An executor lane gets one
    too and never uses it (its jobs are batched datagrams). Without rings
    every one is disabled, which both sides read as "this lane is
    datagrams"."""

    var done_ring: Ring
    """The one completion ring: every pool thread pushes, the loop pops."""

    var wake_base: Int
    """The `_WAKE_BYTES` block of parked flags, or 0 without rings."""

    var elastic: Bool
    """The elastic wake rules (`POOL_WAKE_AGE_NS`): one idle spinner per
    lane, `submit` waking nobody while a thread is busy or spinning, and
    the loop's age check in place of the chained wake. Off under
    `M0_POOL_ELASTIC=0` — the A/B knob, which restores the eager rules of
    2026-09-05: every idle thread spins, every push into a parked lane
    pokes, and a thread that takes a job pokes a sibling for the rest.
    Always off without rings."""
    var debug: Bool
    """`M0_POOL_DEBUG` was set at construction: a pool thread histograms its
    ring wait, and the loop and the threads print their counters at
    shutdown. Read once here so the per-request path never
    consults the environment."""

    var submit_ns: List[Int]
    """Per slot, when its current job was parked (`park_request`), the
    loop's clock. Written and read by the loop thread only — `wake_aged`
    reads it as the job's identity on a recycled slot and as the earliest
    its wait can have begun — so no atomics."""

    var lane_pops: List[Int]
    var lane_progress: List[Int]
    """Per lane, the ring's pop count `wake_aged` last saw and when it
    last saw the count move (or the ring empty): the last moment the
    lane is known to have been draining. Loop-only."""

    var lane_watch: List[LaneWatch]
    """Per lane, which jobs are out and for how long (`LaneWatch`): what
    lets `submit` wake a sibling at the push. Loop-only."""

    var job_number: List[Int]
    """Per job entry, its number on its lane's watch, or -1 when it is on
    none (not pushed yet, or an executor's). Loop-only."""

    var gil_waiters_addr: Int
    """The word counting pool threads that hold a job and are parked for
    the interpreter lock, or 0 where there is none (`BlockingPool.start`
    sets it, to its turn block's). See `_gil_waited`."""

    var lane_shed: List[LaneShed]
    """Per lane: whether its queue is overloaded (`take_overdue`)."""

    var last_look: Int
    """The clock `wake_aged` last looked at, 0 before its first look.
    `next_look` offers only a deadline later than this: one the look has
    already judged -- woken for, or found nobody parked to wake -- is not
    offered again, so each head's deadline is looked at once. Loop-only."""

    var app_line: Int
    """Accept sharing's executor words for this worker
    (`AcceptShare.app_line`), or 0: where a lone asyncio executor stamps
    that it has handed the application requests. Set by the wiring before
    the executor's thread starts."""

    var parallel: Bool
    """The FREE-THREADED rule: `submit` wakes a parked thread whenever
    there is one (a parked thread beside a queued job is an idle core,
    not a GIL waiter), and `wake_aged` counts a head's wait from its
    PUSH, whatever the pop counter did. False on a GIL build, where a
    busy thread takes the job sooner than a wake could land and a
    draining ring is left alone. Set by the wiring from the
    interpreter's own answer (`set_parallel`); the single spinner and
    the wake by name on each thread's own channel apply either way.
    `M0_POOL_PARALLEL=1`/`0` overrides it, the A/B knob. Measured on
    3.14t (docs/notes/elastic-pool.md): with the GIL rules the fast
    route's p99 under slow views was 8–10 ms against 2–4 with the eager
    wakes, and neither variant of the stall check moved it."""

    var _parallel_forced: Int
    """-1 when the knob is unset, else what it said."""

    var lane_gil_free: List[Bool]
    """Per lane: its threads never attach to the interpreter -- a Mojo or
    hold mount's `MojoPool` (`set_lane_gil_free`). The GIL argument behind
    the progress rule does not hold there, so `wake_aged` counts such a
    lane's head from its PUSH, the free-threaded rule, against
    `POOL_FREE_WAKE_AGE_NS` rather than the GIL threshold; `submit` keeps
    the elastic rule. `M0_POOL_PARALLEL`, when set, overrides this as it
    overrides `parallel`, so `=0` is the arm with the GIL rule on every
    lane."""

    var wake_age: Int
    """The age threshold the loop's check uses: `POOL_WAKE_AGE_NS`, or
    `M0_POOL_WAKE_AGE_US` in microseconds when set — the measurement
    knob the threshold was chosen with (docs/notes/elastic-pool.md)."""

    var spin: Int
    """How long a pool thread whose ring is empty spins before it parks:
    `POOL_SPIN_NS`, or `M0_POOL_SPIN_US` in microseconds when set.

    A measurement knob, the twin of `wake_age`. It was documented from
    2026-09-07 (the pool-tail investigation measured the spin at 0, 1 and
    10 µs with it, docs/notes/pool-tail.md) and read by nothing until
    2026-09-14: the patch that read it was never committed, so every
    record of the variable described a knob that did nothing."""

    var thread_base: Int
    """The block of `_THREAD_STRIDE` records `reserve_threads` made, or 0:
    then every pool thread parks on the lane socket, the shape before
    per-thread channels (and the shape under `M0_POOL_ELASTIC=0`)."""

    var thread_cap: Int
    """Records in `thread_base`; `register_thread` hands them out."""

    def __init__(
        out self, capacity: Int, max_inflight: Int = OFFLOAD_MAX_INFLIGHT,
    ) raises:
        """`capacity == 0` builds a disabled pool: no descriptors, no storage.

        The threaded mode's loop and the Mojo host's worker build one where
        they run no pool, so the pool is a local that always exists: the
        threaded mode reads its channels afterwards without a branch
        (`chunk_active()` is false on it). A disabled pool costs a struct
        rather than four descriptors per loop; nothing else consults it,
        since the loop is handed `offload_addr = 0`.
        """
        # One slot minimum, even for a disabled pool, so every per-slot
        # table has an entry to index; `self.capacity` (set below, 0 for a
        # disabled pool) is what says whether this pool is real.
        self.lane_prefixes = List[String]()
        self.lane_submit_read = List[Int]()
        self.lane_submit_write = List[Int]()
        self.lane_ack_read = List[Int]()
        self.lane_ack_write = List[Int]()
        var slots = capacity if capacity > 0 else 1
        self.slot_lane = List[Int](capacity=slots)
        self.slot_ack_fd = List[Int](capacity=slots)
        self.submit_ns = List[Int](capacity=slots)
        for _ in range(slots):
            self.slot_lane.append(0)
            self.slot_ack_fd.append(-1)
            self.submit_ns.append(0)
        self.aborts = List[Int]()
        self._drain_buf = List[UInt8](capacity=OFFLOAD_MAX_INFLIGHT * _JOB_BYTES)
        self._drain_buf.resize(OFFLOAD_MAX_INFLIGHT * _JOB_BYTES, 0)
        # The job tables hold what can be in flight, not what can connect:
        # one entry per job, at most `OFFLOAD_MAX_INFLIGHT` (`requests`).
        self.max_inflight = max_inflight if max_inflight >= 1 else OFFLOAD_MAX_INFLIGHT
        var entries = min(slots, self.max_inflight)
        self.requests = List[Optional[HTTPRequest]](capacity=entries)
        self.responses = List[Optional[HTTPResponse]](capacity=entries)
        self.free_entries = List[Int](capacity=entries)
        for e in range(entries):
            self.requests.append(None)
            self.responses.append(None)
            # Popped from the end, so entry 0 is taken first.
            self.free_entries.append(entries - 1 - e)
        self.slot_entry = List[Int32](length=slots, fill=NO_ENTRY)
        self.errored = List[Bool](length=slots, fill=False)
        self.capacity = capacity if capacity > 0 else 0

        self.stream_chunk_read = -1
        self.stream_chunk_write = -1
        self.chunk_queued = 0
        self.stream_ack_read = -1
        self.stream_ack_write = -1
        self.hold_notify_fd = -1
        self.sweep_every_pass = False
        self.ring_enabled = capacity > 0 and pool_rings_enabled()
        self.elastic = self.ring_enabled and getenv("M0_POOL_ELASTIC", "") != "0"
        self.debug = getenv("M0_POOL_DEBUG", "") != ""
        self.thread_base = 0
        self.thread_cap = 0
        self.lane_pops = List[Int]()
        self.lane_progress = List[Int]()
        self.lane_pops.append(0)
        self.lane_progress.append(0)
        self.lane_watch = List[LaneWatch]()
        self.lane_watch.append(LaneWatch())
        self.job_number = List[Int](length=entries, fill=-1)
        self.gil_waiters_addr = 0
        self.lane_shed = List[LaneShed]()
        self.lane_shed.append(LaneShed())
        self.last_look = 0
        self.lane_gil_free = List[Bool]()
        self.lane_gil_free.append(False)
        self.app_line = 0
        self.parallel = False
        self._parallel_forced = -1
        var par = getenv("M0_POOL_PARALLEL", "")
        if par == "1" or par == "0":
            self._parallel_forced = 1 if par == "1" else 0
            self.parallel = par == "1"
        self.wake_age = POOL_WAKE_AGE_NS
        var age_us = getenv("M0_POOL_WAKE_AGE_US", "")
        if age_us != "":
            try:
                self.wake_age = Int(age_us) * 1000
            except:
                pass
        self.spin = POOL_SPIN_NS
        var spin_us = getenv("M0_POOL_SPIN_US", "")
        if spin_us != "":
            try:
                var us = Int(spin_us)
                if us >= 0:
                    self.spin = us * 1000
            except:
                pass
        # Lane 0's ring, a disabled one without rings, so that
        # `job_rings[i]` is lane i's either way: `add_lane` appends from
        # lane 1 on whatever the knob says.
        self.job_rings = List[Ring]()
        self.job_rings.append(
            Ring(self.max_inflight) if self.ring_enabled else Ring()
        )
        self.done_ring = Ring()
        self.wake_base = 0
        if self.ring_enabled:
            self.done_ring = Ring(self.max_inflight * 2)
            self.wake_base = external_call["malloc", Int, Int](_WAKE_BYTES)
            for w in range(_WAKE_BYTES // 8):
                atomic_at(self.wake_base + w * 8)[] = Atomic[Int64](0)
            # The loop's flag starts SET: a loop that never announces its
            # parks (the inversion's driver waits inside asyncio) is poked on
            # every completion, the datagram shape it always had.
            atomic_at(self.wake_base)[].store(1)

        if capacity <= 0:
            self.submit_read = -1
            self.submit_write = -1
            self.complete_read = -1
            self.complete_write = -1
            return
        var submit = socketpair_dgram()
        var completion = socketpair_dgram()
        self.submit_read = submit[0]
        self.submit_write = submit[1]
        self.complete_read = completion[0]
        self.complete_write = completion[1]
        _size_socket(self.submit_read)
        _size_socket(self.submit_write)
        _size_socket(self.complete_read)
        _size_socket(self.complete_write)
        # Only the two ends the LOOP touches are made non-blocking: it must
        # never park in a syscall. `submit_read` stays blocking so a pool
        # thread with nothing to do sleeps instead of spinning, and
        # `complete_write` stays blocking as the backstop described in
        # `complete`.
        _set_nonblocking_fd(self.submit_write)
        _set_nonblocking_fd(self.complete_read)

    def set_hold_notify(mut self, fd: Int):
        """Wiring under `--realtime --blocking-threads`: see `hold_notify_fd`."""
        self.hold_notify_fd = fd

    def set_sweep_every_pass(mut self):
        """Pump wiring only: see `sweep_every_pass`."""
        self.sweep_every_pass = True

    def sweeps_every_pass(self) -> Bool:
        return self.sweep_every_pass

    def enable_stream_channel(mut self) raises:
        """Create the chunk channel: once, by the wiring, before any producer
        thread spawns — an executor, or a `--blocking-threads` pool whose
        threads stream WSGI iterables through the same pair.

        Both ends are non-blocking: the loop must never park in a send,
        and the executor's asyncio loop watches its end with `add_reader`.
        The writers therefore need the retry-with-yield policy
        (`send_stream_chunk`) rather than blocking — a dropped chunk is a
        corrupt body, so it may not use the bus's drop-on-EAGAIN policy.

        The executor's base drain-ack pair is `enable_base_stream_ack`,
        deliberately separate: `executor_active()` means "an executor
        exists", and a pool server that streams must not look like one —
        `slot_is_executor`'s unmounted shortcut would otherwise turn every
        `M0-Hold` on the default topology into a chunk-framed stream.
        """
        var chunks = socketpair_dgram()
        self.stream_chunk_read = chunks[0]
        self.stream_chunk_write = chunks[1]
        for fd in [self.stream_chunk_read, self.stream_chunk_write]:
            _size_socket(fd)
            _set_nonblocking_fd(fd)
        self.chunk_queued = external_call["malloc", Int, Int](128)
        atomic_at(self.chunk_queued)[] = Atomic[Int64](0)

    def enable_base_stream_ack(mut self) raises:
        """The unmounted executor's drain-ack pair. Executor wiring only,
        after `enable_stream_channel`; this is what flips `executor_active`."""
        var acks = socketpair_dgram()
        self.stream_ack_read = acks[0]
        self.stream_ack_write = acks[1]
        for fd in [self.stream_ack_read, self.stream_ack_write]:
            _size_socket(fd)
            _set_nonblocking_fd(fd)

    def executor_active(self) -> Bool:
        """Whether an asyncio executor serves this loop (its base ack pair
        exists). NOT whether the chunk channel does — see `chunk_active`."""
        return self.stream_ack_write >= 0

    def chunk_active(self) -> Bool:
        """Whether the chunk channel exists: an executor or a streaming pool
        may be producing on it. What gates the loop's drain acks."""
        return self.stream_chunk_write >= 0

    def send_stream_chunk(self, frame: Span[Byte, _]) -> Bool:
        """One bus-shaped chunk datagram, whichever producer's. Returns
        whether it went.

        Bounded retry, never a wait: the caller is ATTACHED to the
        interpreter here, so blocking would hold the GIL against the very
        loop thread that has to drain this channel — the deadlock is worse
        than the drop, measured. A caller told False waits detached and
        tries again (`_send_chunk_frame`, `_place_stream_frame`): a frame
        dropped is a short body under a clean terminator.

        Counted before it is sent, so the loop cannot take off a frame not
        yet added. The count is what an asyncio executor's streams wait on
        (`_ASGI_CHANNEL_WINDOW` in the shim), which keeps a full channel
        rare: twelve WhiteNoise static files at once under Django filled it
        when each stream had only its own window
        (docs/notes/the-soak-record.md, 2026-08-26).
        """
        _ = atomic_at(self.chunk_queued)[].fetch_add(Int64(len(frame)))
        if send_bounded(self.stream_chunk_write, frame):
            return True
        _ = atomic_at(self.chunk_queued)[].fetch_sub(Int64(len(frame)))
        return False

    def chunk_bytes_queued(self) -> Int:
        """What `chunk_queued` holds, 0 without a chunk channel."""
        if self.chunk_queued == 0:
            return 0
        return Int(atomic_at(self.chunk_queued)[].load())

    def chunk_bytes_read(self, n: Int):
        """The loop's half: it has read `n` bytes of frames."""
        _ = atomic_at(self.chunk_queued)[].fetch_sub(Int64(n))

    def enable_stream_ack(mut self, lane: Int) raises:
        """A private drain-ack pair for `lane`'s executor.

        Called once per ASGI lane by the wiring, after `add_lane` and
        before that lane's executor thread spawns. Both ends non-blocking,
        exactly as `enable_stream_channel` sets up the base pair — the
        loop must never park in a send, and the executor's asyncio loop
        watches the read end with `add_reader`."""
        var pair = socketpair_dgram()
        _size_socket(pair[0])
        _size_socket(pair[1])
        _set_nonblocking_fd(pair[0])
        _set_nonblocking_fd(pair[1])
        self.lane_ack_read[lane] = pair[0]
        self.lane_ack_write[lane] = pair[1]

    def ack_read_fd(self, lane: Int) -> Int:
        """The ack read end `lane`'s executor watches; the base pair when
        the lane never got its own (the unmounted executor)."""
        if (
            lane >= 0
            and lane < len(self.lane_ack_read)
            and self.lane_ack_read[lane] >= 0
        ):
            return self.lane_ack_read[lane]
        return self.stream_ack_read

    def send_ws_message(
        self, lane: Int, slot: Int, opcode: Int, channel: String,
        payload: Span[Byte, _],
    ) -> Bool:
        """Hand one inbound WebSocket message to `lane`'s pool threads: how
        the loop handler delivers a message on a socket a pool thread's view
        held. False when it did not go, and the caller keeps it.

        The loop's side of `TAG_WS_MESSAGE`. Bounded retry and never a park:
        this runs on the event loop, and a lost message is an application-
        visible gap rather than a corrupt one — the caller says so.

        Refuses a message over `ws_message_room(channel)`: past
        `WS_DATAGRAM_MAX` the reader, whose `recv` passes no `MSG_TRUNC`,
        would take it truncated and could not tell."""
        if len(payload) > ws_message_room(channel):
            return False
        var chan = channel.as_bytes()
        var msg = List[UInt8](capacity=_WS_HEADER + len(chan) + len(payload))
        msg.append(TAG_WS_MESSAGE)
        append_i64_le(msg, slot)
        msg.append(UInt8(opcode))
        msg.append(UInt8(len(chan) & 0xFF))
        msg.append(UInt8((len(chan) >> 8) & 0xFF))
        for b in chan:
            msg.append(b)
        for b in payload:
            msg.append(b)
        if not send_bounded(self.submit_write_fd(lane), Span(msg)):
            return False
        # A thread parked on its own channel is not watching the lane
        # socket; wake the most recently parked one, which polls the socket
        # first thing. No parked thread means every thread of the lane is
        # busy, spinning or on its way to park: one that keeps working
        # polls the socket once per `POOL_DGRAM_POLL_NS`, and one that
        # parks looks at it after announcing the park (`_park_on_own`).
        # Without the wake the message sat until a thread happened to
        # spin: CI's WebSocket smoke saw "only pings arriving".
        _ = self._wake_registered(lane)
        return True

    def slot_is_executor(self, slot: Int) -> Bool:
        """Whether an asyncio executor produced this slot's response.

        The loop treats an executor's stream differently from a held one —
        chunk framing, drain acks, and the suppressed comment heartbeat all
        belong to the executor and none of them to an `M0-Hold`. Asking
        globally (`executor_active()`) was the same question only while the
        two could not share a process; under `--realtime --mount` they do,
        and a held stream that got chunk-framed, acked to an executor that
        never issued the credit, and denied its heartbeat would be three
        wrong answers at once.

        The lane is the answer and it is already recorded: `submit` stamps
        `slot_lane[slot]`, and a lane has a drain-ack pair exactly when an
        executor serves it. Unmounted, the executor is the only producer
        there is."""
        var lane = (
            self.slot_lane[slot]
            if slot >= 0 and slot < len(self.slot_lane) else 0
        )
        return self.lane_is_executor(lane)

    def lane_of(self, slot: Int) -> Int:
        """The lane `slot`'s job was stamped for (`stamp_lane`), 0 for none."""
        return self.slot_lane[slot] if slot >= 0 and slot < len(self.slot_lane) else 0

    def has_job(self, slot: Int) -> Bool:
        """Whether `slot` has a job parked in the pool: False for a slot
        whose request is still waiting for room (`waiting_slots`)."""
        return slot >= 0 and slot < len(self.slot_entry) and self.slot_entry[slot] != NO_ENTRY

    def lane_is_executor(self, lane: Int) -> Bool:
        """Whether an asyncio executor is what reads `lane`'s submit channel
        — the lane-only body of `slot_is_executor`, for a caller that has
        the lane and not yet a slot (the loop, deciding whether to batch a
        submit). Unmounted, the executor is the only producer there is."""
        if not self.executor_active():
            return False
        if len(self.lane_prefixes) == 0:
            return True
        return lane < len(self.lane_ack_write) and self.lane_ack_write[lane] >= 0

    def slot_channel_stream(self, slot: Int) -> Bool:
        """Whether this slot's stream rides the chunk channel — from an
        executor OR from a pool thread streaming a WSGI iterable.

        The loop's four stream decisions (chunk framing, drain acks, the
        suppressed comment heartbeat, end-of-stream) belong to a channel
        stream and none of them to an `M0-Hold`. The pool thread's mark is
        per SLOT (`slot_ack_fd`, set by the thread before its begin frame
        and cleared by the loop when the stream ends); the executor's is
        per lane, as before."""
        if not self.chunk_active():
            return False
        if slot >= 0 and slot < len(self.slot_ack_fd) and self.slot_ack_fd[slot] >= 0:
            return True
        return self.slot_is_executor(slot)

    def set_slot_ack_fd(mut self, slot: Int, fd: Int):
        """A pool thread's registration, made BEFORE its begin frame goes out
        so the frame's send publishes it. See `slot_ack_fd`."""
        if slot >= 0 and slot < len(self.slot_ack_fd):
            self.slot_ack_fd[slot] = fd

    def clear_slot_ack_fd(mut self, slot: Int):
        """The loop's half: at accept and wherever a stream ends."""
        if slot >= 0 and slot < len(self.slot_ack_fd):
            self.slot_ack_fd[slot] = -1

    def abort_stream(self, slot: Int, gen: Int) -> Bool:
        """Tell the loop that generation `gen` of `slot`'s stream died after
        its head: close without a terminator. Producer side, either kind.

        Retried like `complete`, and for the same reason: an abort that is
        lost is a connection the loop keeps waiting on for an end frame
        that will never come. Returns whether it went."""
        var msg = List[UInt8](capacity=_ABORT_BYTES)
        msg.append(TAG_STREAM_ABORT)
        append_i64_le(msg, slot)
        append_i64_le(msg, gen)
        return send_bounded(self.complete_write, Span(msg))

    def take_aborts(mut self) -> List[Int]:
        """The `(slot, gen)` pairs the last `drain_completions` found,
        flattened `[slot, gen, slot, gen, ...]`; empties the list."""
        var out = self.aborts^
        self.aborts = List[Int]()
        return out^

    def ack_stream(self, slot: Int, bytes_flushed: Int) -> Bool:
        """One drain-ack datagram, loop side: `(slot: i32, bytes: i32)` LE.

        Called after a streaming slot's buffer fully lands in the kernel;
        the executor replenishes that slot's credit by `bytes_flushed`.
        Retried like `complete` — bounded, because the LOOP must never park
        in a send: the executor reads acks on its asyncio loop, and it may be
        blocked at that moment in `send_stream_chunk` waiting for this loop
        to drain — a loop that waited on it here would be a deadlock. So
        this returns False when the channel would not take the ack, and the
        loop keeps the credit owed (`OffloadLoopState.ack_owed`) and retries
        it on later passes. A lost ack is a window that never refills and a
        `send()` that awaits forever, which is why it is never dropped.

        Routed by `slot_lane`: with several executors the ack must reach
        the one that owns the slot, because credit sent anywhere else
        stalls the stream forever — the owner's window never refills, and
        the shim's `send()` awaits it with no timeout."""
        var lane = (
            self.slot_lane[slot]
            if slot >= 0 and slot < len(self.slot_lane) else 0
        )
        var ack_fd = self.stream_ack_write
        if slot >= 0 and slot < len(self.slot_ack_fd) and self.slot_ack_fd[slot] >= 0:
            # A pool thread's stream: credit goes to THAT thread's pair,
            # never to a lane, since N threads share one.
            ack_fd = self.slot_ack_fd[slot]
        elif lane < len(self.lane_ack_write) and self.lane_ack_write[lane] >= 0:
            ack_fd = self.lane_ack_write[lane]
        var msg = encode_ack(slot, bytes_flushed)
        return send_bounded(ack_fd, Span(msg))

    def addr(mut self) -> Int:
        """This pool's address, for `run_event_loop` and the thread blocks."""
        var p = Pointer(to=self)
        return Pointer(to=p).unsafe_bitcast[Int]()[]

    # --- the ring handoff ---------------------------------------------------

    def _new_lane_ring(self) -> Ring:
        """A ring for the lane about to be appended, or a disabled one when
        rings are off. A lane past the wake block's last line never gets
        here: `add_lane` refuses it first."""
        if self.ring_enabled:
            return Ring(self.max_inflight)
        return Ring()

    def _ring_for(self, lane: Int) -> Ring:
        """`lane`'s job ring; disabled when the lane has none."""
        var at = lane if lane > 0 else 0
        if at < len(self.job_rings):
            return self.job_rings[at].copy()
        return Ring()

    def _parked_addr(self, lane: Int) -> Int:
        var at = lane if lane > 0 else 0
        return self.wake_base + _WAKE_LANE_BASE + at * _WAKE_LANE_STRIDE

    def _poll_addr(self, lane: Int) -> Int:
        return self._parked_addr(lane) + 8

    def _wakes_addr(self, lane: Int) -> Int:
        return self._parked_addr(lane) + 16

    def _spinners_addr(self, lane: Int) -> Int:
        return self._parked_addr(lane) + 24

    def _threads_addr(self, lane: Int) -> Int:
        return self._parked_addr(lane) + 32

    def _aged_wakes_addr(self, lane: Int) -> Int:
        return self._parked_addr(lane) + 40

    def _idle_wakes_addr(self, lane: Int) -> Int:
        return self._parked_addr(lane) + 48

    def _parked_reg_addr(self, lane: Int) -> Int:
        return self._parked_addr(lane) + 56

    def _rec(self, thread: Int) -> Int:
        """Registered thread `thread`'s record (see `_THREAD_STRIDE`)."""
        return self.thread_base + thread * _THREAD_STRIDE

    def reserve_threads(mut self, n: Int):
        """Room for `n` pool threads to register a wake channel each.

        Called ONCE by whoever spawns the threads (`BlockingPool.start`),
        before any of them starts: the records are handed out by an
        atomic counter, but the block itself is allocated here, on the
        spawning thread. Inert without the elastic rules — there the
        threads park on the lane socket, as they always did."""
        if not self.elastic or n <= 0 or self.thread_base != 0:
            return
        var bytes = _THREAD_STRIDE * n
        self.thread_base = external_call["malloc", Int, Int](bytes)
        for w in range(bytes // 8):
            atomic_at(self.thread_base + w * 8)[] = Atomic[Int64](0)
        for t in range(n):
            atomic_at(self._rec(t) + _TR_LANE)[].store(-1)
            atomic_at(self._rec(t) + _TR_READ)[].store(-1)
            atomic_at(self._rec(t) + _TR_WRITE)[].store(-1)
        self.thread_cap = n

    def register_thread(mut self, lane: Int) -> Int:
        """A pool thread announcing itself on `lane`: counts it
        (`note_thread`) and, when a record was reserved, gives it a wake
        channel of its own — returns the thread id to pass to `next_job`,
        or -1 when it must park on the lane socket instead (no reservation,
        the reservation exhausted, the pair refused, or the rules off).

        The read end stays blocking (the thread parks in it, detached);
        the write end is non-blocking, because the loop pokes it and must
        never park. Two datagrams at most ever sit in it — one wake, one
        pill — so the default buffer is plenty. The lane word is stored
        LAST: it is what `_wake_registered` and `stop` test, so the record
        is published whole."""
        var at = lane if lane > 0 else 0
        self.note_thread(at, 1)
        if self.thread_cap == 0:
            return -1
        var t = Int(atomic_at(self.wake_base + _WAKE_THREADS)[].fetch_add(1))
        if t >= self.thread_cap:
            return -1
        var pair: Tuple[Int, Int]
        try:
            pair = socketpair_dgram()
        except:
            return -1
        _set_nonblocking_fd(pair[1])
        var rec = self._rec(t)
        atomic_at(rec + _TR_READ)[].store(Int64(pair[0]))
        atomic_at(rec + _TR_WRITE)[].store(Int64(pair[1]))
        atomic_at(rec + _TR_STATE)[].store(Int64(_TS_RUNNING))
        atomic_at(rec + _TR_SEQ)[].store(0)
        atomic_at(rec + _TR_PILL)[].store(0)
        atomic_at(rec + _TR_LANE)[].store(Int64(at))
        return t

    def unregister_thread(self, thread: Int, lane: Int):
        """The thread is leaving: uncount it, and retire its record so
        `stop` and the wake scan skip it. Its channel stays open for the
        process's life, like every other descriptor here."""
        var at = lane if lane > 0 else 0
        self.note_thread(at, -1)
        if thread >= 0 and thread < self.thread_cap:
            atomic_at(self._rec(thread) + _TR_LANE)[].store(-2)

    def registered_threads(self) -> Int:
        """Records handed out so far (never more than reserved). Test
        surface."""
        if self.thread_cap == 0:
            return 0
        var n = Int(atomic_at(self.wake_base + _WAKE_THREADS)[].load())
        return n if n < self.thread_cap else self.thread_cap

    def _wake_registered(self, lane: Int) -> Bool:
        """Wake the thread of `lane` that parked most recently, on its own
        channel: PARKED to WOKEN by compare-exchange, so a thread that took
        a job for itself in the same instant is not poked twice and no
        other thread is poked for it. Retires the thread's parked count
        here, on the waker's side, so a burst into a lane where one thread
        has just been woken is NOT all idle (`_all_idle`) and wakes nobody
        else: that thread takes the burst, which is the one-thread shape.
        False when no registered thread of the lane is parked."""
        if self.thread_cap == 0:
            return False
        var n = self.registered_threads()
        var best = -1
        var best_seq = Int64(-1)
        for t in range(n):
            var rec = self._rec(t)
            if atomic_at(rec + _TR_LANE)[].load() != Int64(lane):
                continue
            if atomic_at(rec + _TR_STATE)[].load() != Int64(_TS_PARKED):
                continue
            var seq = atomic_at(rec + _TR_SEQ)[].load()
            if seq > best_seq:
                best = t
                best_seq = seq
        if best < 0:
            return False
        var rec = self._rec(best)
        var expected = Int64(_TS_PARKED)
        if not atomic_at(rec + _TR_STATE)[].compare_exchange(
            expected, Int64(_TS_WOKEN)
        ):
            return False
        _ = atomic_at(self._parked_reg_addr(lane))[].fetch_add(-1)
        self._poke(Int(atomic_at(rec + _TR_WRITE)[].load()))
        return True

    def _recv_own(self, thread: Int, mut buf: List[UInt8], flags: c_int) -> Int:
        """One datagram off `thread`'s own channel: `_OWN_POKE`,
        `_OWN_PILL`, `_OWN_NONE` (nothing, non-blocking) or `_OWN_DEAD`."""
        var fd = Fd(c_int(Int(atomic_at(self._rec(thread) + _TR_READ)[].load())))
        while True:
            var n: UInt
            try:
                n = recv(fd, Span(buf)[:_JOB_BYTES], flags)
            except recv_err:
                if recv_err.interrupted():
                    if flags != 0:
                        return _OWN_NONE
                    continue
                if recv_err.would_block():
                    return _OWN_NONE
                return _OWN_DEAD
            if n != UInt(_JOB_BYTES):
                return _OWN_DEAD
            return _OWN_PILL if _decode_job(Span(buf)) == _POISON else _OWN_POKE

    def _park_on_own(
        self, lane: Int, thread: Int, ring: Ring, mut buf: List[UInt8],
        look: Bool = True,
    ) -> PoolJob:
        """Park `thread` on its own channel until woken. The job it finds
        on the announce-then-re-check, the pill (`JOB_STOP`), or
        `JOB_NONE` for a wake — the caller then looks at the lane socket
        and the ring again.

        Announce (sequence, state, count), re-check the ring AND the lane
        socket, block. The lane socket is where `send_ws_message` puts an
        inbound WebSocket message, and the wake that follows it finds only
        a thread already PARKED: a message that lands while every thread
        of the lane is between its last poll of the socket and this
        announcement wakes nobody. A thread that then blocked here without
        looking left the message on the socket until a later job woke the
        lane, which on a quiet lane is never (review LF22: 24 messages of
        24 sent with a sleep holding that window open). One non-blocking
        `recv` after the announcement closes it, in the order the ring's
        re-check keeps: the loop sends, then reads the state; this side
        stores the state, then reads the socket. Whatever either re-check
        finds leaves the park through `_leave_park`.

        `look` False parks without the ring's re-check: `stand_down`'s."""
        var rec = self._rec(thread)
        var state = atomic_at(rec + _TR_STATE)
        var parked_reg = atomic_at(self._parked_reg_addr(lane))
        var seq = atomic_at(self.wake_base + _WAKE_SEQ)[].fetch_add(1) + 1
        atomic_at(rec + _TR_SEQ)[].store(seq)
        state[].store(Int64(_TS_PARKED))
        _ = parked_reg[].fetch_add(1)
        var slot = 0
        if look and ring.pop(slot):
            self._leave_park(lane, thread)
            return PoolJob(JOB_REQUEST, slot, 0, 0, 0, 0, 0)
        var polled = self._recv_datagram(
            lane, Fd(c_int(self.submit_read_fd(lane))), len(buf), buf,
            MSG_DONTWAIT,
        )
        if polled.kind != JOB_NONE:
            self._leave_park(lane, thread)
            return polled^
        var got = self._recv_own(thread, buf, 0)
        var expected = Int64(_TS_PARKED)
        if state[].compare_exchange(expected, Int64(_TS_RUNNING)):
            # A pill found us parked (or the channel died): nobody
            # retired the count, so this thread does.
            _ = parked_reg[].fetch_add(-1)
        else:
            state[].store(Int64(_TS_RUNNING))
        if got == _OWN_PILL or got == _OWN_DEAD:
            return PoolJob(JOB_STOP, _POISON, 0, 0, 0, 0, 0)
        return _none_job()

    def _leave_park(self, lane: Int, thread: Int):
        """Take `thread` off PARKED for what its re-check found, racing the
        loop's `_wake_registered`; the state word settles it. Whoever moves
        it off PARKED first owns the transition and retires the parked
        count. If the loop won, its poke is in flight for THIS thread and
        is consumed here, so the channel holds nothing stale at the next
        park; a pill read in that position is remembered (`_TR_PILL`) and
        answered at the next call, after the job in hand. The poke is read
        into a buffer of its own: the caller's may hold the payload of the
        job found."""
        var rec = self._rec(thread)
        var state = atomic_at(rec + _TR_STATE)
        var expected = Int64(_TS_PARKED)
        if state[].compare_exchange(expected, Int64(_TS_RUNNING)):
            _ = atomic_at(self._parked_reg_addr(lane))[].fetch_add(-1)
            return
        var own_buf = List[UInt8](length=_JOB_BYTES, fill=0)
        if self._recv_own(thread, own_buf, 0) == _OWN_PILL:
            atomic_at(rec + _TR_PILL)[].store(1)
        state[].store(Int64(_TS_RUNNING))

    def wake_age_ns(self) -> Int:
        """See `wake_age`."""
        return self.wake_age

    def spin_ns(self) -> Int:
        """See `spin`."""
        return self.spin

    def set_parallel(mut self, flag: Bool):
        """The wiring's answer to "is this interpreter free-threaded?"
        (`probe_free_threading`; the threaded mode is by construction).
        See `parallel`. The knob, when set, wins."""
        if self._parallel_forced < 0:
            self.parallel = flag

    def is_parallel(self) -> Bool:
        """See `parallel`."""
        return self.parallel

    def set_lane_gil_free(mut self, lane: Int):
        """The wiring's answer to "do this lane's threads ever attach?" --
        no, for a lane a `MojoPool` serves. Call after `add_lane` has
        declared it. See `lane_gil_free`."""
        var at = lane if lane > 0 else 0
        if at < len(self.lane_gil_free):
            self.lane_gil_free[at] = True

    def is_lane_gil_free(self, lane: Int) -> Bool:
        """Whether `lane` takes the GIL-free stall rule: marked, and the
        knob unset. Test surface, and what `M0_POOL_DEBUG` prints."""
        if self._parallel_forced >= 0:
            return False
        var at = lane if lane > 0 else 0
        return at < len(self.lane_gil_free) and self.lane_gil_free[at]

    def wake_counts(self, lane: Int) -> Tuple[Int, Int]:
        """`(aged, idle)`: wakes `wake_aged` sent, and wakes `submit` sent
        into an all-parked lane, since the pool was built. A measurement
        surface (the note's rotation-versus-cascade question), not a
        protocol word."""
        if not self.ring_enabled:
            return (0, 0)
        return (
            Int(atomic_at(self._aged_wakes_addr(lane))[].load()),
            Int(atomic_at(self._idle_wakes_addr(lane))[].load()),
        )

    def elastic_active(self) -> Bool:
        """Whether the elastic wake rules are in force (see `elastic`)."""
        return self.elastic

    def debug_active(self) -> Bool:
        """Whether `M0_POOL_DEBUG` instruments are on (see `debug`)."""
        return self.debug

    def submitted_ns(self, slot: Int) -> Int:
        """When the loop parked `slot`'s request (`park_request`); 0 before
        its first."""
        if slot < 0 or slot >= len(self.submit_ns):
            return 0
        return self.submit_ns[slot]

    def spinner_count(self, lane: Int) -> Int:
        """Threads of `lane` spinning idle on an empty ring. Test surface;
        at most one under the elastic rules."""
        if not self.ring_enabled:
            return 0
        return Int(atomic_at(self._spinners_addr(lane))[].load())

    def note_spinning(self, lane: Int, delta: Int):
        """Adjust `lane`'s idle-spinner count. `next_job` does this itself;
        a test does it to stand in for a spinning sibling."""
        if self.ring_enabled:
            _ = atomic_at(self._spinners_addr(lane))[].fetch_add(Int64(delta))

    def thread_count(self, lane: Int) -> Int:
        """Threads serving `lane`, as they announced themselves."""
        if not self.ring_enabled:
            return 0
        return Int(atomic_at(self._threads_addr(lane))[].load())

    def note_thread(self, lane: Int, delta: Int):
        """A pool thread announcing itself on `lane` (+1 at start, -1 when
        it leaves). What lets `submit` tell "every thread is parked" from
        "a thread is busy in a view": busy is `threads - parked -
        spinners`. A lane nobody announced on (a test driving `next_job`
        by hand) reads as all idle, which is the eager rule."""
        if self.ring_enabled:
            _ = atomic_at(self._threads_addr(lane))[].fetch_add(Int64(delta))

    def _all_idle(self, lane: Int) -> Bool:
        """Whether no thread of `lane` is busy or spinning: nobody will
        take a pushed job unless woken. Three words read one after
        another, and the snapshot may straddle a thread's own transition —
        which is safe, because every transition into spinning or parking
        re-checks the ring AFTER announcing itself (`next_job`), and a
        push precedes the loop's reads here."""
        if atomic_at(self._spinners_addr(lane))[].load() > 0:
            return False
        var parked = (
            atomic_at(self._parked_addr(lane))[].load()
            + atomic_at(self._parked_reg_addr(lane))[].load()
        )
        return atomic_at(self._threads_addr(lane))[].load() <= parked

    def _all_stuck(self, lane: Int, now: Int, age_ns: Int) -> Bool:
        """Whether every busy thread of `lane` is inside a view it entered
        at least a threshold ago, with nobody spinning and nothing queued
        ahead of the job just pushed: no thread is coming back for it, so
        waiting for one is the whole threshold spent for nothing (SPEC E47).

        Asked at the push, before the watch counts the job. The watch
        answers from the loop's own memory and is asked first, because
        under load it says no: a thread draining the ring has a job out
        that it took microseconds ago, and a job queued ahead, which is
        being drained to or already has its wake, was not taken at all.
        Only behind it are the shared words read. A thread that is busy
        with no job out is between two of them and about to look at the
        ring (or producing a stream, or running a WebSocket message, which
        the age check still covers), so the counts must agree.

        Never on a GIL-free lane: `wake_aged` keeps no marks for one, whose
        age check is due 10 µs after the push (`POOL_FREE_WAKE_AGE_NS`)."""
        ref watch = self.lane_watch[lane]
        if not watch.stuck(now, age_ns):
            return False
        if atomic_at(self._spinners_addr(lane))[].load() > 0:
            return False
        var parked = (
            atomic_at(self._parked_addr(lane))[].load()
            + atomic_at(self._parked_reg_addr(lane))[].load()
        )
        var busy = atomic_at(self._threads_addr(lane))[].load() - parked
        return Int(busy) == watch.out

    def _gil_waited(self) -> Bool:
        """Whether a pool thread holds a job and is waiting for the
        interpreter lock, so its job is taken and not yet running.

        The loop marks no count while one is (`LaneWatch`). Without that,
        two threads trading slices at saturation never went back to one:
        the thread that found the ring empty parked, its sibling's job had
        waited a whole slice for the lock and looked stuck, and the next
        push woke the first again. Each thread trading is a millisecond on
        the p99, 0.45 ms against 1.36 with eight connections beside four
        slow views (docs/notes/elastic-pool.md)."""
        return self.gil_waiters_addr != 0 and (
            atomic_at(self.gil_waiters_addr)[].load() > 0
        )

    def _wake_one(self, lane: Int) -> Bool:
        """One wake to `lane`: the most recently parked registered thread
        on its own channel (`_wake_registered`), else — for threads parked
        on the lane socket — one poke there if a parked thread is not
        already owed one. The rule every poke site shares. Returns whether
        a wake was sent."""
        if self._wake_registered(lane):
            return True
        var wakes = atomic_at(self._wakes_addr(lane))
        if atomic_at(self._parked_addr(lane))[].load() > wakes[].load():
            _ = wakes[].fetch_add(1)
            self._poke(self.submit_write_fd(lane))
            return True
        return False

    def jobs_pending(self, timed: Bool = False) -> Bool:
        """Whether any lane's ring holds a job no thread has taken and the
        loop has a reason to look at. What bounds the loop's wait
        (`POOL_WAKE_WAIT_MS`). Under the eager rules a pending job already
        has its wake, so only a queue timeout (`timed`) is such a reason."""
        if not self.elastic and not timed:
            return False
        for lane in range(len(self.job_rings)):
            if not self.job_rings[lane].is_empty():
                return True
        return False

    def wake_aged(mut self, now: Int, age_ns: Int) -> Int:
        """The loop's half of the elastic pool, once per pass: for every
        lane whose ring holds a job and has not been drained for longer
        than `age_ns`, wake one parked thread by `_wake_one`'s rule.
        Returns how many were woken.

        This is what replaced the chained wake. A ring nobody is taking
        from holds jobs behind a thread that is not coming back — a slow
        view — and the loop is the one party that sees every lane, every
        pass, and never blocks in a view. A ring whose pop count moved
        since the loop last looked is being drained, however deep, and a
        sibling would only share the GIL with the thread draining it.
        The wait is counted from the later of the head's push and the
        last look that saw the ring move or empty — so a job pushed just
        now into a stuck lane is not aged by the loop's absence, and one
        pushed long ago into a draining lane is not aged by its queue.
        Re-evaluated every pass while the ring stands, so a wake a busy
        thread's socket poll consumed is simply sent again next pass (the
        hole the chain used to fill); `_wake_one`'s cap keeps it to one
        wake per parked thread.

        On a free-threaded interpreter (`parallel`) progress is not the
        question: the head's wait counts from its push, and a ring that
        one thread is draining with a sibling parked beside it gets the
        sibling once the head has waited `age_ns` — two threads on two
        cores is twice the rate there, not twice the GIL waiters.

        A lane whose threads never attach (`lane_gil_free`: a Mojo or hold
        mount) takes the free-threaded count on any interpreter, against
        `POOL_FREE_WAKE_AGE_NS` when that is lower than `age_ns`. Under the
        progress rule a compute route of 40–100 µs a job was served by ONE
        of four threads, because the thread draining it moved the pop
        counter every job.

        WHEN it looks is `next_look`'s: the loop waits until the earliest
        head's deadline rather than for its next event, so a job behind a
        busy thread is judged when its threshold runs out."""
        if not self.elastic:
            return 0
        self.last_look = now
        var woken = 0
        for lane in range(len(self.job_rings)):
            ref ring = self.job_rings[lane]
            var pops = ring.pops()
            var from_push = self._counts_from_push(lane)
            if (
                not from_push
                and self.lane_watch[lane].due(now, age_ns)
                and not self._gil_waited()
            ):
                self.lane_watch[lane].look(pops, now)
            var slot = 0
            if not ring.peek(slot):
                self.lane_pops[lane] = pops
                self.lane_progress[lane] = now
                continue
            if pops != self.lane_pops[lane]:
                self.lane_pops[lane] = pops
                self.lane_progress[lane] = now
                if not from_push:
                    continue
            var since = self._waited_since(lane, slot, from_push)
            if now - since < self._stall_threshold(lane, age_ns):
                continue
            if self._wake_one(lane):
                _ = atomic_at(self._aged_wakes_addr(lane))[].fetch_add(1)
                woken += 1
        return woken

    def take_overdue(mut self, now: Int, timeout_ns: Int, mut slots: List[Int]):
        """Take off every lane's ring the jobs that have waited too long for
        a handler thread, oldest first, into `slots` (SPEC E49). Each is the
        loop's again: its request parked, no thread holding it, and an
        answer owed.

        Too long is `timeout_ns`, or a tenth of it while the lane's queue
        stands (`LaneShed`). A standing queue is never refused down past one
        job for each of the lane's threads, which those threads will take as
        they come back: behind views longer than the target every queued job
        is past it, and a thread that came back to an empty ring would wait
        for the next request to arrive.

        The loop asks, and not the thread that takes a job. It costs no
        turn at the interpreter lock, and it answers while every thread is
        inside a view, which is when a queue is longest."""
        for lane in range(len(self.job_rings)):
            ref ring = self.job_rings[lane]
            while True:
                var pos = ring.pops()
                var slot = 0
                if not ring.peek(slot):
                    self.lane_shed[lane].above_since = 0
                    break
                var waited = now - self.submit_ns[slot]
                var standing = self.lane_shed[lane].look(waited, now, timeout_ns)
                if waited < timeout_ns and not (
                    standing
                    and self.lane_watch[lane].pushed - pos > self.thread_count(lane)
                ):
                    break
                # The job that was judged or none: a thread may have taken
                # it since, and the one behind it has waited less.
                if ring.pop_at(pos, slot):
                    self.lane_shed[lane].last_shed = now
                    slots.append(slot)

    def next_look(self, now: Int, age_ns: Int) -> Int:
        """When the loop must next run `wake_aged` for a pending job to be
        judged on time: the earliest deadline -- a head's wait start, as
        `wake_aged` counts it, plus its lane's threshold -- that the last
        look has not already judged. 0 when there is none: the rings are
        empty, or every head's deadline was looked at already (a wake was
        sent, or nobody was parked to take one), and the loop keeps the
        `POOL_WAKE_WAIT_MS` cadence it had before. A deadline between the
        last look and `now` is returned as it is, due at once.

        This is the look's timing, not its rule. `submit` wakes nobody
        beside a busy thread, and `wake_aged` ran once per pass; an idle
        loop with a job pending passed once per `POOL_WAKE_WAIT_MS`, so a
        fast request arriving while one thread sat in a slow view waited
        for that pass, whatever its threshold -- 1.3 ms at the median on
        a GIL-free Mojo lane whose threshold is 10 µs, and on a WSGI lane
        whose threshold is 200 µs (measured 2026-09-30, Apple M4: the
        eager wakes answered in 0.07 and 0.12 ms). `_wait_for_events` now
        waits until this deadline instead (`wait_ns`), which makes the
        threshold the wait. It is a wait's timeout, not a registered
        timer: nothing is armed, so nothing is left armed, and a deadline
        is offered only while it is later than the last look -- one look
        per head, however many passes the head stands through. A ring a
        GIL lane is draining is offered one look a threshold from now,
        because the look will call its move progress; while it drains, its
        completions wake the loop sooner anyway.

        Why not wake at the push: that is the eager rule, which cost the
        trivial `/native/probe` a fifth of its rate (`POOL_FREE_WAKE_AGE_NS`),
        and on a GIL lane a sibling beside a busy thread queues for the
        GIL. Why not a timer registered at the push: a push is on every
        request's path and a registration is a syscall, where this costs
        nothing until the loop is about to wait with a job pending."""
        if not self.elastic:
            return 0
        var best = 0
        for lane in range(len(self.job_rings)):
            ref ring = self.job_rings[lane]
            var slot = 0
            if not ring.peek(slot):
                continue
            var from_push = self._counts_from_push(lane)
            var since: Int
            if not from_push and ring.pops() != self.lane_pops[lane]:
                # Moved since the last look, which will call that progress
                # and count the wait from itself: no earlier than now.
                since = now
            else:
                since = self._waited_since(lane, slot, from_push)
            var due = since + self._stall_threshold(lane, age_ns)
            if due <= self.last_look:
                continue
            if best == 0 or due < best:
                best = due
        return best

    def _counts_from_push(self, lane: Int) -> Bool:
        """Whether `lane`'s head waits from its push whatever the ring
        does: the free-threaded rule, and every GIL-free lane."""
        return self.parallel or self.is_lane_gil_free(lane)

    def _waited_since(self, lane: Int, slot: Int, from_push: Bool) -> Int:
        """When `lane`'s head `slot` began to wait: its push, or under the
        progress rule the later of its push and the lane's last progress."""
        var since = 0 if from_push else self.lane_progress[lane]
        if slot >= 0 and slot < len(self.submit_ns) and self.submit_ns[slot] > since:
            since = self.submit_ns[slot]
        return since

    def _stall_threshold(self, lane: Int, age_ns: Int) -> Int:
        """The wait past which `lane`'s head is stalled: `age_ns`, or
        `POOL_FREE_WAKE_AGE_NS` on a GIL-free lane when that is lower."""
        if self.is_lane_gil_free(lane) and POOL_FREE_WAKE_AGE_NS < age_ns:
            return POOL_FREE_WAKE_AGE_NS
        return age_ns

    def wakes_in_flight(self, lane: Int) -> Int:
        """Wake datagrams sent to `lane` and not yet read. Test surface."""
        if not self.ring_enabled:
            return 0
        return Int(atomic_at(self._wakes_addr(lane))[].load())

    def ring_active(self) -> Bool:
        """Whether jobs and completions ride the rings (else datagrams)."""
        return self.ring_enabled

    def parked_count(self, lane: Int) -> Int:
        """Threads of `lane` parked right now, on the lane socket or on
        their own channel. Test surface."""
        if not self.ring_enabled:
            return 0
        return Int(
            atomic_at(self._parked_addr(lane))[].load()
            + atomic_at(self._parked_reg_addr(lane))[].load()
        )

    def note_parked(self, lane: Int, delta: Int):
        """Adjust `lane`'s parked count. `next_job` does this itself; a test
        does it to stand in for a thread it did not spawn."""
        if self.ring_enabled:
            _ = atomic_at(self._parked_addr(lane))[].fetch_add(Int64(delta))

    def set_loop_parked(self, flag: Bool):
        """The loop's announcement: it is about to wait (True) or is back
        (False). Raise it BEFORE re-checking `done_pending`."""
        if self.ring_enabled:
            atomic_at(self.wake_base)[].store(Int64(1) if flag else Int64(0))

    def loop_parked(self) -> Bool:
        if not self.ring_enabled:
            return False
        return atomic_at(self.wake_base)[].load() != 0

    def done_pending(self) -> Bool:
        """Whether the completion ring holds something for the loop."""
        if not self.ring_enabled:
            return False
        return not self.done_ring.is_empty()

    def _poke(self, fd: Int):
        """One wake datagram on `fd`. Retried like `complete`: a wake that
        never lands is a parked thread that stays parked."""
        var msg = _encode_job(_POKE)
        _ = send_bounded(fd, Span(msg))

    def _chain_wake(self, lane: Int, ring: Ring):
        """A thread that just took a job wakes a parked sibling if work
        remains. A wake datagram is a credit for ONE thread, but a thread's
        socket poll can consume a sibling's credit — a thread woken for
        job 1 polls its socket on its way back to the ring and reads the
        wake sent for job 2 — and two jobs then had one thread while the
        other stayed parked, until a busy thread came back for the
        leftover. Measured on Linux as a hold on a pool thread registering
        1.5 s late, behind two slow views (smoke-django-realtime phase 5,
        2026-09-05). Same rule as `submit`'s: at most one wake per parked
        thread, and only while the ring holds something."""
        if ring.is_empty():
            return
        _ = self._wake_one(lane)

    def _recv_datagram(
        self, lane: Int, fd: Fd, cap: Int, mut buf: List[UInt8],
        flags: c_int,
    ) -> PoolJob:
        """One datagram off a submit lane, decoded.

        `JOB_NONE` when there was nothing to read (non-blocking), the
        datagram was a wake, or its shape is not served here. Blocking when
        `flags` is 0, and EINTR is retried inside — a signal the process
        handled elsewhere (the shutdown pipe) is not a reason to wake.
        """
        while True:
            var n: UInt
            try:
                n = recv(fd, Span(buf)[:cap], flags)
            except recv_err:
                if recv_err.interrupted():
                    if flags != 0:
                        return _none_job()
                    continue
                if recv_err.would_block():
                    return _none_job()
                # The channel is unusable, and a thread that cannot receive
                # has nothing left to do.
                return PoolJob(JOB_STOP, _POISON, 0, 0, 0, 0, 0)
            if n == UInt(_JOB_BYTES):
                var slot = _decode_job(Span(buf))
                if slot == _POISON:
                    return PoolJob(JOB_STOP, _POISON, 0, 0, 0, 0, 0)
                if slot == _POKE:
                    if self.ring_enabled:
                        _ = atomic_at(self._wakes_addr(lane))[].fetch_add(-1)
                    return _none_job()
                return PoolJob(JOB_REQUEST, slot, 0, 0, 0, 0, 0)
            if n >= UInt(_WS_HEADER) and buf[0] == TAG_WS_MESSAGE:
                var ws_slot = read_i64_le(Span(buf), 1)
                var chan_len = Int(buf[10]) | (Int(buf[11]) << 8)
                var chan_start = _WS_HEADER
                var payload_start = chan_start + chan_len
                if payload_start > Int(n):
                    # A truncated datagram is a bug in the sender, not
                    # something to serve half of.
                    return _none_job()
                return PoolJob(
                    JOB_WS_MESSAGE, ws_slot, Int(buf[9]),
                    chan_start, chan_len,
                    payload_start, Int(n) - payload_start,
                )
            if n >= 9 and buf[0] == TAG_JOB_BATCH and (Int(n) - 1) % _JOB_BYTES == 0:
                # A job batch belongs on an executor lane and nowhere else;
                # one here is a sender bug, and skipping it silently would
                # strand every slot it names.
                print(
                    "offload: a job batch reached a pool lane ("
                    + String((Int(n) - 1) // _JOB_BYTES)
                    + " slots) — sender bug; those requests will not be answered",
                    file=stderr,
                )
                return _none_job()
            # EOF (0 bytes), or a shape this version does not know.
            if n == 0:
                return PoolJob(JOB_STOP, _POISON, 0, 0, 0, 0, 0)
            return _none_job()

    # --- loop side -------------------------------------------------------

    def has_free_entry(self) -> Bool:
        """Whether a job could be parked now. The in-flight bound implies it,
        since every entry held is a job counted in flight; the loop asks
        anyway (`OffloadLoopState.accepting`), so a count gone wrong makes a
        request wait, or run on a handler thread's loop, rather than park on
        another job's entry."""
        return len(self.free_entries) > 0

    def job_entries(self) -> Int:
        """How many jobs can be parked at once: the job tables' entries."""
        return len(self.requests)

    def job_entry(self, slot: Int) -> Int:
        """The entry of the job parked on `slot`, or -1 when it has none.

        For a receiver that keeps state of its own per job in flight --
        the asyncio executor's method, path and held 101 -- in tables of
        `job_entries()` rather than one per slot (SPEC C26): the entry is
        the job's from `park_request` until the loop takes its answer, so
        a receiver reading it between `take_request` and `put_response`
        reads its own job's."""
        return self._entry(slot)

    def _entry(self, slot: Int) -> Int:
        """The slot's entry in the job tables, or `NO_ENTRY`."""
        if slot < 0 or slot >= len(self.slot_entry):
            return Int(NO_ENTRY)
        return Int(self.slot_entry[slot])

    def _held_entry(self, slot: Int) -> Int:
        """The slot's entry, for a caller whose job must have one. A slot
        without one is a broken protocol, and it stops the process, as
        taking an empty `Optional` did when the tables were per slot, naming
        the slot. Indexing with `NO_ENTRY` would stop it too, but less
        legibly: `List` refuses a negative index with a bounds assertion,
        on 1.3.0 under `mojo run` and in a built binary alike (measured)."""
        var e = self._entry(slot)
        if e == Int(NO_ENTRY):
            abort(String("offload: slot ") + String(slot) + " has no job parked")
        return e

    def _release(mut self, slot: Int):
        """Give the slot's entry back, emptied. The loop's alone: after a
        failed submit, after the completion, or for an abandoned slot."""
        var e = self._entry(slot)
        if e == Int(NO_ENTRY):
            return
        if self.job_number[e] >= 0:
            self.lane_watch[self.slot_lane[slot]].back(self.job_number[e])
            self.job_number[e] = -1
        self.requests[e] = None
        self.responses[e] = None
        self.slot_entry[slot] = NO_ENTRY
        self.free_entries.append(e)

    def park_request(mut self, slot: Int, var request: HTTPRequest):
        """Hand a request to the slot. Call immediately before `submit`, and
        only while `OffloadLoopState.accepting`, which guarantees a free
        entry. Stamps `submit_ns`, whatever the wake rules: the age
        `wake_aged` and `take_overdue` measure from, and what a pool
        thread's ring-wait histogram does under `M0_POOL_DEBUG`."""
        var e = self._entry(slot)
        if e == Int(NO_ENTRY):
            if len(self.free_entries) == 0:
                abort(String("offload: no free job entry for slot ") + String(slot))
            e = self.free_entries.pop()
            self.slot_entry[slot] = Int32(e)
        self.requests[e] = request^
        self.submit_ns[slot] = perf_counter_ns()

    def add_lane(mut self, var prefix: String) raises:
        """Declare a submit lane serving `prefix`; returns nothing, appends.

        Lane 0 reuses the descriptors the constructor already made, so an
        unmounted pool is a one-lane pool with no extra syscalls. Every lane
        after it gets its own `SOCK_DGRAM` pair, set up exactly like lane 0:
        the loop's write end non-blocking so a full queue is visible, the
        worker's read end blocking so a parked worker sleeps.

        Raises past `_WAKE_MAX_LANES` (126), before making anything: each
        lane's wake words are 64 bytes of the `_WAKE_BYTES` block,
        and `note_thread` writes a lane's words whatever its index, so a
        127th lane wrote past the end of the block (B14).
        """
        if len(self.lane_prefixes) >= _WAKE_MAX_LANES:
            raise Error(
                "a pool serves at most " + String(_WAKE_MAX_LANES)
                + " lanes, one per mount; lane "
                + String(len(self.lane_prefixes) + 1) + " has no wake words"
            )
        if len(self.lane_prefixes) == 0:
            self.lane_prefixes.append(prefix^)
            self.lane_ack_read.append(-1)
            self.lane_ack_write.append(-1)
            return
        var pair = socketpair_dgram()
        _size_socket(pair[0])
        _size_socket(pair[1])
        _set_nonblocking_fd(pair[1])
        self.lane_submit_read.append(pair[0])
        self.lane_submit_write.append(pair[1])
        self.lane_prefixes.append(prefix^)
        self.lane_ack_read.append(-1)
        self.lane_ack_write.append(-1)
        self.job_rings.append(self._new_lane_ring())
        self.lane_pops.append(0)
        self.lane_progress.append(0)
        self.lane_watch.append(LaneWatch())
        self.lane_shed.append(LaneShed())
        self.lane_gil_free.append(False)

    def submit_read_fd(self, lane: Int) -> Int:
        """The read end a worker for `lane` blocks on."""
        if lane <= 0:
            return self.submit_read
        return self.lane_submit_read[lane - 1]

    def submit_write_fd(self, lane: Int) -> Int:
        if lane <= 0:
            return self.submit_write
        return self.lane_submit_write[lane - 1]

    def lane_for(self, path: String) -> Int:
        """Which lane serves `path`; 0 when this pool has no lane table."""
        if len(self.lane_prefixes) <= 1:
            return 0
        var lane = match_path_prefix(self.lane_prefixes, path)
        return lane if lane >= 0 else 0

    def stamp_lane(mut self, slot: Int, lane: Int):
        """Record which lane `slot`'s job goes to. `submit` does this itself;
        a caller that batches submits (`OffloadLoopState.queue_submit`) does
        it here, at park time, so the record exists before the datagram."""
        if slot >= 0 and slot < len(self.slot_lane):
            self.slot_lane[slot] = lane

    def submit_batch(self, lane: Int, slots: List[Int]) -> Bool:
        """One datagram carrying every slot in `slots` to `lane`'s executor.

        A single slot goes as the legacy 8-byte job. Bounded retry
        (`send_bounded`), and the caller owns what a refusal after it means:
        the loop puts those requests back at the front of the waiting queue
        (`_hold_unsent`, SPEC L39). Executor lanes only — a pool thread takes
        one job per read.
        """
        if len(slots) == 0:
            return True
        var msg: List[UInt8]
        if len(slots) == 1:
            msg = _encode_job(slots[0])
        else:
            msg = _encode_job_batch(slots)
        return send_bounded(self.submit_write_fd(lane), Span(msg))

    def submit(mut self, slot: Int, path: String = String("")) -> Bool:
        """Queue `slot` on the lane serving `path`. False means it is full.

        False is not an error and not a dropped request: the caller runs that
        one request on the loop instead, which is precisely the behaviour
        every request had before this module existed. Handler threads'
        lanes only: an executor's request is batched (`queue_submit`), and
        waits when it cannot go (SPEC L39).

        With rings: push, THEN read the lane's parked count, and poke only
        if it is non-zero — the producer's half of the protocol in the
        module docstring. A thread that is spinning sees the push itself.

        Elastic (the default): poke only if EVERY thread of the lane is
        parked. A busy thread with an empty ring behind it, or the lane's
        idle spinner, takes the job sooner than a wake could land, and a
        wake into a burst of trivial jobs is what put N threads on the
        GIL at once. A busy thread that is NOT coming back soon — a slow
        view — is woken past at once if the loop has seen it there for a
        threshold (`_all_stuck`), and is the age check's case until then
        (`wake_aged`). Without a
        GIL (`parallel`) a parked thread is woken whenever there is one.
        """
        var lane = self.lane_for(path)
        self.stamp_lane(slot, lane)
        var ring = self._ring_for(lane)
        if ring.enabled():
            if not ring.push(slot):
                return False
            # A wake per parked thread, not per push: a burst of pushes
            # into N parked threads used to send a poke each until the
            # threads had decremented the count, and every stale poke
            # later cost a parking thread a spin. A thread already owed a
            # wake will drain the ring when it comes.
            # Free-threaded (`parallel`): a parked thread beside this job
            # is an idle core, so wake one whenever there is one.
            if (
                not self.elastic
                or self.parallel
                or self._all_idle(lane)
                or self._all_stuck(lane, self.submit_ns[slot], self.wake_age_ns())
            ):
                if self._wake_one(lane):
                    _ = atomic_at(self._idle_wakes_addr(lane))[].fetch_add(1)
            self.job_number[self._held_entry(slot)] = self.lane_watch[lane].push()
            return True
        var job = _encode_job(slot)
        try:
            _ = send(
                Fd(c_int(self.submit_write_fd(lane))),
                Span(job),
                0,
            )
        except:
            return False
        return True

    def unpark_request(mut self, slot: Int) -> HTTPRequest:
        """Take a request back after a failed `submit`: a handler thread's
        lane runs it on the loop, an executor's puts it back to wait
        (`_hold_unsent`). Its entry goes back with it."""
        var e = self._held_entry(slot)
        var request = self.requests[e].take()
        self._release(slot)
        return request^

    def drain_completions(mut self, read_fd: Bool = True) -> List[Int]:
        """`drain_completions_into`, into a fresh list."""
        var done = List[Int]()
        self.drain_completions_into(done, read_fd)
        return done^

    def drain_completions_into(mut self, mut done: List[Int], read_fd: Bool):
        """Every finished slot waiting for the loop, appended to `done`.

        With `read_fd`, the channel first: executor batches, stream aborts,
        and wake datagrams (skipped). The channel's registration is
        edge-triggered, so it is read until EAGAIN — the same contract, and
        the same reason, as `BusReader.drain`. Then the completion ring:
        every pool thread's completions, in publish order. A caller that
        only wants what is in memory (the loop, at the top and bottom of a
        pass) passes `read_fd=False` and pays no syscall.

        The CHANNEL FIRST is load-bearing. A pool thread's stream pushes its
        head onto the ring and only afterwards sends that stream's abort on
        the channel, so an abort this drain takes off the channel has its
        head on the ring by the time the ring is read, and the loop applies
        a batch's completions before its aborts. Read ring-first, a push and
        a send that both landed between the two reads delivered the abort
        without its head: the loop dropped it as an abort for a slot that is
        not streaming, took the head at the next drain, and the stream stayed
        open for good, kept alive by its heartbeat
        (docs/notes/asgi-per-core.md, "A window found on the way").
        """
        if read_fd:
            self._drain_channel_into(done)
        if self.ring_enabled:
            var slot = 0
            # Bounded by the ring's capacity so producers pushing at full
            # tilt cannot keep the loop here forever.
            var budget = self.done_ring.capacity()
            while budget > 0 and self.done_ring.pop(slot):
                done.append(slot)
                budget -= 1

    def _drain_channel_into(mut self, mut done: List[Int]):
        """`drain_completions_into`'s channel half, read until EAGAIN."""
        # `_drain_buf` is sized for the largest datagram the channel
        # carries — a full completion batch — and not for one completion:
        # a SOCK_DGRAM `recv` into a short buffer silently discards the
        # excess, on both platforms, and a batch decoded short is a slot
        # that never answers.
        comptime cap = OFFLOAD_MAX_INFLIGHT * _JOB_BYTES
        var fd = Fd(c_int(self.complete_read))
        while True:
            var n: UInt
            try:
                n = recv(fd, Span(self._drain_buf)[:cap], 0)
            except:
                break  # EAGAIN: drained
            if n == 0:
                break  # EOF
            if n == UInt(_ABORT_BYTES) and self._drain_buf[0] == TAG_STREAM_ABORT:
                self.aborts.append(read_i64_le(Span(self._drain_buf), 1))
                self.aborts.append(read_i64_le(Span(self._drain_buf), 9))
                continue
            if n % UInt(_JOB_BYTES) != 0:
                continue  # not a completion; not ours to decode
            var count = Int(n) // _JOB_BYTES
            for i in range(count):
                var got = read_i64_le(Span(self._drain_buf), i * _JOB_BYTES)
                if got == _POKE:
                    continue
                done.append(got)

    def take_response(mut self, slot: Int) -> HTTPResponse:
        """Take the response a pool thread parked. Only after its completion,
        when no thread touches the entry again, so it goes back here.
        `raised` stays answerable: `errored` is per slot."""
        var e = self._held_entry(slot)
        var response = self.responses[e].take()
        self._release(slot)
        return response^

    def has_response(self, slot: Int) -> Bool:
        var e = self._entry(slot)
        return e != Int(NO_ENTRY) and Bool(self.responses[e])

    def raised(self, slot: Int) -> Bool:
        """Whether the pool thread's handler raised. Only after its completion."""
        return self.errored[slot]

    def discard(mut self, slot: Int):
        """Drop whatever is parked — the completion for an abandoned slot —
        and give its entry back."""
        self._release(slot)
        self.errored[slot] = False

    def stop(mut self, threads: Int, lane: Int = 0, deadline_ns: Int = 0):
        """Retire the pool: exactly one poison job per thread, then close.

        **The pills are the whole mechanism, and `threads` must equal the
        number of receivers.** `next_job` blocks, and a thread that gets no
        pill blocks forever — which is a hung `pthread_join`, not a slow one.
        `BlockingPool.stop_and_join` is what makes the count structural rather
        than a coincidence between two call sites; prefer it to calling this
        directly.

        **So a pill is never dropped for want of room.** A thread that
        never registered -- a test's, an executor, every thread under the
        eager rules or without rings -- parks on the lane socket, and its
        pill rides the socket behind whatever is queued there: inbound
        WebSocket messages, 64 KB each at most, which fill it while every
        thread of the lane is inside a view. The pill used to be offered
        once, non-blocking, and a refusal ignored; the thread came back,
        took the messages and parked on an empty socket for good. Now each
        is offered until it is taken (`_offer_until`) -- room appears as
        soon as a thread reads -- or until `deadline_ns`, which a caller
        that joins shares with its join (`stop_deadline`, `ns_left`) so
        the two waits are one bound; 0 means `PILL_WAIT_NS` from now. A
        thread that never reads again is the join's straggler either way.
        This BLOCKS for as long as a view keeps its thread: call it where
        the join is called, detached, never on the loop.

        The close that follows is NOT a backstop, whatever it looks like. An
        earlier version of this docstring claimed it was, and the claim cost a
        20-minute CI timeout: on Linux, closing the write end of a connected
        AF_UNIX SOCK_DGRAM pair does not wake a peer already blocked in
        `recv`, so a thread that missed its pill stays blocked. macOS returns
        0 and looks fine, which is exactly how the wrong belief survived
        local testing. The close exists to release the descriptor.
        """
        if getenv("M0_POOL_DEBUG", "") != "":
            var counts = self.wake_counts(lane)
            print(
                "pool lane " + String(lane) + ": "
                + ("gil-free, " if self.is_lane_gil_free(lane) else "")
                + "aged wakes "
                + String(counts[0]) + ", idle wakes " + String(counts[1])
                + ", threads " + String(self.thread_count(lane)),
                file=stderr,
            )
        var pill = _encode_job(_POISON)
        # A thread parked on its own channel is not reading the lane
        # socket, so every registered thread of the lane is pilled by
        # name, and the lane socket gets one pill per receiver beyond
        # those — the threads that never registered (a test's, or every
        # thread under the eager rules).
        var pilled = 0
        var at = lane if lane > 0 else 0
        for t in range(self.registered_threads()):
            var rec = self._rec(t)
            if atomic_at(rec + _TR_LANE)[].load() != Int64(at):
                continue
            var own = Int(atomic_at(rec + _TR_WRITE)[].load())
            _ = send_bounded(own, Span(pill))
            pilled += 1
        var lane_write = self.submit_write_fd(lane)
        var until = (
            deadline_ns if deadline_ns > 0
            else perf_counter_ns() + PILL_WAIT_NS
        )
        for _ in range(threads - pilled):
            _ = _offer_until(lane_write, pill, until)
        # Only lane 0's descriptor is released here. A lane's write end is
        # the loop's, and the loop outlives this call for the other lanes'
        # workers; the process exit releases them.
        if lane > 0:
            return
        try:
            close(Fd(c_int(self.submit_write)))
        except:
            pass
        self.submit_write = -1

    # --- pool side -------------------------------------------------------

    def try_next_job(mut self, lane: Int, mut buf: List[UInt8], thread: Int = -1) -> PoolJob:
        """What `next_job` would return without waiting, or `JOB_NONE`.

        `next_job`'s pill check, its socket poll on the lane's cadence and
        one ring pop -- never its spin, its park or any other wait -- so a
        thread may call it while it holds the GIL. A WSGI pool thread takes
        the next job this way inside its hand-off slice
        (`m0_wsgi.blocking_pool`): dropping the GIL only to pop signals a
        parked waiter that then finds it taken again and re-queues behind
        the others, and the slice's hand-off goes to the wrong thread
        (docs/notes/a-slice-keeps-the-gil.md). Without rings, one
        non-blocking `recv`. A job it returns is the caller's exactly as
        `next_job`'s would be, and `JOB_NONE` means "wait in `next_job`".
        """
        var fd = Fd(c_int(self.submit_read_fd(lane)))
        var cap = len(buf)
        var ring = self._ring_for(lane)
        if not ring.enabled():
            return self._recv_datagram(lane, fd, cap, buf, MSG_DONTWAIT)
        var own = thread if thread >= 0 and thread < self.thread_cap else -1
        if own >= 0 and atomic_at(self._rec(own) + _TR_PILL)[].load() != 0:
            return PoolJob(JOB_STOP, _POISON, 0, 0, 0, 0, 0)
        var poll = atomic_at(self._poll_addr(lane))
        var now = perf_counter_ns()
        if now - Int(poll[].load()) >= POOL_DGRAM_POLL_NS:
            poll[].store(Int64(now))
            if own >= 0:
                var mine = self._recv_own(own, buf, MSG_DONTWAIT)
                if mine == _OWN_PILL or mine == _OWN_DEAD:
                    return PoolJob(JOB_STOP, _POISON, 0, 0, 0, 0, 0)
            var polled = self._recv_datagram(lane, fd, cap, buf, MSG_DONTWAIT)
            if polled.kind != JOB_NONE:
                return polled^
        var slot = 0
        if ring.pop(slot):
            if not self.elastic:
                self._chain_wake(lane, ring)
            return PoolJob(JOB_REQUEST, slot, 0, 0, 0, 0, 0)
        return _none_job()

    def next_job(mut self, lane: Int, mut buf: List[UInt8], thread: Int = -1) -> PoolJob:
        """Block until there is something for `lane`; decode it into `buf`.

        With rings, the consumer's half of the protocol in the module
        docstring: pop; if nothing, spin for `POOL_SPIN_NS` (yielding past
        `POOL_YIELD_AFTER_NS`), polling the socket non-blocking once per
        `POOL_DGRAM_POLL_NS` for pills and payload datagrams; then count
        this thread parked, pop ONCE MORE, and only then block. A wake
        that arrives there sends the thread back to the ring with a fresh
        spin. Without rings this is the blocking `recv` it always was.

        `thread` is the id `register_thread` returned, or -1. A registered
        thread parks on its OWN channel (`_park_on_own`) and is woken by
        name — the most recently parked thread of the lane first — and
        polls that channel beside the lane socket; a thread without one
        parks on the lane socket, where the kernel picks. Under the
        elastic rules only ONE idle thread per lane spins; the rest park
        at once.

        BLOCKS, and there is no timeout: the only thing that ever ends the
        park is a datagram. A pool thread must therefore detach from the
        interpreter around this call — an attached thread asleep in a
        syscall stalls every other thread's stop-the-world pause — and
        `stop` must send it a pill, because closing the queue will not (see
        `stop`). `m0_wsgi`'s pool body is the only caller and does both.

        `buf` belongs to the caller and is reused for the life of the thread:
        an inbound WebSocket message rides IN the datagram and can be large,
        and allocating for it per job would put that cost on every ordinary
        request too. Its length is the most a datagram may be.
        """
        var fd = Fd(c_int(self.submit_read_fd(lane)))
        var cap = len(buf)
        var ring = self._ring_for(lane)
        if not ring.enabled():
            while True:
                var job = self._recv_datagram(lane, fd, cap, buf, 0)
                if job.kind != JOB_NONE:
                    return job^
        var own = thread if thread >= 0 and thread < self.thread_cap else -1
        if own >= 0 and atomic_at(self._rec(own) + _TR_PILL)[].load() != 0:
            # A pill read while this thread held a job: answered now.
            return PoolJob(JOB_STOP, _POISON, 0, 0, 0, 0, 0)
        var parked = atomic_at(self._parked_addr(lane))
        var poll = atomic_at(self._poll_addr(lane))
        var spinners = atomic_at(self._spinners_addr(lane))
        var spin_start = 0
        # Whether THIS thread holds the lane's one idle spin (elastic).
        var spinning = False
        while True:
            # The socket first, on its cadence, whatever the ring holds: a
            # pill or a WebSocket message must not wait behind a ring that
            # a pool-bound load keeps full. One clock read per job; one
            # non-blocking recv per lane per POOL_DGRAM_POLL_NS — and for a
            # registered thread one more on its own channel, where its
            # pill arrives.
            var now = perf_counter_ns()
            # What this look took: the socket's pill or datagram, else the
            # ring's head; `JOB_NONE` while there is nothing.
            var job = _none_job()
            var from_ring = False
            if now - Int(poll[].load()) >= POOL_DGRAM_POLL_NS:
                poll[].store(Int64(now))
                if own >= 0:
                    var mine = self._recv_own(own, buf, MSG_DONTWAIT)
                    if mine == _OWN_PILL or mine == _OWN_DEAD:
                        job = PoolJob(JOB_STOP, _POISON, 0, 0, 0, 0, 0)
                if job.kind == JOB_NONE:
                    job = self._recv_datagram(lane, fd, cap, buf, MSG_DONTWAIT)
            var slot = 0
            if job.kind == JOB_NONE and ring.pop(slot):
                job = PoolJob(JOB_REQUEST, slot, 0, 0, 0, 0, 0)
                from_ring = True
            var park_now = False
            if job.kind == JOB_NONE and spin_start == 0:
                spin_start = now
                if self.elastic:
                    # One idle spinner per lane. Announce, then re-check
                    # (the `continue` pops again): the spinner sees every
                    # push itself, so `submit` never wakes anyone while
                    # one exists — and the spin is what makes a park
                    # rare, not free. A second idle thread spinning
                    # beside it would only burn a core; it parks at once.
                    if spinners[].fetch_add(1) == 0:
                        spinning = True
                    else:
                        _ = spinners[].fetch_add(-1)
                        park_now = True
                if not park_now:
                    continue
            var park = job.kind == JOB_NONE and (
                park_now or now - spin_start >= self.spin
            )
            # The one place this thread gives up the lane's idle spin: when
            # it has taken something, and before it announces a park, so
            # `_all_idle` never counts it as both and the park's re-check
            # below follows both stores.
            if spinning and (job.kind != JOB_NONE or park):
                _ = spinners[].fetch_add(-1)
                spinning = False
            if job.kind != JOB_NONE:
                if from_ring and not self.elastic:
                    self._chain_wake(lane, ring)
                return job^
            if park:
                # Announce, re-check, block — in that order, or a push that
                # lands between the last pop and the recv is a job nobody
                # is woken for.
                if own >= 0:
                    var mine = self._park_on_own(lane, own, ring, buf)
                    if mine.kind != JOB_NONE:
                        return mine^
                    # Woken by name: the lane socket may hold what the
                    # loop woke us for (a WebSocket message), so it is
                    # polled first thing, and the ring looked at again.
                    poll[].store(0)
                    spin_start = 0
                    continue
                _ = parked[].fetch_add(1)
                if ring.pop(slot):
                    _ = parked[].fetch_add(-1)
                    if not self.elastic:
                        self._chain_wake(lane, ring)
                    return PoolJob(JOB_REQUEST, slot, 0, 0, 0, 0, 0)
                var woke = self._recv_datagram(lane, fd, cap, buf, 0)
                _ = parked[].fetch_add(-1)
                if woke.kind != JOB_NONE:
                    return woke^
                # A wake: the job is on the ring (or was taken by a sibling
                # meanwhile); look again with a fresh spin.
                spin_start = 0
                continue
            if now - spin_start >= POOL_YIELD_AFTER_NS:
                _sched_yield()

    def stand_down(mut self, lane: Int, mut buf: List[UInt8], thread: Int) -> PoolJob:
        """Park `thread` with jobs still on the ring, because another
        thread that has one in hand is about to drain it. `JOB_NONE` once
        woken, or at once where the caller may not stand down; else what
        `next_job` would have returned from its park.

        The one park that does not re-check the ring, so the one that
        leans on the loop for it: the caller has just seen a sibling
        waiting for the interpreter lock with a job, that sibling goes back
        to the ring when it is done, and if its job turns out to be a slow
        view `wake_aged` finds the ring unmoved for a threshold and wakes
        this thread, the one that parked last. So only a registered thread
        of an elastic pool, whose loop looks.

        Under the GIL two threads draining one ring of short jobs are one
        thread's work with a hand-off a slice, and nothing ended that:
        neither found the ring empty, so neither parked, for seconds at a
        time (docs/notes/elastic-pool.md)."""
        if not self.elastic or self.parallel or thread < 0 or thread >= self.thread_cap:
            return _none_job()
        if atomic_at(self._rec(thread) + _TR_PILL)[].load() != 0:
            # `next_job` answers it.
            return _none_job()
        return self._park_on_own(lane, thread, self._ring_for(lane), buf, look=False)

    def take_request(mut self, slot: Int) -> HTTPRequest:
        """Take the parked request. Only for a slot this thread received;
        the entry stays the job's until the loop takes the response."""
        var e = self._held_entry(slot)
        return self.requests[e].take()

    def put_response(mut self, slot: Int, var response: HTTPResponse, raised: Bool = False):
        """Park the response. Call immediately before `complete`.

        A slot with no job parked has no entry, and its response is dropped:
        the loop then finds none at the completion and closes the
        connection (`_complete_one`). Nothing makes one today."""
        var e = self._entry(slot)
        if e != Int(NO_ENTRY):
            self.responses[e] = response^
        self.errored[slot] = raised

    def complete(self, slot: Int):
        """Tell the loop that `slot` is finished.

        With rings: push onto the completion ring, THEN read the loop's
        parked flag, and poke the channel only if it is set — the
        producer's half of the protocol in the module docstring. A loop in
        the middle of a pass finds the completion at the pass's bottom.

        Retried rather than dropped, either way: a lost completion is a
        connection that never answers and a slot that is never released,
        which is a hang rather than a slow request. Neither can actually
        fill — at most `max_inflight` completions exist at once and
        both are sized for them — so the retry is a backstop, not a spin.
        """
        if self.ring_enabled:
            for _ in range(64):
                if self.done_ring.push(slot):
                    break
                _sched_yield()
            if atomic_at(self.wake_base)[].load() != 0:
                self._poke(self.complete_write)
            return
        var msg = _encode_job(slot)
        _ = send_bounded(self.complete_write, Span(msg))

    def complete_many(self, slots: List[Int]) -> Bool:
        """Tell the loop that every slot in `slots` is finished — one datagram.

        The executor's `complete`: it parks N responses over a pump pass and
        pokes the loop once for all of them, so the loop wakes per pass
        rather than per response. Every `put_response` of the pass precedes
        this one send, so park-then-poke holds for all N at once. Returns
        whether it went; the caller keeps the slots and retries, never drops
        — a lost completion is a connection that never answers.
        """
        if len(slots) == 0:
            return True
        var msg = _encode_completions(slots)
        return send_bounded(self.complete_write, Span(msg))


def make_stream_ack_pair() raises -> Tuple[Int, Int]:
    """A pool thread's own drain-ack pair: `(read_end, write_end)`.

    The READ end stays blocking — the thread sleeps on it (detached) while
    it waits for credit — and the WRITE end is non-blocking, because the
    loop sends on it and must never park. Sized like every other channel
    here. Created once per thread and kept for the process's life: the raw
    fd number travels in the thread's begin frames, and a closed-and-reused
    number would let a stale disconnect land in a client's TCP stream.
    """
    var pair = socketpair_dgram()
    _size_socket(pair[0])
    _size_socket(pair[1])
    _set_nonblocking_fd(pair[1])
    return (pair[0], pair[1])


def drain_ack_fd(fd: Int):
    """Discard every datagram waiting on an ack read end, without blocking.

    A pool thread calls this before each stream's begin frame: the previous
    stream's final ack — and its disconnect, if the client vanished — may
    still be queued, and either would be misread as credit or as an early
    disconnect for the stream about to start.
    """
    var buf = List[UInt8](capacity=8)
    for _ in range(8):
        buf.append(0)
    for _ in range(4096):
        try:
            var n = recv(Fd(c_int(fd)), Span(buf), MSG_DONTWAIT)
            if n == 0:
                return
        except:
            return


def _none_job() -> PoolJob:
    return PoolJob(JOB_NONE, -1, 0, 0, 0, 0, 0)


def _set_nonblocking_fd(fd: Int):
    """`O_NONBLOCK` on a raw descriptor, best effort."""
    try:
        set_nonblocking(Fd(c_int(fd)))
    except:
        pass


def _note_over(mut counters: List[Int], ns: Int):
    """Bump every threshold `ns` exceeds: 1, 2, 4, 8 ms."""
    if ns > 1_000_000:
        counters[0] += 1
    if ns > 2_000_000:
        counters[1] += 1
    if ns > 4_000_000:
        counters[2] += 1
    if ns > 8_000_000:
        counters[3] += 1


struct OffloadLoopState(Movable):
    """The loop's response-framing and streaming state, which also carries
    the pool's address.

    One parameter instead of many threaded through `_handle_read_headers`,
    `_process_request` and `_finish_response`. Three groups of fields:

    - Per-slot framing and streaming state: `is_head`, `http11`, `chunked`,
      `stream_gen` and `streaming_hint` are written for EVERY response, with
      or without a pool (`_process_request`, `_finish_response`), and
      `ack_payload`, `ack_owed` and `ack_owed_count` carry a channel
      stream's credit.
    - The pool's side: `addr`, `offloaded`, `inflight`, `pending_submit`.
      `addr == 0` means the server was started without `--blocking-threads`;
      the loop then runs handlers itself, and these are inert.
    - Wait counters and two histograms, which `M0_POOL_DEBUG` prints.
    """

    var addr: Int
    """Address of the caller-owned `OffloadPool`, or 0 when disabled."""

    var offloaded: List[Bool]
    """Slot has a job in a pool thread: the loop must not touch it."""

    var is_head: List[Bool]
    """The parked request was a HEAD — the loop strips the body at finish,
    and by then the request itself belongs to the pool thread."""

    var http11: List[Bool]
    """The request was HTTP/1.1. Recorded for the same reason `is_head` is:
    the framing decision happens at finish, when the request may already
    belong to a pool thread. Chunked transfer-encoding is 1.1-only, so an
    HTTP/1.0 stream stays close-delimited."""

    var chunked: List[Bool]
    """This slot's streaming response is framed `Transfer-Encoding: chunked`.

    Set at finish, read by the outbox drain, and only ever consulted while
    the slot is streaming. Written unconditionally for every streaming
    response, so a recycled slot cannot inherit a stale True."""

    var sized_left: List[Int]
    """Bytes this slot's streaming response still owes of the
    `Content-Length` its head declared, or -1 for a stream that declared
    none (SPEC L41).

    A sized stream is written unframed under its own length and its
    connection is kept once every byte has gone; ended short, it is closed,
    so the client reads a truncated body and never a clean end. Written for
    every response head, like `chunked`, so no slot inherits one."""

    var ack_payload: List[Int]
    """Payload bytes owed to the producer's credit window once the buffer
    now in flight has landed.

    Carried rather than recomputed because the buffer on the wire is not
    the payload: chunk framing wraps it, and the credit window must count
    what the application produced. Acking wire bytes would hand back more
    credit than was spent on every chunk, and a long stream would grow its
    own window without bound."""

    var ack_owed: List[Int]
    """Credit the ack channel refused to carry (`ack_stream` returned False),
    per slot, to be retried on a later pass. The executor may have been
    unable to read acks at that instant because it was itself waiting for
    this loop to drain its chunks; the loop cannot wait for it — that is the
    deadlock — so it owes the credit instead. Never dropped: a stream whose
    window is short by one ack stalls forever."""

    var ack_owed_count: Int
    """How many slots have `ack_owed > 0`; lets every pass skip the scan."""

    var inflight: Int
    """Jobs submitted and not yet completed. Bounded by the pool's
    `max_inflight`."""

    var stream_gen: List[Int]
    """The generation the head of each slot's current channel stream
    carried (`HTTPResponse.stream_gen`), `STREAM_GEN_NONE` otherwise. What
    an abort datagram is checked against: an abort naming any other
    generation is about a stream this slot no longer serves."""
    var pending_submit: List[List[Int]]
    """Per executor lane, the slots parked this pass and not yet sent.

    The loop submits to an executor at the BOTTOM of a pass, one datagram
    per lane (`TAG_JOB_BATCH`), instead of one `send` per request as it
    parks them: the first of those sends woke the executor while the rest
    were still being sent, so its batches fragmented and both threads
    ping-ponged per request. A slot here is already `offloaded` and counted
    in `inflight`; it is invisible to every sweep exactly as one out on a
    thread is. Never left here across a `wait`: `flush_submits` runs before
    every park of the loop, and what it cannot send goes back to wait, at
    the front of the queue (`_hold_unsent`, SPEC L39)."""

    var pending_submit_count: Int

    var streaming_hint: Int
    """An UPPER BOUND on the slots whose `slot_sse`/`slot_ws` flag is set;
    zero means none is, and the per-pass outbox sweep is skipped.

    Raised by the two sites that set a flag (`_finish_response`), never
    lowered by the many that clear one: the sweep itself recounts what it
    finds and stores that, so a stream that ended is noticed by the next
    sweep and the count decays to zero on its own. Over-approximation
    costs one sweep; an under-count would be a stream nothing drains,
    which is why the clear sites are deliberately left out of it.

    The sweep's miss path — 1024 slots, none streaming — is 1.2 µs per
    pass, and a pass carries one or two requests at low concurrency:
    +3.5% on the Mojo-only hello row and +4% on the inverted executor
    when skipped (docs/notes/outbox-sweep.md). NOT
    consulted when the pool says `sweeps_every_pass`: see there."""
    var done_scratch: List[Int]
    """`_service_completions`' list of finished slots, reused across
    passes instead of allocated per drain."""

    var departed: List[Int]
    """Slots whose HTTP/2 client left while the request was out: its stream
    reset, its connection closed, or its sending side shut. Told to the
    executor as the pass ends (`_tell_departed`), when every job of the pass
    has been submitted: a request opened and reset in one read is a notice
    that would otherwise arrive ahead of the job it is about (SPEC L42)."""

    var waiting_slots: List[Int]
    """Slots whose request is for an executor lane and found no room
    (`accepting()` False), oldest first from `waiting_head`.

    Such a request WAITS here and is submitted when a job comes back
    (`loop/offload.mojo`, `_admit_waiting`). It used to run on the loop's
    own thread, which for an asyncio executor is a `run_until_complete`
    there: a handler that awaited stopped every connection on the loop,
    and the stop signal with them, until it returned (SPEC L39). A waiting
    slot is `offloaded` -- no sweep or read touches it -- and is NOT in
    `inflight`, which counts what the pool holds an entry for. Sized by
    what waits, not by the slot count (SPEC C26)."""
    var waiting_requests: List[Optional[HTTPRequest]]
    """The request of each `waiting_slots` entry, taken as it is admitted."""
    var waiting_head: Int
    var waiting_moved: Int
    """Entries `_rebuild_waiting` has moved, ever: what putting a refused
    batch back has cost, which a test reads (SPEC L44)."""
    var retry_at_ns: Int
    """When what waits may be offered to the executor again after its
    channel refused a submit (`back_off`); 0 when nothing was refused since
    the executor last read."""
    var retry_wait_ns: Int
    """The wait `back_off` set last, doubled by the next refusal in a row;
    0 once the executor reads again."""
    var waiting_notice: String
    """Printed the first time a request waits because the executor has all
    it takes, then emptied."""
    var refusal_notice: String
    """Printed the first time a submit the executor's channel refused is put
    back to wait (`hold_waiting_first`), then emptied: the executor is not
    reading, which is a different trouble from a full one."""

    var waits: Int
    var waits_capped: Int
    var waits_skipped: Int
    var waits_empty: Int
    var wait_over: List[Int]
    var pass_over: List[Int]
    """Scheduling delay seen from the loop: `wait_over[i]` counts waits that
    returned more than 1/2/4/8 ms AFTER the timeout they asked for (a
    capped 1 ms wait that returns at 6 ms is a loop thread the kernel did
    not run for 5), and `pass_over[i]` counts passes that took more than
    1/2/4/8 ms of wall time. Printed under `M0_POOL_DEBUG`; the arrays are
    always allocated, because `note_pass` counts into them on every pass.

    The pass cadence, for the same instrument: how many times the loop went
    to wait, how many of those were capped to `POOL_WAKE_WAIT_MS` because
    a job was pending, how many were skipped for a completion already on
    the ring, and how many returned with no event at all (the cap or the
    caller's timeout expired). Four adds per pass, unconditionally, beside
    a syscall."""

    def __init__(out self, addr: Int, capacity: Int):
        self.addr = addr
        self.inflight = 0
        self.waits = 0
        self.waits_capped = 0
        self.waits_skipped = 0
        self.waits_empty = 0
        self.wait_over = List[Int](capacity=4)
        self.pass_over = List[Int](capacity=4)
        for _ in range(4):
            self.wait_over.append(0)
            self.pass_over.append(0)
        self.done_scratch = List[Int](capacity=64)
        self.departed = List[Int]()
        self.waiting_slots = List[Int]()
        self.waiting_requests = List[Optional[HTTPRequest]]()
        self.waiting_head = 0
        self.waiting_moved = 0
        self.retry_at_ns = 0
        self.retry_wait_ns = 0
        self.waiting_notice = String(
            " requests are in flight on the asyncio executor, which is all"
            " this loop hands it at once; each later request waits for one"
            " of them to be answered"
        )
        self.refusal_notice = String(
            "event loop: the asyncio executor's channel refused a batch of"
            " requests, so they wait, and each later request waits behind"
            " them, until it reads again: a handler that blocks its thread"
            " stops it reading"
        )
        self.ack_owed_count = 0
        self.streaming_hint = 0
        self.pending_submit = List[List[Int]]()
        self.pending_submit_count = 0
        self.offloaded = List[Bool](capacity=capacity)
        self.is_head = List[Bool](capacity=capacity)
        self.http11 = List[Bool](capacity=capacity)
        self.chunked = List[Bool](capacity=capacity)
        self.sized_left = List[Int](capacity=capacity)
        self.ack_payload = List[Int](capacity=capacity)
        self.ack_owed = List[Int](capacity=capacity)
        self.stream_gen = List[Int](capacity=capacity)
        for _ in range(capacity):
            self.offloaded.append(False)
            self.is_head.append(False)
            self.http11.append(False)
            self.chunked.append(False)
            self.sized_left.append(-1)
            self.ack_payload.append(0)
            self.ack_owed.append(0)
            self.stream_gen.append(STREAM_GEN_NONE)

    def note_wait(mut self, capped: Bool, skipped: Bool, events: Int, late_ns: Int = 0):
        """One `_wait_for_events` call: see the `waits` fields. `late_ns` is
        how long past its timeout the wait returned."""
        self.waits += 1
        if capped:
            self.waits_capped += 1
        if skipped:
            self.waits_skipped += 1
        elif events == 0:
            self.waits_empty += 1
        _note_over(self.wait_over, late_ns)

    def note_pass(mut self, took_ns: Int):
        """One `_run_pass`: how long it took, for `pass_over`."""
        _note_over(self.pass_over, took_ns)

    def wait_report(self) -> String:
        """The `waits` counters as one line, for the shutdown print."""
        return (
            "loop waits " + String(self.waits)
            + ": capped to the pool wait " + String(self.waits_capped)
            + ", skipped for a pending completion " + String(self.waits_skipped)
            + ", returned empty " + String(self.waits_empty)
            + " | waits late by >1/2/4/8ms " + String(self.wait_over[0]) + "/"
            + String(self.wait_over[1]) + "/" + String(self.wait_over[2]) + "/"
            + String(self.wait_over[3])
            + " | passes over 1/2/4/8ms " + String(self.pass_over[0]) + "/"
            + String(self.pass_over[1]) + "/" + String(self.pass_over[2]) + "/"
            + String(self.pass_over[3])
        )

    def sweep_every_pass(self) -> Bool:
        """`OffloadPool.sweeps_every_pass`, False when the pool is disabled."""
        if not self.enabled():
            return False
        return self.pool()[].sweeps_every_pass()

    def queue_submit(mut self, slot: Int, lane: Int) -> Bool:
        """Buffer `slot` for `lane`'s executor. True when the lane's batch is
        full and must be flushed now (`flush_lane`)."""
        var at = lane if lane >= 0 else 0
        while len(self.pending_submit) <= at:
            self.pending_submit.append(List[Int]())
        self.pending_submit[at].append(slot)
        self.pending_submit_count += 1
        return len(self.pending_submit[at]) >= SUBMIT_BATCH_MAX

    def flush_lane(mut self, lane: Int) -> List[Int]:
        """Send `lane`'s buffered slots as one datagram (`submit_batch`,
        whose retry is bounded). Returns the slots it could NOT send, buffer
        cleared either way — the caller puts those back to wait
        (`_hold_unsent`), which backs off."""
        var at = lane if lane >= 0 else 0
        var unsent = List[Int]()
        if at >= len(self.pending_submit) or len(self.pending_submit[at]) == 0:
            return unsent^
        var batch = self.pending_submit[at].copy()
        self.pending_submit[at] = List[Int]()
        self.pending_submit_count -= len(batch)
        if not self.pool()[].submit_batch(lane, batch):
            unsent = batch^
        return unsent^

    def flush_submits(mut self) -> List[Int]:
        """Every lane's buffered slots, sent; returns the ones that were not."""
        var unsent = List[Int]()
        if self.pending_submit_count == 0:
            return unsent^
        for lane in range(len(self.pending_submit)):
            var failed = self.flush_lane(lane)
            for i in range(len(failed)):
                unsent.append(failed[i])
        return unsent^

    def waiting_count(self) -> Int:
        """Requests waiting for room on an executor lane."""
        return len(self.waiting_slots) - self.waiting_head

    def must_wait(self, path: String) -> Bool:
        """Whether a request for `path` waits instead of being submitted
        or run on the loop: its lane is an executor's, and either there is
        no room or an earlier request is already waiting for some."""
        if not self.enabled():
            return False
        if self.waiting_count() == 0 and self.accepting():
            return False
        return self.pool()[].lane_is_executor(self.pool()[].lane_for(path))

    def hold_waiting(mut self, slot: Int, var request: HTTPRequest):
        """Keep `request` until an executor lane has room for it. The notice
        is printed only when the bound is why: a request that waits behind
        a refused batch, with room, is the refusal's (`refusal_notice`)."""
        if self.waiting_notice.byte_length() > 0 and not self.accepting():
            print(
                "event loop: " + String(self.pool()[].max_inflight)
                + self.waiting_notice,
                file=stderr,
            )
            self.waiting_notice = String("")
        self.waiting_slots.append(slot)
        self.waiting_requests.append(Optional[HTTPRequest](request^))

    def hold_waiting_first(
        mut self, var slots: List[Int], var requests: List[Optional[HTTPRequest]]
    ):
        """Put a refused batch back at the FRONT, in its own order: each
        request had been admitted and its submit was refused, so it is older
        than everything still waiting (`loop/offload.mojo`, `_hold_unsent`).
        The queue is rebuilt behind the batch ONCE, which costs what waits.
        It was rebuilt once for each request, 64 rebuilds of the whole queue
        a refused batch: with 4000 connections, about 3400 of them waiting,
        a health request waited 15-18 ms behind a retry (SPEC L44)."""
        if len(slots) == 0:
            return
        if self.refusal_notice.byte_length() > 0:
            print(self.refusal_notice, file=stderr)
            self.refusal_notice = String("")
        self._rebuild_waiting(slots^, requests^)

    def back_off(mut self, now_ns: Int):
        """The executor's channel refused a submit: offer nothing more until
        `retry_at_ns`, a wait that doubles with each refusal in a row from
        `SUBMIT_RETRY_FIRST_NS` to `SUBMIT_RETRY_MAX_NS` (SPEC L44)."""
        if self.retry_wait_ns == 0:
            self.retry_wait_ns = SUBMIT_RETRY_FIRST_NS
        else:
            self.retry_wait_ns = min(2 * self.retry_wait_ns, SUBMIT_RETRY_MAX_NS)
        self.retry_at_ns = now_ns + self.retry_wait_ns

    def executor_read(mut self):
        """The executor is reading its channel: a job came back
        (`_service_completions`, `service_direct_completions`). What waits
        is offered at once again, and the next refusal waits
        `SUBMIT_RETRY_FIRST_NS` again."""
        self.retry_at_ns = 0
        self.retry_wait_ns = 0

    def backing_off(self, now_ns: Int) -> Bool:
        """Whether a refusal's wait (`back_off`) still runs at `now_ns`."""
        return self.retry_at_ns != 0 and now_ns < self.retry_at_ns

    def wait_for_offer_ms(self, now_ns: Int, longest: Int) -> Int:
        """How long the loop may wait for events while a request waits with
        room for it, at most `longest`: until the refusal's wait ends, in
        whole milliseconds rounded up, or one millisecond with none."""
        if not self.backing_off(now_ns):
            return 1
        var ms = (self.retry_at_ns - now_ns + 999_999) // 1_000_000
        return max(1, min(ms, longest))

    def _rebuild_waiting(
        mut self, var slots: List[Int], var requests: List[Optional[HTTPRequest]]
    ):
        """Move what still waits, oldest first, onto the end of `slots` and
        `requests`, and make them the queue: the entries already taken are
        dropped, and `waiting_head` is 0 again."""
        self.waiting_moved += len(self.waiting_slots) - self.waiting_head
        for i in range(self.waiting_head, len(self.waiting_slots)):
            slots.append(self.waiting_slots[i])
            requests.append(
                Optional[HTTPRequest](self.waiting_requests[i].take())
            )
        self.waiting_slots = slots^
        self.waiting_requests = requests^
        self.waiting_head = 0

    def next_waiting(self) -> Int:
        """The slot that has waited longest. Only with `waiting_count() > 0`."""
        return self.waiting_slots[self.waiting_head]

    def take_waiting(mut self) -> HTTPRequest:
        """The request of `next_waiting()`, which stops waiting."""
        var request = self.waiting_requests[self.waiting_head].take()
        self.waiting_head += 1
        if self.waiting_head == len(self.waiting_slots):
            self.waiting_slots.clear()
            self.waiting_requests.clear()
            self.waiting_head = 0
        elif (
            self.waiting_head >= WAITING_COMPACT_AT
            and 2 * self.waiting_head >= len(self.waiting_slots)
        ):
            # A backlog that never empties -- more long polls than the
            # executor takes, each polling again as it is answered -- was
            # cleared never, and every request that had waited kept its
            # entry for as long as it lasted (SPEC L39). Once half the
            # entries are taken, the rest move to the front: each entry
            # moves at most once per entry taken, and what is kept is at
            # most twice what waits.
            self._rebuild_waiting(
                List[Int](capacity=self.waiting_count()),
                List[Optional[HTTPRequest]](capacity=self.waiting_count()),
            )
        return request^

    def slot_channel_stream(self, slot: Int) -> Bool:
        """`OffloadPool.slot_channel_stream`, inert when the pool is disabled."""
        if not self.enabled():
            return False
        return self.pool()[].slot_channel_stream(slot)

    def chunk_active(self) -> Bool:
        """`OffloadPool.chunk_active`, inert when the pool is disabled."""
        if not self.enabled():
            return False
        return self.pool()[].chunk_active()

    def clear_stream(mut self, slot: Int):
        """Forget a slot's channel stream: its producer's ack fd and its
        generation. The loop's half of the pool-thread handshake — called
        at accept and wherever a stream ends, so a recycled slot cannot
        inherit either."""
        if slot >= 0 and slot < len(self.stream_gen):
            self.stream_gen[slot] = STREAM_GEN_NONE
        if self.enabled():
            self.pool()[].clear_slot_ack_fd(slot)

    def enabled(self) -> Bool:
        return self.addr != 0

    def accepting(self) -> Bool:
        """Whether another job may be submitted. When not, an executor's
        request waits (`must_wait`, SPEC L39) and a handler thread's runs
        on the loop. The pool's free entry is implied by the bound and asked
        anyway (`OffloadPool.has_free_entry`)."""
        return (
            self.addr != 0
            and self.inflight < self.pool()[].max_inflight
            and self.pool()[].has_free_entry()
        )

    def pool(self) -> Pointer[OffloadPool, MutUntrackedOrigin]:
        """The caller-owned pool. Only valid when `enabled()`."""
        return Pointer[OffloadPool, MutUntrackedOrigin](unsafe_from_address=self.addr)

    def ring_active(self) -> Bool:
        """`OffloadPool.ring_active`, False when the pool is disabled."""
        if not self.enabled():
            return False
        return self.pool()[].ring_active()

    def done_pending(self) -> Bool:
        """`OffloadPool.done_pending`, False when the pool is disabled."""
        if not self.enabled():
            return False
        return self.pool()[].done_pending()

    def jobs_pending(self, timed: Bool = False) -> Bool:
        """`OffloadPool.jobs_pending`, False when the pool is disabled."""
        if not self.enabled():
            return False
        return self.pool()[].jobs_pending(timed)

    def wake_aged(self, now: Int) -> Int:
        """`OffloadPool.wake_aged` at the pool's threshold, 0 when the
        pool is disabled."""
        if not self.enabled():
            return 0
        ref pool = self.pool()[]
        var age = pool.wake_age_ns()
        return pool.wake_aged(now, age)

    def next_look(self, now: Int) -> Int:
        """`OffloadPool.next_look` at the pool's threshold, 0 when the pool
        is disabled."""
        if not self.enabled():
            return 0
        ref pool = self.pool()[]
        return pool.next_look(now, pool.wake_age_ns())

    def set_loop_parked(self, flag: Bool):
        """`OffloadPool.set_loop_parked`, inert when the pool is disabled."""
        if self.enabled():
            self.pool()[].set_loop_parked(flag)
