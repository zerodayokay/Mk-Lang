// verdict: reject E0502 E0505 E0602 E0603 E0604
// rule: R7
// note: a reference taken out of a widened result still borrows what the result borrowed, so it cannot leave the function, reach a parameter or outlive its block unnamed
error Missing
error Closed

export plain view struct Holder {
    export r: &int
}

Get(p: &int, ok: bool): Missing!&int from p {
    if ok {
        return p
    }
    fail Missing
}

ReturnsLocal(): &int {
    n := 1
    w: Missing|Closed!&int = Get(&n, true)
    return w else { Panic("missing") } // <- E0603
}

OtherSource(a: &int, b: &int): &int from a {
    w: Missing|Closed!&int = Get(b, true)
    return w else { a } // <- E0602
}

export Stores(h: mut Holder, b: &int) {
    w: Missing|Closed!&int = Get(b, true)
    h.r = w else { return } // <- E0604
}

Outlives(): int {
    a := 1
    var out := &a
    if Cond() {
        b := 2
        w: Missing|Closed!&int = Get(&b, true)
        out = w else { return 0 } // <- E0505
    }
    return *out
}

// a function that is not exported writes no clause: its callers read what its
// body does
Inferred(p: &int): &int {
    w: Missing|Closed!&int = Get(p, true)
    return w else { Panic("missing") }
}

InferredStore(h: mut Holder, p: &int) {
    w: Missing|Closed!&int = Get(p, true)
    h.r = w else { return }
}

WrittenAfterCall(): int {
    var n := 1
    r := Inferred(&n)
    n = 2 // <- E0502
    return *r
}

WrittenAfterStore(): int {
    a := 1
    var n := 1
    var h := Holder(r: &a)
    InferredStore(mut h, &n)
    n = 2 // <- E0502
    return *h.r
}
