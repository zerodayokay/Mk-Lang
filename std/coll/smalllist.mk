// Why: small vectors commonly hold only a few elements, so paying an arena or
// heap allocation for every short list wastes allocator work and cache lines;
// SmallList and HeapSmallList keep up to N elements inline and spill only when
// growth passes N.
//
// What: SmallList[T, const N: int] (arena spill), HeapSmallList[T, const N: int]
// (heap spill with linear Free / FreeEmpty / FreeEach), SmallListIter[T], and
// Slice[T] implementations for both.
//
// How: InlineBuf[T, N] reserves an uninitialized aligned [N]T payload inside
// the enum's non-Empty variant layout (tag byte at 0, payload at AlignOf[T]()
// whenever N > 0 and SizeOf[T]() > 0). While cap <= N elements live inline in
// the value without any self-referential pointer, so moving a SmallList by
// value never invalidates element addresses; once growth spills past N, cap > N
// and elements live in the allocated ptr buffer (outgrown heap buffers are
// freed immediately by GrowSlots). All raw pointer casts stay inside std.core.

import std.core
import std.raw

enum InlineBuf[T, const N: int] {
    Empty
    Filled(xs: [N]T)
}

InlinePtr[T, const N: int](b: &InlineBuf[T, N]): *T {
    if N == 0 || SizeOf[T]() == 0 {
        return Dangling[T]()
    }
    return core.MemByteOffset[InlineBuf[T, N], T](raw.Of(b), AlignOf[T]())
}

InlinePtrMut[T, const N: int](b: mut InlineBuf[T, N]): *T {
    if N == 0 || SizeOf[T]() == 0 {
        return Dangling[T]()
    }
    return core.MemByteOffset[InlineBuf[T, N], T](raw.OfMut(b), AlignOf[T]())
}

SmallEnsure[T, const N: int](
    ptr: mut *T,
    n: int,
    cap: mut int,
    inline: &InlineBuf[T, N],
    a: &Alloc,
    need: int,
    free_old: bool,
): bool {
    if need <= *cap {
        return true
    }
    var c := NextCap(*cap, need)
    if c <= N {
        c = N + 1
    }
    if *cap <= N {
        np := AllocSlots[T](a, c)
        if raw.IsNull(np) {
            return false
        }
        if n > 0 {
            SlotCopy(np, 0, InlinePtr(inline), 0, n)
        }
        *ptr = np
        *cap = c
        return true
    }
    np := GrowSlots(a, *ptr, n, *cap, c, free_old)
    if raw.IsNull(np) {
        return false
    }
    *ptr = np
    *cap = c
    return true
}

/// A shared iterator over the elements of a SmallList or HeapSmallList in
/// index order; made by Iter.
export view struct SmallListIter[T] {
    xs: []T
    i: int
}

/// The next element reference, or none after the last. O(1); allocates
/// nothing.
export SmallListIter[T].Next(mut self): ?&T from self.xs {
    if self.i >= self.xs.Len() {
        return none
    }
    i := self.i
    self.i = i + 1
    return some(&self.xs[i])
}

/// An arena-backed growable list that stores up to N elements inline inside
/// the value before spilling to its arena. Moves bitwise when not spilled.
/// T may not be linear (E0701 on Push, Insert, Set and Extend): use
/// HeapSmallList for linear values.
export view struct SmallList[T, const N: int] {
    ptr: *T
    n: int
    cap: int
    alloc: &Alloc
    inline: InlineBuf[T, N]
}

/// A heap-backed growable list that stores up to N elements inline inside the
/// value before spilling to its allocator a, freeing outgrown heap buffers
/// immediately. Linear: end it with Free, FreeEmpty or FreeEach.
export linear view struct HeapSmallList[T, const N: int] {
    ptr: *T
    n: int
    cap: int
    owner: *Alloc
    inline: InlineBuf[T, N]
    marker: [0]&T
}

unsafe impl[T: Send, const N: int] Send for HeapSmallList[T, N] {}
unsafe impl[T: Share, const N: int] Share for HeapSmallList[T, N] {}

SmallBase[T, const N: int](l: &SmallList[T, N]): *T {
    if l.cap > N {
        return l.ptr
    }
    return InlinePtr(&l.inline)
}

SmallBaseMut[T, const N: int](l: mut SmallList[T, N]): *T {
    if l.cap > N {
        return l.ptr
    }
    return InlinePtrMut(mut l.inline)
}

HeapSmallBase[T, const N: int](l: &HeapSmallList[T, N]): *T {
    if l.cap > N {
        return l.ptr
    }
    return InlinePtr(&l.inline)
}

HeapSmallBaseMut[T, const N: int](l: mut HeapSmallList[T, N]): *T {
    if l.cap > N {
        return l.ptr
    }
    return InlinePtrMut(mut l.inline)
}

impl[T, const N: int] Slice[T] for SmallList[T, N] {
    Items(&self): []T {
        return core.MemSlice(SmallBase(self), self.n)
    }

    ItemsMut(mut self): mut []T {
        return core.MemSliceMut(SmallBaseMut(self), self.n)
    }
}

impl[T, const N: int] Slice[T] for HeapSmallList[T, N] {
    Items(&self): []T {
        return core.MemSlice(HeapSmallBase(self), self.n)
    }

    ItemsMut(mut self): mut []T {
        return core.MemSliceMut(HeapSmallBaseMut(self), self.n)
    }
}

/// An empty SmallList with inline capacity N that spills into a. O(1);
/// allocates nothing until growth passes N.
export SmallList[T, N].New(a: &Arena): SmallList[T, N] {
    return SmallList[T, N](
        ptr: Dangling[T](),
        n: 0,
        cap: N,
        alloc: a.Alloc(),
        inline: InlineBuf[T, N].Empty,
    )
}

/// Appends x to the end, spilling inline elements to the arena when growth
/// passes N. T may not be linear (E0701 at the call). Amortized O(1).
export SmallList[T, N].Push(mut self, x: T into self): OutOfMemory!void {
    if self.n == self.cap {
        if self.n == MaxBytes {
            fail OutOfMemory
        }
        if !SmallEnsure(
            mut self.ptr,
            self.n,
            mut self.cap,
            &self.inline,
            self.alloc,
            self.n + 1,
            false,
        ) {
            fail OutOfMemory
        }
    }
    SlotWrite(SmallBaseMut(self), self.n, x)
    self.n += 1
}

/// Removes and returns the last element, or none when empty. O(1).
export SmallList[T, N].Pop(mut self): ?T {
    if self.n == 0 {
        return none
    }
    self.n -= 1
    return some(SlotRead(SmallBaseMut(self), self.n))
}

/// A shared reference to element i, or none when i is out of range. O(1).
export SmallList[T, N].Get(&self, i: int): ?&T {
    if i < 0 || i >= self.n {
        return none
    }
    return some(SlotRef(SmallBase(self), i))
}

/// A mutable reference to element i, or none when i is out of range. O(1).
export SmallList[T, N].GetMut(mut self, i: int): ?mut T {
    if i < 0 || i >= self.n {
        return none
    }
    return some(SlotMut(SmallBaseMut(self), i))
}

/// Overwrites element i with x. Panics (code 2) unless 0 <= i < Len().
/// T may not be linear (E0701 at the call). O(1).
export SmallList[T, N].Set(mut self, i: int, x: T into self) {
    if i < 0 || i >= self.n {
        raw.Fail(2, "SmallList.Set: index out of range")
    }
    base := SmallBaseMut(self)
    Drop(SlotRead(base, i))
    SlotWrite(base, i, x)
}

/// Inserts x at index i, shifting elements at i and above right. Panics
/// (code 2) unless 0 <= i <= Len(). T may not be linear (E0701 at the call).
/// O(Len()).
export SmallList[T, N].Insert(mut self, i: int, x: T into self): OutOfMemory!void {
    if i < 0 || i > self.n {
        raw.Fail(2, "SmallList.Insert: index out of range")
    }
    if self.n == self.cap {
        if self.n == MaxBytes {
            fail OutOfMemory
        }
        if !SmallEnsure(
            mut self.ptr,
            self.n,
            mut self.cap,
            &self.inline,
            self.alloc,
            self.n + 1,
            false,
        ) {
            fail OutOfMemory
        }
    }
    base := SmallBaseMut(self)
    SlotShift(base, i + 1, i, self.n - i)
    SlotWrite(base, i, x)
    self.n += 1
}

/// Removes and returns element i, shifting later elements left. Panics
/// (code 2) unless 0 <= i < Len(). O(Len()).
export SmallList[T, N].Remove(mut self, i: int): T {
    if i < 0 || i >= self.n {
        raw.Fail(2, "SmallList.Remove: index out of range")
    }
    base := SmallBaseMut(self)
    v := SlotRead(base, i)
    SlotShift(base, i, i + 1, self.n - i - 1)
    self.n -= 1
    return v
}

/// Appends every element of xs, spilling to the arena when needed. T may not
/// be linear (E0701 at the call). Amortized O(xs.Len()).
export SmallList[T, N].Extend(mut self, xs: []T): OutOfMemory!void *xs into self {
    if raw.IsLinear[T]() {
        raw.Fail(8, "SmallList.Extend cannot copy linear elements")
    }
    m := xs.Len()
    if m == 0 {
        return
    }
    if m > MaxBytes - self.n {
        fail OutOfMemory
    }
    need := self.n + m
    if !SmallEnsure(mut self.ptr, self.n, mut self.cap, &self.inline, self.alloc, need, false) {
        fail OutOfMemory
    }
    SlotCopy(SmallBaseMut(self), self.n, raw.Data(xs), 0, m)
    self.n = need
}

/// The number of elements stored. O(1).
export SmallList[T, N].Len(&self): int {
    return self.n
}

/// The current capacity (N while inline, or the spilled capacity). O(1).
export SmallList[T, N].Cap(&self): int {
    return self.cap
}

/// Reports whether the list has spilled its elements out of inline storage.
/// O(1).
export SmallList[T, N].IsSpilled(&self): bool {
    return self.cap > N
}

/// A shared slice view over all elements. O(1); allocates nothing.
export SmallList[T, N].AsSlice(&self): []T from self {
    return core.MemSlice(SmallBase(self), self.n)
}

/// A mutable slice view over all elements. O(1); allocates nothing.
export SmallList[T, N].AsMutSlice(mut self): mut []T from self {
    return core.MemSliceMut(SmallBaseMut(self), self.n)
}

/// A shared iterator over the elements in index order. O(1); allocates nothing.
export SmallList[T, N].Iter(&self): SmallListIter[T] from self {
    return SmallListIter[T](xs: self.AsSlice(), i: 0)
}

/// A mutable iterator over the elements in index order, yielding each
/// element once as `mut T`. O(1); allocates nothing.
export SmallList[T, N].IterMut(mut self): SliceIterMut[T] from self {
    return self.AsMutSlice().IterMut()
}

/// Removes all elements while keeping current storage (inline or spilled).
/// O(Len()).
export SmallList[T, N].Clear(mut self) {
    base := SmallBaseMut(self)
    for i in 0..self.n {
        Drop(SlotRead(base, i))
    }
    self.n = 0
}

/// An empty HeapSmallList with inline capacity N that spills into a. Growth or
/// Free with another allocator panics (code 12). O(1); allocates nothing until
/// growth passes N.
export HeapSmallList[T, N].New(a: &Alloc): HeapSmallList[T, N] {
    return HeapSmallList[T, N](
        ptr: Dangling[T](),
        n: 0,
        cap: N,
        owner: raw.Of(a),
        inline: InlineBuf[T, N].Empty,
        marker: [],
    )
}

/// Appends x to the end, spilling or growing from a (code 12 if not owner)
/// and freeing any outgrown heap buffer immediately. Amortized O(1).
export HeapSmallList[T, N].Push(mut self, a: &Alloc, x: T into self): OutOfMemory!void {
    if self.n == self.cap {
        OwnerCheck(a, self.owner, "HeapSmallList.Push")
        if self.n == MaxBytes {
            fail OutOfMemory
        }
        if !SmallEnsure(mut self.ptr, self.n, mut self.cap, &self.inline, a, self.n + 1, true) {
            fail OutOfMemory
        }
    }
    SlotWrite(HeapSmallBaseMut(self), self.n, x)
    self.n += 1
}

/// Removes and returns the last element, or none when empty. O(1).
export HeapSmallList[T, N].Pop(mut self): ?T {
    if self.n == 0 {
        return none
    }
    self.n -= 1
    return some(SlotRead(HeapSmallBaseMut(self), self.n))
}

/// A shared reference to element i, or none when i is out of range. O(1).
export HeapSmallList[T, N].Get(&self, i: int): ?&T {
    if i < 0 || i >= self.n {
        return none
    }
    return some(SlotRef(HeapSmallBase(self), i))
}

/// A mutable reference to element i, or none when i is out of range. O(1).
export HeapSmallList[T, N].GetMut(mut self, i: int): ?mut T {
    if i < 0 || i >= self.n {
        return none
    }
    return some(SlotMut(HeapSmallBaseMut(self), i))
}

/// Overwrites element i with x, dropping the prior value. Panics (code 2)
/// unless 0 <= i < Len(). E0701 when T is linear; use Replace instead. O(1).
export HeapSmallList[T, N].Set(mut self, i: int, x: T into self) {
    if i < 0 || i >= self.n {
        raw.Fail(2, "HeapSmallList.Set: index out of range")
    }
    if raw.IsLinear[T]() {
        raw.Fail(11, "HeapSmallList.Set would drop a linear element")
    }
    base := HeapSmallBaseMut(self)
    Drop(SlotRead(base, i))
    SlotWrite(base, i, x)
}

/// Replaces element i with x and returns the old value. Panics (code 2) unless
/// 0 <= i < Len(). Works for linear T. O(1).
export HeapSmallList[T, N].Replace(mut self, i: int, x: T into self): T {
    if i < 0 || i >= self.n {
        raw.Fail(2, "HeapSmallList.Replace: index out of range")
    }
    base := HeapSmallBaseMut(self)
    old := SlotRead(base, i)
    SlotWrite(base, i, x)
    return old
}

/// Inserts x at index i, shifting elements at i and above right. Panics
/// (code 2) unless 0 <= i <= Len(), or (code 12) on wrong allocator when
/// growing. O(Len()).
export HeapSmallList[T, N].Insert(mut self, a: &Alloc, i: int, x: T into self): OutOfMemory!void {
    if i < 0 || i > self.n {
        raw.Fail(2, "HeapSmallList.Insert: index out of range")
    }
    if self.n == self.cap {
        OwnerCheck(a, self.owner, "HeapSmallList.Insert")
        if self.n == MaxBytes {
            fail OutOfMemory
        }
        if !SmallEnsure(mut self.ptr, self.n, mut self.cap, &self.inline, a, self.n + 1, true) {
            fail OutOfMemory
        }
    }
    base := HeapSmallBaseMut(self)
    SlotShift(base, i + 1, i, self.n - i)
    SlotWrite(base, i, x)
    self.n += 1
}

/// Removes and returns element i, shifting later elements left. Panics
/// (code 2) unless 0 <= i < Len(). O(Len()).
export HeapSmallList[T, N].Remove(mut self, i: int): T {
    if i < 0 || i >= self.n {
        raw.Fail(2, "HeapSmallList.Remove: index out of range")
    }
    base := HeapSmallBaseMut(self)
    v := SlotRead(base, i)
    SlotShift(base, i, i + 1, self.n - i - 1)
    self.n -= 1
    return v
}

/// Appends every element of xs, spilling or growing from a (code 12 if not
/// owner). Amortized O(xs.Len()).
export HeapSmallList[T, N].Extend(mut self, a: &Alloc, xs: []T): OutOfMemory!void *xs into self {
    if raw.IsLinear[T]() {
        raw.Fail(8, "HeapSmallList.Extend cannot copy linear elements")
    }
    m := xs.Len()
    if m == 0 {
        return
    }
    if m > MaxBytes - self.n {
        fail OutOfMemory
    }
    need := self.n + m
    if need > self.cap {
        OwnerCheck(a, self.owner, "HeapSmallList.Extend")
        if !SmallEnsure(mut self.ptr, self.n, mut self.cap, &self.inline, a, need, true) {
            fail OutOfMemory
        }
    }
    SlotCopy(HeapSmallBaseMut(self), self.n, raw.Data(xs), 0, m)
    self.n = need
}

/// The number of elements stored. O(1).
export HeapSmallList[T, N].Len(&self): int {
    return self.n
}

/// The current capacity (N while inline, or the spilled capacity). O(1).
export HeapSmallList[T, N].Cap(&self): int {
    return self.cap
}

/// Reports whether the list has spilled its elements out of inline storage.
/// O(1).
export HeapSmallList[T, N].IsSpilled(&self): bool {
    return self.cap > N
}

/// A shared slice view over all elements. O(1); allocates nothing.
export HeapSmallList[T, N].AsSlice(&self): []T from self {
    return core.MemSlice(HeapSmallBase(self), self.n)
}

/// A mutable slice view over all elements. O(1); allocates nothing.
export HeapSmallList[T, N].AsMutSlice(mut self): mut []T from self {
    return core.MemSliceMut(HeapSmallBaseMut(self), self.n)
}

/// A shared iterator over the elements in index order. O(1); allocates nothing.
export HeapSmallList[T, N].Iter(&self): SmallListIter[T] from self {
    return SmallListIter[T](xs: self.AsSlice(), i: 0)
}

/// A mutable iterator over the elements in index order, yielding each
/// element once as `mut T`. O(1); allocates nothing.
export HeapSmallList[T, N].IterMut(mut self): SliceIterMut[T] from self {
    return self.AsMutSlice().IterMut()
}

/// Removes all elements while keeping current storage. A list holding linear
/// elements panics (code 11) rather than drop them. O(Len()).
export HeapSmallList[T, N].Clear(mut self) {
    if self.n > 0 && raw.IsLinear[T]() {
        raw.Fail(11, "HeapSmallList.Clear of linear elements")
    }
    base := HeapSmallBaseMut(self)
    for i in 0..self.n {
        Drop(SlotRead(base, i))
    }
    self.n = 0
}

/// Releases every element with a in index order and frees any spilled heap
/// buffer. Panics (code 12) when a is not the owner allocator. E0701 when T
/// is linear and not Free; use FreeEmpty or FreeEach instead. O(1) when T
/// needs no release, else O(Len()).
impl[T, const N: int] Free for HeapSmallList[T, N] {
    Free(self, a: &Alloc) {
        HeapSmallList(ptr, n, cap, owner, inline, marker) := self
        OwnerCheck(a, owner, "HeapSmallList.Free")
        Drop(marker)
        if CollNeedsRelease[T]() {
            base := if cap > N { ptr } else { InlinePtr(&inline) }
            for i in 0..n {
                CollRelease(SlotRead(base, i), a)
            }
        }
        if cap > N {
            FreeSlots(a, ptr, cap)
        }
        Drop(inline)
    }
}

/// Frees any spilled buffer of an empty list with a. Panics (code 12) when a
/// is not the owner allocator, or (code 11) when elements remain. O(1).
export HeapSmallList[T, N].FreeEmpty(self, a: &Alloc) {
    HeapSmallList(ptr, n, cap, owner, inline, marker) := self
    OwnerCheck(a, owner, "HeapSmallList.FreeEmpty")
    Drop(marker)
    if n != 0 {
        raw.Fail(11, "HeapSmallList.FreeEmpty: list is not empty")
    }
    if cap > N {
        FreeSlots(a, ptr, cap)
    }
    Drop(inline)
}

/// Removes every element in index order, passes each to release, and frees any
/// spilled heap buffer with a. Panics (code 12) when a is not the owner
/// allocator. O(Len()).
export HeapSmallList[T, N].FreeEach(self, a: &Alloc, const release: fn(T)) {
    HeapSmallList(ptr, n, cap, owner, inline, marker) := self
    OwnerCheck(a, owner, "HeapSmallList.FreeEach")
    Drop(marker)
    base := if cap > N { ptr } else { InlinePtr(&inline) }
    for i in 0..n {
        release(SlotRead(base, i))
    }
    if cap > N {
        FreeSlots(a, ptr, cap)
    }
    Drop(inline)
}
