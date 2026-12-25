// Why: a failed Assert should say what was asserted and what the two sides
// were, so the first run of a failing test is enough to see the bug.
//
// What: assertCall, which lowers Assert; assertHooks and assertInfo (the
// std.rt hooks); assertText and joinTokens (the condition's text).
//
// How: the block that panics first calls std.rt.AssertSides[T](&site, text,
// &left, &right) when the condition is a comparison, else
// std.rt.AssertText(&site, text), an ordinary direct TermCall in every
// profile, as the trace hooks are (trace.go). Neither returns. The passing
// path is untouched. mono drops both calls in release, where the TermPanic
// behind them reports the location alone, and turns AssertSides into
// AssertText where T has no Format; the evaluator runs them as no-ops. The
// text is built from tokens, never from the bytes between them: a cached body
// outlives an edit of its blanks and comments.

package lower

import (
	"fmt"
	"strings"
	"unicode/utf8"

	"mk/internal/ast"
	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

// assertHooks are std.rt's two hooks, and per type of a compared operand the
// locals the failing blocks of the body share: control never comes back from
// one, so no two use them at once.
type assertHooks struct {
	sides, text types.ItemID
	dest        mir.LocalID
	locals      map[types.TypeID][4]mir.LocalID // left, right, &left, &right
}

// assertInfo looks the hooks up once per body; ok is false where the trace
// has none, or when std.rt does not declare them in the expected shape.
func (bl *builder) assertInfo() (*assertHooks, bool) {
	if bl.assert != nil {
		return bl.assert, bl.assert.text != types.NoItem
	}
	bl.assert = &assertHooks{}
	h, ok := bl.traceInfo()
	if !ok {
		return bl.assert, false
	}
	hook := func(name string, generics int, params ...types.TypeID) types.ItemID {
		id, ok := bl.cfg.Items.ByKey(types.ItemKey("std.rt", name))
		if !ok {
			return types.NoItem
		}
		fd, ok := bl.cfg.Items.Get(id).Decl.(*types.FuncDecl)
		if !ok || len(fd.Sig.Generics) != generics || len(fd.Sig.Params) != len(params) ||
			fd.Sig.Result != types.Void || fd.Sig.Errors != types.EmptyErrors {
			return types.NoItem
		}
		for i, p := range params {
			if fd.Sig.Params[i].Type != p {
				return types.NoItem
			}
		}
		return id
	}
	side := bl.tab.Ref(bl.tab.Param(0))
	text := hook("AssertText", 0, h.siteRef, types.Str)
	sides := hook("AssertSides", 1, h.siteRef, types.Str, side, side)
	if text == types.NoItem || sides == types.NoItem {
		return bl.assert, false
	}
	bl.assert.text, bl.assert.sides = text, sides
	bl.assert.locals = map[types.TypeID][4]mir.LocalID{}
	return bl.assert, true
}

// assertCall lowers Assert(e) at at.
func (bl *builder) assertCall(e ast.Expr, at source.Span) {
	rv := bl.exprConv(e)
	cond := rv.A
	if rv.Kind != mir.RvUse {
		l := bl.newTemp(bl.rvType(rv, e), e.Span())
		bl.assign(bl.b.Place(l), rv, e.Span())
		cond = bl.valueOfTemp(l, e.Span())
	}
	ok, fail := bl.newBlock(), bl.newBlock()
	bl.boolSwitch(cond, ok, fail, at)
	bl.cur = fail
	if bl.open() && !(cond.Kind == mir.OpImm && cond.Bits != 0) {
		bl.assertReport(rv, e, at)
	}
	bl.term(mir.Terminator{Kind: mir.TermPanic, Panic: types.PanicAssert}, at)
	bl.cur = ok
}

// assertReport emits the hook's call in the current, failing block.
func (bl *builder) assertReport(rv mir.Rvalue, e ast.Expr, at source.Span) {
	if !at.File.IsValid() {
		return
	}
	h, ok := bl.assertInfo()
	if !ok {
		return
	}
	args := []mir.Arg{
		{Operand: bl.siteConst(bl.trace, at), Mode: mir.ArgCopy},
		{Operand: bl.strConst([]byte(bl.assertText(e)), at), Mode: mir.ArgCopy},
	}
	fn := mir.FnRef{Item: h.text}
	if t, ok := bl.compared(rv, e); ok {
		ls, ok := h.locals[t]
		if !ok {
			ref := bl.tab.Ref(t)
			for i, lt := range [4]types.TypeID{t, t, ref, ref} {
				ls[i] = bl.hiddenLocal(lt, mir.LocalTemp, at)
			}
			h.locals[t] = ls
		}
		fn = mir.FnRef{Item: h.sides, Args: bl.b.AddGenericArgs(types.TypeArg(t))}
		for i, op := range [2]mir.Operand{rv.A, rv.B} {
			// At e's span, the comparison's own: a read that borrow refuses is
			// then reported once.
			bl.assign(bl.b.Place(ls[i]), use(op), e.Span())
			bl.assign(bl.b.Place(ls[i+2]), mir.Rvalue{Kind: mir.RvRef, Borrow: mir.Shared, Place: bl.b.Place(ls[i]), Type: bl.tab.Ref(t)}, at)
			args = append(args, mir.Arg{Operand: mir.Copy(bl.b.Place(ls[i+2])), Mode: mir.ArgCopy})
		}
	}
	if h.dest == 0 {
		h.dest = bl.hiddenLocal(types.Void, mir.LocalTemp, at)
	}
	next := bl.newBlock()
	bl.term(mir.Terminator{Kind: mir.TermCall, Callee: mir.Callee{Kind: mir.CallDirect, Fn: fn},
		Args: bl.b.AddArgs(args...), Dest: bl.b.Place(h.dest), Target: next, Spawn: mir.NoLocal}, at)
	bl.cur = next
}

// compared is the operands' type when e is a comparison as written and rv
// compares its two sides, which can be read again. A call or a test may
// lower to a comparison too, of values the source does not name.
func (bl *builder) compared(rv mir.Rvalue, e ast.Expr) (types.TypeID, bool) {
	if b, ok := unparen(e).(*ast.BinaryExpr); !ok || !isCompare(b.Op) {
		return types.NoType, false
	}
	if rv.Kind != mir.RvBinary || !rv.Bin.IsCompare() || rv.A.Kind == mir.OpMove || rv.B.Kind == mir.OpMove {
		return types.NoType, false
	}
	t := bl.b.OperandType(rv.A)
	return t, t != types.NoType && t == bl.b.OperandType(rv.B)
}

// maxAssertText is the longest text a report shows, "..." aside.
const maxAssertText = 120

// assertText is e on one line, cut at maxAssertText bytes.
func (bl *builder) assertText(e ast.Expr) string {
	f := bl.in.File()
	src := bl.cfg.Sources.File(f.Span().File)
	if src == nil {
		return "..."
	}
	s := joinTokens(f.Tokens, src.Contents(), e.Span())
	if len(s) <= maxAssertText {
		return s
	}
	n := maxAssertText
	for !utf8.RuneStart(s[n]) {
		n--
	}
	return s[:n] + "..."
}

// joinTokens spells the tokens of span with the blanks mk fmt writes, a
// braced part of more than one line as { ... }.
func joinTokens(toks []ast.Token, text string, span source.Span) string {
	lo, hi := 0, len(toks)
	for lo < hi {
		if m := (lo + hi) / 2; toks[m].Start < span.Start {
			lo = m + 1
		} else {
			hi = m
		}
	}
	var ts []ast.Token
	for _, t := range toks[lo:] {
		if t.Start >= span.End || t.Kind == ast.TokEOF {
			break
		}
		if !t.Kind.IsTrivia() {
			ts = append(ts, t)
		}
	}
	var b strings.Builder
	prev, prefix := ast.TokEOF, false // prefix: prev is an operator before its operand
	for i := 0; i < len(ts); i++ {
		t := ts[i]
		if t.Kind == ast.TokTerm {
			continue
		}
		word := t.Text(text)
		if strings.Contains(word, "\n") {
			word = word[:min(3, strings.IndexByte(word, '\n'))] + "..."
		}
		if b.Len() > 0 && spaced(prev, prefix, t.Kind) {
			b.WriteByte(' ')
		}
		if end, lines := braced(ts, i); lines {
			b.WriteString("{ ... }")
			i, prev, prefix = end, ast.TokRBrace, false
			continue
		}
		b.WriteString(visible(word))
		prefix = (!prev.CanEndStatement() || prev == ast.TokReturn) && prefixOp(t.Kind)
		prev = t.Kind
		if b.Len() > 2*maxAssertText {
			break
		}
	}
	return b.String()
}

// visible is word with each character a terminal acts on instead of showing
// it written as \u{..}: std.rt's Side.Unseen (std/rt/assert.mk) picks the same.
func visible(word string) string {
	var b strings.Builder
	for _, r := range word {
		switch {
		case r >= 0x80 && r < 0xA0, r == 0x61C, r == 0x200E, r == 0x200F, r >= 0x2028 && r <= 0x202E, r >= 0x2066 && r <= 0x2069:
			fmt.Fprintf(&b, "\\u{%x}", r)
		default:
			b.WriteRune(r)
		}
	}
	return b.String()
}

// braced reports the index of the } that closes a { at ts[i], and whether
// more than one line stands between them (a statement end that no } follows).
func braced(ts []ast.Token, i int) (end int, lines bool) {
	if ts[i].Kind != ast.TokLBrace {
		return i, false
	}
	depth := 0
	for j := i; j < len(ts); j++ {
		switch ts[j].Kind {
		case ast.TokLBrace:
			depth++
		case ast.TokRBrace:
			if depth--; depth == 0 {
				return j, lines
			}
		case ast.TokTerm:
			lines = lines || j+1 < len(ts) && ts[j+1].Kind != ast.TokRBrace
		}
	}
	return i, false
}

func isCompare(k ast.TokenKind) bool {
	switch k {
	case ast.TokEqEq, ast.TokNotEq, ast.TokLt, ast.TokLtEq, ast.TokGt, ast.TokGtEq:
		return true
	}
	return false
}

func prefixOp(k ast.TokenKind) bool {
	switch k {
	case ast.TokMinus, ast.TokBang, ast.TokTilde, ast.TokAmp, ast.TokStar, ast.TokAmpAmp, ast.TokQuestion:
		return true
	}
	return false
}

// spaced reports whether a blank stands between a token of kind a and one of
// kind b; prefix says a is an operator written before its operand.
func spaced(a ast.TokenKind, prefix bool, b ast.TokenKind) bool {
	switch b {
	case ast.TokComma, ast.TokRParen, ast.TokRBracket, ast.TokColon, ast.TokSemi:
		return false
	case ast.TokDotDot:
		if a != ast.TokComma {
			return false // a range; else a struct's ..zero
		}
	case ast.TokIdent:
		if a == ast.TokRBracket {
			return false // an array type: [8]u8
		}
	case ast.TokDot:
		if a.CanEndStatement() {
			return false // a member; else a variant, as in c == .Red
		}
	case ast.TokLParen, ast.TokLBracket:
		if a.CanEndStatement() && a != ast.TokReturn || a == ast.TokFn {
			return false // a call, an index
		}
	}
	switch a {
	case ast.TokLParen, ast.TokLBracket, ast.TokDot, ast.TokDotDot, ast.TokDollar:
		return false
	}
	return !prefix
}
