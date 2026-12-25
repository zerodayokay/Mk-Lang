// verdict: reject E0402
// rule: R2
// note: a later part that fails ends the scope of the parts before it, with or without an else, so a linear value they named is lost there; a test that fails loses the value it took, as a match with a `_` arm does
linear struct Tk {
    n: int
}

Tk.Close(self) {
    Tk(n: _) := self
}

enum Desk {
    Busy(t: Tk)
    Closed(t: Tk)
    Free
}

struct Box {
    p: mut int
}

enum Slot {
    Full(b: Box)
    Count(n: int)
    Nil
}

Open(n: int): ?Tk {
    if n == 0 { return none }
    return some(Tk(n))
}

NoElse(n: int) {
    if t := Open(n), n > 3 { // <- E0402
        t.Close()
    }
}

Else(n: int) {
    if t := Open(n), n > 3 { // <- E0402
        t.Close()
    } else {
        _ = n
    }
}

Pattern(n: int) {
    if n > 1, Tk(n: k) := Open(n), k > 3 { // ok: the pattern took it apart
        _ = k
    }
}

OtherVariant(d: Desk) {
    if d is .Busy(t) { // <- E0402
        t.Close()
    }
}
