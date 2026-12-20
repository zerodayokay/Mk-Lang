// Why: caller-selected byte limits and allocation failures must not
// change framing or leave part of an unsent command in the queue.
//
// What: boundary, allocation and connection checks for bounded pipelines.
//
// How: compare exact bytes and results before and after refusal. Separate
// the result arena from storage owned by a client and by std.sim.

import std.atomic
import std.mem
import std.net
import std.sim
import std.time
import std.tls

// Compile an ordinary caller against the original error set. Adding
// a limit error to every command would break this forwarding call.
type CommandError =
    ServerError | WrongType | NoAuth | BusyGroup | NoScript | ProtocolError | FrameTooLarge | NestingTooDeep | UnexpectedReply | DirtyConn | PoolClosed | PoolExhausted | InvalidUrl | Closed | net.Error | tls.Error

PingCommand(c: mut Client, io: Io): CommandError!void {
    try c.Ping(io)
}

const HugeLimit: int = 9223372036854775807

test "Redis-Limits largest bulk size leaves room for its terminator" (sys: &System) {
    limits := Limits(max_bulk_bytes: HugeLimit, ..zero)
    _ = DecodeResp(sys.arena, b"$9223372036854775807\r\n", limits) else e {
        match e {
            FrameTooLarge { return }
            _ { Assert(false) }
        }
    }
    Assert(false)
}

test "Redis-Limits largest line limit reads one byte at a time" (sys: &System) {
    wire := b"+PONG\r\n"
    t := OneByteTransport(state: Mutex[(data: []u8, pos: int)].New((data: wire, pos: 0)))
    conn := try net.NewConn[OneByteTransport](sys.heap, t)
    defer conn.Abandon()
    alloc := sys.heap.Alloc()
    var rx := try RespReader.New(alloc, Limits(max_line_bytes: HugeLimit, ..zero))
    defer rx.Free(alloc)
    v := try rx.ReadValue(alloc, sys.arena, sys.io, TransportRef.Plain(conn: &conn))
    Assert(try v.AsStr() == "PONG")
}

test "Redis-Limits failed command growth preserves earlier requests and permits retry" (sys: &System) {
    payload := try sys.arena.Slice[u8](7200)
    text := str.From(payload[..]).Must()
    strings := ["SET", "entry", text]
    args := [Arg.Str(s: "SET"), Arg.Str(s: "entry"), Arg.Bytes(b: payload[..])]
    for typed in [false, true] {
        for persistent in [false, true] {
            var all := false
            for at in 1..16 {
                counting := mem.Counting.New(sys.heap.Alloc())
                failer := if persistent {
                    mem.Failing.NewFrom(counting.Alloc(), at)
                } else { mem.Failing.New(counting.Alloc(), at) }
                alloc := failer.Alloc()
                var buf := try HeapList[u8].WithCapacity(alloc, 16)
                onerr buf.Free(alloc)
                try buf.Extend(alloc, b"*1\r\n$4\r\nPING\r\n")
                mark := buf.Len()
                var failed := false
                if typed {
                    EncodeCommand(alloc, mut buf, &args) else { failed = true }
                } else {
                    EncodeStrCommand(alloc, mut buf, &strings) else { failed = true }
                }
                if failed {
                    Assert(failer.Failed() > 0 && buf.Len() == mark)
                    Assert(str.From(buf.Items()).Must() == "*1\r\n$4\r\nPING\r\n")
                    if !persistent {
                        try EncodeStrCommand(alloc, mut buf, &strings)
                    }
                } else {
                    all = true
                }
                if !failed || !persistent {
                    frame := try DecodeResp(sys.arena, buf.Items()[mark..], DefaultLimits())
                    Assert(frame.consumed == buf.Len() - mark)
                    Assert(try (try frame.value.AsArray())[2].AsStr() == text)
                }
                buf.Free(alloc)
                Assert(counting.Live() == 0)
                if all { break }
            }
            Assert(all)
        }
    }
}

test "Redis-Limits shrink a large buffer without dropping a prefetched reply" (sys: &System) {
    alloc := sys.heap.Alloc()
    var rx := try RespReader.New(alloc, DefaultLimits())
    defer rx.Free(alloc)
    try rx.buf.Resize(alloc, MaxIdleBufCap + 101, 0)
    rx.pos = MaxIdleBufCap + 80
    rx.end = rx.pos + 7
    (mut rx.buf.ItemsMut()[rx.pos..rx.end]).CopyFrom(b"+PONG\r\n")
    rx.ShrinkIfIdle(alloc)
    Assert(rx.buf.Cap() == DefaultRxCap)
    Assert(str.From(rx.buf.Items()[rx.pos..rx.end]).Must() == "+PONG\r\n")
}

CheckLimitError(e: &ReplyError, cumulative: bool) {
    match *e {
        FrameTooLarge { Assert(!cumulative) }
        ReplyLimit { Assert(cumulative) }
        _ { Assert(false) }
    }
}

test "Redis-Limits distinguish frame limits from pipeline allowances" (sys: &System) {
    alloc := sys.heap.Alloc()
    wire := b"$4\r\nPONG\r\n"
    for cumulative in [false, true] {
        bulk := if cumulative { 4 } else { 3 }
        allowance := if cumulative { wire.Len() - 1 } else { wire.Len() }
        for method in ["exec", "next", "close"] {
            sent := atomic.AtomicInt.New(0)
            box := SplitTransport(data: wire, cut: 4, sent: &sent)
            conn := net.NewConn[SplitTransport](sys.heap, box).Must()
            var client := Client(
                heap: sys.heap,
                transport: RedisTransport.Plain(conn),
                rx: RespReader.New(alloc, Limits(max_bulk_bytes: bulk, ..zero)).Must(),
                tx: HeapList[u8].New(alloc),
                protocol: Protocol.Resp3,
                ..zero
            )
            defer client.Abandon()
            var pipe := client.Pipeline()
            pipe.Ping().Must()
            if method == "exec" {
                match pipe.ExecBounded(sys.arena, sys.io, allowance) {
                    ok(_) { Assert(false) }
                    err(e) {
                        CheckLimitError(&e, cumulative)
                        pipe.Discard()
                    }
                }
            } else {
                var replies := pipe.Flush(sys.io, allowance).Must()
                if method == "next" {
                    match replies.Next(sys.arena, sys.io) {
                        ok(_) { Assert(false) }
                        err(e) { CheckLimitError(&e, cumulative) }
                    }
                    replies.Discard()
                } else {
                    replies.Close(sys.io) else e {
                        CheckLimitError(&e, cumulative)
                        replies.Discard()
                    }
                }
            }
            Assert(client.IsDirty() && sent.Load() == 4)
            // A previous overrun must not mask the next command's error.
            var again := client.Pipeline()
            again.Ping().Must()
            match again.ExecBounded(sys.arena, sys.io, 100) {
                ok(_) { Assert(false) }
                err(e) {
                    match e {
                        DirtyConn {}
                        _ { Assert(false) }
                    }
                    again.Discard()
                }
            }
        }
    }
}

test "Redis-Limits pipeline accounting ends at the last reply and preserves typed errors" (sys: &System) {
    var sm := try sim.Sim.New(sys.arena, 257)
    defer sm.Free()
    io := sm.Io()
    alloc := sys.heap.Alloc()
    ch := try Chan[MockPubMsg].New(alloc, 4)
    ctx := SimServerCtx(
        db: Mutex[SimDb].New(SimDb.New(alloc, true, "", "", false)),
        pub_ch: ch,
        conns: atomic.AtomicInt.New(0),
    )
    defer ctx.Free(alloc)
    l := try net.Listen(io, "127.0.0.1:6389")
    scope srv := io.Scope() {
        srv.go ServeSimRedis(sys.heap, io, l, &ctx)
        cfg := Config(host: "127.0.0.1", port: 6389, ..zero)
        var c := Connect(sys.heap, sys.arena, io, &cfg).Must()
        defer c.Close(io)
        empty := c.Pipeline()
        Assert(empty.ExecBounded(sys.arena, io, 0).Must().Len() == 0)

        var pre := c.Pipeline()
        pre.Ping().Must()
        Assert(pre.Bytes() == 14)
        var caught := false
        _ = pre.ExecBounded(sys.arena, io, 2) else e {
            caught = match e {
                ReplyLimit { true }
                _ { false }
            }
            pre.Discard()
        }
        Assert(caught && !c.IsDirty())
        PingCommand(mut c, io).Must()

        var exact := c.Pipeline()
        exact.Ping().Must()
        exact.Ping().Must()
        values := exact.ExecBounded(sys.arena, io, 14).Must()
        Assert(values.Len() == 2 && values[1].AsStr().Must() == "PONG")
        Assert(c.rx.left == UnlimitedReplies)
        c.Ping(io).Must()

        initial := ["a"]
        _ = c.RPush(io, "list", &initial).Must()
        var pipe := c.Pipeline()
        pipe.Get("list").Must()
        pipe.Get("missing").Must()
        pipe.Ping().Must()
        var replies := pipe.Flush(io, 512).Must()
        Assert(replies.Remaining() == 3)
        first := replies.Next(sys.arena, io).Must().Must()
        var typed := false
        _ = first.AsInt() else e {
            typed = IsWrongType(e)
        }
        Assert(typed)
        Assert(replies.Next(sys.arena, io).Must().Must().IsNull())
        Assert(replies.Next(sys.arena, io).Must().Must().AsStr().Must() == "PONG")
        Assert(replies.Next(sys.arena, io).Must().IsNone())
        replies.Close(io).Must()
        c.Ping(io).Must()

        var too_small := c.Pipeline()
        too_small.Ping().Must()
        too_small.Ping().Must()
        caught = false
        _ = too_small.ExecBounded(sys.arena, io, 13) else e {
            caught = match e {
                ReplyLimit { true }
                _ { false }
            }
            too_small.Discard()
        }
        Assert(caught && c.IsDirty())
        match c.Ping(io) {
            ok(_) { Assert(false) }
            err(e) {
                match e {
                    DirtyConn {}
                    _ { Assert(false) }
                }
            }
        }
        srv.Cancel()
    }
}

test "Redis-Limits batch scratch stays bounded and closing early drains per-command errors" (sys: &System) {
    var sm := try sim.Sim.New(sys.arena, 258)
    defer sm.Free()
    io := sm.Io()
    alloc := sys.heap.Alloc()
    ch := try Chan[MockPubMsg].New(alloc, 4)
    ctx := SimServerCtx(
        db: Mutex[SimDb].New(SimDb.New(alloc, true, "", "", true)),
        pub_ch: ch,
        conns: atomic.AtomicInt.New(0),
    )
    defer ctx.Free(alloc)
    l := try net.Listen(io, "127.0.0.1:6390")
    scope srv := io.Scope() {
        srv.go ServeSimRedis(sys.heap, io, l, &ctx)
        cfg := Config(host: "127.0.0.1", port: 6390, ..zero)
        var c := Connect(sys.heap, sys.arena, io, &cfg).Must()
        defer c.Close(io)
        for streaming in [false, true] {
            var pipe := c.Pipeline()
            for _ in 0..1024 {
                pipe.Ping().Must()
            }
            Assert(pipe.Bytes() == 14336)
            counted := mem.Counting.New(sys.heap.Alloc())
            var a := Arena.NewIn(counted.Alloc()).Must()
            if streaming {
                var replies := pipe.Flush(io, 65536).Must()
                var n := 0
                for v := replies.Next(&a, io).Must() {
                    Assert(v.AsStr().Must() == "PONG")
                    n += 1
                    a.Reset()
                }
                Assert(n == 1024 && replies.Remaining() == 0)
                replies.Close(io).Must()
                Assert(counted.Peak() < 16384)
            } else {
                values := pipe.ExecBounded(&a, io, 65536).Must()
                Assert(values.Len() == 1024 && values[1023].AsStr().Must() == "PONG")
                Assert(counted.Peak() > 16384)
            }
            a.Free()
            Assert(counted.Live() == 0 && !c.IsDirty())
            sys.Print(
                "1024 PING streaming={streaming} result peak={bytes}\n",
                (streaming, bytes: counted.Peak()),
            ).Must()
        }
        initial := ["a"]
        _ = c.RPush(io, "list", &initial).Must()
        var early := c.Pipeline()
        early.Ping().Must()
        early.Get("list").Must()
        early.Ping().Must()
        var replies := early.Flush(io, 4096).Must()
        Assert(replies.Next(sys.arena, io).Must().Must().AsStr().Must() == "PONG")
        replies.Close(io).Must()
        c.Ping(io).Must()
        srv.Cancel()
    }
}

test "Redis-Limits pool discards unread, exhausted and canceled batches" (sys: &System) {
    for seed in 0..8 {
        var sm := sim.Sim.New(sys.arena, Trunc[u64](seed + 300)).Must()
        defer sm.Free()
        io := sm.Io()
        alloc := sys.heap.Alloc()
        ch := Chan[MockPubMsg].New(alloc, 4).Must()
        ctx := SimServerCtx(
            db: Mutex[SimDb].New(SimDb.New(alloc, true, "", "", false)),
            pub_ch: ch,
            conns: atomic.AtomicInt.New(0),
        )
        defer ctx.Free(alloc)
        l := net.Listen(io, "127.0.0.1:6391").Must()
        scope srv := io.Scope() {
            srv.go ServeSimRedis(sys.heap, io, l, &ctx)
            cfg := Config(host: "127.0.0.1", port: 6391, ..zero)
            pool_cfg := PoolConfig(conn: cfg, max_conns: 1, ..zero)
            pool := OpenPool(sys.heap, io, &pool_cfg).Must()
            defer pool.Close(io)
            for kind in 0..4 {
                var pc := pool.Acquire(io).Must()
                var pipe := pc.Client().Pipeline()
                pipe.Ping().Must()
                if kind == 2 {
                    var g := ctx.db.Lock(io).Must()
                    g.Mut().stall_next = true
                    g.Unlock()
                    pipe.Get("waiting").Must()
                } else {
                    pipe.Ping().Must()
                }
                var replies := pipe.Flush(io, if kind == 1 { 13 } else { 100 }).Must()
                Assert(replies.Next(sys.arena, io).Must().Must().AsStr().Must() == "PONG")
                if kind == 1 {
                    var limited := false
                    replies.Close(io) else e {
                        limited = match e {
                            ReplyLimit { true }
                            _ { false }
                        }
                        replies.Discard()
                    }
                    Assert(limited)
                } else if kind == 2 {
                    var canceled := false
                    scope deadline := io.Scope() {
                        deadline.CancelAfter(time.Millis(3))
                        _ = replies.Next(sys.arena, io) else e {
                            canceled = match e {
                                Canceled { true }
                                _ { false }
                            }
                            none
                        }
                    }
                    Assert(canceled)
                    replies.Discard()
                } else if kind == 3 {
                    replies.Close(io).Must()
                    pc.Client().Ping(io).Must()
                } else {
                    replies.Discard()
                }
                pc.Release(io)
            }
            stats := pool.Stats(io)
            Assert(stats.total_discarded == 3 && stats.idle == 1 && stats.in_use == 0)
            srv.Cancel()
        }
    }
}

test "Redis-Limits refuse every result allocation before and after a flush" (sys: &System) {
    var data := Text.New(sys.arena)
    for _ in 0..128 {
        try data.Push("*2\r\n:42\r\n$512\r\n")
        for _ in 0..32 {
            try data.Push("0123456789abcdef")
        }
        try data.Push("\r\n")
    }
    wire := data.Done().AsBytes()
    alloc := sys.heap.Alloc()
    for persistent in [false, true] {
        var reached := false
        for at in 1..32 {
            sent := atomic.AtomicInt.New(0)
            box := SplitTransport(data: wire, cut: 64, sent: &sent)
            conn := net.NewConn[SplitTransport](sys.heap, box).Must()
            var client := Client(
                heap: sys.heap,
                transport: RedisTransport.Plain(conn),
                rx: RespReader.New(alloc, DefaultLimits()).Must(),
                tx: HeapList[u8].New(alloc),
                protocol: Protocol.Resp3,
                ..zero
            )
            defer client.Abandon()
            var pipe := client.Pipeline()
            for _ in 0..128 {
                pipe.Ping().Must()
            }
            counted := mem.Counting.New(alloc)
            failer := if persistent {
                mem.Failing.NewFrom(counted.Alloc(), at)
            } else { mem.Failing.New(counted.Alloc(), at) }
            var arena := Arena.NewIn(failer.Alloc()).Must()
            match pipe.ExecBounded(&arena, sys.io, wire.Len()) {
                ok(values) {
                    Assert(values.Len() == 128 && failer.Failed() == 0)
                    for value in values {
                        pair := value.AsArray().Must()
                        Assert(pair[0].AsInt().Must() == 42)
                        Assert(pair[1].AsBytes().Must().Len() == 512)
                    }
                    Assert(!client.IsDirty())
                    reached = true
                }
                err(e) {
                    pipe.Discard()
                    match e {
                        OutOfMemory {}
                        _ { Assert(false) }
                    }
                    Assert(failer.Failed() > 0)
                    Assert(client.IsDirty() == (sent.Load() > 0))
                    Assert(client.IsDirty() == (at > 1))
                }
            }
            arena.Free()
            Assert(counted.Live() == 0 && counted.Bytes() == 0)
            if reached {
                sys.Print(
                    "reply allocation sites={n} persistent={persistent}\n",
                    (n: at - 1, persistent),
                ).Must()
                Assert(at > 2)
                break
            }
        }
        Assert(reached)
    }
}
