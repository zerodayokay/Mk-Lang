// Why: a statement may move a value out of its root and then, before it ends,
// access a place that value borrows: a later operand of the same literal, or
// the place the statement assigns. A value being moved counts as a holder of
// its own loans (doc/memory.md R5), and no other root holds them there.
//
// What: the value slots: addValueSlots (setup), heldOperands and
// aggOperand (an aggregate's operands), assignedFrom, resultHeld and
// holdAssigned (the value a statement writes), holdValue, valueSlot and
// dropValues.
//
// How: a body has one pool of slot roots, reused by every statement, since a
// value slot lives no longer than its statement. ctx.values counts the slots
// formed so far, and rootLive counts each of them as live. A value is held
// only when an access still to come in its statement could meet a loan on the
// accessed root, so a literal of values nothing borrows forms none. Only access
// reads them, and it runs in the report pass alone, so the fixpoint forms none.

package borrow

import "mk/internal/mir"

// addValueSlots makes the pool: as many roots as the most values one
// statement may hold at once, and one for the value written to a borrowed
// place. Every loan with a place must exist.
func (c *checker) addValueSlots() {
	n := 0
	for bi := range c.body.Blocks {
		blk := &c.body.Blocks[bi]
		for si := range blk.Stmts {
			s := &blk.Stmts[si]
			if s.Kind != mir.StAssign {
				continue
			}
			if k := c.heldOperands(s); k > n {
				n = k
			}
			if n == 0 {
				if _, ok := c.assignedFrom(s); ok {
					n = 1
				}
			}
		}
		if t := &blk.Term; n == 0 && isCall(t) && c.resultHeld(t) {
			n = 1
		}
	}
	c.values = rootID(len(c.roots))
	for range n {
		c.addRoot(rootInfo{kind: rkValue, local: mir.NoLocal, carrier: true})
	}
}

// borrowedRoot reports whether the body borrows any place of pl's root: only
// then can an access of pl meet a loan.
func (c *checker) borrowedRoot(pl mir.Place) bool {
	return len(c.loansOn(rootID(pl.Local))) > 0
}

// heldOperands is how many leading operands of assignment s are followed by
// an access that could meet a loan, a later operand's or the destination's:
// 0 for anything but an aggregate.
func (c *checker) heldOperands(s *mir.Statement) int {
	if s.Rvalue.Kind != mir.RvAggregate {
		return 0
	}
	ops := c.body.Operands[s.Rvalue.Ops.Start:s.Rvalue.Ops.End()]
	if c.borrowedRoot(s.Place) {
		return len(ops)
	}
	for i := len(ops) - 1; i > 0; i-- {
		if o := ops[i]; (o.Kind == mir.OpCopy || o.Kind == mir.OpMove) && c.borrowedRoot(o.Place) {
			return i
		}
	}
	return 0
}

// holdValue makes a value slot hold S, the loans of a value of the statement
// at ctx: from is the whole local it was moved out of, which names the slot in
// a diagnostic, or NoLocal for a value the statement itself makes.
func (c *checker) holdValue(st *state, ctx *stmtCtx, S setID, from mir.LocalID) {
	if !c.report || S == emptySet {
		return
	}
	r := c.values + rootID(ctx.values)
	c.roots[r].local = from
	c.setHeld(st, r, S)
	ctx.values++
}

// movedWhole reports whether o moves a whole local, which empties it. After
// any other read, a take of a part included, the root keeps the loans and is
// live, since the statement uses it.
func movedWhole(o mir.Operand) bool { return o.Kind == mir.OpMove && o.Place.Proj.Len == 0 }

// aggOperand is operandFV for an operand of an aggregate; hold keeps the
// operand's value a holder for the rest of the statement.
func (c *checker) aggOperand(st *state, ctx *stmtCtx, o mir.Operand, hold bool) (setID, fvID) {
	S, fv := c.operandFV(st, ctx, o)
	if hold && movedWhole(o) {
		c.holdValue(st, ctx, S, o.Place.Local)
	}
	return S, fv
}

// assignedFrom reports whether assignment s puts a value that may hold loans
// into a place whose root the body borrows, and that no root holds while the
// place is written: a whole local moved, named by the first result, or a
// borrow the statement makes. An aggregate's operands hold their own.
func (c *checker) assignedFrom(s *mir.Statement) (mir.LocalID, bool) {
	if !c.borrowedRoot(s.Place) {
		return mir.NoLocal, false
	}
	switch rv := &s.Rvalue; rv.Kind {
	case mir.RvUse, mir.RvCast:
		if movedWhole(rv.A) {
			return rv.A.Place.Local, c.roots[rv.A.Place.Local].carrier
		}
	case mir.RvRef, mir.RvSlice:
		return mir.NoLocal, true
	}
	return mir.NoLocal, false
}

// resultHeld is assignedFrom for the result of call t.
func (c *checker) resultHeld(t *mir.Terminator) bool {
	return c.borrowedRoot(t.Dest) && c.w.carrier(c.body.PlaceType(t.Dest))
}

// holdAssigned keeps S, the loans of the value s assigns, held while its
// destination is written.
func (c *checker) holdAssigned(st *state, ctx *stmtCtx, s *mir.Statement, S setID) {
	if from, ok := c.assignedFrom(s); ok {
		c.holdValue(st, ctx, S, from)
	}
}

// valueSlot reports whether r is a value slot formed by the statement at ctx.
func (c *checker) valueSlot(ctx *stmtCtx, r rootID) bool {
	return r >= c.values && r < c.values+rootID(ctx.values)
}

// dropValues ends the statement's value slots.
func (c *checker) dropValues(st *state, ctx *stmtCtx) {
	for ; ctx.values > 0; ctx.values-- {
		c.put(st, c.values+rootID(ctx.values-1), entry{})
	}
}
