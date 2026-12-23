// Why: Start has one meaning on every system, and another way there.
// What: Start for every system but Linux.
// How: a plain start. On Windows the process is in the job of this one from its
// first instruction (own_windows.go). Other systems offer nothing for it.

//go:build !linux

package childproc

import "os/exec"

// Start is cmd.Start for a process that ends with this one, as far as the
// system can do that (see the package).
func Start(cmd *exec.Cmd) error {
	return cmd.Start()
}
