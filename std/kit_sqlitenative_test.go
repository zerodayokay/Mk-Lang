// Why: the native file layer promises locks between processes and a database
// that survives a process ending at any point. A test inside one process can
// show neither.
//
// What: TestSqliteNative (locks between processes, a process ended at each file
// operation of a commit, refused operations, the flush order that the
// documentation gives, backups beside a writer, cut short and refused),
// TestSqliteNative_Link (imports, a missing function, a vendored build),
// TestSqliteNative_Blocks and _BlocksLinux (the test blocks of both kits),
// TestSqliteNative_Linux and TestSqliteNative_BuildLinux.
//
// How: tests/programs/sqlite_native is built once and run many times, four at a time.
// Python's sqlite3 module, where the machine has it, recovers a second copy of
// each database, so SQLite does not judge itself. Ending a process does not test
// power loss: the system still holds every write.

package std

import (
	"bufio"
	"debug/pe"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

// buildFaults builds tests/programs/sqlite_native and returns the executable's path.
func buildFaults(t *testing.T, flags ...string) string {
	t.Helper()
	repo, err := filepath.Abs("..")
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	exe := filepath.Join(dir, "faults.exe")
	env := []string{"MK_KITS=" + filepath.Join(repo, "kits"), "MK_CACHE=" + sharedSqliteCache(t)}
	args := append([]string{"build", "--offline", "-o", exe}, flags...)
	log, code := mkCmdEnv(t, dir, filepath.Join(repo, "std"), env, append(args, filepath.Join(repo, "tests", "programs", "sqlite_native"))...)
	if code != 0 {
		t.Fatalf("mk build %v: exit %d\n%s", flags, code, log)
	}
	return exe
}

// fields runs exe, which must succeed, and returns the words it printed.
func fields(t *testing.T, exe string, args ...string) []string {
	t.Helper()
	r := runNative(t, exe, "", args...)
	if r.code != 0 {
		t.Fatalf("%v: exit %d\n%s%s", args, r.code, r.stdout, r.stderr)
	}
	return strings.Fields(r.stdout)
}

func number(t *testing.T, s string) int {
	t.Helper()
	n, err := strconv.Atoi(s)
	if err != nil {
		t.Fatal(err)
	}
	return n
}

// each runs f for 1 to n, four at a time.
func each(n int, f func(i int)) {
	var wg sync.WaitGroup
	next := make(chan int)
	for range min(4, n) {
		wg.Go(func() {
			for i := range next {
				f(i)
			}
		})
	}
	for i := 1; i <= n; i++ {
		next <- i
	}
	close(next)
	wg.Wait()
}

// copyDatabase copies the database at from, with its journal or write-ahead log,
// to the same name in a new directory.
func copyDatabase(t *testing.T, from, dir string) string {
	t.Helper()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Error(err)
	}
	to := filepath.Join(dir, "a.db")
	for _, tail := range []string{"", "-journal", "-wal"} {
		b, err := os.ReadFile(from + tail)
		if os.IsNotExist(err) && tail != "" {
			continue
		}
		if err == nil {
			err = os.WriteFile(to+tail, b, 0o644)
		}
		if err != nil {
			t.Error(err)
		}
	}
	return to
}

const pythonLook = `import sqlite3, sys
for path in sys.stdin.read().splitlines():
    c = sqlite3.connect(path)
    lo, hi, n = c.execute("select min(val), max(val), count(*) from t").fetchone()
    ok = [r[0] for r in c.execute("pragma integrity_check")] == ["ok"]
    print(lo if ok and lo == hi and n == 60 else -1)
    c.close()
`

// python returns the interpreter, or "" when the machine has none with SQLite.
var python = sync.OnceValue(func() string {
	p, err := exec.LookPath("python")
	if err != nil {
		return ""
	}
	if out, err := exec.Command(p, "-I", "-c", "import sqlite3; print(sqlite3.sqlite_version)").Output(); err != nil || len(out) == 0 {
		return ""
	}
	return p
})

// values opens each database, which recovers it, and returns the value its rows
// share. A damaged database or rows that differ give -1. With an interpreter,
// Python's SQLite recovers second copies and must agree.
func values(t *testing.T, exe string, paths []string) []int {
	t.Helper()
	var second []string
	if python() == "" {
		t.Log("no Python with sqlite3: only the kit's own SQLite checks these databases")
	} else {
		for _, p := range paths {
			second = append(second, copyDatabase(t, p, filepath.Dir(p)+"-python"))
		}
	}
	var out []int
	for part := range slices.Chunk(paths, 50) {
		for _, w := range fields(t, exe, append([]string{"check"}, part...)...) {
			out = append(out, number(t, w))
		}
	}
	if second != nil {
		r := runNative(t, python(), strings.Join(second, "\n"), "-I", "-c", pythonLook)
		got := strings.Fields(r.stdout)
		if r.code != 0 || len(got) != len(out) {
			t.Fatalf("python: exit %d\n%s%s", r.code, r.stdout, r.stderr)
		}
		for i, w := range got {
			if number(t, w) != out[i] {
				t.Errorf("%s: the kit reads %d and Python %s", paths[i], out[i], w)
			}
		}
		t.Logf("Python's SQLite agrees on %d databases", len(got))
	}
	return out
}

func TestSqliteNative(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("builds and runs a Windows program; TestSqliteNative_Linux covers Linux")
	}
	exe := buildFaults(t)
	for _, c := range []struct {
		name string
		run  func(*testing.T, string)
	}{
		{"Locks", nativeLocks},
		{"Ended", nativeEnded},
		{"Refused", nativeRefused},
		{"FlushOrder", nativeFlushOrder},
		{"WriterEnds", nativeWriterEnds},
		{"BackupBesideWriter", nativeBackupBesideWriter},
		{"BackupEnded", nativeBackupEnded},
		{"BackupRefused", nativeBackupRefused},
	} {
		t.Run(c.name, func(t *testing.T) { c.run(t, exe) })
	}
}

// started is a process whose first line has been read.
type started struct {
	cmd *exec.Cmd
	in  io.WriteCloser
}

func start(t *testing.T, exe string, args ...string) started {
	t.Helper()
	cmd := exec.Command(exe, args...)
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
	t.Cleanup(func() { _ = cmd.Process.Kill() })
	line := make(chan string, 1)
	go func() {
		s, _ := bufio.NewReader(out).ReadString('\n')
		line <- strings.TrimSpace(s)
	}()
	select {
	case s := <-line:
		if s != "held" {
			t.Fatalf("%v printed %q, not held", args, s)
		}
	case <-time.After(runTimeout):
		t.Fatalf("%v: no answer after %s", args, runTimeout)
	}
	return started{cmd, in}
}

func (s started) finish(t *testing.T) {
	t.Helper()
	if _, err := io.WriteString(s.in, "\n"); err != nil {
		t.Fatal(err)
	}
	_ = s.in.Close()
	if err := s.cmd.Wait(); err != nil {
		t.Fatal(err)
	}
}

const pythonHold = `import sqlite3, sys
c = sqlite3.connect(sys.argv[1], isolation_level=None)
c.execute("begin immediate")
c.execute("update t set val = val + 1")
print("held", flush=True)
sys.stdin.readline()
c.execute("commit")
`

// nativeLocks has a second process ask for the write lock that a first one
// holds: this program, then another SQLite.
func nativeLocks(t *testing.T, exe string) {
	for _, mode := range []string{"DELETE", "WAL"} {
		db := filepath.Join(t.TempDir(), "a.db")
		fields(t, exe, "make", db, mode)
		want := 0
		holders := [][]string{{exe, "hold", db}}
		if python() != "" {
			holders = append(holders, []string{python(), "-I", "-c", pythonHold, db})
		}
		for _, h := range holders {
			s := start(t, h[0], h[1:]...)
			if got := fields(t, exe, "try", db); got[0] != "busy" {
				t.Errorf("%s: a second process got the lock that %s holds: %v", mode, filepath.Base(h[0]), got)
			}
			s.finish(t)
			want++
			if got := fields(t, exe, "try", db); got[0] != "free" {
				t.Errorf("%s: the lock stays after %s: %v", mode, filepath.Base(h[0]), got)
			}
		}
		if got := values(t, exe, []string{db}); got[0] != want {
			t.Errorf("%s: %d commits, value %d", mode, want, got[0])
		}
	}
}

// What faults.c does at the operation whose turn it is.
const (
	faultEnd      = "1"
	faultEndWrite = "2"
	faultNever    = "1000000"
)

// nativeEnded ends a process at each file operation of a commit, before it and,
// for a write, halfway through it. The database must then hold all of the
// transaction or none, and from the operation that commits it on, all.
func nativeEnded(t *testing.T, exe string) {
	for _, mode := range []string{"DELETE", "TRUNCATE", "WAL"} {
		t.Run(mode, func(t *testing.T) {
			dir := t.TempDir()
			base := filepath.Join(dir, "base", "a.db")
			if err := os.Mkdir(filepath.Dir(base), 0o755); err != nil {
				t.Fatal(err)
			}
			fields(t, exe, "make", base, mode)
			whole := copyDatabase(t, base, filepath.Join(dir, "whole"))
			ops := fields(t, exe, "commit", whole, mode, "FULL", faultEnd, faultNever)
			n := number(t, ops[0])
			ops = ops[1:]
			if n < 20 || len(ops) != n {
				t.Fatalf("%d operations, %d in the trace", n, len(ops))
			}
			type cut struct {
				action string
				turn   int
			}
			var cuts []cut
			for i := 1; i <= n; i++ {
				cuts = append(cuts, cut{faultEnd, i})
			}
			writes := 0
			for _, op := range fields(t, exe, "commit", whole, mode, "FULL", faultEndWrite, faultNever)[1:] {
				writes++
				if op[0] == 'W' {
					cuts = append(cuts, cut{faultEndWrite, writes})
				}
			}
			paths := make([]string, len(cuts))
			each(len(cuts), func(i int) {
				c := cuts[i-1]
				p := copyDatabase(t, base, filepath.Join(dir, fmt.Sprint(c.action, "-", c.turn)))
				paths[i-1] = p
				r := runNative(t, exe, "", "commit", p, mode, "FULL", c.action, strconv.Itoa(c.turn))
				if r.code == 0 || r.stdout != "" {
					t.Errorf("%v: exit %d, printed %q", c, r.code, r.stdout)
				}
			})
			if t.Failed() {
				return
			}
			got := values(t, exe, paths)
			for i, v := range got {
				if v != 0 && v != 1 {
					t.Errorf("%v at %s: value %d", cuts[i], ops[min(cuts[i].turn, n)-1], v)
				}
			}
			before := got[:n]
			if !slices.IsSorted(before) || before[0] != 0 || before[n-1] != 1 {
				t.Errorf("the transaction does not appear once: %v", before)
			}
			t.Logf("%d operations, %d runs, committed at number %d (%s)", n, len(cuts), slices.Index(before, 1), ops[max(slices.Index(before, 1), 1)-1])
		})
	}
}

// checkRefused judges what the program's refuse and refusetwo print: for a full
// disk and for one failed operation, how many commits failed, how many of those
// the Tx called Unknown, and how many of those had changed something (refuse) or
// one database of two (refusetwo). The program itself compares the Tx with the
// rows.
func checkRefused(t *testing.T, command, mode string, got []string) {
	t.Helper()
	if len(got) != 6 {
		t.Fatalf("%s %s: %v", command, mode, got)
	}
	var n [6]int
	for i, w := range got {
		n[i] = number(t, w)
	}
	t.Logf("%s %s: full disk %d failed, %d unknown, %d of those changed; one operation %d, %d, %d", command, mode, n[0], n[1], n[2], n[3], n[4], n[5])
	ok := n[0] >= 20 && n[3] >= 20 && n[4] > 0
	switch {
	case command == "refuse":
		ok = ok && n[1] == 0
	case mode == "WAL":
		// Each log is committed by itself.
		ok = ok && n[1] > 0 && n[2] > 0 && n[5] > 0
	default:
		// A super-journal binds the two.
		ok = ok && n[1] > 0 && n[2] == 0 && n[5] == 0
	}
	if !ok {
		t.Errorf("%s %s: %v", command, mode, got)
	}
}

// checkBare judges what refusebare prints for a mode without a journal on the
// disk: whether the Tx called the end Unknown, and the value the rows share. The
// value is -1, or the full disk did not cut the commit and nothing was tested.
func checkBare(t *testing.T, mode string, got []string) {
	t.Helper()
	if !slices.Equal(got, []string{"true", "-1"}) {
		t.Errorf("a full disk with journal_mode %s: unknown and value %v", mode, got)
	}
}

// nativeRefused refuses each write as a full disk does, and each file operation
// alone. The program checks the database itself after each.
func nativeRefused(t *testing.T, exe string) {
	for _, mode := range []string{"DELETE", "TRUNCATE", "PERSIST", "WAL"} {
		t.Run(mode, func(t *testing.T) {
			t.Parallel()
			db, other := filepath.Join(t.TempDir(), "a.db"), filepath.Join(t.TempDir(), "b.db")
			fields(t, exe, "make", db, mode)
			fields(t, exe, "make", other, mode)
			checkRefused(t, "refuse", mode, fields(t, exe, "refuse", db, mode))
			checkRefused(t, "refusetwo", mode, fields(t, exe, "refusetwo", db, other, mode))
			values(t, exe, []string{db, other})
		})
	}
	for _, mode := range []string{"MEMORY", "OFF"} {
		db := filepath.Join(t.TempDir(), "a.db")
		fields(t, exe, "make", db, "DELETE")
		checkBare(t, mode, fields(t, exe, "refusebare", db, mode))
	}
}

// flushOrder is the end of a commit in a journal mode at a flush level: C opens
// or creates, W writes, F flushes, T truncates and D deletes the database d, its
// journal j, its write-ahead log w or the directory they are in, p.
type flushOrder struct{ mode, sync, end string }

// windowsFlushes and linuxFlushes pin what doc/std/sqlite.md says about flushes.
var windowsFlushes = []flushOrder{
	{"DELETE", "NORMAL", "Wj Fj( Wd)+ Fd Dj"},
	{"DELETE", "FULL", "Fj Wj Fj( Wd)+ Fd Dj"},
	{"DELETE", "EXTRA", "Fj Wj Fj( Wd)+ Fd Dj"},
	{"TRUNCATE", "NORMAL", "Wj Fj( Wd)+ Fd Tj"},
	{"TRUNCATE", "FULL", "Fj Wj Fj( Wd)+ Fd Tj Fj"},
	{"TRUNCATE", "EXTRA", "Fj Wj Fj( Wd)+ Fd Tj Fj"},
	{"PERSIST", "NORMAL", "Wj Fj( Wd)+ Fd Wj Fj"},
	{"PERSIST", "FULL", "Fj Wj Fj( Wd)+ Fd Wj Fj"},
	{"WAL", "NORMAL", "Ww Ww"},
	{"WAL", "FULL", "Ww Ww Fw"},
	{"WAL", "EXTRA", "Ww Ww Fw"},
}

var linuxFlushes = []flushOrder{
	{"DELETE", "NORMAL", "Wj Fj Cp Fp( Wd)+ Fd Dj"},
	{"DELETE", "FULL", "Wj Fj Cp Fp Wj Fj( Wd)+ Fd Dj"},
	{"DELETE", "EXTRA", "Wj Fj Cp Fp Wj Fj( Wd)+ Fd Dj Cp Fp"},
	{"TRUNCATE", "NORMAL", "Wj Fj Cp Fp( Wd)+ Fd Tj"},
	{"TRUNCATE", "FULL", "Wj Fj Cp Fp Wj Fj( Wd)+ Fd Tj Fj"},
	{"TRUNCATE", "EXTRA", "Wj Fj Cp Fp Wj Fj( Wd)+ Fd Tj Fj"},
	{"WAL", "NORMAL", "Fw Cp Fp( Ww)+"},
	{"WAL", "FULL", "Fw Cp Fp( Ww)+ Fw"},
	{"WAL", "EXTRA", "Fw Cp Fp( Ww)+ Fw"},
}

func (o flushOrder) check(t *testing.T, trace []string) {
	t.Helper()
	got := strings.Join(trace, " ")
	if !regexp.MustCompile(o.end + "$").MatchString(got) {
		t.Errorf("%s %s ends in %s, want %s", o.mode, o.sync, got[max(0, len(got)-40):], o.end)
	}
}

func nativeFlushOrder(t *testing.T, exe string) {
	for _, o := range windowsFlushes {
		db := filepath.Join(t.TempDir(), "a.db")
		fields(t, exe, "make", db, o.mode)
		o.check(t, fields(t, exe, "commit", db, o.mode, o.sync, "0", "0")[1:])
	}
}

// startWriter starts a process that keeps changing the database, for limit at
// the most. It also ends when in is closed. If this process is stopped before it
// can clean up, the system closes in, so no writer goes on alone.
func startWriter(t *testing.T, exe, db string, limit time.Duration) (writer *exec.Cmd, in io.Closer) {
	t.Helper()
	writer = exec.Command(exe, "write", db, strconv.Itoa(int(limit.Seconds())))
	in, err := writer.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := writer.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = writer.Process.Kill() })
	return writer, in
}

// nativeWriterEnds shows both ways in which a writer ends by itself.
func nativeWriterEnds(t *testing.T, exe string) {
	for _, c := range []struct {
		name  string
		limit time.Duration
		close bool
	}{{"input", 10 * runTimeout, true}, {"limit", time.Second, false}} {
		db := filepath.Join(t.TempDir(), "a.db")
		fields(t, exe, "make", db, "DELETE")
		writer, in := startWriter(t, exe, db, c.limit)
		if c.close {
			_ = in.Close()
		}
		late := time.AfterFunc(runTimeout, func() { _ = writer.Process.Kill() })
		if err := writer.Wait(); err != nil {
			t.Errorf("%s: the writer did not end by itself: %v", c.name, err)
		}
		late.Stop()
	}
}

// nativeBackupBesideWriter copies a database that another process keeps
// changing.
func nativeBackupBesideWriter(t *testing.T, exe string) {
	const copies = 20
	for _, mode := range []string{"DELETE", "WAL"} {
		dir := t.TempDir()
		db := filepath.Join(dir, "a.db")
		fields(t, exe, "make", db, mode)
		writer, _ := startWriter(t, exe, db, runTimeout)
		fields(t, exe, "copy", db, filepath.Join(dir, "copy"), strconv.Itoa(copies))
		_ = writer.Process.Kill()
		_ = writer.Wait()
		var paths []string
		for i := range copies {
			// Each in a directory of its own, for the second copy.
			d := filepath.Join(dir, strconv.Itoa(i))
			if err := os.Mkdir(d, 0o755); err != nil {
				t.Fatal(err)
			}
			p := filepath.Join(d, "a.db")
			if err := os.Rename(filepath.Join(dir, fmt.Sprint("copy", i)), p); err != nil {
				t.Fatal(err)
			}
			paths = append(paths, p)
		}
		got := values(t, exe, paths)
		if got[0] < 0 || !slices.IsSorted(got) || got[0] == got[copies-1] {
			t.Errorf("%s: copies of a growing value: %v", mode, got)
		}
		t.Logf("%s: %v", mode, got)
	}
}

// nativeBackupEnded ends a process at each file operation of a backup. No file
// may be at the backup's name, and the source must be whole.
func nativeBackupEnded(t *testing.T, exe string) {
	dir := t.TempDir()
	db := filepath.Join(dir, "a.db")
	fields(t, exe, "make", db, "DELETE")
	n := number(t, fields(t, exe, "copycut", db, filepath.Join(dir, "whole.db"), faultNever)[0])
	if n < 20 {
		t.Fatalf("%d operations", n)
	}
	left := make([]int, n)
	each(n, func(i int) {
		d := filepath.Join(dir, strconv.Itoa(i))
		if err := os.Mkdir(d, 0o755); err != nil {
			t.Error(err)
		}
		r := runNative(t, exe, "", "copycut", db, filepath.Join(d, "copy.db"), strconv.Itoa(i))
		if r.code == 0 {
			t.Errorf("operation %d did not end the process", i)
		}
		files, err := os.ReadDir(d)
		if err != nil {
			t.Error(err)
		}
		left[i-1] = len(files)
		for _, f := range files {
			if !strings.HasPrefix(f.Name(), ".tmp-") {
				t.Errorf("operation %d left %s", i, f.Name())
			}
		}
	})
	if slices.Max(left) != 1 {
		t.Errorf("files left: %v", left)
	}
	if got := values(t, exe, []string{db}); got[0] != 0 {
		t.Errorf("the source reads %d", got[0])
	}
}

func nativeBackupRefused(t *testing.T, exe string) {
	for _, mode := range []string{"DELETE", "WAL"} {
		dir := t.TempDir()
		db, to := filepath.Join(dir, "a.db"), filepath.Join(dir, "to")
		fields(t, exe, "make", db, mode)
		if err := os.Mkdir(to, 0o755); err != nil {
			t.Fatal(err)
		}
		got := fields(t, exe, "copyrefuse", db, to)
		if len(got) != 2 || number(t, got[0]) < 10 || number(t, got[1]) < 10 {
			t.Errorf("%s: refused %v", mode, got)
		}
		t.Logf("%s: %s backups refused by a full disk, %s by a failed operation", mode, got[0], got[1])
	}
}

const nativeClient = `import sqlite
import sqlitenative
%s
export Main(sys: &System): sqlite.Error|WriteError!void {
    %sdb := try sqlitenative.Open(sys.arena, sys.io, "n.db")
    defer db.Close()
    try db.Exec(sys.io, "CREATE TABLE t(x); INSERT INTO t VALUES (7)")
    var q := try db.Prepare(sys.arena, sys.io, "SELECT x FROM t")
    defer q.Close()
    _ = try q.Step(sys.io)
    try sys.Print("{n}\n", (n: q.Int(0)))
}
`

const nativeManifest = `const Package = pkg.Package(
    name: "p",
    mk: "0.15",
    bins: [pkg.Bin(name: "p", root: ".", subsystem: "console")],
    deps: [pkg.Dep(name: "sqlite", kit: "sqlite"), pkg.Dep(name: "sqlitenative", kit: "sqlitenative")],
    unsafe_modules: ["."],
)
`

// importedNames returns exe's imports as function:dll, sorted.
func importedNames(t *testing.T, exe string) []string {
	t.Helper()
	f, err := pe.Open(exe)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	names, err := f.ImportedSymbols()
	if err != nil {
		t.Fatal(err)
	}
	slices.Sort(names)
	return names
}

func TestSqliteNative_Link(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("reads Windows import tables")
	}
	repo, err := filepath.Abs("..")
	if err != nil {
		t.Fatal(err)
	}
	build := func(t *testing.T, dir, kits string, flags ...string) (string, int) {
		t.Helper()
		env := []string{"MK_KITS=" + kits, "MK_CACHE=" + sharedSqliteCache(t)}
		return mkCmdEnv(t, dir, filepath.Join(repo, "std"), env, append(append([]string{"build", "--offline"}, flags...), "-o", filepath.Join(dir, "p.exe"), ".")...)
	}
	client := func(t *testing.T, manifest, source string) string {
		t.Helper()
		dir := t.TempDir()
		for name, text := range map[string]string{"pkg.mk": manifest, "main.mk": source} {
			if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0o600); err != nil {
				t.Fatal(err)
			}
		}
		return dir
	}
	kits := filepath.Join(repo, "kits")
	onlyKernel := func(t *testing.T, names []string) {
		t.Helper()
		if len(names) == 0 {
			t.Error("no imports read")
		}
		for _, n := range names {
			if !strings.HasSuffix(strings.ToLower(n), ":kernel32.dll") {
				t.Errorf("imports %s", n)
			}
		}
	}

	t.Run("Vendored", func(t *testing.T) {
		dir := client(t, nativeManifest, fmt.Sprintf(nativeClient, "", ""))
		env := []string{"MK_KITS=" + kits, "MK_CACHE=" + sharedSqliteCache(t)}
		if log, code := mkCmdEnv(t, dir, filepath.Join(repo, "std"), env, "vendor"); code != 0 {
			t.Fatalf("mk vendor: exit %d\n%s", code, log)
		}
		if log, code := build(t, dir, t.TempDir(), "--locked", "--release"); code != 0 {
			t.Fatalf("mk build: exit %d\n%s", code, log)
		}
		onlyKernel(t, importedNames(t, filepath.Join(dir, "p.exe")))
		if r := runNative(t, filepath.Join(dir, "p.exe"), ""); r.code != 0 || r.stdout != "7\n" {
			t.Errorf("exit %d, printed %q\n%s", r.code, r.stdout, r.stderr)
		}
	})
	t.Run("WithoutTheKit", func(t *testing.T) {
		manifest := strings.Replace(nativeManifest, `, pkg.Dep(name: "sqlitenative", kit: "sqlitenative")`, "", 1)
		source := strings.ReplaceAll(strings.Replace(fmt.Sprintf(nativeClient, "", ""), "import sqlitenative\n", "", 1), "sqlitenative.", "sqlite.")
		dir := client(t, manifest, source)
		if log, code := build(t, dir, kits); code != 0 {
			t.Fatalf("mk build: exit %d\n%s", code, log)
		}
		names := importedNames(t, filepath.Join(dir, "p.exe"))
		onlyKernel(t, names)
		// SQLite maps the shared index of a write-ahead log. Nothing else here does.
		if slices.ContainsFunc(names, func(n string) bool { return strings.HasPrefix(n, "UnmapViewOfFile:") }) {
			t.Error("the sqlite kit alone brings in the native file layer")
		}
	})
	// Windows has a SQLite of its own, winsqlite3.dll. It exports this function,
	// which the kit's build leaves out.
	t.Run("MissingFunction", func(t *testing.T) {
		const missing = "sqlite3_column_database_name"
		decl := "\nextern " + missing + "(s: uint, n: i32): uint\n"
		call := "unsafe \"never runs\" { _ = " + missing + "(0, 0) }\n    "
		dir := client(t, nativeManifest, fmt.Sprintf(nativeClient, decl, call))
		log, code := build(t, dir, kits)
		if code == 0 {
			t.Fatalf("a program that calls %s links: %v", missing, importedNames(t, filepath.Join(dir, "p.exe")))
		}
		if !strings.Contains(log, "undefined symbol "+missing) {
			t.Errorf("exit %d without naming the function\n%s", code, log)
		}
	})
}

// kitBlocks runs the test blocks of the sqlite and sqlitenative kits.
func kitBlocks(t *testing.T, flags ...string) {
	t.Helper()
	repo, err := filepath.Abs("..")
	if err != nil {
		t.Fatal(err)
	}
	env := []string{"MK_KITS=" + filepath.Join(repo, "kits"), "MK_CACHE=" + sharedSqliteCache(t)}
	for _, kit := range []string{"sqlite", "sqlitenative"} {
		args := append([]string{"test", "--strict", "--offline"}, flags...)
		log, code := mkCmdEnv(t, t.TempDir(), filepath.Join(repo, "std"), env, append(args, filepath.Join(repo, "kits", kit))...)
		if code != 0 || !strings.Contains(log, " passed, 0 failed") {
			t.Errorf("mk test %v %s: exit %d\n%s", flags, kit, code, log)
		}
	}
}

func TestSqliteNative_Blocks(t *testing.T) {
	t.Parallel()
	kitBlocks(t)
}

func TestSqliteNative_BlocksLinux(t *testing.T) {
	needWSL(t)
	wslGuard()
	kitBlocks(t, "--target=x86_64-linux")
}

// TestSqliteNative_BuildLinux links the test program for both Linux targets and
// starts no wsl.exe.
func TestSqliteNative_BuildLinux(t *testing.T) {
	for _, target := range []string{"x86_64-linux", "aarch64-linux"} {
		buildFaults(t, "--target="+target)
	}
}

// linuxFaults runs in a directory with the program, and prints one line for each
// database that a process ended in: the mode, how it ended, the number of the
// operation it was ended at, and the value the rows then share. The last number
// is past the commit's last operation, which may be the one that commits.
const linuxFaults = `set -u
exe=$PWD/faults.exe
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cd "$dir"
cp "$exe" app && chmod +x app
ulimit -c 0
for mode in DELETE TRUNCATE WAL; do
  mkdir $mode && cd $mode
  ../app make base.db $mode || exit 1
  cp base.db whole.db
  n=$(../app commit whole.db $mode FULL 1 1000000 | cut -d' ' -f1)
  for action in 1 2; do
    i=1
    while [ $i -le $((n+1)) ]; do
      p=$action-$i.db
      cp base.db $p
      ../app commit $p $mode FULL $action $i >out 2>/dev/null
      [ -s out ] && [ $action = 1 ] && [ $i -le $n ] && echo "$mode $i went on"
      echo "$mode $action $i $(../app check $p)"
      i=$((i+1))
    done
  done
  for sync in NORMAL FULL EXTRA; do
    cp base.db f.db
    echo "flush $mode $sync $(../app commit f.db $mode $sync 0 0 | cut -d' ' -f2-)"
    rm -f f.db*
  done
  ../app make r.db $mode && echo "refuse $mode $(../app refuse r.db $mode | tr '\n' ' ')"
  ../app make s.db $mode && echo "refusetwo $mode $(../app refusetwo r.db s.db $mode | tr '\n' ' ')"
  (sleep 1; echo) | ../app hold whole.db >held &
  while [ ! -s held ]; do sleep 0.02; done
  echo "lock $(../app try whole.db)"
  wait
  echo "lock $(../app try whole.db)"
  mkdir to && echo "copies $(../app copyrefuse whole.db to | tr '\n' ' ')"
  cd ..
done
for mode in MEMORY OFF; do
  rm -f bare.db* && ./app make bare.db DELETE && echo "bare $mode $(./app refusebare bare.db $mode)"
done
`

// TestSqliteNative_Linux repeats the ended and refused commits, the flush order,
// the lock and the refused backups on Linux, in one wsl.exe call.
func TestSqliteNative_Linux(t *testing.T) {
	needWSL(t)
	exe := buildFaults(t, "--target=x86_64-linux")
	dir := filepath.Dir(exe)
	if err := os.WriteFile(filepath.Join(dir, "run.sh"), []byte(linuxFaults), 0o644); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("wsl.exe", "--cd", wslPath(dir), "--", "sh", "./run.sh")
	wslGuard()
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("%v\n%s", err, out)
	}
	ended := map[string][]string{}
	flushes := map[string][]string{}
	refused, bare := 0, 0
	var locks []string
	for line := range strings.Lines(string(out)) {
		w := strings.Fields(line)
		switch {
		case len(w) == 4 && (w[3] == "0" || w[3] == "1"):
			if w[1] == faultEnd {
				ended[w[0]] = append(ended[w[0]], w[3])
			}
		case len(w) == 2 && w[0] == "lock":
			locks = append(locks, w[1])
		case len(w) > 3 && w[0] == "flush":
			flushes[w[1]+w[2]] = w[3:]
		case len(w) > 2 && (w[0] == "refuse" || w[0] == "refusetwo"):
			checkRefused(t, w[0], w[1], w[2:])
			refused++
		case len(w) > 2 && w[0] == "bare":
			checkBare(t, w[1], w[2:])
			bare++
		case len(w) == 3 && w[0] == "copies":
			t.Log(strings.TrimSpace(line))
		default:
			t.Errorf("unexpected: %s", line)
		}
	}
	if want := strings.Fields("busy free busy free busy free"); !slices.Equal(locks, want) {
		t.Errorf("the write lock: %v", locks)
	}
	if refused != 6 || bare != 2 {
		t.Errorf("%d of 6 sweeps with a refused operation, %d of 2 without a journal", refused, bare)
	}
	for _, o := range linuxFlushes {
		o.check(t, flushes[o.mode+o.sync])
	}
	for _, mode := range []string{"DELETE", "TRUNCATE", "WAL"} {
		got := ended[mode]
		if len(got) < 20 || !slices.IsSorted(got) || got[0] != "0" || got[len(got)-1] != "1" {
			t.Errorf("%s: the transaction does not appear once: %v", mode, got)
		}
		t.Logf("%s: %d operations", mode, len(got))
	}
}
