// Why: both SPIR-V 1.6 (structured control flow via OpSelectionMerge /
// OpLoopMerge) and HLSL (structured if / switch / loop statements) require
// structured control flow and uniform barrier execution (E1305).
//
// What: CFG structurization (MIR basic blocks -> structured []Stmt) using
// dominators, natural loops, post-dominators, and loop-exit dispatch when
// needed, plus static barrier uniformity verification (E1305).
//
// How: panic-only trap blocks (bounds checks, exhaustiveness) are pruned first
// since GPU ops use branchless/clamped guards instead of trapping. Cooper-
// Harvey-Kennedy dominators find natural loops and back-edges; forward post-
// dominators find the merge of a loop's exits; joins.go places the blocks that
// branches share. Uniformity runs
// a fixed-point dataflow analysis on the final structured IR (after inlining)
// so barriers in divergent branches or after conditional returns report E1305.

package gpuir

import (
	"sort"

	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

// inlineExitBlock is a synthetic sentinel BlockID targeting the outer exit of
// an inlined helper's wrapper StLoop.
const inlineExitBlock mir.BlockID = mir.BlockID(0xfffffffe)

// cfgInfo holds precomputed control-flow structure for one MIR body.
type cfgInfo struct {
	b           *mir.Body
	n           int
	panicOnly   []bool
	redirect    []mir.BlockID
	irreducible bool
	succs       [][]mir.BlockID
	preds       [][]mir.BlockID
	rpo         []mir.BlockID
	rpoIdx      []int
	idom        []mir.BlockID
	// children[b] is the blocks whose immediate dominator is b.
	children map[mir.BlockID][]mir.BlockID
	// loopBody[h] is the set of blocks inside the natural loop headed at h.
	loopBody map[mir.BlockID]map[mir.BlockID]bool
	// loopExits[h] is the sorted list of blocks outside loopBody[h] targeted
	// from inside loopBody[h].
	loopExits map[mir.BlockID][]mir.BlockID
	// loopDepth[b] is the number of enclosing natural loops.
	loopDepth []int
	// ipdom[b] is immediate post-dominator on the forward (back-edge-free) CFG.
	ipdom []mir.BlockID
}

func (c *cfgInfo) resolve(u mir.BlockID) mir.BlockID {
	if u == mir.NoBlock || u == inlineExitBlock || int(u) >= len(c.redirect) {
		return u
	}
	return c.redirect[u]
}

// needsInlineExitLoop reports whether an inlined helper can return early from
// inside a branch or loop (so it must be wrapped in a single-iteration sentinel
// StLoop to guarantee no fallthrough past early returns).
func (c *cfgInfo) needsInlineExitLoop() bool {
	retCount := 0
	for i := 0; i < c.n; i++ {
		if c.panicOnly[i] || c.rpoIdx[i] < 0 {
			continue
		}
		if c.b.Blocks[i].Term.Kind == mir.TermReturn {
			retCount++
			if c.loopDepth[i] > 0 {
				return true
			}
		}
	}
	return retCount > 1
}

func analyzeCFG(b *mir.Body) *cfgInfo {
	n := len(b.Blocks)
	c := &cfgInfo{
		b:         b,
		n:         n,
		panicOnly: make([]bool, n),
		redirect:  make([]mir.BlockID, n),
		succs:     make([][]mir.BlockID, n),
		preds:     make([][]mir.BlockID, n),
		rpoIdx:    make([]int, n),
		idom:      make([]mir.BlockID, n),
		loopBody:  map[mir.BlockID]map[mir.BlockID]bool{},
		loopExits: map[mir.BlockID][]mir.BlockID{},
		loopDepth: make([]int, n),
		ipdom:     make([]mir.BlockID, n),
	}
	for i := 0; i < n; i++ {
		c.rpoIdx[i] = -1
		c.idom[i] = mir.NoBlock
		c.ipdom[i] = mir.NoBlock
		c.redirect[i] = mir.BlockID(i)
	}
	if n == 0 {
		return c
	}

	// 1. Identify panic-only blocks bottom-up so compiler trap edges collapse cleanly.
	for i := 0; i < n; i++ {
		tk := b.Blocks[i].Term.Kind
		if tk == mir.TermPanic || tk == mir.TermUnreachable {
			c.panicOnly[i] = true
		}
	}
	for changed := true; changed; {
		changed = false
		for i := 0; i < n; i++ {
			if c.panicOnly[i] {
				continue
			}
			t := &b.Blocks[i].Term
			switch t.Kind {
			case mir.TermGoto:
				if int(t.Target) < n && c.panicOnly[t.Target] {
					c.panicOnly[i] = true
					changed = true
				}
			case mir.TermSwitch:
				allPanic := true
				for _, cs := range b.Cases[t.Cases.Start:t.Cases.End()] {
					if int(cs.Target) < n && !c.panicOnly[cs.Target] {
						allPanic = false
						break
					}
				}
				if allPanic && t.Default != mir.NoBlock && int(t.Default) < n && !c.panicOnly[t.Default] {
					allPanic = false
				}
				if allPanic {
					c.panicOnly[i] = true
					changed = true
				}
			}
		}
	}

	// 1b. Collapse pure no-op TermGoto trampolines (e.g. StScopeEnd-only blocks
	// emitted at `for cond` exits) so `fail -> exit` redirects straight to `exit`.
	isNoopGoto := func(i int) (mir.BlockID, bool) {
		if c.panicOnly[i] || b.Blocks[i].Term.Kind != mir.TermGoto {
			return mir.NoBlock, false
		}
		for _, st := range b.Blocks[i].Stmts {
			if st.Kind == mir.StAssign {
				return mir.NoBlock, false
			}
		}
		tgt := b.Blocks[i].Term.Target
		if tgt == mir.NoBlock || int(tgt) >= n || c.panicOnly[tgt] || tgt == mir.BlockID(i) {
			return mir.NoBlock, false
		}
		return tgt, true
	}
	for i := 0; i < n; i++ {
		cur := mir.BlockID(i)
		steps := 0
		for steps < n {
			next, ok := isNoopGoto(int(cur))
			if !ok {
				break
			}
			cur = next
			steps++
		}
		if steps < n {
			c.redirect[i] = cur
		}
	}

	// 2. Build raw successors ignoring panic-only edges and threading trampolines.
	addEdge := func(u, v mir.BlockID) {
		if v == mir.NoBlock || int(v) >= n || c.panicOnly[v] {
			return
		}
		v = c.resolve(v)
		if v == mir.NoBlock || int(v) >= n || c.panicOnly[v] {
			return
		}
		for _, ex := range c.succs[u] {
			if ex == v {
				return
			}
		}
		c.succs[u] = append(c.succs[u], v)
	}
	for i := 0; i < n; i++ {
		if c.panicOnly[i] || c.redirect[i] != mir.BlockID(i) {
			continue
		}
		u := mir.BlockID(i)
		t := &b.Blocks[i].Term
		switch t.Kind {
		case mir.TermGoto:
			addEdge(u, t.Target)
		case mir.TermCall:
			addEdge(u, t.Target)
		case mir.TermSwitch:
			for _, cs := range b.Cases[t.Cases.Start:t.Cases.End()] {
				addEdge(u, cs.Target)
			}
			if t.Default != mir.NoBlock {
				addEdge(u, t.Default)
			}
		}
	}

	// 3. RPO from resolved EntryBlock.
	entry := c.resolve(mir.EntryBlock)
	vis := make([]bool, n)
	var po []mir.BlockID
	var dfs func(mir.BlockID)
	dfs = func(u mir.BlockID) {
		vis[u] = true
		for _, v := range c.succs[u] {
			if !vis[v] {
				dfs(v)
			}
		}
		po = append(po, u)
	}
	if int(entry) < n && !c.panicOnly[entry] {
		dfs(entry)
	}
	c.rpo = make([]mir.BlockID, len(po))
	for i := range po {
		bID := po[len(po)-1-i]
		c.rpo[i] = bID
		c.rpoIdx[bID] = i
	}
	for _, u := range c.rpo {
		for _, v := range c.succs[u] {
			if c.rpoIdx[v] >= 0 {
				c.preds[v] = append(c.preds[v], u)
			}
		}
	}

	// 4. Cooper-Harvey-Kennedy immediate dominators.
	if len(c.rpo) > 0 {
		c.idom[entry] = entry
		intersect := func(a, b mir.BlockID) mir.BlockID {
			for a != b {
				for c.rpoIdx[a] > c.rpoIdx[b] {
					a = c.idom[a]
				}
				for c.rpoIdx[b] > c.rpoIdx[a] {
					b = c.idom[b]
				}
			}
			return a
		}
		for changed := true; changed; {
			changed = false
			for _, u := range c.rpo[1:] {
				newDom := mir.NoBlock
				for _, p := range c.preds[u] {
					if c.idom[p] == mir.NoBlock {
						continue
					}
					if newDom == mir.NoBlock {
						newDom = p
					} else {
						newDom = intersect(p, newDom)
					}
				}
				if newDom != mir.NoBlock && c.idom[u] != newDom {
					c.idom[u] = newDom
					changed = true
				}
			}
		}
	}

	c.children = map[mir.BlockID][]mir.BlockID{}
	for _, u := range c.rpo {
		if d := c.idom[u]; d != u && d != mir.NoBlock {
			c.children[d] = append(c.children[d], u)
		}
	}

	// 5. Natural loops from back-edges u -> h where h dominates u.
	for _, u := range c.rpo {
		for _, h := range c.succs[u] {
			if c.dominates(h, u) {
				body := c.loopBody[h]
				if body == nil {
					body = map[mir.BlockID]bool{h: true}
					c.loopBody[h] = body
				}
				if !body[u] {
					body[u] = true
					work := []mir.BlockID{u}
					for len(work) > 0 {
						cur := work[len(work)-1]
						work = work[:len(work)-1]
						for _, p := range c.preds[cur] {
							if !body[p] {
								body[p] = true
								work = append(work, p)
							}
						}
					}
				}
			}
		}
	}
	for h, body := range c.loopBody {
		exitSet := map[mir.BlockID]bool{}
		for u := range body {
			c.loopDepth[u]++
			for _, v := range c.succs[u] {
				if !body[v] {
					exitSet[v] = true
				}
			}
		}
		var exits []mir.BlockID
		for ex := range exitSet {
			exits = append(exits, ex)
		}
		sort.Slice(exits, func(i, j int) bool { return c.rpoIdx[exits[i]] < c.rpoIdx[exits[j]] })
		c.loopExits[h] = exits
	}

	// 6. Immediate post-dominators on the forward (back-edge-free) graph.
	c.computeForwardIPDom()
	return c
}

func (c *cfgInfo) dominates(a, b mir.BlockID) bool {
	if a == mir.NoBlock || b == mir.NoBlock || c.rpoIdx[a] < 0 || c.rpoIdx[b] < 0 {
		return false
	}
	cur := b
	for cur != a {
		next := c.idom[cur]
		if next == cur || next == mir.NoBlock {
			return false
		}
		cur = next
	}
	return true
}

func (c *cfgInfo) isBackEdge(u, v mir.BlockID) bool {
	return c.dominates(v, u)
}

func (c *cfgInfo) computeForwardIPDom() {
	if len(c.rpo) == 0 {
		return
	}
	// Synthetic virtual exit node at index n.
	exitNode := mir.BlockID(c.n)
	fwdSuccs := make([][]mir.BlockID, c.n+1)
	fwdPreds := make([][]mir.BlockID, c.n+1)
	for _, u := range c.rpo {
		hasFwd := false
		for _, v := range c.succs[u] {
			if c.isBackEdge(u, v) {
				continue
			}
			fwdSuccs[u] = append(fwdSuccs[u], v)
			fwdPreds[v] = append(fwdPreds[v], u)
			hasFwd = true
		}
		if !hasFwd {
			fwdSuccs[u] = append(fwdSuccs[u], exitNode)
			fwdPreds[exitNode] = append(fwdPreds[exitNode], u)
		}
	}
	// Detect irreducible loops: any cycle remaining in fwdSuccs after removing
	// dominator back-edges indicates a multi-entry (irreducible) loop.
	color := make([]uint8, c.n+1) // 0=unvisited, 1=active, 2=done
	var cycDFS func(mir.BlockID) bool
	cycDFS = func(u mir.BlockID) bool {
		color[u] = 1
		for _, v := range fwdSuccs[u] {
			if color[v] == 1 {
				return true
			}
			if color[v] == 0 && cycDFS(v) {
				return true
			}
		}
		color[u] = 2
		return false
	}
	for _, u := range c.rpo {
		if color[u] == 0 && cycDFS(u) {
			c.irreducible = true
			return
		}
	}
	// Reverse RPO from exitNode on reversed forward edges.
	vis := make([]bool, c.n+1)
	var po []mir.BlockID
	var dfs func(mir.BlockID)
	dfs = func(u mir.BlockID) {
		vis[u] = true
		for _, p := range fwdPreds[u] {
			if !vis[p] {
				dfs(p)
			}
		}
		po = append(po, u)
	}
	dfs(exitNode)
	rrpo := make([]mir.BlockID, len(po))
	rrpoIdx := make([]int, c.n+1)
	for i := range rrpoIdx {
		rrpoIdx[i] = -1
	}
	for i := range po {
		id := po[len(po)-1-i]
		rrpo[i] = id
		rrpoIdx[id] = i
	}
	pdom := make([]mir.BlockID, c.n+1)
	for i := range pdom {
		pdom[i] = mir.NoBlock
	}
	pdom[exitNode] = exitNode
	intersect := func(a, b mir.BlockID) mir.BlockID {
		for a != b {
			for rrpoIdx[a] > rrpoIdx[b] {
				a = pdom[a]
			}
			for rrpoIdx[b] > rrpoIdx[a] {
				b = pdom[b]
			}
		}
		return a
	}
	for changed := true; changed; {
		changed = false
		for _, u := range rrpo[1:] {
			newDom := mir.NoBlock
			for _, s := range fwdSuccs[u] {
				if pdom[s] == mir.NoBlock {
					continue
				}
				if newDom == mir.NoBlock {
					newDom = s
				} else {
					newDom = intersect(s, newDom)
				}
			}
			if newDom != mir.NoBlock && pdom[u] != newDom {
				pdom[u] = newDom
				changed = true
			}
		}
	}
	for i := 0; i < c.n; i++ {
		if pdom[i] != exitNode {
			c.ipdom[i] = pdom[i]
		}
	}
}

// loopFrame tracks an active structured StLoop during region emission.
type loopFrame struct {
	header       mir.BlockID
	exit         mir.BlockID
	body         map[mir.BlockID]bool
	isInlineExit bool    // synthetic single-iteration loop wrapping an inlined helper
	ctrlVar      LocalID // allocated only when multi-level outer breaks/continues occur
	hasCtrl      bool
	exitList     []mir.BlockID // non-primary exit targets (code 1..k)
}

func (lf *loopFrame) exitCode(target mir.BlockID) uint32 {
	for i, ex := range lf.exitList {
		if ex == target {
			return uint32(i + 1)
		}
	}
	lf.exitList = append(lf.exitList, target)
	return uint32(len(lf.exitList))
}

// emitRegion lowers MIR blocks starting at cur until stop into structured GPUIR.
func (fl *funcLower) emitRegion(cur, stop mir.BlockID, loops []*loopFrame, inlineRet LocalID, hasInlineRet bool) []Stmt {
	var out []Stmt
	cfg := fl.cfg
	for cur != mir.NoBlock && cur != stop && !cfg.panicOnly[cur] {
		cur = cfg.resolve(cur)
		if cur == mir.NoBlock || cur == stop || cfg.panicOnly[cur] {
			return out
		}
		// Check if cur jumps to an enclosing loop's header (continue) or exit (break).
		if st, handled := fl.tryLoopJump(cur, loops); handled {
			out = append(out, st...)
			return out
		}

		if st, handled := fl.pendingJoin(cur, fl.blockSpan(cur)); handled {
			return append(out, st)
		}

		// If cur is a natural loop header not yet active on the stack, emit StLoop.
		if body := cfg.loopBody[cur]; body != nil && !isActiveLoopHeader(cur, loops) {
			primaryExit := mir.NoBlock
			exits := cfg.loopExits[cur]
			if len(exits) > 0 {
				primaryExit = exits[0]
				// Prefer a MIR LoopInfo exit only when it is an actual loop exit.
				for _, li := range cfg.b.Loops {
					if cfg.resolve(li.Header) == cur && li.Exit != mir.NoBlock {
						le := cfg.resolve(li.Exit)
						for _, ex := range exits {
							if ex == le {
								primaryExit = le
								break
							}
						}
					}
				}
			}
			frame := &loopFrame{
				header: cur,
				exit:   primaryExit,
				body:   body,
			}
			loopStmts := fl.emitSingleBlockAndBody(cur, primaryExit, append(loops, frame), inlineRet, hasInlineRet)
			if frame.hasCtrl {
				// Always reset ctrlVar before entering the loop so SPIR-V never
				// reads an uninitialized variable and nested loops never inherit
				// a stale exit code from an earlier outer iteration.
				out = append(out, Stmt{
					Kind: StAssign,
					Span: fl.blockSpan(cur),
					LHS:  LValue{Local: frame.ctrlVar},
					RHS:  &Expr{Kind: ExConst, Type: fl.mod.Types.U32, Bits: 0},
				})
			}
			out = append(out, Stmt{Kind: StLoop, Span: fl.blockSpan(cur), Body: loopStmts})

			// If any inner branch set frame.ctrlVar to jump to a non-primary exit
			// or outer loop target, dispatch on frame.ctrlVar right after StLoop.
			if frame.hasCtrl {
				reconverge := primaryExit != mir.NoBlock && primaryExit != stop
				if reconverge {
					for _, tgt := range frame.exitList {
						if tgt == mir.NoBlock || tgt == inlineExitBlock {
							continue
						}
						if _, isOuter := fl.tryLoopJump(tgt, loops); isOuter {
							continue
						}
						if tgt != primaryExit && (cfg.ipdom[tgt] != primaryExit || fl.fallsPast(cur, tgt, primaryExit, loops)) {
							reconverge = false
							break
						}
					}
				}
				caseStop := stop
				if reconverge {
					caseStop = primaryExit
				}
				ctrlRead := &Expr{Kind: ExLocal, Type: fl.mod.Types.U32, Local: frame.ctrlVar}
				var cases []SwitchCase
				for idx, tgt := range frame.exitList {
					code := int64(idx + 1)
					var caseBody []Stmt
					if tgt == mir.NoBlock {
						caseBody = append(caseBody, fl.emitReturnFromCurrent(fl.blockSpan(cur), inlineRet, hasInlineRet)...)
					} else if st, ok := fl.tryLoopJump(tgt, loops); ok {
						caseBody = append(caseBody, st...)
					} else if tgt != primaryExit {
						caseBody = append(caseBody, fl.emitRegion(tgt, caseStop, loops, inlineRet, hasInlineRet)...)
					}
					cases = append(cases, SwitchCase{Value: code, Body: caseBody})
				}
				var defBody []Stmt
				if !reconverge && primaryExit != mir.NoBlock && primaryExit != stop {
					defBody = fl.emitRegion(primaryExit, stop, loops, inlineRet, hasInlineRet)
				}
				out = append(out, Stmt{
					Kind:    StSwitch,
					Span:    fl.blockSpan(cur),
					Cond:    ctrlRead,
					Cases:   cases,
					Default: defBody,
				})
				if reconverge {
					cur = primaryExit
					continue
				}
				return out
			}
			cur = primaryExit
			continue
		}

		// Regular basic block: lower its statements and handle its terminator.
		blk := &cfg.b.Blocks[cur]
		blkStmts, nextCur, done := fl.lowerBlock(cur, blk, stop, loops, inlineRet, hasInlineRet)
		out = append(out, blkStmts...)
		if done {
			return out
		}
		cur = nextCur
	}
	return out
}

func (fl *funcLower) emitSingleBlockAndBody(header, primaryExit mir.BlockID, loops []*loopFrame, inlineRet LocalID, hasInlineRet bool) []Stmt {
	_ = primaryExit
	blk := &fl.cfg.b.Blocks[header]
	// Inside a loop body, pass mir.NoBlock as stop so any edge leaving the loop
	// (including primaryExit) reaches tryLoopJump and emits StBreak.
	blkStmts, nextCur, done := fl.lowerBlock(header, blk, mir.NoBlock, loops, inlineRet, hasInlineRet)
	if done {
		return blkStmts
	}
	rest := fl.emitRegion(nextCur, mir.NoBlock, loops, inlineRet, hasInlineRet)
	return append(blkStmts, rest...)
}

func isActiveLoopHeader(h mir.BlockID, loops []*loopFrame) bool {
	for _, lf := range loops {
		if lf.header == h {
			return true
		}
	}
	return false
}

func (fl *funcLower) tryLoopJump(target mir.BlockID, loops []*loopFrame) ([]Stmt, bool) {
	if len(loops) == 0 {
		return nil, false
	}
	inner := loops[len(loops)-1]
	// Synthetic inline-exit wrapper: only intercepts inlineExitBlock.
	if inner.isInlineExit {
		if target == inlineExitBlock {
			return []Stmt{{Kind: StBreak}}, true
		}
		return nil, false
	}
	// Innermost continue.
	if target == inner.header {
		return []Stmt{{Kind: StContinue}}, true
	}
	// Innermost primary break.
	if target == inner.exit {
		return []Stmt{{Kind: StBreak}}, true
	}
	// Non-primary exit leaving the innermost loop (either outer loop header/exit,
	// inline helper exit, or a secondary break target outside inner.body).
	if target == inlineExitBlock || !inner.body[target] {
		if !inner.hasCtrl {
			inner.ctrlVar = fl.addTempLocal("_loop_ctrl", fl.mod.Types.U32)
			inner.hasCtrl = true
		}
		code := inner.exitCode(target)
		return []Stmt{
			{
				Kind: StAssign,
				LHS:  LValue{Local: inner.ctrlVar},
				RHS:  &Expr{Kind: ExConst, Type: fl.mod.Types.U32, Bits: uint64(code)},
			},
			{Kind: StBreak},
		}, true
	}
	return nil, false
}

// lowerBlock lowers one block's statements and structured terminator.
// Returns (stmts, nextBlock, regionFinished).
func (fl *funcLower) lowerBlock(bid mir.BlockID, blk *mir.Block, stop mir.BlockID, loops []*loopFrame, inlineRet LocalID, hasInlineRet bool) ([]Stmt, mir.BlockID, bool) {
	var out []Stmt
	for i := range blk.Stmts {
		st := fl.lowerStmt(&blk.Stmts[i])
		out = append(out, st...)
	}
	t := &blk.Term
	sp := fl.span(t.Span)
	switch t.Kind {
	case mir.TermGoto:
		return out, fl.cfg.resolve(t.Target), false

	case mir.TermCall:
		callStmts := fl.lowerCallTerm(t, sp)
		out = append(out, callStmts...)
		return out, fl.cfg.resolve(t.Target), false

	case mir.TermReturn:
		if hasInlineRet {
			// Assign local 0 into inlineRet and jump out of any active loops
			// (including the synthetic inline-exit wrapper loop when present).
			if inlineRet != LocalID(0xffffffff) {
				if val := fl.readLocalExpr(mir.ReturnLocal); val != nil {
					out = append(out, Stmt{Kind: StAssign, Span: sp, LHS: LValue{Local: inlineRet}, RHS: val})
				}
			}
			if st, ok := fl.tryLoopJump(inlineExitBlock, loops); ok {
				out = append(out, st...)
			}
			return out, mir.NoBlock, true
		}
		out = append(out, fl.emitReturnFromCurrent(sp, inlineRet, hasInlineRet)...)
		return out, mir.NoBlock, true

	case mir.TermSwitch:
		return fl.lowerSwitchTerm(bid, t, sp, out, stop, loops, inlineRet, hasInlineRet)

	case mir.TermPanic, mir.TermUnreachable:
		return out, mir.NoBlock, true
	}
	return out, mir.NoBlock, true
}

func (fl *funcLower) emitReturnFromCurrent(sp source.Span, inlineRet LocalID, hasInlineRet bool) []Stmt {
	if hasInlineRet {
		return nil
	}
	if fl.isEntry {
		var out []Stmt
		if fl.mod.Stage != StageCompute {
			out = append(out, fl.emitEntryStageOutputs(sp)...)
		}
		out = append(out, Stmt{Kind: StReturn, Span: sp, HasVal: false})
		return out
	}
	if fl.fn.RetType == fl.mod.Types.Void {
		return []Stmt{{Kind: StReturn, Span: sp, HasVal: false}}
	}
	val := fl.readLocalExpr(mir.ReturnLocal)
	if val == nil {
		val = &Expr{Kind: ExZero, Type: fl.fn.RetType}
	}
	return []Stmt{{Kind: StReturn, Span: sp, HasVal: true, Value: val}}
}

func (fl *funcLower) lowerSwitchTerm(bid mir.BlockID, t *mir.Terminator, sp source.Span, out []Stmt, stop mir.BlockID, loops []*loopFrame, inlineRet LocalID, hasInlineRet bool) ([]Stmt, mir.BlockID, bool) {
	cfg := fl.cfg
	cases := cfg.b.Cases[t.Cases.Start:t.Cases.End()]
	def := t.Default

	// Collapse panic-only edges first!
	var liveCases []mir.SwitchCase
	for _, cs := range cases {
		if int(cs.Target) < cfg.n && !cfg.panicOnly[cs.Target] {
			liveCases = append(liveCases, cs)
		}
	}
	if def != mir.NoBlock && (int(def) >= cfg.n || cfg.panicOnly[def]) {
		def = mir.NoBlock
	}
	// If only one live target remains, collapse directly to Goto.
	if len(liveCases) == 0 {
		return out, def, def == mir.NoBlock
	}
	if len(liveCases) == 1 && def == mir.NoBlock {
		return out, liveCases[0].Target, false
	}

	// The blocks that several branches share follow the switch.
	plan := fl.planJoins(bid, loops)
	if plan.last != mir.NoBlock {
		stop = plan.last
	}
	base := len(fl.pending)
	fl.pending = append(fl.pending, plan.flagged...)
	for _, j := range plan.flagged {
		out = append(out, fl.setFlag(j.flag, 0, sp))
	}
	finish := func() ([]Stmt, mir.BlockID, bool) {
		out = fl.emitJoins(out, plan, base, stop, loops, inlineRet, hasInlineRet)
		return out, plan.last, plan.last == mir.NoBlock
	}

	cond := fl.lowerOperand(t.On)
	// Special case: boolean if/else (1 case + default, bool condition).
	if len(liveCases) == 1 && def != mir.NoBlock && cond.Type == fl.mod.Types.Bool {
		thenB, elseB := liveCases[0].Target, def
		if liveCases[0].Value == 0 {
			thenB, elseB = elseB, thenB
		}
		thenStmts := fl.emitRegion(thenB, stop, loops, inlineRet, hasInlineRet)
		elseStmts := fl.emitRegion(elseB, stop, loops, inlineRet, hasInlineRet)
		out = append(out, Stmt{
			Kind: StIf,
			Span: sp,
			Cond: cond,
			Then: thenStmts,
			Else: elseStmts,
		})
		return finish()
	}

	// General integer/enum switch.
	// Ensure selector type is i32 or u32, and sign-extend signed case values.
	onMkTy := fl.c.env.Table().Get(fl.body.OperandType(t.On))
	if cond.Type == fl.mod.Types.Bool {
		cond = &Expr{
			Kind: ExSelect,
			Type: fl.mod.Types.U32,
			A:    cond,
			B:    &Expr{Kind: ExConst, Type: fl.mod.Types.U32, Bits: 1},
			C:    &Expr{Kind: ExConst, Type: fl.mod.Types.U32, Bits: 0},
		}
	}
	var swCases []SwitchCase
	for _, cs := range liveCases {
		val := int64(cs.Value)
		if onMkTy.Kind == types.KInt && onMkTy.Signed {
			switch onMkTy.Bits {
			case 8:
				val = int64(int8(cs.Value))
			case 16:
				val = int64(int16(cs.Value))
			case 32:
				val = int64(int32(cs.Value))
			}
		}
		body := fl.emitRegion(cfg.resolve(cs.Target), stop, loops, inlineRet, hasInlineRet)
		swCases = append(swCases, SwitchCase{Value: val, Body: body})
	}
	var defBody []Stmt
	if def != mir.NoBlock && cfg.resolve(def) != stop {
		defBody = fl.emitRegion(cfg.resolve(def), stop, loops, inlineRet, hasInlineRet)
	}
	out = append(out, Stmt{
		Kind:    StSwitch,
		Span:    sp,
		Cond:    cond,
		Cases:   swCases,
		Default: defBody,
	})
	return finish()
}
