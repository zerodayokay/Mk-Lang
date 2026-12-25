// Why: an upgrade is one command, so its flags have to say what they did and
// what they left.
// What: the held-back line and --mk of mk fix --canonical, --all-targets, and
// the combinations that are refused.
// How: runs the command on a package in a temporary directory.

package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestFixCanonicalFlags(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	for name, text := range map[string]string{
		"pkg.mk": "const Package = pkg.Package(name: \"p\", mk: \"0.8\")\n",
		"lib.mk": "export Get(o: ?int, xs: []int, i: u8): int {\n    n := o else { return 0 }\n    return n + xs[int(i)]\n}\n",
	} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	for _, args := range [][]string{{"--mk", "0.14"}, {"--all-targets"}, {"--canonical", "--all-targets", "--json"}} {
		st, _, errOut := mk(append(append([]string{"fix"}, args...), dir)...)
		if st != 2 || !strings.HasPrefix(errOut, "mk fix: --") {
			t.Errorf("%q: status %d, %s", args, st, errOut)
		}
	}
	st, out, errOut := mk("fix", "--canonical", dir)
	if st != 0 || !strings.Contains(out, "index-cast") || !strings.Contains(out, "`mk fix --canonical --mk 0.14`") {
		t.Errorf("held: status %d\n%s%s", st, out, errOut)
	}
	st, out, errOut = mk("fix", "--canonical", "--all-targets", "--mk", "0.14", dir)
	if st != 0 || !strings.Contains(out, "target x86_64-") || !strings.Contains(out, "else-jump") || strings.Contains(out, "--mk 0.14`") {
		t.Errorf("--mk: status %d\n%s%s", st, out, errOut)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "pkg.mk")); !strings.Contains(string(b), `mk: "0.14"`) {
		t.Errorf("pkg.mk: %s", b)
	}
}
