// Why: mk fmt enforces one deterministic layout for trailing commas and long
// lines (>100 runes) without ever altering statement terminators or tokens
// other than trailing commas inside balanced lists.
//
// What: MaxLineWidth, normalizeAndWrap, stripSingleLineCommas,
// addMultiLineCommas, wrapOnePass, and their bracket and signature helpers.
//
// How: all edits operate on the classified item slice inside balanced `(...)`
// and `[...]` outside `quote { ... }`, `asm(...)`, and `from (...)`.
// stripSingleLineCommas runs before dropEmptyRecords so a redundant trailing
// comma never hides an empty Print record; then addMultiLineCommas and
// wrapOnePass run to a fixed point so nested wraps and added trailing commas
// settle in a single pass. Every added or removed comma is recorded for guard.

package format

import (
	"strings"
	"unicode/utf8"

	"mk/internal/ast"
)

// MaxLineWidth is the maximum code width (in runes, including indentation)
// before a single-line signature header or multi-argument list is wrapped.
const MaxLineWidth = 100

// stripSingleLineCommas removes redundant trailing commas inside single-line
// balanced `(...)` and `[...]` lists and any trailing comma right after
// `..zero` in multi-line lists, recording every removed token index in
// removed for guard.
func stripSingleLineCommas(items *[]item, removed map[int]bool, hasAST bool) {
	in := *items
	match, inQuote, ok := matchBrackets(in)
	if !ok {
		return
	}
	var skip map[int]bool
	for i := range in {
		k := in[i].kind
		if (k != ast.TokLParen && k != ast.TokLBracket) || inQuote[i] {
			continue
		}
		j := match[i]
		if j <= i || isExcludedList(in, i, hasAST) {
			continue
		}
		singleLine := isSingleLineRange(in, i, j)
		last := lastSigIn(in, i+1, j)
		if last < 0 || in[last].kind != ast.TokComma {
			continue
		}
		prev := lastSigIn(in, i+1, last)
		// Never strip a lone comma `(,)` or a doubled comma `(a,,)`.
		if prev < 0 || in[prev].kind == ast.TokComma {
			continue
		}
		if !singleLine {
			// In multi-line lists, strip a trailing comma right after `..zero`
			// so `..zero,` and `..zero` converge to one canonical spelling.
			prev2 := lastSigIn(in, i+1, prev)
			if !(in[prev].kind == ast.TokIdent && in[prev].text == "zero" && prev2 >= 0 && in[prev2].kind == ast.TokDotDot) {
				continue
			}
		}
		if skip == nil {
			skip = map[int]bool{}
		}
		skip[last] = true
		if in[last].tok >= 0 {
			removed[in[last].tok] = true
		}
	}
	if len(skip) == 0 {
		return
	}
	keep := make([]item, 0, len(in)-len(skip))
	carryNL := 0
	for i, it := range in {
		if skip[i] {
			carryNL = max(carryNL, it.nl)
			continue
		}
		if carryNL > 0 {
			it.nl = max(it.nl, carryNL)
			carryNL = 0
		}
		keep = append(keep, it)
	}
	*items = keep
}

// normalizeAndWrap adds trailing commas to multi-line lists and wraps lines
// exceeding MaxLineWidth until a fixed point is reached, recording any
// inserted commas in addedAfter for guard. Without wrap it adds the commas
// only.
func normalizeAndWrap(items *[]item, hasAST, wrap bool) map[int]bool {
	addedAfter := map[int]bool{}
	for {
		addMultiLineCommas(items, addedAfter, hasAST)
		if !wrap || !wrapOnePass(*items, hasAST) {
			break
		}
	}
	return addedAfter
}

// addMultiLineCommas inserts a trailing comma after the last element of every
// multi-line balanced `(...)` or `[...]` list whose closing delimiter starts on
// its own line (`nl > 0`), skipping empty/comments-only lists, `asm(...)`,
// `from (...)`, `quote { ... }`, repeats `[v; n]`, slices `[a..b]`, grouping
// parens, array types `[N]T`, and lists ending in `..`, `..zero` or `...`.
func addMultiLineCommas(items *[]item, addedAfter map[int]bool, hasAST bool) bool {
	in := *items
	match, inQuote, ok := matchBrackets(in)
	if !ok {
		return false
	}
	var insertAfter map[int]bool
	for i := range in {
		k := in[i].kind
		if (k != ast.TokLParen && k != ast.TokLBracket) || inQuote[i] {
			continue
		}
		j := match[i]
		if j <= i || in[j].nl == 0 || isExcludedList(in, i, hasAST) {
			continue
		}
		last, prevSigIdx := -1, -1
		commas := 0
		hasColon, hasSemi, hasDotDot := false, false, false
		for m := i + 1; m < j; m++ {
			it := &in[m]
			if isComment(it.kind) {
				continue
			}
			if isOpen(it.kind) && match[m] > m && match[m] < j {
				prevSigIdx = last
				last = match[m]
				m = match[m]
				continue
			}
			switch it.kind {
			case ast.TokComma:
				commas++
			case ast.TokColon:
				hasColon = true
			case ast.TokSemi:
				hasSemi = true
			case ast.TokDotDot:
				hasDotDot = true
			}
			prevSigIdx = last
			last = m
		}
		if last < 0 || in[last].kind == ast.TokComma || hasSemi {
			continue
		}
		if k == ast.TokLBracket && hasDotDot {
			continue
		}
		if endsInRest(in, last, prevSigIdx) {
			continue
		}
		if !isCommaList(in, match, i, j, commas, hasColon, hasAST) {
			continue
		}
		if in[last].tok < 0 {
			continue
		}
		if insertAfter == nil {
			insertAfter = map[int]bool{}
		}
		insertAfter[last] = true
		addedAfter[in[last].tok] = true
	}
	if len(insertAfter) == 0 {
		return false
	}
	out := make([]item, 0, len(in)+len(insertAfter))
	for i, it := range in {
		out = append(out, it)
		if insertAfter[i] {
			out = append(out, item{kind: ast.TokComma, text: ",", tok: -1, nl: 0})
		}
	}
	*items = out
	return true
}

// wrapOnePass scans items line by line with the same indentation model as
// layout and wraps at most one target per line exceeding MaxLineWidth.
func wrapOnePass(items []item, hasAST bool) bool {
	match, inQuote, ok := matchBrackets(items)
	if !ok {
		return false
	}
	var stack []open
	var braceIsTypeBody []bool
	var lastSig *item
	topDeclIsTypeBody := false
	at, stmt := 0, 0
	braceDepth := 0
	changed := false

	for lineStart := 0; lineStart < len(items); {
		lineEnd := lineStart + 1
		for lineEnd < len(items) && items[lineEnd].nl == 0 {
			lineEnd++
		}
		codeEnd := lineEnd
		for m := lineStart + 1; m < lineEnd; m++ {
			if isComment(items[m].kind) && !strings.HasPrefix(items[m].text, "/*") {
				codeEnd = m
				break
			}
		}

		var cont bool
		at, cont = indentOf(items, lineStart, stack, lastSig)
		stmt = at
		if cont {
			stmt--
		}
		// Track whether a depth-0 declaration opens an interface or impl block.
		if braceDepth == 0 && len(stack) == 0 && !cont && !isComment(items[lineStart].kind) && !isClose(items[lineStart].kind) && items[lineStart].kind != ast.TokLBrace {
			topDeclIsTypeBody = startsInterfaceOrImpl(items, lineStart, codeEnd)
		}

		braceDepthAtStart := braceDepth
		inInterfaceOrImpl := braceDepth == 1 && len(braceIsTypeBody) == 1 && braceIsTypeBody[0]
		inOpenList := len(stack) > 0 && stack[len(stack)-1].kind != ast.TokLBrace
		inOpenBracket := len(stack) > 0 && stack[len(stack)-1].kind == ast.TokLBracket
		width, hasMulti := lineCodeWidth(items, lineStart, codeEnd)
		totalWidth := at*len(Indent) + width

		// Advance layout state across the line before mutating nl inside it.
		for m := lineStart; m < lineEnd; m++ {
			it := &items[m]
			if m > lineStart && isComment(it.kind) && !strings.HasPrefix(it.text, "/*") {
				break
			}
			switch {
			case it.kind == ast.TokLBrace:
				stack = append(stack, open{kind: it.kind, indent: stmt, stmt: stmt})
				if braceDepth == 0 {
					braceIsTypeBody = append(braceIsTypeBody, topDeclIsTypeBody)
				} else {
					braceIsTypeBody = append(braceIsTypeBody, false)
				}
				braceDepth++
			case isOpen(it.kind):
				stack = append(stack, open{kind: it.kind, indent: at, stmt: stmt})
			case isClose(it.kind):
				if n := len(stack); n > 0 {
					closed := stack[n-1]
					at, stmt = closed.indent, closed.stmt
					stack = stack[:n-1]
					if closed.kind == ast.TokLBrace && braceDepth > 0 {
						braceDepth--
						if len(braceIsTypeBody) > 0 {
							braceIsTypeBody = braceIsTypeBody[:len(braceIsTypeBody)-1]
						}
						if braceDepth == 0 {
							topDeclIsTypeBody = false
						}
					}
				}
			}
			if !isComment(it.kind) {
				lastSig = it
			}
		}

		if !hasMulti && totalWidth > MaxLineWidth {
			wrapped := false
			if (braceDepthAtStart == 0 || inInterfaceOrImpl) && !inOpenList && !cont {
				if o, c, ok := findSignatureParams(items, match, inQuote, lineStart, codeEnd, hasAST); ok {
					if wrapSignatureParams(items, match, o, c) {
						wrapped = true
						changed = true
					}
				}
			}
			if !wrapped && !inOpenBracket {
				if wrapBestList(items, match, inQuote, lineStart, codeEnd, hasAST) {
					changed = true
				}
			}
		}

		lineStart = lineEnd
	}
	return changed
}

// startsInterfaceOrImpl reports whether the depth-0 line starting at start
// declares an `interface` or `impl` block.
func startsInterfaceOrImpl(items []item, start, end int) bool {
	k := start
	if k < end && items[k].kind == ast.TokExport {
		k++
	}
	if k < end && items[k].kind == ast.TokUnsafe {
		k++
	}
	return k < end && (items[k].kind == ast.TokInterface || items[k].kind == ast.TokImpl)
}

// lineCodeWidth returns the rune width of items[start:end] as layout renders it,
// and whether any item contains a newline.
func lineCodeWidth(items []item, start, end int) (int, bool) {
	w := 0
	var prev *item
	for i := start; i < end; i++ {
		it := &items[i]
		if strings.Contains(it.text, "\n") {
			return 0, true
		}
		if prev != nil && (space(prev, it) || fuses(prev, it)) {
			w++
		}
		w += utf8.RuneCountInString(it.text)
		prev = it
	}
	return w, false
}

// matchBrackets pairs every balanced (), [] and {} in items and marks items
// inside `quote { ... }`. ok is false when brackets are unbalanced or mismatched.
func matchBrackets(items []item) (match []int, inQuote []bool, ok bool) {
	match = make([]int, len(items))
	for i := range match {
		match[i] = -1
	}
	inQuote = make([]bool, len(items))
	type frame struct {
		idx   int
		kind  ast.TokenKind
		quote bool
	}
	var stack []frame
	quoteDepth := 0
	var prevSig *item
	for i := range items {
		it := &items[i]
		if quoteDepth > 0 {
			inQuote[i] = true
		}
		if isComment(it.kind) {
			continue
		}
		switch it.kind {
		case ast.TokLParen, ast.TokLBracket, ast.TokLBrace:
			q := it.kind == ast.TokLBrace && prevSig != nil && prevSig.kind == ast.TokQuote
			if q {
				quoteDepth++
				inQuote[i] = true
			}
			stack = append(stack, frame{idx: i, kind: it.kind, quote: q})
		case ast.TokRParen, ast.TokRBracket, ast.TokRBrace:
			if len(stack) == 0 || !bracketsMatch(stack[len(stack)-1].kind, it.kind) {
				return nil, nil, false
			}
			top := stack[len(stack)-1]
			stack = stack[:len(stack)-1]
			match[top.idx] = i
			match[i] = top.idx
			if top.quote {
				quoteDepth--
			}
		}
		prevSig = it
	}
	if len(stack) != 0 {
		return nil, nil, false
	}
	return match, inQuote, true
}

func bracketsMatch(open, close ast.TokenKind) bool {
	return (open == ast.TokLParen && close == ast.TokRParen) ||
		(open == ast.TokLBracket && close == ast.TokRBracket) ||
		(open == ast.TokLBrace && close == ast.TokRBrace)
}

// isExcludedList reports whether the `(` or `[` at i belongs to `asm(...)` or
// `from (...)`, which are never comma-normalized or auto-wrapped.
func isExcludedList(items []item, i int, hasAST bool) bool {
	if items[i].asm || items[i].flowParen {
		return true
	}
	if items[i].kind != ast.TokLParen {
		return false
	}
	prev := prevSigIndex(items, i)
	if prev < 0 {
		return false
	}
	if items[prev].kind == ast.TokAsm {
		return true
	}
	if hasAST {
		return false
	}
	if items[prev].kind == ast.TokIdent && items[prev].text == "from" {
		if pp := prevSigIndex(items, prev); pp >= 0 && items[pp].kind == ast.TokDot {
			return false
		}
		return true
	}
	return false
}

func isSingleLineRange(items []item, open, close int) bool {
	for k := open + 1; k <= close; k++ {
		if items[k].nl > 0 {
			return false
		}
		if k < close && strings.Contains(items[k].text, "\n") {
			return false
		}
	}
	return true
}

func lastSigIn(items []item, start, end int) int {
	for k := end - 1; k >= start; k-- {
		if !isComment(items[k].kind) {
			return k
		}
	}
	return -1
}

func prevSigIndex(items []item, i int) int {
	for k := i - 1; k >= 0; k-- {
		if !isComment(items[k].kind) {
			return k
		}
	}
	return -1
}

// endsInRest reports whether the last element at last (preceded by prevSigIdx)
// is `..`, `..zero` or `...`.
func endsInRest(items []item, last, prevSigIdx int) bool {
	switch items[last].kind {
	case ast.TokDotDot, ast.TokEllipsis:
		return true
	case ast.TokIdent:
		return items[last].text == "zero" && prevSigIdx >= 0 && items[prevSigIdx].kind == ast.TokDotDot
	}
	return false
}

// isCommaList reports whether balanced items[i..j] (already known to be
// non-empty and not excluded/repeat/slice/rest) accepts a trailing comma.
func isCommaList(items []item, match []int, i, j, commas int, hasColon, hasAST bool) bool {
	if items[i].kind == ast.TokLParen && !isParenList(items, i, j, hasAST) {
		return false
	}
	if commas >= 1 {
		return true
	}
	if items[i].kind == ast.TokLBracket {
		return items[j].typeClose && !isArrayTypeBracket(items, match, j)
	}
	// Single-item `(...)` with no comma: accept when named (`name: val` /
	// `name: Type`) or immediately attached to a call/signature/fn opener.
	if hasColon {
		return true
	}
	return isPrefixedParenList(items, i, hasAST)
}

// isParenList reports whether items[i..j] (a `(`..`)` pair) can be a comma-
// separated list (call, signature, fn params, record lit/type/pat) rather than
// a grouping ParenExpr or ParenType such as `(fn(...): T from a, b)`.
func isParenList(items []item, i, j int, hasAST bool) bool {
	if isPrefixedParenList(items, i, hasAST) {
		return true
	}
	// An un-prefixed `(...)` is a record literal, type or pattern only when it
	// starts with `name:` or `name,`.
	k1 := nextSigIn(items, i+1, j)
	if k1 < 0 || (items[k1].kind != ast.TokIdent && !items[k1].kind.IsKeyword()) {
		return false
	}
	k2 := nextSigIn(items, k1+1, j)
	if k2 < 0 {
		return false
	}
	return items[k2].kind == ast.TokColon || items[k2].kind == ast.TokComma
}

func nextSigIn(items []item, start, end int) int {
	for k := start; k < end; k++ {
		if !isComment(items[k].kind) {
			return k
		}
	}
	return -1
}

// isPrefixedParenList reports whether `(` at i is directly attached (no
// newline) to a call, signature, fn or test opener that accepts a comma list.
func isPrefixedParenList(items []item, i int, hasAST bool) bool {
	if items[i].nl > 0 {
		return false
	}
	prev := prevSigIndex(items, i)
	if prev < 0 {
		return false
	}
	for k := prev + 1; k <= i; k++ {
		if items[k].nl > 0 {
			return false
		}
	}
	switch items[prev].kind {
	case ast.TokFn, ast.TokRParen, ast.TokRBrace:
		return true
	case ast.TokRBracket:
		return !items[prev].typeClose
	case ast.TokStr, ast.TokRawStr, ast.TokMultiStr:
		p2 := prevSigIndex(items, prev)
		return p2 >= 0 && items[p2].kind == ast.TokTest
	case ast.TokIdent:
		if pp := prevSigIndex(items, prev); pp >= 0 && items[pp].kind == ast.TokDot {
			return true
		}
		if items[prev].text == "from" {
			return hasAST && !items[i].flowParen
		}
		switch items[prev].text {
		case "some", "ok", "err", "align", "packed", "asm", "fuel":
			return false
		}
		return true
	}
	return false
}

// isArrayTypeBracket reports whether the closing `]` at j belongs to an array
// type `[N]T` (or nested `[N][M]T`), where a trailing comma is a syntax error.
func isArrayTypeBracket(items []item, match []int, j int) bool {
	k := nextSigIn(items, j+1, len(items))
	for k >= 0 && !items[k].term && items[k].kind == ast.TokLBracket {
		c := match[k]
		if c <= k {
			return false
		}
		k = nextSigIn(items, c+1, len(items))
	}
	if k < 0 || items[k].term {
		return false
	}
	switch items[k].kind {
	case ast.TokQuestion, ast.TokAmp, ast.TokAmpAmp, ast.TokStar, ast.TokMut, ast.TokFn, ast.TokLParen:
		return true
	case ast.TokIdent:
		// `[1] section ".x"` is an array literal with a section clause, not a type.
		if items[k].text == "section" {
			n := nextSigIn(items, k+1, len(items))
			if n >= 0 && !items[n].term && (items[n].kind == ast.TokStr || items[n].kind == ast.TokRawStr) {
				return false
			}
		}
		return true
	}
	return false
}

// findSignatureParams returns the `(` and `)` indices of a single-line
// function, method or extern signature header on items[lineStart:codeEnd].
func findSignatureParams(items []item, match []int, inQuote []bool, lineStart, codeEnd int, hasAST bool) (int, int, bool) {
	k := lineStart
	if k >= codeEnd || isComment(items[k].kind) || isClose(items[k].kind) {
		return -1, -1, false
	}
	if items[k].kind == ast.TokExport {
		k++
	}
	if k >= codeEnd {
		return -1, -1, false
	}
	if items[k].kind == ast.TokExtern {
		k++
		if k < codeEnd && items[k].kind == ast.TokVar {
			return -1, -1, false
		}
	}
	if k >= codeEnd || items[k].kind != ast.TokIdent {
		return -1, -1, false
	}
	for m := k; m < codeEnd; m++ {
		switch items[m].kind {
		case ast.TokStruct, ast.TokEnum, ast.TokType, ast.TokInterface, ast.TokImpl:
			return -1, -1, false
		case ast.TokLParen:
			if m > k && (items[m-1].text == "packed" || items[m-1].text == "align") {
				if c := match[m]; c > m && c < codeEnd {
					m = c
					continue
				}
			}
			m = codeEnd
		}
	}
	for k+1 < codeEnd && items[k].kind == ast.TokIdent && items[k+1].kind == ast.TokIdent {
		k++
	}
	if k >= codeEnd || items[k].kind != ast.TokIdent {
		return -1, -1, false
	}
	k++
	if k < codeEnd && items[k].kind == ast.TokLBracket {
		c := match[k]
		if c <= k || c >= codeEnd {
			return -1, -1, false
		}
		k = c + 1
	}
	if k < codeEnd && items[k].kind == ast.TokDot {
		k++
		if k >= codeEnd || items[k].kind != ast.TokIdent {
			return -1, -1, false
		}
		k++
		if k < codeEnd && items[k].kind == ast.TokLBracket {
			c := match[k]
			if c <= k || c >= codeEnd {
				return -1, -1, false
			}
			k = c + 1
		}
	}
	if k >= codeEnd || items[k].kind != ast.TokLParen || inQuote[k] || items[k].flowParen || isExcludedList(items, k, hasAST) {
		return -1, -1, false
	}
	c := match[k]
	if c <= k || c >= codeEnd {
		return -1, -1, false
	}
	return k, c, true
}

// wrapSignatureParams expands a single-line signature parameter list `items[o..c]`
// to one parameter per line when it has >= 1 parameter and no interior comments.
func wrapSignatureParams(items []item, match []int, o, c int) bool {
	if !isSingleLineRange(items, o, c) || hasCommentIn(items, o+1, c) {
		return false
	}
	if lastSigIn(items, o+1, c) < 0 {
		return false // empty parameter list ()
	}
	splits := paramSplitCommas(items, match, o, c)
	items[o+1].nl = 1
	for _, cm := range splits {
		if items[cm+1].nl == 0 {
			items[cm+1].nl = 1
		}
	}
	items[c].nl = 1
	return true
}

// paramSplitCommas returns the top-level comma indices inside parameter list
// items[o..c] that separate parameters (keeping multi-target `into a, b` on
// the same parameter line).
func paramSplitCommas(items []item, match []int, o, c int) []int {
	var splits []int
	inInto := false
	for k := o + 1; k < c; k++ {
		if isOpen(items[k].kind) && match[k] > k && match[k] < c {
			k = match[k]
			continue
		}
		if items[k].kind == ast.TokIdent && items[k].text == "into" && k+1 < c && items[k+1].kind != ast.TokColon {
			inInto = true
			continue
		}
		if items[k].kind == ast.TokComma && k+1 < c {
			if inInto && isIntoContinuation(items, k+1, c, nil) {
				continue
			}
			splits = append(splits, k)
			inInto = false
		}
	}
	return splits
}

// declaredParamNames returns the set of top-level `ident:` parameter names in
// items[o+1:c] so `fn(...)` type parameter lists never mistake an unnamed type
// following an `into` clause for an `into` target.
func declaredParamNames(items []item, match []int, o, c int) map[string]bool {
	out := map[string]bool{}
	for k := o + 1; k < c; k++ {
		if isOpen(items[k].kind) && match[k] > k && match[k] < c {
			k = match[k]
			continue
		}
		if items[k].kind == ast.TokIdent && k+1 < c && items[k+1].kind == ast.TokColon {
			out[items[k].text] = true
		}
	}
	return out
}

// isIntoContinuation reports whether items[k] (just after a comma inside a
// parameter's `into` clause) continues the target list (`a`, `a.b`) rather than
// starting the next parameter (`b: T`, `const`, `var`, `...`, or an unnamed
// type in a `fn(...)` type when declared is non-nil).
func isIntoContinuation(items []item, k, c int, declared map[string]bool) bool {
	if k >= c || items[k].kind != ast.TokIdent {
		return false
	}
	if declared != nil && !declared[items[k].text] {
		return false
	}
	if k+1 >= c {
		return true
	}
	next := items[k+1].kind
	return next == ast.TokDot || next == ast.TokComma || next == ast.TokRParen
}

// wrapBestList finds the shallowest (and widest on tie) wrappable same-line
// `(...)` or `[...]` with >= 2 comma-separated elements and no interior
// comments on items[lineStart:codeEnd], and expands it one element per line.
func wrapBestList(items []item, match []int, inQuote []bool, lineStart, codeEnd int, hasAST bool) bool {
	bestDepth := -1
	bestWidth := -1
	bestO, bestC := -1, -1
	var bestSplits []int

	depth := 0
	for k := lineStart; k < codeEnd; k++ {
		it := &items[k]
		if isClose(it.kind) {
			if depth > 0 {
				depth--
			}
			continue
		}
		if !isOpen(it.kind) {
			continue
		}
		if (it.kind == ast.TokLParen || it.kind == ast.TokLBracket) && !inQuote[k] {
			c := match[k]
			if c > k && c < codeEnd && !isExcludedList(items, k, hasAST) && !hasCommentIn(items, k+1, c) && isSingleLineRange(items, k, c) {
				if splits, ok := listSplitCommas(items, match, k, c, hasAST); ok {
					w, _ := lineCodeWidth(items, k, c+1)
					if bestDepth < 0 || depth < bestDepth || (depth == bestDepth && w > bestWidth) {
						bestDepth = depth
						bestWidth = w
						bestO, bestC = k, c
						bestSplits = splits
					}
				}
			}
		}
		depth++
	}
	if bestO < 0 {
		return false
	}
	items[bestO+1].nl = 1
	for _, cm := range bestSplits {
		if items[cm+1].nl == 0 {
			items[cm+1].nl = 1
		}
	}
	items[bestC].nl = 1
	return true
}

// listSplitCommas returns the top-level comma indices inside items[o..c] that
// separate elements when items[o..c] is a wrappable list with >= 2 elements
// (excluding repeats `[v; n]`, slices `[a..b]` and grouping parens).
func listSplitCommas(items []item, match []int, o, c int, hasAST bool) ([]int, bool) {
	if items[o].kind == ast.TokLParen && !isParenList(items, o, c, hasAST) {
		return nil, false
	}
	isFnParams := items[o].kind == ast.TokLParen && o > 0 && items[o-1].kind == ast.TokFn
	var declared map[string]bool
	if isFnParams {
		declared = declaredParamNames(items, match, o, c)
	}
	var splits []int
	inInto := false
	for k := o + 1; k < c; k++ {
		if isOpen(items[k].kind) && match[k] > k && match[k] < c {
			k = match[k]
			continue
		}
		switch items[k].kind {
		case ast.TokSemi:
			return nil, false
		case ast.TokDotDot:
			if items[o].kind == ast.TokLBracket {
				return nil, false
			}
		case ast.TokIdent:
			if isFnParams && items[k].text == "into" && k+1 < c && items[k+1].kind != ast.TokColon {
				inInto = true
			}
		case ast.TokComma:
			if k+1 < c {
				if isFnParams && inInto && isIntoContinuation(items, k+1, c, declared) {
					continue
				}
				splits = append(splits, k)
				inInto = false
			}
		}
	}
	if len(splits) == 0 {
		return nil, false
	}
	return splits, true
}

func hasCommentIn(items []item, start, end int) bool {
	for k := start; k < end; k++ {
		if isComment(items[k].kind) {
			return true
		}
	}
	return false
}
