// Why: StagedFile.CommitOver on Windows leaves a name empty for some
// microseconds, and what another process does there, or an end of the process
// there, must never cost anybody a file.
// What: TestFs_OverHole.
// How: a program stops between the two renames at std.sys's test point 16,
// through a module of a copied std, and tells the test, which then acts as
// the other process: it saves a file, makes a directory, leaves a name whose
// removal is pending, does nothing, or ends the program. A last case gives the
// program a second name of the file itself as the free one.

package std

import (
	"bufio"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
)

// fsOverModule is std.fsover: it stops the program at the test point until a
// line comes in. The line "end" ends it there with status 9.
const fsOverModule = `import std.raw
import std.sys

Stop(p: *u8) {
    _ = sys.WriteSync(sys.StdHandle(1), "hole\n".AsBytes(), -1)
    var line: [16]u8 = [0; 16]
    n := sys.ReadSync(sys.StdHandle(0), mut line, -1).value
    if n >= 3 && line[0] == b'e' && line[1] == b'n' && line[2] == b'd' {
        sys.Exit(9)
    }
}

Nothing(p: *u8) {}

export StopInHole() {
    _ = sys.SysTestHook(16, Stop, raw.Null[u8](), true)
}

export FillDisk() {
    _ = sys.SysTestHook(17, Nothing, raw.Null[u8](), true)
}
`

const fsOverProg = `import std.fs
import std.fsover

export Main(sys: &System): fs.Error|OutOfMemory|WriteError!void {
    var buf: [8]u8 = [0; 8]
    var stage := try fs.StageAtomic(sys.arena, sys.io, "output", mut buf)
    onerr stage.Abandon()
    try stage.Writer().Str("new")
    if sys.args.Len() > 1 {
        fsover.FillDisk()
    } else {
        fsover.StopInHole()
    }
    match stage.CommitOver("output.earlier", fn(at: str): fs.Error!bool { return true }) {
        .Published { try sys.Print("published\n", ()) }
        .Unconfirmed(..) { try sys.Print("unconfirmed\n", ()) }
        .Refused { try sys.Print("refused\n", ()) }
        .Failed(cause) { try sys.Print("failed {cause}\n", (cause)) }
        .Left(published, cause) {
            if c := cause {
                try sys.Print("left {published} {c}\n", (published, c))
            }
        }
    }
}
`

func TestFs_OverHole(t *testing.T) {
	root := t.TempDir()
	stdDir := fs2Std(t, root)
	files := map[string]string{
		filepath.Join(stdDir, "fsover", "fsover.mk"): fsOverModule,
		filepath.Join(root, "main.mk"):               fsOverProg,
	}
	for name, text := range files {
		if err := os.MkdirAll(filepath.Dir(name), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(name, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	exe := filepath.Join(root, "over.exe")
	t.Setenv("MK_CACHE", filepath.Join(root, "cache"))
	if out, status := mkCmd(t, root, stdDir, "build", "-o", exe, "main.mk"); status != 0 {
		if strings.Contains(out, "no usable LLVM") {
			t.Skipf("needs the LLVM toolchain: %s", out)
		}
		t.Fatalf("mk build: exit %d\n%s", status, out)
	}
	var pending syscall.Handle
	cases := []struct {
		name  string
		args  []string
		act   func(t *testing.T, path string)
		reply string
		want  string
		files map[string]string
	}{
		{"nobody", nil, func(*testing.T, string) {}, "go", "published", map[string]string{"output": "new"}},
		{"a file", nil, func(t *testing.T, p string) {
			if err := os.WriteFile(p, []byte("stranger"), 0o644); err != nil {
				t.Fatal(err)
			}
		}, "go", "left false Exists", map[string]string{"output": "stranger", "output.earlier": "old"}},
		{"a directory", nil, func(t *testing.T, p string) {
			if err := os.Mkdir(p, 0o755); err != nil {
				t.Fatal(err)
			}
		}, "go", "left false Exists", map[string]string{"output": "<dir>", "output.earlier": "old"}},
		{"a pending removal", nil, func(t *testing.T, p string) { pending = fsOverPending(t, p) },
			"go", "left false Exists", map[string]string{"output.earlier": "old"}},
		{"the end", nil, func(*testing.T, string) {}, "end", "", map[string]string{"output.earlier": "old", ".tmp-": "new"}},
		{"a full disk", []string{"full"}, nil, "", "failed NoSpace", map[string]string{"output": "old"}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			dir := t.TempDir()
			path := filepath.Join(dir, "output")
			if err := os.WriteFile(path, []byte("old"), 0o644); err != nil {
				t.Fatal(err)
			}
			got := fsOverRun(t, exe, dir, c.args, c.act, c.reply)
			if pending != 0 {
				syscall.CloseHandle(pending)
				pending = 0
			}
			if got != c.want {
				t.Errorf("the program says %q, want %q", got, c.want)
			}
			if found := fsOverFiles(t, dir); !maps.Equal(found, c.files) {
				t.Errorf("the directory has %v, want %v", found, c.files)
			}
		})
	}
	// Windows can report a rename of a file to its own second name as done.
	t.Run("aside is a link of the file", func(t *testing.T) {
		dir := t.TempDir()
		path := filepath.Join(dir, "output")
		if err := os.WriteFile(path, []byte("old"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.Link(path, filepath.Join(dir, "output.earlier")); err != nil {
			t.Skipf("no hard links here: %v", err)
		}
		want := map[string]string{"output": "old", "output.earlier": "old"}
		for range 2 { // a first call that lost aside would let the second publish
			if got := fsOverRun(t, exe, dir, nil, func(*testing.T, string) {}, "go"); got != "failed Exists" {
				t.Errorf("the program says %q, want %q", got, "failed Exists")
			}
			if found := fsOverFiles(t, dir); !maps.Equal(found, want) {
				t.Fatalf("the directory has %v, want %v", found, want)
			}
		}
	})
}

// fsOverRun runs the program in dir, lets act happen in the hole, sends reply
// and gives the program's last line.
func fsOverRun(t *testing.T, exe, dir string, args []string, act func(*testing.T, string), reply string) string {
	t.Helper()
	cmd := exec.CommandContext(t.Context(), exe, args...)
	cmd.Dir = dir
	in, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	lines := bufio.NewScanner(out)
	last := ""
	for lines.Scan() {
		last = strings.TrimSpace(lines.Text())
		if last == "hole" {
			if _, err := os.Stat(filepath.Join(dir, "output")); err == nil {
				t.Error("the name is not empty between the renames")
			}
			act(t, filepath.Join(dir, "output"))
			if _, err := in.Write([]byte(reply + "\n")); err != nil {
				t.Fatal(err)
			}
			last = ""
		}
	}
	err = cmd.Wait()
	if ended := reply == "end"; (err != nil) != ended {
		t.Errorf("the program ended with %v", err)
	}
	return last
}

// fsOverPending makes a file at p and marks it for removal while a second
// handle keeps it: the name is taken by nothing that can be read.
func fsOverPending(t *testing.T, p string) syscall.Handle {
	t.Helper()
	name, err := syscall.UTF16PtrFromString(p)
	if err != nil {
		t.Fatal(err)
	}
	const deleteAccess, shareAll, deleteOnClose = 0x10000, 7, 0x4000000
	open := func(create, flags uint32) syscall.Handle {
		h, err := syscall.CreateFile(name, syscall.GENERIC_READ|deleteAccess, shareAll, nil, create, flags, 0)
		if err != nil {
			t.Fatal(err)
		}
		return h
	}
	keeper := open(syscall.CREATE_NEW, 0)
	syscall.CloseHandle(open(syscall.OPEN_EXISTING, deleteOnClose))
	return keeper
}

// fsOverFiles is each file of dir with its text, a stage under its fixed part.
func fsOverFiles(t *testing.T, dir string) map[string]string {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	found := map[string]string{}
	for e := range slices.Values(entries) {
		name, text := e.Name(), "<dir>"
		if !e.IsDir() {
			b, err := os.ReadFile(filepath.Join(dir, name))
			if err != nil {
				t.Fatal(err)
			}
			text = string(b)
		}
		if strings.HasPrefix(name, ".tmp-") {
			name = ".tmp-"
		}
		found[name] = text
	}
	return found
}
