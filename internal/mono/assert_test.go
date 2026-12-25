// Why: a failing Assert reports in dev through std.rt's hooks, and leaves
// nothing of them in release.
//
// What: TestAssertHooksPerProfile and TestHookSite.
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

// TestHookSite: lower leaves the Site of a hook call empty, and an instance
// holds the position the call's span has now, so an edit that moves a cached
// body moves its report. The cached body itself stays as it is.
func TestHookSite(t *testing.T) {
	w := newWorld()
	rt := w.items.AddModule(&types.Module{Path: "std.rt"})
	item := func(name string, k types.ItemKind, d types.Decl) types.ItemID {
		return w.items.AddItem(&types.Item{Module: rt, Key: types.ItemKey("std.rt", name), Name: w.in.Intern(name), Kind: k, Decl: d})
	}
	u32 := w.tab.IntType(32, false)
	site := item("Site", types.KindStruct, &types.StructDecl{Fields: []types.FieldDecl{{Name: w.in.Intern("file"), Type: types.Str},
		{Name: w.in.Intern("line"), Type: u32}, {Name: w.in.Intern("col"), Type: u32}}})
	siteT := w.tab.Named(site, nil)
	siteRef := w.tab.Ref(siteT)
	try := item("TraceTry", types.KindFunc, nil)
	w.items.Get(try).Decl = &types.FuncDecl{Sig: types.Signature{Item: try, Params: []types.Param{{Type: siteRef}}, Result: types.Void}}
	w.body(try).ret()
	empty := w.consts.Intern(types.ConstValue{Type: siteT, Align: 8, Bytes: make([]byte, 24)})
	ref := w.consts.Intern(types.ConstValue{Type: siteRef, Align: 8, Bytes: make([]byte, 8),
		Relocs: []types.Reloc{{Kind: types.RelocData, Data: empty}}})
	f := w.fn("F", 0, nil, types.Void)
	b := w.body(f)
	at := b.call(try, nil, b.temp(types.Void), arg(mir.Const(siteRef, ref)))
	b.ret()
	for _, start := range []uint32{3, 40} {
		sp := b.b.Spans[at]
		sp.Start, sp.End = start, start+1
		b.b.Spans[at] = sp
		in, _ := w.collect(t, Options{Profile: types.Dev}, mainRoot(f))
		got := w.consts.Get(w.inst(t, in, "m.F").Body.Args[0].Operand.Const)
		v := w.consts.Get(got.Relocs[0].Data)
		file := w.consts.Get(v.Relocs[0].Data).Bytes
		line, col := types.LoadUint(v.Bytes[16:], 4), types.LoadUint(v.Bytes[20:], 4)
		if string(file) != "m/a.mk" || types.LoadUint(v.Bytes[8:], 8) != 6 || line != uint64(start+1) || col != 7 || v.Type != siteT {
			t.Errorf("site %q:%d:%d, want m/a.mk:%d:7", file, line, col, start+1)
		}
	}
	if b.b.Args[0].Operand.Const != ref {
		t.Error("the generic body itself was changed")
	}
}
