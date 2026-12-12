// verdict: reject E0505
// prelude: no
ReadNumber(x: &int) {
    Assert(*x == 7)
}

Bad(sys: &System) {
    scope s := sys.io.Scope() {
        {
            x := 7
            s.go ReadNumber(&x) // <- E0505
        }
    }
}
