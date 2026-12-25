// Why: `x is P` may bind names, and only an if can give them a scope: its
// block, reached when the test held. Everywhere else the names would stand
// for nothing on some path, so the test there is E0101 with the comma that
// was meant.
//
// What: condPart (one part of an if or for condition), andParts (the
// operands of an `&&` that should have been commas), isTest (the subject,
// the pattern, and whether it bound names), misplacedTest (E0101) and
// alwaysTrue (E0306 for `x is y` with y a new name).
//
// How: a part's names are declared in the scope the caller opened around the
// if, so later parts and the block see them. A misplaced test's names are
// declared too, and count as used, so the one mistake is one diagnostic.

package resolve

import (
	"strings"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/source"
	"mk/internal/types"
)

func unparen(e ast.Expr) ast.Expr {
	for {
		p, ok := e.(*ast.ParenExpr)
		if !ok || p.X == nil {
			return e
		}
		e = p.X
	}
}

// condPart walks an expression that is a whole condition or a part of a
// comma list. inIf is false for a for head, where a test binds nothing.
func (w *walker) condPart(e ast.Expr, inIf bool) {
	switch x := unparen(e).(type) {
	case *ast.IsExpr:
		if names := w.isTest(x); len(names) > 0 && !inIf {
			w.misplacedTest(x, names).
				Alt("test in the body: `for { if " + w.testText(x) + " { … } else { break } }`")
		}
	case *ast.BinaryExpr:
		if x.Op != ast.TokAmpAmp || !inIf {
			break
		}
		var bad *ast.IsExpr
		var names []string
		var ops []*ast.BinaryExpr
		w.andParts(x, &ops, func(t *ast.IsExpr, ns []string) {
			if bad == nil {
				bad, names = t, ns
			}
		})
		if bad == nil {
			return
		}
		d := w.misplacedTest(bad, names)
		if e != ast.Expr(x) { // in parentheses, where no comma can stand
			d.Alt("leave the parentheses out and write `,` for `&&`")
			return
		}
		fix := diag.Fix{Class: diag.Proven, Why: "a comma joins conditions as `&&` does, and later parts and the block see the names"}
		for _, op := range ops {
			fix.Edits = append(fix.Edits, diag.Edit{Span: w.opSpan(op), Text: ","})
		}
		d.Fix(fix)
		return
	}
	if _, ok := unparen(e).(*ast.IsExpr); !ok {
		w.expr(e)
	}
}

// andParts walks the operands of the `&&` chain e left to right, collects
// its operators, and calls named for each operand that is a test binding
// names. A chain in parentheses inside the chain is one operand.
func (w *walker) andParts(e ast.Expr, ops *[]*ast.BinaryExpr, named func(*ast.IsExpr, []string)) {
	if b, ok := e.(*ast.BinaryExpr); ok && b.Op == ast.TokAmpAmp {
		w.andParts(b.X, ops, named)
		*ops = append(*ops, b)
		w.andParts(b.Y, ops, named)
		return
	}
	if t, ok := unparen(e).(*ast.IsExpr); ok {
		if names := w.isTest(t); len(names) > 0 {
			named(t, names)
		}
		return
	}
	w.expr(e)
}

// opSpan is the operator of b with the blank before it.
func (w *walker) opSpan(b *ast.BinaryExpr) source.Span {
	at := source.Span{File: w.fs.fi.FileID, Start: b.X.Span().End, End: b.X.Span().End}
	for _, tk := range w.fs.fi.File.Tokens {
		if tk.Start < at.End || tk.Kind.IsTrivia() || tk.Kind == ast.TokRParen {
			continue
		}
		if tk.Kind != b.Op {
			break
		}
		at.Start, at.End = tk.Start, tk.End()
		if src := w.m.sourceFile(at.File); src != nil && at.Start > 0 && src.Text[at.Start-1] == ' ' {
			at.Start--
		}
		break
	}
	return at
}

// isExpr walks a test anywhere but as a condition of an if: it is a bool and
// binds nothing.
func (w *walker) isExpr(e *ast.IsExpr) {
	if names := w.isTest(e); len(names) > 0 {
		w.misplacedTest(e, names).
			Alt("test it in an `if` of its own, or as a part after a comma: `if " + w.testText(e) + ", … { }`").
			Alt("leave the names out (`_`) to only test")
	}
}

// isTest walks the subject and the pattern of a test, and returns the names
// the pattern bound.
func (w *walker) isTest(e *ast.IsExpr) []string {
	w.expr(e.X)
	if np, ok := e.Pat.(*ast.NamePattern); ok && w.alwaysTrue(e, np) {
		return nil
	}
	saved := w.test
	w.test = e
	defer func() { w.test = saved }()
	if len(w.bodies) == 0 {
		w.pattern(e.Pat, false)
		return nil
	}
	f := w.bodies[len(w.bodies)-1]
	before := len(f.body.Locals)
	w.pattern(e.Pat, false)
	if _, ok := e.Pat.(*ast.NamePattern); ok {
		return nil // a const or an error, or patternCase's E0207
	}
	var names []string
	for _, l := range f.body.Locals[before:] {
		names = append(names, w.m.str(l.Name))
	}
	return names
}

// testName is the name that is the whole pattern of the test being walked.
func (w *walker) testName() *ast.Ident {
	if w.test != nil {
		if np, ok := w.test.Pat.(*ast.NamePattern); ok {
			return np.Name
		}
	}
	return nil
}

// misplacedTest is E0101 at a test that binds names where nothing can use
// them.
func (w *walker) misplacedTest(e *ast.IsExpr, names []string) *diag.Diagnostic {
	locals := w.bodies[len(w.bodies)-1].body.Locals
	for i := range locals {
		for _, n := range names {
			if w.m.str(locals[i].Name) == n {
				locals[i].Used = true
			}
		}
	}
	d := diag.New(diag.E0101, e.Pat.Span(), "a test that binds `"+strings.Join(names, "`, `")+"` must be the whole condition of an `if`, or a part of its comma list").
		In(diag.PhaseNames).Text("binding", names[0])
	w.t.diags = append(w.t.diags, d)
	return d
}

// alwaysTrue is E0306 for `x is y` where y names no const or error: a new
// name takes any value, so the test says nothing; `==` compares.
func (w *walker) alwaysTrue(e *ast.IsExpr, np *ast.NamePattern) bool {
	id := np.Name
	if id == nil || !declarable(id.Name) || id.Name == source.SymOk || id.Name == source.SymErr {
		return false
	}
	name := w.m.str(id.Name)
	if !IsSnake(name) {
		return false // patternCase's E0207
	}
	h, ok := w.find(id.Name)
	if ok {
		switch h.ref.Kind {
		case RefItem:
			switch w.m.s.cfg.Items.Get(types.ItemID(h.ref.A)).Kind {
			case types.KindError, types.KindConst:
				return false
			}
		case RefUniverse:
			if s := source.Symbol(h.ref.A); s == source.SymTrue || s == source.SymFalse {
				return false
			}
		}
	}
	w.recordReads(id.Name, h, ok)
	d := diag.New(diag.E0306, np.Span(), "`"+name+"` in a pattern is a new name, which takes every value, so the test is always true").
		In(diag.PhaseNames).Text("reason", "always-true")
	if ok && h.step == 1 {
		w.markUsed(h.ref)
	}
	if ok {
		d.Alt("`" + w.text(e.X) + " == " + name + "` to compare the two values")
	} else {
		d.Alt("`" + name + " := " + w.text(e.X) + "` to name the value")
	}
	w.t.diags = append(w.t.diags, d)
	w.fs.setRef(id.ID(), poisonRef)
	w.fs.setRef(np.ID(), poisonRef)
	return true
}

// text is n's source on one line, or `x` when it is long.
func (w *walker) text(n ast.Node) string {
	sp := n.Span()
	src := w.m.sourceFile(w.fs.fi.FileID)
	if src == nil || int(sp.End) > len(src.Text) || sp.End-sp.Start > 60 || strings.Contains(string(src.Text[sp.Start:sp.End]), "\n") {
		return "x"
	}
	return string(src.Text[sp.Start:sp.End])
}

func (w *walker) testText(e *ast.IsExpr) string {
	if t := w.text(e); t != "x" {
		return t
	}
	return "x is P"
}
