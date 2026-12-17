// Why: verify the sqlite kit works end-to-end across single connections,
// multi-reader concurrent WAL pools, full value types/metadata, and
// deterministic std.sim virtual disk crash recovery.
//
// What: unit tests for kits/sqlite (Open, WalPool/OpenWalPool, value types,
// metadata, transactions, and std.sim ACID power-loss recovery).
//
// How: runs against the kit's SQLITE_THREADSAFE=2 amalgamation with zero unsafe
// blocks in test or kit code, using borrowed-array-to-slice coercion cleanly.

import std.atomic
import std.fs
import std.sim

const KitWrites: i64 = 120
const KitReaders: int = 4
const KitReadsPerWorker: int = 120

KitWalWriter(pool: &WalPool, heap: &Heap, io: Io, errs: &atomic.AtomicInt) {
    var arena := Arena.New(heap) else {
        _ = errs.Add(1)
        return
    }
    defer arena.Free()
    var i: i64 = 1
    for i <= KitWrites {
        arena.Reset()
        conn := pool.Writer(io) else {
            _ = errs.Add(1)
            return
        }
        d := conn.Db()
        d.BeginImmediate(io) else {
            conn.Release()
            _ = errs.Add(1)
            return
        }
        var ins := d.Prepare(&arena, io, "INSERT INTO items(id, val) VALUES (?1, ?2)") else {
            d.Rollback(io) else {}
            conn.Release()
            _ = errs.Add(1)
            return
        }
        ins.BindInt(1, i) else {
            ins.Close()
            d.Rollback(io) else {}
            conn.Release()
            _ = errs.Add(1)
            return
        }
        ins.BindInt(2, i) else {
            ins.Close()
            d.Rollback(io) else {}
            conn.Release()
            _ = errs.Add(1)
            return
        }
        _ = ins.Step(io) else {
            ins.Close()
            d.Rollback(io) else {}
            conn.Release()
            _ = errs.Add(1)
            return
        }
        ins.Close()
        d.Commit(io) else {
            d.Rollback(io) else {}
            conn.Release()
            _ = errs.Add(1)
            return
        }
        conn.Release()
        i += 1
    }
}

KitWalReader(
    pool: &WalPool,
    heap: &Heap,
    io: Io,
    reads: &atomic.AtomicInt,
    errs: &atomic.AtomicInt,
) {
    var arena := Arena.New(heap) else {
        _ = errs.Add(1)
        return
    }
    defer arena.Free()
    var prev: i64 = 0
    for _ in 0..KitReadsPerWorker {
        arena.Reset()
        conn := pool.Reader(io) else {
            _ = errs.Add(1)
            return
        }
        var st := conn.Db().Prepare(
            &arena,
            io,
            "SELECT count(*), coalesce(sum(val), 0) FROM items",
        ) else {
            conn.Release()
            _ = errs.Add(1)
            return
        }
        ok := st.Step(io) else {
            st.Close()
            conn.Release()
            _ = errs.Add(1)
            return
        }
        if !ok {
            st.Close()
            conn.Release()
            _ = errs.Add(1)
            return
        }
        cnt := st.Int(0)
        sum := st.Int(1)
        st.Close()
        conn.Release()
        if cnt < prev || sum != cnt * (cnt + 1) / 2 {
            _ = errs.Add(1)
            return
        }
        prev = cnt
        _ = reads.Add(1)
        if cnt < KitWrites {
            io.Yield() else {}
        }
    }
}

WriteSimAndCutPower(a: &Arena, sm: mut sim.Sim): Error!Io {
    io := sm.Io()
    d := try Open(a, io, "kit_sim.db")
    defer d.Close()
    try d.EnableWal(io, SyncMode.Full)
    try d.Exec(io, "CREATE TABLE ledger(id INTEGER PRIMARY KEY, amt INTEGER NOT NULL)")
    for i in 1..16 {
        try d.BeginImmediate(io)
        var st := try d.Prepare(a, io, "INSERT INTO ledger(id, amt) VALUES (?1, ?2)")
        defer st.Close()
        try st.BindInt(1, i64(i))
        try st.BindInt(2, i64(i * 10))
        _ = try st.Step(io)
        try d.Commit(io)
    }
    try d.BeginImmediate(io)
    try d.Exec(io, "INSERT INTO ledger(id, amt) VALUES (999, 99999)")
    return sm.Restart()
}

test "kit Open supports all value types, metadata, transactions, and error matching" (sys: &System) {
    d := Open(sys.arena, sys.io, ":memory:").Must()
    defer d.Close()
    d.Exec(
        sys.io,
        "CREATE TABLE t(id INTEGER PRIMARY KEY, n ANY, i INTEGER, f REAL, s TEXT UNIQUE, b BLOB)",
    ).Must()

    var ins := d.Prepare(
        sys.arena,
        sys.io,
        "INSERT INTO t(n, i, f, s, b) VALUES (?1, ?2, ?3, ?4, ?5)",
    ).Must()
    defer ins.Close()
    ins.BindNull(1).Must()
    ins.BindInt(2, 42).Must()
    ins.BindFloat(3, 2.5).Must()
    ins.BindText(4, "hello").Must()
    payload: [4]u8 = [0x00, 0x7F, 0xFF, 0x42]
    ins.BindBlob(5, &payload).Must()
    Assert(!ins.Step(sys.io).Must())
    Assert(d.LastInsertRowId() == 1)
    Assert(d.Changes() == 1)

    // Duplicate UNIQUE text must report extended SQLITE_CONSTRAINT_UNIQUE (2067).
    ins.Reset()
    var unique_err := false
    _ = ins.Step(sys.io) else e {
        unique_err = if code := ErrorCode(e) { code == 2067 } else { false }
    }
    Assert(unique_err)

    var q := d.Prepare(sys.arena, sys.io, "SELECT n, i, f, s, b FROM t").Must()
    defer q.Close()
    Assert(q.ColumnCount() == 5)
    Assert(q.ColumnName(3) == "s")
    Assert(q.Step(sys.io).Must())
    Assert(q.IsNull(0))
    Assert(q.ColumnType(1) == ValueKind.Int && q.Int(1) == 42)
    Assert(q.ColumnType(2) == ValueKind.Float && q.Float(2) == 2.5)
    Assert(q.ColumnType(3) == ValueKind.Text && q.Str(3) == "hello")
    got_blob := q.Blob(4)
    Assert(q.ColumnType(4) == ValueKind.Blob && got_blob.Len() == 4 && got_blob[0] == 0x00 && got_blob[3] == 0x42)
}

test "kit WalPool runs 1 writer and 4 concurrent readers in WAL mode" (sys: &System) {
    var rnd: [8]u8 = [0; 8]
    sys.io.Random(mut rnd).Must()
    var tag: u64 = 0
    for b in rnd {
        tag = (tag << 8) | u64(b)
    }
    path := sys.arena.Fmt("kit_wal_test_{t}.db", (t: tag)).Must()
    wal_path := sys.arena.Fmt("kit_wal_test_{t}.db-wal", (t: tag)).Must()
    fs.Remove(sys.io, path) else {}
    fs.Remove(sys.io, wal_path) else {}
    defer {
        fs.Remove(sys.io, path) else {}
        fs.Remove(sys.io, wal_path) else {}
    }

    var opts := DefaultWalOptions
    opts.readers = KitReaders
    opts.sync = SyncMode.Normal
    pool := OpenWalPool(sys.heap, sys.arena, sys.io, path, &opts).Must()
    defer pool.Close()

    w := pool.Writer(sys.io).Must()
    w.Db().Exec(sys.io, "CREATE TABLE items(id INTEGER PRIMARY KEY, val INTEGER NOT NULL)").Must()
    w.Release()

    errs := atomic.AtomicInt.New(0)
    reads := atomic.AtomicInt.New(0)
    scope s := sys.io.Scope() {
        s.go KitWalWriter(&pool, sys.heap, sys.io, &errs)
        for _ in 0..KitReaders {
            s.go KitWalReader(&pool, sys.heap, sys.io, &reads, &errs)
        }
    }
    Assert(errs.Load() == 0)
    Assert(reads.Load() == i64(KitReaders * KitReadsPerWorker))

    rc := pool.Reader(sys.io).Must()
    defer rc.Release()
    var q := rc.Db().Prepare(sys.arena, sys.io, "SELECT count(*), sum(val) FROM items").Must()
    defer q.Close()
    Assert(q.Step(sys.io).Must())
    Assert(q.Int(0) == KitWrites)
    Assert(q.Int(1) == KitWrites * (KitWrites + 1) / 2)
}

test "kit std.sim virtual VFS preserves ACID durability across simulated power loss" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 2026).Must()
    defer sm.Free()
    io2 := WriteSimAndCutPower(sys.arena, mut sm).Must()

    re := Open(sys.arena, io2, "kit_sim.db").Must()
    defer re.Close()
    var ic := re.Prepare(sys.arena, io2, "PRAGMA integrity_check").Must()
    defer ic.Close()
    Assert(ic.Step(io2).Must())
    Assert(ic.Str(0) == "ok")

    var q := re.Prepare(sys.arena, io2, "SELECT count(*), sum(amt) FROM ledger").Must()
    defer q.Close()
    Assert(q.Step(io2).Must())
    Assert(q.Int(0) == 15)
    Assert(q.Int(1) == 1200)
}

test "kit SQLite includes FTS5 virtual tables with MATCH and bm25 ranking" (sys: &System) {
    d := Open(sys.arena, sys.io, ":memory:").Must()
    defer d.Close()
    d.Exec(sys.io, "CREATE VIRTUAL TABLE docs USING fts5(title, body)").Must()
    d.Exec(
        sys.io,
        "INSERT INTO docs(title, body) VALUES ('Velox Guide', 'Durable job queues and typed routes')",
    ).Must()
    d.Exec(
        sys.io,
        "INSERT INTO docs(title, body) VALUES ('Database Notes', 'SQLite FTS5 full text search')",
    ).Must()
    d.Exec(sys.io, "INSERT INTO docs(title, body) VALUES ('Other', 'Unrelated entry')").Must()

    var q := d.Prepare(
        sys.arena,
        sys.io,
        "SELECT title, bm25(docs) FROM docs WHERE docs MATCH ?1 ORDER BY bm25(docs)",
    ).Must()
    defer q.Close()
    q.BindText(1, "fts5 OR queues").Must()
    var count := 0
    var saw_fts := false
    var saw_velox := false
    for q.Step(sys.io).Must() {
        t := q.Str(0)
        if t == "Database Notes" {
            saw_fts = true
        }
        if t == "Velox Guide" {
            saw_velox = true
        }
        count += 1
    }
    Assert(count == 2 && saw_fts && saw_velox)
}
