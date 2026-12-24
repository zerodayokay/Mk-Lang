// Why: a keyword used as a name is one mistake, however often the name is
// used, and its repair must rename the declaration and every use of it. A
// rename that misses a use leaves a program that means something else or does
// not parse.
//
// What: kwName and kwRole, the keywords read as names; localKeyword,
// keywordNameAhead, keywordStmt and keywordOperand, which decide where a
// keyword is one; kwItem with endKeywordItem and reportKeywordNames, the
// E0102s of a file; and freshName and freshLocal, the names they offer.
//
// How: a keyword the item declares as a local is a name at an operand
// wherever the token after it cannot continue the keyword's own production.
// Once the file is read, each such keyword gets one E0102. Its rename is
// proven only when the declaration has no syntax error and every token of
// that spelling in it is a use renamed, another kind of name, or certainly
// the keyword. Otherwise the rename is an alternative that says why and
// where the spelling stands.

package syntax

import (
	"strings"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/source"
)

// kwRole is what a keyword read as a name stands for.
type kwRole uint8

const (
	// kwOther names an item, a field, a member, a label or a path's step: its
	// declaration, if there is one, is not a local of the item.
	kwOther kwRole = iota
	// kwUse is a use of a local or parameter.
	kwUse
	// kwDecl declares a local or parameter.
	kwDecl
	// kwBind is a pattern's shorthand: a field and a local of its name.
	kwBind
)

// kwName is a keyword read as a name.
type kwName struct {
	text string
	span source.Span
	role kwRole
	// declares: the name is declared here, so a free one may replace it. Any
	// other must be what its declaration is renamed to.
	declares bool
}

// keywordAsName queues the current token, a keyword where a name is required
// or meant, for E0102; the caller then reads it as an Ident.
func (p *parser) keywordAsName(role kwRole) {
	t := p.tok()
	text := p.tokText(t)
	if i, ok := p.kwAt[t.Start]; ok {
		p.kwNames[i].role = max(p.kwNames[i].role, role)
	} else {
		if p.kwAt == nil {
			p.kwAt = map[uint32]int{}
		}
		p.kwAt[t.Start] = len(p.kwNames)
		p.kwNames = append(p.kwNames, kwName{text: text, span: t.Span(p.file), role: role})
	}
	if role >= kwDecl {
		p.declareKeyword(text)
	}
}

func (p *parser) declareKeyword(text string) {
	if p.kwLocals == nil {
		p.kwLocals = map[string]bool{}
	}
	p.kwLocals[text] = true
}

// kwRole corrects the role of the keyword name at sp, once the tokens after
// it have shown what it is; any other span is no keyword and is left alone.
func (p *parser) kwRole(sp source.Span, role kwRole) {
	if i, ok := p.kwAt[sp.Start]; ok && p.kwNames[i].role != kwDecl {
		p.kwNames[i].role = role
		if role == kwBind {
			p.declareKeyword(p.kwNames[i].text)
		}
	}
}

// keywordOperand reads the current keyword as a name. The lexer ends no
// statement at a newline after a keyword, so one that ends its line stands
// for the statement's Term.
func (p *parser) keywordOperand(role kwRole) *ast.Ident {
	p.keywordAsName(role)
	at := p.p
	id := p.ident()
	if p.lineEnd() && p.openerAt(at) == ast.TokLBrace {
		p.softTerm = true
	}
	return id
}

// keywordNameAhead is true when the keyword at the current token, which
// starts no expression, is followed by a token that makes it a name.
func (p *parser) keywordNameAhead() bool {
	switch p.peekKind(1) {
	case ast.TokColonEq, ast.TokColon, ast.TokAssign, ast.TokComma, ast.TokRParen, ast.TokRBracket,
		ast.TokDot, ast.TokLParen, ast.TokTerm:
		return true
	}
	return binPrec(p.peekKind(1)) != 0
}

// localKeyword is true at an operand that is a keyword the item has declared
// as a local, where the next token rules the keyword's own production out:
// it ends an operand or continues one, and starts none. `if`, `match`, `try`
// and `mut` take an operand, so a token that may also start one leaves them
// keywords, as `fn (` and `quote {` stay literals. A `{` opens the body of
// the head being read.
func (p *parser) localKeyword() bool {
	k := p.kind()
	if !k.IsKeyword() || !p.kwLocals[p.curText()] {
		return false
	}
	prefix := k == ast.TokIf || k == ast.TokMatch || k == ast.TokTry || k == ast.TokMut
	next := p.peekKind(1)
	if p.lineEndAt(1) && p.openerAt(p.p) == ast.TokLBrace {
		return !prefix || !startsOperand(next) && next != ast.TokIf && next != ast.TokMatch
	}
	switch next {
	case ast.TokLBrace:
		return p.inHead && k != ast.TokQuote
	case ast.TokLParen:
		return !prefix && k != ast.TokFn
	case ast.TokMinus, ast.TokStar, ast.TokAmp, ast.TokAmpAmp, ast.TokLBracket:
		return !prefix
	case ast.TokDot:
		return p.peekKind(2) == ast.TokIdent || p.peekKind(2).IsKeyword()
	case ast.TokColonEq, ast.TokColon, ast.TokComma, ast.TokRParen, ast.TokRBracket, ast.TokRBrace, ast.TokTerm,
		ast.TokDotDot, ast.TokQuestion, ast.TokElse, ast.TokSemi, ast.TokArrow, ast.TokColonColon:
		return true
	case ast.TokIdent:
		return p.peekWord(1, "as")
	}
	return next.IsAssignOp() || binPrec(next) != 0
}

// keywordStmt is true at a statement that starts with a keyword the item has
// declared as a local and that no keyword starts: one that assigns to it,
// takes a member of it, or is it alone, the value of its block. `return`,
// `break` and `continue` do stand alone.
func (p *parser) keywordStmt() bool {
	if !p.kind().IsKeyword() || !p.kwLocals[p.curText()] {
		return false
	}
	k1, k2 := p.peekKind(1), p.peekKind(2)
	alone := (k1 == ast.TokTerm || k1 == ast.TokRBrace) && !p.kind().CanEndStatement()
	return alone || k1.IsAssignOp() || k1 == ast.TokDot && (k2 == ast.TokIdent || k2.IsKeyword())
}

// openerAt is the bracket the significant token i stands in, TokLBrace at the
// top level. As in the lexer, a newline ends a statement only there.
func (p *parser) openerAt(i int) ast.TokenKind {
	if p.openers == nil {
		p.openers = make([]ast.TokenKind, len(p.sig))
		var stack []ast.TokenKind
		for j, ti := range p.sig {
			k := p.toks[ti].Kind
			switch k {
			case ast.TokRParen, ast.TokRBracket, ast.TokRBrace:
				stack = popTo(stack, openerOf(k))
			}
			p.openers[j] = ast.TokLBrace
			if len(stack) > 0 {
				p.openers[j] = stack[len(stack)-1]
			}
			switch k {
			case ast.TokLParen, ast.TokLBracket, ast.TokLBrace:
				stack = append(stack, k)
			}
		}
	}
	return p.openers[i]
}

// kwMark is how many syntax errors and habits the parser had met.
type kwMark struct{ errs, hits int }

func (p *parser) kwMark() kwMark { return kwMark{errs: p.errs, hits: len(p.hits)} }

// kwItem is one item of the file: its tokens [first, end) and the keywords
// read as names in them.
type kwItem struct {
	names      []kwName
	at         map[uint32]int
	first, end uint32
	// broken: a syntax error was met in the item. habit: another language's
	// form was, whose words were not all read.
	broken, habit bool
	// loose: the item reads as a statement too, so it may belong to the body
	// before it, as one with a syntax error may.
	loose bool
}

// endKeywordItem records the item [first, end) read since from.
func (p *parser) endKeywordItem(first, end uint32, from kwMark, loose bool) {
	it := kwItem{names: p.kwNames, at: p.kwAt, first: first, end: end, loose: loose,
		broken: p.errs > from.errs, habit: len(p.hits) > from.hits}
	p.kwNames, p.kwAt, p.kwLocals = nil, nil, nil
	p.kwItems = append(p.kwItems, it)
}

// reportKeywordNames reports the keyword names of every item. Each keyword
// declared as a local or parameter gets one E0102 with the rename, its uses
// folded into it; every other keyword name gets its own, with the rename as an
// alternative.
func (p *parser) reportKeywordNames() {
	member := map[string]bool{} // the keywords the file declares as a field
	for _, it := range p.kwItems {
		for _, k := range it.names {
			member[k.text] = member[k.text] || k.declares && k.role != kwDecl
		}
	}
	for i, it := range p.kwItems {
		folded := map[string]bool{}
		for _, k := range it.names {
			if k.role != kwDecl || folded[k.text] {
				continue
			}
			folded[k.text] = true
			p.reportKeywordLocal(i, k)
		}
		for _, k := range it.names {
			if folded[k.text] && k.role != kwOther {
				continue
			}
			name := k.text + "_"
			if member[k.text] { // the field and its uses get one name
				name = p.freshName(k.text)
			}
			p.keywordDiag(k).Alt("rename it to `" + name + "`")
		}
	}
	p.kwItems = nil
}

func (p *parser) keywordDiag(k kwName) *diag.Diagnostic {
	d := diag.New(diag.E0102, k.span, "`"+k.text+"` is a keyword").In(diag.PhaseParse)
	d.Text("name", k.text)
	p.diags = append(p.diags, d)
	return d
}

// reportKeywordLocal reports decl, the first declaration of a keyword-named
// local in item i, with the rename of every declaration and use.
func (p *parser) reportKeywordLocal(i int, decl kwName) {
	it := p.kwItems[i]
	newName := p.freshName(decl.text)
	var edits []diag.Edit
	bound := false
	for _, u := range it.names {
		if u.text == decl.text && u.role != kwOther {
			edits = append(edits, diag.Edit{Span: u.span, Text: newName})
			bound = bound || u.role == kwBind
		}
	}
	unread := p.unreadKeywords(it, decl.text)
	var stray []source.Span
	if !it.broken { // a file of broken items is not read to its end for each
		stray = p.strayKeywords(i, decl.text)
	}
	why := ""
	switch {
	case it.broken || p.unbalanced(it):
		why = "a syntax error in this declaration may hide a use of it"
		if len(unread) > 0 {
			why += "; `" + decl.text + "` also stands at " + p.places(unread)
		}
	case len(unread) > 0:
		why = "`" + decl.text + "` may be the keyword or the name at " + p.places(unread)
	case len(stray) > 0:
		why = "the code after this declaration may belong to it, with uses at " + p.places(stray)
	case bound:
		why = "a pattern takes a field of that name"
	}
	d := p.keywordDiag(decl)
	if why == "" {
		d.Fix(diag.Fix{Class: diag.Proven, Edits: edits, Why: "rename `" + decl.text + "` to `" + newName + "`"})
		return
	}
	var at []source.Span
	for _, e := range edits {
		if e.Span != decl.span {
			at = append(at, e.Span)
		}
	}
	msg := "rename it to `" + newName + "` here"
	if len(at) > 0 {
		msg += " and at " + p.places(at)
	}
	d.Alt(msg + " (not applied: " + why + ")")
}

// unreadKeywords are the tokens of item it spelled text that no production
// read as a name and that may be one all the same.
func (p *parser) unreadKeywords(it kwItem, text string) []source.Span {
	var out []source.Span
	q := 0
	for i := it.first; i < it.end && int(i) < len(p.toks); i++ {
		t := p.toks[i]
		if !t.Kind.IsKeyword() || p.tokText(t) != text {
			continue
		}
		for q < len(p.quotes) && p.quotes[q].End <= i {
			q++
		}
		if q < len(p.quotes) && i >= p.quotes[q].First {
			continue // quoted code has names of its own
		}
		if _, named := it.at[t.Start]; named {
			continue
		}
		if it.broken || it.habit || p.kwUnsure[t.Start] || p.nameOrKeyword(i) {
			out = append(out, t.Span(p.file))
		}
	}
	return out
}

// nameOrKeyword reports whether toks[i], a keyword read as one, would also
// read as a local. That turns on the next token, whatever the keyword: a
// token that continues an operand may follow a name, and one that starts an
// operand may follow the keyword, so the few that do both (`return - x`,
// `defer (x)`, `try [x]`) fit either. So does a line end, unless the keyword
// ends a statement there as a name does, and the end of a block, where a name
// is the block's value (`else { return }`).
//
// Only a keyword that cannot stand for a name there is certain: one that
// follows a whole operand or a signature, and one whose own production has a
// block or a declaration that a name could not have in its place. Had that
// production been incomplete, the item would have a syntax error.
func (p *parser) nameOrKeyword(i uint32) bool {
	j := int(i) + 1
	line, term := false, false
	for j < len(p.toks) && (p.toks[j].Kind.IsTrivia() || p.toks[j].Kind == ast.TokTerm) {
		term = term || p.toks[j].Kind == ast.TokTerm
		line = line || p.toks[j].Kind == ast.TokNewline
		j++
	}
	if j >= len(p.toks) {
		return false
	}
	next := p.toks[j].Kind
	switch k := p.toks[i].Kind; k {
	case ast.TokElse, ast.TokIn, ast.TokIs, ast.TokGo, ast.TokRequires, ast.TokEnsures, ast.TokInvariant:
		return false
	case ast.TokFn, ast.TokQuote, ast.TokFor, ast.TokScope, ast.TokUnsafe, ast.TokVar, ast.TokConst:
		return false
	case ast.TokIf, ast.TokMatch:
		return line
	default:
		if k.CanEndStatement() && next == ast.TokRBrace {
			return true
		}
	}
	starts := startsOperand(next) || next == ast.TokAmpAmp // `&&x` is a reference to a reference
	return !term && (line || starts && continuesOperand(next))
}

// continuesOperand is true for a token that reads on from a whole operand: a
// binary operator or an opener of a call or an index.
func continuesOperand(k ast.TokenKind) bool {
	return binPrec(k) != 0 || k == ast.TokLParen || k == ast.TokLBracket
}

// strayKeywords are the tokens spelled text in what follows item i up to the
// next sound declaration, when there is a syntax error in it: a brace too
// many ends a body early, and the rest of it is read as items.
func (p *parser) strayKeywords(i int, text string) []source.Span {
	var out []source.Span
	broken := false
	for _, it := range p.kwItems[i+1:] {
		if !it.broken && !it.loose {
			break
		}
		broken = broken || it.broken
		for k := it.first; k < it.end && int(k) < len(p.toks); k++ {
			if t := p.toks[k]; t.Kind.IsKeyword() && p.tokText(t) == text {
				out = append(out, t.Span(p.file))
			}
		}
	}
	if !broken {
		return nil
	}
	return out
}

// unbalanced reports whether a lexical error in the item, or a bracket left
// open before its end, makes its tokens or its extent uncertain.
func (p *parser) unbalanced(it kwItem) bool {
	start := p.toks[it.first].Start
	end := uint32(len(p.text))
	if int(it.end) < len(p.toks) {
		end = p.toks[it.end].Start
	}
	if p.openAt != noOffset && p.openAt < end {
		return true
	}
	for _, at := range p.lexAt {
		if at >= start && at < end {
			return true
		}
	}
	return false
}

// maxPlaces bounds the positions an alternative lists.
const maxPlaces = 8

// places lists positions as line:col.
func (p *parser) places(at []source.Span) string {
	var b strings.Builder
	for i, sp := range at {
		if i > 0 {
			b.WriteString(", ")
		}
		if i == maxPlaces {
			b.WriteString("…")
			break
		}
		b.WriteString(p.f.LineCol(sp.Start).String())
	}
	return b.String()
}

// freshName is text plus "_", or "_2", "_3" … when a name of the file is
// that already, ignoring case and underscores as the collision rule does.
func (p *parser) freshName(text string) string {
	name := text + "_"
	for n := 2; p.taken(name); n++ {
		name = text + "_" + itoa(n)
	}
	return name
}

// freshLocal is the name offered for a local, parameter or field declared
// with the universe name or primitive type name text: in snake_case, which
// may do by itself, or else freshName's.
func (p *parser) freshLocal(text string) string {
	low := snake(text)
	if low != text {
		s := p.in.Intern(low)
		if _, kw := ast.Keyword(low); !kw && !source.IsUniverse(s) && !source.IsPrimitiveType(s) && !p.taken(low) {
			return low
		}
	}
	return p.freshName(low)
}

// snake is a PascalCase name in snake_case.
func snake(s string) string {
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c >= 'A' && c <= 'Z' {
			if i > 0 {
				b.WriteByte('_')
			}
			c += 'a' - 'A'
		}
		b.WriteByte(c)
	}
	return b.String()
}

// taken reports whether some name of the file equals name, ignoring case and
// underscores. A PascalCase name counts only where it is declared as a
// local: an item `Type` and a local `type_` stand side by side. So do a universe
// name and `fields_`.
func (p *parser) taken(name string) bool {
	if p.spelled == nil {
		p.spelled = map[string]bool{}
		for i, ti := range p.sig {
			t := p.toks[ti]
			if t.Kind != ast.TokIdent {
				continue
			}
			s := p.tokText(t)
			if sym := p.in.Intern(s); source.IsUniverse(sym) || source.IsPrimitiveType(sym) {
				continue
			}
			if s[0] >= 'A' && s[0] <= 'Z' && !strings.Contains(s, "_") {
				if k := p.toks[p.sig[min(i+1, len(p.sig)-1)]].Kind; k != ast.TokColonEq && k != ast.TokColon {
					continue
				}
			}
			p.spelled[foldName(s)] = true
		}
	}
	return p.spelled[foldName(name)]
}

// foldName is a name without its case and underscores.
func foldName(s string) string { return strings.ToLower(strings.ReplaceAll(s, "_", "")) }
