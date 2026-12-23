// Why: Linux ends a process with its parent only when the process asked for it.
// What: Start for Linux.
// How: PR_SET_PDEATHSIG, which Go sets between fork and exec. Linux takes the
// thread that made a process for its parent, and Go may end a thread while the
// program goes on. So one thread, which never ends, makes them all.

package childproc

import (
	"errors"
	"os/exec"
	"runtime"
	"sync"
	"syscall"

	"mk/internal/source"
)

// starter runs functions on the one thread that is every child's parent.
var starter = sync.OnceValue(func() chan<- func() {
	jobs := make(chan func())
	go func() {
		_ = source.Guard("start processes", source.Span{}, func() {
			runtime.LockOSThread()
			for f := range jobs {
				_ = source.Guard("start a process", source.Span{}, f)
			}
		})
	}()
	return jobs
})

// Start is cmd.Start for a process that ends with this one.
func Start(cmd *exec.Cmd) error {
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = &syscall.SysProcAttr{}
	}
	cmd.SysProcAttr.Pdeathsig = syscall.SIGKILL
	started := make(chan error, 1)
	starter() <- func() {
		err := errors.New("cannot start a process") // when cmd.Start panics
		defer func() { started <- err }()
		err = cmd.Start()
	}
	return <-started
}
