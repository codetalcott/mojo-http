# Accept sharing: workers sharing a listener share its connections — shipped 2026-09-05

> A design note from the engineering record. SPEC E16; the gate is
> `smoke-accept-spread` on both CI legs, the probe is
> `scripts/accept_spread.py`, the mechanism is
> `packages/m0-http/lightbug_http/accept_share.mojo` over
> `c/fdpass.mojo`.

## The finding

Under `--workers N` every worker waited on the one listener the supervisor
bound, and whichever worker woke first drained the backlog until `EAGAIN`.
On an idle box that was the same worker nearly every time, and a keep-alive
load — whose connections are accepted once and then held — ran at that
one worker's throughput for as long as they live. The Core ML embedding
app (`bench/embed_coreml`) served 1675 req/s on one worker and 1675 on two
spawned ones, with 197 of 200 warm connections on one pid
([MiniLM on the Neural Engine](coreml-embeddings.md)).

The probe opens N keep-alive connections, asks `/pid` on each while all
are open, and counts per worker. Two workers, the bare WSGI app, largest
share first, three shapes per row:

| platform, mode | burst 32 | ramp 32 @ 50 ms | burst 8 |
|---|---|---|---|
| macOS M4, fork | 32/0, 31/1 | 26–29 / 3–6 | 8/0 |
| macOS M4, spawn | 31/1 | 27/5 | 8/0 |
| Linux aarch64 (colima, 4 vCPU), fork | 23/9, 31/1, 27/5 | 26/6, 18/14, 26/6 | 6/2, 8/0, 7/1 |
| Linux aarch64, spawn | 23/9, 26/6, 25/7 | 21/11, 23/9, 26/6 | 7/1, 7/1, 8/0 |
| Linux, the 0.17.1 wheel, fork | 21/11, 16/16, 28/4 | 23/9, 27/5, 22/10 | 6/2, 7/1, 8/0 |

Linux's epoll wakes both workers and the second sometimes reaches
`accept` in time, so its bursts spread better than kqueue's and once in
five land within 2:1 — which is exactly what makes a "sometimes" gate
worthless. A ramp never spread on either platform. The kickoff's
"measure Linux first" question was therefore answered: one mechanism had
to serve both.

## What was tried and did not work, before this

Two wakeup tweaks behind a knob, both measured on macOS and reverted
(2026-09-04): a level-triggered listen with one accept per wakeup (a burst
still 31/1; the ramp balanced once at 17/15 and never again), and the same
plus `sched_yield()` after the accept (28/4). The loop re-enters `kevent`
in microseconds and wins the next race before its sibling is scheduled.
`EPOLLEXCLUSIVE` had already modelled worse for the related placement flake
(80 of 80 to one worker in every placement — it removes the race that was
giving the other worker its share). uvicorn's workers spread (123/77)
because a Python loop iteration is slow enough to lose races; that is not
a property to copy.

## The three candidates, and the measurement that chose

**Per-worker `SO_REUSEPORT` listeners.** The kernel distributes on Linux —
a two-listener model measured 13/19, 13/19, 21/11 for a burst of 32, a
4-tuple hash, so uneven per burst and just inside 2:1 on a bad draw. On
macOS the same model sent every connection to the last-bound socket: 32/0
three times, 64/0 twice (`bin/reuseport_model.py` in the session; the
measurement the ROADMAP had said was never taken). It would also have
undone D6 (a second server on the port must fail to bind), made a
respawn visible to clients (connections queued at a dead worker's own
listener are reset until it rebinds) and given `--spawn-workers` a
per-worker bind. Not built.

**An accept token in the shared page** (nginx's `accept_mutex`). The token
moves the *right* to accept, not a connection, and the right is worth
nothing to a worker that is asleep: a holder that releases after one
accept re-takes the token at its next pass, microseconds later, before the
sibling wakes — the same race, one level up. nginx bounds that with a
500 ms `accept_mutex_delay` on the non-holders and has had the mutex off
by default since 1.11.3. Making it a strict turn (release, poke the
sibling on its bus channel, refuse to re-take) needs a steal timeout for
a holder stuck in a slow inline view, and that timeout is a latency
hazard on every single connection that arrives while the holder is busy.
Not built; the reasoning is the record, since the flaw is structural
rather than a number.

**Passing the accepted descriptor.** The kickoff listed this as the
supervisor's job over the bus — most code, one more hop per connection,
last resort. Moved into the worker that won the accept, it is neither: the
acceptor keeps what it should keep and passes the rest with `SCM_RIGHTS`
over a per-worker `AF_UNIX` datagram channel created pre-fork (the bus's
shape), the receiver's loop drains that channel like a bus channel and
admits the socket through the accept path's own tail. Exact balancing,
both platforms, one listener kept (so D6, respawn, `--reload` and
`--spawn-workers` are untouched), and one `sendmsg` plus one `recvmsg`
per connection that changes hands. Built.

## The mechanism

- **Channels.** `AcceptShare(workers)` before the fork: one
  `SOCK_DGRAM` socketpair per worker, non-blocking, 64 KB buffers, every
  worker holding every send end. Under `--spawn-workers` the fds are kept
  across the exec and travel as `M0_ACCEPT_READ_FDS`/`M0_ACCEPT_WRITE_FDS`,
  and the worker adopts them by index as it adopts the bus.
- **The page.** `SharedAtomics` grew from one slot to
  `accept_share_slots(workers)`: slot 0 stays the event id, slot 1 is a
  rotation counter, and worker `i` owns the cache line at slot `8 + 8i`
  with three words — `state` (0 parked, a pass's start time in ns while
  inside one, −1 once it is leaving; 0 became "not started" and parked
  −2 on 2026-09-30, the correction under The pick), `active` (open connections,
  published at the end of every pass) and `pending` (connections passed
  to it and not yet admitted). A fourth, `taken`, was added on
  2026-09-29 (the correction under Leaving). Since 2026-12-30 a worker
  has two lines, at slot `8 + 16i`: the second holds the asyncio
  executor's two words (A view that holds the asyncio loop, below), which
  another thread writes.
- **The pick.** On every accept the winner reads each sibling's line and
  names the least `active + pending`, ties to itself, scanning from a
  rotating start so equal siblings take turns; a sibling that has left or
  has been inside one pass for over 2 ms (a slow view running inline) is
  skipped, because the old race, for all its unfairness, sent such
  connections to the idle worker and this must not do worse.

  **Correction, 2026-09-30.** A worker's words read 0 until its loop's
  `start()`, and 0 was parked, so a sibling still starting was picked as
  an idle one with nothing to do. Nothing reads its channel until then,
  and in m0serve that is after the application's import (review record
  AR, from S1). With worker 1 held 3 s before its start
  (`M0_TEST_ARM_GAP_MS`), 16 of a burst of 32 went to it and each was
  answered 3.0 s late; with a SIGTERM inside the hold the supervisor
  exited 0 and every connection handed to the held worker was closed
  unanswered. Now 0 is `STATE_NOT_STARTED`, which a fresh page holds from
  before the fork with nothing written, `start()` and the end of every
  pass write `STATE_PARKED` (−2), and `pick` and `pick_for_leaver` skip a
  sibling that has not started as they skip one that has left. A
  replacement (a respawn, a reload's new worker) marks its index not
  started as it binds, its first act after the fork, keeping the
  predecessor's `pending` and `taken`; between the death and that bind a
  sibling reads what the dead worker last wrote, a stale pass (skipped as
  busy after 2 ms) or parked, and a connection sent then waits in the
  channel for the replacement, as one queued before the death does.
  `smoke-accept-spread` holds worker 1 and requires the burst answered by
  worker 0 within 1 s with nothing passed.
- **The hand-off.** `send_fd` with the peer address in the payload (the
  receiver need not `getpeername`), `pending` incremented on success, the
  acceptor's own reference closed. On any failure — the channel full, a
  sibling gone — the acceptor keeps the connection. Nothing is dropped.

  **Correction, 2026-09-28.** Incrementing on success was a race. The
  receiver could admit the connection and retire it at the end of its
  pass in the gap between the acceptor's `sendmsg` and the increment: the
  retire found nothing to take, `pass_end` floored the count at 0, and
  the late increment left that worker's `pending` one high for good, so
  every `pick` after it read the worker as a connection busier than it
  was (review record R5). Since #434 the acceptor raises the target's
  `pending` BEFORE the datagram is queued and takes it back if `send_fd`
  fails (`AcceptShare.send_with`), so the count is never below what is in
  flight.
- **The admission.** The receiver's loop registers its channel like a bus
  fd and drains it to `EAGAIN`; each descriptor enters `_admit_connection`,
  the accept path's tail factored out for the purpose: borrow a slot,
  non-blocking, Nagle off, the per-slot state reset, the eager read, the
  read registration, the pipelined tail. `pending` is retired at the END
  of the pass that admitted it, beside the `active` it publishes;
  retiring on receipt let a sibling be under-counted for a pass.
- **Leaving.** `_run_shutdown` stamps −1 and drains the channel once more
  before closing the listener, so a datagram sent in the last microseconds
  is served by the drain rather than closed unread at exit. `leave` wins
  over the per-pass stores, or the drain's own passes would un-announce
  it. A crashed worker's queued datagrams wait for the respawn, which
  inherits the channel by index.

  **Correction, 2026-09-29.** Draining once more did not close the
  window: nothing ordered a sibling's send before that last drain (review
  record B25). With the gap between `pick` and the send widened, an idle
  leaver exited about 50 ms after SIGTERM and a sibling's `sendmsg`
  succeeded 255 ms after that, into a channel nothing would read again,
  and its client got nothing until the whole server stopped. A hand-off
  that reached a leaver's drain before its first byte was admitted and
  closed 1.6 ms later as idle between requests, and its client read EOF.
  Both reproduced on Linux and macOS. Since then the two sides shake hands
  on the page, each writing its own word before it reads the other's. The
  sender raises `pending`, then reads the target's `state` again, and
  keeps the connection if the target has left. The leaver stores −1, then
  its drain runs on while `pending`, less what it has received, is above
  0. And a worker that has left passes what its channel delivers on to a
  sibling that has not (`AcceptShare.forward`), admitting it only when
  none is left. The wait trusts `pending` not to stay high, and a worker
  that died between taking a hand-off and retiring it at the end of its
  pass left it high for good, so a fourth word on each line, `taken`,
  publishes what a worker has received and not yet retired, and the
  worker that takes the index subtracts it (`start`).
  `test_handoff_leaving.mojo` forces each interleaving.

  **Correction, 2026-09-30: a worker that dies.** A worker that dies
  writes its line no more, and "a crashed worker's queued datagrams wait
  for the respawn" held only when a respawn came. The supervisor replaces
  nobody once it is stopping (D10), once it has spent its respawns (five
  deaths inside a second of their fork, or ten times the worker count
  within an hour; SPEC E36), or after an exit 0 or 78, and a worker
  killed while parked read as parked with no load for the rest of the
  server's life: `pick` handed it
  connections until its `pending` outgrew the acceptor's load, each into
  a channel nothing would read (review record RP). With `--workers 2` and
  worker 1 killed with SIGKILL until the supervisor stopped respawning
  it, 16 of a burst of 32 were accepted and never answered, forked,
  spawned, under `--reload` and on the Mojo host alike. The supervisor is
  the one process that learns of a death, and it holds the page (it made
  it before the fork), so it writes the mark: every reap goes through
  `_remove_pid`, which stores −1 in the index's `state` before anything
  decides whether to replace it (`mark_reaped`,
  `WorkerSupervisor.share_accepts`). Left rather than not started because
  a sender reads `state` again after raising `pending` and refuses only
  −1, so a sender that picked the worker before the reap and reads it
  after keeps the connection. A replacement is forked after the mark and
  writes not started over it as it binds. After the fix the same burst is
  answered 32 of 32 by worker 0, which passes none on.

  What a sender queued between the death and the reap (in `_supervise`
  the time for `waitpid` to return, in `--reload`'s polling supervisor up
  to its 300 ms interval) waited in the channel until the server stopped:
  the supervisor's copy of the read end is not the last, every sibling
  and the macOS anchor holding one. **Closed since 2026-09-30 where the
  supervisor gives up on the index (review record RB).** It takes each
  connection off the dead worker's channel and closes it
  (`close_reaped_handoffs`, from `WorkerSupervisor._give_up`), running the
  leaver's half of the handshake: the drain goes on while the index's
  `pending`, less what the dead worker had `taken` and what the drain has
  received, is above 0, within 250 ms, and what it took is retired from
  `pending` as a replacement's `start` would, so a worker a reload later
  forks into the index waits for nothing. Closed rather than passed on:
  none had been read, so a client that retries loses nothing. With worker
  1 stopped (SIGSTOP) while parked, 16 of a burst of 32 were queued to it;
  after its SIGKILL, with no respawns allowed (`M0_TEST_MAX_RESPAWNS=0`),
  all 16 were still open 1 s later before the fix, and all 16 read a close
  within 3 ms after it, forked, spawned and on the Mojo host. A worker
  that exits 0 while the server serves is not replaced either, and what
  was queued to it still waits; not built. The connections a worker held
  when it died are lost with it in any case.

  **Correction, 2026-09-29: the kernel's collector (macOS).** A hand-off
  whose sender has closed its copy, which is every hand-off, is held only
  by the message in flight until the receiver takes it, and macOS's
  collector of descriptors in flight (XNU's `unp_gc`) flushed it whenever
  it ran: the request discarded, the receive side shut, so the receiver
  read EOF and closed the connection unanswered. The collector follows
  only descriptors that are themselves in flight, so a channel that was
  merely open protected nothing, and any AF_UNIX socket closed on the
  machine, by any process, schedules a run. With another process doing
  only that, `--workers 2` lost 179 of 1600 requests made in bursts of 32,
  about half of the 361 hand-offs; with this fix, none. The macOS CI runner
  met it in two unit tests. Each channel's read end is now kept in flight
  in a pair of its own (`_anchor_channels`), so the collector follows the
  channel. The collector's scan holds the channel's buffer lock, and a
  receive made with MSG_DONTWAIT failed EAGAIN against it with a datagram
  queued, so `recv_fd` receives there without the flag, on a non-blocking
  channel, and waits out the scan. Linux's collector takes only sockets
  held by nothing but messages in flight, and none of this happens there.
- **Taking one back** (SPEC E50, 2026-12-30). A view that calls its own
  server could wait for itself. With two workers and three keep-alive
  connections, the worker holding one of them runs the view; the inner
  connection is accepted by its sibling, which holds two, reads the first
  worker as the lighter and hands it over. The 2 ms rule does not see it:
  the view has only just begun. Every such request on that one connection
  timed out, 10 of 10 on two servers of two (Linux, `apps/wsgi_bare`'s
  `/reentrant`). With one idle connection held it was 51 of 125 over five
  servers, depending on which worker won each accept; with none held, and
  with `M0_ACCEPT_SHARE=0`, never. With the view waiting 5 ms before it
  called, never either.

  Two rules that look like the fix are not. Publishing `active` at the
  accept rather than at the end of the pass corrects a stale count, and the
  case above has no stale count. Refusing every sibling that is mid-pass
  closes it and undoes the spread: a burst whose requests arrive with it
  finds each sibling inside the pass that is admitting what it was just
  handed, and the acceptor keeps the rest.

  So the choice stays and is watched. The sender remembers what the
  target's `state` and `taken` read as it sent. If the target is inside a
  pass, neither word has moved for 5 ms and `pending` still counts
  something it has not received, the sender receives it from the target's
  channel, whose read end every worker holds, lowers `pending`, and places
  the connection again; `pick` skips the target by then. A target that is
  slow but receiving moves `taken` and keeps what it was sent. A parked one
  is left alone, since the datagram wakes it. The loop's wait ends when a
  watch is due, as no event says that a sibling is not coming round. The
  wait is longer than `pick`'s 2 ms so that a worker the scheduler has set
  aside for a moment is not taken for a stuck one: over the gate's bursts,
  forked and spawned, on macOS and Linux, none was taken back.

  A self-call that meets this costs its 5 ms: the slowest of thirty in the
  gate took 6.8 ms on macOS and 10.1 on Linux. Nothing else pays. Beside
  main on an aarch64 Linux VM (eight paired rounds a row, `wrk` at 16 and
  256 connections, 2026-12-30), `apps/hello` served 1.005x and 0.999x the
  requests, bare WSGI 0.999x and 1.000x with one worker and 0.987x and
  0.997x with four, where a second copy of main read 0.983x to 1.010x. What
  it cannot cure is a worker whose loop is free while the views behind it
  are not, a handler pool or an asyncio loop full of views each waiting on
  the same server. The loop receives the connection at once, and its request
  waits.
- **A view that holds the asyncio loop** (SPEC E51, 2026-12-30). An `async
  def` view that blocks stops every connection its worker holds, and the 2
  ms rule did not see it: in the default shape the loop's own thread goes
  on passing while the executor's is stuck, and under `M0_INVERTED=1` the
  view runs after the pass that handed it over has parked. So a blocked
  worker went on being given its share of new connections.

  Now the worker says when its application has the loop. In the default
  shape the executor writes the time to `app` as it hands the application a
  request, and clears it once the asyncio loop has come round behind that
  request's first step. Inverted, the pass that handed the request over
  leaves its start time in `state` until then, which the 2 ms rule already
  reads. Either way, over 2 ms is a view holding the loop. `pick` passes
  the worker over, and a worker that is itself held gives its accepts to a
  free sibling whatever the counts say. It stays passed over for as long
  again after the loop comes back (`held_until`, a second at most). Without
  that memory a worker looks free for the first 2 ms of every block and
  between two, and the p99 beside one blocker stayed at 47 ms.

  Sixteen keep-alive connections on a fast view beside blockers on a 50 ms
  one, `--workers 4`, fast p99 in ms (8 vCPU aarch64 Linux VM on an Apple
  M4, CPython 3.13.11, uvicorn 0.58.0 with uvloop and httptools, medians of
  3 s rounds, 2026-12-30):

  | blockers | inverted, before | inverted | default, before | default | uvicorn |
  |---|---:|---:|---:|---:|---:|
  | 1 | 47.91 | 0.12 | 47.72 | 0.20 | 0.20 |
  | 2 | 49.41 | 0.10 | 48.72 | 0.16 | 0.20 |
  | 3 | 50.11 | 0.15 | 49.30 | 0.17 | 0.41 |

  The blockers are answered as often as before. The fast connections share
  the workers that are left, so their median rises with the blockers
  (inverted, 0.05, 0.07 and 0.12 ms, against uvicorn's 0.06, 0.09 and
  0.13).

  **It needs a free worker.** Beside four blockers the fast median is 52 ms,
  as it was. The four connect first, while nothing blocks, and sharing puts
  one on each worker; from then on every worker is held and the counts
  decide. uvicorn's median there was 0.20 ms: in four rounds of six the
  kernel put two or more of its blockers on one worker, which left another
  free. With one on each, as in the other two, it waits as this does (53 ms
  at worst).

  The stamp covers a request's first step, up to its first await. A view
  that blocks later is not seen, and its worker is given connections as
  before. A timer on the asyncio loop would see it, and would run in every
  worker for as long as a request is unanswered.
  Connections the worker already holds stay with it. Under `--mount` the
  rule is off, since the lanes beside a held one are free and the worker
  has one set of words.

  With nothing blocking, the runs found no cost they could tell from noise,
  against a build from before E50 and this: ASGI on four workers at 16, 64
  and 256 connections each served 0.995x, 0.997x and 0.997x the
  requests inverted, and 0.990x, 0.996x and 1.000x by default, where a
  second copy of the old build read 0.976x to 1.020x. Bare WSGI on four
  workers, which never writes the stamp, read 0.992x at 16 connections over
  forty server starts of each build (90 % interval 0.978 to 1.000).
  `M0_ACCEPT_HELD=0` turns the rule off for an A/B.
- **One worker pays nothing.** The default `AcceptShare()` is inactive;
  every entry point is one Bool check. `M0_ACCEPT_SHARE=0` keeps the bare
  race under `--workers N` for an A/B.

The `msghdr` and `cmsghdr` layouts differ between the two libcs and are
written out in `c/fdpass.mojo` rather than derived: one seven-word
`msghdr` serves both (a `UInt64` field set to a small value writes glibc's
`size_t` and Darwin's `int`-plus-padding identically on a little-endian
target), while `cmsghdr` genuinely differs (a 12-byte header on macOS, 16
on Linux) and is branched at compile time.

## After

The same probe, the same machines, sharing on. Two rounds per mode in the
gate; three here:

| platform, mode | burst 32 | ramp 32 @ 50 ms | burst 8 |
|---|---|---|---|
| macOS M4, fork | 16/16, 16/16 | 16/16, 16/16 | 4/4, 4/4 |
| macOS M4, spawn | 16/16, 16/16 | 16/16, 16/16 | 4/4, 4/4 |
| Linux aarch64, fork | 16/16 ×3 | 16/16 ×3 | 4/4 ×3 |
| Linux aarch64, spawn | 16/16, 16/16, 17/15 | 16/16 ×3 | 4/4 ×3 |

And the knob-off arm, same binary: macOS 32/0 (ramp 24/8, burst 8 8/0);
Linux 21/11 and 32/0 (ramps 27/5, 23/9). The gate asserts the knob-off
skew on macOS only, where it is deterministic; on Linux it is this table.

## What it costs

`bin/ab_accept.py` in the session: the bare WSGI app, `wrk -t4 -c64`,
one server at a time, arms alternated, Apple M4. The `Connection: close`
rows run 6 s with a 32 s gap after each, because an 8 s run leaves ~80k
sockets in `TIME_WAIT` against macOS's ~16k ephemeral ports and the
keep-alive run that followed could not connect — the first A/B's zeros.

| configuration | load | req/s per round | p50 |
|---|---|---|---|
| one worker, before | keep-alive | 128.0k / 124.5k | 476 µs |
| one worker, after | keep-alive | 125.9k / 123.6k | 480 µs |
| two workers, knob off | keep-alive | 200.4k / 199.1k / 201.6k / 190.7k | 289 µs |
| two workers, sharing | keep-alive | 198.5k / 201.6k / 198.0k / 185.9k | 289 µs |
| one worker, before | close | 16.8k / 16.9k | 819 µs |
| one worker, after | close | 22.0k / 13.3k | 804 µs |
| two workers, knob off | close | 11.5k / 22.7k / 17.4k / 22.7k | 825 µs |
| two workers, sharing | close | 21.7k / 23.3k / 14.1k / 22.9k | 823 µs |

One worker loses nothing (the mechanism is not in its path). Two workers
tie on keep-alive — wrk's four threads already spread the bare race
across two workers, which is why the E15 note's hello rows never showed
the skew; a single client's burst does. The connection-close shape is
where a per-accept cost would show and it is inside the noise of a
same-machine client that churns 16k ports: the pre-change binary's own
two rounds differ by 40 %. The cost that exists is bounded and known —
one `sendmsg` and one `recvmsg` per connection that changes hands, a few
microseconds beside a ~50 µs connect-request-close.

## The payoff

The measurement E16 was opened for: the Core ML embedding app, two
spawned workers, two blocking threads each, `bench/embed_coreml/bench_serve.py`,
against the 1675 req/s of 2026-09-04 and uvicorn's 2586 on two workers.

`bin/payoff_coreml.py` in the session drove `bench_serve.py` one row at a
time, 15 s of `wrk -t4` POST `/embed` (one sentence) after 200 warm
requests, the coremltools 9.0 / CPython 3.12 environment of the earlier
note, Apple M4:

| shape | req/s | p50 ms | p99 ms |
|---|---:|---:|---:|
| m0serve, one worker, two blocking threads, c8 | 1698 | 4.69 | 5.21 |
| m0serve, two spawned workers, knob off, c8 | 1779 | 4.65 | 5.09 |
| **m0serve, two spawned workers, sharing, c8** | **3090** | **2.58** | **2.77** |
| uvicorn, two workers, c8 | 2510 | 3.16 | 5.32 |
| m0serve, two spawned workers, knob off, c32 | 1795 | 18.66 | 916.83 |
| **m0serve, two spawned workers, sharing, c32** | **3086** | **10.35** | **10.93** |
| uvicorn, two workers, c32 | 2548 | 10.74 | 31.31 |

The second worker now pays: 1.8x the single worker and 1.7x the same
binary with the knob off, 23 % past uvicorn's two workers, with a p99
a fifth of uvicorn's at c8 and a thirtieth at c32 — the knob-off p99 of
917 ms at c32 is thirty-two connections queued on one worker's two
threads. The bench's warm-up column still reads ~196/4: its 200 warm
requests are sequential one-shot connections, each closed before the
next opens, and a tie goes to the acceptor by design — a load with one
connection open at a time has nothing to balance, and the wrk rows are
what the mechanism exists for.

## Not covered, and why

- **`--threads`.** N loops in one process share the listener the same way
  and presumably skew the same way; the mechanism would work unchanged
  (a socketpair and a page are as good across threads) but the threaded
  mode is free-threaded-only, weekly-gated, and E16 names workers. A row
  of its own if a measurement ever asks for it.
- **A load-aware policy beyond connection counts.** `active + pending`
  balances connections, which is what a keep-alive load needs; a worker
  whose connections are all busy is not distinguished from one whose
  connections are idle. The 2 ms in-pass rule catches the inline case.
  Anything finer needs a signal the loop does not have, and the pool
  shape makes the loop's own time a poor proxy.
