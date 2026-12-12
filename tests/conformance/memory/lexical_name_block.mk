// verdict: reject E0201
// prelude: no
Bad(io: Io, stock: &Mutex[int]): Canceled!void {
    {
        g := try stock.Lock(io)
        defer g.Unlock()
        _ = g.Ref()
    }
    _ = g.Ref() // <- E0201
}
