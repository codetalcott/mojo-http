# The ASGI row meets Granian 3 and uvicorn's new backends — 2026-12-30

> A design note from the engineering record. The benchmark page answered
> "Fastest on bare ASGI?" with a yes measured against uvicorn alone. This
> note measures it against the releases current on 2026-12-30 and corrects
> the page.

On bare ASGI, Granian 3.0.0 serves more requests per second than m0serve's
default, on macOS and on Linux. uvicorn 0.58.0 serves fewer, but with its
optional `zttp` and `zuvloop` it serves more per core. m0serve's one-thread
loop (`M0_INVERTED=1`) is ahead of both per core.

## What was measured

m0serve 1.20.0, Granian 3.0.0 (released 2026-12-29), uvicorn 0.58.0 with
uvloop 0.24.0 and httptools 0.9.0 (what `uvicorn[standard]` installs) or with
zuvloop 0.0.22 and zttp 0.0.37 (which 0.58.0 prefers when they are installed),
and gunicorn 27.0.1. All from PyPI, on CPython 3.14, with Django 6.1.4.

- **macOS:** an Apple M4 (4P + 6E, 16 GB), macOS 27.2, on AC power.
- **Linux:** a container on the same machine, kernel 6.8, aarch64. Servers on
  CPUs 0-3, `wrk` on 4-7.
- `wrk -t2 -c16` with browser headers, one worker each. Every server stays up
  and the rounds are interleaved: three of 3 s on macOS, four of 2 s on Linux.
  Rows are medians. CPU is the process tree's own time.

It is one session on one machine, with no x86-64 run.

## Bare ASGI

`apps/asgi_bare` at `/`:

| arm | macOS rps | cores | per core | Linux rps | cores | per core |
|---|---:|---:|---:|---:|---:|---:|
| m0serve | 135,740 | 1.52 | 89,564 | 112,575 | 1.27 | 88,413 |
| m0serve, `M0_INVERTED=1` | 111,596 | 0.94 | 119,220 | 129,827 | 1.00 | 129,759 |
| Granian, uvloop | 149,155 | 1.76 | 84,604 | 138,127 | 1.50 | 91,521 |
| uvicorn, uvloop + httptools | 75,361 | 0.99 | 75,616 | 73,956 | 1.00 | 74,098 |
| uvicorn, zuvloop + zttp | 108,933 | 0.99 | 109,565 | 105,845 | 1.00 | 106,308 |

The Linux row for uvloop + httptools is from a run a few minutes earlier in the
same container (three rounds of 2 s), where m0serve read 113,944.

- **Granian to m0serve's default:** 1.10x on macOS and 1.23x on Linux in
  requests per second; 0.94x and 1.04x per core.
- **uvicorn with zuvloop + zttp to m0serve's default:** 0.80x and 0.94x in
  requests per second; 1.22x and 1.20x per core.

## The fast-request tail

Eight connections on a fast route while four hold a 200 ms one, three
interleaved rounds. The fast route's p99 in milliseconds:

| ASGI, the slow route awaits | macOS | Linux |
|---|---:|---:|
| m0serve | 0.12 | 0.12 |
| Granian, uvloop | 0.12 | 0.12 |
| uvicorn, uvloop + httptools | 0.18 | 0.19 |
| uvicorn, zuvloop + zttp | 0.10 | 0.10 |

| Django over WSGI, the slow view sleeps, 8 threads | macOS | Linux |
|---|---:|---:|
| m0serve | 1.03 | 2.01 |
| Granian, `--blocking-threads 8` | 1,160 | 1,270 |
| gunicorn, `gthread` | 3.98 | 2.58 |

The Granian figure is at saturation, where its threads compete for the
interpreter. With one blocking thread and no slow view its p99
on macOS was 0.57 ms. At
a fixed 2,000 and 10,000 requests per second, beside the same four slow views,
its p99 on Linux was 0.32 and 1.24 ms, against m0serve's 0.63 and 0.76.

## HTTP/2

The page and SPEC A18 called a proxy "gunicorn's answer" to HTTP/2. gunicorn has
served HTTP/2 itself, in beta, since version 25. Granian and Hypercorn serve
it, and uvicorn does with `--http zttp --http2`. m0serve serves HTTP/1.1 only.
