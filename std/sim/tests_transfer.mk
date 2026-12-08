// Why: std.net's ListenOptions.reuse_port, WriteVectored and SendFile must
// exercise the real code paths deterministically under std.sim with full
// parity against live OS sockets.
//
// What: simulated network tests for reuse_port listener sharing, Stream and
// Conn WriteVectored (including > 64 slices and empty slices), and Stream and
// Conn SendFile (offset, length, EOF clamping).
//
// How: runs real std.net and std.fs calls inside deterministic Sim worlds.

import std.core
import std.fs
import std.net
import std.raw

SimTrBytesEq(a: []u8, b: []u8): bool {
    return a.Len() == b.Len() && core.BytesEqual(a, 0, b)
}

SimTrReadExact(io: Io, s: &net.Stream, dst: mut []u8): net.Error!void {
    var got := 0
    for got < dst.Len() {
        n := try s.Read(io, mut dst[got..])
        Assert(n > 0)
        got += n
    }
}

SimTrPattern(i: int): u8 {
    return Trunc[u8](((i * 73) ^ (i >> 3) + 19) & 0xFF)
}

SimTrReuseAccept(io: Io, l: &net.Listener, cnt: &raw.Atomic[int]) {
    for {
        st := l.Accept(io) else {
            return
        }
        _ = cnt.Add(1)
        st.WriteAll(io, "ok".AsBytes()) else {}
        st.Close()
    }
}

SimTrReuseBody(io: Io, h: &Heap) {
    _ = h
    var o := net.DefaultListenOptions
    o.reuse_port = true
    l1 := net.ListenWith(io, "127.0.0.1:8123", o).Must()
    defer l1.Close()
    l2 := net.ListenWith(io, "127.0.0.1:8123", o).Must()
    defer l2.Close()

    var o_no := net.DefaultListenOptions
    o_no.reuse_port = false
    match net.ListenWith(io, "127.0.0.1:8123", o_no) {
        err(net.AddrInUse) {}
        ok(lx) {
            lx.Close()
            Assert(false)
        }
        err(_) { Assert(false) }
    }

    c1 := raw.Atomic[int].New(0)
    c2 := raw.Atomic[int].New(0)
    scope s := io.Scope() {
        s.go SimTrReuseAccept(io, &l1, &c1)
        s.go SimTrReuseAccept(io, &l2, &c2)
        for _ in 0..24 {
            cli := net.Dial(io, "127.0.0.1:8123").Must()
            var got: [2]u8 = [0; 2]
            SimTrReadExact(io, &cli, mut got[..]).Must()
            Assert(got[0] == b'o' && got[1] == b'k')
            cli.Close()
        }
        s.Cancel()
    }
    Assert(c1.Load() + c2.Load() == 24)
    Assert(c1.Load() > 0 && c2.Load() > 0)
}

test "ListenOptions.reuse_port distributes connections across shared listeners under std.sim" (sys: &System) {
    var w := try Sim.New(sys.arena, 42)
    defer w.Free()
    SimTrReuseBody(w.Io(), sys.heap)
}

SimTrAcceptWriteV(io: Io, l: &net.Listener, bufs: [][]u8, use_conn: bool, wrote: &raw.Atomic[int]) {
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

SimTrWriteVSuite(io: Io, a: &Arena, use_conn: bool) {
    l := net.Listen(io, "127.0.0.1:0").Must()
    defer l.Close()
    addr := a.Fmt("127.0.0.1:{p}", (p: l.Port())).Must()

    parts: [5][]u8 = ["".AsBytes(), "hello".AsBytes(), " ".AsBytes(), "sim-vec".AsBytes(), "".AsBytes()]
    wrote := raw.Atomic[int].New(-1)
    scope s := io.Scope() {
        s.go SimTrAcceptWriteV(io, &l, parts[..], use_conn, &wrote)
        cli := net.Dial(io, addr).Must()
        defer cli.Close()
        var got: [13]u8 = [0; 13]
        SimTrReadExact(io, &cli, mut got[..]).Must()
        Assert(SimTrBytesEq(got[..], "hello sim-vec".AsBytes()))
    }
    Assert(wrote.Load() == 13)

    var src: [1536]u8 = [0; 1536]
    for i in 0..1536 {
        src[i] = SimTrPattern(i)
    }
    var many: [96][]u8 = ["".AsBytes(); 96]
    for i in 0..96 {
        many[i] = src[i * 16..(i + 1) * 16]
    }
    wrote2 := raw.Atomic[int].New(-1)
    scope s2 := io.Scope() {
        s2.go SimTrAcceptWriteV(io, &l, many[..], use_conn, &wrote2)
        cli := net.Dial(io, addr).Must()
        defer cli.Close()
        var got: [1536]u8 = [0; 1536]
        SimTrReadExact(io, &cli, mut got[..]).Must()
        Assert(SimTrBytesEq(got[..], src[..]))
    }
    Assert(wrote2.Load() == 1536)
}

SimTrWriteVBody(io: Io, h: &Heap) {
    var ar := Arena.New(h).Must()
    defer ar.Free()
    SimTrWriteVSuite(io, &ar, false)
    SimTrWriteVSuite(io, &ar, true)
}

test "Stream.WriteVectored and Conn.WriteVectored match under std.sim" (sys: &System) {
    var w := try Sim.New(sys.arena, 108)
    defer w.Free()
    SimTrWriteVBody(w.Io(), sys.heap)
}

SimTrDialVerify(io: Io, addr: str, want: []u8, ok: &raw.Atomic[int]) {
    cli := net.Dial(io, addr) else {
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
        if n <= 0 || !SimTrBytesEq(buf[0..n], want[got..got + n]) {
            return
        }
        got += n
    }
    ok.Store(1)
}

SimTrDoSendFile(io: Io, l: &net.Listener, f: &fs.File, off: i64, len: i64, use_conn: bool): i64 {
    st := l.Accept(io).Must()
    if use_conn {
        c := st.Conn()
        defer c.Abandon()
        return c.SendFile(io, f, off, len).Must()
    }
    defer st.Close()
    return st.SendFile(io, f, off, len).Must()
}

const SimSfTotal: int = 80000
const SimSfTailOff: int = 75000
const SimSfTailWant: int = 5000

SimTrSendFileSuite(io: Io, a: &Arena, path: str, use_conn: bool) {
    var data := List[u8].WithCapacity(a, SimSfTotal).Must()
    for i in 0..SimSfTotal {
        data.Push(SimTrPattern(i + 5)).Must()
    }
    raw_data := data.Done()
    var wf := fs.Create(io, path).Must()
    wf.WriteAll(io, raw_data[..]).Must()
    wf.Close(io).Must()

    rf := fs.Open(io, path).Must()
    defer rf.Abandon()

    l := net.Listen(io, "127.0.0.1:0").Must()
    defer l.Close()
    addr := a.Fmt("127.0.0.1:{p}", (p: l.Port())).Must()

    ok1 := raw.Atomic[int].New(0)
    var sent1: i64 = -1
    scope s1 := io.Scope() {
        s1.go SimTrDialVerify(io, addr, raw_data[1000..51000], &ok1)
        sent1 = SimTrDoSendFile(io, &l, &rf, 1000, 50000, use_conn)
    }
    Assert(sent1 == 50000)
    Assert(ok1.Load() == 1)

    ok2 := raw.Atomic[int].New(0)
    var sent2: i64 = -1
    scope s2 := io.Scope() {
        s2.go SimTrDialVerify(io, addr, raw_data[SimSfTailOff..SimSfTotal], &ok2)
        sent2 = SimTrDoSendFile(io, &l, &rf, i64(SimSfTailOff), 20000, use_conn)
    }
    Assert(sent2 == i64(SimSfTailWant))
    Assert(ok2.Load() == 1)
}

SimTrSendFileBody(io: Io, h: &Heap) {
    var ar := Arena.New(h).Must()
    defer ar.Free()
    SimTrSendFileSuite(io, &ar, "sim_sf_stream.bin", false)
    SimTrSendFileSuite(io, &ar, "sim_sf_conn.bin", true)
}

test "Stream.SendFile and Conn.SendFile match under std.sim" (sys: &System) {
    var w := try Sim.New(sys.arena, 209)
    defer w.Free()
    SimTrSendFileBody(w.Io(), sys.heap)
}
