// verdict: reject E0603
// note: the reference taken out of a widened result points at a local of the function that returns it, so its caller reads a dead frame
error Missing
error Closed

Get(p: &int, ok: bool): Missing!&int from p {
    if ok {
        return p
    }
    fail Missing
}

Dead(k: int): &int {
    n := k * 3
    w: Missing|Closed!&int = Get(&n, true)
    return w else { Panic("missing") } // <- E0603
}

export Main(sys: &System): int {
    _ = sys
    return *Dead(5)
}
