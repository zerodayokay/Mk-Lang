// Why: list.Push(list[i]) copies the element out, then borrows the list, so
// a push that grows the list and frees the old buffer must still store the
// element read before it, in every build.
// What: Grow, Once, FailingIndex, Append, FieldValue, Shared, CalledFirst and Spawned print
// the values after such calls; the bounds case reads past the end and must stop before
// Store writes.
// How: each run starts from a fresh list and prints what a wrong order would
// change: values, lengths, counts of index calls and of releases.

import std.mem

error Stop

// Tok is a resource: it must be closed once on every path.
linear struct Tok {
    n: int
}

struct Held {
    r: mut int
    v: int
}

Tok.Close(self, closed: mut int) {
    Tok(n: _) := self
    *closed += 1
}

Next(calls: mut int, stop: bool): Stop!int {
    *calls += 1
    if stop {
        fail Stop
    }
    return 0
}

At(calls: mut int, i: int): int {
    *calls += 1
    return i
}

// Grow pushes the list's last element 1,000 times: every growth moves the
// elements the next read comes from.
Grow(a: &Arena): OutOfMemory!int {
    var xs := List[int].New(a)
    try xs.Push(7)
    for i in 0..1000 {
        try xs.Push(xs[i])
        xs[i] = i
    }
    var sum := 0
    for x in &xs {
        sum += *x
    }
    return sum * 10 + xs[1000]
}

Once(a: &Arena): OutOfMemory!int {
    var xs := List[int].New(a)
    try xs.Push(4)
    try xs.Push(5)
    var calls := 0
    try xs.Push(xs[At(mut calls, 1)])
    return calls * 100 + xs.Len() * 10 + xs[2]
}

PushAt(xs: mut List[int], calls: mut int, stop: bool): Stop|OutOfMemory!void {
    try xs.Push(xs[try Next(calls, stop)])
}

FailingIndex(a: &Arena): OutOfMemory!int {
    var xs := List[int].New(a)
    try xs.Push(6)
    var calls := 0
    PushAt(mut xs, mut calls, true) else {
        calls += 10
    }
    before := xs.Len()
    PushAt(mut xs, mut calls, false) else {
        calls += 100
    }
    return calls * 1000 + before * 100 + xs.Len() * 10 + xs[1]
}

// Take appends x and closes t. When the push fails, t is still the caller's.
Take(xs: mut HeapList[int], a: &Alloc, x: int, t: Tok, closed: mut int): OutOfMemory!void {
    try xs.Push(a, x)
    t.Close(closed)
}

// Append pushes the list's own last element until the picked request
// fails, and gives the length, the first and last elements and the counts.
// A failed push leaves the list as it was.
Append(heap: &Alloc, at: int): (len: int, first: int, last: int, closed: int, failed: int) {
    f := mem.Failing.New(heap, at)
    a := f.Alloc()
    var xs := HeapList[int].New(a)
    var closed := 0
    var failed := 0
    xs.Push(a, 3) else {
        failed += 1
    }
    for i in 0..40 {
        if xs.Len() == 0 {
            break
        }
        t := Tok(n: i)
        Take(mut xs, a, xs[xs.Len() - 1], t, mut closed) else {
            t.Close(mut closed)
            failed += 1
            break
        }
    }
    n := xs.Len()
    var first := 0
    var last := 0
    if n > 0 {
        first = xs[0]
        last = xs[n - 1]
    }
    xs.Free(a)
    return (len: n, first, last, closed, failed)
}

FieldValue(): int {
    var xs := [1, 2]
    s := xs[..]
    h := Held(r: mut xs[0], v: s[1])
    *h.r = h.v + 5
    return xs[0]
}

Shared(): int {
    var n := 5
    r := mut n
    *r = 6
    return Sum(*r, &n)
}

Sum(a: int, b: &int): int {
    return a + *b
}

// CalledFirst calls a function value that an argument of the call replaces.
CalledFirst(): int {
    var f: fn(int): int = Twice
    return f(Replace(mut f)) * 100 + f(10)
}

Twice(x: int): int {
    return x * 2
}

Thrice(x: int): int {
    return x * 3
}

Replace(f: mut fn(int): int): int {
    *f = Thrice
    return 10
}

// Spawned starts a task on an element whose index another argument changes.
Spawned(io: Io): int {
    var xs := [0, 0]
    var i := 0
    scope s := io.Scope() {
        s.go AddTo(mut xs[i], Bump(mut i))
    }
    return xs[0] * 10 + xs[1]
}

AddTo(at: mut int, by: int) {
    *at += by
}

Bump(i: mut int): int {
    *i += 1
    return 5
}

Store(xs: mut List[int], x: int, out: mut Writer): WriteError!void {
    try out.Str("stored\n")
    xs[0] = x
}

export Main(sys: &System): WriteError|OutOfMemory!void {
    if sys.args.Len() > 1 {
        var xs := List[int].New(sys.arena)
        try xs.Push(1)
        try sys.Print("before {n}\n", (n: xs.Len()))
        var out := sys.Stdout()
        try Store(mut xs, xs[sys.args.Len()], mut out)
        return
    }
    try sys.Print(
        "grow {a}\nonce {b}\nindex {c}\n",
        (a: try Grow(sys.arena), b: try Once(sys.arena), c: try FailingIndex(sys.arena)),
    )
    try sys.Print("fields {a}\nshared {b}\n", (a: FieldValue(), b: Shared()))
    try sys.Print("called {a}\nspawned {b}\n", (a: CalledFirst(), b: Spawned(sys.io)))
    for at in -1..3 {
        r := Append(sys.heap.Alloc(), at)
        try sys.Print(
            "fail {at}: {len} {first} {last} closed {closed} failed {failed}\n",
            (at, len: r.len, first: r.first, last: r.last, closed: r.closed, failed: r.failed),
        )
    }
}
