// verdict: reject E0301
// rule: D-255
// note: an earlier argument fixes the record's type, and the holes must agree with it as a written record must
Log[A: Fields[Format] + Plain](w: mut Writer, first: A, const f: str, args: A): WriteError!void {
    try Print(mut *w, f, first)
    try Print(w, f, args)
}

Short(w: mut Writer, k: int, s: str): WriteError!void {
    n := k
    try Log(mut *w, (n: k), "{n}\n")
    try Log(mut *w, (n: s), "{n}\n")  // <- E0301
    try Log(w, (n: &k), "{n}\n")      // <- E0301
}
