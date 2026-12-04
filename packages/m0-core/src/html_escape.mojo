"""HTML text escaping — the other half of "do not paste input into output".

`escape_json_string` next door makes a value safe inside a JSON document.
This makes one safe inside HTML *text* or a quoted *attribute*, which is a
different set of characters and a different failure if you use the wrong
one: JSON escaping leaves `<`, `>` and `&` untouched, so a title escaped as
JSON and then interpolated into markup still closes a tag and still opens a
`<script>`.

Five characters, the conservative set every server-side escaper uses:

    &  →  &amp;    first, or it would double-escape what follows
    <  →  &lt;
    >  →  &gt;
    "  →  &quot;   so a value can sit inside "..." without ending it
    '  →  &#x27;   and inside '...' likewise

That covers HTML text nodes and quoted attribute values. It is deliberately
NOT enough for: an unquoted attribute (`<a href=VALUE>`, where a space is
already an escape), a `<script>` or `<style>` body (which is not HTML at
all — its own parser runs first), a `javascript:`/`data:` URL, or a CSS or
event-handler context. Those need context-specific encoding, and no
single-argument function can supply it.

**Bytes above 0x7F pass through unchanged, and that is the point.** Mojo
strings are UTF-8. The obvious implementation walks bytes and rebuilds
non-ASCII ones with `chr(Int(b))`, which turns each continuation byte into
its own codepoint: `café` becomes `cafÃ©`. That bug shipped in the todo
demo's hand-rolled escaper and is the direct reason this lives in m0-core
once instead of in each app. UTF-8 has the property that makes the naive
loop safe here — no continuation byte can collide with an ASCII value — so
copying non-ASCII bytes verbatim is both correct and the fast path.
"""

from .hashing import _load_u64
from .json_escape import _HIGHS, _ONES


def escape_html(s: String) -> String:
    """Escape `s` for use as HTML text or inside a quoted attribute.

    See the module docstring for the contexts this does *not* cover.
    """
    var out = List[UInt8](capacity=s.byte_length() + 16)
    escape_html_into(out, s)
    # `Span(out)`, not `Span(unsafe_ptr=out.unsafe_ptr(), ...)`: the
    # pointer form carries no origin, so nothing keeps `out` alive across
    # the String construction and Mojo destroys at last use. It happens to
    # work; it should not have to.
    return String(unsafe_from_utf8=Span(out))


def escape_html_into(mut out: List[UInt8], s: String):
    """Append the escaped form of `s` to `out`.

    The buffer-appending form, for a caller assembling a page out of many
    values — the same reason `escape_json_string_into` exists.
    """
    escape_html_into(out, s.as_bytes())


def escape_html_into(mut out: List[UInt8], b: Span[UInt8, _]):
    """The same, of bytes the caller holds: a database column read into a
    buffer needs no String made of it.

    Eight bytes with none of the five among them are copied with their
    neighbours; a word holding one is written byte by byte.
    """
    var ptr = b.unsafe_ptr()
    var n = len(b)
    var i = 0
    while i + 8 <= n:
        var start = i
        while i + 8 <= n and not _has_special(_load_u64(ptr, i)):
            i += 8
        if i != start:
            out.extend(b[start:i])
        if i + 8 <= n:
            for k in range(i, i + 8):
                _escape_byte(out, b[k])
            i += 8
    for k in range(i, n):
        _escape_byte(out, b[k])


def _has_special(w: UInt64) -> Bool:
    """Whether any byte of `w` is one of the five."""
    var m: UInt64 = 0
    comptime for c in [ord("&"), ord("<"), ord(">"), ord('"'), ord("'")]:
        # A byte equal to `c` is zero in `x`, and only a zero byte borrows
        # first: the has-zero-byte test `_swar_escape_mask` uses.
        var x = w ^ (_ONES * UInt64(c))
        m |= (x - _ONES) & ~x
    return m & _HIGHS != 0


@inline(.always)
def _escape_byte(mut out: List[UInt8], c: UInt8):
    if c == UInt8(ord("&")):
        _append_ascii(out, "&amp;")
    elif c == UInt8(ord("<")):
        _append_ascii(out, "&lt;")
    elif c == UInt8(ord(">")):
        _append_ascii(out, "&gt;")
    elif c == UInt8(ord('"')):
        _append_ascii(out, "&quot;")
    elif c == UInt8(ord("'")):
        # `&apos;` is XML; `&#x27;` is what HTML 4 documents understand
        # too, and every escaper settled on it for that reason.
        _append_ascii(out, "&#x27;")
    else:
        # Every other byte, ASCII or UTF-8 continuation, verbatim.
        out.append(c)


def _append_ascii(mut out: List[UInt8], lit: StaticString):
    for c in lit.as_bytes():
        out.append(c)
