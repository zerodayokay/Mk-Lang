// verdict: reject E0402
// rule: REF-160
// note: each line of a try block is an error exit of its own: a linear value nothing releases there is not consumed, as with the ungrouped lines
error Bad

linear struct Token {
    id: int
}

Token.Close(self) {
    Token(id: _) := self
}

Put(i: int): Bad!void {
    if i > 1 {
        fail Bad
    }
}

F(): Bad!void {
    t := Token(id: 1) // <- E0402
    try {
        Put(1)
        Put(2)
    }
    t.Close()
}
