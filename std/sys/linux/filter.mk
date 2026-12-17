// Why: runtime.AddFaultFilter and std.vm's code regions (JIT code, guarded
// buffers) must see a fault before Mk's own report and take it over.
//
// What: one filter hook, called by SigFault (fault.mk) on the alternate
// signal stack before Mk's report, and a table of code regions whose faults
// go to the hook and are never reported as faults in Mk code.
//
// How: lock-free, because the handler reads both while a thread may be
// adding to them: each entry is written before its count or its word is
// published, and a fault taken while one is changed never waits.

import std.raw

// FilterState holds the hook's fn bytes (set is 1 once written) and a
// lock-free linked list of code-region chunks starting at head. Each chunk
// holds CodeSlots pairs (lo, hi), each with a state word st whose low two
// bits are the slot's state (0 free, 1 claimed, 2 live, 3 being removed) and
// whose other bits count the slot's uses. Every change of a slot moves its
// st word forward, so a reader that sees the same live st word before and
// after it reads lo and hi read one region's pair (a seqlock with no waiting:
// a reader that sees a change skips the slot). Allocated chunks stay linked
// for the process lifetime so InCodeRegion never dereferences freed memory.
const CodeSlots: int = 64
const CodeChunkPage: int = 4096

struct CodeChunk {
    next: u64
    st: [64]u64
    lo: [64]u64
    hi: [64]u64
}

struct FilterState {
    hook: raw.Atomic[u64]
    set: raw.Atomic[u32]
    head: CodeChunk
}

var Filters: FilterState = FilterState(
    hook: raw.Atomic[u64].New(0),
    set: raw.Atomic[u32].New(0),
    head: Zero[CodeChunk](),
)

/// FaultFilterHook installs f, called on a fault as f(context, kind, addr,
/// pc): context the kernel's ucontext_t, kind 2 (SIGSEGV or SIGBUS: an
/// access; std.runtime tells a guard page's fault, kind 1, by the slot
/// regions) or 3 (SIGILL: an illegal instruction); true returns from the handler, which resumes at the context f
/// may have edited. Called once (std.runtime's first AddFaultFilter).
/// O(1); allocates nothing.
export FaultFilterHook(f: fn(*u8, u32, uint, uint): bool) {
    unsafe "the hook word is an atomic's memory" {
        raw.Write(
            raw.PtrCast[raw.Atomic[u64], fn(*u8, u32, uint, uint): bool](raw.Of(&Filters.hook)),
            f,
        )
    }
    // Edge: the Store publishes the hook's bytes, written above, to the
    // handler's Load.
    Filters.set.Store(1)
}

HeadChunkAddr(): uint {
    unsafe "Filters.head is static for the lifetime of the process" {
        return raw.Addr(raw.Of(&Filters.head))
    }
}

ChunkNext(chunk: uint): &raw.Atomic[uint] {
    unsafe "chunk is &Filters.head or a committed CodeChunk slab; next at offset 0 has raw.Atomic[uint]'s layout" {
        return &*raw.PtrCast[u8, raw.Atomic[uint]](raw.FromAddr[u8](chunk))
    }
}

// ChunkWord is word k of chunk's array a (0 lo, 1 hi, 2 st), as an atomic.
ChunkWord(chunk: uint, a: int, k: int): &raw.Atomic[u64] {
    unsafe "chunk is a live CodeChunk whose arrays have raw.Atomic[u64]'s layout, and every access is atomic" {
        c := raw.PtrCast[u8, CodeChunk](raw.FromAddr[u8](chunk))
        p := if a == 0 { raw.Of(&(*c).lo[k]) } else if a == 1 { raw.Of(&(*c).hi[k]) } else { raw.Of(&(*c).st[k]) }
        return &*raw.PtrCast[u64, raw.Atomic[u64]](p)
    }
}

/// CodeRegionAdd records [lo, hi) as a code region, growing the chunk list
/// by one OS page whenever all existing slots are occupied; false only if
/// allocating a new chunk page fails. Lock-free: a slot is claimed (st 0 to
/// 1), written, then published (st 2), or slot 0 of a fresh chunk is set
/// live before linking next.
export CodeRegionAdd(lo: uint, hi: uint): bool {
    var cur := HeadChunkAddr()
    for {
        for k in 0..CodeSlots {
            // Edge: seq_cst; the Cas from a free st word (state 0) claims the
            // slot for this caller alone, and the Store of state 2 below
            // publishes lo and hi, written before it, to InCodeRegion's Loads.
            s := ChunkWord(cur, 2, k).Load()
            if s & 3 == 0 && ChunkWord(cur, 2, k).Cas(s, s + 1) {
                ChunkWord(cur, 0, k).Store(u64(lo))
                ChunkWord(cur, 1, k).Store(u64(hi))
                ChunkWord(cur, 2, k).Store(s + 2)
                return true
            }
        }
        // Edge: seq_cst; pairs with CodeRegionAdd's ChunkNext.Cas so the next
        // slab's zeroed slots and initial entry are visible before walking it.
        nxt := ChunkNext(cur).Load()
        if nxt != 0 {
            cur = nxt
            continue
        }
        p := Reserve(CodeChunkPage, CodeChunkPage)
        if raw.IsNull(p) {
            return false
        }
        if !Commit(p, CodeChunkPage) {
            Release(p, CodeChunkPage)
            return false
        }
        na := raw.Addr(p)
        // Edge: seq_cst; Cas below publishes the zero-committed slab and slot
        // 0's (lo, hi, st=2) to any reader following cur.next.
        ChunkWord(na, 0, 0).Store(u64(lo))
        ChunkWord(na, 1, 0).Store(u64(hi))
        ChunkWord(na, 2, 0).Store(2)
        if ChunkNext(cur).Cas(0, na) {
            return true
        }
        Release(p, CodeChunkPage)
        cur = HeadChunkAddr()
    }
}

/// CodeRegionRemove forgets the code region that starts at lo, recorded by
/// CodeRegionAdd and removed once (std.vm's CodeRegion.Release): its slot
/// goes from live to being removed (st 3), is cleared, and is freed with
/// its use count advanced. Allocates nothing.
export CodeRegionRemove(lo: uint) {
    var cur := HeadChunkAddr()
    for cur != 0 {
        for k in 0..CodeSlots {
            // Edge: seq_cst; only the region's owner removes it, so a live st
            // word whose lo is this one stays live until the Cas below, and a
            // reader that read the slot before the Cas sees st change after.
            s := ChunkWord(cur, 2, k).Load()
            if s & 3 == 2 && ChunkWord(
                cur,
                0,
                k,
            ).Load() == u64(lo) && ChunkWord(cur, 2, k).Cas(s, s + 1) {
                ChunkWord(cur, 0, k).Store(0)
                ChunkWord(cur, 1, k).Store(0)
                ChunkWord(cur, 2, k).Store(s + 2)
                return
            }
        }
        // Edge: seq_cst; pairs with CodeRegionAdd's ChunkNext.Cas so the next
        // slab's zeroed slots and initial entry are visible before walking it.
        cur = ChunkNext(cur).Load()
    }
}

/// InCodeRegion is whether pc lies in a recorded code region: a slot counts
/// when its st word is live and the same before and after lo and hi are
/// read; a slot changing meanwhile is skipped, since the region at pc, if
/// any, was recorded before the fault and is not being removed. Never
/// waits (the fault handlers call it); allocates nothing.
export InCodeRegion(pc: uint): bool {
    var cur := HeadChunkAddr()
    for cur != 0 {
        for k in 0..CodeSlots {
            // Edge: seq_cst; the first Load of a live st word pairs with
            // CodeRegionAdd's Store of it, so lo and hi read after it are that
            // region's, unless st moved, which the second Load sees.
            s := ChunkWord(cur, 2, k).Load()
            if s & 3 == 2 {
                l := ChunkWord(cur, 0, k).Load()
                h := ChunkWord(cur, 1, k).Load()
                if ChunkWord(cur, 2, k).Load() == s && u64(pc) >= l && u64(pc) < h {
                    return true
                }
            }
        }
        // Edge: seq_cst; pairs with CodeRegionAdd's ChunkNext.Cas so the next
        // slab's zeroed slots and initial entry are visible before walking it.
        cur = ChunkNext(cur).Load()
    }
    return false
}

// Filter runs the hook on the ucontext_t at uc; true when it asked to
// resume. False with no hook.
Filter(uc: *u8, kind: u32, addr: uint, pc: uint): bool {
    // Edge: as FaultFilterHook's Store.
    if Filters.set.Load() != 1 {
        return false
    }
    unsafe "uc is the kernel's ucontext_t; the hook's bytes were written before set" {
        f := raw.Read(raw.PtrCast[
            raw.Atomic[u64],
            fn(*u8, u32, uint, uint): bool,
        ](raw.Of(&Filters.hook)))
        return f(uc, kind, addr, pc)
    }
}
