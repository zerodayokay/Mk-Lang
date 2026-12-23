// Why: a commit that fails must leave the transaction with its owner, a close
// must not hide what it could not finish, and a setting that did not take must
// show.
//
// What: Tx through every end, a commit refused by a reader and by a deferred
// foreign key, Db.TryClose with an open transaction and with a full disk, and
// Db.Settings in every journal mode.
//
// How: two connections of the default layer contend for one simulated file, and
// the simulation refuses the write.

import std.sim

// Rows counts the rows of table t.
Rows(a: &Arena, io: Io, db: &Db): i64 {
    var q := db.Prepare(a, io, "SELECT count(*) FROM t").Must()
    defer q.Close()
    Assert(q.Step(io).Must())
    return q.ExactInt(0).Must()
}

test "Tx commits, rolls back and abandons, and shows what SQLite ended itself" (sys: &System) {
    db := Open(sys.arena, sys.io, ":memory:").Must()
    defer db.Close()
    db.Exec(sys.io, "CREATE TABLE t(x INTEGER UNIQUE)").Must()
    for kind in [TxKind.Deferred, TxKind.Immediate, TxKind.Exclusive] {
        before := Rows(sys.arena, sys.io, &db)
        {
            tx := db.BeginTx(sys.io, kind).Must()
            db.Exec(sys.io, "INSERT INTO t VALUES (NULL)").Must()
            Assert(tx.IsOpen())
            tx.Commit(sys.io).Must()
        }
        {
            tx := db.BeginTx(sys.io, kind).Must()
            db.Exec(sys.io, "INSERT INTO t VALUES (NULL)").Must()
            tx.Rollback(sys.io).Must()
        }
        {
            tx := db.BeginTx(sys.io, kind).Must()
            db.Exec(sys.io, "INSERT INTO t VALUES (NULL)").Must()
            tx.Abandon()
        }
        Assert(Rows(sys.arena, sys.io, &db) == before + 1)
        Assert(db.IsAutocommit())
    }
    // ON CONFLICT ROLLBACK ends the transaction inside a statement.
    tx := db.BeginTx(sys.io, TxKind.Immediate).Must()
    onerr tx.Abandon()
    db.Exec(sys.io, "INSERT INTO t VALUES (1)").Must()
    db.Exec(sys.io, "INSERT OR ROLLBACK INTO t VALUES (1)") else {}
    Assert(!tx.IsOpen())
    tx.Commit(sys.io) else e {
        Assert(ErrorCode(e).Must() == 1)
        tx.Rollback(sys.io).Must()
        return
    }
    Assert(false)
}

test "a second transaction on one connection is refused and the first goes on" (sys: &System) {
    db := Open(sys.arena, sys.io, ":memory:").Must()
    defer db.Close()
    db.Exec(sys.io, "CREATE TABLE t(x)").Must()
    tx := db.BeginTx(sys.io, TxKind.Immediate).Must()
    db.Exec(sys.io, "INSERT INTO t VALUES (1)").Must()
    match db.BeginTx(sys.io, TxKind.Deferred) {
        ok(second) {
            second.Abandon()
            Assert(false)
        }
        err(e) { Assert(ErrorCode(e).Must() == 1) }
    }
    tx.Commit(sys.io).Must()
    Assert(Rows(sys.arena, sys.io, &db) == 1)
}

test "a commit that fails leaves the transaction with its owner, who commits again" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 7).Must()
    defer sm.Free()
    io := sm.Io()
    a := sys.arena
    db := Open(a, io, "tx.db").Must()
    defer db.Close()
    db.Exec(io, "PRAGMA foreign_keys = ON; CREATE TABLE t(x INTEGER PRIMARY KEY)").Must()
    db.Exec(io, "CREATE TABLE c(p REFERENCES t(x) DEFERRABLE INITIALLY DEFERRED)").Must()
    db.Exec(io, "INSERT INTO t VALUES (1)").Must()
    reader := Open(a, io, "tx.db").Must()
    defer reader.Close()

    tx := db.BeginTx(io, TxKind.Immediate).Must()
    db.Exec(io, "INSERT INTO t VALUES (2)").Must()
    // The reader's shared lock keeps the commit from writing the file.
    held := reader.BeginTx(io, TxKind.Deferred).Must()
    Assert(Rows(a, io, &reader) == 1)
    tx.Commit(io) else e {
        Assert(IsBusy(e) && tx.IsOpen())
        held.Rollback(io).Must()
        tx.Commit(io).Must()
        CheckOrphan(a, io, &db)
        Assert(Rows(a, io, &reader) == 3)
        return
    }
    held.Abandon()
    Assert(false)
}

// CheckOrphan commits a row whose parent is missing until the commit was refused
// once.
CheckOrphan(a: &Arena, io: Io, db: &Db) {
    tx := db.BeginTx(io, TxKind.Immediate).Must()
    db.Exec(io, "INSERT INTO c VALUES (3)").Must()
    tx.Commit(io) else e {
        // SQLITE_CONSTRAINT_FOREIGNKEY
        Assert(ErrorCode(e).Must() == 787 && tx.IsOpen())
        db.Exec(io, "INSERT INTO t VALUES (3)").Must()
        tx.Commit(io).Must()
        Assert(Rows(a, io, db) == 3)
        return
    }
    Assert(false)
}

test "TryClose refuses an open transaction and keeps the connection usable" (sys: &System) {
    db := Open(sys.arena, sys.io, ":memory:").Must()
    db.Exec(sys.io, "CREATE TABLE t(x)").Must()
    db.BeginImmediate(sys.io).Must()
    db.Exec(sys.io, "INSERT INTO t VALUES (1)").Must()
    db.TryClose(sys.io) else e {
        Assert(IsMisuse(e))
        Assert(Rows(sys.arena, sys.io, &db) == 1)
        db.Commit(sys.io).Must()
        // A kept statement does not stand in the way.
        {
            var kept := db.PrepareCached(sys.arena, sys.io, "SELECT x FROM t").Must()
            defer kept.Close()
            Assert(kept.Step(sys.io).Must())
        }
        db.TryClose(sys.io).Must()
        return
    }
    Assert(false)
}

test "TryClose reports a disk too full for the write-ahead log and loses nothing" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 8).Must()
    defer sm.Free()
    io := sm.Io()
    a := sys.arena
    {
        db := Open(a, io, "wal.db").Must()
        db.EnableWal(io, SyncMode.Full).Must()
        db.Exec(io, "CREATE TABLE t(x); INSERT INTO t VALUES (1), (2)").Must()
        sm.FailNext(sim.Op.Write, sim.Fault.NoSpace)
        db.TryClose(io) else e {
            // SQLITE_FULL
            Assert(ErrorCode(e).Must() & 0xFF == 13)
            Assert(Rows(a, io, &db) == 2)
            db.TryClose(io).Must()
            again := OpenReadOnly(a, io, "wal.db").Must()
            Assert(Rows(a, io, &again) == 2)
            again.TryClose(io).Must()
            return
        }
    }
    Assert(false)
}

test "Settings reads back every journal mode and flush level that is in force" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 9).Must()
    defer sm.Free()
    io := sm.Io()
    db := Open(sys.arena, io, "set.db").Must()
    defer db.Close()
    fresh := db.Settings(io).Must()
    Assert(fresh.journal == JournalMode.Delete && fresh.sync == SyncLevel.Full && !fresh.foreign_keys)
    Assert(fresh.application_id == 0 && fresh.user_version == 0)
    db.Exec(
        io,
        "PRAGMA application_id = -2; PRAGMA user_version = 2147483647; PRAGMA foreign_keys = ON",
    ).Must()
    modes := [
        (name: "TRUNCATE", mode: JournalMode.Truncate),
        (name: "PERSIST", mode: JournalMode.Persist),
        (name: "MEMORY", mode: JournalMode.Memory),
        (name: "OFF", mode: JournalMode.Off),
        (name: "WAL", mode: JournalMode.Wal),
        (name: "DELETE", mode: JournalMode.Delete),
    ]
    for m in modes {
        db.Exec(io, sys.arena.Fmt("PRAGMA journal_mode = {name}", (name: m.name)).Must()).Must()
        Assert(db.Settings(io).Must().journal == m.mode)
    }
    levels := [SyncLevel.Off, SyncLevel.Normal, SyncLevel.Full, SyncLevel.Extra]
    for i, level in levels {
        db.Exec(io, sys.arena.Fmt("PRAGMA synchronous = {i}", (i)).Must()).Must()
        got := db.Settings(io).Must()
        Assert(got.sync == level && got.foreign_keys)
        Assert(got.application_id == -2 && got.user_version == 2147483647)
    }
    // A database in memory keeps its own journal mode whatever it is asked.
    mem := Open(sys.arena, io, ":memory:").Must()
    defer mem.Close()
    mem.Exec(io, "PRAGMA journal_mode = WAL").Must()
    Assert(mem.Settings(io).Must().journal == JournalMode.Memory)
}
