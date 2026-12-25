// Why: the 0.14 forms `x` for `x: x` and `else return` for `else { return }`
// are decided by one file's syntax, so mk fmt writes them.
//
// What: shorthands and elseJumps, with shorthandValue and jumpHandler, which
// the check of the rewrites shares.
//
// How: a named argument is always the field of a value being built, and a
// name alone in its place is short for `name: name`, so equal names decide.
// Patterns are left alone: there a name may be a case and not a binding. The
// brackets of an index may hold types, where `(x)` is `x` in parentheses.
// An else handler that is one jump loses its braces when nothing on the rest
// of its line could be read as part of the jump. It keeps them where the line
// would be hard to read: around a jump that holds an else itself, and in the
// head of a for.

package format

import (
	"strings"
	"unicode/utf8"

	"mk/internal/ast"
)

// shorthandValue is the value of a field written `x: x`, else nil.
func shorthandValue(name *ast.Ident, value ast.Expr) *ast.Ident {
	if name == nil {
		return nil
	}
	if id, ok := value.(*ast.Ident); ok && id.Name == name.Name {
		return id
	}
	return nil
}

// shorthandPairs calls f with the name and the value of every field that has
// a short form.
func shorthandPairs(file *ast.File, f func(name, value *ast.Ident)) {
	types := map[ast.Node]bool{}
	pair := func(name *ast.Ident, value ast.Expr) {
		if v := shorthandValue(name, value); v != nil {
			f(name, v)
		}
	}
	inspect(file, func(n ast.Node) {
		switch n := n.(type) {
		case *ast.IndexExpr:
			for _, a := range n.Args {
				ast.Inspect(a, func(m ast.Node) bool {
					if m != nil {
						types[m] = true
					}
					return m != nil
				})
			}
		case *ast.CallExpr:
			for _, a := range n.Args {
				pair(a.Name, a.Value)
			}
		case *ast.RecordLit:
			if types[n] {
				return
			}
			for _, r := range n.Fields {
				pair(r.Name, r.Value)
			}
		}
	})
}

func shorthands(t tree) []group {
	var out []group
	shorthandPairs(t.file, func(name, value *ast.Ident) {
		if !t.comment(name.Sp.End, value.Sp.Start) {
			out = append(out, group{"field shorthand", []edit{{name.Sp.End, value.Sp.End, ""}}})
		}
	})
	return out
}

// isJump reports whether s is a return, fail, break or continue.
func isJump(s ast.Stmt) bool {
	switch s.(type) {
	case *ast.ReturnStmt, *ast.FailStmt, *ast.BreakStmt, *ast.ContinueStmt:
		return true
	}
	return false
}

// jumpHandler reports whether h is braces around one jump.
func jumpHandler(h *ast.Block) bool {
	return h != nil && !h.Bare && !h.Try && len(h.Stmts) == 1 && isJump(h.Stmts[0])
}

func elseJumps(t tree) []group {
	var out []group
	heads := uint32(0) // where the last head of a for ends
	inspect(t.file, func(n ast.Node) {
		if l, ok := n.(*ast.ForStmt); ok && l.Body != nil && l.Sp.Start >= heads {
			heads = l.Body.Sp.Start
		}
		e, ok := n.(*ast.ElseExpr)
		if !ok || !jumpHandler(e.Handler) || e.Sp.Start < heads || t.holdsElse(e.Handler.Stmts[0]) {
			return
		}
		h, s := e.Handler.Sp, e.Handler.Stmts[0]
		if t.comment(e.X.Span().End, h.End) || !t.oneLine(e.X.Span().End, h.Start) || !t.oneLine(s.Span().Start, s.Span().End) {
			return
		}
		tail, _, _ := strings.Cut(t.text[h.End:], "\n")
		if !jumpEndsAt(s, strings.TrimLeft(tail, " \t")) {
			return
		}
		jump := t.text[s.Span().Start:s.Span().End]
		if !t.oneLine(h.Start, h.End) {
			// On lines of its own: only when it fits on the line of the else.
			code := strings.TrimRight(t.text[h.End:t.codeEnd(h.End)], " \t")
			if utf8.RuneCountInString(t.text[t.lineStart(h.Start):h.Start]+jump+code) > MaxLineWidth {
				return
			}
		}
		out = append(out, group{"bare else jump", []edit{{h.Start, h.End, jump}}})
	})
	return out
}

// holdsElse reports whether an else stands in s.
func (t tree) holdsElse(s ast.Stmt) bool {
	toks := t.file.Tokens
	for i := tokAt(toks, s.Span().Start); i < len(toks) && toks[i].Start < s.Span().End; i++ {
		if toks[i].Kind == ast.TokElse {
			return true
		}
	}
	return false
}

// codeEnd is where the code of the line after off ends: at its comment, or
// at the line's end.
func (t tree) codeEnd(off uint32) uint32 {
	toks := t.file.Tokens
	for i := tokAt(toks, off); i < len(toks); i++ {
		if k := toks[i].Kind; k == ast.TokNewline || isComment(k) {
			return toks[i].Start
		}
	}
	return uint32(len(t.text))
}

// jumpEndsAt reports whether the jump s, written without braces, ends before
// tail, the rest of its line: a bare return takes a value that follows, a
// bare break or continue a label.
func jumpEndsAt(s ast.Stmt, tail string) bool {
	if tail == "" || strings.HasPrefix(tail, "//") {
		return true
	}
	switch s := s.(type) {
	case *ast.ReturnStmt:
		return s.Value != nil || strings.IndexByte(")]},{;", tail[0]) >= 0 || strings.HasPrefix(tail, "..")
	case *ast.BreakStmt:
		return s.Label != nil || !isWordByte(tail[0])
	case *ast.ContinueStmt:
		return s.Label != nil || !isWordByte(tail[0])
	}
	return true
}
