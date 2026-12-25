// verdict: reject E0201 E0301
// rule: D-255
// note: a hole that names nothing is reported inside the string, beside the body's other errors
Show(w: mut Writer, a: &Arena, name: str): WriteError|OutOfMemory!void {
    try Print(mut *w, "{nane}\n")               // <- E0201
    _ = try a.Fmt("{name} {k}")               // <- E0201
    try Print(w, "{names} {k}\n", (k: "it"))    // <- E0201
    _ = name + 1                               // <- E0301
}
