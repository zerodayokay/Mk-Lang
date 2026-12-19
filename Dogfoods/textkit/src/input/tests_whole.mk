// Why: a limit on a command's input should not become a minimum memory cost.
// What: check ReadWhole with a small input and with a refused allocation.
// How: wrap the arena's chunk source and check both its peak and its cleanup.

import std.mem

test "whole input retains the bytes read even under a large limit" (sys: &System) {
    c := mem.Counting.New(sys.heap.Alloc())
    var a := try Arena.NewIn(c.Alloc())
    defer a.Free()
    initial := c.Bytes()
    var r := Reader.Of(b"elm\n")
    got := try ReadWhole(&a, mut r, WholeLimit)
    Assert(got.Len() == 4 && got[0] == b'e' && got[3] == b'\n')
    try sys.Print(
        "initial {initial}, retained {bytes}, peak {peak}\n",
        (initial, bytes: c.Bytes(), peak: c.Peak()),
    )
    Assert(c.Bytes() == initial && c.Peak() == initial)
}

// Refusal may happen before the first fill, while growing scratch storage,
// or only when the exact result is allocated. Retry from a fresh source.
WholeAttempt(f: &mem.Failing, data: []u8): OutOfMemory!void {
    var a := try Arena.NewIn(f.Alloc())
    defer a.Free()
    var r := Reader.Of(data)
    result := ReadWhole(&a, mut r, data.Len()) else e {
        match e {
            OutOfMemory { fail OutOfMemory }
            _ { Panic("unexpected ReadWhole failure") }
        }
    }
    Assert(result.Len() == data.Len())
    for i in 0..result.Len() {
        Assert(result[i] == data[i])
    }
}

test "whole input recovers after every refused request" (sys: &System) {
    data := try sys.arena.BytesUninit(70001)
    for i in 0..data.Len() {
        data[i] = Trunc[u8](i)
    }
    c := mem.Counting.New(sys.heap.Alloc())
    probe := mem.Failing.New(c.Alloc(), -1)
    try WholeAttempt(&probe, data[..])
    Assert(probe.Requests() > 2 && c.Live() == 0 && c.Bytes() == 0)
    try sys.Print("requests {n}, peak {peak}\n", (n: probe.Requests(), peak: c.Peak()))
    for at in 0..probe.Requests() {
        failer := mem.Failing.New(c.Alloc(), at)
        WholeAttempt(&failer, data[..]) else {
            Assert(failer.Failed() == 1 && c.Live() == 0 && c.Bytes() == 0)
            try WholeAttempt(&failer, data[..])
            Assert(c.Live() == 0 && c.Bytes() == 0)
            continue
        }
        Panic("refusal was lost")
    }
}

test "whole input reports excess without retaining a result" (sys: &System) {
    data := try sys.arena.Slice[u8](17001)
    data[17000] = b'z'
    c := mem.Counting.New(sys.heap.Alloc())
    var a := try Arena.NewIn(c.Alloc())
    defer a.Free()
    initial := c.Bytes()
    for _ in 0..16 {
        var r := Reader.Of(data[..])
        _ = ReadWhole(&a, mut r, 16999) else e {
            match e {
                TooLarge(limit) { Assert(limit == 16999) }
                _ { Panic("wrong limit error") }
            }
            Assert(c.Bytes() == initial && c.Live() == 1)
            suffix := try ReadWhole(&a, mut r, 1)
            Assert(suffix.Len() == 1 && suffix[0] == b'z')
            continue
        }
        Panic("missed excess byte")
    }
}

test "whole input accepts the largest limit without adding a probe byte to it" (sys: &System) {
    limit := 9223372036854775807
    var text := Reader.Of(b"elm")
    Assert(try ReadText(sys.arena, mut text, limit) == "elm")
    var data: [2049]u8 = [255; 2049]
    var raw := Reader.Of(data[..])
    got := try ReadWhole(sys.arena, mut raw, limit)
    Assert(got.Len() == data.Len() && got[2048] == 255)
}
