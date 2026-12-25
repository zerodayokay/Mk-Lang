// Why: a hole of a format names a value of the scope, `Print(w, "{r.line}")`,
// but only in a call that formats. Resolve cannot tell, so it leaves what the
// names mean beside the literal (resolve.HoleLit); whoever types the call
// decides whether they count.
//
// What: FormatArg, one value a hole adds to a call's record; holeCall and
// holeArgs, which commit the holes of a Print-shaped call; settleHoles, which
// drops those of any other; captureUnit, which types a fn literal whose
// captures depend on the answer; and heldUnused, the E0208 that waited for it.
//
// How: a committed hole that no written field answers becomes a field of the
// record type, named by its whole path, `r.line`, which no written field can
// be called. A plain value is copied into it and any other is lent, as
// `(xs: &xs)` lends it. Everything after this point (the bounds, the format
// check, lower, mono) then sees a record as if it had been written. A fn
// literal is first typed as if it captured every name its strings mention,
// and once more without those no committed hole reads.

package check

import (
	"slices"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/resolve"
	"mk/internal/source"
	"mk/internal/types"
)

// FormatArg is a value that a hole of a format, and no written field, adds to
// the call's record: field Name holds X, or a shared reference to it when the
// field's type is not X's.
type FormatArg struct {
	Name source.Symbol
	X    ast.Expr
}

// holeState is what became of the names in a string's holes. A literal with
// none was in a call that has an error, or in code that was not checked.
type holeState uint8

const (
	// holesPlain: the call does not format, so the string is text.
	holesPlain holeState = iota + 1
	// holesCommitted: the call formats, so the names are uses.
	holesCommitted
)

// holeCall is a call whose format has holes that read the scope.
type holeCall struct {
	call *ast.CallExpr
	lit  *ast.BasicLit
	rec  *ast.RecordLit // the written record, nil when it is left out
	h    *resolve.HoleLit
	// failed is set when a name of a hole has an error, so the text is not
	// matched against the record.
	failed bool
}

// holeCallOf is the holeCall of a Print-shaped call e whose record parameter
// has type p, or nil: the format, argument fi, is a string literal with holes,
// and the record is left out or a record literal.
func (u *unit) holeCallOf(e *ast.CallExpr, in *infer, fi int, p types.TypeID) *holeCall {
	if fi < 0 || fi >= len(e.Args) || e.Args[fi] == nil || u.tab.Get(in.at(p)).Kind != types.KInfer {
		return nil
	}
	lit, ok := e.Args[fi].Value.(*ast.BasicLit)
	if !ok || len(lit.Holes) == 0 {
		return nil
	}
	hc := &holeCall{call: e, lit: lit}
	if fi+1 < len(e.Args) {
		if e.Args[fi+1] == nil {
			return nil
		}
		if hc.rec, ok = e.Args[fi+1].Value.(*ast.RecordLit); !ok {
			return nil
		}
	}
	if ii := u.m.byItem[u.it.ID]; ii != nil {
		hc.h = ii.HoleLit(lit.ID())
	}
	if hc.h == nil {
		return nil
	}
	return hc
}

// setHoles records a literal's state; a fields loop types a call once for
// each field, and one that formats is enough.
func (u *unit) setHoles(lit resolve.HoleUse, s holeState) {
	if u.b.holes == nil {
		u.b.holes = map[resolve.HoleUse]holeState{}
	}
	u.b.holes[lit] = max(u.b.holes[lit], s)
}

// commitHoles makes the names of hc's holes uses of the unit's: their Refs,
// reads, captures and diagnostics.
func (u *unit) commitHoles(hc *holeCall) {
	use := resolve.HoleUse{Item: u.it.ID, Lit: hc.lit.ID()}
	if u.b.holes[use] == holesCommitted {
		hc.failed = len(hc.h.Diags) > 0
		return // another copy of a fields loop
	}
	u.setHoles(use, holesCommitted)
	if u.b.HoleRefs == nil {
		u.b.HoleRefs = map[ast.NodeID]resolve.Ref{}
		u.x.holes = u.b.HoleRefs
	}
	for _, r := range hc.h.Refs {
		u.b.HoleRefs[r.Node] = r.Ref
	}
	u.b.Reads.Merge(&hc.h.Reads)
	for _, name := range hc.h.Captures {
		u.needCapture(name)
	}
	for _, d := range hc.h.Diags {
		hc.failed = true
		c := *d
		// The names stage found it, but only the call's type makes it an
		// error, so it is reported beside the other errors of the bodies.
		c.Phase = diag.PhaseTypes
		c.Alternatives = slices.Clone(d.Alternatives)
		if hc.rec != nil && c.Code == diag.E0201 {
			for _, f := range hc.rec.Fields {
				if f != nil && f.Name != nil && len(c.Alternatives) < 3 {
					c.Alt("`" + u.c.cfg.Interner.Str(f.Name.Name) + "`, a field of the record")
				}
			}
		}
		if first, ok := u.holeCauses[c.Message]; ok {
			c.ConsequenceOf(c.Code, first)
		} else {
			if u.holeCauses == nil {
				u.holeCauses = map[string]source.Span{}
			}
			u.holeCauses[c.Message] = c.At
		}
		u.b.Diags = append(u.b.Diags, &c)
	}
}

// holeArgs commits hc and gives the fields its holes add to the record, in
// the order of the text: one for each distinct path whose first name no
// written field has.
func (u *unit) holeArgs(hc *holeCall) []types.RecordField {
	u.commitHoles(hc)
	var args []FormatArg
	var fs []types.RecordField
	for _, x := range hc.lit.Holes {
		root := resolve.HoleRoot(x)
		if resolve.RecordHas(hc.rec, root.Name) {
			continue
		}
		name := u.c.cfg.Interner.Intern(holePath(u.c.cfg.Interner, x))
		seen := slices.ContainsFunc(args, func(a FormatArg) bool { return a.Name == name })
		n := len(u.b.Diags)
		t := u.expr(x, types.NoType)
		if seen {
			u.b.Diags = u.b.Diags[:n] // the first one reported it
			continue
		}
		u.scopeEscapes(x, t)
		ft := t
		if t == types.Poison {
			hc.failed = true
		} else if u.c.FactsIn(u.env, t).Kind != types.Plain {
			if ty := u.tab.Get(t); ty.Kind == types.KMut {
				ft = u.tab.Ref(ty.Elem)
			} else {
				ft = u.tab.Ref(t)
				u.packedField(x, x.Span(), "a hole of")
			}
		}
		args = append(args, FormatArg{name, x})
		fs = append(fs, types.RecordField{Name: name, Type: ft})
	}
	if u.b.Formats == nil {
		u.b.Formats = map[ast.NodeID][]FormatArg{}
	}
	u.b.Formats[hc.call.ID()] = args
	return fs
}

// holePath is a hole's path as written.
func holePath(in *source.Interner, x ast.Expr) string {
	switch e := x.(type) {
	case *ast.FieldExpr:
		return holePath(in, e.X) + "." + in.Str(e.Name.Name)
	case *ast.Ident:
		return in.Str(e.Name)
	}
	return ""
}

// holeRecord gives a call without a written record the one its holes make.
func (u *unit) holeRecord(hc *holeCall, in *infer, p types.TypeID) {
	fs := u.holeArgs(hc)
	t := types.Poison
	if !hc.failed {
		t = u.tab.Record(fs)
	}
	w := in.at(p)
	if ty := u.tab.Get(w); ty.Kind == types.KInfer {
		in.set(int(ty.Index), types.TypeArg(t))
	} else if !in.unify(w, t) {
		// An argument before the format fixed the record's type.
		u.mismatch(hc.lit.Span(), w, t)
		in.fmtFailed = true
	}
}

// settleHoles runs after call e of result type t: strings with holes that it
// did not format are text, unless an error may have hidden that it does.
func (u *unit) settleHoles(e *ast.CallExpr, t types.TypeID, diags int) {
	for _, a := range e.Args {
		if a == nil {
			continue
		}
		if lit, ok := a.Value.(*ast.BasicLit); ok && resolve.HasHoles(lit) && t != types.Poison && len(u.b.Diags) == diags {
			u.setHoles(resolve.HoleUse{Item: u.it.ID, Lit: lit.ID()}, holesPlain)
		}
	}
}

// heldUnused reports the locals of the unit that only strings name, none of
// them the format of a call.
func (u *unit) heldUnused() {
	ii := u.m.byItem[u.it.ID]
	if ii == nil {
		return
	}
	for _, held := range ii.HeldUnused {
		if u.b.plainHoles(held.Holes) {
			u.b.Diags = append(u.b.Diags, held.Diag)
		}
	}
}

func (b *Body) plainHoles(uses []resolve.HoleUse) bool {
	return !slices.ContainsFunc(uses, func(h resolve.HoleUse) bool { return b.holes[h] != holesPlain })
}

// PlainHoles reports whether the unit was checked and found that every
// literal of uses it holds is text, in no call that formats.
func (b *Body) PlainHoles(uses []resolve.HoleUse) bool {
	return !slices.ContainsFunc(uses, func(h resolve.HoleUse) bool { return h.Item == b.Item && b.holes[h] != holesPlain })
}

// needCapture notes that a use counts of a capture resolve found.
func (u *unit) needCapture(name source.Symbol) {
	if ii := u.m.byItem[u.it.ID]; ii != nil {
		for i, c := range ii.Captures {
			if c.Name == name && i < len(u.capNeeded) {
				u.capNeeded[i] = true
			}
		}
	}
}

// capLocal is the local of capture i of the literal's ItemInfo; false when
// the literal does not capture it (a Soft one no committed hole reads).
func (u *unit) capLocal(i uint32) (LocalID, bool) {
	if int(i) >= len(u.capIndex) || u.capIndex[i] < 0 {
		return 0, false
	}
	return u.capBase + LocalID(u.capIndex[i]), true
}

// captureUnit types fn literal it, whose captures ii are in part Soft, and
// returns its unit and the captures it has: the hard ones and those a
// committed hole reads. nil stands for a source with no type.
func (u *unit) captureUnit(e *ast.FnLit, it *types.Item, ii *resolve.ItemInfo) (*unit, []resolve.Capture, *source.InternalError) {
	want := make([]bool, len(ii.Captures))
	origins := make([]captureOrigin, len(ii.Captures))
	for i, c := range ii.Captures {
		if c.Of.Kind == resolve.RefCapture {
			if _, ok := u.capLocal(c.Of.A); !ok {
				continue // the enclosing literal found it is not needed
			}
		}
		want[i] = true
		origins[i], _ = u.captureSource(c.Of, e)
		if origins[i].typ != types.Poison && origins[i].typ != types.NoType {
			origins[i].typ = u.nt(origins[i].typ)
		} else {
			origins[i].typ = types.Poison
		}
	}
	for {
		u.m.resetLiterals(it.ID)
		lu := u.m.newUnitWithCaptures(it, ii, want, origins)
		lu.x.rec.signature(it.Key)
		if ie := source.Guard(it.Key.String(), it.Span, lu.run); ie != nil {
			return lu, lu.caps, ie
		}
		for i, c := range ii.Captures {
			lu.capNeeded[i] = want[i] && (!c.Soft || lu.capNeeded[i])
		}
		if slices.Equal(want, lu.capNeeded) {
			return lu, lu.caps, nil
		}
		want = lu.capNeeded
	}
}

// resetLiterals forgets what an earlier typing of the literal lit found of
// the capturing literals inside it. Nothing waits on them yet: the outermost
// unit closes the records when it ends.
func (m *Module) resetLiterals(lit types.ItemID) {
	ii := m.byItem[lit]
	if ii == nil {
		return
	}
	for _, in := range ii.Literals {
		li := m.byItem[in]
		if li == nil || len(li.Captures) == 0 {
			continue
		}
		r := m.captureRecOf(in)
		if r.closed() {
			continue
		}
		r.set, r.ok, r.types, r.modes, r.envRef = false, false, nil, nil, types.NoType
		r.caps, r.body, r.ice, r.diag, r.reads = nil, nil, nil, nil, types.ReadSet{}
		m.resetLiterals(in)
	}
}

// adoptHoles takes over what a literal typed inside the unit found: the
// states of its strings, and the captures it needs from this one.
func (u *unit) adoptHoles(b *Body, caps []resolve.Capture) {
	if b != nil {
		for h, s := range b.holes {
			u.setHoles(h, s)
		}
	}
	for _, c := range caps {
		if c.Of.Kind == resolve.RefCapture && types.ItemID(c.Of.B) == u.it.ID && int(c.Of.A) < len(u.capNeeded) {
			u.capNeeded[c.Of.A] = true
		}
	}
}
