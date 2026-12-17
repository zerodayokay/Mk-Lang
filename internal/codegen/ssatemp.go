// Why: a scalar temporary needs no stack slot when its definition can
// supply its only read directly.
// What: ssaTemps identifies the locals that can live in LLVM SSA.
// How: scan each MIR block in emission order, disqualify any local with
// an extra or address-based mention, and keep every slot on unknown MIR.

package codegen

import (
	"mk/internal/mir"
	"mk/internal/types"
)

type ssaTempLocal struct {
	defBlock  int // one-based, or zero before the definition
	read      bool
	candidate bool
}

type ssaTempScan struct {
	body   *mir.Body
	locals []ssaTempLocal
	block  int // one-based
}

func (fg *fnGen) isSSATemp(l mir.LocalID) bool {
	return fg.ssaLocal != nil && fg.ssaLocal[l]
}

// ssaTemps marks scalar temps with one whole-local assignment from a use,
// unary or binary operation, or scalar cast and one later operand read in
// the same block. No CFG analysis or phi nodes are needed. A nil result
// means every local keeps its usual representation.
func (fg *fnGen) ssaTemps() []bool {
	if fg.g.cfg.Debug {
		return nil
	}
	b := fg.b
	s := ssaTempScan{body: b}
	for i, l := range b.Locals {
		if l.Kind > mir.LocalLoopHolder {
			return nil
		}
		if i > int(b.ParamCount) && l.Kind == mir.LocalTemp && fg.g.reprOf(l.Type).kind == rScalar {
			if s.locals == nil {
				s.locals = make([]ssaTempLocal, len(b.Locals))
			}
			s.locals[i].candidate = true
		}
	}
	if s.locals == nil {
		return nil
	}
	for _, loop := range b.Loops {
		if loop.Holder != mir.NoLocal {
			s.exclude(loop.Holder)
		}
	}
	for bi := range b.Blocks {
		blk := &b.Blocks[bi]
		s.block = bi + 1
		if blk.Origin > mir.OriginOnerr {
			return nil
		}
		for si := range blk.Stmts {
			if !s.statement(&blk.Stmts[si]) {
				return nil
			}
		}
		if !s.terminator(&blk.Term) {
			return nil
		}
	}
	var out []bool
	for i, l := range s.locals {
		if l.candidate && l.read {
			if out == nil {
				out = make([]bool, len(s.locals))
			}
			out[i] = true
		}
	}
	return out
}

func (s *ssaTempScan) exclude(l mir.LocalID) { s.locals[l].candidate = false }

// place disqualifies the root and any index locals. Codegen uses their
// stack addresses to form the projected address.
func (s *ssaTempScan) place(p mir.Place) bool {
	s.exclude(p.Local)
	for _, proj := range s.body.Proj(p) {
		switch proj.Kind {
		case mir.ProjField, mir.ProjDeref:
		case mir.ProjIndex:
			s.exclude(mir.LocalID(proj.A))
		case mir.ProjDowncast:
			if proj.Sel > mir.SelCase {
				return false
			}
		default:
			return false
		}
	}
	return true
}

// operand counts a whole-local read only in a context that accepts an SSA
// value. All other operand mentions require the local to keep its slot.
func (s *ssaTempScan) operand(o mir.Operand, allowRead bool) bool {
	switch o.Kind {
	case mir.OpCopy, mir.OpMove:
		p := o.Place
		if !allowRead || p.Proj.Len != 0 {
			return s.place(p)
		}
		l := &s.locals[p.Local]
		if l.defBlock != s.block || l.read {
			l.candidate = false
		}
		l.read = true
	case mir.OpConst, mir.OpImm:
	default:
		return false
	}
	return true
}

func (s *ssaTempScan) statement(st *mir.Statement) bool {
	switch st.Kind {
	case mir.StAssign:
		define, known := s.rvalue(&st.Rvalue)
		if !known {
			return false
		}
		p := st.Place
		if !define || p.Proj.Len != 0 {
			return s.place(p)
		}
		// Read the operands first, so a self-read cannot see its own def.
		l := &s.locals[p.Local]
		if l.defBlock != 0 {
			l.candidate = false
		}
		l.defBlock = s.block
	case mir.StScopeEnd, mir.StNop:
		// A scope end concerns the lifetime of a stack slot, not its value.
	case mir.StJoin:
		s.exclude(st.Local)
	case mir.StConsume:
		return s.place(st.Place)
	case mir.StAsm:
		return s.asm(&s.body.Asms[st.Asm])
	default:
		return false
	}
	return true
}

// rvalue visits the inputs and says whether this kind can define an SSA temp
// and whether all the kinds visited were known.
func (s *ssaTempScan) rvalue(rv *mir.Rvalue) (define, known bool) {
	switch rv.Kind {
	case mir.RvUse:
		return true, s.operand(rv.A, true)
	case mir.RvUnary:
		return true, rv.Un <= mir.BitNot && s.operand(rv.A, true)
	case mir.RvBinary:
		return true, rv.Bin <= mir.MulNoWrap && s.operand(rv.A, true) && s.operand(rv.B, true)
	case mir.RvCast:
		switch rv.Cast {
		case mir.CastLossless, mir.CastChecked, mir.CastTrunc:
			return true, s.operand(rv.A, true)
		case mir.CastWidenErrors, mir.CastNarrow:
			// Widening needs a destination address. Narrowing is rewritten
			// by mono before codegen.
			return false, s.operand(rv.A, true)
		}
		return false, false
	case mir.RvRef, mir.RvSlice:
		if rv.Borrow > mir.Exclusive || rv.Origin > mir.OriginLoopElement || !s.place(rv.Place) {
			return false, false
		}
		if rv.Kind == mir.RvSlice {
			return false, (!rv.HasLo || s.operand(rv.A, true)) && (!rv.HasHi || s.operand(rv.B, true))
		}
	case mir.RvLen, mir.RvDiscriminant:
		return false, s.place(rv.Place)
	case mir.RvAggregate:
		if rv.Agg > mir.AggNone {
			return false, false
		}
		for _, o := range s.body.Operands[rv.Ops.Start:rv.Ops.End()] {
			if !s.operand(o, true) {
				return false, false
			}
		}
	case mir.RvRepeat, mir.RvConstArg:
		switch rv.Len.Kind {
		case types.CAParam, types.CAValue, types.CASizeOf:
			return false, rv.Kind == mir.RvConstArg || s.operand(rv.A, true)
		default:
			return false, false
		}
	case mir.RvFnRef, mir.RvGlobalRef, mir.RvConstRef, mir.RvSizeOf, mir.RvAlignOf,
		mir.RvFieldCount, mir.RvTypeIs, mir.RvFieldName:
		// None names a local.
	case mir.RvZero:
		return true, true
	default:
		return false, false
	}
	return false, true
}

func (s *ssaTempScan) terminator(t *mir.Terminator) bool {
	switch t.Kind {
	case mir.TermSwitch:
		return s.operand(t.On, true)
	case mir.TermCall, mir.TermTailCall:
		return s.call(t)
	case mir.TermOnerrGuard:
		s.exclude(t.Value)
	case mir.TermPanic:
		return !t.HasMsg || s.operand(t.Msg, false)
	case mir.TermReturn:
		// The implicit read is of ReturnLocal, which is never eligible.
		return t.Exit <= mir.ExitMayBeError
	case mir.TermGoto, mir.TermUnreachable, mir.TermTypeTest:
	default:
		return false
	}
	return true
}

func (s *ssaTempScan) call(t *mir.Terminator) bool {
	if t.Kind == mir.TermCall {
		if !s.place(t.Dest) {
			return false
		}
		if t.Spawn != mir.NoLocal {
			s.exclude(t.Spawn)
		}
		if t.HasErr {
			if t.Err.Kind > mir.EdgeMust {
				return false
			}
			s.exclude(t.Err.Error)
		}
	}
	switch t.Callee.Kind {
	case mir.CallDirect, mir.CallInterface:
	case mir.CallBuiltin:
		if t.Callee.Builtin < mir.BuiltinEvalArena || t.Callee.Builtin > mir.BuiltinQuote {
			return false
		}
	case mir.CallValue:
		if !s.operand(t.Callee.Value, false) {
			return false
		}
	default:
		return false
	}
	for _, a := range s.body.Args[t.Args.Start:t.Args.End()] {
		if a.Mode > mir.ArgReborrow || !s.operand(a.Operand, false) {
			return false
		}
	}
	return true
}

func (s *ssaTempScan) asm(a *mir.Asm) bool {
	for _, o := range a.Operands {
		switch o.Kind {
		case mir.AsmIn, mir.AsmInOut, mir.AsmInLateOut:
			if !s.operand(o.In, false) {
				return false
			}
			if o.Kind == mir.AsmIn {
				continue
			}
			fallthrough
		case mir.AsmOut, mir.AsmLateOut:
			if o.Out.Local != mir.NoLocal && !s.place(o.Out) {
				return false
			}
		case mir.AsmConst, mir.AsmSym:
		default:
			return false
		}
	}
	return true
}
