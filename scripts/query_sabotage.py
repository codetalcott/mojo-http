#!/usr/bin/env python3
"""Break each rule of m0-sqlite's queries in turn (SPEC O35), and insist the
test that claims it fails.

Two of the rules are the compiler's, and no passing test can show those: a
borrowed `Write` can't run, and a query takes values or one struct. So
programs that break them are compiled first, after one that breaks nothing.

About a minute: four builds and nine `mojo run`s of one test file.

    python3 scripts/query_sabotage.py
    python3 scripts/query_sabotage.py --only reset
"""

from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path

from sabotage_lib import MojoRun, _sibling, rule, run

QUERY = Path("packages/m0-sqlite/src/query.mojo")
TESTS = Path("packages/m0-sqlite/test/test_query.mojo")

PROGRAM = """
from src import Connection, Read, Write, open_memory, prepared


struct Row(Copyable, Defaultable, Movable):
    var id: Int


struct Queries(Defaultable, Movable):
    var count: Read[Int, "SELECT count(*) FROM t"]
    var add: Write["INSERT INTO t (id) VALUES ({value})", {takes}]


def view({state}q: Queries) raises:
    _ = q.count.one()
    q.add.run({given})


def main() raises:
    var db = open_memory()
    db.execute("CREATE TABLE t (id INTEGER)")
    var q = prepared[Queries](db)
    view(q)
"""

# label, value, takes, state, given, what the compiler must say
CASES = [
    ("a query run from a state that is `mut`", "?1", "Int", "mut ", "7", ""),
    ("a `Write` run from a borrowed state", "?1", "Int", "", "7", "invalid use of mutating method"),
    ("a query that takes a struct and a value", ":id", "Row, Int", "mut ", "Row(), 7", "values or one struct, not both"),
    ("a query given what it doesn't take", "?1", "Int", "mut ", '"7"', "cannot be converted"),
]

RULES = [
    rule("reset: `one` ends its read transaction", QUERY,
         "            return _row[Self.Row](q)\n        finally:\n            q.reset()\n",
         "            return _row[Self.Row](q)\n        finally:\n            pass\n",
         gate="queries", expect="test_no_call_leaves_a_transaction_open"),
    rule("reset: `all` ends it after an error too", QUERY,
         "                out.append(_row[Self.Row](q))\n        finally:\n            q.reset()\n",
         "                out.append(_row[Self.Row](q))\n        finally:\n            pass\n",
         gate="queries", expect="test_no_call_leaves_a_transaction_open"),
    rule("null: a NULL is not 0 or nothing", QUERY,
         "    if kind == SQLITE_NULL:\n", "    if False:\n",
         gate="queries", expect="test_null_is_not_zero_or_blank"),
    rule("null: text is not a number", QUERY,
         "    if number and kind == SQLITE_TEXT:\n", "    if False:\n",
         gate="queries", expect="test_null_is_not_zero_or_blank"),
    rule("prepare: a `Read` changes nothing", QUERY,
         "            if not q._lib.stmt_readonly(q._handle):\n", "            if False:\n",
         gate="queries", expect="test_every_query_that_cannot_work_is_named"),
    rule("prepare: a `Write` answers no rows", QUERY,
         "            if q.column_count() > 0:\n", "            if False:\n",
         gate="queries", expect="test_every_query_that_cannot_work_is_named"),
    rule("prepare: columns are the row's fields, in order", QUERY,
         "            if q.column_name(i) != name:\n", "            if False:\n",
         gate="queries", expect="test_every_query_that_cannot_work_is_named"),
    rule("prepare: names are for a struct", QUERY,
         "            if count > 1 and _parameter_name(q, p).startswith(\":\"):\n", "            if False:\n",
         gate="queries", expect="test_every_query_that_cannot_work_is_named"),
]

GATES = {"queries": MojoRun(TESTS, includes=("packages/m0-sqlite",))}


def compile_cases() -> int:
    missed = 0
    with tempfile.TemporaryDirectory() as tmp:
        for i, (label, value, takes, state, given, says) in enumerate(CASES):
            src = Path(tmp) / f"case{i}.mojo"
            src.write_text(PROGRAM.format(value=value, takes=takes, state=state, given=given))
            built = subprocess.run(
                [_sibling("mojo"), "build", "-I", "packages/m0-sqlite", str(src), "-o", str(src.with_suffix(""))],
                capture_output=True, text=True, timeout=300,
            )
            right = (built.returncode == 0) == (not says) and says in built.stderr
            print(f"  {'caught ' if right else 'MISSED '}  {label}: {'refused' if says else 'compiles'}")
            if not right:
                missed += 1
                print(built.stderr[:600])
    return missed


def main(argv: list[str]) -> int:
    missed = 0 if argv else compile_cases()
    return run("sabotage-queries", RULES, GATES, argv) or (1 if missed else 0)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
