// Why: aarch64-linux layouts are checked without a toolchain, so a struct
// size that differs from x86_64 must be caught by reading the source.
// What: TestEpollEventBuffer, the epoll event buffer's size check.
// How: reads sys/linux and checks that maxevents is derived from the buffer
// in every function that waits, and that the buffer holds 64 or more events on
// both targets.

package std

import (
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"
)

// TestEpollEventBuffer: the maxevents that each caller gives EpollWaitFd is
// derived from its buffer and the target's struct epoll_event size (12 bytes
// packed on x86_64, 16 on aarch64), and the buffer holds that many events on
// both (64 x 16 bytes did not fit the old 768-byte buffer on aarch64).
func TestEpollEventBuffer(t *testing.T) {
	t.Parallel()
	b, err := os.ReadFile("sys/linux/poll_epoll.mk")
	if err != nil {
		t.Fatal(err)
	}
	src := string(b)
	m := regexp.MustCompile(`const EventWords: int = (\d+)`).FindStringSubmatch(src)
	if m == nil {
		t.Fatal("poll_epoll.mk: no EventWords constant")
	}
	words, _ := strconv.Atoi(m[1])
	if !strings.Contains(src, "return EventWords * 8 / EvBytes()") {
		t.Error("EvMax is not derived from EventWords and EvBytes")
	}
	for _, call := range []string{"epoll_pwait2, epfd, evp, max,", "epoll_pwait, epfd, evp, max,"} {
		if strings.Count(src, call) != 1 {
			t.Errorf("EpollWaitFd does not pass its max on in %q", call)
		}
	}
	files, err := filepath.Glob("sys/linux/*.mk")
	if err != nil {
		t.Fatal(err)
	}
	callers := 0
	for _, name := range files {
		b, err := os.ReadFile(name)
		if err != nil {
			t.Fatal(err)
		}
		// A function ends at the first brace in column one.
		for _, fn := range strings.Split(strings.ReplaceAll(string(b), "\r\n", "\n"), "\n}\n") {
			calls := strings.Count(fn, " = EpollWaitFd(")
			if calls == 0 {
				if strings.Contains(fn, "EpollWaitFd(") && !strings.Contains(fn, "\nEpollWaitFd(") {
					t.Errorf("%s: a call of EpollWaitFd in a form that this test does not know", name)
				}
				continue
			}
			callers++
			for _, want := range []string{
				"var events: [EventWords]u64 = [0; EventWords]",
				"max := Trunc[uint](EvMax())",
				"evp := raw.Addr(raw.DataMut(mut events))",
			} {
				if strings.Count(fn, want) != 1 {
					t.Errorf("%s: a caller of EpollWaitFd without %q", name, want)
				}
			}
			if n := len(regexp.MustCompile(` = EpollWaitFd\([^,\n]+, evp, max, `).FindAllString(fn, -1)); n != calls {
				t.Errorf("%s: %d of %d calls of EpollWaitFd pass evp and max", name, n, calls)
			}
		}
	}
	if callers != 2 {
		t.Errorf("%d functions wait with EpollWaitFd, want EpollReap and UringWaitOn", callers)
	}
	for arch, ev := range map[string]int{"x86_64": 12, "aarch64": 16} {
		max := words * 8 / ev
		if max*ev > words*8 || max < 64 {
			t.Errorf("%s: %d events of %d bytes in %d bytes", arch, max, ev, words*8)
		}
	}
}
