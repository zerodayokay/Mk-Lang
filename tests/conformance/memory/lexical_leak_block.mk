// verdict: reject E0402
// prelude: no
Bad(io: Io, stock: &Mutex[int]): Canceled!int {
    {
        g := try stock.Lock(io) // <- E0402
        if *g.Ref() == 0 {
            return 0
        }
        g.Unlock()
    }
    return 1
}
