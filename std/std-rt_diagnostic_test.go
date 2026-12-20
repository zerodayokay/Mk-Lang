// Why: a supervisor needs the final diagnostic even when a worker exits
// without normal shutdown. The test runner itself must keep running.
// What: TestRtDiagnosticExit checks both streams and the child status.
// How: build an isolated child in each profile. Its two direct writes must
// reach stderr in order. A deferred write would reveal an ordinary return.

package std

import "testing"

func TestRtDiagnosticExit(t *testing.T) {
	const program = `import std.runtime

export Main(sys: &System) {
    _ = sys
    defer runtime.FaultWriteStderr("ordinary return\n".AsBytes())
    runtime.FaultWriteStderr("worker ".AsBytes())
    runtime.FaultWriteStderr("unavailable\n".AsBytes())
    runtime.FaultExit(73)
}
`
	for _, flags := range [][]string{nil, {"--release"}} {
		exe := buildNative(t, nil, program, flags...)
		r := runNative(t, exe, "")
		wantRun(t, r, 73, "")
		if r.stderr != "worker unavailable\n" {
			t.Errorf("diagnostic %v: stderr %q", flags, r.stderr)
		}
	}
}
