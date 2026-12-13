"""HTTP router with parameterized path matching.

Supports exact paths (`/orders`) and `:param` segments (`/orders/:id`).
A linear scan over a handful of routes — simpler and faster than regex.

Patterns live in one flat byte blob indexed by parallel (offset, length)
arrays, the SoA pattern `Headers` uses for the same reason. The previous
representation held a `List[String]` of segments per route and rebuilt a
`String` for **every segment of every candidate route** on every request,
plus a `List[String]` for the request path — so a routing decision that
returns a single integer allocated dozens of times.

Matching now walks the path by moving span endpoints and compares bytes
against the blob. Nothing is allocated until a parameter is captured on a
route that actually matched; a 404 allocates nothing at all.

Segment boundaries are recomputed per candidate route rather than recorded
once up front. That costs a second pass over a short path for the few
routes sharing a segment count with the request — routes with a different
count are rejected before any scanning — and in exchange the matcher needs
no scratch storage and imposes no cap on path depth.

**The reverse direction is `url_for`**, and it takes the PATTERN, not a
route name. A `thin` function value is not comparable, so the FastHTML
shape — pass the view, read the URL off it — is closed on this toolchain;
a name registry would make a typo a runtime error at render. What is left
is the pattern string itself, written once as a `comptime` constant, given
to `add` and to `url_for` — the same trick `Fragment` plays with its id:

```mojo
comptime NOTE = "/notes/:id"
router.add("GET", NOTE, H_GET)
url_for(NOTE, String(id))          # "/notes/7"
```

A misspelled constant is a compile error, and the arity is checked at the
call: `url_for` raises when the parameter count does not match the
pattern's captures, because a bad reverse is a programming error whose
silent form is a dead link (`reply.param_int` returns -1 instead because
it handles untrusted input). `pattern_of` reads a registered pattern back
out of the blob, so a test can reverse every route in a table and insist
the result matches — the property that keeps the two directions honest.
"""

from m0_server.strings import next_list_member

comptime _SLASH = UInt8(47)  # '/'
comptime _COLON = UInt8(58)  # ':'
comptime _DOT = UInt8(46)  # '.'
comptime _GET = StaticString("GET")


@always_inline
def _ascii_lower(c: UInt8) -> UInt8:
    if c >= UInt8(65) and c <= UInt8(90):  # 'A'..'Z'
        return c + UInt8(32)
    return c


def _list_contains[fold_case: Bool = False](list: String, item: String) -> Bool:
    """Whether a `", "`-separated header value already names `item`.

    Allocation-free; trims surrounding spaces and tabs. `fold_case` for a
    list of field names (`Vary`), which HTTP compares case-insensitively;
    method tokens (`Allow`) are compared as written.
    """
    var b = list.as_bytes()
    var want = item.as_bytes()
    var start = 0
    while start <= len(b):
        var member = next_list_member(b, start)
        var s = member[0]
        if member[1] - s == len(want):
            var same = True
            for j in range(len(want)):
                var x = b[s + j]
                var y = want[j]
                comptime if fold_case:
                    x = _ascii_lower(x)
                    y = _ascii_lower(y)
                if x != y:
                    same = False
                    break
            if same:
                return True
        start = member[2]
    return False


struct MatchResult(Copyable, Movable):
    """Result of matching a request against registered routes."""
    var matched: Bool
    var method_not_allowed: Bool
    var handler_id: Int
    var params: List[String]
    var head_by_get: Bool
    """A HEAD answered by the route a GET would reach, no route of the
    table registering HEAD for the path. Two tables compare matches by it:
    a route registered for HEAD beats any GET's, whatever the order."""

    def __init__(out self):
        self.matched = False
        self.method_not_allowed = False
        self.handler_id = -1
        self.params = List[String]()
        self.head_by_get = False

    def __init__(out self, handler_id: Int, var params: List[String]):
        self.matched = True
        self.method_not_allowed = False
        self.handler_id = handler_id
        self.params = params^
        self.head_by_get = False


struct Router:
    """HTTP router with parameterized path matching."""

    var _buf: List[Byte]
    """Every method and every pattern segment, back to back."""
    var _seg_off: List[Int32]
    """Offset into `_buf` of each pattern segment, all routes concatenated."""
    var _seg_len: List[Int32]
    var _seg_is_param: List[Bool]
    """Whether the segment was written `:name` — matches anything, captures."""
    var _r_seg_start: List[Int32]
    """Index into the segment arrays where each route's segments begin."""
    var _r_seg_count: List[Int32]
    var _r_meth_off: List[Int32]
    var _r_meth_len: List[Int32]
    var _r_handler: List[Int32]
    var _r_param_count: List[Int32]

    def __init__(out self):
        self._buf = List[Byte]()
        self._seg_off = List[Int32]()
        self._seg_len = List[Int32]()
        self._seg_is_param = List[Bool]()
        self._r_seg_start = List[Int32]()
        self._r_seg_count = List[Int32]()
        self._r_meth_off = List[Int32]()
        self._r_meth_len = List[Int32]()
        self._r_handler = List[Int32]()
        self._r_param_count = List[Int32]()

    def add(mut self, method: String, pattern: String, handler_id: Int):
        """Register a route. Pattern uses `:param` for captures."""
        var m_off = len(self._buf)
        self._buf.extend(method.as_bytes())
        self._r_meth_off.append(Int32(m_off))
        self._r_meth_len.append(Int32(method.byte_length()))
        self._r_seg_start.append(Int32(len(self._seg_off)))

        var pb = pattern.as_bytes()
        var n = len(pb)
        var count = 0
        var params = 0
        var i = 0
        while i < n:
            while i < n and pb[i] == _SLASH:
                i += 1
            if i >= n:
                break
            var start = i
            while i < n and pb[i] != _SLASH:
                i += 1
            var is_param = pb[start] == _COLON
            # A `:name` segment stores only the name. Matching never reads it,
            # but keeping it makes the blob self-describing when debugging.
            var text_start = start + 1 if is_param else start
            var off = len(self._buf)
            self._buf.extend(pb[text_start:i])
            self._seg_off.append(Int32(off))
            self._seg_len.append(Int32(i - text_start))
            self._seg_is_param.append(is_param)
            count += 1
            if is_param:
                params += 1

        self._r_seg_count.append(Int32(count))
        self._r_handler.append(Int32(handler_id))
        self._r_param_count.append(Int32(params))

    @always_inline
    def _segment_eq(self, k: Int, probe: Span[Byte, _]) -> Bool:
        """Whether pattern segment `k` equals `probe`, byte for byte."""
        var l = Int(self._seg_len[k])
        if l != len(probe):
            return False
        var off = Int(self._seg_off[k])
        for j in range(l):
            if self._buf[off + j] != probe[j]:
                return False
        return True

    @always_inline
    def _method_eq(self, r: Int, probe: Span[Byte, _]) -> Bool:
        var l = Int(self._r_meth_len[r])
        if l != len(probe):
            return False
        var off = Int(self._r_meth_off[r])
        for j in range(l):
            if self._buf[off + j] != probe[j]:
                return False
        return True

    @staticmethod
    @always_inline
    def _count_segments(pb: Span[Byte, _]) -> Int:
        var n = len(pb)
        var count = 0
        var i = 0
        while i < n:
            while i < n and pb[i] == _SLASH:
                i += 1
            if i >= n:
                break
            while i < n and pb[i] != _SLASH:
                i += 1
            count += 1
        return count

    @always_inline
    def _path_matches(self, r: Int, pb: Span[Byte, _], req_count: Int) -> Bool:
        """Whether route `r`'s pattern matches this path, method aside.

        Extracted so `match` and `allow_header` cannot answer it differently —
        a 405's `Allow:` that disagrees with what the router accepts is worse
        than no header at all.
        """
        if Int(self._r_seg_count[r]) != req_count:
            return False
        var n = len(pb)
        var base = Int(self._r_seg_start[r])
        var pos = 0
        for j in range(req_count):
            while pos < n and pb[pos] == _SLASH:
                pos += 1
            var start = pos
            while pos < n and pb[pos] != _SLASH:
                pos += 1
            var k = base + j
            if self._seg_is_param[k]:
                continue
            if not self._segment_eq(k, pb[start:pos]):
                return False
        return True

    def allow_header(self, path: String) -> String:
        """The `Allow:` value for a 405 on `path` — every method registered for it.

        Read off the routing table rather than probed with a hardcoded method
        list, so a route added in a method nobody enumerated is still
        announced. `HEAD` follows `GET`, because `match` answers it there.
        `OPTIONS` is appended because the server answers preflight itself; a
        path with no routes at all gets `OPTIONS` alone rather than an empty
        header.
        """
        var pb = path.as_bytes()
        var req_count = Self._count_segments(pb)
        var allow = String()
        for r in range(len(self._r_handler)):
            if not self._path_matches(r, pb, req_count):
                continue
            var m = self.method_of(r)
            # Two routes can share a path and a method only by mistake, but a
            # duplicate in a header is a defect either way.
            if _list_contains(allow, m):
                continue
            if allow.byte_length() > 0:
                allow += ", "
            allow += m
            if m == "GET" and not _list_contains(allow, "HEAD"):
                allow += ", HEAD"
        if allow.byte_length() > 0:
            allow += ", OPTIONS"
        else:
            allow = String("OPTIONS")
        return allow

    def method_of(self, r: Int) -> String:
        """The method route `r` was registered with."""
        var off = Int(self._r_meth_off[r])
        var l = Int(self._r_meth_len[r])
        return String(unsafe_from_utf8=Span(self._buf)[off : off + l])

    def route_count(self) -> Int:
        """How many routes `add` has registered."""
        return len(self._r_handler)

    def handler_of(self, r: Int) -> Int:
        """The handler id route `r` was registered with."""
        return Int(self._r_handler[r])

    def param_count_of(self, r: Int) -> Int:
        """How many `:name` segments route `r`'s pattern has."""
        return Int(self._r_param_count[r])

    def pattern_of(self, r: Int) -> String:
        """Route `r`'s pattern, rebuilt from the blob: `/notes/:id`.

        Not byte-identical to what `add` was given — repeated and trailing
        slashes are gone — but `match` never saw those either, so this is
        the pattern as the router understands it, which is the one
        `url_for` must agree with.
        """
        var base = Int(self._r_seg_start[r])
        var count = Int(self._r_seg_count[r])
        if count == 0:
            return String("/")
        var out = String()
        for j in range(count):
            var k = base + j
            out += "/"
            if self._seg_is_param[k]:
                out += ":"
            var off = Int(self._seg_off[k])
            var l = Int(self._seg_len[k])
            out += String(unsafe_from_utf8=Span(self._buf)[off : off + l])
        return out

    def match(self, method: String, path: String) -> MatchResult:
        """Match method + path against registered routes.

        Distinguishes 404 (no path match) from 405 (path matched, wrong
        method).

        A HEAD that no route registers for the path is answered by the route
        a GET would reach: HEAD is GET without the content (RFC 9110
        §9.3.2), and a server that answers GET answers HEAD (§9.1). The
        server drops the body and keeps the GET's `Content-Length`. A route
        registered for HEAD itself still wins, whatever order the two were
        added in, and a path with no GET is a 405 for HEAD as before.
        """
        var pb = path.as_bytes()
        var req_count = Self._count_segments(pb)
        var mb = method.as_bytes()
        var path_matched = False
        # Only a HEAD looks for a GET twin, so no other request pays for it.
        var head = method == "HEAD"
        var get_twin = -1

        for r in range(len(self._r_handler)):
            # The cheap rejection (a differing segment count) is inside
            # `_path_matches`, which dismisses such a route without scanning.
            if not self._path_matches(r, pb, req_count):
                continue

            if not self._method_eq(r, mb):
                path_matched = True
                if head and get_twin < 0 and self._method_eq(r, _GET.as_bytes()):
                    get_twin = r
                continue

            return self._captured(r, pb, req_count)

        if get_twin >= 0:
            var twin = self._captured(get_twin, pb, req_count)
            twin.head_by_get = True
            return twin^

        if path_matched:
            var r = MatchResult()
            r.method_not_allowed = True
            return r^

        return MatchResult()

    def _captured(self, r: Int, pb: Span[Byte, _], req_count: Int) -> MatchResult:
        """Route `r`'s match for this path, its parameters captured."""
        # Only now does anything allocate, and only one String per captured
        # parameter. Walking the path a second time is cheaper than having
        # recorded every boundary for routes that missed.
        var n = len(pb)
        var base = Int(self._r_seg_start[r])
        var params = List[String](capacity=Int(self._r_param_count[r]))
        var cpos = 0
        for j in range(req_count):
            while cpos < n and pb[cpos] == _SLASH:
                cpos += 1
            var start = cpos
            while cpos < n and pb[cpos] != _SLASH:
                cpos += 1
            if self._seg_is_param[base + j]:
                params.append(String(unsafe_from_utf8=pb[start:cpos]))
        return MatchResult(Int(self._r_handler[r]), params^)


def url_for(pattern: String, *params: String) raises -> String:
    """The path `pattern` names, with its `:name` segments filled in order.

    Each parameter is percent-encoded (RFC 3986 unreserved characters are
    kept, every other byte is `%XX`), so a value containing `/` or a space
    stays one segment. Raises if the count of parameters differs from the
    pattern's captures, if a parameter is EMPTY, and if one is a DOT
    SEGMENT, `.` or `..`. An empty capture would emit `/notes/`, which
    `match` collapses to the parent route, so the reverse of one route
    would silently name another; a dot segment names another before the
    request is sent, since a browser resolves `/notes/../delete` to
    `/delete` (RFC 3986 §5.2.4). Encoding cannot save one: `.` is
    unreserved, and the URL standard reads `%2e` as a dot too. All three
    are errors whose silent form is a wrong link.

    A `/` in a value reaches the view as `%2F`, not `/`: `URI.parse` keeps
    an encoded slash distinct from a separator by design (see `unquote`),
    so a view that wants the raw value decodes that one escape itself.
    Every other reserved character round-trips.
    """
    var given = List[String]()
    for p in params:
        given.append(p)
    return reverse(pattern, given)


def reverse(pattern: String, params: List[String]) raises -> String:
    """`url_for` taking its parameters as a list."""
    var pb = pattern.as_bytes()
    var n = len(pb)
    var out = String()
    var next = 0
    var i = 0
    while i < n:
        while i < n and pb[i] == _SLASH:
            i += 1
        if i >= n:
            break
        var start = i
        while i < n and pb[i] != _SLASH:
            i += 1
        out += "/"
        if pb[start] == _COLON:
            if next >= len(params):
                raise Error(
                    'url_for("', pattern, '"): the pattern has more `:name` '
                    "segments than the ", len(params), " parameter(s) given"
                )
            if params[next].byte_length() == 0:
                raise Error(
                    'url_for("', pattern, '"): parameter ', next, " is empty, "
                    "which would reverse to a different route"
                )
            if _is_dot_segment(params[next]):
                raise Error(
                    'url_for("', pattern, '"): parameter ', next, ' is "',
                    params[next], '", a dot segment, which a browser '
                    "resolves to a different route"
                )
            _percent_encode_into(out, params[next])
            next += 1
        else:
            out += String(unsafe_from_utf8=pb[start:i])
    if next != len(params):
        raise Error(
            'url_for("', pattern, '"): ', len(params), " parameter(s) given for ",
            next, " `:name` segment(s)"
        )
    if out.byte_length() == 0:
        return String("/")
    return out


struct Mount(Copyable, ImplicitlyCopyable, Movable):
    """Where a table is mounted: the path prefix its routes sit under and
    every URL it reverses carries.

    `url_for(PATTERN)` reverses a pattern as written, which is right for an
    application that owns the whole path space and wrong for one served
    under `--mount /native=mojo`: the loop routes `/native/notes` to it, its
    table must match that path, and a link it renders as `/notes` lands on
    whatever application owns the root. That is the failure `smoke-hybrid`
    exists to catch for Python applications — every direct request works,
    every generated URL is dead, and nobody notices until someone clicks —
    and no unit test of either direction alone can see it. So the prefix is
    a value the table is built with (`Views[S](Mount("/native"))` registers
    every pattern under it) and the renderers reverse through
    (`at.url_for(NOTE, id)`): one value used twice, the discipline a
    fragment's id follows. A `PoolHandler` on a mounted lane reads it from
    `PoolContext.prefix`, which the pool fills from the lane's own prefix,
    so the table cannot disagree with the loop about where it is.

    Normalised on construction: a leading `/` is ensured and trailing ones
    dropped, so `"native"`, `"/native"` and `"/native/"` are one mount; the
    empty string (and a bare `/`) is the root and joins nothing.
    """

    var prefix: String

    def __init__(out self, prefix: String = ""):
        var b = prefix.as_bytes()
        var n = len(b)
        while n > 0 and b[n - 1] == _SLASH:
            n -= 1
        var trimmed = String(unsafe_from_utf8=b[:n])
        if n > 0 and b[0] != _SLASH:
            self.prefix = String("/", trimmed)
        else:
            self.prefix = trimmed^

    def join(self, pattern: String) -> String:
        """`pattern` under this mount: what the table registers. The router
        tokenises on `/`, so a doubled or trailing slash here changes no
        match; the spelling is kept tidy for `pattern_of`'s sake."""
        if self.prefix.byte_length() == 0:
            return pattern
        if pattern.byte_length() > 0 and pattern.as_bytes()[0] == _SLASH:
            return String(self.prefix, pattern)
        return String(self.prefix, "/", pattern)

    def url_for(self, pattern: String, *params: String) raises -> String:
        """`url_for`, with the mount's prefix in front: the path the table
        registered `pattern` under, filled in and encoded the same way."""
        var given = List[String]()
        for p in params:
            given.append(p)
        return reverse(self.join(pattern), given)


struct Query(Movable):
    """A query string, built a pair at a time: `url_for`'s other half.

        var q = Query()
        q.add("q", want.q)
        q.add("page", String(page))
        var url = q.on(url_for(NOTES))      # /notes?q=a%20b&page=2

    `url_for` fills a path and encodes nothing past it, so an application
    with a GET filter form had to write a percent-encoder of its own to
    link to one -- and the one that does not is building a URL out of
    request data with the bytes as they came. Names and values are encoded
    as `url_for` encodes a segment: RFC 3986 unreserved bytes are kept and
    every other BYTE is `%XX`, a space included (`%20`, which a form
    decoder and `URI.parse` both read; never `+`). Byte-wise, so a value
    that is not UTF-8 is encoded rather than trapped on (SPEC G14), and so
    the result carries no `'`, backslash, CR or LF -- what `Datastar.swap`
    refuses in a URL.

    `add` SKIPS an empty value, because the URL an application writes for a
    filter is "only what is set, in one order": one view, one address.
    `add_empty` is for the pair whose presence is the meaning (`?draft=`).
    Pairs keep the order they were added in and a repeated name is kept.
    """

    var _pairs: String

    def __init__(out self):
        self._pairs = String()

    def add(mut self, name: String, value: String):
        """Append `name=value`, or nothing at all if `value` is empty."""
        if value.byte_length() > 0:
            self.add_empty(name, value)

    def add_empty(mut self, name: String, value: String = ""):
        """Append `name=value` whatever `value` is, `name=` for an empty one."""
        if self._pairs.byte_length() > 0:
            self._pairs += "&"
        _percent_encode_into(self._pairs, name)
        self._pairs += "="
        _percent_encode_into(self._pairs, value)

    def is_empty(self) -> Bool:
        return self._pairs.byte_length() == 0

    def encoded(self) -> String:
        """The pairs alone, no `?`: `q=a%20b&page=2`, or the empty string."""
        return self._pairs

    def on(self, path: String) -> String:
        """`path?pairs`, or `path` unchanged when nothing was added."""
        if self._pairs.byte_length() == 0:
            return path
        return String(path, "?", self._pairs)


def _is_dot_segment(s: String) -> Bool:
    """Whether `s` is `.` or `..`, a segment URL resolution removes."""
    var b = s.as_bytes()
    if len(b) == 1:
        return b[0] == _DOT
    return len(b) == 2 and b[0] == _DOT and b[1] == _DOT


def _percent_encode_into(mut out: String, s: String):
    """Append `s` with every byte outside RFC 3986's unreserved set as `%XX`."""
    comptime HEX = "0123456789ABCDEF"
    var b = s.as_bytes()
    for i in range(len(b)):
        var ch = Int(b[i])
        var keep = (
            (ch >= ord("a") and ch <= ord("z"))
            or (ch >= ord("A") and ch <= ord("Z"))
            or (ch >= ord("0") and ch <= ord("9"))
            or ch == ord("-") or ch == ord(".") or ch == ord("_") or ch == ord("~")
        )
        if keep:
            out += StringSpan(unsafe_from_utf8=b[i : i + 1])
        else:
            out += "%"
            out += HEX[byte=ch >> 4 : (ch >> 4) + 1]
            out += HEX[byte=ch & 15 : (ch & 15) + 1]
