// Why: `.Red` has no name before its dot, so an editor and mk query can only
// find it through what check bound it to.
//
// What: TestDotVariantEditor (hover, definition, references, tokens),
// TestDotVariantCompletion and TestDotVariantQueryUses; and
// TestDotVariantShader, the SPIR-V of a kernel in both forms.
//
// How: a small package read through the driver's editor API and mk query; a
// program that compares the two kernels' words.

package driver

import (
	"fmt"
	"slices"
	"strings"
	"testing"

	"mk/internal/source"
)

const dotVariantSource = `export enum Color {
    /// The colour of fire.
    Red
    Green
}

export enum Shape {
    Circle(r: int)
    Dot
}

struct Cell {
    c: Color
    s: Shape
}

Paint(c: Color, s: Shape): bool {
    return c == .Red && match s {
        .Circle(r) { r > 0 }
        .Dot { false }
    }
}

Swap(c: Color): Color {
    return match c {
        .Red { .Green }
        .Green { .Red }
    }
}

export Main(sys: &System) {
    cell := Cell(c: .Red, s: .Circle(r: 2))
    _ = Paint(cell.c, .Dot)
    _ = Swap(Color.Red)
}
`

func dotVariantSession(t *testing.T) (*Session, Result) {
	return v014Session(t, map[string]string{
		"pkg.mk":  "const Package = pkg.Package(name: \"dots\", bins: [pkg.Bin(name: \"dots\", root: \".\")])\n",
		"main.mk": dotVariantSource,
	})
}

func TestDotVariantEditor(t *testing.T) {
	t.Parallel()
	s, res := dotVariantSession(t)
	for _, c := range []struct{ anchor, name, owner string }{
		{"return c == .Red", "Red", "Color"},
		{"Cell(c: .Red", "Red", "Color"},
		{".Green { .Red }", "Red", "Color"},
		{"s: .Circle(r: 2)", "Circle", "Shape"},
		{"cell.c, .Dot", "Dot", "Shape"},
	} {
		h, ok := s.SymbolAt("main.mk", offIn(t, res, "main.mk", c.anchor, c.name))
		if !ok || h.Kind != SymVariant || h.Name != c.name || h.OwnerType != c.owner {
			t.Errorf("%s: symbol %+v, %v", c.anchor, h, ok)
			continue
		}
		if h.DeclPos.Path != "main.mk" || !strings.Contains(h.SigText, c.owner+"."+c.name) {
			t.Errorf("%s: declared at %+v, hover %q", c.anchor, h.DeclPos, h.SigText)
		}
	}

	refs, ok := s.ReferencesAt("main.mk", offIn(t, res, "main.mk", "c == .Red", "Red"), true)
	if !ok {
		t.Fatal("no references of .Red")
	}
	var got, want []uint32
	lines := strings.SplitAfter(dotVariantSource, "\n")
	at := func(p source.LineCol) uint32 {
		return uint32(len(strings.Join(lines[:p.Line-1], "")) + int(p.Col) - 1)
	}
	for _, r := range refs {
		from, to := at(r.Pos.LineCol), at(r.End.LineCol)
		if text := dotVariantSource[from:to]; text != "Red" {
			t.Errorf("a reference covers %q; a rename would write over it", text)
		}
		got = append(got, from)
	}
	for i := 0; ; {
		j := strings.Index(dotVariantSource[i:], "Red")
		if j < 0 {
			break
		}
		want = append(want, uint32(i+j))
		i += j + 3
	}
	slices.Sort(got)
	if !slices.Equal(got, want) {
		t.Errorf("references of Red at %v, want %v", got, want)
	}

	toks, ok := s.SemanticTokensForFile("main.mk")
	if !ok {
		t.Fatal("no tokens")
	}
	for _, at := range []uint32{offIn(t, res, "main.mk", "c == .Red", "Red"), offIn(t, res, "main.mk", "s: .Circle(r: 2)", "Circle")} {
		if !slices.ContainsFunc(toks, func(k SemTokenHit) bool { return k.Start == at && k.Kind == SemEnumMember }) {
			t.Errorf("no enum member token at %d", at)
		}
	}
}

func TestDotVariantCompletion(t *testing.T) {
	t.Parallel()
	s, _ := dotVariantSession(t)
	for _, c := range []struct{ old, new, want string }{
		{"Cell(c: .Red, s", "Cell(c: .|, s", "Green,Red"},
		{"Paint(cell.c, .Dot)", "Paint(cell.c, .|", "Circle,Dot"},
		{"Paint(cell.c, .Dot)", "Paint(cell.c, .D|", "Dot"},
		{"return c == .Red &&", "return c == .| &&", "Green,Red"},
		{"_ = Swap(Color.Red)", "x: Shape = .|", "Circle,Dot"},
		{".Red { .Green }", ".Red { .| }", "Green,Red"},
		{"s: .Circle(r: 2))", "s: if true { .| } else { .Dot })", "Circle,Dot"},
	} {
		before, after, _ := strings.Cut(c.new, "|")
		text := strings.Replace(dotVariantSource, c.old, before+after, 1)
		off := uint32(strings.Index(dotVariantSource, c.old) + len(before))
		hits, _ := s.CompletionsAtWithText("main.mk", text, off, ".")
		var got []string
		for _, h := range hits {
			got = append(got, h.Label)
		}
		slices.Sort(got)
		if strings.Join(got, ",") != c.want {
			t.Errorf("%s: %v, want %s", c.new, got, c.want)
		}
	}
	// The fields of a payload, by name.
	text := strings.Replace(dotVariantSource, ".Circle(r: 2)", ".Circle(", 1)
	off := uint32(strings.Index(text, "s: .Circle(") + len("s: .Circle("))
	hits, _ := s.CompletionsAtWithText("main.mk", text, off, "(")
	if !slices.ContainsFunc(hits, func(h CompletionHit) bool { return h.Label == "r" || strings.HasPrefix(h.Label, "r:") }) {
		t.Errorf("no field r after `.Circle(`: %v", hits)
	}
	if sig, ok := s.SignatureAtWithText("main.mk", text, off); !ok || !strings.Contains(sig.Label, "Circle(r: int)") {
		t.Errorf("signature after `.Circle(`: %+v, %v", sig, ok)
	}
}

// TestDotVariantQueryUses: a std enum named only by its variant is still an
// item the package uses, at the variant's name as for the long form.
func TestDotVariantQueryUses(t *testing.T) {
	t.Parallel()
	src := `import std.encoding

F(a: &Arena, s: []u8): OutOfMemory!str from a {
    if encoding.PercentSet.Query.Has(s[0]) {
        return try encoding.PercentEncode(a, s, .Query)
    }
    return try encoding.PercentEncode(a, s, encoding.PercentSet.Path)
}
`
	a := queryText(t, src, "uses")
	if a.Uses == nil {
		t.Fatal("no uses listing")
	}
	for _, u := range *a.Uses {
		if u.Item == "std.encoding.PercentSet" {
			at := func(line int, what string) string {
				l := strings.Split(src, "\n")[line-1]
				return fmt.Sprintf("callers.mk:%d:%d", line, strings.LastIndex(l, what)+1)
			}
			if !slices.Contains(u.Sites, at(5, "Query")) || !slices.Contains(u.Sites, at(7, "Path")) {
				t.Errorf("sites %v", u.Sites)
			}
			return
		}
	}
	t.Error("std.encoding.PercentSet is not listed")
}

func TestDotVariantShader(t *testing.T) {
	short := `import std.gpu

enum Mode {
	Add
	Mul
}

gpu Next(m: Mode): Mode {
	return if m == .Add { .Mul } else { .Add }
}

export shader compute(64, 1, 1) Kernel(gid: gpu.GlobalId, dst: gpu.StorageMut[0, 0, u32]) {
	var m: Mode = .Mul
	if gid.xyz.x == 3 {
		m = .Add
	}
	dst[gid.xyz.x] = if Next(m) == .Add { 1 } else { 2 }
}
`
	long := strings.NewReplacer("== .", "== Mode.", "{ .", "{ Mode.", "= .", "= Mode.").Replace(short)
	if strings.Contains(long, " .") {
		t.Fatalf("a short form is left in\n%s", long)
	}
	_, status, _ := runDriverProgram(t, writeTree(t, map[string]string{
		"pkg.mk": manifest(map[string]string{"bins": `[pkg.Bin(name: "dotgpu", root: "app", link_script: "", cpu: "", subsystem: "console")]`}),
		"a/a.mk": long,
		"b/b.mk": short,
		"app/app.mk": `import std.gpu
import a
import b

export Main(sys: &System): int {
	_ = sys
	x := gpu.ShaderOf(a.Kernel).code.spirv
	y := gpu.ShaderOf(b.Kernel).code.spirv
	if x.Len() == 0 || x.Len() != y.Len() {
		return 1
	}
	for i in 0..x.Len() {
		if x[i] != y[i] {
			return 2
		}
	}
	return 0
}
`,
	}), Config{Target: HostTarget(), Tools: needTools(t), CacheDir: t.TempDir()})
	if status != 0 {
		t.Errorf("the two kernels' SPIR-V differs (exit %d)", status)
	}
}
