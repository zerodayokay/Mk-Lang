// verdict: reject E0301
// rule: REF-161
// note: outside a const initializer `[v; n]` is an array, as `[a, b]` is: it has no static data to view
Length(xs: []u8): int {
    return xs.Len()
}

F(): int {
    return Length([0; 4]) // <- E0301
}
