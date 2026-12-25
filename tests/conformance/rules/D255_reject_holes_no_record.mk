// verdict: reject E0706
// rule: D-255
// note: a named format reads only its record, and a field that no hole uses is E0706
const Items = "{n} items\n"

Count(w: mut Writer, a: &Arena, n: int): WriteError|OutOfMemory!void {
    try Print(w, Items)            // <- E0706
    _ = try a.Fmt(Items)           // <- E0706
    try Print(w, "none\n", (n: n)) // <- E0706
    r := (m: n)
    try Print(w, "{n}\n", r)       // <- E0706
}
