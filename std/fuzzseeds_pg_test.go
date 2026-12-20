// Why: a plain test passes with no fuzz inputs when the corpus is missing.
// What: TestFuzzSeeds_PgUuid checks replay of the PostgreSQL UUID cases.
// How: run the target in a copy of the Kit and match every input marker.

package std

import (
	"path/filepath"
	"testing"
)

func TestFuzzSeeds_PgUuid(t *testing.T) {
	t.Parallel()
	const fuzz = "fuzz_pg_uuid"
	kit := filepath.Join("..", "kits", "pg")
	seeds := fsrSeeds(t, filepath.Join(kit, "testdata", "fuzz", fuzz), "first-separator", "last-pair")
	root := t.TempDir()
	dir := filepath.Join(root, "pg")
	fsrCopyDir(t, kit, dir)
	stdDir := ""
	if !mkIsInternal(t) {
		stdDir = copyStd(t, root, nil)
	}
	out, status := mkCmdEnv(t, dir, stdDir, fsrCache(dir), "test", "--strict", "--show-output", "--run", fuzz)
	fsrCheck(t, out, status, "main", fuzz, nil, seeds)
}
