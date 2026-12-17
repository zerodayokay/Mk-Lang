// Why: `for name, value in fields(&x)` runs its body once per field, each
// time with a different value type, so check must type the body per field
// or once over a hidden type parameter, and must bound the cost.
//
// What: fieldsLoop, visibleFields, fieldsGeneric (the generic form over a
// hidden type parameter bounded by Fields[B]), fieldsConcrete (the unroll
// into one Copy per field), the scratch tables window, scratch, scratchAt
// and reset, local, and fieldsNodeCap (the unroll cap, E0708).
//
// How: a concrete loop over a C import's struct with a function pointer
// field reads that field outside unsafe (E1101, cFnFields). A concrete
// loop is checked once per field into scratch tables for
// its nesting depth, and only the loop's own node range is copied out, so a
// copy costs the loop's size, not the unit's. Diagnostics of different
// copies at one node and code are reported once, with fact field.

package check

import (
	"slices"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/types"
)

// fieldsNodeCap is the most nodes a unit may check across its unrolled
// fields-loop copies (1,048,576, chosen, not measured). A
// test lowers it.
var fieldsNodeCap = 1 << 20

// fieldsLoop checks one fields loop (`fields(&x)`, `fields(mut x)`, or lockstep
// `fields(&a, &b)` / mixed `&`/`mut` combinations). It never diverges.
func (u *unit) fieldsLoop(s *ast.ForStmt, h *ast.InHead, src *ast.FieldsSource) {
	args := src.AllArgs()
	xts := make([]types.TypeID, len(args))
	muts := make([]bool, len(args))
	allOK := true
	for i, arg := range args {
		xt, mut, ok := u.fieldsArg(arg)
		xts[i], muts[i] = xt, mut
		if !ok {
			allOK = false
		}
	}
	if !allOK || len(args) == 0 {
		return
	}
	vals := h.AllValues()
	if len(vals) != len(args) {
		return
	}
	xt := xts[0]
	for i := 1; i < len(xts); i++ {
		if xts[i] == types.Poison || xt == types.Poison {
			return
		}
		if xts[i] != xt {
			u.err(diag.E0301, args[i].Span(), "lockstep fields arguments must have the same type: expected `"+u.str(xt)+"`, found `"+u.str(xts[i])+"`").
				Text("reason", "fields-of").Text("expected", u.str(xt)).Text("found", u.str(xts[i]))
			return
		}
	}
	inner := fieldsArgInner(args[0])
	switch ty := u.tab.Get(xt); ty.Kind {
	case types.KPoison:
		return
	case types.KParam:
		u.fieldsGeneric(s, h, xt, muts)
	case types.KRecord, types.KNamed:
		names, ftypes, indices, ok := u.visibleFields(xt)
		if !ok {
			u.err(diag.E0301, inner.Span(), "a fields loop is over a struct or a record, found `"+u.str(xt)+"`").Text("reason", "fields-of").Text("found", u.str(xt))
			return
		}
		u.cFnFields(inner.Span(), xt, ftypes) // E1101
		u.fieldsConcrete(s, h, names, ftypes, indices, muts)
	default:
		u.err(diag.E0301, inner.Span(), "a fields loop is over a struct or a record, found `"+u.str(xt)+"`").Text("reason", "fields-of").Text("found", u.str(xt))
	}
}

func fieldsArgInner(arg ast.Expr) ast.Expr {
	if un, ok := arg.(*ast.UnaryExpr); ok && (un.Op == ast.TokAmp || un.Op == ast.TokMut) {
		return un.X
	}
	return arg
}

func (u *unit) fieldsArg(arg ast.Expr) (types.TypeID, bool, bool) {
	un, ok := arg.(*ast.UnaryExpr)
	if !ok || (un.Op != ast.TokAmp && un.Op != ast.TokMut) {
		u.err(diag.E0301, arg.Span(), "a fields loop takes `&x` or `mut x`").Text("reason", "fields-of")
		u.expr(arg, types.NoType)
		return types.Poison, false, false
	}
	mut := un.Op == ast.TokMut
	x := un.X
	xt := u.expr(x, types.NoType)
	if mut {
		u.externVarWrite(x, "borrow")
		u.constMutation(x, "borrowed mut")
		u.packedBorrow(un, "mut")
	}
	n := 0
	for k := u.tab.Kind(xt); k == types.KRef || k == types.KMut; k = u.tab.Kind(xt) {
		xt, n = u.tab.Get(xt).Elem, n+1
	}
	if n > 0 {
		*u.b.adjust(x.ID()) = Adjust{Kind: AdjDeref, Deref: uint8(n)}
	}
	// `&x` / `mut x` is typed as the reference it is, to x's value after the derefs:
	// lower reads that type when x is not a place (`fields(&Make())`), and
	// a Poison there with no diagnostic was its ICE (FuzzNoSilentPoison
	// 9c2443104f774598).
	if xt == types.Poison {
		u.setType(arg, types.Poison)
		return types.Poison, mut, false
	}
	u.setType(arg, u.fieldValRef(xt, mut))
	return u.nt(xt), mut, true
}

func (u *unit) fieldValRef(elem types.TypeID, mut bool) types.TypeID {
	if mut {
		return u.tab.Mut(elem)
	}
	return u.tab.Ref(elem)
}

// visibleFields are the fields a fields loop sees: every field of a
// record (sorted order); all fields of a struct of this module outside a
// generic body, subject to sealing; its exported fields otherwise.
func (u *unit) visibleFields(t types.TypeID) ([]string, []types.TypeID, []uint32, bool) {
	ty := u.tab.Get(t)
	var names []string
	var ts []types.TypeID
	var indices []uint32
	switch ty.Kind {
	case types.KRecord:
		for i, f := range ty.Fields {
			names = append(names, u.c.cfg.Interner.Str(f.Name))
			ts = append(ts, f.Type)
			indices = append(indices, uint32(i))
		}
		return names, ts, indices, true
	case types.KNamed:
		it := u.c.cfg.Items.Get(ty.Item)
		sd, ok := u.c.declOfItem(it).(*types.StructDecl)
		if !ok {
			return nil, nil, nil, false
		}
		all := it.Module == u.m.ID && len(u.x.gens) == 0
		from := u.accessFrom()
		for i, f := range sd.Fields {
			if (all || f.Exported) && u.c.canSeeField(from, it, f) != accessSealed {
				names = append(names, u.c.cfg.Interner.Str(f.Name))
				ts = append(ts, u.c.subst(f.Type, ty.Args, types.NoType))
				indices = append(indices, uint32(i))
			}
		}
		u.x.rec.fields(it.Key, all)
		return names, ts, indices, true
	}
	return nil, nil, nil, false
}

// fieldsGeneric is the generic form: x: &A or mut A with A: Fields[B]. The
// body is checked once with name: str and each value: &F or mut F, F a hidden
// generic of the unit (Table.Param(len(Sig.Generics)+k)) bounded by B alone.
func (u *unit) fieldsGeneric(s *ast.ForStmt, h *ast.InHead, a types.TypeID, muts []bool) {
	pi := u.tab.Get(a).Index
	var inner []types.Bound
	found := false
	if int(pi) < len(u.env.gen) {
		for _, b := range u.env.gen[pi].Bounds {
			if b.Kind == types.BoundFields {
				found = true
				if b.Inner != types.BoundInterface || b.Item != types.NoItem {
					inner = append(inner, types.Bound{Kind: b.Inner, Item: b.Item, Args: b.Args})
				}
			}
		}
	}
	if !found {
		if int32(pi)+1 != u.fmtA {
			u.needsBound(s.Span(), a, "a fields loop (bound Fields[B])")
			return
		}
		// One E0705, then the body as under the declared bound, so
		// nothing in it cascades.
		u.argsMisuse(s.Span(), "fields loop over the record")
		inner = append(inner, types.Bound{Kind: types.BoundInterface, Item: u.c.known.Format})
	}
	k := len(u.b.Hidden)
	base := 0
	if u.sig != nil {
		base = len(u.sig.Generics)
	}
	// A head with one name is the parser's E0101 ("a fields loop names the
	// field and its value"); check still walks the recovered tree, so the
	// hidden generic takes the loop's span then (FuzzCheck f1ab159c3ca01cb5).
	hp := types.GenericParam{Bounds: inner, Span: s.Span()}
	if h.Value != nil {
		hp.Name, hp.Span = h.Value.Name, h.Value.Span()
	}
	u.b.Hidden = append(u.b.Hidden, hp)
	gens := append(append([]types.GenericParam(nil), u.env.gen...), make([]types.GenericParam, base+k+1-len(u.env.gen))...)
	gens[base+k] = hp
	u.env.gen = gens
	u.env.narrow = append(u.env.narrow, make([]types.TypeID, len(gens)-len(u.env.narrow))...)
	u.x.gens = gens
	f := u.tab.Param(uint32(base + k))
	u.bindName(h.Key, types.Str)
	for i, v := range h.AllValues() {
		rt := u.fieldValRef(f, muts[i])
		u.bindName(v, rt)
		if v != nil {
			// A blank value declares no local; its node's type still tells
			// lower this is the generic form over hidden generic f (with none,
			// lower unrolled zero copies and mono saw a hidden generic with no
			// fields loop: an ICE for every `for k, _ in fields(&x)`).
			u.setType(v, rt)
		}
	}
	u.loops = append(u.loops, loopCtx{node: s.ID()})
	u.block(s.Body)
	u.loops = u.loops[:len(u.loops)-1]
}

// fieldsConcrete unrolls the loop: for field k the head and body are checked
// with name a const str and value: &F_k, into Copy{Loop, Field: k} over the
// node range from the loop head to the end of its body; the main tables keep
// NoType there. Each copy's bindings are fresh locals, appended in the
// order resolve declared them (Body.Locals is in declaration order, never in
// map order). Diagnostics of different copies at one node and code
// are reported once, from the first copy, with fact field.
//
// Each copy is checked into the unit's scratch tables for its nesting depth,
// allocated once per unit and depth, and only the loop's own node range is
// copied out, so a copy costs the loop's size, not the unit's.
func (u *unit) fieldsConcrete(s *ast.ForStmt, h *ast.InHead, names []string, ftypes []types.TypeID, indices []uint32, muts []bool) {
	lo, _ := nodeRange(h)
	_, hi := nodeRange(s.Body)
	size := int(hi-lo) + 1
	if u.unrolled+size*len(names) > fieldsNodeCap {
		u.err(diag.E0708, s.Span(), "this fields loop would unroll past the per-unit limit").
			Text("reason", "fields-unroll").Int("limit", int64(fieldsNodeCap))
		return
	}
	u.unrolled += size * len(names)
	saved := struct {
		types     []types.TypeID
		uses      []Use
		adjust    []Adjust
		consts    []types.ConstID
		bind      []LocalID
		diverges  Bits
		reborrows []ReborrowKind
		diags     []*diag.Diagnostic
		win       window
		parent    int32
	}{u.b.Types, u.b.Uses, u.b.Adjust, u.b.Consts, u.b.Bind, u.b.Diverges, u.b.Reborrows, u.b.Diags, u.b.win, u.copyAt}
	type seenKey struct {
		code  diag.Code
		start uint32
	}
	seen := map[seenKey]bool{}
	for i := range saved.diags {
		d := saved.diags[i]
		seen[seenKey{d.Code, d.At.Start}] = true
	}
	// The locals declared inside the loop, in resolve's (declaration) order,
	// with the entries of remap and declLocal they replace in a copy.
	type declared struct {
		rid, oldRemap, oldDecl LocalID
		node                   ast.NodeID
		hadRemap               bool
	}
	var decls []declared
	if u.rb != nil {
		for i := 1; i < len(u.rb.Locals) && i < len(u.b.Locals); i++ {
			if d := u.rb.Locals[i].Decl; d != ast.NoNode && d >= lo && d <= hi {
				r, had := u.remap[LocalID(i)]
				decls = append(decls, declared{rid: LocalID(i), node: d, oldRemap: r, hadRemap: had, oldDecl: u.declLocal[d]})
			}
		}
	}
	nilRemap := u.remap == nil
	if nilRemap && len(decls) > 0 {
		u.remap = map[LocalID]LocalID{}
	}
	sc := u.scratchAt(len(u.b.Types))
	u.copyDepth++
	from, to := int(lo-u.b.Base), int(hi-u.b.Base)+1
	var out []*diag.Diagnostic
	for k := range names {
		u.b.Types, u.b.Uses, u.b.Adjust, u.b.Consts = sc.types, sc.uses, sc.adjust, sc.consts
		u.b.Bind, u.b.Diverges, u.b.Reborrows, u.b.Diags = sc.bind, sc.diverges, sc.reborrows, nil
		u.b.win = window{lo: from, hi: to}
		for _, d := range decls {
			src := u.b.Locals[d.rid]
			fresh := LocalID(len(u.b.Locals))
			u.b.Locals = append(u.b.Locals, Local{Name: src.Name, Type: types.NoType, Var: src.Var, Node: src.Node})
			u.remap[d.rid] = fresh
			u.declLocal[d.node] = fresh
		}
		idx := int32(len(u.b.Unrolled))
		u.b.Unrolled = append(u.b.Unrolled, Copy{Loop: s.ID(), Field: indices[k], Parent: saved.parent, Base: lo})
		u.copyAt = idx
		u.bindName(h.Key, types.Str)
		if h.Key != nil {
			u.b.setConst(h.Key.ID(), u.c.strConst([]byte(names[k])))
		}
		for i, v := range h.AllValues() {
			u.bindName(v, u.fieldValRef(ftypes[k], muts[i]))
		}
		u.loops = append(u.loops, loopCtx{node: s.ID()})
		u.block(s.Body)
		u.loops = u.loops[:len(u.loops)-1]
		// Tables a copy allocated on first use stay in the scratch.
		sc.uses, sc.adjust, sc.consts, sc.reborrows = u.b.Uses, u.b.Adjust, u.b.Consts, u.b.Reborrows
		c := &u.b.Unrolled[idx]
		c.Types = slices.Clone(sc.types[from:to])
		c.Bind = slices.Clone(sc.bind[from:to])
		if sc.uses != nil {
			c.Uses = slices.Clone(sc.uses[from:to])
		}
		if sc.adjust != nil {
			c.Adjust = slices.Clone(sc.adjust[from:to])
		}
		if sc.consts != nil {
			c.Consts = slices.Clone(sc.consts[from:to])
		}
		if sc.reborrows != nil {
			c.Reborrows = slices.Clone(sc.reborrows[from:to])
		}
		c.Diverges = newBits(to - from)
		for id := lo; id <= hi; id++ {
			if sc.diverges.Has(id, u.b.Base) {
				c.Diverges.set(id, lo)
			}
		}
		sc.reset(from, to, u.b.win.out)
		for _, d := range u.b.Diags {
			key := seenKey{d.Code, d.At.Start}
			if seen[key] {
				continue
			}
			seen[key] = true
			out = append(out, d.Text("field", names[k]))
		}
	}
	u.copyDepth--
	for _, d := range decls {
		if d.hadRemap {
			u.remap[d.rid] = d.oldRemap
		} else {
			delete(u.remap, d.rid)
		}
		if d.oldDecl != 0 {
			u.declLocal[d.node] = d.oldDecl
		} else {
			delete(u.declLocal, d.node)
		}
	}
	if nilRemap {
		u.remap = nil
	}
	u.b.Types, u.b.Uses, u.b.Adjust, u.b.Consts = saved.types, saved.uses, saved.adjust, saved.consts
	u.b.Bind, u.b.Diverges, u.b.Reborrows, u.b.win = saved.bind, saved.diverges, saved.reborrows, saved.win
	u.b.Diags = append(saved.diags, out...)
	u.copyAt = saved.parent
}

// window is the slot range [lo, hi) of the fields-loop copy being checked
// into scratch tables (hi == 0 outside one); out lists the slots outside it
// that the copy touched, which are cleared after it.
type window struct {
	lo, hi int
	out    []int
}

// scratch is one nesting depth's tables for checking fields-loop copies,
// sized to the unit and all zero between copies.
type scratch struct {
	types     []types.TypeID
	uses      []Use
	adjust    []Adjust
	consts    []types.ConstID
	bind      []LocalID
	diverges  Bits
	reborrows []ReborrowKind
}

// scratchAt is the scratch of the current copy depth over n slots.
func (u *unit) scratchAt(n int) *scratch {
	for len(u.scratch) <= u.copyDepth {
		u.scratch = append(u.scratch, nil)
	}
	sc := u.scratch[u.copyDepth]
	if sc == nil {
		sc = &scratch{types: make([]types.TypeID, n), bind: make([]LocalID, n), diverges: newBits(n)}
		u.scratch[u.copyDepth] = sc
	}
	return sc
}

// reset zeroes the slots [from, to) and every slot in extra.
func (sc *scratch) reset(from, to int, extra []int) {
	clear(sc.types[from:to])
	clear(sc.bind[from:to])
	if sc.uses != nil {
		clear(sc.uses[from:to])
	}
	if sc.adjust != nil {
		clear(sc.adjust[from:to])
	}
	if sc.consts != nil {
		clear(sc.consts[from:to])
	}
	if sc.reborrows != nil {
		clear(sc.reborrows[from:to])
	}
	for i := from; i < to; i++ {
		sc.diverges.unset(i)
	}
	for _, i := range extra {
		sc.types[i], sc.bind[i] = types.NoType, 0
		if sc.uses != nil {
			sc.uses[i] = Use{}
		}
		if sc.adjust != nil {
			sc.adjust[i] = Adjust{}
		}
		if sc.consts != nil {
			sc.consts[i] = types.NoConst
		}
		if sc.reborrows != nil {
			sc.reborrows[i] = ReborrowNone
		}
		sc.diverges.unset(i)
	}
}

// local maps a resolve local to this unit's local: itself, or inside a
// fields-loop copy its fresh copy.
func (u *unit) local(id LocalID) LocalID {
	if r, ok := u.remap[id]; ok {
		return r
	}
	return id
}
