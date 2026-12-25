// Why: mk fmt rewrites forms, so its output must be shown to mean what the
// input meant by a check that shares nothing with the formatter's own.
//
// What: TestFormatKeepsMeaning over std, the kits, the Dogfoods and tests,
// and expanded, the tree of a file with every short form written out.
//
// How: expanded prints the tree without spans. The lines of a try block get
// their `try` (but a block whose last line would be a value there, and is none
// in the block, stays one), a condition is the list of its tests (nested ifs, commas and
// `&&` alike), a jump handler has no braces and `x` is `x: x`. The comments
// are compared in their order beside it.

package format

import (
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"mk/internal/ast"
	"mk/internal/source"
	"mk/internal/syntax"
)

type expandedTree struct {
	b    strings.Builder
	file *ast.File
	text string
	in   *source.Interner
	// still are the statements whose value nothing takes, value the blocks
	// whose last line may be one.
	still map[ast.Node]bool
	value map[*ast.Block]bool
}

// expanded is the long form of text as a tree, with its comments; ok is
// false when it does not parse.
func expanded(text string) (out string, ok bool) {
	in := source.NewInterner()
	file, ds := syntax.ParseFile(source.NewSourceMap().Add("a.mk", []byte(text)), in, syntax.Options{AllowBodiless: true})
	if len(ds) > 0 {
		return "", false
	}
	e := &expandedTree{file: file, text: text, in: in, still: map[ast.Node]bool{}, value: map[*ast.Block]bool{}}
	for _, it := range file.Items {
		e.node(it)
	}
	for _, t := range file.Tokens {
		if isComment(t.Kind) {
			e.line("comment " + strings.TrimSpace(text[t.Start:t.End()]))
		}
	}
	return e.b.String(), true
}

func (e *expandedTree) line(s string) { e.b.WriteString(s + "\n") }

func (e *expandedTree) nodes(name string, f func()) {
	e.line(name + " {")
	f()
	e.line("}")
}

func (e *expandedTree) node(n ast.Node) {
	name, attrs := ast.Describe(n, e.in)
	switch n := n.(type) {
	case *ast.Block:
		e.nodes("Block", func() { e.stmts(n.Stmts, e.value[n]) })
		return
	case *ast.UnaryExpr:
		if n.Op == ast.TokTry {
			attrs = "try"
		}
	case *ast.ElseExpr:
		e.value[n.Handler] = !e.still[n]
	case *ast.MatchStmt:
		for _, a := range n.Arms {
			e.value[a.Body] = !e.still[n]
		}
	case *ast.IfStmt:
		var tests []string
		body := n
		for {
			if c, ok := body.Cond.(*ast.IsCond); ok {
				tests = append(tests, e.sub(c))
				break
			}
			if l, ok := body.Cond.(*ast.CondList); ok {
				for _, p := range l.Parts {
					tests = append(tests, e.tests(p)...)
				}
			} else {
				tests = append(tests, e.tests(body.Cond)...)
			}
			if body.Else != nil || len(body.Then.Stmts) != 1 {
				break
			}
			in, ok := body.Then.Stmts[0].(*ast.IfStmt)
			if !ok || in.Else != nil {
				break
			}
			if _, ok := in.Cond.(*ast.IsCond); ok {
				break
			}
			body = in
		}
		e.value[body.Then] = !e.still[n]
		if b, ok := body.Else.(*ast.Block); ok {
			e.value[b] = !e.still[n]
		} else if body.Else != nil {
			e.still[body.Else] = e.still[n]
		}
		e.nodes("IfStmt", func() {
			for _, t := range tests {
				e.nodes("test", func() { e.b.WriteString(t) })
			}
			e.node(body.Then)
			if body.Else != nil {
				e.node(body.Else)
			}
		})
		return
	case *ast.CallExpr:
		// Print's empty record goes (dropEmptyRecords).
		if id, ok := n.Fun.(*ast.Ident); ok && e.in.Str(id.Name) == "Print" && len(n.Args) > 1 {
			if r, ok := n.Args[len(n.Args)-1].Value.(*ast.RecordLit); ok && len(r.Fields) == 0 {
				c := *n
				c.Args = n.Args[:len(n.Args)-1]
				e.nodes(name+" "+attrs, func() { ast.EachChild(&c, e.node) })
				return
			}
		}
	case *ast.Arg:
		if id, ok := n.Value.(*ast.Ident); ok && n.Name != nil && id.Name == n.Name.Name {
			e.nodes(name+" ", func() { e.node(id) })
			return
		}
	case *ast.RecField:
		if id, ok := n.Value.(*ast.Ident); ok && id.Name == n.Name.Name {
			e.nodes(name+" ", func() { e.node(id) })
			return
		}
	case *ast.QuoteExpr:
		attrs = ""
		for _, t := range e.file.Tokens[n.Toks.First:n.Toks.End] {
			if !t.Kind.IsTrivia() {
				attrs += e.text[t.Start:t.End()] + " "
			}
		}
	}
	e.nodes(name+" "+attrs, func() { ast.EachChild(n, e.node) })
}

func (e *expandedTree) stmts(ss []ast.Stmt, value bool) {
	for i, s := range ss {
		last := value && i == len(ss)-1
		if b, ok := s.(*ast.Block); ok && b.Try {
			if _, x := b.Stmts[len(b.Stmts)-1].(*ast.ExprStmt); x && last {
				e.nodes("TryBlock", func() { e.stmts(b.Stmts, false) })
			} else {
				e.stmts(b.Stmts, false)
			}
			continue
		}
		if !last {
			e.still[s] = true
			if x, ok := s.(*ast.ExprStmt); ok {
				e.still[x.X] = true
			}
		}
		e.node(s)
	}
}

// sub is node's text.
func (e *expandedTree) sub(n ast.Node) string {
	s := &expandedTree{file: e.file, text: e.text, in: e.in, still: e.still, value: e.value}
	s.node(n)
	return s.b.String()
}

// tests splits a test at its top-level `&&`.
func (e *expandedTree) tests(n ast.Node) []string {
	switch x := n.(type) {
	case *ast.ParenExpr:
		return e.tests(x.X)
	case *ast.BinaryExpr:
		if x.Op == ast.TokAmpAmp {
			return append(e.tests(x.X), e.tests(x.Y)...)
		}
	}
	return []string{e.sub(n)}
}

// firstDiff shows where two expanded trees part.
func firstDiff(a, b string) string {
	x, y := strings.Split(a, "\n"), strings.Split(b, "\n")
	for i := range min(len(x), len(y)) {
		if x[i] != y[i] {
			at := max(0, i-6)
			return strings.Join(x[at:i], " ") + " >>> " + x[i] + " <<< became >>> " + y[i]
		}
	}
	return "one is longer"
}

// mkFiles are the .mk files under the repository's directories dirs.
func mkFiles(t testing.TB, dirs ...string) []string {
	t.Helper()
	var out []string
	for _, dir := range dirs {
		root := filepath.Join("..", "..", dir)
		err := filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
			if err == nil && d.IsDir() && d.Name() == "gen" {
				return filepath.SkipDir // views a build wrote
			}
			if err == nil && !d.IsDir() && strings.HasSuffix(p, ".mk") {
				out = append(out, p)
			}
			return err
		})
		if err != nil {
			t.Fatal(err)
		}
	}
	return out
}

// upgradeStats counts what the formatter did, by rule.
type upgradeStats struct {
	sync.Mutex
	rules map[string]int
	files map[string]map[string]bool
	left  []string
}

func watchUpgrades(t *testing.T) *upgradeStats {
	st := &upgradeStats{rules: map[string]int{}, files: map[string]map[string]bool{}}
	applied = func(path string, g group) {
		st.Lock()
		defer st.Unlock()
		st.rules[g.rule]++
		if st.files[g.rule] == nil {
			st.files[g.rule] = map[string]bool{}
		}
		st.files[g.rule][path] = true
	}
	leftAlone = func(path string, g group, err error) {
		st.Lock()
		defer st.Unlock()
		st.left = append(st.left, path+": "+g.rule+": "+err.Error())
	}
	t.Cleanup(func() { applied, leftAlone = nil, nil })
	return st
}

// oneLineGuards is the number of guards of text that stand on one line, and
// of all its guards.
func oneLineGuards(t *testing.T, text string) (one, all int) {
	tr, err := parseText("a.mk", text)
	if err != nil {
		t.Fatal(err)
	}
	gs, _ := blockForms(tr.file)
	for _, g := range gs {
		if tr.oneLine(tr.file.Tokens[g.open].Start, tr.file.Tokens[g.close].Start) {
			one++
		}
	}
	return one, len(gs)
}

// TestFormatKeepsMeaning: over every file of the repository the output is a
// fixed point and its expanded tree is the input's, and no rewrite had to be
// taken back; for the newest version, and over a part for 0.14 and 0.13 too.
// It logs what the newest version changes, by rule.
func TestFormatKeepsMeaning(t *testing.T) {
	for _, c := range []struct {
		dir string
		v   Version
	}{{"std", Newest}, {"kits", Newest}, {"Dogfoods", Newest}, {"tests", Newest}, {"kits", V014}, {"Dogfoods", Version{0, 13}}} {
		t.Run(c.dir+" at "+c.v.String(), func(t *testing.T) { keepsMeaning(t, c.dir, c.v) })
	}
}

func keepsMeaning(t *testing.T, dir string, v Version) {
	st := watchUpgrades(t)
	var mu sync.Mutex
	changed, parsed, joined, lines := 0, 0, 0, 0
	work := make(chan string)
	var wg sync.WaitGroup
	for range 4 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for p := range work {
				raw, err := os.ReadFile(p)
				if err != nil {
					t.Error(err)
					continue
				}
				in := source.Normalize(raw)
				want, ok := expanded(in)
				if !ok {
					continue
				}
				out, err := SourceAt(p, raw, v)
				if err != nil {
					t.Errorf("%s: %v", p, err)
					continue
				}
				if got, ok := expanded(string(out)); !ok || got != want {
					t.Errorf("%s: the output does not mean the same (parses: %v): %s", p, ok, firstDiff(want, got))
				}
				if again, err := SourceAt(p, out, v); err != nil || string(again) != string(out) {
					t.Errorf("%s: not a fixed point (%v)", p, err)
				}
				a, _ := oneLineGuards(t, in)
				b, _ := oneLineGuards(t, string(out))
				mu.Lock()
				parsed++
				joined += b - a
				lines += strings.Count(string(out), "\n") - strings.Count(in, "\n")
				if string(out) != in {
					changed++
				}
				mu.Unlock()
			}
		}()
	}
	for _, p := range mkFiles(t, dir) {
		work <- p
	}
	close(work)
	wg.Wait()
	if parsed < 100 {
		t.Errorf("only %d files parsed", parsed)
	}
	for _, l := range st.left {
		t.Errorf("taken back: %s", l)
	}
	t.Logf("%d of %d files change, %+d lines, %d more guards on one line", changed, parsed, lines, joined)
	for r, n := range st.rules {
		t.Logf("%s: %d in %d files", r, n, len(st.files[r]))
	}
}
