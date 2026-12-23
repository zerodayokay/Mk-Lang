// Why: Chan.Close, TrySend, TryRecv and ChanReady promise to work on any thread,
// and the channel lock they take without an Io must not wait through the
// native Io on a thread that is no task (panic 16).
// What: TestCoreChan_OffTaskBlocks and TestCoreChan_LinuxOffTaskBlocks,
// the blocks of tests_chan_offtask.mk and tests_chan_quiet.mk in std/runtime on
// each backend.
// How: mk test --std=std.runtime over the blocks: on this host in dev,
// release and the native backend at 1 and 8 carriers; on x86_64-linux in
// dev and release, under io_uring and epoll, only with MK_LINUX=1, under
// tools/wsl-lock.ps1, go test -p 1.

package std

import (
	"fmt"
	"strings"
	"testing"
)

// chanOffTaskRun is in the name of each of the eight blocks.
const chanOffTaskRun = " no task, "

func TestCoreChan_OffTaskBlocks(t *testing.T) {
	root, stdDir := missStd(t)
	for _, flags := range [][]string{nil, {"-release"}, {"--backend=native"}} {
		for _, n := range []int{1, 8} {
			t.Run(fmt.Sprintf("%s/carriers=%d", strings.Join(flags, ""), n), func(t *testing.T) {
				t.Setenv("MK_CARRIERS", fmt.Sprint(n))
				args := append([]string{"test", "--std=std.runtime", "-run", chanOffTaskRun}, flags...)
				out, status := mkCmd(t, root, stdDir, args...)
				if strings.Contains(out, "no usable LLVM") {
					t.Skipf("needs the LLVM toolchain: %s", out)
				}
				if status != 0 || !strings.Contains(out, "\n8 passed, 0 failed") {
					t.Errorf("mk %s: status %d, want 8 passed\n%s", strings.Join(args, " "), status, out)
				}
			})
		}
	}
}

func TestCoreChan_LinuxOffTaskBlocks(t *testing.T) {
	stdioNeedWSL(t)
	root, stdDir := missStd(t)
	t.Setenv("WSLENV", "MK_CARRIERS/u:MK_IO/u")
	for _, c := range []struct {
		release  bool
		carriers int
		io       string
	}{{false, 8, ""}, {true, 1, ""}, {true, 8, "epoll"}} {
		t.Setenv("MK_CARRIERS", fmt.Sprint(c.carriers))
		t.Setenv("MK_IO", c.io)
		args := []string{"test", "--std=std.runtime", "--target", "x86_64-linux", "-run", chanOffTaskRun}
		if c.release {
			args = append(args, "-release")
		}
		out, status := mkCmd(t, root, stdDir, args...)
		if strings.Contains(out, "no usable LLVM") {
			t.Skipf("needs the LLVM toolchain: %s", out)
		}
		if status != 0 || !strings.Contains(out, "\n8 passed, 0 failed") {
			t.Errorf("mk %s, MK_CARRIERS=%d, MK_IO=%q: status %d\n%s", strings.Join(args, " "), c.carriers, c.io, status, out)
		}
	}
}
