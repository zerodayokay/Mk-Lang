// Why: a JIT's code space must start where it asks, give pages back and take
// them again without a fault, and let compiler tasks emit into disjoint
// slices while other tasks run the code already there.
// What: tests of CodeRegion.ReserveAligned, CodeRegion.Decommit, CodeRegion.Split and
// CodeSlice, run by `mk test --std=std.vm`.
// How: the code written is tests_vm.mk's `return v` (WriteRet, CallAt);
// a read through a decommitted page is meant to fault, as the blocks whose
// names end in [exit 101: ...] state.

import std.raw

// OsCode is e's OS code, or -1 when e is not Os.
OsCode(e: Error): i64 {
    return match e {
        Os(code: c) { c }
        _ { -1 }
    }
}

// SplitErr is the error Split(offset, len) of c fails with, or none after
// ending the slice it made.
SplitErr(c: &CodeRegion, offset: int, len: int): ?Error {
    s := c.Split(offset, len) else e return some(e)
    s.Done()
    return none
}

// SplitCode is SplitErr's OS code: 0 when Split succeeds, -1 for an error
// that is not Os, -2 for Misaligned.
SplitCode(c: &CodeRegion, offset: int, len: int): i64 {
    return match SplitErr(c, offset, len) {
        some(e) { if IsMisaligned(e) { -2 } else { OsCode(e) } }
        none { 0 }
    }
}

// AlignedRuns reserves 4 pages aligned to align, checks Entry(0) is a
// multiple of the alignment it asked for, and runs code in the first and
// last pages.
AlignedRuns(align: int, v: u8): bool {
    ps := PageSize()
    var c := CodeRegion.ReserveAligned(4 * ps, align) else return false
    defer c.Release()
    want := if align < ps { ps } else { align }
    if c.Entry(0) % Trunc[uint](want) != 0 || c.Size() != 4 * ps {
        return false
    }
    c.Commit(0, ps) else return false
    c.Commit(3 * ps, ps) else return false
    EmitRet(mut c, 0, v) else return false
    EmitRet(mut c, 3 * ps, v +% 1) else return false
    return CallAt(c.Entry(0)) == u32(v) && CallAt(c.Entry(3 * ps)) == u32(v +% 1)
}

test "VM CodeRegion.ReserveAligned starts the executable view at the alignment and runs code there" {
    ps := PageSize()
    var v: u8 = 1
    for al in [1, 64, ps, 2 * ps, 1 << 16, 1 << 17, 1 << 20, 1 << 24, 1 << 30] {
        Assert(AlignedRuns(al, v))
        v +%= 2
    }
}

// AlignedErr is the error ReserveAligned(size, align) fails with, or none
// after releasing the region it made.
AlignedErr(size: int, align: int): ?Error {
    c := CodeRegion.ReserveAligned(size, align) else e return some(e)
    c.Release()
    return none
}

test "VM CodeRegion.ReserveAligned refuses a size or align of the wrong form" {
    ps := PageSize()
    var mis := 0
    for tc in 0..6 {
        size := if tc == 0 { 0 } else if tc == 1 { -ps } else { ps }
        align := if tc == 2 { 0 } else if tc == 3 { -ps } else if tc == 4 { 3 * ps } else if tc == 5 { ps + 1 } else { ps }
        match AlignedErr(size, align) {
            some(e) {
                if IsMisaligned(e) {
                    mis += 1
                }
            }
            none {}
        }
    }
    Assert(mis == 6)
    var oom := false
    match AlignedErr(ps, 1 << 62) {
        some(e) {
            oom = match e {
                OutOfMemory { true }
                _ { false }
            }
        }
        none {}
    }
    Assert(oom)
}

// RecycleRuns decommits and recommits page p of c rounds times, each time
// checking that the page reads zero through both views before new code is
// written, and that the new code runs, while page keep, never decommitted,
// still runs keepv.
RecycleRuns(c: mut CodeRegion, p: int, keep: int, keepv: u8, rounds: int): bool {
    ps := PageSize()
    for i in 0..rounds {
        c.Decommit(p * ps, ps) else return false
        c.Commit(p * ps, ps) else return false
        unsafe "page p was just committed again: the executable view reads it" {
            for k in [0, 8, ps - 8] {
                if raw.Read(raw.FromAddr[u64](c.Entry(p * ps + k))) != 0 {
                    return false
                }
            }
        }
        var w := c.EditRange(p * ps, ps) else return false
        var b := w.Bytes()
        var zero := true
        for k in 0..ps {
            if b[k] != 0 {
                zero = false
            }
        }
        val := Trunc[u8](i + 3)
        WriteRet(b, 0, val)
        w.Flush(0, RetLen())
        w.Done()
        if !zero || CallAt(c.Entry(p * ps)) != u32(val) || CallAt(c.Entry(keep * ps)) != u32(keepv) {
            return false
        }
    }
    return true
}

test "VM CodeRegion.Decommit drops a reserved region's code and Commit brings back zero pages that run" {
    ps := PageSize()
    var c := CodeRegion.Reserve(4 * ps) else {
        Assert(false)
        return
    }
    defer c.Release()
    c.Commit(0, 4 * ps) else {
        Assert(false)
    }
    EmitRet(mut c, ps, 11) else {
        Assert(false)
    }
    EmitRet(mut c, 2 * ps, 22) else {
        Assert(false)
    }
    Assert(CallAt(c.Entry(ps)) == 11)
    c.Decommit(ps, ps) else {
        Assert(false)
    }
    // A decommitted page is not committed: EditRange and RegisterUnwind
    // refuse it as they refuse a page Reserve never committed.
    var code: i64 = 0
    var w := c.EditRange(ps, ps) else e {
        code = OsCode(e)
        Assert(CallAt(c.Entry(2 * ps)) == 22)
        Assert(code == 487)
        c.RegisterUnwind(ps, 12) else e2 {
            code = OsCode(e2)
        }
        Assert(code == 487)
        Assert(RecycleRuns(mut c, 1, 2, 22, 64))
        return
    }
    w.Done()
    Assert(false)
}

test "VM CodeRegion.Decommit and Commit cycle a page of a region from New" {
    ps := PageSize()
    var c := CodeRegion.New(3 * ps) else {
        Assert(false)
        return
    }
    defer c.Release()
    EmitRet(mut c, 0, 5) else {
        Assert(false)
    }
    EmitRet(mut c, 2 * ps, 6) else {
        Assert(false)
    }
    Assert(RecycleRuns(mut c, 0, 2, 6, 64))
    // Edit over the whole region after a Decommit goes by committed runs.
    c.Decommit(ps, ps) else {
        Assert(false)
    }
    EmitRet(mut c, 2 * ps, 9) else {
        Assert(false)
    }
    Assert(CallAt(c.Entry(2 * ps)) == 9)
}

test "VM CodeRegion.Decommit over committed and uncommitted runs, and outside whole pages" {
    ps := PageSize()
    var c := CodeRegion.Reserve(200 * ps) else {
        Assert(false)
        return
    }
    defer c.Release()
    c.Commit(10 * ps, 5 * ps) else {
        Assert(false)
    }
    c.Commit(60 * ps, 10 * ps) else {
        Assert(false)
    }
    c.Commit(127 * ps, 3 * ps) else {
        Assert(false)
    }
    // Pages never committed in between are left alone.
    c.Decommit(0, 200 * ps) else {
        Assert(false)
    }
    for p in [10, 14, 60, 63, 64, 69, 127, 128, 129] {
        match EditRangeErr(mut c, p * ps, ps) {
            some(e) { Assert(OsCode(e) == 487) }
            none { Assert(false) }
        }
    }
    // A second Decommit of decommitted pages changes nothing.
    c.Decommit(60 * ps, 10 * ps) else {
        Assert(false)
    }
    c.Commit(64 * ps, ps) else {
        Assert(false)
    }
    EmitRet(mut c, 64 * ps, 64) else {
        Assert(false)
    }
    Assert(CallAt(c.Entry(64 * ps)) == 64)
    var mis := 0
    for tc in 0..5 {
        off := if tc == 0 { 1 } else if tc == 2 { -ps } else if tc == 3 { 199 * ps } else { 0 }
        ln := if tc == 1 { ps + 1 } else if tc == 3 { 2 * ps } else if tc == 4 { 0 } else { ps }
        c.Decommit(off, ln) else e {
            if IsMisaligned(e) {
                mis += 1
            }
        }
    }
    Assert(mis == 5)
}

// AllZero is whether every byte of [offset, offset + len) of c reads zero
// through both views.
AllZero(c: mut CodeRegion, offset: int, len: int): bool {
    unsafe "the pages are committed: the executable view reads them" {
        for k in 0..len / 8 {
            if raw.Read(raw.FromAddr[u64](c.Entry(offset + 8 * k))) != 0 {
                return false
            }
        }
    }
    var w := c.EditRange(offset, len) else return false
    defer w.Done()
    var b := w.Bytes()
    for k in 0..len {
        if b[k] != 0 {
            return false
        }
    }
    return true
}

test "VM Commit over one run of fresh and decommitted pages reads zero in each and runs code there" {
    ps := PageSize()
    var c := CodeRegion.Reserve(8 * ps) else {
        Assert(false)
        return
    }
    defer c.Release()
    c.Commit(2 * ps, 2 * ps) else {
        Assert(false)
    }
    var w := c.EditRange(2 * ps, 2 * ps) else {
        Assert(false)
        return
    }
    var b := w.Bytes()
    for k in 0..2 * ps {
        b[k] = 0xCC
    }
    w.Done()
    c.Decommit(2 * ps, 2 * ps) else {
        Assert(false)
    }
    // Pages 0, 1, 4 and 5 were never committed, 2 and 3 were decommitted:
    // one run of six uncommitted pages.
    c.Commit(0, 6 * ps) else {
        Assert(false)
    }
    Assert(AllZero(mut c, 0, 6 * ps))
    for p in 0..6 {
        EmitRet(mut c, p * ps, Trunc[u8](p + 40)) else {
            Assert(false)
        }
    }
    for p in 0..6 {
        Assert(CallAt(c.Entry(p * ps)) == u32(Trunc[u8](p + 40)))
    }
    // A region from New: every byte of a written page reads zero again.
    var n := CodeRegion.New(3 * ps) else {
        Assert(false)
        return
    }
    defer n.Release()
    var wn := n.Edit() else {
        Assert(false)
        return
    }
    var bn := wn.Bytes()
    for k in 0..3 * ps {
        bn[k] = 0x5A
    }
    wn.Done()
    n.Decommit(0, 3 * ps) else {
        Assert(false)
    }
    n.Commit(ps, 2 * ps) else {
        Assert(false)
    }
    Assert(AllZero(mut n, ps, 2 * ps))
    n.Commit(0, ps) else {
        Assert(false)
    }
    Assert(AllZero(mut n, 0, 3 * ps))
}

test "VM a read through the executable view of a decommitted page faults [exit 101: panic: invalid memory access at]" {
    ps := PageSize()
    var c := CodeRegion.New(2 * ps) else return
    c.Decommit(ps, ps) else {}
    unsafe "the page is decommitted: the read is meant to fault" {
        Assert(raw.Read(raw.FromAddr[u8](c.Entry(ps))) == 0)
    }
    c.Release()
}

test "VM a write through a CodeWriter to a decommitted page faults [exit 101: panic: invalid memory access at]" {
    ps := PageSize()
    var c := CodeRegion.New(2 * ps) else return
    defer c.Release()
    c.Decommit(ps, ps) else {}
    var w := c.Edit() else return
    defer w.Done()
    w.Bytes()[ps + 8] = 1
}

test "VM CodeRegion.Split hands out disjoint slices and refuses an overlap with Os(170)" {
    ps := PageSize()
    var c := CodeRegion.Reserve(200 * ps) else {
        Assert(false)
        return
    }
    defer c.Release()
    var a := c.Split(10 * ps, 10 * ps) else {
        Assert(false)
        return
    }
    var b := c.Split(100 * ps, 40 * ps) else {
        a.Done()
        Assert(false)
        return
    }
    // The same range, a head, a tail, an inner range and an outer range of
    // each live slice, across the 64-page words of the claim bitmap too.
    for r in [
        [10, 10],
        [5, 6],
        [19, 3],
        [12, 2],
        [0, 30],
        [100, 40],
        [60, 41],
        [139, 61],
        [120, 1],
        [64, 64],
        [0, 200],
    ] {
        Assert(SplitCode(&c, r[0] * ps, r[1] * ps) == 170)
    }
    // Neighbours of the live slices, and the space between them.
    for r in [[0, 10], [20, 80], [140, 60], [0, 1], [199, 1]] {
        Assert(SplitCode(&c, r[0] * ps, r[1] * ps) == 0)
    }
    // A refused Split claims nothing: [0, 128) holds 10 to 20 (word 0) and
    // 100 to 128 (word 1); after it fails, word 0's free pages split.
    Assert(SplitCode(&c, 0, 128 * ps) == 170)
    Assert(SplitCode(&c, 0, 10 * ps) == 0)
    Assert(SplitCode(&c, 20 * ps, 44 * ps) == 0)
    // Misaligned: not whole pages, empty, or outside the region.
    for r in [[1, ps], [0, ps + 1], [0, 0], [-ps, ps], [199 * ps, 2 * ps], [200 * ps, ps]] {
        Assert(SplitCode(&c, r[0], r[1]) == -2)
    }
    a.Done()
    // After Done a's pages split again; b's are still held.
    Assert(SplitCode(&c, 10 * ps, 10 * ps) == 0)
    Assert(SplitCode(&c, 0, 101 * ps) == 170)
    b.Done()
    Assert(SplitCode(&c, 0, 200 * ps) == 0)
}

test "VM a CodeSlice commits, edits, decommits and runs by offsets in the slice" {
    ps := PageSize()
    var c := CodeRegion.Reserve(8 * ps) else {
        Assert(false)
        return
    }
    defer c.Release()
    var s := c.Split(2 * ps, 3 * ps) else {
        Assert(false)
        return
    }
    Assert(s.Entry(0) == c.Entry(2 * ps))
    Assert(s.Entry(3 * ps - 1) == c.Entry(5 * ps - 1))
    s.Commit(0, ps) else {
        Assert(false)
    }
    s.Commit(2 * ps, ps) else {
        Assert(false)
    }
    // Whole-slice Edit: Bytes is the slice's bytes, by its offsets.
    var w := s.Edit() else {
        Assert(false)
        s.Done()
        return
    }
    var b := w.Bytes()
    Assert(b.Len() == 3 * ps)
    WriteRet(b, 0, 31)
    WriteRet(b, 2 * ps, 33)
    w.Flush(0, RetLen())
    w.Flush(2 * ps, RetLen())
    w.Done()
    Assert(CallAt(s.Entry(0)) == 31)
    Assert(CallAt(c.Entry(4 * ps)) == 33)
    // EditRange in the slice: page 1 of the slice is not committed.
    var code: i64 = 0
    var w1 := s.EditRange(ps, ps) else e {
        code = OsCode(e)
        s.Commit(ps, ps) else {
            Assert(false)
        }
        var w2 := s.EditRange(ps, ps) else {
            Assert(false)
            s.Done()
            return
        }
        Assert(w2.Bytes().Len() == ps)
        WriteRet(w2.Bytes(), 0, 32)
        w2.Flush(0, RetLen())
        w2.Done()
        Assert(code == 487)
        Assert(CallAt(c.Entry(3 * ps)) == 32)
        // Offsets past the slice are Misaligned even inside the region.
        var mis := 0
        s.Commit(3 * ps, ps) else e3 {
            if IsMisaligned(e3) {
                mis += 1
            }
        }
        s.Commit(2 * ps, 2 * ps) else e3 {
            if IsMisaligned(e3) {
                mis += 1
            }
        }
        s.Decommit(0, 4 * ps) else e3 {
            if IsMisaligned(e3) {
                mis += 1
            }
        }
        var w3 := s.EditRange(ps, 3 * ps) else e3 {
            if IsMisaligned(e3) {
                mis += 1
            }
            Assert(mis == 4)
            s.Decommit(0, ps) else {
                Assert(false)
            }
            s.Done()
            // The slice's Decommit and Commits stay with the region.
            match EditRangeErr(mut c, 2 * ps, ps) {
                some(e4) { Assert(OsCode(e4) == 487) }
                none { Assert(false) }
            }
            Assert(CallAt(c.Entry(3 * ps)) == 32)
            Assert(CallAt(c.Entry(4 * ps)) == 33)
            return
        }
        w3.Done()
        s.Done()
        Assert(false)
        return
    }
    w1.Done()
    s.Done()
    Assert(false)
}

test "VM CodeSlice.Entry outside the slice panics [exit 101: CodeSlice.Entry: offset outside the slice]" {
    ps := PageSize()
    var c := CodeRegion.New(4 * ps) else return
    defer c.Release()
    var s := c.Split(ps, ps) else return
    defer s.Done()
    _ = s.Entry(ps)
}

// SliceJit commits, writes and runs `return i` in the pages of s in turn,
// n times, decommitting a page before it is used again; ok counts the
// calls that returned what was written and the pages that read zero again.
SliceJit(s: mut CodeSlice, pages: int, n: int, ok: mut int) {
    ps := PageSize()
    for i in 0..n {
        o := (i % pages) * ps
        if i >= pages {
            s.Decommit(o, ps) else return
        }
        s.Commit(o, ps) else return
        var w := s.EditRange(o, ps) else return
        var b := w.Bytes()
        if b[0] == 0 && b[ps - 1] == 0 {
            *ok += 1
        }
        WriteRet(b, 0, Trunc[u8](i))
        w.Flush(0, RetLen())
        w.Done()
        if CallAt(s.Entry(o)) == u32(Trunc[u8](i)) {
            *ok += 1
        }
    }
}

// SliceRun calls the code at entry n times; ok counts the calls that
// returned want.
SliceRun(entry: uint, want: u32, n: int, ok: mut int) {
    for _ in 0..n {
        if CallAt(entry) == want {
            *ok += 1
        }
    }
}

test "VM two tasks emit into their own slices while two more run code in a third" (sys: &System) {
    ps := PageSize()
    var c := CodeRegion.Reserve(24 * ps) else {
        Assert(false)
        return
    }
    defer c.Release()
    var r := c.Split(16 * ps, 8 * ps) else {
        Assert(false)
        return
    }
    r.Commit(0, ps) else {
        Assert(false)
    }
    var w := r.EditRange(0, ps) else {
        Assert(false)
        r.Done()
        return
    }
    WriteRet(w.Bytes(), 0, 77)
    w.Flush(0, RetLen())
    w.Done()
    entry := r.Entry(0)
    var a := c.Split(0, 8 * ps) else {
        Assert(false)
        r.Done()
        return
    }
    var b := c.Split(8 * ps, 8 * ps) else {
        Assert(false)
        a.Done()
        r.Done()
        return
    }
    n := 600
    var oka := 0
    var okb := 0
    var run1 := 0
    var run2 := 0
    scope sc := sys.io.Scope() {
        sc.go SliceJit(mut a, 8, n, mut oka)
        sc.go SliceJit(mut b, 5, n, mut okb)
        sc.go SliceRun(entry, 77, 20_000, mut run1)
        sc.go SliceRun(c.Entry(16 * ps), 77, 20_000, mut run2)
    }
    Assert(oka == 2 * n && okb == 2 * n)
    Assert(run1 == 20_000 && run2 == 20_000)
    a.Done()
    b.Done()
    r.Done()
    // With every slice ended the region edits whole again.
    EmitRet(mut c, 0, 1) else {
        Assert(false)
    }
    Assert(CallAt(c.Entry(0)) == 1)
}

// SplitRace splits [first, first + k) pages of c at least n times, holding
// each slice while it bumps holders; bad counts the times another task held
// an overlapping slice at once, wins the Splits that succeeded. Yields after
// releasing a slice and periodically on contention, and keeps retrying past n
// with yields (up to a bound) if every attempt collided so no task ends with
// zero wins under tight CI scheduling.
SplitRace(
    io: Io,
    c: &CodeRegion,
    first: int,
    k: int,
    n: int,
    holders: &raw.Atomic[u32],
    bad: &raw.Atomic[u32],
    wins: mut int,
) {
    ps := PageSize()
    limit := n * 64
    var i := 0
    for i < n || (*wins == 0 && i < limit) {
        i += 1
        s := c.Split(first * ps, k * ps) else {
            if i % 32 == 0 || i >= n {
                io.Yield() else {}
            }
            continue
        }
        if holders.Add(1) != 0 {
            _ = bad.Add(1)
        }
        *wins += 1
        _ = s.Entry(0)
        _ = holders.Add(0xFFFF_FFFF)
        s.Done()
        io.Yield() else {}
    }
}

// Five ranges that all hold page 64, across the claim bitmap's first three
// words: a Split that takes word 0 and then finds word 1 held gives word 0
// back while the others race for it.
test "VM racing Splits over one page never hand out two slices at once" (sys: &System) {
    ps := PageSize()
    var c := CodeRegion.Reserve(200 * ps) else {
        Assert(false)
        return
    }
    defer c.Release()
    var holders := raw.Atomic[u32].New(0)
    var bad := raw.Atomic[u32].New(0)
    var w0 := 0
    var w1 := 0
    var w2 := 0
    var w3 := 0
    var w4 := 0
    n := 4000
    scope sc := sys.io.Scope() {
        sc.go SplitRace(sys.io, &c, 0, 70, n, &holders, &bad, mut w0)
        sc.go SplitRace(sys.io, &c, 64, 64, n, &holders, &bad, mut w1)
        sc.go SplitRace(sys.io, &c, 60, 70, n, &holders, &bad, mut w2)
        sc.go SplitRace(sys.io, &c, 63, 2, n, &holders, &bad, mut w3)
        sc.go SplitRace(sys.io, &c, 50, 90, n, &holders, &bad, mut w4)
    }
    Assert(bad.Load() == 0 && holders.Load() == 0)
    Assert(w0 > 0 && w1 > 0 && w2 > 0 && w3 > 0 && w4 > 0)
    // No claim is left behind: the whole region splits.
    Assert(SplitCode(&c, 0, 200 * ps) == 0)
}
