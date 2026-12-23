// Why: emitting GPUIR functions, structured control flow, expressions,
// bounds-guarded buffer/workgroup ops, textures, wave ops, and inline ray
// queries into SPIR-V 1.6 instructions is the core code generator for Vulkan.
//
// What: emitter.emitFunc, emitStmts, emitExpr, emitBinary, emitCast, emitMath,
// emitTexOp, emitWaveOp, emitRayQueryGet, and helper builders.
//
// How: separates Function-scope OpVariable declarations into fnVars so helper
// temporaries can be allocated mid-expression and spliced cleanly right after
// the function entry OpLabel; emits strict structured OpSelectionMerge and
// OpLoopMerge blocks with distinct loop continue targets.

package spirv

import (
	"mk/internal/gpuir"
)

func (e *emitter) emitFunc(fnIdx uint32) {
	e.emitFuncDef(e.funcIDs[fnIdx], e.m.Funcs[fnIdx])
}

func (e *emitter) emitFuncDef(fnID uint32, fn *gpuir.Func) {
	e.curFn = fn
	e.curLocalVar = make([]uint32, len(fn.Locals))
	e.fnVars = nil
	e.fnBody = nil
	e.terminated = false
	e.loopBreak = nil
	e.loopCont = nil

	retTy := e.localType(fn.RetType)
	paramTys := make([]uint32, len(fn.Params))
	paramIDs := make([]uint32, len(fn.Params))
	for i, pl := range fn.Params {
		paramTys[i] = e.localType(fn.Locals[pl].Type)
		paramIDs[i] = e.allocID()
	}
	ft := e.fnType(retTy, paramTys)

	// Declare Function-scope OpVariable for every local (including params copied in).
	isParam := make([]bool, len(fn.Locals))
	for _, pl := range fn.Params {
		isParam[pl] = true
	}
	for i, l := range fn.Locals {
		if e.typeHasF16(l.Type) {
			e.requireCap(CapFloat16)
		}
		spvT := e.localType(l.Type)
		vid := e.allocFnVar(spvT)
		e.curLocalVar[i] = vid
		if !isParam[i] && !l.IsRayQuery {
			e.emitInst(&e.fnBody, OpStore, vid, e.constNull(spvT))
		}
	}
	for i, pl := range fn.Params {
		e.emitInst(&e.fnBody, OpStore, e.curLocalVar[pl], paramIDs[i])
	}

	e.emitStmts(fn.Body)
	if !e.terminated {
		if fn.RetType == e.m.Types.Void {
			e.emitInst(&e.fnBody, OpReturn)
		} else {
			e.emitInst(&e.fnBody, OpReturnValue, e.constNull(retTy))
		}
	}

	// Stitch OpFunction + OpFunctionParameter + entry OpLabel + fnVars + fnBody + OpFunctionEnd.
	e.emitInst(&e.funcs, OpFunction, retTy, fnID, 0, ft)
	for i, pt := range paramTys {
		e.emitInst(&e.funcs, OpFunctionParameter, pt, paramIDs[i])
	}
	entryLbl := e.allocID()
	e.emitInst(&e.funcs, OpLabel, entryLbl)
	e.funcs = append(e.funcs, e.fnVars...)
	e.funcs = append(e.funcs, e.fnBody...)
	e.emitInst(&e.funcs, OpFunctionEnd)
}

func (e *emitter) allocFnVar(spvTy uint32) uint32 {
	pty := e.ptrType(SCFunction, spvTy)
	vid := e.allocID()
	e.emitInst(&e.fnVars, OpVariable, pty, vid, SCFunction)
	return vid
}

func (e *emitter) emitStmts(stmts []gpuir.Stmt) {
	for i := range stmts {
		if e.terminated {
			return
		}
		e.emitStmt(&stmts[i])
	}
}

func (e *emitter) emitStmt(st *gpuir.Stmt) {
	tt := e.m.Types
	switch st.Kind {
	case gpuir.StAssign:
		val := e.emitExpr(st.RHS)
		ptr := e.emitLValuePtr(st.LHS)
		e.emitInst(&e.fnBody, OpStore, ptr, val)

	case gpuir.StStore:
		// Bounds-checked storage write: if idx < OpArrayLength(buf, 0) { buf[idx] = val }
		idx := e.emitExpr(st.Index)
		val := e.emitExpr(st.Value)
		b := e.m.Bindings[st.Target]
		bufVar := e.bindVars[st.Target]
		lenID := e.emitArrayLength(bufVar)
		cond := e.allocID()
		e.emitInst(&e.fnBody, OpULessThan, e.localType(tt.Bool), cond, idx, lenID)
		thenLbl, mergeLbl := e.allocID(), e.allocID()
		e.emitInst(&e.fnBody, OpSelectionMerge, mergeLbl, 0)
		e.emitInst(&e.fnBody, OpBranchConditional, cond, thenLbl, mergeLbl)
		e.emitInst(&e.fnBody, OpLabel, thenLbl)
		bufElemTy := e.bindElemBufTy[st.Target]
		localElemTy := e.localType(b.ElemType)
		storeVal := val
		if bufElemTy != localElemTy {
			storeVal = e.allocID()
			e.emitInst(&e.fnBody, OpCopyLogical, bufElemTy, storeVal, val)
		}
		ptr := e.allocID()
		e.emitInst(&e.fnBody, OpAccessChain, e.ptrType(SCStorageBuffer, bufElemTy), ptr, bufVar, e.constU32(0), idx)
		e.emitInst(&e.fnBody, OpStore, ptr, storeVal)
		e.emitInst(&e.fnBody, OpBranch, mergeLbl)
		e.emitInst(&e.fnBody, OpLabel, mergeLbl)

	case gpuir.StWorkgroupStore:
		val := e.emitExpr(st.Value)
		w := e.m.Workgroups[st.Target]
		wgVar := e.wgVars[st.Target]
		if st.Index == nil {
			e.emitInst(&e.fnBody, OpStore, wgVar, val)
		} else if st.Index2 != nil {
			iID := e.emitExpr(st.Index)
			jID := e.emitExpr(st.Index2)
			outerT := tt.Get(w.Type)
			innerT := tt.Get(outerT.Elem)
			c1, c2, cond := e.allocID(), e.allocID(), e.allocID()
			e.emitInst(&e.fnBody, OpULessThan, e.localType(tt.Bool), c1, iID, e.constU32(outerT.Len))
			e.emitInst(&e.fnBody, OpULessThan, e.localType(tt.Bool), c2, jID, e.constU32(innerT.Len))
			e.emitInst(&e.fnBody, OpLogicalAnd, e.localType(tt.Bool), cond, c1, c2)
			thenLbl, mergeLbl := e.allocID(), e.allocID()
			e.emitInst(&e.fnBody, OpSelectionMerge, mergeLbl, 0)
			e.emitInst(&e.fnBody, OpBranchConditional, cond, thenLbl, mergeLbl)
			e.emitInst(&e.fnBody, OpLabel, thenLbl)
			elemSpv := e.localType(innerT.Elem)
			ptr := e.allocID()
			e.emitInst(&e.fnBody, OpAccessChain, e.ptrType(SCWorkgroup, elemSpv), ptr, wgVar, iID, jID)
			e.emitInst(&e.fnBody, OpStore, ptr, val)
			e.emitInst(&e.fnBody, OpBranch, mergeLbl)
			e.emitInst(&e.fnBody, OpLabel, mergeLbl)
		} else {
			idx := e.emitExpr(st.Index)
			arrT := tt.Get(w.Type)
			cond := e.allocID()
			e.emitInst(&e.fnBody, OpULessThan, e.localType(tt.Bool), cond, idx, e.constU32(arrT.Len))
			thenLbl, mergeLbl := e.allocID(), e.allocID()
			e.emitInst(&e.fnBody, OpSelectionMerge, mergeLbl, 0)
			e.emitInst(&e.fnBody, OpBranchConditional, cond, thenLbl, mergeLbl)
			e.emitInst(&e.fnBody, OpLabel, thenLbl)
			elemSpv := e.localType(arrT.Elem)
			ptr := e.allocID()
			e.emitInst(&e.fnBody, OpAccessChain, e.ptrType(SCWorkgroup, elemSpv), ptr, wgVar, idx)
			e.emitInst(&e.fnBody, OpStore, ptr, val)
			e.emitInst(&e.fnBody, OpBranch, mergeLbl)
			e.emitInst(&e.fnBody, OpLabel, mergeLbl)
		}

	case gpuir.StAtomic:
		e.emitAtomicStmt(st)

	case gpuir.StTexStore:
		b := e.m.Bindings[st.Target]
		img := e.allocID()
		e.emitInst(&e.fnBody, OpLoad, e.bindImgTy[st.Target], img, e.bindVars[st.Target])
		coord := e.emitExpr(st.Index)
		if st.Layer != nil {
			layer := e.emitExpr(st.Layer)
			cx := e.allocID()
			cy := e.allocID()
			e.emitInst(&e.fnBody, OpCompositeExtract, e.localType(tt.I32), cx, coord, 0)
			e.emitInst(&e.fnBody, OpCompositeExtract, e.localType(tt.I32), cy, coord, 1)
			c3 := e.allocID()
			e.emitInst(&e.fnBody, OpCompositeConstruct, e.localType(tt.Vec(tt.I32, 3)), c3, cx, cy, layer)
			coord = c3
		}
		val := e.emitExpr(st.Value)
		_ = b
		e.emitInst(&e.fnBody, OpImageWrite, img, coord, val)

	case gpuir.StBarrier:
		switch st.Barrier {
		case gpuir.BarrierWorkgroup:
			e.emitInst(&e.fnBody, OpControlBarrier, e.constU32(ScopeWorkgroup), e.constU32(ScopeWorkgroup), e.constU32(MemSemAcqRel|MemSemWorkgroupMem))
		case gpuir.BarrierStorage:
			e.emitInst(&e.fnBody, OpControlBarrier, e.constU32(ScopeWorkgroup), e.constU32(ScopeDevice), e.constU32(MemSemAcqRel|MemSemUniformMemory|MemSemImageMemory))
		case gpuir.BarrierMemory:
			e.emitInst(&e.fnBody, OpMemoryBarrier, e.constU32(ScopeDevice), e.constU32(MemSemAcqRel|MemSemUniformMemory|MemSemWorkgroupMem|MemSemImageMemory))
		case gpuir.BarrierSubgroup:
			e.emitInst(&e.fnBody, OpControlBarrier, e.constU32(ScopeSubgroup), e.constU32(ScopeSubgroup), e.constU32(MemSemNone))
		}

	case gpuir.StRayQueryInit:
		rqPtr := e.curLocalVar[st.RQVar]
		accel := e.allocID()
		e.emitInst(&e.fnBody, OpLoad, e.accelType(), accel, e.bindVars[st.AccelID])
		flags := e.emitExpr(st.RQFlags)
		mask := e.emitExpr(st.RQMask)
		orig := e.emitExpr(st.RQOrig)
		tmin := e.emitExpr(st.RQTMin)
		dir := e.emitExpr(st.RQDir)
		tmax := e.emitExpr(st.RQTMax)
		e.emitInst(&e.fnBody, OpRayQueryInitializeKHR, rqPtr, accel, flags, mask, orig, tmin, dir, tmax)

	case gpuir.StRayQueryProceed:
		rqPtr := e.curLocalVar[st.RQVar]
		res := e.allocID()
		e.emitInst(&e.fnBody, OpRayQueryProceedKHR, e.localType(tt.Bool), res, rqPtr)
		e.emitInst(&e.fnBody, OpStore, e.curLocalVar[st.Dest], res)

	case gpuir.StRayQueryConfirm:
		e.emitInst(&e.fnBody, OpRayQueryConfirmIntersectionKHR, e.curLocalVar[st.RQVar])

	case gpuir.StRayQueryTerminate:
		e.emitInst(&e.fnBody, OpRayQueryTerminateKHR, e.curLocalVar[st.RQVar])

	case gpuir.StCall:
		callee := e.m.Funcs[st.Target]
		retTy := e.localType(callee.RetType)
		ops := []uint32{retTy, e.allocID(), e.funcIDs[st.Target]}
		for _, a := range st.Args {
			ops = append(ops, e.emitExpr(a))
		}
		resID := ops[1]
		e.emitInst(&e.fnBody, OpFunctionCall, ops...)
		if st.HasDest {
			e.emitInst(&e.fnBody, OpStore, e.curLocalVar[st.Dest], resID)
		}

	case gpuir.StStageOut:
		val := e.emitExpr(st.Value)
		e.emitInst(&e.fnBody, OpStore, e.outVars[st.Target], val)

	case gpuir.StIf:
		cond := e.emitExpr(st.Cond)
		mergeLbl := e.allocID()
		thenLbl := e.allocID()
		elseLbl := mergeLbl
		if len(st.Else) > 0 {
			elseLbl = e.allocID()
		}
		e.emitInst(&e.fnBody, OpSelectionMerge, mergeLbl, 0)
		e.emitInst(&e.fnBody, OpBranchConditional, cond, thenLbl, elseLbl)

		e.emitInst(&e.fnBody, OpLabel, thenLbl)
		e.terminated = false
		e.emitStmts(st.Then)
		if !e.terminated {
			e.emitInst(&e.fnBody, OpBranch, mergeLbl)
		}

		if len(st.Else) > 0 {
			e.emitInst(&e.fnBody, OpLabel, elseLbl)
			e.terminated = false
			e.emitStmts(st.Else)
			if !e.terminated {
				e.emitInst(&e.fnBody, OpBranch, mergeLbl)
			}
		}

		e.emitInst(&e.fnBody, OpLabel, mergeLbl)
		e.terminated = false

	case gpuir.StSwitch:
		// Never emit OpSwitch (NVIDIA miscompiles OpSwitch with returns inside loops).
		// Lower to a nested OpSelectionMerge / OpIEqual / OpBranchConditional cascade.
		cond := e.emitExpr(st.Cond)
		var dedup []gpuir.SwitchCase
		seenVal := map[uint32]bool{}
		for _, cs := range st.Cases {
			v := uint32(cs.Value)
			if seenVal[v] {
				continue
			}
			seenVal[v] = true
			dedup = append(dedup, cs)
		}
		e.emitSwitchCascade(cond, st.Cond.Type, dedup, st.Default)

	case gpuir.StLoop:
		headerLbl := e.allocID()
		bodyLbl := e.allocID()
		contLbl := e.allocID()
		mergeLbl := e.allocID()

		loopCtrl := uint32(0)
		if st.DontUnroll {
			loopCtrl = 2 // LoopControlDontUnrollMask
		}
		e.emitInst(&e.fnBody, OpBranch, headerLbl)
		e.emitInst(&e.fnBody, OpLabel, headerLbl)
		e.emitInst(&e.fnBody, OpLoopMerge, mergeLbl, contLbl, loopCtrl)
		e.emitInst(&e.fnBody, OpBranch, bodyLbl)

		e.emitInst(&e.fnBody, OpLabel, bodyLbl)
		e.terminated = false
		e.loopBreak = append(e.loopBreak, mergeLbl)
		e.loopCont = append(e.loopCont, contLbl)
		e.emitStmts(st.Body)
		e.loopBreak = e.loopBreak[:len(e.loopBreak)-1]
		e.loopCont = e.loopCont[:len(e.loopCont)-1]
		if !e.terminated {
			e.emitInst(&e.fnBody, OpBranch, contLbl)
		}

		e.emitInst(&e.fnBody, OpLabel, contLbl)
		e.emitInst(&e.fnBody, OpBranch, headerLbl)

		e.emitInst(&e.fnBody, OpLabel, mergeLbl)
		e.terminated = false

	case gpuir.StBreak:
		if len(e.loopBreak) > 0 {
			e.emitInst(&e.fnBody, OpBranch, e.loopBreak[len(e.loopBreak)-1])
			e.terminated = true
		}

	case gpuir.StContinue:
		if len(e.loopCont) > 0 {
			e.emitInst(&e.fnBody, OpBranch, e.loopCont[len(e.loopCont)-1])
			e.terminated = true
		}

	case gpuir.StReturn:
		if st.HasVal {
			v := e.emitExpr(st.Value)
			e.emitInst(&e.fnBody, OpReturnValue, v)
		} else {
			e.emitInst(&e.fnBody, OpReturn)
		}
		e.terminated = true

	case gpuir.StDiscard:
		e.emitInst(&e.fnBody, OpTerminateInvocation)
		e.terminated = true
	}
}

func (e *emitter) emitAtomicStmt(st *gpuir.Stmt) {
	tt := e.m.Types
	elemSpv := e.localType(st.ElemType)
	val := e.emitExpr(st.Value)
	var cmp uint32
	if st.Cmp != nil {
		cmp = e.emitExpr(st.Cmp)
	}
	var resVar uint32
	if st.HasDest {
		resVar = e.curLocalVar[st.Dest]
		e.emitInst(&e.fnBody, OpStore, resVar, e.constNull(elemSpv))
	}

	var scope uint32 = ScopeDevice
	if st.Space == gpuir.AtomicWorkgroup {
		scope = ScopeWorkgroup
	}
	emitAtomicOnPtr := func(ptr uint32) {
		res := e.allocID()
		scID := e.constU32(scope)
		semID := e.constU32(MemSemNone)
		isSigned := tt.IsSignedInt(st.ElemType)
		switch st.AtomicOp {
		case gpuir.AtomicAdd:
			e.emitInst(&e.fnBody, OpAtomicIAdd, elemSpv, res, ptr, scID, semID, val)
		case gpuir.AtomicSub:
			e.emitInst(&e.fnBody, OpAtomicISub, elemSpv, res, ptr, scID, semID, val)
		case gpuir.AtomicMin:
			op := OpAtomicUMin
			if isSigned {
				op = OpAtomicSMin
			}
			e.emitInst(&e.fnBody, op, elemSpv, res, ptr, scID, semID, val)
		case gpuir.AtomicMax:
			op := OpAtomicUMax
			if isSigned {
				op = OpAtomicSMax
			}
			e.emitInst(&e.fnBody, op, elemSpv, res, ptr, scID, semID, val)
		case gpuir.AtomicAnd:
			e.emitInst(&e.fnBody, OpAtomicAnd, elemSpv, res, ptr, scID, semID, val)
		case gpuir.AtomicOr:
			e.emitInst(&e.fnBody, OpAtomicOr, elemSpv, res, ptr, scID, semID, val)
		case gpuir.AtomicXor:
			e.emitInst(&e.fnBody, OpAtomicXor, elemSpv, res, ptr, scID, semID, val)
		case gpuir.AtomicExchange:
			e.emitInst(&e.fnBody, OpAtomicExchange, elemSpv, res, ptr, scID, semID, val)
		case gpuir.AtomicCompareExchange:
			e.emitInst(&e.fnBody, OpAtomicCompareExch, elemSpv, res, ptr, scID, semID, semID, val, cmp)
		}
		if st.HasDest {
			e.emitInst(&e.fnBody, OpStore, resVar, res)
		}
	}

	if st.Space == gpuir.AtomicStorage {
		idx := e.emitExpr(st.Index)
		bufVar := e.bindVars[st.Target]
		lenID := e.emitArrayLength(bufVar)
		cond := e.allocID()
		e.emitInst(&e.fnBody, OpULessThan, e.localType(tt.Bool), cond, idx, lenID)
		thenLbl, mergeLbl := e.allocID(), e.allocID()
		e.emitInst(&e.fnBody, OpSelectionMerge, mergeLbl, 0)
		e.emitInst(&e.fnBody, OpBranchConditional, cond, thenLbl, mergeLbl)
		e.emitInst(&e.fnBody, OpLabel, thenLbl)
		ptr := e.allocID()
		e.emitInst(&e.fnBody, OpAccessChain, e.ptrType(SCStorageBuffer, elemSpv), ptr, bufVar, e.constU32(0), idx)
		emitAtomicOnPtr(ptr)
		e.emitInst(&e.fnBody, OpBranch, mergeLbl)
		e.emitInst(&e.fnBody, OpLabel, mergeLbl)
		return
	}

	// Workgroup atomic (scalar, 1D, or 2D bounds-checked array element).
	wgVar := e.wgVars[st.Target]
	if st.Index == nil {
		emitAtomicOnPtr(wgVar)
		return
	}
	if st.Index2 != nil {
		iID := e.emitExpr(st.Index)
		jID := e.emitExpr(st.Index2)
		outerT := tt.Get(e.m.Workgroups[st.Target].Type)
		innerT := tt.Get(outerT.Elem)
		c1, c2, cond := e.allocID(), e.allocID(), e.allocID()
		e.emitInst(&e.fnBody, OpULessThan, e.localType(tt.Bool), c1, iID, e.constU32(outerT.Len))
		e.emitInst(&e.fnBody, OpULessThan, e.localType(tt.Bool), c2, jID, e.constU32(innerT.Len))
		e.emitInst(&e.fnBody, OpLogicalAnd, e.localType(tt.Bool), cond, c1, c2)
		thenLbl, mergeLbl := e.allocID(), e.allocID()
		e.emitInst(&e.fnBody, OpSelectionMerge, mergeLbl, 0)
		e.emitInst(&e.fnBody, OpBranchConditional, cond, thenLbl, mergeLbl)
		e.emitInst(&e.fnBody, OpLabel, thenLbl)
		ptr := e.allocID()
		e.emitInst(&e.fnBody, OpAccessChain, e.ptrType(SCWorkgroup, elemSpv), ptr, wgVar, iID, jID)
		emitAtomicOnPtr(ptr)
		e.emitInst(&e.fnBody, OpBranch, mergeLbl)
		e.emitInst(&e.fnBody, OpLabel, mergeLbl)
		return
	}
	idx := e.emitExpr(st.Index)
	arrT := tt.Get(e.m.Workgroups[st.Target].Type)
	cond := e.allocID()
	e.emitInst(&e.fnBody, OpULessThan, e.localType(tt.Bool), cond, idx, e.constU32(arrT.Len))
	thenLbl, mergeLbl := e.allocID(), e.allocID()
	e.emitInst(&e.fnBody, OpSelectionMerge, mergeLbl, 0)
	e.emitInst(&e.fnBody, OpBranchConditional, cond, thenLbl, mergeLbl)
	e.emitInst(&e.fnBody, OpLabel, thenLbl)
	ptr := e.allocID()
	e.emitInst(&e.fnBody, OpAccessChain, e.ptrType(SCWorkgroup, elemSpv), ptr, wgVar, idx)
	emitAtomicOnPtr(ptr)
	e.emitInst(&e.fnBody, OpBranch, mergeLbl)
	e.emitInst(&e.fnBody, OpLabel, mergeLbl)
}

func (e *emitter) emitSwitchCascade(cond uint32, condTy gpuir.TypeID, cases []gpuir.SwitchCase, def []gpuir.Stmt) {
	if len(cases) == 0 {
		e.emitStmts(def)
		return
	}
	tt := e.m.Types
	cs := cases[0]
	var lit uint32
	switch tt.Get(condTy).Kind {
	case gpuir.TyI32:
		lit = e.constI32(int32(cs.Value))
	case gpuir.TyBool:
		lit = e.constBool(cs.Value != 0)
	default:
		lit = e.constU32(uint32(cs.Value))
	}
	cmp := e.allocID()
	if tt.Get(condTy).Kind == gpuir.TyBool {
		e.emitInst(&e.fnBody, OpLogicalEqual, e.localType(tt.Bool), cmp, cond, lit)
	} else {
		e.emitInst(&e.fnBody, OpIEqual, e.localType(tt.Bool), cmp, cond, lit)
	}
	hasRest := len(cases) > 1 || len(def) > 0
	mergeLbl := e.allocID()
	thenLbl := e.allocID()
	elseLbl := mergeLbl
	if hasRest {
		elseLbl = e.allocID()
	}
	e.emitInst(&e.fnBody, OpSelectionMerge, mergeLbl, 0)
	e.emitInst(&e.fnBody, OpBranchConditional, cmp, thenLbl, elseLbl)

	e.emitInst(&e.fnBody, OpLabel, thenLbl)
	e.terminated = false
	e.emitStmts(cs.Body)
	if !e.terminated {
		e.emitInst(&e.fnBody, OpBranch, mergeLbl)
	}

	if hasRest {
		e.emitInst(&e.fnBody, OpLabel, elseLbl)
		e.terminated = false
		e.emitSwitchCascade(cond, condTy, cases[1:], def)
		if !e.terminated {
			e.emitInst(&e.fnBody, OpBranch, mergeLbl)
		}
	}

	e.emitInst(&e.fnBody, OpLabel, mergeLbl)
	e.terminated = false
}

func (e *emitter) emitLValuePtr(lv gpuir.LValue) uint32 {
	sc := SCFunction
	var base uint32
	var curT gpuir.TypeID
	if lv.IsPrivate {
		sc = SCPrivate
		base = e.privVars[lv.PrivateID]
		curT = e.m.Privates[lv.PrivateID].Type
	} else {
		base = e.curLocalVar[lv.Local]
		curT = e.curFn.Locals[lv.Local].Type
	}
	if len(lv.Steps) == 0 {
		return base
	}
	idxIDs := make([]uint32, len(lv.Steps))
	for i, s := range lv.Steps {
		ct := e.m.Types.Get(curT)
		if s.IsIndex {
			idxIDs[i] = e.emitExpr(s.Index)
			curT = ct.Elem
		} else {
			idxIDs[i] = e.constU32(s.Field)
			if ct.Kind == gpuir.TyStruct {
				curT = ct.Fields[s.Field].Type
			} else {
				curT = ct.Elem
			}
		}
	}
	ptr := e.allocID()
	ops := append([]uint32{e.ptrType(sc, e.localType(curT)), ptr, base}, idxIDs...)
	e.emitInst(&e.fnBody, OpAccessChain, ops...)
	return ptr
}

func (e *emitter) emitArrayLength(bufVar uint32) uint32 {
	res := e.allocID()
	e.emitInst(&e.fnBody, OpArrayLength, e.localType(e.m.Types.U32), res, bufVar, 0)
	return res
}

// --- Expression Emission ---

func (e *emitter) emitExpr(ex *gpuir.Expr) uint32 {
	tt := e.m.Types
	spvT := e.localType(ex.Type)

	switch ex.Kind {
	case gpuir.ExZero:
		return e.constNull(spvT)

	case gpuir.ExConst:
		switch tt.Get(ex.Type).Kind {
		case gpuir.TyBool:
			return e.constBool(ex.Bits != 0)
		case gpuir.TyI32:
			return e.constI32(int32(ex.Bits))
		case gpuir.TyU32:
			return e.constU32(uint32(ex.Bits))
		case gpuir.TyF32:
			return e.constF32(uint32(ex.Bits))
		case gpuir.TyF16:
			return e.constF16(uint16(ex.Bits))
		}
		return e.constNull(spvT)

	case gpuir.ExLocal:
		id := e.allocID()
		e.emitInst(&e.fnBody, OpLoad, spvT, id, e.curLocalVar[ex.Local])
		return id

	case gpuir.ExPrivate:
		return e.emitPrivateLoad(ex.Target, spvT)

	case gpuir.ExStageIn:
		io := e.m.Inputs[ex.Target]
		raw := e.allocID()
		e.emitInst(&e.fnBody, OpLoad, spvT, raw, e.inVars[ex.Target])
		switch io.Builtin {
		case gpuir.BuiltinVertexId:
			base := e.allocID()
			e.emitInst(&e.fnBody, OpLoad, spvT, base, e.baseVertexVar)
			res := e.allocID()
			e.emitInst(&e.fnBody, OpISub, spvT, res, raw, base)
			return res
		case gpuir.BuiltinInstanceId:
			base := e.allocID()
			e.emitInst(&e.fnBody, OpLoad, spvT, base, e.baseInstanceVar)
			res := e.allocID()
			e.emitInst(&e.fnBody, OpISub, spvT, res, raw, base)
			return res
		case gpuir.BuiltinFragCoord:
			// Reciprocate w (Vulkan 1/w -> D3D12 clip w) for cross-backend parity.
			f32Ty := e.localType(tt.F32)
			x, y, z, rw := e.allocID(), e.allocID(), e.allocID(), e.allocID()
			e.emitInst(&e.fnBody, OpCompositeExtract, f32Ty, x, raw, 0)
			e.emitInst(&e.fnBody, OpCompositeExtract, f32Ty, y, raw, 1)
			e.emitInst(&e.fnBody, OpCompositeExtract, f32Ty, z, raw, 2)
			e.emitInst(&e.fnBody, OpCompositeExtract, f32Ty, rw, raw, 3)
			w := e.allocID()
			e.emitInst(&e.fnBody, OpFDiv, f32Ty, w, e.constF32(0x3f800000), rw)
			res := e.allocID()
			e.emitInst(&e.fnBody, OpCompositeConstruct, spvT, res, x, y, z, w)
			return res
		}
		return raw

	case gpuir.ExUniformLoad:
		b := e.m.Bindings[ex.Target]
		blkTy := e.bindBufTy[ex.Target]
		if tt.Get(b.ElemType).Kind == gpuir.TyStruct {
			raw := e.allocID()
			e.emitInst(&e.fnBody, OpLoad, blkTy, raw, e.bindVars[ex.Target])
			res := e.allocID()
			e.emitInst(&e.fnBody, OpCopyLogical, spvT, res, raw)
			return res
		}
		bufElemTy := e.bufType(b.ElemType)
		ptr := e.allocID()
		e.emitInst(&e.fnBody, OpAccessChain, e.ptrType(SCUniform, bufElemTy), ptr, e.bindVars[ex.Target], e.constU32(0))
		raw := e.allocID()
		e.emitInst(&e.fnBody, OpLoad, bufElemTy, raw, ptr)
		if bufElemTy == spvT {
			return raw
		}
		res := e.allocID()
		e.emitInst(&e.fnBody, OpCopyLogical, spvT, res, raw)
		return res

	case gpuir.ExImmediateLoad:
		leafCursor := 0
		return e.reconstructPushValue(ex.Type, &leafCursor)

	case gpuir.ExStorageLen:
		return e.emitArrayLength(e.bindVars[ex.Target])

	case gpuir.ExStorageLoad:
		idx := e.emitExpr(ex.A)
		bufVar := e.bindVars[ex.Target]
		lenID := e.emitArrayLength(bufVar)
		cond := e.allocID()
		e.emitInst(&e.fnBody, OpULessThan, e.localType(tt.Bool), cond, idx, lenID)
		tmpVar := e.allocFnVar(spvT)
		e.emitInst(&e.fnBody, OpStore, tmpVar, e.constNull(spvT))
		thenLbl, mergeLbl := e.allocID(), e.allocID()
		e.emitInst(&e.fnBody, OpSelectionMerge, mergeLbl, 0)
		e.emitInst(&e.fnBody, OpBranchConditional, cond, thenLbl, mergeLbl)
		e.emitInst(&e.fnBody, OpLabel, thenLbl)
		bufElemTy := e.bindElemBufTy[ex.Target]
		ptr := e.allocID()
		e.emitInst(&e.fnBody, OpAccessChain, e.ptrType(SCStorageBuffer, bufElemTy), ptr, bufVar, e.constU32(0), idx)
		raw := e.allocID()
		e.emitInst(&e.fnBody, OpLoad, bufElemTy, raw, ptr)
		val := raw
		if bufElemTy != spvT {
			val = e.allocID()
			e.emitInst(&e.fnBody, OpCopyLogical, spvT, val, raw)
		}
		e.emitInst(&e.fnBody, OpStore, tmpVar, val)
		e.emitInst(&e.fnBody, OpBranch, mergeLbl)
		e.emitInst(&e.fnBody, OpLabel, mergeLbl)
		res := e.allocID()
		e.emitInst(&e.fnBody, OpLoad, spvT, res, tmpVar)
		return res

	case gpuir.ExWorkgroupLoad:
		wgVar := e.wgVars[ex.Target]
		if ex.A == nil {
			res := e.allocID()
			e.emitInst(&e.fnBody, OpLoad, spvT, res, wgVar)
			return res
		}
		if ex.B != nil {
			iID := e.emitExpr(ex.A)
			jID := e.emitExpr(ex.B)
			outerT := tt.Get(e.m.Workgroups[ex.Target].Type)
			innerT := tt.Get(outerT.Elem)
			c1, c2, cond := e.allocID(), e.allocID(), e.allocID()
			e.emitInst(&e.fnBody, OpULessThan, e.localType(tt.Bool), c1, iID, e.constU32(outerT.Len))
			e.emitInst(&e.fnBody, OpULessThan, e.localType(tt.Bool), c2, jID, e.constU32(innerT.Len))
			e.emitInst(&e.fnBody, OpLogicalAnd, e.localType(tt.Bool), cond, c1, c2)
			tmpVar := e.allocFnVar(spvT)
			e.emitInst(&e.fnBody, OpStore, tmpVar, e.constNull(spvT))
			thenLbl, mergeLbl := e.allocID(), e.allocID()
			e.emitInst(&e.fnBody, OpSelectionMerge, mergeLbl, 0)
			e.emitInst(&e.fnBody, OpBranchConditional, cond, thenLbl, mergeLbl)
			e.emitInst(&e.fnBody, OpLabel, thenLbl)
			ptr := e.allocID()
			e.emitInst(&e.fnBody, OpAccessChain, e.ptrType(SCWorkgroup, spvT), ptr, wgVar, iID, jID)
			val := e.allocID()
			e.emitInst(&e.fnBody, OpLoad, spvT, val, ptr)
			e.emitInst(&e.fnBody, OpStore, tmpVar, val)
			e.emitInst(&e.fnBody, OpBranch, mergeLbl)
			e.emitInst(&e.fnBody, OpLabel, mergeLbl)
			res := e.allocID()
			e.emitInst(&e.fnBody, OpLoad, spvT, res, tmpVar)
			return res
		}
		idx := e.emitExpr(ex.A)
		arrT := tt.Get(e.m.Workgroups[ex.Target].Type)
		cond := e.allocID()
		e.emitInst(&e.fnBody, OpULessThan, e.localType(tt.Bool), cond, idx, e.constU32(arrT.Len))
		tmpVar := e.allocFnVar(spvT)
		e.emitInst(&e.fnBody, OpStore, tmpVar, e.constNull(spvT))
		thenLbl, mergeLbl := e.allocID(), e.allocID()
		e.emitInst(&e.fnBody, OpSelectionMerge, mergeLbl, 0)
		e.emitInst(&e.fnBody, OpBranchConditional, cond, thenLbl, mergeLbl)
		e.emitInst(&e.fnBody, OpLabel, thenLbl)
		ptr := e.allocID()
		e.emitInst(&e.fnBody, OpAccessChain, e.ptrType(SCWorkgroup, spvT), ptr, wgVar, idx)
		val := e.allocID()
		e.emitInst(&e.fnBody, OpLoad, spvT, val, ptr)
		e.emitInst(&e.fnBody, OpStore, tmpVar, val)
		e.emitInst(&e.fnBody, OpBranch, mergeLbl)
		e.emitInst(&e.fnBody, OpLabel, mergeLbl)
		res := e.allocID()
		e.emitInst(&e.fnBody, OpLoad, spvT, res, tmpVar)
		return res

	case gpuir.ExField:
		if id, ok := e.tryEmitDirectUniformOrImm(ex, spvT); ok {
			return id
		}
		if id, ok := e.tryEmitDirectPrivate(ex, spvT); ok {
			return id
		}
		a := e.emitExpr(ex.A)
		res := e.allocID()
		e.emitInst(&e.fnBody, OpCompositeExtract, spvT, res, a, ex.Field)
		return res

	case gpuir.ExIndex:
		if id, ok := e.tryEmitDirectUniformOrImm(ex, spvT); ok {
			return id
		}
		if id, ok := e.tryEmitDirectPrivate(ex, spvT); ok {
			return id
		}
		a := e.emitExpr(ex.A)
		idx := e.emitExpr(ex.B)
		if tt.Get(ex.A.Type).Kind == gpuir.TyVec {
			res := e.allocID()
			e.emitInst(&e.fnBody, OpVectorExtractDynamic, spvT, res, a, idx)
			return res
		}
		// Local array: store into temp Function var and AccessChain by dynamic index.
		tmp := e.allocFnVar(e.localType(ex.A.Type))
		e.emitInst(&e.fnBody, OpStore, tmp, a)
		ptr := e.allocID()
		e.emitInst(&e.fnBody, OpAccessChain, e.ptrType(SCFunction, spvT), ptr, tmp, idx)
		res := e.allocID()
		e.emitInst(&e.fnBody, OpLoad, spvT, res, ptr)
		return res

	case gpuir.ExConstruct:
		ops := []uint32{spvT, e.allocID()}
		for _, a := range ex.Args {
			ops = append(ops, e.emitExpr(a))
		}
		e.emitInst(&e.fnBody, OpCompositeConstruct, ops...)
		return ops[1]

	case gpuir.ExSwizzle:
		a := e.emitExpr(ex.A)
		res := e.allocID()
		ops := append([]uint32{spvT, res, a, a}, ex.Swizzle...)
		e.emitInst(&e.fnBody, OpVectorShuffle, ops...)
		return res

	case gpuir.ExUnary:
		a := e.emitExpr(ex.A)
		res := e.allocID()
		switch ex.UnOp {
		case gpuir.UnNeg:
			if tt.IsFloat(ex.Type) {
				e.emitInst(&e.fnBody, OpFNegate, spvT, res, a)
			} else {
				e.emitInst(&e.fnBody, OpSNegate, spvT, res, a)
			}
		case gpuir.UnNot:
			e.emitInst(&e.fnBody, OpLogicalNot, spvT, res, a)
		case gpuir.UnBitNot:
			e.emitInst(&e.fnBody, OpNot, spvT, res, a)
		}
		return res

	case gpuir.ExBinary:
		return e.emitBinary(ex, spvT)

	case gpuir.ExCast:
		return e.emitCast(ex, spvT)

	case gpuir.ExSelect:
		c := e.emitExpr(ex.A)
		a := e.emitExpr(ex.B)
		b := e.emitExpr(ex.C)
		res := e.allocID()
		e.emitInst(&e.fnBody, OpSelect, spvT, res, c, a, b)
		return res

	case gpuir.ExMath:
		return e.emitMath(ex, spvT)

	case gpuir.ExTexOp:
		return e.emitTexOp(ex, spvT)

	case gpuir.ExWaveOp:
		return e.emitWaveOp(ex, spvT)

	case gpuir.ExRayQueryGet:
		return e.emitRayQueryGet(ex, spvT)
	}
	return e.constNull(spvT)
}

func (e *emitter) tryEmitDirectUniformOrImm(ex *gpuir.Expr, spvT uint32) (uint32, bool) {
	var chain []*gpuir.Expr
	cur := ex
	for cur != nil && (cur.Kind == gpuir.ExField || cur.Kind == gpuir.ExIndex) {
		chain = append(chain, cur)
		cur = cur.A
	}
	if cur == nil {
		return 0, false
	}
	// Reverse chain to root -> leaf order.
	for i, j := 0, len(chain)-1; i < j; i, j = i+1, j-1 {
		chain[i], chain[j] = chain[j], chain[i]
	}
	tt := e.m.Types

	switch cur.Kind {
	case gpuir.ExUniformLoad:
		bid := cur.Target
		b := e.m.Bindings[bid]
		var idxIDs []uint32
		if tt.Get(b.ElemType).Kind != gpuir.TyStruct {
			idxIDs = append(idxIDs, e.constU32(0))
		}
		for _, step := range chain {
			if step.Kind == gpuir.ExField {
				idxIDs = append(idxIDs, e.constU32(step.Field))
			} else {
				idxIDs = append(idxIDs, e.emitExpr(step.B))
			}
		}
		leafBufTy := e.bufType(ex.Type)
		ptr := e.allocID()
		ops := append([]uint32{e.ptrType(SCUniform, leafBufTy), ptr, e.bindVars[bid]}, idxIDs...)
		e.emitInst(&e.fnBody, OpAccessChain, ops...)
		raw := e.allocID()
		e.emitInst(&e.fnBody, OpLoad, leafBufTy, raw, ptr)
		if leafBufTy == spvT {
			return raw, true
		}
		res := e.allocID()
		e.emitInst(&e.fnBody, OpCopyLogical, spvT, res, raw)
		return res, true

	case gpuir.ExImmediateLoad:
		if e.m.Immediate == nil {
			return 0, false
		}
		// Walk constant struct/array field steps to locate the exact push leaf slice.
		cursor := 0
		curT := e.m.Immediate.Type
		for si, step := range chain {
			if step.Kind != gpuir.ExField {
				return 0, false
			}
			t := tt.Get(curT)
			switch t.Kind {
			case gpuir.TyStruct:
				for fi := uint32(0); fi < step.Field; fi++ {
					cursor += e.pushLeafCount(t.Fields[fi].Type)
				}
				curT = t.Fields[step.Field].Type
			case gpuir.TyArray:
				cursor += int(step.Field) * e.pushLeafCount(t.Elem)
				curT = t.Elem
			case gpuir.TyVec:
				// Final vector component extract after loading the single vector leaf.
				vecVal := e.reconstructPushValue(curT, &cursor)
				for _, rem := range chain[si:] {
					if rem.Kind != gpuir.ExField {
						return 0, false
					}
					next := e.allocID()
					e.emitInst(&e.fnBody, OpCompositeExtract, e.localType(rem.Type), next, vecVal, rem.Field)
					vecVal = next
				}
				return vecVal, true
			default:
				return 0, false
			}
		}
		return e.reconstructPushValue(curT, &cursor), true
	}
	return 0, false
}

func (e *emitter) pushLeafCount(tid gpuir.TypeID) int {
	t := e.m.Types.Get(tid)
	switch t.Kind {
	case gpuir.TyStruct:
		n := 0
		for _, f := range t.Fields {
			n += e.pushLeafCount(f.Type)
		}
		return n
	case gpuir.TyArray:
		return int(t.Len) * e.pushLeafCount(t.Elem)
	default:
		return 1
	}
}

func (e *emitter) reconstructPushValue(tid gpuir.TypeID, cursor *int) uint32 {
	t := e.m.Types.Get(tid)
	spvT := e.localType(tid)
	switch t.Kind {
	case gpuir.TyStruct:
		ops := []uint32{spvT, e.allocID()}
		for _, f := range t.Fields {
			ops = append(ops, e.reconstructPushValue(f.Type, cursor))
		}
		e.emitInst(&e.fnBody, OpCompositeConstruct, ops...)
		return ops[1]
	case gpuir.TyArray:
		ops := []uint32{spvT, e.allocID()}
		for i := uint32(0); i < t.Len; i++ {
			ops = append(ops, e.reconstructPushValue(t.Elem, cursor))
		}
		e.emitInst(&e.fnBody, OpCompositeConstruct, ops...)
		return ops[1]
	default:
		leaf := e.immLeaves[*cursor]
		*cursor++
		ptr := e.allocID()
		e.emitInst(&e.fnBody, OpAccessChain, e.ptrType(SCPushConstant, leaf.spvType), ptr, e.immVar, e.constU32(leaf.memberIdx))
		val := e.allocID()
		e.emitInst(&e.fnBody, OpLoad, leaf.spvType, val, ptr)
		return val
	}
}

func (e *emitter) emitBinary(ex *gpuir.Expr, spvT uint32) uint32 {
	tt := e.m.Types
	a := e.emitExpr(ex.A)
	b := e.emitExpr(ex.B)
	res := e.allocID()
	isF := tt.IsFloat(ex.A.Type)
	isS := tt.IsSignedInt(ex.A.Type)
	isB := tt.IsBool(ex.A.Type)

	var op uint16
	switch ex.BinOp {
	case gpuir.BinAdd:
		if isF {
			op = OpFAdd
		} else {
			op = OpIAdd
		}
	case gpuir.BinSub:
		if isF {
			op = OpFSub
		} else {
			op = OpISub
		}
	case gpuir.BinMul:
		if isF {
			op = OpFMul
		} else {
			op = OpIMul
		}
	case gpuir.BinDiv:
		if isF {
			op = OpFDiv
		} else if isS {
			op = OpSDiv
		} else {
			op = OpUDiv
		}
	case gpuir.BinRem:
		if isF {
			op = OpFRem
		} else if isS {
			op = OpSRem
		} else {
			op = OpUMod
		}
	case gpuir.BinBitAnd:
		op = OpBitwiseAnd
	case gpuir.BinBitOr:
		op = OpBitwiseOr
	case gpuir.BinBitXor:
		op = OpBitwiseXor
	case gpuir.BinShl:
		op = OpShiftLeftLogical
	case gpuir.BinShr:
		if isS {
			op = OpShiftRightArith
		} else {
			op = OpShiftRightLogical
		}
	case gpuir.BinLogAnd:
		op = OpLogicalAnd
	case gpuir.BinLogOr:
		op = OpLogicalOr
	case gpuir.BinEq:
		if isF {
			op = OpFOrdEqual
		} else if isB {
			op = OpLogicalEqual
		} else {
			op = OpIEqual
		}
	case gpuir.BinNe:
		if isF {
			op = OpFUnordNotEqual
		} else if isB {
			op = OpLogicalNotEqual
		} else {
			op = OpINotEqual
		}
	case gpuir.BinLt:
		if isF {
			op = OpFOrdLessThan
		} else if isS {
			op = OpSLessThan
		} else {
			op = OpULessThan
		}
	case gpuir.BinLe:
		if isF {
			op = OpFOrdLessThanEqual
		} else if isS {
			op = OpSLessThanEqual
		} else {
			op = OpULessThanEqual
		}
	case gpuir.BinGt:
		if isF {
			op = OpFOrdGreaterThan
		} else if isS {
			op = OpSGreaterThan
		} else {
			op = OpUGreaterThan
		}
	case gpuir.BinGe:
		if isF {
			op = OpFOrdGreaterThanEq
		} else if isS {
			op = OpSGreaterThanEqual
		} else {
			op = OpUGreaterThanEqual
		}
	}
	e.emitInst(&e.fnBody, op, spvT, res, a, b)
	if ex.Precise {
		e.decorate(res, DecNoContraction)
	}
	return res
}

func (e *emitter) emitCast(ex *gpuir.Expr, spvT uint32) uint32 {
	a := e.emitExpr(ex.A)
	res := e.allocID()
	switch ex.CastOp {
	case gpuir.CastF32ToI32:
		e.emitInst(&e.fnBody, OpConvertFToS, spvT, res, a)
	case gpuir.CastF32ToU32:
		e.emitInst(&e.fnBody, OpConvertFToU, spvT, res, a)
	case gpuir.CastI32ToF32:
		e.emitInst(&e.fnBody, OpConvertSToF, spvT, res, a)
	case gpuir.CastU32ToF32:
		e.emitInst(&e.fnBody, OpConvertUToF, spvT, res, a)
	case gpuir.CastI32ToU32, gpuir.CastU32ToI32,
		gpuir.BitcastF32ToU32, gpuir.BitcastU32ToF32,
		gpuir.BitcastI32ToU32, gpuir.BitcastU32ToI32:
		e.emitInst(&e.fnBody, OpBitcast, spvT, res, a)
	case gpuir.CastF32ToF16, gpuir.CastF16ToF32:
		e.emitInst(&e.fnBody, OpFConvert, spvT, res, a)
	case gpuir.BitcastF16ToU16:
		// Pack single f16 via FConvert -> f32 -> PackHalf2x16(vec2(f, 0)) & 0xFFFF.
		f32Ty := e.localType(e.m.Types.F32)
		v2Ty := e.localType(e.m.Types.Vec(e.m.Types.F32, 2))
		f := e.allocID()
		e.emitInst(&e.fnBody, OpFConvert, f32Ty, f, a)
		v2 := e.allocID()
		e.emitInst(&e.fnBody, OpCompositeConstruct, v2Ty, v2, f, e.constF32(0))
		pk := e.allocID()
		e.emitInst(&e.fnBody, OpExtInst, spvT, pk, e.glslID, GLSLPackHalf2x16, v2)
		e.emitInst(&e.fnBody, OpBitwiseAnd, spvT, res, pk, e.constU32(0xFFFF))
	case gpuir.BitcastU16ToF16:
		// Unpack low 16 bits via UnpackHalf2x16 -> x -> FConvert to f16.
		v2Ty := e.localType(e.m.Types.Vec(e.m.Types.F32, 2))
		f32Ty := e.localType(e.m.Types.F32)
		up := e.allocID()
		e.emitInst(&e.fnBody, OpExtInst, v2Ty, up, e.glslID, GLSLUnpackHalf2x16, a)
		fx := e.allocID()
		e.emitInst(&e.fnBody, OpCompositeExtract, f32Ty, fx, up, 0)
		e.emitInst(&e.fnBody, OpFConvert, spvT, res, fx)
	case gpuir.MaskU8:
		e.emitInst(&e.fnBody, OpBitwiseAnd, spvT, res, a, e.constU32(0xFF))
	case gpuir.MaskU16:
		e.emitInst(&e.fnBody, OpBitwiseAnd, spvT, res, a, e.constU32(0xFFFF))
	case gpuir.SextI8:
		sh := e.allocID()
		e.emitInst(&e.fnBody, OpShiftLeftLogical, spvT, sh, a, e.constU32(24))
		e.emitInst(&e.fnBody, OpShiftRightArith, spvT, res, sh, e.constU32(24))
	case gpuir.SextI16:
		sh := e.allocID()
		e.emitInst(&e.fnBody, OpShiftLeftLogical, spvT, sh, a, e.constU32(16))
		e.emitInst(&e.fnBody, OpShiftRightArith, spvT, res, sh, e.constU32(16))
	default:
		return a
	}
	return res
}
