"""
JSON field extraction — typed extractors for string, int, number, and bool fields.

Extracts top-level values from JSON objects. The field locator walks the
object structurally (tracking string and depth state) so it will not match
field-name-like substrings appearing inside string values or nested objects.

`parse_json_field` decodes the standard JSON escape set (\\" \\\\ \\/ \\b \\f
\\n \\r \\t \\uXXXX, including surrogate pairs). Unknown escapes return the
empty string (the documented "not found" sentinel) so silently-wrong data is
never returned to callers.
"""


def _is_ws(b: UInt8) -> Bool:
    """Check if byte is JSON whitespace (space, tab, newline, carriage return)."""
    return b == 0x20 or b == 0x09 or b == 0x0A or b == 0x0D


def _hex_digit(b: UInt8) -> Int:
    """Decode a single ASCII hex digit. Returns -1 if not a hex digit."""
    if b >= 0x30 and b <= 0x39:
        return Int(b) - 0x30
    if b >= 0x41 and b <= 0x46:
        return Int(b) - 0x41 + 10
    if b >= 0x61 and b <= 0x66:
        return Int(b) - 0x61 + 10
    return -1


def _append_utf8(mut out: List[UInt8], cp: Int) -> None:
    """Encode a Unicode code point as UTF-8 and append to `out`.

    Caller is responsible for ensuring `cp` is in [0, 0x10FFFF] and is not
    a surrogate. Surrogates are filtered upstream.
    """
    if cp < 0x80:
        out.append(UInt8(cp))
    elif cp < 0x800:
        out.append(UInt8(0xC0 | (cp >> 6)))
        out.append(UInt8(0x80 | (cp & 0x3F)))
    elif cp < 0x10000:
        out.append(UInt8(0xE0 | (cp >> 12)))
        out.append(UInt8(0x80 | ((cp >> 6) & 0x3F)))
        out.append(UInt8(0x80 | (cp & 0x3F)))
    else:
        out.append(UInt8(0xF0 | (cp >> 18)))
        out.append(UInt8(0x80 | ((cp >> 12) & 0x3F)))
        out.append(UInt8(0x80 | ((cp >> 6) & 0x3F)))
        out.append(UInt8(0x80 | (cp & 0x3F)))


def _skip_string(bytes: Span[UInt8, _], blen: Int, start: Int) -> Int:
    """Skip a JSON string starting at the opening quote. Returns the offset
    just past the closing quote, or -1 if the string is unterminated."""
    var i = start + 1
    while i < blen:
        var b = bytes[i]
        if b == 0x5C:  # backslash — skip the escape (including 6-byte \\uXXXX)
            i += 2
        elif b == 0x22:  # closing quote
            return i + 1
        else:
            i += 1
    return -1


def _skip_value(bytes: Span[UInt8, _], blen: Int, start: Int) -> Int:
    """Skip a JSON value (string, number, literal, object, or array). Returns
    the offset just past the value, or -1 on malformed input."""
    var i = start
    if i >= blen:
        return -1
    var b = bytes[i]
    if b == 0x22:  # string
        return _skip_string(bytes, blen, i)
    if b == 0x7B or b == 0x5B:  # '{' or '['
        var depth = 1
        i += 1
        while i < blen and depth > 0:
            var c = bytes[i]
            if c == 0x22:
                i = _skip_string(bytes, blen, i)
                if i == -1:
                    return -1
                continue
            if c == 0x7B or c == 0x5B:
                depth += 1
            elif c == 0x7D or c == 0x5D:
                depth -= 1
            i += 1
        if depth != 0:
            return -1
        return i
    # number, true, false, null — scan until a structural byte
    while i < blen:
        var c = bytes[i]
        if c == 0x2C or c == 0x7D or c == 0x5D or _is_ws(c):
            return i
        i += 1
    return i


def _find_value_start(body: String, field: String) -> Int:
    """Locate the byte offset of the value for top-level `field` in a JSON object.

    Structural scan: enters the outermost `{`, then at depth 1 reads each
    quoted key and compares it byte-wise against `field`. Skips matching
    values when the key does not match. Returns -1 if the field is not
    present at the top level (nested objects are not searched).
    """
    var bytes = body.as_bytes()
    var blen = body.byte_length()
    var field_bytes = field.as_bytes()
    var flen = field.byte_length()

    var i = 0
    while i < blen and _is_ws(bytes[i]):
        i += 1
    if i >= blen or bytes[i] != 0x7B:  # '{'
        return -1
    i += 1

    while i < blen:
        while i < blen and _is_ws(bytes[i]):
            i += 1
        if i >= blen:
            return -1
        if bytes[i] == 0x7D:  # '}'
            return -1
        if bytes[i] != 0x22:  # expected key opening quote
            return -1

        # Compare the key against `field` byte-by-byte, honoring escapes
        # only enough to keep the offsets aligned. (Field names with escapes
        # are rare and not supported; such keys simply won't match.)
        var key_start = i + 1
        var k = key_start
        var matches = True
        var field_idx = 0
        while k < blen:
            var kb = bytes[k]
            if kb == 0x5C:  # escape inside key — bail on match
                matches = False
                k += 2
                continue
            if kb == 0x22:  # closing quote
                break
            if matches:
                if field_idx >= flen or kb != field_bytes[field_idx]:
                    matches = False
                field_idx += 1
            k += 1
        if k >= blen or bytes[k] != 0x22:
            return -1
        if matches and field_idx != flen:
            matches = False

        i = k + 1
        while i < blen and _is_ws(bytes[i]):
            i += 1
        if i >= blen or bytes[i] != 0x3A:  # ':'
            return -1
        i += 1
        while i < blen and _is_ws(bytes[i]):
            i += 1
        if i >= blen:
            return -1

        if matches:
            return i

        # Skip the value, then expect ',' or '}'
        i = _skip_value(bytes, blen, i)
        if i == -1:
            return -1
        while i < blen and _is_ws(bytes[i]):
            i += 1
        if i >= blen:
            return -1
        if bytes[i] == 0x7D:
            return -1
        if bytes[i] != 0x2C:
            return -1
        i += 1

    return -1


def parse_json_field(body: String, field: String) -> String:
    """Extract a string value for top-level `field` from a JSON object.

    Handles the full JSON escape set: \\" \\\\ \\/ \\b \\f \\n \\r \\t \\uXXXX
    (with surrogate-pair support for non-BMP code points). Returns an empty
    string if the field is not found, the value is not a string, or the
    value contains an unknown/malformed escape sequence — which is why
    `parse_json_string` exists, for a caller that must tell those apart
    from a real `""`.
    """
    var value = parse_json_string(body, field)
    if value:
        return value.value()
    return String("")


def has_json_field(body: String, field: String) -> Bool:
    """Whether top-level `field` is present, whatever its value's type."""
    return _find_value_start(body, field) != -1


def parse_json_raw(body: String, field: String) -> Optional[String]:
    """Top-level `field` as the JSON it was written in, whatever its type: an
    object to read the fields of in turn, or a value to send back as it came.
    None if it is absent or never ends."""
    var start = _find_value_start(body, field)
    if start == -1:
        return None
    var bytes = body.as_bytes()
    var end = _skip_value(bytes, len(bytes), start)
    if end == -1:
        return None
    return String(unsafe_from_utf8=bytes[start:end])


def json_keys(body: String) -> Optional[List[String]]:
    """The top-level keys of a JSON object, in the order written: what a
    caller that takes a fixed set of names checks a body against. A key is
    as written between its quotes, escapes and all, which is how
    `parse_json_raw` and the others match one. None for anything but a whole
    object: another type, a value missing, or an object that never ends."""
    var bytes = body.as_bytes()
    var blen = body.byte_length()
    var keys = List[String]()
    var i = _after_ws(bytes, blen, 0)
    if i >= blen or bytes[i] != 0x7B:  # '{'
        return None
    i = _after_ws(bytes, blen, i + 1)
    if i < blen and bytes[i] == 0x7D:  # '}'
        return keys^
    while i < blen:
        if bytes[i] != 0x22:
            return None
        var end = _skip_string(bytes, blen, i)
        if end == -1:
            return None
        keys.append(String(unsafe_from_utf8=bytes[i + 1 : end - 1]))
        i = _after_ws(bytes, blen, end)
        if i >= blen or bytes[i] != 0x3A:  # ':'
            return None
        var value = _after_ws(bytes, blen, i + 1)
        i = _skip_value(bytes, blen, value)
        # A literal's scan stops at the first structural byte, so `{"a":}`
        # would end its value where it began.
        if i == -1 or i == value:
            return None
        i = _after_ws(bytes, blen, i)
        if i >= blen:
            return None
        if bytes[i] == 0x7D:
            return keys^
        if bytes[i] != 0x2C:  # ','
            return None
        i = _after_ws(bytes, blen, i + 1)
    return None


def _after_ws(bytes: Span[UInt8, _], blen: Int, start: Int) -> Int:
    """The offset of the first byte at or after `start` that isn't JSON
    whitespace."""
    var i = start
    while i < blen and _is_ws(bytes[i]):
        i += 1
    return i


def parse_json_string(body: String, field: String) -> Optional[String]:
    """Top-level `field` as a string, or None if it is not one.

    None for a field that is absent, a value that is not a JSON string (an
    object, an array, a number, `true`, `null`), and a string with an
    unknown or malformed escape — every case `parse_json_field` reports as
    `""`, which a caller refusing untrusted input cannot tell from a real
    empty string. Ask `has_json_field` to tell absent from wrong-typed.

    Bytes at or above 0x80 pass through unvalidated, so the returned String
    holds whatever UTF-8 or non-UTF-8 the body held. The caller supplies
    UTF-8: for request or database text, clean it first, as `apps/table_notes`'
    `json_text` does (each undecodable byte becomes U+FFFD).
    """
    var i = _find_value_start(body, field)
    if i == -1:
        return None
    var bytes = body.as_bytes()
    var blen = body.byte_length()
    if bytes[i] != 0x22:  # '"'
        return None
    i += 1  # skip opening quote

    var result = List[UInt8](capacity=64)
    while i < blen:
        var b = bytes[i]
        if b == 0x22:  # closing quote
            return String(unsafe_from_utf8=Span(result))
        if b == 0x5C:
            if i + 1 >= blen:
                return None
            var nxt = bytes[i + 1]
            if nxt == 0x22:
                result.append(0x22); i += 2
            elif nxt == 0x5C:
                result.append(0x5C); i += 2
            elif nxt == 0x2F:
                result.append(0x2F); i += 2
            elif nxt == 0x62:  # \b
                result.append(0x08); i += 2
            elif nxt == 0x66:  # \f
                result.append(0x0C); i += 2
            elif nxt == 0x6E:
                result.append(0x0A); i += 2
            elif nxt == 0x72:
                result.append(0x0D); i += 2
            elif nxt == 0x74:
                result.append(0x09); i += 2
            elif nxt == 0x75:  # \uXXXX
                if i + 6 > blen:
                    return None
                var d0 = _hex_digit(bytes[i + 2])
                var d1 = _hex_digit(bytes[i + 3])
                var d2 = _hex_digit(bytes[i + 4])
                var d3 = _hex_digit(bytes[i + 5])
                if d0 == -1 or d1 == -1 or d2 == -1 or d3 == -1:
                    return None
                var cp = (d0 << 12) | (d1 << 8) | (d2 << 4) | d3
                if cp >= 0xD800 and cp <= 0xDBFF:
                    # High surrogate — expect a following \uDCxx low surrogate.
                    if i + 12 > blen or bytes[i + 6] != 0x5C or bytes[i + 7] != 0x75:
                        return None
                    var e0 = _hex_digit(bytes[i + 8])
                    var e1 = _hex_digit(bytes[i + 9])
                    var e2 = _hex_digit(bytes[i + 10])
                    var e3 = _hex_digit(bytes[i + 11])
                    if e0 == -1 or e1 == -1 or e2 == -1 or e3 == -1:
                        return None
                    var low = (e0 << 12) | (e1 << 8) | (e2 << 4) | e3
                    if low < 0xDC00 or low > 0xDFFF:
                        return None
                    var combined = 0x10000 + ((cp - 0xD800) << 10) + (low - 0xDC00)
                    _append_utf8(result, combined)
                    i += 12
                elif cp >= 0xDC00 and cp <= 0xDFFF:
                    return None  # lone low surrogate
                else:
                    _append_utf8(result, cp)
                    i += 6
            else:
                return None  # unknown escape — strict reject
        else:
            result.append(b)
            i += 1

    return None  # unterminated string


def _is_digit(b: UInt8) -> Bool:
    """Check if byte is an ASCII decimal digit."""
    return b >= 0x30 and b <= 0x39


def _skip_digits(bytes: Span[UInt8, _], blen: Int, start: Int) -> Int:
    """Return the offset of the first byte at or after `start` that is not a digit."""
    var i = start
    while i < blen and _is_digit(bytes[i]):
        i += 1
    return i


def _ends_a_value(bytes: Span[UInt8, _], blen: Int, at: Int) -> Bool:
    """Whether a JSON value may end at `at`: the end of the body, whitespace,
    `,`, `}` or `]`."""
    if at >= blen:
        return True
    var c = bytes[at]
    return _is_ws(c) or c == 0x2C or c == 0x7D or c == 0x5D


def _scan_json_number(
    bytes: Span[UInt8, _], blen: Int, start: Int, integer: Bool
) -> Int:
    """Return the offset just past a JSON number at `start`, or -1 if none.

    RFC 8259 section 6, whole: an optional `-`; then `0` alone, or a digit
    1-9 and the digits after it, so `01` is refused; then, unless
    `integer`, an optional fraction (`.` and at least one digit) and an
    optional exponent (`e` or `E`, an optional sign, at least one digit).
    The number must end where a JSON value may -- at whitespace, `,`,
    `}`, `]` or the end of the body -- so `12abc`, `1.5.3` and, when
    `integer`, `1.9` and `1e3` are refused rather than read in part.
    """
    var i = start
    if i < blen and bytes[i] == 0x2D:  # '-'
        i += 1
    if i >= blen or not _is_digit(bytes[i]):
        return -1
    if bytes[i] == 0x30:  # '0' stands alone; a digit after it ends nothing
        i += 1
    else:
        i = _skip_digits(bytes, blen, i)
    if not integer:
        if i < blen and bytes[i] == 0x2E:  # '.'
            i += 1
            if i >= blen or not _is_digit(bytes[i]):
                return -1
            i = _skip_digits(bytes, blen, i)
        if i < blen and (bytes[i] == 0x65 or bytes[i] == 0x45):  # 'e' 'E'
            i += 1
            if i < blen and (bytes[i] == 0x2B or bytes[i] == 0x2D):
                i += 1
            if i >= blen or not _is_digit(bytes[i]):
                return -1
            i = _skip_digits(bytes, blen, i)
    if not _ends_a_value(bytes, blen, i):
        return -1
    return i


def parse_json_int(body: String, field: String) -> Optional[Int]:
    """Extract an integer value for top-level `field` from a JSON object.

    Returns `None` if the field is missing or not a valid integer: JSON's
    grammar for one, `-` and digits with no zero before other digits
    (`01` is refused), ending where its digits do -- at whitespace, `,`,
    `}`, `]` or the end of the body -- so a fraction (`1.9`), an exponent
    (`1e3`) or anything else after the digits is refused rather than read
    as its leading digits; `parse_json_number` reads the first two.
    A value outside `Int`'s range (past 9223372036854775807 or below
    -9223372036854775808) is `None`, never a wrapped number.
    """
    var i = _find_value_start(body, field)
    if i == -1:
        return None
    var bytes = body.as_bytes()
    var blen = body.byte_length()

    var end = _scan_json_number(bytes, blen, i, integer=True)
    if end == -1:
        return None

    var negative = bytes[i] == 0x2D  # '-'
    if negative:
        i += 1
    # Accumulate downwards, so Int's smallest value fits and its largest
    # negated does not; each step is checked before the multiply-add. The
    # cutoff is Int.MIN truncated toward zero, whose last digit is 8.
    comptime CUTOFF = -922337203685477580
    var result = 0
    while i < end:
        var d = Int(bytes[i]) - 0x30
        if result < CUTOFF or (result == CUTOFF and d > 8):
            return None
        result = result * 10 - d
        i += 1

    if negative:
        return Optional[Int](result)
    if result == -9223372036854775807 - 1:
        return None
    return Optional[Int](-result)


def parse_json_number(body: String, field: String) -> Optional[Float64]:
    """Extract a numeric value (int or float) for top-level `field`.

    Returns `None` if the field is missing or not a valid JSON number by
    RFC 8259's grammar: no zero before other digits, a digit after `.` and
    after an exponent's sign, and the number ending at whitespace, `,`,
    `}`, `]` or the end of the body, so `12abc` is refused, not read as 12.
    """
    var i = _find_value_start(body, field)
    if i == -1:
        return None
    var bytes = body.as_bytes()
    var blen = body.byte_length()

    var start = i
    i = _scan_json_number(bytes, blen, start, integer=False)
    if i == -1:
        return None

    # A byte-span slice, never `body[byte=start:i]` (SPEC G14): the body is
    # request bytes. The scan now ends the span at an ASCII delimiter or
    # the end, so a String slice would hold too, but it asserts a codepoint
    # boundary and kills the process where the scan is ever wrong; this
    # one cannot.
    var num_str = String(unsafe_from_utf8=body.as_bytes()[start:i])
    try:
        return Optional[Float64](Float64(num_str))
    except:
        return None


def parse_json_bool(body: String, field: String) -> Optional[Bool]:
    """Extract a boolean value for top-level `field`.

    Returns `None` if the field is missing or not a boolean literal. The
    literal must end where a JSON value may -- at whitespace, `,`, `}`, `]`
    or the end of the body, as a number does -- so `truex` and `falsehood`
    are refused rather than read as their first four or five bytes.
    """
    var i = _find_value_start(body, field)
    if i == -1:
        return None
    var bytes = body.as_bytes()
    var blen = body.byte_length()

    if i + 4 <= blen and bytes[i] == 0x74 and bytes[i + 1] == 0x72 and bytes[i + 2] == 0x75 and bytes[i + 3] == 0x65:
        if _ends_a_value(bytes, blen, i + 4):
            return Optional[Bool](True)
        return None
    if i + 5 <= blen and bytes[i] == 0x66 and bytes[i + 1] == 0x61 and bytes[i + 2] == 0x6C and bytes[i + 3] == 0x73 and bytes[i + 4] == 0x65:
        if _ends_a_value(bytes, blen, i + 5):
            return Optional[Bool](False)
        return None
    return None
