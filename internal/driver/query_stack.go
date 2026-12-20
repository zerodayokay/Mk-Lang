// Why: a const fn parameter has a known callee at instantiation. Treating
// a forwarded comparator as an arbitrary call loses the stack bound of
// every caller of Slice.Sort.
// What: stackGraph and stackSource refine call sites for one stack query.
// How: collect the possible values of each const fn parameter from direct
// calls, including calls inside callbacks. Propagate them along forwarding
// edges to a fixed point, then follow each target at the actual invocation.
// Merging different callers can overestimate reach. An unknown input always
// leaves an indirect call. Other body queries keep their original graph.

package driver

import (
	"mk/internal/mir"
	"mk/internal/types"
)

// A stackFn is a const fn parameter, or a concrete item when param is
// zero. NoItem represents an unknown value.
type stackFn struct {
	item  types.ItemID
	param mir.LocalID
}

// stackSource follows only whole, single-definition temporaries, as
// mono's const argument lowering does. A runtime parameter, a projection
// or a value we cannot account for is never evidence of a direct call.
func (qx *queryIndex) stackSource(from types.ItemID, b *mir.Body, wr map[mir.LocalID]int, o mir.Operand) stackFn {
	for range 16 {
		switch o.Kind {
		case mir.OpConst:
			v := qx.w.tab.Consts().Get(o.Const)
			if len(v.Relocs) == 1 && v.Relocs[0].Kind == types.RelocFn && v.Relocs[0].Offset == 0 {
				return stackFn{item: v.Relocs[0].Fn.Item}
			}
		case mir.OpCopy, mir.OpMove:
			l := o.Place.Local
			if o.Place.Proj.Len != 0 || l == 0 || int(l) >= len(b.Locals) {
				break
			}
			if b.Locals[l].Kind == mir.LocalParam && wr[l] == 0 {
				if d, ok := qx.w.items.Get(from).Decl.(*types.FuncDecl); ok && int(l) <= len(d.Sig.Params) {
					p := d.Sig.Params[l-1]
					if p.Const && qx.w.tab.Get(p.Type).Kind == types.KFn {
						return stackFn{from, l}
					}
				}
			}
			if b.Locals[l].Kind != mir.LocalTemp || wr[l] != 1 {
				break
			}
			if rv := assignOf(b, l); rv != nil {
				switch rv.Kind {
				case mir.RvUse:
					o = rv.A
					continue
				case mir.RvFnRef:
					return stackFn{item: rv.Fn.Item}
				case mir.RvConstRef:
					if d, ok := qx.w.items.Get(rv.Item).Decl.(*types.ConstDecl); ok && d.HasValue {
						o = mir.Const(b.Locals[l].Type, d.Value)
						continue
					}
				}
			}
		}
		break
	}
	return stackFn{item: types.NoItem}
}

// stackGraph keeps reach and callback expansion bounded. It returns nil
// on a cut, since omitting any target could hide a longer chain or cycle.
func (qx *queryIndex) stackGraph(root types.ItemID) *queryIndex {
	graph := *qx
	graph.calls = map[types.ItemID][]callSite{}
	nodes := []types.ItemID{root}
	seen := map[types.ItemID]bool{root: true}
	visit := func(id types.ItemID) {
		if id != types.NoItem && !seen[id] {
			seen[id] = true
			nodes = append(nodes, id)
		}
	}
	type binding struct {
		slot   stackFn
		target types.ItemID
	}
	var pending []binding
	known := map[binding]bool{}
	bind := func(slot stackFn, target types.ItemID) {
		pair := binding{slot, target}
		if !known[pair] {
			known[pair] = true
			pending = append(pending, pair)
		}
	}
	forward := map[stackFn][]stackFn{}
	uses := map[types.ItemID]map[int]stackFn{}
	for i := 0; i < len(nodes); i++ {
		if len(nodes) >= maxReach {
			return nil
		}
		from := nodes[i]
		sites := qx.callsOf(from)
		graph.calls[from] = sites
		b := qx.bodyOf(from)
		var wr map[mir.LocalID]int
		source := func(o mir.Operand) stackFn {
			if wr == nil {
				wr = writes(b)
			}
			src := qx.stackSource(from, b, wr, o)
			// No values are supplied for the queried function's parameters.
			// A recursive back edge cannot make those arguments known.
			if src.param != 0 && from == root {
				return stackFn{item: types.NoItem}
			}
			return src
		}
		for j, site := range sites {
			if site.indirect {
				if site.value != nil {
					if src := source(*site.value); src.param != 0 {
						if uses[from] == nil {
							uses[from] = map[int]stackFn{}
						}
						uses[from][j] = src
					}
				}
				continue
			}
			visit(site.callee)
			d, ok := qx.w.items.Get(site.callee).Decl.(*types.FuncDecl)
			if !ok {
				continue
			}
			for p, param := range d.Sig.Params {
				if !param.Const || qx.w.tab.Get(param.Type).Kind != types.KFn {
					continue
				}
				dst := stackFn{site.callee, mir.LocalID(p + 1)}
				if !site.hasArgs || uint32(p) >= site.args.Len {
					bind(dst, types.NoItem)
					continue
				}
				src := source(b.Args[int(site.args.Start)+p].Operand)
				if src.param != 0 {
					forward[src] = append(forward[src], dst)
				} else {
					visit(src.item)
					bind(dst, src.item)
				}
			}
		}
	}
	// A target is added just once per slot, even through forwarding cycles.
	values := map[stackFn][]types.ItemID{}
	edges := 0
	for i := 0; i < len(pending); i++ {
		edges += len(forward[pending[i].slot])
		if len(pending) > maxReach || edges > maxReach {
			return nil
		}
		b := pending[i]
		values[b.slot] = append(values[b.slot], b.target)
		for _, dst := range forward[b.slot] {
			bind(dst, b.target)
		}
	}
	expanded := 0
	for _, from := range nodes {
		if len(uses[from]) == 0 {
			continue
		}
		var calls []callSite
		for i, site := range graph.calls[from] {
			slot, used := uses[from][i]
			targets := values[slot]
			if !used || len(targets) == 0 || known[binding{slot, types.NoItem}] {
				calls = append(calls, site)
				continue
			}
			expanded += len(targets)
			if expanded > maxReach {
				return nil
			}
			for _, target := range targets {
				// No argument mapping for synthetic edges. A cycle back
				// through a callback must not get an accidental depth proof.
				calls = append(calls, callSite{callee: target, at: site.at, line: site.line})
			}
		}
		graph.calls[from] = calls
	}
	return &graph
}
