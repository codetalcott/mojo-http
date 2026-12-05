# A live page: the run behind it

**These are the programs behind `Views.live`** (SPEC N62) and the figures in
[A live page](../../docs/MOJO_VIEWS.md#a-live-page).

- Nothing here is built by `build-all` or picked up by any `test-*` glob.
- The gate's own evidence is `packages/m0-http/test/test_live.mojo` and
  `test_host.mojo`'s `test_a_write_on_any_thread_reaches_every_loops_live_pages`.
- **Measured on:** one Apple M4, macOS 27.2.1, with the load generator on the
  same machine. Mojo 1.2.0 at `-O3`. The Go server was built by Go 1.26.0,
  which its `go.mod` asks for and Go 1.25.7 fetched; the client by Go 1.25.7.
  datastar-go 1.2.2, templ 0.3.1118, go-sqlite3 1.14.53, and Datastar 1.0.4
  in the browser.

## The question, written down before the first run

Can an m0 page be live with one line in its route table, and does it then
cost at most half the CPU of the better of Phoenix LiveView and Go +
Datastar, with updates arriving as soon?

- **The workload:** 5,000 tasks in a SQLite file, 50 in each of 100
  projects. 1,000 tabs, ten on each project's page. Ten renames a second for
  30 s, each of a random task, so ten tabs must show it. Three rounds in
  rotated order, and the medians.
- **Measured:** the server's CPU while the writes arrive, and the time from
  a rename's POST leaving to each tab receiving the new title. Also the bytes
  sent, the CPU with the tabs open and no writes, and memory.
- **Pass:** at most 0.5x the CPU, with a p99 no more than 1 ms or 10% above.
  At most 1.0x is a partial pass: the one line, and no claim of speed.
- **A run is void** if any tab misses a title.
- **GO+ doesn't decide the verdict.** If it uses less CPU than m0, the claim
  must say "without saying which pages a write affects", and by how much.
- **Phoenix LiveView was in the plan and wasn't run.** The permission check
  of the session that ran this refused to run its generator. The verdict is
  against Go alone, and so provisional.

## The arms

| arm | what it is |
|---|---|
| **m0** | `m0app/server.mojo`: the view, `v.live("/tasks")`, and `LIVE_INIT` in the page's shell |
| **GO** | `goapp/`, `MODE=docs`: Datastar's Go SDK as its examples use it. Each tab renders its page again on any change, and is sent it |
| **GO+** | `goapp/`, `MODE=hand`: one rendering a write, for the tabs of the project written, sent to them alone |
| **m0w** | m0 with `--workers 4`, added on 2026-12-05 to test the advice below |

`client/` opens the tabs and makes the writes, and `seed.py` writes the
database again before every run.

## The runs

| file | result |
|---|---|
| `results-2026-12-04.json` | **The registered run: a provisional pass.** An earlier build of `live.mojo`, which framed every answer and compared the frames, where the code as merged hashes the answer and frames only one that changed. Medians: m0 used 0.115 cores, GO 1.3095 and GO+ 0.0157; p99 m0 16.82 ms, GO 28.24, GO+ 2.04. No tab missed a title |
| `results-2026-12-05.json` | **The code as committed, run again** on the same machine and workload, and the figures the docs cite. Medians: m0 used 0.095 cores, GO 1.1373 and GO+ 0.0133; p99 m0 14.12 ms, GO 24.12, GO+ 1.63. m0 used 0.084 times GO's CPU, and GO+ 0.14 times m0's. No tab missed a title |
| `results-2026-12-05-workers.json` | **m0 on one loop and on four workers,** one round each, after `run.py` began counting the workers' CPU and memory (it had counted the parent's alone, which the earlier runs, on one process, didn't need). m0w used 0.2333 cores against m0's 0.1117, at a p99 of 12.14 ms against 15.93; its worst sample was 81.45 ms. No tab missed a title |
| `results-burst-2026-12-05.json` | **1,000 tabs connecting at once** (`burst.py`, below): five bursts of each arm, each way of connecting |

## What was found along the way

- **m0 refused 252 of 1,000 connections opened at once,** for plain pages
  as well as streams. Go refused none. With 0.2 ms between connections m0
  refused none, so the client waits that long for every arm. Every tab
  connects again at once after a deploy, so `burst.py` was written to find
  out why (`results-burst-2026-12-05.json`):
  - On macOS every listener's queue holds 128 connections, Go's too, and
    the kernel resets those that arrive past it (SPEC C12).
  - m0 on one loop renders each tab's page as it takes the connection, and
    falls behind 1,000 connections opened back to back: it refused 102 to
    316 of them in each of five bursts. Go on one core (`GOMAXPROCS=1`)
    refused 173 to 221. Go on all ten cores refused none.
  - The batch that admits new connections 16 at a time is not the cause:
    with it off (`M0_ACCEPT_BATCH=0`) m0 refused 155 to 200.
  - With `--workers 4`, m0 refused none in each of five bursts, for a
    stream or a whole page.
  - 1,000 connections started all together were refused in part by every
    server in some bursts, Go on ten cores included (0 to 26).
  - Linux's queue is 4,096 (C12), so there a burst of 1,000 should wait in
    it; not tried.
- **One sample of 9,000 took 329 ms,** in m0's second registered round.
  Unexplained.
- **Not run:** a write by another program, which reaches no tab; pool
  threads; Linux; htmx; pages that differ per user. More than one loop was
  run once, as four workers (`m0w`).

## Running them

Needs Go, and this repository's toolchain (`uv sync`). Each run takes a
few minutes, so three rounds of three arms take about half an hour:

```bash
out=$(mktemp -d)
experiments/live-pages/build.sh "$out"
python3 -I experiments/live-pages/run.py "$out" 3 300 mine    # rounds, writes, a name
```

`run.py` writes `results-mine.json` and a log for each arm into `$out`, and
prints the medians.

The bursts take about five minutes for five rounds of every arm:

```bash
python3 -I experiments/live-pages/burst.py "$out" 5 mine          # rounds, a name
```

`burst.py` starts a fresh server for each burst and writes
`results-burst-mine.json`. Its client closes each connection with a reset,
so no burst leaves the next one short of local ports.
