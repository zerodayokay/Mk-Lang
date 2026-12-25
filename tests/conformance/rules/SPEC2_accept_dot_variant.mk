// verdict: ok
// note: a .Variant takes its enum from the expected type, at every place that has one
enum Color {
    Red
    Green
}

enum Tree[T] {
    Leaf(v: T)
    None
}

struct Cell[T] {
    c: T
    t: Tree[Color]
}

struct Slot[const M: Color] {
    n: int
}

error Bad

const Start: Color = .Green
const Row: [2]Color = [.Red, Start]

Second[T: Plain](a: T, b: T): T {
    return b
}

Of[T: Plain](t: Tree[T], d: T): T {
    return match t {
        .Leaf(v) { v }
        .None { d }
    }
}

Is(c: &Color): bool {
    return .Red == *c
}

Set(c: mut Color) {
    *c = .Green
}

Load(n: int): Bad!?Color {
    if n > 2 {
        fail Bad
    }
    return some(.Red)
}

Only[const M: Color](): int requires M == .Red {
    return 1
}

Count(c: &Cell[Color]): int {
    var n := 0
    for i in 0..2 {
        n += if Row[i] == .Red { 1 } else { 0 }
    }
    return if c.c != .Red { n } else { 0 }
}

Run(c: Color, n: int): int {
    var x: Color = .Red
    Set(mut x)
    var cell := Cell(c: Second(.Red, c), t: .Leaf(v: .Green))
    cell.t = .None
    cell.c = if n > 0 { .Red } else { c }
    r: (c: Color, n: int) = (c: .Red, n: 1)
    q := Slot[.Green](n: 2)
    g := Of(.Leaf(v: .Red), c) == Of(.None, .Red)
    o := Load(n) else { none }
    p := o else { .Green }
    pair := [.Red, p, x]
    return if g && Is(&.Red) && pair[0] == r.c { Only[.Red]() + q.n + Count(&cell) } else { 0 }
}
