"""Migrations: a schema as the list of steps that made it.

    migrate(db, [
        "CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL)",
        "ALTER TABLE notes ADD COLUMN done INTEGER NOT NULL DEFAULT 0",
    ])

`CREATE TABLE IF NOT EXISTS` makes a table and never changes one, so a column
added to it is missing from every file that already has the table.
"""

from .conn import Connection
from .ffi import SQLITE_ERROR, error_code


def migrate(db: Connection, steps: List[String]) raises:
    """Run the `steps` this file has not had, in one transaction. Call it
    where the connection is opened; every worker may.

    Each step is SQL, one statement or several. A change is a new step at the
    end: one that has shipped is never edited, moved or removed, because the
    file remembers only how many it has had. That number is SQLite's
    `PRAGMA user_version`, so the file must not be numbered by another
    program. A file that has had more steps than `steps` holds is refused: a
    newer version of the program has opened it.

    A step that fails undoes them all and is named. One that ends the
    transaction itself (`COMMIT`, `END`, `ROLLBACK`) is refused, but only
    after the fact: what it committed stays.

    Foreign keys are off while the steps run, as SQLite's recipe for
    rebuilding a table asks: with them on, dropping the old table deletes the
    rows that refer to it. Steps that leave more rows referring to missing
    ones than there were are refused.
    """
    if _had(db, steps) == len(steps):
        return
    var keys = db.query_scalar("PRAGMA foreign_keys")
    db.execute("PRAGMA foreign_keys = OFF")  # SQLite ignores it inside a transaction
    try:
        _run(db, steps)
    finally:
        db.execute("PRAGMA foreign_keys = " + keys)


def _had(db: Connection, steps: List[String]) raises -> Int:
    var had = Int(db.query_scalar("PRAGMA user_version"))
    if had < 0 or had > len(steps):
        raise Error(
            "this file's user_version is ", had, " and the program has ", len(steps),
            " migrations: a newer version of it, or another program, has numbered the file",
        )
    return had


def _run(db: Connection, steps: List[String]) raises:
    db.begin_immediate()
    try:
        # Counted again under the lock: another process may have run them
        # while this one waited for it.
        var had = _had(db, steps)
        if had == len(steps):
            db.commit()
            return
        var broken = _broken_references(db)
        for i in range(had, len(steps)):
            # Gone if the step ends the transaction, even one that begins another.
            db.execute("SAVEPOINT m0_migration")
            try:
                db.execute(steps[i])
            except e:
                raise Error("migration ", i + 1, " failed: ", e)
            try:
                db.execute("RELEASE m0_migration")
            except:
                raise Error(
                    "migration ", i + 1, " ended the transaction it runs in, so what ran before that may have"
                    " been kept: take out its COMMIT, END or ROLLBACK",
                )
        if _broken_references(db) > broken:
            raise Error("the migrations leave rows that refer to missing ones, so none was kept")
        db.execute(String("PRAGMA user_version = ", len(steps)))
        db.commit()
    except e:
        # As in `prune_stamps`: the error raised is the one that stopped it.
        if db.in_transaction():
            try:
                db.rollback()
            except:
                pass
        raise e^


def _broken_references(db: Connection) raises -> Int:
    """How many rows refer to a missing one. A key SQLite can't follow, whose
    parent column is not unique, fails the check itself and counts as more
    than any."""
    var n = 0
    try:
        var q = db.prepare("PRAGMA foreign_key_check")
        while q.step():
            n += 1
    except e:
        if error_code(String(e)) != SQLITE_ERROR:
            raise e^
        return Int.MAX
    return n
