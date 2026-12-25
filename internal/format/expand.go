// Why: the formatter must not change what a file means, and its rules are
// many; one small check that knows only the meaning of the short forms holds
// them all.
//
// What: sameLongForm, and longForm, a file's tokens with every short form
// written out.
//
// How: longForm works from the tree. A try block is its lines with a `try`
// each, but not where a value may be needed, which only a line can give. A comma in a condition, a top-level `&&` and an if that is alone in
// another's body are all one `&&`, and a test of a condition stands in
// parentheses exactly when it is an `||` or an else. An else handler that is
// one jump has no braces, and a field `x: x` is `x`. Comments keep their
// place among the tokens. Two texts mean the same when these lists are equal.

package format

import (
	"fmt"

	"mk/internal/ast"
)

// sameLongForm is a *GuardError when a and b do not spell one long form.
func sameLongForm(a, b tree) error {
	x, y := longForm(a), longForm(b)
	for i := range min(len(x), len(y)) {
		if x[i] != y[i] {
			return &GuardError{Msg: fmt.Sprintf("a rewrite changed the long form: %q became %q", x[i].String(), y[i].String())}
		}
	}
	if len(x) != len(y) {
		return &GuardError{Msg: fmt.Sprintf("a rewrite changed the long form: %d tokens became %d", len(x), len(y))}
	}
	return nil
}

// expander collects what longForm changes, by token index.
type expander struct {
	toks          []ast.Token
	drop          map[int]bool
	before, after map[int][]sigTok
}

var (
	tryTok   = sigTok{ast.TokTry, "try"}
	andTok   = sigTok{ast.TokAmpAmp, "&&"}
	openTok  = sigTok{ast.TokLParen, "("}
	closeTok = sigTok{ast.TokRParen, ")"}
)

func longForm(t tree) []sigTok {
	e := &expander{toks: t.file.Tokens, drop: map[int]bool{}, before: map[int][]sigTok{}, after: map[int][]sigTok{}}
	tails := valueTails(t.file)
	inspect(t.file, func(n ast.Node) {
		switch n := n.(type) {
		case *ast.Block:
			if n.Try && !tails[n] {
				e.tryBlock(n)
			}
		case *ast.IfStmt:
			e.condition(n)
		case *ast.ElseExpr:
			if jumpHandler(n.Handler) {
				open, close := e.braces(n.Handler)
				e.drop[open], e.drop[close] = true, true
				e.dropTerm(close, -1)
			}
		}
	})
	shorthandPairs(t.file, func(name, value *ast.Ident) {
		for i := tokAt(e.toks, name.Sp.End); e.toks[i].Start < value.Sp.End; i++ {
			e.drop[i] = e.drop[i] || !isComment(e.toks[i].Kind)
		}
	})
	out := make([]sigTok, 0, len(e.toks))
	for i := range e.toks {
		out = append(out, e.before[i]...)
		if !e.drop[i] {
			out = append(out, sig(t.text, e.toks[i:i+1], nil, nil)...)
		}
		out = append(out, e.after[i]...)
	}
	// The comment behind a statement may stand before or after its end.
	for i := 1; i < len(out); i++ {
		for j := i; j > 0 && isComment(out[j].kind) && out[j-1].kind == ast.TokTerm; j-- {
			out[j], out[j-1] = out[j-1], out[j]
		}
	}
	return out
}

// braces are the token indexes of b's "{" and "}".
func (e *expander) braces(b *ast.Block) (open, close int) {
	open = tokAt(e.toks, b.Sp.Start)
	for e.toks[open].Kind != ast.TokLBrace {
		open++
	}
	return open, tokAt(e.toks, b.Sp.End-1)
}

// dropTerm drops the terminator next to token i in direction dir, comments
// and blanks aside.
func (e *expander) dropTerm(i, dir int) {
	for i += dir; i >= 0 && i < len(e.toks); i += dir {
		switch k := e.toks[i].Kind; {
		case k == ast.TokTerm:
			e.drop[i] = true
			return
		case !k.IsTrivia():
			return
		}
	}
}

func (e *expander) tryBlock(b *ast.Block) {
	open, close := e.braces(b)
	e.drop[tokAt(e.toks, b.Sp.Start)], e.drop[open], e.drop[close] = true, true, true
	e.dropTerm(close, 1)
	for _, s := range b.Stmts {
		i := tokAt(e.toks, tryOf(s).Sp.Start)
		e.before[i] = append(e.before[i], tryTok)
	}
}

func (e *expander) condition(x *ast.IfStmt) {
	parts := condParts(x.Cond)
	for i, p := range parts {
		if i > 0 {
			c := tokAt(e.toks, parts[i-1].Span().End)
			for e.toks[c].Kind != ast.TokComma {
				c++
			}
			e.drop[c] = true
			e.before[c] = append(e.before[c], andTok)
		}
		if t, ok := p.(ast.Expr); ok {
			e.test(t)
		}
	}
	if in := innerIf(x); in != nil {
		open, close := e.braces(x.Then)
		e.drop[open], e.drop[close] = true, true
		e.drop[tokAt(e.toks, in.Sp.Start)] = true
		e.before[open] = append(e.before[open], andTok)
		e.dropTerm(close, -1)
	}
}

// test normalizes the parentheses of one test of a condition.
func (e *expander) test(x ast.Expr) {
	first, last := tokAt(e.toks, x.Span().Start), tokAt(e.toks, x.Span().End)-1
	for e.toks[last].Len == 0 || e.toks[last].Start >= x.Span().End || e.toks[last].Kind.IsTrivia() {
		last--
	}
	switch y := x.(type) {
	case *ast.ParenExpr:
		e.drop[first], e.drop[last] = true, true
		e.test(y.X)
		return
	case *ast.BinaryExpr:
		if y.Op == ast.TokAmpAmp {
			e.test(y.X)
			e.test(y.Y)
			return
		}
		if y.Op != ast.TokPipePipe {
			return
		}
	case *ast.ElseExpr:
	default:
		return
	}
	e.before[first] = append(e.before[first], openTok)
	e.after[last] = append([]sigTok{closeTok}, e.after[last]...)
}
