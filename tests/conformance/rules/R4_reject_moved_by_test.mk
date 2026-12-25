// verdict: reject E0401 E0501
// rule: R4
// note: a test that names moves the value exactly as a match does, and with `&` its names borrow it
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

Keep(s: Slot) {
    _ = s
}

Clear(s: mut Slot) {
    *s = Slot.Nil
}

Named(s: Slot) {
    if s is .Full(b) { *b.p = 1 }
    Keep(s) // <- E0401
}

Twice(s: Slot) {
    if s is .Full(b), s is .Nil { *b.p = 1 } // <- E0401
}

Borrowed(var s: Slot) {
    if &s is .Count(n), *n > 2 {
        Clear(mut s) // <- E0501
        _ = *n
    }
}
