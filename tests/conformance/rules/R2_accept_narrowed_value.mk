// verdict: ok
// rule: R2
// note: inside `if T is X` a value of type T that is not plain is an X: the branch may consume, change, borrow or leave it, and a value it does not consume is still there after the branch
error Bad

linear struct Tok {
    id: int
}

Tok.Close(self) {
    Tok(..) := self
}

Untouched[T](x: T, drop: fn(T)): int {
    var n := 0
    if T is Tok {
        n = 1
    }
    drop(x)
    return n
}

ElseConsumes[T](x: T, drop: fn(T)) {
    if T is Tok {
        x.Close()
    } else {
        drop(x)
    }
}

SharedLoan[T](x: T, drop: fn(T), get: fn(&T): int): int {
    r := &x
    var n := 0
    if T is Tok {
        n = x.id + get(r)
    }
    drop(x)
    return n
}

ReturnsLoan[T](xs: mut []T): mut []T from xs {
    if T is int {
        xs[0] = 4
        return mut xs[..1]
    }
    return xs
}

FailsAfterRead[T](x: T, drop: fn(T), c: bool): Bad!int {
    if T is Tok {
        if c {
            fail Bad
        }
        n := x.id
        x.Close()
        return n
    }
    drop(x)
    return 0
}

FailsHoldingLoan[T](xs: mut []T): Bad!mut []T from xs {
    if T is int {
        if xs.Len() == 0 {
            fail Bad
        }
        return mut xs[..1]
    }
    return xs
}

Whole[T](x: T): T {
    if T is Tok {
        return x
    }
    return x
}

Assigned[T](first: T, drop: fn(T)) {
    var x: T
    if T is Tok {
        x = Tok(id: 6)
        x.Close()
        x = first
    } else {
        x = first
    }
    drop(x)
}
