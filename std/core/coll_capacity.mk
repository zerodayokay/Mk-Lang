// Why: a program that knows how many elements are coming should pay for one
// allocation, not a run of growths, and one that is done growing should be
// able to give the spare memory back; the maps also need emptying in place.
//
// What: WithCapacity, Cap, Reserve and ShrinkToFit for List, HeapList, Map,
// Set, HeapMap and TextMap, and Clear for Map, Set, HeapMap and TextMap.
//
// How: the lists grow and shrink their buffer with GrowSlots (mem_slots.mk);
// the maps go through coll_table.mk's TableReserveFor, TableShrink and
// TableClear. A heap container checks its allocator exactly when the call
// allocates or frees, as its growth does; an arena container's shrink gives
// memory back only in place, since the arena frees nothing else early.

import std.raw

/// An empty list in a with room for exactly n elements, so n pushes take no
/// growth. Panics (code 2) when n < 0. OutOfMemory when the arena cannot
/// give the buffer. O(1); allocates n elements' bytes from a when n > 0.
export List[T].WithCapacity(a: &Arena, n: int): OutOfMemory!List[T] {
    if n < 0 {
        raw.Fail(2, "List.WithCapacity: negative count")
    }
    var l := List[T].New(a)
    if n > 0 {
        p := GrowSlots(l.alloc, l.ptr, 0, 0, n, false)
        if raw.IsNull(p) {
            fail OutOfMemory
        }
        l.ptr = p
        l.cap = n
    }
    return l
}

/// The number of elements the buffer holds before a push must grow it.
/// O(1).
export List[T].Cap(&self): int {
    return self.cap
}

/// Makes room for n more elements, so the next n pushes take no growth:
/// afterwards Cap() >= Len() + n. When the room is missing the buffer grows
/// as a push grows it, to the largest of 4, twice the capacity and Len() +
/// n. Panics (code 2) when n < 0. OutOfMemory when the arena cannot grow
/// the buffer, or no int counts that many elements, and then the list is
/// unchanged. O(1) when the room is there, else a copy of Len() elements
/// when the buffer moves; growth allocates from the arena.
export List[T].Reserve(mut self, n: int): OutOfMemory!void {
    if n < 0 {
        raw.Fail(2, "List.Reserve: negative count")
    }
    if n <= self.cap - self.n {
        return
    }
    if n > GrowLimit - self.n {
        fail OutOfMemory
    }
    try self.Grow(self.n + n)
}

/// Gives the spare capacity back to the arena, making Cap() == Len(), when
/// the buffer is the arena's last block; otherwise the arena could not reuse
/// the bytes, and the list keeps its buffer and capacity. O(1); allocates
/// nothing.
export List[T].ShrinkToFit(mut self) {
    if self.n == self.cap {
        return
    }
    size := SizeOfT[T]()
    if size > 0 && !ResizeBytes(
        self.alloc,
        AsBytes(self.ptr),
        self.cap * size,
        self.n * size,
        AlignOfT[T](),
    ) {
        return
    }
    if self.n == 0 {
        self.ptr = Dangling[T]()
    }
    self.cap = self.n
}

/// An empty list on a with room for exactly n elements, so n pushes take no
/// growth. Panics (code 2) when n < 0. OutOfMemory when a cannot give the
/// buffer, and then nothing is allocated. O(1); allocates n elements' bytes
/// from a when n > 0.
export HeapList[T].WithCapacity(a: &Alloc, n: int): OutOfMemory!HeapList[T] {
    if n < 0 {
        raw.Fail(2, "HeapList.WithCapacity: negative count")
    }
    var p := Dangling[T]()
    if n > 0 {
        p = GrowSlots(a, p, 0, 0, n, true)
        if raw.IsNull(p) {
            fail OutOfMemory
        }
    }
    return HeapList[T](ptr: p, n: 0, cap: n, owner: raw.Of(a), marker: [])
}

/// The number of elements the buffer holds before a push must grow it.
/// O(1).
export HeapList[T].Cap(&self): int {
    return self.cap
}

/// Makes room for n more elements, so the next n pushes take no growth:
/// afterwards Cap() >= Len() + n. When the room is missing the buffer grows
/// as a push grows it, to the largest of 4, twice the capacity and Len() +
/// n. Panics (code 2) when n < 0. OutOfMemory when a cannot grow the
/// buffer, or no int counts that many elements, and then the list is
/// unchanged. O(1) when the room is there, and then a is not looked at;
/// else a growth checks that a is the list's allocator (code 12 otherwise),
/// allocates from a, copies Len() elements when the buffer moves and frees
/// the old one.
export HeapList[T].Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void {
    if n < 0 {
        raw.Fail(2, "HeapList.Reserve: negative count")
    }
    if n <= self.cap - self.n {
        return
    }
    if n > GrowLimit - self.n {
        fail OutOfMemory
    }
    try self.Grow(a, self.n + n, "HeapList.Reserve")
}

/// Makes Cap() == Len(): the buffer shrinks in place when a can, else the
/// elements move to a new buffer of that size and the old one is freed; an
/// empty list frees its buffer. When a cannot give the new buffer the list
/// keeps its own, unchanged. A list that already fits does not look at a;
/// otherwise a must be the list's allocator (code 12 otherwise). O(1) when
/// it fits or shrinks in place, else a copy of Len() elements.
export HeapList[T].ShrinkToFit(mut self, a: &Alloc) {
    if self.n == self.cap {
        return
    }
    OwnerCheck(a, self.owner, "HeapList.ShrinkToFit")
    if self.n == 0 {
        FreeSlots(a, self.ptr, self.cap)
        self.ptr = Dangling[T]()
        self.cap = 0
        return
    }
    p := GrowSlots(a, self.ptr, self.n, self.cap, self.n, true)
    if raw.IsNull(p) {
        return
    }
    self.ptr = p
    self.cap = self.n
}

/// An empty map in a with room for n entries, so n inserts of new keys take
/// no growth. It hashes as New's maps do. Panics (code 2) when n < 0.
/// OutOfMemory when the arena cannot give the table. O(1); when n > 0 it
/// allocates a table of the smallest power-of-two capacity from 8 whose
/// seven eighths hold n.
export Map[K, V].WithCapacity(a: &Arena, n: int): OutOfMemory!Map[K, V] {
    if n < 0 {
        raw.Fail(2, "Map.WithCapacity: negative count")
    }
    var m := Map[K, V].New(a)
    if !TableReserveFor(mut m.t, m.alloc, false, n) {
        fail OutOfMemory
    }
    return m
}

/// The number of entries the table holds before an insert must grow it:
/// seven eighths of its capacity. Slots that removals left deleted count
/// against it until a Reserve, a ShrinkToFit or the next growth rehashes
/// the table. O(1).
export Map[K, V].Cap(&self): int {
    return TableLoad(self.t.cap)
}

/// Makes room for n more new keys, so the next n inserts take no growth and
/// no rehash: afterwards Cap() >= Len() + n. When the room is missing it
/// rehashes in place if removals left enough deleted slots, else it moves
/// every entry to a table of the smallest power-of-two capacity whose seven
/// eighths hold Len() + n; the old table is left to the arena. Panics (code
/// 2) when n < 0. OutOfMemory when the arena cannot give the table, or no
/// int counts that many entries, and then the map is unchanged. O(1) when
/// the room is there, else O(capacity) plus a hash of each entry.
export Map[K, V].Reserve(mut self, n: int): OutOfMemory!void {
    if n < 0 {
        raw.Fail(2, "Map.Reserve: negative count")
    }
    if !TableReserveFor(mut self.t, self.alloc, false, n) {
        fail OutOfMemory
    }
}

/// Rehashes the map to the smallest capacity that holds its entries: an
/// empty map drops its table (capacity 0); a smaller capacity takes a new
/// table from the arena and leaves the old one to it, which shortens
/// iteration and probes but costs arena memory; at the fitted capacity, a
/// rehash in place clears the slots removals left deleted. When the arena
/// cannot give the table the map is unchanged. O(capacity) plus a hash of
/// each entry when it rehashes.
export Map[K, V].ShrinkToFit(mut self) {
    _ = TableShrink(mut self.t, self.alloc, false)
}

/// Removes every entry and keeps the table, so the map takes Cap() new keys
/// again with no growth. A map holds no linear key or value, since every
/// call that stores one is E0701; were it to hold one, Clear would panic
/// (code 8) rather than drop it. O(capacity); allocates nothing.
export Map[K, V].Clear(mut self) {
    if self.t.used > 0 && (raw.IsLinear[K]() || raw.IsLinear[V]()) {
        raw.Fail(8, "Map.Clear would drop a linear value")
    }
    TableClear(mut self.t)
}

/// An empty set in a with room for n members, as Map.WithCapacity. Panics
/// (code 2) when n < 0. OutOfMemory when the arena cannot give the table.
/// O(1); allocates the table from a when n > 0.
export Set[T].WithCapacity(a: &Arena, n: int): OutOfMemory!Set[T] {
    if n < 0 {
        raw.Fail(2, "Set.WithCapacity: negative count")
    }
    var s := Set[T].New(a)
    if !TableReserveFor(mut s.t, s.alloc, false, n) {
        fail OutOfMemory
    }
    return s
}

/// The number of members the table holds before an Add must grow it, as
/// Map.Cap. O(1).
export Set[T].Cap(&self): int {
    return TableLoad(self.t.cap)
}

/// Makes room for n more members, as Map.Reserve: afterwards Cap() >=
/// Len() + n. Panics (code 2) when n < 0. OutOfMemory as Map.Reserve, and
/// then the set is unchanged. O(1) when the room is there, else
/// O(capacity) plus a hash of each member.
export Set[T].Reserve(mut self, n: int): OutOfMemory!void {
    if n < 0 {
        raw.Fail(2, "Set.Reserve: negative count")
    }
    if !TableReserveFor(mut self.t, self.alloc, false, n) {
        fail OutOfMemory
    }
}

/// Rehashes the set to the smallest capacity that holds its members, as
/// Map.ShrinkToFit. O(capacity) plus a hash of each member when it
/// rehashes.
export Set[T].ShrinkToFit(mut self) {
    _ = TableShrink(mut self.t, self.alloc, false)
}

/// Removes every member and keeps the table. A set holds no linear member;
/// were it to hold one, Clear would panic (code 8) rather than drop it.
/// O(capacity); allocates nothing.
export Set[T].Clear(mut self) {
    if self.t.used > 0 && raw.IsLinear[T]() {
        raw.Fail(8, "Set.Clear would drop a linear value")
    }
    TableClear(mut self.t)
}

/// An empty map on a with room for n entries, so n inserts of new keys take
/// no growth. It hashes as New's maps do. Panics (code 2) when n < 0.
/// OutOfMemory when a cannot give the table, and then nothing is
/// allocated. O(1); when n > 0 it allocates a table of the smallest
/// power-of-two capacity from 8 whose seven eighths hold n.
export HeapMap[K, V].WithCapacity(a: &Alloc, n: int): OutOfMemory!HeapMap[K, V] {
    if n < 0 {
        raw.Fail(2, "HeapMap.WithCapacity: negative count")
    }
    var t := EmptyTable[K, V]()
    if !TableReserveFor(mut t, a, true, n) {
        fail OutOfMemory
    }
    return HeapMap[K, V](t, owner: raw.Of(a), mk: [], mv: [])
}

/// The number of entries the table holds before an insert must grow it, as
/// Map.Cap. O(1).
export HeapMap[K, V].Cap(&self): int {
    return TableLoad(self.t.cap)
}

/// Makes room for n more new keys, as Map.Reserve: afterwards Cap() >=
/// Len() + n, and the next n inserts of new keys ask a nothing. A Reserve
/// that allocates checks that a is the map's allocator (code 12 otherwise)
/// and frees the old table; one that has the room, or rehashes in place,
/// does not look at a. Panics (code 2) when n < 0. OutOfMemory when a
/// cannot give the table, or no int counts that many entries, and then the
/// map is unchanged. O(1) when the room is there, else O(capacity) plus a
/// hash of each entry.
export HeapMap[K, V].Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void {
    if n < 0 {
        raw.Fail(2, "HeapMap.Reserve: negative count")
    }
    if TableReserveGrows(&self.t, n) {
        OwnerCheck(a, self.owner, "HeapMap.Reserve")
    }
    if !TableReserveFor(mut self.t, a, true, n) {
        fail OutOfMemory
    }
}

/// Rehashes the map to the smallest capacity that holds its entries: an
/// empty map frees its table (capacity 0); a smaller capacity moves every
/// entry to a new table from a and frees the old one; at the fitted
/// capacity, a rehash in place clears the slots removals left deleted. A
/// call that allocates or frees checks that a is the map's allocator (code
/// 12 otherwise); one that does neither does not look at a. When a cannot
/// give the table the map is unchanged. O(capacity) plus a hash of each
/// entry when it rehashes.
export HeapMap[K, V].ShrinkToFit(mut self, a: &Alloc) {
    if TableFitCap(&self.t) < self.t.cap {
        OwnerCheck(a, self.owner, "HeapMap.ShrinkToFit")
    }
    _ = TableShrink(mut self.t, a, true)
}

/// Removes every entry and keeps the table, so the map takes Cap() new keys
/// again with no growth. A map that still holds a linear key or value
/// panics (code 11) rather than drop it: take the entries out, or end the
/// map with FreeEach. O(capacity); allocates nothing and frees nothing.
export HeapMap[K, V].Clear(mut self) {
    if self.t.used > 0 && (raw.IsLinear[K]() || raw.IsLinear[V]()) {
        raw.Fail(11, "HeapMap.Clear of linear entries")
    }
    TableClear(mut self.t)
}

/// An empty map on a with room for n entries, as HeapMap.WithCapacity; the
/// copies of long keys are allocated as Set makes them. Panics (code 2)
/// when n < 0. OutOfMemory when a cannot give the table, and then nothing
/// is allocated. O(1); allocates the table from a when n > 0.
export TextMap[V].WithCapacity(a: &Alloc, n: int): OutOfMemory!TextMap[V] {
    if n < 0 {
        raw.Fail(2, "TextMap.WithCapacity: negative count")
    }
    var t := EmptyTable[TextKey, V]()
    if !TableReserveFor(mut t, a, true, n) {
        fail OutOfMemory
    }
    return TextMap[V](t, owner: raw.Of(a), marker: [])
}

/// The number of entries the table holds before an insert must grow it, as
/// Map.Cap. O(1).
export TextMap[V].Cap(&self): int {
    return TableLoad(self.t.cap)
}

/// Makes room for n more new keys in the table, as HeapMap.Reserve; a new
/// key of 16 bytes or more still has its copy allocated by Set. A Reserve
/// that allocates checks that a is the map's allocator (code 12 otherwise);
/// one that does not does not look at a. Panics (code 2) when n < 0.
/// OutOfMemory as HeapMap.Reserve, and then the map is unchanged. O(1) when
/// the room is there, else O(capacity) plus a hash of each key.
export TextMap[V].Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void {
    if n < 0 {
        raw.Fail(2, "TextMap.Reserve: negative count")
    }
    if TableReserveGrows(&self.t, n) {
        OwnerCheck(a, self.owner, "TextMap.Reserve")
    }
    if !TableReserveFor(mut self.t, a, true, n) {
        fail OutOfMemory
    }
}

/// Rehashes the table to the smallest capacity that holds the entries, as
/// HeapMap.ShrinkToFit; the key copies stay where they are. A call that
/// allocates or frees checks that a is the map's allocator (code 12
/// otherwise). When a cannot give the table the map is unchanged.
/// O(capacity) plus a hash of each key when it rehashes.
export TextMap[V].ShrinkToFit(mut self, a: &Alloc) {
    if TableFitCap(&self.t) < self.t.cap {
        OwnerCheck(a, self.owner, "TextMap.ShrinkToFit")
    }
    _ = TableShrink(mut self.t, a, true)
}

/// Removes every entry, giving each key copy back to a, and keeps the
/// table. A map with entries checks that a is its allocator (code 12
/// otherwise), and one that still holds a linear value panics (code 11)
/// rather than drop it, before anything is freed: take the entries out, or
/// end the map with FreeEach. An empty map does not look at a.
/// O(capacity) plus the key copies' frees.
export TextMap[V].Clear(mut self, a: &Alloc) {
    if self.t.used > 0 {
        if raw.IsLinear[V]() {
            raw.Fail(11, "TextMap.Clear of linear values")
        }
        OwnerCheck(a, self.owner, "TextMap.Clear")
        var left := self.t.used
        var i := 0
        for left > 0 {
            i = TableNext(&self.t, i)
            FreeKey(a, SlotRead(KeyAt(self.t.slots, i), 0))
            Discard(SlotRead(ValueAt(self.t.slots, i), 0))
            i += 1
            left -= 1
        }
    }
    TableClear(mut self.t)
}
