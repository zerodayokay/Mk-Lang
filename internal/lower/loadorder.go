// Why: every operand is read at its own position, and the right side of an
// assignment before the target is written (doc/memory.md, R13), but MIR reads
// a place where the statement or terminator that takes it stands. A read
// through a loan would then keep that loan alive across the write, or across a
// later operand's read or move: with r := &n, n = *r + 1 reads r and writes n
// in one statement, and with r := mut n, F(*r, n) reads both in one call.
//
// What: slotAfter (reads an operand early without passing an earlier one),
// keepWrittenOrder (the same for fields declared in another order than they are
// written), readConflicts (whether reading a later operand could conflict with
// a loan an earlier late read keeps), store (an assignment whose right side may
// read places) and loadBeforeWrites (gives the ones that need it a temporary).
//
// How: a later operand is judged where it is lowered, since the reads must be
// separate statements in its order. What kind of loan a local holds is not
// visible in its type (&*r with r a mut T is a &T that keeps r's exclusive
// loan), so any that holds loans counts as holding an exclusive one. An
// assignment is recorded instead, and judged when the body is complete: a loan
// on a local's own storage needs a borrow of that local somewhere in the body,
// and the borrow may stand below the assignment, in a loop or before a shared
// cleanup. So x += s[i] with x never borrowed stays one statement.

package lower

import (
	"cmp"
	"slices"

	"mk/internal/ast"
	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

// slotAfter is slot for an operand with n earlier ones, which earlier gives
// with their spans (nil for one that is not lowered yet or must stay in
// place). The slot rule: reading x early never moves it ahead of an earlier
// operand that is still read late and could conflict with it.
//   - Behind a move of x's own root, x stays where it is: it is a use after
//     the move, and must be judged as one.
//   - An earlier read or move that a loan of x's could cover goes into a slot
//     of its own first, by the same rule, so that loan is still alive at it.
func (bl *builder) slotAfter(x mir.Operand, at source.Span, n int, earlier func(int) (*mir.Operand, source.Span)) mir.Operand {
	for i := range n {
		if e, _ := earlier(i); e != nil && movesRoot(*e, x) {
			return x
		}
	}
	for i := range n {
		if e, es := earlier(i); e != nil && bl.lentBy(*e, x) {
			*e = bl.slotAfter(*e, es, i, earlier)
		}
	}
	return bl.slot(x, at)
}

// movesRoot reports whether e moves the whole local that x reads.
func movesRoot(e, x mir.Operand) bool {
	return e.Kind == mir.OpMove && e.Place.Proj.Len == 0 && e.Place.Local == x.Place.Local
}

// lentBy reports whether the late operand e reads or moves a place that a loan
// kept by x could cover, so that the two conflict in e's order.
func (bl *builder) lentBy(e, x mir.Operand) bool {
	if !bl.keepsLoans(x) || !bl.readsLate(e) {
		return false
	}
	root := x.Place.Local
	if e.Kind == mir.OpMove && e.Place.Local != root {
		return true
	}
	return bl.lendable(e.Place.Local, root)
}

// keepWrittenOrder reads operands early where the declared order of the fields,
// in which the aggregate takes them, inverts two written ones that conflict:
// S(b: r, a: *r) reads *r after r is moved, though a comes before b, and
// S(b: xs[0], a: xs) reads xs[0] before xs is. ops are the written operands,
// fields[i] the field of operand i.
func (bl *builder) keepWrittenOrder(ops []mir.Operand, fields []uint32, es []ast.Expr) {
	earlier := func(i int) (*mir.Operand, source.Span) { return &ops[i], es[i].Span() }
	last := uint32(0) // the greatest field written so far
	for j := range ops {
		inOrder := fields[j] >= last
		last = max(last, fields[j])
		if inOrder || !bl.readsLate(ops[j]) {
			continue // no earlier operand has a later field
		}
		early := false
		for i := range j {
			if fields[i] < fields[j] {
				continue
			}
			if movesRoot(ops[i], ops[j]) || bl.lentBy(ops[i], ops[j]) {
				early = true
			} else if !bl.readsLate(ops[i]) || !movesRoot(ops[j], ops[i]) {
				continue // else ops[j] stays: the aggregate moves it last
			}
			ops[i] = bl.slotAfter(ops[i], es[i].Span(), i, earlier)
		}
		if early {
			ops[j] = bl.slotAfter(ops[j], es[j].Span(), j, earlier)
		}
	}
}

// readConflicts reports whether the inert operand e, read or moved after the
// late read x was due, could conflict with a loan x keeps alive: a move with
// any loan on what it moves, a read with an exclusive one. A literal or a
// constant reads no place.
func (bl *builder) readConflicts(e ast.Expr, x mir.Operand) bool {
	if !bl.keepsLoans(x) {
		return false
	}
	root := x.Place.Local
	if l, ok := bl.rootLocal(e); ok && l != root && bl.movesOut(e) {
		return true
	}
	return bl.readsLent(e, root)
}

// movesOut reports whether taking the value of the place e moves it.
func (bl *builder) movesOut(e ast.Expr) bool {
	f, ok := bl.in.Facts(bl.in.Type(e.ID()))
	return !ok || f.Kind != types.Plain
}

// lendable reports whether an exclusive loan held by the local by could cover
// a place of the local l: l is var, or it is or holds a mut reference, whose
// target can be borrowed again. A place of by itself is read through by, which
// is no conflict unless by is a struct holding a loan on one of its own fields.
func (bl *builder) lendable(l, by mir.LocalID) bool {
	d := &bl.b.Locals[l]
	if l == by {
		return d.Var && !bl.isPointer(d.Type)
	}
	f, ok := bl.in.Facts(d.Type)
	return d.Var || !ok || f.Kind != types.Plain
}

// readsLent reports whether the inert expression e reads a local that is
// lendable to root. An index and the receiver of Len are reads too. Its cases
// are inert's.
func (bl *builder) readsLent(e ast.Expr, root mir.LocalID) bool {
	switch x := unparen(e).(type) {
	case *ast.BasicLit, *ast.VariantExpr:
		return false
	case *ast.Ident:
		l, ok := bl.rootLocal(x)
		return ok && bl.lendable(l, root) // else a constant, a function, a variant, true or false
	case *ast.FieldExpr:
		return bl.in.Use(x.ID()).Kind == UseField && bl.readsLent(x.X, root)
	case *ast.UnaryExpr:
		return bl.readsLent(x.X, root)
	case *ast.CallExpr:
		r := recvExpr(x)
		return r != nil && bl.in.Call(x.ID()).Builtin == BLen && bl.readsLent(r, root)
	case *ast.IndexExpr:
		if len(x.Args) == 1 {
			if ie, ok := x.Args[0].(ast.Expr); ok {
				return bl.readsLent(ie, root) || bl.readsLent(x.X, root)
			}
		}
	}
	return true
}

// isPointer reports whether t is a bare reference or slice: a value of it
// holds no loan on the local it is in.
func (bl *builder) isPointer(t types.TypeID) bool {
	switch bl.tab.Kind(t) {
	case types.KRef, types.KMut, types.KSlice, types.KMutSlice, types.KStr:
		return true
	}
	return false
}

// stmtPos is a position in a body: before statement index of block.
type stmtPos struct {
	block mir.BlockID
	index int
}

func (p stmtPos) compare(q stmtPos) int {
	return cmp.Or(cmp.Compare(p.block, q.block), cmp.Compare(p.index, q.index))
}

func (bl *builder) here() stmtPos {
	return stmtPos{bl.cur, len(bl.b.Blocks[bl.cur].Stmts)}
}

// write is an assignment recorded by store: the statement at, whose operand op
// was due at load.
type write struct {
	load, at stmtPos
	op       int // an index of the rvalue's operands, or wholeValue
	self     bool
	reads    []mir.LocalID // the locals the target's index expressions name
}

// wholeValue is the op of a write whose right side itself reads a place: a
// length, a reborrow.
const wholeValue = -1

// store emits p = rv, where rv's operands were evaluated at load and p, the
// place of the expression target, after it. Each operand whose late read keeps a loan is recorded for
// loadBeforeWrites. With self, operand 0 reads the target (p op= v): it is due
// after the others, just before the write, and is recorded after them, since
// two reads due at one position are done in the recorded order.
func (bl *builder) store(p mir.Place, rv mir.Rvalue, load stmtPos, self bool, target ast.Expr, at source.Span) {
	if !bl.open() {
		return
	}
	stmt := bl.here()
	var reads []mir.LocalID
	record := func(load stmtPos, op int, self bool) {
		if reads == nil {
			reads = bl.indexReads(target)
		}
		bl.writes = append(bl.writes, write{load, stmt, op, self, reads})
	}
	switch rv.Kind {
	case mir.RvLen, mir.RvRef, mir.RvSlice:
		if bl.keepsLoans(mir.Copy(rv.Place)) {
			record(load, wholeValue, false)
		}
	default:
		for i := range operandCount(&rv) {
			if !(self && i == 0) && bl.keepsLoans(*bl.operandOf(&rv, i)) {
				record(load, i, self)
			}
		}
		if self && bl.keepsLoans(*bl.operandOf(&rv, 0)) {
			record(stmt, 0, self)
		}
	}
	bl.assign(p, rv, at)
}

// operandCount is the number of operands rv reads: A and B, or Ops.
func operandCount(rv *mir.Rvalue) int {
	switch rv.Kind {
	case mir.RvUse, mir.RvUnary, mir.RvCast, mir.RvRepeat:
		return 1
	case mir.RvBinary:
		return 2
	case mir.RvAggregate:
		return int(rv.Ops.Len)
	}
	return 0
}

// operandOf is operand i of rv.
func (bl *builder) operandOf(rv *mir.Rvalue, i int) *mir.Operand {
	switch {
	case rv.Kind == mir.RvAggregate:
		return &bl.b.Operands[rv.Ops.Start+uint32(i)]
	case i == 1:
		return &rv.B
	}
	return &rv.A
}

// insertion is a statement loadBeforeWrites adds at a position.
type insertion struct {
	at stmtPos
	st mir.Statement
}

// loadBeforeWrites gives each recorded operand that may hold a loan on its
// target, or on what an index of the target reads (mayHold), a temporary, assigned where the operand was due, so the
// loan can end before the write, exactly as with an explicit local. The slot
// rule (slotAfter) holds here too.
func (bl *builder) loadBeforeWrites() {
	var ins []insertion
	stmt := func(w write) *mir.Statement { return &bl.b.Blocks[w.at.block].Stmts[w.at.index] }
	// hold assigns v, the value w's statement reads, to a new temporary at
	// w.load and returns the temporary's operand.
	hold := func(w write, v mir.Rvalue, t types.TypeID) mir.Operand {
		sp := stmt(w).Span
		l := bl.b.AddLocal(mir.Local{Type: t, Kind: mir.LocalTemp, Loop: mir.NoLoop, Span: sp})
		ins = append(ins,
			insertion{w.load, mir.Statement{Kind: mir.StAssign, Place: bl.b.Place(l), Rvalue: v, Span: sp}},
			insertion{stmtPos{w.at.block, w.at.index + 1}, mir.Statement{Kind: mir.StScopeEnd, Local: l, Span: sp}})
		return bl.valueOfTemp(l, bl.b.Spans[sp])
	}
	for _, w := range bl.writes {
		st := stmt(w)
		rv := &st.Rvalue
		if w.op == wholeValue {
			if bl.mayHold(rv.Place.Local, st.Place, w.reads) {
				*rv = use(hold(w, *rv, rv.Type))
			}
			continue
		}
		x := *bl.operandOf(rv, w.op)
		if !bl.mayHold(x.Place.Local, st.Place, w.reads) {
			continue
		}
		first := 0
		if w.self {
			first = w.op // operand 0 is the target, due last
		}
		moved := false
		for i := first; i < w.op; i++ {
			moved = moved || movesRoot(*bl.operandOf(rv, i), x)
		}
		if moved {
			continue
		}
		for i := first; i < w.op; i++ {
			if e := bl.operandOf(rv, i); bl.lentBy(*e, x) {
				*e = hold(w, use(*e), bl.b.PlaceType(e.Place))
			}
		}
		*bl.operandOf(rv, w.op) = hold(w, use(x), bl.b.PlaceType(x.Place))
	}
	bl.insert(ins)
}

// insert adds each statement at its position, those of one position in order,
// and moves the lifetime points behind them. It builds each changed block once
// and returns the number of statements it wrote.
func (bl *builder) insert(ins []insertion) int {
	slices.SortStableFunc(ins, func(a, b insertion) int { return a.at.compare(b.at) })
	if bl.lifetimes != nil {
		// Index i of a block moves by the insertions before it. A point at an
		// insertion's own position stays: a read added there belongs to the
		// statement the point marks, and the end of a temporary added there
		// changes no named local.
		before := func(p stmtPos) int {
			n, _ := slices.BinarySearchFunc(ins, p, func(x insertion, p stmtPos) int { return x.at.compare(p) })
			return n
		}
		for k := range bl.lifetimes.Points {
			p := &bl.lifetimes.Points[k]
			p.Index += before(stmtPos{p.Block, p.Index}) - before(stmtPos{p.Block, 0})
		}
	}
	wrote := 0
	for len(ins) > 0 {
		b := ins[0].at.block
		n := 1
		for n < len(ins) && ins[n].at.block == b {
			n++
		}
		old := bl.b.Blocks[b].Stmts
		sts := make([]mir.Statement, 0, len(old)+n)
		from := 0
		for _, x := range ins[:n] {
			sts = append(append(sts, old[from:x.at.index]...), x.st)
			from = x.at.index
		}
		sts = append(sts, old[from:]...)
		bl.b.Blocks[b].Stmts = sts
		wrote += len(sts)
		ins = ins[n:]
	}
	return wrote
}

// lent reports whether this body borrows the local l, or the binding l is the
// narrowed copy of: a write of the copy conflicts with the binding's loans, so
// with r := &x, x = *r in the branch must read r first.
func (bl *builder) lent(l mir.LocalID) bool {
	for {
		if int(l) < len(bl.borrowed) && bl.borrowed[l] {
			return true
		}
		o, ok := bl.narrowOf[l]
		if !ok {
			return false
		}
		l = o
	}
}

// indexReads is the locals that the index expressions of the place e name.
func (bl *builder) indexReads(e ast.Expr) []mir.LocalID {
	reads := []mir.LocalID{}
	ast.Inspect(e, func(n ast.Node) bool {
		ix, ok := n.(*ast.IndexExpr)
		if !ok {
			return n != nil
		}
		for _, a := range ix.Args {
			ast.Inspect(a, func(n ast.Node) bool {
				if id, ok := n.(*ast.Ident); ok {
					if l, ok := bl.rootLocal(id); ok {
						reads = append(reads, l)
					}
				}
				return n != nil
			})
		}
		return true
	})
	return reads
}

// mayHold reports whether a loan the local r holds may cover the target p.
// The storage of p's root local is lent only by a borrow of it in this body.
// What p reaches through a reference may be lent to any other local; to r
// itself only when r is the root and lends a part of itself to another part.
// The target's index expressions are read after the right side and before the
// write, so a loan on a local they name (reads) counts too: with r := mut n,
// a[n] = *r reads r, then n.
func (bl *builder) mayHold(r mir.LocalID, p mir.Place, reads []mir.LocalID) bool {
	for _, l := range reads {
		if l != r && (bl.lent(l) || !bl.plain(bl.b.Locals[l].Type, source.Span{})) {
			return true
		}
	}
	lent := bl.lent(p.Local)
	if r == p.Local {
		return lent && !bl.isPointer(bl.b.Locals[r].Type)
	}
	if lent {
		return true
	}
	return slices.ContainsFunc(bl.b.Proj(p), func(s mir.Projection) bool { return s.Kind == mir.ProjDeref })
}
