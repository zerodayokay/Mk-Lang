// Why: whether a string formats is not known while names are resolved, so
// the names in its holes may leave nothing behind but a HoleLit.
//
// What: tests of what a hole keeps to itself (diagnostics, uses, captures,
// Refs), of the unused names held for check, and of renames that reach into a
// string.
//
// How: small modules over the fake prelude, whose Print any call may name.

package resolve

import (
	"strings"
	"testing"

	"mk/internal/ast"
	"mk/internal/diag"
)

// holeRefs spells the refs of an item's holes, one word per hole.
func (b *built) holeRefs(ii *ItemInfo) string {
	var out []string
	for _, h := range ii.Holes {
		for _, x := range h.Lit.Holes {
			r := h.Ref(HoleRoot(x).ID())
			out = append(out, b.in.Str(HoleRoot(x).Name)+"="+r.Kind.String()+itoa(int(r.A)))
		}
	}
	return strings.Join(out, " ")
}

func TestHolesAreSoft(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	b := w.add("main", opt{}, `struct P {
    x: int
}

const Lim = 3

Parse(s: str) {}

Show(s: str, r: (n: int)) {}

F(p: P, n: int) {
    held := 1
    used := 2
    Parse("{held} {p.x} {nope} {Lim} {used}")
    Show("{n}", (n: used))
}
`)
	b.want(t)
	f := b.infoOf(t, "main.F")
	if got := b.holeRefs(f); !strings.HasPrefix(got, "held=local3 p=param1 nope=poison0 Lim=item") || !strings.HasSuffix(got, "used=local4 n=none0") {
		t.Errorf("holes %q", got)
	}
	if ds := f.Holes[0].Diags; len(ds) != 1 || ds[0].Code != diag.E0201 || b.lc(ds[0].At) != "14:26" {
		t.Errorf("diags %v", ds)
	}
	if n := f.Holes[0].Reads.Len(); n == 0 {
		t.Errorf("%d reads in the hole", n)
	}
	if len(f.HeldUnused) != 1 || f.HeldUnused[0].Diag.Message != "`held` is never used" || f.HeldUnused[0].Holes[0].Lit != f.Holes[0].Lit.ID() {
		t.Errorf("held %v", f.HeldUnused)
	}
	ast.Inspect(b.files[0], func(n ast.Node) bool {
		if l, ok := n.(*ast.BasicLit); ok {
			for _, x := range l.Holes {
				if r := b.info.Files[0].Refs[x.ID()]; r.Kind != RefNone {
					t.Errorf("a hole has the ref %v in the file's table", r)
				}
			}
		}
		return n != nil
	})
}

func TestHoleCaptures(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	b := w.add("main", opt{}, `Use(f: fn()) {}

Show(s: str) {}

F(z: int, y: int, b: int) {
    Use(fn() {
        Show("{z} {b}")
        Use(fn() {
            Show("{y} {z}")
        })
        _ = b
    })
}
`)
	b.want(t)
	spell := func(key string) string {
		var out []string
		ii := b.infoOf(t, key)
		for _, c := range ii.Captures {
			s := b.in.Str(c.Name) + "=" + c.Of.Kind.String() + itoa(int(c.Of.A))
			if c.Soft {
				s += "?"
			}
			out = append(out, s)
		}
		return strings.Join(out, " ") + "; " + b.holeRefs(ii)
	}
	if got := spell("main.F#fn0"); got != "b=param3 y=param2? z=param1?; z=capture2 b=capture0" {
		t.Errorf("outer %q", got)
	}
	if got := spell("main.F#fn0#fn0"); got != "y=capture1? z=capture2?; y=capture0 z=capture1" {
		t.Errorf("inner %q", got)
	}
}

func TestHoleImport(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	w.add("lib", opt{}, "export const Limit = 3\n")
	b := w.add("main", opt{}, "import lib\n\nShow(s: str) {}\n\nF() {\n    Show(\"{lib.Limit}\")\n}\n")
	b.want(t)
	if h := b.info.HeldImports; len(h) != 1 || h[0].Diag.Code != diag.E0208 || len(h[0].Holes) != 1 {
		t.Errorf("held %v", h)
	}
}

// TestHoleRename: a proven rename edits the names in a string only where the
// call prints for certain.
func TestHoleRename(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	b := w.add("main", opt{}, "Show(s: str) {}\n\nF(sys: &System) {\n    myName := 1\n    sys.Print(\"{myName}\")\n}\n\nG() {\n    myName := 1\n    Show(\"{myName}\")\n}\n")
	ds := b.only(diag.E0207)
	if len(ds) != 2 {
		t.Fatalf("%v", b.codes())
	}
	for _, d := range ds {
		switch b.lc(d.At) {
		case "4:5":
			if len(d.Fixes) != 1 || len(d.Fixes[0].Edits) != 2 || b.lc(d.Fixes[0].Edits[1].Span) != "5:17" {
				t.Errorf("F: %+v", d.Fixes)
			}
		default:
			if len(d.Fixes) != 0 || len(d.Alternatives) != 1 {
				t.Errorf("G: %+v %v", d.Fixes, d.Alternatives)
			}
		}
	}
}

// TestHolePending: a hole's name a gen line may still declare settles into
// the HoleLit, found or not.
func TestHolePending(t *testing.T) {
	t.Parallel()
	w := newWorld(t, true)
	gen := w.add("g", opt{}, "export Make(g: mut Gen): void {\n    _ = g\n}\n")
	_ = gen
	b := w.add("main", opt{}, "import g\n\ngen g.Make()\n\nShow(s: str) {}\n\nF() {\n    Show(\"{nope}\")\n}\n")
	for _, c := range b.codes() {
		if c == "E0201" {
			t.Errorf("codes %v", b.codes())
		}
	}
	h := b.infoOf(t, "main.F").Holes[0]
	if len(h.Diags) != 1 || h.Refs[0].Ref.Kind != RefPoison {
		t.Errorf("%v %v", h.Diags, h.Refs)
	}
}
