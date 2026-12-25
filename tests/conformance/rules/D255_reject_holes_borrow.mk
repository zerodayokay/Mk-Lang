// verdict: reject E0501
// rule: D-255
// note: what a hole borrows stays borrowed while the record's expressions run
Grow(xs: mut List[int]): int {
    xs.Push(1) else {}
    return xs.Len()
}

Show(w: mut Writer, a: &Arena): WriteError!void {
    var xs := List[int].New(a)
    try Print(w, "{xs} {n}\n", (n: Grow(mut xs))) // <- E0501
}
