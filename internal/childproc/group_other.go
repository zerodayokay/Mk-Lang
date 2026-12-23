// Why: a test over its time limit may have started processes of its own, and
// ending the test alone would leave them running. Ctrl+C does not reach a
// process in a group of its own, so mk has to end it.
// What: Group off Windows.
// How: the process and all that it starts are one process group, unless one of
// them leaves it. The group is ended by its number: on Kill, once its first
// process is over, and when a signal is about to end this process.

//go:build !windows

package childproc

import (
	"os"
	"os/exec"
	"os/signal"
	"sync"
	"syscall"

	"mk/internal/source"
)

// Group is a process in a process group of its own.
type Group struct{ cmd *exec.Cmd }

// groups are the numbers of the groups that run.
var groups = struct {
	sync.Mutex
	run map[int]bool
}{run: map[int]bool{}}

// StartGroup is Start in a new process group.
func StartGroup(cmd *exec.Cmd) (*Group, error) {
	endWithSignals()
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	groups.Lock()
	defer groups.Unlock()
	if err := Start(cmd); err != nil {
		return nil, err
	}
	groups.run[cmd.Process.Pid] = true
	return &Group{cmd}, nil
}

// Wait is cmd.Wait, and then ends what the process left behind.
func (g *Group) Wait() error {
	err := g.cmd.Wait()
	groups.Lock()
	defer groups.Unlock()
	g.end()
	delete(groups.run, g.cmd.Process.Pid)
	return err
}

// Kill ends the process and what it started. Wait still has to be called.
func (g *Group) Kill() {
	g.end()
	_ = g.cmd.Process.Kill()
}

func (g *Group) end() { _ = syscall.Kill(-g.cmd.Process.Pid, syscall.SIGKILL) }

// endWithSignals ends every group before a signal ends this process, which
// then ends by that signal, as it would have without this.
var endWithSignals = sync.OnceFunc(func() {
	sent := make(chan os.Signal, 1)
	for _, s := range []os.Signal{syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP} {
		if !signal.Ignored(s) {
			signal.Notify(sent, s)
		}
	}
	go func() {
		_ = source.Guard("end the process groups", source.Span{}, func() {
			s := <-sent
			groups.Lock() // for good: nothing is to start any more
			for pid := range groups.run {
				_ = syscall.Kill(-pid, syscall.SIGKILL)
			}
			signal.Reset(s)
			_ = syscall.Kill(syscall.Getpid(), s.(syscall.Signal))
		})
	}()
})
