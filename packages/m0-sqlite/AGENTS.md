# m0-sqlite: rules for changing this package

SQLite bindings over libsqlite3, opened at run time. The repository's
`CLAUDE.md` still applies; this page adds what is specific to this package,
and `packages/m0-postgres/AGENTS.md` holds the three loader rules it took
from there. The third has a second half that was found here (one image,
below). m0-postgres has since taken the kept handle and not the refusal: a
second libpq is pinned beside the first (SPEC O24).

`m0-sqlite` imports nothing else here and, since 2026-09-25, links
**nothing**: libsqlite3 is opened with `dlopen` at run time (`src/lib.mojo`,
in `m0-postgres`'s shape and under its three rules — handle and pointers in
one struct, every entry point behind a method (all in one table,
`SqliteFns`, which a `Statement` copies whole), the image pinned
`RTLD_NODELETE` so a `Statement`'s copy of the table outlives the
`Connection` that loaded it), from `M0_LIBSQLITE3` or a search path, and
refused below 3.20.0, built without threads, or missing a symbol. So every
test in the package runs under `mojo run` on both platforms, `build-apps`
fails if `datastar_todo`'s binary names the library, and a `-Xlinker
-lsqlite3` anywhere in the tree is a regression (SPEC O17–O18, D49;
docs/notes/sqlite-at-run-time.md). The virtual-table callbacks reach the
table through words stored after the `sqlite3_module` in the buffer SQLite
hands back as `pAux` (`A_LIB`, `V_AUX`; `verify-vtab-layout` holds them).
`Connection` and `Statement` are `Movable` but not `Copyable` on purpose:
copying would duplicate a handle and the second destructor would
double-free. Do not add `Copyable`.

**One libsqlite3 image, the first one opened** (SPEC O23). The first
connection of a process pins its library and keeps that handle open for good
(on macOS the `RTLD_NODELETE` flag alone let a reopen map a fresh copy of
SQLite), and `open_library` refuses any library that is another image,
naming both files. Three rules come with it:

- **A refused library is never pinned, and never called after its handle
  goes.** `SqliteLib.__init__` asks a library everything — version, thread
  safety — BEFORE the first branch that can raise, then pins. On a raising
  path the handle closes as the branch begins, and unpinned, the library
  unloads with it: a call through its table from inside an error message is
  a call into unmapped memory. A test that builds a table straight from a
  handle keeps the handle's last mention after its last call (`_ = handle`).
- **Every handle is `RTLD_LOCAL`** (`_open_flags`, `_pin_flags`).
  `OwnedDLHandle`'s default is global, and an image in the global scope
  captures the internal calls of any libsqlite3 loaded after it: on
  Ubuntu's build the second copy then answers "no such vfs" to every open.
- **The package cannot see a copy it did not open.** CPython's `sqlite3`
  carries its own SQLite in the interpreters uv installs, so a Mojo mount on
  m0-sqlite beside a Python application on the stdlib backend is two copies
  in one process: sound only while they never open the same database file.
  Do not write "one SQLite per process" anywhere without that sentence.

`test/test_one_image.mojo` is a process of its own for this: a process is
held to its first library, so a test that needs a particular one cannot
share a process with tests that opened another. A test that sets
`M0_LIBSQLITE3` puts the old value back; it never unsets it. On macOS the
second image those tests need, and the library the loader can drop, is
Homebrew's SQLite. A Mac without it is told which arms did not run; under
`CI` the same tests FAIL (`_unexercised`), and the macOS jobs that run them
(`unit-gates`, and the nightly canary) install the library themselves, so
that arm is never there by luck. A new macOS job that runs `test-sqlite`
needs the same step.

**Scalar functions** (`src/function.mojo`, SPEC O19–O22, D58–D59;
docs/notes/functions-inside-the-query.md) are a type conforming to
`ScalarFunction`, registered per connection with `create_function`. Read
`function.mojo`'s docstring before changing one; the rules that cost the
most:

- **Every registration is `SQLITE_DIRECTONLY`** (D59), so the schema never
  computes with one: refused in a CHECK constraint, a generated column or an
  index at CREATE, in a stored view at use, in a trigger when it fires, in a
  column DEFAULT when an INSERT takes it. The flag does NOT refuse creating
  a view, a trigger or a DEFAULT that names the function, and such a trigger
  fails every write to its table from every program; never write that a
  function "stays out of the database file". Do not add a flag that relaxes
  it without D59's retiring condition.
- **Two version floors, and the second is per function.** 3.31.0 for all;
  3.50.0 for a type whose `deterministic` is False, because before it a
  CHECK constraint naming a non-deterministic function is created and RUN
  (the flag reached only the deterministic branch of `resolve.c`). So a
  fixture is deterministic unless non-determinism is the thing under test,
  or its test does not run on the Linux leg (Ubuntu 24.04 has 3.45.1); a
  function called over a column runs once per row either way. Before
  writing what the flag refuses, run the matrix on an old and a new library:
  both words of it were wrong once.
- **A callback reaches the library through one global word**, because a
  scalar function's user data comes back only through `sqlite3_user_data`,
  itself a library call. The virtual table needs none (`pAux` is handed to
  it); do not "simplify" it toward that shape.
- **`blob` is SQLite's own bytes, valid for the call**: zero-copy is the
  whole reason the feature exists. Never return a `List` there. **And
  `text` refuses a BLOB**, because reading one as text converts it in
  place: a blob the statement computed is reallocated and a span taken
  earlier dangles, and a bound one moves out from under it. An accessor
  that hands out a pointer and one that converts are never both allowed on
  one storage class. A new accessor goes on one side of that line.
- **An empty blob is a blob.** SQLite's pointer for one is NULL and
  `sqlite3_result_blob` answers SQL NULL for a NULL pointer, so `Args.blob`
  never hands that pointer out and `SqliteFns.result_blob` never hands one
  in. Each guard has its own assertion; with one, either hides the other.
- **Arity and determinism are the type's `comptime` members**, so a call
  site cannot disagree with the code that keeps them.
- **`call` takes `mut self`, and is never re-entered.** A function's state
  is its own fields. That is sound only because one instance runs one call
  at a time: on Mojo 1.1 a small instance is copied in and stored back, so
  an inner call's writes would be overwritten, and a large one is passed as
  a pointer taken to be unaliased. Unsound at any size, and reachable with
  the public API (a function holding a `Statement` of its own connection
  that calls it), where it lost state silently. So `_x_scalar` refuses it:
  the instance is boxed beside a busy word (`_Guarded`), set for the length
  of `call` and cleared after it, a raise included, and a call that finds
  it set is its statement's error. Do not move the clear inside the `try`,
  and do not hand a function its connection (`Args` carries none). Nothing
  reaches a registered instance by address, either.

**Stamps say what changed; the clock says that something did** (SPEC
O26–O27, D63–D64; docs/notes/a-database-that-remembers-what-changed.md).
`src/stamps.mojo` is SQL and nothing else: two tables and four triggers a
table. Eight rules:

- **`m0_changes` and `m0_stamp` are a contract.** Programs that are not
  Mojo read them, so a column renamed is a break for somebody's Python.
- **The counter is a row, incremented in the trigger.** Do not go back to
  `max(seq) + 1`: it frees a stamp for reuse when the highest tombstone is
  pruned, and makes a table's own clock a scan.
- **The entry is written by `INSERT ... SELECT ... WHERE NOT EXISTS`,
  then an UPDATE.** Not an upsert (a SQLite older than 3.24 could then
  not open the file) and not `INSERT OR IGNORE`: the conflict clause of
  the statement that fires a trigger replaces the trigger's own, so
  `UPDATE OR REPLACE` would replace the entry and `INSERT OR FAIL` would
  fail the write. And the key is named by its column, never `rowid`,
  which a WITHOUT ROWID table lacks and resolves only when a trigger
  fires.
- **`advance` opens no transaction.** A stage calls it inside the one
  that writes its outputs; giving it a transaction of its own would make
  "outputs committed, place lost" possible, which is the one thing the
  table exists to rule out.
- **A stamp never validates anything.** It can be got past: a REPLACE
  without `recursive_triggers` on the writer, a rebuilt table, a connection
  with triggers turned off, blob I/O (the last two run in
  `smoke-table-notes`). So a cache stays keyed on `data_version`. The
  first two are tests in `test_stamps.mojo`, the last two in the smoke; do
  not "fix" one by deleting it. The clock says when to look again. Whether a table can have
  changed is the witness's to say (below), never a stamp's.
- **`stamp_of` can go down** when the tombstone that held it is pruned:
  compared for equality, like the clock.
- **The floor means "below here, no delta is vouched for".**
  `prune_stamps` raises it after forgetting tombstones. `raise_floor`
  raises it when a program saw a write no stamp recorded (O33, D72).
  - Either reaches every program that compares a stamp with it, so every
    client starts over: never lower it.
  - `raise_floor` moves the head too, so a client at the new head is at
    the floor, not below it. A floor set by hand to the old head would
    leave the clients at that head their stale rows.
  - Use `raise_floor_within` when something must land with the raise in
    one transaction; `table_notes` sets its copies so.
- **A delta is whole.** `born` says a client at N lacks a row only when N
  was the head of a snapshot it has all of, so nothing here offers a
  LIMIT, and an application does not add one.

**The witness reads what SQLite wrote** (SPEC O32, D71;
docs/notes/a-witness-for-a-table.md). `src/witness.mojo` answers whether any
page of some tables was written since the last look, from the wal-index
header and the frames' headers, with no SQL. Seven rules:

- **`look` before the read transaction, `settle` after the rendering, and
  `settle` takes what `look` read.**
  - The caller's snapshot, begun after the look, holds at least the
    `mxFrame` the look read. Covering a position read later would cover
    commits the rendering does not hold.
  - That bug is invisible to a writer racing the witness, since the next
    write repairs it. `test_a_commit_the_rendering_does_not_hold_is_looked_at_next`
    injects the commit, and `poe sabotage-witness` reverts the line.
  - Do not let a caller look from inside a read transaction.
- **UNKNOWN is the answer to anything unexpected,** and it is never wrong:
  the caller renders again, as the clock alone would. A new case the
  witness can't read goes to UNKNOWN, never to a guess.
- **Page 1 is UNKNOWN.** Allocation, a free, growth and a schema change all
  write it, so while it is unwritten no page has changed hands and the page
  map holds. Do not drop the check to save remaps: the map would go silently
  wrong.
- **The wal-index is read as walformat.html §2.1 gives it.**
  - Two copies, until they agree; `iVersion` must be 3007000.
  - Native-endian fields, except the salts: they are the WAL header's own
    bytes, compared and never interpreted. Reading them as integers in
    native order made every look UNKNOWN in the probe that found it.
  - The page calls the format the VFS's own, so a header this can't read is
    UNKNOWN.
- **A table is named as SQLite names it, and a map is never empty.**
  - `dbstat` matches names exactly, and SQLite resolves table names without
    regard to case. So each name is looked up in `sqlite_schema` with
    `COLLATE NOCASE`, and the stored name goes to `dbstat`.
  - A name no table answers to, or a table with no pages (a virtual
    table), leaves the witness unmapped, and so UNKNOWN.
  - A map of nothing answers UNCHANGED for every write. `"Notes"` given
    straight to `dbstat` did exactly that, found in review before it
    merged.
  - What a kept rendering carries besides the rows (the stamp head in
    `table_notes`' script) is the caller's to keep current: watch every
    table whose writes it counts.
- **The `-shm` descriptor is never closed.**
  - A POSIX `close()` of any descriptor of a file drops every lock the
    process holds on that file. SQLite takes its WAL locks (each reader's
    mark among them) on `-shm` (howtocorrupt.html §2.2).
  - The handle is moved into an allocation never freed, so no destructor or
    reassignment closes it. That costs one descriptor per witness for the
    life of the process: make one per loop, not per request.
  - It shipped closing it (#712). On Homebrew's SQLite a destroyed witness
    then let another process's TRUNCATE checkpoint run under a live reader.
    Apple's build hid it, and an independent review found it.
  - `test_a_destroyed_witness_leaves_this_processs_locks_alone` can fail only
    on a POSIX-locking build. CI's Linux leg is one, and so is
    `M0_LIBSQLITE3=$(brew --prefix sqlite)/lib/libsqlite3.dylib` by hand.
  - `-wal` takes no lock, and its handle closes as usual.
- **The witness keeps a connection of its own.** It keeps `-wal` and `-shm`
  from being deleted at the last close, and maps the pages (`dbstat`) in its
  own read transaction, begun after the look. Do not drop it for a caller's
  connection: the map's snapshot is then the caller's to get right.

A WAL reset (a finished checkpoint, then a write) is one UNKNOWN each.
Checkpointing every few commits makes a quarter of looks UNKNOWN (the
note's measurement). That is a cost, not a defect.

**Migrations are counted by `user_version`, and the count is read twice**
(`src/migrate.mojo`, SPEC O34). Once before anything, so a file that is up to
date is not locked or written, and again under the write lock, because another
worker may have run the steps while this one waited. Foreign keys are turned
off BEFORE the transaction: SQLite ignores the pragma inside one, and with them
on a rebuilt table's `DROP` deletes the rows that refer to it.

**A `Write` answers no rows** (`src/query.mojo`, SPEC O35). With `RETURNING`, the
first step answers a row and a later one commits, so a save that failed would
look like one that worked. A `Read` runs from a borrowed struct because its
statement is behind an `ArcPointer`; a `Write` could too, and takes `mut self`
so that a reading view can't call it.

**The change clock is `Connection.data_version()`, and there is no commit
hook** (SPEC O25, D60; docs/notes/a-resource-over-a-table.md). The pragma
stands still for the asking connection's own writes, so the connection
that asks is one that does not write: opened read-only beside the writer,
it sees this process's commits like any other's. Do not add a hook to
count own writes; it over-counts four ways, misses `VACUUM`, and cannot be
removed after `close_v2`. `test_change_clock.mojo` pins what moves the
clock and what does not, the truncating checkpoint's move with nothing
behind it included.

**The virtual table's layout guard compares the C header with Mojo's
constants** (`poe verify-vtab-layout`; `poe sabotage-vtab` proves it
can fail). `test/verify_layout.c` asserts every offset `vtab.mojo` hardcodes against
the installed `sqlite3.h` — and until 2026-09 it did so with its own copy
of each number (`offsetof(sqlite3_module, xBestIndex) == 3 * 8`), so a
wrong `M_BESTINDEX` in the Mojo source compiled, passed the gate, and would
have corrupted rows in silence. The question that found it was the one the
handoff asked first: *what does the guard compare?* — not a sabotage, which
would have reported the right answer for the wrong reason. Now
`scripts/vtab_layout.py` extracts every `comptime NAME: Int` from
`vtab.mojo`, compiles the C file with each as `-DM0_NAME=N`, and holds the
two files to one closed set of names in both directions (a constant the C
file asserts must exist in Mojo; a constant Mojo defines must be asserted
or declared Mojo-own). Four offsets that were literals inside
`_x_best_index` (`base + 4`, `base + 5`, `u + 4`, the 32-byte `sqlite3_vtab`
allocation) became constants so the guard could see them, and
`SQLITE_INDEX_CONSTRAINT_EQ`, the one header constant copied by value, is
checked too. `poe sabotage-vtab` moves each of the 28 in turn (the two
allocation sizes to one word, because a larger buffer is legal) and breaks
each closed-set rule, and insists on a failure for every one.

**The package has two globals**, each a `pop.global_alloc` word behind an
`@no_inline` accessor (m0-http's `src/global_slot.mojo` idiom, copied, since
this package imports nothing): `function.mojo`'s published table and
`lib.mojo`'s pinned image. The `@no_inline` is what keeps each to ONE word —
the op is `Pure`, so an inlined copy makes a word of its own — and each is
read back through its readers' accessor as it is written (the function
table before the first registration, the pin before the first connection),
which is what turns a toolchain that broke it into a refusal. Both words
point at a record written once and never freed, each holding the file it
came from so a refusal can name it. `poe sabotage-sqlite-function` reverts
each rule above by exact source lines; after editing an anchored line, run
it and re-point the anchor. Four kinds of rule report SKIPPED on a host
that cannot observe them (no second image, no library the loader can drop,
no build that binds through the global scope, no library older than
3.50.0), so read the last lines of a run, not its count. In CI a run
cannot pass with the first two skipped for want of Homebrew's SQLite:
without it the baseline, `test_one_image.mojo` itself, fails, and the run
exits 1 with those rules still printed SKIPPED.

Six m0-sqlite invariants that look like bugs and are not:

- **`reset` and `finalize` discard their result code.** SQLite returns the
  *previous* evaluation's error there, so raising on it makes recovery after a
  failed `step` impossible and turns cleanup into a second exception.
- **`Connection` has no destructor, and `close()` closes nothing itself.** The
  database closes when the last share of its `OpenDatabase` goes, and each
  `Statement` holds one: Mojo's destroy-at-last-use makes a statement without
  its connection routine.
- **Error text is only trusted when `sqlite3_errcode` corroborates the code.**
  `SQLITE_MISUSE` leaves the connection's last error alone, so its text is
  another statement's.
- **`create_function` never frees the state it was handed, even when the
  registration fails.** `create_function_v2` runs the destructor itself on a
  refusal, so a second free is a double free — and one the allocator does not
  report: the test that holds it keeps its counter's address past a freed
  block's free-list links, which is how its sabotage first went unseen.
- **A function's state is not destroyed by `close()` while a statement of
  that connection is outstanding.** The statement keeps the database open: the
  function answers until the last such statement is finalized, and the
  destructor runs at that finalize.
- **A refused registration is not always told in SQLite's words.**
  `SQLITE_MISUSE` leaves the connection's error state alone, so its message
  is the previous statement's; `_register_function` uses it only when the
  connection's code agrees, as `stmt_errmsg` does. And its `SQLITE_BUSY`
  (a replacement under an active statement) is not the retryable kind.

Performance findings, with numbers, are in
[docs/SQLITE_PERFORMANCE.md](docs/SQLITE_PERFORMANCE.md) — batch writes in a
transaction (46x), `mmap_size` (40% on large random reads), `json_each` for
variable-length `IN` lists, and why `carray()` is unavailable and would not take
a `List[Struct]` anyway.
