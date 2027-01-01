# HTTP/2 in the loop — 2026-12-31

> A design note from the engineering record.

How m0serve speaks HTTP/2 when it is asked to (`--http2`; SPEC A18, A43,
A44, C7, C30, H15; DECISIONS D80): each request takes a slot of the event
loop, as a connection does, and the handler contract, the thread pool, the
ASGI executor and the holds do not know the difference. This note says why
it was built, how, what was measured and where, and what it does not do.

## Why, with a proxy so often in front

A browser opens at most six HTTP/1.1 connections to a site, for all of its
tabs together. A page that holds an event stream open keeps one of them for
as long as it is open, so the seventh such tab waits for its page and never
gets it. This server's reason to exist is pages that hold streams, and
since it terminates TLS itself (D75) a browser can be talking to it with no
proxy between.

Seen in Chromium 160, Firefox 162 and WebKit 27.2 on 2026-12-31 (macOS
27.2, Playwright 1.66.0, TLS): with ten event streams open, a page over
HTTP/2 loads in 2 to 4 ms on the one connection. Over HTTP/1.1 the same
page has six of its ten streams and the next page never loads.
`poe browser-http2` runs both.

Behind a proxy it is not needed: nginx, Caddy, Fly and the cloud load
balancers speak HTTP/2 to the browser and HTTP/1.1 to the application, and
have no limit of six.

## The shape

**A stream takes a slot.** The loop's tables are indexed by slot: the
deadlines, the response being sent, the pool's job, the hold's outbox. A
stream takes one from the same free list a connection does, and has no
descriptor. `slot_fds` holds a stand-in for it, `-2 - slot`, below the -1
that means free. Handed to a system call by mistake it is `EBADF`, and
never somebody's socket. The spike used numbers from 0x80000 up, which is a
descriptor a process may really be given, and which made the epoll
backend's table of timers, a list indexed by descriptor, grow by 10 MB at
the first stream with a heartbeat.

**The functions that own a transition know about streams, and nothing else
does.**

| owner | for a stream |
|---|---|
| `_arm_reads`, `_rearm_reads`, `_stop_reads` | nothing: its connection reads |
| `_await_write` | joins its connection's list of streams that wait for room |
| `conn_send` | takes what the two windows and the connection's buffer allow, as DATA; nothing allowed is "would block" |
| `_finish_response` | the head goes to HPACK and the connection's buffer, the body stays the slot's |
| `_after_send`, `_chunked_stream_ends` | END_STREAM, and the slot is free |
| `_close_slot` | RST_STREAM unless the stream had ended |
| `_complete_one` | its client has left: what the request began is ended, and the slot is free |
| `_close_slot` of a connection | its streams first |

"Would block" is what makes backpressure work unchanged. A response whose
client has stopped reading waits exactly as one behind a full socket does,
its producer's credit unspent, so an unread stream stops its own producer
and nobody else (SPEC A43).

**One write a pass.** Frames collect in the connection's buffer and go out
as the pass ends, or sooner past 64 KiB. Ten responses are one system call.

**A request is built from HPACK's fields** into the parsed head HTTP/1.1's
parser fills, with RFC 9113 §8.2 and §8.3 checked on the way, and enters
`_process_request` like any other.

**Which protocol is settled once.** Under TLS by ALPN (RFC 7301). In
cleartext the first octets of a connection are compared with the preface:
`PRI` is no method anyone sends, so three octets settle it for HTTP/1.1.
Without the flag neither is looked at.

**HPACK is written here**, in `m0_server/h2/hpack.mojo`, and not nghttp2
opened at run time as OpenSSL is. The question was put with pass lines
before the first run. nghttp2 1.71.0 was the reference: 1.4 million header
blocks, a million of them put through damage, decoded alike by both or
refused by both, with every example of RFC 7541 Appendix C reproduced. It
cost 0.56 to 0.65 of nghttp2's time a request (a browser's seventeen fields
decoded and a four-field response encoded, first on a connection and
after, on an Apple M4 and in an aarch64 Linux VM on it, 2026-12-30). Slim
images do not carry nghttp2, so the native one also has nothing to install.
The tables are generated from the RFC's text. The fuzzer is not in this
tree; the rules it held are each held by `test_h2_hpack.mojo` and reverted
one at a time by `poe sabotage-http2`.

## Floods

HTTP/2's own denials of service cost the client less than the server:
opening a stream and resetting it at once (CVE-2023-44487), making the
server do the resetting (CVE-2025-8671), a header block that never ends
(CVE-2024-27316), and settings, pings and empty frames each owed an answer.
A connection has two allowances, one for streams reset by either side and
one for frames that carry nothing, each a thousand at once and a hundred a
second after that. A frame that does something earns one of the second
back. Past either, it is sent `ENHANCE_YOUR_CALM` and closed. A stream
reset while its request is on a thread still counts against the
connection's 128 until the thread is done with it, so resetting does not
buy more work than waiting does.

`h2_flood_probe.py` runs thirteen, each for three seconds from a client
that connects again whenever it is closed on. On the build measured below
the server's memory grew by at most 0.5 MB and a second client was answered
within 2.0 ms throughout.

## What was measured

This build, at `f7dcd808` on 2026-12-31 (Mojo 1.3.0, h2load 1.52.0, a Debian
aarch64 VM on an Apple M4, one worker each, medians of three rounds of
three seconds), as a ratio of requests per second to the server named. The
columns are connections by streams on each, and every ratio is rounded down.

| against | 16x1 | 16x10 | 1x100 | 16x1 TLS | 16x10 TLS | 1x100 TLS |
|---|---|---|---|---|---|---|
| a Mojo hello, to flare 0.14.1's | 0.92 | 0.61 | 0.71 | 0.86 | 0.64 | 0.73 |
| m0serve's WSGI, to Granian 3's | 1.27 | 2.03 | 1.80 | 1.08 | 2.29 | 1.95 |
| m0serve's ASGI, to Granian 3's | 0.93 | 1.09 | 1.15 | 0.85 | 1.13 | 1.09 |

**flare is faster at all six.** The line set beforehand was 0.95. The
frames and HPACK are not where the difference is: a build of the spike that
answered from constants after both ran at 1.04 of flare's rate at 16x10. It
is the request and response objects, which HTTP/1.1 pays for too, where a
read and a write for each request hide them. They were made cheaper on the way
([what a call copies](what-a-call-copies.md)), and over the spike 16x10
went from 0.44 to 0.60.

**HTTP/1.1 is not slower for it.** Against `main` without it, 0.999 at 16
connections and 1.001 at 256, and 1.008 and 1.010 with `--http2` on, where
`main` against itself read 1.001 and 0.992.

**48 of this repository's smokes passed with curl speaking HTTP/2**, on the
spike's build, from a copy of the tree in which a status line is matched by
its code and a WebSocket is asked for over HTTP/1.1.

## What a plain GET does not show

Each of these was found by a probe and is held by `Smoke test HTTP/2`.

- **Streams took the slots kept for requests.** A loop keeps its last
  sixteen for them (SPEC C20) and counted streams alone, while each HTTP/2
  client holding one also takes a slot for its connection. Clients with a
  stream each filled the loop before the limit was reached, and `/health`
  was reset. A connection that holds a stream now
  counts too, and one refused its only stream is closed.
- **An upload that declares no length reached a WSGI application as
  empty.** WSGI reads `CONTENT_LENGTH` octets and HTTP/2 needs none on the
  wire. It is filled in, as it is for a body that came chunked (L25).
- **A client that shuts its sending side is owed its answers.** Where its
  end arrived in the same event as its last bytes, epoll never said so
  again: the read stopped at a short count, before the end. kqueue repeats
  itself, so it passed on macOS.
- **So is the client of a stream, as over HTTP/1.1** (SPEC A45). This cut
  every stream at its client's FIN, which is what HTTP/1.1 did until
  2027-01-01. Now only a subscription ends there. The connection was not
  listened to after the FIN either: it is watched, edge triggered, because a
  client that has gone behind a silent stream is heard by its reset and by
  nothing else. And what a stream can still send is what its client's
  windows held at the FIN, since a WINDOW_UPDATE can no longer come. One that
  ran out waited for good, with its handler thread: a stream has no send
  deadline. It is reset there.
- **Closing with bytes unread resets the connection**, and a reset can
  overtake the GOAWAY in front of it. A connection closed for an error
  lingers, as one refused over HTTP/1.1 does.
- **`Conn.waiting` kept the streams that had been reset** while the
  connection's window was shut, 86 MB of them in one flood.
- **Four cancelled requests stopped the server.** Over HTTP/1.1 nothing
  closes a slot whose request is out on a thread, because its connection is
  what the answer goes out on. A stream is reset, and what its view then
  began was a stream with no slot: its producer was never told, and kept
  its thread. Four of those and `--blocking-threads 4` answered nobody. An
  ASGI application waiting in `receive()` was not told either (SPEC L42).
  Both found on 2027-01-01, when `main`'s L46 was merged in and asked what
  an HTTP/2 client that leaves looks like.
- **Two unread ASGI streams held up every other**, over HTTP/1.1 as well.
  That was fixed first and by itself (SPEC L45;
  [a client that stops reading](a-client-that-stops-reading.md)).

## What it does not do

- **It is off by default.** No application has run on it yet. What turns it
  on is a real application served over it for a while with nothing found.
- **The Mojo host does not have it.** The loop is the same one; its flag,
  its doctor and its gates are a change of their own.
- No WebSocket over HTTP/2 (RFC 8441, SPEC I15): a browser opens an
  HTTP/1.1 connection for one unless the server offers otherwise.
- No server push, and no priorities: they are read and ignored, and a
  connection's streams are served in the order they become ready.
- No `Upgrade: h2c`, which RFC 9113 retired.

## The gates

`Smoke test HTTP/2` and `Smoke test HTTP/2's floods` run on every pull
request, with a client whose framing is the `h2` package's and none of ours.
At pre-release, `poe h2spec` runs h2spec's 147 cases over both transports
against four servers, `poe browser-http2` the three browsers, and
`poe sabotage-http2` reverts each rule and insists a gate notices. h2spec
finds one thing, in cleartext: a client that opens with neither preface gets
HTTP/1.1's `400`, where it looks for a GOAWAY. On a port that speaks both,
that client is taken for an HTTP/1.1 one.
