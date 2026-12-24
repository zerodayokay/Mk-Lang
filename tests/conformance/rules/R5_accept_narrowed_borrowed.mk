// verdict: ok
// rule: R5
// note: `if T is X` reads a value of type T only when the branch uses it: a branch that writes through a live `mut` reference and leaves the value alone, or that reads it under a shared loan or after the last use of an exclusive one, has no conflict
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

Drop(x: int) {
    _ = x
}

Set(x: mut int) {
    *x = 5
}

export Main(sys: &System): int {
    _ = sys
    return Through(1, Drop) + Shared(2, Drop) + After(3, Set, Drop)
}
