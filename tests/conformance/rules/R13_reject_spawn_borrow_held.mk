// verdict: reject E0501 E0504
// rule: R13
// note: a borrow passed to a task is held until the scope ends, and two exclusive borrows of one spawn conflict as they do in a call
Inc(at: mut int, by: int) {
    *at += by
}

Both(a: mut int, b: mut int) {
    *a += *b
}

ReadAfter(sys: &System): OutOfMemory!int {
    var n := 4
    var m := 0
    scope s := sys.io.Scope() {
        s.go Inc(mut n, n)
        m = n // <- E0504
    }
    return m
}

SecondSpawn(sys: &System): OutOfMemory!int {
    var n := 4
    var m := 0
    scope s := sys.io.Scope() {
        s.go Inc(mut n, n)
        s.go Inc(mut m, n) // <- E0504
    }
    return n + m
}

Twice(sys: &System): OutOfMemory!int {
    var n := 4
    scope s := sys.io.Scope() {
        s.go Both(mut n, mut n) // <- E0501
    }
    return n
}
