// verdict: reject E0501
// rule: R13
// note: copying the element out early ends only the view's own use; a reference, a view or a copied record that still holds a loan on the borrowed place conflicts as before
struct Boxed {
    p: &int
}

struct Mark {
    at: &int
    n: int
}

Put(n: mut int, item: Boxed) {
    *n = *item.p
}

Reference(xs: mut List[int]): OutOfMemory!int {
    held := &xs[0]
    try xs.Push(8) // <- E0501
    return *held
}

LiveView(xs: mut List[int]): OutOfMemory!int {
    s := xs[..]
    try xs.Push(s[0]) // <- E0501
    return s[0]
}

CopiedRecord() {
    var n := 7
    a := [Boxed(p: &n)]
    s := a[..]
    Put(mut n, s[0]) // <- E0501
}

SamePlace() {
    var n := 1
    Swap(mut n, mut n) // <- E0501
}

OneArray() {
    var a := [7, 9]
    Swap(mut a[0], mut a[1]) // <- E0501
}

MarkUsedAgain(xs: mut List[int]): OutOfMemory!int {
    m := Mark(at: &xs[0], n: 41)
    try xs.Push(m.n) // <- E0501
    return *m.at
}
