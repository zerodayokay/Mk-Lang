// Why: a cursor, the start of its record and the end of its record must
// stay together when an image moves. A stale endpoint changes what the
// reader is allowed to access.
// What: translate a half-open interval and its cursor by an unsigned delta.
// How: keep three independent roots live while rebasing, then validate the
// new distances. The requested slab capacity can put them in separate slabs.

import src.host
import std.runtime

struct Window {
    first: u64
    current: u64
    last: u64
}

struct Shifted {
    range: Window
    slabs: int
}

NewWords(size: int): runtime.WordRootScope {
    if size == 0 {
        return runtime.WordRootScope.New()
    }
    return runtime.WordRootScope.NewWithSlab(size)
}

Inclusive(last: &runtime.WordRoot) {
    last.Set(last.Get() - 1)
}

WordsWindow(w: Window, delta: u64, size: int): Shifted {
    var scope_ := NewWords(size)
    defer scope_.Free()
    var first := scope_.Push(w.first)
    defer first.Pop()
    var current := scope_.Push(w.current)
    defer current.Pop()
    var last := scope_.Push(w.last)
    defer last.Pop()
    Assert(scope_.Len() == 3)
    // Convert from a half-open interval to inclusive bounds while live.
    Inclusive(&last)
    scope_.Visit(fn(slot: mut u64) {
        *slot += delta
    })
    return Shifted(
        range: Window(first: first.Get(), current: current.Get(), last: last.Get()),
        slabs: scope_.Slabs(),
    )
}

Move(sys: &System): Problem!void {
    args := sys.args
    if args.Len() != 8 {
        fail Invalid
    }
    size := try Number(args[3])
    delta := try Number(args[4])
    w := Window(first: try Number(args[5]), current: try Number(args[6]), last: try Number(args[7]))
    if size > 4096 || w.current < w.first || w.current >= w.last || delta > ~u64(0) - (w.last - 1) {
        fail Invalid
    }
    var result := Zero[Shifted]()
    match args[2] {
        "typed" {
            p := host.TypedWindow(w.first, w.current, w.last, delta, Cast[int](size))
            result = Shifted(
                range: Window(first: p.first, current: p.current, last: p.last),
                slabs: p.slabs,
            )
        }
        "word" { result = WordsWindow(w, delta, Cast[int](size)) }
        _ { fail Invalid }
    }
    r := result.range
    if r.first != w.first + delta || r.current != w.current + delta || r.last != w.last - 1 + delta {
        fail Disagree
    }
    try sys.Print(
        "first {first} cursor {current} last {last} slabs {slabs}\n",
        (first: r.first, current: r.current, last: r.last, slabs: result.slabs),
    )
}
