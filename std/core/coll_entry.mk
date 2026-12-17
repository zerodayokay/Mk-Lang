// Why: a get-or-insert whose value is costly to make, or must not be made
// when the key is present, either hashes twice (Get, then Set) or builds a
// value that Ensure throws away; and a caller that already holds a key's
// hash wants a lookup that does not compute it again.
//
// What: MapEntry, HeapMapEntry and TextMapEntry with Found, Value and
// Insert; Map.Entry, HeapMap.Entry and TextMap.Entry, which make them;
// and the hashed lookups Map.KeyHash, Map.GetHashed, HeapMap.KeyHash,
// HeapMap.GetHashed, TextMap.KeyHash and TextMap.GetHashed.
//
// How: Entry hashes the key and probes the table once, and keeps the hash,
// the slot of the present key and the first free slot on its probe path.
// The entry borrows the map mutably, so the table cannot change while it
// lives and the slots stay valid. Insert places the key with the kept hash
// (TablePlace, which may rehash in place or grow before it claims a slot),
// so the key is never hashed again, and records the slot, so the entry then
// finds the key. The entry borrows the key it was made with and Insert
// compares the key it is given with it, one Eq: a different key would sit
// where no lookup of it probes. GetHashed probes with a hash from KeyHash;
// any other hash finds k or nothing, never another key's value, since a
// slot's key is still compared with k.

import std.raw

/// A slot of a Map for one key, made by Map.Entry: the key's value when it
/// is present, or the place it goes. While it lives it borrows the map
/// mutably and the key it was made with, so the map cannot change under it.
export view struct MapEntry[K: Hash + Eq, V] {
    map: mut Table[K, V]
    alloc: &Alloc
    key: &K
    hash: u64
    at: int
    free: int
}

/// A slot of a HeapMap for one key, made by HeapMap.Entry: the key's value
/// when it is present, or the place it goes. While it lives it borrows the
/// map mutably and the key it was made with, so the map cannot change under
/// it.
export view struct HeapMapEntry[K: Hash + Eq, V] {
    map: mut Table[K, V]
    owner: *Alloc
    key: &K
    hash: u64
    at: int
    free: int
}

/// A slot of a TextMap for one key, made by TextMap.Entry: the key's value
/// when it is present, or the place it goes. While it lives it borrows the
/// map mutably and the key's text, so the map cannot change under it.
export view struct TextMapEntry[V] {
    map: mut Table[TextKey, V]
    owner: *Alloc
    key: str
    probe: TextKey
    hash: u64
    at: int
    free: int
}

/// The entry for k: its value when k is present, else the place k goes.
/// Hashes k and probes once; Found, Value and Insert do neither again.
/// Expected O(1); allocates nothing.
export Map[K, V].Entry(mut self, k: &K): MapEntry[K, V] from self, k {
    hash := TableHash(&self.t, k)
    r := TableLookup(&self.t, hash, k)
    return MapEntry[K, V](map: mut self.t, alloc: self.alloc, key: k, hash, at: r.at, free: r.free)
}

/// Whether the entry's key is present. O(1).
export MapEntry[K, V].Found(&self): bool {
    return self.at >= 0
}

/// The key's value, writable, or none when the key is absent; after an
/// Insert, the inserted value. The value borrows the entry, and so the
/// map. O(1); allocates nothing.
export MapEntry[K, V].Value(mut self): ?mut V from self {
    if self.at < 0 {
        return none
    }
    return some(SlotMut(ValueAt(self.map.slots, self.at), 0))
}

/// Inserts k with v at the entry's place and returns the value, writable;
/// the entry then finds it. k must equal the key the entry was made with,
/// and that key must be absent: either is a panic (code 8). The arena
/// frees the entries unconsumed, so a call with a linear K or V is E0701.
/// OutOfMemory when the table cannot grow, and then the caller still owns
/// k and v and the entry is unchanged. k is not hashed again: one Eq with
/// the entry's key. Expected O(1); growth is amortized O(1) and allocates
/// from the arena.
export MapEntry[K, V].Insert(
    mut self,
    k: K into self,
    v: V into self,
): OutOfMemory!mut V from self {
    if self.at >= 0 {
        raw.Fail(8, "MapEntry.Insert of a present key")
    }
    if !KeyEq(&k, self.key) {
        raw.Fail(8, "MapEntry.Insert of another key")
    }
    if raw.IsLinear[K]() || raw.IsLinear[V]() {
        raw.Fail(8, "MapEntry.Insert would store a linear value in an arena")
    }
    j := TablePlace(mut *self.map, self.alloc, false, self.hash, self.free)
    if j < 0 {
        fail OutOfMemory
    }
    SlotWrite(KeyAt(self.map.slots, j), 0, k)
    SlotWrite(ValueAt(self.map.slots, j), 0, v)
    self.at = j
    return SlotMut(ValueAt(self.map.slots, j), 0)
}

/// The map's hash of k, for GetHashed. A map made by NewKeyed hashes under
/// its own key, so the hash belongs to this map. Expected O(1) for a fixed
/// size key, O(k's bytes) for text; allocates nothing.
export Map[K, V].KeyHash(&self, k: &K): u64 {
    return TableHash(&self.t, k)
}

/// The value stored for k, or none, probing with hash, which must be this
/// map's KeyHash(k): another hash gives none or k's value, never another
/// key's. Expected O(1); allocates nothing and does not hash.
export Map[K, V].GetHashed(&self, hash: u64, k: &K): ?&V {
    i := TableFind(&self.t, hash, k)
    if i < 0 {
        return none
    }
    return some(SlotRef(ValueAt(self.t.slots, i), 0))
}

/// The entry for k: its value when k is present, else the place k goes.
/// Hashes k and probes once; Found, Value and Insert do neither again.
/// Expected O(1); allocates nothing.
export HeapMap[K, V].Entry(mut self, k: &K): HeapMapEntry[K, V] from self, k {
    hash := TableHash(&self.t, k)
    r := TableLookup(&self.t, hash, k)
    return HeapMapEntry[K, V](
        map: mut self.t,
        owner: self.owner,
        key: k,
        hash,
        at: r.at,
        free: r.free,
    )
}

/// Whether the entry's key is present. O(1).
export HeapMapEntry[K, V].Found(&self): bool {
    return self.at >= 0
}

/// The key's value, writable, or none when the key is absent; after an
/// Insert, the inserted value. The value borrows the entry, and so the
/// map. O(1); allocates nothing.
export HeapMapEntry[K, V].Value(mut self): ?mut V from self {
    if self.at < 0 {
        return none
    }
    return some(SlotMut(ValueAt(self.map.slots, self.at), 0))
}

/// Inserts k with v at the entry's place and returns the value, writable;
/// the entry then finds it. k must equal the key the entry was made with,
/// and that key must be absent: either is a panic (code 8). Nothing is
/// released, so K and V may be linear. OutOfMemory when the table cannot
/// grow, and then the caller still owns k and v and the entry is
/// unchanged. k is not hashed again: one Eq with the entry's key. Expected
/// O(1); growth is amortized O(1), checks that a is the map's allocator
/// (code 12) and allocates from a.
export HeapMapEntry[K, V].Insert(
    mut self,
    a: &Alloc,
    k: K into self,
    v: V into self,
): OutOfMemory!mut V from self {
    if self.at >= 0 {
        raw.Fail(8, "HeapMapEntry.Insert of a present key")
    }
    if !KeyEq(&k, self.key) {
        raw.Fail(8, "HeapMapEntry.Insert of another key")
    }
    if TablePlaceKind(&*self.map, self.free) == PlaceGrow {
        OwnerCheck(a, self.owner, "HeapMapEntry.Insert")
    }
    j := TablePlace(mut *self.map, a, true, self.hash, self.free)
    if j < 0 {
        fail OutOfMemory
    }
    SlotWrite(KeyAt(self.map.slots, j), 0, k)
    SlotWrite(ValueAt(self.map.slots, j), 0, v)
    self.at = j
    return SlotMut(ValueAt(self.map.slots, j), 0)
}

/// The map's hash of k, for GetHashed. A map made by NewKeyed hashes under
/// its own key, so the hash belongs to this map. Expected O(1) for a fixed
/// size key, O(k's bytes) for text; allocates nothing.
export HeapMap[K, V].KeyHash(&self, k: &K): u64 {
    return TableHash(&self.t, k)
}

/// The value stored for k, or none, probing with hash, which must be this
/// map's KeyHash(k): another hash gives none or k's value, never another
/// key's. Expected O(1); allocates nothing and does not hash.
export HeapMap[K, V].GetHashed(&self, hash: u64, k: &K): ?&V {
    i := TableFind(&self.t, hash, k)
    if i < 0 {
        return none
    }
    return some(SlotRef(ValueAt(self.t.slots, i), 0))
}

/// The entry for k: its value when k is present, else the place k goes.
/// Hashes k and probes once; Found, Value and Insert do neither again.
/// Expected O(1 + k.Len()); allocates nothing.
export TextMap[V].Entry(mut self, k: str): TextMapEntry[V] from self, k {
    p := TextProbe(&self.t, k)
    r := TableLookup(&self.t, p.hash, &p.key)
    return TextMapEntry[V](
        map: mut self.t,
        owner: self.owner,
        key: k,
        probe: p.key,
        hash: p.hash,
        at: r.at,
        free: r.free,
    )
}

/// Whether the entry's key is present. O(1).
export TextMapEntry[V].Found(&self): bool {
    return self.at >= 0
}

/// The key's value, writable, or none when the key is absent; after an
/// Insert, the inserted value. The value borrows the entry, and so the
/// map. O(1); allocates nothing.
export TextMapEntry[V].Value(mut self): ?mut V from self {
    if self.at < 0 {
        return none
    }
    return some(SlotMut(ValueAt(self.map.slots, self.at), 0))
}

/// Inserts the entry's key with v and returns the value, writable; the
/// entry then finds it. The key must be absent, else a panic (code 8).
/// OutOfMemory when copying the key or growing the table fails, and then
/// the caller still owns v and the entry is unchanged. The key is not
/// hashed again. Expected O(1 + the key's length); a key of 16 bytes or
/// more is copied into memory from a, a shorter one is kept in the table,
/// and a nonempty key or a growth checks that a is the map's allocator
/// (code 12).
export TextMapEntry[V].Insert(mut self, a: &Alloc, v: V into self): OutOfMemory!mut V from self {
    if self.at >= 0 {
        raw.Fail(8, "TextMapEntry.Insert of a present key")
    }
    j := TextKeySlot(
        mut *self.map,
        self.owner,
        a,
        self.hash,
        self.free,
        self.key,
        self.probe,
        "TextMapEntry.Insert",
    )
    if j < 0 {
        fail OutOfMemory
    }
    SlotWrite(ValueAt(self.map.slots, j), 0, v)
    self.at = j
    return SlotMut(ValueAt(self.map.slots, j), 0)
}

/// The map's hash of k, for GetHashed. A map made by NewKeyed hashes under
/// its own key, so the hash belongs to this map. O(k.Len()); allocates
/// nothing.
export TextMap[V].KeyHash(&self, k: str): u64 {
    return TextProbe(&self.t, k).hash
}

/// The value stored for k, or none, probing with hash, which must be this
/// map's KeyHash(k): another hash gives none or k's value, never another
/// key's. Expected O(1 + k.Len()) for the compare; allocates nothing and
/// does not hash.
export TextMap[V].GetHashed(&self, hash: u64, k: str): ?&V {
    key := TextKeyOf[V](k)
    i := TableFind(&self.t, hash, &key)
    if i < 0 {
        return none
    }
    return some(SlotRef(ValueAt(self.t.slots, i), 0))
}
