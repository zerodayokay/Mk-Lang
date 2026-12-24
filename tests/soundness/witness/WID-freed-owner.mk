// verdict: reject E0503
// note: w, a result widened to a larger error set, points into the box b owns; b.Take frees it and the next box takes its memory, so *p reads 99, not 11
error Missing
error Closed

Get(b: &Box[int], ok: bool): Missing!&int from b {
    if ok {
        return b.Ref()
    }
    fail Missing
}

export Main(sys: &System): Missing|Closed|OutOfMemory!void {
    h := sys.heap.Alloc()
    b := try Box[int].New(h, 11)
    w: Missing|Closed!&int = Get(&b, true)
    _ = b.Take(h) // <- E0503
    p := try w
    c := try Box[int].New(h, 99)
    x := *p
    _ = c.Take(h)
    if x != 11 {
        Panic("read freed memory")
    }
}
