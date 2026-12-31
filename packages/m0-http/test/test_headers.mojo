"""Tests for `Headers`, whose storage is one allocation, the names and values
from its start and their entries from its end, rather than a
`Dict[String, String]`.

That substitution is invisible through the public API by design, which is
exactly why it needs tests of its own: every existing suite exercises
`Headers` only indirectly, through routing, parsing and the smoke apps, so
none of them would notice the semantics below drifting. Each test here pins
a behaviour the Dict gave for free and that storage has to implement by hand —
case folding, last-value-wins on duplicates, index shifting after a `pop`,
and reading a value without materializing a String.
"""

from m0_server.header import (
    Headers,
    Header,
    HeaderKey,
    ascii_lower_byte,
    name_is,
    parse_request_headers,
)
from std.random import random_ui64, seed
from std.testing import assert_equal, assert_true, assert_false, TestSuite


def value_of(headers: Headers, key: String) raises -> String:
    """Fetch a header's value, failing the test if it is absent.

    `get(key).value()` aborts the process when the key is missing, so a
    broken lookup would surface as an opaque crash with no test name
    attached. Routing every lookup assertion through here turns the same
    regression into a named failure.
    """
    var found = headers.get(key)
    assert_true(Bool(found), String("expected header to be present: ", key))
    return found.value()


# --- Lookup and case folding ------------------------------------------------


def test_lookup_is_case_insensitive() raises:
    """A probe in any case finds a header stored in any other case."""
    var headers = Headers()
    headers["Content-Type"] = "application/json"

    assert_equal(value_of(headers, "content-type"), "application/json")
    assert_equal(value_of(headers, "Content-Type"), "application/json")
    assert_equal(value_of(headers, "CONTENT-TYPE"), "application/json")
    assert_equal(value_of(headers, "CoNtEnT-tYpE"), "application/json")


def test_names_are_stored_lowercased() raises:
    """However a name arrives, it is stored (and enumerated) lowercase.

    The WSGI `environ` projection builds `HTTP_*` keys off `keys()`, so a
    stored name that kept its original case would produce the wrong environ
    key for every mixed-case header a client sends.
    """
    var headers = Headers()
    headers["X-Custom-Header"] = "v"

    var names = headers.keys()
    assert_equal(len(names), 1)
    assert_equal(names[0], "x-custom-header")


def test_contains_is_case_insensitive() raises:
    var headers = Headers()
    headers["Accept"] = "text/html"

    assert_true("accept" in headers)
    assert_true("ACCEPT" in headers)
    assert_false("accept-encoding" in headers)


def test_missing_key_returns_none_and_raises_on_subscript() raises:
    var headers = Headers()
    headers["a"] = "1"

    assert_false(Bool(headers.get("nope")))
    var raised = False
    try:
        _ = headers["nope"]
    except:
        raised = True
    assert_true(raised)


def test_lookup_does_not_match_on_prefix() raises:
    """Length is compared before bytes; a prefix must not match.

    The scan compares lengths first as a fast reject, so this is the test
    that would catch that check being dropped or inverted.
    """
    var headers = Headers()
    headers["content-type"] = "text/plain"

    assert_false("content" in headers)
    assert_false("content-type-extra" in headers)
    assert_true("content-type" in headers)


# --- Insertion, overwrite, duplicates ---------------------------------------


def test_overwrite_replaces_value_and_keeps_one_entry() raises:
    """Setting an existing name overwrites rather than appending.

    The blob strands the old value bytes instead of compacting, so the
    thing to assert is that the *index* still holds a single entry
    pointing at the new value.
    """
    var headers = Headers()
    headers["x"] = "first"
    headers["x"] = "second"

    assert_equal(value_of(headers, "x"), "second")
    assert_equal(headers.count(), 1)
    assert_equal(len(headers.keys()), 1)


def test_overwrite_matches_case_insensitively() raises:
    """A differently-cased name overwrites; it does not create a second entry."""
    var headers = Headers()
    headers["Set-Cookie-Ish"] = "a"
    headers["set-cookie-ish"] = "b"

    assert_equal(headers.count(), 1)
    assert_equal(value_of(headers, "SET-COOKIE-ISH"), "b")


def test_repeated_overwrite_stays_correct() raises:
    """Many overwrites keep resolving to the newest value.

    Each one appends to the blob and repoints the index, so this walks the
    path where stranded bytes accumulate and the offsets must stay right.
    """
    var headers = Headers()
    for i in range(20):
        headers["counter"] = String(i)

    assert_equal(headers.count(), 1)
    assert_equal(value_of(headers, "counter"), "19")


def test_insertion_order_is_preserved() raises:
    """Names enumerate in insertion order — the Dict never promised this."""
    var headers = Headers()
    headers["first"] = "1"
    headers["second"] = "2"
    headers["third"] = "3"

    var names = headers.keys()
    assert_equal(len(names), 3)
    assert_equal(names[0], "first")
    assert_equal(names[1], "second")
    assert_equal(names[2], "third")


def test_overwrite_does_not_move_a_header_in_the_order() raises:
    """Overwriting a value keeps the name where it was first inserted."""
    var headers = Headers()
    headers["a"] = "1"
    headers["b"] = "2"
    headers["a"] = "999"

    var names = headers.keys()
    assert_equal(len(names), 2)
    assert_equal(names[0], "a")
    assert_equal(names[1], "b")
    assert_equal(value_of(headers, "a"), "999")


def test_empty_value_round_trips() raises:
    """A zero-length value is present, distinct from absent."""
    var headers = Headers()
    headers["x-empty"] = ""

    assert_true("x-empty" in headers)
    assert_equal(value_of(headers, "x-empty"), "")


def test_variadic_constructor_populates() raises:
    var headers = Headers(
        Header(HeaderKey.CONTENT_TYPE, "text/html"),
        Header("X-Trace", "abc"),
    )

    assert_equal(headers.count(), 2)
    assert_equal(value_of(headers, "content-type"), "text/html")
    assert_equal(value_of(headers, "x-trace"), "abc")


# --- pop --------------------------------------------------------------------


def test_pop_removes_only_the_named_header() raises:
    """`pop` drops one index entry; the neighbours keep their values.

    Four parallel arrays have to shift in lockstep here — this is the test
    that catches one of them being missed.
    """
    var headers = Headers()
    headers["a"] = "1"
    headers["b"] = "2"
    headers["c"] = "3"

    headers.pop("b")

    assert_equal(headers.count(), 2)
    assert_false("b" in headers)
    assert_equal(value_of(headers, "a"), "1")
    assert_equal(value_of(headers, "c"), "3")


def test_pop_is_case_insensitive_and_absent_is_a_noop() raises:
    var headers = Headers()
    headers["Content-Length"] = "5"

    headers.pop("nonexistent")
    assert_equal(headers.count(), 1)

    headers.pop("CONTENT-LENGTH")
    assert_equal(headers.count(), 0)
    assert_true(headers.empty())


def test_set_after_pop_reuses_the_name_correctly() raises:
    """Re-adding a popped name appends a fresh entry with the new value.

    The popped name's bytes are still in the blob; a lookup must resolve
    through the index, not by scanning those orphaned bytes.
    """
    var headers = Headers()
    headers["a"] = "1"
    headers["b"] = "2"
    headers.pop("a")
    headers["a"] = "reborn"

    assert_equal(headers.count(), 2)
    assert_equal(value_of(headers, "a"), "reborn")
    assert_equal(value_of(headers, "b"), "2")

    var names = headers.keys()
    assert_equal(names[0], "b")
    assert_equal(names[1], "a")


def test_pop_every_header_then_reuse() raises:
    var headers = Headers()
    headers["x"] = "1"
    headers["y"] = "2"
    headers.pop("x")
    headers.pop("y")
    assert_true(headers.empty())

    headers["z"] = "3"
    assert_equal(headers.count(), 1)
    assert_equal(value_of(headers, "z"), "3")


# --- content_length ---------------------------------------------------------


def test_content_length_parses_digits() raises:
    var headers = Headers()
    headers[HeaderKey.CONTENT_LENGTH] = "1234"
    assert_equal(headers.content_length(), 1234)


def test_content_length_absent_is_zero() raises:
    var headers = Headers()
    assert_equal(headers.content_length(), 0)


def test_content_length_rejects_non_numeric() raises:
    """Malformed values read as 0 rather than raising or partially parsing.

    This runs on the request path, where a bad Content-Length must not be
    able to produce a nonsense body length.
    """
    var headers = Headers()

    headers[HeaderKey.CONTENT_LENGTH] = ""
    assert_equal(headers.content_length(), 0)

    headers[HeaderKey.CONTENT_LENGTH] = "12abc"
    assert_equal(headers.content_length(), 0)

    headers[HeaderKey.CONTENT_LENGTH] = "abc"
    assert_equal(headers.content_length(), 0)

    headers[HeaderKey.CONTENT_LENGTH] = "-5"
    assert_equal(headers.content_length(), 0)

    headers[HeaderKey.CONTENT_LENGTH] = "1 2"
    assert_equal(headers.content_length(), 0)


def test_content_length_zero_and_large() raises:
    var headers = Headers()

    headers[HeaderKey.CONTENT_LENGTH] = "0"
    assert_equal(headers.content_length(), 0)

    headers[HeaderKey.CONTENT_LENGTH] = "4194304"
    assert_equal(headers.content_length(), 4194304)


# --- value_equals_ignore_case ------------------------------------------------


def test_value_equals_ignore_case() raises:
    """The allocation-free comparison behind `Connection: close`."""
    var headers = Headers()
    headers[HeaderKey.CONNECTION] = "close"
    assert_true(headers.value_equals_ignore_case(HeaderKey.CONNECTION, "close"))
    assert_true(headers.value_equals_ignore_case(HeaderKey.CONNECTION, "CLOSE"))

    headers[HeaderKey.CONNECTION] = "Close"
    assert_true(headers.value_equals_ignore_case(HeaderKey.CONNECTION, "close"))

    headers[HeaderKey.CONNECTION] = "CLOSE"
    assert_true(headers.value_equals_ignore_case(HeaderKey.CONNECTION, "close"))


def test_value_equals_ignore_case_rejects_mismatches() raises:
    var headers = Headers()
    headers[HeaderKey.CONNECTION] = "keep-alive"

    assert_false(headers.value_equals_ignore_case(HeaderKey.CONNECTION, "close"))
    # Absent header is not a match.
    assert_false(headers.value_equals_ignore_case("x-absent", "close"))
    # A prefix of the value is not a match.
    assert_false(headers.value_equals_ignore_case(HeaderKey.CONNECTION, "keep"))


# --- Round trip through the parser ------------------------------------------


def test_parsed_request_headers_are_queryable() raises:
    """Headers filled by the parser behave like ones set by hand.

    The parser writes through `set_bytes` with slices of the receive
    buffer rather than through `__setitem__`, so it is a second, separate
    path into the same storage.
    """
    var raw = String(
        "GET / HTTP/1.1\r\n",
        "Host: example.com\r\n",
        "Content-Type: application/json\r\n",
        "X-Mixed-Case: Value\r\n",
        "\r\n",
    )
    var parsed = parse_request_headers(raw.as_bytes())

    assert_equal(value_of(parsed.headers, "host"), "example.com")
    assert_equal(value_of(parsed.headers, "HOST"), "example.com")
    assert_equal(value_of(parsed.headers, "content-type"), "application/json")
    # The name folds, the value does not.
    assert_equal(value_of(parsed.headers, "x-mixed-case"), "Value")


def test_parser_trims_surrounding_whitespace_from_values() raises:
    """RFC 9110 §5.5 OWS is trimmed by moving span endpoints, not `.strip()`."""
    var raw = String(
        "GET / HTTP/1.1\r\n",
        "Host: example.com\r\n",
        "X-Padded:    spaced out   \r\n",
        "\r\n",
    )
    var parsed = parse_request_headers(raw.as_bytes())
    assert_equal(value_of(parsed.headers, "x-padded"), "spaced out")


def test_parsed_headers_can_be_overwritten_afterwards() raises:
    """A response path mutating parsed headers must not corrupt the blob.

    This is the mixed path: bytes appended by the parser, then more
    appended by `__setitem__` on the same instance.
    """
    var raw = String(
        "GET / HTTP/1.1\r\n",
        "Host: example.com\r\n",
        "Content-Type: text/plain\r\n",
        "\r\n",
    )
    var parsed = parse_request_headers(raw.as_bytes())
    var headers = parsed.headers.copy()

    headers["Content-Type"] = "application/json"
    headers["X-Added"] = "new"
    headers.pop("host")

    assert_equal(value_of(headers, "content-type"), "application/json")
    assert_equal(value_of(headers, "x-added"), "new")
    assert_false("host" in headers)


def test_duplicate_names_keep_the_last_value() raises:
    """Repeated non-cookie names collapse to the last one seen.

    Matches the `Dict` this replaced, where a second insert overwrote the
    first. (Content-Length, Transfer-Encoding and Host are exempt: a
    duplicate of any of them is rejected outright, the first two as a
    request-smuggling vector and Host by RFC 9112 §3.2, asserted in
    test_parsing.mojo.)
    """
    var raw = String(
        "GET / HTTP/1.1\r\n",
        "Host: example.com\r\n",
        "X-Dup: one\r\n",
        "X-Dup: two\r\n",
        "\r\n",
    )
    var parsed = parse_request_headers(raw.as_bytes())

    assert_equal(value_of(parsed.headers, "x-dup"), "two")


# --- Whole-collection behaviour ---------------------------------------------


def test_empty_headers() raises:
    var headers = Headers()
    assert_true(headers.empty())
    assert_equal(headers.count(), 0)
    assert_equal(len(headers.keys()), 0)
    assert_false("anything" in headers)


def test_equality_ignores_insertion_order() raises:
    """Two collections with the same pairs compare equal either way round."""
    var a = Headers()
    a["x"] = "1"
    a["y"] = "2"

    var b = Headers()
    b["y"] = "2"
    b["x"] = "1"

    assert_true(a == b)

    b["z"] = "3"
    assert_false(a == b)


def test_copy_is_independent() raises:
    """A copy owns its own blob; mutating one must not touch the other."""
    var original = Headers()
    original["shared"] = "before"

    var duplicate = original.copy()
    duplicate["shared"] = "after"
    duplicate["only-in-copy"] = "yes"

    assert_equal(value_of(original, "shared"), "before")
    assert_equal(original.count(), 1)
    assert_equal(value_of(duplicate, "shared"), "after")
    assert_equal(duplicate.count(), 2)


def test_many_headers_all_resolve() raises:
    """Lookup is a linear scan; make sure it stays correct at depth.

    The parser admits up to 100 headers, so this covers the far end of the
    range where an offset or length mix-up would surface as a wrong value
    rather than a crash.
    """
    var headers = Headers()
    for i in range(60):
        headers[String("x-header-", i)] = String("value-", i)

    assert_equal(headers.count(), 60)
    for i in range(60):
        assert_equal(value_of(headers, String("X-Header-", i)), String("value-", i))

    assert_false("x-header-60" in headers)


def test_random_edits_leave_what_a_dict_would_hold() raises:
    """Names and values grow from one end of the allocation and their entries
    from the other, so a wrong bound writes one over the other. Random sets,
    overwrites shorter and longer, removals, reservations and copies, each
    checked whole against a `Dict` given the same, order included.
    """
    seed(20261230)
    var names = [
        "host", "Cookie", "content-length", "X-A", "x-b", "x-a-longer-name-than-eight",
        "Connection", "date", "x-c", "Server",
    ]
    for _ in range(50):
        var held = Headers()
        var model = Dict[String, String]()
        for step in range(40):
            var name = String(names[Int(random_ui64(0, UInt64(len(names) - 1)))])
            var pick = random_ui64(0, 9)
            if pick == 0:
                held.pop(name)
                if name.lower() in model:
                    _ = model.pop(name.lower())
            elif pick == 1:
                held.reserve(Int(random_ui64(0, 100)), Int(random_ui64(0, 4)))
            elif pick == 2:
                held = held.copy()
            else:
                var letter = UInt8(ord("a") + step % 26)
                var most = UInt64(200 if pick == 3 else 20)
                var value = List[UInt8](length=Int(random_ui64(0, most)), fill=letter)
                held.set_bytes(name.as_bytes(), Span(value))
                model[name.lower()] = String(unsafe_from_utf8=Span(value))
            assert_equal(held.count(), len(model))
            var i = 0
            for e in model.items():
                assert_equal(String(unsafe_from_utf8=held.name_span(i)), e.key)
                assert_equal(String(unsafe_from_utf8=held.value_span(i)), e.value)
                assert_equal(value_of(held, e.key), e.value)
                i += 1
            assert_equal(name in held, name.lower() in model)


def test_cookie_header_survives_parsing() raises:
    """`Cookie` must stay in `headers`, not only in the jar.

    A WSGI application is handed the raw field and parses cookies itself, so
    diverting it out of `headers` erased `HTTP_COOKIE` from the environ — and
    with it every session, login and CSRF check.
    """
    var raw = String(
        "GET / HTTP/1.1\r\n",
        "Host: example.com\r\n",
        "Cookie: sessionid=abc123; csrftoken=xyz789\r\n",
        "\r\n",
    )
    var parsed = parse_request_headers(raw.as_bytes())

    assert_equal(
        value_of(parsed.headers, "cookie"), "sessionid=abc123; csrftoken=xyz789"
    )


def test_split_cookie_headers_rejoin() raises:
    """Several `Cookie` fields are one "; "-joined list, not a last-wins race.

    `Headers` is a unique-key map, so the join has to happen after the parse
    loop; setting per line would keep only the final field.
    """
    var raw = String(
        "GET / HTTP/1.1\r\n",
        "Host: example.com\r\n",
        "Cookie: a=1\r\n",
        "Cookie: b=2\r\n",
        "\r\n",
    )
    var parsed = parse_request_headers(raw.as_bytes())

    assert_equal(value_of(parsed.headers, "cookie"), "a=1; b=2")


def test_set_cookie_on_a_request_is_an_ordinary_header() raises:
    """`Set-Cookie` is a response field; on a request it is not a cookie.

    It used to be folded into the request's own cookie list, which invented a
    request cookie the client never sent.
    """
    var raw = String(
        "GET / HTTP/1.1\r\n",
        "Host: example.com\r\n",
        "Set-Cookie: injected=1\r\n",
        "\r\n",
    )
    var parsed = parse_request_headers(raw.as_bytes())

    assert_equal(value_of(parsed.headers, "set-cookie"), "injected=1")
    assert_false("cookie" in parsed.headers)
    assert_equal(parsed.cookie, "")


def test_no_cookie_header_leaves_none_behind() raises:
    """A request without cookies must not gain an empty `Cookie` field."""
    var raw = String("GET / HTTP/1.1\r\n", "Host: example.com\r\n", "\r\n")
    var parsed = parse_request_headers(raw.as_bytes())

    assert_false("cookie" in parsed.headers)


# --- name_is / ascii_lower_byte ----------------------------------------------
#
# These had no direct tests despite being the whole of header-name case
# folding, and they now have two callers rather than one: the request parser
# dispatches Set-Cookie through `name_is`, and `m0-wsgi`'s `build_response`
# does the same on the way back out (where it replaced a `.lower()` that cost
# 3.2 us per header). A silent break here would misroute Set-Cookie in both
# directions at once.


def test_name_is_matches_regardless_of_case() raises:
    """The point of the function: no allocation, no case sensitivity."""
    assert_true(name_is("set-cookie".as_bytes(), HeaderKey.SET_COOKIE))
    assert_true(name_is("Set-Cookie".as_bytes(), HeaderKey.SET_COOKIE))
    assert_true(name_is("SET-COOKIE".as_bytes(), HeaderKey.SET_COOKIE))
    assert_true(name_is("sEt-CoOkIe".as_bytes(), HeaderKey.SET_COOKIE))


def test_name_is_rejects_near_misses() raises:
    """Length and content both matter — a prefix is not a match."""
    assert_false(name_is("set-cooki".as_bytes(), HeaderKey.SET_COOKIE))
    assert_false(name_is("set-cookies".as_bytes(), HeaderKey.SET_COOKIE))
    assert_false(name_is("".as_bytes(), HeaderKey.SET_COOKIE))
    assert_false(name_is("cookie".as_bytes(), HeaderKey.SET_COOKIE))
    assert_false(name_is("xet-cookie".as_bytes(), HeaderKey.SET_COOKIE))


def test_ascii_lower_byte_boundaries() raises:
    """The classic off-by-one: `@` and `[` bracket A-Z and must NOT fold.

    `ascii_lower_byte` ORs in 0x20 for bytes in [0x41, 0x5A]. Widen that
    range by one in either direction and `@` (0x40) becomes a backtick,
    `[` (0x5B) becomes `{` — which no test above would notice, because
    neither character appears in a header name anyone writes.
    """
    assert_equal(Int(ascii_lower_byte(0x40)), 0x40)  # @  just below 'A'
    assert_equal(Int(ascii_lower_byte(0x41)), 0x61)  # A -> a
    assert_equal(Int(ascii_lower_byte(0x5A)), 0x7A)  # Z -> z
    assert_equal(Int(ascii_lower_byte(0x5B)), 0x5B)  # [  just above 'Z'


def test_ascii_lower_byte_leaves_non_letters_alone() raises:
    """Digits, hyphens and already-lowercase bytes pass through unchanged."""
    for b in ["-", "0", "9", "_", "a", "z", "~"]:
        var raw = b.as_bytes()[0]
        assert_equal(Int(ascii_lower_byte(raw)), Int(raw))


def test_name_is_is_ascii_only_by_design() raises:
    """A byte above 0x7F is passed through, not Unicode-folded.

    RFC 9110 section 5.1 defines field names as ASCII tokens, so this is
    correct rather than a limitation — and it is the one way `name_is`
    differs from the `String.lower()` it replaced in `build_response`.
    """
    var high = List[UInt8](capacity=2)
    high.append(0xC3)
    high.append(0x89)  # U+00C9, 'E' with acute, in UTF-8
    assert_equal(Int(ascii_lower_byte(high[0])), 0xC3)
    assert_equal(Int(ascii_lower_byte(high[1])), 0x89)
    assert_false(name_is(Span(high), HeaderKey.SET_COOKIE))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()


def test_known_name_index_agrees_with_a_scan() raises:
    """Every `KH_*` name resolves to the entry a plain scan finds, present
    or absent, whatever else the collection holds and in any case."""
    var h = Headers()
    h["Accept"] = "text/html"
    h["Content-Length"] = "12"
    h["X-Thread"] = "1"
    h["Connection"] = "close"
    h["Host"] = "example.org"
    h["Cookie"] = "a=1"
    var probes: List[String] = [
        "content-length", "Content-Type", "CONNECTION", "transfer-encoding",
        "host", "Date", "cookie", "Upgrade", "expect", "Server", "accept",
        "x-thread", "nothing",
    ]
    for p in probes:
        var scan = -1
        for i in range(h.count()):
            if h._name_matches(i, p.as_bytes()):
                scan = i
                break
        assert_equal(h._find(p.as_bytes()), scan, p)


def test_known_name_index_survives_pop_and_reinsert() raises:
    var h = Headers()
    h["Content-Type"] = "text/plain"
    h["Content-Length"] = "5"
    h["Connection"] = "keep-alive"
    h["Date"] = "now"
    h.pop("content-type")
    assert_equal(h.get("content-length").value(), "5")
    assert_equal(h.get("connection").value(), "keep-alive")
    assert_equal(h.get("date").value(), "now")
    assert_true("content-type" not in h)
    h.pop("connection")
    assert_true("connection" not in h)
    assert_equal(h.get("date").value(), "now")
    h["Connection"] = "close"
    assert_equal(h.get("connection").value(), "close")
    assert_equal(h.count(), 3)
    h["content-length"] = "6"
    assert_equal(h.get("content-length").value(), "6")
    assert_equal(h.count(), 3)


def test_presence_word_never_hides_a_present_name() raises:
    """Names that share a presence bit still resolve; the word only ever
    proves absence."""
    var h = Headers()
    # `_presence_bit` is length, first and last byte: these three collide.
    h["abcx"] = "1"
    h["abdx"] = "2"
    h["aeex"] = "3"
    assert_equal(h.get("abcx").value(), "1")
    assert_equal(h.get("abdx").value(), "2")
    assert_equal(h.get("aeex").value(), "3")
    assert_true("abfx" not in h)
    h["ABDX"] = "4"
    assert_equal(h.get("abdx").value(), "4")
    assert_equal(h.count(), 3)


def test_known_names_from_the_parser_are_indexed() raises:
    var req = String(
        "GET / HTTP/1.1\r\nHOST: h\r\nCookie: a=1\r\nCookie: b=2\r\n"
        "Expect: 100-continue\r\nUpgrade: websocket\r\n\r\n"
    )
    var parsed = parse_request_headers(req.as_bytes())
    assert_equal(parsed.headers.get("host").value(), "h")
    assert_equal(parsed.headers.get("cookie").value(), "a=1; b=2")
    assert_equal(parsed.headers.get("expect").value(), "100-continue")
    assert_equal(parsed.headers.get("upgrade").value(), "websocket")
    assert_true(parsed.headers.value_equals_ignore_case("expect", "100-CONTINUE"))
    assert_equal(parsed.headers.content_length(), 0)
    assert_true("content-length" not in parsed.headers)
