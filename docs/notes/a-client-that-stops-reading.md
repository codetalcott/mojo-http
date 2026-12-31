# A client that stops reading — 2026-12-31

> A design note from the engineering record. SPEC L45 is its row. The limit
> it replaces came out of
> [the soak record](the-soak-record.md) (2026-08-26), and the window a
> socket has of its own is
> [a WebSocket's send window](websocket-send-window.md).

Two clients that stopped reading an ASGI stream stopped every other ASGI
stream and WebSocket of their loop. Nothing was logged, and ordinary requests
went on being answered. Slow clients were enough: four that read a megabyte a
second made a 300-byte stream wait past five seconds.

## The cause

A streamed chunk waits for two things before it leaves the application's
thread. One is its own stream's window, 64 KB that the client refills by
reading. The other keeps all the streams together from filling the one
datagram channel that carries their bytes to the loop. That channel is a
socket pair with a finite buffer, and a send past it waits with the thread,
every request on the loop behind it.

The second was counted like the first. `_ASGI_TOTAL_WINDOW` was 128 KB, and a
byte came back to it when the *client* had taken it. But a stalled client's
bytes are not in the channel. The loop read them out at once and holds them in
the outbox it keeps for that client. They went on counting against a buffer
they had left. Two windows are 128 KB, so two clients left nothing for anyone
else.

## What is counted now

What sits in the channel. `OffloadPool.chunk_queued` is one atomic word, the
bytes of the frames sent that the loop has not read. `send_stream_chunk`, the
one door every producer sends through, adds to it, and the loop takes off what
it reads, whatever becomes of the frames (`_deliver_bus_frames`). The shim
waits while the count and the next piece pass `_ASGI_CHANNEL_WINDOW`, four
32 KB pieces. A client is never what is waited for.

The loop says it has been through the channel by the acks it sends for what
clients took. When everything it read was for clients that are not reading it
sends none, so a waiter also looks again after a millisecond. One timer serves
them all, and it runs only while someone waits.

## What the old limit also did

It paced the application, by accident. A send that has room does not suspend
its task, so a body yielded with no await of its own goes out in one step of
the asyncio loop. With sixteen of those, a request that arrives behind them
waits for all sixteen. The old limit stopped them every 128 KB until clients
had read. The new count does not, because the loop empties the channel while
the application is still filling it.

The first version of this change shipped nothing for that, and its rates were
good. The wait showed only in bodies of small pieces: 50 KB in pieces of 100
bytes, sixteen at a time, put 14.9 ms in front of a small request where `main`
put 2.3.

So the pace is a rule of its own. One turn of the asyncio loop sends 96 KB
(`_ASGI_TURN`), and the next send waits in a line. A send is charged a kilobyte
more than its bytes, because a hundred small ones cost about what a hundred
large ones do. Four things about it were found by getting them wrong:

- **A turn goes to as many as can fill it.** The first version let everyone who
  waited try again each turn. With 64 streams of 4 KB pieces nearly all of
  them found the turn spent and waited again, and the rate was 0.90x `main`'s.
  Handed to the first in line, two or three at a time, it was 1.39x.
- **A turn holds one stream's whole window.** A window of 4 KB pieces is
  charged 80 KB. With a turn of 64 KB a stream gave way inside every window,
  and four of them ran at 0.91x on macOS.
- **A stream alone on its loop does not give way.** To do so is to let go of the
  GIL, 30 µs on macOS and 40 on Linux, for nobody. A lone 50 KB body in
  1,000-byte pieces lost a fifth of its rate. What such a stream can put ahead
  of a request that arrives is its own window, as before.
- **An ack begins a turn.** Acks are read once a turn, by a stream that has
  already waited for its client. Charged on across those waits, a lone
  download of 64 KB pieces gave way every other window and ran at 0.90x.

A longer turn streams a little faster and keeps a small request waiting longer.
At 16 connections and 4 KB pieces on macOS, 64, 80, 96 and 128 KB ran at 1.01,
1.04, 1.06 and 1.07x, with a small request's median at 0.25, 0.31, 0.35 and
0.39 ms.

## What was tried and left out

- **No shared limit.** Less code, and unread streams held up nobody. But the
  channel ran full, the executor waited for it with its thread, and a small
  request beside sixteen streams of 4 KB pieces went from 0.26 to 1.78 ms.
- **Taking a frame off the count when its send has been tried**, not when it is
  read. Before the turn had a limit this kept a small request 0.14 ms closer
  to `main` on Linux. With it there was nothing left to gain.
- **Charging the channel for each frame as well as its bytes.** It shortened
  the queue of 4 KB frames, and did nothing for 100-byte ones on macOS.
- **Room for three pieces, or five, in the channel.** Three ran 64 KB pieces at
  0.97x on macOS. Five ran them faster than four, and a small request beside
  them waited longer: 0.70 ms against 0.40 at the 99th percentile on Linux.

## What it does

An Apple M4, 2026-12-31: macOS 27.2.1, and Linux 6.8 in an aarch64 VM on it. One
worker, the bare ASGI application, against `main` at `5920f092`. The unread
clients are half downloads and half WebSockets, and a time is the median of 21.

A further client's 5 MB, beside:

| | macOS | inverted | Linux | inverted |
|---|---|---|---|---|
| nobody | 4.2 ms | 5.3 ms | 6.4 ms | 4.0 ms |
| 2 unread | 4.3 ms | 5.2 ms | 6.2 ms | 4.2 ms |
| 32 unread | 4.2 ms | 5.2 ms | 6.6 ms | 4.1 ms |
| 200 unread | 4.3 ms | 5.2 ms | 6.8 ms | 4.2 ms |

Before, two unread clients on macOS left it with nothing in six seconds. On
Linux the kernel takes up to 4 MB for a client that is not reading, which is
all of the 1.6 MB socket here, so that pair only slowed it, to 10.7 ms. Thirty
stopped it there too.

Beside clients that read about a megabyte a second each:

| | a 300-byte stream, median and p99 | 5 MB |
|---|---|---|
| before, 4 clients, either system | past 5 s | past 5 s |
| macOS, 4 clients | 0.23 and 0.46 ms | 9.6 ms |
| macOS, 16 clients | 0.27 and 0.98 ms | 6.0 ms |
| Linux, 4 clients | 0.52 and 0.68 ms | 13.0 ms |
| Linux, 16 clients | 0.51 and 0.95 ms | 12.5 ms |

uvicorn 0.52.4 served the same 5 MB beside 16 slow clients on macOS in 2.2 ms.

Streams that are read, 1 MB each, three rounds of `wrk`:

| Connections | macOS, 4 KB pieces | 64 KB | Linux, 4 KB | 64 KB |
|---|---|---|---|---|
| 1 | 1.04x | 1.01x | 0.99x | 1.03x |
| 4 | 0.99x | 1.00x | 0.98x | 0.98x |
| 16 | 1.10x | 1.03x | 1.18x | 1.05x |
| 64 | 1.33x | 1.13x | 1.48x | 1.35x |

## What it costs

**A small request beside fast streams waits longer when the pieces are large,
and much less when they are small.** Median and 99th percentile in
milliseconds, beside sixteen streams:

| Pieces | macOS, before | after | Linux, before | after |
|---|---|---|---|---|
| 64 KB | 0.21, 0.34 | 0.27, 0.39 | 0.21, 0.38 | 0.25, 0.39 |
| 4 KB | 0.24, 0.35 | 0.40, 0.53 | 0.25, 0.40 | 0.33, 0.47 |
| 1,000 bytes | 0.45, 0.80 | 0.41, 0.59 | 0.66, 0.87 | 0.45, 0.63 |
| 100 bytes | 2.07, 2.87 | 0.44, 0.68 | 2.49, 3.54 | 0.47, 0.79 |

The bodies are 1 MB in the first two rows and 50 KB in the others. The line set
before the work was a 99th percentile no worse than before, and the first two
rows miss it.

**A send costs a little more.** The three checks show in the smallest pieces:
50 KB in pieces of 100 bytes runs at 0.96x on one connection and 0.88x on
sixteen on macOS, and 0.97x and 0.93x on Linux.

**Memory.** An unread stream or socket now has its 64 KB window parked in the
loop, as it was always meant to, and 200 of them took 40 MB. Before, the limit
that starved everyone also kept that to 9 MB.
