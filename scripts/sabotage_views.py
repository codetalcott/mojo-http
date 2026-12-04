#!/usr/bin/env python3
"""A reading view must not compile if it writes.

`Views.add_read` hands the state to a view BORROWED and `add_write` hands
it `mut`. That is the one thing this design gains over the Python it was
translated from, and it is a claim about what the compiler refuses — which
no passing test can demonstrate, because the counter-example is a file that
does not build.

So this is the shape `shim_ownership.py --sabotage` and `sabotage-spec`
use: state the rule, break it, and insist the toolchain notices. Three
cases, each compiled for real:

    control     a reading view that only reads          must COMPILE
    sabotage    the same view, writing to the state     must FAIL
    control     the same write, registered add_write    must COMPILE
    sabotage    a `mut` view handed to add_read         must FAIL

The third case is what stops the second passing for the wrong reason. If
`add_write` had the same borrowed signature, case two would fail and this
script would call it a win while the whole split did nothing. It has
already earned its keep once: with a stale `m0_http.mojoc` in the tree
every case failed to compile, and without the controls case two would
have read as a pass.

The fourth closes the other direction — the two tables must not accept
each other's views, or the split is a naming convention rather than a
type.

A form's fields are the same kind of claim (SPEC N59): one the struct does
not have, or that the control cannot fill, must fail, and the compiler must
say which. The control is the form written right.
"""

import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# The compiler beside this interpreter, never a bare `mojo`: under `poe
# canary` a child that reaches a different `mojo` than the venv's reports a
# nightly break as ".mojoc is newer than the compiler", and here that is
# every case failing to build — which only the two controls would surface.
# Same block as trailer_sabotage.py, pool_sabotage.py and fuzz_sabotage.py.
_SIBLING = Path(sys.executable).with_name("mojo")
MOJO = str(_SIBLING) if _SIBLING.exists() else (shutil.which("mojo") or "mojo")

PROGRAM = """
from m0_server.http import HTTPRequest, HTTPResponse
from m0_http import reply
from m0_http.views import Views


struct St(Movable):
    var n: Int

    def __init__(out self):
        self.n = 0


def a_view(req: HTTPRequest, params: List[String], {mut}st: St) raises -> HTTPResponse:
{body}
    return reply.html(String("ok"))


def main() raises:
    var v = Views[St]()
    v.{add}(String("GET"), String("/x"), a_view)
    _ = v.route_count()
"""

CASES = [
    ("a reading view that only reads", "", "    _ = st.n", "add_read", True),
    ("a reading view that writes", "", "    st.n += 1", "add_read", False),
    ("the same write, registered add_write", "mut ", "    st.n += 1", "add_write", True),
    ("a mut view registered as a read", "mut ", "    st.n += 1", "add_read", False),
]

FORM = """
from m0_http import Draft, Fields


struct Task(Fields):
    var title: String
    var hours: Int

    @staticmethod
    def fields(mut d: Draft[Self]):
        d.text["title"]("Title")
        {field}("Hours", 1, 60)


def main() raises:
    print({read}.label)
"""

FORM_CASES = [
    # label, the field, what a page reads, what the compiler must say
    ("a form whose fields the struct has", 'd.number["hours"]', 'Draft[Task]()["hours"]', ""),
    ("a field the struct doesn't have", 'd.number["huors"]', 'Draft[Task]()["hours"]', "Task has no field `huors`"),
    ("a number read into a String", 'd.number["title"]', 'Draft[Task]()["hours"]', "`title` is not an Int"),
    ("a page that misspells a field", 'd.number["hours"]', 'Draft[Task]()["huors"]', "Task has no field `huors`"),
]


def compile_case(source: str, out_dir: Path, name: str) -> tuple[bool, str]:
    src = out_dir / f"{name}.mojo"
    src.write_text(source)
    proc = subprocess.run(
        [
            MOJO, "build",
            "-I", "packages/m0-core/",
            "-I", "packages/m0-http/",
            str(src),
            "-o", str(out_dir / name),
        ],
        cwd=ROOT,
        capture_output=True,
        text=True,
    )
    return proc.returncode == 0, proc.stderr


def main() -> int:
    failures = []
    with tempfile.TemporaryDirectory() as td:
        out = Path(td)
        for i, (label, mut, body, add, must_compile) in enumerate(CASES):
            source = PROGRAM.format(mut=mut, body=body, add=add)
            ok, err = compile_case(source, out, f"case{i}")
            verdict = "compiles" if ok else "refused"
            if ok == must_compile:
                print(f"  ok        {label} -> {verdict}")
            else:
                want = "compile" if must_compile else "be refused"
                print(f"  MISMATCH  {label} -> {verdict}, expected to {want}")
                if err.strip():
                    first = err.strip().splitlines()[0]
                    print(f"            {first}")
                failures.append(label)

        for i, (label, field, read, says) in enumerate(FORM_CASES):
            ok, err = compile_case(FORM.format(field=field, read=read), out, f"form{i}")
            if ok == (not says) and says in err:
                print(f"  ok        {label} -> {'refused, saying so' if says else 'compiles'}")
            else:
                print(f"  MISMATCH  {label} -> {'compiles' if ok else 'refused'}, expected "
                      f"{says if says else 'to compile'!r}")
                print(f"            {err.strip()[:300]}")
                failures.append(label)

    if failures:
        print(f"sabotage-views: FAIL ({len(failures)} of {len(CASES) + len(FORM_CASES)})")
        return 1
    print("sabotage-views: a reading view cannot write, and a form names only fields its struct has")
    return 0


if __name__ == "__main__":
    # The counter-examples are programs nobody builds again: compile them into
    # a cache of the run's own, not the shared one, which never evicts.
    from sabotage_lib import throwaway_mojo_cache
    with throwaway_mojo_cache():
        sys.exit(main())
