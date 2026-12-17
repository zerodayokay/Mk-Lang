// Why: long-lived object graphs, dynamic entity tables and linear resources
// need a generational slot pool that owns a heap buffer instead of pinning an
// arena, frees outgrown buffers immediately and lets callers take or release
// linear values explicitly.
//
// What: HeapPool[T], HeapPoolIter[T] and HeapPoolIterMut[T]: New, Add, Get,
// GetMut, GetPair, GetManyMut3, GetManyMut, Take, Replace, FreeWith, Remove,
// Len, Iter, IterMut, Sweep, SweepWith, Free, FreeEmpty and FreeEach.
//
// How: shares Handle[T] and PoolBase / PoolIds with Pool[T], uses an
// intrusive free list of vacant slots (head + HeapSlot.next) so slot
// release never allocates or fails, and returns outgrown slot buffers to its
// allocator on growth.

import std.core
import std.raw

// VacantNone marks the end of HeapPool's intrusive free list; valid slot
// indices stay strictly below SlotMax (0xFFFFFFFF).
const VacantNone: u32 = 0xFFFFFFFF

struct HeapSlot[T] {
    ver: u32
    next: u32
    val: ?T
}

/// A generational slot pool backed by an explicit heap Alloc.
///
/// Shares Handle[T] and generation-base conventions with Pool[T], frees
/// outgrown slot buffers immediately on growth, and keeps vacant slots on an
/// intrusive free list so Take, FreeWith, Remove and Sweep never allocate.
/// Linear: end it with Free, FreeEmpty or FreeEach.
export linear view struct HeapPool[T] {
    slots: *HeapSlot[T]
    n: int
    cap: int
    head: u32
    live: int
    base: u32
    owner: *Alloc
    marker: [0]&T
}

unsafe impl[T: Send] Send for HeapPool[T] {}
unsafe impl[T: Share] Share for HeapPool[T] {}

/// A shared iterator over the live values of a HeapPool with their handles,
/// in slot order; made by HeapPool.Iter.
export view struct HeapPoolIter[T] {
    pool: &HeapPool[T]
    i: int
}

/// A mutable iterator over the live values of a HeapPool with their handles,
/// in slot order; made by HeapPool.IterMut. Hands out each live value once as
/// `mut T`.
export view struct HeapPoolIterMut[T] {
    pool: *HeapPool[T]
    i: int
    marker: [0]mut T
}

HeapOwnerCheck(a: &Alloc, owner: *Alloc, op: str) {
    if !raw.Same(raw.Of(a), owner) {
        raw.Fail(12, op)
    }
}

HeapPoolSlot[T](p: *HeapSlot[T], i: int): mut HeapSlot[T] {
    unsafe "slot i < n of the live buffer, initialized, reached under the pool's mut loan" {
        return mut *raw.Offset(p, i)
    }
}

HeapPoolSlotRef[T](p: *HeapSlot[T], i: int): &HeapSlot[T] {
    unsafe "slot i < n of the live buffer, initialized, reached under the pool's shared loan" {
        return &*raw.Offset(p, i)
    }
}

HeapDropValue[T](x: T) {
    unsafe "the caller verified T is not linear or checked raw.IsLinear" {
        raw.Forget(x)
    }
}

HeapNeedsRelease[T](): bool {
    unsafe "HasFree only asks whether T implements Free; it touches no memory" {
        return raw.IsLinear[T]() || raw.HasFree[T]()
    }
}

HeapReleaseValue[T](x: T, a: &Alloc) {
    unsafe "HasFree asks whether T implements Free; Release dispatches to it" {
        if raw.HasFree[T]() {
            raw.Release(x, a)
            return
        }
    }
    if raw.IsLinear[T]() {
        raw.Fail(11, "HeapPool.Free: linear element does not implement Free")
    }
    HeapDropValue(x)
}

HeapPoolGrow[T](p: mut HeapPool[T], a: &Alloc): bool {
    var c := if p.cap > 0 { p.cap * 2 } else { 8 }
    if c > SlotMax {
        c = SlotMax
    }
    size := SizeOf[HeapSlot[T]]()
    align := AlignOf[HeapSlot[T]]()
    if c <= p.cap || c > 0x7FFFFFFFFFFFFFFF / size {
        return false
    }
    old_size := p.cap * size
    var d := p.slots
    unsafe "grows slots via resize or fresh alloc, copies p.cap initialized slots bitwise, and frees any outgrown block immediately" {
        if p.cap == 0 || !core.ResizeBytes(
            a,
            raw.PtrCast[HeapSlot[T], u8](p.slots),
            old_size,
            c * size,
            align,
        ) {
            q := core.AllocBytes(a, c * size, align)
            if raw.IsNull(q) {
                return false
            }
            d = raw.PtrCast[u8, HeapSlot[T]](q)
            if p.cap > 0 {
                raw.Copy(d, p.slots, p.cap)
                core.FreeBytes(a, raw.PtrCast[HeapSlot[T], u8](p.slots), old_size, align)
            }
        }
        for i in p.cap..c {
            raw.Write(raw.Offset(d, i), HeapSlot[T](ver: p.base, next: VacantNone, val: none))
        }
    }
    p.slots = d
    p.cap = c
    return true
}

HeapPoolMatch[T](p: &HeapPool[T], h: Handle[T]): bool {
    if int(h.idx) >= p.n {
        return false
    }
    return HeapPoolSlotRef(p.slots, int(h.idx)).ver == h.ver
}

HeapPoolVacate[T](p: mut HeapPool[T], i: int): ?T {
    s := HeapPoolSlot(p.slots, i)
    if v := Replace(mut s.val, none) {
        p.live -= 1
        if s.ver +% 1 == p.base {
            s.next = VacantNone
            return some(v)
        }
        s.ver = s.ver +% 1
        s.next = p.head
        p.head = Trunc[u32](i)
        return some(v)
    }
    return none
}

HeapPoolFreeBuffer[T](slots: *HeapSlot[T], cap: int, a: &Alloc) {
    if cap == 0 {
        return
    }
    size := SizeOf[HeapSlot[T]]()
    align := AlignOf[HeapSlot[T]]()
    unsafe "slots was allocated from a with cap * size bytes and align" {
        core.FreeBytes(a, raw.PtrCast[HeapSlot[T], u8](slots), cap * size, align)
    }
}

/// An empty heap pool whose allocations use a. A later Add or Free with a
/// different allocator panics (code 12). O(1); allocates nothing until Add.
export HeapPool[T].New(a: &Alloc): HeapPool[T] {
    return HeapPool[T](
        head: VacantNone,
        base: PoolBase(PoolIds.next.Add(1)),
        owner: raw.Of(a),
        marker: [],
        ..zero
    )
}

/// Stores x and returns its Handle[T], reusing the most recently freed slot
/// or allocating at the end. Outgrown slot buffers are freed immediately with
/// a. An a other than the pool's allocator panics (code 12). Fails with
/// OutOfMemory without consuming x when allocation fails or 2^32 - 1 slots
/// are reached. Amortized O(1).
export HeapPool[T].Add(mut self, a: &Alloc, x: T into self): OutOfMemory!Handle[T] {
    if self.head != VacantNone {
        idx := self.head
        s := HeapPoolSlot(self.slots, int(idx))
        self.head = s.next
        s.next = VacantNone
        ver := s.ver
        if old := Replace(mut s.val, some(x)) {
            HeapDropValue(old) // vacant slots hold none
        }
        self.live += 1
        return Handle[T](idx, ver)
    }
    if self.n == self.cap {
        HeapOwnerCheck(a, self.owner, "HeapPool.Add")
        if !HeapPoolGrow(mut *self, a) {
            fail OutOfMemory
        }
    }
    i := self.n
    self.n += 1
    s := HeapPoolSlot(self.slots, i)
    ver := s.ver
    if old := Replace(mut s.val, some(x)) {
        HeapDropValue(old) // fresh slots hold none
    }
    self.live += 1
    return Handle[T](idx: Trunc[u32](i), ver)
}

/// The value h names; none for a stale, foreign or out-of-range handle,
/// never a panic. O(1).
export HeapPool[T].Get(&self, h: Handle[T]): ?&T {
    if !HeapPoolMatch(self, h) {
        return none
    }
    s := HeapPoolSlotRef(self.slots, int(h.idx))
    if v := &s.val {
        return some(v)
    }
    return none
}

/// The value h names, to update in place; none as Get. O(1).
export HeapPool[T].GetMut(mut self, h: Handle[T]): ?mut T {
    if !HeapPoolMatch(&*self, h) {
        return none
    }
    s := HeapPoolSlot(self.slots, int(h.idx))
    if v := mut s.val {
        return some(v)
    }
    return none
}

/// The values of h and k, both writable; none when h and k name the same
/// slot or either names no live value of this pool, never a panic. O(1).
export HeapPool[T].GetPair(mut self, h: Handle[T], k: Handle[T]): ?(a: mut T, b: mut T) from self {
    if h.idx == k.idx || !HeapPoolMatch(&*self, h) || !HeapPoolMatch(&*self, k) {
        return none
    }
    unsafe "h.idx != k.idx and both are below n: two distinct initialized slots under the pool's mut loan, so references never alias" {
        sa := mut *raw.Offset(self.slots, int(h.idx))
        sb := mut *raw.Offset(self.slots, int(k.idx))
        if x := mut sa.val {
            if y := mut sb.val {
                return some((a: x, b: y))
            }
        }
    }
    return none
}

/// The values of h, k and m, writable in argument order. Returns none if
/// two handles name the same slot or any names no live value of this pool.
/// O(1); allocates nothing.
export HeapPool[T].GetManyMut3(
    mut self,
    h: Handle[T],
    k: Handle[T],
    m: Handle[T],
): ?(a: mut T, b: mut T, c: mut T) from self {
    if h.idx == k.idx || h.idx == m.idx || k.idx == m.idx || !HeapPoolMatch(
        &*self,
        h,
    ) || !HeapPoolMatch(&*self, k) || !HeapPoolMatch(&*self, m) {
        return none
    }
    unsafe "the handles match three distinct initialized slots of self; only present payloads are lent, and their disjoint references carry self's mut loan" {
        a := mut *raw.Offset(self.slots, int(h.idx))
        b := mut *raw.Offset(self.slots, int(k.idx))
        c := mut *raw.Offset(self.slots, int(m.idx))
        if x := mut a.val {
            if y := mut b.val {
                if z := mut c.val {
                    return some((a: x, b: y, c: z))
                }
            }
        }
    }
    return none
}

/// Lends the values in handle order. Returns none on repeated slots or
/// handles that name no live value, and some of an empty array for N = 0.
/// O(N^2) duplicate scan, O(N) stack space, no heap or arena allocation.
export HeapPool[T].GetManyMut[const N: int](mut self, handles: [N]Handle[T]): ?[N]mut T from self {
    var ptrs: [N]*T = [raw.Null[T](); N]
    for i in 0..N {
        h := handles[i]
        if !HeapPoolMatch(&*self, h) {
            return none
        }
        for j in 0..i {
            if handles[j].idx == h.idx {
                return none
            }
        }
        s := HeapPoolSlot(self.slots, int(h.idx))
        if v := mut s.val {
            ptrs[i] = raw.OfMut(v)
            continue
        }
        return none
    }
    // *T and mut T have the same representation.
    unsafe "every entry points to the live payload of a distinct slot under self's exclusive loan" {
        return some(raw.Read(raw.PtrCast[[N]*T, [N]mut T](raw.Of(&ptrs))))
    }
}

/// Removes h's value from the pool, makes its handles stale and returns it;
/// none when h names no live value. Works for linear T without dropping. O(1).
export HeapPool[T].Take(mut self, h: Handle[T]): ?T {
    if !HeapPoolMatch(&*self, h) {
        return none
    }
    return HeapPoolVacate(mut *self, int(h.idx))
}

/// Exchanges h's live value with x, returning `(ok: true, value: old)` on a
/// live handle or `(ok: false, value: x)` unchanged when stale so linear
/// values are never dropped. O(1).
export HeapPool[T].Replace(mut self, h: Handle[T], x: T into self): (ok: bool, value: T) {
    if !HeapPoolMatch(&*self, h) {
        return (ok: false, value: x)
    }
    s := HeapPoolSlot(self.slots, int(h.idx))
    if s.val.IsNone() {
        return (ok: false, value: x)
    }
    old := Replace(mut s.val, some(x))
    if v := old {
        return (ok: true, value: v)
    }
    raw.Fail(8, "HeapPool.Replace: slot unexpectedly empty")
}

/// Removes h's value and passes it to release, making its handles stale and
/// returning true; false when h names no live value. Works for linear T. O(1).
export HeapPool[T].FreeWith(mut self, h: Handle[T], const release: fn(T)): bool {
    if v := self.Take(h) {
        release(v)
        return true
    }
    return false
}

/// Drops h's value, makes its handles stale and returns true; false when h
/// names no live value. T may not be linear (E0701 at the call; use Take or
/// FreeWith for linear values). O(1).
export HeapPool[T].Remove(mut self, h: Handle[T]): bool {
    if !HeapPoolMatch(&*self, h) {
        return false
    }
    if HeapPoolSlotRef(self.slots, int(h.idx)).val.IsNone() {
        return false
    }
    if raw.IsLinear[T]() {
        raw.Fail(8, "HeapPool.Remove would drop a linear value")
    }
    if v := HeapPoolVacate(mut *self, int(h.idx)) {
        HeapDropValue(v)
        return true
    }
    return false
}

/// The number of live values. O(1).
export HeapPool[T].Len(&self): int {
    return self.live
}

/// Iterates the live values in slot order. O(1); a whole pass is O(n), n
/// the slots ever used. Allocates nothing.
export HeapPool[T].Iter(&self): HeapPoolIter[T] from self {
    return HeapPoolIter[T](pool: self, i: 0)
}

/// Iterates the live values in slot order with mutable references. O(1); a
/// whole pass is O(n), n the slots ever used. Allocates nothing.
export HeapPool[T].IterMut(mut self): HeapPoolIterMut[T] from self {
    return HeapPoolIterMut[T](pool: raw.OfMut(self), i: 0, marker: [])
}

/// The next live value and its handle, or none after the last. O(1)
/// amortized; scanning gaps is O(n).
export HeapPoolIter[T].Next(mut self): ?(handle: Handle[T], value: &T) from self.pool {
    for self.i < self.pool.n {
        i := self.i
        self.i = i + 1
        s := HeapPoolSlotRef(self.pool.slots, i)
        if v := &s.val {
            return some((handle: Handle[T](idx: Trunc[u32](i), ver: s.ver), value: v))
        }
    }
    return none
}

/// The next live value as `mut T` and its handle, or none after the last.
export HeapPoolIterMut[T].Next(mut self): ?(handle: Handle[T], value: mut T) from self.pool {
    unsafe "self.pool points to a live HeapPool under this iterator's mut loan; each slot i is visited at most once so yielded values do not overlap" {
        n := (*self.pool).n
        slots := (*self.pool).slots
        for self.i < n {
            i := self.i
            self.i = i + 1
            s := mut *raw.Offset(slots, i)
            ver := s.ver
            if v := mut s.val {
                return some((handle: Handle[T](idx: Trunc[u32](i), ver), value: v))
            }
        }
    }
    return none
}

/// Drops every live value whose keep returns false and returns the count
/// dropped. T may not be linear (E0701 at the call; use SweepWith for
/// linear values). n calls of keep, n the slots ever used.
export HeapPool[T].Sweep(mut self, const keep: fn(Handle[T], &T): bool): int {
    var dropped := 0
    for i in 0..self.n {
        s := HeapPoolSlotRef(self.slots, i)
        var drop := false
        if v := &s.val {
            drop = !keep(Handle[T](idx: Trunc[u32](i), ver: s.ver), v)
        }
        if !drop {
            continue
        }
        if raw.IsLinear[T]() {
            raw.Fail(8, "HeapPool.Sweep would drop a linear value")
        }
        if v := HeapPoolVacate(mut *self, i) {
            HeapDropValue(v)
            dropped += 1
        }
    }
    return dropped
}

/// Removes every live value whose keep returns false, hands each removed value
/// to release, and returns the count removed. Works for linear T. n calls of
/// keep, n the slots ever used.
export HeapPool[T].SweepWith(
    mut self,
    const keep: fn(Handle[T], &T): bool,
    const release: fn(T),
): int {
    var removed := 0
    for i in 0..self.n {
        s := HeapPoolSlotRef(self.slots, i)
        var drop := false
        if v := &s.val {
            drop = !keep(Handle[T](idx: Trunc[u32](i), ver: s.ver), v)
        }
        if !drop {
            continue
        }
        if v := HeapPoolVacate(mut *self, i) {
            release(v)
            removed += 1
        }
    }
    return removed
}

/// Releases every live value with a and frees the slot buffer. An a other
/// than the pool's allocator panics (code 12). E0701 when T is linear and
/// not Free; use FreeEmpty or FreeEach instead. O(1) when T needs no release,
/// else O(n).
impl[T] Free for HeapPool[T] {
    Free(self, a: &Alloc) {
        HeapPool(slots, n, cap, owner, marker, ..) := self
        HeapOwnerCheck(a, owner, "HeapPool.Free")
        HeapDropValue(marker)
        if HeapNeedsRelease[T]() {
            for i in 0..n {
                s := HeapPoolSlot(slots, i)
                if v := Replace(mut s.val, none) {
                    HeapReleaseValue(v, a)
                }
            }
        }
        HeapPoolFreeBuffer(slots, cap, a)
    }
}

/// Frees the slot buffer of an empty pool with a. Panics (code 12) when a is
/// not the pool's allocator, or (code 11) when live values remain. O(1).
export HeapPool[T].FreeEmpty(self, a: &Alloc) {
    HeapPool(slots, cap, live, owner, marker, ..) := self
    HeapOwnerCheck(a, owner, "HeapPool.FreeEmpty")
    HeapDropValue(marker)
    if live != 0 {
        raw.Fail(11, "HeapPool.FreeEmpty: pool is not empty")
    }
    HeapPoolFreeBuffer(slots, cap, a)
}

/// Removes every live value in slot order, passes each to release, and frees
/// the slot buffer with a. Panics (code 12) when a is not the pool's
/// allocator. O(n).
export HeapPool[T].FreeEach(self, a: &Alloc, const release: fn(T)) {
    HeapPool(slots, n, cap, owner, marker, ..) := self
    HeapOwnerCheck(a, owner, "HeapPool.FreeEach")
    HeapDropValue(marker)
    for i in 0..n {
        s := HeapPoolSlot(slots, i)
        if v := Replace(mut s.val, none) {
            release(v)
        }
    }
    HeapPoolFreeBuffer(slots, cap, a)
}
