// Why: callers need a checkable distinction between an absent effect and an unresolved call.
// What: versioned, transitive MIR effect reports with witnesses.
// How: visit each direct callee once in breadth-first order, retaining one shortest witness per effect.
package driver

import (
	"strings"

	"mk/internal/mir"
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

func (qx *queryIndex) effects(e qEntry) (*EffectReport, []string) {
	if !qx.isFunc(e) {
		return nil, []string{e.name + " is not a function"}
	}
	r, _ := qx.walk(e.id, nil)
	report := &EffectReport{Version: 1, Functions: len(r.order)}
	evidence := map[string]string{}
	for _, id := range r.order {
		witness := func(what, why string) {
			if evidence[what] == "" {
				evidence[what] = qx.path(r, id) + " " + why
			}
		}
		unknown := func(why string) { report.Unresolved = append(report.Unresolved, qx.path(r, id)+" "+why) }
		it := qx.w.items.Get(id)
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
			unknown("body unavailable")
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
				unknown("indirect call at " + site.at)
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
		report.Unresolved = append(report.Unresolved, "call graph limit reached")
	}
	var lines []string
	for _, name := range []string{"suspend", "alloc", "block", "panic", "callback"} {
		fact := EffectFact{Name: name, Status: "absent"}
		if w := evidence[name]; w != "" {
			fact.Status = "possible"
			fact.Witness = w
		} else if len(report.Unresolved) > 0 {
			fact.Status = "unknown"
			fact.Witness = report.Unresolved[0]
		}
		report.Facts = append(report.Facts, fact)
		lines = append(lines, strings.TrimSpace(name+" "+fact.Status+" "+fact.Witness))
	}
	return report, lines
}
