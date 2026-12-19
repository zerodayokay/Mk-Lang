// Why: a tar stream has no index or length outside its own records.
// What: strict ustar headers, per-file path extensions and end padding.
// How: check the header sum before trusting lengths. Consume the exact
// declared body, round to a block, and require both zero end records.

const TarBlock = 512
const TarMax = 0o77777777777

TarPad(n: int): int {
    return (TarBlock - n % TarBlock) % TarBlock
}

AllZero(b: []u8): bool {
    for c in b {
        if c != 0 { return false }
    }
    return true
}

TarSum(b: []u8): int {
    var sum := 0
    for i, c in b {
        sum += if i >= 148 && i < 156 { 32 } else { int(c) }
    }
    return sum
}

// These fields are at most twelve octal digits, including the terminator.
Octal(b: []u8): Invalid!int {
    if b[0] >= 128 { fail Invalid(problem: Problem.Unsupported) }
    var i := 0
    for i < b.Len() && b[i] == 32 { i += 1 }
    var n := 0
    for i < b.Len() && b[i] >= b'0' && b[i] <= b'7' {
        n = n * 8 + int(b[i] - b'0')
        i += 1
    }
    for i < b.Len() {
        if b[i] != 0 && b[i] != 32 { fail Invalid(problem: Problem.Header) }
        i += 1
    }
    return n
}

TarField(b: []u8): Invalid!str from b {
    for i, c in b {
        if c == 0 {
            if !AllZero(b[i..]) { fail Invalid(problem: Problem.Header) }
            return str.From(b[..i]) else fail Invalid(problem: Problem.Path)
        }
    }
    return str.From(b) else fail Invalid(problem: Problem.Path)
}

TarEnd(io: Io, input: mut Input): Error!void {
    var buf: [4096]u8 = Zero()
    try input.Exact(mut buf[..TarBlock])
    if !AllZero(buf[..TarBlock]) { fail Invalid(problem: Problem.Header) }
    for input.pos < input.limit {
        try Checkpoint(io)
        n := try input.Read(mut buf)
        if n == 0 { break }
        if !AllZero(buf[..n]) { fail Invalid(problem: Problem.Header) }
    }
    if input.pos == input.limit { try input.End() }
    if input.pos % TarBlock != 0 { fail Invalid(problem: Problem.Truncated) }
}

ReadPad(input: mut Input, count: int): Error!void {
    var buf: [TarBlock]u8 = Zero()
    n := TarPad(count)
    try input.Exact(mut buf[..n])
    if !AllZero(buf[..n]) { fail Invalid(problem: Problem.Header) }
}

TarNext(a: &Arena, io: Io, input: mut Input): Error!?Entry from a {
    var h: [TarBlock]u8 = Zero()
    var extra: ?Pax = none
    var global := false
    for {
        try input.Exact(mut h)
        if AllZero(&h) {
            if global || extra.IsSome() { fail Invalid(problem: Problem.Header) }
            try TarEnd(io, input)
            return none
        }
        if try Octal(h[148..156]) != TarSum(&h) { fail Invalid(problem: Problem.Checksum) }
        if (str.From(h[257..262]) else { "" }) != "ustar" || (h[262] != 0 && h[262] != 32) {
            fail Invalid(problem: Problem.Unsupported)
        }
        var size := try Octal(h[124..136])
        flag := h[156]
        if flag == b'g' {
            // A global comment or owner field has no extraction effect.
            // Global overrides would require state beyond this header.
            if global || extra.IsSome() { fail Invalid(problem: Problem.Unsupported) }
            info := try ReadPax(a, input, size, false)
            if info.path.IsSome() || info.size.IsSome() || info.modified.IsSome() {
                fail Invalid(problem: Problem.Unsupported)
            }
            global = true
            continue
        }
        if flag == b'x' || flag == b'L' {
            if extra.IsSome() { fail Invalid(problem: Problem.Unsupported) }
            extra = some(try ReadPax(a, input, size, flag == b'L'))
            continue
        }
        kind := match flag {
            b'0' | 0 { Kind.File }
            b'5' { Kind.Directory }
            _ { fail Invalid(problem: Problem.Unsupported) }
        }
        if !AllZero(h[157..257]) { fail Invalid(problem: Problem.Unsupported) }
        mode := try Octal(h[100..108])
        var modified := i64(try Octal(h[136..148]))
        if size > TarMax || modified > i64(TarMax) { fail Invalid(problem: Problem.Unsupported) }
        var path: ?str = none
        if pax := extra {
            path = pax.path
            if value := pax.size { size = value }
            if stamp := pax.modified { modified = stamp }
        }
        var name := if long := path {
            long
        } else {
            leaf := try TarField(h[..100])
            // GNU's old header uses this space for fields other than a prefix.
            prefix := if h[262] == 0 { try TarField(h[345..500]) } else { "" }
            if prefix.Len() == 0 {
                try a.Dup(leaf)
            } else {
                try a.Fmt("{prefix}/{leaf}", (prefix, leaf))
            }
        }
        if kind == Kind.Directory && name.EndsWith("/") { name = name[..name.Len() - 1] }
        return some(Entry(name, kind, size: some(size), modified: some(modified),
            permissions: some(Trunc[u16](mode & 0o777))))
    }
}

PutOctal(dst: mut []u8, value: int): Invalid!void {
    if value < 0 { fail Invalid(problem: Problem.Unsupported) }
    var x := value
    var i := dst.Len() - 1
    dst[i] = 0
    for i > 0 {
        i -= 1
        dst[i] = b'0' + Trunc[u8](x & 7)
        x >>= 3
    }
    if x != 0 { fail Invalid(problem: Problem.Unsupported) }
}

// Prefer ustar's name and prefix. Split only at a component separator.
TarName(h: mut []u8, name: str): bool {
    b := name.AsBytes()
    if b.Len() <= 100 {
        (mut h[..b.Len()]).CopyFrom(b)
        return true
    }
    for i in 1..b.Len() {
        if i > 155 { break }
        if b[i] == b'/' && b.Len() - i - 1 <= 100 {
            (mut h[345..345 + i]).CopyFrom(b[..i])
            (mut h[..b.Len() - i - 1]).CopyFrom(b[i + 1..])
            return true
        }
    }
    return false
}

TarFields(
    output: mut Output,
    h: mut []u8,
    flag: u8,
    mode: int,
    size: int,
    modified: i64,
): Error!void {
    if modified < 0 || modified > i64(TarMax) { fail Invalid(problem: Problem.Unsupported) }
    try PutOctal(mut h[100..108], mode)
    try PutOctal(mut h[108..116], 0)
    try PutOctal(mut h[116..124], 0)
    try PutOctal(mut h[124..136], size)
    try PutOctal(mut h[136..148], Cast[int](modified))
    h[156] = flag
    (mut h[257..265]).CopyFrom(b"ustar\x0000")
    sum := TarSum(h[..])
    try PutOctal(mut h[148..155], sum)
    h[155] = 32
    try output.Send(h[..])
}

Mode(entry: Entry): u16 {
    if mode := entry.permissions { return mode & 0o777 }
    return if entry.kind == Kind.Directory { 0o755 } else { 0o644 }
}

TarHeader(a: &Arena, output: mut Output, entry: Entry): Error!void {
    size := entry.size else fail Invalid(problem: Problem.Size)
    if size < 0 || size > TarMax { fail Invalid(problem: Problem.Unsupported) }
    var h: [TarBlock]u8 = Zero()
    if !TarName(mut h, entry.name) {
        try WritePax(a, output, entry.name)
        _ = TarName(mut h, "PaxFile")
    }
    flag: u8 = if entry.kind == Kind.Directory { b'5' } else { b'0' }
    try TarFields(output, mut h, flag, int(Mode(entry)), size, entry.modified else { 0 })
}

WritePad(output: mut Output, n: int): Error!void {
    z: [TarBlock]u8 = Zero()
    try output.Send(z[..TarPad(n)])
}
