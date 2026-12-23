// Why: off Windows a group ends only when this process ends it, and a signal
// for mk alone reaches the program only through mk.
// What: TestSignalEndsTheGroups, TestGroupEndsWhatItLeft and
// TestSignalReachesTheProgram.
// How: the parts of childproc_test.go, ended by SIGTERM instead of a kill.

//go:build !windows

package childproc

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"syscall"
	"testing"
	"time"
)

func init() {
	parts["group"] = func(below int) {
		_, err := StartGroup(part("sleep", below-1))
		must(err)
		time.Sleep(napTime)
	}
	// Its group is over, but for one process that the first one left.
	parts["left"] = func(int) {
		g, err := StartGroup(part("leave", 0))
		must(err)
		must(g.Wait())
		fmt.Println("waited")
		must(os.Stdout.Close())
		time.Sleep(napTime)
	}
	parts["leave"] = func(int) { must(part("nap", 0).Start()) }
	parts["nap"] = func(int) { time.Sleep(napTime) }
	parts["front"] = func(int) {
		var ee *exec.ExitError
		if err := RunInFront(part("clean", 0)); errors.As(err, &ee) {
			os.Exit(ee.ExitCode())
		}
	}
	parts["clean"] = func(int) {
		sent := make(chan os.Signal, 1)
		signal.Notify(sent, syscall.SIGTERM)
		fmt.Println("ready")
		<-sent
		fmt.Println("cleaned")
		os.Exit(7)
	}
}

// TestSignalEndsTheGroups: SIGTERM ends the groups with all their processes,
// and then the process that started them, by that signal.
func TestSignalEndsTheGroups(t *testing.T) {
	t.Parallel()
	owner, lines := family(t, "group", 2)
	expect(t, lines, "up", "up")
	if err := owner.Process.Signal(syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	expectEnd(t, lines)
	_ = owner.Wait()
	if ws := owner.ProcessState.Sys().(syscall.WaitStatus); !ws.Signaled() || ws.Signal() != syscall.SIGTERM {
		t.Errorf("the owner ended with %v, want by SIGTERM", owner.ProcessState)
	}
}

// TestGroupEndsWhatItLeft: Wait ends what the process left in its group, while
// the process that waits goes on.
func TestGroupEndsWhatItLeft(t *testing.T) {
	t.Parallel()
	owner, lines := family(t, "left", 0)
	expect(t, lines, "waited")
	expectEnd(t, lines)
	if err := owner.Process.Signal(syscall.Signal(0)); err != nil {
		t.Errorf("the owner is over too: %v", err)
	}
}

// TestSignalReachesTheProgram: RunInFront passes SIGTERM on, waits for the
// program and gives its status.
func TestSignalReachesTheProgram(t *testing.T) {
	t.Parallel()
	owner, lines := family(t, "front", 0)
	expect(t, lines, "ready")
	if err := owner.Process.Signal(syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	expect(t, lines, "cleaned")
	expectEnd(t, lines)
	_ = owner.Wait()
	if s := owner.ProcessState.ExitCode(); s != 7 {
		t.Errorf("status %d, want the program's 7", s)
	}
}
