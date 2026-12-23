// Why: a compiler, a test or a program that mk started must not run on when mk
// is gone, and mk can be killed at any moment, without a chance to clean up.
// What: Start, Run and Output, the only ways to start a process here, and
// RunInFront for the program of mk run.
// How: the system ends the processes, since mk may not be there to do it. On
// Windows all of them belong to one job object (Own, own_windows.go). On Linux
// each asks for a signal when mk ends (start_linux.go). RunInFront leaves
// Ctrl+C to the program and waits for what it does about it.

// Package childproc starts the processes of mk so that they end with it.
//
// How far that reaches when mk is killed with no warning:
//
//   - Windows, after Own: every process that mk started, and every one that
//     such a process started in turn. A process that leaves the job by
//     CREATE_BREAKAWAY_FROM_JOB runs on.
//   - Linux: every process that mk started. What such a process started in
//     turn runs on.
//   - Other systems: none.
package childproc

import (
	"bytes"
	"os"
	"os/exec"
	"os/signal"

	"mk/internal/source"
)

// Run is cmd.Run for a process that ends with this one.
func Run(cmd *exec.Cmd) error {
	if err := Start(cmd); err != nil {
		return err
	}
	return cmd.Wait()
}

// Output is cmd.Output for a process that ends with this one, without the
// standard error that cmd.Output puts into its error.
func Output(cmd *exec.Cmd) ([]byte, error) {
	var out bytes.Buffer
	cmd.Stdout = &out
	err := Run(cmd)
	return out.Bytes(), err
}

// RunInFront is Run for the program that the user of this process meant to
// run. While it runs, Ctrl+C and the like do not end this process. The system
// gives them to the program as well, which may take its time to clean up, and
// its status is the one that counts. A signal that a user sends to this
// process alone is passed on to the program (passOn).
func RunInFront(cmd *exec.Cmd) error {
	// Before the start, so that no signal falls in between. The program does not
	// inherit it.
	sent := make(chan os.Signal, 4)
	for _, s := range frontSignals {
		if !signal.Ignored(s) { // as under nohup, which is to stay so
			signal.Notify(sent, s)
		}
	}
	defer signal.Stop(sent)
	if err := Start(cmd); err != nil {
		return err
	}
	over := make(chan struct{})
	defer close(over)
	go func() {
		_ = source.Guard("signals for the program", source.Span{}, func() {
			for {
				select {
				case s := <-sent:
					passOn(cmd.Process, s)
				case <-over:
					return
				}
			}
		})
	}()
	return cmd.Wait()
}
