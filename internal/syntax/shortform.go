// Why: the short forms of 0.16 (try blocks, `.Variant`, `x is P`, commas in
// an if, names in format holes) each mean exactly what a longer form means;
// the parser gives them the longer form's tree where it can, so later passes
// see little that is new.
//
// What: parseTryBlock, parseDotVariant, parseIs, parseCondList, formatHoles,
// and the lookaheads dotStartsLine and destructureAhead.
//
// How: a try block is a Block marked Try whose lines each get an Implicit
// `try`. A hole's name is an expression hung on the string literal; its span
// comes from the offsets fmtspec.Scan gives, mapped back through the
// literal's escapes.

package syntax

import (
	"bytes"
	"strings"
	"unicode"
	"unicode/utf8"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/fmtspec"
)

// tryLineMsg is the rule of a try block, the message of a line that breaks
// it.
const tryLineMsg = "a line in a `try` block is a call that can fail, or an assignment from one"

// parseTryBlock reads "try" "{" { Line } "}": a Block marked Try, each
// line's call under an Implicit `try`. A handler after it is E1210.
func (p *parser) parseTryBlock() ast.Stmt {
	kw := p.tok()
	p.next()
	b := p.parseBlock()
	b.Try = true
	b.Sp.Start = kw.Start
	for _, s := range b.Stmts {
		p.tryLine(s)
	}
	if !p.tryHandler() && len(b.Stmts) == 0 {
		p.syntaxErr(b.Sp, "an empty `try` block does nothing")
	}
	return b
}

// tryLine puts an Implicit `try` on the call of a try block's line, or
// reports a line that is no call.
func (p *parser) tryLine(s ast.Stmt) {
	var at *ast.Expr
	alt := ""
	switch x := s.(type) {
	case *ast.BadStmt:
		return // reported already
	case *ast.ExprStmt:
		if p.text[x.Sp.Start] == '.' {
			// `try { .A() }`; on a line of its own primary reports the dot.
			p.syntaxErr(s.Span(), "a line cannot start with a dot")
			return
		}
		at = &x.X
	case *ast.DiscardStmt:
		at = &x.Value
	case *ast.AssignStmt:
		at = &x.Value
	case *ast.BindStmt, *ast.DestructureStmt:
		alt = "bind new names outside the block, with their own `try`"
	}
	if at != nil && *at != nil {
		switch e := (*at).(type) {
		case *ast.CallExpr:
			u := &ast.UnaryExpr{Op: ast.TokTry, X: e, Implicit: true}
			p.adopt(u, &u.Base, e.Sp)
			*at = u
			return
		case *ast.BadExpr:
			return
		case *ast.UnaryExpr:
			if e.Op == ast.TokTry {
				alt = "leave this `try` out: the block's covers the line"
			}
		case *ast.ElseExpr:
			alt = "a line with its own handler stands outside the block"
		}
	}
	d := p.syntaxErr(s.Span(), tryLineMsg)
	if d != nil && alt != "" {
		d.Alt(alt)
	}
}

// tryHandler is E1210 for `catch`, `else` or `finally` after a try block; it
// reports whether one stood there.
func (p *parser) tryHandler() bool {
	if p.lineEnd() {
		return false
	}
	if p.atWord("catch") {
		p.catchHabit()
		return true
	}
	if !p.at(ast.TokElse) && !p.atWord("finally") {
		return false
	}
	p.hit(habitHit{code: diag.E1210, at: p.curSpan(),
		msg:  "a `try` block has no handler: its errors go to the caller, who handles them once with `else`",
		alts: []string{"F() else e { … }", "defer"}})
	p.next()
	for !p.at(ast.TokLBrace) && !p.at(ast.TokTerm) && !p.at(ast.TokEOF) {
		p.next()
	}
	if p.at(ast.TokLBrace) {
		p.parseBlock()
	}
	return true
}

// dotStartsLine is true at a "." that starts a statement on a line of its
// own: a method chain broken before the dot, never a `.Variant`.
func (p *parser) dotStartsLine() bool {
	if p.p == 0 {
		return true
	}
	switch p.toks[p.sig[p.p-1]].Kind {
	case ast.TokTerm, ast.TokLBrace, ast.TokRBrace:
		return p.lineEnd()
	}
	return false
}

// parseDotVariant reads "." Name, the enum variant of an expected type.
func (p *parser) parseDotVariant() ast.Expr {
	n := &ast.VariantExpr{}
	p.begin(&n.Base)
	p.next()
	n.Name = p.parseName("a variant name")
	p.finish(n, &n.Base)
	return n
}

// parseIs reads "is" Pattern after the subject x.
func (p *parser) parseIs(x ast.Expr, start uint32) ast.Expr {
	n := &ast.IsExpr{X: x}
	p.beginAt(&n.Base, start)
	p.next()
	n.Pat = p.parsePattern()
	p.finish(n, &n.Base)
	return n
}

// endsTest reports whether the ".." or "_" that ends toks can be the end of the
// pattern of `x is P`: a line may end there, `v := n is 5..`, as it
// may after any value. An expression's range has no such end.
func endsTest(toks []ast.Token) bool {
	depth := 0
	for i := len(toks) - 2; i >= 0; i-- {
		switch k := toks[i].Kind; {
		case k.IsTrivia(), k.IsLiteral():
		case k == ast.TokRParen:
			depth++
		case k == ast.TokLParen:
			if depth--; depth < 0 {
				return false
			}
		case depth > 0:
		case k == ast.TokIs:
			return true
		case k == ast.TokIdent, k == ast.TokUnderscore, k == ast.TokDot, k == ast.TokDotDot, k == ast.TokMinus, k == ast.TokPipe:
		default:
			return false
		}
	}
	return false
}

// typeTestAhead is true at `T is X`: a lone capitalized name, as type
// parameters have and locals never do, before what can be a type.
func (p *parser) typeTestAhead() bool {
	if !p.at(ast.TokIdent) || p.peekKind(1) != ast.TokIs {
		return false
	}
	if r, _ := utf8.DecodeRuneInString(p.curText()); !unicode.IsUpper(r) {
		return false
	}
	k := p.peekKind(2)
	if k == ast.TokIdent {
		switch p.tokText(p.peek(2)) {
		case "none", "true", "false":
			return false
		}
		i := 3
		for p.peekKind(i) == ast.TokDot && p.peekKind(i+1) == ast.TokIdent {
			i += 2
		}
		switch p.peekKind(i) {
		case ast.TokLParen, ast.TokAmpAmp, ast.TokPipePipe:
			return false // `O is some(4)`, `K is Fast && b`: no type goes on so
		}
	}
	return k != ast.TokDot && k != ast.TokDotDot && k != ast.TokMinus && !k.IsLiteral()
}

// parseCond reads Cond = Part { "," Part }; a for head has one part.
func (p *parser) parseCond(forHead bool) ast.Node {
	start := p.curStart()
	first := p.parseCondPart(forHead)
	if !p.at(ast.TokComma) {
		return first
	}
	if forHead {
		p.errHere("a `for` head takes one condition; test the next one in the body")
		p.skipToBrace()
		return first
	}
	n := &ast.CondList{Parts: []ast.Node{first}}
	p.beginAt(&n.Base, start)
	for p.accept(ast.TokComma) {
		if p.at(ast.TokLBrace) {
			p.expected("a condition after `,`")
			break
		}
		n.Parts = append(n.Parts, p.parseCondPart(false))
	}
	p.finish(n, &n.Base)
	for _, x := range n.Parts {
		if t, ok := x.(*ast.IsCond); ok {
			p.syntaxErr(t.Sp, "a type test stands alone in its `if`", "nest an `if` for the other conditions", "to test a constant's value, put the test in parentheses")
		}
	}
	return n
}

// destructureAhead is true inside the brackets of a cover, `T(a: .X) := e`:
// a ":=" follows the bracket that closes the outermost one.
func (p *parser) destructureAhead() bool {
	depth := 0
	for i := 0; ; i++ {
		switch p.peekKind(i) {
		case ast.TokLParen, ast.TokLBracket, ast.TokLBrace:
			depth++
		case ast.TokRParen, ast.TokRBracket, ast.TokRBrace:
			depth--
			if depth < 0 && p.peekKind(i+1) == ast.TokColonEq {
				return true
			}
		case ast.TokTerm:
			if depth <= 0 {
				return false
			}
		case ast.TokEOF:
			return false
		}
	}
}

// formatHoles hangs the names in the holes of a call's format on its string
// literal: the last argument, or the one before a record literal. A string
// that is another argument is no format, though it may be one that is out of
// place: its names are only noted, as those of a hole that does not read are.
func (p *parser) formatHoles(call *ast.CallExpr) {
	k := len(call.Args) - 1
	if k >= 1 {
		if _, ok := call.Args[k].Value.(*ast.RecordLit); ok {
			k--
		}
	}
	if call.RestZero {
		return
	}
	for i, a := range call.Args {
		lit, ok := a.Value.(*ast.BasicLit)
		if !ok || strings.IndexAny(lit.Raw, "{}") < 0 {
			continue
		}
		text, at := stringOffsets(lit.Kind, lit.Raw)
		holes, words, open := fmtspec.Recover(text)
		lit.Holes, lit.HoleWords, lit.HoleOpen = nil, nil, open
		for _, h := range holes {
			if i == k {
				if x := p.holeExpr(lit, at, h); x != nil {
					lit.Holes = append(lit.Holes, x)
					continue
				}
			}
			words = append(words, h.Path[0])
		}
		for _, w := range words {
			lit.HoleWords = append(lit.HoleWords, p.in.Intern(w))
		}
		if len(lit.Holes) > 0 {
			// The literal is higher now than when it was finished.
			p.open++
			p.finishAt(lit, &lit.Base, lit.Sp.End)
		}
	}
}

// holeExpr is the Ident or FieldExpr chain of hole h of lit; nil when the
// name is spelled with escapes and so stands nowhere in the source.
func (p *parser) holeExpr(lit *ast.BasicLit, at []uint32, h fmtspec.Hole) ast.Expr {
	var x ast.Expr
	pos := h.Pos
	first := lit.Sp.Start
	for _, name := range h.Path {
		start, end := at[pos], at[pos]+uint32(len(name))
		if int(end) > len(lit.Raw) || lit.Raw[start:end] != name {
			return nil
		}
		id := &ast.Ident{Name: p.in.Intern(name)}
		p.adopt(id, &id.Base, p.span(lit.Sp.Start+start, lit.Sp.Start+end))
		if x == nil {
			x, first = id, id.Sp.Start
		} else {
			f := &ast.FieldExpr{X: x, Name: id}
			p.adopt(f, &f.Base, p.span(first, id.Sp.End))
			x = f
		}
		pos += len(name) + 1
	}
	return x
}

// stringOffsets is StringValue with, for each byte of the value, the offset
// in raw of what spells it; nil for a literal StringValue refuses.
func stringOffsets(kind ast.TokenKind, raw string) (val []byte, at []uint32) {
	val, ok := StringValue(kind, raw)
	if !ok {
		return nil, nil
	}
	at = make([]uint32, 0, len(val))
	body := func(from, to int, multi bool) {
		for i := from; i < to; {
			next, n := i+1, 1
			if raw[i] == '\\' {
				if multi && raw[i+1] == '"' {
					next = i + 2
				} else {
					var v rune
					v, _, next, _ = decodeEscape(raw[:to], i, false)
					n = utf8.RuneLen(v)
				}
			}
			for ; n > 0; n-- {
				at = append(at, uint32(i))
			}
			i = next
		}
	}
	switch kind {
	case ast.TokStr:
		body(1, len(raw)-1, false)
	case ast.TokRawStr:
		for i := 2; i < len(raw)-1; i++ {
			at = append(at, uint32(i))
		}
	case ast.TokMultiStr:
		i := strings.IndexByte(raw, '\n') + 1
		last := strings.LastIndexByte(raw, '\n') + 1
		indent := len(raw) - 3 - last
		for i < last {
			end := i + strings.IndexByte(raw[i:], '\n')
			if strings.Trim(raw[i:end], " \t") != "" {
				body(i+indent, end, true)
			}
			at = append(at, uint32(end))
			i = end + 1
		}
	default:
		return nil, nil
	}
	if len(at) != len(val) || bytes.IndexAny(val, "{}") < 0 {
		return nil, nil
	}
	return val, at
}
