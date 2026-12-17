// Why: the for-bind round moves an optional out of a loop body into the
// loop's head, which is outside the loop, so a break or continue inside the
// optional would leave a different loop; and a candidate the recheck rejects
// must leave no trace in the overlay, the written files or the final report.
// What: TestOverlayRestoreNotAliased, TestApplyProvenRejectedLeavesNoTrace,
// TestForBindJumpPredicate, TestCanonicalForBindLoopJumps and
// TestCanonicalRejectedCandidateNotWritten.
// How: drives overlay and applyProven directly with fake rechecks that read
// the overlay text, parses snippets for the jump predicate, and runs mk fix
// --canonical (written and dry run) over loops whose optional holds a jump,
// which a for-bind would break or silently retarget.

package driver

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/source"
	"mk/internal/syntax"
)

// TestOverlayRestoreNotAliased: a snapshot restored once must still hold
// its text after later edits, so restoring it again undoes them.
func TestOverlayRestoreNotAliased(t *testing.T) {
	t.Parallel()
	const p = "f.mk"
	ov := &overlay{files: map[string]string{p: "abc"}}
	saved := ov.snapshot()
	ov.restore(saved)
	ov.apply([]fixCand{{path: p, edits: []diag.Edit{{Span: source.Span{Start: 1, End: 2}, Text: "X"}}}})
	ov.restore(saved)
	if got := ov.files[p]; got != "abc" {
		t.Fatalf("restore after a later edit: got %q, want %q", got, "abc")
	}
}

// TestApplyProvenRejectedLeavesNoTrace: when the batch fails and bisection
// rejects candidates, the overlay holds exactly the kept edits and the
// result returned has no diagnostic of a rejected one.
func TestApplyProvenRejectedLeavesNoTrace(t *testing.T) {
	t.Parallel()
	const p = "f.mk"
	const base = "0123456789"
	ins := func(at uint32, text string) fixCand {
		return fixCand{path: p, edits: []diag.Edit{{Span: source.Span{Start: at, End: at}, Text: text}}}
	}
	for _, tc := range []struct {
		name  string
		cands []fixCand // in source order
		want  string
		kept  int
	}{
		{"one bad", []fixCand{ins(2, "BAD")}, base, 0},
		{"two bad", []fixCand{ins(2, "BAD"), ins(6, "BAD")}, base, 0},
		{"bad and good", []fixCand{ins(2, "BAD"), ins(6, "ok")}, "012345ok6789", 1},
		{"good and bad", []fixCand{ins(2, "ok"), ins(6, "BAD")}, "01ok23456789", 1},
		{"bad good bad bad", []fixCand{ins(1, "BAD"), ins(3, "ok"), ins(5, "BAD"), ins(8, "BAD")}, "012ok3456789", 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			ov := &overlay{files: map[string]string{p: base}}
			recheck := func() Result {
				var r Result
				if strings.Contains(ov.files[p], "BAD") {
					r.Report.Diags = []diag.Emitted{{Diag: &diag.Diagnostic{Code: diag.E0101}}}
				}
				return r
			}
			check := func() (Result, *Session, error) { return recheck(), nil, nil }
			probe := func() (Result, error) { return recheck(), nil }
			kept, nres, _, err := applyProven(tc.cands, ov, check, probe)
			if err != nil {
				t.Fatal(err)
			}
			if len(kept) != tc.kept {
				t.Errorf("kept %d candidates, want %d", len(kept), tc.kept)
			}
			if got := ov.files[p]; got != tc.want {
				t.Errorf("overlay after applyProven: got %q, want %q", got, tc.want)
			}
			if len(nres.Report.Diags) != 0 {
				t.Errorf("result holds %d diagnostics of rejected candidates", len(nres.Report.Diags))
			}
			if r := recheck(); len(r.Report.Diags) != 0 {
				t.Errorf("a recheck of the overlay left by applyProven reports %d diagnostics", len(r.Report.Diags))
			}
		})
	}
}

// TestForBindJumpPredicate: forBindJumps finds the break or continue in a
// for-bind candidate's optional that would target the rewritten loop.
func TestForBindJumpPredicate(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name string
		head string // the loop's label, if any, and `for`
		opt  string // the optional the bind reads
		want bool
	}{
		{"plain call", "for", "Next(mut n)", false},
		{"direct break", "for", "(Next(mut n) else break)", true},
		{"direct continue", "for", "(Next(mut n) else continue)", true},
		{"labelled break of the loop", "inner: for", "(Next(mut n) else break inner)", true},
		{"labelled continue of the loop", "inner: for", "(Next(mut n) else continue inner)", true},
		{"labelled break of an outer loop", "inner: for", "(Next(mut n) else break outer)", false},
		{"break in a nested loop's body", "for", "Pick(if c {\n            for {\n                break\n            }\n            1\n        } else {\n            2\n        })", false},
		{"continue in a nested loop's body", "for", "Pick(if c {\n            for {\n                continue\n            }\n            1\n        } else {\n            2\n        })", false},
		{"break in a nested loop's head", "for", "Pick(if c {\n            for y := (Next(mut n) else break) {\n                Use(y)\n            }\n            1\n        } else {\n            2\n        })", true},
		{"labelled break of the loop from a nested loop", "inner: for", "Pick(if c {\n            for {\n                break inner\n            }\n            1\n        } else {\n            2\n        })", true},
		{"break in an if arm", "for", "Pick(if c {\n            break\n        } else {\n            2\n        })", true},
		{"break in a function literal", "for", "Run(fn() {\n            for {\n                break\n            }\n        })", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			src := "F(var n: int, c: bool): int {\n    outer: for {\n        " + tc.head + " {\n        x := " + tc.opt + " else break\n        Use(x)\n        }\n    }\n    return 0\n}\n"
			f, ds := syntax.ParseFile(source.NewSourceMap().Add("f.mk", []byte(src)), source.NewInterner(), syntax.Options{})
			if len(ds) > 0 {
				t.Fatalf("snippet does not parse: %s at %d\n%s", ds[0].Message, ds[0].At.Start, src)
			}
			var fs *ast.ForStmt
			var ee *ast.ElseExpr
			ast.Inspect(f, func(n ast.Node) bool {
				if l, ok := n.(*ast.ForStmt); ok && ee == nil && l.Body != nil && len(l.Body.Stmts) > 0 {
					if bs, ok := l.Body.Stmts[0].(*ast.BindStmt); ok {
						if e, ok := bs.Value.(*ast.ElseExpr); ok {
							fs, ee = l, e
						}
					}
				}
				return ee == nil
			})
			if ee == nil {
				t.Fatalf("no for-bind shape in\n%s", src)
			}
			if got := forBindJumps(ee.X, fs.Label); got != tc.want {
				t.Errorf("forBindJumps = %v, want %v\n%s", got, tc.want, src)
			}
		})
	}
}

// forBindJumpPrelude declares the E!?T source the fixtures below read.
const forBindJumpPrelude = `error NetErr

Next(n: mut int): NetErr!?int {
    if *n <= 0 {
        return none
    }
    *n -= 1
    return some(*n)
}

`

// TestCanonicalForBindLoopJumps: a loop whose bind reads an optional holding
// a break or continue is never a for-bind. At top level the rewrite would not
// compile; inside an outer loop it would compile and leave the outer loop.
func TestCanonicalForBindLoopJumps(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name string
		body string
	}{
		{"top level break and continue", `    for {
        x := (Next(mut n) else break) else break
        total += x
    }
    for {
        y := (Next(mut n) else continue) else break
        total += y
    }
`},
		{"top level break alone", `    for {
        x := (Next(mut n) else break) else break
        total += x
    }
`},
		{"inside an outer loop", `    for {
        for {
            x := (Next(mut n) else break) else break
            total += x
        }
        if total > 3 {
            break
        }
    }
`},
		{"inside an outer loop with continue", `    for {
        for {
            x := (Next(mut n) else continue) else break
            total += x
            break
        }
        if total > 3 {
            break
        }
    }
`},
		{"labelled jump to the loop inside an outer loop", `    for {
        inner: for {
            x := (Next(mut n) else break inner) else break
            total += x
        }
        if total > 3 {
            break
        }
    }
`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			src := forBindJumpPrelude + "Drain(var n: int): int {\n    var total := 0\n" + tc.body + "    return total\n}\n"
			got, rounds := canonicalFix(t, src)
			if hasPhase(rounds, "for-bind") {
				t.Errorf("for-bind rewrote a loop whose optional jumps: %+v\n%s", rounds, got)
			}
			if got != src {
				t.Errorf("text changed:\n%s", got)
			}
		})
	}
}

// TestCanonicalRejectedCandidateNotWritten is the shape that wrote a broken
// file: two loops whose optional breaks, beside a kept else-jump in the same
// file. Neither loop is rewritten or reported, whether the run writes or is a
// dry run. (forBindJumps now leaves both loops, so the overlay's rejection
// path itself is pinned by the two tests above.)
func TestCanonicalRejectedCandidateNotWritten(t *testing.T) {
	t.Parallel()
	loops := `    for {
        x := (Next(mut n) else break) else break
        total += x
    }
    for {
        y := (Next(mut n) else break) else break
        total += y
    }
`
	src := forBindJumpPrelude + `MayOpt(ok: bool): ?int {
    if !ok {
        return none
    }
    return some(9)
}

Drain(var n: int, flag: bool): int {
    var total := MayOpt(flag) else {
        return 0
    }
` + loops + "    return total\n}\n"
	for _, dry := range []bool{false, true} {
		name := "written"
		if dry {
			name = "dry run"
		}
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			file := filepath.Join(t.TempDir(), "main.mk")
			if err := os.WriteFile(file, []byte(src), 0o644); err != nil {
				t.Fatal(err)
			}
			s, err := NewSession(Config{Root: file})
			if err != nil {
				t.Fatal(err)
			}
			res, err := s.Fix(FixOptions{Canonical: true, DryRun: dry})
			if err != nil {
				t.Fatal(err)
			}
			if res.Stopped != "clean" || len(res.Final.Report.Diags) != 0 {
				var msgs []string
				for _, e := range res.Final.Report.Diags {
					msgs = append(msgs, e.Diag.Code.String()+" "+e.Diag.Message)
				}
				t.Errorf("stopped %q with %d diagnostics: %v", res.Stopped, len(res.Final.Report.Diags), msgs)
			}
			if !hasPhase(res.Rounds, "else-jump") || hasPhase(res.Rounds, "for-bind") {
				t.Errorf("want an else-jump round and no for-bind round, got %+v", res.Rounds)
			}
			got, _ := os.ReadFile(file)
			if dry {
				if string(got) != src {
					t.Errorf("dry run wrote the file:\n%s", got)
				}
				return
			}
			if len(res.Files) != 1 {
				t.Errorf("files written: %v", res.Files)
			}
			wantLines(t, string(got), "    var total := MayOpt(flag) else return 0\n", loops)
		})
	}
}
