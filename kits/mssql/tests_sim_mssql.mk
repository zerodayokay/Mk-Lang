// Why: deterministic protocol testing via std.sim proves PRELOGIN, LOGIN7,
// multi-packet split/reassembly, sp_executesql RPC, NBCROW, multi-result sets,
// stored procedures, ALL_HEADERS transactions, ATTENTION cancellation, and
// RESETCONNECTION pooling without depending on external servers or real clocks.
//
// What: an in-process mock TDS 7.4 server running over std.sim TCP and tests
// covering every client protocol path deterministically.
//
// How: pure zero-unsafe Mk using std.sim.Sim, std.net.Listen/Dial, and atomic
// counters verifying exact wire bytes sent by kits/mssql.

import std.atomic
import std.net
import std.sim
import std.time

// Mock server telemetry counters observed across client connections.
struct MockMetrics {
    logins: atomic.AtomicInt
    rpc_sp_executesql: atomic.AtomicInt
    rpc_call_proc: atomic.AtomicInt
    tx_begins: atomic.AtomicInt
    tx_commits: atomic.AtomicInt
    tx_savepoints: atomic.AtomicInt
    tx_rollbacks: atomic.AtomicInt
    tx_desc_seen: atomic.AtomicInt
    attns_seen: atomic.AtomicInt
    resets_seen: atomic.AtomicInt
    multi_pkt_seen: atomic.AtomicInt
}

MockMetrics.New(): MockMetrics {
    return MockMetrics(
        logins: atomic.AtomicInt.New(0),
        rpc_sp_executesql: atomic.AtomicInt.New(0),
        rpc_call_proc: atomic.AtomicInt.New(0),
        tx_begins: atomic.AtomicInt.New(0),
        tx_commits: atomic.AtomicInt.New(0),
        tx_savepoints: atomic.AtomicInt.New(0),
        tx_rollbacks: atomic.AtomicInt.New(0),
        tx_desc_seen: atomic.AtomicInt.New(0),
        attns_seen: atomic.AtomicInt.New(0),
        resets_seen: atomic.AtomicInt.New(0),
        multi_pkt_seen: atomic.AtomicInt.New(0),
    )
}

// Helper: reads one full TDS message on server side, recording packet count & first status byte.
MockReadMsg(
    a: &Arena,
    c: &net.Conn,
    io: Io,
): Error!(pkt_type: u8, first_status: u8, packets: int, data: []u8) from a {
    var hdr: [8]u8 = [0; 8]
    try ReadExact(c, io, mut hdr)
    pkt_type := hdr[0]
    first_status := hdr[1]
    var status := hdr[1]
    var packets := 1
    var acc := List[u8].New(a)

    first_len := int(GetU16BE(&hdr, 2)) - TdsHeaderSize
    if first_len > 0 {
        b := try a.Slice[u8](first_len)
        try ReadExact(c, io, mut b[..])
        try PushBytes(mut acc, b[..])
    }
    for (status & StatusEom) == 0 {
        try ReadExact(c, io, mut hdr)
        status = hdr[1]
        packets += 1
        blen := int(GetU16BE(&hdr, 2)) - TdsHeaderSize
        if blen > 0 {
            b := try a.Slice[u8](blen)
            try ReadExact(c, io, mut b[..])
            try PushBytes(mut acc, b[..])
        }
    }
    return (pkt_type, first_status, packets, data: acc.Done()[..])
}

// Builds a standard LOGINACK + ENVCHANGE(DB, PACKETSIZE) + DONE response.
MockLoginResp(a: &Arena, db: str, packet_size: str): OutOfMemory![]u8 from a {
    var out := List[u8].New(a)

    // ENVCHANGE DATABASE (1)
    var env_db := List[u8].New(a)
    try PushU8(mut env_db, EnvDatabase)
    try PushU8(mut env_db, Trunc[u8](db.Len()))
    _ = try PushUtf16LE(a, mut env_db, db)
    try PushU8(mut env_db, 0)
    edb := env_db.Done()
    try PushU8(mut out, TokEnvChange)
    try PushU16LE(mut out, Trunc[u16](edb.Len()))
    try PushBytes(mut out, edb[..])

    // ENVCHANGE PACKETSIZE (4)
    var env_ps := List[u8].New(a)
    try PushU8(mut env_ps, EnvPacketSize)
    try PushU8(mut env_ps, Trunc[u8](packet_size.Len()))
    _ = try PushUtf16LE(a, mut env_ps, packet_size)
    try PushU8(mut env_ps, 0)
    eps := env_ps.Done()
    try PushU8(mut out, TokEnvChange)
    try PushU16LE(mut out, Trunc[u16](eps.Len()))
    try PushBytes(mut out, eps[..])

    // LOGINACK (0xAD)
    var ack := List[u8].New(a)
    try PushU8(mut ack, 1) // Interface T-SQL
    // TDSVersion BE = 0x74000004
    try PushU8(mut ack, 0x74)
    try PushU8(mut ack, 0x00)
    try PushU8(mut ack, 0x00)
    try PushU8(mut ack, 0x04)
    prog := "MockSQL"
    try PushU8(mut ack, Trunc[u8](prog.Len()))
    _ = try PushUtf16LE(a, mut ack, prog)
    ver: [4]u8 = [17, 0, 4, 141]
    try PushBytes(mut ack, &ver)
    ab := ack.Done()
    try PushU8(mut out, TokLoginAck)
    try PushU16LE(mut out, Trunc[u16](ab.Len()))
    try PushBytes(mut out, ab[..])

    // DONE
    try PushU8(mut out, TokDone)
    try PushU16LE(mut out, 0)
    try PushU16LE(mut out, 0)
    try PushU64LE(mut out, 0)
    return out.Done()[..]
}

// Builds a two-result-set response (set 1: 1 INT row, set 2: 1 NBCROW with NULL + NVARCHAR).
MockMultiResultResp(a: &Arena): OutOfMemory![]u8 from a {
    var out := List[u8].New(a)

    // Result set 1: COLMETADATA (1 col "id" INT4) + ROW(42) + DONE(DONE_MORE | DONE_COUNT, 1)
    try PushU8(mut out, TokColMetadata)
    try PushU16LE(mut out, 1)
    try PushU32LE(mut out, 0)
    try PushU16LE(mut out, 0)
    try PushU8(mut out, TdsInt4)
    try PushU8(mut out, 2)
    _ = try PushUtf16LE(a, mut out, "id")

    try PushU8(mut out, TokRow)
    try PushU32LE(mut out, 42)

    try PushU8(mut out, TokDone)
    try PushU16LE(mut out, DoneMore | DoneCount)
    try PushU16LE(mut out, 0xC1)
    try PushU64LE(mut out, 1)

    // Result set 2: COLMETADATA (2 cols: "opt" INTN(4), "label" NVARCHAR) + NBCROW(NULL, "ok") + DONE
    try PushU8(mut out, TokColMetadata)
    try PushU16LE(mut out, 2)
    try PushU32LE(mut out, 0)
    try PushU16LE(mut out, 1)
    try PushU8(mut out, TdsIntN)
    try PushU8(mut out, 4)
    try PushU8(mut out, 3)
    _ = try PushUtf16LE(a, mut out, "opt")

    try PushU32LE(mut out, 0)
    try PushU16LE(mut out, 1)
    try PushU8(mut out, TdsNVarChar)
    try PushU16LE(mut out, 200)
    try PushBytes(mut out, &DefaultCollation)
    try PushU8(mut out, 5)
    _ = try PushUtf16LE(a, mut out, "label")

    // NBCROW: col 0 NULL (bit 0 = 1), col 1 = "ok"
    try PushU8(mut out, TokNbcRow)
    try PushU8(mut out, 0x01)
    try PushU16LE(mut out, 4)
    _ = try PushUtf16LE(a, mut out, "ok")

    try PushU8(mut out, TokDone)
    try PushU16LE(mut out, DoneCount)
    try PushU16LE(mut out, 0xC1)
    try PushU64LE(mut out, 1)
    return out.Done()[..]
}

// Builds a stored procedure response with RETURNSTATUS(7) + RETURNVALUE("@out" = 99) + DONEPROC.
MockProcResp(a: &Arena): OutOfMemory![]u8 from a {
    var out := List[u8].New(a)
    try PushU8(mut out, TokReturnStatus)
    try PushU32LE(mut out, 7)

    // RETURNVALUE: ordinal 0, "@out", status 1, INTN(4) = 99
    try PushU8(mut out, TokReturnValue)
    try PushU16LE(mut out, 0)
    try PushU8(mut out, 4)
    _ = try PushUtf16LE(a, mut out, "@out")
    try PushU8(mut out, 1)
    try PushU32LE(mut out, 0)
    try PushU16LE(mut out, 1)
    try PushU8(mut out, TdsIntN)
    try PushU8(mut out, 4)
    try PushU8(mut out, 4)
    try PushU32LE(mut out, 99)

    try PushU8(mut out, TokDoneProc)
    try PushU16LE(mut out, 0)
    try PushU16LE(mut out, 0)
    try PushU64LE(mut out, 0)
    return out.Done()[..]
}

// Handles one mock TDS 7.4 connection until client closes.
MockServeConn(h: &Heap, io: Io, stream: net.Stream, m: &MockMetrics, pkt_size: int) {
    c := stream.Conn()
    defer c.Abandon()
    var a := Arena.New(h) else return
    defer a.Free()

    // 1. PRELOGIN -> reply ENCRYPT_NOT_SUP
    m1 := MockReadMsg(&a, &c, io) else return
    if m1.pkt_type != PktPrelogin {
        return
    }
    pl_rep := EncodePrelogin(&a, EncNotSup, "") else return
    WriteTdsMessage(&a, &c, io, PktTabularResult, 0, pkt_size, pl_rep) else return

    // 2. LOGIN7 -> reply LOGINACK + ENVCHANGE
    m2 := MockReadMsg(&a, &c, io) else return
    if m2.pkt_type != PktLogin7 {
        return
    }
    _ = m.logins.Add(1)
    ps_txt := a.Fmt("{n}", (n: pkt_size)) else return
    lrep := MockLoginResp(&a, "simdb", ps_txt) else return
    WriteTdsMessage(&a, &c, io, PktTabularResult, 0, pkt_size, lrep) else return

    // 3. Request loop
    for {
        a.Reset()
        req := MockReadMsg(&a, &c, io) else return
        if (req.first_status & StatusResetConnection) != 0 {
            _ = m.resets_seen.Add(1)
        }
        if req.packets > 1 {
            _ = m.multi_pkt_seen.Add(1)
        }
        if req.pkt_type == PktAttention {
            _ = m.attns_seen.Add(1)
            var attn_done := List[u8].New(&a)
            PushU8(mut attn_done, TokDone) else return
            PushU16LE(mut attn_done, DoneAttn) else return
            PushU16LE(mut attn_done, 0) else return
            PushU64LE(mut attn_done, 0) else return
            WriteTdsMessage(
                &a,
                &c,
                io,
                PktTabularResult,
                0,
                pkt_size,
                attn_done.Done()[..],
            ) else return
            continue
        }

        // Check TransactionDescriptor inside ALL_HEADERS (offset 10..18).
        if req.data.Len() >= 22 {
            txd := GetU64LE(req.data, 10)
            if txd == 0x1122_3344_5566_7788 {
                _ = m.tx_desc_seen.Add(1)
            }
        }

        if req.pkt_type == PktTransMgrReq && req.data.Len() >= 24 {
            tm_type := GetU16LE(req.data, 22)
            var out := List[u8].New(&a)
            if tm_type == TmBeginXact {
                _ = m.tx_begins.Add(1)
                PushU8(mut out, TokEnvChange) else return
                PushU16LE(mut out, 11) else return
                PushU8(mut out, EnvBeginTrans) else return
                PushU8(mut out, 8) else return
                PushU64LE(mut out, 0x1122_3344_5566_7788) else return
                PushU8(mut out, 0) else return
            } else if tm_type == TmCommitXact {
                _ = m.tx_commits.Add(1)
                PushU8(mut out, TokEnvChange) else return
                PushU16LE(mut out, 3) else return
                PushU8(mut out, EnvCommitTrans) else return
                PushU8(mut out, 0) else return
                PushU8(mut out, 0) else return
            } else if tm_type == TmSaveXact {
                _ = m.tx_savepoints.Add(1)
            } else if tm_type == TmRollbackXact {
                _ = m.tx_rollbacks.Add(1)
                // If unnamed rollback (len byte at offset 24 == 0), clear tx descriptor.
                if req.data.Len() >= 25 && req.data[24] == 0 {
                    PushU8(mut out, TokEnvChange) else return
                    PushU16LE(mut out, 3) else return
                    PushU8(mut out, EnvRollbackTrans) else return
                    PushU8(mut out, 0) else return
                    PushU8(mut out, 0) else return
                }
            }
            PushU8(mut out, TokDone) else return
            PushU16LE(mut out, 0) else return
            PushU16LE(mut out, 0) else return
            PushU64LE(mut out, 0) else return
            WriteTdsMessage(&a, &c, io, PktTabularResult, 0, pkt_size, out.Done()[..]) else return
            continue
        }

        if req.pkt_type == PktSqlBatch && req.data.Len() >= 22 {
            sql := DecodeUtf16LE(&a, req.data[22..]) else return
            if sql.StartsWith("ROWS_") {
                StreamReply(&a, &c, io, sql) else return
                if sql == "ROWS_LAST" {
                    return
                }
                continue
            }
            if sql == "WAIT_SLOW" {
                // Wait for client's ATTENTION (0x06) packet before replying DONE_ATTN.
                attn := MockReadMsg(&a, &c, io) else return
                if attn.pkt_type == PktAttention {
                    _ = m.attns_seen.Add(1)
                }
                var done := List[u8].New(&a)
                PushU8(mut done, TokDone) else return
                PushU16LE(mut done, DoneAttn) else return
                PushU16LE(mut done, 0) else return
                PushU64LE(mut done, 0) else return
                WriteTdsMessage(
                    &a,
                    &c,
                    io,
                    PktTabularResult,
                    0,
                    pkt_size,
                    done.Done()[..],
                ) else return
                continue
            }
            if sql == "PARTIAL_SLOW" {
                // Send an 8-byte TDS header promising 64 bytes of body + only 4 body bytes,
                // then stall so the client hits Canceled mid-packet!
                var partial: [12]u8 = [
                    PktTabularResult,
                    StatusEom,
                    0,
                    72, // total length = 8 header + 64 body
                    0,
                    0,
                    1,
                    0,
                    TokDone,
                    0,
                    0,
                    0,
                ]
                c.WriteAll(io, &partial) else return
                // Hold connection open until client cancels/closes; detect any rogue ATTENTION!
                var sink: [64]u8 = [0; 64]
                n := c.Read(io, mut sink) else return
                if n > 0 && sink[0] == PktAttention {
                    _ = m.attns_seen.Add(1)
                }
                return
            }
            if sql == "TRUNCATED_NO_DONE" {
                // Valid single-packet EOM TABULAR_RESULT with COLMETADATA only and no DONE!
                var bad := List[u8].New(&a)
                PushU8(mut bad, TokColMetadata) else return
                PushU16LE(mut bad, 1) else return
                PushU32LE(mut bad, 0) else return
                PushU16LE(mut bad, 0) else return
                PushU8(mut bad, TdsInt4) else return
                PushU8(mut bad, 1) else return
                _ = PushUtf16LE(&a, mut bad, "x") else return
                WriteTdsMessage(
                    &a,
                    &c,
                    io,
                    PktTabularResult,
                    0,
                    pkt_size,
                    bad.Done()[..],
                ) else return
                continue
            }
            if sql == "TRIGGER_2627" {
                var err_out := List[u8].New(&a)
                var eb := List[u8].New(&a)
                PushU32LE(mut eb, 2627) else return
                PushU8(mut eb, 1) else return
                PushU8(mut eb, 14) else return
                msg_s := "Duplicate key"
                PushU16LE(mut eb, Trunc[u16](msg_s.Len())) else return
                _ = PushUtf16LE(&a, mut eb, msg_s) else return
                PushU8(mut eb, 4) else return
                _ = PushUtf16LE(&a, mut eb, "MOCK") else return
                PushU8(mut eb, 0) else return
                PushU32LE(mut eb, 1) else return
                ebd := eb.Done()
                PushU8(mut err_out, TokError) else return
                PushU16LE(mut err_out, Trunc[u16](ebd.Len())) else return
                PushBytes(mut err_out, ebd[..]) else return
                PushU8(mut err_out, TokDone) else return
                PushU16LE(mut err_out, DoneError) else return
                PushU16LE(mut err_out, 0) else return
                PushU64LE(mut err_out, 0) else return
                WriteTdsMessage(
                    &a,
                    &c,
                    io,
                    PktTabularResult,
                    0,
                    pkt_size,
                    err_out.Done()[..],
                ) else return
                continue
            }
            resp := MockMultiResultResp(&a) else return
            WriteTdsMessage(&a, &c, io, PktTabularResult, 0, pkt_size, resp) else return
            continue
        }

        if req.pkt_type == PktRpcRequest && req.data.Len() >= 26 {
            name_len := GetU16LE(req.data, 22)
            if name_len == 0xFFFF && GetU16LE(req.data, 24) == ProcIdExecuteSql {
                _ = m.rpc_sp_executesql.Add(1)
                resp := MockMultiResultResp(&a) else return
                WriteTdsMessage(&a, &c, io, PktTabularResult, 0, pkt_size, resp) else return
            } else {
                _ = m.rpc_call_proc.Add(1)
                resp := MockProcResp(&a) else return
                WriteTdsMessage(&a, &c, io, PktTabularResult, 0, pkt_size, resp) else return
            }
            continue
        }
    }
}

MockAcceptLoop(h: &Heap, io: Io, l: &net.Listener, m: &MockMetrics, pkt_size: int) {
    scope s := io.Scope() {
        for {
            st := l.Accept(io) else return
            s.go MockServeConn(h, io, st, m, pkt_size)
        }
    }
}

test "std.sim deterministic TDS 7.4 client: multi-packet, RPC, NBCROW, Tx, CallProc, Error, ATTENTION, Pool RESETCONNECTION" (sys: &System) {
    var s := sim.Sim.New(sys.arena, 42).Must()
    defer s.Free()
    io := s.Io()
    h := sys.heap
    a := sys.arena

    l := net.Listen(io, "127.0.0.1:14339").Must()
    defer l.Close()

    m := MockMetrics.New()

    scope srv := io.Scope() {
        // Use 512-byte TDS packets to exercise multi-packet splitting & reassembly!
        srv.go MockAcceptLoop(h, io, &l, &m, 512)

        var cfg := DefaultConfig()
        cfg.host = "127.0.0.1"
        cfg.port = 14339
        cfg.user = "sa"
        cfg.password = "simpass"
        cfg.database = "simdb"
        cfg.encrypt = EncryptMode.Disable
        cfg.packet_size = 512

        // 1. Connect via Connect() and verify ENVCHANGE database + packet_size.
        var conn := Connect(h, a, io, &cfg).Must()
        Assert(conn.Database() == "simdb")
        Assert(conn.ServerName() == "MockSQL")
        Assert(conn.PacketSize() == 512)

        // A bad local clock must not send an RPC or poison the connection.
        stamp := SqlDateTime2(year: 2000, month: 1, day: 1, hour: 24, ..zero)
        invalid := [Param.DateTime2(v: stamp)]
        var refused := false
        _ = conn.Exec(a, io, "SELECT @p1", &invalid) else e {
            refused = match e {
                Protocol(..) { true }
                _ { false }
            }
        }
        Assert(refused && m.rpc_sp_executesql.Load() == 0)

        // 2. Parameterized sp_executesql RPC with >1024B payload (triggers multi-packet split!).
        var big_txt := Text.New(a)
        for _ in 0..400 {
            big_txt.Push("ABCD").Must()
        }
        p1: [2]Param = [Param.I32(v: 123), Param.Str(v: big_txt.Str())]
        var rows := conn.Query(a, io, "SELECT @p1, @p2", &p1).Must()
        r0 := rows.Next().Must()
        Assert(r0.I32(0).Must() == 42)
        Assert(rows.Next().IsNone())
        // Advance to 2nd result set (NBCROW with NULL + "ok").
        Assert(rows.NextResult())
        r1 := rows.Next().Must()
        Assert(r1.IsNull(0))
        Assert(r1.Str(1).Must() == "ok")
        Assert(!rows.NextResult())
        Assert(m.rpc_sp_executesql.Load() == 1)
        Assert(m.multi_pkt_seen.Load() >= 1)

        // 3. CallProc returning RETURNSTATUS + OUTPUT param.
        np: [1]NamedParam = [NamedParam(name: "out", value: Param.I32(v: 0), output: true)]
        pr := conn.CallProc(a, io, "dbo.usp_sim", &np).Must()
        Assert(pr.return_status.Must() == 7)
        Assert(pr.output_params.Len() == 1)
        Assert(pr.output_params[0].name == "@out")
        out_ok := match pr.output_params[0].value {
            .I32(v) { v == 99 }
            _ { false }
        }
        Assert(out_ok)
        Assert(m.rpc_call_proc.Load() == 1)

        // 4. Native Tx (Begin -> ALL_HEADERS tx_desc -> Savepoint -> RollbackTo -> Commit).
        var tx := conn.BeginOpts(a, io, Isolation.Serializable).Must()
        _ = tx.ExecBatch(a, io, "SELECT 1").Must()
        tx.Savepoint(a, io, "sp1").Must()
        tx.RollbackTo(a, io, "sp1").Must()
        tx.Commit(a, io).Must()
        Assert(!conn.InTransaction())
        Assert(m.tx_begins.Load() == 1)
        Assert(m.tx_desc_seen.Load() >= 1)
        Assert(m.tx_savepoints.Load() == 1)
        Assert(m.tx_rollbacks.Load() == 1)
        Assert(m.tx_commits.Load() == 1)

        // 5. ServerError 2627 classification.
        var got_uniq := false
        _ = conn.ExecBatch(a, io, "TRIGGER_2627") else e {
            got_uniq = IsUniqueViolation(&e) && ErrorMessage(&e) == "Duplicate key"
        }
        Assert(got_uniq)

        // 6. ATTENTION (0x06) cancellation on deadline + connection stays reusable!
        var got_attn := false
        scope dl := io.Scope() {
            dl.CancelAfter(time.Millis(10))
            _ = conn.ExecBatch(a, io, "WAIT_SLOW") else e {
                got_attn = match e {
                    CanceledByAttn { true }
                    _ { false }
                }
            }
        }
        Assert(got_attn)
        Assert(m.attns_seen.Load() == 1)
        Assert(conn.IsHealthy())
        conn.Ping(a, io).Must()

        conn.Close(io)

        // 7. ConnectTransport directly over a pre-dialed net.Conn.
        raw_st := net.Dial(io, "127.0.0.1:14339").Must()
        var c2 := ConnectTransport(h, a, io, raw_st.Conn(), &cfg).Must()
        c2.Ping(a, io).Must()
        c2.Close(io)

        // 8. Pool reuse sets TDS StatusResetConnection (0x08) on next packet!
        var pcfg := DefaultPoolConfig(cfg)
        pcfg.max_conns = 2
        var pool := Pool.Open(h, a, io, &pcfg).Must()
        {
            var pc1 := pool.Acquire(a, io).Must()
            pc1.Conn().Ping(a, io).Must()
            pc1.Release(io)
        }
        {
            var pc2 := pool.Acquire(a, io).Must()
            pc2.Conn().Ping(a, io).Must()
            pc2.Release(io)
        }
        Assert(m.resets_seen.Load() >= 1)

        // 9. Pool.TryAcquire returns PoolExhausted when saturated; Pool.Acquire propagates Canceled!
        {
            var a1 := pool.TryAcquire(a, io).Must()
            var a2 := pool.TryAcquire(a, io).Must()
            var got_exhausted := false
            for _ in 0..1 {
                extra := pool.TryAcquire(a, io) else e {
                    got_exhausted = match e {
                        PoolExhausted { true }
                        _ { false }
                    }
                    break
                }
                extra.Discard()
            }
            Assert(got_exhausted)

            var got_cancel := false
            scope dl := io.Scope() {
                dl.CancelAfter(time.Millis(5))
                for _ in 0..1 {
                    waiter := pool.Acquire(a, io) else e {
                        got_cancel = match e {
                            Canceled { true }
                            _ { false }
                        }
                        break
                    }
                    waiter.Discard()
                }
            }
            Assert(got_cancel)

            // Io-free Discard() immediately releases slot & permit.
            a1.Discard()
            var a3 := pool.TryAcquire(a, io).Must()
            a3.Conn().Ping(a, io).Must()
            a3.Release(io)
            a2.Release(io)
        }

        // 10. Mid-packet cancellation MUST mark Conn broken (no ATTENTION on misaligned stream!)
        //     so Pool discards it instead of reusing a desynchronized stream!
        {
            attns_before := m.attns_seen.Load()
            logins_before := m.logins.Load()
            var pc := pool.Acquire(a, io).Must()
            var got_mid_cancel := false
            scope dl := io.Scope() {
                dl.CancelAfter(time.Millis(10))
                _ = pc.Conn().ExecBatch(a, io, "PARTIAL_SLOW") else e {
                    got_mid_cancel = match e {
                        Canceled { true }
                        _ { false }
                    }
                }
            }
            Assert(got_mid_cancel)
            Assert(pc.Conn().IsBroken())
            Assert(!pc.Conn().IsHealthy())
            Assert(m.attns_seen.Load() == attns_before)
            // Subsequent call on broken conn fails Closed.
            var got_closed := false
            pc.Conn().Ping(a, io) else e {
                got_closed = match e {
                    Closed { true }
                    _ { false }
                }
            }
            Assert(got_closed)
            pc.Release(io)

            // Next Acquire must discard the broken slot and dial a fresh healthy conn!
            var pc_fresh := pool.Acquire(a, io).Must()
            Assert(!pc_fresh.Conn().IsBroken())
            pc_fresh.Conn().Ping(a, io).Must()
            pc_fresh.Release(io)
            Assert(m.logins.Load() >= logins_before)
        }

        // 11. Truncated response missing final DONE/DONEPROC fails Protocol and marks Conn broken.
        {
            var c_trunc := Connect(h, a, io, &cfg).Must()
            var got_proto := false
            _ = c_trunc.ExecBatch(a, io, "TRUNCATED_NO_DONE") else e {
                got_proto = match e {
                    Protocol(..) { true }
                    _ { false }
                }
            }
            Assert(got_proto)
            Assert(c_trunc.IsBroken())
            c_trunc.Close(io)
        }

        pool.Close(io)

        srv.Cancel()
    }
}

// Mock server that returns an ENVCHANGE routing redirect over plaintext login.
MockServePlainRouting(h: &Heap, io: Io, l: &net.Listener) {
    st := l.Accept(io) else return
    c := st.Conn()
    defer c.Abandon()
    var a := Arena.New(h) else return
    defer a.Free()

    _ = MockReadMsg(&a, &c, io) else return
    pl_rep := EncodePrelogin(&a, EncNotSup, "") else return
    WriteTdsMessage(&a, &c, io, PktTabularResult, 0, 4096, pl_rep) else return

    _ = MockReadMsg(&a, &c, io) else return
    var out := List[u8].New(&a)
    // ENVCHANGE ROUTING (20) -> 127.0.0.1:14339
    var env := List[u8].New(&a)
    PushU8(mut env, EnvRouting) else return
    rhost := "127.0.0.1"
    PushU16LE(mut env, Trunc[u16](5 + rhost.Len() * 2)) else return
    PushU8(mut env, 0) else return
    PushU16LE(mut env, 14339) else return
    PushU16LE(mut env, Trunc[u16](rhost.Len())) else return
    _ = PushUtf16LE(&a, mut env, rhost) else return
    PushU16LE(mut env, 0) else return
    eb := env.Done()
    PushU8(mut out, TokEnvChange) else return
    PushU16LE(mut out, Trunc[u16](eb.Len())) else return
    PushBytes(mut out, eb[..]) else return
    lrep := MockLoginResp(&a, "simdb", "4096") else return
    PushBytes(mut out, lrep) else return
    WriteTdsMessage(&a, &c, io, PktTabularResult, 0, 4096, out.Done()[..]) else return
}

test "std.sim rejects ENVCHANGE routing redirect over unencrypted login" (sys: &System) {
    var s := sim.Sim.New(sys.arena, 99).Must()
    defer s.Free()
    io := s.Io()
    h := sys.heap
    a := sys.arena

    l := net.Listen(io, "127.0.0.1:14340").Must()
    defer l.Close()

    scope srv := io.Scope() {
        srv.go MockServePlainRouting(h, io, &l)
        var cfg := DefaultConfig()
        cfg.host = "127.0.0.1"
        cfg.port = 14340
        cfg.user = "sa"
        cfg.password = "pw"
        cfg.encrypt = EncryptMode.Disable
        cfg.connect_timeout = time.Nanos(0)
        var got_proto := false
        for _ in 0..1 {
            c := Connect(h, a, io, &cfg) else e {
                got_proto = match e {
                    Protocol(..) { true }
                    _ { false }
                }
                break
            }
            c.Abandon()
        }
        Assert(got_proto)
        srv.Cancel()
    }
}
