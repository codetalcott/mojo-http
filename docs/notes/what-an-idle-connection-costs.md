# What an idle connection costs — 2026-12-30

> A design note from the engineering record. SPEC C29 is its row, and C17
> the rule for a buffer grown past the ordinary.

A connection used to be given three 4 KiB buffers at its accept and keep
them until it closed: one to receive into, one a read lands in first, one
to encode a response into. A server with 10,000 keep-alive connections
between requests held 100 MB for them, and used a few at a time.

## The change

- **Staging** is one buffer for the loop. Each read into it is over before
  the next begins.
- **The receive and encoding buffers are lent** from a list the loop keeps
  (`SpareBuffers`, `m0_server/server.mojo`). A connection takes a receive
  buffer before a read of a request's head, and gives it back when it
  starts to wait: after a read that found nothing, once its last buffered
  request is answered, when its stream's head has landed, and at its
  close. A response takes an encoding buffer and gives it back once sent.
- **What stays is what is still owed.** A partial head keeps its buffer, and
  so does a request pipelined behind the one being answered. One
  comparison decides, `request_end` against the buffer's length
  (`_settle_recv`).

The list is last in, first out, so a busy loop works in the few buffers it
used last. It keeps 1 MiB, frees a buffer grown past 64 KiB, and frees one
smaller than a read: a stream's frame is sized to its text, and lending
that for a read would only grow it again.

## Measured

KiB a connection, 10,000 connections, the growth of the server's resident
pages (`smaps_rollup`) over the same server warmed up with none:

| m0serve on Linux | before | after |
|---|---:|---:|
| connected, nothing sent | 6.10 | 0.00 |
| idle after one request | 10.11 | 0.00 |
| the same, all 10,000 requests sent before one answer is read | 10.11 | 0.06 |
| a quiet SSE hold | 8.20 | 0.16 |
| an idle TLS connection | 19.75 | 13.63 |

The TLS row is flare's `conn_memory.py`, which holds connections that send
nothing. In the same container it read flare 0.14.1 at 0.24 and 0.28 KiB
plain and 43.5 over TLS. It refuses to report the new build's plain
figure, because the server did not grow.

**Growth is not the whole cost.** The loop's tables are built at startup,
at the size `--max-connections` asks for: 0.74 KiB a connection for
m0serve and 0.86 for `apps/hello`, 0.76 and 0.92 before. The kernel's
socket memory is counted in neither.

**Throughput.** `apps/hello` and bare WSGI at 16 and 256 connections, on
macOS and Linux, 0.993x to 1.012x of the build before in every cell but
one: hello at 16 connections on Linux read 0.987x over 20 rounds, where a
second copy of the old build read 0.988x. Django read 0.99x to 1.04x.

Apple M4, macOS 27.2, and a colima VM on it (Linux, aarch64), CPython 3.13,
Mojo 1.3.0. No x86-64 run: there, on 2026-12-14, the build before read
12.13 KiB for a connection that had sent nothing.

## Two things that looked like results and were not

- **The first reading was exactly zero**, which `VmRSS` can say for a
  while when it is not so: the kernel updates that counter in batches.
  `smaps_rollup` walks the page tables, and agreed.
- **0.986x to 0.990x in three rate cells** of the first set, six rounds
  each. Repeated with a second copy of the old build in the rotation, the
  two bare WSGI cells read 1.001x, and hello's second copy read what the
  new build did.
