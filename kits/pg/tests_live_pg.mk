// Why: offline mocks cannot prove 100% compatibility with a real PostgreSQL
// server's SCRAM-SHA-256 handshake, binary type OIDs, array wire layouts,
// COPY streaming, LISTEN/NOTIFY, CancelRequest, and real query throughput.
//
// What: env-gated (`MK_PG_URL`) live PostgreSQL integration and throughput
// benchmark test suite covering every feature of kits/pg.
//
// How: checks sys.Env("MK_PG_URL") and returns immediately (clean pass) when
// unset so `mk test kits/pg` stays 100% offline-safe; when set, runs full
// end-to-end verification and prints measured throughput/latency metrics.

import std.atomic
import std.decimal
import std.time
import std.uuid

LivePoolWorker(h: &Heap, io: Io, pool: &Pool, wid: int, n_iters: int, ok_count: &atomic.AtomicInt) {
    var a := Arena.New(h) else return
    defer a.Free()
    for i in 0..n_iters {
        a.Reset()
        var pc := pool.Acquire(&a, io) else return
        defer pc.Release(io)
        var ps: [2]Param = [Param.I32(v: Trunc[i32](wid)), Param.I32(v: Trunc[i32](i))]
        row := pc.Conn().QueryOne(&a, io, "SELECT $1::int4 + $2::int4", &ps) else return
        got := row.I32(0) else return
        if got == Trunc[i32](wid + i) {
            _ = ok_count.Add(1)
        }
    }
}

LiveCancelHelper(h: &Heap, io: Io, delay_ms: i64, tok: CancelToken) {
    io.Sleep(time.Millis(delay_ms)) else return
    tok.Cancel(h, io) else {}
}

test "PG-Live end-to-end integration and throughput benchmark (requires MK_PG_URL)" (sys: &System) {
    url := sys.Env("MK_PG_URL") else return
    a := sys.arena
    io := sys.io

    // 1. Connect via URL (real SCRAM-SHA-256 auth)
    var conn := ConnectUrl(sys.heap, a, io, url).Must()
    defer conn.Close(io)

    ver := a.Dup(conn.ServerParam("server_version") else { "unknown" }).Must()
    Assert(conn.BackendPid() > 0)
    conn.Ping(io).Must()

    // 2. Full data types round-trip: first run (text) + second run (cached binary!)
    _ = conn.ExecSimple(
        a,
        io,
        "CREATE TEMP TABLE mk_all_types (id int4 PRIMARY KEY, b bool, s2 int2, i4 int4, i8 int8, f4 float4, f8 float8, txt text, raw bytea, u uuid, j json, jb jsonb, d date, ts timestamp, tstz timestamptz, num numeric(20,4), a4 int4[], a8 int8[], atxt text[], opt_null int4)",
    ).Must()

    u_val := uuid.Parse("550e8400-e29b-41d4-a716-446655440000").Must()
    var raw_bytes: [4]u8 = [0xDE, 0xAD, 0xBE, 0xEF]
    var arr4: [3]i32 = [10, -20, 30]
    var arr8: [2]i64 = [1_000_000_000_000, -42]
    var arrs: [3]str = ["alpha", "beta,gamma", "quote\"ok"]
    ts_us: i64 = 757_382_400_123_456 // 2024-01-01 00:00:00.123456 UTC
    d_days: i32 = 8825               // 2024-02-29

    var ins_params: [20]Param = [
        Param.I32(v: 1),
        Param.Bool(v: true),
        Param.I16(v: -32000),
        Param.I32(v: 123_456_789),
        Param.I64(v: 9_000_000_000_000),
        Param.F32(v: 3.5),
        Param.F64(v: 2.718281828459045),
        Param.Str(v: "hello postgres 🚀"),
        Param.Bytes(v: &raw_bytes),
        Param.Uuid(v: u_val.Bytes()),
        Param.Json(v: "{\"ok\":true}"),
        Param.Jsonb(v: "{\"k\":42}"),
        Param.Date(days: d_days),
        Param.TimestampUs(us: ts_us),
        Param.TimestamptzUs(us: ts_us),
        Param.Numeric(text: "-123456789012.3450"),
        Param.I32Array(v: &arr4),
        Param.I64Array(v: &arr8),
        Param.StrArray(v: &arrs),
        Param.Null,
    ]
    ins_tag := conn.Exec(
        a,
        io,
        "INSERT INTO mk_all_types VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16,$17,$18,$19,$20)",
        &ins_params,
    ).Must()
    Assert(ins_tag.rows_affected == 1)

    // Query twice: pass 0 = cache miss (text decode), pass 1 = cache hit (binary decode!)
    sel_sql := "SELECT id, b, s2, i4, i8, f4, f8, txt, raw, u, j, jb, d, ts, tstz, num, a4, a8, atxt, opt_null FROM mk_all_types WHERE id = $1"
    var q_param: [1]Param = [Param.I32(v: 1)]
    for pass in 0..2 {
        row := conn.QueryOne(a, io, sel_sql, &q_param).Must()
        if pass == 1 {
            Assert(row.Cols()[0].format == 1)
            Assert(row.Cols()[15].format == 1) // binary numeric!
            Assert(row.Cols()[11].format == 1) // binary jsonb!
        }
        Assert(row.I32(0).Must() == 1)
        Assert(row.Bool(1).Must())
        Assert(row.I16(2).Must() == -32000)
        Assert(row.I32(3).Must() == 123_456_789)
        Assert(row.I64(4).Must() == 9_000_000_000_000)
        Assert(row.F32(5).Must() == 3.5)
        Assert(row.F64(6).Must() > 2.71828 && row.F64(6).Must() < 2.71829)
        Assert(row.Str(7).Must() == "hello postgres 🚀")
        got_raw := row.Bytes(a, 8).Must()
        Assert(got_raw.Len() == 4 && got_raw[0] == 0xDE && got_raw[3] == 0xEF)
        Assert(uuid.FromBytes(row.Uuid(9).Must()).Eq(&u_val))
        Assert(row.UuidStr(a, 9).Must() == "550e8400-e29b-41d4-a716-446655440000")
        Assert(row.Str(10).Must() == "{\"ok\":true}")
        Assert(row.Str(11).Must() == "{\"k\": 42}" || row.Str(11).Must() == "{\"k\":42}")
        Assert(row.Date(12).Must() == d_days)
        Assert(row.TimestampUs(13).Must() == ts_us)
        Assert(row.TimestampUs(14).Must() == ts_us)
        Assert(row.Time(14).Must().Unix() == PgUsToTime(ts_us).Unix())
        Assert(row.Numeric(a, 15).Must() == "-123456789012.3450")
        ga4 := row.I32Array(a, 16).Must()
        Assert(ga4.Len() == 3 && ga4[0] == 10 && ga4[1] == -20 && ga4[2] == 30)
        ga8 := row.I64Array(a, 17).Must()
        Assert(ga8.Len() == 2 && ga8[0] == 1_000_000_000_000 && ga8[1] == -42)
        gas := row.StrArray(a, 18).Must()
        Assert(gas.Len() == 3 && gas[0] == "alpha" && gas[1] == "beta,gamma" && gas[2] == "quote\"ok")
        Assert(row.IsNull(19) && row.I32Opt(19).Must().IsNone())
    }
    Assert(conn.StmtCacheStats().hits >= 1)

    // 3. Unique constraint violation (SQLSTATE 23505) keeps connection clean!
    var got_23505 := false
    _ = conn.Exec(a, io, "INSERT INTO mk_all_types (id) VALUES ($1)", &q_param) else e {
        got_23505 = IsUniqueViolation(e)
        Assert(SqlState(&e).Must() == "23505")
        ExecTag(tag: "", rows_affected: 0)
    }
    Assert(got_23505)
    conn.Ping(io).Must()

    // 4. Transactions + Savepoints + RollbackTo + Commit
    _ = conn.ExecSimple(a, io, "CREATE TEMP TABLE mk_tx (id int4 PRIMARY KEY)").Must()
    {
        var tx := conn.BeginOpts(a, io, TxOptions(isolation: Isolation.Serializable, ..zero)).Must()
        var p10: [1]Param = [Param.I32(v: 10)]
        var p20: [1]Param = [Param.I32(v: 20)]
        _ = tx.Exec(a, io, "INSERT INTO mk_tx VALUES ($1)", &p10).Must()
        tx.Savepoint(a, io, "sp_inner").Must()
        _ = tx.Exec(a, io, "INSERT INTO mk_tx VALUES ($1)", &p20).Must()
        tx.RollbackTo(a, io, "sp_inner").Must()
        tx.ReleaseSavepoint(a, io, "sp_inner").Must()
        tx.Commit(a, io).Must()
    }
    cnt := conn.QueryOne(a, io, "SELECT count(*) FROM mk_tx", &NoParams).Must().I64(0).Must()
    Assert(cnt == 1)

    // 5. Explicit Prepare / QueryPrepared / Deallocate
    var prep_oids: [1]u32 = [OidInt4]
    ps := conn.Prepare(a, io, "SELECT $1::int4 * 3", &prep_oids).Must()
    var p9: [1]Param = [Param.I32(v: 9)]
    Assert(conn.QueryPrepared(a, io, &ps, &p9).Must().Row(0).I32(0).Must() == 27)
    conn.Deallocate(io, &ps).Must()

    // 6. COPY IN (10,000 rows) + COPY OUT + CopyIn.Abort
    _ = conn.ExecSimple(a, io, "CREATE TEMP TABLE mk_copy (k int4, v text)").Must()
    copy_t0 := time.Now(io)
    {
        var cin := conn.CopyIn(a, io, "COPY mk_copy FROM STDIN WITH (FORMAT csv)").Must()
        var chunk_a := a.Sub().Must()
        defer chunk_a.Free()
        var batch := Text.New(&chunk_a)
        for i in 0..10_000 {
            line := chunk_a.Fmt("{i},row_{i}\n", (i)).Must()
            batch.Push(line).Must()
            if (i + 1) % 500 == 0 {
                cin.WriteChunk(io, batch.Str().AsBytes()).Must()
                batch.Clear()
            }
        }
        ctag := cin.Finish(a, io).Must()
        Assert(ctag.rows_affected == 10_000)
    }
    copy_dur := time.Now(io).Since(copy_t0)

    // COPY OUT verify 10,000 lines
    {
        var cout := conn.CopyOut(a, io, "COPY mk_copy TO STDOUT WITH (FORMAT csv)").Must()
        var lines := 0
        var ca := a.Sub().Must()
        defer ca.Free()
        for {
            ca.Reset()
            ch := cout.NextChunk(&ca, io).Must() else break
            for b in ch {
                if b == b'\n' {
                    lines += 1
                }
            }
        }
        Assert(lines == 10_000)
        cout.Close(io).Must()
    }

    // CopyIn.Abort leaves connection reusable
    {
        var cin_ab := conn.CopyIn(a, io, "COPY mk_copy FROM STDIN").Must()
        cin_ab.Abort(io, "intentional abort").Must()
        conn.Ping(io).Must()
    }

    // 7. LISTEN / NOTIFY across two live connections
    {
        var sender := ConnectUrl(sys.heap, a, io, url).Must()
        defer sender.Close(io)
        conn.Listen(a, io, "mk_live_chan").Must()
        _ = sender.ExecSimple(a, io, "NOTIFY mk_live_chan, 'ping-from-mk'").Must()
        notif := conn.WaitNotification(a, io).Must()
        Assert(notif.channel == "mk_live_chan" && notif.payload == "ping-from-mk")
        conn.Unlisten(a, io, "*").Must()
    }

    // 8. Out-of-band CancelRequest on SELECT pg_sleep(5)
    {
        var cancel_conn := ConnectUrl(sys.heap, a, io, url).Must()
        defer cancel_conn.Close(io)
        cancel_t0 := time.Now(io)
        var got_57014 := false
        tok := cancel_conn.CancelToken()
        scope cs := io.Scope() {
            cs.go LiveCancelHelper(sys.heap, io, 150, tok)
            _ = cancel_conn.ExecSimple(a, io, "SELECT pg_sleep(5)") else e {
                if code := SqlState(&e) {
                    got_57014 = code == "57014"
                }
                ExecTag(tag: "", rows_affected: 0)
            }
        }
        cancel_ms := time.Now(io).Since(cancel_t0).Nanos() / 1_000_000
        Assert(got_57014 && cancel_ms < 3000)
    }

    // 9. Benchmark A: 1,000 sequential cached binary queries
    seq_t0 := time.Now(io)
    var bench_a := a.Sub().Must()
    defer bench_a.Free()
    for i in 0..1000 {
        bench_a.Reset()
        var p: [1]Param = [Param.I32(v: Trunc[i32](i))]
        r := conn.QueryOne(&bench_a, io, "SELECT $1::int4 * 2", &p).Must()
        Assert(r.I32(0).Must() == Trunc[i32](i * 2))
    }
    seq_dur := time.Now(io).Since(seq_t0)

    // 10. Benchmark B: 1,000 pipelined queries in ONE Sync RTT
    pipe_t0 := time.Now(io)
    {
        bench_a.Reset()
        var pipe := conn.Pipeline()
        for i in 0..1000 {
            var p: [1]Param = [Param.I32(v: Trunc[i32](i))]
            pipe.PushQuery(&bench_a, "SELECT $1::int4 * 2", &p).Must()
        }
        pres := pipe.Sync(&bench_a, io).Must()
        Assert(pres.Len() == 1000)
        match pres[999] {
            .Query(rows) { Assert(rows.Row(0).I32(0).Must() == 1998) }
            .Exec(..) { Assert(false) }
        }
    }
    pipe_dur := time.Now(io).Since(pipe_t0)

    // 11. Benchmark C: Concurrent Pool (8 workers x 50 queries = 400 queries over max_conns=4)
    pool_t0 := time.Now(io)
    {
        cfg := ParseUrl(a, url).Must()
        pcfg := PoolConfig(conn: cfg, max_conns: 4, min_idle: 2, ..zero)
        var pool := NewPool(sys.heap, a, io, &pcfg).Must()
        defer pool.Close(io)
        ok_n := atomic.AtomicInt.New(0)
        scope ws := io.Scope() {
            for w in 0..8 {
                ws.go LivePoolWorker(sys.heap, io, &pool, w, 50, &ok_n)
            }
        }
        Assert(ok_n.Load() == 400)
        pst := pool.Stats(io)
        Assert(pst.active_conns == 0 && pst.total_created <= 4)
    }
    pool_dur := time.Now(io).Since(pool_t0)

    seq_us := seq_dur.Nanos() / 1000
    pipe_us := pipe_dur.Nanos() / 1000
    copy_us := copy_dur.Nanos() / 1000
    pool_us := pool_dur.Nanos() / 1000
    seq_qps: i64 = if seq_us > 0 { 1_000_000_000 / seq_us } else { 0 }
    pipe_qps: i64 = if pipe_us > 0 { 1_000_000_000 / pipe_us } else { 0 }
    copy_rps: i64 = if copy_us > 0 { 10_000_000_000 / copy_us } else { 0 }
    pool_qps: i64 = if pool_us > 0 { 400_000_000 / pool_us } else { 0 }
    sys.Print(
        "PG-Live ({ver}): seq1k={seq_us}us ({seq_qps} q/s) | pipe1k={pipe_us}us ({pipe_qps} q/s) | copy10k={copy_us}us ({copy_rps} rows/s) | pool8x50={pool_us}us ({pool_qps} q/s)\n",
        (ver, seq_us, seq_qps, pipe_us, pipe_qps, copy_us, copy_rps, pool_us, pool_qps),
    ) else {}
}

test "PG-Live-Rows bounded reports, exact amounts and statement eviction" (sys: &System) {
    url := sys.Env("MK_PG_URL") else return
    a := sys.arena
    io := sys.io
    var cfg := ParseUrl(a, url).Must()
    cfg.limits.max_prepared = 2
    var c := Connect(sys.heap, a, io, &cfg).Must()
    defer c.Close(io)
    ver := a.Dup(c.ServerParam("server_version") else { "unknown" }).Must()
    _ = c.ExecSimple(a, io, "SET DateStyle TO ISO").Must()
    day := time.CivilDate.New(2024, 2, 29).Must()
    amount := decimal.New(-12450, 4).Must()
    params := [Param.CivilDate(day).Must(), Param.Decimal(a, amount).Must()]
    sql := "SELECT i, $1::date, $2::numeric, NULL::text FROM generate_series(1, 4096) AS i"
    var batch := Arena.New(sys.heap).Must()
    defer batch.Free()
    for pass in 0..2 {
        var stream := c.Stream(a, io, sql, &params).Must()
        Assert(stream.Cols().Len() == 4 && stream.Cols()[0].format == Trunc[i16](pass))
        var count := 0
        for {
            rows := stream.NextBatch(&batch, io, 40, 2048).Must()
            if rows.Len() == 0 {
                break
            }
            Assert(rows.Bytes() <= 2048 && rows.Len() <= 40)
            for i in 0..rows.Len() {
                r := rows.Row(i)
                count += 1
                Assert(r.I32(0).Must() == Trunc[i32](count))
                Assert(r.CivilDate(1).Must().Days() == day.Days())
                got := r.Decimal(&batch, 2).Must()
                Assert(got.Coefficient() == amount.Coefficient() && got.Scale() == amount.Scale())
                Assert(r.IsNull(3))
            }
            batch.Reset()
        }
        stream.Close(io).Must()
        Assert(count == 4096)
    }
    var early := c.Stream(a, io, sql, &params).Must()
    first := early.Next(&batch, io).Must() else { Panic("missing generated row") }
    copy := first.Copy(a).Must()
    batch.Reset()
    early.Close(io).Must()
    Assert(copy.I32(0).Must() == 1 && copy.IsNull(3))
    match c.QueryOne(a, io, sql, &params) {
        ok(_) { Assert(false) }
        err(e) {
            match e {
                TooManyRows {}
                _ { Assert(false) }
            }
        }
    }
    for q in ["SELECT DATE '4714-11-24 BC'", "SELECT DATE '5874897-12-31'"] {
        row := c.QueryOne(a, io, q, &NoParams).Must()
        other := c.QueryOne(a, io, q, &NoParams).Must()
        Assert(row.CivilDate(0).Must().Days() == other.CivilDate(0).Must().Days())
    }
    Assert(c.StmtCacheStats().evictions == 1)
    c.ClearStmtCache()
    statements := c.QueryOne(a, io, "SELECT count(*) FROM pg_prepared_statements", &NoParams).Must()
    Assert(statements.I64(0).Must() == 1)
    c.Ping(io).Must()
    sys.Print("PostgreSQL {ver}, 8192 report rows checked, cache closes confirmed\n", (ver)).Must()
}
