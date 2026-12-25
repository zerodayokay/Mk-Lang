// Why: deterministic std.sim tests need a lightweight in-process mock Redis
// server speaking both RESP2 and RESP3 over std.sim TCP sockets without any
// external daemon or unsafe code.
//
// What: MockStr, SimDb, SimServerCtx, RESP response writers, connection loop
// (MULTI/EXEC/WATCH, Pub/Sub), and Server/String/Key/Hash/List command handlers.
//
// How: stores mock keys/collections in plain fixed-buffer MockStr structs inside
// HeapLists under a Mutex[SimDb], forwarding Set/ZSet/Stream/Lua commands to
// ExecMockCmdMore in tests_sim_mock_more.mk so every file stays well under 1,200 lines.

import std.atomic
import std.net
import std.time

struct MockStr {
    buf: [128]u8
    len: int
}

MockStr.From(s: str): MockStr {
    var out := Zero[MockStr]()
    b := s.AsBytes()
    n := if b.Len() > 128 { 128 } else { b.Len() }
    if n > 0 {
        (mut out.buf[0..n]).CopyFrom(b[0..n])
        out.len = n
    }
    return out
}

MockStr.Str(&self): str from self {
    if self.len <= 0 { return "" }
    return str.From(self.buf[0..self.len]) else { "" }
}

MockStr.EqStr(&self, s: str): bool {
    return self.Str() == s
}

struct MockKv {
    k: MockStr
    v: MockStr
    ttl_ms: i64
}

struct MockHash {
    k: MockStr
    f: MockStr
    v: MockStr
}

struct MockList {
    k: MockStr
    v: MockStr
}

struct MockSet {
    k: MockStr
    m: MockStr
}

struct MockZSet {
    k: MockStr
    m: MockStr
    score: f64
}

struct MockStream {
    s: MockStr
    id: MockStr
    f: MockStr
    v: MockStr
}

struct MockGroup {
    s: MockStr
    g: MockStr
}

struct MockScript {
    sha: MockStr
    body: MockStr
}

struct MockPubMsg {
    ch: MockStr
    payload: MockStr
    sharded: bool
}

linear view struct SimDb {
    resp3: bool
    req_user: MockStr
    req_pass: MockStr
    inject_push: bool
    stall_next: bool
    mod_ver: i64
    stream_seq: i64
    kv: HeapList[MockKv]
    hashes: HeapList[MockHash]
    lists: HeapList[MockList]
    sets: HeapList[MockSet]
    zsets: HeapList[MockZSet]
    streams: HeapList[MockStream]
    groups: HeapList[MockGroup]
    scripts: HeapList[MockScript]
}

SimDb.New(alloc: &Alloc, resp3: bool, user: str, pass: str, inject_push: bool): SimDb {
    return SimDb(
        resp3,
        req_user: MockStr.From(user),
        req_pass: MockStr.From(pass),
        inject_push,
        stall_next: false,
        mod_ver: 0,
        stream_seq: 0,
        kv: HeapList[MockKv].New(alloc),
        hashes: HeapList[MockHash].New(alloc),
        lists: HeapList[MockList].New(alloc),
        sets: HeapList[MockSet].New(alloc),
        zsets: HeapList[MockZSet].New(alloc),
        streams: HeapList[MockStream].New(alloc),
        groups: HeapList[MockGroup].New(alloc),
        scripts: HeapList[MockScript].New(alloc),
    )
}

SimDb.Free(self, alloc: &Alloc) {
    SimDb(kv, hashes, lists, sets, zsets, streams, groups, scripts, ..) := self
    kv.Free(alloc)
    hashes.Free(alloc)
    lists.Free(alloc)
    sets.Free(alloc)
    zsets.Free(alloc)
    streams.Free(alloc)
    groups.Free(alloc)
    scripts.Free(alloc)
}

struct SimServerCtx {
    db: Mutex[SimDb]
    pub_ch: Chan[MockPubMsg]
    conns: atomic.AtomicInt
}

SimServerCtx.Free(self, alloc: &Alloc) {
    SimServerCtx(db, pub_ch, ..) := self
    db.Into().Free(alloc)
    pub_ch.Free(alloc)
}

CmdIs(arg: str, upper: str): bool {
    a := arg.AsBytes()
    b := upper.AsBytes()
    if a.Len() != b.Len() { return false }
    for i in 0..a.Len() {
        var c := a[i]
        if c >= b'a' && c <= b'z' {
            c -= 32
        }
        if c != b[i] { return false }
    }
    return true
}

WriteSimple(alloc: &Alloc, out: mut HeapList[u8], s: str): OutOfMemory!void {
    try {
        out.Push(alloc, b'+')
        out.Extend(alloc, s.AsBytes())
        out.Extend(alloc, b"\r\n")
    }
}

WriteErr(alloc: &Alloc, out: mut HeapList[u8], s: str): OutOfMemory!void {
    try {
        out.Push(alloc, b'-')
        out.Extend(alloc, s.AsBytes())
        out.Extend(alloc, b"\r\n")
    }
}

WriteInt(alloc: &Alloc, out: mut HeapList[u8], n: i64): OutOfMemory!void {
    try {
        out.Push(alloc, b':')
        AppendAsciiI64(alloc, out, n)
        out.Extend(alloc, b"\r\n")
    }
}

WriteNull(alloc: &Alloc, out: mut HeapList[u8], proto3: bool): OutOfMemory!void {
    if proto3 {
        try out.Extend(alloc, b"_\r\n")
    } else {
        try out.Extend(alloc, b"$-1\r\n")
    }
}

WriteBool(alloc: &Alloc, out: mut HeapList[u8], b: bool, proto3: bool): OutOfMemory!void {
    if proto3 {
        try out.Extend(alloc, if b { b"#t\r\n" } else { b"#f\r\n" })
    } else {
        try WriteInt(alloc, out, if b { 1 } else { 0 })
    }
}

WriteDouble(alloc: &Alloc, out: mut HeapList[u8], f: f64, proto3: bool): OutOfMemory!void {
    if proto3 {
        try out.Push(alloc, b',')
        var tmp := HeapList[u8].New(alloc)
        defer tmp.Free(alloc)
        try AppendBulkF64(alloc, mut tmp, f)
        raw := tmp.Items()
        if nl := raw.Index(&b'\n') {
            try out.Extend(alloc, raw[nl + 1..])
        }
    } else {
        try AppendBulkF64(alloc, out, f)
    }
}

WriteFrameHdr(alloc: &Alloc, out: mut HeapList[u8], prefix: u8, n: int): OutOfMemory!void {
    try {
        out.Push(alloc, prefix)
        AppendAsciiI64(alloc, out, i64(n))
        out.Extend(alloc, b"\r\n")
    }
}

// ExecMockCmd executes one Redis command against SimDb and writes RESP into out.
ExecMockCmd(
    alloc: &Alloc,
    a: &Arena,
    io: Io,
    ctx: &SimServerCtx,
    args: []Value,
    proto3: mut bool,
    authed: mut bool,
    out: mut HeapList[u8],
): OutOfMemory!void {
    if args.Len() == 0 {
        try WriteErr(alloc, out, "ERR empty command")
        return
    }
    cmd := args[0].AsStr() else { "" }

    var should_stall := false
    {
        var g := ctx.db.Lock(io) else return
        if g.Ref().stall_next && (CmdIs(cmd, "GET") || CmdIs(cmd, "SELECT")) {
            should_stall = true
            g.Mut().stall_next = false
        }
        g.Unlock()
    }
    if should_stall {
        io.Sleep(time.Seconds(10)) else return
    }

    var g := ctx.db.Lock(io) else return
    onerr g.Unlock()
    db := g.Mut()

    if CmdIs(cmd, "HELLO") {
        if !db.resp3 {
            g.Unlock()
            try WriteErr(alloc, out, "ERR unknown command 'HELLO'")
            return
        }
        var i := 2
        for i < args.Len() {
            tok := args[i].AsStr() else { "" }
            if CmdIs(tok, "AUTH") && i + 2 < args.Len() {
                u := args[i + 1].AsStr() else { "" }
                p := args[i + 2].AsStr() else { "" }
                if db.req_pass.len > 0 && (!db.req_pass.EqStr(p) || (db.req_user.len > 0 && !db.req_user.EqStr(u))) {
                    g.Unlock()
                    try WriteErr(alloc, out, "WRONGPASS invalid username-password pair")
                    return
                }
                *authed = true
                i += 3
            } else if CmdIs(tok, "SETNAME") && i + 1 < args.Len() {
                i += 2
            } else {
                i += 1
            }
        }
        if db.req_pass.len > 0 && !(*authed) {
            g.Unlock()
            try WriteErr(
                alloc,
                out,
                "NOAUTH HELLO must be called with the client already authenticated",
            )
            return
        }
        *proto3 = true
        g.Unlock()
        try {
            WriteFrameHdr(alloc, out, b'%', 2)
            AppendBulkStr(alloc, out, "server")
            AppendBulkStr(alloc, out, "redis")
            AppendBulkStr(alloc, out, "proto")
            WriteInt(alloc, out, 3)
        }
        return
    }

    if CmdIs(cmd, "AUTH") {
        var u := "default"
        var p := ""
        if args.Len() >= 3 {
            u = args[1].AsStr() else { "" }
            p = args[2].AsStr() else { "" }
        } else if args.Len() == 2 {
            p = args[1].AsStr() else { "" }
        }
        if db.req_pass.len > 0 && (!db.req_pass.EqStr(p) || (db.req_user.len > 0 && !db.req_user.EqStr(u))) {
            g.Unlock()
            try WriteErr(alloc, out, "WRONGPASS invalid username-password pair")
            return
        }
        *authed = true
        g.Unlock()
        try WriteSimple(alloc, out, "OK")
        return
    }

    if db.req_pass.len > 0 && !(*authed) {
        g.Unlock()
        try WriteErr(alloc, out, "NOAUTH Authentication required.")
        return
    }

    if *proto3 && db.inject_push && (CmdIs(cmd, "GET") || CmdIs(cmd, "PING")) {
        try {
            WriteFrameHdr(alloc, out, b'>', 2)
            AppendBulkStr(alloc, out, "invalidate")
            WriteFrameHdr(alloc, out, b'*', 1)
            AppendBulkStr(alloc, out, "stale-key")
        }
    }

    if CmdIs(cmd, "CLIENT") || CmdIs(cmd, "SELECT") {
        g.Unlock()
        try WriteSimple(alloc, out, "OK")
        return
    }
    if CmdIs(cmd, "PING") {
        g.Unlock()
        if args.Len() >= 2 {
            try AppendBulkStr(alloc, out, args[1].AsStr() else { "" })
        } else {
            try WriteSimple(alloc, out, "PONG")
        }
        return
    }
    if CmdIs(cmd, "ECHO") {
        g.Unlock()
        msg := if args.Len() >= 2 { args[1].AsStr() else { "" } } else { "" }
        try AppendBulkStr(alloc, out, msg)
        return
    }
    if CmdIs(cmd, "INFO") {
        g.Unlock()
        try AppendBulkStr(alloc, out, "# Server\r\nredis_version:7.4.0-sim\r\n")
        return
    }
    if CmdIs(cmd, "DBSIZE") {
        n := i64(db.kv.Len())
        g.Unlock()
        try WriteInt(alloc, out, n)
        return
    }
    if CmdIs(cmd, "FLUSHDB") {
        db.kv.Clear()
        db.hashes.Clear()
        db.lists.Clear()
        db.sets.Clear()
        db.zsets.Clear()
        db.streams.Clear()
        db.groups.Clear()
        db.mod_ver += 1
        g.Unlock()
        try WriteSimple(alloc, out, "OK")
        return
    }

    handled := try ExecMockStringsAndKeys(alloc, a, db, cmd, args, *proto3, out)
    if handled {
        g.Unlock()
        return
    }
    handled2 := try ExecMockHashAndList(alloc, a, db, cmd, args, *proto3, out)
    if handled2 {
        g.Unlock()
        return
    }
    handled3 := try ExecMockCmdMore(alloc, a, db, cmd, args, *proto3, out)
    if handled3 {
        g.Unlock()
        return
    }
    if (CmdIs(cmd, "PUBLISH") || CmdIs(cmd, "SPUBLISH")) && args.Len() >= 3 {
        ch := args[1].AsStr() else { "" }
        msg := args[2].AsStr() else { "" }
        sharded := CmdIs(cmd, "SPUBLISH")
        g.Unlock()
        ctx.pub_ch.Send(
            io,
            MockPubMsg(ch: MockStr.From(ch), payload: MockStr.From(msg), sharded),
        ) else {}
        try WriteInt(alloc, out, 1)
        return
    }
    g.Unlock()
    try WriteErr(alloc, out, "ERR unknown command")
}

ExecMockStringsAndKeys(
    alloc: &Alloc,
    a: &Arena,
    db: mut SimDb,
    cmd: str,
    args: []Value,
    proto3: bool,
    out: mut HeapList[u8],
): OutOfMemory!bool {
    if CmdIs(cmd, "SET") && args.Len() >= 3 {
        key := args[1].AsStr() else { "" }
        val := args[2].AsStr() else { "" }
        var nx := false
        var xx := false
        var ttl_ms: i64 = -1
        var keep_ttl := false
        var i := 3
        for i < args.Len() {
            opt := args[i].AsStr() else { "" }
            if CmdIs(opt, "NX") {
                nx = true
            } else if CmdIs(opt, "XX") {
                xx = true
            } else if CmdIs(opt, "KEEPTTL") {
                keep_ttl = true
            } else if CmdIs(opt, "EX") && i + 1 < args.Len() {
                ttl_ms = (args[i + 1].AsInt() else { 0 }) * 1000
                i += 1
            } else if CmdIs(opt, "PX") && i + 1 < args.Len() {
                ttl_ms = args[i + 1].AsInt() else { 0 }
                i += 1
            }
            i += 1
        }
        var found := -1
        for idx, e in db.kv.Items() {
            if e.k.EqStr(key) {
                found = idx
                break
            }
        }
        if (nx && found >= 0) || (xx && found < 0) {
            try WriteNull(alloc, out, proto3)
            return true
        }
        if found >= 0 {
            prev_ttl := db.kv.Items()[found].ttl_ms
            db.kv.ItemsMut()[found].v = MockStr.From(val)
            db.kv.ItemsMut()[found].ttl_ms = if keep_ttl { prev_ttl } else { ttl_ms }
        } else {
            try db.kv.Push(alloc, MockKv(k: MockStr.From(key), v: MockStr.From(val), ttl_ms))
        }
        db.mod_ver += 1
        try WriteSimple(alloc, out, "OK")
        return true
    }
    if CmdIs(cmd, "GET") && args.Len() >= 2 {
        key := args[1].AsStr() else { "" }
        for e in db.lists.Items() {
            if e.k.EqStr(key) {
                try WriteErr(
                    alloc,
                    out,
                    "WRONGTYPE Operation against a key holding the wrong kind of value",
                )
                return true
            }
        }
        for e in db.kv.Items() {
            if e.k.EqStr(key) {
                try AppendBulkStr(alloc, out, e.v.Str())
                return true
            }
        }
        try WriteNull(alloc, out, proto3)
        return true
    }
    if CmdIs(cmd, "MSET") {
        var i := 1
        for i + 1 < args.Len() {
            key := args[i].AsStr() else { "" }
            val := args[i + 1].AsStr() else { "" }
            var found := -1
            for idx, e in db.kv.Items() {
                if e.k.EqStr(key) {
                    found = idx
                    break
                }
            }
            if found >= 0 {
                db.kv.ItemsMut()[found].v = MockStr.From(val)
            } else {
                try db.kv.Push(
                    alloc,
                    MockKv(k: MockStr.From(key), v: MockStr.From(val), ttl_ms: -1),
                )
            }
            i += 2
        }
        db.mod_ver += 1
        try WriteSimple(alloc, out, "OK")
        return true
    }
    if CmdIs(cmd, "MGET") {
        try WriteFrameHdr(alloc, out, b'*', args.Len() - 1)
        for i in 1..args.Len() {
            key := args[i].AsStr() else { "" }
            var got := false
            for e in db.kv.Items() {
                if e.k.EqStr(key) {
                    try AppendBulkStr(alloc, out, e.v.Str())
                    got = true
                    break
                }
            }
            if !got {
                try WriteNull(alloc, out, proto3)
            }
        }
        return true
    }
    if (CmdIs(cmd, "INCR") || CmdIs(cmd, "DECR") || CmdIs(
        cmd,
        "INCRBY",
    ) || CmdIs(cmd, "DECRBY")) && args.Len() >= 2 {
        key := args[1].AsStr() else { "" }
        delta: i64 = if CmdIs(cmd, "DECR") { -1 } else if CmdIs(cmd, "INCR") { 1 } else if CmdIs(
            cmd,
            "DECRBY",
        ) { -(args[2].AsInt() else { 0 }) } else { args[2].AsInt() else { 0 } }
        var found := -1
        for idx, e in db.kv.Items() {
            if e.k.EqStr(key) {
                found = idx
                break
            }
        }
        cur := if found >= 0 { db.kv.Items()[found].v.Str().ParseInt() else { 0 } } else { 0 }
        next := cur + delta
        s := try a.Fmt("{next}")
        if found >= 0 {
            db.kv.ItemsMut()[found].v = MockStr.From(s)
        } else {
            try db.kv.Push(alloc, MockKv(k: MockStr.From(key), v: MockStr.From(s), ttl_ms: -1))
        }
        db.mod_ver += 1
        try WriteInt(alloc, out, next)
        return true
    }
    if CmdIs(cmd, "INCRBYFLOAT") && args.Len() >= 3 {
        key := args[1].AsStr() else { "" }
        delta := args[2].AsF64() else { 0.0 }
        var found := -1
        for idx, e in db.kv.Items() {
            if e.k.EqStr(key) {
                found = idx
                break
            }
        }
        cur := if found >= 0 { db.kv.Items()[found].v.Str().ParseFloat() else { 0.0 } } else { 0.0 }
        next := cur + delta
        s := try a.Fmt("{next}")
        if found >= 0 {
            db.kv.ItemsMut()[found].v = MockStr.From(s)
        } else {
            try db.kv.Push(alloc, MockKv(k: MockStr.From(key), v: MockStr.From(s), ttl_ms: -1))
        }
        db.mod_ver += 1
        try AppendBulkF64(alloc, out, next)
        return true
    }
    if CmdIs(cmd, "APPEND") && args.Len() >= 3 {
        key := args[1].AsStr() else { "" }
        add := args[2].AsStr() else { "" }
        var found := -1
        for idx, e in db.kv.Items() {
            if e.k.EqStr(key) {
                found = idx
                break
            }
        }
        prev := if found >= 0 { db.kv.Items()[found].v.Str() } else { "" }
        joined := try a.Fmt("{prev}{add}")
        if found >= 0 {
            db.kv.ItemsMut()[found].v = MockStr.From(joined)
        } else {
            try db.kv.Push(alloc, MockKv(k: MockStr.From(key), v: MockStr.From(joined), ttl_ms: -1))
        }
        try WriteInt(alloc, out, i64(joined.Len()))
        return true
    }
    if CmdIs(cmd, "STRLEN") && args.Len() >= 2 {
        key := args[1].AsStr() else { "" }
        var n: i64 = 0
        for e in db.kv.Items() {
            if e.k.EqStr(key) {
                n = i64(e.v.len)
                break
            }
        }
        try WriteInt(alloc, out, n)
        return true
    }
    if CmdIs(cmd, "DEL") || CmdIs(cmd, "UNLINK") {
        var removed: i64 = 0
        for i in 1..args.Len() {
            key := args[i].AsStr() else { "" }
            var idx := 0
            for idx < db.kv.Len() {
                if db.kv.Items()[idx].k.EqStr(key) {
                    _ = db.kv.SwapRemove(idx)
                    removed += 1
                } else {
                    idx += 1
                }
            }
        }
        db.mod_ver += 1
        try WriteInt(alloc, out, removed)
        return true
    }
    if CmdIs(cmd, "EXISTS") {
        var cnt: i64 = 0
        for i in 1..args.Len() {
            key := args[i].AsStr() else { "" }
            for e in db.kv.Items() {
                if e.k.EqStr(key) {
                    cnt += 1
                    break
                }
            }
        }
        try WriteInt(alloc, out, cnt)
        return true
    }
    if (CmdIs(cmd, "EXPIRE") || CmdIs(cmd, "PEXPIRE")) && args.Len() >= 3 {
        key := args[1].AsStr() else { "" }
        v := args[2].AsInt() else { 0 }
        ms := if CmdIs(cmd, "EXPIRE") { v * 1000 } else { v }
        var ok := false
        for i in 0..db.kv.Len() {
            if db.kv.Items()[i].k.EqStr(key) {
                db.kv.ItemsMut()[i].ttl_ms = ms
                ok = true
                break
            }
        }
        try WriteInt(alloc, out, if ok { 1 } else { 0 })
        return true
    }
    if (CmdIs(cmd, "TTL") || CmdIs(cmd, "PTTL")) && args.Len() >= 2 {
        key := args[1].AsStr() else { "" }
        var res: i64 = -2
        for e in db.kv.Items() {
            if e.k.EqStr(key) {
                res = if e.ttl_ms < 0 { -1 } else if CmdIs(
                    cmd,
                    "TTL",
                ) { e.ttl_ms / 1000 } else { e.ttl_ms }
                break
            }
        }
        try WriteInt(alloc, out, res)
        return true
    }
    if CmdIs(cmd, "TYPE") && args.Len() >= 2 {
        key := args[1].AsStr() else { "" }
        var ty := "none"
        for e in db.kv.Items() {
            if e.k.EqStr(key) {
                ty = "string"
                break
            }
        }
        try WriteSimple(alloc, out, ty)
        return true
    }
    if CmdIs(cmd, "RENAME") && args.Len() >= 3 {
        old_k := args[1].AsStr() else { "" }
        new_k := args[2].AsStr() else { "" }
        for i in 0..db.kv.Len() {
            if db.kv.Items()[i].k.EqStr(old_k) {
                db.kv.ItemsMut()[i].k = MockStr.From(new_k)
                try WriteSimple(alloc, out, "OK")
                return true
            }
        }
        try WriteErr(alloc, out, "ERR no such key")
        return true
    }
    if CmdIs(cmd, "SCAN") {
        try {
            WriteFrameHdr(alloc, out, b'*', 2)
            AppendBulkStr(alloc, out, "0")
            WriteFrameHdr(alloc, out, b'*', db.kv.Len())
        }
        for e in db.kv.Items() {
            try AppendBulkStr(alloc, out, e.k.Str())
        }
        return true
    }
    return false
}

HandleSimConn(h: &Heap, io: Io, conn: net.Conn, ctx: &SimServerCtx) {
    defer conn.Abandon()
    _ = ctx.conns.Add(1)
    alloc := h.Alloc()
    var rx := RespReader.New(alloc, DefaultLimits()) else return
    defer rx.Free(alloc)
    var out := HeapList[u8].New(alloc)
    defer out.Free(alloc)
    var a := Arena.New(h) else return
    defer a.Free()

    var proto3 := false
    var authed := false
    var in_multi := false
    var watching := false
    var watch_ver: i64 = 0
    var queued := HeapList[u8].New(alloc)
    defer queued.Free(alloc)
    var queued_n := 0

    tr := TransportRef.Plain(conn: &conn)
    for {
        a.Reset()
        val := rx.ReadValue(alloc, &a, io, tr) else return
        args := val.AsArray() else return
        if args.Len() == 0 { return }
        cmd := args[0].AsStr() else { "" }
        out.Clear()

        if CmdIs(cmd, "SUBSCRIBE") || CmdIs(cmd, "PSUBSCRIBE") || CmdIs(cmd, "SSUBSCRIBE") {
            HandleSimPubSub(
                alloc,
                &a,
                io,
                &conn,
                mut rx,
                ctx,
                cmd,
                args,
                proto3,
                mut out,
            ) else return
            return
        }
        if CmdIs(cmd, "WATCH") {
            g := ctx.db.Lock(io) else return
            watching = true
            watch_ver = g.Ref().mod_ver
            g.Unlock()
            WriteSimple(alloc, mut out, "OK") else return
            conn.WriteAll(io, out.Items()) else return
            continue
        }
        if CmdIs(cmd, "UNWATCH") {
            watching = false
            WriteSimple(alloc, mut out, "OK") else return
            conn.WriteAll(io, out.Items()) else return
            continue
        }
        if CmdIs(cmd, "MULTI") {
            in_multi = true
            queued.Clear()
            queued_n = 0
            WriteSimple(alloc, mut out, "OK") else return
            conn.WriteAll(io, out.Items()) else return
            continue
        }
        if CmdIs(cmd, "DISCARD") {
            in_multi = false
            watching = false
            queued.Clear()
            queued_n = 0
            WriteSimple(alloc, mut out, "OK") else return
            conn.WriteAll(io, out.Items()) else return
            continue
        }
        if CmdIs(cmd, "EXEC") {
            in_multi = false
            var conflict := false
            if watching {
                g := ctx.db.Lock(io) else return
                conflict = g.Ref().mod_ver != watch_ver
                g.Unlock()
                watching = false
            }
            if conflict {
                queued.Clear()
                queued_n = 0
                if proto3 {
                    WriteNull(alloc, mut out, true) else return
                } else {
                    out.Extend(alloc, b"*-1\r\n") else return
                }
                conn.WriteAll(io, out.Items()) else return
                continue
            }
            WriteFrameHdr(alloc, mut out, b'*', queued_n) else return
            var off := 0
            qdata := queued.Items()
            for _ in 0..queued_n {
                dec := DecodeResp(&a, qdata[off..], DefaultLimits()) else break
                off += dec.consumed
                qargs := dec.value.AsArray() else break
                ExecMockCmd(alloc, &a, io, ctx, qargs, mut proto3, mut authed, mut out) else return
            }
            queued.Clear()
            queued_n = 0
            conn.WriteAll(io, out.Items()) else return
            continue
        }
        if in_multi {
            AppendArrayHeader(alloc, mut queued, args.Len()) else return
            for item in args {
                b := item.AsBytes() else { b"" }
                AppendBulkBytes(alloc, mut queued, b) else return
            }
            queued_n += 1
            WriteSimple(alloc, mut out, "QUEUED") else return
            conn.WriteAll(io, out.Items()) else return
            continue
        }

        ExecMockCmd(alloc, &a, io, ctx, args, mut proto3, mut authed, mut out) else return
        conn.WriteAll(io, out.Items()) else return
    }
}

HandleSimPubSub(
    alloc: &Alloc,
    a: &Arena,
    io: Io,
    conn: &net.Conn,
    rx: mut RespReader,
    ctx: &SimServerCtx,
    cmd: str,
    args: []Value,
    proto3: bool,
    out: mut HeapList[u8],
): Error!void {
    kind := if CmdIs(
        cmd,
        "PSUBSCRIBE",
    ) { "psubscribe" } else if CmdIs(cmd, "SSUBSCRIBE") { "ssubscribe" } else { "subscribe" }
    is_pat := CmdIs(cmd, "PSUBSCRIBE")
    is_sh := CmdIs(cmd, "SSUBSCRIBE")
    target := if args.Len() >= 2 { args[1].AsStr() else { "" } } else { "" }
    hdr: u8 = if proto3 { b'>' } else { b'*' }
    try {
        WriteFrameHdr(alloc, out, hdr, 3)
        AppendBulkStr(alloc, out, kind)
        AppendBulkStr(alloc, out, target)
        WriteInt(alloc, out, 1)
        conn.WriteAll(io, out.Items())
    }

    msg := ctx.pub_ch.Recv(io) else return
    out.Clear()
    if is_pat {
        try {
            WriteFrameHdr(alloc, out, hdr, 4)
            AppendBulkStr(alloc, out, "pmessage")
            AppendBulkStr(alloc, out, target)
            AppendBulkStr(alloc, out, msg.ch.Str())
            AppendBulkStr(alloc, out, msg.payload.Str())
        }
    } else if is_sh {
        try {
            WriteFrameHdr(alloc, out, hdr, 3)
            AppendBulkStr(alloc, out, "smessage")
            AppendBulkStr(alloc, out, msg.ch.Str())
            AppendBulkStr(alloc, out, msg.payload.Str())
        }
    } else {
        try {
            WriteFrameHdr(alloc, out, hdr, 3)
            AppendBulkStr(alloc, out, "message")
            AppendBulkStr(alloc, out, msg.ch.Str())
            AppendBulkStr(alloc, out, msg.payload.Str())
        }
    }
    try conn.WriteAll(io, out.Items())

    tr := TransportRef.Plain(conn)
    for {
        nv := rx.ReadValue(alloc, a, io, tr) else return
        nargs := nv.AsArray() else return
        ncmd := nargs[0].AsStr() else { "" }
        out.Clear()
        if CmdIs(ncmd, "PING") {
            p := if nargs.Len() >= 2 { nargs[1].AsStr() else { "" } } else { "" }
            if proto3 {
                if p.Len() == 0 {
                    try WriteSimple(alloc, out, "PONG")
                } else {
                    try AppendBulkStr(alloc, out, p)
                }
            } else {
                try {
                    WriteFrameHdr(alloc, out, b'*', 2)
                    AppendBulkStr(alloc, out, "pong")
                    AppendBulkStr(alloc, out, p)
                }
            }
            try conn.WriteAll(io, out.Items())
        } else if CmdIs(ncmd, "UNSUBSCRIBE") || CmdIs(
            ncmd,
            "PUNSUBSCRIBE",
        ) || CmdIs(ncmd, "SUNSUBSCRIBE") {
            uk := if CmdIs(
                ncmd,
                "PUNSUBSCRIBE",
            ) { "punsubscribe" } else if CmdIs(
                ncmd,
                "SUNSUBSCRIBE",
            ) { "sunsubscribe" } else { "unsubscribe" }
            ut := if nargs.Len() >= 2 { nargs[1].AsStr() else { "" } } else { target }
            try {
                WriteFrameHdr(alloc, out, hdr, 3)
                AppendBulkStr(alloc, out, uk)
                AppendBulkStr(alloc, out, ut)
                WriteInt(alloc, out, 0)
                conn.WriteAll(io, out.Items())
            }
        }
    }
}

ServeSimRedis(h: &Heap, io: Io, listener: net.Listener, ctx: &SimServerCtx) {
    defer listener.Close()
    scope s := io.Scope() {
        for {
            st := listener.Accept(io) else break
            conn := st.Conn()
            s.go HandleSimConn(h, io, conn, ctx)
        }
    }
}
