// Why: a repair of a reserved, duplicate or miscased name must give the
// program its author wrote or leave it alone; examples cannot cover the
// ways names, scopes and the tokens around them combine.
//
// What: renameCase, a generated function in two spellings; TestRenameProperty
// over fixed seeds through mk fix, which also runs the repaired functions; and
// FuzzRename over the parser and the resolver alone.
//
// How: the generator builds a small function whose every name knows the
// declaration it means. Written with one fresh name per declaration it is the
// oracle; written with names from a small pool of keywords, universe names
// and colliding spellings it is the input of mk fix. The names used in it are
// chosen so that each means the innermost declaration of its spelling. Some
// inputs also have a syntax error, which may hide names from the parser. After
// mk fix every name of one declaration has one spelling, a program that
// checks clean binds and computes what the oracle does, and one that does not
// reports why.

package driver

import (
	"fmt"
	"math/rand/v2"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/resolve"
	"mk/internal/source"
	"mk/internal/syntax"
	"mk/internal/types"
)

// renameSupport is what the generated functions call.
const renameSupport = `struct P {
    n: int
    m: int
}

Two(a: int, b: int): int {
    return a + b
}

Apply(const f: fn(int): int, x: int): int {
    return f(x)
}
`

// renamePool are the spellings of the names of an input: keywords that start
// an expression, a statement or nothing, names the repairs would choose,
// miscased names with their recased form, universe names and a field's name.
var renamePool = []string{
	"gen", "gen", "gen_", "gen2", "type", "type_", "type_2", "match", "if", "try", "mut", "fn", "quote", "in", "is",
	"else", "return", "defer", "asm", "become", "test", "for", "error", "scope", "unsafe",
	"bestSize", "best_size", "best_size2", "BestSize", "fields", "fields_", "n", "n2", "m", "a", "A",
}

// renameBreaks are lines with a syntax error that no fix repairs.
var renameBreaks = []string{"total += )", "}", "(", "total total", "if {", "total = \"open", "x := [1,"}

type renameDecl struct {
	spell string
	value int
	fixed bool // no assignment may change it
}

// renamePart is a piece of the program: text, or a name of a declaration.
type renamePart struct {
	text  string
	decl  int // index in decls, -1 for text
	field string
}

type renameCase struct {
	data    []byte
	decls   []renameDecl
	parts   []renamePart
	scopes  [][]int // the declarations of each open scope
	total   int
	indent  int
	budget  int
	helpers int
	broken  bool // a syntax error was put in
}

func (c *renameCase) pick(n int) int {
	if len(c.data) == 0 {
		return 0
	}
	b := c.data[0]
	c.data = c.data[1:]
	return int(b) % n
}

func (c *renameCase) text(f string, args ...any) {
	c.parts = append(c.parts, renamePart{text: fmt.Sprintf(f, args...), decl: -1})
}

func (c *renameCase) line() { c.text("%s", strings.Repeat("    ", c.indent)) }

func (c *renameCase) name(d int) { c.parts = append(c.parts, renamePart{decl: d}) }

// add makes a declaration of the innermost scope.
func (c *renameCase) add(spell string, value int, fixed bool) int {
	c.decls = append(c.decls, renameDecl{spell, value, fixed})
	return len(c.decls) - 1
}

func (c *renameCase) open(d int) {
	c.scopes[len(c.scopes)-1] = append(c.scopes[len(c.scopes)-1], d)
}

// use is some declaration in scope that its spelling means here.
func (c *renameCase) use() int {
	var vis []int
	seen := map[string]bool{}
	for i := len(c.scopes) - 1; i >= 0; i-- {
		for j := len(c.scopes[i]) - 1; j >= 0; j-- {
			if d := c.scopes[i][j]; !seen[c.decls[d].spell] {
				seen[c.decls[d].spell] = true
				vis = append(vis, d)
			}
		}
	}
	return vis[c.pick(len(vis))]
}

func (c *renameCase) block() {
	c.scopes = append(c.scopes, nil)
	c.indent++
	c.stmts(1 + c.pick(2))
	c.indent--
	c.scopes = c.scopes[:len(c.scopes)-1]
	c.line()
	c.text("}\n")
}

func (c *renameCase) stmts(n int) {
	for ; n > 0 && c.budget > 0; n-- {
		c.budget--
		c.stmt()
	}
}

// count writes `total += name`, so no declaration is unused.
func (c *renameCase) count(d int) {
	c.line()
	c.text("total += ")
	c.name(d)
	c.text("\n")
	c.total += c.decls[d].value
}

func (c *renameCase) stmt() {
	switch k := c.pick(19); k {
	case 0, 1, 2:
		d := c.add(renamePool[c.pick(len(renamePool))], 1+c.pick(5), k != 2)
		c.line()
		if k == 2 {
			c.text("var ")
		}
		c.name(d)
		c.text("%s%d%s\n", []string{" := ", ": int = "}[c.pick(2)], c.decls[d].value, []string{"", " // gen_ := 9"}[c.pick(2)])
		c.open(d)
		c.count(d)
	case 3:
		n, m := c.add("n", 5, true), c.add("m", 6, true)
		c.line()
		c.text("P(")
		c.parts = append(c.parts, renamePart{decl: n, field: "n"})
		c.text(", ")
		c.parts = append(c.parts, renamePart{decl: m, field: "m"})
		c.text(") := P(n: 5, m: 6)\n")
		c.open(n)
		c.open(m)
		c.count(n)
		c.count(m)
	case 4, 5:
		c.line()
		d := c.use()
		c.text("%s", []string{"if 1000 != ", "if total < 0 || 1000 != "}[k-4])
		c.name(d)
		c.text(" {\n")
		c.block()
	case 6:
		c.line()
		d := c.use()
		c.text("if ")
		c.name(d)
		c.text(" != 1000 {\n")
		c.block()
	case 7:
		c.line()
		d := c.use()
		c.text("for _ in 0..")
		c.name(d)
		c.text(" {\n")
		c.line()
		c.text("    total += 1\n")
		c.line()
		c.text("}\n")
		c.total += c.decls[d].value
	case 8:
		d := c.add(renamePool[c.pick(len(renamePool))], 4, true)
		c.line()
		c.text("for ")
		c.name(d)
		c.text(" in 4..5 {\n")
		c.scopes = append(c.scopes, []int{d})
		c.indent++
		c.count(d)
		c.indent--
		c.block()
		c.scopes = c.scopes[:len(c.scopes)-1]
	case 9:
		c.line()
		d := c.use()
		c.text("match ")
		c.name(d)
		c.text(" {\n")
		c.indent++
		c.line()
		c.text("1000 { total = 0 }\n")
		c.line()
		c.text("_ {\n")
		c.block()
		c.indent--
		c.line()
		c.text("}\n")
	case 10:
		c.line()
		d, e := c.use(), c.use()
		c.text("total += Two(")
		c.name(d)
		c.text(", ")
		c.name(e)
		c.text(") + 1\n")
		c.total += c.decls[d].value + c.decls[e].value + 1
	case 11:
		c.line()
		d := c.use()
		c.text("total += Apply(fn(k: int): int { return k + ")
		c.name(d)
		c.text(" }, 2)\n")
		c.total += c.decls[d].value + 2
	case 12:
		c.line()
		d, e := c.use(), c.use()
		c.text("total += [")
		c.name(d)
		c.text(", 3][0] + (v: ")
		c.name(e)
		c.text(").v\n")
		c.total += c.decls[d].value + c.decls[e].value
	case 13:
		c.line()
		d := c.use()
		c.helpers++
		c.text("q%d := (", c.helpers)
		c.parts = append(c.parts, renamePart{decl: d, field: "?"})
		c.text(")\n")
		c.line()
		c.text("_ = q%d\n", c.helpers)
	case 14:
		c.line()
		d, e := c.use(), c.use()
		c.text("total +=\n        ")
		c.name(d)
		c.text(" * // gen in a comment\n        ")
		c.name(e)
		c.text("\n")
		c.total += c.decls[d].value * c.decls[e].value
	case 15:
		c.line()
		c.text("total += \"gen gen_ bestSize\".Len()\n")
		c.total += len("gen gen_ bestSize")
	case 16:
		d := c.use()
		if c.decls[d].fixed {
			c.count(d)
			return
		}
		c.line()
		c.name(d)
		c.text(" += 0\n")
	case 18:
		c.line()
		d, e := c.use(), c.use()
		c.text("total += if total >= 0 { ")
		c.name(d)
		c.text(" } else { ")
		c.name(e)
		c.text(" }\n")
		c.total += c.decls[d].value
	case 17:
		if c.pick(4) != 3 {
			c.count(c.use())
			return
		}
		c.broken = true
		c.line()
		c.text("%s\n", renameBreaks[c.pick(len(renameBreaks))])
	}
}

// newRenameCase builds the function F<id> that data describes.
func newRenameCase(data []byte, id int) *renameCase {
	c := &renameCase{data: data, budget: 14, scopes: [][]int{nil}}
	c.text("F%d(", id)
	d := c.add(renamePool[c.pick(len(renamePool))], 3, true)
	c.name(d)
	c.text(": int): int {\n")
	c.open(d)
	c.indent = 1
	c.line()
	c.text("var total := 0\n")
	c.count(d)
	c.stmts(3 + c.pick(8))
	c.line()
	c.text("return total\n}\n")
	return c
}

// write is the function in one of its spellings.
func (c *renameCase) write(oracle bool) string {
	var b strings.Builder
	for _, p := range c.parts {
		switch {
		case p.decl < 0:
			b.WriteString(p.text)
		case !oracle:
			b.WriteString(c.decls[p.decl].spell)
		case p.field == "?":
			fmt.Fprintf(&b, "f: v%d", p.decl)
		case p.field != "":
			fmt.Fprintf(&b, "%s: v%d", p.field, p.decl)
		default:
			fmt.Fprintf(&b, "v%d", p.decl)
		}
	}
	return b.String()
}

func sigTokens(text string) []string {
	toks, _ := syntax.Lex(1, text)
	var out []string
	for _, t := range toks {
		if !t.Kind.IsTrivia() && t.Kind != ast.TokTerm && t.Kind != ast.TokEOF {
			out = append(out, t.Text(text))
		}
	}
	return out
}

// oneSpelling reports, by the tokens alone, a declaration whose names do not
// all have one spelling in the repaired function, or any other change.
func (c *renameCase) oneSpelling(after string) error {
	toks := sigTokens(after)
	spell := map[int]string{}
	j := 0
	next := func() string {
		if j < len(toks) {
			j++
			return toks[j-1]
		}
		return ""
	}
	for _, p := range c.parts {
		if p.decl < 0 {
			for _, want := range sigTokens(p.text) {
				if got := next(); got != want {
					return fmt.Errorf("token %d is %q, was %q", j, got, want)
				}
			}
			continue
		}
		got := next()
		if p.field != "" && j < len(toks) && toks[j] == ":" {
			j++
			got = next()
		}
		if old, ok := spell[p.decl]; ok && old != got {
			return fmt.Errorf("`%s` has become both `%s` and `%s`", c.decls[p.decl].spell, old, got)
		}
		spell[p.decl] = got
	}
	return nil
}

// shapeOf numbers the local each name stands for, in source order: two
// programs with one shape bind alike.
func shapeOf(m refMap) []int {
	var out []int
	for _, names := range m {
		at := make([]uint32, 0, len(names))
		for off := range names {
			at = append(at, off)
		}
		slices.Sort(at)
		num := map[resolve.Ref]int{}
		for _, off := range at {
			r := names[off]
			if r.Kind != resolve.RefLocal && r.Kind != resolve.RefParam {
				continue
			}
			if _, ok := num[r]; !ok {
				num[r] = len(num)
			}
			out = append(out, num[r])
		}
	}
	return out
}

const renameMain = `
export Main(sys: &System) {
    Assert(F0(3) != 1000000)
}
`

// checkRename holds the property for data. It returns the repaired function
// when it is clean, "" when it was left with a diagnostic, and whether mk fix
// changed it.
func checkRename(t testing.TB, dir, std, cache string, data []byte) (c *renameCase, clean string, changed bool) {
	t.Helper()
	c = newRenameCase(data, 0)
	in := renameSupport + renameMain + "\n" + c.write(false)
	path := filepath.Join(dir, "main.mk")
	load := func(text string) (*Session, *overlay) {
		if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
		ov := &overlay{files: map[string]string{}, base: os.ReadFile}
		s, err := NewSession(Config{Root: path, StdDir: std, CacheDir: cache, ReadFile: ov.read})
		if err != nil {
			t.Fatal(err)
		}
		return s, ov
	}
	text := renameSupport + renameMain + "\n" + c.write(true)
	s, ov := load(text)
	want := s.Check()
	if !c.broken && len(want.Report.Diags) != 0 {
		t.Fatalf("the oracle has errors:\n%s\n%s", diagLines(want), text)
	}
	wantShape := shapeOf(s.namesOf(want, ov))

	fix := func(text string) (*FixResult, string) {
		s, _ := load(text)
		res, err := s.Fix(FixOptions{})
		if err != nil {
			t.Fatal(err)
		}
		b, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		return res, string(b)
	}
	res, after := fix(in)
	fn := after[strings.Index(after, "\nF0(")+1:]
	fail := func(f string, args ...any) {
		t.Helper()
		t.Fatalf("%s\n--- input\n%s--- after mk fix (%s)\n%s--- left\n%s", fmt.Sprintf(f, args...), c.write(false), res.Stopped, fn, diagLines(res.Final))
	}
	if err := c.oneSpelling(fn); err != nil {
		fail("%v", err)
	}
	for _, e := range res.Final.Report.Diags {
		if e.Diag.Code == diag.E0000 {
			fail("internal error")
		}
	}
	if again, same := fix(after); same != after || len(again.Rounds) != 0 {
		fail("a second mk fix changed the program:\n%s", same)
	}
	if c.broken && len(res.Final.Report.Diags) == 0 {
		fail("a syntax error went unreported")
	}
	if len(res.Final.Report.Diags) != 0 {
		return c, "", after != in
	}
	s, ov = load(after)
	got := s.Check()
	if len(got.Report.Diags) != 0 {
		fail("the clean result does not check clean")
	}
	if shape := shapeOf(s.namesOf(got, ov)); !slices.Equal(shape, wantShape) {
		fail("the names bind as %v, want %v", shape, wantShape)
	}
	return c, fn, after != in
}

// TestRenameProperty: over fixed seeds, most programs are repaired and the
// rest are left with a diagnostic; every repaired function returns the
// oracle's value.
func TestRenameProperty(t *testing.T) {
	t.Parallel()
	const seeds = 240
	dir, std, cache := t.TempDir(), fakeStd(t), t.TempDir()
	var main, fns strings.Builder
	repaired, left, partly := 0, 0, 0
	for i := range seeds {
		r := rand.New(rand.NewPCG(uint64(i), 7))
		data := make([]byte, 60)
		for j := range data {
			data[j] = byte(r.UintN(256))
		}
		c, fn, changed := checkRename(t, dir, std, cache, data)
		switch {
		case fn == "":
			left++
			if changed {
				partly++
			}
			continue
		case changed:
			repaired++
		}
		fmt.Fprintf(&fns, "\nF%d%s", i, strings.TrimPrefix(fn, "F0"))
		fmt.Fprintf(&main, "    Assert(F%d(3) == %d)\n", i, c.total)
	}
	t.Logf("%d repaired, %d left with a diagnostic (%d of them partly repaired)", repaired, left, partly)
	if repaired < seeds/4 || left < seeds/10 {
		t.Errorf("the seeds exercise too little: %d repaired, %d left", repaired, left)
	}
	tools := needTools(t)
	path := filepath.Join(dir, "main.mk")
	text := renameSupport + "\nexport Main(sys: &System) {\n" + main.String() + "}\n" + fns.String()
	if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
	s, err := NewSession(Config{Root: path, CacheDir: cache, Tools: tools, Target: HostTarget()})
	if err != nil {
		t.Fatal(err)
	}
	res, paths, err := s.Build(filepath.Join(dir, "app"+exeSuffix(HostTarget())))
	if err != nil || len(res.Report.Diags) > 0 || len(paths) != 1 {
		t.Fatalf("build: %v\n%s", err, diagLines(res))
	}
	if _, errOut, code := runExe(t, HostTarget(), paths[0], ""); code != 0 {
		t.Errorf("a repaired function returns another value: exit %d\n%s", code, errOut)
	}
}

// bareResult is a file parsed and, when it has no syntax error, resolved.
type bareResult struct {
	res   Result
	names refMap
}

// bareCheck runs the two stages that repair names, with no std and no
// session, so the fuzz target spends its time on them.
func bareCheck(path, text string) bareResult {
	sm, in, items := source.NewSourceMap(), source.NewInterner(), types.NewItems()
	src := sm.Add(path, []byte(text))
	file, ds := syntax.ParseFile(src, in, syntax.Options{})
	out := bareResult{res: Result{Sources: sm}, names: refMap{}}
	phase := diag.PhaseParse
	if len(ds) == 0 {
		phase = diag.PhaseNames
		s := resolve.NewSession(&resolve.Config{Interner: in, Sources: sm, Items: items})
		id := items.AddModule(&types.Module{Path: "main", Files: []source.FileID{src.ID}})
		m := s.Begin(&resolve.ModuleInput{Module: id, Files: []*ast.File{file}, BinRoot: true})
		info := m.Finish(1)
		more, _ := m.Settle()
		ds = append(slices.Clone(info.Diags), more...)
		at := map[uint32]resolve.Ref{}
		for _, n := range info.Names(info.Files[0], in) {
			switch n.Ref.Kind {
			case resolve.RefNone, resolve.RefPoison, resolve.RefPending, resolve.RefDeferred:
			default:
				at[n.Span.Start] = n.Ref
			}
		}
		out.names[path] = at
	}
	out.res.Report.Phase = phase
	for _, d := range ds {
		out.res.Report.Diags = append(out.res.Report.Diags, diag.Emitted{Diag: d})
	}
	return out
}

// bareFix applies the proven name fixes round after round, as mk fix does,
// and fails when one does not move a declaration and its uses together.
func bareFix(t *testing.T, path, text string) (string, bareResult) {
	cur := bareCheck(path, text)
	for range 20 {
		var set []fixCand
		for _, e := range cur.res.Report.Diags {
			for _, f := range e.Diag.Fixes {
				if f.Class == diag.Proven && len(f.Edits) > 0 {
					set = append(set, fixCand{path: path, edits: f.Edits, d: e.Diag})
				}
			}
		}
		if len(set) == 0 {
			return text, cur
		}
		set = nonOverlapping(set)
		ov := &overlay{files: map[string]string{path: text}}
		ov.apply(set)
		next := bareCheck(path, ov.files[path])
		if at := brokenRenames(set, cur.names, next.names, cur.res, next.res); len(at) > 0 {
			bad := set[at[0]]
			t.Fatalf("%s: %s: a proven rename left a name behind\n--- before\n%s--- after\n%s", bad.d.Code, bad.d.Message, text, ov.files[path])
		}
		text, cur = ov.files[path], next
	}
	t.Fatalf("no fixed point:\n%s", text)
	return "", cur
}

// FuzzRename holds the property of TestRenameProperty, but for the values,
// over the parser and the resolver.
func FuzzRename(f *testing.F) {
	for i := range 48 {
		r := rand.New(rand.NewPCG(uint64(i), 11))
		data := make([]byte, 48)
		for j := range data {
			data[j] = byte(r.UintN(256))
		}
		f.Add(data)
	}
	f.Fuzz(func(t *testing.T, data []byte) {
		if len(data) > 200 {
			t.Skip()
		}
		c := newRenameCase(data, 0)
		const path = "main.mk"
		pre := renameSupport + "\nexport Main() {\n}\n\n"
		want := bareCheck(path, pre+c.write(true))
		if ds := want.res.Report.Diags; len(ds) != 0 && !c.broken {
			t.Fatalf("the oracle has errors: %s\n%s", ds[0].Diag.Message, c.write(true))
		}
		after, got := bareFix(t, path, pre+c.write(false))
		fn := strings.TrimPrefix(after, pre)
		if err := c.oneSpelling(fn); err != nil {
			t.Fatalf("%v\n--- input\n%s--- after\n%s", err, c.write(false), fn)
		}
		if len(got.res.Report.Diags) != 0 {
			return
		}
		if c.broken {
			t.Fatalf("a syntax error went unreported\n%s", c.write(false))
		}
		if a, b := shapeOf(got.names), shapeOf(want.names); !slices.Equal(a, b) {
			t.Fatalf("the names bind as %v, want %v\n--- input\n%s--- after\n%s", a, b, c.write(false), fn)
		}
	})
}
