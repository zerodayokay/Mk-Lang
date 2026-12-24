// verdict: reject E0502
// note: h is replaced by a literal that borrows the payload of h.e; accepted, the store through h.r writes 4096 over the reference h.e now holds, and *r reads that address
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
    h = Hold(r: IntOf(mut h.e), e: Pay.R(r: &g)) // <- E0502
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
