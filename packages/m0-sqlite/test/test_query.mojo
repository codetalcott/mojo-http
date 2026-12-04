"""Queries checked when the database opens (`query.mojo`, SPEC O35)."""

from std.os import remove
from std.os.path import exists
from std.tempfile import gettempdir
from std.testing import TestSuite, assert_equal, assert_false, assert_raises, assert_true
from std.time import perf_counter_ns

from src import Connection, Read, Write, open, open_memory, prepared


struct Row(Copyable, Defaultable, Movable):
    var id: Int
    var name: String
    var age: Optional[Int]
    var size: Float64
    var done: Bool
    var face: List[UInt8]


comptime COLUMNS = "SELECT id, name, age, size, done, face FROM t "


struct Queries(Defaultable, Movable):
    var all: Read[Row, COLUMNS + "ORDER BY id"]
    var by_id: Read[Row, COLUMNS + "WHERE id = ?1", Int]
    var count: Read[Int, "SELECT count(*) FROM t"]
    var named: Read[Int, "SELECT id FROM t WHERE name = :name", Row]
    var add: Write[
        "INSERT INTO t (name, age, size, done, face) VALUES (:name, :age, :size, :done, :face)", Row
    ]
    var set: Write["UPDATE t SET name = ?2, age = ?3 WHERE id = ?1", Int, Optional[String], Optional[Int]]
    var child: Write["INSERT INTO child (parent) VALUES (?1)", Int]


comptime SCHEMA = """CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, age INTEGER, size REAL, done INTEGER, face BLOB);
CREATE TABLE child (parent INTEGER REFERENCES t (id) DEFERRABLE INITIALLY DEFERRED);"""


def _db() raises -> Connection:
    var db = open_memory()
    db.execute(SCHEMA)
    return db^


def _ann() -> Row:
    var r = Row()
    r.name = "Ann"
    r.age = 40
    r.size = 1.5
    r.done = True
    r.face = [0, 255, 7]
    return r^


def test_a_row_comes_back_as_it_went_in() raises:
    """Every type a field can have, as a struct and as values.

    covers: O35
    """
    var db = _db()
    var q = prepared[Queries](db)
    q.add.run(_ann())
    assert_equal(db.last_insert_rowid(), 1)
    var blank = Row()
    blank.face = [1]
    q.add.run(blank)
    assert_equal(q.count.one().value(), 2)
    var rows = q.all.all()
    assert_equal(rows[0].name, "Ann")
    assert_equal(rows[0].age.value(), 40)
    assert_equal(rows[0].size, 1.5)
    assert_true(rows[0].done)
    assert_equal(len(rows[0].face), 3)
    assert_equal(rows[0].face[1], 255)
    assert_equal(rows[1].name, "")
    assert_false(rows[1].age)
    assert_equal(rows[1].size, 0)
    assert_false(rows[1].done)
    assert_false(q.by_id.one(3))
    assert_equal(q.named.one(_ann()).value(), 1)


def test_null_is_not_zero_or_blank() raises:
    """SQLite reads a NULL as 0 or nothing, and text as 0.

    covers: O35
    """
    var db = _db()
    var q = prepared[Queries](db)
    q.add.run(_ann())
    q.set.run(1, String("Bo"), 0)
    assert_equal(q.by_id.one(1).value().age.value(), 0)
    for column in ["name", "size", "done", "face"]:
        var was = db.query_scalar(String("SELECT quote(", column, ") FROM t"))
        db.execute(String("UPDATE t SET ", column, " = NULL"))
        with assert_raises(contains=String("column `", column, "` is NULL")):
            _ = q.by_id.one(1)
        with assert_raises(contains=String("column `", column, "` is NULL")):
            _ = q.all.all()
        db.execute(String("UPDATE t SET ", column, " = ", was))
    db.execute("UPDATE t SET size = 'tall'")
    with assert_raises(contains="column `size` is text"):
        _ = q.by_id.one(1)


def test_a_write_that_does_not_commit_raises() raises:
    """A deferred foreign key is checked by the commit, after the row is in.

    covers: O35
    """
    var db = _db()
    db.execute("PRAGMA foreign_keys = ON")
    var q = prepared[Queries](db)
    with assert_raises(contains="FOREIGN KEY"):
        q.child.run(99)
    q.add.run(_ann())
    q.child.run(1)
    assert_equal(db.query_scalar("SELECT count(*) FROM child"), "1")


struct Odd(Copyable, Defaultable, Movable):
    var id: Int
    var tags: List[String]


struct Wrong(Defaultable, Movable):
    var fine: Read[Int, "SELECT count(*) FROM t"]
    var table: Read[Int, "SELECT count(*) FROM u"]
    var writes: Read[Int, "DELETE FROM t RETURNING id"]
    var answers: Write["DELETE FROM t RETURNING id"]
    var order: Read[Row, "SELECT name, id, age, size, done, face FROM t"]
    var few: Read[Row, "SELECT id, name FROM t"]
    var many: Read[Row, "SELECT *, 1 AS more FROM t"]
    var one: Read[Int, "SELECT id, name FROM t"]
    var values: Read[Int, "SELECT count(*) FROM t WHERE id = ?1 AND name = ?2", Int]
    var names: Read[Int, "SELECT count(*) FROM t WHERE name = :name AND id = :id", Int, String]
    var marks: Write["UPDATE t SET name = ?1", Row]
    var field: Write["UPDATE t SET name = :nmae WHERE id = :id", Row]
    var list: Write["UPDATE t SET name = :tags WHERE id = :id", Odd]


def test_every_query_that_cannot_work_is_named() raises:
    """All of them at once, each with what is wrong.

    covers: O35
    """
    var db = _db()
    var said = String()
    try:
        _ = prepared[Wrong](db)
    except e:
        said = String(e)
    var want = [
        "table: sqlite3_prepare_v2 failed: no such table: u",
        "writes: it changes the database: make it a `Write`",
        "answers: it answers rows, which a `Write` has no use for",
        "order: column 1 is `name` and field 1 is `id`",
        "few: field `age` has no column",
        "many: column `more` has no field in Row",
        "one: it answers 2 columns, not 1",
        "values: the SQL wants 2 values and the query takes 1",
        "names: `:name` is for a struct: write `?1`, `?2` for values",
        "marks: a struct fills names: write `:name`, not `?1`",
        "field: Row has no field `nmae` a query can store",
        "list: Odd has no field `tags` a query can store",
    ]
    var lines = said.split("\n")
    assert_equal(len(lines), len(want) + 1, said)
    for i in range(len(want)):
        assert_true(want[i] in lines[i + 1], said)


def test_a_query_not_prepared_says_so() raises:
    """A struct made without `prepared` has queries with nothing to run.

    covers: O35
    """
    with assert_raises(contains="make its struct with `prepared`"):
        _ = Queries().count.one()


def test_no_call_leaves_a_transaction_open() raises:
    """A log can be emptied only when nothing reads it.

    covers: O35
    """
    var path = String(gettempdir().value(), "/m0-query-", perf_counter_ns(), ".db")
    var db = open(path)
    db.execute(SCHEMA)
    var q = prepared[Queries](db)
    for _ in range(50):
        q.add.run(_ann())
    var other = open(path)
    other.busy_timeout(0)
    _ = q.by_id.one(1)
    assert_equal(other.query_scalar("PRAGMA wal_checkpoint(TRUNCATE)"), "0", "after `one`")
    q.set.run(1, None, None)
    with assert_raises(contains="column `name` is NULL"):
        _ = q.all.all()
    assert_equal(other.query_scalar("PRAGMA wal_checkpoint(TRUNCATE)"), "0", "after an error")
    q.set.run(1, String("Ann"), None)
    _ = q.all.all()
    assert_equal(other.query_scalar("PRAGMA wal_checkpoint(TRUNCATE)"), "0", "after `all`")
    for end in ["", "-wal", "-shm"]:
        if exists(path + end):
            remove(path + end)


def _queries_of_a_connection_gone() raises -> Queries:
    return prepared[Queries](_db())


def test_queries_outlive_their_connection_and_a_changed_table() raises:
    """A store may keep its queries and let its connection go.

    covers: O2, O35
    """
    var gone = _queries_of_a_connection_gone()
    gone.add.run(_ann())
    assert_equal(gone.count.one().value(), 1)
    var db = _db()
    var q = prepared[Queries](db)
    q.add.run(_ann())
    db.execute("ALTER TABLE t ADD COLUMN more TEXT")
    assert_equal(q.all.all()[0].name, "Ann")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
