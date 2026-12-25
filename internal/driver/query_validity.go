// Why: a scalar copied out of a view can outlive the loan that kept it current.
// What: a project-selected source and invalidator and a list of potentially stale uses.
// How: a forward may-analysis over MIR joins fresh and stale provenance at control-flow merges.
package driver

import (
	"maps"
	"slices"
	"strings"

	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

type ValidityReport struct {
	Version     int        `json:"version"`
	Source      string     `json:"source"`
	Invalidator string     `json:"invalidator"`
	Stale       []StaleUse `json:"stale"`
	Unresolved  []string   `json:"unresolved,omitempty"`
}
type StaleUse struct {
	span        source.Span
	Holder      string `json:"holder"`
	Origin      string `json:"origin"`
	Invalidated string `json:"invalidated"`
	Read        string `json:"read"`
}

// Keep one concrete witness for each non-empty bit, independent of iteration count.
type validityValue struct {
	fresh, stale, at string
	owner            mir.LocalID
}

func (v *validityValue) join(o validityValue) bool {
	before := *v
	if v.fresh == "" {
		v.fresh, v.owner = o.fresh, o.owner
	} else if o.fresh != "" && v.owner != o.owner {
		v.owner = mir.NoLocal
	}
	if v.stale == "" {
		v.stale, v.at = o.stale, o.at
	}
	return before != *v
}

// Field zero represents the whole local. Track the first named field of
// struct and record places separately and merge deeper projections.
type validityKey struct {
	local mir.LocalID
	field uint32
}
type validityState map[validityKey]validityValue

func validityPlace(b *mir.Body, p mir.Place) validityKey {
	k := validityKey{local: p.Local}
	if steps := b.Proj(p); len(steps) > 0 && steps[0].Kind == mir.ProjField && !steps[0].FieldLoop {
		k.field = steps[0].A + 1
	}
	return k
}

func (s validityState) kill(l mir.LocalID) {
	for k := range s {
		if k.local == l {
			delete(s, k)
		}
	}
}
func (s validityState) load(k validityKey) validityValue {
	v := s[validityKey{local: k.local}]
	if k.field != 0 {
		v.join(s[k])
		return v
	}
	for field, x := range s {
		if field.local != k.local || field.field == 0 {
			continue
		}
		if x.fresh != "" && (v.fresh == "" || x.fresh < v.fresh) {
			if v.fresh == "" {
				v.owner = x.owner
			}
			v.fresh = x.fresh
		}
		if x.fresh != "" && v.owner != x.owner {
			v.owner = mir.NoLocal
		}
		if x.stale != "" && (v.stale == "" || x.stale < v.stale || x.stale == v.stale && x.at < v.at) {
			v.stale, v.at = x.stale, x.at
		}
	}
	return v
}

func (s validityState) store(b *mir.Body, p mir.Place, v validityValue) {
	if p.Local == mir.NoLocal {
		return
	}
	k := validityPlace(b, p)
	if p.Proj.Len == 0 {
		s.kill(p.Local)
	} else if k.field == 0 || p.Proj.Len > 1 {
		v.join(s[k])
	}
	if v == (validityValue{}) {
		delete(s, k)
	} else {
		s[k] = v
	}
}

func (qx *queryIndex) validity(e qEntry, source, invalidator string) (*ValidityReport, []string) {
	sources, invalidators := map[types.ItemID]bool{}, map[types.ItemID]bool{}
	for _, list := range []struct {
		names string
		set   map[types.ItemID]bool
	}{{source, sources}, {invalidator, invalidators}} {
		for name := range strings.SplitSeq(list.names, ",") {
			fn, ok := qx.lookup(name)
			if !ok || !qx.isFunc(fn) {
				return nil, []string{"unknown policy function " + name}
			}
			list.set[fn.id] = true
		}
	}
	if !qx.isFunc(e) {
		return nil, []string{e.name + " is not a function"}
	}
	b := qx.bodyOf(e.id)
	if b == nil || len(b.Blocks) == 0 {
		return nil, []string{"no checked body for " + e.name}
	}
	policy := &validityPolicy{sources: map[types.ItemID]types.ParamIndex{}, events: map[types.ItemID]types.ParamIndex{}}
	for id := range sources {
		policy.sources[id] = 0
	}
	for id := range invalidators {
		policy.events[id] = 0
	}
	return qx.checkValidity(e, b, policy, source, invalidator)
}

func (qx *queryIndex) checkValidity(e qEntry, b *mir.Body, policy *validityPolicy, src, inv string) (*ValidityReport, []string) {
	report := &ValidityReport{Version: 1, Source: src, Invalidator: inv, Stale: []StaleUse{}}
	sources, invalidators := policy.sources, policy.events
	owners := qx.eventOwners(b)

	var lines []string
	seen := map[StaleUse]bool{}
	// Several compiler temporaries can feed one source-level read. Keep
	// a temporary only if there is no named holder for the same witness.
	var temps []StaleUse
	named := map[StaleUse]bool{}
	unresolved := func(at string) {
		if !slices.Contains(report.Unresolved, at) {
			report.Unresolved = append(report.Unresolved, at)
		}
	}
	type summary struct{ invalidates, unknown bool }
	cache := map[types.ItemID]summary{}
	for id := range sources {
		cache[id] = summary{}
	}
	for id := range invalidators {
		cache[id] = summary{invalidates: true}
	}
	summarize := func(id types.ItemID) summary {
		if c, ok := cache[id]; ok {
			return c
		}
		r, _ := qx.walk(id, nil)
		c := summary{unknown: r.cut || len(r.indirect) > 0}
		for _, fn := range r.order {
			if _, ok := invalidators[fn]; ok {
				c.invalidates = true
			}
			if _, ok := sources[fn]; ok || qx.bodyOf(fn) == nil {
				c.unknown = true
			}
		}
		cache[id] = c
		return c
	}
	inputs := make([]validityState, len(b.Blocks))
	inputs[0] = validityState{}
	queue := []mir.BlockID{mir.EntryBlock}
	queued := make([]bool, len(b.Blocks))
	send := func(next mir.BlockID, state validityState) {
		changed := inputs[next] == nil
		if changed {
			inputs[next] = validityState{}
		}
		for l, o := range state {
			v := inputs[next][l]
			if v.join(o) {
				inputs[next][l] = v
				changed = true
			}
		}
		if changed && !queued[next] {
			queued[next] = true
			queue = append(queue, next)
		}
	}
	for len(queue) > 0 {
		id := queue[0]
		queue = queue[1:]
		queued[id] = false
		bl := &b.Blocks[id]
		s := maps.Clone(inputs[id])
		var at string
		var span mir.SpanID
		read := func(k validityKey) validityValue {
			l := k.local
			v := s.load(k)
			if v.stale != "" {
				name := qx.str(b.Locals[l].Name)
				if name == "" {
					name = "_" + itoaQ(int(l))
				}
				if k.field > 0 {
					field, _ := qx.fieldAt(b.Locals[l].Type, k.field-1)
					name += "." + field
				}
				use := StaleUse{Holder: name, Origin: v.stale, Invalidated: v.at, Read: at}
				if int(span) < len(b.Spans) {
					use.span = b.Spans[span]
				}
				if !seen[use] {
					seen[use] = true
					if b.Locals[l].Kind == mir.LocalTemp || b.Locals[l].Kind == mir.LocalReturn {
						temps = append(temps, use)
					} else {
						report.Stale = append(report.Stale, use)
						use.Holder = ""
						named[use] = true
					}
				}
			}
			return v
		}
		indices := func(p mir.Place) validityValue {
			var v validityValue
			for _, step := range b.Proj(p) {
				if step.Kind == mir.ProjIndex {
					v.join(read(validityKey{local: mir.LocalID(step.A)}))
				}
			}
			return v
		}
		place := func(p mir.Place) validityValue {
			v := indices(p)
			v.join(read(validityPlace(b, p)))
			return v
		}
		op := func(o mir.Operand) validityValue {
			if o.Kind == mir.OpCopy || o.Kind == mir.OpMove {
				return place(o.Place)
			}
			return validityValue{}
		}
		if t := bl.Term; t.Kind == mir.TermCall && t.Callee.Kind == mir.CallDirect && qx.assertHook(t.Callee.Fn.Item) {
			send(t.Target, s) // a failing Assert's report, no code of e's own
			continue
		}
		for _, st := range bl.Stmts {
			span = st.Span
			at, _ = qx.at(b, st.Span)
			switch st.Kind {
			case mir.StScopeEnd:
				s.kill(st.Local)
			case mir.StAsm:
				unresolved(at + " inline assembly")
				if policy.declared {
					for l, v := range s {
						if v.fresh != "" {
							s[l] = validityValue{stale: v.fresh, at: at}
						}
					}
				}
			case mir.StAssign:
				rv := st.Rvalue
				var v validityValue
				switch rv.Kind {
				case mir.RvUse, mir.RvCast, mir.RvUnary, mir.RvRepeat:
					v = op(rv.A)
				case mir.RvBinary:
					v = op(rv.A)
					v.join(op(rv.B))
				case mir.RvRef, mir.RvLen, mir.RvDiscriminant:
					v = place(rv.Place)
				case mir.RvSlice:
					v = place(rv.Place)
					if rv.HasLo {
						v.join(op(rv.A))
					}
					if rv.HasHi {
						v.join(op(rv.B))
					}
				case mir.RvAggregate:
					if st.Place.Proj.Len == 0 && (rv.Agg == mir.AggStruct || rv.Agg == mir.AggRecord) {
						fields := validityState{}
						for i, o := range b.Operands[rv.Ops.Start:rv.Ops.End()] {
							if x := op(o); x != (validityValue{}) {
								fields[validityKey{st.Place.Local, uint32(i + 1)}] = x
							}
						}
						s.kill(st.Place.Local)
						maps.Copy(s, fields)
						continue
					}
					for _, o := range b.Operands[rv.Ops.Start:rv.Ops.End()] {
						v.join(op(o))
					}
				}
				indices(st.Place)
				if v != (validityValue{}) && st.Place.Proj.Len > 0 && b.Proj(st.Place)[0].Kind == mir.ProjDeref {
					unresolved(at + " store through reference")
				}
				s.store(b, st.Place, v)
			}
		}
		t := bl.Term
		span = t.Span
		at, _ = qx.at(b, t.Span)
		switch t.Kind {
		case mir.TermSwitch:
			op(t.On)
		case mir.TermReturn:
			v := read(validityKey{local: mir.ReturnLocal})
			if v.fresh != "" && policy.declared {
				policy.recordResult(e.id, b, v.owner)
			}
		case mir.TermPanic:
			if t.HasMsg {
				op(t.Msg)
			}
		case mir.TermCall, mir.TermTailCall:
			var result validityValue
			for _, arg := range b.Args[t.Args.Start:t.Args.End()] {
				result.join(op(arg.Operand))
			}
			info := summary{unknown: true}
			direct := t.Callee.Kind == mir.CallDirect
			if direct {
				if policy.declared {
					_, info.invalidates = invalidators[t.Callee.Fn.Item]
					info.unknown = qx.bodyOf(t.Callee.Fn.Item) == nil && !info.invalidates
					if _, ok := sources[t.Callee.Fn.Item]; ok {
						info.unknown = false
					}
				} else {
					info = summarize(t.Callee.Fn.Item)
				}
			} else if t.Callee.Kind == mir.CallValue {
				op(t.Callee.Value)
			}
			if info.unknown {
				unresolved(at + " unresolved call path")
			}
			if info.invalidates || policy.declared && info.unknown {
				owner := mir.NoLocal
				if direct {
					owner = owners.argument(b, t, invalidators[t.Callee.Fn.Item])
				}
				matches := func(v validityValue) bool {
					return v.fresh != "" && (v.owner == mir.NoLocal || owner == mir.NoLocal || v.owner == owner)
				}
				for l, v := range s {
					if matches(v) {
						s[l] = validityValue{stale: v.fresh, at: at}
					}
				}
				if matches(result) {
					result = validityValue{stale: result.fresh, at: at}
				}
			}
			if t.Kind == mir.TermTailCall {
				if direct && policy.declared {
					if idx, ok := sources[t.Callee.Fn.Item]; ok {
						policy.recordResult(e.id, b, owners.argument(b, t, idx))
					}
				}
				continue
			}
			if t.HasErr {
				send(t.Err.Block, s)
			}
			if idx, ok := sources[t.Callee.Fn.Item]; direct && ok {
				result = validityValue{fresh: at, owner: owners.argument(b, t, idx)}
			}
			if t.Spawn == mir.NoLocal {
				indices(t.Dest)
				s.store(b, t.Dest, result)
			}
			send(t.Target, s)
			continue
		}
		for _, next := range b.Successors(id, nil) {
			send(next, s)
		}
	}
	for _, use := range temps {
		key := use
		key.Holder = ""
		if !named[key] {
			report.Stale = append(report.Stale, use)
			named[key] = true
		}
	}
	for _, use := range report.Stale {
		lines = append(lines, use.Holder+" from "+use.Origin+" invalidated at "+use.Invalidated+" read at "+use.Read)
	}
	if len(lines) == 0 {
		lines = append(lines, "no stale local read found in "+e.name)
	}
	return report, append(lines, report.Unresolved...)
}
