// Why: post-mono release rewrites (FoldProvedBounds, InlineLeaves,
// VersionLoops) leave behind orphaned panic blocks, redundant LocalTemp
// copies and dead pure temporaries that inflate downstream IR and compile time
// while pre-codegen MIR kept by eval and caches must remain untouched.
//
// What: CleanMIR, running iterative unreachable-block pruning, trivial
// LocalTemp copy propagation, constant-switch folding and dead pure
// LocalTemp elimination on a private clone of a release MIR body.
//
// How: mutates only a deep clone created when the first simplification fires;
// preserves LoopInfo header/exit anchors (like mono's prune), respects
// aliasing (RvRef, RvSlice, StAsm), preserves all trapping operations (signed
// checked arithmetic, div/rem/shift, CastChecked, ProjDeref, ProjIndex), and
// never touches linear moves or non-LocalTemp locals.

package lower

import (
	"slices"

	"mk/internal/mir"
	"mk/internal/types"
)

// CleanMIR simplifies a post-mono release MIR body without mutating b.
// It returns b unchanged when no simplification applies, or a fresh cloned body
// when any pass makes progress.
func CleanMIR(cfg *Config, b *mir.Body) *mir.Body {
	if b == nil || len(b.Blocks) == 0 || cfg == nil {
		return b
	}
	var c *mir.Body
	clone := func() *mir.Body {
		if c == nil {
			c = cloneForClean(b)
		}
		return c
	}
	cur := b
	for range 4 {
		progressed := false
		if nb, ok := pruneUnreachableClean(cur, c == nil); ok {
			cur = nb
			c = nb
			progressed = true
		}
		if propCopiesClean(cur, clone) {
			cur = c
			progressed = true
		}
		if foldSwitchesClean(cfg.Types, cur, clone) {
			cur = c
			progressed = true
		}
		if dceTempsClean(cfg.Types, cur, clone) {
			cur = c
			progressed = true
		}
		if !progressed {
			break
		}
	}
	if c == nil {
		return b
	}
	if nb, ok := pruneUnreachableClean(cur, false); ok {
		cur = nb
	}
	return cur
}

func cloneForClean(b *mir.Body) *mir.Body {
	c := *b
	c.Locals = slices.Clone(b.Locals)
	c.Blocks = make([]mir.Block, len(b.Blocks))
	for i := range b.Blocks {
		c.Blocks[i] = b.Blocks[i]
		c.Blocks[i].Stmts = slices.Clone(b.Blocks[i].Stmts)
	}
	c.Projections = slices.Clone(b.Projections)
	c.GenericArgs = slices.Clone(b.GenericArgs)
	c.Operands = slices.Clone(b.Operands)
	c.Args = slices.Clone(b.Args)
	c.Cases = slices.Clone(b.Cases)
	c.Loops = slices.Clone(b.Loops)
	c.Defers = slices.Clone(b.Defers)
	c.Asms = slices.Clone(b.Asms)
	c.Spans = slices.Clone(b.Spans)
	return &c
}

// pruneUnreachableClean removes blocks unreachable from EntryBlock (such as
// orphaned TermPanic blocks left behind after FoldProvedBounds) while keeping
// loop Header/Exit anchors for any surviving LoopInfo entries.
func pruneUnreachableClean(b *mir.Body, needClone bool) (*mir.Body, bool) {
	n := len(b.Blocks)
	live := make([]bool, n)
	var stack, buf []mir.BlockID
	mark := func(id mir.BlockID) {
		if int(id) < n && !live[id] {
			live[id] = true
			stack = append(stack, id)
		}
	}
	mark(mir.EntryBlock)
	for len(stack) > 0 {
		id := stack[len(stack)-1]
		stack = stack[:len(stack)-1]
		buf = b.Successors(id, buf[:0])
		for _, s := range buf {
			mark(s)
		}
	}
	anchor := make([]bool, n)
	for _, lp := range b.Loops {
		if int(lp.Header) < n && !live[lp.Header] {
			anchor[lp.Header] = true
		}
		if lp.Exit != mir.NoBlock && int(lp.Exit) < n && !live[lp.Exit] {
			anchor[lp.Exit] = true
		}
	}
	keepCount := 0
	for i := range b.Blocks {
		if live[i] || anchor[i] {
			keepCount++
		}
	}
	if keepCount == n {
		return b, false
	}
	nb := b
	if needClone {
		nb = cloneForClean(b)
	}
	remap := make([]mir.BlockID, n)
	out := make([]mir.Block, 0, keepCount)
	for i := range nb.Blocks {
		if !live[i] && !anchor[i] {
			remap[i] = mir.NoBlock
			continue
		}
		remap[i] = mir.BlockID(len(out))
		blk := nb.Blocks[i]
		if anchor[i] {
			blk.Stmts = nil
			blk.Term = mir.Terminator{Kind: mir.TermUnreachable, Span: blk.Term.Span}
		}
		out = append(out, blk)
	}
	to := func(id mir.BlockID) mir.BlockID {
		if id == mir.NoBlock {
			return mir.NoBlock
		}
		return remap[id]
	}
	for i := range out {
		t := &out[i].Term
		switch t.Kind {
		case mir.TermGoto:
			t.Target = to(t.Target)
		case mir.TermSwitch:
			for ci := t.Cases.Start; ci < t.Cases.End(); ci++ {
				nb.Cases[ci].Target = to(nb.Cases[ci].Target)
			}
			t.Default = to(t.Default)
		case mir.TermCall:
			t.Target = to(t.Target)
			if t.HasErr {
				t.Err.Block = to(t.Err.Block)
			}
		case mir.TermTypeTest, mir.TermOnerrGuard:
			t.Yes, t.No = to(t.Yes), to(t.No)
		}
	}
	for i := range nb.Loops {
		nb.Loops[i].Header = to(nb.Loops[i].Header)
		if nb.Loops[i].Exit != mir.NoBlock {
			nb.Loops[i].Exit = to(nb.Loops[i].Exit)
		}
	}
	nb.Blocks = out
	return nb, true
}

func cleanLocalInfo(b *mir.Body) (addressed []bool, hasScopeEnd []bool, defCount []int) {
	nl := len(b.Locals)
	addressed = make([]bool, nl)
	hasScopeEnd = make([]bool, nl)
	defCount = make([]int, nl)
	noteAsm := func(a *mir.Asm) {
		for _, op := range a.Operands {
			switch op.Kind {
			case mir.AsmIn:
				noteOperandLocals(b, op.In, addressed)
			case mir.AsmOut, mir.AsmLateOut:
				if op.Out.Local != mir.NoLocal {
					addressed[op.Out.Local] = true
					defCount[op.Out.Local]++
				}
			case mir.AsmInOut, mir.AsmInLateOut:
				noteOperandLocals(b, op.In, addressed)
				if op.Out.Local != mir.NoLocal {
					addressed[op.Out.Local] = true
					defCount[op.Out.Local]++
				}
			}
		}
	}
	for i := range b.Blocks {
		blk := &b.Blocks[i]
		for si := range blk.Stmts {
			s := &blk.Stmts[si]
			switch s.Kind {
			case mir.StAssign:
				defCount[s.Place.Local]++
				if s.Rvalue.Kind == mir.RvRef || s.Rvalue.Kind == mir.RvSlice {
					addressed[s.Rvalue.Place.Local] = true
				}
			case mir.StScopeEnd:
				hasScopeEnd[s.Local] = true
			case mir.StJoin:
				defCount[s.Local]++
			case mir.StAsm:
				noteAsm(&b.Asms[s.Asm])
			}
		}
		t := &blk.Term
		if t.Kind == mir.TermCall || t.Kind == mir.TermTailCall {
			defCount[t.Dest.Local]++
			if t.Kind == mir.TermCall && t.Spawn != mir.NoLocal {
				addressed[t.Spawn] = true
				defCount[t.Spawn]++
			}
			if t.HasErr {
				defCount[t.Err.Error]++
			}
		}
	}
	return addressed, hasScopeEnd, defCount
}

func noteOperandLocals(b *mir.Body, o mir.Operand, addressed []bool) {
	if (o.Kind == mir.OpCopy || o.Kind == mir.OpMove) && o.Place.Proj.Len == 0 {
		addressed[o.Place.Local] = true
	}
}

type cleanCopy struct {
	op     mir.Operand
	src    mir.LocalID
	srcVer uint64
}

type globalCopy struct {
	op     mir.Operand
	src    mir.LocalID
	defBlk int
}

// propCopiesClean propagates trivial LocalTemp copies (OpImm, OpConst, and
// unmodified whole-local OpCopy) intra-block and across dominated blocks.
func propCopiesClean(b *mir.Body, clone func() *mir.Body) bool {
	addressed, hasScopeEnd, defCount := cleanLocalInfo(b)
	nl := len(b.Locals)
	global := findGlobalCopies(b, addressed, hasScopeEnd, defCount)
	var idom, rpo, order []int
	if len(global) > 0 {
		rpo, order = cleanRPO(b)
		idom = cleanDoms(b, rpo, order)
	}
	changed := false
	cur := b
	ver := make([]uint64, nl)
	avail := make(map[mir.LocalID]cleanCopy)

	resolveOp := func(bi int, o mir.Operand, isArgMove bool) (mir.Operand, bool) {
		if o.Kind != mir.OpCopy || o.Place.Proj.Len != 0 || isArgMove {
			return o, false
		}
		l := o.Place.Local
		if cp, ok := avail[l]; ok {
			if cp.op.Kind != mir.OpCopy || cp.srcVer == ver[cp.src] {
				return cp.op, true
			}
		}
		if gcp, ok := global[l]; ok && gcp.defBlk != bi && len(idom) > 0 && cleanDominates(idom, order, gcp.defBlk, bi) {
			return gcp.op, true
		}
		return o, false
	}

	resolveIndex := func(bi int, pr *mir.Projection) bool {
		if pr.Kind != mir.ProjIndex {
			return false
		}
		l := mir.LocalID(pr.A)
		if cp, ok := avail[l]; ok && cp.op.Kind == mir.OpCopy && cp.srcVer == ver[cp.src] {
			pr.A = uint32(cp.src)
			return true
		}
		if gcp, ok := global[l]; ok && gcp.defBlk != bi && gcp.op.Kind == mir.OpCopy && len(idom) > 0 && cleanDominates(idom, order, gcp.defBlk, bi) {
			pr.A = uint32(gcp.src)
			return true
		}
		return false
	}

	rewritePlace := func(bi int, p mir.Place) {
		for k := p.Proj.Start; k < p.Proj.End(); k++ {
			pr := cur.Projections[k]
			if pr.Kind == mir.ProjIndex {
				old := cur.Projections[k]
				if resolveIndex(bi, &pr) && pr != old {
					cur = clone()
					cur.Projections[k] = pr
					changed = true
				}
			}
		}
	}

	rewriteOp := func(bi int, get func() mir.Operand, set func(mir.Operand), isArgMove bool) {
		o := get()
		rewritePlace(bi, o.Place)
		if rep, ok := resolveOp(bi, o, isArgMove); ok && rep != o {
			cur = clone()
			set(rep)
			changed = true
		}
	}

	for bi := range b.Blocks {
		clear(avail)
		blk := &cur.Blocks[bi]
		for si := 0; si < len(cur.Blocks[bi].Stmts); si++ {
			blk = &cur.Blocks[bi]
			s := &blk.Stmts[si]
			switch s.Kind {
			case mir.StAssign:
				rewritePlace(bi, s.Place)
				switch s.Rvalue.Kind {
				case mir.RvLen, mir.RvDiscriminant:
					rewritePlace(bi, s.Rvalue.Place)
				}
				rewriteOp(bi, func() mir.Operand { return cur.Blocks[bi].Stmts[si].Rvalue.A }, func(op mir.Operand) {
					cur.Blocks[bi].Stmts[si].Rvalue.A = op
				}, false)
				rewriteOp(bi, func() mir.Operand { return cur.Blocks[bi].Stmts[si].Rvalue.B }, func(op mir.Operand) {
					cur.Blocks[bi].Stmts[si].Rvalue.B = op
				}, false)
				ops := cur.Blocks[bi].Stmts[si].Rvalue.Ops
				for oi := ops.Start; oi < ops.End(); oi++ {
					rewriteOp(bi, func() mir.Operand { return cur.Operands[oi] }, func(op mir.Operand) {
						cur.Operands[oi] = op
					}, false)
				}
				s = &cur.Blocks[bi].Stmts[si]
				w := s.Place.Local
				ver[w]++
				delete(avail, w)
				if s.Place.Proj.Len == 0 && cur.Locals[w].Kind == mir.LocalTemp && !addressed[w] && s.Rvalue.Kind == mir.RvUse {
					op := s.Rvalue.A
					switch op.Kind {
					case mir.OpImm, mir.OpConst:
						if cur.Locals[w].Type == op.Type {
							avail[w] = cleanCopy{op: op}
						}
					case mir.OpCopy:
						src := op.Place.Local
						if op.Place.Proj.Len == 0 && src != w && !addressed[src] && cur.Locals[w].Type == cur.Locals[src].Type {
							avail[w] = cleanCopy{op: op, src: src, srcVer: ver[src]}
						}
					}
				}
			case mir.StJoin:
				ver[s.Local]++
				delete(avail, s.Local)
			case mir.StScopeEnd:
				ver[s.Local]++
				delete(avail, s.Local)
			case mir.StAsm:
				for _, op := range cur.Asms[s.Asm].Operands {
					if op.Out.Local != mir.NoLocal {
						ver[op.Out.Local]++
						delete(avail, op.Out.Local)
					}
				}
			}
		}
		t := &cur.Blocks[bi].Term
		switch t.Kind {
		case mir.TermSwitch:
			rewriteOp(bi, func() mir.Operand { return cur.Blocks[bi].Term.On }, func(op mir.Operand) {
				cur.Blocks[bi].Term.On = op
			}, false)
		case mir.TermCall, mir.TermTailCall:
			rewriteOp(bi, func() mir.Operand { return cur.Blocks[bi].Term.Callee.Value }, func(op mir.Operand) {
				cur.Blocks[bi].Term.Callee.Value = op
			}, false)
			args := cur.Blocks[bi].Term.Args
			for ai := args.Start; ai < args.End(); ai++ {
				move := cur.Args[ai].Mode != mir.ArgCopy
				rewriteOp(bi, func() mir.Operand { return cur.Args[ai].Operand }, func(op mir.Operand) {
					cur.Args[ai].Operand = op
				}, move)
			}
		case mir.TermPanic:
			if t.HasMsg {
				rewriteOp(bi, func() mir.Operand { return cur.Blocks[bi].Term.Msg }, func(op mir.Operand) {
					cur.Blocks[bi].Term.Msg = op
				}, false)
			}
		}
	}
	return changed
}

func findGlobalCopies(b *mir.Body, addressed, hasScopeEnd []bool, defCount []int) map[mir.LocalID]globalCopy {
	out := map[mir.LocalID]globalCopy{}
	singleSrcDef := make([]int, len(b.Locals))
	for i := range singleSrcDef {
		singleSrcDef[i] = -1
	}
	for bi := range b.Blocks {
		for si := range b.Blocks[bi].Stmts {
			s := &b.Blocks[bi].Stmts[si]
			if s.Kind == mir.StAssign && s.Place.Proj.Len == 0 && defCount[s.Place.Local] == 1 {
				singleSrcDef[s.Place.Local] = bi
			}
		}
	}
	var rpo, order, idom []int
	initDom := func() {
		if idom == nil {
			rpo, order = cleanRPO(b)
			idom = cleanDoms(b, rpo, order)
		}
	}
	for bi := range b.Blocks {
		for si := range b.Blocks[bi].Stmts {
			s := &b.Blocks[bi].Stmts[si]
			if s.Kind != mir.StAssign || s.Place.Proj.Len != 0 || s.Rvalue.Kind != mir.RvUse {
				continue
			}
			w := s.Place.Local
			if b.Locals[w].Kind != mir.LocalTemp || addressed[w] || defCount[w] != 1 {
				continue
			}
			op := s.Rvalue.A
			switch op.Kind {
			case mir.OpImm, mir.OpConst:
				if b.Locals[w].Type == op.Type {
					out[w] = globalCopy{op: op, defBlk: bi}
				}
			case mir.OpCopy:
				src := op.Place.Local
				if op.Place.Proj.Len != 0 || src == w || addressed[src] || hasScopeEnd[src] || b.Locals[w].Type != b.Locals[src].Type {
					continue
				}
				if defCount[src] == 0 && int(src) >= 1 && int(src) <= int(b.ParamCount) {
					out[w] = globalCopy{op: op, src: src, defBlk: bi}
					continue
				}
				if defCount[src] == 1 && singleSrcDef[src] >= 0 && singleSrcDef[src] != bi {
					initDom()
					if cleanDominates(idom, order, singleSrcDef[src], bi) {
						out[w] = globalCopy{op: op, src: src, defBlk: bi}
					}
				}
			}
		}
	}
	return out
}

func cleanRPO(b *mir.Body) ([]int, []int) {
	n := len(b.Blocks)
	order := make([]int, n)
	for i := range order {
		order[i] = -1
	}
	seen := make([]bool, n)
	var post []int
	type frame struct {
		bi   int
		succ []mir.BlockID
		k    int
	}
	stack := []frame{{bi: 0, succ: b.Successors(0, nil)}}
	seen[0] = true
	for len(stack) > 0 {
		top := &stack[len(stack)-1]
		if top.k < len(top.succ) {
			s := int(top.succ[top.k])
			top.k++
			if s >= 0 && s < n && !seen[s] {
				seen[s] = true
				stack = append(stack, frame{bi: s, succ: b.Successors(mir.BlockID(s), nil)})
			}
			continue
		}
		post = append(post, top.bi)
		stack = stack[:len(stack)-1]
	}
	rpo := make([]int, len(post))
	for i, bi := range post {
		rpo[len(post)-1-i] = bi
	}
	for i, bi := range rpo {
		order[bi] = i
	}
	return rpo, order
}

func cleanDoms(b *mir.Body, rpo, order []int) []int {
	n := len(b.Blocks)
	preds := make([][]int, n)
	var buf []mir.BlockID
	for _, bi := range rpo {
		buf = b.Successors(mir.BlockID(bi), buf[:0])
		for _, s := range buf {
			if int(s) < n && order[s] >= 0 {
				preds[s] = append(preds[s], bi)
			}
		}
	}
	idom := make([]int, n)
	for i := range idom {
		idom[i] = -1
	}
	idom[0] = 0
	intersect := func(a, c int) int {
		for a != c {
			for order[a] > order[c] {
				a = idom[a]
			}
			for order[c] > order[a] {
				c = idom[c]
			}
		}
		return a
	}
	for changed := true; changed; {
		changed = false
		for _, bi := range rpo[1:] {
			nd := -1
			for _, p := range preds[bi] {
				if idom[p] < 0 {
					continue
				}
				if nd < 0 {
					nd = p
				} else {
					nd = intersect(p, nd)
				}
			}
			if nd >= 0 && idom[bi] != nd {
				idom[bi] = nd
				changed = true
			}
		}
	}
	return idom
}

func cleanDominates(idom, order []int, a, b int) bool {
	if a < 0 || b < 0 || a >= len(idom) || b >= len(idom) || order[a] < 0 || order[b] < 0 {
		return false
	}
	for b != a {
		if order[b] <= order[a] || idom[b] == b || idom[b] < 0 {
			return false
		}
		b = idom[b]
	}
	return true
}

// foldSwitchesClean folds constant-switched TermSwitch terminators or switches
// whose cases and default all target the same block into TermGoto.
func foldSwitchesClean(tab *types.Table, b *mir.Body, clone func() *mir.Body) bool {
	changed := false
	cur := b
	for bi := range b.Blocks {
		t := &cur.Blocks[bi].Term
		if t.Kind != mir.TermSwitch {
			continue
		}
		cases := cur.Cases[t.Cases.Start:t.Cases.End()]
		if t.On.Kind == mir.OpImm {
			target := t.Default
			mk := switchTypeMask(tab, t.On.Type)
			v := t.On.Bits & mk
			for _, cs := range cases {
				if cs.Value&mk == v {
					target = cs.Target
					break
				}
			}
			if target != mir.NoBlock {
				cur = clone()
				cur.Blocks[bi].Term = mir.Terminator{Kind: mir.TermGoto, Target: target, Span: t.Span}
				changed = true
				continue
			}
		}
		if t.Default != mir.NoBlock {
			same := true
			for _, cs := range cases {
				if cs.Target != t.Default {
					same = false
					break
				}
			}
			if same {
				cur = clone()
				cur.Blocks[bi].Term = mir.Terminator{Kind: mir.TermGoto, Target: t.Default, Span: t.Span}
				changed = true
			}
		}
	}
	return changed
}

func switchTypeMask(tab *types.Table, t types.TypeID) uint64 {
	if tab == nil {
		return ^uint64(0)
	}
	if t == types.Bool {
		return 1
	}
	ty := tab.Get(t)
	if ty.Kind == types.KChar {
		return 0xffffffff
	}
	if ty.IsInteger() && ty.Bits > 0 && ty.Bits < 64 {
		return (uint64(1) << ty.Bits) - 1
	}
	return ^uint64(0)
}

// dceTempsClean deletes dead pure StAssign statements targeting whole LocalTemp
// locals with zero reads, iterating until fixpoint, and drops orphaned StScopeEnd
// markers for locals whose writes are all gone.
func dceTempsClean(tab *types.Table, b *mir.Body, clone func() *mir.Body) bool {
	addressed, _, _ := cleanLocalInfo(b)
	cur := b
	changed := false
	for {
		reads := make([]int, len(cur.Locals))
		writes := make([]int, len(cur.Locals))
		markPlaceReads := func(p mir.Place) {
			if p.Proj.Len > 0 {
				reads[p.Local]++
			}
			for _, pr := range cur.Projections[p.Proj.Start:p.Proj.End()] {
				if pr.Kind == mir.ProjIndex {
					reads[pr.A]++
				}
			}
		}
		markOp := func(o mir.Operand) {
			if o.Kind == mir.OpCopy || o.Kind == mir.OpMove {
				reads[o.Place.Local]++
				markPlaceReads(o.Place)
			}
		}
		for bi := range cur.Blocks {
			blk := &cur.Blocks[bi]
			for si := range blk.Stmts {
				s := &blk.Stmts[si]
				switch s.Kind {
				case mir.StAssign:
					writes[s.Place.Local]++
					markPlaceReads(s.Place)
					rv := &s.Rvalue
					switch rv.Kind {
					case mir.RvRef, mir.RvSlice, mir.RvLen, mir.RvDiscriminant:
						reads[rv.Place.Local]++
						markPlaceReads(rv.Place)
					}
					markOp(rv.A)
					markOp(rv.B)
					for _, o := range cur.Operands[rv.Ops.Start:rv.Ops.End()] {
						markOp(o)
					}
				case mir.StJoin:
					reads[s.Local]++
					writes[s.Local]++
				case mir.StConsume:
					// A consume moves its place out: a read of its local
					// and of each index local in it.
					reads[s.Place.Local]++
					markPlaceReads(s.Place)
				case mir.StAsm:
					for _, op := range cur.Asms[s.Asm].Operands {
						if op.Kind == mir.AsmIn || op.Kind == mir.AsmInOut || op.Kind == mir.AsmInLateOut {
							markOp(op.In)
						}
						if op.Out.Local != mir.NoLocal && (op.Kind == mir.AsmOut || op.Kind == mir.AsmLateOut || op.Kind == mir.AsmInOut || op.Kind == mir.AsmInLateOut) {
							writes[op.Out.Local]++
							markPlaceReads(op.Out)
						}
					}
				}
			}
			t := &blk.Term
			switch t.Kind {
			case mir.TermSwitch:
				markOp(t.On)
			case mir.TermCall, mir.TermTailCall:
				writes[t.Dest.Local]++
				markPlaceReads(t.Dest)
				markOp(t.Callee.Value)
				for _, a := range cur.Args[t.Args.Start:t.Args.End()] {
					markOp(a.Operand)
				}
				if t.Kind == mir.TermCall && t.Spawn != mir.NoLocal {
					reads[t.Spawn]++
				}
				if t.HasErr {
					reads[t.Err.Error]++
					writes[t.Err.Error]++
				}
			case mir.TermPanic:
				if t.HasMsg {
					markOp(t.Msg)
				}
			case mir.TermReturn:
				reads[mir.ReturnLocal]++
			}
		}

		passChanged := false
		for bi := range cur.Blocks {
			keep := 0
			droppedHere := false
			nstmts := len(cur.Blocks[bi].Stmts)
			for si := range nstmts {
				s := cur.Blocks[bi].Stmts[si]
				if s.Kind == mir.StAssign && s.Place.Proj.Len == 0 {
					l := s.Place.Local
					if cur.Locals[l].Kind == mir.LocalTemp && !addressed[l] && reads[l] == 0 && pureCleanRvalue(cur, tab, &s.Rvalue) {
						if !droppedHere {
							cur = clone()
							droppedHere = true
						}
						continue
					}
				}
				if droppedHere {
					cur.Blocks[bi].Stmts[keep] = s
				}
				keep++
			}
			if droppedHere {
				cur.Blocks[bi].Stmts = cur.Blocks[bi].Stmts[:keep]
				passChanged = true
			}
		}
		if !passChanged {
			break
		}
		changed = true
	}

	// Remove StScopeEnd statements for eliminated LocalTemp locals that now have
	// zero remaining mentions anywhere in the body.
	used := make([]bool, len(cur.Locals))
	for bi := range cur.Blocks {
		blk := &cur.Blocks[bi]
		for si := range blk.Stmts {
			s := &blk.Stmts[si]
			if s.Kind == mir.StScopeEnd {
				continue
			}
			markUsedStmt(cur, s, used)
		}
		markUsedTerm(cur, &blk.Term, used)
	}
	for bi := range cur.Blocks {
		keep := 0
		dropped := false
		nstmts := len(cur.Blocks[bi].Stmts)
		for si := range nstmts {
			s := cur.Blocks[bi].Stmts[si]
			if s.Kind == mir.StScopeEnd && cur.Locals[s.Local].Kind == mir.LocalTemp && !used[s.Local] {
				if !dropped {
					cur = clone()
					dropped = true
				}
				continue
			}
			if dropped {
				cur.Blocks[bi].Stmts[keep] = s
			}
			keep++
		}
		if dropped {
			cur.Blocks[bi].Stmts = cur.Blocks[bi].Stmts[:keep]
			changed = true
		}
	}
	return changed
}

func markUsedStmt(b *mir.Body, s *mir.Statement, used []bool) {
	markPlace := func(p mir.Place) {
		used[p.Local] = true
		for _, pr := range b.Projections[p.Proj.Start:p.Proj.End()] {
			if pr.Kind == mir.ProjIndex {
				used[pr.A] = true
			}
		}
	}
	markOp := func(o mir.Operand) {
		if o.Kind == mir.OpCopy || o.Kind == mir.OpMove {
			markPlace(o.Place)
		}
	}
	switch s.Kind {
	case mir.StAssign:
		markPlace(s.Place)
		rv := &s.Rvalue
		switch rv.Kind {
		case mir.RvRef, mir.RvSlice, mir.RvLen, mir.RvDiscriminant:
			markPlace(rv.Place)
		}
		markOp(rv.A)
		markOp(rv.B)
		for _, o := range b.Operands[rv.Ops.Start:rv.Ops.End()] {
			markOp(o)
		}
	case mir.StJoin:
		used[s.Local] = true
	case mir.StConsume:
		markPlace(s.Place)
	case mir.StAsm:
		for _, op := range b.Asms[s.Asm].Operands {
			markOp(op.In)
			if op.Out.Local != mir.NoLocal {
				markPlace(op.Out)
			}
		}
	}
}

func markUsedTerm(b *mir.Body, t *mir.Terminator, used []bool) {
	markOp := func(o mir.Operand) {
		if o.Kind == mir.OpCopy || o.Kind == mir.OpMove {
			used[o.Place.Local] = true
			for _, pr := range b.Projections[o.Place.Proj.Start:o.Place.Proj.End()] {
				if pr.Kind == mir.ProjIndex {
					used[pr.A] = true
				}
			}
		}
	}
	switch t.Kind {
	case mir.TermSwitch:
		markOp(t.On)
	case mir.TermCall, mir.TermTailCall:
		used[t.Dest.Local] = true
		markOp(t.Callee.Value)
		for _, a := range b.Args[t.Args.Start:t.Args.End()] {
			markOp(a.Operand)
		}
		if t.Kind == mir.TermCall && t.Spawn != mir.NoLocal {
			used[t.Spawn] = true
		}
		if t.HasErr {
			used[t.Err.Error] = true
		}
	case mir.TermPanic:
		if t.HasMsg {
			markOp(t.Msg)
		}
	case mir.TermReturn:
		used[mir.ReturnLocal] = true
	}
}

func pureCleanRvalue(b *mir.Body, tab *types.Table, rv *mir.Rvalue) bool {
	purePlace := func(p mir.Place) bool {
		for _, pr := range b.Projections[p.Proj.Start:p.Proj.End()] {
			if pr.Kind != mir.ProjField {
				return false
			}
		}
		return true
	}
	pureOp := func(o mir.Operand) bool {
		switch o.Kind {
		case mir.OpImm, mir.OpConst:
			return true
		case mir.OpCopy:
			return purePlace(o.Place)
		case mir.OpMove:
			return scalarOK(tab, b.OperandType(o)) && purePlace(o.Place)
		}
		return false
	}
	switch rv.Kind {
	case mir.RvUse:
		return pureOp(rv.A)
	case mir.RvUnary:
		if rv.Un == mir.Neg && tab.Get(rv.Type).Kind != types.KFloat {
			return false // signed integer Neg can trap on MinInt
		}
		return pureOp(rv.A)
	case mir.RvBinary:
		if !pureOp(rv.A) || !pureOp(rv.B) {
			return false
		}
		switch rv.Bin {
		case mir.AddNoWrap, mir.SubNoWrap, mir.MulNoWrap,
			mir.AddWrap, mir.SubWrap, mir.MulWrap,
			mir.BitAnd, mir.BitOr, mir.BitXor,
			mir.Eq, mir.Ne, mir.Lt, mir.Le, mir.Gt, mir.Ge:
			return true
		case mir.Add, mir.Sub, mir.Mul, mir.Div:
			return tab.Get(rv.Type).Kind == types.KFloat
		}
		return false
	case mir.RvCast:
		switch rv.Cast {
		case mir.CastLossless, mir.CastTrunc, mir.CastNarrow, mir.CastWidenErrors:
			return pureOp(rv.A)
		}
		return false
	case mir.RvLen, mir.RvDiscriminant:
		return purePlace(rv.Place)
	case mir.RvRepeat:
		return pureOp(rv.A)
	case mir.RvAggregate:
		for _, o := range b.Operands[rv.Ops.Start:rv.Ops.End()] {
			if !pureOp(o) {
				return false
			}
		}
		return true
	case mir.RvSizeOf, mir.RvAlignOf, mir.RvFieldCount, mir.RvFnRef, mir.RvGlobalRef, mir.RvConstRef, mir.RvTypeIs, mir.RvFieldName, mir.RvConstArg, mir.RvZero:
		return true
	}
	return false
}
