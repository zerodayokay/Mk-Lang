// Why: a map entry looks a key up once and inserts through what it found,
// so the slot it fills must be the one a Set would fill, and the hashed
// lookups must find exactly what Get finds.
// What: TestCollEntry_Program, TestCollEntry_OutOfMemoryAndLinear,
// TestCollEntry_MatchesTableModel, TestCollEntry_Targets and
// TestCollEntry_Panics, with collEntryProgram.
// How: one program prints what Entry, Has, KeyHash and GetHashed give on
// HeapMap, Map and TextMap, compares it with a compile-time run of the same
// code, and runs in dev, --release and the native backend; a fixture in a
// copy of std drives HeapMap and Map entries through the Swiss table
// model's scripted runs and prints the table's layout after every 61st
// operation, which must equal the Go model's.

package std

import (
	"fmt"
	"strings"
	"testing"
)

// collEntryProgram counts keys through entries on every map kind, checks a
// present and an absent key, the hashed lookups, a generic caller with an
// int, a str and a struct key on a keyed map, and a seeded history through
// Set and through Entry that must leave the same map. Report runs on any
// arena, so the const R is the compile-time run of the same code.
const collEntryProgram = `struct Pt {
    x: int
    y: int
}

impl Hash for Pt {
    Hash(&self, h: mut Hasher) {
        h.U64(Trunc[u64](self.x))
        h.U64(Trunc[u64](self.y))
    }
}

impl Eq for Pt {
    Eq(&self, o: &Pt): bool {
        return self.x == o.x && self.y == o.y
    }
}

// Count adds 1 to k's count through one entry: Insert when k is absent,
// Value when it is present.
Count[K: Hash + Eq + Plain](a: &Alloc, m: mut HeapMap[K, int], k: K): OutOfMemory!void {
    var e := m.Entry(&k)
    if v := e.Value() {
        *v += 1
        return
    }
    _ = try e.Insert(a, k, 1)
}

// History runs a seeded run of n inserts and removes on m, over the keys
// 0 to 96, through Set or through an entry.
History(a: &Alloc, m: mut HeapMap[int, int], entry: bool, n: int): OutOfMemory!void {
    var s: u64 = 12345
    for op in 0..n {
        s = s *% 6364136223846793005 +% 1442695040888963407
        k := Cast[int]((s >> 40) % 97)
        if (s >> 20) % 3 == 0 {
            _ = m.Remove(&k)
        } else if entry {
            var e := m.Entry(&k)
            if v := e.Value() {
                *v = op
            } else {
                _ = try e.Insert(a, k, op)
            }
        } else {
            try m.Set(a, k, op)
        }
    }
}

// Order is the map's entries in iteration order, as one number.
Order(m: &HeapMap[int, int]): u64 {
    var d: u64 = 14695981039346656037
    var it := m.Iter()
    for {
        e := it.Next() else {
            break
        }
        d = (d ^ Cast[u64](*e.key)) *% 1099511628211
        d = (d ^ Cast[u64](*e.value)) *% 1099511628211
    }
    return d
}

Counts(a: &Arena, w: mut Writer): OutOfMemory|WriteError!void {
    h := a.Alloc()
    var m := HeapMap[int, int].New(h)
    defer m.Free(h)
    for i in 0..30 {
        try Count(h, mut m, i % 7)
    }
    var cl := List[int].New(a)
    for i in 0..7 {
        try cl.Push(*m.Get(&i).Must())
    }
    c := cl.Items()
    n := m.Len()
    has3 := m.Has(&3)
    has7 := m.Has(&7)
    try Print(w, "counts {c} len {n} has {has3} {has7}\n", (c, n, has3, has7))
    k := 4
    var e := m.Entry(&k)
    f := e.Found()
    if v := e.Value() {
        *v *= 10
    }
    f2 := e.Found()
    v4 := *m.Get(&k).Must()
    try Print(w, "present {f} {f2} {v4}\n", (f, f2, v4))
    k9 := 9
    var e9 := m.Entry(&k9)
    f9 := e9.Found()
    none9 := e9.Value().IsNone()
    v9 := try e9.Insert(h, k9, 90)
    *v9 += 1
    f9b := e9.Found()
    v9b := *e9.Value().Must()
    try Print(w, "absent {f9} {none9} {f9b} {v9b}\n", (f9, none9, f9b, v9b))
    hk := m.KeyHash(&k9)
    g := *m.GetHashed(hk, &k9).Must()
    k5 := 5
    miss := m.GetHashed(hk, &k5).IsNone()
    try Print(w, "hashed {g} {miss}\n", (g, miss))
}

Histories(a: &Arena, w: mut Writer): OutOfMemory|WriteError!void {
    h := a.Alloc()
    var setm := HeapMap[int, int].New(h)
    defer setm.Free(h)
    var entm := HeapMap[int, int].New(h)
    defer entm.Free(h)
    try History(h, mut setm, false, 600)
    try History(h, mut entm, true, 600)
    same := Order(&setm) == Order(&entm)
    sl := setm.Len()
    el := entm.Len()
    try Print(w, "history {same} {sl} {el}\n", (same, sl, el))
}

Generic(a: &Arena, w: mut Writer): OutOfMemory|WriteError!void {
    h := a.Alloc()
    var pm := HeapMap[Pt, int].NewKeyed(h, HashKey.Of(1, 2))
    defer pm.Free(h)
    var fm := HeapMap[Pt, int].New(h)
    defer fm.Free(h)
    var sm := HeapMap[str, int].New(h)
    defer sm.Free(h)
    for i in 0..12 {
        try Count(h, mut pm, Pt(x: i % 3, y: -1))
        try Count(h, mut sm, if i % 2 == 0 { "even" } else { "odd" })
    }
    p1 := Pt(x: 1, y: -1)
    pc := *pm.Get(&p1).Must()
    ph := pm.KeyHash(&p1)
    pg := *pm.GetHashed(ph, &p1).Must()
    keyed := ph != fm.KeyHash(&p1)
    ev := "even"
    sc := *sm.Get(&ev).Must()
    try Print(w, "generic {pc} {pg} {keyed} {sc}\n", (pc, pg, keyed, sc))
}

Texts(a: &Arena, w: mut Writer): OutOfMemory|WriteError!void {
    h := a.Alloc()
    var tm := TextMap[int].New(h)
    defer tm.Free(h)
    for key in ["", "short", "a key longer than fifteen bytes", "short"] {
        var te := tm.Entry(key)
        if v := te.Value() {
            *v += 1
        } else {
            _ = try te.Insert(h, 1)
        }
    }
    tl := tm.Len()
    ts := *tm.Get("short").Must()
    tlong := tm.Has("a key longer than fifteen bytes")
    tempty := tm.Has("")
    tno := tm.Has("nope")
    th := tm.KeyHash("short")
    tg := *tm.GetHashed(th, "short").Must()
    tmiss := tm.GetHashed(th, "").IsNone()
    try Print(w, "text {tl} {ts} {tlong} {tempty} {tno} {tg} {tmiss}\n", (tl, ts, tlong, tempty, tno, tg, tmiss))
    var km := TextMap[int].NewKeyed(h, HashKey.Of(3, 4))
    defer km.Free(h)
    var ke := km.Entry("keyed")
    _ = try ke.Insert(h, 7)
    kh := km.KeyHash("keyed")
    kg := *km.GetHashed(kh, "keyed").Must()
    kd := kh != tm.KeyHash("keyed")
    try Print(w, "text keyed {kg} {kd}\n", (kg, kd))
}

Arenas(a: &Arena, w: mut Writer): OutOfMemory|WriteError!void {
    var am := Map[int, int].New(a)
    for i in 0..10 {
        ki := i % 4
        var ae := am.Entry(&ki)
        if v := ae.Value() {
            *v += 1
        } else {
            _ = try ae.Insert(ki, 1)
        }
    }
    k2 := 2
    ac := *am.Get(&k2).Must()
    ah := am.KeyHash(&k2)
    ag := *am.GetHashed(ah, &k2).Must()
    al := am.Len()
    try Print(w, "arena {al} {ac} {ag}\n", (al, ac, ag))
}

// Report runs every case on a's memory and returns the lines it prints, so
// a const of it is the compile-time run.
Report(a: &Arena): OutOfMemory|WriteError!str from a {
    var t := Text.New(a)
    var w := t.Writer()
    try Counts(a, mut w)
    try Histories(a, mut w)
    try Generic(a, mut w)
    try Texts(a, mut w)
    try Arenas(a, mut w)
    return t.Done()
}

const R = Report(EvalArena()).Must()

export Main(sys: &System): OutOfMemory|WriteError!void {
    var out := sys.Stdout()
    r := try Report(sys.arena)
    same := r == R
    try Print(mut out, "{r}compile time {same}\n", (r, same))
    try out.Flush()
}
`

// collEntryWant is collEntryProgram's output. Keys 0 and 1 occur five
// times in 0..30 mod 7, the others four; key 4's value times 10 is 40;
// key 9 goes in as 90 and becomes 91; GetHashed with key 9's hash finds
// no key 5. Each Pt and each parity is counted 4 and 6 times. The text map
// holds "", "short" (twice) and a copied key.
const collEntryWant = `counts [5, 5, 4, 4, 4, 4, 4] len 7 has true false
present true true 40
absent false true true 91
hashed 91 true
history true 71 71
generic 4 4 true 6
text 3 2 true true false 2 true
text keyed 7 true
arena 4 2 2
compile time true
`

// TestCollEntry_Program: the entry and hashed-lookup cases print the
// expected lines in a dev build, in --release and with the native
// backend, and agree with the compile-time run of the same code.
func TestCollEntry_Program(t *testing.T) {
	t.Parallel()
	for _, flags := range [][]string{nil, {"--release"}, {"--backend", "native"}} {
		t.Run(strings.Join(append([]string{"build"}, flags...), " "), func(t *testing.T) {
			t.Parallel()
			r := runNative(t, buildNative(t, nil, collEntryProgram, flags...), "")
			wantRun(t, r, 0, collEntryWant)
		})
	}
}

// collEntryOomProgram makes each allocation of twenty inserts fail once in
// turn (a Failing allocator): the Insert that meets the failure returns
// OutOfMemory, its entry still finds nothing and the caller still owns the
// key and value, so a retry through the same entry inserts. It keeps
// linear values (Box) through entries and frees them with the map, and a
// value with no bytes.
const collEntryOomProgram = `import std.mem

Oom(h: &Alloc, w: mut Writer): OutOfMemory|WriteError!void {
    var at := 0
    for {
        f := mem.Failing.New(h, at)
        a := f.Alloc()
        var m := HeapMap[int, int].New(a)
        defer m.Free(a)
        var failed := 0
        for i in 0..20 {
            var e := m.Entry(&i)
            v := e.Insert(a, i, i * 3) else {
                failed += 1
                Assert(!e.Found() && e.Value().IsNone())
                r := try e.Insert(a, i, i * 3)
                Assert(*r == i * 3)
                continue
            }
            Assert(*v == i * 3)
        }
        var sum := 0
        for i in 0..20 {
            sum += *m.Get(&i).Must()
        }
        n := m.Len()
        try Print(w, "at {at} failed {failed} len {n} sum {sum}\n", (at, failed, n, sum))
        if f.Failed() == 0 {
            break
        }
        at += 1
    }
}

Boxes(h: &Alloc, w: mut Writer): OutOfMemory|WriteError!void {
    var m := HeapMap[int, Box[int]].New(h)
    defer m.Free(h)
    for i in 0..10 {
        k := i % 6
        var e := m.Entry(&k)
        if b := e.Value() {
            *b.Mut() += 100
            continue
        }
        box := try Box[int].New(h, k)
        r := e.Insert(h, k, box) else {
            box.Free(h)
            fail OutOfMemory
        }
        *r.Mut() += 1
    }
    var sum := 0
    var it := m.Iter()
    for {
        x := it.Next() else {
            break
        }
        sum += *x.value.Ref()
    }
    try Print(w, "boxes {sum}\n", (sum))
}

ZeroSized(h: &Alloc, w: mut Writer): OutOfMemory|WriteError!void {
    var m := HeapMap[int, [0]u8].New(h)
    defer m.Free(h)
    for i in 0..40 {
        k := i % 13
        var e := m.Entry(&k)
        if !e.Found() {
            _ = try e.Insert(h, k, [])
        }
    }
    n := m.Len()
    has := m.Has(&12)
    try Print(w, "zero {n} {has}\n", (n, has))
}

export Main(sys: &System): OutOfMemory|WriteError!void {
    var out := sys.Stdout()
    try Oom(sys.heap.Alloc(), mut out)
    try Boxes(sys.heap.Alloc(), mut out)
    try ZeroSized(sys.heap.Alloc(), mut out)
    try out.Flush()
}
`

// TestCollEntry_OutOfMemoryAndLinear: twenty int keys grow the table to 8,
// 16 and 32 slots, two allocations each, so the failing request 0 to 5
// each fails one Insert, which a retry through its entry completes (the
// sum of 3i over 0..20 is 570), and request 6 is never made. Six boxed
// keys hold 1 to 6, and four are raised by 100 (421). Thirteen keys of a
// zero-size value.
func TestCollEntry_OutOfMemoryAndLinear(t *testing.T) {
	t.Parallel()
	var want strings.Builder
	for at := 0; at <= 6; at++ {
		failed := 1
		if at == 6 {
			failed = 0
		}
		fmt.Fprintf(&want, "at %d failed %d len 20 sum 570\n", at, failed)
	}
	want.WriteString("boxes 421\nzero 13 true\n")
	for _, flags := range [][]string{nil, {"--release"}} {
		r := runNative(t, buildNative(t, nil, collEntryOomProgram, flags...), "")
		wantRun(t, r, 0, want.String())
	}
}

// collEntryFixCore is CollFixTableRun (std-coll_harness_test.go) with
// every insert made through an entry: of a HeapMap when arena is false,
// of a Map in the arena ar when it is true. Its lines have
// CollFixTableRun's form, so they must equal modelRun's.
const collEntryFixCore = `// Fixture of the entry tests: the table run through entries.

export CollFixEntryRun(w: mut Writer, a: &Alloc, ar: &Arena, arena: bool, keys: []int, ops: int, seed: u64, fill: int): WriteError!void {
    var m := HeapMap[int, int].New(a)
    defer m.Free(a)
    var am := Map[int, int].New(ar)
    var s := seed
    var acc: u64 = 0
    nk := keys.Len()
    gone := fill * 5 / 7
    for op in 0..ops {
        s = s *% 6364136223846793005 +% 1442695040888963407
        r := Trunc[int](s >> 33)
        var k := keys[r % nk]
        var what := (r / nk) % 8
        if fill > 0 {
            if op < fill {
                k = keys[op]
                what = 0
            } else if op < fill + gone {
                k = keys[op - fill]
                what = 5
            } else {
                k = keys[op - gone]
                what = 0
            }
        }
        if what < 5 {
            if arena {
                var e := am.Entry(&k)
                if v := e.Value() {
                    *v = op
                } else {
                    ins := e.Insert(k, op) else {
                        try Print(w, "oom {op}\n", (op))
                        return
                    }
                    *ins = op
                }
            } else {
                var e := m.Entry(&k)
                if v := e.Value() {
                    *v = op
                } else {
                    ins := e.Insert(a, k, op) else {
                        try Print(w, "oom {op}\n", (op))
                        return
                    }
                    *ins = op
                }
            }
        } else if what < 7 {
            if arena {
                _ = am.Remove(&k)
            } else {
                _ = m.Remove(&k)
            }
        } else {
            t := if arena { &am.t } else { &m.t }
            f := TableFind(t, HashOf(&k), &k)
            acc = acc *% 31 +% Trunc[u64](f + 1)
        }
        if op % 61 == 0 || op == ops - 1 {
            t := if arena { &am.t } else { &m.t }
            d := CollFixDigest(t)
            cap := t.cap
            used := t.used
            growth := t.growth
            dc := d.ctrl
            ds := d.slots
            try Print(w, "{op} {cap} {used} {growth} {dc} {ds} {acc}\n", (op, cap, used, growth, dc, ds, acc))
        }
    }
}
`

// collEntryFixModule re-exports the fixture for user code.
const collEntryFixModule = `// Fixture of the entry tests: std.core's entry run for user code.

import std.core

export EntryRun(w: mut Writer, a: &Alloc, ar: &Arena, arena: bool, keys: []int, ops: int, seed: u64, fill: int): WriteError!void {
    try core.CollFixEntryRun(w, a, ar, arena, keys, ops, seed, fill)
}
`

// TestCollEntry_MatchesTableModel: the inserts of the Swiss table model's
// key sets, made through HeapMap and Map entries, leave the control bytes,
// slots, capacity, used and growth of the Go model after every 61st
// operation: ordinary keys (growth, tombstones), keys sharing H1 (long
// probe runs, deleted slots) and the scripted fills, whose inserts claim a
// slot, rehash in place and grow; at least one in-place rehash happens.
func TestCollEntry_MatchesTableModel(t *testing.T) {
	t.Parallel()
	ordinary := make([]int, 300)
	for i := range ordinary {
		ordinary[i] = i*7919 - 1000
	}
	sets := []struct {
		name string
		keys []int
		ops  int
		fill int
	}{
		{"ordinary", ordinary, 6000, 0},
		{"same-h1", collidingKeys(120, 10, false), 6000, 0},
		{"scripted-64", scripted(56, 6, 600), 600, 56},
		{"scripted-512", scripted(448, 9, 1900), 1900, 448},
	}
	var src strings.Builder
	src.WriteString("import std.entryfix\n\n")
	for i, s := range sets {
		fmt.Fprintf(&src, "const Keys%d: [%d]int = %s\n", i, len(s.keys), mkIntArray(s.keys))
	}
	src.WriteString("\nexport Main(sys: &System): WriteError!void {\n    var out := sys.Stdout()\n")
	var want strings.Builder
	inPlace, resizes := 0, 0
	for _, arena := range []bool{false, true} {
		for i, s := range sets {
			seed := uint64(2000 + i)
			fmt.Fprintf(&src, "    try Print(mut out, \"set %d %t\\n\", ())\n", i, arena)
			fmt.Fprintf(&src, "    try entryfix.EntryRun(mut out, sys.heap.Alloc(), sys.arena, %t, Keys%d[..], %d, %d, %d)\n", arena, i, s.ops, seed, s.fill)
			fmt.Fprintf(&want, "set %d %t\n", i, arena)
			text, m := modelRun(s.keys, s.ops, seed, s.fill)
			want.WriteString(text)
			inPlace += m.inPlace
			resizes += m.resizes
		}
	}
	src.WriteString("    try out.Flush()\n}\n")
	if inPlace == 0 || resizes == 0 {
		t.Fatalf("the key sets reach %d in-place rehashes and %d resizes; the test would not cover both", inPlace, resizes)
	}
	extra := map[string]string{"core/tests_entryfix.mk": collEntryFixCore, "entryfix/entryfix.mk": collEntryFixModule}
	got := collExec(t, collBuildWith(t, extra, src.String()))
	diffLines(t, got, want.String())
}

// TestCollEntry_Targets: the entry program builds for the other targets
// (it runs on x86_64-windows above, and on x86_64-linux as
// tests/programs/collentry.mk).
func TestCollEntry_Targets(t *testing.T) {
	t.Parallel()
	for _, target := range []string{"x86_64-linux", "aarch64-linux", "aarch64-macos"} {
		t.Run(target, func(t *testing.T) {
			t.Parallel()
			buildNative(t, nil, collEntryProgram, "--target", target)
		})
	}
}

// TestCollEntry_Panics: an entry's Insert of a key that is present, or of
// a key other than the entry's, panics with code 8 on every map kind (an
// arena map entry's Insert of a linear value is E0701, in
// TestCollEntry_BorrowRejections); a HeapMap entry's Insert that grows with
// another allocator panics with code 12. Each exits 101 and names the call.
func TestCollEntry_Panics(t *testing.T) {
	t.Parallel()
	cases := []struct{ name, body, msg string }{
		{"heap present", `a := sys.heap.Alloc()
    var m := HeapMap[int, int].New(a)
    defer m.Free(a)
    try m.Set(a, 1, 1)
    k := 1
    var e := m.Entry(&k)
    _ = try e.Insert(a, k, 2)`, "HeapMapEntry.Insert of a present key"},
		{"heap inserted twice", `a := sys.heap.Alloc()
    var m := HeapMap[int, int].New(a)
    defer m.Free(a)
    k := 1
    var e := m.Entry(&k)
    _ = try e.Insert(a, k, 2)
    _ = try e.Insert(a, k, 3)`, "HeapMapEntry.Insert of a present key"},
		{"heap other key", `a := sys.heap.Alloc()
    var m := HeapMap[int, int].New(a)
    defer m.Free(a)
    k := 1
    var e := m.Entry(&k)
    _ = try e.Insert(a, 2, 2)`, "HeapMapEntry.Insert of another key"},
		{"heap other str key", `a := sys.heap.Alloc()
    var m := HeapMap[str, int].New(a)
    defer m.Free(a)
    k := "one"
    var e := m.Entry(&k)
    _ = try e.Insert(a, "two", 2)`, "HeapMapEntry.Insert of another key"},
		{"heap wrong allocator", `a := sys.heap.Alloc()
    var other := try Arena.New(sys.heap)
    defer other.Free()
    var m := HeapMap[int, int].New(a)
    defer m.Free(a)
    k := 1
    var e := m.Entry(&k)
    _ = try e.Insert(other.Alloc(), k, 2)`, "HeapMapEntry.Insert"},
		{"arena present", `var m := Map[int, int].New(sys.arena)
    try m.Set(1, 1)
    k := 1
    var e := m.Entry(&k)
    _ = try e.Insert(k, 2)`, "MapEntry.Insert of a present key"},
		{"arena other key", `var m := Map[int, int].New(sys.arena)
    k := 1
    var e := m.Entry(&k)
    _ = try e.Insert(3, 2)`, "MapEntry.Insert of another key"},
		{"text present", `a := sys.heap.Alloc()
    var m := TextMap[int].New(a)
    defer m.Free(a)
    try m.Set(a, "k", 1)
    var e := m.Entry("k")
    _ = try e.Insert(a, 2)`, "TextMapEntry.Insert of a present key"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			src := "export Main(sys: &System): OutOfMemory!void {\n    " + c.body + "\n}\n"
			r := runProgram(t, src)
			wantRun(t, r, 101, "")
			if !strings.Contains(r.stderr, c.msg) {
				t.Errorf("stderr does not name %q:\n%s", c.msg, r.stderr)
			}
		})
	}
}
