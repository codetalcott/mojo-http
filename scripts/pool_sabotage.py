#!/usr/bin/env python3
"""Revert each rule in `mojo_pool.mojo`, each of the pool's job-entry rules
in `offload.mojo`, each of the loop's rules for a submit the executor's
channel refused (`offload.mojo`, `loop/offload.mojo`, `event_loop.mojo`;
SPEC L44) and the asyncio executor's in `asgi_executor.mojo`, and insist a
guard fails for every one.

Same idea as `shim_ownership.py --sabotage`: a guard nobody has broken on
purpose is a guard nobody knows works. The table is this file's; everything
around it -- anchors that must match exactly once, the restore, and what
counts as caught (a sabotage that does not compile is a miss, never a catch)
-- is `sabotage_lib.py`'s.

    python3 scripts/pool_sabotage.py
    python3 scripts/pool_sabotage.py --only "hold"     rules by label substring
"""

from __future__ import annotations

import sys
from pathlib import Path

from sabotage_lib import MojoRun, rule, run

POOL = Path("packages/m0-http/src/mojo_pool.mojo")
TEST = Path("packages/m0-http/test/test_mojo_pool.mojo")

# (label, old, new, linux_only) — each reverts one load-bearing rule.
#
# `linux_only` marks a rule whose breakage is INVISIBLE on macOS, so the suite
# genuinely cannot catch it here and reporting it as an uncovered gap would be
# noise. The three rules of a spawn the thread limit cuts short (SPEC E46) are
# among them: macOS does not enforce the address-space limit (RLIMIT_AS) the
# test that holds them sets, so it asserts on Linux only. The other is not a
# weakness in the test either: closing
# lane 0's write end wakes a blocked `recv` on macOS and does not on Linux
# (`OffloadPool.stop`'s docstring, which records the 20-minute CI timeout that
# established it). So a missing pill strands a thread only on Linux, where CI
# runs this file too. Since Mojo pool threads register (SPEC M22) a
# registered thread is pilled by name whatever count `stop` is given, so the
# pill count is caught by `test_stop_and_join_ends_every_thread_that_could_not_register`,
# which builds its pool under `M0_POOL_ELASTIC=0` to keep the threads on the
# lane socket where the count is load-bearing.
SABOTAGES = [
    (
        "completion never sent (the loop waits forever)",
        "        pool.put_response(slot, response^, raised)\n        pool.complete(slot)",
        "        pool.put_response(slot, response^, raised)",
        False,
    ),
    (
        "one pill too few (a thread parks forever)",
        "        if zero > 0:\n            pool.stop(zero, 0, deadline)",
        "        if zero > 1:\n            pool.stop(zero - 1, 0, deadline)",
        True,
    ),
    (
        "handler built once and shared instead of per thread",
        "    var handler = T.make(PoolContext(index, block.get(BLK_USER), lane, prefix))",
        "    var handler = T.make(PoolContext(0, block.get(BLK_USER), lane, prefix))",
        False,
    ),
    (
        "poison pill ignored (join never completes)",
        "        if job.kind == JOB_STOP:\n            break",
        "        if job.kind == JOB_STOP:\n            continue",
        False,
    ),
    # A spawn the thread limit cuts short (SPEC E46): the threads that never
    # started leave their lane's count, the started ones are what the join
    # waits for, and the pool is joinable at all.
    (
        "threads that never started still count on their lane",
        "                self._never_started(i)\n",
        "",
        True,
    ),
    (
        "the join counts threads that never started as failed",
        "        for i in range(self._spawned):\n            if self._set.status(i) != STATUS_OK:",
        "        for i in range(self.count):\n            if self._set.status(i) != STATUS_OK:",
        True,
    ),
    (
        "a pool cut short is not joinable (started only once all are)",
        "            self._spawned = i + 1\n            self.started = True\n",
        "            self._spawned = i + 1\n        self.started = True\n",
        True,
    ),
    # The hold seam (SPEC N11). Two rules, one each way: a stream that is
    # NOT a hold must still be refused (the head would promise a body
    # nothing writes), and a hold's frame must actually be sent (without it
    # the loop never subscribes the slot, and the client holds a stream
    # nothing feeds -- the smoke sees it as a publish that never arrives,
    # the unit test as an empty channel).
    (
        "an unheld streaming response is served instead of refused",
        "        if response.sse_streaming and not held:",
        "        if False and not held:",
        False,
    ),
    (
        "the hold frame is never sent (a stream nothing feeds)",
        "                if send_hold_frame(\n",
        "                if True or send_hold_frame(\n",
        False,
    ),
]


RULES = [rule(label, POOL, old, new, only_on="Linux" if linux_only else "")
         for label, old, new, linux_only in SABOTAGES]

OFFLOAD = Path("packages/m0-http/m0_server/offload.mojo")
OFFLOAD_TEST = Path("packages/m0-http/test/test_offload.mojo")

# The job tables hold an entry per job in flight, not per slot (#657, SPEC
# C26): each slot names its entry, and only the loop takes and gives entries
# back. Each rule reverted alone is a job reading or writing an entry it
# does not own, which `test_offload.mojo` must see.
ENTRY_SABOTAGES = [
    (
        "an entry given back when a thread takes the request (its answer lands nowhere)",
        "        var e = self._held_entry(slot)\n        return self.requests[e].take()",
        "        var e = self._held_entry(slot)\n        var r = self.requests[e].take()\n"
        "        self._release(slot)\n        return r^",
    ),
    (
        "accepting ignores the free entries",
        "            and self.pool()[].has_free_entry()\n",
        "",
    ),
    (
        "an entry given back still holding its answer",
        "        self.requests[e] = None\n        self.responses[e] = None\n"
        "        self.slot_entry[slot] = NO_ENTRY\n",
        "        self.requests[e] = None\n        self.slot_entry[slot] = NO_ENTRY\n",
    ),
    (
        "a slot keeps its index after its entry goes back (two jobs, one entry)",
        "        self.slot_entry[slot] = NO_ENTRY\n        self.free_entries.append(e)",
        "        self.free_entries.append(e)",
    ),
    (
        "park takes an entry without naming it",
        "            e = self.free_entries.pop()\n            self.slot_entry[slot] = Int32(e)\n",
        "            e = self.free_entries.pop()\n",
    ),
]

RULES += [rule(label, OFFLOAD, old, new, gate="offload")
          for label, old, new in ENTRY_SABOTAGES]

# A push beside threads that are all stuck in views wakes a sibling itself
# (SPEC E47). Each condition reverted alone is a request that waits out the
# threshold behind them again, or the crowd of threads trading the GIL that
# waking for a job's age brought back, and `test_offload.mojo` must see it.
STUCK_SABOTAGES = [
    (
        "a push never wakes beside stuck threads",
        "        if not watch.stuck(now, age_ns):\n            return False\n",
        "        return False\n",
    ),
    (
        "a job still in the ring at a look counts as taken",
        "        self.since_mark = self.pushed - pops\n",
        "        self.since_mark = 0\n",
    ),
    (
        "every job pushed before a look counts as taken",
        "        self.mark = pops\n        self.mark_ns = now\n",
        "        self.mark = self.pushed\n        self.mark_ns = now\n",
    ),
    (
        "an answered job stays among the fresh ones",
        "        if number >= self.known:\n            self.fresh -= 1\n",
        "",
    ),
    (
        "a thread between two jobs counts as stuck",
        "        return Int(busy) == watch.out\n",
        "        return True\n",
    ),
    (
        "a queued job is not among the fresh ones (a second wake for it)",
        "        self.fresh += 1\n        self.since_mark += 1\n",
        "        self.since_mark += 1\n",
    ),
    (
        "the stuck rule reaches a GIL-free lane",
        "                not from_push\n                and self.lane_watch",
        "                self.lane_watch",
    ),
    (
        "a thread waiting for the GIL counts as stuck",
        "                and not self._gil_waited()\n",
        "",
    ),
]

RULES += [rule(label, OFFLOAD, old, new, gate="offload")
          for label, old, new in STUCK_SABOTAGES]

BLOCKING = Path("packages/m0-wsgi/src/blocking_pool.mojo")
BLOCKING_TEST = Path("packages/m0-wsgi/test/test_blocking_pool.mojo")

# A ring of short jobs comes down to one thread (SPEC E48): the way out of
# two threads trading the GIL a slice at a time, which `submit` and
# `wake_aged` can start and nothing ended.
RULES += [rule(label, path, old, new, gate=gate) for label, path, gate, old, new in [
    (
        "a surplus thread never stands down",
        BLOCKING, "blocking",
        "                if yielded and not long_job and lane < 0:\n",
        "                if False:\n",
    ),
    (
        "a thread stands down in a lane of long views",
        BLOCKING, "blocking",
        "                if yielded and not long_job and lane < 0:\n",
        "                if yielded and lane < 0:\n",
    ),
    (
        "a thread stands down for a sibling on another mount's ring",
        BLOCKING, "blocking",
        "                if yielded and not long_job and lane < 0:\n",
        "                if yielded and not long_job:\n",
    ),
    (
        "a thread standing down takes the job it was leaving",
        OFFLOAD, "offload",
        "        if look and ring.pop(slot):\n",
        "        if ring.pop(slot):\n",
    ),
]]

LOOP_OFFLOAD = Path("packages/m0-http/m0_server/loop/offload.mojo")
EVENT_LOOP = Path("packages/m0-http/m0_server/event_loop.mojo")

# A batch the executor's channel refused is put back with one rebuild of the
# waiting queue and offered again only after a wait that doubles, or once a
# job comes back (SPEC L44). Retried every millisecond with a rebuild per
# request, the loop spent 66% of a core behind an application that blocked
# its own asyncio loop. Each rule reverted alone is that cost, or a wait
# that never ends, which `test_offload.mojo` must see.
REFUSAL_SABOTAGES = [
    (
        "a refused batch put back a request at a time (a rebuild each)",
        LOOP_OFFLOAD,
        "    st.offload.hold_waiting_first(back_slots^, back_requests^)\n",
        "    for back in range(len(back_slots)):\n"
        "        var at = len(back_slots) - 1 - back\n"
        "        var one = List[Int]()\n"
        "        one.append(back_slots[at])\n"
        "        var req = List[Optional[HTTPRequest]]()\n"
        "        req.append(Optional[HTTPRequest](back_requests[at].take()))\n"
        "        st.offload.hold_waiting_first(one^, req^)\n",
    ),
    (
        "what waits is offered while the refusal's wait runs",
        LOOP_OFFLOAD,
        "    if st.offload.backing_off(Int(perf_counter_ns())):\n        return\n",
        "",
    ),
    (
        "a job coming back leaves the refusal's wait running",
        LOOP_OFFLOAD,
        "    if len(st.offload.done_scratch) > 0:\n"
        "        # A job came back, so its executor is reading: what waits behind\n"
        "        # a refusal is offered at the bottom of this pass (SPEC L44).\n"
        "        st.offload.executor_read()\n",
        "",
    ),
    (
        "the loop looks again every millisecond while a refusal's wait runs",
        EVENT_LOOP,
        "        timeout = st.offload.wait_for_offer_ms(Int(perf_counter_ns()), timeout)\n",
        "        timeout = 1\n",
    ),
    (
        "no bound on the wait while a request waits with room",
        EVENT_LOOP,
        "    if timeout > 1 and st.offload.waiting_count() > 0 and st.offload.accepting():\n"
        "        timeout = st.offload.wait_for_offer_ms(Int(perf_counter_ns()), timeout)\n",
        "",
    ),
    (
        "a refusal in a row waits no longer than the first",
        OFFLOAD,
        "            self.retry_wait_ns = min(2 * self.retry_wait_ns, SUBMIT_RETRY_MAX_NS)\n",
        "            self.retry_wait_ns = SUBMIT_RETRY_FIRST_NS\n",
    ),
    (
        "the wait does not start again once the executor reads",
        OFFLOAD,
        "        self.retry_at_ns = 0\n        self.retry_wait_ns = 0\n\n    def backing_off",
        "        self.retry_at_ns = 0\n\n    def backing_off",
    ),
]

RULES += [rule(label, path, old, new, gate="offload")
          for label, path, old, new in REFUSAL_SABOTAGES]

EXECUTOR = Path("packages/m0-wsgi/src/asgi_executor.mojo")
EXECUTOR_TEST = Path("packages/m0-wsgi/test/test_executor_state.mojo")

# The asyncio executor keeps what a job needs in the pool's job entries and
# what a stream needs a slot (#682, SPEC C27); `test_executor_state.mojo`
# sees each. The third rule, that its own thread's handler sizes no stream
# tables, has no unit witness -- that handler is built on the executor's
# thread -- and `smoke-max-connections`' executor bound holds it: reverted,
# it read 431 B a slot against the bound of 360.
EXECUTOR_SABOTAGES = [
    (
        "the executor keeps a job's method a slot",
        '        self.methods = List[String](length=jobs, fill=String(""))\n',
        '        self.methods = List[String](length=capacity, fill=String(""))\n',
    ),
    (
        "an event on a slot with no job indexes the 101 table at -1",
        "    return e >= 0 and Bool(pending[e])\n",
        "    return Bool(pending[e])\n",
    ),
]

RULES += [rule(label, EXECUTOR, old, new, gate="executor")
          for label, old, new in EXECUTOR_SABOTAGES]

# A hang is a catch only once the compiler says the sabotaged source builds
# (sabotage_lib's timeout rule), so the timeout bounds a genuine hang.
GATES = {
    "": MojoRun(TEST, timeout=300),
    "offload": MojoRun(OFFLOAD_TEST, timeout=300),
    "blocking": MojoRun(
        BLOCKING_TEST, timeout=300,
        includes=("packages/m0-wsgi", "packages/m0-core", "packages/m0-http"),
    ),
    "executor": MojoRun(
        EXECUTOR_TEST, timeout=300,
        includes=("packages/m0-wsgi", "packages/m0-core", "packages/m0-http"),
    ),
}


def main(argv: list[str]) -> int:
    return run("sabotage-pool", RULES, GATES, argv)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
