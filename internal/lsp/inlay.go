// Why: inlay hints show what the text leaves out: argument names and the types
// of `:=` locals.
//
// What: inlayHints.
//
// How: parameter names come from the callee's declaration as definition finds it;
// local types come from the checker (typeAt) first, else from the lexical
// inference of infer.go, which never guesses.

package lsp

import (
	"strings"

	"mk/internal/driver"
)

type inlayHintParams struct {
	TextDocument textDocumentIdentifier `json:"textDocument"`
	Range        Range                  `json:"range"`
}

// Inlay hint kinds (LSP 3.17 InlayHintKind).
const (
	inlayType      = 1
	inlayParameter = 2
)

type inlayHint struct {
	Position     Position `json:"position"`
	Label        string   `json:"label"`
	Kind         int      `json:"kind,omitempty"`
	Tooltip      string   `json:"tooltip,omitempty"`
	PaddingLeft  bool     `json:"paddingLeft,omitempty"`
	PaddingRight bool     `json:"paddingRight,omitempty"`
}

// inlayHints answers textDocument/inlayHint for the calls and inferred bindings
// in the range.
func (s *Server) inlayHints(p inlayHintParams) (any, *rpcError) {
	f, e := s.fileForURI(p.TextDocument.URI)
	if e != nil {
		return nil, e
	}
	u8 := s.utf8.Load()
	text := f.text.s
	from, to := f.text.off(p.Range.Start, u8), f.text.off(p.Range.End, u8)
	info := f.fileInfo()
	ct := info.ct
	r := s.rootOfPath(f.path)
	out := []inlayHint{}
	// Scoped per enclosing item so identically named locals of different types
	// in different functions (`x: Foo` vs `x: Bar`) never collide!
	known := map[string][]string{}
	for i := 1; i < len(ct); i++ {
		if ct[i].Start < from || ct[i].Start >= to || word(text, ct, i) != "(" {
			continue
		}
		// Locate callee identifier before `(`, skipping optional generic args `[...]`.
		calleeIdx := i - 1
		if word(text, ct, calleeIdx) == "]" && ct[calleeIdx].End == ct[i].Start {
			// Match back to the opening `[`.
			openBr := -1
			d := 0
			for k := calleeIdx; k >= 0; k-- {
				w := word(text, ct, k)
				if w == "]" {
					d++
				} else if w == "[" {
					d--
					if d == 0 {
						openBr = k
						break
					}
				}
			}
			if openBr <= 0 || !isIdent(ct, openBr-1) || ct[openBr-1].End != ct[openBr].Start {
				continue
			}
			calleeIdx = openBr - 1
		} else if !isIdent(ct, calleeIdx) || ct[calleeIdx].End != ct[i].Start {
			continue
		}
		name := word(text, ct, calleeIdx)
		if keywords[name] || ruleWords[name] {
			continue
		}
		// A declaration's own parameter list is not a call.
		if info.isDeclHead(text, calleeIdx) {
			continue
		}
		var params []string
		// Try compiler-exact signature help first (handles generics, chained
		// receivers, impl methods, and skips receiver `self` automatically).
		if sh, ok := s.compilerSignatureHelp(r, f, ct[i].End); ok && len(sh.Signatures) > 0 {
			for _, pi := range sh.Signatures[0].Parameters {
				params = append(params, pi.Label)
			}
		} else {
			c := cursor{f: f, ct: ct, i: calleeIdx, name: name}
			if calleeIdx >= 2 && word(text, ct, calleeIdx-1) == "." && isIdent(ct, calleeIdx-2) {
				c.qual = word(text, ct, calleeIdx-2)
			}
			item := info.itemOf(calleeIdx)
			key := itoa(item.first) + ":" + c.qual + "." + name
			var ok bool
			params, ok = known[key]
			if !ok {
				params = s.calleeParams(c)
				known[key] = params
			}
			if len(params) > 0 && receiverParam(params[0]) && c.qual != "" && !isTypeName(c.qual) {
				params = params[1:]
			}
		}
		if len(params) == 0 {
			continue
		}
		for n, arg := range callArgs(text, ct, i) {
			if n >= len(params) {
				break
			}
			a := arg[0]
			pn := paramName(params[n])
			if pn == "" || receiverParam(params[n]) {
				continue
			}
			// A named argument, or one that spells the parameter (`io`,
			// `sys.io`), needs no hint.
			if isIdent(ct, a) && word(text, ct, a+1) == ":" && word(text, ct, a+2) != "=" || pathEndsIn(text, ct, arg, pn) {
				continue
			}
			out = append(out, inlayHint{Position: f.text.pos(ct[a].Start, u8), Label: pn + ":", Kind: inlayParameter, PaddingRight: true})
		}
	}
	out = append(out, s.typeHints(f, info, from, to)...)
	return append(out, s.lifetimeHints(f, from, to)...), nil
}

// typeHints emits `: T` after `x := e` (excluding RHS-spelled constructors),
// plus compiler-inferred types for `for x in xs`, `for x := opt`, `match`
// pattern bindings, `else e` error bindings, and destructuring patterns
// (`Point(x, y) := p`, `(a, b) := r`).
func (s *Server) typeHints(f srcFile, info *fileInfo, from, to int) []inlayHint {
	text, ct := f.text.s, info.ct
	u8 := s.utf8.Load()
	r := s.rootOfPath(f.path)
	var in *inferEnv
	var out []inlayHint
	seenOff := map[int]bool{}

	// 1. Standard `x := e` bindings (preserves lexical fallback when unchecked).
	for k := 0; k+3 < len(ct); k++ {
		if ct[k].Start < from || ct[k].Start >= to || !isIdent(ct, k) || word(text, ct, k+1) != ":" || word(text, ct, k+2) != "=" || ct[k+2].Start != ct[k+1].End {
			continue
		}
		if k > 0 && (word(text, ct, k-1) == "," || word(text, ct, k-1) == ".") || keywords[word(text, ct, k)] {
			continue
		}
		item := info.itemOf(k)
		a, b := item.first, item.last
		if in == nil {
			in = s.newInfer(f, ct)
		}
		t := in.localTypeAt(a, b, k, 0)
		if t == "" {
			continue
		}
		rhs := text[ct[k+3].Start:ct[min(stmtEnd(text, ct, k+3, b), len(ct)-1)].End]
		if strings.HasPrefix(rhs, t) && (len(rhs) == len(t) || !isIdentByte(rhs[len(t)])) {
			continue
		}
		seenOff[ct[k].End] = true
		out = append(out, inlayHint{Position: f.text.pos(ct[k].End, u8), Label: ": " + t, Kind: inlayType})
	}

	// 2. Compiler-inferred bindings without explicit `: Type`:
	//    `for x in xs`, `for x := opt`, `match` bindings, `else e`, and destructuring.
	if r.exact != nil || r.full != nil {
		for k := 0; k < len(ct); k++ {
			tk := ct[k]
			if tk.Start < from || tk.Start >= to || tk.Kind != tIdent || seenOff[tk.End] {
				continue
			}
			w := text[tk.Start:tk.End]
			if w == "_" || keywords[w] || ruleWords[w] || flowWords[w] {
				continue
			}
			// Skip explicit type annotations (`x: T`) and `x :=` already checked above.
			if k+1 < len(ct) && word(text, ct, k+1) == ":" {
				continue
			}
			// Only probe identifiers that sit in binding positions (for/match/else/destructure).
			if !looksLikeBindingSite(text, ct, k) {
				continue
			}
			hit, x, ok := s.symbolAtCursor(r, f, tk.Start)
			if !ok || hit.Kind != driver.SymLocal || hit.TypeText == "" || hit.TypeText == "void" || !hit.DeclPos.IsValid() {
				continue
			}
			// Must be the declaration token itself, not a later read!
			sf := x.fileOfKey(f.path)
			if sf == nil || sf.Path != hit.DeclPos.Path {
				continue
			}
			declOff, ok1 := sf.Offset(hit.DeclPos.LineCol)
			curOff, ok2 := toChecked(sf.Text, f.text.s, tk.Start)
			if !ok1 || !ok2 || int(declOff) != curOff {
				continue
			}
			seenOff[tk.End] = true
			out = append(out, inlayHint{Position: f.text.pos(tk.End, u8), Label: ": " + hit.TypeText, Kind: inlayType})
		}
	}
	return out
}

// looksLikeBindingSite filters tokens quickly before querying SymbolAt for
// extra binding type hints: `for ... in`, `else <err>`, or inside `(...)` of a
// match arm / destructuring pattern.
func looksLikeBindingSite(text string, ct []token, k int) bool {
	if k > 0 {
		prev := word(text, ct, k-1)
		if prev == "for" || prev == "else" || prev == "var" || prev == "(" || prev == "," || prev == "[" {
			return true
		}
		if prev == ":" && k >= 2 && isIdent(ct, k-2) {
			return true // `Point(x: a) := p` or `match p { Point(x: a) {} }`
		}
	}
	if k+1 < len(ct) {
		next := word(text, ct, k+1)
		if next == "in" || next == "{" {
			return true
		}
	}
	return false
}

// isDeclHead reports whether the identifier at ct[i] names a function in
// its declaration: it begins an item, or is the method of `T.M` that does.
func isDeclHead(text string, ct []token, i int) bool {
	start := declHeadStart(text, ct, i)
	if start == 0 || ct[start].NL {
		return depthAt(text, ct, start) == 0 || inBody(text, ct, start)
	}
	return false
}

func (f *fileInfo) isDeclHead(text string, i int) bool {
	start := declHeadStart(text, f.ct, i)
	if start != 0 && !f.ct[start].NL {
		return false
	}
	if f.depth[start] == 0 {
		return true
	}
	a := f.itemOf(start).first
	return f.depth[start]-f.depth[a] == 1 && implOrInterfaceHead(text, f.ct, a, start)
}

func declHeadStart(text string, ct []token, i int) int {
	start := i
	if i >= 2 && word(text, ct, i-1) == "." && isIdent(ct, i-2) {
		start = i - 2
	}
	for start > 0 && (word(text, ct, start-1) == "export" || word(text, ct, start-1) == "unsafe" || word(text, ct, start-1) == "naked" || word(text, ct, start-1) == "gpu") {
		start--
	}
	return start
}

// depthAt is the bracket depth before ct[i].
func depthAt(text string, ct []token, i int) int {
	d := 0
	for k := 0; k < i; k++ {
		d = max(0, d+depthDelta(text, ct[k]))
	}
	return d
}

// inBody reports whether ct[i] begins a member line of an interface or
// impl body (depth 1 under `interface` or `impl`).
func inBody(text string, ct []token, i int) bool {
	a, _ := itemOf(text, ct, i)
	return implOrInterfaceHead(text, ct, a, i) && depthAt(text, ct, i)-depthAt(text, ct, a) == 1
}

func implOrInterfaceHead(text string, ct []token, a, i int) bool {
	for k := a; k < i && k < a+16; k++ {
		if w := word(text, ct, k); w == "interface" || w == "impl" {
			return true
		}
	}
	return false
}

// calleeParams are the parameter labels of the function a call names, from
// its declaration's text, or nil.
func (s *Server) calleeParams(c cursor) []string {
	for _, l := range s.defs(c) {
		path, ok := uriPath(l.URI)
		if !ok {
			continue
		}
		df, ok := s.fileOf(path)
		if !ok {
			continue
		}
		off := df.text.off(l.Range.Start, s.utf8.Load())
		if off >= len(df.text.s) {
			continue
		}
		head := df.text.s[off:min(len(df.text.s), off+4096)]
		k := 0
		for k < len(head) && isIdentByte(head[k]) {
			k++
		}
		if k < len(head) && (head[k] == '(' || head[k] == '[') {
			return paramLabels(head)
		}
	}
	return nil
}

// callArgs are the token index ranges [first, last] of the arguments of
// the call whose `(` is ct[open].
func callArgs(text string, ct []token, open int) [][2]int {
	end := matching(text, ct, open)
	var out [][2]int
	start, d := open+1, 0
	for k := open + 1; k <= end; k++ {
		switch w := word(text, ct, k); {
		case k == end || w == "," && d == 0:
			if start < k {
				out = append(out, [2]int{start, k - 1})
			}
			start = k + 1
		case depthDelta(text, ct[k]) > 0:
			d++
		case depthDelta(text, ct[k]) < 0:
			d--
		}
	}
	return out
}

// pathEndsIn reports whether an argument is a name or a field path
// (`a.b.c`) whose last name is name.
func pathEndsIn(text string, ct []token, arg [2]int, name string) bool {
	for k := arg[0]; k <= arg[1]; k++ {
		if (k-arg[0])%2 == 0 && !isIdent(ct, k) || (k-arg[0])%2 == 1 && word(text, ct, k) != "." {
			return false
		}
	}
	return (arg[1]-arg[0])%2 == 0 && word(text, ct, arg[1]) == name
}

// paramName is the name of a parameter label (`const less: fn(..)` is
// less), or "" for one with no name.
func paramName(label string) string {
	label = strings.TrimPrefix(strings.TrimSpace(label), "const ")
	n, _, ok := strings.Cut(label, ":")
	if !ok {
		return ""
	}
	n = strings.TrimSpace(n)
	if n == "" || !isIdentStart(n[0]) || strings.ContainsAny(n, " &") {
		return ""
	}
	return n
}

// receiverParam reports whether a parameter label is a method's receiver,
// with or without its `into` clause.
func receiverParam(label string) bool {
	head, _, _ := strings.Cut(strings.TrimSpace(label), " into ")
	switch head {
	case "self", "&self", "mut self":
		return true
	}
	return false
}
