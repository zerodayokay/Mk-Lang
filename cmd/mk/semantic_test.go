// Why: a CI policy must fail when the proof is incomplete, including indirect calls.
// What: exercise the opt-in requirements and the information-only forms.
// How: check command exit codes and JSON facts for a standalone package.
package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestSemanticCommands(t *testing.T) {
	f := filepath.Join(t.TempDir(), "q.mk")
	const text = `Slot(): int {
    return 7
}

Compact() {}

Stale(): int {
    saved := Slot()
    Compact()
    return saved
}

Hook(cb: fn()) {
    cb()
}
`
	if err := os.WriteFile(f, []byte(text), 0644); err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct {
		args   string
		status int
		want   string
	}{
		{"effects Slot --require noalloc,nosuspend", 0, `"status":"absent"`},
		{"effects Hook", 0, `"status":"unknown"`},
		{"effects Hook --require noalloc", 1, `"status":"unknown"`},
		{"effects Hook --require nocallback", 1, `"status":"possible"`},
		{"effects Slot --require typo", 2, "unknown requirement"},
		{"validity Stale Slot Compact", 0, `"holder":"saved"`},
		{"validity Stale Slot Compact --strict", 1, `"holder":"saved"`},
		{"validity Hook Slot Compact --strict", 1, `"unresolved"`},
		{"validity Slot Slot Compact --strict", 0, `"stale":[]`},
		{"validity Slot typo Compact", 1, "unknown policy function"},
	} {
		args := append([]string{"query", "--root", f, "--json"}, strings.Fields(c.args)...)
		status, out, stderr := mk(args...)
		if status != c.status || !strings.Contains(out+stderr, c.want) {
			t.Errorf("%s: status %d %s %s", c.args, status, out, stderr)
		}
	}
}
