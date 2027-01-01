#!/usr/bin/env python3
"""Break each rule behind the HTTP/2 rows (SPEC A18, A43, A44, C7, C20, C30, L42)
and insist the check that claims it fails.

HTTP/2 hides its faults well: a server that forgets a window, a goodbye or a
declared length answers every plain GET. So each rule here is broken on
purpose, and must be caught by the check named beside it: a unit test, or
one check of one arm of `h2_probe.py` or `h2_flood_probe.py`.

A probe's arm rebuilds `bin/m0serve` first, so this takes tens of minutes and
is a pre-release check, beside the other rebuilding harnesses. The tree and
the binary are put back on the way out (`sabotage_lib.py`).

    python3 scripts/h2_sabotage.py
    python3 scripts/h2_sabotage.py --only "goodbye"
"""

from __future__ import annotations

import os
import shutil
import sys
import tempfile
from pathlib import Path

from sabotage_lib import (DIAGNOSTIC, POE, Command, Gate, MojoRun, Outcome, last_line,
                          rule, run, run_command)

FORK = Path("packages/m0-http/m0_server")
HPACK = FORK / "h2/hpack.mojo"
CONN = FORK / "h2/conn.mojo"
REQUEST = FORK / "h2/request.mojo"
LOOP = FORK / "loop/h2.mojo"
OFFLOAD = FORK / "loop/offload.mojo"
RESPONSE = FORK / "loop/response.mojo"
STATE = FORK / "loop/state.mojo"
TIMERS = FORK / "loop/timers.mojo"
SHUTDOWN = FORK / "loop/shutdown.mojo"

UNIT = "test_h2_hpack"
HEADS = "test_h2_request"
DEPARTURES = "test_h2_departures"


def build() -> Outcome | None:
    """`bin/m0serve` from the tree as it stands; None once it built. The fork
    resolves from source, so nothing else needs building."""
    p = run_command([POE, "build-serve"], timeout=1800)
    if p.timed_out:
        return Outcome.unbuilt("`poe build-serve` timed out", p.output)
    if p.returncode != 0:
        said = DIAGNOSTIC.search(p.output)
        return Outcome.unbuilt(
            "`poe build-serve`: " + (said.group(0).strip() if said else last_line(p.output)),
            p.output)
    return None


class Probe(Gate):
    """Build, then some checks of one arm, judged by the arm's pass line."""

    def __init__(self, script: str, *args: str, passes: str):
        self.probe = Command([sys.executable, "scripts/" + script, "bin/m0serve", *args],
                             passes=passes, timeout=600)

    def run(self, texts) -> Outcome:
        return build() or self.probe.run(texts)


GATES = {
    UNIT: MojoRun("packages/m0-http/test/test_h2_hpack.mojo"),
    HEADS: MojoRun("packages/m0-http/test/test_h2_request.mojo"),
    DEPARTURES: MojoRun("packages/m0-http/test/test_h2_departures.mojo"),
}


# The `tls` arm's certificate, made when the harness runs and not on import.
PAIR = Path(tempfile.gettempdir()) / ("h2-sabotage-%d" % os.getpid())


def arm(name: str, check: str) -> dict:
    """The gate that is one check of `h2_probe.py`, and what it says."""
    key = "%s: %s" % (name, check)
    pair = [str(PAIR / f) for f in ("cert.pem", "key.pem")] if name == "tls" else ["-", "-"]
    GATES[key] = Probe("h2_probe.py", *pair, name, check, passes="h2_probe: %s OK" % name)
    return {"gate": key, "expect": key}


def flood(name: str) -> dict:
    GATES[name] = Probe("h2_flood_probe.py", name, passes="h2_flood_probe: OK")
    return {"gate": name, "expect": name + ": "}


def unit(test: str) -> dict:
    return {"gate": UNIT, "expect": test}


REFUSES = unit("test_what_the_rfc_refuses")
LOWERED = unit("test_a_lowered_limit_wants_an_update_first")
TOLD = {"gate": DEPARTURES, "expect": "test_only_a_request_still_out_is_told_of_its_client"}
ENDED = {"gate": DEPARTURES, "expect":
         "test_what_a_departed_client_s_request_began_is_ended_when_it_comes_back"}
ON = {"gate": DEPARTURES, "expect":
      "test_a_stream_goes_on_for_a_client_that_has_finished_sending"}
VECTORS = unit("test_every_block_of_appendix_c_both_ways")

RULES = [
    # --- HPACK (RFC 7541) ---
    rule("an integer over five more octets", HPACK,
         "        if shift >= 32:", "        if shift >= 42:", **REFUSES),
    rule("padding is ones", HPACK,
         "good = have < 8 and bits == ~(~UInt64(0) >> UInt64(have)) if have else True",
         "good = have < 8", **REFUSES),
    rule("padding is under eight bits", HPACK,
         "good = have < 8 and", "good = have < 64 and", **REFUSES),
    rule("EOS in a string", HPACK,
         "        if symbol == 256:\n            break\n", "",
         **REFUSES),
    rule("index 0", HPACK, "if index <= 0 or index", "if index < 0 or index", gate=UNIT),
    rule("a size update after a field", HPACK,
         "            if not add and first & 0x20:\n                return False",
         "            if False:\n                return False", **REFUSES),
    rule("a size update past the limit", HPACK, "or bound > self.limit\n", "\n", **REFUSES),
    rule("an update owed", HPACK,
         "        if self.lowest >= 0:\n            return False\n        while at < n:",
         "        while at < n:", **LOWERED),
    rule("the first update reaches the lowest", HPACK,
         "(self.lowest >= 0 and bound > self.lowest)", "False", **LOWERED),
    rule("32 octets an entry", HPACK,
         "comptime ENTRY_COST = 32", "comptime ENTRY_COST = 31", gate=UNIT),
    rule("an entry over the table's size empties it", HPACK,
         "            self._shrink(0)\n            return", "            return",
         **unit("test_the_table_evicts_from_its_oldest")),
    rule("a lower bound evicts", HPACK,
         "        self.bound = bound\n        self._shrink(bound)", "        self.bound = bound",
         gate=UNIT),
    rule("entries move with their bytes", HPACK,
         ".at -= UInt32(start)", ".at -= 0",
         **unit("test_what_stays_in_the_table_is_what_was_put_there")),
    rule("a secret stays one", HPACK,
         "first & 0xF0 == 0x10", "False", **unit("test_never_is_said_and_kept")),
    rule("the lowest bound is sent first", HPACK,
         "            write_int(to, self.lowest, 5, 0x20)\n        write_int",
         "            pass\n        write_int",
         **unit("test_a_lower_bound_is_told_to_the_peer_before_the_bound")),
    # --- a request's head (RFC 9113 8) ---
    rule("a field in capitals", REQUEST,
         " or 0x41 <= c <= 0x5A", "", gate=HEADS,
         expect="test_a_field_that_could_split_an_http_1_head_is_malformed"),
    rule("a line break in a value", REQUEST,
         "    return header_value_kind(value) != HEADER_VALUE_BREAKS", "    return True",
         gate=HEADS, expect="test_a_field_that_could_split_an_http_1_head_is_malformed"),
    rule("a Host that is not the authority", REQUEST,
         "                if not _same(headers.value_span(at), value):\n"
         "                    return MALFORMED\n", "",
         gate=HEADS, expect="test_host_may_stand_for_the_authority_and_may_not_differ"),
    # --- the exchange (A18) ---
    rule("a cookie's pieces are one field", REQUEST,
         'cookie += "; "', 'cookie += ", "',
         **arm("wsgi", "the request as the application sees it")),
    rule("an undeclared length is filled in", LOOP,
         "    if declared < 0:\n        # As a de-chunked",
         "    if declared < -9:\n        # As a de-chunked",
         **arm("wsgi", "bodies go up whole")),
    rule("a declared length is held to", LOOP,
         "    if declared >= 0 and declared != n:", "    if False:",
         **arm("wsgi", "a body that is not the length it declared")),
    rule("a declared body over the limit is refused", LOOP,
         "    if declared > st.config.max_request_body_size:", "    if declared > 1 << 40:",
         **arm("wsgi", "a body over the limit")),
    rule("100-continue is answered", LOOP,
         "            st.tls.h2.interim(s)", "            pass", **arm("wsgi", "a 100 continue")),
    rule("a 101 is no answer", RESPONSE,
         "    if is_h2_stream(fd_val) and response.status_code < 200:",
         "    if is_h2_stream(fd_val) and response.status_code < 100:",
         **arm("wsgi", "a 101 is no answer")),
    # --- flow control (A43) ---
    rule("a stream whose window opens is sent on", CONN,
         "        if s.stalled and s.window > 0:", "        if s.stalled and s.window > 1 << 30:",
         **arm("wsgi", "a window is kept to")),
    rule("a stream keeps to its window", CONN,
         "            min(self.streams[slot].window, self.conns[i].window),\n",
         "            min(1 << 30, self.conns[i].window),\n",
         **arm("wsgi", "a window is kept to")),
    rule("a stream keeps to its connection's window", CONN,
         "            min(self.streams[slot].window, self.conns[i].window),\n",
         "            min(self.streams[slot].window, 1 << 30),\n",
         gate=arm("wsgi", "bodies come down whole")["gate"]),
    # --- endings (A44) ---
    rule("a drain says goodbye", SHUTDOWN,
         "                st.tls.h2.goaway(i, 0)", "                pass", **arm("ends", "a drain")),
    rule("an idle connection is told", STATE,
         "                st.tls.h2.goaway(i, 0)", "                pass",
         **arm("ends", "an idle timeout")),
    rule("a connection has a request cap", LOOP,
         "(id + 1) // 2 >= st.config.max_keepalive_requests", "False",
         **arm("ends", "the request cap")),
    rule("a half-closed client gets its answers", LOOP,
         "            _hear_no_more(handler, backend, st, slot, fd_val, i)",
         "            _close_slot(handler, backend, st, slot, fd_val)",
         **arm("ends", "a half close")),
    rule("an unfinished request ends with its client", LOOP,
         "            or not st.tls.h2.streams[s].remote_done\n", "",
         **arm("ends", "a half close")),
    rule("a stalled upload ends with idle timeouts off", TIMERS,
         "(st.config.idle_timeout > 0 or is_h2_stream(st.slot_fds[s]))",
         "st.config.idle_timeout > 0", **arm("ends", "a stalled upload")),
    rule("an opening may come an octet at a time", LOOP,
         "    var want = PREFACE.as_bytes()\n    for k in",
         "    var want = PREFACE.as_bytes()\n    if n < 3:\n        return PREFACE_NO\n    for k in",
         **arm("tls", "the preface an octet at a time")),
    # --- a client that leaves with its request out (A44, L42) ---
    rule("an application is told its client has left", OFFLOAD,
         "            handler.peer_finished(s, pool.lane_of(s))", "            pass",
         **arm("asgi", "an application hears its client leave")),
    rule("and that it will send no more", LOOP,
         "        if st.offload.offloaded[s]:", "        if False:",
         **arm("asgi", "an application hears its client leave")),
    rule("when its job has been submitted", STATE,
         "        st.offload.departed.append(slot)",
         "        handler.peer_finished(slot, st.offload.pool()[].lane_of(slot))", **TOLD),
    rule("if it is still out", OFFLOAD,
         "            st.offload.offloaded[s]\n            and (", "            (", **TOLD),
    rule("and the slot is still its own", OFFLOAD,
         "(fd_val == UNUSED or is_h2_stream(fd_val) and st.tls.h2.is_deaf(s))", "True", **TOLD),
    rule("a stream begun for nobody ends", OFFLOAD,
         "        if streams:\n            handler.sse_slot_disconnected(slot)\n", "",
         **arm("wsgi", "a stream that begins when its client has left")),
    rule("a file opened for nobody is closed", OFFLOAD,
         "        if response.body_fd >= 0:\n            close_fd(response.body_fd)\n", "", **ENDED),
    rule("a stream begun for a client that hears no more ends", LOOP,
         "        if st.tls.h2.conns[i].deaf:\n            # A subscription", "        if False:\n            # A subscription",
         **arm("wsgi", "a stream that begins when its client has left")),
    # --- a stream behind its client's end (A44, A45) ---
    rule("a stream goes on for a client that sends no more", LOOP,
         "st.slot_sse[s] and not st.slot_outlasts_eof[s]", "st.slot_sse[s]",
         **arm("wsgi", "a half closed client gets its stream whole")),
    rule("and a subscription does not", LOOP,
         "st.slot_sse[s] and not st.slot_outlasts_eof[s]", "False",
         **arm("wsgi", "a half closed client gets its stream whole")),
    rule("its application is told", LOOP,
         "            handler.peer_finished(s, st.offload.pool()[].lane_of(s))", "            pass",
         **arm("asgi", "an application that stops for it leaves no whole answer")),
    rule("its end heard twice is not its leaving", LOOP,
         "        if take_socket_error(Fd(c_int(fd_val))) != 0:", "        if True:", **ON),
    rule("its leaving is", LOOP,
         "        if take_socket_error(Fd(c_int(fd_val))) != 0:", "        if False:",
         **arm("asgi", "and by its reset when nothing is sent")),
    rule("and is listened for after a write", LOOP,
         "        st.slot_idle_deadline[slot] = 0\n    _ = _arm_reads(backend, st, slot, fd_val)",
         "        st.slot_idle_deadline[slot] = 0\n    if not st.tls.h2.conns[i].deaf:\n"
         "        _ = _arm_reads(backend, st, slot, fd_val)", **ON),
    rule("what waits for a window then ends", LOOP,
         "            or st.tls.h2.is_stuck(s, i)\n", "",
         **arm("ends", "a stream its half closed client stopped")),
    rule("also where a piece filled it exactly", CONN,
         "            self.mark(i)  # which ends it, if it is stuck", "            pass",
         **arm("ends", "a stream its half closed client stopped")),
    # --- the streams' share (C20) ---
    rule("a connection that holds a stream counts with it", STATE,
         "    if is_h2_stream(fd_val) and st.tls.h2.held_by(slot) == 0:\n        more = 2\n"
         "    return st.streams_held + st.tls.h2.holding + more",
         "    return st.streams_held + more", **arm("ends", "streams leave room")),
    rule("and is given back with its last", CONN,
         "        if self.conns[i].held == 0:\n            self.holding -= 1",
         "        pass", **arm("ends", "streams leave room")),
    rule("a client refused its one stream is let go", RESPONSE,
         "            st.tls.h2.goaway(st.tls.h2.conn_at[st.tls.h2.streams[slot].conn], 0)",
         "            pass", **arm("ends", "streams leave room")),
    # --- floods (C7) ---
    rule("a reset is counted", CONN,
         "        if not self.conns[i].faults.spend():", "        if False:", **flood("rapid-reset")),
    rule("a frame that carries nothing is counted", CONN,
         "        if not self.conns[i].idles.spend():", "        if False:", **flood("ping")),
    rule("a header block has an end", LOOP,
         "    if len(st.tls.h2.conns[i].block) + len(payload) > BLOCK_LIMIT:", "    if False:",
         **flood("long-block")),
]


def finish(interrupted: bool) -> bool:
    """Leave `bin/m0serve` built from the restored tree."""
    if interrupted:
        print("bin/m0serve may still hold a sabotage: run `uv run poe build-serve`", flush=True)
        return False
    failed = build()
    if failed is not None:
        print("rebuilding from the restored tree FAILED: %s" % failed.detail, flush=True)
        return False
    return True


def main() -> int:
    made = run_command([sys.executable, "scripts/tls_cert.py", "valid", str(PAIR)], timeout=60)
    if made.returncode != 0:
        print("could not make a certificate:\n" + made.output)
        return 1
    try:
        return run("sabotage-http2", RULES, GATES, sys.argv[1:], finish=finish)
    finally:
        shutil.rmtree(PAIR, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
