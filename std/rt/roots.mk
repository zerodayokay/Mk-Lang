// Why: a moving GC requires exact shadow-stack roots stored in slab memory
// whose slots can be relocated in place during safepoints, and every mutator
// read or write must bypass LLVM register caching across calls.
//
// What: RootScopeState, RootSlab, DefaultRootSlabSlots, MaxRootSlabSlots,
// RootWordLoad, RootWordStore, RootSlotRead, RootSlotWrite, RootScopeNew,
// RootScopeFree, RootScopePushSlot, RootScopePopSlot, RootScopeVisit,
// RootScopeLen, and RootScopeSlabs.
//
// How: slabs are heap-allocated doubly-linked contiguous chunks holding
// metadata followed immediately by `cap` 64-bit slots. Every slot access
// goes through mmio.Load[u64] / mmio.Store[u64] bracketed by a zero-instruction
// memory-clobbering inline asm barrier, and copies Plain values <= 8 bytes
// to and from the 64-bit slot word.

import std.mmio
import std.raw

/// Default number of 64-bit root slots per contiguous shadow-stack slab.
export const DefaultRootSlabSlots: int = 64

/// Maximum number of 64-bit root slots allocated in a single growth slab.
export const MaxRootSlabSlots: int = 4096

struct RootSlab {
    prev: *RootSlab
    next: *RootSlab
    cap: int
    len: int
}

/// Opaque runtime state backing a runtime.RootScope across chunked
/// contiguous slabs.
export struct RootScopeState {
    head: *RootSlab
    cur: *RootSlab
    total_len: int
    slabs: int
    next_cap: int
    visiting: u32
}

RootBarrier() {
    unsafe "zero-instruction compiler memory fence prevents register caching across safepoints" {
        asm("", options(nostack, preserves_flags))
    }
}

/// RootWordLoad reads the 64-bit root slot at p using a volatile load
/// surrounded by compiler memory barriers so LLVM never caches a stale
/// unrelocated handle in a register across calls. O(1); allocates nothing.
export RootWordLoad(p: *u64): u64 {
    RootBarrier()
    var w: u64 = 0
    unsafe "p points to an aligned live 64-bit slot inside a RootSlab" {
        w = mmio.Load[u64](p)
    }
    RootBarrier()
    return w
}

/// RootWordStore writes x into the 64-bit root slot at p using a volatile
/// store surrounded by compiler memory barriers. O(1); allocates nothing.
export RootWordStore(p: *u64, x: u64) {
    RootBarrier()
    unsafe "p points to an aligned live 64-bit slot inside a RootSlab" {
        mmio.Store[u64](p, x)
    }
    RootBarrier()
}

/// RootSlotRead loads a Plain 1..8 byte value or raw pointer from slab
/// slot p via RootWordLoad. O(1); allocates nothing.
export RootSlotRead[T: Plain](p: *u64): T
    requires SizeOf[T]() > 0 && SizeOf[T]() <= 8 && AlignOf[T]() <= 8
{
    var w := RootWordLoad(p)
    unsafe "w holds a valid T encoded in little-endian low SizeOf[T]() bytes" {
        return raw.Read(raw.PtrCast[u64, T](raw.Of(&w)))
    }
}

/// RootSlotWrite stores a Plain 1..8 byte value or raw pointer into slab
/// slot p via RootWordStore. O(1); allocates nothing.
export RootSlotWrite[T: Plain](p: *u64, v: T)
    requires SizeOf[T]() > 0 && SizeOf[T]() <= 8 && AlignOf[T]() <= 8
{
    var w: u64 = 0
    var src := v
    unsafe "src holds T (1..8 bytes) and w is an aligned 8-byte slot buffer" {
        raw.Copy(
            raw.PtrCast[u64, u8](raw.OfMut(mut w)),
            raw.PtrCast[T, u8](raw.Of(&src)),
            SizeOf[T](),
        )
    }
    RootWordStore(p, w)
}

SlabHeaderBytes(): int {
    return (SizeOf[RootSlab]() + 7) & ~7
}

SlabBytes(cap: int): int {
    return SlabHeaderBytes() + cap * 8
}

SlabSlotAt(slab: *RootSlab, idx: int): *u64 {
    unsafe "idx is within 0..(*slab).cap behind the 8-byte aligned RootSlab header" {
        return raw.PtrCast[
            u8,
            u64,
        ](raw.Offset(raw.PtrCast[RootSlab, u8](slab), SlabHeaderBytes() + idx * 8))
    }
}

AllocRootSlab(cap: int): *RootSlab {
    bytes := SlabBytes(cap)
    mem := HeapAlloc(bytes, 8)
    if raw.IsNull(mem) {
        return raw.Null[RootSlab]()
    }
    unsafe "mem is a freshly HeapAlloc'd slab of bytes size" {
        raw.Fill(mem, 0, bytes)
        s := raw.PtrCast[u8, RootSlab](mem)
        (*s).prev = raw.Null[RootSlab]()
        (*s).next = raw.Null[RootSlab]()
        (*s).cap = cap
        (*s).len = 0
        return s
    }
}

FreeRootSlab(s: *RootSlab) {
    unsafe "s is an unlinked RootSlab allocated by AllocRootSlab" {
        HeapFree(raw.PtrCast[RootSlab, u8](s), SlabBytes((*s).cap), 8)
    }
}

RootScopeEndVisit(st: *RootScopeState) {
    unsafe "st is live for the duration of Visit" {
        (*st).visiting = 0
    }
}

/// RootScopeNew allocates a RootScopeState configured with initial slab
/// capacity slab_cap.
export RootScopeNew(slab_cap: int): *RootScopeState {
    var init_cap := slab_cap
    if init_cap <= 0 {
        init_cap = DefaultRootSlabSlots
    }
    if init_cap > MaxRootSlabSlots {
        init_cap = MaxRootSlabSlots
    }
    mem := HeapAlloc(SizeOf[RootScopeState](), AlignOf[RootScopeState]())
    if raw.IsNull(mem) {
        raw.Fail(8, "runtime.RootScope: out of memory")
    }
    unsafe "mem is a freshly allocated RootScopeState" {
        st := raw.PtrCast[u8, RootScopeState](mem)
        (*st).head = raw.Null[RootSlab]()
        (*st).cur = raw.Null[RootSlab]()
        (*st).total_len = 0
        (*st).slabs = 0
        (*st).next_cap = init_cap
        (*st).visiting = 0
        return st
    }
}

/// RootScopeFree frees all slabs and the RootScopeState. Panics if Visit
/// is active or live roots remain pushed.
export RootScopeFree(st: *RootScopeState) {
    if raw.IsNull(st) {
        return
    }
    unsafe "st is owned exclusively by the closing RootScope" {
        if (*st).visiting != 0 {
            raw.Fail(8, "runtime.RootScope.Free: cannot free while Visit is active")
        }
        if (*st).total_len != 0 {
            raw.Fail(8, "runtime.RootScope.Free: live roots remain on stack")
        }
        var s := (*st).head
        for !raw.IsNull(s) {
            nxt := (*s).next
            FreeRootSlab(s)
            s = nxt
        }
        HeapFree(
            raw.PtrCast[RootScopeState, u8](st),
            SizeOf[RootScopeState](),
            AlignOf[RootScopeState](),
        )
    }
}

/// RootScopePushSlot reserves and returns the next LIFO slot pointer in st,
/// growing a new contiguous slab chunk when the current slab fills.
export RootScopePushSlot(st: *RootScopeState): *u64 {
    unsafe "st belongs to the active RootScope" {
        if (*st).visiting != 0 {
            raw.Fail(8, "runtime.RootScope.Push: cannot push while Visit is active")
        }
        var cur := (*st).cur
        if raw.IsNull(cur) {
            s := AllocRootSlab((*st).next_cap)
            if raw.IsNull(s) {
                raw.Fail(8, "runtime.RootScope.Push: out of memory")
            }
            (*st).head = s
            (*st).cur = s
            (*st).slabs = 1
            cur = s
        } else if (*cur).len >= (*cur).cap {
            if !raw.IsNull((*cur).next) {
                cur = (*cur).next
                (*st).cur = cur
            } else {
                var ncap := (*cur).cap * 2
                if ncap < (*st).next_cap {
                    ncap = (*st).next_cap
                }
                if ncap > MaxRootSlabSlots {
                    ncap = MaxRootSlabSlots
                }
                s := AllocRootSlab(ncap)
                if raw.IsNull(s) {
                    raw.Fail(8, "runtime.RootScope.Push: out of memory")
                }
                (*cur).next = s
                (*s).prev = cur
                (*st).cur = s
                (*st).slabs += 1
                cur = s
            }
        }
        idx := (*cur).len
        (*cur).len = idx + 1
        (*st).total_len += 1
        return SlabSlotAt(cur, idx)
    }
}

/// RootScopePopSlot pops slot from the top of st in strict LIFO order,
/// clears the unrooted word, and reclaims excess empty slabs.
export RootScopePopSlot(st: *RootScopeState, slot: *u64) {
    unsafe "st belongs to the active RootScope; slot was pushed onto it" {
        if (*st).visiting != 0 {
            raw.Fail(8, "runtime.Root.Pop: cannot pop while Visit is active")
        }
        cur := (*st).cur
        if raw.IsNull(cur) || (*cur).len <= 0 {
            raw.Fail(8, "runtime.Root.Pop: shadow stack underflow")
        }
        top_idx := (*cur).len - 1
        expected := SlabSlotAt(cur, top_idx)
        if !raw.Same(expected, slot) {
            raw.Fail(8, "runtime.Root.Pop: roots must be popped in LIFO order")
        }
        RootWordStore(slot, 0)
        (*cur).len = top_idx
        (*st).total_len -= 1
        if top_idx == 0 && !raw.IsNull((*cur).prev) {
            spare := (*cur).next
            if !raw.IsNull(spare) {
                (*cur).next = raw.Null[RootSlab]()
                (*st).slabs -= 1
                FreeRootSlab(spare)
            }
            (*st).cur = (*cur).prev
        }
    }
}

/// RootScopeVisit visits every live 64-bit root slot across all slabs in
/// insertion order, loading and storing each slot through RootWordLoad and
/// RootWordStore so handles can be relocated in place.
export RootScopeVisit(st: *RootScopeState, const visitor: fn(mut u64)) {
    if raw.IsNull(st) {
        return
    }
    unsafe "st belongs to the active RootScope" {
        if (*st).visiting != 0 {
            raw.Fail(8, "runtime.RootScope.Visit: re-entrant Visit")
        }
        (*st).visiting = 1
        defer RootScopeEndVisit(st)
        var s := (*st).head
        for !raw.IsNull(s) {
            n := (*s).len
            for i in 0..n {
                slot := SlabSlotAt(s, i)
                var w := RootWordLoad(slot)
                visitor(mut w)
                RootWordStore(slot, w)
            }
            if n == 0 || raw.Same(s, (*st).cur) {
                break
            }
            s = (*s).next
        }
    }
}

/// RootScopeLen reports the count of currently live rooted slots in st.
/// O(1); allocates nothing.
export RootScopeLen(st: *RootScopeState): int {
    if raw.IsNull(st) {
        return 0
    }
    unsafe "st belongs to the active RootScope" {
        return (*st).total_len
    }
}

/// RootScopeSlabs reports the number of allocated slabs held by st.
/// O(1); allocates nothing.
export RootScopeSlabs(st: *RootScopeState): int {
    if raw.IsNull(st) {
        return 0
    }
    unsafe "st belongs to the active RootScope" {
        return (*st).slabs
    }
}
