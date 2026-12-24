// verdict: ok
// rule: R7
// note: a result widened to a larger error set borrows no more than the narrower one, and a widened value with no reference in it borrows nothing
error Missing
error Closed

Get(b: &int, ok: bool): Missing!&int from b {
    if ok {
        return b
    }
    fail Missing
}

GetM(b: mut int, ok: bool): Missing!mut int from b {
    if ok {
        return b
    }
    fail Missing
}

// a write after the widened result's last use
After(): Missing|Closed!int {
    var x := 1
    w: Missing|Closed!&int = Get(&x, true)
    n := *(try w)
    x = 5
    return n + x
}

// a write of a place the widened result does not borrow
Other(): Missing|Closed!int {
    var x := 1
    var y := 2
    w: Missing|Closed!mut int = GetM(mut x, true)
    y = 3
    p := try w
    *p = y
    return x + y
}

// a value that holds no reference
Num(ok: bool): Missing!int {
    if ok {
        return 7
    }
    fail Missing
}

Value(): Missing|Closed!int {
    var x := 1
    w: Missing|Closed!int = Num(x == 1)
    x = 2
    return x + try w
}

// a clause that names the argument the result borrows
Pick(a: &int, b: &int): &int from b {
    w: Missing|Closed!&int = Get(b, true)
    return w else { b }
}

export Main(sys: &System): int {
    _ = sys
    a := After() else { return 90 }
    b := Other() else { return 91 }
    d := Value() else { return 93 }
    one := 1
    two := 2
    return a + b + d + *Pick(&one, &two)
}
