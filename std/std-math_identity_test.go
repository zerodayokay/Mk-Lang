// Why: a std.math function must give the same bits at compile time, at dev,
// at release and on every target.
// What: the identity test and mathIdentity, each function's pinned hash.
// How: one fixed input set runs in the evaluator and natively (natively Fma
// is the instruction where the CPU has fma); the FNV-1a hash of the result
// bits must agree and match the pin (Linux under MK_LINUX=1).

package std

import (
	"fmt"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"
)

// mathIdentityInputs64 is the fixed input set for the f64 functions:
// signed zeros, ones, halves, the classes' boundaries, the thresholds the
// functions branch on, a seeded walk over exponents -40 to 40 and over all
// encodings, and the inputs of the f32 exception tables.
func mathIdentityInputs64(t *testing.T) []uint64 {
	t.Helper()
	var in []uint64
	for _, v := range []float64{0, 1, 0.5, 2, 3, 10, 0.1, math.Pi, math.Pi / 2, math.Pi / 4, 1e-300, 1e300,
		709.78, 710.4, -745.1, 22, 0.3466, 0.975, 1e22, 1 << 20, 1 << 30, 1 << 53, 1e-8, 2.4375, 7.0 / 16} {
		in = append(in, math.Float64bits(v), math.Float64bits(-v))
	}
	in = append(in, 1, 0x000FFFFFFFFFFFFF, 0x0010000000000000, 0x7FEFFFFFFFFFFFFF, 0x7FF0000000000000,
		0xFFF0000000000000, 0x7FF8000000000000, 0x7FF0000000000001, 0xFFF8000000000123)
	s := uint64(0x6A09E667F3BCC909)
	for i := 0; i < 48; i++ {
		s = s*6364136223846793005 + 1442695040888963407
		e := uint64(1023-40) + (s>>40)%81
		in = append(in, s&0x800FFFFFFFFFFFFF|e<<52)
	}
	for i := 0; i < 16; i++ {
		s = s*6364136223846793005 + 1442695040888963407
		in = append(in, s)
	}
	// Every input of trans32.mk's exception tables, widened (exactly), so
	// the evaluator and both profiles take the Corrected branch too.
	for _, x := range mathExceptionInputs(t) {
		in = append(in, math.Float64bits(float64(math.Float32frombits(x))))
	}
	return in
}

// mathExceptionInputs is the f32 input of every exception entry in
// std/math/trans32.mk, in file order.
func mathExceptionInputs(t *testing.T) []uint32 {
	t.Helper()
	var out []uint32
	for _, table := range mathExceptionTables(t) {
		for _, w := range table.entries {
			out = append(out, uint32(w>>32))
		}
	}
	return out
}

// mathExceptionTable is one exception table of std/math/trans32.mk: the
// function's name without F32, and the entries, each the input's bits << 32
// | the result's bits.
type mathExceptionTable struct {
	fn      string
	entries []uint64
}

// mathExceptionTables reads the exception tables of std/math/trans32.mk, in
// file order. Each must hold as many entries as its type declares, and every
// table that a function uses must be among them.
func mathExceptionTables(t *testing.T) []mathExceptionTable {
	t.Helper()
	src, err := os.ReadFile(filepath.Join("math", "trans32.mk"))
	if err != nil {
		t.Fatal(err)
	}
	re := regexp.MustCompile(`const (\w+)Exceptions: \[(\d+)\]u64 = \[([^\]]*)\]`)
	var tables []mathExceptionTable
	for _, m := range re.FindAllStringSubmatch(string(src), -1) {
		words := strings.Split(m[3], ",")
		// A trailing comma leaves one empty element at the end.
		if n := len(words); strings.TrimSpace(words[n-1]) == "" {
			words = words[:n-1]
		}
		if want, err := strconv.Atoi(m[2]); err != nil || len(words) != want {
			t.Fatalf("trans32.mk: %sExceptions declares %s entries and holds %d", m[1], m[2], len(words))
		}
		table := mathExceptionTable{fn: m[1]}
		for _, e := range words {
			w, err := strconv.ParseUint(strings.TrimPrefix(strings.TrimSpace(e), "0x"), 16, 64)
			if err != nil {
				t.Fatalf("trans32.mk: %sExceptions: entry %q: %v", m[1], e, err)
			}
			table.entries = append(table.entries, w)
		}
		tables = append(tables, table)
	}
	if len(tables) == 0 {
		t.Fatal("no exception tables found in math/trans32.mk")
	}
	// A declaration that re does not match leaves its table's use behind.
	used := map[string]bool{}
	for _, m := range regexp.MustCompile(`return Corrected\(.*, (&\w+)\)`).FindAllStringSubmatch(string(src), -1) {
		used[m[1]] = true
	}
	if len(tables) != len(used) {
		t.Fatalf("trans32.mk: read %d exception tables, and the functions use %d", len(tables), len(used))
	}
	return tables
}

// mathIdentityInputs32 is the same set rounded to f32 (NaNs kept quiet).
func mathIdentityInputs32(t *testing.T) []uint64 {
	t.Helper()
	var in []uint64
	for _, w := range mathIdentityInputs64(t) {
		f := math.Float64frombits(w)
		var b uint32
		if f != f {
			b = 0x7FC00000 | uint32(w>>29)&0x003FFFFF | uint32(w>>32)&0x80000000
		} else {
			b = math.Float32bits(float32(f))
		}
		in = append(in, uint64(b))
	}
	return in
}

var mathIdentityF1 = []string{"Sqrt", "Floor", "Ceil", "RoundToZero", "Round", "RoundEven", "Fract",
	"Exp", "Exp2", "Expm1", "Log", "Log2", "Log10", "Log1p", "Sin", "Cos", "Tan", "Asin", "Acos", "Atan",
	"Sinh", "Cosh", "Tanh", "Asinh", "Acosh", "Atanh", "Cbrt"}

var mathIdentityF2 = []string{"Mod", "Atan2", "Hypot", "Pow", "CopySign", "NextAfter"}

// mathIdentityProgram generates the program: one hashing function per
// std.math function, a const of its hash, and a Main printing the const
// and the run-time hash.
func mathIdentityProgram(t *testing.T) string {
	t.Helper()
	var b strings.Builder
	b.WriteString("// Generated by std/std-math_identity_test.go.\nimport std.math\n\n")
	in64, in32 := mathIdentityInputs64(t), mathIdentityInputs32(t)
	arr := func(name string, ws []uint64, t string) {
		fmt.Fprintf(&b, "const %s: [%d]%s = [", name, len(ws), t)
		for i, w := range ws {
			if i > 0 {
				b.WriteString(", ")
			}
			fmt.Fprintf(&b, "0x%X", w)
		}
		b.WriteString("]\n\n")
	}
	arr("In64", in64, "u64")
	arr("In32", in32, "u32")
	b.WriteString(`Mix(h: u64, w: u64): u64 {
    return (h ^ w) *% 0x100000001B3
}

`)
	n := len(in64)
	var names []string
	gen := func(name, body string) {
		fmt.Fprintf(&b, "Hash%s(): u64 {\n    var h: u64 = 0xCBF29CE484222325\n%s    return h\n}\n\nconst Const%s: u64 = Hash%s() fuel 100_000_000\n\n", name, body, name, name)
		names = append(names, name)
	}
	for _, f := range mathIdentityF1 {
		gen(f, fmt.Sprintf("    for i in 0..%d {\n        h = Mix(h, math.%s(f64.FromBits(In64[i])).Bits())\n    }\n", n, f))
		gen(f+"F32", fmt.Sprintf("    for i in 0..%d {\n        h = Mix(h, u64(math.%sF32(f32.FromBits(In32[i])).Bits()))\n    }\n", n, f))
	}
	for _, f := range append(mathIdentityF2, "Fma") {
		args64, args32 := "f64.FromBits(In64[i]), f64.FromBits(In64[j])", "f32.FromBits(In32[i]), f32.FromBits(In32[j])"
		if f == "Fma" {
			args64 += ", f64.FromBits(In64[(i + j) % " + fmt.Sprint(n) + "])"
			args32 += ", f32.FromBits(In32[(i + j) % " + fmt.Sprint(n) + "])"
		}
		// Every 7th partner keeps the pairs at n * n / 7.
		loop := "    for i in 0..%d {\n        for j in 0..%d {\n            if (i + j) %% 7 == 0 {\n                h = Mix(h, %s)\n            }\n        }\n    }\n"
		gen(f, fmt.Sprintf(loop, n, n, "math."+f+"("+args64+").Bits()"))
		gen(f+"F32", fmt.Sprintf(loop, n, n, "u64(math."+f+"F32("+args32+").Bits())"))
	}
	// The midpoint paths of mid32.mk (PowMid, PowExact, LnPrecise,
	// Atan2Tail, HypotF32's sign step), which no input above reaches: the
	// inputs of TestSTDMATH_Midpoint whose f64 result lands on an f32
	// midpoint (all of PowF32's and Atan2F32's, HypotF32's that land).
	for _, fn := range []string{"PowF32", "HypotF32", "Atan2F32"} {
		var ws []uint64
		for _, c := range mathMidCases() {
			if c.fn == fn && (fn != "HypotF32" || mathHypotLands(c.a, c.b)) {
				ws = append(ws, uint64(c.a)<<32|uint64(c.b))
			}
		}
		arr("Mid"+fn+"In", ws, "u64")
		gen("Mid"+fn, fmt.Sprintf("    for i in 0..%d {\n        w := Mid%sIn[i]\n        h = Mix(h, u64(math.%s(f32.FromBits(Trunc[u32](w >> 32)), f32.FromBits(Trunc[u32](w & 0xFFFFFFFF))).Bits()))\n    }\n", len(ws), fn, fn))
	}
	gen("FrExp", fmt.Sprintf("    for i in 0..%d {\n        r := math.FrExp(f64.FromBits(In64[i]))\n        h = Mix(Mix(h, r.frac.Bits()), Trunc[u64](Cast[i64](r.exp)))\n    }\n", n))
	gen("LdExp", fmt.Sprintf("    for i in 0..%d {\n        for k in 0..60 {\n            h = Mix(h, math.LdExp(f64.FromBits(In64[i]), k * 37 - 1100).Bits())\n        }\n    }\n", n))
	b.WriteString("export Main(sys: &System): WriteError!void {\n")
	for _, nm := range names {
		fmt.Fprintf(&b, "    try sys.Print(\"%s {c} {r}\\n\", (c: Const%s, r: Hash%s()))\n", nm, nm, nm)
	}
	b.WriteString("}\n")
	return b.String()
}

// mathIdentityJudge checks each line's const hash against its run-time
// hash and returns the hashes by function.
func mathIdentityJudge(t *testing.T, label, out string) map[string]string {
	t.Helper()
	got := map[string]string{}
	for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
		fs := strings.Fields(line)
		if len(fs) != 3 {
			t.Errorf("%s: bad line %q", label, line)
			continue
		}
		if fs[1] != fs[2] {
			t.Errorf("%s: %s gives %s in the evaluator and %s natively", label, fs[0], fs[1], fs[2])
		}
		got[fs[0]] = fs[2]
	}
	for nm, want := range mathIdentity {
		if got[nm] != want {
			t.Errorf("%s: %s hashes to %s, pinned %s", label, nm, got[nm], want)
		}
	}
	for nm, h := range got {
		if _, ok := mathIdentity[nm]; !ok && len(mathIdentity) > 0 {
			t.Errorf("%s: %s hashes to %s and has no pin", label, nm, h)
		}
	}
	return got
}

// TestSTDMATH_SameBitsEverywhere runs the program dev and release on
// x86_64-windows.
func TestSTDMATH_SameBitsEverywhere(t *testing.T) {
	t.Parallel()
	src := mathIdentityProgram(t)
	var first map[string]string
	for _, prof := range [][]string{nil, {"--release"}} {
		exe := buildNative(t, nil, src, prof...)
		r := runNative(t, exe, "")
		if r.code != 0 {
			t.Fatalf("%v: exit %d\n%s", prof, r.code, r.stderr)
		}
		got := mathIdentityJudge(t, fmt.Sprint("windows", prof), r.stdout)
		if first == nil {
			first = got
		}
	}
	if len(mathIdentity) == 0 {
		var lines []string
		for nm, h := range first {
			lines = append(lines, fmt.Sprintf("%q: %q,", nm, h))
		}
		t.Logf("hashes to pin:\n%s", strings.Join(lines, "\n"))
	}
}

// TestSTDMATH_SameBitsLinux runs the program on x86_64-linux (WSL),
// dev and release, against the pinned hashes.
func TestSTDMATH_SameBitsLinux(t *testing.T) {
	needWSL(t)
	src := mathIdentityProgram(t)
	for _, prof := range [][]string{{"--target", "x86_64-linux"}, {"--target", "x86_64-linux", "--release"}} {
		exe := buildNative(t, nil, src, prof...)
		stdout, stderr, code := runWSL(t, exe, nil)
		if code != 0 {
			t.Fatalf("%v: exit %d\n%s", prof, code, stderr)
		}
		mathIdentityJudge(t, fmt.Sprint("linux", prof), stdout)
	}
}

// mathIdentity pins each function's hash over the fixed set, as computed
// on x86_64-windows and in the evaluator; a correctly rounded function
// never changes it, one that is not changes it only with a reviewed change
// of its stated error.
var mathIdentity = map[string]string{
	// The midpoint paths of mid32.mk (see std-math_midpoint_test.go).
	"MidAtan2F32":    "14745197545630123946",
	"MidHypotF32":    "14142359618632716576",
	"MidPowF32":      "12323859011382090357",
	"Acos":           "11379540408739086522",
	"AcosF32":        "779143567044056124",
	"Acosh":          "17649321593941688553",
	"AcoshF32":       "10454017546374163221",
	"Asin":           "10426690292659757485",
	"AsinF32":        "12672626894743093801",
	"Asinh":          "14234786769105729835",
	"AsinhF32":       "11877201918850257444",
	"Atan":           "15817220495753454044",
	"Atan2":          "14450443506491758060",
	"Atan2F32":       "14496406339657673690",
	"AtanF32":        "749160691855570058",
	"Atanh":          "15593243271898547086",
	"AtanhF32":       "10672102519553397774",
	"Cbrt":           "2431310544896562522",
	"CbrtF32":        "5171794143734064462",
	"Ceil":           "2288422939743885130",
	"CeilF32":        "6474550815057978219",
	"CopySign":       "10770754786573768303",
	"CopySignF32":    "14107512004395129964",
	"Cos":            "10078506646641952270",
	"CosF32":         "397910378124579208",
	"Cosh":           "15886544367126428149",
	"CoshF32":        "12235716295449048967",
	"Exp":            "13086182855126443131",
	"Exp2":           "7881867054063902437",
	"Exp2F32":        "4046671199277086711",
	"ExpF32":         "15540201933220377706",
	"Expm1":          "7784293954870179584",
	"Expm1F32":       "13768359197003779165",
	"Floor":          "5554388821525403466",
	"FloorF32":       "9225024658637353599",
	"Fma":            "11281808974061301224",
	"FmaF32":         "4605811991426213203",
	"FrExp":          "12560924253197104350",
	"Fract":          "844913540550302889",
	"FractF32":       "16674391169242686164",
	"Hypot":          "16918316945001580298",
	"HypotF32":       "7467694476253011395",
	"LdExp":          "14139440500398326399",
	"Log":            "6697157027777413760",
	"Log10":          "5872249706283095219",
	"Log10F32":       "8679671933994673703",
	"Log1p":          "13373226165996044360",
	"Log1pF32":       "13632019117091523037",
	"Log2":           "5181938491454287758",
	"Log2F32":        "8344181979536046500",
	"LogF32":         "4417444112879904409",
	"Mod":            "466965602454420622",
	"ModF32":         "10012925940304919746",
	"NextAfter":      "4685949356292604495",
	"NextAfterF32":   "1311057326257191562",
	"Pow":            "16791043357578836067",
	"PowF32":         "16775461940743979517",
	"Round":          "14165732780821534538",
	"RoundEven":      "11967976162664732490",
	"RoundEvenF32":   "1633303441210261355",
	"RoundF32":       "14191504373244655923",
	"RoundToZero":    "17628484322068354890",
	"RoundToZeroF32": "14810764622217707803",
	"Sin":            "1826498443787025167",
	"SinF32":         "8926412400866207624",
	"Sinh":           "4885566489536864209",
	"SinhF32":        "13692931231256809635",
	"Sqrt":           "2425418717078956071",
	"SqrtF32":        "8036020371651431868",
	"Tan":            "15358772516812366141",
	"TanF32":         "9314536709766757505",
	"Tanh":           "2753865303772921412",
	"TanhF32":        "18165529609629142098",
}
