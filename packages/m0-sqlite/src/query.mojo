"""Queries SQLite has checked before the first request.

A query is a type: its SQL, what it takes, and the row it answers. An
application keeps its queries in one struct, and `prepared` makes that struct
when the database opens, or raises an error naming every query that can't work:

    struct Queries(Defaultable, Movable):
        var find: Read[Contact, "SELECT id, email FROM contacts WHERE id = ?1", Int]
        var add: Write["INSERT INTO contacts (email) VALUES (:email)", Contact]

    var q = prepared[Queries](db)
    q.add.run(contact)
    var found = q.find.one(db.last_insert_rowid())    # Optional[Contact]

A query takes values, as `?1`, `?2`, or one struct, whose fields are `:named`.
The columns a `Read` answers are its row's fields, by name and in order.

`Write.run` takes `mut self` and `Read` doesn't, so a view registered with
`add_read` can't run a `Write`.
"""

from std.memory import ArcPointer
from std.reflection import reflect

from .conn import Connection
from .ffi import SQLITE_NULL, SQLITE_TEXT, c_string, cstr_len, cstr_to_string, CharPtr
from .lib import as_cstr
from .stmt import Statement


comptime _is[A: AnyType, B: AnyType] = reflect[A].name[qualified_builtins=True]() == reflect[B].name[
    qualified_builtins=True
]()
comptime _is_value[A: AnyType] = (
    _is[A, Int] or _is[A, String] or _is[A, Float64] or _is[A, Bool] or _is[A, List[UInt8]]
    or _is[A, Optional[Int]] or _is[A, Optional[String]] or _is[A, Optional[Float64]]
)


trait _Query(Defaultable, Deinitable, Movable):
    def _prepare(mut self, db: Connection) -> String:
        """Compile the query, or say what is wrong with it."""
        ...


def prepared[Queries: Defaultable & Deinitable & Movable](db: Connection) raises -> Queries:
    """`Queries`, each of its queries ready to run."""
    var out = Queries()
    var bad = String()
    comptime names = reflect[Queries].field_names()
    comptime types = reflect[Queries].field_types()
    comptime for i in range(reflect[Queries].field_count()):
        comptime if conforms_to(types[i], _Query):
            var why = reflect[Queries].field_ref[i](out)._prepare(db)
            if why:
                bad += String("\n  ", comptime (names[i]), ": ", why)
    if bad:
        raise Error("these queries can't work:", bad)
    return out^


struct Read[Row: Copyable & Defaultable & Deinitable, sql: String, *Args: AnyType](_Query):
    """A query that leaves the database as it is. `Row` is a struct, or a
    value when the SQL answers one column."""

    # Shared so that a borrowed query can run: `mut` is for what changes the
    # database, and stepping a statement changes only the statement.
    var _q: ArcPointer[Optional[Statement]]

    def __init__(out self):
        self._q = ArcPointer(Optional[Statement]())

    def one(self, *args: *Self.Args) raises -> Optional[Self.Row]:
        """The first row, if there is one."""
        ref q = _ready(self._q)
        # A statement left mid-way holds a read transaction open.
        try:
            comptime for i in range(args.__len__()):
                _bind(q, i + 1, args[i])
            if not q.step():
                return None
            return _row[Self.Row](q)
        finally:
            q.reset()

    def all(self, *args: *Self.Args) raises -> List[Self.Row]:
        ref q = _ready(self._q)
        var out = List[Self.Row]()
        try:
            comptime for i in range(args.__len__()):
                _bind(q, i + 1, args[i])
            while q.step():
                out.append(_row[Self.Row](q))
        finally:
            q.reset()
        return out^

    def _prepare(mut self, db: Connection) -> String:
        try:
            var q = db.prepare(materialize[Self.sql]())
            if not q._lib.stmt_readonly(q._handle):
                return "it changes the database: make it a `Write`"
            var why = _wrong_args[*Self.Args](q) or _wrong_row[Self.Row](q)
            self._q[] = q^
            return why^
        except e:
            return String(e)


struct Write[sql: String, *Args: AnyType](_Query):
    """A query that changes the database. The connection knows what changed:
    `last_insert_rowid()` and `changes()`."""

    var _q: ArcPointer[Optional[Statement]]

    def __init__(out self):
        self._q = ArcPointer(Optional[Statement]())

    def run(mut self, *args: *Self.Args) raises:
        ref q = _ready(self._q)
        try:
            comptime for i in range(args.__len__()):
                _bind(q, i + 1, args[i])
            _ = q.step()
        finally:
            q.reset()

    def _prepare(mut self, db: Connection) -> String:
        try:
            var q = db.prepare(materialize[Self.sql]())
            # With `RETURNING`, the first step answers a row and a later one
            # commits, so a failed commit would look like a saved row.
            if q.column_count() > 0:
                return "it answers rows, which a `Write` has no use for"
            var why = _wrong_args[*Self.Args](q)
            self._q[] = q^
            return why^
        except e:
            return String(e)


def _ready(q: ArcPointer[Optional[Statement]]) raises -> ref[q[].value()] Statement:
    if not q[]:
        raise Error("this query is not prepared: make its struct with `prepared`")
    return q[].value()


# --- Values in and out ---------------------------------------------------------


def _bind[A: AnyType](mut q: Statement, at: Int, arg: A) raises:
    comptime if _is_value[A]:
        _bind_value(q, at, arg)
    else:
        comptime names = reflect[A].field_names()
        comptime types = reflect[A].field_types()
        comptime for i in range(reflect[A].field_count()):
            comptime if _is_value[types[i]]:
                var name = c_string(":" + String(comptime (names[i])))
                var named = q._lib.bind_parameter_index(q._handle, as_cstr(name))
                _ = name
                if named > 0:
                    _bind_value(q, named, reflect[A].field_ref[i](arg))


def _bind_value[A: AnyType](mut q: Statement, at: Int, arg: A) raises:
    comptime if _is[A, Int]:
        q.bind_int(at, rebind[Int](arg))
    elif _is[A, Bool]:
        q.bind_int(at, Int(rebind[Bool](arg)))
    elif _is[A, Float64]:
        q.bind_float(at, rebind[Float64](arg))
    elif _is[A, String]:
        q.bind_text(at, rebind[String](arg))
    elif _is[A, List[UInt8]]:
        q.bind_blob(at, rebind[List[UInt8]](arg))
    elif _is[A, Optional[Int]]:
        _bind_optional(q, at, rebind[Optional[Int]](arg))
    elif _is[A, Optional[Float64]]:
        _bind_optional(q, at, rebind[Optional[Float64]](arg))
    else:
        _bind_optional(q, at, rebind[Optional[String]](arg))


def _bind_optional[A: Copyable & Deinitable](mut q: Statement, at: Int, arg: Optional[A]) raises:
    if arg:
        _bind_value(q, at, arg.value())
    else:
        q.bind_null(at)


def _row[Row: Copyable & Defaultable & Deinitable](q: Statement) raises -> Row:
    var row = Row()
    comptime if _is_value[Row]:
        _read(q, 0, row)
    else:
        comptime for i in range(reflect[Row].field_count()):
            _read(q, i, reflect[Row].field_ref[i](row))
    return row^


def _read[F: AnyType](q: Statement, at: Int, mut into: F) raises:
    comptime if _is[F, Int]:
        ref v = rebind[Int](into)
        v = q.column_int(at)
        if v == 0:
            _must_be(q, at, number=True)
    elif _is[F, Bool]:
        var v = q.column_int(at)
        if v == 0:
            _must_be(q, at, number=True)
        rebind[Bool](into) = v != 0
    elif _is[F, Float64]:
        ref v = rebind[Float64](into)
        v = q.column_float(at)
        if v == 0:
            _must_be(q, at, number=True)
    elif _is[F, String]:
        ref v = rebind[String](into)
        v = q.column_text(at)
        if not v:
            _must_be(q, at)
    elif _is[F, List[UInt8]]:
        if q.column_blob_into(at, rebind[List[UInt8]](into)) == 0:
            _must_be(q, at)
    elif _is[F, Optional[Int]]:
        if not q.is_null(at):
            rebind[Optional[Int]](into) = q.column_int(at)
    elif _is[F, Optional[Float64]]:
        if not q.is_null(at):
            rebind[Optional[Float64]](into) = q.column_float(at)
    elif _is[F, Optional[String]]:
        if not q.is_null(at):
            rebind[Optional[String]](into) = q.column_text(at)
    else:
        comptime assert False, String("a query can't fill a field of type ", reflect[F].base_name())


def _must_be(q: Statement, at: Int, number: Bool = False) raises:
    """SQLite reads NULL as 0 or nothing, and text that is no number as 0."""
    var kind = q.column_type(at)
    if kind == SQLITE_NULL:
        raise Error("column `", q.column_name(at), "` is NULL: make its field an `Optional`")
    if number and kind == SQLITE_TEXT:
        raise Error("column `", q.column_name(at), "` is text, and its field is a number")


# --- What can be wrong, asked once ---------------------------------------------


def _parameter_name(q: Statement, p: Int) -> String:
    """`:name` as the SQL spells it; `?` without one."""
    var at = q._lib.bind_parameter_name(q._handle, p)
    if at == 0:
        return "?"
    var c = CharPtr(unsafe_from_address=at)
    return cstr_to_string(c, cstr_len(c))


def _wrong_args[*Args: AnyType](q: Statement) -> String:
    comptime count = len(Args)
    var wants = q._lib.bind_parameter_count(q._handle)
    comptime if count == 1 and not _is_value[Args[0]]:
        comptime names = reflect[Args[0]].field_names()
        comptime types = reflect[Args[0]].field_types()
        for p in range(1, wants + 1):
            var name = _parameter_name(q, p)
            if not name.startswith(":"):
                return String("a struct fills names: write `:name`, not `", name, "`")
            var found = False
            comptime for i in range(reflect[Args[0]].field_count()):
                found = found or (_is_value[types[i]] and name == ":" + String(comptime (names[i])))
            if not found:
                return String(reflect[Args[0]].base_name(), " has no field `", name.removeprefix(":"), "` a query can store")
    else:
        comptime for i in range(count):
            comptime assert _is_value[Args[i]], "a query takes values or one struct, not both"
        if wants != count:
            return String("the SQL wants ", wants, " values and the query takes ", count)
        for p in range(1, wants + 1):
            if count > 1 and _parameter_name(q, p).startswith(":"):
                return String("`", _parameter_name(q, p), "` is for a struct: write `?1`, `?2` for values")
    return ""


def _wrong_row[Row: AnyType](q: Statement) raises -> String:
    var columns = q.column_count()
    comptime if _is_value[Row]:
        return "" if columns == 1 else String("it answers ", columns, " columns, not 1")
    else:
        comptime names = reflect[Row].field_names()
        comptime count = reflect[Row].field_count()
        comptime for i in range(count):
            var name = String(comptime (names[i]))
            if i >= columns:
                return String("field `", name, "` has no column")
            if q.column_name(i) != name:
                return String("column ", i + 1, " is `", q.column_name(i), "` and field ", i + 1, " is `", name, "`")
        if columns > count:
            return String("column `", q.column_name(count), "` has no field in ", reflect[Row].base_name())
        return ""
