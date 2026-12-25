// verdict: ok
// rule: REF-162
// note: what a failed Assert reports is no part of the function around it: the Format that shows a side brings no effect, and a type without one needs none
enum Loud {
    A
    B
}

impl Format for Loud {
    Format(&self, w: mut Writer): WriteError!void {
        Panic("a Format that panics")
    }
}

enum Bare {
    A
    B
}

nosuspend noalloc noblock nocallback nocollect Pure(a: Loud, b: Loud, s: str) {
    Assert(a == b)
    Assert(s != "x")
}

SameLen[T](a: []T, b: []T) {
    Assert(a.Len() == b.Len())
}

export Main(sys: &System) {
    Pure(Loud.A, Loud.A, "a")
    b := Bare.A
    Assert(b == Bare.A)
    SameLen([1, 2][..], [3, 4][..])
}
