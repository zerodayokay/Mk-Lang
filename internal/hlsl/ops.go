// Why: HLSL 2021 math/pack/bit intrinsics, texture sampling/load/dimensions,
// SM 6.0 wave intrinsics, and SM 6.5 inline RayQuery getters form a clean leaf
// module separate from structural HLSL emission.
//
// What: emitter.mathStr, texStr, waveStr, and rayQueryStr.
//
// How: renders each GPUIR intrinsic to standard HLSL SM 6.0 / 6.2 / 6.5
// expressions matching SPIR-V 1.6 semantics.

package hlsl

import (
	"fmt"
	"sort"
	"strings"

	"mk/internal/diag"
	"mk/internal/gpuir"
)

func (e *emitter) mathStr(ex *gpuir.Expr) string {
	args := make([]string, len(ex.Args))
	for i, a := range ex.Args {
		args[i] = e.exprStr(a)
	}
	switch ex.MathOp {
	case gpuir.MathAbs:
		return fmt.Sprintf("abs(%s)", args[0])
	case gpuir.MathMin:
		return fmt.Sprintf("min(%s, %s)", args[0], args[1])
	case gpuir.MathMax:
		return fmt.Sprintf("max(%s, %s)", args[0], args[1])
	case gpuir.MathClamp:
		return fmt.Sprintf("clamp(%s, %s, %s)", args[0], args[1], args[2])
	case gpuir.MathMix:
		return fmt.Sprintf("lerp(%s, %s, %s)", args[0], args[1], args[2])
	case gpuir.MathStep:
		return fmt.Sprintf("step(%s, %s)", args[0], args[1])
	case gpuir.MathSmoothStep:
		return fmt.Sprintf("smoothstep(%s, %s, %s)", args[0], args[1], args[2])
	case gpuir.MathSign:
		return fmt.Sprintf("((%s)sign(%s))", e.typeName(ex.Type), args[0])
	case gpuir.MathFloor:
		return fmt.Sprintf("floor(%s)", args[0])
	case gpuir.MathCeil:
		return fmt.Sprintf("ceil(%s)", args[0])
	case gpuir.MathTrunc:
		return fmt.Sprintf("trunc(%s)", args[0])
	case gpuir.MathRoundEven:
		return fmt.Sprintf("round(%s)", args[0])
	case gpuir.MathFract:
		return fmt.Sprintf("frac(%s)", args[0])
	case gpuir.MathSqrt:
		return fmt.Sprintf("sqrt(%s)", args[0])
	case gpuir.MathInvSqrt:
		return fmt.Sprintf("rsqrt(%s)", args[0])
	case gpuir.MathFma:
		if ex.Precise {
			e.usedHelper["pfma"] = true
			return fmt.Sprintf("_mk_pfma(%s, %s, %s)", args[0], args[1], args[2])
		}
		return fmt.Sprintf("mad(%s, %s, %s)", args[0], args[1], args[2])
	case gpuir.MathPow:
		return fmt.Sprintf("pow(%s, %s)", args[0], args[1])
	case gpuir.MathExp:
		return fmt.Sprintf("exp(%s)", args[0])
	case gpuir.MathExp2:
		return fmt.Sprintf("exp2(%s)", args[0])
	case gpuir.MathLog:
		return fmt.Sprintf("log(%s)", args[0])
	case gpuir.MathLog2:
		return fmt.Sprintf("log2(%s)", args[0])
	case gpuir.MathSin:
		return fmt.Sprintf("sin(%s)", args[0])
	case gpuir.MathCos:
		return fmt.Sprintf("cos(%s)", args[0])
	case gpuir.MathTan:
		return fmt.Sprintf("tan(%s)", args[0])
	case gpuir.MathAsin:
		return fmt.Sprintf("asin(%s)", args[0])
	case gpuir.MathAcos:
		return fmt.Sprintf("acos(%s)", args[0])
	case gpuir.MathAtan:
		return fmt.Sprintf("atan(%s)", args[0])
	case gpuir.MathAtan2:
		return fmt.Sprintf("atan2(%s, %s)", args[0], args[1])
	case gpuir.MathSinh:
		return fmt.Sprintf("sinh(%s)", args[0])
	case gpuir.MathCosh:
		return fmt.Sprintf("cosh(%s)", args[0])
	case gpuir.MathTanh:
		return fmt.Sprintf("tanh(%s)", args[0])
	case gpuir.MathDot:
		return fmt.Sprintf("dot(%s, %s)", args[0], args[1])
	case gpuir.MathCross:
		return fmt.Sprintf("cross(%s, %s)", args[0], args[1])
	case gpuir.MathLength:
		return fmt.Sprintf("length(%s)", args[0])
	case gpuir.MathDistance:
		return fmt.Sprintf("distance(%s, %s)", args[0], args[1])
	case gpuir.MathNormalize:
		return fmt.Sprintf("normalize(%s)", args[0])
	case gpuir.MathReflect:
		return fmt.Sprintf("reflect(%s, %s)", args[0], args[1])
	case gpuir.MathRefract:
		return fmt.Sprintf("refract(%s, %s, %s)", args[0], args[1], args[2])
	case gpuir.MathFaceForward:
		return fmt.Sprintf("faceforward(%s, %s, %s)", args[0], args[1], args[2])
	case gpuir.MathIsNan:
		return fmt.Sprintf("((asuint(%s) << 1u) > 0xFF000000u)", args[0])
	case gpuir.MathIsInf:
		return fmt.Sprintf("((asuint(%s) << 1u) == 0xFF000000u)", args[0])
	case gpuir.MathIsFinite:
		return fmt.Sprintf("((asuint(%s) << 1u) < 0xFF000000u)", args[0])
	case gpuir.MathCountOnes:
		return fmt.Sprintf("countbits(%s)", args[0])
	case gpuir.MathReverseBits:
		return fmt.Sprintf("reversebits(%s)", args[0])
	case gpuir.MathFirstBitHigh:
		return fmt.Sprintf("firstbithigh(%s)", args[0])
	case gpuir.MathFirstBitLow:
		return fmt.Sprintf("firstbitlow(%s)", args[0])
	case gpuir.MathLeadingZeros:
		e.usedHelper["clz"] = true
		return fmt.Sprintf("_mk_clz(%s)", args[0])
	case gpuir.MathTrailingZeros:
		e.usedHelper["ctz"] = true
		return fmt.Sprintf("_mk_ctz(%s)", args[0])
	case gpuir.MathPackHalf2x16:
		return fmt.Sprintf("(f32tof16((%s).x) | (f32tof16((%s).y) << 16u))", args[0], args[0])
	case gpuir.MathUnpackHalf2x16:
		return fmt.Sprintf("float2(f16tof32((%s) & 0xFFFFu), f16tof32((%s) >> 16u))", args[0], args[0])
	case gpuir.MathF32ToF16Bits:
		return fmt.Sprintf("f32tof16(%s)", args[0])
	case gpuir.MathF16BitsToF32:
		return fmt.Sprintf("f16tof32(%s)", args[0])
	case gpuir.MathUnpackUnorm2x16:
		e.usedHelper["unpack_unorm2x16"] = true
		return fmt.Sprintf("_mk_unpack_unorm2x16(%s)", args[0])
	case gpuir.MathUnpackSnorm2x16:
		e.usedHelper["unpack_snorm2x16"] = true
		return fmt.Sprintf("_mk_unpack_snorm2x16(%s)", args[0])
	case gpuir.MathUnpackUnorm4x8:
		e.usedHelper["unpack_unorm4x8"] = true
		return fmt.Sprintf("_mk_unpack_unorm4x8(%s)", args[0])
	case gpuir.MathUnpackSnorm4x8:
		e.usedHelper["unpack_snorm4x8"] = true
		return fmt.Sprintf("_mk_unpack_snorm4x8(%s)", args[0])
	case gpuir.MathDpdx:
		return fmt.Sprintf("ddx(%s)", args[0])
	case gpuir.MathDpdy:
		return fmt.Sprintf("ddy(%s)", args[0])
	case gpuir.MathFwidth:
		return fmt.Sprintf("fwidth(%s)", args[0])
	case gpuir.MathDpdxFine:
		return fmt.Sprintf("ddx_fine(%s)", args[0])
	case gpuir.MathDpdyFine:
		return fmt.Sprintf("ddy_fine(%s)", args[0])
	case gpuir.MathFwidthFine:
		return fmt.Sprintf("(abs(ddx_fine(%s)) + abs(ddy_fine(%s)))", args[0], args[0])
	case gpuir.MathDpdxCoarse:
		return fmt.Sprintf("ddx_coarse(%s)", args[0])
	case gpuir.MathDpdyCoarse:
		return fmt.Sprintf("ddy_coarse(%s)", args[0])
	case gpuir.MathFwidthCoarse:
		return fmt.Sprintf("(abs(ddx_coarse(%s)) + abs(ddy_coarse(%s)))", args[0], args[0])
	case gpuir.MathVecAll:
		return fmt.Sprintf("all(%s)", args[0])
	case gpuir.MathVecAny:
		return fmt.Sprintf("any(%s)", args[0])
	}
	return "0"
}

func (e *emitter) texStr(ex *gpuir.Expr) string {
	b := e.m.Bindings[ex.Target]
	tb := fmt.Sprintf("_b%d", ex.Target)
	sb := fmt.Sprintf("_b%d", ex.Sampler)
	args := make([]string, len(ex.Args))
	for i, a := range ex.Args {
		args[i] = e.exprStr(a)
	}
	switch ex.TexOp {
	case gpuir.TexDimensions, gpuir.StorageTexDimensions:
		return fmt.Sprintf("_dim_b%d()", ex.Target)
	case gpuir.StorageTexLoad:
		coord := args[0]
		if len(args) == 2 {
			coord = fmt.Sprintf("int3(%s, %s)", args[0], args[1])
		}
		var raw string
		if b.Kind == gpuir.BindStorageTexRO {
			if b.Dim == gpuir.Dim3D || b.Dim == gpuir.Dim2DArray {
				raw = fmt.Sprintf("%s.Load(int4(%s, 0))", tb, coord)
			} else {
				raw = fmt.Sprintf("%s.Load(int3(%s, 0))", tb, coord)
			}
		} else {
			raw = fmt.Sprintf("%s[%s]", tb, coord)
		}
		switch b.StorageFmt {
		case gpuir.FmtR32Float:
			return fmt.Sprintf("float4(%s, 0.0f, 0.0f, 1.0f)", raw)
		case gpuir.FmtR32Uint:
			return fmt.Sprintf("uint4(%s, 0u, 0u, 1u)", raw)
		case gpuir.FmtR32Sint:
			return fmt.Sprintf("int4(%s, 0, 0, 1)", raw)
		case gpuir.FmtRg32Float:
			return fmt.Sprintf("float4(%s, 0.0f, 1.0f)", raw)
		case gpuir.FmtRg32Uint:
			return fmt.Sprintf("uint4(%s, 0u, 1u)", raw)
		}
		return raw
	case gpuir.TexLoad:
		if b.Dim == gpuir.Dim2DArray {
			return fmt.Sprintf("%s.Load(int4(%s, %s, %s))", tb, args[0], args[1], args[2])
		}
		if b.Dim == gpuir.Dim3D {
			return fmt.Sprintf("%s.Load(int4(%s, %s))", tb, args[0], args[1])
		}
		return fmt.Sprintf("%s.Load(int3(%s, %s))", tb, args[0], args[1])
	case gpuir.TexLoadMS:
		return fmt.Sprintf("%s.Load(%s, %s)", tb, args[0], args[1])
	case gpuir.TexSample:
		if b.Dim == gpuir.Dim2DArray {
			return fmt.Sprintf("%s.Sample(%s, float3(%s, (float)(%s)))", tb, sb, args[0], args[1])
		}
		return fmt.Sprintf("%s.Sample(%s, %s)", tb, sb, args[0])
	case gpuir.TexSampleBias:
		return fmt.Sprintf("%s.SampleBias(%s, %s, %s)", tb, sb, args[0], args[1])
	case gpuir.TexSampleLevel:
		if b.Dim == gpuir.Dim2DArray {
			return fmt.Sprintf("%s.SampleLevel(%s, float3(%s, (float)(%s)), %s)", tb, sb, args[0], args[1], args[2])
		}
		if b.Dim == gpuir.DimCubeArray {
			return fmt.Sprintf("%s.SampleLevel(%s, float4(%s, (float)(%s)), %s)", tb, sb, args[0], args[1], args[2])
		}
		return fmt.Sprintf("%s.SampleLevel(%s, %s, %s)", tb, sb, args[0], args[1])
	case gpuir.TexSampleGrad:
		return fmt.Sprintf("%s.SampleGrad(%s, %s, %s, %s)", tb, sb, args[0], args[1], args[2])
	case gpuir.TexSampleCmp:
		return fmt.Sprintf("%s.SampleCmp(%s, %s, %s)", tb, sb, args[0], args[1])
	case gpuir.TexSampleCmpLevelZero:
		if b.Dim == gpuir.Dim2DArray {
			return fmt.Sprintf("%s.SampleCmpLevelZero(%s, float3(%s, (float)(%s)), %s)", tb, sb, args[0], args[1], args[2])
		}
		return fmt.Sprintf("%s.SampleCmpLevelZero(%s, %s, %s)", tb, sb, args[0], args[1])
	}
	return "0"
}

func (e *emitter) waveStr(ex *gpuir.Expr) string {
	args := make([]string, len(ex.Args))
	for i, a := range ex.Args {
		args[i] = e.exprStr(a)
	}
	switch ex.WaveOp {
	case gpuir.WaveSize:
		return "WaveGetLaneCount()"
	case gpuir.WaveLaneIndex:
		return "WaveGetLaneIndex()"
	case gpuir.WaveIsFirst:
		return "WaveIsFirstLane()"
	case gpuir.WaveSubgroupId:
		return "_mk_subgroup_id"
	case gpuir.WaveNumSubgroups:
		return "_mk_num_subgroups"
	case gpuir.WaveAll:
		return fmt.Sprintf("WaveActiveAllTrue(%s)", args[0])
	case gpuir.WaveAny:
		return fmt.Sprintf("WaveActiveAnyTrue(%s)", args[0])
	case gpuir.WaveAllEqualU32:
		return fmt.Sprintf("WaveActiveAllEqual(%s)", args[0])
	case gpuir.WaveBallot:
		return fmt.Sprintf("WaveActiveBallot(%s)", args[0])
	case gpuir.WaveBallotCount:
		if ex.Args[0].Type == e.m.Types.Bool {
			return fmt.Sprintf("WaveActiveCountBits(%s)", args[0])
		}
		e.usedHelper["ballot_count"] = true
		return fmt.Sprintf("_mk_ballot_count(%s)", args[0])
	case gpuir.WaveBallotFindLsb:
		e.usedHelper["ballot_lsb"] = true
		return fmt.Sprintf("_mk_ballot_lsb(%s)", args[0])
	case gpuir.WavePrefixCountBits:
		return fmt.Sprintf("WavePrefixCountBits(%s)", args[0])
	case gpuir.WaveBroadcastFirst:
		return fmt.Sprintf("WaveReadLaneFirst(%s)", args[0])
	case gpuir.WaveBroadcast:
		return fmt.Sprintf("WaveReadLaneAt(%s, %s)", args[0], args[1])
	case gpuir.WaveAdd:
		return fmt.Sprintf("WaveActiveSum(%s)", args[0])
	case gpuir.WaveMin:
		return fmt.Sprintf("WaveActiveMin(%s)", args[0])
	case gpuir.WaveMax:
		return fmt.Sprintf("WaveActiveMax(%s)", args[0])
	case gpuir.WavePrefixAdd:
		return fmt.Sprintf("WavePrefixSum(%s)", args[0])
	case gpuir.WaveBitOr:
		return fmt.Sprintf("WaveActiveBitOr(%s)", args[0])
	case gpuir.WaveBitAnd:
		return fmt.Sprintf("WaveActiveBitAnd(%s)", args[0])
	case gpuir.WaveBitXor:
		return fmt.Sprintf("WaveActiveBitXor(%s)", args[0])
	case gpuir.WaveShuffle:
		return fmt.Sprintf("WaveReadLaneAt(%s, %s)", args[0], args[1])
	case gpuir.WaveShuffleXor:
		return fmt.Sprintf("WaveReadLaneAt(%s, WaveGetLaneIndex() ^ (%s))", args[0], args[1])
	case gpuir.WaveShuffleDown:
		return fmt.Sprintf("WaveReadLaneAt(%s, WaveGetLaneIndex() + (%s))", args[0], args[1])
	case gpuir.WaveShuffleUp:
		return fmt.Sprintf("WaveReadLaneAt(%s, WaveGetLaneIndex() - (%s))", args[0], args[1])
	case gpuir.WaveQuadSwapX:
		return fmt.Sprintf("QuadReadAcrossX(%s)", args[0])
	case gpuir.WaveQuadSwapY:
		return fmt.Sprintf("QuadReadAcrossY(%s)", args[0])
	case gpuir.WaveQuadSwapDiag:
		return fmt.Sprintf("QuadReadAcrossDiagonal(%s)", args[0])
	}
	return "0"
}

func (e *emitter) rayQueryStr(ex *gpuir.Expr) string {
	rq := fmt.Sprintf("l%d", ex.Local)
	switch ex.RQOp {
	case gpuir.RQCandidateHit:
		return fmt.Sprintf("(%s.CandidateType() == CANDIDATE_NON_OPAQUE_TRIANGLE)", rq)
	case gpuir.RQCandidateT:
		return fmt.Sprintf("%s.CandidateTriangleRayT()", rq)
	case gpuir.RQCandidateInstance:
		return fmt.Sprintf("%s.CandidateInstanceID()", rq)
	case gpuir.RQCandidateInstanceIndex:
		return fmt.Sprintf("%s.CandidateInstanceIndex()", rq)
	case gpuir.RQCandidateGeometry:
		return fmt.Sprintf("%s.CandidateGeometryIndex()", rq)
	case gpuir.RQCandidatePrimitive:
		return fmt.Sprintf("%s.CandidatePrimitiveIndex()", rq)
	case gpuir.RQCandidateBarycentrics:
		return fmt.Sprintf("%s.CandidateTriangleBarycentrics()", rq)
	case gpuir.RQCandidateFrontFace:
		return fmt.Sprintf("%s.CandidateTriangleFrontFace()", rq)
	case gpuir.RQCandidateObjectToWorld:
		ctor := e.ensureCtor(ex.Type)
		return fmt.Sprintf("%s(%s.CandidateObjectToWorld3x4()[0], %s.CandidateObjectToWorld3x4()[1], %s.CandidateObjectToWorld3x4()[2])", ctor, rq, rq, rq)
	case gpuir.RQCandidateWorldToObject:
		ctor := e.ensureCtor(ex.Type)
		return fmt.Sprintf("%s(%s.CandidateWorldToObject3x4()[0], %s.CandidateWorldToObject3x4()[1], %s.CandidateWorldToObject3x4()[2])", ctor, rq, rq, rq)
	case gpuir.RQCommittedHit:
		return fmt.Sprintf("(%s.CommittedStatus() == COMMITTED_TRIANGLE_HIT)", rq)
	case gpuir.RQCommittedT:
		return fmt.Sprintf("%s.CommittedRayT()", rq)
	case gpuir.RQCommittedInstance:
		return fmt.Sprintf("%s.CommittedInstanceID()", rq)
	case gpuir.RQCommittedInstanceIndex:
		return fmt.Sprintf("%s.CommittedInstanceIndex()", rq)
	case gpuir.RQCommittedGeometry:
		return fmt.Sprintf("%s.CommittedGeometryIndex()", rq)
	case gpuir.RQCommittedPrimitive:
		return fmt.Sprintf("%s.CommittedPrimitiveIndex()", rq)
	case gpuir.RQCommittedBarycentrics:
		return fmt.Sprintf("%s.CommittedTriangleBarycentrics()", rq)
	case gpuir.RQCommittedFrontFace:
		return fmt.Sprintf("%s.CommittedTriangleFrontFace()", rq)
	case gpuir.RQCommittedObjectToWorld:
		ctor := e.ensureCtor(ex.Type)
		return fmt.Sprintf("%s(%s.CommittedObjectToWorld3x4()[0], %s.CommittedObjectToWorld3x4()[1], %s.CommittedObjectToWorld3x4()[2])", ctor, rq, rq, rq)
	case gpuir.RQCommittedWorldToObject:
		ctor := e.ensureCtor(ex.Type)
		return fmt.Sprintf("%s(%s.CommittedWorldToObject3x4()[0], %s.CommittedWorldToObject3x4()[1], %s.CommittedWorldToObject3x4()[2])", ctor, rq, rq, rq)
	}
	return "0"
}

func moduleUsesSubgroupId(m *gpuir.Module) bool {
	if m.Stage != gpuir.StageCompute {
		return false
	}
	found := false
	var walkExpr func(*gpuir.Expr)
	walkExpr = func(e *gpuir.Expr) {
		if e == nil || found {
			return
		}
		if e.Kind == gpuir.ExWaveOp && (e.WaveOp == gpuir.WaveSubgroupId || e.WaveOp == gpuir.WaveNumSubgroups) {
			found = true
			return
		}
		walkExpr(e.A)
		walkExpr(e.B)
		walkExpr(e.C)
		walkExpr(e.D)
		for _, a := range e.Args {
			walkExpr(a)
		}
	}
	var walkStmts func([]gpuir.Stmt)
	walkStmts = func(stmts []gpuir.Stmt) {
		for i := range stmts {
			if found {
				return
			}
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
			walkStmts(st.Then)
			walkStmts(st.Else)
			for ci := range st.Cases {
				walkStmts(st.Cases[ci].Body)
			}
			walkStmts(st.Default)
			walkStmts(st.Body)
		}
	}
	for _, fn := range m.Funcs {
		walkStmts(fn.Body)
	}
	return found
}

func canonicalStageIOOrder(ios []gpuir.StageIO) []int {
	order := make([]int, len(ios))
	for i := range ios {
		order[i] = i
	}
	rank := func(io gpuir.StageIO) int {
		if io.Builtin == gpuir.BuiltinNone {
			return 0
		}
		if io.Builtin == gpuir.BuiltinPosition || io.Builtin == gpuir.BuiltinFragCoord {
			return 1
		}
		return 2
	}
	sort.SliceStable(order, func(a, b int) bool {
		ia, ib := ios[order[a]], ios[order[b]]
		ra, rb := rank(ia), rank(ib)
		if ra != rb {
			return ra < rb
		}
		if ra == 0 && ia.Location != ib.Location {
			return ia.Location < ib.Location
		}
		return order[a] < order[b]
	})
	return order
}

// tryDirectUniformOrImm emits direct `_bN.fK.e[i]` / `_mk_imm.fK` chains
// without copying a whole ConstantBuffer struct into a temporary.
func (e *emitter) tryDirectUniformOrImm(ex *gpuir.Expr) (string, bool) {
	var chain []*gpuir.Expr
	cur := ex
	for cur != nil && (cur.Kind == gpuir.ExField || cur.Kind == gpuir.ExIndex) {
		chain = append(chain, cur)
		cur = cur.A
	}
	if cur == nil || (cur.Kind != gpuir.ExUniformLoad && cur.Kind != gpuir.ExImmediateLoad) {
		return "", false
	}
	for i, j := 0, len(chain)-1; i < j; i, j = i+1, j-1 {
		chain[i], chain[j] = chain[j], chain[i]
	}
	tt := e.m.Types
	var sb strings.Builder
	if cur.Kind == gpuir.ExUniformLoad {
		b := e.m.Bindings[cur.Target]
		fmt.Fprintf(&sb, "_b%d", cur.Target)
		if tt.Get(b.ElemType).Kind != gpuir.TyStruct {
			sb.WriteString(".v")
		}
	} else {
		sb.WriteString("_mk_imm")
		if tt.Get(e.m.Immediate.Type).Kind != gpuir.TyStruct {
			sb.WriteString(".v")
		}
	}
	for _, step := range chain {
		pt := tt.Get(step.A.Type)
		if step.Kind == gpuir.ExField {
			switch pt.Kind {
			case gpuir.TyVec:
				sb.WriteString("." + vecComp(step.Field))
			case gpuir.TyArray:
				fmt.Fprintf(&sb, ".e[%d]", step.Field)
			case gpuir.TyStruct:
				fmt.Fprintf(&sb, ".f%d", step.Field)
			default:
				return "", false
			}
		} else {
			if pt.Kind == gpuir.TyVec {
				fmt.Fprintf(&sb, "[%s]", e.exprStr(step.B))
			} else if pt.Kind == gpuir.TyArray {
				fmt.Fprintf(&sb, ".e[%s]", e.exprStr(step.B))
			} else {
				return "", false
			}
		}
	}
	return sb.String(), true
}

func (e *emitter) writeHelpers(w *strings.Builder) {
	if e.usedHelper["padd"] {
		w.WriteString("static precise float _mk_padd(float a, float b) { precise float r = a + b; return r; }\n")
	}
	if e.usedHelper["psub"] {
		w.WriteString("static precise float _mk_psub(float a, float b) { precise float r = a - b; return r; }\n")
	}
	if e.usedHelper["pmul"] {
		w.WriteString("static precise float _mk_pmul(float a, float b) { precise float r = a * b; return r; }\n")
	}
	if e.usedHelper["pdiv"] {
		w.WriteString("static precise float _mk_pdiv(float a, float b) { precise float r = a / b; return r; }\n")
	}
	if e.usedHelper["pfma"] {
		w.WriteString(hlslPreciseFmaHelper)
	}
	if e.usedHelper["unpack_unorm2x16"] {
		w.WriteString("static float2 _mk_unpack_unorm2x16(uint p) { return float2(p & 0xFFFFu, p >> 16u) / 65535.0f; }\n")
	}
	if e.usedHelper["unpack_snorm2x16"] {
		w.WriteString("static float2 _mk_unpack_snorm2x16(uint p) { int x = (int)(p << 16u) >> 16; int y = (int)p >> 16; return clamp(float2(x, y) / 32767.0f, -1.0f, 1.0f); }\n")
	}
	if e.usedHelper["unpack_unorm4x8"] {
		w.WriteString("static float4 _mk_unpack_unorm4x8(uint p) { return float4(p & 0xFFu, (p >> 8u) & 0xFFu, (p >> 16u) & 0xFFu, p >> 24u) / 255.0f; }\n")
	}
	if e.usedHelper["unpack_snorm4x8"] {
		w.WriteString("static float4 _mk_unpack_snorm4x8(uint p) { int x = (int)(p<<24u)>>24; int y = (int)(p<<16u)>>24; int z = (int)(p<<8u)>>24; int w = (int)p>>24; return clamp(float4(x,y,z,w)/127.0f, -1.0f, 1.0f); }\n")
	}
	if e.usedHelper["clz"] {
		w.WriteString("static uint _mk_clz(uint x) { return (x == 0u) ? 32u : (31u - firstbithigh(x)); }\n")
	}
	if e.usedHelper["ctz"] {
		w.WriteString("static uint _mk_ctz(uint x) { return (x == 0u) ? 32u : firstbitlow(x); }\n")
	}
	if e.usedHelper["ballot_count"] || e.usedHelper["ballot_lsb"] {
		w.WriteString("static uint4 _mk_ballot_mask(uint4 m) { uint n = WaveGetLaneCount(); uint4 mask = uint4(n >= 32u ? 0xFFFFFFFFu : ((1u << (n & 31u)) - 1u), n >= 64u ? 0xFFFFFFFFu : (n > 32u ? ((1u << ((n - 32u) & 31u)) - 1u) : 0u), n >= 96u ? 0xFFFFFFFFu : (n > 64u ? ((1u << ((n - 64u) & 31u)) - 1u) : 0u), n >= 128u ? 0xFFFFFFFFu : (n > 96u ? ((1u << ((n - 96u) & 31u)) - 1u) : 0u)); return m & mask; }\n")
	}
	if e.usedHelper["ballot_count"] {
		w.WriteString("static uint _mk_ballot_count(uint4 m) { m = _mk_ballot_mask(m); return countbits(m.x) + countbits(m.y) + countbits(m.z) + countbits(m.w); }\n")
	}
	if e.usedHelper["ballot_lsb"] {
		w.WriteString("static uint _mk_ballot_lsb(uint4 m) { m = _mk_ballot_mask(m); if (m.x != 0u) return firstbitlow(m.x); if (m.y != 0u) return 32u + firstbitlow(m.y); if (m.z != 0u) return 64u + firstbitlow(m.z); if (m.w != 0u) return 96u + firstbitlow(m.w); return 0xFFFFFFFFu; }\n")
	}
}

func typeContainsF16(tt *gpuir.TypeTable, tid gpuir.TypeID) bool {
	if tt == nil {
		return false
	}
	t := tt.Get(tid)
	switch t.Kind {
	case gpuir.TyF16:
		return true
	case gpuir.TyVec, gpuir.TyArray:
		return typeContainsF16(tt, t.Elem)
	case gpuir.TyStruct:
		for _, f := range t.Fields {
			if typeContainsF16(tt, f.Type) {
				return true
			}
		}
	}
	return false
}

func moduleHasF16(m *gpuir.Module) bool {
	tt := m.Types
	if tt == nil {
		return false
	}
	for _, b := range m.Bindings {
		if (b.Kind == gpuir.BindUniform || b.Kind == gpuir.BindDynamicUniform || b.Kind == gpuir.BindStorageRO || b.Kind == gpuir.BindStorageRW) && typeContainsF16(tt, b.ElemType) {
			return true
		}
	}
	if m.Immediate != nil && typeContainsF16(tt, m.Immediate.Type) {
		return true
	}
	for _, w := range m.Workgroups {
		if typeContainsF16(tt, w.Type) {
			return true
		}
	}
	for _, pv := range m.Privates {
		if typeContainsF16(tt, pv.Type) {
			return true
		}
	}
	for _, in := range m.Inputs {
		if typeContainsF16(tt, in.Type) {
			return true
		}
	}
	for _, out := range m.Outputs {
		if typeContainsF16(tt, out.Type) {
			return true
		}
	}
	for _, fn := range m.Funcs {
		if typeContainsF16(tt, fn.RetType) {
			return true
		}
		for _, l := range fn.Locals {
			if typeContainsF16(tt, l.Type) {
				return true
			}
		}
	}
	return false
}

// hlslPreciseFmaHelper implements guaranteed single-rounding IEEE-754 binary32
// fmaf(a, b, c) (round-to-nearest-even) using pure 32-bit uint/int arithmetic.
// Zero double or uint64 types are used so it works on SM 6.0 and WARP without
// DoublePrecisionFloatShaderOps and is immune to GPU FTZ/DAZ or contraction.
const hlslPreciseFmaHelper = `static uint2 _mk_shl64(uint2 v, uint n) {
    if (n == 0u) return v;
    if (n >= 32u) return uint2(v.y << (n - 32u), 0u);
    return uint2((v.x << n) | (v.y >> (32u - n)), v.y << n);
}
static uint2 _mk_shr64_sticky(uint2 v, uint n) {
    if (n == 0u) return v;
    if (n >= 64u) return uint2(0u, ((v.x | v.y) != 0u) ? 1u : 0u);
    if (n >= 32u) {
        uint k = n - 32u;
        uint lost = v.y | ((k == 0u) ? 0u : (v.x & ((1u << k) - 1u)));
        return uint2(0u, (v.x >> k) | ((lost != 0u) ? 1u : 0u));
    }
    uint lost = v.y & ((1u << n) - 1u);
    return uint2(v.x >> n, (v.y >> n) | (v.x << (32u - n)) | ((lost != 0u) ? 1u : 0u));
}
static float _mk_pfma(float a, float b, float c) {
    uint ba = asuint(a), bb = asuint(b), bc = asuint(c);
    uint sa = ba >> 31u, sb = bb >> 31u, sc = bc >> 31u;
    uint ea = (ba >> 23u) & 0xFFu, eb = (bb >> 23u) & 0xFFu, ec = (bc >> 23u) & 0xFFu;
    uint ma = ba & 0x7FFFFFu, mb = bb & 0x7FFFFFu, mc = bc & 0x7FFFFFu;
    if ((ea == 0xFFu && ma != 0u) || (eb == 0xFFu && mb != 0u) || (ec == 0xFFu && mc != 0u)) {
        return asfloat(0x7FC00000u);
    }
    uint ps = sa ^ sb;
    bool az = (ea == 0u && ma == 0u);
    bool bz = (eb == 0u && mb == 0u);
    bool cz = (ec == 0u && mc == 0u);
    if (ea == 0xFFu || eb == 0xFFu) {
        if (az || bz) return asfloat(0x7FC00000u);
        if (ec == 0xFFu && ps != sc) return asfloat(0x7FC00000u);
        return asfloat((ps << 31u) | 0x7F800000u);
    }
    if (ec == 0xFFu) return asfloat((sc << 31u) | 0x7F800000u);
    if (az || bz) {
        if (cz) return asfloat((ps & sc) << 31u);
        return asfloat(bc);
    }
    int expa = 0, expb = 0;
    uint pa = 0u, pb = 0u;
    if (ea == 0u) {
        uint s = 23u - firstbithigh(ma);
        expa = 1 - (int)s;
        pa = ma << s;
    } else {
        expa = (int)ea;
        pa = ma | 0x800000u;
    }
    if (eb == 0u) {
        uint s = 23u - firstbithigh(mb);
        expb = 1 - (int)s;
        pb = mb << s;
    } else {
        expb = (int)eb;
        pb = mb | 0x800000u;
    }
    uint a0 = pa & 0xFFFFu, a1 = pa >> 16u;
    uint b0 = pb & 0xFFFFu, b1 = pb >> 16u;
    uint p00 = a0 * b0, p01 = a0 * b1, p10 = a1 * b0, p11 = a1 * b1;
    uint mid = p01 + p10 + (p00 >> 16u);
    uint plo = (p00 & 0xFFFFu) | (mid << 16u);
    uint phi = p11 + (mid >> 16u);
    int pe = expa + expb - 126;
    uint ph = 0u, pl = 0u;
    if ((phi & 0x8000u) != 0u) {
        ph = (phi << 15u) | (plo >> 17u);
        pl = plo << 15u;
    } else {
        ph = (phi << 16u) | (plo >> 16u);
        pl = plo << 16u;
        pe -= 1;
    }
    uint m = 0u;
    if (cz) {
        pe -= 1;
        m = ph | ((pl != 0u) ? 1u : 0u);
    } else {
        int ze = 0;
        uint mc24 = 0u;
        if (ec == 0u) {
            uint s = 23u - firstbithigh(mc);
            ze = 1 - (int)s;
            mc24 = mc << s;
        } else {
            ze = (int)ec;
            mc24 = mc | 0x800000u;
        }
        uint zs = sc;
        uint zh = mc24 << 7u;
        uint zl = 0u;
        if (pe < ze || (pe == ze && ph < zh)) {
            uint ts = ps; ps = zs; zs = ts;
            int te = pe; pe = ze; ze = te;
            uint th = ph; ph = zh; zh = th;
            uint tl = pl; pl = zl; zl = tl;
        }
        if (ps != zs && pe == ze && ph == zh && pl == zl) {
            return asfloat(0u);
        }
        uint2 za = _mk_shr64_sticky(uint2(zh, zl), (uint)(pe - ze));
        if (ps == zs) {
            uint lo = pl + za.y;
            uint carry = (lo < pl) ? 1u : 0u;
            uint hi = ph + za.x + carry;
            if ((hi >> 31u) == 0u) {
                pe -= 1;
                m = hi | ((lo != 0u) ? 1u : 0u);
            } else {
                m = (hi >> 1u) | (((hi & 1u) != 0u || lo != 0u) ? 1u : 0u);
            }
        } else {
            uint lo = pl - za.y;
            uint borrow = (pl < za.y) ? 1u : 0u;
            uint hi = ph - za.x - borrow;
            uint nz = (hi == 0u) ? (32u + (31u - firstbithigh(lo))) : (31u - firstbithigh(hi));
            pe -= (int)nz;
            uint2 n = _mk_shl64(uint2(hi, lo), nz - 1u);
            m = n.x | ((n.y != 0u) ? 1u : 0u);
        }
    }
    if (pe > 253 || (pe == 253 && ((m + 0x40u) >> 31u) == 1u)) {
        return asfloat((ps << 31u) | 0x7F800000u);
    }
    if (pe < 0) {
        uint n = (uint)(-pe);
        if (n >= 31u) {
            m = 1u;
        } else {
            uint lost = m & ((1u << n) - 1u);
            m = (m >> n) | ((lost != 0u) ? 1u : 0u);
        }
        pe = 0;
    }
    bool tie = (m & 0x7Fu) == 0x40u;
    m = (m + 0x40u) >> 7u;
    if (tie) m &= ~1u;
    if (m == 0u) pe = 0;
    return asfloat((ps << 31u) + ((uint)pe << 23u) + m);
}
`

func isZeroExpr(ex *gpuir.Expr) bool {
	if ex == nil || ex.Kind == gpuir.ExZero {
		return true
	}
	switch ex.Kind {
	case gpuir.ExConst:
		return ex.Bits == 0
	case gpuir.ExConstruct:
		for _, a := range ex.Args {
			if !isZeroExpr(a) {
				return false
			}
		}
		return true
	case gpuir.ExCast:
		if ex.CastOp == gpuir.BitcastU16ToF16 {
			return isZeroExpr(ex.A)
		}
	}
	return false
}

// emitPrivInit emits entry-point initialization statements for a `gpu var`.
// Large non-zero arrays are initialized via a loop or per-element assignments
// instead of passing thousands of arguments through a `_ctor_tN(...)` helper.
func (e *emitter) emitPrivInit(w *strings.Builder, target string, init *gpuir.Expr, tid gpuir.TypeID) {
	tn := e.typeName(tid)
	if init == nil || isZeroExpr(init) {
		fmt.Fprintf(w, "    %s = (%s)0;\n", target, tn)
		return
	}
	t := e.m.Types.Get(tid)
	if init.Kind == gpuir.ExConstruct && t.Kind == gpuir.TyArray {
		if len(init.Args) > 65532 {
			e.diags = append(e.diags, diag.New(diag.E1306, e.m.Span,
				fmt.Sprintf("non-zero composite initializer for `gpu var` has %d elements, exceeding maximum supported size (65532); use an all-zero initializer and initialize in shader code", len(init.Args))))
			return
		}
		if len(init.Args) > 16 {
			firstStr := e.exprStr(init.Args[0])
			allSame := true
			for _, a := range init.Args[1:] {
				if e.exprStr(a) != firstStr {
					allSame = false
					break
				}
			}
			if allSame {
				fmt.Fprintf(w, "    for (uint _pi = 0u; _pi < %du; _pi++) { %s.e[_pi] = %s; }\n", len(init.Args), target, firstStr)
				return
			}
			fmt.Fprintf(w, "    %s = (%s)0;\n", target, tn)
			for idx, a := range init.Args {
				if isZeroExpr(a) {
					continue
				}
				e.emitPrivInit(w, fmt.Sprintf("%s.e[%d]", target, idx), a, t.Elem)
			}
			return
		}
	}
	fmt.Fprintf(w, "    %s = %s;\n", target, e.exprStr(init))
}
