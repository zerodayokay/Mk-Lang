// verdict: reject E0401 E0504
// rule: R13
// note: reading an operand before a borrow or a move does not end a loan that is used again, and an operand written after a move is a use after it, whichever field is declared first
struct Holder {
    r: mut int
    k: int
}

struct Pair {
    a: mut int
    b: int
}

struct First {
    a: mut []int
    b: int
}

struct Last {
    b: int
    a: mut []int
}

HolderUsedAgain(): int {
    var n := 4
    var x := Holder(r: mut n, k: 5)
    p := Pair(a: mut x.k, b: n) // <- E0504
    *p.a = 3
    *x.r = 1
    return p.b
}

MovedFirst(xs: mut []int): int {
    p := First(a: xs, b: xs[0]) // <- E0401
    return p.b + p.a.Len()
}

MovedFirstDeclaredLast(xs: mut []int): int {
    p := Last(a: xs, b: xs[0]) // <- E0401
    return p.b + p.a.Len()
}

UsedAfter(xs: mut []int): int {
    p := First(b: xs[0], a: xs)
    return p.b + xs.Len() // <- E0401
}
