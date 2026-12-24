// verdict: ok
// rule: R13
// note: an element read through a view is copied out before the call's exclusive borrow is formed, in any argument order, so the view's loan is over by then; the copy may itself hold a loan on something else
error Stop

struct Boxed {
    p: &int
}

const Seven: int = 7

Next(calls: mut int, stop: bool): Stop!int {
    *calls += 1
    if stop {
        fail Stop
    }
    return 0
}

First(xs: mut List[int], x: int) {
    xs[0] = x
}

Last(x: int, xs: mut List[int]) {
    xs[0] = x
}

Own(xs: mut List[int]): OutOfMemory!void {
    try xs.Push(xs[0])
    First(xs, xs[1])
    Last(xs[1], xs)
    s := xs[..]
    try xs.Push(s[0])
}

Local(a: &Arena): OutOfMemory!void {
    var xs := List[int].New(a)
    try xs.Push(1)
    try xs.Push(xs[0])
    First(mut xs, xs[1])
    Last(xs[1], mut xs)
}

Generic[T: Plain](xs: mut List[T]): OutOfMemory!void *xs into xs {
    try xs.Push(xs[0])
}

Holding(heap: &Heap): OutOfMemory!void {
    n := 7
    here := try Arena.New(heap)
    defer here.Free()
    var xs := List[Boxed].New(&here)
    try xs.Push(Boxed(p: &n))
    try xs.Push(xs[0])
}

Static(a: &Arena): OutOfMemory!void {
    var xs := List[&int].New(a)
    try xs.Push(&Seven)
    try xs.Push(xs[0])
}

Fallible(xs: mut List[int], calls: mut int): Stop|OutOfMemory!void {
    try xs.Push(xs[try Next(calls, false)])
}
