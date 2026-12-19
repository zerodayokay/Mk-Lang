// Why: opening a register must never accept a partial upgrade. A result
// must stay bounded, and an interrupted reader must be reusable.
// What: migrations, FTS5 backfill, rollback, cancellation and restart.
// How: exercise real SQLite on a simulated disk and cut power before a
// transaction commits. Check the visible rows after reopening.

import sqlite
import sql

Rows(a: &Arena, io: Io, db: &sqlite.Db, query: str): sqlite.Error!i64 {
    var q := try db.PrepareStrict(a, io, query)
    defer q.Close()
    Assert(try q.Step(io))
    return q.Int(0)
}

Report(a: &Arena, io: Io, db: &sqlite.Db, query: str): Error!str from a {
    var text := Text.New(a)
    {
        var out := text.Writer()
        _ = try Find(a, io, db, query, mut out)
    }
    return text.Done()
}

test "SQLite offline backfill, bound data and an interrupted upgrade" (sys: &System) {
    a := sys.arena
    io := sys.io
    db := try sqlite.Open(a, io, ":memory:")
    defer db.Close()
    Assert((try MigrateSQLite(a, io, &db, Plan[..1])) == 1)
    try Add(a, io, &db, "T-17", -480, "train ticket")
    try db.BeginImmediate(io)
    match MigrateSQLite(a, io, &db, &Plan) {
        ok(_) { Assert(false) }
        err(e) { match e {
            sql.InTransaction { Assert(!db.IsAutocommit()) }
            _ { Assert(false) }
        } }
    }
    try db.Rollback(io)
    bad := ["CREATE TABLE partial(x)", "COMMIT"]
    broken := [Plan[0], sql.Migration(version: 2, name: "search", statements: &bad)]
    match MigrateSQLite(a, io, &db, &broken) {
        ok(_) { Assert(false) }
        err(_) { Assert(db.IsAutocommit()) }
    }
    Assert((try Rows(a, io, &db, "SELECT count(*) FROM sqlite_schema WHERE name='partial'")) == 0)
    Assert((try Rows(a, io, &db, "SELECT count(*) FROM mk_migrations")) == 1)
    Assert((try MigrateSQLite(a, io, &db, &Plan)) == 1)
    Assert((try MigrateSQLite(a, io, &db, &Plan)) == 0)
    try Add(a, io, &db, "T-03", -750, "train pass")
    try Add(a, io, &db, "T'03", 1250, "member's refund")
    Assert((try Report(a, io, &db, "train")) ==
        "T-03\t-750\ttrain pass\nT-17\t-480\ttrain ticket\n")
    Assert((try Report(a, io, &db, "refund")) == "T'03\t1250\tmember's refund\n")
    Assert((try Report(a, io, &db, "air")) == "")
    match Add(a, io, &db, "T-03", 0, "duplicate") {
        ok(_) { Assert(false) }
        err(_) {
            Assert((try Rows(a, io, &db, "SELECT count(*) FROM expense")) == 3)
        }
    }
    Assert((try Report(a, io, &db, "duplicate")) == "")
    try db.Exec(io, "UPDATE mk_migrations SET digest=zeroblob(32) WHERE version=1")
    match MigrateSQLite(a, io, &db, &Plan) {
        ok(_) { Assert(false) }
        err(e) { match e {
            sql.Conflict(reason, index) { Assert(index == 0 && reason == sql.Drift.Digest) }
            _ { Assert(false) }
        } }
    }
    Assert(db.IsAutocommit())
}

test "SQLite offline missing stamp rolls back its schema change" (sys: &System) {
    a := sys.arena
    io := sys.io
    db := try sqlite.Open(a, io, ":memory:")
    defer db.Close()
    _ = try MigrateSQLite(a, io, &db, Plan[..1])
    try db.Exec(
        io,
        "CREATE TRIGGER omit BEFORE INSERT ON mk_migrations BEGIN SELECT RAISE(IGNORE); END",
    )
    match MigrateSQLite(a, io, &db, &Plan) {
        ok(_) { Assert(false) }
        err(_) { Assert(db.IsAutocommit()) }
    }
    Assert((try Rows(
        a,
        io,
        &db,
        "SELECT count(*) FROM sqlite_schema WHERE name='expense_fts'",
    )) == 0)
    try db.Exec(io, "DROP TRIGGER omit")
    Assert((try MigrateSQLite(a, io, &db, &Plan)) == 1)
}
