// verdict: reject E0406
// prelude: no
Bad(h: &Heap): OutOfMemory!Arena {
    {
        var a := try Arena.New(h)
        defer a.Free()
        _ = try a.Dup("first")
        return a // <- E0406
    }
}
