// Why: a hole names a value only where the call formats; everywhere else the
// string must stay text, whatever it spells.
// What: tests of what a committed hole does (types, loans, visibility,
// captures, errors at the hole), of what an uncommitted one does not, and of
// the unused names that wait for the answer.
// How: small bodies over the test prelude, every diagnostic compared, E0208
// included.

package check

import (
	"testing"

	"mk/internal/diag"
	"mk/internal/types"
)

const holePre = `struct R {
	name: str
	line: int
	big: Big
}
struct Big {
	n: int
}
impl Format for Big {
	Format(&self, w: mut Writer): WriteError!void {
		try Print(mut w, "big")
	}
}
struct Raw {
	n: int
}
Parse(s: str) {
}
Use(const f: fn()) {
	f()
}
const Lim = 4
`

// checkHoles is checkBody with holePre before src and every E0208 kept; the
// lines of want count from src's first.
func checkHoles(t *testing.T, want, src string) *built {
	t.Helper()
	w := newWorld(t, true)
	b := w.add("m", opt{}, holePre+src)
	ds := append(b.diags(), b.bodyDiags(t)...)
	for _, d := range ds {
		if f := w.sm.File(d.At.File); f != nil && d.At.Start < uint32(len(holePre)) {
			t.Fatalf("in the header:\n%s", dump(w, ds))
		}
	}
	if got := codes(w, ds); got != shiftLines(want, 22) {
		t.Fatalf("diagnostics %q, want %q\n%s", got, shiftLines(want, 22), dump(w, ds))
	}
	return b
}

// shiftLines adds n to the line of each `CODE@line:col`.
func shiftLines(want string, n int) string {
	out, i := "", 0
	for i < len(want) {
		if want[i] != '@' {
			out += want[i : i+1]
			i++
			continue
		}
		line := 0
		for i++; want[i] != ':'; i++ {
			line = line*10 + int(want[i]-'0')
		}
		out += "@" + itoa(line+n)
	}
	return out
}

func TestHoles(t *testing.T) {
	t.Parallel()
	pre := "F(var out: Writer, n: int): WriteError!void {\n"
	for _, c := range []struct{ name, src, want string }{
		{"names and paths", "F(var out: Writer, r: &R): WriteError!void {\n\tx := 1\n\ttry Print(mut out, \"{x} {r.name} {r.big} {r.big.n} {Lim} {x}\")\n}\n", ""},
		{"record wins", pre + "\ttry Print(mut out, \"{n} {n}\", (n: \"text\"))\n}\n", ""},
		{"record beside", pre + "\ts := \"a\"\n\ttry Print(mut out, \"{n} {s} {k:.2}\", (k: 1.5))\n}\n", ""},
		{"unknown", pre + "\ttry Print(mut out, \"{n} {nope} {nope}\")\n}\n", "E0201@2:27 E0201@2:34"},
		{"unknown field", "F(var out: Writer, r: &R): WriteError!void {\n\ttry Print(mut out, \"{r.nam}\")\n}\n", "E0203@2:25"},
		{"no Format", "F(var out: Writer, r: &Raw): WriteError!void {\n\ttry Print(mut out, \"{r}\")\n}\n", "E0706@2:21"},
		{"optional", "F(var out: Writer, r: ?int): WriteError!void {\n\ttry Print(mut out, \"{r}\")\n}\n", "E0706@2:21"},
		{"wrong spec", "F(var out: Writer, s: str): WriteError!void {\n\ttry Print(mut out, \"{s:x}\")\n}\n", "E0706@2:21"},
		{"function", pre + "\ttry Print(mut out, \"{n} {Parse}\")\n}\n", "E0706@2:21"},
		{"type", pre + "\ttry Print(mut out, \"{n} {Raw}\")\n}\n", "E0301@2:27"},
		{"unused field stays", pre + "\ttry Print(mut out, \"{n}\", (k: 1))\n}\n", "E0706@2:21"},
		{"struct argument", "F(var out: Writer, r: Raw, k: int): WriteError!void {\n\ttry Print(mut out, \"{k}\", r)\n}\n", "E0706@2:21"},
		{"const generic", "F[const N: int](var out: Writer): WriteError!void {\n\ttry Print(mut out, \"{N}\")\n}\n", ""},
		{"const fn", "F(var out: Writer, const f: fn()): WriteError!void {\n\ttry Print(mut out, \"{f}\")\n}\n", "E0705@2:23 E0706@2:21"},
		{"text", pre + "\tParse(\"{nope} {n} {n.x}\")\n}\n", ""},
		{"unused in text", "F() {\n\tk := 1\n\tParse(\"{k}\")\n}\n", "E0208@2:2"},
		{"used once in text", "F(var out: Writer): WriteError!void {\n\tk := 1\n\tParse(\"{k}\")\n\ttry Print(mut out, \"{k}\")\n}\n", ""},
		{"unknown callee keeps quiet", "F(f: G) {\n\tk := 1\n\tf.M(\"{k}\")\n}\n", "E0201@1:6"},
		{"constructor and fn value", "struct S {\n\ts: str\n}\n\nF(f: fn(str)) {\n\tk := 1\n\tf(\"{k}\")\n\t_ = S(s: \"{k}\")\n}\n", "E0208@6:2"},
		{"fixed record type", "F(var out: Writer): WriteError!void {\n\tk := 1\n\ttry Print[(n: int)](mut out, \"{k} {n}\", (n: 1))\n}\n", "E0706@3:31"},
		{"text captures nothing", "Take(f: fn()) {\n}\n\nF(k: int) {\n\tTake(fn() {\n\t\tParse(\"{k}\")\n\t})\n}\n", ""},
		{"format captures", "Take(f: fn(&Arena)) {\n}\n\nF(k: int) {\n\tTake(fn(a: &Arena) {\n\t\t_ = a.Fmt(\"{k}\") else return\n\t})\n}\n", "E0609@6:15 E0609@6:15"},
		{"unused in a literal", "F() {\n\tk := 1\n\tUse(fn() {\n\t\tParse(\"{k}\")\n\t})\n}\n", "E0208@2:2"},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			checkHoles(t, c.want, c.src)
		})
	}
}

// TestHoleCapture: a fn literal captures what its committed holes read, and
// nothing for a string that is text, at any depth.
func TestHoleCapture(t *testing.T) {
	t.Parallel()
	b := checkHoles(t, "", `F(a: &Arena, k: int, z: int, b: Big, y: int) {
	Use(fn() {
		Parse("{k} {y}")
		_ = a.Fmt("{b}") else return
		Use(fn() {
			_ = a.Fmt("{z}") else return
			Parse("{y}")
		})
		Use(fn() {
			Parse("{y} {b}")
		})
	})
}
`)
	want := map[string]string{"F#fn0": "a b z", "F#fn0#fn0": "a z", "F#fn0#fn1": ""}
	for key, names := range want {
		body := b.w.c.Check(b.m, b.item(key))
		got := ""
		for i, c := range body.Captures {
			if i > 0 {
				got += " "
			}
			got += b.w.in.Str(c.Name)
			if c.Mode != CapShared {
				t.Errorf("%s: %s has mode %d", key, got, c.Mode)
			}
		}
		if got != names {
			t.Errorf("%s captures %q, want %q", key, got, names)
		}
		if (body.EnvRef != types.NoType) != (names != "") {
			t.Errorf("%s: EnvRef %d", key, body.EnvRef)
		}
	}
	if n := len(b.w.c.Check(b.m, b.item("F")).Envs); n != 1 {
		t.Errorf("%d environments in F", n)
	}
}

// TestHoleReads: only a committed hole is something the body depends on.
func TestHoleReads(t *testing.T) {
	t.Parallel()
	b := checkHoles(t, "", "Text() {\n\tParse(\"{Lim}\")\n}\n\nFmt(var out: Writer): WriteError!void {\n\ttry Print(mut out, \"{Lim}\")\n}\n")
	lim := b.w.items.Get(b.item("Lim")).Key
	reads := func(name string) bool {
		body := b.w.c.Check(b.m, b.item(name))
		for _, r := range body.Reads.Sorted() {
			if r.Key == lim {
				return true
			}
		}
		return false
	}
	if reads("Text") || !reads("Fmt") {
		t.Errorf("Text reads Lim: %v, Fmt: %v", reads("Text"), reads("Fmt"))
	}
}

// TestHoleUnknownGroups: a repeated unknown name follows from the first.
func TestHoleUnknownGroups(t *testing.T) {
	t.Parallel()
	b := checkHoles(t, "E0201@2:23 E0201@2:30", "F(var out: Writer): WriteError!void {\n\ttry Print(mut out, \"{nope} {nope} {k}\", (k: 1))\n}\n")
	ds := b.bodyDiags(t)
	if ds[0].Cause != nil || ds[1].Cause == nil || ds[1].Cause.Code != diag.E0201 || len(ds[0].Alternatives) != 1 {
		t.Errorf("%+v %+v", ds[0], ds[1])
	}
}
