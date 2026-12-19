// Why: a bit beyond the logical end can escape through a count, a search,
// a set operation or a later resize. Reservations must leave all four alone.
// What: Bitset, HeapBitset and NextSetBit tests for bounds, membership,
// iteration, growth and allocation refusal.
// How: compare every offset with a boolean array, leave padding set in
// borrowed words and count allocation and resize requests through Failing.

import std.mem
import std.raw
import std.testing

// Walk the model backwards, so next is the answer for every starting index.
// The borrowed words start with all bits, including the padding, set.
BsCheck(want: []bool, fixed: &Bitset, heap: &HeapBitset) {
    n := want.Len()
    Assert(fixed.Len() == n && heap.Len() == n)
    var words: [6]u64 = [~u64(0); 6]
    var count := 0
    var ai := fixed.IterOnes()
    var hi := heap.IterOnes()
    for i, set in want {
        Assert(fixed.Has(i) == set && heap.Has(i) == set)
        if set {
            Assert(ai.Next().Must() == i && hi.Next().Must() == i)
            count += 1
        } else {
            words[i / 64] &= ~(u64(1) << (i % 64))
        }
    }
    Assert(ai.Next().IsNone() && hi.Next().IsNone())
    Assert(fixed.Count() == count && heap.Count() == count)
    for start in [n, n + 1, MaxBytes] {
        Assert(fixed.NextSetBit(start).IsNone() && heap.NextSetBit(start).IsNone())
        Assert(NextSetBit(words[..], n, start).IsNone())
    }
    var next := -1
    for d in 0..n {
        i := n - 1 - d
        if want[i] {
            next = i
        }
        Assert((fixed.NextSetBit(i) else { -1 }) == next)
        Assert((heap.NextSetBit(i) else { -1 }) == next)
        Assert((NextSetBit(words[..], n, i) else { -1 }) == next)
    }
}

BsPair(ar: &Arena, a: &Alloc, n: int, m: int): OutOfMemory!void {
    var fixed := try Bitset.New(ar, n)
    var masked := try Bitset.New(ar, m)
    var heap := HeapBitset.New(a)
    defer heap.Free(a)
    var mask := HeapBitset.New(a)
    defer mask.Free(a)
    try heap.Resize(a, n)
    // Start with a longer right operand. Its truncated ones must disappear,
    // including when both lengths end in the same word.
    try mask.Resize(a, 257)
    var left: [257]bool = [false; 257]
    var right: [257]bool = [false; 257]
    for i in 0..n {
        if i % 3 != 1 || i == n - 1 {
            fixed.Set(i)
            try heap.Set(a, i)
            left[i] = true
        }
    }
    for i in 0..257 {
        if i >= m || i % 5 != 2 || i == m - 1 {
            try mask.Set(a, i)
            if i < m {
                masked.Set(i)
                right[i] = true
            }
        }
    }
    try mask.Resize(a, m)
    BsCheck(left[..n], &fixed, &heap)
    for i in 0..n {
        left[i] = left[i] && !(i < m && right[i])
    }
    cap := heap.Cap()
    fixed.Difference(&masked)
    heap.Difference(&mask)
    Assert(heap.Cap() == cap)
    BsCheck(left[..n], &fixed, &heap)
    BsCheck(right[..m], &masked, &mask)
    try heap.Resize(a, 257)
    Assert(heap.NextSetBit(n).IsNone())
}

test "Bitset and HeapBitset difference, count and search match boolean arrays" (sys: &System) {
    sizes := [0, 1, 2, 63, 64, 65, 127, 128, 129, 191, 192, 193, 255, 256, 257]
    for n in sizes {
        for m in sizes {
            try BsPair(sys.arena, sys.heap.Alloc(), n, m)
        }
    }
    var empty: [0]u64 = []
    Assert(NextSetBit(empty[..], 0, 0).IsNone())
}

test "Bitset NextSetBit skips clear words and allows mutation between searches" (sys: &System) {
    n := (1 << 20) + 1
    var fixed := try Bitset.New(sys.arena, n)
    a := sys.heap.Alloc()
    var heap := HeapBitset.New(a)
    defer heap.Free(a)
    slots := [0, 63, 64, 128, 65535, 65536, n - 1]
    for i in slots {
        fixed.Set(i)
        try heap.Set(a, i)
    }
    var start := 0
    for want in slots {
        i := fixed.NextSetBit(start).Must()
        Assert(i == want && heap.NextSetBit(start).Must() == want)
        fixed.Remove(i)
        heap.Remove(i)
        start = i
    }
    Assert(start == n - 1 && fixed.Count() == 0 && heap.Count() == 0)
}

// EvalArena supplies both the fixed set and the allocator for the heap form.
BsBuild(ar: &Arena): OutOfMemory!int {
    a := ar.Alloc()
    var heap := HeapBitset.New(a)
    defer heap.Free(a)
    var mask := HeapBitset.New(a)
    defer mask.Free(a)
    var fixed := try Bitset.New(ar, 129)
    var masked := try Bitset.New(ar, 65)
    try heap.Reserve(a, 129)
    for i in [64, 128] {
        fixed.Set(i)
        try heap.Set(a, i)
    }
    masked.Set(64)
    try mask.Set(a, 64)
    fixed.Difference(&masked)
    heap.Difference(&mask)
    return fixed.NextSetBit(1).Must() + heap.NextSetBit(64).Must() + fixed.Count() + heap.Count()
}

const BsBuilt = BsBuild(EvalArena()).Must()

test "Bitset word operations agree at compile time and run time" (sys: &System) {
    actual := try BsBuild(sys.arena)
    Assert(BsBuilt == 258 && actual == BsBuilt)
}

test "Bitset allocation refusal leaves the arena and its earlier bits usable" (sys: &System) {
    var c := mem.Counting.New(sys.heap.Alloc())
    // Refuse the first request past the arena's initial chunk.
    var f := mem.Failing.New(c.Alloc(), 1)
    {
        var ar := try Arena.NewIn(f.Alloc())
        defer ar.Free()
        var old := try Bitset.New(&ar, 65)
        old.Set(64)
        bytes := c.Bytes()
        var refused := false
        _ = Bitset.New(&ar, 1 << 20) else {
            refused = true
            try Bitset.New(&ar, 0)
        }
        Assert(refused && f.Failed() == 1 && c.Bytes() == bytes && old.Count() == 1)
        var retry := try Bitset.New(&ar, 1 << 20)
        retry.Set(64)
        old.Difference(&retry)
        Assert(old.Count() == 0 && retry.Count() == 1)
    }
    Assert(c.Live() == 0 && c.Bytes() == 0)
}

test "HeapBitset Reserve keeps the length and prevents growth through Cap" (sys: &System) {
    var c := mem.Counting.New(sys.heap.Alloc())
    var f := mem.Failing.NewFrom(c.Alloc(), 1)
    a := f.Alloc()
    var b := HeapBitset.New(a)
    onerr b.Free(a)
    try b.Reserve(a, 0)
    Assert(b.Cap() == 0 && f.Requests() == 0)
    try b.Reserve(a, 513)
    cap := b.Cap()
    Assert(cap == 576 && c.Bytes() == 72 && b.Len() == 0 && b.Count() == 0)
    try b.Reserve(sys.arena.Alloc(), cap)
    for i in 0..cap {
        try b.Set(a, i)
    }
    Assert(b.Count() == cap)
    try b.Resize(a, 65)
    Assert(b.Count() == 65 && b.Cap() == cap)
    try b.Reserve(a, cap - 65)
    try b.Resize(a, cap)
    Assert(b.Count() == 65 && b.NextSetBit(65).IsNone())
    var other := HeapBitset.New(sys.heap.Alloc())
    defer other.Free(sys.heap.Alloc())
    try other.Set(sys.heap.Alloc(), cap - 1)
    try b.Resize(a, 0)
    try b.Union(a, &other)
    Assert(b.Len() == cap && b.Count() == 1 && b.Has(cap - 1))
    try other.Set(sys.heap.Alloc(), 0)
    try other.Set(sys.heap.Alloc(), cap)
    Assert(f.Requests() == 1 && f.Failed() == 0)
    // Every subsequent resize and fallback allocation is refused.
    var failures := 0
    b.Reserve(a, 1) else { failures += 1 }
    b.Resize(a, cap + 1) else { failures += 1 }
    b.Set(a, cap) else { failures += 1 }
    b.Union(a, &other) else { failures += 1 }
    Assert(failures == 4 && f.Failed() == 8)
    b.Reserve(a, MaxBytes) else { failures += 1 }
    b.Set(a, MaxBytes) else { failures += 1 }
    Assert(failures == 6 && f.Requests() == 9)
    Assert(b.Cap() == cap && b.Len() == cap && c.Bytes() == 72)
    Assert(b.Count() == 1 && b.Has(cap - 1))
    b.Difference(&other)
    Assert(b.Count() == 0 && f.Requests() == 9)
    b.Free(a)
    Assert(c.Live() == 0 && c.Bytes() == 0)
}

test "HeapBitset Reserve preserves bits across a refused request and retry" (sys: &System) {
    var c := mem.Counting.New(sys.heap.Alloc())
    rigid := CpRigid(inner: raw.Of(c.Alloc()))
    alloc := CpRigidOf(&rigid)
    for at in 0..3 {
        var f := mem.Failing.New(&alloc, at)
        a := f.Alloc()
        var b := HeapBitset.New(a)
        onerr b.Free(a)
        b.Reserve(a, 1) else {
            Assert(at == 0 && b.Cap() == 0 && b.Len() == 0 && c.Live() == 0)
            try b.Reserve(a, 1)
        }
        try b.Set(a, 63)
        try b.Set(a, 64)
        cap := b.Cap()
        // The old length counts too. A request for cap more bits must grow.
        b.Reserve(a, cap) else {
            Assert(at == 2 && b.Cap() == cap && b.Len() == 65 && c.Bytes() == cap / 8)
            Assert(b.Has(63) && b.Has(64) && b.Count() == 2)
            try b.Reserve(a, cap)
        }
        Assert(f.Failed() == 1 && b.Cap() >= 65 + cap && b.Len() == 65)
        Assert(c.Live() == 1 && c.Bytes() == b.Cap() / 8)
        Assert(b.Count() == 2 && b.Has(63) && b.Has(64))
        requests := f.Requests()
        try b.Set(a, cap + 64)
        Assert(f.Requests() == requests && b.Count() == 3 && b.NextSetBit(65).Must() == cap + 64)
        b.Free(a)
        Assert(c.Live() == 0 && c.Bytes() == 0)
    }
}

test "Bitset NextSetBit rejects a negative start [exit 101: NextSetBit: negative start]" (sys: &System) {
    b := try Bitset.New(sys.arena, 0)
    testing.ExpectPanic("bounds: NextSetBit: negative start")
    _ = b.NextSetBit(-1)
}

test "Bitset search checks borrowed capacity [exit 101: NextSetBit: invalid bit length]" {
    words: [1]u64 = [0]
    testing.ExpectPanic("bounds: NextSetBit: invalid bit length")
    _ = NextSetBit(words[..], MaxBytes, 0)
}

test "Bitset search rejects negative lengths [exit 101: NextSetBit: invalid bit length]" {
    words: [1]u64 = [0]
    testing.ExpectPanic("bounds: NextSetBit: invalid bit length")
    _ = NextSetBit(words[..], -1, 0)
}

test "HeapBitset Reserve rejects negative room [exit 101: HeapBitset.Reserve: negative count]" (sys: &System) {
    a := sys.heap.Alloc()
    var b := HeapBitset.New(a)
    defer b.Free(a)
    testing.ExpectPanic("bounds: HeapBitset.Reserve: negative count")
    try b.Reserve(a, -1)
}

test "HeapBitset Reserve checks growth [exit 101: wrong allocator: HeapBitset.Reserve]" (sys: &System) {
    a := sys.heap.Alloc()
    var b := HeapBitset.New(a)
    defer b.Free(a)
    testing.ExpectPanic("wrong allocator: HeapBitset.Reserve")
    try b.Reserve(sys.arena.Alloc(), 1)
}
