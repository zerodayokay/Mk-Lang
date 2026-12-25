// Why: `x is P` asks whether `match x` would take the arm P, so its subject
// and its pattern are typed as a match's are; what differs is that a test
// with nothing to say, or with an older and plainer spelling, is refused, so
// that each question is written one way.
//
// What: isExpr (the test, a bool), patternBinds, refuseTest (the refusals:
// E0101 for a test of an optional or of either side of an E!T, E0306 for one
// that is always true), condExpr and condList (the parts of an if
// condition).
//
// How: a test that binds no name reads a place where it stands: it is typed
// as `match &x` would be, so it leaves no payload behind (E0408) and moves
// nothing. A test that binds is `match x`, its names declared in the scope
// resolve opened around the if.

package check

import (
	"strings"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/resolve"
	"mk/internal/source"
	"mk/internal/types"
)

// isExpr types `x is P`. cond says the test is a part of an if condition,
// where its names are in scope; resolve reports a name anywhere else.
func (u *unit) isExpr(e *ast.IsExpr, cond bool) types.TypeID {
	t, mode := u.scrutinee(e.X)
	binds := u.patternBinds(e.Pat)
	if mode == ast.ByCopy && !binds && u.isPlace(e.X) {
		mode = ast.ByRef
	}
	before := len(u.b.Diags)
	u.pat(e.Pat, t, mode)
	if t != types.Poison && len(u.b.Diags) == before && (cond || !binds) {
		u.refuseTest(e, t, mode)
	}
	return types.Bool
}

// patternBinds reports whether p binds a name.
func (u *unit) patternBinds(p ast.Pattern) bool {
	found := false
	ast.Inspect(p, func(n ast.Node) bool {
		switch n := n.(type) {
		case *ast.NamePattern:
			found = found || u.ref(n).Kind == resolve.RefLocal
		case *ast.PatField:
			found = found || n.Pat == nil
		}
		return n != nil && !found
	})
	return found
}

// alwaysHolds reports whether p takes every value of t: an irrefutable
// pattern, or alternatives that together leave nothing out, by the search a
// match's exhaustiveness uses. An open set of another package may gain
// members, so naming all of today's is a test.
func (u *unit) alwaysHolds(p ast.Pattern, t types.TypeID) bool {
	x := &exhaust{u: u}
	if p == nil || x.irrefutable(p, t) {
		return true
	}
	alts := false
	ast.Inspect(p, func(n ast.Node) bool {
		_, alt := n.(*ast.AltPattern)
		alts = alts || alt
		return n != nil && !alts
	})
	if !alts || t == types.Poison {
		return false
	}
	return len(x.witnesses([][]*spat{{x.lower(p, t)}}, []types.TypeID{t})) == 0 && !x.capped
}

// refuseTest reports a test that has a plainer spelling or none.
func (u *unit) refuseTest(e *ast.IsExpr, t types.TypeID, mode ast.RefMode) {
	subj, how := e.X, ""
	if un, ok := subj.(*ast.UnaryExpr); ok && (un.Op == ast.TokAmp || un.Op == ast.TokMut) {
		subj = un.X
		how = "&"
		if un.Op == ast.TokMut {
			how = "mut "
		}
	}
	switch p := e.Pat.(type) {
	case *ast.NonePattern:
		if u.tab.Kind(t) == types.KOptional {
			u.optionalTest(e, subj, "IsNone", "an optional is tested for `none` with `.IsNone()`")
		}
		return
	case *ast.SomePattern:
		if u.tab.Kind(t) != types.KOptional || !u.alwaysHolds(p.Pat, u.tab.Get(t).Elem) {
			return
		}
		if !u.patternBinds(p.Pat) {
			u.optionalTest(e, subj, "IsSome", "an optional is tested for a value with `.IsSome()`")
			return
		}
		u.someTest(e, p, subj, how, t, mode)
		return
	case *ast.OkPattern:
		if u.tab.Kind(t) == types.KErrorUnion && u.alwaysHolds(p.Pat, u.tab.Get(t).Elem) {
			u.unionTest(e, subj, "the value")
		}
		return
	case *ast.ErrPattern:
		if u.tab.Kind(t) == types.KErrorUnion && u.alwaysHolds(p.Pat, u.tab.ErrorSetType(u.tab.Get(t).Errors)) {
			u.unionTest(e, subj, "the error")
		}
		return
	case *ast.NamePattern:
		if p.Name == nil || p.Name.Name != source.SymUnderscore {
			return // resolve's: `x is y`, or a name that is no const
		}
	case *ast.BadPattern:
		return
	}
	if u.alwaysHolds(e.Pat, t) {
		d := u.err(diag.E0306, e.Pat.Span(), "this pattern takes every value of `"+u.str(t)+"`, so the test is always true").
			Text("reason", "always-true")
		if _, alt := e.Pat.(*ast.AltPattern); alt {
			d.Alt("leave out an alternative, or the test")
			return
		}
		d.Alt("write `==` to compare two values").Alt("a destructuring binding, `p := e`, to name the parts")
	}
}

// optionalTest is E0101 for `o is none` and `o is some(_)`, with the method
// that asks the same as its fix.
func (u *unit) optionalTest(e *ast.IsExpr, subj ast.Expr, method, msg string) {
	d := u.err(diag.E0101, e.Span(), msg).In(diag.PhaseTypes)
	switch subj.(type) {
	case *ast.Ident, *ast.FieldExpr, *ast.CallExpr, *ast.IndexExpr, *ast.ParenExpr:
	default:
		d.Alt("(" + u.exprName(subj) + ")." + method + "()")
		return
	}
	sp, xs := e.Span(), subj.Span()
	edits := []diag.Edit{{Span: source.Span{File: sp.File, Start: xs.End, End: sp.End}, Text: "." + method + "()"}}
	if xs.Start > sp.Start {
		edits = append(edits, diag.Edit{Span: source.Span{File: sp.File, Start: sp.Start, End: xs.Start}})
	}
	d.Fix(diag.Fix{Class: diag.Proven, Edits: edits, Why: "`." + method + "()` is this test"})
}

// someTest is E0101 for `o is some(x)`, and for a struct pattern in the
// `some` of a value: a binding condition says both. Any other pattern that
// takes every payload has no older spelling and stands.
func (u *unit) someTest(e *ast.IsExpr, p *ast.SomePattern, subj ast.Expr, how string, t types.TypeID, mode ast.RefMode) {
	val, exact := how+u.exprName(subj), !u.condParen
	if u.b.adjust(subj.ID()).Deref > 0 {
		val, exact = "&*"+u.exprName(subj), false
		if mode == ast.ByMutRef {
			val = "mut *" + u.exprName(subj)
		}
	}
	name := "a pattern"
	switch q := p.Pat.(type) {
	case *ast.NamePattern:
		name = "`" + u.c.cfg.Interner.Str(q.Name.Name) + " := " + val + "`"
	case *ast.PathPattern:
		elem := u.tab.Get(u.tab.Get(t).Elem)
		if elem.Kind != types.KNamed {
			return // E0301
		}
		if sd, ok := u.c.declOfItem(u.c.cfg.Items.Get(elem.Item)).(*types.StructDecl); !ok || how != "" || u.b.adjust(subj.ID()).Deref > 0 {
			return // `if S(a) := &o` is E0306
		} else {
			// A destructure names every field or ends with `..` (E0305).
			exact = exact && (q.Rest || len(q.Fields) == len(sd.Fields))
		}
		for _, f := range q.Fields {
			n, nested := f.Pat.(*ast.PathPattern)
			exact = exact && (!nested || n.Rest)
		}
		val = u.exprName(subj)
		name = "the pattern and `:= " + val + "`"
		for x := subj; exact; {
			f, ok := x.(*ast.FieldExpr)
			if !ok {
				_, exact = x.(*ast.Ident) // any other text is the message's only
				break
			}
			x = f.X
		}
	default:
		return
	}
	d := u.err(diag.E0101, e.Span(), "a condition binds the value of an optional with "+name).In(diag.PhaseTypes)
	sp, xs, ps := e.Span(), e.X.Span(), p.Pat.Span()
	at := func(from, to uint32, text string) diag.Edit {
		return diag.Edit{Span: source.Span{File: sp.File, Start: from, End: to}, Text: text}
	}
	np, named := p.Pat.(*ast.NamePattern)
	switch {
	case named && exact:
		d.Fix(diag.Fix{Class: diag.Proven, Edits: []diag.Edit{at(sp.Start, sp.Start, u.c.cfg.Interner.Str(np.Name.Name)+" := "), at(xs.End, sp.End, "")}, Why: "a binding condition is this test"})
	case exact:
		d.Fix(diag.Fix{Class: diag.Proven, Edits: []diag.Edit{at(sp.Start, ps.Start, ""), at(ps.End, sp.End, " := "+val)}, Why: "a binding condition is this test"})
	case named:
		d.Alt("if " + strings.Trim(name, "`") + " { }")
	default:
		d.Alt("name every field or end with `..`, without parentheses: `if S(a, ..) := " + val + " { }`")
	}
}

// unionTest is E0101 for a test of an E!T that asks only which side it is.
func (u *unit) unionTest(e *ast.IsExpr, subj ast.Expr, side string) {
	d := u.err(diag.E0101, e.Pat.Span(), "this asks only whether there was an error; a test of an `E!T` names the error or the value it asks about").
		In(diag.PhaseTypes)
	x := u.exprName(subj)
	if side == "the error" {
		d.Alt("name the error: `" + x + " is err(Bad)`").Alt("handle every error: `" + x + " else e { … }`")
		return
	}
	d.Alt("name the value: `" + x + " is ok(0)`").Alt("use the value: `v := " + x + " else e { … }`")
}

// exprName spells e for a message, or `x` when it is no plain path or call.
func (u *unit) exprName(e ast.Expr) string {
	var b strings.Builder
	u.c.exprText(&b, e)
	if s := b.String(); len(s) <= 60 && !strings.Contains(s, "...") {
		return s
	}
	return "x"
}

// condExpr checks an expression that is an if condition or a part of one,
// and gives the CPU features it proves when it holds and when it does not.
func (u *unit) condExpr(c ast.Expr) (whenTrue, whenFalse []string) {
	if t, ok := unparenExpr(c).(*ast.IsExpr); ok {
		u.condTest, u.condParen = t.ID(), ast.Expr(t) != c
	}
	before := len(u.b.Diags)
	if u.expr(c, types.Bool) == types.Bool {
		u.foldCond(c)
		whenTrue, whenFalse = u.cpuCondGuards(c)
	}
	u.maskCond(c, before) // a Mask condition is E0301
	return whenTrue, whenFalse
}

// condList checks the parts of a comma list left to right. Each part, and
// the block, runs under the CPU features the parts before it proved.
func (u *unit) condList(c *ast.CondList) []string {
	saved := len(u.cpuGuard)
	for _, p := range c.Parts {
		switch p := p.(type) {
		case *ast.BindCond:
			u.bindCond(p)
		case *ast.IsCond: // the parser reports it
		case ast.Expr:
			t, _ := u.condExpr(p)
			u.cpuGuard = append(u.cpuGuard, t...)
		}
	}
	var proved []string
	proved = append(proved, u.cpuGuard[saved:]...)
	u.cpuGuard = u.cpuGuard[:saved]
	return proved
}
