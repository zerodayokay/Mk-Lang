// verdict: ok
// rule: R2
// note: a linear value a part names is consumed when the later parts cannot lose it: it is named by the last part, or the test only looks (`_`) and the value stays its owner's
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

Last(d: ?Tk, n: int) {
    var closed := false
    if n > 3, t := Open(n) {
        t.Close()
        closed = true
    }
    if t := d { t.Close() }
    _ = closed
}

Look(d: Desk): bool {
    busy := &d is .Busy(t: _)
    free := d is .Free
    match d {
        .Busy(t) | .Closed(t) { t.Close() }
        .Free { }
    }
    return busy || free
}
