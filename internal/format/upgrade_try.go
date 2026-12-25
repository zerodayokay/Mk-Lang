// Why: three or more calls in a row that only pass their errors on read
// better under one `try` than with the word in front of each.
//
// What: tryBlocks, which writes `try { }` around such lines and takes it off
// fewer than minTryLines, tryLine, the lines it takes, and valueTails, those
// it must not.
//
// How: a run is every neighbouring line that could stand in a block, the
// lines of a block already there counted among them, so the result does not
// depend on how the file was grouped before. Comments and blank lines do not
// end a run and stay where they are, but the one above the first line goes
// into the block when another line has its own: then it speaks of the line. A
// line that may be the value of its block (valueTails) is never taken into a
// block nor out of one: a try block has no value.

package format

import (
	"strings"

	"mk/internal/ast"
)

// minTryLines is the shortest run of lines that is written as a block.
const minTryLines = 3

// tryLine is the `try` of a line that a block could cover: a call, or an
// assignment from one, that begins with `try` and binds no name.
func (t tree) tryLine(s ast.Stmt) *ast.UnaryExpr {
	var x ast.Expr
	alone := false
	switch s := s.(type) {
	case *ast.ExprStmt:
		x, alone = s.X, true
	case *ast.AssignStmt:
		x = s.Value
	case *ast.DiscardStmt:
		x = s.Value
	}
	u, ok := x.(*ast.UnaryExpr)
	if !ok || u.Op != ast.TokTry || u.Implicit {
		return nil
	}
	if _, ok := u.X.(*ast.CallExpr); !ok {
		return nil
	}
	start := u.X.Span().Start
	if t.comment(u.Sp.Start, start) || !t.oneLine(u.Sp.Start, start) {
		return nil
	}
	if alone {
		// Without its `try` the call starts the line; a `.Variant`, an if or
		// a match there would be read as another statement.
		switch t.file.Tokens[tokAt(t.file.Tokens, start)].Kind {
		case ast.TokIdent, ast.TokLParen, ast.TokStr, ast.TokRawStr:
		default:
			return nil
		}
	}
	return u
}

// valueTails are the statements that may be the value of a block: the last
// of an else handler, or of an arm of an if or a match, that stands where a
// value may be needed, when it is an expression or a try block that ends in
// one. A function's body has no value (E0805). Whether an else handler gives
// one can depend on types; it is then taken to.
func valueTails(file *ast.File) map[ast.Stmt]bool {
	out := map[ast.Stmt]bool{}
	seen := map[ast.Node]bool{} // constructs whose place is known
	var value func(n ast.Node)
	value = func(n ast.Node) {
		if n == nil {
			return
		}
		seen[n] = true
		switch n := n.(type) {
		case *ast.ElseExpr:
			value(n.Handler)
		case *ast.IfStmt:
			value(n.Then)
			value(n.Else)
		case *ast.MatchStmt:
			for _, a := range n.Arms {
				value(a.Body)
			}
		case *ast.Block:
			if n == nil || len(n.Stmts) == 0 {
				return
			}
			switch s := n.Stmts[len(n.Stmts)-1].(type) {
			case *ast.IfStmt, *ast.MatchStmt:
				value(s)
			case *ast.ExprStmt:
				out[s] = true
			case *ast.Block:
				if s.Try && len(s.Stmts) > 0 {
					_, x := s.Stmts[len(s.Stmts)-1].(*ast.ExprStmt)
					out[s] = x
				}
			}
		}
	}
	inspect(file, func(n ast.Node) {
		switch n := n.(type) {
		case *ast.Block:
			for _, s := range n.Stmts {
				if x, ok := s.(*ast.ExprStmt); ok && !out[s] {
					seen[x.X] = true // its value is dropped
				}
				if !seen[s] {
					statement(s, seen)
				}
			}
		case *ast.IfStmt, *ast.MatchStmt, *ast.ElseExpr:
			if !seen[n] {
				value(n)
			}
		}
	})
	return out
}

// statement marks s, an if or a match that is a statement, and the ifs after
// its elses as seen.
func statement(s ast.Node, seen map[ast.Node]bool) {
	seen[s] = true
	if x, ok := s.(*ast.IfStmt); ok && x.Else != nil {
		statement(x.Else, seen)
	}
}

func tryBlocks(t tree, v Version) []group {
	var out []group
	tails := valueTails(t.file)
	inspect(t.file, func(x ast.Node) {
		b, ok := x.(*ast.Block)
		if !ok || b.Try {
			return
		}
		n := len(b.Stmts)
		if n > 0 && tails[b.Stmts[n-1]] {
			n--
		}
		for i := 0; i < n; {
			j, lines := i, 0
			for j < n {
				if tb, ok := b.Stmts[j].(*ast.Block); ok && tb.Try {
					lines += len(tb.Stmts)
				} else if v.AtLeast(V016) && t.tryLine(b.Stmts[j]) != nil {
					lines++
				} else {
					break
				}
				j++
				if !v.AtLeast(V016) {
					break // a block here is judged alone
				}
			}
			if j == i {
				i++
				continue
			}
			run := b.Stmts[i:j]
			i = j
			if lines < minTryLines {
				if es := t.ungroup(run); len(es) > 0 {
					out = append(out, group{"try block of fewer than 3 lines", es})
				}
			} else if _, one := run[0].(*ast.Block); !one || len(run) > 1 {
				out = append(out, group{"try block", t.regroup(run)})
			}
		}
	})
	return out
}

// ungroup writes the lines of the blocks in run with a `try` each.
func (t tree) ungroup(run []ast.Stmt) []edit {
	var es []edit
	for _, s := range run {
		if b, ok := s.(*ast.Block); ok {
			es = append(es, t.dropOpen(b), t.dropClose(b))
			for _, s := range b.Stmts {
				at := tryOf(s).Sp.Start
				es = append(es, edit{at, at, "try "})
			}
		}
	}
	return es
}

// regroup writes the lines of run as one block. A block at its start keeps
// its opening, and one at its end its closing, with the comments there.
func (t tree) regroup(run []ast.Stmt) []edit {
	var es []edit
	last := len(run) - 1
	for i, s := range run {
		if b, ok := s.(*ast.Block); ok {
			if i > 0 {
				es = append(es, t.dropOpen(b))
			}
			if i < last {
				es = append(es, t.dropClose(b))
			}
			continue
		}
		if i == 0 {
			at := s.Span().Start
			if t.commentedLater(run) {
				at = t.above(s)
			}
			es = append(es, edit{at, at, "try {\n"})
		}
		u := t.tryLine(s)
		es = append(es, edit{u.Sp.Start, u.X.Span().Start, ""})
		if i == last {
			// A comment on the last line stays on it.
			end := t.lineCommentEnd(s.Span().End)
			es = append(es, edit{end, end, "\n}"})
		}
	}
	// The first line is one replacement: `try ` becomes `try {`.
	if len(es) > 1 && es[0].start == es[1].start && es[0].end == es[0].start {
		es[1].ins = es[0].ins
		es = es[1:]
	}
	return es
}

// commentedLater reports whether a line of run after the first has a comment
// above it.
func (t tree) commentedLater(run []ast.Stmt) bool {
	for i, s := range run {
		if i > 0 && t.above(s) != s.Span().Start {
			return true
		}
		if b, ok := s.(*ast.Block); ok {
			for _, s := range b.Stmts {
				if t.above(s) != s.Span().Start {
					return true
				}
			}
		}
	}
	return false
}

// above is the start of the comments that stand on the lines right above s,
// or that of s when there are none.
func (t tree) above(s ast.Stmt) uint32 {
	toks := t.file.Tokens
	start := s.Span().Start
	breaks := 0
	for i := tokAt(toks, start) - 1; i >= 0; i-- {
		switch k := toks[i].Kind; {
		case k == ast.TokNewline:
			breaks += strings.Count(t.text[toks[i].Start:toks[i].End()], "\n")
		case isComment(k):
			if at := toks[i].Start; breaks == 1 && strings.TrimSpace(t.text[t.lineStart(at):at]) == "" {
				start, breaks = at, 0
				continue
			}
			return start
		case k != ast.TokWhitespace:
			return start
		}
	}
	return start
}

// tryOf is the `try` a line of a try block was given by the parser.
func tryOf(s ast.Stmt) *ast.UnaryExpr {
	var x ast.Expr
	switch s := s.(type) {
	case *ast.ExprStmt:
		x = s.X
	case *ast.AssignStmt:
		x = s.Value
	case *ast.DiscardStmt:
		x = s.Value
	}
	return x.(*ast.UnaryExpr)
}

// lineCommentEnd is the end of the comment that follows off on its line, or
// off when none does.
func (t tree) lineCommentEnd(off uint32) uint32 {
	toks := t.file.Tokens
	end := off
	for i := tokAt(toks, off); i < len(toks); i++ {
		switch k := toks[i].Kind; {
		case isComment(k):
			end = toks[i].End()
		case k != ast.TokWhitespace && k != ast.TokTerm:
			return end
		}
	}
	return end
}

// dropOpen deletes `try {` up to the first line of b, or the comment behind
// the brace.
func (t tree) dropOpen(b *ast.Block) edit {
	toks := t.file.Tokens
	i := tokAt(toks, b.Stmts[0].Span().Start)
	for j := i - 1; toks[j].Start > b.Sp.Start; j-- {
		if isComment(toks[j].Kind) {
			i = j
		}
	}
	return edit{b.Sp.Start, toks[i].Start, ""}
}

// dropClose deletes the } of b with its line. A comment behind it goes behind
// b's last line, and keeps its own when that line has one.
func (t tree) dropClose(b *ast.Block) edit {
	toks := t.file.Tokens
	at := b.Sp.End - 1
	i := tokAt(toks, at) - 1
	for toks[i].Kind == ast.TokTerm || toks[i].Kind == ast.TokWhitespace || toks[i].Kind == ast.TokNewline {
		i--
	}
	if t.lineCommentEnd(b.Sp.End) > b.Sp.End {
		if isComment(toks[i].Kind) {
			return edit{at, b.Sp.End, ""}
		}
		return edit{toks[i].End(), b.Sp.End, ""}
	}
	ins := "\n"
	if rest := t.text[b.Sp.End:]; rest == "" || rest[0] == '\n' {
		ins = ""
	}
	return edit{toks[i].End(), b.Sp.End, ins}
}
