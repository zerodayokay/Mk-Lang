// Why: after Reset or Trim, the same storage can reach a saved offset
// again. A mark from before the reset must still fail.
// What: TestArenaMarkGeneration checks stale, foreign and live marks.
// How: run each case in its own process so the expected panic can be
// distinguished from a different failure or a successful rewind.

package std

import (
	"strings"
	"testing"
)

const arenaMarkProgram = `export Main(sys: &System) {
    var a := Arena.New(sys.heap) else { return }
    defer a.Free()
    mode := sys.args[1]
    if mode != "empty" {
        _ = a.Slice[u8](64) else { return }
    }
    if mode == "aligned" {
        _ = a.SliceAligned[u8](128, 64) else { return }
    }
    mark := a.Mark()
    if mode == "trim" {
        _ = a.Slice[u8](8192) else { return }
        a.Trim()
    } else if mode == "other" {
        var b := Arena.New(sys.heap) else { return }
        defer b.Free()
        b.Rewind(mark)
        return
    } else {
        a.Reset()
    }
    _ = a.Slice[u8](256) else { return }
    if mode == "aligned" {
        _ = a.SliceAligned[u8](256, 64) else { return }
    }
    if mode == "live" {
        inner := a.Mark()
        _ = a.Slice[u8](8192) else { return }
        a.Rewind(inner)
    } else {
        a.Rewind(mark)
    }
    var out := sys.Stdout()
    Print(mut out, "rewound\n") else { return }
    out.Flush() else { return }
}
`

func TestArenaMarkGeneration(t *testing.T) {
	t.Parallel()
	for _, flags := range [][]string{nil, {"--release"}} {
		exe := buildNative(t, nil, arenaMarkProgram, flags...)
		wantRun(t, runNative(t, exe, "", "live"), 0, "rewound\n")
		for _, mode := range []string{"reset", "empty", "aligned", "trim", "other"} {
			r := runNative(t, exe, "", mode)
			msg := "Arena.Rewind: stale or invalid mark"
			if mode == "other" {
				msg = "Arena.Rewind: mark belongs to a different arena"
			}
			if r.code != 101 || r.stdout != "" || !strings.Contains(r.stderr, msg) {
				t.Errorf("%v %s: exit %d, stdout %q, stderr %q, want panic %q", flags, mode, r.code, r.stdout, r.stderr, msg)
			}
		}
	}
}
