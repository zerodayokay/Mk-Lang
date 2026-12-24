// verdict: reject E0502
// rule: R5
// note: an assigned value holds its loans while its place is written, so it cannot borrow what it replaces
struct Node {
    f: ?mut int
    v: int
}

struct Link {
    next: &Link
    n: int
}

Of(a: mut int): mut int from a {
    return a
}

Literal() {
    var p := Node(f: none, v: 1)
    p = Node(f: some(Of(mut p.v)), v: 2) // <- E0502
}

Moved() {
    var p := Node(f: none, v: 1)
    q := Node(f: some(mut p.v), v: 2)
    p = q // <- E0502
}

Through(r: mut Node) {
    *r = Node(f: some(Of(mut r.v)), v: 2) // <- E0502
}

Ref(a: Link) {
    var q := a
    q.next = &q // <- E0502
}
