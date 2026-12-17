// Why: deterministic offline verification under std.sim guarantees every
// protocol path (RESP3 HELLO 3, RESP2 fallback, ACL auth, push skipping, all
// command families, 500-op pipelines, WATCH/MULTI/EXEC, Pub/Sub, cancellation
// tainting, and concurrent Pool reuse) works without external infrastructure.
//
// What: 7 deterministic std.sim end-to-end tests exercising the entire redis
// kit against the in-process mock Redis server in tests_sim_mock.mk.
//
// How: each test constructs an isolated sim.Sim world, spawns ServeSimRedis on
// a simulated TCP listener, runs the client/pipeline/tx/pubsub/pool workload,
// and cleanly cancels the server scope and frees all resources on exit.

import std.atomic
import std.net
import std.sim
import std.time

test "SIM RESP3 HELLO 3, ACL auth, push-frame skipping, and all command families" (sys: &System) {
    var sm := try sim.Sim.New(sys.arena, 101)
    defer sm.Free()
    io := sm.Io()
    alloc := sys.heap.Alloc()
    ch := try Chan[MockPubMsg].New(alloc, 8)
    ctx := SimServerCtx(
        db: Mutex[SimDb].New(SimDb.New(alloc, true, "alice", "s3cr3t", true)),
        pub_ch: ch,
        conns: atomic.AtomicInt.New(0),
    )
    defer ctx.Free(alloc)
    l := try net.Listen(io, "127.0.0.1:6379")

    scope srv := io.Scope() {
        srv.go ServeSimRedis(sys.heap, io, l, &ctx)

        // Bad password must fail with IsNoAuth and NOT silently downgrade to RESP2.
        bad_cfg := Config(
            host: "127.0.0.1",
            port: 6379,
            username: some("alice"),
            password: some("wrong"),
            ..zero
        )
        match Connect(sys.heap, sys.arena, io, &bad_cfg) {
            ok(cl) {
                cl.Abandon()
                Assert(false)
            }
            err(e) {
                Assert(IsNoAuth(e))
                Assert(ErrorKind(e).Must() == "WRONGPASS")
            }
        }

        // Valid RESP3 connection with ACL + SETNAME + SELECT db + transparent push skipping.
        cfg := Config(
            host: "127.0.0.1",
            port: 6379,
            username: some("alice"),
            password: some("s3cr3t"),
            db: 2,
            client_name: some("mk-sim"),
            ..zero
        )
        var cl := try Connect(sys.heap, sys.arena, io, &cfg)
        defer cl.Close(io)
        Assert(cl.Protocol() == Protocol.Resp3)
        Assert(cl.Db() == 2)

        // Server commands (PING skips injected RESP3 '>' push frame!)
        try cl.Ping(io)
        Assert(try cl.PingMsg(sys.arena, io, "hi") == "hi")
        Assert(try cl.Echo(sys.arena, io, "echo!") == "echo!")
        Assert((try cl.Info(sys.arena, io, "server")).Has("redis_version"))

        // Strings (GET skips injected RESP3 '>' push frame!)
        no_opts := Zero[SetOpts]()
        Assert(try cl.Set(io, "k1", "v1", &no_opts))
        Assert((try cl.Get(sys.arena, io, "k1")).Must() == "v1")
        Assert((try cl.Get(sys.arena, io, "missing")).IsNone())
        Assert(!(try cl.SetNx(io, "k1", "v2")))
        Assert(try cl.SetNx(io, "k2", "hello"))
        try cl.SetEx(io, "k3", "temp", time.Seconds(30))
        mset_pairs: [2]KeyValue = [KeyValue(key: "m1", value: "a"), KeyValue(key: "m2", value: "b")]
        try cl.MSet(io, &mset_pairs)
        mkeys: [3]str = ["m1", "missing", "m2"]
        mvals := try cl.MGet(sys.arena, io, &mkeys)
        Assert(mvals.Len() == 3 && mvals[0].Must() == "a" && mvals[1].IsNone() && mvals[2].Must() == "b")
        Assert(try cl.Incr(io, "ctr") == 1)
        Assert(try cl.IncrBy(io, "ctr", 9) == 10)
        Assert(try cl.Decr(io, "ctr") == 9)
        Assert(try cl.DecrBy(io, "ctr", 4) == 5)
        fval := try cl.IncrByFloat(io, "flt", 2.5)
        Assert(fval > 2.49 && fval < 2.51)
        Assert(try cl.Append(io, "k2", " world") == 11)
        Assert(try cl.StrLen(io, "k2") == 11)

        // Keys & SCAN
        ekeys: [2]str = ["k1", "k2"]
        Assert(try cl.Exists(io, &ekeys) == 2)
        Assert(try cl.Expire(io, "k1", time.Seconds(60)))
        match try cl.Ttl(io, "k1") {
            .Seconds(secs) { Assert(secs == 60) }
            _ { Assert(false) }
        }
        Assert(try cl.PExpire(io, "k2", time.Millis(1500)))
        match try cl.PTtl(io, "k2") {
            .Millis(ms) { Assert(ms == 1500) }
            _ { Assert(false) }
        }
        Assert(try cl.KeyType(sys.arena, io, "k1") == "string")
        try cl.Rename(io, "k3", "k3_new")
        scan_opts := Zero[ScanOpts]()
        sp := try cl.Scan(sys.arena, io, "0", &scan_opts)
        Assert(sp.Done() && sp.keys.Len() >= 5)
        del_keys: [1]str = ["k3_new"]
        Assert(try cl.Del(io, &del_keys) == 1)
        Assert(try cl.DbSize(io) >= 4)

        // Hashes (RESP3 Map reply!)
        Assert(try cl.HSet(io, "user:1", "name", "Ada") == 1)
        hpairs: [2]FieldValue = [
            FieldValue(field: "role", value: "admin"),
            FieldValue(field: "score", value: "10"),
        ]
        Assert(try cl.HSetPairs(io, "user:1", &hpairs) == 2)
        Assert((try cl.HGet(sys.arena, io, "user:1", "name")).Must() == "Ada")
        Assert(try cl.HExists(io, "user:1", "role"))
        Assert(try cl.HIncrBy(io, "user:1", "score", 5) == 15)
        Assert(try cl.HLen(io, "user:1") == 3)
        hall := try cl.HGetAll(sys.arena, io, "user:1")
        Assert(hall.Len() == 3)
        hf: [2]str = ["name", "nope"]
        hm := try cl.HMGet(sys.arena, io, "user:1", &hf)
        Assert(hm[0].Must() == "Ada" && hm[1].IsNone())
        hsp := try cl.HScan(sys.arena, io, "user:1", "0", &scan_opts)
        Assert(hsp.Done() && hsp.entries.Len() == 3)
        hdel_f: [1]str = ["role"]
        Assert(try cl.HDel(io, "user:1", &hdel_f) == 1)

        // Lists + WRONGTYPE
        lvals: [2]str = ["a", "b"]
        Assert(try cl.RPush(io, "q", &lvals) == 2)
        lpre: [1]str = ["z"]
        Assert(try cl.LPush(io, "q", &lpre) == 3)
        Assert(try cl.LLen(io, "q") == 3)
        lr := try cl.LRange(sys.arena, io, "q", 0, -1)
        Assert(lr.Len() == 3 && lr[0] == "z" && lr[2] == "b")
        Assert((try cl.LPop(sys.arena, io, "q")).Must() == "z")
        Assert((try cl.RPop(sys.arena, io, "q")).Must() == "b")
        bkeys: [1]str = ["q"]
        bp := try cl.BLPop(sys.arena, io, &bkeys, 1.0)
        Assert(bp.Must().key == "q" && bp.Must().value == "a")
        _ = try cl.RPush(io, "list_only", &lpre)
        _ = cl.Get(sys.arena, io, "list_only") else e {
            Assert(IsWrongType(e))
        }

        // Sets (RESP3 Set ~ reply!)
        smems: [3]str = ["red", "green", "blue"]
        Assert(try cl.SAdd(io, "colors", &smems) == 3)
        Assert(try cl.SCard(io, "colors") == 3)
        Assert(try cl.SIsMember(io, "colors", "green"))
        all_m := try cl.SMembers(sys.arena, io, "colors")
        Assert(all_m.Len() == 3)
        ssp := try cl.SScan(sys.arena, io, "colors", "0", &scan_opts)
        Assert(ssp.Done() && ssp.members.Len() == 3)
        srem_m: [1]str = ["blue"]
        Assert(try cl.SRem(io, "colors", &srem_m) == 1)

        // Sorted Sets (RESP3 nested pairs!)
        zopts := Zero[ZAddOpts]()
        zmems: [2]ZMember = [ZMember(score: 10.5, member: "p1"), ZMember(score: 20.0, member: "p2")]
        Assert(try cl.ZAdd(io, "lb", &zmems, &zopts) == 2)
        Assert(try cl.ZCard(io, "lb") == 2)
        Assert((try cl.ZScore(io, "lb", "p1")).Must() == 10.5)
        Assert((try cl.ZRank(io, "lb", "p2")).Must() == 1)
        Assert(try cl.ZIncrBy(io, "lb", 4.5, "p1") == 15.0)
        zr := try cl.ZRangeWithScores(sys.arena, io, "lb", 0, -1)
        Assert(zr.Len() == 2 && zr[0].member == "p1" && zr[0].score == 15.0)
        zsp := try cl.ZScan(sys.arena, io, "lb", "0", &scan_opts)
        Assert(zsp.Done() && zsp.members.Len() == 2)

        // Streams + BUSYGROUP
        xopts := Zero[XAddOpts]()
        xvals: [1]FieldValue = [FieldValue(field: "event", value: "login")]
        xid := try cl.XAdd(sys.arena, io, "events", &xopts, &xvals)
        Assert(xid.Len() > 0)
        Assert(try cl.XLen(io, "events") == 1)
        xr := try cl.XRange(sys.arena, io, "events", "-", "+", 10)
        Assert(xr.Len() == 1 && xr[0].values[0].value == "login")
        spos: [1]StreamPos = [StreamPos(stream: "events", id: "0-0")]
        xropts := Zero[XReadOpts]()
        xread := try cl.XRead(sys.arena, io, &spos, &xropts)
        Assert(xread.Len() == 1 && xread[0].stream == "events" && xread[0].entries.Len() == 1)
        try cl.XGroupCreate(io, "events", "g1", "0", true)
        cl.XGroupCreate(io, "events", "g1", "0", true) else e {
            Assert(IsBusyGroup(e))
        }
        xrg := try cl.XReadGroup(sys.arena, io, "g1", "c1", &spos, &xropts)
        Assert(xrg.Len() == 1)
        xids: [1]str = [xid]
        Assert(try cl.XAck(io, "events", "g1", &xids) == 1)

        // Lua EvalOrLoad: first EVALSHA hits NOSCRIPT -> auto SCRIPT LOAD -> retries & succeeds!
        script := "return ARGV[1]"
        empty_keys: [0]str = []
        sargs: [1]Arg = [Arg.Str(s: "lua-ok")]
        ev := try cl.EvalOrLoad(sys.arena, io, script, &empty_keys, &sargs)
        Assert(try ev.AsStr() == "lua-ok")
        ev2 := try cl.EvalOrLoad(sys.arena, io, script, &empty_keys, &sargs)
        Assert(try ev2.AsStr() == "lua-ok")

        srv.Cancel()
    }
}

test "SIM RESP2 automatic fallback from HELLO error and RESP2 container decoding" (sys: &System) {
    var sm := try sim.Sim.New(sys.arena, 102)
    defer sm.Free()
    io := sm.Io()
    alloc := sys.heap.Alloc()
    ch := try Chan[MockPubMsg].New(alloc, 4)
    ctx := SimServerCtx(
        db: Mutex[SimDb].New(SimDb.New(alloc, false, "", "legacy-pw", false)),
        pub_ch: ch,
        conns: atomic.AtomicInt.New(0),
    )
    defer ctx.Free(alloc)
    l := try net.Listen(io, "127.0.0.1:6381")

    scope srv := io.Scope() {
        srv.go ServeSimRedis(sys.heap, io, l, &ctx)

        cfg := Config(
            host: "127.0.0.1",
            port: 6381,
            password: some("legacy-pw"),
            client_name: some("r2"),
            ..zero
        )
        var cl := try Connect(sys.heap, sys.arena, io, &cfg)
        defer cl.Close(io)
        Assert(cl.Protocol() == Protocol.Resp2)

        cfg3 := Config(
            host: "127.0.0.1",
            port: 6381,
            password: some("legacy-pw"),
            protocol: Protocol.Resp3,
            ..zero
        )
        match Connect(sys.heap, sys.arena, io, &cfg3) {
            ok(bad) {
                bad.Abandon()
                Assert(false)
            }
            err(e) {
                Assert(ErrorKind(e).Must() == "ERR")
            }
        }

        _ = try cl.HSet(io, "h", "f1", "v1")
        _ = try cl.HSet(io, "h", "f2", "v2")
        hall := try cl.HGetAll(sys.arena, io, "h")
        Assert(hall.Len() == 2)

        zopts := Zero[ZAddOpts]()
        zm: [2]ZMember = [ZMember(score: 1.5, member: "a"), ZMember(score: 2.5, member: "b")]
        _ = try cl.ZAdd(io, "z", &zm, &zopts)
        zr := try cl.ZRangeWithScores(sys.arena, io, "z", 0, -1)
        Assert(zr.Len() == 2 && zr[1].member == "b" && zr[1].score == 2.5)

        xopts := Zero[XAddOpts]()
        xv: [1]FieldValue = [FieldValue(field: "k", value: "v")]
        _ = try cl.XAdd(sys.arena, io, "s", &xopts, &xv)
        spos: [1]StreamPos = [StreamPos(stream: "s", id: "0-0")]
        xro := Zero[XReadOpts]()
        xr := try cl.XRead(sys.arena, io, &spos, &xro)
        Assert(xr.Len() == 1 && xr[0].entries.Len() == 1)

        srv.Cancel()
    }
}

test "SIM 500-command Pipeline single flush and per-command error preservation" (sys: &System) {
    var sm := try sim.Sim.New(sys.arena, 103)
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
    l := try net.Listen(io, "127.0.0.1:6382")

    scope srv := io.Scope() {
        srv.go ServeSimRedis(sys.heap, io, l, &ctx)

        cfg := Config(host: "127.0.0.1", port: 6382, ..zero)
        var cl := try Connect(sys.heap, sys.arena, io, &cfg)
        defer cl.Close(io)

        lvals: [1]str = ["x"]
        _ = try cl.RPush(io, "mylist", &lvals)

        var pipe := cl.Pipeline()
        onerr pipe.Discard()
        for _ in 0..498 {
            try pipe.Incr("pipe_ctr")
        }
        try pipe.Get("mylist")
        try pipe.Get("pipe_ctr")
        Assert(pipe.Len() == 500)

        replies := try pipe.Exec(sys.arena, io)
        Assert(replies.Len() == 500)
        Assert(try replies[0].AsInt() == 1)
        Assert(try replies[497].AsInt() == 498)
        replies[498].Check() else e {
            Assert(IsWrongType(e))
        }
        Assert(try replies[499].AsStr() == "498")
        try cl.Ping(io)

        srv.Cancel()
    }
}

test "SIM MULTI/EXEC commit, WATCH conflict abort, and onerr DiscardOrIgnore" (sys: &System) {
    var sm := try sim.Sim.New(sys.arena, 104)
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
    l := try net.Listen(io, "127.0.0.1:6383")

    scope srv := io.Scope() {
        srv.go ServeSimRedis(sys.heap, io, l, &ctx)

        cfg := Config(host: "127.0.0.1", port: 6383, ..zero)
        var c1 := try Connect(sys.heap, sys.arena, io, &cfg)
        defer c1.Close(io)
        var c2 := try Connect(sys.heap, sys.arena, io, &cfg)
        defer c2.Close(io)

        wkeys: [1]str = ["acct"]
        try c1.Watch(io, &wkeys)
        var tx1 := try c1.Multi(io)
        onerr tx1.DiscardOrIgnore(io)
        try tx1.IncrBy(io, "acct", 100)
        try tx1.Get(io, "acct")
        res1 := try tx1.Exec(sys.arena, io)
        vals1 := res1.Must()
        Assert(vals1.Len() == 2)
        Assert(try vals1[0].AsInt() == 100)
        Assert(try vals1[1].AsStr() == "100")

        try c1.Watch(io, &wkeys)
        _ = try c2.IncrBy(io, "acct", 50)
        var tx2 := try c1.Multi(io)
        onerr tx2.DiscardOrIgnore(io)
        try tx2.IncrBy(io, "acct", 999)
        res2 := try tx2.Exec(sys.arena, io)
        Assert(res2.IsNone())
        Assert((try c1.Get(sys.arena, io, "acct")).Must() == "150")

        var tx3 := try c1.Multi(io)
        onerr tx3.DiscardOrIgnore(io)
        try tx3.Incr(io, "acct")
        try tx3.Discard(io)
        Assert((try c1.Get(sys.arena, io, "acct")).Must() == "150")

        srv.Cancel()
    }
}

RunSimPubSubTest(sys: &System, seed: u64, port: int, resp3: bool): Error!void {
    var sm := try sim.Sim.New(sys.arena, seed)
    defer sm.Free()
    io := sm.Io()
    alloc := sys.heap.Alloc()
    addr := try sys.arena.Fmt("127.0.0.1:{port}", (port))
    ch := try Chan[MockPubMsg].New(alloc, 8)
    ctx := SimServerCtx(
        db: Mutex[SimDb].New(SimDb.New(alloc, resp3, "", "", false)),
        pub_ch: ch,
        conns: atomic.AtomicInt.New(0),
    )
    defer ctx.Free(alloc)
    l := try net.Listen(io, addr)

    scope srv := io.Scope() {
        srv.go ServeSimRedis(sys.heap, io, l, &ctx)

        cfg := Config(host: "127.0.0.1", port, ..zero)
        var sub := try ConnectPubSub(sys.heap, sys.arena, io, &cfg)
        defer sub.Close(io)
        Assert(sub.Protocol() == (if resp3 { Protocol.Resp3 } else { Protocol.Resp2 }))

        var pub := try Connect(sys.heap, sys.arena, io, &cfg)
        defer pub.Close(io)

        chans: [1]str = ["news"]
        try sub.Subscribe(io, &chans)
        ev1 := try sub.NextEvent(sys.arena, io)
        match ev1 {
            .Subscribed(channel, count) {
                Assert(channel == "news" && count == 1)
            }
            _ { Assert(false) }
        }

        _ = try pub.Publish(io, "news", "breaking")
        ev2 := try sub.NextEvent(sys.arena, io)
        match ev2 {
            .Message(channel, payload) {
                Assert(channel == "news" && str.From(payload).Must() == "breaking")
            }
            _ { Assert(false) }
        }

        // Idle NextEvent timeout must be cancel-safe (connection NOT tainted!).
        scope to := io.Scope() {
            to.CancelAfter(time.Millis(10))
            _ = sub.NextEvent(sys.arena, io) else e {
                Assert(IsCanceledError(&e))
            }
        }

        try sub.Ping(io, "alive")
        ev3 := try sub.NextEvent(sys.arena, io)
        match ev3 {
            .Pong(payload) {
                Assert(str.From(payload).Must() == "alive")
            }
            _ { Assert(false) }
        }
        try sub.Unsubscribe(io, &chans)
        ev4 := try sub.NextEvent(sys.arena, io)
        match ev4 {
            .Unsubscribed(channel, count) {
                Assert(channel == "news" && count == 0)
            }
            _ { Assert(false) }
        }

        srv.Cancel()
    }
}

test "SIM PubSub works identically on RESP3 push frames and RESP2 array frames" (sys: &System) {
    try RunSimPubSubTest(sys, 105, 6384, true)
    try RunSimPubSubTest(sys, 106, 6385, false)
}

test "SIM mid-flight cancellation taints connection with DirtyConn" (sys: &System) {
    var sm := try sim.Sim.New(sys.arena, 107)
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
    l := try net.Listen(io, "127.0.0.1:6386")

    scope srv := io.Scope() {
        srv.go ServeSimRedis(sys.heap, io, l, &ctx)

        cfg := Config(host: "127.0.0.1", port: 6386, ..zero)
        var cl := try Connect(sys.heap, sys.arena, io, &cfg)
        defer cl.Close(io)
        try cl.Ping(io)
        Assert(!cl.IsDirty())

        {
            var g := try ctx.db.Lock(io)
            g.Mut().stall_next = true
            g.Unlock()
        }
        scope s := io.Scope() {
            s.CancelAfter(time.Millis(20))
            _ = cl.Get(sys.arena, io, "slow") else e {
                Assert(IsCanceledError(&e))
            }
        }
        Assert(cl.IsDirty())
        cl.Ping(io) else e {
            match e {
                DirtyConn {}
                _ { Assert(false) }
            }
        }

        srv.Cancel()
    }
}

SimPoolWorker(
    pool: &Pool,
    heap: &Heap,
    io: Io,
    ok_ops: &atomic.AtomicInt,
    errs: &atomic.AtomicInt,
) {
    var a := Arena.New(heap) else {
        _ = errs.Add(1)
        return
    }
    defer a.Free()
    for _ in 0..15 {
        a.Reset()
        var conn := pool.Acquire(io) else {
            _ = errs.Add(1)
            return
        }
        _ = conn.Client().Incr(io, "pool_total") else {
            conn.Discard()
            _ = errs.Add(1)
            return
        }
        conn.Release(io)
        _ = ok_ops.Add(1)
    }
}

test "SIM concurrent multi-task Pool bounds connections, reuses idle, and discards dirty" (sys: &System) {
    var sm := try sim.Sim.New(sys.arena, 108)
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
    l := try net.Listen(io, "127.0.0.1:6387")

    scope srv := io.Scope() {
        srv.go ServeSimRedis(sys.heap, io, l, &ctx)

        conn_cfg := Config(host: "127.0.0.1", port: 6387, ..zero)
        pool_cfg := PoolConfig(conn: conn_cfg, max_conns: 3, min_idle: 1, ..zero)
        pool := try OpenPool(sys.heap, io, &pool_cfg)
        defer pool.Close(io)

        st0 := pool.Stats(io)
        Assert(st0.idle == 1 && st0.total_created == 1)

        {
            var c1 := try pool.TryAcquire(io)
            defer c1.Release(io)
            var c2 := try pool.TryAcquire(io)
            defer c2.Release(io)
            var c3 := try pool.TryAcquire(io)
            onerr c3.Discard()
            match pool.TryAcquire(io) {
                ok(extra) {
                    extra.Discard()
                    Assert(false)
                }
                err(e) {
                    match e {
                        PoolExhausted {}
                        _ { Assert(false) }
                    }
                }
            }
            c3.Discard()
        }

        ok_ops := atomic.AtomicInt.New(0)
        errs := atomic.AtomicInt.New(0)
        scope workers := io.Scope() {
            for _ in 0..8 {
                workers.go SimPoolWorker(&pool, sys.heap, io, &ok_ops, &errs)
            }
        }
        Assert(errs.Load() == 0)
        Assert(ok_ops.Load() == 120)

        {
            var check := try pool.Acquire(io)
            defer check.Release(io)
            total := (try check.Client().Get(sys.arena, io, "pool_total")).Must()
            Assert(total == "120")
        }

        st := pool.Stats(io)
        Assert(st.in_use == 0)
        Assert(st.total_created <= 4)
        Assert(st.total_reused >= 115)
        Assert(st.total_discarded == 1)

        srv.Cancel()
    }
}

test "SIM Pool Release bounds SelectDb timeout, shrinks oversized wire buffers, and retires expired idle" (sys: &System) {
    var sm := try sim.Sim.New(sys.arena, 109)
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
    l := try net.Listen(io, "127.0.0.1:6388")

    scope srv := io.Scope() {
        srv.go ServeSimRedis(sys.heap, io, l, &ctx)

        conn_cfg := Config(
            host: "127.0.0.1",
            port: 6388,
            connect_timeout: time.Millis(30),
            ..zero
        )
        pool_cfg := PoolConfig(
            conn: conn_cfg,
            max_conns: 2,
            min_idle: 0,
            idle_timeout: time.Millis(50),
            ..zero
        )
        pool := try OpenPool(sys.heap, io, &pool_cfg)
        defer pool.Close(io)

        // 1. Oversized tx buffer (> 256 KiB) shrinks back to DefaultTxCap on flush/Release.
        var big_val := try sys.arena.BytesUninit(300_000)
        for i in 0..big_val.Len() {
            big_val[i] = b'A'
        }
        {
            var pc := try pool.Acquire(io)
            defer pc.Release(io)
            no_opts := Zero[SetOpts]()
            Assert(try pc.Client().SetBytes(io, "bigk", big_val[..], &no_opts))
            Assert(pc.Client().tx.Cap() <= DefaultTxCap * 2)
        }

        // 2. Stalled SelectDb during PooledConn.Release times out promptly and discards conn.
        {
            var pc := try pool.Acquire(io)
            onerr pc.Discard()
            try pc.Client().SelectDb(io, 3)
            {
                var g := try ctx.db.Lock(io)
                g.Mut().stall_next = true
                g.Unlock()
            }
            t0 := time.Now(io)
            pc.Release(io)
            elapsed_ms := time.Now(io).Since(t0).Nanos() / 1_000_000
            Assert(elapsed_ms >= 25 && elapsed_ms < 500)
        }
        st_after_stall := pool.Stats(io)
        Assert(st_after_stall.total_discarded == 1 && st_after_stall.idle == 0)

        // 3. Fresh Acquire succeeds, then idle_timeout retires healthy conn gracefully.
        {
            var pc := try pool.Acquire(io)
            defer pc.Release(io)
            try pc.Client().Ping(io)
        }
        try io.Sleep(time.Millis(60))
        {
            var pc := try pool.Acquire(io)
            defer pc.Release(io)
            try pc.Client().Ping(io)
        }
        Assert(pool.Stats(io).total_discarded == 2)

        srv.Cancel()
    }
}
