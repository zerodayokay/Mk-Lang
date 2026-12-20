// Why: programs written in Mk exercise interactions between language
// constructs that must lower to valid MIR.
// What: TestChatCancelOnScopeOf, TestProcmanBindVoidElse,
// TestProcmanDestructureValue, TestOrderbookCallbackErrors.
// How: a Scope method (Cancel) on a Scope[E] borrows the Scope header, field
// 0 of Scope[E]'s layout, never the whole Scope[E] for a &Scope. A void
// expression's value is the void constant, which a binding assigns, never a
// record aggregate of void. A test and its callbacks each have their own
// error set. Each test lowers the shape with Validate on.

package lower

import "testing"

func TestChatCancelOnScopeOf(t *testing.T) {
	t.Parallel()
	l := lowerSrc(t, `error Wake

Stop(w: &Scope[Wake]) {
    w.Cancel()
}

Body(io: Io): Wake!void {
    try scope w := io.ScopeOf[Wake]() {
        Stop(&w)
        w.Cancel()
    }
}
`)
	wantIn(t, l.print("Stop"), "&(*_1).0", "Scope:Cancel")
	wantIn(t, l.print("Body"), "Stop", ".0", "Scope:Cancel")
}

func TestProcmanBindVoidElse(t *testing.T) {
	t.Parallel()
	l := lowerSrc(t, `error Full

Push(n: int): Full!void {
    if n < 0 {
        fail Full
    }
}

Keep(n: int) {
    pushed := Push(n) else { }
    _ = pushed
    q := Push(n) else { return }
    _ = q
    Assert(n == n)
}
`)
	wantIn(t, l.print("Keep"), "Push", "Push")
}

func TestProcmanDestructureValue(t *testing.T) {
	t.Parallel()
	l := lowerSrc(t, `error Bad(line: int, col: int)

Where(e: Bad, c: bool): int {
    (line, col) := match e {
        Bad(line, col) { (line, col) }
    }
    (line: a, col: b) := if c { (line: line + 1, col: col) } else { (line: 0, col: 0) }
    return a + b
}
`)
	wantIn(t, l.print("Where"), "switch", "return")
}

func TestOrderbookCallbackErrors(t *testing.T) {
	t.Parallel()
	const save = `Save(const write: fn(): OutOfMemory!void): OutOfMemory!void {
    try write()
}
`
	t.Run("fail", func(t *testing.T) {
		l := lowerSrc(t, save+`
test "handled" {
    Save(fn(): OutOfMemory!void {
        fail OutOfMemory
    }) else e {
        match e {
            OutOfMemory {}
        }
    }
}
`)
		wantIn(t, l.print(`#test("handled")`), "let _0: void", "call m.Save(", "err else")
		wantIn(t, l.print(`#test("handled")#fn0`), "let _0: OutOfMemory!void", "return fail")
	})
	t.Run("try", func(t *testing.T) {
		l := lowerSrc(t, save+`
Write(): OutOfMemory!void {}

test "translated" {
    Save(fn(): OutOfMemory!void {
        try Write()
    }) else {
        fail WriteError
    }
}
`)
		wantIn(t, l.print(`#test("translated")`), "let _0: WriteError!void", "call m.Save(", "err else", "return fail")
		wantIn(t, l.print(`#test("translated")#fn0`), "let _0: OutOfMemory!void", "return try")
	})
}
