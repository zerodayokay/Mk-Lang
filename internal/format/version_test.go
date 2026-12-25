// Why: a wrong version either writes forms an older mk refuses or stops
// upgrading a package that asked for them.
// What: TestManifestVersion and TestVersionFor.
// How: manifests as text, and a small tree of packages on disk.

package format

import (
	"os"
	"path/filepath"
	"testing"
)

func TestManifestVersion(t *testing.T) {
	t.Parallel()
	for _, c := range []struct {
		text string
		want Version
	}{
		{"const Package = pkg.Package(\n    name: \"a\",\n    mk: \"0.14\",\n)\n", Version{0, 14}},
		{"const Package = pkg.Package(name: \"a\", mk: \"1.2.3\")\n", Version{1, 2}},
		{"// mk: \"0.9\"\nconst Package = pkg.Package(name: \"mk\")\n", Newest},
		{"", Newest},
		{"export struct Package {\n    export mk: str\n}\n", Newest},
		{"const Package = pkg.Package(\n    name: \"a\",\n    mk: \"\",\n)\n", Newest},
		{"struct S {\n    mk: str\n}\n\nconst Q = S(mk: \"0.16\")\n\nconst Package = pkg.Package(\n    name: \"a\",\n    mk: \"0.14\",\n)\n", Version{0, 14}},
		{"const V = \"0.14\"\n\nconst Package = pkg.Package(\n    name: \"a\",\n    mk: V,\n)\n", Version{0, 14}},
		{"const V = W\n\nconst W = \"0.14\"\n\nconst Package = pkg.Package(\n    name: \"a\",\n    mk: V,\n)\n", Version{0, 14}},
		{"const mk = \"0.14\"\n\nconst Package = pkg.Package(\n    name: \"a\",\n    mk,\n)\n", Version{0, 14}},
		{"const V = V\n\nconst Package = pkg.Package(\n    name: \"a\",\n    mk: V,\n)\n", Oldest},
		{"const P = pkg.Package(mk: \"0.14\")\n\nconst Package = P\n", Version{0, 14}},
		{"const Package = pkg.Package(\n    name: \"a\",\n    mk: (\"0.14\"),\n)\n", Version{0, 14}},
		{"const Package = pkg.Package(\n    name: \"a\",\n    mk: r\"0.14\",\n)\n", Version{0, 14}},
		{"const Package = pkg.Package(\n    name: \"a\",\n    mk: \"0.1\\x34\",\n)\n", Version{0, 14}},
		{"const Package = pkg.Package(\n    name: \"a\",\n    mk: Ver(),\n)\n", Oldest},
		{"const Package = pkg.Package(\n    name: \"a\",\n    mk: if true { \"0.14\" } else { \"0.14\" },\n)\n", Oldest},
		{"const Package = pkg.Package(\n    name: \"a\",\n    mk: \"next\",\n)\n", Oldest},
		{"const Package = pkg.Package(\n    name: \"a\",\n    mk: \"0.-1\",\n)\n", Oldest},
		{"const Package = Make()\n", Oldest},
		{"const Package = pkg.Package(\"a\", \"0.14\")\n", Oldest},
		{"const Package = pkg.Package(\n    name: \"a\",\n    deps: [\n)\n", Oldest},
	} {
		if got := ManifestVersion(c.text); got != c.want {
			t.Errorf("%q: %v, want %v", c.text, got, c.want)
		}
	}
	if !V016.AtLeast(V014) || V014.AtLeast(V016) || !(Version{1, 0}).AtLeast(V016) {
		t.Error("AtLeast orders versions wrongly")
	}
}

func TestVersionFor(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	write := func(p, text string) string {
		t.Helper()
		p = filepath.Join(root, filepath.FromSlash(p))
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
		return p
	}
	write("old/pkg.mk", "const Package = pkg.Package(name: \"old\", mk: \"0.14\")\n")
	write("old/inner/pkg.mk", "const Package = pkg.Package(name: \"inner\")\n")
	for p, want := range map[string]Version{
		"old/main.mk": {0, 14}, "old/src/a/b.mk": {0, 14}, "old/pkg.mk": {0, 14}, "old/inner/src/c.mk": Newest,
	} {
		if got := VersionFor(write(p+".x", "")); got != want {
			t.Errorf("%s: %v, want %v", p, got, want)
		}
	}
}
