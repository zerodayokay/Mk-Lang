// Why: the same financial report should read consistently across drivers.
// What: a typed ledger row and projections from three distinct sources.
// How: check required and nullable fields, preserve exact integer amounts,
// copy one report across a reset and test a real SQLite statement offline.

import sql
import pg
import mssql
import sqlite

struct Posting {
    export id: str
    export cents: i64
    export note: ?str
    export active: bool
    export data: []u8
    export ratio: ?f64
    export qty: int
}

gen sql.Row(Posting)
gen sql.SQLiteRow(Posting, sqlite.Stmt, sqlite.ColumnValue)
gen sql.PgRow(Posting, pg.Row, pg.Error)
gen sql.MssqlRow(Posting, mssql.Row, mssql.Error)

Check(p: &Posting) {
    Assert(p.id == "inv'7" && p.cents == -1299 && p.active)
    Assert(p.note.IsNone() && p.data.Len() == 2 && p.data[0] == 0 && p.data[1] == 252)
    Assert(p.ratio.Must() == 1.25 && p.qty == 2)
}

test "SQL adapters read a bounded SQLite row and copy it past reset" (sys: &System) {
    a := sys.arena
    io := sys.io
    db := try sqlite.Open(a, io, ":memory:")
    defer db.Close()
    query := "SELECT ?1 AS id, ?2 AS cents, NULL AS note, 1 AS active, x'00FC' AS data, 1.25 AS ratio, 2 AS qty"
    var stmt := try db.PrepareStrict(a, io, query)
    defer stmt.Close()
    try stmt.BindText(1, "inv'7")
    try stmt.BindInt(2, -1299)
    var tmp := try Arena.New(sys.heap)
    defer tmp.Free()
    match try stmt.StepRow(io, &tmp, 7) {
        .Row(cols, bytes) {
            Assert(bytes == 7)
            p := try Posting.FromSQLite(&stmt, cols)
            Check(&p)
            saved := try p.CopyRow(a)
            tmp.Reset()
            stmt.Reset()
            Check(&saved)
        }
        _ { Assert(false) }
    }
}

struct Applied {
    export seq: i64
    export label: str
    export digest: []u8
}

gen sql.PgRow(Applied, pg.Row, pg.Error)
gen sql.MssqlRow(Applied, mssql.Row, mssql.Error)
gen sql.SQLiteRow(Applied, sqlite.Stmt, sqlite.ColumnValue)

Verify(change: sql.Migration, entry: Applied): sql.Conflict!void {
    Assert(entry.digest.Len() == 32)
    var digest: [32]u8 = [0; 32]
    (mut digest[..]).CopyFrom(entry.digest)
    stored := sql.Stamp(version: entry.seq, name: entry.label, digest)
    Assert((try sql.Pending(&[change], &[stored])).Len() == 0)
    var edited := stored
    edited.digest[0] ^= 1
    match sql.Pending(&[change], &[edited]) {
        ok(_) { Assert(false) }
        err(e) { match e { sql.Conflict(reason, index) {
            Assert(reason == sql.Drift.Digest && index == 0)
        } } }
    }
}

test "SQL adapters reject a SQLite column mismatch, invalid flag and absent value" (sys: &System) {
    a := sys.arena
    io := sys.io
    db := try sqlite.Open(a, io, ":memory:")
    defer db.Close()
    queries := [
        "SELECT 'x' AS name, -1299 AS cents, NULL AS note, 1 AS active, x'00FC' AS data, 1.25 AS ratio, 2 AS qty",
        "SELECT 'x' AS id, -1299 AS cents, NULL AS note, 2 AS active, x'00FC' AS data, 1.25 AS ratio, 2 AS qty",
        "SELECT NULL AS id, -1299 AS cents, NULL AS note, 1 AS active, x'00FC' AS data, 1.25 AS ratio, 2 AS qty",
        "SELECT 'x' AS id, -1299 AS cents",
    ]
    want := [sql.Problem.Name, sql.Problem.Type, sql.Problem.Null, sql.Problem.Width]
    cols := [0, 3, 0, 2]
    for i, query in &queries {
        var stmt := try db.PrepareStrict(a, io, *query)
        defer stmt.Close()
        Assert(try stmt.Step(io))
        values := try stmt.ReadRow(a)
        match Posting.FromSQLite(&stmt, values) {
            ok(_) { Assert(false) }
            err(e) { match e { sql.Mismatch(problem, column) {
                Assert(problem == want[i] && column == cols[i])
            } } }
        }
    }
}
