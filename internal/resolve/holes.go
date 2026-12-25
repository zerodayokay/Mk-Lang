// Why: a hole of a format, `"{name} {r.line}"`, reads names of the scope, but
// only where the string is the format of a call that prints; that is known
// only once check has the callee's type. In every other call the string is
// text, so its names may have no effect at all, not even an error.
//
// What: HoleLit, what the names of one string literal would mean if its call
// formats; HeldUnused and HeldImport, the unused-name reports that wait for
// the answer; the walker's holes, which fills them, and setRef and mention.
//
// How: while a hole is walked, walker.hole diverts what a lookup leaves
// behind (the Refs, reads, diagnostics, uses and captures) into the literal's
// HoleLit. A capture only a hole needs is recorded as Soft. Check commits the
// HoleLit of a call that formats and drops the others.

package resolve

import (
	"slices"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/source"
	"mk/internal/types"
)

// HoleLit is what the names in the holes of a string literal mean, should the
// call it is written in format it. Nothing of it is in the FileInfo's Refs,
// the item's Reads or Info.Diags.
type HoleLit struct {
	Lit *ast.BasicLit
	// Refs resolves the names: the Idents and FieldExprs of Lit.Holes.
	Refs []HoleRef
	// Diags are the diagnostics of the names that did not resolve.
	Diags []*diag.Diagnostic
	// Reads are the reads the lookups made, with zero hashes.
	Reads types.ReadSet
	// Captures are the names the holes capture, when the literal stands in a
	// fn literal: each is an entry of that item's Captures.
	Captures []source.Symbol

	imports []int
	// open is set when the string may mean any name.
	open bool
	// certain is set when the callee is known here to print, so a rename may
	// edit the names in the string.
	certain bool
}

// HoleRef is the resolution of one node of a hole.
type HoleRef struct {
	Node ast.NodeID
	Ref  Ref
}

// Ref is the resolution of a node of the literal's holes, RefNone for any
// other node.
func (h *HoleLit) Ref(n ast.NodeID) Ref {
	for _, r := range h.Refs {
		if r.Node == n {
			return r.Ref
		}
	}
	return Ref{}
}

func (h *HoleLit) set(n ast.NodeID, r Ref) {
	for i := range h.Refs {
		if h.Refs[i].Node == n {
			h.Refs[i].Ref = r
			return
		}
	}
	h.Refs = append(h.Refs, HoleRef{n, r})
}

// HeldUnused is the E0208 of a local that only holes name. It holds when none
// of them stands in a call that formats.
type HeldUnused struct {
	Diag  *diag.Diagnostic
	Holes []HoleUse
}

// HeldImport is HeldUnused for an import binding.
type HeldImport struct {
	Diag  *diag.Diagnostic
	Holes []HoleUse
}

// HoleUse names a literal with holes: its item and its node.
type HoleUse struct {
	Item types.ItemID
	Lit  ast.NodeID
}

// HoleLit is the item's HoleLit of a string literal, nil when it has none.
func (it *ItemInfo) HoleLit(lit ast.NodeID) *HoleLit {
	for _, h := range it.Holes {
		if h.Lit.ID() == lit {
			return h
		}
	}
	return nil
}

// setRef records the resolution of a node: in the FileInfo, or in the HoleLit
// of the hole being walked.
func (w *walker) setRef(n ast.NodeID, r Ref) {
	if w.hole != nil {
		if n != ast.NoNode {
			w.hole.set(n, r)
		}
		return
	}
	w.fs.setRef(n, r)
}

// mention notes that a hole names the local r stands for.
func (w *walker) mention(r Ref) {
	use := HoleUse{w.rec.item.ID, w.hole.Lit.ID()}
	for _, f := range w.bodies {
		if uint32(f.rec.item.ID) != r.B {
			continue
		}
		if f.mentions == nil {
			f.mentions = map[LocalID][]HoleUse{}
		}
		f.mentions[LocalID(r.A)] = append(f.mentions[LocalID(r.A)], use)
	}
}

// holes resolves the names in the format of a call, softly. A hole whose
// first name is a field of the call's record literal is that field's in any
// call, so it is left alone.
func (w *walker) holes(e *ast.CallExpr) {
	for i, a := range e.Args {
		if a == nil {
			continue
		}
		lit, ok := a.Value.(*ast.BasicLit)
		if !ok || !HasHoles(lit) {
			continue
		}
		var rec *ast.RecordLit
		if i+1 < len(e.Args) && e.Args[i+1] != nil {
			rec, _ = e.Args[i+1].Value.(*ast.RecordLit)
		}
		h := &HoleLit{Lit: lit, certain: w.prints(e.Fun)}
		w.rec.info.Holes = append(w.rec.info.Holes, h)
		w.hole = h
		for _, x := range lit.Holes {
			if !RecordHas(rec, HoleRoot(x).Name) {
				w.expr(x)
			}
		}
		for _, name := range lit.HoleWords {
			if !RecordHas(rec, name) {
				w.holeWord(name)
			}
		}
		// A misspelled name may stand for any of them too.
		if h.open = lit.HoleOpen || len(h.Diags) > 0; h.open {
			for i := range w.locals {
				w.mentionLocal(&w.locals[i])
			}
		}
		w.hole = nil
	}
}

// HasHoles reports whether a string literal mentions names.
func HasHoles(lit *ast.BasicLit) bool {
	return len(lit.Holes) > 0 || len(lit.HoleWords) > 0 || lit.HoleOpen
}

// holeWord mentions what a name of HoleWords stands for, a local or an
// import. A name that stands for nothing is no error here: the string has its
// own, or is text.
func (w *walker) holeWord(name source.Symbol) {
	switch h, ok := w.find(name); {
	case ok && h.step == 1:
		w.mentionLocal(h.local)
	case ok && h.step == 4:
		w.useBinding(h.binding)
	}
}

// mentionLocal is mention for a local no use has been seen of.
func (w *walker) mentionLocal(sc *scoped) {
	f := w.bodies[sc.body]
	if !f.body.Locals[sc.local].Used {
		w.mention(Ref{Kind: RefLocal, Segs: 1, A: uint32(sc.local), B: uint32(f.rec.item.ID)})
	}
}

// HoleRoot is the first name of a hole.
func HoleRoot(x ast.Expr) *ast.Ident {
	for {
		switch e := x.(type) {
		case *ast.FieldExpr:
			x = e.X
		case *ast.Ident:
			return e
		default:
			source.ICEf(x.Span(), "resolve: a hole is no field path")
		}
	}
}

// RecordHas reports whether the record literal writes a field of that name.
func RecordHas(rec *ast.RecordLit, name source.Symbol) bool {
	if rec == nil {
		return false
	}
	for _, f := range rec.Fields {
		if f != nil && f.Name != nil && f.Name.Name == name {
			return true
		}
	}
	return false
}

// prints reports whether a callee prints for certain: the prelude's Print, or
// a Print method of a parameter written `&System`.
func (w *walker) prints(fun ast.Expr) bool {
	switch f := fun.(type) {
	case *ast.Ident:
		r := w.fs.fi.ref(f)
		id, ok := w.m.preludeName(f.Name)
		return ok && r.Kind == RefItem && id == types.ItemID(r.A) && w.m.str(f.Name) == "Print"
	case *ast.FieldExpr:
		x, ok := f.X.(*ast.Ident)
		if n := w.m.str(f.Name.Name); !ok || n != "Print" && n != "PrintErr" {
			return false
		}
		r := w.fs.fi.ref(x)
		if r.Kind != RefParam {
			return false
		}
		for _, b := range w.bodies {
			if uint32(b.rec.item.ID) != r.B {
				continue
			}
			for _, p := range paramsOf(b.rec.node) {
				if p != nil && p.Name != nil && p.Name.Name == x.Name {
					return w.isSystemRef(p.Type)
				}
			}
		}
	}
	return false
}

func paramsOf(n ast.Node) []*ast.Param {
	switch n := n.(type) {
	case *ast.FuncDecl:
		return n.Sig.Params
	case *ast.TestItem:
		return []*ast.Param{n.Param}
	case *ast.FnLit:
		return n.Params
	}
	return nil
}

// isSystemRef reports whether t is written `&System`, the prelude's.
func (w *walker) isSystemRef(t ast.Type) bool {
	rt, ok := t.(*ast.RefType)
	if !ok {
		return false
	}
	pt, ok := rt.Elem.(*ast.PathType)
	if !ok || pt.Path == nil || len(pt.Path.Names) != 1 {
		return false
	}
	n := pt.Path.Names[0]
	_, ok = w.m.preludeName(n.Name)
	_, own := w.m.rec.names.Get(n.Name)
	return ok && !own && w.m.str(n.Name) == "System"
}

// importHoles are the literals whose holes use binding i of file idx.
func (m *Module) importHoles(idx, i int) []HoleUse {
	var out []HoleUse
	for _, r := range m.recs {
		if r.info.File != idx {
			continue
		}
		for _, h := range r.info.Holes {
			if h.open || slices.Contains(h.imports, i) {
				out = append(out, HoleUse{r.item.ID, h.Lit.ID()})
			}
		}
	}
	return out
}

// holeNames are the names a string's spelling has right after a `{`: the
// first name of each hole, if it is a format.
func holeNames(raw string) []string {
	var out []string
	for i := 0; i < len(raw); i++ {
		if raw[i] != '{' {
			continue
		}
		if i+1 < len(raw) && raw[i+1] == '{' {
			i++
			continue
		}
		j := i + 1
		for j < len(raw) && (raw[j] == '_' || isLower(raw[j]) || isUpper(raw[j]) || isDigit(raw[j])) {
			j++
		}
		if j > i+1 {
			out = append(out, raw[i+1:j])
		}
		i = j - 1
	}
	return out
}
