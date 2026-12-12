// Why: editor and agent answers need the same live holders and move states
// as the diagnostics, including branches, split fields and reassignment.
// What: an opt-in view of replay, with one full snapshot and sparse events.
// How: observe final entry states only. Reset the view on the whole-root
// retry, and retain no solver state or interned set IDs in the answer.

package borrow

import "mk/internal/mir"

type LifetimeUse struct {
	Local mir.LocalID
	Block mir.BlockID
	Span  mir.SpanID
}

type HeldLoan struct {
	Holder    mir.LocalID
	Place     string
	Exclusive bool
	Span      mir.SpanID
}

type LifetimeView struct {
	Block mir.BlockID
	Index int
	// Guards selects locals to inspect at wait sites. Waits is keyed by
	// block and statement index (including the terminator).
	Guards []mir.LocalID
	Waits  map[Location]bool

	Reached     bool
	Reachable   []bool
	Active      []mir.LocalID
	Loans       []HeldLoan
	Held        map[Location][]mir.LocalID
	Uses, Moves []LifetimeUse
}

type Location struct {
	Block mir.BlockID
	Index int
}

func InspectLifetimes(body *mir.Body, env *Env, view *LifetimeView) *Result {
	return checkBody(body, env, view)
}

func (c *checker) startView() {
	v := c.view
	*v = LifetimeView{Block: v.Block, Index: v.Index, Waits: v.Waits, Guards: v.Guards, Reachable: make([]bool, len(c.entries)), Held: make(map[Location][]mir.LocalID)}
	for b, st := range c.entries {
		v.Reachable[b] = st != nil
	}
}

func (c *checker) observe(st *state, ctx *stmtCtx) {
	v := c.view
	for _, u := range c.sets.get(c.live.uses[ctx.b][ctx.i]) {
		if int(u) < len(c.body.Locals) {
			v.Uses = append(v.Uses, LifetimeUse{mir.LocalID(u), ctx.b, ctx.span})
			// Follow a local loan through its live holders. This prevents
			// suggesting early release while a derived view is still used.
			for _, id := range c.sets.get(st.get(rootID(u)).held) {
				q := c.loans[id]
				if q.place == noPath || q.deep || !c.holderLive(st, ctx, rootID(u), c.sets.of(id), false) {
					continue
				}
				root := c.paths.get(q.place).root
				if int(root) < len(c.body.Locals) && root != rootID(u) {
					v.Uses = append(v.Uses, LifetimeUse{mir.LocalID(root), ctx.b, ctx.span})
				}
			}
		}
	}
	site := Location{ctx.b, ctx.i}
	if v.Waits[site] {
		for _, g := range v.Guards {
			if initOf(st.get(rootID(g))) == initI {
				v.Held[site] = append(v.Held[site], g)
			}
		}
	}
	if ctx.b != v.Block || ctx.i != v.Index {
		return
	}
	v.Reached = true
	for i, l := range c.body.Locals {
		if l.Kind != mir.LocalUser && l.Kind != mir.LocalParam && l.Kind != mir.LocalScope {
			continue
		}
		r := rootID(i)
		e := st.get(r)
		if initOf(e)&initI == 0 {
			continue
		}
		v.Active = append(v.Active, mir.LocalID(i))
		for _, id := range c.sets.get(e.held) {
			q := c.loans[id]
			if q.deep || q.slot || !c.holderLive(st, ctx, r, c.sets.of(id), false) {
				continue
			}
			var place string
			switch {
			case q.place != noPath:
				place = c.placeString(q.place)
			case q.abstract:
				place = c.paramName(q.param)
				if q.inner {
					place = "*" + place
				}
			case q.static:
				place = "static"
			default:
				continue
			}
			v.Loans = append(v.Loans, HeldLoan{mir.LocalID(i), place, q.excl, q.site})
		}
	}
}
