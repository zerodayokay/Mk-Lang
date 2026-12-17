// Why: ServeWith, ServeOn and ServeChan must serve HTTP/2 connections (over
// TLS ALPN "h2" or cleartext h2c) through the exact same DirectFn and RelayFn
// handlers, Response, and Link interfaces as HTTP/1.
//
// What: H2ResField, BuildH2OutHeaders, BuildH2ServerRequest, and ServeH2.
//
// How: ServeH2 runs h2.Conn.Writer and on-demand workers (up to h2_streams,
// each keeping one resettable Arena while requests are queued) inside one
// scope alongside h2.Conn.ServeInto.

import std.core
import std.http.fields
import std.http.h2
import std.net

struct H2ResField {
    name: str
    value: str
}

impl fields.Field for H2ResField {
    Name(&self): []u8 {
        return self.name.AsBytes()
    }

    Value(&self): []u8 {
        return self.value.AsBytes()
    }

    Sensitive(&self): bool {
        return false
    }
}

struct H2WorkerState {
    total: int
    busy: int
    pending: int
    max: int
}

struct H2WorkerCtx[C, T] {
    conn: &h2.Conn
    peer: ?net.Addr
    heap: &Heap
    o: &ServerOptions
    c: &C
    plain: ?DirectFn[C]
    relay: ?RelayFn[C, T]
    jobs: &Chan[h2.Request]
    pool: &Mutex[H2WorkerState]
    secure: bool
}

FormatIntIntoArena(a: &Arena, n: int): OutOfMemory!str from a {
    if n == 0 {
        return try a.Dup("0")
    }
    var buf: [32]u8 = [0; 32]
    var i := 32
    var v := n
    var neg := false
    if v < 0 {
        neg = true
        v = -v
    }
    for v > 0 {
        i -= 1
        buf[i] = Trunc[u8](0x30 + v % 10)
        v /= 10
    }
    if neg {
        i -= 1
        buf[i] = b'-'
    }
    s := str.From(buf[i..32]) else return try a.Dup("0")
    return try a.Dup(s)
}

IsH2SkippedResponseHeader(name: str): bool {
    return EqFold(
        name,
        "transfer-encoding",
    ) || EqFold(
        name,
        "connection",
    ) || EqFold(name, "keep-alive") || EqFold(name, "upgrade") || EqFold(
        name,
        "proxy-connection",
    ) || EqFold(name, "te")
}

BuildH2OutHeaders(
    a: &Arena,
    res: &Response,
    is_flush: bool,
    total_len: int,
): OutOfMemory![]H2ResField from a {
    var out := List[H2ResField].New(a)
    code := res.code
    bodyless := code < 200 || code == 204 || code == 304
    var user_len := false
    for h in res.headers.Items() {
        if !IsToken(h.name) {
            continue
        }
        if EqFold(h.name, "content-length") {
            if bodyless || is_flush || !res.head || user_len || ParseLength(h.value.AsBytes()) < 0 {
                continue
            }
            user_len = true
        } else if IsH2SkippedResponseHeader(h.name) {
            continue
        }
        nc := try a.Dup(h.name)
        vc := try a.Dup(h.value)
        try out.Push(H2ResField(name: nc, value: vc))
    }
    if !bodyless && !is_flush && !user_len {
        cl_str := try FormatIntIntoArena(a, total_len)
        try out.Push(H2ResField(name: "content-length", value: cl_str))
    }
    return out.Done()[..]
}

CopyJoinedCookie(a: &Arena, hb: &fields.FieldBlock): OutOfMemory!?str from a {
    cookie := "cookie".AsBytes()
    var count := 0
    var need := 0
    for f in hb.Iter() {
        if f.name.Len() == cookie.Len() && core.BytesEqual(f.name, 0, cookie) {
            if count > 0 {
                need += 2
            }
            need += f.value.Len()
            count += 1
        }
    }
    if count <= 1 {
        return none
    }
    buf := try a.Slice[u8](need)
    _ = fields.JoinCookies(hb, buf).Must()
    s := str.From(buf[..]) else return none
    return some(s)
}

BuildH2ServerRequest(
    a: &Arena,
    hb: &fields.FieldBlock,
    body: &HeapList[u8],
): Error!Request from a, body {
    var method := ""
    var scheme := ""
    var authority := ""
    var target := ""
    var saw_host := false
    var headers := List[Header].New(a)
    joined_cookie := try CopyJoinedCookie(a, hb)
    var emitted_cookie := false
    for f in hb.Iter() {
        fn_ := str.From(f.name) else fail BadRequest(offset: 0)
        fv := str.From(f.value) else fail BadRequest(offset: 0)
        if fn_ == ":method" {
            method = try a.Dup(fv)
        } else if fn_ == ":scheme" {
            scheme = try a.Dup(fv)
        } else if fn_ == ":authority" {
            authority = try a.Dup(fv)
        } else if fn_ == ":path" {
            target = try a.Dup(fv)
        } else if fn_.Len() > 0 && fn_.AsBytes()[0] == b':' {
            fail BadRequest(offset: 0)
        } else if fn_ == "cookie" {
            if jc := joined_cookie {
                if !emitted_cookie {
                    try headers.Push(Header(name: "cookie", value: jc))
                    emitted_cookie = true
                }
            } else {
                nc := try a.Dup(fn_)
                vc := try a.Dup(fv)
                try headers.Push(Header(name: nc, value: vc))
            }
        } else {
            if fn_ == "host" {
                if authority.Len() > 0 {
                    continue
                }
                saw_host = true
            }
            nc := try a.Dup(fn_)
            vc := try a.Dup(fv)
            try headers.Push(Header(name: nc, value: vc))
        }
    }
    if scheme != "http" && scheme != "https" {
        fail BadRequest(offset: 0)
    }
    if authority.Len() > 0 || !saw_host {
        if authority.Len() > 0 {
            try headers.Push(Header(name: "host", value: authority))
        }
    }
    rt_target := try ParseTarget(target, method, 0, target.Len(), 0)
    empty_params := List[Header].New(a).Done()[..]
    return Request(
        method,
        path: rt_target.path,
        query: rt_target.query,
        headers: headers.Done()[..],
        params: empty_params,
        body: body.Items(),
    )
}

SendH2Response(
    a: &Arena,
    io: Io,
    conn: &h2.Conn,
    s: h2.StreamRef,
    res: mut Response,
    is_head: bool,
    failed: bool,
) {
    if res.fl.failed || (res.fl.head && failed) {
        conn.Reset(s, h2.Cancel)
        return
    }
    if res.fl.head {
        if res.fl.mode == FlushNoBody {
            return
        }
        db := res.data.Bytes()
        dn := db.Len()
        tb := res.text.Str().AsBytes()
        tn := tb.Len()
        drem := if res.fl.dsent < dn { db[res.fl.dsent..dn] } else { "".AsBytes() }
        trem := if res.fl.tsent < tn { tb[res.fl.tsent..tn] } else { "".AsBytes() }
        if drem.Len() > 0 {
            conn.Write(io, s, drem, trem.Len() == 0) else return
        }
        if trem.Len() > 0 {
            conn.Write(io, s, trem, true) else {}
        } else if drem.Len() == 0 {
            empty: [0]u8 = []
            conn.Write(io, s, &empty, true) else {}
        }
        return
    }
    res.head = is_head
    if failed || res.code < 200 || res.code > 999 {
        res.code = 500
        res.headers.Clear()
        res.data.Clear()
        res.text.Clear()
    }
    bodyless := res.code < 200 || res.code == 204 || res.code == 304
    db := res.data.Bytes()
    tb := res.text.Str().AsBytes()
    total := db.Len() + tb.Len()
    send_body := !bodyless && !is_head && total > 0
    hs := BuildH2OutHeaders(a, &res, false, total) else {
        var empty_hs: [0]H2ResField = []
        conn.Respond(io, s, 500, &empty_hs, true) else {}
        return
    }
    conn.Respond(io, s, res.code, hs, !send_body) else e {
        match e {
            h2.BadField {
                var empty_hs: [0]H2ResField = []
                conn.Respond(io, s, 500, &empty_hs, true) else {}
            }
            _ {}
        }
        return
    }
    if send_body {
        if db.Len() > 0 {
            conn.Write(io, s, db, tb.Len() == 0) else return
        }
        if tb.Len() > 0 {
            conn.Write(io, s, tb, true) else {}
        }
    }
}

HandleH2Request[C: Share, T: Send](
    wctx: &H2WorkerCtx[C, T],
    rh: &Heap into ch,
    ch: ?&Chan[T],
    a: &Arena,
    io: Io,
    job: h2.Request,
) {
    s := job.stream
    h2.Request(head, body, ..) := job
    req := BuildH2ServerRequest(a, &head, &body) else {
        var empty_hs: [0]H2ResField = []
        wctx.conn.Respond(io, s, 400, &empty_hs, true) else {}
        wctx.conn.Done(s, head, body)
        return
    }
    is_head := req.method == "HEAD"
    var res := Response.New(a)
    res.head = is_head
    res.version = HttpVersion.Http2
    res.secure = wctx.secure
    declared: i64 = if cl := req.Header("content-length") { i64(ParseLength(cl.AsBytes())) } else { -1 }
    h2_body_state := Mutex[H2BodyState].New(H2BodyState(
        declared,
        limit: i64(wctx.o.body_bytes),
        server_limit: i64(wctx.o.body_bytes),
        ..zero
    ))
    h2_body: ?&Mutex[H2BodyState] = if wctx.o.stream_bodies { some(&h2_body_state) } else { none }
    link := Link(
        version: HttpVersion.Http2,
        peer: wctx.peer,
        h2_body,
        h3_port: wctx.o.h3_port,
        h2: some(H2FlushTarget(conn: wctx.conn, stream: s)),
        io,
        rest: "".AsBytes(),
        pace: wctx.o.request_header,
        ..zero
    )
    var failed := false
    var err_status := 0
    CallHandler(wctx.c, rh, ch, wctx.plain, wctx.relay, a, io, &req, mut res, &link) else err {
        match err {
            Status(code) {
                if res.fl.head {
                    failed = true
                } else {
                    res.code = code
                    res.data.Clear()
                    res.text.Clear()
                }
            }
            TooLarge {
                if !wctx.o.stream_bodies || res.fl.head {
                    failed = true
                } else {
                    err_status = 413
                }
            }
            BadRequest {
                if !wctx.o.stream_bodies || res.fl.head {
                    failed = true
                } else {
                    err_status = 400
                }
            }
            _ {
                failed = true
            }
        }
    }
    if wctx.o.stream_bodies && !res.fl.head {
        bg := h2_body_state.Lock(io.NoCancel()).Must()
        b413 := bg.Ref().too_large
        b400 := bg.Ref().bad
        bg.Unlock()
        if err_status == 413 || (failed && b413) {
            res.Clear(413)
            failed = false
        } else if err_status == 400 || (failed && b400) {
            res.Clear(400)
            failed = false
        }
    }
    res.AdvertiseH3(wctx.o.h3_port) else { failed = true }
    SendH2Response(a, io, wctx.conn, s, mut res, is_head, failed)
    wctx.conn.Done(s, head, body)
}

NewH2WorkerArena(heap: &Heap): ?Arena {
    return some(Arena.New(heap) else return none)
}

H2Worker[C: Share, T: Send](io: Io, wctx: &H2WorkerCtx[C, T], rh: &Heap into ch, ch: ?&Chan[T]) {
    var arena := NewH2WorkerArena(wctx.heap)
    defer {
        if a := arena {
            a.Free()
        }
    }
    nc := io.NoCancel()
    for {
        var pg := wctx.pool.Lock(nc).Must()
        st := pg.Mut()
        if st.pending == 0 {
            st.total -= 1
            pg.Unlock()
            return
        }
        st.pending -= 1
        st.busy += 1
        pg.Unlock()
        // pending reserves a job already queued by OnH2Request.
        rjob := wctx.jobs.Recv(nc).Must()
        if a := mut arena {
            HandleH2Request(wctx, rh, ch, &a, io, rjob)
            a.Reset()
        } else {
            h2.Request(stream: ds, head: dh, body: db) := rjob
            wctx.conn.Reset(ds, h2.RefusedStream)
            wctx.conn.Done(ds, dh, db)
        }
        var pg2 := wctx.pool.Lock(nc).Must()
        pg2.Mut().busy -= 1
        pg2.Unlock()
    }
}

struct H2ServeCtx {
    io: Io
    conn: &h2.Conn
    pool: &Mutex[H2WorkerState]
    jobs: &Chan[h2.Request]
    spawn_ch: &Chan[int]
}

OnH2Request(sctx: &H2ServeCtx, conn: &h2.Conn, r: h2.Request into sctx) {
    var pg := sctx.pool.Lock(sctx.io.NoCancel()).Must()
    unsent := sctx.jobs.TrySend(r).Must()
    if unsent.IsNone() {
        pg.Mut().pending += 1
    }
    pg.Unlock()
    if drop := unsent {
        h2.Request(stream: ds, head: dh, body: db) := drop
        conn.Reset(ds, h2.RefusedStream)
        conn.Done(ds, dh, db)
        return
    }
    _ = sctx.spawn_ch.TrySend(1) else {}
}

H2ReaderTask(io: Io, sctx: &H2ServeCtx) {
    sctx.conn.ServeInto(io, sctx, OnH2Request) else {}
    sctx.jobs.Close()
    sctx.spawn_ch.Close()
}

H2WriterTask(io: Io, conn: &h2.Conn) {
    conn.Writer(io) else {}
}

ServeH2[C: Share, T: Send](
    conn: net.Conn,
    heap: &Heap into conn,
    io: Io,
    o: &ServerOptions,
    c: &C,
    rh: &Heap into ch,
    ch: ?&Chan[T],
    plain: ?DirectFn[C],
    relay: ?RelayFn[C, T],
    pre: []u8,
    secure: bool,
) {
    peer := conn.PeerAddr()
    streams := if o.h2_streams < 1 { 1 } else { o.h2_streams }
    lim := h2.Limits(
        streams,
        window: if o.stream_bodies { 262144 } else { 65535 },
        header_bytes: o.header_bytes,
        body_bytes: o.body_bytes,
        write_limit: o.request_header,
        close_limit: core.DurationOf(5_000_000_000),
        idle_limit: o.keep_alive,
    )
    h2c_box := if o.stream_bodies {
        h2.Conn.ServerStreaming(heap, io, conn, lim, pre) else {
            conn.Abandon()
            return
        }
    } else {
        h2.Conn.Server(heap, io, conn, lim, pre) else {
            conn.Abandon()
            return
        }
    }
    a := heap.Alloc()
    var jobs := Chan[h2.Request].New(a, streams * 2) else {
        h2c_box.Take(a).Abandon()
        return
    }
    var spawn_ch := Chan[int].New(a, streams * 4) else {
        jobs.FreeEmpty(a)
        h2c_box.Take(a).Abandon()
        return
    }
    pool := Mutex[H2WorkerState].New(H2WorkerState(total: 0, busy: 0, pending: 0, max: streams))
    wctx := H2WorkerCtx[C, T](
        conn: h2c_box.Ref(),
        peer,
        heap,
        o,
        c,
        plain,
        relay,
        jobs: &jobs,
        pool: &pool,
        secure,
    )
    sctx := H2ServeCtx(io, conn: h2c_box.Ref(), pool: &pool, jobs: &jobs, spawn_ch: &spawn_ch)
    scope hs := io.Scope() {
        hs.go H2WriterTask(io, h2c_box.Ref())
        hs.go H2ReaderTask(io, &sctx)
        nc := io.NoCancel()
        for {
            _ = spawn_ch.Recv(io) else break
            var spawn := false
            {
                var pg := pool.Lock(nc).Must()
                defer pg.Unlock()
                st := pg.Mut()
                if st.total - st.busy < st.pending && st.total < st.max {
                    st.total += 1
                    spawn = true
                }
            }
            if spawn {
                hs.go H2Worker(io, &wctx, rh, ch)
            }
        }
    }
    for {
        left := jobs.Recv(io.NoCancel()) else break
        h2.Request(stream: ls, head: lh, body: lb) := left
        h2c_box.Ref().Done(ls, lh, lb)
    }
    spawn_ch.Free(a)
    jobs.FreeEmpty(a)
    h2c := h2c_box.Take(a)
    h2c.Close(io.NoCancel()) else {
        h2c.Abandon()
    }
}
