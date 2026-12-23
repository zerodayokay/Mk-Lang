// Why: a private directory has to stay one when somebody later opens the
// directory above it, and it is of no use to a person whose program made it as
// an administrator and today runs without that. Whoever may rename it can put
// a directory of their own in its place.
// What: TestFs_PrivateLater and TestFs_PrivatePlanted.
// How: a program makes a private and a plain directory side by side. icacls
// then gives every account rights to the directory above, which reach what
// inherits. The same user without administrator rights works in the private
// one, and then the first program goes on with what that one left. The planted
// directory gives the same rights as the private one that it replaces and
// belongs to another account. Its owner then tries to hide: behind a list too
// long for a small buffer, and by not letting the user read the rights. That
// last look is the standard user's, because an administrator's program can have
// a privilege that reads them all the same.

package std

import (
	"fmt"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strings"
	"testing"
	"unicode/utf16"
)

const fsPrivateProg = `import std.fs

ReachName(r: fs.Reach): str {
    return match r {
        .Private { "private" }
        .Movable { "movable" }
        .Others { "others" }
        .Unknown { "unknown" }
    }
}

OwnerName(r: fs.Owner): str {
    return match r {
        .Own { "own" }
        .Another { "another" }
        .Unknown { "unknown" }
    }
}

// Reach and Owner ask by the path and through what is open. The answers must be
// the same.
Reach(io: Io, p: str): fs.Error!str {
    r := ReachName(try fs.ReachOf(io, p))
    if p.EndsWith("first") {
        return r
    }
    d := try fs.HeldDir.Open(io, p)
    defer d.Close()
    return if ReachName(try d.Reach(io)) == r { r } else { "differs" }
}

Owner(io: Io, p: str): fs.Error!str {
    r := OwnerName(try fs.OwnerOf(io, p))
    d := try fs.HeldDir.Open(io, p)
    defer d.Close()
    f := try fs.Open(io, "top/closed/first")
    defer f.Abandon()
    file := OwnerName(try f.Owner(io))
    if file != OwnerName(try fs.OwnerOf(io, "top/closed/first")) {
        return "differs"
    }
    return if OwnerName(try d.Owner(io)) == r { r } else { "differs" }
}

export Main(sys: &System): fs.Error|OutOfMemory|Utf8Error|WriteError!void {
    io := sys.io
    a := sys.arena
    match sys.args[1] {
        "make" {
            try fs.MakePrivateDir(io, "top/closed")
            try fs.MakeDir(io, "top/plain")
            try fs.WriteAll(io, "top/closed/first", b"first")
        }
        "use" {
            try sys.Print("{t} ", (t: try fs.ReadText(a, io, "top/closed/first")))
            try fs.WriteAtomic(a, io, "top/closed/first", b"second")
            fs.MakeDir(io, "top/closed/sub") else e {
                match e {
                    fs.Exists { try fs.Remove(io, "top/closed/sub/file") }
                    _ { fail e }
                }
            }
            try fs.WriteAll(io, "top/closed/sub/file", b"x")
        }
        _ {}
    }
    for p in ["top/closed", "top/closed/first", "top/plain"] {
        try sys.Print("{r} ", (r: try Reach(io, p)))
    }
    try sys.Print("{o}", (o: try Owner(io, "top/closed")))
}
`

// fsPrivateMake builds the program in root, lets it make both directories in
// root's top and then gives every account all rights to top. It returns the
// program and a function that runs it.
func fsPrivateMake(t *testing.T, root string) (string, func(what string) string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(root, "main.mk"), []byte(fsPrivateProg), 0o644); err != nil {
		t.Fatal(err)
	}
	exe := filepath.Join(root, "private.exe")
	t.Setenv("MK_CACHE", filepath.Join(root, "cache"))
	if out, status := mkCmd(t, root, fs2Std(t, root), "build", "-o", exe, "main.mk"); status != 0 {
		if strings.Contains(out, "no usable LLVM") {
			t.Skipf("needs the LLVM toolchain: %s", out)
		}
		t.Fatalf("mk build: exit %d\n%s", status, out)
	}
	top := filepath.Join(root, "top")
	if err := os.Mkdir(top, 0o755); err != nil {
		t.Fatal(err)
	}
	run := func(what string) string {
		c := exec.Command(exe, what)
		c.Dir = root
		out, err := c.CombinedOutput()
		if err != nil {
			t.Fatalf("%s: %v\n%s", what, err, out)
		}
		return string(out)
	}
	run("make")
	if out, err := fsIcacls(top, "/grant", "*S-1-5-11:(OI)(CI)F"); err != nil {
		t.Fatalf("%v\n%s", err, out)
	}
	return exe, run
}

func fsIcacls(args ...string) (string, error) {
	out, err := exec.Command(filepath.Join(os.Getenv("SystemRoot"), "System32", "icacls.exe"), args...).CombinedOutput()
	return string(out), err
}

// fsSetList gives the directory name in top the access list sddl, through a
// file as icacls /save writes it: UTF-16, the name and the list.
func fsSetList(t *testing.T, top, name, sddl string) {
	t.Helper()
	var b []byte
	for _, u := range utf16.Encode([]rune(name + "\r\n" + sddl + "\r\n")) {
		b = append(b, byte(u), byte(u>>8))
	}
	list := filepath.Join(t.TempDir(), "list")
	if err := os.WriteFile(list, b, 0o644); err != nil {
		t.Fatal(err)
	}
	if out, err := fsIcacls(top, "/restore", list); err != nil {
		t.Fatalf("%v\n%s", err, out)
	}
}

func TestFs_PrivateLater(t *testing.T) {
	root := t.TempDir()
	exe, run := fsPrivateMake(t, root)
	const want = "movable movable others own"
	if got := run("look"); got != want {
		t.Errorf("after the grant: %q, want %q", got, want)
	}
	if got := runStandardUser(t, root, `"`+exe+`" use`); got != "first "+want {
		t.Errorf("without administrator rights: %q, want %q", got, "first "+want)
	}
	if got := run("use"); got != "second "+want {
		t.Errorf("the first program again: %q, want %q", got, "second "+want)
	}
}

func TestFs_PrivatePlanted(t *testing.T) {
	root := t.TempDir()
	exe, run := fsPrivateMake(t, root)
	me, err := user.Current()
	if err != nil {
		t.Fatal(err)
	}
	closed := filepath.Join(root, "top", "closed")
	if err := os.Rename(closed, closed+".away"); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(closed, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(closed, "first"), []byte("planted"), 0o644); err != nil {
		t.Fatal(err)
	}
	if out, err := fsIcacls(closed, "/inheritance:r", "/grant:r", "*"+me.Uid+":(OI)(CI)F", "*S-1-5-18:(OI)(CI)F", "*S-1-5-32-544:(OI)(CI)F"); err != nil {
		t.Fatalf("%v\n%s", err, out)
	}
	// By its rights alone it looks like the one it replaces.
	if got, want := run("look"), "movable movable others own"; got != want {
		t.Errorf("before it changes hands: %q, want %q", got, want)
	}
	// 300 entries that allow to see its times and nothing else: 10 KB.
	short := "D:P(A;OICI;FA;;;" + me.Uid + ")(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)"
	long := short
	for i := range 300 {
		long += fmt.Sprintf("(A;;0x120080;;;S-1-5-21-1-2-3-%d)", 1000+i)
	}
	top := filepath.Join(root, "top")
	fsSetList(t, top, "closed", long)
	if got, want := run("look"), "movable movable others own"; got != want {
		t.Errorf("a long list of its own: %q, want %q", got, want)
	}
	fsSetList(t, top, "closed", short)
	// S-1-5-19 is the account LOCAL SERVICE.
	if out, err := fsIcacls(closed, "/setowner", "*S-1-5-19"); err != nil {
		t.Skipf("only an administrator can give a directory to another account: %v\n%s", err, out)
	}
	if got, want := run("look"), "others movable others another"; got != want {
		t.Errorf("a planted directory: %q, want %q", got, want)
	}
	fsSetList(t, top, "closed", long)
	if got, want := run("look"), "others movable others another"; got != want {
		t.Errorf("a planted directory with a long list: %q, want %q", got, want)
	}
	// All that the user needs to work in it, but not READ_CONTROL.
	fsSetList(t, top, "closed", "D:P(A;OICI;0x1101bf;;;"+me.Uid+")(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)")
	got := strings.Fields(runStandardUser(t, root, `"`+exe+`" look`))
	if len(got) != 4 || got[0] != "unknown" || got[3] != "unknown" {
		t.Errorf("a planted directory that hides its rights: %q, want unknown first and last", got)
	}
}
