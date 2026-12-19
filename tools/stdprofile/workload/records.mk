// Why: short reads can split delimiters, escape pairs and UTF-8.
// What: a CSV import with short, long and quoted records.
// How: supply one to seventeen bytes per read. Keep a copy of one field
// through the end of the row and reset the arena on every iteration.

import std.csv
import std.mem
import std.text

view struct Fragments {
    bytes: []u8
    pos: int
    calls: int
}

Fill(src: mut Fragments, io: Io, dst: mut []u8): ReadError!int {
    _ = io
    if src.pos == src.bytes.Len() { return 0 }
    steps := [1, 3, 17, 5]
    var n := steps[src.calls % steps.Len()]
    if n > dst.Len() { n = dst.Len() }
    if n > src.bytes.Len() - src.pos { n = src.bytes.Len() - src.pos }
    (mut dst[..n]).CopyFrom(src.bytes[src.pos..src.pos + n])
    src.pos += n
    src.calls += 1
    return n
}

Records(
    w: mut Writer,
    c: &mem.Counting,
    input: &Arena,
    io: Io,
): csv.Error|WriteError|OutOfMemory!void {
    var data := Text.New(input)
    for _ in 0..512 {
        try data.Push("1,X\r\n2,\"Bristol, UK\"\r\n3,\"a\"\"b\n松\"\r\n4,International settlement adjustment\r\n")
    }
    var storage: [67]u8 = Zero()
    var src := Fragments(bytes: data.Str().AsBytes(), ..zero)
    var buf: [32]u8 = Zero()
    port := text.Source[Fragments].New(Fill)
    var r := port.Reader(io, mut src, mut buf[..])
    var rows := csv.Records.New(mut r, mut storage[..], &csv.DefaultOptions)
    var ar := try Arena.NewIn(c.Alloc())
    defer ar.Free()
    begin := Start.Now(c)
    var items := 0
    var sum := 0
    var copied := 0
    for row := try rows.Next() {
        Assert(row.Len() == 2)
        held := try ar.Dup(row.Field(1).Must())
        copied += held.Len()
        items += 1
        for b in held.AsBytes() {
            sum += items * Cast[int](b)
        }
        ar.Reset()
    }
    try Print(w, "records items={items} checksum={sum} copied={copied} input={input} fills={calls}", (
        items, sum, copied, input: src.pos, calls: src.calls,
    ))
    try Retained(w, c, begin)
}
