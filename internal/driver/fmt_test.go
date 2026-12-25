// Why: mk fmt over a package must leave alone what is not the package's own.
// What: TestFormatPathSkipsVendor.
// How: a tree with badly laid out files, and the list of those Check names.

package driver

import (
	"path/filepath"
	"strings"
	"testing"
)

// TestFormatPathSkipsVendor: a package's vendor directory is not entered, one
// that belongs to no package is, and a path given inside it is formatted.
func TestFormatPathSkipsVendor(t *testing.T) {
	t.Parallel()
	const ugly = "A()   {\n}\n"
	manifest := "const Package = pkg.Package(\n    name: \"a\",\n)\n"
	dir := writeTree(t, map[string]string{
		"pkg.mk": manifest, "src/a.mk": ugly, "vendor/x/pkg.mk": manifest, "vendor/x/src/b.mk": ugly,
		"src/vendor/c.mk": ugly, "gen/d.mk": ugly,
	})
	for path, want := range map[string]string{
		".": "src/a.mk src/vendor/c.mk", "vendor": "vendor/x/src/b.mk", "vendor/x": "vendor/x/src/b.mk", "vendor/x/src/b.mk": "vendor/x/src/b.mk",
	} {
		res, err := FormatPath(filepath.Join(dir, filepath.FromSlash(path)), FmtOptions{Check: true})
		if err != nil {
			t.Fatal(err)
		}
		var got []string
		for _, f := range res.Files {
			if f.Err != nil {
				t.Error(f.Err)
			}
			if f.Changed {
				got = append(got, strings.TrimPrefix(f.Path, filepath.ToSlash(dir)+"/"))
			}
		}
		if strings.Join(got, " ") != want {
			t.Errorf("mk fmt %s changes %v, want %s", path, got, want)
		}
	}
}
