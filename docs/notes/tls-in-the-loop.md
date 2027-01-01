# TLS in the loop — 2026-12-14

> A design note from the engineering record.

How m0serve and the Mojo host terminate TLS themselves (SPEC H1-H11;
DECISIONS D75-D79): OpenSSL opened at run time, an `SSL` on each connection's socket, driven by the
event loop on its own thread, and one context built before the bind and
the fork so every worker resumes every other's sessions. Before it the
answer was a proxy in front, gunicorn's; this note says what changed it,
how the layer is built, what was measured and where, and what it does not
do.

## Why the server, and not a proxy

The first application to ask is the owner's own, served on a private
network to one person's devices, with no proxy in front and none wanted:
a proxy is a second process to run, configure and restart for a server
that has nothing else for it to do. The owner's position is that m0's key
features be at least as good as [flare](https://github.com/ehsanmok/flare)'s,
which terminates TLS itself. A spike answered whether m0 could, before
any of it was lifted: four questions, registered with their pass lines
before the first run, on rented boxes and locally. Its verdicts, and the
numbers below, are the spike's code at `39258d1b`, a patch on `main`
`970d0237` that was never pushed; the lift changed where the context is
built and the TLS 1.2 suite list, and has not been measured on a rented
box itself.

- **Correct.** Every smoke run over TLS passed on kqueue and epoll,
  through a converter that ran the poe smokes' own probes over TLS.
- **Throughput against flare, keep-alive** (`tls_plaintext`, one core
  each, wrk on two others): 1.111x flare's requests per second, interval
  1.046 to 1.177, the median of ten interleaved rounds' paired ratios,
  with less server CPU per request (11.01 against 12.28 ms per 1,000) and
  a lower p99 (0.92 against 1.06 ms).
- **Handshakes against flare** (`tls_handshake`, a connection per
  request): 1.030x, interval 1.018 to 1.035, with session resumption on;
  m0 resumed 832,690 of 836,212 handshakes (99.6%). Without resumption m0
  served 0.347x flare, which resumed: the gap is resumption, and a full
  handshake cost m0 1.136 ms of server CPU against flare's 1.250 and
  nginx's 1.287 (`openssl s_time -new`, ten seconds each).
- **Memory**, 10,000 idle TLS connections: 33.41 KiB each, flare 53.00,
  nginx 21.74.
- **Against nginx terminating in front of m0**, m0 served 2.16x to 2.81x
  nginx-in-front's requests per second in every round of the keep-alive
  workload, at about a quarter of its CPU per request (18.85 against
  72.39 ms per 1,000).

The rented boxes: Linode g6-dedicated-4, Debian 12, kernel 6.1.0-56,
us-east; the handshake and keep-alive lines above from an AMD EPYC 7642 on
2026-12-14 19:24-20:22Z, the nginx figures from an EPYC 7713 the same day
17:41-18:51Z. flare v0.13.1, wrk d40fce9, nginx 1.25.3, OpenSSL 3.6.4,
Mojo 1.2.0. Every server negotiated TLS 1.3, `TLS_AES_256_GCM_SHA384` and
X25519, pinned so a handshake row measured servers rather than key
exchange. On Debian's own OpenSSL 3.0.22 m0 ran about 6% slower than on
3.6.4, on both workloads.

## The shape

An `SSL` on each connection's descriptor, in the accept state, read-ahead
on (`m0_server/loop/tls.mojo`). Every read and write the loop makes of a
client goes through `conn_recv` and `conn_send`, which are the plain calls
for a slot with no `SSL` and OpenSSL's otherwise, raising the same
`SysError` either way: an `SSL_ERROR_WANT_*` is `would_block()`, so every
call site keeps the meaning it has for a socket. `poe fork-lint` refuses a
raw socket call elsewhere in the loop (SPEC H9). The handshake runs inside
the first `SSL_read`.

Three things a socket does not do, each found by a smoke failing:

- **Bytes no event announces.** A read that fills the caller's buffer may
  leave plaintext, or a whole record read ahead, inside the `SSL`, and
  neither kqueue nor epoll reports it. Such a slot is owed a read, which
  the pass dispatches after its events while the slot's reads are armed,
  and a pass with owed reads does not block. With the dispatch removed,
  the large-request and half-close probes failed on macOS. The inverted
  driver (`M0_INVERTED=1`) does not wait at all: it runs a pass when the
  backend's descriptor is readable, which an owed read never makes it, so
  `run_pass_once` comes back for owed reads itself (`OWED_READ_PASSES`),
  and the flush that finishes the application's responses runs a pass
  after them, since a response re-arms reads on a connection whose next
  request may already be inside the `SSL`. Each needs the other: four
  2 KiB requests pipelined to an ASGI application waited for the 1 Hz
  tick, a second or two every round, until both were in, and with either
  one removed the gateway smoke's echo arm takes 9.8 s where it takes
  hundredths of one. A body one record and a few bytes long also waited,
  in one round of six. A slot owed a read,
  closed and given to a new connection in the same pass is dropped from
  the owed list rather than read for its successor.
- **The peer's end.** Read-ahead consumes the FIN, so no `EV_EOF` or
  `EPOLLRDHUP` reports it; `peer_eof` comes from the TLS layer instead.
  `SSL_OP_IGNORE_UNEXPECTED_EOF` reads a FIN without close_notify as an
  end, as a socket's is, so a half-closed request is answered as in plain
  HTTP (SPEC A12). Found on epoll.
- **The close.** `detach` calls `SSL_shutdown` before the descriptor
  closes, whatever the handshake's state: OpenSSL refuses it during a
  handshake itself, and a flag guarding it skipped the close_notify after a
  request that arrived with its client's end. The lingering close after a
  `413` (A27) half-closes the socket and reads on, so its close_notify
  goes first: after `SHUT_WR` the socket takes nothing, and the client
  read a bare FIN.

A peer that stops inside its ClientHello, or sends nothing, is closed at
the header deadline with no byte written: the deadline's `408` goes through
`conn_send`, and an `SSL` with no finished handshake writes nothing. The
same check against a plain server reads the `408`, so it can fail. A peer
that completes its handshake and stops inside its head reads the `408`,
then close_notify.
`idle_timeout_probe.py` runs every phase over TLS in `smoke-tls` too: the
idle and send deadlines, a slow reader served whole, and a WebSocket's
close linger, each through the `SSL`.

A static file is read with `pread` and written through the `SSL`:
`sendfile` would put it on the wire in the clear. A request in plain HTTP
to the TLS port is answered in plain HTTP, a `400` that says to use
`https://`, written past the `SSL` before the close: OpenSSL names that
mistake (`SSL_R_HTTP_REQUEST`), and alone it closes with nothing a person
can read (SPEC H6).

Two other shapes were weighed. Memory BIOs add two copies per record and
remove no system call; they would be the shape only for running
handshakes on pool threads, where the socket and the TLS state would live
on different threads. Kernel TLS (`SSL_OP_ENABLE_KTLS`, read-ahead off)
passed every smoke on epoll with Debian's OpenSSL 3.0.18, sends offloaded
on every connection, but served 166-176k requests per second in the colima
VM where the `SSL` on the socket served 192-205k (`wrk -t1 -c64 -d10s`, one
loop, 2026-12-14; rough, not a verdict), and it did not send files with
`SSL_sendfile`, its reason to exist. It is not built (D78).

## One context, before the fork

The entry point builds the `SSL_CTX` once, before its refusal list, the
bind and the fork (`m0_server/tls_context.mojo`), and `ServerConfig.tls`
carries its address to every loop: forked workers and loop threads hold
the same context, and a ticket one worker issued resumes on any other
(SPEC H5). Measured before the lift, with Python's `ssl` over the same
OpenSSL calls, under the key OpenSSL draws with the context: two forked children on two ports, 40 resumption
attempts across them, a context built in the parent resumed 40 of 40 and
one built in each child 0 of 40, under TLS 1.3 and 1.2, on macOS (uv's
Python 3.14.7, OpenSSL 3.5.7) and in Debian 12 (Python 3.13.11, OpenSSL
3.0.18), 2026-12-14. Sharing the key needs no ticket callback; turning it
over does (below). `smoke-tls` holds it on the server itself: under `--workers 2` every reconnect resumes, on
whichever worker accept sharing gives it.

The random generator must not come with the context. OpenSSL 3 reseeds
its own after a fork, and `smoke-tls` checks rather than trusts it: two
connections held open at once, each a hand-written TLS 1.2 ClientHello,
reach the two workers, and a worker that kept its parent's generator would
repeat its sibling's ServerHello random. Forty randoms over twenty rounds
must all differ. The check was shown to fail against a server that
repeats one random.

Tickets are stateless and on by default; there is no server session cache.
`M0_TLS_RESUME=0` issues none, the knob the gate's negative arm turns. A
restart draws new keys. `--spawn-workers` re-executes the binary for each worker, so each
builds its own context and key, and a ticket resumes only where it was
issued: `smoke-tls` requires a reconnect to resume exactly when its
ticket's issuer serves it, a check that fails against `--workers 2`, where
a ticket crosses.

## The ticket key turns over

A ticket is the session, sealed. Whoever holds the key that sealed it opens
it, and under TLS 1.2 that is enough to read the traffic the session
carried, recorded or still to come, whatever key exchange began it. So BCP
195 (RFC 9325 §3.4) has ticket keys changed regularly and the old ones
destroyed. OpenSSL's own key is drawn with the context and lives as long as
it does, which is as long as the server.

Since 2026-12-15 the server answers OpenSSL's ticket callback with keys of
its own (SPEC H11, D79; `m0_server/tls_tickets.mojo`). A key seals for an
epoch of twelve hours, opens for the next, and is then overwritten. Clients
are told to keep a ticket 7200 s (OpenSSL's default, read off the tickets of
3.6.4 and 3.0.18), so every ticket is opened for as long as it is good. One
shown in the epoch after its own is answered with a fresh one, which the
gate sees on TLS 1.2, where a resumed client is sent a ticket for no other
reason.

**The answer to a ticket that opens decides whether the client gets
another.** Told `1`, OpenSSL resumes the session and sends nothing; told
`2`, it sends a new ticket as well. Under the key it draws itself it
renews every TLS 1.3 ticket, and a callback takes that over with the key.
The first cut answered `1` for a ticket of the current epoch. A TLS 1.3
client is to use a ticket once, and a server to issue one with every
connection (RFC 9846 §C.4), so such a client resumed, had nothing to show
next time, and made a full handshake: `wrk` opening a connection per
request resumed 64,767 of 129,830 handshakes, where the spike, on
OpenSSL's own key, had resumed 334,807 of 335,513 (Debian 12 aarch64 in
colima, OpenSSL 3.6.4, 2026-12-15). Python's `ssl`, the gate's client,
offers the old session again, so every reconnect there had resumed. A
TLS 1.3 ticket that opens is now always a `2`, and the gate compares the
ticket a resumed client holds with the one it showed.

**One record, in a page shared across the fork.** The plan was a key each
process works out for itself, from the epoch and a secret copied to it at
the fork, and the first cut did that, hashing the secret forward at every
turn so that a process could not go back. The supervisor was the hole. It
serves no handshake, so it never turned, and it has to keep the secret it
forks replacements with: every key of the server's life could be derived
from its memory. An idle worker is the same hole for as long as it idles.
With the two keys in a shared page there is nothing to derive and nothing
to copy. Whoever serves the first ticket of an epoch draws the new key from
OpenSSL's generator, over the old one, for all; a test forks a worker, has
it turn the record twice, and searches the parent's for the key it forked
with. And a key read from the page says nothing of the next one.

**The lock is the time it was taken.** Workers are killed, and one killed
between taking a plain lock and giving it back would stop every handshake
of its siblings. A loop that finds the record held gives up after 2 ms: it
seals no ticket, or does not open the one it was shown, and the handshake
goes on in full. A lock held for a second has lost its holder, and whoever
finds it takes it and draws both keys again, since the holder may have died
in the middle of a turn. It may also only have been stopped, and go on
writing where it left off beside the taker. The key then in the page can be
part one draw and part the other: random bytes still, and a ticket sealed
while it changed does not open, which is one more full handshake. Giving
back a lock that was taken away changes nothing. A callback that always declines was checked to
cost nothing but the resumption: requests over TLS 1.3 and 1.2 were each
answered, with no ticket, by OpenSSL 3.6.4 on macOS and 3.0.18 in Debian 12
(2026-12-15).

The gates set the epoch to 2 s (`M0_TLS_TICKET_EPOCH_S`, a knob and not a
flag, which can only shorten it): tickets younger than an epoch resume on either worker and either
loop, and those older than two resume nowhere.

What it leaves:

- **A server nobody connects to keeps its last keys** until somebody does:
  the turn is made inside a handshake, not by a timer.
- **The epoch is the host's monotonic clock's**, which on some systems
  stands still while the machine sleeps.
- **Two epochs of tickets are open to a thief at any time**, about a day's.
  Turning over bounds what one theft is worth; it does not undo it.
- **The page is ordinary memory**: it is not locked against swap or kept
  out of a core file, and a key written to either is not overwritten there.

## The library

libssl is opened with `dlopen` at run time, as libzstd, libsqlite3 and
libpq are, under the same rules: one struct holds the handle and the
entry points, each entry point private behind a method, one handle per
process published by compare-and-swap and never closed, `RTLD_LOCAL`
(`m0_server/c/openssl.mojo`). libcrypto's entry points (`ERR_*`, `X509_*`)
resolve through the libssl handle, whose dependents `dlsym` searches, so
one library is named: `M0_LIBSSL`, or the search path (Homebrew's or
MacPorts' `openssl@3` on macOS, then Homebrew's `openssl@4`, never a bare
name there; the system's `libssl.so.3` on Linux). OpenSSL 3.0 is the
floor, and an older library is refused naming its version (`check_floor`,
tested with 1.1.1's number: no runner carries a 1.1 libssl to open).
Nothing links it, and `smoke-tls` reads `bin/m0serve`'s link line to hold
that.

OpenSSL 4 entered the search path on 2026-12-22 (SPEC H13), once
`brew install openssl` had come to install `openssl@4` and a Mac with
only that one was refused. It comes after every OpenSSL 3, so a Mac with
both opens 3, which every other gate runs on. Before it entered, the
TLS gates ran against Homebrew's 4.1.0 with `M0_LIBSSL` naming it (an
M4, macOS 27.2, Mojo 1.3.0, at 8e7e1c7d): all 46 entry points
resolved, `test_tls` passed 16 of 16 and `test_tls_tickets` 11 of 11,
`smoke-tls`, `smoke-host-tls` and `smoke-tls-gateway` passed, and the
floor, suites, order and renegotiation rules of `sabotage-tls` were each
caught on it. With the floor gone a TLS 1.1 ClientHello drew
`handshake_failure` there rather than `protocol_version`: 4.1.0 still
builds TLS 1.0 and 1.1, so the floor arm keeps its bite. The
apple-silicon job keeps the claim: it installs `openssl@4` and runs
`smoke-tls` whole against it (`smoke-tls-openssl4`). Not measured:
OpenSSL 4 on Linux, where the search path does not name it, 4.0.x, and
throughput.

A Python application's own `ssl` beside it may or may not be a second
OpenSSL. uv's Python carries its own, built into `_ssl`, and neither it
nor Debian's exports an OpenSSL symbol from libpython (`nm -D`), so with
`RTLD_LOCAL` keeping the server's out of the global scope each resolves
its own. An interpreter whose `_ssl` links the system's `libssl.so.3`
shares the server's instead: the dynamic linker reuses a library already
loaded under its soname, `RTLD_LOCAL` or not. That is the official
`python` image's (in `python:3.13-bookworm`, opening the server's libssl
and then importing `ssl` leaves one libssl and one libcrypto mapped,
measured 2026-12-14), and the two then share OpenSSL's per-thread error
queue. `SSL_get_error` reads the queue before the call's result, so an
error the application's `ssl` left on the loop's thread turned a client's
close_notify (`SSL_ERROR_ZERO_RETURN`) into `SSL_ERROR_SSL`, on OpenSSL
3.0.18 and 3.6.4 alike (a C probe, 2026-12-14): the end was lost, and a
client waiting for the server's own close_notify waited, or was reset.
A would-block met the same misreading and survived it only by accident,
the failure being raised with the socket's EAGAIN. Every read, write and
shutdown in `loop/tls.mojo` starts with the queue cleared, as nginx's
do; a unit test finishes a handshake, plants a stray error behind the
client's close_notify, and reads the end. `smoke-tls-gateway` has a view fetch the server itself over
HTTPS with Python's `ssl`, under two workers.

## What a client is offered

TLS 1.2 and 1.3 (SPEC H7). TLS 1.2's suites are six, ECDHE key exchange
with AES-GCM or ChaCha20-Poly1305, in the server's order; TLS 1.3's are
OpenSSL's. OpenSSL's default TLS 1.2 list offers CBC suites, and leaves
the client's order, which `testssl.sh` 3.2.5 reported as its only LOW
findings against the spike (grade A+ with a certificate from a local CA;
SSLv2, SSLv3, TLS 1.0 and 1.1 not offered; Heartbleed, ROBOT and client
renegotiation clean). The list and the order clear both. The system's
OpenSSL configuration applies first (`OPENSSL_CONF`, or the distribution's
`openssl.cnf`) and the server's floor, list and order then override it:
`smoke-tls` runs the suites check under a configuration that allows TLS 1.0
at security level 0, because under OpenSSL 3's defaults the floor removed
went unnoticed, the default security level refusing TLS 1.1 by itself.

The security level is the configuration's, never the server's, so the
system's OpenSSL decides the weakest certificate key the server loads.
Homebrew's 3.6.4 and 4.1.0 default to level 2, which refuses an RSA key
under 2048 bits or an EC key under 224: on 2026-12-22, on an M4,
`m0serve --doctor` refused an RSA-1024 pair with 78 (`ee key too
small`) on both, and loaded it under a configuration saying
`CipherString = DEFAULT@SECLEVEL=1`. A Linux distribution's build or
`openssl.cnf` may set another level; none was measured. A level set in
the context would override the suites check's level 0 and hide a floor
removed, as the default did, and level 3 turns session tickets off
(SPEC H5).

OpenSSL's `ee key too small` names neither the level nor the size it
wants, and the refusal's fix spoke of PEM files and passphrases. Since
2026-12-22 the loader reads the level off the context
(`SSL_CTX_get_security_level`) and names it with the smallest RSA and EC
keys it takes, from `SSL_CTX_set_security_level(3)`, the same in 3.6 and
4.1: `has a key too small for this OpenSSL's security level 2, which
needs at least 2048 bits for an RSA key or 224 for an EC key`, and
level 3 under a configuration that sets it.

Since 2026-12-23 the other two refusals of the level are named as well. A
CA certificate's key too small (`ca key too small`) is said to be the
CA's, with the same sizes. A digest too weak in a signature (`ca md too
weak`, which OpenSSL raises for the server's own certificate too) is said
to be the certificate's or a CA's, by whether the context already held a
certificate when the load failed, with the weakest digest the level takes:
SHA-224 at levels 1 and 2, then SHA-256, SHA-384 and SHA-512, each
measured against an OpenSSL 3.6.3 built from source, on an M4. The man
page says level 1 forbids SHA-1 signatures, but not every OpenSSL asks:
the check is in the source of every 3.0 and 3.4 release looked at (3.0.22
and 3.4.8 the last), and gone from 3.5.8, 3.6.4, 4.0.2 and 4.1.0, where a
SHA-1 chain loads (measured on 3.6.4 and 4.1.0) and is the client's to
refuse. The server does not make up the difference. So the unit test
insists on the refusal below 3.5 only, and another puts the error in
OpenSSL's queue by hand, which holds the words on any library.

`testssl.sh` 3.2.5 was run against the lifted server on 2026-12-15
(`bin/m0serve` at `20f344c0`, two workers, OpenSSL 3.6.4, an M4, a
certificate from a local CA): grade A+, nothing HIGH or CRITICAL, and
neither of the spike's two LOW findings. What it still lists is not the
server's TLS: the application's missing security headers and HSTS, and a
CAA record `localhost` cannot have. Since 2026-12-23 it is a pre-release
gate, `poe testssl` (SPEC H14), against a self-signed certificate, which
adds one HIGH that is the certificate's: it names no CRL or OCSP. What
holds the floor, the list and the order on every pull request is
`smoke-tls`.

A protocol suite was tried once beside it, on 2026-12-23: 140 of
tlsfuzzer's scripts (`51aad6e9`) against `bin/m0serve` at `f807d00a` and,
with the same suites and options, OpenSSL's own `s_server`, both on
OpenSSL 3.6.4 on an M4. The server answered every script and none stopped
it. In 41 the script's first plain handshake needs something the server
refuses, mostly RSA or DHE key exchange or CBC, so they say nothing here.
One difference was the loop's: after a fatal alert it closes at once, so a
client still sending gets a reset where `s_server` ends with a FIN. The
alert stayed readable in every case tried, and waiting for such a client
would hold its slot, so the close stands. It is not a gate: most of what
it checks is OpenSSL's.

## Renegotiation and key updates

A TLS 1.2 client may ask to renegotiate, a whole handshake again on a
connection already open, which costs the server a handshake's work at the
client's word. The context sets `SSL_OP_NO_RENEGOTIATION`, and the client
is sent a `no_renegotiation` alert; OpenSSL's client gives up there with a
fatal alert of its own, and the loop closes the connection (SPEC H12).
OpenSSL refuses a client's renegotiation without the option, so a gate on
its defaults could not fail: measured on 2026-12-21 on an M4 with `openssl
s_server` and `s_client` 3.6.4 and 4.1.0, a client's renegotiation was
refused by default and accepted under a configuration saying `Options =
ClientRenegotiation`, and on 4.1.0 refused under that configuration with
the option set after it, the order the server sets it in. So `smoke-tls`
asks under that configuration, beside the suites check, and `sabotage-tls`
drops the option to see the smoke name the second ServerHello. The
sabotage runs on a Mac; on every runner the client first makes a context
of its own in the server's libssl under the same configuration, which must
come out with `SSL_OP_ALLOW_CLIENT_RENEGOTIATION` set, so an OpenSSL that
ignored the line would fail the arm rather than pass it on its default
(CI's Linux leg opened OpenSSL 3.5.5 on 2026-12-21). Until then the option
was set and nothing checked it.

TLS 1.3 has no renegotiation; either side may send a KeyUpdate, and one
asking for an answer must be answered before the receiver's next
application data (RFC 9846 §4.7.3). OpenSSL does this inside `SSL_read`
and `SSL_write`: the KeyUpdate is read in the loop's read, and the answer
goes out ahead of the next response. It did not go out from the read: a
KeyUpdate sent alone, with no request behind it, was not answered within
2 s (OpenSSL 3.6.4), nothing being due. No line of the server's own
decides any of that, so no sabotage arm breaks it; what `smoke-tls` holds
is that the loop's reads and writes carry the records, a KeyUpdate in the
same write of the client's as the request behind it, before two pipelined
requests, and before an 8 MiB static file written in chunks. Python's
`ssl` asks for neither a renegotiation nor a key update, so the smoke's
client is the server's own libssl, which the doctor names, driven through
`ctypes` over memory BIOs.

## Refusals

A configuration that cannot be served is refused before the bind and the
fork, by `m0_wsgi.checks`' one list, so `--doctor` reports the same with
the same exit (SPEC H4). One half of the pair is a usage error. An
expired certificate, one not yet valid, an unreadable file, a key that is
not the certificate's (OpenSSL finds that as it loads the key), a key
encrypted with a passphrase, a key too small for the security level or a
digest too weak for it (above), and an OpenSSL that cannot be opened are each 78, naming the
file, the date, the key sizes the level needs or the paths tried. The spike loaded
its context in each worker after the fork: an unreadable key printed the
banner, forked, and exited 78, while `--doctor` exited 0 for the same
arguments.

An encrypted key hung the server until 2026-12-21. OpenSSL asks the
context for a PEM file's passphrase, and its own answer reads one from
the controlling terminal and waits: started by hand, m0serve and its
`--doctor` sat at `Enter PEM pass phrase:` before the bind, and under
`--spawn-workers` every worker would have asked. Started with no
terminal, as CI starts everything, the read failed at once and the load
was refused as an unreadable key, so no gate saw it; a review found it.
The context now answers the question itself, with no passphrase, and
notes that it was asked so the refusal can say why. There is no flag for
a passphrase: no application has asked for an encrypted key at rest, and
the refusal says how to write one decrypted. `smoke-doctor` runs the
server and the doctor on a pseudo-terminal (`scripts/tty_run.py`), and
either one waiting there for 60 s fails it.

## The Mojo host

The host runs the same event loop, so a Mojo application's TLS is the
context and nothing else (SPEC H10, 2026-12-15). `serve` loads the pair
once (`load_host_tls`), ahead of the doctor, the refusal list, the bind,
the fork and the threads, and puts the context in the `ServerConfig` every
loop is given. `M0_THREADS` is the shape the gateway had not shown: N
loops in one process, one `SSL_CTX` between them, set up before the first
loop starts and not changed after. Sessions resume across the two loops as
they do across two forked workers, and a context loaded per loop or per
worker is caught by `smoke-host-tls` as resumption lost.

Two things differ from m0serve. Half a pair is 78 rather than a usage
error, because the host gives everything it read and will not serve one
code, whether a flag or a variable brought it. And the host has a base URL
(`config.base_url`, for an application that prints or builds absolute
links), which its command line turns to `https` when the pair is whole;
`M0_BASE_URL` still outranks it. `AppConfig()` alone says `http`, pair or
no pair: an application that hands it to a `Server` of its own serves plain
HTTP, and a first cut that read the scheme off the environment had such an
application print an `https` address nothing answered on.

## What it does not do

- **Handshakes run on the loop's thread.** A full handshake is a
  private-key operation, 1.136 ms of server CPU on the rented box above
  with RSA-2048, so a burst of new clients that do not resume delays every
  connection on the loop by that much each. Resumption is the remedy for
  returning clients; an ECDSA certificate signs faster.
- **One certificate**, and a new one takes a restart (D76). No SNI, no
  mutual TLS, no OCSP stapling (SPEC H2). ALPN came with HTTP/2 (SPEC H15).
- **No kernel TLS** (D78).
- **`SSL_read` returning `SSL_ERROR_WANT_WRITE`** waits for the next read
  event rather than for the socket to drain. OpenSSL's TLS 1.3 server
  writes a NewSessionTicket inside the read that takes the client's
  Finished, so with tickets on a read can need to write. It needs the
  socket's send buffer full at that moment, and it holds at most the
  server's flight, a few KiB, which the client has already read: a TLS 1.3
  client sends Finished only after the server's. TLS 1.2's tickets go out
  inside the handshake, before the server's Finished. Not provoked in the
  spike or since; a connection that met it would wait for its client's
  next bytes, or the idle timeout, and the loop would not spin.
- **A 10,000-connection TLS ramp outlasts the header deadline.** m0
  answers a connection that sends no request within 10 s with a 408; on
  the rented box a 10,000-connection TLS ramp took about 12 s, so the
  memory figure above was measured on a build with a 60 s deadline. The
  deadline has no setting.
