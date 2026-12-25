// Why: two changes of release 1.3 break 1.2 code in ways a tool can
// repair: `become` became a keyword, and std.core's StackSize gained a
// variant. A rename also leaves behind the holes of strings that name what it
// renamed.
//
// What: the `mk fix` rounds becomeFixes (with becomeStatement), holeFixes
// (with holeProblem, holesNamed and the hole fact helpers) and
// stackSizeFixes (with namesBothSizes, e0306At and underscoreArm).
//
// How:
//
//   - `become` is a keyword from 1.3: every identifier spelled
//     become in a package file is renamed become_. A become that reads as
//     the statement, at a statement's start and followed by its call's
//     operand, is the keyword and stays. In a package that already has a
//     name like become_ the rename would merge two names, so it is left to
//     the diagnostics' own fixes. So is one with an item that uses the name
//     and has a `become (x)`, which may be the statement or a call of the
//     name.
//   - StackSize gains Bytes in 1.3: a user match over std.core's
//     StackSize that names both 1.2
//     variants and has no `_` arm gains one that panics, so it stays
//     exhaustive. It runs where the match is E0306 because the enum has a
//     member past Default and Large.
//
// All are rewrite rounds of the fix loop (fix.go): their candidates join
// the proven fixes while the package has diagnostics, and the loop keeps
// them only when its recompile shows progress.

package driver

import (
	"strings"

	"mk/internal/ast"
	checker "mk/internal/check"
	"mk/internal/diag"
	"mk/internal/resolve"
	"mk/internal/source"
	"mk/internal/syntax"
	"mk/internal/types"
)

// becomeWhy is the AppliedFix reason of the rename.
const becomeWhy = "become is a keyword from 1.3: a name spelled become is become_"

// becomeFixes are the rename's candidates, one per package file that spells
// become as a name. There are none while the package has a name that become_
// would collide with, unless begun: the round has renamed other files, and
// the name is its own. Nor are there any while an item leaves open which of
// its becomes are the name.
func (s *Session) becomeFixes(res Result, ov *overlay, begun bool) []fixCand {
	if res.Sources == nil {
		return nil
	}
	var out []fixCand
	for _, f := range res.Sources.Files() {
		path := s.osPath(res.Sources, f.ID, ov)
		if path == "" || !strings.Contains(strings.ToLower(f.Text), "become") {
			continue
		}
		toks, _ := syntax.Lex(f.ID, f.Text)
		var edits []diag.Edit
		depth := 0
		name, either := false, false // the item's: a name become, a `become (`
		for i, tk := range toks {
			switch tk.Kind {
			case ast.TokLBrace:
				depth++
			case ast.TokRBrace:
				if depth--; depth <= 0 {
					depth, name, either = 0, false, false
				}
			}
			if tk.Kind == ast.TokIdent && resolve.Fold(tk.Text(f.Text)) == "become" && !begun {
				return nil
			}
			if tk.Kind != ast.TokBecome {
				continue
			}
			if becomeStatement(toks, i) {
				either = either || nextIs(toks, i, ast.TokLParen)
			} else {
				name = true
				edits = append(edits, diag.Edit{Span: tk.Span(f.ID), Text: "become_"})
			}
			if name && either {
				return nil
			}
		}
		if len(edits) == 0 {
			continue
		}
		out = append(out, fixCand{path: path, edits: edits, applied: AppliedFix{Code: diag.E0102, At: posText(res, edits[0].Span), Why: becomeWhy}})
	}
	return out
}

// holeFixes follow the renames of the chain, renamed from old name to new,
// into text they cannot reach: a format string whose hole names a record
// field by the old name (E0201, or E0706 in a named format: the shorthand
// `(gen)` is now `(gen_)`), or,
// for become, a path through a struct field (`{r.become}`), and an asm
// template whose hole names an operand passed by the old name (E1104 hole).
// Only the string a diagnostic points at is edited, and in it only the hole
// path segments spelled the old name; `{{`, escapes and literal text are
// kept. The fix loop's recompile proves each.
func (s *Session) holeFixes(res Result, ov *overlay, renamed map[string][]string) []fixCand {
	if res.Sources == nil {
		return nil
	}
	var out []fixCand
	for _, e := range res.Report.Diags {
		d := e.Diag
		old := ""
		var texts []string
		switch d.Code {
		case diag.E0706:
			old, texts = holeProblem(d, renamed)
		case diag.E0201:
			// The hole itself, which reads the scope: the record's field or
			// the local it named has the new name.
			if old = holeFactText(d, "name"); renamed[old] != nil && inHole(res, d.At) {
				texts = renamed[old]
			}
		case diag.E1104:
			if holeFactText(d, "reason") == "hole" {
				old = holeFactText(d, "operand")
				texts = renamed[old]
			}
		}
		if len(texts) == 0 {
			continue
		}
		sf := res.Sources.File(d.At.File)
		if sf == nil || int(d.At.End) > len(sf.Text) || d.At.Start >= d.At.End {
			continue
		}
		path := s.osPath(res.Sources, d.At.File, ov)
		if path == "" {
			continue
		}
		holes := holesNamed(sf.Text[d.At.Start:d.At.End], old)
		if d.Code == diag.E0201 {
			holes = []int{0}
		}
		if len(holes) == 0 {
			continue
		}
		for _, text := range texts {
			var edits []diag.Edit
			for _, off := range holes {
				at := d.At.Start + uint32(off)
				edits = append(edits, diag.Edit{Span: source.Span{File: d.At.File, Start: at, End: at + uint32(len(old))}, Text: text})
			}
			why := "a hole named " + old + " names the field or operand renamed " + text
			out = append(out, fixCand{path: path, edits: edits, applied: AppliedFix{Code: d.Code, At: posText(res, d.At), Why: why}, d: d})
		}
	}
	return out
}

// inHole reports whether at is the first name of a hole: `{name`, then its end,
// its spec or its path.
func inHole(res Result, at source.Span) bool {
	text := res.Sources.File(at.File).Text
	if at.Start == 0 || text[at.Start-1] != '{' || int(at.End) >= len(text) {
		return false
	}
	return strings.IndexByte("}:.", text[at.End]) >= 0
}

// holeProblem is the renamed name E0706's problem is about, with the new
// names it may have: the first segment of a hole's path, when the record has
// the new name for a field, or become as a later segment (`{r.become}`, a
// field no 1.3 struct can have).
func holeProblem(d *diag.Diagnostic, renamed map[string][]string) (string, []string) {
	problem := holeFactText(d, "problem")
	i := strings.LastIndex(problem, ": ")
	if i < 0 {
		return "", nil
	}
	for k, seg := range strings.Split(problem[i+2:], ".") {
		if k > 0 {
			if seg == "become" {
				return seg, renamed[seg]
			}
			continue
		}
		for _, text := range renamed[seg] {
			if holeFactHas(d, "fields", text) {
				return seg, []string{text}
			}
		}
	}
	return "", nil
}

// holesNamed are the offsets in lit, a string literal's source text, of the
// hole path segments spelled name: for become in `{become}`, `{become:x}` and
// `{r.become}`, not in `{{become}}` nor inside an escape such as `\u{62}`.
func holesNamed(lit, name string) []int {
	var out []int
	for i := 0; i < len(lit); i++ {
		switch lit[i] {
		case '\\':
			if i+2 < len(lit) && lit[i+1] == 'u' && lit[i+2] == '{' {
				if j := strings.IndexByte(lit[i:], '}'); j >= 0 {
					i += j
					continue
				}
			}
			i++
		case '{':
			if i+1 < len(lit) && lit[i+1] == '{' {
				i++
				continue
			}
			j := i + 1
			for j < len(lit) && (lit[j] == '_' || lit[j] == '.' || lit[j] >= 'a' && lit[j] <= 'z' || lit[j] >= 'A' && lit[j] <= 'Z' || lit[j] >= '0' && lit[j] <= '9') {
				j++
			}
			if j >= len(lit) || lit[j] != '}' && lit[j] != ':' {
				continue
			}
			at := i + 1
			for _, seg := range strings.Split(lit[i+1:j], ".") {
				if seg == name {
					out = append(out, at)
				}
				at += len(seg) + 1
			}
			i = j
		case '}':
			if i+1 < len(lit) && lit[i+1] == '}' {
				i++
			}
		}
	}
	return out
}

// holeFactText is d's text fact key, "" when absent.
func holeFactText(d *diag.Diagnostic, key string) string {
	for _, f := range d.Facts {
		if f.Key == key && f.Value.Kind == diag.FactText {
			return f.Value.Str
		}
	}
	return ""
}

// holeFactHas reports whether d's list fact key holds the text s.
func holeFactHas(d *diag.Diagnostic, key, s string) bool {
	for _, f := range d.Facts {
		if f.Key == key {
			for _, v := range f.Value.List {
				if v.Kind == diag.FactText && v.Str == s {
					return true
				}
			}
		}
	}
	return false
}

// nextIs reports whether the token after toks[i], blanks and comments left
// out, is of kind k.
func nextIs(toks []ast.Token, i int, k ast.TokenKind) bool {
	for i++; i < len(toks) && toks[i].Kind.IsTrivia() && toks[i].Kind != ast.TokNewline; i++ {
	}
	return i < len(toks) && toks[i].Kind == k
}

// becomeStatement reports whether toks[i], the word become, starts a become
// statement: the first token of a statement (after a statement's end, a
// `{` or a `;`) followed on its line by a name or a parenthesized operand
// set apart by a space. Anything else (a name declared, assigned, read,
// called as `become(x)`, a field or a label) was a 1.2 identifier.
func becomeStatement(toks []ast.Token, i int) bool {
	sig := func(j, step int) int {
		for j += step; j >= 0 && j < len(toks); j += step {
			switch toks[j].Kind {
			case ast.TokWhitespace, ast.TokComment, ast.TokDocComment:
				continue
			}
			return j
		}
		return -1
	}
	p := sig(i, -1)
	if p >= 0 {
		switch toks[p].Kind {
		case ast.TokTerm, ast.TokNewline, ast.TokLBrace, ast.TokSemi:
		default:
			return false
		}
	}
	n := sig(i, 1)
	if n < 0 {
		return false
	}
	switch toks[n].Kind {
	case ast.TokIdent:
		return true
	case ast.TokLParen:
		return toks[n].Start > toks[i].End() // `become (f)(x)`, not 1.2's call `become(x)`
	}
	return false
}

// stackSizeWhy is the AppliedFix reason of the StackSize round.
const stackSizeWhy = "StackSize gains Bytes in 1.3: a match naming Default and Large gains a `_` arm"

// stackSizeFixes are the StackSize round's candidates: one edit per user
// match over std.core.StackSize that is E0306, names Default and Large, and
// has no arm that matches every value.
func (s *Session) stackSizeFixes(res Result, ov *overlay) []fixCand {
	if s == nil || s.w == nil || s.w.in == nil || s.w.tab == nil || s.w.items == nil {
		return nil
	}
	key := types.ItemKey("std.core", "StackSize")
	var out []fixCand
	s.unitBodies(ov, res, func(b *checker.Body, path, text string) {
		ast.Inspect(b.Node, func(n ast.Node) bool {
			if _, lit := n.(*ast.FnLit); lit && n != b.Node {
				return false // a literal is a unit of its own
			}
			m, ok := n.(*ast.MatchStmt)
			if !ok || m.X == nil {
				return true
			}
			t := b.TypeOf(m.X.ID())
			for s.w.tab.Kind(t) == types.KRef || s.w.tab.Kind(t) == types.KMut {
				t = s.w.tab.Get(t).Elem
			}
			ty := s.w.tab.Get(t)
			if ty.Kind != types.KNamed || s.w.items.Get(ty.Item).Key != key || !namesBothSizes(m, s.w.in.Str) {
				return true
			}
			if !e0306At(res, m) {
				return true
			}
			if ed, ok := underscoreArm(text, m); ok {
				ed.Span.File = m.Span().File
				out = append(out, fixCand{path: path, edits: []diag.Edit{ed}, applied: AppliedFix{Code: diag.E0306, At: posText(res, m.Span()), Why: stackSizeWhy}})
			}
			return true
		})
	})
	return out
}

// namesBothSizes reports whether m's arms name StackSize's 1.2 variants,
// Default and Large, and none matches every value.
func namesBothSizes(m *ast.MatchStmt, str func(source.Symbol) string) bool {
	seen := map[string]bool{}
	var walk func(p ast.Pattern) bool
	walk = func(p ast.Pattern) bool {
		switch p := p.(type) {
		case *ast.WildcardPattern, *ast.NamePattern:
			return false
		case *ast.VariantPattern:
			if p.Name != nil {
				seen[str(p.Name.Name)] = true
			}
		case *ast.PathPattern:
			if p.Path != nil && len(p.Path.Names) > 0 {
				seen[str(p.Path.Names[len(p.Path.Names)-1].Name)] = true
			}
		case *ast.AltPattern:
			for _, a := range p.Alts {
				if !walk(a) {
					return false
				}
			}
		}
		return true
	}
	for _, a := range m.Arms {
		if a == nil || a.Pat == nil || a.Guard != nil || !walk(a.Pat) {
			return false
		}
	}
	return seen["Default"] && seen["Large"]
}

// e0306At reports whether the report has E0306 at match m.
func e0306At(res Result, m *ast.MatchStmt) bool {
	sp := m.Span()
	for _, e := range res.Report.Diags {
		if d := e.Diag; d.Code == diag.E0306 && d.At.File == sp.File && d.At.Start >= sp.Start && d.At.Start < sp.End {
			return true
		}
	}
	return false
}

// underscoreArm is the edit adding `_ { Panic(...) }` as m's last arm, on
// lines of its own one level past the indentation of the match's line; a
// closing brace that ends the last arm's line moves to a line of its own,
// as check's futureArm writes the open-set arm.
func underscoreArm(text string, m *ast.MatchStmt) (diag.Edit, bool) {
	sp := m.Span()
	brace := int(sp.End) - 1
	if brace < 0 || brace >= len(text) || text[brace] != '}' {
		return diag.Edit{}, false
	}
	line := strings.LastIndexByte(text[:sp.Start], '\n') + 1
	indent := 0
	for line+indent < len(text) && text[line+indent] == ' ' {
		indent++
	}
	pad := strings.Repeat(" ", indent)
	arm := pad + "    _ {\n" + pad + "        Panic(\"StackSize gained a member this match does not handle\")\n" + pad + "    }\n"
	bl := strings.LastIndexByte(text[:brace], '\n') + 1
	if strings.TrimLeft(text[bl:brace], " \t") == "" {
		return diag.Edit{Span: source.Span{Start: uint32(bl), End: uint32(bl)}, Text: arm}, true // the brace starts its line
	}
	at := brace
	for at > 0 && (text[at-1] == ' ' || text[at-1] == '\t') {
		at--
	}
	return diag.Edit{Span: source.Span{Start: uint32(at), End: uint32(brace)}, Text: "\n" + arm + pad}, true
}
