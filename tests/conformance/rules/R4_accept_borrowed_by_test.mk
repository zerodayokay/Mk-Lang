// verdict: ok
// rule: R4
// note: a test without names moves nothing, and a loan a part takes ends with its last use, so the block and the else may write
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

Nameless(s: Slot): bool {
    empty := s is .Nil || s is .Count(n: 0)
    if s is .Full && !empty { return false }
    Keep(s)
    return empty
}

Borrowed(var s: Slot) {
    if &s is .Count(n), *n > 2 {
        _ = *n
        Clear(mut s)
    } else {
        Clear(mut s)
    }
}
