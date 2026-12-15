"""POSIX process management FFI for multi-worker fork.

Usage:
    var pid = fork()
    if pid == 0:
        # child process
        _run_worker()
        process_exit(0)
    # parent: pid > 0
    var (child_pid, status) = waitpid_blocking(pid)
"""

from std.memory.alloc import unsafe_alloc
from std.ffi import ErrNo, c_int, c_ssize_t, external_call, get_errno

from m0_server.c.aliases import ExternalMutPointer
from m0_server.c.socket_error import SysError


def _fork() -> c_int:
    """Raw fork() syscall."""
    return external_call["fork", c_int]()


def _waitpid(
    pid: c_int, status: ExternalMutPointer[c_int], options: c_int,
) -> c_int:
    """Raw waitpid() syscall."""
    return external_call[
        "waitpid", c_int, type_of(pid), type_of(status), type_of(options),
    ](pid, status, options)


def _exit_raw(status: c_int):
    """Raw _exit() syscall — immediate process termination, no atexit handlers."""
    external_call["_exit", NoneType, c_int](status)


def _getpid() -> c_int:
    """Raw getpid() syscall."""
    return external_call["getpid", c_int]()


def fork() raises SysError -> Int:
    """Fork the current process.

    Returns:
        0 in the child process, child PID (> 0) in the parent.

    Raises:
        SysError: `fork` and its errno (EAGAIN at the process limit).
    """
    var pid = _fork()
    if pid == -1:
        raise SysError("fork", get_errno())
    return Int(pid)


def waitpid_blocking(pid: Int) raises SysError -> Tuple[Int, Int]:
    """Wait for a specific child process to exit (blocking).

    Args:
        pid: Child PID to wait for, or -1 for any child.

    Returns:
        (child_pid, exit_status) tuple.

    Raises:
        SysError: `waitpid` and its errno, for any failure but EINTR.
    """
    # Freed below; `unsafe_alloc` is the non-Layout allocator (std.memory.alloc).
    var status = unsafe_alloc[c_int](count=1)
    var result = _waitpid(c_int(pid), status, c_int(0))
    # EINTR is not a failure: a caught signal interrupted the wait and there is
    # still a child to reap. Only reachable since the supervisor started
    # catching SIGTERM, and only on a platform whose signal(2) does not set
    # SA_RESTART — but a supervisor that died with "(errno 4)" on shutdown
    # would be a maddening thing to debug.
    var err = get_errno()
    while result == -1 and err == ErrNo.EINTR:
        result = _waitpid(c_int(pid), status, c_int(0))
        err = get_errno()
    if result == -1:
        var errno = get_errno()
        status.unsafe_free()
        raise SysError("waitpid", errno)
    var status_val = Int(status[unsafe_offset=0])
    status.unsafe_free()
    return (Int(result), status_val)


comptime WNOHANG = 1
"""`waitpid` option: report a stopped or exited child, but never block.

The same value on macOS and Linux, and on every other POSIX in practice —
it is one of the handful of constants the standard fixes rather than leaves
to the implementation.
"""


def waitpid_nonblocking() raises SysError -> Tuple[Int, Int]:
    """Reap one exited child if there is one; otherwise return immediately.

    Returns:
        `(child_pid, exit_status)` for a child that has exited, `(0, 0)` when
        children exist but none has exited, and `(-1, 0)` when there are no
        children left to wait for (`ECHILD`).

    Raises:
        SysError: `waitpid WNOHANG` and its errno, if `waitpid()` fails
            for any other reason.

    The blocking twin is the right call for a supervisor whose only job is
    to outlive its workers. A supervisor that must also do something on a
    timer — watch files, for one — cannot afford to be parked in `wait`, so
    it polls with this and sleeps between passes. `ECHILD` is a return value
    rather than an error for the same reason: to a poller it means "nothing
    left to supervise", which is an ordinary end of the loop.
    """
    # A stack local rather than a heap allocation, unlike the blocking twin:
    # a poller calls this several times a second for the life of the process,
    # and an allocation freed on every return is the wrong shape for that.
    var status = c_int(0)
    # The origin has to be erased for the FFI signature; the round trip
    # through the address is the idiom this repo already uses for that.
    var local = Pointer(to=status)
    var status_ptr = Pointer[c_int, MutUntrackedOrigin](
        unsafe_from_address=Pointer(to=local).unsafe_bitcast[Int]()[]
    )
    var result = _waitpid(c_int(-1), status_ptr, c_int(WNOHANG))
    var err = get_errno()
    while result == -1 and err == ErrNo.EINTR:
        result = _waitpid(c_int(-1), status_ptr, c_int(WNOHANG))
        err = get_errno()
    if result == -1:
        if err == ErrNo.ECHILD:
            return (-1, 0)
        raise SysError("waitpid WNOHANG", err)
    return (Int(result), Int(status))


def process_exit(status: Int):
    """Immediately terminate the current process.

    Uses _exit() (not exit()) to avoid flushing stdio buffers that
    belong to the parent process after fork().
    """
    _exit_raw(c_int(status))


def getpid() -> Int:
    """Return the PID of the current process."""
    return Int(_getpid())


# --- Signal management ---

comptime SIGTERM = 15
comptime SIGINT = 2
comptime SIGKILL = 9
"""The signal a process cannot catch, block or ignore.

Only ever the second half of a pair here: a supervisor asks with SIGTERM,
waits out a drain deadline, and uses this on whatever is still standing.
"""

comptime _SIG_ERR = -1
"""What signal(2) returns when it refuses — SIGKILL and SIGSTOP always do."""


def _kill(pid: c_int, sig: c_int) -> c_int:
    """Raw kill() syscall."""
    return external_call["kill", c_int, c_int, c_int](pid, sig)


def kill_process(pid: Int, signal: Int) -> Bool:
    """Send a signal to a process. Returns True on success."""
    return Int(_kill(c_int(pid), c_int(signal))) == 0


def was_signaled(status: Int) -> Bool:
    """Check if a child process was terminated by a signal (from waitpid status)."""
    return (status & 0x7F) != 0


def term_signal(status: Int) -> Int:
    """Extract the signal number from a waitpid status."""
    return status & 0x7F


def exit_code(status: Int) -> Int:
    """Extract the exit code from a waitpid status (valid only if not signaled)."""
    return (status >> 8) & 0xFF


def _raw_signal(sig: c_int, handler: Int) -> Int:
    """Raw signal() syscall. `handler` is a function address, or SIG_DFL/SIG_IGN."""
    return external_call["signal", Int, c_int, Int](sig, handler)


def install_signal_handler(sig: Int, handler_address: Int) -> Bool:
    """Install a handler for `sig`, returning True if it took.

    Uses `signal(2)` rather than `sigaction(2)` deliberately: `struct
    sigaction` has no portable layout (16 bytes on macOS, 152 on glibc, with
    `sa_mask` in different places), and nothing here needs a flag it cannot
    reach. `signal` gives BSD semantics on both platforms — the handler stays
    installed across deliveries, and restartable syscalls resume rather than
    failing with EINTR.

    Args:
        sig: Signal number, e.g. `SIGTERM`.
        handler_address: Address of a `def f(sig: c_int)` with no captures.
            Take it with `Pointer(to=handler_value).unsafe_bitcast[Int]()[]`,
            and keep `handler_value` alive across the call.

    Returns:
        True on success; False if the kernel refused (SIG_ERR), which is what
        SIGKILL and SIGSTOP always answer.
    """
    return _raw_signal(c_int(sig), handler_address) != _SIG_ERR


comptime SIGPIPE = 13
"""Raised on a write to a socket whose peer has gone, or to a pipe with no
reader. Its default action ends the process. 13 on macOS and Linux alike."""

comptime SIG_DFL = 0
"""`signal(2)`'s default disposition."""

comptime SIG_IGN = 1
"""`signal(2)`'s ignore disposition."""


comptime RLIMIT_NOFILE = 8 if CompilationTarget.is_macos() else 7
"""`getrlimit(2)`'s resource for open descriptors: 8 on macOS, 7 on Linux."""

comptime DESCRIPTOR_CEILING = 1 << 20
"""The highest soft limit `raise_descriptor_limit` sets. epoll's timer
idents tell descriptors apart only below 2^20 (`c/epoll_backend.mojo`,
review record LF18), so the server never asks for a descriptor above it."""

comptime DESCRIPTOR_HEADROOM = 256
"""Descriptors a server asks for beside its connections and its own startup
(the listener, the bus and accept-share channels, a pool's wake pipes):
the files a static mount and the application open. Each loop's connections,
the startup's descriptors and this are what `raise_descriptor_limit` is
asked for (SPEC C21)."""

comptime DESCRIPTORS_PER_CONNECTION = 1 if CompilationTarget.is_macos() else 2
"""The most descriptors one connection holds: its socket, and on Linux its
timer -- a stream's heartbeat, a body's deadline -- which epoll arms as a
timerfd of its own (`c/epoll_backend.mojo`), where kqueue's timers are no
descriptor at all. So a held stream is two descriptors on Linux. Counted
as one there, a server raised to what its connections "need" ran out of
descriptors at about half its streams: under a hard limit of 300, 148 of
242 holds were answered on a Linux runner, where macOS answered all of
them (SPEC C21, C25)."""

comptime DESCRIPTOR_MARGIN = 16
"""The fewest connections a loop is fitted to under a descriptor limit
(`connections_within`), and the fewest descriptors it leaves the
application beside them: a server whose limit leaves less than this past
its startup is refused (SPEC C22)."""


def connections_within(limit: Int, startup: Int, loops: Int, asked: Int) -> Int:
    """The connections each of `loops` loops holds under an open-file limit of
    `limit` (SPEC C25): what the limit leaves after the server's own
    `startup` descriptors and a margin for the files the application opens
    -- an eighth of what is left, at least `DESCRIPTOR_MARGIN` and at most
    `DESCRIPTOR_HEADROOM` -- shared among the loops at
    `DESCRIPTORS_PER_CONNECTION` a connection, and never more than `asked`.

    A loop counted to `asked` under a limit that holds fewer let streams
    take every descriptor before they reached the reserve kept for requests
    (C20): under a hard limit of 300 a loop of 1024 held 276 streams on
    macOS and the health check read an EOF. Fitted, the reserve is taken
    from the count the limit can hold: 242 a loop on macOS, 121 on Linux. A
    limit raised to what the connections need (`raise_descriptor_limit`,
    asked for `asked * loops * DESCRIPTORS_PER_CONNECTION + startup +
    DESCRIPTOR_HEADROOM`) fits `asked` unchanged, and a `limit` below zero,
    unknown, leaves it too.
    """
    if limit < 0 or loops < 1:
        return asked
    var spare = limit - startup
    var margin = spare // 8
    if margin < DESCRIPTOR_MARGIN:
        margin = DESCRIPTOR_MARGIN
    if margin > DESCRIPTOR_HEADROOM:
        margin = DESCRIPTOR_HEADROOM
    var each = (spare - margin) // (loops * DESCRIPTORS_PER_CONNECTION)
    if each < DESCRIPTOR_MARGIN:
        each = DESCRIPTOR_MARGIN
    return each if each < asked else asked


def max_files_per_process() -> Int:
    """The most descriptors one process may hold on macOS, whatever its soft
    limit says (`kern.maxfilesperproc`); -1 elsewhere, or when it cannot be
    read.

    macOS accepts a soft limit above it and enforces it anyway: on Darwin
    27 `setrlimit` set 65792 and read 65792 back, and the 61441st `dup`
    failed with EMFILE, so a raise past it reported a limit no descriptor
    could reach (SPEC C21)."""
    comptime if not CompilationTarget.is_macos():
        return -1
    var name = List[UInt8](String("kern.maxfilesperproc").as_bytes())
    name.append(0)
    var value = Array[c_int, 1](fill=c_int(0))
    var size = Array[UInt, 1](fill=UInt(4))
    comptime NamePtr = type_of(name.unsafe_ptr())
    comptime ValuePtr = type_of(Pointer(to=value[0]))
    comptime SizePtr = type_of(Pointer(to=size[0]))
    var rc = external_call["sysctlbyname", c_int, NamePtr, ValuePtr, SizePtr, Int, UInt](
        name.unsafe_ptr(), Pointer(to=value[0]), Pointer(to=size[0]), 0, UInt(0)
    )
    # The name's buffer is read through its pointer above; keep it alive.
    _ = name
    if rc != 0 or value[0] <= 0:
        return -1
    return Int(value[0])


def descriptor_limit() -> Int:
    """This process's soft limit on open descriptors (`ulimit -n`), or -1
    when `getrlimit` fails."""
    var lim = Array[UInt64, 2](fill=UInt64(0))
    comptime LimPtr = type_of(Pointer(to=lim[0]))
    if external_call["getrlimit", c_int, c_int, LimPtr](
        c_int(RLIMIT_NOFILE), Pointer(to=lim[0])
    ) != 0:
        return -1
    if lim[0] > UInt64(DESCRIPTOR_CEILING):
        return DESCRIPTOR_CEILING
    return Int(lim[0])


def raise_descriptor_limit(want: Int) -> Int:
    """Raise the soft limit on open descriptors to `want`, as far as the hard
    limit lets it; never lower it. Answers the descriptors the process can
    hold after -- the soft limit, or on macOS `kern.maxfilesperproc` where
    that is lower -- which the caller compares with `want` to say when it
    fell short and fits its connections to (SPEC C21, C25).

    A connection is a descriptor, so the soft limit, not `max_connections`,
    is what bounded a server: macOS's launchd default is 256, which held 208
    streams where the banner said 1024, and the 209th connection and every
    health check after it were reset at accept. systemd's default soft limit
    is 1024 under a hard limit of 524288. Raising the soft limit needs no
    privilege, and nginx (`worker_rlimit_nofile`) and the Go runtime do it at
    startup. Raised only to `want`, never to the hard limit, because a child
    process inherits it, and a program that sizes a table by
    `sysconf(_SC_OPEN_MAX)` pays for whatever it is. Capped at
    `DESCRIPTOR_CEILING`, and on macOS at `kern.maxfilesperproc`
    (`max_files_per_process`): Darwin 27 accepts a soft limit above it and
    enforces it anyway, so the limit reported was one no descriptor could
    reach and no shortfall was said. An older macOS refused such a raise
    with EINVAL, so a refused raise is still retried at half the step until
    one is taken.
    """
    var lim = Array[UInt64, 2](fill=UInt64(0))
    comptime LimPtr = type_of(Pointer(to=lim[0]))
    if external_call["getrlimit", c_int, c_int, LimPtr](
        c_int(RLIMIT_NOFILE), Pointer(to=lim[0])
    ) != 0:
        return -1
    var soft = lim[0]
    var target = UInt64(want if want < DESCRIPTOR_CEILING else DESCRIPTOR_CEILING)
    if target > lim[1]:
        target = lim[1]
    var per_process = max_files_per_process()
    if per_process > 0 and target > UInt64(per_process):
        target = UInt64(per_process)
    if soft >= target:
        # What a descriptor can reach: a soft limit past macOS's per-process
        # ceiling (a shell's `ulimit -n unlimited`) is not one.
        var reach = Int(soft) if soft < UInt64(DESCRIPTOR_CEILING) else DESCRIPTOR_CEILING
        if per_process > 0 and reach > per_process:
            reach = per_process
        return reach
    while target > soft:
        lim[0] = target
        if external_call["setrlimit", c_int, c_int, LimPtr](
            c_int(RLIMIT_NOFILE), Pointer(to=lim[0])
        ) == 0:
            return Int(target)
        target = soft + (target - soft) // 2
    return Int(soft)


def ignore_sigpipe():
    """Make a write to a peer that has gone an error, not the end of the process.

    The kernel raises SIGPIPE on a `send` or `write` to a socket whose peer
    has reset or closed, and its default action kills the process. Ignored,
    the write fails with `EPIPE` instead, which the server's write sites
    already treat as a closed connection. A client that resets before its
    answer is written, one that leaves mid-download, and an SSE subscriber
    closing its tab all reach it. A built Mojo binary keeps the default;
    `mojo run` and an embedded CPython each ignore the signal themselves,
    which is why no test saw it.

    `ListenConfig.listen` calls it first, because both hosts bind before
    they fork or start a thread: a supervisor, which never enters the event
    loop and makes no Python call to inherit CPython's ignore from, and the
    application's `make`, producer and pool, which run before the loop, are
    covered from there. `run_event_loop`, which every `Server` entry point
    runs, calls it again before its first send, for a listener made some other way
    (SPEC A25). Unconditional, as CPython's own is: a server has
    no use for the signal, and an application learns of a closed peer from
    the write's `EPIPE`. The disposition is process-wide and survives
    `fork` and `exec`, so a child an application execs starts with SIGPIPE
    ignored. One syscall, and idempotent, so every loop calls it, several
    at once under `M0_THREADS`. The kernel refuses `signal(2)` only for
    SIGKILL and SIGSTOP, so there is no failure to report.
    """
    _ = _raw_signal(c_int(SIGPIPE), SIG_IGN)


# --- exec, and the shared page that survives it ----------------------------
#
# A spawned worker is a forked child that immediately `execv`s the same
# binary. What it keeps across the exec is what POSIX keeps: open file
# descriptors (the listener, the bus socketpairs, the shared page's fd) and
# the environment. What it loses is every mapping — which is why the shared
# atomics page must be FILE-backed to survive, where fork alone was happy
# with MAP_ANONYMOUS.
#
# Buffers here are `List`s rather than raw allocations: a list frees itself
# on every return path, and its `unsafe_ptr()` is the same pointer for the
# duration of the call.

from std.sys.info import CompilationTarget
from m0_server.c.fcntl import set_cloexec
from m0_server.c.pipe import close_fd


def _c_string(s: String) -> List[UInt8]:
    """A NUL-terminated copy: Mojo's `String` guarantees no NUL past its end."""
    var b = s.as_bytes()
    var out = List[UInt8](capacity=len(b) + 1)
    out.extend(b)
    out.append(0)
    return out^


def executable_path() raises -> String:
    """The running binary's path, from the OS rather than from `argv[0]`.

    `argv[0]` may be a bare name resolved through PATH or a path relative to
    a directory the process has since left; a worker that re-execs must name
    the file itself. macOS answers through `_NSGetExecutablePath`, Linux
    through `/proc/self/exe`.
    """
    comptime cap = 4096
    var buf = List[UInt8](capacity=cap)
    buf.resize(cap, 0)
    var n: Int
    comptime if CompilationTarget.is_macos():
        var size = List[UInt32](capacity=1)
        size.append(UInt32(cap))
        var rc = external_call[
            "_NSGetExecutablePath", c_int, type_of(buf.unsafe_ptr()),
            type_of(size.unsafe_ptr()),
        ](buf.unsafe_ptr(), size.unsafe_ptr())
        _ = size
        if rc != 0:
            raise Error("_NSGetExecutablePath failed: path longer than 4096")
        n = 0
        while n < cap and buf[n] != 0:
            n += 1
    else:
        var link = _c_string("/proc/self/exe")
        var got = external_call[
            "readlink", c_ssize_t, type_of(link.unsafe_ptr()),
            type_of(buf.unsafe_ptr()), Int,
        ](link.unsafe_ptr(), buf.unsafe_ptr(), cap - 1)
        _ = link
        if got < 0:
            raise SysError("readlink /proc/self/exe", get_errno())
        n = Int(got)
    return path_from_bytes(Span(buf)[:n])


def path_from_bytes(bytes: Span[UInt8, _]) -> String:
    """A path the OS returned, as a String holding exactly its bytes.

    A path is bytes, not text, and `execv` wants them back unchanged.
    `executable_path` used to append `chr()` of each byte, which encodes a
    byte at or above 0x80 as a two-byte codepoint: `/Users/josé/` came back
    as `josÃ©`, which names no file, so `--spawn-workers` could not re-exec
    a binary installed under it. The bytes are copied as they are -- also
    those of a Linux path that are not UTF-8 at all -- and `_c_string`
    hands them to `execv` as they came.
    """
    return String(unsafe_from_utf8=bytes)


def exec_process(path: String, args: List[String]) -> String:
    """`execv(path, args)`: replace this process image. Returns only on failure.

    `args` is the whole argv, `args[0]` included. The environment is the
    caller's — `execv` passes `environ` — so anything `setenv`'d before this
    call reaches the new image, which is how a spawned worker learns its
    index. The return value names the errno.
    """
    var bufs = List[List[UInt8]]()
    for i in range(len(args)):
        bufs.append(_c_string(args[i]))
    var path_c = _c_string(path)
    var argv = List[Int](capacity=len(args) + 1)
    for i in range(len(args)):
        argv.append(Int(bufs[i].unsafe_ptr()))
    argv.append(0)
    _ = external_call[
        "execv", c_int, type_of(path_c.unsafe_ptr()), type_of(argv.unsafe_ptr())
    ](path_c.unsafe_ptr(), argv.unsafe_ptr())
    # Only reached on failure.
    var errno = String(get_errno())
    _ = argv
    _ = bufs
    _ = path_c
    return errno^


comptime _O_RDWR = 0x2
comptime _O_CREAT = 0x200 if CompilationTarget.is_macos() else 0x40
comptime _O_EXCL = 0x800 if CompilationTarget.is_macos() else 0x80
comptime _PROT_READ_WRITE = 0x1 | 0x2
comptime _MAP_SHARED = 0x01
comptime _MAP_ANON = 0x1000 if CompilationTarget.is_macos() else 0x20


def fd_identity(fd: Int) raises SysError -> Tuple[Int, Int]:
    """`(st_dev, st_ino)` of an open descriptor: WHICH open file it is.

    A descriptor number means nothing across an `exec` -- in a child it may
    name the child's own file or socket -- so a number handed down in the
    environment travels with this, and m0pub compares it with `os.fstat`
    before writing to it (SPEC G16, I23). `st_ino` is the 8 bytes at offset
    8 of `struct stat` on every target this builds for (macOS arm64, Linux
    x86-64 and aarch64). `st_dev` opens the struct: a signed 4-byte
    `dev_t` on macOS, where every socket answers -1, and 8 bytes on Linux.
    Python reads the same two fields the same way.
    """
    var buf = List[UInt8](capacity=256)
    for _ in range(256):
        buf.append(0)
    var rc = external_call["fstat", c_int, c_int, type_of(buf.unsafe_ptr())](
        c_int(fd), buf.unsafe_ptr()
    )
    if rc != 0:
        raise SysError("fstat", get_errno())
    var dev: Int
    comptime if CompilationTarget.is_macos():
        dev = Int(buf.unsafe_ptr().unsafe_bitcast[Int32]()[])
    else:
        dev = Int(buf.unsafe_ptr().unsafe_bitcast[Int64]()[])
    var ino = Int(buf.unsafe_ptr().unsafe_bitcast[Int64]()[unsafe_offset=1])
    _ = buf
    return (dev, ino)


def _shm_open(name: List[UInt8], oflag: c_int, mode: Int) -> c_int:
    """`shm_open(name, oflag, mode)`, `name` NUL-terminated, in the shape
    its variadic declaration needs on each target.

    `int shm_open(const char *, int, ...)` takes the mode as a variadic
    argument, which Darwin arm64 passes on the stack, as `_fcntl` in
    `c/fcntl.mojo` sets out. The Darwin branch takes that shape: the name
    and flags in x0/x1, six zero dummies burning x2-x7, the mode ninth, on
    the stack at sp+0. Declared with three fixed arguments it went in x2,
    which the callee never reads, and the page took its mode from whatever
    the stack held: measured as 0o0, 0o1 and 0o744 where 0o600 was asked
    (review record LF17). Linux passes variadic arguments in registers,
    so the plain three-argument form is right there.
    """
    comptime if CompilationTarget.is_macos():
        return external_call[
            "shm_open", c_int, type_of(name.unsafe_ptr()), c_int,
            Int, Int, Int, Int, Int, Int, Int,
        ](name.unsafe_ptr(), oflag, 0, 0, 0, 0, 0, 0, mode)
    else:
        return external_call[
            "shm_open", c_int, type_of(name.unsafe_ptr()), c_int, c_int
        ](name.unsafe_ptr(), oflag, c_int(mode))


def shared_file_fd(length: Int) raises -> Int:
    """An fd backing `length` bytes of shared memory, by which a spawned
    worker maps the same page.

    `shm_open` under a name derived from this pid, unlinked at once so the
    fd is the only handle, sized with `ftruncate`. Close-on-exec: the spawn
    hand-off keeps it across the one exec that adopts it, and a child an
    application starts with `pass_fds=m0pub.child_fds()` gets it that way.
    Mode 0o600 (`_shm_open` says why that needs a shape of its own on
    Darwin), and a raise after the open closes the descriptor.
    """
    var attempt = 0
    while True:
        var name = _c_string(
            "/m0-" + String(getpid()) + "-" + String(attempt)
        )
        var fd = _shm_open(name, c_int(_O_RDWR | _O_CREAT | _O_EXCL), 0o600)
        if fd >= 0:
            _ = external_call["shm_unlink", c_int, type_of(name.unsafe_ptr())](
                name.unsafe_ptr()
            )
            _ = name
            var rc = external_call["ftruncate", c_int, c_int, Int](fd, length)
            if rc != 0:
                var errno = get_errno()
                close_fd(Int(fd))
                raise SysError("ftruncate", errno)
            # Close-on-exec like every descriptor the server creates (SPEC
            # G16): `shm_open` sets it on both platforms, and this says so
            # rather than relying on it. The spawn hand-off
            # (`_exec_if_spawning`) clears it for the one exec that needs it.
            try:
                set_cloexec(Int(fd))
            except e:
                close_fd(Int(fd))
                raise e^
            return Int(fd)
        var errno = get_errno()
        _ = name
        attempt += 1
        if attempt > 16:
            raise SysError("shm_open", errno)


def map_shared_anonymous(length: Int) raises SysError -> Int:
    """`mmap(MAP_SHARED | MAP_ANON)`: zeroed pages that every process forked
    after this shares, and one that `exec`s does not; returns the address."""
    var raw = external_call[
        "mmap", Int, Int, Int, c_int, c_int, c_int, Int
    ](
        0, length, c_int(_PROT_READ_WRITE),
        c_int(_MAP_SHARED | _MAP_ANON), c_int(-1), 0,
    )
    if raw == -1 or raw == 0:
        raise SysError("mmap", get_errno())
    return raw


def map_shared_fd(fd: Int, length: Int) raises SysError -> Int:
    """`mmap(MAP_SHARED)` the file `fd` describes; returns the address."""
    var raw = external_call[
        "mmap", Int, Int, Int, c_int, c_int, c_int, Int
    ](0, length, c_int(_PROT_READ_WRITE), c_int(_MAP_SHARED), c_int(fd), 0)
    if raw == -1 or raw == 0:
        raise SysError("mmap", get_errno())
    return raw
