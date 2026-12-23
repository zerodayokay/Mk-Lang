// Why: `shader` and `gpu` functions must obey the portable GPU subset, valid
// stage/binding/workgroup signatures, non-recursion, and host intrinsic rules
// (ShaderOf, BytesOf, SliceBytes, VertexLayoutOf) at check time.
//
// What: gpuDecl (stage-5 signature & binding/workgroup validation),
// isGPUStdIntrinsic (exemption for std.gpu's CPU-backed intrinsic bodies),
// gpuCallCheck / gpuShaderValueCheck / gpuBodyCheck (stage-6 subset rules),
// shaderOfItem / shaderOfArgRule / gpuHostIntrinsicCall, and checkGPURecursion.
//
// How: `gpuDecl` populates Sig.GPU / Sig.Shader and validates stage parameters
// and layouts; stage-6 checks enforce the GPU subset inside `u.inGPU` units
// and validate host intrinsics at every call site.

package check

import (
	"fmt"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/resolve"
	"mk/internal/source"
	"mk/internal/types"
)

// gpuDecl populates Sig.GPU and Sig.Shader on a FuncDecl and checks its
// GPU/shader signature rules (E1301, E1302, E1303).
func (m *Module) gpuDecl(it *types.Item, x *tctx, n *ast.FuncDecl) {
	if !n.GPU && n.Shader == nil {
		return
	}
	fd, ok := it.Decl.(*types.FuncDecl)
	if !ok || n.Sig == nil {
		return
	}
	fd.Sig.GPU = n.GPU
	if n.Shader != nil {
		stage := types.ShaderStage(n.Shader.Stage)
		sh := &types.ShaderInfo{Stage: stage}
		if stage == types.ShaderCompute {
			for i := 0; i < 3; i++ {
				if n.Shader.Workgroup[i] != nil {
					arg, ok := x.constArg(n.Shader.Workgroup[i], types.Int)
					if ok {
						sh.Workgroup[i] = arg
					}
				}
			}
		}
		fd.Sig.Shader = sh
	}
	sig := &fd.Sig
	if sig.Errors != types.EmptyErrors {
		x.errorf(diag.E1301, n.Sig.Span(), "a `gpu` or `shader` function cannot return an error union (`E!T`)")
	}
	if n.Naked {
		x.errorf(diag.E1301, n.Sig.Span(), "a `gpu` or `shader` function cannot be `naked`")
	}
	if n.Sig.Cpu != nil {
		x.errorf(diag.E1301, n.Sig.Cpu.Span(), "a `gpu` or `shader` function cannot have a `cpu` clause")
	}
	if n.Sig.Section != nil {
		x.errorf(diag.E1301, n.Sig.Section.Span(), "a `gpu` or `shader` function cannot have a `section` clause")
	}
	if fd.Bodiless && !m.mod.Std {
		x.errorf(diag.E1301, n.Sig.Span(), "a `gpu` or `shader` function must have a body")
	}
	if n.GPU {
		for _, p := range sig.Params {
			if p.Const {
				pAt := p.Span
				if pAt.IsEmpty() {
					pAt = n.Sig.Span()
				}
				x.errorf(diag.E1301, pAt, "a `gpu` function cannot take a `const` value parameter; use a generic `[const N: T]` parameter")
			}
		}
		if sig.Result != types.NoType && sig.Result != types.Poison {
			if k := m.c.cfg.Types.Kind(sig.Result); k == types.KRef || k == types.KMut {
				x.errorf(diag.E1301, n.Sig.Span(), "a `gpu` function cannot return a reference (`&T` or `mut T`)")
			}
		}
		if !m.c.isGPUStdIntrinsic(it) {
			m.later(it, func() {
				for _, p := range sig.Params {
					if p.Type == types.NoType || p.Type == types.Poison || !m.c.closed(p.Type) {
						continue
					}
					if reason := m.c.gpuForbiddenType(p.Type, true); reason != "" {
						pAt := p.Span
						if pAt.IsEmpty() {
							pAt = n.Sig.Span()
						}
						m.Diags = append(m.Diags, diag.New(diag.E1301, pAt, fmt.Sprintf("`gpu` parameter `%s` has unsupported type `%s`: %s", m.c.cfg.Interner.Str(p.Name), m.c.cfg.Types.TypeString(p.Type, nil), reason)))
					}
				}
				if sig.Result != types.NoType && sig.Result != types.Poison && m.c.closed(sig.Result) {
					if reason := m.c.gpuForbiddenType(sig.Result, false); reason != "" {
						m.Diags = append(m.Diags, diag.New(diag.E1301, n.Sig.Span(), fmt.Sprintf("`gpu` return type `%s` is unsupported: %s", m.c.cfg.Types.TypeString(sig.Result, nil), reason)))
					}
				}
			})
		}
	}
	if n.Shader == nil {
		return
	}
	if n.Sig.Name != nil && n.Sig.Name.Owner != nil {
		x.errorf(diag.E1303, n.Sig.Name.Span(), "a `shader` entry point must be a top-level function, not a method")
	}
	if len(n.Sig.Contracts) > 0 {
		x.errorf(diag.E1301, n.Sig.Contracts[0].Span(), "a `shader` entry point cannot declare contracts")
	}
	// Validate compute workgroup dimensions after layouts settle (handles CASizeOf too).
	m.later(it, func() {
		if sig.Shader.Stage == types.ShaderCompute {
			var dims [3]int64
			allConst := true
			for i := 0; i < 3; i++ {
				a := sig.Shader.Workgroup[i]
				v, ok := m.c.gpuConstInt(a)
				if !ok {
					if a.Kind != types.CAParam {
						at := n.Shader.Span()
						if n.Shader.Workgroup[i] != nil {
							at = n.Shader.Workgroup[i].Span()
						}
						m.Diags = append(m.Diags, diag.New(diag.E1303, at, "compute workgroup dimension must be a compile-time constant in 1..1024"))
					}
					allConst = false
					continue
				}
				if v < 1 || v > 1024 {
					at := n.Shader.Span()
					if n.Shader.Workgroup[i] != nil {
						at = n.Shader.Workgroup[i].Span()
					}
					m.Diags = append(m.Diags, diag.New(diag.E1303, at, fmt.Sprintf("compute workgroup dimension %d must be in 1..1024", v)))
					allConst = false
				}
				dims[i] = v
			}
			if allConst && dims[0]*dims[1]*dims[2] > 1024 {
				m.Diags = append(m.Diags, diag.New(diag.E1303, n.Shader.Span(), fmt.Sprintf("compute workgroup invocation count %d*%d*%d=%d exceeds portable limit 1024", dims[0], dims[1], dims[2], dims[0]*dims[1]*dims[2])))
			}
		}
		m.c.checkShaderSignature(&m.Diags, sig, n.Sig.Span(), nil)
	})
}

// CheckShaderSignature validates a concrete (possibly monomorphized) shader
// signature after generic substitution. Called by driver post-mono so generic
// host helpers invoking ShaderOf(K[N, G, T]) cannot bypass E1302/E1303.
func (c *Checker) CheckShaderSignature(sig *types.Signature, at source.Span, instArgs []types.GenericArg) []*diag.Diagnostic {
	var ds []*diag.Diagnostic
	c.checkShaderSignature(&ds, sig, at, instArgs)
	return ds
}

// CheckGPUHostIntrinsic validates a concrete (post-mono) call to BytesOf,
// SliceBytes, SliceBytesMut, or VertexLayoutOf so generic wrappers (including
// std.gpu's UploadTyped/ReadTyped/WriteTyped) cannot bypass E1302.
func (c *Checker) CheckGPUHostIntrinsic(name string, t types.TypeID, at source.Span) []*diag.Diagnostic {
	var ds []*diag.Diagnostic
	switch name {
	case "BytesOf", "SliceBytes", "SliceBytesMut":
		c.checkGPUByteView(nil, &ds, at, t, name, types.NoModule, recorder{})
	case "VertexLayoutOf":
		usedLocs := map[int64]bool{}
		c.checkVertexStruct(&ds, at, t, usedLocs)
	}
	return ds
}

// CheckGPUForbiddenType validates a concrete GPU type post-mono (for generic
// `gpu` helpers instantiated with forbidden types like i64/f64/str/fn).
func (c *Checker) CheckGPUForbiddenType(t types.TypeID, allowRef bool) string {
	return c.gpuForbiddenType(t, allowRef)
}

// checkShaderSignature validates a shader entry point's parameters, binding
// slots, vertex inputs, workgroup byte size, and stage return type.
// When instArgs is non-nil, generic parameters are substituted before checking.
func (c *Checker) checkShaderSignature(sink *[]*diag.Diagnostic, sig *types.Signature, at source.Span, instArgs []types.GenericArg) {
	if sig == nil || sig.Shader == nil {
		return
	}
	stage := sig.Shader.Stage
	if stage == types.ShaderCompute && len(instArgs) > 0 {
		// Validate instantiated generic workgroup dimensions.
		var dims [3]int64
		allConst := true
		for i := 0; i < 3; i++ {
			a := sig.Shader.Workgroup[i]
			if a.Kind == types.CAParam && int(a.Param) < len(instArgs) && instArgs[a.Param].IsConst {
				a = instArgs[a.Param].Const
			}
			v, ok := c.gpuConstInt(a)
			if !ok {
				if a.Kind != types.CAParam {
					*sink = append(*sink, diag.New(diag.E1303, at, "instantiated compute workgroup dimension must be a compile-time constant in 1..1024"))
				}
				allConst = false
				continue
			}
			if v < 1 || v > 1024 {
				*sink = append(*sink, diag.New(diag.E1303, at, fmt.Sprintf("instantiated compute workgroup dimension %d must be in 1..1024", v)))
				allConst = false
			}
			dims[i] = v
		}
		if allConst && dims[0]*dims[1]*dims[2] > 1024 {
			*sink = append(*sink, diag.New(diag.E1303, at, fmt.Sprintf("instantiated compute workgroup count %d*%d*%d=%d exceeds limit 1024", dims[0], dims[1], dims[2], dims[0]*dims[1]*dims[2])))
		}
	}

	type bindKey struct{ g, b int64 }
	usedBindings := map[bindKey]string{}
	dynByGroup := map[int64]int{}
	usedVertexSlots := map[int64]bool{}
	usedVertexLocs := map[int64]bool{}
	immediates := 0
	var workgroupBytes uint64
	varyings := 0

	checkGB := func(pAt source.Span, pName string, args []types.GenericArg, record bool) (int64, bool) {
		if len(args) < 2 || !args[0].IsConst || !args[1].IsConst {
			return 0, false
		}
		g, gok := c.gpuConstInt(args[0].Const)
		b, bok := c.gpuConstInt(args[1].Const)
		if !gok || !bok {
			return 0, false
		}
		if g < 0 || g > 3 {
			*sink = append(*sink, diag.New(diag.E1303, pAt, fmt.Sprintf("binding group %d on `%s` must be in 0..3", g, pName)))
			return 0, false
		}
		if b < 0 || b > 15 {
			*sink = append(*sink, diag.New(diag.E1303, pAt, fmt.Sprintf("binding slot %d on `%s` must be in 0..15", b, pName)))
			return 0, false
		}
		if record {
			k := bindKey{g, b}
			if prev, dup := usedBindings[k]; dup {
				*sink = append(*sink, diag.New(diag.E1303, pAt, fmt.Sprintf("duplicate GPU binding (group %d, binding %d) on `%s` (already used by `%s`)", g, b, pName, prev)))
			} else {
				usedBindings[k] = pName
			}
		}
		return g, true
	}

	for _, p := range sig.Params {
		pAt := p.Span
		if pAt.IsEmpty() {
			pAt = at
		}
		pName := c.cfg.Interner.Str(p.Name)
		if p.Const {
			*sink = append(*sink, diag.New(diag.E1303, pAt, "shader parameter `"+pName+"` cannot be `const`; use a generic `[const N: int]` parameter"))
			continue
		}
		pt := p.Type
		if len(instArgs) > 0 {
			pt = c.subst(pt, instArgs, types.NoType)
		}
		if pt == types.NoType || pt == types.Poison {
			continue
		}
		conditionalOpen := false
		skipped := false
		for {
			elem, enabled, known, isWhen := c.gpuWhen(pt)
			if !isWhen {
				break
			}
			if known {
				if !enabled {
					skipped = true
					break
				}
				pt = elem
				continue
			}
			conditionalOpen = true
			pt = elem
		}
		if skipped || pt == types.NoType || pt == types.Poison {
			continue
		}
		isMut := false
		inner := pt
		if k := c.cfg.Types.Kind(pt); k == types.KMut {
			isMut = true
			inner = c.cfg.Types.Get(pt).Elem
		} else if k == types.KRef {
			*sink = append(*sink, diag.New(diag.E1303, pAt, "shader parameter `"+pName+"` cannot be `&T`; pass GPU resource handles by value (or `mut Workgroup[T]` for shared memory)"))
			continue
		}

		name, args, isGPU := c.gpuTypeName(inner)
		if isMut && (!isGPU || name != "Workgroup") {
			*sink = append(*sink, diag.New(diag.E1303, pAt, "only `mut gpu.Workgroup[T]` may be a `mut` shader parameter"))
			continue
		}
		if !isGPU {
			if stage == types.ShaderFragment {
				if !conditionalOpen {
					varyings++
					if varyings > 1 {
						*sink = append(*sink, diag.New(diag.E1303, pAt, "a fragment shader takes at most one varying input struct (combine fields into one struct)"))
						continue
					}
				}
				c.checkVaryingType(sink, pAt, inner)
				continue
			}
			*sink = append(*sink, diag.New(diag.E1303, pAt, fmt.Sprintf("invalid %s shader parameter `%s` of type `%s`", stage.String(), pName, c.cfg.Types.TypeString(pt, nil))))
			continue
		}

		switch name {
		case "Uniform":
			checkGB(pAt, pName, args, !conditionalOpen)
			if len(args) == 3 && !args[2].IsConst {
				c.checkGPUBufferType(sink, pAt, args[2].Type, gpuLayoutUniform, "`Uniform`")
			}
		case "DynamicUniform":
			if g, ok := checkGB(pAt, pName, args, !conditionalOpen); ok && !conditionalOpen {
				dynByGroup[g]++
				if dynByGroup[g] > 4 {
					*sink = append(*sink, diag.New(diag.E1303, pAt, fmt.Sprintf("bind group %d has more than 4 `DynamicUniform` bindings (portable std.gpu limit is 4)", g)))
				}
			}
			if len(args) == 3 && !args[2].IsConst {
				c.checkGPUBufferType(sink, pAt, args[2].Type, gpuLayoutDynamicUniform, "`DynamicUniform`")
			}
		case "Storage":
			checkGB(pAt, pName, args, !conditionalOpen)
			if len(args) == 3 && !args[2].IsConst {
				c.checkGPUBufferType(sink, pAt, args[2].Type, gpuLayoutStorage, "`Storage`")
			}
		case "StorageMut":
			if stage != types.ShaderCompute {
				*sink = append(*sink, diag.New(diag.E1303, pAt, "`StorageMut` is only allowed in compute shaders (std.gpu forbids writable storage in vertex/fragment stages)"))
			}
			checkGB(pAt, pName, args, !conditionalOpen)
			if len(args) == 3 && !args[2].IsConst {
				c.checkGPUBufferType(sink, pAt, args[2].Type, gpuLayoutStorage, "`StorageMut`")
			}
		case "Immediate":
			if !conditionalOpen {
				immediates++
				if immediates > 1 {
					*sink = append(*sink, diag.New(diag.E1303, pAt, "a shader can declare at most one `gpu.Immediate[T]` parameter"))
				}
			}
			if len(args) == 1 && !args[0].IsConst {
				c.checkGPUBufferType(sink, pAt, args[0].Type, gpuLayoutImmediate, "`Immediate`")
			}
		case "Workgroup":
			if stage != types.ShaderCompute {
				*sink = append(*sink, diag.New(diag.E1303, pAt, "`gpu.Workgroup` is only allowed in compute shaders"))
			}
			if !isMut {
				*sink = append(*sink, diag.New(diag.E1303, pAt, "workgroup memory parameter `"+pName+"` must be `mut gpu.Workgroup[T]`"))
			}
			if len(args) == 1 && !args[0].IsConst && c.closed(args[0].Type) && !c.sizeOnCycle(args[0].Type) {
				c.checkWorkgroupType(sink, pAt, args[0].Type)
				if !conditionalOpen {
					sz := c.Layout(args[0].Type).Shape.Size
					workgroupBytes += sz
					if workgroupBytes > 32768 {
						*sink = append(*sink, diag.New(diag.E1302, pAt, fmt.Sprintf("total workgroup shared memory (%d bytes) exceeds portable 32768-byte limit", workgroupBytes)))
					}
				}
			}
		case "AccelStruct":
			if stage != types.ShaderCompute {
				*sink = append(*sink, diag.New(diag.E1303, pAt, "`gpu.AccelStruct` inline ray queries are only allowed in compute shaders"))
			}
			checkGB(pAt, pName, args, !conditionalOpen)
		case "Texture2D", "Texture2DArray", "Texture3D", "TextureCube", "TextureCubeArray", "Texture2DMS":
			checkGB(pAt, pName, args, !conditionalOpen)
			if len(args) == 3 && !args[2].IsConst && c.closed(args[2].Type) {
				switch args[2].Type {
				case types.F32, types.U32, types.I32:
				default:
					*sink = append(*sink, diag.New(diag.E1302, pAt, "sampled texture elements must be f32, u32 or i32"))
				}
			}
		case "SamplerBind", "CompareSamplerBind", "DepthTexture2D", "DepthTexture2DArray", "DepthTextureCube":
			checkGB(pAt, pName, args, !conditionalOpen)
		case "StorageTex2D", "StorageTex2DArray", "StorageTex3D":
			checkGB(pAt, pName, args, !conditionalOpen)
			if len(args) == 3 && !args[2].IsConst && c.closed(args[2].Type) && !c.gpuStorageTexFmtValid(args[2].Type) {
				*sink = append(*sink, diag.New(diag.E1302, pAt, "invalid storage texture format tag `"+c.cfg.Types.TypeString(args[2].Type, nil)+"`"))
			}
		case "StorageTex2DMut", "StorageTex2DArrayMut", "StorageTex3DMut":
			if stage != types.ShaderCompute {
				*sink = append(*sink, diag.New(diag.E1303, pAt, "`"+name+"` writable storage texture is only allowed in compute shaders"))
			}
			checkGB(pAt, pName, args, !conditionalOpen)
			if len(args) == 3 && !args[2].IsConst && c.closed(args[2].Type) && !c.gpuStorageTexFmtValid(args[2].Type) {
				*sink = append(*sink, diag.New(diag.E1302, pAt, "invalid storage texture format tag `"+c.cfg.Types.TypeString(args[2].Type, nil)+"`"))
			}
		case "GlobalId", "LocalId", "WorkgroupId", "NumWorkgroups", "LocalIndex", "ComputeCtx":
			if stage != types.ShaderCompute {
				*sink = append(*sink, diag.New(diag.E1303, pAt, "`gpu."+name+"` is only valid in compute shaders"))
			}
		case "VertexId", "InstanceId", "VertexCtx":
			if stage != types.ShaderVertex {
				*sink = append(*sink, diag.New(diag.E1303, pAt, "`gpu."+name+"` is only valid in vertex shaders"))
			}
		case "Vertex", "InstanceVertex":
			if stage != types.ShaderVertex {
				*sink = append(*sink, diag.New(diag.E1303, pAt, "`gpu."+name+"` is only valid in vertex shaders"))
			}
			if len(args) == 2 && args[0].IsConst && !args[1].IsConst {
				if slot, ok := c.gpuConstInt(args[0].Const); ok {
					if slot < 0 || slot > 15 {
						*sink = append(*sink, diag.New(diag.E1303, pAt, fmt.Sprintf("vertex buffer slot %d must be in 0..15", slot)))
					} else if !conditionalOpen {
						if usedVertexSlots[slot] {
							*sink = append(*sink, diag.New(diag.E1303, pAt, fmt.Sprintf("duplicate vertex buffer slot %d", slot)))
						} else {
							usedVertexSlots[slot] = true
						}
					}
				} else if args[0].Const.Kind != types.CAParam {
					*sink = append(*sink, diag.New(diag.E1303, pAt, "vertex buffer slot must be a compile-time constant in 0..15"))
				}
				locs := usedVertexLocs
				if conditionalOpen {
					locs = nil
				}
				c.checkVertexStruct(sink, pAt, args[1].Type, locs)
			}
		case "FragCoord", "FrontFacing", "SampleIndex", "FragmentCtx":
			if stage != types.ShaderFragment {
				*sink = append(*sink, diag.New(diag.E1303, pAt, "`gpu."+name+"` is only valid in fragment shaders"))
			}
		case "WaveCtx", "IeeeFloatCtx":
			// Valid in compute, vertex, and fragment stages (runtime checks stage support).
		default:
			if stage == types.ShaderFragment {
				if !conditionalOpen {
					varyings++
					if varyings > 1 {
						*sink = append(*sink, diag.New(diag.E1303, pAt, "a fragment shader takes at most one varying input"))
						continue
					}
				}
				c.checkVaryingType(sink, pAt, inner)
			} else {
				*sink = append(*sink, diag.New(diag.E1303, pAt, fmt.Sprintf("invalid %s shader parameter `%s` of type `gpu.%s`", stage.String(), pName, name)))
			}
		}
	}

	// Validate return type by stage.
	res := sig.Result
	if len(instArgs) > 0 {
		res = c.subst(res, instArgs, types.NoType)
	}
	if res == types.NoType || res == types.Poison {
		return
	}
	switch stage {
	case types.ShaderCompute:
		if res != types.Void {
			*sink = append(*sink, diag.New(diag.E1303, at, "a compute shader must return `void`, found `"+c.cfg.Types.TypeString(res, nil)+"`"))
		}
	case types.ShaderVertex:
		rname, rargs, ok := c.gpuTypeName(res)
		if !ok || (rname != "ClipPos" && rname != "VertexOut") {
			*sink = append(*sink, diag.New(diag.E1303, at, "a vertex shader must return `gpu.ClipPos` or `gpu.VertexOut[Varyings]`, found `"+c.cfg.Types.TypeString(res, nil)+"`"))
		} else if rname == "VertexOut" && len(rargs) == 1 && !rargs[0].IsConst {
			c.checkVaryingType(sink, at, rargs[0].Type)
		}
	case types.ShaderFragment:
		c.checkFragmentOutputType(sink, at, res)
	}
}

// isGPUStdIntrinsic reports whether it is a std.gpu compiler-recognized GPU
// intrinsic whose CPU body (in std/gpu/math_*.mk or shader_types.mk) is
// allowed to call std.math / Panic on CPU while lowering directly in gpuir.
func (c *Checker) isGPUStdIntrinsic(it *types.Item) bool {
	if it == nil || it.Kind != types.KindFunc {
		return false
	}
	m := c.cfg.Items.Module(it.Module)
	if m == nil || m.Path != gpuModPath {
		return false
	}
	if it.Owner != types.NoItem {
		owner := c.cfg.Items.Get(it.Owner)
		if owner == nil {
			return false
		}
		oname := c.cfg.Interner.Str(owner.Name)
		switch oname {
		case "ComputeCtx", "FragmentCtx", "VertexCtx", "WaveCtx", "IeeeFloatCtx",
			"Uniform", "DynamicUniform", "Storage", "StorageMut", "Immediate", "Workgroup",
			"AccelStruct", "RayQuery",
			"SamplerBind", "CompareSamplerBind",
			"Texture2D", "Texture2DArray", "Texture3D", "TextureCube", "TextureCubeArray", "Texture2DMS",
			"DepthTexture2D", "DepthTexture2DArray", "DepthTextureCube",
			"StorageTex2D", "StorageTex2DMut", "StorageTex2DArray", "StorageTex2DArrayMut",
			"StorageTex3D", "StorageTex3DMut",
			"F16", "When":
			return true
		}
		return false
	}
	name := c.cfg.Interner.Str(it.Name)
	switch name {
	case "Abs", "Min", "Max", "Clamp", "Saturate", "Mix", "Lerp", "Step", "SmoothStep", "Sign",
		"Floor", "Ceil", "TruncF32", "Round", "RoundEven", "Fract", "Sqrt", "InvSqrt", "Fma",
		"Pow", "Exp", "Exp2", "Log", "Log2", "Sin", "Cos", "Tan", "Asin", "Acos", "Atan", "Atan2",
		"Sinh", "Cosh", "Tanh", "Degrees", "Radians", "SelectF32", "SelectU32", "SelectI32",
		"SelectVec2f", "SelectVec3f", "SelectVec4f",
		"SelectVec2u", "SelectVec3u", "SelectVec4u",
		"SelectVec2i", "SelectVec3i", "SelectVec4i",
		"TruncF32ToI32", "TruncF32ToU32", "IsFinite", "IsNan", "IsInf",
		"MinI32", "MaxI32", "ClampI32", "AbsI32", "MinU32", "MaxU32", "ClampU32",
		"CountOnes", "LeadingZeros", "TrailingZeros", "ReverseBits", "FirstBitHigh", "FirstBitLow",
		"F32ToBits", "BitsToF32", "I32ToBits", "BitsToI32", "F16ToBits", "BitsToF16",
		"F32ToF16Bits", "F16BitsToF32",
		"PackHalf2x16", "UnpackHalf2x16", "PackUnorm2x16", "UnpackUnorm2x16",
		"PackSnorm2x16", "UnpackSnorm2x16", "PackUnorm4x8", "UnpackUnorm4x8",
		"PackSnorm4x8", "UnpackSnorm4x8",
		"PreciseAdd", "PreciseSub", "PreciseMul", "PreciseDiv", "PreciseFma",
		"DontUnroll":
		return true
	}
	return false
}

// gpuHostIntrinsicName returns the name ("ShaderOf", "BytesOf", "SliceBytes",
// "VertexLayoutOf") if it is one of std.gpu's host compiler intrinsics.
func (u *unit) gpuHostIntrinsicName(it types.ItemID) string {
	if it == types.NoItem {
		return ""
	}
	item := u.c.cfg.Items.Get(it)
	if item == nil || item.Kind != types.KindFunc || item.Owner != types.NoItem || item.OwnerPrim != types.NoType {
		return ""
	}
	mod := u.c.cfg.Items.Module(item.Module)
	if mod == nil || !mod.Std || mod.Path != gpuModPath {
		return ""
	}
	switch name := u.c.cfg.Interner.Str(item.Name); name {
	case "ShaderOf", "BytesOf", "SliceBytes", "SliceBytesMut", "VertexLayoutOf":
		return name
	}
	return ""
}

// shaderOfArgRule validates the argument to gpu.ShaderOf(Entry) or
// gpu.ShaderOf(Entry[64]).
func (u *unit) shaderOfArgRule(e *ast.CallExpr) {
	a := u.presentFnArg(e)
	if a == nil {
		return
	}
	if u.b.TypeOf(a.ID()) == types.Poison {
		return
	}
	switch a.(type) {
	case *ast.Ident, *ast.FieldExpr, *ast.IndexExpr:
		use := u.useOf(a.ID())
		if use.Kind == UseItem && use.Item != types.NoItem {
			if d, ok := u.c.cfg.Items.Get(use.Item).Decl.(*types.FuncDecl); ok && d.Sig.IsShader() {
				// Validate concrete generic instantiation signature/workgroup/layout rules.
				var instArgs []types.GenericArg
				if use.Inst != 0 && int(use.Inst) < len(u.b.Generic) {
					instArgs = u.b.Generic[use.Inst]
				}
				if len(instArgs) > 0 {
					u.c.checkShaderSignature(&u.b.Diags, &d.Sig, a.Span(), instArgs)
				}
				return
			}
		}
	}
	u.err(diag.E1301, a.Span(), "`gpu.ShaderOf` requires a `shader compute`, `shader vertex`, or `shader fragment` function named directly (e.g. `gpu.ShaderOf(MyKernel)` or `gpu.ShaderOf(Reduce[64])`)")
}

// gpuHostIntrinsicRules validates BytesOf, SliceBytes, and VertexLayoutOf
// type arguments after generic inference completes.
func (u *unit) gpuHostIntrinsicRules(e *ast.CallExpr, item types.ItemID, inst uint32) {
	name := u.gpuHostIntrinsicName(item)
	if name == "" || inst == 0 || int(inst) >= len(u.b.Generic) {
		return
	}
	args := u.b.Generic[inst]
	if len(args) != 1 || args[0].IsConst {
		return
	}
	t := args[0].Type
	switch name {
	case "BytesOf", "SliceBytes", "SliceBytesMut":
		u.c.checkGPUByteView(u.x.env(), &u.b.Diags, e.Span(), t, name, u.m.mod.ID, u.x.rec)
	case "VertexLayoutOf":
		usedLocs := map[int64]bool{}
		u.c.checkVertexStruct(&u.b.Diags, e.Span(), t, usedLocs)
	}
}

// gpuCheckCall enforces GPU call rules:
// 1. A `shader` entry point can NEVER be called directly (CPU or GPU).
// 2. Inside a `gpu` or `shader` body, only `gpu` functions/methods (or f32.Bits/FromBits) can be called.
// 3. Atomic methods on StorageMut/Workgroup require u32 or i32 element type.
func (u *unit) gpuCheckCall(at source.Span, it *types.Item, sig *types.Signature, instArgs []types.GenericArg) {
	if sig == nil {
		return
	}
	if sig.IsShader() {
		u.err(diag.E1301, at, "`"+u.c.cfg.Interner.Str(it.Name)+"` is a `shader` entry point and cannot be called directly; compile it with `gpu.ShaderOf(...)`")
		return
	}
	if !u.inGPU {
		return
	}
	// Allow primitive f32.Bits / f32.FromBits on GPU.
	if it.OwnerPrim == types.F32 {
		name := u.c.cfg.Interner.Str(it.Name)
		if name == "Bits" || name == "FromBits" {
			return
		}
	}
	if !sig.IsGPU() {
		u.err(diag.E1301, at, "GPU code cannot call non-`gpu` function `"+u.c.cfg.Interner.Str(it.Name)+"` (mark the helper `gpu` or use a `std.gpu` intrinsic)")
		return
	}
	// Validate atomic element types on StorageMut and Workgroup.
	if it.Owner != types.NoItem {
		m := u.c.cfg.Items.Module(it.Module)
		if m != nil && m.Path == gpuModPath {
			oname := u.c.cfg.Interner.Str(u.c.cfg.Items.Get(it.Owner).Name)
			mname := u.c.cfg.Interner.Str(it.Name)
			if oname == "Workgroup" && (mname == "GetAt2" || mname == "SetAt2") && len(instArgs) == 2 && !instArgs[1].IsConst {
				outerT := u.tab.Get(instArgs[0].Type)
				ok2 := outerT.Kind == types.KArray
				if ok2 {
					innerT := u.tab.Get(outerT.Elem)
					ok2 = innerT.Kind == types.KArray && innerT.Elem == instArgs[1].Type
				}
				if !ok2 {
					u.err(diag.E1301, at, "`"+mname+"` requires `Workgroup[[R][C]E]` matching the element type `"+u.str(instArgs[1].Type)+"`")
					return
				}
			}
			if (oname == "StorageMut" || oname == "Workgroup") && isGPUAtomicMethod(mname) {
				var elem types.TypeID
				switch {
				case oname == "StorageMut" && len(instArgs) == 3 && !instArgs[2].IsConst:
					elem = instArgs[2].Type
				case oname == "Workgroup" && len(instArgs) == 1 && !instArgs[0].IsConst:
					elem = instArgs[0].Type
				case oname == "Workgroup" && len(instArgs) == 2 && !instArgs[1].IsConst && isGPUAtomic2DMethod(mname):
					outerT := u.tab.Get(instArgs[0].Type)
					ok2 := outerT.Kind == types.KArray
					if ok2 {
						innerT := u.tab.Get(outerT.Elem)
						ok2 = innerT.Kind == types.KArray && innerT.Elem == instArgs[1].Type
					}
					if !ok2 {
						u.err(diag.E1301, at, "`"+mname+"` requires `Workgroup[[R][C]u32]` or `Workgroup[[R][C]i32]` matching the argument type")
						return
					}
					elem = instArgs[1].Type
				case oname == "Workgroup" && len(instArgs) == 2 && !instArgs[1].IsConst:
					// Atomic*At[E] on Workgroup[[N]E]
					arrT := u.tab.Get(instArgs[0].Type)
					if arrT.Kind != types.KArray || arrT.Elem != instArgs[1].Type {
						u.err(diag.E1301, at, "`"+mname+"` requires `Workgroup[[N]u32]` or `Workgroup[[N]i32]` matching the argument type")
						return
					}
					elem = instArgs[1].Type
				}
				if elem != types.NoType && elem != types.Poison && elem != types.U32 && elem != types.I32 {
					u.err(diag.E1301, at, "GPU atomic `"+mname+"` only supports `u32` or `i32`, found `"+u.str(elem)+"`")
				}
			}
		}
	}
}

func isGPUAtomic2DMethod(name string) bool {
	switch name {
	case "AtomicAddAt2", "AtomicMinAt2", "AtomicMaxAt2", "AtomicExchangeAt2", "AtomicCompareExchangeAt2":
		return true
	}
	return false
}

func isGPUAtomicMethod(name string) bool {
	switch name {
	case "AtomicAdd", "AtomicSub", "AtomicMin", "AtomicMax",
		"AtomicAnd", "AtomicOr", "AtomicXor", "AtomicExchange", "AtomicCompareExchange",
		"AtomicAddAt", "AtomicSubAt", "AtomicMinAt", "AtomicMaxAt",
		"AtomicAndAt", "AtomicOrAt", "AtomicXorAt", "AtomicExchangeAt", "AtomicCompareExchangeAt",
		"AtomicAddAt2", "AtomicMinAt2", "AtomicMaxAt2", "AtomicExchangeAt2", "AtomicCompareExchangeAt2":
		return true
	}
	return false
}

// gpuCheckShaderValue forbids taking a shader entry point or any GPU host
// compiler intrinsic (ShaderOf, BytesOf, SliceBytes, SliceBytesMut,
// VertexLayoutOf) as a plain fn value outside direct calls.
func (u *unit) gpuCheckShaderValue(e ast.Expr, it *types.Item, d *types.FuncDecl) bool {
	if name := u.gpuHostIntrinsicName(it.ID); name != "" {
		u.err(diag.E0705, e.Span(), "`gpu."+name+"` can only be called directly, never used as a function value")
		return true
	}
	if d.Sig.IsShader() {
		if e == u.shaderOfArg {
			return false
		}
		u.err(diag.E1301, e.Span(), "a `shader` entry point cannot be used as a function value; pass it directly to `gpu.ShaderOf(...)`")
		return true
	}
	if u.inGPU {
		u.err(diag.E1301, e.Span(), "GPU code cannot use function values or function pointers")
		return true
	}
	return false
}

// gpuCheckBody runs post-typecheck subset rules over a GPU function or shader
// body (forbidden statements, forbidden types in locals, forbidden ops).
func (u *unit) gpuCheckBody(b *ast.Block) {
	if !u.inGPU || b == nil {
		return
	}
	// Check local variable types (no 64-bit scalars, slices, str, raw pointers,
	// references, fn types, or error unions in GPU locals).
	for i := 1; i < len(u.b.Locals); i++ {
		l := u.b.Locals[i]
		if l.Param != types.NoParam || l.Type == types.NoType || l.Type == types.Poison {
			continue
		}
		if reason := u.gpuForbiddenType(l.Type, false); reason != "" {
			at := l.Span
			if at.IsEmpty() {
				at = b.Span()
			}
			u.err(diag.E1301, at, fmt.Sprintf("GPU local `%s` has unsupported type `%s`: %s", u.c.cfg.Interner.Str(l.Name), u.str(l.Type), reason))
		}
	}
	// Walk AST for constructs disallowed on GPU.
	ast.Inspect(b, func(n ast.Node) bool {
		if n == nil {
			return false
		}
		switch s := n.(type) {
		case *ast.FailStmt:
			u.err(diag.E1301, s.Span(), "GPU code cannot use `fail` or error unions")
		case *ast.DeferStmt:
			u.err(diag.E1301, s.Span(), "GPU code cannot use `defer` or `onerr`")
		case *ast.ScopeStmt:
			u.err(diag.E1301, s.Span(), "GPU code cannot use `scope`")
		case *ast.UnsafeStmt:
			u.err(diag.E1301, s.Span(), "GPU code cannot use `unsafe` blocks")
		case *ast.AsmStmt:
			u.err(diag.E1301, s.Span(), "GPU code cannot use inline `asm`")
		case *ast.BecomeStmt:
			u.err(diag.E1301, s.Span(), "GPU code cannot use `become` tail calls")
		case *ast.GoExpr:
			u.err(diag.E1301, s.Span(), "GPU code cannot spawn tasks with `.go`")
		case *ast.FnLit:
			u.err(diag.E1301, s.Span(), "GPU code cannot contain `fn` literals")
			return false
		case *ast.UnaryExpr:
			if s.Op == ast.TokTry {
				u.err(diag.E1301, s.Span(), "GPU code cannot use `try`")
			}
		case *ast.CallExpr:
			use := u.useOf(s.ID())
			if use.Kind == UseBuiltin {
				switch Builtin(use.Index) {
				case BuiltinPanic:
					u.err(diag.E1301, s.Span(), "GPU code cannot call `Panic`")
				case BuiltinAssert:
					u.err(diag.E1301, s.Span(), "GPU code cannot call `Assert`")
				case BuiltinEvalArena:
					u.err(diag.E1301, s.Span(), "GPU code cannot call `EvalArena`")
				case BuiltinOptMust, BuiltinErrMust:
					u.err(diag.E1301, s.Span(), "GPU code cannot call `.Must()` (unchecked trap); unwrap with `if x := opt` or `match`")
				}
			} else if use.Kind == UseFnValueCall || (use.Kind == UseItem && use.Item == types.NoItem) || use.Kind == UseNone {
				// Indirect call through a fn value or `const f: fn(...)` parameter.
				ft := u.b.TypeOf(s.Fun.ID())
				if ft != types.NoType && ft != types.Poison && u.tab.Kind(ft) == types.KFn {
					u.err(diag.E1301, s.Span(), "GPU code cannot make indirect calls through function values")
				}
			}
		case *ast.Ident:
			// Forbid reading const/global function values or non-GPU types.
			if use := u.useOf(s.ID()); use.Kind == UseGlobal || use.Kind == UseConst {
				et := u.b.TypeOf(s.ID())
				if reason := u.gpuForbiddenType(et, false); reason != "" {
					if u.tab.Kind(et) != types.KIntPtr {
						u.err(diag.E1301, s.Span(), fmt.Sprintf("GPU expression has unsupported type `%s`: %s", u.str(et), reason))
					}
				}
			}
		}
		// Reject anonymous intermediate expressions of forbidden GPU types (f64, i64, u64, str, []T, *T, structs holding them).
		if ex, ok := n.(ast.Expr); ok {
			if _, isIdent := ex.(*ast.Ident); !isIdent {
				et := u.b.TypeOf(ex.ID())
				if et != types.NoType && et != types.Poison {
					k := u.tab.Kind(et)
					if k != types.KIntPtr && k != types.KRef && k != types.KMut && k != types.KFn {
						if reason := u.gpuForbiddenType(et, false); reason != "" {
							u.err(diag.E1301, ex.Span(), fmt.Sprintf("GPU expression has unsupported type `%s`: %s", u.str(et), reason))
						}
					}
				}
			}
		}
		return true
	})
}

// gpuForbiddenType returns a non-empty reason if t is disallowed as a GPU local
// or value type.
func (u *unit) gpuForbiddenType(t types.TypeID, allowRef bool) string {
	return u.c.gpuForbiddenType(t, allowRef)
}

func (c *Checker) gpuForbiddenType(t types.TypeID, allowRef bool) string {
	return c.gpuForbiddenTypeRec(t, allowRef, map[types.TypeID]bool{})
}

func (c *Checker) gpuForbiddenTypeRec(t types.TypeID, allowRef bool, seen map[types.TypeID]bool) string {
	if t == types.NoType || t == types.Poison || seen[t] {
		return ""
	}
	seen[t] = true
	ty := c.cfg.Types.Get(t)
	switch ty.Kind {
	case types.KFloat:
		if ty.Bits == 64 {
			return "`f64` is not portable on GPU (use `f32` or `gpu.F16`)"
		}
	case types.KInt:
		if ty.Bits == 64 {
			return "64-bit integers (`i64`/`u64`) are not portable on GPU (use `i32`/`u32`)"
		}
	case types.KIntPtr:
		return "pointer-sized `int`/`uint` is 64-bit (use `i32`/`u32` on GPU)"
	case types.KStr:
		return "`str` is not supported on GPU"
	case types.KSlice, types.KMutSlice:
		return "slices (`[]T`) are not supported on GPU (use `gpu.Storage`, `gpu.StorageMut`, or fixed `[N]T`)"
	case types.KRawPtr:
		return "raw pointers are not supported on GPU"
	case types.KFn:
		return "function values are not supported on GPU"
	case types.KErrorUnion, types.KErrorSet:
		return "error unions are not supported on GPU"
	case types.KRef, types.KMut:
		if ty.Kind == types.KMut && c.isGPUWorkgroupMut(t) {
			return ""
		}
		if !allowRef {
			return "references (`&T`/`mut T`) cannot be stored in GPU locals or structs (only passed as helper parameters)"
		}
		return c.gpuForbiddenTypeRec(ty.Elem, false, seen)
	case types.KArray:
		return c.gpuForbiddenTypeRec(ty.Elem, false, seen)
	case types.KOptional:
		return c.gpuForbiddenTypeRec(ty.Elem, false, seen)
	case types.KRecord:
		for _, f := range ty.Fields {
			if reason := c.gpuForbiddenTypeRec(f.Type, false, seen); reason != "" {
				return reason
			}
		}
	case types.KNamed:
		if elem, enabled, known, isWhen := c.gpuWhen(t); isWhen {
			if known && !enabled {
				return ""
			}
			return c.gpuForbiddenTypeRec(elem, allowRef, seen)
		}
		if c.isGPUOpaqueHandle(t) {
			return ""
		}
		it := c.cfg.Items.Get(ty.Item)
		if it == nil {
			return ""
		}
		switch d := c.declOfItem(it).(type) {
		case *types.StructDecl:
			for _, f := range d.Fields {
				ft := c.subst(f.Type, ty.Args, types.NoType)
				if reason := c.gpuForbiddenTypeRec(ft, false, seen); reason != "" {
					return reason
				}
			}
		case *types.EnumDecl:
			for _, v := range d.Variants {
				for _, f := range v.Fields {
					ft := c.subst(f.Type, ty.Args, types.NoType)
					if reason := c.gpuForbiddenTypeRec(ft, false, seen); reason != "" {
						return reason
					}
				}
			}
		}
	}
	return ""
}

// checkGPURecursion detects direct and mutual recursion among same-module
// `gpu` functions using Tarjan's strongly connected components algorithm,
// reporting E1304 at stage 5 so `mk check` catches recursion immediately.
// Cross-module and method-dispatch cycles are also caught in gpuir.
func (m *Module) checkGPURecursion() {
	type gpuNode struct {
		id   types.ItemID
		name string
		span source.Span
	}
	nodes := map[types.ItemID]*gpuNode{}
	var order []types.ItemID
	for _, ii := range m.info.Items {
		it := m.c.cfg.Items.Get(ii.Item)
		if it == nil || it.Kind != types.KindFunc {
			continue
		}
		fd, ok := it.Decl.(*types.FuncDecl)
		if !ok || !fd.Sig.IsGPU() || fd.Bodiless {
			continue
		}
		nodes[it.ID] = &gpuNode{id: it.ID, name: m.c.cfg.Interner.Str(it.Name), span: it.Span}
		order = append(order, it.ID)
	}
	if len(order) == 0 {
		return
	}
	edges := map[types.ItemID][]types.ItemID{}
	for _, id := range order {
		n, fx := m.nodeOf(id)
		fn, ok := n.(*ast.FuncDecl)
		if !ok || fn.Body == nil {
			continue
		}
		it := m.c.cfg.Items.Get(id)
		seen := map[types.ItemID]bool{}
		ast.Inspect(fn.Body, func(cur ast.Node) bool {
			call, ok := cur.(*ast.CallExpr)
			if !ok {
				return true
			}
			callee := call.Fun
			for {
				if p, ok := callee.(*ast.ParenExpr); ok {
					callee = p.X
					continue
				}
				if ix, ok := callee.(*ast.IndexExpr); ok {
					callee = ix.X
					continue
				}
				break
			}
			var target types.ItemID
			if int(callee.ID()) < len(fx.info.Refs) {
				r := fx.info.Refs[callee.ID()]
				if r.Kind == resolve.RefItem {
					target = types.ItemID(r.A)
				}
			}
			// Direct method call on same-module owner type (`self.M(...)`, `Type.M(...)`, or `x.M(...)` where M uniquely matches a same-module GPU method).
			if target == types.NoItem {
				if fe, ok := callee.(*ast.FieldExpr); ok && fe.Name != nil {
					if it.Owner != types.NoItem {
						if ident, ok := fe.X.(*ast.Ident); ok && ident.Name == source.SymSelf {
							if ms := m.members[it.Owner]; ms != nil {
								if idx, ok := ms.exact[fe.Name.Name]; ok && int(idx) < len(ms.list) {
									target = ms.list[idx].Item
								}
							}
						}
					}
					if target == types.NoItem {
						// Static `OwnerType.Method(...)` call.
						if int(fe.X.ID()) < len(fx.info.Refs) {
							xr := fx.info.Refs[fe.X.ID()]
							if xr.Kind == resolve.RefItem {
								if ms := m.members[types.ItemID(xr.A)]; ms != nil {
									if idx, ok := ms.exact[fe.Name.Name]; ok && int(idx) < len(ms.list) {
										target = ms.list[idx].Item
									}
								}
							}
						}
					}
					if target == types.NoItem {
						// Unambiguous same-module GPU method name (catches `tmp.A()` / `(*self).A()` / `B(s) -> s.A()`).
						var match types.ItemID
						count := 0
						for _, nid := range order {
							nit := m.c.cfg.Items.Get(nid)
							if nit != nil && nit.Owner != types.NoItem && nit.Name == fe.Name.Name {
								match = nid
								count++
							}
						}
						if count == 1 {
							target = match
						}
					}
				}
			}
			if target != types.NoItem && nodes[target] != nil && !seen[target] {
				seen[target] = true
				edges[id] = append(edges[id], target)
			}
			return true
		})
	}

	// Tarjan SCC in deterministic item order.
	index := 0
	idx := map[types.ItemID]int{}
	low := map[types.ItemID]int{}
	onStack := map[types.ItemID]bool{}
	var stack []types.ItemID

	var strong func(v types.ItemID)
	strong = func(v types.ItemID) {
		index++
		idx[v] = index
		low[v] = index
		stack = append(stack, v)
		onStack[v] = true
		for _, w := range edges[v] {
			if idx[w] == 0 {
				strong(w)
				if low[w] < low[v] {
					low[v] = low[w]
				}
			} else if onStack[w] && idx[w] < low[v] {
				low[v] = idx[w]
			}
		}
		if low[v] == idx[v] {
			var comp []types.ItemID
			for {
				w := stack[len(stack)-1]
				stack = stack[:len(stack)-1]
				onStack[w] = false
				comp = append(comp, w)
				if w == v {
					break
				}
			}
			selfLoop := false
			if len(comp) == 1 {
				for _, w := range edges[v] {
					if w == v {
						selfLoop = true
						break
					}
				}
			}
			if len(comp) > 1 || selfLoop {
				nd := nodes[v]
				if len(comp) == 1 {
					m.Diags = append(m.Diags, diag.New(diag.E1304, nd.span, fmt.Sprintf("GPU function `%s` is recursive; recursion is not supported on GPU", nd.name)))
				} else {
					m.Diags = append(m.Diags, diag.New(diag.E1304, nd.span, fmt.Sprintf("GPU function `%s` is part of a mutual recursion cycle; recursion is not supported on GPU", nd.name)))
				}
			}
		}
	}
	for _, id := range order {
		if idx[id] == 0 {
			strong(id)
		}
	}
}
