// Why: a failing Assert must report what it saw without a cost, a diagnostic
// or a difference on the path that passes.
//
// What: TestAssertHooks, TestAssertPassingPath, TestAssertText and
// TestAssertTextStd.
//
// How: modules lowered beside a stub std.rt with the hooks, and without one.

package lower

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"mk/internal/ast"
	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/syntax"
)

const rtAssertStub = rtStub + "\nexport AssertText(site: &Site, text: str) {\n}\n\nexport AssertSides[T: Format](site: &Site, text: str, left: &T, right: &T) {\n}\n"

const assertSrc = `Eq2(a: int, b: int) {
	Assert(a == b)
	Assert((a < b))
	Assert(a + 1 != b)
}
Str(a: str, b: str) {
	Assert(a == b)
}
Flags(a: bool, b: int) {
	Assert(a)
	Assert(a && b == 1)
	Assert(!(b == 1))
	Assert(true)
	Assert(1 == 1)
}
Len[T](xs: []T, n: int) {
	Assert(xs.Len() == n)
}
enum Two {
	A
	B
}
Calls(o: ?int, t: Two) {
	Assert(o.IsNone())
	Assert((o.IsSome()))
	Assert(t is Two.A)
	Assert(t is .B)
}
`

// TestAssertHooks: a comparison calls AssertSides with both values, any
// other condition AssertText; std.rt's own bodies call neither.
func TestAssertHooks(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	rt := w.add("std.rt", opt{}, rtAssertStub+"\nexport Own(n: int) {\n\tAssert(n == 1)\n}\n")
	rt.wantClean(t)
	if s := lowerModule(t, w, rt).print("Own"); strings.Contains(s, "std.rt.Assert") {
		t.Fatalf("std.rt's own Assert calls a hook:\n%s", s)
	}
	b := w.add("m", opt{}, assertSrc)
	b.wantClean(t)
	l := lowerModule(t, w, b)
	for _, tc := range []struct {
		fn          string
		sides, text int
	}{{"Eq2", 3, 0}, {"Str", 1, 0}, {"Flags", 1, 3}, {"Len", 1, 0}, {"Calls", 0, 4}} {
		s := l.print(tc.fn)
		if a, b := count(s, "call std.rt.AssertSides["), count(s, "call std.rt.AssertText("); a != tc.sides || b != tc.text {
			t.Errorf("%s: %d AssertSides and %d AssertText, want %d and %d:\n%s", tc.fn, a, b, tc.sides, tc.text, s)
		}
	}
	// One pair of side locals for the three int comparisons.
	f := l.body("Eq2")
	refs := 0
	for _, lc := range f.Locals {
		if lc.Type == w.tab.Ref(w.tab.IntType(64, true)) || w.tab.TypeString(lc.Type, nil) == "&int" {
			refs++
		}
	}
	if refs != 2 {
		t.Errorf("Eq2 has %d &int locals, want the shared 2", refs)
	}
}

// TestAssertPassingPath: with the hooks and without, the blocks a passing
// run goes through hold the same statements.
func TestAssertPassingPath(t *testing.T) {
	t.Parallel()
	bare := lowerSrc(t, assertSrc)
	w := newWorld(t, true)
	w.add("std.rt", opt{}, rtAssertStub).wantClean(t)
	b := w.add("m", opt{}, assertSrc)
	b.wantClean(t)
	hooked := lowerModule(t, w, b)
	// passing spells the path that takes every switch's Else: there the
	// condition is not 0.
	passing := func(b *mir.Body) string {
		var out strings.Builder
		for id := mir.EntryBlock; ; {
			blk := &b.Blocks[id]
			for _, st := range blk.Stmts {
				fmt.Fprintf(&out, "%d:%d:%d ", st.Kind, st.Rvalue.Kind, st.Rvalue.Bin)
			}
			fmt.Fprintf(&out, "=> %d\n", blk.Term.Kind)
			switch blk.Term.Kind {
			case mir.TermSwitch:
				id = blk.Term.Default
			case mir.TermGoto, mir.TermCall:
				id = blk.Term.Target
			default:
				return out.String()
			}
		}
	}
	for _, fn := range []string{"Eq2", "Str", "Flags", "Len", "Calls"} {
		if a, b := passing(bare.body(fn)), passing(hooked.body(fn)); a != b {
			t.Errorf("%s: without the hooks\n%s\nwith them\n%s", fn, a, b)
		}
	}
}

// TestAssertText: the text is the tokens', whatever stood between them.
func TestAssertText(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ src, want string }{
		{"a==b", "a == b"},
		{"Sum( &a ,3 )==-5", "Sum(&a, 3) == -5"},
		{"xs[1 .. ].Len()>=n-1", "xs[1..].Len() >= n - 1"},
		{"!ok&&*p!=~x", "!ok && *p != ~x"},
		{"F(a: 1, // why\n\t\tb: 2)", "F(a: 1, b: 2)"},
		{"P(x)==(try G(mut b))", "P(x) == (try G(mut b))"},
		{"Any(xs, fn(x: int): bool { return x>1 })", "Any(xs, fn(x: int): bool { return x > 1 })"},
		{"match o {\n\t\tsome(v) {\n\t\t\tv\n\t\t}\n\t\tnone {\n\t\t\tfalse\n\t\t}\n\t}", "match o { ... }"},
		{"(if c { a } else { b })==1", "(if c { a } else { b }) == 1"},
		{"[1,2][0]==1&&\n\t\tb", "[1, 2][0] == 1 && b"},
		{"Zero[int]()==0", "Zero[int]() == 0"},
		{"c==.Green", "c == .Green"},
		{"c is.Green", "c is .Green"},
		{"Has(c,.Red)", "Has(c, .Red)"},
		{"D(n: 1,..zero)==d", "D(n: 1, ..zero) == d"},
		{"Put([0;4])==SizeOf[mut [8]u8]()", "Put([0; 4]) == SizeOf[mut [8]u8]()"},
		{"All(fn(x: &int): bool { return *x>-1 })", "All(fn(x: &int): bool { return *x > -1 })"},
		{"s==\"h\u00e9\u202e\u2069\"", "s == \"h\u00e9\\u{202e}\\u{2069}\""},
		{"s==\"a  b\"", "s == \"a  b\""},
	} {
		src := "F() {\n\tAssert(" + tc.src + ")\n}\n"
		sm := source.NewSourceMap()
		f := sm.Add("a.mk", []byte(src))
		file, diags := syntax.ParseFile(f, source.NewInterner(), syntax.Options{})
		if len(diags) != 0 {
			t.Fatalf("%q: %v", tc.src, diags)
		}
		var arg ast.Expr
		ast.Inspect(file, func(n ast.Node) bool {
			if c, ok := n.(*ast.CallExpr); ok && arg == nil {
				arg = c.Args[0].Value
			}
			return true
		})
		if got := joinTokens(file.Tokens, f.Contents(), arg.Span()); got != tc.want {
			t.Errorf("%q: %q, want %q", tc.src, got, tc.want)
		}
	}
}

// TestAssertTextStd: the text of every one-line Assert of std.core and
// std.coll, which mk fmt wrote, is its source.
func TestAssertTextStd(t *testing.T) {
	t.Parallel()
	n := 0
	for _, dir := range []string{"core", "coll"} {
		paths, err := filepath.Glob("../../std/" + dir + "/*.mk")
		if err != nil {
			t.Fatal(err)
		}
		for _, p := range paths {
			raw, err := os.ReadFile(p)
			if err != nil {
				t.Fatal(err)
			}
			f := source.NewSourceMap().Add(filepath.ToSlash(p), raw)
			file, _ := syntax.ParseFile(f, source.NewInterner(), syntax.Options{AllowBodiless: true})
			ast.Inspect(file, func(x ast.Node) bool {
				c, ok := x.(*ast.CallExpr)
				if !ok || len(c.Args) != 1 {
					return true
				}
				if id, ok := c.Fun.(*ast.Ident); !ok || f.Contents()[id.Span().Start:id.Span().End] != "Assert" {
					return true
				}
				at := c.Args[0].Value.Span()
				want := f.Contents()[at.Start:at.End]
				if strings.Contains(want, "\n") {
					return true
				}
				n++
				if got := joinTokens(file.Tokens, f.Contents(), at); got != want {
					t.Errorf("%s: %q, want %q", p, got, want)
				}
				return true
			})
		}
	}
	if n < 500 {
		t.Errorf("%d Asserts read, want 500 or more", n)
	}
}
