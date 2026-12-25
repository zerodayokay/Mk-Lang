// Why: the messages for `==` where Mk has none are read more than its docs.
// What: TestNoEqualNamesTheTest, TestStaticRepeatInConst and TestRepeatLiteralElsewhere.
// How: one body per operand kind, with the alternative it gets; const
// initializers with `[v; n]` where a slice is expected.

package check

import (
	"testing"

	"mk/internal/diag"
)

const noEqualHead = `error Bad
error Two(i: int)
error Other
enum G[T] {
	None1
	One(v: T)
}
enum Shape {
	Circle(r: int)
	Dot
}
struct P {
	b: [2]u8
}
`

func TestNoEqualNamesTheTest(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ name, params, expr, alt string }{
		{"bytes", "a: []u8, b: []u8", "a == b", "`simd.Equal(a, b)`, with `import std.simd`"},
		{"bytes, not", "a: []u8, b: []u8", "a != b", "`!simd.Equal(a, b)`, with `import std.simd`"},
		{"mut bytes", "a: mut []u8, b: mut []u8", "a == b", "`simd.Equal(a, b)`, with `import std.simd`"},
		{"units", "a: []u16, b: []u16", "a == b", "`simd.Equal16(a, b)`, with `import std.simd`"},
		{"arrays", "a: [4]u8, p: &P", "p.b == p.b", "`simd.Equal(p.b[..], p.b[..])`, with `import std.simd`"},
		{"ints", "a: []int, b: []int", "a == b", ""},
		{"error in a set", "e: Bad | Two", "e == Bad", "`e is Bad`"},
		{"error alone", "e: Bad", "e == Bad", "`e is Bad`"},
		{"error, not", "e: Bad | Two", "e != Bad", "`!(e is Bad)`"},
		{"error first", "e: Bad | Two", "Bad == e", "`e is Bad`"},
		{"error with fields", "e: Bad | Two", "e == Two(i: 1)", "`e is Two`, which does not compare the fields"},
		{"error outside the set", "e: Bad", "e == Two(i: 1)", ""},
		{"error outside the set, first", "e: Bad", "Two(i: 1) == e", ""},
		{"error name outside the set", "e: Bad", "e == Other", ""},
		{"array behind a pointer", "a: &[2]u8, p: &P", "*a == p.b", "`simd.Equal((*a)[..], p.b[..])`, with `import std.simd`"},
		{"generic variant", "g: G[int]", "g == G[int].None1", "`g is .None1`"},
		{"generic variant, not", "g: G[int]", "g != G[int].None1", "`!(g is .None1)`"},
		{"two values", "e: Bad | Two, f: Bad", "e == f", ""},
		{"variant", "s: Shape", "s == Shape.Dot", "`s is Shape.Dot`"},
		{"variant with fields", "s: Shape", "s == Shape.Circle(r: 1)", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			b := newWorld(t, true).add("m", opt{}, noEqualHead+"F("+tc.params+"): bool {\n\treturn "+tc.expr+"\n}\n")
			var found []*diag.Diagnostic
			for _, d := range append(b.diags(), b.bodyDiags(t)...) {
				if d.Code != diag.E0208 {
					found = append(found, d)
				}
			}
			if len(found) != 1 || found[0].Code != diag.E0308 {
				t.Fatalf("diagnostics %v, want one E0308", found)
			}
			alts := found[0].Alternatives
			if tc.alt == "" && len(alts) != 0 || tc.alt != "" && (len(alts) != 1 || alts[0] != tc.alt) {
				t.Errorf("alternatives %q, want %q", alts, tc.alt)
			}
			if len(found[0].Fixes) != 0 {
				t.Errorf("fixes %v, want none", found[0].Fixes)
			}
		})
	}
	runBodyCases(t, []bodyCase{
		{"an error and a number", noEqualHead + "F(e: Bad): bool {\n\treturn e == 1\n}\n", "E0301@16:14"},
	})
}

// TestStaticRepeatInConst: `[v; n]` is a static slice where `[a, b]` is.
func TestStaticRepeatInConst(t *testing.T) {
	t.Parallel()
	runBodyCases(t, []bodyCase{
		{"top level", "const Z: []u8 = [0; 64]\n", ""},
		{"borrowed", "const Z: []u8 = &[0; 64]\n", ""},
		{"parentheses", "const Z: ?[]u8 = some(([0; 64]))\n", ""},
		{"nested", "const Z: [][]u8 = [[7; 3]; 2]\n", ""},
		{"element of a list", "const Z: [][]u8 = [[7; 3], [1, 2], []]\n", ""},
		{"record field", "const Z: (x: []int, y: int) = (x: [1; 2], y: 3)\n", ""},
		{"named count", "const N: int = 4\nconst Z: []int = [1; N]\n", ""},
		{"call argument", "Sum(xs: []int): int {\n\treturn xs[0]\n}\n\nconst S: int = Sum([1; 3])\n", ""},
		{"array still an array", "const A: [2]u8 = [1; 2]\n", ""},
		{"value does not fit", "const Z: []u8 = [300; 2]\n", "E0303@1:18"},
	})
}

func TestRepeatLiteralElsewhere(t *testing.T) {
	t.Parallel()
	runBodyCases(t, []bodyCase{
		{"let in a body", "F(): int {\n\txs: []int = [1; 2]\n\treturn xs.Len()\n}\n", "E0301@2:14"},
		{"call in a body", "First(xs: []int): int {\n\treturn xs[0]\n}\n\nOne(): int {\n\treturn First([1; 2])\n}\n", "E0301@6:15"},
		{"mut slice", "const Xs: mut []int = [1; 2]\n", "E0301@1:23 E0408@1:7"},
		{"var global", "var G: []int = [1; 2]\n", "E0301@1:16"},
	})
}
