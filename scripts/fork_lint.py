#!/usr/bin/env python3
"""Three mechanical defects of the lightbug fork, refused by text.

1. A variadic C function called through `external_call` without saying so,
   or outside its one wrapper. Darwin arm64 passes ALL variadic arguments on
   the stack, so a fixed-argument declaration (`external_call["shm_open",
   c_int, ptr, c_int, c_int]`) hands the callee stack garbage for its mode
   (review record LF17: a shared page created with mode 0o0, 0o1 and 0o744).
   `num_fixed_args=` is how `external_call` is told, and every call to a
   symbol in VARIADIC must pass it, by that name. SANCTIONED names the one
   file that may call each, because a program holds one declaration of a
   symbol: a second that differs, the stdlib's included, does not build. A
   new variadic call means a new SANCTIONED entry, and `c/fcntl.mojo`'s
   docstring names them all, which this checks.
   Scope: every `.mojo` under packages/, apps/, scripts/ and packaging/, since
   the ABI hazard is not the fork's alone. m0-sqlite and m0-postgres call C
   through `dlopen`, not `external_call`, and are outside what this reads.

   An `external_call` whose first argument is not a string literal (any
   quoting style) is refused too, since a `comptime` name would hide the
   symbol; DYNAMIC_ALLOWED lists exceptions (none).

2. A `[byte=` slice, however spaced or split across lines, in the fork
   (`packages/m0-http/m0_server/`) and in `packages/m0-http/src/`. It
   asserts a codepoint boundary at both ends, a trap rather than an error
   on a request's non-UTF-8 bytes (SPEC G14). ALLOWED_BYTE_SLICES lists the
   sites that are safe, each keyed by file and a snippet of the line (never
   a line number) with the reason its string cannot hold request bytes.
   It is empty: the fork holds no such slice. An entry that matches nothing
   is refused, so the list cannot rot.

3. A socket read or write in the event loop that bypasses its TLS layer
   (SPEC H9). Under `--tls-cert` a connection's bytes are OpenSSL's: a
   bare `send`, `recv`, `send_file`, `sendmsg` or `writev` on a client
   socket would put plaintext on the wire, or read ciphertext as a
   request. So `event_loop.mojo` and `loop/` call them only through
   `loop/tls.mojo` (`conn_send`, `conn_recv`, `conn_peek_ended`), and a
   call by bare name, or an `external_call` of one of those symbols, is
   refused elsewhere in the loop. ALLOWED_RAW_IO lists the sites that
   cannot reach a TLS connection, by file and snippet, with the reason;
   the one entry, `_pump_body_fd`'s `send_file`, is checked to follow the
   function's return into its TLS branch. An entry that matches nothing is
   refused. Scope: the loop alone. Elsewhere the fork sends bus datagrams,
   hand-off descriptors and pool frames, none of them a client's bytes.

Comments, docstrings and string literals are not code, and are not read.

    python3 scripts/fork_lint.py            # lint the tree
    python3 scripts/fork_lint.py --selftest # each rule refuses a planted
                                            # violation and passes a clean one
"""

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# libc functions declared variadic (`...`) in their headers.
VARIADIC = frozenset([
    "fcntl", "fcntl64", "open", "open64", "openat", "openat64", "creat64",
    "ioctl", "shm_open", "sem_open", "mq_open", "semctl", "msgctl", "prctl",
    "ptrace", "syscall", "printf", "fprintf", "dprintf", "sprintf",
    "snprintf", "scanf", "sscanf", "fscanf", "syslog", "execl", "execle",
    "execlp",
])

# variadic symbol -> the files (relative to ROOT) that may call it.
SANCTIONED = {
    "fcntl": ["packages/m0-http/m0_server/c/fcntl.mojo"],
    "shm_open": ["packages/m0-http/m0_server/c/process.mojo"],
    "syscall": ["packages/m0-http/m0_server/c/epoll.mojo"],
}

# The file whose docstring names every sanctioned symbol.
DOC_FILE = "packages/m0-http/m0_server/c/fcntl.mojo"

FORK = ("packages/m0-http/m0_server/", "packages/m0-http/src/")

# (file, snippet of the code line) -> why that string cannot hold request
# bytes. The fork holds none; src/ keeps the sites below.
ALLOWED_BYTE_SLICES = {
    ("packages/m0-http/src/reply.mojo", "HEX[byte=ch >> 4"):
        "HEX is a constant ASCII table, the index a nibble",
    ("packages/m0-http/src/reply.mojo", "HEX[byte=ch & 15"):
        "HEX is a constant ASCII table, the index a nibble",
    ("packages/m0-http/src/router.mojo", "HEX[byte=ch >> 4"):
        "HEX is a constant ASCII table, the index a nibble",
    ("packages/m0-http/src/router.mojo", "HEX[byte=ch & 15"):
        "HEX is a constant ASCII table, the index a nibble",
    ("packages/m0-http/src/static.mojo", "root[byte = : root.byte_length() - 1]"):
        "the mount's root is configuration, not request data, and the cut drops "
        "a trailing '/', so it lands on a codepoint boundary",
    ("packages/m0-http/src/static.mojo", "self.prefix[byte = : self.prefix.byte_length() - 1]"):
        "the mount's prefix is configuration, always ending in '/', which the "
        "cut drops: a codepoint boundary (both sites)",
}

# The event loop's files, where a client socket is read and written.
LOOP = ("packages/m0-http/m0_server/event_loop.mojo", "packages/m0-http/m0_server/loop/")
TLS_LAYER = "packages/m0-http/m0_server/loop/tls.mojo"
RAW_IO = ("send", "recv", "send_file", "sendmsg", "writev")

# (file, snippet of the code line) -> why that call never meets a TLS
# connection.
ALLOWED_RAW_IO = {
    ("packages/m0-http/m0_server/loop/response.mojo", "var r = send_file("):
        "`_pump_body_fd`'s plain branch: a TLS connection returns into "
        "`_pump_body_fd_tls` before it, which reads the file and writes it "
        "through the `SSL` (checked: GUARDED below)",
}

# (file, guard, call): in `file`, `guard` must come before `call` in the
# same function, so the allowed raw call cannot be reached under TLS.
GUARDED = [
    ("packages/m0-http/m0_server/loop/response.mojo",
     "return _pump_body_fd_tls(", "var r = send_file("),
]

# (file, snippet) of an `external_call` whose first argument is not a string
# literal -> why it is not a variadic symbol. Empty.
DYNAMIC_ALLOWED = {}

SCAN_DIRS = ["packages", "apps", "scripts", "packaging"]


def code_only(src, keep_strings):
    """`src` with comments and triple-quoted strings blanked (newlines
    kept, so line numbers hold), and with ordinary string literals blanked
    too unless `keep_strings`."""
    out = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if c == "#":
            while i < n and src[i] != "\n":
                out.append(" ")
                i += 1
        elif c in "\"'":
            q = c * 3
            if src.startswith(q, i):
                j = i + 3
                while j < n and not src.startswith(q, j):
                    j += 2 if src[j] == "\\" else 1
                j = min(j + 3, n)
                out.append("".join("\n" if ch == "\n" else " " for ch in src[i:j]))
                i = j
            else:
                j = i + 1
                while j < n and src[j] != c and src[j] != "\n":
                    j += 2 if src[j] == "\\" else 1
                j = min(j + 1, n)
                seg = src[i:j]
                out.append(seg if keep_strings else " " * len(seg))
                i = j
        else:
            out.append(c)
            i += 1
    return "".join(out)


_CALL = re.compile(r"external_call\s*\[")


_ALIAS = re.compile(r"\bexternal_call\s+as\b|=\s*external_call\b(?!\s*\[)")


def first_argument(src, pos):
    """The first argument of the bracket opened just before `pos`: ("lit",
    name) for a string literal in any quoting style, else ("expr", text)."""
    pos += len(src[pos:]) - len(src[pos:].lstrip())
    for q in ('"""', "'''", '"', "'"):
        if src.startswith(q, pos):
            end = src.find(q, pos + len(q))
            if end > 0:
                rest = src[end + len(q):].lstrip()
                if rest[:1] in (",", "]"):
                    return "lit", src[pos + len(q):end]
                break
    m = re.match(r"[^,\]]*", src[pos:])
    return "expr", " ".join(m.group(0).split())


_FIXED = re.compile(r"\bnum_fixed_args\s*=")


def bracket(mask, pos):
    """The text from `pos`, just past a `[`, to the `]` that closes it."""
    depth = 1
    for i in range(pos, len(mask)):
        depth += (mask[i] == "[") - (mask[i] == "]")
        if depth == 0:
            return mask[pos:i]
    return mask[pos:]


def check_variadic(rel, src, dynamic_allowed=None):
    """Findings for one file: variadic `external_call`s that do not pass
    `num_fixed_args`, or sit outside SANCTIONED, and calls whose first argument is not a string literal (a name held in
    a `comptime` constant would hide the symbol), unless allowed."""
    dynamic_allowed = DYNAMIC_ALLOWED if dynamic_allowed is None else dynamic_allowed
    # Comments, docstrings and strings blanked to find real call sites; the
    # same offsets in `src` give the argument.
    mask = code_only(src, keep_strings=False)
    found = []
    for m in _CALL.finditer(mask):
        line = mask.count("\n", 0, m.start()) + 1
        kind, val = first_argument(src, m.end())
        if kind == "expr":
            text = src.split("\n")[line - 1]
            if not any(k[0] == rel and k[1] in text for k in dynamic_allowed):
                found.append(
                    f"{rel}:{line}: external_call[{val}...] -- the symbol is not a string "
                    f"literal, so this lint cannot tell whether it is variadic; spell it "
                    f"as a literal, or allow it in scripts/fork_lint.py DYNAMIC_ALLOWED "
                    f"with its reason"
                )
        elif val in VARIADIC:
            if not _FIXED.search(bracket(mask, m.end())):
                found.append(
                    f"{rel}:{line}: external_call[\"{val}\"] -- `{val}` is variadic and "
                    f"Darwin arm64 passes variadic arguments on the stack; say how many "
                    f"are fixed, external_call[\"{val}\", ..., num_fixed_args=n]"
                )
            if rel not in SANCTIONED.get(val, []):
                found.append(
                    f"{rel}:{line}: external_call[\"{val}\"] -- a program holds one "
                    f"declaration of a C symbol; call the wrapper that has it, or name "
                    f"this file in scripts/fork_lint.py SANCTIONED"
                )
    for m in _ALIAS.finditer(mask):
        line = mask.count("\n", 0, m.start()) + 1
        text = src.split("\n")[line - 1]
        if not any(k[0] == rel and k[1] in text for k in dynamic_allowed):
            found.append(
                f"{rel}:{line}: `external_call` is aliased or re-bound, which hides its "
                f"calls from this lint; call it by its name, or allow the line in "
                f"scripts/fork_lint.py DYNAMIC_ALLOWED with its reason"
            )
    return found


_BYTE = re.compile(r"\[\s*byte\s*=")


def check_byte_slices(rel, src, allowed):
    """Findings for one file: `[byte=` in code (whatever the spacing, even
    split across lines) outside `allowed`; also the keys of `allowed` this
    file matched, to retire the stale."""
    code = code_only(src, keep_strings=False)
    lines = code.split("\n")
    found, used = [], set()
    for m in _BYTE.finditer(code):
        ln = code.count("\n", 0, m.start()) + 1
        text = lines[ln - 1]
        key = next((k for k in allowed if k[0] == rel and k[1] in text), None)
        if key:
            used.add(key)
        else:
            found.append(
                f"{rel}:{ln}: `[byte=` slice -- it asserts a codepoint boundary, a trap "
                f"on a request's non-UTF-8 bytes (SPEC G14); slice as "
                f"String(unsafe_from_utf8=s.as_bytes()[a:b]), or allow it in "
                f"scripts/fork_lint.py ALLOWED_BYTE_SLICES with its reason"
            )
    return found, used


_RAW = re.compile(r"(?<![\w.])(" + "|".join(RAW_IO) + r")\s*\(")
_RAW_EXTERNAL = re.compile(
    r"external_call\s*\[\s*[\"']{1,3}(" + "|".join(RAW_IO + ("write", "read")) + r")[\"']")


def check_raw_io(rel, src, allowed):
    """Findings for one loop file: a raw socket call outside `allowed`; and
    the keys of `allowed` it matched."""
    if not rel.startswith(LOOP) or rel == TLS_LAYER:
        return [], set()
    code = code_only(src, keep_strings=True)
    bare = code_only(src, keep_strings=False)
    lines = code.split("\n")
    found, used = [], set()
    hits = [(m.start(), m.group(1)) for m in _RAW.finditer(bare)]
    hits += [(m.start(), m.group(1)) for m in _RAW_EXTERNAL.finditer(code)]
    for pos, name in sorted(hits):
        ln = code.count("\n", 0, pos) + 1
        text = lines[ln - 1]
        key = next((k for k in allowed if k[0] == rel and k[1] in text), None)
        if key:
            used.add(key)
        else:
            found.append(
                f"{rel}:{ln}: `{name}` on a socket in the event loop -- under TLS it "
                f"bypasses the `SSL` (SPEC H9); go through loop/tls.mojo's conn_send, "
                f"conn_recv or conn_peek_ended, or allow it in scripts/fork_lint.py "
                f"ALLOWED_RAW_IO with the reason it never meets a TLS connection"
            )
    return found, used


def check_guarded(rel, src, guarded):
    """Each GUARDED call in `rel` follows its guard within one function."""
    out = []
    code = code_only(src, keep_strings=True)
    for f, guard, call in guarded:
        if f != rel:
            continue
        at = code.find(call)
        if at < 0:
            out.append(f"{rel}: GUARDED names `{call}`, which is not there")
            continue
        start = code.rfind("\ndef ", 0, at)
        if code.find(guard, max(start, 0), at) < 0:
            out.append(
                f"{rel}: `{call}` is not preceded by `{guard}` in its function: a TLS "
                f"connection could reach it (SPEC H9)"
            )
    return out


def mojo_files(root):
    for d in SCAN_DIRS:
        base = root / d
        if base.is_dir():
            for p in sorted(base.rglob("*.mojo")):
                if not any(part in (".pixi", ".venv", "node_modules") for part in p.parts):
                    yield p


def check_docstring(doc_src):
    doc = doc_src.split('"""')[1] if doc_src.count('"""') >= 2 else ""
    return [
        f"{DOC_FILE}: the module docstring does not name `{sym}`, a variadic "
        f"symbol SANCTIONED lets the program call"
        for sym in SANCTIONED
        if sym not in doc
    ]


def lint(root):
    problems, used = [], set()
    for p in mojo_files(root):
        rel = p.relative_to(root).as_posix()
        src = p.read_text(encoding="utf-8", errors="replace")
        problems += check_variadic(rel, src)
        if rel.startswith(FORK):
            f, u = check_byte_slices(rel, src, ALLOWED_BYTE_SLICES)
            problems += f
            used |= u
        f, u = check_raw_io(rel, src, ALLOWED_RAW_IO)
        problems += f
        used |= u
        problems += check_guarded(rel, src, GUARDED)
    for key in ALLOWED_BYTE_SLICES:
        if key not in used:
            problems.append(f"ALLOWED_BYTE_SLICES entry {key} matches no line: delete it")
    for key in ALLOWED_RAW_IO:
        if key not in used:
            problems.append(f"ALLOWED_RAW_IO entry {key} matches no line: delete it")
    for f, _, _ in GUARDED:
        if not (root / f).is_file():
            problems.append(f"GUARDED names {f}, which does not exist")
    for rels in SANCTIONED.values():
        for rel in rels:
            if not (root / rel).is_file():
                problems.append(f"SANCTIONED names {rel}, which does not exist")
    doc = root / DOC_FILE
    if doc.is_file():
        problems += check_docstring(doc.read_text(encoding="utf-8"))
    return problems


def selftest():
    fails = []

    def expect(name, got, want):
        if bool(got) != want:
            fails.append(f"{name}: expected {'a finding' if want else 'none'}, got {got}")

    fixed_shm = (
        'def f(name: String):\n'
        '    return external_call[\n'
        '        "shm_open", c_int, Int, c_int, c_int\n'
        '    ](0, 1, 2)\n'
    )
    f = check_variadic("packages/m0-http/m0_server/c/socket.mojo", fixed_shm)
    expect("fixed-argument shm_open outside its wrapper", f, True)
    expect("... and it names the line", f and ":2:" in f[0], True)
    process = "packages/m0-http/m0_server/c/process.mojo"
    expect("fixed-argument shm_open in its own file", check_variadic(process, fixed_shm), True)
    expect("shm_open declared variadic in its own file",
           check_variadic(process, fixed_shm.replace("Int, c_int, c_int", "num_fixed_args=2")), False)
    expect("shm_open declared variadic elsewhere",
           check_variadic("apps/x/a.mojo", fixed_shm.replace("Int, c_int, c_int", "num_fixed_args=2")), True)
    expect("num_fixed_args on another call of the same line",
           check_variadic(process, 'external_call["shm_open", c_int, type_of(p[0])](f[num_fixed_args=2]())'), True)
    expect("num_fixed_args only in a comment",
           check_variadic(process, 'external_call["shm_open", c_int  # num_fixed_args=2\n]()'), True)
    expect("fcntl in the wrong file",
           check_variadic("apps/x/a.mojo", 'external_call["fcntl", c_int, c_int, c_int]()'), True)
    expect("open in an app",
           check_variadic("apps/x/a.mojo", 'external_call["open", c_int, Int]()'), True)
    expect("ioctl in a test",
           check_variadic("packages/m0-http/test/t.mojo", 'external_call["ioctl", c_int]()'), True)
    expect("syscall in its own file",
           check_variadic("packages/m0-http/m0_server/c/epoll.mojo",
                          'external_call["syscall", Int, num_fixed_args=1]()'), False)
    expect("syscall elsewhere",
           check_variadic("packages/m0-http/m0_server/c/socket.mojo", 'external_call["syscall", Int]()'), True)
    for name, call in [
        ("single-quoted", "external_call['shm_open', c_int]()"),
        ("triple-quoted", 'external_call["""shm_open""", c_int]()'),
        ("triple-single-quoted", "external_call[\'\'\'open\'\'\', c_int]()"),
        ("a comptime constant", "comptime S = 'x'\nvar r = external_call[S, c_int]()"),
        ("a name on the next line", 'external_call[\n    "shm_open", c_int]()'),
    ]:
        expect("evasion: " + name, check_variadic("apps/x/a.mojo", call), True)
    for name, call in [
        ("a concatenated name", 'external_call["sh" + "m_open", c_int]()'),
        ("adjacent literals", 'external_call["sh" "m_open", c_int]()'),
        ("an aliased import", "from std.ffi import external_call as ec\nec['open', c_int]()"),
        ("a comptime re-binding", "comptime ec = external_call\n"),
    ]:
        expect("evasion: " + name, check_variadic("apps/x/a.mojo", call), True)
    expect("a plain import is fine",
           check_variadic("apps/x/a.mojo", "from std.ffi import c_int, external_call, get_errno\n"), False)
    expect("a literal non-variadic in single quotes",
           check_variadic("apps/x/a.mojo", "external_call['socket', c_int]()"), False)
    expect("a non-literal call allowed with a reason",
           check_variadic("apps/x/a.mojo", "external_call[S, c_int]()",
                          {("apps/x/a.mojo", "S, c_int"): "r"}), False)
    expect("a fixed-arity symbol",
           check_variadic("apps/x/a.mojo", 'external_call["socketpair", c_int, c_int]()'), False)
    expect("a variadic name in a comment",
           check_variadic("apps/x/a.mojo", '# external_call["open", c_int]()\n'), False)
    expect("a variadic name in a docstring",
           check_variadic("apps/x/a.mojo", '"""\nexternal_call["open", c_int]()\n"""\n'), False)
    expect("a name that merely starts with a variadic one",
           check_variadic("apps/x/a.mojo", 'external_call["opendir", c_int]()'), False)

    bad = 'def g(target: String):\n    return String(target[byte=1:3])\n'
    f, _ = check_byte_slices("packages/m0-http/m0_server/uri.mojo", bad, {})
    expect("a [byte= slice of a request string", f, True)
    expect("... and it names the line", f and ":2:" in f[0], True)
    expect("a slice in a comment",
           check_byte_slices("f.mojo", "# never s[byte=a:b]\n", {})[0], False)
    expect("a slice in a docstring",
           check_byte_slices("f.mojo", '"""never s[byte=a:b]"""\nx = 1\n', {})[0], False)
    expect("a slice in a string literal",
           check_byte_slices("f.mojo", 'var s = "[byte=" + x\n', {})[0], False)
    expect("a clean byte slice",
           check_byte_slices("f.mojo", "var s = String(unsafe_from_utf8=b[1:3])\n", {})[0], False)
    for name, sl in [
        ("a space after the bracket", "x = s[ byte=1:3]"),
        ("a space before the equals", "x = s[byte =1:3]"),
        ("both", "x = s[ byte = 1:3]"),
        ("split across lines", "x = s[\n    byte=1:3]"),
    ]:
        f, _ = check_byte_slices("f.mojo", sl + "\n", {})
        expect("evasion: " + name, f, True)
    allowed = {("f.mojo", "HEX[byte="): "a constant table"}
    f, used = check_byte_slices("f.mojo", "out += HEX[byte=1:2]\n", allowed)
    expect("an allowlisted constant-table slice", f, False)
    expect("... marks its entry used", len(used) == 1, True)
    f, _ = check_byte_slices("g.mojo", "out += HEX[byte=1:2]\n", allowed)
    expect("an allowlist key is per file", f, True)
    loop = "packages/m0-http/m0_server/loop/streams.mojo"
    for name, call in [
        ("a bare send", "    _ = send(RawFileDescriptor(c_int(fd)), Span(b), 0)\n"),
        ("a bare recv", "    var n = recv(fd, Span(buf), 0)\n"),
        ("a sendfile", "    var r = send_file(fd, body, 0, n)\n"),
        ("a spaced call", "    _ = send (fd, b, 0)\n"),
        ("a declared write", '    _ = external_call["write", Int](fd, p, n)\n'),
        ("a declared send in single quotes", "    _ = external_call['send', Int](fd, p, n, 0)\n"),
    ]:
        f, _ = check_raw_io(loop, call, {})
        expect("raw io: " + name, f, True)
    f, _ = check_raw_io("packages/m0-http/m0_server/event_loop.mojo", "    _ = send(fd, b, 0)\n", {})
    expect("raw io in event_loop.mojo", f, True)
    for name, call in [
        ("conn_send", "    _ = conn_send(st.tls, slot, fd, Span(b))\n"),
        ("a method named send", "    _ = st.accept_share.send(target, fd)\n"),
        ("a send in a comment", "    # never send(fd, b, 0)\n"),
        ("a send in a string", '    print("send(fd)")\n'),
    ]:
        f, _ = check_raw_io(loop, call, {})
        expect("raw io, clean: " + name, f, False)
    expect("raw io in the TLS layer",
           check_raw_io(TLS_LAYER, "    return send(fd, b, 0)\n", {})[0], False)
    expect("raw io outside the loop",
           check_raw_io("packages/m0-http/m0_server/offload_wire.mojo", "    _ = send(fd, b, 0)\n", {})[0],
           False)
    allowed = {(loop, "var r = send_file("): "r"}
    f, used = check_raw_io(loop, "    var r = send_file(fd, b, 0, n)\n", allowed)
    expect("an allowlisted raw call", f, False)
    expect("... marks its entry used", len(used) == 1, True)
    g = [(loop, "return tls_path(", "var r = send_file(")]
    expect("a guarded call with its guard",
           check_guarded(loop, "def p():\n    if t:\n        return tls_path(x)\n    var r = send_file(fd)\n", g),
           False)
    expect("a guarded call without its guard",
           check_guarded(loop, "def p():\n    var r = send_file(fd)\n", g), True)
    expect("a guard in another function",
           check_guarded(loop, "def q():\n    return tls_path(x)\n\ndef p():\n    var r = send_file(fd)\n", g),
           True)
    expect("a docstring missing a sanctioned symbol", check_docstring('"""fcntl only"""'), True)
    expect("a docstring naming them all",
           check_docstring('"""' + " ".join(SANCTIONED) + '"""'), False)
    if fails:
        print("fork_lint selftest FAILED:\n  " + "\n  ".join(fails))
        return 1
    print("fork_lint selftest: every rule refuses its planted violation and passes a clean sample")
    return 0


def main(argv):
    if "--selftest" in argv:
        return selftest()
    problems = lint(ROOT)
    if problems:
        print("fork_lint: " + str(len(problems)) + " finding(s)")
        for p in problems:
            print("  " + p)
        return 1
    print("fork_lint: no variadic C symbol called undeclared or outside its wrapper, no `[byte=` slice in the fork,"
          " no socket call in the event loop past its TLS layer")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
