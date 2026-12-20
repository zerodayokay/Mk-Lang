// Why: schedulers, Dijkstra and merge steps need the least element fast
// while elements keep arriving.
//
// What: PriorityQueue and HeapPriorityQueue, min-heaps by Ord.Less in an
// arena or on a heap Alloc, with New, Push, Pop, Peek, Len, Clear, Sweep
// (SweepWith on the heap), and Free / FreeEmpty / FreeEach on the heap.
// Equal elements come out in no stated order.
//
// How: an implicit four-ary heap in one array (Johnson 1975, d-heaps;
// LaMarca and Ladner 1996: four children per node fit a cache line and
// halve the depth). Both arena and heap forms share HeapSiftPush and
// HeapSiftPop; HeapPriorityQueue frees outgrown backing buffers immediately
// and supports linear elements.

import std.raw

/// A priority queue in an arena: Pop and Peek give the least element by
/// T's Ord. Push and Pop are O(log n), Peek O(1). Equal elements come out
/// in no stated order. Its storage is freed with the arena, its elements
/// unconsumed, so it holds no linear value: Push of one is E0701.
export view struct PriorityQueue[T: Ord] {
    ptr: *T
    n: int
    cap: int
    alloc: &Alloc
}

/// A priority queue backed by an explicit heap Alloc: Pop and Peek give the
/// least element by T's Ord, and outgrown buffers are freed immediately.
/// Linear: end it with Free, FreeEmpty or FreeEach.
export linear view struct HeapPriorityQueue[T: Ord] {
    ptr: *T
    n: int
    cap: int
    owner: *Alloc
    marker: [0]&T
}

unsafe impl[T: Ord + Send] Send for HeapPriorityQueue[T] {}
unsafe impl[T: Ord + Share] Share for HeapPriorityQueue[T] {}

HeapSiftPush[T: Ord](p: *T, n: int, x: T) {
    var i := n
    for i > 0 {
        up := (i - 1) >> 2
        if !x.Less(SlotRef(p, up)) {
            break
        }
        SlotWrite(p, i, SlotRead(p, up))
        i = up
    }
    SlotWrite(p, i, x)
}

// The least of i's children. The caller has checked that i is a parent.
HeapLeastChild[T: Ord](p: *T, i: int, n: int): int {
    c := 4 *% i +% 1
    var m := c
    if c < n - 3 {
        var b := c + 2
        if SlotRef(p, c + 1).Less(SlotRef(p, c)) {
            m = c + 1
        }
        if SlotRef(p, c + 3).Less(SlotRef(p, c + 2)) {
            b = c + 3
        }
        if SlotRef(p, b).Less(SlotRef(p, m)) {
            m = b
        }
    } else {
        for j in c + 1..n {
            if SlotRef(p, j).Less(SlotRef(p, m)) {
                m = j
            }
        }
    }
    return m
}

HeapSiftPop[T: Ord](p: *T, rem: int): T {
    top := SlotRead(p, 0)
    if rem == 0 {
        return top
    }
    last := SlotRead(p, rem)
    // The hole at i has children 4i+1 to 4i+4; the first is in the heap
    // exactly when 4i + 1 < rem, that is i < (rem + 2) / 4 (no overflow).
    var i := 0
    leaves := (rem + 2) >> 2
    for i < leaves {
        m := HeapLeastChild(p, i, rem)
        SlotWrite(p, i, SlotRead(p, m))
        i = m
    }
    for i > 0 {
        up := (i - 1) >> 2
        if !last.Less(SlotRef(p, up)) {
            break
        }
        SlotWrite(p, i, SlotRead(p, up))
        i = up
    }
    SlotWrite(p, i, last)
    return top
}

// Survivors occupy [0, kept). Each slot from kept to i has already
// given up its value, either to release or to an earlier slot.
HeapSweep[T: Ord](p: *T, n: int, const keep: fn(&T): bool, const release: fn(T)): int {
    var kept := 0
    for i in 0..n {
        if !keep(SlotRef(p, i)) {
            release(SlotRead(p, i))
            continue
        }
        if kept != i {
            SlotWrite(p, kept, SlotRead(p, i))
        }
        kept += 1
    }
    if kept == n || kept < 2 {
        return kept
    }
    // Floyd's bottom-up heap construction. Children are heaps before
    // their parent sinks. The last child, kept - 1, determines the last
    // parent without overflowing even for zero-sized elements.
    parents := 1 + (kept - 2) / 4
    for k in 0..parents {
        var i := parents - 1 - k
        x := SlotRead(p, i)
        for i < parents {
            m := HeapLeastChild(p, i, kept)
            if !SlotRef(p, m).Less(&x) {
                break
            }
            SlotWrite(p, i, SlotRead(p, m))
            i = m
        }
        SlotWrite(p, i, x)
    }
    return kept
}

/// An empty queue in a. O(1); allocates nothing until the first Push.
export PriorityQueue[T].New(a: &Arena): PriorityQueue[T] {
    return PriorityQueue[T](ptr: Dangling[T](), n: 0, cap: 0, alloc: a.Alloc())
}

/// Adds x. Fails with OutOfMemory when the queue is full and the arena
/// cannot grow it; the queue grows before it takes x, so x is consumed
/// only on success. O(log n) compares, amortized; a growth allocates from
/// the arena and leaves the old array to it. T may not be linear (E0701 at
/// the call).
export PriorityQueue[T].Push(mut self, x: T into self): OutOfMemory!void {
    if self.n == self.cap {
        c := NextCap(self.cap, self.n + 1)
        q := GrowSlots(self.alloc, self.ptr, self.n, self.cap, c, false)
        if raw.IsNull(q) {
            fail OutOfMemory
        }
        self.ptr = q
        self.cap = c
    }
    HeapSiftPush(self.ptr, self.n, x)
    self.n += 1
}

/// The least element, removed; none when empty. O(log n) compares and
/// moves; allocates nothing.
export PriorityQueue[T].Pop(mut self): ?T {
    if self.n == 0 {
        return none
    }
    self.n -= 1
    return some(HeapSiftPop(self.ptr, self.n))
}

/// The least element, left in place; none when empty. O(1).
export PriorityQueue[T].Peek(&self): ?&T {
    if self.n == 0 {
        return none
    }
    return some(SlotRef(self.ptr, 0))
}

/// The number of elements. O(1).
export PriorityQueue[T].Len(&self): int {
    return self.n
}

/// Removes the elements keep rejects and returns how many it removed.
/// Calls keep once per element in heap array order. O(Len()) comparisons
/// and moves. Keeps the buffer and allocates nothing.
export PriorityQueue[T].Sweep(mut self, const keep: fn(&T): bool): int {
    n := self.n
    self.n = HeapSweep(self.ptr, n, keep, fn(x: T) { Drop(x) })
    return n - self.n
}

/// Removes all elements while keeping the buffer. O(Len()).
export PriorityQueue[T].Clear(mut self) {
    for i in 0..self.n {
        Drop(SlotRead(self.ptr, i))
    }
    self.n = 0
}

/// An empty queue on a. Panics (code 12) on growth or Free with a different
/// allocator. O(1); allocates nothing until the first Push.
export HeapPriorityQueue[T].New(a: &Alloc): HeapPriorityQueue[T] {
    return HeapPriorityQueue[T](ptr: Dangling[T](), n: 0, cap: 0, owner: raw.Of(a), marker: [])
}

/// Adds x, growing from a (code 12 if not owner) and freeing any outgrown
/// buffer immediately. Fails with OutOfMemory without consuming x on
/// allocation failure. Amortized O(log n) compares.
export HeapPriorityQueue[T].Push(mut self, a: &Alloc, x: T into self): OutOfMemory!void {
    if self.n == self.cap {
        OwnerCheck(a, self.owner, "HeapPriorityQueue.Push")
        c := NextCap(self.cap, self.n + 1)
        q := GrowSlots(a, self.ptr, self.n, self.cap, c, true)
        if raw.IsNull(q) {
            fail OutOfMemory
        }
        self.ptr = q
        self.cap = c
    }
    HeapSiftPush(self.ptr, self.n, x)
    self.n += 1
}

/// The least element, removed; none when empty. Works for linear T. O(log n)
/// compares and moves; allocates nothing.
export HeapPriorityQueue[T].Pop(mut self): ?T {
    if self.n == 0 {
        return none
    }
    self.n -= 1
    return some(HeapSiftPop(self.ptr, self.n))
}

/// The least element, left in place; none when empty. O(1).
export HeapPriorityQueue[T].Peek(&self): ?&T {
    if self.n == 0 {
        return none
    }
    return some(SlotRef(self.ptr, 0))
}

/// The number of elements. O(1).
export HeapPriorityQueue[T].Len(&self): int {
    return self.n
}

/// Removes the elements keep rejects and returns how many it removed.
/// Calls keep once per element in heap array order and immediately gives
/// each rejected value to release, including linear values. O(Len())
/// comparisons and moves. Keeps the buffer and allocates nothing.
export HeapPriorityQueue[T].SweepWith(
    mut self,
    const keep: fn(&T): bool,
    const release: fn(T),
): int {
    n := self.n
    self.n = HeapSweep(self.ptr, n, keep, release)
    return n - self.n
}

/// Removes all elements while keeping the buffer. A queue holding linear
/// elements panics (code 11) rather than drop them. O(Len()).
export HeapPriorityQueue[T].Clear(mut self) {
    if self.n > 0 && raw.IsLinear[T]() {
        raw.Fail(11, "HeapPriorityQueue.Clear of linear elements")
    }
    for i in 0..self.n {
        Drop(SlotRead(self.ptr, i))
    }
    self.n = 0
}

/// Releases every element with a and frees the buffer. Panics (code 12) when
/// a is not the owner allocator. E0701 when T is linear and not Free; use
/// FreeEmpty or FreeEach instead. O(1) when T needs no release, else O(Len()).
impl[T: Ord] Free for HeapPriorityQueue[T] {
    Free(self, a: &Alloc) {
        HeapPriorityQueue(ptr, n, cap, owner, marker) := self
        OwnerCheck(a, owner, "HeapPriorityQueue.Free")
        Drop(marker)
        if CollNeedsRelease[T]() {
            for i in 0..n {
                CollRelease(SlotRead(ptr, i), a)
            }
        }
        FreeSlots(a, ptr, cap)
    }
}

/// Frees the buffer of an empty queue with a. Panics (code 12) when a is not
/// the owner allocator, or (code 11) when elements remain. O(1).
export HeapPriorityQueue[T].FreeEmpty(self, a: &Alloc) {
    HeapPriorityQueue(ptr, n, cap, owner, marker) := self
    OwnerCheck(a, owner, "HeapPriorityQueue.FreeEmpty")
    Drop(marker)
    if n != 0 {
        raw.Fail(11, "HeapPriorityQueue.FreeEmpty: queue is not empty")
    }
    FreeSlots(a, ptr, cap)
}

/// Removes every element in heap array order, passes each to release, and
/// frees the buffer with a. Panics (code 12) when a is not the owner
/// allocator. O(Len()).
export HeapPriorityQueue[T].FreeEach(self, a: &Alloc, const release: fn(T)) {
    HeapPriorityQueue(ptr, n, cap, owner, marker) := self
    OwnerCheck(a, owner, "HeapPriorityQueue.FreeEach")
    Drop(marker)
    for i in 0..n {
        release(SlotRead(ptr, i))
    }
    FreeSlots(a, ptr, cap)
}
