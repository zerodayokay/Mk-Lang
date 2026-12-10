// Why: Mk has no thread-local storage, yet runtime code must find the task
// it runs in from anywhere, cheaply, including when a task runs on a
// registered custom JIT or fiber stack.
//
// What: SlotHeader (the 128 bytes below a slot's top), the region table,
// the lookups SlotTop, SlotOf, CurrentSlot, SlotBase and RegionWordsOf,
// per-OS-thread active carrier tracking, and external stack registration.
//
// How: every task stack is a slot of one of the reserved regions, so the
// running task is found from the stack pointer: a compare and a shift per
// region give the slot's top, and the header sits below it. When SP lies
// outside all task slots and carrier system stacks, CurrentSlot falls back
// to the active carrier bound to the current OS thread.

import std.core
import std.raw
import std.sys

/// A task slot's header, the 128 bytes below the slot's top. Its task owns
/// it while it runs; the region's free stacks own it while it is free.
export struct SlotHeader {
    /// The index of the carrier running the task, or NoCarrier; picks the
    /// heap magazine.
    export carrier: u16
    /// ClassDefault or ClassLarge.
    export class: u8
    /// 1 free, 2 in use by a task.
    export state: u8
    /// 1 while the task runs an extern call on its carrier's system stack.
    export in_c: u8
    // unready is 1 on a cold Linux slot whose read-write step failed after
    // the trim (TrimOne): TakeSlot makes it read-write before handing it
    // out. Under the region lock while cold.
    unready: u8
    /// The pages committed at the slot's top (Windows), which a trim gives
    /// back down to one.
    export committed_pages: u16
    /// The task's id (NextTaskId); 1 is Main.
    export id: u64
    /// The rows of the error-return trace in use, at most 12 (trace.mk).
    export trace_n: u32
    /// The trace rows that did not fit.
    export trace_dropped: u32
    /// The trace's sites, oldest first.
    export trace: [12]*Site
    /// The next slot on the region's free or cold stack.
    export next_free: *SlotHeader
}

/// NoCarrier is SlotHeader.carrier while no carrier runs the task.
export const NoCarrier: u16 = 0xFFFF
/// HeaderBytes is the size of a SlotHeader at a slot's top.
export const HeaderBytes: int = 128

// The region bounds, written once by RegionsInit before any task exists;
// atomics so a fault handler on any thread reads them without a lock.
struct RegionWords {
    base: raw.Atomic[u64]
    size: raw.Atomic[u64]
    shift: raw.Atomic[u64]
    // next is the class of the next StackSize.Bytes region in the list
    // RegionTable.lazy heads, 0 at its end.
    next: raw.Atomic[u64]
}

struct RegionTable {
    r: [16]RegionWords
    // lazy is the class of the newest StackSize.Bytes region, the head of
    // their list (each region's next), 0 while none has one (EnsureRegion).
    lazy: raw.Atomic[u32]
    // top_fn and base_fn hold SlotTopLazy's and SlotBaseLazy's fn values
    // once lazy is set (EnsureRegion), 0 before: SlotTop and SlotBase call
    // them through these words, so no caller inlines the list walk (hello's
    // size budget: SlotTop is inlined into the fault and heap paths).
    top_fn: raw.Atomic[u64]
    base_fn: raw.Atomic[u64]
}

var Regions: RegionTable = RegionTable(r: [
    RegionWords(base: raw.Atomic[u64].New(0), size: raw.Atomic[u64].New(0), shift: raw.Atomic[u64].New(0), next: raw.Atomic[u64].New(0)),
    RegionWords(base: raw.Atomic[u64].New(0), size: raw.Atomic[u64].New(0), shift: raw.Atomic[u64].New(0), next: raw.Atomic[u64].New(0)),
    RegionWords(base: raw.Atomic[u64].New(0), size: raw.Atomic[u64].New(0), shift: raw.Atomic[u64].New(0), next: raw.Atomic[u64].New(0)),
    RegionWords(base: raw.Atomic[u64].New(0), size: raw.Atomic[u64].New(0), shift: raw.Atomic[u64].New(0), next: raw.Atomic[u64].New(0)),
    RegionWords(base: raw.Atomic[u64].New(0), size: raw.Atomic[u64].New(0), shift: raw.Atomic[u64].New(0), next: raw.Atomic[u64].New(0)),
    RegionWords(base: raw.Atomic[u64].New(0), size: raw.Atomic[u64].New(0), shift: raw.Atomic[u64].New(0), next: raw.Atomic[u64].New(0)),
    RegionWords(base: raw.Atomic[u64].New(0), size: raw.Atomic[u64].New(0), shift: raw.Atomic[u64].New(0), next: raw.Atomic[u64].New(0)),
    RegionWords(base: raw.Atomic[u64].New(0), size: raw.Atomic[u64].New(0), shift: raw.Atomic[u64].New(0), next: raw.Atomic[u64].New(0)),
    RegionWords(base: raw.Atomic[u64].New(0), size: raw.Atomic[u64].New(0), shift: raw.Atomic[u64].New(0), next: raw.Atomic[u64].New(0)),
    RegionWords(base: raw.Atomic[u64].New(0), size: raw.Atomic[u64].New(0), shift: raw.Atomic[u64].New(0), next: raw.Atomic[u64].New(0)),
    RegionWords(base: raw.Atomic[u64].New(0), size: raw.Atomic[u64].New(0), shift: raw.Atomic[u64].New(0), next: raw.Atomic[u64].New(0)),
    RegionWords(base: raw.Atomic[u64].New(0), size: raw.Atomic[u64].New(0), shift: raw.Atomic[u64].New(0), next: raw.Atomic[u64].New(0)),
    RegionWords(base: raw.Atomic[u64].New(0), size: raw.Atomic[u64].New(0), shift: raw.Atomic[u64].New(0), next: raw.Atomic[u64].New(0)),
    RegionWords(base: raw.Atomic[u64].New(0), size: raw.Atomic[u64].New(0), shift: raw.Atomic[u64].New(0), next: raw.Atomic[u64].New(0)),
    RegionWords(base: raw.Atomic[u64].New(0), size: raw.Atomic[u64].New(0), shift: raw.Atomic[u64].New(0), next: raw.Atomic[u64].New(0)),
    RegionWords(base: raw.Atomic[u64].New(0), size: raw.Atomic[u64].New(0), shift: raw.Atomic[u64].New(0), next: raw.Atomic[u64].New(0))], lazy: raw.Atomic[u32].New(0), top_fn: raw.Atomic[u64].New(0),
    base_fn: raw.Atomic[u64].New(0))

/// SlotTop is the top of the slot holding a, or 0 when a is in no slot. Two
/// unsigned compares and a shift per region.
/// Allocates nothing.
export SlotTop(a: uint): uint {
    for i in 0..2 {
        // Edge: RegionReserve stores shift and size before base; base 0 means no
        // region, so a nonzero base comes with its size and shift.
        base := Trunc[uint](Regions.r[i].base.Load())
        size := Trunc[uint](Regions.r[i].size.Load())
        off := a -% base
        if base != 0 && off < size {
            shift := Trunc[uint](Regions.r[i].shift.Load())
            return base + (((off >> shift) + 1) << shift)
        }
    }
    // Edge: EnsureRegion stores the word after the list it walks.
    var w := Regions.top_fn.Load()
    if w != 0 {
        unsafe "the word holds SlotTopLazy's fn value (EnsureRegion)" {
            f := raw.Read(raw.PtrCast[u64, fn(uint): uint](raw.OfMut(mut w)))
            return f(a)
        }
    }
    return 0
}

// SlotTopLazy is SlotTop over StackSize.Bytes's classes, by their list
// (EnsureRegion pushes each class it reserves): a chain, not a loop over
// every class, so no compiler unrolls it into every program's code
// (hello's size budget).
SlotTopLazy(a: uint): uint {
    // Edge: EnsureRegion stores a class's words and next before the head
    // that names it, so a class read from the list comes with its words.
    var i := Trunc[int](Regions.lazy.Load())
    for i != 0 {
        base := Trunc[uint](Regions.r[i].base.Load())
        size := Trunc[uint](Regions.r[i].size.Load())
        off := a -% base
        if off < size {
            shift := Trunc[uint](Regions.r[i].shift.Load())
            return base + (((off >> shift) + 1) << shift)
        }
        // Edge: as the loads above; EnsureRegion stores next before the head.
        i = Trunc[int](Regions.r[i].next.Load())
    }
    return 0
}

/// RegionWordsOf is region i's (0 or 1) base, size and slot shift, as SlotTop
/// reads them (base 0: no region), for std.core's chain check
/// (core.ChainInit). O(1); allocates nothing.
export RegionWordsOf(i: int): core.ChainRegion {
    // Edge: as SlotTop's loads; called after RegionsInit, before any task.
    return core.ChainRegion(base: Regions.r[i].base.Load(), size: Regions.r[i].size.Load(),
        shift: Regions.r[i].shift.Load())
}

/// SlotOf is the header of the slot holding p, or null.
/// O(1), as SlotTop; allocates nothing.
export SlotOf(p: *u8): *SlotHeader {
    top := SlotTop(raw.Addr(p))
    unsafe "a header address inside a reserved region, or null" {
        if top == 0 {
            return raw.Null[SlotHeader]()
        }
        return raw.FromAddr[SlotHeader](top - Trunc[uint](HeaderBytes))
    }
}

/// CurrentSlot is the running task's header, resolving through the calling OS
/// thread's active carrier when running off a task slot on a custom
/// external stack, or null on a carrier's system stack, before Start, or
/// on a foreign thread.
/// O(1) on task stacks, and expected O(1) off-slot on a thread bound to no
/// carrier (ActiveCarrierSlot); a carrier thread off-slot also checks the
/// 256 system-stack entries. Allocates nothing.
export CurrentSlot(): *SlotHeader {
    sp := StackPointer()
    top := SlotTop(sp)
    unsafe "a header address inside a reserved region, or null" {
        if top != 0 {
            return raw.FromAddr[SlotHeader](top - Trunc[uint](HeaderBytes))
        }
        // Edge: relaxed hint; BindCarrierThread raises CarrierSlots.max via Cas before binding carriers.
        if CarrierSlots.max.LoadOrd(0) <= 0 {
            return raw.Null[SlotHeader]()
        }
        h := ActiveCarrierSlot()
        if raw.IsNull(h) || (*h).in_c != 0 {
            return raw.Null[SlotHeader]()
        }
        if SysStackOf(sp) >= 0 {
            return raw.Null[SlotHeader]()
        }
        ext := ExtLookup(raw.Addr(h))
        if ext.active && ext.lo != 0 && (sp < ext.lo || sp >= ext.hi) {
            return raw.Null[SlotHeader]()
        }
        return h
    }
}

const MaxActiveCarriers: int = 256
const ExtTableCap: int = 512
const ExtTableMask: int = 511

// Thread buckets: an OS thread id hashes to one of CarrierTidBuckets
// (four per carrier, so distinct carriers rarely share one) by Fibonacci
// hashing, the id times 2^64 over the golden ratio, top bits kept.
const CarrierTidBuckets: int = 1024
const CarrierTidShift: u64 = 54
const CarrierTidMul: u64 = 0x9E37_79B9_7F4A_7C15

// CarrierSlotTable is the per-OS-thread carrier binding. tids[i] is the
// bound thread's id plus 1 (0 unbound) and slots[i] its running task's
// header. Pinned carriers take the indices from the top down, so max is
// usually MaxActiveCarriers and a scan of tids touches every entry; the
// thread buckets answer the lookup in O(1) instead. bucket_count[b] counts
// the bindings whose thread hashes to b: a thread raises its own bucket
// before it binds and an unbind lowers it after it clears the binding, so
// a thread bound to a carrier always reads its own bucket as non-zero, and
// zero is a definite "bound to no carrier". bucket_hint[b] is the carrier
// index plus 1 bound last in b, only a hint: a lookup checks tids at that
// index and falls back to the scan on a mismatch (two bound threads in one
// bucket, or a stale hint after an unbind).
struct CarrierSlotTable {
    tids: [MaxActiveCarriers]u64
    slots: [MaxActiveCarriers]uint
    bucket_count: [CarrierTidBuckets]u32
    bucket_hint: [CarrierTidBuckets]u32
    max: raw.Atomic[i32]
}

var CarrierSlots: CarrierSlotTable = CarrierSlotTable(
    tids: [0; MaxActiveCarriers],
    slots: [0; MaxActiveCarriers],
    bucket_count: [0; CarrierTidBuckets],
    bucket_hint: [0; CarrierTidBuckets],
    max: raw.Atomic[i32].New(0),
)

// CarrierTidBucket is the thread bucket of key, an OS thread id plus 1.
CarrierTidBucket(key: u64): int {
    return Trunc[int]((key *% CarrierTidMul) >> CarrierTidShift)
}

struct ExtStackTable {
    slots: [ExtTableCap]uint
    lo: [ExtTableCap]uint
    hi: [ExtTableCap]uint
    depth: [ExtTableCap]u32
    lock: raw.Atomic[u32]
    count: raw.Atomic[i32]
}

var ExtTable: ExtStackTable = ExtStackTable(
    slots: [0; ExtTableCap],
    lo: [0; ExtTableCap],
    hi: [0; ExtTableCap],
    depth: [0; ExtTableCap],
    lock: raw.Atomic[u32].New(0),
    count: raw.Atomic[i32].New(0),
)

AtomicU64At(p: *u64): *raw.Atomic[u64] {
    unsafe "p points into a word-aligned global atomic slot" {
        return raw.PtrCast[u64, raw.Atomic[u64]](p)
    }
}

AtomicUintAt(p: *uint): *raw.Atomic[uint] {
    unsafe "p points into a word-aligned global atomic slot" {
        return raw.PtrCast[uint, raw.Atomic[uint]](p)
    }
}

AtomicU32At(p: *u32): *raw.Atomic[u32] {
    unsafe "p points into a 4-byte-aligned global atomic slot" {
        return raw.PtrCast[u32, raw.Atomic[u32]](p)
    }
}

// CarrierBucketDrop lowers the bucket count of key, a thread id plus 1
// just cleared from tids, or does nothing for 0.
CarrierBucketDrop(key: u64) {
    if key == 0 {
        return
    }
    unsafe "bucket_count is fixed static storage updated via atomics" {
        // Edge: seq_cst after the Swap that cleared key, so the count never
        // drops below the bindings still published in tids.
        _ = (*AtomicU32At(raw.Of(&CarrierSlots.bucket_count[CarrierTidBucket(key)]))).SubOrd(1, 4)
    }
}

/// BindCarrierThread binds the calling OS thread to carrier index i so
/// off-slot runtime lookups resolve this carrier's running task.
/// O(1); allocates nothing.
export BindCarrierThread(i: int) {
    if i < 0 || i >= MaxActiveCarriers {
        return
    }
    me := sys.ThreadId() +% 1
    b := CarrierTidBucket(me)
    var prev: u64 = 0
    unsafe "CarrierSlots entry i belongs to the starting carrier thread" {
        // Edge: seq_cst; the bucket counts this binding before tids publishes
        // it, so this thread never reads its own bucket as zero while bound.
        _ = (*AtomicU32At(raw.Of(&CarrierSlots.bucket_count[b]))).AddOrd(1, 4)
        (*AtomicUintAt(raw.Of(&CarrierSlots.slots[i]))).StoreOrd(0, 0)
        // Edge: seq_cst Swap publishes tid + 1 after clearing slots[i] so any
        // reader on this OS thread observes a clean initial carrier slot; the
        // old value is a binding never unbound, whose count is dropped below.
        prev = (*AtomicU64At(raw.Of(&CarrierSlots.tids[i]))).SwapOrd(me, 4)
        // Edge: relaxed; a hint only, checked against tids by every lookup.
        (*AtomicU32At(raw.Of(&CarrierSlots.bucket_hint[b]))).StoreOrd(Trunc[u32](i + 1), 0)
    }
    CarrierBucketDrop(prev)
    need := Trunc[i32](i + 1)
    for {
        // Edge: seq_cst Cas publishes higher CarrierSlots.max after the tids[i] Swap.
        cur := CarrierSlots.max.LoadOrd(0)
        if cur >= need {
            break
        }
        if CarrierSlots.max.Cas(cur, need) {
            break
        }
    }
}

/// UnbindCarrierThread clears carrier i's OS thread binding when its
/// thread exits. O(1); allocates nothing.
export UnbindCarrierThread(i: int) {
    if i < 0 || i >= MaxActiveCarriers {
        return
    }
    var prev: u64 = 0
    unsafe "CarrierSlots entry i belongs to the exiting carrier thread" {
        (*AtomicUintAt(raw.Of(&CarrierSlots.slots[i]))).StoreOrd(0, 0)
        // Edge: seq_cst Swap clears tid before the carrier thread finishes or
        // is joined; only the unbind that saw the tid drops its count.
        prev = (*AtomicU64At(raw.Of(&CarrierSlots.tids[i]))).SwapOrd(0, 4)
    }
    CarrierBucketDrop(prev)
}

/// SetCarrierSlot records h (or null in the scheduler loop) as the task
/// header currently executing on carrier i's OS thread.
/// O(1); allocates nothing.
export SetCarrierSlot(i: int, h: *SlotHeader) {
    if i < 0 || i >= MaxActiveCarriers {
        return
    }
    unsafe "CarrierSlots slot i is written exclusively by carrier i's own OS thread" {
        (*AtomicUintAt(raw.Of(&CarrierSlots.slots[i]))).StoreOrd(raw.Addr(h), 0)
    }
}

/// ActiveCarrierSlot returns the running task's header for the calling OS
/// thread via its bound carrier, or null when the thread is not a carrier
/// running a task. O(1) expected through the thread buckets, bounded by
/// active carriers when two bound threads share a bucket; allocates
/// nothing.
export ActiveCarrierSlot(): *SlotHeader {
    // Edge: relaxed bound read; calling thread's own carrier was bound before running tasks.
    if CarrierSlots.max.LoadOrd(0) <= 0 {
        return raw.Null[SlotHeader]()
    }
    return ActiveCarrierSlotOf(sys.ThreadId())
}

/// ActiveCarrierSlotOf is ActiveCarrierSlot for a caller that already
/// holds its own OS thread id, tid (sys.ThreadId), which saves a system
/// call where reading it is one (Linux). tid must be the calling thread's:
/// the bucket count answers only for the thread that reads it.
/// As ActiveCarrierSlot; allocates nothing.
export ActiveCarrierSlotOf(tid: u64): *SlotHeader {
    // Edge: relaxed bound read; calling thread's own carrier was bound before running tasks.
    var n := int(CarrierSlots.max.LoadOrd(0))
    if n <= 0 {
        return raw.Null[SlotHeader]()
    }
    if n > MaxActiveCarriers {
        n = MaxActiveCarriers
    }
    me := tid +% 1
    b := CarrierTidBucket(me)
    unsafe "CarrierSlots arrays are fixed static storage read via relaxed atomics" {
        // Edge: relaxed; this thread's own BindCarrierThread raised the count
        // before binding, so zero means it is bound to no carrier.
        if (*AtomicU32At(raw.Of(&CarrierSlots.bucket_count[b]))).LoadOrd(0) == 0 {
            return raw.Null[SlotHeader]()
        }
        hint := int((*AtomicU32At(raw.Of(&CarrierSlots.bucket_hint[b]))).LoadOrd(0)) - 1
        if hint >= 0 && hint < MaxActiveCarriers && (*AtomicU64At(raw.Of(&CarrierSlots.tids[hint]))).LoadOrd(0) == me {
            s := (*AtomicUintAt(raw.Of(&CarrierSlots.slots[hint]))).LoadOrd(0)
            if s == 0 {
                return raw.Null[SlotHeader]()
            }
            return raw.FromAddr[SlotHeader](s)
        }
    }
    for i in 0..n {
        unsafe "CarrierSlots arrays are fixed static storage read via relaxed atomics" {
            if (*AtomicU64At(raw.Of(&CarrierSlots.tids[i]))).LoadOrd(0) == me {
                s := (*AtomicUintAt(raw.Of(&CarrierSlots.slots[i]))).LoadOrd(0)
                if s == 0 {
                    return raw.Null[SlotHeader]()
                }
                return raw.FromAddr[SlotHeader](s)
            }
        }
    }
    return raw.Null[SlotHeader]()
}

ExtHash(addr: uint): int {
    return Trunc[int](((addr >> 16) ^ (addr >> 7)) & Trunc[uint](ExtTableMask))
}

ExtLookup(addr: uint): (active: bool, lo: uint, hi: uint) {
    // Edge: relaxed fast-path count; zero unless a task registered an external stack.
    if ExtTable.count.LoadOrd(0) == 0 {
        return (active: false, lo: 0, hi: 0)
    }
    start := ExtHash(addr)
    for k in 0..ExtTableCap {
        idx := (start + k) & ExtTableMask
        unsafe "ExtTable entries are read lock-free with acquire ordering on slots[idx]" {
            // Edge: acquire load pairs with PushExternalStack's release store of slots[idx].
            s := (*AtomicUintAt(raw.Of(&ExtTable.slots[idx]))).LoadOrd(1)
            if s == 0 {
                return (active: false, lo: 0, hi: 0)
            }
            if s == addr {
                return (
                    active: true,
                    lo: (*AtomicUintAt(raw.Of(&ExtTable.lo[idx]))).LoadOrd(0),
                    hi: (*AtomicUintAt(raw.Of(&ExtTable.hi[idx]))).LoadOrd(0),
                )
            }
        }
    }
    return (active: false, lo: 0, hi: 0)
}

/// HasExternalStacks reports whether any task currently holds an active
/// external stack registration. O(1); allocates nothing.
export HasExternalStacks(): bool {
    // Edge: relaxed hint; non-zero while any task holds an external stack registration.
    return ExtTable.count.LoadOrd(0) != 0
}

/// PushExternalStack registers [lo, hi) for task header h, returning the
/// previous registration so nested entries restore LIFO.
/// O(1) expected under ExtTable.lock; allocates nothing.
export PushExternalStack(h: *SlotHeader, lo: uint, hi: uint): (lo: uint, hi: uint, active: bool) {
    if raw.IsNull(h) {
        return (lo: 0, hi: 0, active: false)
    }
    addr := raw.Addr(h)
    Lock(&ExtTable.lock)
    start := ExtHash(addr)
    var first_free: int = -1
    unsafe "ExtTable.lock serializes writers of ExtTable entries" {
        for k in 0..ExtTableCap {
            idx := (start + k) & ExtTableMask
            s := (*AtomicUintAt(raw.Of(&ExtTable.slots[idx]))).LoadOrd(0)
            if s <= 1 && first_free < 0 {
                first_free = idx
            }
            if s == addr {
                prev_lo := (*AtomicUintAt(raw.Of(&ExtTable.lo[idx]))).LoadOrd(0)
                prev_hi := (*AtomicUintAt(raw.Of(&ExtTable.hi[idx]))).LoadOrd(0)
                (*AtomicUintAt(raw.Of(&ExtTable.lo[idx]))).StoreOrd(lo, 0)
                (*AtomicUintAt(raw.Of(&ExtTable.hi[idx]))).StoreOrd(hi, 0)
                dp := raw.PtrCast[u32, u32](raw.Of(&ExtTable.depth[idx]))
                *dp = *dp + 1
                Unlock(&ExtTable.lock)
                return (lo: prev_lo, hi: prev_hi, active: true)
            }
            if s == 0 {
                break
            }
        }
        if first_free < 0 {
            Unlock(&ExtTable.lock)
            Fatal("rt: external stack table full")
        }
        (*AtomicUintAt(raw.Of(&ExtTable.lo[first_free]))).StoreOrd(lo, 0)
        (*AtomicUintAt(raw.Of(&ExtTable.hi[first_free]))).StoreOrd(hi, 0)
        *raw.PtrCast[u32, u32](raw.Of(&ExtTable.depth[first_free])) = 1
        // Edge: count increments before slots[first_free] release-publishes the entry.
        _ = ExtTable.count.Add(1)
        (*AtomicUintAt(raw.Of(&ExtTable.slots[first_free]))).StoreOrd(addr, 2)
    }
    Unlock(&ExtTable.lock)
    return (lo: 0, hi: 0, active: false)
}

/// PopExternalStack restores a task's prior external stack registration on
/// exit, or removes the entry when the outermost registration leaves.
/// O(1) expected; allocates nothing.
export PopExternalStack(slot_addr: uint, prev_lo: uint, prev_hi: uint, prev_active: bool) {
    if slot_addr == 0 {
        return
    }
    Lock(&ExtTable.lock)
    start := ExtHash(slot_addr)
    unsafe "ExtTable.lock serializes writers of ExtTable entries" {
        for k in 0..ExtTableCap {
            idx := (start + k) & ExtTableMask
            s := (*AtomicUintAt(raw.Of(&ExtTable.slots[idx]))).LoadOrd(0)
            if s == 0 {
                break
            }
            if s == slot_addr {
                dp := raw.PtrCast[u32, u32](raw.Of(&ExtTable.depth[idx]))
                if prev_active && *dp > 1 {
                    (*AtomicUintAt(raw.Of(&ExtTable.lo[idx]))).StoreOrd(prev_lo, 0)
                    (*AtomicUintAt(raw.Of(&ExtTable.hi[idx]))).StoreOrd(prev_hi, 0)
                    *dp = *dp - 1
                } else {
                    *dp = 0
                    (*AtomicUintAt(raw.Of(&ExtTable.lo[idx]))).StoreOrd(0, 0)
                    (*AtomicUintAt(raw.Of(&ExtTable.hi[idx]))).StoreOrd(0, 0)
                    // Edge: release tombstone before decrementing count so readers stop seeing addr first.
                    (*AtomicUintAt(raw.Of(&ExtTable.slots[idx]))).StoreOrd(1, 2)
                    if ExtTable.count.Add(-1) == 1 {
                        for i in 0..ExtTableCap {
                            sp_atom := AtomicUintAt(raw.Of(&ExtTable.slots[i]))
                            if (*sp_atom).LoadOrd(0) == 1 {
                                (*sp_atom).StoreOrd(0, 2)
                            }
                        }
                    }
                }
                break
            }
        }
    }
    Unlock(&ExtTable.lock)
}

/// ClearExternalStack removes any stale external stack registration for
/// a dead slot header address before returning it to the region free list.
/// O(1) expected; allocates nothing.
export ClearExternalStack(slot_addr: uint) {
    PopExternalStack(slot_addr, 0, 0, false)
}

/// ExternalStackAt reports the active external stack registration [lo, hi)
/// for h when sp lies off h's task slot. O(1) expected; allocates nothing.
export ExternalStackAt(h: *SlotHeader, sp: uint): (active: bool, lo: uint, hi: uint) {
    if raw.IsNull(h) || SlotTop(sp) != 0 {
        return (active: false, lo: 0, hi: 0)
    }
    return ExtLookup(raw.Addr(h))
}

/// IsExternalStackAddr reports whether sp lies inside the calling thread's
/// active registered external stack [lo, hi). Lock-free; allocates nothing.
export IsExternalStackAddr(sp: uint): bool {
    // Edge: relaxed fast-path count; calling thread already owns any active external stack entry.
    if ExtTable.count.LoadOrd(0) == 0 {
        return false
    }
    h := ActiveCarrierSlot()
    if raw.IsNull(h) {
        return false
    }
    ext := ExtLookup(raw.Addr(h))
    return ext.active && ext.lo != 0 && sp >= ext.lo && sp < ext.hi
}

/// SlotBase is the lowest address of the slot whose top is top.
/// O(1); allocates nothing.
export SlotBase(top: uint): uint {
    for i in 0..2 {
        // Edge: as SlotTop's loads.
        base := Trunc[uint](Regions.r[i].base.Load())
        size := Trunc[uint](Regions.r[i].size.Load())
        if base != 0 && top -% base <= size && top > base {
            return top - (Trunc[uint](1) << Trunc[uint](Regions.r[i].shift.Load()))
        }
    }
    // Edge: as SlotTop's word.
    var w := Regions.base_fn.Load()
    if w != 0 {
        unsafe "the word holds SlotBaseLazy's fn value (EnsureRegion)" {
            f := raw.Read(raw.PtrCast[u64, fn(uint): uint](raw.OfMut(mut w)))
            return f(top)
        }
    }
    return 0
}

// SlotBaseLazy is SlotBase over StackSize.Bytes's classes, by their list.
SlotBaseLazy(top: uint): uint {
    // Edge: as SlotTopLazy's.
    var i := Trunc[int](Regions.lazy.Load())
    for i != 0 {
        base := Trunc[uint](Regions.r[i].base.Load())
        size := Trunc[uint](Regions.r[i].size.Load())
        if top -% base <= size && top > base {
            return top - (Trunc[uint](1) << Trunc[uint](Regions.r[i].shift.Load()))
        }
        i = Trunc[int](Regions.r[i].next.Load())
    }
    return 0
}

/// LazyLookups stores SlotTopLazy's and SlotBaseLazy's fn values in the
/// words SlotTop and SlotBase call them through; EnsureRegion calls it,
/// under its lock, after the first Bytes region is on the list.
/// O(1); allocates nothing.
export LazyLookups() {
    var t: fn(uint): uint = SlotTopLazy
    var b: fn(uint): uint = SlotBaseLazy
    unsafe "t and b are fn values; the words hold their bytes" {
        // Edge: after the list's head (EnsureRegion), so a call through a
        // word walks a list whose words are stored.
        Regions.base_fn.Store(raw.Read(raw.PtrCast[fn(uint): uint, u64](raw.Of(&b))))
        Regions.top_fn.Store(raw.Read(raw.PtrCast[fn(uint): uint, u64](raw.Of(&t))))
    }
}
