// Why: policy checks must agree with the checked program on every path.
// What: regression cases for inferred loans, multiple stores, transitive effects and stale reads.
// How: query one checked session, then compare generator results on cold and warm sessions.
package driver

import (
	"path/filepath"
	"strings"
	"testing"
)

func TestSemanticQueries(t *testing.T) {
	dir := testPkg(t, map[string]string{"q.mk": `export struct Pair {
    export first: &int
    export second: &int
}

Split(a: &int, b: &int): Pair {
    return Pair(first: a, second: b)
}

export Keep(left: mut &int, right: mut &int, n: &int into left, right) {
    *left = n
    *right = n
}

Pause(io: Io) {
    io.Yield() else {}
}

Deferred(io: Io) {
    defer Pause(io)
}

Indirect(fnval: fn()) {
    fnval()
}

Slot(): int {
    return 0
}

Compact() {}

Move() {
    Compact()
}

Backedge(n: int): int {
    saved := Slot()
    var total := 0
    for _ in 0..n {
        total += saved
        Move()
    }
    return total
}

AfterBranch(flag: bool): int {
    x := Slot()
    y := x + 1
    if flag {
        Compact()
    }
    return y
}

Refresh(): int {
    var x := Slot()
    Compact()
    x = Slot()
    return x
}

Pick(a: &int, b: &int): &int {
    _ = b
    return a
}

Caller(): int {
    a := 1
    b := 2
    r := Pick(&a, &b)
    return *r
}

struct Entry {
    slot: int
    kind: int
}

ReadKind(): int {
    e := Entry(slot: Slot(), kind: 0)
    Compact()
    return e.kind
}

ReadSlot(): int {
    e := Entry(slot: Slot(), kind: 0)
    Move()
    return e.slot
}
`})
	s, err := NewSession(Config{Root: filepath.Join(dir, "q.mk")})
	if err != nil {
		t.Fatal(err)
	}
	if res := s.Check(); ExitStatus(res.Report) != 0 {
		t.Fatal(diagLines(res))
	}
	ask := func(q string, args ...string) *QueryAnswer {
		t.Helper()
		a, err := s.QueryChecked(q, args)
		if err != nil || a == nil || !a.Found {
			t.Fatalf("%s %v: %v %+v", q, args, err, a)
		}
		return a
	}
	flow := ask("publish", "Split").Flow
	if flow.Mode != "inferred" || !strings.HasSuffix(flow.Preview, "from (first: a, second: b)") || !strings.HasSuffix(flow.Wider, "from a, b") {
		t.Fatal(flow)
	}
	if strings.Contains(ask("sig", "Split").Text(), "export Split") {
		t.Fatal("preview mutated signature")
	}
	answerHas(t, ask("sig", "Keep"), "into left, right")
	if f := ask("flows", "Keep").Flow; len(f.Edges) != 2 || f.Edges[1].Destination != "right" {
		t.Fatal(f)
	}
	answerHas(t, ask("effects", "Deferred"), "suspend possible", "Pause", "Io.Yield")
	answerHas(t, ask("effects", "Indirect"), "suspend unknown", "callback possible")
	answerHas(t, ask("effects", "Slot"), "suspend absent", "alloc absent", "panic absent")
	answerHas(t, ask("effects", "Backedge"), "panic possible")
	answerHas(t, ask("allocs", "Alloc.Bytes"), "allocator table")
	for _, name := range []string{"Backedge", "AfterBranch", "Refresh"} {
		a := ask("validity", name, "Slot", "Compact")
		if (len(a.Validity.Stale) == 0) != (name == "Refresh") || len(a.Validity.Unresolved) > 0 {
			t.Errorf("%s: %s", name, a.JSON())
		}
	}
	answerHas(t, ask("flows", "Pick"), "result from a")
	if a := ask("validity", "ReadKind", "Slot", "Compact"); len(a.Validity.Stale) != 0 {
		t.Error(a.Text())
	}
	answerHas(t, ask("validity", "ReadSlot", "Slot", "Compact,Move"), "e.slot from")
	if a := ask("why-live", "Caller", "72"); strings.Contains(a.Text(), "&b (") || !strings.Contains(a.Text(), "&a (") {
		t.Fatal(a.Text())
	}
}

func TestAPIDiffMultipleDestinations(t *testing.T) {
	const before = `export Keep(left: mut &int, right: mut &int, n: &int into left) {
    *left = n
    _ = right
}
`
	after := strings.Replace(before, "into left", "into left, right", 1)
	if diff := apiDiffFiles(t, before, after); diff.ExitStatus() != 1 || !strings.Contains(diff.Text(), "into left, right") {
		t.Fatal(diff.Text())
	}
}

func TestGenerationQueries(t *testing.T) {
	dir := testPkg(t, map[string]string{"q.mk": `import std.cli

struct Flags {
    export quiet: bool
}

gen cli.Args(Flags)

const Answer: int = 6 * 7
`})
	for range 2 {
		expand := queryOne(t, dir, "expand")
		if len(expand.Comptime.Files) != 1 || !strings.Contains(expand.Text(), "Flags.Parse(") {
			t.Fatal(expand.Text())
		}
		if queryOne(t, dir, "expand", "main").Text() != expand.Text() || queryOne(t, dir, "expand", "absent").Found {
			t.Fatal("module selection")
		}
		for _, name := range []string{"Flags.Parse", "cli.Args"} {
			g := queryOne(t, dir, "generated-by", name)
			answerHas(t, g, "std.cli.Args", "main.Flags.Parse", "q.mk:7:1", "emitted at")
			generated := g.Comptime.Generated[0]
			totals := g.Comptime.Totals
			if totals == nil || totals.Functions == 0 || totals.Steps == 0 || len(g.Comptime.Evaluations) != 1 || totals.Steps != g.Comptime.Evaluations[0].Steps || totals.MIRTextBytes == 0 {
				t.Fatalf("bad totals %+v: %s", totals, g.JSON())
			}
			if generated.MIROps == 0 || len(generated.Origins) == 0 {
				t.Fatal(generated)
			}
		}
		cost := queryOne(t, dir, "comptime-cost")
		answerHas(t, cost, "std.cli.Args", "main.Answer")
		if e := cost.Comptime.Evaluations[0]; !e.Generator || e.Steps == 0 || e.Fuel == 0 || len(e.Inputs) == 0 {
			t.Fatal(e)
		}
	}
}

func TestInspectObjectBodies(t *testing.T) {
	data := []byte(`0000 <mk.main.Test>:
 0: ff d0   callq *%rax
 2: 90      nop
 3: c3      retq
 4: 90      nop
0005 <mk.main.Test$pnone>:
 5: ff e0   jmpq *%rax
`)
	bodies := decodeBodies(data)
	if len(bodies) != 2 || bodies[0].Bytes != 4 || bodies[0].Instructions != 3 || bodies[0].Indirect != 1 || bodies[1].Bytes != 2 || bodies[1].IndirectJumps != 1 {
		t.Fatal(bodies)
	}
}
