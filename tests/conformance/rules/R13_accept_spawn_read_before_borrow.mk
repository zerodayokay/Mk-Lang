// verdict: ok
// rule: R13
// note: the arguments of s.go are evaluated as a call's: the ordinary ones left to right, then the borrows, all before the task starts
struct Total {
    n: int
}

Total.Add(mut self, k: int) {
    self.n += k
}

Inc(at: mut int, by: int) {
    *at += by
}

Fill(xs: mut []int, v: int) {
    xs[0] = v
}

Look(at: &int, by: int) {
    Assert(*at >= by)
}

Spawned(sys: &System): OutOfMemory!int {
    var n := 4
    var xs := [1, 2]
    var t := Total(n: 3)
    scope s := sys.io.Scope() {
        s.go Inc(mut n, n - 3)
        s.go Fill(mut xs[..], xs[1])
        s.go t.Add(t.n)
    }
    r := mut n
    scope s := sys.io.Scope() {
        s.go Look(&*r, *r)
    }
    scope s := sys.io.Scope() {
        s.go Inc(mut *r, *r)
    }
    return n + xs[0] + t.n
}
