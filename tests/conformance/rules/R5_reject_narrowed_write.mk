// verdict: reject E0501 E0502 E0503
// rule: R5
// note: inside `if T is X` a value of type T is still the value it was: assigning it, a part of it, borrowing it `mut` or moving it there conflicts with a loan taken before the branch and used later
struct V {
    a: int
    b: [2]int
}

struct W[T] {
    a: T
    b: int
}

linear struct Tok {
    id: int
}

Tok.Close(self) {
    Tok(..) := self
}

Set(x: mut int) {
    *x = 5
}

Apply(const f: fn()) {
    f()
}

Assigned[T](var x: T, drop: fn(T)): int {
    m := mut x
    if T is int {
        x = 9 // <- E0502
        *m = 3
        return x
    }
    drop(x)
    return 0
}

Shared[T: Plain](var x: T): int {
    r := &x
    if T is int {
        x = 9 // <- E0502
        return *r
    }
    return 0
}

Compound[T: Plain](var x: T): int {
    r := &x
    if T is int {
        x += 9 // <- E0502
        return *r
    }
    return 0
}

Lent[T: Plain](var x: T): int {
    r := &x
    if T is int {
        Set(mut x) // <- E0501
        return *r
    }
    return 0
}

Captured[T: Plain](var x: T): int {
    r := &x
    if T is int {
        Apply(fn() { // <- E0501
            x = 9
        })
        return *r
    }
    return 0
}

Field[T: Plain](var x: T): int {
    r := &x
    if T is V {
        x.a = 4 // <- E0502
        return r.a
    }
    return 0
}

Element[T: Plain](var x: T): int {
    r := &x
    if T is V {
        x.b[1] = 4 // <- E0502
        return r.b[1]
    }
    return 0
}

LentField[T: Plain](var x: W[T]): int {
    r := &x.b
    if T is int {
        x.b = 5 // <- E0502
        return *r + x.a
    }
    return 0
}

InLoop[T: Plain](var x: T): int {
    r := &x
    var n := 0
    if T is int {
        for i in 0..3 {
            n += *r
            if i > 0 {
                x = i // <- E0502
            }
        }
    }
    return n
}

AfterBranch[T: Plain](var x: T, get: fn(&T): int): int {
    r := &x
    if T is int {
        x = 9 // <- E0502
    }
    return get(r)
}

Chain[T: Plain, U: Plain](var x: T): int {
    r := &x
    if T is U {
        if U is int {
            x = 9 // <- E0502
            return *r
        }
    }
    return 0
}

Moved[T](x: T, drop: fn(T), get: fn(&T): int): int {
    r := &x
    if T is Tok {
        x.Close() // <- E0503
        return get(r)
    }
    drop(x)
    return 0
}
