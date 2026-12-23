// Why: GPU backends suffer severe performance and register-pressure regressions
// when large Uniform/Immediate structs are copied into temporary locals before
// indexing a single field or element, and drivers over-unroll dynamic loops
// unless marked with LoopControl.DontUnroll / [loop].
//
// What: optimize(m *Module) — attaches DontUnroll() loop hints to their
// enclosing StLoop, and forwards single-assigned ExUniformLoad/ExImmediateLoad
// locals directly into downstream ExField/ExIndex chains so SPIR-V and HLSL
// emit direct buffer access chains with zero whole-struct copies.
//
// How: pure structural rewrite over Module.Funcs before checkUniformity and
// inferCapabilities so uniformity analysis and capability inference see the
// exact optimized IR.

package gpuir

func optimize(m *Module) {
	for _, fn := range m.Funcs {
		fn.Body = attachLoopHints(fn.Body, nil)
		forwardUniformAndImm(fn)
	}
}

// attachLoopHints strips StLoopHint statements and marks the immediately
// enclosing StLoop with DontUnroll = true.
func attachLoopHints(stmts []Stmt, curLoop *Stmt) []Stmt {
	out := make([]Stmt, 0, len(stmts))
	for i := range stmts {
		st := stmts[i]
		switch st.Kind {
		case StLoopHint:
			if curLoop != nil {
				curLoop.DontUnroll = true
			}
			continue
		case StIf:
			st.Then = attachLoopHints(st.Then, curLoop)
			st.Else = attachLoopHints(st.Else, curLoop)
		case StSwitch:
			for ci := range st.Cases {
				st.Cases[ci].Body = attachLoopHints(st.Cases[ci].Body, curLoop)
			}
			st.Default = attachLoopHints(st.Default, curLoop)
		case StLoop:
			st.Body = attachLoopHints(st.Body, &st)
		}
		out = append(out, st)
	}
	return out
}

// forwardUniformAndImm replaces reads of single-assigned locals initialized
// directly from ExUniformLoad or ExImmediateLoad (which are immutable across
// the entire shader invocation) with the source expression itself, and removes
// dead whole-struct copy statements.
func forwardUniformAndImm(fn *Func) {
	n := len(fn.Locals)
	if n == 0 {
		return
	}
	writes := make([]int, n)
	for _, p := range fn.Params {
		if int(p) < n {
			writes[p]++
		}
	}
	countWrites(fn.Body, writes)

	env := make([]*Expr, n)
	fn.Body = rewriteScope(fn.Body, writes, env)

	// Prune now-dead single-assigned ExUniformLoad / ExImmediateLoad stores.
	reads := make([]int, n)
	countReads(fn.Body, reads)
	fn.Body = pruneDeadLoads(fn.Body, writes, reads)
}

func countWrites(stmts []Stmt, writes []int) {
	for i := range stmts {
		st := &stmts[i]
		switch st.Kind {
		case StAssign:
			if !st.LHS.IsPrivate && int(st.LHS.Local) < len(writes) {
				writes[st.LHS.Local]++
			}
		case StAtomic, StCall:
			if st.HasDest && int(st.Dest) < len(writes) {
				writes[st.Dest]++
			}
		case StRayQueryProceed:
			if int(st.Dest) < len(writes) {
				writes[st.Dest]++
			}
		case StIf:
			countWrites(st.Then, writes)
			countWrites(st.Else, writes)
		case StSwitch:
			for ci := range st.Cases {
				countWrites(st.Cases[ci].Body, writes)
			}
			countWrites(st.Default, writes)
		case StLoop:
			countWrites(st.Body, writes)
		}
	}
}

func rewriteScope(stmts []Stmt, writes []int, env []*Expr) []Stmt {
	// Copy env so assignments inside a nested scope do not leak outside it.
	localEnv := append([]*Expr(nil), env...)
	for i := range stmts {
		st := &stmts[i]
		for si := range st.LHS.Steps {
			if st.LHS.Steps[si].IsIndex {
				st.LHS.Steps[si].Index = substExpr(st.LHS.Steps[si].Index, localEnv)
			}
		}
		st.RHS = substExpr(st.RHS, localEnv)
		st.Index = substExpr(st.Index, localEnv)
		st.Index2 = substExpr(st.Index2, localEnv)
		st.Layer = substExpr(st.Layer, localEnv)
		st.Value = substExpr(st.Value, localEnv)
		st.Cmp = substExpr(st.Cmp, localEnv)
		st.Cond = substExpr(st.Cond, localEnv)
		st.RQFlags = substExpr(st.RQFlags, localEnv)
		st.RQMask = substExpr(st.RQMask, localEnv)
		st.RQOrig = substExpr(st.RQOrig, localEnv)
		st.RQTMin = substExpr(st.RQTMin, localEnv)
		st.RQDir = substExpr(st.RQDir, localEnv)
		st.RQTMax = substExpr(st.RQTMax, localEnv)
		for ai := range st.Args {
			st.Args[ai] = substExpr(st.Args[ai], localEnv)
		}

		// Record single-assigned whole-local Uniform/Immediate loads (including
		// chains of ExField with constant indices rooted at Uniform/Immediate).
		if st.Kind == StAssign && !st.LHS.IsPrivate && len(st.LHS.Steps) == 0 &&
			int(st.LHS.Local) < len(writes) && writes[st.LHS.Local] == 1 &&
			isPureConstUniformChain(st.RHS) {
			localEnv[st.LHS.Local] = st.RHS
		}

		switch st.Kind {
		case StIf:
			st.Then = rewriteScope(st.Then, writes, localEnv)
			st.Else = rewriteScope(st.Else, writes, localEnv)
		case StSwitch:
			for ci := range st.Cases {
				st.Cases[ci].Body = rewriteScope(st.Cases[ci].Body, writes, localEnv)
			}
			st.Default = rewriteScope(st.Default, writes, localEnv)
		case StLoop:
			st.Body = rewriteScope(st.Body, writes, localEnv)
		}
	}
	return stmts
}

func isPureConstUniformChain(ex *Expr) bool {
	if ex == nil {
		return false
	}
	switch ex.Kind {
	case ExUniformLoad, ExImmediateLoad:
		return true
	case ExField:
		return isPureConstUniformChain(ex.A)
	}
	return false
}

func substExpr(ex *Expr, env []*Expr) *Expr {
	if ex == nil {
		return nil
	}
	if ex.Kind == ExLocal && int(ex.Local) < len(env) && env[ex.Local] != nil {
		return env[ex.Local]
	}
	ex.A = substExpr(ex.A, env)
	ex.B = substExpr(ex.B, env)
	ex.C = substExpr(ex.C, env)
	ex.D = substExpr(ex.D, env)
	for i := range ex.Args {
		ex.Args[i] = substExpr(ex.Args[i], env)
	}
	return ex
}

func countReads(stmts []Stmt, reads []int) {
	var walkExpr func(*Expr)
	walkExpr = func(e *Expr) {
		if e == nil {
			return
		}
		if e.Kind == ExLocal && int(e.Local) < len(reads) {
			reads[e.Local]++
		}
		walkExpr(e.A)
		walkExpr(e.B)
		walkExpr(e.C)
		walkExpr(e.D)
		for _, a := range e.Args {
			walkExpr(a)
		}
	}
	for i := range stmts {
		st := &stmts[i]
		for _, s := range st.LHS.Steps {
			if s.IsIndex {
				walkExpr(s.Index)
			}
		}
		walkExpr(st.RHS)
		walkExpr(st.Index)
		walkExpr(st.Index2)
		walkExpr(st.Layer)
		walkExpr(st.Value)
		walkExpr(st.Cmp)
		walkExpr(st.Cond)
		walkExpr(st.RQFlags)
		walkExpr(st.RQMask)
		walkExpr(st.RQOrig)
		walkExpr(st.RQTMin)
		walkExpr(st.RQDir)
		walkExpr(st.RQTMax)
		for _, a := range st.Args {
			walkExpr(a)
		}
		countReads(st.Then, reads)
		countReads(st.Else, reads)
		for ci := range st.Cases {
			countReads(st.Cases[ci].Body, reads)
		}
		countReads(st.Default, reads)
		countReads(st.Body, reads)
	}
}

func pruneDeadLoads(stmts []Stmt, writes, reads []int) []Stmt {
	out := make([]Stmt, 0, len(stmts))
	for i := range stmts {
		st := stmts[i]
		if st.Kind == StAssign && !st.LHS.IsPrivate && len(st.LHS.Steps) == 0 &&
			int(st.LHS.Local) < len(writes) && writes[st.LHS.Local] == 1 && reads[st.LHS.Local] == 0 &&
			isPureConstUniformChain(st.RHS) {
			continue
		}
		switch st.Kind {
		case StIf:
			st.Then = pruneDeadLoads(st.Then, writes, reads)
			st.Else = pruneDeadLoads(st.Else, writes, reads)
		case StSwitch:
			for ci := range st.Cases {
				st.Cases[ci].Body = pruneDeadLoads(st.Cases[ci].Body, writes, reads)
			}
			st.Default = pruneDeadLoads(st.Default, writes, reads)
		case StLoop:
			st.Body = pruneDeadLoads(st.Body, writes, reads)
		}
		out = append(out, st)
	}
	return out
}
