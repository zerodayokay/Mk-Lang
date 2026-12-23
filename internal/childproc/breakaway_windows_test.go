// Why: a program that starts a process outside its job on purpose works without
// mk, so it must work under mk run as well.
// What: TestBreakawayStaysAllowed.
// How: a process that owns others starts one with CREATE_BREAKAWAY_FROM_JOB.
// Where this test itself runs in a job that forbids it, there is nothing to see.

package childproc

import (
	"fmt"
	"syscall"
	"testing"
)

const breakawayFromJob = 0x01000000

func init() {
	parts["breakaway"] = func(int) {
		start := func() error {
			cmd := part("say", 0)
			cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: breakawayFromJob}
			return cmd.Run()
		}
		if start() != nil {
			fmt.Println("forbidden here")
			return
		}
		must(Own())
		must(start())
	}
	parts["say"] = func(int) { fmt.Println("said") }
}

func TestBreakawayStaysAllowed(t *testing.T) {
	t.Parallel()
	_, lines := family(t, "breakaway", 0)
	if first := <-lines; first == "forbidden here" {
		t.Skip("the job of this test lets no process out")
	} else if first != "said" {
		t.Fatalf("read %q", first)
	}
	expect(t, lines, "said")
	expectEnd(t, lines)
}
