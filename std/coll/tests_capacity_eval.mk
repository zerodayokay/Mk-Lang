// Why: the capacity calls also run in compile-time evaluation, where memory
// keeps pointers and integers apart and a TextMap copies every key; what
// they leave there must equal what they leave natively.
// What: CpEvalDigest, a digest of HeapList, HeapMap, TextMap, HeapDeque,
// List, Map, Set and Deque after WithCapacity, Reserve, ShrinkToFit and
// Clear, and a test that its compile-time value equals its run-time value.
// How: the containers allocate from a bump heap over a local byte array, as
// std-coll_parity_test.go's fixture does, which never resizes in place and
// never frees, so every growth and shrink copies and the same code runs in
// both. The digest folds each Cap, Len and the contents in order. Helper
// names start with Cp, because every file of std/coll is one module.

import std.core
import std.raw

const CpEvalBytes = 65536
const CpEvalTable = core.AllocTable(alloc: CpEvalAlloc, resize: CpEvalResize, free: CpEvalFree)

// A bump heap over a caller's byte array: 16-byte units, the count in the
// first two bytes; never frees.
CpEvalAlloc(ctx: *u8, size: int, align: int): *u8 {
    unsafe "ctx is the digest's byte array" {
        used := int(raw.Read(ctx)) + int(raw.Read(raw.Offset(ctx, 1))) * 256
        units := (size + 15) / 16
        if 16 + (used + units) * 16 > CpEvalBytes {
            return raw.Null[u8]()
        }
        n := used + units
        raw.Write(ctx, Trunc[u8](n))
        raw.Write(raw.Offset(ctx, 1), Trunc[u8](n / 256))
        return raw.Offset(ctx, 16 + used * 16)
    }
}

CpEvalResize(ctx: *u8, p: *u8, old: int, new: int, align: int): bool {
    return false
}

CpEvalFree(ctx: *u8, p: *u8, size: int, align: int) {
}

CpFnv(h: u64, x: int): u64 {
    return (h ^ Trunc[u64](i64(x))) *% 1099511628211
}

// CpEvalHeap is the digest of the heap containers on a; small integers are
// the step that failed.
CpEvalHeap(a: &Alloc): u64 {
    var h: u64 = 14695981039346656037
    var l := HeapList[int].WithCapacity(a, 10) else {
        return 1
    }
    for i in 0..10 {
        l.Push(a, i * 7) else {
            l.Free(a)
            return 2
        }
    }
    l.Reserve(a, 30) else {
        l.Free(a)
        return 3
    }
    h = CpFnv(CpFnv(h, l.Cap()), l.Len())
    l.ShrinkToFit(a)
    h = CpFnv(h, l.Cap())
    for i in 0..l.Len() {
        h = CpFnv(h, l[i])
    }
    l.Free(a)
    var m := HeapMap[int, int].WithCapacity(a, 50) else {
        return 4
    }
    for i in 0..50 {
        m.Set(a, i * 7919 % 1009, i) else {
            m.Free(a)
            return 5
        }
    }
    for i in 0..20 {
        k := i * 7919 % 1009
        _ = m.Remove(&k)
    }
    m.Reserve(a, 20) else {
        m.Free(a)
        return 6
    }
    h = CpFnv(h, m.Cap())
    m.ShrinkToFit(a)
    h = CpFnv(CpFnv(h, m.Cap()), m.Len())
    for e in m.Iter() {
        h = CpFnv(CpFnv(h, *e.key), *e.value)
    }
    m.Clear()
    h = CpFnv(CpFnv(h, m.Cap()), m.Len())
    m.Free(a)
    var t := TextMap[int].WithCapacity(a, 20) else {
        return 7
    }
    keys := ["a", "fifteen bytes!!", "sixteen bytes!!!", "a key long enough to be copied", "k"]
    for i in 0..keys.Len() {
        t.Set(a, keys[i], i) else {
            t.Free(a)
            return 8
        }
    }
    t.ShrinkToFit(a)
    h = CpFnv(h, t.Cap())
    for e in t.Iter() {
        h = CpFnv(CpFnv(h, e.key.Len()), *e.value)
    }
    t.Clear(a)
    h = CpFnv(CpFnv(h, t.Cap()), t.Len())
    t.Free(a)
    var d := HeapDeque[int].WithCapacity(a, 8) else {
        return 9
    }
    for i in 0..5 {
        d.PushFront(a, -1 - i) else {
            d.Free(a)
            return 10
        }
    }
    for i in 0..2 {
        d.Push(a, i) else {
            d.Free(a)
            return 11
        }
    }
    d.Reserve(a, 20) else {
        d.Free(a)
        return 12
    }
    h = CpFnv(h, d.Cap())
    _ = d.PopFront()
    d.ShrinkToFit(a)
    h = CpFnv(h, d.Cap())
    for i in 0..d.Len() {
        h = CpFnv(h, *d.Get(i).Must())
    }
    d.Free(a)
    return h
}

// CpEvalArena is the digest of the arena containers in ar; small integers
// are the step that failed.
CpEvalArena(ar: &Arena): u64 {
    var h: u64 = 14695981039346656037
    var l := List[int].WithCapacity(ar, 6) else {
        return 1
    }
    for i in 0..4 {
        l.Push(i) else {
            return 2
        }
    }
    l.Reserve(10) else {
        return 3
    }
    l.ShrinkToFit()
    h = CpFnv(CpFnv(h, l.Cap()), l.Len())
    var m := Map[int, int].WithCapacity(ar, 20) else {
        return 4
    }
    for i in 0..20 {
        m.Set(i * 31, i) else {
            return 5
        }
    }
    for i in 0..15 {
        k := i * 31
        _ = m.Remove(&k)
    }
    m.ShrinkToFit()
    h = CpFnv(h, m.Cap())
    for e in m.Iter() {
        h = CpFnv(CpFnv(h, *e.key), *e.value)
    }
    m.Clear()
    h = CpFnv(h, m.Len())
    var s := Set[int].WithCapacity(ar, 9) else {
        return 6
    }
    s.Reserve(30) else {
        return 7
    }
    h = CpFnv(h, s.Cap())
    var d := Deque[int].WithCapacity(ar, 4) else {
        return 8
    }
    for i in 0..3 {
        d.PushFront(i) else {
            return 9
        }
    }
    d.Reserve(9) else {
        return 10
    }
    h = CpFnv(h, d.Cap())
    for i in 0..d.Len() {
        h = CpFnv(h, *d.Get(i).Must())
    }
    return h
}

// CpEvalDigest runs both digests over a heap in a local byte array.
CpEvalDigest(): u64 {
    var mem: [65536]u8 = [0; 65536]
    unsafe "a heap over mem, which outlives every use below" {
        heap := core.MakeHeap(raw.DataMut(mut mem), raw.Of(&CpEvalTable))
        hd := CpEvalHeap(heap.Alloc())
        var ar := Arena.New(&heap) else {
            return 13
        }
        ad := CpEvalArena(&ar)
        ar.Free()
        if hd <= 64 {
            return hd
        }
        if ad <= 64 {
            return 20 + ad
        }
        return hd ^ (ad *% 31)
    }
}

const CpEvalC = CpEvalDigest() fuel 100_000_000

test "the capacity calls leave the same containers at compile time as at run time" (sys: &System) {
    d := CpEvalDigest()
    Assert(d > 64 && CpEvalC == d)
}
