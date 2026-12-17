// Why: a loop's head runs before the loop starts, so a break or continue in
// it cannot name the loop itself; when resolve let it, check found no loop to
// target and lower stopped with an internal error.
// What: TestLoopHeadOwnLabel.
// How: checks small files whose labelled loop names its own label from its
// head, in each head form, at top level and inside an outer loop, and pins
// the exact diagnostics: E0201 for the label (E0101 first at top level), the
// duplicate-label rule unchanged, and never E0000.

package driver

import (
	"slices"
	"testing"

	"mk/internal/diag"
)

// loopHeadPrelude declares the error sources the fixtures below read.
const loopHeadPrelude = `error NetErr

Next(n: mut int): NetErr!?int {
    if *n <= 0 {
        return none
    }
    *n -= 1
    return some(*n)
}

Step(n: mut int): NetErr!int {
    *n -= 1
    return *n
}

`

// TestLoopHeadOwnLabel: `break inner` or `continue inner` in the head of
// `inner: for` names no enclosing loop (E0201), whatever the head's form.
// At top level the parser's E0101 (a jump outside any loop) comes first.
// Inside an outer loop labelled `inner` the head's jump names that outer
// loop, and the inner label is only the duplicate it always was.
func TestLoopHeadOwnLabel(t *testing.T) {
	t.Parallel()
	const unknown = "no enclosing loop is labeled `inner`"
	for _, tc := range []struct {
		name  string
		body  string
		codes []diag.Code
		msg   string // a message one diagnostic must carry, if any
	}{
		{"bind head break, top level", `    inner: for x := (Next(mut n) else break inner) {
        total += x
    }
`, []diag.Code{diag.E0101}, ""},
		{"bind head continue, top level", `    inner: for x := (Next(mut n) else continue inner) {
        total += x
    }
`, []diag.Code{diag.E0101}, ""},
		{"bind head break, in an outer loop", `    for {
        inner: for x := (Next(mut n) else break inner) {
            total += x
        }
        break
    }
`, []diag.Code{diag.E0201}, unknown},
		{"bind head continue, in an outer loop", `    for {
        inner: for x := (Next(mut n) else continue inner) {
            total += x
        }
        break
    }
`, []diag.Code{diag.E0201}, unknown},
		{"condition head break, in an outer loop", `    for {
        inner: for (Step(mut n) else break inner) > 0 {
            total += 1
        }
        break
    }
`, []diag.Code{diag.E0201}, unknown},
		{"condition head continue, in an outer loop", `    for {
        inner: for (Step(mut n) else continue inner) > 0 {
            total += 1
        }
        break
    }
`, []diag.Code{diag.E0201}, unknown},
		{"range head break, in an outer loop", `    for {
        inner: for i in 0..(Step(mut n) else break inner) {
            total += i
        }
        break
    }
`, []diag.Code{diag.E0201}, unknown},
		{"range head continue, in an outer loop", `    for {
        inner: for i in 0..(Step(mut n) else continue inner) {
            total += i
        }
        break
    }
`, []diag.Code{diag.E0201}, unknown},
		{"head names an outer loop of the same label", `    inner: for {
        inner: for x := (Next(mut n) else break inner) {
            total += x
        }
        break
    }
`, []diag.Code{diag.E0206}, ""},
		{"head names the outer loop", `    outer: for {
        inner: for x := (Next(mut n) else break outer) {
            total += x
        }
        break
    }
`, nil, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			src := loopHeadPrelude + "Drain(var n: int): int {\n    var total := 0\n" + tc.body + "    return total\n}\n"
			r := checkText(t, src)
			var codes []diag.Code
			found := tc.msg == ""
			for _, e := range r.Report.Diags {
				codes = append(codes, e.Diag.Code)
				if e.Diag.Message == tc.msg {
					found = true
				}
			}
			if !slices.Equal(codes, tc.codes) {
				t.Errorf("codes %v, want %v\n%s", codes, tc.codes, diagLines(r))
			}
			if !found {
				t.Errorf("no diagnostic says %q\n%s", tc.msg, diagLines(r))
			}
		})
	}
}
