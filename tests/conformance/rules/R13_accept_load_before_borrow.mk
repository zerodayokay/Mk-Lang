// verdict: ok
// rule: R13
// note: an operand read through a reference, or out of a value that holds loans, is read at its own position, so a later borrow of the same place meets no loan when nothing uses the reference again; slice bounds are read before their borrow too
struct View {
    s: []int
    n: int
}

struct Mark {
    at: &int
    n: int
}

struct Shown {
    v: int
    r: &int
}

struct Held {
    r: mut int
    v: int
}

MakeView(s: []int): View from s {
    return View(s: s, n: 9)
}

Sum(a: int, b: &int): int {
    return a + *b
}

Set(a: int, b: mut int) {
    *b = a
}

Deref(): int {
    var n := 5
    r := mut n
    *r = 6
    return Sum(*r, &n)
}

Element(): int {
    var xs := [3, 4]
    s := mut xs[..]
    s[0] = 6
    return Sum(s[0], &xs[1])
}

Shared(): int {
    var n := 5
    r := mut n
    *r = 6
    x := Shown(v: *r, r: &n)
    return x.v + *x.r
}

Exclusive() {
    var xs := [3, 4]
    s := xs[..]
    x := Held(r: mut xs[0], v: s[1])
    *x.r = x.v
}

Record() {
    var xs := [3, 4]
    s := xs[..]
    x := (r: mut xs[0], v: s[1])
    *x.r = x.v
}

FieldOfView() {
    var xs := [3, 4]
    v := MakeView(xs[..])
    Set(v.n, mut xs[0])
    Set(MakeView(xs[..]).n, mut xs[1])
}

Bounds() {
    var xs := [1, 4, 5]
    s := xs[..]
    t := mut xs[s[0]..]
    t[0] = 8
}

Spawned(io: Io) {
    var xs := [3, 4]
    s := xs[..]
    scope t := io.Scope() {
        t.go Set(s[1], mut xs[0])
    }
}

PushMark(xs: mut List[int]): OutOfMemory!void {
    m := Mark(at: &xs[0], n: 41)
    try xs.Push(m.n)
}
