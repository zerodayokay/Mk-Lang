// verdict: reject E0504
// rule: R5
// rule: R13
// note: a value moved into a literal holds its loans while the later fields are read, in every form that joins values
struct Pair {
    f: mut int
    v: int
}

struct Of2[T] {
    f: mut int
    v: T
}

struct Spot {
    x: int
    y: int
}

enum Either {
    Both(f: mut int, v: int)
    Neither
}

Of(a: mut int): mut int from a {
    return a
}

Struct() {
    var n := 1
    p := Pair(f: Of(mut n), v: n) // <- E0504
    *p.f = 2
}

Shorthand() {
    var v := 1
    f := Of(mut v)
    p := Pair(f, v) // <- E0504
    *p.f = 2
}

Generic() {
    var n := 1
    p := Of2[int](f: Of(mut n), v: n) // <- E0504
    *p.f = 2
}

Record() {
    var n := 1
    r := (f: Of(mut n), v: n) // <- E0504
    *r.f = 2
}

Enum() {
    var n := 1
    e := Either.Both(f: Of(mut n), v: n) // <- E0504
    _ = e
}

Prefix() {
    var q := Spot(x: 1, y: 2)
    p := Of2[Spot](f: Of(mut q.x), v: q) // <- E0504
    *p.f = 2
}

Take2(p: Pair) {
    *p.f = p.v
}

Argument() {
    var n := 1
    Take2(Pair(f: Of(mut n), v: n)) // <- E0504
}

Result(n: mut int): Pair from n {
    return Pair(f: Of(n), v: *n) // <- E0504
}
