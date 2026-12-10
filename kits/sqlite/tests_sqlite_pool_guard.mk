// Why: a WalPool reader that SQL could turn writable (PRAGMA query_only=OFF)
// wrote through what the program held as a read connection, and a writer
// released with a transaction still open handed that transaction to its next
// holder, whose writes then committed or rolled back with it.
//
// What: a pooled reader refuses a write even after PRAGMA query_only=OFF, and
// a writer released after BEGIN comes back in autocommit mode with the
// uncommitted row gone.
//
// How: a file-backed WalPool through the kit's existing entry points only
// (Open, Exec, Writer, Reader, Release).

import std.fs

const GuardSeedRows: i64 = 3
const GuardRandomBytes: int = 8
const GuardBitsPerByte: u64 = 8

// GuardPath is a fresh database file name starting with stem.
GuardPath(sys: &System, stem: str): str from sys {
    var rnd: [GuardRandomBytes]u8 = [0; GuardRandomBytes]
    sys.io.Random(mut rnd).Must()
    var tag: u64 = 0
    for b in rnd {
        tag = (tag << GuardBitsPerByte) | u64(b)
    }
    return sys.arena.Fmt("{s}_{t}.db", (s: stem, t: tag)).Must()
}

RemoveGuardFiles(sys: &System, path: str) {
    fs.Remove(sys.io, path) else {}
    fs.Remove(sys.io, sys.arena.Fmt("{p}-wal", (p: path)).Must()) else {}
    fs.Remove(sys.io, sys.arena.Fmt("{p}-shm", (p: path)).Must()) else {}
}

CountRows(pool: &WalPool, sys: &System): i64 {
    rc := pool.Reader(sys.io).Must()
    defer rc.Release()
    var q := rc.Db().Prepare(sys.arena, sys.io, "SELECT count(*) FROM t").Must()
    defer q.Close()
    Assert(q.Step(sys.io).Must())
    return q.Int(0)
}

test "kit WalPool reader refuses writes even after PRAGMA query_only=OFF" (sys: &System) {
    path := GuardPath(sys, "kit_guard_reader")
    RemoveGuardFiles(sys, path)
    defer RemoveGuardFiles(sys, path)
    var opts := DefaultWalOptions
    opts.readers = 1
    pool := OpenWalPool(sys.heap, sys.arena, sys.io, path, &opts).Must()
    defer pool.Close()
    w := pool.Writer(sys.io).Must()
    w.Db().Exec(sys.io, "CREATE TABLE t(id INTEGER PRIMARY KEY); INSERT INTO t DEFAULT VALUES; INSERT INTO t DEFAULT VALUES; INSERT INTO t DEFAULT VALUES;").Must()
    w.Release()

    r := pool.Reader(sys.io).Must()
    r.Db().Exec(sys.io, "PRAGMA query_only=OFF").Must()
    var wrote := true
    r.Db().Exec(sys.io, "INSERT INTO t DEFAULT VALUES") else {
        wrote = false
    }
    r.Release()
    Assert(!wrote)
    Assert(CountRows(&pool, sys) == GuardSeedRows)
}

test "kit WalPool writer released inside a transaction comes back in autocommit mode with the write rolled back" (sys: &System) {
    path := GuardPath(sys, "kit_guard_txn")
    RemoveGuardFiles(sys, path)
    defer RemoveGuardFiles(sys, path)
    var opts := DefaultWalOptions
    opts.readers = 1
    pool := OpenWalPool(sys.heap, sys.arena, sys.io, path, &opts).Must()
    defer pool.Close()
    w := pool.Writer(sys.io).Must()
    w.Db().Exec(sys.io, "CREATE TABLE t(id INTEGER PRIMARY KEY); INSERT INTO t DEFAULT VALUES; INSERT INTO t DEFAULT VALUES; INSERT INTO t DEFAULT VALUES;").Must()
    w.Release()

    // The holder begins, writes, and gives the writer back without COMMIT or ROLLBACK.
    a := pool.Writer(sys.io).Must()
    a.Db().Exec(sys.io, "BEGIN IMMEDIATE; INSERT INTO t DEFAULT VALUES;").Must()
    a.Release()

    // The next holder is in autocommit mode: its own BEGIN works and its write commits alone.
    b := pool.Writer(sys.io).Must()
    var began := true
    b.Db().Exec(sys.io, "BEGIN") else {
        began = false
    }
    if began {
        b.Db().Exec(sys.io, "INSERT INTO t DEFAULT VALUES; COMMIT;").Must()
    }
    b.Release()
    Assert(began)
    Assert(CountRows(&pool, sys) == GuardSeedRows + 1)
}
