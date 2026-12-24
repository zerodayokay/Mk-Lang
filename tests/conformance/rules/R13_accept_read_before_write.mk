// verdict: ok
// rule: R13
// note: the right side of an assignment is read before the target is written, and an operand before a later operand is read or moved, so a read through a reference that nothing uses again keeps no loan across them; what the target's index reads is read after the right side
struct Pair {
    a: int
    b: int
}

error Bad(a: int, b: int)

struct View {
    s: []int
    n: int
}

struct Node {
    v: int
    own: List[int]
}

Add(a: int, b: int): int {
    return a + b
}

Spend(v: int, n: Node): int {
    return v + n.v
}

Scalar(): int {
    var n := 1
    r := &n
    n = *r
    s := &n
    n = 2 + *s
    t := &n
    n = -*t
    u := &n
    n += *u
    w := mut n
    *w = 4
    n <<= *w
    return n
}

Element(i: int) {
    var xs := [3, 4]
    s := xs[..]
    xs[i] = s[1] + 1
    v := View(s: xs[..], n: 9)
    xs[0] += v.n + v.s[i]
    w := View(s: xs[..], n: 9)
    xs[1] = w.s.Len()
}

struct At {
    i: int
}

Index(q: mut int): int {
    var xs := [3, 4, 5]
    var n := 1
    r := mut n
    xs[n] = *r
    s := mut n
    xs[n] += *s
    var at := At(i: 2)
    t := mut at
    xs[at.i] = t.i
    u := mut *q
    xs[*q] = *u
    return xs[1]
}

IndexSlice(ys: mut []int) {
    var n := 1
    r := mut n
    ys[n] = -*r
}

Whole() {
    var p := Pair(a: 1, b: 2)
    r := &p
    p = *r
    s := &p
    p = Pair(a: s.b, b: s.a)
    t := mut p
    t.a = 7
    p.b = t.a
}

Reborrowed(q: mut Pair) {
    r := &*q
    *q = Pair(a: r.b, b: r.b)
}

Narrowed(xs: []int): int {
    var s := xs
    r := &s
    s = r[1..]
    return s.Len()
}

ReadAfter(): int {
    var n := 5
    r := mut n
    *r = 6
    a := Add(*r, n)
    s := mut n
    *s = 7
    b := *s + n
    t := mut n
    *t = 8
    if *t == n {
        return a + b
    }
    return 0
}

Literals(): int {
    var n := 5
    r := mut n
    *r = 6
    xs := [*r, n]
    s := mut n
    *s = 7
    p := Pair(a: *s, b: n)
    t := mut n
    *t = 8
    q := (u: *t, v: n)
    return xs[0] + p.a + q.u
}

Payload(): Bad!int {
    var n := 5
    r := mut n
    *r = 6
    fail Bad(a: *r, b: n)
}

MovedAfter(a: &Arena): int {
    x := Node(v: 1, own: List[int].New(a))
    r := &x
    return Spend(r.v, x)
}

Counted(): int {
    var n := 3
    var sum := 0
    r := mut n
    *r = 2
    for i in *r..n + 2 {
        sum += i
    }
    return sum
}
