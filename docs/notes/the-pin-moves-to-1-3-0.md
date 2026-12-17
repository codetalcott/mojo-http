# The pin moves to Mojo 1.3.0 — 2026-12-17

> A design note from the engineering record.

Mojo 1.3.0 (421b1046) and MAX 26.8.0 reached PyPI on 2026-12-17. This is the
record of moving the pin onto them: `mojo==1.3.0`, and `max-core==26.8.0` in
the `max` group. It holds what broke, what a green build would have hidden,
and which of the release's new patterns were tried here and what each
measured. Measurements are on an Apple M4 (macOS 27.2) unless a line says
otherwise; the 1.2.0 side of a comparison is the same file run by 1.2.0.

## Three changes a green build does not show

**`find()` and `rfind()` answer `Optional[Int]`, and the old test still
compiles.** `s.find(x) != -1` compares an `Optional` with an integer, and it
is true whether `x` is there or not; `if not s.rfind(x)` used to be asked of
a number, where -1 is truthy and 0 is not. 270 uses of the two methods were
read one at a time rather than left to the compiler, and each is now `in`, a
bound position (`guard case .some(i) = …`), or a comparison with a position
the test expects.

One of them was a bug before the move. `content_type_for` asked `if not dot`
of the integer, so a file named `html` was served as a page and one named
`.html` as `application/octet-stream`. Called on 1.2.0 and on 1.3.0:

| name | 1.2.0 | 1.3.0 |
|---|---|---|
| `html` | `text/html` | `application/octet-stream` |
| `css` | `text/css` | `application/octet-stream` |
| `.html` | `application/octet-stream` | `text/html` |

`test_a_name_without_an_extension_has_no_type` is the test it lacked.

**A pointer built from address 0 aborts the process**, under every
optimization level and assertion mode. C's NULL is an ordinary answer, and
SQLite gives it for an SQL `NULL` and for an empty blob: the first run of
`test-sqlite` died in `column_text`. Every `unsafe_from_address` in the tree
was read for whether its address can be 0. Only m0-sqlite's could: its
readers now take the address as an `Int` and answer
`Optional[Pointer[...]]` (`buffer_at`), or `""` (`c_text`), and
`test_no_reader_builds_a_pointer_from_sqlites_null` reads one through each.

**`TestSuite` prints its verdicts in lower case**, `pass [`, `fail [` and
`skip [`. The sabotage harnesses read those lines to tell a caught sabotage
from a build that merely broke, and looked for the capitals: every arm
reported MISSED, though the named test had failed. A crash changed too.
`mojo run` now dies of the program's own signal (-5 seen directly, 133
through `uv run`) where it exited 1. The parsers are moved and their fixtures
are captured again from 1.3.0.

## What broke, and what it cost

| class | sites | now |
|---|---|---|
| `RawFileDescriptor` aborts on a negative value and gives no integer back | 370 lines, 44 files | the fork's own `Fd` (`c/fd.mojo`), an integer with a name, where -1 is no descriptor |
| `find` and `rfind` | 270 | above |
| `ExternalFunction[...].type` | 214 | `.T` |
| `OptionalPointer`, `ImmutAnyOrigin`, `Int.MAX`, `_mlir_value` | 14, 7, 11, 8 | `Optional[Pointer[...]]`, `ImmAnyOrigin`, `Int.max`, `_mlir_kgen_pointer_type` |
| a pointer from an address that can be 0 | m0-sqlite's readers | above |
| `pop.global_alloc`'s spelling | 8, in 6 files | keyword arguments, at every word the tree keeps as C's `static` |
| a span's type that names its list, `Span[Byte, origin_of(list)]` | 5 | `type_of(Span(list))` |

`apps/table_notes` is frozen, and changed in one test file alone: its four
searches, and an unused name 1.3.0 warns about.

## `fcntl`, declared as C declares it

A program holds one declaration of each C symbol, and the stdlib now has one
of `fcntl`: `FileDescriptor(copy_borrowed=)` calls it. The fork had another,
padded to nine fixed arguments so that Darwin arm64, which passes a variadic
argument on the stack, would find the third where it looks. A program using
both stopped at `existing function with conflicting signature`.

1.3.0's `external_call` takes `num_fixed_args`, which is what the pad stood
in for. `fcntl`, `shm_open` and, on Linux, `syscall` are declared with it.
The pad is gone, and `poe fork-lint` refuses a call of a variadic C function
that does not say where its fixed arguments end. Each half was broken once:
three fixed arguments for `fcntl` and the program holding both does not
build; three for `shm_open` and `test_the_shared_page_is_its_owners_alone`
fails.

## What the runtime brings into the process

A fourth library, `libLLVMSupport`, joins the three every bundle carries. On
Linux it and its neighbours export the code they were built from: zstd (187
names), liblzma (60), zlib (80), xxHash (49), 952 of Abseil's and 3,260 in
`llvm::`. 1.2.0's three libraries exported none of the first four
and 17 names in `llvm::`. Whatever a binary is linked against is in the
loader's global scope there, which every library opened later is resolved
against first. So the runtime's copy answered for everyone's. macOS binds a
call to the library it was linked to, and has none of this.

It showed in CI as a compressed stream that went out plain. The demo's image
is Debian 12, whose libzstd is 1.5.4: the binding opened it, and the calls
it made inside itself went to LLVM's 1.5.7, which read a context laid out by
the other. Under `m0serve`, in `python:3.11-slim-bookworm` on aarch64, with
the released 1.19.0 wheel against this branch's before the fix:

| in a served application | 1.19.0 | 1.3.0's runtime, as built | its exports hidden |
|---|---|---|---|
| `ctypes.CDLL("libzstd.so.1")`, streaming | works, 1.5.4 | every call fails | works, 1.5.4 |
| `pyzstd` 0.15.9, which carries 1.5.5 | runs 1.5.5 | runs LLVM's 1.5.7 | runs 1.5.5 |
| `zlib`, in `python:3.14-slim-bookworm` | the system's 1.2.13 | LLVM's `1.3.1.zlib-ng` | the system's 1.2.13 |

`zstandard` 0.21.0, `pyarrow`, `lxml`, `xxhash`, `grpcio`, `numba` and `jax`
gave the same answers in all three.

Two changes, each failing without it:

- **The bundler hides them** (SPEC M32). `bundle_artifact.py` marks hidden
  every export in its copies of the runtime that no other bundled file
  imports or defines too: 4,818 names in `m0serve`'s bundle. The loader
  skips a hidden definition for everyone but the file it is in. Modular's
  own C names stay. So do 169 `llvm::` names the runtime's files need of one
  another, which a package exporting the same C++ names could still meet. A
  bundle with MAX in it keeps more (3,453 hidden): MAX loads `libMGPRT` at
  run time, whose 488 imports from these files no table in the bundle shows.
- **The zstd binding opens its library `RTLD_DEEPBIND`** (SPEC I46), so it is
  right in a binary that was never bundled, where the toolchain's copies are
  as built.

`scripts/loader_scope_probe.py --names` lists what a toolchain leaks. When
it prints nothing, the hiding can go.

## What it fixes

**Floats print as the number they are.** 522,729 doubles and 298,847
`Float32`s, printed and read back by CPython: no miss on 1.3.0, where 1.2.0
missed 8,575 and 1,409 of the same values. `float64_rounding_probe.mojo`
exits 0, and the ROADMAP's Known issue is closed.

**The compiler refuses a span its list has left.** `var s = Span(xs);
xs.append(4); print(len(s))` built on 1.2.0 and printed 3; 1.3.0 refuses it
with `use of invalidated interior reference`.

**The toolchain is half the download**: 109 MB of wheels on macOS arm64 from
203, and 114 MB on Linux x86-64 from 223; 320 MB unpacked from 628.

## What it does not

- **The free-threaded `PyObject` header** (modular/modular#5726).
  `free_threaded_module_probe.mojo` passes its three steps on the pinned
  interpreter and crashes before the first under 3.14.7t. SPEC L18's refusal
  stands.
- **The Linux floor.** Read from both architectures' wheels,
  `libAsyncRTRuntimeGlobals.so` still needs `GLIBC_2.35` and
  `libKGENCompilerRTShared.so` `GLIBCXX_3.4.30`.
- **The `mut` copy-back** ([its
  note](mut-arguments-and-raw-addresses.md)): `mut_copyback_matrix.py` reads
  the same verdicts.
- **`List[-1]`** is still a bounds failure, under `mojo run` and built.
- **The runtime grew**, from 2.0 MB to 6.0 MB on Linux aarch64.
  `bundle_artifact.py` walks the dependency graph, so it picked the fourth
  library up with no change; the licence notices name it. One of the four is
  `libAsyncRTRuntimeGlobals.so` on macOS too, where the rest are `.dylib`:
  `smoke-child-publish` copied `*.dylib` and failed to load what it had.
- **The licence** for the bundled runtime reads the same, under the same date
  ([FFI_DISTRIBUTION](../FFI_DISTRIBUTION.md#the-licensing-position)).

## New patterns, tried here

The bar is a significant gain in readability, reliability or speed, shown on
this tree's own code.

**In this move**, because the migration needed them:

- **`guard case .some(i) = … else:` and `if case`**, at the sites that bound
  a position or a nullable pointer. The early return stays on the line that
  can fail, and the name is bound only where it holds a value.
- **`num_fixed_args`** on every variadic C call, above.

**Tried, worth its own change:**

- **An `enum` for a closed set of codes.** `framing.mojo` names seven refusals
  as integers, `REFUSED_*`, and `_refusal` answers each from a chain of `if`s
  that ends in a 500 for a number it does not know. As an `enum` and a
  `match`, a refusal nothing answers does not compile, and the compiler names
  it. On the head path it costs
  nothing that shows: `frame_request_head` on a GET of twelve fields took 585
  ns either way (three runs of each, 584.6-585.0 and 585.0-591.1).
- **An `enum` for an error type.** Eleven error types in the fork are a
  `Variant` of empty structs, each struct with its own text and the wrapper
  with a method per kind. `address.mojo`'s is 161 lines that way and 41 as one
  `enum` with a `message()`; `test_ipv6` and `test_host_flags`, 44 tests, pass
  against it unedited.

**Tried, and left:**

- **An interior origin on a type of our own.** m0-sqlite's readers copy
  because a borrowed column dies at the next `step`
  ([SQLITE_PERFORMANCE](../SQLITE_PERFORMANCE.md)). Typed with
  `origin_of(stmt)._get_owned_interior["cell"]`, 1.3.0 refuses the span after
  `step`, `reset` and `finalize` and still allows it across another read,
  which is the rule the API would need. The name is underscored, and no
  caller has asked for the borrow.
- **The stdlib's `FileDescriptor`**, which owns and must be closed by name.
  The fork's descriptors are owned by a slot or a `Socket`, so it would be a
  second owner beside the first.
- **Several typed `except` clauses.** Where two calls raise different types,
  as in `ListenConfig.listen`, each already has a `try` of its own and
  converts its failure beside the call. Gathered under one `try`, the
  conversions would be as many and further from what raised.
- **`std.net`** has blocking sockets on Modular's branch and not in the
  wheel that shipped.

## Performance

`apps/hello`, the same source but for the migration, built by each
toolchain: six interleaved rounds of `wrk -t2 -c16 -d10s` under `M0_QOS=1`
(`scripts/bench_hello_ab.py`;
`bench/results/hello-mojo130-ab-20261217T193804Z.json`). 1.3.0 answers 1.057x
the requests of 1.2.0 on the same core, 1.050x to 1.064x across the rounds,
and its p50 is 0.94x. The binary is 565 KB from 630, and `m0serve` 2.27 MB
from 2.43; the runtime beside them is 5.8 MB from 1.6 on macOS.

## Verified, and not

On macOS arm64: `build-all`, `check-fork-package`, every `test-*` and
`check-*` of `poe test-all`, with no warning; all the sabotage harnesses that
run there, `sabotage-host` (76 rules), `sabotage-tls` (56), `sabotage-blobs`
(31) and `sabotage-sqlite-function` (29) the largest, with no rule missed;
and every smoke that needs no container.

On Linux aarch64, in a Debian 12 container: the zstd tests, `smoke-wheel`,
`smoke-stream-zstd`, `smoke-parallel-runtime`, `smoke-blobs-image` and
`smoke-scaffold-image`. The rest of the Linux side, the epoll backend and the
variadic `syscall` among it, is CI's: those bodies sit under a Linux-only
`comptime if`, which no macOS build elaborates. Nothing here ran on a GPU;
that a bundle hides no name `libMGPRT` imports is read from the files.
