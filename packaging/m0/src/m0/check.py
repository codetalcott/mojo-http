"""`m0 check`: type-check every function under `src/`, called or not.

`mojo build` checks `server.mojo` whole, and in the modules it imports only
what is called: a misspelled method in a view not yet routed builds, and so
does a malformed `def`. `mojo precompile` type-checks every body in a package and
links nothing, so this is also the fast answer to most mistakes. It
instantiates nothing either: a failing `comptime assert` is a build's to
find.

An application is not a package -- `src/` has no `__init__.mojo`, its
modules import each other by bare name, and `server.mojo` has a `main`,
which a package may not -- so what is compiled is a copy, made into one in
a temporary directory and deleted after. Two things keep the compiler's
output about the application:

- `main` is renamed to a name of the same LENGTH, so a column is the column
  in the file it came from;
- the copy's path is put back to `src/` in what the compiler prints.

Bare imports still resolve from `src/` itself, as a build's do.
"""

import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

from m0 import checks, paths

# A bare `from app import State` would find a package named `app` before the
# application's own `app.mojo`, so this is a name no application gives a module.
PACKAGE = "_m0_check"

_MAIN = re.compile(r"^def main\(", re.M)


def as_package(src, package):
    """Copy the application at `src` to `package`, as a package."""
    shutil.copytree(src, package, ignore=shutil.ignore_patterns(".*"))
    (package / "__init__.mojo").touch()
    entry = package / paths.ENTRY.name
    entry.write_text(_MAIN.sub("def _app(", entry.read_text(encoding="utf-8")),
                     encoding="utf-8")


def run(args):
    project = args.project
    failed = checks.preflight(project, skip=("c-compiler",))
    if failed is not None:
        return checks.refuse(failed)

    with tempfile.TemporaryDirectory(prefix="m0-check-") as tmp:
        tmp = Path(tmp).resolve()
        package = tmp / PACKAGE
        as_package(project / paths.ENTRY.parent, package)
        done = subprocess.run(
            [str(paths.mojo_bin()), "precompile", str(package),
             "-I", str(paths.ENTRY.parent),
             "-I", str(paths.include_root()),
             "-o", str(tmp / f"{PACKAGE}.mojoc")],
            cwd=project, env=paths.toolchain_env(),
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
    sys.stderr.write(done.stdout.replace(f"{package}/", f"{paths.ENTRY.parent}/"))
    if done.returncode != 0:
        return 1
    print("m0 check: every function in src/ type-checks")
    return 0
