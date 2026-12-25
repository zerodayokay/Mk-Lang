// Why: an if has one meaning in three spellings: nested ifs, a comma list,
// and `&&`. They must cost the same, end the same scopes, and drop the same
// code when a condition is known at compile time, so they are lowered by one
// function. `x is P` is a match with two arms and is lowered as one.
//
// What: ifStmt, condParts (the parts of a condition, the operands of a
// top-level `&&` included), condChain and condPart (a part's test, the rest
// of the chain in its scope), sharedElse (one else for many failing edges),
// matchTest (`x is P` as a two-arm match), testInto (its value), and
// patternBinds.
//
// How: the chain after a part is lowered where the block of a nested if
// would be, in a scope and a temporary frame of its own. With no else each
// part falls through to its own join, as nested ifs do. With an else every
// failing edge ends the scopes and temporaries opened since the if began and
// goes to the one else block. The arms of matchTest's match are blocks with
// no statements that armRun maps to the code of the arm.

package lower

import (
	"mk/internal/ast"
	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

// ifStmt is if: a folded part lowers only the taken branch; otherwise a
// test, scoped arms and a join.
func (bl *builder) ifStmt(s *ast.IfStmt) {
	if c, ok := s.Cond.(*ast.IsCond); ok {
		bl.typeTest(s, c)
		return
	}
	parts := bl.condParts(s.Cond, nil)
	if s.Else == nil {
		bl.condChain(s, parts, nil)
		return
	}
	els := func() { bl.elseBranch(s.Else) }
	if len(parts) == 1 {
		bl.condChain(s, parts, els)
		return
	}
	bl.sharedElse(s.Span(), els, func(fail func()) { bl.condChain(s, parts, fail) })
}

// condParts appends the parts of condition c to out.
func (bl *builder) condParts(c ast.Node, out []ast.Node) []ast.Node {
	switch c := c.(type) {
	case *ast.CondList:
		for _, p := range c.Parts {
			out = bl.condParts(p, out)
		}
		return out
	case ast.Expr:
		if _, known := bl.condConst(c); known {
			break
		}
		if b, ok := unparen(c).(*ast.BinaryExpr); ok && b.Op == ast.TokAmpAmp {
			return bl.condParts(b.Y, bl.condParts(b.X, out))
		}
	}
	return append(out, c)
}

// condConst is the value check folded condition c to (foldCond), if any.
func (bl *builder) condConst(c ast.Expr) (value, known bool) {
	for {
		if l := bl.in.Literal(c.ID()); l.Kind == LitScalar && bl.tab.Kind(l.Type) == types.KBool {
			return l.Bits != 0, true
		}
		p, ok := c.(*ast.ParenExpr)
		if !ok {
			return false, false
		}
		c = p.X
	}
}

// condChain lowers the parts and, where all hold, s's block; els, nil for
// none, runs where one fails.
func (bl *builder) condChain(s *ast.IfStmt, parts []ast.Node, els func()) {
	then := func() { bl.armStmts(s.Then) }
	if len(parts) > 1 {
		then = func() {
			bl.pushFrame(s.Span())
			bl.condChain(s, parts[1:], els)
			bl.popFrame()
		}
	}
	bl.condPart(s, parts[0], then, els)
}

// condPart tests one part: then runs in a scope that holds the part's names.
func (bl *builder) condPart(s *ast.IfStmt, part ast.Node, then, els func()) {
	at, end := s.Span(), closeBrace(s.Then)
	scoped := func() {
		bl.openScope(scopePlain)
		then()
		bl.closeScope(end)
	}
	var some, none mir.BlockID
	switch c := part.(type) {
	case *ast.BindCond:
		src := bl.condSource(c.Value)
		d := bl.discr(src.place, c.Span())
		some, none = bl.newBlock(), bl.newBlock()
		bl.switchOn(d, []mir.SwitchCase{{Value: 1, Target: some}}, none, c.Span())
		rest := then
		then = func() {
			if c.Pat != nil {
				bl.loopPattern(c.Pat, bl.somePayload(src.place), true, c.Pat.Span())
			} else {
				bl.bindTo(c.Name, bl.somePayload(src.place), src.mode, c.Name.Span())
			}
			rest()
		}
	case ast.Expr:
		if v, known := bl.condConst(c); known {
			if v {
				scoped()
			} else if els != nil {
				els()
			}
			return
		}
		if x, not := testOf(c); x != nil {
			bl.ifTest(s, x, not, then, els)
			return
		}
		cond := bl.operand(c)
		some, none = bl.newBlock(), bl.newBlock()
		bl.boolSwitch(cond, some, none, at)
	default:
		source.ICEf(at, "lower: if condition %T", part)
	}
	join := bl.newBlock()
	bl.cur = some
	scoped()
	reached := bl.joinTo(join, at)
	bl.cur = none
	if els != nil {
		els()
	}
	reached = bl.joinTo(join, at) || reached
	bl.continueAt(join, reached)
}

// testOf is the `x is P` that condition c is, or whose negation it is.
func testOf(c ast.Expr) (x *ast.IsExpr, not bool) {
	c = unparen(c)
	for {
		u, ok := c.(*ast.UnaryExpr)
		if !ok || u.Op != ast.TokBang {
			break
		}
		c, not = unparen(u.X), !not
	}
	x, _ = c.(*ast.IsExpr)
	return x, not
}

// ifTest is condPart for `x is P`. A match on an E!T is split at its
// discriminant with the fallback arm on both sides, so a real else there is
// shared rather than lowered twice.
func (bl *builder) ifTest(s *ast.IfStmt, x *ast.IsExpr, not bool, then, els func()) {
	run := func(els func()) {
		yes, no := then, els
		if not {
			yes, no = els, then
		}
		bl.matchTest(x, yes, no, closeBrace(s.Then))
	}
	union := bl.tab.Kind(bl.in.Type(scrutineeOf(x.X).ID())) == types.KErrorUnion
	switch {
	case union && not:
		// The block is the fallback arm, and the else the other one.
		block := then
		then, els, not = els, nil, false
		bl.sharedElse(s.Span(), func() {
			bl.openScope(scopePlain)
			block()
			bl.closeScope(closeBrace(s.Then))
		}, run)
		return
	case union && els != nil:
		bl.sharedElse(s.Span(), els, run)
		return
	}
	run(els)
}

// sharedElse lowers run, whose failing edges call fail, and els once, on the
// block they all go to. Each edge first leaves the scopes opened since.
func (bl *builder) sharedElse(at source.Span, els func(), run func(fail func())) {
	base, shared, join := len(bl.scopes), bl.newBlock(), bl.newBlock()
	failed := false
	run(func() {
		if bl.open() {
			failed = true
			bl.exitScopes(base, exitFall, at)
			bl.gotoBlock(shared, at)
		}
	})
	reached := bl.joinTo(join, at)
	if failed {
		bl.cur = shared
		els()
		reached = bl.joinTo(join, at) || reached
	}
	bl.continueAt(join, reached)
}

// matchTest lowers `match X { P { yes } _ { no } }` for x, `X is P`; a nil
// function is an empty arm. A test that binds nothing reads a place that is
// not plain where it stands, as `match &X` does, and moves nothing.
func (bl *builder) matchTest(x *ast.IsExpr, yes, no func(), end source.Span) {
	rest := &ast.WildcardPattern{} // of no node: Input.Pattern says PWild
	rest.Sp = x.Sp
	m := &ast.MatchStmt{X: x.X, Arms: []*ast.Arm{
		{Pat: x.Pat, Body: &ast.Block{}},
		{Pat: rest, Body: &ast.Block{}},
	}}
	m.Sp = x.Sp
	if bl.armRun == nil {
		bl.armRun = map[*ast.Block]func(){}
	}
	for i, run := range []func(){yes, no} {
		a := m.Arms[i]
		a.Sp, a.Body.Sp = x.Sp, end
		if run == nil {
			run = func() {}
		}
		bl.armRun[a.Body] = run
		defer delete(bl.armRun, a.Body)
	}
	saved := bl.inPlace
	bl.inPlace = nil
	if !bl.patternBinds(x.Pat) {
		bl.inPlace = x.X
	}
	bl.matchStmt(m)
	bl.inPlace = saved
}

// testInto lowers `x is P` with its value assigned to dest.
func (bl *builder) testInto(x *ast.IsExpr, dest mir.Place) {
	set := func(v uint64) func() {
		return func() { bl.assign(dest, use(mir.Imm(types.Bool, v)), x.Span()) }
	}
	bl.matchTest(x, set(1), set(0), x.Span())
}

// patternBinds reports whether q binds a name.
func (bl *builder) patternBinds(q ast.Pattern) bool { return patternBinds(bl.in, q) }

func patternBinds(in interface{ Pattern(ast.NodeID) Pat }, q ast.Pattern) bool {
	found := false
	ast.Inspect(q, func(n ast.Node) bool {
		switch n := n.(type) {
		case *ast.NamePattern:
			found = found || in.Pattern(n.ID()).Kind == PBind
		case *ast.PatField:
			found = found || n.Pat == nil
		}
		return n != nil && !found
	})
	return found
}

// scrutineeOf is the value a match on sx reads: sx without its `&` or `mut`.
func scrutineeOf(sx ast.Expr) ast.Expr {
	if u, ok := unparen(sx).(*ast.UnaryExpr); ok && (u.Op == ast.TokAmp || u.Op == ast.TokMut) {
		return u.X
	}
	return sx
}
