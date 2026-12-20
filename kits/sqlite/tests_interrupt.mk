// Why: callers retry a query that hits its instruction budget differently
// from a read stopped by cancellation of the entire request.
//
// What: explicit initialization, instruction limits and task cancellation.
//
// How: first exceed a deterministic step limit, then cancel the scope
// before reading. Both requests share the connection with a final count.

test "kit SQLite distinguishes interrupted and canceled statements" (sys: &System) {
    try Initialize()
    try Initialize()
    io := sys.io
    a := sys.arena
    db := try Open(a, io, ":memory:")
    defer db.Close()
    var stmt := try db.PrepareStrict(a, io,
        "WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM s WHERE i<50000) SELECT count(*) FROM s")
    defer stmt.Close()
    db.SetStepLimit(10000)
    match stmt.Step(io) {
        ok(_) { Assert(false) }
        err(e) { Assert(IsInterrupted(e) && !IsCanceled(e)) }
    }
    db.SetStepLimit(0)
    stmt.Reset()
    scope stop := io.Scope() {
        stop.Cancel()
        match stmt.Step(io) {
            ok(_) { Assert(false) }
            err(e) { Assert(IsCanceled(e) && !IsInterrupted(e)) }
        }
    }
    stmt.Reset()
    Assert(try stmt.Step(io))
    Assert(stmt.Int(0) == 50000)
}
