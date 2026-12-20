// Why: a test's result must carry every error that can leave the test,
// including errors from scope joins and individual fields-loop copies.
// What: TestScopeErrorsInTests and TestFieldsErrorsInTests.
// How: lower each unit with MIR validation and check its return place
// and error edges, including those of separately checked callbacks.

package lower

import "testing"

func TestScopeErrorsInTests(t *testing.T) {
	t.Parallel()
	t.Run("scope alone", func(t *testing.T) {
		l := lowerSrc(t, `test "scope" {
    io := Io()
    try scope s := io.ScopeOf[OutOfMemory]() {
        s.Cancel()
    }
}
`)
		wantIn(t, l.print(`#test("scope")`), "let _0: OutOfMemory!void", "join _", "Discriminant", "return try")
	})
	t.Run("other sites", func(t *testing.T) {
		l := lowerSrc(t, `Work(): OutOfMemory!void {}
Write(): WriteError!void {}
test "mixed" {
    io := Io()
    try scope s := io.ScopeOf[OutOfMemory]() {
        s.go Work()
        try Write()
    }
}
`)
		f := l.print(`#test("mixed")`)
		wantIn(t, f, "let _0: OutOfMemory|WriteError!void", "call m.Write(", "err try")
		wantIn(t, f, "join _", "Discriminant", "return try")
	})
	t.Run("handled callback", func(t *testing.T) {
		l := lowerSrc(t, `Run(const f: fn(): OutOfMemory!void): OutOfMemory!void {
    try f()
}
test "handled" {
    Run(fn(): OutOfMemory!void {
        io := Io()
        try scope s := io.ScopeOf[OutOfMemory]() {
            s.Cancel()
        }
    }) else {}
}
`)
		wantIn(t, l.print(`#test("handled")`), "let _0: void", "call m.Run(", "err else")
		wantIn(t, l.print(`#test("handled")#fn0`), "let _0: OutOfMemory!void", "join _", "Discriminant", "return try")
	})
}

func TestFieldsErrorsInTests(t *testing.T) {
	t.Parallel()
	t.Run("blank bindings", func(t *testing.T) {
		l := lowerSrc(t, `Write(): OutOfMemory!void {}
test "fields" {
    r := (x: 1, y: 2)
    for _, _ in fields(&r) {
        try Write()
    }
}
`)
		wantIn(t, l.print(`#test("fields")`), "let _0: OutOfMemory!void", "call m.Write(", "err try", "call m.Write(", "err try")
	})
	t.Run("nested copies", func(t *testing.T) {
		l := lowerSrc(t, `struct A {}
struct B {}
A.Write(&self): OutOfMemory!void {}
B.Write(&self): WriteError!void {}
test "nested" {
    r := (x: (a: A()), y: (b: B()))
    for _, row in fields(&r) {
        for _, v in fields(&row) {
            try v.Write()
        }
    }
}
`)
		wantIn(t, l.print(`#test("nested")`), "let _0: OutOfMemory|WriteError!void", "A:Write", "err try", "B:Write", "err try")
	})
	t.Run("fail", func(t *testing.T) {
		l := lowerSrc(t, `test "fail" {
    r := (x: OutOfMemory, y: WriteError)
    for name, e in fields(&r) {
        if name.Len() > 0 {
            fail *e
        }
    }
}
`)
		wantIn(t, l.print(`#test("fail")`), "let _0: OutOfMemory|WriteError!void", "return fail")
	})
	t.Run("empty", func(t *testing.T) {
		l := lowerSrc(t, `Write(): OutOfMemory!void {}
test "empty" {
    r := ()
    for _, _ in fields(&r) {
        try Write()
    }
}
`)
		wantIn(t, l.print(`#test("empty")`), "let _0: void", "return")
	})
	t.Run("handled callback", func(t *testing.T) {
		l := lowerSrc(t, `Run(const f: fn(): OutOfMemory!void): OutOfMemory!void {
    try f()
}
test "handled" {
    r := (x: 1, y: 2)
    for _, _ in fields(&r) {
        Run(fn(): OutOfMemory!void {
            fail OutOfMemory
        }) else {}
    }
}
`)
		wantIn(t, l.print(`#test("handled")`), "let _0: void", "call m.Run(", "err else", "call m.Run(", "err else")
		wantIn(t, l.print(`#test("handled")#fn0`), "let _0: OutOfMemory!void", "return fail")
	})
}
