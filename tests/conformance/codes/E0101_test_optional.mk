// verdict: reject E0101
// needs: types
// note: an optional has its own tests, and a test of an E!T names the error or the value it asks about
error Bad

Get(n: int): Bad!int {
    if n < 0 { fail Bad }
    return n
}

Ask(o: ?int): bool {
    a := o is none // <- E0101
    b := o is some(_) // <- E0101
    if o is some(x) { // <- E0101
        return x > 1
    }
    c := Get(1) is ok(_) // <- E0101
    d := Get(1) is err(_) // <- E0101
    return a && b && c && d
}
