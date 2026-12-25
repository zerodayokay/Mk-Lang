// Why: removing a fault filter must take effect even when no new snapshot
// slab can be allocated, and handlers that lease a snapshot must see one
// fixed list of filters for the whole lease.
//
// What: the RT-FaultFilter-* blocks over std/rt/fault_filter.mk: removal
// with every slab allocation failing, a lease taken before such a removal,
// adds and removals after it, and a reader thread leasing while they run.
//
// How: FilterRemoveWith is given an allocator that always fails; the filter
// words a lease sees are read back through FilterLeaseBegin, FilterSnapLen
// and FilterSnapFn, as std.runtime's fault hook reads them. In the
// concurrent block the writer's rounds start once the reader has taken a
// lease, and every eighth round waits, by a handshake through atomics, until
// the reader holds a lease on a tombstoned slab, removes one more filter in
// place under it and then lets the lease read its list again; how the two
// threads are scheduled changes no verdict.

import std.raw
import std.sys

// FfHook is the fault hook FilterAdd installs; it handles no fault.
FfHook(os: *u8, kind: u32, addr: uint, pc: uint): bool {
    return false
}

// FfNoSlab is an allocator with nothing left.
FfNoSlab(need: int): uint {
    return 0
}

// FfAdd registers the filter word w.
FfAdd(w: u64): u64 {
    id := FilterAdd(w, FfHook)
    Assert(id != 0)
    return id
}

// FfRemoveNoMemory removes id with every slab allocation failing.
FfRemoveNoMemory(id: u64) {
    FilterRemoveWith(id, FfNoSlab)
}

// FfLeased is the filter words lease l sees, packed one per byte (each word
// is below 256), first filter lowest.
FfLeased(l: &FilterLease): u64 {
    n := FilterSnapLen(l.snap)
    Assert(n <= 8)
    var out: u64 = 0
    for i in 0..n {
        w := FilterSnapFn(l.snap, i)
        Assert(w != 0 && w < 256)
        out |= w << (8 * Trunc[u64](i))
    }
    return out
}

// FfNow is the filter words a lease taken now sees.
FfNow(): u64 {
    l := FilterLeaseBegin()
    out := FfLeased(&l)
    FilterLeaseEnd(l.slot)
    return out
}

test "RT-FaultFilter-RemoveOom a filter removed with no slab to spare is gone" {
    a := FfAdd(0x11)
    b := FfAdd(0x22)
    c := FfAdd(0x33)
    Assert(FfNow() == 0x33_22_11)
    FfRemoveNoMemory(b)
    Assert(FfNow() == 0x33_11)
    // Removing it again changes nothing.
    FfRemoveNoMemory(b)
    FilterRemove(b)
    Assert(FfNow() == 0x33_11)
    // An add copies only the filters still registered.
    d := FfAdd(0x44)
    Assert(FfNow() == 0x44_33_11)
    FfRemoveNoMemory(a)
    Assert(FfNow() == 0x44_33)
    FfRemoveNoMemory(d)
    Assert(FfNow() == 0x33)
    // The last filter goes without a slab.
    FfRemoveNoMemory(c)
    l := FilterLeaseBegin()
    Assert(l.snap == 0 && l.slot == -1)
}

test "RT-FaultFilter-LeaseView a lease keeps its filters through a removal with no slab" {
    a := FfAdd(0x11)
    b := FfAdd(0x22)
    c := FfAdd(0x33)
    l := FilterLeaseBegin()
    Assert(FfLeased(&l) == 0x33_22_11)
    FfRemoveNoMemory(b)
    // The lease taken before the removal still sees all three, in order.
    Assert(FfLeased(&l) == 0x33_22_11)
    // A lease taken after it does not see b.
    Assert(FfNow() == 0x33_11)
    FfRemoveNoMemory(a)
    Assert(FfLeased(&l) == 0x33_22_11)
    Assert(FfNow() == 0x33)
    FilterLeaseEnd(l.slot)
    // A removal that can allocate drops the tombstones with it.
    e := FfAdd(0x55)
    FilterRemove(c)
    Assert(FfNow() == 0x55)
    FilterRemove(e)
    Assert(FfNow() == 0)
}

// The concurrent block's reader: FfStop ends it and FfDone is set when it
// has returned. FfLeases counts its leases, FfTomb those that began on a
// slab with an entry tombstoned in place, and FfMoved those during which a
// removal tombstoned another entry of the leased slab before the lease read
// its list a second time.
var FfStop: raw.Atomic[u32] = raw.Atomic[u32].New(0)
var FfLeases: raw.Atomic[u64] = raw.Atomic[u64].New(0)
var FfTomb: raw.Atomic[u64] = raw.Atomic[u64].New(0)
var FfMoved: raw.Atomic[u64] = raw.Atomic[u64].New(0)
var FfDone: raw.Atomic[u32] = raw.Atomic[u32].New(0)

// The hold handshake. The writer raises FfAsk right after an in-place
// removal and then changes nothing until the reader answers, so the
// reader's next lease begins on that tombstoned slab. The reader stores
// that lease's list length in FfHeldLen and the ask in FfHeld, and keeps
// the lease until FfGo reaches the ask; the writer removes another entry
// in place before it stores FfGo. FfHolds counts the leases held so.
var FfAsk: raw.Atomic[u64] = raw.Atomic[u64].New(0)
var FfHeld: raw.Atomic[u64] = raw.Atomic[u64].New(0)
var FfHeldLen: raw.Atomic[u64] = raw.Atomic[u64].New(0)
var FfGo: raw.Atomic[u64] = raw.Atomic[u64].New(0)
var FfHolds: raw.Atomic[u64] = raw.Atomic[u64].New(0)

// FfReader leases without pause and checks each lease's list: every word
// non-zero and each above the one before, as the words were added, and the
// same list when the lease reads it a second time. A lease begun after an
// ask is held across the writer's next removal before its second read.
FfReader(p: *u8) {
    var seen: [8]u64 = [0; 8]
    var served: u64 = 0
    for FfStop.Load() == 0 {
        // An ask seen here was raised after the round's earlier removals.
        ask := FfAsk.Load()
        l := FilterLeaseBegin()
        n := FilterSnapLen(l.snap)
        Assert(n <= 8)
        var last: u64 = 0
        for i in 0..n {
            w := FilterSnapFn(l.snap, i)
            Assert(w > last)
            seen[i] = w
            last = w
        }
        Assert(FilterSnapFn(l.snap, n) == 0)
        var e: u64 = 0
        var moved := false
        if l.snap != 0 {
            e = LeaseEpoch(l.snap)
        }
        if ask > served {
            // The lease began on the slab the asking removal tombstoned.
            Assert(e > 0)
            FfHeldLen.Store(Trunc[u64](n))
            FfHeld.Store(ask)
            for FfGo.Load() < ask {
                sys.ThreadYield()
            }
            // The writer's removal under this lease stamped a later epoch.
            Assert(HdrDead(l.snap & ~SnapTagMask).Load() > e)
            served = ask
            _ = FfHolds.Add(1)
        }
        if l.snap != 0 {
            moved = HdrDead(l.snap & ~SnapTagMask).Load() > e
        }
        Assert(FilterSnapLen(l.snap) == n)
        for i in 0..n {
            Assert(FilterSnapFn(l.snap, i) == seen[i])
        }
        Assert(FilterSnapFn(l.snap, n) == 0)
        FilterLeaseEnd(l.slot)
        if e > 0 {
            _ = FfTomb.Add(1)
        }
        if moved {
            _ = FfMoved.Add(1)
        }
        _ = FfLeases.Add(1)
    }
    FfDone.Store(1)
}

// FfStart starts FfReader's thread (a test block's sys names its System)
// and waits until it has taken a lease.
FfStart() {
    unsafe "the thread reads only globals and the filter table" {
        Assert(sys.ThreadStart(FfReader, raw.Null[u8](), 1 << 20).err == .None)
    }
    for FfLeases.Load() == 0 {
        sys.ThreadYield()
    }
}

// FfRemoveHeld removes id, whose filter word is w, in place while the
// reader holds a lease on the current slab, which has left filters and an
// entry already tombstoned in place; ask is the hold's number. A lease
// begun after the removal sees left - 1 filters and not w.
FfRemoveHeld(id: u64, w: u64, left: int, ask: u64) {
    FfAsk.Store(ask)
    for FfHeld.Load() < ask {
        sys.ThreadYield()
    }
    Assert(FfHeldLen.Load() == Trunc[u64](left))
    FfRemoveNoMemory(id)
    m := left - 1
    l := FilterLeaseBegin()
    Assert(FilterSnapLen(l.snap) == m)
    for i in 0..m {
        Assert(FilterSnapFn(l.snap, i) != w)
    }
    FilterLeaseEnd(l.slot)
    FfGo.Store(ask)
}

// FfHoldEvery is how many rounds there are to one held lease.
const FfHoldEvery: int = 8

// FfRounds registers eight filters a round and removes them, seven in
// place, for 500 rounds. Every FfHoldEvery-th round makes one of its
// in-place removals, after the first and at a position that moves from
// round to round, under a lease the reader holds. It returns how many
// leases were held so.
FfRounds(): u64 {
    var w: u64 = 1
    var ids: [8]u64 = [0; 8]
    var words: [8]u64 = [0; 8]
    var holds: u64 = 0
    for round in 0..500 {
        for k in 0..8 {
            ids[k] = FfAdd(w)
            words[k] = w
            w += 1
        }
        var held: int = -1
        if round % FfHoldEvery == 0 {
            held = 1 + (round / FfHoldEvery) % 6
        }
        // Seven removals in place, each a new epoch of the same slab, in an
        // order that is not the registration order; FilterRemove takes the
        // last, which clears the table.
        for k in 0..7 {
            j := (k * 3 + round) % 8
            if k == held {
                holds += 1
                FfRemoveHeld(ids[j], words[j], 8 - k, holds)
            } else {
                FfRemoveNoMemory(ids[j])
            }
        }
        FilterRemove(ids[(21 + round) % 8])
    }
    return holds
}

// FfFinish stops the reader, waits until it has returned and checks that
// it held each of the holds leases across a removal.
FfFinish(holds: u64) {
    FfStop.Store(1)
    for FfDone.Load() == 0 {
        sys.ThreadYield()
    }
    Assert(holds == 63 && FfHolds.Load() == holds)
    Assert(FfTomb.Load() >= holds && FfMoved.Load() >= holds)
}

test "RT-FaultFilter-Concurrent leases see whole lists while removals tombstone in place" {
    FfStart()
    FfFinish(FfRounds())
}
