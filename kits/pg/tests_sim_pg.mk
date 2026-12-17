// Why: every PostgreSQL v3.0 wire flow (SSL negotiation, SCRAM-SHA-256/MD5/
// cleartext auth + hostile downgrade/bypass attacks, Extended Query, LRU
// prepared statement cache + eviction, pipelining beyond max_prepared,
// mid-stream tainting, transactions + savepoints + onerr rollback, COPY IN/OUT,
// LISTEN/NOTIFY, CancelRequest, and concurrent Pool) must be tested
// deterministically offline under std.sim without requiring a live server.
//
// What: offline std.sim test suites exercising every client, security, and pool
// code path against MockPgServer (defined in tests_sim_mock.mk).
//
// How: each test spins up MockServerLoop on a simulated loopback TCP port and
// drives Conn / Pipeline / Tx / CopyIn / CopyOut / Pool against it.

import std.atomic
import std.net
import std.sim
import std.time

test "PG-Sim-Auth SSLRequest fallback/rejection, SCRAM-SHA-256 (valid + tampered + bypass/downgrade), MD5, Cleartext" (sys: &System) {
    // 1. SCRAM-SHA-256 + SSLRequest 'N' fallback (SslMode.Prefer) + SslMode.Require rejection
    {
        var sm := sim.Sim.New(sys.arena, 101).Must()
        defer sm.Free()
        io := sm.Io()
        mc := MockCounters.New()
        mcfg := mc.Config(10, "scram-secret-password", 2, false)
        scope sc := io.Scope() {
            sc.go MockServerLoop(sys.heap, io, "127.0.0.1:15432", mcfg)
            WaitReady(io, &mc.ready)

            // Prefer mode falls back cleanly when server answers 'N'
            cfg_pref := Config(
                host: "127.0.0.1",
                port: 15432,
                user: "alice",
                password: "scram-secret-password",
                database: "testdb",
                ssl_mode: SslMode.Prefer,
                ..zero
            )
            var conn := Connect(sys.heap, sys.arena, io, &cfg_pref).Must()
            Assert(!conn.IsTls())
            Assert(conn.BackendPid() == 4242)
            Assert(conn.ServerParam("server_version").Must() == "17.12-sim")
            conn.Ping(io).Must()
            conn.Close(io)

            // Require mode MUST fail with SslRequired when server answers 'N'
            cfg_req := Config(
                host: "127.0.0.1",
                port: 15432,
                user: "alice",
                password: "scram-secret-password",
                database: "testdb",
                ssl_mode: SslMode.Require,
                ..zero
            )
            var got_ssl_req := false
            match Connect(sys.heap, sys.arena, io, &cfg_req) {
                ok(c) {
                    c.Abandon()
                    Assert(false)
                }
                err(e) {
                    got_ssl_req = match e {
                        SslRequired { true }
                        _ { false }
                    }
                }
            }
            Assert(got_ssl_req)
        }
    }

    // 2. Hostile auth attacks MUST fail cleanly in BOTH Connect and ConnectTransport:
    //    11 = tampered server sig, 12 = premature AuthOk (skip 11+12),
    //    13 = premature AuthOk (skip 12), 14 = premature 'Z' without AuthOk,
    //    15 = SCRAM->MD5 downgrade, 16 = SCRAM->Cleartext downgrade,
    //    17 = premature 'Z' mid-SCRAM.
    for mode in [11, 12, 13, 14, 15, 16, 17] {
        var sm := sim.Sim.New(sys.arena, Cast[u64](110 + mode)).Must()
        defer sm.Free()
        io := sm.Io()
        mc := MockCounters.New()
        mcfg := mc.Config(mode, "pw", 2, false)
        port := Trunc[u16](15500 + mode)
        addr := sys.arena.Fmt("127.0.0.1:{p}", (p: port)).Must()
        scope sc := io.Scope() {
            sc.go MockServerLoop(sys.heap, io, addr, mcfg)
            WaitReady(io, &mc.ready)
            cfg := Config(
                host: "127.0.0.1",
                port,
                user: "u",
                password: "pw",
                database: "d",
                ssl_mode: SslMode.Disable,
                ..zero
            )
            // Path A: RunStartupHandshake (via Connect)
            var got_err_a := false
            match Connect(sys.heap, sys.arena, io, &cfg) {
                ok(c) {
                    c.Abandon()
                    Assert(false)
                }
                err(e) {
                    got_err_a = match e {
                        ScramFailed { mode != 14 }
                        AuthFailed(..) { mode == 14 }
                        _ { false }
                    }
                }
            }
            Assert(got_err_a)

            // Path B: RunStartupBorrowed (via ConnectTransport)
            st := net.Dial(io, addr).Must()
            raw := st.Conn()
            var got_err_b := false
            match ConnectTransport(sys.heap, sys.arena, io, raw, &cfg) {
                ok(c) {
                    c.Abandon()
                    Assert(false)
                }
                err(e) {
                    raw.Abandon()
                    got_err_b = match e {
                        ScramFailed { mode != 14 }
                        AuthFailed(..) { mode == 14 }
                        _ { false }
                    }
                }
            }
            Assert(got_err_b)
        }
    }

    // 3. MD5 auth + Cleartext auth
    for mode in [5, 3] {
        var sm := sim.Sim.New(sys.arena, Cast[u64](103 + mode)).Must()
        defer sm.Free()
        io := sm.Io()
        mc := MockCounters.New()
        mcfg := mc.Config(mode, "legacy_pw", 1, false)
        scope sc := io.Scope() {
            sc.go MockServerLoop(sys.heap, io, "127.0.0.1:15434", mcfg)
            WaitReady(io, &mc.ready)
            cfg := Config(
                host: "127.0.0.1",
                port: 15434,
                user: "bob",
                password: "legacy_pw",
                database: "d",
                ssl_mode: SslMode.Disable,
                ..zero
            )
            var conn := Connect(sys.heap, sys.arena, io, &cfg).Must()
            conn.Ping(io).Must()
            conn.Close(io)
        }
    }

    // 4. Reject host > 255 bytes at connect (protects CancelToken.host).
    {
        var sm := sim.Sim.New(sys.arena, 199).Must()
        defer sm.Free()
        var long_host: [256]u8 = [b'a'; 256]
        cfg := Config(
            host: str.From(&long_host).Must(),
            port: 5432,
            user: "u",
            password: "pw",
            database: "d",
            ssl_mode: SslMode.Disable,
            ..zero
        )
        var rej_host := false
        match Connect(sys.heap, sys.arena, sm.Io(), &cfg) {
            ok(c) {
                c.Abandon()
                Assert(false)
            }
            err(e) {
                rej_host = match e {
                    Protocol(..) { true }
                    _ { false }
                }
            }
        }
        Assert(rej_host)
    }
}

test "PG-Sim-Extended LRU statement cache, binary hits, eviction, Prepare, Pipelining (> max_prepared), and tainting" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 202).Must()
    defer sm.Free()
    io := sm.Io()
    mc := MockCounters.New()
    mcfg := mc.Config(10, "pw", 1, false)
    scope sc := io.Scope() {
        sc.go MockServerLoop(sys.heap, io, "127.0.0.1:15435", mcfg)
        WaitReady(io, &mc.ready)

        var lim := DefaultLimits()
        lim.max_prepared = 2
        cfg := Config(
            host: "127.0.0.1",
            port: 15435,
            user: "u",
            password: "pw",
            database: "d",
            ssl_mode: SslMode.Disable,
            limits: lim,
            ..zero
        )
        var conn := Connect(sys.heap, sys.arena, io, &cfg).Must()
        defer conn.Close(io)

        // Run identical query 5 times: 1st parses (text), 2..5 hit cache (binary!)
        for k in 1..6 {
            var ps: [1]Param = [Param.I32(v: Trunc[i32](k))]
            row := conn.QueryOne(sys.arena, io, "SELECT $1 * 2", &ps).Must()
            Assert(row.I32(0).Must() == Trunc[i32](k * 2))
            Assert(row.Str(1).Must() == "ok")
            if k >= 2 {
                // Cache hit requested binary format (1) for OidInt4!
                Assert(row.Cols()[0].format == 1)
            }
        }
        Assert(mc.parse_count.Load() == 1)
        stats := conn.StmtCacheStats()
        Assert(stats.hits == 4 && stats.misses == 1 && stats.evictions == 0)

        // Trigger LRU eviction (capacity = 2) with 2 more distinct SQL queries
        var p1: [1]Param = [Param.I32(v: 10)]
        _ = conn.QueryOne(sys.arena, io, "SELECT $1 * 2 AS q2", &p1).Must()
        _ = conn.QueryOne(sys.arena, io, "SELECT $1 * 2 AS q3", &p1).Must()
        Assert(conn.StmtCacheStats().evictions == 1)
        Assert(mc.close_count.Load() >= 1)

        // Explicit Prepare / QueryPrepared / Deallocate
        var oids: [1]u32 = [OidInt4]
        stmt := conn.Prepare(sys.arena, io, "SELECT $1 * 2 AS prep", &oids).Must()
        var p7: [1]Param = [Param.I32(v: 7)]
        pr := conn.QueryPrepared(sys.arena, io, &stmt, &p7).Must()
        Assert(pr.Len() == 1 && pr.Row(0).I32(0).Must() == 14)
        conn.Deallocate(io, &stmt).Must()

        // Pipeline 25 mixed Exec + Query ops in ONE Sync round-trip
        var pipe := conn.Pipeline()
        for k in 1..26 {
            var pk: [1]Param = [Param.I32(v: Trunc[i32](k))]
            if k % 5 == 0 {
                pipe.PushExec(sys.arena, "SELECT $1 * 2 AS pipe_q", &pk).Must()
            } else {
                pipe.PushQuery(sys.arena, "SELECT $1 * 2 AS pipe_q", &pk).Must()
            }
        }
        Assert(pipe.Len() == 25)
        pres := pipe.Sync(sys.arena, io).Must()
        Assert(pres.Len() == 25)
        for i, item in pres {
            k := i + 1
            match item {
                .Query(rows) {
                    Assert(rows.Len() == 1 && rows.Row(0).I32(0).Must() == Trunc[i32](k * 2))
                }
                .Exec(tag) {
                    Assert(tag.rows_affected == 1)
                }
            }
        }

        // Regression test (Critical #3): pipeline > max_prepared (=2) distinct queries
        // with differing column shapes (ONE_COL vs 2-col), including a pre-cached query
        // evicted mid-pipeline, so SwapRemove can NEVER corrupt cached column metadata!
        var ppre: [1]Param = [Param.I32(v: 50)]
        pre_row := conn.QueryOne(sys.arena, io, "SELECT $1 AS ONE_COL_pre", &ppre).Must()
        Assert(pre_row.Len() == 1 && pre_row.I32(0).Must() == 100)

        var pipe2 := conn.Pipeline()
        // Op 0: pre-cached 1-col hit (will be evicted by later ops in the same pipeline!)
        var q0p: [1]Param = [Param.I32(v: 11)]
        pipe2.PushQuery(sys.arena, "SELECT $1 AS ONE_COL_pre", &q0p).Must()
        // Op 1..6: 6 distinct queries (> max_prepared = 2) alternating 1-col and 2-col shapes!
        batch_sqls: [6]str = [
            "SELECT $1 AS ONE_COL_b1",
            "SELECT $1 AS TWO_COL_b2",
            "SELECT $1 AS ONE_COL_b3",
            "SELECT $1 AS TWO_COL_b4",
            "SELECT $1 AS TWO_COL_b5",
            "SELECT $1 AS ONE_COL_b6",
        ]
        for idx, bsql in batch_sqls {
            var bp: [1]Param = [Param.I32(v: Trunc[i32](20 + idx))]
            pipe2.PushQuery(sys.arena, bsql, &bp).Must()
        }
        // Repeat Op 1's SQL? No, also repeat last query (undescribed hit in same pipeline)
        var brep: [1]Param = [Param.I32(v: 33)]
        pipe2.PushQuery(sys.arena, "SELECT $1 AS ONE_COL_b6", &brep).Must()

        res2 := pipe2.Sync(sys.arena, io).Must()
        Assert(res2.Len() == 8)
        want_cols: [8]int = [1, 1, 2, 1, 2, 2, 1, 1]
        want_vals: [8]i32 = [22, 40, 42, 44, 46, 48, 50, 66]
        for i in 0..8 {
            match res2[i] {
                .Query(rows) {
                    Assert(rows.Len() == 1)
                    r := rows.Row(0)
                    Assert(r.Len() == want_cols[i])
                    Assert(r.I32(0).Must() == want_vals[i])
                    if want_cols[i] == 2 {
                        Assert(r.Str(1).Must() == "ok")
                    }
                }
                .Exec(..) { Assert(false) }
            }
        }
        // Surviving cached entries (TWO_COL_b5 and ONE_COL_b6) MUST retain exact column counts!
        var pchk: [1]Param = [Param.I32(v: 7)]
        r5 := conn.QueryOne(sys.arena, io, "SELECT $1 AS TWO_COL_b5", &pchk).Must()
        Assert(r5.Len() == 2 && r5.I32(0).Must() == 14 && r5.Str(1).Must() == "ok" && r5.Cols()[0].format == 1)
        r6 := conn.QueryOne(sys.arena, io, "SELECT $1 AS ONE_COL_b6", &pchk).Must()
        Assert(r6.Len() == 1 && r6.I32(0).Must() == 14 && r6.Cols()[0].format == 1)

        // Regression test (Critical #2): mid-stream decode error MUST taint the connection
        // BEFORE 'Z' is consumed, and subsequent calls MUST fail with Closed.
        Assert(!conn.IsTainted())
        var bad_failed := false
        _ = conn.ExecSimple(sys.arena, io, "BAD_FRAME") else e {
            bad_failed = match e {
                Protocol(..) { true }
                _ { false }
            }
            ExecTag(tag: "", rows_affected: 0)
        }
        Assert(bad_failed && conn.IsTainted())
        var closed_after := false
        conn.Ping(io) else e {
            closed_after = match e {
                Closed { true }
                _ { false }
            }
        }
        Assert(closed_after)
    }
}

HelperTxAbort(conn: mut Conn, a: &Arena, io: Io): Error!void {
    var tx := try conn.Begin(a, io)
    onerr tx.RollbackOrIgnore(io)
    _ = try tx.ExecSimple(a, io, "ERR_UNIQUE")
    try tx.Commit(a, io)
}

test "PG-Sim-Tx-Copy-Listen-Cancel transactions, savepoints, COPY IN/OUT, LISTEN/NOTIFY, Cancel" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 303).Must()
    defer sm.Free()
    io := sm.Io()
    mc := MockCounters.New()
    mcfg := mc.Config(0, "", 2, true)
    scope sc := io.Scope() {
        sc.go MockServerLoop(sys.heap, io, "127.0.0.1:15436", mcfg)
        WaitReady(io, &mc.ready)

        cfg := Config(
            host: "127.0.0.1",
            port: 15436,
            user: "u",
            password: "",
            database: "d",
            ssl_mode: SslMode.Disable,
            ..zero
        )
        var conn := Connect(sys.heap, sys.arena, io, &cfg).Must()
        defer conn.Close(io)

        // 1. Transaction + Savepoint + RollbackTo + ReleaseSavepoint + Commit
        {
            var tx := conn.BeginOpts(
                sys.arena,
                io,
                TxOptions(isolation: Isolation.Serializable, ..zero),
            ).Must()
            tx.Savepoint(sys.arena, io, "sp1").Must()
            tx.RollbackTo(sys.arena, io, "sp1").Must()
            tx.ReleaseSavepoint(sys.arena, io, "sp1").Must()
            tx.Commit(sys.arena, io).Must()
        }
        Assert(conn.TxStatus() == b'I')

        // 2. onerr RollbackOrIgnore triggers automatic ROLLBACK on SQL error!
        var got_uniq := false
        HelperTxAbort(mut conn, sys.arena, io) else e {
            got_uniq = IsUniqueViolation(e)
        }
        Assert(got_uniq)
        Assert(mc.tx_rollbacks.Load() == 1)
        Assert(conn.TxStatus() == b'I')

        // 3. COPY IN Finish + COPY IN Abort
        {
            var cin := conn.CopyIn(sys.arena, io, "COPY items FROM STDIN").Must()
            cin.WriteChunk(io, b"1,foo\n2,bar\n").Must()
            cin.WriteChunk(io, b"3,baz\n").Must()
            tag := cin.Finish(sys.arena, io).Must()
            Assert(tag.rows_affected == 3)
        }
        {
            var cin2 := conn.CopyIn(sys.arena, io, "COPY items FROM STDIN").Must()
            cin2.WriteChunk(io, b"bad").Must()
            cin2.Abort(io, "client abort").Must()
            // Connection remains clean & usable after CopyIn.Abort
            conn.Ping(io).Must()
        }

        // 4. COPY OUT streaming chunks
        {
            var cout := conn.CopyOut(sys.arena, io, "COPY items TO STDOUT").Must()
            var chunks := 0
            var total_bytes := 0
            for {
                c := cout.NextChunk(sys.arena, io).Must() else break
                chunks += 1
                total_bytes += c.Len()
            }
            Assert(chunks == 2 && total_bytes == 15)
            cout.Close(io).Must()
        }

        // 5. LISTEN / WaitNotification (buffered notification received during LISTEN!)
        conn.Listen(sys.arena, io, "events").Must()
        n := conn.WaitNotification(sys.arena, io).Must()
        Assert(n.pid == 777 && n.channel == "events" && n.payload == "hello-sim")
        conn.Unlisten(sys.arena, io, "*").Must()

        // 6. Out-of-band CancelRequest dials fresh connection and sends (4242, 998877)
        conn.Cancel(io).Must()
        for mc.cancel_pid.Load() == 0 {
            io.Sleep(time.Millis(1)) else break
        }
        Assert(mc.cancel_pid.Load() == 4242 && mc.cancel_secret.Load() == 998_877)
    }
}

PoolWorkerTask(h: &Heap, io: Io, pool: &Pool, worker_id: int, ok_count: &atomic.AtomicInt) {
    var a := Arena.New(h) else return
    defer a.Free()
    for iter in 0..5 {
        var pc := pool.Acquire(&a, io) else return
        defer pc.Release(io)
        var p: [1]Param = [Param.I32(v: Trunc[i32](worker_id * 10 + iter))]
        row := pc.Conn().QueryOne(&a, io, "SELECT $1 * 2", &p) else return
        got := row.I32(0) else return
        if got == Trunc[i32]((worker_id * 10 + iter) * 2) {
            _ = ok_count.Add(1)
        }
    }
}

test "PG-Sim-Pool concurrent multi-task Pool with semaphore bounding, TryAcquire, and dirty discard" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 404).Must()
    defer sm.Free()
    io := sm.Io()
    mc := MockCounters.New()
    mcfg := mc.Config(10, "pw", 10, false)
    scope sc := io.Scope() {
        sc.go MockServerLoop(sys.heap, io, "127.0.0.1:15437", mcfg)
        WaitReady(io, &mc.ready)

        conn_cfg := Config(
            host: "127.0.0.1",
            port: 15437,
            user: "u",
            password: "pw",
            database: "d",
            ssl_mode: SslMode.Disable,
            ..zero
        )
        pool_cfg := PoolConfig(conn: conn_cfg, max_conns: 2, min_idle: 1, ..zero)
        var pool := NewPool(sys.heap, sys.arena, io, &pool_cfg).Must()
        defer pool.Close(io)

        st0 := pool.Stats(io)
        Assert(st0.max_conns == 2 && st0.idle_conns == 1 && st0.total_created == 1)

        // Saturate both slots and verify TryAcquire returns PoolExhausted!
        {
            var c1 := pool.Acquire(sys.arena, io).Must()
            defer c1.Release(io)
            var c2 := pool.Acquire(sys.arena, io).Must()
            defer c2.Release(io)
            Assert(pool.Stats(io).active_conns == 2)
            var exhausted := false
            match pool.TryAcquire(sys.arena, io) {
                ok(c3) {
                    c3.Discard()
                    Assert(false)
                }
                err(e) {
                    exhausted = match e {
                        PoolExhausted { true }
                        _ { false }
                    }
                }
            }
            Assert(exhausted)
        }

        // 4 concurrent tasks running 5 queries each over max_conns=2 -> 20 successes
        ok_count := atomic.AtomicInt.New(0)
        scope ws := io.Scope() {
            for w in 0..4 {
                ws.go PoolWorkerTask(sys.heap, io, &pool, w, &ok_count)
            }
        }
        Assert(ok_count.Load() == 20)

        // Dirty connection (uncommitted BEGIN) MUST be discarded automatically on Release!
        closed_before := pool.Stats(io).total_closed
        {
            var dirty := pool.Acquire(sys.arena, io).Must()
            defer dirty.Release(io)
            _ = dirty.Conn().ExecSimple(sys.arena, io, "BEGIN").Must()
            Assert(dirty.Conn().TxStatus() == b'T')
        }
        Assert(pool.Stats(io).total_closed == closed_before + 1)
    }
}
