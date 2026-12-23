// Why: a test that a process is over needs a hold on it. A program under mk run
// must get to finish what it does on Ctrl+C, and an event of the console needs
// a console that the test does not share with anything else.
// What: held, hold and, for Windows alone, TestTestsLeaveNothing and
// TestRunLetsTheProgramFinish.
// How: an open handle keeps the process's number from being given out again. mk
// starts on a console of its own whose window stays hidden, and this binary,
// started again (raiseOn), joins that console and raises Ctrl+Break on it.

package main

import (
	"bufio"
	"os"
	"os/exec"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// held is a process kept open until the end of the test.
type held syscall.Handle

// hold opens process pid. It is nil when there is none any more. Whatever the
// test finds, the process is over when the test ends.
func hold(t *testing.T, pid int) *held {
	t.Helper()
	h, err := syscall.OpenProcess(syscall.SYNCHRONIZE|syscall.PROCESS_TERMINATE, false, uint32(pid))
	if err != nil {
		return nil
	}
	t.Cleanup(func() {
		_ = syscall.TerminateProcess(h, 1)
		_, _ = syscall.WaitForSingleObject(h, uint32(endTime.Milliseconds()))
		_ = syscall.CloseHandle(h)
	})
	p := held(h)
	return &p
}

// ends reports whether the process is over within d.
func (p *held) ends(d time.Duration) bool {
	if p == nil {
		return true
	}
	e, _ := syscall.WaitForSingleObject(syscall.Handle(*p), uint32(d.Milliseconds()))
	return e == syscall.WAIT_OBJECT_0
}

// TestTestsLeaveNothing: a test starts a process, lets it go and passes. The
// process ends with mk test, which still says that the test passed.
func TestTestsLeaveNothing(t *testing.T) {
	t.Parallel()
	cmd, parts := mkProcess(t, "test", "--run", "leave", "main.mk")
	if status, out := exitOf(t, cmd); status != 0 || !strings.Contains(out, "1 passed, 0 failed") {
		t.Fatalf("mk test: status %d\n%s", status, out)
	}
	if !left(t, parts).ends(endTime) {
		t.Error("what a test left behind runs on after mk test")
	}
}

// TestRunLetsTheProgramFinish: Ctrl+Break, which reaches mk and its program
// alike, as Ctrl+C does. The program takes its time to clean up. mk waits for
// it and gives its status.
func TestRunLetsTheProgramFinish(t *testing.T) {
	t.Parallel()
	const newConsole, ctrlBreak = 0x10, 1
	cmd, _ := mkProcess(t, "run", "main.mk", "--", "clean")
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true, CreationFlags: newConsole}
	pipe, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	var errs strings.Builder
	cmd.Stderr = &errs
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = cmd.Process.Kill() })
	said := make(chan string)
	go func() {
		defer close(said)
		for lines := bufio.NewScanner(pipe); lines.Scan(); {
			said <- lines.Text()
		}
	}()
	var all []string
	for raise := (<-chan time.Time)(nil); ; {
		select {
		case <-raise: // an event before the program waits again is lost
			raiseOn(t, cmd.Process.Pid, ctrlBreak)
			raise = time.After(100 * time.Millisecond)
			continue
		case line, more := <-said:
			if more {
				all = append(all, line)
				raise = nil
				if line == "ready" {
					raise = time.After(0)
				}
				continue
			}
		}
		break
	}
	err = cmd.Wait()
	if strings.Contains(errs.String(), "no usable LLVM") {
		t.Skipf("needs the LLVM toolchain: %s", errs.String())
	}
	if !slices.Equal(all, []string{"ready", "got it", "cleaned"}) || cmd.ProcessState.ExitCode() != 7 {
		t.Errorf("mk run: status %d, %v, output %q, want the program's 7 after it cleaned up\n%s", cmd.ProcessState.ExitCode(), err, all, errs.String())
	}
}

// raiseVar holds "PID:EVENT" for the process that raiseOn starts.
const raiseVar = "MK_TEST_RAISE"

// raiseOn raises event on the console of process pid. A process has one
// console, so this binary, started again, leaves its own for that one.
func raiseOn(t *testing.T, pid, event int) {
	t.Helper()
	cmd := exec.Command(os.Args[0])
	cmd.Env = append(os.Environ(), raiseVar+"="+strconv.Itoa(pid)+":"+strconv.Itoa(event))
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Logf("raising the event: %v\n%s", err, out) // the program may be over
	}
}

// init is what raiseOn starts: status 0 when the event was raised.
func init() {
	pid, event, ok := strings.Cut(os.Getenv(raiseVar), ":")
	if !ok {
		return
	}
	p, _ := strconv.Atoi(pid)
	e, _ := strconv.Atoi(event)
	k := syscall.NewLazyDLL("kernel32.dll")
	_, _, _ = k.NewProc("FreeConsole").Call()
	if r, _, _ := k.NewProc("AttachConsole").Call(uintptr(p)); r == 0 {
		os.Exit(3)
	}
	// It stands on that console now too, and must outlive the event itself.
	_, _, _ = k.NewProc("SetConsoleCtrlHandler").Call(syscall.NewCallback(func(uint32) uintptr { return 1 }), 1)
	if r, _, _ := k.NewProc("GenerateConsoleCtrlEvent").Call(uintptr(e), 0); r == 0 {
		os.Exit(4)
	}
	os.Exit(0)
}
