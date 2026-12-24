// Why: inside `if T is X` a value that is not plain is handed to the branch
// and back, so a change, a move or a cleanup in the branch must act on the one
// value there is, in every build.
// What: one generic function per use of such a value: consumed, changed,
// borrowed, left alone, under a nested test, in a loop, with a defer or an
// onerr, returned to the caller by a failure, and evaluated at compile time.
// How: Tok closes into a counter, so a value released twice or never shows in
// the count, and each result is made of the numbers the values carry.

error Bad

linear struct Tok {
    id: int
    log: mut int
}

linear struct Num {
    id: int
}

linear struct Big {
    v: [40]int
}

struct Own {
    id: int
    c: Cell[int]
}

struct Ref {
    m: mut int
}

struct Pair {
    a: int
    b: int
}

Tok.Close(self) {
    Tok(id: n, log: log) := self
    *log = *log * 10 + n
}

Num.Take(self): int {
    Num(id: n) := self
    return n
}

Num.Add(mut self, n: int) {
    self.id += n
}

Big.Sum(self): int {
    Big(v) := self
    var sum := 0
    for x in v {
        sum += x
    }
    return sum
}

CloseTok(x: Tok) {
    x.Close()
}

TakeNum(x: Num): int {
    return x.Take()
}

DropNum(x: Num) {
    _ = x.Take()
}

SumBig(x: Big): int {
    return x.Sum()
}

LoadOwn(x: Own): int {
    return x.c.Load() * 10 + x.id
}

AddRef(x: Ref) {
    *x.m += 100
}

MakeNum(n: int): Num {
    return Num(id: n)
}

Consumed[T](x: T, drop: fn(T)): int {
    if T is Tok {
        n := x.id
        x.Close()
        return n
    }
    drop(x)
    return 0
}

Left[T](x: T, drop: fn(T)): int {
    var n := 0
    if T is Tok {
        n = x.id + 1
    }
    drop(x)
    return n
}

OnePath[T](x: T, take: fn(T): int, c: bool): int {
    if T is Num {
        if c {
            return x.Take() * 2
        }
    }
    return take(x)
}

Changed[T](var x: T, take: fn(T): int): int {
    if T is Num {
        x.id += 1
        x.Add(20)
        n := x.Take()
        x = Num(id: n + 300)
    }
    return take(x)
}

Large[T](var x: T, sum: fn(T): int, c: bool): int {
    var n := 0
    if T is Big {
        n = x.v[3]
        x.v[4] += 7
        if c {
            return n + x.Sum()
        }
    }
    return n + sum(x)
}

// LargeKept leaves a parameter that is not var, and larger than a register.
LargeKept[T](x: T, sum: fn(T): int): int {
    var n := 0
    if T is Big {
        n = x.v[3] * 1000
    }
    return n + sum(x)
}

InCell[T](x: T, load: fn(T): int): int {
    if T is Own {
        x.c.Store(5)
    }
    return load(x)
}

ThroughRef[T](x: T, drop: fn(T)) {
    if T is Ref {
        *x.m += 10
    }
    drop(x)
}

Nested[T, U](x: T, y: U, drop_t: fn(T), drop_u: fn(U)): int {
    if T is Num {
        if U is Num {
            return x.Take() * 10 + y.Take()
        }
        n := x.Take()
        drop_u(y)
        return n
    }
    drop_t(x)
    drop_u(y)
    return 0
}

Chain[T, U](x: T, drop: fn(T)): int {
    if T is U {
        if U is Num {
            return x.Take()
        }
    }
    drop(x)
    return 0
}

InLoop[T](x: T, take: fn(T): int): int {
    var n := 0
    for i in 0..4 {
        if T is Num {
            n += x.id
            if i == 2 {
                break
            }
            continue
        }
        n += 100
    }
    return n * 10 + take(x)
}

Deferred[T](x: T, drop: fn(T)): int {
    if T is Tok {
        defer x.Close()
        return x.id
    }
    drop(x)
    return 0
}

DeferredOutside[T](x: T, drop: fn(T)): int {
    defer drop(x)
    if T is Tok {
        return x.id
    }
    return 0
}

Check(c: bool): Bad!void {
    if c {
        fail Bad
    }
}

OnFailure[T](make: fn(int): T, take: fn(T): int, seen: mut int, c: bool): Bad!int {
    x := make(4)
    onerr {
        *seen += take(x)
    }
    if T is Num {
        try Check(c)
        return x.Take()
    }
    return take(x)
}

OnFailureInside[T](make: fn(int): T, take: fn(T): int, seen: mut int, c: bool): Bad!int {
    x := make(4)
    if T is Num {
        onerr {
            *seen += x.Take()
        }
        try Check(c)
        return x.Take()
    }
    return take(x)
}

GivenBack[T](x: T, take: fn(T): int, c: bool): Bad!int {
    if T is Num {
        if c {
            fail Bad
        }
        return x.Take()
    }
    return take(x)
}

Optional[T](x: ?T, take: fn(T): int): int {
    if T is Num {
        n := x else { return -1 }
        return n.Take() + 1
    }
    t := x else { return -2 }
    return take(t)
}

First[T](xs: mut []T): mut []T from xs {
    if T is int {
        xs[0] = 4
        return mut xs[..1]
    }
    return xs
}

WriteThrough[T: Plain](var x: T, get: fn(&T): int): int {
    m := mut x
    if T is int {
        *m = 4
    }
    return get(&x)
}

WriteBeside[T: Plain](var x: T): int {
    if T is Pair {
        r := &x.b
        x.a = 5
        n := *r
        x = Pair(a: x.b, b: x.a)
        return n * 100 + x.a * 10 + x.b
    }
    return 0
}

GetInt(x: &int): int {
    return *x
}

const Taken: int = Changed(Num(id: 8), TakeNum)

export Main(sys: &System): WriteError!void {
    var log := 0
    a := Consumed(Tok(id: 1, log: mut log), CloseTok)
    b := Left(Tok(id: 2, log: mut log), CloseTok)
    c := Deferred(Tok(id: 3, log: mut log), CloseTok)
    d := DeferredOutside(Tok(id: 4, log: mut log), CloseTok)
    try sys.Print("closed {log}: {a} {b} {c} {d}\n", (log, a, b, c, d))
    e := OnePath(Num(id: 3), TakeNum, true)
    f := OnePath(Num(id: 3), TakeNum, false)
    g := Changed(Num(id: 1), TakeNum)
    try sys.Print("one path {e} {f}, changed {g} {k}\n", (e, f, g, k: Taken))
    h := Large(Big(v: [1; 40]), SumBig, true)
    i := Large(Big(v: [2; 40]), SumBig, false)
    j := LargeKept(Big(v: [3; 40]), SumBig)
    try sys.Print("large {h} {i} {j}\n", (h, i, j))
    var z := 1
    ThroughRef(Ref(m: mut z), AddRef)
    l := InCell(Own(id: 3, c: Cell.New(1)), LoadOwn)
    try sys.Print("cell {l}, reference {z}\n", (l, z))
    m := Nested(Num(id: 4), Num(id: 5), DropNum, DropNum)
    n := Chain[Num, Num](Num(id: 6), DropNum)
    o := InLoop(Num(id: 2), TakeNum)
    try sys.Print("nested {m}, chain {n}, loop {o}\n", (m, n, o))
    var seen := 0
    p := OnFailure(MakeNum, TakeNum, mut seen, true) else { 7 }
    q := OnFailure(MakeNum, TakeNum, mut seen, false) else { 7 }
    r := OnFailureInside(MakeNum, TakeNum, mut seen, true) else { 7 }
    s := OnFailureInside(MakeNum, TakeNum, mut seen, false) else { 7 }
    try sys.Print("failure {p} {q} {r} {s}, released {seen}\n", (p, q, r, s, seen))
    kept := Num(id: 9)
    t := GivenBack(kept, TakeNum, true) else { kept.Take() + 100 }
    u := Optional(some(Num(id: 1)), TakeNum)
    var xs := [1, 2]
    v := First(mut xs[..]).Len()
    try sys.Print("given back {t}, optional {u}, slice {v} {w}\n", (t, u, v, w: xs[0]))
    x := WriteThrough(1, GetInt)
    y := WriteBeside(Pair(a: 1, b: 2))
    try sys.Print("plain {x} {y}\n", (x, y))
}
