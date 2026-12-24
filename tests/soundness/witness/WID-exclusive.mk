// verdict: reject E0502
// note: w, a widened result, holds the exclusive reference IntOf made into the payload of e; replacing e while w is live lets the write through p forge the reference the new payload holds
error Missing
error Closed

enum Pay {
    R(r: &int)
    N(n: int)
}

IntOf(e: mut Pay): Missing!mut int from e {
    match e {
        Pay.N(n) {
            return n
        }
        Pay.R(r: _) {
            fail Missing
        }
    }
}

export Main(sys: &System): Missing|Closed!int {
    _ = sys
    g := 7
    var e := Pay.N(n: 1)
    w: Missing|Closed!mut int = IntOf(mut e)
    e = Pay.R(r: &g) // <- E0502
    p := try w
    *p = 4096
    match e {
        Pay.R(r) {
            return *r
        }
        Pay.N(n: _) {
            return 0
        }
    }
}
