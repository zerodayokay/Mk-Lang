// Why: GLSL.std.450 math/bit/pack instructions, image sampling/fetch/read,
// GroupNonUniform subgroup ops, and SPV_KHR_ray_query queries form a cohesive
// leaf emitter kept separate from control-flow/statement lowering.
//
// What: emitter.emitMath, emitTexOp, emitWaveOp, and emitRayQueryGet.
//
// How: maps each GPUIR ExMath, ExTexOp, ExWaveOp, and ExRayQueryGet node to
// exact SPIR-V 1.6 instructions while tracking lazy subgroup built-ins.

package spirv

import "mk/internal/gpuir"

func (e *emitter) emitMath(ex *gpuir.Expr, spvT uint32) uint32 {
	tt := e.m.Types
	args := make([]uint32, len(ex.Args))
	for i, a := range ex.Args {
		args[i] = e.emitExpr(a)
	}
	res := e.allocID()
	isF := len(ex.Args) > 0 && tt.IsFloat(ex.Args[0].Type)
	isS := len(ex.Args) > 0 && tt.IsSignedInt(ex.Args[0].Type)

	ext := func(op uint32) uint32 {
		ops := append([]uint32{spvT, res, e.glslID, op}, args...)
		e.emitInst(&e.fnBody, OpExtInst, ops...)
		if ex.Precise {
			e.decorate(res, DecNoContraction)
		}
		return res
	}

	switch ex.MathOp {
	case gpuir.MathAbs:
		if isF {
			return ext(GLSLFAbs)
		}
		return ext(GLSLSAbs)
	case gpuir.MathMin:
		if isF {
			return ext(GLSLFMin)
		}
		if isS {
			return ext(GLSLSMin)
		}
		return ext(GLSLUMin)
	case gpuir.MathMax:
		if isF {
			return ext(GLSLFMax)
		}
		if isS {
			return ext(GLSLSMax)
		}
		return ext(GLSLUMax)
	case gpuir.MathClamp:
		if isF {
			return ext(GLSLFClamp)
		}
		if isS {
			return ext(GLSLSClamp)
		}
		return ext(GLSLUClamp)
	case gpuir.MathMix:
		return ext(GLSLFMix)
	case gpuir.MathStep:
		return ext(GLSLStep)
	case gpuir.MathSmoothStep:
		return ext(GLSLSmoothStep)
	case gpuir.MathSign:
		return ext(GLSLFSign)
	case gpuir.MathFloor:
		return ext(GLSLFloor)
	case gpuir.MathCeil:
		return ext(GLSLCeil)
	case gpuir.MathTrunc:
		return ext(GLSLTrunc)
	case gpuir.MathRoundEven:
		return ext(GLSLRoundEven)
	case gpuir.MathFract:
		return ext(GLSLFract)
	case gpuir.MathSqrt:
		return ext(GLSLSqrt)
	case gpuir.MathInvSqrt:
		return ext(GLSLInverseSqrt)
	case gpuir.MathFma:
		if ex.Precise {
			if !e.usesPfma {
				e.usesPfma = true
				e.pfmaFnID = e.allocID()
			}
			e.emitInst(&e.fnBody, OpFunctionCall, spvT, res, e.pfmaFnID, args[0], args[1], args[2])
			return res
		}
		return ext(GLSLFma)
	case gpuir.MathPow:
		return ext(GLSLPow)
	case gpuir.MathExp:
		return ext(GLSLExp)
	case gpuir.MathExp2:
		return ext(GLSLExp2)
	case gpuir.MathLog:
		return ext(GLSLLog)
	case gpuir.MathLog2:
		return ext(GLSLLog2)
	case gpuir.MathSin:
		return ext(GLSLSin)
	case gpuir.MathCos:
		return ext(GLSLCos)
	case gpuir.MathTan:
		return ext(GLSLTan)
	case gpuir.MathAsin:
		return ext(GLSLAsin)
	case gpuir.MathAcos:
		return ext(GLSLAcos)
	case gpuir.MathAtan:
		return ext(GLSLAtan)
	case gpuir.MathAtan2:
		return ext(GLSLAtan2)
	case gpuir.MathSinh:
		return ext(GLSLSinh)
	case gpuir.MathCosh:
		return ext(GLSLCosh)
	case gpuir.MathTanh:
		return ext(GLSLTanh)
	case gpuir.MathDot:
		e.emitInst(&e.fnBody, OpDot, spvT, res, args[0], args[1])
		if ex.Precise {
			e.decorate(res, DecNoContraction)
		}
		return res
	case gpuir.MathCross:
		return ext(GLSLCross)
	case gpuir.MathLength:
		return ext(GLSLLength)
	case gpuir.MathDistance:
		return ext(GLSLDistance)
	case gpuir.MathNormalize:
		return ext(GLSLNormalize)
	case gpuir.MathReflect:
		return ext(GLSLReflect)
	case gpuir.MathRefract:
		return ext(GLSLRefract)
	case gpuir.MathFaceForward:
		return ext(GLSLFaceForward)
	case gpuir.MathIsNan:
		// Bit-exact: ((asuint(x) << 1u) > 0xFF000000u), reliable even without SignedZeroInfNanPreserve.
		u32Ty := e.localType(tt.U32)
		bits, shifted := e.allocID(), e.allocID()
		e.emitInst(&e.fnBody, OpBitcast, u32Ty, bits, args[0])
		e.emitInst(&e.fnBody, OpShiftLeftLogical, u32Ty, shifted, bits, e.constU32(1))
		e.emitInst(&e.fnBody, OpUGreaterThan, spvT, res, shifted, e.constU32(0xFF000000))
		return res
	case gpuir.MathIsInf:
		u32Ty := e.localType(tt.U32)
		bits, shifted := e.allocID(), e.allocID()
		e.emitInst(&e.fnBody, OpBitcast, u32Ty, bits, args[0])
		e.emitInst(&e.fnBody, OpShiftLeftLogical, u32Ty, shifted, bits, e.constU32(1))
		e.emitInst(&e.fnBody, OpIEqual, spvT, res, shifted, e.constU32(0xFF000000))
		return res
	case gpuir.MathIsFinite:
		u32Ty := e.localType(tt.U32)
		bits, shifted := e.allocID(), e.allocID()
		e.emitInst(&e.fnBody, OpBitcast, u32Ty, bits, args[0])
		e.emitInst(&e.fnBody, OpShiftLeftLogical, u32Ty, shifted, bits, e.constU32(1))
		e.emitInst(&e.fnBody, OpULessThan, spvT, res, shifted, e.constU32(0xFF000000))
		return res
	case gpuir.MathCountOnes:
		e.emitInst(&e.fnBody, OpBitCount, spvT, res, args[0])
		return res
	case gpuir.MathReverseBits:
		e.emitInst(&e.fnBody, OpBitReverse, spvT, res, args[0])
		return res
	case gpuir.MathFirstBitHigh:
		return ext(GLSLFindUMsb)
	case gpuir.MathFirstBitLow:
		return ext(GLSLFindILsb)
	case gpuir.MathLeadingZeros:
		// x == 0 ? 32 : (31 - FindUMsb(x))
		msb := e.allocID()
		e.emitInst(&e.fnBody, OpExtInst, spvT, msb, e.glslID, GLSLFindUMsb, args[0])
		sub := e.allocID()
		e.emitInst(&e.fnBody, OpISub, spvT, sub, e.constU32(31), msb)
		isZ := e.allocID()
		e.emitInst(&e.fnBody, OpIEqual, e.localType(tt.Bool), isZ, args[0], e.constU32(0))
		e.emitInst(&e.fnBody, OpSelect, spvT, res, isZ, e.constU32(32), sub)
		return res
	case gpuir.MathTrailingZeros:
		// x == 0 ? 32 : FindILsb(x)
		lsb := e.allocID()
		e.emitInst(&e.fnBody, OpExtInst, spvT, lsb, e.glslID, GLSLFindILsb, args[0])
		isZ := e.allocID()
		e.emitInst(&e.fnBody, OpIEqual, e.localType(tt.Bool), isZ, args[0], e.constU32(0))
		e.emitInst(&e.fnBody, OpSelect, spvT, res, isZ, e.constU32(32), lsb)
		return res
	case gpuir.MathPackHalf2x16:
		return ext(GLSLPackHalf2x16)
	case gpuir.MathUnpackHalf2x16:
		return ext(GLSLUnpackHalf2x16)
	case gpuir.MathF32ToF16Bits:
		v2Ty := e.localType(tt.Vec(tt.F32, 2))
		pair, packed := e.allocID(), e.allocID()
		e.emitInst(&e.fnBody, OpCompositeConstruct, v2Ty, pair, args[0], e.constF32(0))
		e.emitInst(&e.fnBody, OpExtInst, spvT, packed, e.glslID, GLSLPackHalf2x16, pair)
		e.emitInst(&e.fnBody, OpBitwiseAnd, spvT, res, packed, e.constU32(0xFFFF))
		return res
	case gpuir.MathF16BitsToF32:
		v2Ty := e.localType(tt.Vec(tt.F32, 2))
		pair := e.allocID()
		e.emitInst(&e.fnBody, OpExtInst, v2Ty, pair, e.glslID, GLSLUnpackHalf2x16, args[0])
		e.emitInst(&e.fnBody, OpCompositeExtract, spvT, res, pair, 0)
		return res
	case gpuir.MathUnpackUnorm2x16:
		return ext(GLSLUnpackUnorm2x16)
	case gpuir.MathUnpackSnorm2x16:
		return ext(GLSLUnpackSnorm2x16)
	case gpuir.MathUnpackUnorm4x8:
		return ext(GLSLUnpackUnorm4x8)
	case gpuir.MathUnpackSnorm4x8:
		return ext(GLSLUnpackSnorm4x8)
	case gpuir.MathDpdx:
		e.emitInst(&e.fnBody, OpDPdx, spvT, res, args[0])
		return res
	case gpuir.MathDpdy:
		e.emitInst(&e.fnBody, OpDPdy, spvT, res, args[0])
		return res
	case gpuir.MathFwidth:
		e.emitInst(&e.fnBody, OpFwidth, spvT, res, args[0])
		return res
	case gpuir.MathDpdxFine:
		e.requireCap(CapDerivativeControl)
		e.emitInst(&e.fnBody, OpDPdxFine, spvT, res, args[0])
		return res
	case gpuir.MathDpdyFine:
		e.requireCap(CapDerivativeControl)
		e.emitInst(&e.fnBody, OpDPdyFine, spvT, res, args[0])
		return res
	case gpuir.MathFwidthFine:
		e.requireCap(CapDerivativeControl)
		e.emitInst(&e.fnBody, OpFwidthFine, spvT, res, args[0])
		return res
	case gpuir.MathDpdxCoarse:
		e.requireCap(CapDerivativeControl)
		e.emitInst(&e.fnBody, OpDPdxCoarse, spvT, res, args[0])
		return res
	case gpuir.MathDpdyCoarse:
		e.requireCap(CapDerivativeControl)
		e.emitInst(&e.fnBody, OpDPdyCoarse, spvT, res, args[0])
		return res
	case gpuir.MathFwidthCoarse:
		e.requireCap(CapDerivativeControl)
		e.emitInst(&e.fnBody, OpFwidthCoarse, spvT, res, args[0])
		return res
	case gpuir.MathVecAll:
		e.emitInst(&e.fnBody, OpAll, spvT, res, args[0])
		return res
	case gpuir.MathVecAny:
		e.emitInst(&e.fnBody, OpAny, spvT, res, args[0])
		return res
	}
	return e.constNull(spvT)
}

func (e *emitter) emitTexOp(ex *gpuir.Expr, spvT uint32) uint32 {
	tt := e.m.Types
	b := e.m.Bindings[ex.Target]
	imgTy := e.bindImgTy[ex.Target]
	img := e.allocID()
	e.emitInst(&e.fnBody, OpLoad, imgTy, img, e.bindVars[ex.Target])

	switch ex.TexOp {
	case gpuir.TexDimensions:
		e.requireCap(CapImageQuery)
		res := e.allocID()
		if b.Dim == gpuir.Dim2DMS {
			e.emitInst(&e.fnBody, OpImageQuerySize, spvT, res, img)
		} else {
			e.emitInst(&e.fnBody, OpImageQuerySizeLod, spvT, res, img, e.constI32(0))
		}
		return res

	case gpuir.StorageTexDimensions:
		e.requireCap(CapImageQuery)
		res := e.allocID()
		e.emitInst(&e.fnBody, OpImageQuerySize, spvT, res, img)
		return res

	case gpuir.StorageTexLoad:
		coord := e.emitExpr(ex.Args[0])
		if len(ex.Args) == 2 {
			layer := e.emitExpr(ex.Args[1])
			cx, cy := e.allocID(), e.allocID()
			e.emitInst(&e.fnBody, OpCompositeExtract, e.localType(tt.I32), cx, coord, 0)
			e.emitInst(&e.fnBody, OpCompositeExtract, e.localType(tt.I32), cy, coord, 1)
			c3 := e.allocID()
			e.emitInst(&e.fnBody, OpCompositeConstruct, e.localType(tt.Vec(tt.I32, 3)), c3, cx, cy, layer)
			coord = c3
		}
		res := e.allocID()
		e.emitInst(&e.fnBody, OpImageRead, spvT, res, img, coord)
		return res

	case gpuir.TexLoad, gpuir.TexLoadMS:
		coord := e.emitExpr(ex.Args[0])
		var lastArg uint32
		if b.Dim == gpuir.Dim2DArray {
			layer := e.emitExpr(ex.Args[1])
			lastArg = e.emitExpr(ex.Args[2])
			cx, cy := e.allocID(), e.allocID()
			e.emitInst(&e.fnBody, OpCompositeExtract, e.localType(tt.I32), cx, coord, 0)
			e.emitInst(&e.fnBody, OpCompositeExtract, e.localType(tt.I32), cy, coord, 1)
			c3 := e.allocID()
			e.emitInst(&e.fnBody, OpCompositeConstruct, e.localType(tt.Vec(tt.I32, 3)), c3, cx, cy, layer)
			coord = c3
		} else {
			lastArg = e.emitExpr(ex.Args[1])
		}
		opMask := ImageOpLod
		if ex.TexOp == gpuir.TexLoadMS {
			opMask = ImageOpSample
		}
		fetchTy := spvT
		if b.SampleKind == gpuir.SampleDepth {
			fetchTy = e.localType(tt.Vec(tt.F32, 4))
		}
		fetched := e.allocID()
		e.emitInst(&e.fnBody, OpImageFetch, fetchTy, fetched, img, coord, opMask, lastArg)
		if b.SampleKind == gpuir.SampleDepth {
			res := e.allocID()
			e.emitInst(&e.fnBody, OpCompositeExtract, spvT, res, fetched, 0)
			return res
		}
		return fetched
	}

	// Sampled image operations (combining Texture + SamplerBind on the fly).
	smp := e.allocID()
	e.emitInst(&e.fnBody, OpLoad, e.samplerType(), smp, e.bindVars[ex.Sampler])
	sImgTy := e.sampledImageType(imgTy)
	sImg := e.allocID()
	e.emitInst(&e.fnBody, OpSampledImage, sImgTy, sImg, img, smp)

	// Pack (uv, float(layer)) for 2DArray / CubeArray sampling.
	packSampleCoord := func() (coord uint32, nextArg int) {
		c := e.emitExpr(ex.Args[0])
		if b.Dim == gpuir.Dim2DArray {
			layerU := e.emitExpr(ex.Args[1])
			layerF := e.allocID()
			e.emitInst(&e.fnBody, OpConvertUToF, e.localType(tt.F32), layerF, layerU)
			cx, cy := e.allocID(), e.allocID()
			e.emitInst(&e.fnBody, OpCompositeExtract, e.localType(tt.F32), cx, c, 0)
			e.emitInst(&e.fnBody, OpCompositeExtract, e.localType(tt.F32), cy, c, 1)
			c3 := e.allocID()
			e.emitInst(&e.fnBody, OpCompositeConstruct, e.localType(tt.Vec(tt.F32, 3)), c3, cx, cy, layerF)
			return c3, 2
		}
		if b.Dim == gpuir.DimCubeArray {
			layerU := e.emitExpr(ex.Args[1])
			layerF := e.allocID()
			e.emitInst(&e.fnBody, OpConvertUToF, e.localType(tt.F32), layerF, layerU)
			cx, cy, cz := e.allocID(), e.allocID(), e.allocID()
			e.emitInst(&e.fnBody, OpCompositeExtract, e.localType(tt.F32), cx, c, 0)
			e.emitInst(&e.fnBody, OpCompositeExtract, e.localType(tt.F32), cy, c, 1)
			e.emitInst(&e.fnBody, OpCompositeExtract, e.localType(tt.F32), cz, c, 2)
			c4 := e.allocID()
			e.emitInst(&e.fnBody, OpCompositeConstruct, e.localType(tt.Vec(tt.F32, 4)), c4, cx, cy, cz, layerF)
			return c4, 2
		}
		return c, 1
	}

	coord, next := packSampleCoord()
	res := e.allocID()
	switch ex.TexOp {
	case gpuir.TexSample:
		e.emitInst(&e.fnBody, OpImageSampleImplLod, spvT, res, sImg, coord)
	case gpuir.TexSampleBias:
		bias := e.emitExpr(ex.Args[next])
		e.emitInst(&e.fnBody, OpImageSampleImplLod, spvT, res, sImg, coord, ImageOpBias, bias)
	case gpuir.TexSampleLevel:
		lod := e.emitExpr(ex.Args[next])
		e.emitInst(&e.fnBody, OpImageSampleExplLod, spvT, res, sImg, coord, ImageOpLod, lod)
	case gpuir.TexSampleGrad:
		ddx := e.emitExpr(ex.Args[next])
		ddy := e.emitExpr(ex.Args[next+1])
		e.emitInst(&e.fnBody, OpImageSampleExplLod, spvT, res, sImg, coord, ImageOpGrad, ddx, ddy)
	case gpuir.TexSampleCmp:
		ref := e.emitExpr(ex.Args[next])
		e.emitInst(&e.fnBody, OpImageSampleDrefImpl, spvT, res, sImg, coord, ref)
	case gpuir.TexSampleCmpLevelZero:
		ref := e.emitExpr(ex.Args[next])
		e.emitInst(&e.fnBody, OpImageSampleDrefExpl, spvT, res, sImg, coord, ref, ImageOpLod, e.constF32(0))
	}
	return res
}

func (e *emitter) emitWaveOp(ex *gpuir.Expr, spvT uint32) uint32 {
	tt := e.m.Types
	sgScope := e.constU32(ScopeSubgroup)
	args := make([]uint32, len(ex.Args))
	for i, a := range ex.Args {
		args[i] = e.emitExpr(a)
	}
	res := e.allocID()

	switch ex.WaveOp {
	case gpuir.WaveSize:
		if e.subgroupSizeVar == 0 {
			e.subgroupSizeVar = e.addGlobalVar(SCInput, e.localType(tt.U32))
			e.decorate(e.subgroupSizeVar, DecBuiltIn, BuiltInSubgroupSize)
		}
		e.emitInst(&e.fnBody, OpLoad, spvT, res, e.subgroupSizeVar)
	case gpuir.WaveLaneIndex:
		if e.subgroupLaneVar == 0 {
			e.subgroupLaneVar = e.addGlobalVar(SCInput, e.localType(tt.U32))
			e.decorate(e.subgroupLaneVar, DecBuiltIn, BuiltInSubgroupLocalInvId)
		}
		e.emitInst(&e.fnBody, OpLoad, spvT, res, e.subgroupLaneVar)
	case gpuir.WaveSubgroupId:
		if e.subgroupIdVar == 0 {
			e.subgroupIdVar = e.addGlobalVar(SCInput, e.localType(tt.U32))
			e.decorate(e.subgroupIdVar, DecBuiltIn, BuiltInSubgroupId)
		}
		e.emitInst(&e.fnBody, OpLoad, spvT, res, e.subgroupIdVar)
	case gpuir.WaveNumSubgroups:
		if e.numSubgroupsVar == 0 {
			e.numSubgroupsVar = e.addGlobalVar(SCInput, e.localType(tt.U32))
			e.decorate(e.numSubgroupsVar, DecBuiltIn, BuiltInNumSubgroups)
		}
		e.emitInst(&e.fnBody, OpLoad, spvT, res, e.numSubgroupsVar)
	case gpuir.WaveIsFirst:
		e.emitInst(&e.fnBody, OpGroupNonUniformElect, spvT, res, sgScope)
	case gpuir.WaveAll:
		e.emitInst(&e.fnBody, OpGroupNonUniformAll, spvT, res, sgScope, args[0])
	case gpuir.WaveAny:
		e.emitInst(&e.fnBody, OpGroupNonUniformAny, spvT, res, sgScope, args[0])
	case gpuir.WaveAllEqualU32:
		e.emitInst(&e.fnBody, OpGroupNonUniformAllEqual, spvT, res, sgScope, args[0])
	case gpuir.WaveBallot:
		e.emitInst(&e.fnBody, OpGroupNonUniformBallot, spvT, res, sgScope, args[0])
	case gpuir.WaveBallotCount:
		bal := args[0]
		if ex.Args[0].Type == tt.Bool {
			bal = e.allocID()
			e.emitInst(&e.fnBody, OpGroupNonUniformBallot, e.localType(tt.Vec(tt.U32, 4)), bal, sgScope, args[0])
		}
		e.emitInst(&e.fnBody, OpGroupNonUniformBallotBitCount, spvT, res, sgScope, GroupOpReduce, bal)
	case gpuir.WaveBallotFindLsb:
		e.emitInst(&e.fnBody, OpGroupNonUniformBallotFindLSB, spvT, res, sgScope, args[0])
	case gpuir.WavePrefixCountBits:
		bal := e.allocID()
		e.emitInst(&e.fnBody, OpGroupNonUniformBallot, e.localType(tt.Vec(tt.U32, 4)), bal, sgScope, args[0])
		e.emitInst(&e.fnBody, OpGroupNonUniformBallotBitCount, spvT, res, sgScope, GroupOpExclusiveScan, bal)
	case gpuir.WaveBroadcastFirst:
		e.emitInst(&e.fnBody, OpGroupNonUniformBroadcastFirst, spvT, res, sgScope, args[0])
	case gpuir.WaveBroadcast:
		if len(ex.Args) >= 2 && ex.Args[1].Kind == gpuir.ExConst {
			e.emitInst(&e.fnBody, OpGroupNonUniformBroadcast, spvT, res, sgScope, args[0], args[1])
		} else {
			e.requireCap(CapGroupNonUniformShuffle)
			e.emitInst(&e.fnBody, OpGroupNonUniformShuffle, spvT, res, sgScope, args[0], args[1])
		}
	case gpuir.WaveAdd:
		op := OpGroupNonUniformIAdd
		if tt.IsFloat(ex.Type) {
			op = OpGroupNonUniformFAdd
		}
		e.emitInst(&e.fnBody, op, spvT, res, sgScope, GroupOpReduce, args[0])
	case gpuir.WavePrefixAdd:
		op := OpGroupNonUniformIAdd
		if tt.IsFloat(ex.Type) {
			op = OpGroupNonUniformFAdd
		}
		e.emitInst(&e.fnBody, op, spvT, res, sgScope, GroupOpExclusiveScan, args[0])
	case gpuir.WaveMin:
		op := OpGroupNonUniformUMin
		if tt.IsFloat(ex.Type) {
			op = OpGroupNonUniformFMin
		} else if tt.IsSignedInt(ex.Type) {
			op = OpGroupNonUniformSMin
		}
		e.emitInst(&e.fnBody, op, spvT, res, sgScope, GroupOpReduce, args[0])
	case gpuir.WaveMax:
		op := OpGroupNonUniformUMax
		if tt.IsFloat(ex.Type) {
			op = OpGroupNonUniformFMax
		} else if tt.IsSignedInt(ex.Type) {
			op = OpGroupNonUniformSMax
		}
		e.emitInst(&e.fnBody, op, spvT, res, sgScope, GroupOpReduce, args[0])
	case gpuir.WaveBitOr:
		e.emitInst(&e.fnBody, OpGroupNonUniformBitwiseOr, spvT, res, sgScope, GroupOpReduce, args[0])
	case gpuir.WaveBitAnd:
		e.emitInst(&e.fnBody, OpGroupNonUniformBitwiseAnd, spvT, res, sgScope, GroupOpReduce, args[0])
	case gpuir.WaveBitXor:
		e.emitInst(&e.fnBody, OpGroupNonUniformBitwiseXor, spvT, res, sgScope, GroupOpReduce, args[0])
	case gpuir.WaveShuffle:
		e.emitInst(&e.fnBody, OpGroupNonUniformShuffle, spvT, res, sgScope, args[0], args[1])
	case gpuir.WaveShuffleXor:
		e.emitInst(&e.fnBody, OpGroupNonUniformShuffleXor, spvT, res, sgScope, args[0], args[1])
	case gpuir.WaveShuffleDown:
		e.emitInst(&e.fnBody, OpGroupNonUniformShuffleDown, spvT, res, sgScope, args[0], args[1])
	case gpuir.WaveShuffleUp:
		e.emitInst(&e.fnBody, OpGroupNonUniformShuffleUp, spvT, res, sgScope, args[0], args[1])
	case gpuir.WaveQuadSwapX:
		e.emitInst(&e.fnBody, OpGroupNonUniformQuadSwap, spvT, res, sgScope, args[0], e.constU32(0))
	case gpuir.WaveQuadSwapY:
		e.emitInst(&e.fnBody, OpGroupNonUniformQuadSwap, spvT, res, sgScope, args[0], e.constU32(1))
	case gpuir.WaveQuadSwapDiag:
		e.emitInst(&e.fnBody, OpGroupNonUniformQuadSwap, spvT, res, sgScope, args[0], e.constU32(2))
	}
	return res
}

func (e *emitter) emitRayQueryGet(ex *gpuir.Expr, spvT uint32) uint32 {
	tt := e.m.Types
	rqPtr := e.curLocalVar[ex.Local]
	cand := e.constU32(IntersectionCandidate)
	comm := e.constU32(IntersectionCommitted)
	res := e.allocID()

	switch ex.RQOp {
	case gpuir.RQCandidateHit:
		it := e.allocID()
		e.emitInst(&e.fnBody, OpRayQueryGetIntersectionTypeKHR, e.localType(tt.U32), it, rqPtr, cand)
		// RayQueryCandidateIntersectionTriangleKHR == 0
		e.emitInst(&e.fnBody, OpIEqual, spvT, res, it, e.constU32(0))
	case gpuir.RQCandidateT:
		e.emitInst(&e.fnBody, OpRayQueryGetIntersectionTKHR, spvT, res, rqPtr, cand)
	case gpuir.RQCandidateInstance:
		e.emitInst(&e.fnBody, OpRayQueryGetIntersectionInstanceCustomIndexKHR, spvT, res, rqPtr, cand)
	case gpuir.RQCandidateInstanceIndex:
		e.emitInst(&e.fnBody, OpRayQueryGetIntersectionInstanceIdKHR, spvT, res, rqPtr, cand)
	case gpuir.RQCandidateGeometry:
		e.emitInst(&e.fnBody, OpRayQueryGetIntersectionGeometryIndexKHR, spvT, res, rqPtr, cand)
	case gpuir.RQCandidatePrimitive:
		e.emitInst(&e.fnBody, OpRayQueryGetIntersectionPrimitiveIndexKHR, spvT, res, rqPtr, cand)
	case gpuir.RQCandidateBarycentrics:
		e.emitInst(&e.fnBody, OpRayQueryGetIntersectionBarycentricsKHR, spvT, res, rqPtr, cand)
	case gpuir.RQCandidateFrontFace:
		e.emitInst(&e.fnBody, OpRayQueryGetIntersectionFrontFaceKHR, spvT, res, rqPtr, cand)
	case gpuir.RQCandidateObjectToWorld, gpuir.RQCandidateWorldToObject,
		gpuir.RQCommittedObjectToWorld, gpuir.RQCommittedWorldToObject:
		// SPIR-V returns mat4x3 (4 columns of vec3); transpose into Mat3x4f (3 rows of vec4).
		op := OpRayQueryGetIntersectionObjectToWorldKHR
		if ex.RQOp == gpuir.RQCommittedWorldToObject || ex.RQOp == gpuir.RQCandidateWorldToObject {
			op = OpRayQueryGetIntersectionWorldToObjectKHR
		}
		inter := comm
		if ex.RQOp == gpuir.RQCandidateObjectToWorld || ex.RQOp == gpuir.RQCandidateWorldToObject {
			inter = cand
		}
		m43 := e.allocID()
		e.emitInst(&e.fnBody, op, e.mat4x3F32Type(), m43, rqPtr, inter)
		v3Ty := e.localType(tt.Vec(tt.F32, 3))
		v4Ty := e.localType(tt.Vec(tt.F32, 4))
		f32Ty := e.localType(tt.F32)
		var cols [4]uint32
		for c := uint32(0); c < 4; c++ {
			cols[c] = e.allocID()
			e.emitInst(&e.fnBody, OpCompositeExtract, v3Ty, cols[c], m43, c)
		}
		var rows [3]uint32
		for r := uint32(0); r < 3; r++ {
			var elems [4]uint32
			for c := uint32(0); c < 4; c++ {
				elems[c] = e.allocID()
				e.emitInst(&e.fnBody, OpCompositeExtract, f32Ty, elems[c], cols[c], r)
			}
			rows[r] = e.allocID()
			e.emitInst(&e.fnBody, OpCompositeConstruct, v4Ty, rows[r], elems[0], elems[1], elems[2], elems[3])
		}
		e.emitInst(&e.fnBody, OpCompositeConstruct, spvT, res, rows[0], rows[1], rows[2])
	case gpuir.RQCommittedHit:
		it := e.allocID()
		e.emitInst(&e.fnBody, OpRayQueryGetIntersectionTypeKHR, e.localType(tt.U32), it, rqPtr, comm)
		// RayQueryCommittedIntersectionTriangleKHR == 1
		e.emitInst(&e.fnBody, OpIEqual, spvT, res, it, e.constU32(1))
	case gpuir.RQCommittedT:
		e.emitInst(&e.fnBody, OpRayQueryGetIntersectionTKHR, spvT, res, rqPtr, comm)
	case gpuir.RQCommittedInstance:
		e.emitInst(&e.fnBody, OpRayQueryGetIntersectionInstanceCustomIndexKHR, spvT, res, rqPtr, comm)
	case gpuir.RQCommittedInstanceIndex:
		e.emitInst(&e.fnBody, OpRayQueryGetIntersectionInstanceIdKHR, spvT, res, rqPtr, comm)
	case gpuir.RQCommittedGeometry:
		e.emitInst(&e.fnBody, OpRayQueryGetIntersectionGeometryIndexKHR, spvT, res, rqPtr, comm)
	case gpuir.RQCommittedPrimitive:
		e.emitInst(&e.fnBody, OpRayQueryGetIntersectionPrimitiveIndexKHR, spvT, res, rqPtr, comm)
	case gpuir.RQCommittedBarycentrics:
		e.emitInst(&e.fnBody, OpRayQueryGetIntersectionBarycentricsKHR, spvT, res, rqPtr, comm)
	case gpuir.RQCommittedFrontFace:
		e.emitInst(&e.fnBody, OpRayQueryGetIntersectionFrontFaceKHR, spvT, res, rqPtr, comm)
	}
	return res
}
