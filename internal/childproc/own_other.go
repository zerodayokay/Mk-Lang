// Why: Own and LetGo stand in code for every system.
// What: Own and LetGo, and the signals of RunInFront, off Windows.
// How: there is nothing to own: Start sets what each process needs. The
// terminal gives its signals to the program as well. One that a user sends to
// mk alone, as kill does, reaches the program only through mk.

//go:build !windows

package childproc

import (
	"os"
	"syscall"
)

// Own does nothing here.
func Own() error { return nil }

// LetGo does nothing here.
func LetGo() error { return nil }

var frontSignals = []os.Signal{syscall.SIGINT, syscall.SIGQUIT, syscall.SIGTERM, syscall.SIGHUP}

// passOn sends s to the program unless the terminal did.
func passOn(program *os.Process, s os.Signal) {
	if s == syscall.SIGTERM || s == syscall.SIGHUP {
		_ = program.Signal(s)
	}
}
