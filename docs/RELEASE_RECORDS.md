# Release records

How each release's run went: every step of [Releasing](RELEASING.md) as
it went for that release, what each gate found and cost, and the traps met
on the way. Newest first, from `m0` 0.1.0 (2026-09-21), the first release
of both packages together. The rules these runs taught are in Releasing
itself; a release before `m0` 0.1.0 is recorded in the
[changelog](../CHANGELOG.md) alone.

## m0 0.18.0 and m0serve 1.21.0 — 2026-12-31

The fifth train ([Releases](RELEASES.md)), on its Thursday: its gates ran
from 13:42 to 16:31 local and its tags went out at 21:01 and 21:08 local.
`m0 0.18.0`: tag `m0-v0.18.0` at `fcca50b0`, cut beside m0serve 1.21.0. A
minor release: the server it bundles changed throughout, and one change
breaks an application, `req.uri.queries` being a `Dict` no longer. The
Mojo pin is unchanged at 1.3.0. m0serve 1.21.0 carries a security fix: in
every release since 0.12.0 two ASGI clients that stopped reading could
stop every other stream in a process (SPEC L45). It also sheds load on
request (E49), and an idle connection holds no buffer (C29).

- Step 1: `sabotage-m0-wheel` 30 of 30 (1071 s). `sabotage-scaffold` 83 of
  83: the 71 rules outside `image:` (1861 s), then the twelve `image:`
  rules in one `--only image:` run (1712 s), not each alone as Releasing
  asks, the VM's docker disk at 38 % before and after. Before the run,
  every anchor of the harnesses on `sabotage_lib` was applied to the tree
  in memory: 491 rules, none stale.
- Step 3: the local wheel, built on the merge commit, was
  `m0-0.18.0-py3-none-any.whl`, 850,826 bytes (`c15fe6a7…`), its
  `_build_info.json` naming framework 1.21.0, `fcca50b0`, a clean tree,
  mojo 1.3.0 and max-core 26.8.0.
- Step 4: the release pull request (#783) was merged by hand at 16:32
  local, its 20 checks green at its head, and `Tests` passed on the merge
  commit at 17:06. `m0-v0.18.0` went out first, on the owner's word. `build`
  printed `m0 0.18.0, cut from fcca50b0…` and `Tests passed on fcca50b0…`.
  The owner approved `pypi-m0`, and the wheel reached the index at 21:05
  local. The wheel the job uploaded, the local wheel and the file on the
  index share one SHA-256 (`c15fe6a7…`). Steps 5 and 6 ran against it
  before `v1.21.0` was pushed.
- Step 5 on macOS arm64: `uvx --refresh-package m0 m0 new probe` pinned
  `m0==0.18.0` and `mojo==1.3.0`, and `uv.lock` named the wheel from
  pypi.org with its SHA-256. `uv sync` took 1 s, the toolchain cached, the
  first build 13 s and `smoke.sh` 3 s, with no warning. `m0 test` (6 of 6)
  passed, and every `m0 doctor` check passed, reading framework 1.21.0 and
  `fcca50b0`. `m0 image` built in 33 s, colima started for it: 108.1 MB,
  7.42 MB of it the app, `libsqlite3-0` installed and no interpreter.
- Step 6: 8 blocks passed against the published package (37 s, beside step
  5's build). `uvx m0 --version` read `m0 0.18.0`, and `uvx --from
  m0serve==1.21.0 m0serve --version` read `m0serve 1.21.0`.
- m0serve 1.21.0: `v1.21.0` at `fcca50b0`. The Release run built the
  three wheels, inspected them, consumed each on a machine that did not
  build it, published the GitHub release, and uploaded after the owner's
  approval, at 21:13 local. The floors did not move (`macosx_13_0_arm64`,
  `manylinux_2_35` on both Linux arches). Each file on the index has the
  SHA-256 the release's `SHA256SUMS.txt` names, and the macOS one, run from
  the index, served a WSGI application. The site deployed from `fcca50b0`
  after it (`deploy`, `deploy-demo` and `deploy-blobs` green). The 1.21.0
  milestone closed after #668 (m0 1.0.0's contract) moved to 1.22.0, and
  1.23.0 opened for Thursday 2027-01-28.
- The pre-release run, for the record: the quiet stage first and alone
  (13:42–14:26), then the rest in three worktrees of the release branch at
  once, then the container gates, all at nice 0. The times after the quiet
  stage are therefore longer than a gate's own, and not comparable with
  1.20.0's. `probe-pool-fairness` (35 s) kept job order, and both arms with
  a rule off showed the fault; `probe-pool` (893 s) held the pooled p99 at
  0.2 ms at slow 0, 1 and 2, where the loop alone read 0.1, 406.0 and
  410.7 ms; both pool A/Bs read "no difference" (113 s each); the benches
  (`layer-split` 433 s, `asgi-wrk` 147 s, `asgi` 34 s, Linux 654 s) left
  their artifacts in 1065a2b2; `stress-asgi` 30 of 30 in both modes
  (196 s). `test-all` passed 2,076 tests (1279 s). `stress-pool` held 20 of
  20 rounds and 40 of 40 holds in all three wake modes (201 s), `autobahn`
  held its baseline (199 s), `testssl` graded A+ with every finding in its
  baseline (107 s), `probe-mojo-image` read 12,000 kB idle and 12,008 kB
  with 100 connections held, its drain taking 0.7 s, `sabotage-mojo-image`
  caught 12 of 12 (531 s), `sabotage-host` 77 of 77 (`--skip parallel`
  2352 s, `--only parallel` 24 s), and the other sabotages every rule
  (`notes-login` 15, `blobs` 31, `outbox-cap` 4, `differential` 9).
  `test-postgres-server`, `fuzz-request-long` and `soak-apps` passed. The
  soaks were not re-run: `poe milestones` counts 1.19.0's as current for
  this release and stale at 1.22.0, so both run before the next train.
- **`sabotage-tls` first caught 69 of 70.** The rule "the owed read" makes
  the loop forget what OpenSSL read ahead, and `smoke-tls` passed anyway:
  its 4 MiB upload stalled 6 times in 15 on the broken build. The smoke now
  also sends a 12,000-byte body in one TLS record, which stalled 15 of 15
  there and 0 of 60 on the real one (f980a2f4). A second fault was the
  harness's: a rule that broke `m0-wsgi` left the package broken for the
  rule after it (e31b0b0e). Run again whole, in three parts, it caught 70
  of 70.
- **All five of `bench-linux-conclusions`' rows hold**, the two that
  printed INVERTS at 1.20.0 among them: WSGI against Granian 2.8 in
  requests per second, 1.09 on macOS and 1.36 on Linux, and the ASGI
  default against uvloop per core, 1.06 and 1.00.
- **`check-docs` refused the `layer-split` artifact as two minors old** on
  the bump alone, so it was recorded again. It was rendered with
  `--accept-drift`: m0serve's rows had risen 12 to 25 % since 1.19.0 while
  Granian's moved less than 2 %.
- **`browser-svg-sandbox` failed twice, and why is not known.** Both times
  Chromium and Firefox passed, and WebKit 27.2 then drew no frame of a
  blank page in half a second, before any server was involved. The nine
  runs since have passed. A busy machine, a sleeping display, a first
  launch and a pause of 37 minutes were each tried, and none brought it
  back. The other four browser gates passed (5–8 s).

## m0 0.17.0 and m0serve 1.20.0 — 2026-12-18

The fourth train ([Releases](RELEASES.md)), due Thursday 2026-12-17 and
run a day late: its gates ran from 22:54 on 2026-12-17 to 02:14 local on
2026-12-18, and its tags went out at 10:46 and 10:50 local. `m0 0.17.0`:
tag `m0-v0.17.0` at `84bcb541`, cut beside m0serve 1.20.0. A minor
release because the pin moved: an application built with it builds on
Mojo 1.3.0 and `max-core` 26.8.0 and on no other (D39), and the host it
bundles serves TLS with `--tls-cert` and `--tls-key` (SPEC H10). `--template
live`, the old name of `--template producer`, is gone. m0serve terminates
TLS in its own loop (SPEC H1–H11), and on Linux keeps the Mojo 1.3.0
runtime's zstd and zlib out of the application (SPEC M32, I46). The release
branch was first prepared on Mojo 1.2.0. The owner moved the release onto
1.3.0 before its tag, so the pin (#756) merged first, the branch was
rebuilt on it, and every gate below ran on 1.3.0.

- Step 1: `sabotage-m0-wheel` 30 of 30 (855 s). `sabotage-scaffold` 83 of
  83: the 71 rules outside `image:` in one run (1461 s), then the twelve
  `image:` rules together in one `--only image:` run (465 s), not each
  alone as this page asks, with a builder prune and `fstrim -a` before
  and after it. The VM's docker disk read 44 GB free (24 % used) before,
  between and after, and none was MISSED. Before the run, every anchor of
  the harnesses on `sabotage_lib` was applied to the tree in memory: 448
  rules, none stale.
- Step 3: the local wheel, built on the merge commit, was
  `m0-0.17.0-py3-none-any.whl`, 835,434 bytes (`cf05a09a…`), its
  `_build_info.json` naming framework 1.20.0, `84bcb541`, a clean tree,
  mojo 1.3.0 and max-core 26.8.0; a scaffold from it pinned `mojo==1.3.0`
  and `m0==0.17.0`.
- Step 4: the release pull request (#757), carrying the `automerge`
  label, merged itself once its 19 checks were green: 18 `Tests` jobs and
  `check-docs`. The merge commit's tree is the tested head's.
- The tags went out one at a time at `84bcb541`, each on the owner's word.
  `m0-v0.17.0` first: `build` printed `m0 0.17.0, cut from 84bcb541…` and
  `Tests passed on 5b81fb57` (the pull request head it merges). The owner
  approved `pypi-m0`, and the wheel reached the index at 10:47 local. The
  wheel the job uploaded, the local wheel and the file on the index share
  one SHA-256 (`cf05a09a…`). Steps 5 and 6 ran against it before
  `v1.20.0` was pushed.
- Step 5 on macOS arm64: `uvx --refresh-package m0 m0 new probe` pinned
  `m0==0.17.0` and `mojo==1.3.0`, and `uv.lock` named both from pypi.org.
  Its `uv sync` came from the cache, the first build took 12 s and
  `smoke.sh` 3 s, with no warning. `m0 test` (6 of 6) passed, and every
  `m0 doctor` check passed, reading framework 1.20.0 and `84bcb541`. `m0
  image` built in 27 s, colima started for it: 108.1 MB, 7.49 MB of it the
  app, `libsqlite3-0` installed and no interpreter. The builder's `uv sync
  --frozen` installed `m0==0.17.0` and `mojo-compiler==1.3.0` from the
  index. The app is 4.1 MB larger than 1.19.0's: the Mojo 1.3.0 runtime
  grew from 2.0 MB to 6.0 MB ([the pin's note](notes/the-pin-moves-to-1-3-0.md)).
- Step 6: 8 blocks passed against the published package (32 s). `uvx m0
  --version` read `m0 0.17.0`, and `uvx --from m0serve==1.20.0 m0serve
  --version` read `m0serve 1.20.0`.
- m0serve 1.20.0: `v1.20.0` at `84bcb541`. The Release run built the
  three wheels, inspected them, consumed each on a machine that did not
  build it, published the GitHub release, and uploaded after the owner's
  approval, at 10:54 local. The floors did not move (`macosx_13_0_arm64`,
  `manylinux_2_35` on both Linux arches). Each file on the index has the
  SHA-256 the release's `SHA256SUMS.txt` names, and the site deployed
  from `84bcb541` after it (`deploy`, `deploy-demo` and `deploy-blobs`
  green). The 1.20.0 milestone closed with nothing left in it, and 1.22.0
  opened for Thursday 2027-01-14.
- The pre-release run, for the record: every gate in this page, from a
  release worktree with its own venv, on the bumped tree, at nice 0, the
  quiet stage first and alone, with `mediaanalysisd` stopped for it and
  resumed after. `probe-pool-fairness` (32 s) kept job order, its
  barrier-off arm convoying and its keep-off arm starving; `probe-pool`
  (896 s) held the pooled p99 at 0.2 ms at slow 0, 1 and 2, where the
  loop alone read 0.1, 405.9 and 405.6 ms; the benches (`mojo-mount` 133
  s, `host-modes` 459 s, `asgi-wrk` 147 s, `asgi` 34 s, the mixed workload
  under free-threaded CPython against Granian 2.8.10, 1150 s) left nine
  artifacts, rendered in 7586dc49; `stress-asgi` 30 of 30 in both modes
  (196 s). Then `test-all` (812 s): 2,020 tests in 133 suites, none
  failing. `stress-pool` held 20 of 20 rounds and 40 of 40 holds in all
  three wake modes (132 s), `autobahn` held its baseline (40 s),
  `probe-mojo-image` read 11,984 kB idle and 13,316 kB with 100
  connections held, its drain taking 0.1 s, `sabotage-mojo-image` caught
  12 of 12, `sabotage-host` caught 77 of 77 (`--skip parallel` 2039 s,
  `--only parallel` 23 s with `max-core` 26.8.0 installed), `sabotage-tls`
  56 of 56 (1155 s), and the other sabotages caught every rule
  (`notes-login` 15, `blobs` 31, `outbox-cap` 4, `differential` 9).
  `test-postgres-server` passed. No pool A/B: the pool's records and its
  park path changed only in the descriptor's type (`Fd` for the stdlib's
  `RawFileDescriptor`), and `mojo_pool.mojo` in the refusal of a pool
  whose threads cannot all start (E46). The soaks were not re-run: `poe
  milestones` counts 1.19.0's as current.
- **The first attempt died with the session that started it.** Launched
  at 17:42 on 2026-12-17 as background tasks of an agent's session, it was
  killed at 17:45 when that session ended, inside `test-all`; the
  worktree was clean afterwards. The whole run
  was started again at 22:54 as one driver in a session of its own, and
  [Releasing](RELEASING.md) now says to start it that way.
- **`bench-linux-conclusions` (670 s) held three of five.** Two printed
  INVERTS: WSGI against Granian at one worker and one blocking thread in
  requests per second, 0.98 on macOS and 1.27 on Linux, and the ASGI
  default against uvloop per core, 1.05 on macOS and 0.96 on Linux. The
  pages call both rows level. The comparators held their 2026-12-08
  figures in the container (Granian 262k and then 264k requests per
  second, uvloop 88.7k and then 89.8k), while every m0serve arm rose 8–17
  %. BENCHMARKS' Linux sentences were moved to this run's figures.
- **The browser gates no longer borrow Playwright**, 1.19.0's trap: they
  pin 1.66.0 in `scripts/browser-requirements.txt` and launch through
  `probelib.launch_browser` (9efd6026). All five passed (4–19 s).
- **`ld` warns on every macOS link** that `build-ffi` and `build-serve`
  make: an object file "was built for newer 'macOS' version (27.2)" than
  the 13.0 being linked. It predates the pin, in main's CI on 2026-12-09
  and after #756 alike. The wheel's floor is `macosx_13_0_arm64`, and no
  gate runs a binary on a macOS older than the one that built it.

## m0 0.16.0 and m0serve 1.19.0 — 2026-12-08

The third train ([Releases](RELEASES.md)), due Thursday 2026-12-03 and run
five days late: its gates ran from 16:14 to 19:14 local on 2026-12-08.
The owner moved #668 (m0 1.0.0's contract) to 1.20.0 and chose `m0
0.16.0` for this train. `m0 0.16.0`: tag `m0-v0.16.0` at `885f7446`, cut
beside m0serve 1.19.0. A minor release, and most of this one:
`v.live`, `v.tool`, API-key sign-in, `Draft[T]`, `m0 check`, and
m0-sqlite's migrations, prepared statements, `TableWitness` and
`raise_floor`. Two changes break an application: the fork's package is
`m0_server`, renamed from `lightbug_http`, and `--template live` is
`--template producer`. m0serve's own code changed only in the fork's
name. The Mojo pin is unchanged at 1.2.0.

- Step 1: `sabotage-m0-wheel` 30 of 30 (922 s). `sabotage-scaffold` 83 of
  83: the 71 rules outside `image:` in one run (1508 s), then each of the
  twelve `image:` rules alone (72–131 s), a builder prune and an `fstrim
  -v /var/lib/docker` between them. One fewer than 1.18.0's 84: `m0 docs`
  left with its rule (cddafc62). No expectation was stale. Before the
  run, every anchor of the harnesses on `sabotage_lib` was applied to the
  tree in memory: 389 rules, none stale.
- Step 3: the local wheel, built on the merge commit, was
  `m0-0.16.0-py3-none-any.whl`, 805,352 bytes (`4ce639f1…`), its
  `_build_info.json` naming framework 1.19.0, `885f7446`, a clean tree,
  mojo 1.2.0 and max-core 26.7.0; a scaffold from it pinned `mojo==1.2.0`
  and `m0==0.16.0`.
- Step 4: the release pull request (#736) was merged by the `automerge`
  label, applied when it opened, once its 19 checks were green.
- The tags went out together at `885f7446` at 21:39 local, `m0-v0.16.0`
  first, on the owner's word. `build` printed `m0 0.16.0, cut from
  885f7446…` and `Tests passed on fbc8f6d3` (the pull request head it
  merges), green at the first attempt. While `publish-pypi` waited, `gh
  api …/jobs/ID/logs` refused the log for its terminal escapes until given
  `--allow-escape-sequences`. Its wheel artifact, the local wheel and the
  file on the index share one SHA-256 (`4ce639f1…`). Both uploads waited
  for the owner, who approved `pypi-m0` before `pypi`. They reached the
  index at 21:43 and 21:44 local.
- Step 5 on macOS arm64: `uvx --refresh-package m0 m0 new probe` pinned
  `m0==0.16.0`, and `uv.lock` named it from pypi.org. The scaffold, its
  `uv sync`, the first build and `smoke.sh` took 18 s together, with no
  warning. `m0 test` (6 of 6) passed, and every `m0 doctor` check passed,
  reading framework 1.19.0 and `885f7446`. `m0 image` built in 38 s with
  colima already up: 104.0 MB, 3.37 MB of it the app, `libsqlite3-0`
  installed and no interpreter. The builder's `uv sync --frozen`
  installed `m0==0.16.0` and `mojo-compiler==1.2.0` from the index.
- Step 6: 8 blocks passed against the published package (33 s). `uvx m0
  --version` read `m0 0.16.0`, and `uvx --from m0serve==1.19.0 m0serve
  --version` read `m0serve 1.19.0`.
- m0serve 1.19.0: `v1.19.0` at `885f7446`. The Release run built the
  three wheels, inspected them, consumed each on a machine that did not
  build it, published the GitHub release, and uploaded after the owner's
  approval. The floors did not move (`macosx_13_0_arm64`,
  `manylinux_2_35` on both Linux arches). Each file on the index has the
  SHA-256 the release's `SHA256SUMS.txt` names, and the site deployed
  after it (`deploy`, `deploy-demo` and `deploy-blobs` green). The
  1.19.0 milestone closed with nothing left in it, and 1.21.0 opened for
  Thursday 2026-12-31.
- The pre-release run, for the record: every gate in this page, from a
  release worktree with its own venv, on the bumped tree, at nice 0, the
  quiet stage first and alone. `probe-pool-fairness` (35 s) kept job
  order, its barrier-off arm convoying and its keep-off arm starving;
  `probe-pool` (889 s) held the pooled p99 at 0.3, 0.4 and 0.2 ms at slow
  0, 1 and 2; `stress-asgi` 30 of 30 in both modes (193 s). `stress-pool`
  held 20 of 20 rounds and 40 of 40 holds in all three wake modes (135
  s), `autobahn` held its baseline (44 s), `probe-mojo-image` read 10.9 MB
  idle and 11.9 MB at 100 connections with its drain exiting 0 in 0.1 s,
  `sabotage-mojo-image` caught 12 of 12, `sabotage-host` caught 77 of 77
  (`--skip parallel` 2068 s, `--only parallel` 23 s with `max-core`
  installed), and the other sabotages caught every rule
  (`notes-login` 15, `blobs` 31, `outbox-cap` 4, `differential` 9). No
  pool A/B: the pool's code changed only in the fork's name.
- **`check-docs` refused the bump** until the layer split was
  re-recorded: its artifact was from 1.17.0, two minors behind. It was
  re-recorded in the quiet stage (491 s, three rounds, bodies
  byte-identical). Every other bench kind was one minor behind, within
  the rule.
- **`bench-linux-conclusions` (657 s) held four of five.** The fifth,
  WSGI against Granian at one worker and one blocking thread in requests
  per second, printed INVERTS: 0.98 on macOS, 1.09 on Linux. It is the
  row the pages call a tie, and its two figures fall either side of 1.0.
  BENCHMARKS' Linux sentence was moved to this run's figure.
- **Four browser gates failed on Playwright 1.65.3**, the version `--with
  playwright` resolved to. Its headless shell is build 1255, as 1.65.2's
  was. `datastar-form`, `notes-login` and `svg-sandbox` lost the browser
  ("Target page, context or browser has been closed"), and `blobs` failed
  its assertion (no slot took a polygon clip-path). Each task body, run
  verbatim with `--with playwright==1.64.1` (shell 1248) under `uv run
  --no-sync`, passed against the same tree. The tasks still borrow
  Playwright unpinned. A first attempt at the pinned bodies outside `uv
  run` failed on `mojo: command not found`. `browser-table-notes` passed
  on 1.65.3.
- **Both soaks were re-run**, three minors behind at 1.16.0
  ([Real applications](REAL_APP_VALIDATION.md), `bench/soak/2026-12-08/`):
  238,607 responses verified across the server's six rows and 3,421,686
  across unotes' two, every one byte for byte, none failing. The first
  transcripts row, served at the default keep-alive cap of 1000, verified
  40,486 with no failure and was refused by the driver: since 6e83bee5 a
  run whose bursts never cross the cap fails. The 2026-11-02 scripts this
  pass copied never set one. Every row was re-run at
  `--max-keepalive-requests 100`, the captures re-recorded first.
  `setup_textshelf.sh` lost its relative `WHEEL` to a `cd` behind a pipe
  that hid the failure. The wheel was installed by hand before textshelf's
  rows, and the script now resolves the path first. unotes needed the
  changelog's one-line rename in two files and nothing else.
- **`uv lock` rewrote the lock's `revision` to 3.** The local uv is
  0.12.5. It was set back to 5 by hand, and `uv lock --check` passed.

## m0 0.15.0 and m0serve 1.18.0 — 2026-11-19

The second train ([Releases](RELEASES.md)), due Thursday 2026-11-19: its
gates ran from 00:26 that morning and its tags went out at 05:13 local.
`m0 0.15.0`: tag `m0-v0.15.0` at `bf930926`, cut beside m0serve 1.18.0. A
minor release because `m0` bundles the host #658 changed (SPEC E43: a Mojo
host application takes `--max-connections` and `M0_MAX_CONNECTIONS`, and a
full loop says why it refused), the move of every notice to stderr, and the
pool's tables #657 changed (SPEC C26). The Mojo pin is unchanged at 1.2.0.

- Step 1: `sabotage-m0-wheel` 26 of 26 (659 s). `sabotage-scaffold` 84 of
  84: the 72 rules outside `image:` in one run (1513 s), then each of the
  twelve `image:` rules alone (74–138 s), a builder prune and an `fstrim -v
  /var/lib/docker` between them. No expectation was stale. Before the run,
  every anchor of the fourteen harnesses on `sabotage_lib` was applied to
  the tree in memory: 341 rules, none stale.
- Step 3: the local wheel, built on the merge commit, was
  `m0-0.15.0-py3-none-any.whl`, 775,340 bytes, its `_build_info.json`
  naming framework 1.18.0, `bf930926`, a clean tree, mojo 1.2.0 and
  max-core 26.7.0; a scaffold from it pinned `mojo==1.2.0` and
  `m0==0.15.0`.
- Step 4: the release pull request (#707) was merged by the `automerge`
  label, 19 checks green; the label went on after `Tests` had completed,
  so `postgres-macos` was re-run to fire it. `build` read the pull request
  head's run (`c2ecd032`), printed `m0 0.15.0, cut from bf930926…` and was
  green at the first attempt. Its wheel artifact, the local wheel and the
  file on the index share one SHA-256 (`18059c92…`).
- The tags went out together at `bf930926`, `m0-v0.15.0` first, on the
  owner's word. Both uploads waited for the owner, who approved `pypi-m0`
  before `pypi`; they reached the index at 09:52 and 09:53 local.
- Step 5 on macOS arm64: `uvx --refresh-package m0 m0 new probe` pinned
  `m0==0.15.0`, and `uv.lock` named it from pypi.org. The scaffold, its
  `uv sync`, the first build and `smoke.sh` took 19 s together, with no
  warning; `m0 test` (6 of 6) passed, and every `m0 doctor` check passed,
  `scaffold` saying the files match m0 0.15.0. `m0 image` built in 67 s,
  colima started for it: 103.8 MB, 3.13 MB of it the app, `libsqlite3-0`
  installed and no interpreter. The builder's `uv sync --frozen` installed
  `m0==0.15.0` and `mojo-compiler==1.2.0` from the index.
- Step 6: 8 blocks passed against the published package (34 s). `uvx m0
  --version` read `m0 0.15.0`, and `uvx --from m0serve==1.18.0 m0serve
  --version` read `m0serve 1.18.0`.
- m0serve 1.18.0: `v1.18.0` at `bf930926`. The Release run built the
  three wheels, inspected them, consumed each on a machine that did not
  build it, published the GitHub release, and uploaded after the owner's
  approval. The floors did not move (`macosx_13_0_arm64`,
  `manylinux_2_35` on both Linux arches). Each file on the index has the
  SHA-256 the release's `SHA256SUMS.txt` names, and the site deployed
  after it (`deploy`, `deploy-demo` and `deploy-blobs` green).
- The pre-release run, for the record: every gate in this page, from a
  release worktree with its own venv, on the bumped tree, 00:26–05:08
  local, the quiet stage first. `probe-pool-fairness` (32 s) kept job
  order, its barrier-off arm convoying and its keep-off arm starving;
  `probe-pool` (898 s) held the pooled p99 at 0.2 ms at slow 0, 1 and 2;
  `bench-linux-conclusions` (656 s) held all five conclusions;
  `stress-asgi` 30 of 30 in both modes (193 s). `stress-pool` held 20 of
  20 rounds and 40 of 40 holds in all three wake modes, `autobahn` held
  its baseline with section 7 resumed once after the route's dropped
  connect, `probe-mojo-image` read 10.8 MB idle and 12.1 MB at 100
  connections, `sabotage-host` caught 73 of 73 (`--skip parallel` 2053 s,
  `--only parallel` 21 s with `max-core` installed), and the other
  sabotages caught every rule. No soak (both at 1.16.0, lag 2, within the
  rule) and no pool A/B (neither the strides nor the park's look changed).
- **The detached stages ran at nice 5.** Five macOS bench kinds were two
  minors old and were re-recorded. `render_bench_docs --check` refused
  two of them as drift: host-modes' `workers=N search` rows at -14 %
  (3.42 cores where 1.16.0 had 3.96) and the mixed workload's
  `--workers 4` rows at -30 %, -31 % and -14 %, all three rounds alike,
  with every one-process row and every comparator flat. An interleaved
  A/B of v1.16.0, v1.17.0 and HEAD binaries on the Django `--workers 4`
  arm, run in the foreground, cleared the code: 84.5k, 84.9k and 86.5k rps
  on the GIL interpreter, 83.1k, 83.6k and 84.4k on free-threaded 3.14t.
  The stages had been started in the background from zsh, whose
  `BG_NICE` option runs every `&` job at nice 5; the foreground was at 0.
  Interleaved 0 5 5 0 on HEAD, host-modes' `workers=N search` read 107.7k,
  91.6k, 91.6k and 107.4k rps (3.97, 3.43, 3.43 and 3.97 cores) and the
  Django arm 88.4k, 61.0k, 61.1k and 88.2k; one process of four threads,
  and every one-process row, did not move. Every kind was re-recorded at
  nice 0 and read on its history, and [Releasing](RELEASING.md) now
  names the trap. The other quiet-stage gates had also run at nice 5 and
  passed their bounds there: the pool probes serve one process, and the
  Linux bench compares arms that shared one VM.
- **mojo-mount's drift was the baseline's.** At nice 0 its Mojo rows read
  +5.3 % and +5.1 % against the 1.16.0 artifact with the numpy comparators
  at +0.1 %. Of nine recordings that artifact had the lowest Mojo row at
  sel=5 and the highest `python(sel=25)` comparator; the new rows were
  0.5 % and 2 % above the best before them, and the nice-5 recording two
  hours earlier read the same to 0.1 %. Committed with an
  `--accept-drift` stamp.
- **Playwright 1.65.2's headless shell does not run on macOS 27.2.1.**
  `browser-notes-login`, `browser-blobs` and `browser-svg-sandbox` failed
  at launch: the tasks borrow `--with playwright` unpinned, and
  `chromium_headless_shell-1255` exits "GPU process isn't usable" on a
  bare page outside the tree, `--disable-gpu` too, display awake or
  asleep. Full Chromium 1255, WebKit, Firefox, and Playwright 1.64.1's
  headless shell (1248) all draw that page. Each task's body was run
  verbatim with `--with playwright==1.64.1` from a clean checkout of the
  release head, and all four passed (14–16 s); the tasks were not
  changed in the release.
- `mediaanalysisd` was not signalled. It reached 0.9 of a core for 35 s
  in the nice-0 mixed workload's second round, where one cell read 4 %
  under its other two rounds; the table renders the median. Disk stayed
  near 16 GiB.

## m0 0.14.0 and m0serve 1.17.0 — 2026-11-06

The first train on the two-weekly cadence ([Releases](RELEASES.md)), due
Thursday 2026-11-05: its gates ran that evening and its tags went out after
midnight. `m0 0.14.0`: tag `m0-v0.14.0` at `4889a0b`, cut beside m0serve
1.17.0. A minor release because `m0` bundles the fork #642 changed (the SSE
flush comment) and the host #649 changed (SPEC E42's refusal), and because
its CLI and templates changed (#649: `m0 build --release` writes
`dist/licenses/`, SPEC N56). The Mojo pin is unchanged at 1.2.0.

- Step 1: `sabotage-m0-wheel` 26 of 26 (603 s). `sabotage-scaffold` 84 of
  84, in three runs. The 72 rules outside `image:` (1435 s) caught 67 and
  read **5 MISSED (failed elsewhere)**: every one a rule that takes
  `on_loop=True` off a template's state view (views' and auth's list,
  board's post, stream and document). Since #649 the host refuses that
  application at startup with 78, naming the route (SPEC E42), so the wire
  check each rule expected never ran: still guarded, by an earlier refusal,
  but not in the words the rule named. #649 changed the host without
  re-running this harness. The release pull request re-pointed the five to
  the refusal's line for each route, and `--only "off the loop"` then
  caught all six that match (210 s). The twelve `image:` rules ran one at a
  time (79–136 s each), with a builder prune and an `fstrim -v
  /var/lib/docker` between them. Before the run, every anchor of the
  fourteen harnesses on `sabotage_lib` was applied to the tree in memory:
  323 rules, none stale; an anchor check cannot see a stale expectation,
  which is what these five were.
- Step 3: the local wheel, built on the merge commit, was
  `m0-0.14.0-py3-none-any.whl`, 763,167 bytes, its `_build_info.json`
  naming framework 1.17.0, `4889a0b`, a clean tree, mojo 1.2.0 and max-core
  26.7.0; a scaffold from it pinned `mojo==1.2.0` and `m0==0.14.0`.
- Step 4: the release pull request (#663) was merged by the `automerge`
  label, 19 checks green, and `build` read the pull request head's run
  (`0ff2838`). It printed `m0 0.14.0, cut from 4889a0b…` and was green at
  the first attempt. Its wheel artifact, the local wheel and the file on
  the index share one SHA-256 (`23e87ee3…`).
- The tags went out together, after midnight, the owner approving
  `pypi-m0` first. **The first `v1.17.0` run could not build the macOS
  wheel**: GitHub retired every macOS 14 image on 2026-11-02, and the
  `macos-14` job was refused in one second ("The configuration
  'macos-14-arm64-us-default' is not supported"). Nothing was published;
  the run was cancelled, #664 moved `build-wheels` and
  `wheel-consume-macos` to `macos-15`, the oldest arm64 image left, and
  `v1.17.0` was deleted and pushed again at #664's merge, `dda630b`. The
  wheel's floor did not move: the build sets `MACOSX_DEPLOYMENT_TARGET=13.0`
  and `wheel_tag.py` measures it from the binaries. `m0-v0.14.0` stayed at
  `4889a0b`; the two commits differ in `release.yml`, the changelog and one
  documentation line. A pinned runner image retires on GitHub's calendar,
  not the train's: read
  [runner-images](https://github.com/actions/runner-images) for a pinned
  image's retirement before a train.
- Step 5 on macOS arm64: `uvx --refresh-package m0 m0 new probe` pinned
  `m0==0.14.0`, and `uv.lock` named it from pypi.org. The first build took
  18 s with no warning, `smoke.sh` and `m0 test` (6 of 6) passed, and every
  `m0 doctor` check passed. `m0 image` built in 41 s: 103.7 MB, 3.06 MB of
  it the app, `libsqlite3-0` installed and no interpreter. The builder's
  `uv sync --frozen` installed `m0==0.14.0` and `mojo-compiler==1.2.0` from
  the index.
- Step 6: 8 blocks passed against the published package (35 s). `uvx m0
  --version` read `m0 0.14.0`, and `uvx --from m0serve==1.17.0 m0serve --version` read `m0serve 1.17.0`.
- m0serve 1.17.0: `v1.17.0` at `dda630b`. The second Release run built the three wheels, inspected them, consumed
  each on a machine that did not build it (the macOS one on `macos-15`,
  measuring `macosx_13_0_arm64` as before), published the GitHub release,
  and uploaded after the owner's approval. Each file on the index has the
  SHA-256 the release's `SHA256SUMS.txt` names, and the site deployed
  after it.
- The pre-release run, for the record: every gate in this page, from a
  release worktree with its own venv, on the bumped tree, 21:11–23:40
  local, the quiet stage first on the cold machine with `mediaanalysisd`
  stopped for it alone. `probe-pool-fairness` (32 s) kept job order, its
  barrier-off arm convoying and its keep-off arm starving; `probe-pool`
  (892 s) held the pooled p99 at 0.2 ms at slow 0, 1 and 2;
  `bench-linux-conclusions` (652 s) held all five conclusions, with the VM
  the only busy process; `stress-asgi` 30 of 30 in both modes (192 s).
  `stress-pool` held 20 of 20 rounds and 40 of 40 holds in all three wake
  modes, `autobahn` held its baseline with no thin section,
  `sabotage-host` caught 69 of 69 (`--skip parallel` 1898 s, `--only
  parallel` 20 s with `max-core` installed), and the other sabotages caught
  every rule. The browsers were already current. No bench re-record (the
  artifacts are at 1.16.0, due 1.18.0), no soak (both at 1.16.0, re-run on
  2026-11-02 against the train's code), no pool A/B (no pool record or
  park change since 1.16.0). Disk stayed near 33 GiB, so for the first time
  it was not a constraint.

## m0 0.13.0 and m0serve 1.16.0 — 2026-10-23

`m0 0.13.0`: tag `m0-v0.13.0` at `bc74dfd`, 2026-10-23, cut beside m0serve
1.16.0. A minor release for the Mojo 1.2.0 pin (#621): `gated_mojo` moved
to 1.2.0 and `gated_max` to 26.7.0, so `m0 0.12.0` refuses a project on the
new compiler and 0.13.0 refuses one still on 1.1.0. The framework's source
changed only by the pin's renames.

- Step 1: `sabotage-m0-wheel` 26 of 26 (620 s). `sabotage-scaffold` 84 of
  84: the 72 rules outside `image:` in one run (1418 s), then each of the
  twelve `image:` rules with `--only` (70–118 s each), with a builder prune
  and an `fstrim` between them. Before the run, every anchor of the eight
  pre-release harnesses was applied to the tree in memory
  (`sabotage_lib.apply` over each harness's `RULES`): 248 rules, none
  stale, after #621 had touched 56 Mojo files. Disk was the constraint:
  2.2 GiB free an hour before the run, 6 GiB at its start. The image rules
  waited for 9 GiB, since in 1.15.0 each wrote 4.6–7.5 GiB inside the VM
  before its trim; deleting two caches the owner approved, and space freed
  elsewhere on the machine, got there.
- Step 3: the local wheel, built on the merge commit, was
  `m0-0.13.0-py3-none-any.whl`, 722,926 bytes, its `_build_info.json`
  naming `bc74dfd`, a clean tree, mojo 1.2.0 and max-core 26.7.0; a
  scaffold from it pinned `mojo==1.2.0` and `m0==0.13.0`.
- Step 4: the release pull request (#624) was merged by hand, so `build`
  read the merge commit's own `Tests` run. It printed `m0 0.13.0, cut from
  bc74dfd…` and was green at the first attempt. Its wheel artifact, the
  local wheel and the file on the index share one SHA-256 (`503d2c04…`).
- The tags went out in order: `v1.16.0` once `m0 0.13.0` was on the index,
  the owner approving each upload.
- Step 5 on macOS arm64: `uvx --refresh-package m0 m0 new probe` pinned
  `m0==0.13.0`, and `uv.lock` named it from pypi.org. The first build took
  12 s with no warning, `smoke.sh` and `m0 test` passed, and every `m0
  doctor` check passed. `m0 image` built in 26 s: 103.5 MB, 2.90 MB of it
  the app, `libsqlite3-0` installed and no interpreter. The builder's `uv
  sync --frozen` installed `m0==0.13.0` and `mojo-compiler==1.2.0` from the
  index.
- Step 6: 8 blocks passed against the published package. `uvx m0
  --version` read `m0 0.13.0`, and `uvx --from m0serve==1.16.0 m0serve
  --version` read `m0serve 1.16.0`.
- m0serve 1.16.0: `v1.16.0` at `bc74dfd`. The Release run built the three
  wheels, inspected them, consumed each on a machine that did not build it,
  published the GitHub release, and uploaded after approval. Each file on
  the index has the SHA-256 the release's `SHA256SUMS.txt` names, each
  carries `LICENSE.max.txt` in both of its licence locations (the first
  release to ship the MAX License beside the runtime;
  [FFI_DISTRIBUTION](FFI_DISTRIBUTION.md)), and the site deployed after it.
- The pre-release run, for the record: every gate in this page, from the
  main checkout. `probe-pool-fairness` (32 s), `probe-pool` (891 s; pooled
  p99 0.2 ms at slow 0, 1 and 2), and `stress-asgi` 30 of 30 in both modes
  (191 s). `stress-pool` held 20 of 20 rounds and 40 of 40 holds in all
  three wake modes, `autobahn` held its baseline, `sabotage-host` caught 69
  of 69, and `bench-linux-conclusions` held all five conclusions. The four
  browser gates failed at launch until Playwright 1.64.1's browsers were
  installed (`playwright install --only-shell chromium firefox webkit`), and
  then passed: install them before stage A. The six macOS bench kinds were
  two minors stale and were re-recorded. Three first recordings were
  discarded, none for the code. `host-modes` read 6–8% low on its
  multi-loop rows while another session's browser tests ran, and an
  interleaved A/B of v1.15.0 on Mojo 1.1.0 against this tree on 1.2.0 put
  1.2.0 at parity or ahead. One `mixed-workload` row was low in two of its
  three rounds. In `asgi-wrk-hello`, m0serve's arm was "never healthy" and
  the bench still wrote its artifact, which `bench-linux-conclusions`
  refused as having no data. m0serve refuses a port another process holds
  on the wildcard, while uvicorn, binding 127.0.0.1, still serves there; a
  bench that writes an artifact over a never-healthy arm is a defect owed a
  fix.

## m0 0.12.0 and m0serve 1.15.0 — 2026-10-11

`m0 0.12.0`: tag `m0-v0.12.0` at `8e935fa`, 2026-10-11, cut beside m0serve
1.15.0. A minor release for the fixes of the 2026-10-10 review of the
gateway, the database packages, the `m0` wheel and m0-core (#615), and the
two issues reported against 1.14.0 (#611, #612): a WSGI header forged
through an underscore name, m0-sqlite's NULL handle after `close()`, a
drain that waited for a request nobody had made, and the wheel's libpython
search. The `m0` wheel ships the framework's source and the fixed
templates.

- Step 1: `sabotage-m0-wheel` 26 of 26 (633 s). `sabotage-scaffold` 84 of
  84: the 72 rules outside `image:` in one run (2086 s), then each of the
  twelve `image:` rules with `--only` (73–178 s each), with a `docker
  builder prune` and an `fstrim -v /var/lib/docker` between them. Two rules
  read NOT APPLICABLE in the first run, `new: writes over what is there`
  and `image: --tag is ignored`: #615 had moved the lines they anchor and
  re-run `sabotage-m0-wheel`, but not this harness, whose image rules need
  docker. Both were re-pointed in the release pull request and caught when
  re-run alone. The run began at 8.4 GiB free. Naming the mount
  (`fstrim -v /var/lib/docker`) returned 4.3 GiB where `fstrim -av`
  returned 229 MiB.
- Step 3: the local wheel, built on the merge commit, was
  `m0-0.12.0-py3-none-any.whl`, 722,663 bytes, its `_build_info.json`
  naming framework 1.15.0, `8e935fa` and a clean tree; a scaffold from it
  pinned `m0==0.12.0`.
- Step 4: the release pull request (#616) was merged by the `automerge`
  label as its `Tests` run passed, and `build` read the pull request
  head's run (`ff8c150`). It printed `m0 0.12.0, cut from 8e935fa…` and was
  green at the first attempt. Its wheel artifact had the local wheel's
  SHA-256 (`ca9ca02a…`), as does the file on the index.
- The tags went out in 1.14.0's order: the owner was away overnight, so
  `v1.15.0` was pushed a few minutes after `m0-v0.12.0`, at the same
  commit, and the owner approved `pypi-m0` before `pypi`. Steps 5 and 6 ran
  after both uploads.
- Step 5 on macOS arm64: `uvx --refresh-package m0 m0 new probe` pinned
  `m0==0.12.0`, and `uv.lock` named it from pypi.org. The first build took
  11 s, `smoke.sh` and `m0 test` passed, and every `m0 doctor` check
  passed. `m0 image` built in 30 s: 103.6 MB, 2.92 MB of it the app,
  `libsqlite3-0` installed and no interpreter.
- Step 6: 8 blocks passed against the published package. `uvx m0
  --version` read `m0 0.12.0`, and `uvx --from m0serve==1.15.0 m0serve
  --version` read `m0serve 1.15.0`.
- m0serve 1.15.0: `v1.15.0` at `8e935fa`. The Release run built the three
  wheels (`macosx_13_0_arm64`, `manylinux_2_35_aarch64`,
  `manylinux_2_35_x86_64`), inspected them, consumed each on a machine
  that did not build it, published the GitHub release, and uploaded after
  approval. Each file on the index has the SHA-256 the release's
  `SHA256SUMS.txt` names, and the site deployed after it.
- The pre-release run, for the record: every gate in this page, from a
  release worktree with its own venv. Neither the benches nor the soaks
  were due: both stood at 1.14.0, one minor behind. The quiet stage ran
  before the sabotages, once another agent's `node` jobs had stopped:
  `probe-pool-fairness` (32 s), `probe-pool` (896 s; pooled p99 0.2, 0.3
  and 0.2 ms at slow 0, 1 and 2), `stress-asgi` 30 of 30 in both modes
  (191 s), and `bench-linux-conclusions` (637 s), whose conclusions all
  held. `stress-pool` held 20 of 20 rounds and 40 of 40 holds in all three
  wake modes, and `sabotage-host` caught 69 of 69. The pool A/Bs were not
  owed: neither the pool's records nor its park changed since 1.14.0.

## m0 0.11.0 and m0serve 1.14.0 — 2026-10-10

`m0 0.11.0`: tag `m0-v0.11.0` at `e4d2115`, 2026-10-10, cut beside m0serve
1.14.0. A minor release for the code-quality review of `m0-http` (#605,
#606, #607): the keep-alive cap carried to a stream's end, a reload that no
longer orphans a worker, a static mount's weak `If-None-Match`, a `Range`
bound read as digits alone, and package re-exports and two fork names an
application could import, removed or renamed.

- Step 1: `sabotage-m0-wheel` 26 of 26 (657 s). `sabotage-scaffold` 81 of
  81: the 69 rules outside `image:` in one run (1480 s), then each of the
  twelve `image:` rules with `--only` (69–302 s each), each label read by
  its line number, with a `docker builder prune` and an `fstrim` between
  them. The run began at 12.7 GiB free, and the disk stayed above that.
- Step 3: the local wheel, built on the merge commit, was
  `m0-0.11.0-py3-none-any.whl`, 715,558 bytes, its `_build_info.json`
  naming framework 1.14.0, `e4d2115` and a clean tree; a scaffold from it
  pinned `m0==0.11.0`.
- Step 4: the release pull request (#608) was merged by the `automerge`
  label as its `Tests` run passed, so no run started on the merge commit,
  and `build` read the pull request head's (`702a27a`). `build` was green
  at the first attempt, and `publish-pypi` green after approval. The build
  job's log was read through the jobs API while the run waited (`gh api
  repos/OWNER/REPO/actions/jobs/ID/logs`), and its wheel artifact had the
  local wheel's SHA-256 (`86434272…`), as does the file on the index.
- **The tags went out in a different order.** The owner was away overnight,
  so `v1.14.0` was pushed a minute after `m0-v0.11.0`, at the same commit,
  rather than once the index had the `m0` wheel. Both runs then waited at
  their environments, and the owner approved `pypi-m0` before `pypi`. The
  site deploys when the Release run completes, which is after the `pypi`
  approval, so it never described an `m0` the index lacked. What moved is
  steps 5 and 6, which ran after both uploads instead of between them.
- Step 5 on macOS arm64: `uvx --refresh-package m0 m0 new probe` pinned
  `m0==0.11.0`, and `uv.lock` named it from pypi.org. The first build took
  11 s and printed no warning, `smoke.sh` and `m0 test` passed, and every
  `m0 doctor` check passed, `scaffold` naming no file. `m0 image` built in
  31 s: 103.6 MB, 2.92 MB of it the app, `libsqlite3-0` installed and no
  interpreter, the builder installing `m0==0.11.0` and mojo 1.1.0 from the
  index.
- Step 6: 8 blocks passed against the published package. `uvx m0
  --version` read `m0 0.11.0`, and `uvx --from m0serve==1.14.0 m0serve
  --version` read `m0serve 1.14.0`.
- m0serve 1.14.0: `v1.14.0` at `e4d2115`. The Release run built the three
  wheels (`macosx_13_0_arm64`, `manylinux_2_35_aarch64`,
  `manylinux_2_35_x86_64`), inspected them, consumed each on a machine
  that did not build it, published the GitHub release, and uploaded after
  approval. Each file on the index has the SHA-256 the release's
  `SHA256SUMS.txt` names, and the site, the demo and the blobs demo
  deployed after it.
- The pre-release run, for the record: every gate in this page, from a
  release worktree with its own venv. Another agent's `node` jobs held one
  to nine cores in bursts through the evening, so the quiet stage ran
  last, once they had stopped. It ran `probe-pool-fairness` (32 s),
  `probe-pool` (894 s; pooled p99 0.1, 0.2 and 0.2 ms at slow 0, 1 and 2),
  the six macOS bench kinds, two minors behind and re-recorded with every
  figure within noise, `stress-asgi` 30 of 30 in both modes (192 s), and
  `bench-linux-conclusions` (637 s). The conclusions held. ASGI against
  uvicorn+uvloop per core read 0.99 on macOS against 0.91 on Linux, both
  now below parity. `stress-pool` held 20 of 20 rounds and 40 of 40 holds
  in all three wake modes. `sabotage-host` caught 69 of 69, one rule fewer
  than in 1.13.0, since #605 merged the host's two serve paths. Both soaks
  stood at 1.11.0, three minors behind, and were re-run on the release
  branch (REAL_APP_VALIDATION.md): the server's on checkouts made fresh
  after a reboot, 206,933 responses verified, and the application layer's
  on unotes, built unchanged by this wheel's local twin. The pool A/Bs were
  not owed: #605 restructured the pool's spin loop, but neither the
  records' strides nor the park's look.

## m0 0.10.0 and m0serve 1.13.0 — 2026-10-09

`m0 0.10.0`: tag `m0-v0.10.0` at `1258b28`, 2026-10-09, cut beside m0serve
1.13.0 and pushed first; `v1.13.0` was pushed once the index had it and
the scaffold and quickstart had run against it. A minor release for the
rest of the 2026-10 review of the lightbug fork: a pipelined burst that
held the event loop (A41), a `100 Continue` cut short on Linux (A42), a
lost `408` (A5), and the fork's unused code removed, which takes names a
Mojo application could import.

- Step 1: `sabotage-m0-wheel` 26 of 26 (613 s). `sabotage-scaffold` 81 of
  81: the 69 rules outside `image:` in one run (1385 s), then each of the
  twelve `image:` rules with `--only` (70–130 s each), a `docker builder
  prune` and an `fstrim` between them. The first pass over the image rules
  ran one rule and stopped: the label list fed a `while read` loop, and
  the trim's `colima ssh` read the rest of it from standard input. Read
  each label by its line number, or give every command in such a loop
  `< /dev/null`, `colima` and `docker` as well as `uv`.
- Step 3: the local wheel, built on the merge commit, was
  `m0-0.10.0-py3-none-any.whl`, 710,717 bytes, its `_build_info.json`
  naming framework 1.13.0, `1258b28` and a clean tree; a scaffold from it
  pinned `m0==0.10.0`.
- Step 4: the release pull request (#603) was merged by the `automerge`
  label, applied after its `Tests` run had completed, so one job of that
  run was re-run to fire the merge; no `Tests` run started on the merge
  commit. `build` was green at the first attempt, and `publish-pypi`
  green after approval. Its wheel artifact had the local wheel's SHA-256
  (`47152663…`), and so does the file on the index.
- Step 5 on macOS arm64: `uvx --refresh-package m0 m0 new probe` pinned
  `m0==0.10.0` at the first try, and `uv.lock` named it from pypi.org.
  The first build took 12 s and printed no warning, `smoke.sh` and `m0
  test` passed, and every `m0 doctor` check passed. `m0 image` built in
  30 s with the base layers present: 103.6 MB, 2.92 MB of it the app,
  `libsqlite3-0` installed and no interpreter.
- Step 6: 8 blocks passed against the published package.
- m0serve 1.13.0: `v1.13.0` at `1258b28`. The Release run built the three
  wheels (`macosx_13_0_arm64`, `manylinux_2_35_aarch64`,
  `manylinux_2_35_x86_64`), inspected them, consumed each on a machine
  that did not build it, published the GitHub release, and uploaded after
  approval; `uvx --from m0serve==1.13.0 m0serve --version` answers
  `m0serve 1.13.0`.
- The pre-release run, for the record: every gate in this page, from a
  release worktree with its own venv, the quiet stage first with
  `mediaanalysisd` stopped: `probe-pool-fairness` (32 s), `probe-pool`
  (884 s; pooled p99 0.1, 0.2 and 0.2 ms at slow 0, 1 and 2),
  `stress-asgi` 30 of 30 in both modes (190 s), `bench-linux-conclusions`
  (654 s; the four conclusions held, and ASGI against uvicorn+uvloop per
  core read INVERTS again, macOS 1.01 against Linux 0.92). The two pool
  A/Bs the fork review owed (LF24, LF22) ran in the same stage and found
  no difference; their first pass, straight after `stress-asgi`, was
  discarded for the load its hogs left. `stress-pool` held 20 of 20
  rounds and 40 of 40 holds in all three wake modes, and `sabotage-host`
  70 of 70, the two gates the review's lanes could not run.
  `check-docs` asked for no bench re-record.

## m0 0.9.1 and m0serve 1.12.1 — 2026-10-08

`m0 0.9.1`: tag `m0-v0.9.1` at `9d06423`, 2026-10-08, cut beside m0serve
1.12.1 and pushed first; `v1.12.1` was pushed once the index had it and
the scaffold and quickstart had run against it. A patch release for the
fixes of the 2026-10-07 review of the lightbug fork (#577): an overlong
UTF-8 header value that split a response head (G19), a request head the
parser and the loop ended in different places (B12), and the macOS shared
page's mode (G20), among others. The `m0` wheel ships the framework's
source, so this is how an `m0` application gets them.

- Step 1: `sabotage-m0-wheel` 26 of 26 (631 s). `sabotage-scaffold` 81 of
  81: the 69 rules outside `image:` in one run (1415 s), then each of the
  twelve `image:` rules with `--only` (73–131 s each), a `docker builder
  prune` and an `fstrim` between them. The run began at 4.3 GiB free and
  went no lower than 3.4 GiB; nothing was removed to make room, and the
  2 GiB guard never tripped.
- Step 3: the local wheel, built on the merge commit, was
  `m0-0.9.1-py3-none-any.whl`, 699,366 bytes, its `_build_info.json`
  naming framework 1.12.1, `9d06423` and a clean tree; a scaffold from it
  pinned `m0==0.9.1`.
- Step 4: the release pull request (#578) was merged by the `automerge`
  label, so no `Tests` run started on the merge commit. `build` was green
  at the first attempt, and `publish-pypi` green after approval. The
  job's log could not be read while the run waited, so its wheel artifact
  was downloaded instead: the local wheel's SHA-256. The file on the index
  has the same size and SHA-256.
- Step 5 on macOS arm64: `uvx --refresh-package m0 m0 new probe` pinned
  `m0==0.9.1` at the first try. The first build took 12 s, `smoke.sh`
  passed, and every `m0 doctor` check passed, `scaffold` naming no file.
  `m0 image` built in 34 s with the base layers present: 103.6 MB, 2.93 MB
  of it the app, `libsqlite3-0` installed and no interpreter.
- Step 6: 8 blocks passed against the published package.
- m0serve 1.12.1: `v1.12.1` at `9d06423`. The Release run built the three
  wheels (`macosx_13_0_arm64`, `manylinux_2_35_aarch64`,
  `manylinux_2_35_x86_64`), inspected them, consumed each on a machine
  that did not build it, published the GitHub release, and uploaded after
  approval; `uvx --from m0serve==1.12.1 m0serve --version` answers
  `m0serve 1.12.1`.
- The pre-release run, for the record: every gate in this page, from a
  release worktree with its own venv, the quiet stage FIRST on a cold
  machine with `mediaanalysisd` stopped for that stage alone:
  `probe-pool-fairness` (32 s), `probe-pool` (899 s; pooled p99 0.16,
  0.21 and 0.18 ms at slow 0, 1 and 2), `stress-asgi` 30 of 30 in both
  modes (191 s), `bench-linux-conclusions` (661 s). The four conclusions
  held; ASGI against uvicorn+uvloop per core read INVERTS again, macOS
  1.01 against Linux 0.91, with spreads up to 7.9 % on the executor arm.
  `autobahn`'s totals matched 2026-08-31's, so the parser fix (I34)
  moved no case. `check-docs` asked for no bench re-record.

## m0 0.9.0 — 2026-10-07

`m0 0.9.0`: tag `m0-v0.9.0` at `c977202`, 2026-10-07, the first `m0`
published on its own rather than beside an m0serve release. It carries
#569: the `board` template, `m0 new .`, and `live`'s stream behind a
handler pool. The framework's source is unchanged since 0.8.0.

- Step 1: `sabotage-m0-wheel` 25 of 25 (692 s). `sabotage-scaffold` 80 of
  80: the 68 rules outside `image:` in one run (1525 s), then each of the
  twelve `image:` rules with `--only` (68–159 s each), a `docker builder
  prune` and an `fstrim` between them. The run began at 6.4 GiB free,
  after removing three images earlier gate runs had left. A `while read`
  loop over the labels ran only the first: `uv run` read the rest of the
  list from standard input, so give each command `< /dev/null`.
- Step 3: the local wheel, built on the merge commit, was
  `m0-0.9.0-py3-none-any.whl`, 694,090 bytes, and a scaffold from it
  pinned `m0==0.9.0`.
- Step 4: the merge was made by hand, which started a `Tests` run on the
  merge commit itself; the build job reads that run before the pull
  request head, so the tag waited until it passed. `build` was green at
  the first attempt, and `publish-pypi` green after approval. The job's
  log could not be read while the run waited, so its wheel artifact was
  downloaded instead: the local wheel's SHA-256, `_build_info.json`
  naming `c977202` and a clean tree. The file on the index has the same
  size and SHA-256.
- Step 5 on macOS arm64: `uvx --refresh m0 new probe` pinned `m0==0.9.0`,
  and `uv.lock` named it from pypi.org. The first build took 12 s and
  printed no warning, `smoke.sh` passed, `m0 test` passed, and every `m0
  doctor` check passed, `scaffold` naming no file. `m0 image` built in
  27 s with the base layers present: 103.6 MB, 2.93 MB of it the app,
  `libsqlite3-0` installed and no interpreter. A `board` project written
  with `m0 new .` built with no warning, and its `smoke.sh` passed.
- Step 6: 8 blocks passed against the published package.

## m0 0.8.0 and m0serve 1.12.0 — 2026-10-07

`m0 0.8.0`: tag `m0-v0.8.0` at `7ceec8c`, 2026-10-07, cut beside m0serve
1.12.0 and pushed first; `v1.12.0` was pushed once the index had it and
the scaffold and quickstart had run against it.

- Step 1: `sabotage-m0-wheel` 25 of 25 (616 s). `sabotage-scaffold` 66 of
  66: the 62 rules that build no image in one run (1438 s), then each of
  the four image rules with `--only` (94–425 s each, the first cold), a
  `docker builder prune` and an `fstrim` of `/var/lib/docker` between
  them. The run began at 4.2 GiB free; a builder prune, an `fstrim` and
  removing images no gate needs made it 8 GiB, and it stayed between 7
  and 12 GiB with trims between the container gates.
- Step 3: the local wheel, built on the branch head, was
  `m0-0.8.0-py3-none-any.whl`, 684,540 bytes, and a scaffold from it
  pinned `m0==0.8.0`.
- Step 4: `build` green at the first attempt ("Tests passed on" named the
  pull request head, `fc57207`, that the labelled merge carries), and
  `publish-pypi` green after approval. The file on the index is 684,541
  bytes: one byte more than the local wheel, which was cut from the branch
  head rather than the merge commit (the 0.6.0 difference; build the local
  wheel on the merge commit if the sizes are to agree).
- Step 5 on macOS arm64: `uvx --refresh-package m0 m0 new`, minutes after
  the upload, wrote a scaffold pinning `m0==0.8.0` at the first try. The
  first build took 30 s, `smoke.sh` passed, `m0 test` passed, and `m0
  image` built in 29 s with the base layers present: 103.6 MB, 2.93 MB of
  it the app, `libsqlite3-0` installed and no interpreter.
- Step 6: 8 blocks passed against the published package.
- The pre-release run, for the record: every gate in this page, run on
  the release branch from the main checkout with the peer session paused
  for the quiet stage. Both soaks stood at 1.11.0, one minor behind, so
  neither was re-run. All six macOS bench kinds were two minors behind
  and were re-recorded at 1.12.0; every figure moved within noise.
  `bench-linux-conclusions` read ASGI against uvicorn+uvloop per core as
  INVERTS again, macOS 1.01 against Linux 0.92, as the benchmark page now
  says.

## m0 0.7.0 and m0serve 1.11.0 — 2026-10-06

`m0 0.7.0`: tag `m0-v0.7.0` at `1222e33`, 2026-10-06, cut beside m0serve
1.11.0 and pushed first; `v1.11.0` was pushed once the index had it.
- Step 1: `sabotage-m0-wheel` 25 of 25 (724 s). `sabotage-scaffold` 66 of
  66: the 62 rules that build no image in one run (1426 s), then each of
  the four image rules with `--only` (97–112 s each), a `docker builder
  prune` and an `fstrim` of `/var/lib/docker` between them. The run began
  at 6.5 GiB free; a builder prune and an `fstrim` of both colima disks
  made it 16 GiB, and it stayed above 15 GiB from then on.
- Step 3: the local wheel, built on the merge commit, was
  `m0-0.7.0-py3-none-any.whl`, 681,880 bytes, and a scaffold from it
  pinned `m0==0.7.0`.
- Step 4: `build` green at the first attempt ("m0 0.7.0, cut from
  1222e33…"), and `publish-pypi` green after approval; "Tests passed on"
  named the pull request head (`a3b8cd0`) that the labelled merge carries.
  The file on the index is 681,880 bytes with the local wheel's SHA-256:
  both were cut from the merge commit, so 0.6.0's one-byte difference did
  not recur.
- Step 5 on macOS arm64: the first `uvx --refresh-package m0 m0 new`, a
  minute after the upload, wrote a scaffold pinning `m0==0.6.0`. The index
  page is cached for 600 s, and the fresh one listed 0.7.0; `uvx --refresh`
  then pinned `m0==0.7.0`, and `uv.lock` named it from pypi.org. The first
  build took 13 s, `smoke.sh` passed, `m0 test` passed, and every `m0
  doctor` check passed, `scaffold` naming no file. `m0 image` built in
  30 s with the base layers present: 103.6 MB, 2.93 MB of it the app,
  `libsqlite3-0` installed and no interpreter.
- Step 6: 8 blocks passed against the published package; a plain
  `uvx m0 --version` read `m0 0.7.0` beside it.
- The pre-release run, for the record: both soaks ran on the release
  branch, the application layer's against unotes built by this wheel's
  local twin (REAL_APP_VALIDATION.md), so both read 1.11.0 at the release.
  `bench-linux-conclusions` read ASGI against uvicorn+uvloop per core as
  INVERTS, at macOS 1.01 against Linux 0.92, where the 1.10.0 run read
  0.99 against 0.94. Both sides are near parity, and the macOS ratio
  crossed 1.0 with its 1.10.0 re-record.

## m0 0.6.0 and m0serve 1.10.0 — 2026-10-03

`m0 0.6.0`: tag `m0-v0.6.0` at `51d6fac`, 2026-10-03, cut beside m0serve
1.10.0 and pushed first; `v1.10.0` was pushed once the index had it.
- Step 1: `sabotage-m0-wheel` 25 of 25 (652 s). `sabotage-scaffold` 66 of
  66 in one pass: the 62 rules that build no image in one run (1416 s),
  then each of the four image rules with `--only` (105–114 s each), a
  `docker builder prune` and an `fstrim` of `/var/lib/docker` between
  them, starting from 10 GiB free. No disk trouble that way.
- Step 3: the local wheel was `m0-0.6.0-py3-none-any.whl`, 675,312 bytes,
  and a scaffold from it pinned `m0==0.6.0`.
- Step 4: `build` green at the first attempt ("m0 0.6.0, cut from
  51d6fac…"), and `publish-pypi` green after approval; "Tests passed on"
  named the pull request head (`fc2359b`) that the labelled merge carries.
  The file on the index is 675,311 bytes, ONE byte under the local wheel:
  the wheel records the commit it was cut from in `_build_info.json`, the
  local one was built on the branch head and the published one on the
  merge commit, and the two hashes compress differently. Nothing else in
  the two archives differs. Build the local wheel on the merge commit if
  the counts are to be compared.
- Step 5 on macOS arm64: the scaffold pinned `m0==0.6.0`, and `uv.lock`
  named it from pypi.org. The first build took 13 s, `smoke.sh` passed,
  `m0 test` passed, and every `m0 doctor` check passed, `scaffold` naming
  no file. `m0 image` built in 31 s with the base layers present: 103.5 MB,
  2.93 MB of it the app, `libsqlite3-0` installed and no interpreter.
- Step 6: 8 blocks passed against the published package.
- The pre-release run, for the record: the first mixed-workload recording
  had its three `--workers 4` rows 28% down with every comparator row
  unmoved, which `render-bench-docs --check` refused; an interleaved A/B of
  accept sharing showed no difference, and a second recording put the rows
  at +2%, 0% and -1% against 1.8.0. Those rows run first, minutes after
  the free-threaded swap writes a fresh venv. A `docker system prune -f`
  run to free disk removed the `m0lin` container `stress-pool` runs in;
  `docker builder prune` is the prune that frees what the image rules
  leave and nothing else.

## m0 0.5.0 and m0serve 1.9.0 — 2026-10-02

`m0 0.5.0`: tag `m0-v0.5.0` at `e2a88d7`, 2026-10-02, cut beside m0serve
1.9.0 and pushed first; `v1.9.0` was pushed only once the index had it.
- Step 1: `sabotage-m0-wheel` 25 of 25. `sabotage-scaffold` 66 of 66, in
  two runs: the host's disk filled during the image rules (about 10 GiB
  free at the start), two rules read MISSED because the build failed and
  not the rule, the next crashed, and the harness could not write its
  restore, leaving `_common/deploy/Dockerfile` sabotaged and docker's
  volume answering `input/output error`. Put back with `git checkout`,
  `colima restart`, a prune, and the last four image rules one at a time
  with `--only`, a prune and an `fstrim` of `/var/lib/docker` between
  them: all four caught. `fstrim -av` reported 0 bytes there; the volume
  is a disk of its own and is trimmed by its mount point.
- Step 3: the local wheel was `m0-0.5.0-py3-none-any.whl`, 665,220 bytes,
  and a scaffold from it pinned `m0==0.5.0`.
- Step 4: `build` green at the first attempt, and `publish-pypi` green
  after approval; the file on the index is 665,220 bytes, equal to the
  local wheel. "Tests passed on" named the pull request head (`df8f90c`)
  that the labelled merge carries. The two lines to read before approving
  could not be fetched with `gh` while the run waited: read them in the
  browser.
- Step 5 on macOS arm64: the scaffold pinned `m0==0.5.0`, and `uv.lock`
  named it from pypi.org. The first build took 12 s, `smoke.sh` passed,
  `m0 test` passed, and every `m0 doctor` check passed, `scaffold` naming
  no file.
- `m0 image` built in 30 s with the base layers present. The image is
  103.5 MB, 2.93 MB of it the app, with `libsqlite3-0` installed and no
  interpreter.
- Step 6: 8 blocks passed against the published package.

## m0 0.4.0 and m0serve 1.8.0 — 2026-09-29

`m0 0.4.0`: tag `m0-v0.4.0` at `b1dca5b`, 2026-09-29, cut beside m0serve
1.8.0 and pushed first, as 0.3.0 was.
- Step 1: `sabotage-m0-wheel` 25 of 25, `sabotage-scaffold` 66 of 66 (93
  minutes).
- Step 3: the local wheel was `m0-0.4.0-py3-none-any.whl`, 641,393 bytes,
  and a scaffold from it pinned `m0==0.4.0`.
- Step 4: `build` green at the first attempt ("m0 0.4.0, cut from
  b1dca5b…"), and `publish-pypi` green after approval; the file on the
  index is 641,393 bytes, equal to the local wheel. The `automerge` label
  made the merge, so "Tests passed on" named the pull request head it
  merges (`5d159e9`), which is the path step 1 describes.
- Step 5 on macOS arm64: the scaffold pinned `m0==0.4.0`, and `uv.lock`
  named it from pypi.org. The first build took 23.3 s and printed no
  warning, `smoke.sh` passed, `m0 test` ran six tests green, and every
  `m0 doctor` check passed, `scaffold` naming no file.
- `m0 image` built in 586 s from a cold cache. The builder's `uv sync
  --frozen` installed `m0==0.4.0` and mojo 1.1.0 from the index. The image
  is 103.5 MB, 2.92 MB of it the app, with `libsqlite3-0` installed and no
  interpreter.
- Step 6: 8 blocks passed against the published package.

## m0 0.3.0 and m0serve 1.7.0 — 2026-09-27

`m0 0.3.0`: tag `m0-v0.3.0` at `1946db3`, 2026-09-27, cut beside m0serve
1.7.0 and pushed first, as 0.2.0 was.
- Step 1: `sabotage-m0-wheel` 25 of 25, `sabotage-scaffold` 64 of 64. The
  scaffold run took 96 minutes, most of it image rules downloading the
  toolchain cold.
- Step 3: the local wheel was `m0-0.3.0-py3-none-any.whl`, 619,679 bytes,
  from a clean tree. A `views` scaffold and an `auth` scaffold from it both
  pinned `m0==0.3.0`.
- Step 4: `build` green at the first attempt ("m0 0.3.0, cut from
  1946db3…", 619,679 bytes, equal to the local wheel), and `publish-pypi`
  green after approval. The merge was made by hand, so "Tests passed on"
  named the merge commit's own run rather than the pull request head's.
- Step 5 on macOS arm64: the scaffold pinned `m0==0.3.0`, and `uv.lock`
  named it from pypi.org. The first build took 13.5 s and printed no
  warning, `smoke.sh` passed, and every `m0 doctor` check passed —
  `max-gated` with no MAX installed, and `scaffold` naming no file.
- `m0 image` built in 550 s from a cold cache. The builder's `uv sync
  --frozen` installed `m0==0.3.0` and mojo 1.1.0 from the index. The image
  is 103.6 MB, 2.97 MB of it the app, with `libsqlite3-0` installed and no
  interpreter.
- Step 6: 8 blocks passed against the published package.

## m0 0.2.0 and m0serve 1.6.0 — 2026-09-25

`m0 0.2.0`: tag `m0-v0.2.0` at `5a683eb`, 2026-09-25, cut beside m0serve
1.6.0 and pushed first, so that the site the `v1.6.0` release deploys never
names an `m0` the index lacks.
- Step 1: `sabotage-m0-wheel` 22 of 22, `sabotage-scaffold` 50 of 50.
- Step 3: the local wheel was `m0-0.2.0-py3-none-any.whl`, 504,587 bytes,
  and a scaffold from it pinned `m0==0.2.0`.
- Step 4: `build` green ("m0 0.2.0, cut from 5a683eb…", 504,587 bytes,
  equal to the local wheel), and `publish-pypi` green after approval.
- Step 5 on macOS arm64: the scaffold pinned `m0==0.2.0`, and `uv.lock`
  named it from pypi.org. The first build printed no warning, and
  `smoke.sh` passed.
- **`m0 image` ran, which closes 0.1.0's open item.** The builder's
  `uv sync --frozen` fetched mojo 1.1.0 and `m0==0.2.0` from the index.
  The image was built in 32 s: 102 MB, 2.97 MB of it the app, and no
  interpreter.
- Step 6: 8 blocks passed against the published package.

## m0 0.1.0 — 2026-09-21

`m0 0.1.0` — tag `m0-v0.1.0` at `e6823b6`, 2026-09-21, the
workflow's first run: `build` green at the first attempt ("m0 0.1.0, cut
from e6823b6…", 488,370 bytes, byte count equal to the local step-3
wheel), `publish-pypi` green after approval. Step 1's sabotages found one
rule MISSED (failed elsewhere) — a stale sabotage, not a product defect,
fixed in #361 before the tag. Step 5 on macOS arm64: `uvx m0 new` 1.4 s,
`uv.lock` naming `m0 0.1.0` from pypi.org, first build 12.6 s with no
warning, `smoke.sh`, six tests and every doctor check green; `m0 image`
NOT run (no docker daemon that day), so the published wheel's path through
`uv sync --frozen` in a builder is still unproven and falls to the first
scaffolded app's deploy. Step 6: 8 blocks passed against the published
package.
