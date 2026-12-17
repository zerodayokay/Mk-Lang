// Why: a heap that only ever adds segments makes every span search walk
// all of them and keeps their address space and headers forever after a
// spike; the empty segments beyond the kept ones must go back to the OS,
// and a run of free pages must be found without the walk.
//
// What: the RT-HeapSpans- blocks: TrimReleases over the process heap;
// QueueOf, Model, ScanCount, DrainRetry and PrivateTrim over private
// caches (MtCache)
// whose span queues, segment list and idle list are checked whole.
//
// How: the span queues are checked against the first, linear search (the
// segment walk with RunScan, kept here as HsScan) and against a walk of the
// segment list after every step of a seeded run of span allocations and
// frees; ScanCount counts the walk's visits over 8 to 256 fragmented
// segments where SpanFind reads one queue head. Each private cache's
// segments are released at the block's end (HsReleaseAll).

import std.raw
import std.sys

const HsSpike: int = 96

test "RT-HeapSpans-TrimReleases empty segments beyond the kept ones leave the segment list, and the heap serves spans again" {
    var blocks: [96]*u8 = [raw.Null[u8](); 96]
    s0 := HeapSegments()
    for round in 0..2 {
        for i in 0..HsSpike {
            p := HeapAlloc(1 << 20, 16)
            Assert(Real(p))
            unsafe "a fresh block of 1 MiB" {
                raw.Write(p, Trunc[u8](i + round + 1))
                raw.Write(raw.Offset(p, (1 << 20) - 1), Trunc[u8](i + round + 2))
            }
            blocks[i] = p
        }
        Assert(HeapSegments() >= s0 + HsSpike / 3 - 3 * s0)
        for i in 0..HsSpike {
            unsafe "the block was written above" {
                Assert(raw.Read(blocks[i]) == Trunc[u8](i + round + 1))
                Assert(raw.Read(raw.Offset(blocks[i], (1 << 20) - 1)) == Trunc[u8](i + round + 2))
            }
            HeapFree(blocks[i], 1 << 20, 16)
        }
        for TrimHeap() {
        }
        Assert(HeapEmptySegments() <= TrimKeepSegs)
        // The segments that hold blocks are the ones of the start; of the
        // rest, TrimKeepSegs empty ones stay, and the heap's first segment
        // may stay with its pages decommitted.
        Assert(HeapSegments() <= s0 + TrimKeepSegs + 1)
    }
}

// HsReleaseAll releases every segment of the private cache hs, whose
// blocks are not used past the call.
HsReleaseAll(hs: *HeapState) {
    unsafe "the private cache's segments, whose blocks are not used past here" {
        var s := (*hs).segs
        for !raw.IsNull(s) {
            n := (*s).next
            sys.Release(raw.PtrCast[SegHeader, u8](s), SegBytes)
            s = n
        }
        (*hs).segs = raw.Null[SegHeader]()
    }
}

// HsLongest is the longest run of set bits in f, bit by bit.
HsLongest(f: u64): int {
    var best := 0
    var cur := 0
    for b in 0..64 {
        if (f >> Trunc[u64](b)) & 1 == 1 {
            cur += 1
            if cur > best {
                best = cur
            }
        } else {
            cur = 0
        }
    }
    return best
}

// HsQueueRef is the span queue a segment with free map f belongs on, from
// HsLongest.
HsQueueRef(f: u64): int {
    if f == AllFree {
        return SpanAllFree
    }
    l := HsLongest(f)
    return if l > SpanMaxRun { SpanMaxRun } else { l }
}

// HsScan is the first, linear search: the first segment in list order with
// k free pages in a row (RunScan), its run's index, and how many segments
// it visited.
HsScan(hs: *HeapState, k: int): (s: *SegHeader, i: int, visits: int) {
    var visits := 0
    unsafe "the private cache's segments" {
        var s := (*hs).segs
        for !raw.IsNull(s) {
            visits += 1
            i := RunScan((*s).free_pages, k)
            if i >= 0 {
                return (s, i, visits)
            }
            s = (*s).next
        }
    }
    return (s: raw.Null[SegHeader](), i: -1, visits)
}

// HsCheck asserts that the private cache hs is consistent and returns its
// segment count: the segment list's back links; each segment on the queue
// of its free map; every queue holding exactly those segments, with
// consistent links and its mask bit set exactly when it is not empty; and
// the idle count equal to the committed segments with every page free.
HsCheck(hs: *HeapState): int {
    var n := 0
    var idle := 0
    unsafe "the private cache's segments" {
        root := (*hs).segs
        var prev := raw.Null[SegHeader]()
        var s := root
        for !raw.IsNull(s) {
            Assert(raw.Same((*s).prev, prev))
            Assert(int((*s).queue) == HsQueueRef((*s).free_pages))
            Assert(int((*s).queue) == SpanQueueOf((*s).free_pages))
            if (*s).idle == 1 {
                Assert((*s).free_pages == AllFree)
                idle += 1
            }
            n += 1
            prev = s
            s = (*s).next
        }
        Assert((*hs).empty == idle)
        if raw.IsNull(root) {
            return 0
        }
        var on := 0
        for q in 0..SpanQueues {
            var c := (*root).queues[q]
            Assert((((*root).queue_mask >> Trunc[u64](q)) & 1 == 1) == !raw.IsNull(c))
            var back := raw.Null[SegHeader]()
            for !raw.IsNull(c) {
                Assert(int((*c).queue) == q)
                Assert(raw.Same((*c).queue_prev, back))
                on += 1
                back = c
                c = (*c).queue_next
            }
        }
        Assert((*root).queue_mask >> Trunc[u64](SpanQueues) == 0)
        Assert(on == n)
    }
    return n
}

test "RT-HeapSpans-QueueOf the span queue of a free map equals the bit-by-bit longest run" {
    var x: u64 = 0x2545_F491_4F6C_DD1D
    for t in 0..200_000 {
        var f: u64 = ~Trunc[u64](0)
        for _ in 0..(t % 5) {
            x ^= x << 13
            x ^= x >> 7
            x ^= x << 17
            f &= x
        }
        // A small segment's map never has bit 0, the header page.
        f &= AllFree
        if t == 1 {
            f = 0
        } else if t == 2 {
            f = AllFree
        } else if t == 3 {
            f = AllFree & ~(Trunc[u64](1) << 63)
        } else if t == 4 {
            f = Trunc[u64](0xFFFF) << 48
        } else if t == 5 {
            f = Trunc[u64](0x7FFF) << 49
        }
        Assert(SpanQueueOf(f) == HsQueueRef(f))
    }
    Assert(SpanQueueOf(AllFree) == SpanAllFree)
    Assert(SpanQueueOf(AllFree & ~(Trunc[u64](1) << 63)) == SpanMaxRun)
    Assert(SpanQueueOf(Trunc[u64](0x7FFF) << 49) == 15)
    Assert(SpanQueueOf(0) == 0)
}

// HsSpan is one live span of the Model block: its segment, first page and
// pages.
struct HsSpan {
    s: *SegHeader
    i: int
    k: int
}

test "RT-HeapSpans-Model seeded span allocations and frees keep the queues exact, and a new segment comes only when no segment has the run" {
    var hs := MtCache()
    var live: [48]HsSpan = [Zero[HsSpan](); 48]
    var nlive := 0
    var x: u64 = 0x9E37_79B9_7F4A_7C15
    for _ in 0..1_500 {
        x ^= x << 13
        x ^= x >> 7
        x ^= x << 17
        r := Trunc[int](x >> 8)
        if nlive == 48 || (nlive > 0 && r % 5 < 2) {
            j := (r >> 4) % nlive
            sp := live[j]
            FreePages(raw.OfMut(mut hs), sp.s, sp.i, sp.k)
            nlive -= 1
            live[j] = live[nlive]
        } else {
            k := 1 + (r >> 4) % SpanMaxRun
            n0 := HsCheck(raw.OfMut(mut hs))
            (s: ref, i: ref_i, ..) := HsScan(raw.OfMut(mut hs), k)
            (s, i) := FindRun(raw.OfMut(mut hs), k)
            Assert(!raw.IsNull(s))
            unsafe "the private cache's segments" {
                if raw.IsNull(ref) {
                    // No segment held the run: a new one, its first page.
                    Assert(HsCheck(raw.OfMut(mut hs)) == n0 + 1 && i == 1)
                    Assert((*s).free_pages == AllFree)
                } else {
                    Assert(ref_i >= 0)
                    Assert(HsCheck(raw.OfMut(mut hs)) == n0)
                    Assert(i == RunScan((*s).free_pages, k))
                    // Best fit: no segment holding the run is on a lower
                    // queue.
                    var t := hs.segs
                    for !raw.IsNull(t) {
                        if RunScan((*t).free_pages, k) >= 0 {
                            Assert(SpanQueueOf((*t).free_pages) >= SpanQueueOf((*s).free_pages))
                        }
                        t = (*t).next
                    }
                }
            }
            Assert(TakePages(raw.OfMut(mut hs), s, i, k))
            live[nlive] = HsSpan(s, i, k)
            nlive += 1
        }
        _ = HsCheck(raw.OfMut(mut hs))
    }
    for j in 0..nlive {
        FreePages(raw.OfMut(mut hs), live[j].s, live[j].i, live[j].k)
    }
    n := HsCheck(raw.OfMut(mut hs))
    Assert(hs.empty == n)
    HsReleaseAll(raw.OfMut(mut hs))
}

// HsFragment sets segment s's free map to f, as spans taken and freed
// would, and moves it to its queue; its pages are never used.
HsFragment(hs: *HeapState, s: *SegHeader, f: u64) {
    unsafe "a segment of the private cache" {
        (*s).free_pages = f
    }
    Requeue(hs, s)
}

test "RT-HeapSpans-ScanCount the linear search visits every fragmented segment, the span queues read one head" {
    // n segments whose longest free run is one page, and one more, the
    // last in list order, with a run of 16: the walk visits n + 1
    // segments for every k from 2 to 16; SpanFind reads the head of the
    // first non-empty queue from k up and finds the same segment.
    for n in [8, 64, 256] {
        var hs := MtCache()
        var last := raw.Null[SegHeader]()
        for j in 0..n + 1 {
            s := NewSegment(raw.OfMut(mut hs))
            Assert(!raw.IsNull(s))
            if j == 0 {
                // The first segment, at the head of the list.
                HsFragment(raw.OfMut(mut hs), s, 0x5555_5555_5555_5554)
            } else if j == 1 {
                // Every later segment goes just after the first, so this
                // one ends up last.
                HsFragment(raw.OfMut(mut hs), s, 0x5555_5555_5555_5554 | (Trunc[u64](0xFFFF) << 40))
                last = s
            } else {
                HsFragment(raw.OfMut(mut hs), s, 0x5555_5555_5555_5554)
            }
        }
        Assert(HsCheck(raw.OfMut(mut hs)) == n + 1)
        for k in 2..SpanMaxRun + 1 {
            (s: ref, i: ref_i, visits) := HsScan(raw.OfMut(mut hs), k)
            Assert(raw.Same(ref, last) && ref_i == 40 && visits == n + 1)
            (s, i) := SpanFind(raw.OfMut(mut hs), k)
            Assert(raw.Same(s, last) && i == 40)
        }
        // k of 1: every segment holds it; the walk stops at the first,
        // and best fit takes a segment of queue 1, not the one with the
        // 16-page run.
        (s: ref1, visits: v1, ..) := HsScan(raw.OfMut(mut hs), 1)
        Assert(raw.Same(ref1, hs.segs) && v1 == 1)
        (s: s1, ..) := SpanFind(raw.OfMut(mut hs), 1)
        unsafe "the private cache's segments" {
            Assert((*s1).queue == 1 && !raw.Same(s1, last))
        }
        // Past every run: the walk visits all, SpanFind reads the mask.
        HsFragment(raw.OfMut(mut hs), last, 0x5555_5555_5555_5554)
        (s: miss, visits: v2, ..) := HsScan(raw.OfMut(mut hs), 2)
        Assert(raw.IsNull(miss) && v2 == n + 1)
        (s: miss2, ..) := SpanFind(raw.OfMut(mut hs), 2)
        Assert(raw.IsNull(miss2))
        HsReleaseAll(raw.OfMut(mut hs))
    }
}

test "RT-HeapSpans-DrainRetry with no free run queued, FindRun drains remote frees and takes the page they emptied, not a new segment" {
    // Nine blocks of 8 KiB: page 1 full (eight), page 2 started. The map
    // is then made full, as if every other page were taken; the eight
    // blocks of page 1 are freed remotely, so only the delayed drain can
    // empty it.
    var hs := MtCache()
    var bs: [9]*u8 = [raw.Null[u8](); 9]
    for j in 0..9 {
        bs[j] = SmallAlloc(raw.OfMut(mut hs), 31)
        Assert(Real(bs[j]))
    }
    seg := hs.segs
    (s: s0, i: page) := HsSpanOf(bs[0])
    Assert(raw.Same(s0, seg) && page == 1)
    HsFragment(raw.OfMut(mut hs), seg, 0)
    unsafe "the private cache's segment" {
        m := raw.Of(&(*seg).pages[1])
        for j in 0..8 {
            FreeRemote(raw.OfMut(mut hs), m, bs[j])
        }
        Assert(hs.delayed.Load() == raw.Addr(m))
        (s, i) := FindRun(raw.OfMut(mut hs), 1)
        Assert(raw.Same(s, seg) && i == 1)
        Assert(hs.delayed.Load() == 0)
        Assert((*m).class == 0)
    }
    Assert(HsCheck(raw.OfMut(mut hs)) == 1)
    HsReleaseAll(raw.OfMut(mut hs))
}

// HsSpanOf is the segment and first page of a large block p.
HsSpanOf(p: *u8): (s: *SegHeader, i: int) {
    return (s: HeaderOf(p, 16), i: Trunc[int]((raw.Addr(p) & Trunc[uint](SegBytes - 1)) >> 16))
}

test "RT-HeapSpans-PrivateTrim a private cache trims its own idle list: the first segment is decommitted, the rest released" {
    // Twelve segments of three 1 MiB spans each, all freed: twelve idle,
    // TrimKeepSegs of them stay. Freed in allocation order, the first
    // segment empties first and is trimmed first, in place; freed in the
    // other order with one span of the first segment kept, every trimmed
    // segment is released.
    for order in 0..2 {
        var hs := MtCache()
        var ps: [36]*u8 = [raw.Null[u8](); 36]
        for j in 0..36 {
            ps[j] = LargeAlloc(raw.OfMut(mut hs), 1 << 20)
            Assert(Real(ps[j]))
            unsafe "a fresh block of 1 MiB" {
                raw.Write(ps[j], Trunc[u8](j + 1))
            }
        }
        Assert(HsCheck(raw.OfMut(mut hs)) == 12)
        first := hs.segs
        (s: s0, ..) := HsSpanOf(ps[0])
        Assert(raw.Same(s0, first))
        for t in 0..36 {
            j := if order == 0 { t } else { 35 - t }
            if order == 1 && j == 0 {
                continue
            }
            (s, i) := HsSpanOf(ps[j])
            FreePages(raw.OfMut(mut hs), s, i, 16)
        }
        idle := if order == 0 { 12 } else { 11 }
        Assert(hs.empty == idle)
        Assert(HsCheck(raw.OfMut(mut hs)) == 12)
        var steps := 0
        for TrimOn(raw.OfMut(mut hs)) {
            steps += 1
        }
        Assert(steps >= 1)
        Assert(hs.empty == TrimKeepSegs)
        Assert(raw.Same(hs.segs, first))
        unsafe "the private cache's first segment" {
            if order == 0 {
                // Trimmed in place: still listed, its pages decommitted.
                Assert(HsCheck(raw.OfMut(mut hs)) == TrimKeepSegs + 1)
                Assert((*first).idle == 0)
                for j in 1..64 {
                    Assert((*first).pages[j].committed == 0)
                }
            } else {
                // Still holds ps[0]; every trimmed segment released.
                Assert(HsCheck(raw.OfMut(mut hs)) == TrimKeepSegs + 1)
                Assert(raw.Read(ps[0]) == 1)
            }
        }
        // The cache serves spans again, from the segments it kept.
        for _ in 0..6 {
            p := LargeAlloc(raw.OfMut(mut hs), 1 << 20)
            Assert(Real(p))
            unsafe "a fresh block of 1 MiB" {
                raw.Write(p, 7)
                raw.Write(raw.Offset(p, (1 << 20) - 1), 9)
                Assert(raw.Read(p) == 7)
            }
        }
        Assert(HsCheck(raw.OfMut(mut hs)) == TrimKeepSegs + 1)
        HsReleaseAll(raw.OfMut(mut hs))
    }
}
