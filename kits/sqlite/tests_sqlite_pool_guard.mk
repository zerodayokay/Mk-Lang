// Why: a WalPool reader that SQL could turn writable (PRAGMA query_only=OFF)
// wrote through what the program held as a read connection, and a writer
// released with a transaction still open handed that transaction to its next
// holder, whose writes then committed or rolled back with it.
//
// What: a pooled reader refuses a write even after PRAGMA query_only=OFF, and
// a writer released after BEGIN comes back in autocommit mode with the
// uncommitted row gone. Also: a reader's view of the database's size follows
// the file as checkpoints grow it and VACUUM shrinks it, and a second
// connection's does across commits and rollbacks in each rollback-journal
// mode (the VFS caches file sizes, vfssize.mk).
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
    w.Db().Exec(
        sys.io,
        "CREATE TABLE t(id INTEGER PRIMARY KEY); INSERT INTO t DEFAULT VALUES; INSERT INTO t DEFAULT VALUES; INSERT INTO t DEFAULT VALUES;",
    ).Must()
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
    w.Db().Exec(
        sys.io,
        "CREATE TABLE t(id INTEGER PRIMARY KEY); INSERT INTO t DEFAULT VALUES; INSERT INTO t DEFAULT VALUES; INSERT INTO t DEFAULT VALUES;",
    ).Must()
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

// Rows the size test adds, each with a blob of SizePadBytes, and the rows it keeps.
const SizeGrowRows: i64 = 400
const SizePadBytes: int = 1024
const SizeSeedRows: i64 = 10

// ReaderDbBytes is the database's size as a reader sees it: PRAGMA page_count times page_size.
ReaderDbBytes(pool: &WalPool, sys: &System): i64 {
    rc := pool.Reader(sys.io).Must()
    defer rc.Release()
    var q := rc.Db().Prepare(
        sys.arena,
        sys.io,
        "SELECT page_count * page_size FROM pragma_page_count(), pragma_page_size()",
    ).Must()
    defer q.Close()
    Assert(q.Step(sys.io).Must())
    return q.Int(0)
}

// CheckpointEmpty checkpoints every WAL frame into the database file and truncates the WAL, so a reader takes
// the database's size from the file.
CheckpointEmpty(pool: &WalPool, sys: &System) {
    w := pool.Writer(sys.io).Must()
    w.Db().Exec(sys.io, "PRAGMA wal_checkpoint(TRUNCATE)").Must()
    w.Release()
}

test "kit WalPool readers see the database file grow and shrink through checkpoints (the VFS's cached size follows)" (sys: &System) {
    path := GuardPath(sys, "kit_guard_size")
    RemoveGuardFiles(sys, path)
    defer RemoveGuardFiles(sys, path)
    var opts := DefaultWalOptions
    opts.readers = 1
    pool := OpenWalPool(sys.heap, sys.arena, sys.io, path, &opts).Must()
    defer pool.Close()
    w := pool.Writer(sys.io).Must()
    w.Db().Exec(sys.io, "CREATE TABLE t(id INTEGER PRIMARY KEY, pad BLOB)").Must()
    w.Db().Exec(
        sys.io,
        sys.arena.Fmt(
            "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < {k}) INSERT INTO t(pad) SELECT zeroblob({b}) FROM n",
            (k: SizeSeedRows, b: SizePadBytes),
        ).Must(),
    ).Must()
    w.Release()
    CheckpointEmpty(&pool, sys)
    Assert(CountRows(&pool, sys) == SizeSeedRows)
    small := ReaderDbBytes(&pool, sys)
    Assert(small == fs.Stat(sys.io, path).Must().size)

    // The checkpoint writes the new pages past the old end of the file.
    w2 := pool.Writer(sys.io).Must()
    w2.Db().Exec(
        sys.io,
        sys.arena.Fmt(
            "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < {k}) INSERT INTO t(pad) SELECT zeroblob({b}) FROM n",
            (k: SizeGrowRows, b: SizePadBytes),
        ).Must(),
    ).Must()
    w2.Release()
    CheckpointEmpty(&pool, sys)
    Assert(CountRows(&pool, sys) == SizeSeedRows + SizeGrowRows)
    big := ReaderDbBytes(&pool, sys)
    Assert(big > small)
    Assert(big == fs.Stat(sys.io, path).Must().size)

    // VACUUM rewrites the database smaller; the checkpoint truncates the file.
    w3 := pool.Writer(sys.io).Must()
    w3.Db().Exec(
        sys.io,
        sys.arena.Fmt("DELETE FROM t WHERE id > {k}", (k: SizeSeedRows)).Must(),
    ).Must()
    w3.Db().Exec(sys.io, "VACUUM").Must()
    w3.Release()
    CheckpointEmpty(&pool, sys)
    Assert(CountRows(&pool, sys) == SizeSeedRows)
    shrunk := ReaderDbBytes(&pool, sys)
    Assert(shrunk < big)
    Assert(shrunk == fs.Stat(sys.io, path).Must().size)
}

// Rows each rollback-journal round commits, then adds and rolls back.
const JournalRows: i64 = 300
// journal_mode values a rollback-journal round runs under: the journal deleted, truncated or kept after each commit.
const JournalModes: [3]str = ["DELETE", "TRUNCATE", "PERSIST"]

// FileDbBytes is the database's size as a connection sees it: page_count times page_size.
FileDbBytes(d: &Db, sys: &System): i64 {
    var q := d.Prepare(
        sys.arena,
        sys.io,
        "SELECT page_count * page_size FROM pragma_page_count(), pragma_page_size()",
    ).Must()
    defer q.Close()
    Assert(q.Step(sys.io).Must())
    return q.Int(0)
}

// FileCount is SELECT count(*) FROM t on d.
FileCount(d: &Db, sys: &System): i64 {
    var q := d.Prepare(sys.arena, sys.io, "SELECT count(*) FROM t").Must()
    defer q.Close()
    Assert(q.Step(sys.io).Must())
    return q.Int(0)
}

test "kit rollback journals: commits, rollbacks and a second connection see the right sizes in every journal mode" (sys: &System) {
    for mode in JournalModes {
        path := GuardPath(sys, "kit_guard_journal")
        RemoveGuardFiles(sys, path)
        fs.Remove(sys.io, sys.arena.Fmt("{p}-journal", (p: path)).Must()) else {}
        a := Open(sys.arena, sys.io, path).Must()
        b := Open(sys.arena, sys.io, path).Must()
        a.Exec(
            sys.io,
            sys.arena.Fmt(
                "PRAGMA journal_mode={m}; CREATE TABLE t(id INTEGER PRIMARY KEY, pad BLOB)",
                (m: mode),
            ).Must(),
        ).Must()
        fill := sys.arena.Fmt(
            "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < {k}) INSERT INTO t(pad) SELECT zeroblob({b}) FROM n",
            (k: JournalRows, b: SizePadBytes),
        ).Must()
        for round in 0..2 {
            // Committed: the journal is written, then deleted, truncated or kept.
            a.Exec(sys.io, fill).Must()
            want := JournalRows * i64(round + 1)
            Assert(FileCount(&b, sys) == want)
            Assert(FileDbBytes(&b, sys) == fs.Stat(sys.io, path).Must().size)
            // Rolled back: the journal is read back over the pages the transaction grew, and the file shrinks.
            a.Exec(sys.io, "BEGIN").Must()
            a.Exec(sys.io, fill).Must()
            a.Exec(sys.io, "ROLLBACK").Must()
            Assert(FileCount(&a, sys) == want)
            Assert(FileCount(&b, sys) == want)
            Assert(FileDbBytes(&b, sys) == fs.Stat(sys.io, path).Must().size)
        }
        b.Close()
        a.Close()
        RemoveGuardFiles(sys, path)
        fs.Remove(sys.io, sys.arena.Fmt("{p}-journal", (p: path)).Must()) else {}
    }
}

// Offset of the database header's version-valid-for number: when it differs from the change counter (offset 24),
// SQLite takes the page count from the file's size, not the header (as it does for a legacy file).
const HeaderValidForOffset: i64 = 92
// Bytes no change counter in these tests reaches.
const HeaderUntrusted: u8 = 0xFF
const HeaderValidForBytes: int = 4

// UntrustHeaderSize makes path's header stop vouching for its page count, writing around the VFS (the size does
// not change), so a connection's next read transaction takes the page count from the VFS's file size.
UntrustHeaderSize(sys: &System, path: str) {
    var f := fs.OpenWith(sys.io, path, fs.ReadWrite).Must()
    var b: [HeaderValidForBytes]u8 = [HeaderUntrusted; HeaderValidForBytes]
    Assert(f.WriteAt(sys.io, HeaderValidForOffset, &b).Must() == HeaderValidForBytes)
    f.Close(sys.io).Must()
}

test "kit a second connection sees VACUUM shrink the file when only the file size tells it (the VFS's cached size follows a truncate)" (sys: &System) {
    path := GuardPath(sys, "kit_guard_trunc")
    RemoveGuardFiles(sys, path)
    fs.Remove(sys.io, sys.arena.Fmt("{p}-journal", (p: path)).Must()) else {}
    a := Open(sys.arena, sys.io, path).Must()
    b := Open(sys.arena, sys.io, path).Must()
    a.Exec(
        sys.io,
        "PRAGMA journal_mode=DELETE; CREATE TABLE t(id INTEGER PRIMARY KEY, pad BLOB)",
    ).Must()
    a.Exec(
        sys.io,
        sys.arena.Fmt(
            "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < {k}) INSERT INTO t(pad) SELECT zeroblob({b}) FROM n",
            (k: JournalRows, b: SizePadBytes),
        ).Must(),
    ).Must()
    // b reads, and the VFS keeps, the grown size.
    grown := fs.Stat(sys.io, path).Must().size
    Assert(FileDbBytes(&b, sys) == grown)
    a.Exec(sys.io, "DELETE FROM t").Must()
    a.Exec(sys.io, "VACUUM").Must()
    shrunk := fs.Stat(sys.io, path).Must().size
    Assert(shrunk < grown)
    UntrustHeaderSize(sys, path)
    Assert(FileDbBytes(&b, sys) == shrunk)
    b.Close()
    a.Close()
    RemoveGuardFiles(sys, path)
    fs.Remove(sys.io, sys.arena.Fmt("{p}-journal", (p: path)).Must()) else {}
}
