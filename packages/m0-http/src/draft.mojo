"""`Draft[T]`: a struct as a form fills it in, with what is wrong and how it
shows.

A form's fields are written down once, in the struct they fill:

    struct Note(Fields):
        var id: Int
        var title: String
        var done: Bool

        @staticmethod
        def fields(mut d: Draft[Self]):
            d.text["title"]("Title", required="Give it a title", maxlength=80)
            d.checkbox["done"]("Done")

`Draft(form^, note^)` reads a sent form over a stored note, `d.ok()` says
whether it may be saved, and `d["title"].input()` writes the input again with
what was typed and the same limits, for the browser to enforce. The methods
are named for the controls they read, and their arguments for the attributes.

**Only a field that `fields` names can be sent.** `id` above is the
application's, whatever a client adds to its request.

**What a request leaves out stays as it was.** An agent changing a title sends
the title. A browser leaves an unticked checkbox out too, so `input()` puts a
hidden field before each one that says it was unticked. A checkbox written by
hand needs the same.

The messages this module writes itself are in English. An application that
wants another, or knows something a field can't, sets `d["email"].error`.
"""

from std.reflection import reflect

from m0_core.json_escape import escape_json_string

from .form import Form
from .html import attr, el, flag, text, void


trait Fields(Copyable, Defaultable, Deinitable, Movable):
    """A struct that a form can fill in."""

    @staticmethod
    def fields(mut d: Draft[Self]):
        """Name each field of the form, in the order it shows them."""
        ...


@fieldwise_init
struct Control(Copyable, Movable):
    """One field as a page shows it."""

    var name: String
    """What it is sent as."""
    var label: String
    var value: String
    """What it shows: what was typed, right or wrong. A ticked checkbox is `1`."""
    var error: String
    """What is wrong with it, or the empty string."""
    var required: Bool
    """Whether it can't be left empty."""
    var _kind: StaticString
    var _min: Int
    var _max: Int
    """A number's largest, or a text's most characters (0 for any)."""
    var _options: List[String]
    var _prompt: String

    def input(self, more: String = "") raises -> String:
        """Its element, with `more` attributes: the `<input>`, `<textarea>` or
        `<select>` that `fields` named it as."""
        var attrs = attr("name", self.name)
        if self._kind == "number":
            attrs += attr("type", "number") + attr("min", String(self._min)) + attr("max", String(self._max))
        elif self._kind == "checkbox":
            attrs += attr("type", "checkbox")
        elif self._max > 0:
            attrs += attr("maxlength", String(self._max))
        if self.required:
            attrs += flag("required")
        attrs += more
        if self.error.byte_length() > 0:
            attrs += attr("aria-invalid", "true")
        if self._kind == "textarea":
            # An HTML parser drops a line break that opens a textarea.
            var first = "\n" if self.value.startswith("\n") else ""
            return el("textarea", attrs, first, text(self.value))
        if self._kind == "select":
            # A `required` list is empty until its first, empty option is left.
            var options = String()
            if "" not in self._options:
                options += el("option", attr("value", ""), text(self._prompt))
            for o in self._options:
                var chosen = flag("selected") if o == self.value else String()
                options += el("option", attr("value", o) + chosen, text(o))
            return el("select", attrs, options)
        if self._kind == "checkbox":
            var ticked = flag("checked") if self.value == "1" else String()
            return void(
                "input", attr("type", "hidden") + attr("name", self.name) + attr("value", "0")
            ) + void("input", attrs + attr("value", "1") + ticked)
        return void("input", attrs + attr("value", self.value))

    def schema(self) -> String:
        """The same limits as JSON Schema, which is how a program reads them."""
        var out = String('{"title":', escape_json_string(self.label))
        if self._kind == "number":
            return String(out, ',"type":"integer","minimum":', self._min, ',"maximum":', self._max, "}")
        if self._kind == "checkbox":
            return out + ',"type":"boolean"}'
        out += ',"type":"string"'
        if self._kind == "select":
            var options = [escape_json_string(o) for o in self._options]
            if not self.required and "" not in self._options:
                options.append('""')
            return String(out, ',"enum":[', String(",").join(options), "]}")
        if self.required:
            out += ',"minLength":1'
        if self._max > 0:
            out += String(',"maxLength":', self._max)
        return out + "}"


struct Draft[T: Deinitable & Movable](Movable):
    """A `T` as a form has it: perhaps blank, perhaps wrong."""

    var value: Self.T
    """The struct. Save it only when `ok()`."""
    var form: Form
    """What was sent, for anything `fields` doesn't name. Empty if nothing was."""
    var controls: List[Control]
    """The fields, in the order `fields` named them."""
    var _members: List[StaticString]
    var _sent: Bool
    var _stored: Bool

    def __init__(out self) where conforms_to(Self.T, Fields):
        """A form not filled in yet."""
        self = Self(Self.T(), Form(), sent=False, stored=False)

    def __init__(out self, var value: Self.T) where conforms_to(Self.T, Fields):
        """A form that shows `value`."""
        self = Self(value^, Form(), sent=False, stored=True)

    def __init__(out self, var form: Form) where conforms_to(Self.T, Fields):
        """A form that was sent to make a new `T`."""
        self = Self(Self.T(), form^, sent=True, stored=False)

    def __init__(out self, var form: Form, var onto: Self.T) where conforms_to(Self.T, Fields):
        """A form that was sent to change `onto`."""
        self = Self(onto^, form^, sent=True, stored=True)

    def __init__(
        out self, var value: Self.T, var form: Form, *, sent: Bool, stored: Bool
    ) where conforms_to(Self.T, Fields):
        self.value = value^
        self.form = form^
        self.controls = List[Control]()
        self._members = List[StaticString]()
        self._sent = sent
        self._stored = stored
        comptime F = Self.T
        F.fields(rebind[Draft[F]](self))

    def ok(self) -> Bool:
        """Whether a form was sent and nothing is wrong with it."""
        for c in self.controls:
            if c.error.byte_length() > 0:
                return False
        return self._sent

    def __getitem_param__[field: StaticString](ref self) raises -> ref[self.controls[0]] Control:
        """One field, by its name in the struct. A name the struct doesn't have
        is a compile error; one that `fields` doesn't name raises."""
        comptime assert _index[Self.T, field]() >= 0, _unknown[Self.T, field]()
        for i in range(len(self._members)):
            if self._members[i] == field:
                return self.controls[i]
        raise Error(reflect[Self.T].base_name(), ".fields doesn't name `", field, "`")

    # --- what `fields` calls ---

    def text[field: StaticString](
        mut self, label: String, *, name: String = "", required: String = "", maxlength: Int = 0
    ):
        """A `String` on one line, without the space around it.

        `required` is the message when it is empty, `maxlength` counts
        characters, and `name` is what it is sent as when that isn't `field`."""
        var sent = self._last[field](name)
        ref held = self._member[field, String, "a String"]()
        if sent:
            held = String(sent.value().strip())
        self._add[field](_written("text", name, label, held, required, maxlength))

    def textarea[field: StaticString](
        mut self, label: String, *, name: String = "", required: String = "", maxlength: Int = 0
    ):
        """A `String` of any number of lines, as typed."""
        var sent = self._last[field](name)
        ref held = self._member[field, String, "a String"]()
        if sent:
            # A browser sends each line's end as CRLF, and counts it as one.
            held = sent.value().replace("\r\n", "\n")
        self._add[field](_written("textarea", name, label, held, required, maxlength))

    def number[field: StaticString](mut self, label: String, min: Int, max: Int, *, name: String = ""):
        """An `Int` from `min` to `max`. A stored value outside them shows as
        blank: it is how an application says it isn't known yet."""
        var sent = self._last[field](name)
        ref held = self._member[field, Int, "an Int"]()
        var shown = String(held) if self._stored and min <= held <= max else String()
        if sent:
            shown = String(sent.value().strip())
        var error = String("Use a whole number from ", min, " to ", max)
        try:
            var n = Int(shown)
            if min <= n <= max:
                held = n
                error = String()
        except:
            pass
        self._add[field](Control(name, label, shown^, error^, True, "number", min, max, List[String](), ""))

    def checkbox[field: StaticString](mut self, label: String, *, name: String = ""):
        """A `Bool`."""
        var sent = self._last[field](name)
        ref held = self._member[field, Bool, "a Bool"]()
        if sent:
            held = sent.value() not in ["", "0", "false", "off"]
        var shown = "1" if held else ""
        self._add[field](Control(name, label, shown, "", False, "checkbox", 0, 0, List[String](), ""))

    def select[field: StaticString](
        mut self, label: String, var options: List[String], *, name: String = "", required: String = ""
    ):
        """A `String` that is one of `options`. `required` is the message when
        none is chosen, and what the closed list says until then."""
        var sent = self._last[field](name)
        ref held = self._member[field, String, "a String"]()
        if sent:
            held = sent.take()
        var error = String()
        if held.byte_length() == 0:
            error = required
        elif held not in options:
            error = "Choose one of these"
        var must = required.byte_length() > 0
        self._add[field](Control(name, label, held, error^, must, "select", 0, 0, options^, required))

    # ---

    def _last[field: StaticString](self, name: String) -> Optional[String]:
        """What was sent for `field`: the last, so a ticked box beats the
        hidden field before it."""
        var called = name if name.byte_length() > 0 else String(field)
        for i in reversed(range(len(self.form))):
            if self.form.key(i) == called:
                return self.form.value(i)
        return None

    def _member[field: StaticString, As: AnyType, article: StaticString](mut self) -> ref[self.value] As:
        comptime at = _index[Self.T, field]()
        comptime assert at >= 0, _unknown[Self.T, field]()
        # `max`, so a name that isn't there fails on the line above alone.
        comptime Held = reflect[Self.T].field_types()[max(at, 0)]
        comptime assert _same[Held, As], String("`", field, "` is not ", article, ", which this control fills")
        return rebind[As](reflect[Self.T].field_ref[max(at, 0)](self.value))

    def _add[field: StaticString](mut self, var c: Control):
        if c.name.byte_length() == 0:
            c.name = String(field)
        if not self._sent:
            c.error = String()
        self.controls.append(c^)
        self._members.append(field)


def text_control(name: String) -> Control:
    """A field with no struct behind it."""
    return _written("text", name, name, "", "", 0)


def _written(
    kind: StaticString, name: String, label: String, value: String, required: String, maxlength: Int
) -> Control:
    var error = String()
    # Never stricter than a browser, which counts UTF-16 units.
    if maxlength > 0 and value.count_codepoints() > maxlength:
        error = String("Use at most ", maxlength, " characters")
    var must = required.byte_length() > 0
    if must and value.byte_length() == 0:
        error = required
    return Control(name, label, value, error^, must, kind, 0, maxlength, List[String](), "")


comptime _same[A: AnyType, B: AnyType] = reflect[A].name[qualified_builtins=True]() == reflect[B].name[
    qualified_builtins=True
]()


def _index[T: AnyType, field: StaticString]() -> Int:
    comptime names = reflect[T].field_names()
    comptime for i in range(reflect[T].field_count()):
        comptime if names[i] == field:
            return i
    return -1


def _unknown[T: AnyType, field: StaticString]() -> String:
    return String(reflect[T].base_name(), " has no field `", field, "`")
