// Why: a hole that reads the scope is short for a field of the record, so it
// may cost nothing and mean nothing else.
// What: TestHolesSameMIR, TestHoleBorrowFirst,
// TestRefSpec.
// How: lowers both forms and compares their MIR text; the fields of the long
// form are renamed to the paths the holes give.

package lower

import (
	"strings"
	"testing"
)

const holeTypes = `linear struct Big {
	n: int
	at: Pt
}
struct Pt {
	x: int
}
impl Format for Big {
	Format(&self, w: mut Writer): WriteError!void {
		try Print(mut w, "big")
	}
}
Bump(n: mut int): int {
	*n += 1
	return *n
}
Say[A: Fields[Format] + Plain](w: mut Writer, const f: str, args: A): WriteError!void {
	try Print(w, f, args)
}
Drop(b: Big) {
	Big(n, at) := b
	_ = n
	_ = at
}
const Lim = 4
`

// TestHolesSameMIR: each pair lowers to the same MIR: copies, loans of values
// that are not Plain, fields behind a reference, constants, repeated holes, a
// generic value, a capture, and holes beside a written record.
func TestHolesSameMIR(t *testing.T) {
	t.Parallel()
	sig := "(w: mut Writer, b: &Big, n: int, s: str): WriteError!void {\n"
	pairs := []struct{ name, short, long string }{
		{"Copy", sig + "\ttry Print(w, \"{n} {s:9} {n}\")\n}\n", sig + "\ttry Print(w, \"{n} {s:9} {n}\", (n, s))\n}\n"},
		{"Path", sig + "\ttry Print(w, \"{b.n} {b.at.x:04x}\")\n}\n", sig + "\ttry Print(w, \"{b_n} {b_at_x:04x}\", (b_n: b.n, b_at_x: b.at.x))\n}\n"},
		{"Const", sig + "\ttry Print(w, \"{Lim}\")\n}\n", sig + "\ttry Print(w, \"{Lim}\", (Lim: Lim))\n}\n"},
		{"Written", sig + "\tvar m := n\n\ttry Print(w, \"{m} {k} {s}\", (k: Bump(mut m)))\n}\n", sig + "\tvar m := n\n\ttry Print(w, \"{m} {k} {s}\", (m: m, s: s, k: Bump(mut m)))\n}\n"},
		{"Loan", "(w: mut Writer, n: int): WriteError!void {\n\tv := Big(n: 1, at: Pt(x: 2))\n\ttry Print(w, \"{n} {v}\")\n\tDrop(v)\n}\n", "(w: mut Writer, n: int): WriteError!void {\n\tv := Big(n: 1, at: Pt(x: 2))\n\ttry Print(w, \"{n} {v}\", (n, v: &v))\n\tDrop(v)\n}\n"},
		{"MutRef", "(w: mut Writer, m: mut Big): WriteError!void {\n\ttry Print(w, \"{m}\")\n}\n", "(w: mut Writer, m: mut Big): WriteError!void {\n\ttry Print(w, \"{m}\", (m: &*m))\n}\n"},
		{"Forward", sig + "\ttry Say(w, \"{n}\")\n}\n", sig + "\ttry Say(w, \"{n}\", (n: n))\n}\n"},
		{"Generic", "[T: Format + Plain](w: mut Writer, v: T): WriteError!void {\n\ttry Print(w, \"{v}\")\n}\n", "[T: Format + Plain](w: mut Writer, v: T): WriteError!void {\n\ttry Print(w, \"{v}\", (v))\n}\n"},
		{"Fmt", "(a: &Arena, n: int): OutOfMemory!str from a {\n\treturn try a.Fmt(\"{n:4}\")\n}\n", "(a: &Arena, n: int): OutOfMemory!str from a {\n\treturn try a.Fmt(\"{n:4}\", (n))\n}\n"},
	}
	var src strings.Builder
	src.WriteString(holeTypes)
	for _, p := range pairs {
		src.WriteString("Short" + p.name + p.short + "Long" + p.name + p.long)
	}
	l := lowerFmt(t, src.String())
	for _, p := range pairs {
		short := l.print("Short" + p.name)
		long := strings.ReplaceAll(l.print("Long"+p.name), "Long"+p.name, "Short"+p.name)
		long = strings.ReplaceAll(strings.ReplaceAll(long, "b_n", "b.n"), "b_at_x", "b.at.x")
		if short != long {
			t.Errorf("%s:\n%s\n----\n%s", p.name, short, long)
		}
	}
}

// TestHoleBorrowFirst: a hole's loan is formed before a written field runs.
func TestHoleBorrowFirst(t *testing.T) {
	t.Parallel()
	l := lowerFmt(t, holeTypes+`F(w: mut Writer, n: int): WriteError!void {
	var m := n
	v := Big(n: 1, at: Pt(x: 2))
	try Print(w, "{v} {k}", (k: Bump(mut m)))
	Drop(v)
}
`)
	p := l.print("F")
	if i, j := strings.Index(p, "= &_"), strings.Index(p, "Bump"); i < 0 || j < 0 || i > j {
		t.Errorf("the loan at %d, the call at %d:\n%s", i, j, p)
	}
}

// TestRefSpec: a `&int` takes the specs of an int, alignment included.
func TestRefSpec(t *testing.T) {
	t.Parallel()
	l := lowerFmt(t, `Ref(w: mut Writer, n: int, r: &int): WriteError!void {
	try Print(w, "{r:3} {r:04x}", (r))
}
Val(w: mut Writer, n: int, r: &int): WriteError!void {
	try Print(w, "{r:3} {r:04x}", (r: *r))
}
`)
	words := func(name string) (out []string) {
		for _, line := range strings.Split(l.print(name), "\n") {
			if i := strings.Index(line, "u32 "); i >= 0 && strings.Contains(line, "Fmt") {
				out = append(out, strings.SplitN(line[i:], ",", 2)[0])
			}
		}
		return out
	}
	ref, val := words("Ref"), words("Val")
	if len(ref) != 2 || strings.Join(ref, " ") != strings.Join(val, " ") {
		t.Errorf("spec words %v and %v", ref, val)
	}
}
