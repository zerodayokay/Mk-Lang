// verdict: reject E0504
// note: a task writes x through `mut x` while the branch copies x as a Pay: the copy may take the tag of one value and the payload of the other, and read an integer as a reference
enum Pay {
    R(r: &int)
    N(n: int)
}

Flip[T: Send](p: mut T, f: fn(mut T)) {
    f(p)
}

FlipPay(p: mut Pay) {
    for i in 0..1000000 {
        *p = Pay.N(n: i + 4096)
        *p = Pay.R(r: &K)
    }
}

const K: int = 7

F[T: Send](io: Io, var x: T, f: fn(mut T), d: fn(T)): int {
    scope s := io.Scope() {
        s.go Flip(mut x, f)
        if T is Pay { // <- E0504
            match x {
                Pay.R(r: q) { return *q }
                Pay.N(n: k) { return k }
            }
        }
    }
    d(x)
    return 0
}

Drop(x: Pay) {
    _ = x
}

export Main(sys: &System): int {
    return F(sys.io, Pay.N(n: 1), FlipPay, Drop)
}
