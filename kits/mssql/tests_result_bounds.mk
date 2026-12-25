// Why: a prior statement's count, a missing descriptor or a partial LOB
// must never silently change the result of the next statement.
//
// What: regression tests for PLP, ROW, DONE and DONEINPROC.
//
// How: vary the declared length of the same two chunks and write a count
// immediately before a result with no count of its own.

WriteCount(out: mut List[u8], token: u8, status: u16, rows: u64): OutOfMemory!void {
    try {
        out.Push(token)
        PushU16LE(out, status)
        PushU16LE(out, 0)
        PushU64LE(out, rows)
    }
}

RejectResult(a: &Arena, b: []u8): Error!void {
    var st := SessionState(new_database: "", routed_host: "", ..zero)
    _ = DecodeTokenStream(a, b, DefaultLimits, mut st) else e {
        match e {
            Protocol(..) { return }
            _ { fail e }
        }
    }
    Assert(false)
}

test "TDS-Bound PLP length covers exactly two chunks" (sys: &System) {
    var buf: [23]u8 = [0; 23]
    PutU32LE(mut buf, 8, 1)
    buf[12] = b'a'
    PutU32LE(mut buf, 13, 2)
    buf[17] = b'b'
    buf[18] = b'c'
    totals: [7]u64 = [3, 0xFFFF_FFFF_FFFF_FFFE, 0, 2, 4, 67_108_865, 0xFFFF_FFFF_FFFF_FFFD]
    for n in totals {
        PutU64LE(mut buf, 0, n)
        var r := TokReader(data: &buf, pos: 0, feed: none)
        ok := n == 3 || n == 0xFFFF_FFFF_FFFF_FFFE
        got := DecodePlp(mut r, sys.arena, DefaultLimits) else e {
            match e {
                Protocol(..) { Assert(!ok) }
                _ { fail e }
            }
            continue
        }
        b := got else {
            Assert(false)
            return
        }
        Assert(ok && b.Len() == 3 && b[0] == b'a' && b[2] == b'c')
    }
}

test "TDS-Bound a count before metadata belongs only to the prior statement" (sys: &System) {
    var out := List[u8].New(sys.arena)
    try {
        WriteCount(mut out, TokDoneInProc, DoneMore | DoneCount, 17)
        out.Extend(b"\x81\x01\x00\x00\x00\x00\x00\x00\x00\x38\x00")
        WriteCount(mut out, TokDoneProc, 0, 0)
    }
    var st := SessionState(new_database: "", routed_host: "", ..zero)
    dec := try DecodeTokenStream(sys.arena, out.Items(), DefaultLimits, mut st)
    Assert(dec.rows_affected == 17 && dec.results.Len() == 1)
    Assert(dec.results[0].rows_affected == 0)
}

test "TDS-Bound row requires metadata" (sys: &System) {
    try RejectResult(sys.arena, b"\xd1\xfd\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00")
}

test "TDS-Bound counts stay in the signed range" (sys: &System) {
    var out := List[u8].New(sys.arena)
    try {
        WriteCount(mut out, TokDoneInProc, DoneMore | DoneCount, 0x7FFF_FFFF_FFFF_FFFF)
        WriteCount(mut out, TokDoneProc, DoneCount, 1)
        RejectResult(sys.arena, out.Items())
    }
}

test "TDS-Bound unsigned count is checked only when present" (sys: &System) {
    var out := List[u8].New(sys.arena)
    try WriteCount(mut out, TokDone, DoneCount, 0x8000_0000_0000_0000)
    try RejectResult(sys.arena, out.Items())
    out.Clear()
    try WriteCount(mut out, TokDoneInProc, DoneMore | DoneCount, 0x7FFF_FFFF_FFFF_FFFF)
    try WriteCount(mut out, TokDoneProc, 0, 0xFFFF_FFFF_FFFF_FFFF)
    var st := SessionState(new_database: "", routed_host: "", ..zero)
    dec := try DecodeTokenStream(sys.arena, out.Items(), DefaultLimits, mut st)
    Assert(dec.rows_affected == 0x7FFF_FFFF_FFFF_FFFF)
}

test "TDS-Bound PLP truncation, null, empty and following field" (sys: &System) {
    var buf: [24]u8 = [0; 24]
    PutU64LE(mut buf, 0, 7)
    PutU32LE(mut buf, 8, 7)
    buf[23] = 19
    for end in 0..23 {
        var r := TokReader(data: buf[..end], pos: 0, feed: none)
        _ = DecodePlp(mut r, sys.arena, DefaultLimits) else e {
            match e {
                Protocol(..) { continue }
                _ { fail e }
            }
        }
        Assert(false)
    }
    var full := TokReader(data: &buf, pos: 0, feed: none)
    Assert((try DecodePlp(mut full, sys.arena, DefaultLimits)).Must().Len() == 7)
    Assert(try full.ReadU8() == 19)
    PutU64LE(mut buf, 0, 0xFFFF_FFFF_FFFF_FFFF)
    var absent := TokReader(data: &buf, pos: 0, feed: none)
    Assert((try DecodePlp(mut absent, sys.arena, DefaultLimits)).IsNone())
    Assert(try absent.ReadU32LE() == 7)
    PutU64LE(mut buf, 0, 0)
    PutU32LE(mut buf, 8, 0)
    var empty := TokReader(data: &buf, pos: 0, feed: none)
    Assert((try DecodePlp(mut empty, sys.arena, DefaultLimits)).Must().Len() == 0)
    Assert(empty.pos == 12)
}
