// Why: `if c { return x }` says one thing and reads best as one line; written
// on three it hides the code around it.
//
// What: guardLine, blockForms (the guards and try blocks of a file),
// openBlocks (a guard on three lines, a try block on lines) and joinGuards
// (a guard on one line when it fits).
//
// How: the line breaks inside a block's braces never change the tokens, so
// this is layout. Every guard is opened first and joined last, after the long
// lines are wrapped, so the form it had in the input leaves no trace.

package format

import (
	"strings"

	"mk/internal/ast"
)

// guardLine is an if with no else whose body is one return, fail, break or
// continue, as the token indexes of its `if`, "{" and "}".
type guardLine struct{ start, open, close int }

// blockForms finds the guards that stand as statements, and the braces of
// the try blocks.
func blockForms(file *ast.File) (guards []guardLine, tryOpen map[int]int) {
	toks := file.Tokens
	tryOpen = map[int]int{}
	inspect(file, func(n ast.Node) {
		b, ok := n.(*ast.Block)
		if !ok {
			return
		}
		if b.Try {
			i := tokAt(toks, b.Sp.Start)
			for toks[i].Kind != ast.TokLBrace {
				i++
			}
			tryOpen[i] = tokAt(toks, b.Sp.End-1)
			return
		}
		for _, s := range b.Stmts {
			if x, ok := s.(*ast.IfStmt); ok && x.Else == nil && jumpHandler(x.Then) {
				guards = append(guards, guardLine{tokAt(toks, x.Sp.Start), tokAt(toks, x.Then.Sp.Start), tokAt(toks, x.Then.Sp.End-1)})
			}
		}
	})
	return guards, tryOpen
}

// openBlocks puts the lines of every try block and the body of every guard
// that starts and ends its line on lines of their own. It returns the "{" of
// those guards, by token index.
func openBlocks(items []item, fs forms) map[int]guardLine {
	if len(fs.guards) == 0 && len(fs.tryOpen) == 0 {
		return nil
	}
	at := make(map[int]int, len(items)) // token index to item index
	for i := range items {
		at[items[i].tok] = i
	}
	breakAt := func(i int) {
		if !isComment(items[i].kind) || strings.HasPrefix(items[i].text, "/*") {
			items[i].nl = max(items[i].nl, 1)
		}
	}
	for open, close := range fs.tryOpen {
		breakAt(at[open] + 1)
		breakAt(at[close])
	}
	out := map[int]guardLine{}
	for _, g := range fs.guards {
		start, open, close := at[g.start], at[g.open], at[g.close]
		starts := start == 0 || items[start].nl > 0
		ends := close+1 == len(items) || items[close+1].nl > 0 || isComment(items[close+1].kind)
		if !starts || !ends || hasCommentIn(items, open, close) {
			continue
		}
		breakAt(open + 1)
		breakAt(close)
		out[g.start] = g
	}
	return out
}

// joinGuards writes each guard on one line when its head and its jump are on
// one line each and all of it fits in MaxLineWidth.
func joinGuards(items []item, guards map[int]guardLine) {
	if len(guards) == 0 {
		return
	}
	type join struct{ open, close int }
	var joins []join
	var stack []open
	var lastSig *item
	at, stmt := 0, 0
	for i := range items {
		it := &items[i]
		if i == 0 || it.nl > 0 {
			var cont bool
			at, cont = indentOf(items, i, stack, lastSig)
			stmt = at
			if cont {
				stmt--
			}
			if g, ok := guards[it.tok]; ok && it.kind == ast.TokIf {
				if open, close, ok := guardFits(items, i, g, at); ok {
					joins = append(joins, join{open, close})
				}
			}
		}
		switch {
		case it.kind == ast.TokLBrace:
			stack = append(stack, open{kind: it.kind, indent: stmt, stmt: stmt})
		case isOpen(it.kind):
			stack = append(stack, open{kind: it.kind, indent: at, stmt: stmt})
		case isClose(it.kind):
			if n := len(stack); n > 0 {
				at, stmt = stack[n-1].indent, stack[n-1].stmt
				stack = stack[:n-1]
			}
		}
		if !isComment(it.kind) {
			lastSig = it
		}
	}
	for _, j := range joins {
		items[j.open+1].nl, items[j.close].nl = 0, 0
	}
}

// guardFits finds the braces of guard g, whose `if` is items[i] at
// indentation at, and reports whether it can stand on one line.
func guardFits(items []item, i int, g guardLine, at int) (open, close int, ok bool) {
	for j := i + 1; j < len(items); j++ {
		switch {
		case items[j].tok == g.close:
			w, multi := lineCodeWidth(items, i, j+1)
			return open, j, !multi && at*len(Indent)+w <= MaxLineWidth
		case items[j].tok == g.open:
			open = j
		case items[j].nl > 0 && j != open+1:
			return 0, 0, false
		}
	}
	return 0, 0, false
}
