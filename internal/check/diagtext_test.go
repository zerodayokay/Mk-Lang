// Why: a diagnostic's message, facts and fix must name only what is true
// of the code at hand: a conversion the pair takes, a fact with a value.
// What: TestE0303_NamesOnlyValidConversions, TestDestructurePathNotStruct,
// TestE0908_ConstSizeOfSuggestsTheType, TestE0705_ArrayLengthNoParamFact.
// How: each case checks one body and reads the diagnostic's message, fix,
// alternatives and facts.

package check

import (
	"slices"
	"strings"
	"testing"

	"mk/internal/diag"
)

// TestE0303_NamesOnlyValidConversions: E0303 at `T(x)` names Cast and
// Trunc for two integers, and only Cast for a float narrowing, a float to
// an integer, an integer to a float and an integer to an enum, where Trunc
// is E0302. Each is a try line with the operand and what the conversion does
// to a value that does not fit: neither is a fix, since they mean different
// things.
func TestE0303_NamesOnlyValidConversions(t *testing.T) {
	t.Parallel()
	const enum = "enum Color: u8 {\n\tRed\n\tGreen\n}\n"
	conv := func(from, to string) string { return "F(x: " + from + "): " + to + " {\n\treturn " + to + "(x)\n}\n" }
	for _, c := range []struct {
		name, src, want, use string
		alts                 []string
	}{
		{"int to u8", conv("int", "u8"), "E0303@2:9", "use `Cast` or `Trunc`",
			[]string{"`Cast[u8](x)`, which panics outside 0 to 255", "`Trunc[u8](x)`, which keeps the low 8 bits"}},
		{"u16 to i8", conv("u16", "i8"), "E0303@2:9", "use `Cast` or `Trunc`",
			[]string{"`Cast[i8](x)`, which panics above 127", "`Trunc[i8](x)`, which keeps the low 8 bits"}},
		{"int to i16", conv("int", "i16"), "E0303@2:9", "use `Cast` or `Trunc`",
			[]string{"`Cast[i16](x)`, which panics outside -32768 to 32767", "`Trunc[i16](x)`, which keeps the low 16 bits"}},
		{"i64 to u32", conv("i64", "u32"), "E0303@2:9", "use `Cast` or `Trunc`",
			[]string{"`Cast[u32](x)`, which panics outside 0 to 4294967295", "`Trunc[u32](x)`, which keeps the low 32 bits"}},
		{"u64 to i64", conv("u64", "i64"), "E0303@2:9", "use `Cast` or `Trunc`",
			[]string{"`Cast[i64](x)`, which panics above 9223372036854775807", "`Trunc[i64](x)`, which keeps the bits and reads the top one as the sign"}},
		{"i8 to u16", conv("i8", "u16"), "E0303@2:9", "use `Cast` or `Trunc`",
			[]string{"`Cast[u16](x)`, which panics on a negative value", "`Trunc[u16](x)`, which wraps a negative value: -1 becomes 65535"}},
		{"f64 to f32", conv("f64", "f32"), "E0303@2:9", "use `Cast`",
			[]string{"`Cast[f32](x)`, which rounds to the nearest value and panics when that overflows"}},
		{"f64 to int", conv("f64", "i32"), "E0303@2:9", "use `Cast`",
			[]string{"`Cast[i32](x)`, which drops the fraction and panics outside -2147483648 to 2147483647 or on NaN"}},
		{"int to f64", conv("int", "f64"), "E0303@2:9", "use `Cast`",
			[]string{"`Cast[f64](x)`, which rounds to the nearest value"}},
		{"char to u8", conv("char", "u8"), "E0303@2:9", "use `Cast`",
			[]string{"`Cast[u8](x)`, which panics above 255"}},
		{"int to char", conv("int", "char"), "E0303@2:9", "use `Cast`",
			[]string{"`Cast[char](x)`, which panics on a value that is no Unicode scalar"}},
		{"u8 to enum", enum + conv("u8", "Color"), "E0303@6:9", "use `Cast`",
			[]string{"`Cast[Color](x)`, which panics on a value that names no variant"}},
		{"constant", "F(): u8 {\n\treturn u8(100 + 200)\n}\n", "E0303@2:9", ": 300 does not fit `u8`, which holds 0 to 255",
			[]string{"use a type that holds 300, or `Trunc[u8](100 + 200)`, which gives 44"}},
		{"constant below", "F(): i8 {\n\treturn i8(-200)\n}\n", "E0303@2:9", ": -200 does not fit `i8`, which holds -128 to 127",
			[]string{"use a type that holds -200, or `Trunc[i8](-200)`, which gives 56"}},
		{"long operand", "F(a_rather_long_name: int, another_long_name: int): u8 {\n\treturn u8(a_rather_long_name + another_long_name + 1)\n}\n", "E0303@2:9", "use `Cast` or `Trunc`",
			[]string{"`Cast[u8]` of the value, which panics outside 0 to 255", "`Trunc[u8]` of the value, which keeps the low 8 bits"}},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			w := newWorld(t, true)
			b := checkBody(t, w, c.want, c.src)
			for _, d := range b.bodyDiags(t) {
				if d.Code != diag.E0303 {
					continue
				}
				if !strings.HasSuffix(d.Message, c.use) {
					t.Errorf("message %q does not end in %q", d.Message, c.use)
				}
				if len(d.Fixes) != 0 || !slices.Equal(d.Alternatives, c.alts) {
					t.Errorf("fixes %+v and alternatives %q, want none and %q", d.Fixes, d.Alternatives, c.alts)
				}
			}
		})
	}
}

// TestDestructurePathNotStruct: a variant or `some` pattern on the left of
// `:=` is E0306 (take it apart with match); a type parameter or a
// primitive there is E0301, since the name is no struct.
func TestDestructurePathNotStruct(t *testing.T) {
	t.Parallel()
	const p = "struct P {\n\ta: int\n}\n"
	runBodyCases(t, []bodyCase{
		{"variant", "enum One {\n\tOnly(x: int)\n}\nF(o: One): int {\n\tOne.Only(x) := o\n\treturn x\n}\n", "E0306@5:2"},
		{"some", "F(o: ?int): int {\n\tsome(v) := o\n\treturn v\n}\n", "E0306@2:2"},
		{"type parameter", p + "F[T](p: P, q: T): int {\n\tT(a) := p\n\treturn a\n}\n", "E0301@5:2"},
		{"primitive", "F(x: int): int {\n\tint(a) := x\n\treturn a\n}\n", "E0301@2:2"},
	})
}

// TestE0908_ConstSizeOfSuggestsTheType: E0908 for a const holding a bare
// `SizeOf[In]()` of a same-module struct, named in a type, suggests
// writing the SizeOf in the type; a const computing more from it does not
// get that suggestion, which would be E0705 in the type.
func TestE0908_ConstSizeOfSuggestsTheType(t *testing.T) {
	t.Parallel()
	const in = "struct In {\n\ta: int\n}\n"
	for _, c := range []struct {
		name, init string
		suggest    bool
	}{
		{"bare", "SizeOf[In]()", true},
		{"computed", "SizeOf[In]() + 1", false},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			w := newWorld(t, true)
			b := checkBody(t, w, "E0908@6:9", in+"const S = "+c.init+"\nstruct Buf {\n\tdata: [S]u8\n}\n")
			for _, d := range b.diags() {
				if d.Code != diag.E0908 {
					continue
				}
				got := false
				for _, a := range d.Alternatives {
					if strings.Contains(a, "write `SizeOf[In]()` in the type itself") {
						got = true
					}
				}
				if got != c.suggest {
					t.Errorf("suggestion to write SizeOf in the type: %v, want %v\n%s", got, c.suggest, dump(w, []*diag.Diagnostic{d}))
				}
			}
		})
	}
}

// TestE0705_ArrayLengthNoParamFact: E0705 at a run-time array length has
// no `param` fact, since a length binds no const parameter; at a const
// parameter's argument it names the parameter.
func TestE0705_ArrayLengthNoParamFact(t *testing.T) {
	t.Parallel()
	for _, c := range []struct{ name, src, want, param string }{
		{"array length", "F(n: int): int {\n\ta: [n]int = [0; 4]\n\treturn a.Len()\n}\n", "E0705@2:6", ""},
		{"const parameter", "Lane(const i: int): int {\n\treturn i\n}\nF(n: int): int {\n\treturn Lane(n)\n}\n", "E0705@5:14", "i"},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			w := newWorld(t, true)
			b := checkBody(t, w, c.want, c.src)
			for _, d := range append(b.diags(), b.bodyDiags(t)...) {
				if d.Code != diag.E0705 {
					continue
				}
				got, has := "", false
				for _, f := range d.Facts {
					if f.Key == "param" {
						got, has = dump(w, []*diag.Diagnostic{d}), true
					}
				}
				if c.param == "" && has {
					t.Errorf("E0705 at an array length has a param fact:\n%s", got)
				}
				if c.param != "" && (!has || !strings.Contains(got, c.param)) {
					t.Errorf("E0705 at a const argument lacks param %q:\n%s", c.param, dump(w, []*diag.Diagnostic{d}))
				}
			}
		})
	}
}
