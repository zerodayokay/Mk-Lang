// Why: database transactions and parameter bindings depend on the actual driver.
// What: opt-in PostgreSQL migration, rollback, reapplication and typed report.
// How: temporary tables belonging to this connection disappear on disconnect.

import pg
import sql

test "SQL live PostgreSQL postings and schema history" (sys: &System) {
    url := sys.Env("MK_SQL_PG_URL") else return
    cfg := try pg.ParseUrl(sys.arena, url)
    a := sys.arena
    io := sys.io
    var conn := try pg.Connect(sys.heap, a, io, &cfg)
    defer conn.Close(io)
    _ = try conn.ExecSimple(
        a,
        io,
        "CREATE TEMP TABLE mk_changes(seq BIGINT PRIMARY KEY, label TEXT, digest BYTEA)",
    )
    statements := ["CREATE TEMP TABLE mk_postings(id TEXT PRIMARY KEY, cents BIGINT, note TEXT, active BOOLEAN, data BYTEA, ratio DOUBLE PRECISION, qty INT)"]
    change := sql.Migration(version: 7, name: "postings", statements: &statements)
    stamp := change.Stamp()
    history := [
        pg.Param.I64(v: stamp.version),
        pg.Param.Str(v: stamp.name),
        pg.Param.Bytes(v: &stamp.digest),
    ]
    data: [2]u8 = [0, 252]
    values := [
        pg.Param.Str(v: "inv'7"), pg.Param.I64(v: -1299),
        pg.Param.Bool(v: true), pg.Param.Bytes(v: &data),
        pg.Param.F64(v: 1.25), pg.Param.I32(v: 2),
    ]
    count := "SELECT COUNT(*) AS n FROM pg_temp.mk_changes"
    for rollback in [true, false] {
        before := try conn.QueryOne(a, io, count, &pg.NoParams)
        Assert((try before.I64(0)) == 0)
        var tx := try conn.Begin(a, io)
        onerr tx.RollbackOrIgnore(io.NoCancel())
        for statement in change.statements {
            _ = try tx.ExecSimple(a, io, statement)
        }
        _ = try tx.Exec(a, io, "INSERT INTO pg_temp.mk_changes VALUES ($1,$2,$3)", &history)
        for _ in 0..2 {
            _ = try tx.Exec(
                a,
                io,
                "INSERT INTO pg_temp.mk_postings(id,cents,note,active,data,ratio,qty) SELECT $1,$2,NULL,$3,$4,$5,$6 WHERE NOT EXISTS(SELECT 1 FROM pg_temp.mk_postings WHERE id=$1)",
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
        "SELECT seq,label,digest FROM pg_temp.mk_changes ORDER BY seq",
        &pg.NoParams,
    )
    try Verify(change, try Applied.FromPg(a, recorded))
    for _ in 0..2 {
        row := try conn.QueryOne(
            a,
            io,
            "SELECT id,cents,note,active,data,ratio,qty FROM pg_temp.mk_postings",
            &pg.NoParams,
        )
        posting := try Posting.FromPg(a, row)
        Check(&posting)
    }
    wrong := try conn.QueryOne(
        a,
        io,
        "SELECT id,cents::text AS cents,note,active,data,ratio,qty FROM pg_temp.mk_postings",
        &pg.NoParams,
    )
    match Posting.FromPg(a, wrong) {
        ok(_) { Assert(false) }
        err(e) {
            match e {
                sql.Mismatch(problem, column) { Assert(problem == sql.Problem.Type && column == 1) }
                _ { Assert(false) }
            }
        }
    }
    try sys.Print("PostgreSQL verified rollback, replay, one bound posting, stamp and drift\n")
}
