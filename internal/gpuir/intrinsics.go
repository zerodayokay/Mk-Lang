// Why: std.gpu exposes portable CPU-runnable methods and functions for vectors,
// F16, math, bit/pack ops, precise ops, resource handles, atomics, textures,
// wave/subgroup operations, and inline ray queries; lowering them directly into
// native GPUIR ops avoids dragging CPU Panic/std.math bodies into shaders.
//
// What: tryLowerIntrinsic — intercepts every compiler-recognized std.gpu (and
// f32.Bits/FromBits) call during MIR -> GPUIR lowering and emits native GPUIR
// expressions/statements.
//
// How: dispatches cleanly on (ownerTypeName, methodName) or top-level function
// name in module "std.gpu", returning (stmts, true) when handled.

package gpuir

import (
	"mk/internal/diag"
	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

const gpuModPath = "std.gpu"

// tryLowerIntrinsic attempts to lower a direct call to a std.gpu intrinsic (or
// f32.Bits / f32.FromBits). Returns (stmts, true) if handled.
func (fl *funcLower) tryLowerIntrinsic(it *types.Item, t *mir.Terminator, args []mir.Arg, sp source.Span) ([]Stmt, bool) {
	in := fl.c.env.Interner()
	name := in.Str(it.Name)

	// Primitive f32.Bits() / f32.FromBits(u32)
	if it.OwnerPrim == types.F32 {
		switch name {
		case "Bits":
			a := fl.lowerOperand(args[0].Operand)
			return fl.assignDest(t.Dest, &Expr{Kind: ExCast, Type: fl.mod.Types.U32, CastOp: BitcastF32ToU32, A: a}, sp), true
		case "FromBits":
			a := fl.lowerOperand(args[0].Operand)
			return fl.assignDest(t.Dest, &Expr{Kind: ExCast, Type: fl.mod.Types.F32, CastOp: BitcastU32ToF32, A: a}, sp), true
		}
		return nil, false
	}

	mod := fl.c.env.Items().Module(it.Module)
	if mod == nil || mod.Path != gpuModPath {
		return nil, false
	}

	// Owner-method intrinsics on std.gpu structs.
	if it.Owner != types.NoItem {
		owner := fl.c.env.Items().Get(it.Owner)
		if owner == nil {
			return nil, false
		}
		oname := in.Str(owner.Name)
		return fl.lowerOwnerIntrinsic(oname, name, t, args, sp)
	}

	// Top-level std.gpu math, vector, bit, pack, and precise intrinsics.
	return fl.lowerTopIntrinsic(name, t, args, sp)
}

func (fl *funcLower) lowerOwnerIntrinsic(owner, method string, t *mir.Terminator, args []mir.Arg, sp source.Span) ([]Stmt, bool) {
	tt := fl.mod.Types

	switch owner {
	case "When":
		return fl.lowerWhenIntrinsic(method, t, args, sp)

	case "ComputeCtx":
		switch method {
		case "WorkgroupBarrier":
			return []Stmt{{Kind: StBarrier, Span: sp, Barrier: BarrierWorkgroup}}, true
		case "StorageBarrier":
			return []Stmt{{Kind: StBarrier, Span: sp, Barrier: BarrierStorage}}, true
		case "MemoryBarrier":
			return []Stmt{{Kind: StBarrier, Span: sp, Barrier: BarrierMemory}}, true
		}

	case "FragmentCtx":
		switch method {
		case "Discard":
			return []Stmt{{Kind: StDiscard, Span: sp}}, true
		case "Dpdx", "Dpdx2", "Dpdx3", "DpdxVec2":
			a := fl.lowerOperand(args[1].Operand)
			return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: a.Type, MathOp: MathDpdx, Args: []*Expr{a}}, sp), true
		case "Dpdy", "Dpdy2", "Dpdy3", "DpdyVec2":
			a := fl.lowerOperand(args[1].Operand)
			return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: a.Type, MathOp: MathDpdy, Args: []*Expr{a}}, sp), true
		case "Fwidth":
			a := fl.lowerOperand(args[1].Operand)
			return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: a.Type, MathOp: MathFwidth, Args: []*Expr{a}}, sp), true
		case "DpdxFine":
			a := fl.lowerOperand(args[1].Operand)
			return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: a.Type, MathOp: MathDpdxFine, Args: []*Expr{a}}, sp), true
		case "DpdyFine":
			a := fl.lowerOperand(args[1].Operand)
			return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: a.Type, MathOp: MathDpdyFine, Args: []*Expr{a}}, sp), true
		case "FwidthFine":
			a := fl.lowerOperand(args[1].Operand)
			return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: a.Type, MathOp: MathFwidthFine, Args: []*Expr{a}}, sp), true
		case "DpdxCoarse":
			a := fl.lowerOperand(args[1].Operand)
			return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: a.Type, MathOp: MathDpdxCoarse, Args: []*Expr{a}}, sp), true
		case "DpdyCoarse":
			a := fl.lowerOperand(args[1].Operand)
			return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: a.Type, MathOp: MathDpdyCoarse, Args: []*Expr{a}}, sp), true
		case "FwidthCoarse":
			a := fl.lowerOperand(args[1].Operand)
			return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: a.Type, MathOp: MathFwidthCoarse, Args: []*Expr{a}}, sp), true
		}

	case "WaveCtx":
		return fl.lowerWaveIntrinsic(method, t, args, sp)

	case "Uniform", "DynamicUniform":
		if method == "Get" {
			bid, ok := fl.resolveBindingArg(args[0].Operand)
			if !ok {
				return nil, false
			}
			elem := fl.mod.Bindings[bid].ElemType
			return fl.assignDest(t.Dest, &Expr{Kind: ExUniformLoad, Type: elem, Target: bid}, sp), true
		}

	case "Immediate":
		if method == "Get" && fl.mod.Immediate != nil {
			return fl.assignDest(t.Dest, &Expr{Kind: ExImmediateLoad, Type: fl.mod.Immediate.Type}, sp), true
		}

	case "Storage", "StorageMut":
		bid, ok := fl.resolveBindingArg(args[0].Operand)
		if !ok {
			return nil, false
		}
		elem := fl.mod.Bindings[bid].ElemType
		switch method {
		case "Len":
			return fl.assignDest(t.Dest, &Expr{Kind: ExStorageLen, Type: tt.U32, Target: bid}, sp), true
		case "Get":
			idx := fl.lowerOperand(args[1].Operand)
			return fl.assignDest(t.Dest, &Expr{Kind: ExStorageLoad, Type: elem, Target: bid, A: idx}, sp), true
		case "Set":
			idx := fl.lowerOperand(args[1].Operand)
			val := fl.lowerOperand(args[2].Operand)
			return []Stmt{{Kind: StStore, Span: sp, Target: bid, Index: idx, Value: val}}, true
		default:
			if op, isAt := atomicMethodOp(method); isAt {
				idx := fl.lowerOperand(args[1].Operand)
				var cmp, val *Expr
				if op == AtomicCompareExchange {
					cmp = fl.lowerOperand(args[2].Operand)
					val = fl.lowerOperand(args[3].Operand)
				} else {
					val = fl.lowerOperand(args[2].Operand)
				}
				return fl.emitAtomic(t.Dest, AtomicStorage, bid, idx, op, val, cmp, elem, sp), true
			}
		}

	case "Workgroup":
		wid, ok := fl.resolveWorkgroupArg(args[0].Operand)
		if !ok {
			return nil, false
		}
		wtype := fl.mod.Workgroups[wid].Type
		switch method {
		case "Get":
			return fl.assignDest(t.Dest, &Expr{Kind: ExWorkgroupLoad, Type: wtype, Target: wid}, sp), true
		case "Set":
			val := fl.lowerOperand(args[1].Operand)
			return []Stmt{{Kind: StWorkgroupStore, Span: sp, Target: wid, Value: val}}, true
		case "GetAt":
			idx := fl.lowerOperand(args[1].Operand)
			elem := tt.Get(wtype).Elem
			return fl.assignDest(t.Dest, &Expr{Kind: ExWorkgroupLoad, Type: elem, Target: wid, A: idx}, sp), true
		case "SetAt":
			idx := fl.lowerOperand(args[1].Operand)
			val := fl.lowerOperand(args[2].Operand)
			return []Stmt{{Kind: StWorkgroupStore, Span: sp, Target: wid, Index: idx, Value: val}}, true
		case "GetAt2":
			i := fl.lowerOperand(args[1].Operand)
			j := fl.lowerOperand(args[2].Operand)
			elem := tt.Get(tt.Get(wtype).Elem).Elem
			return fl.assignDest(t.Dest, &Expr{Kind: ExWorkgroupLoad, Type: elem, Target: wid, A: i, B: j}, sp), true
		case "SetAt2":
			i := fl.lowerOperand(args[1].Operand)
			j := fl.lowerOperand(args[2].Operand)
			val := fl.lowerOperand(args[3].Operand)
			return []Stmt{{Kind: StWorkgroupStore, Span: sp, Target: wid, Index: i, Index2: j, Value: val}}, true
		default:
			if op, isAt, dim := workgroupAtomicMethodOp(method); isAt {
				if dim == 2 {
					elem := tt.Get(tt.Get(wtype).Elem).Elem
					i := fl.lowerOperand(args[1].Operand)
					j := fl.lowerOperand(args[2].Operand)
					var cmp, val *Expr
					if op == AtomicCompareExchange {
						cmp = fl.lowerOperand(args[3].Operand)
						val = fl.lowerOperand(args[4].Operand)
					} else {
						val = fl.lowerOperand(args[3].Operand)
					}
					return fl.emitAtomic2D(t.Dest, AtomicWorkgroup, wid, i, j, op, val, cmp, elem, sp), true
				}
				if dim == 1 {
					elem := tt.Get(wtype).Elem
					idx := fl.lowerOperand(args[1].Operand)
					var cmp, val *Expr
					if op == AtomicCompareExchange {
						cmp = fl.lowerOperand(args[2].Operand)
						val = fl.lowerOperand(args[3].Operand)
					} else {
						val = fl.lowerOperand(args[2].Operand)
					}
					return fl.emitAtomic(t.Dest, AtomicWorkgroup, wid, idx, op, val, cmp, elem, sp), true
				}
				var cmp, val *Expr
				if op == AtomicCompareExchange {
					cmp = fl.lowerOperand(args[1].Operand)
					val = fl.lowerOperand(args[2].Operand)
				} else {
					val = fl.lowerOperand(args[1].Operand)
				}
				return fl.emitAtomic(t.Dest, AtomicWorkgroup, wid, nil, op, val, cmp, wtype, sp), true
			}
		}

	case "AccelStruct":
		bid, ok := fl.resolveBindingArg(args[0].Operand)
		if !ok {
			return nil, false
		}
		switch method {
		case "TraceNearest":
			return fl.lowerTraceNearest(t.Dest, bid, args[1].Operand, args[2].Operand, args[3].Operand, sp), true
		case "TraceAny":
			return fl.lowerTraceAny(t.Dest, bid, args[1].Operand, args[2].Operand, args[3].Operand, sp), true
		}

	case "RayQuery":
		return fl.lowerRayQueryIntrinsic(method, t, args, sp)

	case "Texture2D", "Texture2DArray", "Texture3D", "TextureCube", "TextureCubeArray", "Texture2DMS",
		"DepthTexture2D", "DepthTexture2DArray", "DepthTextureCube",
		"StorageTex2D", "StorageTex2DMut", "StorageTex2DArray", "StorageTex2DArrayMut",
		"StorageTex3D", "StorageTex3DMut":
		return fl.lowerTextureIntrinsic(owner, method, t, args, sp)

	case "F16":
		return fl.lowerF16Intrinsic(method, t, args, sp)

	case "Vec2f", "Vec3f", "Vec4f", "Vec2i", "Vec3i", "Vec4i", "Vec2u", "Vec3u", "Vec4u",
		"Vec2b", "Vec3b", "Vec4b", "Vec2h", "Vec3h", "Vec4h":
		return fl.lowerVecIntrinsic(owner, method, t, args, sp)

	case "Unorm8x2", "Unorm8x4", "Float16x2", "Float16x4":
		if method == "ToVec2f" || method == "ToVec4f" {
			// Hardware vertex fetch already unpacked these formats into Vec2f / Vec4f!
			a := fl.lowerOperand(args[0].Operand)
			return fl.assignDest(t.Dest, a, sp), true
		}
	}
	return nil, false
}

func atomicMethodOp(name string) (AtomicOp, bool) {
	switch name {
	case "AtomicAdd":
		return AtomicAdd, true
	case "AtomicSub":
		return AtomicSub, true
	case "AtomicMin":
		return AtomicMin, true
	case "AtomicMax":
		return AtomicMax, true
	case "AtomicAnd":
		return AtomicAnd, true
	case "AtomicOr":
		return AtomicOr, true
	case "AtomicXor":
		return AtomicXor, true
	case "AtomicExchange":
		return AtomicExchange, true
	case "AtomicCompareExchange":
		return AtomicCompareExchange, true
	}
	return 0, false
}

func workgroupAtomicMethodOp(name string) (AtomicOp, bool, int) {
	if op, ok := atomicMethodOp(name); ok {
		return op, true, 0
	}
	switch name {
	case "AtomicAddAt":
		return AtomicAdd, true, 1
	case "AtomicSubAt":
		return AtomicSub, true, 1
	case "AtomicMinAt":
		return AtomicMin, true, 1
	case "AtomicMaxAt":
		return AtomicMax, true, 1
	case "AtomicAndAt":
		return AtomicAnd, true, 1
	case "AtomicOrAt":
		return AtomicOr, true, 1
	case "AtomicXorAt":
		return AtomicXor, true, 1
	case "AtomicExchangeAt":
		return AtomicExchange, true, 1
	case "AtomicCompareExchangeAt":
		return AtomicCompareExchange, true, 1
	case "AtomicAddAt2":
		return AtomicAdd, true, 2
	case "AtomicMinAt2":
		return AtomicMin, true, 2
	case "AtomicMaxAt2":
		return AtomicMax, true, 2
	case "AtomicExchangeAt2":
		return AtomicExchange, true, 2
	case "AtomicCompareExchangeAt2":
		return AtomicCompareExchange, true, 2
	}
	return 0, false, 0
}

func (fl *funcLower) emitAtomic(dest mir.Place, space AtomicSpace, target uint32, idx *Expr, op AtomicOp, val, cmp *Expr, elem TypeID, sp source.Span) []Stmt {
	return fl.emitAtomic2D(dest, space, target, idx, nil, op, val, cmp, elem, sp)
}

func (fl *funcLower) emitAtomic2D(dest mir.Place, space AtomicSpace, target uint32, idx, idx2 *Expr, op AtomicOp, val, cmp *Expr, elem TypeID, sp source.Span) []Stmt {
	tmp := fl.addTempLocal("_atomic", elem)
	st := Stmt{
		Kind:     StAtomic,
		Span:     sp,
		Space:    space,
		Target:   target,
		Index:    idx,
		Index2:   idx2,
		AtomicOp: op,
		Value:    val,
		Cmp:      cmp,
		ElemType: elem,
		Dest:     tmp,
		HasDest:  true,
	}
	assign := fl.assignDest(dest, &Expr{Kind: ExLocal, Type: elem, Local: tmp}, sp)
	return append([]Stmt{st}, assign...)
}

func (fl *funcLower) lowerWaveIntrinsic(method string, t *mir.Terminator, args []mir.Arg, sp source.Span) ([]Stmt, bool) {
	tt := fl.mod.Types
	var op WaveOp
	var resT TypeID
	var opArgs []*Expr
	switch method {
	case "Size":
		op, resT = WaveSize, tt.U32
	case "LaneIndex":
		op, resT = WaveLaneIndex, tt.U32
	case "IsFirst":
		op, resT = WaveIsFirst, tt.Bool
	case "Barrier":
		return []Stmt{{Kind: StBarrier, Span: sp, Barrier: BarrierSubgroup}}, true
	case "SubgroupId":
		op, resT = WaveSubgroupId, tt.U32
	case "NumSubgroups":
		op, resT = WaveNumSubgroups, tt.U32
	case "All":
		op, resT, opArgs = WaveAll, tt.Bool, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "Any":
		op, resT, opArgs = WaveAny, tt.Bool, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "AllEqualU32":
		op, resT, opArgs = WaveAllEqualU32, tt.Bool, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "Ballot":
		op, resT, opArgs = WaveBallot, tt.Vec(tt.U32, 4), []*Expr{fl.lowerOperand(args[1].Operand)}
	case "BallotBitCount", "BallotCount":
		op, resT, opArgs = WaveBallotCount, tt.U32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "BallotFindLsb":
		op, resT, opArgs = WaveBallotFindLsb, tt.U32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "BroadcastFirstF32":
		op, resT, opArgs = WaveBroadcastFirst, tt.F32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "BroadcastFirstU32":
		op, resT, opArgs = WaveBroadcastFirst, tt.U32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "BroadcastF32":
		op, resT, opArgs = WaveBroadcast, tt.F32, []*Expr{fl.lowerOperand(args[1].Operand), fl.lowerOperand(args[2].Operand)}
	case "BroadcastU32":
		op, resT, opArgs = WaveBroadcast, tt.U32, []*Expr{fl.lowerOperand(args[1].Operand), fl.lowerOperand(args[2].Operand)}
	case "AddF32":
		op, resT, opArgs = WaveAdd, tt.F32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "AddU32":
		op, resT, opArgs = WaveAdd, tt.U32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "AddI32":
		op, resT, opArgs = WaveAdd, tt.I32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "MinF32":
		op, resT, opArgs = WaveMin, tt.F32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "MaxF32":
		op, resT, opArgs = WaveMax, tt.F32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "MinU32":
		op, resT, opArgs = WaveMin, tt.U32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "MaxU32":
		op, resT, opArgs = WaveMax, tt.U32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "MinI32":
		op, resT, opArgs = WaveMin, tt.I32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "MaxI32":
		op, resT, opArgs = WaveMax, tt.I32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "PrefixAddF32":
		op, resT, opArgs = WavePrefixAdd, tt.F32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "PrefixAddU32":
		op, resT, opArgs = WavePrefixAdd, tt.U32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "PrefixCountBits":
		op, resT, opArgs = WavePrefixCountBits, tt.U32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "BitOrU32":
		op, resT, opArgs = WaveBitOr, tt.U32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "BitAndU32":
		op, resT, opArgs = WaveBitAnd, tt.U32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "BitXorU32":
		op, resT, opArgs = WaveBitXor, tt.U32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "ShuffleF32":
		op, resT, opArgs = WaveShuffle, tt.F32, []*Expr{fl.lowerOperand(args[1].Operand), fl.lowerOperand(args[2].Operand)}
	case "ShuffleU32":
		op, resT, opArgs = WaveShuffle, tt.U32, []*Expr{fl.lowerOperand(args[1].Operand), fl.lowerOperand(args[2].Operand)}
	case "ShuffleXorF32":
		op, resT, opArgs = WaveShuffleXor, tt.F32, []*Expr{fl.lowerOperand(args[1].Operand), fl.lowerOperand(args[2].Operand)}
	case "ShuffleXorU32":
		op, resT, opArgs = WaveShuffleXor, tt.U32, []*Expr{fl.lowerOperand(args[1].Operand), fl.lowerOperand(args[2].Operand)}
	case "ShuffleDownF32":
		op, resT, opArgs = WaveShuffleDown, tt.F32, []*Expr{fl.lowerOperand(args[1].Operand), fl.lowerOperand(args[2].Operand)}
	case "ShuffleUpF32":
		op, resT, opArgs = WaveShuffleUp, tt.F32, []*Expr{fl.lowerOperand(args[1].Operand), fl.lowerOperand(args[2].Operand)}
	case "QuadSwapX":
		op, resT, opArgs = WaveQuadSwapX, tt.F32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "QuadSwapY":
		op, resT, opArgs = WaveQuadSwapY, tt.F32, []*Expr{fl.lowerOperand(args[1].Operand)}
	case "QuadSwapDiagonal":
		op, resT, opArgs = WaveQuadSwapDiag, tt.F32, []*Expr{fl.lowerOperand(args[1].Operand)}
	default:
		return nil, false
	}
	return fl.assignDest(t.Dest, &Expr{Kind: ExWaveOp, Type: resT, WaveOp: op, Args: opArgs}, sp), true
}

func (fl *funcLower) lowerTraceNearest(dest mir.Place, accelID uint32, rayOp, maskOp, flagsOp mir.Operand, sp source.Span) []Stmt {
	tt := fl.mod.Types
	ray := fl.lowerOperand(rayOp)
	mask := fl.lowerOperand(maskOp)
	flags := fl.lowerOperand(flagsOp)
	// Force RayFlagOpaque (1) on TraceNearest for fast hardware opaque traversal.
	flagsOr := &Expr{Kind: ExBinary, Type: tt.U32, BinOp: BinBitOr, A: flags, B: &Expr{Kind: ExConst, Type: tt.U32, Bits: 1}}

	rqVar := fl.addRayQueryLocal("_rq")
	proceedVar := fl.addTempLocal("_rq_go", tt.Bool)
	destT := fl.c.lowerType(fl.body.PlaceType(dest))
	hitVar := fl.addTempLocal("_rq_hit", destT)

	// Build committed RayHit fields in RayHit struct declaration order:
	// 0: found, 1: instance, 2: instance_index, 3: geometry, 4: primitive,
	// 5: t, 6: barycentrics, 7: front_face, 8: object_to_world, 9: world_to_object
	mat3x4T := tt.Get(destT).Fields[8].Type
	foundExpr := &Expr{Kind: ExRayQueryGet, Type: tt.Bool, Local: rqVar, RQOp: RQCommittedHit}

	var stmts []Stmt
	stmts = append(stmts,
		Stmt{
			Kind:    StRayQueryInit,
			Span:    sp,
			RQVar:   rqVar,
			AccelID: accelID,
			RQFlags: flagsOr,
			RQMask:  mask,
			RQOrig:  &Expr{Kind: ExField, Type: tt.Vec(tt.F32, 3), A: ray, Field: 0},
			RQTMin:  &Expr{Kind: ExField, Type: tt.F32, A: ray, Field: 1},
			RQDir:   &Expr{Kind: ExField, Type: tt.Vec(tt.F32, 3), A: ray, Field: 2},
			RQTMax:  &Expr{Kind: ExField, Type: tt.F32, A: ray, Field: 3},
		},
		Stmt{
			Kind: StLoop,
			Span: sp,
			Body: []Stmt{
				{Kind: StRayQueryProceed, Span: sp, Dest: proceedVar, RQVar: rqVar},
				{
					Kind: StIf,
					Span: sp,
					Cond: &Expr{Kind: ExUnary, Type: tt.Bool, UnOp: UnNot, A: &Expr{Kind: ExLocal, Type: tt.Bool, Local: proceedVar}},
					Then: []Stmt{{Kind: StBreak, Span: sp}},
				},
			},
		},
		Stmt{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar}, RHS: &Expr{Kind: ExZero, Type: destT}},
		Stmt{
			Kind: StIf,
			Span: sp,
			Cond: foundExpr,
			Then: []Stmt{
				{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 0}}}, RHS: &Expr{Kind: ExConst, Type: tt.Bool, Bits: 1}},
				{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 1}}}, RHS: &Expr{Kind: ExRayQueryGet, Type: tt.U32, Local: rqVar, RQOp: RQCommittedInstance}},
				{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 2}}}, RHS: &Expr{Kind: ExRayQueryGet, Type: tt.U32, Local: rqVar, RQOp: RQCommittedInstanceIndex}},
				{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 3}}}, RHS: &Expr{Kind: ExRayQueryGet, Type: tt.U32, Local: rqVar, RQOp: RQCommittedGeometry}},
				{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 4}}}, RHS: &Expr{Kind: ExRayQueryGet, Type: tt.U32, Local: rqVar, RQOp: RQCommittedPrimitive}},
				{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 5}}}, RHS: &Expr{Kind: ExRayQueryGet, Type: tt.F32, Local: rqVar, RQOp: RQCommittedT}},
				{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 6}}}, RHS: &Expr{Kind: ExRayQueryGet, Type: tt.Vec(tt.F32, 2), Local: rqVar, RQOp: RQCommittedBarycentrics}},
				{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 7}}}, RHS: &Expr{Kind: ExRayQueryGet, Type: tt.Bool, Local: rqVar, RQOp: RQCommittedFrontFace}},
				{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 8}}}, RHS: &Expr{Kind: ExRayQueryGet, Type: mat3x4T, Local: rqVar, RQOp: RQCommittedObjectToWorld}},
				{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 9}}}, RHS: &Expr{Kind: ExRayQueryGet, Type: mat3x4T, Local: rqVar, RQOp: RQCommittedWorldToObject}},
			},
		},
	)
	stmts = append(stmts, fl.assignDest(dest, &Expr{Kind: ExLocal, Type: destT, Local: hitVar}, sp)...)
	return stmts
}

func (fl *funcLower) lowerTraceAny(dest mir.Place, accelID uint32, rayOp, maskOp, flagsOp mir.Operand, sp source.Span) []Stmt {
	tt := fl.mod.Types
	ray := fl.lowerOperand(rayOp)
	mask := fl.lowerOperand(maskOp)
	flags := fl.lowerOperand(flagsOp)
	// Opaque (1) | TerminateOnFirstHit (4) = 5.
	flagsOr := &Expr{Kind: ExBinary, Type: tt.U32, BinOp: BinBitOr, A: flags, B: &Expr{Kind: ExConst, Type: tt.U32, Bits: 5}}

	rqVar := fl.addRayQueryLocal("_rq_any")
	proceedVar := fl.addTempLocal("_rq_go", tt.Bool)
	stmts := []Stmt{
		{
			Kind:    StRayQueryInit,
			Span:    sp,
			RQVar:   rqVar,
			AccelID: accelID,
			RQFlags: flagsOr,
			RQMask:  mask,
			RQOrig:  &Expr{Kind: ExField, Type: tt.Vec(tt.F32, 3), A: ray, Field: 0},
			RQTMin:  &Expr{Kind: ExField, Type: tt.F32, A: ray, Field: 1},
			RQDir:   &Expr{Kind: ExField, Type: tt.Vec(tt.F32, 3), A: ray, Field: 2},
			RQTMax:  &Expr{Kind: ExField, Type: tt.F32, A: ray, Field: 3},
		},
		{
			Kind: StLoop,
			Span: sp,
			Body: []Stmt{
				{Kind: StRayQueryProceed, Span: sp, Dest: proceedVar, RQVar: rqVar},
				{
					Kind: StIf,
					Span: sp,
					Cond: &Expr{Kind: ExUnary, Type: tt.Bool, UnOp: UnNot, A: &Expr{Kind: ExLocal, Type: tt.Bool, Local: proceedVar}},
					Then: []Stmt{{Kind: StBreak, Span: sp}},
				},
			},
		},
	}
	foundExpr := &Expr{Kind: ExRayQueryGet, Type: tt.Bool, Local: rqVar, RQOp: RQCommittedHit}
	return append(stmts, fl.assignDest(dest, foundExpr, sp)...)
}

func (fl *funcLower) lowerRayQueryIntrinsic(method string, t *mir.Terminator, args []mir.Arg, sp source.Span) ([]Stmt, bool) {
	tt := fl.mod.Types
	if method == "TraceInline" {
		bid, ok := fl.resolveBindingArg(args[0].Operand)
		if !ok {
			return nil, false
		}
		flags := fl.lowerOperand(args[1].Operand)
		mask := fl.lowerOperand(args[2].Operand)
		ray := fl.lowerOperand(args[3].Operand)
		rqVar, ok := fl.resolveRayQueryDest(t.Dest)
		if !ok {
			return nil, false
		}
		return []Stmt{{
			Kind:    StRayQueryInit,
			Span:    sp,
			RQVar:   rqVar,
			AccelID: bid,
			RQFlags: flags,
			RQMask:  mask,
			RQOrig:  &Expr{Kind: ExField, Type: tt.Vec(tt.F32, 3), A: ray, Field: 0},
			RQTMin:  &Expr{Kind: ExField, Type: tt.F32, A: ray, Field: 1},
			RQDir:   &Expr{Kind: ExField, Type: tt.Vec(tt.F32, 3), A: ray, Field: 2},
			RQTMax:  &Expr{Kind: ExField, Type: tt.F32, A: ray, Field: 3},
		}}, true
	}
	rqVar, ok := fl.resolveRayQueryArg(args[0].Operand)
	if !ok {
		return nil, false
	}
	switch method {
	case "Proceed":
		tmp := fl.addTempLocal("_rq_p", tt.Bool)
		st := Stmt{Kind: StRayQueryProceed, Span: sp, Dest: tmp, RQVar: rqVar}
		return append([]Stmt{st}, fl.assignDest(t.Dest, &Expr{Kind: ExLocal, Type: tt.Bool, Local: tmp}, sp)...), true
	case "ConfirmTriangle":
		return []Stmt{{Kind: StRayQueryConfirm, Span: sp, RQVar: rqVar}}, true
	case "Terminate":
		return []Stmt{{Kind: StRayQueryTerminate, Span: sp, RQVar: rqVar}}, true
	case "CandidateHit":
		return fl.assignDest(t.Dest, &Expr{Kind: ExRayQueryGet, Type: tt.Bool, Local: rqVar, RQOp: RQCandidateHit}, sp), true
	case "CandidateT":
		return fl.assignDest(t.Dest, &Expr{Kind: ExRayQueryGet, Type: tt.F32, Local: rqVar, RQOp: RQCandidateT}, sp), true
	case "CandidateInstance":
		return fl.assignDest(t.Dest, &Expr{Kind: ExRayQueryGet, Type: tt.U32, Local: rqVar, RQOp: RQCandidateInstance}, sp), true
	case "CandidateGeometry":
		return fl.assignDest(t.Dest, &Expr{Kind: ExRayQueryGet, Type: tt.U32, Local: rqVar, RQOp: RQCandidateGeometry}, sp), true
	case "CandidatePrimitive":
		return fl.assignDest(t.Dest, &Expr{Kind: ExRayQueryGet, Type: tt.U32, Local: rqVar, RQOp: RQCandidatePrimitive}, sp), true
	case "CandidateBarycentrics":
		return fl.assignDest(t.Dest, &Expr{Kind: ExRayQueryGet, Type: tt.Vec(tt.F32, 2), Local: rqVar, RQOp: RQCandidateBarycentrics}, sp), true
	case "CandidateFrontFace":
		return fl.assignDest(t.Dest, &Expr{Kind: ExRayQueryGet, Type: tt.Bool, Local: rqVar, RQOp: RQCandidateFrontFace}, sp), true
	case "CandidateInstanceIndex":
		return fl.assignDest(t.Dest, &Expr{Kind: ExRayQueryGet, Type: tt.U32, Local: rqVar, RQOp: RQCandidateInstanceIndex}, sp), true
	case "CandidateObjectToWorld":
		destT := fl.c.lowerType(fl.body.PlaceType(t.Dest))
		return fl.assignDest(t.Dest, &Expr{Kind: ExRayQueryGet, Type: destT, Local: rqVar, RQOp: RQCandidateObjectToWorld}, sp), true
	case "CandidateWorldToObject":
		destT := fl.c.lowerType(fl.body.PlaceType(t.Dest))
		return fl.assignDest(t.Dest, &Expr{Kind: ExRayQueryGet, Type: destT, Local: rqVar, RQOp: RQCandidateWorldToObject}, sp), true
	case "Committed":
		destT := fl.c.lowerType(fl.body.PlaceType(t.Dest))
		hitVar := fl.addTempLocal("_rq_hit", destT)
		mat3x4T := tt.Get(destT).Fields[8].Type
		foundExpr := &Expr{Kind: ExRayQueryGet, Type: tt.Bool, Local: rqVar, RQOp: RQCommittedHit}
		stmts := []Stmt{
			{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar}, RHS: &Expr{Kind: ExZero, Type: destT}},
			{
				Kind: StIf,
				Span: sp,
				Cond: foundExpr,
				Then: []Stmt{
					{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 0}}}, RHS: &Expr{Kind: ExConst, Type: tt.Bool, Bits: 1}},
					{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 1}}}, RHS: &Expr{Kind: ExRayQueryGet, Type: tt.U32, Local: rqVar, RQOp: RQCommittedInstance}},
					{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 2}}}, RHS: &Expr{Kind: ExRayQueryGet, Type: tt.U32, Local: rqVar, RQOp: RQCommittedInstanceIndex}},
					{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 3}}}, RHS: &Expr{Kind: ExRayQueryGet, Type: tt.U32, Local: rqVar, RQOp: RQCommittedGeometry}},
					{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 4}}}, RHS: &Expr{Kind: ExRayQueryGet, Type: tt.U32, Local: rqVar, RQOp: RQCommittedPrimitive}},
					{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 5}}}, RHS: &Expr{Kind: ExRayQueryGet, Type: tt.F32, Local: rqVar, RQOp: RQCommittedT}},
					{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 6}}}, RHS: &Expr{Kind: ExRayQueryGet, Type: tt.Vec(tt.F32, 2), Local: rqVar, RQOp: RQCommittedBarycentrics}},
					{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 7}}}, RHS: &Expr{Kind: ExRayQueryGet, Type: tt.Bool, Local: rqVar, RQOp: RQCommittedFrontFace}},
					{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 8}}}, RHS: &Expr{Kind: ExRayQueryGet, Type: mat3x4T, Local: rqVar, RQOp: RQCommittedObjectToWorld}},
					{Kind: StAssign, Span: sp, LHS: LValue{Local: hitVar, Steps: []LValueStep{{Field: 9}}}, RHS: &Expr{Kind: ExRayQueryGet, Type: mat3x4T, Local: rqVar, RQOp: RQCommittedWorldToObject}},
				},
			},
		}
		return append(stmts, fl.assignDest(t.Dest, &Expr{Kind: ExLocal, Type: destT, Local: hitVar}, sp)...), true
	}
	return nil, false
}

func (fl *funcLower) lowerTextureIntrinsic(owner, method string, t *mir.Terminator, args []mir.Arg, sp source.Span) ([]Stmt, bool) {
	bid, ok := fl.resolveBindingArg(args[0].Operand)
	if !ok {
		return nil, false
	}
	tt := fl.mod.Types
	isStorage := owner == "StorageTex2D" || owner == "StorageTex2DMut" ||
		owner == "StorageTex2DArray" || owner == "StorageTex2DArrayMut" ||
		owner == "StorageTex3D" || owner == "StorageTex3DMut"

	// The method fixes the vector type even when the texture came through a
	// generic helper. Check it against the final binding before either emitter.
	binding := fl.mod.Bindings[bid]
	kind := binding.SampleKind
	if isStorage {
		kind = binding.StorageFmt.SampleKind()
	}
	if method != "Dimensions" && kind != SampleDepth {
		want := SampleFloat
		switch method {
		case "LoadU32", "StoreU32":
			want = SampleUint
		case "LoadI32", "StoreI32":
			want = SampleSint
		}
		if kind != want {
			fl.c.err(diag.E1302, sp, owner+"."+method+" does not match the texture component type, use the matching float, U32 or I32 operation")
			return nil, true
		}
	}
	if isStorage {
		switch method {
		case "Dimensions":
			resT := tt.Vec(tt.U32, 2)
			if owner == "StorageTex2DArray" || owner == "StorageTex2DArrayMut" || owner == "StorageTex3D" || owner == "StorageTex3DMut" {
				resT = tt.Vec(tt.U32, 3)
			}
			return fl.assignDest(t.Dest, &Expr{Kind: ExTexOp, Type: resT, TexOp: StorageTexDimensions, Target: bid}, sp), true
		case "Load", "LoadU32", "LoadI32":
			resT := tt.Vec(tt.F32, 4)
			if method == "LoadU32" {
				resT = tt.Vec(tt.U32, 4)
			} else if method == "LoadI32" {
				resT = tt.Vec(tt.I32, 4)
			}
			var opArgs []*Expr
			for i := 1; i < len(args); i++ {
				opArgs = append(opArgs, fl.lowerOperand(args[i].Operand))
			}
			return fl.assignDest(t.Dest, &Expr{Kind: ExTexOp, Type: resT, TexOp: StorageTexLoad, Target: bid, Args: opArgs}, sp), true
		case "Store", "StoreU32", "StoreI32":
			coord := fl.lowerOperand(args[1].Operand)
			var layer, val *Expr
			if len(args) == 4 {
				layer = fl.lowerOperand(args[2].Operand)
				val = fl.lowerOperand(args[3].Operand)
			} else {
				val = fl.lowerOperand(args[2].Operand)
			}
			return []Stmt{{Kind: StTexStore, Span: sp, Target: bid, Index: coord, Layer: layer, Value: val}}, true
		}
		return nil, false
	}

	// Sampled / depth textures.
	switch method {
	case "Dimensions":
		resT := tt.Vec(tt.U32, 2)
		if owner == "Texture2DArray" || owner == "DepthTexture2DArray" || owner == "Texture3D" {
			resT = tt.Vec(tt.U32, 3)
		}
		return fl.assignDest(t.Dest, &Expr{Kind: ExTexOp, Type: resT, TexOp: TexDimensions, Target: bid}, sp), true
	case "Sample":
		// args: [self, ctx, smp, coord, (optional layer)]
		smpID, ok := fl.resolveBindingArg(args[2].Operand)
		if !ok {
			return nil, false
		}
		var opArgs []*Expr
		for i := 3; i < len(args); i++ {
			opArgs = append(opArgs, fl.lowerOperand(args[i].Operand))
		}
		return fl.assignDest(t.Dest, &Expr{Kind: ExTexOp, Type: tt.Vec(tt.F32, 4), TexOp: TexSample, Target: bid, Sampler: smpID, Args: opArgs}, sp), true
	case "SampleBias":
		smpID, ok := fl.resolveBindingArg(args[2].Operand)
		if !ok {
			return nil, false
		}
		return fl.assignDest(t.Dest, &Expr{Kind: ExTexOp, Type: tt.Vec(tt.F32, 4), TexOp: TexSampleBias, Target: bid, Sampler: smpID, Args: []*Expr{fl.lowerOperand(args[3].Operand), fl.lowerOperand(args[4].Operand)}}, sp), true
	case "SampleLevel":
		// args: [self, smp, coord, (optional layer), lod]
		smpID, ok := fl.resolveBindingArg(args[1].Operand)
		if !ok {
			return nil, false
		}
		var opArgs []*Expr
		for i := 2; i < len(args); i++ {
			opArgs = append(opArgs, fl.lowerOperand(args[i].Operand))
		}
		return fl.assignDest(t.Dest, &Expr{Kind: ExTexOp, Type: tt.Vec(tt.F32, 4), TexOp: TexSampleLevel, Target: bid, Sampler: smpID, Args: opArgs}, sp), true
	case "SampleGrad":
		smpID, ok := fl.resolveBindingArg(args[1].Operand)
		if !ok {
			return nil, false
		}
		return fl.assignDest(t.Dest, &Expr{Kind: ExTexOp, Type: tt.Vec(tt.F32, 4), TexOp: TexSampleGrad, Target: bid, Sampler: smpID, Args: []*Expr{fl.lowerOperand(args[2].Operand), fl.lowerOperand(args[3].Operand), fl.lowerOperand(args[4].Operand)}}, sp), true
	case "SampleCmp":
		smpID, ok := fl.resolveBindingArg(args[2].Operand)
		if !ok {
			return nil, false
		}
		return fl.assignDest(t.Dest, &Expr{Kind: ExTexOp, Type: tt.F32, TexOp: TexSampleCmp, Target: bid, Sampler: smpID, Args: []*Expr{fl.lowerOperand(args[3].Operand), fl.lowerOperand(args[4].Operand)}}, sp), true
	case "SampleCmpLevelZero":
		smpID, ok := fl.resolveBindingArg(args[1].Operand)
		if !ok {
			return nil, false
		}
		var opArgs []*Expr
		for i := 2; i < len(args); i++ {
			opArgs = append(opArgs, fl.lowerOperand(args[i].Operand))
		}
		return fl.assignDest(t.Dest, &Expr{Kind: ExTexOp, Type: tt.F32, TexOp: TexSampleCmpLevelZero, Target: bid, Sampler: smpID, Args: opArgs}, sp), true
	case "Load", "LoadU32", "LoadI32":
		resT := tt.Vec(tt.F32, 4)
		if owner == "DepthTexture2D" || owner == "DepthTexture2DArray" {
			resT = tt.F32
		} else if method == "LoadU32" {
			resT = tt.Vec(tt.U32, 4)
		} else if method == "LoadI32" {
			resT = tt.Vec(tt.I32, 4)
		}
		op := TexLoad
		if owner == "Texture2DMS" {
			op = TexLoadMS
		}
		var opArgs []*Expr
		for i := 1; i < len(args); i++ {
			opArgs = append(opArgs, fl.lowerOperand(args[i].Operand))
		}
		return fl.assignDest(t.Dest, &Expr{Kind: ExTexOp, Type: resT, TexOp: op, Target: bid, Args: opArgs}, sp), true
	}
	return nil, false
}

func (fl *funcLower) lowerF16Intrinsic(method string, t *mir.Terminator, args []mir.Arg, sp source.Span) ([]Stmt, bool) {
	tt := fl.mod.Types
	switch method {
	case "FromBits":
		a := fl.lowerOperand(args[0].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExCast, Type: tt.F16, CastOp: BitcastU16ToF16, A: a}, sp), true
	case "ToBits":
		a := fl.lowerOperand(args[0].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExCast, Type: tt.U32, CastOp: BitcastF16ToU16, A: a}, sp), true
	case "FromF32":
		a := fl.lowerOperand(args[0].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExCast, Type: tt.F16, CastOp: CastF32ToF16, A: a}, sp), true
	case "ToF32":
		a := fl.lowerOperand(args[0].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExCast, Type: tt.F32, CastOp: CastF16ToF32, A: a}, sp), true
	case "Zero":
		return fl.assignDest(t.Dest, &Expr{Kind: ExConst, Type: tt.F16, Bits: 0}, sp), true
	case "One":
		return fl.assignDest(t.Dest, &Expr{Kind: ExConst, Type: tt.F16, Bits: 0x3c00}, sp), true
	case "Neg":
		a := fl.lowerOperand(args[0].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExUnary, Type: tt.F16, UnOp: UnNeg, A: a}, sp), true
	case "Abs":
		a := fl.lowerOperand(args[0].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: tt.F16, MathOp: MathAbs, Args: []*Expr{a}}, sp), true
	case "Min":
		a := fl.lowerOperand(args[0].Operand)
		b := fl.lowerOperand(args[1].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: tt.F16, MathOp: MathMin, Args: []*Expr{a, b}}, sp), true
	case "Max":
		a := fl.lowerOperand(args[0].Operand)
		b := fl.lowerOperand(args[1].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: tt.F16, MathOp: MathMax, Args: []*Expr{a, b}}, sp), true
	case "Clamp":
		a := fl.lowerOperand(args[0].Operand)
		lo := fl.lowerOperand(args[1].Operand)
		hi := fl.lowerOperand(args[2].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: tt.F16, MathOp: MathClamp, Args: []*Expr{a, lo, hi}}, sp), true
	case "Fma":
		a := fl.lowerOperand(args[0].Operand)
		b := fl.lowerOperand(args[1].Operand)
		c := fl.lowerOperand(args[2].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: tt.F16, MathOp: MathFma, Args: []*Expr{a, b, c}}, sp), true
	case "Add", "Sub", "Mul", "Div":
		a := fl.lowerOperand(args[0].Operand)
		b := fl.lowerOperand(args[1].Operand)
		bop := map[string]BinOp{"Add": BinAdd, "Sub": BinSub, "Mul": BinMul, "Div": BinDiv}[method]
		return fl.assignDest(t.Dest, &Expr{Kind: ExBinary, Type: tt.F16, BinOp: bop, A: a, B: b}, sp), true
	case "Eq", "Ne", "Lt", "Le", "Gt", "Ge":
		a := fl.lowerOperand(args[0].Operand)
		b := fl.lowerOperand(args[1].Operand)
		bop := map[string]BinOp{"Eq": BinEq, "Ne": BinNe, "Lt": BinLt, "Le": BinLe, "Gt": BinGt, "Ge": BinGe}[method]
		return fl.assignDest(t.Dest, &Expr{Kind: ExBinary, Type: tt.Bool, BinOp: bop, A: a, B: b}, sp), true
	}
	return nil, false
}

func (fl *funcLower) lowerVecIntrinsic(owner, method string, t *mir.Terminator, args []mir.Arg, sp source.Span) ([]Stmt, bool) {
	tt := fl.mod.Types
	destT := fl.c.lowerType(fl.body.PlaceType(t.Dest))
	switch method {
	case "Add", "Sub", "Mul", "Div":
		a := fl.lowerOperand(args[0].Operand)
		b := fl.lowerOperand(args[1].Operand)
		bop := map[string]BinOp{"Add": BinAdd, "Sub": BinSub, "Mul": BinMul, "Div": BinDiv}[method]
		return fl.assignDest(t.Dest, &Expr{Kind: ExBinary, Type: a.Type, BinOp: bop, A: a, B: b}, sp), true
	case "Neg":
		a := fl.lowerOperand(args[0].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExUnary, Type: a.Type, UnOp: UnNeg, A: a}, sp), true
	case "Scale", "MulScalar":
		a := fl.lowerOperand(args[0].Operand)
		s := fl.lowerOperand(args[1].Operand)
		splat := fl.splatVec(a.Type, s)
		return fl.assignDest(t.Dest, &Expr{Kind: ExBinary, Type: a.Type, BinOp: BinMul, A: a, B: splat}, sp), true
	case "DivScalar":
		a := fl.lowerOperand(args[0].Operand)
		s := fl.lowerOperand(args[1].Operand)
		splat := fl.splatVec(a.Type, s)
		return fl.assignDest(t.Dest, &Expr{Kind: ExBinary, Type: a.Type, BinOp: BinDiv, A: a, B: splat}, sp), true
	case "AddScalar":
		a := fl.lowerOperand(args[0].Operand)
		s := fl.lowerOperand(args[1].Operand)
		splat := fl.splatVec(a.Type, s)
		return fl.assignDest(t.Dest, &Expr{Kind: ExBinary, Type: a.Type, BinOp: BinAdd, A: a, B: splat}, sp), true
	case "SubScalar":
		a := fl.lowerOperand(args[0].Operand)
		s := fl.lowerOperand(args[1].Operand)
		splat := fl.splatVec(a.Type, s)
		return fl.assignDest(t.Dest, &Expr{Kind: ExBinary, Type: a.Type, BinOp: BinSub, A: a, B: splat}, sp), true
	case "Dot":
		a := fl.lowerOperand(args[0].Operand)
		b := fl.lowerOperand(args[1].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: destT, MathOp: MathDot, Args: []*Expr{a, b}}, sp), true
	case "Cross":
		a := fl.lowerOperand(args[0].Operand)
		b := fl.lowerOperand(args[1].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: a.Type, MathOp: MathCross, Args: []*Expr{a, b}}, sp), true
	case "Length":
		a := fl.lowerOperand(args[0].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: tt.F32, MathOp: MathLength, Args: []*Expr{a}}, sp), true
	case "Distance":
		a := fl.lowerOperand(args[0].Operand)
		b := fl.lowerOperand(args[1].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: tt.F32, MathOp: MathDistance, Args: []*Expr{a, b}}, sp), true
	case "Normalize":
		a := fl.lowerOperand(args[0].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: a.Type, MathOp: MathNormalize, Args: []*Expr{a}}, sp), true
	case "Reflect":
		a := fl.lowerOperand(args[0].Operand)
		b := fl.lowerOperand(args[1].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: a.Type, MathOp: MathReflect, Args: []*Expr{a, b}}, sp), true
	case "Refract":
		a := fl.lowerOperand(args[0].Operand)
		b := fl.lowerOperand(args[1].Operand)
		c := fl.lowerOperand(args[2].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: a.Type, MathOp: MathRefract, Args: []*Expr{a, b, c}}, sp), true
	case "Min":
		a := fl.lowerOperand(args[0].Operand)
		b := fl.lowerOperand(args[1].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: a.Type, MathOp: MathMin, Args: []*Expr{a, b}}, sp), true
	case "Max":
		a := fl.lowerOperand(args[0].Operand)
		b := fl.lowerOperand(args[1].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: a.Type, MathOp: MathMax, Args: []*Expr{a, b}}, sp), true
	case "Abs":
		a := fl.lowerOperand(args[0].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: a.Type, MathOp: MathAbs, Args: []*Expr{a}}, sp), true
	case "All":
		a := fl.lowerOperand(args[0].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: tt.Bool, MathOp: MathVecAll, Args: []*Expr{a}}, sp), true
	case "Any":
		a := fl.lowerOperand(args[0].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: tt.Bool, MathOp: MathVecAny, Args: []*Expr{a}}, sp), true
	case "Eq":
		a := fl.lowerOperand(args[0].Operand)
		b := fl.lowerOperand(args[1].Operand)
		cmp := &Expr{Kind: ExBinary, Type: tt.Vec(tt.Bool, tt.Get(a.Type).Len), BinOp: BinEq, A: a, B: b}
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: tt.Bool, MathOp: MathVecAll, Args: []*Expr{cmp}}, sp), true
	case "Ne":
		a := fl.lowerOperand(args[0].Operand)
		b := fl.lowerOperand(args[1].Operand)
		cmp := &Expr{Kind: ExBinary, Type: tt.Vec(tt.Bool, tt.Get(a.Type).Len), BinOp: BinNe, A: a, B: b}
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: tt.Bool, MathOp: MathVecAny, Args: []*Expr{cmp}}, sp), true
	case "ToF32":
		// Vec2h/3h/4h -> Vec2f/3f/4f component-wise cast.
		a := fl.lowerOperand(args[0].Operand)
		n := tt.Get(a.Type).Len
		comps := make([]*Expr, n)
		for i := uint32(0); i < n; i++ {
			comps[i] = &Expr{Kind: ExCast, Type: tt.F32, CastOp: CastF16ToF32, A: &Expr{Kind: ExField, Type: tt.F16, A: a, Field: i}}
		}
		return fl.assignDest(t.Dest, &Expr{Kind: ExConstruct, Type: tt.Vec(tt.F32, n), Args: comps}, sp), true
	case "Get":
		a := fl.lowerOperand(args[0].Operand)
		idx := fl.lowerOperand(args[1].Operand)
		maxIdx := &Expr{Kind: ExConst, Type: tt.U32, Bits: uint64(tt.Get(a.Type).Len - 1)}
		clamped := &Expr{Kind: ExMath, Type: tt.U32, MathOp: MathMin, Args: []*Expr{idx, maxIdx}}
		return fl.assignDest(t.Dest, &Expr{Kind: ExIndex, Type: destT, A: a, B: clamped}, sp), true
	case "Set":
		if args[0].Operand.Kind != mir.OpCopy && args[0].Operand.Kind != mir.OpMove {
			return nil, false
		}
		lv, ok := fl.lowerLValue(args[0].Operand.Place)
		if !ok {
			return nil, false
		}
		n := uint32(4)
		if len(owner) >= 4 {
			switch owner[3] {
			case '2':
				n = 2
			case '3':
				n = 3
			case '4':
				n = 4
			}
		}
		idx := fl.lowerOperand(args[1].Operand)
		val := fl.lowerOperand(args[2].Operand)
		maxIdx := &Expr{Kind: ExConst, Type: tt.U32, Bits: uint64(n - 1)}
		clamped := &Expr{Kind: ExMath, Type: tt.U32, MathOp: MathMin, Args: []*Expr{idx, maxIdx}}
		lv.Steps = append(lv.Steps, LValueStep{IsIndex: true, Index: clamped})
		return []Stmt{{Kind: StAssign, Span: sp, LHS: lv, RHS: val}}, true
	case "And":
		a := fl.lowerOperand(args[0].Operand)
		b := fl.lowerOperand(args[1].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExBinary, Type: a.Type, BinOp: BinLogAnd, A: a, B: b}, sp), true
	case "Or":
		a := fl.lowerOperand(args[0].Operand)
		b := fl.lowerOperand(args[1].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExBinary, Type: a.Type, BinOp: BinLogOr, A: a, B: b}, sp), true
	case "Not":
		a := fl.lowerOperand(args[0].Operand)
		return fl.assignDest(t.Dest, &Expr{Kind: ExUnary, Type: a.Type, UnOp: UnNot, A: a}, sp), true
	case "Lt", "Le", "Gt", "Ge":
		a := fl.lowerOperand(args[0].Operand)
		b := fl.lowerOperand(args[1].Operand)
		bop := map[string]BinOp{"Lt": BinLt, "Le": BinLe, "Gt": BinGt, "Ge": BinGe}[method]
		return fl.assignDest(t.Dest, &Expr{Kind: ExBinary, Type: tt.Vec(tt.Bool, tt.Get(a.Type).Len), BinOp: bop, A: a, B: b}, sp), true
	}
	return nil, false
}

func (fl *funcLower) splatVec(vecT TypeID, scalar *Expr) *Expr {
	n := fl.mod.Types.Get(vecT).Len
	comps := make([]*Expr, n)
	for i := range comps {
		comps[i] = scalar
	}
	return &Expr{Kind: ExConstruct, Type: vecT, Args: comps}
}

func (fl *funcLower) lowerTopIntrinsic(name string, t *mir.Terminator, args []mir.Arg, sp source.Span) ([]Stmt, bool) {
	tt := fl.mod.Types
	argExprs := func() []*Expr {
		out := make([]*Expr, len(args))
		for i, a := range args {
			out[i] = fl.lowerOperand(a.Operand)
		}
		return out
	}

	// Scalar-left vector operators (`2.0 * v`, `2.0 + v`, `2.0 - v`, `2.0 / v`).
	switch name {
	case "ScalarMulVec2f", "ScalarMulVec3f", "ScalarMulVec4f":
		as := argExprs()
		splat := fl.splatVec(as[1].Type, as[0])
		return fl.assignDest(t.Dest, &Expr{Kind: ExBinary, Type: as[1].Type, BinOp: BinMul, A: splat, B: as[1]}, sp), true
	case "ScalarAddVec2f", "ScalarAddVec3f", "ScalarAddVec4f":
		as := argExprs()
		splat := fl.splatVec(as[1].Type, as[0])
		return fl.assignDest(t.Dest, &Expr{Kind: ExBinary, Type: as[1].Type, BinOp: BinAdd, A: splat, B: as[1]}, sp), true
	case "ScalarSubVec2f", "ScalarSubVec3f", "ScalarSubVec4f":
		as := argExprs()
		splat := fl.splatVec(as[1].Type, as[0])
		return fl.assignDest(t.Dest, &Expr{Kind: ExBinary, Type: as[1].Type, BinOp: BinSub, A: splat, B: as[1]}, sp), true
	case "ScalarDivVec2f", "ScalarDivVec3f", "ScalarDivVec4f":
		as := argExprs()
		splat := fl.splatVec(as[1].Type, as[0])
		return fl.assignDest(t.Dest, &Expr{Kind: ExBinary, Type: as[1].Type, BinOp: BinDiv, A: splat, B: as[1]}, sp), true
	}

	// Per-operation precise floating-point ops (NoContraction / precise).
	switch name {
	case "PreciseAdd":
		as := argExprs()
		return fl.assignDest(t.Dest, &Expr{Kind: ExBinary, Type: tt.F32, BinOp: BinAdd, A: as[0], B: as[1], Precise: true}, sp), true
	case "PreciseSub":
		as := argExprs()
		return fl.assignDest(t.Dest, &Expr{Kind: ExBinary, Type: tt.F32, BinOp: BinSub, A: as[0], B: as[1], Precise: true}, sp), true
	case "PreciseMul":
		as := argExprs()
		return fl.assignDest(t.Dest, &Expr{Kind: ExBinary, Type: tt.F32, BinOp: BinMul, A: as[0], B: as[1], Precise: true}, sp), true
	case "PreciseDiv":
		as := argExprs()
		return fl.assignDest(t.Dest, &Expr{Kind: ExBinary, Type: tt.F32, BinOp: BinDiv, A: as[0], B: as[1], Precise: true}, sp), true
	case "PreciseFma":
		as := argExprs()
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: tt.F32, MathOp: MathFma, Args: as, Precise: true}, sp), true
	}

	// Select / Saturate / Degrees / Radians / Trunc conversions / Bitcasts / Hints.
	switch name {
	case "DontUnroll":
		return []Stmt{{Kind: StLoopHint, Span: sp}}, true
	case "SelectF32", "SelectU32", "SelectI32",
		"SelectVec2f", "SelectVec3f", "SelectVec4f",
		"SelectVec2u", "SelectVec3u", "SelectVec4u",
		"SelectVec2i", "SelectVec3i", "SelectVec4i":
		as := argExprs()
		return fl.assignDest(t.Dest, &Expr{Kind: ExSelect, Type: as[1].Type, A: as[0], B: as[1], C: as[2]}, sp), true
	case "Saturate":
		as := argExprs()
		zero := &Expr{Kind: ExConst, Type: tt.F32, Bits: 0}
		one := &Expr{Kind: ExConst, Type: tt.F32, Bits: 0x3f800000}
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: tt.F32, MathOp: MathClamp, Args: []*Expr{as[0], zero, one}}, sp), true
	case "TruncF32ToI32":
		as := argExprs()
		return fl.assignDest(t.Dest, &Expr{Kind: ExCast, Type: tt.I32, CastOp: CastF32ToI32, A: as[0]}, sp), true
	case "TruncF32ToU32":
		as := argExprs()
		return fl.assignDest(t.Dest, &Expr{Kind: ExCast, Type: tt.U32, CastOp: CastF32ToU32, A: as[0]}, sp), true
	case "F32ToBits":
		as := argExprs()
		return fl.assignDest(t.Dest, &Expr{Kind: ExCast, Type: tt.U32, CastOp: BitcastF32ToU32, A: as[0]}, sp), true
	case "BitsToF32":
		as := argExprs()
		return fl.assignDest(t.Dest, &Expr{Kind: ExCast, Type: tt.F32, CastOp: BitcastU32ToF32, A: as[0]}, sp), true
	case "I32ToBits":
		as := argExprs()
		return fl.assignDest(t.Dest, &Expr{Kind: ExCast, Type: tt.U32, CastOp: BitcastI32ToU32, A: as[0]}, sp), true
	case "BitsToI32":
		as := argExprs()
		return fl.assignDest(t.Dest, &Expr{Kind: ExCast, Type: tt.I32, CastOp: BitcastU32ToI32, A: as[0]}, sp), true
	case "F16ToBits":
		as := argExprs()
		return fl.assignDest(t.Dest, &Expr{Kind: ExCast, Type: tt.U32, CastOp: BitcastF16ToU16, A: as[0]}, sp), true
	case "BitsToF16":
		as := argExprs()
		return fl.assignDest(t.Dest, &Expr{Kind: ExCast, Type: tt.F16, CastOp: BitcastU16ToF16, A: as[0]}, sp), true
	}

	// Math / bit / pack intrinsics mapping 1-to-1 to ExMath.
	mathMap := map[string]MathOp{
		"Abs": MathAbs, "Min": MathMin, "Max": MathMax, "Clamp": MathClamp,
		"Mix": MathMix, "Lerp": MathMix, "Step": MathStep, "SmoothStep": MathSmoothStep,
		"Sign": MathSign, "Floor": MathFloor, "Ceil": MathCeil, "TruncF32": MathTrunc,
		"RoundEven": MathRoundEven, "Fract": MathFract,
		"Sqrt": MathSqrt, "InvSqrt": MathInvSqrt, "Fma": MathFma,
		"Pow": MathPow, "Exp": MathExp, "Exp2": MathExp2, "Log": MathLog, "Log2": MathLog2,
		"Sin": MathSin, "Cos": MathCos, "Tan": MathTan,
		"Asin": MathAsin, "Acos": MathAcos, "Atan": MathAtan, "Atan2": MathAtan2,
		"Sinh": MathSinh, "Cosh": MathCosh, "Tanh": MathTanh,
		"IsNan": MathIsNan, "IsInf": MathIsInf, "IsFinite": MathIsFinite,
		"MinI32": MathMin, "MaxI32": MathMax, "ClampI32": MathClamp, "AbsI32": MathAbs,
		"MinU32": MathMin, "MaxU32": MathMax, "ClampU32": MathClamp,
		"CountOnes": MathCountOnes, "LeadingZeros": MathLeadingZeros, "TrailingZeros": MathTrailingZeros,
		"ReverseBits": MathReverseBits, "FirstBitHigh": MathFirstBitHigh, "FirstBitLow": MathFirstBitLow,
		"PackHalf2x16": MathPackHalf2x16, "UnpackHalf2x16": MathUnpackHalf2x16,
		"F32ToF16Bits": MathF32ToF16Bits, "F16BitsToF32": MathF16BitsToF32,
		"UnpackUnorm2x16": MathUnpackUnorm2x16,
		"UnpackSnorm2x16": MathUnpackSnorm2x16,
		"UnpackUnorm4x8":  MathUnpackUnorm4x8,
		"UnpackSnorm4x8":  MathUnpackSnorm4x8,
	}
	if op, ok := mathMap[name]; ok {
		as := argExprs()
		resT := fl.c.lowerType(fl.body.PlaceType(t.Dest))
		return fl.assignDest(t.Dest, &Expr{Kind: ExMath, Type: resT, MathOp: op, Args: as}, sp), true
	}
	return nil, false
}
