// Why: the process heap needs to find, commit and reclaim backing
// pages for size-class blocks, spans and huge allocations.
//
// What: segment and span queues, idle trimming, and huge reservations.
//
// How: bucket segments by longest free run, keep empty segments on an
// idle list, and give huge blocks separate reservations that can grow
// without moving the block.

import std.raw
import std.sys

// PageAddr is the first byte of page i of segment s.
PageAddr(s: *SegHeader, i: int): *u8 {
    unsafe "page i lies inside segment s" {
        return raw.FromAddr[u8](raw.Addr(s) + Trunc[uint](i * PageBytes))
    }
}

// NewSegment reserves a segment, commits its header and links it: the
// first one at the head of hs.segs, where it stays and holds the span
// queues, every later one just after it; then on queue SpanAllFree.
NewSegment(hs: *HeapState): *SegHeader {
    p := sys.Reserve(SegBytes, SegBytes)
    if raw.IsNull(p) {
        return raw.Null[SegHeader]()
    }
    if !sys.Commit(p, HeaderCommit) {
        sys.Release(p, SegBytes)
        return raw.Null[SegHeader]()
    }
    unsafe "p is the fresh segment, its header page committed and zero" {
        s := raw.PtrCast[u8, SegHeader](p)
        (*s).magic = SegMagic
        (*s).base = raw.Addr(p)
        (*s).kind = KindSmall
        (*s).free_pages = AllFree
        (*s).bytes = SegBytes
        root := (*hs).segs
        if raw.IsNull(root) {
            (*hs).segs = s
        } else {
            n := (*root).next
            (*s).prev = root
            (*s).next = n
            if !raw.IsNull(n) {
                (*n).prev = s
            }
            (*root).next = s
        }
        QueueLink((*hs).segs, s)
        return s
    }
}

// SpanQueueOf is the span queue of a small segment whose free pages are f:
// SpanAllFree when every page is free, else the length of f's longest run
// of set bits, at most SpanMaxRun. After j steps of run &= run >> 1, bit i
// of run is set exactly when bits i to i + j of f are, so the steps until
// run is 0 are the longest run's length. O(SpanMaxRun).
SpanQueueOf(f: u64): int {
    if f == AllFree {
        return SpanAllFree
    }
    var run := f
    var n := 0
    for run != 0 && n < SpanMaxRun {
        run = run & (run >> 1)
        n += 1
    }
    return n
}

// QueueLink puts s at the head of the span queue of its free pages, among
// the queues of root (the heap's first segment); QueueUnlink takes it off
// its queue. The cache lock is held. O(1) each, besides SpanQueueOf.
QueueLink(root: *SegHeader, s: *SegHeader) {
    unsafe "root and s are segments of one cache, under its lock" {
        q := SpanQueueOf((*s).free_pages)
        h := (*root).queues[q]
        (*s).queue = Trunc[u32](q)
        (*s).queue_prev = raw.Null[SegHeader]()
        (*s).queue_next = h
        if !raw.IsNull(h) {
            (*h).queue_prev = s
        }
        (*root).queues[q] = s
        (*root).queue_mask = (*root).queue_mask | (Trunc[u64](1) << Trunc[u64](q))
    }
}

QueueUnlink(root: *SegHeader, s: *SegHeader) {
    unsafe "root and s are segments of one cache, under its lock" {
        q := int((*s).queue)
        p := (*s).queue_prev
        n := (*s).queue_next
        if raw.IsNull(p) {
            (*root).queues[q] = n
            if raw.IsNull(n) {
                (*root).queue_mask = (*root).queue_mask & ~(Trunc[u64](1) << Trunc[u64](q))
            }
        } else {
            (*p).queue_next = n
        }
        if !raw.IsNull(n) {
            (*n).queue_prev = p
        }
        (*s).queue_prev = raw.Null[SegHeader]()
        (*s).queue_next = raw.Null[SegHeader]()
    }
}

// Requeue moves s to the span queue of its free pages after they changed,
// when that is another queue. The cache lock is held.
Requeue(hs: *HeapState, s: *SegHeader) {
    unsafe "the segments of the cache, under its lock" {
        if SpanQueueOf((*s).free_pages) != int((*s).queue) {
            root := (*hs).segs
            QueueUnlink(root, s)
            QueueLink(root, s)
        }
    }
}

// SpanFind is the segment with the fewest free pages in a row that still
// holds k (1 <= k <= SpanMaxRun), with the lowest index of such a run
// there, or a null segment: the head of the first span queue from k up that
// is not empty (one Ctz64 over the queue mask), and RunIn over its map.
// O(k), whatever the number of segments.
SpanFind(hs: *HeapState, k: int): (s: *SegHeader, i: int) {
    unsafe "the segments of the cache, under its lock" {
        root := (*hs).segs
        if raw.IsNull(root) {
            return (s: root, i: -1)
        }
        m := (*root).queue_mask >> Trunc[u64](k)
        if m == 0 {
            return (s: raw.Null[SegHeader](), i: -1)
        }
        s := (*root).queues[k + raw.Ctz64(m)]
        return (s: s, i: RunIn((*s).free_pages, k))
    }
}

// CommitPages commits pages [i, i+k) of s that are not committed yet.
CommitPages(s: *SegHeader, i: int, k: int): bool {
    unsafe "pages of segment s" {
        for j in i..i + k {
            if (*s).pages[j].committed == 0 {
                if !sys.Commit(PageAddr(s, j), PageBytes) {
                    return false
                }
                (*s).pages[j].committed = 1
                (*s).pages[j].index = Trunc[u16](j)
            }
        }
    }
    return true
}

// FindRun finds k free pages in a row in some segment (a new one if
// needed); it returns the segment and the first index, or a null segment.
// Best fit over the span queues (SpanFind): O(k) for k <= SpanMaxRun,
// whatever the number of segments; the header page (bit 0) is never free.
// The segments with every page free come last, so the others fill first
// and the empty ones can stay empty for TrimHeap.
FindRun(hs: *HeapState, k: int): (s: *SegHeader, i: int) {
    (s, i) := SpanFind(hs, k)
    if !raw.IsNull(s) {
        return (s: s, i: i)
    }
    unsafe "the cache, under its lock" {
        // Edge: quick relaxed check sweeps remotely freed unowned pages before NewSegment.
        if (*hs).delayed.LoadOrd(0) != 0 {
            DrainGlobalDelayed(hs)
            (s: s2, i: i2) := SpanFind(hs, k)
            if !raw.IsNull(s2) {
                return (s: s2, i: i2)
            }
        }
    }
    n := NewSegment(hs)
    return (s: n, i: 1)
}

// RunIn is the lowest i with bits i to i + k - 1 of f all set, or -1:
// f AND-ed with itself shifted right by 1 to k - 1 has bit i set exactly
// then (a shift brings in zeros, so no run passes bit 63), and Ctz64 finds
// the lowest. O(k). RT-Heap-RunIn checks it against the bit-by-bit scan.
RunIn(f: u64, k: int): int {
    var run := f
    for j in 1..k {
        if run == 0 {
            return -1
        }
        run = run & (f >> Trunc[u64](j))
    }
    return if run == 0 { -1 } else { raw.Ctz64(run) }
}

// TakePages marks pages [i, i+k) of s used and commits them, and moves s
// to the span queue of the pages left free.
TakePages(hs: *HeapState, s: *SegHeader, i: int, k: int): bool {
    if !CommitPages(s, i, k) {
        return false
    }
    unsafe "pages of segment s, under the cache lock" {
        for j in i..i + k {
            (*s).free_pages = (*s).free_pages & ~(Trunc[u64](1) << Trunc[u64](j))
        }
        if (*s).idle == 1 {
            IdleUnlink(hs, s)
        }
    }
    Requeue(hs, s)
    return true
}

// IdleLink adds s to the head of hs's idle list and counts it (idle 0 to
// 1); IdleUnlink removes it and uncounts it (1 to 0). The cache lock is
// held. O(1) each.
IdleLink(hs: *HeapState, s: *SegHeader) {
    unsafe "the shared cache and segment s, under its lock" {
        (*s).idle = 1
        (*s).idle_prev = raw.Null[SegHeader]()
        (*s).idle_next = (*hs).idle_head
        if raw.IsNull((*hs).idle_head) {
            (*hs).idle_tail = s
        } else {
            (*(*hs).idle_head).idle_prev = s
        }
        (*hs).idle_head = s
        EmptyAdd(hs, 1)
    }
}

IdleUnlink(hs: *HeapState, s: *SegHeader) {
    unsafe "the shared cache and segment s, under its lock" {
        p := (*s).idle_prev
        n := (*s).idle_next
        if raw.IsNull(p) {
            (*hs).idle_head = n
        } else {
            (*p).idle_next = n
        }
        if raw.IsNull(n) {
            (*hs).idle_tail = p
        } else {
            (*n).idle_prev = p
        }
        (*s).idle_prev = raw.Null[SegHeader]()
        (*s).idle_next = raw.Null[SegHeader]()
        (*s).idle = 0
        EmptyAdd(hs, -1)
    }
}

// AllFree is a small segment's free_pages with every page but the header
// free.
const AllFree: u64 = 0xFFFF_FFFF_FFFF_FFFE

// TrimKeepSegs is how many empty segments keep their pages.
const TrimKeepSegs: int = 8

// EmptyAdd changes hs's count of committed empty segments by d; the cache
// lock is held.
EmptyAdd(hs: *HeapState, d: int) {
    unsafe "the shared cache, under its lock" {
        (*hs).empty += d
        if d > 0 && (*hs).empty == TrimKeepSegs + 1 {
            // Edge: none needed; a hint for TrimHeap, which rechecks under
            // the lock.
            (*hs).over.Store(1)
        } else if d < 0 && (*hs).empty == TrimKeepSegs {
            (*hs).over.Store(0)
        }
    }
}

/// TrimHeap releases up to TrimHeapBatch empty segments beyond the
/// TrimKeepSegs empty ones that keep their pages, the ones empty longest
/// first, and says whether it did any. Called by an idle carrier (std.task
/// Idle), never on an allocation or a free. Each segment costs O(1) list
/// steps and one system call, under the cache lock: an empty segment holds
/// no block and none of its pages is on a list, so nothing reads it once it
/// is off the segment list and its span queue. The heap's first segment,
/// which holds the span queues, stays: its pages above the header are
/// decommitted instead, and a later TakePages commits each again through
/// its committed flag (so the Decommit cannot move outside the lock without
/// a TakePages committing a page it then drops). The lock is let go between
/// segments, so an allocation waits for one system call at most.
export TrimHeap(): bool {
    if raw.IsNull(R()) {
        return false
    }
    return TrimOn(HS())
}

// TrimOn is TrimHeap over the cache hs.
TrimOn(hs: *HeapState): bool {
    var did := false
    unsafe "the shared cache, under its lock" {
        // Edge: quick relaxed check reclaims unowned pages freed remotely before trimming.
        if (*hs).delayed.LoadOrd(0) != 0 {
            Lock(&(*hs).lock)
            DrainGlobalDelayed(hs)
            Unlock(&(*hs).lock)
        }
        for _ in 0..TrimHeapBatch {
            // Edge: none needed; a hint, and a missed trim waits for the
            // next idle pass.
            if (*hs).over.Load() == 0 {
                return did
            }
            Lock(&(*hs).lock)
            s := (*hs).idle_tail
            if (*hs).empty <= TrimKeepSegs || raw.IsNull(s) {
                Unlock(&(*hs).lock)
                return did
            }
            IdleUnlink(hs, s)
            root := (*hs).segs
            if raw.Same(s, root) {
                sys.Decommit(PageAddr(s, 1), SegBytes - PageBytes)
                for j in 1..64 {
                    (*s).pages[j].committed = 0
                }
            } else {
                // Not the first segment, so prev is not null.
                p := (*s).prev
                n := (*s).next
                (*p).next = n
                if !raw.IsNull(n) {
                    (*n).prev = p
                }
                QueueUnlink(root, s)
                sys.Release(raw.PtrCast[SegHeader, u8](s), SegBytes)
            }
            Unlock(&(*hs).lock)
            did = true
        }
    }
    return did
}

// TrimHeapBatch bounds the segments one TrimHeap call trims (16 MiB), so
// an idle carrier returns to its poller soon.
const TrimHeapBatch: int = 4

/// HeapEmptySegments is the count of empty segments that keep committed
/// pages, for the trim tests.
/// O(1): one read of the kept count under the cache lock; allocates nothing.
export HeapEmptySegments(): int {
    if raw.IsNull(R()) {
        return 0
    }
    hs := HS()
    unsafe "the shared cache, under its lock" {
        Lock(&(*hs).lock)
        DrainGlobalDelayed(hs)
        n := (*hs).empty
        Unlock(&(*hs).lock)
        return n
    }
}

// FreePages returns pages [i, i+k) of s to the segment (still committed),
// stamps them with the purge epoch (PurgeOn decommits them once they have
// stayed free a period), moves s to the span queue of its free pages, and
// makes it idle when every page is free.
FreePages(hs: *HeapState, s: *SegHeader, i: int, k: int) {
    unsafe "pages of segment s, under the cache lock" {
        // Edge: a hint for HeapPurgePending, read without the lock.
        (*hs).pending.Store(1)
        for j in i..i + k {
            (*s).pages[j].freed = (*hs).epoch
            (*s).pages[j].class = 0
            (*s).pages[j].span = 0
            (*s).pages[j].used = 0
            (*s).pages[j].bump = 0
            (*s).pages[j].free = raw.Null[u8]()
            (*s).pages[j].xnext = raw.Null[PageMeta]()
            // Edge: under hs.lock with zero live blocks; clear page ownership and xthread_free.
            (*s).pages[j].owner.StoreOrd(0, 2)
            (*s).pages[j].xthread_free.StoreOrd(DelayUse, 2)
            (*s).free_pages = (*s).free_pages | (Trunc[u64](1) << Trunc[u64](j))
        }
        if (*s).free_pages == AllFree && (*s).idle == 0 {
            IdleLink(hs, s)
        }
    }
    Requeue(hs, s)
}

// LargeAlloc takes a span of whole pages for 8 KiB < n <= 1 MiB.
LargeAlloc(hs: *HeapState, n: int): *u8 {
    k := (n + PageBytes - 1) / PageBytes
    (s, i) := FindRun(hs, k)
    if raw.IsNull(s) || !TakePages(hs, s, i, k) {
        return raw.Null[u8]()
    }
    unsafe "the span's pages, under the cache lock" {
        (*s).pages[i].class = SpanHead
        (*s).pages[i].span = Trunc[u16](k)
        for j in i + 1..i + k {
            (*s).pages[j].class = SpanTail
            (*s).pages[j].block = Trunc[u16](i)
        }
    }
    return PageAddr(s, i)
}

// HugeAlloc gives a request over 1 MiB, or aligned beyond 4 KiB, its own
// reservation. The request's pages are committed whole, so the commit
// limit fails here; the reservation spans HugeSpare times them (at most
// HugeSpareMax more, and only while HugeSpareBudget lasts), or just them
// when the address space refuses the larger one, so HeapResize can grow
// the block in place by committing more of it. A growing list then
// neither copies its elements nor touches fresh pages for them at each
// doubling, as it would with a new block.
HugeAlloc(size: int, align: int): *u8 {
    var lead := PageBytes
    if align > lead {
        lead = align
    }
    var res_align := SegBytes
    if align > res_align {
        res_align = align
    }
    if size > (1 << 46) {
        return raw.Null[u8]()
    }
    total := (lead + size + PageBytes - 1) / PageBytes * PageBytes
    // The spare part is total * 15 below HugeSpareMax, which the compare
    // keeps from wrapping, else HugeSpareMax; total is under 2^63 - 2^34
    // (lead is at most MaxAlign, size at most 2^46), so the sum does
    // not wrap either. Wrapping operators keep their checks out of every
    // program's heap.
    var extra := HugeSpareMax
    if total < HugeSpareMax / (HugeSpare - 1) {
        extra = total *% (HugeSpare - 1)
    }
    // Edge: the atomic debit tests the shared spare budget's old balance.
    // An insufficient balance leaves the allocation with no spare and
    // restores the debit.
    hs := HS()
    unsafe "the RtState page" {
        if (*hs).spare.Add(0 -% extra) < extra {
            // Edge: refund the failed debit without losing other updates.
            _ = (*hs).spare.Add(extra)
            extra = 0
        }
    }
    var base := sys.Reserve(total +% extra, res_align)
    if raw.IsNull(base) && extra != 0 {
        unsafe "the RtState page" {
            // Edge: refund the spare debit before retrying without spare.
            _ = (*hs).spare.Add(extra)
        }
        extra = 0
        base = sys.Reserve(total, res_align)
    }
    if raw.IsNull(base) {
        return base
    }
    if !sys.Commit(base, total) {
        sys.Release(base, total +% extra)
        unsafe "the RtState page" {
            // Edge: return the spare charge after releasing the reservation.
            _ = (*hs).spare.Add(extra)
        }
        return raw.Null[u8]()
    }
    unsafe "base is the fresh reservation, its first total bytes committed" {
        p := raw.Offset(base, lead)
        HugeHeader(base, base, total +% extra, total - lead, extra)
        HugeHeader(raw.Offset(p, -PageBytes), base, total +% extra, total - lead, extra)
        return p
    }
}

// HugeSpare is how many times a huge block's first pages its reservation
// spans, HugeSpareMax the most address space one block reserves past them
// (16 GiB), and HugeSpareBudget the most all live huge blocks reserve past
// what they first commit (64 GiB, an eighth of a 39-bit AArch64 address
// space). A list that doubles from a block's first size grows in place four
// times before it needs a new block. Address space is not memory: the part
// not committed costs no commit charge and no page. It is virtual size,
// though: a request aligned over 4 KiB is huge too, so 100 bytes at an
// alignment of 8 KiB reserve 2 MiB. Where the address space is limited
// (Linux RLIMIT_AS, ulimit -v), HeapInit leaves the budget at 0 and a huge
// block reserves only its pages, as other reservations need that space. On
// Linux a growing huge block is two mappings (the committed pages and the
// rest), one more than before against vm.max_map_count.
const HugeSpare: int = 16
const HugeSpareMax: int = 1 << 34
const HugeSpareBudget: int = 1 << 36

// HugeGrow commits the pages of p's reservation that a size of new needs
// past its capacity, and says whether it could: false when new does not
// fit the reservation, or the OS refuses the commit (the commit limit), and
// then nothing changed. Both headers of the reservation (the one at base,
// and the one below p, which HeaderOf reads at an alignment of 4 MiB or
// more) get the new capacity. Only the block's owner resizes or frees it,
// so the headers need no lock.
HugeGrow(h: *SegHeader, p: *u8, new: int): bool {
    unsafe "h is the header of p's huge reservation; p is live" {
        // The offsets lie inside the reservation (bytes, under 2^63):
        // lead < bytes, new <= bytes - lead once past the compare, and the
        // page rounding stays under bytes, so the wrapping operators are
        // exact.
        base := (*h).base
        lead := Trunc[int](raw.Addr(p) -% base)
        if new > (*h).bytes -% lead {
            return false
        }
        have := lead +% (*h).cap
        want := (lead +% new +% (PageBytes - 1)) & -PageBytes
        if !sys.Commit(raw.FromAddr[u8](base +% Trunc[uint](have)), want -% have) {
            return false
        }
        cap := want -% lead
        (*raw.PtrCast[u8, SegHeader](raw.Offset(p, -PageBytes))).cap = cap
        (*raw.FromAddr[SegHeader](base)).cap = cap
        return true
    }
}

// HugeHeader writes a huge reservation's header at at: bytes is the whole
// reservation (what Release takes), cap the committed bytes from the block's
// start.
HugeHeader(at: *u8, base: *u8, total: int, cap: int, extra: int) {
    unsafe "at is committed memory of the reservation" {
        h := raw.PtrCast[u8, SegHeader](at)
        (*h).magic = SegMagic
        (*h).base = raw.Addr(base)
        (*h).kind = KindHuge
        (*h).bytes = total
        (*h).cap = cap
        (*h).free_pages = Trunc[u64](extra)
    }
}

// HeaderOf finds the header for a real block p: just below p when align is
// at least a segment (the huge block is then segment-aligned itself), else
// at p's 4 MiB-aligned base.
HeaderOf(p: *u8, align: int): *SegHeader {
    unsafe "p is a block this heap returned" {
        if align >= SegBytes {
            return raw.PtrCast[u8, SegHeader](raw.Offset(p, -PageBytes))
        }
        return raw.FromAddr[SegHeader](raw.Addr(p) & ~(Trunc[uint](SegBytes) - 1))
    }
}
