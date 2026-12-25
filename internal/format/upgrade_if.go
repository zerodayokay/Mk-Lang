// Why: an if that holds nothing but another if is one condition written on
// two levels, and `&&` is the plain way to join two tests.
//
// What: conditions, with nestedIfs (`if a { if b { … } }` is `if a && b { … }`
// or `if a, b { … }`) and commaTests (`if a, b` between two plain tests is
// `if a && b`); innerIf, plain and mayBind.
//
// How: a part of a condition is plain when it is an expression that binds no
// name; two plain parts are joined by `&&`, with parentheses around `||`, and
// a part that binds a name needs the comma. A type test stands alone. A
// condition that spans lines, holds a brace, a comment or a bare jump, or would make the
// joined head pass MaxLineWidth is left as it is.

package format

import (
	"unicode"
	"unicode/utf8"

	"mk/internal/ast"
)

func conditions(t tree, v Version) []group {
	var out []group
	inspect(t.file, func(n ast.Node) {
		x, ok := n.(*ast.IfStmt)
		if !ok {
			return
		}
		if l, ok := x.Cond.(*ast.CondList); ok {
			if es := t.commaTests(l); len(es) > 0 {
				out = append(out, group{"comma between plain tests", es})
				return
			}
		}
		if inner := innerIf(x); inner != nil {
			if es := t.nestedIfs(x, inner, v); len(es) > 0 {
				out = append(out, group{"nested if", es})
			}
		}
	})
	return out
}

// innerIf is the if that is all of x's body when neither has an else or is
// a type test, else nil.
func innerIf(x *ast.IfStmt) *ast.IfStmt {
	if x.Else != nil || x.Then == nil || x.Then.Try || len(x.Then.Stmts) != 1 {
		return nil
	}
	in, ok := x.Then.Stmts[0].(*ast.IfStmt)
	if !ok || in.Else != nil || in.Then == nil {
		return nil
	}
	for _, c := range []ast.Node{x.Cond, in.Cond} {
		if _, ok := c.(*ast.IsCond); ok {
			return nil
		}
	}
	return in
}

// condParts are the parts of a condition.
func condParts(c ast.Node) []ast.Node {
	if l, ok := c.(*ast.CondList); ok {
		return l.Parts
	}
	return []ast.Node{c}
}

// plain reports whether part c may stand beside an `&&`.
func (t tree) plain(c ast.Node) bool {
	x, ok := c.(ast.Expr)
	return ok && !t.braces(c) && t.conjunct(x)
}

// braces reports whether c holds a block, as an else handler, a value arm or
// a fn literal does.
func (t tree) braces(c ast.Node) bool {
	toks := t.file.Tokens
	for i := tokAt(toks, c.Span().Start); i < len(toks) && toks[i].Start < c.Span().End; i++ {
		if toks[i].Kind == ast.TokLBrace {
			return true
		}
	}
	return false
}

// bareJump reports whether c holds an `else return` or the like without
// braces, after which more tests are hard to see.
func bareJump(c ast.Node) bool {
	found := false
	ast.Inspect(c, func(n ast.Node) bool {
		if e, ok := n.(*ast.ElseExpr); ok && e.Handler != nil && e.Handler.Bare && len(e.Handler.Stmts) == 1 && isJump(e.Handler.Stmts[0]) {
			found = true
		}
		return n != nil && !found
	})
	return found
}

// conjunct reports whether no test within the operands of x's `&&` binds a
// name.
func (t tree) conjunct(x ast.Expr) bool {
	switch x := x.(type) {
	case *ast.BinaryExpr:
		return x.Op != ast.TokAmpAmp || t.conjunct(x.X) && t.conjunct(x.Y)
	case *ast.ParenExpr:
		return t.conjunct(x.X)
	case *ast.IsExpr:
		return !t.mayBind(x.Pat)
	case *ast.ElseExpr, *ast.IfStmt, *ast.MatchStmt:
		return false
	}
	return true
}

// mayBind reports whether pattern p may bind a name. A name alone is a
// binding or a case, which only the package tells; but a name that starts
// with a capital cannot be a binding (E0207).
func (t tree) mayBind(p ast.Pattern) bool {
	bind := false
	ast.Inspect(p, func(n ast.Node) bool {
		switch n := n.(type) {
		case *ast.NamePattern:
			r, _ := utf8.DecodeRuneInString(t.text[n.Sp.Start:])
			bind = bind || !unicode.IsUpper(r)
		case *ast.PatField:
			bind = bind || n.Pat == nil
		}
		return n != nil && !bind
	})
	return bind
}

func isOr(c ast.Node) bool {
	b, ok := c.(*ast.BinaryExpr)
	return ok && b.Op == ast.TokPipePipe
}

// parens puts parentheses around part c when it is an `||`.
func parens(es []edit, c ast.Node) []edit {
	if isOr(c) {
		sp := c.Span()
		es = append(es, edit{sp.Start, sp.Start, "("}, edit{sp.End, sp.End, ")"})
	}
	return es
}

func (t tree) commaTests(l *ast.CondList) []edit {
	var es []edit
	joined := make([]bool, len(l.Parts))
	for i := 1; i < len(l.Parts); i++ {
		a, b := l.Parts[i-1], l.Parts[i]
		if !t.plain(a) || !t.plain(b) || t.comment(a.Span().End, b.Span().Start) {
			continue
		}
		joined[i-1], joined[i] = true, true
		toks := t.file.Tokens
		c := tokAt(toks, a.Span().End)
		for toks[c].Kind != ast.TokComma {
			c++
		}
		es = append(es, edit{toks[c].Start, toks[c].End(), " &&"})
	}
	for i, p := range l.Parts {
		if joined[i] {
			es = parens(es, p)
		}
	}
	return es
}

// nestedIfs joins x and the if alone in its body, from 0.16 on. An older mk
// lowers the body of `if target.os == "windows" && x` for every target, where
// it skips that of the nested form, so an `&&` too waits for the version.
func (t tree) nestedIfs(x, in *ast.IfStmt, v Version) []edit {
	if !v.AtLeast(V016) {
		return nil
	}
	open, end := in.Then.Sp.Start, x.Then.Sp.End
	if t.comment(x.Sp.Start, open) || t.comment(in.Sp.End, end) {
		return nil
	}
	for _, c := range []ast.Node{x.Cond, in.Cond} {
		sp := c.Span()
		if !t.oneLine(sp.Start, sp.End) || t.braces(c) || bareJump(c) {
			return nil
		}
	}
	as, bs := condParts(x.Cond), condParts(in.Cond)
	a, b := as[len(as)-1], bs[0]
	join, before, after := ", ", "", ""
	if t.plain(a) && t.plain(b) {
		join = " && "
		if isOr(a) {
			before, join = "(", ")"+join
		}
		if isOr(b) {
			join, after = join+"(", ")"
		}
	}
	sa, sb := a.Span(), b.Span()
	head := t.text[t.lineStart(x.Sp.Start):sa.End] + before + join + t.text[sb.Start:open] + after + "{"
	if utf8.RuneCountInString(head) > MaxLineWidth {
		return nil
	}
	return []edit{
		{sa.Start, sa.Start, before},
		{sa.End, sb.Start, join},
		{sb.End, sb.End, after},
		{in.Sp.End, end, ""},
	}
}
