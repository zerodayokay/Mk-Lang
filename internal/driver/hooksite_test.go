// Why: an edit above a function moves its lines and leaves its cached body
// in use; a failed Assert and an error trace must name the new line.
//
// What: TestHookSitesFollowEdits.
//
// How: one program goes through edits, each built or tested over the cache
// of those before it, in dev, native dev, checked and mk test; every report
// is the one its source has now.

package driver

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"mk/internal/types"
)

func TestHookSitesFollowEdits(t *testing.T) {
	const (
		in = "In(n: int): Bad!int {\n    if n > 0 {\n        fail Bad\n    }\n    return n\n}\n\n"
		// check's lines are apart from in's, so a moved one moves the other.
		check = "Check(a: int) {\n    b := a + 1\n    Assert(b == 9)\n}\n\n"
		main  = "export Main(sys: &System): Bad!void {\n    if sys.args.Len() > 1 {\n        _ = try In(1)\n    }\n    Check(3)\n}\n\n"
		block = "test \"t\" {\n    Check(3)\n}\n"
		inner = "Check(a: int) {\n    // one more line\n\n    b := a + 1\n    Assert(b == 9)\n}\n\n"
		other = "Check(a: int) {\n    // one more line\n\n    b := a + 1\n    Assert(b == 10)\n}\n\n"
		blank = "Check(a: int) {\n    // one more line\n\n    b := a + 1\n    Assert( b  ==10 )\n}\n\n"
	)
	steps := []struct {
		name, file, src, text string
	}{
		{"first", "main.mk", "error Bad\n\n" + in + check + main + block, "b == 9\n  left:  4\n  right: 9\n"},
		{"a comment above", "main.mk", "// new\n\nerror Bad\n\n" + in + check + main + block, "b == 9\n  left:  4\n  right: 9\n"},
		{"lines in the function", "main.mk", "// new\n\nerror Bad\n\n" + in + inner + main + block, "b == 9\n  left:  4\n  right: 9\n"},
		{"the function moved", "main.mk", "error Bad\n\n" + inner + main + in + block, "b == 9\n  left:  4\n  right: 9\n"},
		{"the file renamed", "moved.mk", "error Bad\n\n" + inner + main + in + block, "b == 9\n  left:  4\n  right: 9\n"},
		{"the condition alone", "moved.mk", "error Bad\n\n" + other + main + in + block, "b == 10\n  left:  4\n  right: 10\n"},
		{"its blanks alone", "moved.mk", "error Bad\n\n" + blank + main + in + block, "b == 10\n  left:  4\n  right: 10\n"},
	}
	// at is where the line that holds s first starts in src, as a site.
	at := func(file, src, s string) string {
		t.Helper()
		i := strings.Index(src, s)
		if i < 0 {
			t.Fatalf("no %q in the program", s)
		}
		return file + ":" + itoaQ(1+strings.Count(src[:i], "\n")) + ":" + itoaQ(i-strings.LastIndexByte(src[:i], '\n'))
	}
	target := HostTarget()
	for _, mode := range []struct {
		name string
		cfg  Config
		test bool
	}{
		{name: "dev", cfg: Config{Profile: types.Dev}},
		{name: "native", cfg: Config{Profile: types.Dev, Backend: BackendNative}},
		{name: "checked", cfg: Config{Profile: types.Checked}},
		{name: "test", test: true},
	} {
		t.Run(mode.name, func(t *testing.T) {
			dir, cache := t.TempDir(), t.TempDir()
			for _, st := range steps {
				file := filepath.Join(dir, st.file)
				if err := os.WriteFile(file, []byte(st.src), 0o644); err != nil {
					t.Fatal(err)
				}
				report := "panic: assert at " + at(st.file, st.src, "Assert(") + ": " + st.text
				cfg := mode.cfg
				cfg.Root, cfg.CacheDir = file, cache
				if mode.test {
					rep := mkTest(t, cfg, TestOptions{})
					if len(rep.Tests) != 1 || !strings.HasPrefix(rep.Tests[0].Output, report) {
						t.Errorf("%s: %+v\nwant %q", st.name, rep.Tests, report)
					}
					continue
				}
				cfg.Target, cfg.Tools = target, needTools(t)
				s, err := NewSession(cfg)
				if err != nil {
					t.Fatal(err)
				}
				r, paths, err := s.Build(filepath.Join(t.TempDir(), "x"+exeSuffix(target)))
				if err != nil {
					t.Fatal(err)
				}
				if len(r.Report.Diags) > 0 || len(paths) != 1 {
					t.Fatalf("%s:\n%s", st.name, r.Report.Text(r.Sources))
				}
				if _, stderr, code := runExe(t, target, paths[0], ""); code != 101 || !strings.HasPrefix(stderr, report) {
					t.Errorf("%s: exit %d, %q\nwant %q", st.name, code, stderr, report)
				}
				trace := "    at " + at(st.file, st.src, "fail Bad") + "\n    at " + at(st.file, st.src, "try In") + "\n"
				if _, stderr, code := runExe(t, target, paths[0], "", "x"); code != 1 || !strings.Contains(stderr, trace) {
					t.Errorf("%s: exit %d, %q\nwant the trace %q", st.name, code, stderr, trace)
				}
			}
		})
	}
}
