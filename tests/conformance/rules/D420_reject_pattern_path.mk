// verdict: ok
// rule: D-420
// note: a destructured loop variable accepts a struct path
struct Vec2 {
    x: int
    y: int
}

Sum(ps: []Vec2): int {
    var s := 0
    for Vec2(x, y) in ps {
        s += x + y
    }
    return s
}
