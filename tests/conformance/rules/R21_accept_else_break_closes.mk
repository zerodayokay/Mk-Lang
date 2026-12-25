// verdict: ok
// rule: R21
// note: a break or continue out of an else handler releases the value itself; onerr covers the try and the fail that take an error out of the loop body
error Full

linear struct Token {
    id: int
}

Token.Close(self) {
    Token(id: _) := self
}

Step(i: int): Full!void {
    if i == 1 {
        fail Full
    }
}

Loop(): Full!void {
    for i in 0..3 {
        t := Token(id: i)
        onerr t.Close()
        Step(i) else {
            t.Close()
            break
        }
        try Step(i + 1)
        t.Close()
    }
}

Outer(): Full!void {
    outer: for i in 0..3 {
        t := Token(id: i)
        onerr t.Close()
        for j in 0..3 {
            Step(j) else {
                t.Close()
                continue outer
            }
        }
        Step(i) else fail Full
        t.Close()
    }
}
