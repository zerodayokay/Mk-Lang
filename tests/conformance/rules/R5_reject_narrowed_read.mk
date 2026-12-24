// verdict: reject E0504
// rule: R5
// note: inside `if T is X` a value of type T is read as an X, a copy made where the branch starts; that is a read of the value, so it conflicts with an exclusive loan another task writes through, or one used later
Fill[T: Send](p: mut T, f: fn(mut T)) {
    f(p)
}

WhileTaskWrites[T: Send](io: Io, var x: T, f: fn(mut T), drop: fn(T)): int {
    scope s := io.Scope() {
        s.go Fill(mut x, f)
        if T is int { // <- E0504
            return x
        }
    }
    drop(x)
    return 0
}

BeforeWrite[T](var x: T, drop: fn(T)): int {
    m := mut x
    if T is int { // <- E0504
        y := x
        *m = 3
        return y
    }
    drop(x)
    return 0
}
