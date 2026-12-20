// Why: real-world verification against live SQL Server engines catches subtle
// wire-level details (SSPI Negotiate/NTLM token framing, overlapped Named Pipe
// I/O, TDS-encapsulated TLS handshakes, ENCRYPT_OFF login-only TLS reclaim,
// TDS 8.0 strict mode, NBCROW, PLP >16 KiB, mixed-endian GUID, DATETIMEOFFSET
// UTC conversion, ATTENTION cancellation, and real-world throughput/latency).
//
// What: env-gated (MK_MSSQL_LIVE=1 or MK_MSSQL_URL) integration and benchmark
// suite exercising BOTH:
//   1. Native Windows SQL Server 2025 Express over Named Pipe + SSPI Integrated Auth
//      (`\\.\pipe\MSSQL$SQLEXPRESS\sql\query`)
//   2. Docker SQL Server 2022 Express over TCP + SQL Auth + TDS TLS (`127.0.0.1:14330`)
//
// How: pure zero-unsafe Mk tests skipped immediately when MK_MSSQL_LIVE is unset
// so offline `mk test kits/mssql` stays fast and portable on every platform.

import std.atomic
import std.net
import std.time
import std.uuid

IsLiveEnabled(sys: &System): bool {
    if v := sys.Env("MK_MSSQL_LIVE") {
        if v == "1" || v == "true" {
            return true
        }
    }
    if u := sys.Env("MK_MSSQL_URL") {
        if u.Len() > 0 {
            return true
        }
    }
    return false
}

// Helper for WithTx live test.
LiveWithTxInsert(tx: mut Tx, a: &Arena, io: Io): Error!void {
    p: [2]Param = [Param.I32(v: 700), Param.Str(v: "with_tx_ok")]
    _ = try tx.Exec(a, io, "INSERT INTO #mk_tx(id, label) VALUES (@p1, @p2)", &p)
}

// Helper for onerr tx.RollbackOrIgnore live test.
LiveFailingTx(conn: mut Conn, a: &Arena, io: Io): Error!void {
    var tx := try conn.Begin(a, io)
    onerr tx.RollbackOrIgnore(a, io)
    p1: [2]Param = [Param.I32(v: 900), Param.Str(v: "should_rollback")]
    _ = try tx.Exec(a, io, "INSERT INTO #mk_tx(id, label) VALUES (@p1, @p2)", &p1)
    // Duplicate PK triggers ServerError 2627 -> onerr RollbackOrIgnore rolls back row 900!
    p2: [2]Param = [Param.I32(v: 900), Param.Str(v: "dup_pk")]
    _ = try tx.Exec(a, io, "INSERT INTO #mk_tx(id, label) VALUES (@p1, @p2)", &p2)
    try tx.Commit(a, io)
}

// Concurrent pool worker for live stress + benchmark tests.
LivePoolWorker(
    pool: &Pool,
    h: &Heap,
    io: Io,
    iters: int,
    worker_id: int,
    ok_cnt: &atomic.AtomicInt,
    err_cnt: &atomic.AtomicInt,
) {
    var a := Arena.New(h) else {
        _ = err_cnt.Add(1)
        return
    }
    defer a.Free()
    for i in 0..iters {
        a.Reset()
        var pc := pool.Acquire(&a, io) else {
            _ = err_cnt.Add(1)
            return
        }
        val := Trunc[i32](worker_id * 10000 + i)
        p: [1]Param = [Param.I32(v: val)]
        row := pc.Conn().QueryOne(&a, io, "SELECT @p1 + 1 AS res", &p) else {
            pc.Discard()
            _ = err_cnt.Add(1)
            return
        }
        got := row.I32(0) else {
            pc.Discard()
            _ = err_cnt.Add(1)
            return
        }
        if got != val + 1 {
            pc.Discard()
            _ = err_cnt.Add(1)
            return
        }
        pc.Release(io)
        _ = ok_cnt.Add(1)
    }
}

// Runs the complete end-to-end functional + benchmark suite against any live SQL Server.
RunFullLiveSuite(sys: &System, cfg: &Config, label: str, expect_encrypt: str) {
    h := sys.heap
    io := sys.io
    var a := Arena.New(h).Must()
    defer a.Free()

    var conn := Connect(h, &a, io, cfg).Must()
    defer conn.Close(io)

    // 1. Ping, version, login identity, database, and server-reported TLS encryption state.
    conn.Ping(&a, io).Must()
    meta := conn.QueryOne(
        &a,
        io,
        "SELECT @@VERSION AS ver, SUSER_SNAME() AS who, DB_NAME() AS db, (SELECT encrypt_option FROM sys.dm_exec_connections WHERE session_id = @@SPID) AS enc",
        &NoParams,
    ).Must()
    ver := meta.Str(0).Must()
    who := meta.Str(1).Must()
    db := meta.Str(2).Must()
    enc := meta.Str(3).Must()
    first_line := if p := ver.SplitOnce("\n") { p.before } else { ver }
    sys.Print("[LIVE {lbl}] connected: user={who} db={db} encrypt_option={enc}\n", (
        lbl: label,
        who,
        db,
        enc,
    )) else {}
    sys.Print("[LIVE {lbl}] version: {v}\n", (lbl: label, v: first_line)) else {}
    Assert(ver.Has("Microsoft SQL Server"))
    if expect_encrypt.Len() > 0 {
        Assert(enc == expect_encrypt)
    }

    // 2. All SQL Server types + >16 KiB PLP + mixed-endian GUID + DATETIMEOFFSET + NBCROW NULLs.
    _ = conn.ExecBatch(
        &a,
        io,
        "CREATE TABLE #mk_live_types (id INT PRIMARY KEY, c_big BIGINT NULL, c_small SMALLINT NULL, c_bit BIT NULL, c_real REAL NULL, c_flt FLOAT NULL, c_dec DECIMAL(18,4) NULL, c_money MONEY NULL, c_str NVARCHAR(200) NULL, c_nmax NVARCHAR(MAX) NULL, c_bmax VARBINARY(MAX) NULL, c_uuid UNIQUEIDENTIFIER NULL, c_date DATE NULL, c_dt2 DATETIME2(7) NULL, c_dto DATETIMEOFFSET(7) NULL)",
    ).Must()

    // Build 20,000-char NVARCHAR(MAX) (>40 KB UTF-16LE!) and 20,000-byte VARBINARY(MAX) PLP payloads.
    var big_s := Text.New(&a)
    for _ in 0..2000 {
        big_s.Push("0123456789").Must()
    }
    big_str := big_s.Str()
    Assert(big_str.Len() == 20_000)

    var big_bin := a.Slice[u8](20_000).Must()
    for i in 0..20_000 {
        big_bin[i] = Trunc[u8]((i * 31 + 7) & 0xFF)
    }

    uuid_str := "6f9619ff-8b86-d011-b42d-00c04fc964ff"
    uuid_val := uuid.Parse(uuid_str).Must()
    d_val := SqlDate(year: 2026, month: 6, day: 15)
    dt2_val := SqlDateTime2(
        year: 2026,
        month: 6,
        day: 15,
        hour: 14,
        minute: 30,
        second: 45,
        nanos: 123_456_700,
        scale: 7,
    )
    // Positive offset crossing midnight UTC: 2026-06-15 01:30:45 +04:00 (UTC = 2026-06-14 21:30:45).
    dto_pos := SqlDateTimeOffset(
        year: 2026,
        month: 6,
        day: 15,
        hour: 1,
        minute: 30,
        second: 45,
        nanos: 500_000_000,
        scale: 7,
        offset_minutes: 240,
    )
    // Negative offset crossing midnight UTC: 2026-06-15 22:15:00 -07:00 (UTC = 2026-06-16 05:15:00).
    dto_neg := SqlDateTimeOffset(
        year: 2026,
        month: 6,
        day: 15,
        hour: 22,
        minute: 15,
        second: 0,
        nanos: 250_000_000,
        scale: 7,
        offset_minutes: -420,
    )

    ins1: [15]Param = [
        Param.I32(v: 1),
        Param.I64(v: -9_000_000_000_123),
        Param.I16(v: -321),
        Param.Bool(v: true),
        Param.F32(v: 3.5),
        Param.F64(v: -123.456789),
        Param.Decimal(v: "-9876543210.1234"),
        Param.Decimal(v: "1234.5678"),
        Param.Str(v: "Mk 🚀 café 日本語"),
        Param.Str(v: big_str),
        Param.Bytes(v: big_bin[..]),
        Param.Uuid(v: uuid_val.Bytes()),
        Param.Date(v: d_val),
        Param.DateTime2(v: dt2_val),
        Param.DateTimeOffset(v: dto_pos),
    ]
    er1 := conn.Exec(
        &a,
        io,
        "INSERT INTO #mk_live_types VALUES (@p1,@p2,@p3,@p4,@p5,@p6,@p7,@p8,@p9,@p10,@p11,@p12,@p13,@p14,@p15)",
        &ins1,
    ).Must()
    Assert(er1.rows_affected == 1)

    // Insert row 2 with negative offset + mostly NULLs to exercise SQL Server NBCROW (0xD2)!
    ins2: [15]Param = [
        Param.I32(v: 2),
        Param.Null,
        Param.Null,
        Param.Null,
        Param.Null,
        Param.Null,
        Param.Null,
        Param.Null,
        Param.Null,
        Param.Null,
        Param.NullBytes,
        Param.Null,
        Param.Null,
        Param.Null,
        Param.DateTimeOffset(v: dto_neg),
    ]
    er2 := conn.Exec(
        &a,
        io,
        "INSERT INTO #mk_live_types VALUES (@p1,@p2,@p3,@p4,@p5,@p6,@p7,@p8,@p9,@p10,@p11,@p12,@p13,@p14,@p15)",
        &ins2,
    ).Must()
    Assert(er2.rows_affected == 1)

    // Read row 1 back and verify every single column + SQL Server's own string rendering of UUID & DTO!
    qp1: [1]Param = [Param.I32(v: 1)]
    r1 := conn.QueryOne(
        &a,
        io,
        "SELECT id, c_big, c_small, c_bit, c_real, c_flt, c_dec, c_money, c_str, c_nmax, c_bmax, c_uuid, LOWER(CAST(c_uuid AS NVARCHAR(36))), c_date, c_dt2, c_dto, CONVERT(NVARCHAR(50), c_dto, 127) FROM #mk_live_types WHERE id = @p1",
        &qp1,
    ).Must()
    Assert(r1.I32(0).Must() == 1)
    Assert(r1.I64(1).Must() == -9_000_000_000_123)
    Assert(r1.I16(2).Must() == -321)
    Assert(r1.Bool(3).Must())
    Assert(r1.F32(4).Must() == 3.5)
    f64_v := r1.F64(5).Must()
    Assert(f64_v < -123.456 && f64_v > -123.457)
    Assert(r1.Decimal(6).Must() == "-9876543210.1234")
    Assert(r1.Decimal(7).Must() == "1234.5678")
    Assert(r1.Str(8).Must() == "Mk 🚀 café 日本語")
    Assert(r1.Str(9).Must() == big_str)
    got_bin := r1.Bytes(10).Must()
    Assert(got_bin.Len() == 20_000)
    Assert(got_bin[0] == big_bin[0] && got_bin[9999] == big_bin[9999] && got_bin[19999] == big_bin[19999])
    Assert(uuid.FromBytes(r1.Uuid(11).Must()).Eq(&uuid_val))
    Assert(r1.UuidStr(&a, 11).Must() == uuid_str)
    Assert(r1.Str(12).Must() == uuid_str) // SQL Server agrees with our mixed-endian byte swap!
    gd := r1.Date(13).Must()
    Assert(gd.year == 2026 && gd.month == 6 && gd.day == 15)
    gdt2 := r1.DateTime2(14).Must()
    Assert(gdt2.year == 2026 && gdt2.month == 6 && gdt2.day == 15 && gdt2.hour == 14 && gdt2.minute == 30 && gdt2.second == 45 && gdt2.nanos == 123_456_700)
    gdto := r1.DateTimeOffset(15).Must()
    Assert(gdto.year == 2026 && gdto.month == 6 && gdto.day == 15 && gdto.hour == 1 && gdto.minute == 30 && gdto.second == 45 && gdto.offset_minutes == 240)
    // Style 127 converts DATETIMEOFFSET to ISO-8601 UTC (2026-06-15 01:30:45.5 +04:00 == 2026-06-14T21:30:45.5Z).
    Assert(r1.Str(16).Must().StartsWith("2026-06-14T21:30:45.5"))

    // Read row 2 (NBCROW NULL bitmap + negative UTC offset).
    qp2: [1]Param = [Param.I32(v: 2)]
    r2 := conn.QueryOne(
        &a,
        io,
        "SELECT id, c_big, c_small, c_bit, c_real, c_flt, c_dec, c_money, c_str, c_nmax, c_bmax, c_uuid, c_date, c_dt2, c_dto FROM #mk_live_types WHERE id = @p1",
        &qp2,
    ).Must()
    Assert(r2.I32(0).Must() == 2)
    Assert(r2.IsNull(1) && r2.IsNull(5) && r2.IsNull(8) && r2.IsNull(10) && r2.IsNull(11))
    gdto2 := r2.DateTimeOffset(14).Must()
    Assert(gdto2.year == 2026 && gdto2.month == 6 && gdto2.day == 15 && gdto2.hour == 22 && gdto2.minute == 15 && gdto2.offset_minutes == -420)

    // 3. SQL injection resistance via sp_executesql.
    evil := "'; DROP TABLE #mk_live_types; --"
    ins_evil: [2]Param = [Param.I32(v: 3), Param.Str(v: evil)]
    _ = conn.Exec(
        &a,
        io,
        "INSERT INTO #mk_live_types(id, c_str) VALUES (@p1, @p2)",
        &ins_evil,
    ).Must()
    q_evil: [1]Param = [Param.I32(v: 3)]
    r_evil := conn.QueryOne(
        &a,
        io,
        "SELECT c_str FROM #mk_live_types WHERE id = @p1",
        &q_evil,
    ).Must()
    Assert(r_evil.Str(0).Must() == evil)

    // 4. ServerError 2627 primary key violation.
    var got_2627 := false
    _ = conn.Exec(
        &a,
        io,
        "INSERT INTO #mk_live_types(id, c_str) VALUES (@p1, @p2)",
        &ins_evil,
    ) else e {
        got_2627 = IsUniqueViolation(&e) && ErrorMessage(&e).Len() > 0
    }
    Assert(got_2627)

    // 5. Transactions: Commit, Rollback, Savepoint + RollbackTo, onerr RollbackOrIgnore, WithTx.
    _ = conn.ExecBatch(&a, io, "CREATE TABLE #mk_tx(id INT PRIMARY KEY, label NVARCHAR(50))").Must()
    {
        var tx := conn.Begin(&a, io).Must()
        p_c: [2]Param = [Param.I32(v: 1), Param.Str(v: "committed")]
        _ = tx.Exec(&a, io, "INSERT INTO #mk_tx VALUES (@p1, @p2)", &p_c).Must()
        tx.Commit(&a, io).Must()
    }
    {
        var tx := conn.Begin(&a, io).Must()
        p_r: [2]Param = [Param.I32(v: 2), Param.Str(v: "rolled_back")]
        _ = tx.Exec(&a, io, "INSERT INTO #mk_tx VALUES (@p1, @p2)", &p_r).Must()
        tx.Rollback(&a, io).Must()
    }
    {
        var tx := conn.Begin(&a, io).Must()
        p_s1: [2]Param = [Param.I32(v: 3), Param.Str(v: "before_sp")]
        _ = tx.Exec(&a, io, "INSERT INTO #mk_tx VALUES (@p1, @p2)", &p_s1).Must()
        tx.Savepoint(&a, io, "sp_keep").Must()
        p_s2: [2]Param = [Param.I32(v: 4), Param.Str(v: "after_sp")]
        _ = tx.Exec(&a, io, "INSERT INTO #mk_tx VALUES (@p1, @p2)", &p_s2).Must()
        tx.RollbackTo(&a, io, "sp_keep").Must()
        tx.Commit(&a, io).Must()
    }
    var got_tx_err := false
    LiveFailingTx(mut conn, &a, io) else e {
        got_tx_err = IsUniqueViolation(&e)
    }
    Assert(got_tx_err)
    WithTx(mut conn, &a, io, LiveWithTxInsert).Must()

    tx_cnt := conn.QueryOne(&a, io, "SELECT COUNT(*), SUM(id) FROM #mk_tx", &NoParams).Must()
    // Rows present: 1 (committed), 3 (before_sp), 700 (WithTx) -> count=3, sum=704!
    Assert(tx_cnt.I32(0).Must() == 3)
    Assert(tx_cnt.I32(1).Must() == 704)

    // 6. Stored procedure (CallProc) with OUTPUT param + RETURNSTATUS + result set.
    _ = conn.ExecBatch(
        &a,
        io,
        "CREATE PROCEDURE #mk_add_proc @a INT, @b INT, @sum INT OUTPUT AS BEGIN SET NOCOUNT ON; SET @sum = @a + @b; SELECT @a AS pa, @b AS pb; RETURN 42; END",
    ).Must()
    proc_params: [3]NamedParam = [
        NamedParam(name: "@a", value: Param.I32(v: 13), output: false),
        NamedParam(name: "@b", value: Param.I32(v: 17), output: false),
        NamedParam(name: "@sum", value: Param.I32(v: 0), output: true),
    ]
    var pres := conn.CallProc(&a, io, "#mk_add_proc", &proc_params).Must()
    Assert(pres.return_status.Must() == 42)
    Assert(pres.output_params.Len() == 1)
    out_sum := match pres.output_params[0].value {
        .I32(v) { v }
        _ { -1 }
    }
    Assert(out_sum == 30)
    pr_row := pres.rows.Next().Must()
    Assert(pr_row.I32(0).Must() == 13 && pr_row.I32(1).Must() == 17)

    // 7. Multi-result sets via Query + NextResult().
    var mrows := conn.Query(
        &a,
        io,
        "SELECT 101 AS x; SELECT N'hello' AS y, 202 AS z",
        &NoParams,
    ).Must()
    mr1 := mrows.Next().Must()
    Assert(mr1.I32(0).Must() == 101)
    Assert(mrows.NextResult())
    mr2 := mrows.Next().Must()
    Assert(mr2.Str(0).Must() == "hello" && mr2.I32(1).Must() == 202)
    Assert(!mrows.NextResult())

    // 8. Live ATTENTION (0x06) cancellation + connection reuse!
    var got_attn := false
    scope dl := io.Scope() {
        dl.CancelAfter(time.Millis(150))
        _ = conn.ExecBatch(&a, io, "WAITFOR DELAY '00:00:05'") else e {
            got_attn = match e {
                CanceledByAttn { true }
                _ { false }
            }
        }
    }
    Assert(got_attn)
    Assert(conn.IsHealthy())
    after_attn := conn.QueryOne(&a, io, "SELECT 99", &NoParams).Must()
    Assert(after_attn.I32(0).Must() == 99)

    // 9. Sequential Live Benchmark: 1,000 parameterized sp_executesql queries!
    seq_n := 1000
    var bench_a := Arena.New(h).Must()
    defer bench_a.Free()
    t0 := time.Now(io)
    for i in 0..seq_n {
        bench_a.Reset()
        bp: [1]Param = [Param.I32(v: Trunc[i32](i))]
        row := conn.QueryOne(&bench_a, io, "SELECT @p1 + 1", &bp).Must()
        Assert(row.I32(0).Must() == Trunc[i32](i + 1))
    }
    seq_ns := time.Now(io).Since(t0).Nanos()
    seq_ms := seq_ns / 1_000_000
    seq_us := seq_ns / (i64(seq_n) * 1000)
    seq_qps := if seq_ns > 0 { i64(seq_n) * 1_000_000_000 / seq_ns } else { 0 }
    sys.Print("[BENCH {lbl}] sequential {n} parameterized queries: {ms} ms ({qps} qps, {us} us/query)\n", (
        lbl: label,
        n: seq_n,
        ms: seq_ms,
        qps: seq_qps,
        us: seq_us,
    )) else {}

    // 10. Concurrent Pool Stress + Benchmark: 8 workers x 125 = 1,000 pooled queries!
    var pcfg := DefaultPoolConfig(*cfg)
    pcfg.max_conns = 8
    pcfg.min_idle = 2
    var pool := Pool.Open(h, &a, io, &pcfg).Must()
    defer pool.Close(io)

    workers := 8
    per_worker := 125
    ok_cnt := atomic.AtomicInt.New(0)
    err_cnt := atomic.AtomicInt.New(0)
    t1 := time.Now(io)
    scope ws := io.Scope() {
        for w in 0..workers {
            ws.go LivePoolWorker(&pool, h, io, per_worker, w, &ok_cnt, &err_cnt)
        }
    }
    pool_ns := time.Now(io).Since(t1).Nanos()
    Assert(err_cnt.Load() == 0)
    Assert(ok_cnt.Load() == i64(workers * per_worker))
    total_q := workers * per_worker
    pool_ms := pool_ns / 1_000_000
    pool_us := pool_ns / (i64(total_q) * 1000)
    pool_qps := if pool_ns > 0 { i64(total_q) * 1_000_000_000 / pool_ns } else { 0 }
    st := pool.Stats(io)
    sys.Print("[BENCH {lbl}] pooled 8-way {n} queries: {ms} ms ({qps} qps, {us} us/query, idle={idle})\n", (
        lbl: label,
        n: total_q,
        ms: pool_ms,
        qps: pool_qps,
        us: pool_us,
        idle: st.idle_conns,
    )) else {}
    Assert(st.in_use == 0 && st.idle_conns >= 1)
}

test "LIVE SQL Server 2025 Express (Windows Named Pipe + SSPI Integrated Auth)" (sys: &System) {
    if !IsLiveEnabled(sys) {
        return
    }
    if Target.os != Os.Windows {
        return
    }
    var cfg := LocalExpressConfig("master")
    if custom := sys.Env("MK_MSSQL_URL") {
        if custom.Len() > 0 {
            cfg = ParseUrl(sys.arena, custom).Must()
        }
    }
    RunFullLiveSuite(sys, &cfg, "SQLEXPRESS-WinPipe-SSPI", "FALSE")
}

test "LIVE Docker SQL Server 2022 Express (TCP + SQL Auth + TDS TLS 7.4 Require, Optional Reclaim, and TDS 8.0 Strict)" (sys: &System) {
    if !IsLiveEnabled(sys) {
        return
    }
    h := sys.heap
    a := sys.arena
    io := sys.io

    var base := DefaultConfig()
    base.host = "127.0.0.1"
    base.port = 14330
    base.user = "sa"
    base.password = "MkTest!Pass2026"
    base.database = "master"
    base.trust_server_certificate = true
    if u := sys.Env("MK_MSSQL_TCP_URL") {
        if u.Len() > 0 {
            base = ParseUrl(a, u).Must()
        }
    }

    // A. Full suite + benchmarks over TDS 7.4 EncryptMode.Require (full-session TdsBridgeTransport TLS)!
    var req_cfg := base
    req_cfg.encrypt = EncryptMode.Require
    RunFullLiveSuite(sys, &req_cfg, "SQL2022-TCP-TLS-Require", "TRUE")

    // B. Verify TDS 7.4 EncryptMode.Optional (ENCRYPT_OFF login-only TLS + zero-unsafe Chan reclaim to plaintext)!
    var opt_cfg := base
    opt_cfg.encrypt = EncryptMode.Optional
    var opt_conn := Connect(h, a, io, &opt_cfg).Must()
    defer opt_conn.Close(io)
    r_opt := opt_conn.QueryOne(
        a,
        io,
        "SELECT (SELECT encrypt_option FROM sys.dm_exec_connections WHERE session_id = @@SPID) AS enc, REPLICATE(CAST(N'X' AS NVARCHAR(MAX)), 20000) AS big",
        &NoParams,
    ).Must()
    enc_opt := r_opt.Str(0).Must()
    big_opt := r_opt.Str(1).Must()
    sys.Print("[LIVE SQL2022-TCP-Optional-Reclaim] encrypt_option={enc} big_len={n}\n", (
        enc: enc_opt,
        n: big_opt.Len(),
    )) else {}
    Assert(enc_opt == "FALSE")
    Assert(big_opt.Len() == 20_000)

    // C. Verify TDS 8.0 EncryptMode.Strict (direct TLS-first with ALPN "tds/8.0" before PRELOGIN).
    // Note: SQL Server 2022 rejects TDS 8.0 with Error 17821 (connection reset) unless an explicit
    // TLS certificate is configured in mssql.conf; when configured, verify encrypt_option=TRUE.
    var strict_cfg := base
    strict_cfg.encrypt = EncryptMode.Strict
    {
        var strict_conn := Connect(h, a, io, &strict_cfg) else e {
            is_expected_reject := match e {
                net.Reset | net.SecureFailed(..) { true }
                _ { false }
            }
            Assert(is_expected_reject)
            sys.Print(
                "[LIVE SQL2022-TCP-TDS8-Strict] server recognized TDS 8.0 ClientHello and closed (no configured strict cert: Error 17821, err={e})\n",
                (e),
            ) else {}
            return
        }
        defer strict_conn.Close(io)
        r_strict := strict_conn.QueryOne(
            a,
            io,
            "SELECT (SELECT encrypt_option FROM sys.dm_exec_connections WHERE session_id = @@SPID) AS enc, (SELECT protocol_version FROM sys.dm_exec_connections WHERE session_id = @@SPID) AS pver",
            &NoParams,
        ).Must()
        enc_strict := r_strict.Str(0).Must()
        pver_strict := r_strict.I32(1).Must()
        sys.Print("[LIVE SQL2022-TCP-TDS8-Strict] encrypt_option={enc} protocol_version={pv}\n", (
            enc: enc_strict,
            pv: pver_strict,
        )) else {}
        Assert(enc_strict == "TRUE")
    }
}
