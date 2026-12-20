// Why: a committed search hit must outlive a crash and an interrupted
// reader must not hold the last lease in a small pool.
// What: restart and cancellation tests shared by both SQLite builds.
// How: run SQLite on a simulated disk. Reopen it after a power cut,
// exceed a step limit, cancel a scope and repeat a search on one reader.

import sqlite
import std.sim

CutPower(a: &Arena, s: mut sim.Sim): Error!Io {
    io := s.Io()
    db := try sqlite.Open(a, io, "expenses.db")
    defer db.Close()
    try db.EnableWal(io, sqlite.SyncMode.Full)
    Assert((try MigrateSQLite(a, io, &db, &Plan)) == 2)
    try Add(a, io, &db, "A", -725, "night train")
    try db.BeginImmediate(io)
    try Add(a, io, &db, "B", 2500, "train refund")
    return s.Restart()
}

test "SQLite offline recovery preserves only committed expenses and search entries" (sys: &System) {
    a := sys.arena
    for seed in 1..5 {
        var s := try sim.Sim.New(a, Trunc[u64](seed))
        defer s.Free()
        io := try CutPower(a, mut s)
        db := try sqlite.Open(a, io, "expenses.db")
        defer db.Close()
        Assert((try MigrateSQLite(a, io, &db, &Plan)) == 0)
        Assert((try Rows(a, io, &db, "SELECT count(*) FROM expense")) == 1)
        Assert((try Report(a, io, &db, "train")) == "A\t-725\tnight train\n")
        Assert((try Report(a, io, &db, "refund")) == "")
        var stmt := try db.Prepare(a, io, "PRAGMA integrity_check")
        defer stmt.Close()
        Assert(try stmt.Step(io))
        Assert(stmt.Str(0) == "ok")
    }
}

const Series = "WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM s WHERE i<50000) SELECT sum(i) FROM s"

test "SQLite offline bounded and canceled reads release a single reader" (sys: &System) {
    a := sys.arena
    var s := try sim.Sim.New(a, 5)
    defer s.Free()
    io := s.Io()
    o := Options()
    pool := try sqlite.WalPool.Open(sys.heap, a, io, "pool.db", &o)
    defer pool.Close()
    {
        w := try pool.Writer(io)
        defer w.Release()
        _ = try MigrateSQLite(a, io, w.Db(), &Plan)
        try Add(a, io, w.Db(), "A", 45, "fuel")
        try w.Db().BeginImmediate(io)
        try Add(a, io, w.Db(), "B", 50, "fuel supplement")
    }
    {
        r := try pool.Reader(io)
        defer r.Release()
        var q := try r.Db().PrepareStrictCached(a, io, "SELECT memo FROM expense")
        defer q.Close()
        match try q.StepRow(io, a, 3) {
            .TooLarge(bytes) { Assert(bytes == 4) }
            _ { Assert(false) }
        }
        Assert(q.Str(0) == "fuel")
        q.Reset()
        scope canceled := io.Scope() {
            canceled.Cancel()
            match q.StepRow(io, a, 4) {
                ok(_) { Assert(false) }
                err(e) { match e {
                    Canceled {}
                    _ { Assert(false) }
                } }
            }
        }
        q.Reset()
        match try q.StepRow(io, a, 4) {
            .Row(bytes, ..) { Assert(bytes == 4) }
            _ { Assert(false) }
        }
        match try q.StepRow(io, a, 4) {
            .Done {}
            _ { Assert(false) }
        }
        r.Db().SetStepLimit(10000)
        match Rows(a, io, r.Db(), Series) {
            ok(_) { Assert(false) }
            err(_) {}
        }
    }
    {
        r := try pool.Reader(io)
        defer r.Release()
        Assert(r.Db().IsAutocommit())
        Assert((try Rows(a, io, r.Db(), Series)) == 1_250_025_000)
        Assert((try Report(a, io, r.Db(), "fuel")) == "A\t45\tfuel\n")
    }
}
