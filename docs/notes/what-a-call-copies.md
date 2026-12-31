# What a call copies — 2026-12-31

> A design note from the engineering record. It builds on
> [a `mut` argument is not a reference](mut-arguments-and-raw-addresses.md),
> which found the rule as a bug, and corrects one line of
> [the loop's user space](loop-user-space.md).

Building a request and a response cost 333 ns for a bare GET and 1,639 ns
for a browser's, before any application code. Most of a browser's was work
nobody asked for, and part of every request's was Mojo copying small
structs in and out of calls. They now cost 197 and 653 ns.

## The rates

Requests a second against `21b4a416`, the median of five rounds with every
server started afresh, in a Linux aarch64 VM on an Apple M4, Mojo 1.3.0,
`wrk`, 2026-12-30. The range is over the rounds. `main` measured against
itself in the same rounds gave 0.98 to 0.99.

| | bare GET | a browser's request |
|---|---|---|
| `apps/hello`, 16 connections | 1.07x (1.03–1.09), 332k to 356k | 1.40x (1.35–1.44), 210k to 293k |
| `apps/hello`, 256 connections | 1.08x (1.07–1.09), 377k to 406k | not measured |
| m0serve, a 13-byte WSGI application | 1.08x (1.04–1.11) | 1.38x |
| m0serve, a 13-byte ASGI application | 1.01x (1.01–1.02) | 1.07x |

The browser's request has twelve fields, two cookies and a query. Rates on
macOS were not measured; the tests run on both.

- **Bare WSGI is the noisiest row.** `main`'s own two starts differed by up
  to a tenth there. It is faster; the 8 % is not a figure to quote.
- **WSGI's 1.38x is not all these objects'.** On that request the handler
  thread stops parking between requests: 12,000 context switches in four
  seconds, against 49,000 on `main`.

By step, the request and the response together, in ns:

| | bare | two cookies | a query | browser |
|---|---:|---:|---:|---:|
| `main` | 333 | 673 | 904 | 1,639 |
| cookies and the query read on demand | 298 | 391 | 365 | 821 |
| one allocation a header collection, one write for the status line | 251 | 334 | 315 | 765 |
| a header set through the collection's address | 216 | 277 | 269 | 655 |
| the rest by address, or inlined | 197 | 261 | 264 | 653 |

`scripts/probes/bench_http_parts.mojo`, which times each part on a
twelve-header GET, puts the whole at 763 ns on `main` and 610 now, the
medians of twelve alternated runs on the same machine, 2026-12-31.

## Read when asked for

Every request with a `Cookie` filled a `Dict` of its cookies, and every one
with a query a `Dict` of its parameters. A WSGI or ASGI application parses
both itself, so under m0serve nothing ever read them. A Mojo view reads one
or two names.

`RequestCookieJar` and `QueryMap` keep the text now, and a lookup walks it.
What a lookup answers has not changed: the last value of a repeated name,
the split at the first `=`, the decoding, the pairs skipped.
`test_request_cookies.mojo` and `test_uri.mojo` hold those rules.

A view that looks up many names walks the text once for each. For the few
a view reads that is less than one `Dict` cost to fill, and
`to_dict()` is there for one that wants them all.

**`req.uri.queries` is no longer a `Dict`.** `in`, `[]`, `get` and `len`
are as they were. Iterating it takes `req.uri.queries.to_dict().items()`.

A target that opens with `/` skips the search for a scheme and an authority
it cannot have, with or without a query (`URI.of_target`). Before, a `?` or
a `%` sent the request through the whole parser. `test_uri.mojo` holds the
two to the same answer.

## One allocation

A `Headers` kept its bytes in one list and an index of offsets in another,
so every request and every response allocated and freed twice. The two share
an allocation now: names and values grow from its start, and a 16-byte
entry a header from its end, down to meet them.

The entries sit past the list's length, in its spare capacity, so nothing
may grow that list but `_room`, which moves both ends.
`test_random_edits_leave_what_a_dict_would_hold` sets, overwrites, removes
and copies at random and compares with a `Dict` after each.

An overwrite reuses the old value's place when the new one fits.

## Copies, and four ways out

Mojo passes a struct of 256 bytes or less by value, and stores it back
after the call when the argument is `mut`, `self` included. A `Headers` is
under that, so each of a browser's twelve fields copied the collection in
and out to add one entry. Taking the parsed head out of its slot with
`Optional.take()` copied it four times.

What removed them:

1. **A static method on the address.** `Headers._set_at` takes a
   `MutPointer[Self, _]`, and `_set_bytes` is an inlined line that calls it.
2. **`@always_inline`**, where a function has one or two callers. There is
   no call left to copy for.
3. **More than 256 bytes.** The event-loop backends are three words, and a
   request crosses about ten calls that hand one on. Each carries 257 bytes
   nothing reads (`BY_ADDRESS`), so it goes by address. There is one
   backend a loop, so the bytes cost nothing.
4. **`swap` with an empty `Optional`**, in place of `take()`.

Each is for a call made at least once a request. Elsewhere the copy is not
worth the odd shape.

## What did not help

- **Comparing header names sixteen bytes at a time:** no gain.
- **Splitting the lookup of an unknown name** into an inlined presence test
  and a call: within 6 ns.
- **Aligning the entries to 16 bytes:** no difference.

## What is not explained

In `bench_http_parts.mojo` about one start in four takes 540 ns for the parse
in place of 375, for the life of the process. `main` takes 450 in nearly
every one. It does not follow the alignment of the entries, and a smaller
probe of the parse alone does not show it. The rates above are over fresh
server starts, so they include it if servers have it: the slowest round of
a browser's request was 1.35x.
