// Why: v0.14.0 adds the Zero universe builtin/bound, mutable and destructuring
// BindCond forms, struct/array/rest InHead loop patterns, rest patterns in
// match, and bare else jumps; resolution must bind every name and reading
// accurately.
// What: TestV014ZeroResolve, TestV014BindCondAndInHeadResolve,
// TestV014BareElseAndMatchRestResolve.
// How: resolves small modules through the helpers_test.go harness and checks
// Refs, Readings, Local flags and diagnostics.

package resolve

import (
	"testing"

	"mk/internal/ast"
	"mk/internal/source"
)

func TestV014ZeroResolve(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, `struct P {
    x: i32
}

Make[T: Zero](): T {
    return Zero[T]()
}

Infer[A: Fields[Zero]](a: &A): P {
    _ = a
    return Zero()
}

Bad[T: zero]() { }
`)
	b.want(t, "E0207@14:8")
	if r := b.ref("Zero", 0); r.Kind != RefUniverse || source.Symbol(r.A) != source.SymZero {
		t.Errorf("bound Zero ref = %+v, want RefUniverse(SymZero)", r)
	}
	if r := b.ref("Zero", 1); r.Kind != RefUniverse || source.Symbol(r.A) != source.SymZero {
		t.Errorf("call Zero[T] ref = %+v, want RefUniverse(SymZero)", r)
	}
	if r := b.ref("Zero", 2); r.Kind != RefUniverse || source.Symbol(r.A) != source.SymZero {
		t.Errorf("Fields[Zero] ref = %+v, want RefUniverse(SymZero)", r)
	}
	if r := b.ref("Zero", 3); r.Kind != RefUniverse || source.Symbol(r.A) != source.SymZero {
		t.Errorf("call Zero() ref = %+v, want RefUniverse(SymZero)", r)
	}
	var ix *ast.IndexExpr
	ast.Inspect(b.files[0], func(n ast.Node) bool {
		if e, ok := n.(*ast.IndexExpr); ok {
			ix = e
		}
		return true
	})
	if ix == nil {
		t.Fatal("missing IndexExpr for Zero[T]")
	}
	if rd := b.info.Files[0].Readings[ix.ID()]; rd != ReadGeneric {
		t.Errorf("Zero[T] reading = %v, want ReadGeneric", rd)
	}
	if rd := b.info.Files[0].Readings[ix.Args[0].ID()]; rd != ReadType {
		t.Errorf("Zero[T] arg reading = %v, want ReadType", rd)
	}
}

func TestV014BindCondAndInHeadResolve(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, `struct Inner {
    c: int
    d: int
}

struct Outer {
    a: int
    b: Inner
}

F(opt_n: ?int, opt_o: ?Outer, opt_arr: ?[2]int, xs: []Outer, arrs: [][2]int) {
    if var x := opt_n {
        x = 1
        _ = x
    }
    for var Outer(a, b: Inner(c, ..), ..) := opt_o {
        a = 2
        c = 3
        _ = a
        _ = c
    }
    if [p, q] := opt_arr {
        _ = p
        _ = q
    }
    for Outer(a, ..) in xs {
        _ = a
    }
    for i, Outer(a, ..) in xs {
        _ = i
        _ = a
    }
    for [u, v] in arrs {
        _ = u
        _ = v
    }
}
`)
	b.want(t, "")
	var fInfo *ItemInfo
	for _, ii := range b.info.Items {
		if ii.Item == w.item("main.F").ID {
			fInfo = ii
		}
	}
	if fInfo == nil || fInfo.Body == nil {
		t.Fatal("missing resolve body for main.F")
	}
	foundVar := map[string]bool{}
	foundKind := map[string]LocalKind{}
	for _, l := range fInfo.Body.Locals {
		nm := w.in.Str(l.Name)
		if l.Var {
			foundVar[nm] = true
		}
		foundKind[nm] = l.Kind
	}
	for _, nm := range []string{"x", "a", "c"} {
		if !foundVar[nm] {
			t.Errorf("expected local %q to be var", nm)
		}
	}
	if foundKind["x"] != LocalPattern {
		t.Errorf("x kind = %v, want LocalPattern", foundKind["x"])
	}
	if foundKind["u"] != LocalLoop || foundKind["v"] != LocalLoop {
		t.Errorf("array loop locals kinds: u=%v v=%v, want LocalLoop", foundKind["u"], foundKind["v"])
	}
}

func TestV014BareElseAndMatchRestResolve(t *testing.T) {
	t.Parallel()
	w := newWorld(t, false)
	b := w.add("main", opt{}, `error Bad(code: int)

enum E {
    A(x: int, y: int)
    B(x: int)
}

G(): Bad!int {
    return 1
}

F(): Bad!int {
    outer: for {
        a := G() else e return e.code
        b := G() else e fail e
        c := G() else break outer
        d := G() else continue outer
        _ = a + b + c + d
    }
    return 0
}

M(e: E): int {
    match e {
        .A(x, ..) { return x }
        .B(..) { return 0 }
    }
}
`)
	b.want(t, "")
}
