// Why: each compiled shader must declare exact descriptor bindings, stage I/O
// locations, vertex attribute formats, and minimal inferred hardware
// capabilities so baseline shaders never require ray queries, F16, subgroups,
// draw parameters, or storage textures they do not actually use.
//
// What: decodeEntrySignature (maps concrete shader entry parameters and return
// type to Bindings, Immediate, Workgroups, Inputs, Outputs, and prologue
// statements), inferCapabilities (post-lowering pass over the finished Module
// computing exact Module.Caps and pruning unused draw-parameter builtins).
//
// How: inspects entry.Body.Locals (already concrete after mono) rather than
// generic signatures, ensuring const-generic workgroups and typed buffers carry
// their exact instantiated sizes and layouts.

package gpuir

import (
	"fmt"

	"mk/internal/diag"
	"mk/internal/mir"
	"mk/internal/types"
)

// entryParamInfo records how one entry-point MIR parameter local maps into GPUIR.
type entryParamInfo struct {
	kind     bindLocalKind
	id       uint32  // Binding ID, Workgroup ID, or StageIO ID
	local    LocalID // GPUIR local initialized by entry prologue (for value inputs)
	prologue []Stmt
}

// entryOutputPlan describes how the entry function's return local 0 maps to StStageOut.
type entryOutputPlan struct {
	isClipPos   bool
	isVertexOut bool
	posOutID    uint32
	// For VertexOut[V]: outFieldToIO maps field index of V (or -1 if V itself is
	// a single scalar/vec) to StageIO output ID and whether it is wrapped in Flat/NoPerspective.
	// For Fragment: maps field index of FragOut (or -1 for single return) to StageIO output ID.
	singleOutID  uint32
	hasSingleOut bool
	fields       []outputFieldMap
}

type outputFieldMap struct {
	fieldIdx uint32
	ioID     uint32
	unwrap   bool // true for Flat[T], NoPerspective[T], FragDepth (extract .0)
}

func (c *compiler) decodeEntrySignature(entry *Instance) ([]entryParamInfo, entryOutputPlan) {
	b := entry.Body
	it := c.env.Items().Get(entry.Item)
	fd := it.Decl.(*types.FuncDecl)
	sig := &fd.Sig
	m := c.mod
	tt := m.Types
	in := c.env.Interner()

	switch sig.Shader.Stage {
	case types.ShaderCompute:
		m.Stage = StageCompute
		for i := 0; i < 3; i++ {
			a := sig.Shader.Workgroup[i]
			if a.Kind == types.CAParam && int(a.Param) < len(entry.Args) && entry.Args[a.Param].IsConst {
				a = entry.Args[a.Param].Const
			}
			v, ok := c.constArgInt(a)
			if !ok || v < 1 {
				v = 1
			}
			m.Caps.WorkgroupSize[i] = uint32(v)
		}
	case types.ShaderVertex:
		m.Stage = StageVertex
	case types.ShaderFragment:
		m.Stage = StageFragment
	}

	entryFn := m.Funcs[m.EntryFunc]
	addEntryLocal := func(name string, t TypeID) LocalID {
		id := LocalID(len(entryFn.Locals))
		entryFn.Locals = append(entryFn.Locals, Local{Name: name, Type: t})
		return id
	}
	addStageIn := func(io StageIO) uint32 {
		io.ID = uint32(len(m.Inputs))
		m.Inputs = append(m.Inputs, io)
		return io.ID
	}
	addStageOut := func(io StageIO) uint32 {
		io.ID = uint32(len(m.Outputs))
		m.Outputs = append(m.Outputs, io)
		return io.ID
	}

	params := make([]entryParamInfo, b.ParamCount+1)
	for p := uint32(1); p <= b.ParamCount; p++ {
		loc := b.Locals[p]
		pName := in.Str(loc.Name)
		if pName == "" {
			pName = fmt.Sprintf("p%d", p)
		}
		pt, enabled := c.unwrapGPUWhen(loc.Type)
		if !enabled {
			params[p] = entryParamInfo{kind: localBindNone}
			continue
		}
		inner := pt
		if k := c.env.Table().Kind(pt); k == types.KMut || k == types.KRef {
			inner = c.env.Table().Get(pt).Elem
		}
		gname, gargs, isGPU := c.gpuTypeName(inner)
		if !isGPU {
			// Fragment varying input struct or bare varying.
			if m.Stage == StageFragment {
				gpuT := c.lowerType(inner)
				lid := addEntryLocal(pName, gpuT)
				pro := c.buildFragmentVaryingInputs(pName, inner, gpuT, lid, addStageIn)
				params[p] = entryParamInfo{kind: localBindValue, local: lid, prologue: pro}
			}
			continue
		}

		switch gname {
		case "Uniform", "DynamicUniform":
			g, slot := c.constPair(gargs)
			elemT := c.lowerType(gargs[2].Type)
			sz := c.typeSize(gargs[2].Type)
			kind := BindUniform
			if gname == "DynamicUniform" {
				kind = BindDynamicUniform
			}
			bid := uint32(len(m.Bindings))
			m.Bindings = append(m.Bindings, Binding{
				ID: bid, Name: pName, Group: g, Slot: slot, Kind: kind,
				ElemType: elemT, MinSize: sz, ReadOnly: true,
			})
			params[p] = entryParamInfo{kind: localBindResource, id: bid}

		case "Storage", "StorageMut":
			g, slot := c.constPair(gargs)
			elemT := c.lowerType(gargs[2].Type)
			stride := c.typeSize(gargs[2].Type)
			kind := BindStorageRO
			ro := true
			if gname == "StorageMut" {
				kind = BindStorageRW
				ro = false
			}
			bid := uint32(len(m.Bindings))
			m.Bindings = append(m.Bindings, Binding{
				ID: bid, Name: pName, Group: g, Slot: slot, Kind: kind,
				ElemType: elemT, MinSize: stride, Stride: stride, ReadOnly: ro,
			})
			params[p] = entryParamInfo{kind: localBindResource, id: bid}

		case "Immediate":
			elemT := c.lowerType(gargs[0].Type)
			sz := c.typeSize(gargs[0].Type)
			m.Immediate = &ImmediateVar{Name: pName, Type: elemT, Size: sz}
			m.Caps.ImmediateSize = sz
			params[p] = entryParamInfo{kind: localBindImmediate}

		case "Workgroup":
			elemT := c.lowerType(gargs[0].Type)
			sz := c.typeSize(gargs[0].Type)
			wid := uint32(len(m.Workgroups))
			m.Workgroups = append(m.Workgroups, WorkgroupVar{
				ID: wid, Name: pName, Type: elemT, Size: sz,
			})
			m.Caps.WorkgroupBytes += sz
			params[p] = entryParamInfo{kind: localBindWorkgroup, id: wid}

		case "AccelStruct":
			g, slot := c.constPair(gargs)
			bid := uint32(len(m.Bindings))
			m.Bindings = append(m.Bindings, Binding{
				ID: bid, Name: pName, Group: g, Slot: slot, Kind: BindAccelStruct,
				ElemType: NoType, ReadOnly: true,
			})
			params[p] = entryParamInfo{kind: localBindResource, id: bid}

		case "SamplerBind", "CompareSamplerBind":
			g, slot := c.constPair(gargs)
			kind := BindSampler
			if gname == "CompareSamplerBind" {
				kind = BindCompareSampler
			}
			bid := uint32(len(m.Bindings))
			m.Bindings = append(m.Bindings, Binding{
				ID: bid, Name: pName, Group: g, Slot: slot, Kind: kind,
				ElemType: NoType, ReadOnly: true,
			})
			params[p] = entryParamInfo{kind: localBindResource, id: bid}

		case "Texture2D", "Texture2DArray", "Texture3D", "TextureCube", "TextureCubeArray", "Texture2DMS":
			g, slot := c.constPair(gargs)
			sk := SampleFloat
			if len(gargs) >= 3 && !gargs[2].IsConst {
				switch gargs[2].Type {
				case types.U32:
					sk = SampleUint
				case types.I32:
					sk = SampleSint
				}
			}
			bid := uint32(len(m.Bindings))
			m.Bindings = append(m.Bindings, Binding{
				ID: bid, Name: pName, Group: g, Slot: slot, Kind: BindTexture,
				ElemType: NoType, Dim: texDimOf(gname), SampleKind: sk, ReadOnly: true,
			})
			params[p] = entryParamInfo{kind: localBindResource, id: bid}

		case "DepthTexture2D", "DepthTexture2DArray", "DepthTextureCube":
			g, slot := c.constPair(gargs)
			bid := uint32(len(m.Bindings))
			m.Bindings = append(m.Bindings, Binding{
				ID: bid, Name: pName, Group: g, Slot: slot, Kind: BindTexture,
				ElemType: NoType, Dim: texDimOf(gname), SampleKind: SampleDepth, ReadOnly: true,
			})
			params[p] = entryParamInfo{kind: localBindResource, id: bid}

		case "StorageTex2D", "StorageTex2DMut", "StorageTex2DArray", "StorageTex2DArrayMut", "StorageTex3D", "StorageTex3DMut":
			g, slot := c.constPair(gargs)
			ro := gname == "StorageTex2D" || gname == "StorageTex2DArray" || gname == "StorageTex3D"
			kind := BindStorageTexRO
			if !ro {
				kind = BindStorageTexRW
			}
			sfmt := c.storageTexFmtOf(gargs[2].Type)
			bid := uint32(len(m.Bindings))
			m.Bindings = append(m.Bindings, Binding{
				ID: bid, Name: pName, Group: g, Slot: slot, Kind: kind,
				ElemType: NoType, Dim: texDimOf(gname), StorageFmt: sfmt, ReadOnly: ro,
			})
			params[p] = entryParamInfo{kind: localBindResource, id: bid}

		case "ComputeCtx", "VertexCtx", "FragmentCtx", "WaveCtx":
			params[p] = entryParamInfo{kind: localBindToken}

		case "IeeeFloatCtx":
			m.Caps.UsesInfNan = true
			params[p] = entryParamInfo{kind: localBindToken}

		case "GlobalId", "LocalId", "WorkgroupId", "NumWorkgroups",
			"LocalIndex", "VertexId", "InstanceId", "FragCoord", "FrontFacing", "SampleIndex":
			gpuT := c.lowerType(inner)
			lid := addEntryLocal(pName, gpuT)
			bk, innerT := builtinInfo(gname, tt)
			ioID := addStageIn(StageIO{Name: pName, Type: innerT, Builtin: bk})
			// Wrap builtin inside its 1-field std.gpu struct (e.g. GlobalId{xyz: ...}).
			pro := []Stmt{{
				Kind: StAssign,
				LHS:  LValue{Local: lid},
				RHS: &Expr{
					Kind: ExConstruct,
					Type: gpuT,
					Args: []*Expr{{Kind: ExStageIn, Type: innerT, Target: ioID}},
				},
			}}
			params[p] = entryParamInfo{kind: localBindValue, local: lid, prologue: pro}

		case "Vertex", "InstanceVertex":
			slotVal, _ := c.constInt(gargs[0].Const.Value)
			vStructT := gargs[1].Type
			gpuT := c.lowerType(inner)
			lid := addEntryLocal(pName, gpuT)
			pro := c.buildVertexInputs(pName, uint32(slotVal), vStructT, gpuT, lid, addStageIn)
			params[p] = entryParamInfo{kind: localBindValue, local: lid, prologue: pro}

		default:
			if m.Stage == StageFragment {
				gpuT := c.lowerType(inner)
				lid := addEntryLocal(pName, gpuT)
				pro := c.buildFragmentVaryingInputs(pName, inner, gpuT, lid, addStageIn)
				params[p] = entryParamInfo{kind: localBindValue, local: lid, prologue: pro}
			}
		}
	}

	// Decode return type -> stage outputs.
	var plan entryOutputPlan
	retMk := b.Locals[mir.ReturnLocal].Type
	switch m.Stage {
	case StageVertex:
		rname, rargs, _ := c.gpuTypeName(retMk)
		posID := addStageOut(StageIO{Name: "position", Type: tt.Vec(tt.F32, 4), Builtin: BuiltinPosition})
		plan.posOutID = posID
		if rname == "ClipPos" {
			plan.isClipPos = true
		} else if rname == "VertexOut" && len(rargs) == 1 {
			plan.isVertexOut = true
			plan.fields = c.buildVaryingOutputs(rargs[0].Type, addStageOut)
		}
	case StageFragment:
		c.buildFragmentOutputs(retMk, &plan, addStageOut)
	}

	return params, plan
}

func (c *compiler) buildVertexInputs(pName string, slot uint32, vStructT types.TypeID, wrapT TypeID, lid LocalID, addStageIn func(StageIO) uint32) []Stmt {
	tab := c.env.Table()
	in := c.env.Interner()
	vty := tab.Get(vStructT)
	if vty.Kind != types.KNamed {
		return nil
	}
	sd, ok := c.env.Items().Get(vty.Item).Decl.(*types.StructDecl)
	if !ok {
		return nil
	}
	lay := c.env.Layout(vStructT)
	vGpuT := c.mod.Types.Get(wrapT).Fields[0].Type
	vFields := c.mod.Types.Get(vGpuT).Fields

	var attrExprs []*Expr
	for i, f := range sd.Fields {
		gfidx, live := c.mapStructField(vStructT, uint32(i))
		if !live {
			continue
		}
		ft, enabled := c.unwrapGPUWhen(c.substFieldType(vty, f.Type))
		if !enabled {
			continue
		}
		aname, aargs, ok := c.gpuTypeName(ft)
		if !ok || aname != "Attr" || len(aargs) != 2 {
			// Explicit padding field: zero-initialize in vertex struct.
			attrExprs = append(attrExprs, &Expr{Kind: ExZero, Type: vFields[gfidx].Type})
			continue
		}
		locVal, _ := c.constArgInt(aargs[0].Const)
		innerMk := aargs[1].Type
		attrGpuT := vFields[gfidx].Type
		innerGpuT := c.mod.Types.Get(attrGpuT).Fields[0].Type
		var off uint32
		if lay != nil && i < len(lay.Fields) {
			off = uint32(lay.Fields[i].Offset)
		}
		ioID := addStageIn(StageIO{
			Name:         fmt.Sprintf("%s_%s", pName, in.Str(f.Name)),
			Type:         innerGpuT,
			Builtin:      BuiltinNone,
			Location:     uint32(locVal),
			Slot:         slot,
			Offset:       off,
			VertexFormat: c.vertexFormatOf(innerMk),
		})
		attrExprs = append(attrExprs, &Expr{
			Kind: ExConstruct,
			Type: attrGpuT,
			Args: []*Expr{{Kind: ExStageIn, Type: innerGpuT, Target: ioID}},
		})
	}
	vExpr := &Expr{Kind: ExConstruct, Type: vGpuT, Args: attrExprs}
	return []Stmt{{
		Kind: StAssign,
		LHS:  LValue{Local: lid},
		RHS:  &Expr{Kind: ExConstruct, Type: wrapT, Args: []*Expr{vExpr}},
	}}
}

func (c *compiler) buildFragmentVaryingInputs(pName string, mkT types.TypeID, gpuT TypeID, lid LocalID, addStageIn func(StageIO) uint32) []Stmt {
	tab := c.env.Table()
	in := c.env.Interner()
	ty := tab.Get(mkT)
	// Struct of varyings -> consecutive locations 0, 1, ...
	if ty.Kind == types.KNamed && c.mod.Types.Get(gpuT).Kind == TyStruct {
		if sd, ok := c.env.Items().Get(ty.Item).Decl.(*types.StructDecl); ok {
			gname, _, isGPU := c.gpuTypeName(mkT)
			if !isGPU || (gname != "Flat" && gname != "NoPerspective") {
				sFields := c.mod.Types.Get(gpuT).Fields
				var fieldExprs []*Expr
				var locIdx uint32
				for i, f := range sd.Fields {
					gfidx, live := c.mapStructField(mkT, uint32(i))
					if !live {
						continue
					}
					ft, enabled := c.unwrapGPUWhen(c.substFieldType(ty, f.Type))
					if !enabled {
						continue
					}
					interp, unwrapped, innerMk := c.varyingInterp(ft)
					fieldGpuT := sFields[gfidx].Type
					innerGpuT := fieldGpuT
					if unwrapped {
						innerGpuT = c.mod.Types.Get(fieldGpuT).Fields[0].Type
					} else {
						_ = innerMk
					}
					ioID := addStageIn(StageIO{
						Name:     fmt.Sprintf("%s_%s", pName, in.Str(f.Name)),
						Type:     innerGpuT,
						Builtin:  BuiltinNone,
						Location: locIdx,
						Interp:   interp,
					})
					locIdx++
					ex := &Expr{Kind: ExStageIn, Type: innerGpuT, Target: ioID}
					if unwrapped {
						ex = &Expr{Kind: ExConstruct, Type: fieldGpuT, Args: []*Expr{ex}}
					}
					fieldExprs = append(fieldExprs, ex)
				}
				return []Stmt{{
					Kind: StAssign,
					LHS:  LValue{Local: lid},
					RHS:  &Expr{Kind: ExConstruct, Type: gpuT, Args: fieldExprs},
				}}
			}
		}
	}
	// Single varying value at location 0.
	interp, unwrapped, _ := c.varyingInterp(mkT)
	innerGpuT := gpuT
	if unwrapped {
		innerGpuT = c.mod.Types.Get(gpuT).Fields[0].Type
	}
	ioID := addStageIn(StageIO{Name: pName, Type: innerGpuT, Location: 0, Interp: interp})
	ex := &Expr{Kind: ExStageIn, Type: innerGpuT, Target: ioID}
	if unwrapped {
		ex = &Expr{Kind: ExConstruct, Type: gpuT, Args: []*Expr{ex}}
	}
	return []Stmt{{Kind: StAssign, LHS: LValue{Local: lid}, RHS: ex}}
}

func (c *compiler) buildVaryingOutputs(mkT types.TypeID, addStageOut func(StageIO) uint32) []outputFieldMap {
	tab := c.env.Table()
	in := c.env.Interner()
	ty := tab.Get(mkT)
	if ty.Kind == types.KNamed && c.mod.Types.Get(c.lowerType(mkT)).Kind == TyStruct {
		if sd, ok := c.env.Items().Get(ty.Item).Decl.(*types.StructDecl); ok {
			gname, _, isGPU := c.gpuTypeName(mkT)
			if !isGPU || (gname != "Flat" && gname != "NoPerspective") {
				var out []outputFieldMap
				var locIdx uint32
				for i, f := range sd.Fields {
					gfidx, live := c.mapStructField(mkT, uint32(i))
					if !live {
						continue
					}
					ft, enabled := c.unwrapGPUWhen(c.substFieldType(ty, f.Type))
					if !enabled {
						continue
					}
					interp, unwrapped, innerMk := c.varyingInterp(ft)
					innerGpuT := c.lowerType(innerMk)
					ioID := addStageOut(StageIO{
						Name:     fmt.Sprintf("out_%s", in.Str(f.Name)),
						Type:     innerGpuT,
						Location: locIdx,
						Interp:   interp,
					})
					locIdx++
					out = append(out, outputFieldMap{fieldIdx: gfidx, ioID: ioID, unwrap: unwrapped})
				}
				return out
			}
		}
	}
	interp, unwrapped, innerMk := c.varyingInterp(mkT)
	innerGpuT := c.lowerType(innerMk)
	ioID := addStageOut(StageIO{Name: "out0", Type: innerGpuT, Location: 0, Interp: interp})
	return []outputFieldMap{{fieldIdx: 0xffffffff, ioID: ioID, unwrap: unwrapped}}
}

func (c *compiler) buildFragmentOutputs(mkT types.TypeID, plan *entryOutputPlan, addStageOut func(StageIO) uint32) {
	if mkT == types.Void {
		return
	}
	gname, _, isGPU := c.gpuTypeName(mkT)
	if isGPU && gname == "FragDepth" {
		ioID := addStageOut(StageIO{Name: "frag_depth", Type: c.mod.Types.F32, Builtin: BuiltinFragDepth})
		plan.fields = []outputFieldMap{{fieldIdx: 0xffffffff, ioID: ioID, unwrap: true}}
		return
	}
	ty := c.env.Table().Get(mkT)
	if ty.Kind == types.KNamed && (!isGPU || (gname != "Vec2f" && gname != "Vec3f" && gname != "Vec4f" &&
		gname != "Vec2i" && gname != "Vec3i" && gname != "Vec4i" &&
		gname != "Vec2u" && gname != "Vec3u" && gname != "Vec4u")) {
		if sd, ok := c.env.Items().Get(ty.Item).Decl.(*types.StructDecl); ok {
			in := c.env.Interner()
			loc := uint32(0)
			for i, f := range sd.Fields {
				gfidx, live := c.mapStructField(mkT, uint32(i))
				if !live {
					continue
				}
				ft, enabled := c.unwrapGPUWhen(c.substFieldType(ty, f.Type))
				if !enabled {
					continue
				}
				fn, _, fg := c.gpuTypeName(ft)
				if fg && fn == "FragDepth" {
					ioID := addStageOut(StageIO{Name: "frag_depth", Type: c.mod.Types.F32, Builtin: BuiltinFragDepth})
					plan.fields = append(plan.fields, outputFieldMap{fieldIdx: gfidx, ioID: ioID, unwrap: true})
				} else {
					gt := c.lowerType(ft)
					ioID := addStageOut(StageIO{Name: in.Str(f.Name), Type: gt, Location: loc})
					plan.fields = append(plan.fields, outputFieldMap{fieldIdx: gfidx, ioID: ioID})
					loc++
				}
			}
			return
		}
	}
	gt := c.lowerType(mkT)
	plan.singleOutID = addStageOut(StageIO{Name: "color0", Type: gt, Location: 0})
	plan.hasSingleOut = true
}

func (c *compiler) varyingInterp(mkT types.TypeID) (InterpKind, bool, types.TypeID) {
	name, args, ok := c.gpuTypeName(mkT)
	if ok && name == "Flat" && len(args) == 1 && !args[0].IsConst {
		return InterpFlat, true, args[0].Type
	}
	if ok && name == "NoPerspective" && len(args) == 1 && !args[0].IsConst {
		return InterpNoPerspective, true, args[0].Type
	}
	return InterpPerspective, false, mkT
}

func builtinInfo(name string, tt *TypeTable) (BuiltinKind, TypeID) {
	switch name {
	case "GlobalId":
		return BuiltinGlobalId, tt.Vec(tt.U32, 3)
	case "LocalId":
		return BuiltinLocalId, tt.Vec(tt.U32, 3)
	case "WorkgroupId":
		return BuiltinWorkgroupId, tt.Vec(tt.U32, 3)
	case "NumWorkgroups":
		return BuiltinNumWorkgroups, tt.Vec(tt.U32, 3)
	case "LocalIndex":
		return BuiltinLocalIndex, tt.U32
	case "VertexId":
		return BuiltinVertexId, tt.U32
	case "InstanceId":
		return BuiltinInstanceId, tt.U32
	case "FragCoord":
		return BuiltinFragCoord, tt.Vec(tt.F32, 4)
	case "FrontFacing":
		return BuiltinFrontFacing, tt.Bool
	case "SampleIndex":
		return BuiltinSampleIndex, tt.U32
	}
	return BuiltinNone, tt.U32
}

func texDimOf(name string) TexDim {
	switch name {
	case "Texture2D", "DepthTexture2D", "StorageTex2D", "StorageTex2DMut":
		return Dim2D
	case "Texture2DArray", "DepthTexture2DArray", "StorageTex2DArray", "StorageTex2DArrayMut":
		return Dim2DArray
	case "Texture3D", "StorageTex3D", "StorageTex3DMut":
		return Dim3D
	case "TextureCube", "DepthTextureCube":
		return DimCube
	case "TextureCubeArray":
		return DimCubeArray
	case "Texture2DMS":
		return Dim2DMS
	}
	return Dim2D
}

func (c *compiler) storageTexFmtOf(t types.TypeID) StorageTexFmt {
	name, _, ok := c.gpuTypeName(t)
	if !ok {
		return FmtNone
	}
	switch name {
	case "FmtRgba8Unorm":
		return FmtRgba8Unorm
	case "FmtRgba8Snorm":
		return FmtRgba8Snorm
	case "FmtRgba8Uint":
		return FmtRgba8Uint
	case "FmtRgba8Sint":
		return FmtRgba8Sint
	case "FmtRgba16Float":
		return FmtRgba16Float
	case "FmtRgba16Uint":
		return FmtRgba16Uint
	case "FmtRgba16Sint":
		return FmtRgba16Sint
	case "FmtRgba32Float":
		return FmtRgba32Float
	case "FmtRgba32Uint":
		return FmtRgba32Uint
	case "FmtR32Float":
		return FmtR32Float
	case "FmtR32Uint":
		return FmtR32Uint
	case "FmtR32Sint":
		return FmtR32Sint
	case "FmtRg32Float":
		return FmtRg32Float
	case "FmtRg32Uint":
		return FmtRg32Uint
	}
	return FmtNone
}

func (c *compiler) vertexFormatOf(t types.TypeID) VertexFormat {
	switch t {
	case types.F32:
		return VtxFmtFloat32
	case types.I32:
		return VtxFmtSint32
	case types.U32:
		return VtxFmtUint32
	}
	name, _, ok := c.gpuTypeName(t)
	if !ok {
		return VtxFmtNone
	}
	switch name {
	case "Vec2f":
		return VtxFmtFloat32x2
	case "Vec3f":
		return VtxFmtFloat32x3
	case "Vec4f":
		return VtxFmtFloat32x4
	case "Vec2i":
		return VtxFmtSint32x2
	case "Vec3i":
		return VtxFmtSint32x3
	case "Vec4i":
		return VtxFmtSint32x4
	case "Vec2u":
		return VtxFmtUint32x2
	case "Vec3u":
		return VtxFmtUint32x3
	case "Vec4u":
		return VtxFmtUint32x4
	case "Unorm8x2":
		return VtxFmtUnorm8x2
	case "Unorm8x4":
		return VtxFmtUnorm8x4
	case "Snorm8x2":
		return VtxFmtSnorm8x2
	case "Snorm8x4":
		return VtxFmtSnorm8x4
	case "Uint8x2":
		return VtxFmtUint8x2
	case "Uint8x4":
		return VtxFmtUint8x4
	case "Sint8x2":
		return VtxFmtSint8x2
	case "Sint8x4":
		return VtxFmtSint8x4
	case "Unorm16x2":
		return VtxFmtUnorm16x2
	case "Unorm16x4":
		return VtxFmtUnorm16x4
	case "Snorm16x2":
		return VtxFmtSnorm16x2
	case "Snorm16x4":
		return VtxFmtSnorm16x4
	case "Float16x2":
		return VtxFmtFloat16x2
	case "Float16x4":
		return VtxFmtFloat16x4
	}
	return VtxFmtNone
}

// inferCapabilities scans the completed Module to derive exact minimal hardware
// requirements (never raising the baseline for unused features).
func inferCapabilities(m *Module) []*diag.Diagnostic {
	tt := m.Types
	caps := &m.Caps

	for _, b := range m.Bindings {
		switch b.Kind {
		case BindAccelStruct:
			caps.UsesRayQuery = true
		case BindStorageTexRO, BindStorageTexRW:
			caps.UsesStorageTex = true
		case BindStorageRO, BindStorageRW:
			if b.ElemType != NoType && tt.Get(b.ElemType).HasF16 {
				caps.UsesF16Storage = true
			}
		case BindUniform, BindDynamicUniform:
			if b.ElemType != NoType && tt.Get(b.ElemType).HasF16 {
				caps.UsesF16Uniform = true
			}
		}
		if b.Dim == Dim3D {
			caps.UsesTex3D = true
		}
	}
	if m.Immediate != nil && tt.Get(m.Immediate.Type).HasF16 {
		caps.UsesF16Uniform = true
	}
	for _, w := range m.Workgroups {
		if w.Type != NoType && tt.Get(w.Type).HasF16 {
			caps.UsesF16Arith = true
		}
	}
	for _, in := range m.Inputs {
		if in.Type != NoType && tt.Get(in.Type).HasF16 {
			caps.UsesF16Arith = true
		}
	}
	for _, out := range m.Outputs {
		if out.Type != NoType && tt.Get(out.Type).HasF16 {
			caps.UsesF16Arith = true
		}
	}

	// Prune dead prologue assignments for unused VertexId/InstanceId inputs so
	// unused parameters do not emit DrawParameters capability.
	pruneUnusedDrawParams(m)

	usesSubgroupId := false
	var diags []*diag.Diagnostic
	exprHasF16 := func(e *Expr) bool {
		return e != nil && e.Type != NoType && tt.Get(e.Type).HasF16
	}
	var walkExpr func(*Expr)
	walkExpr = func(e *Expr) {
		if e == nil {
			return
		}
		if exprHasF16(e) {
			switch e.Kind {
			case ExUnary, ExBinary, ExMath, ExCast, ExConst, ExSelect, ExZero, ExConstruct, ExIndex:
				caps.UsesF16Arith = true
			}
		} else if e.Kind == ExBinary || e.Kind == ExUnary || e.Kind == ExMath || e.Kind == ExSelect {
			if exprHasF16(e.A) || exprHasF16(e.B) || exprHasF16(e.C) {
				caps.UsesF16Arith = true
			}
			for _, a := range e.Args {
				if exprHasF16(a) {
					caps.UsesF16Arith = true
				}
			}
		}
		switch e.Kind {
		case ExStageIn:
			if int(e.Target) < len(m.Inputs) {
				bk := m.Inputs[e.Target].Builtin
				if bk == BuiltinVertexId || bk == BuiltinInstanceId {
					caps.UsesDrawParams = true
				}
			}
		case ExCast:
			if e.CastOp == CastF32ToF16 || e.CastOp == CastF16ToF32 ||
				e.CastOp == BitcastF16ToU16 || e.CastOp == BitcastU16ToF16 {
				caps.UsesF16Arith = true
			}
		case ExRayQueryGet:
			caps.UsesRayQuery = true
		case ExWaveOp:
			caps.SubgroupOps |= waveOpCapability(e.WaveOp)
			if e.WaveOp == WaveBroadcast && len(e.Args) >= 2 && e.Args[1].Kind != ExConst {
				// Non-constant broadcast lane lowers to OpGroupNonUniformShuffle on SPIR-V
				// for full Vulkan 1.3 portability without subgroupBroadcastDynamicId.
				caps.SubgroupOps |= SubgroupOpShuffle
			}
			if e.WaveOp == WaveSubgroupId || e.WaveOp == WaveNumSubgroups {
				usesSubgroupId = true
				if m.Stage != StageCompute {
					diags = append(diags, diag.New(diag.E1301, m.Span, "WaveCtx.SubgroupId and WaveCtx.NumSubgroups are only valid in compute shaders"))
				}
			}
		}
		walkExpr(e.A)
		walkExpr(e.B)
		walkExpr(e.C)
		walkExpr(e.D)
		for _, a := range e.Args {
			walkExpr(a)
		}
	}

	var walkStmts func([]Stmt)
	walkStmts = func(stmts []Stmt) {
		for i := range stmts {
			st := &stmts[i]
			switch st.Kind {
			case StRayQueryInit, StRayQueryProceed, StRayQueryConfirm, StRayQueryTerminate:
				caps.UsesRayQuery = true
			case StBarrier:
				if st.Barrier == BarrierSubgroup {
					caps.SubgroupOps |= SubgroupOpBasic
				}
			}
			for _, step := range st.LHS.Steps {
				if step.IsIndex {
					walkExpr(step.Index)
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

	for _, pv := range m.Privates {
		if pv.Type != NoType && tt.Get(pv.Type).HasF16 {
			caps.UsesF16Arith = true
		}
	}

	for _, fn := range m.Funcs {
		for _, l := range fn.Locals {
			if l.IsRayQuery {
				caps.UsesRayQuery = true
			}
			if l.Type != NoType && tt.Get(l.Type).HasF16 {
				caps.UsesF16Arith = true
			}
		}
		walkStmts(fn.Body)
	}

	// HLSL emulates WaveSubgroupId/WaveNumSubgroups via a 4-byte groupshared counter.
	if usesSubgroupId && m.Stage == StageCompute {
		caps.WorkgroupBytes += 4
	}

	if caps.WorkgroupBytes > 32768 {
		diags = append(diags, diag.New(diag.E1302, m.Span, fmt.Sprintf("total workgroup shared memory (%d bytes) exceeds portable 32768-byte limit", caps.WorkgroupBytes)))
	}
	if caps.ImmediateSize > 128 {
		diags = append(diags, diag.New(diag.E1302, m.Span, fmt.Sprintf("immediate block size (%d bytes) exceeds portable 128-byte limit", caps.ImmediateSize)))
	}
	return diags
}

// pruneUnusedDrawParams removes dead entry prologue loads of VertexId and
// InstanceId when the shader never reads them.
func pruneUnusedDrawParams(m *Module) {
	if m.Stage != StageVertex || int(m.EntryFunc) >= len(m.Funcs) {
		return
	}
	fn := m.Funcs[m.EntryFunc]
	reads := make([]int, len(fn.Locals))
	var scanExpr func(*Expr)
	scanExpr = func(e *Expr) {
		if e == nil {
			return
		}
		if e.Kind == ExLocal && int(e.Local) < len(reads) {
			reads[e.Local]++
		}
		scanExpr(e.A)
		scanExpr(e.B)
		scanExpr(e.C)
		scanExpr(e.D)
		for _, a := range e.Args {
			scanExpr(a)
		}
	}
	var scanStmts func([]Stmt)
	scanStmts = func(stmts []Stmt) {
		for i := range stmts {
			st := &stmts[i]
			for _, step := range st.LHS.Steps {
				if step.IsIndex {
					scanExpr(step.Index)
				}
			}
			scanExpr(st.RHS)
			scanExpr(st.Index)
			scanExpr(st.Index2)
			scanExpr(st.Layer)
			scanExpr(st.Value)
			scanExpr(st.Cmp)
			scanExpr(st.Cond)
			scanExpr(st.RQFlags)
			scanExpr(st.RQMask)
			scanExpr(st.RQOrig)
			scanExpr(st.RQTMin)
			scanExpr(st.RQDir)
			scanExpr(st.RQTMax)
			for _, a := range st.Args {
				scanExpr(a)
			}
			scanStmts(st.Then)
			scanStmts(st.Else)
			for ci := range st.Cases {
				scanStmts(st.Cases[ci].Body)
			}
			scanStmts(st.Default)
			scanStmts(st.Body)
		}
	}
	scanStmts(fn.Body)
	isDrawParamPrologue := func(st *Stmt) bool {
		if st.Kind != StAssign || st.LHS.IsPrivate || len(st.LHS.Steps) != 0 || reads[st.LHS.Local] != 0 {
			return false
		}
		if st.RHS == nil || st.RHS.Kind != ExConstruct || len(st.RHS.Args) != 1 {
			return false
		}
		arg := st.RHS.Args[0]
		if arg == nil || arg.Kind != ExStageIn || int(arg.Target) >= len(m.Inputs) {
			return false
		}
		bk := m.Inputs[arg.Target].Builtin
		return bk == BuiltinVertexId || bk == BuiltinInstanceId
	}
	var kept []Stmt
	for i := range fn.Body {
		if !isDrawParamPrologue(&fn.Body[i]) {
			kept = append(kept, fn.Body[i])
		}
	}
	fn.Body = kept
}

func waveOpCapability(op WaveOp) uint32 {
	switch op {
	case WaveSize, WaveLaneIndex, WaveIsFirst, WaveSubgroupId, WaveNumSubgroups:
		return SubgroupOpBasic
	case WaveAll, WaveAny, WaveAllEqualU32:
		return SubgroupOpBasic | SubgroupOpVote
	case WaveBallot, WaveBallotCount, WaveBallotFindLsb, WaveBroadcastFirst, WaveBroadcast, WavePrefixCountBits:
		return SubgroupOpBasic | SubgroupOpBallot
	case WaveAdd, WaveMin, WaveMax, WavePrefixAdd, WaveBitOr, WaveBitAnd, WaveBitXor:
		return SubgroupOpBasic | SubgroupOpArithmetic
	case WaveShuffle, WaveShuffleXor:
		return SubgroupOpBasic | SubgroupOpShuffle
	case WaveShuffleDown, WaveShuffleUp:
		return SubgroupOpBasic | SubgroupOpShuffleRelative
	case WaveQuadSwapX, WaveQuadSwapY, WaveQuadSwapDiag:
		return SubgroupOpBasic | SubgroupOpQuad
	}
	return SubgroupOpBasic
}
