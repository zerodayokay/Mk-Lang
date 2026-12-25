// Why: the rounds deref-field, index-cast and unused-param drop text that is
// everywhere, so a case they get wrong would be wrong in many places.
// What: each round on the shapes it rewrites and the ones it leaves, the
// middle form of the changed bodies before and after, and normalBody's own
// refusal to call different bodies the same.
// How: runs mk fix --canonical on a package in a temporary directory and
// compares CheckedBodies of the two texts.

package driver

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"mk/internal/mir"
	"mk/internal/types"
)

// deadPkg writes a package of one file that may hold unsafe blocks.
func deadPkg(t *testing.T, src, mk string) string {
	t.Helper()
	dir := t.TempDir()
	for name, text := range map[string]string{
		"pkg.mk": "// kept\nconst Package = pkg.Package(\n    name: \"p\",\n    mk: \"" + mk + "\", // the oldest\n    unsafe_modules: [\".\"],\n)\n",
		"lib.mk": src,
	} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

func bodiesOfDir(t *testing.T, dir string) map[string]BodyText {
	t.Helper()
	m, report, err := CheckedBodies(Config{Root: dir})
	if err != nil || report != "" || len(m) == 0 {
		t.Fatalf("bodies: %v %s", err, report)
	}
	return m
}

// deadFix runs mk fix --canonical on src, checks that a second run changes
// nothing and that every body still does the same, and returns the text.
func deadFix(t *testing.T, src string) string {
	t.Helper()
	dir := deadPkg(t, src, "0.16")
	was := bodiesOfDir(t, dir)
	for i := range 2 {
		s, err := NewSession(Config{Root: dir})
		if err != nil {
			t.Fatal(err)
		}
		res, err := s.Fix(FixOptions{Canonical: true})
		if err != nil || res.Stopped != "clean" {
			t.Fatalf("mk fix --canonical: %v %+v", err, res)
		}
		if i == 1 && len(res.Rounds) != 0 {
			t.Errorf("second run: %+v", res.Rounds)
		}
	}
	now := bodiesOfDir(t, dir)
	for k, w := range was {
		if now[k].Normal != w.Normal {
			t.Errorf("%s changed:\n%s\n%s", k, w.Normal, now[k].Normal)
		}
	}
	got, err := os.ReadFile(filepath.Join(dir, "lib.mk"))
	if err != nil {
		t.Fatal(err)
	}
	return string(got)
}

const deadTypes = `export plain view struct S {
    a: int
    b: []u8
}

S.Get(&self): int {
    return self.a
}

S.Set(mut self, v: int) {
    self.a = v
}

`

func TestCanonicalDerefField(t *testing.T) {
	t.Parallel()
	got := deadFix(t, deadTypes+`export plain view struct Outer {
    s: &S
}

export Read(p: &S, o: Outer): int {
    return (*p).a + (*p).b.Len() + (*p).Get() + (*o.s).a
}

export Write(p: mut S) {
    (*p).a = 3
    (*p).a += 1
    (*p).Set((*p).a)
    q := mut (*p).a
    *q = 5
}

export Twice(p: & &S): int {
    return (*(*p)).a
}

export Raw(p: *S): int {
    unsafe "the caller gives a live pointer" {
        (*p).Set(3)
        return (*p).a
    }
}

export Kept(p: &S): int {
    return (*p). // why
        a
}
`)
	_ = got
	wantLines(t, got,
		"    return p.a + p.b.Len() + p.Get() + o.s.a\n",
		"    p.a = 3\n    p.a += 1\n    p.Set(p.a)\n    q := mut p.a\n",
		"    return p.a\n",
		"        (*p).Set(3)\n        return (*p).a\n")
}

func TestCanonicalIndexCast(t *testing.T) {
	t.Parallel()
	got := deadFix(t, `export struct Own {
    n: int
}

Own.At(&self, i: int): int {
    return self.n + i
}

Bump(i: mut u32): int {
    *i += 1
    return 1
}

export Read(xs: []u8, a: [4]int, s: str, i: u32, j: i32, k: u8): int {
    n := xs[int(i)] + xs[int(j)] + xs[int(i + 1)] + xs[int(k >> 2)..int(i)][0]
    t := s[int(k)..int(k) + 1]
    return a[int(k & 3)] + int(n) + t.Len()
}

export Write(xs: mut []u8, i: u16) {
    xs[int(i)] = 3
    xs[int(i)] += xs[int(i) + 1]
}

export Late(xs: [][]u8, i: u32): u8 {
    var at := i
    return xs[int(at)][Bump(mut at)] + xs[int(at)][0]
}

export Kept(o: &Own, xs: []u8, i: u64, k: u32): int {
    return o.At(int(k)) + int(xs[Cast[int](i)]) + int(k)
}
`)
	wantLines(t, got,
		"    n := xs[i] + xs[j] + xs[i + 1] + xs[k >> 2..i][0]\n",
		"    t := s[k..int(k) + 1]\n",
		"a[k & 3]",
		"    xs[i] = 3\n    xs[i] += xs[int(i) + 1]\n",
		"    return o.At(int(k)) + int(xs[Cast[int](i)]) + int(k)\n")
}

func TestCanonicalUnusedParam(t *testing.T) {
	t.Parallel()
	got := deadFix(t, deadTypes+`export Drops(p: &S, q: S, r: mut S, n: int): int {
    _ = p
    _ = q
    _ = r
    return n
}

export Empty(n: int) {
    _ = n
}

S.Self(&self, n: int): int {
    _ = self
    return n
}

export Lit(xs: []int): int {
    f := fn(a: int, b: int): int {
        _ = b
        return a
    }
    return f(xs.Len(), 1)
}

export Beside(n: int) {
    _ = n // the driver counts them
}

export Above(n: int, m: int): int {
    // Both are for other targets.
    _ = n
    _ = m
    return 1
}

export Local(n: int) {
    x := n + 1
    _ = x
}
`)
	wantLines(t, got,
		"n: int): int {\n    return n\n}\n",
		"        return a\n    }\n",
		"    _ = n // the driver counts them\n",
		"    // Both are for other targets.\n    _ = n\n    _ = m\n    return 1\n",
		"    x := n + 1\n    _ = x\n")
	for _, gone := range []string{"_ = p\n", "_ = q\n", "_ = self\n", "_ = b\n", "Empty(n: int) {\n    _ = n\n"} {
		if strings.Contains(got, gone) {
			t.Errorf("%q is still there:\n%s", gone, got)
		}
	}
}

// TestNormalBodyKeepsDifferences: the normal form leaves out temporaries, not
// a value read at another time, a check, an operand or a call.
func TestNormalBodyKeepsDifferences(t *testing.T) {
	t.Parallel()
	pair := func(a, b string) map[string]BodyText {
		return bodiesOfDir(t, deadPkg(t, deadTypes+`Bump(i: mut int): int {
    *i += 1
    return *i
}

export A(xs: []int, m: mut []int, i: i32, j: u32, p: mut S): int {
    var n := 1
`+a+`
}

export B(xs: []int, m: mut []int, i: i32, j: u32, p: mut S): int {
    var n := 1
`+b+`
}
`, "0.16"))
	}
	for _, tc := range []struct {
		name, a, b string
		same       bool
	}{
		{"index", "    return xs[int(i)] + n", "    return xs[i] + n", true},
		{"other index", "    return xs[int(i)] + n", "    return xs[j] + n", false},
		{"checked cast", "    u := u64(j)\n    return xs[Cast[int](u)] + n", "    u := u64(j)\n    return xs[u] + n", false},
		{"order of a write", "    k := n\n    n = 2\n    return k + n", "    n = 2\n    k := n\n    return k + n", false},
		{"load before a store", "    m[0] = xs[1] + m[1]\n    return n", "    m[1] = xs[1] + m[0]\n    return n", false},
		{"call order", "    return n + Bump(mut n)", "    return Bump(mut n) + n", false},
		{"method through a reference", "    (*p).Set(n)\n    return n", "    p.Set(n)\n    return n", true},
		{"constant", "    p.Set(1)\n    return n", "    p.Set(2)\n    return n", false},
		{"a dropped call", "    p.Set(n)\n    return n", "    return n", false},
	} {
		m := pair(tc.a, tc.b)
		var got [2]string
		for k, v := range m {
			for i, name := range []string{"A", "B"} {
				if strings.HasSuffix(k, "."+name) {
					got[i] = strings.Replace(v.Normal, "body "+k, "body", 1)
				}
			}
		}
		if (got[0] == got[1]) != tc.same {
			t.Errorf("%s: same = %t, want %t\n%s\n%s", tc.name, !tc.same, tc.same, got[0], got[1])
		}
	}
}

// TestNormalBodyFormatRecords: the names of a format's record do not count,
// its values and when they are read do.
func TestNormalBodyFormatRecords(t *testing.T) {
	t.Parallel()
	type trial struct {
		name, a, b string
		same       bool
	}
	trials := []trial{
		{"names", `(a: r.x, b: r.y)`, `(c: r.x, d: r.y)`, true},
		{"their order", `(a: r.x, b: r.y)`, `(d: r.x, c: r.y)`, true},
		{"swapped values", `(a: r.x, b: r.y)`, `(a: r.y, b: r.x)`, false},
		{"another value", `(a: r.x, b: r.y)`, `(a: r.x, b: r.x)`, false},
		{"read after a call", `(a: r.x, b: Bump(mut r.x))`, `(c: Bump(mut r.x), d: r.x)`, false},
	}
	// The straight-line form, then the runner's tables.
	for i, tc := range append(trials, trials...) {
		pad := ""
		if i >= len(trials) {
			pad = ":>5"
		}
		call := func(name, rec string) string {
			f, _, _ := strings.Cut(strings.TrimPrefix(rec, "("), ":")
			g := map[string]string{"a": "b", "c": "d", "d": "c"}[f]
			return "\nexport " + name + "(w: mut Writer, p: P): WriteError!void {\n    var r := p\n    r.y += 1\n    try Print(w, \"{" + f + "} {" + g + pad + "}\\n\", " + rec + ")\n}\n"
		}
		m := bodiesOfDir(t, deadPkg(t, `export struct P {
    export x: int
    export y: int
}

Bump(i: mut int): int {
    *i += 1
    return *i
}
`+call("A", tc.a)+call("B", tc.b), "0.16"))
		var got [2]string
		for k, v := range m {
			for i, name := range []string{"A", "B"} {
				if strings.HasSuffix(k, "."+name) {
					got[i] = strings.Replace(v.Normal, "body "+k, "body", 1)
				}
			}
		}
		if got[0] == "" || (got[0] == got[1]) != tc.same {
			t.Errorf("%s: same = %t, want %t\n%s\n%s", tc.name, !tc.same, tc.same, got[0], got[1])
		}
	}
}

// TestNormalBodyForwardedFormats: a record handed on with its text counts by
// what each hole prints and how, and by its names where they can be read.
func TestNormalBodyForwardedFormats(t *testing.T) {
	t.Parallel()
	const decls = `export struct P {
    export x: int
    export y: int
}

Keys[A: Fields[Format] + Fields[Eq] + Plain](w: mut Writer, const f: str, args: A): WriteError!void {
    for field, _ in fields(&args) {
        try w.Str(field)
    }
    try Print(w, f, args)
}
`
	const long = `sys.Print("{a}-{b}", (a: r.x, b: r.y))`
	for _, tc := range []struct {
		name, a, b string
		same       bool
	}{
		{"names", long, `sys.Print("{d}-{c}", (c: r.y, d: r.x))`, true},
		{"holes", long, `sys.Print("{r.x}-{r.y}")`, true},
		{"a whole record", `sys.Print("{r.x}-{r.y}", (r))`, `sys.Print("{r.x}-{r.y}")`, true},
		{"swapped values", long, `sys.Print("{a}-{b}", (a: r.y, b: r.x))`, false},
		{"swapped holes", long, `sys.Print("{b}-{a}", (a: r.x, b: r.y))`, false},
		{"another spec", long, `sys.Print("{r.x:>4}-{r.y}")`, false},
		{"another literal", long, `sys.Print("{r.x}+{r.y}")`, false},
		{"names that are read", `Keys(mut w, "{a}", (a: r.x))`, `Keys(mut w, "{b}", (b: r.x))`, false},
	} {
		fn := func(name, call string) string {
			return "\nexport " + name + "(sys: &System, r: P): WriteError!void {\n    var w := sys.Stdout()\n    try w.Str(\"\")\n    try " + call + "\n}\n"
		}
		m := bodiesOfDir(t, deadPkg(t, decls+fn("A", tc.a)+fn("B", tc.b), "0.16"))
		var got [2]string
		for k, v := range m {
			for i, name := range []string{"A", "B"} {
				if strings.HasSuffix(k, "."+name) {
					got[i] = strings.Replace(v.Normal, "body "+k, "body", 1)
				}
			}
		}
		if got[0] == "" || (got[0] == got[1]) != tc.same {
			t.Errorf("%s: same = %t, want %t\n%s\n%s", tc.name, !tc.same, tc.same, got[0], got[1])
		}
	}
}

// TestNormalBodyKeepsChecks: a body whose bounds check compares otherwise, or
// is gone, has another normal form, although the source cannot write either.
func TestNormalBodyKeepsChecks(t *testing.T) {
	t.Parallel()
	s, err := NewSession(Config{Root: deadPkg(t, "export At(xs: []int, i: i32): int {\n    return xs[i]\n}\n", "0.16")})
	if err != nil {
		t.Fatal(err)
	}
	if res := s.Check(); len(res.Report.Diags) > 0 {
		t.Fatal(diagLines(res))
	}
	seen := false
	s.eachBody(func(it *types.Item, p *mir.Printer, b *mir.Body) {
		was := normalBody(p, b, s.onlyFormats)
		for i := range b.Blocks {
			for k := range b.Blocks[i].Stmts {
				if rv := &b.Blocks[i].Stmts[k].Rvalue; rv.Kind == mir.RvBinary && rv.Bin == mir.Lt {
					rv.Bin = mir.Le
					if normalBody(p, b, s.onlyFormats) == was {
						t.Errorf("`<=` in the check does not show:\n%s", was)
					}
					rv.Bin = mir.Lt
				}
			}
			if tm := &b.Blocks[i].Term; tm.Kind == mir.TermSwitch {
				seen = true
				keep := *tm
				*tm = mir.Terminator{Kind: mir.TermGoto, Target: keep.Default}
				if normalBody(p, b, s.onlyFormats) == was {
					t.Errorf("a missing check does not show:\n%s", was)
				}
				*tm = keep
			}
		}
	})
	if !seen {
		t.Error("no bounds check in the body")
	}
}

// TestNormalBodyIndexes: a temporary loses its type only when every read of it
// is an index, a bound or a widening to uint.
func TestNormalBodyIndexes(t *testing.T) {
	t.Parallel()
	n := &bodyLines{p: &mir.Printer{Types: types.NewTable(nil, nil, nil)}, b: &mir.Body{
		Locals: []mir.Local{{}, {}, {}, {Kind: mir.LocalTemp, Type: types.I32}},
		Blocks: []mir.Block{{}},
	}}
	for _, tc := range []struct {
		lines []string
		want  bool
	}{
		{[]string{"    _2 = copy _1[_3].2", "    _2 = Lt(Widen[uint](copy _3), copy _1)"}, true},
		{[]string{"    _2 = copy _1[_3].2", "    _2 = Add(copy _3, copy _1)"}, false},
		{[]string{"    _2 = copy _1[_3].2", "    _2 = Widen[i64](copy _3)"}, false},
		{[]string{"    _2 = copy _1[_3].2", "    _2 = call p.F(move _3) -> bb1"}, false},
		{[]string{"    _2 = copy _1[_3].2", "    _2 = mut _3"}, false},
	} {
		if got := n.indexes([][]string{tc.lines}, nil)[3]; got != tc.want {
			t.Errorf("%q: %t", tc.lines, got)
		}
	}
}

// TestWithoutSites: only the place of a trace hook goes, not the hook, its
// other arguments or a site passed to other code.
func TestWithoutSites(t *testing.T) {
	t.Parallel()
	site := func(at string) string { return "const &Site &Site{align 8 0x00, @0 &Site{align 8 0x" + at + "}}" }
	failed := func(text, side string) string {
		return "    _1 = call std.rt.AssertSides[int](" + site("01") + ", const str \"" + text + "\", copy _2, copy " + side + ") -> bb1"
	}
	try := "    _1 = call std.rt.TraceTry(" + site("01") + ") -> bb1"
	for _, tc := range []struct {
		name, a, b string
		same       bool
	}{
		{"another line", try, strings.Replace(try, "0x01", "0x02", 1), true},
		{"another hook", try, strings.Replace(try, "TraceTry", "TraceFail", 1), false},
		{"another edge", try, strings.Replace(try, "bb1", "bb2", 1), false},
		{"an assert's text", failed(`c == Kind.A(\"x\")`, "_3"), failed(`c == .A(\"x\")`, "_3"), true},
		{"an assert's side", failed("a == b", "_3"), failed("a == b", "_4"), false},
		{"no hook", try, "    goto bb1", false},
		{"another argument", "    _1 = call std.rt.F(" + site("01") + ", int 1) -> bb1", "    _1 = call std.rt.F(" + site("01") + ", int 2) -> bb1", false},
		{"not a hook", "    _1 = call p.F(" + site("01") + ") -> bb1", "    _1 = call p.F(" + site("02") + ") -> bb1", false},
	} {
		if got := withoutSites(tc.a) == withoutSites(tc.b); got != tc.same {
			t.Errorf("%s: same = %t", tc.name, got)
		}
	}
}
