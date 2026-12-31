"""A header block's fields to a request's head (RFC 9113 8.2, 8.3), as the
HTTP/1.1 parser would have left it."""

from m0_server.header import (
    HEADER_VALUE_BREAKS,
    HeaderKey,
    Headers,
    KH_CONNECTION,
    KH_CONTENT_LENGTH,
    KH_COOKIE,
    KH_HOST,
    KH_TRANSFER_ENCODING,
    KH_UPGRADE,
    ParsedRequestHeaders,
    header_value_kind,
    host_value_is_valid,
    known_header_id,
)
from m0_server.strings import is_token_char

from .conn import _hop_by_hop
from .hpack import Fields, _same

comptime MALFORMED = -1
"""A stream error of PROTOCOL_ERROR (8.1.1). Any other answer but 0 is a status."""

comptime _METHOD = 1
comptime _PATH = 2
comptime _SCHEME = 4
comptime _AUTHORITY = 8


@always_inline
def request_of(
    fields: Fields, mut parsed: Optional[ParsedRequestHeaders], max_uri: Int
) -> Int:
    """0 with the head in `parsed`, `MALFORMED`, or the status that answers it."""
    if fields.over:
        return 431
    var method = String()
    var path = String()
    var seen = 0
    var past = False
    var headers = Headers()
    headers.reserve(len(fields.bytes), len(fields.fields))
    var cookie = String()
    for i in range(len(fields.fields)):
        var name = fields.name(i)
        var value = fields.value(i)
        if len(name) == 0:
            return MALFORMED
        if name[0] == 0x3A:  # ':'
            if past:
                return MALFORMED
            var which: Int
            if _same(name, ":path".as_bytes()):
                which = _PATH
                if not _target_is_valid(value):
                    return MALFORMED
                path = String(unsafe_from_utf8=value)
            elif _same(name, ":method".as_bytes()):
                which = _METHOD
                if not _is_token(value):
                    return MALFORMED
                method = String(unsafe_from_utf8=value)
            elif _same(name, ":scheme".as_bytes()):
                which = _SCHEME
            elif _same(name, ":authority".as_bytes()):
                which = _AUTHORITY
                # 8.3.1: no userinfo; the rest is Host's own shape.
                if len(value) > 0 and not host_value_is_valid(value):
                    return MALFORMED
                headers.set_known(KH_HOST, HeaderKey.HOST.as_bytes(), value)
            else:
                return MALFORMED
            if seen & which:
                return MALFORMED
            seen |= which
            continue
        past = True
        if not _field_is_valid(name, value):
            return MALFORMED
        var known = known_header_id(name)
        if known < 0:
            if _hop_by_hop(name) or (
                len(name) == 2
                and _same(name, "te".as_bytes())
                and not _same(value, "trailers".as_bytes())
            ):
                return MALFORMED
        elif known == KH_COOKIE:
            # 8.2.3: the pieces of one field.
            if cookie.byte_length() > 0:
                cookie += "; "
            cookie += StringSpan(unsafe_from_utf8=value)
            continue
        elif (
            known == KH_CONNECTION
            or known == KH_TRANSFER_ENCODING
            or known == KH_UPGRADE
        ):
            return MALFORMED
        elif known == KH_CONTENT_LENGTH:
            if headers.known_index(KH_CONTENT_LENGTH) >= 0 or not 0 < len(value) <= 18:
                return MALFORMED
            for c in value:
                if not 0x30 <= c <= 0x39:
                    return MALFORMED
        elif known == KH_HOST:
            var at = headers.known_index(KH_HOST)
            if at >= 0:
                # 8.3.1: one that names another site than :authority does is
                # malformed.
                if not _same(headers.value_span(at), value):
                    return MALFORMED
                continue
            if len(value) > 0 and not host_value_is_valid(value):
                return MALFORMED
        headers._set_bytes(name, value, known)
    if method.byte_length() == 7 and method == "CONNECT":
        return 501
    if seen & (_METHOD | _PATH | _SCHEME) != _METHOD | _PATH | _SCHEME:
        return MALFORMED
    if headers.known_index(KH_HOST) < 0:
        return MALFORMED
    if path.byte_length() == 0 or (
        path.as_bytes()[0] != 0x2F and not (path == "*" and method == "OPTIONS")
    ):
        return MALFORMED
    if path.byte_length() > max_uri:
        return 414
    if cookie.byte_length() > 0:
        headers.set_known(KH_COOKIE, HeaderKey.COOKIE.as_bytes(), cookie.as_bytes())
    parsed = Optional(
        ParsedRequestHeaders(
            method=method^,
            path=path^,
            protocol="HTTP/2",
            headers=headers^,
            cookie=cookie^,
            bytes_consumed=0,
        )
    )
    return 0


def trailers_are_valid(fields: Fields) -> Bool:
    """8.1: no pseudo-header, and each field well formed. Nothing else reads
    them."""
    for i in range(len(fields.fields)):
        var name = fields.name(i)
        if (
            len(name) == 0
            or name[0] == 0x3A
            or not _field_is_valid(name, fields.value(i))
        ):
            return False
    return True


@always_inline
def _is_token(value: Span[UInt8, _]) -> Bool:
    for c in value:
        if not is_token_char(c):
            return False
    return len(value) > 0


@always_inline
def _target_is_valid(value: Span[UInt8, _]) -> Bool:
    for c in value:
        if c <= 0x20 or c == 0x7F:
            return False
    return True


@always_inline
def _field_is_valid(name: Span[UInt8, _], value: Span[UInt8, _]) -> Bool:
    """8.2.1: a lowercase token, and a value with no NUL, CR or LF in it and no
    space around it.
    """
    for c in name:
        if not is_token_char(c) or 0x41 <= c <= 0x5A:
            return False
    var n = len(value)
    if n == 0:
        return True
    var a = value[0]
    var z = value[n - 1]
    if a == 0x20 or a == 0x09 or z == 0x20 or z == 0x09:
        return False
    return header_value_kind(value) != HEADER_VALUE_BREAKS
