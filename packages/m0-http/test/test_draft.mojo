"""A struct as a form (`src/draft.mojo`): what is read, what is refused, and
what the page shows again."""

from std.testing import TestSuite, assert_equal, assert_false, assert_raises, assert_true

from src.draft import Draft, Fields
from src.form import parse_form


struct Task(Fields):
    var id: Int
    var title: String
    var notes: String
    var done: Bool
    var hours: Int
    var cls: String

    @staticmethod
    def fields(mut d: Draft[Self]):
        d.text["title"]("Title", required="Give it a title", maxlength=5)
        d.textarea["notes"]("Notes", maxlength=4)
        d.checkbox["done"]("Done")
        d.number["hours"]("Hours", 1, 60)
        d.select["cls"]("Class", ["work", "home"], name="class", required="Choose a class")


def _stored() -> Task:
    var t = Task()
    t.id = 3
    t.title = "milk"
    t.done = True
    t.hours = 2
    t.cls = "home"
    return t^


def test_a_sent_form_fills_the_struct() raises:
    """
    covers: N59
    """
    var d = Draft[Task](parse_form("title=eggs&notes=a%0D%0Ab&done=0&done=1&hours=7&class=work"))
    assert_true(d.ok())
    assert_equal(d.value.title, "eggs")
    assert_equal(d.value.notes, "a\nb")
    assert_true(d.value.done)
    assert_equal(d.value.hours, 7)
    assert_equal(d.value.cls, "work")


def test_only_a_field_the_struct_names_can_be_sent() raises:
    """`id` is the application's, whatever the request adds.

    covers: N59
    """
    var d = Draft(parse_form("id=9&title=eggs"), _stored())
    assert_true(d.ok())
    assert_equal(d.value.id, 3)
    assert_equal(d.value.title, "eggs")


def test_what_a_request_leaves_out_stays() raises:
    """
    covers: N59
    """
    var d = Draft(parse_form("title=eggs"), _stored())
    assert_true(d.ok())
    assert_true(d.value.done)
    assert_equal(d.value.hours, 2)
    assert_equal(d.value.cls, "home")


def test_a_stored_checkbox_can_be_unticked() raises:
    """A browser leaves an unticked box out of what it sends, and sends the
    hidden field before it.

    covers: N59
    """
    var shown = Draft(_stored())["done"].input()
    var hidden = '<input type="hidden" name="done" value="0">'
    assert_true(shown.startswith(hidden), shown)
    assert_true("checked" in shown)
    var d = Draft(parse_form("done=0"), _stored())
    assert_true(d.ok())
    assert_false(d.value.done)
    assert_false("checked" in d["done"].input())


def test_a_checkbox_reads_what_people_write() raises:
    for on in ["1", "on", "true", "yes"]:
        assert_true(Draft(parse_form("done=" + on), Task()).value.done, on)
    for off in ["", "0", "false", "off"]:
        assert_false(Draft(parse_form("done=" + off), _stored()).value.done, off)


def test_a_wrong_number_shows_as_typed() raises:
    """
    covers: N59
    """
    for typed in ["abc", "0", "61", "1.5", "99999999999999999999"]:
        var d = Draft(parse_form("hours=" + typed), _stored())
        assert_false(d.ok(), typed)
        assert_equal(d["hours"].error, "Use a whole number from 1 to 60")
        assert_equal(d["hours"].value, typed)
        assert_true(String('value="', typed, '"') in d["hours"].input())
        assert_equal(d.value.hours, 2)


def test_a_number_not_known_yet_is_blank_and_then_needed() raises:
    var t = _stored()
    t.hours = 0
    assert_equal(Draft(t.copy())["hours"].value, "")
    assert_false(Draft(parse_form("title=eggs"), t^).ok())
    # A new one starts blank too, not at the struct's 0.
    assert_equal(Draft[Task]()["hours"].value, "")


def test_text_is_trimmed_and_its_length_is_in_characters() raises:
    var d = Draft(parse_form("title=++%C3%A9%C3%A9%C3%A9%C3%A9%C3%A9+"), _stored())
    assert_true(d.ok())
    assert_equal(d.value.title, "ééééé")
    d = Draft(parse_form("title=123456"), _stored())
    assert_equal(d["title"].error, "Use at most 5 characters")
    assert_equal(d["title"].value, "123456")
    d = Draft(parse_form("title=+++"), _stored())
    assert_equal(d["title"].error, "Give it a title")


def test_a_textarea_keeps_its_space_and_counts_a_line_break_once() raises:
    var d = Draft(parse_form("notes=%0D%0Aa+b"), _stored())
    assert_true(d.ok())
    assert_equal(d.value.notes, "\na b")
    # An HTML parser drops the first line break after the tag.
    assert_true("\n\na b</textarea>" in d["notes"].input())


def test_a_select_takes_only_its_options() raises:
    var d = Draft(parse_form("class=play"), _stored())
    assert_equal(d["cls"].error, "Choose one of these")
    d = Draft[Task](parse_form("class="))
    assert_equal(d["cls"].error, "Choose a class")
    assert_equal(
        Draft(_stored())["cls"].input(),
        '<select name="class" required><option value="">Choose a class</option>'
        '<option value="work">work</option><option value="home" selected>home</option></select>',
    )


def test_an_unsent_form_is_blank_and_says_nothing() raises:
    var d = Draft[Task]()
    assert_false(d.ok())
    for c in d.controls:
        assert_equal(c.value, "")
        assert_equal(c.error, "")
    assert_equal(d["title"].input(), '<input name="title" maxlength="5" required value="">')
    assert_false(Draft(_stored()).ok())


def test_what_was_typed_is_escaped() raises:
    var d = Draft(parse_form("title=%22%3E%3Cb%3E&notes=%3C%2Ftextarea%3E"), _stored())
    assert_true('value="&quot;&gt;&lt;b&gt;"' in d["title"].input(), d["title"].input())
    assert_true("&lt;/textarea&gt;</textarea>" in d["notes"].input())


def test_the_application_can_refuse_a_field() raises:
    """
    covers: N59
    """
    var d = Draft(parse_form("title=eggs"), _stored())
    assert_true(d.ok())
    d["title"].error = "Taken"
    assert_false(d.ok())
    assert_equal(
        d["title"].input(' id="t"'),
        '<input name="title" maxlength="5" required id="t" aria-invalid="true" value="eggs">',
    )


def test_a_field_the_form_does_not_name_is_an_error() raises:
    with assert_raises(contains="Task.fields doesn't name `id`"):
        _ = Draft(_stored())["id"].value


def test_bytes_that_are_not_utf8_are_answered() raises:
    var d = Draft[Task](parse_form("title=%FF%C3&notes=%E2%82&hours=%FF&class=%FF&done=%FF"))
    assert_false(d.ok())
    for c in d.controls:
        _ = c.input()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
