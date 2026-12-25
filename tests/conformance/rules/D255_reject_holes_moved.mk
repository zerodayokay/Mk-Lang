// verdict: reject E0401
// rule: D-255
// note: a hole reads, so it does not take a value that was moved
linear struct Tok {
    export n: int
}

End(t: Tok) {
    Tok(n: _) := t
}

Show(w: mut Writer): WriteError!void {
    t := Tok(n: 1)
    Print(mut *w, "{t.n}\n") else {}
    End(t)
    try Print(w, "{t.n}\n") // <- E0401
}
