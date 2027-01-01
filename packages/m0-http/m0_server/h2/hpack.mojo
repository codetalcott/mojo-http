"""HPACK, RFC 7541: a header block to fields and back.

Pure functions of bytes and one table a direction. No sockets, no frames. What a
name or a value may hold is HTTP/2's rule (RFC 9113 8.2), not HPACK's, and is
not checked here.
"""

from std.builtin.globals import global_constant
from std.memory import unsafe_memcmp, unsafe_memcpy, unsafe_memmove

from m0_server.event_loop_backend import BY_ADDRESS

from .tables import (
    FAST_BITS,
    HUFF_BITS,
    HUFF_CODE,
    HUFF_FAST,
    HUFF_LONG,
    HUFF_SYMBOLS,
    STATIC_BY_NAME,
    STATIC_MUL,
    STATIC_NAMES,
    STATIC_SPANS,
    STATIC_VALUES,
)

comptime STATIC_COUNT = 61
comptime ENTRY_COST = 32
"""What RFC 7541 4.1 adds to an entry's bytes."""
comptime DEFAULT_TABLE = 4096

comptime INDEXED = 0
"""A field the encoder may add to the table."""
comptime LITERAL = 1
"""A field sent whole: its value will not come again."""
comptime NEVER = 2
"""A secret, which no intermediary may put in a table either."""


@fieldwise_init
struct Field(TrivialRegisterPassable):
    var name_at: Int32
    var name_len: Int32
    var value_at: Int32
    var value_len: Int32
    var never: Bool


struct Fields(Movable):
    """The fields of one block, their bytes in one buffer that is used again."""

    var bytes: List[UInt8]
    var fields: List[Field]
    var size: Int
    """As SETTINGS_MAX_HEADER_LIST_SIZE counts: 32 a field over its bytes."""
    var over: Bool
    """The list passed the limit. The table is still right; the fields past it
    were dropped."""

    def __init__(out self):
        self.bytes = List[UInt8]()
        self.fields = List[Field]()
        self.size = 0
        self.over = False

    def clear(mut self):
        self.bytes.clear()
        self.fields.clear()
        self.size = 0
        self.over = False

    def name(self, i: Int) -> type_of(Span(self.bytes)):
        ref f = self.fields[i]
        return Span(self.bytes)[Int(f.name_at) : Int(f.name_at) + Int(f.name_len)]

    def value(self, i: Int) -> type_of(Span(self.bytes)):
        ref f = self.fields[i]
        return Span(self.bytes)[Int(f.value_at) : Int(f.value_at) + Int(f.value_len)]


@always_inline
def _append(mut to: List[UInt8], data: Span[UInt8, _]):
    var at = len(to)
    to.resize(unsafe_uninit_length=at + len(data))
    unsafe_memcpy(
        dest=to.unsafe_ptr().unsafe_offset(at), src=data.unsafe_ptr(), count=len(data)
    )


@always_inline
def static_name(index: Int) -> Span[UInt8, ImmStaticOrigin]:
    """The name of entry `index`, from 1."""
    ref s = global_constant[STATIC_SPANS]()
    var at = Int(s[4 * index - 4])
    return STATIC_NAMES.as_bytes()[at : at + Int(s[4 * index - 3])]


@always_inline
def static_value(index: Int) -> Span[UInt8, ImmStaticOrigin]:
    ref s = global_constant[STATIC_SPANS]()
    var at = Int(s[4 * index - 2])
    return STATIC_VALUES.as_bytes()[at : at + Int(s[4 * index - 1])]


@always_inline
def _same(a: Span[UInt8, _], b: Span[UInt8, _]) -> Bool:
    return (
        len(a) == len(b) and unsafe_memcmp(a.unsafe_ptr(), b.unsafe_ptr(), len(a)) == 0
    )


@always_inline
def _hash(data: Span[UInt8, _], seed: UInt64) -> UInt64:
    var h = seed ^ (UInt64(len(data)) * 0x9E3779B97F4A7C15)
    var p = data.unsafe_ptr()
    var n = len(data)
    while n >= 8:
        h = (
            h ^ p.unsafe_bitcast[UInt64]().unsafe_load[alignment=1]()
        ) * 0xFF51AFD7ED558CCD
        h ^= h >> 32
        p = p.unsafe_offset(8)
        n -= 8
    var tail = UInt64(0)
    for i in range(n):
        tail = tail << 8 | UInt64(p.unsafe_offset(i)[])
    h = (h ^ tail) * 0xFF51AFD7ED558CCD
    return h ^ (h >> 32)


@fieldwise_init
struct _Entry(TrivialRegisterPassable):
    var at: UInt32
    var name_len: UInt32
    var value_len: UInt32
    var name_hash: UInt32
    var pair_hash: UInt32


struct Table(Movable):
    """The dynamic table: entries in a ring, their bytes one after another in a
    buffer moved down when it runs out.

    Nothing is allocated until the first entry, so a connection that never uses
    it holds none.
    """

    var bytes: List[UInt8]
    var end: Int
    var ring: List[_Entry]
    var oldest: Int
    var count: Int
    var size: Int
    var bound: Int
    """The table's maximum size now, which its encoder chose."""

    def __init__(out self, bound: Int):
        self.bytes = List[UInt8]()
        self.end = 0
        self.ring = List[_Entry]()
        self.oldest = 0
        self.count = 0
        self.size = 0
        self.bound = bound

    @always_inline
    def entry(self, i: Int) -> _Entry:
        """Entry `i`, the newest being 0. The caller has checked `i < count`."""
        return self.ring[(self.oldest + self.count - 1 - i) & (len(self.ring) - 1)]

    @always_inline
    def name(self, e: _Entry) -> type_of(Span(self.bytes)):
        return Span(self.bytes)[Int(e.at) : Int(e.at + e.name_len)]

    @always_inline
    def value(self, e: _Entry) -> type_of(Span(self.bytes)):
        return Span(self.bytes)[
            Int(e.at + e.name_len) : Int(e.at + e.name_len + e.value_len)
        ]

    def _shrink(mut self, to: Int):
        while self.size > to:
            var e = self.ring[self.oldest]
            self.size -= Int(e.name_len + e.value_len) + ENTRY_COST
            self.oldest = (self.oldest + 1) & (len(self.ring) - 1)
            self.count -= 1
        if self.count == 0:
            self.end = 0

    def set_bound(mut self, bound: Int):
        self.bound = bound
        self._shrink(bound)

    def add(
        mut self,
        name: Span[UInt8, _],
        value: Span[UInt8, _],
        name_hash: UInt64,
        pair_hash: UInt64,
    ):
        """Add an entry, evicting the oldest until it fits; one larger than the
        table empties it (4.4).

        Neither span may be the table's own: making room moves its bytes.
        """
        var need = len(name) + len(value)
        if need + ENTRY_COST > self.bound:
            self._shrink(0)
            return
        self._shrink(self.bound - need - ENTRY_COST)
        if self.end + need > len(self.bytes):
            var start = Int(self.ring[self.oldest].at) if self.count else 0
            var live = self.end - start
            if 2 * (live + need) > len(self.bytes):
                self.bytes.resize(max(2 * (live + need), 256), 0)
            # Through addresses: both ends are one list, which the origin
            # checker refuses to pass twice.
            var address = Int(self.bytes.unsafe_ptr())
            unsafe_memmove(
                dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=address),
                src=Pointer[UInt8, MutUntrackedOrigin](
                    unsafe_from_address=address + start
                ),
                count=live,
            )
            for i in range(self.count):
                self.ring[(self.oldest + i) & (len(self.ring) - 1)].at -= UInt32(start)
            self.end = live
        if self.count == len(self.ring):
            var ring = List[_Entry](capacity=max(8, 2 * self.count))
            for i in range(self.count):
                ring.append(self.ring[(self.oldest + i) & (len(self.ring) - 1)])
            ring.resize(max(8, 2 * self.count), _Entry(0, 0, 0, 0, 0))
            self.ring = ring^
            self.oldest = 0
        var to = self.bytes.unsafe_ptr().unsafe_offset(self.end)
        unsafe_memcpy(dest=to, src=name.unsafe_ptr(), count=len(name))
        unsafe_memcpy(
            dest=to.unsafe_offset(len(name)), src=value.unsafe_ptr(), count=len(value)
        )
        self.ring[(self.oldest + self.count) & (len(self.ring) - 1)] = _Entry(
            UInt32(self.end),
            UInt32(len(name)),
            UInt32(len(value)),
            UInt32(name_hash >> 32),
            UInt32(pair_hash >> 32),
        )
        self.end += need
        self.count += 1
        self.size += need + ENTRY_COST


# --- integers and strings (RFC 7541 5) ---


@always_inline
def read_int(data: Span[UInt8, _], mut at: Int, prefix: Int) -> Int:
    """The integer whose first octet is `data[at]`; -1 when it is cut short, or
    is over five octets long after its first. What is left is under 2**36, and
    each caller has a smaller limit of its own.
    """
    var mask = (1 << prefix) - 1
    var value = Int(data[at]) & mask
    at += 1
    if value < mask:
        return value
    var shift = 0
    while at < len(data):
        var b = Int(data[at])
        at += 1
        if shift >= 32:
            return -1
        value += (b & 0x7F) << shift
        if b < 0x80:
            return value
        shift += 7
    return -1


@always_inline
def write_int(mut to: List[UInt8], value: Int, prefix: Int, pattern: UInt8):
    var mask = (1 << prefix) - 1
    if value < mask:
        to.append(pattern | UInt8(value))
        return
    to.append(pattern | UInt8(mask))
    var left = value - mask
    while left >= 0x80:
        to.append(UInt8(left & 0x7F) | 0x80)
        left >>= 7
    to.append(UInt8(left))


def huffman_decode(data: Span[UInt8, _], mut to: List[UInt8]) -> Bool:
    """Append what `data` codes for; False for EOS inside it, or padding that is
    not up to 7 ones (5.2).
    """
    ref fast = global_constant[HUFF_FAST]()
    var start = len(to)
    # The shortest code is 5 bits. The 8 are the room the unchecked batch below
    # may write into.
    to.resize(unsafe_uninit_length=start + len(data) * 8 // 5 + 8)
    var src = data.unsafe_ptr()
    var out = to.unsafe_ptr().unsafe_offset(start)
    var n = len(data)
    var at = 0
    var wrote = 0
    var bits = UInt64(0)  # left-aligned
    var have = 0
    var good = False
    while True:
        while have <= 56 and at < n:
            bits |= UInt64(src.unsafe_offset(at)[]) << UInt64(56 - have)
            at += 1
            have += 8
        # With 57 bits or more, five short codes need no check between them.
        if have >= 5 * FAST_BITS:
            var stop = False
            comptime for _ in range(5):
                var e = fast[Int(bits >> (64 - FAST_BITS))]
                if e == 0:
                    stop = True
                    break
                out.unsafe_offset(wrote).unsafe_write(UInt8(e >> 8))
                wrote += 1
                bits <<= UInt64(e & 0xFF)
                have -= Int(e & 0xFF)
            if not stop:
                continue
            # A long code may need more than the batch left.
            while have <= 56 and at < n:
                bits |= UInt64(src.unsafe_offset(at)[]) << UInt64(56 - have)
                at += 1
                have += 8
        var e = fast[Int(bits >> (64 - FAST_BITS))]
        var length: Int
        var symbol: Int
        if e != 0:
            length = Int(e & 0xFF)
            symbol = Int(e >> 8)
        else:
            ref long = global_constant[HUFF_LONG]()
            var top = bits >> 32
            var k = 0
            while top >= long[4 * k + 3]:
                k += 1
            length = Int(long[4 * k])
            symbol = Int(
                global_constant[HUFF_SYMBOLS]()[
                    Int(
                        long[4 * k + 2] + (top >> UInt64(32 - length)) - long[4 * k + 1]
                    )
                ]
            )
        if length > have:
            # The end: what is left is padding, under 8 bits and all ones.
            good = have < 8 and bits == ~(~UInt64(0) >> UInt64(have)) if have else True
            break
        if symbol == 256:
            break
        out.unsafe_offset(wrote).unsafe_write(UInt8(symbol))
        wrote += 1
        bits <<= UInt64(length)
        have -= length
    to.shrink(start + wrote)
    return good


@always_inline
def huffman_length(data: Span[UInt8, _]) -> Int:
    ref sizes = global_constant[HUFF_BITS]()
    var p = data.unsafe_ptr()
    var bits = 0
    for i in range(len(data)):
        bits += Int(sizes[Int(p.unsafe_offset(i)[])])
    return (bits + 7) >> 3


def huffman_encode(data: Span[UInt8, _], length: Int, mut to: List[UInt8]):
    """Append `data` coded, `length` being `huffman_length(data)`."""
    ref codes = global_constant[HUFF_CODE]()
    ref sizes = global_constant[HUFF_BITS]()
    var start = len(to)
    to.resize(unsafe_uninit_length=start + length)
    var out = to.unsafe_ptr().unsafe_offset(start)
    var p = data.unsafe_ptr()
    var bits = UInt64(0)  # right-aligned
    var have = 0
    for i in range(len(data)):
        var b = Int(p.unsafe_offset(i)[])
        var n = Int(sizes[b])
        bits = bits << UInt64(n) | UInt64(codes[b])
        have += n
        while have >= 8:
            have -= 8
            out.unsafe_write(UInt8((bits >> UInt64(have)) & 0xFF))
            out = out.unsafe_offset(1)
    if have:
        out.unsafe_write(UInt8((bits << UInt64(8 - have)) & 0xFF) | UInt8(0xFF >> have))


@always_inline
def write_string(mut to: List[UInt8], data: Span[UInt8, _]):
    var coded = huffman_length(data)
    if coded <= len(data) and len(
        data
    ):  # a tie is coded, as the RFC's own example does (C.6.2)
        write_int(to, coded, 7, 0x80)
        huffman_encode(data, coded, to)
    else:
        write_int(to, len(data), 7, 0)
        _append(to, data)


@always_inline
def _read_string(data: Span[UInt8, _], mut at: Int, mut to: List[UInt8]) -> Bool:
    if at >= len(data):
        return False
    var coded = data[at] >= 0x80
    var n = read_int(data, at, 7)
    if n < 0 or n > len(data) - at:
        return False
    var body = data[at : at + n]
    at += n
    if coded:
        return huffman_decode(body, to)
    _append(to, body)
    return True


# --- blocks ---


struct Decoder(Movable):
    """One connection's header blocks, in the order they came: each changes the
    table the next is read with.
    """

    var table: Table
    var limit: Int
    """The SETTINGS_HEADER_TABLE_SIZE the peer has acknowledged."""
    var lowest: Int
    """A lower limit the peer's encoder has yet to answer with a size update, or
    -1."""

    def __init__(out self, limit: Int = DEFAULT_TABLE):
        self.table = Table(limit)
        self.limit = limit
        self.lowest = -1

    def set_limit(mut self, limit: Int):
        """The peer acknowledged this SETTINGS_HEADER_TABLE_SIZE. Lowered under
        the table's bound, its next block must open with an update (4.2).
        """
        self.limit = limit
        if limit < self.table.bound:
            self.lowest = limit
            self.table.set_bound(limit)

    @always_inline
    def decode(
        mut self, block: Span[UInt8, _], mut to: Fields, max_list: Int = 1 << 30
    ) -> Bool:
        """Append the block's fields to `to`. False is a COMPRESSION_ERROR,
        after which the connection is over.
        """
        var at = 0
        var n = len(block)
        while at < n and block[at] & 0xE0 == 0x20:
            var bound = read_int(block, at, 5)
            if (
                bound < 0
                or bound > self.limit
                or (self.lowest >= 0 and bound > self.lowest)
            ):
                return False
            self.lowest = -1
            self.table.set_bound(bound)
        if self.lowest >= 0:
            return False
        while at < n:
            var first = block[at]
            var mark = len(to.bytes)
            if first >= 0x80:
                var index = read_int(block, at, 7)
                if index <= 0 or index > STATIC_COUNT + self.table.count:
                    return False
                var name_len: Int
                if index <= STATIC_COUNT:
                    name_len = len(static_name(index))
                    if to.over:
                        continue
                    _append(to.bytes, static_name(index))
                    _append(to.bytes, static_value(index))
                else:
                    var e = self.table.entry(index - STATIC_COUNT - 1)
                    name_len = Int(e.name_len)
                    if to.over:
                        continue
                    _append(
                        to.bytes,
                        Span(self.table.bytes)[
                            Int(e.at) : Int(e.at + e.name_len + e.value_len)
                        ],
                    )
                self._close(to, mark, name_len, False, max_list)
                continue
            var add = first >= 0x40
            if not add and first & 0x20:
                return False  # a size update after a field
            var index = read_int(block, at, 6 if add else 4)
            if index < 0 or index > STATIC_COUNT + self.table.count:
                return False
            if index == 0:
                if not _read_string(block, at, to.bytes):
                    return False
            elif index <= STATIC_COUNT:
                _append(to.bytes, static_name(index))
            else:
                _append(
                    to.bytes,
                    self.table.name(self.table.entry(index - STATIC_COUNT - 1)),
                )
            var name_len = len(to.bytes) - mark
            if not _read_string(block, at, to.bytes):
                return False
            if add:
                ref bytes = to.bytes
                self.table.add(
                    ImmSpan(bytes)[mark : mark + name_len],
                    ImmSpan(bytes)[mark + name_len :],
                    0,
                    0,
                )
            self._close(to, mark, name_len, first & 0xF0 == 0x10, max_list)
        return True

    @staticmethod
    @always_inline
    def _close(mut to: Fields, mark: Int, name_len: Int, never: Bool, max_list: Int):
        var both = len(to.bytes) - mark
        to.size += both + ENTRY_COST
        if to.over or to.size > max_list:
            to.over = True
            to.bytes.shrink(mark)
            return
        to.fields.append(
            Field(
                Int32(mark),
                Int32(name_len),
                Int32(mark + name_len),
                Int32(both - name_len),
                never,
            )
        )


struct Encoder(Movable):
    """One connection's header blocks, in the order they are sent."""

    var table: Table
    var most: Int
    """The largest table this side keeps, whatever the peer allows."""
    var lowest: Int
    """The lowest bound since the last block, to be sent before the bound itself
    (4.2), or -1."""
    var _by_address: Array[UInt8, BY_ADDRESS]
    """Never read: over 256 bytes, a `mut` argument is passed by its address."""

    def __init__(out self, most: Int = DEFAULT_TABLE):
        self.table = Table(min(most, DEFAULT_TABLE))
        self.most = most
        self.lowest = -1
        self._by_address = Array[UInt8, BY_ADDRESS](fill=0)

    def set_limit(mut self, limit: Int):
        """The peer's SETTINGS_HEADER_TABLE_SIZE."""
        var bound = min(limit, self.most)
        if bound == self.table.bound:
            return
        self.lowest = bound if self.lowest < 0 else min(self.lowest, bound)
        self.table.set_bound(bound)

    def begin(mut self, mut to: List[UInt8]):
        """Before a block's first field."""
        if self.lowest < 0:
            return
        if self.lowest < self.table.bound:
            write_int(to, self.lowest, 5, 0x20)
        write_int(to, self.table.bound, 5, 0x20)
        self.lowest = -1

    def field(
        mut self,
        mut to: List[UInt8],
        name: Span[UInt8, _],
        value: Span[UInt8, _],
        how: Int,
    ):
        var index = find_static(name)
        if index and how != NEVER:
            var i = index
            while i <= STATIC_COUNT and (i == index or _same(static_name(i), name)):
                if _same(static_value(i), value):
                    write_int(to, i, 7, 0x80)
                    return
                i += 1
        var name_hash = _hash(name, 0)
        var pair_hash = UInt64(0)
        if how == INDEXED:
            pair_hash = _hash(value, name_hash)
            var want = UInt32(pair_hash >> 32)
            for i in range(self.table.count):
                var e = self.table.entry(i)
                if (
                    e.pair_hash == want
                    and _same(self.table.name(e), name)
                    and _same(self.table.value(e), value)
                ):
                    write_int(to, STATIC_COUNT + 1 + i, 7, 0x80)
                    return
        if not index:
            var want = UInt32(name_hash >> 32)
            for i in range(self.table.count):
                var e = self.table.entry(i)
                if e.name_hash == want and _same(self.table.name(e), name):
                    index = STATIC_COUNT + 1 + i
                    break
        if how == INDEXED:
            write_int(to, index, 6, 0x40)
        else:
            write_int(to, index, 4, UInt8(0x10) if how == NEVER else UInt8(0))
        if not index:
            write_string(to, name)
        write_string(to, value)
        if how == INDEXED:
            self.table.add(name, value, name_hash, pair_hash)


@always_inline
def find_static(name: Span[UInt8, _]) -> Int:
    """The first static entry of this name, or 0."""
    var n = len(name)
    if n == 0:
        return 0
    var key = (
        Int(name[0]) + (Int(name[n - 1]) << 5) + (Int(name[n // 2]) << 11) + (n << 16)
    )
    var index = Int(global_constant[STATIC_BY_NAME]()[(key * STATIC_MUL >> 12) & 255])
    return index if index and _same(static_name(index), name) else 0
