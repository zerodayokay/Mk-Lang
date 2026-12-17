// Why: runtime.AddFaultFilter and runtime.RemoveFaultFilter need a dynamic,
// wait-free-read fault filter table with safe memory reclamation while fault
// and signal handlers inspect filters concurrently.
//
// What: FilterLease, FilterAdd, FilterRemove, FilterLeaseBegin, FilterLeaseEnd,
// FilterSnapLen and FilterSnapFn.
//
// How: Add and Remove serialize under FilterReg.mu (spinlock in std.rt) and
// publish immutable copy-on-write OS-page slabs to FilterReg.cur. Handlers
// acquire a lock-free hazard pointer in FilterReg.hazards before dereferencing
// a slab, and writers release unpinned retired slabs back to std.sys. A
// removal that cannot allocate a new slab tombstones the entry in place
// instead: it stamps the entry with the slab's next removal epoch, and a
// lease sees exactly the entries not stamped by the epoch it read when it
// began, so its list of filters never changes under it. The next add or
// removal that allocates copies only the live entries.

import std.raw
import std.sys

const SnapHdrBytes: int = 40
const EntryBytes: int = 24
const HazardSlots: int = 128

// SnapTagMask is the low bits of a lease's snap word that hold its hazard
// slot: slabs are page-aligned and HazardSlots is below the smallest page.
const SnapTagMask: uint = 4095

// FilterSnapHdr's dead is the slab's removal epoch: 0 until an entry is
// tombstoned in place, then the epoch of the latest such removal.
struct FilterSnapHdr {
    len: int
    cap: int
    bytes: int
    next: uint
    dead: u64
}

// FilterEntry's dead is 0 for a registered filter, else the removal epoch
// that tombstoned it.
struct FilterEntry {
    id: u64
    f: u64
    dead: u64
}

// FilterRegistry's epochs[k] is the removal epoch the lease holding hazard
// slot k read when it began.
struct FilterRegistry {
    mu: raw.Atomic[u32]
    cur: raw.Atomic[uint]
    hooked: raw.Atomic[u64]
    next_id: raw.Atomic[u64]
    retired: raw.Atomic[uint]
    hazards: [128]u64
    epochs: [128]u64
}

var FilterReg: FilterRegistry = FilterRegistry(
    next_id: raw.Atomic[u64].New(1),
    ..zero
)

/// Active lease on a snapshot of registered fault filters. snap is 0 when
/// no filter is registered, else a word FilterSnapLen and FilterSnapFn take.
export struct FilterLease {
    export snap: uint
    export slot: int
}

HazardWord(k: int): &raw.Atomic[uint] {
    unsafe "FilterReg is static; hazards elements have raw.Atomic[uint]'s layout" {
        return &*raw.PtrCast[u64, raw.Atomic[uint]](raw.Of(&FilterReg.hazards[k]))
    }
}

EpochWord(k: int): &raw.Atomic[u64] {
    unsafe "FilterReg is static; epochs elements have raw.Atomic[u64]'s layout" {
        return &*raw.PtrCast[u64, raw.Atomic[u64]](raw.Of(&FilterReg.epochs[k]))
    }
}

EntryPtr(snap: uint, i: int): *FilterEntry {
    unsafe "snap points to a FilterSnapHdr slab with entries following the header" {
        return raw.PtrCast[
            u8,
            FilterEntry,
        ](raw.FromAddr[u8](snap + Trunc[uint](SnapHdrBytes + i * EntryBytes)))
    }
}

SnapLenRaw(snap: uint): int {
    unsafe "snap points to a live FilterSnapHdr slab" {
        return (*raw.PtrCast[u8, FilterSnapHdr](raw.FromAddr[u8](snap))).len
    }
}

HdrDead(snap: uint): &raw.Atomic[u64] {
    unsafe "snap points to a live FilterSnapHdr slab; dead has raw.Atomic[u64]'s layout" {
        h := raw.PtrCast[u8, FilterSnapHdr](raw.FromAddr[u8](snap))
        return &*raw.PtrCast[u64, raw.Atomic[u64]](raw.Of(&(*h).dead))
    }
}

EntryDead(snap: uint, i: int): &raw.Atomic[u64] {
    unsafe "snap points to a live FilterSnapHdr slab with i within 0..len; dead has raw.Atomic[u64]'s layout" {
        return &*raw.PtrCast[u64, raw.Atomic[u64]](raw.Of(&(*EntryPtr(snap, i)).dead))
    }
}

// EntryLive reports whether entry i of snap is registered now (writers,
// under FilterReg.mu).
EntryLive(snap: uint, i: int): bool {
    // Edge: under FilterReg.mu, which every tombstone store is made under.
    return EntryDead(snap, i).Load() == 0
}

// EntryVisible reports whether entry i of snap is in the list of a lease
// that began at removal epoch e: one tombstoned at a later epoch still is.
EntryVisible(snap: uint, i: int, e: u64): bool {
    // Edge: seq_cst; FilterRemoveWith stores an entry's epoch before the
    // header's, so a lease whose header load saw epoch d sees each entry
    // stamped at or before d.
    d := EntryDead(snap, i).Load()
    return d == 0 || d > e
}

AllocSnap(need: int): uint {
    pg := sys.PageSize()
    var bytes := pg
    for (bytes - SnapHdrBytes) / EntryBytes < need {
        if bytes > (1 << 30) {
            return 0
        }
        bytes *= 2
    }
    p := sys.Reserve(bytes, pg)
    if raw.IsNull(p) {
        return 0
    }
    if !sys.Commit(p, bytes) {
        sys.Release(p, bytes)
        return 0
    }
    addr := raw.Addr(p)
    unsafe "p is a freshly committed slab of bytes bytes" {
        h := raw.PtrCast[u8, FilterSnapHdr](p)
        (*h).len = 0
        (*h).cap = (bytes - SnapHdrBytes) / EntryBytes
        (*h).bytes = bytes
        (*h).next = 0
        (*h).dead = 0
    }
    return addr
}

// CopyLive copies the registered entries of old, except entry skip, to the
// start of nw and returns how many it copied. Under FilterReg.mu.
CopyLive(old: uint, nw: uint, skip: int): int {
    if old == 0 {
        return 0
    }
    var dst: int = 0
    for i in 0..SnapLenRaw(old) {
        if i != skip && EntryLive(old, i) {
            unsafe "old is published under mu and nw is an unpublished slab with room for its live entries" {
                raw.Write(EntryPtr(nw, dst), raw.Read(EntryPtr(old, i)))
            }
            dst += 1
        }
    }
    return dst
}

SnapPinned(addr: uint): bool {
    for k in 0..HazardSlots {
        // Edge: seq_cst; pairs with FilterLeaseBegin's Store of the snapshot
        // address followed by its validation load of FilterReg.cur.
        if HazardWord(k).Load() == addr {
            return true
        }
    }
    return false
}

RetireAndReclaim(old: uint) {
    if old != 0 {
        unsafe "old is an owned retired FilterSnapHdr slab under FilterReg.mu" {
            h := raw.PtrCast[u8, FilterSnapHdr](raw.FromAddr[u8](old))
            // Edge: sole writer under FilterReg.mu; retired list tracks unpinned snapshots.
            (*h).next = FilterReg.retired.Load()
            FilterReg.retired.Store(old)
        }
    }
    var prev: uint = 0
    // Edge: sole writer under FilterReg.mu scans retired slabs against hazard slots.
    var cur := FilterReg.retired.Load()
    for cur != 0 {
        var nxt: uint = 0
        var sz: int = 0
        unsafe "cur is an owned retired FilterSnapHdr slab under FilterReg.mu" {
            h := raw.PtrCast[u8, FilterSnapHdr](raw.FromAddr[u8](cur))
            nxt = (*h).next
            sz = (*h).bytes
        }
        if !SnapPinned(cur) {
            if prev == 0 {
                // Edge: sole writer under FilterReg.mu unlinks reclaimed slab head.
                FilterReg.retired.Store(nxt)
            } else {
                unsafe "prev is a retired FilterSnapHdr slab under FilterReg.mu" {
                    ph := raw.PtrCast[u8, FilterSnapHdr](raw.FromAddr[u8](prev))
                    (*ph).next = nxt
                }
            }
            unsafe "cur is an owned unpinned slab of sz bytes to release" {
                sys.Release(raw.FromAddr[u8](cur), sz)
            }
        } else {
            prev = cur
        }
        cur = nxt
    }
}

/// FilterAdd appends f_word to the fault filter table, installing hook on the
/// first registration, and returns the non-zero registration id (0 on OOM).
export FilterAdd(f_word: u64, hook: fn(*u8, u32, uint, uint): bool): u64 {
    Lock(&FilterReg.mu)
    defer Unlock(&FilterReg.mu)
    // Edge: under FilterReg.mu; installs process fault hook once on first filter.
    if FilterReg.hooked.Load() == 0 {
        sys.FaultFilterHook(hook)
        FilterReg.hooked.Store(1)
    }
    // Edge: under FilterReg.mu; reads current published snapshot to copy entries.
    old := FilterReg.cur.Load()
    var live: int = 0
    if old != 0 {
        for i in 0..SnapLenRaw(old) {
            if EntryLive(old, i) {
                live += 1
            }
        }
    }
    need := live + 1
    nw := AllocSnap(need)
    if nw == 0 {
        RetireAndReclaim(0)
        return 0
    }
    // Edge: under FilterReg.mu; monotonic non-zero registration id generator.
    id := FilterReg.next_id.Add(1)
    _ = CopyLive(old, nw, -1)
    unsafe "nw is an unpublished FilterSnapHdr slab with room for need entries" {
        raw.Write(EntryPtr(nw, live), FilterEntry(id, f: f_word, dead: 0))
        (*raw.PtrCast[u8, FilterSnapHdr](raw.FromAddr[u8](nw))).len = need
    }
    // Edge: seq_cst; publishes the fully initialized slab to fault handlers.
    FilterReg.cur.Store(nw)
    RetireAndReclaim(old)
    return id
}

/// FilterRemove removes the filter identified by id, preserving order of all
/// other filters; idempotent no-op when id is unknown or already removed.
/// Never fails: with no memory for a new snapshot it tombstones the entry in
/// the current one, and leases taken from then on skip it.
export FilterRemove(id: u64) {
    FilterRemoveWith(id, AllocSnap)
}

// FilterRemoveWith is FilterRemove taking its slabs from alloc, which
// returns 0 when no slab can be had.
FilterRemoveWith(id: u64, alloc: fn(int): uint) {
    if id == 0 {
        return
    }
    Lock(&FilterReg.mu)
    defer Unlock(&FilterReg.mu)
    // Edge: under FilterReg.mu; reads current snapshot for entry removal.
    old := FilterReg.cur.Load()
    if old == 0 {
        RetireAndReclaim(0)
        return
    }
    var found: int = -1
    var live: int = 0
    for i in 0..SnapLenRaw(old) {
        if EntryLive(old, i) {
            live += 1
            var eid: u64 = 0
            unsafe "old is pinned by FilterReg.cur until published below under mu" {
                eid = raw.Read(EntryPtr(old, i)).id
            }
            if found < 0 && eid == id {
                found = i
            }
        }
    }
    if found < 0 {
        RetireAndReclaim(0)
        return
    }
    if live == 1 {
        // Edge: seq_cst; clears active snapshot before retiring old.
        FilterReg.cur.Store(0)
        RetireAndReclaim(old)
        return
    }
    RetireAndReclaim(0)
    nw := alloc(live - 1)
    if nw == 0 {
        // Edge: under FilterReg.mu, the only writer of the epoch.
        e := HdrDead(old).Load() + 1
        // Edge: seq_cst; stamps the entry before the header publishes epoch e,
        // which EntryVisible relies on.
        EntryDead(old, found).Store(e)
        // Edge: seq_cst; leases that begin after this load see the entry gone.
        HdrDead(old).Store(e)
        return
    }
    n := CopyLive(old, nw, found)
    unsafe "nw is an unpublished FilterSnapHdr slab" {
        (*raw.PtrCast[u8, FilterSnapHdr](raw.FromAddr[u8](nw))).len = n
    }
    // Edge: seq_cst; publishes updated snapshot before retiring old.
    FilterReg.cur.Store(nw)
    RetireAndReclaim(old)
}

/// FilterLeaseBegin acquires a hazard-pointer lease on the current filter
/// snapshot for a fault handler without locking or allocating.
export FilterLeaseBegin(): FilterLease {
    // Edge: seq_cst; fast path for an empty table, rechecked once pinned.
    if FilterReg.cur.Load() == 0 {
        return FilterLease(snap: 0, slot: -1)
    }
    var slot: int = -1
    for slot < 0 {
        for k in 0..HazardSlots {
            // Edge: seq_cst; claims hazard slot k with sentinel 1.
            if HazardWord(k).Load() == 0 && HazardWord(k).Cas(0, 1) {
                slot = k
                break
            }
        }
        if slot < 0 {
            sys.ThreadYield()
        }
    }
    for {
        // Edge: seq_cst; reads published filter snapshot before pinning hazard slot.
        snap := FilterReg.cur.Load()
        if snap == 0 {
            // Edge: seq_cst; frees the slot this lease claimed.
            HazardWord(slot).Store(0)
            return FilterLease(snap: 0, slot: -1)
        }
        // Edge: seq_cst; publishes snap to RetireAndReclaim before validating
        // FilterReg.cur.
        HazardWord(slot).Store(snap)
        // Edge: seq_cst; validates the pin against the published snapshot.
        if FilterReg.cur.Load() == snap {
            // Edge: none for EpochWord, which only this lease's thread reads;
            // the header's epoch load is seq_cst, as EntryVisible describes.
            EpochWord(slot).Store(HdrDead(snap).Load())
            return FilterLease(snap: snap | Trunc[uint](slot), slot)
        }
    }
}

/// FilterLeaseEnd releases a hazard-pointer slot acquired by FilterLeaseBegin.
export FilterLeaseEnd(slot: int) {
    if slot >= 0 {
        // Edge: seq_cst; makes the slot free and releases the slab pin.
        HazardWord(slot).Store(0)
    }
}

// LeaseEpoch is the removal epoch the lease of snap word w began at.
LeaseEpoch(w: uint): u64 {
    // Edge: none; written by this thread's FilterLeaseBegin.
    return EpochWord(Trunc[int](w & SnapTagMask)).Load()
}

/// FilterSnapLen is the number of active filters in a leased snapshot.
export FilterSnapLen(snap: uint): int {
    if snap == 0 {
        return 0
    }
    s := snap & ~SnapTagMask
    n := SnapLenRaw(s)
    e := LeaseEpoch(snap)
    if e == 0 {
        return n
    }
    var v: int = 0
    for i in 0..n {
        if EntryVisible(s, i, e) {
            v += 1
        }
    }
    return v
}

/// FilterSnapFn is the function pointer word of the i-th active filter in a
/// leased snapshot, i within 0..FilterSnapLen(snap); 0 past the end.
export FilterSnapFn(snap: uint, i: int): u64 {
    if snap == 0 {
        return 0
    }
    s := snap & ~SnapTagMask
    n := SnapLenRaw(s)
    e := LeaseEpoch(snap)
    if e == 0 {
        if i < 0 || i >= n {
            return 0
        }
        unsafe "s is a leased FilterSnapHdr slab with i within 0..len" {
            return (*EntryPtr(s, i)).f
        }
    }
    var seen: int = 0
    for j in 0..n {
        if EntryVisible(s, j, e) {
            if seen == i {
                unsafe "s is a leased FilterSnapHdr slab with j within 0..len" {
                    return (*EntryPtr(s, j)).f
                }
            }
            seen += 1
        }
    }
    return 0
}
