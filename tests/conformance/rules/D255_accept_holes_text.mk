// verdict: ok
// rule: D-255
// note: a hole of a string that no call formats is text: no name, no use, no capture and no move
linear struct Tok {
    n: int
}

struct Msg {
    text: str
}

Parse(s: str): int {
    return s.Len()
}

Run(f: fn()) {
    f()
}

End(t: Tok) {
    Tok(n: _) := t
}

Text(k: int, t: Tok): int {
    m := Msg(text: "{nope} {k.x} {Text}")
    End(t)
    Run(fn() {
        _ = Parse("{k}")
    })
    return Parse("{nope} {t} {") + Parse(m.text) + k
}
