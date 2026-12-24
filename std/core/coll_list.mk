// Why: most growable arrays live and die with an arena; such a list needs no
// free and no allocator check, only fast appends.
//
// What: List[T] with New, Push, Pop, Len, Clear, Truncate, Resize, Extend,
// Insert, Remove and Done, plus its Slice and Format impls. Its capacity
// calls are coll_capacity.mk's.
//
// How: growth is max(4, 2·cap, needed). When the buffer is the arena's last
// block it grows in place; otherwise a new buffer is taken and the old one is
// abandoned to the arena. Growth comes before any move, so on OutOfMemory the
// caller still owns its value. The raw slot operations are mem_slots.mk's.

import std.raw

/// A growable array in an arena. A growth makes the capacity the largest of
/// 4, twice the old capacity and what is needed. It grows in place when the
/// buffer is the arena's last block; otherwise it takes a new buffer and
/// leaves the old one to the arena. The arena frees the elements unconsumed,
/// so a List holds no linear value: Push and Insert of one are E0701. A
/// HeapList holds one.
export view struct List[T] {
    ptr: *T
    n: int
    cap: int
    alloc: &Alloc
}

impl[T] Slice[T] for List[T] {
    // ptr holds n initialized elements, alive while self is.
    Items(&self): []T {
        return SlotView(self.ptr, self.n)
    }

    ItemsMut(mut self): mut []T {
        return SlotViewMut(self.ptr, self.n)
    }
}

// Prints [a, b, c] ([] when empty) through FmtElems (core_impls.mk).
impl[T: Format] Format for List[T] {
    Format(&self, w: mut Writer): WriteError!void {
        try FmtElems(w, self.Items())
    }
}

/// An empty list in a. O(1); allocates nothing until the first Push. While
/// the capacity is 0, its slices (from Items or Done) still have a non-null
/// data pointer.
export List[T].New(a: &Arena): List[T] {
    return List[T](ptr: Dangling[T](), n: 0, cap: 0, alloc: a.Alloc())
}

/// Appends x. OutOfMemory when the arena cannot grow the buffer, and then the
/// caller still owns x. T may not be linear (E0701 at the call, which names
/// HeapList). x may be a copy of an element, as in xs.Push(xs[0]): the element
/// is read before the list is borrowed. A reference into the list may not be
/// used after a Push (E0501), since growth can move the elements.
/// Amortized O(1); growth allocates from the arena.
export List[T].Push(mut self, x: T into self): OutOfMemory!void {
    if self.n == self.cap {
        try self.Grow(self.n + 1)
    }
    SlotWrite(self.ptr, self.n, x) // n < cap: an empty slot
    self.n += 1
}

/// Removes and returns the last element, or none when the list is empty. O(1);
/// allocates nothing.
export List[T].Pop(mut self): ?T {
    if self.n == 0 {
        return none
    }
    self.n -= 1
    return some(SlotRead(self.ptr, self.n)) // slot n held an element
}

/// The number of elements. O(1).
export List[T].Len(&self): int {
    return self.n
}

/// Empties the list and keeps its capacity. O(1). A list holds no linear
/// element, since Push and Insert refuse one; were it to hold one, Clear
/// would panic (code 8) rather than drop it.
export List[T].Clear(mut self) {
    if self.n > 0 && raw.IsLinear[T]() {
        raw.Fail(8, "List.Clear would drop a linear value")
    }
    self.n = 0
}

/// Keeps the first n elements and drops the rest, keeping the capacity; n at
/// or above Len() changes nothing. Panics (code 2) when n < 0. O(1);
/// allocates nothing. A list holds no linear element, since Push and Insert
/// refuse one; were it to hold one, a Truncate that would drop it would
/// panic (code 8), as Clear would.
export List[T].Truncate(mut self, n: int) {
    if n < 0 {
        raw.Fail(2, "List.Truncate: negative length")
    }
    if n >= self.n {
        return
    }
    if raw.IsLinear[T]() {
        raw.Fail(8, "List.Truncate would drop a linear value")
    }
    self.n = n
}

/// Makes the length n: keeps the first n elements and appends copies of x
/// up to n, growing at most once. The elements are copies, so T must be
/// plain: a call with any other T is E0701. The call stores x once, so a
/// body generic in T can fill a list with one value; there a second Push of
/// the same value is E0604, since it would store it through the copies
/// already in the list.
/// Panics (code 2) when n < 0. OutOfMemory when the buffer cannot grow, and
/// then the list is unchanged. O(n - Len()) for n above Len(), else O(1),
/// plus a copy of Len() elements when the buffer grows; growth allocates
/// from the arena.
export List[T].Resize(mut self, n: int, x: T into self): OutOfMemory!void {
    if n < 0 {
        raw.Fail(2, "List.Resize: negative length")
    }
    if n > self.n {
        if n > self.cap {
            try self.Grow(n)
        }
        for i in self.n..n {
            SlotWrite(self.ptr, i, x) // i < n <= cap: an empty slot
        }
    }
    self.n = n // T is plain: dropping the tail drops nothing
}

/// Appends a copy of each element of xs, in order: one growth to fit them
/// all, then one Slice.CopyFrom of xs into the new slots, so each element is
/// written once. The elements are copied, not moved, so T must be plain: a
/// call with any other T is E0701. The list takes the loans the elements
/// hold, not a loan on xs, so xs may be a view of a buffer the caller keeps
/// using. OutOfMemory when the buffer cannot grow, and then the list is
/// unchanged. O(xs.Len()), plus a copy of Len() elements when the buffer
/// grows into a new one; growth allocates from the arena.
export List[T].Extend(mut self, xs: []T): OutOfMemory!void *xs into self {
    k := xs.Len()
    if k == 0 {
        return
    }
    if k > self.cap - self.n {
        try self.Grow(self.n + k)
    }
    // ptr has room for n + k elements; the last k are written, not read.
    // One CopyFrom (one memmove), not an element loop, which LLVM leaves a
    // copy per element (HeapList.Extend says why). The range and CopyFrom's
    // length compare cannot fail: n + k is at most cap, and the one sum
    // that can overflow, Grow's argument, is checked first.
    d := SlotViewMut(self.ptr, self.n + k)
    (mut d[self.n..self.n + k]).CopyFrom(xs)
    self.n += k
}

/// Inserts x before element i (i == Len() appends). Panics (code 2) unless
/// 0 <= i <= Len(), before any growth. OutOfMemory when the buffer cannot
/// grow, and then the caller still owns x. T may not be linear (E0701 at the
/// call, as for Push). O(Len() - i); growth allocates from the arena.
export List[T].Insert(mut self, i: int, x: T into self): OutOfMemory!void {
    if i < 0 || i > self.n {
        raw.Fail(2, "List.Insert: index out of range")
    }
    if self.n == self.cap {
        try self.Grow(self.n + 1)
    }
    SlotShift(self.ptr, i + 1, i, self.n - i) // n < cap: room for the tail
    SlotWrite(self.ptr, i, x)
    self.n += 1
}

/// Removes and returns element i, keeping the order of the rest. Panics
/// (code 2) unless 0 <= i < Len(). O(Len() - i); allocates nothing.
export List[T].Remove(mut self, i: int): T {
    if i < 0 || i >= self.n {
        raw.Fail(2, "List.Remove: index out of range")
    }
    x := SlotRead(self.ptr, i)
    SlotShift(self.ptr, i, i + 1, self.n - i - 1)
    self.n -= 1
    return x
}

/// Ends the list and returns its elements as a slice in the list's arena,
/// valid as long as the arena. O(1); allocates nothing.
export List[T].Done(self): mut []T {
    return SlotViewMut(self.ptr, self.n)
}

// Grow makes room for at least need elements: in place when the arena's
// last block is this buffer, else a new buffer, the old one abandoned.
List[T].Grow(mut self, need: int): OutOfMemory!void {
    c := NextCap(self.cap, need)
    p := GrowSlots(self.alloc, self.ptr, self.n, self.cap, c, false)
    if raw.IsNull(p) {
        fail OutOfMemory
    }
    self.ptr = p
    self.cap = c
}
