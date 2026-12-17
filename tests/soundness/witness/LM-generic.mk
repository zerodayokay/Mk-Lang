// verdict: reject E0408
// note: a field of a type parameter matched by `_` in a by-value match (b: _). An unbounded parameter may be linear, so check rejects b: _ with E0408. Accepted, Get[Res, Res] would drop b's Res unconsumed.
struct S[A, B] {
    a: ?A
    b: B
}

Get[A, B](s: S[A, B]): ?A {
    return match s {
        S(a: some(x), b: _) { some(x) } // <- E0408
        S(a: none, b: _) { none }       // <- E0408
    }
}
