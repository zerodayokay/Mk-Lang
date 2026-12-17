// Why: queues, work lists and sliding windows need cheap pushes and pops at
// both ends, which List gives only at the back.
//
// What: Deque (in an arena) and HeapDeque (linear, on an allocator), each
// with Push, Pop, PushFront, PopFront, Len and Get, and the capacity calls
// WithCapacity, Cap, Reserve and ShrinkToFit; HeapDeque adds Free,
// FreeEmpty and FreeEach.
//
// How: a ring buffer of power-of-two capacity (Rust's VecDeque; Knuth TAOCP
// 2.2.2); value i sits at slot (head + i) & (cap - 1). A push or pop is
// O(1); a push that finds the ring full doubles it first, moving the shorter
// wrapped run when the buffer grows in place, and Reserve grows to a larger
// power of two the same way. ShrinkToFit first moves the values to the
// start of the buffer (a rotation, for a wrapped ring), in O(n). HeapDeque
// records its allocator, as HeapList. Push and Pop work at the back, as on
// List; PushFront and PopFront at the front.

import std.core
import std.raw

// Ring is the buffer both deques share: cap is 0 or a power of two, and
// the n values sit at slots (head + i) & (cap - 1) for i in 0..n.
struct Ring[T] {
    ptr: *T
    head: int
    n: int
    cap: int
}

/// A double-ended queue in an arena: push and pop at either end, and
/// index from the front, each O(1) (a push amortized). Its storage lives
/// in the arena and is freed with it, its elements unconsumed, so it holds
/// no linear value: Push and PushFront of one are E0701. A HeapDeque holds
/// one.
export view struct Deque[T] {
    r: Ring[T]
    alloc: &Alloc
}

/// A double-ended queue on an allocator, with the operations of Deque
/// except GetMut.
/// It is linear: give it back with Free, FreeEmpty or FreeEach. It is
/// Send and Share when T is.
export linear view struct HeapDeque[T] {
    r: Ring[T]
    owner: *Alloc
    marker: [0]&T
}

// Send and Share if the elements are, as HeapList.
unsafe impl[T: Send] Send for HeapDeque[T] {}
unsafe impl[T: Share] Share for HeapDeque[T] {}

EmptyRing[T](): Ring[T] {
    return Ring[T](ptr: Dangling[T](), head: 0, n: 0, cap: 0)
}

// RingSlot is the slot of the i-th value; 0 <= i < cap.
RingSlot[T](r: &Ring[T], i: int): int {
    return (r.head + i) & (r.cap - 1)
}

// ZeroSizeCap is the capacity a ring of a zero-size T takes at its first
// growth: it needs no memory, and no program pushes 2^62 values.
const ZeroSizeCap: int = 0x4000000000000000

// RingGrow doubles the ring (4 slots at first). In place when a can resize
// the buffer: then a wrapped ring moves the shorter of its two runs, the
// head run to the top of the new buffer or the tail run to just above the
// old top (Rust's VecDeque::handle_capacity_increase), so the runs never
// overlap. Else a new buffer gets the two runs in order at its start, and
// the old one is freed when free is set or left to the arena. False when
// a is out of memory or the capacity cannot double; nothing changed then.
RingGrow[T](r: mut Ring[T], a: &Alloc, free: bool): bool {
    old := r.cap
    if SizeOf[T]() == 0 {
        if old != 0 {
            return false
        }
        r.cap = ZeroSizeCap
        return true
    }
    if old > MaxBytes / 2 {
        return false
    }
    return RingGrowTo(r, a, free, if old > 0 { old * 2 } else { 4 })
}

// RingGrowTo moves the ring to capacity c, a power of two above cap and so
// at least twice it, as RingGrow describes: in place, the tail run lands at
// or above the old top and the head run at or above it too, so neither move
// overlaps its source. T is not zero-size.
RingGrowTo[T](r: mut Ring[T], a: &Alloc, free: bool, c: int): bool {
    old := r.cap
    if old > 0 && ResizeSlots(a, r.ptr, old, c) {
        tail := r.head + r.n - old
        if tail > 0 {
            top := old - r.head
            if tail <= top {
                SlotCopy(r.ptr, old, r.ptr, 0, tail)
            } else {
                SlotCopy(r.ptr, c - top, r.ptr, r.head, top)
                r.head = c - top
            }
        }
        r.cap = c
        return true
    }
    p := AllocSlots[T](a, c)
    if raw.IsNull(p) {
        return false
    }
    first := if old - r.head < r.n { old - r.head } else { r.n }
    SlotCopy(p, 0, r.ptr, r.head, first)
    SlotCopy(p, first, r.ptr, 0, r.n - first)
    if free {
        FreeSlots(a, r.ptr, old)
    }
    r.ptr = p
    r.head = 0
    r.cap = c
    return true
}

// RingFitCap is the smallest power of two at or above n, for n >= 1; -1
// when an int holds none.
RingFitCap(n: int): int {
    var c := 1
    for c < n {
        if c > MaxBytes / 2 {
            return -1
        }
        c *= 2
    }
    return c
}

// RingReserve makes room for n more values: nothing when cap - len already
// holds them, else RingGrowTo the smallest power of two that holds len + n
// (a zero-size T takes ZeroSizeCap). False when a is out of memory or no
// capacity holds that many; nothing changed then.
RingReserve[T](r: mut Ring[T], a: &Alloc, free: bool, n: int): bool {
    if n <= r.cap - r.n {
        return true
    }
    if n > MaxBytes - r.n {
        return false
    }
    need := r.n + n
    if SizeOf[T]() == 0 {
        if need > ZeroSizeCap {
            return false
        }
        r.cap = ZeroSizeCap
        return true
    }
    c := RingFitCap(need)
    if c < 0 {
        return false
    }
    return RingGrowTo(r, a, free, c)
}

// RingShrinks is whether RingShrink changes the buffer: a T with a size,
// and a fitted capacity (0 when empty) below cap.
RingShrinks[T](r: &Ring[T]): bool {
    if SizeOf[T]() == 0 || r.cap == 0 {
        return false
    }
    return r.n == 0 || RingFitCap(r.n) < r.cap
}

// RingReverse reverses the n values from slot i, all initialized.
RingReverse[T](p: *T, i: int, n: int) {
    var lo := i
    var hi := i + n - 1
    for lo < hi {
        x := SlotRead(p, lo)
        SlotWrite(p, lo, SlotRead(p, hi))
        SlotWrite(p, hi, x)
        lo += 1
        hi -= 1
    }
}

// RingLinearize moves the values to slots 0..n in order, in place, and
// sets head to 0. A wrapped ring first moves its head run down to just
// above the tail run, so slots 0..n hold the tail run then the head run,
// and then rotates them with three reversals (Bentley, Programming Pearls
// 2.3). O(n); allocates nothing.
RingLinearize[T](r: mut Ring[T]) {
    if r.head + r.n <= r.cap {
        SlotShift(r.ptr, 0, r.head, r.n)
    } else {
        top := r.cap - r.head
        tail := r.n - top
        SlotShift(r.ptr, tail, r.head, top)
        RingReverse(r.ptr, 0, tail)
        RingReverse(r.ptr, tail, top)
        RingReverse(r.ptr, 0, r.n)
    }
    r.head = 0
}

// RingShrink brings the ring to the smallest power of two that holds its
// values, or to no buffer when it is empty, when RingShrinks: the values
// move to slots 0..n, then the buffer shrinks in place when a can resize
// it; else, when free is set (a heap deque), the values move to a new
// buffer and the old one is freed. An arena deque (free unset) shrinks in
// place only, since a new buffer would leave the old one in the arena
// anyway. When a cannot help the ring keeps its buffer, with its values at
// slots 0..n.
RingShrink[T](r: mut Ring[T], a: &Alloc, free: bool) {
    if !RingShrinks(&*r) {
        return
    }
    if r.n == 0 {
        if free {
            FreeSlots(a, r.ptr, r.cap)
        } else if !ResizeSlots(a, r.ptr, r.cap, 0) {
            return
        }
        r.ptr = Dangling[T]()
        r.head = 0
        r.cap = 0
        return
    }
    c := RingFitCap(r.n)
    RingLinearize(r)
    if ResizeSlots(a, r.ptr, r.cap, c) {
        r.cap = c
        return
    }
    if !free {
        return
    }
    p := AllocSlots[T](a, c)
    if raw.IsNull(p) {
        return
    }
    SlotCopy(p, 0, r.ptr, 0, r.n)
    FreeSlots(a, r.ptr, r.cap)
    r.ptr = p
    r.cap = c
}

// RingPush and RingPushFront store x; the ring has room (n < cap).
RingPush[T](r: mut Ring[T], x: T) {
    SlotWrite(r.ptr, (r.head + r.n) & (r.cap - 1), x)
    r.n += 1
}

RingPushFront[T](r: mut Ring[T], x: T) {
    r.head = (r.head + r.cap - 1) & (r.cap - 1)
    SlotWrite(r.ptr, r.head, x)
    r.n += 1
}

RingPopFront[T](r: mut Ring[T]): ?T {
    if r.n == 0 {
        return none
    }
    x := SlotRead(r.ptr, r.head)
    r.head = (r.head + 1) & (r.cap - 1)
    r.n -= 1
    return some(x)
}

RingPop[T](r: mut Ring[T]): ?T {
    if r.n == 0 {
        return none
    }
    r.n -= 1
    return some(SlotRead(r.ptr, (r.head + r.n) & (r.cap - 1)))
}

RingGet[T](r: &Ring[T], i: int): ?&T {
    if i < 0 || i >= r.n {
        return none
    }
    return some(SlotRef(r.ptr, RingSlot(r, i)))
}

/// An empty Deque in a. O(1); allocates nothing until the first push.
export Deque[T].New(a: &Arena): Deque[T] {
    return Deque[T](r: EmptyRing[T](), alloc: a.Alloc())
}

/// Appends x at the back. Fails with OutOfMemory when the deque is full
/// and the arena cannot double its capacity; the deque grows before it
/// takes x, so x is consumed only on success. Amortized O(1); a growth
/// allocates twice the capacity from the arena and leaves the old buffer
/// to it. T may not be linear (E0701 at the call, which names HeapDeque).
export Deque[T].Push(mut self, x: T into self): OutOfMemory!void {
    if self.r.n == self.r.cap {
        if !RingGrow(mut self.r, self.alloc, false) {
            fail OutOfMemory
        }
    }
    RingPush(mut self.r, x)
}

/// Prepends x at the front, as Push; T may not be linear (E0701 at the
/// call, which names HeapDeque). Amortized O(1).
export Deque[T].PushFront(mut self, x: T into self): OutOfMemory!void {
    if self.r.n == self.r.cap {
        if !RingGrow(mut self.r, self.alloc, false) {
            fail OutOfMemory
        }
    }
    RingPushFront(mut self.r, x)
}

/// The front value, removed; none when empty. O(1).
export Deque[T].PopFront(mut self): ?T {
    return RingPopFront(mut self.r)
}

/// The back value, removed; none when empty. O(1).
export Deque[T].Pop(mut self): ?T {
    return RingPop(mut self.r)
}

/// The number of values. O(1).
export Deque[T].Len(&self): int {
    return self.r.n
}

/// The i-th value from the front; none unless 0 <= i < Len(). O(1).
export Deque[T].Get(&self, i: int): ?&T {
    return RingGet(&self.r, i)
}

/// The i-th value from the front, writable; none unless 0 <= i < Len().
/// It never panics, as Slice.GetMut. O(1).
export Deque[T].GetMut(mut self, i: int): ?mut T {
    if i < 0 || i >= self.r.n {
        return none
    }
    return some(SlotMut(self.r.ptr, RingSlot(&self.r, i)))
}

/// A shared iterator over the elements of a Deque or HeapDeque from front
/// to back; made by Iter.
export view struct DequeIter[T] {
    ring: &Ring[T]
    i: int
}

/// The next element reference from front to back, or none after the last.
/// O(1); allocates nothing.
export DequeIter[T].Next(mut self): ?&T from self.ring {
    if self.i >= self.ring.n {
        return none
    }
    v := SlotRef(self.ring.ptr, RingSlot(self.ring, self.i))
    self.i += 1
    return some(v)
}

/// A mutable iterator over the elements of a Deque or HeapDeque from front
/// to back, yielding each element once as `mut T`; made by IterMut.
export view struct DequeIterMut[T] {
    ptr: *T
    pos: int
    cap: int
    left: int
    marker: [0]mut T
}

/// The next element as `mut T` from front to back, or none after the last.
/// O(1); allocates nothing.
export DequeIterMut[T].Next(mut self): ?mut T from self.ptr {
    if self.left == 0 {
        return none
    }
    idx := self.pos
    var nxt := idx + 1
    if nxt == self.cap {
        nxt = 0
    }
    self.pos = nxt
    self.left -= 1
    return some(SlotMut(self.ptr, idx))
}

RingAsSlices[T](r: &Ring[T]): (front: []T, back: []T) from r {
    if r.n == 0 {
        e := core.MemSlice(Dangling[T](), 0)
        return (front: e, back: e)
    }
    tail := r.cap - r.head
    if r.n <= tail {
        return (
            front: core.MemSlice(raw.Of(SlotRef(r.ptr, r.head)), r.n),
            back: core.MemSlice(Dangling[T](), 0),
        )
    }
    return (
        front: core.MemSlice(raw.Of(SlotRef(r.ptr, r.head)), tail),
        back: core.MemSlice(r.ptr, r.n - tail),
    )
}

/// Iterates the elements from front to back. O(1); allocates nothing.
export Deque[T].Iter(&self): DequeIter[T] from self {
    return DequeIter[T](ring: &self.r, i: 0)
}

/// Iterates the elements from front to back with mutable references, yielding
/// each element once as `mut T`. O(1); allocates nothing.
export Deque[T].IterMut(mut self): DequeIterMut[T] from self {
    return DequeIterMut[T](
        ptr: self.r.ptr,
        pos: self.r.head,
        cap: self.r.cap,
        left: self.r.n,
        marker: [],
    )
}

/// Views the deque's elements as one or two contiguous slices from front to
/// back (second slice is empty unless the ring wraps). O(1); allocates
/// nothing.
export Deque[T].AsSlices(&self): (front: []T, back: []T) from self {
    return RingAsSlices(&self.r)
}

/// Empties the deque while keeping its buffer for reuse. O(Len()).
export Deque[T].Clear(mut self) {
    for i in 0..self.r.n {
        Drop(SlotRead(self.r.ptr, RingSlot(&self.r, i)))
    }
    self.r.head = 0
    self.r.n = 0
}

/// An empty Deque in a with room for n values, so n pushes at either end
/// take no growth: its capacity is the smallest power of two at or above n
/// (0 for n = 0). Panics (code 2) when n < 0. OutOfMemory when the arena
/// cannot give the buffer. O(1); allocates the buffer from a when n > 0.
export Deque[T].WithCapacity(a: &Arena, n: int): OutOfMemory!Deque[T] {
    if n < 0 {
        raw.Fail(2, "Deque.WithCapacity: negative count")
    }
    var d := Deque[T].New(a)
    if !RingReserve(mut d.r, d.alloc, false, n) {
        fail OutOfMemory
    }
    return d
}

/// The number of values the ring holds before a push must grow it, a power
/// of two or 0. O(1).
export Deque[T].Cap(&self): int {
    return self.r.cap
}

/// Makes room for n more values, so the next n pushes at either end take no
/// growth: afterwards Cap() >= Len() + n. When the room is missing the ring
/// grows to the smallest power of two that holds Len() + n, in place when
/// its buffer is the arena's last block, else into a new buffer that leaves
/// the old one to the arena. Panics (code 2) when n < 0. OutOfMemory when
/// the arena cannot grow the ring, or no int counts that many values, and
/// then the deque is unchanged. O(1) when the room is there, else a copy of
/// at most Len() values.
export Deque[T].Reserve(mut self, n: int): OutOfMemory!void {
    if n < 0 {
        raw.Fail(2, "Deque.Reserve: negative count")
    }
    if !RingReserve(mut self.r, self.alloc, false, n) {
        fail OutOfMemory
    }
}

/// Gives the spare capacity back to the arena when the buffer is its last
/// block: the values move to the start of the buffer, in order, and it
/// shrinks to the smallest power of two that holds them (no buffer when the
/// deque is empty). Otherwise the arena could not reuse the bytes, and the
/// deque keeps its capacity. O(Len()); allocates nothing.
export Deque[T].ShrinkToFit(mut self) {
    RingShrink(mut self.r, self.alloc, false)
}

/// An empty HeapDeque on a. O(1); allocates nothing until the first push.
export HeapDeque[T].New(a: &Alloc): HeapDeque[T] {
    return HeapDeque[T](r: EmptyRing[T](), owner: raw.Of(a), marker: [])
}

/// Appends x at the back, as Deque.Push, growing with a. A growth frees
/// the old buffer, and panics (code 12) when a is not the allocator given
/// to New; a push with room does not look at a. Amortized O(1).
export HeapDeque[T].Push(mut self, a: &Alloc, x: T into self): OutOfMemory!void {
    if self.r.n == self.r.cap {
        OwnerCheck(a, self.owner, "HeapDeque.Push")
        if !RingGrow(mut self.r, a, true) {
            fail OutOfMemory
        }
    }
    RingPush(mut self.r, x)
}

/// Prepends x at the front, as Push. Amortized O(1).
export HeapDeque[T].PushFront(mut self, a: &Alloc, x: T into self): OutOfMemory!void {
    if self.r.n == self.r.cap {
        OwnerCheck(a, self.owner, "HeapDeque.PushFront")
        if !RingGrow(mut self.r, a, true) {
            fail OutOfMemory
        }
    }
    RingPushFront(mut self.r, x)
}

/// The front value, removed; none when empty. O(1).
export HeapDeque[T].PopFront(mut self): ?T {
    return RingPopFront(mut self.r)
}

/// The back value, removed; none when empty. O(1).
export HeapDeque[T].Pop(mut self): ?T {
    return RingPop(mut self.r)
}

/// The number of values. O(1).
export HeapDeque[T].Len(&self): int {
    return self.r.n
}

/// The i-th value from the front; none unless 0 <= i < Len(). O(1).
export HeapDeque[T].Get(&self, i: int): ?&T {
    return RingGet(&self.r, i)
}

/// The i-th value from the front, writable; none unless 0 <= i < Len(). O(1).
export HeapDeque[T].GetMut(mut self, i: int): ?mut T {
    if i < 0 || i >= self.r.n {
        return none
    }
    return some(SlotMut(self.r.ptr, RingSlot(&self.r, i)))
}

/// Iterates the elements from front to back. O(1); allocates nothing.
export HeapDeque[T].Iter(&self): DequeIter[T] from self {
    return DequeIter[T](ring: &self.r, i: 0)
}

/// Iterates the elements from front to back with mutable references, yielding
/// each element once as `mut T`. O(1); allocates nothing.
export HeapDeque[T].IterMut(mut self): DequeIterMut[T] from self {
    return DequeIterMut[T](
        ptr: self.r.ptr,
        pos: self.r.head,
        cap: self.r.cap,
        left: self.r.n,
        marker: [],
    )
}

/// Views the deque's elements as one or two contiguous slices from front to
/// back (second slice is empty unless the ring wraps). O(1); allocates
/// nothing.
export HeapDeque[T].AsSlices(&self): (front: []T, back: []T) from self {
    return RingAsSlices(&self.r)
}

/// Empties the deque while keeping its buffer. A deque holding linear
/// elements panics (code 11) rather than drop them. O(Len()).
export HeapDeque[T].Clear(mut self) {
    if self.r.n > 0 && raw.IsLinear[T]() {
        raw.Fail(11, "HeapDeque.Clear of linear elements")
    }
    for i in 0..self.r.n {
        Drop(SlotRead(self.r.ptr, RingSlot(&self.r, i)))
    }
    self.r.head = 0
    self.r.n = 0
}

/// An empty HeapDeque on a with room for n values, as Deque.WithCapacity.
/// Panics (code 2) when n < 0. OutOfMemory when a cannot give the buffer,
/// and then nothing is allocated. O(1); allocates the buffer from a when
/// n > 0.
export HeapDeque[T].WithCapacity(a: &Alloc, n: int): OutOfMemory!HeapDeque[T] {
    if n < 0 {
        raw.Fail(2, "HeapDeque.WithCapacity: negative count")
    }
    var r := EmptyRing[T]()
    if !RingReserve(mut r, a, true, n) {
        fail OutOfMemory
    }
    return HeapDeque[T](r, owner: raw.Of(a), marker: [])
}

/// The number of values the ring holds before a push must grow it, a power
/// of two or 0. O(1).
export HeapDeque[T].Cap(&self): int {
    return self.r.cap
}

/// Makes room for n more values, as Deque.Reserve: afterwards Cap() >=
/// Len() + n. A Reserve that grows checks that a is the allocator given to
/// New (code 12 otherwise), grows in place when a can, else moves the
/// values to a new buffer and frees the old one; one that has the room does
/// not look at a. Panics (code 2) when n < 0. OutOfMemory when a cannot
/// grow the ring, or no int counts that many values, and then the deque is
/// unchanged. O(1) when the room is there, else a copy of at most Len()
/// values.
export HeapDeque[T].Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void {
    if n < 0 {
        raw.Fail(2, "HeapDeque.Reserve: negative count")
    }
    if n <= self.r.cap - self.r.n {
        return
    }
    OwnerCheck(a, self.owner, "HeapDeque.Reserve")
    if !RingReserve(mut self.r, a, true, n) {
        fail OutOfMemory
    }
}

/// Shrinks the ring to the smallest power of two that holds the values, in
/// order: in place when a can, else into a new buffer, freeing the old one;
/// an empty deque frees its buffer. When a cannot give the new buffer the
/// deque keeps its own. A deque that already fits does not look at a;
/// otherwise a must be the allocator given to New (code 12 otherwise).
/// O(Len()).
export HeapDeque[T].ShrinkToFit(mut self, a: &Alloc) {
    if !RingShrinks(&self.r) {
        return
    }
    OwnerCheck(a, self.owner, "HeapDeque.ShrinkToFit")
    RingShrink(mut self.r, a, true)
}

/// Frees every element with its Free, front to back, then gives the
/// buffer back to a. Panics (code 12) when a is not the allocator given to
/// New. O(1) when T is neither linear nor Free, since there is nothing to
/// free per element; O(n) frees otherwise. A call where T is linear and
/// not Free is E0701: use FreeEach.
impl[T] Free for HeapDeque[T] {
    Free(self, a: &Alloc) {
        HeapDeque(r, owner, marker) := self
        OwnerCheck(a, owner, "HeapDeque.Free")
        Drop(marker)
        if CollNeedsRelease[T]() {
            for i in 0..r.n {
                CollRelease(SlotRead(r.ptr, RingSlot(&r, i)), a)
            }
        }
        FreeSlots(a, r.ptr, r.cap)
    }
}

/// Frees the buffer of an empty deque. Panics (code 11) when it holds an
/// element, and (code 12) when a is not the allocator given to New. O(1).
export HeapDeque[T].FreeEmpty(self, a: &Alloc) {
    if self.r.n > 0 {
        raw.Fail(11, "HeapDeque.FreeEmpty of a non-empty deque")
    }
    HeapDeque(r, owner, marker) := self
    OwnerCheck(a, owner, "HeapDeque.FreeEmpty")
    Drop(marker)
    FreeSlots(a, r.ptr, r.cap)
}

/// Hands every element to release, front to back, then frees the buffer.
/// Use it for elements that are linear and not Free. Panics (code 12) when
/// a is not the allocator given to New. release may capture locals and
/// must consume its argument. O(n) calls of release.
export HeapDeque[T].FreeEach(self, a: &Alloc, const release: fn(T)) {
    HeapDeque(r, owner, marker) := self
    OwnerCheck(a, owner, "HeapDeque.FreeEach")
    Drop(marker)
    for i in 0..r.n {
        release(SlotRead(r.ptr, RingSlot(&r, i)))
    }
    FreeSlots(a, r.ptr, r.cap)
}
