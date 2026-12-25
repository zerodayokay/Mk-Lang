// verdict: reject E0609
// rule: D-255
// note: a hole that a call reads captures its name, so the literal is no fn value
Run(f: fn(&Arena)) {
    _ = f
}

Start(k: int) {
    Run(fn(a: &Arena) {
        _ = a.Fmt("{k}") else { "" } // <- E0609
    })
}
