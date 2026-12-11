// Why: a burst of large blocks leaves pages free but still committed in
// segments that hold other blocks, and TrimHeap returns only whole empty
// segments past the TrimKeepSegs it keeps, so a process that has gone
// quiet would hold that memory for good; giving every free page back at
// once would make a busy process commit the same pages again and again.
//
// What: PurgeHeap, HeapPurgePending, PurgeDelayNs, and HeapPurgeablePages
// for the tests.
//
// How: FreePages stamps each freed page with the cache's purge epoch,
// which a purge pass advances at most once per PurgeDelayNs. A pass gives
// back (sys.Discard) every free committed page whose stamp is at least two
// epochs old, so free for a whole period at least, a run of neighbours per
// call, and clears its committed flag, so the next TakePages commits it
// again (the path TrimHeap's decommit of the first segment already uses).
// A pass drops the cache lock after each run it gives back, so the other
// carriers wait behind one system call at most, and scans again from the
// first segment, since a segment it saw may be gone once the lock is free.
// An idle carrier calls PurgeHeap (std.task Idle), and while a purge is
// pending it wakes after PurgeDelayNs at the latest, so a quiet process
// gives the pages back within about two periods. Purging a page in the
// middle of the free run of an idle segment keeps the segment, but not its
// memory, for TrimHeap's kept segments.

import std.raw
import std.sys

/// PurgeDelayNs is the purge period: a free page is given back once it has
/// stayed free for one to two of them, and an idle carrier with a purge
/// pending waits at most this long (1 s).
export const PurgeDelayNs: i64 = 1_000_000_000

// PurgeBatch bounds the system calls of one pass: once it has given back
// that many runs it stops, and the pages past them wait for the next
// period.
const PurgeBatch: int = 32

// PurgeRunsPerHold bounds the system calls made under one hold of the
// cache lock: a pass drops the lock after each run it gives back, so an
// allocation or a free on another carrier waits behind one sys.Discard at
// most, not a whole batch.
const PurgeRunsPerHold: int = 1

// PurgeAge is how many epochs a page's stamp must lag the current one: two,
// so a page freed late in one period waits through the whole next one.
const PurgeAge: u32 = 2

/// PurgeHeap gives back the pages of the process heap that have stayed free
/// a whole purge period, and says whether it gave back any. A pass runs at
/// most once per PurgeDelayNs and only while HeapPurgePending; otherwise it
/// costs one atomic load. Called by an idle carrier (std.task Idle), never
/// on an allocation or a free.
export PurgeHeap(): bool {
    if raw.IsNull(R()) {
        return false
    }
    hs := HS()
    unsafe "the RtState page" {
        // Edge: none needed; hints, rechecked under the lock, and a missed
        // pass waits for the next idle one.
        if (*hs).pending.Load() == 0 {
            return false
        }
        now := sys.Now()
        at := (*hs).epoch_at.Load()
        if at != 0 && now - at < PurgeDelayNs {
            return false
        }
        return PurgeOn(hs, now)
    }
}

/// HeapPurgePending says whether some free page of the process heap may
/// still be committed, so an idle carrier should come back for a purge
/// pass (std.task Idle caps its wait at PurgeDelayNs then). O(1): one
/// atomic load; allocates nothing.
export HeapPurgePending(): bool {
    if raw.IsNull(R()) {
        return false
    }
    hs := HS()
    unsafe "the RtState page" {
        // Edge: none needed; a hint.
        return (*hs).pending.Load() != 0
    }
}

// PurgeOn is PurgeHeap over the cache hs at time now (sys.Now()'s
// nanoseconds; the tests pass their own): at most one pass per
// PurgeDelayNs. The pass starts a new epoch under the cache lock, then
// gives back at most PurgeBatch runs of pages, PurgeRunsPerHold per hold
// of the lock (PurgeHold). O(s) page tests per hold for the s segments,
// and one system call per run of pages it gives back.
PurgeOn(hs: *HeapState, now: i64): bool {
    cur := PurgeBegin(hs, now) else {
        return false
    }
    var did := false
    var runs := 0
    for runs < PurgeBatch {
        n := PurgeHold(hs, cur)
        if n == 0 {
            break
        }
        runs += n
        did = true
    }
    return did
}

// PurgeBegin starts a purge pass over the cache hs at time now, under the
// cache lock: it frees the remotely emptied pages first, then, unless a
// pass ran less than PurgeDelayNs ago, advances the purge epoch and
// returns it; none otherwise. Another carrier's PurgeOn in the same
// period then finds the new epoch_at and does nothing.
PurgeBegin(hs: *HeapState, now: i64): ?u32 {
    unsafe "the shared cache, under its lock" {
        Lock(&(*hs).lock)
        // Edge: quick relaxed check frees remotely emptied pages before the pass.
        if (*hs).delayed.LoadOrd(0) != 0 {
            DrainGlobalDelayed(hs)
        }
        // Edge: none needed for the loads; written under the lock only.
        at := (*hs).epoch_at.Load()
        if at != 0 && now - at < PurgeDelayNs {
            Unlock(&(*hs).lock)
            return none
        }
        (*hs).epoch = (*hs).epoch +% 1
        // Edge: none needed; PurgeHeap's skip reads it as a hint.
        (*hs).epoch_at.Store(now)
        cur := (*hs).epoch
        Unlock(&(*hs).lock)
        return some(cur)
    }
}

// PurgeHold is one hold of the cache lock in a purge pass of epoch cur: it
// scans the segments from the first, gives back (sys.Discard) at most
// PurgeRunsPerHold runs of free committed pages whose stamps lag cur by
// PurgeAge or more, and returns how many it gave back. A scan that reaches
// the end with none to give back and no younger free committed page
// either clears pending. Nothing it saw outlives the unlock: once the lock
// is dropped TrimHeap may release a segment and FreePages change any, so
// the next hold starts again from the first segment.
PurgeHold(hs: *HeapState, cur: u32): int {
    var runs := 0
    unsafe "the shared cache and its segments, under its lock" {
        Lock(&(*hs).lock)
        var left := false
        var s := (*hs).segs
        for !raw.IsNull(s) && runs < PurgeRunsPerHold {
            var j := 1
            for j < 64 && runs < PurgeRunsPerHold {
                if !PageFreeCommitted(s, j) {
                    j += 1
                    continue
                }
                if cur -% (*s).pages[j].freed < PurgeAge {
                    left = true
                    j += 1
                    continue
                }
                var k := j + 1
                for k < 64 && PageFreeCommitted(s, k) && cur -% (*s).pages[k].freed >= PurgeAge {
                    k += 1
                }
                sys.Discard(PageAddr(s, j), (k - j) * PageBytes)
                for x in j..k {
                    (*s).pages[x].committed = 0
                }
                runs += 1
                j = k
            }
            s = (*s).next
        }
        if runs == 0 && !left {
            // Edge: under the lock, after a whole scan that found nothing
            // free and committed; a FreePages after the unlock sets it
            // again.
            (*hs).pending.Store(0)
        }
        Unlock(&(*hs).lock)
    }
    return runs
}

// PageFreeCommitted reports whether page j of the small segment s is free
// and still committed. The cache lock is held.
PageFreeCommitted(s: *SegHeader, j: int): bool {
    unsafe "a page of segment s, under the cache lock" {
        return ((*s).free_pages >> Trunc[u64](j)) & 1 == 1 && (*s).pages[j].committed == 1
    }
}

/// HeapPurgeablePages counts the free pages of the process heap that are
/// still committed, for the purge tests. O(s) for the s segments, under the
/// cache lock; allocates nothing.
export HeapPurgeablePages(): int {
    if raw.IsNull(R()) {
        return 0
    }
    return PurgeableOn(HS())
}

// PurgeableOn is HeapPurgeablePages over the cache hs.
PurgeableOn(hs: *HeapState): int {
    var n := 0
    unsafe "the shared cache and its segments, under its lock" {
        Lock(&(*hs).lock)
        var s := (*hs).segs
        for !raw.IsNull(s) {
            for j in 1..64 {
                if PageFreeCommitted(s, j) {
                    n += 1
                }
            }
            s = (*s).next
        }
        Unlock(&(*hs).lock)
    }
    return n
}
