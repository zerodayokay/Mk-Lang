// verdict: reject E0402
// rule: R21
// note: a break or continue out of an else handler takes no error out of the block, so onerr t.Close() does not run there and t is left unconsumed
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

Break() {
    for i in 0..3 {
        t := Token(id: i) // <- E0402
        onerr t.Close()
        Step(i) else break
        t.Close()
    }
}

Continue() {
    for i in 0..3 {
        t := Token(id: i) // <- E0402
        onerr t.Close()
        Step(i) else {
            continue
        }
        t.Close()
    }
}
