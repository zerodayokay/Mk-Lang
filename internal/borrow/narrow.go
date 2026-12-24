// Why: inside `if T is X` a plain binding of type T is read as an X through a
// local of its own, its narrowed copy. The two are one value to the program: a
// loan on the binding restricts what the branch does under the copy's name.
//
// What: findNarrowed (which local is the narrowed copy of which), narrowedBase,
// baseAccess (an access of the copy judged against the binding's loans) and
// reportedBack.
//
// How: lower gives the copy the binding's name and declaration span, which no
// other two locals share. The value is copied where the branch starts, a read
// there, so afterwards only a change has to be judged again.

package borrow

import "mk/internal/mir"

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
