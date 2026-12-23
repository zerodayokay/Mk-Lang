// Why: RenameNew promises that a taken name stays as it is. Windows does not
// refuse every name of the renamed file itself, and which it refuses depends on
// the drive, so std.fs has to.
// What: TestFs_RenameNewTaken.
// How: a program renames one path to another on the drive of the temporary
// directory. Names that Mk cannot make, hard links above all, are made here,
// and afterwards the directory must hold what it held.

package std

import (
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

const fsRenameNewProg = `import std.fs

export Main(sys: &System): WriteError!void {
    fs.RenameNew(sys.io, sys.args[1], sys.args[2]) else e {
        match e {
            fs.Exists { try sys.Print("exists\n", ()) }
            _ { try sys.Print("{e}\n", (e)) }
        }
        return
    }
    try sys.Print("renamed\n", ())
}
`

func TestFs_RenameNewTaken(t *testing.T) {
	root := t.TempDir()
	stdDir := fs2Std(t, root)
	if err := os.WriteFile(filepath.Join(root, "main.mk"), []byte(fsRenameNewProg), 0o644); err != nil {
		t.Fatal(err)
	}
	exe := filepath.Join(root, "rename.exe")
	t.Setenv("MK_CACHE", filepath.Join(root, "cache"))
	if out, status := mkCmd(t, root, stdDir, "build", "-o", exe, "main.mk"); status != 0 {
		if strings.Contains(out, "no usable LLVM") {
			t.Skipf("needs the LLVM toolchain: %s", out)
		}
		t.Fatalf("mk build: exit %d\n%s", status, out)
	}
	write := func(name, text string) error { return os.WriteFile(name, []byte(text), 0o644) }
	source := func() error { return write("src", "S") }
	for _, c := range []struct {
		name, from, to, want string
		make                 []func() error
		only                 string // the system the case is for, or all
	}{
		{"a free name", "src", "dst", "renamed", []func() error{source}, ""},
		{"its own name", "src", "src", "exists", []func() error{source}, ""},
		{"its own name by another way", "src", "./sub/../src", "exists",
			[]func() error{source, func() error { return os.Mkdir("sub", 0o755) }}, ""},
		{"its own name in other case", "src", "SRC", "exists", []func() error{source}, "windows"},
		{"a hard link of the same file", "src", "dst", "exists",
			[]func() error{source, func() error { return os.Link("src", "dst") }}, ""},
		{"a hard link of another file", "src", "dst", "exists", []func() error{source,
			func() error { return write("other", "O") }, func() error { return os.Link("other", "dst") }}, ""},
		{"a link to the file", "src", "dst", "exists",
			[]func() error{source, func() error { return os.Symlink("src", "dst") }}, ""},
		{"a directory at its own name", "src", "src", "exists",
			[]func() error{func() error { return os.Mkdir("src", 0o755) }}, ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			if c.only != "" && c.only != runtime.GOOS {
				t.Skipf("for %s", c.only)
			}
			t.Chdir(t.TempDir())
			for _, f := range c.make {
				if err := f(); err != nil {
					t.Skipf("this system does not let the test make it: %v", err)
				}
			}
			before := fsEntries(t)
			if c.want == "renamed" {
				before[c.to] = before[c.from]
				delete(before, c.from)
			}
			out, err := exec.Command(exe, c.from, c.to).CombinedOutput()
			if got := strings.TrimSpace(string(out)); err != nil || got != c.want {
				t.Errorf("RenameNew: %s, %v; want %s", got, err, c.want)
			}
			if after := fsEntries(t); !maps.Equal(after, before) {
				t.Errorf("the directory holds %v, want %v", after, before)
			}
		})
	}
}

// fsEntries is the kind and content of each entry of the current directory.
func fsEntries(t *testing.T) map[string]string {
	t.Helper()
	list, err := os.ReadDir(".")
	if err != nil {
		t.Fatal(err)
	}
	held := map[string]string{}
	for _, e := range list {
		text := ""
		if !e.IsDir() {
			b, err := os.ReadFile(e.Name())
			if err != nil {
				t.Fatal(err)
			}
			text = string(b)
		}
		held[e.Name()] = e.Type().String() + " " + text
	}
	return held
}
