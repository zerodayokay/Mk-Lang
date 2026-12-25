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
		ok   bool
	}{
		{"const Package = pkg.Package(\n    name: \"a\",\n    mk: \"0.14\",\n)\n", Version{0, 14}, true},
		{"const Package = pkg.Package(name: \"a\", mk: \"1.2.3\")\n", Version{1, 2}, true},
		{"// mk: \"0.9\"\nconst Package = pkg.Package(name: \"mk\")\n", Version{}, false},
		{"const Package = pkg.Package(mk: \"next\")\n", Version{}, false},
		{"", Version{}, false},
	} {
		if got, ok := ManifestVersion(c.text); ok != c.ok || ok && got != c.want {
			t.Errorf("%q: %v %v, want %v %v", c.text, got, ok, c.want, c.ok)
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
