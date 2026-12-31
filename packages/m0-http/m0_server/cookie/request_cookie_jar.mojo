from m0_server.header import Header, HeaderKey, write_header


@fieldwise_init
struct RequestCookieJar(Copyable, Writable):
    var _text: String
    """The `Cookie` field values, joined as one with `; `, as they came. A
    lookup walks it. Every request with a cookie filled a `Dict` here, and a
    WSGI or ASGI application, which parses `Cookie` itself, never read it."""

    def __init__(out self):
        self._text = String()

    def add_pairs(mut self, header_value: String):
        """Add one `Cookie` field value — `a=1; b=2` — to the jar.

        The text is kept as it came and read when a cookie is asked for, by
        these rules. A pair splits on the *first* `=` only. A cookie-value
        is opaque and may contain `=`: base64 pads with it, so a Django
        `sessionid` routinely ends in one, and splitting on every `=`
        truncated the value to its first segment. Per RFC 6265 §5.4 the
        pairs are `; `-separated; surrounding whitespace is tolerated
        because a single `;` separator is common in the wild.

        A pair with no `=` at all is skipped rather than stored under an empty
        name — RFC 6265 §5.2 says to ignore it, and the empty-name entry it
        used to create could be clobbered by the next such pair.

        A value is kept as it was sent, double quotes included. RFC 6265
        §4.1.1 allows a cookie-value wrapped in DQUOTEs, and its successor
        draft (draft-ietf-httpbis-rfc6265bis-22 §4.1.1) says the quotes are
        not stripped: they are part of the value, stored and sent back
        with it. So a value an application set quoted comes back as it set
        it, the response jar writing values verbatim. (Go's `net/http`
        strips one pair and records that it did.) A WSGI or ASGI
        application parses the raw `Cookie` header itself and is not
        reached by this.
        """
        if self._text.byte_length() == 0:
            self._text = header_value
        else:
            self._text += "; "
            self._text += header_value

    def _find(self, key: String) -> Optional[String]:
        """The value of the last pair named `key`: a repeated name keeps its
        last value, as Django's `parse_cookie`."""
        var text = self._text.as_bytes()
        var found = (0, -1)
        var at = 0
        while at < len(text):
            var pair = _next_pair(text, at)
            if pair.name_end > pair.start and text[pair.start : pair.name_end] == key.as_bytes():
                found = (pair.value, pair.end)
            at = pair.next
        if found[1] < 0:
            return None
        return String(unsafe_from_utf8=text[found[0] : found[1]])

    def to_dict(self) -> Dict[String, String]:
        """Every cookie, in the order each name first came."""
        var out = Dict[String, String]()
        var text = self._text.as_bytes()
        var at = 0
        while at < len(text):
            var pair = _next_pair(text, at)
            if pair.name_end > pair.start:
                out[String(unsafe_from_utf8=text[pair.start : pair.name_end])] = String(
                    unsafe_from_utf8=text[pair.value : pair.end]
                )
            at = pair.next
        return out^

    @always_inline
    def __contains__(self, key: String) -> Bool:
        return Bool(self._find(key))

    @always_inline
    def __getitem__(self, key: String) raises -> String:
        # Cookie names are case-sensitive (RFC 6265 §4.1.1), and `__contains__`
        # and `to_header` have always treated them that way. Lowercasing only
        # here meant a jar holding `sessionid` answered `get("sessionid")` but
        # a jar holding `sessionId` answered nothing to any spelling at all.
        guard case .some(value) = self._find(key) else:
            raise Error("the request has no cookie named ", key)
        return value

    def get(self, key: String) -> Optional[String]:
        return self._find(key)

    def to_header(self) -> Optional[Header]:
        comptime equal = "="
        var cookies = self.to_dict()
        if len(cookies) == 0:
            return None

        var header_value = List[String]()
        for cookie in cookies.items():
            header_value.append(cookie.key + equal + cookie.value)
        return Header(HeaderKey.COOKIE, StaticString("; ").join(header_value))

    def write_to[T: Writer](self, mut writer: T):
        var header = self.to_header()
        if header:
            write_header(writer, header.value().key, header.value().value)

    def __eq__(self, other: RequestCookieJar) -> Bool:
        """Whether both jars hold the same names with the same values.

        Each name is looked up in the other jar. Every cookie of one jar
        was compared with every cookie of the other, so a jar of two or
        more was unequal even to its own copy (review record LF30).
        """
        return self.to_dict() == other.to_dict()


@fieldwise_init
struct _Pair(TrivialRegisterPassable):
    """One pair of a `Cookie` value, by where it is in the text."""

    var start: Int
    var name_end: Int
    """`start` when the pair has no name, or no `=`: it is no cookie."""
    var value: Int
    var end: Int
    var next: Int


def _next_pair(text: Span[UInt8, _], at: Int) -> _Pair:
    """The pair that begins at `at` and runs to the next `;`, by the rules
    `add_pairs` states."""
    var stop = at
    var eq = -1
    while stop < len(text) and text[stop] != UInt8(ord(";")):
        if eq < 0 and text[stop] == UInt8(ord("=")):
            eq = stop
        stop += 1
    var start = at
    var end = stop
    while start < end and _is_space(text[start]):
        start += 1
    while end > start and _is_space(text[end - 1]):
        end -= 1
    if eq < 0:
        return _Pair(start, start, end, end, stop + 1)
    var name_end = eq
    while name_end > start and _is_space(text[name_end - 1]):
        name_end -= 1
    return _Pair(start, name_end, min(eq + 1, end), end, stop + 1)


@always_inline
def _is_space(c: UInt8) -> Bool:
    """What `String.strip` strips."""
    return c == 0x20 or (c >= 0x09 and c <= 0x0D) or (c >= 0x1C and c <= 0x1E)
