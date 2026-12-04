"""Migrations: each step once, in order, all of them or none.

Two processes starting on one file are `test_file.mojo`'s, which is built
and run because it forks.
"""

from std.ffi import external_call, c_int
from std.os import remove, path
from std.testing import assert_equal, assert_true, assert_false, assert_raises, TestSuite

from src import (
    Connection,
    SQLITE_CONSTRAINT,
    error_code,
    migrate,
    open,
    open_memory,
    open_readonly,
)


def _fresh(name: String) raises -> String:
    var p = String(
        "/tmp/m0-sqlite-migrate-", Int(external_call["getpid", c_int]()), "-", name, ".db"
    )
    _cleanup(p)
    return p^


def _cleanup(db_path: String) raises:
    for suffix in [String(""), String("-wal"), String("-shm")]:
        if path.exists(db_path + suffix):
            remove(db_path + suffix)


def _tables(db: Connection) raises -> String:
    return db.query_scalar(
        "SELECT coalesce(group_concat(name, ' '), '') FROM (SELECT name FROM sqlite_master"
        " WHERE type = 'table' ORDER BY name)"
    )


def _why(db: Connection, steps: List[String]) raises -> String:
    """What `migrate` raised. A step that should fail and does not is the
    caller's empty string."""
    try:
        migrate(db, steps)
    except e:
        return String(e)
    return ""


def test_a_file_gets_the_steps_it_has_not_had() raises:
    """Once each and in order, whatever the file holds.

    covers: O34
    """
    var db = open_memory()
    migrate(db, ["CREATE TABLE notes (title TEXT)"])
    db.execute("INSERT INTO notes VALUES ('kept')")
    # The first would fail if it ran again.
    migrate(db, ["CREATE TABLE notes (title TEXT)", "ALTER TABLE notes ADD COLUMN done INTEGER DEFAULT 0"])
    migrate(db, ["CREATE TABLE notes (title TEXT)", "ALTER TABLE notes ADD COLUMN done INTEGER DEFAULT 0"])
    assert_equal(db.query_scalar("SELECT title || done FROM notes"), "kept0")
    assert_equal(db.query_scalar("PRAGMA user_version"), "2")


def test_a_failing_step_keeps_none_and_names_itself() raises:
    var db = open_memory()
    var why = _why(db, ["CREATE TABLE a (x UNIQUE)", "INSERT INTO a VALUES (1), (1)"])
    assert_true("migration 2 failed" in why, why)
    assert_equal(error_code(why), SQLITE_CONSTRAINT, "the code is still readable")
    assert_equal(_tables(db), "")
    assert_equal(db.query_scalar("PRAGMA user_version"), "0")
    assert_false(db.in_transaction())


def test_a_step_that_ends_the_transaction_is_refused() raises:
    """What ran before its COMMIT is on disk by then, and the error says so."""
    for ending in ["COMMIT", "END", "ROLLBACK", "COMMIT; BEGIN"]:
        var db = open_memory()
        var why = _why(db, ["CREATE TABLE a (x)", String(ending), "CREATE TABLE b (x)"])
        assert_true("migration 2 ended the transaction" in why, String(ending, ": ", why))
        assert_false(db.in_transaction(), ending)
        assert_false("b" in _tables(db), ending)
        assert_equal(db.query_scalar("PRAGMA user_version"), "0")


def test_a_count_this_program_cannot_have_set_is_refused() raises:
    """A newer version of the program, or another one, has numbered the file."""
    var db = open_memory()
    for version in ["2", "-1"]:
        db.execute("PRAGMA user_version = " + String(version))
        var why = _why(db, ["CREATE TABLE a (x)"])
        assert_true("user_version is " + String(version) in why, why)
        assert_equal(_tables(db), "")


def test_rebuilding_a_table_keeps_the_rows_that_refer_to_it() raises:
    """SQLite's recipe for a change `ALTER TABLE` can't make. With foreign
    keys on, as `open` leaves them, the DROP deletes the comments."""
    var db = open_memory()
    var steps: List[String] = [
        "CREATE TABLE notes (id INTEGER PRIMARY KEY, title);"
        "CREATE TABLE comments (note INTEGER REFERENCES notes(id) ON DELETE CASCADE);"
        "INSERT INTO notes VALUES (1, 'a'); INSERT INTO comments VALUES (1)"
    ]
    migrate(db, steps)
    steps.append(
        "CREATE TABLE rebuilt (id INTEGER PRIMARY KEY, title TEXT NOT NULL);"
        "INSERT INTO rebuilt SELECT id, title FROM notes;"
        "DROP TABLE notes; ALTER TABLE rebuilt RENAME TO notes"
    )
    migrate(db, steps)
    assert_equal(db.query_scalar("SELECT count(*) FROM comments"), "1")
    assert_equal(db.query_scalar("PRAGMA foreign_keys"), "1", "and they are back on")


def test_steps_that_break_a_foreign_key_are_refused() raises:
    var db = open_memory()
    var steps: List[String] = [
        "CREATE TABLE notes (id INTEGER PRIMARY KEY);"
        "CREATE TABLE comments (note INTEGER REFERENCES notes(id));"
        "INSERT INTO notes VALUES (1); INSERT INTO comments VALUES (1)"
    ]
    migrate(db, steps)
    steps.append("DELETE FROM notes")
    assert_true("refer to missing ones" in _why(db, steps))
    assert_equal(db.query_scalar("SELECT count(*) FROM notes"), "1")
    assert_equal(db.query_scalar("PRAGMA foreign_keys"), "1")


def test_a_file_with_broken_keys_can_still_be_migrated() raises:
    """Rows that were broken already are not the steps' doing, and neither is
    a key SQLite can't follow (`foreign key mismatch`): a step may be the fix."""
    var db = open_memory()
    db.execute("PRAGMA foreign_keys = OFF")
    db.execute(
        "CREATE TABLE p (x INTEGER); CREATE TABLE c (x INTEGER REFERENCES p(x)); INSERT INTO c VALUES (1)"
    )
    var steps: List[String] = ["CREATE TABLE other (x)"]
    migrate(db, steps)
    steps.append("CREATE UNIQUE INDEX p_x ON p (x)")
    migrate(db, steps)  # leaves a row that refers to a missing one
    steps.append("CREATE TABLE another (x)")
    migrate(db, steps)
    assert_equal(db.query_scalar("PRAGMA user_version"), "3")
    assert_equal(db.query_scalar("PRAGMA foreign_keys"), "0", "left as it was")


def test_a_file_that_is_up_to_date_is_not_written() raises:
    """So a program can start beside a long write, or on a file it may only
    read."""
    var p = _fresh("current")
    var db = open(p)
    migrate(db, ["CREATE TABLE a (x)"])
    db.begin_immediate()
    var reader = open_readonly(p)
    migrate(reader, ["CREATE TABLE a (x)"])
    var second = open(p)
    second.busy_timeout(0)
    migrate(second, ["CREATE TABLE a (x)"])
    db.rollback()
    _cleanup(p)


def test_a_callers_transaction_is_refused_and_left_open() raises:
    var db = open_memory()
    db.begin()
    db.execute("CREATE TABLE mine (x)")
    with assert_raises(contains="within a transaction"):
        migrate(db, ["CREATE TABLE a (x)"])
    db.commit()
    assert_equal(_tables(db), "mine")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
