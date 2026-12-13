"""Helpers several test files had each carried a byte-identical copy of.

Not a test file (no `test_` prefix, no `main`): the suite runner builds and
runs only those, and a test imports this as `test.support`. A helper joins
only when every copy is the same; a file whose variant differs keeps its own.
"""

from std.ffi import c_int, external_call, get_errno
from std.memory.alloc import unsafe_alloc
from std.sys.info import CompilationTarget

from m0_server.c.fcntl import set_nonblocking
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
    set_nonblocking(RawFileDescriptor(c_int(pair[0])))
    set_nonblocking(RawFileDescriptor(c_int(pair[1])))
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


def _waits_for_a_permit(arg: Int) -> Int:
    """A place under the thread limit, held until a permit is posted at
    `arg` (`ThreadLimit.free`)."""
    var permits = atomic_at(arg)
    while True:
        var have = permits[].load()
        if have > 0 and permits[].compare_exchange(have, have - 1):
            return 0
        _ = external_call["usleep", c_int, c_int](c_int(2000))


struct ThreadLimit(Movable):
    """Every place under this user's thread limit (RLIMIT_NPROC) taken, so
    that a test can free exactly as many as it wants a spawn to get.

    Linux counts a user's threads against the limit, the test runner's and
    the shell's included, so the limit is raised from 64 until a thread
    starts under it, and threads that wait for a permit take every place
    it leaves. For a forked child of a non-root Linux test: the limit is
    this process's from here on, and `fill` raises where it cannot be
    reached (macOS, root, or no limit up to 65536 refusing a thread).
    """

    comptime MOST = 8192

    var _tids: Int
    var _permits: Int
    var held: Int
    """How many threads hold a place."""

    def __init__(out self):
        self._tids = external_call["malloc", Int, Int](8 * Self.MOST)
        self._permits = external_call["malloc", Int, Int](8)
        atomic_at(self._permits)[].store(0)
        self.held = 0

    def fill(mut self) raises:
        var body = _waits_for_a_permit
        var body_addr = Pointer(to=body).unsafe_bitcast[Int]()[]
        var limit = 64
        while True:
            if not _set_soft_limit(_RLIMIT_NPROC, limit):
                raise Error("setrlimit(RLIMIT_NPROC) failed")
            var refused = False
            while self.held < Self.MOST:
                var rc = external_call["pthread_create", c_int, Int, Int, Int, Int](
                    self._tids + self.held * 8, 0, body_addr, self._permits
                )
                if rc != c_int(0):
                    refused = True
                    break
                self.held += 1
            if not refused:
                raise Error("no thread limit refused one of ", Self.MOST, " threads")
            if self.held > 0:
                return
            limit *= 2
            if limit > 65536:
                raise Error("no thread limit up to 65536 let a thread start")

    def free(mut self, places: Int):
        """Let `places` threads leave, and wait for the kernel to count
        them out."""
        _ = atomic_at(self._permits)[].fetch_add(Int64(places))
        while atomic_at(self._permits)[].load() > 0:
            _ = external_call["usleep", c_int, c_int](c_int(1000))
        _ = external_call["usleep", c_int, c_int](c_int(200_000))

    def release(mut self):
        """Let every thread leave, and join them all."""
        _ = atomic_at(self._permits)[].fetch_add(Int64(Self.MOST))
        for i in range(self.held):
            _ = external_call["pthread_join", c_int, Int, Int](
                Pointer[Int, MutUntrackedOrigin](unsafe_from_address=self._tids + i * 8)[], 0
            )
        self.held = 0

