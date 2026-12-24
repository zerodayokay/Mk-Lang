// Why: inside `if T is X` a binding of type T is read as an X through a local
// of its own, its narrowed copy. The two are one value to the program: a loan
// on the binding restricts what the branch does under the copy's name, and
// what the branch does with a value that is not plain is done to the binding.
//
// What: findNarrowed (which local is the narrowed copy of which), narrowedBase,
// baseAccess (an access of the copy judged against the binding's loans),
// reportedBack, narrowMove (a value that is not plain handed to the copy and back) and
// e0411Param.
//
// How: lower gives the copy the binding's name and declaration span, which no
// other two locals share. A plain value is copied where the branch starts, a
// read there, so afterwards only a change has to be judged again. A value that
// is not plain is moved to the copy, and back on every edge that leaves the
// branch: each move carries the whole state along (assigned, moved, changed),
// so a value the branch consumed is consumed after it, at the same sites.

package borrow

import (
	"mk/internal/mir"
	"mk/internal/types"
)

// findNarrowed fills c.narrowed: the binding each narrowed copy stands for.
func (c *checker) findNarrowed() {
	b := c.body
	for i := range b.Blocks {
		t := &b.Blocks[i].Term
		if t.Kind != mir.TermTypeTest {
			continue
		}
		for k := range b.Blocks[t.Yes].Stmts {
			st := &b.Blocks[t.Yes].Stmts[k]
			from, to, ok := narrowCopy(st)
			if !ok || to != st.Place.Local || b.Locals[to].Kind != mir.LocalUser ||
				b.Locals[from].Name != b.Locals[to].Name || b.Locals[from].Span != b.Locals[to].Span {
				continue
			}
			if c.narrowed == nil {
				c.narrowed = map[rootID]rootID{}
			}
			c.narrowed[rootID(to)] = rootID(from)
		}
	}
}

// narrowedBase is the binding (or the outer branch's copy of it) that r is the
// narrowed copy of, noRoot for any other root.
func (c *checker) narrowedBase(r rootID) rootID {
	if b, ok := c.narrowed[r]; ok {
		return b
	}
	return noRoot
}

// baseAccess judges an access of a narrowed copy that changes, borrows `mut`
// or moves p against the loans on the same place of the binding. A read needs
// none: an exclusive loan live here was live where the branch starts, and the
// copy was read there. The assignment that makes the copy is no change either.
func (c *checker) baseAccess(st *state, ctx *stmtCtx, p pathID, col column, skip func(loanID) bool) {
	if col != colWrite && col != colMut && col != colMove {
		return
	}
	if !ctx.term {
		s := &c.body.Blocks[ctx.b].Stmts[ctx.i]
		if from, to, ok := narrowCopy(s); ok && s.Place.Local == to && c.narrowedBase(rootID(to)) == rootID(from) {
			return
		}
	}
	pi := c.paths.get(p)
	b := c.narrowedBase(pi.root)
	if b == noRoot {
		return
	}
	q := c.paths.intern(b, c.body.Locals[c.roots[b].local].Type, pi.steps, pi.types)
	n := len(c.diags)
	c.access(st, ctx, q, col, skip)
	if len(c.diags) > n {
		if c.narrowHit == nil {
			c.narrowHit = map[rootID]bool{}
		}
		c.narrowHit[b] = true
	}
}

// reportedBack reports whether the statement at ctx writes a narrowed copy
// back to its binding r after a change in the branch was already reported
// against a loan on r: the same conflict, seen once more.
func (c *checker) reportedBack(ctx *stmtCtx, r rootID) bool {
	if ctx.term || !c.narrowHit[r] {
		return false
	}
	s := &c.body.Blocks[ctx.b].Stmts[ctx.i]
	from, to, ok := narrowCopy(s)
	return ok && s.Place.Local == from && rootID(from) == r && c.narrowedBase(rootID(to)) == r
}

// narrowMove is the transfer of a move between a binding and its narrowed
// copy, where the copy is not plain; it reports whether s is one.
//
// Into the copy it is a read of the binding, which a shared loan allows, but
// for a type that can change under a shared loan (a Cell): the two would then
// differ, so it is a move. On the way back a loan through a reference in the
// value must have ended, since it is on the copy's place and would no longer
// meet the binding's accesses; the copy's scope end judges the other loans. A
// value left that is not linear needs no consuming after the branch.
func (c *checker) narrowMove(st *state, ctx *stmtCtx, s *mir.Statement) bool {
	if c.narrowed == nil || s.Rvalue.A.Kind != mir.OpMove {
		return false
	}
	if _, _, ok := narrowCopy(s); !ok {
		return false
	}
	from, to := rootID(s.Rvalue.A.Place.Local), rootID(s.Place.Local)
	in := c.narrowedBase(to) == from
	if !in && c.narrowedBase(from) != to || in && c.roots[to].plain {
		return false
	}
	src := st.get(from)
	init := initOf(src)
	p := c.paths.ofPlace(c.body, c.tab, s.Rvalue.A.Place)
	switch {
	case init&(initI|initN) == 0: // nothing is there to read
	case in:
		col := colMove
		if c.w.factsOf(c.roots[to].typ).Freeze {
			col = colRead
		}
		c.access(st, ctx, p, col, nil)
	default:
		c.ownAccess(st, ctx, p, colMove, func(l loanID) bool {
			return c.paths.get(c.loans[l].place).derefs == 0
		})
		if !c.roots[from].linear && init&initI != 0 {
			init = init&^initI | initN
		}
	}
	h := c.held(st, from)
	c.setHeld(st, from, emptySet)
	c.put(st, from, entry{init: initM, changed: src.changed})
	c.put(st, to, entry{init: init, moved: src.moved, changed: c.sets.unite(src.changed, st.get(to).changed)})
	c.setHeld(st, to, h)
	return true
}

// e0411Param reports whether root r is a parameter E0411 protects: a
// by-value, non-plain parameter of a fallible function, or a narrowed copy of
// one.
func (c *checker) e0411Param(r rootID) bool {
	ri := &c.roots[r]
	if b := c.narrowedBase(r); b != noRoot && !ri.plain {
		return c.e0411Param(b)
	}
	return ri.kind == rkParam && ri.byValueParam && !ri.plain && c.env.Sig != nil && c.env.Sig.Errors != types.EmptyErrors
}
