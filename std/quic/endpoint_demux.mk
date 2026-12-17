// Why: a server endpoint needs to route incoming connection IDs to live
// slots without scanning its connections.
//
// What: DemuxEntry and DemuxTable, mapping a CID to a slot and generation.
//
// How: seed-randomized open addressing with tombstones for removed IDs;
// rehashing rebuilds the probe chains and clears tombstones.

// Slot state in open-addressing DemuxTable.
const DemuxEmpty: u8 = 0
const DemuxUsed: u8 = 1
const DemuxTomb: u8 = 2

struct DemuxEntry {
    state: u8
    cid: Cid
    conn_idx: int
    conn_gen: u32
}

// Seed-randomized open-addressing hash table mapping CIDs to (conn_idx, conn_gen).
// Linear: owns HeapList[DemuxEntry].
linear struct DemuxTable {
    seed: u64
    entries: HeapList[DemuxEntry]
    used: int
    tombs: int
}

DemuxTable.New(a: &Alloc, seed: u64): OutOfMemory!DemuxTable {
    var entries := HeapList[DemuxEntry].New(a)
    onerr entries.Free(a)
    empty := DemuxEntry(state: DemuxEmpty, conn_idx: -1, ..zero)
    for _ in 0..128 {
        try entries.Push(a, empty)
    }
    return DemuxTable(seed, entries, used: 0, tombs: 0)
}

DemuxTable.Free(self, a: &Alloc) {
    DemuxTable(entries, ..) := self
    entries.Free(a)
}

DemuxHash(seed: u64, cid: &Cid): u64 {
    var h := seed ^ 0x9e3779b97f4a7c15
    h = h ^ Cast[u64](cid.n)
    for i in 0..cid.n {
        h = (h ^ Cast[u64](cid.b[i])) *% 0xbf58476d1ce4e5b9
        h = h ^ (h >> 27)
    }
    h = (h ^ (h >> 30)) *% 0x94d049bb133111eb
    return h ^ (h >> 31)
}

DemuxTable.Rehash(mut self, a: &Alloc, new_cap: int): OutOfMemory!void {
    var old := HeapList[DemuxEntry].New(a)
    onerr old.Free(a)
    cur := self.entries.Items()
    for i in 0..cur.Len() {
        try old.Push(a, cur[i])
    }
    self.entries.Clear()
    empty := DemuxEntry(state: DemuxEmpty, conn_idx: -1, ..zero)
    for _ in 0..new_cap {
        self.entries.Push(a, empty) else err {
            old.Free(a)
            fail err
        }
    }
    mask := new_cap - 1
    nitems := self.entries.ItemsMut()
    old_items := old.Items()
    var count := 0
    for i in 0..old_items.Len() {
        if old_items[i].state == DemuxUsed {
            var idx := Cast[int](DemuxHash(self.seed, &old_items[i].cid) & Cast[u64](mask))
            for nitems[idx].state == DemuxUsed {
                idx = (idx + 1) & mask
            }
            nitems[idx] = old_items[i]
            count += 1
        }
    }
    old.Free(a)
    self.used = count
    self.tombs = 0
}

// Looks up cid in the table, returning (conn_idx, conn_gen) or none. O(1) expected.
DemuxTable.Lookup(&self, cid: &Cid): ?(idx: int, gen_: u32) {
    cap := self.entries.Len()
    if cap == 0 {
        return none
    }
    mask := cap - 1
    var pos := Cast[int](DemuxHash(self.seed, cid) & Cast[u64](mask))
    items := self.entries.Items()
    for _ in 0..cap {
        st := items[pos].state
        if st == DemuxEmpty {
            return none
        }
        if st == DemuxUsed && CidEqual(&items[pos].cid, cid) {
            return some((idx: items[pos].conn_idx, gen_: items[pos].conn_gen))
        }
        pos = (pos + 1) & mask
    }
    return none
}

// Inserts or updates cid -> (conn_idx, conn_gen). O(1) amortized.
DemuxTable.Insert(mut self, a: &Alloc, cid: &Cid, conn_idx: int, conn_gen: u32): OutOfMemory!void {
    cap := self.entries.Len()
    if (self.used + self.tombs + 1) * 10 >= cap * 7 {
        target := if self.used * 2 >= cap { cap * 2 } else { cap }
        try self.Rehash(a, target)
    }
    ncap := self.entries.Len()
    mask := ncap - 1
    var pos := Cast[int](DemuxHash(self.seed, cid) & Cast[u64](mask))
    var first_tomb := -1
    items := self.entries.ItemsMut()
    for _ in 0..ncap {
        st := items[pos].state
        if st == DemuxEmpty {
            dst := if first_tomb >= 0 { first_tomb } else { pos }
            if items[dst].state == DemuxTomb {
                self.tombs -= 1
            }
            items[dst] = DemuxEntry(state: DemuxUsed, cid: *cid, conn_idx, conn_gen)
            self.used += 1
            return
        }
        if st == DemuxUsed && CidEqual(&items[pos].cid, cid) {
            items[pos].conn_idx = conn_idx
            items[pos].conn_gen = conn_gen
            return
        }
        if st == DemuxTomb && first_tomb < 0 {
            first_tomb = pos
        }
        pos = (pos + 1) & mask
    }
}

// Removes cid from the table if present. O(1) expected.
DemuxTable.Remove(mut self, cid: &Cid) {
    cap := self.entries.Len()
    if cap == 0 {
        return
    }
    mask := cap - 1
    var pos := Cast[int](DemuxHash(self.seed, cid) & Cast[u64](mask))
    items := self.entries.ItemsMut()
    for _ in 0..cap {
        st := items[pos].state
        if st == DemuxEmpty {
            return
        }
        if st == DemuxUsed && CidEqual(&items[pos].cid, cid) {
            items[pos].state = DemuxTomb
            self.used -= 1
            self.tombs += 1
            return
        }
        pos = (pos + 1) & mask
    }
}
