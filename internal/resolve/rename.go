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
// local is written out, `(n: n2)`. Whether the call `P(n)` constructs is read
// from what P resolves to; where that is open here, as for an enum of another
// module, the fix is an alternative. A fresh name differs, ignoring case and
// underscores, from every name in reach. A recase onto a spelling that means
// something else in the declaration's scope, and a rename that would have to
// give a use to one of two equal names, stay alternatives. A module may have
// thousands of fixes, so the names are grouped once for all of them (renamer).

package resolve

import (
	"slices"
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
	// callee is the called expression of an occArg.
	callee ast.Expr
	// hole is the string literal the name is in, nil elsewhere.
	hole *HoleLit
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
	// occArg is a bare argument `F(n)`: a value, or in a construction the
	// field n and the value of its name.
	occArg
)

// Name is one name of a file: where it stands and what it resolved to, a
// capture in a fn literal followed to the local it captures.
type Name struct {
	Span source.Span
	Ref  Ref
}

// Names lists the names of the module's file fi in source order, those in the
// holes of its strings too, for a tool
// that checks a rename moved a declaration and its uses together.
func (in *Info) Names(fi *FileInfo, names *source.Interner) []Name {
	if fi == nil || fi.File == nil {
		return nil
	}
	byID := make(map[types.ItemID]*ItemInfo, len(in.Items))
	holes := map[ast.NodeID]*HoleLit{}
	for _, it := range in.Items {
		byID[it.Item] = it
		if it.File < len(in.Files) && in.Files[it.File] == fi {
			for _, h := range it.Holes {
				holes[h.Lit.ID()] = h
			}
		}
	}
	of := func(id types.ItemID) *ItemInfo { return byID[id] }
	occs := occurrences(fi, names, holes, of)
	out := make([]Name, len(occs))
	for i, o := range occs {
		out[i] = Name{Span: o.id.Span(), Ref: o.ref}
	}
	return out
}

func (m *Module) occurrences(fs *fileState) []occurrence {
	holes := map[ast.NodeID]*HoleLit{}
	for _, r := range m.recs {
		if r.info.File == fs.idx {
			for _, h := range r.info.Holes {
				holes[h.Lit.ID()] = h
			}
		}
	}
	return occurrences(fs.fi, m.s.in, holes, func(id types.ItemID) *ItemInfo {
		if rec := m.byID[id]; rec != nil {
			return rec.info
		}
		return nil
	})
}

// occurrences lists the names of a file in source order.
func occurrences(fi *FileInfo, names *source.Interner, holes map[ast.NodeID]*HoleLit, item func(types.ItemID) *ItemInfo) []occurrence {
	var out []occurrence
	refs := fi.Refs
	var hole *HoleLit // the literal whose holes are being walked
	add := func(id *ast.Ident, kind occKind, scopeEnd uint32, op *ast.AsmOperand) {
		if id != nil && int(id.ID()) < len(refs) {
			r := refs[id.ID()]
			if hole != nil {
				r = hole.Ref(id.ID())
			}
			out = append(out, occurrence{id: id, ref: captured(r, item), kind: kind, scopeEnd: scopeEnd, operand: op, hole: hole})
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
		case *ast.BasicLit:
			if hole = holes[x.ID()]; hole != nil {
				for _, h := range x.Holes {
					walk(h, scopeEnd, "")
				}
				hole = nil
			}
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
		case *ast.CallExpr:
			walk(x.Fun, scopeEnd, "")
			for _, a := range x.Args {
				if a == nil {
					continue
				}
				if id, ok := a.Value.(*ast.Ident); ok && a.Name == nil {
					if add(id, occArg, scopeEnd, nil); len(out) > 0 && out[len(out)-1].id == id {
						out[len(out)-1].callee = x.Fun
					}
					continue
				}
				walk(a, scopeEnd, "")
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

// renamer completes the fixes of a module. It holds what they share: each
// file's names by what they stand for, by spelling and by place, and the names
// in reach of a rename.
type renamer struct {
	m     *Module
	files map[int]*fileNames
	// names are the folded names in reach, picked the new names given out so
	// far, by the item that holds them, so two renames of one item differ.
	names  map[nameScope]map[string]bool
	picked map[source.Span]map[string]bool
	// next is the digit to try next. The names taken only grow, so a digit
	// once taken stays so.
	next map[baseName]int
	// steps counts the names looked at.
	steps int
}

// nameScope is where a new name must be free: an item, or the whole of a file
// or (-1) of the module.
type nameScope struct {
	file   int
	within source.Span
}

type baseName struct {
	in   nameScope
	base string
}

// fileNames are the names of one file. The lists of bySym are in source order.
type fileNames struct {
	byRef map[Ref][]occurrence
	bySym map[source.Symbol][]occurrence
	at    map[source.Span]occurrence
}

// refKey is a Ref without what sameTarget does not compare.
func refKey(r Ref) Ref { return Ref{Kind: r.Kind, A: r.A, B: r.B} }

// file is the fileNames of fs, made when a fix first needs it.
func (r *renamer) file(fs *fileState) *fileNames {
	if f := r.files[fs.idx]; f != nil {
		return f
	}
	f := &fileNames{byRef: map[Ref][]occurrence{}, bySym: map[source.Symbol][]occurrence{}, at: map[source.Span]occurrence{}}
	r.files[fs.idx] = f
	for _, o := range r.m.occurrences(fs) {
		r.steps++
		k := refKey(o.ref)
		f.byRef[k] = append(f.byRef[k], o)
		f.bySym[o.id.Name] = append(f.bySym[o.id.Name], o)
		f.at[o.id.Span()] = o
	}
	for _, os := range f.bySym {
		sort.SliceStable(os, func(i, j int) bool { return os[i].id.Span().Start < os[j].id.Span().Start })
	}
	return f
}

// reach are the files whose names a fix may edit.
func (r *renamer) reach(fx *fixup) []*fileState {
	if fx.file < 0 {
		return r.m.files
	}
	return r.m.files[fx.file : fx.file+1]
}

// freshName is fx's base with the first digit that makes a free name.
func (r *renamer) freshName(fx *fixup) string {
	in := nameScope{fx.file, fx.within}
	used := r.names[in]
	if used == nil {
		used = r.namesIn(r.reach(fx), fx.within)
		r.names[in] = used
	}
	mine := r.picked[fx.within]
	if mine == nil {
		mine = map[string]bool{}
		r.picked[fx.within] = mine
	}
	from := baseName{in, fx.base}
	text, n := nextFreeFrom(fx.base, max(r.next[from], 2), func(c string) bool {
		r.steps++
		return used[Fold(c)] || mine[Fold(c)] || !r.m.spellable(c)
	})
	r.next[from] = n
	mine[Fold(text)] = true
	return text
}

// applyFixups completes the recase and rename fixes.
func (m *Module) applyFixups() {
	if len(m.fixups) == 0 {
		return
	}
	r := &renamer{m: m, files: map[int]*fileNames{}, names: map[nameScope]map[string]bool{},
		picked: map[source.Span]map[string]bool{}, next: map[baseName]int{}}
	for i := range m.fixups {
		r.apply(&m.fixups[i])
	}
	m.fixups = nil
	m.renameSteps += r.steps
}

func (r *renamer) apply(fx *fixup) {
	m := r.m
	if fx.blocked != nil && fx.blocked() {
		fx.d.Alt(fx.alt)
		return
	}
	var uses []occurrence
	at := occurrence{scopeEnd: ^uint32(0)}
	first := source.Span{}
	if fx.twin && fx.target.Kind == RefItem {
		first = m.s.cfg.Items.Get(types.ItemID(fx.target.A)).Span
	}
	for _, fs := range r.reach(fx) {
		names := r.file(fs)
		if o, ok := names.at[fx.decl]; ok {
			at = o
		}
		if fx.target.Kind == RefNone {
			continue
		}
		for _, o := range names.byRef[refKey(fx.target)] {
			r.steps++
			if sp := o.id.Span(); sp != fx.decl && sp != first {
				uses = append(uses, o)
			}
		}
	}
	text := fx.text
	if fx.base != "" {
		text = r.freshName(fx)
	}
	if fx.twin && len(uses) > 0 {
		// A local's uses here all follow the later declaration.
		fx.d.Alt("rename one of the two, this one to `" + text + "`, and each use that means it: " + m.positions(uses))
		return
	}
	if fx.base == "" && r.meansElse(fx, text, at) {
		fx.d.Alt(fx.alt)
		return
	}
	if i := slices.IndexFunc(uses, func(o occurrence) bool { return o.hole != nil && !o.hole.certain }); i >= 0 {
		fx.d.Alt("rename this one to `" + text + "` with each use of it (not applied: whether the string at " + m.positions(uses[i:i+1]) + " formats is not known here)")
		return
	}
	if open := m.openArgs(uses, text); len(open) > 0 {
		fx.d.Alt("rename this one to `" + text + "` with each use of it (not applied: a bare argument may also name a field at " + m.positions(open) + ")")
		return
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
	case o.kind == occArg:
		if field, _ := m.argField(o, text); field != "" {
			text = field + ": " + text
		}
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

// openArgs are the bare arguments among os of which argField cannot tell
// whether they name a field.
func (m *Module) openArgs(os []occurrence, text string) []occurrence {
	var open []occurrence
	for _, o := range os {
		if _, ok := m.argField(o, text); o.kind == occArg && !ok {
			open = append(open, o)
		}
	}
	return open
}

// argField is the field that a bare argument also names and that a value
// called text no longer would, "" for none. ok is false when that is not
// known here.
//
// A type of this module lists its fields. One of another module that compiles
// spells them in snake_case, so there a name that is no field is an error
// before and after.
func (m *Module) argField(o occurrence, text string) (field string, ok bool) {
	if o.kind != occArg {
		return "", true
	}
	old := m.str(o.id.Name)
	fields, known, ok := m.constructs(o.callee, o.id.Span().File)
	switch {
	case !ok:
		return "", false
	case !known:
		if old = ToSnake(old); old == text {
			return "", true
		}
		return old, true
	}
	for _, f := range fields {
		if f == old {
			return old, true
		}
	}
	return "", true
}

// constructs reports what a call of fun does with a bare argument: fields are
// the names it may give, none for a call or a conversion; known is false for
// a type whose fields are not at hand; ok is false when this module cannot
// tell a construction from a call.
//
// It reads fun as check does: a type constructs when it is written `P`,
// `P[T]` or either after a module's name, and a variant when it is written
// after such a type. Any other expression is a value, whose members are
// methods and fields of fn type. Parentheses are looked through: check allows
// none around a type, and once they are gone it is a construction.
func (m *Module) constructs(fun ast.Expr, file source.FileID) (fields []string, known, ok bool) {
	fi := m.fileInfo(file)
	if fi == nil {
		return nil, false, false
	}
	fun = fi.head(fun)
	switch fun.(type) {
	case *ast.Ident, *ast.FieldExpr:
	default:
		return nil, true, true // a value is called
	}
	switch r := fi.ref(fun); r.Kind {
	case RefItem:
		return m.itemFields(types.ItemID(r.A), "", 0)
	case RefLocal, RefParam, RefCapture, RefPrim, RefUniverse, RefResult, RefField:
		return nil, true, true
	case RefDeferred, RefNone:
		if f, is := fun.(*ast.FieldExpr); is && f.Name != nil {
			return m.memberFields(fi, f.X, m.str(f.Name.Name))
		}
	}
	return nil, false, false
}

// memberFields is constructs for a call of x's member.
func (m *Module) memberFields(fi *FileInfo, x ast.Expr, member string) (fields []string, known, ok bool) {
	x = fi.head(x)
	f, chain := x.(*ast.FieldExpr)
	if _, name := x.(*ast.Ident); !name && !chain {
		return nil, true, true
	}
	switch r := fi.ref(x); r.Kind {
	case RefItem:
		return m.itemFields(types.ItemID(r.A), member, 0)
	case RefLocal, RefParam, RefCapture, RefPrim, RefTypeParam, RefResult, RefField, RefDeferred:
		return nil, true, true
	case RefNone:
		// A chain that starts at no name, `F(a).b`, is a value and has no
		// Ref of its own.
		value := chain && !startsAtName(f)
		return nil, value, value
	}
	return nil, false, false // Self, a poisoned name, a name still to come
}

// startsAtName reports whether the first link of a member chain is a name.
func startsAtName(f *ast.FieldExpr) bool {
	for {
		x, is := f.X.(*ast.FieldExpr)
		if !is {
			_, name := f.X.(*ast.Ident)
			return name
		}
		f = x
	}
}

// head is x without parentheses and without brackets that are or may be type
// arguments. `x.M[T]` and `x.f[0]` read alike here, and so do those of an
// unknown name; what stands before the brackets then tells a type from a
// value. A variant takes brackets too, and still names its fields.
func (fi *FileInfo) head(x ast.Expr) ast.Expr {
	for {
		p, is := x.(*ast.ParenExpr)
		if !is {
			break
		}
		x = p.X
	}
	if ix, is := x.(*ast.IndexExpr); is && (int(ix.ID()) >= len(fi.Readings) || fi.Readings[ix.ID()] != ReadIndex) {
		return ix.X
	}
	return x
}

func (fi *FileInfo) ref(n ast.Node) Ref {
	if int(n.ID()) < len(fi.Refs) {
		return fi.Refs[n.ID()]
	}
	return Ref{Kind: RefPoison}
}

// maxAliases bounds a chain of aliases, which may be a cycle in a broken
// program.
const maxAliases = 8

// itemFields is constructs for a call of an item, or of its member when that
// is not "".
func (m *Module) itemFields(id types.ItemID, member string, depth int) (fields []string, known, ok bool) {
	it := m.s.cfg.Items.Get(id)
	var node ast.Node
	if rec := m.byID[id]; rec != nil {
		node = rec.node
	}
	list := func(fs []*ast.Field) []string {
		var out []string
		for _, f := range fs {
			if f != nil && f.Name != nil {
				out = append(out, m.str(f.Name.Name))
			}
		}
		return out
	}
	switch it.Kind {
	case types.KindFunc, types.KindConst, types.KindGlobal, types.KindInterface:
		return nil, true, true
	case types.KindStruct, types.KindError:
		if member != "" {
			return nil, true, true // a method of it
		}
		switch d := node.(type) {
		case *ast.StructDecl:
			for _, mem := range d.Members {
				if f, is := mem.(*ast.FieldMember); is && f.Name != nil {
					fields = append(fields, m.str(f.Name.Name))
				}
			}
			return fields, true, true
		case *ast.ErrorDecl:
			return list(d.Fields), true, true
		}
		return nil, false, true
	case types.KindEnum:
		if member == "" {
			return nil, true, true
		}
		for _, f := range m.s.MethodsOf(id) {
			if m.str(m.s.cfg.Items.Get(f).Name) == member {
				return nil, true, true
			}
		}
		if d, is := node.(*ast.EnumDecl); is {
			for _, v := range d.Variants {
				if v != nil && v.Name != nil && m.str(v.Name.Name) == member {
					return list(v.Fields), true, true
				}
			}
		}
	case types.KindAlias:
		d, is := node.(*ast.AliasDecl)
		if !is || depth == maxAliases {
			break
		}
		fi := m.files[m.byID[id].file].fi
		switch t := d.Type.(type) {
		case *ast.PathType:
			if int(t.ID()) < len(fi.Refs) {
				switch r := fi.Refs[t.ID()]; r.Kind {
				case RefItem:
					return m.itemFields(types.ItemID(r.A), member, depth+1)
				case RefPrim:
					return nil, true, true
				}
			}
		}
	}
	return nil, false, false
}

// fileInfo is the side table of a file of this module.
func (m *Module) fileInfo(id source.FileID) *FileInfo {
	for _, fs := range m.files {
		if fs.fi.FileID == id {
			return fs.fi
		}
	}
	return nil
}

func (m *Module) isTypeRef(r Ref) bool {
	return r.Kind == RefItem && isTypeKind(m.s.cfg.Items.Get(types.ItemID(r.A)).Kind)
}

// meansElse reports whether the recased name text already stands for
// something else where the recased declaration will be seen: in a local's
// scope from its declaration on, or anywhere in reach of a module-level name.
// The recase would then change what that other name means.
func (r *renamer) meansElse(fx *fixup, text string, at occurrence) bool {
	sym, ok := r.m.s.in.Lookup(text)
	if !ok {
		return false // no name is spelled so
	}
	local := fx.target.Kind == RefLocal || fx.target.Kind == RefParam
	for _, fs := range r.reach(fx) {
		list := r.file(fs).bySym[sym]
		if local {
			list = list[sort.Search(len(list), func(i int) bool { return list[i].id.Span().Start >= fx.decl.Start }):]
		}
		for _, o := range list {
			r.steps++
			sp := o.id.Span()
			if local && sp.Start >= at.scopeEnd {
				break
			}
			if o.kind == occQualified || o.ref.Kind == RefNone || o.ref.Kind == RefPoison || o.ref.Kind == RefLabel || sameTarget(o.ref, fx.target) {
				continue
			}
			if sp != fx.decl {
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
func (r *renamer) namesIn(files []*fileState, within source.Span) map[string]bool {
	out := map[string]bool{}
	for _, fs := range files {
		src := r.m.sourceFile(fs.fi.FileID)
		if src == nil {
			continue
		}
		toks := fs.fi.File.Tokens
		if within.IsValid() {
			first := sort.Search(len(toks), func(i int) bool { return toks[i].Start >= within.Start })
			end := sort.Search(len(toks), func(i int) bool { return toks[i].Start >= within.End })
			toks = toks[first:max(first, end)]
		}
		for _, t := range toks {
			r.steps++
			if t.Kind == ast.TokIdent && t.End() <= src.Len() {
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
