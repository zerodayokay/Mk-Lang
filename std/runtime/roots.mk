// Why: moving garbage collectors and conservative-free runtimes need an exact
// shadow-stack of live GC roots whose slots enforce compile-time LIFO scoping
// and cannot be cached across GC safepoints by the optimizer.
//
// What: RootScope and linear mut view struct Root[T].
//
// How: RootScope owns chunked contiguous slabs managed through std.rt opaque
// helpers; Push returns a linear mut view Root[T] borrowing &RootScope so
// Pop consumes it in LIFO order (`defer r.Pop()`), E0402 catches leaks, and
// Get/Set/Visit access slab slots via volatile + memory-barrier std.rt ops.
// A rooted value's loans go into the scope (`into self`), so a slot never
// outlives what it refers to and a value Get reads back stays valid after
// Pop; Visit, which rewrites raw slot words, is callable only inside
// `unsafe`.

import std.raw
import std.rt

/// RootScope holds an exact shadow-stack of 64-bit GC roots or raw pointers
/// across chunked contiguous slabs. Call Free (typically `defer rs.Free()`)
/// once all pushed roots have been popped.
export linear mut view struct RootScope {
    state: *rt.RootScopeState
}

/// Root[T] is a linear mutable view onto one live shadow-stack slot inside a
/// RootScope. Every pushed root must be consumed via Pop (`defer r.Pop()`),
/// otherwise the compiler rejects the leak with E0402.
export linear mut view struct Root[T: Plain] {
    state: *rt.RootScopeState
    slot: *u64
    scope_marker: [0]&RootScope
    val_marker: [0]T
}

/// Allocates a new exact shadow-stack root scope using the default slab chunk
/// capacity (64 slots).
export RootScope.New(): RootScope {
    return RootScope(state: rt.RootScopeNew(rt.DefaultRootSlabSlots))
}

/// Allocates a new exact shadow-stack root scope whose initial slab chunk
/// holds slab_slots entries (clamped to 4096). Panics (code 8) when
/// slab_slots <= 0.
export RootScope.NewWithSlab(slab_slots: int): RootScope {
    if slab_slots <= 0 {
        raw.Fail(8, "runtime.RootScope.NewWithSlab: slab_slots must be positive")
    }
    return RootScope(state: rt.RootScopeNew(slab_slots))
}

/// Reports the number of currently live rooted slots across all slabs.
/// O(1); allocates nothing.
export RootScope.Len(&self): int {
    return rt.RootScopeLen(self.state)
}

/// Reports the number of contiguous slab chunks currently allocated by this
/// scope (including at most one retained empty spare slab).
/// O(1); allocates nothing.
export RootScope.Slabs(&self): int {
    return rt.RootScopeSlabs(self.state)
}

/// Pushes v onto the shadow-stack and returns a linear Root[T] handle
/// borrowing self. Pair immediately with `defer r.Pop()` so unrooting is
/// enforced in LIFO order and leaks are rejected at compile time (E0402).
/// v's loans go into self: a scope from New holds only static loans, so a
/// reference to a frame value cannot be rooted (E0605).
/// O(1) amortized; allocates a new slab chunk only when the active slab fills.
export RootScope.Push[T: Plain](&self, v: T into self): Root[T] from self
    requires SizeOf[T]() > 0 && SizeOf[T]() <= 8 && AlignOf[T]() <= 8
{
    slot := rt.RootScopePushSlot(self.state)
    rt.RootSlotWrite[T](slot, v)
    return Root[T](state: self.state, slot: slot, scope_marker: [], val_marker: [])
}

/// Visits every live root slot across all slabs in insertion order, allowing
/// a moving collector to inspect and relocate handles in place. Re-entrant
/// Visit or Push/Pop during Visit panics (code 8). Called only inside
/// `unsafe` (E1101): the caller answers for every word the visitor writes
/// being a valid value of the T its Root reads back.
/// O(Len()); allocates nothing.
export RootScope.Visit(&self, const visitor: fn(mut u64)) {
    rt.RootScopeVisit(self.state, visitor)
}

/// Frees all slab chunks owned by this RootScope. Every Root[T] borrowed
/// from this scope must already be popped (E0503 if still live).
export RootScope.Free(self) {
    RootScope(state: st) := self
    rt.RootScopeFree(st)
}

/// Reads the current root value from its slab slot through an opaque volatile
/// std.rt helper so LLVM never reuses a cached pre-GC pointer across calls.
/// Push and Set admit only loans that outlive the scope, so the value read
/// back stays valid after Pop.
/// O(1); allocates nothing.
export Root[T].Get(&self): T
    requires SizeOf[T]() > 0 && SizeOf[T]() <= 8 && AlignOf[T]() <= 8
{
    return rt.RootSlotRead[T](self.slot)
}

/// Updates the slab slot's rooted value through an opaque volatile std.rt
/// helper. v's loans go into self, so they outlive the root.
/// O(1); allocates nothing.
export Root[T].Set(&self, v: T into self)
    requires SizeOf[T]() > 0 && SizeOf[T]() <= 8 && AlignOf[T]() <= 8
{
    rt.RootSlotWrite[T](self.slot, v)
}

/// Unroots this handle in LIFO order and consumes the linear Root[T]. Panics
/// (code 8) if popped out of LIFO order. O(1); allocates nothing.
export Root[T].Pop(self) {
    Root(state: st, slot: p, scope_marker: _, val_marker: _) := self
    rt.RootScopePopSlot(st, p)
}

/// WordRootScope holds an exact shadow-stack of raw 64-bit `u64` words across
/// chunked contiguous slabs. Because every slot holds only a `u64` (never a
/// raw pointer or type with bit invariants), `WordRootScope.Visit` is safe to
/// call without `unsafe`. Call `Free` once all pushed `WordRoot` handles have
/// been popped.
export linear mut view struct WordRootScope {
    state: *rt.RootScopeState
}

/// WordRoot is a linear mutable view onto one live `u64` shadow-stack slot
/// inside a `WordRootScope`. Every pushed handle must be consumed via `Pop`
/// (`defer r.Pop()`) in LIFO order.
export linear mut view struct WordRoot {
    state: *rt.RootScopeState
    slot: *u64
    scope_marker: [0]&WordRootScope
}

/// Allocates a new `u64`-only shadow-stack root scope using the default slab
/// chunk capacity (64 slots).
export WordRootScope.New(): WordRootScope {
    return WordRootScope(state: rt.RootScopeNew(rt.DefaultRootSlabSlots))
}

/// Allocates a new `u64`-only shadow-stack root scope whose initial slab chunk
/// holds `slab_slots` entries (clamped to 4096). Panics (code 8) when
/// `slab_slots <= 0`.
export WordRootScope.NewWithSlab(slab_slots: int): WordRootScope {
    if slab_slots <= 0 {
        raw.Fail(8, "runtime.WordRootScope.NewWithSlab: slab_slots must be positive")
    }
    return WordRootScope(state: rt.RootScopeNew(slab_slots))
}

/// Reports the number of currently live rooted words across all slabs.
/// O(1); allocates nothing.
export WordRootScope.Len(&self): int {
    return rt.RootScopeLen(self.state)
}

/// Reports the number of contiguous slab chunks currently allocated by this
/// scope (including at most one retained empty spare slab).
/// O(1); allocates nothing.
export WordRootScope.Slabs(&self): int {
    return rt.RootScopeSlabs(self.state)
}

/// Pushes `v` onto the shadow-stack and returns a linear `WordRoot` borrowing
/// `self`. Pair with `defer r.Pop()` for LIFO unrooting.
export WordRootScope.Push(&self, v: u64): WordRoot from self {
    slot := rt.RootScopePushSlot(self.state)
    rt.RootSlotWrite[u64](slot, v)
    return WordRoot(state: self.state, slot: slot, scope_marker: [])
}

/// Visits every live `u64` slot across all slabs in insertion order, allowing
/// a moving collector to inspect and update word handles in place without
/// `unsafe`. Re-entrant `Visit` or `Push`/`Pop` during `Visit` panics (code 8).
/// O(Len()); allocates nothing.
export WordRootScope.Visit(&self, const visitor: fn(mut u64)) {
    rt.RootScopeVisit(self.state, visitor)
}

/// Frees all slab chunks owned by this `WordRootScope`. Every `WordRoot`
/// borrowed from this scope must already be popped.
export WordRootScope.Free(self) {
    WordRootScope(state: st) := self
    rt.RootScopeFree(st)
}

/// Reads the current `u64` word from its slab slot through a volatile load so
/// the optimizer never caches a stale handle across a GC safepoint.
export WordRoot.Get(&self): u64 {
    return rt.RootSlotRead[u64](self.slot)
}

/// Updates the slab slot's `u64` word through a volatile store.
export WordRoot.Set(&self, v: u64) {
    rt.RootSlotWrite[u64](self.slot, v)
}

/// Unroots this handle in LIFO order and consumes the linear `WordRoot`.
/// Panics (code 8) if popped out of LIFO order.
export WordRoot.Pop(self) {
    WordRoot(state: st, slot: p, scope_marker: _) := self
    rt.RootScopePopSlot(st, p)
}
