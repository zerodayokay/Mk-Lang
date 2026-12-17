// Why: a hash set whose members may own memory or be linear needs a heap
// form that frees them, as HeapMap is the heap form of Map; the arena Set
// cannot hold such members.
//
// What: HeapSet (linear, on an allocator) with New, Add, Has, Remove, Take,
// Len, Iter, IsSubset, IsDisjoint, Union, Intersection, Difference,
// SymmetricDifference, Free, FreeEmpty and FreeEach; HeapSetIter walks one
// set, HeapSetOpIter one of the four operations.
//
// How: open addressing with linear probing over a power-of-two table of at
// most three quarters load. Each slot keeps its member's hash with HsLive
// set (0: empty), so a probe compares hashes before it calls Eq, and growth
// moves members by their stored hashes, calling no Hash or Eq. Remove
// shifts the rest of the probe run back over the hole (Knuth's Algorithm
// R), so the table keeps no tombstones and every probe ends at an empty
// slot. Growth allocates the new arrays before anything moves, so a failed
// Add changes nothing. The operations are lazy: they walk self, then (Union
// and SymmetricDifference) other, testing each member against the other
// set with one lookup, and allocate nothing.

import std.core
import std.raw

// HsTable is the set's state. hashes[i] is slot i's member's hash with
// HsLive set, or 0 when slot i is empty; slots[i] holds the member of a
// live slot. cap is 0 or a power of two, and n < cap whenever cap > 0.
struct HsTable[T] {
    hashes: *u64
    slots: *T
    cap: int
    n: int
}

// HsLive is set in every stored hash, so a live slot's hash is never
// HsEmpty, the hash of an empty slot.
const HsLive: u64 = 0x8000000000000000
const HsEmpty: u64 = 0

// HsMinCap is the capacity of a table's first arrays.
const HsMinCap: int = 8

/// A hash set on an allocator. Add, Has and Remove take expected O(1);
/// iteration order is unspecified, and depends only on the member type and
/// the insertions and removals. The members hash with the fixed function
/// Map.New uses, so whoever picks them can make them collide and each
/// operation O(n). It remembers its allocator, and an Add, Free, FreeEmpty
/// or FreeEach with another one panics (code 12). It is linear: give it
/// back with Free, FreeEmpty or FreeEach. It is Send and Share when T is.
export linear view struct HeapSet[T: Hash + Eq] {
    t: HsTable[T]
    owner: *Alloc
    mk: [0]&T
}

// Send and Share if the members are, as HeapMap.
unsafe impl[T: Hash + Eq + Send] Send for HeapSet[T] {}
unsafe impl[T: Hash + Eq + Share] Share for HeapSet[T] {}

/// The members of a HeapSet in its unspecified order, made by Iter.
export view struct HeapSetIter[T] {
    t: &HsTable[T]
    i: int
}

// HeapSetOpIter walks a's slots from i, then (b set) b's from j, keeping
// the members its op keeps; op is one of btreeset.mk's Bs constants.
/// The members of one of the four operations on two hash sets, made by
/// Union, Intersection, Difference and SymmetricDifference: those of self
/// first, in its order, then those of other. Both sets stay borrowed while
/// it lives.
export view struct HeapSetOpIter[T: Hash + Eq] {
    a: &HsTable[T]
    b: &HsTable[T]
    i: int
    j: int
    op: int
}

// HsHash is x's hash under the fixed hasher, with HsLive set.
HsHash[T: Hash](x: &T): u64 {
    var h := core.NewHasher()
    x.Hash(mut h)
    return core.HashFinish(mut h) | HsLive
}

// HsHome is the slot where the probe for hash h starts.
HsHome[T](t: &HsTable[T], h: u64): int {
    return Trunc[int](h) & (t.cap - 1)
}

// HsLookup is x's slot (at), or -1 with free the empty slot that ends x's
// probe (-1 when the table has no arrays).
struct HsHit {
    at: int
    free: int
}

HsLookup[T: Eq](t: &HsTable[T], h: u64, x: &T): HsHit {
    if t.cap == 0 {
        return HsHit(at: -1, free: -1)
    }
    var i := HsHome(t, h)
    for {
        s := SlotRead(t.hashes, i)
        if s == HsEmpty {
            return HsHit(at: -1, free: i)
        }
        if s == h && SlotRef(t.slots, i).Eq(x) {
            return HsHit(at: i, free: -1)
        }
        i = (i + 1) & (t.cap - 1)
    }
}

// HsFind is x's slot, -1 when x is not a member.
HsFind[T: Hash + Eq](t: &HsTable[T], x: &T): int {
    return HsLookup(t, HsHash(x), x).at
}

// HsEmptyAt is the first empty slot of the probe for hash h.
HsEmptyAt[T](t: &HsTable[T], h: u64): int {
    var i := HsHome(t, h)
    for SlotRead(t.hashes, i) != HsEmpty {
        i = (i + 1) & (t.cap - 1)
    }
    return i
}

// HsFull is whether one more member would pass three quarters of the
// table (or it has no arrays yet).
HsFull[T](t: &HsTable[T]): bool {
    return (t.n + 1) * 4 > t.cap * 3
}

// HsGrow moves the members into arrays of twice the capacity (HsMinCap for
// the first), placing each by its stored hash, and frees the old arrays;
// false when a is out of memory, and then nothing changed.
HsGrow[T](t: mut HsTable[T], a: &Alloc): bool {
    if t.cap > MaxBytes / 2 {
        return false
    }
    c := if t.cap == 0 { HsMinCap } else { t.cap * 2 }
    hs := AllocSlots[u64](a, c)
    if raw.IsNull(hs) {
        return false
    }
    ss := AllocSlots[T](a, c)
    if raw.IsNull(ss) {
        FreeSlots(a, hs, c)
        return false
    }
    for i in 0..c {
        SlotWrite(hs, i, HsEmpty)
    }
    old := HsTable[T](hashes: t.hashes, slots: t.slots, cap: t.cap, n: t.n)
    t.hashes = hs
    t.slots = ss
    t.cap = c
    for i in 0..old.cap {
        h := SlotRead(old.hashes, i)
        if h != HsEmpty {
            j := HsEmptyAt(&*t, h)
            SlotWrite(t.hashes, j, h)
            SlotWrite(t.slots, j, SlotRead(old.slots, i))
        }
    }
    HsFreeArrays(&old, a)
    return true
}

// HsFreeArrays gives t's arrays back to a; their members are already moved
// or released.
HsFreeArrays[T](t: &HsTable[T], a: &Alloc) {
    if t.cap > 0 {
        FreeSlots(a, t.hashes, t.cap)
        FreeSlots(a, t.slots, t.cap)
    }
}

// HsTakeAt takes the member of live slot i out and shifts the rest of its
// probe run back: a member after the hole moves into it unless its home
// lies cyclically in (hole, its slot], where the probe from its home would
// not pass the hole.
HsTakeAt[T](t: mut HsTable[T], i0: int): T {
    x := SlotRead(t.slots, i0)
    mask := t.cap - 1
    var i := i0
    var j := i0
    for {
        j = (j + 1) & mask
        h := SlotRead(t.hashes, j)
        if h == HsEmpty {
            break
        }
        k := Trunc[int](h) & mask
        stays := if i <= j { i < k && k <= j } else { i < k || k <= j }
        if !stays {
            SlotWrite(t.hashes, i, h)
            SlotWrite(t.slots, i, SlotRead(t.slots, j))
            i = j
        }
    }
    SlotWrite(t.hashes, i, HsEmpty)
    t.n -= 1
    return x
}

// HsNext is the first live slot at or after i, cap when there is none.
HsNext[T](t: &HsTable[T], i0: int): int {
    var i := i0
    for i < t.cap && SlotRead(t.hashes, i) == HsEmpty {
        i += 1
    }
    return i
}

/// An empty set on a. O(1); allocates nothing until the first Add.
export HeapSet[T].New(a: &Alloc): HeapSet[T] {
    return HeapSet[T](t: Zero(), owner: raw.Of(a), mk: [])
}

/// Adds x and returns true when it was not a member. When it was, the
/// stored member stays and x is freed with a, with its Free, as
/// HeapMap.Replace frees a given key; a call is E0701 when T is linear and
/// not Free. Panics (code 12) when a is not the
/// allocator given to New. OutOfMemory when the table cannot grow, and then
/// the caller still owns x and the set is unchanged. Expected O(1); growth
/// doubles the table and is amortized O(1).
export HeapSet[T].Add(mut self, a: &Alloc, x: T into self): OutOfMemory!bool {
    OwnerCheck(a, self.owner, "HeapSet.Add")
    h := HsHash(&x)
    r := HsLookup(&self.t, h, &x)
    if r.at >= 0 {
        CollRelease(x, a)
        return false
    }
    var free := r.free
    if HsFull(&self.t) {
        if !HsGrow(mut self.t, a) {
            fail OutOfMemory
        }
        free = HsEmptyAt(&self.t, h)
    }
    SlotWrite(self.t.hashes, free, h)
    SlotWrite(self.t.slots, free, x)
    self.t.n += 1
    return true
}

/// Whether x is a member. Expected O(1); allocates nothing.
export HeapSet[T].Has(&self, x: &T): bool {
    return HsFind(&self.t, x) >= 0
}

/// Removes x and returns whether it was a member. The stored member is
/// dropped, so a call with a linear T is E0701: Take hands the member back.
/// Expected O(1); frees nothing.
export HeapSet[T].Remove(mut self, x: &T): bool {
    i := HsFind(&self.t, x)
    if i < 0 {
        return false
    }
    if raw.IsLinear[T]() {
        raw.Fail(8, "HeapSet.Remove would drop a linear member")
    }
    Drop(HsTakeAt(mut self.t, i))
    return true
}

/// Removes x's member and returns it, a linear one included; none when x
/// is not a member. Expected O(1); frees nothing.
export HeapSet[T].Take(mut self, x: &T): ?T {
    i := HsFind(&self.t, x)
    if i < 0 {
        return none
    }
    return some(HsTakeAt(mut self.t, i))
}

/// The number of members. O(1).
export HeapSet[T].Len(&self): int {
    return self.t.n
}

/// Every member, in the set's unspecified order. O(1); a full walk is
/// O(capacity), and the table never shrinks.
export HeapSet[T].Iter(&self): HeapSetIter[T] {
    return HeapSetIter[T](t: &self.t, i: 0)
}

// HsAllIn is whether every member of a is one of b.
HsAllIn[T: Hash + Eq](a: &HsTable[T], b: &HsTable[T]): bool {
    for i in 0..a.cap {
        if SlotRead(a.hashes, i) != HsEmpty && HsLookup(
            b,
            SlotRead(a.hashes, i),
            SlotRef(a.slots, i),
        ).at < 0 {
            return false
        }
    }
    return true
}

// HsNoneIn is whether no member of a is one of b.
HsNoneIn[T: Hash + Eq](a: &HsTable[T], b: &HsTable[T]): bool {
    for i in 0..a.cap {
        if SlotRead(a.hashes, i) != HsEmpty && HsLookup(
            b,
            SlotRead(a.hashes, i),
            SlotRef(a.slots, i),
        ).at >= 0 {
            return false
        }
    }
    return true
}

/// Whether every member of self is a member of other. Expected O(n): one
/// lookup in other per member of self, by its stored hash, stopping at the
/// first one other lacks; false at once when self has more members.
export HeapSet[T].IsSubset(&self, other: &HeapSet[T]): bool {
    if self.t.n > other.t.n {
        return false
    }
    return HsAllIn(&self.t, &other.t)
}

/// Whether self and other share no member. Expected O(min(n, m)): one
/// lookup per member of the smaller set, stopping at the first shared one.
export HeapSet[T].IsDisjoint(&self, other: &HeapSet[T]): bool {
    if self.t.n > other.t.n {
        return HsNoneIn(&other.t, &self.t)
    }
    return HsNoneIn(&self.t, &other.t)
}

HsOps[T: Hash + Eq](a: &HsTable[T], b: &HsTable[T], op: int): HeapSetOpIter[T] from a, b {
    return HeapSetOpIter[T](a, b, i: 0, j: 0, op)
}

/// The members of self or other, each once: every member of self, then the
/// members of other that self lacks. Lazy: a full walk takes expected
/// O(n + m) lookups and the two tables' capacities, and allocates nothing.
export HeapSet[T].Union(&self, other: &HeapSet[T]): HeapSetOpIter[T] from self, other {
    return HsOps(&self.t, &other.t, BsUnion)
}

/// The members of self that are members of other, in self's order. Lazy,
/// as Union, walking self only.
export HeapSet[T].Intersection(&self, other: &HeapSet[T]): HeapSetOpIter[T] from self, other {
    return HsOps(&self.t, &other.t, BsIntersection)
}

/// The members of self that are not members of other, in self's order.
/// Lazy, as Union, walking self only.
export HeapSet[T].Difference(&self, other: &HeapSet[T]): HeapSetOpIter[T] from self, other {
    return HsOps(&self.t, &other.t, BsDifference)
}

/// The members of exactly one of self and other: those of self that other
/// lacks, then those of other that self lacks. Lazy, as Union.
export HeapSet[T].SymmetricDifference(
    &self,
    other: &HeapSet[T],
): HeapSetOpIter[T] from self, other {
    return HsOps(&self.t, &other.t, BsSymmetric)
}

/// The next member, or none after the last; allocates nothing. A full walk
/// is O(capacity).
export HeapSetIter[T].Next(mut self): ?&T from self.t {
    i := HsNext(self.t, self.i)
    if i >= self.t.cap {
        self.i = i
        return none
    }
    self.i = i + 1
    return some(SlotRef(self.t.slots, i))
}

/// The next member of the operation, or none after the last; allocates
/// nothing. Expected O(1) a member it passes, besides the walk over the
/// tables' slots.
export HeapSetOpIter[T].Next(mut self): ?&T from self.a, self.b {
    for {
        i := HsNext(self.a, self.i)
        if i >= self.a.cap {
            self.i = i
            break
        }
        self.i = i + 1
        h := SlotRead(self.a.hashes, i)
        x := SlotRef(self.a.slots, i)
        if self.op == BsUnion || (HsLookup(self.b, h, x).at >= 0) == (self.op == BsIntersection) {
            return some(x)
        }
    }
    if !BsYieldsB(self.op) {
        return none
    }
    for {
        j := HsNext(self.b, self.j)
        if j >= self.b.cap {
            self.j = j
            return none
        }
        self.j = j + 1
        h := SlotRead(self.b.hashes, j)
        y := SlotRef(self.b.slots, j)
        if HsLookup(self.a, h, y).at < 0 {
            return some(y)
        }
    }
}

/// Frees every member with its Free, then the table, with a. Panics (code
/// 12) when a is not the allocator given to New. A call is E0701 when T is
/// linear and not Free, so the members never cause a panic; FreeEach ends
/// them some other way. O(capacity) when T is linear or Free, else O(1).
impl[T: Hash + Eq] Free for HeapSet[T] {
    Free(self, a: &Alloc) {
        HeapSet(t, owner, mk) := self
        OwnerCheck(a, owner, "HeapSet.Free")
        Drop(mk)
        if CollNeedsRelease[T]() {
            for i in 0..t.cap {
                if SlotRead(t.hashes, i) != HsEmpty {
                    CollRelease(SlotRead(t.slots, i), a)
                }
            }
        }
        HsFreeArrays(&t, a)
    }
}

/// Frees the table of an empty set. Panics (code 11) when it holds a
/// member, and (code 12) when a is not the allocator given to New. O(1).
export HeapSet[T].FreeEmpty(self, a: &Alloc) {
    if self.t.n > 0 {
        raw.Fail(11, "HeapSet.FreeEmpty of a non-empty set")
    }
    HeapSet(t, owner, mk) := self
    OwnerCheck(a, owner, "HeapSet.FreeEmpty")
    Drop(mk)
    HsFreeArrays(&t, a)
}

/// Hands every member to release, in the set's order, then frees the
/// table, so the members end as release says rather than with their Free.
/// Panics (code 12) when a is not the allocator given to New. release may capture
/// locals and must consume its argument. O(capacity) and n calls of
/// release.
export HeapSet[T].FreeEach(self, a: &Alloc, const release: fn(T)) {
    HeapSet(t, owner, mk) := self
    OwnerCheck(a, owner, "HeapSet.FreeEach")
    Drop(mk)
    for i in 0..t.cap {
        if SlotRead(t.hashes, i) != HsEmpty {
            release(SlotRead(t.slots, i))
        }
    }
    HsFreeArrays(&t, a)
}
