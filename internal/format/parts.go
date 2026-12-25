// Why: an editor that formats a selection may change nothing outside it, and
// a part of the file's new layout is right only if it is put in the place of
// the same code.
//
// What: LayoutRange, the parts of a file's new layout that lie in a range of
// lines, and Part.
//
// How: Layout keeps the tokens but for a trailing comma, so the old and the
// new text are walked token by token. Where both break the line before the
// same token, both can be cut; between two cuts stands the same code in its
// old and its new lines. Such a part is applied whole or not at all. Lines
// are never paired by their number or by their text.

package format

import (
	"strings"

	"mk/internal/ast"
	"mk/internal/source"
	"mk/internal/syntax"
)

// Part replaces the lines From to To-1 of a text, counted from 0, by Text,
// which is whole lines with LF ends.
type Part struct {
	From, To int
	Text     string
}

// LayoutRange lays raw out and gives the changes that lie wholly in its lines
// from to to, in order; no two of them touch.
func LayoutRange(path string, raw []byte, from, to int) ([]Part, error) {
	out, err := Layout(path, raw)
	if err != nil {
		return nil, err
	}
	var in []Part
	for _, p := range layoutParts(source.Normalize(raw), string(out)) {
		if p.From < from || p.To > to+1 || p.From == p.To && p.From > to {
			continue
		}
		if n := len(in); n > 0 && in[n-1].To == p.From {
			in[n-1].To = p.To
			in[n-1].Text += p.Text
			continue
		}
		in = append(in, p)
	}
	return in, nil
}

// lineTok is a token with its first and last line.
type lineTok struct {
	kind        ast.TokenKind
	text        string // without its blanks: a comment or a text may be reindented
	first, last int
}

func lineToks(text string) []lineTok {
	toks, _ := syntax.Lex(0, text)
	var out []lineTok
	line, at := 0, uint32(0)
	for _, t := range toks {
		if t.Len == 0 || t.Kind == ast.TokWhitespace || t.Kind == ast.TokNewline || t.Kind == ast.TokTerm {
			continue
		}
		s := text[t.Start:t.End()]
		line += strings.Count(text[at:t.Start], "\n")
		at = t.Start
		out = append(out, lineTok{t.Kind, strings.Join(strings.Fields(s), " "), line, line + strings.Count(strings.TrimRight(s, "\n"), "\n")})
	}
	return out
}

// layoutParts are the changed parts between old and its layout nu.
func layoutParts(old, nu string) []Part {
	if old == nu {
		return nil
	}
	open := old != "" && !strings.HasSuffix(old, "\n") // its last line has no end
	if open {
		old += "\n"
	}
	x, y := strings.SplitAfter(old, "\n"), strings.SplitAfter(nu, "\n")
	x, y = x[:len(x)-1], y[:len(y)-1]
	a, b := lineToks(old), lineToks(nu)
	var out []Part
	ax, ay := 0, 0 // the last cut
	cut := func(i, j int, blank bool) {
		p, q := x[ax:i], y[ay:j]
		at := ax
		ax, ay = i, j
		for blank && len(p) > 0 && len(q) > 0 && p[0] == q[0] {
			p, q, at = p[1:], q[1:], at+1
		}
		if s := strings.Join(q, ""); s != strings.Join(p, "") {
			out = append(out, Part{at, at + len(p), s})
		}
	}
	i, j, endA, endB := 0, 0, -1, -1 // the next tokens, and the lines the last ones end on
	comma := func(ts []lineTok, k int) bool { return k < len(ts) && ts[k].kind == ast.TokComma }
	for i < len(a) || j < len(b) {
		switch {
		case i < len(a) && j < len(b) && a[i].kind == b[j].kind && a[i].text == b[j].text:
			if a[i].first > endA && b[j].first > endB {
				cut(endA+1, endB+1, false)
				cut(a[i].first, b[j].first, true)
			}
			endA, endB = a[i].last, b[j].last
			i, j = i+1, j+1
		case comma(a, i):
			endA = a[i].last
			i++
		case comma(b, j):
			endB = b[j].last
			j++
		case i+1 < len(a) && a[i].kind == ast.TokLParen && a[i+1].kind == ast.TokRParen:
			// Print's empty record goes.
			endA = a[i+1].last
			i += 2
		default:
			// Not the same tokens: the rest is one part.
			cut(len(x), len(y), false)
			return out
		}
	}
	cut(endA+1, endB+1, false)
	cut(len(x), len(y), true)
	if open && (len(out) == 0 || out[len(out)-1].To < len(x)) {
		out = append(out, Part{len(x) - 1, len(x), x[len(x)-1]})
	}
	return out
}
