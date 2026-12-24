// verdict: ok
// rule: R5
// rule: R13
// note: a literal's later field may read what no earlier value borrows, and an assigned value may borrow a place it does not replace
struct Pair {
    f: mut int
    v: int
}

struct Spot {
    x: int
    y: int
}

struct Node {
    f: ?mut int
    v: int
}

Of(a: mut int): mut int from a {
    return a
}

At(a: &int): &int from a {
    return a
}

Bump(a: mut int): int {
    *a += 1
    return *a
}

// The borrow form is formed after n is read (R13).
BorrowLast() {
    var n := 1
    p := Pair(f: mut n, v: n)
    *p.f = p.v
}

ReadFirst() {
    var n := 1
    p := Pair(v: n, f: Of(mut n))
    *p.f = p.v
}

Others() {
    var n := 1
    m := 2
    var q := Spot(x: 1, y: 2)
    a := Pair(f: Of(mut n), v: m)
    b := Pair(f: Of(mut q.x), v: q.y)
    *a.f = b.v
    *b.f = a.v
}

DeadLoan() {
    var n := 1
    var m := 2
    var x := mut n
    x = mut m
    p := Pair(f: x, v: n)
    *p.f = p.v
}

Shared() {
    n := 1
    r := (a: At(&n), b: At(&n), c: n)
    _ = *r.a + *r.b + r.c
}

NoReference() {
    var n := 1
    q := Spot(x: Bump(mut n), y: n)
    _ = q
}

Cursor(xs: mut []int) {
    var c := mut xs[..]
    for c.Len() > 1 {
        c[0] = 0
        c = mut c[1..]
    }
}

Elsewhere() {
    var n := 1
    var p := Node(f: none, v: 1)
    p = Node(f: some(Of(mut n)), v: 2)
    _ = p
}
