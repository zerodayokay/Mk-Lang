// Why: a name a test binds lives in the block and in the later parts of the
// condition, and an editor must see it as it sees a match arm's.
//
// What: TestLSPIsTest: symbols, references, semantic tokens and completion
// in `if a := …, a is .Circle(r), r > 1 { }`.
//
// How: one checked file, asked through the driver's LSP functions.

package driver

import (
	"strings"
	"testing"
)

func TestLSPIsTest(t *testing.T) {
	t.Parallel()
	src := `enum Shape {
    Circle(r: int)
    Empty
}

Find(n: int): ?Shape {
    if n > 0 {
        return some(Shape.Circle(r: n))
    }
    return none
}

Area(n: int): int {
    if shape := Find(n), shape is .Circle(r), r > 1 {
        return r * 3
    }
    flat := Shape.Empty is .Empty
    return if flat { 1 } else { 0 }
}

export Main(sys: &System) {
    _ = sys
    _ = Area(2)
}
`
	s, res := v014Session(t, map[string]string{"main.mk": src})
	at := func(anchor, what string) uint32 { return offIn(t, res, "main.mk", anchor, what) }
	for _, c := range []struct{ anchor, what, name string }{
		{"r > 1", "r", "r"}, {"r * 3", "r", "r"}, {"shape := Find", "shape", "shape"}, {"shape is", "shape", "shape"}, {".Circle(r), r", "Circle", "Circle"}, {".Empty\n", "Empty", "Empty"},
	} {
		h, ok := s.SymbolAt("main.mk", at(c.anchor, c.what))
		if !ok || h.Name != c.name {
			t.Errorf("SymbolAt(%q) = %q, %v", c.anchor, h.Name, ok)
		}
	}
	refs, ok := s.ReferencesAt("main.mk", at("r * 3", "r"), true)
	if !ok || len(refs) != 3 {
		t.Errorf("references of r: %v, %v, want 3", refs, ok)
	}
	refs, ok = s.ReferencesAt("main.mk", at("Circle(r), r", "Circle"), true)
	if !ok || len(refs) != 3 {
		t.Errorf("references of Circle: %v, %v, want 3", refs, ok)
	}
	refs, ok = s.ReferencesAt("main.mk", at("shape := Find", "shape"), true)
	if !ok || len(refs) != 2 {
		t.Errorf("references of shape: %v, %v, want 2", refs, ok)
	}
	toks, _ := s.SemanticTokensForFile("main.mk")
	kinds := map[uint32]SemTokenKind{}
	for _, tk := range toks {
		kinds[tk.Start] = tk.Kind
	}
	if k := kinds[at("Circle(r), r", "Circle")]; k != SemEnumMember {
		t.Errorf("Circle is token kind %d", k)
	}
	if k := kinds[at("r), r > 1", "r")]; k != SemLocal {
		t.Errorf("r is token kind %d", k)
	}
	if k := kinds[at("shape := Find", "shape")]; k != SemLocal {
		t.Errorf("shape is token kind %d", k)
	}
	for _, c := range []struct{ old, now string }{
		{"shape is .Circle(r), r > 1", "shape is ."}, {"flat := Shape.Empty is .Empty", "flat := n > 0 && Find(n).Must() is ."}, {"shape is .Circle(r), r > 1", "&shape is ."},
		{"shape is .Circle(r), r > 1", "shape is .Empty | .Ci"},
	} {
		text := strings.Replace(strings.Replace(src, c.old, c.now, 1), "return r * 3", "return 3", 1)
		hits, ok := s.CompletionsAtWithText("main.mk", text, uint32(strings.Index(text, c.now)+len(c.now)), ".")
		found := false
		for _, h := range hits {
			found = found || h.Label == "Circle"
		}
		if !ok || !found {
			t.Errorf("completion after %q: %v, %v", c.now, hits, ok)
		}
	}
}
