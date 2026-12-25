// Why: dot-variant touches more places than any other round, and its hard
// cases are at the edges: line starts, imports and one bad place among many.
// What: the places it rewrites and leaves, imports it drops or keeps, and the
// search when an import's group is refused.
// How: mk fix --canonical on packages in temporary directories, with the
// middle forms compared (deadFix); the search alone with a fake recheck.

package driver

import (
	"path/filepath"
	"strings"
	"testing"

	"mk/internal/diag"
	"mk/internal/source"
)

func TestCanonicalDotVariant(t *testing.T) {
	t.Parallel()
	got := deadFix(t, dotVariantSrc)
	wantLines(t, got,
		"    return c == .Red || .Green == c\n",
		// Alone on its line in a block: a statement.
		"    return if on {\n        Paint.Bare\n    } else { .Mix(of: 3) }\n",
		"        .Green,\n        // why\n        .Red,\n",
		// Nothing gives the enum.
		"    open := Color.Green\n",
		"    var c: Color = .Red\n    c = .Green\n",
		"        .Red,\n        some(.Green),\n        .Full(v: 2),\n",
		"Take(Same(Color.Red, &c), none, .Empty)")
}

// TestCanonicalDotVariantList: only the first element says which enum a list is
// of, so all keep the name; what stands inside an element has its own type.
func TestCanonicalDotVariantList(t *testing.T) {
	t.Parallel()
	got := deadFix(t, dotVariantSrc+`
export Lists(): int {
    open := [Color.Red, Color.Green, Color.Red]
    mixed := [Box[Color].Full(v: Color.Red), Box[Color].Empty]
    given: [2]Color = [Color.Red, Color.Green]
    return open.Len() + mixed.Len() + given.Len()
}
`)
	wantLines(t, got,
		"    open := [Color.Red, Color.Green, Color.Red]\n",
		"    mixed := [Box[Color].Full(v: .Red), Box[Color].Empty]\n",
		"    given: [2]Color = [.Red, .Green]\n")
}

const dotVariantSrc = `export enum Color {
    Red
    Green
}

export enum Paint {
    Bare
    Mix(of: int)
}

export enum Box[T] {
    Empty
    Full(v: T)
}

Take(c: Color, o: ?Color, b: Box[int]): bool {
    _ = (o, b)
    return c == Color.Red || Color.Green == c
}

Same[T](a: T, b: &T): T {
    return a
}

export Block(on: bool): Paint {
    return if on {
        Paint.Bare
    } else { Paint.Mix(of: 3) }
}

export Uses(): bool {
    list: [2]Color = [
        Color.Green,
        // why
        Color.Red,
    ]
    open := Color.Green
    var c: Color = Color.Red
    c = Color.Green
    return Take(
        Color.Red,
        some(Color.Green),
        Box[int].Full(v: 2),
    ) && Take(Same(Color.Red, &c), none, Box[int].Empty) && open == list[0]
}
`

// TestCanonicalDotVariantImports: an import whose every use goes, goes with
// them; one that is still used, or has a comment, stays.
func TestCanonicalDotVariantImports(t *testing.T) {
	t.Parallel()
	dir := writeTree(t, map[string]string{
		"pkg.mk":         "const Package = pkg.Package(name: \"p\", mk: \"0.16\")\n",
		"ink/ink.mk":     "export enum Color {\n    Red\n    Green\n}\n",
		"pen/pen.mk":     "import ink\n\nexport Draw(c: ink.Color): bool {\n    return c == ink.Color.Red\n}\n",
		"app/gone.mk":    "import ink\nimport pen\n\nexport Gone(): bool {\n    return pen.Draw(ink.Color.Red)\n}\n\nexport Gone2(): bool {\n    return pen.Draw(ink.Color.Green)\n}\n",
		"app/used.mk":    "import ink\nimport pen\n\nexport Used(): bool {\n    c := ink.Color.Red\n    return pen.Draw(ink.Color.Red) && pen.Draw(c)\n}\n",
		"app/comment.mk": "import ink // the colours\nimport pen\n\nexport Comment(): bool {\n    return pen.Draw(ink.Color.Red)\n}\n",
	})
	res, err := fixDir(t, Config{Root: dir}, FixOptions{})
	if err != nil || res.Stopped != "clean" {
		t.Fatalf("%v %+v", err, res)
	}
	for name, want := range map[string]string{
		"gone":    "import pen\n\nexport Gone(): bool {\n    return pen.Draw(.Red)\n}\n\nexport Gone2(): bool {\n    return pen.Draw(.Green)\n}\n",
		"used":    "import ink\nimport pen\n\nexport Used(): bool {\n    c := ink.Color.Red\n    return pen.Draw(.Red) && pen.Draw(c)\n}\n",
		"comment": "import ink // the colours\nimport pen\n\nexport Comment(): bool {\n    return pen.Draw(ink.Color.Red)\n}\n",
	} {
		if got := readFile(t, filepath.Join(dir, "app", name+".mk")); got != want {
			t.Errorf("%s:\n%s", name, got)
		}
	}
}

// TestProveParts: a candidate over several declarations that is refused is
// tried again as its parts, and only the bad part is lost.
func TestProveParts(t *testing.T) {
	t.Parallel()
	text := "import\n" + strings.Repeat("ok\n", 9)
	starts := []uint32{0}
	for i := range 9 {
		starts = append(starts, uint32(7+3*i))
	}
	ov := &overlay{files: map[string]string{"a": text}, seen: map[string]bool{"a": true}}
	edit := func(i int, c string) fixCand {
		return fixCand{path: "a", edits: []diag.Edit{{Span: source.Span{Start: starts[i], End: starts[i] + 1}, Text: c}}}
	}
	group := edit(0, "I")
	for i := 1; i <= 8; i++ {
		c := "g"
		if i == 5 {
			c = "X" // does not check
		}
		p := edit(i, c)
		group.parts = append(group.parts, p)
		group.edits = append(group.edits, p.edits...)
	}
	cands := []fixCand{group, edit(9, "g")}
	pv := &prover{r: &canonicalRun{ov: ov}, text: ov.snapshot(), items: itemIndex{"a": starts}, want: map[itemRef]bool{}, queue: map[itemRef][][]fixCand{}, at: -1}
	pv.join(cands)
	pv.recheck = func(set []fixCand) (map[itemRef]bool, bool, error) {
		ov.restore(pv.text)
		ov.apply(set)
		bad := map[itemRef]bool{}
		if at := strings.IndexByte(ov.files["a"], 'X'); at >= 0 {
			ref, _ := pv.items.at("a", uint32(at))
			bad[pv.lead(ref)] = true
		}
		return bad, false, nil
	}
	refs := []itemRef{pv.lead(itemRef{"a", 0}), {"a", 9}}
	for i, ref := range refs {
		pv.queue[ref] = [][]fixCand{{cands[i]}}
	}
	if err := pv.solve(refs); err != nil {
		t.Fatal(err)
	}
	ov.restore(pv.text)
	ov.apply(pv.kept)
	if want := "import\ngk\ngk\ngk\ngk\nok\ngk\ngk\ngk\ngk\n"; ov.files["a"] != want {
		t.Errorf("got %q", ov.files["a"])
	}
}
