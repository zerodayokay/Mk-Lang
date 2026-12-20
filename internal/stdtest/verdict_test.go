// Why: a child can return normally and still fail ExpectPanic.
// What: check the standard library runner's failure and skip decisions.
// How: combine the driver's recorded results with exit tags and first lines.

package stdtest

import (
	"strings"
	"testing"

	"mk/internal/diag"
	"mk/internal/driver"
)

func TestStdBlockVerdicts(t *testing.T) {
	const want = "absent [exit 101: bounds]"
	for _, row := range []struct {
		name            string
		tc              driver.TestCase
		failed, skipped bool
	}{
		{"returned", driver.TestCase{Result: "pass"}, false, false},
		{"expected panic", driver.TestCase{Result: "pass", Status: 101}, false, false},
		{"unexpected panic", driver.TestCase{Result: "panic", Status: 101}, true, false},
		{"missing panic", driver.TestCase{Result: "fail", Detail: "wanted a panic"}, true, false},
		{"platform skip", driver.TestCase{Result: "pass", Name: want, Output: "\r\nskip: unavailable\r\n"}, false, true},
		{"failed before skip", driver.TestCase{Result: "fail", Detail: "wanted a panic", Output: "skip: unavailable\n"}, true, false},
		{"late skip", driver.TestCase{Result: "pass", Output: "running\nskip: late\n"}, false, false},
		{"no reason", driver.TestCase{Result: "pass", Output: "skip: \n"}, false, false},
		{"tagged", driver.TestCase{Name: want, Result: "panic", Status: 101, Output: "panic: bounds"}, false, false},
		{"tagged expectation", driver.TestCase{Name: want, Result: "pass", Status: 101, Output: "panic: bounds"}, false, false},
		{"wrong panic", driver.TestCase{Name: want, Result: "fail", Status: 101, Output: "panic: bounds", Detail: "wanted assert"}, true, false},
		{"missing text", driver.TestCase{Name: want, Result: "panic", Status: 101}, true, false},
		{"wrong status", driver.TestCase{Name: want, Result: "pass", Output: "bounds"}, true, false},
		{"explicit zero", driver.TestCase{Name: "ok [exit 0: ]", Result: "fail", Detail: "wanted panic"}, true, false},
		{"leak", driver.TestCase{Result: "leak", Status: 102}, true, false},
		{"timed out", driver.TestCase{Result: "timeout", Status: -1}, true, false},
	} {
		t.Run(row.name, func(t *testing.T) {
			skip, why := stdVerdict(row.tc)
			if (skip != "") != row.skipped {
				t.Fatalf("skip = %q, want %v", skip, row.skipped)
			}
			if (why != "") != row.failed || !strings.Contains(why, row.tc.Detail) {
				t.Errorf("failure = %q, want failed %v with detail %q", why, row.failed, row.tc.Detail)
			}
		})
	}
}

func TestStdMissingLLVM(t *testing.T) {
	d := diag.Toolchain("llvm", "", "", "no usable LLVM toolchain: no usable LLVM: clang not found")
	r := diag.Report{Diags: []diag.Emitted{{Diag: d}}}
	if !missingLLVM(r) {
		t.Fatal("missing tools should be reported as unavailable")
	}
	r.Omitted = 1
	if missingLLVM(r) {
		t.Fatal("missing tools must not hide other diagnostics")
	}
	r.Omitted = 0
	for _, msg := range []string{"LLVM verification failed", "no usable LLVM toolchain: clang is LLVM 20"} {
		d.Message = msg
		if missingLLVM(r) {
			t.Errorf("treated %q as missing tools", msg)
		}
	}
}
