// Why: editors offer fixes as code actions, and a novice needs more than the
// check's own fixes: an explanation, a missing import, the missing match arms.
//
// What: codeActions' extra actions: "explain this error" (the explainCommand
// command), "add the import", "fill match arms" and "organise imports".
//
// How: each action is computed from the buffer's tokens and the last check's
// diagnostics; the check's own fixes (every `mk fix` proven fix and the
// borrow errors' flow clauses) come from features.go codeActions.

package lsp

import (
	"sort"
	"strings"
)

type command struct {
	Title     string `json:"title"`
	Command   string `json:"command"`
	Arguments []any  `json:"arguments,omitempty"`
}

// explainCommand is the command "explain this error" runs.
const explainCommand = "mk.explain"

// moreActions are the actions of a range that do not come from a fix.
func (s *Server) moreActions(r *root, path string, f srcFile, rng Range) []codeAction {
	var out []codeAction
	seen := map[string]bool{}
	hasImportFix := false
	for _, fd := range r.fixes[pathKey(path)] {
		for _, a := range fd.fixes {
			if strings.Contains(a.Title, "import") {
				hasImportFix = true
			}
		}
	}
	for _, d := range r.diags[pathKey(path)] {
		if before(d.Range.End, rng.Start) || before(rng.End, d.Range.Start) {
			continue
		}
		if d.Code != "" && !seen[d.Code] && d.CodeDescription != nil {
			seen[d.Code] = true
			out = append(out, codeAction{Title: "Explain " + d.Code, Kind: "quickfix", Diagnostics: []lspDiagnostic{d},
				Command: &command{Title: "Explain " + d.Code, Command: explainCommand, Arguments: []any{d.Code, path}}})
		}
		if d.Code == "E0201" && !hasImportFix {
			if a, ok := s.addImportAction(r, f, d); ok {
				out = append(out, a)
			}
		}
	}
	if a, ok := s.fillMatchAction(f, rng); ok {
		out = append(out, a)
	}
	if a, ok := s.organizeImportsAction(f); ok {
		out = append(out, a)
	}
	out = append(out, s.publishActions(r, f, rng)...)
	if a, ok := s.scopeAction(r, f, rng); ok {
		out = append(out, a)
	}
	return out
}

// Only replace a simple function head. Comments, explicit contracts and
// signatures whose spelling the renderer would change stay in the buffer.
func (s *Server) publishActions(r *root, f srcFile, rng Range) []codeAction {
	u8 := s.utf8.Load()
	off := f.text.off(rng.Start, u8)
	for _, d := range f.decls {
		if d.Kind != symFunction || d.Exported || off < d.NameStart || off > d.NameEnd || d.Start != d.NameStart {
			continue
		}
		head, _, ok := strings.Cut(f.text.s[d.Start:d.End], "{")
		if !ok || s.isStdRoot(r) {
			continue
		}
		head = strings.TrimSpace(head)
		x := s.fullExact(r)
		sf := x.fileOfKey(f.path)
		if sf == nil || sf.Text != f.text.s {
			continue
		}
		for _, it := range x.sess.Items(sf.Path) {
			if it.Name != d.Name || it.Owner != "" || it.Exported {
				continue
			}
			key := []string{it.Module + "." + it.Name}
			sig, err := x.sess.QueryChecked("sig", key)
			if err != nil || sig == nil || !sig.Found || len(sig.Answer) == 0 || sig.Answer[0] != head {
				continue
			}
			if sig.Flow == nil || sig.Partial || len(sig.Flow.Limitations) > 0 {
				continue
			}
			end := d.Start + len(head)
			var options []codeAction
			for i, replacement := range []string{sig.Flow.Preview, sig.Flow.Wider} {
				if replacement == "" {
					continue
				}
				title := "Make public: "
				if i == 1 {
					title = "Make public with wider loans: "
				}
				a := codeAction{Title: title + replacement, Kind: "refactor.rewrite", IsPreferred: i == 0}
				impact := x.sess.ReplacementImpact(f.path, f.text.s[:d.Start]+replacement+f.text.s[end:])
				if impact != "" {
					a.Disabled = &disabledAction{Reason: impact}
					a.IsPreferred = false
				} else {
					edit := textEdit{Range: Range{Start: f.text.pos(d.Start, u8), End: f.text.pos(end, u8)}, NewText: replacement}
					a.Edit = &workspaceEdit{Changes: map[string][]textEdit{s.uriOf(f.path): {edit}}}
				}
				options = append(options, a)
			}
			return options
		}
	}
	return nil
}

// addImportAction adds `import std.m` for an unknown name used as a module
// binding (`fs.ReadText` with no import of std.fs).
func (s *Server) addImportAction(r *root, f srcFile, d lspDiagnostic) (codeAction, bool) {
	u8 := s.utf8.Load()
	text := f.text.s
	a, b := f.text.off(d.Range.Start, u8), f.text.off(d.Range.End, u8)
	if a >= b || b >= len(text) || text[b] != '.' {
		return codeAction{}, false
	}
	name := text[a:b]
	for _, m := range s.stdModules(r) {
		if m[strings.LastIndexByte(m, '.')+1:] != name {
			continue
		}
		at := importInsertAt(text, code(f.toks))
		p := f.text.pos(at, u8)
		return codeAction{Title: "Add import " + m, Kind: "quickfix", Diagnostics: []lspDiagnostic{d}, IsPreferred: true,
			Edit: &workspaceEdit{Changes: map[string][]textEdit{s.uriOf(f.path): {{Range: Range{Start: p, End: p}, NewText: "import " + m + "\n"}}}}}, true
	}
	return codeAction{}, false
}

// importInsertAt is the offset after a file's last import line, or 0.
func importInsertAt(text string, ct []token) int {
	at := 0
	for _, r := range items(text, ct) {
		if word(text, ct, r[0]) == "import" {
			at = lineEnd(text, ct[r[1]].End)
			if at < len(text) {
				at++
			}
		}
	}
	return at
}

// fillMatchAction adds the missing arms of a `match <expr> {` in the range:
// supports enums (including open enums needing `_`), `?T` optionals (`some(v)`
// / `none`), `E!T` error unions (`ok(v)` / `err(e)`), and non-local scrutinees
// (`match f() {`, `match p.kind {`) via compiler TypeAt.
func (s *Server) fillMatchAction(f srcFile, rng Range) (codeAction, bool) {
	u8 := s.utf8.Load()
	text := f.text.s
	ct := code(f.toks)
	from, to := f.text.off(rng.Start, u8), f.text.off(rng.End, u8)
	lineA := strings.LastIndexByte(text[:from], '\n') + 1
	lineB := lineEnd(text, to)
	for k, t := range ct {
		if t.Start < lineA || t.Start > lineB || word(text, ct, k) != "match" || k+1 >= len(ct) {
			continue
		}
		open := k + 1
		d := 0
		for open < len(ct) {
			w := word(text, ct, open)
			if w == "{" && d == 0 {
				break
			}
			d = max(0, d+depthDelta(text, ct[open]))
			open++
		}
		if open <= k+1 || open >= len(ct) {
			return codeAction{}, false
		}
		end := matching(text, ct, open)
		// Determine scrutinee type: compiler TypeAt on full scrutinee expression
		// first (handles calls `f()`, fields `p.kind`, indexing `xs[0]`, `?T`, `E!T`),
		// falling back to lexical localDecl when unchecked.
		typ := ""
		if ctType, ok := s.typeAt(f, ct[open-1].End); ok && ctType != "" {
			typ = strings.TrimSpace(ctType)
		}
		if typ == "" && isIdent(ct, k+1) && open == k+2 {
			c := cursor{f: f, ct: ct, i: k + 1, name: word(text, ct, k+1)}
			a, b := itemOf(text, ct, k+1)
			if at, ok := localDecl(text, ct, a, b, ct[k+1].Start, c.name); ok {
				typ = s.localType(c, at, a, b)
			}
		}
		if typ == "" {
			return codeAction{}, false
		}
		typ = strings.TrimSpace(strings.TrimPrefix(strings.TrimPrefix(typ, "&"), "mut "))

		lineStart := strings.LastIndexByte(text[:ct[k].Start], '\n') + 1
		indentEnd := lineStart
		for indentEnd < len(text) && (text[indentEnd] == ' ' || text[indentEnd] == '\t') {
			indentEnd++
		}
		indent := text[lineStart:indentEnd]
		inner := indent + "    "
		singleLine := ct[open].End <= ct[end].Start && !strings.Contains(text[ct[open].End:ct[end].Start], "\n")
		makeAction := func(n int, arms string) (codeAction, bool) {
			if n == 0 {
				return codeAction{}, false
			}
			var rngEdit Range
			newText := arms
			if singleLine {
				if open+1 == end {
					rngEdit = Range{Start: f.text.pos(ct[open].End, u8), End: f.text.pos(ct[end].Start, u8)}
				} else {
					pEnd := f.text.pos(ct[end].Start, u8)
					rngEdit = Range{Start: pEnd, End: pEnd}
				}
				newText = "\n" + arms + indent
			} else {
				closeLine := strings.LastIndexByte(text[:ct[end].Start], '\n') + 1
				p := f.text.pos(closeLine, u8)
				rngEdit = Range{Start: p, End: p}
			}
			return codeAction{Title: "Fill match arms (" + itoa(n) + ")", Kind: "quickfix",
				Edit: &workspaceEdit{Changes: map[string][]textEdit{s.uriOf(f.path): {{Range: rngEdit, NewText: newText}}}}}, true
		}

		// Collect top-level pattern heads already present inside match { ... }.
		haveDot := map[string]bool{}
		haveHead := map[string]bool{}
		bd := 0
		for j := open + 1; j < end; j++ {
			if bd == 0 {
				w := word(text, ct, j)
				if w == "." && isIdent(ct, j+1) {
					haveDot[word(text, ct, j+1)] = true
				} else if isIdent(ct, j) && (j == open+1 || word(text, ct, j-1) == "}" || word(text, ct, j-1) == "|") {
					haveHead[w] = true
				}
			}
			bd = max(0, bd+depthDelta(text, ct[j]))
		}

		// Case 1: Optional `?T` -> `some(v)` and `none`.
		if strings.HasPrefix(typ, "?") {
			var b2 strings.Builder
			n := 0
			if !haveHead["some"] && !haveHead["_"] {
				n++
				b2.WriteString(inner + "some(v) {\n" + inner + "}\n")
			}
			if !haveHead["none"] && !haveHead["_"] {
				n++
				b2.WriteString(inner + "none {\n" + inner + "}\n")
			}
			return makeAction(n, b2.String())
		}

		// Case 2: Error union `E!T` -> `ok(v)` and `err(e)`.
		if topLevelBang(typ) > 0 {
			var b2 strings.Builder
			n := 0
			if !haveHead["ok"] && !haveHead["_"] {
				n++
				b2.WriteString(inner + "ok(v) {\n" + inner + "}\n")
			}
			if !haveHead["err"] && !haveHead["_"] {
				n++
				b2.WriteString(inner + "err(e) {\n" + inner + "}\n")
			}
			return makeAction(n, b2.String())
		}

		// Case 3: Enum (including `open enum` which also needs a `_` arm).
		cleanTyp := typ
		if br := strings.IndexByte(cleanTyp, '['); br >= 0 {
			cleanTyp = cleanTyp[:br]
		}
		tc := cursor{f: f, ct: ct, i: k + 1, name: lastSegment(cleanTyp)}
		if q, _, ok := strings.Cut(cleanTyp, "."); ok && q != tc.name {
			tc.qual = q
		}
		var enum hit
		found := false
		for _, l := range s.defs(tc) {
			if h, ok := s.declAt(l); ok && h.decl.Kind == symEnum {
				enum, found = h, true
				break
			}
		}
		if !found {
			return codeAction{}, false
		}
		var b2 strings.Builder
		n := 0
		for _, v := range enum.decl.Children {
			if v.Kind != symEnumMember || haveDot[v.Name] {
				continue
			}
			n++
			b2.WriteString(inner + "." + v.Name)
			if ps := paramLabels(enum.f.text.s[v.NameStart:v.End]); len(ps) > 0 {
				var names []string
				for _, p := range ps {
					names = append(names, paramName(p))
				}
				b2.WriteString("(" + strings.Join(names, ", ") + ")")
			}
			b2.WriteString(" {\n" + inner + "}\n")
		}
		enumHead := enum.f.text.s[enum.decl.Start:enum.decl.NameStart]
		if strings.Contains(enumHead, "open ") && !haveHead["_"] {
			n++
			b2.WriteString(inner + "_ {\n" + inner + "}\n")
		}
		return makeAction(n, b2.String())
	}
	return codeAction{}, false
}

// organizeImportsAction sorts the file's leading import lines and drops
// duplicates, when they are not in order already.
func (s *Server) organizeImportsAction(f srcFile) (codeAction, bool) {
	text := f.text.s
	ct := code(f.toks)
	var lines []string
	first, last := -1, -1
	for _, r := range items(text, ct) {
		w := word(text, ct, r[0])
		if w != "import" {
			if first >= 0 {
				break
			}
			continue
		}
		a := strings.LastIndexByte(text[:ct[r[0]].Start], '\n') + 1
		b := lineEnd(text, ct[r[1]].End)
		if first < 0 {
			first = a
		} else if strings.TrimSpace(text[last:a]) != "" {
			break // a comment between imports: leave the block alone
		}
		last = b
		lines = append(lines, strings.TrimSpace(text[a:b]))
	}
	if len(lines) < 2 {
		return codeAction{}, false
	}
	sorted := append([]string(nil), lines...)
	sort.Strings(sorted)
	uniq := sorted[:0]
	for i, l := range sorted {
		if i == 0 || l != sorted[i-1] {
			uniq = append(uniq, l)
		}
	}
	if strings.Join(uniq, "\n") == strings.Join(lines, "\n") {
		return codeAction{}, false
	}
	u8 := s.utf8.Load()
	return codeAction{Title: "Organise imports", Kind: "source.organizeImports",
		Edit: &workspaceEdit{Changes: map[string][]textEdit{s.uriOf(f.path): {{Range: f.text.span(first, last, u8), NewText: strings.Join(uniq, "\n")}}}}}, true
}

// executeCommand runs a command of a code action: mk.explain asks the
// client to show the code's explain file.
func (s *Server) executeCommand(p struct {
	Command   string `json:"command"`
	Arguments []any  `json:"arguments"`
}) (any, *rpcError) {
	if p.Command != explainCommand || len(p.Arguments) < 1 {
		return nil, &rpcError{Code: codeInvalidParams, Message: "unknown command " + p.Command}
	}
	code, _ := p.Arguments[0].(string)
	path := ""
	if len(p.Arguments) > 1 {
		path, _ = p.Arguments[1].(string)
	}
	var r *root
	if path != "" {
		r = s.rootOfPath(path)
	}
	if r == nil {
		return nil, &rpcError{Code: codeInvalidParams, Message: "mk.explain needs a code and a path"}
	}
	u := s.explainURI(r, code)
	if u == "" {
		return nil, &rpcError{Code: codeInvalidParams, Message: "no explanation for " + code}
	}
	s.requestN++
	_ = s.out.send(map[string]any{"jsonrpc": "2.0", "id": "mk-show-" + itoa(s.requestN), "method": "window/showDocument",
		"params": map[string]any{"uri": u, "takeFocus": true}})
	return nil, nil
}
