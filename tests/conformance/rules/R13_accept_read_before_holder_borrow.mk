// verdict: ok
// rule: R13
// note: a borrow of one field of a holder keeps the holder's loans, so an operand that reads what the holder borrows is read before the borrow is formed, and a field written before the whole holder is moved is read before the move, whichever is declared first
struct Holder {
    r: ?mut int
    k: int
}

struct Pair {
    a: mut int
    b: int
}

struct Look {
    a: &int
    b: int
}

struct Own {
    n: int
    list: List[int]
}

struct At {
    o: &Own
    k: int
}

struct Took {
    a: mut int
    o: Own
}

struct Tail {
    a: mut []int
    b: int
}

struct Whole {
    h: Own
    n: int
}

enum Kept {
    V(a: mut []int, b: int)
}

Two(a: mut int, b: int): int {
    *a += 1
    return *a + b
}

BorrowFirst(): int {
    var n := 4
    var x := Holder(r: some(mut n), k: 5)
    p := Pair(a: mut x.k, b: n)
    *p.a = 3
    return p.b
}

ReadFirst(): int {
    var n := 4
    var x := Holder(r: some(mut n), k: 5)
    p := Pair(b: n, a: mut x.k)
    *p.a = 3
    return p.b
}

Argument(): int {
    var n := 4
    var x := Holder(r: some(mut n), k: 5)
    return Two(mut x.k, n)
}

Element(i: int): int {
    var xs := [1, 2]
    var x := Holder(r: some(mut xs[1]), k: 5)
    p := Look(b: xs[i], a: &x.k)
    return *p.a + p.b
}

Owner(a: &Arena): int {
    own := Own(n: 4, list: List[int].New(a))
    var x := At(o: &own, k: 5)
    t := Took(a: mut x.k, o: own)
    return *t.a + t.o.n
}

ThenMoved(xs: mut []int): int {
    p := Tail(b: xs[0], a: xs)
    return p.b + p.a.Len()
}

VariantThenMoved(xs: mut []int): int {
    match Kept.V(b: xs[0], a: xs) {
        .V(a, b) {
            return a.Len() + b
        }
    }
}

OwnerThenMoved(h: Own): int {
    w := Whole(n: h.n, h: h)
    return w.n + w.h.n
}

RecordThenMoved(xs: mut []int): int {
    p: (a: mut []int, b: int) = (b: xs[0], a: xs)
    return p.b + p.a.Len()
}
