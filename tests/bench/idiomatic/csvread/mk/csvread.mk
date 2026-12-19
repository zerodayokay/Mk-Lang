// csvread, Mk, idiomatic standard library.
// Why: imports can cross fill boundaries inside one field or escape.
// What: read three UTF-8 fields per row from a bounded, in-memory source.
// How: let csv.Records borrow a 16 KiB buffer. Check all bytes before the
// next record. The checksum uses u64 weights for row, field and byte order.

import std.csv
import std.text

Mix(x: u64): u64 {
    var z := x
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb
    return z ^ (z >> 31)
}

Input(a: &Arena, n: int, seed: u64): OutOfMemory!Text {
    var long := Text.New(a)
    for _ in 0..256 {
        try long.Push("0123456789abcdef0123456789abcdef")
    }
    var buf := Text.New(a)
    var st := seed
    for _ in 0..n {
        st = st +% 0x9e3779b97f4a7c15
        k := Mix(st) & 63
        if k == 0 {
            try buf.Push("invoice,\"")
            try buf.Push(long.Str())
            try buf.Push("\",net\r\n")
        } else if k < 16 {
            try buf.Push("refund,\"a\"\"b\n松\",card\r\n")
        } else if k < 32 {
            try buf.Push("fee,,cash\r\n")
        } else {
            try buf.Push("sale,\"Bristol, UK\",wire\r\n")
        }
    }
    return buf
}

view struct Fragments {
    bytes: []u8
    step: int
    pos: int
}

Fill(src: mut Fragments, io: Io, dst: mut []u8): ReadError!int {
    _ = io
    var n := src.bytes.Len() - src.pos
    if n == 0 { return 0 }
    if n > src.step { n = src.step }
    if n > dst.Len() { n = dst.Len() }
    (mut dst[..n]).CopyFrom(src.bytes[src.pos..src.pos + n])
    src.pos += n
    return n
}

Read(io: Io, data: str, step: int, expected: int): csv.Error!u64 {
    var src := Fragments(bytes: data.AsBytes(), step, pos: 0)
    var buf: [4096]u8 = Zero()
    var storage: [16384]u8 = Zero()
    port := text.Source[Fragments].New(Fill)
    var r := port.Reader(io, mut src, mut buf[..])
    var rows := csv.Records.New(mut r, mut storage[..], &csv.DefaultOptions)
    var count := 0
    var sum: u64 = 0
    var pos: u64 = 0
    for row := try rows.Next() {
        Assert(row.Len() == 3)
        for j in 0..3 {
            field := row.Field(j).Must().AsBytes()
            var value: u64 = 1
            for i in 0..field.Len() {
                value = value +% Trunc[u64](i + 1) *% (Cast[u64](field[i]) +% 1)
            }
            pos = pos +% 1
            sum = sum +% pos *% value
        }
        count += 1
    }
    Assert(count == expected)
    return sum
}

export Main(sys: &System): csv.Error|OutOfMemory|ParseError|WriteError!void {
    n := Cast[int](try sys.args[1].ParseInt())
    step := Cast[int](try sys.args[2].ParseInt())
    rounds := Cast[int](try sys.args[3].ParseInt())
    seed := Cast[u64](try sys.args[4].ParseInt())
    data := try Input(sys.arena, n, seed)
    var total: u64 = 0
    for _ in 0..rounds {
        total = total +% try Read(sys.io, data.Str(), step, n)
    }
    var w := sys.Stdout()
    try Print(mut w, "{total}\n", (total))
}
