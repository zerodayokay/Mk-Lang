// Why: a rename that reaches some of the files that use a name and not the
// others leaves a package that does not compile and that no second run mends.
//
// What: TestFixWritesAllOrNothing, TestWriteTogether and
// TestWriteTogetherLink.
//
// How: one file of a package is made read-only, and the replacement of one
// file of a set is made to fail; the files must then be as they were.

package driver

import (
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func TestFixWritesAllOrNothing(t *testing.T) {
	t.Parallel()
	files := map[string]string{
		"pkg.mk":       fixBecomeManifest,
		"src/main.mk":  "export Main(sys: &System) {\n    p := point(x: 4)\n    Assert(p.x == 4 && Get(p) == 4)\n}\n",
		"src/point.mk": "struct point {\n    x: int\n}\n\nGet(p: point): int {\n    return p.x\n}\n",
	}
	dir := writeTree(t, files)
	locked := filepath.Join(dir, "src", "point.mk")
	if err := os.Chmod(locked, 0o444); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(locked, 0o644) }) // or TempDir cannot remove it
	if f, err := os.OpenFile(locked, os.O_WRONLY, 0); err == nil {
		f.Close()
		t.Skip("this user can write a read-only file")
	}
	s, err := NewSession(Config{Root: dir, CacheDir: t.TempDir(), LazyStd: true})
	if err != nil {
		t.Fatal(err)
	}
	_, err = s.Fix(FixOptions{})
	if err == nil || !strings.Contains(err.Error(), "point.mk") || !strings.Contains(err.Error(), "the fixes changed no file") {
		t.Errorf("the error is %v", err)
	}
	sameTree(t, dir, files)
}

func TestWriteTogether(t *testing.T) {
	t.Parallel()
	before := map[string]string{"a.mk": "a\n", "b.mk": "b\n", "c.mk": "c\n"}
	set := func(dir string) []newText {
		return []newText{{filepath.Join(dir, "a.mk"), "a2\n", "a\n"}, {filepath.Join(dir, "b.mk"), "b2\n", "b\n"}, {filepath.Join(dir, "c.mk"), "c2\n", "c\n"}}
	}
	broken := errors.New("the disk is gone")
	for _, c := range []struct {
		name string
		// fails says whether the n-th rename, from 0, fails.
		fails func(n int) bool
		after map[string]string
		says  []string
	}{
		{"all written", func(int) bool { return false }, map[string]string{"a.mk": "a2\n", "b.mk": "b2\n", "c.mk": "c2\n"}, nil},
		{"first fails", func(n int) bool { return n == 0 }, before, []string{"a.mk", "the fixes changed no file"}},
		{"last fails", func(n int) bool { return n == 2 }, before, []string{"c.mk", "the fixes changed no file"}},
		// a.mk and b.mk were replaced and the first to go back cannot.
		{"putting back fails", func(n int) bool { return n == 2 || n == 3 }, map[string]string{"a.mk": "a\n", "b.mk": "b2\n", "c.mk": "c\n"}, []string{"c.mk", "b.mk", "its old text is in"}},
	} {
		dir := writeTree(t, before)
		if err := os.Chmod(filepath.Join(dir, "a.mk"), 0o600); err != nil {
			t.Fatal(err)
		}
		n := -1
		err := writeTogether(set(dir), func(from, to string) error {
			if n++; c.fails(n) {
				return broken
			}
			return os.Rename(from, to)
		})
		if (err == nil) != (c.says == nil) {
			t.Errorf("%s: error %v", c.name, err)
		}
		for _, w := range c.says {
			if err != nil && !strings.Contains(err.Error(), w) {
				t.Errorf("%s: the error lacks %q: %v", c.name, w, err)
			}
		}
		if c.name == "putting back fails" && err != nil {
			_, old, _ := strings.Cut(err.Error(), "its old text is in ")
			if b, rerr := os.ReadFile(strings.TrimSpace(old)); rerr != nil || string(b) != "b\n" {
				t.Errorf("%s: the old text is lost: %q %v", c.name, b, rerr)
			} else if err := os.Remove(strings.TrimSpace(old)); err != nil {
				t.Fatal(err)
			}
		}
		sameTree(t, dir, c.after)
		if fi, err := os.Stat(filepath.Join(dir, "a.mk")); err != nil || runtime.GOOS != "windows" && fi.Mode().Perm() != 0o600 {
			t.Errorf("%s: a.mk has another mode: %v %v", c.name, fi.Mode(), err)
		}
	}
}

// TestWriteTogetherChanged: a file that no longer holds the text the fixes were
// made from stops them all; other line ends are the same text.
func TestWriteTogetherChanged(t *testing.T) {
	t.Parallel()
	dir := writeTree(t, map[string]string{"a.mk": "a\n", "b.mk": "mine\n"})
	a, b := filepath.Join(dir, "a.mk"), filepath.Join(dir, "b.mk")
	err := writeTogether([]newText{{a, "a2\n", "a\n"}, {b, "b2\n", "b\n"}}, os.Rename)
	if err == nil || !strings.Contains(err.Error(), "b.mk was changed while the fixes were made") {
		t.Errorf("error %v", err)
	}
	sameTree(t, dir, map[string]string{"a.mk": "a\n", "b.mk": "mine\n"})
	if err := os.WriteFile(b, []byte("b\r\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := writeTogether([]newText{{b, "b2\n", "b\n"}}, os.Rename); err != nil {
		t.Error(err)
	}
}

// TestWriteTogetherLink: a file reached through a link is replaced where it
// is, and the link stays.
func TestWriteTogetherLink(t *testing.T) {
	t.Parallel()
	dir := writeTree(t, map[string]string{"real/a.mk": "a\n"})
	link := filepath.Join(dir, "a.mk")
	if err := os.Symlink(filepath.Join(dir, "real", "a.mk"), link); err != nil {
		t.Skip("no symbolic links here: ", err)
	}
	if err := writeTogether([]newText{{link, "a2\n", "a\n"}}, os.Rename); err != nil {
		t.Fatal(err)
	}
	fi, err := os.Lstat(link)
	b, rerr := os.ReadFile(filepath.Join(dir, "real", "a.mk"))
	if err != nil || rerr != nil || fi.Mode()&os.ModeSymlink == 0 || string(b) != "a2\n" {
		t.Errorf("link %v %v, file %q %v", fi, err, b, rerr)
	}
}

// sameTree checks that dir holds these files and no other.
func sameTree(t *testing.T, dir string, want map[string]string) {
	t.Helper()
	left := 0
	err := filepath.WalkDir(dir, func(p string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		rel, _ := filepath.Rel(dir, p)
		b, err := os.ReadFile(p)
		if text, ok := want[filepath.ToSlash(rel)]; !ok || text != string(b) {
			t.Errorf("%s holds %q, want %q", rel, b, text)
		}
		left++
		return err
	})
	if err != nil || left != len(want) {
		t.Errorf("%d files, want %d: %v", left, len(want), err)
	}
}
