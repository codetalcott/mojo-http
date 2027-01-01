"""HPACK (RFC 7541): Appendix C decoded and encoded, C.1's integers, what
the RFC says must be refused, and lists of the codec's own through both ways.

The codec was also run against nghttp2 over 1.4 million generated blocks, a
million of them damaged, with no difference (docs/notes/http2-in-the-loop.md).
"""

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from m0_server.h2.hpack import (
    INDEXED,
    LITERAL,
    NEVER,
    Decoder,
    Encoder,
    Fields,
    huffman_decode,
    huffman_encode,
    huffman_length,
    read_int,
    write_int,
)


def unhex(s: StringSpan) -> List[UInt8]:
    var out = List[UInt8]()
    var b = s.as_bytes()
    for i in range(0, len(b), 2):
        var v = 0
        for k in range(2):
            var c = Int(b[i + k])
            v = v * 16 + (c - 48 if c < 58 else c - 87)
        out.append(UInt8(v))
    return out^


def text(b: Span[UInt8, _]) -> String:
    return String(unsafe_from_utf8=b)


def show(f: Fields) -> String:
    var out = String()
    for i in range(len(f.fields)):
        out += text(f.name(i)) + ": " + text(f.value(i)) + "\n"
    return out


def test_every_block_of_appendix_c_both_ways() raises:
    var lines = vectors()
    var i = 0
    var decoder = Decoder()
    var encoder = Encoder()
    var section = String()
    var blocks = 0
    var fields = Fields()
    var out = List[UInt8]()
    while i < len(lines):
        var parts = List(lines[i].split(" "))
        if parts[0] == "conn":
            section = String(parts[1])
            # C.5 and C.6 set the table to 256 at both ends.
            var bound = 256 if section == "5" or section == "6" else 4096
            decoder = Decoder(bound)
            encoder = Encoder(bound)
            i += 1
            continue
        assert_equal(String(parts[0]), "block")
        var name = String(parts[1])
        var block = unhex(parts[2])
        var want = String()
        var table = String()
        i += 1
        while i < len(lines) and (lines[i].startswith("field ") or lines[i].startswith("entry ")):
            if lines[i].startswith("field "):
                want += String(lines[i].removeprefix("field ")) + "\n"
            else:
                table += String(lines[i].removeprefix("entry ")) + "\n"
            i += 1
        fields.clear()
        assert_true(decoder.decode(block, fields), name)
        assert_equal(show(fields), want, name)
        var got = String()
        for k in range(decoder.table.count):
            var e = decoder.table.entry(k)
            got += text(decoder.table.name(e)) + ": " + text(decoder.table.value(e)) + "\n"
        assert_equal(got, table, name + " table")
        # The examples with Huffman coding index every field; so does this encoder when told to.
        if section == "4" or section == "6":
            out.clear()
            encoder.begin(out)
            for k in range(len(fields.fields)):
                encoder.field(out, fields.name(k), fields.value(k), INDEXED)
            assert_equal(out, block, name + " encoded")
        blocks += 1
    assert_equal(blocks, 16)


def test_the_integers_of_c_1() raises:
    var out = List[UInt8]()
    write_int(out, 10, 5, 0)
    write_int(out, 1337, 5, 0)
    write_int(out, 42, 8, 0)
    var want: List[UInt8] = [0b01010, 0b11111, 0b10011010, 0b00001010, 0b00101010]
    assert_equal(out, want)
    var at = 0
    assert_equal(read_int(out, at, 5), 10)
    assert_equal(read_int(out, at, 5), 1337)
    assert_equal(read_int(out, at, 8), 42)
    assert_equal(at, 5)


def refused(hex: StringSpan) -> Bool:
    var d = Decoder()
    var f = Fields()
    return not d.decode(unhex(hex), f)


def test_what_the_rfc_refuses() raises:
    assert_true(refused("80"), "index 0 (6.1)")
    assert_true(refused("be"), "index 62 of an empty table (2.3.3)")
    assert_true(refused("7f00"), "a name's index past the table")
    assert_true(refused("ff"), "an integer cut short")
    assert_true(refused("ffffffffffffff7f"), "an integer past 32 bits (5.1)")
    assert_false(refused("3f8080808000"), "31, padded with zeros to five more octets")
    assert_true(refused("3f808080808000"), "and to six")
    assert_true(refused("0003"), "a string cut short")
    assert_true(refused("000161"), "a name with no value")
    assert_true(refused("3fe21f"), "a size update past the limit (6.3): 4097")
    assert_false(refused("3fe11f"), "4096 is the limit")
    assert_true(refused("8220"), "a size update after a field (4.2)")
    assert_true(refused("822001610162"), "and one that would read as a field")
    assert_true(refused("00016181" + "ff"), "8 ones of padding, no symbol (5.2)")
    assert_true(refused("000161" + "84ffffffff"), "EOS in a string (5.2)")
    assert_true(refused("000161" + "8118"), "padding that is not ones")
    assert_false(refused("000161" + "811f"), "'a' and three ones")


def test_a_lowered_limit_wants_an_update_first() raises:
    var d = Decoder()
    var f = Fields()
    d.set_limit(100)
    assert_false(d.decode(unhex("82"), f), "no update")
    d = Decoder()
    d.set_limit(100)
    d.set_limit(4096)
    assert_false(d.decode(unhex("3fe11f82"), f), "the first update must reach the lowest")
    d = Decoder()
    d.set_limit(100)
    d.set_limit(4096)
    assert_true(d.decode(unhex("3f453fe11f82"), f), "100, then 4096")


def test_a_lower_bound_is_told_to_the_peer_before_the_bound() raises:
    """4.2: a table that shrank and grew again since the last block says both,
    or the peer would keep what this side has evicted."""
    var e = Encoder()
    e.set_limit(100)
    e.set_limit(4096)
    var out = List[UInt8]()
    e.begin(out)
    assert_equal(out, unhex("3f453fe11f"))
    out.clear()
    e.begin(out)
    assert_equal(len(out), 0)


def _entry(mut block: List[UInt8], name: String, value: String):
    """A literal field that goes into the table, neither part coded."""
    block.append(0x40)
    write_int(block, name.byte_length(), 7, 0)
    block.extend(name.as_bytes())
    write_int(block, value.byte_length(), 7, 0)
    block.extend(value.as_bytes())


def test_the_table_evicts_from_its_oldest() raises:
    """4.3 and 4.4: on a lower bound, and to make room; and an entry larger
    than the table leaves it empty, which is no error."""
    var d = Decoder()
    var f = Fields()
    var block = List[UInt8]()
    for i in range(10):
        _entry(block, "x-name", String(1000 + i))
    assert_true(d.decode(block, f))
    assert_equal(d.table.count, 10)
    assert_equal(d.table.size, 10 * (6 + 4 + 32))
    # 130 octets hold three of 42. The newest is index 62.
    assert_true(d.decode(unhex("3f63"), f))
    assert_equal(d.table.count, 3)
    f.clear()
    assert_true(d.decode(unhex("bec0"), f))
    assert_equal(show(f), "x-name: 1009\nx-name: 1007\n")
    assert_false(d.decode(unhex("c1"), f))
    block.clear()
    _entry(block, "x", "a" * 200)
    assert_true(d.decode(block, f))
    assert_equal(d.table.count, 0)
    assert_equal(d.table.size, 0)


def test_what_stays_in_the_table_is_what_was_put_there() raises:
    """Its bytes are moved as it wraps, and every entry with them."""
    var d = Decoder()
    var f = Fields()
    for i in range(3000):
        var block = List[UInt8]()
        _entry(block, "x-" + String(i), "v" * (i % 97) + String(i))
        f.clear()
        assert_true(d.decode(block, f))
        var back = i % d.table.count
        f.clear()
        block.clear()
        write_int(block, 62 + back, 7, 0x80)
        assert_true(d.decode(block, f))
        var k = i - back
        assert_equal(show(f), "x-" + String(k) + ": " + "v" * (k % 97) + String(k) + "\n")


def test_a_list_past_its_limit_keeps_the_table_right() raises:
    var e = Encoder()
    var d = Decoder()
    var f = Fields()
    var out = List[UInt8]()
    var long = List[UInt8](length=300, fill=97)
    e.field(out, "x-a".as_bytes(), long, INDEXED)
    e.field(out, "x-b".as_bytes(), "2".as_bytes(), INDEXED)
    assert_true(d.decode(out, f, 200))
    assert_true(f.over)
    assert_equal(len(f.fields), 0)
    out.clear()
    f.clear()
    e.field(out, "x-b".as_bytes(), "2".as_bytes(), INDEXED)
    assert_equal(len(out), 1)
    assert_true(d.decode(out, f, 200))
    assert_equal(show(f), "x-b: 2\n")


def test_every_octet_through_huffman() raises:
    var data = List[UInt8]()
    for i in range(256):
        data.append(UInt8(i))
        data.append(UInt8(255 - i))
        data.append(97)
    for n in range(len(data)):
        var out = List[UInt8]()
        var part = Span(data)[n:]
        huffman_encode(part, huffman_length(part), out)
        var back = List[UInt8]()
        assert_true(huffman_decode(out, back))
        assert_equal(back, List(part))


def test_a_long_code_behind_short_ones() raises:
    # Each is up to 30 bits, behind up to nine of 10 bits: wherever the decoder's batch leaves off.
    for b in range(256):
        for k in range(10):
            var data = List[UInt8](length=k, fill=63)
            data.append(UInt8(b))
            data.extend("aaaaaaaaaaaa".as_bytes())
            var out = List[UInt8]()
            huffman_encode(data, huffman_length(data), out)
            var back = List[UInt8]()
            assert_true(huffman_decode(out, back), String(b))
            assert_equal(back, data)


def test_never_is_said_and_kept() raises:
    var e = Encoder()
    var d = Decoder()
    var f = Fields()
    var out = List[UInt8]()
    e.field(out, "authorization".as_bytes(), "secret".as_bytes(), NEVER)
    e.field(out, "etag".as_bytes(), "1".as_bytes(), LITERAL)
    assert_true(d.decode(out, f))
    assert_true(f.fields[0].never)
    assert_false(f.fields[1].never)
    assert_equal(d.table.count, 0)


def vectors() -> List[StaticString]:
    """RFC 7541 Appendix C.2 to C.6, taken from the RFC's text. One line a
    fact: "conn SECTION", "block NAME HEX", "field NAME: VALUE" and
    "entry NAME: VALUE", the table's newest entry first."""
    return [
        "conn 2",
        "block C.2.1 400a637573746f6d2d6b65790d637573746f6d2d686561646572",
        "field custom-key: custom-header",
        "entry custom-key: custom-header",
        "conn 2",
        "block C.2.2 040c2f73616d706c652f70617468",
        "field :path: /sample/path",
        "conn 2",
        "block C.2.3 100870617373776f726406736563726574",
        "field password: secret",
        "conn 2",
        "block C.2.4 82",
        "field :method: GET",
        "conn 3",
        "block C.3.1 828684410f7777772e6578616d706c652e636f6d",
        "field :method: GET",
        "field :scheme: http",
        "field :path: /",
        "field :authority: www.example.com",
        "entry :authority: www.example.com",
        "block C.3.2 828684be58086e6f2d6361636865",
        "field :method: GET",
        "field :scheme: http",
        "field :path: /",
        "field :authority: www.example.com",
        "field cache-control: no-cache",
        "entry cache-control: no-cache",
        "entry :authority: www.example.com",
        "block C.3.3 828785bf400a637573746f6d2d6b65790c637573746f6d2d76616c7565",
        "field :method: GET",
        "field :scheme: https",
        "field :path: /index.html",
        "field :authority: www.example.com",
        "field custom-key: custom-value",
        "entry custom-key: custom-value",
        "entry cache-control: no-cache",
        "entry :authority: www.example.com",
        "conn 4",
        "block C.4.1 828684418cf1e3c2e5f23a6ba0ab90f4ff",
        "field :method: GET",
        "field :scheme: http",
        "field :path: /",
        "field :authority: www.example.com",
        "entry :authority: www.example.com",
        "block C.4.2 828684be5886a8eb10649cbf",
        "field :method: GET",
        "field :scheme: http",
        "field :path: /",
        "field :authority: www.example.com",
        "field cache-control: no-cache",
        "entry cache-control: no-cache",
        "entry :authority: www.example.com",
        "block C.4.3 828785bf408825a849e95ba97d7f8925a849e95bb8e8b4bf",
        "field :method: GET",
        "field :scheme: https",
        "field :path: /index.html",
        "field :authority: www.example.com",
        "field custom-key: custom-value",
        "entry custom-key: custom-value",
        "entry cache-control: no-cache",
        "entry :authority: www.example.com",
        "conn 5",
        "block C.5.1 4803333032580770726976617465611d4d6f6e2c203231204f637420323031332032303a31333a323120474d546e1768747470733a2f2f7777772e6578616d706c652e636f6d",
        "field :status: 302",
        "field cache-control: private",
        "field date: Mon, 21 Oct 2013 20:13:21 GMT",
        "field location: https://www.example.com",
        "entry location: https://www.example.com",
        "entry date: Mon, 21 Oct 2013 20:13:21 GMT",
        "entry cache-control: private",
        "entry :status: 302",
        "block C.5.2 4803333037c1c0bf",
        "field :status: 307",
        "field cache-control: private",
        "field date: Mon, 21 Oct 2013 20:13:21 GMT",
        "field location: https://www.example.com",
        "entry :status: 307",
        "entry location: https://www.example.com",
        "entry date: Mon, 21 Oct 2013 20:13:21 GMT",
        "entry cache-control: private",
        "block C.5.3 88c1611d4d6f6e2c203231204f637420323031332032303a31333a323220474d54c05a04677a69707738666f6f3d4153444a4b48514b425a584f5157454f50495541585157454f49553b206d61782d6167653d333630303b2076657273696f6e3d31",
        "field :status: 200",
        "field cache-control: private",
        "field date: Mon, 21 Oct 2013 20:13:22 GMT",
        "field location: https://www.example.com",
        "field content-encoding: gzip",
        "field set-cookie: foo=ASDJKHQKBZXOQWEOPIUAXQWEOIU; max-age=3600; version=1",
        "entry set-cookie: foo=ASDJKHQKBZXOQWEOPIUAXQWEOIU; max-age=3600; version=1",
        "entry content-encoding: gzip",
        "entry date: Mon, 21 Oct 2013 20:13:22 GMT",
        "conn 6",
        "block C.6.1 488264025885aec3771a4b6196d07abe941054d444a8200595040b8166e082a62d1bff6e919d29ad171863c78f0b97c8e9ae82ae43d3",
        "field :status: 302",
        "field cache-control: private",
        "field date: Mon, 21 Oct 2013 20:13:21 GMT",
        "field location: https://www.example.com",
        "entry location: https://www.example.com",
        "entry date: Mon, 21 Oct 2013 20:13:21 GMT",
        "entry cache-control: private",
        "entry :status: 302",
        "block C.6.2 4883640effc1c0bf",
        "field :status: 307",
        "field cache-control: private",
        "field date: Mon, 21 Oct 2013 20:13:21 GMT",
        "field location: https://www.example.com",
        "entry :status: 307",
        "entry location: https://www.example.com",
        "entry date: Mon, 21 Oct 2013 20:13:21 GMT",
        "entry cache-control: private",
        "block C.6.3 88c16196d07abe941054d444a8200595040b8166e084a62d1bffc05a839bd9ab77ad94e7821dd7f2e6c7b335dfdfcd5b3960d5af27087f3672c1ab270fb5291f9587316065c003ed4ee5b1063d5007",
        "field :status: 200",
        "field cache-control: private",
        "field date: Mon, 21 Oct 2013 20:13:22 GMT",
        "field location: https://www.example.com",
        "field content-encoding: gzip",
        "field set-cookie: foo=ASDJKHQKBZXOQWEOPIUAXQWEOIU; max-age=3600; version=1",
        "entry set-cookie: foo=ASDJKHQKBZXOQWEOPIUAXQWEOIU; max-age=3600; version=1",
        "entry content-encoding: gzip",
        "entry date: Mon, 21 Oct 2013 20:13:22 GMT",
    ]


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
