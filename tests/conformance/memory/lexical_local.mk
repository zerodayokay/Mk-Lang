// verdict: reject E0505
// prelude: no
// note: an outer binding cannot extend the life of a block-local owner
Bad(): int {
    p: &int
    {
        x := 7
        p = &x // <- E0505
    }
    return *p
}
