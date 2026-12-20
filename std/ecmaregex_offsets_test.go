// Why: the byte offsets of dense global matches must take linear work.
// What: TestEcmaregexGlobalOffsetWork bounds execution counts on ASCII input.
// How: read mk test coverage for the facade only. Each match asks for two
// endpoints and advances the cursor by one byte, so even the loop guard runs
// at most three times per match. This needs no instrumentation in the kit.

package std

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestEcmaregexGlobalOffsetWork(t *testing.T) {
	root := t.TempDir()
	kit := filepath.Join(root, "ecmaregex")
	fsrCopyDir(t, filepath.Join("..", "kits", "ecmaregex"), kit)
	trace := filepath.Join(root, "offsets.lcov")
	out, status := mkCmd(t, kit, filepath.Join(ecmaregexRepoRoot(t), "std"),
		"test", "--strict", "--run", "ExecAllWtf8 dense ASCII offsets", "--cover", "--cover-out", trace)
	if status != 0 {
		t.Fatalf("mk test exited %d\n%s", status, out)
	}
	data, err := os.ReadFile(trace)
	if err != nil {
		t.Fatal(err)
	}
	const matches = 256 // tests_offsets.mk
	var peak, line int
	var facade bool
	for row := range strings.Lines(string(data)) {
		if file, ok := strings.CutPrefix(row, "SF:"); ok {
			facade = filepath.Base(strings.TrimSpace(file)) == "ecmaregex.mk"
		}
		if facade && strings.HasPrefix(row, "DA:") {
			var at, count int
			if _, err := fmt.Sscanf(row, "DA:%d,%d", &at, &count); err != nil {
				t.Fatal(err)
			}
			if count > peak {
				peak, line = count, at
			}
		}
	}
	if peak < matches || peak > 3*matches {
		t.Fatalf("ecmaregex.mk:%d peak block count %d for %d matches, want %d..%d", line, peak, matches, matches, 3*matches)
	}
}
