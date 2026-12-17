// verdict: ok
// rule: R12
Clear(xs: mut []i32) {
    xs[0] = 0
}

Twice(xs: mut []i32) {
    Clear(xs)
    Clear(xs)
}
