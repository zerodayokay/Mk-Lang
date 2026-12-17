// Why: a kept statement is handed to the next caller with the same text, so
// whatever the last holder left in it (bindings, a half-stepped result, a
// strict or plain compile) must not reach that caller, and a schema change
// or a full cache must not make it run stale or wrong code.
//
// What: Db.PrepareCached and Db.PrepareStrictCached hand a statement back
// reset and unbound after a holder that stopped halfway; two holders of one
// text step independently; a statement kept from a plain compile is never
// handed to a strict caller (and a strict refusal is not kept); a kept
// statement sees a schema change; more texts than the cache keeps, and more
// statements out at once than it has entries, all read right; a kept strict
// statement is never recompiled by strict compiles of other texts (more of
// them than the cache keeps); Stmt.ReadRow and Stmt.RowBytes read a whole row,
// and Stmt.StepRow steps to and reads one under one lock,
// its values surviving the next Step.
//
// How: in-memory databases through the kit. The cache keeps 32 statements a
// connection (StmtCacheSlots in std/db/sqlite/stmtcache.mk).

// More texts, and statements out at once, than a connection's cache keeps.
const CacheOverSlots: int = 40
// sqlite3.h primary result code of an authorizer refusal.
const CacheAuthCode: i32 = 23
// The value the added column defaults to.
const CacheAddedDefault: i64 = 9
// The user_version trusted SQL sets after strict compiles.
const CacheTrustedVersion: i64 = 4

// CacheNames creates t(id, name) with ids 1..3 named a, b, c.
CacheNames(sys: &System): Db {
    d := Open(sys.arena, sys.io, ":memory:").Must()
    d.Exec(
        sys.io,
        "CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT); INSERT INTO t VALUES (1, 'a'), (2, 'b'), (3, 'c')",
    ).Must()
    return d
}

test "kit PrepareStrictCached hands a statement back reset and unbound after a holder that stopped halfway" (sys: &System) {
    d := CacheNames(sys)
    defer d.Close()
    q := "SELECT name FROM t WHERE id >= ?1 ORDER BY id"
    var st := d.PrepareStrictCached(sys.arena, sys.io, q).Must()
    st.BindInt(1, 2).Must()
    Assert(st.Step(sys.io).Must())
    Assert(st.Str(0) == "b")
    // Stops with a row still to read and its binding set.
    st.Close()

    var again := d.PrepareStrictCached(sys.arena, sys.io, q).Must()
    // Unbound, ?1 is NULL: no row.
    Assert(!again.Step(sys.io).Must())
    again.Close()

    var third := d.PrepareStrictCached(sys.arena, sys.io, q).Must()
    third.BindInt(1, 1).Must()
    Assert(third.Step(sys.io).Must())
    Assert(third.Str(0) == "a")
    third.Close()
}

test "kit two holders of one cached text step independently" (sys: &System) {
    d := CacheNames(sys)
    defer d.Close()
    q := "SELECT name FROM t ORDER BY id"
    var x := d.PrepareCached(sys.arena, sys.io, q).Must()
    var y := d.PrepareCached(sys.arena, sys.io, q).Must()
    Assert(x.Step(sys.io).Must())
    Assert(x.Str(0) == "a")
    Assert(y.Step(sys.io).Must())
    Assert(y.Str(0) == "a")
    Assert(x.Step(sys.io).Must())
    Assert(x.Str(0) == "b")
    Assert(y.Step(sys.io).Must())
    Assert(y.Str(0) == "b")
    x.Close()
    y.Close()
}

test "kit a plain cached statement is never handed to a strict caller, and a refusal is not kept" (sys: &System) {
    d := CacheNames(sys)
    defer d.Close()
    q := "PRAGMA user_version = 7"
    var plain := d.PrepareCached(sys.arena, sys.io, q).Must()
    _ = plain.Step(sys.io).Must()
    plain.Close()
    for _ in 0..2 {
        st := d.PrepareStrictCached(sys.arena, sys.io, q) else e {
            code := ErrorCode(e) else { 0 }
            Assert(code == CacheAuthCode)
            continue
        }
        st.Close()
        Assert(false)
    }
    for _ in 0..2 {
        st := d.PrepareStrictCached(sys.arena, sys.io, "SELECT 1; SELECT 2") else e {
            Assert(IsMisuse(e))
            continue
        }
        st.Close()
        Assert(false)
    }
    // The plain statement is still kept and still runs.
    var again := d.PrepareCached(sys.arena, sys.io, q).Must()
    _ = again.Step(sys.io).Must()
    again.Close()
    var v := d.PrepareCached(sys.arena, sys.io, "PRAGMA user_version").Must()
    Assert(v.Step(sys.io).Must())
    Assert(v.Int(0) == 7)
    v.Close()
}

test "kit a kept strict statement sees a schema change" (sys: &System) {
    d := CacheNames(sys)
    defer d.Close()
    q := "SELECT * FROM t ORDER BY id"
    var st := d.PrepareStrictCached(sys.arena, sys.io, q).Must()
    Assert(st.Step(sys.io).Must())
    Assert(st.ColumnCount() == 2)
    st.Close()

    d.Exec(sys.io, "ALTER TABLE t ADD COLUMN extra INTEGER DEFAULT 9").Must()
    var after := d.PrepareStrictCached(sys.arena, sys.io, q).Must()
    Assert(after.Step(sys.io).Must())
    Assert(after.ColumnCount() == 3)
    Assert(after.Int(2) == CacheAddedDefault)
    after.Close()

    d.Exec(sys.io, "DROP TABLE t").Must()
    var gone := d.PrepareStrictCached(sys.arena, sys.io, q) else e {
        // Compiled anew: no such table.
        Assert(!IsMisuse(e))
        return
    }
    // Kept from before: the step recompiles and fails.
    var failed := false
    _ = gone.Step(sys.io) else {
        failed = true
        false
    }
    Assert(failed)
    gone.Close()
}

// CacheHold prepares the statement for i and keeps it out while those for i + 1 .. n are prepared and read,
// then reads it: n statements out at once.
CacheHold(d: &Db, sys: &System, i: int, n: int) {
    if i == n {
        return
    }
    q := sys.arena.Fmt("SELECT {i} * 2", (i)).Must()
    var st := d.PrepareCached(sys.arena, sys.io, q).Must()
    CacheHold(d, sys, i + 1, n)
    Assert(st.Step(sys.io).Must())
    Assert(st.Int(0) == i64(i * 2))
    st.Close()
}

test "kit more texts than the cache keeps, and more statements out than it has entries, all read right" (sys: &System) {
    d := Open(sys.arena, sys.io, ":memory:").Must()
    defer d.Close()
    for round in 0..2 {
        for i in 0..CacheOverSlots {
            q := sys.arena.Fmt("SELECT {i} + {r}", (i, r: round)).Must()
            var st := d.PrepareCached(sys.arena, sys.io, q).Must()
            Assert(st.Step(sys.io).Must())
            Assert(st.Int(0) == i64(i + round))
            st.Close()
        }
    }
    CacheHold(&d, sys, 0, CacheOverSlots)
}

// CacheStrictOther compiles and runs a strict text of its own for round i: a cache miss, so a strict compile.
CacheStrictOther(d: &Db, sys: &System, i: int) {
    q := sys.arena.Fmt("SELECT id + {i} FROM t WHERE id = 1", (i)).Must()
    var st := d.PrepareStrictCached(sys.arena, sys.io, q).Must()
    Assert(st.Step(sys.io).Must())
    Assert(st.Int(0) == i64(i + 1))
    st.Close()
    var once := d.PrepareStrict(sys.arena, sys.io, q).Must()
    once.Close()
}

test "kit a kept strict statement is not recompiled by strict compiles of other texts" (sys: &System) {
    d := CacheNames(sys)
    defer d.Close()
    q := "SELECT name FROM t WHERE id = ?1"
    for i in 0..CacheOverSlots {
        CacheStrictOther(&d, sys, i)
        var st := d.PrepareStrictCached(sys.arena, sys.io, q).Must()
        st.BindInt(1, 2).Must()
        Assert(st.Step(sys.io).Must())
        Assert(st.Str(0) == "b")
        // Compiled once, at the first round; never expired since.
        Assert(st.Recompiles() == 0)
        st.Close()
    }
    // Trusted SQL on the same connection still runs what a strict compile refuses.
    d.Exec(sys.io, "BEGIN; PRAGMA user_version = 4; COMMIT").Must()
    var v := d.PrepareCached(sys.arena, sys.io, "PRAGMA user_version").Must()
    Assert(v.Step(sys.io).Must())
    Assert(v.Int(0) == CacheTrustedVersion)
    v.Close()
    // And the next strict compile is checked again.
    Assert((StrictCode(&d, sys, "PRAGMA user_version = 5") & SqlitePrimaryMask) == SqliteAuthCode)
}

test "kit Stmt.ReadRow and Stmt.RowBytes read a whole row that outlives the next Step" (sys: &System) {
    d := Open(sys.arena, sys.io, ":memory:").Must()
    defer d.Close()
    d.Exec(
        sys.io,
        "CREATE TABLE r(i, f, t, b, n); INSERT INTO r VALUES (42, 1.5, 'hello', X'0102', NULL), (7, 0.25, CAST(X'FF' AS TEXT), X'', NULL)",
    ).Must()
    var st := d.PrepareCached(
        sys.arena,
        sys.io,
        "SELECT i, f, t, b, n FROM r ORDER BY rowid",
    ).Must()
    Assert(st.Step(sys.io).Must())
    // 'hello' and two blob bytes.
    Assert(st.RowBytes() == 7)
    first := st.ReadRow(sys.arena).Must()
    Assert(first.Len() == 5)
    Assert(st.Step(sys.io).Must())
    second := st.ReadRow(sys.arena).Must()
    st.Close()

    Assert(CacheIntIs(&first[0], 42))
    Assert(CacheFloatIs(&first[1], 1.5))
    Assert(CacheTextIs(&first[2], "hello"))
    var two: [2]u8 = [1, 2]
    Assert(CacheBlobIs(&first[3], two[..]))
    Assert(CacheIsNull(&first[4]))
    // Text that is not UTF-8 reads as "", as Str gives it.
    Assert(CacheTextIs(&second[2], ""))
    Assert(CacheIntIs(&second[0], 7))
}

test "kit Stmt.StepRow steps and reads each row under one lock, stops at a row past its bound and ends with Done" (sys: &System) {
    d := Open(sys.arena, sys.io, ":memory:").Must()
    defer d.Close()
    d.Exec(
        sys.io,
        "CREATE TABLE r(i, t); INSERT INTO r VALUES (1, 'ab'), (2, 'abcdef'), (3, NULL)",
    ).Must()
    var st := d.PrepareCached(sys.arena, sys.io, "SELECT i, t FROM r ORDER BY i").Must()
    // A row read whole: its columns and its text bytes.
    first := st.StepRow(sys.io, sys.arena, 4).Must()
    var ok := match first {
        RowStep.Row(
            cols: c,
            bytes: n,
        ) { n == 2 && c.Len() == 2 && CacheIntIs(&c[0], 1) && CacheTextIs(&c[1], "ab") }
        _ { false }
    }
    Assert(ok)
    // Six text bytes pass a bound of 4: nothing read, and the row is still current.
    second := st.StepRow(sys.io, sys.arena, 4).Must()
    ok = match second {
        RowStep.TooLarge(bytes: n) { n == 6 }
        _ { false }
    }
    Assert(ok && st.Int(0) == 2 && st.RowBytes() == 6)
    third := st.StepRow(sys.io, sys.arena, 4).Must()
    ok = match third {
        RowStep.Row(cols: c, bytes: n) { n == 0 && CacheIntIs(&c[0], 3) && CacheIsNull(&c[1]) }
        _ { false }
    }
    Assert(ok)
    done := st.StepRow(sys.io, sys.arena, 4).Must()
    ok = match done {
        RowStep.Done { true }
        _ { false }
    }
    Assert(ok)
    st.Close()
}

// CacheIntIs, CacheFloatIs, CacheTextIs and CacheBlobIs: whether v is that kind holding want.
CacheIntIs(v: &ColumnValue, want: i64): bool {
    return match v {
        ColumnValue.Int(v: n) { *n == want }
        _ { false }
    }
}

CacheFloatIs(v: &ColumnValue, want: f64): bool {
    return match v {
        ColumnValue.Float(v: f) { *f == want }
        _ { false }
    }
}

CacheTextIs(v: &ColumnValue, want: str): bool {
    return match v {
        ColumnValue.Text(v: t) { *t == want }
        _ { false }
    }
}

CacheBlobIs(v: &ColumnValue, want: []u8): bool {
    return match v {
        ColumnValue.Blob(v: b) { CacheSameBytes(*b, want) }
        _ { false }
    }
}

// CacheIsNull is whether v is Null.
CacheIsNull(v: &ColumnValue): bool {
    return match v {
        ColumnValue.Null { true }
        _ { false }
    }
}

CacheSameBytes(x: []u8, y: []u8): bool {
    if x.Len() != y.Len() {
        return false
    }
    for i in 0..x.Len() {
        if x[i] != y[i] {
            return false
        }
    }
    return true
}
