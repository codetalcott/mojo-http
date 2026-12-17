"""Helpers several test files had each carried a byte-identical copy of.

Not a test file (no `test_` prefix, no `main`): the suite runner builds and
runs only those, and a test imports this as `test.support`. A helper joins
only when every copy is the same; a file whose variant differs keeps its own.
"""

from std.ffi import ErrNo, c_int, external_call, get_errno
from std.memory.alloc import unsafe_alloc
from std.os import listdir
from std.sys.info import CompilationTarget
from std.time import perf_counter_ns

from m0_server.c.fcntl import set_nonblocking
from m0_server.c.fd import Fd
from m0_server.c.process import SIGKILL, WNOHANG, _waitpid, kill_process
from m0_server.http import HTTPResponse
from m0_server.event_loop_backend import EventLoopBackend
from m0_server.http.common_response import InternalError
from m0_server.loop.request import _drain_pipelined
from m0_server.loop.response import _finish_response
from m0_server.loop.state import LoopState, UNUSED
from m0_server.ring import atomic_at
from m0_server.service import HTTPService


def _stream_pair() raises -> Tuple[Int, Int]:
    """An `AF_UNIX` `SOCK_STREAM` pair, non-blocking at both ends: the first
    end is the server's side of a connection, the second the client's."""
    var fds = unsafe_alloc[c_int](count=2)
    var rc = external_call[
        "socketpair", c_int, c_int, c_int, c_int, type_of(fds)
    ](c_int(1), c_int(1), c_int(0), fds)  # AF_UNIX, SOCK_STREAM
    if rc != 0:
        var errno = get_errno()
        fds.unsafe_free()
        raise Error("socketpair() failed, errno: ", errno)
    var pair = (Int(fds[unsafe_offset=0]), Int(fds[unsafe_offset=1]))
    fds.unsafe_free()
    set_nonblocking(Fd(c_int(pair[0])))
    set_nonblocking(Fd(c_int(pair[1])))
    return pair


def _raw(*bytes: Int) -> String:
    """A String holding exactly these bytes, valid UTF-8 or not."""
    var l = List[UInt8]()
    for b in bytes:
        l.append(UInt8(b))
    return String(unsafe_from_utf8=Span(l))


def _body(resp: HTTPResponse) -> String:
    return String(StringSpan(unsafe_from_utf8=Span(resp.body_raw)))


def _run_parked[T: HTTPService, B: EventLoopBackend](
    mut handler: T, mut backend: B, mut st: LoopState, slots: List[Int],
) -> Int:
    """Answer parked requests as a pool thread's completion would, without
    the thread: take each request back, run the handler, and finish the
    response on the loop. The tests' stand-in for a job coming back. It
    was the loop's own fallback for a submit batch the channel refused,
    until such a batch was made to wait instead (SPEC L39). Returns how
    many the handler ran: a slot no longer offloaded is skipped, and one
    whose client left is released unanswered, neither of them counted."""
    if len(slots) == 0:
        return 0
    ref pool = st.offload.pool()[]
    var ran = 0
    for i in range(len(slots)):
        var slot = slots[i]
        if slot < 0 or slot >= len(st.slot_fds) or not st.offload.offloaded[slot]:
            continue
        st.offload.offloaded[slot] = False
        st.offload.inflight -= 1
        var request = pool.unpark_request(slot)
        if st.slot_fds[slot] == UNUSED:
            # The client left while its request sat in the buffer; nothing
            # to answer, and the provision is released as an abandoned
            # completion's would be.
            pool.discard(slot)
            st.provision_pool.release(slot)
            continue
        var request_method = request.method
        var request_path = request.uri.path
        var response: HTTPResponse
        try:
            response = handler.func(request)
        except:
            response = InternalError()
            st.provision_pool.provisions[slot].should_close = True
        ran += 1
        handler.after_response(request_method, request_path, response)
        _finish_response(handler, backend, st, slot, st.slot_fds[slot], response^)
        _drain_pipelined(handler, backend, st, slot, st.slot_fds[slot])
    return ran


comptime _RLIMIT_NPROC = 7 if CompilationTarget.is_macos() else 6
"""Linux counts a user's threads against it, and root is exempt; macOS
counts processes only."""


def _set_soft_limit(resource: Int, value: Int) -> Bool:
    """Lower this process's soft limit on `resource` to `value`."""
    var lim = Array[UInt64, 2](fill=UInt64(0))
    comptime LimPtr = type_of(Pointer(to=lim[0]))
    if external_call["getrlimit", c_int, c_int, LimPtr](
        c_int(resource), Pointer(to=lim[0])
    ) != 0:
        return False
    lim[0] = UInt64(value)
    return external_call["setrlimit", c_int, c_int, LimPtr](
        c_int(resource), Pointer(to=lim[0])
    ) == 0


comptime _RLIMIT_AS = 9
"""Linux's limit on a process's address space, which every thread's stack
is mapped from (`ThreadLimit`); macOS does not enforce it."""


def _lift_soft_limit(resource: Int) -> Bool:
    """Raise this process's soft limit on `resource` back to its hard one."""
    var lim = Array[UInt64, 2](fill=UInt64(0))
    comptime LimPtr = type_of(Pointer(to=lim[0]))
    if external_call["getrlimit", c_int, c_int, LimPtr](
        c_int(resource), Pointer(to=lim[0])
    ) != 0:
        return False
    lim[0] = lim[1]
    return external_call["setrlimit", c_int, c_int, LimPtr](
        c_int(resource), Pointer(to=lim[0])
    ) == 0


def _waits_for_a_permit(arg: Int) -> Int:
    """A thread, and the stack it was given, held until a permit is posted
    at `arg` (`ThreadLimit.release`)."""
    var permits = atomic_at(arg)
    while True:
        var have = permits[].load()
        if have > 0 and permits[].compare_exchange(have, have - 1):
            return 0
        _ = external_call["usleep", c_int, c_int](c_int(2000))


def _mapped_bytes() raises -> Int:
    """This process's address space in use, from `/proc/self/statm`."""
    var text = open("/proc/self/statm", "r").read()
    var pages = Int(String(text.split(" ")[0]))
    return pages * Int(external_call["getpagesize", c_int]())


def _default_stack_bytes() raises -> Int:
    """The stack a thread started without attributes is given (glibc's
    default, from RLIMIT_STACK as the process started)."""
    var attr = unsafe_alloc[UInt8](count=256)
    var size = unsafe_alloc[Int](count=1)
    size[unsafe_offset=0] = 0
    var rc = external_call["pthread_getattr_default_np", c_int, type_of(attr)](attr)
    if rc == c_int(0):
        rc = external_call[
            "pthread_attr_getstacksize", c_int, type_of(attr), type_of(size)
        ](attr, size)
    var bytes = size[unsafe_offset=0]
    attr.unsafe_free()
    size.unsafe_free()
    if rc != c_int(0) or bytes <= 0:
        raise Error("the default thread stack size could not be read: ", Int(rc))
    return bytes


struct ThreadLimit(Movable):
    """Room in THIS process for exactly the threads a test allows, so that
    a spawn starts that many and is refused the next, as a process at its
    memory or thread limit refuses one (`pthread_create`'s EAGAIN).

    For a forked child of a Linux test: the limit is the process's from
    `allow` on. The room is address space (RLIMIT_AS): a new thread's stack
    is a mapping of its own, so a limit of what is mapped now, plus N
    stacks and half of one, starts N threads and refuses the N+1th, root
    included. Two things would spoil that count. glibc keeps the stacks of
    the threads fork did not copy in a cache that a new thread takes from
    without mapping anything, so `allow` starts and holds threads until one
    needs a fresh mapping; and another thread mapping memory meanwhile,
    which a forked child has none of.

    It was RLIMIT_NPROC, which counts every thread the user owns on the
    machine: on a CI runner, whose agent runs as the same user, the
    agent's threads took places or gave them back, and beside a churning
    neighbour 4 runs of 8 started the wrong count.
    """

    comptime MOST = 512

    var _tids: Int
    var _permits: Int
    var held: Int
    """How many threads `allow` holds, the last of them on a fresh stack."""

    def __init__(out self):
        self._tids = external_call["malloc", Int, Int](8 * Self.MOST)
        self._permits = external_call["malloc", Int, Int](8)
        atomic_at(self._permits)[].store(0)
        self.held = 0

    def allow(mut self, places: Int) raises:
        """Leave room for `places` more threads, and none past them."""
        comptime if CompilationTarget.is_linux():
            var stack = _default_stack_bytes()
            var body = _waits_for_a_permit
            var body_addr = Pointer(to=body).unsafe_bitcast[Int]()[]
            while True:
                if self.held == Self.MOST:
                    raise Error("none of ", Self.MOST, " threads needed a fresh stack")
                var before = _mapped_bytes()
                var rc = external_call["pthread_create", c_int, Int, Int, Int, Int](
                    self._tids + self.held * 8, 0, body_addr, self._permits
                )
                if rc != c_int(0):
                    raise Error("pthread_create failed under no limit: ", Int(rc))
                self.held += 1
                if _mapped_bytes() - before >= stack:
                    break
            if not _set_soft_limit(
                _RLIMIT_AS, _mapped_bytes() + places * stack + stack // 2
            ):
                raise Error("setrlimit(RLIMIT_AS) failed")
        else:
            raise Error("ThreadLimit needs Linux: macOS does not enforce RLIMIT_AS")

    def release(mut self):
        """Lift the limit, let every held thread leave, and join them."""
        _ = _lift_soft_limit(_RLIMIT_AS)
        _ = atomic_at(self._permits)[].fetch_add(Int64(Self.MOST))
        for i in range(self.held):
            _ = external_call["pthread_join", c_int, Int, Int](
                Pointer[Int, MutUntrackedOrigin](unsafe_from_address=self._tids + i * 8)[], 0
            )
        self.held = 0


def status_within(pid: Int, timeout_ns: Int) raises -> Int:
    """A child's `waitpid` status once it ends, or, if it has not ended
    within `timeout_ns`, a raise naming each of its threads' state and
    kernel wait channel, after it is killed. A child a test forks and then
    waits for unbounded is a hung job when it sticks; this is a failure
    that says where it stuck."""
    var status = unsafe_alloc[c_int](count=1)
    var deadline = perf_counter_ns() + timeout_ns
    while True:
        var got = _waitpid(c_int(pid), status, c_int(WNOHANG))
        if Int(got) == pid:
            var value = Int(status[unsafe_offset=0])
            status.unsafe_free()
            return value
        if Int(got) < 0 and get_errno() != ErrNo.EINTR:
            status.unsafe_free()
            raise Error("waitpid failed for child ", pid, ": errno ", get_errno())
        if perf_counter_ns() > deadline:
            break
        _ = external_call["usleep", c_int, c_int](c_int(10_000))
    var report = String("the child ", pid, " did not end within ", timeout_ns // 1_000_000, " ms; its threads:")
    var base = String("/proc/", pid, "/task")
    try:
        for tid in listdir(base):
            var stat = open(base + "/" + tid + "/stat", "r").read()
            var wchan = open(base + "/" + tid + "/wchan", "r").read()
            var state = String("?")
            if case .some(close) = stat.rfind(")"):
                state = String(unsafe_from_utf8=stat.as_bytes()[close + 2 : close + 3])
            report += String(" ", tid, ":", state, ":", wchan)
    except e:
        report += String(" (unreadable: ", e, ")")
    _ = kill_process(pid, SIGKILL)
    _ = _waitpid(c_int(pid), status, c_int(0))
    status.unsafe_free()
    raise Error(report)
