// verdict: reject E0503
// rule: R5
// rule: R13
// note: a literal cannot take both a reference made by a call and the owner it borrows; the box would be freed under the reference
struct Pair {
    f: mut Box[int]
    v: Box[int]
}

Of(a: mut Box[int]): mut Box[int] from a {
    return a
}

Call(b: Box[int]): Box[int] {
    var l := b
    p := Pair(f: Of(mut l), v: l) // <- E0503
    Pair(f, v) := p
    _ = f
    return v
}

Named(b: Box[int]): Box[int] {
    var l := b
    x := mut l
    p := Pair(f: x, v: l) // <- E0503
    Pair(f, v) := p
    _ = f
    return v
}
