// verdict: ok
// rule: R5
// note: `if T is X` reads a value of type T only when the branch uses it: a branch that writes through a live `mut` reference and leaves the value alone, or that reads it under a shared loan or after the last use of an exclusive one, has no conflict; a write there is one only with a loan that is used after it, on the part written
Through[T](var x: T, drop: fn(T)): int {
    m := mut x
    if T is int {
        *m = 3
        return *m
    }
    drop(x)
    return 0
}

Shared[T](x: T, drop: fn(T)): int {
    r := &x
    if T is int {
        return x + *r
    }
    drop(x)
    return 0
}

After[T](var x: T, set: fn(mut T), drop: fn(T)): int {
    set(mut x)
    if T is int {
        return x
    }
    drop(x)
    return 0
}

struct W[T] {
    a: T
    b: int
}

ThroughPlain[T: Plain](var x: T, get: fn(&T): int): int {
    m := mut x
    if T is int {
        *m = 4
    }
    return get(&x)
}

OtherField[T: Plain](var x: W[T]): int {
    r := mut x.b
    if T is int {
        *r = 5
        return *r
    }
    return 0
}

WriteBeside[T: Plain](var x: W[T]): int {
    r := &x.b
    if T is int {
        x.a = 5
        return *r + x.a
    }
    return 0
}

WriteAfter[T: Plain](var x: T): int {
    r := &x
    if T is int {
        x += *r
        s := &x
        x = *s + 1
        return x
    }
    return 0
}

WriteFromLoan[T: Plain](var x: T): int {
    r := &x
    if T is int {
        x = *r + 1
        return x
    }
    return 0
}

FieldFromLoan[T: Plain](var x: W[T]): int {
    r := &x
    if T is int {
        x.a += r.b
        return x.a
    }
    return 0
}

Copied[T: Plain](x: T): int {
    r := &x
    if T is int {
        var y: T = x
        y += 1
        return *r + y
    }
    return 0
}

Get(x: &int): int {
    return *x
}

Drop(x: int) {
    _ = x
}

Set(x: mut int) {
    *x = 5
}

export Main(sys: &System): int {
    _ = sys
    a := Through(1, Drop) + Shared(2, Drop) + After(3, Set, Drop)
    b := ThroughPlain(1, Get) + OtherField(W[int](a: 1, b: 2)) + WriteBeside(W[int](a: 1, b: 2))
    c := WriteFromLoan(1) + FieldFromLoan(W[int](a: 1, b: 2))
    return a + b + c + WriteAfter(1) + Copied(1)
}
