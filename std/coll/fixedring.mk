// Why: a queue in a device handler must refuse excess input, while a
// history keeps the newest events. Both need a fixed amount of storage.
//
// What: FixedRing, with TryPush, Overwrite, PopFront, Len, Get, AsSlices
// and Clear.
//
// How: n live elements start at head in an initialized inline array.
// Only the indices change on removal. Plain elements let the caller copy
// the whole ring for a snapshot without sharing the slots.

/// A FIFO with N inline slots, including when N is zero. TryPush rejects
/// excess input and Overwrite evicts the oldest value. T must be Plain.
/// Copying the ring copies all N slots, including inactive ones.
export struct FixedRing[T: Plain, const N: int] {
    slots: [N]T
    head: int
    n: int
}

/// An empty ring using a copy of slots. The initial values never appear
/// in the queue. O(N) to copy them, no allocation.
export FixedRing[T, N].New(slots: [N]T): FixedRing[T, N] {
    return FixedRing[T, N](slots, head: 0, n: 0)
}

/// The number of live values, from 0 to N. O(1), no allocation.
export FixedRing[T, N].Len(&self): int {
    return self.n
}

// Requires 0 <= i < N. Subtract before adding so even a large head and
// index cannot overflow, and no power-of-two capacity is needed.
FixedRing[T, N].Slot(&self, i: int): int {
    tail := N - self.head
    return if i < tail { self.head + i } else { i - tail }
}

// Called only with a live front slot, so N is positive.
FixedRing[T, N].Advance(mut self) {
    self.head += 1
    if self.head == N {
        self.head = 0
    }
}

/// Appends x and returns none. When full, including at capacity zero,
/// returns some(x) and leaves the queue unchanged. O(1), no allocation.
export FixedRing[T, N].TryPush(mut self, x: T into self): ?T from x {
    if self.n == N {
        return some(x)
    }
    i := self.Slot(self.n)
    self.slots[i] = x
    self.n += 1
    return none
}

/// Appends x, returning the displaced front value if full or none if
/// there was room. At capacity zero returns some(x) and stays empty.
/// O(1), no allocation.
export FixedRing[T, N].Overwrite(mut self, x: T into self): ?T {
    if self.n < N || N == 0 {
        return self.TryPush(x)
    }
    old := Replace(mut self.slots[self.head], x)
    self.Advance()
    return some(old)
}

/// Removes and returns the oldest value, or none when empty. The slot
/// keeps its bytes until reused. O(1), no allocation.
export FixedRing[T, N].PopFront(mut self): ?T {
    if self.n == 0 {
        return none
    }
    x := self.slots[self.head]
    self.Advance()
    self.n -= 1
    return some(x)
}

/// Borrows value i from the front, or none unless 0 <= i < Len().
/// Finish using the reference before mutation. O(1), no allocation.
export FixedRing[T, N].Get(&self, i: int): ?&T from self {
    if i < 0 || i >= self.n {
        return none
    }
    return some(&self.slots[self.Slot(i)])
}

/// Borrows the values in FIFO order, front then back. The back slice
/// is empty unless the ring wraps. Finish using both slices before
/// mutation. O(1), no allocation.
export FixedRing[T, N].AsSlices(&self): (front: []T, back: []T) from self {
    tail := N - self.head
    first := if self.n < tail { self.n } else { tail }
    return (front: self.slots[self.head..self.head + first], back: self.slots[..self.n - first])
}

/// Empties the ring without erasing the slots. O(1), no allocation.
export FixedRing[T, N].Clear(mut self) {
    self.head = 0
    self.n = 0
}
