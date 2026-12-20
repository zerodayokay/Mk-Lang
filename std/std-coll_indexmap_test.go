// Why: an insertion-ordered map must iterate in the order keys first went
// in, keep that order across removals, re-insertions and growth, and
// agree with a plain model on every lookup.
// What: TestSTDCOLL_IndexMapDiff (IndexMap and HeapIndexMap against a Go
// slice-and-map model, dev, release and the native backend) and
// TestSTDCOLL_IndexMapPanics (the allocator, linear and FreeEmpty panics)
// and TestSTDCOLL_IndexMapEntryLoans (entry loans and release bounds).
// How: a native program and the Go model run the same seeded splitmix64
// operations (c2Mix) over int, str and all-colliding keys, printing each
// result and, every few operations, every entry in iteration order; the two
// transcripts must match line by line. The panic modes run one program per
// mode, each expected to exit 101 with its message.

package std

import (
	"fmt"
	"slices"
	"strings"
	"testing"
)

const imDiffProgram = `import std.coll

// CONSTS

// ImVal is a stored value: the key's index into keys, and a payload.
struct ImVal {
    id: int
    n: int
}

// ImColl is a key whose Hash is the same for every value, so every key
// collides and a probe walks every entry.
struct ImColl {
    n: int
}

impl Hash for ImColl {
    Hash(&self, h: mut Hasher) {
        h.U64(7)
    }
}

impl Eq for ImColl {
    Eq(&self, other: &ImColl): bool {
        return self.n == other.n
    }
}

const NONE = -1000000000

OptV(o: ?ImVal): int {
    v := o else {
        return NONE
    }
    return v.n
}

OptR(o: ?&ImVal): int {
    v := o else {
        return NONE
    }
    return v.n
}

B(b: bool): int {
    return if b { 1 } else { 0 }
}

// Dump prints every entry of both maps in iteration order, after their
// lengths; the two orders must agree entry by entry.
Dump[K: Hash + Eq](w: mut Writer, m: &coll.IndexMap[K, ImVal], q: &coll.HeapIndexMap[K, ImVal], keys: []K): WriteError!void {
    n := m.Len()
    nq := q.Len()
    try Print(w, "O {n} {nq}\n", (n, nq))
    var i := m.Iter()
    var j := q.Iter()
    for {
        a := i.Next() else {
            break
        }
        b := j.Next().Must()
        Assert(a.key.Eq(&keys[a.value.id]) && b.key.Eq(&keys[b.value.id]))
        id := a.value.id
        x := a.value.n
        jd := b.value.id
        y := b.value.n
        try Print(w, " {id}={x} {jd}={y}\n", (id, x, jd, y))
    }
    Assert(j.Next().IsNone())
}

// Negate negates every payload of both maps through IterMut, in iteration
// order, printing the ids it meets.
Negate[K: Hash + Eq](w: mut Writer, m: mut coll.IndexMap[K, ImVal], q: mut coll.HeapIndexMap[K, ImVal]): WriteError!void {
    try Print(w, "N\n", ())
    var i := m.IterMut()
    var j := q.IterMut()
    for {
        a := i.Next() else {
            break
        }
        b := j.Next().Must()
        a.value.n = -a.value.n
        b.value.n = -b.value.n
        id := a.value.id
        jd := b.value.id
        try Print(w, " {id} {jd}\n", (id, jd))
    }
    Assert(j.Next().IsNone())
}

// Drive runs ops seeded operations over keys on an IndexMap and a
// HeapIndexMap in lockstep.
Drive[K: Hash + Eq + Plain](w: mut Writer, h: &Alloc, ar: &Arena, keys: []K, ops: int, seed: u64, dump: int): OutOfMemory|WriteError!void {
    key := HashKey.Of(seed, seed ^ 0x7777)
    var m := if (seed & 2) == 0 {
        coll.IndexMap[K, ImVal].New(ar)
    } else {
        coll.IndexMap[K, ImVal].NewKeyed(ar, key)
    }
    var q := if (seed & 2) == 0 {
        coll.HeapIndexMap[K, ImVal].New(h)
    } else {
        coll.HeapIndexMap[K, ImVal].NewKeyed(h, key)
    }
    onerr q.Free(h)
    nk := keys.Len()
    var s := seed
    for op in 0..ops {
        s = s +% GOLD
        r := Mix(s)
        id := Trunc[int](r % Trunc[u64](nk))
        what := Trunc[int]((r >> 32) % 10)
        k := keys[id]
        if what == 0 {
            var first := m.Entry(&k)
            if hit := first.Value() {
                hit.n = op
            } else {
                _ = try first.Insert(k, ImVal(id, n: op))
            }
            var e := q.Entry(&k)
            if hit := e.Value() {
                hit.n = op
            } else {
                _ = try e.Insert(h, k, ImVal(id, n: op))
            }
            try Print(w, "S {id}\n", (id))
        } else if what < 3 {
            try m.Set(k, ImVal(id: id, n: op))
            try q.Set(h, keys[id], ImVal(id: id, n: op))
            try Print(w, "S {id}\n", (id))
        } else if what == 3 {
            x := OptV(try m.Replace(k, ImVal(id: id, n: op)))
            y := OptV(try q.Replace(h, keys[id], ImVal(id: id, n: op)))
            try Print(w, "R {id} {x} {y}\n", (id, x, y))
        } else if what == 4 {
            a := try m.Ensure(k, ImVal(id: id, n: op))
            x := a.n
            a.n = a.n + 1
            b := try q.Ensure(h, keys[id], ImVal(id: id, n: op))
            y := b.n
            b.n = b.n + 1
            try Print(w, "E {id} {x} {y}\n", (id, x, y))
        } else if what < 7 {
            x := OptV(m.Remove(&k))
            y := OptV(q.Remove(&k))
            try Print(w, "X {id} {x} {y}\n", (id, x, y))
        } else if what == 7 {
            x := OptR(m.Get(&k))
            y := OptR(q.Get(&k))
            try Print(w, "G {id} {x} {y}\n", (id, x, y))
        } else if what == 8 {
            x := B(m.Has(&k))
            y := B(q.Has(&k))
            n := m.Len()
            nq := q.Len()
            try Print(w, "H {id} {x} {y} {n} {nq}\n", (id, x, y, n, nq))
        } else {
            var x := NONE
            var y := NONE
            if m.Has(&k) {
                a := m.GetMut(&k).Must()
                x = a.n
                a.n = -a.n
            } else {
                Assert(m.GetMut(&k).IsNone())
            }
            if q.Has(&k) {
                b := q.GetMut(&k).Must()
                y = b.n
                b.n = -b.n
            } else {
                Assert(q.GetMut(&k).IsNone())
            }
            try Print(w, "M {id} {x} {y}\n", (id, x, y))
        }
        if op % dump == dump - 1 {
            if (op / dump) % 3 == 2 {
                try Negate(w, mut m, mut q)
            } else {
                try Dump(w, &m, &q, keys)
            }
        }
    }
    try Dump(w, &m, &q, keys)
    q.Free(h)
}

export Main(sys: &System): OutOfMemory|WriteError!void {
    var out := sys.Stdout()
    h := sys.heap.Alloc()
    var ints := List[int].New(sys.arena)
    for i in 0..NK {
        try ints.Push(i * 7919 - 500)
    }
    var strs := List[str].New(sys.arena)
    var sp := KEYS.Split("|")
    for s := sp.Next() {
        try strs.Push(s)
    }
    Assert(strs.Len() == NK)
    var colls := List[ImColl].New(sys.arena)
    for i in 0..NCOLL {
        try colls.Push(ImColl(n: i))
    }
    try Print(mut out, "T small\n", ())
    try Drive(mut out, h, sys.arena, ints.Items()[0..8], OPS / 4, SEED, 50)
    try Print(mut out, "T int\n", ())
    try Drive(mut out, h, sys.arena, ints.Items(), OPS, SEED, 97)
    try Print(mut out, "T str\n", ())
    try Drive(mut out, h, sys.arena, strs.Items(), OPS, SEED ^ 0x5555, 211)
    try Print(mut out, "T coll\n", ())
    try Drive(mut out, h, sys.arena, colls.Items(), OPS / 4, SEED ^ 0xAAAA, 101)
    out.Flush() else {
    }
}
`

// imModel is the insertion-ordered map the programs are judged against:
// the ids in order, and each id's payload.
type imModel struct {
	order []int
	val   map[int]int
}

func (m *imModel) set(id, n int) {
	if _, ok := m.val[id]; !ok {
		m.order = append(m.order, id)
	}
	m.val[id] = n
}

func (m *imModel) remove(id int) int {
	v, ok := m.val[id]
	if !ok {
		return imNone
	}
	delete(m.val, id)
	m.order = slices.DeleteFunc(m.order, func(x int) bool { return x == id })
	return v
}

func (m *imModel) get(id int) int {
	if v, ok := m.val[id]; ok {
		return v
	}
	return imNone
}

const imNone = -1000000000

// imDrive is the model of the program's Drive over nk keys.
func imDrive(b *strings.Builder, nk, ops int, seed uint64, dump int) {
	m := &imModel{val: map[int]int{}}
	dumpAll := func() {
		fmt.Fprintf(b, "O %d %d\n", len(m.order), len(m.order))
		for _, id := range m.order {
			fmt.Fprintf(b, " %d=%d %d=%d\n", id, m.val[id], id, m.val[id])
		}
	}
	s := seed
	for op := 0; op < ops; op++ {
		s += c2Gold
		r := c2Mix(s)
		id := int(r % uint64(nk))
		what := int((r >> 32) % 10)
		switch {
		case what < 3:
			m.set(id, op)
			fmt.Fprintf(b, "S %d\n", id)
		case what == 3:
			x := m.get(id)
			m.set(id, op)
			fmt.Fprintf(b, "R %d %d %d\n", id, x, x)
		case what == 4:
			x := m.get(id)
			if x == imNone {
				x = op
			}
			m.set(id, x+1)
			fmt.Fprintf(b, "E %d %d %d\n", id, x, x)
		case what < 7:
			x := m.remove(id)
			fmt.Fprintf(b, "X %d %d %d\n", id, x, x)
		case what == 7:
			x := m.get(id)
			fmt.Fprintf(b, "G %d %d %d\n", id, x, x)
		case what == 8:
			x := 0
			if _, ok := m.val[id]; ok {
				x = 1
			}
			fmt.Fprintf(b, "H %d %d %d %d %d\n", id, x, x, len(m.order), len(m.order))
		default:
			x := m.get(id)
			if x != imNone {
				m.val[id] = -x
			}
			fmt.Fprintf(b, "M %d %d %d\n", id, x, x)
		}
		if op%dump == dump-1 {
			if (op/dump)%3 == 2 {
				b.WriteString("N\n")
				for _, id := range m.order {
					m.val[id] = -m.val[id]
					fmt.Fprintf(b, " %d %d\n", id, id)
				}
			} else {
				dumpAll()
			}
		}
	}
	dumpAll()
}

func imDiffModel(seed uint64, nk, ncoll, ops int) string {
	var b strings.Builder
	b.WriteString("T small\n")
	imDrive(&b, 8, ops/4, seed, 50)
	b.WriteString("T int\n")
	imDrive(&b, nk, ops, seed, 97)
	b.WriteString("T str\n")
	imDrive(&b, nk, ops, seed^0x5555, 211)
	b.WriteString("T coll\n")
	imDrive(&b, ncoll, ops/4, seed^0xAAAA, 101)
	return b.String()
}

// imStrKeys is the program's str keys joined by "|": short ones, kept
// inline in a slot of the prelude's maps, alternating with long ones.
func imStrKeys(nk int) string {
	keys := make([]string, nk)
	for i := range keys {
		if i%2 == 0 {
			keys[i] = fmt.Sprintf("k%d", i)
		} else {
			keys[i] = fmt.Sprintf("a longer key, past sixteen bytes, number %d", i)
		}
	}
	return strings.Join(keys, "|")
}

// imFlags are the builds the programs run under: dev, release and the
// native backend.
var imFlags = [][]string{nil, {"--release"}, {"--backend", "native"}}

func imFlagName(flags []string) string {
	if len(flags) == 0 {
		return "dev"
	}
	return strings.TrimLeft(flags[len(flags)-1], "-")
}

// TestSTDCOLL_IndexMapDiff: IndexMap and HeapIndexMap against the Go model
// over seeded Entry, Set, Replace, Ensure, Remove, Get, Has and GetMut, with
// iteration (Iter, and IterMut negating every value) every few operations:
// 8 int keys (heavy reuse of removed positions, packing in place), 300 int
// and 300 str keys (growth past 256 entries, short and long text keys), and
// 40 keys that all collide.
func TestSTDCOLL_IndexMapDiff(t *testing.T) {
	t.Parallel()
	for _, seed := range []uint64{1, 0xDEADBEEF} {
		const nk, ncoll, ops = 300, 40, 20000
		src := c2Program(imDiffProgram, map[string]string{
			"SEED: u64": fmt.Sprint(seed), "OPS": fmt.Sprint(ops), "NK": fmt.Sprint(nk), "NCOLL": fmt.Sprint(ncoll),
			"KEYS: str": fmt.Sprintf("%q", imStrKeys(nk))})
		want := imDiffModel(seed, nk, ncoll, ops)
		for _, flags := range imFlags {
			t.Run(fmt.Sprintf("seed-%x/%s", seed, imFlagName(flags)), func(t *testing.T) {
				t.Parallel()
				diffLines(t, collRun(t, src, flags...), want)
			})
		}
	}
}

const imPanicProgram = `import std.coll

// ImLin is linear and Free.
linear struct ImLin {
    n: int
}

impl Free for ImLin {
    Free(self, a: &Alloc) {
        ImLin(n: _) := self
    }
}

impl Hash for ImLin {
    Hash(&self, h: mut Hasher) {
        h.U64(Trunc[u64](self.n))
    }
}

impl Eq for ImLin {
    Eq(&self, other: &ImLin): bool {
        return self.n == other.n
    }
}

// ImBare is linear and not Free.
linear struct ImBare {
    n: int
}

Fill(m: mut coll.HeapIndexMap[int, int], h: &Alloc, n: int) {
    for i in 0..n {
        m.Set(h, i, i) else {
            Panic("out of memory")
        }
    }
}

Mode(sys: &System, which: str) {
    h := sys.heap.Alloc()
    w := sys.arena.Alloc()
    if which == "Set" {
        var m := coll.HeapIndexMap[int, int].New(h)
        Fill(mut m, h, 4)
        m.Set(w, 4, 4) else {
        }
        m.Free(h)
    } else if which == "Set.present" {
        var m := coll.HeapIndexMap[int, int].New(h)
        Fill(mut m, h, 4)
        m.Set(w, 3, 30) else {
        }
        Assert(*m.Get(&3).Must() == 30)
        m.Free(h)
    } else if which == "Set.pack" {
        // A full array with half its entries removed packs in place and
        // allocates nothing, so the allocator is not asked.
        var m := coll.HeapIndexMap[int, int].New(h)
        Fill(mut m, h, 4)
        _ = m.Remove(&0)
        _ = m.Remove(&2)
        m.Set(w, 9, 9) else {
        }
        Assert(m.Len() == 3)
        m.Free(h)
    } else if which == "Entry" {
        var m := coll.HeapIndexMap[int, int].NewKeyed(h, HashKey.Of(7, 9))
        Fill(mut m, h, 4)
        k := 4
        var e := m.Entry(&k)
        _ = e.Insert(w, k, k).Must()
        m.Free(h)
    } else if which == "Entry.pack" {
        var m := coll.HeapIndexMap[int, int].NewKeyed(h, HashKey.Of(7, 9))
        Fill(mut m, h, 4)
        _ = m.Remove(&0)
        _ = m.Remove(&2)
        k := 9
        var e := m.Entry(&k)
        _ = e.Insert(w, k, k).Must()
        Assert(m.Len() == 3 && *m.Get(&k).Must() == k)
        _ = m.Remove(&1)
        m.Reserve(w, 2).Must()
        Assert(m.Cap() == 4 && m.Len() == 2)
        m.Free(h)
    } else if which == "Entry.present" || which == "Entry.other" {
        var m := coll.HeapIndexMap[int, int].New(h)
        k := 9
        var e := m.Entry(&k)
        if which == "Entry.present" {
            _ = e.Insert(h, k, k).Must()
        }
        _ = e.Insert(w, if which == "Entry.present" { k } else { 10 }, k).Must()
        m.Free(h)
    } else if which == "IndexMap.Entry.present" || which == "IndexMap.Entry.other" {
        var m := coll.IndexMap[int, int].New(sys.arena)
        k := 9
        if which == "IndexMap.Entry.present" {
            m.Set(k, k).Must()
        }
        var e := m.Entry(&k)
        _ = e.Insert(if which == "IndexMap.Entry.present" { k } else { 10 }, k).Must()
    } else if which == "Reserve" || which == "Reserve.negative" {
        var m := coll.HeapIndexMap[int, int].New(h)
        m.Reserve(w, if which == "Reserve" { 10 } else { -1 }).Must()
        m.Free(h)
    } else if which == "IndexMap.Reserve.negative" {
        var m := coll.IndexMap[int, int].New(sys.arena)
        m.Reserve(-1).Must()
    } else if which == "Replace" {
        var m := coll.HeapIndexMap[int, int].New(h)
        _ = m.Replace(w, 1, 1) else {
            none
        }
        m.Free(h)
    } else if which == "Ensure" {
        var m := coll.HeapIndexMap[int, int].New(h)
        _ = m.Ensure(w, 1, 1) else {
            Panic("out of memory")
        }
        m.Free(h)
    } else if which == "Free" {
        var m := coll.HeapIndexMap[int, int].New(h)
        Fill(mut m, h, 3)
        m.Free(w)
    } else if which == "FreeEmpty" {
        m := coll.HeapIndexMap[int, int].New(h)
        m.FreeEmpty(w)
    } else if which == "FreeEach" {
        var m := coll.HeapIndexMap[int, int].New(h)
        Fill(mut m, h, 3)
        m.FreeEach(w, fn(k: int, v: int) { Assert(k < 0 && v < 0) })
    } else if which == "FreeEmpty.nonempty" {
        var m := coll.HeapIndexMap[int, int].New(h)
        Fill(mut m, h, 1)
        m.FreeEmpty(h)
    } else if which == "IndexMap.Set.linear" {
        var m := coll.IndexMap[int, ImLin].New(sys.arena)
        v := ImLin(n: 1)
        m.Set(1, v) else {
            ImLin(n: _) := v
        }
    } else if which == "IndexMap.Ensure.linear" {
        var m := coll.IndexMap[ImLin, int].New(sys.arena)
        k := ImLin(n: 1)
        _ = m.Ensure(k, 1) else {
            ImLin(n: _) := k
            return
        }
    } else if which == "IndexMap.Replace.linear" {
        var m := coll.IndexMap[int, ImLin].New(sys.arena)
        v := ImLin(n: 1)
        old := m.Replace(1, v) else {
            ImLin(n: _) := v
            return
        }
        x := old else {
            return
        }
        ImLin(n: _) := x
    } else if which == "Remove.linear" {
        var m := coll.HeapIndexMap[ImLin, int].New(h)
        m.Set(h, ImLin(n: 1), 1) else {
            Panic("out of memory")
        }
        probe := ImLin(n: 1)
        _ = m.Remove(&probe)
        ImLin(n: _) := probe
        m.Free(h)
    } else if which == "Set.bare" {
        var m := coll.HeapIndexMap[int, ImBare].New(h)
        v1 := ImBare(n: 1)
        m.Set(h, 1, v1) else {
            ImBare(n: _) := v1
        }
        v2 := ImBare(n: 2)
        m.Set(h, 1, v2) else {
            ImBare(n: _) := v2
        }
        m.FreeEach(h, fn(k: int, v: ImBare) {
            ImBare(n: _) := v
        })
    }
}

export Main(sys: &System) {
    var out := sys.Stdout()
    which := sys.args[1]
    Print(mut out, "before\n") else {
        return
    }
    out.Flush() else {
        return
    }
    Mode(sys, which)
    Print(mut out, "after\n") else {
        return
    }
    out.Flush() else {
    }
}
`

// TestSTDCOLL_IndexMapPanics: a call that allocates or frees with an
// allocator other than New's panics (code 12) before it changes anything,
// a call that only packs or overwrites does not ask; FreeEmpty of a
// non-empty map panics; and a call that would lose a linear value panics
// instead: storing one in the arena map (code 8), dropping a removed linear
// key (code 8), releasing a linear value that is not Free (code 11).
func TestSTDCOLL_IndexMapPanics(t *testing.T) {
	t.Parallel()
	cases := []struct {
		mode string
		msg  string // "" means no panic: exit 0 and "after"
	}{
		{"Set", "wrong allocator: HeapIndexMap.Set"},
		{"Set.present", ""},
		{"Set.pack", ""},
		{"Entry", "wrong allocator: HeapIndexMapEntry.Insert"},
		{"Entry.pack", ""},
		{"Entry.present", "HeapIndexMapEntry.Insert of a present key"},
		{"Entry.other", "HeapIndexMapEntry.Insert of another key"},
		{"IndexMap.Entry.present", "IndexMapEntry.Insert of a present key"},
		{"IndexMap.Entry.other", "IndexMapEntry.Insert of another key"},
		{"Reserve", "wrong allocator: HeapIndexMap.Reserve"},
		{"Reserve.negative", "HeapIndexMap.Reserve: negative count"},
		{"IndexMap.Reserve.negative", "IndexMap.Reserve: negative count"},
		{"Replace", "wrong allocator: HeapIndexMap.Replace"},
		{"Ensure", "wrong allocator: HeapIndexMap.Ensure"},
		{"Free", "wrong allocator: HeapIndexMap.Free"},
		{"FreeEmpty", "wrong allocator: HeapIndexMap.FreeEmpty"},
		{"FreeEach", "wrong allocator: HeapIndexMap.FreeEach"},
		{"FreeEmpty.nonempty", "HeapIndexMap.FreeEmpty of a non-empty map"},
		{"IndexMap.Set.linear", "IndexMap.Set of a linear key or value"},
		{"IndexMap.Ensure.linear", "IndexMap.Ensure of a linear key or value"},
		{"IndexMap.Replace.linear", "IndexMap.Replace of a linear key or value"},
		{"Remove.linear", "HeapIndexMap.Remove would drop a linear key"},
		{"Set.bare", "release of a linear value that is not Free"},
	}
	for _, flags := range imFlags {
		t.Run(imFlagName(flags), func(t *testing.T) {
			t.Parallel()
			exe := collBuild(t, imPanicProgram, flags...)
			for _, c := range cases {
				code, stdout, stderr := collOwnerRun(t, exe, c.mode)
				if !strings.HasPrefix(stdout, "before\n") {
					t.Fatalf("%s: stdout %q, want it to start with before", c.mode, stdout)
				}
				if c.msg == "" {
					if code != 0 || !strings.Contains(stdout, "after") {
						t.Errorf("%s: exit %d, stdout %q, stderr %q; want exit 0 and after", c.mode, code, stdout, stderr)
					}
					continue
				}
				if code != 101 || !strings.Contains(stderr, "panic: ") || !strings.Contains(stderr, c.msg) ||
					strings.Contains(stderr, "assert") || strings.Contains(stdout, "after") {
					t.Errorf("%s: exit %d, stdout %q, stderr %q; want 101, no after, no assertion, and %q", c.mode, code, stdout, stderr, c.msg)
				}
			}
		})
	}
}

// TestSTDCOLL_IndexMapEntryLoans checks the exact line and diagnostic
// on misuses. The clean case passes entries across a function boundary.
func TestSTDCOLL_IndexMapEntryLoans(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name, src, want string
	}{
		{"loans", `import std.coll

Read(m: mut coll.IndexMap[int, int], k: &int): int {
    var e := m.Entry(k)
    n := m.Len()
    return if e.Found() { n } else { 0 }
}

Again(m: mut coll.HeapIndexMap[int, int], k: &int): bool {
    var e := m.Entry(k)
    var next := m.Entry(k)
    return e.Found() == next.Found()
}

Key(m: mut coll.IndexMap[int, int]): bool {
    var k := 1
    var e := m.Entry(&k)
    k = 2
    return e.Found()
}

Grow(a: &Alloc, m: mut coll.HeapIndexMap[int, int], k: &int): OutOfMemory!void {
    var e := m.Entry(k)
    v := try e.Insert(a, *k, 1)
    try m.Reserve(a, 10)
    *v += 1
}

Remove(m: mut coll.IndexMap[int, int], k: &int) {
    var e := m.Entry(k)
    v := e.Value().Must()
    _ = m.Remove(k)
    *v += 1
}

End(a: &Alloc, m: coll.HeapIndexMap[int, int], k: &int) {
    var t := m
    var e := t.Entry(k)
    t.Free(a)
    Assert(e.Found())
}

StoreBorrow(m: mut coll.IndexMap[int, &int], k: &int): OutOfMemory!void {
    local := 7
    var e := m.Entry(k)
    _ = try e.Insert(*k, &local)
}

StoreProbe(a: &Alloc, m: mut coll.HeapIndexMap[&int, int]): OutOfMemory!void {
    local := 7
    key := &local
    var e := m.Entry(&key)
    _ = try e.Insert(a, key, 1)
}

Moved(a: &Alloc, m: mut coll.HeapIndexMap[int, Box[int]], b: Box[int]) {
    k := 1
    var e := m.Entry(&k)
    _ = e.Insert(a, k, b) else {
        b.Free(a)
        return
    }
    b.Free(a)
}

export Main(sys: &System) {}
`, "5 E0504,11 E0501,18 E0502,25 E0501,32 E0501,39 E0503,46 E0505,53 E0505,63 E0401"},
		{"bounds", `import std.coll

Bound(m: mut coll.IndexMap[int, Box[int]], b: Box[int]): OutOfMemory!void {
    k := 1
    var e := m.Entry(&k)
    _ = try e.Insert(k, b)
}

Open[V](m: mut coll.IndexMap[int, V], v: V): OutOfMemory!void {
    k := 1
    var e := m.Entry(&k)
    _ = try e.Insert(k, v)
}

Key[K: Hash + Eq](e: mut coll.IndexMapEntry[K, int], key: K into e): OutOfMemory!void {
    _ = try e.Insert(key, 1)
}

export Main(sys: &System) {}
`, "6 E0701,12 E0701,16 E0701"},
		{"clean", `import std.coll

Find(m: mut coll.IndexMap[int, &int], k: &int): coll.IndexMapEntry[int, &int] from m, k {
    return m.Entry(k)
}

Probe[K: Hash + Eq, V](
    m: mut coll.HeapIndexMap[K, V],
    k: &K,
): coll.HeapIndexMapEntry[K, V] from m, k {
    return m.Entry(k)
}

Store(m: mut coll.IndexMap[int, &int], k: &int, v: &int into m): OutOfMemory!void {
    var entry := Find(m, k)
    if !entry.Found() {
        _ = try entry.Insert(*k, v)
    }
    try m.Reserve(1)
}

export Main(sys: &System): OutOfMemory!void {
    a := sys.heap.Alloc()
    var m := coll.HeapIndexMap[int, int].NewKeyed(a, HashKey.Of(0, 0))
    defer m.Free(a)
    k := 1
    var e := Probe(mut m, &k)
    *(try e.Insert(a, k, 1)) += 1
    try m.Reserve(a, 1)
    Assert(*m.Get(&k).Must() == 2)
}
`, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			out, status := checkProgram(t, nil, tc.src)
			if got := strings.Join(diagCodes(out), ","); got != tc.want ||
				(status == 0) != (tc.want == "") || strings.Contains(out, "std/") {
				t.Fatalf("diagnostics %q, want %q, status %d\n%s", got, tc.want, status, out)
			}
			if tc.name == "bounds" && strings.Count(out, "try: HeapIndexMap") != 3 {
				t.Fatalf("expected each diagnosis to name HeapIndexMap\n%s", out)
			}
		})
	}
}
