// Why: A scalar can become stale after the loan used to compute it has ended.
// What: checked, parameter-relative validity clauses on ordinary functions.
// How: propagate event and result summaries backwards through callers, then
// check each caller over its CFG. A missing or ambiguous owner aliases all.

package driver

import (
	"mk/internal/diag"
	"mk/internal/mir"
	"mk/internal/types"
)

type eventKey struct {
	owner types.TypeID
	name  string
}
type validityPolicy struct {
	declared        bool
	sources, events map[types.ItemID]types.ParamIndex
	changed         bool
}

type eventOwners map[mir.LocalID]mir.LocalID

// Resolve reborrows and reference copies independent of block numbering.
// A local with conflicting incoming origins loses precision permanently.
func (qx *queryIndex) eventOwners(b *mir.Body) eventOwners {
	out := eventOwners{}
	isRef := func(l mir.LocalID) bool {
		if int(l) >= len(b.Locals) || b.Locals[l].Type == types.NoType {
			return false
		}
		k := qx.w.tab.Get(b.Locals[l].Type).Kind
		return k == types.KMut || k == types.KRef
	}
	put := func(l, r mir.LocalID) {
		if prev, ok := out[l]; ok && prev != r {
			r = mir.NoLocal
		}
		out[l] = r
	}
	for i, l := range b.Locals {
		id := mir.LocalID(i)
		if !isRef(id) || l.Kind == mir.LocalParam {
			out[id] = id
		}
	}
	for _, bl := range b.Blocks {
		for _, st := range bl.Stmts {
			if st.Kind != mir.StAssign || st.Place.Proj.Len != 0 || !isRef(st.Place.Local) {
				continue
			}
			r := mir.NoLocal
			switch rv := st.Rvalue; rv.Kind {
			case mir.RvRef:
				r = rv.Place.Local
			case mir.RvUse:
				if rv.A.Kind == mir.OpMove || rv.A.Kind == mir.OpCopy {
					r = rv.A.Place.Local
				}
			}
			put(st.Place.Local, r)
		}
		if t := bl.Term; t.Kind == mir.TermCall && t.Dest.Proj.Len == 0 && isRef(t.Dest.Local) {
			put(t.Dest.Local, mir.NoLocal)
		}
	}
	return out
}

func (o eventOwners) argument(b *mir.Body, t mir.Terminator, p types.ParamIndex) mir.LocalID {
	if p == 0 || uint32(p) > t.Args.Len {
		return mir.NoLocal
	}
	arg := b.Args[t.Args.Start+uint32(p)-1].Operand
	if arg.Kind != mir.OpMove && arg.Kind != mir.OpCopy {
		return mir.NoLocal
	}
	l := arg.Place.Local
	for n := 0; n <= len(o); n++ {
		root, ok := o[l]
		if !ok {
			return mir.NoLocal
		}
		if root == l {
			return l
		}
		l = root
	}
	return mir.NoLocal
}

func (v *validityPolicy) merge(m map[types.ItemID]types.ParamIndex, id types.ItemID, param types.ParamIndex) {
	if old, ok := m[id]; ok {
		if old == 0 || old == param {
			return
		}
		param = 0
	}
	m[id] = param
	v.changed = true
}

func eventFormal(b *mir.Body, l mir.LocalID) types.ParamIndex {
	if int(l) < len(b.Locals) && b.Locals[l].Kind == mir.LocalParam {
		return b.Locals[l].Param
	}
	return 0
}

func (v *validityPolicy) recordResult(id types.ItemID, b *mir.Body, l mir.LocalID) {
	v.merge(v.sources, id, eventFormal(b, l))
}

// Only summaries that can escape the current frame affect its callers.
// Local event owners cannot refer to another frame's local by value.
func (qx *queryIndex) propagateEvents(v *validityPolicy, id types.ItemID, b *mir.Body) bool {
	hasSource := false
	var owners eventOwners
	for _, bl := range b.Blocks {
		t := bl.Term
		if t.Kind != mir.TermCall && t.Kind != mir.TermTailCall {
			continue
		}
		if t.Callee.Kind != mir.CallDirect {
			v.merge(v.events, id, 0)
			continue
		}
		callee := t.Callee.Fn.Item
		_, src := v.sources[callee]
		hasSource = hasSource || src
		p, event := v.events[callee]
		if !event {
			if !src && qx.bodyOf(callee) == nil {
				v.merge(v.events, id, 0)
			}
			continue
		}
		if owners == nil {
			owners = qx.eventOwners(b)
		}
		root := owners.argument(b, t, p)
		if f := eventFormal(b, root); f != 0 || root == mir.NoLocal {
			v.merge(v.events, id, f)
		}
	}
	return hasSource
}

func (p *pipeline) checkValidityContracts(builds []*build, qx *queryIndex) {
	var keys []eventKey
	policies := map[eventKey]*validityPolicy{}
	var ids []types.ItemID
	for _, build := range builds {
		for _, m := range build.mods {
			if m.mod == nil {
				continue
			}
			for _, id := range m.mod.Items {
				it := qx.w.items.Get(id)
				if it.Kind == types.KindFunc || it.Kind == types.KindTest || it.Kind == types.KindLiteral {
					ids = append(ids, id)
				}
				sig := qx.funcSig(id)
				if sig == nil {
					continue
				}
				for _, cl := range sig.Validity {
					key := eventKey{qx.w.tab.Get(sig.Params[cl.Param-1].Type).Elem, cl.Event}
					v := policies[key]
					if v == nil {
						keys = append(keys, key)
						v = &validityPolicy{declared: true, sources: map[types.ItemID]types.ParamIndex{}, events: map[types.ItemID]types.ParamIndex{}}
						policies[key] = v
					}
					if cl.Invalidates {
						v.merge(v.events, id, cl.Param)
					} else {
						v.merge(v.sources, id, cl.Param)
					}
				}
			}
		}
	}
	for _, key := range keys {
		v := policies[key]
		var readers []types.ItemID
		for v.changed {
			v.changed = false
			readers = readers[:0]
			for _, id := range ids {
				b := qx.bodyOf(id)
				if b == nil || len(b.Blocks) == 0 || !qx.propagateEvents(v, id, b) {
					continue
				}
				readers = append(readers, id)
				qx.checkValidity(qEntry{id: id}, b, v, key.name, key.name)
			}
		}
		for _, id := range readers {
			report, _ := qx.checkValidity(qEntry{id: id}, qx.bodyOf(id), v, key.name, key.name)
			for _, use := range report.Stale {
				span := use.span
				if span.File == 0 {
					span = qx.w.items.Get(id).Span
				}
				p.diags = append(p.diags, diag.New(diag.E0611, span,
					use.Holder+" from "+use.Origin+" may be stale after "+key.name+" at "+use.Invalidated+" (read at "+use.Read+")").
					Text("event", key.name).Text("origin", use.Origin).Text("invalidated", use.Invalidated))
			}
		}
	}
}
