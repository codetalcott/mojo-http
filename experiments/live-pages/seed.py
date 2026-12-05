import sqlite3, sys, os
p = sys.argv[1]
for x in ('', '-wal', '-shm'):
    if os.path.exists(p + x): os.remove(p + x)
db = sqlite3.connect(p)
db.execute("PRAGMA journal_mode=WAL")
db.execute("CREATE TABLE tasks (id INTEGER PRIMARY KEY, project INTEGER NOT NULL, title TEXT NOT NULL)")
db.execute("CREATE INDEX tasks_project ON tasks (project)")
db.executemany("INSERT INTO tasks VALUES (?,?,?)",
    [(i, (i - 1) // 50 + 1, f"task {i}: something to do & to finish <soon>") for i in range(1, 5001)])
db.commit(); db.close()
