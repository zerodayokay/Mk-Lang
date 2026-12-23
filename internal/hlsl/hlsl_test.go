// Why: HLSL 2021 emitted from gpuir must compile cleanly with Microsoft DXC
// across SM 6.0 (baseline), SM 6.2 (F16), and SM 6.5 (inline RayQuery) into
// signed, byte-identical DXIL containers.
//
// What: unit tests emitting compute (uniform, storage, immediate, workgroup,
// barriers, atomics, precise), wave reduce, F16, inline ray query, vertex, and
// fragment (MRT + FragDepth) HLSL shaders and compiling them live through DXC.

package hlsl

import (
	"bytes"
	"context"
	"strings"
	"testing"

	"mk/internal/diag"
	"mk/internal/gpuir"
	"mk/internal/toolchain"
)

func testComputeModule(withWave, withF16, withRQ bool) *gpuir.Module {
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
		{Name: "pad0", Type: tt.F32, Offset: 4},
		{Name: "pad1", Type: tt.F32, Offset: 8},
		{Name: "pad2", Type: tt.F32, Offset: 12},
	}, 16, 4)
	arrWg := tt.Array(tt.F32, 64, 4)

	m := &gpuir.Module{
		Name:  "test.Compute",
		Entry: "main",
		Stage: gpuir.StageCompute,
		Types: tt,
		Bindings: []gpuir.Binding{
			{ID: 0, Name: "params", Group: 0, Slot: 0, Kind: gpuir.BindUniform, ElemType: paramsT, MinSize: 16, ReadOnly: true},
			{ID: 1, Name: "src", Group: 0, Slot: 1, Kind: gpuir.BindStorageRO, ElemType: tt.F32, Stride: 4, ReadOnly: true},
			{ID: 2, Name: "dst", Group: 0, Slot: 2, Kind: gpuir.BindStorageRW, ElemType: tt.F32, Stride: 4, ReadOnly: false},
		},
		Immediate: &gpuir.ImmediateVar{Name: "imm", Type: paramsT, Size: 16},
		Workgroups: []gpuir.WorkgroupVar{
			{ID: 0, Name: "shared", Type: arrWg, Size: 256},
			{ID: 1, Name: "counter", Type: tt.U32, Size: 4},
		},
		Inputs: []gpuir.StageIO{
			{ID: 0, Name: "gid", Type: v3u, Builtin: gpuir.BuiltinGlobalId},
			{ID: 1, Name: "lidx", Type: tt.U32, Builtin: gpuir.BuiltinLocalIndex},
		},
		Caps: gpuir.Capabilities{
			WorkgroupSize:  [3]uint32{64, 1, 1},
			WorkgroupBytes: 260,
			ImmediateSize:  16,
		},
	}

	fn := &gpuir.Func{
		Name:    "main",
		RetType: tt.Void,
		Locals: []gpuir.Local{
			{Name: "idx", Type: tt.U32},
			{Name: "val", Type: tt.F32},
			{Name: "old", Type: tt.U32},
		},
	}
	idxExpr := &gpuir.Expr{Kind: gpuir.ExLocal, Type: tt.U32, Local: 0}
	valExpr := &gpuir.Expr{Kind: gpuir.ExLocal, Type: tt.F32, Local: 1}
	fn.Body = append(fn.Body,
		gpuir.Stmt{Kind: gpuir.StAssign, LHS: gpuir.LValue{Local: 0}, RHS: &gpuir.Expr{Kind: gpuir.ExField, Type: tt.U32, A: &gpuir.Expr{Kind: gpuir.ExStageIn, Type: v3u, Target: 0}, Field: 0}},
		gpuir.Stmt{
			Kind: gpuir.StAssign,
			LHS:  gpuir.LValue{Local: 1},
			RHS: &gpuir.Expr{
				Kind:    gpuir.ExBinary,
				Type:    tt.F32,
				BinOp:   gpuir.BinMul,
				Precise: true,
				A:       &gpuir.Expr{Kind: gpuir.ExStorageLoad, Type: tt.F32, Target: 1, A: idxExpr},
				B:       &gpuir.Expr{Kind: gpuir.ExField, Type: tt.F32, A: &gpuir.Expr{Kind: gpuir.ExUniformLoad, Type: paramsT, Target: 0}, Field: 0},
			},
		},
		gpuir.Stmt{Kind: gpuir.StWorkgroupStore, Target: 0, Index: &gpuir.Expr{Kind: gpuir.ExStageIn, Type: tt.U32, Target: 1}, Value: valExpr},
		gpuir.Stmt{Kind: gpuir.StAtomic, Space: gpuir.AtomicWorkgroup, Target: 1, AtomicOp: gpuir.AtomicAdd, Value: &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.U32, Bits: 1}, ElemType: tt.U32, Dest: 2, HasDest: true},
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
		mLoc := gpuir.LocalID(len(fn.Locals))
		fn.Locals = append(fn.Locals, gpuir.Local{Name: "xform", Type: mat3x4})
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
				Then: []gpuir.Stmt{
					{Kind: gpuir.StAssign, LHS: gpuir.LValue{Local: mLoc}, RHS: &gpuir.Expr{Kind: gpuir.ExRayQueryGet, Type: mat3x4, Local: rqLoc, RQOp: gpuir.RQCommittedObjectToWorld}},
					{Kind: gpuir.StAssign, LHS: gpuir.LValue{Local: 1}, RHS: &gpuir.Expr{Kind: gpuir.ExRayQueryGet, Type: tt.F32, Local: rqLoc, RQOp: gpuir.RQCommittedT}},
				},
			},
		)
	}
	fn.Body = append(fn.Body, gpuir.Stmt{Kind: gpuir.StStore, Target: 2, Index: idxExpr, Value: valExpr})
	m.Funcs = []*gpuir.Func{fn}
	m.EntryFunc = 0
	return m
}

func TestHLSLEmitAndDXCCompile(t *testing.T) {
	t.Parallel()
	dxc, err := toolchain.DiscoverDXC("")
	haveDXC := err == nil

	cases := []struct {
		name    string
		mod     *gpuir.Module
		profile string
	}{
		{"baseline_sm60", testComputeModule(false, false, false), "cs_6_0"},
		{"wave_sm60", testComputeModule(true, false, false), "cs_6_0"},
		{"f16_sm62", testComputeModule(false, true, false), "cs_6_2"},
		{"rayquery_sm65", testComputeModule(true, true, true), "cs_6_5"},
	}

	for _, tc := range cases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			res, ds := Emit(tc.mod)
			if len(ds) != 0 {
				t.Fatalf("Emit diags: %v", ds)
			}
			if res.Profile != tc.profile {
				t.Fatalf("profile = %s, want %s", res.Profile, tc.profile)
			}
			if !strings.Contains(res.Source, "register(b0, space8)") {
				t.Fatalf("missing space8 immediate:\n%s", res.Source)
			}
			if !haveDXC {
				t.Skip("dxc not installed on this host")
			}
			dxil1, err := toolchain.CompileDXIL(context.Background(), dxc, res.Source, res.Entry, res.Profile, res.ExtraFlags)
			if err != nil {
				t.Fatalf("DXC failed (%v):\n%s", err, res.Source)
			}
			dxil2, err := toolchain.CompileDXIL(context.Background(), dxc, res.Source, res.Entry, res.Profile, res.ExtraFlags)
			if err != nil {
				t.Fatalf("DXC second compile failed: %v", err)
			}
			if !bytes.Equal(dxil1, dxil2) {
				t.Fatalf("non-deterministic DXIL across two scratch directories!")
			}
		})
	}
}

func TestHLSLSwitchBreakDontUnrollAndWaveID(t *testing.T) {
	t.Parallel()
	tt := gpuir.NewTypeTable()
	v2b := tt.Vec(tt.Bool, 2)
	v2f := tt.Vec(tt.F32, 2)
	m := &gpuir.Module{
		Name:  "test.SwitchAndWave",
		Entry: "main",
		Stage: gpuir.StageCompute,
		Types: tt,
		Bindings: []gpuir.Binding{
			{ID: 0, Name: "dst", Group: 0, Slot: 0, Kind: gpuir.BindStorageRW, ElemType: tt.U32, Stride: 4, ReadOnly: false},
		},
		Inputs: []gpuir.StageIO{
			{ID: 0, Name: "lidx", Type: tt.U32, Builtin: gpuir.BuiltinLocalIndex},
		},
		Caps: gpuir.Capabilities{
			WorkgroupSize: [3]uint32{64, 1, 1},
			SubgroupOps:   gpuir.SubgroupOpBasic,
		},
	}
	lidx := &gpuir.Expr{Kind: gpuir.ExStageIn, Type: tt.U32, Target: 0}
	selVec := &gpuir.Expr{
		Kind: gpuir.ExSelect, Type: v2f,
		A: &gpuir.Expr{Kind: gpuir.ExZero, Type: v2b},
		B: &gpuir.Expr{Kind: gpuir.ExZero, Type: v2f},
		C: &gpuir.Expr{Kind: gpuir.ExZero, Type: v2f},
	}
	fn := &gpuir.Func{
		Name:    "main",
		RetType: tt.Void,
		Locals: []gpuir.Local{
			{Name: "out", Type: tt.U32},
			{Name: "v", Type: v2f},
		},
		Body: []gpuir.Stmt{
			{Kind: gpuir.StAssign, LHS: gpuir.LValue{Local: 1}, RHS: selVec},
			{
				Kind:       gpuir.StLoop,
				DontUnroll: true,
				Body: []gpuir.Stmt{
					{
						Kind: gpuir.StSwitch,
						Cond: lidx,
						Cases: []gpuir.SwitchCase{
							{Value: 0, Body: []gpuir.Stmt{
								{Kind: gpuir.StAssign, LHS: gpuir.LValue{Local: 0}, RHS: &gpuir.Expr{Kind: gpuir.ExWaveOp, Type: tt.U32, WaveOp: gpuir.WaveSubgroupId}},
								{Kind: gpuir.StBreak},
							}},
						},
						Default: []gpuir.Stmt{
							{Kind: gpuir.StAssign, LHS: gpuir.LValue{Local: 0}, RHS: &gpuir.Expr{Kind: gpuir.ExWaveOp, Type: tt.U32, WaveOp: gpuir.WaveNumSubgroups}},
							{Kind: gpuir.StBreak},
						},
					},
				},
			},
			{Kind: gpuir.StStore, Target: 0, Index: lidx, Value: &gpuir.Expr{Kind: gpuir.ExLocal, Type: tt.U32, Local: 0}},
		},
	}
	m.Funcs = []*gpuir.Func{fn}
	m.EntryFunc = 0

	res, ds := Emit(m)
	if len(ds) != 0 {
		t.Fatalf("Emit diags: %v", ds)
	}
	if strings.Contains(res.Source, "switch (") {
		t.Fatalf("HLSL StSwitch must emit if/else-if cascade so break exits enclosing loop:\n%s", res.Source)
	}
	if !strings.Contains(res.Source, "[loop]") || !strings.Contains(res.Source, "select(") || !strings.Contains(res.Source, "_mk_subgroup_id") {
		t.Fatalf("missing expected HLSL constructs:\n%s", res.Source)
	}
	dxc, err := toolchain.DiscoverDXC("")
	if err != nil {
		t.Skip("dxc not installed")
	}
	if _, err := toolchain.CompileDXIL(context.Background(), dxc, res.Source, res.Entry, res.Profile, res.ExtraFlags); err != nil {
		t.Fatalf("DXC failed (%v):\n%s", err, res.Source)
	}
}

func TestHLSLAdversarialRegressions(t *testing.T) {
	t.Parallel()
	tt := gpuir.NewTypeTable()
	arr8f := tt.Array(tt.F32, 8, 4)
	arr8u := tt.Array(tt.U32, 8, 4)
	emptySt := tt.Struct("Empty", nil, 0, 1)
	v4u := tt.Vec(tt.U32, 4)

	// Helper returning i32 from exhaustive negative switch + calling WaveSubgroupId.
	helperFn := &gpuir.Func{
		Name:    "mk_helper",
		RetType: tt.I32,
		Params:  []gpuir.LocalID{0},
		Locals: []gpuir.Local{
			{Name: "x", Type: tt.I32, IsParam: true},
			{Name: "e", Type: emptySt},
		},
		Body: []gpuir.Stmt{
			{
				Kind: gpuir.StSwitch,
				Cond: &gpuir.Expr{Kind: gpuir.ExLocal, Type: tt.I32, Local: 0},
				Cases: []gpuir.SwitchCase{
					{Value: int64(uint32(0xFFFFFFFF)), Body: []gpuir.Stmt{
						{Kind: gpuir.StReturn, HasVal: true, Value: &gpuir.Expr{Kind: gpuir.ExCast, Type: tt.I32, CastOp: gpuir.CastU32ToI32, A: &gpuir.Expr{Kind: gpuir.ExWaveOp, Type: tt.U32, WaveOp: gpuir.WaveSubgroupId}}},
					}},
					{Value: int64(uint32(0x80000000)), Body: []gpuir.Stmt{
						{Kind: gpuir.StReturn, HasVal: true, Value: &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.I32, Bits: 2}},
					}},
				},
			},
		},
	}

	lidx := &gpuir.Expr{Kind: gpuir.ExStageIn, Type: tt.U32, Target: 0}
	mainFn := &gpuir.Func{
		Name:    "main",
		RetType: tt.Void,
		Locals: []gpuir.Local{
			{Name: "whole", Type: arr8f},
			{Name: "r", Type: tt.I32},
			{Name: "old", Type: tt.U32},
		},
		Body: []gpuir.Stmt{
			// Whole-array Workgroup Get & Set + atomic on Workgroup array.
			{Kind: gpuir.StAssign, LHS: gpuir.LValue{Local: 0}, RHS: &gpuir.Expr{Kind: gpuir.ExWorkgroupLoad, Type: arr8f, Target: 0}},
			{Kind: gpuir.StWorkgroupStore, Target: 0, Value: &gpuir.Expr{Kind: gpuir.ExLocal, Type: arr8f, Local: 0}},
			{Kind: gpuir.StAtomic, Space: gpuir.AtomicWorkgroup, Target: 1, Index: lidx, AtomicOp: gpuir.AtomicAdd, ElemType: tt.U32, Value: &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.U32, Bits: 1}, Dest: 2, HasDest: true},
			// Call helper using file-scope _mk_subgroup_id + empty struct + negative i32 switch + fallback return.
			{Kind: gpuir.StCall, Target: 0, Dest: 1, HasDest: true, Args: []*gpuir.Expr{{Kind: gpuir.ExCast, Type: tt.I32, CastOp: gpuir.CastU32ToI32, A: lidx}}},
			// BallotCount & BallotFindLsb on Vec4u mask.
			{Kind: gpuir.StStore, Target: 0, Index: lidx, Value: &gpuir.Expr{
				Kind: gpuir.ExBinary, Type: tt.U32, BinOp: gpuir.BinAdd,
				A: &gpuir.Expr{Kind: gpuir.ExWaveOp, Type: tt.U32, WaveOp: gpuir.WaveBallotCount, Args: []*gpuir.Expr{{Kind: gpuir.ExZero, Type: v4u}}},
				B: &gpuir.Expr{Kind: gpuir.ExWaveOp, Type: tt.U32, WaveOp: gpuir.WaveBallotFindLsb, Args: []*gpuir.Expr{{Kind: gpuir.ExZero, Type: v4u}}},
			}},
		},
	}

	m := &gpuir.Module{
		Name:  "test.HLSLAdv",
		Entry: "main",
		Stage: gpuir.StageCompute,
		Types: tt,
		Bindings: []gpuir.Binding{
			{ID: 0, Name: "dst", Group: 0, Slot: 0, Kind: gpuir.BindStorageRW, ElemType: tt.U32, Stride: 4},
		},
		Workgroups: []gpuir.WorkgroupVar{
			{ID: 0, Name: "wf", Type: arr8f, Size: 32},
			{ID: 1, Name: "wu", Type: arr8u, Size: 32},
		},
		Inputs: []gpuir.StageIO{
			{ID: 0, Name: "lidx", Type: tt.U32, Builtin: gpuir.BuiltinLocalIndex},
		},
		Funcs:     []*gpuir.Func{helperFn, mainFn},
		EntryFunc: 1,
		Caps: gpuir.Capabilities{
			WorkgroupSize:  [3]uint32{64, 1, 1},
			WorkgroupBytes: 68,
			UsesInfNan:     true,
			SubgroupOps:    gpuir.SubgroupOpBasic | gpuir.SubgroupOpBallot,
		},
	}

	res, ds := Emit(m)
	if len(ds) != 0 {
		t.Fatalf("Emit diags: %v", ds)
	}
	if !strings.Contains(res.Source, "(-1)") || !strings.Contains(res.Source, "asint(0x80000000u)") {
		t.Fatalf("negative i32 StSwitch literals not sign-extended:\n%s", res.Source)
	}
	if !strings.Contains(res.Source, "static uint _mk_subgroup_id;") || !strings.Contains(res.Source, "_mk_ballot_mask") {
		t.Fatalf("missing file-scope wave ID or ballot mask helper:\n%s", res.Source)
	}
	hasGis := false
	for _, f := range res.ExtraFlags {
		if f == "-Gis" {
			hasGis = true
		}
	}
	if !hasGis {
		t.Fatalf("UsesInfNan did not add -Gis to ExtraFlags: %v", res.ExtraFlags)
	}
	if dxc, err := toolchain.DiscoverDXC(""); err == nil {
		if _, err := toolchain.CompileDXIL(context.Background(), dxc, res.Source, res.Entry, res.Profile, res.ExtraFlags); err != nil {
			t.Fatalf("DXC failed on adversarial regression shader (%v):\n%s", err, res.Source)
		}
	}

	// BuiltinNumWorkgroups emits injected b1, space8 root constants and compiles cleanly.
	v3u := tt.Vec(tt.U32, 3)
	nwExpr := &gpuir.Expr{Kind: gpuir.ExStageIn, Type: v3u, Target: 0}
	nm := &gpuir.Module{
		Name:  "test.NumWG",
		Entry: "main",
		Stage: gpuir.StageCompute,
		Types: tt,
		Bindings: []gpuir.Binding{
			{ID: 0, Name: "dst", Group: 0, Slot: 0, Kind: gpuir.BindStorageRW, ElemType: tt.U32, Stride: 4},
		},
		Inputs: []gpuir.StageIO{
			{ID: 0, Name: "nw", Type: v3u, Builtin: gpuir.BuiltinNumWorkgroups},
		},
		Funcs: []*gpuir.Func{{
			Name:    "main",
			RetType: tt.Void,
			Body: []gpuir.Stmt{
				{Kind: gpuir.StStore, Target: 0, Index: &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.U32, Bits: 0}, Value: &gpuir.Expr{Kind: gpuir.ExField, Type: tt.U32, A: nwExpr, Field: 0}},
				{Kind: gpuir.StStore, Target: 0, Index: &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.U32, Bits: 1}, Value: &gpuir.Expr{Kind: gpuir.ExField, Type: tt.U32, A: nwExpr, Field: 1}},
				{Kind: gpuir.StStore, Target: 0, Index: &gpuir.Expr{Kind: gpuir.ExConst, Type: tt.U32, Bits: 2}, Value: &gpuir.Expr{Kind: gpuir.ExField, Type: tt.U32, A: nwExpr, Field: 2}},
			},
		}},
		EntryFunc: 0,
		Caps:      gpuir.Capabilities{WorkgroupSize: [3]uint32{64, 1, 1}},
	}
	nres, nds := Emit(nm)
	if len(nds) != 0 {
		t.Fatalf("unexpected diagnostics for BuiltinNumWorkgroups on HLSL: %v", nds)
	}
	if !strings.Contains(nres.Source, "cbuffer _MkNumWorkgroups : register(b1, space8) { uint3 _mk_num_workgroups; };") {
		t.Fatalf("missing _MkNumWorkgroups cbuffer in HLSL:\n%s", nres.Source)
	}
	if strings.Contains(nres.Source, "struct _StageIn") {
		t.Fatalf("NumWorkgroups-only shader should not emit empty _StageIn:\n%s", nres.Source)
	}
	if !strings.Contains(nres.Source, "_mk_num_workgroups") {
		t.Fatalf("missing _mk_num_workgroups reference:\n%s", nres.Source)
	}
	if dxc, err := toolchain.DiscoverDXC(""); err == nil {
		dx1, err := toolchain.CompileDXIL(context.Background(), dxc, nres.Source, nres.Entry, nres.Profile, nres.ExtraFlags)
		if err != nil {
			t.Fatalf("DXC failed on BuiltinNumWorkgroups shader (%v):\n%s", err, nres.Source)
		}
		dx2, err := toolchain.CompileDXIL(context.Background(), dxc, nres.Source, nres.Entry, nres.Profile, nres.ExtraFlags)
		if err != nil {
			t.Fatalf("DXC second compile failed: %v", err)
		}
		if !bytes.Equal(dx1, dx2) {
			t.Fatalf("non-deterministic DXIL for BuiltinNumWorkgroups shader")
		}
	}
}

func TestHLSLNumWorkgroupsWithImmediateAndPreciseFma(t *testing.T) {
	t.Parallel()
	tt := gpuir.NewTypeTable()
	v3u := tt.Vec(tt.U32, 3)
	immT := tt.Struct("Imm", []gpuir.StructField{
		{Name: "bias", Type: tt.F32, Offset: 0},
	}, 4, 4)

	gid := &gpuir.Expr{Kind: gpuir.ExStageIn, Type: v3u, Target: 0}
	nw := &gpuir.Expr{Kind: gpuir.ExStageIn, Type: v3u, Target: 1}
	idx := &gpuir.Expr{Kind: gpuir.ExField, Type: tt.U32, A: gid, Field: 0}
	aExpr := &gpuir.Expr{Kind: gpuir.ExStorageLoad, Type: tt.F32, Target: 0, A: idx}
	bExpr := &gpuir.Expr{Kind: gpuir.ExCast, Type: tt.F32, CastOp: gpuir.CastU32ToF32, A: &gpuir.Expr{Kind: gpuir.ExField, Type: tt.U32, A: nw, Field: 0}}
	cExpr := &gpuir.Expr{Kind: gpuir.ExField, Type: tt.F32, A: &gpuir.Expr{Kind: gpuir.ExImmediateLoad, Type: immT}, Field: 0}
	fmaExpr := &gpuir.Expr{
		Kind:    gpuir.ExMath,
		Type:    tt.F32,
		MathOp:  gpuir.MathFma,
		Precise: true,
		Args:    []*gpuir.Expr{aExpr, bExpr, cExpr},
	}

	m := &gpuir.Module{
		Name:  "test.NumWGAndPFma",
		Entry: "main",
		Stage: gpuir.StageCompute,
		Types: tt,
		Bindings: []gpuir.Binding{
			{ID: 0, Name: "src", Group: 0, Slot: 0, Kind: gpuir.BindStorageRO, ElemType: tt.F32, Stride: 4, ReadOnly: true},
			{ID: 1, Name: "dst", Group: 0, Slot: 1, Kind: gpuir.BindStorageRW, ElemType: tt.F32, Stride: 4},
		},
		Immediate: &gpuir.ImmediateVar{Name: "imm", Type: immT, Size: 4},
		Inputs: []gpuir.StageIO{
			{ID: 0, Name: "gid", Type: v3u, Builtin: gpuir.BuiltinGlobalId},
			{ID: 1, Name: "nw", Type: v3u, Builtin: gpuir.BuiltinNumWorkgroups},
		},
		Funcs: []*gpuir.Func{{
			Name:    "main",
			RetType: tt.Void,
			Body: []gpuir.Stmt{
				{Kind: gpuir.StStore, Target: 1, Index: idx, Value: fmaExpr},
			},
		}},
		EntryFunc: 0,
		Caps:      gpuir.Capabilities{WorkgroupSize: [3]uint32{64, 1, 1}, ImmediateSize: 4},
	}

	res, ds := Emit(m)
	if len(ds) != 0 {
		t.Fatalf("Emit diags: %v", ds)
	}
	if res.Profile != "cs_6_0" {
		t.Fatalf("profile = %s, want cs_6_0", res.Profile)
	}
	for _, want := range []string{
		"register(b0, space8)",
		"cbuffer _MkNumWorkgroups : register(b1, space8) { uint3 _mk_num_workgroups; };",
		"SV_DispatchThreadID",
		"static float _mk_pfma(float a, float b, float c)",
		"_mk_shr64_sticky",
		"_mk_shl64",
	} {
		if !strings.Contains(res.Source, want) {
			t.Fatalf("missing %q in emitted HLSL:\n%s", want, res.Source)
		}
	}
	for _, forbid := range []string{"mad(", "double", "uint64_t"} {
		if strings.Contains(res.Source, forbid) {
			t.Fatalf("unexpected %q in emitted HLSL:\n%s", forbid, res.Source)
		}
	}
	dxc, err := toolchain.DiscoverDXC("")
	if err != nil {
		t.Skip("dxc not installed")
	}
	dx1, err := toolchain.CompileDXIL(context.Background(), dxc, res.Source, res.Entry, res.Profile, res.ExtraFlags)
	if err != nil {
		t.Fatalf("DXC failed on NumWorkgroups+PreciseFma shader (%v):\n%s", err, res.Source)
	}
	dx2, err := toolchain.CompileDXIL(context.Background(), dxc, res.Source, res.Entry, res.Profile, res.ExtraFlags)
	if err != nil {
		t.Fatalf("DXC second compile failed: %v", err)
	}
	if !bytes.Equal(dx1, dx2) {
		t.Fatalf("non-deterministic DXIL for NumWorkgroups+PreciseFma shader")
	}
}

func TestHLSLPrivateGlobalsAndDXC(t *testing.T) {
	t.Parallel()
	tt := gpuir.NewTypeTable()
	arr8f := tt.Array(tt.F32, 8, 4)
	arr4u := tt.Array(tt.U32, 4, 4)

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
		Name:  "test.HLSLPriv",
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

	res, ds := Emit(m)
	if len(ds) != 0 {
		t.Fatalf("Emit diags: %v", ds)
	}
	if !strings.Contains(res.Source, "static _arr_t") || !strings.Contains(res.Source, "_priv0;") || !strings.Contains(res.Source, "_priv1;") {
		t.Fatalf("missing file-scope static _priv declarations:\n%s", res.Source)
	}
	if strings.Count(res.Source, "_priv0 = ") != 1 || strings.Count(res.Source, "_priv1 = ") != 1 {
		t.Fatalf("expected _priv0/_priv1 initialized exactly once (in entry main only):\n%s", res.Source)
	}
	if dxc, err := toolchain.DiscoverDXC(""); err == nil {
		if _, err := toolchain.CompileDXIL(context.Background(), dxc, res.Source, res.Entry, res.Profile, res.ExtraFlags); err != nil {
			t.Fatalf("DXC failed on HLSL PrivateVar shader (%v):\n%s", err, res.Source)
		}
	}
}

func TestHLSLLargeNonZeroPrivateArrays(t *testing.T) {
	t.Parallel()
	makeMod := func(n uint32) *gpuir.Module {
		tt := gpuir.NewTypeTable()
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
		return &gpuir.Module{
			Name:  "test.HLSLBigPriv",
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
	}

	// Medium uniform-repeat array (64 elems): emits compact loop instead of 64-arg _ctor helper, compiles with DXC.
	res, ds := Emit(makeMod(64))
	if len(ds) != 0 {
		t.Fatalf("64-elem Emit diags: %v", ds)
	}
	if !strings.Contains(res.Source, "for (uint _pi = 0u; _pi < 64u; _pi++)") {
		t.Fatalf("expected loop initializer for 64-elem uniform array:\n%s", res.Source)
	}
	if dxc, err := toolchain.DiscoverDXC(""); err == nil {
		if _, err := toolchain.CompileDXIL(context.Background(), dxc, res.Source, res.Entry, res.Profile, res.ExtraFlags); err != nil {
			t.Fatalf("DXC failed on 64-elem loop-init PrivateVar (%v):\n%s", err, res.Source)
		}
	}

	// Oversized (>65532 elems): clean E1306 matching SPIR-V limit.
	_, dsBig := Emit(makeMod(65533))
	if len(dsBig) == 0 || dsBig[0].Code != diag.E1306 {
		t.Fatalf("expected E1306 for 65533-elem HLSL PrivateVar, got %v", dsBig)
	}
}
