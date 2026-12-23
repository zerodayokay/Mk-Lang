// Why: a workspace can start the linker from a synctest bubble.
// What: check the first launch and reuse across isolated callers.
// How: exercise both successful exec and the error path through the same worker.

package childproc

import (
	"os/exec"
	"testing"
	"testing/synctest"
)

func TestStartAcrossBubbles(t *testing.T) {
	for range 2 {
		synctest.Test(t, func(t *testing.T) {
			if err := Run(exec.Command("/bin/true")); err != nil {
				t.Fatal(err)
			}
			if err := Start(exec.Command("/no-such-mk-command/absent")); err == nil {
				t.Fatal("starting a missing executable succeeded")
			}
		})
	}
}
