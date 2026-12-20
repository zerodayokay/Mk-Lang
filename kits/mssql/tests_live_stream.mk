// Why: a simulated peer cannot establish SQL Server output parameter
// ordering or the representation it chooses for a real MAX value.
//
// What: a read-only Windows Express check for Stream and StreamProc.
//
// How: select a generated series, an empty set and a large value. Bind a
// procedure output, then reuse the connection after an early finish.

test "LIVE bounded SQL Server rows and procedure outputs" (sys: &System) {
    if !IsLiveEnabled(sys) || Target.os != Os.Windows {
        return
    }
    a := sys.arena
    io := sys.io
    var cfg := LocalExpressConfig("master")
    if url := sys.Env("MK_MSSQL_URL") {
        if url.Len() > 0 {
            cfg = ParseUrl(a, url).Must()
        }
    }
    var c := Connect(sys.heap, a, io, &cfg).Must()
    defer c.Close(io)
    var one := a.Sub().Must()
    defer one.Free()
    sql := "WITH s(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM s WHERE n<4096) SELECT n FROM s ORDER BY n OPTION(MAXRECURSION 4096); SELECT 0 AS empty_set WHERE 1=0; SELECT REPLICATE(CAST(N'a' AS nvarchar(max)), 70000) AS large_value, CAST(NULL AS int) AS absent;"
    var stream := c.Stream(a, io, sql, &NoParams, 160000).Must()
    var sets := 0
    var ends := 0
    var n := 0
    var large := 0
    for item := stream.Next(&one, io).Must() {
        match item {
            .Begin(cols) {
                Assert(cols.Len() > 0)
                sets += 1
            }
            .Data(row) {
                if sets == 1 {
                    n += 1
                    Assert(row.I32(0).Must() == Cast[i32](n))
                } else {
                    Assert(sets == 3 && row.IsNull(1))
                    s := row.Str(0).Must()
                    Assert(s.Len() == 70000 && s.Byte(69999) == b'a')
                    large += 1
                }
            }
            .End(..) { ends += 1 }
            _ {}
        }
        one.Reset()
    }
    stream.Close()
    Assert(n == 4096 && sets == 3 && ends == 3 && large == 1)
    args := [
        NamedParam(name: "@stmt", value: Param.Str(v: "SELECT 21 AS n; SET @answer = 42"), output: false),
        NamedParam(name: "@params", value: Param.Str(v: "@answer int OUTPUT"), output: false),
        NamedParam(name: "@answer", value: Param.I32(v: 0), output: true),
    ]
    var proc := c.StreamProc(a, io, "sys.sp_executesql", &args, 4096).Must()
    var got_row := false
    var got_status := false
    var got_output := false
    for item := proc.Next(&one, io).Must() {
        match item {
            .Data(row) { got_row = row.I32(0).Must() == 21 }
            .Status(code) { got_status = code == 0 }
            .Output(param) {
                Assert(got_row && param.name == "@answer")
                got_output = match param.value {
                    .I32(v) { v == 42 }
                    _ { false }
                }
            }
            _ {}
        }
        one.Reset()
    }
    proc.Close()
    Assert(got_row && got_status && got_output)
    params := [Param.I32(v: 17)]
    var early := c.Stream(a, io, "SELECT @p1 UNION ALL SELECT 19", &params, 4096).Must()
    Assert(early.Next(&one, io).Must().IsSome())
    early.Finish(io).Must()
    early.Close()
    c.Ping(a, io).Must()
    sys.Print("SQL Server rows={n} sets={sets} text=70000 output=42 reused=1\n", (n, sets)).Must()
}
