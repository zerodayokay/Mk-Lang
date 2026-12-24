// Why: inside `if T is X` a type written T is X, so the branch's MIR must
// name X wherever check recorded it, or mir.Validate fails on a call whose
// generic argument is T and whose argument is the narrowed copy.
// What: TestNarrowedTypeArgLowers, TestNarrowedChainLowers,
// TestNarrowedFnLitLowers and TestNarrowedCopies (which values a branch copies
// or moves, and which come back).
// How: a std module over a std.raw stub calls raw.ReadUnaligned[T] and
// Id[T] inside `if T is u32`; the generic body lowers with Validate on, and
// both calls in the branch take u32; a chain of two tests lowers a
// parameter, a var, a mut T and the result at u32; fn literals and a fn
// parameter naming T lower at u32 in the branch.

package lower

import (
	"strings"
	"testing"
)

func TestNarrowedTypeArgLowers(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	w.add("std.raw", opt{std: true}, "export ReadUnaligned[T: Plain](p: *T): T\n").wantClean(t)
	b := w.add("std.mnarrow", opt{std: true}, `import std.raw

Id[T](x: T): T {
	return x
}

F[T: Plain](p: *T, x: T): T {
	if T is u32 {
		unsafe "test" {
			return Id[T](raw.ReadUnaligned[T](p)) + x
		}
	}
	return x
}
`)
	b.wantClean(t)
	l := lowerModule(t, w, b)
	s := l.print("F")
	for _, want := range []string{"ReadUnaligned[u32]", "Id[u32]"} {
		if !strings.Contains(s, want) {
			t.Errorf("the branch does not call %s:\n%s", want, s)
		}
	}
}

// TestNarrowedChainLowers: inside `if T is U { if U is u32 { .. } }` a
// parameter, a `var` written in the branch, a `mut T` written through and
// the result are all u32 in the inner branch, so the body passes Validate.
func TestNarrowedChainLowers(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	b := w.add("std.mchain", opt{std: true}, `Id[T](x: T): T {
	return x
}

F[T: Plain, U: Plain](x: T, p: mut T): T {
	var v: T = x
	if T is U {
		if U is u32 {
			v = Id[T](v) + 10
			*p = *p + 100
			return v * 3
		}
	}
	return v
}
`)
	b.wantClean(t)
	l := lowerModule(t, w, b)
	if s := l.print("F"); !strings.Contains(s, "Id[u32]") {
		t.Errorf("the inner branch does not call Id[u32]:\n%s", s)
	}
}

// TestNarrowedFnLitLowers: inside `if T is u32` a fn literal whose
// signature names T, a capturing literal reading a parameter of type T and
// a parameter of fn type naming T are all u32 there, so the bodies pass
// Validate.
func TestNarrowedFnLitLowers(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	b := w.add("std.mfnlit", opt{std: true}, `Do(const f: fn(): int): int {
	return f()
}

Lit[T: Plain](x: T): T {
	if T is u32 {
		h := fn(y: T): T { return y }
		return h(x) + 1
	}
	return x
}

Cap[T: Plain](x: T): int {
	if T is u32 {
		return Do(fn(): int { return int(x) * 10 })
	}
	return -1
}

Param[T: Plain](x: T, f: fn(T): T): T {
	if T is u32 {
		return f(x) + 1
	}
	return x
}
`)
	b.wantClean(t)
	lowerModule(t, w, b) // every unit lowers with Validate on
}

// TestNarrowedCopies: a branch copies or moves only what it names; a plain
// value it writes is copied back, one that is not plain is moved back on every
// edge after which it may matter; one that is plain as an X alone ends with the
// branch, named or not.
func TestNarrowedCopies(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	b := w.add("m", opt{}, `error Bad

linear struct Tok {
	id: int
}

Unnamed[T: Plain](x: T, y: T): int {
	if T is int {
		return y
	}
	return 0
}

Written[T: Plain](var x: T): T {
	if T is int {
		x = 2
	}
	return x
}

Ends[T](x: T, drop: fn(T)) {
	if T is int {
		return
	}
	drop(x)
}

Left[T](x: T, drop: fn(T)) {
	if T is Tok {
		_ = x.id
	}
	drop(x)
}

Fails[T](x: T, drop: fn(T)): Bad!void {
	if T is Tok {
		if x.id == 0 {
			fail Bad
		}
		Tok(..) := x
		return
	}
	drop(x)
}
`)
	b.wantClean(t)
	l := lowerModule(t, w, b)
	for _, c := range []struct {
		fn             string
		in, copy, move int // narrowed copies made, copied back, moved back
	}{{"Unnamed", 1, 0, 0}, {"Written", 1, 1, 0}, {"Ends", 1, 0, 0}, {"Left", 1, 0, 1}, {"Fails", 1, 0, 1}} {
		s := l.print(c.fn)
		in := strings.Count(s, "= Narrow[int](") + strings.Count(s, "= Narrow[Tok](")
		cp, mv := strings.Count(s, "= Narrow[$0](copy"), strings.Count(s, "= Narrow[$0](move")
		if in != c.in || cp != c.copy || mv != c.move {
			t.Errorf("%s makes %d narrowed copies and gives %d back by copy, %d by move; want %d, %d and %d:\n%s",
				c.fn, in, cp, mv, c.in, c.copy, c.move, s)
		}
	}
}
