// Why: gateways translate fields between HTTP versions and retry memory failures.
// What: check token grammar on both sides of the codec and atomic FieldBlock.Add.
// How: pass the same header bytes through LowerName and CheckRequest, then fail
// each allocation while appending and verify a successful retry.

import std.mem

test "gateway fields validate name separators on input and output" (sys: &System) {
    h := sys.heap.Alloc()
    var out: [4]u8 = [0; 4]
    for v in "()<>@,;:\\\"/[]?={}".AsBytes() {
        nb := [b'x', v, b'y']
        Assert(!LowerName(&nb, "v".AsBytes(), mut out))
        var b := try TestReqBlock(h)
        defer b.Free(h)
        try b.Add(h, &nb, "v".AsBytes(), false, 0)
        TestExpectReqErr(&b, Malformed.NameByte)
    }
    for v in "!#$%&'*+-.^_`|~".AsBytes() {
        nb := [b'x', v, b'y']
        Assert(LowerName(&nb, "v".AsBytes(), mut out))
        var b := try TestReqBlock(h)
        defer b.Free(h)
        try b.Add(h, &nb, "v".AsBytes(), false, 0)
        _ = try CheckRequest(&b)
    }
}

test "gateway fields reject control bytes but allow internal tabs and UTF-8" (sys: &System) {
    h := sys.heap.Alloc()
    var out: [4]u8 = [0; 4]
    for v in 0..128 {
        if v == 9 || v >= 32 && v != 127 {
            continue
        }
        vb := [b'x', Cast[u8](v), b'y']
        Assert(!LowerName("ok".AsBytes(), &vb, mut out))
        var b := try TestReqBlock(h)
        defer b.Free(h)
        try b.Add(h, "ok".AsBytes(), &vb, false, 0)
        TestExpectReqErr(&b, Malformed.ValueByte)
    }
    Assert(LowerName("Ok".AsBytes(), "a\t\u{2603}".AsBytes(), mut out))
}

test "gateway fields require a method token" (sys: &System) {
    h := sys.heap.Alloc()
    for method in ["G T", "GET?", "G\u{00e9}T"] {
        var b := FieldBlock.New(h)
        defer b.Free(h)
        try TestAdd(h, mut b, ":method", method)
        try TestAdd(h, mut b, ":scheme", "https")
        try TestAdd(h, mut b, ":path", "/")
        TestExpectReqErr(&b, Malformed.ValueByte)
    }
}

test "gateway fields retry Add after each allocation failure" (sys: &System) {
    h := sys.heap.Alloc()
    var failures := 0
    for n in 0..10 {
        f := mem.Failing.New(h, n)
        a := f.Alloc()
        var b := FieldBlock.New(a)
        defer b.Free(a)
        name := "x-id".AsBytes()
        value := "a longer value to force buffer growth".AsBytes()
        b.Add(a, name, value, true, 0) else {
            failures += 1
            Assert(b.Len() == 0 && b.Bytes() == 0)
            try b.Add(a, name, value, true, 0)
            Assert(b.Len() == 1 && b.Bytes() == name.Len() + value.Len())
            Assert(b.Text(0).Must().sensitive)
            continue
        }
        if f.Failed() == 0 {
            break
        }
    }
    Assert(failures >= 2)
}
