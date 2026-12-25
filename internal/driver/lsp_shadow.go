// Why: Live typing in an editor leaves the active buffer temporarily incomplete
// (e.g. `f().`, `xs[0].`, `List[int].`, `Pair[int](`, `match x { .`, `Foo(c: .`).
// Running a lightweight single-buffer syntactic sanitizer + fast shadow check
// against cached module interfaces lets completion and signature help remain
// 100% compiler-backed even mid-keystroke.
//
// What: Cursor context analysis, surgical buffer sanitization, memoized shadow
// Session recovery, and shared AST/type helpers (typeHeadOf, expectedTypeAt,
// inScopeLocals, ctorItemForCall) used by lsp_complete.go and lsp_sig.go.
//
// How: Reuses s.cfg.CacheDir (frontcache) with LazyStd=true and KeepSyntaxFor
// scoped strictly to the active file, memoizing the last sanitized text on
// lspMemo so consecutive keystrokes hit the memo with zero re-checks.

package driver

import (
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"

	"mk/internal/ast"
	checker "mk/internal/check"
	"mk/internal/resolve"
	"mk/internal/types"
)

const compPlaceholder = "__mk_comp__"

type cursorCtxKind uint8

const (
	curScope cursorCtxKind = iota
	curDot
	curLeadingDot
	curConstructOrCall
	curImport
)

type cursorAnalysis struct {
	kind       cursorCtxKind
	partial    string // partial identifier immediately before cursor
	partialOff uint32 // byte start of partial
	dotOff     uint32 // byte offset of '.' for curDot / curLeadingDot
	inMatch    bool   // true when curLeadingDot looks like a match arm pattern
	hasDotDot  bool   // true when cursor follows ".." inside a constructor
	importPref string // text after "import [alias = ]" on import line
}

// normCRLF normalizes \r\n to \n and adjusts byte offset off accordingly.
func normCRLF(text string, off uint32) (string, uint32) {
	if !strings.Contains(text, "\r") {
		if int(off) > len(text) {
			off = uint32(len(text))
		}
		return text, off
	}
	var b strings.Builder
	b.Grow(len(text))
	newOff := off
	limit := int(off)
	if limit > len(text) {
		limit = len(text)
	}
	for i := 0; i < len(text); i++ {
		if text[i] == '\r' && i+1 < len(text) && text[i+1] == '\n' {
			if i < limit {
				newOff--
			}
			continue
		}
		b.WriteByte(text[i])
	}
	return b.String(), newOff
}

// isRawStringPrefix reports whether the `"` at i is preceded by a standalone
// raw string prefix (`r`, `rb`, or `br`).
func isRawStringPrefix(text string, i int) bool {
	if i >= 1 && text[i-1] == 'r' && (i == 1 || !isIdentByte(text[i-2])) {
		return true
	}
	if i >= 2 && (text[i-2:i] == "rb" || text[i-2:i] == "br") && (i == 2 || !isIdentByte(text[i-3])) {
		return true
	}
	return false
}

// scanCode scans text[:limit], calling onCode for every byte outside `//`
// comments and Mk string/char literals (`"..."`, `b"..."`, `r"..."`, `rb"..."`,
// `br"..."`, `"""..."""`, `'...'`, `b'...'`), and reports whether offset limit
// lies inside a comment or literal.
func scanCode(text string, limit int, onCode func(i int, c byte)) bool {
	if limit > len(text) {
		limit = len(text)
	}
	const (
		stCode = iota
		stLineComment
		stStr
		stRawStr
		stMultiStr
		stChar
	)
	st := stCode
	for i := 0; i < limit; i++ {
		c := text[i]
		switch st {
		case stLineComment:
			if c == '\n' {
				st = stCode
			}
		case stRawStr:
			if c == '"' || c == '\n' {
				st = stCode
			}
		case stStr:
			if c == '\\' && i+1 < limit && text[i+1] != '\n' {
				i++
			} else if c == '"' || c == '\n' {
				st = stCode
			}
		case stChar:
			if c == '\\' && i+1 < limit && text[i+1] != '\n' {
				i++
			} else if c == '\'' || c == '\n' {
				st = stCode
			}
		case stMultiStr:
			if c == '\\' && i+1 < limit {
				i++
			} else if c == '"' && i+2 < limit && text[i+1] == '"' && text[i+2] == '"' {
				st = stCode
				i += 2
			}
		case stCode:
			if c == '/' && i+1 < limit && text[i+1] == '/' {
				st = stLineComment
				i++
				continue
			}
			if c == '"' {
				if isRawStringPrefix(text, i) {
					st = stRawStr
					continue
				}
				if i+2 < len(text) && text[i+1] == '"' && text[i+2] == '"' {
					st = stMultiStr
					i += 2
					continue
				}
				st = stStr
				continue
			}
			if c == '\'' {
				st = stChar
				continue
			}
			if onCode != nil {
				onCode(i, c)
			}
		}
	}
	return st != stCode
}

// inCommentOrString reports whether byte offset off in normalized text lies
// inside a comment or string/char literal.
func inCommentOrString(text string, off uint32) bool {
	return scanCode(text, int(off), nil)
}

func analyzeCursor(text string, off uint32) cursorAnalysis {
	if int(off) > len(text) {
		off = uint32(len(text))
	}
	// Check import line first.
	lineStart := int(off)
	for lineStart > 0 && text[lineStart-1] != '\n' {
		lineStart--
	}
	linePrefix := text[lineStart:off]
	trimmed := strings.TrimSpace(linePrefix)
	if strings.HasPrefix(trimmed, "import ") || strings.HasPrefix(trimmed, "export import ") {
		rest := strings.TrimPrefix(trimmed, "export ")
		rest = strings.TrimSpace(strings.TrimPrefix(rest, "import "))
		if eq := strings.IndexByte(rest, '='); eq >= 0 {
			rest = strings.TrimSpace(rest[eq+1:])
		}
		return cursorAnalysis{kind: curImport, importPref: rest}
	}

	// Scan backwards past partial identifier.
	pStart := int(off)
	for pStart > 0 && isIdentByte(text[pStart-1]) {
		pStart--
	}
	partial := text[pStart:off]
	ca := cursorAnalysis{
		kind:       curScope,
		partial:    partial,
		partialOff: uint32(pStart),
	}

	// Check for `..` right before partial (e.g. `Point(x: 1, ..` or `..ze`).
	if pStart >= 2 && text[pStart-1] == '.' && text[pStart-2] == '.' {
		if insideCallParens(text, uint32(pStart-2)) {
			ca.kind = curConstructOrCall
			ca.hasDotDot = true
			return ca
		}
	}

	// Check for single `.` right before partial.
	if pStart >= 1 && text[pStart-1] == '.' && (pStart < 2 || text[pStart-2] != '.') {
		ca.dotOff = uint32(pStart - 1)
		// Inspect non-space char before `.` to distinguish member dot vs leading `.Variant`.
		j := pStart - 2
		for j >= 0 && (text[j] == ' ' || text[j] == '\t') {
			j--
		}
		if j >= 0 && isDotReceiverEnd(text, j) {
			ca.kind = curDot
			return ca
		}
		ca.kind = curLeadingDot
		ca.inMatch = looksLikeMatchArm(text, pStart-1)
		return ca
	}

	// Check whether cursor is at argument start inside call/constructor parens.
	if insideCallArgStart(text, uint32(pStart)) {
		ca.kind = curConstructOrCall
		return ca
	}
	return ca
}

func isDotReceiverEnd(text string, idx int) bool {
	c := text[idx]
	if c == ')' || c == ']' || c == '"' || c == '\'' || c == '`' {
		return true
	}
	if !isIdentByte(c) {
		return false
	}
	// Keywords like `return`, `if`, `else`, `match`, `in`, `for`, `fail`, `is`
	// cannot be a dot receiver (`return .Red` is leading dot!).
	start := idx
	for start > 0 && isIdentByte(text[start-1]) {
		start--
	}
	word := text[start : idx+1]
	switch word {
	case "return", "fail", "if", "else", "match", "for", "in", "is", "var", "const", "case", "try", "mut", "and", "or":
		return false
	}
	return true
}

func looksLikeMatchArm(text string, dotIdx int) bool {
	// Walk backwards over spaces/newlines/pipes; if we hit `{`, `}`, `,`, or
	// match arm boundary and the enclosing brace belongs to a `match`, return true.
	i := dotIdx - 1
	for i >= 0 && (text[i] == ' ' || text[i] == '\t' || text[i] == '\n' || text[i] == '|') {
		i--
	}
	if i < 0 {
		return false
	}
	// If preceded by `:`, `=`, `(`, `return`, `fail`, it's an expression, not a match arm.
	if text[i] == ':' || text[i] == '=' || text[i] == '(' {
		return false
	}
	// Scan backward to find enclosing unmatched '{'.
	depth := 0
	for k := dotIdx - 1; k >= 0; k-- {
		switch text[k] {
		case '}':
			depth++
		case '{':
			if depth == 0 {
				// Look back on the same or previous tokens for `match `.
				h := k - 1
				for h >= 0 && text[h] != '\n' && text[h] != '{' && text[h] != '}' && text[h] != ';' {
					h--
				}
				head := strings.TrimSpace(text[h+1 : k])
				return strings.HasPrefix(head, "match ") || strings.Contains(head, " match ") || strings.Contains(head, "= match ") || strings.Contains(head, "(match ")
			}
			depth--
		}
	}
	return false
}

func insideCallParens(text string, pos uint32) bool {
	depth := 0
	sq := 0
	for i := int(pos) - 1; i >= 0; i-- {
		switch text[i] {
		case ')':
			depth++
		case '(':
			if depth == 0 && sq == 0 {
				return true
			}
			if depth > 0 {
				depth--
			}
		case ']':
			sq++
		case '[':
			if sq > 0 {
				sq--
			}
		case '{', '}', ';':
			return false
		}
	}
	return false
}

// insideCallArgStart reports whether pos is right after `(` or `,` inside a
// call/constructor argument list (not after `:` of a named arg's value).
func insideCallArgStart(text string, pos uint32) bool {
	i := int(pos) - 1
	for i >= 0 && (text[i] == ' ' || text[i] == '\t' || text[i] == '\n') {
		i--
	}
	if i < 0 {
		return false
	}
	if text[i] == '(' {
		// Ensure `(` follows an identifier, `]`, or `)` (a call/ctor, not grouping/if).
		j := i - 1
		for j >= 0 && (text[j] == ' ' || text[j] == '\t') {
			j--
		}
		if j < 0 {
			return false
		}
		if text[j] == ']' || isIdentByte(text[j]) {
			// Exclude `if (`, `for (`, `return (`, `fn (`.
			if isIdentByte(text[j]) {
				s := j
				for s > 0 && isIdentByte(text[s-1]) {
					s--
				}
				switch text[s : j+1] {
				case "if", "for", "return", "fail", "match", "fn", "else":
					return false
				}
			}
			return true
		}
		return false
	}
	if text[i] == ',' {
		return insideCallParens(text, uint32(i))
	}
	return false
}

// sanitizeForCursor patches ONLY the cursor neighborhood in text so the parser
// produces a valid AST node at the returned probeOff.
func sanitizeForCursor(text string, off uint32, ca cursorAnalysis, forSig bool) (string, uint32, bool) {
	if int(off) > len(text) {
		off = uint32(len(text))
	}
	if forSig {
		return sanitizeForCall(text, off)
	}
	switch ca.kind {
	case curDot:
		// Replace partial ident after `.` with compPlaceholder; balance unclosed
		// parens/brackets on the cursor line right after the placeholder.
		before := text[:ca.dotOff+1]
		after := text[off:]
		suffix := closeUnclosedOnLine(before+compPlaceholder, after)
		san := before + compPlaceholder + suffix + after
		return san, ca.dotOff + 1 + uint32(len(compPlaceholder)/2), true

	case curLeadingDot:
		if ca.inMatch {
			// `match x { .` -> `match x { .__mk_comp__ {}` (closing unclosed match `{` if needed).
			before := text[:ca.dotOff]
			after := text[off:]
			insert := "." + compPlaceholder + " {}"
			if unclosedBraces(before, after) > 0 {
				insert += " }"
			}
			san := before + insert + after
			return san, ca.dotOff + 1 + uint32(len(compPlaceholder)/2), true
		}
		// Expression position `Foo(c: .` or `c: Color = .`: `.` + compPlaceholder,
		// a variant check types by what the place expects, or a pattern after
		// `is` or `|`. No statement starts with a dot, so on a line of its own
		// the placeholder stands alone.
		before := text[:ca.dotOff]
		if line := before[strings.LastIndexByte(before, '\n')+1:]; strings.TrimSpace(line) != "" {
			before += "."
		}
		after := text[off:]
		suffix := closeUnclosedOnLine(before+compPlaceholder, after)
		san := before + compPlaceholder + suffix + after
		return san, uint32(len(before) + len(compPlaceholder)/2), true

	case curConstructOrCall:
		if ca.hasDotDot {
			// Strip `..` + partial so constructor parses cleanly.
			dotDot := ca.partialOff - 2
			before := text[:dotDot]
			after := text[off:]
			// Remove trailing comma if directly before `..` and followed by closing `)`.
			trimBefore := strings.TrimRight(before, " \t\n")
			if strings.HasSuffix(trimBefore, ",") {
				before = trimBefore[:len(trimBefore)-1]
			}
			suffix := closeUnclosedOnLine(before, after)
			san := before + suffix + after
			return san, uint32(len(before)), true
		}
		return sanitizeForCall(text, off)

	case curScope:
		before := text[:ca.partialOff]
		after := text[off:]
		suffix := closeUnclosedOnLine(before+compPlaceholder, after)
		san := before + compPlaceholder + suffix + after
		return san, ca.partialOff + uint32(len(compPlaceholder)/2), true
	}
	return text, off, false
}

// sanitizeForCall ensures an unclosed call/constructor paren around off is
// balanced on the cursor line without disturbing earlier arguments.
func sanitizeForCall(text string, off uint32) (string, uint32, bool) {
	before := text[:off]
	after := text[off:]
	// If cursor sits right after trailing comma with nothing before `)` or EOL,
	// leave comma or insert placeholder only when needed; Mk allows trailing commas!
	suffix := closeUnclosedOnLine(before, after)
	if suffix == "" {
		return text, off, false
	}
	return before + suffix + after, off, true
}

// closeUnclosedOnLine counts unmatched '(' and '[' on the current statement up
// to the cursor (ignoring comments and strings, and accounting for matching
// closers already present in code on the rest of the same line) and returns
// the closing delimiters needed.
func closeUnclosedOnLine(before, after string) string {
	var stack []byte
	scanCode(before, len(before), func(_ int, c byte) {
		switch c {
		case '{', '}', ';':
			stack = stack[:0]
		case '(', '[':
			stack = append(stack, c)
		case ')':
			if len(stack) > 0 && stack[len(stack)-1] == '(' {
				stack = stack[:len(stack)-1]
			}
		case ']':
			if len(stack) > 0 && stack[len(stack)-1] == '[' {
				stack = stack[:len(stack)-1]
			}
		}
	})
	if len(stack) == 0 {
		return ""
	}
	// Collect unmatched opens in inner-to-outer closing order.
	need := make([]byte, 0, len(stack))
	for i := len(stack) - 1; i >= 0; i-- {
		if stack[i] == '(' {
			need = append(need, ')')
		} else {
			need = append(need, ']')
		}
	}
	// Check how many closers already exist in code on the rest of this line.
	lineEnd := strings.IndexByte(after, '\n')
	rest := after
	if lineEnd >= 0 {
		rest = after[:lineEnd]
	}
	scanCode(rest, len(rest), func(_ int, c byte) {
		if len(need) > 0 && c == need[0] {
			need = need[1:]
		}
	})
	return string(need)
}

func unclosedBraces(before, after string) int {
	bal := 0
	full := before + after
	scanCode(full, len(full), func(_ int, c byte) {
		switch c {
		case '{':
			bal++
		case '}':
			bal--
		}
	})
	return bal
}

// sessionForCursor returns a checked Session whose retained syntax holds the
// active buffer at path (either s itself when exact, or a fast cached shadow
// Session checked with sanitized text).
func (s *Session) sessionForCursor(path, normText string, off uint32, ca cursorAnalysis, forSig bool) (*Session, string, uint32, bool) {
	// Fast path: s already has exact text, retained syntax, and valid parse around off.
	if !forSig && ca.kind != curDot && ca.kind != curLeadingDot && !ca.hasDotDot {
		if f, ok := s.fileAt(path); ok && f.Text == normText {
			if m, fiIdx := s.moduleOfFile(f.ID); m != nil && m.info != nil && fiIdx >= 0 && fiIdx < len(m.info.Files) && m.info.Files[fiIdx].File != nil {
				if !hasBadNodeAt(m.info.Files[fiIdx].File, off) {
					return s, f.Path, off, true
				}
			}
		}
	}
	if forSig {
		if f, ok := s.fileAt(path); ok && f.Text == normText {
			if m, fiIdx := s.moduleOfFile(f.ID); m != nil && m.info != nil && fiIdx >= 0 && fiIdx < len(m.info.Files) && m.info.Files[fiIdx].File != nil {
				if !hasBadNodeAt(m.info.Files[fiIdx].File, off) {
					return s, f.Path, off, true
				}
			}
		}
	}

	san, probeOff, _ := sanitizeForCursor(normText, off, ca, forSig)
	srcPath := path
	if f, ok := s.fileAt(path); ok {
		srcPath = f.Path
	}

	// Resolve OS path of the active file for ReadFile interception.
	absTarget := s.osPathOf(srcPath)
	baseRead := s.cfg.ReadFile
	if baseRead == nil {
		baseRead = os.ReadFile
	}

	// Check 1-slot memo on s.memo() so consecutive keystrokes with the same
	// sanitized text (e.g. `xs.`, `xs.p`, `xs.pu`) hit instantly, while edits
	// to other open buffers or overlays invalidate the cached shadow session.
	mm := s.memo()
	fp := s.shadowFingerprint(srcPath, path, baseRead)
	key := srcPath + "\x00" + fp + "\x00" + san
	if mm != nil && mm.shadowKey == key && mm.shadowSess != nil {
		if f, ok := mm.shadowSess.fileAt(srcPath); ok {
			return mm.shadowSess, f.Path, probeOff, true
		}
	}

	sanBytes := []byte(san)

	cfg := s.cfg
	cfg.KeepSyntax = false
	cfg.LazyStd = true
	cfg.GenView = false
	cfg.ReleaseFront = false
	cfg.KeepSyntaxFor = func(p string) bool {
		return sameSourcePath(p, srcPath) || sameSourcePath(p, path)
	}
	cfg.ReadFile = func(req string) ([]byte, error) {
		if sameOSPath(req, absTarget) {
			return sanBytes, nil
		}
		return baseRead(req)
	}
	if cfg.Overlay != nil {
		ov := make(map[string][]byte, len(cfg.Overlay))
		for k, v := range cfg.Overlay {
			if sameSourcePath(k, srcPath) || sameSourcePath(k, path) {
				ov[k] = sanBytes
			} else {
				ov[k] = v
			}
		}
		cfg.Overlay = ov
	}

	sh, err := NewSession(cfg)
	if err != nil {
		return nil, "", 0, false
	}
	sh.Check()
	if sh.w == nil || sh.w.sem5 == nil {
		return nil, "", 0, false
	}
	f, ok := sh.fileAt(srcPath)
	if !ok {
		f, ok = sh.fileAt(path)
		if !ok {
			return nil, "", 0, false
		}
	}
	if mm != nil {
		mm.shadowKey = key
		mm.shadowSess = sh
	}
	return sh, f.Path, probeOff, true
}

// shadowFingerprint hashes all other workspace files and overlay entries
// visible to a shadow check so edits to other open buffers invalidate shadowSess.
func (s *Session) shadowFingerprint(srcPath, path string, baseRead func(string) ([]byte, error)) string {
	h := sha256.New()
	if len(s.cfg.Overlay) > 0 {
		keys := make([]string, 0, len(s.cfg.Overlay))
		for k := range s.cfg.Overlay {
			if sameSourcePath(k, srcPath) || sameSourcePath(k, path) {
				continue
			}
			keys = append(keys, k)
		}
		slices.Sort(keys)
		for _, k := range keys {
			h.Write([]byte("O:"))
			h.Write([]byte(k))
			h.Write([]byte{0})
			h.Write(s.cfg.Overlay[k])
			h.Write([]byte{0})
		}
	}
	if s.w != nil && s.w.sm != nil {
		var paths []string
		for _, sf := range s.w.sm.Files() {
			p := sf.Path
			if strings.HasPrefix(p, "std/") || strings.HasPrefix(p, "<") || sameSourcePath(p, srcPath) || sameSourcePath(p, path) {
				continue
			}
			paths = append(paths, p)
		}
		slices.Sort(paths)
		for _, p := range paths {
			h.Write([]byte("F:"))
			h.Write([]byte(p))
			h.Write([]byte{0})
			if data, err := baseRead(s.osPathOf(p)); err == nil {
				h.Write(data)
			} else {
				h.Write([]byte("!err"))
			}
			h.Write([]byte{0})
		}
	}
	return hex.EncodeToString(h.Sum(nil))[:16]
}

func (s *Session) osPathOf(srcPath string) string {
	if filepath.IsAbs(srcPath) {
		return filepath.Clean(srcPath)
	}
	if s.root.dir != "" {
		return filepath.Clean(filepath.Join(s.root.dir, filepath.FromSlash(srcPath)))
	}
	return filepath.Clean(srcPath)
}

func sameSourcePath(a, b string) bool {
	na := strings.TrimPrefix(filepath.ToSlash(filepath.Clean(a)), "./")
	nb := strings.TrimPrefix(filepath.ToSlash(filepath.Clean(b)), "./")
	if runtime.GOOS == "windows" {
		return strings.EqualFold(na, nb)
	}
	return na == nb
}

func sameOSPath(a, b string) bool {
	ca := filepath.Clean(a)
	cb := filepath.Clean(b)
	if runtime.GOOS == "windows" {
		return strings.EqualFold(ca, cb)
	}
	return ca == cb
}

func hasBadNodeAt(f *ast.File, off uint32) bool {
	bad := false
	ast.Inspect(f, func(n ast.Node) bool {
		if n == nil || bad {
			return false
		}
		sp := n.Span()
		if sp.Start > off || sp.End < off {
			return false
		}
		switch n.(type) {
		case *ast.BadExpr, *ast.BadStmt, *ast.BadType:
			bad = true
			return false
		}
		return true
	})
	return bad
}

// typeHeadResult describes a static type head expression such as `Point`,
// `List[int]`, `std.collections.Map[str, int]`, `Color`, or `int`.
type typeHeadResult struct {
	typ  types.TypeID
	item *types.Item
	args []types.GenericArg
}

// typeHeadOf reports whether expr x names a type (struct, enum, error, alias,
// interface, or primitive) with optional generic arguments.
func (s *Session) typeHeadOf(fi *resolve.FileInfo, b *checker.Body, x ast.Expr) (typeHeadResult, bool) {
	if x == nil {
		return typeHeadResult{}, false
	}
	switch x := x.(type) {
	case *ast.ParenExpr:
		return s.typeHeadOf(fi, b, x.X)
	case *ast.IndexExpr:
		// Generic type instantiation like `List[int]` or `Map[str, int]`.
		base, ok := s.typeHeadOf(fi, b, x.X)
		if !ok || base.item == nil {
			return typeHeadResult{}, false
		}
		// Extract resolved type args from Body.Types or resolve each arg expression.
		var args []types.GenericArg
		if b != nil {
			if t, u, _ := s.bodyLookup(b, x.ID()); t != types.NoType && t != types.Poison {
				if s.w.tab.Kind(t) == types.KNamed {
					ty := s.w.tab.Get(t)
					args = ty.Args
				}
			} else if u.Inst > 0 && int(u.Inst) < len(b.Generic) {
				args = b.Generic[u.Inst]
			}
		}
		if len(args) == 0 {
			for _, a := range x.Args {
				if at := s.evalTypeArgExpr(fi, b, a); at != types.NoType {
					args = append(args, types.TypeArg(at))
				}
			}
		}
		if len(args) > 0 {
			base.args = args
			base.typ = s.instantiateHead(base.item, args)
		}
		return base, true
	case *ast.Ident, *ast.FieldExpr:
		r := s.refOf(fi, x.ID())
		switch r.Kind {
		case resolve.RefPrim:
			return typeHeadResult{typ: types.TypeID(r.A)}, true
		case resolve.RefSelfType:
			if id := types.ItemID(r.B); id != types.NoItem {
				it := s.w.items.Get(id)
				if imd, ok := it.Decl.(*types.ImplDecl); ok && imd.For != types.NoType {
					t := s.derefType(imd.For)
					if s.w.tab.Kind(t) == types.KNamed {
						ty := s.w.tab.Get(t)
						return typeHeadResult{typ: t, item: s.w.items.Get(ty.Item), args: ty.Args}, true
					}
					return typeHeadResult{typ: t}, true
				}
				return typeHeadResult{typ: s.w.tab.Named(id, nil), item: it}, true
			}
		case resolve.RefItem:
			it := s.w.items.Get(types.ItemID(r.A))
			switch it.Kind {
			case types.KindStruct, types.KindEnum, types.KindError, types.KindInterface, types.KindAlias:
				return typeHeadResult{typ: s.instantiateHead(it, nil), item: it}, true
			}
		}
	}
	return typeHeadResult{}, false
}

func (s *Session) instantiateHead(it *types.Item, args []types.GenericArg) types.TypeID {
	if it.Kind == types.KindAlias {
		if ad, ok := it.Decl.(*types.AliasDecl); ok && ad.Type != types.NoType {
			t := ad.Type
			if len(args) > 0 {
				t = s.substType(t, args, types.NoType)
			}
			return t
		}
	}
	if it.Kind == types.KindError {
		return s.w.tab.ErrorSetType(s.w.tab.ErrorSet([]types.ErrorMember{{Item: it.ID}}))
	}
	return s.w.tab.Named(it.ID, args)
}

func (s *Session) evalTypeArgExpr(fi *resolve.FileInfo, b *checker.Body, n ast.Node) types.TypeID {
	if n == nil {
		return types.NoType
	}
	if b != nil {
		if t, _, _ := s.bodyLookup(b, n.ID()); t != types.NoType && t != types.Poison {
			return t
		}
	}
	switch n := n.(type) {
	case *ast.PathType:
		if n.Path != nil {
			r := s.refOf(fi, n.Path.ID())
			if r.Kind == resolve.RefPrim {
				return types.TypeID(r.A)
			}
			if r.Kind == resolve.RefItem {
				it := s.w.items.Get(types.ItemID(r.A))
				return s.instantiateHead(it, nil)
			}
		}
	case *ast.Ident, *ast.FieldExpr:
		r := s.refOf(fi, n.ID())
		if r.Kind == resolve.RefPrim {
			return types.TypeID(r.A)
		}
		if r.Kind == resolve.RefItem {
			it := s.w.items.Get(types.ItemID(r.A))
			return s.instantiateHead(it, nil)
		}
	case *ast.RefType:
		if elem := s.evalTypeArgExpr(fi, b, n.Elem); elem != types.NoType {
			return s.w.tab.Ref(elem)
		}
	case *ast.MutType:
		if elem := s.evalTypeArgExpr(fi, b, n.Elem); elem != types.NoType {
			return s.w.tab.Mut(elem)
		}
	case *ast.OptionalType:
		if elem := s.evalTypeArgExpr(fi, b, n.Elem); elem != types.NoType {
			return s.w.tab.Optional(elem)
		}
	case *ast.SliceType:
		if elem := s.evalTypeArgExpr(fi, b, n.Elem); elem != types.NoType {
			return s.w.tab.Slice(elem)
		}
	}
	return types.NoType
}

// expectedTypeAt determines the expected type for a placeholder node in chain
// (used for leading `.Variant` completion in match arms, tests, call/ctor args,
// bindings, assignments, returns, and comparisons).
func (s *Session) expectedTypeAt(m *modNode, fi *resolve.FileInfo, b *checker.Body, unitID types.ItemID, chain []ast.Node) types.TypeID {
	if b == nil {
		return types.NoType
	}
	for i := len(chain) - 1; i >= 0; i-- {
		switch n := chain[i].(type) {
		case *ast.MatchStmt:
			if i+2 < len(chain) {
				if _, ok := chain[i+2].(*ast.Block); ok {
					continue // in an arm's body, which says nothing of patterns
				}
			}
			if n.X != nil {
				if t, _, _ := s.bodyLookup(b, n.X.ID()); t != types.NoType && t != types.Poison {
					return s.derefType(t)
				}
			}
		case *ast.IsExpr:
			x := n.X
			if un, ok := x.(*ast.UnaryExpr); ok && (un.Op == ast.TokAmp || un.Op == ast.TokMut) {
				x = un.X
			}
			if i+1 < len(chain) && chain[i+1] != ast.Node(n.X) {
				if t, _, _ := s.bodyLookup(b, x.ID()); t != types.NoType && t != types.Poison {
					return s.derefType(t)
				}
			}
		case *ast.Arg:
			if i > 0 {
				if ce, ok := chain[i-1].(*ast.CallExpr); ok {
					if t := s.expectedArgType(fi, b, ce, n); t != types.NoType {
						return t
					}
				}
			}
		case *ast.BindStmt:
			if lid := s.bindLocalID(b, n.ID(), n.Name); lid > 0 && int(lid) < len(b.Locals) {
				if lt := b.Locals[lid].Type; lt != types.NoType && lt != types.Poison {
					return lt
				}
			}
			if n.Type != nil {
				if t := s.evalTypeArgExpr(fi, b, n.Type); t != types.NoType {
					return t
				}
			}
		case *ast.AssignStmt:
			if n.Target != nil {
				if t, _, _ := s.bodyLookup(b, n.Target.ID()); t != types.NoType && t != types.Poison {
					return s.derefType(t)
				}
			}
		case *ast.ReturnStmt:
			if unitID != types.NoItem {
				it := s.w.items.Get(unitID)
				if fd, ok := it.Decl.(*types.FuncDecl); ok && fd.Sig.Result != types.NoType {
					rt := fd.Sig.Result
					for s.w.tab.Kind(rt) == types.KOptional || s.w.tab.Kind(rt) == types.KErrorUnion {
						rt = s.w.tab.Get(rt).Elem
					}
					return s.derefType(rt)
				}
			}
		case *ast.BinaryExpr:
			if i+1 < len(chain) {
				other := n.X
				if chain[i+1] == n.X {
					other = n.Y
				}
				if other != nil {
					if t, _, _ := s.bodyLookup(b, other.ID()); t != types.NoType && t != types.Poison {
						return s.derefType(t)
					}
				}
			}
		}
	}
	return types.NoType
}

func (s *Session) bindLocalID(b *checker.Body, stmtID ast.NodeID, name *ast.Ident) checker.LocalID {
	if name != nil {
		if _, _, lid := s.bodyLookup(b, name.ID()); lid > 0 {
			return lid
		}
	}
	_, _, lid := s.bodyLookup(b, stmtID)
	return lid
}

func (s *Session) expectedArgType(fi *resolve.FileInfo, b *checker.Body, ce *ast.CallExpr, arg *ast.Arg) types.TypeID {
	// Struct/variant/error constructor field?
	if itemID, varIdx, instArgs, ok := s.ctorTargetForCall(fi, b, ce); ok {
		it := s.w.items.Get(itemID)
		fields := fieldsOfDecl(it, varIdx)
		if arg.Name != nil {
			for _, fd := range fields {
				if fd.Name == arg.Name.Name {
					return s.substType(fd.Type, instArgs, types.NoType)
				}
			}
		}
		for idx, a := range ce.Args {
			if a == arg && idx < len(fields) {
				return s.substType(fields[idx].Type, instArgs, types.NoType)
			}
		}
	}
	// Regular function / method / interface call?
	if sig, instArgs, selfT, ok := s.callSignatureFor(fi, b, ce); ok {
		start := 0
		if sig.Receiver != types.NoReceiver && !s.isStaticTypeCall(fi, b, ce) {
			start = 1
		}
		if arg.Name != nil {
			if pidx := sig.ParamByName(arg.Name.Name); pidx != types.NoParam {
				return s.substType(sig.Param(pidx).Type, instArgs, selfT)
			}
		}
		for idx, a := range ce.Args {
			if a == arg && start+idx < len(sig.Params) {
				return s.substType(sig.Params[start+idx].Type, instArgs, selfT)
			}
		}
	}
	return types.NoType
}

// ctorTargetForCall resolves ce as a struct, enum variant, or error constructor.
func (s *Session) ctorTargetForCall(fi *resolve.FileInfo, b *checker.Body, ce *ast.CallExpr) (types.ItemID, int, []types.GenericArg, bool) {
	if ce == nil {
		return types.NoItem, -1, nil, false
	}
	if b != nil {
		_, cu, _ := s.bodyLookup(b, ce.ID())
		if cu.Kind == checker.UseConstruct && cu.Item != types.NoItem {
			var inst []types.GenericArg
			if cu.Inst > 0 && int(cu.Inst) < len(b.Generic) {
				inst = b.Generic[cu.Inst]
			}
			it := s.w.items.Get(cu.Item)
			varIdx := -1
			if it.Kind == types.KindEnum {
				varIdx = int(cu.Index)
			}
			return cu.Item, varIdx, inst, true
		}
	}
	// Fallback when call failed type-checking due to missing/incomplete args:
	// Inspect ce.Fun directly (`Point(`, `Pair[int](`, `Shape.Rect(`, `MyErr(`).
	if th, ok := s.typeHeadOf(fi, b, ce.Fun); ok && th.item != nil {
		if th.item.Kind == types.KindStruct || th.item.Kind == types.KindError {
			return th.item.ID, -1, th.args, true
		}
		if th.item.Kind == types.KindAlias {
			if id, args, ok := s.unwrapNamedType(th.typ); ok {
				it := s.w.items.Get(id)
				if it.Kind == types.KindStruct || it.Kind == types.KindError {
					return id, -1, args, true
				}
			}
		}
	}
	if ve, ok := ce.Fun.(*ast.VariantExpr); ok && ve.Name != nil && b != nil {
		// `.Rect(` with fields missing: the call's type is the expected enum.
		if t, _, _ := s.bodyLookup(b, ce.ID()); t != types.NoType && t != types.Poison {
			if id, args, ok := s.unwrapNamedType(s.derefType(t)); ok {
				if ed, ok := s.w.items.Get(id).Decl.(*types.EnumDecl); ok {
					for vi, v := range ed.Variants {
						if v.Name == ve.Name.Name {
							return id, vi, args, true
						}
					}
				}
			}
		}
	}
	if fe, ok := ce.Fun.(*ast.FieldExpr); ok && fe.Name != nil {
		if th, ok := s.typeHeadOf(fi, b, fe.X); ok && th.item != nil && th.item.Kind == types.KindEnum {
			if ed, ok := th.item.Decl.(*types.EnumDecl); ok {
				for vi, v := range ed.Variants {
					if v.Name == fe.Name.Name {
						return th.item.ID, vi, th.args, true
					}
				}
			}
		}
	}
	return types.NoItem, -1, nil, false
}

func fieldsOfDecl(it *types.Item, varIdx int) []types.FieldDecl {
	switch d := it.Decl.(type) {
	case *types.StructDecl:
		return d.Fields
	case *types.ErrorDecl:
		return d.Fields
	case *types.EnumDecl:
		if varIdx >= 0 && varIdx < len(d.Variants) {
			return d.Variants[varIdx].Fields
		}
	}
	return nil
}

// localScopeEntry represents one local or parameter visible at a cursor offset.
type localScopeEntry struct {
	name    string
	typeStr string
	isParam bool
	isVar   bool
	isSelf  bool
}

// inScopeLocals collects locals and parameters visible at off inside unitID
// (including enclosing functions when inside a closure).
func (s *Session) inScopeLocals(m *modNode, fi *resolve.FileInfo, b *checker.Body, unitID types.ItemID, off uint32) []localScopeEntry {
	if m == nil || fi == nil || fi.File == nil || unitID == types.NoItem {
		return nil
	}
	mm := s.memo()
	nodes := mm.nodesOf(fi.File)
	// Build ancestor block spans covering off so locals declared inside sibling
	// blocks (e.g. a finished `if { ... }` branch) are excluded.
	chain := s.nodePathAt(fi.File, off)
	inEnclosingScope := func(declNode ast.NodeID) bool {
		if declNode == ast.NoNode || int(declNode) >= len(nodes) || nodes[declNode] == nil {
			return true
		}
		dn := nodes[declNode]
		if dn.Span().Start >= off {
			return false
		}
		// Find innermost Block containing dn; it must also be in chain (or unit root).
		var declBlock *ast.Block
		ast.Inspect(fi.File, func(n ast.Node) bool {
			if n == nil {
				return false
			}
			sp := n.Span()
			if sp.Start > dn.Span().Start || sp.End < dn.Span().End {
				return false
			}
			if blk, ok := n.(*ast.Block); ok {
				declBlock = blk
			}
			return true
		})
		if declBlock == nil {
			return true
		}
		for _, anc := range chain {
			if anc == declBlock {
				return true
			}
		}
		return false
	}

	seen := map[string]bool{}
	var out []localScopeEntry
	cur := unitID
	for depth := 0; depth < 12 && cur != types.NoItem; depth++ {
		cb := b
		if cur != unitID && m.cmod != nil {
			cb = s.body(m, cur)
		}
		ri := s.resolveItemInfo(m, cur)
		if ri != nil && ri.Body != nil {
			for i := 1; i < len(ri.Body.Locals); i++ {
				loc := ri.Body.Locals[i]
				name := s.w.in.Str(loc.Name)
				if name == "" || name == "_" || seen[name] {
					continue
				}
				isParam := loc.Kind == resolve.LocalParam || loc.Kind == resolve.LocalSelf
				if !isParam && !inEnclosingScope(loc.Decl) {
					continue
				}
				seen[name] = true
				tstr := ""
				if cb != nil && i < len(cb.Locals) && cb.Locals[i].Type != types.NoType && cb.Locals[i].Type != types.Poison {
					tstr = s.w.tab.TypeString(cb.Locals[i].Type, cb.Generics)
				}
				out = append(out, localScopeEntry{
					name:    name,
					typeStr: tstr,
					isParam: isParam,
					isVar:   loc.Var,
					isSelf:  loc.Kind == resolve.LocalSelf,
				})
			}
		}
		it := s.w.items.Get(cur)
		if it.Kind != types.KindLiteral {
			break
		}
		cur = it.Owner
	}
	return out
}
