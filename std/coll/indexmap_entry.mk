// Why: when a lookup key lives in scratch, only the first occurrence
// should need a lasting key and a new value.
// What: IndexMap.Entry and HeapIndexMap.Entry, and the Found, Value and
// Insert methods of IndexMapEntry and HeapIndexMapEntry.
// How: the entry borrows the map exclusively and keeps the probe key,
// hash and position. Insert checks the supplied key against the probe
// key once. IxRoom only needs a new empty slot if it rebuilt the index.

import std.raw

/// A lookup in an IndexMap. The entry borrows the map mutably and the
/// search key until the entry and any values borrowed from it expire.
export view struct IndexMapEntry[K: Hash + Eq, V] {
    map: mut IndexMap[K, V]
    key: &K
    hash: u64
    at: int
    free: int
}

/// A lookup in a HeapIndexMap, borrowing the map mutably and the search
/// key for as long as the entry or a value from it is in use.
export view struct HeapIndexMapEntry[K: Hash + Eq, V] {
    map: mut HeapIndexMap[K, V]
    key: &K
    hash: u64
    at: int
    free: int
}

/// Finds k or the place to insert an equal key. One hash and one lookup,
/// expected O(1), worst O(capacity). Allocates nothing.
export IndexMap[K, V].Entry(mut self, k: &K): IndexMapEntry[K, V] from self, k {
    hash := IxHash(&self.t, k)
    r := IxLookup(&self.t, hash, k)
    return IndexMapEntry[K, V](map: self, key: k, hash, at: r.at, free: r.free)
}

/// Whether this key is present, including after a successful Insert. O(1).
export IndexMapEntry[K, V].Found(&self): bool {
    return self.at >= 0
}

/// The value, writable in place, or none on a miss. O(1), no allocation.
export IndexMapEntry[K, V].Value(mut self): ?mut V from self {
    if self.at < 0 {
        return none
    }
    return some(SlotMut(IxValAt(self.map.t.slots, self.at), 0))
}

/// Appends k and v and returns the stored value, writable. Panics for
/// a present key or a k unequal to the search key. A linear key or
/// value is E0701. On OutOfMemory the caller keeps both inputs and can
/// retry on the same entry. One Eq and no new hash, expected amortized
/// O(1) with packing and arena growth as for Set.
export IndexMapEntry[K, V].Insert(
    mut self,
    k: K into self,
    v: V into self,
): OutOfMemory!mut V from self {
    if self.at >= 0 {
        raw.Fail(8, "IndexMapEntry.Insert of a present key")
    }
    if !k.Eq(self.key) {
        raw.Fail(8, "IndexMapEntry.Insert of another key")
    }
    IxNoLinear[K, V]("IndexMapEntry.Insert of a linear key or value")
    slot := IxRoom(mut self.map.t, self.map.alloc, false, self.hash, self.free)
    if slot < 0 {
        fail OutOfMemory
    }
    self.at = IxPush(mut self.map.t, self.hash, slot, k, v)
    return SlotMut(IxValAt(self.map.t.slots, self.at), 0)
}

/// Finds k or the place to insert an equal key. One hash and one lookup,
/// expected O(1), worst O(capacity). Allocates nothing.
export HeapIndexMap[K, V].Entry(mut self, k: &K): HeapIndexMapEntry[K, V] from self, k {
    hash := IxHash(&self.t, k)
    r := IxLookup(&self.t, hash, k)
    return HeapIndexMapEntry[K, V](map: self, key: k, hash, at: r.at, free: r.free)
}

/// Whether this key is present, including after a successful Insert. O(1).
export HeapIndexMapEntry[K, V].Found(&self): bool {
    return self.at >= 0
}

/// The value, writable in place, or none on a miss. O(1), no allocation.
export HeapIndexMapEntry[K, V].Value(mut self): ?mut V from self {
    if self.at < 0 {
        return none
    }
    return some(SlotMut(IxValAt(self.map.t.slots, self.at), 0))
}

/// Appends k and v and returns the stored value, writable. Panics (code 8)
/// for a present key or a k unequal to the search key. Both inputs may
/// be linear. On OutOfMemory the caller keeps both and can retry on the
/// same entry. One Eq and no new hash, expected amortized O(1). Only
/// growth checks a (code 12 for a mismatch) and allocates as for Set.
export HeapIndexMapEntry[K, V].Insert(
    mut self,
    a: &Alloc,
    k: K into self,
    v: V into self,
): OutOfMemory!mut V from self {
    if self.at >= 0 {
        raw.Fail(8, "HeapIndexMapEntry.Insert of a present key")
    }
    if !k.Eq(self.key) {
        raw.Fail(8, "HeapIndexMapEntry.Insert of another key")
    }
    slot := self.map.Room(a, self.hash, self.free, "HeapIndexMapEntry.Insert")
    if slot < 0 {
        fail OutOfMemory
    }
    self.at = IxPush(mut self.map.t, self.hash, slot, k, v)
    return SlotMut(IxValAt(self.map.t.slots, self.at), 0)
}
