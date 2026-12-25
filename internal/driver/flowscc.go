// Why: omitted flow clauses on eligible module-private functions infer
// algebraic BoundarySummary contracts inside their defining module while
// preserving explicit public contracts, local borrow checking, and
// incremental function-level caching.
//
// What: Phase-A body preparation and candidate lookup, MIR local-dependency
// extraction, deterministic Tarjan SCC condensation, bottom-up bounded
// parallel SCC verification/fixpoint inference (MustEnd -> BoundarySummary
// -> verification replay & deferred E0608), the publication of every
// member's Signature.SharedBeforeFail (flowscc_shared.go), and
// PrivateUnitRecord sidecar I/O.
//
// How: resolves local dependency SCCs strictly bottom-up after stage-6
// checking/lowering; validates cached SCCs against settled callee summaries
// via ReadPrivateFlow and the same-module signature reads stage7Read leaves
// to it, restores a reused SCC's SharedBeforeFail from its sidecar, and
// cold-starts invalidated SCCs from empty summaries.

package driver

import (
	"cmp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"mk/internal/ast"
	"mk/internal/borrow"
	checker "mk/internal/check"
	"mk/internal/diag"
	"mk/internal/eval"
	"mk/internal/iface"
	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

type sccNode struct {
	id            types.ItemID
	it            *types.Item
	pre           *checker.Body
	body          *checker.Body
	draft         bodyDraft
	cand          *funcCand
	localDeps     []types.ItemID
	res           unitResult
	took          time.Duration
	pending       bool
	hasDraftErr   bool
	verifiedEarly bool
	// shared is the SharedBeforeFail verifyNonModuleNode computed, which
	// the caller publishes.
	shared []uint32
}

type sccGroup struct {
	id       int
	members  []*sccNode
	selfLoop bool
	digest   source.Hash
}

// bodiesSCC runs stage-6 checking/lowering (or candidate cache lookup excluding
// ReadPrivateFlow) in literal-depth phases, then solves and verifies module-local
// Tarjan SCCs bottom-up in stage 7.
func (b *build) bodiesSCC(cm *checker.Module, units []types.ItemID, late []*checker.Body) []unitResult {
	w := b.w
	n := len(units) + len(late)
	res := make([]unitResult, n)
	if n == 0 {
		return res
	}
	var m *modNode
	if len(units) > 0 {
		m = w.sem5.module(w.items.Get(units[0]).Module)
	} else if len(late) > 0 {
		m = w.sem5.module(w.items.Get(late[0].Item).Module)
	}

	nodes := make([]*sccNode, n)
	phase := make([]int, n)
	most := 0
	for i := range units {
		id := units[i]
		it := w.items.Get(id)
		nodes[i] = &sccNode{id: id, it: it, pending: cm.IsFlowPending(id)}
		depth := 0
		for cur := it; cur.Kind == types.KindLiteral && cur.Owner != types.NoItem; cur = w.items.Get(cur.Owner) {
			depth++
		}
		phase[i] = 2 * depth
		if w.front != nil && m != nil && m.reusable(it, w.items) {
			phase[i]++
		}
		most = max(most, phase[i])
	}
	for j, eb := range late {
		idx := len(units) + j
		it := w.items.Get(eb.Item)
		nodes[idx] = &sccNode{id: eb.Item, it: it, pre: eb, body: eb}
	}

	for p := 0; p <= most; p++ {
		var wg sync.WaitGroup
		for i := range n {
			if phase[i] != p {
				continue
			}
			node := nodes[i]
			w.acquire()
			wg.Add(1)
			go func() {
				defer wg.Done()
				defer w.release()
				if ie := source.Guard("check "+node.it.Key.String(), node.it.Span, func() {
					b.prepSCCNode(cm, m, node)
				}); ie != nil {
					node.res.ice = diag.FromInternal(ie)
					node.hasDraftErr = true
					w.sem5.finishBody(node.id, &bodyEntry{state: eval.BodyPoisoned})
				}
			}()
		}
		wg.Wait()
	}

	if m != nil {
		b.solveModuleFlows(m, cm, nodes)
	} else {
		for _, node := range nodes {
			b.verifyNonModuleNode(node)
			if fd, ok := node.it.Decl.(*types.FuncDecl); ok && len(node.shared) > 0 {
				fd.Sig.SharedBeforeFail = node.shared
			}
		}
	}
	for i, node := range nodes {
		res[i] = node.res
	}
	return res
}

func (b *build) prepSCCNode(cm *checker.Module, m *modNode, node *sccNode) {
	w := b.w
	if node.pre == nil {
		if hook := w.cfg.TestHooks.PanicIn; hook != "" && hook == node.it.Key.String() {
			source.ICEf(node.it.Span, "test hook: panic in %s", hook)
		}
		if m != nil {
			if cand, ok := b.funcCandLookup(m, node.it, true); ok {
				node.cand = cand
				return
			}
		}
	}
	b.coldCheckAndLowerNode(cm, node)
}

func (b *build) coldCheckAndLowerNode(cm *checker.Module, node *sccNode) {
	w := b.w
	s := w.sem5
	if node.body == nil {
		start := w.clock()
		node.body = s.chk.Check(cm, node.id)
		node.took = w.since(start)
		node.res.diags = node.body.Diags
	}
	node.res.poisonReads = node.body.PoisonReads
	if b.blocks(node.body.Diags) || s.module(node.it.Module).leavesOut(node.it) {
		node.hasDraftErr = true
		s.finishBody(node.id, &bodyEntry{state: eval.BodyPoisoned})
		return
	}
	node.draft = w.lowerDraft(node.body)
	if node.draft.ice != nil || node.draft.held != nil || node.draft.mb == nil {
		node.res.ice = node.draft.ice
		node.res.held = node.draft.held
		node.hasDraftErr = true
		s.finishBody(node.id, &bodyEntry{state: eval.BodyPoisoned})
		return
	}
	// Publish unverified MIR draft so contract-body hashing in later phases can
	// read predicate bodies without marking the body BodyReady before flow check.
	s.store(node.id, &bodyEntry{mir: node.draft.mb, state: eval.BodyPoisoned, draft: true})
	if !node.pending && isStandaloneContractPredicate(w.items, node.it.Module, node) {
		b.verifyNonModuleNode(node)
		node.verifiedEarly = true
	}
}

func isStandaloneContractPredicate(items *types.Items, mod types.ModuleID, node *sccNode) bool {
	if node.body == nil || node.draft.mb == nil {
		return false
	}
	if _, ok := node.body.Node.(*ast.Contract); !ok {
		return false
	}
	hasLocalCall := false
	checkItem := func(id types.ItemID) {
		if id != types.NoItem && items.Get(id).Module == mod {
			hasLocalCall = true
		}
	}
	for _, blk := range node.draft.mb.Blocks {
		for _, st := range blk.Stmts {
			if st.Kind == mir.StAssign && st.Rvalue.Kind == mir.RvFnRef {
				checkItem(st.Rvalue.Fn.Item)
			}
		}
		if (blk.Term.Kind == mir.TermCall || blk.Term.Kind == mir.TermTailCall) && blk.Term.Callee.Kind == mir.CallDirect {
			checkItem(blk.Term.Callee.Fn.Item)
		}
	}
	return !hasLocalCall
}

func (b *build) verifyNonModuleNode(node *sccNode) {
	w := b.w
	s := w.sem5
	if node.hasDraftErr || node.draft.mb == nil {
		return
	}
	start := w.clock()
	res, onerr := w.flowCheck(node.draft.mb, node.draft.in, node.it)
	flowTook := w.since(start)
	node.shared = res.SharedBeforeFail
	node.draft.lreads.Merge(&res.Reads)
	if w.noFlow {
		if len(res.Diags) == 0 {
			node.draft.proved.Fold(node.draft.mb)
			s.finishBody(node.id, &bodyEntry{mir: node.draft.mb, state: eval.BodyReady, onerr: onerr, flowed: true})
		} else {
			s.finishBody(node.id, &bodyEntry{mir: node.draft.mb, state: eval.BodyReady})
		}
		w.noteSlow(node.it, node.took+flowTook)
		return
	}
	if len(res.Diags) > 0 {
		node.res.flow = res.Diags
		s.finishBody(node.id, &bodyEntry{mir: node.draft.mb, state: eval.BodyPoisoned})
	} else {
		node.draft.proved.Fold(node.draft.mb)
		s.finishBody(node.id, &bodyEntry{mir: node.draft.mb, state: eval.BodyReady, onerr: onerr, flowed: true})
	}
	w.noteSlow(node.it, node.took+flowTook)
}

func (b *build) solveModuleFlows(m *modNode, cm *checker.Module, nodes []*sccNode) {
	w := b.w
	nodeByItem := make(map[types.ItemID]*sccNode, len(nodes))
	for _, node := range nodes {
		nodeByItem[node.id] = node
	}
	for _, node := range nodes {
		b.populateNodeLocalDeps(m, node, nodeByItem)
	}

	sccs, sccOf := tarjanSCCs(nodes, nodeByItem)
	if len(sccs) == 0 {
		return
	}
	nSCC := len(sccs)
	rdeps := make([][]int, nSCC)
	inDeg := make([]int, nSCC)
	for gid, g := range sccs {
		seenDep := map[int]bool{}
		for _, u := range g.members {
			for _, dep := range u.localDeps {
				dn := nodeByItem[dep]
				if dn == nil {
					continue
				}
				dg := sccOf[dn]
				if dg == gid || seenDep[dg] {
					continue
				}
				seenDep[dg] = true
				inDeg[gid]++
				rdeps[dg] = append(rdeps[dg], gid)
			}
		}
	}

	doneCh := make(chan int, nSCC)
	var wg sync.WaitGroup
	launch := func(gid int) {
		g := sccs[gid]
		first := g.members[0].it
		w.acquire()
		wg.Add(1)
		go func() {
			defer wg.Done()
			defer w.release()
			if ie := source.Guard("flow "+first.Key.String(), first.Span, func() {
				b.solveSCCGroup(m, cm, g, nodeByItem)
			}); ie != nil {
				b.failSCCGroupICE(m, g, ie)
			}
			doneCh <- gid
		}()
	}

	var ready []int
	for gid := range sccs {
		if inDeg[gid] == 0 {
			ready = append(ready, gid)
		}
	}
	for len(ready) > 0 {
		gid := ready[0]
		ready = ready[1:]
		launch(gid)
	}
	for range nSCC {
		gid := <-doneCh
		for _, parent := range rdeps[gid] {
			inDeg[parent]--
			if inDeg[parent] == 0 {
				launch(parent)
			}
		}
	}
	wg.Wait()
}

func (b *build) populateNodeLocalDeps(m *modNode, node *sccNode, nodeByItem map[types.ItemID]*sccNode) {
	items := b.w.items
	if node.cand != nil {
		deps := make([]types.ItemID, 0, len(node.cand.priv.LocalDeps))
		for _, k := range node.cand.priv.LocalDeps {
			if id, ok := items.ByKey(k); ok && nodeByItem[id] != nil {
				deps = append(deps, id)
			}
		}
		node.localDeps = sortUniqueItemsByKey(items, deps)
		return
	}
	if node.draft.mb == nil {
		return
	}
	var convs []checker.PendingFnConv
	if node.body != nil {
		convs = node.body.PendingFnConvs
	}
	node.localDeps = collectLocalDeps(items, m.id, node.draft.mb, convs, nodeByItem)
}

func collectLocalDeps(items *types.Items, mod types.ModuleID, mb *mir.Body, convs []checker.PendingFnConv, inModule map[types.ItemID]*sccNode) []types.ItemID {
	var deps []types.ItemID
	add := func(id types.ItemID) {
		if id != types.NoItem && items.Get(id).Module == mod && inModule[id] != nil {
			deps = append(deps, id)
		}
	}
	for _, blk := range mb.Blocks {
		for _, st := range blk.Stmts {
			if st.Kind == mir.StAssign && st.Rvalue.Kind == mir.RvFnRef {
				add(st.Rvalue.Fn.Item)
			}
		}
		if (blk.Term.Kind == mir.TermCall || blk.Term.Kind == mir.TermTailCall) && blk.Term.Callee.Kind == mir.CallDirect {
			add(blk.Term.Callee.Fn.Item)
		}
	}
	for _, conv := range convs {
		add(conv.Item)
	}
	return sortUniqueItemsByKey(items, deps)
}

func sortUniqueItemsByKey(items *types.Items, ids []types.ItemID) []types.ItemID {
	if len(ids) == 0 {
		return nil
	}
	slices.SortFunc(ids, func(a, b types.ItemID) int {
		return cmp.Compare(items.Get(a).Key.String(), items.Get(b).Key.String())
	})
	out := ids[:0]
	for _, id := range ids {
		if len(out) == 0 || out[len(out)-1] != id {
			out = append(out, id)
		}
	}
	return out
}

func tarjanSCCs(nodes []*sccNode, nodeByItem map[types.ItemID]*sccNode) ([]*sccGroup, map[*sccNode]int) {
	ordered := slices.Clone(nodes)
	if len(ordered) == 0 {
		return nil, nil
	}
	items := ordered[0].it
	_ = items
	slices.SortFunc(ordered, func(a, b *sccNode) int {
		return cmp.Compare(a.it.Key.String(), b.it.Key.String())
	})

	index := 0
	idxMap := make(map[*sccNode]int, len(ordered))
	lowMap := make(map[*sccNode]int, len(ordered))
	onStack := make(map[*sccNode]bool, len(ordered))
	var stack []*sccNode
	var sccs []*sccGroup
	sccOf := make(map[*sccNode]int, len(ordered))

	var strong func(v *sccNode)
	strong = func(v *sccNode) {
		index++
		idxMap[v] = index
		lowMap[v] = index
		stack = append(stack, v)
		onStack[v] = true
		for _, depID := range v.localDeps {
			w := nodeByItem[depID]
			if w == nil {
				continue
			}
			if idxMap[w] == 0 {
				strong(w)
				if lowMap[w] < lowMap[v] {
					lowMap[v] = lowMap[w]
				}
			} else if onStack[w] && idxMap[w] < lowMap[v] {
				lowMap[v] = idxMap[w]
			}
		}
		if lowMap[v] != idxMap[v] {
			return
		}
		var members []*sccNode
		for {
			w := stack[len(stack)-1]
			stack = stack[:len(stack)-1]
			onStack[w] = false
			members = append(members, w)
			if w == v {
				break
			}
		}
		slices.SortFunc(members, func(a, b *sccNode) int {
			return cmp.Compare(a.it.Key.String(), b.it.Key.String())
		})
		gid := len(sccs)
		selfLoop := len(members) > 1 || slices.Contains(members[0].localDeps, members[0].id)
		g := &sccGroup{id: gid, members: members, selfLoop: selfLoop}
		for _, mem := range members {
			sccOf[mem] = gid
		}
		sccs = append(sccs, g)
	}

	for _, u := range ordered {
		if idxMap[u] == 0 {
			strong(u)
		}
	}
	return sccs, sccOf
}

func (b *build) computeSCCDigest(g *sccGroup) source.Hash {
	h := source.NewHasher("mk.driver.flowscc.v1")
	h.Uvarint(uint64(len(g.members)))
	h.Bool(g.selfLoop)
	for _, u := range g.members {
		h.String(u.it.Key.String())
		h.Uvarint(uint64(len(u.localDeps)))
		for _, dep := range u.localDeps {
			h.String(b.w.items.Get(dep).Key.String())
		}
	}
	return h.Sum()
}

func (b *build) failSCCGroupICE(m *modNode, g *sccGroup, ie *source.InternalError) {
	d := diag.FromInternal(ie)
	for _, u := range g.members {
		if u.pending {
			if fd, ok := u.it.Decl.(*types.FuncDecl); ok {
				fd.Sig.Boundary = emptyCanonicalBoundary(&fd.Sig)
			}
		}
		u.res.ice = d
		b.w.sem5.finishBody(u.id, &bodyEntry{state: eval.BodyPoisoned})
		var reads types.ReadSet
		if u.body != nil {
			reads = m.unitReads(u.it, &u.body.Reads, &u.draft.lreads)
		} else {
			reads = m.unitReads(u.it, nil, nil)
		}
		m.noteUnit(u.id, &unitRec{reads: reads, diags: u.res.diags, flow: u.res.flow})
	}
}

func (b *build) tryReuseSCCGroup(m *modNode, g *sccGroup) bool {
	fc := b.w.front
	if fc == nil || fc.verify {
		return false
	}
	for _, u := range g.members {
		if u.cand == nil || u.cand.priv == nil {
			return false
		}
		if u.cand.priv.SCCSize != uint32(len(g.members)) || u.cand.priv.SelfLoop != g.selfLoop || u.cand.priv.SCCDigest != g.digest {
			return false
		}
	}
	for _, u := range g.members {
		if fd, ok := u.it.Decl.(*types.FuncDecl); ok {
			if u.pending {
				fd.Sig.Boundary = cloneBoundary(u.cand.priv.Boundary)
			}
			fd.Sig.SharedBeforeFail = slices.Clone(u.cand.priv.SharedBeforeFail)
		}
	}
	var privReads []types.Read
	for _, u := range g.members {
		for _, r := range u.cand.reads {
			if stage7Read(r, u.it.Key, u.cand.priv) {
				privReads = append(privReads, r)
			}
		}
	}
	if len(privReads) > 0 {
		world := b.funcWorld(m)
		var valid bool
		first := g.members[0].it
		if ie := source.Guard("validate flow "+first.Key.String(), first.Span, func() {
			valid, _ = iface.Valid(world, privReads)
		}); ie != nil || !valid {
			for _, u := range g.members {
				if fd, ok := u.it.Decl.(*types.FuncDecl); ok {
					if u.pending {
						fd.Sig.Boundary = nil
					}
					fd.Sig.SharedBeforeFail = nil
				}
			}
			return false
		}
	}
	for _, u := range g.members {
		u.res.diags = u.cand.diags
		u.res.flow = u.cand.flow
		b.w.sem5.finishBody(u.id, u.cand.entry)
		m.noteUnit(u.id, u.cand.rec)
	}
	return true
}

func (b *build) solveSCCGroup(m *modNode, cm *checker.Module, g *sccGroup, nodeByItem map[types.ItemID]*sccNode) {
	w := b.w
	s := w.sem5
	g.digest = b.computeSCCDigest(g)
	if b.tryReuseSCCGroup(m, g) {
		return
	}

	// Cache miss: clear any tentative summaries and cold-check/lower any candidate
	// members before starting from bottom (empty summaries).
	rechecked := false
	for _, u := range g.members {
		if u.pending {
			if fd, ok := u.it.Decl.(*types.FuncDecl); ok {
				fd.Sig.Boundary = nil
			}
		}
		if u.cand != nil {
			u.cand = nil
			b.coldCheckAndLowerNode(cm, u)
			b.populateNodeLocalDeps(m, u, nodeByItem)
			rechecked = true
		}
	}
	if rechecked {
		g.selfLoop = len(g.members) > 1 || slices.Contains(g.members[0].localDeps, g.members[0].id)
		g.digest = b.computeSCCDigest(g)
	}

	var pendingRunnable []*sccNode
	curBoundary := make(map[types.ItemID]*types.BoundarySummary, len(g.members))
	for _, u := range g.members {
		if !u.pending {
			continue
		}
		fd, _ := u.it.Decl.(*types.FuncDecl)
		if u.hasDraftErr || u.draft.mb == nil || fd == nil {
			if fd != nil {
				fd.Sig.Boundary = emptyCanonicalBoundary(&fd.Sig)
			}
			continue
		}
		env := w.borrowEnv(u.draft.in, u.it)
		curBoundary[u.id] = borrow.InitBoundaryDictionary(env)
		pendingRunnable = append(pendingRunnable, u)
	}

	// reading, while a step evaluates a member, is told which members'
	// working summaries the member's check reads.
	index := make(map[types.ItemID]int, len(pendingRunnable))
	for i, u := range pendingRunnable {
		index[u.id] = i
	}
	var reading func(int)
	privCallee := func(id types.ItemID) *types.BoundarySummary {
		if bs, ok := curBoundary[id]; ok {
			if reading != nil {
				reading(index[id])
			}
			return bs
		}
		if fd, ok := w.items.Get(id).Decl.(*types.FuncDecl); ok {
			return fd.Sig.Boundary
		}
		return nil
	}

	// Step 1: Anchored backward MustEndOnSuccess least fixpoint.
	if len(pendingRunnable) > 0 {
		nextEnds := make([][]types.ParamIndex, len(pendingRunnable))
		sccFixpoint(len(pendingRunnable), func(i int, read func(int)) {
			// The proof reads the callees' working sets, never its own,
			// which only the merge below grows.
			u := pendingRunnable[i]
			env := w.borrowEnv(u.draft.in, u.it)
			env.PrivateCallee = privCallee
			reading = read
			ends := borrow.InferMustEnd(u.draft.mb, env)
			reading = nil
			nextEnds[i] = mergeSortedParams(curBoundary[u.id].MustEndOnSuccess, ends)
		}, func(i int) bool {
			bs := curBoundary[pendingRunnable[i].id]
			changed := !slices.Equal(bs.MustEndOnSuccess, nextEnds[i])
			bs.MustEndOnSuccess = nextEnds[i]
			return changed
		})

		// Step 2: BoundarySummary forward fixpoint, monotone until a summary
		// goes over the row budget; then it is solved again by rounds from
		// start, whose working values step 2 replaces but never mutates.
		nextBounds := make([]*types.BoundarySummary, len(pendingRunnable))
		start := make([]*types.BoundarySummary, len(pendingRunnable))
		for i, u := range pendingRunnable {
			start[i] = curBoundary[u.id]
		}
		sccFixpointExact(len(pendingRunnable), func(i int, read func(int)) bool {
			u := pendingRunnable[i]
			env := w.borrowEnv(u.draft.in, u.it)
			env.PrivateCallee = privCallee
			env.MustEndOnSuccess = curBoundary[u.id].MustEndOnSuccess
			reading = read
			res := borrow.InferSummary(u.draft.mb, env)
			reading = nil
			joined := joinBoundarySummaries(curBoundary[u.id], res.Boundary)
			joined.MustEndOnSuccess = slices.Clone(curBoundary[u.id].MustEndOnSuccess)
			joined.Canonicalize()
			nextBounds[i] = joined
			return res.Coarsened
		}, func(i int) bool {
			id := pendingRunnable[i].id
			changed := !curBoundary[id].Equal(nextBounds[i])
			curBoundary[id] = nextBounds[i]
			return changed
		}, func() {
			for i, u := range pendingRunnable {
				curBoundary[u.id] = start[i]
			}
		})
	}

	// Step 3 reads the members' SharedBeforeFail from their least fixpoint
	// (a group with no self-loop has nothing to solve).
	shared := b.solveSharedBeforeFail(g, privCallee, curBoundary)

	// Step 3: Verification replay, deferred E0608 check, proved folding, and store.
	finalBounds := make(map[types.ItemID]*types.BoundarySummary, len(pendingRunnable))
	finalShared := make(map[types.ItemID][]uint32, len(g.members))
	for _, u := range g.members {
		if u.verifiedEarly {
			finalShared[u.id] = u.shared
			var bodyReads types.ReadSet
			if u.body != nil {
				bodyReads = u.body.Reads
			}
			m.noteUnit(u.id, &unitRec{
				reads: m.unitReads(u.it, &bodyReads, &u.draft.lreads),
				diags: u.res.diags,
				flow:  u.res.flow,
			})
			continue
		}
		if u.hasDraftErr || u.draft.mb == nil {
			var bodyReads types.ReadSet
			if u.body != nil {
				bodyReads = u.body.Reads
			}
			reads := m.unitReads(u.it, &bodyReads, &u.draft.lreads)
			m.noteUnit(u.id, &unitRec{
				reads: reads,
				diags: u.res.diags,
				flow:  u.res.flow,
				priv:  b.makePrivateUnitRecord(m, u, g, nil, nil),
			})
			w.noteSlow(u.it, u.took)
			continue
		}

		env := w.borrowEnv(u.draft.in, u.it)
		env.PrivateCallee = privCallee
		env.SharedBeforeFail = shared.of
		if u.pending {
			env.InferBoundary = true
			if bs := curBoundary[u.id]; bs != nil {
				env.MustEndOnSuccess = bs.MustEndOnSuccess
			}
		}
		start := w.clock()
		res, onerr := w.flowCheckWithEnv(u.draft.mb, env)
		flowTook := w.since(start)
		finalShared[u.id] = res.SharedBeforeFail

		flowDiags := slices.Clone(res.Diags)
		convDiags := b.checkPendingFnConvs(cm, u, privCallee, &res.Reads)
		if len(convDiags) > 0 {
			flowDiags = append(flowDiags, convDiags...)
		}
		for _, dep := range u.localDeps {
			if cm.IsFlowPending(dep) {
				res.Reads.Add(types.Read{Kind: types.ReadPrivateFlow, Key: w.items.Get(dep).Key})
			}
		}

		if u.pending {
			fd, _ := u.it.Decl.(*types.FuncDecl)
			bs := stripLocalOriginBits(res.Boundary)
			if bs == nil {
				bs = emptyCanonicalBoundary(&fd.Sig)
			}
			finalBounds[u.id] = bs
		}

		entry := bodyEntry{mir: u.draft.mb, state: eval.BodyPoisoned}
		if w.noFlow {
			if len(flowDiags) == 0 {
				u.draft.proved.Fold(u.draft.mb)
				entry = bodyEntry{mir: u.draft.mb, state: eval.BodyReady, onerr: onerr, flowed: true}
			} else {
				entry = bodyEntry{mir: u.draft.mb, state: eval.BodyReady}
			}
		} else if len(flowDiags) > 0 || res.HasLocalEscape {
			u.res.flow = flowDiags
		} else {
			u.draft.proved.Fold(u.draft.mb)
			entry = bodyEntry{mir: u.draft.mb, state: eval.BodyReady, onerr: onerr, flowed: true}
		}
		s.finishBody(u.id, &entry)

		var allFlowReads types.ReadSet
		allFlowReads.Merge(&u.draft.lreads)
		allFlowReads.Merge(&res.Reads)
		var bodyReads types.ReadSet
		if u.body != nil {
			bodyReads = u.body.Reads
		}
		var sigBoundary *types.BoundarySummary
		if u.pending {
			sigBoundary = finalBounds[u.id]
		} else if fd, ok := u.it.Decl.(*types.FuncDecl); ok {
			sigBoundary = fd.Sig.Boundary
		}
		m.noteUnit(u.id, &unitRec{
			reads: m.unitReads(u.it, &bodyReads, &allFlowReads),
			diags: u.res.diags,
			flow:  u.res.flow,
			priv:  b.makePrivateUnitRecord(m, u, g, sigBoundary, res.SharedBeforeFail),
		})
		w.noteSlow(u.it, u.took+flowTook)
	}

	// Publish settled BoundarySummary values only after every in-SCC verification
	// replay completed cleanly against curBoundary.
	for _, u := range pendingRunnable {
		if fd, ok := u.it.Decl.(*types.FuncDecl); ok {
			fd.Sig.Boundary = finalBounds[u.id]
		}
	}
	// And every member's SharedBeforeFail: the group's callers start only
	// after this group returns.
	for _, u := range g.members {
		if fd, ok := u.it.Decl.(*types.FuncDecl); ok {
			fd.Sig.SharedBeforeFail = finalShared[u.id]
		}
	}
}

func (b *build) checkPendingFnConvs(cm *checker.Module, u *sccNode, privCallee func(types.ItemID) *types.BoundarySummary, reads *types.ReadSet) []*diag.Diagnostic {
	if u.body == nil || len(u.body.PendingFnConvs) == 0 {
		return nil
	}
	w := b.w
	var diags []*diag.Diagnostic
	for _, conv := range u.body.PendingFnConvs {
		it := w.items.Get(conv.Item)
		fd, ok := it.Decl.(*types.FuncDecl)
		if !ok {
			continue
		}
		bs := privCallee(conv.Item)
		if bs != nil && reads != nil && cm.IsFlowPending(conv.Item) {
			reads.Add(types.Read{Kind: types.ReadPrivateFlow, Key: it.Key})
		}
		var want *types.FnType
		if conv.WantType != types.NoType {
			if ty := w.tab.Get(conv.WantType); ty.Kind == types.KFn {
				want = ty.Fn
			}
		}
		if borrow.BoundaryCoversFnType(w.tab, w.borrowEnv(u.draft.in, u.it).Facts, &fd.Sig, bs, conv.Args, want) {
			continue
		}
		if want == nil {
			diags = append(diags, diag.New(diag.E0608, conv.At, "this function's inferred flows cannot be represented by an indirect `fn` type").
				Alt("avoid escaping locals or writing globals, or declare explicit flow contracts"))
			continue
		}
		d := diag.New(diag.E0608, conv.At, "this function's flows are not covered by the `fn` type it is given as").
			Text("expected", formatWantFnType(w.tab, want)).
			Text("found", formatBoundarySummary(bs)).
			Alt("declare the flow in the `fn` type, e.g. `fn(x: &i32): T from x`")
		diags = append(diags, d)
	}
	return diags
}

func formatWantFnType(tab *types.Table, fn *types.FnType) string {
	if fn == nil {
		return "none"
	}
	var out []string
	for _, s := range fn.Sources {
		if s.Behind {
			out = append(out, "B(#"+strconv.Itoa(int(s.Param))+")")
		} else {
			out = append(out, "#"+strconv.Itoa(int(s.Param)))
		}
	}
	for _, st := range fn.Stores {
		out = append(out, "*#"+strconv.Itoa(int(st.From))+" into #"+strconv.Itoa(int(st.Into)))
	}
	for i, p := range fn.Params {
		if p.Into != types.NoParam {
			out = append(out, "#"+strconv.Itoa(i+1)+" into #"+strconv.Itoa(int(p.Into)))
		}
	}
	for _, e := range fn.Ends {
		out = append(out, "ends #"+strconv.Itoa(int(e)))
	}
	if len(out) == 0 {
		_ = tab
		return "none"
	}
	return strings.Join(out, ", ")
}

func formatBoundarySummary(bs *types.BoundarySummary) string {
	if bs == nil || bs.IsEmpty() {
		return "none"
	}
	var out []string
	fmtOrigin := func(id uint32) string {
		orig := bs.Origin(id)
		switch orig.Kind {
		case types.OriginLocal:
			return "local"
		case types.OriginStaticRO:
			return "from static"
		case types.OriginGlobalWritable:
			return "from global"
		case types.OriginHeld:
			return "from #" + strconv.Itoa(int(orig.Param))
		case types.OriginBehindAny:
			return "from B(#" + strconv.Itoa(int(orig.Param)) + ")"
		case types.OriginBehindPath:
			return "from B(#" + strconv.Itoa(int(orig.Param)) + ",path)"
		default:
			return "unknown"
		}
	}
	for _, r := range bs.Returns {
		if !r.Whole {
			continue
		}
		r.OriginPair.Shared.ForEach(func(id uint32) { out = append(out, fmtOrigin(id)) })
		r.OriginPair.Exclusive.ForEach(func(id uint32) { out = append(out, fmtOrigin(id)) })
	}
	for _, wd := range bs.Writes {
		out = append(out, "writes #"+strconv.Itoa(int(wd.Param)))
	}
	if !bs.WriteGlobal.IsEmpty() {
		out = append(out, "writes global")
	}
	for _, e := range bs.MustEndOnSuccess {
		out = append(out, "ends #"+strconv.Itoa(int(e)))
	}
	if len(out) == 0 {
		return "summary"
	}
	return strings.Join(out, ", ")
}

func (b *build) makePrivateUnitRecord(m *modNode, u *sccNode, g *sccGroup, bs *types.BoundarySummary, shared []uint32) *iface.PrivateUnitRecord {
	if !m.reusable(u.it, b.w.items) {
		return nil
	}
	deps := make([]types.Key, len(u.localDeps))
	for i, dep := range u.localDeps {
		deps[i] = b.w.items.Get(dep).Key
	}
	return &iface.PrivateUnitRecord{
		Boundary:         cloneBoundary(bs),
		LocalDeps:        deps,
		SCCSize:          uint32(len(g.members)),
		SelfLoop:         g.selfLoop,
		SCCDigest:        g.digest,
		SharedBeforeFail: slices.Clone(shared),
	}
}

func (fc *frontCache) readPrivateUnit(bundle, funcKey source.Hash) (*iface.PrivateUnitRecord, bool) {
	if fc == nil {
		return nil, false
	}
	raw, ok := fc.result(funcRef{bundle: bundle, key: iface.PrivateUnitCacheKey(funcKey)})
	if !ok {
		return nil, false
	}
	return iface.DecodePrivateUnitRecord(raw)
}

func (b *build) appendPrivateUnitsToBundle(m *modNode, ifc *iface.Interface, items []bundleItem) []bundleItem {
	if ifc == nil {
		return items
	}
	for _, fr := range ifc.Funcs {
		id, ok := b.w.items.ByKey(fr.Item)
		if !ok {
			continue
		}
		u := m.unit(id)
		if u == nil || u.reused || u.priv == nil {
			continue
		}
		items = append(items, bundleItem{
			key:   iface.PrivateUnitCacheKey(fr.Entry),
			bytes: iface.EncodePrivateUnitRecord(u.priv),
		})
	}
	return items
}

func emptyCanonicalBoundary(sig *types.Signature) *types.BoundarySummary {
	n := uint32(0)
	if sig != nil {
		n = uint32(len(sig.Params))
	}
	bs := &types.BoundarySummary{NumParams: n}
	bs.Canonicalize()
	return bs
}

func cloneBoundary(bs *types.BoundarySummary) *types.BoundarySummary {
	if bs == nil {
		return nil
	}
	cp := bs.Clone()
	cp.Canonicalize()
	return cp
}

func clearLocalBit(b *types.OriginBits) {
	if len(*b) > 0 {
		(*b)[0] &^= uint64(1) << types.OriginIDLocal
		b.Trim()
	}
}

func stripLocalOriginBits(bs *types.BoundarySummary) *types.BoundarySummary {
	if bs == nil {
		return nil
	}
	cp := bs.Clone()
	for i := range cp.Returns {
		clearLocalBit(&cp.Returns[i].Shared)
		clearLocalBit(&cp.Returns[i].Exclusive)
	}
	for i := range cp.Writes {
		clearLocalBit(&cp.Writes[i].Shared)
		clearLocalBit(&cp.Writes[i].Exclusive)
	}
	clearLocalBit(&cp.WriteGlobal.Shared)
	clearLocalBit(&cp.WriteGlobal.Exclusive)
	cp.Canonicalize()
	return cp
}

func mergeSortedParams(a, b []types.ParamIndex) []types.ParamIndex {
	if len(a) == 0 && len(b) == 0 {
		return nil
	}
	out := make([]types.ParamIndex, 0, len(a)+len(b))
	out = append(out, a...)
	out = append(out, b...)
	slices.Sort(out)
	return slices.Compact(out)
}

func joinBoundarySummaries(a, b *types.BoundarySummary) *types.BoundarySummary {
	if a == nil && b == nil {
		return nil
	}
	numParams := uint32(0)
	if a != nil {
		numParams = max(numParams, a.NumParams)
	}
	if b != nil {
		numParams = max(numParams, b.NumParams)
	}
	out := &types.BoundarySummary{NumParams: numParams}
	copyInto := func(src *types.BoundarySummary) {
		if src == nil {
			return
		}
		for _, po := range src.PathOrigins {
			_, _ = out.AddPathOrigin(po.Param, po.Path)
		}
		translatePair := func(dst *types.OriginPair, pair types.OriginPair) {
			addOne := func(shared bool, id uint32) {
				orig := src.Origin(id)
				var dstID uint32
				switch orig.Kind {
				case types.OriginLocal:
					dstID = types.OriginIDLocal
				case types.OriginStaticRO:
					dstID = types.OriginIDStaticRO
				case types.OriginGlobalWritable:
					dstID = types.OriginIDGlobalWritable
				case types.OriginHeld:
					dstID = out.HeldOrigin(orig.Param)
				case types.OriginBehindAny:
					dstID = out.BehindAnyOrigin(orig.Param)
				case types.OriginBehindPath:
					if pid, ok := out.AddPathOrigin(orig.Param, orig.Path); ok {
						dstID = pid
					} else {
						dstID = out.BehindAnyOrigin(orig.Param)
					}
				}
				if shared {
					dst.Shared.Set(dstID)
				} else {
					dst.Exclusive.Set(dstID)
				}
			}
			pair.Shared.ForEach(func(id uint32) { addOne(true, id) })
			pair.Exclusive.ForEach(func(id uint32) { addOne(false, id) })
		}
		for _, r := range src.Returns {
			translatePair(out.EnsureReturn(r.Whole, r.Field), r.OriginPair)
		}
		for _, w := range src.Writes {
			translatePair(out.EnsureWrite(w.Param, w.Path), w.OriginPair)
		}
		translatePair(&out.WriteGlobal, src.WriteGlobal)
	}
	copyInto(a)
	copyInto(b)
	out.MustEndOnSuccess = mergeSortedParams(nil, nil)
	if a != nil {
		out.MustEndOnSuccess = mergeSortedParams(out.MustEndOnSuccess, a.MustEndOnSuccess)
	}
	if b != nil {
		out.MustEndOnSuccess = mergeSortedParams(out.MustEndOnSuccess, b.MustEndOnSuccess)
	}
	out.Canonicalize()
	return out
}
