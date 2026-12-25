// Why: equal results alone cannot show a repeated hash, a second lookup
// or a copy retained from scratch.
// What: IndexMap and HeapIndexMap entry, reservation and hashing tests.
// How: count Hash and Eq on one collision chain, compare stored hashes
// with Map's and exercise growth, in-place packing and ownership.

import std.core
import std.mem

struct ImProbe {
    id: int
    hashes: &Cell[int]
    calls: &Cell[int]
}

impl Hash for ImProbe {
    Hash(&self, h: mut Hasher) {
        self.hashes.Store(self.hashes.Load() + 1)
        h.U64(7)
    }
}

impl Eq for ImProbe {
    Eq(&self, other: &ImProbe): bool {
        self.calls.Store(self.calls.Load() + 1)
        return self.id == other.id
    }
}

ImProbe.Check(&self, h: int, eq: int) {
    Assert(self.hashes.Load() == h && self.calls.Load() == eq)
    self.hashes.Store(0)
    self.calls.Store(0)
}

test "IndexMap.Entry hashes once and never repeats a collision chain" (sys: &System) {
    seed := HashKey.Of(0, 0)
    hashes := Cell[int].New(0)
    calls := Cell[int].New(0)
    var ar := try Arena.New(sys.heap)
    defer ar.Free()
    a := ar.Alloc()
    for keyed in [false, true] {
        var r := if keyed {
            IndexMap[ImProbe, int].NewKeyed(&ar, seed)
        } else {
            IndexMap[ImProbe, int].New(&ar)
        }
        var m := if keyed {
            HeapIndexMap[ImProbe, int].NewKeyed(a, seed)
        } else {
            HeapIndexMap[ImProbe, int].New(a)
        }
        defer m.Free(a)
        for id in 0..17 {
            if id == 16 {
                // Each table is full. Remove half and force an in-place pack.
                for i in 0..8 {
                    k := ImProbe(id: i, hashes: &hashes, calls: &calls)
                    Assert(r.Remove(&k).Must() == i && m.Remove(&k).Must() == i)
                    k.Check(2, 2)
                }
            }
            k := ImProbe(id, hashes: &hashes, calls: &calls)
            n := r.Len()
            var e := r.Entry(&k)
            Assert(!e.Found() && e.Value().IsNone())
            k.Check(1, n)
            *(try e.Insert(k, id + 1)) -= 1
            Assert(e.Found() && *e.Value().Must() == id)
            k.Check(0, 1)
            var f := m.Entry(&k)
            Assert(!f.Found() && f.Value().IsNone())
            k.Check(1, n)
            *(try f.Insert(a, k, id + 1)) -= 1
            Assert(f.Found() && *f.Value().Must() == id)
            k.Check(0, 1)
            var h := m.Entry(&k)
            Assert(h.Found() && *h.Value().Must() == id)
            k.Check(1, n + 1)
            var j := r.Entry(&k)
            Assert(j.Found() && *j.Value().Must() == id)
            k.Check(1, n + 1)
        }
        Assert(m.Cap() == 16 && r.Cap() == 16 && m.Len() == 9 && r.Len() == 9)
        try m.Reserve(a, 100)
        try r.Reserve(100)
        Assert(hashes.Load() == 0 && calls.Load() == 0)
        var it := r.Iter()
        var expected := 8
        for (key, value) in m.Iter() {
            p := it.Next().Must()
            Assert(key.id == expected && *value == expected && p.key.id == expected && *p.value == expected)
            expected += 1
        }
        Assert(expected == 17 && it.Next().IsNone())
    }
}

test "IndexMap.Entry uses Map hashes including the zero key" (sys: &System) {
    a := sys.heap.Alloc()
    fixed := Map[str, int].New(sys.arena)
    plain := IndexMap[str, int].New(sys.arena)
    heap := HeapIndexMap[str, int].New(a)
    defer heap.Free(a)
    for seed in [HashKey.Of(0, 0), HashKey.Of(13, 17)] {
        reference := Map[str, int].NewKeyed(sys.arena, seed)
        var r := IndexMap[str, int].NewKeyed(sys.arena, seed)
        var m := HeapIndexMap[str, int].NewKeyed(a, seed)
        defer m.Free(a)
        for k in ["", "oak", "elm", "longer than sixteen bytes", "oak leaf"] {
            i := r.Len()
            var e := r.Entry(&k)
            _ = try e.Insert(k, i)
            try m.Set(a, k, i)
            expected := reference.KeyHash(&k) | IxLive
            unkeyed := fixed.KeyHash(&k) | IxLive
            Assert(expected != unkeyed)
            Assert(IxHash(&plain.t, &k) == unkeyed && IxHash(&heap.t, &k) == unkeyed)
            Assert(*SlotRef(r.t.hashes, i) == expected && *SlotRef(m.t.hashes, i) == expected)
        }
        var i := 0
        for (key, value) in r.IterMut() {
            Assert(*value == i && *m.Get(key).Must() == i)
            *value += 1
            i += 1
        }
        Assert(i == 5 && *r.Get(&"oak").Must() == 2)
    }
}

test "IndexMap.Entry zero-size keys and values still have one position" (sys: &System) {
    f := mem.Failing.New(sys.heap.Alloc(), -1)
    a := f.Alloc()
    var m := HeapIndexMap[ImUnit, ImUnit].NewKeyed(a, HashKey.Of(3, 4))
    defer m.Free(a)
    var r := IndexMap[ImUnit, ImUnit].New(sys.arena)
    k := ImUnit()
    for _ in 0..32 {
        var e := r.Entry(&k)
        var h := m.Entry(&k)
        Assert(!e.Found() && !h.Found())
        _ = try e.Insert(k, k)
        _ = try h.Insert(a, k, k)
        Assert(e.Value().IsSome() && h.Value().IsSome())
        Assert(r.Entry(&k).Found() && m.Entry(&k).Found())
        Assert(r.Remove(&k).IsSome() && m.Remove(&k).IsSome())
    }
    Assert(m.Len() == 0 && r.Len() == 0 && f.Requests() == 2)
}

struct ImSeen {
    line: str
    count: int
}

test "IndexMap.Entry accepts a scratch probe and retains only the first spelling" (sys: &System) {
    var scratch := try Arena.New(sys.heap)
    defer scratch.Free()
    var ar := try Arena.New(sys.heap)
    defer ar.Free()
    var m := IndexMap[str, ImSeen].NewKeyed(&ar, HashKey.Of(5, 6))
    var held := 0
    for i in 0..4096 {
        key := try scratch.Dup(["elm", "oak"][i % 2])
        line := try scratch.Dup(if i < 2 { ["Elm", "Oak"][i] } else { key })
        var e := m.Entry(&key)
        if hit := e.Value() {
            hit.count += 1
        } else {
            text := try ar.Dup(line)
            _ = try e.Insert(try ar.Dup(key), ImSeen(line: text, count: 1))
        }
        scratch.Reset()
        if i == 1 {
            held = core.ArenaHeld(&ar)
        }
        if i > 1 {
            Assert(core.ArenaHeld(&ar) == held)
        }
    }
    Assert(m.Len() == 2)
    var iter := m.Iter()
    for first in ["Elm", "Oak"] {
        x := iter.Next().Must().value
        Assert(x.line == first && x.count == 2048)
    }
    try sys.Print("durable arena after 2 and 4096 lines, {held} bytes\n", (held))
}

test "IndexMap.Entry releases heap-owned keys and values once after growth" (sys: &System) {
    c := mem.Counting.New(sys.heap.Alloc())
    a := c.Alloc()
    var m := HeapIndexMap[ImKey, CrRes].NewKeyed(a, HashKey.Of(1, 2))
    onerr m.Free(a)
    for i in 0..40 {
        probe := ImKey(id: i, name: HeapText.New(a))
        defer probe.Free(a)
        var e := m.Entry(&probe)
        k := try ImNewKey(a, i)
        v := CrNewRes(a, i) else {
            k.Free(a)
            fail OutOfMemory
        }
        _ = e.Insert(a, k, v) else {
            k.Free(a)
            v.Free(a)
            fail OutOfMemory
        }
        Assert(e.Value().Must().id == i)
    }
    try m.Reserve(a, 100)
    for (key, value) in m.Iter() {
        Assert(key.id == value.id && key.name.Str().Len() == (key.id + 9) % 50)
    }
    m.Free(a)
    Assert(c.Live() == 0 && c.Bytes() == 0)
}

ImTooLarge(m: mut HeapIndexMap[int, int], a: &Alloc, n: int): bool {
    m.Reserve(a, n) else return true
    return false
}

ImArenaTooLarge(m: mut IndexMap[int, int], n: int): bool {
    m.Reserve(n) else return true
    return false
}

test "IndexMap.Entry reservations pack holes and reject overflow without a request" (sys: &System) {
    f := mem.Failing.NewFrom(sys.heap.Alloc(), 3)
    a := f.Alloc()
    var m := HeapIndexMap[int, int].New(a)
    defer m.Free(a)
    var r := IndexMap[int, int].New(sys.arena)
    try m.Reserve(a, 0)
    try r.Reserve(0)
    Assert(m.Cap() == 0 && r.Cap() == 0 && f.Requests() == 0)
    try m.Reserve(a, 257)
    try r.Reserve(257)
    Assert(m.Cap() == 512 && r.Cap() == 512 && f.Requests() == 3)
    for k in 0..512 {
        var h := m.Entry(&k)
        var e := r.Entry(&k)
        _ = try h.Insert(a, k, 10 * k)
        _ = try e.Insert(k, 10 * k)
    }
    // A single hole would trigger automatic growth. Reserve can recover it.
    Assert(m.Remove(&1).Must() == 10 && r.Remove(&1).Must() == 10)
    try {
        m.Reserve(a, 1)
        r.Reserve(1)
        m.Set(a, 1, 10)
        r.Set(1, 10)
    }
    for n in [IxMaxCap - 511, IxMaxCap, MaxBytes] {
        Assert(ImTooLarge(mut m, a, n) && ImArenaTooLarge(mut r, n))
    }
    Assert(m.Cap() == 512 && r.Cap() == 512 && f.Requests() == 3)
    var it := r.Iter()
    var i := 0
    for (key, value) in m.Iter() {
        x := it.Next().Must()
        expected := if i == 0 { 0 } else if i == 511 { 1 } else { i + 1 }
        Assert(*key == expected && *value == 10 * expected && *x.key == expected && *x.value == *value)
        i += 1
    }
    Assert(i == 512 && it.Next().IsNone())
}

// Run the same keyed inserts, compaction and re-insertion at compile
// time and at run time. The heap form uses the arena's allocator here.
ImEvalEntries(ar: &Arena): OutOfMemory!int {
    a := ar.Alloc()
    seed := HashKey.Of(7, 11)
    var r := IndexMap[int, int].NewKeyed(ar, seed)
    var m := HeapIndexMap[int, int].NewKeyed(a, seed)
    defer m.Free(a)
    try r.Reserve(8)
    try m.Reserve(a, 8)
    for i in 0..8 {
        var h := m.Entry(&i)
        var e := r.Entry(&i)
        _ = try h.Insert(a, i, i + 1)
        _ = try e.Insert(i, i + 1)
    }
    for i in 0..4 {
        _ = m.Remove(&i).Must()
        _ = r.Remove(&i).Must()
    }
    for i in 0..10 {
        var h := m.Entry(&i)
        var e := r.Entry(&i)
        if h.Found() {
            *h.Value().Must() += i
            *e.Value().Must() += i
        } else {
            _ = try h.Insert(a, i, 10 * i)
            _ = try e.Insert(i, 10 * i)
        }
    }
    d := ImIntDigest(r.Iter())
    Assert(d == ImIntDigest(m.Iter()) && m.Cap() == 16 && r.Cap() == 16)
    return d
}

const ImEntryDigest = ImEvalEntries(EvalArena()).Must()

test "IndexMap.Entry keyed maps agree at compile time and run time" (sys: &System) {
    Assert(ImEntryDigest == try ImEvalEntries(sys.arena))
}
