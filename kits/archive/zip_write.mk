// Why: a writer may be a pipe, so it cannot seek back to patch lengths.
// What: local headers, data descriptors, central records and directory end.
// How: DEFLATE defers sizes. A stored entry supplies the CRC up front.
// Keep one numeric record per entry until Finish.

NameSize(entry: Entry): u16 {
    return Cast[u16](entry.name.Len() + if entry.kind == Kind.Directory { 1 } else { 0 })
}

WriteName(output: mut Output, entry: Entry, extra: []u8): Error!void {
    try output.Send(entry.name.AsBytes())
    if entry.kind == Kind.Directory { try output.Send(b"/") }
    try output.Send(extra)
}

PutCommon(b: mut []u8, r: Record, entry: Entry, extra: int) {
    SetShort(b, 0, r.version)
    SetShort(b, 2, r.flags)
    SetShort(b, 4, r.method)
    SetWord(b, 6, r.stamp)
    SetWord(b, 10, r.crc)
    SetWord(b, 14, Cast[u32](r.compressed))
    SetWord(b, 18, Cast[u32](r.size))
    SetShort(b, 22, NameSize(entry))
    SetShort(b, 24, Cast[u16](extra))
}

ZipHeader(output: mut Output, entry: Entry, crc: ?u32): Error!Record {
    var r := Record(offset: output.cursor.pos, version: 20, flags: UtfName,
        stamp: try PackedDate(entry.modified), ..zero)
    if entry.kind == Kind.File {
        if value := crc {
            r.size = entry.size else fail Invalid(problem: Problem.Size)
            r.compressed = r.size
            r.crc = value
        } else {
            r.flags |= HasDescriptor
            r.method = 8
        }
    }
    var h: [30]u8 = Zero()
    var extra: [9]u8 = Zero()
    n := TimeExtra(mut extra, entry.modified)
    SetWord(mut h, 0, Local)
    PutCommon(mut h[4..], r, entry, n)
    try output.Send(&h)
    try WriteName(output, entry, extra[..n])
    return r
}

WriteDescriptor(output: mut Output, r: Record): Error!void {
    var d: [16]u8 = Zero()
    SetWord(mut d, 0, Descriptor)
    SetWord(mut d, 4, r.crc)
    SetWord(mut d, 8, Cast[u32](r.compressed))
    SetWord(mut d, 12, Cast[u32](r.size))
    try output.Send(&d)
}

ZipEnd(io: Io, output: mut Output, index: &Index, records: []Record): Error!void {
    start := output.cursor.pos
    for i in 0..index.entries.Len() {
        entry := index.At(i)
        try Checkpoint(io)
        r := records[i]
        var h: [46]u8 = Zero()
        var extra: [9]u8 = Zero()
        n := TimeExtra(mut extra, entry.modified)
        SetWord(mut h, 0, Central)
        SetShort(mut h, 4, 0x0314)
        PutCommon(mut h[6..], r, entry, n)
        attr: u32 = if entry.kind == Kind.Directory { 0x40000010 } else { 0x80000000 }
        SetWord(mut h, 38, attr | u32(Mode(entry)) << 16)
        SetWord(mut h, 42, Cast[u32](r.offset))
        try output.Send(&h)
        try WriteName(output, entry, extra[..n])
    }
    var end: [22]u8 = Zero()
    SetWord(mut end, 0, EndZip)
    count := Cast[u16](index.entries.Len())
    SetShort(mut end, 8, count)
    SetShort(mut end, 10, count)
    SetWord(mut end, 12, Cast[u32](output.cursor.pos - start))
    SetWord(mut end, 16, Cast[u32](start))
    try output.Send(&end)
}
