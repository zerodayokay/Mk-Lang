// Why: inside a body, every statement and pattern introduces or uses names,
// and each needs its own scoping rule before check can type it.
//
// What: the walker's statement and pattern methods: block, stmt, ifStmt,
// cond, forStmt, labelUse, recordPat, pattern, patFields, declarePattern,
// namePattern and patternCase (and PatternMiss, which tells its E0207 from
// others).
//
// How: one switch per statement kind. A declaration resolves its initializer
// before it declares its names, so x := x + 1 reads an outer x. A bare name
// in a pattern is an error test, a value test (a const, true, false), E0101
// or a fresh binding, decided by what it names; in an alternative it never
// binds. Every binding is snake_case: in a pattern that can fail, a name that
// is not is E0207 with no recase, so a name in a const's place that is no
// const never quietly matches every value; a destructure's, a loop head's
// included, takes a local's recase.

package resolve

import (
	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/source"
	"mk/internal/types"
)

// block walks a block in a scope of its own.
func (w *walker) block(b *ast.Block) {
	if b == nil {
		return
	}
	mark := w.mark()
	for _, s := range b.Stmts {
		w.stmt(s)
	}
	w.release(mark)
}

// stmt walks one statement. A declaration resolves its initializer before it
// declares its names, so x := x + 1 reads an outer x.
func (w *walker) stmt(s ast.Stmt) {
	switch s := s.(type) {
	case *ast.BindStmt:
		w.typ(s.Type)
		w.expr(s.Value)
		w.declare(s.Name, LocalBind, s.Var, s)
	case *ast.DestructureStmt:
		w.expr(s.Value)
		w.recordPat(s.Pat, LocalDestr, s.Var, s)
	case *ast.DiscardStmt:
		w.expr(s.Value)
	case *ast.AssignStmt:
		w.expr(s.Target)
		w.expr(s.Value)
	case *ast.IfStmt:
		w.ifStmt(s)
	case *ast.ForStmt:
		w.forStmt(s)
	case *ast.MatchStmt:
		for _, scr := range s.AllScrutinees() {
			w.expr(scr)
		}
		for _, arm := range s.Arms {
			if arm == nil {
				continue
			}
			mark := w.mark()
			for _, pat := range arm.AllPats() {
				w.pattern(pat, false)
			}
			w.expr(arm.Guard)
			w.block(arm.Body)
			w.release(mark)
		}
	case *ast.ReturnStmt:
		w.expr(s.Value)
	case *ast.FailStmt:
		w.expr(s.Value)
	case *ast.BecomeStmt:
		w.expr(s.Call) // its callee and arguments resolve as a call's
	case *ast.BreakStmt:
		w.labelUse(s.Label)
	case *ast.ContinueStmt:
		w.labelUse(s.Label)
	case *ast.DeferStmt:
		if s.Body != nil {
			w.block(s.Body)
		} else {
			mark := w.mark()
			w.expr(s.X)
			w.release(mark)
		}
	case *ast.ScopeStmt:
		w.expr(s.Value)
		mark := w.mark()
		w.declare(s.Name, LocalScope, false, s)
		w.block(s.Body)
		w.release(mark)
	case *ast.Block:
		w.block(s)
	case *ast.UnsafeStmt:
		w.block(s.Body)
	case *ast.AsmStmt:
		// A sym operand's path resolves as a value path; an in value, an out
		// place and a const operand as expressions.
		for _, op := range s.Operands {
			switch {
			case op.Sym != nil:
				w.path(op.Sym, posValue)
			case op.Value != nil:
				w.expr(op.Value)
			}
		}
	case *ast.ExprStmt:
		w.expr(s.X)
	case *ast.BadStmt:
	}
}

// ifStmt walks an if chain.
func (w *walker) ifStmt(s *ast.IfStmt) {
	mark := w.mark()
	w.cond(s.Cond, LocalPattern)
	w.block(s.Then)
	w.release(mark)
	switch e := s.Else.(type) {
	case *ast.IfStmt:
		w.ifStmt(e)
	case *ast.Block:
		w.block(e)
	}
}

// cond walks an if or for condition; a binding is declared in the caller's
// scope around the block, where the later parts of a comma list see it too.
func (w *walker) cond(c ast.Node, kind LocalKind) {
	switch c := c.(type) {
	case nil:
	case *ast.CondList:
		for _, p := range c.Parts {
			w.cond(p, kind)
		}
	case *ast.BindCond:
		w.expr(c.Value)
		if c.Name != nil {
			w.declare(c.Name, kind, c.Var, nil)
		} else if c.Pat != nil {
			w.recordPat(c.Pat, kind, c.Var, nil)
		}
	case *ast.IsCond:
		w.isSubject(c.Name)
		w.typ(c.Type)
	case ast.Expr:
		w.condPart(c, kind != LocalLoop)
	}
}

// isSubject binds the T of `if T is X` to a type parameter. A const
// parameter is a value, never tested with `is`: E0201, as a name that is no
// parameter.
func (w *walker) isSubject(id *ast.Ident) {
	if id == nil {
		return
	}
	spell := w.m.str(id.Name)
	msg := "`" + spell + "` is not a type parameter"
	value := false
	if h, ok := w.find(id.Name); ok && h.ref.Kind == RefItem {
		value = w.m.s.cfg.Items.Get(types.ItemID(h.ref.A)).Kind == types.KindConst
	}
	for i := len(w.tparams) - 1; i >= 0; i-- {
		g := w.tparams[i]
		if g.sym != id.Name {
			continue
		}
		if !g.konst {
			w.setRef(id.ID(), Ref{Kind: RefTypeParam, Segs: 1, A: uint32(g.idx), B: uint32(g.item)})
			return
		}
		msg = "`" + spell + "` is a const parameter, not a type parameter; `is` tests a type"
		value = true
		break
	}
	d := diag.New(diag.E0201, id.Span(), msg).Text("name", spell).Text("expected", "type parameter")
	if value {
		d.Alt("to test the value of `" + spell + "`, put the test in parentheses: `if (" + spell + " is …) { }`")
	}
	w.report(d, id.Name)
	w.setRef(id.ID(), poisonRef)
}

// forStmt walks a loop: its label, its head, then its body. The head runs
// before the loop starts, so the loop's own label is in scope in the body
// only: a break or continue in the head that names it is E0201.
func (w *walker) forStmt(s *ast.ForStmt) {
	labels := len(w.labels)
	if s.Label != nil {
		name := w.m.str(s.Label.Name)
		if !IsSnake(name) {
			w.t.diags = append(w.t.diags, naming(s.Label.Span(), name, ToSnake(name), "snake_case"))
		}
		base := w.bodies[len(w.bodies)-1].labelBase
		for i := len(w.labels) - 1; i >= base; i-- {
			if Fold(w.m.str(w.labels[i].sym)) == Fold(name) {
				w.t.diags = append(w.t.diags, dup(s.Label.Span(), w.labels[i].at, name, "label"))
				break
			}
		}
		w.setRef(s.Label.ID(), Ref{Kind: RefLabel, Segs: 1, A: uint32(s.ID())})
	}
	mark := w.mark()
	fieldsLoop := false
	switch h := s.Head.(type) {
	case *ast.InHead:
		switch src := h.Source.(type) {
		case *ast.RangeSource:
			w.expr(src.Lo)
			w.expr(src.Hi)
		case *ast.RefSource:
			w.expr(src.X)
		case *ast.FieldsSource:
			for _, arg := range src.AllArgs() {
				w.expr(arg)
			}
			// A literal in this loop's body cannot capture what the
			// loop head or body declares (FieldsLoop).
			w.fieldsLoops = append(w.fieldsLoops, fieldsFrame{locals: len(w.locals), body: len(w.bodies) - 1})
			fieldsLoop = true
		}
		if h.Key != nil {
			w.declare(h.Key, LocalLoop, false, nil)
		}
		for _, v := range h.AllValues() {
			w.declare(v, LocalLoop, false, nil)
		}
		if h.Pat != nil {
			// Each name a destructured loop variable binds is a loop
			// local of the body's scope, as Key and Value are.
			w.recordPat(h.Pat, LocalLoop, false, nil)
		}
	default:
		w.cond(s.Head, LocalLoop)
	}
	if s.Label != nil {
		w.labels = append(w.labels, label{sym: s.Label.Name, node: s.ID(), body: len(w.bodies) - 1, at: s.Label.Span()})
	}
	w.block(s.Body)
	if fieldsLoop {
		w.fieldsLoops = w.fieldsLoops[:len(w.fieldsLoops)-1]
	}
	w.release(mark)
	w.labels = w.labels[:labels]
}

// labelUse binds a break or continue label; labels do not cross
// a fn literal.
func (w *walker) labelUse(id *ast.Ident) {
	if id == nil {
		return
	}
	base := w.bodies[len(w.bodies)-1].labelBase
	for i := len(w.labels) - 1; i >= base; i-- {
		if w.labels[i].sym == id.Name {
			w.setRef(id.ID(), Ref{Kind: RefLabel, Segs: 1, A: uint32(w.labels[i].node)})
			return
		}
	}
	spell := w.m.str(id.Name)
	d := diag.New(diag.E0201, id.Span(), "no enclosing loop is labeled `"+spell+"`").Text("name", spell).Text("expected", "label")
	w.report(d, id.Name)
	w.setRef(id.ID(), poisonRef)
}

// recordPat walks a destructuring pattern: its path in type position, then
// its fields (a field with no pattern declares a local of kind).
func (w *walker) recordPat(p *ast.RecordPat, kind LocalKind, isVar bool, s ast.Stmt) {
	if p == nil {
		return
	}
	if p.Path != nil {
		w.path(p.Path, posType, p.ID())
	}
	for _, f := range p.Fields {
		if f == nil {
			continue
		}
		if f.Pat == nil {
			w.declare(f.Name, kind, isVar, s)
		} else {
			// A labeled field's sub-pattern binds, and `var` sets Var on
			// every binding of the destructure, nested ones included.
			outer := w.destr
			w.destr = &destrCtx{isVar: isVar, stmt: s, kind: kind}
			w.pattern(f.Pat, false)
			w.destr = outer
		}
	}
}

// destrCtx is the destructure whose sub-patterns are being walked: a
// statement's, whose bindings are LocalDestr and carry its `var`, or a loop
// head's, whose bindings are LocalLoop.
type destrCtx struct {
	isVar bool
	stmt  ast.Stmt
	kind  LocalKind
}

type altBind struct {
	sym  source.Symbol
	fold string
	name string
	id   *ast.Ident
	lid  LocalID
}

type altState struct {
	shared  map[source.Symbol]LocalID
	sharedI map[source.Symbol]altBind
	cur     []altBind
	inCur   map[source.Symbol]bool
}

// declarePattern declares a binding of a pattern: LocalPattern in a match,
// the destructure's kind inside a destructure statement or a loop head. A
// destructure cannot fail, so its bindings take a local's case rule; a
// refutable pattern's name is namePattern's to judge (patternCase), and a
// field written alone is check's (E0309). Inside an AltPattern, subsequent
// alternatives reuse the shared local slot created by the first alternative
// that bound the same symbol.
func (w *walker) declarePattern(id *ast.Ident) {
	if w.alt != nil && id != nil && declarable(id.Name) && len(w.bodies) > 0 {
		if !w.alt.inCur[id.Name] {
			if lid, ok := w.alt.shared[id.Name]; ok {
				name := w.m.str(id.Name)
				w.locals = append(w.locals, scoped{
					sym:   id.Name,
					fold:  Fold(name),
					local: lid,
					body:  len(w.bodies) - 1,
					at:    id.Span(),
				})
				w.setRef(id.ID(), w.localRef(lid))
				b := altBind{sym: id.Name, fold: Fold(name), name: name, id: id, lid: lid}
				w.alt.inCur[id.Name] = true
				w.alt.cur = append(w.alt.cur, b)
				return
			}
		}
	}
	var lid LocalID
	if w.destr != nil {
		lid = w.declareLocal(id, w.destr.kind, w.destr.isVar, w.destr.stmt, false)
	} else {
		lid = w.declareLocal(id, LocalPattern, false, nil, true)
	}
	if w.alt != nil && id != nil && declarable(id.Name) && len(w.bodies) > 0 && !w.alt.inCur[id.Name] {
		name := w.m.str(id.Name)
		b := altBind{sym: id.Name, fold: Fold(name), name: name, id: id, lid: lid}
		w.alt.inCur[id.Name] = true
		w.alt.cur = append(w.alt.cur, b)
		if _, ok := w.alt.shared[id.Name]; !ok {
			w.alt.shared[id.Name] = lid
			w.alt.sharedI[id.Name] = b
		}
	}
}

// altPattern walks the alternatives of an AltPattern in independent copies of
// the enclosing local scope, unifies same-named bindings onto shared arm
// locals, and reports E0101 on any alternative missing a binding bound by
// another alternative.
func (w *walker) altPattern(ap *ast.AltPattern) {
	if len(ap.Alts) == 0 {
		return
	}
	prevAlt := w.alt
	base := len(w.locals)
	st := &altState{
		shared:  make(map[source.Symbol]LocalID),
		sharedI: make(map[source.Symbol]altBind),
	}
	if prevAlt != nil {
		for sym, b := range prevAlt.sharedI {
			if !prevAlt.inCur[sym] {
				st.shared[sym] = b.lid
				st.sharedI[sym] = b
			}
		}
	}
	perAlt := make([][]altBind, len(ap.Alts))
	for i, a := range ap.Alts {
		w.locals = w.locals[:base]
		st.cur = nil
		st.inCur = make(map[source.Symbol]bool)
		w.alt = st
		w.pattern(a, true)
		w.alt = prevAlt
		perAlt[i] = st.cur
	}
	w.locals = w.locals[:base]

	var all []altBind
	seen := make(map[source.Symbol]bool)
	for _, list := range perAlt {
		for _, b := range list {
			if !seen[b.sym] {
				seen[b.sym] = true
				all = append(all, b)
			}
		}
	}
	if len(all) > 0 && len(ap.Alts) > 1 {
		present := make([]map[source.Symbol]bool, len(perAlt))
		for i, list := range perAlt {
			m := make(map[source.Symbol]bool, len(list))
			for _, b := range list {
				m[b.sym] = true
			}
			present[i] = m
		}
		for i, m := range present {
			for _, b := range all {
				if !m[b.sym] {
					d := diag.New(diag.E0101, ap.Alts[i].Span(), "alternative does not bind `"+b.name+"`").
						In(diag.PhaseNames).Text("binding", b.name)
					w.t.diags = append(w.t.diags, d)
					w.markUsed(w.localRef(b.lid))
				}
			}
		}
	}
	for _, b := range all {
		w.locals = append(w.locals, scoped{
			sym:   b.sym,
			fold:  b.fold,
			local: b.lid,
			body:  len(w.bodies) - 1,
			at:    b.id.Span(),
		})
		if prevAlt != nil && !prevAlt.inCur[b.sym] {
			prevAlt.inCur[b.sym] = true
			prevAlt.cur = append(prevAlt.cur, b)
			if _, ok := prevAlt.shared[b.sym]; !ok {
				prevAlt.shared[b.sym] = b.lid
				prevAlt.sharedI[b.sym] = b
			}
		}
	}
}

// pattern walks a match pattern; inAlt marks an alternative directly under an
// AltPattern, where a non-snake bare name is looked up rather than bound.
func (w *walker) pattern(p ast.Pattern, inAlt bool) {
	switch p := p.(type) {
	case *ast.NamePattern:
		w.namePattern(p, inAlt)
	case *ast.PathPattern:
		w.path(p.Path, posPattern, p.ID())
		w.patFields(p.Fields)
	case *ast.VariantPattern:
		w.patFields(p.Fields)
	case *ast.AltPattern:
		w.altPattern(p)
	case *ast.SomePattern:
		w.pattern(p.Pat, inAlt)
	case *ast.OkPattern:
		w.pattern(p.Pat, inAlt)
	case *ast.ErrPattern:
		w.pattern(p.Pat, inAlt)
	}
}

// patFields walks the fields of a variant, error or record pattern.
func (w *walker) patFields(fs []*ast.PatField) {
	for _, f := range fs {
		if f == nil {
			continue
		}
		if f.Pat == nil {
			w.declarePattern(f.Name)
		} else {
			w.pattern(f.Pat, false)
		}
	}
}

// namePattern decides a bare name in a pattern: an error
// type is an error test, a const, true and false are value tests, a bare
// ok or err is E0101, anything else is a fresh binding.
func (w *walker) namePattern(p *ast.NamePattern, inAlt bool) {
	id := p.Name
	if id == nil {
		return
	}
	if id.Name == source.SymOk || id.Name == source.SymErr {
		spell := w.m.str(id.Name)
		d := diag.New(diag.E0101, id.Span(), "write `"+spell+"(_)`").In(diag.PhaseNames).Text("expected", "pattern")
		w.t.diags = append(w.t.diags, d)
		w.setRef(id.ID(), poisonRef)
		w.setRef(p.ID(), poisonRef)
		return
	}
	h, ok := w.find(id.Name)
	if ok && h.step != 1 {
		w.recordReads(id.Name, h, ok)
	} else if !ok {
		w.recordReads(id.Name, h, ok)
	}
	if ok {
		switch h.ref.Kind {
		case RefItem:
			it := w.m.s.cfg.Items.Get(types.ItemID(h.ref.A))
			switch it.Kind {
			case types.KindError, types.KindConst:
				w.setRef(id.ID(), h.ref)
				w.setRef(p.ID(), h.ref)
				return
			}
		case RefUniverse:
			if s := source.Symbol(h.ref.A); s == source.SymTrue || s == source.SymFalse {
				w.setRef(id.ID(), h.ref)
				w.setRef(p.ID(), h.ref)
				return
			}
		}
		if inAlt && !IsSnake(w.m.str(id.Name)) {
			r := h.ref
			if h.step == 1 {
				r = w.useLocal(id, h)
			}
			w.setRef(id.ID(), r)
			w.setRef(p.ID(), r)
			return
		}
	}
	if inAlt && !IsSnake(w.m.str(id.Name)) {
		r := w.miss(id, posPattern, p.ID())
		w.setRef(id.ID(), r)
		w.setRef(p.ID(), r)
		w.patchPending(r, []holder{{node: p.ID(), covers: 1}}, nil)
		return
	}
	if id.Name != source.SymUnderscore && !declarable(id.Name) {
		w.noPattern(id)
		w.setRef(id.ID(), poisonRef)
		w.setRef(p.ID(), poisonRef)
		return
	}
	shadows := len(w.t.diags)
	w.declarePattern(id)
	w.setRef(p.ID(), w.fs.fi.Refs[id.ID()])
	if w.destr == nil && len(w.t.diags) == shadows {
		w.patternCase(id, ok && h.step < 4)
	}
}

// noPattern is E0101 for a predeclared name that no pattern is: `some`
// without its payload, or a type. It can be no binding either, so the arm
// would take every value in silence.
func (w *walker) noPattern(id *ast.Ident) {
	name := w.m.str(id.Name)
	if id.Name == source.SymSome {
		d := diag.New(diag.E0101, id.Span(), "write `some(_)`").In(diag.PhaseNames).Text("expected", "pattern")
		if w.testName() == id {
			d.Message = "an optional is tested for a value with `.IsSome()`"
			x := w.test.X
			if u, ok := x.(*ast.UnaryExpr); ok && (u.Op == ast.TokAmp || u.Op == ast.TokMut) {
				x = u.X
			}
			d.Alt(w.text(x) + ".IsSome()")
		}
		w.t.diags = append(w.t.diags, d)
		return
	}
	d := diag.New(diag.E0101, id.Span(), "`"+name+"` is a predeclared name and no pattern").In(diag.PhaseNames).Text("expected", "pattern")
	if source.IsPrimitiveType(id.Name) {
		d.Message = "`" + name + "` is a type, and a pattern describes a value: a value's type is known where it is declared"
		d.Alt("a value, a range or a variant: `3`, `0..9`, `.Red`").Alt("`if T is " + name + " { }` tests a type parameter")
	}
	w.t.diags = append(w.t.diags, d)
}

// patternCase is the E0207 of a refutable pattern's binding that is not
// snake_case: a name in a const's place that names no const or error in
// scope (a misspelled one, another module's written bare, a variant without
// its dot) would bind and match every value. No recase is proven, since a
// recased binding still matches everything. found reports a name found
// within the module scope, which no generated name can hide. In a module
// whose gen lines are still unsettled, any other name may yet be a
// generated const: Settle reports it then (casePend), or re-resolves the
// item when the name has appeared.
func (w *walker) patternCase(id *ast.Ident, found bool) {
	name := w.m.str(id.Name)
	if IsSnake(name) {
		return
	}
	// One diagnostic for the one mistake: no E0208 besides.
	w.markUsed(w.fs.fi.Refs[id.ID()])
	want := ToSnake(name)
	d := naming(id.Span(), name, want, "snake_case")
	d.Message = patternMissMessage(name, want)
	d.Alt("write `." + name + "` for a variant")
	d.Alt("name a const or error in scope, or qualify another module's as `m." + name + "`")
	if w.free(want) {
		d.Alt("rename the binding `" + want + "`")
	}
	if !found && w.m.missesPend() {
		w.t.casePend = append(w.t.casePend, casePend{sym: id.Name, d: d})
		return
	}
	w.t.diags = append(w.t.diags, d)
}

func patternMissMessage(name, want string) string {
	return "`" + name + "` names no const or error in scope, so it binds and matches every value: a binding should be snake_case: `" + want + "`"
}

// PatternMiss reports whether d is patternCase's E0207. One that Settle
// reports names a binding found nowhere while the module's gen lines were
// unsettled, so a line that emitted nothing may be why, as for an unknown
// name's E0201 (the driver's noteGen).
func PatternMiss(d *diag.Diagnostic) bool {
	name, ok := d.FactValue("declared")
	return d.Code == diag.E0207 && ok && d.Message == patternMissMessage(name.Str, ToSnake(name.Str))
}
