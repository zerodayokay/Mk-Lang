// Why: a transfer may be repeated, redirected or sent to several URLs.
// What: an ordered, replayable multipart body for --form and --form-file.
// How: read each bounded file once, check the entire form, then retain
// only the exact wire image after releasing the temporary arena.

import httpkit.form
import std.fs
import std.text

struct FormField {
    name: str
    value: str
    file: bool
}

error BadForm
error FormFile

// A delimiter collision fails before the request is sent.
const FormBoundary = "mk-form-014"
const FormType = "multipart/form-data; boundary=mk-form-014"
const FormLimits = form.Limits(parts: 64, headers: 4096, part: 262144, total: 524288, wire: 786432)

Leaf(path: str): str from path {
    var pos := 0
    for i, c in path.AsBytes() {
        if c == b'/' || c == b'\\' { pos = i + 1 }
    }
    return path[pos..]
}

FileBytes(
    a: &Arena, io: Io, path: str, remaining: int,
): fs.Error|BadForm|OutOfMemory|FormFile![]u8 from a {
    var f := try fs.Open(io, path)
    onerr f.Abandon()
    size := try f.Size(io)
    if size < 0 || size > i64(FormLimits.part) || size > i64(remaining) { fail BadForm }
    data := try a.Slice[u8](int(size))
    var pos := 0
    for pos < data.Len() {
        got := try f.Read(io, mut data[pos..])
        if got == 0 { fail FormFile }
        pos += got
    }
    var probe: [1]u8 = Zero()
    if try f.Read(io, mut probe) != 0 { fail FormFile }
    try f.Close(io)
    return data[..]
}

BuildForm(a: &Arena, io: Io, args: []FormField): OutOfMemory|BadForm|FormFile![]u8 from a {
    var tmp := try a.Sub()
    defer tmp.Free()
    var parts := List[form.Part].New(&tmp)
    var remaining := FormLimits.total
    for arg in args {
        if arg.name.Len() > FormLimits.headers { fail BadForm }
        name := try tmp.Dup(arg.name)
        var header := form.Header(name, filename: none, content_type: none)
        var data: []u8 = NoBody
        if arg.file {
            file := Leaf(arg.value)
            if file.Len() == 0 || file.Len() > FormLimits.headers { fail BadForm }
            header.filename = some(try tmp.Dup(file))
            header.content_type = some("application/octet-stream")
            data = FileBytes(&tmp, io, arg.value, remaining) else e {
                match e {
                    OutOfMemory { fail OutOfMemory }
                    BadForm { fail BadForm }
                    _ { fail FormFile }
                }
            }
        } else {
            if arg.value.Len() > remaining || arg.value.Len() > FormLimits.part { fail BadForm }
            data = (try tmp.Dup(arg.value)).AsBytes()
        }
        remaining -= data.Len()
        try parts.Push(form.Part(header, data))
    }
    n := form.Size(io, FormBoundary, parts.Items(), FormLimits) else fail BadForm
    data := try a.Slice[u8](n)
    var dest := text.Capped.New(data)
    var w := dest.Writer()
    _ = form.Write(io, mut w, FormBoundary, parts.Items(), FormLimits) else fail BadForm
    if dest.Dropped() != 0 || dest.Bytes().Len() != n { fail BadForm }
    return data[..]
}
