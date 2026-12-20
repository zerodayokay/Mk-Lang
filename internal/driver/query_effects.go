// Why: callers need a checkable distinction between an absent effect and an unresolved call.
// What: versioned, transitive MIR effect reports with witnesses.
// How: visit each direct callee once in breadth-first order, retaining one shortest witness per effect.
package driver

import (
	"strings"

	"mk/internal/diag"
	"mk/internal/mir"
	"mk/internal/types"
)

type EffectFact struct {
	Name    string `json:"name"`
	Status  string `json:"status"`
	Witness string `json:"witness,omitempty"`
}
type EffectReport struct {
	Version    int          `json:"version"`
	Functions  int          `json:"functions"`
	Facts      []EffectFact `json:"facts"`
	Unresolved []string     `json:"unresolved,omitempty"`
}

var effectNames = [...]string{"suspend", "alloc", "block", "panic", "callback", "collect"}

func (qx *queryIndex) effects(e qEntry) (*EffectReport, []string) {
	if !qx.isFunc(e) {
		return nil, []string{e.name + " is not a function"}
	}
	r, _ := qx.walk(e.id, nil)
	report := &EffectReport{Version: 1, Functions: len(r.order)}
	evidence := map[string]string{}
	unproved := map[string]string{}
	missing := func(mask types.Effects, path string) {
		if mask&types.Promises == types.Promises {
			return
		}
		report.Unresolved = append(report.Unresolved, path)
		for i, n := range effectNames {
			if mask&(1<<i) == 0 && unproved[n] == "" {
				unproved[n] = path
			}
		}
	}
	for _, id := range r.order {
		witness := func(what, why string) {
			if evidence[what] == "" {
				evidence[what] = qx.path(r, id) + " " + why
			}
		}
		unknown := func(why string) { missing(0, qx.path(r, id)+" "+why) }
		it := qx.w.items.Get(id)
		var mask types.Effects
		if sig := qx.funcSig(id); sig != nil {
			if sig.Effects&types.Collects != 0 {
				witness("collect", "collection boundary")
			}
			if d, ok := it.Decl.(*types.FuncDecl); ok && d.Bodiless {
				mask = sig.Effects
			}
		}
		mod := qx.w.items.Module(it.Module)
		name := qx.displayName(it)
		if qx.allocRoot(id) {
			witness("alloc", "allocator")
		}
		if mod.Path == preludeModule {
			switch name {
			case "Io.Sleep", "Io.Yield", "IoSleep", "IoYield", "IoWaitWord", "IoProcWait", "SyncWait", "Chan.Send", "Chan.Recv", "Mutex.Lock":
				witness("suspend", "scheduler operation")
			}
		}
		if mod.Std && mod.Path == "std.sync" {
			switch name {
			case "Barrier.Wait", "Notify.Wait", "RwLock.Lock", "RwLock.ReadLock", "Mutex.Lock", "Cond.Wait", "Sem.Wait":
				witness("suspend", "synchronization wait")
			}
		}
		if mod.Std && strings.HasPrefix(mod.Path, "std.sys") {
			switch name {
			case "Sem.Wait", "SemWait", "Sleep", "Wait", "Thread.Join":
				witness("block", "native wait")
			}
		}
		b := qx.bodyOf(id)
		if b == nil {
			missing(mask, qx.path(r, id)+" body unavailable")
			continue
		}
		panics, c := qx.panicsOf(b)
		if len(panics) > 0 {
			witness("panic", "panic at "+panics[0].at)
		}
		if c.overflow+c.bounds+c.divide+c.shift+c.cast > 0 {
			witness("panic", "checked operation")
		}
		for _, site := range qx.callsOf(id) {
			if site.indirect {
				witness("callback", "indirect call at "+site.at)
				missing(site.promises, qx.path(r, id)+" indirect call at "+site.at)
			}
		}
		for _, bl := range b.Blocks {
			for _, st := range bl.Stmts {
				switch st.Kind {
				case mir.StJoin:
					witness("suspend", "scope join")
				case mir.StAsm:
					unknown("inline assembly")
				}
			}
			t := bl.Term
			if t.Kind == mir.TermCall || t.Kind == mir.TermTailCall {
				if t.Callee.Kind == mir.CallBuiltin {
					unknown("compiler builtin")
				}
				if t.Spawn != mir.NoLocal {
					witness("suspend", "spawn")
					witness("alloc", "task storage")
				}
			}
		}
	}
	if r.cut {
		missing(0, "call graph limit reached")
	}
	var lines []string
	for _, name := range effectNames {
		fact := EffectFact{Name: name, Status: "absent"}
		if w := evidence[name]; w != "" {
			fact.Status = "possible"
			fact.Witness = w
		} else if why := unproved[name]; why != "" {
			fact.Status = "unknown"
			fact.Witness = why
		}
		report.Facts = append(report.Facts, fact)
		lines = append(lines, strings.TrimSpace(name+" "+fact.Status+" "+fact.Witness))
	}
	return report, lines
}

// Check promises on the same lowered bodies used for query, including
// nested literals, impl methods and deferred cleanups. Unresolved edges
// discharge only the guarantees explicitly required by their type.
func (p *pipeline) checkEffectContracts(builds []*build) {
	if p.w.sem5 == nil || hasErrors(p.diags) {
		return
	}
	// A line lookup loads the source of a cached body. Resolve the sites
	// only for failed promises, with the same index as a full query.
	check := &queryIndex{w: p.w, omitLocations: true}
	qx := &queryIndex{w: p.w}
	hasValidity := false
	for _, b := range builds {
		for _, m := range b.mods {
			if m.mod == nil {
				continue
			}
			for _, id := range m.mod.Items {
				it := p.w.items.Get(id)
				d, ok := it.Decl.(*types.FuncDecl)
				if ok && len(d.Sig.Validity) > 0 {
					hasValidity = true
				}
				if !ok || d.Bodiless || d.Sig.Effects&types.Promises == 0 {
					continue
				}
				e := qEntry{id: id, name: qx.name(id)}
				r, _ := check.effects(e)
				if r == nil {
					continue
				}
				var detailed *EffectReport
				for i, f := range r.Facts {
					if d.Sig.Effects&(1<<i) == 0 || f.Status == "absent" {
						continue
					}
					if detailed == nil {
						detailed, _ = qx.effects(e)
					}
					f = detailed.Facts[i]
					p.diags = append(p.diags, diag.New(diag.E0610, it.Span,
						"cannot prove no"+f.Name+" for "+e.name+" ("+f.Status+"): "+f.Witness).
						Text("expected", "no"+f.Name).Text("found", f.Witness))
				}
			}
		}
	}
	if hasValidity {
		p.checkValidityContracts(builds, qx)
	}
}
