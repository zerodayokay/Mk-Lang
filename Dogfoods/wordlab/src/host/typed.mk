// Why: typed scopes can hold several representations, so rebasing them
// requires knowing exactly which live slots the visitor can encounter.
// What: a typed three-offset cursor whose only slot type is u64.
// How: own the scope here, push only unsigned words, release in reverse
// order and never lend the scope to the caller.

import std.runtime

NewTyped(size: int): runtime.RootScope {
    if size == 0 {
        return runtime.RootScope.New()
    }
    return runtime.RootScope.NewWithSlab(size)
}

export TypedWindow(
    lo: u64,
    cursor: u64,
    end: u64,
    delta: u64,
    size: int,
): (first: u64, current: u64, last: u64, slabs: int) {
    var scope_ := NewTyped(size)
    defer scope_.Free()
    var first := scope_.Push(lo)
    defer first.Pop()
    var current := scope_.Push(cursor)
    defer current.Pop()
    var last := scope_.Push(end)
    defer last.Pop()
    Assert(scope_.Len() == 3)
    // Convert from a half-open interval to inclusive bounds while live.
    last.Set(last.Get() - 1)
    unsafe "all three roots belong to this call and hold only u64 offsets, with addition checked against the highest live offset" {
        scope_.Visit(fn(slot: mut u64) {
            *slot += delta
        })
    }
    return (
        first: first.Get(), current: current.Get(), last: last.Get(),
        slabs: scope_.Slabs(),
    )
}
