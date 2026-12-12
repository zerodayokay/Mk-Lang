// Why: guards held through waits and long-lived scratch storage are usually
// worth reviewing, even when the program is legal.
// What: advisory diagnostics for resolved standard resources and waits.
// How: use replay's initialized guards at the actual call or join, and
// count complete sibling statements after the last use before cleanup.

package driver

import (
	"fmt"
	"slices"
	"strings"

	"mk/internal/ast"
	"mk/internal/borrow"
	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

func (qx *queryIndex) resourceKind(t types.TypeID) string {
	ty := qx.w.tab.Get(t)
	if ty.Kind != types.KNamed {
		return ""
	}
	if ty.Item == qx.w.sem5.known.Arena {
		return "arena"
	}
	it := qx.w.items.Get(ty.Item)
	m := qx.w.items.Module(it.Module)
	if m.Std {
		switch m.Path + "." + qx.str(it.Name) {
		case "std.core.Guard", "std.sync.ReadGuard":
			return "guard"
		}
	}
	return ""
}

// A consuming call is usually an ownership transfer. Identify explicit
// release only by a resolved method on the resource's standard type.
func (qx *queryIndex) explicitRelease(t mir.Terminator, resource string) bool {
	if resource == "" || t.Kind != mir.TermCall || t.Callee.Kind != mir.CallDirect {
		return false
	}
	it := qx.w.items.Get(t.Callee.Fn.Item)
	m := qx.w.items.Module(it.Module)
	if !m.Std {
		return false
	}
	switch m.Path + "." + qx.displayName(it) {
	case "std.core.Guard.Unlock", "std.sync.ReadGuard.Unlock":
		return resource == "guard"
	case "std.core.Arena.Free":
		return resource == "arena"
	}
	return false
}

// Only direct, resolved calls count. A user's unrelated Wait or Print
// method has no significance, and a spawned call runs on another task.
func (qx *queryIndex) waitName(t mir.Terminator) string {
	if t.Kind != mir.TermCall || t.Spawn != mir.NoLocal || t.Callee.Kind != mir.CallDirect {
		return ""
	}
	it := qx.w.items.Get(t.Callee.Fn.Item)
	mod := qx.w.items.Module(it.Module)
	if !mod.Std {
		return ""
	}
	name := qx.displayName(it)
	switch mod.Path {
	case preludeModule:
		switch name {
		case "Io.Sleep", "Io.Yield", "IoSleep", "IoYield", "IoWaitWord", "IoProcWait", "SyncWait", "Chan.Send", "Chan.Recv", "Mutex.Lock",
			"System.Print", "System.PrintErr", "Reader.Read", "Writer.Write", "Writer.Flush", "Task.Wait", "Task.Join":
			return name
		}
	case "std.sync":
		switch name {
		case "Notify.NotifyOne", "Notify.NotifyAll", "Notify.Wait", "Barrier.Wait", "RwLock.Lock", "RwLock.LockRead", "Cond.Wait", "Sem.Wait", "WaitGroup.Wait":
			return name
		}
	case "std.fs", "std.net", "std.process":
		switch name {
		case "File.Read", "File.Write", "File.Flush", "Dir.Open", "File.Open", "ReadText", "ReadBytes", "WriteText", "WriteBytes", "Conn.Read", "Conn.Write", "Process.Wait", "Child.Wait":
			return name
		}
	}
	if strings.HasPrefix(mod.Path, "std.sys") {
		switch name {
		case "Sem.Wait", "SemWait", "Sleep", "Wait", "Thread.Join":
			return name
		}
	}
	return ""
}

func (qx *queryIndex) waitSites(b *mir.Body, v *borrow.LifetimeView) map[borrow.Location]string {
	for i, l := range b.Locals {
		if (l.Kind == mir.LocalParam || l.Kind == mir.LocalUser) && qx.resourceKind(l.Type) == "guard" {
			v.Guards = append(v.Guards, mir.LocalID(i))
		}
	}
	if len(v.Guards) == 0 {
		return nil
	}
	waits := map[borrow.Location]string{}
	for bi, bl := range b.Blocks {
		for i, st := range bl.Stmts {
			if st.Kind == mir.StJoin {
				waits[borrow.Location{Block: mir.BlockID(bi), Index: i}] = "task scope join"
			}
		}
		if name := qx.waitName(bl.Term); name != "" {
			waits[borrow.Location{Block: mir.BlockID(bi), Index: len(bl.Stmts)}] = name
		}
	}
	v.Waits = map[borrow.Location]bool{}
	for loc := range waits {
		v.Waits[loc] = true
	}
	return waits
}

func (r *LifetimeReport) lifetimeDiagnostics(f *source.File, root *ast.Block, b *mir.Body, v *borrow.LifetimeView, waits map[borrow.Location]string, locals map[mir.LocalID]*LifetimeLocal) {
	for loc, ids := range v.Held {
		bl := b.Blocks[loc.Block]
		at := bl.Term.Span
		if loc.Index < len(bl.Stmts) {
			at = bl.Stmts[loc.Index].Span
		}
		if b.Span(at).File != f.ID {
			continue
		}
		for _, id := range ids {
			x := locals[id]
			if x == nil {
				continue
			}
			d := LifetimeDiagnostic{r.File, r.Function, "lock-across-wait", fmt.Sprintf("%s runs while guard %s from line %d is held. Check whether it can be unlocked first.", waits[loc], x.Name, x.Acquired.Line), site(f, b.Span(at)), id}
			if !slices.Contains(r.Diagnostics, d) {
				r.Diagnostics = append(r.Diagnostics, d)
			}
		}
	}
	candidates := map[uint32]*LifetimeLocal{}
	for _, x := range r.Locals {
		if (x.Resource == "arena" || x.Resource == "guard") && len(x.Moves) == 0 && len(x.Cleanups)+len(x.Releases) == 1 {
			candidates[x.Acquired.Start] = locals[x.ID]
		}
	}
	if len(candidates) > 0 {
		ast.Inspect(root, func(n ast.Node) bool {
			if _, ok := n.(*ast.FnLit); ok {
				return false
			}
			block, ok := n.(*ast.Block)
			if !ok {
				return true
			}
			for i, s := range block.Stmts {
				bind, ok := s.(*ast.BindStmt)
				if !ok {
					continue
				}
				x := candidates[bind.Name.Span().Start]
				if x == nil {
					continue
				}
				after := x.Acquired.End
				if len(x.Cleanups) > 0 {
					after = x.Cleanups[0].End
				}
				if x.LastUse != nil {
					after = max(after, x.LastUse.End)
				}
				// Only a release in this declaration's block, never an onerr or a
				// cleanup in one branch. Empty lines and comments do not count.
				found, count := false, 0
				for _, next := range block.Stmts[i+1:] {
					if d, ok := next.(*ast.DeferStmt); ok {
						if len(x.Cleanups) > 0 && d.Span().Start == x.Cleanups[0].Start && !d.Onerr {
							found = true
						}
						continue
					}
					if len(x.Releases) > 0 && x.Releases[0].Start == next.Span().Start {
						found = true
						break
					}
					if next.Span().Start >= after {
						count++
					}
				}
				if found && count >= 3 {
					d := LifetimeDiagnostic{r.File, r.Function, "excessive-lifetime", fmt.Sprintf("%s stays in scope for %d more statements after its last use. Consider releasing it in a smaller block.", x.Name, count), x.Acquired, x.ID}
					r.Diagnostics = append(r.Diagnostics, d)
				}
			}
			return true
		})
	}
	slices.SortFunc(r.Diagnostics, func(a, b LifetimeDiagnostic) int {
		if a.At.Start != b.At.Start {
			return int(a.At.Start) - int(b.At.Start)
		}
		if a.Local != b.Local {
			return int(a.Local) - int(b.Local)
		}
		return strings.Compare(a.Message, b.Message)
	})
}

// packageLifetimeLints visits each function once. Select by actual resource
// type before replaying, and disclose candidates that could not be checked.
func (qx *queryIndex) packageLifetimeLints(a *QueryAnswer) []string {
	report := &LifetimeReport{Version: 1, Function: ".", Diagnostics: []LifetimeDiagnostic{}, Locals: []LifetimeLocal{}, Loans: []LifetimeLoan{}, Pending: []CleanupAction{}, Paths: []CleanupPath{}}
	a.Lifetimes = report
	var lines []string
	for _, m := range qx.s.pkgMods() {
		if m.cmod == nil {
			report.Unavailable = append(report.Unavailable, m.path)
			continue
		}
		for _, id := range m.cmod.Units() {
			it := qx.w.items.Get(id)
			if it.Kind != types.KindFunc {
				continue
			}
			e := qEntry{id: id, name: qx.displayName(it), mod: m.path, module: m}
			if e.name == "" {
				e.name = qx.keyText(it.Key)
			}
			b := qx.bodyOf(id)
			if b == nil {
				report.Unavailable = append(report.Unavailable, e.name)
				continue
			}
			if !slices.ContainsFunc(b.Locals, func(l mir.Local) bool {
				return (l.Kind == mir.LocalUser || l.Kind == mir.LocalParam) && qx.resourceKind(l.Type) != ""
			}) {
				continue
			}
			r, why := qx.lifetimeReport(e, "")
			if r == nil {
				report.Unavailable = append(report.Unavailable, why)
				continue
			}
			report.Diagnostics = append(report.Diagnostics, r.Diagnostics...)
		}
	}
	slices.SortStableFunc(report.Diagnostics, func(x, y LifetimeDiagnostic) int {
		if x.File != y.File {
			return strings.Compare(x.File, y.File)
		}
		return int(x.At.Start) - int(y.At.Start)
	})
	for _, d := range report.Diagnostics {
		lines = append(lines, fmt.Sprintf("%s:%d:%d %s %s", d.File, d.At.Line, d.At.Column, d.Code, d.Message))
	}
	if len(report.Unavailable) > 0 {
		lines = append(lines, "lifetime analysis unavailable for "+joinMax(report.Unavailable, 4))
	}
	if len(lines) == 0 {
		lines = []string{"no lifetime advisories in this package"}
	}
	return lines
}

// LifetimeReports reads declared functions of a checked source file. Cache
// results for the current check so diagnostics and inlay hints agree.
func (s *Session) LifetimeReports(path string) []*LifetimeReport {
	f, ok := s.fileAt(path)
	if !ok || s.w.sem5 == nil {
		return nil
	}
	m, _ := s.moduleOfFile(f.ID)
	if m == nil || m.cmod == nil {
		return nil
	}
	qx := s.index()
	if qx == nil {
		return nil
	}
	var out []*LifetimeReport
	for _, id := range m.cmod.Units() {
		it := s.w.items.Get(id)
		if it.Kind != types.KindFunc || it.Span.File != f.ID {
			continue
		}
		body := qx.bodyOf(id)
		if body == nil {
			continue
		}
		if len(body.Defers) == 0 && !slices.ContainsFunc(body.Locals, func(l mir.Local) bool {
			if l.Kind != mir.LocalUser && l.Kind != mir.LocalParam {
				return false
			}
			// A generic local only has ownership facts in its function's
			// environment. Skip obvious scalars and let the report resolve the rest.
			switch s.w.tab.Get(l.Type).Kind {
			case types.KInt, types.KIntPtr, types.KFloat, types.KBool, types.KChar, types.KStr, types.KRawPtr, types.KFn, types.KErrorSet:
				return false
			case types.KRef, types.KMut, types.KSlice, types.KMutSlice:
				return l.Kind == mir.LocalUser
			}
			return true
		}) {
			continue
		}
		e := qEntry{id: id, name: qx.displayName(it), mod: m.path, module: m, std: m.std}
		if r, _ := qx.lifetimeReport(e, ""); r != nil {
			out = append(out, r)
		}
	}
	return out
}
