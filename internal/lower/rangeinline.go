// Why: a check inside a small leaf function cannot be proved on its own: its
// arguments' ranges are known only at the call. spectralnorm's A(i, j), inside
// MulAv's two loops, gets i and j in [0, len) only there. Inlining the leaf
// and running the range analysis again proves its sums.
//
// What: InlineLeaves, which replaces each direct call of a small leaf in a
// release build's codegen body by the leaf's statements and reruns the range
// pass; callLeaf and leafOK decide what may be inlined, splice does it.
//
// How: it runs on the instance bodies the driver hands codegen (its
// codegenBody, after mono and every evaluation, before VersionLoops).
//   - The site is codegen's only: InlineLeaves returns a new body, so no
//     body is evaluated (the evaluator's step count), borrow judged (its
//     diagnostics) or kept by a cache with the change. The range pass's
//     rewrite and bounds fold on the new body are sound by its post-fixpoint,
//     as in Lower; the fold needs no borrow verdict on a body nothing judges.
//   - The driver offers only a callee of the caller's own pack, so a pack's
//     IR still reads no body outside its members: a key over the members'
//     content covers the inlined code.
//   - The result uses existing MIR forms only: the call's block gets the
//     argument copies, the leaf's statements on fresh LocalTemp locals and
//     the result copy, and its terminator becomes a goto to the call's
//     target. No block is added.
//
// A leaf (leafOK; callLeaf adds: in the caller's file, called directly with
// copied scalar arguments) is a body of one block that ends in a normal
// return, whose locals are all integers, bool, char or floats, whose
// statements are assignments of a whole local from a use, a unary or binary
// operator or an integer or float cast of whole locals, immediates and
// consts (and scope ends and nops, which count toward the limit), at most
// leafMaxStmts of them, with at least one checked integer + - * or checked
// cast the second pass could prove. A trap inside the leaf stays at its own
// statement's span, so a panic names the site it names out of line; the
// callee's spans are appended to the caller's table (spans are absolute:
// file and offsets).

package lower

import (
	"slices"

	"mk/internal/mir"
	"mk/internal/types"
)

// Limits of the inliner: a leaf's statements, the statements one caller
// may receive, and the caller's blocks.
const (
	leafMaxStmts        = 32
	leafGenericMaxStmts = 24
	inlineMaxStmts      = 256
	inlineMaxBlock      = 1 << 14
)

// inlineMut is the inliner's test-only fault (TestPI_MutantsCaught):
// zero in every build.
type inlineMut uint8

const (
	imutNone     inlineMut = iota
	imutArgSwap            // a leaf's first two parameters get each other's argument
	imutRetParam           // the call's destination gets the leaf's first parameter, not its result
)

// InlineLeaves is b with every call InlineLeaves may inline replaced by the
// leaf's statements and the range pass run again, or b itself when
// no call was inlined or the pass is off. leaf names the callee's instance
// body for a non-generic direct callee the caller may inline (the driver's
// conditions: a function of the caller's pack with a body, not naked, no
// cpu clause), else nil. b is never changed.
func InlineLeaves(cfg *Config, b *mir.Body, leaf func(types.ItemID, []types.GenericArg) *mir.Body) *mir.Body {
	nb, _ := inlineLeaves(cfg, b, leaf)
	return nb
}

// inlineLeaves is InlineLeaves and the number of calls inlined.
func inlineLeaves(cfg *Config, b *mir.Body, leaf func(types.ItemID, []types.GenericArg) *mir.Body) (*mir.Body, int) {
	if cfg.NoRanges || b == nil || b.GenericCount != 0 || len(b.Blocks) > inlineMaxBlock || leaf == nil {
		return b, 0
	}
	var nb *mir.Body
	budget, n := inlineMaxStmts, 0
	for bi := range b.Blocks {
		t := &b.Blocks[bi].Term
		if t.Kind != mir.TermCall {
			continue // a TermTailCall stays a tail call: never inlined
		}
		cb := callLeaf(cfg, b, t, leaf)
		if cb == nil || len(cb.Blocks[0].Stmts) > budget {
			continue
		}
		if nb == nil {
			nb = cloneForInline(b)
		}
		budget -= len(cb.Blocks[0].Stmts)
		splice(cfg, nb, mir.BlockID(bi), cb)
		n++
	}
	if nb == nil {
		return b, 0
	}
	// The second range pass, with the bounds fold: its proofs hold on every
	// execution of nb, which runs exactly as b does.
	rangeCheck(cfg, nb, true)
	return nb, n
}

// cloneForInline is a private copy of b: every slice the splice appends to
// or the range pass writes (each block's statements) is its own.
func cloneForInline(b *mir.Body) *mir.Body {
	c := *b
	c.Locals = slices.Clone(b.Locals)
	c.Spans = slices.Clone(b.Spans)
	c.Projections = slices.Clone(b.Projections)
	c.GenericArgs = slices.Clone(b.GenericArgs)
	c.Operands = slices.Clone(b.Operands)
	c.Args = slices.Clone(b.Args)
	c.Cases = slices.Clone(b.Cases)
	c.Loops = slices.Clone(b.Loops)
	c.Blocks = slices.Clone(b.Blocks)
	for i := range c.Blocks {
		c.Blocks[i].Stmts = slices.Clone(c.Blocks[i].Stmts)
	}
	return &c
}

// callLeaf is the leaf body the call t of b inlines, or nil. Non-generic
// leaves stay same-file (so release line tables keep exact file attribution for
// local functions); small monomorphic generic instances (<= 24 statements,
// single-block) may inline across files and packs, while panic sites still
// report the leaf's own span.
func callLeaf(cfg *Config, b *mir.Body, t *mir.Terminator, leaf func(types.ItemID, []types.GenericArg) *mir.Body) *mir.Body {
	c := &t.Callee
	if c.Kind != mir.CallDirect || t.HasErr || t.Spawn != mir.NoLocal || t.Dest.Proj.Len != 0 {
		return nil
	}
	isGeneric := c.Fn.Args.Len > 0
	if !isGeneric && c.Fn.Item == b.Item {
		return nil
	}
	var args []types.GenericArg
	if isGeneric {
		args = b.GenericArgs[c.Fn.Args.Start:c.Fn.Args.End()]
	}
	cb := leaf(c.Fn.Item, args)
	if cb == nil || cb == b || cb.Item != c.Fn.Item {
		return nil
	}
	if !isGeneric && (len(cb.Spans) == 0 || len(b.Spans) == 0 || cb.Spans[0].File != b.Spans[0].File) {
		return nil
	}
	if !leafOK(cfg.Types, cb, isGeneric) {
		return nil
	}
	if b.Locals[t.Dest.Local].Type != cb.Locals[mir.ReturnLocal].Type || int(t.Args.Len) != int(cb.ParamCount) {
		return nil
	}
	for k, a := range b.Args[t.Args.Start:t.Args.End()] {
		if a.Mode != mir.ArgCopy && (!isGeneric || a.Mode != mir.ArgMove) {
			return nil
		}
		if b.OperandType(a.Operand) != cb.Locals[k+1].Type {
			return nil
		}
	}
	return cb
}

// scalarOK reports whether t is an integer, bool, char or float: a value
// with no address, loan or drop, which a local copy moves exactly.
func scalarOK(tab *types.Table, t types.TypeID) bool {
	if t == types.Bool {
		return true
	}
	ty := tab.Get(t)
	return ty.IsInteger() || ty.Kind == types.KFloat || ty.Kind == types.KChar
}

// leafOK reports whether cb is a leaf (the file comment). Non-generic leaves
// allow up to leafMaxStmts scalar statements and must expose arithmetic or
// checked-cast work; monomorphic generic instances allow single-block leaves
// up to leafGenericMaxStmts (including reference/field/aggregate getters).
func leafOK(tab *types.Table, cb *mir.Body, isGeneric bool) bool {
	if cb.GenericCount != 0 || len(cb.Blocks) != 1 || len(cb.Loops) != 0 || len(cb.Defers) != 0 || len(cb.Asms) != 0 {
		return false
	}
	blk := &cb.Blocks[0]
	limit := leafMaxStmts
	if isGeneric {
		limit = leafGenericMaxStmts
	}
	if blk.Origin != mir.OriginBody || blk.Term.Kind != mir.TermReturn || blk.Term.Exit != mir.ExitNormal || len(blk.Stmts) > limit {
		return false
	}
	for _, l := range cb.Locals {
		if l.Kind == mir.LocalScope || l.Kind == mir.LocalLoopHolder {
			return false
		}
		if !isGeneric && !scalarOK(tab, l.Type) {
			return false
		}
	}
	if isGeneric {
		return genericLeafStmtsOK(blk.Stmts)
	}
	whole := func(o mir.Operand) bool {
		switch o.Kind {
		case mir.OpCopy, mir.OpMove:
			return o.Place.Proj.Len == 0
		case mir.OpImm, mir.OpConst:
			return true
		}
		return false
	}
	gain := false
	for _, s := range blk.Stmts {
		switch s.Kind {
		case mir.StNop, mir.StScopeEnd:
			continue
		case mir.StAssign:
		default:
			return false
		}
		if s.Place.Proj.Len != 0 {
			return false
		}
		r := &s.Rvalue
		switch r.Kind {
		case mir.RvUse:
			if !whole(r.A) {
				return false
			}
		case mir.RvUnary:
			if !whole(r.A) {
				return false
			}
		case mir.RvBinary:
			if !whole(r.A) || !whole(r.B) {
				return false
			}
			if (r.Bin == mir.Add || r.Bin == mir.Sub || r.Bin == mir.Mul) && intOf(tab, r.Type).ok {
				gain = true
			}
		case mir.RvCast:
			if !whole(r.A) {
				return false
			}
			switch r.Cast {
			case mir.CastLossless, mir.CastTrunc:
			case mir.CastChecked:
				if intOf(tab, r.Type).ok {
					gain = true
				}
			default:
				return false
			}
		default:
			return false
		}
	}
	return gain
}

func genericLeafStmtsOK(stmts []mir.Statement) bool {
	for _, s := range stmts {
		switch s.Kind {
		case mir.StNop, mir.StScopeEnd, mir.StConsume:
			continue
		case mir.StAssign:
		default:
			return false
		}
		r := &s.Rvalue
		if r.Origin != mir.OriginPlain {
			return false
		}
		switch r.Kind {
		case mir.RvUse, mir.RvUnary, mir.RvBinary, mir.RvCast,
			mir.RvRef, mir.RvSlice, mir.RvLen, mir.RvDiscriminant,
			mir.RvAggregate, mir.RvRepeat,
			mir.RvFnRef, mir.RvGlobalRef, mir.RvConstRef,
			mir.RvSizeOf, mir.RvAlignOf, mir.RvFieldCount, mir.RvZero:
		default:
			return false
		}
	}
	return true
}

// splice inlines the leaf cb at block bi of nb, whose terminator is the
// call: fresh temporaries for cb's locals (its result local among them),
// the argument copies in parameter order, cb's statements on them, the
// destination copy, and a goto to the call's target, all at the spans
// they had (cb's appended to nb's table).
func splice(cfg *Config, nb *mir.Body, bi mir.BlockID, cb *mir.Body) {
	blk := &nb.Blocks[bi]
	call := blk.Term
	soff := mir.SpanID(len(nb.Spans))
	nb.Spans = append(nb.Spans, cb.Spans...)
	loc := make([]mir.LocalID, len(cb.Locals))
	for i, l := range cb.Locals {
		loc[i] = nb.AddLocal(mir.Local{Type: l.Type, Kind: mir.LocalTemp, Loop: mir.NoLoop, Span: soff + l.Span})
	}
	place := func(p mir.Place) mir.Place {
		if p.Proj.Len == 0 {
			return mir.Place{Local: loc[p.Local]}
		}
		steps := slices.Clone(cb.Projections[p.Proj.Start:p.Proj.End()])
		for k := range steps {
			if steps[k].Kind == mir.ProjIndex {
				steps[k].A = uint32(loc[steps[k].A])
			}
		}
		return nb.Place(loc[p.Local], steps...)
	}
	op := func(o mir.Operand) mir.Operand {
		if o.Kind == mir.OpCopy || o.Kind == mir.OpMove {
			o.Place = place(o.Place)
		}
		return o
	}
	args := nb.Args[call.Args.Start:call.Args.End()]
	for k := range args {
		a := args[k].Operand
		if cfg.inlineMut == imutArgSwap && len(args) >= 2 && k < 2 && cb.Locals[1].Type == cb.Locals[2].Type {
			a = args[1-k].Operand
		}
		blk.Stmts = append(blk.Stmts, mir.Statement{Kind: mir.StAssign, Place: mir.Place{Local: loc[k+1]},
			Rvalue: mir.Rvalue{Kind: mir.RvUse, A: a}, Span: call.Span})
	}
	for _, s := range cb.Blocks[0].Stmts {
		s.Span += soff
		switch s.Kind {
		case mir.StScopeEnd, mir.StNop:
			if s.Local != mir.NoLocal {
				s.Local = loc[s.Local]
			}
		case mir.StConsume:
			// A consume names its value by place, projections and all.
			s.Place = place(s.Place)
		case mir.StAssign:
			s.Place = place(s.Place)
			r := &s.Rvalue
			switch r.Kind {
			case mir.RvRef, mir.RvSlice, mir.RvLen, mir.RvDiscriminant:
				r.Place = place(r.Place)
			case mir.RvFnRef:
				if r.Fn.Args.Len > 0 {
					r.Fn.Args = nb.AddGenericArgs(cb.GenericArgs[r.Fn.Args.Start:r.Fn.Args.End()]...)
				}
			}
			r.A = op(r.A)
			r.B = op(r.B)
			if r.Ops.Len > 0 {
				ops := make([]mir.Operand, r.Ops.Len)
				for k, o := range cb.Operands[r.Ops.Start:r.Ops.End()] {
					ops[k] = op(o)
				}
				r.Ops = nb.AddOperands(ops...)
			}
		}
		blk.Stmts = append(blk.Stmts, s)
	}
	res := loc[mir.ReturnLocal]
	if cfg.inlineMut == imutRetParam && cb.ParamCount > 0 && cb.Locals[1].Type == cb.Locals[0].Type {
		res = loc[1]
	}
	blk.Stmts = append(blk.Stmts, mir.Statement{Kind: mir.StAssign, Place: call.Dest,
		Rvalue: mir.Rvalue{Kind: mir.RvUse, A: mir.Copy(mir.Place{Local: res})}, Span: call.Span})
	blk.Term = mir.Terminator{Kind: mir.TermGoto, Target: call.Target, Span: call.Span}
}
