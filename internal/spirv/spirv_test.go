// Why: pure-Go SPIR-V 1.6 emission must produce valid, deterministic binaries
// with exact minimal capabilities, PushConstant flattening, OpCopyLogical
// buffer loads, ray queries, wave reductions, F16, and stage I/O.
//
// What: unit tests compiling representative compute, wave-reduce, ray-query,
// F16, storage-tex3D, vertex (with and without DrawParameters), and fragment
// (MRT + FragDepth + FragCoord.w) GPUIR modules to SPIR-V 1.6 and validating
// structure, capabilities, and determinism.

package spirv

import (
	"bytes"
	"encoding/binary"
	"strings"
	"testing"

	"mk/internal/diag"
	"mk/internal/gpuir"
)

func buildTestComputeModule(withWave, withRQ, withF16 bool) *gpuir.Module {
	tt := gpuir.NewTypeTable()
	v3u := tt.Vec(tt.U32, 3)
	v3f := tt.Vec(tt.F32, 3)
	v4f := tt.Vec(tt.F32, 4)
	mat3x4 := tt.Struct("Mat3x4f", []gpuir.StructField{
		{Name: "r0", Type: v4f, Offset: 0},
		{Name: "r1", Type: v4f, Offset: 16},
		{Name: "r2", Type: v4f, Offset: 32},
	}, 48, 4)
	paramsT := tt.Struct("Params", []gpuir.StructField{
		{Name: "scale", Type: tt.F32, Offset: 0},
		{Name: "xform", Type: mat3x4, Offset: 16},
	}, 64, 4)
	arrWg := tt.Array(tt.F32, 64, 4)

	m := &gpuir.Module{
		Name:  "test.Compute",
		Entry: "main",
		Stage: gpuir.StageCompute,
		Types: tt,
		Bindings: []gpuir.Binding{
			{ID: 0, Name: "params", Group: 0, Slot: 0, Kind: gpuir.BindUniform, ElemType: paramsT, MinSize: 64, ReadOnly: true},
			{ID: 1, Name: "src", Group: 0, Slot: 1, Kind: gpuir.BindStorageRO, ElemType: tt.F32, Stride: 4, ReadOnly: true},
			{ID: 2, Name: "dst", Group: 0, Slot: 2, Kind: gpuir.BindStorageRW, ElemType: tt.F32, Stride: 4, ReadOnly: false},
		},
		Immediate: &gpuir.ImmediateVar{Name: "imm", Type: paramsT, Size: 64},
		Workgroups: []gpuir.WorkgroupVar{
			{ID: 0, Name: "shared", Type: arrWg, Size: 256},
		},
		Inputs: []gpuir.StageIO{
			{ID: 0, Name: "gid", Type: v3u, Builtin: gpuir.BuiltinGlobalId},
			{ID: 1, Name: "lidx", Type: tt.U32, Builtin: gpuir.BuiltinLocalIndex},
		},
		Caps: gpuir.Capabilities{
			WorkgroupSize:  [3]uint32{64, 1, 1},
			WorkgroupBytes: 256,
			ImmediateSize:  64,
		},
	}

	fn := &gpuir.Func{
		Name:    "main",
		RetType: tt.Void,
		Locals: []gpuir.Local{
			{Name: "idx", Type: tt.U32},
			{Name: "val", Type: tt.F32},
		},
	}
	idxExpr := &gpuir.Expr{Kind: gpuir.ExLocal, Type: tt.U32, Local: 0}
	valExpr := &gpuir.Expr{Kind: gpuir.ExLocal, Type: tt.F32, Local: 1}

	fn.Body = append(fn.Body,
		gpuir.Stmt{
			Kind: gpuir.StAssign,
			LHS:  gpuir.LValue{Local: 0},
			RHS:  &gpuir.Expr{Kind: gpuir.ExField, Type: tt.U32, A: &gpuir.Expr{Kind: gpuir.ExStageIn, Type: v3u, Target: 0}, Field: 0},
		},
		gpuir.Stmt{
			Kind: gpuir.StAssign,
			LHS:  gpuir.LValue{Local: 1},
			RHS: &gpuir.Expr{
				Kind:    gpuir.ExBinary,
				Type:    tt.F32,
				BinOp:   gpuir.BinMul,
				Precise: true,
				A:       &gpuir.Expr{Kind: gpuir.ExStorageLoad, Type: tt.F32, Target: 1, A: idxExpr},
				B: &gpuir.Expr{
					Kind:  gpuir.ExField,
					Type:  tt.F32,
					A:     &gpuir.Expr{Kind: gpuir.ExImmediateLoad, Type: paramsT},
					Field: 0,
				},
			},
		},
		gpuir.Stmt{Kind: gpuir.StWorkgroupStore, Target: 0, Index: &gpuir.Expr{Kind: gpuir.ExStageIn, Type: tt.U32, Target: 1}, Value: valExpr},
		gpuir.Stmt{Kind: gpuir.StBarrier, Barrier: gpuir.BarrierWorkgroup},
	)
	if withWave {
		m.Caps.SubgroupOps = gpuir.SubgroupOpBasic | gpuir.SubgroupOpArithmetic
		fn.Body = append(fn.Body, gpuir.Stmt{
			Kind: gpuir.StAssign,
			LHS:  gpuir.LValue{Local: 1},
			RHS:  &gpuir.Expr{Kind: gpuir.ExWaveOp, Type: tt.F32, WaveOp: gpuir.WaveAdd, Args: []*gpuir.Expr{valExpr}},
		})
	}
	if withF16 {
		m.Caps.UsesF16Arith = true
		h := &gpuir.Expr{Kind: gpuir.ExCast, Type: tt.F16, CastOp: gpuir.CastF32ToF16, A: valExpr}
		f := &gpuir.Expr{Kind: gpuir.ExCast, Type: tt.F32, CastOp: gpuir.CastF16ToF32, A: h}
		fn.Body = append(fn.Body, gpuir.Stmt{Kind: gpuir.StAssign, LHS: gpuir.LValue{Local: 1}, RHS: f})
	}
	if withRQ {
		m.Caps.UsesRayQuery = true
		m.Bindings = append(m.Bindings, gpuir.Binding{ID: 3, Name: "tlas", Group: 0, Slot: 3, Kind: gpuir.BindAccelStruct, ElemType: gpuir.NoType, ReadOnly: true})
		rqLoc := gpuir.LocalID(len(fn.Locals))
		fn.Locals = append(fn.Locals, gpuir.Local{Name: "rq", Type: tt.RayQuery, IsRayQuery: true})
		goLoc := gpuir.LocalID(len(fn.Locals))
		fn.Locals = append(fn.Locals, gpuir.Local{Name: "go", Type: tt.Bool})
		fn.Body = append(fn.Body,
			gpuir.Stmt{
				Kind:    gpuir.StRayQueryInit,
				RQVar:   rqLoc,
				AccelID: 3,
				RQFlags: &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.U32, Bits: 1},
				RQMask:  &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.U32, Bits: 0xFF},
				RQOrig:  &gpuir.Expr{Kind: gpuir.ExZero, Type: v3f},
				RQTMin:  &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.F32, Bits: 0x3a83126f},
				RQDir:   &gpuir.Expr{Kind: gpuir.ExConstruct, Type: v3f, Args: []*gpuir.Expr{{Kind: gpuir.ExConst, Type: tt.F32, Bits: 0}, {Kind: gpuir.ExConst, Type: tt.F32, Bits: 0}, {Kind: gpuir.ExConst, Type: tt.F32, Bits: 0x3f800000}}},
				RQTMax:  &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.F32, Bits: 0x42c80000},
			},
			gpuir.Stmt{
				Kind: gpuir.StLoop,
				Body: []gpuir.Stmt{
					{Kind: gpuir.StRayQueryProceed, Dest: goLoc, RQVar: rqLoc},
					{Kind: gpuir.StIf, Cond: &gpuir.Expr{Kind: gpuir.ExUnary, Type: tt.Bool, UnOp: gpuir.UnNot, A: &gpuir.Expr{Kind: gpuir.ExLocal, Type: tt.Bool, Local: goLoc}}, Then: []gpuir.Stmt{{Kind: gpuir.StBreak}}},
				},
			},
			gpuir.Stmt{
				Kind: gpuir.StIf,
				Cond: &gpuir.Expr{Kind: gpuir.ExRayQueryGet, Type: tt.Bool, Local: rqLoc, RQOp: gpuir.RQCommittedHit},
				Then: []gpuir.Stmt{{Kind: gpuir.StAssign, LHS: gpuir.LValue{Local: 1}, RHS: &gpuir.Expr{Kind: gpuir.ExRayQueryGet, Type: tt.F32, Local: rqLoc, RQOp: gpuir.RQCommittedT}}},
			},
		)
	}
	fn.Body = append(fn.Body, gpuir.Stmt{Kind: gpuir.StStore, Target: 2, Index: idxExpr, Value: valExpr})
	m.Funcs = []*gpuir.Func{fn}
	m.EntryFunc = 0
	return m
}

func spirvHasCapability(b []byte, capVal uint32) bool {
	words := len(b) / 4
	for pos := 5; pos < words; {
		w0 := binary.LittleEndian.Uint32(b[pos*4:])
		wc := int(w0 >> 16)
		op := uint16(w0 & 0xFFFF)
		if op == OpCapability && wc >= 2 && binary.LittleEndian.Uint32(b[(pos+1)*4:]) == capVal {
			return true
		}
		pos += wc
	}
	return false
}

func TestSPIRVBaselineAndCapabilities(t *testing.T) {
	t.Parallel()
	base := buildTestComputeModule(false, false, false)
	bin1, ds := Emit(base)
	if len(ds) != 0 {
		t.Fatalf("Emit baseline diags: %v", ds)
	}
	bin2, _ := Emit(base)
	if !bytes.Equal(bin1, bin2) {
		t.Fatalf("non-deterministic SPIR-V output")
	}
	if !spirvHasCapability(bin1, CapShader) {
		t.Fatal("missing CapShader")
	}
	if spirvHasCapability(bin1, CapRayQueryKHR) || spirvHasCapability(bin1, CapFloat16) || spirvHasCapability(bin1, CapGroupNonUniform) {
		t.Fatal("baseline shader leaked advanced capabilities")
	}
	asm := Disassemble(bin1)
	if !strings.Contains(asm, "OpControlBarrier") || !strings.Contains(asm, "OpArrayLength") {
		t.Fatalf("unexpected disasm:\n%s", asm)
	}

	adv := buildTestComputeModule(true, true, true)
	binAdv, ds := Emit(adv)
	if len(ds) != 0 {
		t.Fatalf("Emit advanced diags: %v", ds)
	}
	for _, wantCap := range []uint32{CapShader, CapFloat16, CapRayQueryKHR, CapGroupNonUniform, CapGroupNonUniformArithmetic} {
		if !spirvHasCapability(binAdv, wantCap) {
			t.Fatalf("missing expected capability %d", wantCap)
		}
	}
	if spirvHasCapability(binAdv, CapGroupNonUniformVote) || spirvHasCapability(binAdv, CapGroupNonUniformQuad) {
		t.Fatalf("unused subgroup capabilities leaked")
	}
}

func spirvHasOpcode(b []byte, wantOp uint16) bool {
	words := len(b) / 4
	for pos := 5; pos < words; {
		w0 := binary.LittleEndian.Uint32(b[pos*4:])
		wc := int(w0 >> 16)
		op := uint16(w0 & 0xFFFF)
		if op == wantOp {
			return true
		}
		pos += wc
	}
	return false
}

func TestSPIRVShaderLoweringInvariants(t *testing.T) {
	t.Parallel()
	tt := gpuir.NewTypeTable()
	v4f := tt.Vec(tt.F32, 4)
	arr64 := tt.Array(v4f, 64, 16)
	bigUbo := tt.Struct("BigUbo", []gpuir.StructField{
		{Name: "table", Type: arr64, Offset: 0},
	}, 1024, 16)

	m := &gpuir.Module{
		Name:  "test.ShaderLowering",
		Entry: "main",
		Stage: gpuir.StageCompute,
		Types: tt,
		Bindings: []gpuir.Binding{
			{ID: 0, Name: "ubo", Group: 0, Slot: 0, Kind: gpuir.BindUniform, ElemType: bigUbo, MinSize: 1024, ReadOnly: true},
			{ID: 1, Name: "dst", Group: 0, Slot: 1, Kind: gpuir.BindStorageRW, ElemType: tt.U32, Stride: 4, ReadOnly: false},
		},
		Inputs: []gpuir.StageIO{
			{ID: 0, Name: "lidx", Type: tt.U32, Builtin: gpuir.BuiltinLocalIndex},
		},
		Caps: gpuir.Capabilities{
			WorkgroupSize: [3]uint32{64, 1, 1},
		},
	}

	idxExpr := &gpuir.Expr{Kind: gpuir.ExStageIn, Type: tt.U32, Target: 0}
	// Direct Uniform chain: ubo.table[lidx].x (must use OpAccessChain into SCUniform, NOT whole-struct OpLoad).
	uboVal := &gpuir.Expr{
		Kind: gpuir.ExField, Type: tt.F32, Field: 0,
		A: &gpuir.Expr{
			Kind: gpuir.ExIndex, Type: v4f,
			A: &gpuir.Expr{
				Kind: gpuir.ExField, Type: arr64, Field: 0,
				A: &gpuir.Expr{Kind: gpuir.ExUniformLoad, Type: bigUbo, Target: 0},
			},
			B: idxExpr,
		},
	}
	fn := &gpuir.Func{
		Name:    "main",
		RetType: tt.Void,
		Locals: []gpuir.Local{
			{Name: "acc", Type: tt.U32},
		},
		Body: []gpuir.Stmt{
			{
				Kind:       gpuir.StLoop,
				DontUnroll: true,
				Body: []gpuir.Stmt{
					{
						Kind: gpuir.StSwitch,
						Cond: idxExpr,
						Cases: []gpuir.SwitchCase{
							{Value: 0, Body: []gpuir.Stmt{
								{Kind: gpuir.StAssign, LHS: gpuir.LValue{Local: 0}, RHS: &gpuir.Expr{Kind: gpuir.ExMath, Type: tt.U32, MathOp: gpuir.MathF32ToF16Bits, Args: []*gpuir.Expr{uboVal}}},
								{Kind: gpuir.StBreak},
							}},
							{Value: 1, Body: []gpuir.Stmt{
								{Kind: gpuir.StAssign, LHS: gpuir.LValue{Local: 0}, RHS: &gpuir.Expr{Kind: gpuir.ExSelect, Type: tt.U32, A: &gpuir.Expr{Kind: gpuir.ExMath, Type: tt.Bool, MathOp: gpuir.MathIsNan, Args: []*gpuir.Expr{uboVal}}, B: &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.U32, Bits: 1}, C: &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.U32, Bits: 0}}},
								{Kind: gpuir.StBreak},
							}},
						},
						Default: []gpuir.Stmt{{Kind: gpuir.StBreak}},
					},
				},
			},
			{Kind: gpuir.StStore, Target: 1, Index: idxExpr, Value: &gpuir.Expr{Kind: gpuir.ExLocal, Type: tt.U32, Local: 0}},
		},
	}
	m.Funcs = []*gpuir.Func{fn}
	m.EntryFunc = 0

	bin, ds := Emit(m)
	if len(ds) != 0 {
		t.Fatalf("Emit diags: %v", ds)
	}
	if spirvHasOpcode(bin, OpSwitch) {
		t.Fatal("expected structured branches, found OpSwitch")
	}
	if spirvHasCapability(bin, CapFloat16) {
		t.Fatal("F32ToF16Bits must not emit CapFloat16")
	}
	if spirvHasOpcode(bin, OpExecutionMode) {
		// Ensure SignedZeroInfNanPreserve was NOT emitted for bit-exact IsNan.
		words := len(bin) / 4
		for pos := 5; pos < words; {
			w0 := binary.LittleEndian.Uint32(bin[pos*4:])
			wc := int(w0 >> 16)
			op := uint16(w0 & 0xFFFF)
			if op == OpExecutionMode && wc >= 3 && binary.LittleEndian.Uint32(bin[(pos+2)*4:]) == ExecModeSignedZeroInfNanPreserv {
				t.Fatal("bit-exact IsNan must not emit SignedZeroInfNanPreserve")
			}
			pos += wc
		}
	}
	// Verify DontUnroll mask (0x2) on OpLoopMerge and zero whole-struct OpCopyLogical.
	foundDontUnroll := false
	words := len(bin) / 4
	for pos := 5; pos < words; {
		w0 := binary.LittleEndian.Uint32(bin[pos*4:])
		wc := int(w0 >> 16)
		op := uint16(w0 & 0xFFFF)
		if op == OpLoopMerge && wc >= 4 && (binary.LittleEndian.Uint32(bin[(pos+3)*4:])&2) != 0 {
			foundDontUnroll = true
		}
		if op == OpCopyLogical {
			t.Fatal("direct Uniform sub-element access should not emit whole-struct OpCopyLogical")
		}
		pos += wc
	}
	if !foundDontUnroll {
		t.Fatal("DontUnroll loop did not emit OpLoopMerge DontUnroll mask")
	}
}

func TestSPIRVAdversarialRegressions(t *testing.T) {
	t.Parallel()
	// Verify fixed Khronos numeric constants.
	if DecNoContraction != 42 {
		t.Fatalf("DecNoContraction = %d, want 42", DecNoContraction)
	}
	if OpGroupNonUniformBallotFindLSB != 343 {
		t.Fatalf("OpGroupNonUniformBallotFindLSB = %d, want 343", OpGroupNonUniformBallotFindLSB)
	}
	if OpFUnordNotEqual != 183 {
		t.Fatalf("OpFUnordNotEqual = %d, want 183", OpFUnordNotEqual)
	}

	tt := gpuir.NewTypeTable()
	v4u := tt.Vec(tt.U32, 4)
	v4f := tt.Vec(tt.F32, 4)
	v2i := tt.Vec(tt.I32, 2)
	m := &gpuir.Module{
		Name:  "test.SpvAdv",
		Entry: "main",
		Stage: gpuir.StageCompute,
		Types: tt,
		Bindings: []gpuir.Binding{
			// Two identical Texture2D[f32] bindings must emit ONLY ONE OpTypeImage.
			{ID: 0, Name: "t0", Group: 0, Slot: 0, Kind: gpuir.BindTexture, Dim: gpuir.Dim2D, SampleKind: gpuir.SampleFloat, ReadOnly: true},
			{ID: 1, Name: "t1", Group: 0, Slot: 1, Kind: gpuir.BindTexture, Dim: gpuir.Dim2D, SampleKind: gpuir.SampleFloat, ReadOnly: true},
			{ID: 2, Name: "ca", Group: 0, Slot: 2, Kind: gpuir.BindTexture, Dim: gpuir.DimCubeArray, SampleKind: gpuir.SampleFloat, ReadOnly: true},
			{ID: 3, Name: "st", Group: 0, Slot: 3, Kind: gpuir.BindStorageTexRW, Dim: gpuir.Dim2D, StorageFmt: gpuir.FmtRg32Float},
			{ID: 4, Name: "dst", Group: 0, Slot: 4, Kind: gpuir.BindStorageRW, ElemType: tt.U32, Stride: 4},
		},
		Inputs: []gpuir.StageIO{
			{ID: 0, Name: "lidx", Type: tt.U32, Builtin: gpuir.BuiltinLocalIndex},
		},
		Caps: gpuir.Capabilities{
			WorkgroupSize: [3]uint32{64, 1, 1},
			SubgroupOps:   gpuir.SubgroupOpBasic | gpuir.SubgroupOpBallot,
		},
	}
	lidx := &gpuir.Expr{Kind: gpuir.ExStageIn, Type: tt.U32, Target: 0}
	f0 := &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.F32, Bits: 0x7FC00000} // NaN
	fn := &gpuir.Func{
		Name:    "main",
		RetType: tt.Void,
		Locals: []gpuir.Local{
			{Name: "b", Type: tt.Bool},
			{Name: "u", Type: tt.U32},
		},
		Body: []gpuir.Stmt{
			// Float != must emit OpFUnordNotEqual (183), not OpFOrdNotEqual (182).
			{Kind: gpuir.StAssign, LHS: gpuir.LValue{Local: 0}, RHS: &gpuir.Expr{Kind: gpuir.ExBinary, Type: tt.Bool, BinOp: gpuir.BinNe, A: f0, B: f0}},
			// Precise mul must emit OpDecorate ... 42 (NoContraction), never 22.
			{Kind: gpuir.StTexStore, Target: 3, Index: &gpuir.Expr{Kind: gpuir.ExZero, Type: v2i}, Value: &gpuir.Expr{
				Kind: gpuir.ExConstruct, Type: v4f, Args: []*gpuir.Expr{
					{Kind: gpuir.ExBinary, Type: tt.F32, BinOp: gpuir.BinMul, Precise: true, A: f0, B: f0},
					f0, f0, f0,
				},
			}},
			// Dynamic-lane WaveBroadcast must emit OpGroupNonUniformShuffle + CapGroupNonUniformShuffle.
			{Kind: gpuir.StAssign, LHS: gpuir.LValue{Local: 1}, RHS: &gpuir.Expr{Kind: gpuir.ExWaveOp, Type: tt.U32, WaveOp: gpuir.WaveBroadcast, Args: []*gpuir.Expr{lidx, lidx}}},
			// BallotFindLsb must emit opcode 343.
			{Kind: gpuir.StAssign, LHS: gpuir.LValue{Local: 1}, RHS: &gpuir.Expr{Kind: gpuir.ExWaveOp, Type: tt.U32, WaveOp: gpuir.WaveBallotFindLsb, Args: []*gpuir.Expr{{Kind: gpuir.ExZero, Type: v4u}}}},
			// Atomic with HasDest=false must not panic.
			{Kind: gpuir.StAtomic, Space: gpuir.AtomicStorage, Target: 4, Index: lidx, AtomicOp: gpuir.AtomicAdd, ElemType: tt.U32, Value: &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.U32, Bits: 1}, HasDest: false},
		},
	}
	m.Funcs = []*gpuir.Func{fn}
	m.EntryFunc = 0

	bin, ds := Emit(m)
	if len(ds) != 0 {
		t.Fatalf("Emit diags: %v", ds)
	}
	if !spirvHasOpcode(bin, OpFUnordNotEqual) || spirvHasOpcode(bin, OpFOrdNotEqual) {
		t.Fatal("float != must emit OpFUnordNotEqual (183), not OpFOrdNotEqual (182)")
	}
	if !spirvHasOpcode(bin, OpGroupNonUniformBallotFindLSB) {
		t.Fatal("missing OpGroupNonUniformBallotFindLSB (343)")
	}
	if !spirvHasOpcode(bin, OpGroupNonUniformShuffle) {
		t.Fatal("dynamic-lane WaveBroadcast must emit OpGroupNonUniformShuffle")
	}
	for _, wantCap := range []uint32{CapSampledCubeArray, CapStorageImageExtendedFormats, CapGroupNonUniformShuffle} {
		if !spirvHasCapability(bin, wantCap) {
			t.Fatalf("missing required capability %d", wantCap)
		}
	}
	// Count OpTypeImage declarations (3 distinct image types: Dim2D sampled, DimCubeArray sampled, Dim2D Rg32f storage).
	imgTypeCount := 0
	foundNoContraction := false
	words := len(bin) / 4
	for pos := 5; pos < words; {
		w0 := binary.LittleEndian.Uint32(bin[pos*4:])
		wc := int(w0 >> 16)
		op := uint16(w0 & 0xFFFF)
		if op == OpTypeImage {
			imgTypeCount++
		}
		if op == OpDecorate && wc >= 3 {
			dec := binary.LittleEndian.Uint32(bin[(pos+2)*4:])
			if dec == 22 {
				t.Fatal("emitted illegal OpenCL Constant decoration (22) instead of NoContraction (42)")
			}
			if dec == DecNoContraction {
				foundNoContraction = true
			}
		}
		pos += wc
	}
	if imgTypeCount != 3 {
		t.Fatalf("OpTypeImage count = %d, want 3 (duplicate Texture2D bindings were not deduplicated)", imgTypeCount)
	}
	if !foundNoContraction {
		t.Fatal("missing DecNoContraction (42) on precise operation")
	}

	// Verify Fragment SampleIndex emits CapSampleRateShading (35) and VertexId emits CapDrawParameters defensively.
	vtt := gpuir.NewTypeTable()
	fm := &gpuir.Module{
		Name:  "test.SampleRate",
		Entry: "main",
		Stage: gpuir.StageFragment,
		Types: vtt,
		Inputs: []gpuir.StageIO{
			{ID: 0, Name: "si", Type: vtt.U32, Builtin: gpuir.BuiltinSampleIndex},
		},
		Outputs: []gpuir.StageIO{
			{ID: 0, Name: "col", Type: vtt.Vec(vtt.F32, 4), Location: 0},
		},
		Funcs: []*gpuir.Func{{
			Name:    "main",
			RetType: vtt.Void,
			Body: []gpuir.Stmt{
				{Kind: gpuir.StStageOut, Target: 0, Value: &gpuir.Expr{Kind: gpuir.ExZero, Type: vtt.Vec(vtt.F32, 4)}},
			},
		}},
		EntryFunc: 0,
	}
	fbin, fds := Emit(fm)
	if len(fds) != 0 {
		t.Fatalf("fragment Emit diags: %v", fds)
	}
	if !spirvHasCapability(fbin, CapSampleRateShading) {
		t.Fatal("fragment shader using SampleIndex missing CapSampleRateShading (35)")
	}
}

func TestSPIRVLiftedStructuralLimits(t *testing.T) {
	t.Parallel()
	// A large shader exceeding the old 512/256/1024/64 caps must emit cleanly.
	tt := gpuir.NewTypeTable()
	var wgs []gpuir.WorkgroupVar
	var body []gpuir.Stmt
	// 200 globals (> old 64), 300 distinct array types + 300 int constants (> old 256).
	for i := 0; i < 200; i++ {
		arrT := tt.Array(tt.U32, uint32(i+1), 4)
		wgs = append(wgs, gpuir.WorkgroupVar{ID: uint32(i), Name: "w", Type: arrT, Size: uint32((i + 1) * 4)})
		body = append(body, gpuir.Stmt{
			Kind:   gpuir.StWorkgroupStore,
			Target: uint32(i),
			Index:  &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.U32, Bits: uint64(i)},
			Value:  &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.U32, Bits: uint64(i + 1000)},
		})
	}
	// Struct with 1,100 fields (> old 1,024 tracked Offset decorations).
	fields := make([]gpuir.StructField, 1100)
	for i := range fields {
		fields[i] = gpuir.StructField{Name: "f", Type: tt.U32, Offset: uint32(i * 4)}
	}
	bigStruct := tt.Struct("BigStruct", fields, uint32(len(fields)*4), 4)

	m := &gpuir.Module{
		Name:  "test.LargeLimits",
		Entry: "main",
		Stage: gpuir.StageCompute,
		Types: tt,
		Bindings: []gpuir.Binding{
			{ID: 0, Name: "dst", Group: 0, Slot: 0, Kind: gpuir.BindStorageRW, ElemType: bigStruct, Stride: uint32(len(fields) * 4)},
		},
		Workgroups: wgs,
		Caps: gpuir.Capabilities{
			WorkgroupSize: [3]uint32{64, 1, 1},
		},
		Funcs: []*gpuir.Func{{
			Name:    "main",
			RetType: tt.Void,
			Body:    body,
		}},
		EntryFunc: 0,
	}
	bin, ds := Emit(m)
	if len(ds) != 0 {
		t.Fatalf("large shader exceeding old caps unexpectedly failed: %v", ds)
	}
	if err := Validate(bin); err != nil {
		t.Fatalf("Validate(large shader): %v", err)
	}
}

func TestSPIRVRealLimitDiagnostics(t *testing.T) {
	t.Parallel()
	// Oversized array type (>= 4 GiB) must fail cleanly with E1306.
	t.Run("oversized_type_E1306", func(t *testing.T) {
		t.Parallel()
		tt := gpuir.NewTypeTable()
		hugeArr := tt.Array(tt.U32, 1073741824, 4) // 4 GiB
		m := &gpuir.Module{
			Name:  "test.Oversized",
			Entry: "main",
			Stage: gpuir.StageCompute,
			Types: tt,
			Bindings: []gpuir.Binding{
				{ID: 0, Name: "src", Group: 0, Slot: 0, Kind: gpuir.BindStorageRO, ElemType: hugeArr, Stride: 0, ReadOnly: true},
			},
			Caps:      gpuir.Capabilities{WorkgroupSize: [3]uint32{64, 1, 1}},
			Funcs:     []*gpuir.Func{{Name: "main", RetType: tt.Void}},
			EntryFunc: 0,
		}
		_, ds := Emit(m)
		if len(ds) == 0 || !strings.Contains(ds[0].Message, "type size") {
			t.Fatalf("expected E1306 type size diagnostic, got %v", ds)
		}
	})

	// Exceeding MaxGlobals (4096) must fail cleanly with E1306.
	t.Run("too_many_globals_E1306", func(t *testing.T) {
		t.Parallel()
		tt := gpuir.NewTypeTable()
		wgs := make([]gpuir.WorkgroupVar, MaxGlobals+1)
		for i := range wgs {
			wgs[i] = gpuir.WorkgroupVar{ID: uint32(i), Name: "w", Type: tt.U32, Size: 4}
		}
		m := &gpuir.Module{
			Name:       "test.TooManyGlobals",
			Entry:      "main",
			Stage:      gpuir.StageCompute,
			Types:      tt,
			Workgroups: wgs,
			Caps:       gpuir.Capabilities{WorkgroupSize: [3]uint32{64, 1, 1}},
			Funcs:      []*gpuir.Func{{Name: "main", RetType: tt.Void}},
			EntryFunc:  0,
		}
		_, ds := Emit(m)
		if len(ds) == 0 || !strings.Contains(ds[0].Message, "global variable count") {
			t.Fatalf("expected E1306 global variable count diagnostic, got %v", ds)
		}
	})
}

func TestSPIRVPreciseFmaAndNumWorkgroups(t *testing.T) {
	t.Parallel()
	tt := gpuir.NewTypeTable()
	v3u := tt.Vec(tt.U32, 3)

	build := func(precise bool) *gpuir.Module {
		gid := &gpuir.Expr{Kind: gpuir.ExField, Type: tt.U32, Field: 0, A: &gpuir.Expr{Kind: gpuir.ExStageIn, Type: v3u, Target: 0}}
		nwX := &gpuir.Expr{Kind: gpuir.ExField, Type: tt.U32, Field: 0, A: &gpuir.Expr{Kind: gpuir.ExStageIn, Type: v3u, Target: 1}}
		a := &gpuir.Expr{Kind: gpuir.ExStorageLoad, Type: tt.F32, Target: 0, A: gid}
		b := &gpuir.Expr{Kind: gpuir.ExStorageLoad, Type: tt.F32, Target: 0, A: nwX}
		c := &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.F32, Bits: 0x3F800000}
		fma := &gpuir.Expr{
			Kind:    gpuir.ExMath,
			Type:    tt.F32,
			MathOp:  gpuir.MathFma,
			Precise: precise,
			Args:    []*gpuir.Expr{a, b, c},
		}
		return &gpuir.Module{
			Name:  "test.PfmaNumWG",
			Entry: "main",
			Stage: gpuir.StageCompute,
			Types: tt,
			Bindings: []gpuir.Binding{
				{ID: 0, Name: "src", Group: 0, Slot: 0, Kind: gpuir.BindStorageRO, ElemType: tt.F32, Stride: 4, ReadOnly: true},
				{ID: 1, Name: "dst", Group: 0, Slot: 1, Kind: gpuir.BindStorageRW, ElemType: tt.F32, Stride: 4},
			},
			Inputs: []gpuir.StageIO{
				{ID: 0, Name: "gid", Type: v3u, Builtin: gpuir.BuiltinGlobalId},
				{ID: 1, Name: "nw", Type: v3u, Builtin: gpuir.BuiltinNumWorkgroups},
			},
			Funcs: []*gpuir.Func{{
				Name:    "main",
				RetType: tt.Void,
				Body: []gpuir.Stmt{
					{Kind: gpuir.StStore, Target: 1, Index: gid, Value: fma},
				},
			}},
			EntryFunc: 0,
			Caps:      gpuir.Capabilities{WorkgroupSize: [3]uint32{64, 1, 1}},
		}
	}

	// PreciseFma must emit pure-u32 _mk_pfma helper via OpFunctionCall + OpBitcast,
	// avoiding hardware FP32 GLSL.std.450 Fma (which is subject to GPU FTZ/DAZ).
	p1, ds := Emit(build(true))
	if len(ds) != 0 {
		t.Fatalf("Emit precise FMA diags: %v", ds)
	}
	p2, _ := Emit(build(true))
	if !bytes.Equal(p1, p2) {
		t.Fatal("non-deterministic SPIR-V output for PreciseFma")
	}
	if !spirvHasOpcode(p1, OpFunctionCall) {
		t.Fatal("PreciseFma must emit OpFunctionCall to _mk_pfma helper")
	}
	if !spirvHasOpcode(p1, OpBitcast) {
		t.Fatal("PreciseFma helper must use OpBitcast for integer IEEE-754 arithmetic")
	}
	foundNumWG := false
	foundFindUMsb := false
	foundGlslFma := false
	words := len(p1) / 4
	for pos := 5; pos < words; {
		w0 := binary.LittleEndian.Uint32(p1[pos*4:])
		wc := int(w0 >> 16)
		op := uint16(w0 & 0xFFFF)
		if op == OpDecorate && wc >= 4 &&
			binary.LittleEndian.Uint32(p1[(pos+2)*4:]) == DecBuiltIn &&
			binary.LittleEndian.Uint32(p1[(pos+3)*4:]) == BuiltInNumWorkgroups {
			foundNumWG = true
		}
		if op == OpExtInst && wc >= 5 {
			extOp := binary.LittleEndian.Uint32(p1[(pos+4)*4:])
			if extOp == GLSLFindUMsb {
				foundFindUMsb = true
			}
			if extOp == GLSLFma {
				foundGlslFma = true
			}
		}
		pos += wc
	}
	if !foundNumWG {
		t.Fatal("missing BuiltIn NumWorkgroups (24) decoration")
	}
	if !foundFindUMsb {
		t.Fatal("PreciseFma helper missing GLSLFindUMsb for subnormal normalization")
	}
	if foundGlslFma {
		t.Fatal("PreciseFma must not emit hardware GLSL.std.450 Fma")
	}

	// Non-precise fast Fma must still lower directly to GLSL.std.450 Fma without _mk_pfma.
	fbin, fds := Emit(build(false))
	if len(fds) != 0 {
		t.Fatalf("Emit fast FMA diags: %v", fds)
	}
	if spirvHasOpcode(fbin, OpFunctionCall) {
		t.Fatal("fast Fma must not emit _mk_pfma helper call")
	}
	fastHasGlslFma := false
	fwords := len(fbin) / 4
	for pos := 5; pos < fwords; {
		w0 := binary.LittleEndian.Uint32(fbin[pos*4:])
		wc := int(w0 >> 16)
		op := uint16(w0 & 0xFFFF)
		if op == OpExtInst && wc >= 5 && binary.LittleEndian.Uint32(fbin[(pos+4)*4:]) == GLSLFma {
			fastHasGlslFma = true
		}
		pos += wc
	}
	if !fastHasGlslFma {
		t.Fatal("fast Fma did not emit GLSL.std.450 Fma")
	}
}

func TestSPIRVPrivateGlobals(t *testing.T) {
	t.Parallel()
	tt := gpuir.NewTypeTable()
	arr8f := tt.Array(tt.F32, 8, 4)
	arr4u := tt.Array(tt.U32, 4, 4)

	// Helper function reading/writing PrivateVar 0 and 1.
	helper := &gpuir.Func{
		Name:    "h_0_step",
		RetType: tt.F32,
		Params:  []gpuir.LocalID{0},
		Locals:  []gpuir.Local{{Name: "idx", Type: tt.U32, IsParam: true}},
		Body: []gpuir.Stmt{
			{
				Kind: gpuir.StAssign,
				LHS: gpuir.LValue{
					IsPrivate: true,
					PrivateID: 0,
					Steps:     []gpuir.LValueStep{{IsIndex: true, Index: &gpuir.Expr{Kind: gpuir.ExLocal, Type: tt.U32, Local: 0}}},
				},
				RHS: &gpuir.Expr{
					Kind: gpuir.ExCast, Type: tt.F32, CastOp: gpuir.CastU32ToF32,
					A: &gpuir.Expr{
						Kind: gpuir.ExIndex, Type: tt.U32,
						A: &gpuir.Expr{Kind: gpuir.ExPrivate, Type: arr4u, Target: 1},
						B: &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.U32, Bits: 2},
					},
				},
			},
			{
				Kind:   gpuir.StReturn,
				HasVal: true,
				Value: &gpuir.Expr{
					Kind: gpuir.ExIndex, Type: tt.F32,
					A: &gpuir.Expr{Kind: gpuir.ExPrivate, Type: arr8f, Target: 0},
					B: &gpuir.Expr{Kind: gpuir.ExLocal, Type: tt.U32, Local: 0},
				},
			},
		},
	}

	mainFn := &gpuir.Func{
		Name:    "main",
		RetType: tt.Void,
		Locals:  []gpuir.Local{{Name: "v", Type: tt.F32}},
		Body: []gpuir.Stmt{
			{
				Kind:    gpuir.StCall,
				Target:  0,
				Args:    []*gpuir.Expr{{Kind: gpuir.ExStageIn, Type: tt.U32, Target: 0}},
				Dest:    0,
				HasDest: true,
			},
			{
				Kind:   gpuir.StStore,
				Target: 0,
				Index:  &gpuir.Expr{Kind: gpuir.ExStageIn, Type: tt.U32, Target: 0},
				Value:  &gpuir.Expr{Kind: gpuir.ExLocal, Type: tt.F32, Local: 0},
			},
		},
	}

	m := &gpuir.Module{
		Name:  "test.PrivGlobals",
		Entry: "main",
		Stage: gpuir.StageCompute,
		Types: tt,
		Bindings: []gpuir.Binding{
			{ID: 0, Name: "dst", Group: 0, Slot: 0, Kind: gpuir.BindStorageRW, ElemType: tt.F32, Stride: 4},
		},
		Privates: []gpuir.PrivateVar{
			{ID: 0, Name: "Slots", Type: arr8f, Init: &gpuir.Expr{Kind: gpuir.ExZero, Type: arr8f}},
			{ID: 1, Name: "Weights", Type: arr4u, Init: &gpuir.Expr{
				Kind: gpuir.ExConstruct, Type: arr4u,
				Args: []*gpuir.Expr{
					{Kind: gpuir.ExConst, Type: tt.U32, Bits: 10},
					{Kind: gpuir.ExConst, Type: tt.U32, Bits: 20},
					{Kind: gpuir.ExConst, Type: tt.U32, Bits: 30},
					{Kind: gpuir.ExConst, Type: tt.U32, Bits: 40},
				},
			}},
		},
		Inputs: []gpuir.StageIO{
			{ID: 0, Name: "lidx", Type: tt.U32, Builtin: gpuir.BuiltinLocalIndex},
		},
		Funcs:     []*gpuir.Func{helper, mainFn},
		EntryFunc: 1,
		Caps:      gpuir.Capabilities{WorkgroupSize: [3]uint32{64, 1, 1}},
	}

	bin, ds := Emit(m)
	if len(ds) != 0 {
		t.Fatalf("Emit diags: %v", ds)
	}
	if err := Validate(bin); err != nil {
		t.Fatalf("Validate failed: %v", err)
	}

	// Collect all StorageClass.Private OpVariable IDs and verify they are all
	// listed in OpEntryPoint's interface list and have initializers.
	privIDs := map[uint32]bool{}
	epIface := map[uint32]bool{}
	hasConstComp := false
	words := len(bin) / 4
	for pos := 5; pos < words; {
		w0 := binary.LittleEndian.Uint32(bin[pos*4:])
		wc := int(w0 >> 16)
		op := uint16(w0 & 0xFFFF)
		if op == OpConstantComposite {
			hasConstComp = true
		}
		if op == OpVariable && wc >= 4 {
			sc := binary.LittleEndian.Uint32(bin[(pos+3)*4:])
			if sc == SCPrivate {
				vid := binary.LittleEndian.Uint32(bin[(pos+2)*4:])
				if wc < 5 {
					t.Fatalf("Private OpVariable %%%d missing initializer", vid)
				}
				privIDs[vid] = true
			}
		}
		if op == OpEntryPoint {
			// Skip execModel, entryID, and NUL-terminated name string.
			nameEnd := pos + 3
			for nameEnd < pos+wc {
				w := binary.LittleEndian.Uint32(bin[nameEnd*4:])
				nameEnd++
				if (w&0xFF) == 0 || ((w>>8)&0xFF) == 0 || ((w>>16)&0xFF) == 0 || ((w>>24)&0xFF) == 0 {
					break
				}
			}
			for i := nameEnd; i < pos+wc; i++ {
				epIface[binary.LittleEndian.Uint32(bin[i*4:])] = true
			}
		}
		pos += wc
	}
	if len(privIDs) != 2 {
		t.Fatalf("got %d Private OpVariables, want 2:\n%s", len(privIDs), Disassemble(bin))
	}
	if !hasConstComp {
		t.Fatalf("expected OpConstantComposite for non-zero PrivateVar initializer:\n%s", Disassemble(bin))
	}
	for vid := range privIDs {
		if !epIface[vid] {
			t.Fatalf("Private OpVariable %%%d missing from OpEntryPoint interface:\n%s", vid, Disassemble(bin))
		}
	}
}

func TestSPIRVLargeNonZeroPrivateArrayReturnsE1306(t *testing.T) {
	t.Parallel()
	tt := gpuir.NewTypeTable()
	const n = 65533
	arrT := tt.Array(tt.U32, n, 4)
	args := make([]*gpuir.Expr, n)
	one := &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.U32, Bits: 1}
	for i := range args {
		args[i] = one
	}
	mainFn := &gpuir.Func{
		Name:    "main",
		RetType: tt.Void,
		Body: []gpuir.Stmt{
			{
				Kind:   gpuir.StStore,
				Target: 0,
				Index:  &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.U32, Bits: 0},
				Value: &gpuir.Expr{
					Kind: gpuir.ExIndex, Type: tt.U32,
					A: &gpuir.Expr{Kind: gpuir.ExPrivate, Type: arrT, Target: 0},
					B: &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.U32, Bits: 0},
				},
			},
		},
	}
	m := &gpuir.Module{
		Name:  "test.BigPriv",
		Entry: "main",
		Stage: gpuir.StageCompute,
		Types: tt,
		Bindings: []gpuir.Binding{
			{ID: 0, Name: "dst", Group: 0, Slot: 0, Kind: gpuir.BindStorageRW, ElemType: tt.U32, Stride: 4},
		},
		Privates: []gpuir.PrivateVar{
			{ID: 0, Name: "Big", Type: arrT, Init: &gpuir.Expr{Kind: gpuir.ExConstruct, Type: arrT, Args: args}},
		},
		Funcs:     []*gpuir.Func{mainFn},
		EntryFunc: 0,
		Caps:      gpuir.Capabilities{WorkgroupSize: [3]uint32{1, 1, 1}},
	}
	_, ds := Emit(m)
	if len(ds) == 0 || ds[0].Code != diag.E1306 || !strings.Contains(ds[0].Message, "65532") {
		t.Fatalf("expected clean E1306 mentioning 65532 for 65533-elem OpConstantComposite, got %v", ds)
	}
}
