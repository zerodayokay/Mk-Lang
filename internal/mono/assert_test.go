// Why: a failing Assert reports in dev through std.rt's hooks, and leaves
// nothing of them in release.
//
// What: TestAssertHooksPerProfile.
//
// How: one body with a comparison of ints, which have a Format, and one of
// bools, which here have none, collected per profile.

package mono

import (
	"testing"

	"mk/internal/mir"
	"mk/internal/types"
)

func TestAssertHooksPerProfile(t *testing.T) {
	w := newWorld()
	rt := w.items.AddModule(&types.Module{Path: "std.rt"})
	hook := func(name string, generics int, params ...types.TypeID) types.ItemID {
		id := w.items.AddItem(&types.Item{Module: rt, Key: types.ItemKey("std.rt", name), Name: w.in.Intern(name), Kind: types.KindFunc})
		sig := types.Signature{Item: id, Result: types.Void}
		for range generics {
			sig.Generics = append(sig.Generics, types.GenericParam{})
		}
		for _, p := range params {
			sig.Params = append(sig.Params, types.Param{Type: p})
		}
		w.items.Get(id).Decl = &types.FuncDecl{Sig: sig}
		w.body(id).ret()
		return id
	}
	side := w.tab.Ref(w.tab.Param(0))
	hook("AssertText", 0, types.Int, types.Int)
	sides := hook("AssertSides", 1, types.Int, types.Int, side, side)
	format := w.items.AddItem(&types.Item{Module: w.mod, Key: types.ItemKey("m", "Format"), Name: w.in.Intern("Format"), Kind: types.KindInterface})
	w.items.Get(format).Decl = &types.InterfaceDecl{}
	w.impls[implKey{format, 0, types.Int}] = w.leaf("FormatInt")

	fail := func(name string, of types.TypeID) types.ItemID {
		f := w.fn(name, 0, nil, types.Void)
		b := w.body(f)
		v, ref := b.temp(of), b.temp(w.tab.Ref(of))
		b.assign(v, mir.Rvalue{Kind: mir.RvUse, A: mir.Imm(of, 1)})
		b.assign(ref, mir.Rvalue{Kind: mir.RvRef, Borrow: mir.Shared, Place: b.b.Place(v), Type: w.tab.Ref(of)})
		b.call(sides, []types.GenericArg{ty(of)}, b.temp(types.Void), arg(mir.Imm(types.Int, 0)), arg(mir.Imm(types.Int, 0)),
			arg(copyOf(b.b, ref)), arg(copyOf(b.b, ref)))
		b.b.Blocks[b.cur].Term = mir.Terminator{Kind: mir.TermPanic, Panic: types.PanicAssert, Span: b.b.AddSpan(w.span())}
		return f
	}
	ints, bools := fail("Ints", types.Int), fail("Bools", types.Bool)
	known := &types.KnownItems{Format: format}
	for _, prof := range []types.Profile{types.Dev, types.Checked, types.Release} {
		in, _ := w.collect(t, Options{Profile: prof, Known: known}, Root{Kind: RootMain, Item: ints}, Root{Kind: RootMain, Item: bools})
		for _, tc := range []struct {
			fn, callee string
			args       uint32
		}{{"m.Ints", "std.rt.AssertSides", 4}, {"m.Bools", "std.rt.AssertText", 2}} {
			b := w.inst(t, in, tc.fn).Body
			printed := (&mir.Printer{Types: w.tab, Items: w.items}).Print(b)
			head := b.Blocks[0]
			if prof == types.Release {
				if len(head.Stmts) != 0 || head.Term.Kind != mir.TermGoto || b.Blocks[head.Term.Target].Term.Kind != mir.TermPanic {
					t.Errorf("release %s:\n%s", tc.fn, printed)
				}
				continue
			}
			if head.Term.Kind != mir.TermCall || w.items.Get(head.Term.Callee.Fn.Item).Key.String() != tc.callee || head.Term.Args.Len != tc.args ||
				b.Blocks[head.Term.Target].Term.Kind != mir.TermUnreachable {
				t.Errorf("%s %s:\n%s", prof, tc.fn, printed)
			}
		}
		if prof == types.Release && len(in.List) != 2 {
			t.Errorf("release collected the hooks:\n%s", summary(in))
		}
	}
	if w.bodies[ints].Blocks[1].Term.Kind != mir.TermPanic {
		t.Error("the generic body itself was changed")
	}
}
