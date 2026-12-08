// Why: multi-carrier HTTP/edge servers rely on SO_REUSEPORT listener sharing,
// vectored writes across partial socket writes, and zero-copy SendFile.
//
// What: unit and integration tests for ListenOptions.reuse_port,
// Stream.WriteVectored / Conn.WriteVectored (empty slices, > 64 slices, large
// partial writes, boxed Conn), and Stream.SendFile / Conn.SendFile
// (offset/len/EOF clamping, preserved file cursor, boxed Conn).
//
// How: loopback TCP streams, boxed Tally transports, and temporary files via
// std.fs.

import std.core
import std.fs
import std.raw
import std.time

// ---------------------------------------------------------------------------
// Helpers.

TrBytesEq(a: []u8, b: []u8): bool {
    return a.Len() == b.Len() && core.BytesEqual(a, 0, b)
}

TrReadExact(io: Io, s: &Stream, dst: mut []u8): Error!void {
    var got := 0
    for got < dst.Len() {
        n := try s.Read(io, mut dst[got..])
        Assert(n > 0)
        got += n
    }
}

TrPatternByte(i: int): u8 {
    return Trunc[u8](((i * 73) ^ (i >> 3) + 19) & 0xFF)
}

// ---------------------------------------------------------------------------
// 1. ListenOptions.reuse_port.

TrReuseAcceptLoop(io: Io, l: &Listener, cnt: &raw.Atomic[int]) {
    for {
        st := l.Accept(io) else {
            return
        }
        _ = cnt.Add(1)
        st.WriteAll(io, "ok".AsBytes()) else {}
        st.Close()
    }
}

test "ListenOptions.reuse_port binds and accepts on native TCP (and shares port on Linux/macOS)" (sys: &System) {
    io := sys.io
    var o := DefaultListenOptions
    o.reuse_port = true
    l1 := try ListenWith(io, "127.0.0.1:0", o)
    defer l1.Close()
    addr := try sys.arena.Fmt("127.0.0.1:{p}", (p: l1.Port()))

    if Target.os == core.Os.Linux || Target.os == core.Os.Macos {
        l2 := try ListenWith(io, addr, o)
        defer l2.Close()
        // A listener without reuse_port on the same port must fail with AddrInUse.
        var o_no := DefaultListenOptions
        o_no.reuse_port = false
        match ListenWith(io, addr, o_no) {
            err(AddrInUse) {}
            ok(lx) {
                lx.Close()
                Assert(false)
            }
            err(_) { Assert(false) }
        }
        c1 := raw.Atomic[int].New(0)
        c2 := raw.Atomic[int].New(0)
        scope s := io.Scope() {
            s.go TrReuseAcceptLoop(io, &l1, &c1)
            s.go TrReuseAcceptLoop(io, &l2, &c2)
            for _ in 0..16 {
                cli := try Dial(io, addr)
                defer cli.Close()
                var got: [2]u8 = [0; 2]
                try TrReadExact(io, &cli, mut got[..])
                Assert(got[0] == b'o' && got[1] == b'k')
            }
            s.Cancel()
        }
        Assert(c1.Load() + c2.Load() == 16)
    } else {
        // Windows has no kernel SO_REUSEPORT: single bind works and a second
        // bind on the same port answers AddrInUse.
        match ListenWith(io, addr, o) {
            err(AddrInUse) {}
            ok(lx) {
                lx.Close()
                Assert(false)
            }
            err(_) { Assert(false) }
        }
        c1 := raw.Atomic[int].New(0)
        scope s := io.Scope() {
            s.go TrReuseAcceptLoop(io, &l1, &c1)
            cli := try Dial(io, addr)
            defer cli.Close()
            var got: [2]u8 = [0; 2]
            try TrReadExact(io, &cli, mut got[..])
            Assert(got[0] == b'o' && got[1] == b'k')
            s.Cancel()
        }
        Assert(c1.Load() == 1)
    }
}

// ---------------------------------------------------------------------------
// 2. WriteVectored (live TCP partial writes, > 64 bufs, boxed Conn).

TrAcceptWriteVectored(io: Io, l: &Listener, bufs: [][]u8, use_conn: bool, wrote: &raw.Atomic[int]) {
    st := l.Accept(io) else {
        return
    }
    if use_conn {
        c := st.Conn()
        defer c.Abandon()
        n := c.WriteVectored(io, bufs) else {
            return
        }
        wrote.Store(n)
    } else {
        defer st.Close()
        n := st.WriteVectored(io, bufs) else {
            return
        }
        wrote.Store(n)
    }
}

TrRunWriteVectoredSuite(io: Io, a: &Arena, use_conn: bool) {
    l := Listen(io, "127.0.0.1:0").Must()
    defer l.Close()
    addr := a.Fmt("127.0.0.1:{p}", (p: l.Port())).Must()

    // Case A: interspersed empty slices + small slices.
    parts: [7][]u8 = [
        "".AsBytes(),
        "hello".AsBytes(),
        "".AsBytes(),
        " ".AsBytes(),
        "vectored".AsBytes(),
        "!".AsBytes(),
        "".AsBytes(),
    ]
    wrote := raw.Atomic[int].New(-1)
    scope s := io.Scope() {
        s.go TrAcceptWriteVectored(io, &l, parts[..], use_conn, &wrote)
        cli := Dial(io, addr).Must()
        defer cli.Close()
        var got: [15]u8 = [0; 15]
        TrReadExact(io, &cli, mut got[..]).Must()
        Assert(TrBytesEq(got[..], "hello vectored!".AsBytes()))
    }
    Assert(wrote.Load() == 15)

    // Case B: > 64 buffers (96 slices of 16 bytes = 1536 bytes).
    var big_src: [1536]u8 = [0; 1536]
    for i in 0..1536 {
        big_src[i] = TrPatternByte(i)
    }
    var many: [96][]u8 = ["".AsBytes(); 96]
    for i in 0..96 {
        many[i] = big_src[i * 16..(i + 1) * 16]
    }
    wrote2 := raw.Atomic[int].New(-1)
    scope s2 := io.Scope() {
        s2.go TrAcceptWriteVectored(io, &l, many[..], use_conn, &wrote2)
        cli := Dial(io, addr).Must()
        defer cli.Close()
        var got: [1536]u8 = [0; 1536]
        TrReadExact(io, &cli, mut got[..]).Must()
        Assert(TrBytesEq(got[..], big_src[..]))
    }
    Assert(wrote2.Load() == 1536)

    // Case C: large 512 KiB vectored write across 16 x 32 KiB slices (exercises
    // partial OS writes and buffer advancement).
    var slab := List[u8].WithCapacity(a, 512 * 1024).Must()
    for i in 0..512 * 1024 {
        slab.Push(TrPatternByte(i + 101)).Must()
    }
    full := slab.Done()
    var slices: [16][]u8 = ["".AsBytes(); 16]
    for i in 0..16 {
        slices[i] = full[i * 32768..(i + 1) * 32768]
    }
    wrote3 := raw.Atomic[int].New(-1)
    scope s3 := io.Scope() {
        s3.go TrAcceptWriteVectored(io, &l, slices[..], use_conn, &wrote3)
        cli := Dial(io, addr).Must()
        defer cli.Close()
        var rx := List[u8].WithCapacity(a, 512 * 1024).Must()
        for _ in 0..512 * 1024 {
            rx.Push(0).Must()
        }
        var rx_s := rx.Done()
        TrReadExact(io, &cli, mut rx_s[..]).Must()
        Assert(TrBytesEq(rx_s[..], full[..]))
    }
    Assert(wrote3.Load() == 512 * 1024)
}

test "Stream.WriteVectored and Conn.WriteVectored preserve exact bytes across empty, >64 and partial writes" (sys: &System) {
    TrRunWriteVectoredSuite(sys.io, sys.arena, false)
    TrRunWriteVectoredSuite(sys.io, sys.arena, true)

    // Empty slice vector returns 0 without error.
    l := try Listen(sys.io, "127.0.0.1:0")
    defer l.Close()
    addr := try sys.arena.Fmt("127.0.0.1:{p}", (p: l.Port()))
    empty_vecs: [2][]u8 = ["".AsBytes(), "".AsBytes()]
    wrote := raw.Atomic[int].New(-1)
    scope s := sys.io.Scope() {
        s.go TrAcceptWriteVectored(sys.io, &l, empty_vecs[..], false, &wrote)
        cli := try Dial(sys.io, addr)
        cli.Close()
    }
    Assert(wrote.Load() == 0)

    // Boxed Transport Conn.WriteVectored sums every non-empty slice cleanly.
    overlaps := raw.Atomic[u32].New(0)
    t := NewTally(&overlaps)
    c := NewConn(sys.heap, t) else e {
        t.Abandon()
        fail e
    }
    onerr c.Abandon()
    v: [4][]u8 = ["ab".AsBytes(), "".AsBytes(), "cdef".AsBytes(), "ghi".AsBytes()]
    Assert(try c.WriteVectored(sys.io, v[..]) == 9)
    Assert(try TallyTotal(&c, sys.io) == 9)
    Assert(overlaps.Load() == 0)
    try c.Close(sys.io)
}

// ---------------------------------------------------------------------------
// 3. SendFile (live Linux sendfile(2) / Windows & macOS fallback, boxed Conn).

TrDialAndVerify(io: Io, addr: str, want: []u8, ok: &raw.Atomic[int]) {
    cli := Dial(io, addr) else {
        return
    }
    defer cli.Close()
    var got := 0
    var buf: [8192]u8 = [0; 8192]
    for got < want.Len() {
        rem := want.Len() - got
        ask := if rem > 8192 { 8192 } else { rem }
        n := cli.Read(io, mut buf[0..ask]) else {
            return
        }
        if n <= 0 || !TrBytesEq(buf[0..n], want[got..got + n]) {
            return
        }
        got += n
    }
    ok.Store(1)
}

TrDoSendFile(io: Io, l: &Listener, f: &fs.File, off: i64, len: i64, use_conn: bool): i64 {
    st := l.Accept(io).Must()
    if use_conn {
        c := st.Conn()
        defer c.Abandon()
        return c.SendFile(io, f, off, len).Must()
    }
    defer st.Close()
    return st.SendFile(io, f, off, len).Must()
}

const TrSendFileBytes: int = 131072
const TrSendFileTailOff: int = 120000
const TrSendFileTailWant: int = 11072

TrRunSendFileSuite(io: Io, a: &Arena, path: str, use_conn: bool) {
    var data := List[u8].WithCapacity(a, TrSendFileBytes).Must()
    for i in 0..TrSendFileBytes {
        data.Push(TrPatternByte(i + 7)).Must()
    }
    raw_data := data.Done()
    var wf := fs.Create(io, path).Must()
    wf.WriteAll(io, raw_data[..]).Must()
    wf.Close(io).Must()

    var rf := fs.Open(io, path).Must()
    defer rf.Abandon()

    // Move file cursor to offset 7 and verify SendFile leaves cursor untouched.
    Assert(rf.Seek(io, 7, fs.Whence.Start).Must() == 7)

    l := Listen(io, "127.0.0.1:0").Must()
    defer l.Close()
    addr := a.Fmt("127.0.0.1:{p}", (p: l.Port())).Must()

    // Case A: middle slice [1000 .. 1000 + 90000).
    ok1 := raw.Atomic[int].New(0)
    var sent1: i64 = -1
    scope s1 := io.Scope() {
        s1.go TrDialAndVerify(io, addr, raw_data[1000..91000], &ok1)
        sent1 = TrDoSendFile(io, &l, &rf, 1000, 90000, use_conn)
    }
    Assert(sent1 == 90000)
    Assert(ok1.Load() == 1)
    // Cursor stayed at 7.
    Assert(rf.Seek(io, 0, fs.Whence.Current).Must() == 7)

    // Case B: len past EOF clamps cleanly to remaining bytes.
    ok2 := raw.Atomic[int].New(0)
    var sent2: i64 = -1
    scope s2 := io.Scope() {
        s2.go TrDialAndVerify(io, addr, raw_data[TrSendFileTailOff..TrSendFileBytes], &ok2)
        sent2 = TrDoSendFile(io, &l, &rf, i64(TrSendFileTailOff), 50000, use_conn)
    }
    Assert(sent2 == i64(TrSendFileTailWant))
    Assert(ok2.Load() == 1)

    // Case C: len == 0 sends 0 bytes cleanly.
    ok3 := raw.Atomic[int].New(0)
    var sent3: i64 = -1
    scope s3 := io.Scope() {
        s3.go TrDialAndVerify(io, addr, "".AsBytes(), &ok3)
        sent3 = TrDoSendFile(io, &l, &rf, 0, 0, use_conn)
    }
    Assert(sent3 == 0)
    Assert(ok3.Load() == 1)
}

test "Stream.SendFile and Conn.SendFile preserve exact bytes, EOF clamping and file cursor" (sys: &System) {
    tmp := try fs.TempDir(sys.arena, sys.io)
    var rnd: [8]u8 = [0; 8]
    try sys.io.Random(mut rnd[..])
    var tag: u64 = 0
    for b in rnd {
        tag = (tag << 8) | u64(b)
    }
    p1 := try sys.arena.Fmt("{d}/mk_sendfile_stream_{t}.bin", (d: tmp, t: tag))
    p2 := try sys.arena.Fmt("{d}/mk_sendfile_conn_{t}.bin", (d: tmp, t: tag))
    defer fs.Remove(sys.io, p1) else {}
    defer fs.Remove(sys.io, p2) else {}
    TrRunSendFileSuite(sys.io, sys.arena, p1, false)
    TrRunSendFileSuite(sys.io, sys.arena, p2, true)

    // Boxed Transport Conn.SendFile transfers via IoRead -> WriteAll cleanly.
    rf := try fs.Open(sys.io, p1)
    defer rf.Abandon()
    overlaps := raw.Atomic[u32].New(0)
    t := NewTally(&overlaps)
    c := NewConn(sys.heap, t) else e {
        t.Abandon()
        fail e
    }
    onerr c.Abandon()
    Assert(try c.SendFile(sys.io, &rf, 500, 40000) == 40000)
    Assert(try TallyTotal(&c, sys.io) == 40000)
    Assert(overlaps.Load() == 0)
    try c.Close(sys.io)
}

TrWriteLargeTempFile(io: Io, path: str, total: int): fs.Error!void {
    var wf := try fs.Create(io, path)
    onerr wf.Abandon()
    var blk: [65536]u8 = [0xA5; 65536]
    var left := total
    for left > 0 {
        n := if left > 65536 { 65536 } else { left }
        try wf.WriteAll(io, blk[0..n])
        left -= n
    }
    try wf.Close(io)
}

TrDialReadAndReset(io: Io, addr: str, read_bytes: int, done: &raw.Atomic[int]) {
    s := Dial(io, addr) else {
        done.Store(2)
        return
    }
    var buf: [16384]u8 = [0; 16384]
    var got := 0
    for got < read_bytes {
        n := s.Read(io, mut buf[..]) else { break }
        if n == 0 {
            break
        }
        got += n
    }
    // Closing with unread data in the receive queue triggers peer reset/EPIPE.
    s.Close()
    done.Store(1)
}

test "Stream.SendFile reports error instead of partial success on peer reset or cancel" (sys: &System) {
    io := sys.io
    tmp := try fs.TempDir(sys.arena, io)
    var rnd: [8]u8 = [0; 8]
    try io.Random(mut rnd[..])
    var tag: u64 = 0
    for b in rnd {
        tag = (tag << 8) | u64(b)
    }
    path := try sys.arena.Fmt("{d}/mk_sendfile_err_{t}.bin", (d: tmp, t: tag))
    defer fs.Remove(io, path) else {}
    // 16 MiB exceeds both the 2 MiB sendfile chunk size and loopback socket buffers.
    total := 16 * 1024 * 1024
    try TrWriteLargeTempFile(io, path, total)
    rf := try fs.Open(io, path)
    defer rf.Abandon()

    l := try Listen(io, "127.0.0.1:0")
    defer l.Close()
    addr := try sys.arena.Fmt("127.0.0.1:{p}", (p: l.Port()))

    // Case 1: peer reads 64 KiB (guaranteeing sent > 0) then closes mid-transfer.
    peer_done := raw.Atomic[int].New(0)
    var saw_err := false
    var got_ok: i64 = -1
    scope s1 := io.Scope() {
        s1.go TrDialReadAndReset(io, addr, 65536, &peer_done)
        srv := try l.Accept(io)
        defer srv.Close()
        got_ok = srv.SendFile(io, &rf, 0, i64(total)) else {
            saw_err = true
            -1
        }
    }
    Assert(peer_done.Load() == 1)
    Assert(saw_err && got_ok < 0)
}

TrDialAndStall(io: Io, addr: str, connected: &raw.Atomic[int], release: &raw.Atomic[int]) {
    s := Dial(io, addr) else {
        connected.Store(2)
        return
    }
    defer s.Close()
    connected.Store(1)
    for release.Load() == 0 {
        io.Sleep(time.Millis(5)) else { break }
    }
}

TrSendFileTask(io: Io, l: &Listener, path: str, total: i64, out_err: &raw.Atomic[int]) {
    rf := fs.Open(io, path) else {
        out_err.Store(5)
        return
    }
    defer rf.Abandon()
    srv := l.Accept(io) else {
        out_err.Store(2)
        return
    }
    defer srv.Close()
    _ = srv.SendFile(io, &rf, 0, total) else e {
        match e {
            Canceled { out_err.Store(1) }
            _ { out_err.Store(3) }
        }
        return
    }
    out_err.Store(4)
}

test "Stream.SendFile on a stalled peer cancels cleanly and does not starve pool jobs" (sys: &System) {
    io := sys.io
    tmp := try fs.TempDir(sys.arena, io)
    var rnd: [8]u8 = [0; 8]
    try io.Random(mut rnd[..])
    var tag: u64 = 0
    for b in rnd {
        tag = (tag << 8) | u64(b)
    }
    path := try sys.arena.Fmt("{d}/mk_sendfile_stall_{t}.bin", (d: tmp, t: tag))
    defer fs.Remove(io, path) else {}
    total := 16 * 1024 * 1024
    try TrWriteLargeTempFile(io, path, total)

    l := try Listen(io, "127.0.0.1:0")
    defer l.Close()
    addr := try sys.arena.Fmt("127.0.0.1:{p}", (p: l.Port()))

    connected := raw.Atomic[int].New(0)
    release := raw.Atomic[int].New(0)
    send_res := raw.Atomic[int].New(0)
    scope outer := io.Scope() {
        outer.go TrDialAndStall(io, addr, &connected, &release)
        scope sf := io.Scope() {
            sf.go TrSendFileTask(io, &l, path, i64(total), &send_res)
            for connected.Load() == 0 {
                try io.Sleep(time.Millis(2))
            }
            Assert(connected.Load() == 1)
            // Wait briefly for SendFile to fill socket buffers and block.
            try io.Sleep(time.Millis(50))
            // A regular blocking-pool job (fs.Stat) must not starve behind the stalled SendFile.
            var stat_ok := false
            scope probe := io.Scope() {
                probe.CancelAfter(time.Seconds(2))
                match fs.Stat(io, path) {
                    ok(st) {
                        stat_ok = st.size == i64(total)
                    }
                    err(_) {}
                }
            }
            Assert(stat_ok)
            sf.Cancel()
        }
        release.Store(1)
    }
    // Cancelling the stalled SendFile must report Canceled (not Ok(partial)).
    Assert(send_res.Load() == 1)
}
