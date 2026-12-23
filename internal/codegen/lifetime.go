// Why: scoped locals and per-call temporary buffers keep distinct entry-block
// allocas whose lifetimes are often disjoint; without lifetime markers LLVM's
// StackColoring treats them as live throughout the function and inflates stack
// frames in loops and branched code.
//
// What: fnLifetimes (computeLifetimes, lifetimeStarts, lifetimeEnd,
// prepareTerm, restoreTerm) and lifetimeStart / lifetimeEnd helpers.
//
// How: locals allocated by prologue that have a reachable StScopeEnd form a
// tracked set. A forward may-live dataflow pass over reverse postorder finds
// the entry live set of each reachable block; codegen emits
// llvm.lifetime.start.p0 before a slot's first use on any dead path and
// llvm.lifetime.end.p0 at StScopeEnd, inserting edge start markers where a
// successor expects a local already live from another predecessor.

package codegen

import (
	"math/bits"
	"slices"
	"strings"

	"mk/internal/llvm"
	"mk/internal/mir"
	"mk/internal/types"
)

// fnLifetimes tracks live sets for scoped stack slots across a function's
// reachable MIR blocks so llvm.lifetime.start.p0 and llvm.lifetime.end.p0
// stay balanced and dominant on all paths.
type fnLifetimes struct {
	order  []int
	bit    []int         // dense tracked index per mir.LocalID, -1 if untracked
	locals []mir.LocalID // tracked index -> mir.LocalID
	words  int
	in     [][]uint64
	out    [][]uint64
	cur    []uint64
}

type edgeRedirect struct {
	succ mir.BlockID
	orig *llvm.Block
}

// computeLifetimes builds scoped lifetime dataflow for b when slotSize lists
// at least one non-parameter stack local with a reachable StScopeEnd whose
// borrowed address cannot escape past StScopeEnd.
func computeLifetimes(g *packGen, b *mir.Body, slotSize []uint64) *fnLifetimes {
	if len(b.Blocks) == 0 {
		return nil
	}
	rpo, order := reversePostorder(b)
	hasEnd := make([]bool, len(b.Locals))
	anyEnd := false
	for _, bi := range rpo {
		for si := range b.Blocks[bi].Stmts {
			s := &b.Blocks[bi].Stmts[si]
			if s.Kind == mir.StScopeEnd && s.Local != mir.NoLocal && int(s.Local) < len(hasEnd) &&
				int(s.Local) > int(b.ParamCount) && slotSize[s.Local] > 0 {
				hasEnd[s.Local] = true
				anyEnd = true
			}
		}
	}
	if !anyEnd {
		return nil
	}
	excludeEscapedBorrows(g, b, rpo, hasEnd)
	anyKept := false
	for _, ok := range hasEnd {
		if ok {
			anyKept = true
			break
		}
	}
	if !anyKept {
		return nil
	}
	bit := make([]int, len(b.Locals))
	var locals []mir.LocalID
	for li := range b.Locals {
		if hasEnd[li] {
			bit[li] = len(locals)
			locals = append(locals, mir.LocalID(li))
		} else {
			bit[li] = -1
		}
	}
	words := (len(locals) + 63) / 64
	n := len(b.Blocks)
	in := make([][]uint64, n)
	out := make([][]uint64, n)
	for _, bi := range rpo {
		in[bi] = make([]uint64, words)
		out[bi] = make([]uint64, words)
	}
	preds := predecessors(b, rpo, order)
	cur := make([]uint64, words)
	set := func(s []uint64, l mir.LocalID) {
		if l != mir.NoLocal && int(l) < len(bit) && bit[l] >= 0 {
			k := bit[l]
			s[k/64] |= 1 << (k % 64)
		}
	}
	clr := func(s []uint64, l mir.LocalID) {
		if l != mir.NoLocal && int(l) < len(bit) && bit[l] >= 0 {
			k := bit[l]
			s[k/64] &^= 1 << (k % 64)
		}
	}
	for changed := true; changed; {
		changed = false
		for _, bi := range rpo {
			clear(cur)
			for _, p := range preds[bi] {
				for w := range cur {
					cur[w] |= out[p][w]
				}
			}
			for w := range cur {
				if in[bi][w] != cur[w] {
					in[bi][w] = cur[w]
					changed = true
				}
			}
			blk := &b.Blocks[bi]
			for si := range blk.Stmts {
				s := &blk.Stmts[si]
				if s.Kind == mir.StScopeEnd {
					clr(cur, s.Local)
					continue
				}
				eachStmtRuntimeLocal(b, s, func(l mir.LocalID) { set(cur, l) })
			}
			eachTermRuntimeLocal(b, &blk.Term, func(l mir.LocalID) { set(cur, l) })
			for w := range cur {
				if out[bi][w] != cur[w] {
					out[bi][w] = cur[w]
					changed = true
				}
			}
		}
	}
	return &fnLifetimes{
		order:  order,
		bit:    bit,
		locals: locals,
		words:  words,
		in:     in,
		out:    out,
		cur:    make([]uint64, words),
	}
}

func (lt *fnLifetimes) has(l mir.LocalID) bool {
	return l != mir.NoLocal && int(l) < len(lt.bit) && lt.bit[l] >= 0
}

func (lt *fnLifetimes) isLive(l mir.LocalID) bool {
	if !lt.has(l) {
		return false
	}
	k := lt.bit[l]
	return lt.cur[k/64]&(1<<(k%64)) != 0
}

func (lt *fnLifetimes) setLive(l mir.LocalID) {
	k := lt.bit[l]
	lt.cur[k/64] |= 1 << (k % 64)
}

func (lt *fnLifetimes) clearLive(l mir.LocalID) {
	k := lt.bit[l]
	lt.cur[k/64] &^= 1 << (k % 64)
}

func (fg *fnGen) enterLifetimeBlock(bi int) {
	if fg.lt == nil || fg.lt.order[bi] < 0 {
		return
	}
	copy(fg.lt.cur, fg.lt.in[bi])
}

func (fg *fnGen) ensureLocalLive(l mir.LocalID) {
	if fg.lt == nil || fg.lt.order[fg.bi] < 0 || !fg.lt.has(l) || fg.lt.isLive(l) {
		return
	}
	fg.lt.setLive(l)
	fg.lifetimeStart(fg.slotSize[l], fg.localAddr(l).v)
}

func (fg *fnGen) endLocalLifetime(l mir.LocalID) {
	if fg.lt == nil || fg.lt.order[fg.bi] < 0 || !fg.lt.has(l) || !fg.lt.isLive(l) {
		return
	}
	fg.lt.clearLive(l)
	fg.lifetimeEnd(fg.slotSize[l], fg.localAddr(l).v)
}

func (fg *fnGen) stmtLifetimeStarts(s *mir.Statement) {
	if fg.lt == nil || fg.lt.order[fg.bi] < 0 {
		return
	}
	eachStmtRuntimeLocal(fg.b, s, fg.ensureLocalLive)
}

// prepareTermLifetimes starts any tracked locals read or written by t, and for
// each successor expecting tracked locals not yet live at the end of fg.bi,
// injects llvm.lifetime.start.p0 before transferring control.
func (fg *fnGen) prepareTermLifetimes(t *mir.Terminator) []edgeRedirect {
	lt := fg.lt
	if lt == nil || lt.order[fg.bi] < 0 {
		return nil
	}
	eachTermRuntimeLocal(fg.b, t, fg.ensureLocalLive)
	succs := fg.b.Successors(mir.BlockID(fg.bi), nil)
	if len(succs) == 0 {
		return nil
	}
	// Single-successor Goto can emit edge starts directly in fg.cur.
	if t.Kind == mir.TermGoto && int(succs[0]) < len(fg.blocks) && lt.order[succs[0]] >= 0 {
		fg.emitMissingEdgeStarts(succs[0])
		return nil
	}
	var saved []edgeRedirect
	seen := make([]mir.BlockID, 0, len(succs))
	for _, s := range succs {
		if int(s) >= len(fg.blocks) || lt.order[s] < 0 || slices.Contains(seen, s) {
			continue
		}
		seen = append(seen, s)
		if !lt.needsEdgeStart(lt.in[s]) {
			continue
		}
		tb := fg.newBlock()
		saveCur := fg.cur
		fg.cur = tb
		fg.emitMissingEdgeStarts(s)
		tb.Br(fg.blocks[s])
		fg.cur = saveCur
		saved = append(saved, edgeRedirect{succ: s, orig: fg.blocks[s]})
		fg.blocks[s] = tb
	}
	return saved
}

func (fg *fnGen) restoreTermLifetimes(saved []edgeRedirect) {
	for _, r := range saved {
		fg.blocks[r.succ] = r.orig
	}
}

func (lt *fnLifetimes) needsEdgeStart(succIn []uint64) bool {
	for w := range lt.cur {
		if succIn[w]&^lt.cur[w] != 0 {
			return true
		}
	}
	return false
}

func (fg *fnGen) emitMissingEdgeStarts(succ mir.BlockID) {
	lt := fg.lt
	succIn := lt.in[succ]
	for w, bitsVal := range succIn {
		diff := bitsVal &^ lt.cur[w]
		for diff != 0 {
			bit := bits.TrailingZeros64(diff)
			diff &^= 1 << bit
			l := lt.locals[w*64+bit]
			fg.lifetimeStart(fg.slotSize[l], fg.localAddr(l).v)
		}
	}
}

func (fg *fnGen) lifetimeStart(size uint64, ptr llvm.Value) {
	if size == 0 {
		return
	}
	m := fg.g.m
	fg.cur.CallFunc(m.IntrinsicFn("lifetime.start", m.Ptr()), []llvm.Value{m.ConstInt(m.I(64), size), ptr})
}

func (fg *fnGen) lifetimeEnd(size uint64, ptr llvm.Value) {
	if size == 0 {
		return
	}
	m := fg.g.m
	fg.cur.CallFunc(m.IntrinsicFn("lifetime.end", m.Ptr()), []llvm.Value{m.ConstInt(m.I(64), size), ptr})
}

func eachStmtRuntimeLocal(b *mir.Body, s *mir.Statement, fn func(mir.LocalID)) {
	switch s.Kind {
	case mir.StAssign:
		placeLocals(b, s.Place, fn)
		rv := &s.Rvalue
		switch rv.Kind {
		case mir.RvRef, mir.RvSlice, mir.RvLen, mir.RvDiscriminant:
			placeLocals(b, rv.Place, fn)
		}
		operandLocals(b, rv.A, fn)
		operandLocals(b, rv.B, fn)
		if rv.Ops.Len > 0 {
			for _, o := range b.Operands[rv.Ops.Start:rv.Ops.End()] {
				operandLocals(b, o, fn)
			}
		}
	case mir.StJoin:
		fn(s.Local)
	case mir.StAsm:
		a := &b.Asms[s.Asm]
		for _, op := range a.Operands {
			switch op.Kind {
			case mir.AsmIn:
				operandLocals(b, op.In, fn)
			case mir.AsmOut, mir.AsmLateOut:
				if op.Out.Local != mir.NoLocal {
					placeLocals(b, op.Out, fn)
				}
			case mir.AsmInOut, mir.AsmInLateOut:
				operandLocals(b, op.In, fn)
				if op.Out.Local != mir.NoLocal {
					placeLocals(b, op.Out, fn)
				}
			}
		}
	}
}

func eachTermRuntimeLocal(b *mir.Body, t *mir.Terminator, fn func(mir.LocalID)) {
	switch t.Kind {
	case mir.TermSwitch:
		operandLocals(b, t.On, fn)
	case mir.TermCall, mir.TermTailCall:
		if t.Kind == mir.TermCall && t.Spawn != mir.NoLocal {
			fn(t.Spawn)
		}
		placeLocals(b, t.Dest, fn)
		operandLocals(b, t.Callee.Value, fn)
		for _, a := range b.Args[t.Args.Start:t.Args.End()] {
			operandLocals(b, a.Operand, fn)
		}
		if t.HasErr {
			fn(t.Err.Error)
		}
	case mir.TermPanic:
		if t.HasMsg {
			operandLocals(b, t.Msg, fn)
		}
	case mir.TermReturn:
		fn(mir.ReturnLocal)
	}
}

// excludeEscapedBorrows drops any tracked local from hasEnd if its address is
// taken (RvRef/RvSlice) and can escape past StScopeEnd through derived locals,
// raw/task/mut calls, returns, dereferenced stores, or any post-StScopeEnd path.
// A local derived from a holder through a projection (a field, payload or
// element read, a borrow or reslice of part of it, a projected call argument)
// is a holder too.
func excludeEscapedBorrows(g *packGen, b *mir.Body, rpo []int, hasEnd []bool) {
	inRPO := make([]bool, len(b.Blocks))
	for _, bi := range rpo {
		inRPO[bi] = true
	}
	takesSlotAddr := func(p mir.Place) bool {
		curT := b.Locals[p.Local].Type
		for _, pr := range b.Proj(p) {
			if pr.Kind == mir.ProjDeref {
				return false
			}
			if pr.Kind == mir.ProjIndex && g != nil && g.tt.Get(curT).IsSliceLike() {
				return false
			}
			curT = pr.Type
		}
		return true
	}
	isPtrLikeType := func(t types.TypeID) bool {
		if g == nil || t == types.NoType {
			return true
		}
		return g.holdsPtrOrSlice(t)
	}
	callEscapesArg := func(t *mir.Terminator) (escapes bool, returnsPtr bool) {
		if t.Kind == mir.TermTailCall || t.Spawn != mir.NoLocal || t.HasErr || t.Callee.Kind != mir.CallDirect {
			return true, true
		}
		if g == nil {
			return true, true
		}
		it := g.items.Get(t.Callee.Fn.Item)
		if it == nil {
			return true, true
		}
		key := it.Key.String()
		if strings.HasPrefix(key, "std.raw.") || strings.HasPrefix(key, "std.mem.AsBytes") || strings.HasPrefix(key, "std.mem.SliceAsBytes") ||
			key == "std.gpu.BytesOf" || key == "std.gpu.SliceBytes" || key == "std.gpu.SliceBytesMut" {
			return true, true
		}
		if _, ok := it.Decl.(*types.FuncDecl); !ok {
			return true, true
		}
		for _, a := range b.Args[t.Args.Start:t.Args.End()] {
			at := b.OperandType(a.Operand)
			ty := g.tt.Get(at)
			if a.Mode == mir.ArgReborrow || ty.Kind == types.KMut || ty.Kind == types.KMutSlice || ty.Kind == types.KRawPtr {
				return true, true
			}
			if !g.inlineFreezeSafe(at) {
				// Allow shared &T where only T matters? No: &Cell/MutView can retain a loan inside T.
				if !ty.IsReference() || !g.inlineFreezeSafe(ty.Elem) {
					return true, true
				}
			}
		}
		return false, isPtrLikeType(b.PlaceType(t.Dest))
	}

	// Collect directly borrowed locals in hasEnd and seed initial holder sets.
	type holderSet map[mir.LocalID]bool
	holdersOf := map[mir.LocalID]holderSet{}
	markBorrowed := func(target, dst mir.LocalID, directStore bool) {
		if !hasEnd[target] {
			return
		}
		if directStore {
			hasEnd[target] = false
			return
		}
		hs := holdersOf[target]
		if hs == nil {
			hs = holderSet{}
			holdersOf[target] = hs
		}
		hs[dst] = true
	}
	for _, bi := range rpo {
		blk := &b.Blocks[bi]
		for si := range blk.Stmts {
			s := &blk.Stmts[si]
			if s.Kind != mir.StAssign {
				continue
			}
			rv := &s.Rvalue
			if (rv.Kind == mir.RvRef || rv.Kind == mir.RvSlice) && rv.Place.Local != mir.NoLocal &&
				int(rv.Place.Local) < len(hasEnd) && hasEnd[rv.Place.Local] && takesSlotAddr(rv.Place) {
				directBad := s.Place.Proj.Len > 0 || s.Place.Local == mir.ReturnLocal || int(s.Place.Local) <= int(b.ParamCount)
				markBorrowed(rv.Place.Local, s.Place.Local, directBad)
			}
		}
		t := &blk.Term
		if isCall(t) {
			for _, a := range b.Args[t.Args.Start:t.Args.End()] {
				if a.Mode == mir.ArgReborrow && (a.Operand.Kind == mir.OpCopy || a.Operand.Kind == mir.OpMove) {
					p := a.Operand.Place
					if p.Local != mir.NoLocal && int(p.Local) < len(hasEnd) && hasEnd[p.Local] && takesSlotAddr(p) {
						hasEnd[p.Local] = false
					}
				}
			}
		}
	}

	placeReadsAny := func(p mir.Place, hs holderSet) bool {
		if hs[p.Local] {
			return true
		}
		for _, pr := range b.Proj(p) {
			if pr.Kind == mir.ProjIndex && hs[mir.LocalID(pr.A)] {
				return true
			}
		}
		return false
	}
	opReadsAny := func(o mir.Operand, hs holderSet) bool {
		return (o.Kind == mir.OpCopy || o.Kind == mir.OpMove) && placeReadsAny(o.Place, hs)
	}
	// carriesHolder reports whether operand o yields a value that may point
	// into target: a holder itself, or a pointer-holding part of one read
	// through any projection (a field, payload, element or deref).
	carriesHolder := func(o mir.Operand, hs holderSet) bool {
		if (o.Kind != mir.OpCopy && o.Kind != mir.OpMove) || !hs[o.Place.Local] {
			return false
		}
		return o.Place.Proj.Len == 0 || isPtrLikeType(b.PlaceType(o.Place))
	}
	// derive makes dst a holder of target, or drops target when dst is a
	// place the analysis cannot follow (a projection, the result, a parameter).
	derive := func(target mir.LocalID, dst mir.Place, hs holderSet) (changed bool) {
		if dst.Proj.Len > 0 || dst.Local == mir.ReturnLocal || int(dst.Local) <= int(b.ParamCount) {
			hasEnd[target] = false
			return false
		}
		if hs[dst.Local] {
			return false
		}
		hs[dst.Local] = true
		return true
	}

	// Propagate derived pointer locals and immediate escapes per borrowed local.
	for target, hs := range holdersOf {
		if !hasEnd[target] {
			continue
		}
		for changed := true; changed && hasEnd[target]; {
			changed = false
			for _, bi := range rpo {
				blk := &b.Blocks[bi]
				for si := range blk.Stmts {
					s := &blk.Stmts[si]
					switch s.Kind {
					case mir.StAsm:
						hit := false
						eachStmtRuntimeLocal(b, s, func(l mir.LocalID) {
							if hs[l] {
								hit = true
							}
						})
						if hit {
							hasEnd[target] = false
						}
					case mir.StJoin:
						if hs[s.Local] {
							hasEnd[target] = false
						}
					case mir.StAssign:
						rv := &s.Rvalue
						switch rv.Kind {
						case mir.RvUse:
							if carriesHolder(rv.A, hs) && derive(target, s.Place, hs) {
								changed = true
							}
						case mir.RvRef, mir.RvSlice:
							// &*h, &h.f, h[i..j] and h.s[i..j] all point into target or at
							// a holder's own slot.
							if hs[rv.Place.Local] && derive(target, s.Place, hs) {
								changed = true
							}
						case mir.RvCast:
							if opReadsAny(rv.A, hs) {
								if rv.Cast == mir.CastNarrow && s.Place.Proj.Len == 0 && s.Place.Local != mir.ReturnLocal && int(s.Place.Local) > int(b.ParamCount) && isPtrLikeType(b.PlaceType(s.Place)) {
									if !hs[s.Place.Local] {
										hs[s.Place.Local] = true
										changed = true
									}
								} else {
									hasEnd[target] = false
								}
							}
						case mir.RvAggregate, mir.RvRepeat:
							for _, o := range b.Operands[rv.Ops.Start:rv.Ops.End()] {
								if opReadsAny(o, hs) {
									hasEnd[target] = false
								}
							}
							if rv.Kind == mir.RvRepeat && opReadsAny(rv.A, hs) {
								hasEnd[target] = false
							}
						}
					}
					if !hasEnd[target] {
						break
					}
				}
				if !hasEnd[target] {
					break
				}
				t := &blk.Term
				if isCall(t) {
					passed := false
					for _, a := range b.Args[t.Args.Start:t.Args.End()] {
						if carriesHolder(a.Operand, hs) {
							passed = true
							break
						}
					}
					if passed || opReadsAny(t.Callee.Value, hs) {
						esc, retPtr := callEscapesArg(t)
						if esc {
							hasEnd[target] = false
						} else if retPtr && derive(target, t.Dest, hs) {
							changed = true
						}
					}
				} else if t.Kind == mir.TermReturn && hs[mir.ReturnLocal] {
					hasEnd[target] = false
				}
			}
		}
		if !hasEnd[target] {
			continue
		}
		// Ensure no holder in hs is readable on any reachable path after StScopeEnd(target)
		// before being completely overwritten.
		for h := range hs {
			if !hasEnd[target] {
				break
			}
			if holderUsedAfterScopeEnd(b, inRPO, target, h) {
				hasEnd[target] = false
			}
		}
	}
}

func holderUsedAfterScopeEnd(b *mir.Body, inRPO []bool, target, holder mir.LocalID) bool {
	isPlainKill := func(s *mir.Statement) bool {
		if s.Kind != mir.StAssign || s.Place.Local != holder || s.Place.Proj.Len != 0 {
			return false
		}
		// Only a kill if RHS does not itself read holder before overwriting it.
		readsHolder := false
		rv := &s.Rvalue
		switch rv.Kind {
		case mir.RvRef, mir.RvSlice, mir.RvLen, mir.RvDiscriminant:
			placeLocals(b, rv.Place, func(l mir.LocalID) {
				if l == holder {
					readsHolder = true
				}
			})
		}
		operandLocals(b, rv.A, func(l mir.LocalID) {
			if l == holder {
				readsHolder = true
			}
		})
		operandLocals(b, rv.B, func(l mir.LocalID) {
			if l == holder {
				readsHolder = true
			}
		})
		for _, o := range b.Operands[rv.Ops.Start:rv.Ops.End()] {
			operandLocals(b, o, func(l mir.LocalID) {
				if l == holder {
					readsHolder = true
				}
			})
		}
		return !readsHolder
	}
	stmtUsesHolder := func(s *mir.Statement) bool {
		used := false
		eachStmtRuntimeLocal(b, s, func(l mir.LocalID) {
			if l == holder {
				used = true
			}
		})
		return used
	}
	termUsesHolder := func(t *mir.Terminator) bool {
		used := false
		eachTermRuntimeLocal(b, t, func(l mir.LocalID) {
			if l == holder {
				used = true
			}
		})
		return used
	}

	visited := make([]bool, len(b.Blocks))
	var queue []int
	scanFrom := func(bi, startStmt int) bool {
		blk := &b.Blocks[bi]
		for si := startStmt; si < len(blk.Stmts); si++ {
			s := &blk.Stmts[si]
			if s.Kind == mir.StScopeEnd {
				continue
			}
			if isPlainKill(s) {
				return false // overwritten cleanly before any read
			}
			if stmtUsesHolder(s) {
				return true
			}
		}
		if termUsesHolder(&blk.Term) {
			return true
		}
		for _, succ := range b.Successors(mir.BlockID(bi), nil) {
			si := int(succ)
			if si < len(inRPO) && inRPO[si] && !visited[si] {
				visited[si] = true
				queue = append(queue, si)
			}
		}
		return false
	}

	for bi, ok := range inRPO {
		if !ok {
			continue
		}
		blk := &b.Blocks[bi]
		for si := range blk.Stmts {
			s := &blk.Stmts[si]
			if s.Kind == mir.StScopeEnd && s.Local == target {
				if scanFrom(bi, si+1) {
					return true
				}
			}
		}
	}
	for len(queue) > 0 {
		bi := queue[len(queue)-1]
		queue = queue[:len(queue)-1]
		if scanFrom(bi, 0) {
			return true
		}
	}
	return false
}
