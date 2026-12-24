// Why: the reads an assignment needs before its write are added to a body
// that is already complete, so everything that names a statement by its
// position must move with it, and a long body must not pay once per read for
// the statements behind it.
// What: TestInsert (the order, the lifetime points and the work of insert),
// TestLifetimePointsAfterLoads (the points of a lowered body whose assignments
// got temporaries) and TestIndexReadsAfterRight (which assignments get one for
// what the target's index reads).
// How: TestInsert marks each statement by the local it ends and compares the
// result with one written out by hand; the work is the number of statements
// written, not a time.

package lower

import (
	"slices"
	"strings"
	"testing"

	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

func TestInsert(t *testing.T) {
	t.Parallel()
	end := func(l int) mir.Statement { return mir.Statement{Kind: mir.StScopeEnd, Local: mir.LocalID(l)} }
	body := func(blocks ...int) *builder {
		bl := &builder{b: mir.NewBody(0, source.Span{}, types.Void)}
		for len(bl.b.Blocks) < len(blocks) {
			bl.newBlock()
		}
		for b, n := range blocks {
			bl.b.Blocks[b].Stmts = nil
			for i := range n {
				bl.b.Blocks[b].Stmts = append(bl.b.Blocks[b].Stmts, end(b*10+i))
			}
		}
		return bl
	}
	bl := body(3, 2, 2)
	point := func(b, i int) LifetimePoint { return LifetimePoint{Block: mir.BlockID(b), Index: i} }
	bl.lifetimes = &LifetimeTrace{Points: []LifetimePoint{point(0, 0), point(0, 1), point(0, 2), point(0, 3), point(1, 0), point(1, 1), point(2, 1), point(2, 2)}}
	wrote := bl.insert([]insertion{
		{stmtPos{2, 2}, end(900)}, {stmtPos{0, 1}, end(901)}, {stmtPos{0, 3}, end(902)}, {stmtPos{0, 1}, end(903)}, {stmtPos{2, 0}, end(904)},
	})
	want := [][]int{{0, 901, 903, 1, 2, 902}, {10, 11}, {904, 20, 21, 900}}
	for b, w := range want {
		var got []int
		for _, s := range bl.b.Blocks[b].Stmts {
			got = append(got, int(s.Local))
		}
		if !slices.Equal(got, w) {
			t.Errorf("block %d is %v, want %v", b, got, w)
		}
	}
	// A point at an insertion's position stays before what is inserted.
	var got []int
	for _, p := range bl.lifetimes.Points {
		got = append(got, p.Index)
	}
	if want := []int{0, 1, 4, 5, 0, 1, 2, 3}; !slices.Equal(got, want) {
		t.Errorf("the points are at %v, want %v", got, want)
	}
	if wrote != 10 {
		t.Errorf("insert wrote %d statements, want the 10 of the two changed blocks", wrote)
	}

	const n = 5000
	long := body(n)
	var ins []insertion
	for i := range n {
		ins = append(ins, insertion{stmtPos{0, i}, end(i)}, insertion{stmtPos{0, i + 1}, end(i)})
	}
	if wrote := long.insert(ins); wrote != 3*n {
		t.Errorf("insert wrote %d statements for %d and %d new ones", wrote, n, 2*n)
	}
}

func TestLifetimePointsAfterLoads(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	b := w.add("m", opt{}, `struct P {
	x: int
	y: int
}
Run(k: int): int {
	var n := k
	var p := P(x: 1, y: 2)
	r := &n
	n = *r + 1
	n += 2
	q := &p
	p = P(x: q.y, y: q.x)
	if k > 3 {
		s := mut n
		n -= *s
		n = 4
	}
	return n + p.x
}
`)
	b.wantClean(t)
	cfg := w.lowerCfg()
	points, added := 0, 0
	for _, id := range b.m.Units() {
		if !strings.HasSuffix(w.items.Get(id).Key.String(), "Run") {
			continue
		}
		in := FromCheck(cfg, w.c, w.c.Check(b.m, id))
		mb, trace := TraceLifetimes(cfg, in, true)
		for _, l := range mb.Locals {
			if l.Kind == mir.LocalTemp {
				added++
			}
		}
		for _, p := range trace.Points {
			sts := mb.Blocks[p.Block].Stmts
			if p.Index >= len(sts) || sts[p.Index].Kind != mir.StAssign {
				continue
			}
			points++
			if at := mb.Spans[sts[p.Index].Span]; at.Start < p.At.Start || at.End > p.At.End {
				t.Errorf("the point of %s is at statement %d of block %d, which is of %s",
					w.sm.Position(p.At.StartPos()), p.Index, p.Block, w.sm.Position(at.StartPos()))
			}
		}
	}
	if points < 8 || added < 4 {
		t.Errorf("%d points and %d temporaries: the body no longer covers the shift", points, added)
	}
}

// TestIndexReadsAfterRight: the right side is read into a temporary when the
// target's index reads a local it may have lent, and only then.
func TestIndexReadsAfterRight(t *testing.T) {
	t.Parallel()
	for _, c := range []struct {
		name, index string
		temp        bool
	}{
		{"lent", "n", true},
		{"lent in an expression", "n - 1", true},
		{"other local", "k", false},
		{"constant", "1", false},
	} {
		w := newWorld(t, true)
		b := w.add("m", opt{}, `Run(k: int): int {
	var n := 1
	var xs := [1, 2, 3]
	r := mut n
	xs[`+c.index+`] = *r
	return xs[1]
}
`)
		b.wantClean(t)
		s := lowerModule(t, w, b).print("Run")
		direct := false
		for _, line := range strings.Split(s, "\n") {
			if left, right, ok := strings.Cut(line, " = "); ok && strings.Contains(left, "[") && strings.Contains(right, "copy (*") {
				direct = true
			}
		}
		if direct == c.temp {
			t.Errorf("%s: a temporary for the right side is %v, want %v:\n%s", c.name, !direct, c.temp, s)
		}
	}
}
