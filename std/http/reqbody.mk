// Why: large request bodies (multi-megabyte uploads) should stream directly
// from the socket or HTTP/2 / HTTP/3 stream to the server handler without
// buffering the whole body in memory first.
//
// What: H1BodyState, H2BodyState, H3BodyState, NewH1BodyIn, Link.ReadBody,
// Link.BodyReader, and the protocol-specific streaming readers and completion
// checks.
//
// How: when ServerOptions.stream_bodies is true, each protocol attaches its
// per-request streaming state to Link. Link.ReadBody reads incremental pieces
// under request_header pacing while enforcing body_bytes (failing with
// TooLarge without buffering past the limit). Link.BodyReader wraps ReadBody
// in a std.core ReaderPort.

import std.core
import std.http.h3
import std.net
import std.task
import std.time

// H1BodyState tracks incremental HTTP/1.1 request body decoding (Content-Length
// or chunked) for one streaming request.
struct H1BodyState {
    rb: [8192]u8
    s: int
    e: int
    chunked: bool
    left: int
    limit: int
    used: int
    header_limit: int
    ck: Chunk
    done: bool
    too_large: bool
    bad: bool
    failed: bool
}

// H2BodyState tracks incremental HTTP/2 server request body reading.
struct H2BodyState {
    done: bool
    too_large: bool
    bad: bool
    failed: bool
}

// H3BodyState tracks incremental HTTP/3 server request body reading.
struct H3BodyState {
    read: i64
    limit: i64
    done: bool
    too_large: bool
    failed: bool
}

// NewH1BodyIn places one H1BodyState in the request arena, seeded with the
// unread bytes pre that arrived in the same read as the request head.
NewH1BodyIn(
    a: &Arena,
    pre: []u8,
    chunked: bool,
    length: int,
    body_limit: int,
    used: int,
    header_limit: int,
): OutOfMemory!&Mutex[H1BodyState] from a {
    var st := H1BodyState(
        rb: [0; 8192],
        s: 0,
        e: pre.Len(),
        chunked: chunked,
        left: length,
        limit: body_limit,
        used: used,
        header_limit: header_limit,
        ck: Chunk(state: CkSize, size: 0, digits: 0, off: 0, meta: 0),
        done: !chunked && length == 0,
        too_large: false,
        bad: false,
        failed: false,
    )
    if pre.Len() > 0 {
        (mut st.rb[0..pre.Len()]).CopyFrom(pre)
    }
    return &*try a.Put(Mutex[H1BodyState].New(st))
}

// H1DrainBody discards up to max_bytes of unread streaming request body so an
// HTTP/1.1 connection can stay alive after a handler returns early.
H1DrainBody(cell: &Mutex[?net.Conn], b: &Mutex[H1BodyState], io: Io, pace: time.Duration, max_bytes: int) {
    var discard: [4096]u8 = [0; 4096]
    var drained := 0
    for drained < max_bytes {
        n := H1StreamRead(cell, b, io, pace, mut discard[..]) else {
            return
        }
        if n == 0 {
            return
        }
        drained += n
    }
}

// H1TakeoverRest copies any unread pipelined bytes left in b back into dst
// after the handler finishes, returning their count and body outcome flags.
H1FinishBody(b: &Mutex[H1BodyState], io: Io, dst: mut [8192]u8): (rest: int, done: bool, too_large: bool, bad: bool, failed: bool) {
    g := b.Lock(io.NoCancel()) else {
        Panic("http: a streaming body's NoCancel lock was cancelled")
    }
    st := g.Ref()
    rem := st.e - st.s
    if rem > 0 {
        (mut dst[0..rem]).CopyFrom(st.rb[st.s..st.e])
    }
    out := (rest: rem, done: st.done, too_large: st.too_large, bad: st.bad, failed: st.failed)
    g.Unlock()
    return out
}

// ReadCellPaced reads into dst from cell bounded by pace, distinguishing a
// timeout, a scope cancellation, and a peer EOF / transport failure.
ReadCellPaced(cell: &Mutex[?net.Conn], io: Io, pace: time.Duration, dst: mut []u8): Error!int {
    var n := 0
    var expired := false
    scope rs := io.Scope() {
        rs.CancelAfter(pace)
        n = CellRead(cell, io, dst)
        if n == 0 {
            expired = rs.Expired()
        }
    }
    if n > 0 {
        return n
    }
    if expired {
        fail time.TimedOut
    }
    try CancelCheck(io)
    fail ReadError
}

H1StreamRead(cell: &Mutex[?net.Conn], b: &Mutex[H1BodyState], io: Io, pace: time.Duration, dst: mut []u8): Error!int {
    var g := try b.Lock(io)
    defer g.Unlock()
    st := g.Mut()
    if st.done {
        return 0
    }
    if st.too_large {
        fail TooLarge
    }
    if st.bad {
        fail BadRequest(offset: 0)
    }
    if st.failed {
        fail ReadError
    }
    if !st.chunked {
        if st.left <= 0 {
            st.done = true
            return 0
        }
        if st.s < st.e {
            avail := st.e - st.s
            var k := if avail < st.left { avail } else { st.left }
            if dst.Len() < k {
                k = dst.Len()
            }
            (mut dst[0..k]).CopyFrom(st.rb[st.s..st.s + k])
            st.s += k
            st.left -= k
            if st.left == 0 {
                st.done = true
            }
            return k
        }
        top := if st.left < dst.Len() { st.left } else { dst.Len() }
        n := ReadCellPaced(cell, io, pace, mut dst[0..top]) else e {
            st.failed = true
            fail e
        }
        st.left -= n
        if st.left == 0 {
            st.done = true
        }
        return n
    }
    for st.ck.state != CkDone {
        if st.s == st.e {
            st.s = 0
            st.e = 0
            n := ReadCellPaced(cell, io, pace, mut st.rb[0..HeadBuf]) else e {
                st.failed = true
                fail e
            }
            st.e = n
        }
        if st.ck.state == CkData {
            avail := st.e - st.s
            var k := if avail < st.ck.size { avail } else { st.ck.size }
            if dst.Len() < k {
                k = dst.Len()
            }
            (mut dst[0..k]).CopyFrom(st.rb[st.s..st.s + k])
            st.s += k
            st.ck.size -= k
            st.ck.off += k
            if st.ck.size == 0 {
                st.ck.state = CkDataCR
            }
            return k
        }
        consumed := ChunkStep(mut st.ck, st.rb[st.s..st.e], st.limit, st.used, st.header_limit) else e {
            match e {
                TooLarge {
                    st.too_large = true
                    fail TooLarge
                }
                _ {
                    st.bad = true
                    fail e
                }
            }
        }
        st.s += consumed
    }
    st.done = true
    return 0
}

H2StreamBodyRead(t: H2FlushTarget, b: &Mutex[H2BodyState], io: Io, pace: time.Duration, dst: mut []u8): Error!int {
    var g := try b.Lock(io)
    defer g.Unlock()
    st := g.Mut()
    if st.done {
        return 0
    }
    if st.too_large {
        fail TooLarge
    }
    if st.bad {
        fail BadRequest(offset: 0)
    }
    if st.failed {
        fail ReadError
    }
    var n := 0
    var err: ?Error = none
    scope rs := io.Scope() {
        rs.CancelAfter(pace)
        n = t.conn.ReadRequest(io, t.stream, dst) else e {
            canceled := match e {
                Canceled { true }
                _ { false }
            }
            if task.LimitHit(&rs, canceled) {
                err = some(time.TimedOut)
            } else {
                err = some(MapH2Error(e))
            }
            0
        }
    }
    if e := err {
        match e {
            TooLarge { st.too_large = true }
            BadRequest(offset: _) { st.bad = true }
            _ { st.failed = true }
        }
        fail e
    }
    if n == 0 {
        st.done = true
    }
    return n
}

H3StreamBodyRead(ex: &h3.Exchange, b: &Mutex[H3BodyState], io: Io, pace: time.Duration, dst: mut []u8): Error!int {
    var g := try b.Lock(io)
    defer g.Unlock()
    st := g.Mut()
    if st.done {
        return 0
    }
    if st.too_large {
        fail TooLarge
    }
    if st.failed {
        fail ReadError
    }
    rem := st.limit - st.read
    var want := dst.Len()
    if rem >= 0 && i64(want) - 1 > rem {
        want = int(rem) + 1
    }
    if want < 1 {
        want = 1
    }
    var n := 0
    var err: ?Error = none
    scope rs := io.Scope() {
        rs.CancelAfter(pace)
        n = ex.Read(io, mut dst[0..want]) else e {
            canceled := match e {
                Canceled { true }
                _ { false }
            }
            if task.LimitHit(&rs, canceled) {
                err = some(time.TimedOut)
            } else {
                err = some(MapH3Error(e))
            }
            0
        }
    }
    if e := err {
        match e {
            TooLarge {
                st.too_large = true
                ex.StopReading(h3.H3NoError)
            }
            _ { st.failed = true }
        }
        fail e
    }
    if n == 0 {
        st.done = true
        return 0
    }
    if i64(n) > st.limit - st.read {
        st.too_large = true
        ex.StopReading(h3.H3NoError)
        fail TooLarge
    }
    st.read += i64(n)
    return n
}

/// Reads the next chunk of a streaming request body into buf, returning 0 at
/// end of body. Requires ServerOptions.stream_bodies; when stream_bodies is
/// false (the body was already buffered into Request.body), returns 0. Works
/// uniformly across HTTP/1.1 (Content-Length and chunked), HTTP/2, and HTTP/3.
/// Errors: TooLarge when body_bytes is exceeded, BadRequest on malformed
/// framing, time.TimedOut when no byte arrives within request_header, Canceled,
/// ReadError, or net.Error. O(bytes read); allocates nothing.
export Link.ReadBody(&self, io: Io, buf: mut []u8): Error!int {
    if buf.Len() == 0 {
        try CancelCheck(io)
        return 0
    }
    if b := self.h1_body {
        if cell := self.cell {
            return try H1StreamRead(cell, b, io, self.pace, buf)
        }
        fail ReadError
    }
    if b := self.h2_body {
        if t := self.h2 {
            return try H2StreamBodyRead(t, b, io, self.pace, buf)
        }
        fail ReadError
    }
    if b := self.h3_body {
        if ex := self.h3 {
            return try H3StreamBodyRead(ex, b, io, self.pace, buf)
        }
        fail ReadError
    }
    return 0
}

LinkBodyFill(l: &Link, io: Io, dst: mut []u8): ReadError!int {
    return l.ReadBody(io, dst) else {
        fail ReadError
    }
}

const LinkBodyReads = core.ReadPort[Link].New(LinkBodyFill)

/// A buffered Reader over this request's streaming body, using buf as its
/// buffer (pass an empty slice for unbuffered reads). Requires
/// ServerOptions.stream_bodies; otherwise reads 0 (EOF) immediately. Any error
/// from ReadBody becomes ReadError. O(1); allocates nothing.
export Link.BodyReader(&self, io: Io, buf: mut []u8): Reader from self, buf {
    return (&LinkBodyReads).Reader(io, self, buf)
}
