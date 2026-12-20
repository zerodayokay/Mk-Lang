// Why: database transactions and parameter bindings depend on the actual driver.
// What: opt-in SQL Server migration, rollback, reapplication and typed report.
// How: temporary tables belonging to this connection disappear on disconnect.

import mssql
import sql

test "SQL live SQL Server postings and schema history" (sys: &System) {
    if (sys.Env("MK_SQL_EXPRESS") else { "" }) != "1" || Target.os != Os.Windows { return }
    cfg := mssql.LocalExpressConfig("tempdb")
    a := sys.arena
    io := sys.io
    var conn := try mssql.Connect(sys.heap, a, io, &cfg)
    defer conn.Close(io)
    _ = try conn.ExecBatch(
        a,
        io,
        "CREATE TABLE #mk_changes(seq BIGINT PRIMARY KEY, label NVARCHAR(40), digest VARBINARY(32))",
    )
    statements := ["CREATE TABLE #mk_postings(id NVARCHAR(40) PRIMARY KEY, cents BIGINT, note NVARCHAR(80), active BIT, data VARBINARY(32), ratio FLOAT, qty INT)"]
    change := sql.Migration(version: 7, name: "postings", statements: &statements)
    stamp := change.Stamp()
    history := [
        mssql.Param.I64(v: stamp.version),
        mssql.Param.Str(v: stamp.name),
        mssql.Param.Bytes(v: &stamp.digest),
    ]
    data: [2]u8 = [0, 252]
    values := [
        mssql.Param.Str(v: "inv'7"), mssql.Param.I64(v: -1299),
        mssql.Param.Bool(v: true), mssql.Param.Bytes(v: &data),
        mssql.Param.F64(v: 1.25), mssql.Param.I32(v: 2),
    ]
    count := "SELECT COUNT(*) AS n FROM #mk_changes"
    for rollback in [true, false] {
        before := try conn.QueryOne(a, io, count, &mssql.NoParams)
        Assert((try before.I64(0)) == 0)
        var tx := try conn.Begin(a, io)
        onerr tx.RollbackOrIgnore(a, io.NoCancel())
        for statement in change.statements {
            _ = try tx.ExecBatch(a, io, statement)
        }
        _ = try tx.Exec(a, io, "INSERT INTO #mk_changes VALUES (@p1,@p2,@p3)", &history)
        for _ in 0..2 {
            _ = try tx.Exec(
                a,
                io,
                "INSERT INTO #mk_postings(id,cents,note,active,data,ratio,qty) SELECT @p1,@p2,NULL,@p3,@p4,@p5,@p6 WHERE NOT EXISTS(SELECT 1 FROM #mk_postings WHERE id=@p1)",
                &values,
            )
        }
        if rollback {
            try tx.Rollback(a, io)
        } else {
            try tx.Commit(a, io)
        }
    }
    recorded := try conn.QueryOne(
        a,
        io,
        "SELECT seq,label,digest FROM #mk_changes ORDER BY seq",
        &mssql.NoParams,
    )
    try Verify(change, try Applied.FromMssql(recorded))
    for _ in 0..2 {
        row := try conn.QueryOne(
            a,
            io,
            "SELECT id,cents,note,active,data,ratio,qty FROM #mk_postings",
            &mssql.NoParams,
        )
        posting := try Posting.FromMssql(row)
        Check(&posting)
    }
    wrong := try conn.QueryOne(
        a,
        io,
        "SELECT id,CAST(cents AS NVARCHAR(40)) AS cents,note,active,data,ratio,qty FROM #mk_postings",
        &mssql.NoParams,
    )
    match Posting.FromMssql(wrong) {
        ok(_) { Assert(false) }
        err(e) {
            match e {
                mssql.TypeMismatch(col, ..) { Assert(col == 1) }
                _ { Assert(false) }
            }
        }
    }
    try sys.Print("SQL Server verified rollback, replay, one bound posting, stamp and drift\n")
}
