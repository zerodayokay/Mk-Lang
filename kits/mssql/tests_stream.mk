// Why: packet cuts, nulls, procedure outputs and the last DONE all
// matter when a connection goes back to a pool.
//
// What: simulated peers for incremental and materialized queries.
//
// How: the test selects the response by batch name. Compare ordered
// events, count client allocations separately and issue a second query.

import std.mem
import std.net
import std.sim
import std.time

StreamConfig(): Config {
    var cfg := DefaultConfig()
    cfg.host = "127.0.0.1"
    cfg.port = 14340
    cfg.user = "sim"
    cfg.database = "simdb"
    cfg.encrypt = EncryptMode.Disable
    cfg.packet_size = 512
    return cfg
}

StreamReply(a: &Arena, c: &net.Conn, io: Io, sql: str): Error!void {
    if sql == "ROWS_CUT" || sql == "ROWS_TYPE" {
        data := try MockMultiResultResp(a)
        var pkt: [9]u8 = [PktTabularResult, 0, 0, 9, 0, 0, 1, 0, 0]
        for i in 0..data.Len() {
            pkt[8] = data[i]
            if sql == "ROWS_TYPE" && i == 1 {
                pkt[0] = PktSqlBatch
            }
            if i == data.Len() - 1 {
                pkt[1] = StatusEom
            }
            try c.WriteAll(io, &pkt)
            pkt[6] = pkt[6] +% 1
        }
        return
    }
    var out := List[u8].New(a)
    if sql == "ROWS_BIG" || sql == "ROWS_UNKNOWN" || sql == "ROWS_MISMATCH" {
        try out.Extend(b"\x81\x01\x00\x00\x00\x00\x00\x01\x00\xa5\xff\xff\x01b\x00\xd1")
        n := 262145
        total: u64 = if sql == "ROWS_UNKNOWN" { 0xFFFF_FFFF_FFFF_FFFE } else { Cast[u64](n) }
        try PushU64LE(mut out, total)
        try PushU32LE(mut out, 1)
        try out.Push(b'm')
        if sql != "ROWS_MISMATCH" {
            try PushU32LE(mut out, Cast[u32](n - 1))
            for i in 1..n {
                try out.Push(Trunc[u8](i + 7))
            }
        }
        try PushU32LE(mut out, 0)
        try WriteCount(mut out, TokDone, DoneCount, 1)
    } else if sql == "ROWS_LONG" || sql == "ROWS_SHORT" || sql == "ROWS_LAST" {
        try out.Extend(b"\x81\x01\x00\x00\x00\x00\x00\x00\x00\x38\x01x\x00")
        n := if sql == "ROWS_LONG" { 4096 } else { 2 }
        for i in 0..n {
            try out.Push(TokRow)
            try PushU32LE(mut out, Cast[u32](i))
        }
        if sql == "ROWS_LAST" {
            // The caller must see both rows before the peer sends DONE.
            var pkt: [8]u8 = [PktTabularResult, 0, 0, 0, 0, 0, 1, 0]
            PutU16BE(mut pkt, 2, Cast[u16](out.Len() + 8))
            try c.WriteAll(io, &pkt)
            try c.WriteAll(io, out.Items())
            var end: [1]u8 = [0]
            _ = try c.Read(io, mut end)
            return
        }
        try WriteCount(mut out, TokDone, DoneCount, Cast[u64](n))
    } else if sql == "ROWS_WIDE" {
        try out.Push(TokColMetadata)
        try PushU16LE(mut out, 256)
        for _ in 0..256 {
            try out.Extend(b"\x00\x00\x00\x00\x00\x00\x38\x01x\x00")
        }
        try out.Push(TokRow)
        for i in 0..256 {
            try PushU32LE(mut out, Cast[u32](i))
        }
        try WriteCount(mut out, TokDone, DoneCount, 1)
    } else if sql == "ROWS_OVERFLOW" {
        try WriteCount(mut out, TokDoneInProc, DoneCount | DoneMore, 0x7FFF_FFFF_FFFF_FFFF)
        try WriteCount(mut out, TokDoneProc, DoneCount, 1)
    } else if sql == "ROWS_ORPHAN" {
        try out.Push(TokRow)
        try WriteCount(mut out, TokDone, 0, 0)
    } else if sql == "ROWS_SUFFIX" {
        try WriteCount(mut out, TokDone, 0, 0)
        try WriteCount(mut out, TokDone, DoneCount, 1)
    } else if sql == "ROWS_MISSING_ERROR" {
        try WriteCount(mut out, TokDone, DoneError, 0)
    } else {
        try WriteCount(mut out, TokDoneInProc, DoneCount | DoneMore, 7)
        try out.Extend(b"\x81\x01\x00\x00\x00\x00\x00\x00\x00\x38\x01x\x00")
        try WriteCount(mut out, TokDoneInProc, DoneMore, 0)
        try out.Extend(b"\xe3\x05\x00\x01\x01z\x00\x00")
        try out.Push(if sql == "ROWS_LATE" { TokError } else { TokInfo })
        try out.Extend(b"\x10\x00\x43\x0a\x00\x00\x01\x0e\x01\x00X\x00\x00\x00\x07\x00\x00\x00")
        if sql == "ROWS_LATE" {
            try WriteCount(mut out, TokDone, DoneError, 0)
        } else {
            try out.Extend(try MockProcResp(a))
        }
    }
    try WriteTdsMessage(a, c, io, PktTabularResult, 0, 512, out.Items())
}

test "TDS-Stream every byte split, multiple results and copied fields" (sys: &System) {
    var simdb := sim.Sim.New(sys.arena, 123).Must()
    defer simdb.Free()
    io := simdb.Io()
    h := sys.heap
    a := sys.arena
    l := net.Listen(io, "127.0.0.1:14340").Must()
    defer l.Close()
    m := MockMetrics.New()
    cfg := StreamConfig()
    scope srv := io.Scope() {
        srv.go MockAcceptLoop(h, io, &l, &m, 512)
        var c := Connect(h, a, io, &cfg).Must()
        var meta := a.Sub().Must()
        counted := mem.Counting.New(h.Alloc())
        var row := Arena.NewIn(counted.Alloc()).Must()
        var stream := c.Stream(&meta, io, "ROWS_CUT", &NoParams, 128).Must()
        var n := 0
        var saved: ?Row = none
        for item := stream.Next(&row, io).Must() {
            match item {
                .Begin(cols) {
                    Assert(n == 0 && cols[0].name == "id" || n == 3 && cols[1].name == "label")
                }
                .Data(row: data) {
                    if n == 1 {
                        Assert(data.I32(0).Must() == 42)
                    } else {
                        Assert(n == 4 && data.IsNull(0) && data.Str(1).Must() == "ok")
                        saved = some(data.Copy(a).Must())
                    }
                }
                .End(rows_affected: count) { Assert((n == 2 || n == 5) && count == 1) }
                _ { Assert(false) }
            }
            n += 1
            row.Reset()
        }
        Assert(n == 6 && stream.RowsAffected() == 2)
        Assert(stream.Next(&row, io).Must().IsNone())
        stream.Finish(io).Must()
        stream.Close()
        row.Free()
        meta.Free()
        Assert(counted.Live() == 0)
        copy := saved.Must()
        Assert(copy.cols[1].name == "label" && copy.Str(1).Must() == "ok" && copy.IsNull(0))
        c.Ping(a, io).Must()
        c.Close(io)
        srv.Cancel()
    }
}

test "TDS-Stream empty sets, info, procedures and errors are ordered" (sys: &System) {
    var simdb := sim.Sim.New(sys.arena, 354).Must()
    defer simdb.Free()
    io := simdb.Io()
    h := sys.heap
    a := sys.arena
    l := net.Listen(io, "127.0.0.1:14340").Must()
    defer l.Close()
    m := MockMetrics.New()
    cfg := StreamConfig()
    scope srv := io.Scope() {
        srv.go MockAcceptLoop(h, io, &l, &m, 512)
        var c := Connect(h, a, io, &cfg).Must()
        var stream := c.Stream(a, io, "ROWS_MIX", &NoParams, 128).Must()
        var n := 0
        for item := stream.Next(a, io).Must() {
            match item {
                .Count(rows_affected) { Assert(n == 0 && rows_affected == 7) }
                .Begin(cols) { Assert(n == 1 && cols[0].name == "x") }
                .End(rows_affected) { Assert(n == 2 && rows_affected == 0) }
                .Info(info) { Assert(n == 3 && info.message == "X" && info.line == 7) }
                .Status(code) { Assert(n == 4 && code == 7) }
                .Output(param) {
                    Assert(n == 5 && param.name == "@out")
                    match param.value {
                        .I32(v) { Assert(v == 99) }
                        _ { Assert(false) }
                    }
                }
                _ { Assert(false) }
            }
            n += 1
        }
        Assert(n == 6 && stream.RowsAffected() == 7)
        stream.Close()
        Assert(c.Database() == "z")
        p := [NamedParam(name: "out", value: Param.I32(v: 0), output: true)]
        var proc := c.StreamProc(a, io, "dbo.usp_sim", &p, 128).Must()
        match proc.Next(a, io).Must().Must() {
            .Status(code) { Assert(code == 7) }
            _ { Assert(false) }
        }
        match proc.Next(a, io).Must().Must() {
            .Output(param) { Assert(param.name == "@out") }
            _ { Assert(false) }
        }
        proc.Finish(io).Must()
        proc.Close()
        var late := c.Stream(a, io, "ROWS_LATE", &NoParams, 128).Must()
        Assert(late.Next(a, io).Must().IsSome())
        var reported := false
        late.Finish(io) else e {
            reported = IsUniqueViolation(&e) && ErrorMessage(&e) == "X"
        }
        late.Close()
        Assert(reported && c.IsHealthy())
        c.Ping(a, io).Must()
        var tx := c.Begin(a, io).Must()
        params := [Param.I32(v: 123)]
        var early := tx.Stream(a, io, "SELECT @p1", &params, 128).Must()
        Assert(early.Next(a, io).Must().IsSome())
        early.Finish(io).Must()
        early.Close()
        tx.Commit(a, io).Must()
        Assert(m.rpc_sp_executesql.Load() == 1 && m.rpc_call_proc.Load() == 1)
        Assert(m.tx_desc_seen.Load() >= 1)
        c.Close(io)
        srv.Cancel()
    }
}

test "TDS-Stream one-row arena and packet storage stay bounded" (sys: &System) {
    var simdb := sim.Sim.New(sys.arena, 357).Must()
    defer simdb.Free()
    io := simdb.Io()
    h := sys.heap
    a := sys.arena
    l := net.Listen(io, "127.0.0.1:14340").Must()
    defer l.Close()
    m := MockMetrics.New()
    cfg := StreamConfig()
    scope srv := io.Scope() {
        srv.go MockAcceptLoop(h, io, &l, &m, 512)
        var c := Connect(h, a, io, &cfg).Must()
        var peak := 0
        for sql in ["ROWS_SHORT", "ROWS_LONG"] {
            old := mem.Counting.New(h.Alloc())
            var buf := Arena.NewIn(old.Alloc()).Must()
            rows := c.Query(&buf, io, sql, &NoParams).Must()
            want := rows.Len()
            Assert(want == (if sql == "ROWS_SHORT" { 2 } else { 4096 }))
            buf.Free()
            Assert(old.Live() == 0)
            counted := mem.Counting.New(h.Alloc())
            var storage := Arena.NewIn(counted.Alloc()).Must()
            var one := Arena.NewIn(counted.Alloc()).Must()
            var stream := c.Stream(&storage, io, sql, &NoParams, 13).Must()
            var n := 0
            for item := stream.Next(&one, io).Must() {
                match item {
                    .Data(row) {
                        Assert(row.I32(0).Must() == Cast[i32](n))
                        n += 1
                    }
                    _ {}
                }
                one.Reset()
            }
            Assert(n == want && stream.RowsAffected() == i64(n))
            stream.Close()
            one.Free()
            storage.Free()
            Assert(counted.Live() == 0)
            sys.Print(
                "TDS rows={n} buffered={before} stream={after}\n",
                (n, before: old.Peak(), after: counted.Peak()),
            ).Must()
            if sql == "ROWS_SHORT" {
                peak = counted.Peak()
            } else {
                Assert(peak == counted.Peak() && peak < 24576 && old.Peak() > peak * 4)
            }
        }
        c.Close(io)
        srv.Cancel()
    }
}

test "TDS-Stream PLP bytes go directly to bounded result storage" (sys: &System) {
    var simdb := sim.Sim.New(sys.arena, 756).Must()
    defer simdb.Free()
    io := simdb.Io()
    h := sys.heap
    a := sys.arena
    l := net.Listen(io, "127.0.0.1:14340").Must()
    defer l.Close()
    m := MockMetrics.New()
    cfg := StreamConfig()
    scope srv := io.Scope() {
        srv.go MockAcceptLoop(h, io, &l, &m, 512)
        var c := Connect(h, a, io, &cfg).Must()
        for sql in ["ROWS_BIG", "ROWS_UNKNOWN"] {
            measured := mem.Counting.New(h.Alloc())
            var meta := Arena.NewIn(measured.Alloc()).Must()
            var one := a.Sub().Must()
            var stream := c.Stream(&meta, io, sql, &NoParams, 262166).Must()
            Assert(stream.Next(&one, io).Must().IsSome())
            one.Reset()
            data := match stream.Next(&one, io).Must().Must() {
                .Data(row) { row }
                _ { Panic("missing large row") }
            }
            bytes := data.Bytes(0).Must()
            Assert(bytes.Len() == 262145 && bytes[0] == b'm')
            for i in 1..bytes.Len() {
                Assert(bytes[i] == Trunc[u8](i + 7))
            }
            kept := data.Copy(a).Must()
            one.Free()
            Assert(stream.packets.token.Len() == 21)
            stream.Finish(io).Must()
            stream.Close()
            meta.Free()
            Assert(measured.Live() == 0 && measured.Peak() < 24576)
            Assert(kept.cols[0].name == "b" && kept.Bytes(0).Must()[262144] == 7)
            c.Ping(a, io).Must()
        }
        c.Close(io)
        srv.Cancel()
    }
}

test "TDS-Stream invalid frames end iteration and are discarded" (sys: &System) {
    var simdb := sim.Sim.New(sys.arena, 722).Must()
    defer simdb.Free()
    io := simdb.Io()
    h := sys.heap
    a := sys.arena
    l := net.Listen(io, "127.0.0.1:14340").Must()
    defer l.Close()
    m := MockMetrics.New()
    cfg := StreamConfig()
    scope srv := io.Scope() {
        srv.go MockAcceptLoop(h, io, &l, &m, 512)
        for sql in [
            "ROWS_TYPE",
            "ROWS_ORPHAN",
            "ROWS_OVERFLOW",
            "ROWS_SUFFIX",
            "ROWS_MISSING_ERROR",
            "ROWS_MISMATCH",
            "TRUNCATED_NO_DONE",
            "ROWS_BIG",
            "ROWS_SHORT",
        ] {
            var c := Connect(h, a, io, &cfg).Must()
            limit := if sql == "ROWS_SHORT" { 12 } else { 262165 }
            var stream := c.Stream(a, io, sql, &NoParams, limit).Must()
            var bad := false
            stream.Finish(io) else e {
                bad = match e {
                    Protocol(..) { true }
                    _ { false }
                }
            }
            Assert(bad)
            var closed := false
            _ = stream.Next(a, io) else e {
                closed = match e {
                    Closed { true }
                    _ { false }
                }
            }
            Assert(closed)
            stream.Close()
            Assert(c.IsBroken())
            c.Close(io)
        }
        var c := Connect(h, a, io, &cfg).Must()
        var refused := false
        for _ in 0..1 {
            invalid := c.Stream(a, io, "ROWS_SHORT", &NoParams, 0) else e {
                refused = match e {
                    Protocol(..) { true }
                    _ { false }
                }
                break
            }
            invalid.Close()
        }
        Assert(refused && c.IsHealthy())
        c.Ping(a, io).Must()
        c.Close(io)
        srv.Cancel()
    }
}

test "TDS-Stream cancellation before and after rows and pool reuse" (sys: &System) {
    var simdb := sim.Sim.New(sys.arena, 928).Must()
    defer simdb.Free()
    io := simdb.Io()
    h := sys.heap
    a := sys.arena
    l := net.Listen(io, "127.0.0.1:14340").Must()
    defer l.Close()
    m := MockMetrics.New()
    cfg := StreamConfig()
    scope srv := io.Scope() {
        srv.go MockAcceptLoop(h, io, &l, &m, 512)
        var pcfg := DefaultPoolConfig(cfg)
        pcfg.max_conns = 1
        pool := Pool.Open(h, a, io, &pcfg).Must()
        defer pool.Close(io)
        var lease := pool.Acquire(a, io).Must()
        var wait := lease.Conn().Stream(a, io, "WAIT_SLOW", &NoParams, 128).Must()
        var ack := false
        scope deadline := io.Scope() {
            deadline.CancelAfter(time.Millis(10))
            _ = wait.Next(a, io) else e {
                ack = match e {
                    CanceledByAttn { true }
                    _ { false }
                }
            }
        }
        wait.Close()
        Assert(ack && m.attns_seen.Load() == 1 && lease.Conn().IsHealthy())
        lease.Conn().Ping(a, io).Must()
        lease.Release(io)
        for sql in ["ROWS_SHORT", "ROWS_LAST", "PARTIAL_SLOW"] {
            var pc := pool.Acquire(a, io).Must()
            logins := m.logins.Load()
            var stream := pc.Conn().Stream(a, io, sql, &NoParams, 128).Must()
            if sql == "ROWS_SHORT" {
                Assert(stream.Next(a, io).Must().IsSome())
            } else {
                var canceled := false
                var events := 0
                scope deadline := io.Scope() {
                    deadline.CancelAfter(time.Millis(10))
                    for {
                        value := stream.Next(a, io) else e {
                            canceled = match e {
                                Canceled { true }
                                _ { false }
                            }
                            break
                        }
                        if value.IsNone() {
                            break
                        }
                        events += 1
                    }
                }
                Assert(canceled)
                Assert(events == (if sql == "ROWS_LAST" { 3 } else { 0 }))
            }
            stream.Close()
            Assert(pc.Conn().IsBroken() && m.attns_seen.Load() == 1)
            pc.Release(io)
            var next := pool.Acquire(a, io).Must()
            Assert(m.logins.Load() == logins + 1)
            var early := next.Conn().Stream(a, io, "ROWS_SHORT", &NoParams, 64).Must()
            early.Finish(io).Must()
            early.Close()
            Assert(next.Conn().IsHealthy())
            next.Release(io)
        }
        Assert(m.resets_seen.Load() >= 3)
        srv.Cancel()
    }
}

test "TDS-Stream materialized results also require a complete successful response" (sys: &System) {
    var simdb := sim.Sim.New(sys.arena, 82).Must()
    defer simdb.Free()
    io := simdb.Io()
    h := sys.heap
    a := sys.arena
    l := net.Listen(io, "127.0.0.1:14340").Must()
    defer l.Close()
    m := MockMetrics.New()
    cfg := StreamConfig()
    scope srv := io.Scope() {
        srv.go MockAcceptLoop(h, io, &l, &m, 512)
        var bad := 0
        for sql in ["ROWS_TYPE", "ROWS_MISSING_ERROR", "ROWS_SUFFIX"] {
            var c := Connect(h, a, io, &cfg).Must()
            var rejected := false
            _ = c.Query(a, io, sql, &NoParams) else e {
                rejected = match e {
                    Protocol(..) { true }
                    _ { false }
                }
            }
            sys.Print("check {sql} rejected={rejected}\n", (sql, rejected)).Must()
            if rejected && c.IsBroken() {
                bad += 1
            }
            c.Close(io)
        }
        Assert(bad == 3)
        srv.Cancel()
    }
}

test "TDS-Stream refusal at each growing allocation releases storage" (sys: &System) {
    var simdb := sim.Sim.New(sys.arena, 559).Must()
    defer simdb.Free()
    io := simdb.Io()
    h := sys.heap
    a := sys.arena
    l := net.Listen(io, "127.0.0.1:14340").Must()
    defer l.Close()
    m := MockMetrics.New()
    cfg := StreamConfig()
    scope srv := io.Scope() {
        srv.go MockAcceptLoop(h, io, &l, &m, 512)
        for persistent in [false, true] {
            var reached := false
            // Requests zero and one create the two arenas.
            for at in 2..40 {
                measured := mem.Counting.New(h.Alloc())
                failer := if persistent {
                    mem.Failing.NewFrom(measured.Alloc(), at)
                } else {
                    mem.Failing.New(measured.Alloc(), at)
                }
                var query := Arena.NewIn(failer.Alloc()).Must()
                var rowspace := Arena.NewIn(failer.Alloc()).Must()
                var c := Connect(h, a, io, &cfg).Must()
                // A large negotiated packet needs scratch before the first write.
                c.packet_size = 8192
                c.reset_pending = true
                match c.Stream(&query, io, "ROWS_WIDE", &NoParams, 4096) {
                    err(e) {
                        match e {
                            OutOfMemory {}
                            _ { Assert(false) }
                        }
                        Assert(failer.Failed() > 0 && c.IsHealthy() && c.reset_pending)
                        c.Ping(a, io).Must()
                        Assert(!c.reset_pending)
                    }
                    ok(stream) {
                        var rows := stream
                        var accepted := false
                        var refused := false
                        for {
                            item := rows.Next(&rowspace, io) else e {
                                refused = match e {
                                    OutOfMemory { true }
                                    _ { false }
                                }
                                break
                            }
                            event := item else break
                            match event {
                                .Data(row) {
                                    accepted = row.I32(255).Must() == 255
                                }
                                _ {}
                            }
                            rowspace.Reset()
                        }
                        rows.Close()
                        if refused {
                            Assert(failer.Failed() > 0 && c.IsBroken())
                        } else {
                            Assert(accepted && failer.Failed() == 0 && c.IsHealthy())
                            c.Ping(a, io).Must()
                            sys.Print(
                                "TDS refusals={n} persistent={persistent}\n",
                                (n: at - 2, persistent),
                            ).Must()
                            reached = true
                        }
                    }
                }
                c.Close(io)
                rowspace.Free()
                query.Free()
                Assert(measured.Live() == 0 && measured.Bytes() == 0)
                if reached {
                    Assert(at > 2)
                    break
                }
            }
            Assert(reached)
        }
        srv.Cancel()
    }
}

test "TDS-Stream name conversion at the local storage boundary" (sys: &System) {
    var buf: [512]u8 = [0; 512]
    for n in [255, 256] {
        for i in 0..n {
            PutU16LE(mut buf, 2 * i, 0x03A3)
        }
        PutU16LE(mut buf, 2 * n - 4, 0xD83D)
        PutU16LE(mut buf, 2 * n - 2, 0xDE80)
        text := try DecodeUtf16LE(sys.arena, buf[..2 * n])
        Assert(text.StartsWith("ΣΣ") && text.EndsWith("🚀") && text.Len() == 2 * n)
        PutU16LE(mut buf, 2 * n - 2, 0)
        var invalid := false
        _ = DecodeUtf16LE(sys.arena, buf[..2 * n]) else e {
            invalid = match e {
                Protocol(..) { true }
                _ { false }
            }
        }
        Assert(invalid)
    }
}
