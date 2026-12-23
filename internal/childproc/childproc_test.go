// Why: whether a process is over cannot be asked by its number, which the
// system gives out again.
// What: TestMain with the parts this binary plays, family, which starts them,
// and TestKilledOwnerLeavesNothing.
// How: this binary, started again, is the process that owns others, and those
// others too. All of them write to one pipe that they inherit. Its reader sees
// the end once the last of them is over, and not before. The test owns them as
// well, so nothing is left even when a check fails.

package childproc

import (
	"bufio"
	"fmt"
	"os"
	"os/exec"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"
)

// partVar holds the part of a process: a name, ":" and how many processes are
// to be below it, each started by the one before.
const partVar = "MK_CHILDPROC_PART"

const (
	// napTime is far over every limit here, and still an end.
	napTime = 3 * time.Minute
	// endTime is far over what the system needs to end a process, so that it
	// is no judgement of speed.
	endTime = 60 * time.Second
)

// parts are the parts a process can play. Each gets the number below it.
var parts = map[string]func(below int){
	"own": func(below int) {
		must(Own())
		must(Start(part("sleep", below-1)))
		time.Sleep(napTime)
	},
	"sleep": func(below int) {
		if below > 0 {
			must(part("sleep", below-1).Start())
		}
		fmt.Println("up")
		time.Sleep(napTime)
	},
}

func must(err error) {
	if err != nil {
		fmt.Println(err)
		os.Exit(1)
	}
}

// part is this binary as name with below processes under it, on the same pipe.
func part(name string, below int) *exec.Cmd {
	cmd := exec.Command(os.Args[0])
	cmd.Env = append(os.Environ(), partVar+"="+name+":"+strconv.Itoa(below))
	cmd.Stdout = os.Stdout
	return cmd
}

func TestMain(m *testing.M) {
	if name, n, ok := strings.Cut(os.Getenv(partVar), ":"); ok {
		below, err := strconv.Atoi(n)
		must(err)
		parts[name](below)
		os.Exit(0)
	}
	must(Own())
	os.Exit(m.Run())
}

// family starts part name with below processes under it, and is that process
// and what all of them write. The channel ends when all of them are over.
func family(t *testing.T, name string, below int) (*exec.Cmd, <-chan string) {
	t.Helper()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	cmd := part(name, below)
	cmd.Stdout = w
	err = cmd.Start()
	_ = w.Close()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = cmd.Process.Kill(); _ = r.Close() })
	lines := make(chan string, 64)
	go func() {
		defer close(lines)
		for s := bufio.NewScanner(r); s.Scan(); {
			lines <- s.Text()
		}
	}()
	return cmd, lines
}

// expect reads the lines that are to come next.
func expect(t *testing.T, lines <-chan string, want ...string) {
	t.Helper()
	for _, w := range want {
		select {
		case got, more := <-lines:
			if got != w {
				t.Fatalf("read %q (more: %v), want %q", got, more, w)
			}
		case <-time.After(endTime):
			t.Fatalf("nothing came, want %q", w)
		}
	}
}

// expectEnd waits until every process that can write is over.
func expectEnd(t *testing.T, lines <-chan string) {
	t.Helper()
	select {
	case got, more := <-lines:
		if more {
			t.Fatalf("read %q, want the end", got)
		}
	case <-time.After(endTime):
		t.Fatal("a process runs on")
	}
}

// TestKilledOwnerLeavesNothing: the owner is killed and can do nothing about
// the processes below it: a child, and on Windows its child too.
func TestKilledOwnerLeavesNothing(t *testing.T) {
	t.Parallel()
	below := 1
	switch runtime.GOOS {
	case "windows":
		below = 2
	case "linux":
	default:
		t.Skip("this system cannot end a process with a killed parent")
	}
	owner, lines := family(t, "own", below)
	expect(t, lines, []string{"up", "up"}[:below]...)
	if err := owner.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	_ = owner.Wait()
	expectEnd(t, lines)
}
