package mono

import (
	"testing"

	"mk/internal/mir"
	"mk/internal/types"
)

func TestFoldConstBoolBranches(t *testing.T) {
	t.Parallel()
	src := `
Keep[const A: bool, const B: bool](x: i32): i32 {
    var out: i32 = x
    if A {
        out = out + 10
    }
    if !A && B {
        out = out + 20
    }
    if A || B {
        out = out + 30
    }
    return out
}

Main(): i32 {
    return Keep[false, false](1) + Keep[false, true](2) + Keep[true, false](3)
}
`
	sw := newSrcWorld(t, src)
	in, ds := Collect(sw, sw.limitRoots(), Options{Target: types.X86_64Linux, Validate: true})
	if len(ds) != 0 {
		t.Fatalf("unexpected diags: %v", ds)
	}
	id, ok := sw.items.ByKey(types.KeyFromString("m.Keep"))
	if !ok {
		t.Fatal("missing m.Keep")
	}
	insts := instancesOf(in, id)
	if len(insts) != 3 {
		t.Fatalf("got %d Keep instances, want 3", len(insts))
	}
	for _, ins := range insts {
		for bi := range ins.Body.Blocks {
			if ins.Body.Blocks[bi].Term.Kind == mir.TermSwitch {
				t.Fatalf("instance %s still has an unfolded TermSwitch in bb%d: %+v", ins.Name, bi, ins.Body.Blocks[bi].Term)
			}
		}
	}
}

func TestFoldShortCircuitRuntimeAndConstBool(t *testing.T) {
	t.Parallel()
	src := `
DeadMarker(): i32 {
    return 999
}

Guard[const Enabled: bool](x: i32): i32 {
    var out: i32 = x
    if x == 0 && Enabled {
        out = DeadMarker()
    }
    return out
}

Main(): i32 {
    return Guard[false](1)
}
`
	sw := newSrcWorld(t, src)
	in, ds := Collect(sw, sw.limitRoots(), Options{Target: types.X86_64Linux, Validate: true})
	if len(ds) != 0 {
		t.Fatalf("unexpected diags: %v", ds)
	}
	id, ok := sw.items.ByKey(types.KeyFromString("m.Guard"))
	if !ok {
		t.Fatal("missing m.Guard")
	}
	deadID, ok := sw.items.ByKey(types.KeyFromString("m.DeadMarker"))
	if !ok {
		t.Fatal("missing m.DeadMarker")
	}
	insts := instancesOf(in, id)
	if len(insts) != 1 {
		t.Fatalf("got %d Guard instances, want 1", len(insts))
	}
	// Reachable blocks of Guard[false] must not call DeadMarker.
	b := insts[0].Body
	seen := make([]bool, len(b.Blocks))
	queue := []mir.BlockID{mir.EntryBlock}
	seen[mir.EntryBlock] = true
	for len(queue) > 0 {
		bid := queue[0]
		queue = queue[1:]
		tm := &b.Blocks[bid].Term
		if (tm.Kind == mir.TermCall || tm.Kind == mir.TermTailCall) && tm.Callee.Kind == mir.CallDirect && tm.Callee.Fn.Item == deadID {
			t.Fatalf("DeadMarker call survived inside `if x == 0 && false` in bb%d", bid)
		}
		push := func(nb mir.BlockID) {
			if nb != mir.NoBlock && int(nb) < len(b.Blocks) && !seen[nb] {
				seen[nb] = true
				queue = append(queue, nb)
			}
		}
		switch tm.Kind {
		case mir.TermGoto:
			push(tm.Target)
		case mir.TermSwitch:
			for ci := tm.Cases.Start; ci < tm.Cases.End(); ci++ {
				push(b.Cases[ci].Target)
			}
			push(tm.Default)
		case mir.TermCall:
			push(tm.Target)
		}
	}
}
