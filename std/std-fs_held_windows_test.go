// Why: a program that asks who reaches a path and then uses the path may use
// another directory than the one it asked about. A held directory is worth its
// name only if somebody who tries to exchange it all the time never gets the
// program to read or write in the wrong place.
// What: TestFs_HeldSwapped, a directory that is opened while its name, or that
// of the one above it, changes between a private directory and a junction to a
// planted one, TestFs_HeldFresh, a new private directory that somebody renames
// as soon as they can, and TestFs_HeldEntry, what somebody left in a directory.
// The first two also run against a std that shares the directory for deleting,
// where the same attack must succeed.
// How: the attacker is a thread of the test. The planted directory gives the
// user all rights and belongs to another account. An oplock on the planted file
// stops whoever opens it until the attacker lets go, which it does only after
// everything is back in place, so that a second look at the path shows nothing.

package std

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

const fsHeldProg = `import std.fs

// Trusted: the held directory is this user's and nobody else gets in.
Trusted(d: &fs.HeldDir, io: Io): fs.Error!bool {
    is_own := match try d.Owner(io) {
        .Own { true }
        _ { false }
    }
    is_closed := match try d.Reach(io) {
        .Private | .Movable { true }
        _ { false }
    }
    return is_own && is_closed
}

// Look opens the directory, and when it can be trusted, reads the file inside.
Look(a: &Arena, io: Io, p: str): fs.Error|OutOfMemory!str from a {
    d := try fs.HeldDir.Open(io, p)
    defer d.Close()
    at := try d.Path(a, io)
    if !try Trusted(&d, io) {
        return "refused"
    }
    return try fs.ReadText(a, io, try a.Fmt("{at}/project", (at)))
}

Make(a: &Arena, io: Io, p: str): fs.Error|OutOfMemory!void {
    d := try fs.HeldDir.MakePrivate(io, p)
    defer d.Close()
    at := try d.Path(a, io)
    Assert(try Trusted(&d, io))
    try fs.WriteAll(io, try a.Fmt("{at}/project", (at)), b"mine")
}

export Main(sys: &System): fs.Error|OutOfMemory|WriteError!void {
    io := sys.io
    p := sys.args[2]
    rounds := Cast[int](sys.args[3].ParseInt() else { 0 })
    if sys.args[1] == "entry" {
        d := try fs.HeldDir.Open(io, p)
        defer d.Close()
        for name in sys.args[3..] {
            e := try d.Entry(io, name)
            is_link := e.kind == fs.Kind.Link
            is_own := match e.owner {
                .Own { true }
                _ { false }
            }
            is_open := match e.reach {
                .Others { true }
                _ { false }
            }
            try sys.Print("{is_link} {is_own} {is_open} {n},", (is_link, is_own, is_open, n: e.names))
        }
        return
    }
    var [taken, stolen, refused, lost] := [0, 0, 0, 0]
    for i in 0..rounds {
        var arena := try Arena.New(&sys.heap)
        defer arena.Free()
        a := &arena
        if sys.args[1] == "make" {
            Make(a, io, try a.Fmt("{p}{i}", (p, i))) else {
                lost += 1
                continue
            }
            taken += 1
            continue
        }
        text := Look(a, io, p) else { "lost" }
        match text {
            "genuine" { taken += 1 }
            "planted" { stolen += 1 }
            "refused" { refused += 1 }
            _ { lost += 1 }
        }
    }
    try sys.Print("{taken} {stolen} {refused} {lost}", (taken, stolen, refused, lost))
}
`

// fsHeldBuild builds the program in root with HoldShare as it is, or with
// FILE_SHARE_DELETE in it.
func fsHeldBuild(t *testing.T, root string, shared bool) string {
	t.Helper()
	fix := map[string]string{}
	name := "held.exe"
	if shared {
		const file, whole, broken = "sys/windows/private.mk", "const HoldShare: u32 = 3\n", "const HoldShare: u32 = 7\n"
		b, err := os.ReadFile(filepath.FromSlash(file))
		if err != nil {
			t.Fatal(err)
		}
		src := strings.ReplaceAll(string(b), "\r\n", "\n")
		if strings.Count(src, whole) != 1 {
			t.Fatalf("%s has no %q", file, whole)
		}
		fix[file] = strings.Replace(src, whole, broken, 1)
		name = "shared.exe"
	}
	dir := filepath.Join(root, strings.TrimSuffix(name, ".exe"))
	if err := os.Mkdir(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "main.mk"), []byte(fsHeldProg), 0o644); err != nil {
		t.Fatal(err)
	}
	exe := filepath.Join(dir, name)
	t.Setenv("MK_CACHE", filepath.Join(root, "cache"))
	if out, status := mkCmd(t, dir, copyStd(t, dir, fix), "build", "-o", exe, "main.mk"); status != 0 {
		if strings.Contains(out, "no usable LLVM") {
			t.Skipf("needs the LLVM toolchain: %s", out)
		}
		t.Fatalf("mk build: exit %d\n%s", status, out)
	}
	return exe
}

// fsHeldPlant makes the directory evil/proj in shared, which every account may
// change, with a planted file inside. It gives the same rights as a private
// directory, and LOCAL SERVICE owns it. It also makes the private one, top/proj.
func fsHeldPlant(t *testing.T, root string) string {
	t.Helper()
	me, err := user.Current()
	if err != nil {
		t.Fatal(err)
	}
	shared := filepath.Join(root, "anyone")
	for _, d := range []struct{ dir, text string }{{"top", "genuine"}, {"evil", "planted"}} {
		proj := filepath.Join(shared, d.dir, "proj")
		if err := os.MkdirAll(proj, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(proj, "project"), []byte(d.text), 0o644); err != nil {
			t.Fatal(err)
		}
		if out, err := fsIcacls(proj, "/inheritance:r", "/grant:r", "*"+me.Uid+":(OI)(CI)F", "*S-1-5-18:(OI)(CI)F", "*S-1-5-32-544:(OI)(CI)F"); err != nil {
			t.Fatalf("%v\n%s", err, out)
		}
	}
	if out, err := fsIcacls(shared, "/grant", "*S-1-5-11:(OI)(CI)M"); err != nil {
		t.Fatalf("%v\n%s", err, out)
	}
	if out, err := fsIcacls(filepath.Join(shared, "evil"), "/setowner", "*S-1-5-19", "/T"); err != nil {
		t.Skipf("only an administrator can give a directory to another account: %v\n%s", err, out)
	}
	return shared
}

// fsHeldRun runs the program and returns its four counts.
func fsHeldRun(t *testing.T, exe string, args ...string) (taken, stolen, refused, lost int) {
	t.Helper()
	out, err := exec.Command(exe, args...).CombinedOutput()
	if err != nil {
		t.Fatalf("%v: %v\n%s", args, err, out)
	}
	if _, err := fmt.Sscan(string(out), &taken, &stolen, &refused, &lost); err != nil {
		t.Fatalf("%q: %v", out, err)
	}
	return
}

// fsTrap is a file opened with a filter oplock. Its handle is signalled when
// somebody else opens the file, and that open goes on when the handle closes.
type fsTrap struct {
	h syscall.Handle
	o *syscall.Overlapped
}

// fsSetTrap is nil while somebody has the file open.
func fsSetTrap(file string) *fsTrap {
	p, err := syscall.UTF16PtrFromString(file)
	if err != nil {
		return nil
	}
	const shareAll, requestFilterOplock = 7, 0x90008
	h, err := syscall.CreateFile(p, syscall.GENERIC_READ, shareAll, nil, syscall.OPEN_EXISTING, syscall.FILE_FLAG_OVERLAPPED, 0)
	if err != nil {
		return nil
	}
	x := &fsTrap{h: h, o: new(syscall.Overlapped)}
	var got uint32
	if err := syscall.DeviceIoControl(h, requestFilterOplock, nil, 0, nil, 0, &got, x.o); err != syscall.ERROR_IO_PENDING {
		syscall.CloseHandle(h)
		return nil
	}
	return x
}

// fsAttack is one attacker: what it did, and the errors that Windows gave it
// for renames.
type fsAttack struct {
	stop    atomic.Bool
	done    chan struct{}
	swaps   int
	caught  int
	refused map[error]int
	err     error
	// traps keeps what the system writes to until the handles are closed.
	traps []*fsTrap
}

func fsStartAttack(run func(a *fsAttack)) *fsAttack {
	a := &fsAttack{done: make(chan struct{}), refused: map[error]int{}}
	go func() {
		// An oplock ends with the thread that asked for it.
		runtime.LockOSThread()
		defer close(a.done)
		run(a)
	}()
	return a
}

func (a *fsAttack) end() {
	a.stop.Store(true)
	<-a.done
}

// move renames from to to as soon as it can. With give it gives up when the
// attack is over.
func (a *fsAttack) move(from, to string, give bool) bool {
	for start := time.Now(); ; {
		err := os.Rename(from, to)
		if err == nil {
			return true
		}
		if give && a.stop.Load() {
			return false
		}
		var no syscall.Errno
		if errors.As(err, &no) {
			a.refused[no]++
		}
		if time.Since(start) > time.Minute {
			a.err = err
			return false
		}
	}
}

// swap changes what is at path between the genuine directory and the junction
// side, and lets nobody read trapped before the genuine one is back.
func (a *fsAttack) swap(path, side, away, trapped string) {
	var trap *fsTrap
	defer func() {
		if trap != nil {
			syscall.CloseHandle(trap.h)
		}
	}()
	for !a.stop.Load() {
		if trap == nil {
			if trap = fsSetTrap(trapped); trap != nil {
				a.traps = append(a.traps, trap)
			}
		}
		if !a.move(path, away, true) || !a.move(side, path, false) {
			return
		}
		caught := false
		if trap != nil {
			e, _ := syscall.WaitForSingleObject(trap.h, 1)
			caught = e == syscall.WAIT_OBJECT_0
		}
		if !a.move(path, side, false) || !a.move(away, path, false) {
			return
		}
		if caught {
			syscall.CloseHandle(trap.h)
			trap = nil
			a.caught++
		}
		a.swaps++
	}
}

func TestFs_HeldSwapped(t *testing.T) {
	root := t.TempDir()
	shared := fsHeldPlant(t, root)
	whole, broken := fsHeldBuild(t, root, false), fsHeldBuild(t, root, true)
	proj := filepath.Join(shared, "top", "proj")
	evil := filepath.Join(shared, "evil", "proj")
	if taken, _, _, _ := fsHeldRun(t, whole, "look", proj, "3"); taken != 3 {
		t.Fatalf("the genuine directory was taken %d times of 3", taken)
	}
	if _, _, refused, _ := fsHeldRun(t, whole, "look", evil, "3"); refused != 3 {
		t.Fatalf("the planted directory was refused %d times of 3", refused)
	}
	wins := 0
	for _, c := range []struct {
		what, path, target string
		want               syscall.Errno
	}{
		{"itself", proj, evil, 32},                           // ERROR_SHARING_VIOLATION
		{"above", filepath.Dir(proj), filepath.Dir(evil), 5}, // ERROR_ACCESS_DENIED
	} {
		side := filepath.Join(shared, "side-"+c.what)
		if err := rt8MakeJunction(side, c.target, c.target); err != nil {
			t.Fatal(err)
		}
		// NTFS renames no directory above an open one, however that is shared, so
		// the broken std can lose only where the directory itself is exchanged.
		runs := []string{whole}
		if c.path == proj {
			runs = append(runs, broken, broken, broken, broken)
		}
		for _, exe := range runs {
			if exe == broken && wins > 0 {
				break
			}
			a := fsStartAttack(func(a *fsAttack) {
				a.swap(c.path, side, filepath.Join(shared, "away-"+c.what), filepath.Join(evil, "project"))
			})
			taken, stolen, refused, lost := fsHeldRun(t, exe, "look", proj, "1500")
			a.end()
			t.Logf("%s, %s: taken %d, stolen %d, refused %d, lost %d; %d swaps, %d opens caught, renames refused %v",
				c.what, filepath.Base(exe), taken, stolen, refused, lost, a.swaps, a.caught, a.refused)
			if a.err != nil {
				t.Fatalf("%s: the attack ended early: %v", c.what, a.err)
			}
			if taken == 0 || refused == 0 || a.swaps == 0 {
				t.Errorf("%s, %s: the program and the attacker did not meet", c.what, filepath.Base(exe))
			}
			if exe == whole && (stolen != 0 || a.refused[c.want] == 0) {
				t.Errorf("%s: the planted file was read %d times, renames refused %v, want none and some with %d", c.what, stolen, a.refused, c.want)
			}
			if exe == broken {
				wins += stolen
			}
		}
	}
	if wins == 0 {
		t.Errorf("with the directory shared for deleting the attack must succeed")
	}
}

// TestFs_HeldEntry: in a directory that was not private before, another account
// left a link to a directory of the user, a second name for a file of the user
// and a file of its own.
func TestFs_HeldEntry(t *testing.T) {
	root := t.TempDir()
	proj := filepath.Join(fsHeldPlant(t, root), "top", "proj")
	link, file, target := filepath.Join(proj, "link"), filepath.Join(proj, "file"), filepath.Join(root, "target")
	if err := os.Mkdir(target, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := rt8MakeJunction(link, target, target); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(file, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	for _, p := range []string{link, file} {
		if out, err := fsIcacls(p, "/setowner", "*S-1-5-19", "/L"); err != nil {
			t.Fatalf("%v\n%s", err, out)
		}
	}
	if err := os.WriteFile(filepath.Join(proj, "other"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(filepath.Join(proj, "other"), filepath.Join(proj, "second")); err != nil {
		t.Fatal(err)
	}
	out, err := exec.Command(fsHeldBuild(t, root, false), "entry", proj, "project", "link", "file", "second").CombinedOutput()
	if want := "false true false 1,true false true 1,false false true 1,false true false 2,"; err != nil || string(out) != want {
		t.Errorf("%v: %q, want %q", err, out, want)
	}
}

func TestFs_HeldFresh(t *testing.T) {
	root := t.TempDir()
	shared := fsHeldPlant(t, root)
	evil := filepath.Join(shared, "evil", "proj")
	const rounds = 300
	for _, exe := range []string{fsHeldBuild(t, root, false), fsHeldBuild(t, root, true)} {
		what := strings.TrimSuffix(filepath.Base(exe), ".exe")
		in := filepath.Join(shared, what)
		if err := os.Mkdir(in, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Remove(filepath.Join(evil, "project")); err != nil {
			t.Fatal(err)
		}
		name := func(kind string, i int) string { return filepath.Join(in, fmt.Sprint(kind, i)) }
		for i := range rounds {
			if err := rt8MakeJunction(name("side", i), evil, evil); err != nil {
				t.Fatal(err)
			}
		}
		a := fsStartAttack(func(a *fsAttack) {
			for i := range rounds {
				if !a.move(name("new", i), name("gone", i), true) || !a.move(name("side", i), name("new", i), false) {
					return
				}
				a.swaps++
			}
		})
		taken, _, _, lost := fsHeldRun(t, exe, "make", filepath.Join(in, "new"), fmt.Sprint(rounds))
		a.end()
		_, err := os.Stat(filepath.Join(evil, "project"))
		t.Logf("%s: made %d, lost %d, moved %d, renames refused %v, written to the planted directory %v", what, taken, lost, a.swaps, a.refused, err == nil)
		if a.err != nil || a.swaps == 0 {
			t.Fatalf("%s: the attack ended early: %v", what, a.err)
		}
		if what == "held" && (err == nil || taken != rounds) {
			t.Errorf("%d of %d private directories were made and used, written to the planted one %v", taken, rounds, err == nil)
		}
		if what == "shared" && err != nil {
			t.Errorf("with the directory shared for deleting the attack must succeed")
		}
		if err != nil {
			if err := os.WriteFile(filepath.Join(evil, "project"), []byte("planted"), 0o644); err != nil {
				t.Fatal(err)
			}
		}
	}
}
