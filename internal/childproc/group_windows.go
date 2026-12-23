// Why: a test over its time limit may have started processes of its own, and
// ending the test alone would leave them running.
// What: Group for Windows.
// How: taskkill /T ends the process and every process below it that still has
// its parent. One whose parent is over is missed there, and ends with this
// process (own_windows.go).

package childproc

import (
	"os/exec"
	"strconv"
	"syscall"
)

// Group is a process in a process group of its own.
type Group struct{ cmd *exec.Cmd }

// StartGroup is Start in a new process group, so a Ctrl+C meant for this
// process does not reach the other one too.
func StartGroup(cmd *exec.Cmd) (*Group, error) {
	cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: syscall.CREATE_NEW_PROCESS_GROUP}
	if err := Start(cmd); err != nil {
		return nil, err
	}
	return &Group{cmd}, nil
}

// Wait is cmd.Wait. What the process left behind ends with this process.
func (g *Group) Wait() error { return g.cmd.Wait() }

// Kill ends the process and what it started. Wait still has to be called.
func (g *Group) Kill() {
	_ = Run(exec.Command("taskkill", "/T", "/F", "/PID", strconv.Itoa(g.cmd.Process.Pid)))
	_ = g.cmd.Process.Kill()
}
