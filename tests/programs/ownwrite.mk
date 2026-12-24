// Why: n = *r + 1 and p = Pair(a: r.b, b: r.a) read the target through a
// reference and then write it, so the values must be those of before the
// write, in every build, for a value of any size.
// What: Scalars, Swap, Large, Halves, Slots, Indexed, Order and Later print values that a write
// started too early would change. The bounds case reads past the end on the
// right side and must stop before the place's index runs.
// How: every function reads its target through a loan in the statement that
// writes it, and folds the result into digits.

struct Pair {
    a: int
    b: int
}

struct Trip {
    x: Pair
    y: Pair
}

struct Big {
    v: [64]int
}

struct Two {
    a: Big
    b: Big
}

At(calls: mut int, i: int): int {
    *calls = *calls * 10 + i + 1
    return i
}

Shout(sys: &System, i: int): WriteError!int {
    try sys.Print("index {i}\n", (i))
    return i
}

Scalars(): int {
    var n := 1
    r := &n
    n = *r + 1 // 2
    s := &n
    n = 10 - *s // 8
    t := mut n
    *t = 5
    n += *t // 10
    u := &n
    n = -*u // -10
    w := &n
    n *= *w // 100
    return n
}

Swap(): int {
    var p := Pair(a: 1, b: 2)
    r := &p
    p = Pair(a: r.b, b: r.a)
    var t := Trip(x: p, y: Pair(a: 3, b: 4))
    q := &t
    t = Trip(x: q.y, y: q.x)
    u := &t.x
    t.y = *u
    return t.x.a * 1000 + t.x.b * 100 + t.y.a * 10 + t.y.b // 3434
}

Through(q: mut Pair) {
    r := &*q
    *q = Pair(a: r.b * 2, b: r.a)
}

Large(k: int): int {
    var a := Big(v: [k; 64])
    var bs := [a, a]
    for i in 0..64 {
        a.v[i] = i * k
        bs[1].v[i] = i + k
    }
    r := &a
    a = *r
    s := &bs[1]
    bs[0] = *s
    t := &a
    bs[1] = *t
    var sum := 0
    for i in 0..64 {
        sum += a.v[i] + bs[0].v[i] * 3 + bs[1].v[i] * 5
    }
    return sum
}

// Halves swaps the two 512-byte halves of a struct in one statement: writing
// the first half before the second is read would leave both equal.
Halves(): int {
    var t := Two(a: Big(v: [1; 64]), b: Big(v: [2; 64]))
    r := &t
    t = Two(a: r.b, b: r.a)
    var sum := 0
    for i in 0..64 {
        sum += t.a.v[i] * 100 + t.b.v[i]
    }
    return sum // 64 * 201
}

Slots(): int {
    var xs := [1, 2, 3]
    s := xs[..]
    xs[0] = s[2] // 3 2 3
    t := xs[..]
    xs[1] += t[0] // 3 5 3
    u := xs[..]
    xs[2] = u[0] + u[1] // 3 5 8
    v := xs[..]
    xs = [v[2], v[1], v[0]] // 8 5 3
    return xs[0] * 100 + xs[1] * 10 + xs[2]
}

// Indexed reads the right side through a loan on what the target's index then
// reads itself.
Indexed(): int {
    var n := 1
    var xs := [7, 8, 9]
    r := mut n
    *r = 2
    xs[n] = *r // 7 8 2
    s := mut n
    *s = 0
    xs[n] += *s + 1 // 8 8 2
    t := mut n
    *t = 1
    xs[n] *= *t + 1 // 8 16 2
    return xs[0] * 1000 + xs[1] * 10 + xs[2]
}

Order(): int {
    var calls := 0
    var xs := [4, 5, 6]
    s := xs[..]
    xs[At(mut calls, 0)] = s[At(mut calls, 2)] + At(mut calls, 1)
    return calls * 100 + xs[0] * 10 + xs[1]
}

Later(): int {
    var n := 1
    r := mut n
    *r = 2
    a := *r * 10 + n // 22
    s := mut n
    *s = 3
    b := [*s, n]
    t := mut n
    *t = 4
    p := Pair(a: *t, b: n)
    return a * 10000 + b[0] * 1000 + b[1] * 100 + p.a * 10 + p.b // 223344
}

struct Lends {
    r: ?mut int
    k: int
}

struct Lent {
    a: mut int
    b: int
}

struct Tail {
    a: mut []int
    b: int
}

Holder(): int {
    var n := 4
    var x := Lends(r: some(mut n), k: 5)
    p := Lent(a: mut x.k, b: n)
    *p.a += 1
    return *p.a * 10 + p.b // 64
}

Moved(xs: mut []int): int {
    p := Tail(b: xs[0], a: xs)
    p.a[0] = 9
    return p.b * 10 + p.a[0]
}

Compound(): int {
    var n := 1
    var x := Lends(r: some(mut n), k: 4)
    r := mut x.k
    *r = 5
    x.k += *r // 10
    return x.k
}

Inc(at: mut int, by: int) {
    *at += by
}

Spawned(sys: &System): OutOfMemory!int {
    var n := 4
    scope s := sys.io.Scope() {
        s.go Inc(mut n, n * 10) // n is read before the borrow is formed
    }
    return n // 44
}

export Main(sys: &System): WriteError!void {
    var xs := [1, 2, 3]
    s := xs[..]
    if sys.args.Len() > 1 {
        xs[try Shout(sys, 0)] = s[sys.args.Len() + 1]
        return
    }
    try sys.Print("scalars {a}\nswap {b}\n", (a: Scalars(), b: Swap()))
    var p := Pair(a: 3, b: 4)
    Through(mut p)
    try sys.Print("through {a} {b}\n", (a: p.a, b: p.b))
    try sys.Print("large {a}\nhalves {b}\nslots {c}\n", (a: Large(2), b: Halves(), c: Slots()))
    try sys.Print("indexed {a}\n", (a: Indexed()))
    try sys.Print("order {a}\nlater {b}\n", (a: Order(), b: Later()))
    var ys := [3, 1]
    try sys.Print("holder {a}\nmoved {b}\n", (a: Holder(), b: Moved(mut ys)))
    spawned := Spawned(sys) else { 0 }
    try sys.Print("compound {a}\nspawned {b}\n", (a: Compound(), b: spawned))
}
