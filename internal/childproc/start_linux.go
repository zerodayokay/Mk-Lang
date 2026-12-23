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

// The worker outlives its first caller, even when that caller is in a
// synctest bubble. Reserve the OS thread only once there is work for it.
var requests = make(chan func())

func init() {
	go func() {
		_ = source.Guard("start processes", source.Span{}, func() {
			first := <-requests
			runtime.LockOSThread()
			_ = source.Guard("start a process", source.Span{}, first)
			for f := range requests {
				_ = source.Guard("start a process", source.Span{}, f)
			}
		})
	}()
}

// Start is cmd.Start for a process that ends with this one.
func Start(cmd *exec.Cmd) error {
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = &syscall.SysProcAttr{}
	}
	cmd.SysProcAttr.Pdeathsig = syscall.SIGKILL
	// A reply channel made in the caller's bubble cannot be signalled by
	// the worker. A mutex can hand the result back across that boundary.
	var started sync.Mutex
	started.Lock()
	err := errors.New("cannot start a process") // when cmd.Start panics
	requests <- func() {
		defer started.Unlock()
		err = cmd.Start()
	}
	started.Lock()
	defer started.Unlock()
	return err
}
