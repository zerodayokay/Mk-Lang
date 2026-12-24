// Why: a rename or recase is a proven fix only when the declaration and
// every use of it move together and nothing else changes what it names. That
// is known only once every reference of the module is resolved.
//
// What: fixup, a fix waiting for that point; applyFixups, which completes the
// recase fixes (E0207) and the rename fixes (E0206); and occurrences, the
// names of a file with what each stands for.
//
// How: a fix edits the names whose Ref is its target, a capture in a fn
// literal followed to the local it captures. Where one name spells a field
// and a local together, `(n)` or `P(n)`, the field keeps its name and the
// local is written out, `(n: n2)`. A fresh name differs, ignoring case and
// underscores, from every name in reach. A recase onto a spelling that means
// something else in the declaration's scope, and a rename that would have to
// give a use to one of two equal names, stay alternatives.

package resolve

import (
	"sort"
	"strings"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/source"
	"mk/internal/types"
)

// fixup completes a fix once every reference is resolved: every name whose
// Ref is target, in the file or (file -1) in every file of the module, is
// edited with the declaration at decl.
type fixup struct {
	d      *diag.Diagnostic
	file   int
	target Ref
	// text is a recase's new name. A rename has base instead: its new name is
	// base with the first free digit.
	text string
	base string
	why  string
	decl source.Span
	// within is the item that holds a renamed local, where its new name must
	// be free.
	within source.Span
	// twin marks an E0206 over the same spelling in the same scope: a later
	// use may mean either declaration, so with one the rename is not proven.
	// For two items, target is the first, which every use resolves to.
	twin bool
	// blocked, when set and true once every declaration is known, turns the
	// fix into the alternative alt (a recase whose name is taken).
	blocked func() bool
	alt     string
}

// occurrence is one name of a file.
type occurrence struct {
	id *ast.Ident
	// ref is what the name stands for, a capture followed to its source.
	ref  Ref
	kind occKind
	// scopeEnd is the end of the innermost construct that scopes a local
	// declared here.
	scopeEnd uint32
	// operand is the asm operand the name is the value of, when the template
	// names the operand by it.
	operand *ast.AsmOperand
}

type occKind uint8

const (
	// occName stands for one thing.
	occName occKind = iota
	// occQualified follows a '.', so no scope is searched for it.
	occQualified
	// occRecord is `(n)` in a record literal, short for `(n: n)`.
	occRecord
	// occPattern is `P(n)` in a pattern: the field n and a local of its name.
	occPattern
)

// Name is one name of a file: where it stands and what it resolved to, a
// capture in a fn literal followed to the local it captures.
type Name struct {
	Span source.Span
	Ref  Ref
}

// Names lists the names of the module's file fi in source order, for a tool
// that checks a rename moved a declaration and its uses together.
func (in *Info) Names(fi *FileInfo, names *source.Interner) []Name {
	if fi == nil || fi.File == nil {
		return nil
	}
	byID := make(map[types.ItemID]*ItemInfo, len(in.Items))
	for _, it := range in.Items {
		byID[it.Item] = it
	}
	of := func(id types.ItemID) *ItemInfo { return byID[id] }
	occs := occurrences(fi, names, of)
	out := make([]Name, len(occs))
	for i, o := range occs {
		out[i] = Name{Span: o.id.Span(), Ref: o.ref}
	}
	return out
}

func (m *Module) occurrences(fs *fileState) []occurrence {
	return occurrences(fs.fi, m.s.in, func(id types.ItemID) *ItemInfo {
		if rec := m.byID[id]; rec != nil {
			return rec.info
		}
		return nil
	})
}

// occurrences lists the names of a file in source order.
func occurrences(fi *FileInfo, names *source.Interner, item func(types.ItemID) *ItemInfo) []occurrence {
	var out []occurrence
	refs := fi.Refs
	add := func(id *ast.Ident, kind occKind, scopeEnd uint32, op *ast.AsmOperand) {
		if id != nil && int(id.ID()) < len(refs) {
			out = append(out, occurrence{id: id, ref: captured(refs[id.ID()], item), kind: kind, scopeEnd: scopeEnd, operand: op})
		}
	}
	var walk func(n ast.Node, scopeEnd uint32, template string)
	walk = func(n ast.Node, scopeEnd uint32, template string) {
		switch x := n.(type) {
		case *ast.Ident:
			add(x, occName, scopeEnd, nil)
			return
		case *ast.FieldExpr:
			walk(x.X, scopeEnd, "")
			add(x.Name, occQualified, scopeEnd, nil)
			return
		case *ast.Path:
			for i, id := range x.Names {
				if i == 0 {
					add(id, occName, scopeEnd, nil)
				} else {
					add(id, occQualified, scopeEnd, nil)
				}
			}
			return
		case *ast.RecField:
			if x.Value == nil {
				add(x.Name, occRecord, scopeEnd, nil)
				return
			}
		case *ast.PatField:
			if x.Pat == nil {
				add(x.Name, occPattern, scopeEnd, nil)
				return
			}
		case *ast.RecordPat:
			if x.Elems { // `[a, b] := xs` names elements, not fields
				for _, f := range x.Fields {
					if f != nil {
						add(f.Name, occName, scopeEnd, nil)
					}
				}
				return
			}
		case *ast.AsmStmt:
			if x.Template != nil {
				template = x.Template.Raw
			}
		case *ast.AsmOperand:
			if id, ok := x.Value.(*ast.Ident); ok && x.Label == nil {
				if name := names.Str(id.Name); strings.Contains(template, "{"+name+"}") || strings.Contains(template, "{"+name+":") {
					add(id, occName, scopeEnd, x)
					return
				}
			}
		case *ast.Block, *ast.IfStmt, *ast.ForStmt, *ast.Arm, *ast.ScopeStmt, *ast.ElseExpr, *ast.FnLit, ast.Item:
			scopeEnd = n.Span().End
		}
		ast.EachChild(n, func(c ast.Node) { walk(c, scopeEnd, template) })
	}
	walk(fi.File, fi.File.Span().End, "")
	return out
}

// captured follows a capture through the fn literals that pass it on to the
// local, parameter or result it captures.
func captured(r Ref, item func(types.ItemID) *ItemInfo) Ref {
	for r.Kind == RefCapture {
		lit := item(types.ItemID(r.B))
		if lit == nil || int(r.A) >= len(lit.Captures) {
			break
		}
		r = lit.Captures[r.A].Of
	}
	return r
}

// applyFixups completes the recase and rename fixes.
func (m *Module) applyFixups() {
	if len(m.fixups) == 0 {
		return
	}
	occs := map[int][]occurrence{}
	reach := func(fx *fixup) []*fileState {
		if fx.file < 0 {
			return m.files
		}
		return []*fileState{m.files[fx.file]}
	}
	for i := range m.fixups {
		for _, fs := range reach(&m.fixups[i]) {
			if _, ok := occs[fs.idx]; !ok {
				occs[fs.idx] = m.occurrences(fs)
			}
		}
	}
	// picked are the new names given out so far, by the item that holds them,
	// so two renames of one item differ.
	picked := map[source.Span]map[string]bool{}
	for i := range m.fixups {
		fx := &m.fixups[i]
		if fx.blocked != nil && fx.blocked() {
			fx.d.Alt(fx.alt)
			continue
		}
		var uses []occurrence
		at := occurrence{scopeEnd: ^uint32(0)}
		first := source.Span{}
		if fx.twin && fx.target.Kind == RefItem {
			first = m.s.cfg.Items.Get(types.ItemID(fx.target.A)).Span
		}
		for _, fs := range reach(fx) {
			for _, o := range occs[fs.idx] {
				switch {
				case o.id.Span() == fx.decl:
					at = o
				case sameTarget(o.ref, fx.target) && o.id.Span() != first:
					uses = append(uses, o)
				}
			}
		}
		text := fx.text
		if fx.base != "" {
			used := m.namesIn(reach(fx), fx.within)
			mine := picked[fx.within]
			if mine == nil {
				mine = map[string]bool{}
				picked[fx.within] = mine
			}
			text = nextFree(fx.base, func(c string) bool { return used[Fold(c)] || mine[Fold(c)] || !m.spellable(c) })
			mine[Fold(text)] = true
		}
		if fx.twin && len(uses) > 0 {
			// A local's uses here all follow the later declaration.
			fx.d.Alt("rename one of the two, this one to `" + text + "`, and each use that means it: " + m.positions(uses))
			continue
		}
		if fx.base == "" && m.meansElse(fx, text, at, occs) {
			fx.d.Alt(fx.alt)
			continue
		}
		edits := m.renameEdits(at, fx.decl, text, fx.base != "")
		for _, u := range uses {
			edits = append(edits, m.renameEdits(u, u.id.Span(), text, fx.base != "")...)
		}
		sort.SliceStable(edits, func(i, j int) bool {
			if edits[i].Span.File != edits[j].Span.File {
				return edits[i].Span.File < edits[j].Span.File
			}
			return edits[i].Span.Start < edits[j].Span.Start
		})
		fx.d.Fix(diag.Fix{Class: diag.Proven, Edits: edits, Why: fx.why})
	}
	m.fixups = nil
}

// renameEdits gives one name its new text. A record field named by a
// shorthand keeps its name; a pattern's does too, in the case every field
// has. A type is never a record's value: `(T)` is T in parentheses. An asm
// operand the template names by its value gets that name as its label.
func (m *Module) renameEdits(o occurrence, at source.Span, text string, renamed bool) []diag.Edit {
	if o.id == nil {
		return []diag.Edit{{Span: at, Text: text}}
	}
	old := m.str(o.id.Name)
	switch {
	case o.kind == occRecord && !m.isTypeRef(o.ref):
		text = old + ": " + text
	case o.kind == occPattern && renamed:
		if !IsSnake(old) {
			old = ToSnake(old)
		}
		text = old + ": " + text
	case o.operand != nil:
		start := o.operand.Span()
		start.End = start.Start
		return []diag.Edit{{Span: start, Text: old + ": "}, {Span: at, Text: text}}
	}
	return []diag.Edit{{Span: at, Text: text}}
}

func (m *Module) isTypeRef(r Ref) bool {
	return r.Kind == RefItem && isTypeKind(m.s.cfg.Items.Get(types.ItemID(r.A)).Kind)
}

// meansElse reports whether the recased name text already stands for
// something else where the recased declaration will be seen: in a local's
// scope from its declaration on, or anywhere in reach of a module-level name.
// The recase would then change what that other name means.
func (m *Module) meansElse(fx *fixup, text string, at occurrence, occs map[int][]occurrence) bool {
	local := fx.target.Kind == RefLocal || fx.target.Kind == RefParam
	for idx, list := range occs {
		if fx.file >= 0 && idx != fx.file {
			continue
		}
		for _, o := range list {
			if o.kind == occQualified || o.ref.Kind == RefNone || o.ref.Kind == RefPoison || o.ref.Kind == RefLabel || sameTarget(o.ref, fx.target) || m.str(o.id.Name) != text {
				continue
			}
			sp := o.id.Span()
			if sp != fx.decl && (!local || sp.Start >= fx.decl.Start && sp.Start < at.scopeEnd) {
				return true
			}
		}
	}
	return false
}

// spellable reports whether name may be declared and hides no name of the
// module or the prelude.
func (m *Module) spellable(name string) bool {
	if _, kw := ast.Keyword(name); kw {
		return false
	}
	if len(m.rec.folded[Fold(name)]) > 0 {
		return false
	}
	sym, ok := m.s.in.Lookup(name)
	if !ok {
		return true
	}
	_, prelude := m.preludeName(sym)
	return declarable(sym) && !prelude
}

// namesIn is the folded form of every name token in the files, or in within
// when it is set, quoted code included.
func (m *Module) namesIn(files []*fileState, within source.Span) map[string]bool {
	out := map[string]bool{}
	for _, fs := range files {
		src := m.sourceFile(fs.fi.FileID)
		if src == nil {
			continue
		}
		for _, t := range fs.fi.File.Tokens {
			if t.Kind == ast.TokIdent && t.End() <= src.Len() && (!within.IsValid() || t.Start >= within.Start && t.Start < within.End) {
				out[Fold(t.Text(src.Text))] = true
			}
		}
	}
	return out
}

// positions lists where names stand, as line:col, for an alternative.
func (m *Module) positions(os []occurrence) string {
	var b strings.Builder
	for i, o := range os {
		src := m.sourceFile(o.id.Span().File)
		if src == nil {
			continue
		}
		if i > 0 {
			b.WriteString(", ")
		}
		if i == maxPositions {
			b.WriteString("…")
			break
		}
		b.WriteString(src.LineCol(o.id.Span().Start).String())
	}
	return b.String()
}

// maxPositions bounds the uses an alternative lists.
const maxPositions = 8

func sameTarget(r, t Ref) bool {
	return r.Kind == t.Kind && r.A == t.A && r.B == t.B && r.Kind != RefNone
}
