// Why: GPU workgroup, storage, and subgroup barriers executed inside divergent
// control flow or after a conditional early return/discard cause hardware
// deadlocks or undefined behavior on Vulkan and Direct3D 12.
//
// What: checkUniformity (E1305) performing whole-module interprocedural taint
// analysis over all GPUIR functions (handling 2D workgroup loads, subgroup
// operations, helper calls, loops with divergent breaks/continues, and fragment
// discards).
//
// How: first computes per-function summaries (whether a helper contains any
// barrier or can return a thread-varying value), then runs fixed-point taint
// propagation and emits E1305 for any barrier or barrier-bearing call reached
// in divergent control flow.

package gpuir

import "mk/internal/diag"

// checkUniformity verifies that every WorkgroupBarrier, StorageBarrier,
// MemoryBarrier (in compute) and SubgroupBarrier (in any stage) executes in
// uniform control flow.
func checkUniformity(m *Module) []*diag.Diagnostic {
	if int(m.EntryFunc) >= len(m.Funcs) {
		return nil
	}
	numFuncs := len(m.Funcs)
	numPrivs := len(m.Privates)
	fnHasBarrier := make([]bool, numFuncs)
	fnHasSubgroupBarrier := make([]bool, numFuncs)
	fnReturnsVarying := make([]bool, numFuncs)
	fnWritesPriv := make([][]bool, numFuncs)
	fnReadsPriv := make([][]bool, numFuncs)
	if numPrivs > 0 {
		for fi := range m.Funcs {
			fnWritesPriv[fi] = make([]bool, numPrivs)
			fnReadsPriv[fi] = make([]bool, numPrivs)
		}
	}

	// 1. Compute conservative per-function summaries bottom-up to fixed point.
	var scanExprReadsPriv func(uint32, *Expr) bool
	scanExprReadsPriv = func(fi uint32, e *Expr) bool {
		if e == nil || numPrivs == 0 {
			return false
		}
		changed := false
		if e.Kind == ExPrivate && int(e.Target) < numPrivs && !fnReadsPriv[fi][e.Target] {
			fnReadsPriv[fi][e.Target] = true
			changed = true
		}
		if e.Kind == ExCall && int(e.Target) < numFuncs {
			for pid := 0; pid < numPrivs; pid++ {
				if fnReadsPriv[e.Target][pid] && !fnReadsPriv[fi][pid] {
					fnReadsPriv[fi][pid] = true
					changed = true
				}
			}
		}
		if scanExprReadsPriv(fi, e.A) {
			changed = true
		}
		if scanExprReadsPriv(fi, e.B) {
			changed = true
		}
		if scanExprReadsPriv(fi, e.C) {
			changed = true
		}
		if scanExprReadsPriv(fi, e.D) {
			changed = true
		}
		for _, a := range e.Args {
			if scanExprReadsPriv(fi, a) {
				changed = true
			}
		}
		return changed
	}

	var scanExprIntrinsicVarying func(*Expr) bool
	scanExprIntrinsicVarying = func(e *Expr) bool {
		if e == nil {
			return false
		}
		switch e.Kind {
		case ExStageIn:
			if int(e.Target) < len(m.Inputs) {
				b := m.Inputs[e.Target].Builtin
				if b == BuiltinWorkgroupId || b == BuiltinNumWorkgroups {
					return false
				}
			}
			return true
		case ExWaveOp:
			return e.WaveOp != WaveSize && e.WaveOp != WaveNumSubgroups
		case ExRayQueryGet:
			return true
		case ExCall:
			if int(e.Target) < numFuncs && fnReturnsVarying[e.Target] {
				return true
			}
		}
		if scanExprIntrinsicVarying(e.A) || scanExprIntrinsicVarying(e.B) || scanExprIntrinsicVarying(e.C) || scanExprIntrinsicVarying(e.D) {
			return true
		}
		for _, a := range e.Args {
			if scanExprIntrinsicVarying(a) {
				return true
			}
		}
		return false
	}

	var scanStmtsSummary func(uint32, []Stmt) bool
	scanStmtsSummary = func(fi uint32, stmts []Stmt) bool {
		changed := false
		for i := range stmts {
			st := &stmts[i]
			switch st.Kind {
			case StAssign:
				if st.LHS.IsPrivate && int(st.LHS.PrivateID) < numPrivs && !fnWritesPriv[fi][st.LHS.PrivateID] {
					fnWritesPriv[fi][st.LHS.PrivateID] = true
					changed = true
				}
				for _, step := range st.LHS.Steps {
					if step.IsIndex {
						if scanExprReadsPriv(fi, step.Index) {
							changed = true
						}
						if !fnReturnsVarying[fi] && scanExprIntrinsicVarying(step.Index) {
							fnReturnsVarying[fi] = true
							changed = true
						}
					}
				}
			case StBarrier:
				if st.Barrier == BarrierSubgroup {
					if !fnHasSubgroupBarrier[fi] {
						fnHasSubgroupBarrier[fi] = true
						changed = true
					}
				} else if !fnHasBarrier[fi] {
					fnHasBarrier[fi] = true
					changed = true
				}
			case StAtomic, StRayQueryProceed:
				if !fnReturnsVarying[fi] {
					fnReturnsVarying[fi] = true
					changed = true
				}
			case StCall:
				if int(st.Target) < numFuncs {
					if fnHasBarrier[st.Target] && !fnHasBarrier[fi] {
						fnHasBarrier[fi] = true
						changed = true
					}
					if fnHasSubgroupBarrier[st.Target] && !fnHasSubgroupBarrier[fi] {
						fnHasSubgroupBarrier[fi] = true
						changed = true
					}
					if fnReturnsVarying[st.Target] && !fnReturnsVarying[fi] {
						fnReturnsVarying[fi] = true
						changed = true
					}
					for pid := 0; pid < numPrivs; pid++ {
						if fnWritesPriv[st.Target][pid] && !fnWritesPriv[fi][pid] {
							fnWritesPriv[fi][pid] = true
							changed = true
						}
						if fnReadsPriv[st.Target][pid] && !fnReadsPriv[fi][pid] {
							fnReadsPriv[fi][pid] = true
							changed = true
						}
					}
				}
			case StIf:
				if scanStmtsSummary(fi, st.Then) {
					changed = true
				}
				if scanStmtsSummary(fi, st.Else) {
					changed = true
				}
			case StSwitch:
				for ci := range st.Cases {
					if scanStmtsSummary(fi, st.Cases[ci].Body) {
						changed = true
					}
				}
				if scanStmtsSummary(fi, st.Default) {
					changed = true
				}
			case StLoop:
				if scanStmtsSummary(fi, st.Body) {
					changed = true
				}
			}
			if scanExprReadsPriv(fi, st.RHS) || scanExprReadsPriv(fi, st.Value) || scanExprReadsPriv(fi, st.Cond) || scanExprReadsPriv(fi, st.Index) || scanExprReadsPriv(fi, st.Index2) {
				changed = true
			}
			for _, a := range st.Args {
				if scanExprReadsPriv(fi, a) {
					changed = true
				}
			}
			if !fnReturnsVarying[fi] {
				if scanExprIntrinsicVarying(st.RHS) || scanExprIntrinsicVarying(st.Value) || scanExprIntrinsicVarying(st.Cond) || scanExprIntrinsicVarying(st.Index) || scanExprIntrinsicVarying(st.Index2) {
					fnReturnsVarying[fi] = true
					changed = true
				} else {
					for _, a := range st.Args {
						if scanExprIntrinsicVarying(a) {
							fnReturnsVarying[fi] = true
							changed = true
							break
						}
					}
				}
			}
		}
		return changed
	}
	for iter := 0; iter < numFuncs+2; iter++ {
		changed := false
		for fi, fn := range m.Funcs {
			if scanStmtsSummary(uint32(fi), fn.Body) {
				changed = true
			}
		}
		if !changed {
			break
		}
	}

	// On vertex/fragment stages, only run uniformity checking when a SubgroupBarrier exists.
	if m.Stage != StageCompute && !fnHasSubgroupBarrier[m.EntryFunc] {
		return nil
	}

	fn := m.Funcs[m.EntryFunc]
	varying := make([]bool, len(fn.Locals))
	privVarying := make([]bool, len(m.Privates))

	var exprVarying func(*Expr) bool
	exprVarying = func(e *Expr) bool {
		if e == nil {
			return false
		}
		switch e.Kind {
		case ExZero, ExConst, ExUniformLoad, ExImmediateLoad, ExStorageLen:
			return false
		case ExLocal:
			return int(e.Local) < len(varying) && varying[e.Local]
		case ExPrivate:
			return int(e.Target) < len(privVarying) && privVarying[e.Target]
		case ExStageIn:
			if int(e.Target) < len(m.Inputs) {
				b := m.Inputs[e.Target].Builtin
				if b == BuiltinWorkgroupId || b == BuiltinNumWorkgroups {
					return false
				}
			}
			return true
		case ExWorkgroupLoad:
			if e.A == nil && e.B == nil {
				return false
			}
			return exprVarying(e.A) || exprVarying(e.B)
		case ExStorageLoad:
			return exprVarying(e.A)
		case ExField, ExSwizzle, ExUnary, ExCast:
			return exprVarying(e.A)
		case ExIndex, ExBinary:
			return exprVarying(e.A) || exprVarying(e.B)
		case ExSelect:
			return exprVarying(e.A) || exprVarying(e.B) || exprVarying(e.C)
		case ExConstruct, ExMath:
			for _, a := range e.Args {
				if exprVarying(a) {
					return true
				}
			}
			return false
		case ExCall:
			if int(e.Target) < numFuncs {
				if fnReturnsVarying[e.Target] {
					return true
				}
				for pid := 0; pid < numPrivs; pid++ {
					if fnReadsPriv[e.Target][pid] && privVarying[pid] {
						return true
					}
				}
			}
			for _, a := range e.Args {
				if exprVarying(a) {
					return true
				}
			}
			return false
		case ExTexOp:
			if e.TexOp == TexDimensions || e.TexOp == StorageTexDimensions {
				return false
			}
			for _, a := range e.Args {
				if exprVarying(a) {
					return true
				}
			}
			return false
		case ExWaveOp:
			switch e.WaveOp {
			case WaveSize, WaveNumSubgroups:
				return false
			default:
				return true
			}
		case ExRayQueryGet:
			return true
		}
		return true
	}

	// Fixed-point taint propagation across locals and control flow.
	var propagate func(stmts []Stmt, div bool) (changed bool, divRet bool)
	propagate = func(stmts []Stmt, div bool) (bool, bool) {
		changed := false
		divRet := false
		for i := range stmts {
			st := &stmts[i]
			effDiv := div || divRet
			switch st.Kind {
			case StAssign:
				v := effDiv || exprVarying(st.RHS)
				for _, step := range st.LHS.Steps {
					if step.IsIndex && exprVarying(step.Index) {
						v = true
					}
				}
				if st.LHS.IsPrivate {
					if v && int(st.LHS.PrivateID) < len(privVarying) && !privVarying[st.LHS.PrivateID] {
						privVarying[st.LHS.PrivateID] = true
						changed = true
					}
				} else if v && int(st.LHS.Local) < len(varying) && !varying[st.LHS.Local] {
					varying[st.LHS.Local] = true
					changed = true
				}
			case StAtomic:
				if st.HasDest && int(st.Dest) < len(varying) && !varying[st.Dest] {
					varying[st.Dest] = true
					changed = true
				}
			case StRayQueryProceed:
				if int(st.Dest) < len(varying) && !varying[st.Dest] {
					varying[st.Dest] = true
					changed = true
				}
			case StCall:
				v := effDiv
				if int(st.Target) < numFuncs {
					if fnReturnsVarying[st.Target] {
						v = true
					}
					for pid := 0; pid < numPrivs; pid++ {
						if fnReadsPriv[st.Target][pid] && privVarying[pid] {
							v = true
							break
						}
					}
				}
				if !v {
					for _, a := range st.Args {
						if exprVarying(a) {
							v = true
							break
						}
					}
				}
				if v {
					if st.HasDest && int(st.Dest) < len(varying) && !varying[st.Dest] {
						varying[st.Dest] = true
						changed = true
					}
					if int(st.Target) < numFuncs {
						for pid := 0; pid < numPrivs; pid++ {
							if fnWritesPriv[st.Target][pid] && !privVarying[pid] {
								privVarying[pid] = true
								changed = true
							}
						}
					}
				}
			case StReturn, StDiscard:
				if effDiv {
					divRet = true
				}
			case StIf:
				branchDiv := effDiv || exprVarying(st.Cond)
				c1, r1 := propagate(st.Then, branchDiv)
				c2, r2 := propagate(st.Else, branchDiv)
				if c1 || c2 {
					changed = true
				}
				if r1 || r2 {
					divRet = true
				}
			case StSwitch:
				branchDiv := effDiv || exprVarying(st.Cond)
				for ci := range st.Cases {
					c1, r1 := propagate(st.Cases[ci].Body, branchDiv)
					if c1 {
						changed = true
					}
					if r1 {
						divRet = true
					}
				}
				c2, r2 := propagate(st.Default, branchDiv)
				if c2 {
					changed = true
				}
				if r2 {
					divRet = true
				}
			case StLoop:
				loopDiv := effDiv || loopHasDivergentControl(st.Body, exprVarying)
				c1, r1 := propagate(st.Body, loopDiv)
				if c1 {
					changed = true
				}
				if r1 {
					divRet = true
				}
			}
		}
		return changed, divRet
	}

	for iter := 0; iter < len(fn.Locals)+len(m.Privates)+4; iter++ {
		ch, _ := propagate(fn.Body, false)
		if !ch {
			break
		}
	}

	// Final verification pass: flag any barrier or barrier-bearing call under divergent control flow.
	var diags []*diag.Diagnostic
	var check func(stmts []Stmt, div bool) (divRet bool)
	check = func(stmts []Stmt, div bool) bool {
		divRet := false
		for i := range stmts {
			st := &stmts[i]
			effDiv := div || divRet
			switch st.Kind {
			case StBarrier:
				if effDiv {
					msg := "GPU barrier cannot execute inside divergent control flow"
					if divRet && !div {
						msg = "GPU barrier cannot execute after a conditional early `return` or `discard` (some invocations already exited)"
					}
					diags = append(diags, diag.New(diag.E1305, st.Span, msg))
				}
			case StCall:
				if effDiv && int(st.Target) < numFuncs && (fnHasBarrier[st.Target] || fnHasSubgroupBarrier[st.Target]) {
					msg := "GPU helper containing a barrier cannot be called inside divergent control flow"
					if divRet && !div {
						msg = "GPU helper containing a barrier cannot be called after a conditional early `return` or `discard`"
					}
					diags = append(diags, diag.New(diag.E1305, st.Span, msg))
				}
			case StReturn, StDiscard:
				if effDiv {
					divRet = true
				}
			case StIf:
				branchDiv := effDiv || exprVarying(st.Cond)
				r1 := check(st.Then, branchDiv)
				r2 := check(st.Else, branchDiv)
				if r1 || r2 {
					divRet = true
				}
			case StSwitch:
				branchDiv := effDiv || exprVarying(st.Cond)
				for ci := range st.Cases {
					if check(st.Cases[ci].Body, branchDiv) {
						divRet = true
					}
				}
				if check(st.Default, branchDiv) {
					divRet = true
				}
			case StLoop:
				loopDiv := effDiv || loopHasDivergentControl(st.Body, exprVarying)
				if check(st.Body, loopDiv) {
					divRet = true
				}
			}
		}
		return divRet
	}
	check(fn.Body, false)
	return diags
}

// loopHasDivergentControl reports whether a loop body contains a `break`,
// `continue`, `return`, or `discard` inside a branch conditioned on a varying expression.
func loopHasDivergentControl(body []Stmt, exprVarying func(*Expr) bool) bool {
	var walk func(stmts []Stmt, div bool) bool
	walk = func(stmts []Stmt, div bool) bool {
		for i := range stmts {
			st := &stmts[i]
			switch st.Kind {
			case StBreak, StContinue, StReturn, StDiscard:
				if div {
					return true
				}
			case StIf:
				bDiv := div || exprVarying(st.Cond)
				if walk(st.Then, bDiv) || walk(st.Else, bDiv) {
					return true
				}
			case StSwitch:
				bDiv := div || exprVarying(st.Cond)
				for ci := range st.Cases {
					if walk(st.Cases[ci].Body, bDiv) {
						return true
					}
				}
				if walk(st.Default, bDiv) {
					return true
				}
			case StLoop:
				if hasDivergentReturn(st.Body, div, exprVarying) {
					return true
				}
			}
		}
		return false
	}
	return walk(body, false)
}

func hasDivergentReturn(body []Stmt, div bool, exprVarying func(*Expr) bool) bool {
	for i := range body {
		st := &body[i]
		switch st.Kind {
		case StReturn, StDiscard:
			if div {
				return true
			}
		case StIf:
			bDiv := div || exprVarying(st.Cond)
			if hasDivergentReturn(st.Then, bDiv, exprVarying) || hasDivergentReturn(st.Else, bDiv, exprVarying) {
				return true
			}
		case StSwitch:
			bDiv := div || exprVarying(st.Cond)
			for ci := range st.Cases {
				if hasDivergentReturn(st.Cases[ci].Body, bDiv, exprVarying) {
					return true
				}
			}
			if hasDivergentReturn(st.Default, bDiv, exprVarying) {
				return true
			}
		case StLoop:
			if hasDivergentReturn(st.Body, div, exprVarying) {
				return true
			}
		}
	}
	return false
}
