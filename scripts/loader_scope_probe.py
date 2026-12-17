"""Does an application under m0serve get the Mojo runtime's libraries?

On Linux every library the server binary needs is in the loader's global
scope, searched before any library the application opens. Mojo 1.3.0's
runtime carries zstd, zlib, liblzma and xxHash there and exports them, so
`import zlib` in a served application ran LLVM's copy until
`bundle_artifact.py` hid the exports (SPEC M32).

`--names` lists what there is to leak: every C name the TOOLCHAIN's copies of
the bundled libraries export, read before the bundler touched them. Inside a
served application, `leaked(names)` asks the loader which of them it answers
from the server's own `_lib/`, and that must be none. `CONTROL` is a name the
binary does import from the runtime, so it must be found there: without it an
empty answer could mean that nothing was looked at.

    python3 scripts/loader_scope_probe.py --names <_lib directory>
"""

import ctypes
import os
import sys

CONTROL = "KGEN_CompilerRT_AlignedAlloc"


class _DlInfo(ctypes.Structure):
    _fields_ = [
        ("file", ctypes.c_char_p),
        ("base", ctypes.c_void_p),
        ("symbol", ctypes.c_char_p),
        ("address", ctypes.c_void_p),
    ]


def owner(name):
    """The file the global scope answers `name` from, or None."""
    process = ctypes.CDLL(None)
    try:
        address = ctypes.cast(getattr(process, name), ctypes.c_void_p)
    except AttributeError:
        return None
    info = _DlInfo()
    if not process.dladdr(address, ctypes.byref(info)) or not info.file:
        return None
    return os.path.realpath(info.file.decode())


def leaked(names, lib):
    """Those of `names` answered from a file in `lib`."""
    prefix = os.path.realpath(lib) + os.sep
    return [n for n in names if (owner(n) or "").startswith(prefix)]


def toolchain_names(lib):
    """The C names the toolchain's copies of `lib`'s files export."""
    from binfmt import RUNTIME_PREFIXES, elf_symbols
    from bundle_artifact import modular_lib_dir

    names = set()
    source = modular_lib_dir()
    for base in sorted(os.listdir(lib)):
        original = os.path.join(source, base)
        if os.path.exists(original):
            names.update(
                s.name
                for s in elf_symbols(original)
                if s.exported and not s.name.startswith(("_Z", *RUNTIME_PREFIXES))
            )
    return sorted(names)


if __name__ == "__main__":
    if len(sys.argv) != 3 or sys.argv[1] != "--names":
        print(__doc__.strip().splitlines()[-1].strip(), file=sys.stderr)
        sys.exit(2)
    print("\n".join(toolchain_names(sys.argv[2])))
