// Why: a short form that means exactly what a longer one means is worth its
// place in the language only if the formatter writes it everywhere; then a
// reader meets one spelling, and nobody has to choose.
//
// What: SourceAt (format a file for a language version), Layout (the layout
// alone), settle, the loop of the two, and the machinery of the rewrites:
// group, edit, upgrade, applyGroups.
//
// How: the rules (upgrade_short.go, upgrade_try.go, upgrade_if.go) read the
// tree of text that is laid out and give groups of edits; a group is applied
// whole or not at all. The result is parsed, and expand.go checks that it
// spells the same long form as before. Layout and rewriting alternate until
// neither changes the text, so formatting the output again gives the output.
// The first run of the loop lays out without wrapping long lines, so that no
// line is wrapped which a rewrite then makes short.

package format

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"mk/internal/ast"
	"mk/internal/source"
	"mk/internal/syntax"
)

// maxRounds bounds the loop of layout and rewriting. Every rewrite removes a
// brace, a `try` or a repeated name, or closes a run of lines, so the loop
// ends by itself; a file that reaches the bound is a fault of the rules.
const maxRounds = 1000

// tree is a text that parsed, with its file.
type tree struct {
	text string
	file *ast.File
}

func parseText(path, text string) (tree, error) {
	f := source.NewSourceMap().Add(cleanPath(path), []byte(text))
	file, ds := syntax.ParseFile(f, source.NewInterner(), syntax.Options{AllowBodiless: true})
	if len(ds) > 0 {
		line, col := lineCol(text, ds[0].At.Start)
		return tree{}, &SyntaxError{Count: len(ds), First: fmt.Sprintf("%d:%d: %s", line, col, ds[0].Message)}
	}
	return tree{text, file}, nil
}

// versionOf is the version Source writes for: VersionFor's for a file that
// exists or has an absolute path (an editor's buffer that is not saved yet),
// and the newest for a name that is only a name.
func versionOf(path string) Version {
	if !filepath.IsAbs(path) {
		if _, err := os.Stat(path); err != nil {
			return Newest
		}
	}
	return VersionFor(path)
}

// Source formats one file's bytes for the language version of its package.
// path is used for that and in messages. A file that does not lex and parse
// cleanly is a *SyntaxError; a guard failure is a *GuardError. The result
// ends with one newline (an empty file stays empty) and uses LF line ends.
func Source(path string, raw []byte) ([]byte, error) {
	return SourceAt(path, raw, versionOf(path))
}

// SourceAt is Source with the forms that version v of the language has.
func SourceAt(path string, raw []byte, v Version) ([]byte, error) {
	return settle(path, raw, func(t tree) []group { return upgrades(t, v) })
}

// Layout lays a file out and rewrites no form: every change is one of line
// breaks, spaces and trailing commas, so a part of it is safe to apply alone,
// as an editor does that formats a selection.
func Layout(path string, raw []byte) ([]byte, error) {
	return settle(path, raw, func(tree) []group { return nil })
}

func settle(path string, raw []byte, rules func(tree) []group) ([]byte, error) {
	cur, err := parseText(path, source.Normalize(raw))
	if err != nil {
		return nil, err
	}
	for _, wrap := range []bool{false, true} {
		for round := 0; ; round++ {
			if round == maxRounds {
				return nil, &GuardError{Msg: "the rewrites do not settle"}
			}
			out, err := tokens(cur.text, cur.file.Tokens, formsOf(cur.file, wrap))
			if err != nil {
				return nil, err
			}
			// The token guard compares kinds and texts, so it cannot see a
			// change of adjacency the parser gives meaning to: the output of
			// a file that parsed must parse too, or nothing is returned.
			if string(out) != cur.text {
				if cur, err = parseText(path, string(out)); err != nil {
					return nil, noParse(err)
				}
			}
			next := applyGroups(path, cur, rules(cur))
			if next.file == cur.file {
				break
			}
			cur = next
		}
	}
	return []byte(cur.text), nil
}

func noParse(err error) error {
	var se *SyntaxError
	if errors.As(err, &se) {
		return &GuardError{Msg: "the formatted text does not parse: " + se.First}
	}
	return err
}

// edit replaces text[start:end] by ins.
type edit struct {
	start, end uint32
	ins        string
}

// group is the edits of one rewrite, which make sense only together. rule
// names it for the tests and the counts.
type group struct {
	rule  string
	edits []edit
}

// upgrades are the rewrites version v allows in t.
func upgrades(t tree, v Version) []group {
	var gs []group
	if v.AtLeast(V014) {
		gs = append(gs, shorthands(t)...)
		gs = append(gs, elseJumps(t)...)
	}
	gs = append(gs, tryBlocks(t, v)...)
	return append(gs, conditions(t, v)...)
}

// leftAlone, set by tests, is told of every group applyGroups refuses.
var leftAlone func(path string, g group, err error)

// applied, set by tests and by the count of rewrites, is told of every group
// that applyGroups applies.
var applied func(path string, g group)

// rewrites, set by tests, is told of every rewrite that is tried.
var rewrites func()

// applyGroups applies the groups that do not touch each other; the others
// come up again in the next round. A group whose result does not parse, or
// does not mean the same, is left out: `Assert` may stand after `try` and be
// a foreign habit at the start of a line. It returns t when none applies.
func applyGroups(path string, t tree, gs []group) tree {
	if len(gs) == 0 {
		return t
	}
	taken := make([]bool, len(t.text)+1) // the offsets that edits in use meet
	var use []group
	for _, g := range gs {
		if !touches(taken, g.edits) {
			for _, e := range g.edits {
				for i := e.start; i <= e.end; i++ {
					taken[i] = true
				}
			}
			use = append(use, g)
		}
	}
	use, next, err := goodGroups(path, t, use)
	if err != nil {
		return t
	}
	if applied != nil {
		for _, g := range use {
			applied(path, g)
		}
	}
	return next
}

// goodGroups are the groups of gs that can be applied together, and t with
// them applied; an error when there are none. A fault is found by halves, so
// one bad group among many costs few parses.
func goodGroups(path string, t tree, gs []group) ([]group, tree, error) {
	next, err := rewrite(path, t, gs)
	if err == nil {
		return gs, next, nil
	}
	if len(gs) == 1 {
		if leftAlone != nil {
			leftAlone(path, gs[0], err)
		}
		return nil, tree{}, err
	}
	a, ta, errA := goodGroups(path, t, gs[:len(gs)/2])
	b, tb, errB := goodGroups(path, t, gs[len(gs)/2:])
	switch {
	case errA != nil:
		return b, tb, errB
	case errB != nil:
		return a, ta, nil
	}
	both := slices.Concat(a, b)
	if next, err := rewrite(path, t, both); err == nil {
		return both, next, nil
	}
	return a, ta, nil // the others come up again in the next round
}

// touches reports whether an edit of es meets an offset in taken.
func touches(taken []bool, es []edit) bool {
	for _, e := range es {
		if slices.Contains(taken[e.start:e.end+1], true) {
			return true
		}
	}
	return false
}

// sortEdits sorts es by place, an insertion before a replacement there.
func sortEdits(es []edit) {
	slices.SortStableFunc(es, func(a, b edit) int {
		if a.start != b.start {
			return int(a.start) - int(b.start)
		}
		return int(a.end) - int(b.end)
	})
}

// rewrite is t with gs applied, parsed and checked against t.
func rewrite(path string, t tree, gs []group) (tree, error) {
	if rewrites != nil {
		rewrites()
	}
	var es []edit
	for _, g := range gs {
		es = append(es, g.edits...)
	}
	sortEdits(es)
	var b strings.Builder
	at := uint32(0)
	for _, e := range es {
		b.WriteString(t.text[at:e.start])
		b.WriteString(e.ins)
		at = e.end
	}
	b.WriteString(t.text[at:])
	next, err := parseText(path, b.String())
	if err != nil {
		return tree{}, err
	}
	return next, sameLongForm(t, next)
}

// tokAt is the index of the token of t that starts at off.
func tokAt(toks []ast.Token, off uint32) int {
	i, _ := slices.BinarySearchFunc(toks, off, func(t ast.Token, off uint32) int { return int(t.Start) - int(off) })
	for i < len(toks) && toks[i].Len == 0 { // a terminator before it
		i++
	}
	return i
}

// comment reports whether a comment starts in text[start:end) of t.
func (t tree) comment(start, end uint32) bool {
	for i := tokAt(t.file.Tokens, start); i < len(t.file.Tokens) && t.file.Tokens[i].Start < end; i++ {
		if isComment(t.file.Tokens[i].Kind) {
			return true
		}
	}
	return false
}

// oneLine reports whether text[start:end) holds no line break.
func (t tree) oneLine(start, end uint32) bool {
	return !strings.Contains(t.text[start:end], "\n")
}

// lineStart is the offset of the start of the line that off is on.
func (t tree) lineStart(off uint32) uint32 {
	return uint32(strings.LastIndexByte(t.text[:off], '\n') + 1)
}

// inspect calls f for every node of the file outside `quote { }`, whose
// tokens are a program's data and stay as they are.
func inspect(file *ast.File, f func(ast.Node)) {
	ast.Inspect(file, func(n ast.Node) bool {
		if n == nil {
			return false
		}
		if _, ok := n.(*ast.QuoteExpr); ok {
			return false
		}
		f(n)
		return true
	})
}
