// Why: a module that names the universe constant Target with no edge on
// std.target fails now and then, by timing alone.
//
// What: TestTargetIsReadFirst.
//
// How: std.target is held back through TestHooks.OnStage.

package driver

import (
	"path/filepath"
	"regexp"
	"testing"
	"time"

	"mk/internal/types"
)

// TestTargetIsReadFirst: the universe constant Target has its type in
// std.target, so every std module that names it waits for that module, with
// an import or without one. std.target is held back, so a missing edge fails
// every time and not now and then.
func TestTargetIsReadFirst(t *testing.T) {
	t.Parallel()
	dir := testPkg(t, map[string]string{"r.mk": "export Main(sys: &System) {\n    _ = sys\n}\n"})
	for _, tgt := range []types.Target{types.X86_64Windows, types.X86_64Linux} {
		cfg := Config{Root: filepath.Join(dir, "r.mk"), Target: tgt, NoCache: true}
		cfg.TestHooks.OnStage = func(module string, _ Stage, begin bool) {
			if begin && module == "std.target" {
				time.Sleep(300 * time.Millisecond)
			}
		}
		s, err := NewSession(cfg)
		if err != nil {
			t.Fatal(err)
		}
		if r := s.Check(); len(r.Report.Diags) > 0 {
			t.Fatalf("%s: %s", tgt.Name, r.Report.Text(r.Sources))
		}
		names := regexp.MustCompile(`\bTarget\.`)
		seen := 0
		for _, m := range s.allMods() {
			if !m.std || m.path == "std.target" {
				continue
			}
			uses := false
			for _, f := range m.files {
				if f.src != nil && names.MatchString(f.src.Text) {
					uses = true
				}
			}
			if !uses {
				continue
			}
			seen++
			if !containsPath(closure(m), "std.target") {
				t.Errorf("%s: %s names Target and does not wait for std.target", tgt.Name, m.path)
			}
		}
		if seen < 2 {
			t.Errorf("%s: %d std modules name Target; the test sees too few", tgt.Name, seen)
		}
	}
}

func containsPath(ms []*modNode, path string) bool {
	for _, m := range ms {
		if m.path == path {
			return true
		}
	}
	return false
}
