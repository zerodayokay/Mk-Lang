// verdict: reject E0208
// rule: D-255
// note: a local that only a string names is unused where the string is text
Parse(s: str): int {
    return s.Len()
}

Text(a: &Arena): int {
    k := 1 // <- E0208
    n := 2
    _ = a.Fmt("{n}") else { "" }
    return Parse("{k} {n}")
}
