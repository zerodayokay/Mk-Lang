// Why: parsing and formatting can agree on the same wrong layout or byte
// order, and a short output slice must never receive a partial value.
//
// What: UUID values, parsing, output buffers, map keys, Format and Random tests.
//
// How: compare known text and byte vectors, change one position at a time,
// guard output with sentinels and make an unbuffered writer refuse a write. Many
// draws of Random show which bits are fixed.

import std.core

const Grouped = "00112233-4455-6677-8899-aabbccddeeff"
const Compact = "00112233445566778899AABBCCDDEEFF"
const Example = Parse(Grouped).Must()
const Octets: [16]u8 = [
    0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77,
    0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF,
]

test "UUID has 16 independent network-order bytes and a present nil value" {
    Assert(SizeOf[Uuid]() == 16 && AlignOf[Uuid]() == 1)
    Assert(TextLen == 36)
    var source := Octets
    id := FromBytes(source)
    source[0] = 1
    Assert(id.Eq(&Example))
    var copy := id.Bytes()
    for i in 0..16 {
        Assert(copy[i] == Octets[i])
    }
    copy[1] = 0
    Assert(id.Bytes()[1] == 0x11)
    present: ?Uuid = some(Parse("00000000-0000-0000-0000-000000000000").Must())
    absent: ?Uuid = none
    Assert(absent.IsNone() && present.IsSome())
    Assert(present.Must().IsNil() && present.Must().Eq(&Zero[Uuid]()))
    for i in 0..16 {
        var bytes: [16]u8 = Zero()
        bytes[i] = 1
        Assert(!FromBytes(bytes).IsNil())
    }
}

test "UUID parsers report the selected width and reject implicit alternative layouts" {
    for s in ["", " ", Compact, "{00112233-4455-6677-8899-aabbccddeeff}", "001122334455"] {
        match Parse(s) {
            ok(_) { Panic("expected grouped length error") }
            err(e) {
                Assert(match e {
                    BadLength(want, got) { want == 36 && got == s.Len() }
                    _ { false }
                })
            }
        }
    }
    for s in ["", Grouped, "{00112233445566778899aabbccddeeff}", "001122334455"] {
        match ParseCompact(s) {
            ok(_) { Panic("expected compact length error") }
            err(e) {
                Assert(match e {
                    BadLength(want, got) { want == 32 && got == s.Len() }
                    _ { false }
                })
            }
        }
    }
}

test "UUID reports every misplaced separator or digit by byte offset" {
    Assert(ParseCompact(Compact).Must().Eq(&Example))
    Assert(Parse("00112233-4455-6677-8899-AaBbCcDdEeFf").Must().Eq(&Example))
    var buf: [36]u8 = Zero()
    for i in 0..36 {
        (mut buf[..]).CopyFrom(Grouped.AsBytes())
        separator := buf[i] == b'-'
        buf[i] = if separator { b'a' } else { b'-' }
        match Parse(str.From(&buf).Must()) {
            ok(_) { Panic("accepted damaged grouped UUID") }
            err(e) {
                Assert(match e {
                    BadSeparator(offset) { separator && offset == i }
                    BadDigit(offset) { !separator && offset == i }
                    _ { false }
                })
            }
        }
    }
    for i in 0..32 {
        (mut buf[..32]).CopyFrom(Compact.AsBytes())
        buf[i] = b'g'
        match ParseCompact(str.From(buf[..32]).Must()) {
            ok(_) { Panic("accepted damaged compact UUID") }
            err(e) {
                Assert(match e {
                    BadDigit(offset) { offset == i }
                    _ { false }
                })
            }
        }
    }
    // A wrong separator takes priority over an earlier bad digit.
    match Parse("z0112233-4455-6677_8899-aabbccddeeff") {
        ok(_) { Panic("accepted wrong layout") }
        err(e) {
            Assert(match e {
                BadSeparator(offset) { offset == 18 }
                _ { false }
            })
        }
    }
}

test "UUID WriteText keeps every short buffer and every suffix intact" {
    var dst: [40]u8 = [0xFF; 40]
    for n in 0..36 {
        match Example.WriteText(mut dst[1..1 + n]) {
            ok(_) { Panic("short buffer accepted") }
            err(e) {
                match e {
                    TooSmall(got) { Assert(got == n) }
                }
            }
        }
        for b in dst {
            Assert(b == 0xFF)
        }
    }
    for n in 36..40 {
        s := Example.WriteText(mut dst[1..1 + n]).Must()
        Assert(s == Grouped)
        Assert(str.From(dst[1..37]).Must() == Grouped)
        Assert(dst[0] == 0xFF && dst[37] == 0xFF && dst[38] == 0xFF && dst[39] == 0xFF)
    }
}

test "UUID Eq and Hash use the same bytes for ordinary and keyed maps" (sys: &System) {
    var actual := core.NewHasher()
    var expected := core.NewHasher()
    Example.Hash(mut actual)
    expected.Bytes(&Octets)
    Assert(core.HashFinish(mut actual) == core.HashFinish(mut expected))
    var plain := Map[Uuid, int].New(sys.arena)
    var keyed := Map[Uuid, int].NewKeyed(sys.arena, HashKey.Of(1, 2))
    for i in 0..16 {
        var bytes := Octets
        bytes[i] ^= 1
        id := FromBytes(bytes)
        Assert(!id.Eq(&Example))
        try plain.Set(id, i)
        try keyed.Set(id, i)
    }
    Assert(!plain.Has(&Example) && !keyed.Has(&Example))
    for id in [Example, ParseCompact(Compact).Must(), FromBytes(Octets)] {
        try plain.Set(id, 10)
        try keyed.Set(id, 10)
    }
    Assert(plain.Len() == 17 && keyed.Len() == 17)
    Assert(*plain.Get(&Example).Must() == 10 && *keyed.Get(&Example).Must() == 10)
    for i in 0..16 {
        var bytes := Octets
        bytes[i] ^= 1
        id := FromBytes(bytes)
        Assert(*plain.Get(&id).Must() == i && *keyed.Get(&id).Must() == i)
    }
}

Refuse(calls: mut int, b: []u8): WriteError!void {
    *calls += 1
    Assert(str.From(b).Must() == Grouped)
    fail WriteError
}

test "UUID Format writes one canonical run and propagates WriteError" {
    var dst: [36]u8 = Zero()
    var target := core.Capped.New(mut dst)
    var w := target.Writer()
    try Print(mut w, "{id}", (id: Example))
    Assert(target.Dropped() == 0 && str.From(target.Bytes()).Must() == Grouped)
    port := core.Sink[int].New(Refuse)
    var calls := 0
    var empty: [0]u8 = []
    var failing := port.Writer(mut calls, mut empty)
    Example.Format(mut failing) else {
        Assert(calls == 1)
        return
    }
    Panic("writer failure was lost")
}

// The bits that a version 4 UUID leaves to chance, and the value of the others.
const RandomBits: [16]u8 = [
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F, 0xFF,
    0x3F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
]
const Stamp: [16]u8 = [0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 0]

test "Random is version 4 of RFC 9562 and every other bit takes both values" (sys: &System) {
    var ones: [16]u8 = Zero()
    var zeros: [16]u8 = Zero()
    for _ in 0..128 {
        octets := (try Random(sys.io)).Bytes()
        for i in 0..16 {
            ones[i] |= octets[i]
            zeros[i] |= ~octets[i]
        }
    }
    // A random bit has one value in all 128 draws with probability 2^-127.
    for i in 0..16 {
        Assert(ones[i] == Stamp[i] | RandomBits[i])
        Assert(zeros[i] == ~Stamp[i])
    }
}

RandomCanceled(io: Io): bool {
    _ = Random(io) else return true
    return false
}

test "Random in a cancelled scope is Canceled" (sys: &System) {
    var c := false
    var nc := true
    scope s := sys.io.Scope() {
        s.Cancel()
        c = RandomCanceled(sys.io)
        nc = RandomCanceled(sys.io.NoCancel())
    }
    Assert(c && !nc)
}
