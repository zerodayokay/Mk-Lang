// Why: a hole of a format reads the scope, so a record that only repeats
// names, `Print(w, "{n}\n", (n))`, says everything twice.
//
// What: the round `hole-name` (holeNames) of `mk fix --canonical`: it takes
// out each field of a Print-shaped call's record whose value the hole can
// name itself, and the record when none is left.
//
// How: the format is a string literal and the record a record literal, both
// written in the call. A field goes when its value is a name or a field path
// P: `n`, `n: n`, and `line: r.line`, whose holes `{line}` become `{r.line}`.
// Of a value that is not copied only the loan `x: &x` goes, since that is what
// the hole takes. The rest is about what the recheck cannot see:
//   - the holes are read before every written field. A field that stands after
//     one that may write (steady says which cannot) therefore stays: in
//     `(m: Bump(mut n), n)` the hole would print the old n;
//   - a path whose first name is a field that stays would name that field;
//   - a renamed hole must leave the literal within the line limit, which
//     mk fmt cannot break;
//   - a call with a comment in its record is left as written;
//   - a function that does more with the record than format it (onlyFormats)
//     could tell another record: there the holes must make the same one.
// Whether the name may be read there at all, and whether a loan that a later
// field writes to stands, the recheck decides.

package driver

import (
	"slices"
	"strings"
	"unicode/utf8"

	"mk/internal/ast"
	checker "mk/internal/check"
	"mk/internal/diag"
	"mk/internal/format"
	"mk/internal/resolve"
	"mk/internal/source"
	"mk/internal/types"
)

func (s *Session) holeNames(res Result, ov *overlay) []fixCand {
	if s.w == nil || s.w.sem5 == nil {
		return nil
	}
	var out []fixCand
	s.unitBodies(ov, res, func(b *checker.Body, path, text string) {
		inspectBodyOwn(b, func(n ast.Node) bool {
			call, ok := n.(*ast.CallExpr)
			if !ok {
				return true
			}
			lit, rec := s.formatAndRecord(b, call)
			if rec == nil || hasCommentSpan(b.File, lit.Span().End, rec.Span().End) || int(rec.Span().End) > len(text) {
				return true
			}
			paths := s.holePaths(b, lit, rec, text)
			if !s.onlyFormats(s.calledItem(b, call.Fun)) && !s.sameRecord(lit, rec, paths) {
				return true
			}
			if edits := holeEdits(lit, rec, paths, text); len(edits) > 0 {
				if ed, ok := oneLine(b.File, call, rec, paths, edits, text); ok {
					edits = []diag.Edit{ed}
				}
				out = append(out, fixCand{path: path, edits: edits,
					applied: AppliedFix{At: posText(res, call.Span()), Why: "a hole reads the name itself"}})
			}
			return true
		})
	})
	sortCands(out)
	return out
}

// formatAndRecord are the last two arguments of a Print-shaped call when they
// are a string literal with holes and a record literal with fields.
func (s *Session) formatAndRecord(b *checker.Body, call *ast.CallExpr) (*ast.BasicLit, *ast.RecordLit) {
	n := len(call.Args)
	if n < 2 || call.Args[n-1] == nil || call.Args[n-2] == nil || call.Args[n-1].Name != nil || call.Args[n-2].Name != nil {
		return nil, nil
	}
	lit, ok := call.Args[n-2].Value.(*ast.BasicLit)
	if !ok || len(lit.Holes) == 0 {
		return nil, nil
	}
	rec, ok := call.Args[n-1].Value.(*ast.RecordLit)
	if !ok || len(rec.Fields) == 0 || slices.ContainsFunc(rec.Fields, func(f *ast.RecField) bool { return f == nil || f.Name == nil }) {
		return nil, nil
	}
	switch call.Fun.(type) {
	case *ast.Ident, *ast.FieldExpr:
	default:
		return nil, nil
	}
	if s.printShaped(s.calledItem(b, call.Fun), s.w.sem5.known.Format) {
		return lit, rec
	}
	return nil, nil
}

// sameRecord reports whether the record that the holes of lit make is rec: they
// name its fields, in its order, and nothing else.
func (s *Session) sameRecord(lit *ast.BasicLit, rec *ast.RecordLit, paths []string) bool {
	var names []source.Symbol
	for _, h := range lit.Holes {
		id, ok := h.(*ast.Ident)
		if !ok {
			return false
		}
		if !slices.Contains(names, id.Name) {
			names = append(names, id.Name)
		}
	}
	if len(names) != len(rec.Fields) {
		return false
	}
	for i, f := range rec.Fields {
		if names[i] != f.Name.Name || paths[i] != s.w.in.Str(f.Name.Name) {
			return false
		}
	}
	return true
}

// calledItem is the function or method a call names, NoItem for another value.
func (s *Session) calledItem(b *checker.Body, fun ast.Expr) types.ItemID {
	switch u := bodyUse(b, fun.ID()); u.Kind {
	case checker.UseItem, checker.UseMethod:
		return u.Item
	}
	m, i := s.moduleOfFile(b.File.Span().File)
	if m == nil || m.info == nil || i < 0 || i >= len(m.info.Files) || m.info.Files[i] == nil {
		return types.NoItem
	}
	if r := s.refOf(m.info.Files[i], fun.ID()); r.Kind == resolve.RefItem {
		return types.ItemID(r.A)
	}
	return types.NoItem
}

// holePaths is, for each field of rec, the path its holes read once the field
// is gone, or "" for a field that stays.
func (s *Session) holePaths(b *checker.Body, lit *ast.BasicLit, rec *ast.RecordLit, text string) []string {
	in := s.w.in
	paths := make([]string, len(rec.Fields))
	roots := make([]source.Symbol, len(rec.Fields))
	for i, f := range rec.Fields {
		paths[i], roots[i] = s.holePath(b, f, text)
	}
	stay := func(i int) bool { was := paths[i]; paths[i] = ""; return was != "" }
	for again := true; again; {
		again = false
		wrote := false
		for i, f := range rec.Fields {
			if paths[i] == "" {
				wrote = wrote || !steady(f.Value)
				continue
			}
			taken := false
			for j, g := range rec.Fields {
				taken = taken || paths[j] == "" && g.Name.Name == roots[i]
			}
			if wrote || taken || paths[i] != in.Str(f.Name.Name) && !holesFit(lit, f, paths[i], text) {
				again = stay(i) || again
				wrote = wrote || !steady(f.Value)
			}
		}
	}
	return paths
}

// holePath is the path a hole would name f's value by, and its first name;
// "" when a hole cannot.
func (s *Session) holePath(b *checker.Body, f *ast.RecField, text string) (string, source.Symbol) {
	x := f.Value
	if x == nil {
		x = f.Name
	}
	lent := false
	if u, ok := x.(*ast.UnaryExpr); ok && u.Op == ast.TokAmp {
		x, lent = u.X, true
	}
	for y := x; ; {
		switch e := y.(type) {
		case *ast.FieldExpr:
			y = e.X
			continue
		case *ast.Ident:
			sp, t := x.Span(), bodyType(b, x.ID())
			if !validSubSpan(text, sp.Start, sp.End) || t == types.NoType || t == types.Poison || s.copied(b, t) == lent {
				return "", 0
			}
			p := text[sp.Start:sp.End]
			if strings.ContainsAny(p, " \t\r\n/") || p == "true" || p == "false" { // `{true}` reads as text
				return "", 0
			}
			return p, e.Name
		}
		return "", 0
	}
}

// steady reports whether evaluating x writes nothing: it holds no call, no
// `mut` and no block. An expression of a kind not listed here may.
func steady(x ast.Expr) bool {
	ok := true
	if x != nil {
		ast.Inspect(x, func(n ast.Node) bool {
			switch n := n.(type) {
			case nil, *ast.Ident, *ast.BasicLit, *ast.FieldExpr, *ast.ParenExpr, *ast.BinaryExpr, *ast.IndexExpr:
			case *ast.UnaryExpr:
				ok = ok && n.Op != ast.TokMut
			default:
				ok = false
			}
			return ok
		})
	}
	return ok
}

// holesFit reports whether the literal, on a line of its own below the call's,
// stays within the line limit when the holes of f name p.
func holesFit(lit *ast.BasicLit, f *ast.RecField, p, text string) bool {
	sp := lit.Span()
	line := text[strings.LastIndexByte(text[:sp.Start], '\n')+1:]
	indent := len(line) - len(strings.TrimLeft(line, " \t"))
	width := utf8.RuneCountInString(text[sp.Start:sp.End])
	for _, h := range lit.Holes {
		if root := resolve.HoleRoot(h); root.Name == f.Name.Name {
			width += len(p) - int(root.Span().End-root.Span().Start)
		}
	}
	return indent+4+width+1 <= format.MaxLineWidth
}

// holeEdits takes the fields with a path out of rec, and rec out of the call
// when none is left, and renames the holes whose path is not the field's name.
func holeEdits(lit *ast.BasicLit, rec *ast.RecordLit, paths []string, text string) []diag.Edit {
	var edits []diag.Edit
	last := -1 // the last field that stays
	for i, p := range paths {
		if p == "" {
			last = i
		}
	}
	at := lit.Span()
	if last < 0 {
		at.Start, at.End = lit.Span().End, rec.Span().End
		edits = append(edits, diag.Edit{Span: at})
	}
	for i, f := range rec.Fields {
		if paths[i] == "" {
			continue
		}
		for _, h := range lit.Holes {
			root := resolve.HoleRoot(h)
			if sp := root.Span(); root.Name == f.Name.Name && text[sp.Start:sp.End] != paths[i] {
				edits = append(edits, diag.Edit{Span: sp, Text: paths[i]})
			}
		}
		switch {
		case last < 0:
		case i < last:
			at.Start, at.End = f.Span().Start, rec.Fields[i+1].Span().Start
			edits = append(edits, diag.Edit{Span: at})
		case i == last+1:
			at.Start, at.End = rec.Fields[last].Span().End, rec.Fields[len(paths)-1].Span().End
			edits = append(edits, diag.Edit{Span: at})
		}
	}
	slices.SortFunc(edits, func(a, b diag.Edit) int { return int(a.Span.Start) - int(b.Span.Start) })
	return edits
}

// oneLine is a call of several lines, with the edits holeEdits gives for
// paths, as one line; false when that does not fit or the call holds a
// comment. mk fmt would keep the lines the call has.
func oneLine(file *ast.File, call *ast.CallExpr, rec *ast.RecordLit, paths []string, edits []diag.Edit, text string) (diag.Edit, bool) {
	sp := call.Span()
	if !validSubSpan(text, sp.Start, sp.End) || !strings.Contains(text[sp.Start:sp.End], "\n") || hasCommentSpan(file, sp.Start, sp.End) {
		return diag.Edit{}, false
	}
	var args []string
	for _, a := range call.Args[:len(call.Args)-1] {
		if a == nil {
			return diag.Edit{}, false
		}
		arg, at := "", a.Span().Start
		for _, e := range edits { // the renamed holes
			if e.Span.Start >= at && e.Span.End <= a.Span().End {
				arg += text[at:e.Span.Start] + e.Text
				at = e.Span.End
			}
		}
		args = append(args, arg+text[at:a.Span().End])
	}
	var stay []string
	for i, f := range rec.Fields {
		if paths[i] == "" {
			stay = append(stay, text[f.Span().Start:f.Span().End])
		}
	}
	if len(stay) > 0 {
		args = append(args, "("+strings.Join(stay, ", ")+")")
	}
	one := text[sp.Start:call.Fun.Span().End] + "(" + strings.Join(args, ", ") + ")"
	if strings.Contains(one, "\n") || !fits(text, sp.Start, one, sp.End) {
		return diag.Edit{}, false
	}
	return diag.Edit{Span: sp, Text: one}, true
}
