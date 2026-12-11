// Why: public compatibility, documentation and editors need one semantic contract.
// What: versioned function facts and optional evidence for on-demand inspection.
// How: project the checked signature once, then follow only propagating MIR edges.
package driver

import (
	"slices"
	"strings"

	"mk/internal/mir"
	"mk/internal/types"
)

type FunctionFacts struct {
	Version int         `json:"version"`
	Flow    *FlowReport `json:"flow"`
	Effects []string    `json:"effects"`
	Events  []EventFact `json:"events,omitempty"`
	Errors  []string    `json:"errors"`
	Bounds  []BoundFact `json:"bounds,omitempty"`
}

type EventFact struct {
	Parameter   int    `json:"parameter"`
	Event       string `json:"event"`
	Invalidates bool   `json:"invalidates"`
}

type BoundFact struct {
	Parameter string `json:"parameter"`
	Requires  string `json:"requires"`
}

func (qx *queryIndex) functionFacts(e qEntry, s *types.Signature) *FunctionFacts {
	f := &FunctionFacts{Version: 1, Flow: qx.flowReport(e, s), Effects: strings.Fields(s.Effects.String()), Errors: qx.memberNames(s.Errors)}
	for _, cl := range s.Validity {
		f.Events = append(f.Events, EventFact{int(cl.Param), cl.Event, cl.Invalidates})
	}
	for _, g := range s.Generics {
		for _, b := range g.Bounds {
			f.Bounds = append(f.Bounds, BoundFact{qx.str(g.Name), qx.boundString(b, s.Generics)})
		}
	}
	return f
}

type Evidence struct {
	Errors       []string `json:"reachable_errors"`
	Propagations []string `json:"propagations"`
	Unresolved   []string `json:"unresolved,omitempty"`
	Allocations  []string `json:"allocations"`
}

// A try forwards every error. A handled call contributes no automatic
// propagation. For a forwarded union or indirect call retain the declared
// set rather than offering an unsound narrowing.
func (qx *queryIndex) evidence(e qEntry) *Evidence {
	ev := &Evidence{Errors: []string{}, Propagations: []string{}, Allocations: []string{}}
	if !qx.isFunc(e) {
		return ev
	}
	r, _ := qx.walk(e.id, nil)
	for _, id := range r.order {
		if qx.allocRoot(id) {
			ev.Allocations = append(ev.Allocations, qx.path(r, id))
		}
	}
	if r.cut {
		ev.Unresolved = append(ev.Unresolved, "allocation graph limit")
	}
	queue := []types.ItemID{e.id}
	paths := map[types.ItemID]string{e.id: e.name}
	add := func(name string) {
		if !slices.Contains(ev.Errors, name) {
			ev.Errors = append(ev.Errors, name)
		}
	}
	for len(queue) > 0 {
		id := queue[0]
		queue = queue[1:]
		path := paths[id]
		sig := qx.funcSig(id)
		if sig == nil || len(qx.w.tab.Members(sig.Errors)) == 0 {
			continue
		}
		fallback := func(why string) {
			ev.Unresolved = append(ev.Unresolved, path+" "+why)
			for _, name := range qx.memberNames(sig.Errors) {
				add(name)
			}
		}
		b := qx.bodyOf(id)
		if b == nil {
			fallback("body unavailable")
			continue
		}
		for _, bl := range b.Blocks {
			for _, st := range bl.Stmts {
				if st.Kind == mir.StAssign && st.Rvalue.Kind == mir.RvAggregate && st.Rvalue.Agg == mir.AggError {
					it := qx.w.items.Get(st.Rvalue.Item)
					for _, member := range qx.w.tab.Members(sig.Errors) {
						if !member.IsParam && member.Item == it.ID {
							name := qx.str(it.Name) + "  " + qx.modPath(qx.w.items.Module(it.Module).Path)
							add(name)
							at, _ := qx.at(b, st.Span)
							ev.Propagations = append(ev.Propagations, path+" -> "+name+" at "+at)
						}
					}
				}
			}
			t := bl.Term
			at, _ := qx.at(b, t.Span)
			if t.Kind == mir.TermReturn && (t.Exit == mir.ExitMayBeError || t.Exit == mir.ExitFail && !t.NewError) {
				fallback("forwarded error at " + at)
			}
			if t.Kind != mir.TermTailCall && (t.Kind != mir.TermCall || !t.HasErr || t.Err.Kind != mir.EdgeTry) {
				continue
			}
			if t.Callee.Kind != mir.CallDirect {
				fallback("indirect propagation at " + at)
				continue
			}
			fn := t.Callee.Fn.Item
			edge := path + " -> " + qx.name(fn) + " at " + at
			ev.Propagations = append(ev.Propagations, edge)
			if s := qx.funcSig(fn); s != nil && len(s.Generics) > 0 {
				fallback("generic propagation at " + at)
			}
			if paths[fn] == "" {
				paths[fn] = edge
				queue = append(queue, fn)
			}
		}
	}
	slices.Sort(ev.Errors)
	return ev
}

func (qx *queryIndex) factsAnswer(a *QueryAnswer, e qEntry) []string {
	s := qx.funcSig(e.id)
	if s == nil {
		a.Found = false
		return []string{e.name + " is not a function"}
	}
	a.Facts = qx.functionFacts(e, s)
	a.Flow = a.Facts.Flow
	a.Evidence = qx.evidence(e)
	var lines []string
	a.Effects, lines = qx.effects(e)
	lines = append([]string{qx.sigLine(e.name, s)}, lines...)
	for _, b := range a.Facts.Bounds {
		lines = append(lines, b.Parameter+" requires "+b.Requires)
	}
	for _, site := range a.Evidence.Allocations {
		lines = append(lines, "allocator "+site)
	}
	lines = append(lines, "reachable errors ["+strings.Join(a.Evidence.Errors, ", ")+"]")
	lines = append(lines, a.Evidence.Propagations...)
	lines = append(lines, a.Evidence.Unresolved...)
	return lines
}

type CacheFact struct {
	Version  int    `json:"version"`
	Module   string `json:"module"`
	Decision string `json:"decision"`
	Reason   string `json:"reason"`
}
