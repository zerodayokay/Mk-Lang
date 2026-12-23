// Why: mk can be ended from outside at any moment, by an editor, a time limit
// or a user, and then cleans nothing up. What it started must not run on, and
// a service that a program under mk run started must not end with it.
// What: TestKilledMkLeavesNothing for mk run, mk test and mk build,
// TestServiceOfARunProgramStays, and more in children_windows_test.go.
// How: this binary plays every part that is no Mk program (startedAs). As mk it
// calls main. As the sleeper, or as a clang that never answers, it writes its
// process number and that of its parent to a file and sleeps. The Mk program
// starts a sleeper, so there is a child and a grandchild. Each is held open
// before mk is killed, so a number that Windows gives out again is not mistaken
// for it, and each is ended at the end of the test whatever happened.

package main

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

const (
	asMk = "MK_TEST_AS_MK" // set: this binary is mk

	// sleeperName is the file name under which this binary is a sleeper.
	// Under clang's name it starts a sleeper and is one.
	sleeperName = "mk-sleeper"
	sleeperNote = "sleeper.txt"

	// napTime is far over every limit here, and still an end.
	napTime = 3 * time.Minute
	// endTime is how long the system may take to end a process: far over
	// what it needs, so that it is no judgement of speed.
	endTime = 60 * time.Second
)

// startedAs plays the part this binary was started for, and returns when it is
// an ordinary run of the tests.
func startedAs() {
	name := strings.TrimSuffix(filepath.Base(os.Args[0]), ".exe")
	switch {
	case name == sleeperName || name == "clang":
		dir := filepath.Dir(os.Args[0])
		if name == "clang" {
			grandchild := exec.Command(partIn(dir, sleeperName))
			if err := grandchild.Start(); err != nil {
				os.Exit(1)
			}
		} else {
			// Written whole under another name first: the test reads it as soon
			// as it is there.
			note := filepath.Join(dir, sleeperNote)
			text := fmt.Sprintf("%d %d", os.Getpid(), os.Getppid())
			if os.WriteFile(note+".new", []byte(text), 0o644) != nil || os.Rename(note+".new", note) != nil {
				os.Exit(1)
			}
			fmt.Println("up")
		}
		time.Sleep(napTime)
		os.Exit(0)
	case os.Getenv(asMk) != "":
		main()
	}
}

// partIn is the program name in dir.
func partIn(dir, name string) string {
	if runtime.GOOS == "windows" {
		name += ".exe"
	}
	return filepath.Join(dir, name)
}

// partsDir is a directory with this binary under the names of its parts.
func partsDir(t *testing.T) string {
	t.Helper()
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	for _, name := range []string{sleeperName, "clang"} {
		to := partIn(dir, name)
		if os.Link(self, to) == nil {
			continue
		}
		b, err := os.ReadFile(self)
		if err == nil {
			err = os.WriteFile(to, b, 0o755)
		}
		if err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

// childrenProgram starts the sleeper, lets it go and does what its argument says.
const childrenProgram = `import std.proc
import std.time

StartSleeper(sys: &System): void {
    args := [sys.Env("MK_TEST_SLEEPER").Must()]
    var command := proc.DefaultCommand
    command.args = args[..]
    command.stdin = proc.Stdio.Null
    command.stdout = proc.Stdio.Pipe
    command.stderr = proc.Stdio.Null
    (child, stdin, stdout, stderr) := proc.Spawn(sys.arena, sys.io, &command).Must()
    if x := stdin {
        x.Close()
    }
    if x := stdout {
        // It says something once it has left its note.
        var said: [1]u8 = [0; 1]
        Assert(x.Read(sys.io, mut said[..]).Must() == 1)
        x.Close()
    }
    if x := stderr {
        x.Close()
    }
    child.Detach()
}

Nap(sys: &System): void {
    sys.io.Sleep(time.Seconds(180)).Must()
}

Say(sys: &System, line: str): void {
    var out := sys.Stdout()
    out.Str(line).Must()
    out.Flush().Must()
}

export Main(sys: &System): void {
    if sys.args[1] == "clean" {
        // The first wait takes the signal's default action away, for good.
        scope first := sys.io.Scope() {
            first.CancelAfter(time.Millis(1))
            proc.WaitSignal(sys.io, proc.Signal.Terminate) else {}
        }
        Say(sys, "ready\n")
        proc.WaitSignal(sys.io, proc.Signal.Terminate).Must()
        Say(sys, "got it\n")
        sys.io.Sleep(time.Millis(500)).Must()
        Say(sys, "cleaned\n")
        proc.Exit(7)
    }
    StartSleeper(sys)
    if sys.args[1] == "stay" {
        Nap(sys)
    }
    proc.Exit(3)
}

test "stay" (sys: &System) {
    StartSleeper(sys)
    Nap(sys)
}

test "leave" (sys: &System) {
    StartSleeper(sys)
}
`

// mkProcess is this binary as mk in a new directory with childrenProgram, and
// the directory of the parts, where the sleeper leaves its note.
func mkProcess(t *testing.T, args ...string) (*exec.Cmd, string) {
	t.Helper()
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	parts := partsDir(t)
	cmd := exec.Command(self, args...)
	cmd.Dir = t.TempDir()
	if err := os.WriteFile(filepath.Join(cmd.Dir, "main.mk"), []byte(childrenProgram), 0o644); err != nil {
		t.Fatal(err)
	}
	cmd.Env = append(os.Environ(), asMk+"=1", "MK_TEST_SLEEPER="+partIn(parts, sleeperName))
	return cmd, parts
}

// startedPair waits for the note of the sleeper in parts and holds it and its
// parent open. over is done when mk has ended.
func startedPair(t *testing.T, parts string, over <-chan error, out *bytes.Buffer) (child, grandchild *held) {
	t.Helper()
	for {
		if b, err := os.ReadFile(filepath.Join(parts, sleeperNote)); err == nil {
			var pid, parent int
			if _, err := fmt.Sscan(string(b), &pid, &parent); err != nil {
				t.Fatalf("note %q: %v", b, err)
			}
			return hold(t, parent), hold(t, pid)
		}
		select {
		case err := <-over:
			if strings.Contains(out.String(), "no usable LLVM") {
				t.Skipf("needs the LLVM toolchain: %s", out)
			}
			t.Fatalf("mk ended before its program slept: %v\n%s", err, out)
		case <-time.After(20 * time.Millisecond):
		}
	}
}

// TestKilledMkLeavesNothing: mk is killed while a program that it started
// sleeps, and one that this program started in turn.
func TestKilledMkLeavesNothing(t *testing.T) {
	for _, c := range []struct {
		name string
		args []string
	}{
		{"run", []string{"run", "main.mk", "--", "stay"}},
		{"test", []string{"test", "--run", "stay", "main.mk"}},
		{"build", []string{"build", "main.mk"}},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			cmd, parts := mkProcess(t, c.args...)
			if c.name == "build" {
				cmd.Env = append(cmd.Env, "MK_LLVM="+parts) // its clang sleeps
			}
			var out bytes.Buffer
			cmd.Stdout, cmd.Stderr = &out, &out
			cmd.WaitDelay = time.Second // what runs on may hold the pipe
			if err := cmd.Start(); err != nil {
				t.Fatal(err)
			}
			over := make(chan error, 1)
			go func() { over <- cmd.Wait() }()
			t.Cleanup(func() { _ = cmd.Process.Kill() })
			child, grandchild := startedPair(t, parts, over, &out)
			if child.ends(0) || grandchild.ends(0) {
				t.Fatal("they were over before mk was killed")
			}
			if err := cmd.Process.Kill(); err != nil {
				t.Fatal(err)
			}
			if !child.ends(endTime) {
				t.Error("what mk started runs on after mk was killed")
			}
			if runtime.GOOS != "windows" {
				return // no other system ends a grandchild with a killed mk
			}
			if !grandchild.ends(endTime) {
				t.Error("what its program started runs on after mk was killed")
			}
		})
	}
}

// exitOf runs cmd, and is its exit status and output.
func exitOf(t *testing.T, cmd *exec.Cmd) (int, string) {
	t.Helper()
	out, err := cmd.CombinedOutput()
	var ee *exec.ExitError
	if err != nil && !errors.As(err, &ee) {
		t.Fatal(err)
	}
	if strings.Contains(string(out), "no usable LLVM") {
		t.Skipf("needs the LLVM toolchain: %s", out)
	}
	return cmd.ProcessState.ExitCode(), string(out)
}

// left holds the sleeper of parts open, whose note a program under mk waited for.
func left(t *testing.T, parts string) *held {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(parts, sleeperNote))
	if err != nil {
		t.Fatal(err)
	}
	var pid int
	if _, err := fmt.Sscan(string(b), &pid); err != nil {
		t.Fatalf("note %q: %v", b, err)
	}
	return hold(t, pid)
}

// TestServiceOfARunProgramStays: a program under mk run starts another, lets
// it go with Child.Detach and ends. That one runs on, as it does without mk,
// and mk gives the status of the program.
func TestServiceOfARunProgramStays(t *testing.T) {
	t.Parallel()
	cmd, parts := mkProcess(t, "run", "main.mk", "--", "leave")
	if status, out := exitOf(t, cmd); status != 3 {
		t.Fatalf("mk run: status %d, want the program's 3\n%s", status, out)
	}
	service := left(t, parts)
	if service == nil || service.ends(0) {
		t.Error("the program's service ended with mk run")
	}
}
