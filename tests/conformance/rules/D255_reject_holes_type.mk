// verdict: reject E0301 E0706
// rule: D-255
// note: a hole's value needs Format, like a field written by hand; a type is no value
enum Mode {
    On
}

struct Raw {
    n: int
}

Show(w: mut Writer, m: Mode, r: &Raw, o: ?Raw): WriteError!void {
    try Print(mut *w, "{m}\n")    // <- E0706
    try Print(mut *w, "{r}\n")    // <- E0706
    try Print(mut *w, "{o}\n")    // <- E0706
    try Print(mut *w, "{Show}\n") // <- E0706
    try Print(mut *w, "{r.n:.2}") // <- E0706
    n := &r.n
    try Print(mut *w, "{n:x}") // <- E0706
    try Print(w, "{Raw}\n")       // <- E0301
}
