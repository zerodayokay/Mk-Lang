// Why: SPIR-V 1.6 StorageClass.Private globals (`gpu var`) require module-scope
// OpVariable declarations with constant initializers, entry-point interface
// registration, and direct OpAccessChain loads/stores kept separate from
// expr.go to stay well under the 1,200-line file limit.
//
// What: emitter.addPrivateVar, emitter.emitConstExpr, emitter.emitPrivateLoad,
// and emitter.tryEmitDirectPrivate.
//
// How: folds all-zero composite initializers to OpConstantNull, emits
// OpConstantComposite for non-zero arrays/structs/vectors, appends every
// Private variable to e.ifaceVars for OpEntryPoint, and lowers chained
// ExField/ExIndex reads rooted at ExPrivate to direct OpAccessChain + OpLoad.

package spirv

import (
	"fmt"

	"mk/internal/gpuir"
)

// addPrivateVar declares a StorageClass.Private global with a constant
// initializer and appends it to e.ifaceVars for OpEntryPoint (SPIR-V 1.4+).
func (e *emitter) addPrivateVar(pointee, initID uint32) uint32 {
	pty := e.ptrType(SCPrivate, pointee)
	vid := e.allocID()
	e.emitInst(&e.globals, OpVariable, pty, vid, SCPrivate, initID)
	e.ifaceVars = append(e.ifaceVars, vid)
	return vid
}

// isZeroConstExpr reports whether ex is a compile-time all-zero constant.
func isZeroConstExpr(ex *gpuir.Expr) bool {
	if ex == nil || ex.Kind == gpuir.ExZero {
		return true
	}
	switch ex.Kind {
	case gpuir.ExConst:
		return ex.Bits == 0
	case gpuir.ExConstruct:
		for _, a := range ex.Args {
			if !isZeroConstExpr(a) {
				return false
			}
		}
		return true
	case gpuir.ExCast:
		if ex.CastOp == gpuir.BitcastU16ToF16 {
			return isZeroConstExpr(ex.A)
		}
	}
	return false
}

// emitConstExpr lowers a GPUIR constant initializer expression into a
// Section-4 SPIR-V constant ID (OpConstant* / OpConstantComposite / OpConstantNull).
func (e *emitter) emitConstExpr(ex *gpuir.Expr, tid gpuir.TypeID) uint32 {
	spvT := e.localType(tid)
	if isZeroConstExpr(ex) {
		return e.constNull(spvT)
	}
	tt := e.m.Types
	t := tt.Get(tid)
	switch ex.Kind {
	case gpuir.ExConst:
		switch t.Kind {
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
	case gpuir.ExCast:
		if ex.CastOp == gpuir.BitcastU16ToF16 && ex.A != nil && ex.A.Kind == gpuir.ExConst {
			return e.constF16(uint16(ex.A.Bits))
		}
	case gpuir.ExConstruct:
		if len(ex.Args) > 65532 {
			e.err(fmt.Sprintf("non-zero composite initializer for `gpu var` has %d elements, exceeding SPIR-V OpConstantComposite limit (65532); use an all-zero initializer and initialize in shader code", len(ex.Args)))
			return e.constNull(spvT)
		}
		elems := make([]uint32, len(ex.Args))
		for i, a := range ex.Args {
			var childT gpuir.TypeID
			switch t.Kind {
			case gpuir.TyVec, gpuir.TyArray:
				childT = t.Elem
			case gpuir.TyStruct:
				if i < len(t.Fields) {
					childT = t.Fields[i].Type
				}
			default:
				childT = a.Type
			}
			elems[i] = e.emitConstExpr(a, childT)
		}
		id := e.allocID()
		ops := append([]uint32{spvT, id}, elems...)
		e.emitInst(&e.typesConsts, OpConstantComposite, ops...)
		return id
	}
	return e.constNull(spvT)
}

func (e *emitter) emitPrivateLoad(pid uint32, spvT uint32) uint32 {
	id := e.allocID()
	e.emitInst(&e.fnBody, OpLoad, spvT, id, e.privVars[pid])
	return id
}

// tryEmitDirectPrivate lowers an ExField/ExIndex chain rooted at ExPrivate
// directly to a single OpAccessChain + OpLoad in StorageClass.Private, avoiding
// whole-array or whole-struct copies on dynamic indexing.
func (e *emitter) tryEmitDirectPrivate(ex *gpuir.Expr, spvT uint32) (uint32, bool) {
	type step struct {
		isIdx bool
		field uint32
		idx   *gpuir.Expr
	}
	var rev []step
	cur := ex
	for cur != nil {
		switch cur.Kind {
		case gpuir.ExField:
			rev = append(rev, step{field: cur.Field})
			cur = cur.A
		case gpuir.ExIndex:
			rev = append(rev, step{isIdx: true, idx: cur.B})
			cur = cur.A
		default:
			goto checkRoot
		}
	}
checkRoot:
	if cur == nil || cur.Kind != gpuir.ExPrivate {
		return 0, false
	}
	idxIDs := make([]uint32, len(rev))
	for i := range rev {
		s := rev[len(rev)-1-i]
		if s.isIdx {
			idxIDs[i] = e.emitExpr(s.idx)
		} else {
			idxIDs[i] = e.constU32(s.field)
		}
	}
	ptr := e.allocID()
	ops := append([]uint32{e.ptrType(SCPrivate, spvT), ptr, e.privVars[cur.Target]}, idxIDs...)
	e.emitInst(&e.fnBody, OpAccessChain, ops...)
	res := e.allocID()
	e.emitInst(&e.fnBody, OpLoad, spvT, res, ptr)
	return res, true
}
