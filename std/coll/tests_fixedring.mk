// Why: wrap, overflow policy and empty slots must agree at every step,
// even for capacities that are not powers of two.
//
// What: FixedRing tests and a bounded Deque for comparison.
//
// How: compare the results and both borrowed runs against a shifting array.
// Count arena requests separately from the storage occupied by the queue.

import std.mem

// The bound is the requested capacity, even when Deque rounds it up.
view struct FrBounded[T: Plain] {
    q: Deque[T]
    limit: int
}

FrBounded[T].New(a: &Arena, limit: int): OutOfMemory!FrBounded[T] {
    return FrBounded[T](q: try Deque[T].WithCapacity(a, limit), limit)
}

FrBounded[T].TryPush(mut self, x: T into self): ?T {
    if self.q.Len() == self.limit {
        return some(x)
    }
    // WithCapacity reserved at least limit slots.
    self.q.Push(x).Must()
    return none
}

FrBounded[T].Overwrite(mut self, x: T into self): ?T {
    if self.limit == 0 {
        return some(x)
    }
    old := if self.q.Len() == self.limit { self.q.PopFront() } else { none }
    // There is room, after one removal at most.
    self.q.Push(x).Must()
    return old
}

// The model's live values always start at index zero.
struct FrModel {
    values: [8]int
    n: int
}

FrModel.Pop(mut self): ?int {
    if self.n == 0 {
        return none
    }
    v := self.values[0]
    self.n -= 1
    for i in 0..self.n {
        self.values[i] = self.values[i + 1]
    }
    return some(v)
}

FrModel.Add(mut self, limit: int, x: int, overwrite: bool): ?int {
    var old: ?int = none
    if self.n == limit {
        if !overwrite || limit == 0 {
            return some(x)
        }
        old = self.Pop()
    }
    self.values[self.n] = x
    self.n += 1
    return old
}

FrModel.Matches(&self, front: []int, back: []int): bool {
    if self.n != front.Len() + back.Len() {
        return false
    }
    for i in 0..front.Len() {
        if self.values[i] != front[i] {
            return false
        }
    }
    for i in 0..back.Len() {
        if self.values[front.Len() + i] != back[i] {
            return false
        }
    }
    return true
}

FrResult(got: ?int, want: ?int) {
    if v := want {
        Assert(got.Must() == v)
    } else {
        Assert(got.IsNone())
    }
}

FrHistory[const N: int](a: &Arena): OutOfMemory!void {
    var ring: FixedRing[int, N] = Zero()
    var bound := try FrBounded[int].New(a, N)
    cap := bound.q.Cap()
    var m: FrModel = Zero()
    // Fill, reject, wrap repeatedly by both policies, empty and reuse.
    for i in 0..512 {
        phase := i % 64
        if phase < 12 || (phase >= 32 && phase < 48 && phase % 2 == 1) {
            want := m.Add(N, i, false)
            FrResult(ring.TryPush(i), want)
            FrResult(bound.TryPush(i), want)
        } else if phase < 32 || (phase >= 58 && phase < 63) {
            want := m.Add(N, i, true)
            FrResult(ring.Overwrite(i), want)
            FrResult(bound.Overwrite(i), want)
        } else if phase < 63 {
            want := m.Pop()
            FrResult(ring.PopFront(), want)
            FrResult(bound.q.PopFront(), want)
        } else {
            m.n = 0
            ring.Clear()
            bound.q.Clear()
        }
        Assert(ring.Len() == m.n && bound.q.Len() == m.n && m.n <= N)
        Assert(bound.q.Cap() == cap)
        Assert(ring.Get(-1).IsNone() && ring.Get(m.n).IsNone())
        Assert(ring.Get(0x7FFFFFFFFFFFFFFF).IsNone())
        for j in 0..m.n {
            Assert(*ring.Get(j).Must() == m.values[j])
            Assert(*bound.q.Get(j).Must() == m.values[j])
        }
        r := ring.AsSlices()
        d := bound.q.AsSlices()
        Assert(m.Matches(r.front, r.back))
        Assert(m.Matches(d.front, d.back))
    }
}

test "FixedRing and bounded Deque agree with a shifting model after every operation" (sys: &System) {
    try FrHistory[0](sys.arena)
    try FrHistory[1](sys.arena)
    try FrHistory[3](sys.arena)
    try FrHistory[4](sys.arena)
    try FrHistory[7](sys.arena)
    try FrHistory[8](sys.arena)
    // A dropped, duplicated or reversed element must fail the comparison.
    var m: FrModel = Zero()
    _ = m.Add(2, 1, false)
    _ = m.Add(2, 2, false)
    pair := [1, 2]
    Assert(m.Matches(pair[..1], pair[1..]))
    Assert(!m.Matches(pair[..1], pair[..0]))
    Assert(!m.Matches(pair[..1], pair[..1]))
    Assert(!m.Matches(pair[1..], pair[..1]))
}

FrCompile(): int {
    var q := FixedRing[int, 2].New([99; 2])
    _ = q.TryPush(2)
    _ = q.TryPush(3)
    old := q.Overwrite(5).Must()
    return old * 100 + q.PopFront().Must() * 10 + *q.Get(0).Must()
}

const FrAtCompileTime: int = FrCompile()

struct FrUnit {}

test "FixedRing copies the slots, accepts nonzeroable and zero-sized elements and runs at compile time" {
    Assert(FrAtCompileTime == 235 && FrCompile() == 235)
    var q := FixedRing[str, 2].New(["unused"; 2])
    Assert(q.Len() == 0 && q.Get(0).IsNone())
    Assert(q.TryPush("one").IsNone())
    Assert(q.TryPush("two").IsNone())
    Assert(q.Overwrite("three").Must() == "one")
    copy := q
    q.Clear()
    Assert(q.Len() == 0 && q.Get(0).IsNone() && q.PopFront().IsNone())
    Assert(q.TryPush("four").IsNone())
    s := copy.AsSlices()
    Assert(s.front.Len() == 1 && s.front[0] == "two")
    Assert(s.back.Len() == 1 && s.back[0] == "three")
    Assert(q.PopFront().Must() == "four")

    var z := FixedRing[FrUnit, 3].New([FrUnit(); 3])
    for _ in 0..3 {
        Assert(z.TryPush(FrUnit()).IsNone())
    }
    Assert(z.TryPush(FrUnit()).IsSome() && z.Overwrite(FrUnit()).IsSome())
    parts := z.AsSlices()
    Assert(parts.front.Len() == 2 && parts.back.Len() == 1)
    for _ in 0..3 {
        Assert(z.PopFront().IsSome())
    }
    Assert(z.PopFront().IsNone())
}

// Same size and alignment as a chat history Entry. Keep an independent
// sequence number so every displaced value can be checked.
struct FrEntry {
    id: int
    data: [264]u8
}

FrChat(a: &Alloc): OutOfMemory!void {
    var ar := try Arena.NewIn(a)
    defer ar.Free()
    var d := try FrBounded[FrEntry].New(&ar, 64)
    var r: FixedRing[FrEntry, 64] = Zero()
    var displaced := 0
    for i in 0..193 {
        e := FrEntry(id: i, ..zero)
        x := d.Overwrite(e)
        y := r.Overwrite(e)
        if i < 64 {
            Assert(x.IsNone() && y.IsNone())
        } else {
            Assert(x.Must().id == i - 64 && y.Must().id == i - 64)
            displaced += 1
        }
        Assert(d.q.Cap() == 64 && d.q.Len() == r.Len() && r.Len() <= 64)
    }
    Assert(displaced == 129 && r.Len() == 64)
    batch := r
    r.Clear()
    for i in 0..64 {
        Assert(batch.Get(i).Must().id == i + 129)
        Assert(d.q.PopFront().Must().id == i + 129)
    }
    Assert(r.Len() == 0 && d.q.Len() == 0)
}

test "FixedRing and reserved Deque keep 64 history entries without growing and recover from refused construction" (sys: &System) {
    // The wrapper also works with caller storage if it includes room for
    // the arena's chunks and headers. Only the inline ring can be copied.
    var buf: [24576]u8 = Zero()
    fixed := mem.Fixed.New(mut buf[..])
    try FrChat(fixed.Alloc())
    var c := mem.Counting.New(sys.heap.Alloc())
    var f := mem.Failing.NewFrom(c.Alloc(), 2)
    try FrChat(f.Alloc())
    Assert(f.Requests() == 2 && f.Failed() == 0)
    Assert(c.Live() == 0 && c.Bytes() == 0)
    try sys.Print("history ring={r} wrapper={w} slots={s} arena_peak={p} requests={n}\n", (
        r: SizeOf[FixedRing[FrEntry, 64]](),
        w: SizeOf[FrBounded[FrEntry]](),
        s: 64 * SizeOf[FrEntry](),
        p: c.Peak(),
        n: f.Requests(),
    ))
    for at in 0..2 {
        var once := mem.Failing.New(c.Alloc(), at)
        var failed := false
        FrChat(once.Alloc()) else {
            failed = true
        }
        Assert(failed && once.Failed() == 1 && c.Live() == 0 && c.Bytes() == 0)
        try FrChat(once.Alloc())
        Assert(once.Failed() == 1 && c.Live() == 0 && c.Bytes() == 0)
        var always := mem.Failing.NewFrom(c.Alloc(), at)
        for i in 0..2 {
            failed = false
            FrChat(always.Alloc()) else {
                failed = true
            }
            Assert(failed && always.Failed() == i + 1 && c.Live() == 0 && c.Bytes() == 0)
        }
    }
}

test "FixedRing and reserved Deque reject excess serial input and reuse 512 slots without growth" (sys: &System) {
    // Include space for the first arena chunk and any leading alignment.
    var buf: [4103]u8 = Zero()
    fixed := mem.Fixed.New(mut buf[..])
    var c := mem.Counting.New(fixed.Alloc())
    var f := mem.Failing.NewFrom(c.Alloc(), 1)
    {
        var ar := try Arena.NewIn(f.Alloc())
        defer ar.Free()
        var d := try FrBounded[u8].New(&ar, 512)
        var r: FixedRing[u8, 512] = Zero()
        var dropped := 0
        for i in 0..789 {
            if i == 529 {
                for j in 0..257 {
                    Assert(r.PopFront().Must() == Trunc[u8](j))
                    Assert(d.q.PopFront().Must() == Trunc[u8](j))
                }
            }
            b := Trunc[u8](i)
            x := r.TryPush(b)
            y := d.TryPush(b)
            if (i >= 512 && i < 529) || i >= 786 {
                Assert(x.Must() == b && y.Must() == b)
                dropped += 1
            } else {
                Assert(x.IsNone() && y.IsNone())
            }
            Assert(d.q.Cap() == 512 && r.Len() == d.q.Len() && r.Len() <= 512)
        }
        Assert(dropped == 20 && r.Len() == 512)
        for i in 257..769 {
            want := Trunc[u8](if i < 512 { i } else { i + 17 })
            Assert(r.PopFront().Must() == want && d.q.PopFront().Must() == want)
        }
        Assert(r.PopFront().IsNone() && d.q.PopFront().IsNone())
    }
    Assert(f.Requests() == 1 && f.Failed() == 0 && c.Live() == 0 && c.Bytes() == 0)
    try sys.Print("input ring={r} wrapper={w} slots=512 arena_peak={p} requests={n}\n", (
        r: SizeOf[FixedRing[u8, 512]](),
        w: SizeOf[FrBounded[u8]](),
        p: c.Peak(),
        n: f.Requests(),
    ))
}
