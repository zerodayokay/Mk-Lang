// Why: an operand is read at its own position (doc/memory.md, R13), so a call
// must be accepted exactly when the same call is with that operand read into a
// local on the line before. One missed kind of read rejects sound code, and
// one read moved too far would accept a conflict.
// What: TestOperandLoadMatchesLocal.
// How: every source of a loan, times every call and construction form, times
// the source used again or not, is written twice, direct and through a local,
// and the two functions must get the same codes from a full check. A minimum
// of accepted and rejected pairs keeps the table from becoming one-sided.

package driver

import (
	"fmt"
	"slices"
	"strings"
	"testing"
)

const loadOrderPrelude = `struct V {
    s: []int
    n: int
}

struct M {
    s: mut []int
    n: int
}

struct P {
    a: int
    b: int
}

struct Mut {
    v: int
    r: mut [2]int
}

struct Shared {
    r: &[2]int
    v: int
}

MakeV(s: []int): V from s {
    return V(s: s, n: 9)
}

MakeM(s: mut []int): M from s {
    return M(s: s, n: 9)
}

First(v: int, r: mut [2]int) {
    r[0] = v
}

Last(r: mut [2]int, v: int) {
    r[0] = v
}

Look(v: int, r: &[2]int) {
    UseInt(v + r[0])
}

UseInt(x: int) {
    Assert(x > -9)
}

`

func TestOperandLoadMatchesLocal(t *testing.T) {
	t.Parallel()
	reads := []struct{ setup, read string }{
		{"h := a[..]", "h[1]"},
		{"h := &a", "h[i]"},
		{"h := &a[1]", "*h"},
		{"h := mut a[..]", "h[i]"},
		{"h := mut a[0]", "*h"},
		{"h := V(s: a[..], n: 9)", "h.n"},
		{"h := V(s: a[..], n: 9)", "h.s[1]"},
		{"h := MakeV(a[..])", "h.n"},
		{"h := MakeV(a[..])", "h.s[i]"},
		{"h := MakeM(mut a[..])", "h.n"},
		{"h := MakeM(mut a[..])", "h.s[1]"},
		{"h := [MakeV(a[..]), MakeV(b[..])]", "h[i].n"},
		{"h := [a[..], b[..]]", "h[1][i]"},
		{"h := (s: a[..], k: 3)", "h.k"},
		{"w := MakeV(a[..])\n    h := &w", "h.n"},
		{"h := mut b[..]", "h[1]"},
		{"h := &b", "a[1]"},
		{"h := &b", "MakeV(a[..]).n"},
		{"h := &b", "p.a"},
		{"h := &b", "xs[i]"},
		{"h := &b", "v.n"},
	}
	forms := []string{
		"First(@, mut a)",
		"Last(mut a, @)",
		"Look(@, &a)",
		"x := Mut(v: @, r: mut a)\n    x.r[0] = x.v",
		"x := Shared(r: &a, v: @)\n    UseInt(x.v + x.r[0])",
		"x := (r: mut a, v: @)\n    x.r[0] = x.v",
		"x := mut a[@..]\n    x[0] = 1",
		"x := a[..@]\n    UseInt(x.Len())",
	}
	uses := []string{"", "\n    k := &h\n    _ = k"}

	var src strings.Builder
	src.WriteString(loadOrderPrelude)
	line := func() int { return strings.Count(src.String(), "\n") + 1 }
	type fn struct {
		start int
		text  string
	}
	var fns []fn
	add := func(setup, body string) {
		text := fmt.Sprintf(`F%d(p: &P, xs: []int, v: V) {
    var a := [3, 4]
    var b := [5, 6]
    var i := 1
    i = 0
    b[1] = p.b + xs[i] + v.n
    a[1] = b[1]
    %s
    _ = &h
    %s
}

`, len(fns), setup, body)
		fns = append(fns, fn{line(), text})
		src.WriteString(text)
	}
	for _, r := range reads {
		for _, f := range forms {
			for _, u := range uses {
				add(r.setup, strings.ReplaceAll(f, "@", r.read)+u)
				add(r.setup, "e := "+r.read+"\n    "+strings.ReplaceAll(f, "@", "e")+u)
			}
		}
	}
	res := checkText(t, src.String())
	codes := make([][]string, len(fns))
	for _, d := range res.Report.Diags {
		c := d.Diag.Code.String()
		at := int(res.Sources.LineCol(d.Diag.At.StartPos()).Line)
		k, ok := slices.BinarySearchFunc(fns, at, func(f fn, at int) int { return f.start - at })
		if !ok {
			k--
		}
		if k < 0 || c != "E0501" && c != "E0504" {
			t.Fatalf("line %d: %s %s", at, c, d.Diag.Message)
		}
		codes[k] = append(codes[k], c)
	}
	accepted, rejected := 0, 0
	for k := 0; k < len(fns); k += 2 {
		direct, local := codes[k], codes[k+1]
		if !slices.Equal(direct, local) {
			t.Errorf("direct %v, through a local %v:\n%s", direct, local, fns[k].text)
		}
		if len(local) == 0 {
			accepted++
		} else {
			rejected++
		}
	}
	if accepted < 100 || rejected < 50 {
		t.Errorf("%d accepted and %d rejected pairs: the table no longer covers both", accepted, rejected)
	}
}
