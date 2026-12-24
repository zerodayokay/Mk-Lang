// verdict: reject E0502
// note: VAL-assign-literal with the new value built in a local and moved over h
struct Hold {
    r: ?mut int
    e: Pay
}

enum Pay {
    R(r: &int)
    N(n: int)
}

IntOf(e: mut Pay): ?mut int from e {
    match e {
        Pay.N(n) {
            return some(n)
        }
        Pay.R(r: _) {
            return none
        }
    }
}

export Main(sys: &System): int {
    g := 7
    var h := Hold(r: none, e: Pay.N(n: 1))
    q := Hold(r: IntOf(mut h.e), e: Pay.R(r: &g))
    h = q // <- E0502
    match mut h.r {
        some(p) {
            **p = 4096
        }
        none {
        }
    }
    match h.e {
        Pay.R(r) {
            return *r
        }
        Pay.N(n: _) {
            return 0
        }
    }
}
