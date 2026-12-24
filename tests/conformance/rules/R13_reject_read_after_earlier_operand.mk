// verdict: reject E0401 E0504
// rule: R13
// note: an operand that is read early, because a later borrow or read needs its loan ended, is still read after the operands before it: a moved holder is a use after move, and an earlier read meets the loan
struct Held {
    xs: mut []int
    k: int
}

Give(h: Held, m: &int, v: int): int {
    return h.k + *m + v
}

Held.Give(self, m: &int, v: int): int {
    return self.k + *m + v
}

Bump(a: int, m: mut int, b: int): int {
    *m += 1
    return a + b
}

struct Three {
    f0: mut int
    f1: mut int
    f2: int
}

struct Back {
    v: int
    h: Held
}

Argument(): int {
    b := 4
    var a := [1, 2]
    h := Held(xs: mut a, k: 2)
    return Give(h, &b, h.k) // <- E0401
}

Next(): int {
    return 3
}

GiveLast(h: Held, a: int, b: int): int {
    return h.k + a + b
}

Tail(h: Held, a: int, b: int): int {
    become GiveLast(h, h.k, Next()) // <- E0401
}

Element(): int {
    b := 4
    var a := [1, 2]
    h := Held(xs: mut a, k: 2)
    return Give(h, &b, h.xs[0]) // <- E0401
}

Receiver(): int {
    b := 4
    var a := [1, 2]
    h := Held(xs: mut a, k: 2)
    return h.Give(&b, h.k) // <- E0401
}

Field(): int {
    var n := 1
    var z := 2
    r := mut n
    s := Three(f0: mut z, f1: r, f2: *r) // <- E0401
    *s.f1 += 1
    return *s.f0 + s.f2
}

EarlierRead(): int {
    var n := 1
    var z := 2
    r := mut n
    return Bump(n, mut z, *r) // <- E0504
}

// Declared: v is declared before h, and read after it.
Declared(): int {
    var a := [1, 2]
    h := Held(xs: mut a, k: 2)
    b := Back(h: h, v: h.k) // <- E0401
    return b.v
}

// Shared: r keeps w's exclusive loan.
Shared(): int {
    var n := 1
    var z := 2
    w := mut n
    r := &*w
    return Bump(n, mut z, *r) // <- E0504
}
