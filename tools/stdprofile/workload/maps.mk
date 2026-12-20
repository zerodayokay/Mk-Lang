// Why: extra probes, repeated copies and tombstone growth can all
// leave the final answer unchanged.
// What: existing-key updates, remove/insert cycles and global uniq.
// How: count Hash and Eq at the key boundary, table growth at each
// operation and line copies only at the call that retains a new key.

import std.coll
import std.mem

struct Probe {
    id: int
    hashes: &Cell[int]
    equal: &Cell[int]
}

impl Hash for Probe {
    Hash(&self, h: mut Hasher) {
        self.hashes.Store(self.hashes.Load() + 1)
        h.U64(Cast[u64](self.id))
    }
}

impl Eq for Probe {
    Eq(&self, other: &Probe): bool {
        self.equal.Store(self.equal.Load() + 1)
        return self.id == other.id
    }
}

Hits(w: mut Writer): WriteError|OutOfMemory!void {
    hashes := Cell[int].New(0)
    equal := Cell[int].New(0)
    var space: [65536]u8 = Zero()
    fixed := mem.Fixed.New(mut space[..])
    c := mem.Counting.New(fixed.Alloc())
    a := c.Alloc()
    var m := HeapMap[Probe, int].New(a)
    onerr m.Free(a)
    try m.Reserve(a, 128)
    for id in 0..128 {
        try m.Set(a, Probe(id, hashes: &hashes, equal: &equal), id)
    }
    hashes.Store(0)
    equal.Store(0)
    begin := Start.Now(&c)
    var growth := 0
    var sum := 0
    for i in 0..8192 {
        capacity := m.Cap()
        k := Probe(id: i % 128, hashes: &hashes, equal: &equal)
        var entry := m.Entry(&k)
        n := entry.Value().Must()
        *n += 1
        sum += *n
        if m.Cap() > capacity { growth += 1 }
    }
    try Print(w, "hits items=8192 checksum={sum} hashes={h} equal={e} growth={growth}", (
        sum, h: hashes.Load(), e: equal.Load(), growth,
    ))
    try Retained(w, &c, begin)
    m.Free(a)
    try After(w, &c)
}

Churn(w: mut Writer): WriteError|OutOfMemory!void {
    hashes := Cell[int].New(0)
    equal := Cell[int].New(0)
    var space: [65536]u8 = Zero()
    fixed := mem.Fixed.New(mut space[..])
    c := mem.Counting.New(fixed.Alloc())
    a := c.Alloc()
    var m := coll.HeapIndexMap[Probe, int].New(a)
    onerr m.Free(a)
    try m.Reserve(a, 128)
    for id in 0..64 {
        try m.Set(a, Probe(id, hashes: &hashes, equal: &equal), id)
    }
    hashes.Store(0)
    equal.Store(0)
    begin := Start.Now(&c)
    var growth := 0
    var sum := 0
    for id in 0..4096 {
        capacity := m.Cap()
        old := Probe(id, hashes: &hashes, equal: &equal)
        sum += m.Remove(&old).Must()
        next := Probe(id: id + 64, hashes: &hashes, equal: &equal)
        var entry := m.Entry(&next)
        _ = try entry.Insert(a, next, id + 64)
        if m.Cap() > capacity { growth += 1 }
    }
    for pair in m.Iter() {
        sum += *pair.value
    }
    try Print(w, "churn items=4096 checksum={sum} hashes={h} equal={e} growth={growth}", (
        sum, h: hashes.Load(), e: equal.Load(), growth,
    ))
    try Retained(w, &c, begin)
    m.Free(a)
    try After(w, &c)
}

// Follow Textkit's case-sensitive global path. A hit keeps the original
// key. Count the byte length passed to Dup on the eight misses.
Unique(w: mut Writer): WriteError|OutOfMemory!void {
    var space: [65536]u8 = Zero()
    fixed := mem.Fixed.New(mut space[..])
    c := mem.Counting.New(fixed.Alloc())
    var ar := try Arena.NewIn(c.Alloc())
    onerr ar.Free()
    try CountLines(w, &ar, &c)
    ar.Free()
    try After(w, &c)
}

CountLines(w: mut Writer, ar: &Arena, c: &mem.Counting): WriteError|OutOfMemory!void {
    var m := coll.IndexMap[str, int].New(ar)
    try m.Reserve(8)
    lines := ["birch", "oak", "elm", "松", "maple", "beech", "aspen", "pear"]
    begin := Start.Now(c)
    var copied := 0
    for i in 0..8192 {
        line := lines[i % lines.Len()]
        var entry := m.Entry(&line)
        if n := entry.Value() {
            *n += 1
            continue
        }
        held := try ar.Dup(line)
        copied += held.Len()
        _ = try entry.Insert(held, 1)
    }
    var sum := 0
    for pair in m.Iter() {
        sum += pair.key.Len() * *pair.value
    }
    try Print(
        w,
        "unique items=8192 checksum={sum} copied={copied} keys={keys}",
        (sum, copied, keys: m.Len()),
    )
    try Retained(w, c, begin)
}
