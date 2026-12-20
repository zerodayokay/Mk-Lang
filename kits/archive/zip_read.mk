// Why: a local ZIP header alone cannot certify the archive. A central
// record can disagree on the name, type, offset, lengths or checksum.
// What: local header parsing and complete ZIP32 directory reconciliation.
// How: find entries by offset in the ordered local records. A second
// reference, a missing entry or an unaccounted byte fails the operation.

ReadExtra(a: &Arena, input: mut Input, n: int): Error!?i64 {
    if n == 0 { return none }
    extra := try a.Slice[u8](n)
    try input.Exact(extra)
    return try ZipExtra(extra[..])
}

ZipLocal(a: &Arena, input: mut Input, index: mut Index): Error!Record {
    var r := Record(offset: input.pos - 4, ..zero)
    var h: [26]u8 = Zero()
    try input.Exact(mut h)
    r.version = Short(&h, 0)
    r.flags = Short(&h, 2)
    r.method = Short(&h, 4)
    r.stamp = Word(&h, 6)
    r.crc = Word(&h, 10)
    r.compressed = int(Word(&h, 14))
    r.size = int(Word(&h, 18))
    length := int(Short(&h, 22))
    extra := int(Short(&h, 24))
    if r.version > 20 || r.flags & 0xf7f1 != 0 || (r.method != 0 && r.method != 8) ||
        r.size > MaxZip || r.compressed > MaxZip || (r.method == 0 && r.flags & 6 != 0) {
        fail Invalid(problem: Problem.Unsupported)
    }
    deferred := r.flags & HasDescriptor != 0
    if deferred && (r.size != 0 || r.crc != 0 || r.compressed != 0) {
        fail Invalid(problem: Problem.Header)
    }
    if r.method == 0 && r.compressed != r.size { fail Invalid(problem: Problem.Size) }
    if length > index.budget.limits.name + 1 { fail Invalid(problem: Problem.Limits) }
    bytes := try a.Slice[u8](length)
    try input.Exact(bytes)
    if r.flags & UtfName == 0 {
        for c in bytes[..] {
            if c >= 128 { fail Invalid(problem: Problem.Unsupported) }
        }
    }
    path := str.From(bytes[..]) else fail Invalid(problem: Problem.Path)
    r.modified = try ReadExtra(a, input, extra)
    var modified := try DosDate(r.stamp)
    if stamp := r.modified { modified = some(stamp) }
    dir := path.EndsWith("/")
    name := if dir { path[..path.Len() - 1] } else { path }
    size: ?int = if deferred && !dir { none } else { some(r.size) }
    kind := if dir { Kind.Directory } else { Kind.File }
    try index.Register(Entry(name, kind, size, modified, permissions: none))
    return r
}

Lookup(records: []Record, offset: int): Invalid!int {
    var lo := 0
    var hi := records.Len()
    for lo < hi {
        m := lo + (hi - lo) / 2
        if records[m].offset < offset { lo = m + 1 } else { hi = m }
    }
    if lo >= records.Len() || records[lo].offset != offset || records[lo].checked {
        fail Invalid(problem: Problem.Directory)
    }
    return lo
}

Permissions(host: u8, attr: u32, kind: Kind): Invalid!?u16 {
    dir := kind == Kind.Directory
    if attr & 0x10 != 0 && !dir { fail Invalid(problem: Problem.Directory) }
    // A volume label or reparse point never represents a normal file.
    if attr & 0x408 != 0 { fail Invalid(problem: Problem.Unsupported) }
    if host == 3 || host == 19 {
        mode := Trunc[u16](attr >> 16)
        match mode & 0xf000 {
            0 {}
            0x4000 { if !dir { fail Invalid(problem: Problem.Directory) } }
            0x8000 { if dir { fail Invalid(problem: Problem.Directory) } }
            _ { fail Invalid(problem: Problem.Unsupported) }
        }
        return some(mode & 0o777)
    }
    return none
}

VerifyCentral(
    a: &Arena, input: mut Input, index: mut Index, records: mut []Record,
): Error!void {
    var h: [42]u8 = Zero()
    try input.Exact(mut h)
    offset := int(Word(&h, 38))
    i := try Lookup(records[..], offset)
    r := records[i]
    entry := index.At(i)
    if Short(&h, 2) != r.version || Short(&h, 4) != r.flags || Short(&h, 6) != r.method ||
        Word(&h, 8) != r.stamp || Word(&h, 12) != r.crc ||
        int(Word(&h, 16)) != r.compressed || int(Word(&h, 20)) != r.size ||
        Short(&h, 24) != NameSize(entry) || Short(&h, 30) != 0 {
        fail Invalid(problem: Problem.Directory)
    }
    permissions := try Permissions(h[1], Word(&h, 34), entry.kind)
    name := try a.Slice[u8](int(Short(&h, 24)))
    try input.Exact(name)
    for j, c in entry.name.AsBytes() {
        if name[j] != c { fail Invalid(problem: Problem.Directory) }
    }
    if entry.kind == Kind.Directory && name[name.Len() - 1] != b'/' {
        fail Invalid(problem: Problem.Directory)
    }
    ext := try ReadExtra(a, input, int(Short(&h, 26)))
    try input.Skip(int(Short(&h, 28)))
    if stamp := ext {
        if value := r.modified {
            if stamp != value { fail Invalid(problem: Problem.Directory) }
        }
        index.entries.ItemsMut()[i].modified = some(stamp)
    }
    index.entries.ItemsMut()[i].permissions = permissions
    records[i].checked = true
}

ZipDirectory(
    a: &Arena, io: Io, input: mut Input, index: mut Index, records: mut []Record, signature: u32,
): Error!void {
    offset := input.pos - 4
    var sig := signature
    var count := 0
    for sig == Central {
        try Checkpoint(io)
        if count >= records.Len() { fail Invalid(problem: Problem.Directory) }
        var scratch := try a.Sub()
        defer scratch.Free()
        try VerifyCentral(&scratch, input, index, records)
        count += 1
        sig = try ReadSignature(input)
    }
    if sig != EndZip || count != records.Len() { fail Invalid(problem: Problem.Directory) }
    size := input.pos - 4 - offset
    var h: [18]u8 = Zero()
    try input.Exact(mut h)
    if Word(&h, 0) != 0 || int(Short(&h, 4)) != count || int(Short(&h, 6)) != count ||
        int(Word(&h, 8)) != size || int(Word(&h, 12)) != offset {
        fail Invalid(problem: Problem.Directory)
    }
    try input.Skip(int(Short(&h, 16)))
    try input.End()
}
