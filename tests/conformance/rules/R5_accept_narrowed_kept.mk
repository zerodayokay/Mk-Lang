// verdict: ok
// rule: R5
// note: inside `if T is X` a value that holds a T and is not plain is not copied: it is the value itself, so the branch may read it beside a loan on it, keep a loan it takes there past the branch, and leave it to a later `become`
struct Held[T] {
    a: T
    m: mut int
    w: int
    v: [20]int
}

// Again reads a slice in the branch and passes it on in a tail call.
Again[T: Plain](xs: mut []T, n: int): int {
    if n == 0 {
        return xs.Len()
    }
    if T is int {
        if xs.Len() == 0 {
            return 1
        }
    }
    become Again(xs, n - 1)
}

// AgainLarge does the same with a struct larger than a register.
AgainLarge[T: Plain](x: Held[T], n: int): int {
    var k := n
    if T is int {
        k += x.v[3]
        *x.m += 1
    }
    if k > 100 {
        return *x.m
    }
    become AgainLarge(x, k + 1)
}

InLoop[T: Plain](a: &Alloc, x: T, get: fn(&T): int): OutOfMemory!int {
    var l := HeapList[T].New(a)
    onerr l.Free(a)
    try l.Push(a, x)
    try l.Push(a, x)
    var n := 0
    for v in &l {
        if T is int {
            if l.Len() > 1 {
                n += 1
            }
        }
        n += get(v)
    }
    l.Free(a)
    return n
}

BesideView[T: Plain](sys: &System, x: T, get: fn(&T): int): OutOfMemory!int {
    var l := List[T].New(sys.arena)
    try l.Push(x)
    s := l[..]
    var n := 2
    if T is int {
        n += l.Len()
    }
    return n + get(&s[0])
}

ViewKept[T: Plain](a: &Alloc, x: T, e: []T, get: fn(&T): int): OutOfMemory!int {
    var l := HeapList[T].New(a)
    onerr l.Free(a)
    try l.Push(a, x)
    var s := e
    if T is int {
        s = l[..]
    }
    n := get(&s[0])
    l.Free(a)
    return n
}

Bump[T: Plain + Send + Share](c: &Chan[T], n: mut int) {
    _ = c
    *n += 1
}

BesideTask[T: Plain + Send + Share](io: Io, a: &Alloc, x: T): OutOfMemory!int {
    var n := 0
    c := try Chan[T].New(a, 4)
    scope s := io.Scope() {
        s.go Bump(&c, mut n)
        if T is int {
            c.Close()
        }
    }
    _ = x
    c.Free(a)
    return n
}

FieldKept[T: Plain](x: Held[T]): int {
    var p := &x.v[0]
    if T is int {
        p = &x.w
    }
    return *p
}

ReborrowKept[T: Plain](x: Held[T]): int {
    var z := 0
    var p := mut z
    if T is int {
        *x.m += 1
        p = mut *x.m
    }
    return *p
}

BesideReborrow[T: Plain](x: Held[T]): int {
    p := mut *x.m
    if T is int {
        *p = 5 + x.w
    }
    *p += 1
    return *p
}

Get(x: &int): int {
    return *x
}

export Main(sys: &System): OutOfMemory!int {
    a := sys.heap.Alloc()
    var xs := [1, 2, 3]
    Assert(Again(mut xs[..], 100) == 3)
    var m := 0
    Assert(AgainLarge(Held[int](a: 1, m: mut m, w: 1, v: [2; 20]), 0) == 34)
    Assert(try InLoop(a, 4, Get) == 10)
    Assert(try BesideView(sys, 1, Get) == 4)
    e := [1]
    Assert(try ViewKept(a, 7, e[..], Get) == 7)
    Assert(try BesideTask(sys.io, a, 1) == 1)
    m = 1
    Assert(FieldKept(Held[int](a: 1, m: mut m, w: 9, v: [2; 20])) == 9)
    Assert(ReborrowKept(Held[int](a: 1, m: mut m, w: 1, v: [2; 20])) == 2)
    Assert(BesideReborrow(Held[int](a: 1, m: mut m, w: 1, v: [2; 20])) == 7)
    return 0
}
