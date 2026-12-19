// Why: a JavaScript object, an ES Map or Set, a JSON object kept as written,
// and any table whose output must follow its input need a hash map that
// iterates in insertion order; Map's order is unspecified.
//
// What: IndexMap (in an arena) and HeapIndexMap (linear, on an allocator),
// each with New, NewKeyed, Get, GetMut, Has, Set, Replace, Ensure, Remove,
// Len, Cap, Reserve, Iter and IterMut, and their iterators IndexMapIter
// and IndexMapIterMut. HeapIndexMap adds Free, FreeEmpty and FreeEach.
// Their entries live in indexmap_entry.mk.
//
// How: the entries sit in a dense array in insertion order, each with its
// hash (CPython's compact dict; V8's OrderedHashMap), and an open-addressing
// index of u32 positions, twice the array's capacity and probed linearly,
// finds a key. Remove moves the entry out and marks its hash 0, so the rest
// keep their order; its index slot stays, a tombstone no key matches. When
// the array is full, the live entries are packed to its front in order: in
// place when at least half of them are removed, else into arrays of twice
// the capacity. Either way the index is rebuilt from the stored hashes, so
// growth calls no Hash or Eq. mem_indexmap.mk holds the field addresses.

import std.core
import std.raw

// IxSlot is one entry of the array.
struct IxSlot[K, V] {
    key: K
    value: V
}

// IxTable is the state both maps share. hashes[p] is position p's hash, with
// IxLive set, or 0 once its entry is removed; slots[p] holds the entry of a
// live position. idx has 2 cap slots: 0 is empty, j > 0 names position
// j - 1, live or removed. Positions 0..n are used, live of them hold an
// entry, and none before first does.
struct IxTable[K, V] {
    hashes: *u64
    slots: *IxSlot[K, V]
    idx: *u32
    seed: ?HashKey
    n: int
    live: int
    first: int
    cap: int
}

// IxLive is set in every stored hash, so a live position's hash is never 0.
const IxLive: u64 = 0x8000000000000000

// IxMaxCap is the largest capacity: positions fit in the index's u32 slots.
const IxMaxCap: int = 0x40000000

/// A hash map in an arena that iterates in insertion order: Set of a new key
/// puts it last, Set of a present key keeps its place, and Remove keeps the
/// order of the rest, so a removed key set again comes last. Lookup takes
/// expected O(1), O(capacity) in the worst case. For untrusted keys use
/// NewKeyed. The arena frees the entries unconsumed, so only HeapIndexMap
/// can hold a linear key or value.
export view struct IndexMap[K: Hash + Eq, V] {
    t: IxTable[K, V]
    alloc: &Alloc
}

/// An insertion-ordered hash map on an allocator, with the operations of
/// IndexMap. It remembers its allocator, and an allocation or free with
/// another one panics (code 12). It is linear: give it back with Free,
/// FreeEmpty or FreeEach. It is Send and Share when K and V are.
export linear view struct HeapIndexMap[K: Hash + Eq, V] {
    t: IxTable[K, V]
    owner: *Alloc
    mk: [0]&K
    mv: [0]&V
}

// Send and Share if the keys and values are, as HeapMap.
unsafe impl[K: Hash + Eq + Send, V: Send] Send for HeapIndexMap[K, V] {}
unsafe impl[K: Hash + Eq + Share, V: Share] Share for HeapIndexMap[K, V] {}

/// The entries of an IndexMap or HeapIndexMap in insertion order. The map
/// stays borrowed while the iterator lives.
export view struct IndexMapIter[K, V] {
    t: &IxTable[K, V]
    i: int
}

/// The entries of an IndexMap or HeapIndexMap in insertion order, each key
/// as `&K` and each value once as `mut V`.
export view struct IndexMapIterMut[K, V] {
    hashes: *u64
    slots: *IxSlot[K, V]
    i: int
    n: int
    mk: [0]&K
    mv: [0]mut V
}

IxEmpty[K, V](seed: ?HashKey): IxTable[K, V] {
    return IxTable[K, V](
        hashes: Dangling[u64](),
        slots: Dangling[IxSlot[K, V]](),
        idx: Dangling[u32](),
        seed,
        ..zero
    )
}

// IxHash marks the map's hash as live. Even a zero hash must never
// compare equal to the marker of a removed, uninitialized slot.
IxHash[K: Hash, V](t: &IxTable[K, V], k: &K): u64 {
    return core.MapKeyHash(t.seed, k) | IxLive
}

// IxHome is the index slot where the probe for hash h starts.
IxHome[K, V](t: &IxTable[K, V], h: u64): int {
    return Trunc[int](h) & (2 * t.cap - 1)
}

// IxLookup is k's position (at), or -1 with free the empty index slot that
// ends k's probe (-1 when the map has no index yet). The index is never more
// than half full, so the probe ends.
IxLookup[K: Eq, V](t: &IxTable[K, V], h: u64, k: &K): (at: int, free: int) {
    if t.cap == 0 {
        return (at: -1, free: -1)
    }
    mask := 2 * t.cap - 1
    var i := IxHome(t, h)
    for {
        s := *SlotRef(t.idx, i)
        if s == 0 {
            return (at: -1, free: i)
        }
        p := int(s) - 1
        if *SlotRef(t.hashes, p) == h && SlotRef(IxKeyAt(t.slots, p), 0).Eq(k) {
            return (at: p, free: -1)
        }
        i = (i + 1) & mask
    }
}

// IxFind is k's position, or -1.
IxFind[K: Eq, V](t: &IxTable[K, V], h: u64, k: &K): int {
    if t.live == 0 {
        return -1
    }
    return IxLookup(t, h, k).at
}

// IxEmptyAt is the first empty index slot of hash h's probe.
IxEmptyAt[K, V](t: &IxTable[K, V], h: u64): int {
    mask := 2 * t.cap - 1
    var i := IxHome(t, h)
    for *SlotRef(t.idx, i) != 0 {
        i = (i + 1) & mask
    }
    return i
}

// IxRebuild fills the index from positions 0..n, every one live.
IxRebuild[K, V](t: mut IxTable[K, V]) {
    for i in 0..2 * t.cap {
        SlotWrite(t.idx, i, Trunc[u32](0))
    }
    for p in 0..t.n {
        SlotWrite(t.idx, IxEmptyAt(&*t, *SlotRef(t.hashes, p)), Trunc[u32](p + 1))
    }
}

// IxPack moves t's live entries, in order, to positions 0.. of hashes and
// slots, which are t's own arrays or new ones of at least live entries, and
// returns their count. Moving down within t's arrays never overwrites an
// entry not yet moved.
IxPack[K, V](t: &IxTable[K, V], hashes: *u64, slots: *IxSlot[K, V]): int {
    var w := 0
    for p in t.first..t.n {
        h := *SlotRef(t.hashes, p)
        if h != 0 {
            SlotWrite(hashes, w, h)
            SlotWrite(slots, w, SlotRead(t.slots, p))
            w += 1
        }
    }
    return w
}

// IxAllocates is whether making room for one more position allocates: the
// array is full and fewer than half of its entries are removed.
IxAllocates[K, V](t: &IxTable[K, V]): bool {
    return t.n == t.cap && (t.cap == 0 || t.live > t.cap / 2)
}

// IxRepack keeps entries in order and rebuilds the index. At the current
// capacity it packs in place. Otherwise allocate all three new arrays
// before moving any entries, freeing old or partial arrays on the heap.
IxRepack[K, V](t: mut IxTable[K, V], a: &Alloc, free: bool, c: int): bool {
    if c == t.cap {
        t.n = IxPack(&*t, t.hashes, t.slots)
        t.first = 0
        IxRebuild(t)
        return true
    }
    hs := AllocSlots[u64](a, c)
    if raw.IsNull(hs) {
        return false
    }
    ss := AllocSlots[IxSlot[K, V]](a, c)
    if raw.IsNull(ss) {
        if free {
            FreeSlots(a, hs, c)
        }
        return false
    }
    ix := AllocSlots[u32](a, 2 * c)
    if raw.IsNull(ix) {
        if free {
            FreeSlots(a, ss, c)
            FreeSlots(a, hs, c)
        }
        return false
    }
    n := IxPack(&*t, hs, ss)
    if free {
        IxFreeArrays(&*t, a)
    }
    t.hashes = hs
    t.slots = ss
    t.idx = ix
    t.cap = c
    t.n = n
    t.first = 0
    IxRebuild(t)
    return true
}

// IxReserveCap returns zero if there is room already. A reservation can
// reclaim even one removed position, unlike automatic growth, which only
// packs in place when it will recover at least half the array.
IxReserveCap[K, V](t: &IxTable[K, V], n: int, op: str): OutOfMemory!int {
    if n < 0 {
        raw.Fail(2, op)
    }
    if n <= t.cap - t.n {
        return 0
    }
    if n > IxMaxCap - t.live {
        fail OutOfMemory
    }
    var c := if t.cap > 0 { t.cap } else { 4 }
    for c < t.live + n {
        c *= 2
    }
    return c
}

// IxFreeArrays returns t's three arrays to a; their entries are moved out
// or released.
IxFreeArrays[K, V](t: &IxTable[K, V], a: &Alloc) {
    FreeSlots(a, t.hashes, t.cap)
    FreeSlots(a, t.slots, t.cap)
    FreeSlots(a, t.idx, 2 * t.cap)
}

// IxRoom is the index slot a new key of hash h takes, after making room:
// slot, the one IxLookup found, while the array has room, else the slot in
// the rebuilt index. -1 when a is out of memory, with nothing changed.
IxRoom[K, V](t: mut IxTable[K, V], a: &Alloc, free: bool, h: u64, slot: int): int {
    if t.n < t.cap {
        return slot
    }
    var c := t.cap
    if IxAllocates(&*t) {
        if c == IxMaxCap {
            return -1
        }
        c = if c > 0 { c * 2 } else { 4 }
    }
    if !IxRepack(t, a, free, c) {
        return -1
    }
    return IxEmptyAt(&*t, h)
}

// IxPush stores k and v at position n with hash h, and the position in
// index slot slot, which IxRoom gave; it returns the position.
IxPush[K, V](t: mut IxTable[K, V], h: u64, slot: int, k: K, v: V): int {
    p := t.n
    SlotWrite(t.hashes, p, h)
    SlotWrite(IxKeyAt(t.slots, p), 0, k)
    SlotWrite(IxValAt(t.slots, p), 0, v)
    SlotWrite(t.idx, slot, Trunc[u32](p + 1))
    t.n = p + 1
    t.live += 1
    return p
}

// IxTake moves the entry at live position p out and marks p removed; first
// moves past the removed positions at the front.
IxTake[K, V](t: mut IxTable[K, V], p: int): IxSlot[K, V] {
    e := SlotRead(t.slots, p)
    SlotWrite(t.hashes, p, Trunc[u64](0))
    t.live -= 1
    if p == t.first {
        var f := p + 1
        for f < t.n && *SlotRef(t.hashes, f) == 0 {
            f += 1
        }
        t.first = f
    }
    return e
}

// IxNext is the first live position at or after i, or -1.
IxNext[K, V](t: &IxTable[K, V], i: int): int {
    var p := if i < t.first { t.first } else { i }
    for p < t.n {
        if *SlotRef(t.hashes, p) != 0 {
            return p
        }
        p += 1
    }
    return -1
}

// IxNoLinear panics (code 8) when K or V is linear: the arena frees its
// memory with the entries unconsumed. It folds to nothing otherwise.
IxNoLinear[K, V](op: str) {
    if raw.IsLinear[K]() || raw.IsLinear[V]() {
        raw.Fail(8, op)
    }
}

/// An empty map in a with the fixed hash of Map.New. O(1), no allocation.
/// For keys from untrusted input use NewKeyed.
export IndexMap[K, V].New(a: &Arena): IndexMap[K, V] {
    return IndexMap[K, V](t: IxEmpty[K, V](none), alloc: a.Alloc())
}

/// As New, hashing with SipHash-1-3 under key. Use HashKey.New(io) for
/// untrusted input. The key never changes iteration order. O(1), no allocation.
export IndexMap[K, V].NewKeyed(a: &Arena, key: HashKey): IndexMap[K, V] {
    return IndexMap[K, V](t: IxEmpty[K, V](some(key)), alloc: a.Alloc())
}

/// The value stored for k, or none. Expected O(1); allocates nothing.
export IndexMap[K, V].Get(&self, k: &K): ?&V {
    p := IxFind(&self.t, IxHash(&self.t, k), k)
    if p < 0 {
        return none
    }
    return some(SlotRef(IxValAt(self.t.slots, p), 0))
}

/// The value stored for k, writable in place, or none. Expected O(1);
/// allocates nothing.
export IndexMap[K, V].GetMut(mut self, k: &K): ?mut V {
    p := IxFind(&self.t, IxHash(&self.t, k), k)
    if p < 0 {
        return none
    }
    return some(SlotMut(IxValAt(self.t.slots, p), 0))
}

/// Whether k is present. Expected O(1); allocates nothing.
export IndexMap[K, V].Has(&self, k: &K): bool {
    return IxFind(&self.t, IxHash(&self.t, k), k) >= 0
}

/// Sets k's value to v: a new k goes last, a present one keeps its place,
/// its stored key stays, and the given k and the old value are dropped. A
/// linear K or V panics (code 8). OutOfMemory when the arena cannot grow the
/// map for a new key, and then the caller still owns k and v. Expected
/// O(1); growth is amortized O(1), allocates from the arena and leaves the
/// old arrays to it.
export IndexMap[K, V].Set(mut self, k: K into self, v: V into self): OutOfMemory!void {
    IxNoLinear[K, V]("IndexMap.Set of a linear key or value")
    h := IxHash(&self.t, &k)
    r := IxLookup(&self.t, h, &k)
    if r.at >= 0 {
        Drop(Replace(SlotMut(IxValAt(self.t.slots, r.at), 0), v))
        Drop(k)
        return
    }
    slot := IxRoom(mut self.t, self.alloc, false, h, r.free)
    if slot < 0 {
        fail OutOfMemory
    }
    _ = IxPush(mut self.t, h, slot, k, v)
}

/// Sets k's value to v and returns the old one, or none when k was absent;
/// k's place is as Set gives it, and a present k is dropped. A linear K or V
/// panics (code 8). OutOfMemory as Set. Expected O(1); growth as Set.
export IndexMap[K, V].Replace(mut self, k: K into self, v: V into self): OutOfMemory!?V {
    IxNoLinear[K, V]("IndexMap.Replace of a linear key or value")
    h := IxHash(&self.t, &k)
    r := IxLookup(&self.t, h, &k)
    if r.at >= 0 {
        Drop(k)
        return some(Replace(SlotMut(IxValAt(self.t.slots, r.at), 0), v))
    }
    slot := IxRoom(mut self.t, self.alloc, false, h, r.free)
    if slot < 0 {
        fail OutOfMemory
    }
    _ = IxPush(mut self.t, h, slot, k, v)
    return none
}

/// The value for k, writable, inserting v last first when k is absent. When
/// k is present the given k and v are dropped. A linear K or V panics (code
/// 8). OutOfMemory as Set. Expected O(1); growth as Set.
export IndexMap[K, V].Ensure(
    mut self,
    k: K into self,
    v: V into self,
): OutOfMemory!mut V from self {
    IxNoLinear[K, V]("IndexMap.Ensure of a linear key or value")
    h := IxHash(&self.t, &k)
    r := IxLookup(&self.t, h, &k)
    if r.at >= 0 {
        Drop(k)
        Drop(v)
        return SlotMut(IxValAt(self.t.slots, r.at), 0)
    }
    slot := IxRoom(mut self.t, self.alloc, false, h, r.free)
    if slot < 0 {
        fail OutOfMemory
    }
    p := IxPush(mut self.t, h, slot, k, v)
    return SlotMut(IxValAt(self.t.slots, p), 0)
}

/// Removes k and returns its value, or none when k is absent; the other
/// entries keep their order. The stored key is dropped. Expected O(1);
/// allocates nothing and frees nothing.
export IndexMap[K, V].Remove(mut self, k: &K): ?V {
    p := IxFind(&self.t, IxHash(&self.t, k), k)
    if p < 0 {
        return none
    }
    IxSlot(key, value) := IxTake(mut self.t, p)
    Drop(key)
    return some(value)
}

/// The number of entries. O(1).
export IndexMap[K, V].Len(&self): int {
    return self.t.live
}

/// Capacity in positions, including removed positions until the next
/// packing or growth. O(1), no allocation.
export IndexMap[K, V].Cap(&self): int {
    return self.t.cap
}

/// Makes room for n more new keys without further growth. Panics (code 2)
/// for negative n. OutOfMemory if Len() + n exceeds 2^30 or the arena
/// cannot grow the map. Failure leaves the map unchanged. O(1) with room,
/// else a pack in place or new arena arrays and an index rebuild from
/// stored hashes, expected O(capacity).
export IndexMap[K, V].Reserve(mut self, n: int): OutOfMemory!void {
    c := try IxReserveCap(&self.t, n, "IndexMap.Reserve: negative count")
    if c > 0 && !IxRepack(mut self.t, self.alloc, false, c) {
        fail OutOfMemory
    }
}

/// An iterator over the entries in insertion order. O(1); a full walk reads
/// every position used since the map last packed its array, at most its
/// capacity, and allocates nothing.
export IndexMap[K, V].Iter(&self): IndexMapIter[K, V] {
    return IndexMapIter[K, V](t: &self.t, i: 0)
}

/// A mutable iterator over the entries in insertion order, yielding
/// `(key: &K, value: mut V)` for each entry once. O(1); a full walk as
/// Iter's.
export IndexMap[K, V].IterMut(mut self): IndexMapIterMut[K, V] from self {
    return IndexMapIterMut[K, V](
        hashes: self.t.hashes,
        slots: self.t.slots,
        i: self.t.first,
        n: self.t.n,
        mk: [],
        mv: [],
    )
}

/// The next entry in insertion order, or none after the last; allocates
/// nothing. A step skips the removed positions before the next entry.
export IndexMapIter[K, V].Next(mut self): ?(key: &K, value: &V) from self.t {
    p := IxNext(self.t, self.i)
    if p < 0 {
        self.i = self.t.n
        return none
    }
    self.i = p + 1
    return some((
        key: SlotRef(IxKeyAt(self.t.slots, p), 0),
        value: SlotRef(IxValAt(self.t.slots, p), 0),
    ))
}

/// The next entry in insertion order with a mutable value, or none after
/// the last; allocates nothing. A step skips the removed positions before
/// the next entry.
export IndexMapIterMut[K, V].Next(mut self): ?(key: &K, value: mut V) from self.slots {
    for self.i < self.n {
        p := self.i
        self.i = p + 1
        if *SlotRef(self.hashes, p) != 0 {
            return some((
                key: SlotRef(IxKeyAt(self.slots, p), 0),
                value: SlotMut(IxValAt(self.slots, p), 0),
            ))
        }
    }
    return none
}

/// An empty map on a with the fixed hash of Map.New. O(1), no allocation.
/// For keys from untrusted input use NewKeyed.
export HeapIndexMap[K, V].New(a: &Alloc): HeapIndexMap[K, V] {
    return HeapIndexMap[K, V](t: IxEmpty[K, V](none), owner: raw.Of(a), mk: [], mv: [])
}

/// As New, hashing with SipHash-1-3 under key. Use HashKey.New(io) for
/// untrusted input. The key never changes iteration order. O(1), no allocation.
export HeapIndexMap[K, V].NewKeyed(a: &Alloc, key: HashKey): HeapIndexMap[K, V] {
    return HeapIndexMap[K, V](t: IxEmpty[K, V](some(key)), owner: raw.Of(a), mk: [], mv: [])
}

/// The value stored for k, or none. Expected O(1); allocates nothing.
export HeapIndexMap[K, V].Get(&self, k: &K): ?&V {
    p := IxFind(&self.t, IxHash(&self.t, k), k)
    if p < 0 {
        return none
    }
    return some(SlotRef(IxValAt(self.t.slots, p), 0))
}

/// The value stored for k, writable in place, or none. Expected O(1);
/// allocates nothing.
export HeapIndexMap[K, V].GetMut(mut self, k: &K): ?mut V {
    p := IxFind(&self.t, IxHash(&self.t, k), k)
    if p < 0 {
        return none
    }
    return some(SlotMut(IxValAt(self.t.slots, p), 0))
}

/// Whether k is present. Expected O(1); allocates nothing.
export HeapIndexMap[K, V].Has(&self, k: &K): bool {
    return IxFind(&self.t, IxHash(&self.t, k), k) >= 0
}

// Room is IxRoom with the owner check, made exactly when making room
// allocates.
HeapIndexMap[K, V].Room(mut self, a: &Alloc, h: u64, slot: int, op: str): int {
    if IxAllocates(&self.t) {
        OwnerCheck(a, self.owner, op)
    }
    return IxRoom(mut self.t, a, true, h, slot)
}

/// Sets k's value to v: a new k goes last, a present one keeps its place,
/// its stored key stays, and the old value and the given k are released
/// with a (their Free, or a drop; a linear one that is not Free panics,
/// code 11). OutOfMemory when the map cannot grow for a new key, and then
/// the caller still owns k and v. Expected O(1); growth is amortized O(1),
/// checks that a is the map's allocator, allocates from a and frees the old
/// arrays.
export HeapIndexMap[K, V].Set(
    mut self,
    a: &Alloc,
    k: K into self,
    v: V into self,
): OutOfMemory!void {
    h := IxHash(&self.t, &k)
    r := IxLookup(&self.t, h, &k)
    if r.at >= 0 {
        CollRelease(Replace(SlotMut(IxValAt(self.t.slots, r.at), 0), v), a)
        CollRelease(k, a)
        return
    }
    slot := self.Room(a, h, r.free, "HeapIndexMap.Set")
    if slot < 0 {
        fail OutOfMemory
    }
    _ = IxPush(mut self.t, h, slot, k, v)
}

/// Sets k's value to v and returns the old value, or none when k was
/// absent; k's place is as Set gives it. A present k is released with a, as
/// Set releases it. OutOfMemory as Set. Expected O(1); growth as Set.
export HeapIndexMap[K, V].Replace(
    mut self,
    a: &Alloc,
    k: K into self,
    v: V into self,
): OutOfMemory!?V {
    h := IxHash(&self.t, &k)
    r := IxLookup(&self.t, h, &k)
    if r.at >= 0 {
        old := Replace(SlotMut(IxValAt(self.t.slots, r.at), 0), v)
        CollRelease(k, a)
        return some(old)
    }
    slot := self.Room(a, h, r.free, "HeapIndexMap.Replace")
    if slot < 0 {
        fail OutOfMemory
    }
    _ = IxPush(mut self.t, h, slot, k, v)
    return none
}

/// The value for k, writable, inserting v last first when k is absent. When
/// k is present the given k and v are released with a, as Set releases
/// them. OutOfMemory as Set. Expected O(1); growth as Set.
export HeapIndexMap[K, V].Ensure(
    mut self,
    a: &Alloc,
    k: K into self,
    v: V into self,
): OutOfMemory!mut V from self {
    h := IxHash(&self.t, &k)
    r := IxLookup(&self.t, h, &k)
    if r.at >= 0 {
        CollRelease(k, a)
        CollRelease(v, a)
        return SlotMut(IxValAt(self.t.slots, r.at), 0)
    }
    slot := self.Room(a, h, r.free, "HeapIndexMap.Ensure")
    if slot < 0 {
        fail OutOfMemory
    }
    p := IxPush(mut self.t, h, slot, k, v)
    return SlotMut(IxValAt(self.t.slots, p), 0)
}

/// Removes k and returns its value, or none when k is absent; the other
/// entries keep their order. The stored key is dropped, so a linear K
/// panics (code 8). Expected O(1); allocates nothing and frees nothing.
export HeapIndexMap[K, V].Remove(mut self, k: &K): ?V {
    p := IxFind(&self.t, IxHash(&self.t, k), k)
    if p < 0 {
        return none
    }
    if raw.IsLinear[K]() {
        raw.Fail(8, "HeapIndexMap.Remove would drop a linear key")
    }
    IxSlot(key, value) := IxTake(mut self.t, p)
    Drop(key)
    return some(value)
}

/// The number of entries. O(1).
export HeapIndexMap[K, V].Len(&self): int {
    return self.t.live
}

/// Capacity in positions, including removed positions until the next
/// packing or growth. O(1), no allocation.
export HeapIndexMap[K, V].Cap(&self): int {
    return self.t.cap
}

/// Makes room for n more new keys as IndexMap.Reserve does, with the
/// same costs and errors. Only growth checks the allocator (code 12 for
/// a mismatch). It frees the old arrays on success, the partial arrays
/// on failure. A pack in place uses no allocator.
export HeapIndexMap[K, V].Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void {
    c := try IxReserveCap(&self.t, n, "HeapIndexMap.Reserve: negative count")
    if c > self.t.cap {
        OwnerCheck(a, self.owner, "HeapIndexMap.Reserve")
    }
    if c > 0 && !IxRepack(mut self.t, a, true, c) {
        fail OutOfMemory
    }
}

/// An iterator over the entries in insertion order. O(1); a full walk as
/// IndexMap.Iter's.
export HeapIndexMap[K, V].Iter(&self): IndexMapIter[K, V] {
    return IndexMapIter[K, V](t: &self.t, i: 0)
}

/// A mutable iterator over the entries in insertion order, yielding
/// `(key: &K, value: mut V)` for each entry once. O(1); a full walk as
/// IndexMap.Iter's.
export HeapIndexMap[K, V].IterMut(mut self): IndexMapIterMut[K, V] from self {
    return IndexMapIterMut[K, V](
        hashes: self.t.hashes,
        slots: self.t.slots,
        i: self.t.first,
        n: self.t.n,
        mk: [],
        mv: [],
    )
}

/// Releases every key and value with a, in insertion order (their Free, or
/// a drop; a linear one that is not Free panics, code 11), then frees the
/// arrays. An a that is not the map's allocator panics (code 12). O(1) when
/// neither K nor V has anything to release; else every used position is
/// read, plus the contents' own Free.
impl[K: Hash + Eq, V] Free for HeapIndexMap[K, V] {
    Free(self, a: &Alloc) {
        HeapIndexMap(t, owner, mk, mv) := self
        OwnerCheck(a, owner, "HeapIndexMap.Free")
        Drop(mk)
        Drop(mv)
        if CollNeedsRelease[K]() || CollNeedsRelease[V]() {
            for p in t.first..t.n {
                if *SlotRef(t.hashes, p) != 0 {
                    IxSlot(key, value) := SlotRead(t.slots, p)
                    CollRelease(key, a)
                    CollRelease(value, a)
                }
            }
        }
        IxFreeArrays(&t, a)
    }
}

/// Frees the arrays of an empty map, with the map's own allocator a. Panics
/// (code 11) when the map still holds an entry, and (code 12) when a is not
/// the map's allocator. It ends a map whose contents are linear and not
/// Free, after every entry is removed. O(1).
export HeapIndexMap[K, V].FreeEmpty(self, a: &Alloc) {
    if self.t.live > 0 {
        raw.Fail(11, "HeapIndexMap.FreeEmpty of a non-empty map")
    }
    HeapIndexMap(t, owner, mk, mv) := self
    OwnerCheck(a, owner, "HeapIndexMap.FreeEmpty")
    Drop(mk)
    Drop(mv)
    IxFreeArrays(&t, a)
}

/// Hands every key and value to release, in insertion order, then frees the
/// arrays with the map's own allocator a (code 12 when it is another).
/// release may capture and must consume its arguments. Every used position
/// is read, plus Len() calls of release.
export HeapIndexMap[K, V].FreeEach(self, a: &Alloc, const release: fn(K, V)) {
    HeapIndexMap(t, owner, mk, mv) := self
    OwnerCheck(a, owner, "HeapIndexMap.FreeEach")
    Drop(mk)
    Drop(mv)
    for p in t.first..t.n {
        if *SlotRef(t.hashes, p) != 0 {
            IxSlot(key, value) := SlotRead(t.slots, p)
            release(key, value)
        }
    }
    IxFreeArrays(&t, a)
}
