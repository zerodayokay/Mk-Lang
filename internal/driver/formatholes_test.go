// Why: a name in a string is invisible to every reader that walks only code,
// and an unused name that a string mentions is judged late.
// What: TestHoleQueries (hover, definition, references, semantic tokens and
// mk query uses inside a string), TestHoleHeldNames (unused imports and
// locals, cold and from the cache), TestHoleQuoted (code from a generator).
// How: a session over a small tree for the queries, builds over one cache
// directory for the rest.

package driver

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"mk/internal/diag"
)

const holeQuerySrc = `import std.math

const Limit = 4

struct Row {
    line: int
    name: str
}

Parse(s: str): int {
    return s.Len()
}

export Main(sys: &System): WriteError!void {
    count := 3
    row := Row(line: 7, name: "a")
    try sys.Print("{count} {row.line} {Limit} {math.Pi} {count:04}\n")
    try sys.Print("{row.name}: {k} {count}\n", (k: count + 1))
    _ = Parse("{count} {row.line} {Limit} {nope}")
}
`

func TestHoleQueries(t *testing.T) {
	t.Parallel()
	s, res := v014Session(t, map[string]string{"main.mk": holeQuerySrc})
	lines := func(anchor, what string) string {
		t.Helper()
		hits, ok := s.ReferencesAt("main.mk", offIn(t, res, "main.mk", anchor, what), true)
		if !ok {
			t.Fatalf("no references at %q", anchor)
		}
		var out []string
		for _, h := range hits {
			out = append(out, h.Pos.String())
		}
		return strings.Join(out, " ")
	}
	count := "main.mk:15:5 main.mk:17:21 main.mk:17:58 main.mk:18:37 main.mk:18:52"
	for _, c := range []struct{ anchor, what, want string }{
		{"count := 3", "count", count},
		{"{count} {row", "count", count},
		{"{count:04}", "count", count},
		{"{row.line} {Limit} {math", "row", "main.mk:16:5 main.mk:17:29 main.mk:18:21"},
		{"{row.line} {Limit} {math", "line", "main.mk:6:5 main.mk:16:16 main.mk:17:33"},
		{"line: int", "line", "main.mk:6:5 main.mk:16:16 main.mk:17:33"},
		{"{Limit} {math", "Limit", "main.mk:3:7 main.mk:17:40"},
	} {
		if got := lines(c.anchor, c.what); got != c.want {
			t.Errorf("references at %q %s:\n%s\nwant\n%s", c.anchor, c.what, got, c.want)
		}
	}
	for _, c := range []struct{ anchor, what, kind, name, typ, def string }{
		{"{count} {row", "count", "local", "count", "int", "15:5"},
		{"{row.line} {Limit} {math", "line", "field", "line", "int", "6:5"},
		{"{Limit} {math", "Limit", "const", "Limit", "", "3:7"},
	} {
		h, ok := s.SymbolAt("main.mk", offIn(t, res, "main.mk", c.anchor, c.what))
		if !ok || h.ItemKind != c.kind || h.Name != c.name || c.typ != "" && h.TypeText != c.typ || !strings.HasSuffix(h.DeclPos.String(), c.def) {
			t.Errorf("symbol at %q: %v %+v", c.anchor, ok, h)
		}
	}
	if h, ok := s.SymbolAt("main.mk", offIn(t, res, "main.mk", "Parse(\"{count}", "count")); ok && h.Name == "count" {
		t.Errorf("a name in text is a symbol: %+v", h)
	}
	if h, ok := s.SymbolAt("main.mk", offIn(t, res, "main.mk", "Parse(\"{count}", "line")); ok && h.Name == "line" {
		t.Errorf("a field in text is a symbol: %+v", h)
	}

	toks, ok := s.SemanticTokensForFile("main.mk")
	if !ok {
		t.Fatal("no tokens")
	}
	in := func(anchor string) (n int) {
		start := offIn(t, res, "main.mk", anchor, anchor)
		end := start + uint32(strings.IndexByte(holeQuerySrc[start:], '\n'))
		for _, tk := range toks {
			if tk.Start >= start && tk.End <= end {
				n++
			}
		}
		return n
	}
	// count, row, line, Limit, math, Pi, count.
	if n := in(`"{count} {row.line} {Limit} {math`); n != 7 {
		t.Errorf("%d tokens in the format, want 7", n)
	}
	if n := in(`"{count} {row.line} {Limit} {nope`); n != 0 {
		t.Errorf("%d tokens in the text, want 0", n)
	}

	var uses []string
	for _, p := range s.UsesOf("Limit") {
		uses = append(uses, p.String())
	}
	if got := strings.Join(uses, " "); got != "main.mk:17:40" {
		t.Errorf("UsesOf(Limit) = %q", got)
	}
	a, err := s.QueryChecked("uses", nil)
	if err != nil {
		t.Fatal(err)
	}
	j := string(a.JSON())
	for _, want := range []string{`"item":"std.math.Pi","sites":["main.mk:17:53"]`} {
		if !strings.Contains(j, want) {
			t.Errorf("uses lacks %s:\n%s", want, j)
		}
	}
}

// TestHoleHeldNames: an import and a local named only by a string that is
// text are unused, on a cold check, from the module's cache, and when only
// another function of the module changed.
func TestHoleHeldNames(t *testing.T) {
	t.Parallel()
	src := `import std.math

Parse(s: str): int {
    return s.Len()
}

Text(): int {
    return Parse("{math.Pi} {n}")
}

export Main(sys: &System): WriteError!void {
    try sys.Print("{X}\n")
}

const X = 1
`
	dir := writeTree(t, map[string]string{"main.mk": src})
	cache := t.TempDir()
	check := func(want string) {
		t.Helper()
		s, err := NewSession(Config{Root: dir, CacheDir: cache, LazyStd: true})
		if err != nil {
			t.Fatal(err)
		}
		res := s.Check()
		var got []string
		for _, d := range res.Report.Diags {
			got = append(got, d.Diag.Code.String()+"@"+res.Sources.Position(d.Diag.At.StartPos()).String())
		}
		if g := strings.Join(got, " "); g != want {
			t.Errorf("got %q, want %q", g, want)
		}
	}
	write := func(from, to string) {
		t.Helper()
		src = strings.Replace(src, from, to, 1)
		if err := os.WriteFile(filepath.Join(dir, "main.mk"), []byte(src), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	held := diag.E0208.String() + "@main.mk:1:1"
	check(held)
	check(held)
	write("const X = 1", "const X = 2")
	check(held)
	write("Parse(\"{math.Pi} {n}\")", "Parse(\"{math.Pi} {n}\") + X")
	check(held)
	write("return Parse(\"{math.Pi} {n}\")", "Run(fn() {\n        _ = Parse(\"{math.Pi}\")\n    })\n    return Parse(\"{math.Pi} {n}\")")
	write("const X", "Run(const f: fn()) {\n    f()\n}\n\nconst X")
	check(held)
	write("{X}\\n", "{X} {math.Pi}\\n")
	check("")
	check("")
	write("{X} {math.Pi}\\n", "{X}\\n")
	check(held)
	// The callee's shape decides: with a Print shape the same string reads.
	write("Parse(s: str): int {\n    return s.Len()\n}", "Parse[A: Fields[Format] + Plain](const f: str, args: A): int {\n    _ = args\n    return f.Len()\n}")
	write(" {n}\")", "\")")
	check("")
	check("")
}

// TestHoleQuoted: a hole written in a quote reads the emitted code's own
// names, then the generator module's imports, like any name of the quote; a
// hole of a string that Gen.Str makes reads the output module's.
func TestHoleQuoted(t *testing.T) {
	t.Parallel()
	dir := writeTree(t, map[string]string{
		"pkg.mk":           manifest(nil),
		"limits/limits.mk": "export const Max = 9\n",
		"gens/gens.mk": `import limits

export Show(g: mut Gen, name: str) {
    f := g.Str("{Local} {n}\n")
    g.Emit(quote {
        export $name(w: mut Writer, n: int): WriteError!void {
            sum := n + 1
            try Print(w, "{sum} {n:03} {limits.Max}\\n")
            try Print(w, $f)
        }
    })
}
`,
		"main.mk": `import gens

const Local = 5

gen gens.Show("Dump")

export Main(sys: &System): WriteError!void {
    var out := sys.Stdout()
    try Dump(mut out, 7)
}
`,
	})
	cache := t.TempDir()
	for range 2 {
		s, err := NewSession(Config{Root: dir, CacheDir: cache, LazyStd: true})
		if err != nil {
			t.Fatal(err)
		}
		clean(t, s.Check())
	}
}

// TestHoleTestDep: a name of a test dependency in a format outside a test
// block is E0217, as in code; in a string that is text it is nothing.
func TestHoleTestDep(t *testing.T) {
	t.Parallel()
	ws := writeTree(t, map[string]string{
		"h/pkg.mk":   depManifest("h"),
		"h/src/h.mk": "export const N = 1\n",
		"app/pkg.mk": "const Package = pkg.Package(\n    name: \"app\",\n    test_deps: [" + pathDep("t2", "../h") + "],\n)\n",
		"app/b.mk":   "import t2.src\n\nexport B(a: &Arena): str from a {\n    return a.Fmt(\"{src.N}\") else { \"\" }\n}\n\nexport C(): int {\n    return Len(\"{src.N}\")\n}\n\nLen(s: str): int {\n    return s.Len()\n}\n\nB2[A: Fields[Format] + Plain](const f: str, a: A): int {\n    _ = a\n    return f.Len()\n}\n\ntest \"b\" {\n    _ = B2(\"{src.N}\", ())\n}\n",
	})
	s, err := NewSession(Config{Root: filepath.Join(ws, "app"), CacheDir: t.TempDir(), LazyStd: true})
	if err != nil {
		t.Fatal(err)
	}
	r := s.Check()
	if got := lines(r); len(got) != 1 || got[0] != "b.mk:4:20:E0217" {
		t.Errorf("got %q, want one E0217 in B\n%s", got, r.Report.Text(r.Sources))
	}
}
