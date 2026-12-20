// Why: reaching a Node fuzz callback does not establish a comparison.
// What: TestEcmaregexNodeReport separates checked results from skips.
// How: replay three inputs in a private Kit copy and verify the appended
// records in seed order, including skips when Node is unavailable.

package std

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestEcmaregexNodeReport(t *testing.T) {
	root := t.TempDir()
	kit := filepath.Join(root, "ecmaregex")
	fsrCopyDir(t, filepath.Join("..", "kits", "ecmaregex"), kit)
	const target = "fuzz_ecmaregex_node"
	seeds := filepath.Join(kit, "testdata", "fuzz", target)
	if err := os.Rename(seeds, filepath.Join(root, "original-seeds")); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(seeds, 0o755); err != nil {
		t.Fatal(err)
	}
	for name, input := range map[string][]byte{
		"a-short":  {0},
		"b-match":  {0, 0, 0, 255, 0}, // a on a
		"c-syntax": {0, 0, 40},        // a leading *
	} {
		if err := os.WriteFile(filepath.Join(seeds, name), input, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	report := filepath.Join(root, "outcomes")
	if err := os.WriteFile(report, []byte("prior\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	env := []string{"MK_ECMAREGEX_REPORT=" + report}
	want := "prior\nshort\ncompared\nsyntax\n"
	if _, err := exec.LookPath("node"); err != nil {
		want = "prior\nshort\nmissing\nmissing\n"
	}
	out, code := mkCmdEnv(t, kit, filepath.Join(ecmaregexRepoRoot(t), "std"),
		env, "test", "--strict", "--show-output", "--run", target)
	if code != 0 {
		t.Fatalf("seed replay exited %d\n%s", code, out)
	}
	data, err := os.ReadFile(report)
	if err != nil {
		t.Fatal(err)
	}
	if string(data) != want || !strings.Contains(out, "node short") {
		t.Fatalf("report %q, want %q\n%s", data, want, out)
	}
}
