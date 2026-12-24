// verdict: reject E0501 E0502 E0503 E0504
// rule: R7
// note: a result widened to a larger error set holds the loans it held before, so every access of what it borrows conflicts as it does with the narrower result
error Missing
error Closed

Get(p: &int, ok: bool): Missing!&int from p {
    if ok {
        return p
    }
    fail Missing
}

GetMut(p: mut int, ok: bool): Missing!mut int from p {
    if ok {
        return p
    }
    fail Missing
}

GetBox(b: &Box[int], ok: bool): Missing!&int from b {
    if ok {
        return b.Ref()
    }
    fail Missing
}

Cut(xs: []int, ok: bool): Missing![]int from xs {
    if ok {
        return xs[1..]
    }
    fail Missing
}

Find(p: &int, ok: bool): Missing!?&int from p {
    if ok {
        return some(p)
    }
    fail Missing
}

struct Holder {
    r: &int
}

Hold(p: &int, ok: bool): Missing!Holder from p {
    if ok {
        return Holder(r: p)
    }
    fail Missing
}

Same[T](x: T): Missing!T from x {
    return x
}

Freed(h: &Alloc): Missing|Closed|OutOfMemory!int {
    b := try Box[int].New(h, 11)
    w: Missing|Closed!&int = GetBox(&b, true)
    _ = b.Take(h) // <- E0503
    p := try w
    return *p
}

Written(): Missing|Closed!int {
    var n := 1
    w: Missing|Closed!&int = Get(&n, true)
    n = 2 // <- E0502
    return *(try w)
}

WrittenAfterIf(c: bool): Missing|Closed!int {
    var n := 1
    w: Missing|Closed!&int = if c { Get(&n, true) } else { Get(&n, false) }
    n = 2 // <- E0502
    return *(try w)
}

WrittenBeforeMatch(): int {
    var n := 1
    w: Missing|Closed!&int = Get(&n, true)
    n = 2 // <- E0502
    match w {
        ok(p) { return *p }
        err(_) { return 0 }
    }
}

WrittenElement(): Missing|Closed!int {
    var xs := [1, 2, 3]
    w: Missing|Closed![]int = Cut(xs[..], true)
    xs[1] = 9 // <- E0502
    return (try w)[0]
}

WrittenOptional(): Missing|Closed!int {
    var n := 1
    w: Missing|Closed!?&int = Find(&n, true)
    n = 2 // <- E0502
    if p := try w {
        return *p
    }
    return 0
}

WrittenHolder(): Missing|Closed!int {
    var n := 1
    w: Missing|Closed!Holder = Hold(&n, true)
    n = 2 // <- E0502
    return *(try w).r
}

WrittenGeneric(): Missing|Closed!int {
    var n := 1
    w: Missing|Closed!&int = Same(&n)
    n = 2 // <- E0502
    return *(try w)
}

ExclusiveRead(): Missing|Closed!int {
    var n := 1
    w: Missing|Closed!mut int = GetMut(mut n, true)
    m := n // <- E0504
    p := try w
    *p = 2
    return m
}

ExclusiveTwice(): Missing|Closed!int {
    var n := 1
    w: Missing|Closed!mut int = GetMut(mut n, true)
    q := mut n // <- E0501
    p := try w
    *p = 2
    return *q
}
