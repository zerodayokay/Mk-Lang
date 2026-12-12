// Why: an exit may share its cleanup tail with another edge, so block order
// alone cannot recover the source exit or the order of its registrations.
// What: LifetimeTrace, a source map for a single tooling-only lowering.
// How: capture statement boundaries and the scope stack before each exit.
// Keep the guard block IDs for borrow's per-edge onerr decisions.

package lower

import (
	"mk/internal/mir"
	"mk/internal/source"
)

type LifetimePoint struct {
	At     source.Span
	Block  mir.BlockID
	Index  int
	Active []mir.DeferID
}

type LifetimeAction struct {
	Defer  mir.DeferID
	Guard  mir.BlockID
	Join   mir.LocalID
	Cancel bool
}

type LifetimeExit struct {
	At      source.Span
	Block   mir.BlockID
	Kind    string
	Actions []LifetimeAction
	Locals  []mir.LocalID
}

type LifetimeTrace struct {
	Consumes []mir.LocalID // guarded onerr resource indexed by DeferID
	points   bool
	Points   []LifetimePoint
	Exits    []LifetimeExit
	current  int
}

// TraceLifetimes runs the regular builder with source boundaries enabled,
// before any block renumbering. No cached or executable MIR is modified.
func TraceLifetimes(cfg *Config, in Input, points bool) (*mir.Body, *LifetimeTrace) {
	bl := newBuilder(cfg, in)
	bl.lifetimes = &LifetimeTrace{current: -1, points: points}
	bl.lowerBody()
	return bl.b, bl.lifetimes
}

func (bl *builder) lifetimePoint(at source.Span) {
	if !bl.lifetimes.points || !bl.open() {
		return
	}
	p := LifetimePoint{At: at, Block: bl.cur, Index: len(bl.b.Blocks[bl.cur].Stmts)}
	for i := len(bl.scopes) - 1; i >= 0; i-- {
		ds := bl.scopes[i].cleanups
		for j := len(ds) - 1; j >= 0; j-- {
			p.Active = append(p.Active, ds[j])
		}
	}
	bl.lifetimes.Points = append(bl.lifetimes.Points, p)
}

func (bl *builder) traceExit(from int, kind exitKind, isBreak, runsOnerr bool, at source.Span) {
	t := bl.lifetimes
	t.current = -1
	if !bl.open() {
		return
	}
	x := LifetimeExit{At: at, Block: bl.cur, Kind: "normal"}
	switch kind {
	case exitReturn:
		if at.End != bl.in.Root().Span().End || at.End-at.Start != 1 {
			x.Kind = "return"
		}
	case exitBreak:
		x.Kind = "continue"
		if isBreak {
			x.Kind = "break"
		}
	case exitFail:
		x.Kind = "fail"
	case exitTry:
		x.Kind = "try"
	}
	if x.Kind == "normal" && bl.origin == mir.OriginBody {
		bl.lifetimePoint(at)
	}
	for i := len(bl.scopes) - 1; i >= from; i-- {
		s := &bl.scopes[i]
		for j := len(s.cleanups) - 1; j >= 0; j-- {
			id := s.cleanups[j]
			if !bl.b.Defers[id].Onerr || runsOnerr {
				x.Actions = append(x.Actions, LifetimeAction{Defer: id, Guard: mir.NoBlock, Join: mir.NoLocal})
			}
		}
		if s.kind == scopeStmtScope && s.scopeVar != mir.NoLocal {
			x.Actions = append(x.Actions, LifetimeAction{Defer: mir.NoDefer, Guard: mir.NoBlock, Join: s.scopeVar, Cancel: kind != exitFall})
		}
		x.Locals = append(x.Locals, s.locals...)
	}
	if bl.origin != mir.OriginBody && len(x.Actions) == 0 {
		return
	}
	t.current = len(t.Exits)
	t.Exits = append(t.Exits, x)
}

func (bl *builder) recordGuard(id mir.DeferID) {
	t := bl.lifetimes
	if t == nil || t.current < 0 {
		return
	}
	a := t.Exits[t.current].Actions
	for i := range a {
		if a[i].Defer == id {
			a[i].Guard = bl.cur
			return
		}
	}
}
