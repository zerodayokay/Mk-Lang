// Why: unit and simulated tests prove protocol mechanics, but real Redis 7.4+
// servers validate exact RESP3/RESP2 wire compatibility, ACL auth, Streams,
// Lua script caching, cross-task Pub/Sub, optimistic WATCH/EXEC, and real
// TCP throughput and latency.
//
// What: env-gated live Redis integration tests and throughput/latency
// benchmarks driven by MK_REDIS_URL (plain Redis) and MK_REDIS_ACL_URL
// (password/ACL Redis). Skips cleanly when those env vars are unset.
//
// How: uses sys.Env("MK_REDIS_URL") and sys.Env("MK_REDIS_ACL_URL"); when set,
// isolates all keys under unique `mk_live:` prefixes, exercises RESP3 + RESP2
// end-to-end, and measures 10,000-op sequential, pipelined, and pooled ops/sec.

import std.atomic
import std.time

LiveRunCommandSuite(sys: &System, base_url: str, proto: Protocol, tag: str): Error!void {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    var cfg := try ParseUrl(&a, base_url)
    cfg.protocol = proto
    cfg.client_name = some(try a.Fmt("mk-live-{tag}", (tag)))

    var cl := try Connect(sys.heap, &a, sys.io, &cfg)
    defer cl.Close(sys.io)
    want_proto := if proto == Protocol.Resp2 { Protocol.Resp2 } else { Protocol.Resp3 }
    Assert(cl.Protocol() == want_proto)

    // Server commands
    try cl.Ping(sys.io)
    Assert(try cl.PingMsg(&a, sys.io, "mk-ping") == "mk-ping")
    Assert(try cl.Echo(&a, sys.io, "mk-echo") == "mk-echo")
    Assert((try cl.Info(&a, sys.io, "server")).Has("redis_version"))

    // Cleanup test keys first
    k_str := try a.Fmt("mk_live:{tag}:str", (tag))
    k_bin := try a.Fmt("mk_live:{tag}:bin", (tag))
    k_nx := try a.Fmt("mk_live:{tag}:nx", (tag))
    k_ex := try a.Fmt("mk_live:{tag}:ex", (tag))
    k_ex2 := try a.Fmt("mk_live:{tag}:ex2", (tag))
    k_ctr := try a.Fmt("mk_live:{tag}:ctr", (tag))
    k_flt := try a.Fmt("mk_live:{tag}:flt", (tag))
    k_hash := try a.Fmt("mk_live:{tag}:hash", (tag))
    k_list := try a.Fmt("mk_live:{tag}:list", (tag))
    k_set := try a.Fmt("mk_live:{tag}:set", (tag))
    k_zset := try a.Fmt("mk_live:{tag}:zset", (tag))
    k_stream := try a.Fmt("mk_live:{tag}:stream", (tag))
    cleanup: [12]str = [
        k_str,
        k_bin,
        k_nx,
        k_ex,
        k_ex2,
        k_ctr,
        k_flt,
        k_hash,
        k_list,
        k_set,
        k_zset,
        k_stream,
    ]
    _ = try cl.Del(sys.io, &cleanup)

    // Strings + binary NUL/CRLF payload
    no_opts := Zero[SetOpts]()
    Assert(try cl.Set(sys.io, k_str, "hello", &no_opts))
    Assert((try cl.Get(&a, sys.io, k_str)).Must() == "hello")
    Assert(try cl.Append(sys.io, k_str, " world") == 11)
    Assert(try cl.StrLen(sys.io, k_str) == 11)

    raw_bin: [8]u8 = [0x00, b'\r', b'\n', 0xFF, 0x01, 0x00, b'$', 0xFE]
    Assert(try cl.SetBytes(sys.io, k_bin, &raw_bin, &no_opts))
    got_bin := (try cl.GetBytes(&a, sys.io, k_bin)).Must()
    Assert(got_bin.Len() == 8)
    for i in 0..8 {
        Assert(got_bin[i] == raw_bin[i])
    }

    Assert(try cl.SetNx(sys.io, k_nx, "first"))
    Assert(!(try cl.SetNx(sys.io, k_nx, "second")))
    try cl.SetEx(sys.io, k_ex, "ttl-val", time.Seconds(30))
    match try cl.Ttl(sys.io, k_ex) {
        .Seconds(secs) { Assert(secs > 0 && secs <= 30) }
        _ { Assert(false) }
    }
    try cl.Rename(sys.io, k_ex, k_ex2)
    Assert(try cl.PExpire(sys.io, k_ex2, time.Millis(25000)))
    match try cl.PTtl(sys.io, k_ex2) {
        .Millis(ms) { Assert(ms > 0 && ms <= 25000) }
        _ { Assert(false) }
    }

    Assert(try cl.Incr(sys.io, k_ctr) == 1)
    Assert(try cl.IncrBy(sys.io, k_ctr, 19) == 20)
    Assert(try cl.Decr(sys.io, k_ctr) == 19)
    Assert(try cl.DecrBy(sys.io, k_ctr, 9) == 10)
    fv := try cl.IncrByFloat(sys.io, k_flt, 3.25)
    Assert(fv > 3.24 && fv < 3.26)

    mkeys: [3]str = [k_str, "mk_live:nonexistent_xyz", k_ctr]
    mvals := try cl.MGet(&a, sys.io, &mkeys)
    Assert(mvals.Len() == 3 && mvals[0].Must() == "hello world" && mvals[1].IsNone() && mvals[2].Must() == "10")

    // Keys + SCAN
    Assert(try cl.KeyType(&a, sys.io, k_str) == "string")
    scan_pat := try a.Fmt("mk_live:{tag}:*", (tag))
    sopts := ScanOpts(pattern: some(scan_pat), count: 100, key_type: none)
    var found_keys := 0
    var cur := "0"
    for {
        page := try cl.Scan(&a, sys.io, cur, &sopts)
        found_keys += page.keys.Len()
        cur = page.cursor
        if page.Done() {
            break
        }
    }
    Assert(found_keys >= 5)

    // Hashes (RESP3 Map vs RESP2 Array)
    Assert(try cl.HSet(sys.io, k_hash, "name", "Mk") == 1)
    hpairs: [2]FieldValue = [
        FieldValue(field: "ver", value: "14"),
        FieldValue(field: "lang", value: "systems"),
    ]
    Assert(try cl.HSetPairs(sys.io, k_hash, &hpairs) == 2)
    Assert((try cl.HGet(&a, sys.io, k_hash, "name")).Must() == "Mk")
    Assert(try cl.HExists(sys.io, k_hash, "lang"))
    Assert(try cl.HIncrBy(sys.io, k_hash, "ver", 1) == 15)
    Assert(try cl.HLen(sys.io, k_hash) == 3)
    hall := try cl.HGetAll(&a, sys.io, k_hash)
    Assert(hall.Len() == 3)
    hmf: [2]str = ["name", "missing"]
    hm := try cl.HMGet(&a, sys.io, k_hash, &hmf)
    Assert(hm[0].Must() == "Mk" && hm[1].IsNone())
    hscan_opts := Zero[ScanOpts]()
    hsp := try cl.HScan(&a, sys.io, k_hash, "0", &hscan_opts)
    Assert(hsp.entries.Len() >= 3)
    hd: [1]str = ["lang"]
    Assert(try cl.HDel(sys.io, k_hash, &hd) == 1)

    // Lists + WRONGTYPE
    lvals: [2]str = ["one", "two"]
    Assert(try cl.RPush(sys.io, k_list, &lvals) == 2)
    lpre: [1]str = ["zero"]
    Assert(try cl.LPush(sys.io, k_list, &lpre) == 3)
    Assert(try cl.LLen(sys.io, k_list) == 3)
    lr := try cl.LRange(&a, sys.io, k_list, 0, -1)
    Assert(lr.Len() == 3 && lr[0] == "zero" && lr[2] == "two")
    Assert((try cl.LPop(&a, sys.io, k_list)).Must() == "zero")
    Assert((try cl.RPop(&a, sys.io, k_list)).Must() == "two")
    bkeys: [1]str = [k_list]
    bp := try cl.BLPop(&a, sys.io, &bkeys, 1.0)
    Assert(bp.Must().key == k_list && bp.Must().value == "one")
    _ = try cl.RPush(sys.io, k_list, &lpre)
    _ = cl.Get(&a, sys.io, k_list) else e {
        Assert(IsWrongType(e))
    }

    // Sets (RESP3 Set vs RESP2 Array)
    smems: [3]str = ["alpha", "beta", "gamma"]
    Assert(try cl.SAdd(sys.io, k_set, &smems) == 3)
    Assert(try cl.SCard(sys.io, k_set) == 3)
    Assert(try cl.SIsMember(sys.io, k_set, "beta"))
    Assert((try cl.SMembers(&a, sys.io, k_set)).Len() == 3)
    srm: [1]str = ["gamma"]
    Assert(try cl.SRem(sys.io, k_set, &srm) == 1)

    // Sorted Sets (RESP3 nested pairs vs RESP2 flat array)
    zopts := Zero[ZAddOpts]()
    zm: [3]ZMember = [
        ZMember(score: 10.0, member: "alice"),
        ZMember(score: 25.5, member: "bob"),
        ZMember(score: 15.0, member: "carol"),
    ]
    Assert(try cl.ZAdd(sys.io, k_zset, &zm, &zopts) == 3)
    Assert(try cl.ZCard(sys.io, k_zset) == 3)
    Assert((try cl.ZScore(sys.io, k_zset, "bob")).Must() == 25.5)
    Assert((try cl.ZRank(sys.io, k_zset, "carol")).Must() == 1)
    Assert(try cl.ZIncrBy(sys.io, k_zset, 5.0, "alice") == 15.0)
    zr := try cl.ZRangeWithScores(&a, sys.io, k_zset, 0, -1)
    Assert(zr.Len() == 3 && zr[2].member == "bob" && zr[2].score == 25.5)

    // Streams + XGROUP CREATE + BUSYGROUP + XREADGROUP + XACK
    xopts := Zero[XAddOpts]()
    xv: [2]FieldValue = [
        FieldValue(field: "user", value: "mk"),
        FieldValue(field: "action", value: "deploy"),
    ]
    xid := try cl.XAdd(&a, sys.io, k_stream, &xopts, &xv)
    Assert(try cl.XLen(sys.io, k_stream) == 1)
    xr := try cl.XRange(&a, sys.io, k_stream, "-", "+", 10)
    Assert(xr.Len() == 1 && xr[0].id == xid && xr[0].values.Len() == 2)
    spos: [1]StreamPos = [StreamPos(stream: k_stream, id: "0-0")]
    xro := Zero[XReadOpts]()
    xrd := try cl.XRead(&a, sys.io, &spos, &xro)
    Assert(xrd.Len() == 1 && xrd[0].entries.Len() == 1)
    try cl.XGroupCreate(sys.io, k_stream, "workers", "0", true)
    cl.XGroupCreate(sys.io, k_stream, "workers", "0", true) else e {
        Assert(IsBusyGroup(e))
    }
    gpos: [1]StreamPos = [StreamPos(stream: k_stream, id: ">")]
    xrg := try cl.XReadGroup(&a, sys.io, "workers", "c1", &gpos, &xro)
    Assert(xrg.Len() == 1 && xrg[0].entries.Len() == 1 && xrg[0].entries[0].id == xid)
    xids: [1]str = [xid]
    Assert(try cl.XAck(sys.io, k_stream, "workers", &xids) == 1)

    // Lua scripting: flush script cache, verify EvalOrLoad handles NOSCRIPT -> SCRIPT LOAD -> EVALSHA
    flush_args: [2]str = ["SCRIPT", "FLUSH"]
    _ = try cl.DoStr(&a, sys.io, &flush_args)
    script := "return redis.call('GET', KEYS[1]) .. ':' .. ARGV[1]"
    lkeys: [1]str = [k_str]
    largs: [1]Arg = [Arg.Str(s: "lua")]
    ev1 := try cl.EvalOrLoad(&a, sys.io, script, &lkeys, &largs)
    Assert(try ev1.AsStr() == "hello world:lua")
    ev2 := try cl.EvalOrLoad(&a, sys.io, script, &lkeys, &largs)
    Assert(try ev2.AsStr() == "hello world:lua")

    // Cleanup
    _ = try cl.Unlink(sys.io, &cleanup)
}

test "LIVE RESP3 and RESP2 full command matrix against Redis" (sys: &System) {
    url_str := sys.Env("MK_REDIS_URL") else return
    try LiveRunCommandSuite(sys, url_str, Protocol.Auto, "r3")
    try LiveRunCommandSuite(sys, url_str, Protocol.Resp2, "r2")
}

test "LIVE ACL password authentication (RESP3 + RESP2 + wrong password rejection)" (sys: &System) {
    acl_url := sys.Env("MK_REDIS_ACL_URL") else return
    var a := try Arena.New(sys.heap)
    defer a.Free()

    // Valid ACL connection in RESP3 (Auto) and RESP2
    try LiveRunCommandSuite(sys, acl_url, Protocol.Auto, "acl3")
    try LiveRunCommandSuite(sys, acl_url, Protocol.Resp2, "acl2")

    // Wrong password must fail with IsNoAuth (WRONGPASS)
    var bad_cfg := try ParseUrl(&a, acl_url)
    bad_cfg.password = some("definitely-wrong-pass")
    match Connect(sys.heap, &a, sys.io, &bad_cfg) {
        ok(cl) {
            cl.Close(sys.io)
            Assert(false)
        }
        err(e) {
            Assert(IsNoAuth(e))
        }
    }

    // No password on ACL server must fail with IsNoAuth (NOAUTH)
    var noauth_cfg := try ParseUrl(&a, acl_url)
    noauth_cfg.password = none
    noauth_cfg.protocol = Protocol.Resp2
    var cl := try Connect(sys.heap, &a, sys.io, &noauth_cfg)
    defer cl.Close(sys.io)
    cl.Ping(sys.io) else e {
        Assert(IsNoAuth(e))
    }
}

test "LIVE MULTI/EXEC commit and real WATCH conflict abort" (sys: &System) {
    url_str := sys.Env("MK_REDIS_URL") else return
    var a := try Arena.New(sys.heap)
    defer a.Free()
    var c1 := try ConnectUrl(sys.heap, &a, sys.io, url_str)
    defer c1.Close(sys.io)
    var c2 := try ConnectUrl(sys.heap, &a, sys.io, url_str)
    defer c2.Close(sys.io)

    key := "mk_live:tx:bal"
    dk: [1]str = [key]
    _ = try c1.Del(sys.io, &dk)
    defer {
        _ = c1.Del(sys.io, &dk) else {}
    }

    // Commit path
    try c1.Watch(sys.io, &dk)
    var tx1 := try c1.Multi(sys.io)
    onerr tx1.DiscardOrIgnore(sys.io)
    try tx1.IncrBy(sys.io, key, 250)
    try tx1.Get(sys.io, key)
    r1 := (try tx1.Exec(&a, sys.io)).Must()
    Assert(r1.Len() == 2 && try r1[0].AsInt() == 250 && try r1[1].AsStr() == "250")

    // Real concurrent WATCH conflict path
    try c1.Watch(sys.io, &dk)
    _ = try c2.IncrBy(sys.io, key, 50)
    var tx2 := try c1.Multi(sys.io)
    onerr tx2.DiscardOrIgnore(sys.io)
    try tx2.IncrBy(sys.io, key, 999)
    r2 := try tx2.Exec(&a, sys.io)
    Assert(r2.IsNone())
    Assert((try c1.Get(&a, sys.io, key)).Must() == "300")
}

LiveRunPubSub(sys: &System, url_str: str, proto: Protocol, chan_name: str): Error!void {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    var cfg := try ParseUrl(&a, url_str)
    cfg.protocol = proto

    var sub := try ConnectPubSub(sys.heap, &a, sys.io, &cfg)
    defer sub.Close(sys.io)

    chans: [1]str = [chan_name]
    try sub.Subscribe(sys.io, &chans)
    ev0 := try sub.NextEvent(&a, sys.io)
    match ev0 {
        .Subscribed(channel, count) {
            Assert(channel == chan_name && count == 1)
        }
        _ { Assert(false) }
    }

    // Spawn publisher task to deliver 5 messages while subscriber reads them.
    pub_errs := atomic.AtomicInt.New(0)
    scope s := sys.io.Scope() {
        s.go fn(h: &Heap, io: Io, u: str, ch: str, errs: &atomic.AtomicInt) {
            var pa := Arena.New(h) else {
                _ = errs.Add(1)
                return
            }
            defer pa.Free()
            var p := ConnectUrl(h, &pa, io, u) else {
                _ = errs.Add(1)
                return
            }
            defer p.Close(io)
            for i in 0..5 {
                msg := pa.Fmt("msg-{i}", (i)) else { "msg" }
                _ = p.Publish(io, ch, msg) else {
                    _ = errs.Add(1)
                    return
                }
            }
        }(sys.heap, sys.io, url_str, chan_name, &pub_errs)

        for i in 0..5 {
            ev := try sub.NextEvent(&a, sys.io)
            want := try a.Fmt("msg-{i}", (i))
            match ev {
                .Message(channel, payload) {
                    Assert(channel == chan_name && str.From(payload).Must() == want)
                }
                _ { Assert(false) }
            }
        }
    }
    Assert(pub_errs.Load() == 0)

    // Idle timeout must leave PubSub clean and responsive to Ping + Unsubscribe!
    scope to := sys.io.Scope() {
        to.CancelAfter(time.Millis(40))
        _ = sub.NextEvent(&a, sys.io) else e {
            Assert(IsCanceledError(&e))
        }
    }
    try sub.Ping(sys.io, "keepalive")
    evp := try sub.NextEvent(&a, sys.io)
    match evp {
        .Pong(payload) {
            Assert(str.From(payload).Must() == "keepalive")
        }
        _ { Assert(false) }
    }
    try sub.Unsubscribe(sys.io, &chans)
    evu := try sub.NextEvent(&a, sys.io)
    match evu {
        .Unsubscribed(channel, count) {
            Assert(channel == chan_name && count == 0)
        }
        _ { Assert(false) }
    }
}

test "LIVE PubSub across concurrent tasks in RESP3 and RESP2" (sys: &System) {
    url_str := sys.Env("MK_REDIS_URL") else return
    try LiveRunPubSub(sys, url_str, Protocol.Auto, "mk_live:pub:r3")
    try LiveRunPubSub(sys, url_str, Protocol.Resp2, "mk_live:pub:r2")
}

LivePoolWorker(pool: &Pool, heap: &Heap, io: Io, key: str, iters: int, errs: &atomic.AtomicInt) {
    for _ in 0..iters {
        var c := pool.Acquire(io) else {
            _ = errs.Add(1)
            return
        }
        _ = c.Client().Incr(io, key) else {
            c.Discard()
            _ = errs.Add(1)
            return
        }
        c.Release(io)
    }
}

test "LIVE concurrent Pool stress and reuse verification" (sys: &System) {
    url_str := sys.Env("MK_REDIS_URL") else return
    var a := try Arena.New(sys.heap)
    defer a.Free()
    conn_cfg := try ParseUrl(&a, url_str)
    pool_cfg := PoolConfig(conn: conn_cfg, max_conns: 4, min_idle: 2, ..zero)
    pool := try OpenPool(sys.heap, sys.io, &pool_cfg)
    defer pool.Close(sys.io)

    key := "mk_live:pool:ctr"
    dk: [1]str = [key]
    {
        var c := try pool.Acquire(sys.io)
        defer c.Release(sys.io)
        _ = try c.Client().Del(sys.io, &dk)
    }

    errs := atomic.AtomicInt.New(0)
    scope s := sys.io.Scope() {
        for _ in 0..8 {
            s.go LivePoolWorker(&pool, sys.heap, sys.io, key, 50, &errs)
        }
    }
    Assert(errs.Load() == 0)

    {
        var c := try pool.Acquire(sys.io)
        defer c.Release(sys.io)
        Assert((try c.Client().Get(&a, sys.io, key)).Must() == "400")
        _ = try c.Client().Del(sys.io, &dk)
    }
    st := pool.Stats(sys.io)
    Assert(st.in_use == 0)
    Assert(st.total_created <= 4)
    Assert(st.total_reused >= 395)
}

test "LIVE throughput and latency benchmark (10k sequential, 10k pipelined, 8k pooled)" (sys: &System) {
    url_str := sys.Env("MK_REDIS_URL") else return
    var a := try Arena.New(sys.heap)
    defer a.Free()

    var cl := try ConnectUrl(sys.heap, &a, sys.io, url_str)
    defer cl.Close(sys.io)

    no_opts := Zero[SetOpts]()
    bkey := "mk_live:bench:k"
    bctr := "mk_live:bench:ctr"
    dk: [2]str = [bkey, bctr]
    _ = try cl.Del(sys.io, &dk)

    // 1. 10,000 sequential SET ops
    seq_n := 10_000
    t0 := time.Now(sys.io)
    for _ in 0..seq_n {
        _ = try cl.Set(sys.io, bkey, "benchmark-payload-value-0123456789", &no_opts)
    }
    seq_set_ns := time.Now(sys.io).Since(t0).Nanos()
    seq_set_ops := i64(seq_n) * 1_000_000_000 / (if seq_set_ns > 0 { seq_set_ns } else { 1 })
    seq_set_us := seq_set_ns / i64(seq_n) / 1000

    // 2. 10,000 sequential GET ops
    t1 := time.Now(sys.io)
    for _ in 0..seq_n {
        a.Reset()
        v := try cl.Get(&a, sys.io, bkey)
        Assert(v.IsSome())
    }
    seq_get_ns := time.Now(sys.io).Since(t1).Nanos()
    seq_get_ops := i64(seq_n) * 1_000_000_000 / (if seq_get_ns > 0 { seq_get_ns } else { 1 })
    seq_get_us := seq_get_ns / i64(seq_n) / 1000

    // 3. 10,000 pipelined INCR ops (100 batches x 100 cmds)
    pipe_batches := 100
    pipe_batch_size := 100
    pipe_n := pipe_batches * pipe_batch_size
    t2 := time.Now(sys.io)
    for _ in 0..pipe_batches {
        a.Reset()
        var p := cl.Pipeline()
        onerr p.Discard()
        for _ in 0..pipe_batch_size {
            try p.Incr(bctr)
        }
        res := try p.Exec(&a, sys.io)
        Assert(res.Len() == pipe_batch_size)
    }
    pipe_ns := time.Now(sys.io).Since(t2).Nanos()
    pipe_ops := i64(pipe_n) * 1_000_000_000 / (if pipe_ns > 0 { pipe_ns } else { 1 })
    pipe_us := pipe_ns / i64(pipe_n) / 1000
    Assert((try cl.Get(&a, sys.io, bctr)).Must() == "10000")

    // 4. 8,000 concurrent pooled INCR ops (8 tasks x 1,000 ops over max_conns=8)
    _ = try cl.Del(sys.io, &dk)
    conn_cfg := try ParseUrl(&a, url_str)
    pool_cfg := PoolConfig(conn: conn_cfg, max_conns: 8, min_idle: 8, ..zero)
    pool := try OpenPool(sys.heap, sys.io, &pool_cfg)
    defer pool.Close(sys.io)

    errs := atomic.AtomicInt.New(0)
    t3 := time.Now(sys.io)
    scope s := sys.io.Scope() {
        for _ in 0..8 {
            s.go LivePoolWorker(&pool, sys.heap, sys.io, bctr, 1000, &errs)
        }
    }
    pool_ns := time.Now(sys.io).Since(t3).Nanos()
    Assert(errs.Load() == 0)
    Assert((try cl.Get(&a, sys.io, bctr)).Must() == "8000")
    pool_ops := i64(8000) * 1_000_000_000 / (if pool_ns > 0 { pool_ns } else { 1 })
    pool_us := pool_ns / 8000 / 1000

    _ = try cl.Del(sys.io, &dk)

    try sys.Print(
        "\n[redis bench] seq SET (10k):  {seq_set_ops} ops/s  (avg {seq_set_us} us/op)\n",
        (seq_set_ops, seq_set_us),
    )
    try sys.Print(
        "[redis bench] seq GET (10k):  {seq_get_ops} ops/s  (avg {seq_get_us} us/op)\n",
        (seq_get_ops, seq_get_us),
    )
    try sys.Print(
        "[redis bench] pipe100 (10k):  {pipe_ops} ops/s  (avg {pipe_us} us/op)\n",
        (pipe_ops, pipe_us),
    )
    try sys.Print(
        "[redis bench] pool 8x (8k):   {pool_ops} ops/s  (avg {pool_us} us/op)\n",
        (pool_ops, pool_us),
    )
}

test "LIVE bounded replies preserve command order, errors and reuse on RESP2 and RESP3" (sys: &System) {
    url := sys.Env("MK_REDIS_URL") else return
    for protocol in [Protocol.Resp2, Protocol.Resp3] {
        var cfg := try ParseUrl(sys.arena, url)
        cfg.protocol = protocol
        var c := try Connect(sys.heap, sys.arena, sys.io, &cfg)
        defer c.Close(sys.io)
        Assert(c.Protocol() == protocol)
        var a := try Arena.New(sys.heap)
        defer a.Free()
        var requests := c.Pipeline()
        onerr requests.Discard()
        bad := ["GET"]
        for i in 0..256 {
            msg := sys.arena.Fmt("row {i}", (i)).Must()
            args := ["ECHO", msg]
            try requests.CmdStr(&args)
            if i % 16 == 0 {
                try requests.CmdStr(&bad)
            }
        }
        Assert(requests.Len() == 272)
        var replies := try requests.Flush(sys.io, 32768)
        onerr replies.Discard()
        for i in 0..256 {
            value := try replies.Next(&a, sys.io) else { Panic("missing echo") }
            Assert(try value.AsStr() == a.Fmt("row {i}", (i)).Must())
            if i % 16 == 0 {
                err := try replies.Next(&a, sys.io) else { Panic("missing error") }
                match err {
                    .ServerErr(kind, ..) { Assert(kind == "ERR") }
                    _ { Assert(false) }
                }
            }
            a.Reset()
        }
        Assert(replies.Remaining() == 0)
        try replies.Close(sys.io)
        try c.Ping(sys.io)
        var again := c.Pipeline()
        onerr again.Discard()
        try again.Ping()
        try again.Ping()
        exact := try again.ExecBounded(&a, sys.io, 14)
        Assert(exact.Len() == 2 && try exact[1].AsStr() == "PONG")
        var early := c.Pipeline()
        onerr early.Discard()
        try early.Ping()
        try early.CmdStr(&bad)
        try early.Ping()
        var tail := try early.Flush(sys.io, 512)
        onerr tail.Discard()
        Assert(try (try tail.Next(&a, sys.io)).Must().AsStr() == "PONG")
        try tail.Close(sys.io)
        try c.Ping(sys.io)
    }
    sys.Print(
        "RESP2 and RESP3 each verified 272 ordered replies, 14-byte exact fit and early close\n",
        (),
    ).Must()
}
