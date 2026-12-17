// Why: v0.14.0 soundness fixes in lower change two MIR shapes that borrow
// judges: array wildcard destructuring (`[_, b] := arr` and `[_, _] := arr`
// on Unique `[2]Cell[i32]`), and `for` loop header `else break` emitting
// `StScopeEnd` for header temporaries before jumping to the enclosing loop's
// exit.
//
// What: TestV014ArrayDestructureWildcardBorrow and
// TestV014ForHeaderElseBreakBorrow.
//
// How: builds the MIR shapes emitted by lower with the borrow testkit and
// verifies borrow accepts valid array wildcard destructuring and outer-loop
// header breaks while rejecting unconsumed linear header temporaries with
// E0402.

package borrow

import (
	"testing"

	"mk/internal/diag"
	"mk/internal/mir"
	"mk/internal/types"
)

func TestV014ArrayDestructureWildcardBorrow(t *testing.T) {
	t.Parallel()
	t.Run("partial wildcard on unique array", func(t *testing.T) {
		t.Parallel()
		k := newKit(t)
		cell := k.named("Cell", types.I32)
		arr := k.tab.Array(k.lenArg(2), cell)
		// F(xs: [2]Cell[i32]): Cell[i32] { [_, b] := xs; return b }
		m := k.body(k.sig("F", []types.Param{k.param("xs", arr)}, cell, types.EmptyErrors))
		tmp := m.temp(arr)
		b := m.user("b", cell, false)
		m.set(tmp, use(mv(m.local(1))))
		m.set(b, use(mv(m.pl(tmp, fld(1, cell)))))
		m.end(tmp)
		m.set(mir.ReturnLocal, use(mv(m.local(b))))
		m.end(b)
		m.ret(mir.ExitNormal)
		m.expect(t, m.check(t))
	})

	t.Run("all wildcard on unique array via take", func(t *testing.T) {
		t.Parallel()
		k := newKit(t)
		cell := k.named("Cell", types.I32)
		arr := k.tab.Array(k.lenArg(2), cell)
		// F(xs: [2]Cell[i32]) { [_, _] := xs }
		m := k.body(k.sig("F", []types.Param{k.param("xs", arr)}, types.Void, types.EmptyErrors))
		tmp := m.temp(arr)
		take := m.temp(cell)
		m.set(tmp, use(mv(m.local(1))))
		m.set(take, use(mv(m.pl(tmp, fld(0, cell)))))
		m.end(take, tmp)
		m.ret(mir.ExitNormal)
		m.expect(t, m.check(t))
	})
}

func TestV014ForHeaderElseBreakBorrow(t *testing.T) {
	t.Parallel()
	t.Run("outer break from inner header is clean", func(t *testing.T) {
		t.Parallel()
		k := newKit(t)
		e := k.errorItem("E")
		k.fn("Fall", nil, types.Bool, e)
		m := k.body(k.sig("F", nil, types.Void, types.EmptyErrors))

		outerHdr, outerBody, outerExit := m.block(), m.block(), m.block()
		innerHdr, okBlk, elseBlk, innerBody, innerFail, innerExit :=
			m.block(), m.block(), m.block(), m.block(), m.block(), m.block()
		m.b.Loops = append(m.b.Loops,
			mir.LoopInfo{Header: outerHdr, Exit: outerExit, Holder: mir.NoLocal, Span: m.sp()},
			mir.LoopInfo{Header: innerHdr, Exit: innerExit, Holder: mir.NoLocal, Span: m.sp()},
		)

		m.jump(outerHdr)
		m.at(outerHdr)
		m.jump(outerBody)
		m.at(outerBody)
		m.jump(innerHdr)

		m.at(innerHdr)
		cond := m.temp(types.Bool)
		errLoc := m.temp(k.tab.ErrorSetType(e))
		m.callErr(k.item("Fall"), nil, nil, m.local(cond), okBlk, mir.EdgeElse, elseBlk, errLoc)

		m.at(elseBlk)
		m.end(errLoc)
		m.term(mir.Terminator{Kind: mir.TermGoto, Target: outerExit, ElseExit: true})

		m.at(okBlk)
		m.branch(cp(m.local(cond)), innerBody, innerFail)

		m.at(innerFail)
		m.end(cond)
		m.jump(innerExit)

		m.at(innerBody)
		m.end(cond)
		m.jump(innerHdr)

		m.at(innerExit)
		m.jump(outerExit)

		m.at(outerExit)
		m.ret(mir.ExitNormal)
		m.expect(t, m.check(t))
	})

	t.Run("linear temp in header else break emits E0402", func(t *testing.T) {
		t.Parallel()
		k := newKit(t)
		e := k.errorItem("E")
		k.fn("Fall", nil, types.Bool, e)
		k.fn("TakeLin", []types.Param{k.param("r", k.Res), k.param("ok", types.Bool)}, types.Bool, types.EmptyErrors)
		m := k.body(k.sig("F", nil, types.Void, types.EmptyErrors))

		outerHdr, outerBody, outerExit := m.block(), m.block(), m.block()
		innerHdr, okBlk, afterTake, elseBlk, innerBody, innerFail, innerExit :=
			m.block(), m.block(), m.block(), m.block(), m.block(), m.block(), m.block()
		m.b.Loops = append(m.b.Loops,
			mir.LoopInfo{Header: outerHdr, Exit: outerExit, Holder: mir.NoLocal, Span: m.sp()},
			mir.LoopInfo{Header: innerHdr, Exit: innerExit, Holder: mir.NoLocal, Span: m.sp()},
		)

		m.jump(outerHdr)
		m.at(outerHdr)
		m.jump(outerBody)
		m.at(outerBody)
		m.jump(innerHdr)

		// Header: TakeLin(Acquire("a"), Fall() else break)
		// Normal path consumes lin; else break leaves lin live and emits StScopeEnd(lin).
		m.at(innerHdr)
		lin := m.temp(k.Res)
		okVal := m.temp(types.Bool)
		errLoc := m.temp(k.tab.ErrorSetType(e))
		cond := m.temp(types.Bool)
		m.acquire(lin)
		m.callErr(k.item("Fall"), nil, nil, m.local(okVal), okBlk, mir.EdgeElse, elseBlk, errLoc)

		m.at(elseBlk)
		m.end(errLoc, lin)
		m.term(mir.Terminator{Kind: mir.TermGoto, Target: outerExit, ElseExit: true})

		m.at(okBlk)
		m.call(k.item("TakeLin"), nil, []mir.Arg{argMove(m.local(lin)), argCopy(m.local(okVal))}, m.local(cond), afterTake)

		m.at(afterTake)
		m.branch(cp(m.local(cond)), innerBody, innerFail)

		m.at(innerFail)
		m.end(cond, okVal, lin)
		m.jump(innerExit)

		m.at(innerBody)
		m.end(cond, okVal, lin)
		m.jump(innerHdr)

		m.at(innerExit)
		m.jump(outerExit)

		m.at(outerExit)
		m.ret(mir.ExitNormal)
		m.expect(t, m.check(t), diag.E0402, m.b.Locals[lin].Span)
	})
}
