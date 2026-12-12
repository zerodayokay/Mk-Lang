// Why: the editor and CLI need one checked account of resource lifetimes.
// What: source coordinates, active loans, ordered exit paths and advisories.
// How: replay only the requested accepted function with optional observers.
// A new check invalidates the memo along with its syntax and type tables.

package driver

import (
	"fmt"
	"slices"
	"strconv"
	"strings"

	"mk/internal/ast"
	"mk/internal/borrow"
	"mk/internal/lower"
	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

type LifetimeSite struct {
	Line   uint32 `json:"line"`
	Column uint32 `json:"column"`
	Start  uint32 `json:"start"`
	End    uint32 `json:"end"`
}

type LifetimeLocal struct {
	ID        mir.LocalID    `json:"id"`
	Name      string         `json:"name"`
	Type      string         `json:"type"`
	Ownership string         `json:"ownership"`
	Acquired  LifetimeSite   `json:"acquired"`
	LastUse   *LifetimeSite  `json:"last_use,omitempty"`
	Releases  []LifetimeSite `json:"releases,omitempty"`
	Moves     []LifetimeSite `json:"moves,omitempty"`
	Cleanups  []LifetimeSite `json:"cleanup_registrations,omitempty"`
	Ends      []LifetimeSite `json:"scope_exits,omitempty"`
	Resource  string         `json:"resource,omitempty"`
}

type LifetimeLoan struct {
	Holder mir.LocalID  `json:"holder_id"`
	Name   string       `json:"holder"`
	Place  string       `json:"place"`
	Kind   string       `json:"kind"`
	Origin LifetimeSite `json:"origin"`
}

type CleanupAction struct {
	Kind      string       `json:"kind"`
	Operation string       `json:"operation"`
	At        LifetimeSite `json:"at"`
}
type CleanupPath struct {
	Exit    string          `json:"exit"`
	At      LifetimeSite    `json:"at"`
	Actions []CleanupAction `json:"actions"`
	Skipped []CleanupAction `json:"skipped_moved,omitempty"`
}
type LifetimeDiagnostic struct {
	File     string       `json:"file"`
	Function string       `json:"function"`
	Code     string       `json:"code"`
	Message  string       `json:"message"`
	At       LifetimeSite `json:"at"`
	Local    mir.LocalID  `json:"local_id"`
}

type LifetimeReport struct {
	Unavailable []string             `json:"unavailable,omitempty"`
	Version     int                  `json:"version"`
	File        string               `json:"file"`
	Function    string               `json:"function"`
	Before      *LifetimeSite        `json:"before,omitempty"`
	Locals      []LifetimeLocal      `json:"locals"`
	Loans       []LifetimeLoan       `json:"loans"`
	Pending     []CleanupAction      `json:"pending"`
	Paths       []CleanupPath        `json:"paths"`
	Diagnostics []LifetimeDiagnostic `json:"diagnostics"`
}

func lifetimeQuery(q string) bool {
	switch q {
	case "lifetimes", "cleanup-paths", "lifetime-lints", "extract-scope":
		return true
	}
	return false
}

func site(f *source.File, sp source.Span) LifetimeSite {
	lc := f.LineCol(sp.Start)
	return LifetimeSite{lc.Line, lc.Col, sp.Start, sp.End}
}

func (qx *queryIndex) lifetimeAnswer(a *QueryAnswer, e qEntry, args []string) []string {
	if a.Query == "extract-scope" {
		return qx.extractAnswer(a, e, args)
	}
	at := ""
	if a.Query == "lifetimes" {
		at = args[1]
		if at == "" {
			a.Found = false
			return []string{"expected line[:column]"}
		}
	}
	r, why := qx.lifetimeReport(e, at)
	if r == nil {
		a.Found = false
		return []string{why}
	}
	a.Lifetimes = r
	var lines []string
	switch a.Query {
	case "lifetimes":
		lines = append(lines, fmt.Sprintf("%s before %d:%d", r.Function, r.Before.Line, r.Before.Column))
		for _, v := range r.Locals {
			lines = append(lines, fmt.Sprintf("%s: %s (%s, line %d)", v.Name, v.Type, v.Ownership, v.Acquired.Line))
		}
		for _, l := range r.Loans {
			lines = append(lines, l.Name+" holds "+l.Kind+" "+l.Place)
		}
		for _, x := range r.Pending {
			lines = append(lines, "pending "+x.Operation)
		}
	case "cleanup-paths":
		for _, p := range r.Paths {
			var actions []string
			for _, x := range p.Actions {
				actions = append(actions, x.Operation)
			}
			if len(actions) == 0 {
				actions = append(actions, "none")
			}
			lines = append(lines, fmt.Sprintf("%d:%d %s -> %s", p.At.Line, p.At.Column, p.Exit, strings.Join(actions, " -> ")))
		}
	case "lifetime-lints":
		for _, d := range r.Diagnostics {
			lines = append(lines, fmt.Sprintf("%s:%d:%d %s %s", r.File, d.At.Line, d.At.Column, d.Code, d.Message))
		}
		if len(lines) == 0 {
			lines = []string{"no lifetime advisories in " + e.name}
		}
	}
	return lines
}

// A line alone selects the first statement starting on it. A column can
// select a nested statement on the same line. Never borrow the state of
// an unrelated line (comments, whitespace or dead code).
func selectPoint(f *source.File, t *lower.LifetimeTrace, arg string) *lower.LifetimePoint {
	line, col, has := strings.Cut(arg, ":")
	n, err := strconv.ParseUint(line, 10, 32)
	if err != nil || n == 0 || n > uint64(f.LineCount()) {
		return nil
	}
	var off uint32
	if has {
		k, err := strconv.ParseUint(col, 10, 32)
		if err != nil || k == 0 {
			return nil
		}
		var ok bool
		off, ok = f.Offset(source.LineCol{Line: uint32(n), Col: uint32(k)})
		if !ok {
			return nil
		}
	}
	var best *lower.LifetimePoint
	for i := range t.Points {
		p := &t.Points[i]
		if p.At.File != f.ID {
			continue
		}
		if has {
			if p.At.Start <= off && off < p.At.End && f.LineCol(p.At.Start).Line == uint32(n) && (best == nil || p.At.Start > best.At.Start) {
				best = p
			}
		} else if f.LineCol(p.At.Start).Line == uint32(n) && (best == nil || p.At.Start < best.At.Start) {
			best = p
		}
	}
	return best
}

func (qx *queryIndex) lifetimeReport(e qEntry, arg string) (r *LifetimeReport, why string) {
	mm := qx.s.memo()
	if arg == "" && mm.lifetimes[e.id] != nil {
		return mm.lifetimes[e.id], ""
	}
	if !qx.isFunc(e) || e.module == nil || e.module.cmod == nil || e.module.info == nil {
		return nil, "no checked source body for " + e.name
	}
	entry := qx.w.sem5.body(e.id)
	if entry == nil || entry.mir == nil || !entry.flowed {
		return nil, "no accepted body for " + e.name
	}
	b := qx.s.body(e.module, e.id)
	if b == nil || len(b.Diags) != 0 {
		return nil, "no typed body for " + e.name
	}
	w := qx.w
	it := w.items.Get(e.id)
	why = "no lifetime information for " + e.name
	if ie := source.Guard("lifetime report", it.Span, func() {
		cfg := *w.sem5.lcfg
		in := lower.FromCheck(&cfg, w.sem5.chk, b)
		root, ok := in.Root().(*ast.Block)
		if !ok {
			return
		}
		f := w.sm.File(root.Span().File)
		mb, t := lower.TraceLifetimes(&cfg, in, arg != "")
		v := &borrow.LifetimeView{Block: mir.NoBlock}
		var point *lower.LifetimePoint
		if arg != "" {
			point = selectPoint(f, t, arg)
			if point == nil {
				why = "expected a statement or closing brace in " + e.name + " at line[:column] " + arg
				return
			}
			v.Block, v.Index = point.Block, point.Index
		}
		env := w.borrowEnv(in, it)
		if sig := qx.funcSig(e.id); sig != nil && sig.Boundary != nil && !sig.Flows.Declared && !sig.Exported {
			env.InferBoundary = true
			env.MustEndOnSuccess = sig.Boundary.MustEndOnSuccess
		}
		waits := qx.waitSites(mb, v)
		res := borrow.InspectLifetimes(mb, env, v)
		if len(res.Diags) > 0 {
			why = "lifetime replay did not accept " + e.name
			return
		}
		if point != nil && !v.Reached {
			why = "unreachable statement in " + e.name
			return
		}
		r = &LifetimeReport{Version: 1, File: w.sitePath(f.ID), Function: e.name, Locals: []LifetimeLocal{}, Loans: []LifetimeLoan{}, Pending: []CleanupAction{}, Paths: []CleanupPath{}, Diagnostics: []LifetimeDiagnostic{}}
		r.collect(qx, f, root, mb, t, v, point, &res.Facts, env, waits)
	}); ie != nil {
		return nil, "lifetime information unavailable for " + e.name
	}
	if r != nil && arg == "" {
		if mm.lifetimes == nil {
			mm.lifetimes = map[types.ItemID]*LifetimeReport{}
		}
		mm.lifetimes[e.id] = r
	}
	return r, why
}

func uniqueSite(xs []LifetimeSite, x LifetimeSite) []LifetimeSite {
	if slices.Contains(xs, x) {
		return xs
	}
	return append(xs, x)
}
func (r *LifetimeReport) collect(qx *queryIndex, f *source.File, root *ast.Block, b *mir.Body, t *lower.LifetimeTrace, v *borrow.LifetimeView, point *lower.LifetimePoint, facts *borrow.Facts, env *borrow.Env, waits map[borrow.Location]string) {
	local := map[mir.LocalID]*LifetimeLocal{}
	for i, l := range b.Locals {
		id := mir.LocalID(i)
		if l.Kind != mir.LocalUser && l.Kind != mir.LocalParam && l.Kind != mir.LocalScope {
			continue
		}
		if point != nil && !slices.Contains(v.Active, id) {
			continue
		}
		sp := b.Span(l.Span)
		if sp.File != f.ID || qx.str(l.Name) == "" {
			continue
		}
		kind := env.Facts(l.Type).Kind.String()
		x := &LifetimeLocal{ID: id, Name: qx.str(l.Name), Type: qx.w.tab.TypeString(l.Type, env.Sig.Generics), Ownership: kind, Acquired: site(f, sp), Resource: qx.resourceKind(l.Type)}
		if kind == types.Linear.String() && x.Resource == "" {
			x.Resource = "linear"
		}
		local[id] = x
	}
	cleanup := func(id mir.DeferID) CleanupAction {
		d := b.Defers[id]
		kind := "defer"
		if d.Onerr {
			kind = "onerr"
		}
		sp := b.Span(d.Span)
		return CleanupAction{kind, f.Slice(sp), site(f, sp)}
	}
	if point != nil {
		p := site(f, point.At)
		r.Before = &p
		for _, id := range point.Active {
			if l := t.Consumes[id]; l != mir.NoLocal && !slices.Contains(v.Active, l) {
				continue
			}
			r.Pending = append(r.Pending, cleanup(id))
		}
	}
	for _, l := range v.Loans {
		owner := local[l.Holder]
		if owner == nil {
			continue
		}
		k := "shared"
		if l.Exclusive {
			k = "exclusive"
		}
		sp := b.Span(l.Span)
		if l.Span == 0 || sp.File != f.ID {
			sp = b.Span(b.Locals[l.Holder].Span)
		}
		loan := LifetimeLoan{l.Holder, owner.Name, l.Place, k, site(f, sp)}
		if !slices.Contains(r.Loans, loan) {
			r.Loans = append(r.Loans, loan)
		}
	}
	for _, u := range v.Moves {
		x := local[u.Local]
		bl := b.Blocks[u.Block]
		if x == nil || bl.Origin != mir.OriginBody || b.Span(u.Span).File != f.ID {
			continue
		}
		at := site(f, b.Span(u.Span))
		if u.Span == bl.Term.Span && qx.explicitRelease(bl.Term, x.Resource) {
			x.Releases = uniqueSite(x.Releases, at)
		} else {
			x.Moves = uniqueSite(x.Moves, at)
		}
	}
	for _, u := range v.Uses {
		x := local[u.Local]
		if x == nil {
			continue
		}
		bl := b.Blocks[u.Block]
		if bl.Origin != mir.OriginBody {
			x.Cleanups = uniqueSite(x.Cleanups, cleanup(bl.Defer).At)
			continue
		}
		sp := b.Span(u.Span)
		if sp.File != f.ID || u.Span == 0 {
			continue
		}
		at := site(f, sp)
		if slices.Contains(x.Releases, at) {
			continue
		}
		if x.LastUse == nil || x.LastUse.Start < at.Start {
			x.LastUse = &at
		}
	}
	for _, e := range t.Exits {
		if !v.Reachable[e.Block] || e.At.File != f.ID {
			continue
		}
		p := CleanupPath{Exit: e.Kind, At: site(f, e.At), Actions: []CleanupAction{}}
		for _, act := range e.Actions {
			if act.Join != mir.NoLocal {
				k := "join"
				if act.Cancel {
					k = "cancel_join"
				}
				l := b.Locals[act.Join]
				p.Actions = append(p.Actions, CleanupAction{k, k + " " + qx.str(l.Name), site(f, b.Span(l.Span))})
			} else {
				a := cleanup(act.Defer)
				if act.Guard != mir.NoBlock && !facts.Runs(act.Guard) {
					p.Skipped = append(p.Skipped, a)
				} else {
					p.Actions = append(p.Actions, a)
				}
			}
		}
		for _, id := range e.Locals {
			if x := local[id]; x != nil {
				x.Ends = uniqueSite(x.Ends, p.At)
			}
		}
		if len(p.Actions) > 0 || len(p.Skipped) > 0 || e.Kind != "normal" || e.At.End == root.Span().End || len(e.Locals) > 0 {
			r.Paths = append(r.Paths, p)
		}
	}
	slices.SortStableFunc(r.Paths, func(a, b CleanupPath) int { return int(a.At.Start) - int(b.At.Start) })
	for i := range b.Locals {
		if x := local[mir.LocalID(i)]; x != nil {
			r.Locals = append(r.Locals, *x)
		}
	}
	r.lifetimeDiagnostics(f, root, b, v, waits, local)
}
