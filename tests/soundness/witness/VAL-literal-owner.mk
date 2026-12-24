// verdict: reject E0503
// note: a literal moves the reference Of returned, then the box it borrows; accepted, v.Take frees the box and *f.Ref() reads the freed memory, where b now lives
struct Pair {
    f: mut Box[int]
    v: Box[int]
}

Of(a: mut Box[int]): mut Box[int] from a {
    return a
}

export Main(sys: &System): OutOfMemory!void {
    h := sys.heap.Alloc()
    var l := try Box[int].New(h, 11)
    t := Pair(f: Of(mut l), v: l) // <- E0503
    Pair(f, v) := t
    _ = v.Take(h)
    b := try Box[int].New(h, 99)
    x := *f.Ref()
    _ = b.Take(h)
    if x != 11 {
        Panic("read freed memory")
    }
}
