// Why: a fuzz registration can pass without exercising its saved inputs.
// What: TestFuzzSeeds_IndexMapHistory checks every seed and the separate
// allocation refusal matrix against the public collection API.
// How: run the named blocks in a copy of the consumer package and compare
// the driver's replay markers with the sorted corpus names.

package std

import (
	"path/filepath"
	"testing"
)

func TestFuzzSeeds_IndexMapHistory(t *testing.T) {
	t.Parallel()
	const target = "fuzz_indexmap_history"
	const matrix = "indexmap_history retries each allocation under transient and persistent refusal"
	const entries = "indexmap_history retries the same entry and reserved growth"
	src := filepath.Join("..", "tests", "stdlib")
	seeds := fsrSeeds(t, filepath.Join(src, "testdata", "fuzz", target),
		"all-ops", "churn", "empty", "ensure-retry", "entry-retry", "first-growth", "mutate", "overwrite", "set-retry")
	root := t.TempDir()
	dir := filepath.Join(root, "stdlib")
	fsrCopyDir(t, src, dir)
	stdDir := ""
	if !mkIsInternal(t) {
		stdDir = copyStd(t, root, nil)
	}
	out, status := mkCmdEnv(t, dir, stdDir, fsrCache(dir),
		"test", "--strict", "--show-output", "--run", "indexmap_history")
	fsrCheck(t, out, status, "main", target, []string{matrix, entries}, seeds)
}
