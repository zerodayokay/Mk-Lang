// Why: an upload should reach the server with every field in order.
// What: the scripted origin's form report, with lengths and CRCs.
// How: borrow each part name and stream the bytes into a digest without
// opening a local path or retaining a second copy of the uploaded data.

import httpkit.form
import std.hash
import std.http
import std.text

DigestPart(crc: mut hash.Crc32State, data: []u8): WriteError!void {
    crc.Bytes(data)
}

const DigestSink = text.Sink[hash.Crc32State].New(DigestPart)

FormReport(
    a: &Arena, io: Io, req: &http.Request,
): form.InputError|OutOfMemory|WriteError![]u8 from a {
    var types := http.Values(req.headers, "Content-Type")
    line := types.Next() else fail form.Invalid(problem: form.Problem.Header)
    if types.Next().IsSome() { fail form.Invalid(problem: form.Problem.Header) }
    boundary := try form.Boundary(line)
    var limits := form.Limits.Default()
    limits.wire = RequestLimit
    var input := Reader.Of(req.body)
    var form_data := try form.Decoder.New(a, io, mut input, boundary, limits)
    var report := Text.New(a)
    for part := try form_data.Next() {
        try report.Push(part.name)
        if file := part.filename {
            try report.Push(" file=")
            try report.Push(file)
        }
        var crc := hash.Crc32State.New()
        var block: [1]u8 = Zero()
        var writer := (&DigestSink).Writer(mut crc, mut block[..0])
        n := try form_data.Copy(mut writer)
        try report.Push(try a.Fmt(" {n} bytes, crc32 {sum:08x}\n", (n, sum: crc.Sum())))
    }
    return report.Done().AsBytes()
}
