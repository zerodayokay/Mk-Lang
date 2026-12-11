// Why: pages freed in a segment that still holds blocks stay committed
// until the heap reuses them; the purge must give back the ones free for a
// whole period, only those, and a later span must commit them again.
//
// What: the RT-HeapPurge- blocks Age, Batch and Hold over private caches
// (MtCache), with synthetic times passed to PurgeOn.
//
// How: spans of 1 MiB (PgPages pages, three to a segment) are taken,
// written and freed through LargeAlloc and FreePages; PurgeableOn counts
// the free committed pages and each page's committed flag is read after a
// pass. The segments are released at the block's end (HsReleaseAll).

import std.raw

// PgSpan is the span the blocks take (1 MiB), PgPages its pages.
const PgSpan: int = 1 << 20
const PgPages: int = 16

// PgTake takes a span of PgSpan bytes from hs and writes tag at both ends.
PgTake(hs: *HeapState, tag: u8): *u8 {
    p := LargeAlloc(hs, PgSpan)
    Assert(Real(p))
    unsafe "a fresh block of PgSpan bytes" {
        raw.Write(p, tag)
        raw.Write(raw.Offset(p, PgSpan - 1), tag)
    }
    return p
}

// PgCommitted counts the committed pages of the span at p.
PgCommitted(p: *u8): int {
    (s, i) := HsSpanOf(p)
    var n := 0
    unsafe "the private cache's segment" {
        for j in i..i + PgPages {
            n += int((*s).pages[j].committed)
        }
    }
    return n
}

test "RT-HeapPurge-Age a pass gives back the pages free for a whole period and only those; a later span commits them again" {
    var hs := MtCache()
    h := raw.OfMut(mut hs)
    var ps: [3]*u8 = [raw.Null[u8](); 3]
    for j in 0..3 {
        ps[j] = PgTake(h, Trunc[u8](j + 1))
    }
    Assert(PurgeableOn(h) == 0)
    Assert(hs.pending.Load() == 0)
    // ps[1] and ps[2] freed in epoch 0; ps[0] stays, so the segment is not
    // idle and TrimOn would not reach the pages.
    for j in 1..3 {
        (s, i) := HsSpanOf(ps[j])
        FreePages(h, s, i, PgPages)
    }
    Assert(PurgeableOn(h) == 2 * PgPages)
    Assert(hs.pending.Load() == 1)
    t0 := i64(1_000)
    // The first pass starts epoch 1: the pages were freed in the one before.
    Assert(!PurgeOn(h, t0))
    Assert(hs.epoch == 1)
    Assert(PurgeableOn(h) == 2 * PgPages)
    // Inside the period no pass runs, and the epoch stays.
    Assert(!PurgeOn(h, t0 + PurgeDelayNs - 1))
    Assert(hs.epoch == 1)
    Assert(PurgeableOn(h) == 2 * PgPages)
    // Epoch 2: free a whole period, given back; nothing is left to purge.
    Assert(PurgeOn(h, t0 + PurgeDelayNs))
    Assert(hs.epoch == 2)
    Assert(PurgeableOn(h) == 0)
    Assert(PgCommitted(ps[1]) == 0)
    Assert(PgCommitted(ps[2]) == 0)
    Assert(hs.pending.Load() == 0)
    // The live span keeps its pages and its bytes.
    Assert(PgCommitted(ps[0]) == PgPages)
    unsafe "ps[0] is live" {
        Assert(raw.Read(ps[0]) == 1)
        Assert(raw.Read(raw.Offset(ps[0], PgSpan - 1)) == 1)
    }
    // A span over given-back (or never committed) pages commits them
    // again: writable, and zero where the OS dropped the contents.
    q := LargeAlloc(h, PgSpan)
    Assert(Real(q))
    Assert(PgCommitted(q) == PgPages)
    unsafe "a fresh block of PgSpan bytes" {
        if Target.os == Os.Windows || Target.os == Os.Linux || Target.os == Os.Macos {
            Assert(raw.Read(q) == 0)
            Assert(raw.Read(raw.Offset(q, PgSpan - 1)) == 0)
        }
        raw.Write(q, 9)
        raw.Write(raw.Offset(q, PgSpan - 1), 9)
        Assert(raw.Read(q) == 9)
        Assert(raw.Read(raw.Offset(q, PgSpan - 1)) == 9)
    }
    // Freed in epoch 2, q's pages are young in epoch 3 and stay pending;
    // epoch 4 gives them back.
    (s: sq, i: iq) := HsSpanOf(q)
    FreePages(h, sq, iq, PgPages)
    Assert(hs.pending.Load() == 1)
    Assert(PurgeableOn(h) == PgPages)
    Assert(!PurgeOn(h, t0 + 2 * PurgeDelayNs))
    Assert(PurgeableOn(h) == PgPages)
    Assert(hs.pending.Load() == 1)
    Assert(PurgeOn(h, t0 + 3 * PurgeDelayNs))
    Assert(PurgeableOn(h) == 0)
    Assert(hs.pending.Load() == 0)
    Assert(HsCheck(h) == 1)
    HsReleaseAll(h)
}

test "RT-HeapPurge-Batch a pass over more segments than its batch leaves the rest pending; the next period's pass gives them back" {
    // PurgeBatch + 2 segments of three spans each, the middle one freed:
    // one run to give back in each segment. Untouched past their ends,
    // the spans cost commit charge, not memory.
    nseg := PurgeBatch + 2
    var hs := MtCache()
    h := raw.OfMut(mut hs)
    var mids: [34]*u8 = [raw.Null[u8](); 34]
    Assert(nseg == mids.Len())
    for k in 0..nseg {
        _ = PgTake(h, 1)
        mids[k] = PgTake(h, 2)
        _ = PgTake(h, 3)
    }
    Assert(HsCheck(h) == nseg)
    for k in 0..nseg {
        (s, i) := HsSpanOf(mids[k])
        FreePages(h, s, i, PgPages)
    }
    Assert(PurgeableOn(h) == nseg * PgPages)
    t0 := i64(1_000)
    Assert(!PurgeOn(h, t0))
    // Epoch 2: PurgeBatch runs, one a segment; the last two wait.
    Assert(PurgeOn(h, t0 + PurgeDelayNs))
    Assert(PurgeableOn(h) == (nseg - PurgeBatch) * PgPages)
    Assert(hs.pending.Load() == 1)
    Assert(PurgeOn(h, t0 + 2 * PurgeDelayNs))
    Assert(PurgeableOn(h) == 0)
    Assert(hs.pending.Load() == 0)
    for k in 0..nseg {
        Assert(PgCommitted(mids[k]) == 0)
    }
    Assert(HsCheck(h) == nseg)
    HsReleaseAll(h)
}

// PgTakeOuter takes three spans of one segment from hs and frees the outer
// two, so the segment holds two runs of free committed pages, apart; it
// returns the live middle span.
PgTakeOuter(hs: *HeapState): *u8 {
    var ps: [3]*u8 = [raw.Null[u8](); 3]
    for j in 0..3 {
        ps[j] = PgTake(hs, Trunc[u8](j + 1))
    }
    for j in [0, 2] {
        (s, i) := HsSpanOf(ps[j])
        FreePages(hs, s, i, PgPages)
    }
    Assert(PurgeableOn(hs) == 2 * PgPages)
    return ps[1]
}

test "RT-HeapPurge-Hold one hold of the cache lock gives back at most PurgeRunsPerHold runs; the pass gives back the rest in later holds" {
    // Two runs in one segment are more than one hold may give back.
    Assert(PurgeRunsPerHold < 2)
    var hs := MtCache()
    h := raw.OfMut(mut hs)
    mid := PgTakeOuter(h)
    t0 := i64(1_000)
    Assert(!PurgeOn(h, t0))
    // Epoch 2, hold by hold: each gives back one run, scanning from the
    // first segment again, and the last, finding none, clears pending.
    cur := PurgeBegin(h, t0 + PurgeDelayNs) else { 0 }
    Assert(cur == 2)
    Assert(PurgeBegin(h, t0 + PurgeDelayNs).IsNone())
    Assert(PurgeHold(h, cur) == 1)
    Assert(PurgeableOn(h) == PgPages)
    Assert(hs.pending.Load() == 1)
    Assert(PurgeHold(h, cur) == 1)
    Assert(PurgeableOn(h) == 0)
    Assert(hs.pending.Load() == 1)
    Assert(PurgeHold(h, cur) == 0)
    Assert(hs.pending.Load() == 0)
    Assert(PgCommitted(mid) == PgPages)
    unsafe "mid is live" {
        Assert(raw.Read(mid) == 2)
        Assert(raw.Read(raw.Offset(mid, PgSpan - 1)) == 2)
    }
    Assert(HsCheck(h) == 1)
    HsReleaseAll(h)
    // A whole pass over the same layout gives back both runs, in two holds.
    var hs2 := MtCache()
    h2 := raw.OfMut(mut hs2)
    mid2 := PgTakeOuter(h2)
    Assert(!PurgeOn(h2, t0))
    Assert(PurgeOn(h2, t0 + PurgeDelayNs))
    Assert(PurgeableOn(h2) == 0)
    Assert(hs2.pending.Load() == 0)
    Assert(PgCommitted(mid2) == PgPages)
    Assert(HsCheck(h2) == 1)
    HsReleaseAll(h2)
}
