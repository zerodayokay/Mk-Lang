// Why: long UTF-8 names need more than ustar's fixed fields.
// What: bounded PAX path, size and whole-second time, plus GNU long names.
// How: count record bytes including the decimal width and newline. Reject
// extensions that could change the meaning of the following body.

import std.ascii

view struct Pax {
    path: ?str
    size: ?int
    modified: ?i64
}

PaxNumber(s: str): Invalid!i64 {
    if s.Len() == 0 { fail Invalid(problem: Problem.Header) }
    for c in s.AsBytes() {
        if !ascii.IsDigit(c) { fail Invalid(problem: Problem.Header) }
    }
    return s.ParseInt() else fail Invalid(problem: Problem.Header)
}

ReadPax(a: &Arena, input: mut Input, size: int, gnu: bool): Error!Pax from a {
    if size > 65536 { fail Invalid(problem: Problem.Limits) }
    if size == 0 { fail Invalid(problem: Problem.Header) }
    data := try a.Slice[u8](size)
    try input.Exact(data)
    try ReadPad(input, size)
    if gnu {
        name := try TarField(data[..])
        return Pax(path: some(name), ..zero)
    }
    var p := Pax(..zero)
    var i := 0
    for i < size {
        var j := i
        var n := 0
        for j < size && ascii.IsDigit(data[j]) {
            n = n * 10 + int(data[j] - b'0')
            if n > size - i { fail Invalid(problem: Problem.Header) }
            j += 1
        }
        if j == i || n <= j - i + 2 || data[j] != 32 || data[i + n - 1] != 10 {
            fail Invalid(problem: Problem.Header)
        }
        field := str.From(data[j + 1..i + n - 1]) else fail Invalid(problem: Problem.Header)
        pair := field.SplitOnce("=") else fail Invalid(problem: Problem.Header)
        value := pair.after
        match pair.before {
            "path" {
                if p.path.IsSome() { fail Invalid(problem: Problem.Header) }
                p.path = some(value)
            }
            "size" {
                if p.size.IsSome() { fail Invalid(problem: Problem.Header) }
                amount := try PaxNumber(value)
                if amount > i64(TarMax) { fail Invalid(problem: Problem.Unsupported) }
                p.size = some(Cast[int](amount))
            }
            "mtime" {
                if p.modified.IsSome() { fail Invalid(problem: Problem.Header) }
                whole := if frac := value.SplitOnce(".") {
                    if frac.after.Len() == 0 { fail Invalid(problem: Problem.Header) }
                    for c in frac.after.AsBytes() {
                        if !ascii.IsDigit(c) { fail Invalid(problem: Problem.Header) }
                    }
                    frac.before
                } else { value }
                stamp := try PaxNumber(whole)
                if stamp > i64(TarMax) { fail Invalid(problem: Problem.Unsupported) }
                p.modified = some(stamp)
            }
            "uid" | "gid" | "uname" | "gname" | "comment" | "atime" | "ctime" {}
            _ { fail Invalid(problem: Problem.Unsupported) }
        }
        i += n
    }
    return p
}

WritePax(a: &Arena, output: mut Output, path: str): Error!void {
    // One space, "path=", the path and one newline, plus the length itself.
    var n := path.Len() + 8
    var next := 10
    for n >= next {
        n += 1
        next *= 10
    }
    record := try a.Fmt("{n} path={path}\n", (n, path))
    var h: [TarBlock]u8 = Zero()
    _ = TarName(mut h, "PaxHeader")
    try TarFields(output, mut h, b'x', 0o644, n, 0)
    try output.Send(record.AsBytes())
    try WritePad(output, n)
}
