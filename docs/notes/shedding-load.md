# Shedding load — 2026-12-30

> A design note from the engineering record. SPEC E49 is its row, and the
> flag's own description is in [Running m0serve](../RUNNING.md).

Past what it can serve, a server that refuses nothing serves nobody. Every
request waits its turn, the wait passes what clients will put up with, and the
server spends its whole rate on answers to clients that have gone. Offered
twice its capacity for a minute by clients that give up at five seconds,
m0serve answered at most 1% of what it could serve in time.

`--queue-timeout MS` answers `503` to a request that has waited too long for a
handler thread. What follows is which ones, who decides, and what it does.

## Which requests

The obvious rule refuses a request once it has waited the timeout. It keeps
the rate. But under overload the queue then grows until its head has waited
exactly the timeout and stays there, so every request that is served is served
a timeout late: 1,003 ms at the median, for a view of 4 ms.

What separates overload from a burst is not how long the queue is but whether
it drains. That is CoDel's observation about routers (RFC 8289), and its rule
fits: when the wait at the queue's head has stayed above a small target for a
whole interval, the queue is standing, and it is cut down to the target. Here
the interval is the timeout and the target a tenth of it (`LaneShed`,
`m0_server/offload.mojo`):

- a request that has waited the timeout is refused, always;
- while the queue stands, so is one that has waited a tenth of it;
- it stands until a timeout has passed with nothing refused.

A burst of 32 requests to a 200 ms view on eight threads keeps the head past a
100 ms target for half a second and is refused nothing, because it drains.

**The shorter wait leaves one request for each thread.** Behind views longer than the
target every queued request is past it. Refusing them all would send a thread
that comes back to an empty queue, to wait for the next arrival.

**What it costs a steady crowd.** Sixty-four clients that each wait for their
answer before asking again, on eight threads of a 100 ms view, keep a queue
standing at 700 ms under a one-second timeout, and nobody was going to reach
it. They are refused all the same, down to the target. A queue that never
drains is overload by this rule, whoever is in it.

## Who decides

The event loop, once a pass, and not the thread that takes a job, which is
where the first design put it. The loop costs the application nothing, since
it needs no turn at the interpreter lock, and it answers while every thread is
inside a view, which is when the wait is longest. It takes a job off the
ring only if it is still the one it judged (`Ring.pop_at`); a thread may have
taken it in between.

So the loop must never be busy, and it could be. A pool takes 256 jobs, and a
request that finds it full is run on the loop, which for a server without this
flag loses nothing. With it, a one-second queue at 260 requests a second is
256 jobs long. The first build reached the bound, ran views on the loop, and
stopped looking at the queue: at three times capacity it answered 0.36 of
capacity, with thousands of clients timed out. With a queue timeout set the
pool holds a job for every connection the loop has, which is all there can be.

## Measured

A Django view that queries SQLite and renders a template, about 4 ms of CPU,
under four workers of one handler thread each; "no thread" is plain
`--workers 4`, which runs the view on the loop and cannot take the flag.
Requests are offered at a fixed rate for 60 seconds by clients that wait at
most five, the first 15 seconds are not counted, and each cell is three runs.
Capacity is the view's closed-loop rate, read once before each set: 956
requests a second for the two timeout rows, 982 for "no thread" and Granian,
981 for "no timeout". One pair of runs at 3x fell while the machine was at under
half its speed, and was made again.
Measured 2026-12-30 in an 8-vCPU aarch64 Linux container on an Apple M4
(CPython 3.13.11, the server on four CPUs and the clients on the other four),
against Granian 3.0.0; "no thread" is the build before the flag, `70a3786b`.

| offered | server | served in time, of capacity | median | p99 | refused |
|---|---|---:|---:|---:|---:|
| 0.9x | `--queue-timeout 1000` | all that was offered | 6–8 ms | 13–40 ms | 0 |
| 2x | no timeout | 0.00 | 4.7–4.9 s | 5.0–7.2 s | 0 |
| 2x | no thread | 0.00–0.01 | 2.4–4.9 s | 4.8–8.6 s | 0 |
| 2x | `--queue-timeout 1000` | 0.99–1.02 | 103 ms | 105 ms | 42,229–43,423 |
| 2x | the same, refusing only at the whole timeout | 1.00–1.01 | 1,003 ms | 1,005 ms | 42,540–42,784 |
| 2x | Granian, `--backpressure 16 --backpressure-timeout 1000` | 1.00–1.02 | 73–74 ms | 1,072–1,073 ms | 43,147–43,950 |
| 3x | no timeout | 0.00–0.01 | 4.6–4.8 s, and none in one run | 5.0–10.2 s | 0 |
| 3x | no thread | 0.02–0.10 | 2.1–4.6 s | 6.1–7.1 s | 0 |
| 3x | `--queue-timeout 1000` | 0.99–1.01 | 103 ms | 106 ms | 85,774–86,125 |
| 3x | the same, refusing only at the whole timeout | 0.99–1.01 | 1,003 ms | 1,006 ms | 85,770–86,347 |
| 3x | Granian, as above | 0.98–1.03 | 74–75 ms | 1,076–1,079 ms | 84,362–89,318 |

Capacity is itself a reading: other runs the same day put this view between
951 and about 1,040 requests a second, and against the highest of them the
timeout kept 0.91 to 0.94.

Granian keeps the same rate with a lower median and a longer tail, and its
refusals arrive after the whole timeout, where most of these arrive after a
tenth of it.

A 200 ms view on eight threads, whose capacity is 40 a second, was refused
nothing in five bursts of 32 at once, the last answer after 802–815 ms. Offered
80 a second for 20 seconds it served 39.9–40.1 a second with the timeout, and
23.2, 3.2 and then 0.0 without.

With the flag off the server's rate on bare WSGI was 1.001x of the build before
it at 16 connections and 0.996x at 256 (medians of seven rounds); with it on,
0.977x and 1.000x. A second copy of the older build read 0.979x and 0.998x, so
none of those is a difference. `apps/hello`, whose loop has no pool, read 0.982x and
0.988x there and 1.000x and 0.999x on macOS, beside 0.993x and 0.991x for a
second copy on Linux. Django's p99 through eight threads beside four slow
views, at saturation, was 0.45 ms against 0.43, with the flag on and off.

## What it does not reach

- **`--workers N` with no handler thread.** The application runs on the loop
  and requests wait in the kernel's queue, where nothing can time them. The
  flag is refused there; one thread to a worker serves a CPU-bound view at the
  rate the loop does.
- **An ASGI application.** Every request starts at once in its asyncio loop and
  waits inside the application's own code.
- **The Mojo host**, which has the same pool and no such flag: nobody has asked.
