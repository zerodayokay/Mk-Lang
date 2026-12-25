// Why: structured code has no jump, so a block that several branches reach,
// and that is not where all of them meet, has to be copied into each of them
// or be asked for. Copies nest: a shader with n conditions of two parts would
// hold its tail 2 to the n times.
//
// What: joinPlan (the shared blocks a switch emits after itself, and the one
// that needs no flag), planJoins, pendingJoin (a jump to such a block),
// cheapJoin (a block copied all the same), fallsPast (a path that ends
// without reaching a block), and emitJoins.
//
// How: a block is emitted at the switch that is its immediate dominator. If
// more than one edge leads to it, the edges set a flag, and after the switch
// the shared blocks follow in reverse postorder, each under its flag; one may
// set the flag of a later one. The last needs no flag when every path either
// reaches it or leaves by a return, a break or a continue. A block of a few
// statements that ends there is copied, which costs less than its flag.

package gpuir

import (
	"sort"

	"mk/internal/mir"
	"mk/internal/source"
)

// joinPlan is what a switch emits after its branches.
type joinPlan struct {
	flagged []pendJoin
	last    mir.BlockID // emitted next, by falling through; NoBlock for none
}

// pendJoin is a shared block and the flag that asks for it.
type pendJoin struct {
	block mir.BlockID
	flag  LocalID
}

// planJoins finds the shared blocks that the switch ending bid dominates.
func (fl *funcLower) planJoins(bid mir.BlockID, loops []*loopFrame) joinPlan {
	cfg := fl.cfg
	t := &cfg.b.Blocks[bid].Term
	edges := map[mir.BlockID]int{}
	count := func(to mir.BlockID) {
		if to != mir.NoBlock && int(to) < cfg.n && !cfg.panicOnly[to] {
			edges[cfg.resolve(to)]++
		}
	}
	for _, cs := range cfg.b.Cases[t.Cases.Start:t.Cases.End()] {
		count(cs.Target)
	}
	count(t.Default)
	var inner *loopFrame
	if len(loops) > 0 && !loops[len(loops)-1].isInlineExit {
		inner = loops[len(loops)-1]
	}
	var shared []mir.BlockID
	for _, x := range cfg.children[bid] {
		if len(cfg.preds[x]) < 2 && edges[x] < 2 || inner != nil && !inner.body[x] {
			continue // emitted in its one branch, or reached by leaving the loop
		}
		shared = append(shared, x)
	}
	sort.Slice(shared, func(i, j int) bool { return cfg.rpoIdx[shared[i]] < cfg.rpoIdx[shared[j]] })
	p := joinPlan{last: mir.NoBlock}
	if k := len(shared) - 1; k >= 0 && !fl.fallsPast(bid, bid, shared[k], loops) {
		p.last, shared = shared[k], shared[:k]
	}
	for _, x := range shared {
		if !fl.cheapJoin(x) {
			p.flagged = append(p.flagged, pendJoin{x, fl.addTempLocal("_join", fl.mod.Types.Bool)})
		}
	}
	return p
}

// cheapJoin reports whether copying x costs no more than a flag for it: at
// most two statements, and then a return or a jump to a block that x does not
// dominate.
func (fl *funcLower) cheapJoin(x mir.BlockID) bool {
	cfg := fl.cfg
	blk := &cfg.b.Blocks[x]
	switch blk.Term.Kind {
	case mir.TermReturn:
		if fl.isEntry && fl.mod.Stage != StageCompute {
			return false // the stage's outputs are written there
		}
	case mir.TermGoto:
		if to := cfg.resolve(blk.Term.Target); to != mir.NoBlock && cfg.idom[to] == x {
			return false
		}
	default:
		return false
	}
	n := 0
	for i := range blk.Stmts {
		if blk.Stmts[i].Kind != mir.StScopeEnd {
			n++
		}
	}
	return n <= 2 && cfg.loopBody[x] == nil
}

// fallsPast reports whether a path from block from, all inside what root
// dominates, can end without reaching stop and without a jump: at a block
// that root does not dominate, or at the return of an inlined helper that no
// loop wraps.
func (fl *funcLower) fallsPast(root, from, stop mir.BlockID, loops []*loopFrame) bool {
	cfg := fl.cfg
	var inner *loopFrame
	if len(loops) > 0 && !loops[len(loops)-1].isInlineExit {
		inner = loops[len(loops)-1]
	}
	seen := map[mir.BlockID]bool{stop: true}
	work := []mir.BlockID{from}
	for len(work) > 0 {
		u := work[len(work)-1]
		work = work[:len(work)-1]
		if seen[u] {
			continue
		}
		seen[u] = true
		if !cfg.dominates(root, u) {
			return true
		}
		if cfg.b.Blocks[u].Term.Kind == mir.TermReturn && fl.inlined && len(loops) == 0 {
			return true
		}
		for _, v := range cfg.succs[u] {
			if inner != nil && (v == inner.header || !inner.body[v]) {
				continue // a continue or a break
			}
			work = append(work, v)
		}
	}
	return false
}

// pendingJoin is the jump to a shared block that a switch around this one
// emits after itself.
func (fl *funcLower) pendingJoin(to mir.BlockID, sp source.Span) (Stmt, bool) {
	for i := len(fl.pending) - 1; i >= 0; i-- {
		if fl.pending[i].block == to {
			return fl.setFlag(fl.pending[i].flag, 1, sp), true
		}
	}
	return Stmt{}, false
}

func (fl *funcLower) setFlag(flag LocalID, v uint64, sp source.Span) Stmt {
	b := fl.mod.Types.Bool
	return Stmt{Kind: StAssign, Span: sp, LHS: LValue{Local: flag}, RHS: &Expr{Kind: ExConst, Type: b, Bits: v}}
}

// emitJoins appends the flagged blocks of p, which pushed them on
// fl.pending from index base on, and takes them off again.
func (fl *funcLower) emitJoins(out []Stmt, p joinPlan, base int, stop mir.BlockID, loops []*loopFrame, inlineRet LocalID, hasInlineRet bool) []Stmt {
	for _, j := range p.flagged {
		fl.pending = append(fl.pending[:base:base], fl.pending[base+1:]...)
		sp := fl.blockSpan(j.block)
		out = append(out, Stmt{
			Kind: StIf,
			Span: sp,
			Cond: &Expr{Kind: ExLocal, Type: fl.mod.Types.Bool, Local: j.flag},
			Then: fl.emitRegion(j.block, stop, loops, inlineRet, hasInlineRet),
		})
	}
	return out
}
