// Why: mem.FrozenArena's arena and box must be freed by exactly the last
// Free, which alone returns true, whatever the order and whichever task
// frees; a value rebuilt from the current one and swapped in many times
// must not pile up; a build that refuses must leave nothing behind; and an
// atomic in the value must work through With's `&`.
// What: blocks over New, Next, Clone, With, WithView and Free: in one task
// and in 8 (one true Free each round); a refused Next; a version another
// task holds until it frees it; a wrapper that hands its callers a view
// through WithView and takes their literal; readers cloning the current
// version under an atomic.Spin while a writer swaps in the next; a
// Next-and-replace loop in which each old version's reader frees it last;
// and a root whose atomic state 8 tasks CAS in With.
// How: run by `mk test --std=std.mem` (TestSTDMEM_FrozenArenaBlocks, 1 and
// 8 carriers) with leak detection, so a box or arena left behind fails its
// block; Free's result shows which handle was the last. std.mem builds on
// freestanding, where std.rt does not, so the block that measures live
// heap bytes is in std/testing/tests_testing.mk. The compile-time
// guarantees and the panic on a linear Root are Go tests
// (std-mem_frozenarena_test.go).

import std.atomic

struct Names {
    epoch: u64
    names: []str
}

struct Seed {
    epoch: u64
    prev: []str
    extra: str
}

const NoNames: []str = []
const AB: []str = ["a", "b"]

// BuildNames copies prev and extra into a: the result borrows a alone.
BuildNames(a: &Arena, s: mut Seed): OutOfMemory!Names from a {
    var xs := try List[str].WithCapacity(a, s.prev.Len() + 1)
    for n in s.prev {
        try xs.Push(try a.Dup(n))
    }
    try xs.Push(try a.Dup(s.extra))
    return Names(epoch: s.epoch, names: xs.Done()[..])
}

struct Seen {
    ok: bool
    n: int
    epoch: u64
}

struct Probe {
    i: int
    want: str
    out: Seen
}

// Has records whether name i is want, how many names there are, and the epoch.
Has(v: &Names, side: int, p: mut Probe) *p into p {
    _ = side
    p.out = Seen(ok: p.i < v.names.Len() && v.names[p.i] == p.want, n: v.names.Len(), epoch: v.epoch)
}

// Look runs Has on p's value.
Look(p: &FrozenArena[Names], i: int, want: str): Seen {
    var pr := Probe(i: i, want: want, out: Seen(ok: false, n: 0, epoch: 0))
    p.With(0, mut pr, Has)
    return pr.out
}

// Fresh makes a first handle holding prev and extra at epoch.
Fresh(h: &Heap, epoch: u64, prev: []str, extra: str): OutOfMemory!FrozenArena[Names] {
    var seed := Seed(epoch: epoch, prev: prev, extra: extra)
    return try FrozenArena[Names].New[Seed, OutOfMemory](h, mut seed, BuildNames)
}

test "FrozenArena: Clone and Free; the last handle frees the arena and the box" (sys: &System) {
    p := try Fresh(sys.heap, 1, NoNames, "orders")
    q := p.Clone()
    r := Look(&p, 0, "orders")
    Assert(r.ok && r.n == 1)
    Assert(!p.Free())
    Assert(Look(&q, 0, "orders").epoch == 1)
    Assert(q.Free())
}

ReadNames(p: FrozenArena[Names], lasts: &atomic.AtomicInt, io: Io) {
    io.Yield() else {}
    r := Look(&p, 2, "c")
    Assert(r.ok && r.n == 3)
    if p.Free() {
        _ = lasts.Add(1)
    }
}

test "FrozenArena: 8 tasks each free their own handle; exactly one Free returns true" (sys: &System) {
    for _ in 0..20 {
        lasts := atomic.AtomicInt.New(0)
        p := try Fresh(sys.heap, 2, AB, "c")
        scope s := sys.io.Scope() {
            for _ in 0..8 {
                s.go ReadNames(p.Clone(), &lasts, sys.io)
            }
            // Main's handle goes first, inside the scope, so the last Free
            // runs in whichever task ends last.
            if p.Free() {
                _ = lasts.Add(1)
            }
        }
        Assert(lasts.Load() == 1)
    }
}

error Refused(at: int)

struct Change {
    epoch: u64
    extra: str
    refuse: bool
    built: int
}

// NextNames copies v's first 8 names and c.extra into a, or refuses: the
// result borrows a alone.
NextNames(a: &Arena, v: &Names, c: mut Change): Refused|OutOfMemory!Names from a {
    if c.refuse {
        fail Refused(at: v.names.Len())
    }
    n := if v.names.Len() < 8 { v.names.Len() } else { 8 }
    var seed := Seed(epoch: c.epoch, prev: v.names[..n], extra: c.extra)
    c.built += 1
    return try BuildNames(a, mut seed)
}

test "FrozenArena: a refused Next makes nothing and leaves the handle as it was" (sys: &System) {
    p := try Fresh(sys.heap, 3, AB, "c")
    var c := Change(epoch: 4, extra: "d", refuse: true, built: 0)
    match p.Next[Change, Refused | OutOfMemory](mut c, NextNames) {
        ok(q) {
            _ = q.Free()
            Assert(false)
        }
        err(Refused(at)) { Assert(at == 3) }
        err(OutOfMemory) { Assert(false) }
    }
    Assert(c.built == 0)
    r := Look(&p, 2, "c")
    Assert(r.ok && r.n == 3 && r.epoch == 3)
    Assert(p.Free())
}

// Hold keeps its handle until gate opens, then reads and frees it.
Hold(p: FrozenArena[Names], gate: &atomic.AtomicInt, io: Io) {
    for gate.Load() == 0 {
        io.Yield() else {}
    }
    Assert(Look(&p, 0, "held").epoch == 5)
    // Main freed its handle first: this one is the last.
    Assert(p.Free())
}

test "FrozenArena: a version another task holds lives until that task frees it" (sys: &System) {
    gate := atomic.AtomicInt.New(0)
    scope s := sys.io.Scope() {
        p := Fresh(sys.heap, 5, NoNames, "held") else {
            Assert(false)
            return
        }
        s.go Hold(p.Clone(), &gate, sys.io)
        Assert(!p.Free())
        // Only the other task's handle keeps the version alive now.
        _ = gate.Add(1)
    }
}

// NamePick is what a wrapper hands its callers: one name of the shared
// value, chosen by the wrapper's own field.
struct NamePick {
    name: str
    epoch: u64
}

// PickAt makes the view: name i of v.
PickAt(v: &Names, i: int): NamePick from v {
    return NamePick(name: if i < v.names.Len() { v.names[i] } else { "" }, epoch: v.epoch)
}

// Picker wraps a handle and gives its callers name `at` only.
struct Picker {
    h: FrozenArena[Names]
    at: int
}

Picker.With[C](&self, ctx: mut C, const f: fn(p: &NamePick, side: int, ctx: mut C) *ctx into ctx) *ctx into ctx {
    self.h.WithView(self.at, PickAt, 0, ctx, f)
}

test "FrozenArena: a wrapper's const callback through WithView takes the caller's literal" (sys: &System) {
    p := try Fresh(sys.heap, 6, AB, "c")
    w := Picker(h: p, at: 1)
    want := "b"
    var hits := 0
    var d := 0
    w.With(mut d, fn(x: &NamePick, side: int, c: mut int) {
        if x.name == want && x.epoch == 6 {
            hits += 1
        }
    })
    Assert(hits == 1)
    Picker(h, at: _) := w
    Assert(h.Free())
}

// Current is a writer's current version behind a Spin: readers clone it
// under the lock, so a clone never races the swap that frees the old one.
mut view struct Current {
    cur: atomic.Spin[FrozenArena[Names]]
}

Current.Pin(&self): FrozenArena[Names] {
    g := self.cur.Lock()
    p := g.Ref().Clone()
    g.Unlock()
    return p
}

Current.Swap(&self, x: FrozenArena[Names]) {
    var g := self.cur.Lock()
    old := Replace(mut *g.Mut(), x)
    g.Unlock()
    _ = old.Free()
}

// Readers pin the current version, check it, and free it, n times.
Readers(c: &Current, n: int, bad: &atomic.AtomicInt, io: Io) {
    var last: u64 = 0
    for _ in 0..n {
        p := c.Pin()
        r := Look(&p, 0, "t0")
        if !r.ok || r.epoch < last {
            _ = bad.Add(1)
        }
        last = r.epoch
        _ = p.Free()
        io.Yield() else {}
    }
}

test "FrozenArena: readers clone the current version under a Spin while a writer swaps" (sys: &System) {
    names: [2]str = ["t0", "t1"]
    first := try Fresh(sys.heap, 0, &names, "s")
    c := Current(cur: atomic.Spin[FrozenArena[Names]].New(first))
    bad := atomic.AtomicInt.New(0)
    scope s := sys.io.Scope() {
        for _ in 0..4 {
            s.go Readers(&c, 500, &bad, sys.io)
        }
        for i in 0..2000 {
            p := c.Pin()
            var ch := Change(epoch: Trunc[u64](i + 1), extra: "s", refuse: false, built: 0)
            next := p.Next[Change, Refused | OutOfMemory](mut ch, NextNames) else {
                _ = p.Free()
                Assert(false)
                break
            }
            _ = p.Free()
            c.Swap(next)
            sys.io.Yield() else {}
        }
    }
    Assert(bad.Load() == 0)
    // Only the current version is left, and the catalog's handle is its last.
    Current(cur) := c
    Assert(cur.Into().Free())
}

test "FrozenArena: 100000 Next-and-replace rounds each free the old version with its reader's handle" (sys: &System) {
    names: [8]str = ["t0", "t1", "t2", "t3", "t4", "t5", "t6", "t7"]
    var cur := try Fresh(sys.heap, 0, &names, "stats")
    for i in 0..100000 {
        // A reader pins the current value across the replace.
        held := cur.Clone()
        var c := Change(epoch: Trunc[u64](i + 1), extra: "stats", refuse: false, built: 0)
        fresh := cur.Next[Change, Refused | OutOfMemory](mut c, NextNames) else {
            _ = held.Free()
            _ = cur.Free()
            Assert(false)
            return
        }
        Assert(c.built == 1)
        old := Replace(mut cur, fresh)
        // The reader's handle keeps the old value: not the last.
        Assert(!old.Free())
        Assert(Look(&held, 7, "t7").epoch == Trunc[u64](i))
        Assert(held.Free())
    }
    Assert(Look(&cur, 8, "stats").epoch == 100000)
    Assert(cur.Free())
}

// Kernel is a compiled kernel's frozen record: a plain code range and an
// atomic state that changes through With's `&` (0 Tier0, 1 Compiling,
// 2 Ready).
struct Kernel {
    state: atomic.Atomic[u8]
    lo: int
    len: int
}

// BuildKernel makes a kernel at Tier0 over the range in r.
BuildKernel(a: &Arena, r: mut [2]int): OutOfMemory!Kernel from a {
    _ = a
    return Kernel(state: atomic.Atomic[u8].New(0), lo: r[0], len: r[1])
}

// Promote moves the kernel from Tier0 to Compiling and on to Ready if this
// caller wins the CAS, and copies the plain range out.
Promote(k: &Kernel, side: int, out: mut [3]int) *out into out {
    _ = side
    if k.state.CompareExchange(0, 1, atomic.AcqRel, atomic.Acquire).ok {
        out[0] = 1
        Assert(k.state.CompareExchange(1, 2, atomic.AcqRel, atomic.Acquire).ok)
    }
    out[1] = k.lo
    out[2] = k.len
}

// RunKernel promotes or runs the kernel, then frees its handle; the last
// Free gives the range back by adding it to freed.
RunKernel(k: FrozenArena[Kernel], wins: &atomic.AtomicInt, freed: &atomic.AtomicInt, io: Io) {
    var out: [3]int = [0, 0, 0]
    k.With(0, mut out, Promote)
    io.Yield() else {}
    _ = wins.Add(i64(out[0]))
    if k.Free() {
        _ = freed.Add(i64(out[2]))
    }
}

test "FrozenArena: 8 tasks CAS the root's atomic state once; the last Free gives the range back once" (sys: &System) {
    for round in 0..20 {
        wins := atomic.AtomicInt.New(0)
        freed := atomic.AtomicInt.New(0)
        var r: [2]int = [round * 64, 64]
        k := try FrozenArena[Kernel].New[[2]int, OutOfMemory](sys.heap, mut r, BuildKernel)
        scope s := sys.io.Scope() {
            for _ in 0..8 {
                s.go RunKernel(k.Clone(), &wins, &freed, sys.io)
            }
            var out: [3]int = [0, 0, 0]
            k.With(0, mut out, Promote)
            _ = wins.Add(i64(out[0]))
            if k.Free() {
                _ = freed.Add(i64(out[2]))
            }
        }
        Assert(wins.Load() == 1 && freed.Load() == 64)
    }
}
