// Why: cardinality checks, early stop and failed reads must leave either
// a synchronized connection or one the pool discards.
//
// What: simulated result sets for both first use and cached execution.
//
// How: the first parameter selects a reply. The server reuses one frame
// per result. A separate allocator counts only client result storage.

import std.mem
import std.net
import std.sim
import std.time
import std.tls

// Compile an ordinary caller against the original error set. Adding
// a limit error to every command would break this forwarding call.
type CommandError =
    ServerError | SslRequired | AuthFailed | ScramFailed | Protocol | TypeMismatch | NoRows | TooManyRows | PoolClosed | PoolExhausted | InvalidUrl | CopyAborted | BadTxState | Closed | net.Error | tls.Error

PingCommand(c: mut Conn, io: Io): CommandError!void {
    try c.Ping(io)
}

MockResult(io: Io, a: &Arena, s: &net.Stream, code: i32, format: i16): bool {
    if code == -910 {
        // Two fields, one NULL, one larger than the pool retirement threshold.
        size := WireShrinkThreshold + 1
        large := a.Slice[u8](10 + size) else return false
        PutBe16(large, 0, 2)
        PutBe32(large, 2, 0xffff_ffff)
        PutBe32(large, 6, Trunc[u32](size))
        large[10] = b'a'
        large[9 + size] = b'z'
        return MockSendFrame(io, a, s, b'D', large[..]) &&
            MockSendCommandComplete(io, a, s, "SELECT 1")
    }
    if code == -908 {
        io.Sleep(time.Millis(50)) else return false
    }
    if code == -909 {
        var huge: [4096]u8 = [0; 4096]
        return MockSendFrame(io, a, s, b'D', &huge)
    }
    n := match code {
        -901 { 0 }
        -902 { 2 }
        -903 { 4096 }
        -904 { 7 }
        _ { 1 }
    }
    // A body costs 13 bytes in text and 16 in binary.
    var data: [16]u8 = [0, 2, 0, 0, 0, 4, 0, 0, 0, 7, 0, 0, 0, 2, b'o', b'k']
    body := if format == 1 { data[..] } else { b"\x00\x02\x00\x00\x00\x017\x00\x00\x00\x02ok" }
    if code == -905 {
        // A valid row with one extra byte after the last column.
        var bad: [17]u8 = [0; 17]
        (mut bad[..body.Len()]).CopyFrom(body)
        return MockSendFrame(io, a, s, b'D', bad[..body.Len() + 1]) &&
            MockSendCommandComplete(io, a, s, "SELECT 1")
    }
    for i in 0..n {
        if code == -904 && i == 3 {
            if !MockSendNotification(io, a, s, 23, "import", "progress") {
                return false
            }
            if !MockSendParamStatus(io, a, s, "application_name", "rows") {
                return false
            }
        }
        if !MockSendFrame(io, a, s, b'D', body) {
            return false
        }
    }
    if code == -906 {
        return MockSendError(io, a, s, "57014", "query canceled", "")
    }
    if code == -907 {
        return false
    }
    tag := a.Fmt("SELECT {n}", (n)) else return false
    return MockSendCommandComplete(io, a, s, tag)
}

RowsConfig(): Config {
    return Config(
        host: "127.0.0.1",
        port: 15452,
        user: "u", password: "", database: "d",
        ssl_mode: SslMode.Disable,
        ..zero
    )
}

const NoColumns: [0]ColDesc = []
const NoValues: [0]?[]u8 = []
const RowsSQL = "SELECT $1, 'ok'"

test "PG-Rows QueryOne and QueryOpt check all rows using one row of storage" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 424).Must()
    defer sm.Free()
    io := sm.Io()
    mc := MockCounters.New()
    cfg := RowsConfig()
    scope sc := io.Scope() {
        sc.go MockServerLoop(sys.heap, io, "127.0.0.1:15452", mc.Config(0, "", 1, false))
        WaitReady(io, &mc.ready)
        var c := Connect(sys.heap, sys.arena, io, &cfg).Must()
        defer c.Close(io)
        empty := [Param.I32(v: -901)]
        Assert(c.QueryOpt(sys.arena, io, RowsSQL, &empty).Must().IsNone())
        var missing := false
        _ = c.QueryOne(sys.arena, io, RowsSQL, &empty) else e {
            missing = match e {
                NoRows { true }
                _ { false }
            }
            Row(cols: &NoColumns, cells: &NoValues)
        }
        Assert(missing)
        for code in [-902, -903] {
            params := [Param.I32(v: Trunc[i32](code))]
            counted := mem.Counting.New(sys.heap.Alloc())
            var a := Arena.NewIn(counted.Alloc()).Must()
            var too_many := false
            _ = c.QueryOne(&a, io, RowsSQL, &params) else e {
                too_many = match e {
                    TooManyRows { true }
                    _ { false }
                }
                Row(cols: &NoColumns, cells: &NoValues)
            }
            Assert(too_many && !c.IsTainted())
            a.Reset()
            too_many = false
            _ = c.QueryOpt(&a, io, RowsSQL, &params) else e {
                too_many = match e {
                    TooManyRows { true }
                    _ { false }
                }
                none
            }
            Assert(too_many && !c.IsTainted())
            a.Free()
            Assert(counted.Live() == 0)
            sys.Print("rows code={code} peak={bytes}\n", (code, bytes: counted.Peak())).Must()
            Assert(counted.Peak() < 16384)
        }
        p := [Param.I32(v: 5)]
        Assert(c.QueryOne(sys.arena, io, RowsSQL, &p).Must().I32(0).Must() == 10)
    }
}

test "PG-Rows reject bytes past the final DataRow field" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 515).Must()
    defer sm.Free()
    io := sm.Io()
    mc := MockCounters.New()
    cfg := RowsConfig()
    scope sc := io.Scope() {
        sc.go MockServerLoop(sys.heap, io, "127.0.0.1:15452", mc.Config(0, "", 1, false))
        WaitReady(io, &mc.ready)
        var c := Connect(sys.heap, sys.arena, io, &cfg).Must()
        defer c.Close(io)
        bad := [Param.I32(v: -905)]
        var refused := false
        _ = c.QueryOne(sys.arena, io, RowsSQL, &bad) else e {
            refused = match e {
                Protocol(..) { true }
                _ { false }
            }
            Row(cols: &NoColumns, cells: &NoValues)
        }
        Assert(refused && c.IsTainted())
    }
}

test "PG-Rows batches stop before a byte boundary and retry a larger row" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 679).Must()
    defer sm.Free()
    io := sm.Io()
    mc := MockCounters.New()
    cfg := RowsConfig()
    scope sc := io.Scope() {
        sc.go MockServerLoop(sys.heap, io, "127.0.0.1:15452", mc.Config(0, "", 1, false))
        WaitReady(io, &mc.ready)
        var c := Connect(sys.heap, sys.arena, io, &cfg).Must()
        defer c.Close(io)
        params := [Param.I32(v: -904)]
        for cost in [13, 16] {
            var meta := Arena.New(sys.heap).Must()
            var a := Arena.New(sys.heap).Must()
            var rows := c.Stream(&meta, io, RowsSQL, &params).Must()
            Assert(rows.Cols().Len() == 2 && rows.Cols()[1].name == "label")
            match rows.NextBatch(&a, io, 0, 10) {
                ok(_) { Assert(false) }
                err(e) { Assert(match e {
                    InvalidBatchLimit { true }
                    _ { false }
                }) }
            }
            match rows.NextBatch(&a, io, 1, cost - 1) {
                ok(_) { Assert(false) }
                err(e) { Assert(match e {
                    BatchTooSmall(need) { need == cost }
                    _ { false }
                }) }
            }
            first := rows.NextBatch(&a, io, 7, cost * 3 - 1).Must()
            Assert(first.Len() == 2 && first.Bytes() == cost * 2)
            keep := first.Row(0).Copy(sys.arena).Must()
            a.Reset()
            second := rows.NextBatch(&a, io, 2, 100).Must()
            Assert(second.Len() == 2 && second.Row(1).Str(1).Must() == "ok")
            a.Reset()
            one := rows.Next(&a, io).Must() else { Panic("missing row") }
            Assert(one.I32(0).Must() == 7)
            a.Reset()
            last := rows.NextBatch(&a, io, 8, cost * 2).Must()
            Assert(last.Len() == 2 && last.Bytes() == cost * 2)
            a.Reset()
            Assert(rows.NextBatch(&a, io, 8, 100).Must().Len() == 0)
            Assert(rows.Next(&a, io).Must().IsNone())
            rows.Close(io).Must()
            a.Free()
            meta.Free()
            Assert(keep.I32(0).Must() == 7 && keep.Str(1).Must() == "ok")
            Assert(keep.Cols()[0].name == "val")
            events := c.DrainNotifications(sys.arena).Must()
            Assert(events.Len() == 1 && events[0].payload == "progress")
            Assert((c.ServerParam("application_name") else { "" }) == "rows")
            PingCommand(mut c, io).Must()
        }
    }
}

test "PG-Rows repeated batches fit the same scratch space and close reports a late error" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 678).Must()
    defer sm.Free()
    io := sm.Io()
    mc := MockCounters.New()
    cfg := RowsConfig()
    scope sc := io.Scope() {
        sc.go MockServerLoop(sys.heap, io, "127.0.0.1:15452", mc.Config(0, "", 1, false))
        WaitReady(io, &mc.ready)
        var c := Connect(sys.heap, sys.arena, io, &cfg).Must()
        defer c.Close(io)
        params := [Param.I32(v: -903)]
        counted := mem.Counting.New(sys.heap.Alloc())
        var a := Arena.NewIn(counted.Alloc()).Must()
        var rows := c.Stream(sys.arena, io, RowsSQL, &params).Must()
        var n := 0
        for {
            batch := rows.NextBatch(&a, io, 32, 800).Must()
            if batch.Len() == 0 {
                break
            }
            for i in 0..batch.Len() {
                Assert(batch.Row(i).I32(0).Must() == 7)
            }
            n += batch.Len()
            a.Reset()
        }
        rows.Close(io).Must()
        a.Free()
        Assert(n == 4096 && counted.Live() == 0 && counted.Peak() < 16384)
        sys.Print("batch rows={n} peak={bytes}\n", (n, bytes: counted.Peak())).Must()
        late := [Param.I32(v: -906)]
        var errors := c.Stream(sys.arena, io, RowsSQL, &late).Must()
        Assert(!errors.Next(sys.arena, io).Must().IsNone())
        var reported := false
        errors.Close(io) else e {
            reported = match e {
                ServerError(..) { true }
                _ { false }
            }
            errors.Abandon()
        }
        Assert(reported && !c.IsTainted())
        c.Ping(io).Must()
        var tx := c.Begin(sys.arena, io).Must()
        var early := tx.Stream(sys.arena, io, RowsSQL, &params).Must()
        Assert(!early.Next(sys.arena, io).Must().IsNone())
        early.Close(io).Must()
        tx.Rollback(sys.arena, io).Must()
        c.Ping(io).Must()
    }
}

test "PG-Rows pool reuses a drained stream and discards abandoned or interrupted results" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 676).Must()
    defer sm.Free()
    io := sm.Io()
    mc := MockCounters.New()
    var cfg := RowsConfig()
    cfg.limits.max_message_bytes = 512
    pool_cfg := PoolConfig(conn: cfg, max_conns: 1, ..zero)
    scope sc := io.Scope() {
        sc.go MockServerLoop(sys.heap, io, "127.0.0.1:15452", mc.Config(0, "", 5, false))
        WaitReady(io, &mc.ready)
        var pool := NewPool(sys.heap, sys.arena, io, &pool_cfg).Must()
        defer pool.Close(io)
        for code in [-904, -902, -907, -908, -909] {
            var lease := pool.Acquire(sys.arena, io).Must()
            params := [Param.I32(v: Trunc[i32](code))]
            var rows := lease.Conn().Stream(sys.arena, io, RowsSQL, &params).Must()
            if code == -904 {
                rows.Close(io).Must()
            } else if code == -902 {
                Assert(!rows.Next(sys.arena, io).Must().IsNone())
                rows.Abandon()
            } else {
                if code == -907 {
                    Assert(!rows.Next(sys.arena, io).Must().IsNone())
                }
                var caught := false
                scope wait := io.Scope() {
                    if code == -908 {
                        wait.CancelAfter(time.Millis(1))
                    }
                    _ = rows.Next(sys.arena, io) else e {
                        caught = match e {
                            Canceled { code == -908 }
                            Closed { code == -907 }
                            Protocol(..) { code == -909 }
                            _ { false }
                        }
                        none
                    }
                }
                Assert(caught)
                rows.Abandon()
            }
            lease.Release(io)
            stats := pool.Stats(io)
            Assert(stats.active_conns == 0)
            if code == -904 {
                Assert(stats.total_created == 1 && stats.total_closed == 0)
            } else {
                Assert(stats.total_created == stats.total_closed)
            }
        }
        var last := pool.Acquire(sys.arena, io).Must()
        last.Conn().Ping(io).Must()
        last.Release(io)
        stats := pool.Stats(io)
        Assert(stats.total_created == 5 && stats.total_closed == 4 && stats.idle_conns == 1)
    }
}

test "PG-Rows refused cell storage ends iteration and frees every partial batch" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 978).Must()
    defer sm.Free()
    io := sm.Io()
    mc := MockCounters.New()
    cfg := RowsConfig()
    scope sc := io.Scope() {
        sc.go MockServerLoop(sys.heap, io, "127.0.0.1:15452", mc.Config(0, "", 24, false))
        WaitReady(io, &mc.ready)
        for persistent in [false, true] {
            var reached := false
            for at in 1..12 {
                counted := mem.Counting.New(sys.heap.Alloc())
                failer := if persistent {
                    mem.Failing.NewFrom(counted.Alloc(), at)
                } else {
                    mem.Failing.New(counted.Alloc(), at)
                }
                var a := Arena.NewIn(failer.Alloc()).Must()
                var c := Connect(sys.heap, sys.arena, io, &cfg).Must()
                defer c.Close(io)
                params := [Param.I32(v: -903)]
                var rows := c.Stream(sys.arena, io, RowsSQL, &params).Must()
                match rows.NextBatch(&a, io, 256, 65536) {
                    ok(batch) {
                        Assert(batch.Len() == 256 && failer.Failed() == 0)
                        rows.Close(io).Must()
                        reached = true
                        c.Ping(io).Must()
                    }
                    err(e) {
                        match e {
                            OutOfMemory {}
                            _ { Assert(false) }
                        }
                        Assert(failer.Failed() > 0)
                        rows.Abandon()
                        Assert(c.IsTainted())
                    }
                }
                a.Free()
                Assert(counted.Live() == 0 && counted.Bytes() == 0)
                if reached {
                    Assert(at > 1)
                    break
                }
            }
            Assert(reached)
        }
        sc.Cancel()
    }
}

test "PG-Rows cache hints preserve LRU, SQL and parameter identity across slot reuse" (sys: &System) {
    // A tiny independent LRU of integer keys. Half the keys share SQL
    // with a different parameter OID. The small hint table must alias.
    var names: [32]str = [""; 32]
    for k in 0..names.Len() {
        names[k] = sys.arena.Fmt("SELECT $1, {k}", (k)).Must()
    }
    counted := mem.Counting.New(sys.heap.Alloc())
    alloc := counted.Alloc()
    for cap in [1, 2, 16, 33] {
        var cache := StmtCache.New(alloc, cap)
        var model: [64]int = [0; 64]
        var n := 0
        var hits: u64 = 0
        var misses: u64 = 0
        var evictions: u64 = 0
        var state: u32 = 717
        for step in 1..4097 {
            state = state *% 1664525 +% 1013904223
            key := if step % 4 == 0 { 11 } else { int(state >> 26) }
            sql := names[key / 2]
            oids := [if key % 2 == 0 { OidInt4 } else { OidInt8 }]
            idx := cache.Lookup(sql, &oids)
            if model[key] != 0 {
                hits += 1
                slot := idx else { Panic("missing entry") }
                e := &cache.entries.Items()[slot]
                Assert(e.sql.Str() == sql && e.param_oids.Items()[0] == oids[0])
            } else {
                misses += 1
                Assert(idx.IsNone())
                if n == cap {
                    evictions += 1
                    var victim := -1
                    for i in 0..model.Len() {
                        if model[i] > 0 && (victim < 0 || model[i] < model[victim]) {
                            victim = i
                        }
                    }
                    oldest := cache.PeekLruVictimName() else { Panic("missing victim") }
                    slot := cache.FindByName(oldest).Must()
                    e := &cache.entries.Items()[slot]
                    Assert(e.sql.Str() == names[victim / 2])
                    Assert(e.param_oids.Items()[0] == (if victim % 2 == 0 { OidInt4 } else { OidInt8 }))
                    model[victim] = 0
                } else {
                    n += 1
                }
                _ = cache.CommitInsert(alloc, sql, &oids, false).Must()
            }
            model[key] = step
            Assert(cache.Len() == n && cache.hits == hits && cache.misses == misses)
            Assert(cache.evictions == evictions)
            if step % 511 == 0 {
                cache.Clear(alloc, false)
                n = 0
                model = Zero()
                Assert(counted.Live() <= 1)
            }
        }
        cache.Free(alloc)
        Assert(counted.Live() == 0)
    }
}

test "PG-Rows largest configured limit reads a wide field and retires the idle buffer" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 801).Must()
    defer sm.Free()
    io := sm.Io()
    mc := MockCounters.New()
    var cfg := RowsConfig()
    cfg.limits.max_message_bytes = 9223372036854775807
    pool_cfg := PoolConfig(conn: cfg, max_conns: 1, ..zero)
    scope sc := io.Scope() {
        sc.go MockServerLoop(sys.heap, io, "127.0.0.1:15452", mc.Config(0, "", 1, false))
        WaitReady(io, &mc.ready)
        var pool := NewPool(sys.heap, sys.arena, io, &pool_cfg).Must()
        defer pool.Close(io)
        var lease := pool.Acquire(sys.arena, io).Must()
        params := [Param.I32(v: -910)]
        var rows := lease.Conn().Stream(sys.arena, io, RowsSQL, &params).Must()
        match rows.NextBatch(sys.arena, io, 2, 512) {
            ok(_) { Assert(false) }
            err(e) {
                match e {
                    BatchTooSmall(need) { Assert(need == WireShrinkThreshold + 11) }
                    _ { Assert(false) }
                }
            }
        }
        row := rows.Next(sys.arena, io).Must().Must()
        text := row.Str(1).Must()
        Assert(row.IsNull(0) && text.Len() == WireShrinkThreshold + 1)
        Assert(text.StartsWith("a") && text.EndsWith("z"))
        rows.Close(io).Must()
        Assert(lease.Conn().wire.rx_buf.Cap() > WireShrinkThreshold)
        lease.Release(io)
        var again := pool.Acquire(sys.arena, io).Must()
        Assert(again.Conn().wire.rx_buf.Cap() <= WireShrinkThreshold)
        again.Conn().Ping(io).Must()
        again.Release(io)
        Assert(pool.Stats(io).total_created == 1)
    }
}
