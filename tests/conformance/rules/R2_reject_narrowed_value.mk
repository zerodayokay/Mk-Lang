// verdict: reject E0401 E0402 E0405 E0406 E0411 E0503 E0505
// rule: R2
// note: inside `if T is X` a value that is not plain is the value it was before, so what the branch does to it holds after the branch: it is consumed once on every path, and by the rules of a value of type X
error Bad

linear struct Tok {
    id: int
}

struct Own {
    id: int
    c: Cell[int]
}

struct Ref[T] {
    a: T
    m: mut int
}

Tok.Close(self) {
    Tok(..) := self
}

Check(c: bool): Bad!void {
    if c {
        fail Bad
    }
}

LeftOver[T](x: T, drop: fn(T)): int { // <- E0402
    if T is Tok {
        return 3
    }
    drop(x)
    return 0
}

OnePath[T](x: T, drop: fn(T), c: bool): int { // <- E0402
    if T is Tok {
        if c {
            x.Close()
        }
        return 3
    }
    drop(x)
    return 0
}

Twice[T](x: T, drop: fn(T)) {
    if T is Tok {
        x.Close()
        x.Close() // <- E0401
        return
    }
    drop(x)
}

AfterBranch[T](x: T, drop: fn(T)) { // <- E0402
    if T is Tok {
        x.Close()
    }
    drop(x) // <- E0401
}

InLoop[T](x: T, drop: fn(T)) { // <- E0402
    for _ in 0..3 {
        if T is Tok {
            x.Close() // <- E0405
        }
    }
    drop(x)
}

Overwritten[T](var x: T, drop: fn(T)) {
    if T is Tok {
        x = Tok(id: 1) // <- E0402
    }
    drop(x)
}

Deferred[T](x: T, drop: fn(T)) { // <- E0402
    defer drop(x)
    if T is Tok {
        x.Close() // <- E0406
    }
}

BeforeFailure[T](x: T, drop: fn(T), c: bool): Bad!void {
    if T is Tok {
        x.Close() // <- E0411
        try Check(c)
        return
    }
    drop(x)
}

ChangedBeforeFailure[T](var x: T, drop: fn(T), c: bool): Bad!void {
    if T is Tok {
        x.id = 7 // <- E0411
    }
    try Check(c)
    drop(x)
}

SharedCell[T](x: T, drop: fn(T), get: fn(&T): int): int {
    r := &x
    if T is Own { // <- E0503
        x.c.Store(5)
        return get(r)
    }
    drop(x)
    return 0
}

Outlives[T](x: T, drop: fn(T)): int {
    k := 1
    var r := &k
    if T is Tok {
        r = &x.id // <- E0505
    }
    n := *r
    drop(x)
    return n
}

Reborrowed[T](x: Ref[T], other: mut int, drop: fn(Ref[T])) {
    var p := other
    if T is Tok {
        p = mut *x.m
    } // <- E0503
    *x.m = 5
    *p = 6
    drop(x)
}
