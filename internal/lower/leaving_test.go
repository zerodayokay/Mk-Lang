// Why: every way out of a block runs that block's cleanups, and a block with
// many ways out shares one copy of them, reached through a dispatcher. A
// dispatcher or a loop's exit that lower forgets to finish ends the program
// at run time, on an edge the source leaves by.
//
// What: TestLeaving_EveryWayIsFinished and TestLeaving_LoopInsideCleanup.
//
// How: one function is built from source for every combination of a way out
// (return, fail, try, break, continue, an error that leaves try scope), a
// scope form around it, a cleanup form and a number of further exits, below
// and above the number from which cleanups are shared. None of the sources
// can reach an unreachable statement, so no block that ends in one may be
// reachable from the entry.

package lower

import (
	"fmt"
	"strings"
	"testing"

	"mk/internal/mir"
)

// reachableDeadEnds are the blocks of b that end in TermUnreachable and that
// the entry block reaches.
func reachableDeadEnds(b *mir.Body) []mir.BlockID {
	seen := make([]bool, len(b.Blocks))
	seen[0] = true
	work, buf := []mir.BlockID{0}, []mir.BlockID(nil)
	var dead []mir.BlockID
	for len(work) > 0 {
		id := work[len(work)-1]
		work = work[:len(work)-1]
		if b.Blocks[id].Term.Kind == mir.TermUnreachable {
			dead = append(dead, id)
		}
		buf = b.Successors(id, buf[:0])
		for _, s := range buf {
			if !seen[s] {
				seen[s] = true
				work = append(work, s)
			}
		}
	}
	return dead
}

func wantNoDeadEnd(t *testing.T, src string) {
	t.Helper()
	l := lowerSrc(t, src)
	if dead := reachableDeadEnds(l.body("Run")); len(dead) > 0 {
		t.Errorf("blocks %v end in unreachable and are reached:\n%s\n%s", dead, src, l.print("Run"))
	}
}

const leavingHead = `error E
error D
Work(): E!void {}
Tick(n: int): D!int { return n }
Log() {}
`

func TestLeaving_EveryWayIsFinished(t *testing.T) {
	t.Parallel()
	ways := map[string]string{
		"fall":     "Log()",
		"return":   "if n == 50 { return 50 }",
		"fail":     "if n == 51 { fail D }",
		"try":      "_ = try Tick(n)",
		"break":    "if n == 52 { break }",
		"continue": "if n == 53 { continue }",
	}
	forms := map[string]string{
		"none":      "%s",
		"scope":     "scope s := io.Scope() { s.go Log()\n%s }",
		"try scope": "try scope s := io.ScopeOf[E]() { s.go Work()\n%s }",
		"nested":    "try scope s := io.ScopeOf[E]() { defer Log()\ns.go Work()\ntry scope r := io.ScopeOf[E]() { onerr Log()\nr.go Work()\n%s } }",
	}
	cleanups := map[string]string{
		"defer":       "defer Log()\n",
		"onerr":       "onerr Log()\n",
		"defer onerr": "defer Log()\nonerr Log()\n",
	}
	for way, leave := range ways {
		for form, around := range forms {
			for cleanup, first := range cleanups {
				for _, more := range []int{0, 3, 5, 6, 9} {
					var body strings.Builder
					fmt.Fprintf(&body, around, leave)
					body.WriteByte('\n')
					for k := range more {
						fmt.Fprintf(&body, "if n == %d { return %d }\n", k, k)
					}
					// The cleanups stand in the function, in the loop, and in both.
					for place, src := range map[string]string{
						"function": first + "for _ in 0..n {\n" + body.String() + "}\nreturn 0\n",
						"loop":     "for _ in 0..n {\n" + first + body.String() + "}\nreturn 0\n",
						"both":     first + "for _ in 0..n {\n" + first + body.String() + "}\nreturn 0\n",
					} {
						t.Run(fmt.Sprintf("%s/%s/%s/%s/%d", way, form, cleanup, place, more), func(t *testing.T) {
							wantNoDeadEnd(t, leavingHead+"Run(io: Io, n: int): E|D!int {\n"+src+"}\n")
						})
					}
				}
			}
		}
	}
	// The error of a try scope is the first way out that shares the cleanups
	// made since `v`: the try before it belongs to another group.
	wantNoDeadEnd(t, leavingHead+`Run(io: Io, n: int): E|D!int {
	defer Log()
	defer Log()
	_ = try Tick(n)
	v := try Tick(1)
	try scope s := io.ScopeOf[E]() {
		s.go Work()
	}
	return v
}
`)
}

// TestLeaving_LoopInsideCleanup: a cleanup that holds a loop is lowered while
// the jump that runs it is still being built, at every depth of loops. Each
// loop is left at one place only, so that place alone makes its exit reached.
func TestLeaving_LoopInsideCleanup(t *testing.T) {
	t.Parallel()
	const cleanup = "defer { for _ in 0..3 { Log() } }\n"
	for depth := 1; depth <= 9; depth++ {
		for name, leave := range map[string][2]string{
			"each loop":      {"if n == 1 { break }\n", "break\n"},
			"the outermost":  {"if n == 1 { break a0 }\n", ""},
			"after continue": {"if n == 1 { continue }\nbreak\n", "break\n"},
		} {
			var b strings.Builder
			for d := range depth {
				fmt.Fprintf(&b, "a%d: for {\n%s", d, cleanup)
			}
			b.WriteString(leave[0] + "}\n")
			for range depth - 1 {
				b.WriteString(leave[1] + "}\n")
			}
			t.Run(fmt.Sprintf("%s/%d", name, depth), func(t *testing.T) {
				wantNoDeadEnd(t, leavingHead+"Run(n: int): int {\n"+b.String()+"Log()\nreturn 7\n}\n")
			})
		}
	}
	// A loop over fields is lowered once per field: only the continue of the
	// first copy reaches the second.
	wantNoDeadEnd(t, leavingHead+`struct Two {
	a: int
	b: int
}
Run(n: int, x: &Two): int {
	for _, v in fields(&*x) {
		defer { for _ in 0..3 { Log() } }
		if n == *v { continue }
		return 1
	}
	Log()
	return 7
}
`)
}
