// verdict: reject E0610
// needs: types
// note: a callback without a noalloc promise can allocate

noalloc Apply(cb: fn()) { // <- E0610
    cb()
}
